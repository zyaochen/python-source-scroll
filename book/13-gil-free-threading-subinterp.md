# PY-13｜并发与并行｜GIL 演化、PEP 703 Free-Threading 与子解释器

> **一句话**：CPython 3.15 没有用单一开关消灭 GIL，而是把单进程并发拆成三条各有成本边界的工程路径——默认 5 ms 抢占的经典单锁、`--disable-gil` 可选无锁运行时（PEP 703 / 779 / 803），以及按解释器拆分独立 GIL 的受控隔离模型（PEP 684 / 734）。
>
> 🎯 **这篇文档解决什么问题**：讲清 5 ms 条件变量 GIL 如何在 `Python/ceval_gil.c` 里制造 I/O 护航尾延迟，讲清 Free-Threading 拆锁后的 32 B 对象头、5%–10% 单线程税与未标注 C 扩展触发 STW 永久重开 GIL 的状态机，讲清子解释器如何借 `_PyXIData_t` 与 `memoryview` 实现低内存多核并行，并给出可复算的容量模型、三起真实公开事故复盘与 12 条上线检查项。
>
> 使用方式：适合排查 Python 多线程 P99 抖动、评估迁往 `python3.15t` 或 `InterpreterPoolExecutor`、以及为 C/Rust 扩展适配无 GIL 与多解释器接口的工程师。文中源码锚定 CPython 3.15.3，公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

- **结论 1（GIL 抢占与护航根因）**：CPython 3.2 至 3.15 默认 GIL 由 `Python/ceval_gil.c` 条件变量实现，默认切换间隔 `DEFAULT_INTERVAL = 5000` 微秒（5 ms）并开启 `FORCE_SWITCHING` 强制换手[[1]](https://github.com/python/cpython/blob/v3.15.3/Python/ceval_gil.c)[[2]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_gil.h)。它消除了早期 100-tick 版本的多核抢锁抖动[[3]](https://mail.python.org/pipermail/python-dev/2009-October/093321.html)[[4]](https://docs.python.org/3/whatsnew/3.2.html)，但 I/O 线程在系统调用返回后需在 `gil->cond` 后排过 5 ms 超时，同进程混入 CPU 线程时会把短请求 P99 推高至数十乃至上百毫秒。
- **结论 2（Free-Threading 进入 Phase II，但有明确成本）**：PEP 703 在 Python 3.13 作为实验构建落地（关闭自适应特化，单线程减速约 40%）[[6]](https://peps.python.org/pep-0703/)[[8]](https://docs.python.org/3/whatsnew/3.13.html)；Python 3.14 达成 PEP 779 准入门槛升级为官方支持（重开 PEP 659 特化后单线程税降至 5%–10%，`pyperformance` 几何平均内存增幅 15%–20%）[[9]](https://peps.python.org/pep-0779/)[[10]](https://docs.python.org/3/whatsnew/3.14.html)；Python 3.15 通过 PEP 803 引入无 GIL 稳定 ABI `abi3t` 并在官方 macOS 安装包默认附带安装，但尚未切换为唯一默认构建[[11]](https://docs.python.org/3/whatsnew/3.15.html)[[12]](https://peps.python.org/pep-0803/)。
- **结论 3（对象头翻倍与静默回退是头号隐性坑）**：LP64 平台启用 `Py_GIL_DISABLED` 后，`Include/object.h` 中的 `PyObject` 头部从 16 B 扩至 32 B，1,000 万个对象仅头部多占 152.59 MiB[[15]](https://github.com/python/cpython/blob/v3.15.3/Include/object.h)。一旦导入任何未声明 `Py_MOD_GIL_NOT_USED` 的 C 扩展，`Python/import.c` 会触发全进程 Stop-The-World 并将 `gil->enabled` 写为 `INT_MAX`，在进程余生永久重开 GIL——服务失去多核并行，却继续支付 5%–10% CPU 与 15%–20% 内存开销[[16]](https://github.com/python/cpython/blob/v3.15.3/Python/import.c)。
- **结论 4（子解释器补齐进程内隔离路线）**：PEP 684 在 Python 3.12 为每个 `PyInterpreterState` 拆出独立 `_gil`[[19]](https://peps.python.org/pep-0684/)，PEP 734 在 Python 3.14 交付标准库 `concurrent.interpreters` 与 `InterpreterPoolExecutor`[[20]](https://peps.python.org/pep-0734/)[[21]](https://docs.python.org/3/library/concurrent.interpreters.html)。子解释器默认隔离可变对象，仅经 `_PyXIData_t` 交换不可变原语与 `memoryview` 零拷贝缓冲[[22]](https://github.com/python/cpython/blob/v3.15.3/Python/crossinterp.c)，16 路共享 256 MiB 只读表时可比 `spawn` 多进程节省 82.7% 内存，但要求扩展声明多解释器支持且无进程级崩溃隔离。
- **结论 5（拆掉 GIL 只是多核扩展的起点）**：`numpy/numpy#30494` 表明，去掉 GIL 后过去被遮蔽的 `tracemalloc` 全局锁、分派缓存读写锁、全局 `PyCapsule` 原子计数乒乓与系统 `malloc` 争用会逐层浮出[[26]](https://github.com/numpy/numpy/issues/30494)[[27]](https://github.com/python/cpython/issues/143057)[[28]](https://github.com/python/cpython/issues/144914)。迁往无 GIL 或子解释器前，需把 `sys._is_gil_enabled()` 断言与真实多核采样纳入准入。

本篇沿全书四维展开：结构维度拆解 `_gil_runtime_state`、LP64 下 16 B 与 32 B 对象头、`PyInterpreterConfig` 与 `_PyXIData_t` 隔离边界；时序维度追踪 5 ms 抢占握手、I/O 护航排队与 `gil->enabled` 向 `INT_MAX` 的不可逆流转；成本维度量化单 GIL 吞吐上限、Amdahl 多核净加速与 8/16 路 RSS 差额；演进维度串联 100-tick 到 PEP 703/779/803 与 PEP 684/734/788 的替换链，并以三起公开事故与一组混合算例收口到 12 条 Runbook。

![CPython 并发从全局锁走向无锁与隔离的三代演进](assets/13-gil-free-threading-subinterp/fig-01.svg)

| 章节 | 回答的线上问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | 宿主机多核很闲，为何线程化服务 P99 跳到几十毫秒 | `DEFAULT_INTERVAL = 5000` µs 抢占、`FORCE_SWITCHING` 与 I/O 护航 | `profiling.sampling --mode gil`、`sys.getswitchinterval()` |
| 第 2 章 | 切上 `python3.15t` 要付多少 CPU/内存税，为何有时更慢 | `Py_GIL_DISABLED` 32 B 头、PEP 779 成本门槛与 `INT_MAX` 回退 | `sys._is_gil_enabled()`、`-W error::RuntimeWarning` |
| 第 3 章 | 不做全堆并发改造，如何在单进程跑多核又省内存 | PEP 684 独立 `_gil`、PEP 734 执行器、`_PyXIData_t` 与 PEP 788 | `concurrent.interpreters.is_shareable()`、`nm` |
| 第 4 章 | 四类并发模型各适合哪类服务与流量形态 | 16 路 RSS 算例、Amdahl 加速表与四步选型决策树 | `calc/13.py` 算例、阶梯线程池压测 |
| 第 5 章 | 真实团队在 GIL、无 GIL 与子解释器上踩过哪些坑 | SoundCloud 日志持锁、NumPy `#30494` 三层争用、`pybind11#1975` 死锁 | `samply` / `perf`、`gdb` |
| 第 6 章 | 上线前与故障时怎样用量化阈值守住并发稳定性 | 12 条覆盖 GIL 占比、回退拦截、内存预算、ABI 与回滚的检查项 | `PYTHON_GIL=1`、`-X gil=0`、CI 准入脚本 |

---

## 第 1 章 · GIL 的前世今生与 5 ms 抢占内核

### 1.1 历史成因：一把全局锁背后的引用计数与 C 扩展契约

CPython 在 1990 年代初单核主导时期引入全局解释器锁（GIL），源于即时引用计数与 C 扩展生态的双重约束。CPython 中每次变量绑定、传参和容器入栈都伴随 `Py_INCREF` 与 `Py_DECREF`；若无锁保护，多线程并发改写 `ob_refcnt` 会导致对象提前释放（段错误）或计数泄漏。若早期为每个对象加细粒度锁，则面临三重难题：单线程每步增减计数付出高昂原子开销（1999 年 Greg Stein 的无 GIL 补丁令单线程减速近一倍）、嵌套容器加锁极易死锁，且存量 C 扩展普遍默认持有 GIL 即可安全读写模块全局状态。

由此确立了三十余年的运行时契约：同一解释器内任一时刻至多一个 OS 线程执行 Python 字节码或受保护的 C API；遇到阻塞 I/O 或纯 C 重计算时，由扩展显式释放 GIL，把其余核心让给其他线程。

### 1.2 从 100-tick 到 5 ms 条件变量：Python 3.2 新 GIL 源码拆解

Python 3.1 及更早版本的经典 GIL 每执行 100 次字节码 tick（`sys.getcheckinterval()`）释放并立即重抢底层二值信号量。在多核机器上，100 条指令耗时极不均匀，且刚放锁的线程因缓存温热常被 OS 立刻调度抢回锁，导致异核等待线程反复被内核唤醒又撞锁休眠，CPU 密集多线程甚至比单线程慢约两倍。

2009 年 Antoine Pitrou 提出重写方案[[3]](https://mail.python.org/pipermail/python-dev/2009-October/093321.html)，随 Python 3.2 合入主线[[4]](https://docs.python.org/3/whatsnew/3.2.html)：废弃 tick 计数，改用绝对时间超时条件变量、按需置位请求与 `FORCE_SWITCHING` 强制换手。CPython 3.15.3 将其核心数据结构保留在 `Include/internal/pycore_gil.h` 与 `Python/ceval_gil.c` 中[[1]](https://github.com/python/cpython/blob/v3.15.3/Python/ceval_gil.c)[[2]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_gil.h)：

```c
// Include/internal/pycore_gil.h (CPython 3.15.3)
#define FORCE_SWITCHING

struct _gil_runtime_state {
#ifdef Py_GIL_DISABLED
    int enabled;                  // 0=禁用; 1..k=临时开启计数; INT_MAX=永久开启
#endif
    unsigned long interval;       // 切换间隔，单位微秒（默认 DEFAULT_INTERVAL = 5000）
    PyThreadState* last_holder;   // 上一次持有 GIL 的线程状态指针
    int locked;                   // -1=未初始化, 0=空闲, 1=已持有（原子读）
    unsigned long switch_number;  // 累计换手次数，检测超时期间是否已有切换
    PyCOND_T cond;                // 等待 GIL 释放的条件变量
    PyMUTEX_T mutex;              // 保护上述状态字段的短持互斥锁
#ifdef FORCE_SWITCHING
    PyCOND_T switch_cond;         // 强制换手条件变量：确保另一线程先拿到锁
    PyMUTEX_T switch_mutex;
#endif
};
```

![5 ms 超时抢占与强制换手防止单线程独占 GIL](assets/13-gil-free-threading-subinterp/fig-02.svg)

对照 `Python/ceval_gil.c` 源码，一次 GIL 换手分为五步[[1]](https://github.com/python/cpython/blob/v3.15.3/Python/ceval_gil.c)：

1. **等待线程限时休眠（`take_gil()`）**：Thread B 锁住短持锁 `gil->mutex` 并将 `tstate->gil_requested` 置 1。只要 `gil->locked` 非零，记录 `saved_switchnum = gil->switch_number` 后调用 `COND_TIMED_WAIT(gil->cond, gil->mutex, interval, timed_out)` 休眠最长 5000 µs（5 ms）。单线程无竞争时不触发任何换手逻辑。
2. **超时置位请求位**：满 5000 µs 醒来后，若 `gil->locked` 仍为 1 且 `gil->switch_number == saved_switchnum`，Thread B 读取 `holder_tstate = gil->last_holder`，以原子按位或置位 `holder_tstate->eval_breaker` 中的 `_PY_GIL_DROP_REQUEST_BIT`（`1U << 0`，定义于 `Include/internal/pycore_ceval.h`）。
3. **安全点轮询 `eval_breaker`**：CPython 3.15.3 在 `Python/bytecodes.c` 的控制流回边与调用点（`JUMP_BACKWARD`、`CALL`、`RESUME`）嵌入 `_CHECK_PERIODIC` / `_CHECK_PERIODIC_AT_END` 微操作，调用 `Python/ceval_macros.h` 中的 `check_periodics(tstate)` 检查 `tstate->eval_breaker & _PY_EVAL_EVENTS_MASK`，命中后进入 `_Py_HandlePending(tstate)`。
4. **放锁与 `FORCE_SWITCHING` 强制让渡（`drop_gil()`）**：`_Py_HandlePending()` 依次调用 `_PyThreadState_Detach(tstate)` 与 `_PyThreadState_Attach(tstate)`。`drop_gil()` 先置 `gil->locked = 0`、清 `tstate->holds_gil` 并 `COND_SIGNAL(gil->cond)`；随后因 `FORCE_SWITCHING` 开启且 `_PY_GIL_DROP_REQUEST_BIT` 置位，Thread A 锁住 `gil->switch_mutex`，若 `gil->last_holder == tstate` 仍成立，则在 `gil->switch_cond` 上主动等待，避免自己在同核立即抢回 GIL。
5. **接管与放行**：Thread B 在 `take_gil()` 中锁住 `gil->switch_mutex`，置 `gil->locked = 1`，更新 `gil->last_holder = tstate` 并递增 `gil->switch_number`，随即 `COND_SIGNAL(gil->switch_cond)` 放行 Thread A 进入下一轮排队。

需要明确边界：5 ms 属于协作请求阈值，只有持锁线程回到字节码安全点执行 `_CHECK_PERIODIC` 才会响应。若某条 C 扩展函数长时间持有 GIL 而不回调解释器（如未放锁的压缩、正则或 JSON 解析），其余全部线程都会在 `gil->cond` 上阻塞直至该 C 函数返回。

### 1.3 I/O 放锁契约与护航效应的定量剖析

`Include/ceval.h` 提供了一对标准放锁宏供 C 扩展与标准库在阻塞系统调用或纯 C 计算前后释放 GIL：

```c
// Include/ceval.h (CPython 3.15.3)
#define Py_BEGIN_ALLOW_THREADS { \
                        PyThreadState *_save; \
                        _save = PyEval_SaveThread();
#define Py_END_ALLOW_THREADS    PyEval_RestoreThread(_save); \
                        }
```

`PyEval_SaveThread()` 与 `PyEval_RestoreThread()` 分别委托 `Python/pystate.c` 的 `_PyThreadState_Detach()` 和 `_PyThreadState_Attach()` 完成放锁与重取[[1]](https://github.com/python/cpython/blob/v3.15.3/Python/ceval_gil.c)。标准库 `socket.recv()`、`time.sleep()`、`os.read()` 与 NumPy 核心算子均依赖此契约。

恰恰是"I/O 主动放锁 + 5 ms 超时抢占"的叠加，在混合负载进程中制造了护航效应（Convoy Effect）：

![I/O 线程唤醒撞上 CPU 线程引发护航延迟](assets/13-gil-free-threading-subinterp/fig-03.svg)

当 I/O 线程调用 `recv()` 释放 GIL 后，处于就绪态的 CPU 线程会在微秒级接管 GIL。即便下游 RPC 回包在 0.2 ms 内抵达内核并唤醒 I/O 线程，该线程在 `Py_END_ALLOW_THREADS` 中仍会撞上 `gil->locked == 1`，继而陷入无优先级的 `gil->cond` 等待队列，至少耗尽一轮 5 ms 超时才能请求换手。若后台存在 $`k`$ 个轮转抢锁的 CPU 线程，I/O 线程单次重获 GIL 的最坏排队时间为 $`W_{\text{round,max}} = k \cdot \Delta t`$；若单次请求在读包、查缓存、写回包间经历 $`m`$ 次重入，最坏纯 GIL 排队延迟放大至：

$$
W_{\text{req,max}}(m, k, \Delta t) = m \cdot k \cdot \Delta t
$$

按 `calc/13.py` 复算不同 `switchinterval` 与 CPU 线程数下的最坏排队上界：

| `sys.getswitchinterval()` | $`k = 1`$ 单轮 | $`k = 2`$ 单轮 | $`k = 4`$ 单轮 | $`k = 8`$ 单轮 | $`k = 8, m = 3`$ 累积 |
|---|---|---|---|---|---|
| 0.5 ms | 0.5 ms | 1.0 ms | 2.0 ms | 4.0 ms | 12.0 ms |
| 1.0 ms | 1.0 ms | 2.0 ms | 4.0 ms | 8.0 ms | 24.0 ms |
| 5.0 ms（默认） | 5.0 ms | 10.0 ms | 20.0 ms | 40.0 ms | 120.0 ms |
| 50.0 ms | 50.0 ms | 100.0 ms | 200.0 ms | 400.0 ms | 1,200.0 ms |

与此同时，单把 GIL 为整进程划出了与宿主机核数无关的吞吐天花板：若每请求平均持锁执行 Python 代码 $`t_{\text{gil}}`$ 毫秒，单解释器极限吞吐恒为：

$$
\text{QPS}_{\max} = \frac{1000}{t_{\text{gil}}\,(\text{ms})}
$$

`calc/13.py` 给出典型值对照：$`t_{\text{gil}} = 0.2\,\text{ms}`$ 时上限 5,000.0 req/s；0.5 ms 时降至 2,000.0 req/s；0.6 ms 时为 1,666.7 req/s；0.8 ms 时跌至 1,250.0 req/s；达到 2.0 ms 时仅剩 500.0 req/s。

### 1.4 调小 `sys.setswitchinterval()` 的失效边界

面对混合负载尾延迟，直接调小 `sys.setswitchinterval()`[[5]](https://docs.python.org/3/library/sys.html) 往往治标不治本，存在三条边界：

- **切换开销反噬**：将间隔压低至 0.5 ms 以下会把条件变量唤醒、`switch_cond` 握手与跨核缓存失效放大 10 倍，常伴随整体吞吐下降 10%–25%。
- **无法打断持锁 C 扩展**：若阻塞源是不放锁的长耗时 C 调用，缩短 `interval` 不会改变其不可抢占的事实。
- **在无 GIL 构建下静默失效**：在 `python3.14t` / `python3.15t` 中，`sys.setswitchinterval()` 仍可正常调用而不抛错，但 `take_gil()` 在 `gil->enabled == 0` 时直接返回[[1]](https://github.com/python/cpython/blob/v3.15.3/Python/ceval_gil.c)，该参数不再起任何作用。

---

## 第 2 章 · PEP 703 Free-Threading：可选无 GIL 的架构、代价与回退陷阱

### 2.1 三阶段路线图：Python 3.13 → 3.14 → 3.15 演进坐标

2023 年 Meta 工程师 Sam Gross 提交 PEP 703[[6]](https://peps.python.org/pep-0703/)，同年 10 月 Python 指导委员会正式接受该提案并确立三阶段渐进策略，确保不重演 Python 2 到 3 的生态分裂[[7]](https://discuss.python.org/t/pep-703-making-the-global-interpreter-lock-optional-in-cpython-acceptance/37075)：

| 阶段 | 版本 | 定位 | 核心架构变化 | 单线程与内存实测口径 |
|---|---|---|---|---|
| Phase I | Python 3.13（2024-10） | 实验特性（`--disable-gil`、`python3.13t`）[[8]](https://docs.python.org/3/whatsnew/3.13.html) | 偏向引用计数、临界区、mimalloc 初版落地；关闭 PEP 659 特化 | `pyperformance` 单线程显著减速（约 40% 量级），仅作适配验证 |
| Phase II | Python 3.14（2025-10） | 官方支持、默认可选（PEP 779 通过）[[9]](https://peps.python.org/pep-0779/)[[10]](https://docs.python.org/3/whatsnew/3.14.html) | 补齐 PEP 703 C API、重开 PEP 659 自适应特化、延迟引用计数、默认线程安全告警与上下文继承 | 单线程开销收窄至 5%–10%（PEP 779 评测 Linux/Windows 约 10%、macOS 约 3%）；内存几何平均增幅 15%–20%[[9]](https://peps.python.org/pep-0779/)[[10]](https://docs.python.org/3/whatsnew/3.14.html) |
| Phase II 深化 | Python 3.15（2026-10） | 生态与 ABI 收口[[11]](https://docs.python.org/3/whatsnew/3.15.html) | PEP 803 引入无 GIL 稳定 ABI `abi3t`；无 GIL 原生 raw 分配器切至 mimalloc（`cpython#144914`）；macOS 官方包默认附带安装[[11]](https://docs.python.org/3/whatsnew/3.15.html)[[12]](https://peps.python.org/pep-0803/)[[28]](https://github.com/python/cpython/issues/144914) | 解除按小版本重编 `cp315t` wheel 的分发痛点，压降多核分配争用 |
| Phase III | 未定版本 | 切换为默认或唯一构建 | 依赖单线程税、内存税、JIT 协同与 PyPI 核心生态就绪[[7]](https://discuss.python.org/t/pep-703-making-the-global-interpreter-lock-optional-in-cpython-acceptance/37075) | 截至 2026 年 12 月尚无切换时间表 |

一项关键约束需提前知晓：截至 Python 3.14 / 3.15，Free-Threaded 构建尚未支持实验性 Copy-and-Patch JIT（PEP 744）[[10]](https://docs.python.org/3/whatsnew/3.14.html)。追求单线程 JIT 提速的负载仍停留在标准构建，追求跨核共享堆并行的服务才适合转向 `python3.15t`。

### 2.2 拆锁的结构代价：`PyObject` 头部从 16 B 扩至 32 B

Free-Threading 带来 15%–20% 内存增幅的物理根源刻在 `Include/object.h` 的对象头定义中[[15]](https://github.com/python/cpython/blob/v3.15.3/Include/object.h)。对比 64 位 LP64 平台在标准构建与 `Py_GIL_DISABLED` 构建下的 `struct _object`：

```c
// Include/object.h (CPython 3.15.3, LP64)
#elif !defined(Py_GIL_DISABLED)
struct _object {
    union {
        int64_t ob_refcnt_full;   // 8 B (含 ob_refcnt 4 B + ob_overflow 2 B + ob_flags 2 B)
    };
    PyTypeObject *ob_type;        // 8 B
};                                // 合计: 16 B

#else  /* Py_GIL_DISABLED */
struct _object {
    uintptr_t  ob_tid;            // 8 B: 归属线程 ID（0 表示永生或已合并）
    uint16_t   ob_flags;          // 2 B: 延迟计数/永生等标志位
    PyMutex    ob_mutex;          // 1 B: 每对象轻量级互斥锁 (uint8_t _bits)
    uint8_t    ob_gc_bits;        // 1 B: GC 追踪状态位
    uint32_t   ob_ref_local;      // 4 B: 归属线程非原子本地引用计数
    Py_ssize_t ob_ref_shared;     // 8 B: 跨线程原子共享引用计数 + 2 位状态
    PyTypeObject *ob_type;        // 8 B: 类型指针
};                                // 合计: 32 B (+16 B, +100%)
#endif
```

新增的 16 B 字段精准对应无 GIL 运行时的并发基石（四根支柱的完整实现见 [PY-14](./14-brc-qsbr-critical-sections.md)）：

1. **`ob_tid`（8 B）+ `ob_ref_local`（4 B）+ `ob_ref_shared`（8 B）**：实现偏向引用计数（Biased Reference Counting）。对象仅被创建线程访问时对 `ob_ref_local` 做普通非原子增减，避开跨核原子总线锁；其他线程访问时才对 `ob_ref_shared` 执行原子操作。
2. **`ob_mutex`（1 B，见 `Include/cpython/pylock.h`）**：实现细粒度每对象临界区（Python Critical Sections），保护 `list`、`dict` 等内建容器的并发修改，并在嵌套回调 Python 代码时通过线程栈自动挂起释放以防死锁。
3. **`ob_gc_bits`（1 B）+ `ob_flags`（2 B）**：配合延迟引用计数（Deferred Reference Counting）与 QSBR 延迟回收机制，让热点全局只读对象与容器无锁读路径无需高频争抢锁与缓存行。

![无 GIL 构建使对象头从 16 B 翻倍至 32 B](assets/13-gil-free-threading-subinterp/fig-04.svg)

通过 `calc/13.py` 复算这 16 B 的堆内存效应：1,000 万个对象仅头部增量即达 $`10^7 \times 16\,\text{B} = 152.59\,\text{MiB}`$；对 24 B 的 `PyFloatObject` 而言，对象体积涨至 40 B（+66.7%），1,000 万个 `float` 从 228.88 MiB 增至 381.47 MiB；对平均 96 B 对象的业务混合堆，头部增量占比 $`16 / 96 = 16.67\%`$，与 PEP 779 报告的 15%–20% 实测增幅高度吻合[[9]](https://peps.python.org/pep-0779/)。

### 2.3 `gil->enabled` 状态机与未标注扩展的永久回退陷阱

C 扩展在 `python3.15t` 下保持无 GIL 运行，需通过 `Include/moduleobject.h` 提供的机制显式宣告线程安全[[14]](https://docs.python.org/3/howto/free-threading-extensions.html)：

- **多阶段初始化（PEP 489）**：在 `PyModuleDef_Slot` 加入 `{Py_mod_gil, Py_MOD_GIL_NOT_USED}`（`Py_MOD_GIL_USED = (void *)0`、`Py_MOD_GIL_NOT_USED = (void *)1`）。
- **单阶段初始化（`PyInit_*`）**：创建模块后调用 `PyUnstable_Module_SetGIL(mod, Py_MOD_GIL_NOT_USED)`。
- **主流绑定工具**：Cython 使用 `# cython: freethreading_compatible=True`，`pybind11` 使用 `py::mod_gil_not_used()`，PyO3 使用 `#[pymodule(gil_used = false)]`[[17]](https://py-free-threading.github.io/)。

当进程导入 C 扩展时，`Python/import.c`（第 1660–1706 行）与 `Python/ceval_gil.c`（第 1080–1192 行）协同执行三态转换[[1]](https://github.com/python/cpython/blob/v3.15.3/Python/ceval_gil.c)[[16]](https://github.com/python/cpython/blob/v3.15.3/Python/import.c)：

![未声明无锁扩展会触发 STW 并永久重开 GIL](assets/13-gil-free-threading-subinterp/fig-05.svg)

1. **临时开启（`_PyEval_EnableGILTransient()`）**：若未通过 `-X gil=0` / `PYTHON_GIL=0` 或 `-X gil=1` 锁死配置（`config->enable_gil == _PyConfig_GIL_DEFAULT`），加载扩展前当 `gil->enabled == 0` 时，CPython 先分离当前线程，调用 `_PyEval_StopTheWorldAll(&_PyRuntime)` 暂停全进程全部解释器线程，将 `gil->enabled` 置 1 后恢复世界并由当前线程持 GIL 执行模块初始化。
2. **核验声明（`_PyImport_CheckGILForModule()`）**：若模块 `md_requires_gil` 为假（已声明 `Py_MOD_GIL_NOT_USED`），调用 `_PyEval_DisableGIL()` 将计数减 1，归零时 `drop_gil_impl()` 唤醒等待线程恢复无锁并行；若未声明，则进入 `_PyImport_EnableGILAndWarn()`，调用 `_PyEval_EnableGILPermanent()` 将 `gil->enabled` 写为 `INT_MAX`，并发出 `RuntimeWarning`：

```text
RuntimeWarning: The global interpreter lock (GIL) has been enabled to load
module '<name>', which has not declared that it can run safely without the
GIL. To override this behavior and keep the GIL disabled (at your own risk),
run with PYTHON_GIL=0 or -Xgil=0.
```

由于 `_PyEval_DisableGIL()` 首行即检查 `if (enabled == INT_MAX) return 0;`，该回退在进程余生完全不可逆。依赖树中只要混入一个漏标的冷门 C 扩展，哪怕仅在懒加载路径触发一次导入，整个 `python3.15t` 进程便会永久退回单锁；而日志配置若静默吞掉 `RuntimeWarning`，故障就会演变为"多核吃不满却白交 CPU 与内存税"的隐蔽降级。逃生选项 `PYTHON_GIL=0` / `-X gil=0` 会把 `config->enable_gil` 置为 `_PyConfig_GIL_DISABLE` 跳过整个回退逻辑，仅适用于审计确认无共享全局态的受控验证，切勿对未知第三方扩展直接放行。

### 2.4 语义变化、`abi3t` 与 Amdahl 净加速边界

落地 Free-Threading 还涉及三项关键变化：

1. **线程上下文默认行为调整**：Python 3.14 起，无 GIL 构建默认将 `sys.flags.context_aware_warnings`（`-X context_aware_warnings`）与 `sys.flags.thread_inherit_context` 设为 `1`（标准构建默认 `0`），使 `warnings.catch_warnings()` 与新启线程的 `contextvars.Context`（含 `decimal` 上下文）天然隔离于跨线程竞争[[10]](https://docs.python.org/3/whatsnew/3.14.html)[[13]](https://docs.python.org/3/howto/free-threading-python.html)。
2. **PEP 803 `abi3t` 统一分发**：Python 3.13/3.14 的无 GIL 构建因暴露对象头变化而无法兼容旧 `abi3`，迫使生态按小版本单独发 `cp313t` / `cp314t` wheel。Python 3.15 通过 PEP 803 定义无 GIL 稳定 ABI `abi3t`（宏 `Py_TARGET_ABI3T` 将 `PyObject` 彻底不透明化，结合 PEP 697 负 `basicsize` 与 PEP 793 `PyModExport_*`），允许 `meson-python`、`scikit-build-core` 与 `Maturin` 编译跨未来版本复用的 `abi3.abi3t` 二进制包[[11]](https://docs.python.org/3/whatsnew/3.15.html)[[12]](https://peps.python.org/pep-0803/)。
3. **Amdahl 净加速边界**：设单线程税为 $`s_{\text{tax}}`$（3.14t/3.15t 取 8%，3.13t 实验版取 40%），去锁后残余串行争用比例为 $`f_s`$，则 $`N`$ 核相对标准 GIL 单进程的净加速比为：

$$
S(N) = \frac{1}{(1 + s_{\text{tax}})\left(f_s + \frac{1 - f_s}{N}\right)}
$$

按 `calc/13.py` 复算不同配置下的净加速比（标准 GIL 单进程为 1.00x）：

| 场景口径（`calc/13.py`） | 1 核 | 2 核 | 4 核 | 8 核 | 16 核 | 32 核 |
|---|---|---|---|---|---|---|
| 3.14t / 3.15t 洁净并行（$`s_{\text{tax}}=8\%, f_s=2\%`$） | 0.93x | 1.82x | 3.49x | 6.50x | 11.40x | 18.29x |
| 3.14t / 3.15t 含 10% 隐蔽锁争用（$`s_{\text{tax}}=8\%, f_s=10\%`$） | 0.93x | 1.68x | 2.85x | 4.36x | 5.93x | 7.23x |
| 3.13t 实验版无特化（$`s_{\text{tax}}=40\%, f_s=2\%`$） | 0.71x | 1.40x | 2.70x | 5.01x | 8.79x | 14.11x |
| 3.15t 遭遇静默回退重开 GIL（$`s_{\text{tax}}=8\%, f_s=100\%`$） | 0.93x | 0.93x | 0.93x | 0.93x | 0.93x | 0.93x |

结论十分清晰：1 vCPU 容器切 `3.15t` 必然净亏；去锁后若残留 10% 隐蔽争用，32 核也被压在 7.23x；静默回退更会让所有核数一致退化为 0.93x。

---

## 第 3 章 · PEP 684 与 PEP 734：子解释器独立 GIL 与受控共享模型

### 3.1 为什么还需要子解释器：进程隔离与线程轻量的中间解

对于包含大量遗留可变全局状态、尚未完成全堆线程安全审计的大型 Python 代码库，直接切入共享内存的 Free-Threading 风险过高；而 `multiprocessing` 为每个进程独立复制对象图与只读模型，内存开销沉重。子解释器（Subinterpreters）提供了折中路线：在单个 OS 进程内并存多个隔离的解释器实例，彼此默认不共享可变对象，遵循类似 CSP / Actor 的消息传递模型[[20]](https://peps.python.org/pep-0734/)。

该路线依靠三份连续 PEP 才真正成熟：Python 3.12 的 PEP 683（永生对象）消除静态与小整数对象的跨解释器计数写冲突[[18]](https://peps.python.org/pep-0683/)；同期 PEP 684 将分配器、类型缓存与 GIL 本身下沉至各自的 `PyInterpreterState`，实现每解释器独立 GIL[[19]](https://peps.python.org/pep-0684/)；Python 3.14 的 PEP 734 正式交付标准库 `concurrent.interpreters` 与 `InterpreterPoolExecutor`[[20]](https://peps.python.org/pep-0734/)[[21]](https://docs.python.org/3/library/concurrent.interpreters.html)。

### 3.2 `PyInterpreterConfig` 与独立 `_gil` 源码剖析

在 CPython 3.15.3 中，`PyInterpreterState`（`Include/internal/pycore_interp_structs.h`）内嵌独立的 `struct _gil_runtime_state _gil`，并通过 `ceval.gil` 指针与 `ceval.own_gil` 标志控制是否独享锁[[1]](https://github.com/python/cpython/blob/v3.15.3/Python/ceval_gil.c)。C API 创建子解释器时使用 `Include/cpython/pylifecycle.h` 的 `PyInterpreterConfig` 指定隔离级别：

```c
// Include/cpython/pylifecycle.h (CPython 3.15.3)
#define PyInterpreterConfig_DEFAULT_GIL (0)
#define PyInterpreterConfig_SHARED_GIL  (1)
#define PyInterpreterConfig_OWN_GIL     (2)

typedef struct {
    int use_main_obmalloc;              // 0=独立小对象分配器, 1=共享主解释器分配器
    int allow_fork;                     // 是否允许 os.fork()
    int allow_exec;                     // 是否允许 exec
    int allow_threads;                  // 是否允许启动线程
    int allow_daemon_threads;           // 是否允许守护线程
    int check_multi_interp_extensions;  // 1=强制校验扩展多解释器声明
    int gil;                            // DEFAULT_GIL / SHARED_GIL / OWN_GIL
} PyInterpreterConfig;
```

标准库 `concurrent.interpreters.create()` 底层（`Modules/_interpretersmodule.c`）默认加载 `"isolated"` 预设（`_PyInterpreterConfig_INIT`）：关闭 `use_main_obmalloc`、`allow_fork`、`allow_exec`、`allow_daemon_threads`，开启 `check_multi_interp_extensions = 1`，并设 `.gil = PyInterpreterConfig_OWN_GIL`。进入 `Python/ceval_gil.c` 的 `_PyEval_InitGIL(tstate, own_gil)` 后，当 `own_gil == 1` 时调用 `init_own_gil()` 初始化专属 `_gil`，让多个子解释器在各自 OS 线程上真正并行跑满多核；而旧式 `_PyInterpreterConfig_LEGACY_INIT` 仍指向主解释器共享锁。另需注意，在 `Py_GIL_DISABLED` 构建中 `Include/cpython/pylifecycle.h` 强制将 `check_multi_interp_extensions` 置 1（`gh-117649`），拒绝在子解释器加载单阶段初始化旧扩展。

### 3.3 `_PyXIData_t` 跨解释器数据通道与 `InterpreterPoolExecutor`

子解释器各自独享 `sys.modules`、`builtins` 与堆对象图，跨解释器交换数据统一经由 `Python/crossinterp.c` 与 `Include/internal/pycore_crossinterp.h` 的 `_PyXIData_t` 协议完成[[22]](https://github.com/python/cpython/blob/v3.15.3/Python/crossinterp.c)：

![子解释器隔离独立状态并仅经由 XIData 共享数据](assets/13-gil-free-threading-subinterp/fig-06.svg)

`_PyXIData_t` 是脱离单个解释器生命周期的中立句柄，包含 `void *data`（安全载荷指针）、`PyObject *obj`（若绑定原对象则由源解释器保活引用）、`int64_t interpid`（永不复用的源解释器 ID）、`new_object`（目标解释器重建工厂）与 `free`（归还源解释器清理函数）。核查 `Python/crossinterp_data_lookup.h` 的 `_register_builtins_for_crossinterpreter_data()` 与 `Modules/_interpretersmodule.c` 第 314 行，CPython 3.15.3 原生直接支持跨解释器共享（`concurrent.interpreters.is_shareable()` 返回 `True`）的类型包括：

- **7 类内建基础不可变类型**：`NoneType`、`int`、`bytes`、`str`、`bool`、`float`，以及仅含可共享元素的 `tuple`。
- **零拷贝缓冲与通道**：`memoryview`（经 `_pybuffer_shared` 注册）与 `concurrent.interpreters.Queue`。借 `memoryview`，主解释器可将数百 MiB 的只读查找表或数组缓冲零拷贝分发给全部子解释器并发只读计算。
- **回退机制（`_PyXIDATA_FULL_FALLBACK`）**：在 `Interpreter.call()` 与 `InterpreterPoolExecutor.submit()` 中，不在直接共享表的无状态函数会经代码对象重建通道传递，一般 Python 对象（如 `dict`、`dataclass`）自动回退 `pickle` 序列化并借 `memoryview` 搬运字节流；若在严格共享路径（如 `Queue.put()`）传入不可共享对象，则抛出 `NotShareableError`[[21]](https://docs.python.org/3/library/concurrent.interpreters.html)[[22]](https://github.com/python/cpython/blob/v3.15.3/Python/crossinterp.c)。

从 `Lib/concurrent/futures/interpreter.py` 可见，`InterpreterPoolExecutor` 直接继承自 `ThreadPoolExecutor`：每个工作线程初始化时创建专属子解释器与结果队列，提交的任务在该线程绑定的独立 GIL 上运行，异常包装为 `ExecutionFailed` 或经队列回传。业务迁移往往只需替换执行器类名，并把共享入参整理为可共享原语或 `memoryview`。

### 3.4 多解释器扩展门禁与 PEP 788 终结期保护

子解释器落地有三条硬边界需要提前核查：

1. **扩展多解释器声明**：子解释器强制检验 `Include/moduleobject.h` 的 `Py_mod_multiple_interpreters` 槽位——仅声明为 `Py_MOD_PER_INTERPRETER_GIL_SUPPORTED`（`2`）的扩展才允许加载进独立 GIL 子解释器；`0`（`NOT_SUPPORTED`）或未声明会直接抛出 `ImportError`。标准库扩展已全部支持，但 PyPI 第三方生态仍在推进中[[10]](https://docs.python.org/3/whatsnew/3.14.html)。
2. **`PyGILState_Ensure` 历史隐患与 PEP 788**：老旧 C 扩展常在外部原生线程回调中调用 `PyGILState_Ensure()` / `PyGILState_Release()`，而该 API 隐含单主解释器假设，在子解释器环境下极易锁错 GIL 死锁或在解释器销毁期挂死崩溃[[23]](https://peps.python.org/pep-0788/)[[30]](https://modwsgi.readthedocs.io/en/master/user-guides/application-issues.html)。Python 3.15 通过 PEP 788 正式引入 `PyInterpreterGuard`（阻止析构）、`PyInterpreterView`（线程安全查找）与 `PyThreadState_Ensure()` / `PyThreadState_Release()`，同时将整个 `PyGILState` 家族软弃用（soft deprecated）[[11]](https://docs.python.org/3/whatsnew/3.15.html)[[23]](https://peps.python.org/pep-0788/)。
3. **共享 OS 崩溃域与信号**：所有子解释器同处一个进程地址空间，POSIX 信号仅主解释器主线程接收；任一子解释器内发生 C 扩展段错误（SIGSEGV）仍会导致整进程退出。

---

## 第 4 章 · 四类 Python 并发模型的成本算例与工程选型

### 4.1 内存、启动与通信成本定量对照

![四类 Python 并发模型在内存、隔离与多核上的取舍](assets/13-gil-free-threading-subinterp/fig-07.svg)

以在线特征/推理服务为原型，在 `calc/13.py` 中量化 8 路与 16 路并发的进程 RSS（口径：主运行时 30 MiB、只读查找表/权重 256 MiB、单工作单元活跃堆 20 MiB；单子解释器独立状态 15 MiB；Free-Threading 堆增幅按 PEP 779 区间 15%–20% 取中值 +18%[[9]](https://peps.python.org/pep-0779/)）：

| 并发模型（`calc/13.py`） | 8 路估算 RSS | 相对 `spawn` 节余 | 16 路估算 RSS | 相对 `spawn` 节余 | 数据共享机制 |
|---|---|---|---|---|---|
| `multiprocessing`（`spawn`） | 2,448.0 MiB（2.39 GiB） | 基准 | 4,896.0 MiB（4.78 GiB） | 基准 | `pickle` 或手动 `shared_memory` |
| `concurrent.interpreters`（PEP 734） | 566.0 MiB | 节省 76.9% | 846.0 MiB | 节省 82.7% | `memoryview` 零拷贝 + `Queue` |
| `Free-Threading`（`python3.15t`） | 526.3 MiB | 节省 78.5% | 715.1 MiB | 节省 85.4% | 全堆零拷贝直享 |
| `threading`（标准 GIL，对照） | 446.0 MiB | 节省 81.8% | 606.0 MiB | 节省 87.6% | 全堆直享，纯 Python 限 1 核 |

真实大规模生产数据也印证了同进程线程化替代多进程的红利。Meta Reality Labs 在 2025 年发表的 SPDL（Scalable and Performant Data Loading）论文披露[[24]](https://arxiv.org/abs/2504.20067)：将 AI 训练数据加载从多进程迁至单进程异步事件循环加线程池（确保解码算子放锁）后，SPDL 在标准 GIL Python 下遍历 ImageNet 的吞吐即比 PyTorch `DataLoader` 提升 74%，同时减少 38% CPU 消耗与 50 GB 内存占用；将同一份代码不做改动直接运行在无 GIL 的 Python 3.13t 上，吞吐又额外提升 33%[[24]](https://arxiv.org/abs/2504.20067)。

### 4.2 工程选型决策树与跨语言参照

![多核 Python 并发先判负载与扩展再选执行模型](assets/13-gil-free-threading-subinterp/fig-08.svg)

按上述决策树落地的四条准则：

1. **瓶颈在 I/O 或已放锁 C/Rust 库 → 标准构建 + `asyncio` / `threading`**：无单核税、无对象头膨胀、扩展 100% 兼容。
2. **纯 Python CPU 密集且强依赖同堆可变对象共享 → `python3.15t`**：核验全部 C 扩展支持 `Py_MOD_GIL_NOT_USED` 或 `abi3t`，并在就绪检查中强制校验 `sys._is_gil_enabled() is False`。
3. **纯 Python CPU 密集、可按消息拆分且希冀规避全堆竞态 → `InterpreterPoolExecutor`**：享受近似进程的隔离与远低于 `spawn` 的内存占用，大只读数据改走 `memoryview`，上线前逐一核验核心扩展的 `Py_MOD_PER_INTERPRETER_GIL_SUPPORTED`。
4. **依赖老旧不可信 C 扩展或要求强崩溃隔离 → `multiprocessing`（`forkserver` / `spawn`）**：利用 OS 进程边界兜底段错误与内存泄漏（`fork` 死锁机制见 [PY-15](./15-threading-multiprocessing-fork.md)）。

横向对照 [Go 源码长卷](https://zyaochen.github.io/go-source-scroll/)：Go 依靠原生 M:N GMP 调度与并发三色 GC 从零避开全局锁与引用计数争用，但在 CGO 跨界时同样付出较高切换成本；CPython 则受制于三十年引用计数与直访 `PyObject` 的 C API 历史，因此以 16 B 对象头扩张、偏向引用计数与 `abi3t` 不透明化换取平滑演进。

---

## 第 5 章 · 典型故障与公开事故：GIL 护航、去锁后争用与子解释器死锁

### 5.1 【公开事故】SoundCloud 广告决策服务：一行同步日志持有 GIL 拖高 P99 近三倍（2026 年 7–8 月）

- **时间与组织**：2026 年 7 月 31 日发布修复，2026 年 8 月 11 日由 SoundCloud 工程师 Filcho Dragunchev 在 SoundCloud 官方技术博客公开复盘[[25]](https://developers.soundcloud.com/blog/one-line-of-python-and-a-3x-drop-in-p99)。
- **线上现象**：SoundCloud 位于免费用户广告下发关键路径上的 Python 决策服务长期稳态 P99 约 48 ms（全天候落在 45–55 ms 区间，从未低于 40 ms，尖峰达 120 ms），而平均延迟正常，掩盖了尾部劣化[[25]](https://developers.soundcloud.com/blog/one-line-of-python-and-a-3x-drop-in-p99)。
- **根因**：接口同时服务贝叶斯学习策略（携带 `posteriors`）与固定规则策略（按协议不传 `posteriors`）。校验逻辑写为：

```python
missing_actions = all_actions - provided_actions
if missing_actions:
    logger.warning("Posteriors missing for actions", ...)
    for action in missing_actions:
        MISSING_POSTERIORS.labels(...).inc()
```

  固定策略流量 100% 触发该分支，每请求执行一次 `structlog` 告警与 4 次指标递增。测量证实瓶颈不在内存分配而在 GIL 交互：`structlog` 渲染与序列化日志事件时全程持有 GIL，期间阻塞进程内全部其他请求处理器；随后的同步 `stdout` 写入虽释放 GIL，却将当前请求挂起在半路等待日志采集器，形成典型的持锁序列化与护航叠加[[25]](https://developers.soundcloud.com/blog/one-line-of-python-and-a-3x-drop-in-p99)。
- **修复与效果**：仅将条件改为 `if missing_actions and request.posteriors:`，于 09:47 UTC 发布后，同流量下稳态 P99 从约 48 ms 降至约 18 ms（稳定在 15–25 ms 区间，不再超过 40 ms；发布后首小时低谷一度触及 4.98 ms），CPU 占用同步减少约三分之二（由 8–10 降至 2–4）[[25]](https://developers.soundcloud.com/blog/one-line-of-python-and-a-3x-drop-in-p99)。

### 5.2 【公开事故】NumPy Free-Threading 多线程 ufunc 反向劣化：剥离 GIL 后三类隐蔽瓶颈现形（2025 年 12 月–2026 年 2 月）

- **时间与组织**：2025 年 12 月 21 日由 NumPy 维护者 Nathan Goldbaum 开立 `numpy/numpy#30494`，至 2026 年 2 月 23 日联合 CPython 核心开发者 Kumar Aditya、Sam Gross 跨仓修复关闭[[26]](https://github.com/numpy/numpy/issues/30494)[[27]](https://github.com/python/cpython/issues/143057)[[28]](https://github.com/python/cpython/issues/144914)。
- **现象**：循环执行 `np.sin`/`np.cos` 的 ufunc 负载在无 GIL 的 Free-Threaded Python 上运行，`ThreadPoolExecutor` 反而大幅慢于 `ProcessPoolExecutor`：Apple M3 上 Python 3.15t（10 轮内循环）多线程耗时 6.68 s 对比多进程 4.86 s；Apple M4 Pro（10 性能核、50 轮内循环）多线程耗时 9.37 s，接近多进程 4.74 s 的两倍[[26]](https://github.com/numpy/numpy/issues/30494)。

![剥离 GIL 后三类隐蔽瓶颈浮出并被逐层拆解](assets/13-gil-free-threading-subinterp/fig-09.svg)

- **根因与逐层修复**：借助 `samply` 原生火焰图逐层剥出过去被 GIL 掩盖的四处争用：
  1. **未启用仍持锁的 `tracemalloc`（`cpython#143057` / PR `#143065`）**：NumPy 分配包装器高频调用 `tracemalloc` C API，原实现即便未开启追踪仍先争抢全局锁检查开关状态，修复改为无锁原子快路径[[27]](https://github.com/python/cpython/issues/143057)。
  2. **ufunc 晋升缓存与数组创建临界区争用**：`libc++` 的 `std::shared_mutex` 在纯读路径仍频繁跌入慢路径，NumPy 改为无锁快路径缓存并精简数组创建临界区[[26]](https://github.com/numpy/numpy/issues/30494)。
  3. **全局 `PyCapsule` 引用计数缓存行乒乓**：Sam Gross 定位到永不释放的全局默认内存处理器 `PyDataMem_DefaultHandler` 在多核间高频原子增减引用计数，仅将其改为永生对象，M4 Pro 测试耗时便从约 8.6 s 降至约 6.21 s；随后 Nathan Goldbaum 又将同类的浮点异常处理器 `PyCapsule` 一并永生化[[26]](https://github.com/numpy/numpy/issues/30494)。
  4. **系统底层 `malloc`/`free` 争用（`cpython#144914` / PR `#144916`）**：高频小数组分配在系统分配器上内部串行化，CPython 3.15 在无 GIL 构建将 `PyMem_Raw` 默认切换至 `mimalloc` 线程本地分配消除该瓶颈[[28]](https://github.com/python/cpython/issues/144914)。

### 5.3 【公开事故】pybind11 与 Apache `mod_wsgi` 子解释器导入死锁：`PyGILState_Ensure` 锁错解释器（2019 年 10 月）

- **时间与组织**：2019 年 10 月 31 日提交于 `pybind/pybind11#1975`，并长期收录在 Apache `mod_wsgi` 官方应用问题文档[[29]](https://github.com/pybind/pybind11/issues/1975)[[30]](https://modwsgi.readthedocs.io/en/master/user-guides/application-issues.html)。
- **线上现象**：Apache `httpd` + `mod_wsgi` 默认将多个 `WSGIScriptAlias` 应用隔离于同进程不同子解释器内；导入由 `pybind11 >= 2.4.0` 构建的扩展模块时，至少一个子解释器在 `import` 处永久死锁[[29]](https://github.com/pybind/pybind11/issues/1975)。
- **根因与处置**：调试器堆栈停在 `pybind11/detail/internals.h` 调用的 `PyGILState_Ensure()`——该简化 GIL API 假定进程内仅存在主解释器，在子解释器内错误锁定了主解释器的 GIL 导致互锁[[29]](https://github.com/pybind/pybind11/issues/1975)[[30]](https://modwsgi.readthedocs.io/en/master/user-guides/application-issues.html)。线上短期止损为在 `mod_wsgi` 配置 `WSGIApplicationGroup %{GLOBAL}` 退回主解释器并靠守护进程隔离；长期则由扩展迁移至 `Py_BEGIN_ALLOW_THREADS` / `Py_MOD_PER_INTERPRETER_GIL_SUPPORTED`，并由 Python 3.15 PEP 788 软弃用 `PyGILState_*`、引入 `PyInterpreterGuard` 与 `PyThreadState_Ensure()` 根治[[23]](https://peps.python.org/pep-0788/)。

### 5.4 【示意】8 核混合特征打分服务迁往 `3.15t` 遭遇静默回退的容量崩塌

以下为按机制构造的示意场景，数字为算例（全部由 `calc/13.py` 复算产出），不对应任何真实公司。

某部署在 8 核容器的实时特征打分服务，正常流量 1,200 req/s，单请求耗时 0.6 ms 纯 Python 特征提取（持 GIL）+ 12.0 ms 下游 RPC I/O（放锁）；同进程另有一后台线程每 200.0 ms 运行一次持续 40.0 ms 的纯 Python 缓存刷新（占单核 20.0%）。三种形态定量对照如下：

| 运行形态（`calc/13.py`） | 有效 GIL / CPU 上限 | 请求 + 后台总占比 | 宿主机 8 核总 CPU | 排队延迟与尾延迟表现 |
|---|---|---|---|---|
| 形态 A：标准 GIL 构建（`threading`） | 单 GIL 1,666.7 req/s | 72.0% + 20.0% = 92.0% | 11.5% | 无后台突发时 M/M/1 均值排队 1.54 ms；叠加 40 ms 突发（8 个 5 ms 抢占片）均值推至 6.90 ms 且现护航长尾 |
| 形态 B：`python3.15t` 正常关闭 GIL（+8% 税） | 8 核 12,345.7 req/s | 单请求 0.648 ms，8 核并行 | 12.42% | 零 GIL 排队与零护航，后台任务与在线请求分跑异核，P99 贴近 12.65 ms 下限 |
| 形态 C：`python3.15t` 触发 `INT_MAX` 静默回退 | 退化为单 GIL 1,543.2 req/s | 77.8% + 21.6% = 99.4% | 12.42% | GIL 队列逼近饱和（99.4%），排队均值拉长至百毫秒级，上限反比标准版低 7.4% 且多占 15%–20% 内存 |

形态 A 与形态 C 呈现最易误判的监控错觉：8 核宿主机总 CPU 仅 11.5% 与 12.42%，而进程内唯一一把 GIL 已逼近 92.0% 与 99.4% 饱和边缘。形态 C 因发版引入一个未标注 `Py_MOD_GIL_NOT_USED` 的传递依赖，启动后即写死 `gil->enabled = INT_MAX`——既没拿到多核并行，又多背 8% 单核税，直接把原 92.0% 队列推过 99.4% 临界点。

---

## 第 6 章 · Runbook：GIL 争用诊断、Free-Threading 准入与子解释器上线检查

- [ ] **量化线上 GIL 持有占比（Python 3.15 Tachyon）**：执行 `python3.15 -m profiling.sampling attach --mode gil -d 30 <PID>` 采样 30 秒[[11]](https://docs.python.org/3/whatsnew/3.15.html)；若单进程 GIL 活跃占比高于 70% 且多核宿主机总 CPU 低于 25%，确认已触及单 GIL 瓶颈，优先剥离热路径纯 Python 序列化或规划多核改造。
- [ ] **定位热路径同步日志与持锁 C 扩展**：对照 `--mode gil` 与 `--mode wall` 火焰图或运行 `py-spy top --gil --pid <PID>`，检查 `logging`/`structlog`、`json`、正则或第三方 C 扩展是否占 GIL 持有时间超 15%；同步日志改走独立队列线程，不放锁 C 计算移入独立工作池。
- [ ] **审计 `sys.getswitchinterval()` 异常调优**：运行 `python3 -c "import sys; print(sys.getswitchinterval())"` 检查是否偏离默认 0.005 s（5 ms）[[5]](https://docs.python.org/3/library/sys.html)；标准 GIL 混合负载中被调大至超 0.02 s 时回拨 0.005 s 并复测 P99；迁入 `3.15t` 后清理所有遗留 `setswitchinterval` 调用。
- [ ] **就绪探针强断言拦截 Free-Threading 静默回退**：在 `python3.15t` 完成全部模块及懒加载插件导入后的 readiness 钩子中校验 `assert not sys._is_gil_enabled()`[[5]](https://docs.python.org/3/library/sys.html)；一旦返回 `True` 直接阻断发布，杜绝带 8% CPU 税与 18% 内存税单锁上线。
- [ ] **CI 门禁提升回退警告为硬失败**：在集成测试执行 `python3.15t -W error::RuntimeWarning -c "import app"`，捕获 `_PyImport_EnableGILAndWarn` 报错定位缺失 `Py_MOD_GIL_NOT_USED` 的模块名[[16]](https://github.com/python/cpython/blob/v3.15.3/Python/import.c)；升级至支持 `cp315t` / `abi3t` 版本前，不在生产开启 `PYTHON_GIL=0`。
- [ ] **核验二进制 Wheel 与 `abi3t` 兼容性**：运行 `python3.15t -m pip debug --verbose` 并核对环境 `.so` 后缀，确认核心扩展命中 `cp315t` 或 PEP 803 `abi3t` 标签[[12]](https://peps.python.org/pep-0803/)；遇源码回退编译时在 CI 加跑 8 线程 60 秒并发压力回归，验证无数据竞争或段错误。
- [ ] **预留 `3.15t` 单核税与 15%–20% 内存预算**：实测标准 `3.15` 与 `3.15t` 的单线程耗时与峰值 RSS，要求单线程增幅不超 12%，容器 `memory.max` 较旧基线至少预留 +25% 余量以吸收 32 B 对象头与 `mimalloc` 开销[[9]](https://peps.python.org/pep-0779/)[[15]](https://github.com/python/cpython/blob/v3.15.3/Include/object.h)；1–2 vCPU 低配 Pod 维持标准构建。
- [ ] **用原生采样器排查去锁后隐蔽争用**：在 `3.15t` 做 2/4/8/16 线程阶梯压测，若 8 线程加速比低于 4.5x，用 `samply record` 或 `perf record -g` 排查 `futex`、`PyMutex_Lock`、共享全局对象原子计数与系统 `malloc`/`free` 热点[[26]](https://github.com/numpy/numpy/issues/30494)[[28]](https://github.com/python/cpython/issues/144914)，按无锁快路径、永生化共享句柄、切换 CPython raw 分配器逐层治理。
- [ ] **核对 3.14+ 线程上下文与告警继承行为**：运行 `python3.15t -c "import sys; print(sys.flags.context_aware_warnings, sys.flags.thread_inherit_context)"` 确认输出为 `1 1`[[10]](https://docs.python.org/3/whatsnew/3.14.html)；若旧代码依赖全局 `warnings.simplefilter` 或假定子线程 `contextvars` 为空，通过单测核验，过渡期可显式设 `-X thread_inherit_context=0`。
- [ ] **子解释器上线前扫描扩展声明与 `PyGILState` 符号**：用 `python3.15 -c "import concurrent.interpreters as ci; i=ci.create(); i.exec('import <ext>'); i.close()"` 验证 `Py_MOD_PER_INTERPRETER_GIL_SUPPORTED`；对自研扩展跑 `nm -u <ext>.so | grep PyGILState`，发现原生回调仍用 `PyGILState_Ensure` 时按 PEP 788 迁至 `PyInterpreterGuard` 与 `PyThreadState_Ensure`[[23]](https://peps.python.org/pep-0788/)[[29]](https://github.com/pybind/pybind11/issues/1975)。
- [ ] **验证跨解释器大缓冲零拷贝通道**：对拟经 `InterpreterPoolExecutor` 或 `Queue` 传递的超 1 MiB 只读载荷执行 `concurrent.interpreters.is_shareable(obj)` 校验[[21]](https://docs.python.org/3/library/concurrent.interpreters.html)；若返回 `False` 触发 `pickle` 拷贝，将其封装为 `bytes` 或 `memoryview` 实现微秒级零拷贝共享。
- [ ] **预置 `PYTHON_GIL=1` 秒级止血回滚开关**：在 `python3.15t` 部署清单保留 `PYTHON_GIL=1` 降级项及标准非 `t` 镜像回滚路径[[8]](https://docs.python.org/3/whatsnew/3.13.html)[[13]](https://docs.python.org/3/howto/free-threading-python.html)；灰度期若现竞态错算、随机崩溃或 RSS 越过 85% 警戒线，立即以 `PYTHON_GIL=1` 重启恢复单锁语义，再摘除实例离线排查转储。

---

## 延伸阅读

- **本书相邻篇目**：
  - [PY-10｜语言机制与异步｜async/await、asyncio 事件循环与 Task/Future 调度](./10-coroutines-asyncio-loop.md) — 单线程协程并发如何避开线程切换与 GIL 争用。
  - [PY-14｜并发与并行｜无 GIL 内部基石：偏向引用计数、QSBR 与细粒度临界区](./14-brc-qsbr-critical-sections.md) — 深入 `Python/brc.c`、`Python/qsbr.c`、`Python/critical_section.c` 与 `Python/parking_lot.c`。
  - [PY-15｜并发与并行｜threading、multiprocessing、fork 死锁与共享内存 IPC](./15-threading-multiprocessing-fork.md) — 多线程 `fork` 死锁与 Python 3.14 Linux 默认 `forkserver` 机制。
  - [PY-16｜内存与回收｜引用计数、永生对象、弱引用与析构陷阱](./16-refcount-immortal-weakref.md) — PEP 683 永生对象如何扫除跨核计数乒乓。
  - [PY-18｜内存与回收｜内存分配器：pymalloc 三层池、mimalloc 切换与 RSS 留存](./18-pymalloc-mimalloc-arenas.md) — `mimalloc` 如何支撑无 GIL 多核分配。
  - [PY-20｜生态、扩展与诊断｜C API、Stable ABI（abi3 / abi3t）、Buffer 协议与 Rust/C++ 扩展](./20-c-api-abi3-pyo3-extensions.md) — PEP 803 `abi3t` 与 PyO3/Cython 无 GIL 适配细节。
  - [PY-22｜生态、扩展与诊断｜PEP 669 零开销监控、Tachyon 采样剖析与进程外调试](./22-monitoring-tachyon-debugging.md) — Python 3.15 Tachyon `--mode gil` 采样原理。
- **兄弟系列在线对照**：
  - [SRE-Runtime · 06 事件循环、协程与 GIL 并发陷阱](https://zyaochen.github.io/sre-runtime/06-event-loop-async-gil/) — 线上服务级 SLO 与混合并发治理视角。
  - [Go 源码长卷](https://zyaochen.github.io/go-source-scroll/) — 对照无全局锁的 GMP 调度器与并发 GC 架构。
  - [SRE-System](https://zyaochen.github.io/sre-system/) — 操作系统线程调度、futex 与缓存一致性底层机制。

## 参考文献

[1] CPython Core Developers. CPython 3.15.3 `Python/ceval_gil.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Python/ceval_gil.c](https://github.com/python/cpython/blob/v3.15.3/Python/ceval_gil.c)

[2] CPython Core Developers. CPython 3.15.3 `Include/internal/pycore_gil.h` (2026) [https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_gil.h](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_gil.h)

[3] Antoine Pitrou. [Python-Dev] Reworking the GIL (2009) [https://mail.python.org/pipermail/python-dev/2009-October/093321.html](https://mail.python.org/pipermail/python-dev/2009-October/093321.html)

[4] Python Documentation. What's New In Python 3.2: Multi-threading (2011) [https://docs.python.org/3/whatsnew/3.2.html](https://docs.python.org/3/whatsnew/3.2.html)

[5] Python Documentation. `sys` — System-specific parameters and functions (2026) [https://docs.python.org/3/library/sys.html](https://docs.python.org/3/library/sys.html)

[6] Sam Gross. PEP 703 – Making the Global Interpreter Lock Optional in CPython (2023) [https://peps.python.org/pep-0703/](https://peps.python.org/pep-0703/)

[7] Python Steering Council. PEP 703 (Making the Global Interpreter Lock Optional in CPython) acceptance (2023) [https://discuss.python.org/t/pep-703-making-the-global-interpreter-lock-optional-in-cpython-acceptance/37075](https://discuss.python.org/t/pep-703-making-the-global-interpreter-lock-optional-in-cpython-acceptance/37075)

[8] Python Documentation. What's New In Python 3.13: Free-threaded CPython (2024) [https://docs.python.org/3/whatsnew/3.13.html](https://docs.python.org/3/whatsnew/3.13.html)

[9] Thomas Wouters, Matt Page, Sam Gross. PEP 779 – Criteria for supported status for free-threaded Python (2025) [https://peps.python.org/pep-0779/](https://peps.python.org/pep-0779/)

[10] Python Documentation. What's New In Python 3.14: Free-threaded mode & PEP 734 (2025) [https://docs.python.org/3/whatsnew/3.14.html](https://docs.python.org/3/whatsnew/3.14.html)

[11] Python Documentation. What's New In Python 3.15: PEP 803 `abi3t`, PEP 788 & Tachyon (2026) [https://docs.python.org/3/whatsnew/3.15.html](https://docs.python.org/3/whatsnew/3.15.html)

[12] Petr Viktorin, Nathan Goldbaum. PEP 803 – "abi3t": Stable ABI for Free-Threaded Builds (2025) [https://peps.python.org/pep-0803/](https://peps.python.org/pep-0803/)

[13] Python Documentation. Python support for free threading (2026) [https://docs.python.org/3/howto/free-threading-python.html](https://docs.python.org/3/howto/free-threading-python.html)

[14] Python Documentation. C API extension support for free threading (2026) [https://docs.python.org/3/howto/free-threading-extensions.html](https://docs.python.org/3/howto/free-threading-extensions.html)

[15] CPython Core Developers. CPython 3.15.3 `Include/object.h` (2026) [https://github.com/python/cpython/blob/v3.15.3/Include/object.h](https://github.com/python/cpython/blob/v3.15.3/Include/object.h)

[16] CPython Core Developers. CPython 3.15.3 `Python/import.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Python/import.c](https://github.com/python/cpython/blob/v3.15.3/Python/import.c)

[17] Quansight Labs & Community. Python Free-Threading Guide (2026) [https://py-free-threading.github.io/](https://py-free-threading.github.io/)

[18] Eric Snow, Eddie Elizondo. PEP 683 – Immortal Objects, Using a Fixed Refcount (2022) [https://peps.python.org/pep-0683/](https://peps.python.org/pep-0683/)

[19] Eric Snow. PEP 684 – A Per-Interpreter GIL (2023) [https://peps.python.org/pep-0684/](https://peps.python.org/pep-0684/)

[20] Eric Snow. PEP 734 – Multiple Interpreters in the Stdlib (2025) [https://peps.python.org/pep-0734/](https://peps.python.org/pep-0734/)

[21] Python Documentation. `concurrent.interpreters` — Multiple interpreters in the same process (2026) [https://docs.python.org/3/library/concurrent.interpreters.html](https://docs.python.org/3/library/concurrent.interpreters.html)

[22] CPython Core Developers. CPython 3.15.3 `Python/crossinterp.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Python/crossinterp.c](https://github.com/python/cpython/blob/v3.15.3/Python/crossinterp.c)

[23] Peter Bierma. PEP 788 – Protecting the C API from Interpreter Finalization (2025) [https://peps.python.org/pep-0788/](https://peps.python.org/pep-0788/)

[24] Moto Hira et al. (Meta Reality Labs). Scalable and Performant Data Loading (SPDL) (2025) [https://arxiv.org/abs/2504.20067](https://arxiv.org/abs/2504.20067)

[25] Filcho Dragunchev (SoundCloud Engineering). One line of Python, and a 3x drop in p99 (2026) [https://developers.soundcloud.com/blog/one-line-of-python-and-a-3x-drop-in-p99](https://developers.soundcloud.com/blog/one-line-of-python-and-a-3x-drop-in-p99)

[26] Nathan Goldbaum, Kumar Aditya, Sam Gross (NumPy). Issue #30494: Multithreaded scaling bottlenecks on free-threaded Python (2025–2026) [https://github.com/numpy/numpy/issues/30494](https://github.com/numpy/numpy/issues/30494)

[27] Nathan Goldbaum, Kumar Aditya (CPython). Issue #143057: Tracemalloc C API scales poorly in multithreaded use (2025) [https://github.com/python/cpython/issues/143057](https://github.com/python/cpython/issues/143057)

[28] Kumar Aditya (CPython). Issue #144914: Use mimalloc as raw memory allocator in free-threading (2026) [https://github.com/python/cpython/issues/144914](https://github.com/python/cpython/issues/144914)

[29] pybind11 Contributors. Issue #1975: Startup deadlock when using multiple interpreters in same process (2019) [https://github.com/pybind/pybind11/issues/1975](https://github.com/pybind/pybind11/issues/1975)

[30] Graham Dumpleton. mod_wsgi Documentation: Application Issues (2026) [https://modwsgi.readthedocs.io/en/master/user-guides/application-issues.html](https://modwsgi.readthedocs.io/en/master/user-guides/application-issues.html)

---

上一篇：[PY-12｜语言机制与异步｜元类构造协议、ABC 虚拟子类与 PEP 649 延迟注解](./12-metaclasses-abc-annotations.md) · [目录](./README.md) · 下一篇：[PY-14｜并发与并行｜无 GIL 内部基石：偏向引用计数、QSBR 与细粒度临界区](./14-brc-qsbr-critical-sections.md)
