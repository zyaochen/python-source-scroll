# PY-15｜并发与并行｜threading、multiprocessing、fork 死锁与共享内存 IPC

> **一句话**：CPython 的 `threading` 与 `multiprocessing` 共用同一套 OS 并发底盘——1:1 POSIX 线程与主线程独占信号划定了单进程边界，而多线程进程里裸调 `os.fork()` 极易在竞态窗口遗留不可见的外部 C 锁；Python 3.14 在 Linux 将默认启动方式从 `fork` 切至 `forkserver`，配合 `SharedMemory(..., track=False)`，才补齐安全派生与零拷贝 IPC 两条基线。
>
> 🎯 **这篇文档解决什么问题**：对照 CPython 3.15.3 一手源码，讲清 `Python/thread_pthread.h` 与 `Modules/_threadmodule.c` 的 1:1 线程映射、`ThreadHandle` 状态机、1 B `PyMutex` 与主线程信号投递，讲清 `Modules/posixmodule.c` 中 `PyOS_BeforeFork` / `PyOS_AfterFork_Child` 为何救不了 OpenSSL、OpenMP 与 gRPC 后台线程的 C 锁，拆解 Python 3.14 默认 `forkserver` 与 3.15 只读容器回退，量化 `Queue` 的 4.0 倍拷贝放大与 `SharedMemory` / `resource_tracker` 陷阱，并给出三起公开事故、一组 16 Worker 算例与 12 条上线检查项。
>
> 使用方式：适合排查线上 Python 多进程偶发挂死、迁移 Python 3.14/3.15 遇到 `PicklingError`、评估 `fork`/`forkserver`/`spawn` 成本，以及把大对象 IPC 改造成 `SharedMemory` 的工程师。文中源码锚定 CPython 3.15.3，公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

- **结论 1（1:1 OS 线程与主线程信号约束）**：`threading.Thread` 直接映射 `pthread_create`（Linux glibc 默认 8 MiB 虚拟栈，下限 `THREAD_STACK_MIN = 32 KiB`）[[1]](https://github.com/python/cpython/blob/v3.15.3/Python/thread_pthread.h)[[12]](https://docs.python.org/3/library/threading.html)。CPython 3.15.3 将 `threading.Lock` 压成内嵌 1 B `PyMutex` 的 `lockobject`，以独立引用计数的 `ThreadHandle` 守住终结期安全[[2]](https://github.com/python/cpython/blob/v3.15.3/Modules/_threadmodule.c)。POSIX 信号可落向任意 OS 线程，但 `Modules/signalmodule.c` 仅允许主解释器主线程注册并执行 Python 回调[[3]](https://github.com/python/cpython/blob/v3.15.3/Modules/signalmodule.c)[[13]](https://docs.python.org/3/library/signal.html)。
- **结论 2（多线程 `fork()` 是结构性死锁源）**：POSIX `fork()` 克隆全部内存页与锁位，子进程却只保留调用线程[[18]](https://pubs.opengroup.org/onlinepubs/9699919799/functions/fork.html)。CPython 3.15.3 虽在 `PyOS_BeforeFork()` 暂停 Python 线程并在子进程重建 `import` 锁、`ThreadHandle` 与 `logging` 锁[[4]](https://github.com/python/cpython/blob/v3.15.3/Modules/posixmodule.c)[[5]](https://github.com/python/cpython/blob/v3.15.3/Lib/logging/__init__.py)，但拦不住已进入 C 态的 OpenSSL、OpenMP、gRPC 或 macOS Objective-C 锁；Python 3.12 起，`os.fork()` 查 `/proc/self/stat` 第 20 列或 Mach `task_threads` 并在多线程进程发出 `DeprecationWarning`[[4]](https://github.com/python/cpython/blob/v3.15.3/Modules/posixmodule.c)[[16]](https://docs.python.org/3/whatsnew/3.12.html)。
- **结论 3（Python 3.14 终结全平台默认 `fork`，3.15 补齐容器兜底）**：继 Python 3.8 将 macOS 默认切至 `spawn`（`bpo-33725`）后[[20]](https://github.com/python/cpython/issues/77906)，Python 3.14 将 Linux 等非 macOS POSIX 默认切为 `forkserver`（`gh-84559`）并引入 32 B 随机 `authkey` 双向认证[[6]](https://github.com/python/cpython/blob/v3.15.3/Lib/multiprocessing/context.py)[[7]](https://github.com/python/cpython/blob/v3.15.3/Lib/multiprocessing/forkserver.py)[[17]](https://docs.python.org/3/whatsnew/3.14.html)[[21]](https://github.com/python/cpython/issues/84559)。Python 3.15 在 `_get_platform_default_context()` 校验 `util._has_writeable_tempdir()`，无写权限只读容器自动回退 `spawn`（`gh-155717`）[[6]](https://github.com/python/cpython/blob/v3.15.3/Lib/multiprocessing/context.py)[[23]](https://github.com/python/cpython/issues/155717)。
- **结论 4（`Queue` 制造 4.0 倍峰值放大，大载荷宜走 `SharedMemory`）**：`multiprocessing.Queue` 靠后台 `QueueFeederThread` 调 `_ForkingPickler.dumps()` 并按 64 KiB 分片经管道搬运，单次传 $`P`$ MiB 产生约 $`4.0 \times P`$ MiB 瞬时峰值[[8]](https://github.com/python/cpython/blob/v3.15.3/Lib/multiprocessing/queues.py)[[9]](https://github.com/python/cpython/blob/v3.15.3/Lib/multiprocessing/connection.py)。改用 `SharedMemory` + 32 B 元数据通知，64 MiB 传输从 52.08 ms 降至 0.05 ms、峰值回落至 1.0 倍；同质数值数组用原始 `SharedMemory` 也比 `ShareableList`（25.0 B/float64）省 3.13 倍空间[[10]](https://github.com/python/cpython/blob/v3.15.3/Lib/multiprocessing/shared_memory.py)。
- **结论 5（跨独立进程共享内存需显式管理 `resource_tracker`）**：POSIX `SharedMemory` 默认 `track=True`，非同源独立进程各自启动私有 `resource_tracker`，首个消费进程退出即会提前 `shm_unlink` 活内存段（`gh-82300`）[[10]](https://github.com/python/cpython/blob/v3.15.3/Lib/multiprocessing/shared_memory.py)[[11]](https://github.com/python/cpython/blob/v3.15.3/Lib/multiprocessing/resource_tracker.py)[[25]](https://github.com/python/cpython/issues/82300)。Python 3.13 新增 `SharedMemory(..., track=False)` 修复此缺口[[15]](https://docs.python.org/3/library/multiprocessing.shared_memory.html)[[26]](https://github.com/python/cpython/pull/110778)，Python 3.15 又借 `_fork_intent.preserve_fd` 与 1.0 s `waitpid` 退避修复裸 `os.fork()` 退出死锁（`gh-146313`）[[11]](https://github.com/python/cpython/blob/v3.15.3/Lib/multiprocessing/resource_tracker.py)[[24]](https://github.com/python/cpython/issues/146313)。

本篇沿全书四维展开：结构维度拆解 `ThreadHandle`、1 B `PyMutex`、`forkserver` 控制套接字与 `SharedMemory`/`ShareableList` 布局；时序维度追踪信号跨线程汇入主线程、多线程 `fork()` 继承外部 C 锁与 `resource_tracker` 误删状态机；成本维度经 `calc/15.py` 量化千线程栈 VSZ、三种启动方式的冷启与 CoW RSS 以及 `Queue` 与 `SharedMemory` 拷贝峰值；演进维度串联 Python 3.8 至 3.15 退出默认 `fork` 与补齐共享内存追踪语义的主线，并以三起公开事故与 16 Worker 算例收口到 12 条 Runbook。

![Python 多进程告别默认 fork 走向安全并行与共享内存](assets/15-threading-multiprocessing-fork/fig-01.svg)

| 章节 | 回答的线上问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | 高线程为何打爆虚拟内存；子线程为何收不到 SIGTERM | `pthread_create` 1:1 映射、`ThreadHandle`、1 B `PyMutex`、`trip_signal` | `threading.stack_size()`、`signal.set_wakeup_fd` |
| 第 2 章 | 为什么偶发子进程永久挂死在 `ssl` / `logging` / OpenMP | POSIX 单线程克隆、`PyOS_BeforeFork` 边界与外部 C 锁遗孤 | `py-spy dump --subprocesses`、`-W error::DeprecationWarning` |
| 第 3 章 | 升 3.14/3.15 为何报 `PicklingError`，三种启动怎么选 | `context.py` 默认 `forkserver`、32 B `authkey`、`preload` 与 CoW | `mp.get_start_method()`、`set_forkserver_preload()` |
| 第 4 章 | `Queue` 传大数组为何 OOM 或退出卡死，共享内存为何消失 | `QueueFeederThread` 4.0 倍拷贝、`SharedMemory(track=...)`、`resource_tracker` | `ls -lh /dev/shm`、`calc/15.py` |
| 第 5 章 | 真实基础设施在 `fork()` 与共享内存上踩过哪些大坑 | Airflow `#71707` OpenSSL 锁、PyTorch `#17199` OpenMP、CPython `#82300` | `gdb` / `py-spy`、`/proc/<pid>/status` |
| 第 6 章 | 上线前与故障时如何用量化阈值守住多进程稳定性 | 12 条覆盖线程栈、信号、启动方式、预加载与 `/dev/shm` 的检查项 | `PYTHONWARNINGS`、容器巡检脚本 |

---

## 第 1 章 · `threading` 内核：1:1 OS 线程、轻量锁与主线程信号边界

### 1.1 `Python/thread_pthread.h`：1:1 OS 线程映射与栈内存代价

与 Go 的 M:N 用户态 goroutine（见 [Go 源码长卷](https://zyaochen.github.io/go-source-scroll/)）不同，CPython 的每条 `threading.Thread` 均 1:1 映射为操作系统原生线程。在 POSIX 平台，创建链路经 `Modules/_threadmodule.c` 的 `PyThread_start_joinable_thread()` 直达 `Python/thread_pthread.h` 的 `do_start_joinable_thread()`[[1]](https://github.com/python/cpython/blob/v3.15.3/Python/thread_pthread.h)[[2]](https://github.com/python/cpython/blob/v3.15.3/Modules/_threadmodule.c)：

```c
// Python/thread_pthread.h (CPython 3.15.3)
#define THREAD_STACK_MIN        0x8000  /* 32 KiB */

static int
do_start_joinable_thread(void (*func)(void *), void *arg, pthread_t* out_id)
{
    pthread_t th;
    pthread_attr_t attrs;
    PyThreadState *tstate = _PyThreadState_GET();
    size_t stacksize = tstate ? tstate->interp->threads.stacksize : 0;
    size_t tss = (stacksize != 0) ? stacksize : THREAD_STACK_SIZE;
    if (tss != 0) {
        pthread_attr_setstacksize(&attrs, tss);
    }
    // 使用原生 malloc/free 避开并发 PyMem_SetAllocator() 竞态
    pythread_callback *callback = malloc(sizeof(pythread_callback));
    callback->func = func;
    callback->arg = arg;
    status = pthread_create(&th, &attrs, pythread_wrapper, callback);
    ...
}
```

源码揭示了四处直接影响容量与排障的底层约束[[1]](https://github.com/python/cpython/blob/v3.15.3/Python/thread_pthread.h)：

1. **平台栈尺寸差异与安全下限**：未调用 `threading.stack_size()` 时，Linux 沿用 OS 默认值（glibc 8 MiB，musl 通常 128 KiB）；FreeBSD 抬高至 4 MiB（`0x400000`），AIX 为 2 MiB（`0x200000`），Android `Py_DEBUG` 模式抬高至 8 MiB（`0x800000`，`bpo-38852`），以防默认 1,000 层递归先触发硬件段错误而非 `RecursionError`。自定义栈下限为 `max(PTHREAD_STACK_MIN, 32 KiB)`。
2. **原生 `malloc` 包装回调**：`pythread_callback` 刻意不用 `PyMem_RawMalloc()`，防止新线程绑定前恰逢另一线程调 `PyMem_SetAllocator()` 引发数据竞争。
3. **`ident` 与 `native_id` 区分**：`thread.ident` 来自 `pthread_self()` 的整型强转（musl 下实为指针地址，退出后会被复用）；`thread.native_id` 通过 Linux `syscall(SYS_gettid)` 或 macOS `pthread_threadid_np()` 返回真实内核 TID，可直接与 `perf`、`top -H` 及 `/proc/<pid>/task/` 对齐。
4. **虚拟地址预留与物理 RSS 背离**：Linux 按需缺页分配栈物理页，常规 Python 线程（3.11+ 帧已迁至堆上连续 `_PyInterpreterFrame` 栈，见 [PY-06](./06-ceval-frames-bytecode.md)）稳态仅触碰约 64 KiB 物理栈页，但 8 MiB 虚拟地址（VSZ）在创建瞬间即计入进程地址空间。按 `calc/15.py` 复算：

| 线程数（`calc/15.py`） | Linux 默认 8 MiB 栈 VSZ | 调至 512 KiB 后 VSZ | 稳态触碰物理栈 RSS（64 KiB/线程） |
|---|---|---|---|
| 16 线程 | 0.125 GiB | 8.0 MiB | 1.0 MiB |
| 64 线程 | 0.500 GiB | 32.0 MiB | 4.0 MiB |
| 256 线程 | 2.000 GiB | 128.0 MiB | 16.0 MiB |
| 1,024 线程 | 8.000 GiB | 512.0 MiB | 64.0 MiB |

在受 `RLIMIT_AS` 限制的容器里，盲目开启上千条阻塞 I/O 线程会先被 8.0 GiB 栈虚拟内存撞出 `RuntimeError: can't start new thread`；将高并发 I/O 迁往 `asyncio`（见 [PY-10](./10-coroutines-asyncio-loop.md)）或用 `threading.stack_size(512 * 1024)` 压降 16 倍预留（同时实测 C 扩展调用深度）即可化解。

### 1.2 `Modules/_threadmodule.c`：`ThreadHandle` 状态机与 1 B `PyMutex` 锁

CPython 3.15.3 已将 `_thread` 层的 `Lock` 与 `RLock` 从旧式堆分配 `PyThread_type_lock` 重构为内嵌 1 B `PyMutex` 的轻量对象（底层泊车锁见 [PY-14](./14-brc-qsbr-critical-sections.md)），并在 3.15 移除了 C 版 `RLock` 接受任意位置/关键字参数的已弃用行为（`gh-134087`；`Lib/threading.py` 仍保留 `_PyRLock` 纯 Python 回退实现）[[2]](https://github.com/python/cpython/blob/v3.15.3/Modules/_threadmodule.c)：

```c
// Modules/_threadmodule.c (CPython 3.15.3)
typedef struct {
    PyObject_HEAD
    PyMutex lock;                  // 1 B (uint8_t _bits)
} lockobject;

typedef struct {
    PyObject_HEAD
    _PyRecursiveMutex lock;        // 持有者 TID + 重入计数 + PyMutex
} rlockobject;
```

`lock.acquire()` 内部调用 `_PyMutex_LockTimed(&self->lock, timeout, _PY_LOCK_PYTHONLOCK | _PY_LOCK_HANDLE_SIGNALS | _PY_LOCK_DETACH)`：`_PY_LOCK_DETACH` 在休眠前释锁或脱离线程态；`_PY_LOCK_HANDLE_SIGNALS` 允许主线程等待时响应 `SIGINT`；`_PY_LOCK_PYTHONLOCK` 维持 Python `Lock` 允许异线程 `release()` 的二值信号量语义（正如 `Python/thread_pthread.h` 1994 年注释所言，POSIX `pthread_mutex_t` 禁止异线程解锁，故不能直接等价）[[1]](https://github.com/python/cpython/blob/v3.15.3/Python/thread_pthread.h)[[2]](https://github.com/python/cpython/blob/v3.15.3/Modules/_threadmodule.c)。两类锁均提供内部 `_at_fork_reinit()` 供标准库在子进程重置锁位。

线程生命周期由独立引用计数的 `ThreadHandle` 按四态状态机管控[[2]](https://github.com/python/cpython/blob/v3.15.3/Modules/_threadmodule.c)：

![ThreadHandle 状态机与终结期安全退出守卫](assets/15-threading-multiprocessing-fork/fig-02.svg)

- **启动同步与幂等 `join()`**：父线程将句柄置为 `STARTING`、启动 OS 线程并填入 `ident`/`os_handle` 转为 `RUNNING` 后，才触发 `boot->handle_ready` 放行 `thread_run()`；`ThreadHandle_join()` 先查 `thread_is_exiting` 事件位防线程自 `join` 且避开 `pthread_t` 复用误判，再靠 `_PyOnceFlag` 确保底层 `pthread_join`/`pthread_detach` 仅执行一次。
- **子进程句柄废除（`_PyThread_AfterFork`）**：`fork()` 子进程在运行任何 Python 代码与 GC 析构前，先扫描 `_PyRuntime.threads.handles`，将已消失 OS 线程的句柄统一置为 `DONE` 并移出 `shutdown_handles`（`gh-115035`），防止 GC 回收旧 `Thread` 对象时对无效 `pthread_t` 调用 `pthread_detach()` 触发段错误[[2]](https://github.com/python/cpython/blob/v3.15.3/Modules/_threadmodule.c)。

### 1.3 守护线程与解释器终结期竞态

非守护线程（默认 `daemon=False`）启动后挂入 `thread_module_state.shutdown_handles`，主线程结束进入 `threading._shutdown()` 时会逐一等待它们返回再启动 `Py_Finalize()`；而 `daemon=True` 的守护线程不进入该链表，一旦无非守护线程存活即被解释器终结截断[[12]](https://docs.python.org/3/library/threading.html)。

CPython 3.15.3 对终结期线程竞争设了两道硬闸[[2]](https://github.com/python/cpython/blob/v3.15.3/Modules/_threadmodule.c)：
1. 若迟到的 `thread_run()` 启动时 `_PyThreadState_MustExit(tstate)` 已成立（`gh-108987`），线程故意跳过 `Py_DECREF()` 直接退出，避免无 GIL 拆堆崩溃；
2. 若在 `Py_IsFinalizing()` 为真期间调用 `ThreadHandle_join()`（`gh-123940`），直接抛出 `PythonFinalizationError("cannot join thread at interpreter shutdown")` 而非无限挂死；
3. PEP 734 隔离型子解释器默认将 `allow_daemon_threads` 置 0，禁止创建守护线程[[12]](https://docs.python.org/3/library/threading.html)。

由于守护线程随时可能在 `try ... finally` 或文件 `flush()` 半途被截断，线上含持久化或网络副作用的后台线程宜统一采用 `daemon=False` 配合 `threading.Event` 与有界 `join(timeout=...)` 优雅收尾。

### 1.4 信号只能由主线程处理：`Modules/signalmodule.c` 源码拆解

容器滚动发布时偶发"收到 `SIGTERM` 毫无反应，30 s 后被 `SIGKILL` 强杀"，常源于 CPython 的主线程信号约束。POSIX 允许内核把异步信号投递给进程内任意未屏蔽该信号的 OS 线程，但 Python 字节码与回调均非异步信号安全，因此 `Modules/signalmodule.c` 规定：所有 Python 信号处理器只在主解释器主线程的安全点运行[[3]](https://github.com/python/cpython/blob/v3.15.3/Modules/signalmodule.c)[[13]](https://docs.python.org/3/library/signal.html)。

![POSIX 信号异步置位但仅在主线程安全点投递执行](assets/15-threading-multiprocessing-fork/fig-03.svg)

源码链路分五步[[3]](https://github.com/python/cpython/blob/v3.15.3/Modules/signalmodule.c)：
1. **注册门禁**：`signal_signal_impl()`（第 498 行）与 `set_wakeup_fd` 先验 `_Py_ThreadCanHandleSignals(tstate->interp)`，子线程或子解释器调用立即抛 `ValueError`。
2. **任意线程原子置位**：内核中断任意线程进入 `signal_handler()` → `trip_signal()`，先原子写 `Handlers[sig_num].tripped = 1`，再写全局 `is_tripped = 1`（与 `PyErr_CheckSignals()` 的清除顺序严格相反）。
3. **置位主线程中断标志**：调用 `_PyEval_SignalReceived()` 置位主线程 `eval_breaker`。
4. **后置写 `wakeup.fd`（`bpo-30038`）**：在全部原子标志写完后，才向非阻塞 `wakeup.fd` 写 1 字节 `sig_num`——源码注释记录了反序会导致阻塞在 `select()` 的主线程先被唤醒、读空管道并见标志为 0 后继续沉睡的丢信号竞态。
5. **主线程安全点投递**：主线程到达字节码安全点或从带 `_PY_LOCK_HANDLE_SIGNALS` 的锁/可中断 I/O 返回后，进入 `PyErr_CheckSignals()` 执行 Python 回调。

因此主线程不宜长阻塞在不可中断的原生 C 调用上；必要时可在后台子线程用 `signal.pthread_sigmask(signal.SIG_BLOCK, ...)` 屏蔽信号，将内核投递显式导向主线程[[13]](https://docs.python.org/3/library/signal.html)。

---

## 第 2 章 · 多线程 `fork()` 为什么必然埋雷：`PyOS_BeforeFork` 与 C 锁遗孤

### 2.1 POSIX `fork()` 契约：复制内存与锁，却蒸发其他线程

单线程脚本里运行顺畅的 `os.fork()`，一进微服务便成为最难排查的随机死锁源。根源刻在 POSIX.1-2017 `fork()` 规范中[[18]](https://pubs.opengroup.org/onlinepubs/9699919799/functions/fork.html)：多线程进程调用 `fork()` 后，子进程完整复制父进程的虚拟内存与全部互斥锁状态位，但只保留调用 `fork()` 的那一条线程；在调用 `exec` 之前，子进程仅允许执行异步信号安全函数。

其直接后果是双重的：若父进程另一线程恰在 `fork()` 瞬间持有某把锁，子进程便永久继承这把"锁主已蒸发"的死锁（父线程几微秒后的 `unlock()` 只改写父进程私有页）；即便强行把锁清零，被截断线程写到一半的链表、连接池或哈希表也会在子进程演变为断裂指针与段错误[[19]](https://pythonspeed.com/articles/python-multiprocessing/)。现代 Python 进程中，只要引入 OTel 探针、gRPC、OpenBLAS/OpenMP 或对 `multiprocessing.Queue` 调过一次 `put()`，进程后台就已处于多线程状态。

### 2.2 CPython 的自救边界：`PyOS_BeforeFork` 与 `PyOS_AfterFork_Child` 源码剖析

CPython 在 `Modules/posixmodule.c` 对解释器内部锁做了尽可能周全的 `fork` 前后抢救[[4]](https://github.com/python/cpython/blob/v3.15.3/Modules/posixmodule.c)：

```c
// Modules/posixmodule.c (CPython 3.15.3)
void
PyOS_BeforeFork(void)
{
    PyInterpreterState *interp = _PyInterpreterState_GET();
    run_at_forkers(interp->before_forkers, 1);   // 逆序执行 os.register_at_fork(before=...)

    _PyImport_AcquireLock(interp);               // 1. 抢占 import 锁
    _PyEval_StopTheWorldAll(&_PyRuntime);        // 2. 暂停全部 Python 线程
    HEAD_LOCK(&_PyRuntime);                      // 3. 锁住运行时线程链表
    _PyWarnings_BeforeFork(interp);              // 4. 保护 warnings 状态
}
```

系统调用 `fork()` 返回后，父进程在 `PyOS_AfterFork_Parent()` 中逆序解锁并恢复世界；子进程（`pid == 0`）则在 `PyOS_AfterFork_Child()`（第 745–820 行）依次完成五步清理[[4]](https://github.com/python/cpython/blob/v3.15.3/Modules/posixmodule.c)：

1. **重建运行时与线程句柄**：`_PyRuntimeState_ReInitThreads()` 重建运行时锁并调用 `_PyThread_AfterFork()` 清理已消失线程的 `ThreadHandle`，刷新 `native_thread_id`。
2. **无 GIL 专属清理（`Py_GIL_DISABLED`）**：调用 `_Py_brc_after_fork()` 与 `_Py_qsbr_after_fork()` 清空偏向引用计数队列与 QSBR 宽限期登记，防无 GIL 子进程永等已蒸发线程（见 [PY-14](./14-brc-qsbr-critical-sections.md)）。
3. **重置执行与扩展态**：`_PyEval_ReInitThreads()` 重置 GIL，归零 `_Py_jit_debug_mutex`，重置 `warnings`、远程调试及 `asyncio` 残留事件循环指针。
4. **摘除死线程再恢复世界**：先 `_PyThreadState_RemoveExcept(tstate)`，再 `_PyEval_StartTheWorldAll()` 撤销 STW，最后才 `_PyThreadState_DeleteList()` 释放旧线程态，防析构回调撞上 STW 死锁。
5. **收尾重初始化**：重置 `import` 锁、信号态、删除其余子解释器、重置 `perf` 跳板，执行 `after_forkers_child` 钩子。入口处同时拦截终结期 `fork`（`PythonFinalizationError`）与隔离型子解释器 `fork`（`RuntimeError`）[[4]](https://github.com/python/cpython/blob/v3.15.3/Modules/posixmodule.c)。

### 2.3 为何 CPython 救不了外部 C 锁：四类致命锁遗孤

`_PyEval_StopTheWorldAll()` 存在一道物理盲区：它只能停住处于 Python 解释器内的线程；凡是已借 `Py_BEGIN_ALLOW_THREADS` 放锁进入原生 C 库的线程，或由 C 库自行 `pthread_create()` 拉起的后台线程，在 `PyOS_BeforeFork()` 看来均已脱离解释器，STW 会直接放行它们继续持锁运行。

![多线程进程 fork 继承外部 C 锁导致子进程永久死锁](assets/15-threading-multiprocessing-fork/fig-04.svg)

因此，锁在 `fork()` 后的命运截然分化：
- **已注册 `os.register_at_fork` 的标准库 Python 锁**：`Lib/logging/__init__.py`（第 260–276 行）用 `weakref.WeakSet()` 追踪所有 `Handler`，在 `before=_prepareFork` 持模块锁，在 `after_in_child` 将 `_lock` 与全部 `Handler.lock` 执行 `_at_fork_reinit()` 解锁[[5]](https://github.com/python/cpython/blob/v3.15.3/Lib/logging/__init__.py)；`Queue._after_fork()` 重置 `_notempty`[[8]](https://github.com/python/cpython/blob/v3.15.3/Lib/multiprocessing/queues.py)。但用户自建锁与底层 C 缓冲仍不在覆盖范围。
- **解释器视野之外的四类外部 C 锁**：
  1. **OpenSSL 全局锁**：后台遥测或鉴权线程恰在 `SSL_CTX_new()` 内持锁时触发 `fork()`，子进程首次建 TLS 即永久冻死（见 5.1 节 Airflow `#71707`）[[27]](https://github.com/apache/airflow/issues/71707)。
  2. **OpenMP / OpenBLAS 原生线程池**：`libgomp` 首次矩阵/张量计算拉起线程池，`fork()` 后工作线程蒸发但控制块仍标已初始化，子进程再次计算直接卡死屏障（见 5.2 节 PyTorch `#17199`）[[29]](https://github.com/pytorch/pytorch/issues/17199)。
  3. **gRPC Core 后台线程**：自 v1.6 引入后台 C 线程，在 `fork()` 前建 Channel 或发 RPC 会令子进程锁死或损毁多路复用状态[[30]](https://github.com/grpc/grpc/blob/master/doc/fork_support.md)。
  4. **macOS Objective-C `+initialize` 锁**：macOS 10.13/10.14 起，Objective-C 运行时一旦侦测到多线程 `fork()` 后未 `exec()` 即调用系统框架（如代理查询），直接 `SIGABRT` 终止子进程（`bpo-33725`），把随机死锁暴露为确定性崩溃[[20]](https://github.com/python/cpython/issues/77906)。

### 2.4 Python 3.12 多线程 `fork()` 告警源码拆解

Python 3.12 在 `Modules/posixmodule.c`（第 8530–8636 行）新增内核级线程数探测与告警[[4]](https://github.com/python/cpython/blob/v3.15.3/Modules/posixmodule.c)[[16]](https://docs.python.org/3/whatsnew/3.12.html)：`get_number_of_os_threads()` 在 Linux 读取 `/proc/self/stat` 第 20 列（`num_threads`），在 macOS 调用 Mach `task_threads()`；若 OS 接口不可用才回退统计 `len(threading._active) + len(threading._limbo)`。父进程在 `PyOS_AfterFork_Parent()` 前采样、恢复世界后调用 `warn_about_fork_with_threads()`，线程数 > 1 即发：

```text
DeprecationWarning: This process (pid=12345) is multi-threaded, use of fork() may lead to deadlocks in the child.
```

由于探测直达内核，即便纯 Python 代码从未 `import threading`，只要 OpenBLAS 或 gRPC 启了 C 线程也会被精准抓出；但 CPython 默认静默第三方模块的 `DeprecationWarning`，需在 CI 主动打开 `-W error::DeprecationWarning` 才能生效。

---

## 第 3 章 · `multiprocessing` 三种启动方式与 Python 3.14 `forkserver` 默认切换

### 3.1 `context.py` 默认决策演化：3.8 macOS `spawn` → 3.14 POSIX `forkserver` → 3.15 容器回退

CPython 用三个阶段将默认启动方式全面迁离 `fork`[[14]](https://docs.python.org/3/library/multiprocessing.html)：Python 3.8 因 `bpo-33725` 将 macOS 默认改为 `spawn`[[20]](https://github.com/python/cpython/issues/77906)；Python 3.14 经 `gh-84559`（PR `#101556`）将 Linux 等其余 POSIX 平台默认切至 `forkserver`，`fork` 自此全平台退出默认[[17]](https://docs.python.org/3/whatsnew/3.14.html)[[21]](https://github.com/python/cpython/issues/84559)；Python 3.15 修复 `gh-155717`，在无写权限临时目录的只读容器中平滑回退 `spawn`[[6]](https://github.com/python/cpython/blob/v3.15.3/Lib/multiprocessing/context.py)[[23]](https://github.com/python/cpython/issues/155717)。

`Lib/multiprocessing/context.py`（第 342–355 行）的最终判定由 `DefaultContext._default_context` 懒求值缓存[[6]](https://github.com/python/cpython/blob/v3.15.3/Lib/multiprocessing/context.py)：

```python
# Lib/multiprocessing/context.py (CPython 3.15.3)
def _get_platform_default_context():
    if reduction.HAVE_SEND_HANDLE and sys.platform != 'darwin':
        from . import util
        if util._has_writeable_tempdir():
            return _concrete_contexts['forkserver']
    return _concrete_contexts['spawn']
```

底层 `Popen._launch()` 的三条路径清晰分叉：`popen_fork.py` 刷流、置位 `_fork_intent.preserve_fd = True` 后直接 `os.fork()`；`popen_spawn_posix.py` 经 `reduction.dump()` 序列化后调 `util.spawnv_passfds()` 拉起全新解释器并重导 `__main__`；`popen_forkserver.py` 采用与 `spawn` 相同的序列化格式，却委托独立单线程母进程执行 `os.fork()`[[7]](https://github.com/python/cpython/blob/v3.15.3/Lib/multiprocessing/forkserver.py)。

### 3.2 `Lib/multiprocessing/forkserver.py` 源码拆解：认证控制口、`SCM_RIGHTS` 与预加载

`forkserver` 将"多线程业务父进程"与"执行 `fork()` 的母进程"物理拆开。对照 CPython 3.15.3 `Lib/multiprocessing/forkserver.py`[[7]](https://github.com/python/cpython/blob/v3.15.3/Lib/multiprocessing/forkserver.py)：

![forkserver 靠单线程母进程隔离多线程锁污染](assets/15-threading-multiprocessing-fork/fig-06.svg)

1. **0o600 控制套接字与 32 B 随机 `authkey` 认证（`ensure_running()`）**：修复 `CVE-2022-42919`（`gh-97514`，Linux 抽象命名空间套接字本地提权）后改用临时目录文件系统路径加 `os.chmod(address, 0o600)`[[22]](https://github.com/python/cpython/issues/97514)；Python 3.14 再加 32 B 随机密钥（`_AUTHKEY_LEN = 32`）经一次性管道交予母进程，每次请求均做双向 HMAC `deliver_challenge` / `answer_challenge` 认证[[7]](https://github.com/python/cpython/blob/v3.15.3/Lib/multiprocessing/forkserver.py)[[17]](https://docs.python.org/3/whatsnew/3.14.html)。3.15 同时修复 `gh-144503`，把父进程 `sys.argv` 作为独立参数透传避免撞上 `MAX_ARG_STRLEN`。
2. **可控预加载与单线程红线（`_handle_preload()`）**：默认预加载 `['__main__']`，可通过 `mp.set_forkserver_preload(modules, on_error='ignore'|'warn'|'fail')` 在母进程单线程态提前导入纯计算/只读库，并在导入后调用 `util._flush_std_streams()`（`gh-135335`）防输出缓冲重复打印[[6]](https://github.com/python/cpython/blob/v3.15.3/Lib/multiprocessing/context.py)[[7]](https://github.com/python/cpython/blob/v3.15.3/Lib/multiprocessing/forkserver.py)。放进 `preload` 的模块在导入阶段不得启动任何原生后台线程或初始化 CUDA，否则母进程失去单线程保证。
3. **单线程选择器与 `SCM_RIGHTS` 描述符注入（`main()`）**：母进程在 `selectors.DefaultSelector()` 单线程监听控制口 `listener`、保活读端 `alive_r`（全部客户端退出后 EOF 自动退出）及 `SIGCHLD` 唤醒管道 `sig_r`（循环 `waitpid(-1, WNOHANG)` 收割僵尸并回写退出码）。每次请求通过认证后，父进程用 `reduction.sendfds()` 经 `SCM_RIGHTS` 传递 `[child_r, child_w, alive_fd, tracker_fd, *fds]`（上限 `MAXFDS_TO_SEND = 256`），母进程单线程 `os.fork()` 后子进程执行 `spawn._main()` 反序列化运行任务[[7]](https://github.com/python/cpython/blob/v3.15.3/Lib/multiprocessing/forkserver.py)。

### 3.3 启动延迟、CoW 内存与可序列化约束定量对比

按 `calc/15.py` 建立贴近数据/ML 服务的模型：父进程 408.0 MiB（28.0 MiB 解释器 + 180.0 MiB 只读计算库 + 200.0 MiB 父进程可变业务对象），单 Worker 私有堆 24.0 MiB；对比 8/16 Worker 在低 CoW（15% 父数据页变脏）、高 CoW（未 `gc.freeze()` 致 60% 变脏，机理见 [PY-16](./16-refcount-immortal-weakref.md)）、预加载 `forkserver` 与 `spawn` 下的成本：

| 规模与指标（`calc/15.py`） | `fork`（低 CoW 15%） | `fork`（高 CoW 60%） | `forkserver`（预加载库） | `spawn`（全新解释器） |
|---|---|---|---|---|
| 8 Worker 总估算 RSS | 923.2 MiB | 1,892.8 MiB | 704.0 MiB | 1,598.4 MiB |
| 16 Worker 总估算 RSS | 1,438.4 MiB | 3,377.6 MiB | 979.2 MiB | 2,788.8 MiB |
| 16 Worker 相对 `spawn` 节余 | 节省 48.4% | 反超 21.1% | 节省 64.9% | 基准 |
| 8 Worker 串行冷启耗时 | 12.0 ms | 12.0 ms | 244.0 ms | 1,920.0 ms |
| 16 Worker 串行冷启耗时 | 24.0 ms | 24.0 ms | 268.0 ms | 3,840.0 ms |

![三种启动方式在安全、启动耗时与内存上的定量取舍](assets/15-threading-multiprocessing-fork/fig-05.svg)

预加载只读库的 `forkserver` 在长驻服务里往往比 `fork` 更省内存：`fork` 把无关的 200.0 MiB 父业务态一并拷进 16 个子进程，GC 触发 60% 页分裂后 RSS 攀升至 3,377.6 MiB，反超 `spawn`（2,788.8 MiB）；而 `forkserver` 甩掉父态且共享 180.0 MiB 只读库，16 路仅占 979.2 MiB（较 `spawn` 省 64.9%、较高 CoW `fork` 省 71.0%），冷启从 3,840.0 ms 降至 268.0 ms。迁移 3.14/3.15 默认 `forkserver` 需满足三条契约：目标函数与参数可 `pickle`（去闭包/`lambda`/已打开连接）、入口加 `if __name__ == "__main__":` 守卫、运行期状态显式经 `initargs` 或共享内存传入[[14]](https://docs.python.org/3/library/multiprocessing.html)[[17]](https://docs.python.org/3/whatsnew/3.14.html)。

---

## 第 4 章 · 进程间通信成本：`pickle` 拷贝放大、`SharedMemory` 零拷贝与 `resource_tracker` 机制

### 4.1 `multiprocessing.Queue` 源码拆解：4.0 倍拷贝放大与退出死锁

翻开 `Lib/multiprocessing/queues.py` 与 `connection.py`，一次 `q.put(obj)` 到 `q.get()` 暗藏后台线程与四次完整拷贝[[8]](https://github.com/python/cpython/blob/v3.15.3/Lib/multiprocessing/queues.py)[[9]](https://github.com/python/cpython/blob/v3.15.3/Lib/multiprocessing/connection.py)：

```python
# Lib/multiprocessing/queues.py (CPython 3.15.3)
def put(self, obj, block=True, timeout=None):
    if not self._sem.acquire(block, timeout):
        raise Full
    with self._notempty:
        if self._thread is None:
            self._start_thread()         # 首次 put() 隐式拉起守护线程 QueueFeederThread
        self._buffer.append(obj)         # 入本地 deque 后立刻返回
        self._notempty.notify()
```

随后 `QueueFeederThread`（`Queue._feed()`）与消费端 `Queue.get()` 完成四步拷贝：
1. **发送端序列化（+1.0×）**：持 `_wlock` 前调 `_ForkingPickler.dumps(obj)` 写入新 `io.BytesIO`。
2. **分帧写 64 KiB 内核管道**：`Connection._send_bytes()` 写 4 B 长度头（超 2 GiB 写 4 B `-1` + 8 B `!Q`；超 16 KiB 分两次 `os.write` 避开拼接），64 MiB 载荷需交错 1,024 轮 64 KiB 写读。
3. **接收端累积读取（+1.0×）**：持 `_rlock` 按 `BUFSIZE = 64 * 1024` 循环 `os.read()` 写入新 `io.BytesIO`。
4. **接收端反序列化（+1.0×）**：释放 `_rlock` 后调 `_ForkingPickler.loads()` 重建对象。

这一实现带来四项高发隐患：并发窗口内瞬时峰值高达载荷的 4.0 倍；首次 `put()` 即悄悄把单线程进程变成多线程；若子进程写入超过 64 KiB 管道而父进程先 `p.join()` 后 `q.get()`，`Queue._finalize_join` 会引发经典双向退出死锁[[14]](https://docs.python.org/3/library/multiprocessing.html)；若持 POSIX 命名信号量 `_wlock` 的 Worker 被 OOM 强杀，整条队列永久锁死。高频中小消息无多生产者竞争时可用 `SimpleQueue`/`Pipe` 省去后台线程；`Manager()` 代理每次访问走一次套接字 `pickle` RPC，只适合低频配置共享。

### 4.2 `multiprocessing.shared_memory` 零拷贝通道与 `ShareableList` 布局剖析

大载荷 IPC 应做控制面与数据面分离：数据驻留共享内存，`Queue` 仅传 32 B 名称与形状元数据。在 `Lib/multiprocessing/shared_memory.py` 中[[10]](https://github.com/python/cpython/blob/v3.15.3/Lib/multiprocessing/shared_memory.py)：
- **POSIX 路径**：`SharedMemory(name=None, create=True, size=N, *, track=True)` 生成 `/psm_` 前缀随机名（兼容 FreeBSD `_SHM_SAFE_NAME_LENGTH = 14`），经 `_posixshmem.shm_open(..., O_CREAT | O_EXCL | O_RDWR, mode=0o600)` + `os.ftruncate` + `mmap.mmap` 暴露零拷贝 `memoryview`（`shm.buf`）。消费方 `create=False` 映射同一批物理页，直接构造 NumPy 视图或切片读写。
- **平台清理差异**：Windows 由内核引用计数在句柄全关后自动销毁；POSIX 遵循文件生命期，`close()` 仅解除本进程映射，需由所有者精确调用一次 `unlink()`（`shm_unlink`）归还 `/dev/shm`[[15]](https://docs.python.org/3/library/multiprocessing.shared_memory.html)。

而同模块的 `ShareableList`（`shared_memory.py` 第 272–289 行）将 $`N`$ 项分为五段存储：8 B 计数 + $`(N+1) \times 8`$ B 偏移表 + $`K`$ B 数据区 + $`N \times 8`$ B `struct` 格式串 + $`N`$ B 类型码[[10]](https://github.com/python/cpython/blob/v3.15.3/Lib/multiprocessing/shared_memory.py)。

![Queue 造成四倍内存放大而 SharedMemory 零拷贝直享](assets/15-threading-multiprocessing-fork/fig-07.svg)

按 `calc/15.py` 复算：100,000 个 `float64` 在原始 `SharedMemory` 中仅占 781.25 KiB，在 `ShareableList` 中膨胀至 2,441.42 KiB（25.0 B/项，3.13 倍）且读取需逐项解包装箱。因此 `ShareableList` 仅适合小规模异构状态表，大数值数组统一用原始 `SharedMemory` + Buffer Protocol（见 [PY-20](./20-c-api-abi3-pyo3-extensions.md)）。

### 4.3 `Lib/multiprocessing/resource_tracker.py`：清理守护、3.13 `track=False` 与 3.15 退出防死锁

为防止 `SIGKILL` 留下永驻内存的 POSIX 命名信号量与共享段，`Lib/multiprocessing/resource_tracker.py` 维护一台独立辅助进程[[11]](https://github.com/python/cpython/blob/v3.15.3/Lib/multiprocessing/resource_tracker.py)：
1. **匿名管道 EOF 与信号屏蔽**：启动前先经 `pthread_sigmask` 阻塞 `SIGINT`/`SIGTERM` 防误杀（`bpo-33613`），再由 `multiprocessing` 进程树共享写端 `_fd`；直到全部进程退出触发管道 EOF，追踪器才遍历未 `UNREGISTER` 的资源发 `UserWarning` 并调 `sem_unlink`/`shm_unlink`。
2. **小于 `PIPE_BUF`（512 B）的原子 JSON 协议**：将 255 B 内名称 URL-safe Base64 编码装入紧凑 ASCII JSON 行，断言 `len(msg) <= 512` 保证多进程并发写管道不撕裂，并以 `RLock._recursion_count()` + `_reentrant_messages` 防 GC 终结器重入死锁（`gh-109629`）。
3. **Python 3.13 `track=False` 修复跨独立进程误删（`gh-82300`）**：独立脚本、`subprocess` 或 Ray Worker 不共享同一 `tracker_fd`，Python 3.8–3.12 默认注册会使首个退出的消费进程误删活共享段[[25]](https://github.com/python/cpython/issues/82300)；3.13 合入 PR `#110778` 增设 `track=False` 把 `unlink()` 所有权收敛给唯一创建方[[26]](https://github.com/python/cpython/pull/110778)。
4. **Python 3.15 修复裸 `os.fork()` 退出挂死（`gh-146313`）**：用线程局部 `_fork_intent.preserve_fd` 区分 `multiprocessing.Process` 与裸 `os.fork()`（裸 `fork` 子进程在 `_after_fork_in_child()` 立刻关 `_fd`），并在 `__del__()` 对 `waitpid` 加 `wait_timeout=1.0` 秒指数退避轮询防父进程析构期永久阻塞[[11]](https://github.com/python/cpython/blob/v3.15.3/Lib/multiprocessing/resource_tracker.py)[[24]](https://github.com/python/cpython/issues/146313)。

### 4.4 `pickle` IPC 与 `SharedMemory` 定量对比及选型决策树

按 `calc/15.py` 复算 1–256 MiB 四档载荷（单核 `pickle` + 管道端到端有效带宽 1.2 GiB/s，`SharedMemory` 传 32 B 元数据固定开销 0.05 ms）：

| 载荷体积（`calc/15.py`） | `Queue` 瞬时峰值 RAM | `SharedMemory` 峰值 RAM | 64 KiB 管道分片数 | `Queue` 估算耗时 | `SharedMemory` 耗时 | 延迟加速比 |
|---|---|---|---|---|---|---|
| 1.0 MiB | 4.0 MiB（4.0×） | 1.0 MiB（1.0×） | 16 次 | 0.81 ms | 0.05 ms | 16.3× |
| 16.0 MiB | 64.0 MiB（4.0×） | 16.0 MiB（1.0×） | 256 次 | 13.02 ms | 0.05 ms | 260.4× |
| 64.0 MiB | 256.0 MiB（4.0×） | 64.0 MiB（1.0×） | 1,024 次 | 52.08 ms | 0.05 ms | 1,041.7× |
| 256.0 MiB | 1,024.0 MiB（4.0×） | 256.0 MiB（1.0×） | 4,096 次 | 208.33 ms | 0.05 ms | 4,166.7× |

容器落地需同步注意两点：Docker 默认 `/dev/shm` 上限仅 64 MiB，写穿会收到 `SIGBUS` 而非 `MemoryError`，且 tmpfs 页计入容器 cgroup `memory.current`；`SharedMemory` 本身无锁，推荐用"预分配槽位环 + 有界 `Queue` 传槽位号"完成无锁所有权交接。

![多进程并发按线程态、数据体量与隔离需求逐层选型](assets/15-threading-multiprocessing-fork/fig-08.svg)

对照 [PY-13](./13-gil-free-threading-subinterp.md)：扩展已适配且无需 OS 崩溃隔离时，`python3.15t` 与 `InterpreterPoolExecutor` 可省去全部 IPC；确需硬隔离或老旧 C 扩展时，以 `forkserver`/`spawn` + `SharedMemory` 为基线。

---

## 第 5 章 · 典型故障与公开事故：`fork()` 锁遗孤、OpenMP 挂死与共享内存误删

### 5.1 【公开事故】Apache Airflow 3 Task SDK：Linux 多线程 `fork()` 继承 OpenSSL 全局锁永久死锁（2026 年 8–9 月）

- **时间与组织**：2026 年 8 月 17 日由 Apache Airflow 维护者 `amoghrajesh` 在 `apache/airflow#71707` 披露，2026 年 9 月 14 日经 PR `#72164` 合入并随 Airflow 3.4.0 发布[[27]](https://github.com/apache/airflow/issues/71707)[[28]](https://github.com/apache/airflow/pull/72164)。
- **线上现象**：Linux 上的 Airflow 3 任务（凡涉及 `google-auth`/`urllib3`/`requests` 对外 HTTPS 调用的云 Hook/Operator 或早期拉取 DAG bundle）会间歇性永久卡在 `RUNNING` 且无日志；因死锁早于 `execute()`，任务级 `execution_timeout` 无法自愈[[27]](https://github.com/apache/airflow/issues/71707)[[28]](https://github.com/apache/airflow/pull/72164)。
- **根因诊断**：间隔数分钟抓取 `py-spy dump --pid <hung-pid> --subprocesses`，证实子进程内所有活跃线程——即便分别连向不同远端主机——均冻结在同一堆栈帧[[27]](https://github.com/apache/airflow/issues/71707)：

```text
__new__ (ssl.py:440)
create_urllib3_context (urllib3/util/ssl_.py:252)
_ssl_wrap_socket_and_match_hostname (urllib3/connection.py:928)
connect (urllib3/connection.py:812)
```

  Task SDK 的 `ActivitySubprocess.start()` 此前仅将 `_FORK_EXEC_PLATFORMS = {"darwin"}` 设为 `fork + exec`，在 Linux 仍裸调 `os.fork()`。长驻 supervisor 进程内含 OTel 导出线程、`google-auth` 凭证刷新线程与 OpenLineage 监听器；只要任一后台线程恰在 `fork()` 瞬间持有 OpenSSL `SSL_CTX_new()` 全局锁，子进程便永久继承该死锁（此前 Airflow Edge Worker 也在 Linux 22 线程 `fork()` 损坏导入锁，`apache/airflow#65942`）[[27]](https://github.com/apache/airflow/issues/71707)。
- **修复与启示**：PR `#72164` 为 Linux 提供 `[core] execute_tasks_new_python_interpreter` 开关启用 `fork + exec` 全新解释器[[28]](https://github.com/apache/airflow/pull/72164)。即便纯 Linux 无 macOS ObjC 依赖，集成监控或云 SDK 后裸 `fork()` 仍会在 OpenSSL 上制造永久挂死。

### 5.2 【公开事故】PyTorch 与 GNU OpenMP 多线程 `fork()` 永久挂死，及 gRPC C-core 后台线程边界（2019 年起）

- **时间与组织**：2019 年 2 月 16 日立案于 `pytorch/pytorch#17199`（PyTorch 1.0.1 / GCC 8.2 / Linux）；同类 C 线程池 `fork()` 失效由 gRPC 官方记述于 `grpc/grpc/doc/fork_support.md`[[29]](https://github.com/pytorch/pytorch/issues/17199)[[30]](https://github.com/grpc/grpc/blob/master/doc/fork_support.md)。
- **最小复现与现象**：以下 12 行脚本在 Linux 默认 `fork` 下稳定永久挂死（替换为 `bmm` 同样必现；删去 `p.start()` 前的 `foo()` 即正常）[[29]](https://github.com/pytorch/pytorch/issues/17199)：

```python
import torch
import torch.multiprocessing as mp

def foo():
    x = torch.ones((2, 50, 10))
    return torch.einsum('ijl,ikl->ijk', x, x)

if __name__ == '__main__':
    foo()                         # 父进程先初始化 GNU OpenMP 线程池
    p = mp.Process(target=foo)    # fork 复制控制块，子进程中 OpenMP 线程消失
    p.start()
    p.join()                      # 子进程无限空等屏障
```

- **机制对照与处置**：父进程首次调用 `foo()` 时 `libgomp` 初始化全局线程池与内部屏障，`fork()` 后子进程继承"线程池已就绪但零工作线程存活"的损坏态。gRPC Python 自 v1.6 引入 C 核心后台线程后完全同理：官方仅推荐在 `fork()` 后创建 Channel，或同时设 `GRPC_ENABLE_FORK_SUPPORT=true` 与 `GRPC_POLL_STRATEGY=poll`/`epoll1`[[30]](https://github.com/grpc/grpc/blob/master/doc/fork_support.md)。工程上应统一用 `forkserver`（预加载不触发计算/建连）或 `spawn`，把线程池、CUDA 与 RPC 初始化严格延后至 Worker 内部。

### 5.3 【公开事故】CPython `multiprocessing.shared_memory`：`resource_tracker` 误删独立进程活内存段（2019–2024 年）

- **时间与组织**：2019 年 9 月 11 日由 Davin Potts 等人立案于 `python/cpython#82300`（`bpo-38119`），横跨 Python 3.8–3.12 五个版本，波及 Ray、PyTorch / vLLM 与独立 `subprocess` 管线；2023 年 12 月 5 日经 PR `#110778` 合入并在 Python 3.13 交付 `track=False`[[25]](https://github.com/python/cpython/issues/82300)[[26]](https://github.com/python/cpython/pull/110778)。
- **故障现象与根因**：POSIX 上三个独立进程协作时，P1 创建 `'buf1'`，P2 附着读完后仅调 `close()` 退出，终端随即打印：

```text
UserWarning: resource_tracker: There appear to be 1 leaked shared_memory objects to clean up at shutdown: {'/buf1'}
```

  随后 P3 附着直接抛 `FileNotFoundError (Errno 2)`。根因是 `SharedMemory.__init__()` 无条件向本进程私有的 `resource_tracker` 登记段名，导致非同源消费进程退出时私有追踪器抢先 `shm_unlink`[[10]](https://github.com/python/cpython/blob/v3.15.3/Lib/multiprocessing/shared_memory.py)[[11]](https://github.com/python/cpython/blob/v3.15.3/Lib/multiprocessing/resource_tracker.py)[[25]](https://github.com/python/cpython/issues/82300)。

![独立进程退出触发 resource_tracker 误删共享内存段](assets/15-threading-multiprocessing-fork/fig-09.svg)

- **修复与迁移**：Python 3.13+ 消费者统一传 `SharedMemory(name='buf1', create=False, track=False)`，由唯一创建者调用 `unlink()`[[15]](https://docs.python.org/3/library/multiprocessing.shared_memory.html)[[26]](https://github.com/python/cpython/pull/110778)；Python 3.12 及以下附着后立刻调 `resource_tracker.unregister(shm._name, 'shared_memory')`。

### 5.4 【示意】16 Worker 批量图像特征服务：CoW 膨胀叠加 `Queue` 拷贝放大击穿 8 GiB 容器

以下为按机制构造的示意场景，数字为算例（全部由 `calc/15.py` 复算产出），不对应任何真实公司。

某部署在 8 GiB（8,192.0 MiB）容器内的 16 Worker 图像特征预处理服务：父进程常驻 408.0 MiB（28.0 MiB 解释器 + 180.0 MiB 计算库 + 200.0 MiB 父进程业务缓存），每 Worker 私有堆 24.0 MiB，满载 16 个在途批次、每批 64.0 MiB。三种架构定量对照如下：

| 方案口径（`calc/15.py`） | 进程群基础 RSS | 在途 16 批 IPC 峰值 | 容器总峰值内存 | 占 8 GiB 限额比例 | 单批 IPC 延迟 |
|---|---|---|---|---|---|
| 方案 A：`fork`（60% CoW 变脏）+ `Queue` | 3,377.6 MiB | 4,096.0 MiB（4.0×） | 7,473.6 MiB | 91.2%（逼近 OOM） | 52.08 ms |
| 方案 B：`spawn` + `Queue` | 2,788.8 MiB | 4,096.0 MiB（4.0×） | 6,884.8 MiB | 84.0%（高频告警） | 52.08 ms |
| 方案 C：`forkserver`（预加载）+ `SharedMemory` 环 | 979.2 MiB | 1,024.0 MiB（1.0×） | 2,003.2 MiB | 24.5%（余量充裕） | 0.05 ms |

方案 A 叠加了三重故障：后台探针触发多线程 `fork` 死锁风险、60% CoW 分裂把基础 RSS 推到 3,377.6 MiB、`Queue` 四倍拷贝再叠 4,096.0 MiB 峰值（总计 91.2% 触发 OOM 强杀并顺带锁死 `_wlock`）。方案 B 虽避开死锁，仍占 84.0% 内存且冷启耗时 3,840.0 ms。方案 C 用 `forkserver` 预加载 180.0 MiB 只读库并改用 16 × 64 MiB 预分配 `SharedMemory` 槽位环（配 `/dev/shm` ≥ 1.5 GiB），总峰值降至 2,003.2 MiB（省 73.2%），单批通信从 52.08 ms 降至 0.05 ms，冷启 268.0 ms。

---

## 第 6 章 · Runbook：线程栈、多线程 `fork` 拦截、`forkserver` 迁移与共享内存治理

- [ ] **CI 门禁提升多线程 `os.fork()` 告警为硬失败**：在集成测试设 `PYTHONWARNINGS=error::DeprecationWarning`，捕获 `This process (pid=<PID>) is multi-threaded, use of fork() may lead to deadlocks in the child.`[[4]](https://github.com/python/cpython/blob/v3.15.3/Modules/posixmodule.c)[[16]](https://docs.python.org/3/whatsnew/3.12.html)；任何命中阻断发布。
- [ ] **审计真实 OS 线程数而非仅查 `threading.active_count()`**：执行 `awk '/^Threads:/{print $2}' /proc/<PID>/status`[[4]](https://github.com/python/cpython/blob/v3.15.3/Modules/posixmodule.c)；若 OS 线程数 > 1（含 OpenBLAS/OpenMP/gRPC/OTel 线程），停止使用 `fork` 上下文。
- [ ] **显式声明局部启动上下文并完成 3.14/3.15 核验**：核对 `mp.get_start_method()`，代码层用 `mp.get_context('forkserver')` 或 `mp.get_context('spawn')`[[6]](https://github.com/python/cpython/blob/v3.15.3/Lib/multiprocessing/context.py)[[14]](https://docs.python.org/3/library/multiprocessing.html)；升级前确认目标函数均可 `pickle` 且含 `if __name__ == "__main__":` 守卫。
- [ ] **只读容器核验临时目录与 `forkserver` 自动回退**：执行 `python3 -c "from multiprocessing import util, get_start_method; print(util._has_writeable_tempdir(), get_start_method())"`[[6]](https://github.com/python/cpython/blob/v3.15.3/Lib/multiprocessing/context.py)[[23]](https://github.com/python/cpython/issues/155717)；意外退回 `spawn` 致冷启 > 2 s 时挂载可写内存 `/tmp` 并设 `TMPDIR`。
- [ ] **校验 `forkserver` 预加载模块与母进程单线程不变量**：仅预加载无后台线程的只读库并设 `on_error='fail'`[[7]](https://github.com/python/cpython/blob/v3.15.3/Lib/multiprocessing/forkserver.py)；查母进程 `/proc/<FSPID>/status` 中 `Threads:` 恒等于 1，> 1 立即剔除违规模块。
- [ ] **双快照堆栈定位 `fork` 僵死与 C 锁遗孤**：子进程 CPU 为 0% 且无日志时，间隔 60 s 跑两次 `py-spy dump --pid <PID> --subprocesses` 或 `gdb -batch -ex "thread apply all bt" -p <PID>`[[27]](https://github.com/apache/airflow/issues/71707)；冻结在 `ssl.py`/`libgomp`/`futex_wait` 时立刻切 `forkserver`/`spawn` 并延迟在子进程初始化客户端。
- [ ] **管控高线程服务的虚拟栈预留**：巡检 `grep -E 'VmSize|VmRSS|Threads' /proc/<PID>/status`；活跃线程 > 256 且 `VmSize` > 2 GiB 时将 I/O 迁往 `asyncio` 或收紧线程池，必要时用 `threading.stack_size(512 * 1024)` 并跑满最大递归回归[[1]](https://github.com/python/cpython/blob/v3.15.3/Python/thread_pthread.h)[[12]](https://docs.python.org/3/library/threading.html)。
- [ ] **守住主线程信号响应窗口与非守护优雅退出**：验证 `SIGTERM` 下 95% Pod 在 5 s 内退出；确认 `signal.signal()` 仅在主线程注册、主线程无不可中断 C 阻塞，带写副作用后台线程均用 `daemon=False` + `Event` + 有界 `join()`[[3]](https://github.com/python/cpython/blob/v3.15.3/Modules/signalmodule.c)[[13]](https://docs.python.org/3/library/signal.html)。
- [ ] **消除 `multiprocessing.Queue` 管道写满与退出卡死**：所有 `Queue` 设明确 `maxsize`；父进程先排空队列再 `p.join()`，子进程显式 `q.close()`；卡在 `Queue._finalize_join` 时排查未读空 64 KiB 管道或被强杀 Worker 遗留的 `_wlock`[[8]](https://github.com/python/cpython/blob/v3.15.3/Lib/multiprocessing/queues.py)[[14]](https://docs.python.org/3/library/multiprocessing.html)。
- [ ] **以 1 MiB 为红线将大载荷 IPC 迁往 `SharedMemory`**：采样 `len(ForkingPickler.dumps(msg))`，单条 ≥ 1 MiB 或聚合带宽 ≥ 100 MiB/s 时改用 `SharedMemory` 槽位环 + `Queue` 传 32 B 元数据，大数值数组用原始 `memoryview` 避开 `ShareableList` 3.13 倍膨胀[[10]](https://github.com/python/cpython/blob/v3.15.3/Lib/multiprocessing/shared_memory.py)。
- [ ] **跨独立进程附着 `SharedMemory` 设 `track=False` 并验 `/dev/shm`**：Python 3.13+ 非同源进程一律传 `track=False`（3.12 以下立刻 `resource_tracker.unregister`），由单一创建者调一次 `unlink()`[[10]](https://github.com/python/cpython/blob/v3.15.3/Lib/multiprocessing/shared_memory.py)[[15]](https://docs.python.org/3/library/multiprocessing.shared_memory.html)[[25]](https://github.com/python/cpython/issues/82300)；部署前核查 `df -h /dev/shm` ≥ 共享段峰值 × 1.5 以防 `SIGBUS`。
- [ ] **监控 `resource_tracker` 泄漏告警与孤儿共享段**：告警采集 `resource_tracker: There appear to be` 日志并巡检 `ls -la /dev/shm/psm_*`；发现孤儿段或进程退出耗时逼近 1.0 s 退避上限（`gh-146313`）时，排查漏调 `unlink()` 及混用裸 `os.fork()` 的旧路径[[11]](https://github.com/python/cpython/blob/v3.15.3/Lib/multiprocessing/resource_tracker.py)[[24]](https://github.com/python/cpython/issues/146313)。

---

## 延伸阅读

- **本书相邻篇目**：
  - [PY-10｜语言机制与异步｜async/await、asyncio 事件循环与 Task/Future 调度](./10-coroutines-asyncio-loop.md) — 用单线程事件循环替代高并发 I/O 线程，并配合 `wakeup.fd` 处理信号。
  - [PY-13｜并发与并行｜GIL 演化、PEP 703 Free-Threading 与子解释器](./13-gil-free-threading-subinterp.md) — 单进程多核并行路线（`python3.15t` 与 `InterpreterPoolExecutor`）与 `multiprocessing` 的取舍。
  - [PY-14｜并发与并行｜无 GIL 内部基石：偏向引用计数、QSBR 与细粒度临界区](./14-brc-qsbr-critical-sections.md) — 1 B `PyMutex`、`parking_lot.c` 及 `PyOS_AfterFork_Child` 重置 BRC/QSBR 细节。
  - [PY-16｜内存与回收｜引用计数、永生对象、弱引用与析构陷阱](./16-refcount-immortal-weakref.md) — `Py_INCREF`/`Py_DECREF` 引发 `fork` CoW 雪崩与 `gc.freeze()` 实战。
  - [PY-19｜生态、扩展与诊断｜import 系统、模块锁死锁、冻结模块与 PEP 810 延迟导入](./19-import-system-lazy-imports.md) — `PyOS_BeforeFork` 抢占 `import` 锁背后的模块锁机制。
  - [PY-20｜生态、扩展与诊断｜C API、Stable ABI（abi3 / abi3t）、Buffer 协议与 Rust/C++ 扩展](./20-c-api-abi3-pyo3-extensions.md) — `Py_buffer` 零拷贝缓冲协议原理。
- **兄弟系列在线对照**：
  - [SRE-Runtime · 06 事件循环、协程与 GIL 并发陷阱](https://zyaochen.github.io/sre-runtime/06-event-loop-async-gil/) — 线上服务级并发治理视角。
  - [Go 源码长卷](https://zyaochen.github.io/go-source-scroll/) — 对照 M:N goroutine 动态栈与 CPython 1:1 OS 线程。
  - [SRE-System](https://zyaochen.github.io/sre-system/) — Linux 虚拟内存、CoW、futex、`tmpfs` 与 cgroup 内存统计原理。

## 参考文献

[1] CPython Core Developers. CPython 3.15.3 `Python/thread_pthread.h` (2026) [https://github.com/python/cpython/blob/v3.15.3/Python/thread_pthread.h](https://github.com/python/cpython/blob/v3.15.3/Python/thread_pthread.h)

[2] CPython Core Developers. CPython 3.15.3 `Modules/_threadmodule.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Modules/_threadmodule.c](https://github.com/python/cpython/blob/v3.15.3/Modules/_threadmodule.c)

[3] CPython Core Developers. CPython 3.15.3 `Modules/signalmodule.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Modules/signalmodule.c](https://github.com/python/cpython/blob/v3.15.3/Modules/signalmodule.c)

[4] CPython Core Developers. CPython 3.15.3 `Modules/posixmodule.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Modules/posixmodule.c](https://github.com/python/cpython/blob/v3.15.3/Modules/posixmodule.c)

[5] CPython Core Developers. CPython 3.15.3 `Lib/logging/__init__.py` (2026) [https://github.com/python/cpython/blob/v3.15.3/Lib/logging/__init__.py](https://github.com/python/cpython/blob/v3.15.3/Lib/logging/__init__.py)

[6] CPython Core Developers. CPython 3.15.3 `Lib/multiprocessing/context.py` (2026) [https://github.com/python/cpython/blob/v3.15.3/Lib/multiprocessing/context.py](https://github.com/python/cpython/blob/v3.15.3/Lib/multiprocessing/context.py)

[7] CPython Core Developers. CPython 3.15.3 `Lib/multiprocessing/forkserver.py` (2026) [https://github.com/python/cpython/blob/v3.15.3/Lib/multiprocessing/forkserver.py](https://github.com/python/cpython/blob/v3.15.3/Lib/multiprocessing/forkserver.py)

[8] CPython Core Developers. CPython 3.15.3 `Lib/multiprocessing/queues.py` (2026) [https://github.com/python/cpython/blob/v3.15.3/Lib/multiprocessing/queues.py](https://github.com/python/cpython/blob/v3.15.3/Lib/multiprocessing/queues.py)

[9] CPython Core Developers. CPython 3.15.3 `Lib/multiprocessing/connection.py` (2026) [https://github.com/python/cpython/blob/v3.15.3/Lib/multiprocessing/connection.py](https://github.com/python/cpython/blob/v3.15.3/Lib/multiprocessing/connection.py)

[10] CPython Core Developers. CPython 3.15.3 `Lib/multiprocessing/shared_memory.py` (2026) [https://github.com/python/cpython/blob/v3.15.3/Lib/multiprocessing/shared_memory.py](https://github.com/python/cpython/blob/v3.15.3/Lib/multiprocessing/shared_memory.py)

[11] CPython Core Developers. CPython 3.15.3 `Lib/multiprocessing/resource_tracker.py` (2026) [https://github.com/python/cpython/blob/v3.15.3/Lib/multiprocessing/resource_tracker.py](https://github.com/python/cpython/blob/v3.15.3/Lib/multiprocessing/resource_tracker.py)

[12] Python Documentation. `threading` — Thread-based parallelism (2026) [https://docs.python.org/3/library/threading.html](https://docs.python.org/3/library/threading.html)

[13] Python Documentation. `signal` — Set handlers for asynchronous events (2026) [https://docs.python.org/3/library/signal.html](https://docs.python.org/3/library/signal.html)

[14] Python Documentation. `multiprocessing` — Process-based parallelism (2026) [https://docs.python.org/3/library/multiprocessing.html](https://docs.python.org/3/library/multiprocessing.html)

[15] Python Documentation. `multiprocessing.shared_memory` — Shared memory for direct access across processes (2026) [https://docs.python.org/3/library/multiprocessing.shared_memory.html](https://docs.python.org/3/library/multiprocessing.shared_memory.html)

[16] Python Documentation. What's New In Python 3.12: Deprecated multi-threaded `os.fork()` (2023) [https://docs.python.org/3/whatsnew/3.12.html](https://docs.python.org/3/whatsnew/3.12.html)

[17] Python Documentation. What's New In Python 3.14: `forkserver` default start method & socket authentication (2025) [https://docs.python.org/3/whatsnew/3.14.html](https://docs.python.org/3/whatsnew/3.14.html)

[18] The Open Group. POSIX.1-2017 Base Specifications Issue 7: `fork()` (2018) [https://pubs.opengroup.org/onlinepubs/9699919799/functions/fork.html](https://pubs.opengroup.org/onlinepubs/9699919799/functions/fork.html)

[19] Itamar Turner-Trauring. Why your multiprocessing Pool is stuck (it's full of sharks!) (2018) [https://pythonspeed.com/articles/python-multiprocessing/](https://pythonspeed.com/articles/python-multiprocessing/)

[20] CPython Contributors. Issue #77906 (bpo-33725): Python crashes on macOS after fork with no exec (2018–2020) [https://github.com/python/cpython/issues/77906](https://github.com/python/cpython/issues/77906)

[21] Itamar Turner-Trauring, Gregory P. Smith (CPython). Issue #84559: `multiprocessing`'s default posix start method of `'fork'` is broken (2020–2024) [https://github.com/python/cpython/issues/84559](https://github.com/python/cpython/issues/84559)

[22] CPython Security Response Team. Issue #97514 (CVE-2022-42919): Linux specific local privilege escalation via the `multiprocessing` `forkserver` start method (2022) [https://github.com/python/cpython/issues/97514](https://github.com/python/cpython/issues/97514)

[23] CPython Contributors. Issue #155717: `forkserver` requires a writeable temp file system (2026) [https://github.com/python/cpython/issues/155717](https://github.com/python/cpython/issues/155717)

[24] Gregory P. Smith (CPython). Issue #146313: `multiprocessing` `ResourceTracker` can deadlock at shutdown when `os.fork` was used (2026) [https://github.com/python/cpython/issues/146313](https://github.com/python/cpython/issues/146313)

[25] Davin Potts et al. (CPython). Issue #82300 (bpo-38119): `resource_tracker` destroys shared memory segments when other processes should still have valid access (2019–2024) [https://github.com/python/cpython/issues/82300](https://github.com/python/cpython/issues/82300)

[26] CPython Contributors. PR #110778: `gh-82300`: Add `track` parameter to shared memory (2023) [https://github.com/python/cpython/pull/110778](https://github.com/python/cpython/pull/110778)

[27] Amogh Desai et al. (Apache Airflow). Issue #71707: Task subprocess can deadlock permanently when Linux `fork()` inherits a held OpenSSL lock from the supervisor (2026) [https://github.com/apache/airflow/issues/71707](https://github.com/apache/airflow/issues/71707)

[28] Apache Airflow Contributors. PR #72164: Allow opting into `fork+exec` task processes via `execute_tasks_new_python_interpreter` (2026) [https://github.com/apache/airflow/pull/72164](https://github.com/apache/airflow/pull/72164)

[29] PyTorch Contributors. Issue #17199: Deadlock with `multiprocessing` (using `fork`) and OpenMP (2019) [https://github.com/pytorch/pytorch/issues/17199](https://github.com/pytorch/pytorch/issues/17199)

[30] gRPC Authors. gRPC Python Fork Support Documentation (2026) [https://github.com/grpc/grpc/blob/master/doc/fork_support.md](https://github.com/grpc/grpc/blob/master/doc/fork_support.md)

---

上一篇：[PY-14｜并发与并行｜无 GIL 内部基石：偏向引用计数、QSBR 与细粒度临界区](./14-brc-qsbr-critical-sections.md) · [目录](./README.md) · 下一篇：[PY-16｜内存与回收｜引用计数、永生对象、弱引用与析构陷阱](./16-refcount-immortal-weakref.md)
