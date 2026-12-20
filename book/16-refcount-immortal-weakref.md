# PY-16｜内存与回收｜引用计数、永生对象、弱引用与析构陷阱

> **一句话**：CPython 的即时引用计数用每次读访问写回 4 B 计数头的代价换取无 STW 的确定性释放；为消除这一写入在 Pre-fork 多进程与多核缓存行上引发的页复制与乒乓争用，CPython 沿 `gc.freeze()`（3.7）与 PEP 683 永生对象（3.12–3.15）逐层封堵写放大，同时借双向弱引用链表与 PEP 442 `tp_finalize` 状态机为缓存与析构划定安全边界。
>
> 🎯 **这篇文档解决什么问题**：讲清 64 位 `Include/refcount.h` 与 `Include/object.h` 的常规及无 GIL 双段计数布局与 Trashcan 护栏，量化 4 B 计数写入如何在 4 KiB 页触发 1,024 倍 CoW 放大并拆解 `gc.freeze()` 的护栏与盲区；讲清 CPython 3.15.3 如何用 `0x80000000` 与 `0xC0000000` 非对称哨兵隔离旧扩展误改计数、扩充 `-5..1024` 永生小整数池并新增 `PyUnstable_SetImmortal()`；拆解 `Objects/weakrefobject.c` 链表表头复用、127 槽分片锁及 3.15 移除 `PyWeakref_GetObject` 的演进；剖析 PEP 442 终结复活与 GC 任意点重入非可重入锁导致进程冻结的底层链条，并给出三起真实公开事故复盘、可复算网关模型与 12 条上线检查项。
>
> 使用方式：适合排查 Pre-fork 多进程 RSS 膨胀、多核原子引用计数热点、弱引用容器竞态或进程无报错锁死的 Python 与 C/Rust 扩展工程师。文中源码锚定 CPython 3.15.3，公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

- **结论 1（引用计数把只读访问变成内存写操作）**：CPython 在 LP64 标准构建下将 `ob_refcnt` 置为对象头首 4 B，每次传参、入栈与属性读取均伴随 `Py_INCREF` / `Py_DECREF` 改写[[1]](https://github.com/python/cpython/blob/v3.15.3/Include/refcount.h)[[2]](https://github.com/python/cpython/blob/v3.15.3/Include/object.h)。在 4 KiB 虚拟内存页上，单次 4 B 写入即触发 1,024 倍页复制放大（16 KiB 页为 4,096 倍，64 KiB 页达 16,384 倍）；每页密排 64 个对象时，子进程仅读 5% 共享对象就有 96.25% 概率弄脏整页，16 个 Pre-fork 进程共享 256 MiB 只读图会多耗 3,942.4 MiB 私有内存。
- **结论 2（`gc.freeze()` 只堵住 `PyGC_Head`，PEP 683 才堵住 `ob_refcnt`）**：Python 3.7 引入的 `gc.freeze()` 在标准构建中以 O(1) 链表合并将 `fork()` 前追踪对象迁入 `permanent_generation`[[7]](https://github.com/python/cpython/blob/v3.15.3/Python/gc.c)[[19]](https://docs.python.org/3/whatsnew/3.7.html)，无 GIL 构建则经 STW 遍历 mimalloc 堆置位 `_PyGC_BITS_FROZEN`[[8]](https://github.com/python/cpython/blob/v3.15.3/Python/gc_free_threading.c)。它消除了循环 GC 写脏页，却拦不住常规读路径上的 `ob_refcnt` 改写；直到 Python 3.12 落地 PEP 683 永生对象[[10]](https://peps.python.org/pep-0683/)[[20]](https://docs.python.org/3/whatsnew/3.12.html)，才首次实现物理层零写回只读共享（经寄存器分配调优后热路径回归压至约 2%）[[23]](https://engineering.fb.com/2023/08/15/developer-tools/immortal-objects-for-python-instagram-meta/)。
- **结论 3（CPython 3.15.3 永生哨兵为旧 ABI 预留 10.7 亿次缓冲）**：LP64 标准构建将 `_Py_IMMORTAL_MINIMUM_REFCNT` 设为 $`2^{31}`$（2,147,483,648）、初值 `_Py_IMMORTAL_INITIAL_REFCNT` 设为 $`3 \times 2^{30}`$（3,221,225,472），上下各留 $`2^{30}`$（约 10.74 亿次）容错区间抵御 pre-3.12 旧二进制扩展误增减[[1]](https://github.com/python/cpython/blob/v3.15.3/Include/refcount.h)。CPython 3.15.3 同步将静态永生小整数池扩至 `-5..1024` 共 1,030 个（旧版 262 个的 3.93 倍），并新增 `PyUnstable_SetImmortal()` 供 C 扩展受控永生化唯一引用对象[[3]](https://github.com/python/cpython/blob/v3.15.3/Objects/object.c)[[22]](https://docs.python.org/3/whatsnew/3.15.html)。
- **结论 4（弱引用双向链表复用表头，3.15 移除借用读取接口）**：每个 `PyWeakReference` 在 LP64 标准构建占 80 B（无 GIL 构建因 32 B 对象头与 `PyMutex *weakrefs_lock` 增至 88 B），无回调 `ref` 与 `proxy` 在目标链表表头全局复用，可把百万次重复弱引用的内存消耗压低两个数量级[[5]](https://github.com/python/cpython/blob/v3.15.3/Objects/weakrefobject.c)。无 GIL 构建用 127 槽质数分片锁配合 `_Py_TryIncref` 护航并发读取[[6]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_weakref.h)；Python 3.15 从公开 C API 移除易致悬空指针的 `PyWeakref_GetObject`，强制迁至返回强引用的 `PyWeakref_GetRef`[[18]](https://docs.python.org/3/c-api/weakref.html)[[22]](https://docs.python.org/3/whatsnew/3.15.html)。
- **结论 5（`__del__` 与弱引用回调的头号风险是 GC 任意点锁重入自锁）**：PEP 442 通过 `tp_finalize` 与 `_PyGC_FINALIZED` 解决了含 `__del__` 循环落入 `gc.garbage` 泄漏的痼疾，并明确复活对象二次死亡不再调用 `__del__`[[11]](https://peps.python.org/pep-0442/)[[3]](https://github.com/python/cpython/blob/v3.15.3/Objects/object.c)。但循环 GC 可在任何分配点同步抢占当前线程执行回调，Enthought / `ThreadPoolExecutor`[[25]](https://github.com/python/cpython/issues/65208)[[26]](https://github.com/python/cpython/issues/76757)、Sentry Python SDK[[29]](https://github.com/getsentry/sentry-python/issues/803) 与 Loguru[[30]](https://github.com/Delgan/loguru/issues/712) 均因此触发单线程重入非可重入锁导致进程冻结。

本篇沿全书四维展开：结构维度对照 LP64 下常规与无 GIL 对象头、永生哨兵区间、80 B / 88 B 弱引用节点及 127 槽分片锁表；时序维度追踪 Pre-fork CoW 页复制、`subtype_dealloc` 与循环 GC 终结复活顺序反转及单线程 GC 回调自锁链；成本维度量化 4 KiB / 16 KiB / 64 KiB 页写放大、表头复用收益与 16 路 Pre-fork 网关五形态物理内存；演进维度串起经典计数、PEP 205、PEP 442、`gc.freeze()` 到 PEP 683 与 Python 3.15 新规，并以三起公开事故、一组网关算例与 12 条 Runbook 收口。

![CPython 对象生命周期从计数迈向永生与安全终结](assets/16-refcount-immortal-weakref/fig-01.svg)

| 章节 | 回答的线上问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | Pre-fork 子进程只读大字典，为何 RSS 越跑越高 | 4 B `ob_refcnt` 改写、4 KiB 页 1,024× 写放大与 `gc.freeze()` | `/proc/<pid>/smaps_rollup`、`gc.get_freeze_count()` |
| 第 2 章 | 哪些对象永不触发计数写回，3.15 永生化接口有何边界 | PEP 683 非对称哨兵、`-5..1024` 静态池与 `PyUnstable_SetImmortal` | `sys._is_immortal()`、`sys.getrefcount()` |
| 第 3 章 | 弱引用缓存为何偶发竞态、不驱逐或高内存占用 | 双向链表表头复用、127 槽分片锁、`PyWeakref_GetRef` 与 `WeakValueDictionary` | `weakref.getweakrefcount()`、`gc.get_referrers()` |
| 第 4 章 | `__del__` 复活、静默吞错与关闭期报错背后是什么状态机 | PEP 442 `tp_finalize`、`_PyGC_FINALIZED` 与 `weakref.finalize` | `sys.unraisablehook`、`contextlib.ExitStack` |
| 第 5 章 | 真实团队如何在 CoW、弱引用回调与 `__del__` 上踩坑 | Instagram CoW 演进、Enthought 回调自锁、Sentry/Loguru 日志冻结 | `faulthandler`、`gdb`、`queue.SimpleQueue` |
| 第 6 章 | 上线前与故障时怎样守住共享内存与析构安全红线 | 12 条覆盖 CoW 共享率、永生泄漏、弱引用锁与终结审计的检查项 | `python3.15 -X dev`、`tracemalloc`、`memray` |

---

## 第 1 章 · 引用计数内核：`Py_INCREF`、`Py_DECREF`、缓存行乒乓与 `fork` CoW 雪崩

### 1.1 即时确定性回收、`ob_refcnt` 布局与防栈溢出护栏

与 Java HotSpot 或 Go 运行时依赖并发追踪式 GC 不同，CPython 以引用计数作为对象回收的主引擎，循环垃圾回收器仅负责兜底成环对象（分代与增量循环 GC 详见 [PY-17](./17-cyclic-gc-incremental.md)）。每个堆对象分配后由 `_Py_NewReference()` 将计数置为 1；变量绑定、容器入槽、函数传参与 C API 传递强引用调用 `Py_INCREF(op)`；作用域退出或覆盖绑定调用 `Py_DECREF(op)`。计数一旦跌至 0，当前线程立刻同步进入 `_Py_Dealloc(op)` 执行 `tp_dealloc` 释放内存。

这一设计带来两项工程红利：绝大多数无环短命对象（请求字典、临时字符串、字节码栈帧值）在离开作用域瞬间即归还分配器，内存峰值紧贴活跃工作集；释放工作细碎摊销到日常字节码执行流中，普通无环对象从不制造 Stop-The-World 停顿。

在 CPython 3.15.3 中，支撑这套计数的对象头按 64 位 LP64 标准构建与无 GIL（`Py_GIL_DISABLED`）构建分为两套对齐结构（`Include/object.h` 第 127–168 行）[[2]](https://github.com/python/cpython/blob/v3.15.3/Include/object.h)：

```c
// Include/object.h (CPython 3.15.3, LP64 小端)
#elif !defined(Py_GIL_DISABLED)
struct _object {
    union {
        int64_t ob_refcnt_full;   // 8 B 整词视图（便于 ARM64/Clang 单指令初始化）
        struct {
            uint32_t ob_refcnt;   // 低 4 B: 32 位引用计数与永生哨兵区间
            uint16_t ob_overflow; // 中 2 B: 溢出探测与兼容保留槽
            uint16_t ob_flags;    // 高 2 B: _Py_IMMORTAL_FLAGS (1<<0) / _Py_STATICALLY_ALLOCATED_FLAG (1<<2)
        };
    };
    PyTypeObject *ob_type;        // 8 B: 类型对象指针
};                                // 合计: 16 B
#else
struct _object {
    uintptr_t  ob_tid;            // 8 B: 归属 OS 线程 ID（0 表永生或已合并）
    uint16_t   ob_flags;          // 2 B: 静态分配 / 永生标志
    PyMutex    ob_mutex;          // 1 B: 每对象轻量互斥锁（Critical Sections）
    uint8_t    ob_gc_bits;        // 1 B: GC 追踪、_PyGC_BITS_FROZEN 与 _PyGC_BITS_DEFERRED
    uint32_t   ob_ref_local;      // 4 B: 归属线程非原子本地计数（UINT32_MAX 表永生）
    Py_ssize_t ob_ref_shared;     // 8 B: 跨线程原子共享计数（左移 2 位）+ 低 2 位状态标志
    PyTypeObject *ob_type;        // 8 B: 类型对象指针
};                                // 合计: 32 B
#endif
```

![64 位 PyObject 头部拆解常规与无 GIL 计数域](assets/16-refcount-immortal-weakref/fig-02.svg)

标准构建在不增加 1 B 对象头体积的前提下，将原 64 位计数词拆成 32 位计数加 16 位标志位；无 GIL 构建则将计数拆成非原子本地段 `ob_ref_local` 与原子共享段 `ob_ref_shared`（低 2 位编码 `_Py_REF_SHARED_INIT` = `0x0`、`_Py_REF_MAYBE_WEAKREF` = `0x1`、`_Py_REF_QUEUED` = `0x2`、`_Py_REF_MERGED` = `0x3`），使单线程访问避开跨核原子总线锁（偏向引用计数与合并队列见 [PY-14](./14-brc-qsbr-critical-sections.md)）[[1]](https://github.com/python/cpython/blob/v3.15.3/Include/refcount.h)。

追踪 `Include/refcount.h`（第 255–515 行）与 `Objects/object.c`（第 3300–3349 行），引用计数归零路径埋着三道关键护栏[[1]](https://github.com/python/cpython/blob/v3.15.3/Include/refcount.h)[[3]](https://github.com/python/cpython/blob/v3.15.3/Objects/object.c)：

1. **Stable ABI 与 `abi3t` 函数化**：启用 `Py_LIMITED_API` 或 PEP 803 的 `_Py_OPAQUE_PYOBJECT` 后，`Py_INCREF` / `Py_DECREF` 转发为 `_Py_IncRef()` / `_Py_DecRef()`（3.10+）或 `Py_IncRef()` / `Py_DecRef()` 函数调用；在 `_Py_OPAQUE_PYOBJECT` 或 `Py_LIMITED_API >= 3.13` / `3.14` 下，`Py_SET_REFCNT()`（3.13+）与 `Py_REFCNT()`（3.14+）亦转为函数，隔离对象头字段偏移变动[[17]](https://docs.python.org/3/c-api/refcounting.html)。
2. **`_Py_Dealloc()` 的 Trashcan 栈溢出熔断**：删除十万层嵌套链表或深层字典时，同步递归 `Py_DECREF` → `tp_dealloc` 会击穿 C 线程栈触发 SIGSEGV。CPython 3.15.3 在 `_Py_Dealloc()` 中检查 `_Py_RecursionLimit_GetMargin(tstate)`，一旦 `margin < 2 && (type->tp_flags & Py_TPFLAGS_HAVE_GC)`，便中止当场递归，调用 `_PyTrash_thread_deposit_object()` 把对象暂存线程级 Trashcan 队列，待调用栈退浅后再迭代排空[[3]](https://github.com/python/cpython/blob/v3.15.3/Objects/object.c)。这一延迟释放窗口直接影响弱引用判死逻辑（见第 3.2 节）。
3. **`Py_CLEAR()` 先置空再递减防重入 UAF**：在 C 扩展 `tp_dealloc` 或 `tp_clear` 中，若写成 `Py_XDECREF(self->child); self->child = NULL;`，当 `self->child` 计数归零触发自定义 `__del__` 或弱引用回调时，回调里的 Python 代码可能再次读取 `self->child` 并踩中半毁内存引发段错误。`Py_CLEAR(op)` 先拷贝原指针到临时变量、立即将槽位置为 `NULL`，再对旧指针执行 `Py_DECREF`，并用 `_Py_TYPEOF` 或 `memcpy` 规避严格别名误优化与参数二次求值[[1]](https://github.com/python/cpython/blob/v3.15.3/Include/refcount.h)[[17]](https://docs.python.org/3/c-api/refcounting.html)。

### 1.2 读操作变写操作：缓存行乒乓与 `fork()` Copy-on-Write 雪崩

即时引用计数最具破坏力的隐性成本藏在纯只读访问路径中。只要 Python 代码读取全局配置、查只读路由表、遍历缓存字典甚至返回 `None`，字节码执行器都会向目标对象头首 4 B（`ob_refcnt`）写入新值。进入多核线程并行或 Linux Pre-fork 多进程部署后，这一微写回在硬件缓存一致性与 OS 虚拟内存两层同时引爆放大：

- **多核 CPU 缓存行乒乓（MESI Cache-Line Bouncing）**：在 `Py_GIL_DISABLED` 多线程或多解释器并发下，多核同时对同一全局只读对象执行原子增减，导致对象头所在的 64 B 缓存行在各核 L1/L2 间反复触发 Shared → Modified → Invalidated 失效拉取，把并行只读退化为总线串行争用（[PY-13](./13-gil-free-threading-subinterp.md) 5.2 节中 NumPy 全局 `PyCapsule` 计数乒乓令 10 核测试慢了近 40%）。
- **Pre-fork 进程 Copy-on-Write（CoW）内存页雪崩**：Gunicorn、uWSGI 等 Python 容器惯用 Pre-fork 模型——主进程先加载全部模块、字节码与只读查找表，再调用 `os.fork()` 派生 $`W`$ 个工作进程。`fork()` 瞬间内核仅将父子虚拟页表标为只读并共享同一组物理页；任一子进程向某页写入哪怕 1 B，CPU 触发写保护缺页异常，内核分配新物理页、整页复制内容并改为私有可写。

![Pre-fork 子进程仅读共享对象仍触发 CoW 页复制](assets/16-refcount-immortal-weakref/fig-03.svg)

单次 4 B `ob_refcnt` 写入的页复制放大倍率等于页尺寸除以 4 B：x86-64 Linux 常见 4 KiB 页为 1,024 倍，Apple Silicon 16 KiB 页为 4,096 倍，部分 ARM64 Linux 内核 64 KiB 页达 16,384 倍。叠加上物理页对象共置效应——设每张 4 KiB 页平均密排 $`k = 64`$ 个对象（单对象含头平均 64 B），工作进程在请求中仅读取比例为 $`p`$ 的共享对象，该整页丧失跨进程共享的概率为：

$$
P_{\text{dirty}}(p, k) = 1 - (1 - p)^k
$$

按 `calc/16.py` 精确复算 16 个工作进程共享 256 MiB 预加载对象图（65,536 张 4 KiB 页）的额外私有内存开销：

| 子进程仅读对象占比 $`p`$（`calc/16.py`） | 单 4 KiB 页变脏概率（$`k = 64`$） | 16 进程额外私有内存开销 | 相对 256 MiB 共享图倍率 |
|---|---|---|---|
| 1% | 47.44% | 1,943.1 MiB（1.90 GiB） | 7.59x |
| 2% | 72.55% | 2,971.6 MiB（2.90 GiB） | 11.61x |
| 5% | 96.25% | 3,942.4 MiB（3.85 GiB） | 15.40x |
| 10% | 99.88% | 4,091.1 MiB（4.00 GiB） | 15.98x |
| 20% 或循环 GC 全量扫描 | 100.00% | 4,096.0 MiB（4.00 GiB） | 16.00x |

数据揭示了严峻的非线性断崖：子进程只读取共享堆里 5% 的对象，96.25% 的 4 KiB 页即被 `Py_INCREF` 击穿成私有副本；一旦子进程运行全量循环 GC，改写每个容器前置 `PyGC_Head`（`gc_prev` 复用作临时 `gc_refs`）更会把脏页率直接推向 100%，16 个进程瞬间多吃 4.00 GiB 物理内存。

### 1.3 `gc.freeze()` 的护栏与盲区

针对循环 GC 写脏 `PyGC_Head` 击穿 CoW 的问题，Instagram 团队于 2017 年 9 月提交 `cpython#75739`（原 `bpo-31558`），推动 Python 3.7 合入 `gc.freeze()`、`gc.unfreeze()` 与 `gc.get_freeze_count()`[[14]](https://docs.python.org/3/library/gc.html)[[19]](https://docs.python.org/3/whatsnew/3.7.html)[[24]](https://github.com/python/cpython/issues/75739)。

在 CPython 3.15.3 中，标准 GIL 构建与无 GIL 构建的 `_PyGC_Freeze()` 走完全不同的实现路径：

```c
// Python/gc.c (CPython 3.15.3, 标准 GIL 构建: O(1) 侵入式链表拼接)
void
_PyGC_Freeze(PyInterpreterState *interp)
{
    GCState *gcstate = &interp->gc;
    for (int i = 0; i < NUM_GENERATIONS; ++i) {
        gc_list_merge(GEN_HEAD(gcstate, i), &gcstate->permanent_generation.head);
        gcstate->generations[i].count = 0;
    }
}

// Python/gc_free_threading.c (CPython 3.15.3, 无 GIL 构建: STW 扫描 mimalloc 堆)
void
_PyGC_Freeze(PyInterpreterState *interp)
{
    struct visitor_args args;
    _PyEval_StopTheWorld(interp);
    GCState *gcstate = get_gc_state();
    gcstate->freeze_active = true;
    gc_visit_heaps(interp, &visit_freeze, &args);  // 逐块置位 op->ob_gc_bits |= _PyGC_BITS_FROZEN
    _PyEval_StartTheWorld(interp);
}
```

标准构建靠 `gc_list_merge()` 在 O(1) 时间内将各代容器整体并入 `permanent_generation.head` 并清零代计数[[7]](https://github.com/python/cpython/blob/v3.15.3/Python/gc.c)；无 GIL 构建取消了侵入式双链表，只能先 `_PyEval_StopTheWorld()` 再扫描 mimalloc 堆为存活对象置位 `_PyGC_BITS_FROZEN`[[8]](https://github.com/python/cpython/blob/v3.15.3/Python/gc_free_threading.c)。

工程落地 `gc.freeze()` 需守住三条边界：
1. **固定次序为“预加载完毕 → `gc.collect()` → `gc.freeze()` → `os.fork()`”**：先做一次全量收集清掉导入期临时循环垃圾，再冻结入永久代，防止死循环永久驻留基底内存。
2. **`gc.freeze()` 仅冻结循环 GC，不冻结 `ob_refcnt`**：如核心开发者 Benjamin Peterson 在 `cpython#75739` 指出的那样，子进程高频读取冻结对象时，常规 `Py_INCREF` / `Py_DECREF` 仍持续改写 `ob_refcnt` 并触发 CoW 缺页[[24]](https://github.com/python/cpython/issues/75739)；此外冻结对象计数归零时仍会被即时回收。
3. **退出期跳过循环扫描与大单进程收益**：永久代在解释器正常退出时跳过循环 GC，既避免子进程退出前夕写脏全页引发 OOM，也缩短非 Pre-fork 大单进程的 Full GC 停顿；副作用是永久代内带 `__del__` 的循环对象退出时不再触发终结器（必要时可先调 `gc.unfreeze()`）[[14]](https://docs.python.org/3/library/gc.html)[[24]](https://github.com/python/cpython/issues/75739)。

---

## 第 2 章 · PEP 683 永生对象：固定哨兵、静态单实例与 3.15 演进

### 2.1 从 3.12 初版到 3.15.3 饱和哨兵区间源码剖析

要封堵 `gc.freeze()` 之后残余的 `ob_refcnt` 写放大，同时为 PEP 684（独立子解释器 GIL）与 PEP 703（无 GIL 自由线程）消除全局单实例的跨核计数竞态，Eric Snow 与 Meta 工程师 Eddie Elizondo 提出 PEP 683 永生对象，并于 Python 3.12 合入主线[[10]](https://peps.python.org/pep-0683/)[[20]](https://docs.python.org/3/whatsnew/3.12.html)。

其最大工程挑战来自存量向后兼容：按 Python 3.11 及更早 Stable ABI 编译好的第三方 `.so` 扩展仍直接内联了老式 `op->ob_refcnt++` 与 `--op->ob_refcnt`，会在运行期无视哨兵直接增减 `Py_None` 或 `Py_True` 的计数。如果采用精确单点哨兵，旧扩展多减一次就令永生对象退化为凡人，多加一次更会让 32 位整数溢出回绕成 0 并现场释放 `Py_None`。

CPython 3.15.3 在 `Include/refcount.h`（第 23–75 行与第 270–428 行）以非对称饱和哨兵区间彻底化解这一风险[[1]](https://github.com/python/cpython/blob/v3.15.3/Include/refcount.h)：

```c
// Include/refcount.h (CPython 3.15.3, LP64 64 位标准构建)
#define _Py_IMMORTAL_INITIAL_REFCNT (3ULL << 30)   // 3,221,225,472 (0xC0000000)
#define _Py_IMMORTAL_MINIMUM_REFCNT (1ULL << 31)   // 2,147,483,648 (0x80000000)
#define _Py_STATIC_FLAG_BITS ((Py_ssize_t)(_Py_STATICALLY_ALLOCATED_FLAG | _Py_IMMORTAL_FLAGS))
#define _Py_STATIC_IMMORTAL_INITIAL_REFCNT \
    (((Py_ssize_t)_Py_IMMORTAL_INITIAL_REFCNT) | (_Py_STATIC_FLAG_BITS << 48))

static inline Py_ALWAYS_INLINE int _Py_IsImmortal(PyObject *op) {
    return _Py_CAST(int32_t, op->ob_refcnt) < 0;   // 检查低 32 位符号位，即 >= 2^31
}

static inline Py_ALWAYS_INLINE void Py_INCREF(PyObject *op) {
    uint32_t cur_refcnt = op->ob_refcnt;
    if (cur_refcnt >= _Py_IMMORTAL_INITIAL_REFCNT) { // >= 3 * 2^30 (0xC0000000) 跳过写回
        return;
    }
    op->ob_refcnt = cur_refcnt + 1;
}

static inline Py_ALWAYS_INLINE void Py_DECREF(PyObject *op) {
    if (_Py_IsImmortal(op)) {                        // >= 2^31 (0x80000000) 即跳过写回
        return;
    }
    if (--op->ob_refcnt == 0) {
        _Py_Dealloc(op);
    }
}
```

![PEP 683 用饱和哨兵区间隔离旧扩展误改计数](assets/16-refcount-immortal-weakref/fig-04.svg)

对照 `calc/16.py` 拆解这套非对称阈值的三重数学护栏：

1. **上下各留约 10.74 亿次错改容差**：永生对象初值钉在 32 位高位半区 `[2^31, 2^32 - 1]` 的正中点 `0xC0000000`（3,221,225,472）。旧扩展即便不配对地净减超过 $`2^{30}`$ = 1,073,741,824 次才会跌破 `_Py_IMMORTAL_MINIMUM_REFCNT`（2,147,483,648），或净增超 $`2^{30} - 1`$ = 1,073,741,823 次才触及上限回绕。
2. **向心自愈漂移（永生只进不出）**：因为 `Py_INCREF` 截断线（`3 * 2^30`）高于 `Py_DECREF` 判别线（`2^31`），即便旧扩展把永生对象计数误减进 `[2^31, 3 * 2^30)` 区间，此后新代码每次 `Py_DECREF` 仍跳过不减，而每次 `Py_INCREF` 会执行 `+1` 把计数自动拉回中点 `0xC0000000` 并再次饱和停止。同时，任何凡人对象若在极端内存下突破 21.47 亿引用也会自动饱和永生，绝不回绕归零触发 UAF。
3. **跨平台与无 GIL 构建的哨兵对照**：

| 编译目标（`Include/refcount.h` & `calc/16.py`） | 永生判别下限 | 永生初始哨兵值 | 永生判断与增量指令特征 |
|---|---|---|---|
| 64 位 LP64 标准构建 | `2,147,483,648`（`0x80000000`） | `3,221,225,472`（`0xC0000000`） | `DECREF` 单测符号位；`INCREF` 检 `>= 0xC0000000` |
| 32 位标准构建 | `1,073,741,824`（`1L << 30`） | 动态 `1,342,177,280` / 静态 `1,879,048,192` | 30 位空间比较 `ob_refcnt >= 1<<30` 区分动态与静态 |
| Free-Threaded（`Py_GIL_DISABLED`） | `4,294,967,295`（`UINT32_MAX`） | `ob_ref_local = UINT32_MAX, ob_tid = 0` | `new_local = local + 1; if (new_local == 0) return;` |

在 `Py_GIL_DISABLED` 构建中，无须兼容 3.11 内联旧 ABI，`Py_INCREF` 直接利用 `UINT32_MAX + 1 == 0` 的 32 位自然回绕，用同一条加法指令兼顾常规自增与永生判别[[1]](https://github.com/python/cpython/blob/v3.15.3/Include/refcount.h)。

### 2.2 CPython 3.15.3 永生对象全景与 3.14 / 3.15 新接口

核查 `Include/internal/pycore_runtime_structs.h`（第 96–126 行）、`Objects/object.c` 与 `Objects/unicodeobject.c`，CPython 3.15.3 的永生对象分为静态永生（落入 `_PyRuntime.static_objects` 静态段、带 `_Py_STATICALLY_ALLOCATED_FLAG`、退出不调 `free`）与动态永生（堆分配后经 `_Py_SetImmortal()` 标记、关闭期由 `_Py_ClearImmortal()` 统一清理）两类[[2]](https://github.com/python/cpython/blob/v3.15.3/Include/object.h)[[3]](https://github.com/python/cpython/blob/v3.15.3/Objects/object.c)：

1. **核心静态单实例与空容器**：`None`、`True`、`False`、`Ellipsis`、`NotImplemented`，空元组 `()`、空字节串 `b""`、空字符串 `""`，256 个单字节 `bytes_characters[256]`，空 HAMT 位图节点与全部静态内建类型（`int`、`str`、`dict`、`list`、`type` 等）。
2. **扩容至 `-5..1024` 的永生小整数池**：社区长期熟知的小整数池范围是 `-5..256` 共 262 个（本机 Python 3.14.7 实测 `sys._is_immortal(256)` 为 `True`、`sys._is_immortal(257)` 为 `False`，且 `sys.getrefcount(None)` 与 `sys.getrefcount(0)` 均为 `3221225472` 即 `0xC0000000`）。而在 CPython 3.15.3 的 `Include/internal/pycore_runtime_structs.h`（第 97–109 行）中，`_PY_NSMALLNEGINTS = 5` 与 `_PY_NSMALLPOSINTS = 1025` 将静态永生数组 `small_ints` 扩容至 `-5..1024` 共 1,030 个整数（多出 768 个，扩至 3.93 倍），覆盖常见 HTTP 状态码、常用小端口与 512/1024 缓冲尺寸，全程免分配且零计数写回。
3. **三态字符串驻留体系**：`Include/internal/pycore_global_strings.h` 编译期标识符与单字节 Latin-1 字符为 `SSTATE_INTERNED_IMMORTAL_STATIC`；代码对象标识符与冻结模块常量为 `SSTATE_INTERNED_IMMORTAL`；用户运行期 `sys.intern()` 产生的动态串保持 `SSTATE_INTERNED_MORTAL` 凡人态以防内存泄漏（详见 [PY-02](./02-int-float-str-bytes.md)）。
4. **Python 3.14 / 3.15 新暴露的诊断与控制接口**：
   - **Python 3.14 新增 `sys._is_immortal(obj)`（`cpython#128509`）与永生字节码**：无需再凭魔数猜永生状态；编译器同步拆分出 `LOAD_CONST_IMMORTAL` 与 `LOAD_CONST_MORTAL` 伪指令，为已知永生常量省去运行期判别分支[[21]](https://docs.python.org/3/whatsnew/3.14.html)。
   - **Python 3.15 新增 `PyUnstable_SetImmortal(PyObject *op)`（`cpython#143300`）**：应 NumPy 等底层生态消除无 GIL 下全局只读对象计数乒乓的诉求落地[[22]](https://docs.python.org/3/whatsnew/3.15.html)。核查 `Objects/object.c`（第 2897–2906 行），该函数设有两道前置安检：

```c
// Objects/object.c (CPython 3.15.3)
int
PyUnstable_SetImmortal(PyObject *op)
{
    assert(op != NULL);
    if (!_PyObject_IsUniquelyReferenced(op) || PyUnicode_Check(op)) {
        return 0;  // 仅允许当前唯一持有者永生化，且拒绝 str 避免破坏驻留表不变量
    }
    _Py_SetImmortal(op);
    return 1;
}
```

   `_PyObject_IsUniquelyReferenced(op)` 在标准构建要求 `Py_REFCNT(op) == 1`，在无 GIL 构建要求归属当前线程、`ob_ref_local == 1` 且 `ob_ref_shared == 0`，从根源封死并发改写对象头的数据竞争；拒绝 `str` 则防止绕过三态驻留字典清理约定[[3]](https://github.com/python/cpython/blob/v3.15.3/Objects/object.c)。

### 2.3 永生化的隐性税：约 2% 热路径分支与意外永生泄漏边界

永生对象伴随两项明确成本边界：
- **热路径 CPU 税（约 2%）**：`Py_INCREF` / `Py_DECREF` 每次调用增加一次比较跳转。PEP 683 朴素实现初版令 `pyperformance` 减速约 4%，经寄存器分配调优与 3.14 `LOAD_CONST_IMMORTAL` 拆分后压入 2022 Language Summit 约定的约 2% 回归门槛内——用 2% 单核成本换取多进程 CoW 大幅节余与多核零乒乓基建[[10]](https://peps.python.org/pep-0683/)[[23]](https://engineering.fb.com/2023/08/15/developer-tools/immortal-objects-for-python-instagram-meta/)。
- **动态永生等于放弃回收**：`_Py_SetImmortal(op)` 立即调用 `_PyObject_GC_UNTRACK(op)` 摘出循环 GC，且后续 `Py_DECREF` 均为空操作[[3]](https://github.com/python/cpython/blob/v3.15.3/Objects/object.c)。若扩展误将请求期临时对象传给 `PyUnstable_SetImmortal()`，对象及其强引用子图将永久钉死在堆中直至进程退出。对于无 GIL 下高频跨线程读取、但仍需回收的模块/函数/类型对象，CPython 提供延迟引用计数（`PyUnstable_Object_EnableDeferredRefcount()`，在 `ob_ref_shared` 预加 `_Py_REF_DEFERRED = PY_SSIZE_T_MAX / 8` 交由追踪 GC 回收）作为中间解[[3]](https://github.com/python/cpython/blob/v3.15.3/Objects/object.c)（见 [PY-14](./14-brc-qsbr-critical-sections.md)）。

---

## 第 3 章 · 弱引用内核：双向链表、127 槽分片锁与弱引用容器陷阱

### 3.1 `PyWeakReference` 内存布局、表头复用与 3.15 托管弱引用约束

构建对象缓存、观察者注册表或打破父子双向引用环时，PEP 205 在 Python 2.1 引入了弱引用（`weakref`）：它持有不递增目标 `ob_refcnt` 的潜行指针，目标强引用归零或被循环 GC 判定不可达时自动失效返回 `None`，并可选触发清理回调[[12]](https://peps.python.org/pep-0205/)[[13]](https://docs.python.org/3/library/weakref.html)。

对照 `Include/cpython/weakrefobject.h`（第 8–41 行）与 `Objects/weakrefobject.c`，每个弱引用都是纳入 GC 追踪的 `PyWeakReference` 结构体[[5]](https://github.com/python/cpython/blob/v3.15.3/Objects/weakrefobject.c)：

```c
// Include/cpython/weakrefobject.h (CPython 3.15.3)
struct _PyWeakReference {
    PyObject_HEAD
    PyObject *wr_object;          // 潜行指针（不加 refcnt），目标死亡后置为 Py_None
    PyObject *wr_callback;        // 死亡回调可调用对象，无回调时为 NULL
    Py_hash_t hash;               // 延迟计算的哈希缓存（初值 -1，确保死后仍可从 dict 摘键）
    PyWeakReference *wr_prev;     // 目标弱引用双向链表前驱
    PyWeakReference *wr_next;     // 目标弱引用双向链表后继
    vectorcallfunc vectorcall;    // 快速调用入口 weakref_vectorcall
#ifdef Py_GIL_DISABLED
    PyMutex *weakrefs_lock;       // 缓存目标所属 127 槽分片锁地址（wr_object 置 None 后仍需锁）
#endif
};
```

按 `calc/16.py` 精确复算 LP64 体积：标准 GIL 构建下 `sizeof(PyWeakReference) = 16 + 6 * 8 = 64 B`，叠加 `PyGC_Head`（16 B）总计 80 B（本机 Python 3.14.7 实测 `sys.getsizeof(weakref.ref(obj))` 精确为 80 B）；无 GIL 构建免去 `PyGC_Head`，但 `PyObject_HEAD` 扩至 32 B 且新增 8 B `weakrefs_lock`，单节点增至 88 B（+10.0%）。

支持弱引用的类型通过 `PyTypeObject.tp_weaklistoffset` 定位实例弱引用链表头（带 `__slots__` 的类须显式加入 `'__weakref__'`；内建 `int`、`str`、`tuple`、`list`、`dict` 默认 `tp_weaklistoffset == 0`，直接 `weakref.ref([])` 抛 `TypeError`）[[13]](https://docs.python.org/3/library/weakref.html)。针对 Python 3.12+ 托管弱引用在 C 扩展漏设 GC 标志时的越界读崩溃（`cpython#134786`），Python 3.15 在 `PyType_Ready()` 中强制要求设置 `Py_TPFLAGS_MANAGED_WEAKREF` 或 `Py_TPFLAGS_MANAGED_DICT` 的类型必须同时设置 `Py_TPFLAGS_HAVE_GC`[[22]](https://docs.python.org/3/whatsnew/3.15.html)[[28]](https://github.com/python/cpython/issues/134786)。

![弱引用双向链表复用表头并用 127 槽锁防竞态](assets/16-refcount-immortal-weakref/fig-05.svg)

深入 `Objects/weakrefobject.c`（第 280–457 行），弱引用链表实行高效的表头规范复用协议[[5]](https://github.com/python/cpython/blob/v3.15.3/Objects/weakrefobject.c)：

- **表头两席留给无回调节点**：`insert_weakref()` 固定将第 1 槽留给无回调精确类型 `weakref.ref`（`is_basic_ref`），第 2 槽留给无回调 `weakref.proxy`（`is_basic_proxy`），其余带回调弱引用或子类节点（如 `KeyedRef`）均插在二者之后。
- **表头复用压低 100 倍内存**：对同一目标反复调用无回调 `weakref.ref(obj)` 时，`try_reuse_basic_ref()` 直接命中表头节点返回同一对象（`weakref.ref(obj) is weakref.ref(obj)` 为 `True`）。按 `calc/16.py` 测算：对 10,000 个目标累计创建 1,000,000 次无回调弱引用仅分配 10,000 节点，合计 781.25 KiB；若每次均传回调闭包则实打实分配 1,000,000 节点，内存膨至 76.29 MiB（100 倍）且死亡时需派发百万次回调。
- **死后哈希冻结与判等退化**：`weakref_hash()` 首次入字典时缓存目标哈希于 `self->hash`；若生前未求哈希而目标已死则抛 `TypeError`，若已缓存则死后沿用原哈希且 `weakref_richcompare()` 退化为按弱引用对象自身身份判等，保证 `WeakKeyDictionary` 仍可凭哈希精确定位摘键[[5]](https://github.com/python/cpython/blob/v3.15.3/Objects/weakrefobject.c)。

### 3.2 并发安全跃迁：127 槽分片锁、`_Py_TryIncref` 与 3.15 移除 `PyWeakref_GetObject`

面对无 GIL 多线程并发与 Trashcan 延迟释放窗，CPython 3.15.3 在 `Include/internal/pycore_weakref.h`（第 16–120 行）构筑了三层并发防线[[6]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_weakref.h)：

```c
// Include/internal/pycore_weakref.h (CPython 3.15.3)
#ifdef Py_GIL_DISABLED
#define WEAKREF_LIST_LOCK(obj) \
    _PyInterpreterState_GET()->weakref_locks[((uintptr_t)obj) % NUM_WEAKREF_LIST_LOCKS]
#define LOCK_WEAKREFS(obj) \
    PyMutex_LockFlags(&WEAKREF_LIST_LOCK(obj), _Py_LOCK_DONT_DETACH)
#endif

static inline PyObject* _PyWeakref_GET_REF(PyObject *ref_obj)
{
    PyWeakReference *ref = _Py_CAST(PyWeakReference*, ref_obj);
    PyObject *obj = FT_ATOMIC_LOAD_PTR(ref->wr_object);
    if (obj == Py_None) return NULL;
    LOCK_WEAKREFS(obj);
#ifdef Py_GIL_DISABLED
    if (ref->wr_object == Py_None) { UNLOCK_WEAKREFS(obj); return NULL; }
#endif
    if (_Py_TryIncref(obj)) { UNLOCK_WEAKREFS(obj); return obj; }
    UNLOCK_WEAKREFS(obj);
    return NULL;
}
```

1. **127 槽质数分片锁表**：无 GIL 构建在 `PyInterpreterState` 中维护 `NUM_WEAKREF_LIST_LOCKS = 127` 把分片 `PyMutex`，按 `((uintptr_t)obj) % 127` 映射并以 `_Py_LOCK_DONT_DETACH` 禁止持锁挂起。按 `calc/16.py` 估算，任意两独立目标撞槽概率仅 0.787%，16 线程并发操作独立弱引用的期望碰撞对数仅 0.945 对。因为清除后 `wr_object` 变为 `Py_None`，节点内缓存 `weakrefs_lock` 指针确保后续 `clear_weakref()` 仍能锁定原锁槽[[5]](https://github.com/python/cpython/blob/v3.15.3/Objects/weakrefobject.c)[[6]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_weakref.h)。
2. **`_Py_TryIncref` 封堵 Trashcan 死而复生（`gh-60806`）**：当对象滞留 Trashcan 队列时计数已归零但 `PyObject_ClearWeakRefs()` 尚未运行。`_PyWeakref_GET_REF()` 仅在计数严格大于 0 时原子递增返回强引用，`_is_dead()` 亦同步检查 `Py_REFCNT(obj) == 0`（无 GIL 判 `ob_ref_shared == _Py_REF_SHARED(0, _Py_REF_MERGED)`），绝不复活半死对象[[6]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_weakref.h)。
3. **Python 3.15 公开头文件移除 `PyWeakref_GetObject()`**：返回借用引用的旧接口在无 GIL 下极易在返回后瞬间变成悬空指针；Python 3.13 引入返回强引用的 `PyWeakref_GetRef(ref, &obj)` 并弃用旧接口，Python 3.15 从公开头文件彻底移除 `PyWeakref_GetObject` 与 `PyWeakref_GET_OBJECT`（仅保留导出符号兜底存量 Stable ABI）[[5]](https://github.com/python/cpython/blob/v3.15.3/Objects/weakrefobject.c)[[18]](https://docs.python.org/3/c-api/weakref.html)[[22]](https://docs.python.org/3/whatsnew/3.15.html)。

### 3.3 弱引用回调顺序、循环静默丢弃与 `WeakValueDictionary` 竞态

理解 CPython 的两套弱引用清除路径与标准库容器实现，可直接解释绝大多数线上弱引用异常：

- **常规归零先快照再放锁调回调（`Objects/weakrefobject.c` 第 1036–1117 行）**：`PyObject_ClearWeakRefs()` 先摘除表头无回调节点，再分配 `num_weakrefs * 2` 临时 `tuple`，在持锁循环中逐一摘链、将 `wr_object` 置 `Py_None` 并把 `(weakref, callback)` 装入 `tuple`，待彻底放开分片锁后才顺序调用 `handle_callback()` 并恢复先前异常[[5]](https://github.com/python/cpython/blob/v3.15.3/Objects/weakrefobject.c)。既避免了回调内重入锁槽死锁，也决定了回调按注册逆序触发。
- **循环垃圾中的弱引用静默跳过回调（`Python/gc.c` 第 842–904 行）**：在 `handle_weakref_callbacks()` 中，CPython 先清空 `wr->wr_object = Py_None`，紧接着判断 `if (gc_is_collecting(AS_GC((PyObject *)wr))) continue;`——若弱引用 `wr` 本身也掉进了同一批不可达循环垃圾，CPython 直接放弃触发其回调，以防回调闭包把待毁循环图畸形复活[[7]](https://github.com/python/cpython/blob/v3.15.3/Python/gc.c)。因此弱引用对象本身需由外部存活容器保活，生命周期须长于目标对象。
- **`WeakValueDictionary` 原子删键与并发读取模式**：`Lib/weakref.py`（第 104–259 行）为每个值包裹带键名的 `KeyedRef(value, self._remove, key)`，清理回调通过 C 函数 `_weakref._remove_dead_weakref(self.data, wr.key)`（底层 `_PyDict_DelItemIf`）原子确认槽位内弱引用确实已死才删键，避免滞后回调误删同名新活键[[9]](https://github.com/python/cpython/blob/v3.15.3/Lib/weakref.py)。历史上 `WeakKeyDictionary` / `WeakValueDictionary` 因 `_iterating` 标志与异步删键非原子引发多线程竞态（`cpython#89967` / `bpo-45809`），已在 CPython 3.13–3.15 改为遍历 `self.data.copy()` 快照彻底修复[[27]](https://github.com/python/cpython/issues/89967)。业务读取时仍须避开两步查表 TOCTOU 竞态，直接单步获取强引用[[13]](https://docs.python.org/3/library/weakref.html)：

```python
# 反模式：两步查表之间目标可能被 GC 回收，第二行抛出 KeyError
if key in cache:
    value = cache[key]

# 正确写法：单步取出强引用，当前作用域内天然免疫回收
value = cache.get(key)
if value is not None:
    use(value)
```

---

## 第 4 章 · 析构陷阱与 PEP 442 终结状态机：`__del__` 复活、重入与 `weakref.finalize`

### 4.1 从旧版 `gc.garbage` 永久泄漏到 PEP 442 一次执行契约

Python 3.4 之前，自定义 `__del__` 映射到旧式 `tp_del` 槽位；凡是包含至少一个 `tp_del` 实例的不可达循环，循环 GC 无法判断安全销毁次序，只能把整环连同外部可达子图全部塞入 `gc.garbage` 列表永久泄漏[[11]](https://peps.python.org/pep-0442/)。

Antoine Pitrou 起草并在 Python 3.4 落地的 PEP 442 用 `tp_finalize` 重构了终结协议[[11]](https://peps.python.org/pep-0442/)：
1. **统一映射至 `tp_finalize`**：`Objects/typeobject.c`（第 11903 行）把 Python `__del__` 映射至 `slot_tp_finalize`，生成器关闭也迁入 `tp_finalize`；如今 `gc.garbage` 仅在遗留 C 扩展 `tp_del` 环或 `gc.DEBUG_SAVEALL` 下才非空[[4]](https://github.com/python/cpython/blob/v3.15.3/Objects/typeobject.c)。
2. **`_PyGC_FINALIZED` 保证至多执行一次**：`Objects/object.c`（第 584–598 行）的 `PyObject_CallFinalizer()` 在调用前先检 `_PyGC_FINALIZED(self)`，已置位直接返回，否则置位 `_PyGC_SET_FINALIZED(self)` 再执行终结器[[3]](https://github.com/python/cpython/blob/v3.15.3/Objects/object.c)。
3. **先全员终结、后统一破环**：循环 GC 在槽位与实例字典仍完好时先逐个跑完 `tp_finalize`，再重算可达性剔除复活者，最后调 `tp_clear` 破环释放[[7]](https://github.com/python/cpython/blob/v3.15.3/Python/gc.c)。
4. **异常隔离不覆写主流程**：`slot_tp_finalize()`（`Objects/typeobject.c` 第 11481–11508 行）保存并恢复线程当前活跃异常，`__del__` 抛错则转交 `PyErr_FormatUnraisable()` 路由给 `sys.unraisablehook` 而不中断释放[[4]](https://github.com/python/cpython/blob/v3.15.3/Objects/typeobject.c)[[16]](https://docs.python.org/3/reference/datamodel.html)。

### 4.2 析构复活（Resurrection）与两套释放路径的完整时序

因为 `__del__` 在常规 Python 虚拟机中执行，它可以把 `self` 重新塞进全局变量或列表，使计数已归零的对象起死回生：

```python
graveyard = []

class Phoenix:
    def __del__(self):
        print("__del__ fired")
        graveyard.append(self)  # 首次死亡时将自身复活

p = Phoenix()
del p                           # 输出 "__del__ fired"，对象存活于 graveyard[0]
graveyard.clear()               # 二次死亡：_PyGC_FINALIZED 已置位，跳过 __del__ 直接释放
```

![PEP 442 终结状态机确保析构至多执行一次](assets/16-refcount-immortal-weakref/fig-06.svg)

对照 CPython 3.15.3 一手源码，常规引用归零与循环 GC 两条释放路径存在微妙而关键的顺序差异：

- **路径 A（常规引用归零：`Objects/typeobject.c` `subtype_dealloc` + `Objects/object.c` `PyObject_CallFinalizerFromDealloc`）**[[3]](https://github.com/python/cpython/blob/v3.15.3/Objects/object.c)[[4]](https://github.com/python/cpython/blob/v3.15.3/Objects/typeobject.c)：进入 `PyObject_CallFinalizerFromDealloc()` 后，先经 `_PyObject_ResurrectStart(self)` 将 `ob_refcnt` 临时抬回 1（防止 `__del__` 内部增减后再归零无限递归），调用 `PyObject_CallFinalizer(self)` 置位 `_PyGC_FINALIZED` 并执行 `__del__`；随后 `_PyObject_ResurrectEnd(self)` 扣回临时引用 1，若计数仍大于 0 则返回 `-1` 通知 `subtype_dealloc()` 立刻退出（`_PyGC_FINALIZED` 保持置位）。未复活时，`subtype_dealloc()` 才依次执行 `PyObject_ClearWeakRefs(self)` → 旧 `tp_del` → `_PyWeakref_ClearWeakRefsNoCallbacks(self)`（静默清掉终结期间新冒出的弱引用不调回调）→ `clear_slots()` → `PyObject_ClearManagedDict()` → `basedealloc()`。
- **路径 B（循环垃圾回收：`Python/gc.c` 第 1583–1629 行）**[[7]](https://github.com/python/cpython/blob/v3.15.3/Python/gc.c)：顺序依次为 `move_legacy_finalizers()` → `handle_weakref_callbacks()` → `finalize_garbage()` → `handle_resurrected_objects()`（重跑 `deduce_unreachable()` 将复活者及可达子树迁回老年代）→ `clear_weakrefs()`（不调回调）→ `delete_garbage()`（调 `tp_clear` 破环）。

两条路径隐藏着一条反直觉的顺序反转：无环引用归零时，`__del__` 先于弱引用回调执行，对象若复活则弱引用依然存活；而循环 GC 路径下，指向循环垃圾的外部弱引用回调先于 `__del__` 清空触发——哪怕随后的 `__del__` 把对象复活，那些弱引用也已被永久置为 `None`[[7]](https://github.com/python/cpython/blob/v3.15.3/Python/gc.c)[[11]](https://peps.python.org/pep-0442/)。

### 4.3 四类高频析构陷阱与工程替代选型

1. **GC 任意点重入非可重入锁（单线程自锁）**：循环 GC 在任何触发阈值的对象分配点同步借用当前线程栈执行。若线程正持有 `threading.Lock`（如 `queue.Queue.mutex`、日志处理器锁或连接池锁），锁内分配对象触发 GC 并调用 `__del__` 或弱引用回调，回调内写日志或操作同一队列便会再次争抢同一把锁，瞬间无报错永久挂死。

![GC 期间终结器重入非可重入锁导致单线程自锁](assets/16-refcount-immortal-weakref/fig-07.svg)

2. **复活对象二次死亡跳过 `__del__` 致句柄泄漏**：`_PyGC_FINALIZED` 一经置位永不清除；首次进入 `__del__` 时若因日志队列、异常栈帧或全局缓存误留短期强引用，二次死亡直接跳过析构，文件描述符与 C 堆句柄永久泄漏[[3]](https://github.com/python/cpython/blob/v3.15.3/Objects/object.c)[[16]](https://docs.python.org/3/reference/datamodel.html)。
3. **解释器关闭期模块全局被置 `None`**：`Py_FinalizeEx()` 按非确定顺序拆毁模块字典，滞后触发的 `__del__` 易撞上已置 `None` 的 `os`/`logging`/`open` 或已关闭事件循环，产生大量被吞掉的 `AttributeError`[[16]](https://docs.python.org/3/reference/datamodel.html)。
4. **无 GIL 跨线程复活竞态（`gh-130202`）**：`Objects/object.c`（第 625–631 行）警示，无 GIL 构建中 `__del__` 若将 `self` 交给另一线程，`_PyObject_ResurrectEnd()` 返回 `1` 后原线程绝不可再触碰 `self`，因为另一线程可能已并发完成释放[[3]](https://github.com/python/cpython/blob/v3.15.3/Objects/object.c)。

![四类 Python 资源清理机制的时机与风险对照](assets/16-refcount-immortal-weakref/fig-08.svg)

工程资源清理应严格分层选型：
- **显式生命周期资源 → `with` / `contextlib.ExitStack`**：离开词法块立即确定性释放，异常正常传播，与 GC 时机彻底解耦。
- **对象回收兜底防漏 → `weakref.finalize`**：核查 `Lib/weakref.py`（第 442–577 行），`finalize` 实例声明 `__slots__ = ()` 不持实例状态，元数据存于类级 `_registry` 并弱引用目标——不引入环、不复活对象、支持主路径主动幂等调用 `self._finalizer()`，且默认挂接 `atexit` 在退出关 GC 状态下逆序执行[[9]](https://github.com/python/cpython/blob/v3.15.3/Lib/weakref.py)[[13]](https://docs.python.org/3/library/weakref.html)。唯一红线是 `func` 与参数绝不可捕获 `self` 强引用（如传绑定方法 `self.close` 会把对象永久钉在 `_registry`）：

```python
import os, weakref

class ManagedFD:
    def __init__(self, path: str):
        self._fd = os.open(path, os.O_RDONLY)
        # 正确：传纯函数与原始整数句柄，零 self 强引用
        self._finalizer = weakref.finalize(self, os.close, self._fd)

    def close(self) -> None:
        self._finalizer()  # 幂等：主动关闭后自动从 _registry 摘除，回收时不重复执行
```

- **慎用 `__del__` 与按需用 `atexit.register`**：若因框架兼容保留 `__del__`，仅限检查状态与发 `ResourceWarning`，绝不在内部持锁、打日志或投递队列；`atexit` 仅作进程级收口且不耐 `os._exit()` / `SIGKILL`。

![内存 CoW 膨胀与析构故障按四步定位与止血](assets/16-refcount-immortal-weakref/fig-09.svg)

横向对照 [Rust 源码长卷](https://zyaochen.github.io/rust-source-scroll/) 与 [Go 源码长卷](https://zyaochen.github.io/go-source-scroll/)：Rust 用编译期所有权与 RAII `Drop` 静态消除读路径计数写回与不确定析构（仅 `Arc<T>` 显式付出原子计数）；Go 完全放弃引用计数，并在 Go 1.24 以无环解耦的 `runtime.AddCleanup` 取代易自引的 `SetFinalizer`，与 Python 用 `weakref.finalize` 取代 `__del__` 殊途同归。

---

## 第 5 章 · 典型故障与公开事故：CoW 内存雪崩、弱引用回调自锁与 `__del__` 进程冻结

### 5.1 【公开事故】Instagram Pre-fork Django 集群：引用计数与 GC 头改写引发 Copy-on-Write 内存膨胀（2017 年 1 月–2023 年 8 月）

- **时间与组织**：Instagram / Meta 基础设施工程团队；2017 年 9 月由 Łukasz Langa 提交 `cpython#75739`（原 `bpo-31558`）合入 Python 3.7 `gc.freeze()`[[19]](https://docs.python.org/3/whatsnew/3.7.html)[[24]](https://github.com/python/cpython/issues/75739)；2022–2023 年 8 月由 Eddie Elizondo 联合 Eric Snow 推动 PEP 683 并在 Meta 工程博客复盘全过程[[10]](https://peps.python.org/pep-0683/)[[23]](https://engineering.fb.com/2023/08/15/developer-tools/immortal-objects-for-python-instagram-meta/)。
- **线上现象**：Instagram 前端 Django 集群采用 Pre-fork 多进程架构（主进程加载代码与海量只读缓存后 `fork()` 派生工作进程，期望借 Linux CoW 共享物理页）。生产观测显示，工作进程接入真实流量后共享内存快速萎缩、私有内存持续攀升，单机内存容量与 CPU 效率双双受限。
- **根因两层剥离**：
  1. **循环 GC 改写 `PyGC_Head`**：每轮循环 GC 扫描存活对象时修改前置 `PyGC_Head`，令共享物理页大面积触发 Linux CoW 复制。Instagram 早期一度全局禁用循环 GC（靠周期重启进程消化循环泄漏），但发版中一旦意外引入新循环引用就会触发内存失控[[24]](https://github.com/python/cpython/issues/75739)。
  2. **只读访问改写 `ob_refcnt`**：即便用 `gc.freeze()` 将预加载对象迁入 `permanent_generation` 跳过循环 GC，请求读取共享缓存、`None`/`True`/`False` 与静态类型仍不停改写 `ob_refcnt`，持续触发第二波 CoW 缺页[[23]](https://engineering.fb.com/2023/08/15/developer-tools/immortal-objects-for-python-instagram-meta/)。
- **修复与演进**：先推动 Python 3.7 合入 `gc.freeze()` 堵住 `PyGC_Head` 写脏页，再在 Instagram 内部生产环境部署验证并向 Python 3.12 贡献 PEP 683 永生对象——经寄存器分配调优将热路径回归压至约 2% 内，大幅抬升集群共享内存、压低单机私有内存，并同时为 PEP 684 / PEP 703 扫清跨核计数竞态障碍。

### 5.2 【公开事故】Enthought 与 CPython `ThreadPoolExecutor` 单线程自锁：GC 弱引用回调重入 `queue.Queue` 非可重入锁（2014 年 3 月–2018 年 1 月）

- **时间与组织**：2014 年 3 月 21 日由 Enthought 工程师 Simon Jagoe 在 CPython 报告 `cpython#65208`（`bpo-21009`）[[25]](https://github.com/python/cpython/issues/65208)；2018 年 1 月 17 日由 Gregory P. Smith 开立 `cpython#76757`（`bpo-32576`），次日由 Antoine Pitrou 合入 PR `#5216` 随 Python 3.7 根治[[15]](https://docs.python.org/3/library/queue.html)[[26]](https://github.com/python/cpython/issues/76757)。
- **线上现象**：Enthought 生产程序使用标准库 `concurrent.futures.ThreadPoolExecutor` 时偶发无异常静默挂死；`faulthandler` 转储显示阻塞线程卡死在 `Queue.get()` 持锁路径内部对同一把队列互斥锁的永久等待。
- **根因**：旧版 `ThreadPoolExecutor` 内部使用纯 Python `queue.Queue`，并为执行器注册了向 `work_queue` 投入 `None` 的弱引用退出回调。当某线程在 `work_queue.get()` 持有非可重入锁 `Queue.mutex` 期间因内存分配同步触发循环 GC，GC 回收含执行器的循环垃圾并在 `handle_weakref_callbacks()` 中调用回调执行 `work_queue.put(None)`，同一线程试图二次获取自己已持有的 `Queue.mutex` 当场自锁[[25]](https://github.com/python/cpython/issues/65208)。
- **修复与启示**：CPython 3.7 专门新增纯 C 实现、无 Python 非可重入锁、支持重入的无界队列 `queue.SimpleQueue`，并通过 PR `#5216` 将 `concurrent.futures.thread` 切换至 `SimpleQueue` 根除自锁[[26]](https://github.com/python/cpython/issues/76757)。

### 5.3 【公开事故】Sentry Python SDK 与 Loguru 日志锁死：`__del__` 终结器在 GC 期间重入队列与处理器锁（2020 年 8–9 月 & 2022 年 9–10 月）

- **时间与组织**：2020 年 8 月 28 日报告的 `getsentry/sentry-python#803`（9 月 14 日 PR `#814` 修复）[[29]](https://github.com/getsentry/sentry-python/issues/803)，以及 2022 年 9 月 26 日报告的 `Delgan/loguru#712`（10 月 10 日 PR `#720` 修复并随 v0.7.0 发布）[[30]](https://github.com/Delgan/loguru/issues/712)。
- **线上现象**：Sentry `#803` 令接入 Twisted 的服务不单上报线程停摆，连进程内全部业务线程一打日志便全员冻结；Loguru `#712` 令通过 `InterceptHandler` 接管标准库日志的 Elasticsearch + `aiohttp` 服务在写日志时无报错永久挂起。
- **根因**：
  - Sentry 后台线程持内部 `Queue` 锁取事件时触发循环 GC，GC 回收带未处理错误的 Twisted `Deferred` 并调用 `__del__` 打日志，先锁死全局 `logging` 锁，再由 Sentry 集成重入同一把已锁住的 Sentry `Queue`，导致后台线程自锁且永久扣死全局日志锁[[29]](https://github.com/getsentry/sentry-python/issues/803)。
  - Loguru 的 `Handler.emit()` 持非可重入 `self._lock` 分配内存时触发 GC，回收 Elasticsearch 连接循环中携带 `__del__` 的 `aiohttp` 对象，`__del__` 经 `asyncio` 异常处理器写日志并经 `InterceptHandler` 再次冲进同一把 `self._lock` 单线程自锁[[30]](https://github.com/Delgan/loguru/issues/712)。
- **修复与启示**：Sentry PR `#814` 参照 SQLAlchemy 自建 `sentry_sdk._queue.Queue`，将 `Lock` 换为 `RLock` 打破同线程自锁；Loguru PR `#720` 为 `Handler` 增设 `threading.local()` 标记 `self._lock_acquired`，检测到同线程持锁重入即抛 `RuntimeError` 交错误拦截器兜底打印而不冻结进程。

### 5.4 【示意】16 进程 Pre-fork 在线推理网关的 CoW 膨胀与终结器泄漏复算

以下为按机制构造的示意场景，数字为算例（全部由 `calc/16.py` 精确复算产出），不对应任何真实公司。

某部署在 8 GiB 容器的在线特征推理网关，采用 Pre-fork 启动 16 个工作进程；主进程预加载 320.0 MiB 只读 Python 对象图（81,920 张 4 KiB 页），每工作进程处理在线请求另需 40.0 MiB 私有堆。物理内存核算公式：

$$
M_{\text{phys}} = M_{\text{clean}} + W \cdot \left(M_{\text{dirty}} + M_{\text{heap}} + M_{\text{leak}}\right)
$$

| 运行形态（`calc/16.py`） | 保留共享页占比 | 单进程脏页复制 | 单进程平均 PSS | 16 进程总物理内存 | 相对形态 A 节余 |
|---|---|---|---|---|---|
| 理想零 CoW 下界（0% 脏页） | 100.0% | 0.0 MiB | 60.0 MiB | 960.0 MiB（0.94 GiB） | 理论下界 |
| 形态 A：裸 `fork`（无 `gc.freeze`，无永生，95% 脏页） | 5.0% | 304.0 MiB | 345.0 MiB | 5,520.0 MiB（5.39 GiB） | 基准（理想 5.75x） |
| 形态 B：仅 `gc.freeze()`（堵住 GC 头，计数写脏 45%） | 55.0% | 144.0 MiB | 195.0 MiB | 3,120.0 MiB（3.05 GiB） | 节省 43.5% |
| 形态 C：Python 3.15 + `gc.freeze()` + PEP 683（残余 12%） | 88.0% | 38.4 MiB | 96.0 MiB | 1,536.0 MiB（1.50 GiB） | 节省 72.2%（较 B 省 50.8%） |
| 形态 D：形态 C 叠加每分钟 2 次 256 KiB 泄漏（6 小时） | 88.0% | 38.4 MiB | 276.0 MiB | 4,416.0 MiB（4.31 GiB） | 额外泄漏 +2,880.0 MiB |

算例直观印证两层运维现实：`gc.freeze()` 与 PEP 683 叠加能把 16 路网关总物理内存从 5.39 GiB 压至 1.50 GiB（节省 72.2%）；但形态 D 中每进程每分钟仅因 `__del__` 意外复活或 FFI 未追踪环泄漏 2 个 256 KiB 缓冲，6 小时即单进程淤积 180.0 MiB、整机多吃 2,880.0 MiB（2.81 GiB），吞掉近四分之三的 CoW 节余。

---

## 第 6 章 · Runbook：引用计数、CoW 共享率、弱引用与终结器上线检查

- [ ] **量化 Pre-fork 进程 CoW 物理共享率**：在 Linux 容器对工作进程执行 `awk '/Shared_Clean|Private_Dirty|Pss/ {a[$1]+=$2} END {for (k in a) print k, a[k]/1024, "MiB"}' /proc/<PID>/smaps_rollup`，计算 `Shared_Clean / (Shared_Clean + Private_Dirty)`；若满载 30 分钟后共享率跌破 40%，确认发生严重 CoW 击穿，优先核查 `gc.freeze()` 与 Python 版本是否含 PEP 683。
- [ ] **在 Master 预加载与 `fork()` 之间固化 `gc.collect()` + `gc.freeze()`**：在 Gunicorn `when_ready` 或 uWSGI 预加载尾部顺序执行 `gc.collect(); gc.freeze()`，把 `gc.get_freeze_count()` 打入启动日志[[14]](https://docs.python.org/3/library/gc.html)；确认冻结覆盖核心常驻图且未全局 `gc.disable()`。
- [ ] **验证热点常量与 `-5..1024` 小整数的永生状态**：在 Python 3.15 执行 `python3.15 -c "import sys; print([sys._is_immortal(x) for x in (None, True, 0, 1024, '', ())])"`[[21]](https://docs.python.org/3/whatsnew/3.14.html)确认全为 `True`；若大只读表由海量可变 `dict`/`list` 构成且 16 路以上仍脏页超 25%，迁入 `mmap` 只读文件或 `multiprocessing.shared_memory`（见 [PY-15](./15-threading-multiprocessing-fork.md)）。
- [ ] **审计自研 C/Rust 扩展对 `PyUnstable_SetImmortal` 的调用边界**：扫描扩展源码 `rg "PyUnstable_SetImmortal|_Py_SetImmortal"`，核实仅在模块初始化期对有界数量全局只读句柄调用并检查返回值[[22]](https://docs.python.org/3/whatsnew/3.15.html)；发现在请求路径或动态类构造中调用时立即移除以阻断永久内存泄漏。
- [ ] **清查 C 扩展中已移除的 `PyWeakref_GetObject` 与裸 `Py_XDECREF`**：升级 3.15 前执行 `rg "PyWeakref_GetObject|PyWeakref_GET_OBJECT"` 全部迁至返回强引用的 `PyWeakref_GetRef`[[18]](https://docs.python.org/3/c-api/weakref.html)；同步将 `tp_dealloc` / `tp_clear` 中先 `Py_XDECREF(self->x)` 后置 `NULL` 的写法改用 `Py_CLEAR(self->x)`。
- [ ] **核对 `Py_TPFLAGS_MANAGED_WEAKREF` 自定义 C 类型的 GC 标志**：对使用 `Py_TPFLAGS_MANAGED_WEAKREF` 或 `Py_TPFLAGS_MANAGED_DICT` 的扩展类型，确认同时声明 `Py_TPFLAGS_HAVE_GC` 并实现 `tp_traverse` 与 `tp_clear`[[28]](https://github.com/python/cpython/issues/134786)，在 CI 用 `python3.15 -X dev` 验证 `PyType_Ready()` 通过。
- [ ] **消除 `WeakValueDictionary` 两步查表竞态并监控驱逐率**：将 `if k in wdict: v = wdict[k]` 统一改为单步强引用读取 `v = wdict.get(k); if v is not None:`[[13]](https://docs.python.org/3/library/weakref.html)；压测后执行 `gc.collect()` 确认 `len(wdict)` 回落至活跃对象数 1.1 倍以内，不驱逐时用 `gc.get_referrers()` 查隐性强引用或 FFI 环。
- [ ] **遏制高频带回调弱引用的 100 倍内存膨胀**：抽检热点对象 `weakref.getweakrefcount(obj)`；单对象挂接超 100 个带回调弱引用或大规模只读监听重复传回调闭包时，改用无回调 `weakref.ref(obj)` 享受 `try_reuse_basic_ref()` 表头复用或收敛为单一注册中心回调。
- [ ] **拦截 `__del__` 与弱引用回调内的日志、I/O 与非可重入锁**：CI 扫描 `rg "def __del__"` 与带回调 `weakref.ref(`，确认体内不调 `logger.*`、`queue.Queue.put` 或非可重入 `threading.Lock`；需跨线程通知时改用 C 实现可重入的 `queue.SimpleQueue`[[15]](https://docs.python.org/3/library/queue.html)。
- [ ] **将资源兜底清理从 `__del__` 迁至 `with` 与 `weakref.finalize`**：对持有文件描述符、套接字或 C 指针的类提供 `__enter__` / `__exit__` 为主路径、`weakref.finalize(self, close_fn, raw_handle)` 兜底；确保参数不含 `self` 强引用，并在单测断言 `del obj; gc.collect()` 后 `finalizer.alive is False`[[9]](https://github.com/python/cpython/blob/v3.15.3/Lib/weakref.py)。
- [ ] **在测试与预发挂载 `sys.unraisablehook` 与 `ResourceWarning` 硬门禁**：以 `python3.15 -X dev -W error::ResourceWarning` 跑通测试并挂载自定义 `sys.unraisablehook` 捕获析构与弱引用回调中的静默报错[[16]](https://docs.python.org/3/reference/datamodel.html)；压测结束断言 `len(gc.garbage) == 0`，即时拦截遗留 `tp_del` 循环泄漏。
- [ ] **预置 `faulthandler` 信号转储秒级定位 GC 回调自锁**：在长驻服务入口注册 `faulthandler.register(signal.SIGUSR1)`（见 [PY-22](./22-monitoring-tachyon-debugging.md)）；线上若现无报错僵死且 CPU 低于 1%，发 `kill -USR1 <PID>` 导栈，若栈顶同时现 GC 帧与 `Lock.acquire` / `logging` / `Queue` 帧，立即确认锁重入死锁摘流重启并按检查项 9 根治。

---

## 延伸阅读

- **本书相邻篇目**：
  - [PY-01｜对象与容器｜PyObject、PyTypeObject、属性查找与描述符协议](./01-pyobject-type-descriptor.md) — `PyObject` 基础头布局、托管字典与槽位排布。
  - [PY-02｜对象与容器｜int、float、str 与 bytes 的内存布局与驻留](./02-int-float-str-bytes.md) — 小整数静态池与字符串三态驻留细节。
  - [PY-13｜并发与并行｜GIL 演化、PEP 703 Free-Threading 与子解释器](./13-gil-free-threading-subinterp.md) — 永生对象如何为 PEP 684 与 PEP 703 扫除跨核引用计数竞争。
  - [PY-14｜并发与并行｜无 GIL 内部基石：偏向引用计数、QSBR 与细粒度临界区](./14-brc-qsbr-critical-sections.md) — 深入 `ob_ref_local` / `ob_ref_shared` 合并队列与延迟引用计数。
  - [PY-15｜并发与并行｜threading、multiprocessing、fork 死锁与共享内存 IPC](./15-threading-multiprocessing-fork.md) — `fork` vs `forkserver` vs `spawn` 以及用 `shared_memory` 绕开 Python 堆 CoW。
  - [PY-17｜内存与回收｜循环垃圾回收：从三代分代到增量 GC 与无 GIL 停顿](./17-cyclic-gc-incremental.md) — 紧接本篇，深入增量 GC 算法、`gc_refs` 试探减法与无 GIL STW 回收。
  - [PY-18｜内存与回收｜内存分配器：pymalloc 三层池、mimalloc 切换与 RSS 留存](./18-pymalloc-mimalloc-arenas.md) — 区分引用滞留与 pymalloc Arena 碎片导致的 RSS 留存。
  - [PY-20｜生态、扩展与诊断｜C API、Stable ABI（abi3 / abi3t）、Buffer 协议与 Rust/C++ 扩展](./20-c-api-abi3-pyo3-extensions.md) — Stable ABI 不透明化 `PyObject` 与跨界引用计数泄漏防护。
- **兄弟系列在线对照**：
  - [SRE-Runtime · 03 Python 与 Node.js 内存治理与 GC 调优](https://zyaochen.github.io/sre-runtime/03-python-node-memory-gc/) — 容器 OOM、RSS 观测与多进程内存容量规划视角。
  - [Rust 源码长卷](https://zyaochen.github.io/rust-source-scroll/) — 对照编译期所有权、RAII `Drop` 与 `Rc`/`Arc` 显式引用计数代价。
  - [Go 源码长卷](https://zyaochen.github.io/go-source-scroll/) — 对照纯追踪式并发 GC 与 `AddCleanup` 终结演进。
  - [SRE-System](https://zyaochen.github.io/sre-system/) — Linux 虚拟内存页表、Copy-on-Write 缺页异常与 MESI 缓存一致性底层原理。

## 参考文献

[1] CPython Core Developers. CPython 3.15.3 `Include/refcount.h` (2026) [https://github.com/python/cpython/blob/v3.15.3/Include/refcount.h](https://github.com/python/cpython/blob/v3.15.3/Include/refcount.h)

[2] CPython Core Developers. CPython 3.15.3 `Include/object.h` (2026) [https://github.com/python/cpython/blob/v3.15.3/Include/object.h](https://github.com/python/cpython/blob/v3.15.3/Include/object.h)

[3] CPython Core Developers. CPython 3.15.3 `Objects/object.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Objects/object.c](https://github.com/python/cpython/blob/v3.15.3/Objects/object.c)

[4] CPython Core Developers. CPython 3.15.3 `Objects/typeobject.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Objects/typeobject.c](https://github.com/python/cpython/blob/v3.15.3/Objects/typeobject.c)

[5] CPython Core Developers. CPython 3.15.3 `Objects/weakrefobject.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Objects/weakrefobject.c](https://github.com/python/cpython/blob/v3.15.3/Objects/weakrefobject.c)

[6] CPython Core Developers. CPython 3.15.3 `Include/internal/pycore_weakref.h` (2026) [https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_weakref.h](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_weakref.h)

[7] CPython Core Developers. CPython 3.15.3 `Python/gc.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Python/gc.c](https://github.com/python/cpython/blob/v3.15.3/Python/gc.c)

[8] CPython Core Developers. CPython 3.15.3 `Python/gc_free_threading.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Python/gc_free_threading.c](https://github.com/python/cpython/blob/v3.15.3/Python/gc_free_threading.c)

[9] CPython Core Developers. CPython 3.15.3 `Lib/weakref.py` (2026) [https://github.com/python/cpython/blob/v3.15.3/Lib/weakref.py](https://github.com/python/cpython/blob/v3.15.3/Lib/weakref.py)

[10] Eric Snow, Eddie Elizondo. PEP 683 – Immortal Objects, Using a Fixed Refcount (2022) [https://peps.python.org/pep-0683/](https://peps.python.org/pep-0683/)

[11] Antoine Pitrou. PEP 442 – Safe object finalization (2013) [https://peps.python.org/pep-0442/](https://peps.python.org/pep-0442/)

[12] Fred L. Drake, Jr. PEP 205 – Weak References (2001) [https://peps.python.org/pep-0205/](https://peps.python.org/pep-0205/)

[13] Python Documentation. `weakref` — Weak references (2026) [https://docs.python.org/3/library/weakref.html](https://docs.python.org/3/library/weakref.html)

[14] Python Documentation. `gc` — Garbage Collector interface (2026) [https://docs.python.org/3/library/gc.html](https://docs.python.org/3/library/gc.html)

[15] Python Documentation. `queue` — A synchronized queue class (`SimpleQueue`) (2026) [https://docs.python.org/3/library/queue.html](https://docs.python.org/3/library/queue.html)

[16] Python Documentation. Data model: `object.__del__` & finalization semantics (2026) [https://docs.python.org/3/reference/datamodel.html](https://docs.python.org/3/reference/datamodel.html)

[17] Python Documentation. C API Reference Counting (2026) [https://docs.python.org/3/c-api/refcounting.html](https://docs.python.org/3/c-api/refcounting.html)

[18] Python Documentation. C API Weak Reference Objects (2026) [https://docs.python.org/3/c-api/weakref.html](https://docs.python.org/3/c-api/weakref.html)

[19] Python Documentation. What's New In Python 3.7: `gc.freeze()` & `queue.SimpleQueue` (2018) [https://docs.python.org/3/whatsnew/3.7.html](https://docs.python.org/3/whatsnew/3.7.html)

[20] Python Documentation. What's New In Python 3.12: PEP 683 Immortal Objects (2023) [https://docs.python.org/3/whatsnew/3.12.html](https://docs.python.org/3/whatsnew/3.12.html)

[21] Python Documentation. What's New In Python 3.14: `sys._is_immortal()` & Immortal Bytecode (2025) [https://docs.python.org/3/whatsnew/3.14.html](https://docs.python.org/3/whatsnew/3.14.html)

[22] Python Documentation. What's New In Python 3.15: `PyUnstable_SetImmortal` & Weakref C API Changes (2026) [https://docs.python.org/3/whatsnew/3.15.html](https://docs.python.org/3/whatsnew/3.15.html)

[23] Eddie Elizondo (Engineering at Meta). Introducing Immortal Objects for Python (2023) [https://engineering.fb.com/2023/08/15/developer-tools/immortal-objects-for-python-instagram-meta/](https://engineering.fb.com/2023/08/15/developer-tools/immortal-objects-for-python-instagram-meta/)

[24] Łukasz Langa et al. (CPython). Issue #75739 (`bpo-31558`): `gc.freeze()` — an API to mark objects as uncollectable (2017) [https://github.com/python/cpython/issues/75739](https://github.com/python/cpython/issues/75739)

[25] Simon Jagoe (Enthought) et al. (CPython). Issue #65208 (`bpo-21009`): Potential deadlock in `concurrent.futures` when garbage collection occurs during `Queue.get` (2014–2018) [https://github.com/python/cpython/issues/65208](https://github.com/python/cpython/issues/65208)

[26] Gregory P. Smith, Antoine Pitrou (CPython). Issue #76757 (`bpo-32576` / PR #5216): `concurrent.futures.thread` deadlock due to `Queue` in weakref callback (2018) [https://github.com/python/cpython/issues/76757](https://github.com/python/cpython/issues/76757)

[27] Sam Gross, Kumar Aditya (CPython). Issue #89967 (`bpo-45809`): Race condition in `WeakKeyDictionary` / `WeakValueDictionary` (2021–2024) [https://github.com/python/cpython/issues/89967](https://github.com/python/cpython/issues/89967)

[28] Sergey Miryanov et al. (CPython). Issue #134786: Types with `Py_TPFLAGS_MANAGED_WEAKREF` without `Py_TPFLAGS_HAVE_GC` crash when creating weak reference (2025) [https://github.com/python/cpython/issues/134786](https://github.com/python/cpython/issues/134786)

[29] Sentry Python Contributors. Issue #803 & PR #814: Deadlock (Hangs) during Garbage Collection because of logging in destructor and lock on `Queue` (2020) [https://github.com/getsentry/sentry-python/issues/803](https://github.com/getsentry/sentry-python/issues/803)

[30] Delgan et al. (Loguru). Issue #712 & PR #720: Deadlock when objects emit messages at garbage collection (2022) [https://github.com/Delgan/loguru/issues/712](https://github.com/Delgan/loguru/issues/712)

---

上一篇：[PY-15｜并发与并行｜threading、multiprocessing、fork 死锁与共享内存 IPC](./15-threading-multiprocessing-fork.md) · [目录](./README.md) · 下一篇：[PY-17｜内存与回收｜循环垃圾回收：从三代分代到增量 GC 与无 GIL 停顿](./17-cyclic-gc-incremental.md)
