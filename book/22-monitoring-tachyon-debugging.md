# PY-22｜生态、扩展与诊断｜PEP 669 零开销监控、Tachyon 采样剖析与进程外调试

> **一句话**：CPython 3.12 至 3.15 用两套正交基础设施重写了运行期可观测性——进程内以 PEP 669 `sys.monitoring` 就地替换字节码并借 `DISABLE` 收敛至零开销，进程外以 `_Py_DebugOffsets` 偏移表支撑 PEP 768 安全点调试与 Python 3.15 Tachyon（PEP 799）百万赫兹无锁采样，再由 PEP 831 默认帧指针打通内核原生火焰图。
>
> 🎯 **这篇文档解决什么问题**：讲清 `sys.settrace` 经 `Python/legacy_tracing.c` 桥接时为何仍触发帧物化与多倍减速，讲清 `Python/instrumentation.c` 如何以 8 路工具位图与 `INSTRUMENTED_*` 指令实现局部插桩及 Python 3.15 异常事件按代码对象禁用，讲清 Tachyon 如何在 `Modules/_remote_debugging/` 中借 `last_profiled_frame` 增量缓存与 `.tach` 二进制格式做到零停顿高采样率，讲清 `Python/remote_debugging.c` 的安全点注入与防 ROP 硬化，并串联 `perf` 跳板、`faulthandler` 与 `tracemalloc`/Memray 边界，配三起公开事故复盘、可复算算例与 12 条生产 Runbook。
>
> 使用方式：适合在生产环境排查 Python CPU 瓶颈、GIL 争用、线程或协程挂死、原生 C 扩展崩溃与内存泄漏，以及评估升级覆盖率与远程调试工具链的工程师。文中源码锚定 CPython 3.15.3，公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

- **结论 1（进程内监控的核心是可撤回的局部改写）**：`Python/instrumentation.c` 通过 `INSTRUMENTED_OPCODES[256]` 仅改写受订阅字节码偏移，最多支持 `PY_MONITORING_TOOL_IDS = 8` 路探针共存（0–5 开放给调试器、覆盖率、剖析器与优化器，6 与 7 承接旧版 `sys.setprofile` / `sys.settrace`）[[1]](https://peps.python.org/pep-0669/)[[2]](https://github.com/python/cpython/blob/v3.15.3/Python/instrumentation.c)[[3]](https://github.com/python/cpython/blob/v3.15.3/Python/legacy_tracing.c)。回调返回 `sys.monitoring.DISABLE` 后，解释器将指令还原为 `DE_INSTRUMENT[opcode]` 并恢复 PEP 659 特化；但若无法触发 `DISABLE`（如分支覆盖未闭合弧），Python 回调开销仍可能超过 C 追踪器[[28]](https://blog.trailofbits.com/2025/05/01/making-pypis-test-suite-81-faster/)[[29]](https://github.com/coveragepy/coveragepy/issues/2172)。
- **结论 2（Tachyon 将官方生产剖析推入进程外无锁时代）**：Python 3.15 通过 PEP 799 将标准库拆为 `profiling.tracing`（承接 `cProfile`）与 `profiling.sampling`（Tachyon），并弃用 `profile`（计划 3.17 移除）[[7]](https://docs.python.org/3/whatsnew/3.15.html)[[9]](https://peps.python.org/pep-0799/)。Tachyon 读取 ELF `.PyRuntime` / Mach-O `__DATA,__PyRuntime` 中的 `_Py_DebugOffsets`（魔数 `"xdebugpy"`），无锁拷贝 `_PyStackChunk` 并结合 `last_profiled_frame` 增量缓存，实现最高 1,000,000 Hz 的极低税采样[[12]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_debug_offsets.h)[[13]](https://github.com/python/cpython/blob/v3.15.3/Modules/_remote_debugging/frame_cache.c)。
- **结论 3（`.tach` 二进制格式把高频时间线压缩一个数量级）**：按 `InternalDocs/profiling_binary_format.md` 规范，60 秒 1 kHz（60,000 样本、平均 30 帧深）保留每样本时间戳与 6 位状态时，`.tach` 未压缩仅占 0.98 MiB（zstd 后 0.28 MiB），较丢失时间线的聚合折叠文本（12.20 MiB）压缩 12.5 倍至 43.6 倍，较逐样本原始文本流（146.37 MiB）压缩 149.5 倍[[14]](https://github.com/python/cpython/blob/v3.15.3/InternalDocs/profiling_binary_format.md)。
- **结论 4（PEP 768 用协作安全点取代高风险的任意点注入）**：Python 3.14 的 `sys.remote_exec` 摒弃 GDB / `pyrasite` 在任意指令强调 `PyGILState_Ensure()` 的做法，改为写入最长 512 B 脚本路径、置 `debugger_pending_call = 1` 并拉起 `eval_breaker` 的 `_PY_EVAL_PLEASE_STOP_BIT`（`1U << 5`）[[16]](https://peps.python.org/pep-0768/)[[17]](https://github.com/python/cpython/blob/v3.15.3/Python/remote_debugging.c)。目标抵达 `_CHECK_PERIODIC` 后经 `PySys_Audit` 审计再执行，并配编译期、`-X` 与环境变量三级关闭开关[[18]](https://docs.python.org/3/howto/remote_debugging.html)。
- **结论 5（跨语言原生诊断需 `perf` 跳板、PEP 831 帧指针与 Memray 补盲）**：Python 3.15 借 PEP 831 默认开启 `-fno-omit-frame-pointer` 与 `-mno-omit-leaf-frame-pointer` 并经 `sysconfig` 传播（几何均值开销低于 2%），配合 64 KiB `perf` 跳板打通混合火焰图[[20]](https://peps.python.org/pep-0831/)[[21]](https://github.com/python/cpython/blob/v3.15.3/Python/perf_trampoline.c)。内存侧 `tracemalloc` 仅拦截 `PyMem_*` 且受全局 `tables_lock` 制约，排查 C 扩展 `malloc`/`mmap` 泄漏需切换 Memray[[25]](https://github.com/python/cpython/blob/v3.15.3/Python/tracemalloc.c)[[26]](https://github.com/bloomberg/memray)。

本篇沿全书四维展开：结构维度拆解 `_PyCoMonitoringData`、`_Py_DebugOffsets`、`.tach` 六段布局与 64 KiB `perf` 跳板 arena；时序维度追踪 `DISABLE` 回滚、Tachyon 锚点缓存命中与 `sys.remote_exec` 安全点握手；成本维度用 `calc/22.py` 量化插桩税、抽样置信区间、`.tach` 压缩比与 `tracemalloc` 元数据开销；演进维度串联 `sys.settrace` → PEP 669 → PEP 768 → PEP 799 / 831 的替换链，并以三起公开事故与 16 核 API 算例收口到 12 条 Runbook。

![CPython 诊断向局部插桩与进程外采样四代演进](assets/22-monitoring-tachyon-debugging/fig-01.svg)

| 章节 | 回答的线上问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | 为何 `sys.settrace` 会拖垮服务，PEP 669 怎样把开销压回近零 | `INSTRUMENTED_*` 就地替换、8 路位图、`DISABLE` 与 `co_tlbc` | `sys.monitoring`、`COVERAGE_CORE=sysmon` |
| 第 2 章 | 如何在零重启零停顿下高频剖析生产 CPU、GIL 与协程 | `.PyRuntime` 偏移表、`copy_stack_chunks`、`last_profiled_frame` 与 `.tach` | `python3.15 -m profiling.sampling` |
| 第 3 章 | 怎样安全连上活进程查状态，又不在高敏环境留注入后门 | `_PyRemoteDebuggerSupport`、`_PY_EVAL_PLEASE_STOP_BIT`、`PySys_Audit` 与三级关闭 | `sys.remote_exec`、`pdb -p`、`PYTHON_DISABLE_REMOTE_DEBUG` |
| 第 4 章 | 热点沉进 C 扩展、进程段错误或 RSS 持续上涨怎么取证 | `perf` 跳板与 `jitdump`、PEP 831 帧指针、`faulthandler` 与 Memray | `perf record -g`、`faulthandler`、`memray attach` |
| 第 5 章 | 真实团队在覆盖率、采样与远程附加中踩过哪些反直觉坑 | `cpython#107674` 桥接退化、`coveragepy#2172` 分支失配、`py-spy#390` `Tsl` 遗留 | `calc/22.py`、`ps`/`kill -CONT`、`--nonblocking` |
| 第 6 章 | 线上可观测、权限硬化与故障应急该如何设量化红线 | 12 条覆盖采样率、模式选择、安全关闭、帧指针与崩溃转储的检查项 | `profiling.sampling dump`、`setpriv`、CI 门禁 |

---

## 第 1 章 · PEP 669 `sys.monitoring`：从 `sys.settrace` 全局劫持到字节码局部插桩

### 1.1 `sys.settrace` 的历史负担与 `legacy_tracing.c` 桥接内幕

Python 3.12 之前，调试器（`pdb`、`debugpy`）、覆盖率工具（`coverage.py`）和确定性剖析器（`cProfile`）均建立在 `sys.settrace()` 与 `sys.setprofile()` 线程级全局钩子之上，拦截 `call`、`line`、`return`、`exception` 与 C 函数边界事件，其高额开销来自三重叠加机制：

1. **特化失效**：开启行级追踪后，解释器无法走 PEP 659 自适应特化快路径，每条源码行边界均需切入钩子派发。
2. **强制物化 `PyFrameObject`**：Python 3.11+ 正常执行仅在连续数据栈（`_PyStackChunk`）分配轻量 `_PyInterpreterFrame`，按需才物化堆上 `PyFrameObject`（详见 [PY-06](./06-ceval-frames-bytecode.md)）。旧式 `Py_tracefunc` 签名要求把 `PyFrameObject *` 作为第二参数传入，迫使每一帧触发追踪时提前堆分配。
3. **无法按偏移关闭**：覆盖率工具对百万次循环体只需记录「执行过一次」，而 `sys.settrace` 语义下后续 999,999 次迭代仍重复回调，且每线程仅容单一全局钩子，多工具无法原生共存。

Python 3.12 落地 PEP 669 后[[1]](https://peps.python.org/pep-0669/)[[5]](https://docs.python.org/3/whatsnew/3.12.html)，CPython 在 `Python/legacy_tracing.c` 中把旧版 `sys.setprofile()` 与 `sys.settrace()` 全部桥接在 PEP 669 之上，固定占用内部工具槽 `PY_MONITORING_SYS_PROFILE_ID = 6` 与 `PY_MONITORING_SYS_TRACE_ID = 7`[[3]](https://github.com/python/cpython/blob/v3.15.3/Python/legacy_tracing.c)：

```c
// Python/legacy_tracing.c (CPython 3.15.3)
static PyObject *
call_profile_func(_PyLegacyEventHandler *self, PyObject *arg)
{
    PyThreadState *tstate = _PyThreadState_GET();
    if (tstate->c_profilefunc == NULL) Py_RETURN_NONE;
    PyFrameObject *frame = PyEval_GetFrame();   // 迫使当前 _PyInterpreterFrame 物化为 PyFrameObject
    if (frame == NULL) return NULL;
    Py_INCREF(frame);
    int err = tstate->c_profilefunc(tstate->c_profileobj, frame, self->event, arg);
    Py_DECREF(frame);
    return err ? NULL : Py_NewRef(Py_None);
}
```

桥接层每次派发都要穿透 `_PyLegacyEventHandler` 的 `vectorcall` 封装、调用 `PyEval_GetFrame()` 触发帧物化，并对 `PyMethodDescr_Type` 临时构造绑定方法对象兼容旧协议；若开启 `frame.f_trace_opcodes = True`，`_PyEval_SetOpcodeTrace()` 还需 `_PyEval_StopTheWorld(interp)` 暂停全部线程再修改 `PY_MONITORING_EVENT_INSTRUCTION` 位图[[3]](https://github.com/python/cpython/blob/v3.15.3/Python/legacy_tracing.c)。这正是空 `sys.settrace` 回调在热循环中依然引发 3 倍至 10 倍减速的底层根因（见 5.1 节 `cpython#107674`）[[27]](https://github.com/python/cpython/issues/107674)。

### 1.2 八路工具位图、十九类事件与 C 级扩展监控协议

PEP 669 将「谁在监听」与「监听何事件」拆为紧凑位图，定义在 `Include/internal/pycore_instruments.h` 与 `Include/cpython/monitoring.h`[[4]](https://docs.python.org/3/library/sys.monitoring.html)：

- **8 路独立工具槽位（`PY_MONITORING_TOOL_IDS = 8`）**：每工具占 1 bit（`uint8_t` 掩码），支持多路探针共存。预定义槽位为 `PY_MONITORING_DEBUGGER_ID = 0`、`PY_MONITORING_COVERAGE_ID = 1`、`PY_MONITORING_PROFILER_ID = 2`、`PY_MONITORING_OPTIMIZER_ID = 5`（3、4 通用），6 与 7 留给 `legacy_tracing.c`。通过 `use_tool_id()` 申领，退出调用 `free_tool_id()`（Python 3.14 起自动先执行 `clear_tool_id()`）[[6]](https://docs.python.org/3/whatsnew/3.14.html)。
- **19 类分层事件（`_PY_MONITORING_EVENTS = 19`，非分组事件 `_PY_MONITORING_UNGROUPED_EVENTS = 16`）**：

| 事件分组 | 编号 | 事件清单（`Include/cpython/monitoring.h`） | 字节码改写与 `DISABLE` 能力（CPython 3.15.3） |
|---|---|---|---|
| 本地插桩事件 | 0–10 | `PY_START`、`PY_RESUME`、`PY_RETURN`、`PY_YIELD`、`CALL`、`LINE`、`INSTRUCTION`、`JUMP`、`BRANCH_LEFT`、`BRANCH_RIGHT`、`STOP_ITERATION` | 精确到字节码偏移就地替换；返回 `DISABLE` 即撤回该偏移插桩并恢复特化 |
| 异常与其他事件 | 11–15 | `RAISE`、`EXCEPTION_HANDLED`、`PY_UNWIND`、`PY_THROW`、`RERAISE` | Python 3.15 新增（`gh-146182`）：支持按 `PyCodeObject` 粒度开关；返回 `DISABLE` 禁用整个代码对象，不再抛 `ValueError`[[7]](https://docs.python.org/3/whatsnew/3.15.html)[[8]](https://github.com/python/cpython/issues/146182) |
| 辅助派生事件 | 16–18 | `C_RETURN`、`C_RAISE`、`BRANCH`（3.14 软弃用） | 挂靠于 `CALL` 或双分支事件之上，降低重复插桩点 |

该体系在 3.12 至 3.15 间完成了三项补强：(1) Python 3.14 引入 `NOT_TAKEN` 伪指令并将 `BRANCH` 拆为 `BRANCH_LEFT` / `BRANCH_RIGHT`，解决 3.12 禁用单边分支导致另一边漏报的缺陷，同期 `bdb`/`pdb` 默认切至 `sys.monitoring` 后端[[6]](https://docs.python.org/3/whatsnew/3.14.html)；(2) Python 3.15 借 `gh-146182` 让 5 类异常事件纳入 `local_monitors` 管理，回调返回 `DISABLE` 时经 `remove_local_tool()` 在当前代码对象关闭通知[[8]](https://github.com/python/cpython/issues/146182)；(3) `Include/cpython/monitoring.h` 公开 `PyMonitoringState` 与 18 个内联 `PyMonitoring_Fire*Event` C API，未激活时仅做单字节 `if ((STATE)->active)` 判断，便于 Cython 等扩展低成本接入。

### 1.3 字节码就地替换、`_PyCoMonitoringData` 与无 GIL 同步机制

未启用监控时，`PyCodeObject._co_monitoring` 恒为 `NULL`，虚拟机零开销运行 PEP 659 特化指令。调用 `set_events()` 或 `set_local_events()` 后，CPython 按需分配 `_PyCoMonitoringData`（`Include/internal/pycore_instruments.h`）：

```c
// Include/internal/pycore_instruments.h (CPython 3.15.3)
typedef struct _PyCoMonitoringData {
    _Py_LocalMonitors local_monitors;         // 本 code 对象单独订阅的 16 类事件位图
    _Py_LocalMonitors active_monitors;        // global_monitors | local_monitors 并集
    uint8_t *tools;                           // 每字节码偏移活跃工具掩码 (1 B/codeunit)
    uintptr_t tool_versions[PY_MONITORING_TOOL_IDS];
    _PyCoLineInstrumentationData *lines;      // 行号映射与被覆盖原字节码备份表
    uint8_t *line_tools;
    uint8_t *per_instruction_opcodes;
    uint8_t *per_instruction_tools;
} _PyCoMonitoringData;
```

![字节码就地替换与工具位图支撑 8 路探针零冲突共存](assets/22-monitoring-tachyon-debugging/fig-03.svg)

`Python/instrumentation.c` 通过三张 256 项静态查找表驱动改写与撤回[[2]](https://github.com/python/cpython/blob/v3.15.3/Python/instrumentation.c)：

- **`INSTRUMENTED_OPCODES[256]`**：将受订阅偏移就地写为 `INSTRUMENTED_CALL`、`INSTRUMENTED_RETURN_VALUE`、`INSTRUMENTED_POP_JUMP_IF_FALSE`、`INSTRUMENTED_FOR_ITER`、`INSTRUMENTED_NOT_TAKEN` 等；若开启 `LINE` 事件，则写为 `INSTRUMENTED_LINE` 并把原操作码存入 `_PyCoLineInstrumentationData`。
- **`EVENT_FOR_OPCODE[256]`**：将指令映射回归属事件（如 `POP_JUMP_IF_*` 与 `POP_ITER` 映至 `BRANCH_RIGHT`，`FOR_ITER` 与 `NOT_TAKEN` 映至 `BRANCH_LEFT`）。
- **`DE_INSTRUMENT[256]`**：`call_instrumentation_vector()` 派发回调时只传 `(code, byte_offset)` 避免物化帧；一旦回调返回 `&_PyInstrumentation_DISABLE`，便在 `_PyEval_StopTheWorld(interp)` 护栏下调用 `remove_tools()`（本地插桩事件）或 `remove_local_tool()`（异常事件）清零对应工具位。当某偏移剩余掩码归零，即按 `DE_INSTRUMENT[opcode]` 还原基础指令并重置 `_PyOpcode_Caches` 特化计数器，令后续执行重新享受 PEP 659 特化与 Tier 2 优化（详见 [PY-07](./07-adaptive-specializer-jit.md)）[[2]](https://github.com/python/cpython/blob/v3.15.3/Python/instrumentation.c)。

![PEP 669 借 DISABLE 撤销插桩并恢复特化](assets/22-monitoring-tachyon-debugging/fig-02.svg)

在无 GIL 构建（`Py_GIL_DISABLED`）下，`MODIFY_BYTECODE` 宏在临界区或 STW 保护下遍历 `code->co_tlbc->entries[]` 同步改写全部线程本地字节码副本[[2]](https://github.com/python/cpython/blob/v3.15.3/Python/instrumentation.c)。因此多线程进程应尽早一次性禁用冷偏移，避免反复调用 `restart_events()` 触发高频 STW。

### 1.4 摊薄成本模型与工程边界

通过 `calc/22.py` 对单条循环体做定量建模：设基线特化迭代 80 ns；`sys.settrace` 涨至 640 ns（8.0 倍）；`sys.monitoring` 首击加 `DISABLE` 去插桩耗时 1,200 ns，之后回到 80 ns；无法返回 `DISABLE` 的热回调每次耗时 320 ns（4.0 倍）。

| 循环执行次数 $`N`$（`calc/22.py`） | `sys.settrace` 耗时倍数 | `sys.monitoring`（首击 `DISABLE`）净增税 | `sys.monitoring`（无法 `DISABLE`）耗时倍数 |
|---|---|---|---|
| 10 | 8.00x | +140.00% | 4.00x |
| 100 | 8.00x | +14.00% | 4.00x |
| 1,000 | 8.00x | +1.40% | 4.00x |
| 10,000 | 8.00x | +0.14% | 4.00x |
| 1,000,000 | 8.00x | +0.0014% | 4.00x |

算例界定了清晰边界：热路径执行千次以上且首击即 `DISABLE` 时，额外税迅速收敛至 1.4% 乃至 0.0014%——Trail of Bits 在 PyPI Warehouse（约 4,734 个测试）启用 `COVERAGE_CORE=sysmon` 单独砍掉 53% 相对耗时（叠加 `pytest-xdist` 总时长由 163 秒降至 30 秒）[[28]](https://blog.trailofbits.com/2025/05/01/making-pypis-test-suite-81-faster/)。反之，若高频事件无法 `DISABLE`（如未闭合分支弧或逐次计数），Python 回调税仍可达数倍，甚至慢于 C 实现的 `ctrace`（见 5.2 节）[[29]](https://github.com/coveragepy/coveragepy/issues/2172)。因此生产流量性能剖析需彻底移出目标进程。

---

## 第 2 章 · PEP 799 与 Tachyon 统计采样剖析器：零侵入读取与百万赫兹内核

### 2.1 PEP 799 重构标准库与 Tachyon 的外部采样血缘

传统标准库仅提供确定性剖析器 `cProfile` 与纯 Python `profile`，每次调用钩子在线上常带来 2 倍至 3 倍（Web 负载可达 5 倍以上）减速且无法免重启挂载[[11]](https://docs.python.org/3/library/profiling.html)。社区先后诞生了 `Pyflame`、`py-spy` 与 `Austin` 等外部采样器，却长期被迫逆向追踪 CPython 私有结构体偏移。

Python 3.15 借 PEP 799 将进程外统计采样正式收编进标准库[[7]](https://docs.python.org/3/whatsnew/3.15.html)[[9]](https://peps.python.org/pep-0799/)：原 `cProfile` 迁入 `profiling.tracing`（保留别名），`profile` 弃用并于 3.17 移除，新剖析器 Tachyon 入驻 `profiling.sampling`。命令行 `python3.15 -m profiling.sampling` 提供 `run`（启动剖析）、`attach`（按 PID 免重启挂载）、`dump`（抓取全线程或 `asyncio` 任务一次性快照）与 `replay`（离线重放 `.tach`），原生支持 `--pstats`、`--collapsed`、自包含 D3.js `--flamegraph` / `--diff-flamegraph`、`--gecko`（Firefox Profiler）、`--heatmap` 与 `--jsonl`[[10]](https://docs.python.org/3/library/profiling.sampling.html)。

### 2.2 `.PyRuntime` 偏移表与无锁读栈机制

Tachyon 告别脆弱硬编码偏移，依赖 Python 3.14/3.15 内嵌的 `_Py_DebugOffsets`（`Include/internal/pycore_debug_offsets.h`）[[12]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_debug_offsets.h)。CPython 通过 `GENERATE_DEBUG_SECTION` 宏把全局 `_PyRuntime` 固定置于 ELF `.PyRuntime` 或 Mach-O `__DATA,__PyRuntime` 节区，并在段首埋入 8 B 魔数 `_Py_Debug_Cookie = "xdebugpy"`、`PY_VERSION_HEX` 与 `free_threaded` 标志[[18]](https://docs.python.org/3/howto/remote_debugging.html)：

```c
// Include/internal/pycore_debug_offsets.h (CPython 3.15.3)
#define _Py_Debug_Cookie "xdebugpy"

typedef struct _Py_DebugOffsets {
    char cookie[8] _Py_NONSTRING;
    uint64_t version;              // PY_VERSION_HEX（强校验主次版本与预发布态）
    uint64_t free_threaded;        // 1=Py_GIL_DISABLED, 0=标准 GIL 构建
    struct _runtime_state     { uint64_t size, finalizing, interpreters_head; } runtime_state;
    struct _interpreter_state { uint64_t size, id, next, threads_head, threads_main, gc, ...,
                                gil_runtime_state_enabled, gil_runtime_state_locked,
                                gil_runtime_state_holder, code_object_generation, tlbc_generation; } interpreter_state;
    struct _thread_state      { uint64_t size, prev, next, interp, current_frame, base_frame,
                                last_profiled_frame, last_profiled_frame_seq, thread_id,
                                native_thread_id, datastack_chunk, status, holds_gil,
                                gil_requested, current_exception, exc_state; } thread_state;
    // 续接 interpreter_frame / code_object / pyobject / gc / gen_object / debugger_support
} _Py_DebugOffsets;
```

`Modules/_remote_debugging/` 中的 `RemoteUnwinder` 按四步零侵入重构目标调用栈[[15]](https://github.com/python/cpython/issues/135953)：

1. **定位与核验**：解析 Linux `/proc/<pid>/maps` + ELF 节头（macOS `dyld_images` + Mach-O 段）算出 `.PyRuntime` 虚拟地址，读取 `_Py_DebugOffsets` 并校验 `"xdebugpy"`（过滤 `ctypes dlopen` 未初始化映射）、主次版本与 `free_threaded` 完全一致。
2. **跨进程批量读页**：Linux 优先走 `process_vm_readv()`（回退 `/proc/<pid>/mem`），macOS 用 `mach_vm_read_overwrite()`，Windows 用 `ReadProcessMemory()`；`proc_handle_t` 本地维护最多 `MAX_PAGES = 1024` 页的页缓存以压缩内核穿越。
3. **整块拷贝 `_PyStackChunk`**：`frames.c` 的 `copy_stack_chunks()` 沿 `tstate->datastack_chunk` 链表一次读回整块 `_PY_DATA_STACK_CHUNK_SIZE`（上限 4,096 块），在本地副本用 `find_frame_in_chunks()` 指针算术直接展开整条 `_PyInterpreterFrame` 链，并校验异常块大小防远程撕裂。
4. **默认无锁 vs `--blocking`**：默认 `blocking=False` 不挂起任何目标线程，以极低比例撕裂样本丢弃换取零停顿与零暂停态遗留；仅在显式加 `--blocking` 时才经 `ptrace` / `thread_suspend` 短暂冻结取一致性快照[[10]](https://docs.python.org/3/library/profiling.sampling.html)。

### 2.3 百万赫兹秘密：`last_profiled_frame` 增量帧缓存与五模式 / 六状态位

在 30–50 层深栈下跑出高达 1,000,000 Hz 采样率，核心秘密在于 `PyThreadState` 与 `Modules/_remote_debugging/frame_cache.c` 的协作式增量缓存[[13]](https://github.com/python/cpython/blob/v3.15.3/Modules/_remote_debugging/frame_cache.c)：

```c
// Include/internal/pycore_interpframe.h (CPython 3.15.3, 行 292-300)
#define _PyThreadState_UpdateLastProfiledFrame(tstate, frame, previous) \
    do { \
        PyThreadState *tstate_ = (tstate); \
        _PyInterpreterFrame *frame_ = (frame); \
        if (tstate_->last_profiled_frame == frame_) { \
            tstate_->last_profiled_frame = (previous); \
            tstate_->last_profiled_frame_seq++; \
        } \
    } while (0)
```

![Tachyon 靠锚点帧缓存实现百万赫兹无锁采样](assets/22-monitoring-tachyon-debugging/fig-04.svg)

未挂载剖析器时 `last_profiled_frame` 恒为 `NULL`，函数返回时的单次本地指针比较几乎零税。首次完整采样后，Tachyon 在预分配缓存数组（上限 `FRAME_CACHE_MAX_THREADS = 32` 线程 × `FRAME_CACHE_MAX_FRAMES = 1024` 帧，超限自动降级全量展开）保存调用栈，并把栈顶帧地址写入目标 `last_profiled_frame`。采样间隙哪怕目标在锚点之上执行数百次短调用，只要锚点本身未弹出该字段便保持不变；一旦弹出即退向 `previous` 并递增 `last_profiled_frame_seq` 防止地址复用引发 ABA 误判。下次采样时 `read_last_profiled_anchor()` 一次 16 B 远端读同时取回相邻的 `(frame, seq)`，只要 `entry->last_profiled_frame_seq + real_pops == anchor.seq` 成立，便只展开锚点之上的 1–2 个新帧、直接复用底层整栈[[13]](https://github.com/python/cpython/blob/v3.15.3/Modules/_remote_debugging/frame_cache.c)。

借助偏移表暴露的线程状态，Tachyon 底层支持 5 种模式常量（CLI `--mode` 暴露 `wall`、`cpu`、`gil`、`exception` 四种，内部 `PROFILING_MODE_ALL` 用于 `--gecko` 等全量事件采集）与 6 位状态字节（Bit 0 `THREAD_STATUS_HAS_GIL`、Bit 1 `ON_CPU`、Bit 2 `UNKNOWN`、Bit 3 `GIL_REQUESTED`、Bit 4 `HAS_EXCEPTION`、Bit 5 `MAIN_THREAD`），以及 `--async-aware`（区分 `running` 与 `all`，见 [PY-10](./10-coroutines-asyncio-loop.md)）、`--opcodes`、`--native`（`<native>` 帧）、`<GC>` 帧、`--subprocesses` 与 `--live` 实时 TUI（满 `MIN_SAMPLES_FOR_TUI = 200` 样本启动）[[7]](https://docs.python.org/3/whatsnew/3.15.html)[[10]](https://docs.python.org/3/library/profiling.sampling.html)。

### 2.4 `.tach` 紧凑二进制格式与采样统计精度算例

Tachyon 在 `InternalDocs/profiling_binary_format.md` 中定义了专为流式无缓冲写入设计的 `.tach` 格式[[14]](https://github.com/python/cpython/blob/v3.15.3/InternalDocs/profiling_binary_format.md)：

![.tach 以表去重与增量编码压缩 12 至 44 倍](assets/22-monitoring-tachyon-debugging/fig-05.svg)

1. **64 B 定长 Header**：魔数 `0x54414348`（`"TACH"`）兼作跨字节序探针，记录格式版本、Python 版本、起始时间戳、采样间隔、总样本数、线程数、字符串/帧表偏移、zstd 压缩标志与配置位域（总时长等汇总指标存于可选 56 B `TACHSTAT` 段）；开写先占位 64 字节零，结束 `seek(0)` 回填。
2. **增量 Sample Data**：每条记录带 8 B `thread_id` 与 4 B `interpreter_id`（便于多子解释器按解释器分拆统计），后跟 1 B 编码：`0x00 REPEAT`（RLE 游程交错存微秒增量与状态字节）、`0x01 FULL`（全量帧索引，栈顶在索引 0）、`0x02 SUFFIX`（底复用）与 `0x03 POP_PUSH`（顶弹压）。
3. **String Table 与 Frame Table 双层去重**：文件名与函数名先按长度前缀去重，Frame Table 再引用索引并以 LEB128 + zigzag 编码 `lineno`/`end_lineno_delta`/`column`/`end_column_delta` 加 1 B `opcode`，单帧仅占 7–9 B。
4. **可选 56 B `"TACHSTAT"` 扩展与 32 B 定长 Footer**：`"TACHSTAT"` 存实测时长、采样率、失败率与漏采率；Footer 恒在 `file_size - 32`，一次末尾 `seek` 即可预分配完整数组[[14]](https://github.com/python/cpython/blob/v3.15.3/InternalDocs/profiling_binary_format.md)。

按 `calc/22.py` 复算 60 秒 1 kHz（60,000 样本、深 30 帧、400 唯一串、3,000 唯一帧、5,000 唯一栈，60% `REPEAT` / 25% 增量 / 15% `FULL`）：

| 存储格式（`calc/22.py`） | 是否保留每样本时间线与 6 位状态 | 60 秒文件体积 | 相对聚合折叠文本压缩比 | 相对逐样本原始文本压缩比 |
|---|---|---|---|---|
| 逐样本原始文本流（60,000 行） | 保留（含冗余路径重复） | 146.37 MiB | 0.08x | 1.0x |
| 聚合折叠文本（5,000 条唯一栈） | 丢失时间线与线程状态 | 12.20 MiB | 1.0x | 12.0x |
| `.tach` 原始二进制（未压缩） | 完整保留 | 0.98 MiB（1,002.5 KiB） | 12.5x | 149.5x |
| `.tach` + zstd 压缩（约 3.5x） | 完整保留 | 0.28 MiB（286.4 KiB） | 43.6x | 523.3x |

设函数真实占比为 $`p`$，有效样本数为 $`n`$，二项抽样 95% 置信区间半宽（百分点）为：

$$
\text{ME}_{95\%}(p, n) = 1.96 \sqrt{\frac{p(1 - p)}{n}} \times 100
$$

按 `calc/22.py` 复算不同样本量精度及 50 µs 短函数执行 1,000 次时的期望命中样本数：

| 总样本数 $`n`$（典型配置） | $`p = 1\%`$ 95% 半宽 | $`p = 5\%`$ 95% 半宽 | $`p = 20\%`$ 95% 半宽 | 50 µs 函数调用 1,000 次期望命中数（对应采样率） |
|---|---|---|---|---|
| 1,000（10 s @ 100 Hz） | ±0.62 pp | ±1.35 pp | ±2.48 pp | 5.0 次（100 Hz） |
| 10,000（10 s @ 1 kHz） | ±0.20 pp | ±0.43 pp | ±0.78 pp | 50.0 次（1 kHz，Tachyon 默认） |
| 60,000（60 s @ 1 kHz） | ±0.08 pp | ±0.17 pp | ±0.32 pp | 500.0 次（10 kHz） |
| 600,000（60 s @ 10 kHz） | ±0.03 pp | ±0.06 pp | ±0.10 pp | 5,000.0 次（100 kHz） |

常规线上剖析用默认 `-r 1khz` 跑 60 秒，即可将 5% 热点 95% 误差压进 ±0.17 pp 且 zstd 档案仅 0.28 MiB；仅定位微秒级瞬态毛刺时才需短窗拉升至 10 kHz 以上。

---

## 第 3 章 · PEP 768 安全进程外调试：`sys.remote_exec` 协议、安全点与纵深防御

### 3.1 旧时代进程外注入为何高危

统计采样能定位热点，却无法交互式查看变量、调用 `gc.get_referrers()` 或临时调整日志级别。Python 3.14 之前，`pyrasite`、旧版 `debugpy` 或手工 GDB 附加通常以 `ptrace` 在任意原生指令处冻结目标进程，篡改寄存器强行调用 `PyGILState_Ensure()` 与 `PyRun_SimpleString()`，潜藏三类结构性风险[[16]](https://peps.python.org/pep-0768/)：

1. **分配器与内部锁自死锁**：目标若在 `libc malloc()`、动态链接器锁或 `PyMutex` 临界区被打断，注入脚本哪怕新建临时字符串也会在同线程二次争抢非重入锁致永久锁死。
2. **GC 与对象图半变更态损坏**：打断点落在循环 GC 扫描或字典扩容半途时，解释器不变量尚未闭合，运行 Python 代码易触发 `SIGSEGV`。
3. **跨平台维护泥潭与子解释器错锁**：调试器被迫维护各架构原生注入器，且在子解释器下调 `PyGILState_Ensure()` 易锁错主解释器 GIL（与 [PY-13](./13-gil-free-threading-subinterp.md) 5.3 节同源）。

### 3.2 `sys.remote_exec` 协同协议源码拆解

Python 3.14 合入 PEP 768[[6]](https://docs.python.org/3/whatsnew/3.14.html)[[16]](https://peps.python.org/pep-0768/)，由 `Python/remote_debugging.c`、`Python/remote_debug.h`、`Include/cpython/pystate.h` 与 `Python/ceval_gil.c` 联合提供零闲置开销的协作式外部调试协议，并向上暴露 `sys.remote_exec(pid, script)` 与 `python -m pdb -p <PID>`。核心通信槽直接内嵌于每个 `PyThreadState`，无需远端堆分配：

```c
// Include/cpython/pystate.h (CPython 3.15.3, 行 30-35)
#define _Py_MAX_SCRIPT_PATH_SIZE 512
typedef struct {
    int32_t debugger_pending_call;
    char debugger_script_path[_Py_MAX_SCRIPT_PATH_SIZE];
} _PyRemoteDebuggerSupport;
```

![sys.remote_exec 经安全点注入避免持锁死锁](assets/22-monitoring-tachyon-debugging/fig-06.svg)

对照 `Python/remote_debugging.c`（`send_exec_to_proc_handle()`）与 `Python/ceval_gil.c`（`_Py_HandlePending()` / `_PyRunRemoteDebugger()`），一次远程执行经历六步握手[[17]](https://github.com/python/cpython/blob/v3.15.3/Python/remote_debugging.c)：

1. **双端开关与偏移强校验**：`_PySysRemoteDebug_SendExec()` 先核对本地 `config->remote_debug == 1`；读入远端 `_Py_DebugOffsets` 后，`ensure_debug_offset_compatibility()` 逐项校验 `"xdebugpy"` 魔数、预发布态、主次版本与 `free_threaded` 标志一致，再核验远端 `config.remote_debug == 1`，否则直接报 `RuntimeError`。
2. **定位目标线程**：`tid == 0` 取 `interpreter_state.threads_main`，否则遍历 `threads_head` 匹配 `native_thread_id`。
3. **跨进程写路径与标志**：确认路径长小于 512 B（`_Py_MAX_SCRIPT_PATH_SIZE`）后写入 `debugger_script_path` 与 `debugger_pending_call = 1`。
4. **置位 `eval_breaker` 安全点请求**：按位或拉起目标 `tstate->eval_breaker` 中的 `_PY_EVAL_PLEASE_STOP_BIT`（`1U << 5`，定义于 `Include/internal/pycore_ceval.h`）后退出，全程不冻结目标也不改寄存器。
5. **目标抵达安全点自发响应**：目标继续跑完当前 C 扩展或字节码，在循环回边（`JUMP_BACKWARD`）、调用（`CALL`）或恢复点（`RESUME`）命中 `_CHECK_PERIODIC`，经 `_Py_HandlePending()` 调入 `_PyRunRemoteDebugger(tstate)`。
6. **防竞态拷贝、审计门禁与隔离执行**：`_PyRunRemoteDebugger()` 立刻清零 `debugger_pending_call`，整块 `memcpy` 512 B 路径并末位补 `\0`（防止并发写缓冲导致 TOCTOU 竞争，保证「审计路径即执行路径」）；随后 `run_remote_debugger_script()` 先触发 `PySys_Audit("cpython.remote_debugger_script", "O", path)`，通过后由 `PyFile_OpenCodeObject(path)` 读取执行，未捕获异常经 `PyErr_FormatUnraisable` 隔离输出。

协作安全点同时界定了明确边界：若目标主线程死锁在永不返回的 C 阻塞调用（无超时 `recv()`、`pthread_mutex_lock` 死锁或纯 C 死循环）中，它永远无法回到 `_CHECK_PERIODIC`，`sys.remote_exec` 与 `pdb -p` 会无限期等待[[18]](https://docs.python.org/3/howto/remote_debugging.html)。排查彻底挂死应先走只读的 `profiling.sampling dump` 或 `faulthandler` 信号转储。

### 3.3 威胁模型、ROP 硬化与三级关闭开关

PEP 768 在 2024 年 12 月 Python Discourse 讨论中经受了 Steve Dower、Mark Shannon 等关于「纵深防御」与「攻破后潜伏利用」的严格审查，直接重塑了最终实现[[19]](https://discuss.python.org/t/pep-768-safe-external-debugger-interface-for-cpython/73969)：

- **仅接受文件路径，拒绝内联源码**：避免把受限的「进程内任意内存写」漏洞直接升级为无文件任意代码执行，保留文件系统权限与 `PyFile_OpenCodeObject` 作为独立防线[[16]](https://peps.python.org/pep-0768/)[[19]](https://discuss.python.org/t/pep-768-safe-external-debugger-interface-for-cpython/73969)。
- **源码级防 ROP 硬化**：`Python/remote_debug.h` 将全部跨进程读写辅助声明为 `static` 不导出符号；`run_remote_debugger_script()` 声明为 `static inline`，消除共享库中可被 ROP 利用的 PLT 跳转桩。
- **三级关闭开关与 OS 权限边界**：提供编译期 `./configure --without-remote-debug`、命令行 `-X disable-remote-debug` 与环境变量 `PYTHON_DISABLE_REMOTE_DEBUG=1` 三层关闭（进程内可用 `sys.is_remote_debug_enabled()` 核验）[[18]](https://docs.python.org/3/howto/remote_debugging.html)。OS 侧仍严守现有权限边界：Linux 受 Yama `ptrace_scope` 管控（`util-linux 2.41+` 可用 `setpriv --ptracer any python3.15` 单进程放行，不建议宿主机降为 `0` 或容器常驻 `CAP_SYS_PTRACE`），且单进程同刻仅允许一个 `ptrace` 追踪器；macOS 需对非框架二进制附 `com.apple.security.get-task-allow` 签名权限（或 `sudo`）；Windows 需管理员与 `SeDebugPrivilege`[[18]](https://docs.python.org/3/howto/remote_debugging.html)。

---

## 第 4 章 · 原生火焰图、崩溃转储与内存诊断：`perf` 跳板、PEP 831、`faulthandler` 与 Memray

### 4.1 混合 Python/C 火焰图：`perf` 跳板与 Python 3.15 PEP 831 默认帧指针

Tachyon 对进入 C/C++/Rust 扩展的调用仅以 `<native>` 合成帧标出跨界点。当瓶颈沉入原生库、分配器或 `futex` 锁争用（如 [PY-13](./13-gil-free-threading-subinterp.md) `numpy/numpy#30494`）时，需借助 `perf` 跳板与默认帧指针拼接完整混合火焰图：

1. **可执行跳板（`Python/perf_trampoline.c` 与 `Python/perf_jit_trampoline.c`）**：Linux `perf` 默认只看到反复嵌套的 `_PyEval_EvalFrameDefault`。开启 `-X perf` / `PYTHONPERFSUPPORT=1` 或 `sys.activate_stack_trampoline("perf")` 后，CPython 为每个 `PyCodeObject` 分配一份独占地址的微型汇编跳板转发至 `_PyEval_EvalFrameDefault`[[5]](https://docs.python.org/3/whatsnew/3.12.html)[[21]](https://github.com/python/cpython/blob/v3.15.3/Python/perf_trampoline.c)[[23]](https://docs.python.org/3/howto/perf_profiling.html)。`new_code_arena()` 每次整块 `mmap` 分配 `4096 * 16 = 65,536 B`（64 KiB）匿名页，先可写拷贝模板再 `mprotect(PROT_READ | PROT_EXEC)`（ARM64 同步 `invalidate_icache()`），并借 `PyCode_AddWatcher` 跟踪销毁释放。默认 `-X perf` 以 32 B 对齐（每 arena 2,048 槽）写 `/tmp/perf-<PID>.map`；3.13+ 新增 `-X perf_jit` 写 `jitdump` 并经 `perf inject -j` 生成带 ELF 与 DWARF 展开信息的非重叠虚拟 DSO `/tmp/jitted-<PID>-<N>.so`（每跳板附约 `0x50` 填充，单槽 128 B、每 arena 512 槽）[[22]](https://github.com/python/cpython/blob/v3.15.3/Python/perf_jit_trampoline.c)。按 `calc/22.py` 复算，10,000 个函数在 `-X perf` 下仅占 5 个 arena（320.0 KiB），`-X perf_jit` 占 20 个 arena（1,280.0 KiB）。
2. **Python 3.15 PEP 831 默认启用帧指针**：动态跳板无静态 DWARF，且 Linux 内核 eBPF 持续剖析器（Pyroscope、Parca、`bpftrace`）完全依赖帧指针寄存器（`RBP` / `FP`）展开调用栈。Python 3.15 通过 PEP 831 默认启用 `-fno-omit-frame-pointer` 与 `-mno-omit-leaf-frame-pointer` 并经 `sysconfig` 向下游扩展传播（实测几何均值开销低于 2%，可选 `--without-frame-pointers` 关闭）[[7]](https://docs.python.org/3/whatsnew/3.15.html)[[20]](https://peps.python.org/pep-0831/)。不经 `sysconfig` 编译的原生依赖若遗漏帧指针选项，单个组件即可截断整条混合调用栈。

### 4.2 `faulthandler`：崩溃与死锁现场的异步信号安全自救

当 C 扩展触发 `SIGSEGV`、`SIGBUS`、`SIGILL`、`SIGFPE` 或 `SIGABRT` 时，Python 异常机制不会介入。`Modules/faulthandler.c`（`-X faulthandler` / `PYTHONFAULTHANDLER=1`）在异步信号安全约束下抢救现场[[24]](https://github.com/python/cpython/blob/v3.15.3/Modules/faulthandler.c)：

- **零分配零锁直写 `fd`**：`faulthandler_fatal_error()` 经 `_Py_write_noraise(fd, ...)` 直接写出致命信号、Python 回溯、原生 C 栈（3.14+ `dump_c_stack()`）与已加载扩展清单 `_Py_DumpExtensionModules()`，随后恢复旧处理器并 `raise(signum)` 保留 core dump。
- **`sigaltstack` 与看门狗**：提前注册备用信号栈（`FAULTHANDLER_USE_ALT_STACK`）抵御原生栈溢出导致的二次终止；`dump_traceback_later(timeout)` 用轻量 C 线程做卡死看门狗；`register(signal.SIGUSR1, all_threads=True)` 允许免 `ptrace` 随时发 `kill -USR1 <PID>` 打印全线程栈。
- **Free-Threading 边界**：`deduce_all_threads()` 在 `Py_GIL_DISABLED` 且 GIL 关闭时返回 `FT_IGNORE_ALL_THREADS`（值 `2`），主动退化为仅转储崩溃线程本身，避免信号处理器读取其他并发修改中的帧栈触发二次段错误[[24]](https://github.com/python/cpython/blob/v3.15.3/Modules/faulthandler.c)。

### 4.3 内存诊断双雄：`tracemalloc` 的盲区与 Memray 的原生补位

排查 RSS 爬坡或容器 OOM 时，`Python/tracemalloc.c` 与 Bloomberg Memray 分别守着不同层面：

1. **`tracemalloc` 的覆盖盲区与元数据放大**：`tracemalloc` 借 PEP 445 钩住 `PYMEM_DOMAIN_RAW` / `MEM` / `OBJ`（详见 [PY-18](./18-pymalloc-mimalloc-arenas.md)），但对绕过 CPython API 直调 `libc malloc`/`new`/`mmap` 的 C/C++/Rust 扩展（`lxml`、OpenCV、数据库驱动等）完全不可见[[25]](https://github.com/python/cpython/blob/v3.15.3/Python/tracemalloc.c)。其内部哈希表由全局 `tables_lock`（`PyMutex_LockFlags(..., _Py_LOCK_DONT_DETACH)`）保护（无 GIL 争用案例 `cpython#143057` 见 [PY-13](./13-gil-free-threading-subinterp.md) 5.2 节），每活跃块维护 `trace_t`（16 B）与回溯数组 `TRACEBACK_SIZE(NFRAME)`。按 CPython 3.15.3 64 位紧凑结构（`tracemalloc_frame` 经 `__attribute__((packed))` 压缩为 12 B 而非 16 B）复算，100 万活块（10:1 去重）在 `nframe = 1 / 10 / 25` 下仅元数据就多占约 41.6 / 51.9 / 69.0 MiB（若按未打包 16 B 帧估算则为 42.0 / 55.7 / 78.6 MiB），在内存吃紧的容器里深栈开启反而可能加速触发 OOM。
2. **Bloomberg Memray 原生符号拦截**：当 RSS 增速远超 `tracemalloc` 快照增量时，应切换至 Memray[[26]](https://github.com/bloomberg/memray)。它在动态链接层拦截 `malloc`/`free`/`realloc`/`mmap` 并可同步展开 Python 与 C/C++ 混合栈（`--native`），支持 `memray attach <PID>`（需 `SYS_PTRACE`）短窗几分钟取证，生成火焰图、高水位表与泄漏树报告，精准补齐原生盲区；因写全量分配流有磁盘与运行时税，同样适合定向排查而非全天候常驻。

### 4.4 六类诊断机制横向对照与选型树

综合前四章源码拆解，将六类核心 Python 诊断手段并置对照并给出线上排障选型路径：

![六类 Python 诊断手段在开销、盲区与权限上的取舍](assets/22-monitoring-tachyon-debugging/fig-07.svg)

![线上诊断先定故障症状再选零侵入或原生工具](assets/22-monitoring-tachyon-debugging/fig-08.svg)

---

## 第 5 章 · 典型故障与公开事故：探针反噬、分支失配与暂停态遗留

### 5.1 【公开事故】`ndindex` 与 `coverage.py` 在 Python 3.12 下的 `sys.settrace` 7.9 倍减速（2023 年 8 月）

- **时间与组织**：2023 年 8 月 5 日由 `coverage.py` 维护者 Ned Batchelder 提交于 CPython 官方跟踪器 `python/cpython#107674`（最初溯源于 `coveragepy#1665`），涉及科学计算库 `ndindex` + NumPy 测试负载，至 2026 年 10 月经 6 组 CPython 优化 PR（`gh-107780`、`gh-107841`、`gh-114986`、`gh-117133`、`gh-117393`、`gh-118127`）逐步缓解收口[[27]](https://github.com/python/cpython/issues/107674)。
- **线上/测试现象与实测数字**：在完全相同的 `ndindex.tests.justdoit` 工作负载上，仅挂载一个什么都不做的空 `sys.settrace` 回调函数，Python 3.11.4 与 Python 3.12.0b4 的三次实测均值呈现剧烈分化（由 `calc/22.py` 核对原始输出）[[27]](https://github.com/python/cpython/issues/107674)：
  - **无追踪基线**：Python 3.11.4 三次均值 6.74 s（6.813 / 6.724 / 6.696 s），Python 3.12.0b4 略快至 6.33 s（6.422 / 6.359 / 6.217 s）。
  - **空 `sys.settrace` 追踪**：Python 3.11.4 涨至均值 22.04 s（3.27 倍减速）；而 Python 3.12.0b4 攀升至均值 50.07 s（49.676 / 49.784 / 50.739 s），达到 7.91 倍减速。
- **根因与演进启示**：Python 3.12 把旧版 `sys.settrace` 改为经 `Python/legacy_tracing.c` 桥接在 PEP 669 之上，每条行事件都要穿过 `_PyLegacyEventHandler`、装箱行号整数并强制物化 `PyFrameObject`，同时禁用全部自适应特化[[3]](https://github.com/python/cpython/blob/v3.15.3/Python/legacy_tracing.c)[[27]](https://github.com/python/cpython/issues/107674)。即便后续 PR 持续削减了桥接开销，这起事件仍明确说明：在 Python 3.12+ 上继续依赖 `sys.settrace`（不论是 CI 覆盖率还是生产 APM 钩子）都落在逆潮流的高税路径上；与之形成鲜明对照，迁往原生 `sys.monitoring` 后，Trail of Bits 在 PyPI Warehouse 约 4,734 个测试上获得了 53% 的相对加速[[28]](https://blog.trailofbits.com/2025/05/01/making-pypis-test-suite-81-faster/)。

### 5.2 【公开事故】Scrapy 测试套件切至 Python 3.14 `sys.monitoring` 分支覆盖反慢 66.7%–88.8%（2026 年 5 月）

- **时间与组织**：2026 年 5 月 16 日由 Scrapy 核心维护者 Andrey Rahmatullin（`wRAR`）提交于 `coveragepy/coveragepy#2172`，测试环境为 Python 3.13.12/13 对照 Python 3.14.5、`coverage 7.14.0`、`pytest-cov 7.1.0`[[29]](https://github.com/coveragepy/coveragepy/issues/2172)。
- **现象与实测数字**：`coverage.py` 在 Python 3.14 上默认启用 `sysmon` 核心替代 C 扩展 `ctrace`。当 Scrapy 以 `branch = true` 和 `patch = ["subprocess"]` 运行完整测试套件时，升级 Python 3.14 后耗时反而明显拉长，手工切回 `COVERAGE_CORE=ctrace` 则立刻恢复基线[[29]](https://github.com/coveragepy/coveragepy/issues/2172)：

| 测试环境（`coveragepy#2172` / `calc/22.py`） | Python 3.13（默认 `ctrace`） | Python 3.14（`COVERAGE_CORE=ctrace`） | Python 3.14（默认 `sysmon`） | `sysmon` 相对退化幅度 |
|---|---|---|---|---|
| GitHub Ubuntu CI（4 xdist worker） | 244.02 s | — | 460.74 s | 较 3.13 慢 +88.8% |
| 本地单进程（无 xdist） | 291.91 s | 296.78 s | 394.46 s | 较同版 `ctrace` 慢 +32.9% |
| 本地多进程（16 xdist worker） | 46.57 s | 47.94 s | 79.93 s | 较同版 `ctrace` 慢 +66.7% |

- **根因与处置**：核心症结正落在 1.4 节给出的 `DISABLE` 失效边界上——在分支覆盖（`branch = true`）模式下，由于部分已见源码弧仍无法安全返回 `sys.monitoring.DISABLE`，`sysmon` 被迫把大量热事件从 CPython 层反复回调进纯 Python 实现的 `coverage.py` 处理函数；而 `ctrace` 虽无法按偏移撤销事件，却把整条记录逻辑留在 C 语言内部循环，避开了海量 Python 回调帧开销[[29]](https://github.com/coveragepy/coveragepy/issues/2172)。随后社区在 PR `#2175` 中讨论在 `branch=True` 且未显式指定核心时默认回退 `ctrace`。这起实案提醒工程师：PEP 669 的零开销前提是热点偏移能够迅速收敛到 `DISABLE`，凡高频事件无法禁用的工作负载都需用真实基准回归对比 C 级实现。

### 5.3 【公开事故】Matrix `sygnal` 线上 `py-spy` 采样式挂起：`PTRACE_DETACH` 竞态遗留 `Tsl` 暂停态（2021 年 5 月）

- **时间与组织**：2021 年 5 月 7 日由 Matrix 核心工程师 Richard van der Hoff（`richvdh`）提交于 `benfred/py-spy#390`，由 `py-spy` 作者 Ben Frederickson 于 5 月 16 日合入 PR `#391` 修复，波及线上 Matrix 推送网关 `sygnal`（此后 2022 年 11 月亦有 PyTorch 负载报告类似暂停现象）[[30]](https://github.com/benfred/py-spy/issues/390)。
- **线上现象**：运维对生产进程 PID 20463（`/opt/sygnal/env/bin/python -m sygnal.sygnal`）执行 5 秒采样：`sudo ./env/bin/py-spy record -f raw -p 20463 -d 5 -g`。命令正常结束并输出 `Samples: 412 Errors: 0`；但紧接着执行 `ps 20463` 发现，目标生产服务状态卡死在 `Tsl`（被追踪暂停态），完全停止对外服务，直至人工发送 `kill -CONT 20463` 才恢复调度[[30]](https://github.com/benfred/py-spy/issues/390)。
- **根因与架构对照**：`py-spy` 默认采用阻塞模式，每次采样通过 `ptrace` 暂停目标线程以获得无撕裂帧栈。使用 `-f raw` 直接输出原始文本时，主进程写完文件几乎立刻退出（不像生成 SVG 火焰图那样有额外渲染延迟），导致主进程在后台采样线程完成清理并向内核发出 `PTRACE_DETACH` 之前就终止了，使内核将目标线程组遗留在暂停态[[30]](https://github.com/benfred/py-spy/issues/390)。PR `#391` 通过退出前显式等待采样线程结束修复了该竞态。这起事故直接印证了 Python 3.15 Tachyon 把「无锁非阻塞读（`blocking=False`）」设为默认策略的工程价值：宁可以极低概率重试偶发撕裂样本，也不把生产进程的生死绑定在外部采样器的 `ptrace` 清理时序上[[10]](https://docs.python.org/3/library/profiling.sampling.html)。

![生产可观测由进程内、进程外与内核四层边界协同守门](assets/22-monitoring-tachyon-debugging/fig-09.svg)

### 5.4 【示意】16 核生产 API 服务的探针开销与容量过载推演

以下为按机制构造的示意场景，数字为算例（全部由 `calc/22.py` 复算产出），不对应任何真实公司。

某部署在 16 核容器的线上 JSON API 服务运行 16 个单线程工作进程，集群总流量 8,000 req/s（单 worker 承担 500 req/s）。正常基线下，单请求消耗 0.90 ms 纯 Python CPU（持 GIL）与 8.00 ms 下游 I/O 等待，单 worker CPU 利用率为 $`500 \times 0.90 / 1000 = 45.0\%`$，表面上看尚有超过一半冗余。现对其中一个金丝雀 worker 分别挂载四类诊断手段做 60 秒在线剖析，定量表现对照如下：

| 诊断模式（`calc/22.py`） | 单请求 Python CPU | 单请求理论最小耗时 | 单 worker 极限吞吐 | 500 req/s 下 CPU 占比 | 必然丢弃/积压比例 | 生产风险画像 |
|---|---|---|---|---|---|---|
| 无诊断基线 | 0.900 ms | 8.90 ms | 1,111.1 req/s | 45.0% | 0.0% | 正常冗余 |
| Tachyon 非阻塞 1 kHz（约 1% 间接税） | 0.909 ms | 8.91 ms | 1,100.1 req/s | 45.5% | 0.0% | 60 s `.tach` 仅 0.98 MiB（zstd 0.28 MiB），5% 热点 95% 误差 ±0.17 pp |
| `py-spy` 阻塞 100 Hz（约 5% 停顿税） | 0.945 ms | 8.95 ms | 1,058.2 req/s | 47.2% | 0.0% | 偶发停顿毛刺；异常中断存在 `ptrace` 遗留暂停态风险 |
| `cProfile` / `profiling.tracing`（2.5x） | 2.250 ms | 10.25 ms | 444.4 req/s | 112.5% | 11.1% | 击穿单核上限，队列持续积压并引发上游超时重试 |
| `sys.settrace` 行追踪（6.0x） | 5.400 ms | 13.40 ms | 185.2 req/s | 270.0% | 63.0% | 吞吐跌至原能力 16.7%，金丝雀节点迅速失活 |

算例直观地说明了为何「平时 CPU 只有 45%」绝不意味着能在活流量上直接开启 `cProfile` 或 `sys.settrace`：2.5 倍的确定性追踪税就会把 45.0% 的利用率直接推过 100% 饱和红线（112.5%），使单 worker 上限从 1,111.1 req/s 跌破 500 req/s 的实际入流；而采用 Tachyon 1 kHz 非阻塞采样，CPU 仅微增 0.5 个百分点，却拿到了精度远高于 100 Hz 的 60,000 份带时间线与状态位样本。

---

## 第 6 章 · Runbook：生产零侵入剖析、远程调试加固与崩溃现场取证

- [ ] **线上 CPU 与 GIL 热点优先走 Tachyon 无锁采样**：执行 `python3.15 -m profiling.sampling attach -d 60 -r 1khz -a --mode gil --binary -o /tmp/prof.tach <PID>`（按症状切换 `--mode cpu` 或 `--mode wall`）[[10]](https://docs.python.org/3/library/profiling.sampling.html)；默认不加 `--blocking`，确认采集期间目标容器 P99 延迟增幅低于 3%，随后离线用 `replay --flamegraph` 或 `--heatmap` 渲染报告，避免在线消耗渲染 CPU。
- [ ] **核对剖析器与目标进程的版本及无 GIL 构建一致**：挂载前核验宿主机或 sidecar 内的 Python 与目标主次版本号一致，且 `python3.15 -c "import sysconfig; print(sysconfig.get_config_var('Py_GIL_DISABLED'))"` 返回值完全匹配[[17]](https://github.com/python/cpython/blob/v3.15.3/Python/remote_debugging.c)；若混用标准构建与 `3.15t` 触发 `_Py_DebugOffsets` 拒绝报错，直接切换匹配镜像，不尝试手动绕过偏移校验。
- [ ] **按业务延迟特征设定 Tachyon 采样率与错误率门槛**：常规 60 秒排查保持默认 `-r 1khz`（60,000 样本，5% 热点 95% 置信半宽 ±0.17 pp）；排查微秒级尖刺时短窗调至 `-r 10khz -d 15`，并核对 `.tach` 统计头（`TACHSTAT`）中的 `failed sample percentage` 与 `missed sample percentage` 均低于 5%，超标时降低采样率或缩短持续时间[[14]](https://github.com/python/cpython/blob/v3.15.3/InternalDocs/profiling_binary_format.md)。
- [ ] **服务彻底挂死时先抓一次性非阻塞 `dump` 再决定重启**：对无响应进程优先执行 `python3.15 -m profiling.sampling dump -a <PID>`（转储全部原生线程栈），协程服务另执行 `python3.15 -m profiling.sampling dump --async-aware <PID>`（转储全量 `asyncio` 任务等待链）[[7]](https://docs.python.org/3/whatsnew/3.15.html)[[10]](https://docs.python.org/3/library/profiling.sampling.html)，留存线程与协程快照；未完成快照落盘前不重启容器，避免销毁死锁第一现场。
- [ ] **清理与预防 `ptrace` 阻塞采样遗留的 `Tsl` 暂停态**：在仍使用 `py-spy` 的 Python 3.11–3.14 存量节点上，优先加传 `--nonblocking`；每次采样结束后检查 `ps -o pid,stat,comm -p <PID>`，若 `STAT` 列出现 `T` 或 `t`（如 `Tsl`），立即执行 `kill -CONT <PID>` 恢复调度并核对流量恢复[[30]](https://github.com/benfred/py-spy/issues/390)。
- [ ] **按安全分级硬化 PEP 768 远程调试开关**：高敏生产业务在镜像或启动环境变量中设置 `PYTHON_DISABLE_REMOTE_DEBUG=1`（或以 `--without-remote-debug` 编译定制运行时），并在就绪探针校验 `sys.is_remote_debug_enabled() is False`[[18]](https://docs.python.org/3/howto/remote_debugging.html)；允许应急诊断的预发或灰度环境统一注册 `sys.addaudithook` 拦截并留存 `cpython.remote_debugger_script` 事件与脚本路径日志。
- [ ] **最小化配置 Linux 进程外调试权限**：保持宿主机 `/proc/sys/kernel/yama/ptrace_scope >= 1`，拒绝在生产 Pod 常驻 `CAP_SYS_PTRACE` 或 `seccomp=unconfined`[[18]](https://docs.python.org/3/howto/remote_debugging.html)；确需临时取证时，在 Kubernetes 通过临时调试容器按需附加，或在 `util-linux 2.41+` 测试环境用 `setpriv --ptracer any python3.15` 单进程定向放行。
- [ ] **全量生产进程常开 `faulthandler` 与 `SIGUSR1` 应急转储**：启动命令统一附加 `-X faulthandler`（或设 `PYTHONFAULTHANDLER=1`），并在应用入口注册 `faulthandler.register(signal.SIGUSR1, all_threads=True)` 指向标准错误或独立崩溃日志句柄[[24]](https://github.com/python/cpython/blob/v3.15.3/Modules/faulthandler.c)；在无 GIL 构建下发生致命信号崩溃时，由于仅转储触发线程栈，多线程挂死排查转由 `SIGUSR1` 或 Tachyon `dump` 承接。
- [ ] **热点落入 `<native>` 时启用 `perf` 跳板与校验 PEP 831 帧指针链**：当 Tachyon 报告 `<native>` 占比高于 25%，在金丝雀实例以 `-X perf_jit` 启动并执行 `perf record -F 999 -g --call-graph fp -p <PID> -- sleep 30` 与 `perf inject -j` 生成混合火焰图[[22]](https://github.com/python/cpython/blob/v3.15.3/Python/perf_jit_trampoline.c)[[23]](https://docs.python.org/3/howto/perf_profiling.html)；同时在 CI 检查关键自研 C/Rust 扩展的编译参数包含 `-fno-omit-frame-pointer`，防止单个缺失组件截断整进程栈展开[[20]](https://peps.python.org/pep-0831/)。
- [ ] **CI 覆盖率升级 `sys.monitoring` 后必跑时长对比回归**：在 Python 3.12+ CI 中开启 `COVERAGE_CORE=sysmon`（3.14+ 默认），将测试总耗时与 `COVERAGE_CORE=ctrace` 基线逐项对照[[28]](https://blog.trailofbits.com/2025/05/01/making-pypis-test-suite-81-faster/)[[29]](https://github.com/coveragepy/coveragepy/issues/2172)；若启用 `branch = true` 后 `sysmon` 反而慢于 `ctrace` 超 15%，按项目临时锁定 `COVERAGE_CORE=ctrace` 并跟踪上游分支弧禁用修复。
- [ ] **排查 RSS 增长先区分 Python 堆与 C 扩展原生泄漏**：当容器 RSS 增速超过 `tracemalloc` 快照增量的 2 倍，立即停止加厚 `tracemalloc` 栈深（规避 `tables_lock` 争用与每百万活块约 42–69 MiB 元数据放大）[[25]](https://github.com/python/cpython/blob/v3.15.3/Python/tracemalloc.c)，改用 `memray attach <PID>`（短窗 2–5 分钟，加 `--native`）定位原生 `malloc`/`mmap` 泄漏点[[26]](https://github.com/bloomberg/memray)。
- [ ] **拦截线上流量直开 `sys.settrace` 与未抽样全量 `cProfile`**：在代码静态扫描与配置审查中拦截未受流量比例门控的 `sys.settrace()`、`cProfile.Profile().enable()` 与 `tracemalloc.start()` 调用[[27]](https://github.com/python/cpython/issues/107674)；若业务确需确定性调用计数，仅允许在离线回放环境或低于 0.1% 流量的独立金丝雀上短时启用，并绑定 CPU 过载自动熔断开关。

---

## 延伸阅读

- **本书相邻篇目**：
  - [PY-06｜编译与虚拟机｜字节码虚拟机、零开销栈帧与异常表](./06-ceval-frames-bytecode.md) — `_PyInterpreterFrame` 与 `_PyStackChunk` 连续数据栈布局，是 Tachyon 整块读栈与 `legacy_tracing.c` 帧物化开销的物理基础。
  - [PY-07｜编译与虚拟机｜PEP 659 自适应特化、Tier 2 微操作与 Copy-and-Patch JIT](./07-adaptive-specializer-jit.md) — 字节码特化、去优化与 PEP 669 `DISABLE` 恢复特化的协同边界。
  - [PY-10｜语言机制与异步｜async/await、asyncio 事件循环与 Task/Future 调度](./10-coroutines-asyncio-loop.md) — 协程任务链与进程外 `--async-aware` 任务树重构原理。
  - [PY-13｜并发与并行｜GIL 演化、PEP 703 Free-Threading 与子解释器](./13-gil-free-threading-subinterp.md) — Tachyon `--mode gil` 诊断单锁争用及 `tracemalloc` 全局锁 `cpython#143057` 实案。
  - [PY-15｜并发与并行｜threading、multiprocessing、fork 死锁与共享内存 IPC](./15-threading-multiprocessing-fork.md) — 多线程死锁现场与 `faulthandler` / `dump` 联合排障。
  - [PY-18｜内存与回收｜内存分配器：pymalloc 三层池、mimalloc 切换与 RSS 留存](./18-pymalloc-mimalloc-arenas.md) — PEP 445 分配域、`tracemalloc` 钩子位置与 RSS 碎片诊断。
  - [PY-20｜生态、扩展与诊断｜C API、Stable ABI（abi3 / abi3t）、Buffer 协议与 Rust/C++ 扩展](./20-c-api-abi3-pyo3-extensions.md) — 原生扩展的帧指针传播与混合栈剖析契约。
  - [PY-21｜生态、扩展与诊断｜打包、Wheel 二进制生态、venv 与现代解析器（pip / uv）](./21-packaging-wheel-venv-uv.md) — 发行版构建选项、二进制 Wheel 标签与诊断工具链部署。
- **兄弟系列在线对照**：
  - [SRE-Observability](https://zyaochen.github.io/sre-observability/) — 生产级持续剖析（Continuous Profiling）、火焰图归因与可观测性成本治理。
  - [SRE-Debugging-Labs](https://zyaochen.github.io/sre-debugging-labs/) — 涵盖挂死、崩溃、内核与原生扩展取证的 18 组生产故障现场实录。
  - [SRE-Runtime](https://zyaochen.github.io/sre-runtime/) — Python 与多语言运行时的线上内存、GC 与线程尾延迟治理。
  - [Go 源码长卷](https://zyaochen.github.io/go-source-scroll/) — 对照 Go 运行时内建 `pprof` 信号采样、执行追踪（`runtime/trace`）与 CPython 进程外 Tachyon 路线的异同。

## 参考文献

[1] Mark Shannon. PEP 669 – Low Impact Monitoring for CPython (2022) [https://peps.python.org/pep-0669/](https://peps.python.org/pep-0669/)

[2] CPython Core Developers. CPython 3.15.3 `Python/instrumentation.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Python/instrumentation.c](https://github.com/python/cpython/blob/v3.15.3/Python/instrumentation.c)

[3] CPython Core Developers. CPython 3.15.3 `Python/legacy_tracing.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Python/legacy_tracing.c](https://github.com/python/cpython/blob/v3.15.3/Python/legacy_tracing.c)

[4] Python Documentation. `sys.monitoring` — Execution event monitoring (2026) [https://docs.python.org/3/library/sys.monitoring.html](https://docs.python.org/3/library/sys.monitoring.html)

[5] Python Documentation. What's New In Python 3.12: PEP 669 & Linux `perf` profiler support (2023) [https://docs.python.org/3/whatsnew/3.12.html](https://docs.python.org/3/whatsnew/3.12.html)

[6] Python Documentation. What's New In Python 3.14: PEP 768 remote debugging & `sys.monitoring` updates (2025) [https://docs.python.org/3/whatsnew/3.14.html](https://docs.python.org/3/whatsnew/3.14.html)

[7] Python Documentation. What's New In Python 3.15: PEP 799 Tachyon, PEP 831 frame pointers & per-code exception monitoring (2026) [https://docs.python.org/3/whatsnew/3.15.html](https://docs.python.org/3/whatsnew/3.15.html)

[8] Gabriele N. Tornetta (CPython). PR #146182: all-local PEP-669 events (2026) [https://github.com/python/cpython/issues/146182](https://github.com/python/cpython/issues/146182)

[9] Pablo Galindo Salgado, László Kiss Kollár. PEP 799 – A dedicated profiling package for organizing Python profiling tools (2025) [https://peps.python.org/pep-0799/](https://peps.python.org/pep-0799/)

[10] Python Documentation. `profiling.sampling` — Statistical profiler (2026) [https://docs.python.org/3/library/profiling.sampling.html](https://docs.python.org/3/library/profiling.sampling.html)

[11] Python Documentation. `profiling` — Python profilers (2026) [https://docs.python.org/3/library/profiling.html](https://docs.python.org/3/library/profiling.html)

[12] CPython Core Developers. CPython 3.15.3 `Include/internal/pycore_debug_offsets.h` (2026) [https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_debug_offsets.h](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_debug_offsets.h)

[13] CPython Core Developers. CPython 3.15.3 `Modules/_remote_debugging/frame_cache.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Modules/_remote_debugging/frame_cache.c](https://github.com/python/cpython/blob/v3.15.3/Modules/_remote_debugging/frame_cache.c)

[14] CPython Core Developers. CPython 3.15.3 `InternalDocs/profiling_binary_format.md` (2026) [https://github.com/python/cpython/blob/v3.15.3/InternalDocs/profiling_binary_format.md](https://github.com/python/cpython/blob/v3.15.3/InternalDocs/profiling_binary_format.md)

[15] Pablo Galindo Salgado (CPython). Issue #135953: Expose internal stack introspection APIs as a statistical runtime analysis tool (2025) [https://github.com/python/cpython/issues/135953](https://github.com/python/cpython/issues/135953)

[16] Pablo Galindo Salgado, Matt Wozniski, Ivona Stojanovic. PEP 768 – Safe external debugger interface for CPython (2025) [https://peps.python.org/pep-0768/](https://peps.python.org/pep-0768/)

[17] CPython Core Developers. CPython 3.15.3 `Python/remote_debugging.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Python/remote_debugging.c](https://github.com/python/cpython/blob/v3.15.3/Python/remote_debugging.c)

[18] Python Documentation. Remote debugging attachment protocol (2026) [https://docs.python.org/3/howto/remote_debugging.html](https://docs.python.org/3/howto/remote_debugging.html)

[19] Python Discourse. PEP 768 – Safe external debugger interface for CPython discussion (2024–2025) [https://discuss.python.org/t/pep-768-safe-external-debugger-interface-for-cpython/73969](https://discuss.python.org/t/pep-768-safe-external-debugger-interface-for-cpython/73969)

[20] Pablo Galindo Salgado, Ken Jin, Savannah Ostrowski, Diego Russo. PEP 831 – Frame Pointers Everywhere: Enabling System-Level Observability for Python (2026) [https://peps.python.org/pep-0831/](https://peps.python.org/pep-0831/)

[21] CPython Core Developers. CPython 3.15.3 `Python/perf_trampoline.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Python/perf_trampoline.c](https://github.com/python/cpython/blob/v3.15.3/Python/perf_trampoline.c)

[22] CPython Core Developers. CPython 3.15.3 `Python/perf_jit_trampoline.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Python/perf_jit_trampoline.c](https://github.com/python/cpython/blob/v3.15.3/Python/perf_jit_trampoline.c)

[23] Python Documentation. Python support for the `perf` map compatible profilers (2026) [https://docs.python.org/3/howto/perf_profiling.html](https://docs.python.org/3/howto/perf_profiling.html)

[24] CPython Core Developers. CPython 3.15.3 `Modules/faulthandler.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Modules/faulthandler.c](https://github.com/python/cpython/blob/v3.15.3/Modules/faulthandler.c)

[25] CPython Core Developers. CPython 3.15.3 `Python/tracemalloc.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Python/tracemalloc.c](https://github.com/python/cpython/blob/v3.15.3/Python/tracemalloc.c)

[26] Bloomberg. Memray: A memory profiler for Python (2026) [https://github.com/bloomberg/memray](https://github.com/bloomberg/memray)

[27] Ned Batchelder (CPython). Issue #107674: `sys.settrace` dramatic slowdown in 3.12 (2023) [https://github.com/python/cpython/issues/107674](https://github.com/python/cpython/issues/107674)

[28] Alexis Challande (Trail of Bits). Making PyPI's test suite 81% faster (2025) [https://blog.trailofbits.com/2025/05/01/making-pypis-test-suite-81-faster/](https://blog.trailofbits.com/2025/05/01/making-pypis-test-suite-81-faster/)

[29] Andrey Rahmatullin (`wRAR`, coverage.py). Issue #2172: `sysmon` is slower than `ctrace` on 3.14 for the Scrapy test suite (2026) [https://github.com/coveragepy/coveragepy/issues/2172](https://github.com/coveragepy/coveragepy/issues/2172)

[30] Richard van der Hoff (`richvdh`), Ben Frederickson (`py-spy`). Issue #390 & PR #391: Sometimes profiled program is left suspended (2021) [https://github.com/benfred/py-spy/issues/390](https://github.com/benfred/py-spy/issues/390)

---

上一篇：[PY-21｜生态、扩展与诊断｜打包、Wheel 二进制生态、venv 与现代解析器（pip / uv）](./21-packaging-wheel-venv-uv.md) · [目录](./README.md) · 下一篇：[PY-00｜索引｜Python 源码长卷：地图、篇目与阅读路径](./README.md)
