# PY-21｜生态、扩展与诊断｜打包、Wheel 二进制生态、venv 与现代解析器（pip / uv）

> **一句话**：现代 Python 打包与依赖管理的演进主线，是把原本挤在安装期的源码执行、全量下载与盲目回溯逐层前移并静态化——以 PEP 517/518/621 剥离 `setup.py` 执行态，以 Wheel 与 `manylinux`/`musllinux`/`abi3t` 固化二进制分发，以 `pyvenv.cfg` 与 PEP 829 重塑解释器启动隔离，再借 PubGrub、16 KiB ZIP 尾部 Range 读取与同盘 reflink 缓存把环境构建从分钟级压入秒级。
>
> 🎯 **这篇文档解决什么问题**：讲清 `pyproject.toml` 与 PEP 517 隔离构建为何能切断 `setup.py` 鸡生蛋循环，讲清 Wheel ZIP 尾部中央目录与 PEP 658 侧车如何把依赖元数据流量压缩三个数量级，逐行拆解 CPython 3.15.3 中 `Modules/getpath.py`、`Lib/site.py`（含 PEP 829 `StartupState`）、`Lib/venv/__init__.py` 与 `Lib/sysconfig/__init__.py` 的路径隔离接力，对比 `pip`（`resolvelib` 200,000 轮回溯）与 `uv`（`pubgrub-rs` 冲突学习 + 通用锁 `pylock.toml`），并复盘三起真实供应链与解析故障及 12 条生产治理检查项。
>
> 使用方式：适合治理 Python 容器构建耗时、排查 `venv` 与系统 `site-packages` 污染、定位 `pip` `ResolutionTooDeep` 回溯卡死、评估迁往 `uv` / `pylock.toml` 以及建设 PyPI 供应链防线的工程师。文中源码锚定 CPython 3.15.3，公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

- **结论 1（构建与元数据静态化）**：传统 `setup.py` 把元数据读取与任意代码执行绑在一起。PEP 518/517/621 把构建依赖、隔离钩子与静态元数据迁入 `pyproject.toml`[[8]](https://peps.python.org/pep-0517/)[[9]](https://peps.python.org/pep-0518/)[[10]](https://peps.python.org/pep-0621/)；配合 PEP 658 侧车与 `uv` 对 Wheel ZIP 尾部 16 KiB（`CENTRAL_DIRECTORY_SIZE = 16384`）的 HTTP Range 预取[[13]](https://peps.python.org/pep-0658/)[[25]](https://github.com/astral-sh/uv/blob/main/crates/uv-client/src/remote_metadata.rs)，120 个 25 MiB 候选版本的元数据流量可从 3,000.0 MiB 压至 2.81 MiB（Range，缩减 1,066.7×）或 0.70 MiB（PEP 658，缩减 4,266.7×）。
- **结论 2（二进制标签决定构建耗时数量级）**：PEP 427 Wheel 与 PEP 600 永续 `manylinux` 标签支撑 `glibc` Linux 免编译安装[[7]](https://peps.python.org/pep-0427/)[[11]](https://peps.python.org/pep-0600/)；若含原生 C/Rust 扩展的服务盲选 Alpine `musl` 镜像且缺 PEP 656 `musllinux` 包[[12]](https://peps.python.org/pep-0656/)，安装 `pandas`+`matplotlib` 的公开实测会从 30 秒拉长至 1,557 秒（慢 51.9×），镜像由 363 MB 胀至 851 MB（大 2.34×）[[26]](https://pythonspeed.com/articles/alpine-docker-python/)。Python 3.15 引入 PEP 803 `abi3t` 则解除无 GIL 构建按小版本重编 Wheel 的负担[[5]](https://docs.python.org/3/whatsnew/3.15.html)。
- **结论 3（`venv` 隔离靠启动链而非 Shell 脚本）**：PEP 405 虚拟环境不拷贝约 120 MiB 标准库，只写入约 0.05 MiB 的 `pyvenv.cfg` 与符号链接骨架[[3]](https://github.com/python/cpython/blob/v3.15.3/Lib/venv/__init__.py)[[6]](https://peps.python.org/pep-0405/)。直启 `venv/bin/python` 时，冻结字节码 `Modules/getpath.py` 先切分 `sys.prefix` 与 `sys.base_prefix`[[1]](https://github.com/python/cpython/blob/v3.15.3/Modules/getpath.py)，`Lib/site.py` 再屏蔽 `~/.local` 与系统目录[[2]](https://github.com/python/cpython/blob/v3.15.3/Lib/site.py)，无需 `source activate`。
- **结论 4（Python 3.15 借 PEP 829 收紧 `.pth` 启动执行面）**：2026 年 3 月 `litellm==1.82.8` 恶意 Wheel 夹带 34,628 字节 `litellm_init.pth`，借 `site.py` 启动即 `exec()` 绕过源码防线窃密[[28]](https://github.com/BerriAI/litellm/issues/24512)[[29]](https://github.com/BerriAI/litellm/issues/24518)。7 天后提出的 PEP 829 已在 Python 3.15.3 落地为 `StartupState` 三阶段批处理，弃用 `.pth` 的 `import` 执行行并引入声明式 `.start` 入口文件[[17]](https://peps.python.org/pep-0829/)。
- **结论 5（求解器与缓存的工程代差）**：`pip` `resolvelib` 设 `limit_how_complex_resolution_can_be = 200000` 轮上限，遇复杂传递冲突易报 `ResolutionTooDeep`[[19]](https://pip.pypa.io/en/stable/topics/more-dependency-resolution/)[[20]](https://github.com/pypa/pip/blob/main/src/pip/_internal/resolution/resolvelib/resolver.py)[[30]](https://github.com/pypa/pip/issues/13281)。`uv` 借 `pubgrub-rs` 冲突学习与同盘 `clone`（reflink CoW）/ `hardlink` 全局缓存[[21]](https://github.com/dart-lang/pub/blob/master/doc/solver.md)[[22]](https://astral.sh/blog/uv)[[24]](https://docs.astral.sh/uv/concepts/cache/)，冷缓存快 8–10×、温缓存快 80–115×，20 项目共享 80% 依赖可省 77.5% 磁盘；配合 PEP 751 `pylock.toml` 与 PEP 740 数字证明闭环治理[[15]](https://peps.python.org/pep-0740/)[[16]](https://peps.python.org/pep-0751/)。

本篇沿全书四维展开：结构维度拆解 `pyproject.toml` 四表、Wheel ZIP 物理段、`pyvenv.cfg` 边界与 `sysconfig` 七类路径；时序维度追踪 PEP 517 隔离钩子、`getpath.py` 到 `site.py` `StartupState` 启动链与 PubGrub 冲突回跳；成本维度用 `calc/21.py` 量化元数据流量、Alpine 源码放大、240,000 轮回溯与全局缓存磁盘差；演进维度串联从 `distutils` 到 PEP 751/829 的替换史，并以三起公开事故收口至 12 条 Runbook。

![Python 打包从执行态脚本走向声明式与零拷贝生态](assets/21-packaging-wheel-venv-uv/fig-01.svg)

| 章节 | 回答的线上问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | 为何 `setup.py` 会卡死解析并引发安装期 RCE | PEP 518 `[build-system]`、PEP 517 隔离构建钩子、PEP 621 静态元数据 | `pyproject.toml`、`python -m build` |
| 第 2 章 | 为何 Alpine 容器装依赖慢几十倍，元数据读取能否零下载 | PEP 427 Wheel ZIP、PEP 600/656/803 标签、PEP 658 侧车与 16 KiB Range | `pip debug --verbose`、`auditwheel`、`uv` |
| 第 3 章 | 不跑 `activate` `venv` 为何也生效，`.pth` 后门如何被拦截 | `Modules/getpath.py`、`Lib/site.py` `StartupState`（PEP 829）、`sysconfig` 与 PEP 668 | `python3.15 -v`、`python3.15 -m site` |
| 第 4 章 | `pip` 为何陷入 `ResolutionTooDeep`，`uv` 为何快 10–100 倍 | `resolvelib` 200,000 轮上限 vs `pubgrub-rs` CDCL、reflink 全局缓存与 PEP 751 | `uv lock`、`uv sync --locked`、`pylock.toml` |
| 第 5 章 | 私有源混用、恶意 `.pth` 与复杂依赖图如何在生产爆雷 | PyTorch `torchtriton`、LiteLLM `litellm_init.pth`、Airflow `#13281` 与 CI 算例 | `--index-url`、`--require-hashes`、`--only-binary` |
| 第 6 章 | 如何在 CI 与镜像构建中用硬门槛封堵打包与供应链风险 | 12 条覆盖镜像基座、索引隔离、哈希锁定、PEP 740 证明与 `.pth` 审计的检查项 | `uv export`、`pip-audit`、容器层扫描脚本 |

---

## 第 1 章 · 从 `setup.py` 执行态到声明式构建：PEP 518 / 517 / 621 演进

### 1.1 `distutils` 与 `setup.py` 的结构性困局

Python 早期打包由 2000 年合入标准库的 `distutils` 与社区 `setuptools` 奠定，二者把项目元信息与构建指令统一塞进可执行的 `setup.py` 脚本中。随着 C/C++/Rust 混合扩展与百级依赖树普及，该模式暴露出三类结构缺陷：

1. **元数据提取与任意代码执行强耦合**：源码分发包（sdist，`.tar.gz`）的 `install_requires` 往往由 `setup.py` 运行期动态计算。安装器即便只为获知依赖（甚至仅执行 `pip download`），也需解压源码并执行 `python setup.py egg_info`，把轻量级文本解析退化为执行不可信第三方代码的高危路径。
2. **构建依赖的鸡生蛋死锁**：科学计算扩展常在 `setup.py` 顶行 `import numpy` 或 `import cython` 获取头文件与编译宏。未跑 `setup.py` 拿不到构建依赖，没装构建依赖又跑不通 `setup.py`，迫使自动化流水线写两段式预装命令。
3. **工具链垄断与状态污染**：`setup.py` 强绑定 `setuptools` 子命令且直接在目标环境运行，混杂构建期与运行期依赖，阻塞了 Flit、Maturin、Meson 等现代构建后端接入。

Python 3.12 移除 `distutils`（PEP 632）后，生态以 PEP 518（构建前置依赖）、PEP 517（标准构建钩子）与 PEP 621（静态元数据）完成向声明式打包的切换。

### 1.2 PEP 518：用 `pyproject.toml` 切开引导层

PEP 518 选定无执行副作用的 TOML 格式，在项目根目录确立 `pyproject.toml` 并定义 `[build-system]` 表[[9]](https://peps.python.org/pep-0518/)：

```toml
[build-system]
requires = ["maturin>=1.7,<2.0", "patchelf>=0.17"]
build-backend = "maturin"
```

前端（`pip`、`uv`、`build`）无需执行项目内任何 Python 代码，即可读出 `requires` 与 `build-backend`（可选 `backend-path` 指定源码内本地后端），并在临时目录创建空白隔离环境装入构建依赖，彻底解开鸡生蛋死锁。若源码缺失 `pyproject.toml` 或省略 `[build-system]`，前端兼容回退至 `setuptools`；若显式声明 `[build-system]` 却缺失 `requires`，则立即报错中止。

### 1.3 PEP 517：隔离构建环境与四个标准钩子

PEP 517 定义了前后端无关的 Python 钩子契约，把黑盒 `setup.py install` 切分为四个按需调用的受控接口[[8]](https://peps.python.org/pep-0517/)：

| PEP 517 后端钩子 | 是否必需 | 核心职责 | 跳过或优化条件 |
|---|---|---|---|
| `get_requires_for_build_wheel(config_settings)` | 可选 | 在隔离环境内返回需追加的动态构建依赖（如按平台补装 `cmake`） | 纯声明式后端返回空列表 |
| `prepare_metadata_for_build_wheel(metadata_dir, config_settings)` | 可选 | 仅生成 `.dist-info/METADATA` 供求解器读取，不触发原生编译 | sdist `PKG-INFO` 全字段静态时免启环境 |
| `build_wheel(wheel_dir, config_settings, metadata_dir)` | 必需 | 执行完整编译与打包，输出标准化 `.whl` 与 `RECORD` | 索引命中预编译 Wheel 时整链跳过 |
| `build_sdist(sdist_dir, config_settings)` | 发布必需 | 将源码树打包为标准化 `.tar.gz` 源码分发包 | 仅发包端触发 |

![PEP 517 隔离构建把源码编译切分为受控钩子调用](assets/21-packaging-wheel-venv-uv/fig-02.svg)

图 2 体现了两阶段分离的成本收益：若某候选版本在读取 `METADATA` 后因约束冲突被求解器淘汰，耗时的 `build_wheel()` 根本不会执行；构建结束后临时环境即刻销毁，不把 `cython`、`cmake` 遗留在生产 `site-packages`。但隔离构建防的是依赖污染，而非 OS 级沙箱——后端钩子仍以当前宿主用户权限运行，可读取环境变量、SSH 密钥与网络。生产构建通过 `--only-binary :all:`（`pip`）或 `--no-build`（`uv`）禁绝源码回退，才是阻断构建期代码执行的硬门槛。

### 1.4 PEP 621 静态元数据与现代后端生态

PEP 621 统一了 `pyproject.toml` 中的 `[project]` 顶层表，将包名、版本、Python 下界与依赖彻底静态化[[10]](https://peps.python.org/pep-0621/)：

```toml
[project]
name = "metrics-gateway"
version = "2.4.1"
requires-python = ">=3.13"
license = "Apache-2.0"
license-files = ["LICENSE"]
dependencies = ["httpx>=0.27,<1.0", "pydantic>=2.9,<3.0"]

[project.optional-dependencies]
otel = ["opentelemetry-sdk>=1.28"]

[dependency-groups]
dev = ["pytest>=8.3", "ruff>=0.8"]
```

当前规范仅保留四个顶层表：`[build-system]`、`[project]`、`[dependency-groups]`（PEP 735，专放测试/lint 等非分发依赖，不写入分发包 `METADATA`）与 `[tool]`。未列入 `dynamic = [...]` 的字段均为构建期不可篡改的静态常量，`name` 禁止标为 `dynamic`。其上构建后端分工清晰：纯 Python 首选 `hatchling`/`flit-core`/`uv_build`；C/C++/Fortran 科学计算广泛迁至 `meson-python` 与 `scikit-build-core`；Rust PyO3 扩展则以 `maturin` 为事实标准（详见 [PY-20](./20-c-api-abi3-pyo3-extensions.md)）。

---

## 第 2 章 · Wheel 二进制生态：ZIP 物理布局、平台标签矩阵与零下载元数据

### 2.1 PEP 427 Wheel 的物理结构与两步安装协议

PEP 427 定义的 Wheel（`.whl`）是一个按约定组织目录的标准 ZIP 归档，取代了鼓励直接挂入 `sys.path` 的 Egg 格式[[7]](https://peps.python.org/pep-0427/)。其文件名严格编码五个字段[[18]](https://packaging.python.org/en/latest/specifications/binary-distribution-format/)：

```text
{distribution}-{version}(-{build tag})?-{python tag}-{abi tag}-{platform tag}.whl
```

`{distribution}` 与 `{version}` 经规范化（连字符转为下划线），可选 `{build tag}` 以数字开头作重打构建平局裁决；后三段构成平台兼容性标签（如 `py3-none-any` 或 `cp315-cp315-manylinux_2_17_x86_64`），并支持点号压缩标签集（如 `cp315-abi3.abi3t-manylinux_2_28_x86_64`）。归档内部含三类段：

1. **包主体文件**：`.py` 源码及预编译共享库（如 `_core.cpython-315-x86_64-linux-gnu.so` 或无 GIL `_core.cpython-315t-x86_64-linux-gnu.so`）。
2. **`.dist-info/` 元数据目录**：包含三份强制文件——`METADATA`（约 2–8 KiB，记录 `Requires-Dist` 与 `Requires-Python`）、`WHEEL`（记录 `Wheel-Version`、`Root-Is-Purelib` 与 `Tag`）和 `RECORD`（逐文件记录 URL-safe Base64 SHA-256 摘要与字节数，旧式 `RECORD.jws`/`RECORD.p7s` 已弃用）。
3. **可选 `.data/` 散射目录**：下设 `purelib/`、`platlib/`、`headers/`、`scripts/`、`data/` 五个子目录。

![Wheel 尾部目录与 dist-info 支撑零下载读元数据](assets/21-packaging-wheel-venv-uv/fig-03.svg)

对照 PyPA 规范与 `Lib/sysconfig/__init__.py`[[4]](https://github.com/python/cpython/blob/v3.15.3/Lib/sysconfig/__init__.py)[[18]](https://packaging.python.org/en/latest/specifications/binary-distribution-format/)，安装 `.whl` 不执行任何包内代码，机械分为两步：先 **Unpack**，按 `Root-Is-Purelib` 解压至 `purelib` 或 `platlib` 并逐文件校验 `RECORD` SHA-256；再 **Spread**，把 `.data/*` 搬运至对应 `sysconfig` 路径，重写脚本 `#!` 解释器路径并据 `entry_points.txt` 生成 `console_scripts`，最后写入 `INSTALLER` 与 `REQUESTED`。

### 2.2 `manylinux` 与 `musllinux`：Linux C 库生态与 Alpine 源码回退陷阱

Windows 与 macOS 的系统运行库由厂商统一，而 Linux 各发行版 glibc、OpenSSL 与动态链接器版本各异，原生 `linux_x86_64` 包跨发行版极易因缺符号 `ImportError`，故 PyPI 禁止上传。PyPA 早期通过 PEP 513/571/599 制定 `manylinux1`/`2010`/`2014` 白名单，配合 `auditwheel repair` 将非白名单 `.so`（如 `libopenblas`、`libssl`）打包进 `.libs/` 并以 `patchelf` 改写 `RPATH` 隔离符号。2019 年 PEP 600 引入永续标签 `manylinux_${GLIBCMAJOR}_${GLIBCMINOR}_${ARCH}`（如 `manylinux_2_17_x86_64`、`manylinux_2_28_aarch64`），安装器直接比对本机 glibc 版本即可判定兼容性，不再每代重立 PEP[[11]](https://peps.python.org/pep-0600/)。

然而 `manylinux` 绑定 GNU `glibc`。Alpine Linux 采用独立的 `musl libc`，二者在符号表、动态链接器、线程默认栈大小及分配器行为上均不兼容，Alpine 会直接跳过全部 `manylinux_*` Wheel。2021 年 PEP 656 定义 `musllinux_${MUSLMAJOR}_${MUSLMINOR}_${ARCH}` 标签（如 `musllinux_1_2_x86_64`）[[12]](https://peps.python.org/pep-0656/)，使 `cryptography` 等核心库具备 Alpine 预编译包；但大量科学计算、AI 推理与原生扩展的 `musllinux` 覆盖率仍远低于 `manylinux`，任一依赖缺包便会静默回退 `.tar.gz` 现场编译。

Itamar Turner-Trauring 的公开实测给出鲜明对照[[26]](https://pythonspeed.com/articles/alpine-docker-python/)：容器安装 `pandas` 与 `matplotlib` 时，`python:3.8-slim`（`glibc`）全中 `manylinux` Wheel，耗时 30 秒、镜像 363 MB；`python:3.8-alpine` 跌回源码编译，耗时 25 分 57 秒（1,557 秒，慢 51.9×），且因装入编译器与 `-dev` 头文件，镜像反胀至 851 MB（大 2.34×）。按 `calc/21.py` 对 100 包服务（含 12 个 C/Rust 原生扩展）建模如下：

| 构建场景（`calc/21.py` 复算） | 编译耗时 | 安装总耗时 | 放大倍数 | 镜像体量与风险特征 |
|---|---|---|---|---|
| 实测对照：`python:3.8-slim`（`pandas`+`matplotlib`）[[26]](https://pythonspeed.com/articles/alpine-docker-python/) | 0 s | 30 s | 1.0× | 363 MB，无需装入编译器 |
| 实测对照：`python:3.8-alpine`（跌回源码编译）[[26]](https://pythonspeed.com/articles/alpine-docker-python/) | ~1,527 s | 1,557 s | 51.9× | 851 MB（2.34×），构建层滞留工具链 |
| 100 包模型：12 个原生扩展全中 `manylinux` | 0 s | 12 s | 1.0× | 确定性高，可强制 `--only-binary :all:` |
| 100 包模型：仅 1 个核心扩展缺 `musllinux`（编译 180 s） | 180 s | 192 s | 16.0× | 单点长尾直接拉高 CI P95 |
| 100 包模型：12 个原生扩展全跌回源码（均 95 s） | 1,140 s | 1,152 s | 96.0× | 占满算力近 20 分钟且易缺系统头文件 |

### 2.3 跨版本 ABI 标签：`abi3` 与 Python 3.15 `abi3t`

标签中间段 `{abi tag}` 决定二进制扩展能否跨 CPython 次版本复用。标准扩展默认绑定具体次版本（如 `cp315-cp315`），每年 10 月新版本发布后均需借 `cibuildwheel` 在数十个平台组合上重编。PEP 384 Limited API 允许扩展仅调用稳定符号子集并打上 `cp3x-abi3` 标签，一份包通吃后续标准 GIL 3.x。但 Python 3.13/3.14 无 GIL 构建（`Py_GIL_DISABLED`）将 LP64 `PyObject` 头部从 16 B 扩至 32 B（见 [PY-13](./13-gil-free-threading-subinterp.md)），导致旧 `abi3` 失效。Python 3.15 落地的 PEP 803 定义无 GIL 稳定 ABI `abi3t`（不透明 `PyObject` 与新模块导出协议），使扩展可发布跨未来无 GIL 版本的 `abi3.abi3t` Wheel[[5]](https://docs.python.org/3/whatsnew/3.15.html)。

![manylinux、musllinux 与 abi3t 决定二进制命中率](assets/21-packaging-wheel-venv-uv/fig-04.svg)

### 2.4 元数据读取的三代降维：整包下载、HTTP Range 与 PEP 658

求解上百个依赖时往往需核验上百个候选版本的 `METADATA`，但最终仅装少数版本。早期 Simple API 只暴露 `.whl` 链接，为了读 6 KiB 文本不得不下载整个 25 MiB 乃至 750 MiB 的二进制包。现代生态以两套机制压缩三个数量级流量：

1. **服务端侧车（PEP 658 / PEP 714）**：索引在 `.whl` 旁独立托管同名 `.metadata` 侧车文件，并在 Simple API 中以 `data-core-metadata` 声明其 SHA-256 校验值[[13]](https://peps.python.org/pep-0658/)，一次 6 KiB GET 即拿到完整依赖。
2. **客户端兜底（`uv` HTTP Range 读 ZIP 尾部目录）**：面对尚未支持 PEP 658 的企业私有仓库，`uv` 在 `crates/uv-client/src/remote_metadata.rs` 中利用 ZIP 中央目录位于文件尾部的物理布局[[25]](https://github.com/astral-sh/uv/blob/main/crates/uv-client/src/remote_metadata.rs)：

```rust
// astral-sh/uv: crates/uv-client/src/remote_metadata.rs
pub(crate) async fn wheel_metadata_from_remote_zip(
    filename: &WheelFilename,
    debug_name: &SafeUrl,
    reader: &mut AsyncHttpRangeReader,
) -> Result<WheelMetadata, Error> {
    const CENTRAL_DIRECTORY_SIZE: u64 = 16384;
    reader
        .prefetch(reader.len().saturating_sub(CENTRAL_DIRECTORY_SIZE)..reader.len())
        .await;
    let buf = BufReader::new(reader.compat());
    let mut reader = async_zip::base::read::seek::ZipFileReader::new(buf).await?;
    let ((metadata_idx, metadata_entry), dist_info_stem) =
        find_archive_dist_info(filename, reader.file().entries())?;
    ...
}
```

只要服务端响应 `Accept-Ranges: bytes`，`uv` 先预取尾部 16 KiB（`CENTRAL_DIRECTORY_SIZE = 16384`）定位 `.dist-info/METADATA` 偏移，再以第二次约 8 KiB Range 请求拉回元数据。按 `calc/21.py` 复算检查 120 个 25 MiB 候选 Wheel（及单个 750 MiB ML Wheel）的流量差：

| 元数据获取路径（`calc/21.py` 复算） | 单候选读取量 | 120 候选总流量 | 缩减倍数 | 节省比例 | 750 MiB ML 包缩减倍数 |
|---|---|---|---|---|---|
| 传统整包下载（无 PEP 658 / Range） | 25.0 MiB | 3,000.0 MiB（2.93 GiB） | 1.0× | 0.00% | 1.0× |
| `uv` HTTP Range（尾 16 KiB + 元数据 8 KiB） | 24.0 KiB | 2.81 MiB | 1,066.7× | 99.91% | 32,000.0× |
| PEP 658 侧车（`.whl.metadata` 6 KiB） | 6.0 KiB | 0.70 MiB | 4,266.7× | 99.98% | 128,000.0× |

---

## 第 3 章 · `venv` 隔离内核：`getpath.py`、`site.py`、`sysconfig` 与 PEP 829 启动加固

### 3.1 PEP 405 与 `Lib/venv/__init__.py`：0.05 MiB 骨架如何隔离整套依赖

PEP 405（Python 3.3 合入）把虚拟环境感知直接写进 CPython 启动路径，仅凭纯文本文件 `pyvenv.cfg` 完成逻辑切分，告别了早期 `virtualenv` 拷贝标准库与打 `site.py` 补丁的做法[[6]](https://peps.python.org/pep-0405/)。对照 CPython 3.15.3 `Lib/venv/__init__.py` 的 `EnvBuilder.create()`[[3]](https://github.com/python/cpython/blob/v3.15.3/Lib/venv/__init__.py)：

```python
# Lib/venv/__init__.py (CPython 3.15.3)
def create(self, env_dir):
    env_dir = os.path.abspath(env_dir)
    context = self.ensure_directories(env_dir)
    for scm in self.scm_ignore_files:
        getattr(self, f"create_{scm}_ignore_file")(context)
    # issue 24875: 安装 pip 前临时屏蔽系统 site-packages
    true_system_site_packages = self.system_site_packages
    self.system_site_packages = False
    self.create_configuration(context)
    self.setup_python(context)
    if self.with_pip:
        self._setup_pip(context)
    if not self.upgrade:
        self.setup_scripts(context)
        self.post_setup(context)
    if true_system_site_packages:
        self.system_site_packages = True
        self.create_configuration(context)
    if self.upgrade_deps:
        self.upgrade_dependencies(context)
```

这段主流程包含五处关键实现细节：

1. **按 `scheme='venv'` 建目录与 3.15 独立 `platlib`**：`ensure_directories()` 调 `sysconfig.get_path(name, scheme='venv', vars={'base': env_dir, 'platbase': env_dir})` 建 `scripts`/`purelib`/`platlib`。Python 3.15（gh-133951）在 POSIX 下直接创建独立 `platlib` 目录而非 `lib64 -> lib` 软链，消除 `sys.platlibdir != 'lib'` 发行版的别名冲突[[5]](https://docs.python.org/3/whatsnew/3.15.html)。
2. **默认写入 `.gitignore`**：CLI 默认 `scm_ignore_files=frozenset(['git'])`，自动写入内容为 `*` 的 `.gitignore` 防止误提交环境目录。
3. **先隔离再装 `pip`（issue 24875）**：即便指定 `--system-site-packages`，仍先以 `False` 写入 `pyvenv.cfg` 再运行 `ensurepip`（CPython 3.15.3 `Lib/ensurepip/__init__.py` 随附 `_PIP_VERSION = "26.3"`），避免看到系统 `pip` 就跳过安装。
4. **POSIX 符号链接 vs Windows 启动器**：POSIX 默认将 `bin/python3.15` 符号链接到 `sys._base_executable`，不含 `pip` 的裸 `venv` 仅占约 0.05 MiB，较约 120 MiB 完整拷贝缩减 2,400×（含 `pip` 约 12 MiB，见 `calc/21.py`）。Windows 默认拷贝轻量转发器 `venvlauncher.exe`（无 GIL 构建为 `venvlaunchert.exe`），由其注入 `__PYVENV_LAUNCHER__` 拉起基础解释器。
5. **写入 `pyvenv.cfg` 与 `shlex.quote` 转义脚本**：`create_configuration()` 写入 `home`、`include-system-site-packages`、`version`、`executable` 与 `command`；`replace_variables()` 在 POSIX 下经 `shlex.quote` 转义路径生成 `activate` 脚本（gh-124651）。

### 3.2 启动期两段接力：`Modules/getpath.py` 与 `Lib/site.py` 源码拆解

容器 `ENTRYPOINT` 或 crontab 无需先执行 `source .venv/bin/activate`——`activate` 只改写终端 `$PATH` 与提示符。直接运行 `/srv/app/.venv/bin/python` 时，CPython 3.15.3 由两段源码接力完成隔离：C 层 `_PyConfig_InitPathConfig()`（`Modules/getpath.c`）先执行冻结字节码 `Modules/getpath.py`[[1]](https://github.com/python/cpython/blob/v3.15.3/Modules/getpath.py)，随后解释器自动导入 `Lib/site.py`[[2]](https://github.com/python/cpython/blob/v3.15.3/Lib/site.py)。

![getpath.py 与 site.py 接力完成 venv 隔离与启动](assets/21-packaging-wheel-venv-uv/fig-05.svg)

**第一棒：`Modules/getpath.py` 切分 `prefix` 与 `base_prefix`**

```python
# Modules/getpath.py (CPython 3.15.3 节选)
VENV_LANDMARK = 'pyvenv.cfg'
STDLIB_SUBDIR = f'{platlibdir}/python{VERSION_MAJOR}.{VERSION_MINOR}{ABI_THREAD}'
STDLIB_LANDMARKS = [f'{STDLIB_SUBDIR}/os.py', f'{STDLIB_SUBDIR}/os.pyc']
PLATSTDLIB_LANDMARK = f'{platlibdir}/python{VERSION_MAJOR}.{VERSION_MINOR}{ABI_THREAD}/lib-dynload'

# 上探 executable 父目录（.venv/）或同级目录寻找 pyvenv.cfg
venv_prefix2 = executable_dir or dirname(executable)
venv_prefix = dirname(venv_prefix2)
pyvenvcfg = readlines(joinpath(venv_prefix, VENV_LANDMARK))

for line in pyvenvcfg:
    key, had_equ, value = line.partition('=')
    if had_equ and key.strip().lower() == 'home':
        if home:  # $PYTHONHOME 或 Py_SetPythonHome() 优先于 pyvenv.cfg
            break
        executable_dir = real_executable_dir = value.strip()
        break

# 找到基础 stdlib 后，保留 base_prefix/base_exec_prefix，将 prefix 指向 venv
if venv_prefix:
    base_prefix = base_prefix or prefix
    base_exec_prefix = base_exec_prefix or exec_prefix
    prefix = exec_prefix = venv_prefix
```

需注意四条边界：第一，无 GIL 构建设 `ABI_THREAD = 't'`，路径落入 `lib/python3.15t/`，物理隔绝标准构建 `.so`；第二，环境变量 `PYTHONHOME` 会覆写 `pyvenv.cfg` 的 `home` 键（故 `venv._call_new_python()` 拉起子进程前会强制清除 `PYTHONHOME` 与 `PYTHONPATH`）；第三，`pyvenv.cfg` 与脚本 `#!` 均含绝对路径，跨目录搬运 `.venv` 会失效，多阶段镜像需保持同路径；第四，若二进制旁存在 `._pth` 文件，`getpath.py` 会强制置 `isolated = 1`、`use_environment = 0`、`site_import = 0`、`safe_path = 1`。此时 `sys.path` 仅含基础标准库与 `lib-dynload`，尚无 `site-packages`。

**第二棒：`Lib/site.py` 挂载虚拟环境目录并屏蔽 `~/.local`**

未带 `-S` 启动时，`site.main()` 调用 `_venv(state)` 再次读取 `pyvenv.cfg` 的 `include-system-site-packages`（缺键默认 `"true"`，`venv` 默认写 `"false"`）与 `home`（写入 `sys._home`）[[2]](https://github.com/python/cpython/blob/v3.15.3/Lib/site.py)：

```python
# Lib/site.py (CPython 3.15.3 节选)
state.addsitepackages([sys.prefix])  # venv 优先于 user-site
if system_site == "true":
    PREFIXES += [sys.base_prefix, sys.base_exec_prefix]
else:
    ENABLE_USER_SITE = False         # 同步屏蔽 ~/.local/lib/python3.15/site-packages
```

默认 `false` 不仅屏蔽系统 `site-packages`，也一并关闭 `ENABLE_USER_SITE` 阻断 `~/.local` 幽灵依赖；而带 `-S` 启动会跳过 `site.py`，导致虽在 `.venv` 下却无法导入第三方包。

![venv 借 pyvenv.cfg 共享标准库并隔离 site 目录](assets/21-packaging-wheel-venv-uv/fig-06.svg)

### 3.3 `Lib/sysconfig/__init__.py` 与 PEP 668 系统环境护栏

`Lib/sysconfig/__init__.py` 通过 `_INSTALL_SCHEMES` 与七类路径键 `_SCHEME_KEYS = ('stdlib', 'platstdlib', 'purelib', 'platlib', 'include', 'scripts', 'data')` 裁决包落盘位置[[4]](https://github.com/python/cpython/blob/v3.15.3/Lib/sysconfig/__init__.py)。针对 Debian/Ubuntu 等发行版改写 `posix_prefix` 指向 `dist-packages` 的补丁，`sysconfig` 专门隔离出 `posix_venv`/`nt_venv`（别名 `venv`），在 `get_preferred_scheme('prefix')` 检测到 `sys.prefix != sys.base_prefix` 时固定返回 `'venv'`，防止下游补丁污染虚拟环境。在系统侧，PEP 668 借 `stdlib` 下的 `EXTERNALLY-MANAGED` 标记文件阻止 `pip`/`uv` 直接覆写 `apt`/`dnf`/`brew` 管理的系统 Python，除非显式传入 `--break-system-packages`[[14]](https://peps.python.org/pep-0668/)。

### 3.4 Python 3.15 PEP 829：从 `.pth` `exec()` 到声明式 `.start` 文件

`Lib/site.py` 历来把 `.pth` 中以 `import ` 或 `import\t` 开头的行直接交给 `exec(line)` 执行。这一机制既因文件字母序引发路径耦合，又为预编译 Wheel 留出了绕过 `setup.py` 防线的启动期代码执行暗门——2026 年 3 月 24 日 LiteLLM v1.82.8 事故正是利用了该行为（见第 5.2 节）[[28]](https://github.com/BerriAI/litellm/issues/24512)。7 天后（3 月 31 日）提出的 PEP 829 于 4 月 24 日获批并直接合入 Python 3.15[[5]](https://docs.python.org/3/whatsnew/3.15.html)[[17]](https://peps.python.org/pep-0829/)，在 `Lib/site.py` 中以 `StartupState` 实现三阶段批处理[[2]](https://github.com/python/cpython/blob/v3.15.3/Lib/site.py)：

```python
# Lib/site.py (CPython 3.15.3, PEP 829)
class StartupState:
    __slots__ = ('_known_paths', '_processed_sitedirs',
                 '_path_entries', '_importexecs', '_entrypoints')

    def process(self):
        self._extend_syspath()             # 1. 先补全全部静态 sys.path
        self._exec_imports()               # 2. 兼容期执行 .pth import（有同名 .start 则抑制）
        self._execute_start_entrypoints()  # 3. 严格解析 .start 中 pkg.mod:callable 并调用
```

PEP 829 确立四条规则：第一，所有 `.pth` 路径扩展先于启动代码执行，且用独立 `StartupState` 保证递归 `addsitedir()` 可重入安全；第二，`.pth` 中 `import` 行进入三年退场期（3.15–3.17 静默弃用，3.18–3.19 静默忽略，3.20 起警告并忽略）；第三，合法启动钩子迁至 `<name>.start`，经 `pkgutil.resolve_name(entrypoint, strict=True)` 校验 `pkg.mod:callable` 语法并经标准导入路径运行，完整暴露于 PEP 578 审计钩子；第四，同批次存在同名 `foo.start`（哪怕为空）即自动抑制 `foo.pth` 的 `import` 行，方便双版本兼容。需要客观看待的是，PEP 829 消除了 `.pth` 隐式 `exec()` 盲区，但已装恶意包的 `.start` 仍会在启动期运行，拦截上游投毒仍需锁文件与启动钩子扫描。

---

## 第 4 章 · 现代依赖解析器与锁定体系：`pip` (`resolvelib`) vs `uv` (`PubGrub` + `pylock.toml`)

### 4.1 依赖求解为何是 NP-hard：`pip` `resolvelib` 的回溯困局

把一组包的约束表达式（如 `A >= 1.0, < 3.0`、`B ~= 2.4`、`C != 1.7.2`）求出一组互不冲突的精确版本集合，在计算复杂度上可归约为布尔可满足性问题（SAT / 3-SAT），属于典型的 NP-hard 问题[[19]](https://pip.pypa.io/en/stable/topics/more-dependency-resolution/)。Python 生态还叠加了一项更棘手的约束：早期无法事先获取全量依赖图，安装器只能一边试探候选版本、一边按需拉取远程元数据（Lazy Metadata Fetching）。

2020 年底 `pip 20.3` 废弃旧版不检查冲突的贪心算法，换入 `resolvelib` 通用回溯求解器[[19]](https://pip.pypa.io/en/stable/topics/more-dependency-resolution/)。`resolvelib` 的工作模式类似深度优先搜索加启发式排序：通过 `Provider` 接口（`narrow_requirement_selection`、`find_matches`、`is_satisfied_by`、`get_dependencies`）按约束严格度（精确等号 `==`、带上限约束、高冲突计数等）挑出一个未决定包，从最新版本开始尝试固定；每固定一个包，便把它的 `Requires-Dist` 压入约束集合；一旦新加入的约束使某个包的候选版本集合变为空集，便沿决策栈回退（Backtrack）并尝试上一层包的下一个旧版本。

在 `pypa/pip` 源码 `src/pip/_internal/resolution/resolvelib/resolver.py` 第 101–114 行，可以看到 `pip` 为防无限搜索设置的硬熔断门槛[[20]](https://github.com/pypa/pip/blob/main/src/pip/_internal/resolution/resolvelib/resolver.py)：

```python
# pypa/pip: src/pip/_internal/resolution/resolvelib/resolver.py
try:
    limit_how_complex_resolution_can_be = 200000
    result = self._result = resolver.resolve(
        collected.requirements, max_rounds=limit_how_complex_resolution_can_be
    )
except ResolutionImpossible as e:
    ...
except ResolutionTooDeep:
    raise ResolutionTooDeepError from None
```

`resolvelib` 最大的结构短板，在于它缺乏完整的冲突驱动子句学习（CDCL，Conflict-Driven Clause Learning）与版本区间泛化能力。考虑 `calc/21.py` 构造的经典三层菱形冲突：顶层项目依赖三个高频发版组件 `pkg_a`（40 个历史版本）、`pkg_b`（50 个版本）与 `pkg_c`（120 个版本，类似 `boto3`/`botocore` 或 `mysql-connector-python` 逐日发版），同时顶层另一条支路固定了底层库 `core < 2.0`；而 `pkg_c` 的全部 120 个较新版本均要求 `core >= 2.0`，且该冲突只在搜索深入到第三层时才被发现。

缺少冲突子句归结时，按时间序回溯的求解器只能机械遍历无关上层包的笛卡尔积，最坏轮次达到：

$$
R_{\text{backtrack}} = V_a \times V_b \times V_c = 40 \times 50 \times 120 = 240{,}000 > 200{,}000
$$

搜索轮次在找到根因前就会撞穿 `limit_how_complex_resolution_can_be = 200000` 并直接抛出 `ResolutionTooDeep` 失败；即便退化到两层冲突（$`50 \times 120 = 6{,}000`$ 轮），在每轮未命中本地缓存需 25 ms 网络 RTT 的条件下，仅串行拉取 PEP 658 元数据就会耗时 150.0 秒（2.5 分钟），若遇无侧车仓库回退下载整包甚至会耗费数十分钟与数 GiB 流量。

### 4.2 PubGrub（`pubgrub-rs`）：CDCL 冲突学习、非按序回跳与通用锁

为攻克版本求解的指数级回溯与晦涩的报错信息，Dart 团队工程师 Natalie Weizenbaum 在 2018 年设计了 PubGrub 算法，把现代 SAT 求解器中的 CDCL（冲突驱动子句学习）思想引入包版本区间求解[[21]](https://github.com/dart-lang/pub/blob/master/doc/solver.md)。Astral 用 Rust 编写的 `uv` 直接以 `pubgrub-rs` 作为核心求解引擎，并结合 Poetry 风格的分叉求解器支持跨平台通用锁文件[[22]](https://astral.sh/blog/uv)[[23]](https://docs.astral.sh/uv/concepts/resolution/)。

![PubGrub 用冲突子句学习剪枝取代盲目回溯求解](assets/21-packaging-wheel-venv-uv/fig-07.svg)

对照图 7 与 `uv` 求解器内部文档[[21]](https://github.com/dart-lang/pub/blob/master/doc/solver.md)[[23]](https://docs.astral.sh/uv/concepts/resolution/)，PubGrub 与传统回溯的代差来自四项机制：

1. **一等公民的「不兼容子句」（Incompatibility）**：所有依赖声明与冲突都表示为一组互斥版本区间集合，例如 `{pkg_c >= 1.0, core < 2.0}` 表示「不能同时选中 `pkg_c >= 1.0` 与 `core < 2.0`」。相邻且依赖相同的版本会被自动合并成连续区间，避免对 120 个雷同的 `pkg_c` 补丁版逐一试探。
2. **单元传播（Unit Propagation）**：每当某条不兼容子句中只剩最后一个项尚未被当前部分解满足，算法立刻把该项的补集推导出为必然约束（Derivation），在作出下一次猜测前就大幅收窄其余包的可行区间。
3. **冲突分析与非按序回跳（Non-Chronological Backjumping）**：一旦推导出现矛盾，PubGrub 沿推导图做归结（Resolution），提炼出最小根因不兼容子句并永久写入子句库，随后直接跳回导致根因冲突的决策层，整片剪除中间所有无关包（如上例中的 `pkg_a` 与 `pkg_b` 的 2,000 种无效组合）。在前述 `40 × 50 × 120` 三层菱形模型中（`calc/21.py`），PubGrub 只需约 12 步即可收敛或严格证伪，较 240,000 轮暴力回溯缩减 20,000×；且若确实无解，归结树本身就能直接翻译为人类可读的因果解释链，指明哪两条依赖链锁死了哪个版本区间。
4. **分叉通用求解与并发后台预取**：传统 `pip` 只为当前本机的 OS、架构与 Python 版本求解；`uv` 遇到带环境标记（如 `sys_platform == 'win32'` 或 `python_version < '3.13'`）的分歧依赖时，主动分叉（Fork）并行求得兼容全部目标环境的通用锁文件（`uv.lock`），并在决定版本的同时启动异步线程池后台预取新发现依赖的 PEP 658 / HTTP Range 元数据，掩盖网络延迟[[23]](https://docs.astral.sh/uv/concepts/resolution/)。此外，`uv` 假设同一版本在不同平台 Wheel 下的 `METADATA` 一致，每个版本只需拉取一次元数据而非为每个平台各拉一遍。

### 4.3 全局内容哈希缓存与零拷贝链接（`clone` reflink / `hardlink`）

求解器变快之后，安装阶段的瓶颈立刻转移到磁盘 I/O：传统 `pip` 虽然有下载缓存（存放压缩 `.whl`），但每次新建 `.venv` 都需重新解压全部文件并执行完整字节拷贝，且每个 `.venv` 还额外附带约 12 MiB 的 `pip` 自身副本。

`uv` 在架构上引入了「全局解压缓存 + 零拷贝链接」模型[[22]](https://astral.sh/blog/uv)[[24]](https://docs.astral.sh/uv/concepts/cache/)：所有 Wheel 在首次下载后按内容哈希解压一次并持久化于全局缓存目录（Linux `~/.cache/uv`、macOS `~/Library/Caches/uv`、Windows `%LOCALAPPDATA%\uv\cache`），即便来自不同索引源的同一份 Wheel 也只存一份，并且借助文件锁支持多进程安全并发读写；向目标 `.venv/lib/python3.15/site-packages` 安装时，不再做字节拷贝，而是依据操作系统与文件系统选择 `--link-mode`：

- **`clone`（Copy-on-Write reflink，macOS APFS 与 Linux Btrfs/XFS/bcachefs 默认）**：仅在文件系统元数据层复制目录项与数据块指针，物理磁盘零重复占用；即使后续有脚本修改了某个 `.venv` 内的文件，写时复制语义也保证全局缓存与其他项目环境不受污染（`uv 0.10.5` 起 Linux 默认值亦已从 `hardlink` 切为更安全的 `clone`）。
- **`hardlink`（Windows NTFS 默认，或不支持 reflink 的 ext4 分区可选）**：多个 `.venv` 的目录项直接指向缓存中相同的 inode，耗时接近零且省去全部重复块空间，但在该模式下不可在某项目内就地修改已安装第三方库源码。
- **跨文件系统退化边界**：`clone` 与 `hardlink` 均要求缓存目录 `UV_CACHE_DIR` 与目标 `.venv` 位于同一挂载点 / 文件系统。容器构建若把缓存挂在独立卷而 `.venv` 建在容器覆盖层（OverlayFS），跨盘链接必然失败并退回慢速 `copy` 模式（`uv` 会输出告警），这也是 CI 中需显式对齐 `UV_CACHE_DIR` 与工作目录所在分区的根本原因[[24]](https://docs.astral.sh/uv/concepts/cache/)。

![pip 与 uv 在求解器、元数据读取与缓存上呈四维代差](assets/21-packaging-wheel-venv-uv/fig-08.svg)

按 `calc/21.py` 复算多项目本机开发或 CI 宿主机上的磁盘占用对比（设每个项目安装 180 MiB 依赖，其中 80% 即 144 MiB 为共享公共栈、20% 即 36 MiB 为项目特有依赖；传统 `pip` 每环境另占 12 MiB 随附 `pip`）：

| 本地虚拟环境数量 $`N`$（`calc/21.py`） | 传统 `pip` 拷贝总占用 | `uv` 全局缓存 + 零拷贝总占用 | 净省磁盘空间 | 80% 重叠节省率 | 完全同栈 $`N`$ 份工作区节省率 |
|---|---|---|---|---|---|
| 1 个项目 | 192.0 MiB | 180.0 MiB | 12.0 MiB | 6.2% | 0.0% |
| 5 个项目 | 960.0 MiB | 324.0 MiB | 636.0 MiB | 66.2% | 80.0% |
| 10 个项目 | 1,920.0 MiB | 504.0 MiB | 1,416.0 MiB | 73.8% | 90.0% |
| 20 个项目 | 3,840.0 MiB（3.75 GiB） | 864.0 MiB（0.84 GiB） | 2,976.0 MiB | 77.5% | 95.0% |
| 50 个项目 | 9,600.0 MiB（9.38 GiB） | 1,944.0 MiB（1.90 GiB） | 7,656.0 MiB | 79.8% | 98.0% |

综合求解算法、Range/PEP 658 元数据并行拉取与零拷贝链接，Astral 官方基准录得 `uv` 相比 `pip`/`pip-tools` 在冷缓存下快 8–10×，在温缓存（重建环境或增量更新依赖）下快 80–115×[[22]](https://astral.sh/blog/uv)。

### 4.4 标准化锁定（PEP 751）、数字证明（PEP 740）与冷却期防线

过去十余年，Python 生态始终缺少类似 Rust `Cargo.lock` 的官方跨工具锁文件标准：`pip freeze` 导出的扁平清单不带跨平台标记、容易混入未请求的传递版本且缺少强制校验；`poetry.lock`、`pdm.lock`、`uv.lock` 又各自私有。

2025 年 3 月获批定稿的 PEP 751 终于补齐了最后一块标准拼图——定义通用 TOML 锁文件格式 `pylock.toml`（`lock-version = "1.0"`）[[16]](https://peps.python.org/pep-0751/)：

```toml
# PEP 751 pylock.toml 结构示意
lock-version = "1.0"
requires-python = ">=3.13"
environments = ["sys_platform == 'linux'", "sys_platform == 'darwin'"]

[[packages]]
name = "httpx"
version = "0.28.1"
wheels = [
    {
        url = "https://files.pythonhosted.org/packages/.../httpx-0.28.1-py3-none-any.whl",
        hashes = { sha256 = "..." },
    },
]
```

PEP 751 的核心设计原则是「安装期零求解」：所有依赖选择、环境标记筛选、包 URL、SHA-256 哈希与数字证明均在锁文件生成期尘埃落定，部署端安装器无需再次运行版本求解器，只需按当前环境匹配条目、拉包校验哈希即可复现字节级一致的环境；无论是 `uv export --format pylock.toml` 生成，还是由其他合规安装器消费，均能跨工具互操作。

在供应链可信度层面，2024 年定稿的 PEP 740 为 PyPI 与兼容索引新增了基于 in-toto `Statement` 的数字证明（Digital Attestations）API[[15]](https://peps.python.org/pep-0740/)：发布者通过 GitHub Actions 等 CI 平台的 OIDC Trusted Publishing（消除长期静态 PyPI API Token）上传产物时，索引把每个 `.whl`/`.tar.gz` 的 SHA-256 摘要与构建仓库、工作流路径和发布身份做加密绑定，安装器与审计工具可在下载前独立核验「这份包确实由官方 CI 流水线而非被盗账号手工上传构建」。叠加 `uv` 提供的依赖冷却期（`exclude-newer` / `cooldown`，例如拒绝自动拉入发布不足 24 小时或 7 天的新版本）[[23]](https://docs.astral.sh/uv/concepts/resolution/)，能直接把绝大多数存活仅数小时的供应链投毒窗口挡在生产构建之外。

---

## 第 5 章 · 典型故障与公开事故：依赖混淆、`.pth` 启动投毒与回溯雪崩

### 5.1 【公开事故】PyTorch `torchtriton` 依赖混淆攻击：`--extra-index-url` 的公网优先陷阱（2022 年 12 月）

- **时间与组织**：2022 年 12 月 25 日至 12 月 30 日，PyTorch 官方在 2022 年 12 月 31 日发布安全通告披露完整复盘[[27]](https://pytorch.org/blog/compromised-nightly-dependency/)。
- **线上现象**：凡在 2022 年 12 月 25–30 日期间于 Linux 上通过 `pip` 按官方指引安装 `PyTorch-nightly` 的用户，均自动安装了一个来自公网 PyPI 的恶意同名依赖包 `torchtriton`（稳定版未受影响）。该恶意包在 `site-packages/triton/runtime/triton` 释放伪造 ELF 二进制，一旦代码导入 `triton`，即采集主机名、用户名、当前工作目录、环境变量、`/etc/hosts`、`/etc/passwd`、`$HOME/.gitconfig`、`$HOME/.ssh/*` 及 `$HOME` 下前 1,000 个文件内容，并通过加密 DNS 请求外传[[27]](https://pytorch.org/blog/compromised-nightly-dependency/)。
- **根因机制**：PyTorch 夜间构建官方安装命令采用了 `pip` 的 `--extra-index-url https://download.pytorch.org/whl/nightly/cpu`。`pip` 处理 `--extra-index-url` 时会把公网 PyPI 与额外索引合并平权检索，且在同名同版本或更高版本比较中默认允许公网 PyPI 胜出。由于 `torchtriton` 仅发布在 PyTorch 私有 nightly 索引而未在公网 PyPI 占位注册，攻击者只需在公网 PyPI 抢注同名包，即可劫持全球全部 Linux nightly 安装流量。
- **处置与长效教训**：PyTorch 迅速将依赖改名为 `pytorch-triton` 并在公网 PyPI 注册占位包，同步联合 PyPI 安全团队回收并删除恶意 `torchtriton` 发布包，指导受影响用户卸载并执行 `pip3 cache purge`[[27]](https://pytorch.org/blog/compromised-nightly-dependency/)。对企业工程体系而言，混用私有包与公网包时不可裸用 `--extra-index-url`：正确路线是由内部代理仓库统一聚合白名单并仅传单一 `--index-url`，或借助 `uv` 的包级显式索引绑定（`[[tool.uv.index]]` 设 `explicit = true`）把私有包名与私有源一对一锁死。

### 5.2 【公开事故】LiteLLM v1.82.8 恶意 `litellm_init.pth` 绕过源码防线直击启动期并催化 PEP 829（2026 年 3 月）

- **时间与组织**：2026 年 3 月 24 日，开源 LLM 网关项目 BerriAI/LiteLLM 在 GitHub Issue `#24512` 与官方追踪帖 `#24518` 披露 PyPI 投毒事件[[28]](https://github.com/BerriAI/litellm/issues/24512)[[29]](https://github.com/BerriAI/litellm/issues/24518)。
- **线上现象**：攻击者借助上游安全扫描工具 Trivy 的 CI/CD 供应链失陷，窃取了 LiteLLM 维护者的 PyPI 发布凭据，绕过官方 GitHub 发布流水线直接向 PyPI 推送了 `litellm==1.82.7`（在 `proxy_server.py` 植入木马）与 `litellm==1.82.8`。其中 `1.82.8` 的预编译 Wheel 直接夹带了一个 34,628 字节的 `litellm_init.pth` 文件，并规整地写进了该 Wheel 自身的 `.dist-info/RECORD` 哈希清单（`sha256=ceNa7wMJnNHy1kRnNCcwJaFjWX3pORLfMh7xGL8TUjg`）[[28]](https://github.com/BerriAI/litellm/issues/24512)。任何采用悬浮约束（如 `litellm>=1.80`）的构建机在恶意包被 PyPI 下架前的暴露窗口内拉入该版本后，哪怕代码从未执行 `import litellm`，只要环境中启动任意 Python 进程，就会触发两层 Base64 混淆负载，窃取环境变量、SSH 密钥、AWS/GCP 凭据与 Kubernetes 集群令牌并外传至攻击者域名[[28]](https://github.com/BerriAI/litellm/issues/24512)[[29]](https://github.com/BerriAI/litellm/issues/24518)。
- **根因机制**：此次攻击精准击穿了社区原本依赖的两条防线——因为恶意代码打包在标准 `.whl` 内，禁用 `setup.py`（`--only-binary :all:`）与校验 `RECORD` 均不会报警；而在解释器侧，`Lib/site.py` 在启动期无条件 `exec()` `.pth` 文件中 `import` 行的历史语义，让无导入触发的持久化后门成为可能。值得注意的是，官方通告明确指出，由于 Proxy Docker 镜像在 `requirements.txt` 中锁定了精确版本，镜像用户完全未受影响[[29]](https://github.com/BerriAI/litellm/issues/24518)。
- **处置与生态级演进**：PyPI 迅速下架并删除了 `1.82.7` 与 `1.82.8`，维护团队轮换了全部账号与凭据；更具深远意义的是，事件发生仅 7 天后（2026 年 3 月 31 日），Barry Warsaw 正式发起 PEP 829，并在不到一个月内获批合入 Python 3.15，借 `StartupState` 与声明式 `.start` 文件启动了对 `.pth` 隐式 `exec()` 的三年退场倒计时[[2]](https://github.com/python/cpython/blob/v3.15.3/Lib/site.py)[[17]](https://peps.python.org/pep-0829/)。同时，此次攻击也凸显了 PyPI Trusted Publishing（消除静态 API Token）+ 锁文件哈希 + 依赖冷却期三者叠加的必要性。

### 5.3 【公开事故】Apache Airflow CI 在 `pip 25.1` 下反复触发 `ResolutionTooDeep` 回溯风暴（2025 年 4–6 月）

- **时间与组织**：2025 年 4 月至 6 月，Apache Airflow PMC 主席 Jarek Potiuk（`@potiuk`）在 `pypa/pip#13281` 连续提交多起真实 CI 故障复现，与 `pip` 维护者 Damian Shaw（`@notatallshaw`）共同剖析根因[[30]](https://github.com/pypa/pip/issues/13281)。
- **线上现象**：Apache Airflow 主干仓库横跨 60 余份 `pyproject.toml`、总计 700 多个传递依赖。在 `python:3.12-slim-bookworm` 空白容器中运行 `pip 25.1` 安装本地构建的 Airflow 核心包与 Amazon/Celery/MySQL/Kubernetes 等 Provider Wheel 时，CI 作业在无缓存条件下反复刷屏拉取 `mysql-connector-python`（9.2.0、9.1.0、9.0.0 等）大量历史版本 `.metadata` 后，最终因耗尽回溯轮次上限抛出 `ResolutionTooDeep` 中断构建[[30]](https://github.com/pypa/pip/issues/13281)。
- **根因机制**：`pip` 维护者在 `#13281` 中坦诚指出，根因在于此前为了避免 `resolvelib` 的激进回跳启发式把本可解的图误判为无解（unsound），不得不人为收紧回跳深度；一旦遭遇由 `protobuf` 或 `cffi` 引发的跨层版本冲突，`resolvelib` 便陷入大规模重复试探并撞上限。维护者明确判断，彻底根治需待 `pip` 长期迁往类似 `uv` 与 Poetry 所用的 CDCL/PubGrub 求解算法[[30]](https://github.com/pypa/pip/issues/13281)。
- **处置与落地启示**：Airflow 团队短期靠收紧冲突包上下界约束与官方 `constraints` 文件绕过回溯爆炸，同时在定位 `protobuf` 冲突时直接使用 `uv sync` 加速迭代；`pip` 维护者亦直接建议受困于复杂依赖图的团队在过渡期采用 `uv pip` 或 `uv pip compile` 生成锁定约束后再交由 CI 消费[[30]](https://github.com/pypa/pip/issues/13281)。

### 5.4 【示意】80 依赖微服务 CI 流水线在三种打包底座下的耗时与镜像分化

以下为按机制构造的示意场景，数字为算例（全部由 `calc/21.py` 复算产出），不对应任何真实公司。

某业务团队维护一个含 80 个依赖（含 6 个 C/Rust 原生扩展）的 Python 3.15 微服务，每日触发 120 次 4 vCPU 容器镜像构建。对比三种工程底座的构建耗时、每日 Runner 算力消耗与成品镜像体量：

| 构建底座形态（`calc/21.py` 复算） | 单次构建耗时拆解 | 单次总耗时 | 相对形态 A 提速 | 每日 120 次 Runner 耗时 | 成品镜像体量 |
|---|---|---|---|---|---|
| 形态 A：Alpine `musl` + `pip` 无锁安装 | 源码编译 540 s + 回溯 45 s + 解压 18 s | 603.0 s（10.05 min） | 1.0× | 20.10 runner-h | 780 MiB |
| 形态 B：Debian `slim`（`manylinux`）+ `pip` 约束锁 + PEP 658 | 编译 0 s + 约束求解 3 s + 下载拷贝 29 s | 32.0 s | 18.8× | 1.07 runner-h | 310 MiB（省 60.3%） |
| 形态 C：Debian `slim` + `uv` 通用锁 + 同盘全局缓存 `clone`（reflink） | 编译 0 s + 锁校验 0.08 s + reflink 1.42 s | 1.50 s | 402.0×（较 B 快 21.3×） | 0.05 runner-h | 295 MiB（省 62.2%） |

数字背后的工程杠杆十分直观：形态 A 到形态 B 的 18.8× 提速与 60.3% 镜像瘦身，全来自换用 `glibc` 底座消灭 6 个原生扩展的源码编译并用约束文件止住回溯；形态 B 到形态 C 再提速 21.3×，则来自锁文件免求解、全局缓存零拷贝链接，以及运行态 `.venv` 无需留存 `pip` 副本（再省约 15 MiB）。

![镜像基座、索引隔离与依赖锁定的三步治理决策树](assets/21-packaging-wheel-venv-uv/fig-09.svg)

---

## 第 6 章 · Runbook：镜像底座、Wheel 校验、venv 隔离与供应链门禁

- [ ] **排查容器基础镜像 libc 类型与 Wheel 命中率**：在目标构建镜像内执行 `python3.15 -m pip debug --verbose | head -n 40` 或检查 `ldd --version`，确认含原生 C/Rust 扩展的服务命中 `manylinux_2_17` / `manylinux_2_28`（`glibc` Debian `slim`）；若发现回退至 `sdist` 编译导致单次构建超 60 秒或镜像多增超 150 MiB，立即迁离 Alpine `musl` 底座[[11]](https://peps.python.org/pep-0600/)[[26]](https://pythonspeed.com/articles/alpine-docker-python/)。
- [ ] **CI 构建强制关闭隐式源码编译回退**：在生产镜像安装步骤显式追加 `--only-binary :all:`（`pip`）或 `--no-build`（`uv`），禁止任意传递依赖静默退回 `.tar.gz` 执行构建后端代码；确需自编的内部 C/Rust 包先在独立受控流水线产出私有 Wheel 归档后再供业务镜像消费[[8]](https://peps.python.org/pep-0517/)。
- [ ] **彻底清扫 `--extra-index-url` 依赖混淆隐患**：在代码仓与 Dockerfile 全局检索 `grep -rn "extra-index-url\|PIP_EXTRA_INDEX_URL" .`，要求检出数为 0；私有源与公网包混用场景统一改经内部代理仓并只配置单一 `--index-url`，或在 `uv` 中以 `explicit = true` 将私有包名显式绑定到私有索引，同时对关键内部包名在公网 PyPI 做占位防护[[27]](https://pytorch.org/blog/compromised-nightly-dependency/)。
- [ ] **生产部署强制使用锁文件与哈希校验**：统一采用 PEP 751 `pylock.toml` / `uv.lock`（执行 `uv sync --locked --no-dev`）或带 SHA-256 摘要的 `pip install --require-hashes -r requirements.lock`；CI 门禁拦截裸 `>=` 悬浮约束直接上线，阻断暴露数小时即被拉入的投毒补丁版[[16]](https://peps.python.org/pep-0751/)[[29]](https://github.com/BerriAI/litellm/issues/24518)。
- [ ] **配置依赖升级冷却期与 PEP 740 数字证明核验**：在自动化依赖升级流水线（如 Renovate/Dependabot 与 `uv lock --exclude-newer`）设置至少 24–72 小时冷却窗口，并优先核验 PyPI PEP 740 Trusted Publishing 证明元数据；对绕过官方 CI 流水线手工上传的可疑新版本自动阻断合入[[15]](https://peps.python.org/pep-0740/)[[23]](https://docs.astral.sh/uv/concepts/resolution/)。
- [ ] **构建后扫描 `site-packages` 中的 `.pth` 与 `.start` 启动钩子**：在容器镜像验收阶段执行 `find $(python3.15 -c "import sysconfig; print(sysconfig.get_path('purelib'))") -maxdepth 1 \( -name '*.pth' -o -name '*.start' \)` 并检查是否存在白名单之外的 `.pth` 含 `import ` 行或未知 `.start` 文件；一旦检出非预期条目立即判红并阻断镜像推送[[2]](https://github.com/python/cpython/blob/v3.15.3/Lib/site.py)[[17]](https://peps.python.org/pep-0829/)[[28]](https://github.com/BerriAI/litellm/issues/24512)。
- [ ] **核验 `venv` 隔离状态与用户目录屏蔽**：在运行态容器执行 `python3.15 -c "import sys, site; assert sys.prefix != sys.base_prefix and not site.ENABLE_USER_SITE; print(sys.prefix)"` 与 `python3.15 -m site`，确认虚拟环境已隔离 `~/.local` 与系统目录，且 `pyvenv.cfg` 中 `include-system-site-packages = false`；运行环境同时检查未意外注入 `PYTHONHOME` 或 `PYTHONPATH`[[1]](https://github.com/python/cpython/blob/v3.15.3/Modules/getpath.py)[[2]](https://github.com/python/cpython/blob/v3.15.3/Lib/site.py)。
- [ ] **严守 PEP 668 系统 Python 边界与裸进程直启**：在容器 `ENTRYPOINT` 中直接指向绝对路径 `/app/.venv/bin/python`，不依赖 `source activate`；宿主机与基础镜像不使用 `--break-system-packages` 覆盖带 `EXTERNALLY-MANAGED` 标记的系统 Python，避免破坏发行版包管理器[[14]](https://peps.python.org/pep-0668/)。
- [ ] **核验无 GIL `3.15t` 路径隔离与 `abi3t` 标签**：部署 Python 3.15 Free-Threaded 构建时，确认虚拟环境 `site-packages` 位于 `lib/python3.15t/site-packages` 且 `platlib` 与 `purelib` 独立无软链冲突（gh-133951），并核查原生扩展命中 `cp315t` 或 PEP 803 `abi3t` 标签，防止混装标准构建 `.so` 触发崩溃或回退开锁[[3]](https://github.com/python/cpython/blob/v3.15.3/Lib/venv/__init__.py)[[5]](https://docs.python.org/3/whatsnew/3.15.html)。
- [ ] **对齐 `uv` 缓存挂载与目标 `.venv` 同文件系统**：在 CI Runner 与 Docker BuildKit 中核查 `UV_CACHE_DIR` 与项目 `.venv` 所在分区是否一致（`df -T "$UV_CACHE_DIR" .venv`），避免跨盘触发 `copy` 回退警告；容器镜像多层构建中用 `--mount=type=cache,target=/root/.cache/uv` 并显式声明 `UV_LINK_MODE=copy` 或在同层缓存内启用 `clone`（reflink），防止缓存文件被打入最终镜像层[[24]](https://docs.astral.sh/uv/concepts/cache/)。
- [ ] **治理 `pip` 依赖回溯超时与 `ResolutionTooDeep`**：若 `pip` 在 CI 求解耗时超过 30 秒或触发 `ResolutionTooDeep`（触顶 200,000 轮），立即开启 `PIP_RESOLVER_DEBUG=1` 定位循环回溯的包名并补充精确上下界约束，或改由 `uv lock` / `uv pip compile`（PubGrub）预生成跨平台锁文件后再交付安装[[20]](https://github.com/pypa/pip/blob/main/src/pip/_internal/resolution/resolvelib/resolver.py)[[30]](https://github.com/pypa/pip/issues/13281)。
- [ ] **定期清理离线缓存与核验私有索引 PEP 658 / Range 能力**：对企业内部私有 PyPI 代理执行 `curl -sI <wheel_url> | grep -i accept-ranges` 与检查 Simple API `data-core-metadata` 字段；若两者均缺失导致解析阶段整包拉取超百 MiB，推动私有仓升级支持 PEP 658 侧车或字节 Range，并在 CI 节点周期执行 `uv cache prune --ci` 回收过期产物释放磁盘空间[[13]](https://peps.python.org/pep-0658/)[[24]](https://docs.astral.sh/uv/concepts/cache/)[[25]](https://github.com/astral-sh/uv/blob/main/crates/uv-client/src/remote_metadata.rs)。

---

## 延伸阅读

- **本书相邻篇目**：
  - [PY-13｜并发与并行｜GIL 演化、PEP 703 Free-Threading 与子解释器](./13-gil-free-threading-subinterp.md) — `python3.15t` 32 B 对象头为何打破旧 `abi3` 并催生 PEP 803 `abi3t`。
  - [PY-19｜生态、扩展与诊断｜import 系统、模块锁死锁、冻结模块与 PEP 810 延迟导入](./19-import-system-lazy-imports.md) — `sys.path` 就绪后 `PathFinder`、冻结模块与 `lazy import` 如何接管模块加载。
  - [PY-20｜生态、扩展与诊断｜C API、Stable ABI（abi3 / abi3t）、Buffer 协议与 Rust/C++ 扩展](./20-c-api-abi3-pyo3-extensions.md) — `maturin`、`meson-python` 与 PyO3/Cython 编译出的原生 `.so` 扩展内部契约。
  - [PY-22｜生态、扩展与诊断｜PEP 669 零开销监控、Tachyon 采样剖析与进程外调试](./22-monitoring-tachyon-debugging.md) — 依赖装好上线后，如何用零侵入采样剖析与远程调试观测生产进程。
- **兄弟系列在线对照**：
  - [SRE-Security](https://zyaochen.github.io/sre-security/) — 制品签名、SBOM、OIDC 可信发布与软件供应链纵深防御体系。
  - [SRE-Runtime](https://zyaochen.github.io/sre-runtime/) — 多语言容器镜像体量、冷启动与运行态依赖治理对照。
  - [Rust 源码长卷](https://zyaochen.github.io/rust-source-scroll/) — 对照 Cargo 与 `Cargo.lock` 的声明式构建、工作空间与依赖锁定设计哲学。
  - [Go 源码长卷](https://zyaochen.github.io/go-source-scroll/) — 对照 Go Modules 最小版本选择（MVS）与 `go.sum` 校验模型，理解为何 MVS 避开了 NP-hard 求解。

## 参考文献

[1] CPython Core Developers. CPython 3.15.3 `Modules/getpath.py` (2026) [https://github.com/python/cpython/blob/v3.15.3/Modules/getpath.py](https://github.com/python/cpython/blob/v3.15.3/Modules/getpath.py)

[2] CPython Core Developers. CPython 3.15.3 `Lib/site.py` (2026) [https://github.com/python/cpython/blob/v3.15.3/Lib/site.py](https://github.com/python/cpython/blob/v3.15.3/Lib/site.py)

[3] CPython Core Developers. CPython 3.15.3 `Lib/venv/__init__.py` (2026) [https://github.com/python/cpython/blob/v3.15.3/Lib/venv/__init__.py](https://github.com/python/cpython/blob/v3.15.3/Lib/venv/__init__.py)

[4] CPython Core Developers. CPython 3.15.3 `Lib/sysconfig/__init__.py` (2026) [https://github.com/python/cpython/blob/v3.15.3/Lib/sysconfig/__init__.py](https://github.com/python/cpython/blob/v3.15.3/Lib/sysconfig/__init__.py)

[5] Python Documentation. What's New In Python 3.15: PEP 829, PEP 803 `abi3t` & `venv` (2026) [https://docs.python.org/3/whatsnew/3.15.html](https://docs.python.org/3/whatsnew/3.15.html)

[6] Carl Meyer. PEP 405 – Python Virtual Environments (2011) [https://peps.python.org/pep-0405/](https://peps.python.org/pep-0405/)

[7] Daniel Holth. PEP 427 – The Wheel Binary Package Format 1.0 (2012) [https://peps.python.org/pep-0427/](https://peps.python.org/pep-0427/)

[8] Nathaniel J. Smith, Thomas Kluyver. PEP 517 – A build-system independent format for source trees (2015) [https://peps.python.org/pep-0517/](https://peps.python.org/pep-0517/)

[9] Brett Cannon, Nathaniel J. Smith, Donald Stufft. PEP 518 – Specifying Minimum Build System Requirements for Python Projects (2016) [https://peps.python.org/pep-0518/](https://peps.python.org/pep-0518/)

[10] Brett Cannon, Dustin Ingram, Paul Ganssle, Pradyun Gedam, Sébastien Eustace, Thomas Kluyver, Tzu-ping Chung. PEP 621 – Storing project metadata in `pyproject.toml` (2020) [https://peps.python.org/pep-0621/](https://peps.python.org/pep-0621/)

[11] Nathaniel J. Smith, Thomas Kluyver. PEP 600 – Future 'manylinux' Platform Tags for Portable Linux Built Distributions (2019) [https://peps.python.org/pep-0600/](https://peps.python.org/pep-0600/)

[12] Tzu-ping Chung. PEP 656 – Platform Tag for Linux Distributions Using Musl (2021) [https://peps.python.org/pep-0656/](https://peps.python.org/pep-0656/)

[13] Tzu-ping Chung. PEP 658 – Serve Distribution Metadata in the Simple Repository API (2021) [https://peps.python.org/pep-0658/](https://peps.python.org/pep-0658/)

[14] Geoffrey Thomas, Matthias Klose, Filipe Laíns, Donald Stufft, Tzu-ping Chung, Stefano Rivera, Elana Hashman, Pradyun Gedam. PEP 668 – Marking Python base environments as "externally managed" (2021) [https://peps.python.org/pep-0668/](https://peps.python.org/pep-0668/)

[15] William Woodruff, Facundo Tuesca, Dustin Ingram. PEP 740 – Index support for digital attestations (2024) [https://peps.python.org/pep-0740/](https://peps.python.org/pep-0740/)

[16] Brett Cannon. PEP 751 – A file format to record Python dependencies for installation reproducibility (2025) [https://peps.python.org/pep-0751/](https://peps.python.org/pep-0751/)

[17] Barry Warsaw. PEP 829 – Package Startup Configuration Files (2026) [https://peps.python.org/pep-0829/](https://peps.python.org/pep-0829/)

[18] Python Packaging Authority (PyPA). Wheel distribution format specification (2026) [https://packaging.python.org/en/latest/specifications/binary-distribution-format/](https://packaging.python.org/en/latest/specifications/binary-distribution-format/)

[19] PyPA pip Documentation. More on Dependency Resolution (2026) [https://pip.pypa.io/en/stable/topics/more-dependency-resolution/](https://pip.pypa.io/en/stable/topics/more-dependency-resolution/)

[20] PyPA pip Contributors. `src/pip/_internal/resolution/resolvelib/resolver.py` (2026) [https://github.com/pypa/pip/blob/main/src/pip/_internal/resolution/resolvelib/resolver.py](https://github.com/pypa/pip/blob/main/src/pip/_internal/resolution/resolvelib/resolver.py)

[21] Natalie Weizenbaum (Dart Team). PubGrub: Next-Generation Version Solving (2018) [https://github.com/dart-lang/pub/blob/master/doc/solver.md](https://github.com/dart-lang/pub/blob/master/doc/solver.md)

[22] Charlie Marsh (Astral). uv: Python packaging in Rust (2024) [https://astral.sh/blog/uv](https://astral.sh/blog/uv)

[23] Astral Documentation. uv Concepts: Resolution (2026) [https://docs.astral.sh/uv/concepts/resolution/](https://docs.astral.sh/uv/concepts/resolution/)

[24] Astral Documentation. uv Concepts: Caching (2026) [https://docs.astral.sh/uv/concepts/cache/](https://docs.astral.sh/uv/concepts/cache/)

[25] Astral uv Contributors. `crates/uv-client/src/remote_metadata.rs` (2026) [https://github.com/astral-sh/uv/blob/main/crates/uv-client/src/remote_metadata.rs](https://github.com/astral-sh/uv/blob/main/crates/uv-client/src/remote_metadata.rs)

[26] Itamar Turner-Trauring. Using Alpine can make Python Docker builds 50× slower (2020–2026) [https://pythonspeed.com/articles/alpine-docker-python/](https://pythonspeed.com/articles/alpine-docker-python/)

[27] PyTorch Team. Compromised PyTorch-nightly dependency chain between December 25th and December 30th, 2022 (2022) [https://pytorch.org/blog/compromised-nightly-dependency/](https://pytorch.org/blog/compromised-nightly-dependency/)

[28] LiteLLM Community & Maintainers. Issue #24512: Malicious `litellm_init.pth` in `litellm 1.82.8` PyPI package (2026) [https://github.com/BerriAI/litellm/issues/24512](https://github.com/BerriAI/litellm/issues/24512)

[29] LiteLLM Maintainers. Issue #24518: `litellm` PyPI package (v1.82.7 + v1.82.8) compromised — full timeline and status (2026) [https://github.com/BerriAI/litellm/issues/24518](https://github.com/BerriAI/litellm/issues/24518)

[30] Damian Shaw, Jarek Potiuk (PyPA pip / Apache Airflow). Issue #13281: Examples of `ResolutionTooDeep` in Pip (2025) [https://github.com/pypa/pip/issues/13281](https://github.com/pypa/pip/issues/13281)

---

上一篇：[PY-20｜生态、扩展与诊断｜C API、Stable ABI（abi3 / abi3t）、Buffer 协议与 Rust/C++ 扩展](./20-c-api-abi3-pyo3-extensions.md) · [目录](./README.md) · 下一篇：[PY-22｜生态、扩展与诊断｜PEP 669 零开销监控、Tachyon 采样剖析与进程外调试](./22-monitoring-tachyon-debugging.md)
