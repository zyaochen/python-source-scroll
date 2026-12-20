# PY-19｜生态、扩展与诊断｜import 系统、模块锁死锁、冻结模块与 PEP 810 延迟导入

> **一句话**：CPython 3.15 的 import 系统是一套以 `sys.modules` 为缓存、以 `sys.meta_path` 与 `ModuleSpec` 为骨架、以细粒度 `_ModuleLock` 加 `_resolve_parents()` 护航并发、以 15 个冻结标准库压低冷启动底盘、并以 PEP 810 显式 `lazy import`（72 B 代理加 CAS 原子物化）把冷分支加载推迟到首次使用的运行时管线。
>
> 🎯 **这篇文档解决什么问题**：锚定 `Lib/importlib/_bootstrap.py`、`Lib/importlib/_bootstrap_external.py`、`Python/import.c`、`Python/frozen.c` 与 `Objects/lazyimportobject.c` 一手源码，讲清 `PathFinder`/`FileFinder` 目录探测与 PEP 420 命名空间包磁盘扫描税，讲清 `_ModuleLock` 等待图 DFS 死锁检测、半初始化对象暴露与 3.15.3 `_resolve_parents()` 根治父子锁序死锁的原理，讲清 3.11 冻结标准库与 3.13 删除 `deepfreeze` 的工程权衡，讲清从被拒 PEP 690 到 3.15 落地 PEP 810 的 `IMPORT_NAME` 编码、72 B 代理剖面、临界区 CAS 物化与零热路径特化机制，并给出可复算的冷启动算例、三起公开事故与 12 条上线检查项。
>
> 使用方式：适合治理 Python CLI/Serverless/大仓冷启动、排查多线程导入 `_DeadlockError` 与循环引用异常、审计 `sys.path` 劫持风险，以及评估向 Python 3.15 PEP 810 迁移的工程师。文中源码锚定 CPython 3.15.3，公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

- **结论 1（缓存优先与先挂表后执行是不变量）**：一次导入先查 `sys.modules`，未命中再遍历 `sys.meta_path` 上的 `BuiltinImporter`、`FrozenImporter` 与 `PathFinder`[[1]](https://github.com/python/cpython/blob/v3.15.3/Lib/importlib/_bootstrap.py)[[2]](https://github.com/python/cpython/blob/v3.15.3/Lib/importlib/_bootstrap_external.py)。`_load_unlocked()` 在调用 `exec_module()` 前先把空壳模块挂入 `sys.modules` 并置 `spec._initializing = True`，这是单线程循环导入不爆栈的前提，也是半初始化对象的来源。在 `PathFinder` 下，普通模块命中即停，PEP 420 命名空间包则需扫完 `sys.path` 全表，100 项 `sys.path` 遇网络盘时单次冷探测可达 34.5 ms（`calc/19.py`）[[15]](https://peps.python.org/pep-0420/)。
- **结论 2（`_ModuleLock` 用 DFS 破环，3.15.3 用 `_resolve_parents()` 根治父子锁序死锁）**：Python 3.3 将全局导入锁下沉为按模块名分配的 `_ModuleLock`，全局锁退居仅保护 `_module_locks` 与 `find_spec()`[[1]](https://github.com/python/cpython/blob/v3.15.3/Lib/importlib/_bootstrap.py)[[3]](https://github.com/python/cpython/blob/v3.15.3/Python/import.c)。多线程在 `_blocking_on` 上成环时，`_has_deadlocked()` 抛 `_DeadlockError` 破环并退让返回半初始化模块。针对七年未决的父子锁序死锁（`gh-83065`），3.15.0b1 的 `_HierarchicalLockManager` 因执行子模块期间扣押父锁引发严重回归（`gh-159963`）；3.15.3 改用抢锁前先解析祖先包的 `_resolve_parents()` 根治[[24]](https://github.com/python/cpython/issues/83065)[[25]](https://github.com/python/cpython/issues/159963)。
- **结论 3（冻结标准库提速 10%–15%，`deepfreeze` 于 3.13 移除）**：CPython 3.15.3 的 `Python/frozen.c` 维护 3 个引导模块、15 个标准库模块（含 3.15 新增 `linecache`，以及 `gh-148750` 移出的 `encodings`）与 11 个测试模块[[4]](https://github.com/python/cpython/blob/v3.15.3/Python/frozen.c)。冻结模块免去启动期 `.pyc` 磁盘 `stat`/`open`，使解释器冷启动提速 10%–15%（11 个 POSIX 启动模块省 3.74 ms、降幅 12.8%）[[12]](https://docs.python.org/3/whatsnew/3.11.html)；而 3.11 引入的 `deepfreeze` 静态 C 代码对象因显著拖慢编译与增量构建、维护成本高且与可变代码对象和 `.pyc` 优化冲突，于 3.13 在 `gh-108716` 移除[[22]](https://github.com/python/cpython/issues/108716)。
- **结论 4（PEP 810 显式 `lazy import` 以 72 B 代理与 CAS 物化实现零热路径税）**：2022 年 PEP 690 全局隐式延迟导入因生态分裂风险与侵入 `dict` 核心查找被否决[[18]](https://peps.python.org/pep-0690/)[[19]](https://discuss.python.org/t/pep-690-lazy-imports-again/19661)；2025 年 11 月 PEP 810 以 4–0 全票获批并落地 Python 3.15[[20]](https://peps.python.org/pep-0810/)[[21]](https://discuss.python.org/t/pep-810-explicit-lazy-imports/104131)。`lazy import` 复用 `IMPORT_NAME` 低 2 位并在模块字典绑定 72 B 的 `PyLazyImportObject`，1,000 个未触发代理仅占 70.31 KiB（较立即加载 1,000 个 80 KiB 模块节省 99.91% 堆内存）[[5]](https://github.com/python/cpython/blob/v3.15.3/Objects/lazyimportobject.c)[[8]](https://github.com/python/cpython/blob/v3.15.3/Python/bytecodes.c)。首次访问经 `_PyDict_ReplaceItemIf()` 在临界区内原子 CAS 替换后，`LOAD_GLOBAL_MODULE` 与 `LOAD_ATTR_MODULE` 恢复特化，热路径零额外检查[[6]](https://github.com/python/cpython/blob/v3.15.3/Objects/moduleobject.c)[[7]](https://github.com/python/cpython/blob/v3.15.3/Python/specialize.c)。
- **结论 5（延迟导入改写异常与副作用时机，需配套全量物化门禁）**：Meta 在 Instagram 28,000 模块单体上借 Cinder 延迟导入将加载数压降约 12 倍（约 2,333 个），热重载 p50 降 70%、内存降 20%–40%，ML 首批次 TTFB 最高缩短 40%[[26]](https://developers.facebook.com/blog/post/2022/06/15/python-lazy-imports-with-cinder/)[[27]](https://engineering.fb.com/2024/01/18/developer-tools/lazy-imports-cinder-machine-learning-meta/)。在 400 模块示意算例中，显式 `lazy import` 将冷启动从 347.4 ms 压至 59.0 ms（省 83.0%），但也把缺包错、循环重入（`ImportCycleError`）与插件副作用推迟到首次访问点，需配合过滤器清单与 CI 强制物化回归守住质量[[13]](https://docs.python.org/3/whatsnew/3.15.html)。

本篇沿全书四维展开：结构维度拆解 `struct _import_state`、`ModuleSpec`、PEP 552 16 B `.pyc` 头、`struct _frozen` 与 72 B `PyLazyImportObject` 根/投影链；时序维度追踪 `sys.modules` → `meta_path` → `exec_module`、`_ModuleLock` 死锁环与 `_resolve_parents()`、以及 PEP 810 代理物化状态机；成本维度量化 `PathFinder` 扫描、15 个冻结标准库与 400 模块冷启动的毫秒与 MiB 差额；演进维度串联 PEP 302/420/451/552、3.11 冻结与 3.13 删 `deepfreeze`、PEP 690 到 PEP 810，并以三起公开事故与一组 400 模块算例收口到 12 条 Runbook。

![CPython import 系统走向细粒度锁、冻结与显式延迟](assets/19-import-system-lazy-imports/fig-01.svg)

| 章节 | 回答的线上问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | 一次 `import` 触发多少磁盘调用与路径劫持面 | `sys.modules`、`meta_path`、`FileFinder` 缓存、PEP 552 与 `-P` | `python3.15 -v`、`sys.path_importer_cache` |
| 第 2 章 | 多线程首次导入为何报 `_DeadlockError` 或拿到半初始化对象 | `_ModuleLock`、`_blocking_on` DFS 破环与 3.15.3 `_resolve_parents()` | `faulthandler`、`py-spy dump` |
| 第 3 章 | 冻结标准库为何提速 10%–15%，又为何在 3.13 删 `deepfreeze` | `Python/frozen.c` 15 标准库、`-X frozen_modules` 与 `-X importtime=2` | `python3.15 -X importtime=2`、`_imp.is_frozen()` |
| 第 4 章 | PEP 810 `lazy import` 如何兼顾启动提速、线程安全与热路径零税 | `IMPORT_NAME` 低 2 位、72 B 代理、临界区 CAS 与字典观察者 | `sys.lazy_modules`、`types.LazyImportType` |
| 第 5 章 | 真实团队在模块锁、大仓冷启动与 `sys.path` 上踩过哪些事故 | DRF `#7078` + `gh-159963`、Instagram 28,000 模块、CVE-2026-12003 / 2020-15801 | `sys.set_lazy_imports_filter()`、`-P` 隔离校验 |
| 第 6 章 | 上线前与故障时怎样用量化阈值管住启动耗时、锁死锁与路径安全 | 12 条覆盖导入剖析、`.pyc` 预热、`-P` 加固、锁审计与 PEP 810 灰度的检查项 | `compileall`、`PYTHONSAFEPATH=1`、`-X lazy_imports` |

---

## 第 1 章 · import 管线解剖：`sys.modules`、`sys.meta_path`、Finder/Loader 与 `.pyc` 校验

### 1.1 两阶段加载契约：PEP 302、PEP 451 与 `struct _import_state`

早期 Python 的导入逻辑硬编码在 `Python/import.c` 中，文件查找、zip 包解压与自定义钩子彼此耦合。2002 年 PEP 302 将「定位」与「加载」解耦为 Finder 与 Loader，并暴露 `sys.meta_path`、`sys.path_hooks` 与 `sys.path_importer_cache`[[14]](https://peps.python.org/pep-0302/)；Python 3.3 全面切换至纯 Python 编写的 `importlib._bootstrap`，取消了所有隐式导入通道[[9]](https://docs.python.org/3/reference/import.html)。

在 CPython 3.15.3 中，解释器级导入运行态集中存于 `Include/internal/pycore_interp_structs.h` 的 `struct _import_state`（含 `modules` 缓存字典、`importlib` 引导模块、`override_frozen_modules`、`import_func` / `lazy_import_func` 缓存指针、`lazy_imports_mode`、`lazy_imports_filter`、`lazy_modules` 自省集合与 `lazy_pending_submodules` 待定子模块表），从而支持多子解释器完全隔离各自的模块空间[[3]](https://github.com/python/cpython/blob/v3.15.3/Python/import.c)。

针对 PEP 302 旧接口（`find_module`/`load_module`）迫使每个自定义 Loader 重复编写 `sys.modules` 注册与异常回滚样板的问题，2013 年 PEP 451 引入 `ModuleSpec` 与两阶段加载协议[[16]](https://peps.python.org/pep-0451/)：
1. **查找产出规格（`find_spec(fullname, path, target=None)`）**：Finder 仅返回 `ModuleSpec`（`Lib/importlib/_bootstrap.py:552`），记录 `name`、`loader`、`origin`、`has_location`、`cached` 与 `submodule_search_locations`（非 `None` 即标识为包，对应 `__path__`）。
2. **创建与属性填齐（`create_module` + `_init_module_attrs`）**：`module_from_spec(spec)` 询问 `loader.create_module(spec)`，返回 `None` 时由解释器分配标准模块对象，再由 `importlib` 统一填齐 `__name__`、`__loader__`、`__package__`、`__spec__`、`__path__` 与 `__file__`。
3. **先挂表后执行（`_load_unlocked(spec)`）**：`Lib/importlib/_bootstrap.py:846` 严格按「置 `spec._initializing = True` → 写入 `sys.modules[spec.name] = module` → 调用 `spec.loader.exec_module(module)`」顺序推进；执行出错时立即 `del sys.modules[spec.name]` 清理脏条目并在 `finally` 复原 `_initializing = False`，成功时执行 `pop` 再重插把模块挪到 `sys.modules` 尾部以维持解释器退出期的依赖反序清理[[1]](https://github.com/python/cpython/blob/v3.15.3/Lib/importlib/_bootstrap.py)。

「先入 `sys.modules`、后跑 `exec_module`」使单线程循环导入 `a -> b -> a` 能在第二次查表时直接命中空壳而不陷入无限递归；但若 `b` 在顶层立即读取 `a` 尚未执行到的类或函数定义（`from a import Foo`），就会暴露半初始化模块并触发 `ImportError` 或 `AttributeError`。为此 `_find_and_load_unlocked()` 在加载子模块期间临时将子名压入 `parent_spec._uninitialized_submodules`，供异常格式化提示循环导入来源。

### 1.2 完整查找管线：`sys.modules`、`meta_path`、`FileFinder` 缓存与 PEP 420 扫描代价

字节码 `IMPORT_NAME` 走立即导入路径时，C 入口先直接查 `interp->imports.modules`（`sys.modules`）：命中且 `spec._initializing` 为假时直接返回，无需进入 Python 层；若值为 `None`，则视为显式屏蔽并抛 `ModuleNotFoundError`。

![一次 import 穿过缓存、meta_path 与两阶段加载](assets/19-import-system-lazy-imports/fig-02.svg)

缓存未命中后，`_find_and_load()` 发出 `sys.audit("import", ...)`，先调用 `_resolve_parents()` 解析父包，再取模块锁调用 `_find_spec()`。`_find_spec()` 遍历前先拷贝一份 `list(sys.meta_path)`（修复 `gh-130094` 并发迭代一致性），再逐个持有全局导入锁 `_ImportLockContext()` 调用 `finder.find_spec()`[[1]](https://github.com/python/cpython/blob/v3.15.3/Lib/importlib/_bootstrap.py)。默认 `sys.meta_path` 固定包含三项：
- **`BuiltinImporter`**：查 C 内建表 `PyImport_Inittab`（`sys`、`builtins`、`_thread` 等），零磁盘 I/O。
- **`FrozenImporter`**：查 `Python/frozen.c` 静态字节码表，零磁盘 I/O。
- **`PathFinder`**（`Lib/importlib/_bootstrap_external.py:1180`）：顶层模块遍历 `sys.path`，子模块遍历父包 `__path__`[[2]](https://github.com/python/cpython/blob/v3.15.3/Lib/importlib/_bootstrap_external.py)。

`PathFinder` 依赖两级缓存压降系统调用：
- **路径项缓存 `sys.path_importer_cache`**：按目录路径缓存 `FileFinder` 或 `zipimporter`（经 `sys.path_hooks` 依次试探生成，无人认领记 `None`；空串 `""` 解析为当前工作目录）。
- **目录内容缓存 `FileFinder._path_cache`**：每次 `FileFinder.find_spec()` 先对目录执行 1 次 `stat` 读 `st_mtime`，仅当 `mtime != self._path_mtime` 才调 `os.listdir()` 刷新文件名集合，再按扩展（`.so`/`.pyd`）→ 源码（`.py`）→ 字节码（`.pyc`）后缀顺序查集合与 `isfile`。若程序在同一秒内动态写入新 `.py` 文件（部分文件系统 `mtime` 粒度仅 1 s），未调 `importlib.invalidate_caches()` 就立即导入会因缓存未刷新而误报 `ModuleNotFoundError`[[10]](https://docs.python.org/3/library/importlib.html)。

遇到 PEP 420 隐式命名空间包时，磁盘扫描代价会陡增[[15]](https://peps.python.org/pep-0420/)。普通包目录含 `__init__.py`，`PathFinder._get_spec()` 命中带 `loader` 的 `ModuleSpec` 后立刻返回；无 `__init__.py` 的目录仅被视作命名空间候选分片（`spec.loader is None`），`PathFinder` 把路径记入 `namespace_path` 后继续扫描 `sys.path` 剩余全部目录直到末尾，再拼合为 `NamespacePath`[[2]](https://github.com/python/cpython/blob/v3.15.3/Lib/importlib/_bootstrap_external.py)。设 `sys.path` 长度为 $`P`$，单目录 `stat` 与 `listdir` 耗时分别为 $`t_{\text{stat}}`$ 与 $`t_{\text{dir}}`$，则命名空间包冷探测扫描下界为：

$$
T_{\text{ns,cold}}(P) = P \cdot (t_{\text{stat}} + t_{\text{dir}})
$$

按 `calc/19.py` 复算不同 `sys.path` 长度下的探测耗时（普通模块按中点命中；本地 SSD `stat` 4.0 µs / `listdir` 28.0 µs；网络盘或叠层 FS `stat` 85.0 µs / `listdir` 260.0 µs）：

| `len(sys.path)` | 普通模块热缓存（SSD） | 命名空间包热缓存（SSD） | 命名空间包冷缓存（SSD） | 命名空间包热缓存（网络盘） | 命名空间包冷缓存（网络盘） |
|---|---|---|---|---|---|
| 5 项 | 16.0 µs | 20.0 µs | 160.0 µs | 0.42 ms | 1.73 ms |
| 15 项 | 36.0 µs | 60.0 µs | 480.0 µs | 1.27 ms | 5.17 ms |
| 40 项 | 88.0 µs | 160.0 µs | 1,280.0 µs | 3.40 ms | 13.80 ms |
| 100 项 | 208.0 µs | 400.0 µs | 3,200.0 µs | 8.50 ms | 34.50 ms |

充斥 `.pth` 文件的百项 `sys.path` 叠加 NFS/OverlayFS 与命名空间包，仅查找阶段即可耗去数百毫秒。调用 `importlib.invalidate_caches()` 时，`PathFinder` 会同步递增 `NamespacePath._epoch` 以刷新命名空间路径缓存（修复 `bpo-45703`）。

### 1.3 `.pyc` 16 B 字节码头部与 PEP 552 确定性校验

定位 `.py` 后，`SourceFileLoader` 优先读取 `__pycache__/<name>.<cache_tag>.pyc` 以跳过 PEG 解析与字节码编译。2017 年 PEP 552 将 `.pyc` 头部扩为固定 16 B（由 `_classify_pyc()` 解析，`Lib/importlib/_bootstrap_external.py:413`）[[17]](https://peps.python.org/pep-0552/)：

| 字节偏移 | 长度 | 字段名 | 语义与校验规则 |
|---|---|---|---|
| `0..3` | 4 B | `MAGIC_NUMBER` | `_imp.pyc_magic_number_token.to_bytes(4, 'little')`，版本不符即重编 |
| `4..7` | 4 B | `bitfield` | 低 2 位：`0b00` 时间戳模式、`0b01` unchecked-hash、`0b11` checked-hash |
| `8..11` | 4 B | `mtime` / `hash[0:4]` | 时间戳模式下存 `.py` 的 `st_mtime & 0xFFFFFFFF`；哈希模式下存 64 位 SipHash 前半段 |
| `12..15` | 4 B | `size` / `hash[4:8]` | 时间戳模式下存 `.py` 字节长度低 32 位；哈希模式下存 64 位 SipHash 后半段 |

三种校验模式取舍明确：默认的 timestamp 模式免读 `.py` 内容，但 Git checkout 或容器层时间戳漂移会导致只读容器每次启动在内存重编；checked-hash 模式（`compileall --invalidation-mode=checked-hash`）改用 64 位 SipHash 保障可复现构建，但加载时需读 `.py` 算哈希；unchecked-hash 模式默认信任 `.pyc` 而不触碰源码（可借 `--check-hash-based-pycs always` 覆写），最适合不可变只读容器镜像[[11]](https://docs.python.org/3/using/cmdline.html)[[17]](https://peps.python.org/pep-0552/)。

### 1.4 `sys.path[0]` 注入规则与 `-P` / `PYTHONSAFEPATH` 防线

`PathFinder` 先命中先返回的特性使 `sys.path[0]` 成为高危入口。默认启动时解释器会向 `sys.path[0]` 注入潜在不可信路径（优先级高于标准库）：`python script.py` 注入脚本目录，`python -m mod` 注入当前工作目录（CWD），`python -c` 与 REPL 注入空串 `""`（动态解析为 CWD）[[11]](https://docs.python.org/3/using/cmdline.html)。在 `/tmp` 或用户可写目录执行高权限 `python3 -m pip` 时，同目录下的恶意 `json.py` 或 `requests.py` 即可劫持导入实现代码执行。Python 3.11 为此新增 `-P` 选项与 `PYTHONSAFEPATH=1` 环境变量，启动时跳过向 `sys.path` 前置 `sys._path0`（彻底屏蔽环境变量与用户站点目录则使用 `-I` 孤立模式）[[11]](https://docs.python.org/3/using/cmdline.html)[[12]](https://docs.python.org/3/whatsnew/3.11.html)。

---

## 第 2 章 · 从全局导入锁到 `_ModuleLock`：模块锁、环路检测与父子锁序死锁

### 2.1 演进背景：全局导入锁为何在多线程时代失效

Python 3.2 及以前在 C 层只设一把全局导入锁：任一线程执行模块顶层代码期间，其他线程连导入完全无关的标准库模块都会被阻塞。若模块在顶层启动子线程并 `join()`，而子线程触发任何隐式导入（如首次调用 `datetime.strptime()` 懒导入 `_strptime`），立刻形成主线程持全局锁等子线程、子线程等全局锁的永久死锁。

Python 3.3 重构后，C 层 `_PyImport_AcquireLock()`（`Python/import.c:153`，底层 `_PyRecursiveMutex_Lock`，且 `fork()` 后经 `_PyImport_ReInitLock()` 更新线程 ID 以防 `gh-126688`）仅短持保护 `_module_locks` 弱引用表与 `find_spec()`；真正耗时的模块创建与 `exec_module()` 交由按模块全名分配的细粒度 `_ModuleLock` 串行化，互不相关的并发导入彻底解耦[[1]](https://github.com/python/cpython/blob/v3.15.3/Lib/importlib/_bootstrap.py)[[3]](https://github.com/python/cpython/blob/v3.15.3/Python/import.c)。

### 2.2 `_ModuleLock` 源码拆解：可重入计数、`_blocking_on` 与 DFS 破环

`Lib/importlib/_bootstrap.py`（第 140–389 行）的 `_ModuleLock` 围绕并发安全与死锁探测做了四处精密设计[[1]](https://github.com/python/cpython/blob/v3.15.3/Lib/importlib/_bootstrap.py)：

```python
# Lib/importlib/_bootstrap.py (CPython 3.15.3, lines 226-371, abridged)
class _ModuleLock:
    def __init__(self, name):
        self.lock = _thread.RLock()           # 保护本锁状态的可重入互斥锁
        self.wakeup = _thread.allocate_lock() # 等待他线程释放时的阻塞信号锁
        self.name = name
        self.owner = None
        self.count = []                       # 用 list.append/pop 代替整数：规避信号重入竞态
        self.waiters = []

    def acquire(self):
        tid = _thread.get_ident()
        with _BlockingOnManager(tid, self):
            while True:
                with self.lock:
                    if self.count == [] or self.owner == tid:
                        self.owner = tid
                        self.count.append(True)
                        return True
                    if self.has_deadlock():
                        raise _DeadlockError(f'deadlock detected by {self!r}')
                    if self.wakeup.acquire(False):
                        self.waiters.append(None)
                self.wakeup.acquire()
                self.wakeup.release()
```

四处工程细节直接决定着并发导入的正确性：
1. **可重入与原子列表计数**：`RLock` 与 `count` 允许单线程内经信号处理器、GC `__del__` 或单线程循环导入重入同一模块锁而不自锁；用列表 `append(True)`/`pop()` 计数规避信号中断破坏整数状态。
2. **双弱引用防内存泄漏**：`_module_locks` 存 `weakref.ref(lock, cb)`，模块加载完毕后自动回收锁并在回调里校验 `if _module_locks.get(name) is ref:` 防止 `bpo-31070` 误删新锁；`_blocking_on` 采用精简 `_WeakValueDictionary` 映射 `tid -> _List([lock, ...])`，防止线程退出后遗留等待列表泄漏（`gh-106176`）。
3. **等待图 DFS 环路探测（`_has_deadlocked()`）**：进入 `acquire()` 时先经 `_BlockingOnManager` 登记当前等待的 `self`。发现锁被他线程 `self.owner` 持有后，从 `candidate_ids=[self.owner]` 沿 `_blocking_on` 递归搜索：若能回到本线程 `target_id == tid`，立刻抛出 `_DeadlockError` 打破死锁环。
4. **`bpo-38091` 非目标环保护**：遍历到已访问过的 `tid in seen_ids` 但未抵达 `target_id` 时直接返回 `False`，避免检测函数自身在远处瞬态环上死循环（修复 `cpython#82272`）。

![多线程跨序导入在 _ModuleLock 上成环触发死锁](assets/19-import-system-lazy-imports/fig-03.svg)

### 2.3 `_DeadlockError` 退让与半初始化对象的隐蔽扩散

`_lock_unlock_module()` 与 `_find_and_load()` 在捕获 `_DeadlockError` 时采取「有条件退让」策略[[1]](https://github.com/python/cpython/blob/v3.15.3/Lib/importlib/_bootstrap.py)：
- 若目标模块已在 `sys.modules`（另一线程正处于 `exec_module` 中途、`_initializing == True`），则吞掉 `_DeadlockError` 并直接返回这个半初始化模块——这避免了进程永久挂死，却把未定义符号的隐患留给调用方，高并发下会随机爆出 `ImportError: cannot import name ... from partially initialized module` 或 `AttributeError`。
- 若目标模块尚未进入 `sys.modules`（`module is _NEEDS_LOADING`）或经 `_ModuleLockManager` 直接加锁（如 `importlib.reload()`），`_DeadlockError` 无法退让，直接穿透至业务代码[[23]](https://github.com/encode/django-rest-framework/issues/7078)。

此外，`_find_and_load()` 在快路径放行前还多做了一次 `if sys.modules.get(name) is not module:` 复检（第 1368 行）：若另一线程恰在导入失败清理 `del sys.modules[name]`，当前线程会递归重试，确保收到真实导入异常而非伪造错误。

### 2.4 父子包锁序难题：从 `gh-83065` 到 3.15.3 `_resolve_parents()` 的根治

细粒度 `_ModuleLock` 遗留了一道困扰 Python 3 长达七年的并发缺陷（`gh-83065` / `bpo-38884`）[[24]](https://github.com/python/cpython/issues/83065)：即便毫无循环导入，只要 `pkg/__init__.py` 写了 `from . import sub`，当线程 1 并发执行 `import pkg`、线程 2 并发执行 `import pkg.sub` 时，旧实现下线程 1 先锁 `pkg` 再等 `pkg.sub`，线程 2 先锁 `pkg.sub` 再等 `pkg`，锁序相反直接撞出 `_DeadlockError` 或 `ModuleNotFoundError`。

Python 3.15.0b1 通过 PR `#137196` 尝试以 `_HierarchicalLockManager` 修复该问题，在导入 `pkg.sub` 时把父包 `pkg` 的锁与 `pkg.sub` 锁一并扣押至 `pkg/sub.py` 执行结束。但 3.15.0 发布后立刻爆发 `gh-159963` 回归：父包早已初始化完成却仍被子模块扣着锁，导致两条无关包链 `(a, a.leaf)` 与 `(b, b.leaf)` 并发交叉导入时频发 `_DeadlockError`、虚假循环导入错甚至无异常永久挂起[[25]](https://github.com/python/cpython/issues/159963)。

![_resolve_parents 先解析祖先包解除父子锁序死锁](assets/19-import-system-lazy-imports/fig-04.svg)

CPython 3.15.3 改用 `Lib/importlib/_bootstrap.py`（第 1288–1344 行）的 `_resolve_parents(name, import_)` 彻底收口[[1]](https://github.com/python/cpython/blob/v3.15.3/Lib/importlib/_bootstrap.py)[[25]](https://github.com/python/cpython/issues/159963)：

```python
# Lib/importlib/_bootstrap.py (CPython 3.15.3, lines 1288-1305)
def _resolve_parents(name, import_):
    parts = name.split('.')
    for i in range(1, len(parts) - 1):
        ancestor = '.'.join(parts[:i])
        if _is_initializing(sys.modules.get(ancestor)):
            _lock_unlock_module(ancestor)   # 由外向内等待仍在初始化的祖先包
    parent = name.rpartition('.')[0]
    if parent:
        module = sys.modules.get(parent, _NEEDS_LOADING)
        if module is _NEEDS_LOADING or _is_initializing(module):
            _call_with_frames_removed(import_, parent)
```

`_find_and_load()` 在抢目标子模块锁之前先调 `_resolve_parents()`，同时守住两条不变量：没有线程会带着子锁去等父锁（根治 `gh-83065`）；父包一经初始化完毕立即放锁，执行子模块期间不再扣押父锁（根治 `gh-159963`）。

---

## 第 3 章 · 冻结模块与冷启动加速：3.11 冻结标准库、3.13 移除 `deepfreeze` 与 3.15 启动剖面

### 3.1 短生命周期进程的启动磁盘税

对 CLI、CI 测试分片与 Serverless 冷容器而言，每次启动 `python3` 都需按序加载 `importlib._bootstrap`、`codecs`、`io`、`abc`、`os`、`posixpath`、`stat`、`site` 等十余个启动必经模块。Python 3.10 及以前这些标准库全部落在磁盘 `Lib/` 下，每次进程拉起都要付出数十次 `stat`/`open`/`read` 系统调用，在冷页面缓存或容器叠层 FS 上浪费可观的启动时间[[12]](https://docs.python.org/3/whatsnew/3.11.html)。

### 3.2 `Python/frozen.c` 与 `struct _frozen`：3.15 的 29 项静态清单

冻结模块在构建 CPython 时由 `Tools/build/freeze_modules.py` 调用 `Programs/_freeze_module` 将核心标准库预编译为 `marshal` 字节数组 `_Py_M__<module>` 编入可执行文件，通过 `Include/cpython/import.h` 的 `struct _frozen`（含 `name`、`code`、非负 `size` 与 3.11 新增的 `is_package` 字段）暴露给 `FrozenImporter`[[3]](https://github.com/python/cpython/blob/v3.15.3/Python/import.c)[[4]](https://github.com/python/cpython/blob/v3.15.3/Python/frozen.c)。CPython 3.15.3 的 `Python/frozen.c` 共维护三组 29 个条目与 1 组别名表 `_PyImport_FrozenAliases`：

| 冻结表指针（`Python/frozen.c`） | 条目数 | 包含模块清单 | `-X frozen_modules=off` 行为 |
|---|---|---|---|
| `_PyImport_FrozenBootstrap` | 3 | `_frozen_importlib`、`_frozen_importlib_external`、`zipimport` | 始终启用（引导 import 所必需，不可关闭） |
| `_PyImport_FrozenStdlib` | 15 | 无 `site` 组（`abc`、`codecs`、`io`）；含 `site` 组（`_collections_abc`、`_sitebuiltins`、`genericpath`、`ntpath`、`posixpath`、`os`、`site`、`stat`）；交互组（`linecache`）；`-m` 组（`importlib.util`、`importlib.machinery`、`runpy`） | 默认启用；设 `off` 后返回 `FROZEN_DISABLED`，退回磁盘 `Lib/` |
| `_PyImport_FrozenTest` | 11 | `__hello__`、`__phello__`、`__phello__.ham.eggs`、`__hello_only__` 等 | 随 `use_frozen()` 控制，仅供测试套使用 |

两处 3.15 源码细节值得关注：其一，3.14.7 实测 `python3.14 -X importtime -c "pass"` 时未冻结的 `linecache` 在冷盘读取末尾单独耗去 25.3 ms（25,314 µs），3.15.3 已将 `linecache` 纳入 `_PyImport_FrozenStdlib` 抹平该尖刺；其二，`Tools/build/freeze_modules.py` 按 `gh-148750` 移出了 `encodings` 及其子模块，避免在 zipped stdlib 场景下部分冻结导致子模块导入失败。

加载时，`FrozenImporter.find_spec()` 仅查元数据，直到 `exec_module()` 才调用 `PyMarshal_ReadObjectFromString()` 解包代码对象，同时基于 `sys._stdlib_dir` 回填真实 `module.__file__` 保持回溯行号兼容[[1]](https://github.com/python/cpython/blob/v3.15.3/Lib/importlib/_bootstrap.py)。调试标准库源码时可传 `-X frozen_modules=off` 或 `PYTHON_FROZEN_MODULES=off`（3.13 新增环境变量）临时切回磁盘加载[[11]](https://docs.python.org/3/using/cmdline.html)。按 `calc/19.py` 复算 11 个 POSIX 启动冻结模块（基线 24.0 ms；磁盘 `.pyc` 0.48 ms/模块 vs 冻结解包 0.14 ms/模块）：总启动耗时由 29.28 ms 降至 25.54 ms，单次省 3.74 ms（降幅 12.8%），吻合 Python 3.11 官方公布的 10%–15% 收益[[12]](https://docs.python.org/3/whatsnew/3.11.html)。

### 3.3 `deepfreeze` 的兴起与退场（Python 3.11 → 3.13 `gh-108716`）

Python 3.11 曾在冻结模块之上叠加 `deepfreeze`（`deepfreeze.c`），将启动代码对象与常量直接生成为静态 C 结构体，连 `marshal` 反序列化也一并跳过[[12]](https://docs.python.org/3/whatsnew/3.11.html)。

![源码、pyc、冻结模块与 deepfreeze 启动代价对照](assets/19-import-system-lazy-imports/fig-05.svg)

但在 2023 年 8 月，Mark Shannon 在 `cpython#108716` 推动于 Python 3.13 移除了模块与代码对象的 `deepfreeze`，核心原因有四条[[22]](https://github.com/python/cpython/issues/108716)：
1. **构建成本畸高**：庞大的自动生成文件 `deepfreeze.c` 显著拉长编译与 debug 构建时间，且与 `make` 增量依赖难以兼容。
2. **代码对象在 VM 层可变**：PEP 659 自适应特化会就地改写字节码缓冲区，强行静态固化反而需要额外的初始化与修补层（`_PyStaticCode_Init`/`Fini`）。
3. **综合性能倒挂且阻碍 `.pyc` 优化**：`faster-cpython` 基准显示其整体略慢，并掣肘通用的 `.pyc` 快速加载路径。
4. **保留稳健折中**：3.13 至 3.15 回归轻量级普通冻结（静态 `marshal` 字节数组 + 运行时按需解包），仅将真正不可变的小整数与驻留串固化在二进制中（见 [PY-02](./02-int-float-str-bytes.md)）。

### 3.4 用 `-X importtime` 与 `-X importtime=2` 剖析冷启动

`-X importtime`（`PYTHONPROFILEIMPORTTIME=1`）在 `Python/import.c` 中对每次 `_find_and_load()` 打点，输出按依赖树缩进的 `self [us]` 与 `cumulative [us]` 两列耗时；Python 3.14 新增的 `-X importtime=2` 进一步在命中 `sys.modules` 缓存时输出 `import time: cached    | cached     | <name>`（`Python/import.c:346`），让藏在热函数循环里的重复局部 `import` 无所遁形[[3]](https://github.com/python/cpython/blob/v3.15.3/Python/import.c)[[11]](https://docs.python.org/3/using/cmdline.html)。因缩进计数器 `import_level` 为解释器共享状态，多线程并发导入时缩进可能错位，适合单线程冷启动画像。

---

## 第 4 章 · 从 PEP 690 到 PEP 810：Python 3.15 显式 `lazy import` 的对象布局、字节码与线程安全

### 4.1 为什么 PEP 690 被拒而 PEP 810 以 4–0 全票获批

冻结标准库只覆盖解释器自身 15 个模块，面对应用动辄数百上千个业务与第三方依赖无能为力。2022 年 4 月，Meta 工程师基于 Instagram Cinder 分支提出 PEP 690（Lazy Imports），试图通过 `-L` 全局开关把普通 `import` 静默改为延迟加载并侵入 `PyDictObject` 查找路径；尽管实测 CLI 提速高达 70%、内存降 40%，指导委员会仍于 2022 年 12 月以「引发社区立即/延迟双生态分裂、三方库测试矩阵翻倍、导入副作用与异常失控及核心字典复杂度攀升」为由正式否决[[18]](https://peps.python.org/pep-0690/)[[19]](https://discuss.python.org/t/pep-690-lazy-imports-again/19661)。

2025 年 10 月，Pablo Galindo Salgado、Germán Méndez Bravo、Thomas Wouters、Dino Viehland 等提交 PEP 810（Explicit lazy imports）[[20]](https://peps.python.org/pep-0810/)，同年 11 月 3 日获指导委员会 4–0 全票通过（作者之一 Pablo 回避）并在 Python 3.15 交付[[13]](https://docs.python.org/3/whatsnew/3.15.html)[[21]](https://discuss.python.org/t/pep-810-explicit-lazy-imports/104131)。PEP 810 用三条克制设计化解了全部顾虑：默认立即、按软关键字 `lazy` 或 `__lazy_modules__` 显式开启；不改动 `dict` 核心结构，改用公开代理 `types.LazyImportType` 加字典观察者实现热路径零税；编译期把 `lazy` 严格限定在模块顶层且在 `try` 块之外。

### 4.2 精确语法、`IMPORT_NAME` 低 2 位编码与全局控制面

核查 `Grammar/python.gram`（第 227–245、1457–1460 行），`lazy` 是软关键字（仍可作变量名），语法仅允许写于模块顶层导入语句最前端：`lazy import json`、`lazy from pathlib import Path`；而 `from json lazy import loads`、`lazy from math import *`、`lazy from __future__ import ...` 以及函数、类体、`try`/`except`/`finally` 块内的 `lazy` 一律在编译期抛 `SyntaxError`[[13]](https://docs.python.org/3/whatsnew/3.15.html)。

`Python/codegen.c`（第 2936–3014 行）与 `Python/bytecodes.c`（第 3456–3492 行）没有新增字节码，而是复用 `IMPORT_NAME` 的 `oparg` 低 2 位编码导入模式（高位 `oparg >> 2` 为名称索引）[[8]](https://github.com/python/cpython/blob/v3.15.3/Python/bytecodes.c)：

```c
// Python/bytecodes.c (CPython 3.15.3, lines 3456-3476)
inst(IMPORT_NAME, (level, fromlist -- res)) {
    PyObject *name = GETITEM(FRAME_CO_NAMES, oparg >> 2);
    PyObject *res_o;
    if (!(oparg & 0x02)) {
        res_o = _PyEval_LazyImportName(tstate, BUILTINS(), GLOBALS(),
                        LOCALS(), name,
                        PyStackRef_AsPyObjectBorrow(fromlist),
                        PyStackRef_AsPyObjectBorrow(level),
                        oparg & 0x01);
    } else {
        res_o = _PyEval_ImportName(tstate, BUILTINS(), GLOBALS(),
                        LOCALS(), name,
                        PyStackRef_AsPyObjectBorrow(fromlist),
                        PyStackRef_AsPyObjectBorrow(level));
    }
    DECREF_INPUTS();
    ERROR_IF(res_o == NULL);
    res = PyStackRef_FromPyObjectSteal(res_o);
}
```

三种 `oparg & 0x03` 语义一目了然：
- **`0b00`（0）**：模块顶层普通导入。在 `_PyEval_LazyImportName()` 中依次检查全局模式（`PyImport_LAZY_ALL`）与模块内 `__lazy_modules__` 兼容列表（`Python/ceval.c:3114`），皆不命中则回落立即导入。
- **`0b01`（1）**：显式 `lazy import` / `lazy from`。直接进入延迟创建路径，但仍受 `sys.set_lazy_imports_filter()` 否决权约束。
- **`0b10`（2）**：强制立即导入（函数/类/`try` 块内或 `import *`）。字节码层直接跳过延迟逻辑，即便开启 `-X lazy_imports=all` 也能保护 `try: import uvloop except ImportError:` 等可选依赖探测惯用法。

跨版本库可在模块顶层定义 `__lazy_modules__ = ["json", "pathlib"]`，Python 3.14 及更早版本安全忽略该列表，3.15+ 自动按 PEP 810 延迟对应普通导入。全局控制面提供 `-X lazy_imports=normal|all`、`PYTHON_LAZY_IMPORTS`、`sys.set_lazy_imports()`/`get_lazy_imports()` 与三参过滤器 `sys.set_lazy_imports_filter(fn(importing, imported, fromlist) -> bool)`——过滤器在执行 `import` 当下运行，返回 `False` 可将任意延迟导入强制拉回立即加载[[3]](https://github.com/python/cpython/blob/v3.15.3/Python/import.c)[[13]](https://docs.python.org/3/whatsnew/3.15.html)。对 `lazy import pkg.sub` 只绑顶层名 `pkg` 的情况，`_PyImport_LazyImportModuleLevelObject()` 将 `sub` 记入 `interp->imports.lazy_pending_submodules`，直到首次读取 `pkg.sub` 时由 `_Py_module_getattro_impl()` 调 `_PyImport_TryLoadLazySubmodule()` 按需加载子模块[[6]](https://github.com/python/cpython/blob/v3.15.3/Objects/moduleobject.c)。

### 4.3 `PyLazyImportObject` 72 B 内存布局与零热路径特化

`Objects/lazyimportobject.c`（第 17–31 行）定义了 `PyLazyImportObject`（Python 暴露为 `types.LazyImportType`）[[5]](https://github.com/python/cpython/blob/v3.15.3/Objects/lazyimportobject.c)：

```c
// Objects/lazyimportobject.c (CPython 3.15.3, lines 17-31)
typedef struct {
    PyObject_HEAD
    PyObject *lz_builtins;   // 根占位符持有 builtins 映射；投影占位符为 NULL
    PyObject *lz_from;       // 根存绝对模块名 str；投影指向上游 PyLazyImportObject
    PyObject *lz_attr;       // 根存原始 fromlist；投影存目标属性名 str
    PyCodeObject *lz_code;   // 声明所在代码对象（失败时供 PyCode_Addr2Line 回溯行号）
    int lz_instr_offset;     // 声明字节码偏移
    int lz_active;           // 标记根已被访问，其待定子模块按导入语义按需解析
} PyLazyImportObject;
```

![PyLazyImportObject 以 72 B 代理链延后加载](assets/19-import-system-lazy-imports/fig-06.svg)

按 `calc/19.py` 核对 LP64 内存剖面：
- **标准构建（`!Py_GIL_DISABLED`）**：`PyObject_HEAD`（16 B）+ 4 指针（32 B）+ 2 个 `int`（8 B）= 56 B，加上 `Py_TPFLAGS_HAVE_GC` 前置 16 B `PyGC_Head`，单对象总计恰为 72 B。
- **Free-Threaded 构建（`Py_GIL_DISABLED`）**：无独立 `PyGC_Head`，32 B 对象头 + 40 B 载荷 = 同样恰为 72 B。
- **根/投影链与内存收益**：`lazy from pkg.mod import a, b, c` 创建 1 个根占位符与 3 个投影占位符（`Python/bytecodes.c:3481`），合计 $`4 \times 72 = 288\,\text{B}`$；若 `pkg.mod` 已初始化完成，`_PyEval_LazyImportFrom()` 会直接取出已加载属性而不建投影；未加载时仅读取 `a` 只会解析 `fromlist=("a",)`。按 `calc/19.py` 复算，1,000 个未触发代理仅占 70.31 KiB，对比立即加载 1,000 个均占 80 KiB 的模块（78.12 MiB）节省 99.91% 堆空间。

零热路径开销由三处源码联动保障：
1. **未物化前拒绝内联缓存**：`Python/specialize.c` 在 `specialize_module_load_attr_lock_held()`（第 421 行）与 `_Py_Specialize_LoadGlobal()` 调用的 `specialize_load_global_lock_held()`（第 1371、1414 行）发现槽位为 `PyLazyImportObject` 时，以 `SPEC_FAIL_ATTR_MODULE_LAZY_VALUE` 放弃特化[[7]](https://github.com/python/cpython/blob/v3.15.3/Python/specialize.c)。
2. **字典观察者瞬时失效缓存**：`Objects/moduleobject.c:204` 注册保留观察者 `module_dict_watcher`（`MODULE_WATCHER_ID`），一旦模块字典修改已有键并写入新代理对象，立刻调 `_PyDict_ClearKeysVersionLockHeld()` 清空键版本号，迫使旧特化指令退化重检[[6]](https://github.com/python/cpython/blob/v3.15.3/Objects/moduleobject.c)。
3. **物化后全速特化**：代理替换为真实对象后，自适应特化器立刻生成 `LOAD_GLOBAL_MODULE` / `LOAD_ATTR_MODULE`，热循环中读取该变量不再执行一次 `PyLazyImport_CheckExact()`。

### 4.4 物化状态机、无 GIL 临界区 CAS 与异常/副作用边界

首次经 `LOAD_GLOBAL`、`LOAD_NAME`、`LOAD_FROM_DICT_OR_GLOBALS` 或 `_Py_module_getattro_impl()` 读到代理时，触发 `_PyLazyImport_Reify(tstate, placeholder, name, namespace)`（`Objects/lazyimportobject.c:670`）[[5]](https://github.com/python/cpython/blob/v3.15.3/Objects/lazyimportobject.c)。

![PEP 810 代理从延迟绑定、CAS 物化到特化零开销](assets/19-import-system-lazy-imports/fig-07.svg)

状态机在源码层守住了五条关键不变量：
1. **线程本地环路自检与 `ImportCycleError`**：`_PyThreadStateImpl` 维护私有集合 `ts->lazy_imports`，解析前检验 `_PyLazyImport_IsResolving()`，若同一线程递归重入同一未完成代理，立刻抛出 Python 3.15 新增内置异常 `ImportCycleError`（`ImportError` 子类，`Objects/exceptions.c:2025`），退出时从集合移除并在归空时 `PySet_Clear()` 释放容量。
2. **无 GIL 并发安全的临界区 CAS 替换**：多线程同时触发同一代理时，先经 `_ModuleLock` 串行执行目标模块一次，返回后对模块字典调用 `Objects/dictobject.c:3109` 的 `_PyDict_ReplaceItemIf(namespace, name, placeholder, value)`——在 `Py_BEGIN_CRITICAL_SECTION(op)` 每字典细粒度临界区内原子比对槽位是否仍指向原 `placeholder`，仅匹配时写回真实对象。这既保证 `python3.15t` 下零数据竞争，又防止覆盖期间被用户重绑的新值；只读命名空间（如 `frozendict`）则直接返回物化结果而不尝试写回。
3. **双定位异常归因**：物化失败时，`lazy_import_add_exception_cause()`（第 300 行）凭 `lz_code` 与 `lz_instr_offset * 2` 调用 `PyCode_Addr2Line()` 还原声明文件与行号：原异常无 `__cause__`/`__context__` 时挂上指向声明行的 `ImportError` 作为 `__cause__`；已有异常链时则以 `add_note()` 附加 `"lazy import of '<name>' declared in <func> at <file>:<line>"`，让排障者同时看见调用点与声明点。
4. **失败可重试**：物化抛错后代理仍保留在原字典槽位中不被清除，补齐环境或 `sys.path` 后再次访问可重新解析[[9]](https://docs.python.org/3/reference/import.html)。
5. **内省绕过与副作用后移**：直接读 `globals()['m']`、`mod.__dict__['x']`、迭代字典或调 `dir(mod)` 不会触发物化，返回原始 `types.LazyImportType`（可手动调 `.resolve()`）；直调 `__import__()` 或 `importlib.import_module()` 始终立即加载；未物化模块名记录于 `sys.lazy_modules` 而非 `sys.modules`，物化完成后再移出 `sys.lazy_modules`。

### 4.5 延迟导入方案横向对照与选型树

| 方案 | 语法与覆盖粒度 | 启动收益 | 热路径开销 | 线程安全与异常归因 | 适用版本与边界 |
|---|---|---|---|---|---|
| 函数内局部 `import` | 任意语句，按调用点下沉 | 高（按需跳过） | 每次调用查 `sys.modules`（`-X importtime=2` 可见） | 天然安全；破坏顶层依赖视图与静态注解 | 全版本；适合旧版低频分支 |
| `importlib.util.LazyLoader` | 仅限 `import mod`，`from` 立即触发 | 中（需自写 `Finder`） | 首次访问换回 `ModuleType`，之后零开销 | 内置每模块 `RLock`，无声明行追溯 | 3.5+；配置繁琐，业务少用[[10]](https://docs.python.org/3/library/importlib.html) |
| PEP 690（已否决） | `-L` 全局隐式覆盖全部 `import` | 极高（40%–70%） | 侵入 `dict` 核心查找，维护成本高 | 全局隐式导致三方库副作用与异常失控 | 仅 Meta Cinder，未入上游 |
| PEP 810（3.15 正式） | `lazy import`/`lazy from`、`__lazy_modules__`、`-X lazy_imports=all` + filter | 极高（每代理仅 72 B） | 物化前禁特化，物化后 `LOAD_GLOBAL_MODULE` 零检查 | 临界区 CAS + `ImportCycleError` + 双定位异常链 | 3.15+；借 `__lazy_modules__` 兼容旧版 |

![冷启动治理按副作用与版本边界选定延迟策略](assets/19-import-system-lazy-imports/fig-08.svg)

按上述决策树收敛时守住一条底线：无副作用的冷分支重型依赖优先用显式 `lazy import` 或 `__lazy_modules__`；依赖导入期注册插件、打补丁或初始化全局状态的模块维持立即导入，或在 `sys.set_lazy_imports_filter()` 中返回 `False` 豁免，避免无审计开启 `-X lazy_imports=all`。

---

## 第 5 章 · 典型故障与公开事故：模块锁死锁、大仓冷启动泥潭与搜索路径劫持

### 5.1 【公开事故】Django REST Framework `#7078` 与 CPython 3.15.0 `gh-159963`：多线程 `_ModuleLock` 死锁与父子锁序回归（2019 年 12 月 / 2026 年 10 月）

- **时间与组织**：首起案例于 2019 年 12 月 6 日报至 `encode/django-rest-framework#7078`[[23]](https://github.com/encode/django-rest-framework/issues/7078)，上游根源长期追踪于 `python/cpython#83065`（`bpo-38884`，2019 年 11 月至 2026 年 4 月以 PR `#137196` 关闭）[[24]](https://github.com/python/cpython/issues/83065)；2026 年 10 月 20 日，Python 核心开发者 Gregory P. Smith（`gpshead`）针对 3.15.0 回归提交 `python/cpython#159963`，5 天后修复并回迁至 3.15 维护版[[25]](https://github.com/python/cpython/issues/159963)。
- **现象**：在 DRF `#7078` 中，Django 2.2 线程化 `StatReloader` 或 `django-channels` 启动期频现未捕获的 `_frozen_importlib._DeadlockError: deadlock detected by _ModuleLock('django.test.signals')`，路径穿过 `rest_framework/templatetags/rest_framework.py` → `renderers.py` → `django.test.client` → `django.test.signals`（该 issue 至今仍写在 CPython 3.15.3 `Lib/importlib/_bootstrap.py:344` 注释中）[[1]](https://github.com/python/cpython/blob/v3.15.3/Lib/importlib/_bootstrap.py)[[23]](https://github.com/encode/django-rest-framework/issues/7078)。七年后，3.15.0b1 引入的 `_HierarchicalLockManager` 又触发 `gh-159963` 回归：`cryptography`、`protobuf`、`pyasn1` 等并无循环依赖的包在多线程首次并发导入时爆出 `_DeadlockError`、虚假半初始化 `ImportError`，甚至在子模块体与外部线程同步时无异常永久挂起[[25]](https://github.com/python/cpython/issues/159963)。
- **根因与修复**：两代故障共享包层级的并发锁序矛盾——旧版未解析父包先抢子锁导致锁序相撞；3.15.0 在子模块执行全程扣押父包锁导致跨包链互锁。CPython 3.15.3 通过 PR `#159965`/`#160630` 改用抢子锁前先序释放的 `_resolve_parents()`，并统一 `importlib.import_module()` 的跨线程循环退让行为完成根治[[25]](https://github.com/python/cpython/issues/159963)。应用侧仍需在主线程启动工作线程池前完成核心包预导入。

### 5.2 【公开事故】Meta / Instagram 28,000 模块单体冷启动与循环导入困局：Cinder 延迟导入实战与 PEP 690 → PEP 810 演进（2022 年 1 月–2026 年 10 月）

- **时间与组织**：2022 年 1 月 Meta 在数千台生产与开发主机全面部署 Instagram Server 延迟导入，2022 年 6 月 15 日由 Germán Méndez Bravo 公开复盘[[26]](https://developers.facebook.com/blog/post/2022/06/15/python-lazy-imports-with-cinder/)；2024 年 1 月 18 日 Meta 工程博客公布 ML 与 Jupyter 场景数据[[27]](https://engineering.fb.com/2024/01/18/developer-tools/lazy-imports-cinder-machine-learning-meta/)，一线经验直接推动了 PEP 690（2022）到 PEP 810（2025–2026）的演进[[18]](https://peps.python.org/pep-0690/)[[20]](https://peps.python.org/pep-0810/)。
- **痛点与线上影响**：Instagram Server 这座大型 Django 单体每次冷启动都会级联导入约 28,000 个模块，绝大部分启动耗时耗在解析导入与构造类/函数对象上；同时深层耦合的立即导入图谱令循环导入频发并多次直接引发线上故障——甚至微调两行 `import` 顺序就会在远端引爆循环异常，手工为 `Django Urls`、`Notifications`、`Observers` 写懒加载既脆弱又跟不上代码迭代[[26]](https://developers.facebook.com/blog/post/2022/06/15/python-lazy-imports-with-cinder/)。
- **治理收益与转向**：借助 Cinder 延迟导入，Instagram Server 实际加载模块数缩减约 12 倍（按 28,000 模块口径仅载入约 2,333 个，跳过约 25,667 个、占比 91.7%，见 `calc/19.py`），开发热重载耗时 p50 降约 70%、p90 降约 60%，同步减少假性循环导入；其他服务与 CLI 内存省 20%–40%、启动最高提速 70%；ML 训练首批次 TTFB 最高缩短 40%、Jupyter 内核启动提速 20%[[26]](https://developers.facebook.com/blog/post/2022/06/15/python-lazy-imports-with-cinder/)[[27]](https://engineering.fb.com/2024/01/18/developer-tools/lazy-imports-cinder-machine-learning-meta/)。因 PEP 690 的全局隐式方案存在分裂社区风险被否决，社区最终经 PEP 810 的显式 `lazy` 与 72 B 代理对象将这一红利安全纳入 Python 3.15 主线[[19]](https://discuss.python.org/t/pep-690-lazy-imports-again/19661)[[21]](https://discuss.python.org/t/pep-810-explicit-lazy-imports/104131)。

### 5.3 【公开事故】Windows CPython 搜索路径劫持（CVE-2026-12003 与 CVE-2020-15801）：`VPATH` 标志文件回退与 `._pth` 失效（2020 年 7 月 / 2026 年 6 月）

- **时间与组织**：CVE-2020-15801 上报于 2020 年 7 月 15 日（`python/cpython#85476` / `bpo-41304`，CVSS v3.1 评分 9.8 Critical）[[30]](https://github.com/python/cpython/issues/85476)；CVE-2026-12003 由 CPython Windows 维护者 Steve Dower（`zooba`）于 2026 年 6 月 16 日经 `python/cpython#151544` 与 PSF `security-announce` 披露（CVSS v4.0 评分 5.3 Medium，影响 `< 3.11.16`、`3.12.0–3.12.13`、`3.13.0–3.13.14`、`3.14.0–3.14.6` 与 `3.15.0a1–3.15.0b2`）[[28]](https://github.com/python/cpython/issues/151544)[[29]](https://mail.python.org/archives/list/security-announce@python.org/thread/JIFOBO7UX3LY4VJKJUOKYJV62CFR2IRH/)。
- **漏洞机制与修复**：在 CVE-2020-15801 中，Windows Python 3.8.4 因 `PC/getpathp.c` 返回值取反缺陷忽略了用于锁死 `sys.path` 白名单的 `python38._pth` 文件，允许从任意外部目录加载代码（3.8.5 修复）[[30]](https://github.com/python/cpython/issues/85476)。在 CVE-2026-12003 中，为支持源码树内直接运行，Windows 构建在 `getpath.py` 中硬编码了 `VPATH = ..\..` 以回退查找 `Modules/setup.local`；当旧版 EXE 安装包安装到默认系统目录（如 `C:\Program Files\Python314\`）时，`..\..\Modules\setup.local` 逃逸出受保护目录落到了低权限用户可建目录的 `C:\Modules\setup.local`。攻击者只需预先放置 `C:\Modules\setup.local` 与恶意 `C:\Lib\`，即可诱导高权限 Python 进程误判源码树并改写 `sys.path` 指向 `C:\Lib\` 实现本地提权。上游经 PR `#151545` 删除了 `%VPATH%/Modules/Setup.local` 回退（3.15.0b3 及 3.15.3 已免疫），生产环境同时配合 `-P` / `PYTHONSAFEPATH=1` 守住搜索路径防线[[28]](https://github.com/python/cpython/issues/151544)[[29]](https://mail.python.org/archives/list/security-announce@python.org/thread/JIFOBO7UX3LY4VJKJUOKYJV62CFR2IRH/)。

### 5.4 【示意】400 模块 CLI 与 Serverless 工作器的冷启动收益及异常后移算例

以下为按机制构造的示意场景，数字为算例（全部由 `calc/19.py` 复算产出），不对应任何真实公司。

某数据处理团队维护一套含 400 个模块的多子命令 Python CLI 与 Serverless 短任务工作器：15 个启动标准库 + 385 个应用与第三方模块（含 25 个靠导入副作用注册处理器的插件模块）。解释器与内建模块基线 18.0 ms / 22.0 MiB；15 个标准库走磁盘 `.pyc` 均耗 0.48 ms、走冻结表均耗 0.14 ms（每模块 40 KiB）；385 个应用模块热 `.pyc` 均耗 0.85 ms / 95 KiB；每个未触发 PEP 810 代理耗 2 µs（0.002 ms）/ 72 B。高频短调用仅触达其中 45 个应用模块（占比 11.7%）。

![400 模块冷启动下显式 lazy 压降 83% 启动耗时](assets/19-import-system-lazy-imports/fig-09.svg)

| 部署策略（`calc/19.py`） | 实际加载模块数 | 未触发代理数 | 冷启动耗时 | 相对基线 B 耗时 | 常驻 RSS | 相对基线 B 内存 |
|---|---|---|---|---|---|---|
| 策略 A：立即导入 + `-X frozen_modules=off` | 400 | 0 | 352.4 ms | 慢 1.4% | 58.3 MiB | 0.0% |
| 策略 B：立即导入 + 默认冻结（3.15 基线） | 400 | 0 | 347.4 ms | 基准 | 58.3 MiB | 基准 |
| 策略 C：冷分支显式 `lazy import`（保 45 核心模块） | 60 | 340 | 59.0 ms | 节省 83.0% | 26.8 MiB | 节省 54.0% |
| 策略 D：`-X lazy_imports=all` + filter 保 25 插件 | 85 | 315 | 80.2 ms | 节省 76.9% | 29.1 MiB | 节省 50.1% |

算例清晰标出两条边界：第一，策略 B 仅较策略 A 省 5.0 ms（1.4%），340 个未用应用模块白耗 $`340 \times 0.85 = 289.0\,\text{ms}`$ 与 31.5 MiB，只有策略 C 用显式 `lazy import` 跳过冷分支才能将启动压至 59.0 ms（省 83.0%）与 26.8 MiB（省 54.0%）；第二，若镜像误删月度导出子命令依赖，策略 B 启动第 1 秒即拦截发布，而策略 C 下健康检查全部绿灯放行、直到月末才在业务窗口报错；策略 D 若漏把 25 个插件写进 filter 豁免，插件表会静默为空。因此 CI 全量强制物化冒烟与延迟导入缺一不可。

---

## 第 6 章 · Runbook：import 性能诊断、模块锁防死锁、搜索路径加固与 PEP 810 灰度上线

- [ ] **采集单线程冷启动导入画像（`-X importtime`）**：执行 `python3.15 -X importtime -c "import app" 2> importtime.log` 并按 `cumulative` 倒序筛查 Top 20[[11]](https://docs.python.org/3/using/cmdline.html)；CLI/Serverless 总导入超 150 ms 或单依赖超 30 ms 时列为延迟导入或拆依赖候选。
- [ ] **用 `-X importtime=2` 扫出热路径隐性重复导入**：在单线程压测入口设 `PYTHONPROFILEIMPORTTIME=2` 统计 `cached` 频次[[3]](https://github.com/python/cpython/blob/v3.15.3/Python/import.c)；单请求内同一模块命中 `cached` 超 50 次时，将函数内局部 `import` 上提至顶层（可配 `lazy import`）。
- [ ] **压控 `sys.path` 长度与 PEP 420 命名空间扫描税**：运行 `python3.15 -c "import sys; print(len(sys.path), sys.path)"` 核查路径数；超 20 项或含 NFS/EFS 挂载目录时清理冗余 `.pth`，并为内部高频子包补齐 `__init__.py`[[2]](https://github.com/python/cpython/blob/v3.15.3/Lib/importlib/_bootstrap_external.py)。
- [ ] **镜像构建期预编译 `.pyc` 并选定 PEP 552 模式**：在 Dockerfile 构建期执行 `python3.15 -m compileall -q --invalidation-mode=checked-hash /app`（不可变镜像可评估 `unchecked-hash`），验证只读运行期 `__pycache__` 命中率 100%[[17]](https://peps.python.org/pep-0552/)。
- [ ] **生产默认启用冻结标准库**：执行 `python3.15 -c "import _imp; print(_imp.is_frozen('os'), _imp.is_frozen('linecache'))"` 确认返回 `True True`[[4]](https://github.com/python/cpython/blob/v3.15.3/Python/frozen.c)；排查是否误留 `PYTHON_FROZEN_MODULES=off` 或 `-X frozen_modules=off`。
- [ ] **全量生产入口加固 `-P` / `PYTHONSAFEPATH=1`**：容器、Systemd、Cron 与高权限运维脚本统一注入 `PYTHONSAFEPATH=1` 或 `-P`（孤立脚本用 `-I`），用 `python3.15 -P -c "import sys; assert sys.flags.safe_path and '' not in sys.path"` 校验；Windows 确认升至免疫 CVE-2026-12003（3.14.7+ / 3.15.0b3+）且 `sys.path` 无低权限可写目录[[11]](https://docs.python.org/3/using/cmdline.html)[[28]](https://github.com/python/cpython/issues/151544)。
- [ ] **消除多线程 `_ModuleLock` 死锁风险**：确保所有 `Thread.start()` 与线程池任务提交均晚于模块顶层执行，并在主线程完成核心包预导入；遇并发导入挂起或 `_DeadlockError` 时升至含 `_resolve_parents()` 修复的 3.15.3+ 并借 `faulthandler` 抓取阻塞栈[[1]](https://github.com/python/cpython/blob/v3.15.3/Lib/importlib/_bootstrap.py)[[25]](https://github.com/python/cpython/issues/159963)。
- [ ] **动态生成源码后显式刷新 `FileFinder` 缓存**：运行期写出 `.py` 后紧接着导入的场景，落盘后立即调用 `importlib.invalidate_caches()`，消除同秒 `st_mtime` 未变导致的间歇性 `ModuleNotFoundError`[[10]](https://docs.python.org/3/library/importlib.html)。
- [ ] **按显式优先原则落地 PEP 810 `lazy import`**：3.15+ 服务优先对无副作用冷依赖用显式 `lazy import` / `lazy from`，需兼容 3.11–3.14 的库改在顶层声明 `__lazy_modules__`；将含注册副作用的 ORM、信号、子命令模块排除在延迟清单外[[13]](https://docs.python.org/3/whatsnew/3.15.html)。
- [ ] **全局模式 `-X lazy_imports=all` 配套过滤器护栏**：仅在验证充分的大仓评估全局模式，入口最先注册 `sys.set_lazy_imports_filter()` 对已知副作用包与核心框架返回 `False` 强制立即加载，并观测过滤器自身耗时[[13]](https://docs.python.org/3/whatsnew/3.15.html)。
- [ ] **CI 增设全量强制物化冒烟与环路门禁**：在 CI 测试入口通过 `sys.set_lazy_imports_filter(lambda *_: False)` 强制立即导入 `app` 并断言 `len(sys.lazy_modules) == 0`，把缺包错、`SyntaxError` 与 `ImportCycleError` 拦在合并之前[[5]](https://github.com/python/cpython/blob/v3.15.3/Objects/lazyimportobject.c)。
- [ ] **审计内省代码对 `types.LazyImportType` 的兼容**：遍历 `module.__dict__` 或 `globals()` 做插件发现、依赖注入或 `isinstance(v, types.ModuleType)` 校验的框架，增加 `isinstance(v, types.LazyImportType)` 判断并按需调 `v.resolve()`，避免把未物化 72 B 代理传入下游[[5]](https://github.com/python/cpython/blob/v3.15.3/Objects/lazyimportobject.c)[[9]](https://docs.python.org/3/reference/import.html)。

---

## 延伸阅读

- **本书相邻篇目**：
  - [PY-05｜编译与虚拟机｜PEG 解析器、AST、符号表与字节码编译管线](./05-peg-parser-ast-compiler.md) — 深入 `marshal` 序列化、`.pyc` 字节码生成与 `Python/codegen.c`。
  - [PY-07｜编译与虚拟机｜PEP 659 自适应特化、Tier 2 微操作与 Copy-and-Patch JIT](./07-adaptive-specializer-jit.md) — 拆解 `LOAD_GLOBAL_MODULE`、`LOAD_ATTR_MODULE` 与字典键版本失效。
  - [PY-13｜并发与并行｜GIL 演化、PEP 703 Free-Threading 与子解释器](./13-gil-free-threading-subinterp.md) — 详述 `Python/import.c` 在无 GIL 构建下校验 `Py_MOD_GIL_NOT_USED` 与回退状态机。
  - [PY-14｜并发与并行｜无 GIL 内部基石：偏向引用计数、QSBR 与细粒度临界区](./14-brc-qsbr-critical-sections.md) — 解析 `_PyDict_ReplaceItemIf()` 依赖的每对象临界区。
  - [PY-18｜内存与回收｜内存分配器：pymalloc 三层池、mimalloc 切换与 RSS 留存](./18-pymalloc-mimalloc-arenas.md) — 理解大规模模块导入对象图如何推高进程 RSS。
  - [PY-20｜生态、扩展与诊断｜C API、Stable ABI（abi3 / abi3t）、Buffer 协议与 Rust/C++ 扩展](./20-c-api-abi3-pyo3-extensions.md) — 衔接 `ExtensionFileLoader` 动态库加载与 PEP 489 多阶段初始化。
  - [PY-21｜生态、扩展与诊断｜打包、Wheel 二进制生态、venv 与现代解析器（pip / uv）](./21-packaging-wheel-venv-uv.md) — 了解 `site.py`、`pyvenv.cfg` 与 `.pth` 如何构造 `sys.path`。
- **兄弟系列在线对照**：
  - [SRE-Runtime](https://zyaochen.github.io/sre-runtime/) — 容器冷启动 SLO、镜像层缓存与多语言运行时启动治理视角。
  - [Go 源码长卷](https://zyaochen.github.io/go-source-scroll/) — 对照编译型语言静态包初始化顺序与零运行期路径扫描。
  - [Rust 源码长卷](https://zyaochen.github.io/rust-source-scroll/) — 对照编译期 crate 依赖解析与模块可见性模型。
  - [SRE-System](https://zyaochen.github.io/sre-system/) — 操作系统 VFS、dentry 缓存、OverlayFS 与 `stat`/`open` 开销。

## 参考文献

[1] CPython Core Developers. CPython 3.15.3 `Lib/importlib/_bootstrap.py` (2026) [https://github.com/python/cpython/blob/v3.15.3/Lib/importlib/_bootstrap.py](https://github.com/python/cpython/blob/v3.15.3/Lib/importlib/_bootstrap.py)

[2] CPython Core Developers. CPython 3.15.3 `Lib/importlib/_bootstrap_external.py` (2026) [https://github.com/python/cpython/blob/v3.15.3/Lib/importlib/_bootstrap_external.py](https://github.com/python/cpython/blob/v3.15.3/Lib/importlib/_bootstrap_external.py)

[3] CPython Core Developers. CPython 3.15.3 `Python/import.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Python/import.c](https://github.com/python/cpython/blob/v3.15.3/Python/import.c)

[4] CPython Core Developers. CPython 3.15.3 `Python/frozen.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Python/frozen.c](https://github.com/python/cpython/blob/v3.15.3/Python/frozen.c)

[5] CPython Core Developers. CPython 3.15.3 `Objects/lazyimportobject.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Objects/lazyimportobject.c](https://github.com/python/cpython/blob/v3.15.3/Objects/lazyimportobject.c)

[6] CPython Core Developers. CPython 3.15.3 `Objects/moduleobject.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Objects/moduleobject.c](https://github.com/python/cpython/blob/v3.15.3/Objects/moduleobject.c)

[7] CPython Core Developers. CPython 3.15.3 `Python/specialize.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Python/specialize.c](https://github.com/python/cpython/blob/v3.15.3/Python/specialize.c)

[8] CPython Core Developers. CPython 3.15.3 `Python/bytecodes.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Python/bytecodes.c](https://github.com/python/cpython/blob/v3.15.3/Python/bytecodes.c)

[9] Python Documentation. The import system — Python 3.15.3 Language Reference (2026) [https://docs.python.org/3/reference/import.html](https://docs.python.org/3/reference/import.html)

[10] Python Documentation. `importlib` — The implementation of `import` (2026) [https://docs.python.org/3/library/importlib.html](https://docs.python.org/3/library/importlib.html)

[11] Python Documentation. Command line and environment (`-P`, `-X importtime`, `-X frozen_modules`, `-X lazy_imports`) (2026) [https://docs.python.org/3/using/cmdline.html](https://docs.python.org/3/using/cmdline.html)

[12] Python Documentation. What's New In Python 3.11: Faster Startup & Frozen Imports (2022) [https://docs.python.org/3/whatsnew/3.11.html](https://docs.python.org/3/whatsnew/3.11.html)

[13] Python Documentation. What's New In Python 3.15: PEP 810 Explicit Lazy Imports (2026) [https://docs.python.org/3/whatsnew/3.15.html](https://docs.python.org/3/whatsnew/3.15.html)

[14] Just van Rossum, Paul Moore. PEP 302 – New Import Hooks (2002) [https://peps.python.org/pep-0302/](https://peps.python.org/pep-0302/)

[15] Eric V. Smith. PEP 420 – Implicit Namespace Packages (2012) [https://peps.python.org/pep-0420/](https://peps.python.org/pep-0420/)

[16] Eric Snow. PEP 451 – A ModuleSpec Type for the Import System (2013) [https://peps.python.org/pep-0451/](https://peps.python.org/pep-0451/)

[17] Benjamin Peterson. PEP 552 – Deterministic pycs (2017) [https://peps.python.org/pep-0552/](https://peps.python.org/pep-0552/)

[18] Germán Méndez Bravo, Carl Meyer. PEP 690 – Lazy Imports (2022) [https://peps.python.org/pep-0690/](https://peps.python.org/pep-0690/)

[19] Python Steering Council. PEP 690: Lazy Imports Again (Steering Council Rejection) (2022) [https://discuss.python.org/t/pep-690-lazy-imports-again/19661](https://discuss.python.org/t/pep-690-lazy-imports-again/19661)

[20] Pablo Galindo Salgado, Germán Méndez Bravo, Thomas Wouters, Dino Viehland, Brittany Reynoso, Noah Kim, Tim Stumbaugh. PEP 810 – Explicit lazy imports (2025) [https://peps.python.org/pep-0810/](https://peps.python.org/pep-0810/)

[21] Barry Warsaw (Python Steering Council). PEP 810: Explicit lazy imports (Acceptance) (2025) [https://discuss.python.org/t/pep-810-explicit-lazy-imports/104131](https://discuss.python.org/t/pep-810-explicit-lazy-imports/104131)

[22] Mark Shannon (CPython). Issue #108716: Remove deep-freezing of code objects and modules (2023) [https://github.com/python/cpython/issues/108716](https://github.com/python/cpython/issues/108716)

[23] Django REST Framework Contributors. Issue #7078: `_DeadlockError` on import of `django.test.signals` (2019) [https://github.com/encode/django-rest-framework/issues/7078](https://github.com/encode/django-rest-framework/issues/7078)

[24] CPython Contributors. Issue #83065 (bpo-38884): `__import__` is not thread-safe on Python 3 (2019–2026) [https://github.com/python/cpython/issues/83065](https://github.com/python/cpython/issues/83065)

[25] Gregory P. Smith (CPython). Issue #159963: 3.15 regression: concurrent first imports can fail or hang without any import cycle (2026) [https://github.com/python/cpython/issues/159963](https://github.com/python/cpython/issues/159963)

[26] Germán Méndez Bravo (Meta Engineering). Python Lazy Imports With Cinder (2022) [https://developers.facebook.com/blog/post/2022/06/15/python-lazy-imports-with-cinder/](https://developers.facebook.com/blog/post/2022/06/15/python-lazy-imports-with-cinder/)

[27] Meta Engineering. Lazy is the new fast: How Lazy Imports and Cinder accelerate machine learning at Meta (2024) [https://engineering.fb.com/2024/01/18/developer-tools/lazy-imports-cinder-machine-learning-meta/](https://engineering.fb.com/2024/01/18/developer-tools/lazy-imports-cinder-machine-learning-meta/)

[28] Steve Dower (CPython). Issue #151544: `[CVE-2026-12003]` In-tree search paths can be enabled without modifying install directory (2026) [https://github.com/python/cpython/issues/151544](https://github.com/python/cpython/issues/151544)

[29] Steve Dower (PSF Security-Announce). `[CVE-2026-12003]` In-tree (development) search paths can be enabled without modifying install directory (2026) [https://mail.python.org/archives/list/security-announce@python.org/thread/JIFOBO7UX3LY4VJKJUOKYJV62CFR2IRH/](https://mail.python.org/archives/list/security-announce@python.org/thread/JIFOBO7UX3LY4VJKJUOKYJV62CFR2IRH/)

[30] CPython Contributors. Issue #85476 (bpo-41304): `[CVE-2020-15801]` python 38 embed ignore `python38._pth` file on windows (2020) [https://github.com/python/cpython/issues/85476](https://github.com/python/cpython/issues/85476)

---

上一篇：[PY-18｜内存与回收｜内存分配器：pymalloc 三层池、mimalloc 切换与 RSS 留存](./18-pymalloc-mimalloc-arenas.md) · [目录](./README.md) · 下一篇：[PY-20｜生态、扩展与诊断｜C API、Stable ABI（abi3 / abi3t）、Buffer 协议与 Rust/C++ 扩展](./20-c-api-abi3-pyo3-extensions.md)
