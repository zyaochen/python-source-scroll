# PY-00｜索引｜Python 源码长卷：地图、篇目与阅读路径

> **一句话**：从 `.py` 源文件一路讲到 PEG 解析、字节码虚拟机、自适应特化与 JIT、asyncio 事件循环、GIL 与 PEP 703 Free-Threading、内存回收和 C 扩展 ABI，把 Python 的 22 个核心机制域对齐到 CPython 3.15.3 一手源码与真实公开事故。
>
> 🎯 **这本书解决什么问题**：写过半年以上 Python、踩过 `__slots__` / `dict` 膨胀 / 循环引用与 `fork` 写时复制 / `asyncio` 阻塞 / 多线程 `fork` 死锁 / GIL 争用 / Free-Threading 扩展回退 / `pymalloc` RSS 留存坑的工程师；想知道一行语法背后在 `Objects/` 与 `Python/` 里对应哪段 C 代码、是哪个 PEP 改的、为什么改。
>
> 使用方式：先看本篇主旨与三种阅读路线，按需直达 6 大阶段 22 篇目，或从文末「按具体问题速查表」定位正在排查的线上问题。文中公开资料核对于 2026 年 12 月。

## 主旨与边界

Python 走过三十多年，真正支撑其从脚本语言变成 AI 与后端基础设施粘合剂的，是 CPython 如何在保持庞大 C 扩展生态兼容的前提下，把对象布局、紧凑字典、PEG 解析器、零开销栈帧、PEP 659 特化器、PEP 703 无 GIL、mimalloc 与 Tachyon 采样剖析一层层落地到 C 代码里。全书按「机制 → 源码 → 演进」三步串起一条完整源码长卷：

- **机制**：每个抽象在语言与运行时的精确语义、不变量和常见陷阱，配最小反例与可复算的字节/时间算例。
- **源码**：直接锚定 CPython 3.15.3 一手源码（tag `v3.15.3`，commit `3c3c05ec04`，2026-12-08 发布）的 `Objects/`、`Python/`、`Include/internal/`、`Modules/` 与 `InternalDocs/` 真实文件路径、结构体字段和常量。
- **演进**：从 Python 2.5 / 3.6 到 3.11 / 3.13 / 3.14 / 3.15 的 PEP 替换史，结合 66 起公开工程事故与 CVE/Issue 复盘标出真实边界。

全书建立在三份公开源码导读的主线之上，重写并补齐 Python 3.11–3.15.3 的一手演进：

- 陈儒《Python 源码剖析》（经典对象模型、虚拟机与垃圾回收教学脉络）
- Anthony Shaw《CPython Internals》（Python 3.9–3.10 现代源码导读）
- CPython Developer's Guide 与 `InternalDocs/`（<https://devguide.python.org/>）

全书规模：22 篇正文 + 1 篇总览索引、199 张手绘 SVG（每篇 9 张 + 本篇总览 1 张）、66 起公开事故、22 份可复算 Python 算例脚本、658 条一手引用。全书已按篇完成独立事实核查与源码回填。

与兄弟书的分工（按需跳转，不重复展开）：

- [Go 源码长卷](https://zyaochen.github.io/go-source-scroll/)：Go 1.26.1 运行时、GMP 调度器、Green Tea GC 与工具链源码长卷。
- [Rust 源码长卷](https://zyaochen.github.io/rust-source-scroll/)：Rust 1.91.1 所有权、借用检查、async/Pin、并发内存序与过程宏源码长卷。
- [SRE-Runtime](https://zyaochen.github.io/sre-runtime/)：多语言线上服务运行时治理（含 [03 Python/Node 内存与 GC](https://zyaochen.github.io/sre-runtime/03-python-node-memory-gc/)、[06 事件循环与 GIL](https://zyaochen.github.io/sre-runtime/06-event-loop-async-gil/)）。
- [SRE-System](https://zyaochen.github.io/sre-system/)：OS 内核、CPU 缓存、虚拟内存与网络层性能排障。

## 阅读路线（三种入口）

1. **想搞清 Python 为什么慢、哪里耗内存，如何写高性能代码**：按顺序读 [PY-01](./01-pyobject-type-descriptor.md) → [PY-02](./02-int-float-str-bytes.md) → [PY-03](./03-list-tuple-deque.md) → [PY-04](./04-dict-set-frozendict.md) → [PY-06](./06-ceval-frames-bytecode.md) → [PY-07](./07-adaptive-specializer-jit.md) → [PY-08](./08-functions-closures-vectorcall.md)。
2. **写后端/AI 服务，被 asyncio 阻塞、GIL、Free-Threading 或多进程 `fork` 死锁卡住**：读 [PY-10](./10-coroutines-asyncio-loop.md) → [PY-11](./11-contextvars-hamt-exceptions.md) → [PY-13](./13-gil-free-threading-subinterp.md) → [PY-14](./14-brc-qsbr-critical-sections.md) → [PY-15](./15-threading-multiprocessing-fork.md)。
3. **排查线上 RSS 暴涨、冷启动慢、C/Rust 扩展与打包诊断**：读 [PY-16](./16-refcount-immortal-weakref.md) → [PY-17](./17-cyclic-gc-incremental.md) → [PY-18](./18-pymalloc-mimalloc-arenas.md) → [PY-19](./19-import-system-lazy-imports.md) → [PY-20](./20-c-api-abi3-pyo3-extensions.md) → [PY-21](./21-packaging-wheel-venv-uv.md) → [PY-22](./22-monitoring-tachyon-debugging.md)。

## 6 大阶段 22 篇目

| 阶段 | 篇目 |
|---|---|
| 对象与容器 | [PY-01 PyObject、PyTypeObject、属性查找与描述符协议](./01-pyobject-type-descriptor.md)；[PY-02 int、float、str 与 bytes 的内存布局与驻留](./02-int-float-str-bytes.md)；[PY-03 list、tuple、deque 的扩容、Timsort 与对象数组代价](./03-list-tuple-deque.md)；[PY-04 dict、set 与 frozendict：紧凑哈希、键共享与插入保序](./04-dict-set-frozendict.md) |
| 编译与虚拟机 | [PY-05 PEG 解析器、AST、符号表与字节码编译管线](./05-peg-parser-ast-compiler.md)；[PY-06 字节码虚拟机、零开销栈帧与异常表](./06-ceval-frames-bytecode.md)；[PY-07 PEP 659 自适应特化、Tier 2 微操作与 Copy-and-Patch JIT](./07-adaptive-specializer-jit.md)；[PY-08 函数对象、闭包 Cell、绑定方法与 Vectorcall 协议](./08-functions-closures-vectorcall.md) |
| 语言机制与异步 | [PY-09 迭代器协议、生成器状态机与 yield from 委派](./09-iterators-generators-yield.md)；[PY-10 async/await、asyncio 事件循环与 Task/Future 调度](./10-coroutines-asyncio-loop.md)；[PY-11 ContextVar、HAMT 持久化字典与异常组传播](./11-contextvars-hamt-exceptions.md)；[PY-12 元类构造协议、ABC 虚拟子类与 PEP 649 延迟注解](./12-metaclasses-abc-annotations.md) |
| 并发与并行 | [PY-13 GIL 演化、PEP 703 Free-Threading 与子解释器](./13-gil-free-threading-subinterp.md)；[PY-14 无 GIL 内部基石：偏向引用计数、QSBR 与细粒度临界区](./14-brc-qsbr-critical-sections.md)；[PY-15 threading、multiprocessing、fork 死锁与共享内存 IPC](./15-threading-multiprocessing-fork.md) |
| 内存与回收 | [PY-16 引用计数、永生对象、弱引用与析构陷阱](./16-refcount-immortal-weakref.md)；[PY-17 循环垃圾回收：从三代分代到增量 GC 与无 GIL 停顿](./17-cyclic-gc-incremental.md)；[PY-18 内存分配器：pymalloc 三层池、mimalloc 切换与 RSS 留存](./18-pymalloc-mimalloc-arenas.md) |
| 生态、扩展与诊断 | [PY-19 import 系统、模块锁死锁、冻结模块与 PEP 810 延迟导入](./19-import-system-lazy-imports.md)；[PY-20 C API、Stable ABI（abi3 / abi3t）、Buffer 协议与 Rust/C++ 扩展](./20-c-api-abi3-pyo3-extensions.md)；[PY-21 打包、Wheel 二进制生态、venv 与现代解析器（pip / uv）](./21-packaging-wheel-venv-uv.md)；[PY-22 PEP 669 零开销监控、Tachyon 采样剖析与进程外调试](./22-monitoring-tachyon-debugging.md) |

## 4 个核心维度（全书统一用词）

- **结构**：对象与运行时在 C 层怎么排布——`PyObject` 头、位域、分体哈希表、连续栈帧与 Arena/Pool 几何。
- **时序**：一次调用、一次 `await`、一次 GIL 抢占、一次 QSBR 宽限期或一次 GC 暂停的状态迁移。
- **成本**：开销从哪儿来——每对象字节数、引用计数缓存行争用、特化退化、写时复制与跨 FFI 损耗，配可复算算例。
- **演进**：哪个版本与 PEP 改的、为什么改、新方案引入了什么新代价，配演进图与公开事故复盘。

![CPython 六代跃迁：从单核字节码走到无 GIL 与自省运行时](assets/00-index/fig-01.svg)

## 按具体问题速查（线上踩坑时该翻哪一篇）

| 你遇到的问题 | 直达篇目 |
|---|---|
| 实例内存占满，`__slots__` 和 3.11+ 内联值到底省多少？`dict`、`str`、`int` 隐藏开销在哪？ | [PY-01](./01-pyobject-type-descriptor.md)、[PY-02](./02-int-float-str-bytes.md)、[PY-04](./04-dict-set-frozendict.md) |
| 排序/切片慢、`list.pop(0)` 打满 CPU、`def` 默认参数与闭包延迟绑定怎么踩坑？ | [PY-03](./03-list-tuple-deque.md)、[PY-08](./08-functions-closures-vectorcall.md) |
| PEG 解析 OOM、`.pyc` 陈旧、Tail-Call 解释器与 PEP 659 特化/JIT 为什么有时反而退化？ | [PY-05](./05-peg-parser-ast-compiler.md)、[PY-06](./06-ceval-frames-bytecode.md)、[PY-07](./07-adaptive-specializer-jit.md) |
| `asyncio.create_task()` 静默丢失、同步调用饿死事件循环、ContextVar 与异常 traceback 泄漏？ | [PY-09](./09-iterators-generators-yield.md)、[PY-10](./10-coroutines-asyncio-loop.md)、[PY-11](./11-contextvars-hamt-exceptions.md) |
| ABC `isinstance` 变慢、PEP 649 延迟注解与元类冲突怎么迁移？ | [PY-12](./12-metaclasses-abc-annotations.md) |
| GIL 护航尾延迟、无 GIL Free-Threading（PEP 703）单线程代价与回退陷阱、`fork` 死锁？ | [PY-13](./13-gil-free-threading-subinterp.md)、[PY-14](./14-brc-qsbr-critical-sections.md)、[PY-15](./15-threading-multiprocessing-fork.md) |
| Pre-fork CoW 内存暴涨、Gen2 GC 停顿、`pymalloc` Arena 钉死 RSS 与 `mimalloc` / `jemalloc` 选型？ | [PY-16](./16-refcount-immortal-weakref.md)、[PY-17](./17-cyclic-gc-incremental.md)、[PY-18](./18-pymalloc-mimalloc-arenas.md) |
| 冷启动慢（PEP 810 `lazy import`）、多线程 import 死锁、PyO3/`abi3t` 扩展、Wheel/uv 解析与 Tachyon 线上剖析？ | [PY-19](./19-import-system-lazy-imports.md)、[PY-20](./20-c-api-abi3-pyo3-extensions.md)、[PY-21](./21-packaging-wheel-venv-uv.md)、[PY-22](./22-monitoring-tachyon-debugging.md) |

## 单位与口径

- 时间：`ns` / `µs` / `ms` / `s`，单表与算例口径统一。
- 容量：`B` / `KiB` / `MiB` / `GiB`，二进制单位用大写 `i`（默认 64 位 LP64 口径；涉及 `Py_GIL_DISABLED` 无 GIL 构建时显式标注）。
- 默认源码基线为 CPython 3.15.3（2026-12-08 发布，commit `3c3c05ec04`）；讨论历史版本（如 3.14.0–3.14.4 增量 GC 后在 3.14.5/3.15 回退、3.13 实验无 GIL）时均标注精确版本号与 PEP / Issue。

## 致谢与延伸阅读

- 陈儒《Python 源码剖析》、Anthony Shaw《CPython Internals》以及 CPython Developer's Guide / `InternalDocs/` 构成了本书的架构地图；
- Faster CPython、PEP 703 Free-Threading、Meta/Instagram、Cloudflare、Rippling、Zapier、BetterUp、Astral、Pydantic 与 PyO3 等团队的公开源码、PEP 与事故复盘提供了大量一手工程证据。

相关兄弟书：

- [Go 源码长卷](https://zyaochen.github.io/go-source-scroll/)：Go 1.26.1 运行时、调度器、GC 与工具链源码长卷。
- [Rust 源码长卷](https://zyaochen.github.io/rust-source-scroll/)：Rust 1.91.1 所有权、借用检查、异步与编译器源码长卷。
- [SRE-Runtime](https://zyaochen.github.io/sre-runtime/)：多语言线上运行时治理与排障清单。
- [SRE-System](https://zyaochen.github.io/sre-system/)：操作系统、CPU 缓存、虚拟内存与网络层性能排障。

---

上一篇：无（本篇为总览） · [目录](./README.md) · 下一篇：[PY-01｜对象与容器｜PyObject、PyTypeObject、属性查找与描述符协议](./01-pyobject-type-descriptor.md)
