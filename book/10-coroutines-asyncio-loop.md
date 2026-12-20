# PY-10｜语言机制与异步｜async/await、asyncio 事件循环与 Task/Future 调度

> **一句话**：CPython 3.15 的 `asyncio` 依托内嵌 `_PyInterpreterFrame` 的原生协程、C 层内联回调槽的 `FutureObj`/`TaskObj` 状态机与基于 `selectors` 的单线程 `_run_once()` 调度内核，以每挂起任务 760 B 起的轻量代价承载数万并发 I/O，并在 3.11–3.15 补齐 `TaskGroup` 结构化并发与零侵入进程外任务树自省；其不可逾越的底线在于单线程协作调度——任一同步阻塞调用都会冻结整环，未保强引用的后台任务仍会被 GC 随机回收。
>
> 🎯 **这篇文档解决什么问题**：讲清 `async`/`await` 在 `Objects/genobject.c` 与 `Modules/_asynciomodule.c` 中的 C 层握手与对象内存布局，拆解 `BaseEventLoop._run_once()` 中 `_ready` 双端队列、`_scheduled` 定时器最小堆、`socketpair` 自管道与 `eager_task_factory` 的调度边界，剖析 `TaskGroup` 取消计数状态机与 Python 3.14/3.15 进程外 `ps`/`pstree` 自省原理，并给出可复算的阻塞排队模型、三起真实公开事故复盘与 12 条上线检查项。
>
> 使用方式：适合排查线上 `asyncio` 尾延迟抖动、健康探针超时、后台任务莫名消失、取消传播失控以及评估 `uvloop` 或执行器卸载策略的工程师。文中源码锚定 CPython 3.15.3，公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

- **结论 1（C 层对象瘦身与十万并发底座）**：CPython 3.15.3 在 `Modules/_asynciomodule.c` 将 `FutureObj` 压至 112 B C 结构（LP64 含 GC 与托管预头共 144 B）、`TaskObj` 压至 168 B（总计 200 B），依靠 `fut_callback0`/`fut_context0` 单回调内联槽省去 120 B 容器分配，并配上限 255 的 `FutureIter` 空闲链表[[1]](https://github.com/python/cpython/blob/v3.15.3/Modules/_asynciomodule.c)。单挂起 I/O 任务全套最小堆占用仅 760 B，10 万并发任务约 72.48 MiB，远低于同规模 OS 线程默认 781.25 GiB 虚拟栈与约 6,250.0 MiB 常驻栈内存。
- **结论 2（单轮 `_run_once()` 以 `ntodo` 快照守住 I/O 活性）**：`Lib/asyncio/base_events.py` 每轮循环依次执行取消定时器清理（规模超 100 且取消占比超 50% 触发全堆重建）、计算 `select(timeout)`（上限 86,400 s）、收割 `epoll`/`kqueue` 事件、搬运到期定时器，最后仅弹出进入批处理前快照的 `ntodo = len(self._ready)` 个 `Handle`[[2]](https://github.com/python/cpython/blob/v3.15.3/Lib/asyncio/base_events.py)。回调中追加的 `call_soon` 留到下一轮 I/O 轮询之后执行，避免纯内存回调风暴饿死网络套接字。
- **结论 3（`create_task()` 依然只挂不保活，强引用由调用方负责）**：Python 3.14 将任务注册表从全局 `WeakSet` 重构为 `PyThreadState.asyncio_tasks_head` 侵入式双向链表，消除了多线程与 Free-Threading 争用[[1]](https://github.com/python/cpython/blob/v3.15.3/Modules/_asynciomodule.c)[[8]](https://github.com/python/cpython/blob/v3.15.3/InternalDocs/asyncio.md)。然而侵入式链表同样不增加引用计数——CPython `#91887` 于 2026 年 12 月正式以 `not_planned` 关闭（每环强持任务会使 10 万次创建取消从 285 ms 增至 580 ms、残留内存从 30 MB 升至 90 MB）[[23]](https://github.com/python/cpython/issues/91887)。裸调 `create_task()` 不存集合或 `TaskGroup` 仍会导致任务在 GC 周期中途消失[[24]](https://textual.textualize.io/blog/2023/02/11/the-heisenbug-lurking-in-your-async-code/)。
- **结论 4（结构化并发进入 3.15 成熟期，取消计数是核心护栏）**：`TaskObj` 维护 `task_num_cancels_requested` 计数器与 `cancelling()`/`uncancel()` 协议[[1]](https://github.com/python/cpython/blob/v3.15.3/Modules/_asynciomodule.c)，支撑 `TaskGroup`（PEP 654）与 `asyncio.timeout()` 区分内部中止与外部取消[[4]](https://github.com/python/cpython/blob/v3.15.3/Lib/asyncio/taskgroups.py)[[5]](https://github.com/python/cpython/blob/v3.15.3/Lib/asyncio/timeouts.py)[[14]](https://peps.python.org/pep-0654/)。Python 3.15 补齐 `TaskGroup.cancel()` 并修复了 `eager_task_factory` 取消泄露（`#128588`）与外部超时被吞（`#155433`）两起边界缺陷[[21]](https://docs.python.org/3/whatsnew/3.15.html)[[28]](https://github.com/python/cpython/issues/128588)[[29]](https://github.com/python/cpython/issues/155433)。
- **结论 5（协作式阻塞会引发超线性放大，进程外自省补齐观测盲区）**：800 req/s 基线下单次 50 ms 同步调用即积压 40 个请求并制造 62.5 ms 恢复窗口；vLLM `#34789` 将同步多模态预处理移出事件循环后，`/health` 中位延迟从 222.44 ms 降至 0.70 ms（318 倍），P99 从 1,641.53 ms 降至 18.88 ms（87 倍）[[26]](https://github.com/vllm-project/vllm/pull/34789)。Python 3.14/3.15 借 `AsyncioDebug` 偏移节提供 `python -m asyncio ps/pstree` 与 Tachyon `--async-aware`，无需插桩即可从外部还原跨线程任务等待树与死锁环[[7]](https://github.com/python/cpython/blob/v3.15.3/Lib/asyncio/tools.py)[[20]](https://docs.python.org/3/whatsnew/3.14.html)[[21]](https://docs.python.org/3/whatsnew/3.15.html)。

本篇沿全书四维展开：结构维度剖析 `PyCoroObject` 嵌入帧、`FutureObj`/`TaskObj` 字节布局、`Handle`/`TimerHandle` 槽位与 `Py_AsyncioModuleDebugOffsets` 调试偏移表；时序维度追踪 `fut_blocking` 握手、`_run_once()` 五步调度、`socketpair` 跨线程唤醒、`eager_task_factory` 原地首步与 `TaskGroup` 收口流转；成本维度量化 10 万任务内存占用与 OS 线程栈对照、定时器堆 50% 压缩留存与 M/G/1 阻塞排队放大；演进维度串联 PEP 3156 到 PEP 492/525/654/768 与 Python 3.15 `TaskGroup.cancel()`，再以三起公开事故、一组网关算例与 12 条 Runbook 收口。

![Python 异步从生成器协程演进至结构化并发与自省](assets/10-coroutines-asyncio-loop/fig-01.svg)

| 章节 | 回答的线上问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | `async/await` 与 `Task`/`Future` 底层怎么配合，每任务占多少内存 | `PyCoroObject`、`FutureObj` 内联回调、`fut_blocking` 与每线程链表 | `sys.getsizeof()`、`asyncio.all_tasks()` |
| 第 2 章 | 事件循环一轮怎么调度 I/O、定时器与回调，跨线程怎么唤醒 | `_run_once()` 五阶段、`ntodo` 快照、50% 堆重建、`socketpair` 与急切首步 | `PYTHONASYNCIODEBUG=1`、`slow_callback_duration` |
| 第 3 章 | 为什么不能乱吞 `CancelledError`，`TaskGroup` 与 `timeout()` 如何协作 | `task_num_cancels_requested`、`uncancel()`、`_abort()` 与 `TaskGroup.cancel()` | `task.cancelling()`、`asyncio.TaskGroup` |
| 第 4 章 | 同步阻塞为何拖垮全服，`uvloop` 加速在哪，线上卡死怎样零侵入定位 | M/G/1 排队放大、`libuv` C 循环、`AsyncioDebug` 偏移节与 `RemoteUnwinder` | `python -m asyncio pstree`、`profiling.sampling` |
| 第 5 章 | 真实项目在任务丢失、循环阻塞与 `TaskGroup` 取消上踩过哪些坑 | Textualize/`#91887` 弱引用回收、vLLM `#34789`、CPython `#128588`/`#155433` | Ruff `RUF006`、Watchdog 探针 |
| 第 6 章 | 上线前与故障时怎样用量化阈值守住异步服务稳定性 | 12 条覆盖慢回调、滞后探针、强引用门禁、线程池边界与自省的检查项 | `python3.15 -m asyncio ps`、`asyncio.print_call_graph()` |

---

## 第 1 章 · 原生协程、Awaitable 协议与 C 层 `Future`/`Task` 对象模型

### 1.1 `PyCoroObject` 与 `GET_AWAITABLE`：复用生成器帧栈却切断迭代混用

Python 3.4 的 PEP 3156 用 `@asyncio.coroutine` 加 `yield from` 搭建 `asyncio`[[11]](https://peps.python.org/pep-3156/)，却让普通生成器与协程共享 `PyGen_Type`，既可能误入 `for` 循环，也易因漏写 `yield from` 静默不执行。Python 3.5 的 PEP 492 引入独立语法 `async def`/`await` 与 `PyCoro_Type`（标志 `CO_COROUTINE`）[[12]](https://peps.python.org/pep-0492/)。查阅 CPython 3.15.3 `Include/internal/pycore_interpframe_structs.h`，生成器、原生协程与异步生成器（PEP 525[[13]](https://peps.python.org/pep-0525/)）共享 `_PyGenObject_HEAD` 并将 `_PyInterpreterFrame` 直接内嵌在对象末尾[[10]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_interpframe_structs.h)：

```c
// Include/internal/pycore_interpframe_structs.h (CPython 3.15.3)
#define _PyGenObject_HEAD(prefix) \
    PyObject_HEAD \
    PyObject *prefix##_weakreflist; \
    PyObject *prefix##_name; \
    PyObject *prefix##_qualname; \
    _PyErr_StackItem prefix##_exc_state; \
    PyObject *prefix##_origin_or_finalizer; \
    char prefix##_hooks_inited, prefix##_closed, prefix##_running_async; \
    int8_t prefix##_frame_state; \
    _PyInterpreterFrame prefix##_iframe;

struct _PyCoroObject { _PyGenObject_HEAD(cr) };
```

执行 `await expr` 时，虚拟机发射 `GET_AWAITABLE` 并进入 `SEND` 自适应家族（`SEND_GEN`/`SEND_VIRTUAL`/`SEND_ASYNC_GEN`）委派循环。`Objects/genobject.c` 中的 `_PyCoro_GetAwaitableIter()` 执行两道校验[[9]](https://github.com/python/cpython/blob/v3.15.3/Objects/genobject.c)：对 `PyCoro_Type` 直接返回自身（刻意不实现 `tp_iter`，未启动即析构触发 `RuntimeWarning: coroutine '...' was never awaited`）；对其余对象查询 `tp_as_async->am_await`（即 `__await__()`）并强制要求返回值满足 `PyIter_Check()` 且非协程，否则抛 `TypeError`。因此协程之间通过 `await sub_coro()` 沿 `cr_await` 链在虚拟机内零调度切换（详见 [PY-09](./09-iterators-generators-yield.md)），只有最底层落在 `Future.__await__()` 时才把未完成 `Future` 冒泡给外层 `Task` 挂起。

### 1.2 `FutureObj` 与 `TaskObj` 内存剖面：内联回调槽、`FutureIter` freelist 与侵入式链表

CPython 3.6 起将 `Future`/`Task` 下沉至 `Modules/_asynciomodule.c`，在 3.15.3 中针对高并发内存与 Free-Threading 做了多层压缩[[1]](https://github.com/python/cpython/blob/v3.15.3/Modules/_asynciomodule.c)：

```c
// Modules/_asynciomodule.c (CPython 3.15.3, LP64)
typedef enum { STATE_PENDING, STATE_CANCELLED, STATE_FINISHED } fut_state;

#define FutureObj_HEAD(prefix) \
    PyObject_HEAD \
    PyObject *prefix##_loop; \
    PyObject *prefix##_callback0;       /* 内联第 1 回调，免建 list+tuple */ \
    PyObject *prefix##_context0; \
    PyObject *prefix##_callbacks;       /* >=2 个回调时才懒分配 list */ \
    PyObject *prefix##_exception, *prefix##_exception_tb, *prefix##_result; \
    PyObject *prefix##_source_tb, *prefix##_cancel_msg, *prefix##_cancelled_exc; \
    PyObject *prefix##_awaited_by;      /* 单等待者直存指针，多等待者升 set */ \
    fut_state prefix##_state; \
    char prefix##_is_task, prefix##_awaited_by_is_set; \
    unsigned prefix##_log_tb: 1, prefix##_blocking: 1;

typedef struct { FutureObj_HEAD(fut) } FutureObj; // basicsize 112 B (总 144 B)

typedef struct TaskObj {
    FutureObj_HEAD(task)
    unsigned task_must_cancel: 1, task_log_destroy_pending: 1;
    int task_num_cancels_requested;     // 取消请求计数，支撑 uncancel()
    PyObject *task_fut_waiter, *task_coro, *task_name, *task_context;
    struct llist_node task_node;        // 侵入式双向链表节点 (16 B)
#ifdef Py_GIL_DISABLED
    uint64_t task_tstate_id;            // 无 GIL 构建记录注册线程 ID (+8 B)
#endif
} TaskObj;                              // basicsize 168 B (总 200 B)
```

![FutureObj 与 TaskObj 用内联槽与侵入式链表压低开销](assets/10-coroutines-asyncio-loop/fig-02.svg)

上述布局包含五处关键优化：

1. **单回调内联槽（`fut_callback0`/`fut_context0`）**：绝大多数 I/O `Future` 只挂一个 `TaskWakeupDef` 回调，首回调直存内联槽，省去 64 B `list` 与 56 B 二元组共 120 B；10 万并发仅此项节余 11.44 MiB。
2. **`fut_awaited_by` 懒升级与位域紧致拼接**：1:1 等待直接存等待者指针（`fut_awaited_by_is_set == 0`），出现第二等待者才升为 `PySet`；`FutureObj_HEAD` 末尾 2 位与 `TaskObj` 首部 2 位连续打包，零额外填充。
3. **`task_name` 延迟格式化**：未传 `name` 时仅将递增计数 `state->task_name_counter` 以 `PyLong` 存入 `task_name`，调用 `get_name()` 时才格式化 `"Task-%S"` 并回写，消除短命任务字符串分配。
4. **`FutureIter` 空闲链表**：`Future.__await__()` 返回 40 B 的 `futureiterobject`（basicsize 24 B + 16 B GC 头），释放时归还每解释器容量 `Py_futureiters_MAXFREELIST = 255` 的空闲链表（`Include/internal/pycore_freelist_state.h`）。

LP64 标准构建下（CPython 3.15.3 结构，经 Python 3.14.7 `sys.getsizeof` 实测逐项一致），单挂起 I/O 任务最小全套占用 760 B（`TaskObj` 200 B + 最小 `PyCoroObject` 192 B + `FutureObj` 144 B + `TimerHandle` 120 B + `FutureIter` 40 B + `TaskWakeupDef` 约 64 B）。按 `calc/10.py` 对照 OS 线程：

| 并发规模（`calc/10.py`） | 最小挂起任务（760 B） | 典型业务任务（4 KiB） | 单回调内联节余 | OS 线程虚拟栈（8 MiB） | OS 线程常驻栈（64 KiB） | 常驻内存倍率 |
|---|---|---|---|---|---|---|
| 10,000 并发 | 7.25 MiB | 39.06 MiB | 1.14 MiB | 78.12 GiB | 625.0 MiB | 86.2x |
| 100,000 并发 | 72.48 MiB | 390.62 MiB | 11.44 MiB | 781.25 GiB | 6,250.0 MiB | 86.2x |

### 1.3 `Future`/`Task` 状态机与 `task_step()` / `task_wakeup()` 驱动闭环

`Task` 继承 `Future`，借助三态枚举（`STATE_PENDING`、`STATE_CANCELLED`、`STATE_FINISHED`）与 `fut_blocking` 握手位连接协程与事件循环[[1]](https://github.com/python/cpython/blob/v3.15.3/Modules/_asynciomodule.c)。

![TaskObj 以 fut_blocking 握手与三态机驱动协程挂起唤醒](assets/10-coroutines-asyncio-loop/fig-03.svg)

一次 `await fut` 挂起与唤醒走过五步闭环：

1. **入队与进入（`task_step()`）**：`create_task()` 经 `task_call_step_soon()` 把 `TaskStepMethWrapper` 排入 `_ready`；执行时 `enter_task()` 设置线程级 `asyncio_running_task`，随后 `task_step_impl()` 调用 `PyIter_Send(coro, Py_None, &result)`（或遇 `task_must_cancel` 注入 `coro.throw(exc)`）。
2. **`fut_blocking` 握手（`FutureIter_am_send_lock_held()`）**：遇到 `STATE_PENDING` 的 `Future` 时置 `fut_blocking = 1` 并返回 `PYGEN_NEXT` 使 `fut` 冒泡到 `Task`；若重复触发且 `fut_blocking` 已为 1，则抛 `RuntimeError("await wasn't used with future")`；若 `Future` 已完成则直接 `PYGEN_RETURN` 免挂起。
3. **挂起登记（`task_step_handle_result_impl()`）**：校验非自等待、同循环（`fut_loop == task_loop`）与 `fut_blocking == 1` 后将其清零，写入 `awaited_by` 边、挂载 `TaskWakeupDef` 回调、记录 `task_fut_waiter = result`，最后 `leave_task()` 让出事件循环。
4. **异步唤醒（`future_set_result()` → `task_wakeup()`）**：`Future` 完成时通过 `call_soon()` 异步排入 `task_wakeup`（防止深层同步递归爆栈），唤醒后移除 `awaited_by` 边并推进下一轮 `task_step()`。
5. **`asyncio.sleep(0)` 零 `Future` 快路径**：`Lib/asyncio/tasks.py:705-721` 在 `delay <= 0` 时执行 `await __sleep0()`（裸 `yield`）[[3]](https://github.com/python/cpython/blob/v3.15.3/Lib/asyncio/tasks.py)，`task_step_handle_result_impl()` 命中 `result == Py_None` 直接调用 `task_call_step_soon()` 让出一轮循环，完全跳过 `Future` 与 `TimerHandle` 分配。

### 1.4 Python 3.14 任务注册表重构：从全局 `WeakSet` 到每线程侵入式双向链表

Python 3.13 及以前，`_asyncio` 用全局 `WeakSet`（`scheduled_tasks`）存所有任务、用全局字典 `current_tasks` 映射 `{EventLoop: Task}`，推高 GC 弱引用回调开销，多线程迭代 `all_tasks()` 不安全，在 Free-Threading 下更形成全局锁热点[[8]](https://github.com/python/cpython/blob/v3.15.3/InternalDocs/asyncio.md)。

Python 3.14（`cpython#128002`、`#129898`）在 `Modules/_asynciomodule.c` 将注册表彻底重构并在 3.15.3 沿用[[1]](https://github.com/python/cpython/blob/v3.15.3/Modules/_asynciomodule.c)[[8]](https://github.com/python/cpython/blob/v3.15.3/InternalDocs/asyncio.md)[[20]](https://docs.python.org/3/whatsnew/3.14.html)：

- **每线程循环双向链表**：`PyThreadState` 新增 `asyncio_tasks_head`，每个 `TaskObj` 内嵌 `task_node`，同线程 `register_task()`/`unregister_task()` 零分配、零加锁；线程销毁时若仍有跨线程被引用的残留任务，通过 `llist_concat` 移入 `PyInterpreterState.asyncio_tasks_head`（受 `asyncio_tasks_lock` 保护）。无 GIL 构建中若异线程析构任务（`task_tstate_id != tstate->id`），触发 `_PyEval_StopTheWorld()` 安全摘链；仅非原生 `Task` 子类回退至 `non_asyncio_tasks` `WeakSet`。
- **每线程当前循环与当前任务**：`PyThreadState` 直接保存 `asyncio_running_loop` 与 `asyncio_running_task`，使 `get_running_loop()` 与 `current_task()` 免除字典查找，同时把任务拓扑固化在固定内存偏移，一举支撑标准循环与 `uvloop` 的进程外任务树自省。

---

## 第 2 章 · `BaseEventLoop._run_once()` 调度内核：`_ready`、`_scheduled` 与 `selectors`

### 2.1 一轮事件循环 tick 的五步时序与 `ntodo` 快照防饿死边界

CPython 标准异步事件循环的核心代码集中在 `Lib/asyncio/base_events.py` 的 `BaseEventLoop._run_once()`（第 1996–2081 行）[[2]](https://github.com/python/cpython/blob/v3.15.3/Lib/asyncio/base_events.py)。每个 `BaseEventLoop` 实例维护两套调度队列：存放立即就绪回调的 FIFO 双端队列 `self._ready = collections.deque()`，以及按触发单调时间 `_when` 排序的定时器最小堆 `self._scheduled = []`（`heapq` 维护），时间基准统一采用 `time.monotonic()` 避免系统校时跳变。

![单轮 _run_once 按清理、轮询、搬运与快照批次推进](assets/10-coroutines-asyncio-loop/fig-04.svg)

精读 `Lib/asyncio/base_events.py:1996-2081`，一轮 `_run_once()` 严格按五个阶段推进[[2]](https://github.com/python/cpython/blob/v3.15.3/Lib/asyncio/base_events.py)：

```python
# Lib/asyncio/base_events.py (CPython 3.15.3, 精简核心路径)
def _run_once(self):
    sched_count = len(self._scheduled)
    if (sched_count > _MIN_SCHEDULED_TIMER_HANDLES and
        self._timer_cancelled_count / sched_count >
            _MIN_CANCELLED_TIMER_HANDLES_FRACTION):
        new_scheduled = [h for h in self._scheduled if not h._cancelled]
        heapq.heapify(new_scheduled)
        self._scheduled = new_scheduled
        self._timer_cancelled_count = 0
    else:
        while self._scheduled and self._scheduled[0]._cancelled:
            self._timer_cancelled_count -= 1
            handle = heapq.heappop(self._scheduled)
            handle._scheduled = False

    timeout = None
    if self._ready or self._stopping:
        timeout = 0
    elif self._scheduled:
        timeout = self._scheduled[0]._when - self.time()
        if timeout > MAXIMUM_SELECT_TIMEOUT:
            timeout = MAXIMUM_SELECT_TIMEOUT
        elif timeout < 0:
            timeout = 0

    event_list = self._selector.select(timeout)
    self._process_events(event_list)
    event_list = None

    now = self.time()
    end_time = now + max(self._clock_resolution, math.ulp(now))
    while self._scheduled:
        handle = self._scheduled[0]
        if handle._when >= end_time:
            break
        handle = heapq.heappop(self._scheduled)
        handle._scheduled = False
        self._ready.append(handle)

    ntodo = len(self._ready)
    for i in range(ntodo):
        handle = self._ready.popleft()
        if handle._cancelled:
            continue
        handle._run()  # debug 模式下记录耗时并对照 slow_callback_duration (0.1 s)
```

这五步中有三处精妙的边界设计直接影响线上行为：

1. **`timeout = 0` 的非阻塞收割语义**：当 `self._ready` 非空时，循环并不会跳过 `self._selector.select()`，而是以 `timeout = 0` 发起一次非阻塞系统调用，把内核已经就绪的套接字事件收进队列，确保高负载回调期间网络收包仍能及时推进；若 `_ready` 为空且 `_scheduled` 存在未来定时器，则将 `timeout` 截断在 `MAXIMUM_SELECT_TIMEOUT = 24 * 3600`（86,400 s），规避部分平台 `epoll_wait`/`kevent` 对超大超时溢出的限制[[2]](https://github.com/python/cpython/blob/v3.15.3/Lib/asyncio/base_events.py)。
2. **`end_time = now + max(self._clock_resolution, math.ulp(now))` 时钟抖动补偿**：在低分辨率时钟平台（例如部分虚拟化或 Windows 时钟）上，连续两次读取 `self.time()` 可能相等或差一个浮点最低有效位（ULP），加上时钟分辨率与 `math.ulp(now)` 的较大值，可避免已应触发的定时器白白多等一轮 `select()`。
3. **`ntodo = len(self._ready)` 固定批次隔离**：循环体只弹出进入阶段五时队列中已有的 `ntodo` 个 `Handle`。如果某个协程执行 `await asyncio.sleep(0)` 或回调再次调用 `loop.call_soon()`，新 `Handle` 会排在 `ntodo` 之后，留到下一轮 `_run_once()` 做完 `select()` 之后再执行。这一设计以极低成本杜绝了"内存就绪任务无限自我续期饿死网络 I/O"的活锁。

### 2.2 定时器最小堆惰性取消、50% 压缩阈值与 `Handle` 内存成本

网络服务常为每个请求挂超时定时器，绝大多数正常请求在到期前就调用 `TimerHandle.cancel()`。为避免从二叉堆中间删除节点的 $`O(N)`$ 扫描，`BaseEventLoop` 采用惰性取消[[2]](https://github.com/python/cpython/blob/v3.15.3/Lib/asyncio/base_events.py)：`TimerHandle.cancel()`（`Lib/asyncio/events.py`）仅以 $`O(1)`$ 置 `_cancelled = True`、清空 `_callback`/`_args` 并递增 `_timer_cancelled_count`；`_run_once()` 日常只弹出堆顶已取消节点，仅当堆长超 `_MIN_SCHEDULED_TIMER_HANDLES = 100` 且死节点比例超 `_MIN_CANCELLED_TIMER_HANDLES_FRACTION = 0.5` 时才做一次 $`O(N)`$ `heapq.heapify()` 重建。

按 `calc/10.py` 复算：每个 `TimerHandle` 占 120 B（basicsize 88 B）加列表指针 8 B 共 128 B。100,000 个定时器共占 12.21 MiB（单次入/出堆约 $`\log_2(100000) \approx 16.61`$ 次比较）；若堆顶存活而后续 49,999 个已取消（49.999%，恰未越 50%），堆中滞留 6.10 MiB 死壳；越过 50% 后重建立刻压回 6.10 MiB。所有 `Handle`（104 B）与 `TimerHandle`（120 B）创建时默认经 `contextvars.copy_context()` 捕获 HAMT 异步上下文（$`O(1)`$ 拷贝，见 [PY-11](./11-contextvars-hamt-exceptions.md)），并在 `_run()` 中以 `self._context.run()` 还原。

### 2.3 跨线程唤醒：`call_soon_threadsafe()` 与 `socketpair` 自管道机制

`BaseEventLoop` 常规方法均非线程安全；外部线程向循环注入回调需走 `loop.call_soon_threadsafe()`（`Lib/asyncio/base_events.py:881-893`）与 `BaseSelectorEventLoop` 的自管道（`Lib/asyncio/selector_events.py:119-159`）[[2]](https://github.com/python/cpython/blob/v3.15.3/Lib/asyncio/base_events.py)[[6]](https://github.com/python/cpython/blob/v3.15.3/Lib/asyncio/selector_events.py)[[17]](https://docs.python.org/3/library/asyncio-eventloop.html)：初始化时 `_make_self_pipe()` 用 `socket.socketpair()` 建立一对非阻塞本地套接字 `_ssock`/`_csock` 并把 `_ssock` 注册进 `selectors.DefaultSelector()`；跨线程调用创建带 `threading.RLock()` 的 `_ThreadSafeHandle` 原子追加进 `_ready`，随即 `_write_to_self()` 往 `_csock` 写入 1 字节 `b'\0'` 打断阻塞中的 `epoll_wait`/`kevent`。`run_in_executor()` 与 `asyncio.to_thread()` 的结果回传皆依赖此通路。

### 2.4 `eager_task_factory` 同步首步优化与边界代价（Python 3.12+）

对高缓存命中短协程，常规 `create_task()` 仍要构造 `Handle` 并等下一批调度。Python 3.12 引入 `asyncio.eager_task_factory` 与 `Task(..., eager_start=True)`（`Lib/asyncio/tasks.py:1036-1064`、`Modules/_asynciomodule.c:3480-3538`）[[1]](https://github.com/python/cpython/blob/v3.15.3/Modules/_asynciomodule.c)[[3]](https://github.com/python/cpython/blob/v3.15.3/Lib/asyncio/tasks.py)[[16]](https://docs.python.org/3/library/asyncio-task.html)：`task_eager_start()` 用 `swap_current_task()` 暂存父任务并 `_PyContext_Enter()` 原地跑完首个 `task_step_impl()`。若协程未挂起即返回，立刻摘链、跳过 `_ready` 排队并提前 `clear_task_coro()`；若遇到未完成 `Future` 则还原父任务、退回常规异步调度。代价是改变了父子首步执行顺序、增加递归创建栈深，并在早期版本触发了 `TaskGroup` 取消泄露（见第 5.3 节）。

---

## 第 3 章 · 取消传播、结构化并发 `TaskGroup` 与超时状态机

### 3.1 协作式取消与 `task_num_cancels_requested` 计数器

`asyncio` 取消本质上是协作式异常注入：`task.cancel(msg)` 在下一次恢复点向协程 `throw(CancelledError(msg))`[[16]](https://docs.python.org/3/library/asyncio-task.html)。Python 3.8 将 `CancelledError` 升为 `BaseException` 避免被 `except Exception:` 误吞；Python 3.11 在 `Modules/_asynciomodule.c:2591-2680` 引入整数计数 `task_num_cancels_requested` 与 `cancelling()`/`uncancel()` 区分嵌套取消归属[[1]](https://github.com/python/cpython/blob/v3.15.3/Modules/_asynciomodule.c)：`Task.cancel()` 先加计数并优先穿透取消 `task_fut_waiter`，失败才置 `task_must_cancel = 1`；结构化管理器把某次取消转为业务异常后调 `uncancel()` 减计数，归零时才清 `task_must_cancel`。业务代码清理后只需重抛 `CancelledError`，绝不私吞。

### 3.2 `TaskGroup`（PEP 654）内部状态机与 Python 3.15 `TaskGroup.cancel()`

相比不取消兄弟任务、只留首错且不等待清理的 `asyncio.gather()`，Python 3.11 随 PEP 654 引入的 `asyncio.TaskGroup`（`Lib/asyncio/taskgroups.py`）将全部子任务锁在 `async with` 作用域内[[4]](https://github.com/python/cpython/blob/v3.15.3/Lib/asyncio/taskgroups.py)[[14]](https://peps.python.org/pep-0654/)：

![TaskGroup 以取消计数与 abort 状态机协调父子收口](assets/10-coroutines-asyncio-loop/fig-05.svg)

1. **强引用托管与连边**：`tg.create_task()` 拒绝未进入、已退出或 `_aborting` 状态（先 `coro.close()` 再抛 `RuntimeError`），随后将任务加入 `self._tasks`、经 `future_add_to_awaited_by()` 建立父子依赖边、挂 `_on_task_done` 回调，并在 `finally: del task` 避开 `gh-128552` 异常栈帧引用环。
2. **失败打断与强制排空**：任一子任务抛非 `CancelledError` 时，`_on_task_done()` 记入 `self._errors`、调 `_abort()` 取消其余子任务、置 `_parent_cancel_requested = True` 并主动 `self._parent_task.cancel()` 打断块内 `await`。`_aexit()` 在 `while self._tasks:` 中反复 `await self._on_completed_fut`，即便父任务被外部多次取消也不提前离场，直至所有子任务完成。
3. **取消核计与异常合并**：`SystemExit`/`KeyboardInterrupt` 优先原样抛出；`_parent_cancel_requested` 为真时调用 `_parent_task.uncancel()`，归零则不传 `CancelledError`，未归零则按 `gh-155433` 修复保留外部 `pending_cancellation_error`[[29]](https://github.com/python/cpython/issues/155433)；其余非取消错误合并为 `BaseExceptionGroup('unhandled errors in a TaskGroup', self._errors) from None`（全为 `Exception` 时自动成 `ExceptionGroup`，配 `except*` 拆分见 [PY-11](./11-contextvars-hamt-exceptions.md)；唯一错误为块内 `GeneratorExit` 时特例原样重抛）。
4. **Python 3.15 新增 `TaskGroup.cancel()`（`gh-127214`）**：`Lib/asyncio/taskgroups.py:309-334` 提供幂等主动短路接口，取消所有未完成子任务与父块并令 `async with` 无 `CancelledError` 退出（进入前调用则置 `_cancel_on_enter = True`），告别过去构造假异常子任务的脆弱样板[[21]](https://docs.python.org/3/whatsnew/3.15.html)。

### 3.3 `asyncio.timeout()`、`asyncio.shield()` 与 PEP 525 异步生成器关停

- **`asyncio.timeout()` 原地五态机（`Lib/asyncio/timeouts.py`）**：维护 `CREATED/ENTERED/EXPIRING/EXPIRED/EXITED`，不新建包裹任务，支持 `reschedule()` 动态续期[[5]](https://github.com/python/cpython/blob/v3.15.3/Lib/asyncio/timeouts.py)。进入时快照 `self._cancelling = task.cancelling()`；到期仅调用 `task.cancel()`；退出时仅在 `task.uncancel() <= self._cancelling` 时将 `CancelledError` 转为 `TimeoutError`，若叠加外部取消则优先放行 `CancelledError`。
- **`asyncio.shield()` 自由飞行风险**：`shield()` 仅用外壳拦截取消[[3]](https://github.com/python/cpython/blob/v3.15.3/Lib/asyncio/tasks.py)；外层取消退出后若调用方未保内层 `Task` 强引用，内层会变无引用任务被 GC 回收（`cpython#91887`[[23]](https://github.com/python/cpython/issues/91887)），需先存强引用集合再 `shield(t)`。
- **异步生成器钩子与 `Runner` 关停**：`BaseEventLoop` 通过 `sys.set_asyncgen_hooks()`（PEP 525[[13]](https://peps.python.org/pep-0525/)）以 `firstiter` 登记 `loop._asyncgens`，对象将回收时由 `finalizer` 调度 `create_task(agen.aclose())` 执行 `finally:` 异步清理[[8]](https://github.com/python/cpython/blob/v3.15.3/InternalDocs/asyncio.md)。`asyncio.Runner`（`Lib/asyncio/runners.py`）在主线程接管 `SIGINT` 转为 `main_task.cancel()`（`uncancel() == 0` 还原为 `KeyboardInterrupt`），关停依次排空 `_cancel_all_tasks()` → `shutdown_asyncgens()` → `shutdown_default_executor()`。

---

## 第 4 章 · 阻塞饿死定量模型、`uvloop` 架构对照与 3.14/3.15 进程外自省

### 4.1 协作式单线程的阻塞放大模型：为什么一次同步调用拖垮全服

在多核抢占式线程中，单个线程卡在同步调用里通常只会消耗自己那 1 条执行流；但在单线程协作式事件循环里，当前协程只要不执行 `await` 交还控制权，`_run_once()` 就无法进入下一次 `select()` 与 `_ready.popleft()`，整进程的全部并发请求、连接保活心跳、超时定时器与 Kubernetes `/health` 存活探针会一起冻结。

![单次同步阻塞会冻结循环并制造尾延迟与定时漂移](assets/10-coroutines-asyncio-loop/fig-06.svg)

建立可复算的阻塞放大模型（详见 `calc/10.py`）：设正常异步服务每请求仅在事件循环消耗 $`t_{\text{async}} = 0.25\,\text{ms}`$ CPU，单循环理论上限 $`\mu = 1000 / 0.25 = 4{,}000.0\,\text{req/s}`$，稳态流量 $`\lambda = 800.0\,\text{req/s}`$（健康循环利用率仅 $`\rho = 20.0\%`$）。若某时刻事件循环内执行了一次耗时 $`T_{\text{block}}`$ 的同步阻塞调用，则阻塞期间积压的新到达请求数、醒来后的排空耗时（净排空速率 $`\mu - \lambda`$）、最坏首步排队延迟与完整恢复窗口分别为：

$$
Q_{\text{backlog}} = \lambda \cdot T_{\text{block}}, \qquad T_{\text{drain}} = \frac{Q_{\text{backlog}}}{\mu - \lambda}, \qquad W_{\text{worst}} = T_{\text{block}} + Q_{\text{backlog}} \cdot t_{\text{async}}, \qquad T_{\text{recover}} = T_{\text{block}} + T_{\text{drain}}
$$

按 `calc/10.py` 复算不同阻塞时长下的波及半径：

| 同步阻塞时长 $`T_{\text{block}}`$（`calc/10.py`） | 阻塞期间积压请求数 | 醒来排空耗时 $`T_{\text{drain}}`$ | 最坏首步延迟 $`W_{\text{worst}}`$ | 完整恢复窗口 $`T_{\text{recover}}`$ | 对默认 100 ms 慢回调告警 |
|---|---|---|---|---|---|
| 5.0 ms | 4.0 req | 1.25 ms | 6.0 ms | 6.25 ms | 未触发（低于 100 ms） |
| 20.0 ms | 16.0 req | 5.0 ms | 24.0 ms | 25.0 ms | 未触发（低于 100 ms） |
| 50.0 ms | 40.0 req | 12.5 ms | 60.0 ms | 62.5 ms | 未触发，却已拖慢 40 请求 |
| 100.0 ms | 80.0 req | 25.0 ms | 120.0 ms | 125.0 ms | 恰触 `slow_callback_duration` |
| 250.0 ms | 200.0 req | 62.5 ms | 300.0 ms | 312.5 ms | 触发告警，探针与超时全线漂移 |

上表揭示了 `asyncio` 线上治理的头号盲区：默认 `loop.slow_callback_duration = 0.1` s（100 ms）仅在 `debug` 模式下生效[[2]](https://github.com/python/cpython/blob/v3.15.3/Lib/asyncio/base_events.py)[[18]](https://docs.python.org/3/library/asyncio-dev.html)，且即便生产开启检测，20–50 ms 级的中等微阻塞（例如同步 `os.listdir`/`open`、大字典 `json.dumps`、未卸载的 TLS 证书加载或正则回溯）根本不会触发 100 ms 阈值，却会持续把几十个无关请求与健康探针拖出锯齿状 P99 毛刺。Home Assistant 社区在长期排查生态插件卡顿后，甚至在 `homeassistant.util.loop` 中内置了运行时拦截器：对 `time.sleep` 与 `http.client.HTTPConnection.putrequest` 直接抛 `RuntimeError` 硬阻断，对 `open`、`os.listdir`、`os.scandir`、`pathlib` 同步读写与 SSL 证书同步加载输出带集成归因的栈告警[[27]](https://developers.home-assistant.io/docs/asyncio_blocking_operations/)。

### 4.2 标准 `SelectorEventLoop` vs `uvloop` 与卸载路径选型

当确认热路径已消灭同步阻塞、且 CPU 剖析显示大量时间花在 Python 层的 `Handle` 调度、`_run_once()` 字节码与 `selectors` 封装上时，可以评估替换事件循环内核为 MagicStack 开源的 `uvloop`[[30]](https://github.com/MagicStack/uvloop)。

`uvloop` 使用 Cython 编写并直接封装 Node.js 同源的 C 语言异步 I/O 库 `libuv`，把回调队列、定时器堆、TCP/Unix 套接字读写与信号/子进程处理整体下沉至 C 层，减少海量 Python 对象创建与属性访问。MagicStack 官方测试表明，在 Echo Server 与 HTTP（配合 `httptools`）基准下，`uvloop` 可使 `asyncio` 网络吞吐提升 2–4 倍，且 v0.18 起可直接通过 `uvloop.run(main())` 或 `asyncio.Runner(loop_factory=uvloop.new_event_loop)` 接入（仅支持 Linux/macOS 等 Unix 平台，暂不支持 Windows）[[30]](https://github.com/MagicStack/uvloop)。

![标准事件循环、uvloop、线程池与多进程的执行边界对照](assets/10-coroutines-asyncio-loop/fig-07.svg)

然而 `uvloop` 依然是单线程协作事件循环：它加速的是"循环调度与 I/O 封装本身"，对用户代码里的同步阻塞调用和纯 Python CPU 计算毫无免疫力。真实服务需要按阻塞属性分流：

![异步 Python 服务按阻塞类型与并发规模选择卸载路径](assets/10-coroutines-asyncio-loop/fig-08.svg)

三条不可混淆的卸载边界：

1. **放锁同步 I/O 或放锁 C 库 → 独立有界 `ThreadPoolExecutor`**：使用 `loop.run_in_executor(dedicated_pool, fn, *args)` 而非全部塞进默认的 `asyncio.to_thread()`。CPython 3.13+（含 3.15.3）默认执行器容量公式为 `min(32, (os.process_cpu_count() or 1) + 4)`——在 4 vCPU 亲和度容器里仅有 8 条线程。若慢查询与关键小操作共用默认池，队列满时只是把阻塞从事件循环转移到了线程池；此外取消等待 `to_thread()` 的协程不会终止底层正在阻塞的 OS 线程，线程资源仍被占到系统调用返回为止。
2. **持 GIL 的纯 Python CPU 计算 → `ProcessPoolExecutor` / `InterpreterPoolExecutor` / 独立 Worker**：将纯 Python 分词、Pydantic 巨型对象校验或正则回溯塞进线程池，不仅无法利用多核，还会触发第 13 篇剖析的 5 ms GIL 护航效应，反向拉高事件循环线程重获 GIL 的延迟（详见 [PY-13](./13-gil-free-threading-subinterp.md)）。
3. **跨语言调度参照**：对照 [Go 源码长卷](https://zyaochen.github.io/go-source-scroll/)，Go 运行时依靠 M:N GMP 调度器、可增长 2 KiB 协程栈、基于信号的异步抢占与内置 netpoller，让同步风格代码自动非阻塞并跨多核运行；CPython 的 `asyncio` 则是语言层无栈状态机叠加单线程显式 `await`，换取零侵入 C 栈兼容与极小内存基线，但把"不阻塞"与"选对卸载边界"的纪律留给了工程师。

### 4.3 Python 3.14/3.15 零侵入进程外 asyncio 自省与异步调用图

过去排查线上"进程活得好好的，但某批异步请求永远卡住不返回"极为痛苦：传统 `py-spy` 或 `gdb` 只能看到事件循环停在 `epoll_wait` 上，无法还原成百上千个挂起在堆里的 `Task` 彼此谁在等谁。

Python 3.14 依托 PEP 768 确立的跨进程内存读取框架[[15]](https://peps.python.org/pep-0768/)，联合前文第 1.4 节的每线程任务链表重构，交付了零侵入的进程外异步诊断体系（`Modules/_asynciomodule.c:101-143`、`Modules/_remote_debugging/asyncio.c`、`Lib/asyncio/tools.py`）[[1]](https://github.com/python/cpython/blob/v3.15.3/Modules/_asynciomodule.c)[[7]](https://github.com/python/cpython/blob/v3.15.3/Lib/asyncio/tools.py)[[20]](https://docs.python.org/3/whatsnew/3.14.html)：

![进程外自省借 AsyncioDebug 偏移表还原跨线程任务树](assets/10-coroutines-asyncio-loop/fig-09.svg)

其底层运转分为四层：

1. **二进制静态偏移节（`AsyncioDebug`）**：`Modules/_asynciomodule.c` 用宏 `GENERATE_DEBUG_SECTION(AsyncioDebug, Py_AsyncioModuleDebugOffsets _Py_AsyncioDebug)` 将 `TaskObj`（`task_name`、`task_awaited_by`、`task_is_task`、`task_awaited_by_is_set`、`task_coro`、`task_node`）、`PyInterpreterState`（`asyncio_tasks_head`）与 `_PyThreadStateImpl`（`asyncio_running_loop`、`asyncio_running_task`、`asyncio_tasks_head`）的精确 `offsetof()` 固化进编译产物的独立 ELF/Mach-O 节[[1]](https://github.com/python/cpython/blob/v3.15.3/Modules/_asynciomodule.c)。
2. **跨进程只读扫描（`RemoteUnwinder`）**：运维人员在目标容器或宿主机执行 `python3.15 -m asyncio ps <PID>` 或 `python3.15 -m asyncio pstree <PID>`，底层 `Modules/_remote_debugging/asyncio.c` 的 `_Py_RemoteDebug_GetAsyncioDebugAddress()` 定位目标进程内存中的 `AsyncioDebug` 节，经 Linux `process_vm_readv` 或 macOS Mach VM 接口只读扫描所有线程的 `asyncio_tasks_head` 链表与解释器残留任务链表，无需暂停目标进程也不依赖目标进程预先安装任何探针[[7]](https://github.com/python/cpython/blob/v3.15.3/Lib/asyncio/tools.py)。
3. **调用栈重建与死锁环检测**：`Lib/asyncio/tools.py` 沿每个任务的 `task_coro` 与 `cr_await` 链拼出协程栈，沿 `task_awaited_by`（单指针或集合）还原父子依赖树，并用三色 DFS（`_find_cycles()`）自动检测任务互等环——一旦发现 Task A 等 Task B 且 Task B 等 Task A，直接抛出 `CycleFoundException` 并把完整死锁环打印到标准错误[[7]](https://github.com/python/cpython/blob/v3.15.3/Lib/asyncio/tools.py)。
4. **进程内调用图与 Python 3.15 Tachyon 融合**：若需在应用内部慢请求日志或诊断接口中主动采样，Python 3.14+ 提供 `Lib/asyncio/graph.py` 的 `asyncio.capture_call_graph()` / `asyncio.print_call_graph()`[[19]](https://docs.python.org/3/library/asyncio-graph.html)；Python 3.15 进一步在 Tachyon 采样剖析器中支持 `python3.15 -m profiling.sampling dump <PID>`（转储原生线程栈）与 `dump --async-aware <PID>`（转储全量异步任务调用栈）[[21]](https://docs.python.org/3/whatsnew/3.15.html)（采样器内部机制见 [PY-22](./22-monitoring-tachyon-debugging.md)）。

---

## 第 5 章 · 典型故障与公开事故：任务静默回收、循环阻塞与 `TaskGroup` 取消缺陷

### 5.1 【公开事故】Textualize 与 CPython `#88831`/`#91887`：`create_task()` 未保强引用引发后台任务静默回收（2021–2026）

- **时间与组织**：2021 年 7 月 Vincent Bernat 开立 `cpython#88831`（`bpo-44665`）推动文档加入强引用警示[[22]](https://github.com/python/cpython/issues/88831)；2022 年 4 月 Alex Hartl 提交 `cpython#91887` 讨论 `shield()`/`gather()` 自由飞行任务[[23]](https://github.com/python/cpython/issues/91887)；2023 年 2 月 11 日 Textualize 创始人 Will McGugan 发文《The Heisenbug lurking in your async code》[[24]](https://textual.textualize.io/blog/2023/02/11/the-heisenbug-lurking-in-your-async-code/)，Astral Ruff 据此新增静态规则 `RUF006`[[25]](https://docs.astral.sh/ruff/rules/asyncio-dangling-task/)。
- **线上现象与根因**：在请求处理器中裸写 `asyncio.create_task(send_webhook(payload))` 而不保存返回值，在低流量和 `asyncio.sleep()` 单测下因 `TimerHandle` 强引用托底而几乎不复现；但在生产环境等待局部 `Event`/`Queue` 或 `StreamReader` 时仅剩孤立环 `Task -> coro -> Future -> TaskWakeupDef -> Task`。由于事件循环无论旧 `WeakSet` 还是 3.14+ 侵入链表都不持强引用，循环 GC 运行即静默销毁挂起任务，最多留下一行 `Task was destroyed but it is pending!`[[1]](https://github.com/python/cpython/blob/v3.15.3/Modules/_asynciomodule.c)。
- **演进定论**：`cpython#91887` 于 2026 年 12 月 12 日以 `not_planned` 关闭——10 万次任务创建取消在主线耗时 285 ms、每环强持升至 580 ms（模块级 `set` + 回调约 472 ms），且 10 万悬空任务驻留内存从 30 MB 增至 90 MB[[23]](https://github.com/python/cpython/issues/91887)。生产处置定型为：短并发入 `TaskGroup`，后台任务存长生命周期 `set` 配 `add_done_callback(bg_tasks.discard)`，CI 开 Ruff `RUF006`。

### 5.2 【公开事故】vLLM 异步多模态推理服务事件循环阻塞：同步预处理将 `/health` P99 拖至 1.64 秒（2026 年 2–3 月）

- **时间与组织**：2026 年 2 月 18 日开立、3 月 27 日合入的 `vllm-project/vllm#34789`[[26]](https://github.com/vllm-project/vllm/pull/34789)。
- **现象与根因**：在 1× NVIDIA A100-SXM4-80GB 上以 PaddleOCR-VL-1.5 压测 500 份 OmniDocBench 真实文档图像（300 并发）时，Base64 图像解码、图像变换、HuggingFace Processor 与 chat template 渲染直接在前端 `asyncio` 事件循环同步执行，卡死 `_run_once()`，导致 `/health` 中位延迟达 222.44 ms、P99 达 1,641.53 ms，`/v1/models` 与 `/metrics` 同步失活。
- **修复与效果**：在 `BaseRenderer` 引入共享 `ThreadPoolExecutor`（`--preprocessing-thread-pool-workers` 默认 1）卸载预处理与模板渲染，并串行化 `clear_mm_cache`。修复后 `/health` 中位延迟降至 0.70 ms（改善 318x）、P99 降至 18.88 ms（改善 87x），请求吞吐由 5.67 升至 5.88 req/s（+3.7%）、token 吞吐由 4,504.46 升至 4,712.97 tok/s（+4.6%）、TTFT 均值/P99 从 33,058.79/51,613.86 ms 降至 31,117.71/47,273.22 ms（-5.9%/-8.4%）。将线程数设为 1、2、4 对照，`/health` 中位均为 0.67/0.62/0.67 ms、P99 为 17.20/17.47/20.13 ms，证明核心收益来自恢复事件循环活性而非盲目加线程（同期同步日志持锁与 GIL 护航复盘见 [PY-13](./13-gil-free-threading-subinterp.md) 第 5.1 节 SoundCloud 事故）。

### 5.3 【公开事故】CPython `asyncio.TaskGroup` 取消语义连环缺陷：`eager_task_factory` 泄露取消（`#128588`）与 `tg.cancel()` 吞噬外部超时（`#155433`）（2025–2026）

- **缺陷 A（`cpython#128588` / `#128550`，2025 年 1 月）**：AnyIO 维护者 Thomas Grainger 报告，在 `asyncio.eager_task_factory` 下若子任务未 `await` 即抛 `MyError`，旧优化在 `create_task()` 内同步调用 `_on_task_done()` 提前取消父任务，致使即使外层 `except* MyError: pass` 捕获异常仍有 `CancelledError` 泄露（`#128550` 更触发死锁）[[28]](https://github.com/python/cpython/issues/128588)。PR `#129063` 删去该捷径，在 `Lib/asyncio/taskgroups.py:224-229` 统一经 `add_done_callback` 异步回调[[4]](https://github.com/python/cpython/blob/v3.15.3/Lib/asyncio/taskgroups.py)。
- **缺陷 B（`cpython#155433`，2026 年 8–9 月）**：外层 `async with asyncio.timeout(0.5):` 包裹内层 `TaskGroup`，子任务 `finally:` 需 1 s，0.1 s 时主动调 `tg.cancel()`。0.5 s 外层超时到达时因 `_aborting` 已为真，`_aexit()` 捕获了外部 `CancelledError` 却未写入 `propagate_cancellation_error`；退出核计 `uncancel() > 0` 后仍返回 `True`，彻底吞掉外层 `TimeoutError`[[29]](https://github.com/python/cpython/issues/155433)。PR `#155439` 在 `Lib/asyncio/taskgroups.py:156-158` 补上 `elif propagate_cancellation_error is None: propagate_cancellation_error = pending_cancellation_error` 根治。

### 5.4 【示意】单循环 API 网关混入 35 ms 同步校验块导致 500 并发雪崩与线程池转移饱和

以下为按机制构造的示意场景，数字为算例（全部由 `calc/10.py` 复算产出），不对应任何真实公司。

某 4 vCPU 容器的单进程 `asyncio` API 网关，稳态流量 500.0 req/s，每请求含 0.30 ms 异步路由封包与 12.0 ms 下游异步 RPC；发版引入的同步 Schema/JSON 校验仅命中 4.0% 大报文（20.0 次/秒），单次耗时 35.0 ms。基线形态 A 按 M/M/1 指数服务公式（$`\mathbb{E}[W] = \frac{\rho}{1 - \rho}\mathbb{E}[S]`$，若改按定长 M/D/1 则为 0.026 ms）、混合阻塞形态 B 按两点定长 M/G/1 Pollaczek-Khinchine 公式 $`\mathbb{E}[W] = \frac{\lambda \cdot \mathbb{E}[S^2]}{2(1 - \rho)}`$ 复算四种形态：

| 运行形态（`calc/10.py`） | 事件循环占比 $`\rho`$ | 平均服务耗时 $`\mathbb{E}[S]`$ | 均值排队等待 $`\mathbb{E}[W]`$ | 工程表现与隐蔽风险 |
|---|---|---|---|---|
| 形态 A：纯异步基线 | 15.0%（上限 3,333.3 req/s） | 0.30 ms | 0.053 ms | 端到端贴近 12.35 ms |
| 形态 B：4% 内联 35 ms 阻塞 | 85.0%（校验占 700.0 ms/s） | 1.70 ms | 83.22 ms | 方差令均值排队放大 1,570 倍，单次卡滞积压 17.5 请求；流量涨 20% 至 600 req/s 即达 102.0% 雪崩 |
| 形态 C：套 `to_thread()`（放锁 I/O） | 主循环回 15.0% | 主循环 0.30 ms | 主循环 0.053 ms | 4 vCPU 默认池仅 8 线程（上限 228.6 req/s，稳态占 8.75%）；重试风暴推至 250 req/s 即达 109.4% 静默积压而循环监控全绿 |
| 形态 D：套 `to_thread()`（纯 Python CPU） | 单 GIL 仍 85.0% | 持锁 850.0 ms/s | 叠加 5 ms 护航 | 未脱离单 GIL，反增线程切换与护航尾延迟，需迁独立进程或放锁 C/Rust 扩展 |

形态 B 解释了常见监控误判：均值耗时仅 1.70 ms 且未触及 100 ms 慢回调警告，但 4% 长尾撑大二阶矩 $`\mathbb{E}[S^2]`$，把全体 96% 小请求的均值排队从 53 µs 拉至 83.22 ms。形态 C/D 则表明卸载阻塞代码需同时核实是否放锁并给执行器设置独立队列上限与告警。

---

## 第 6 章 · Runbook：asyncio 阻塞排查、任务防丢失、取消审计与自省上线检查

- [ ] **上线前静态拦截悬空 `create_task()`（Ruff `RUF006`）**：在 CI 执行 `ruff check --select RUF006 .`[[25]](https://docs.astral.sh/ruff/rules/asyncio-dangling-task/)，要求零违规；所有短周期并发改用 `asyncio.TaskGroup`，后台任务统一入 app 级强引用 `set` 并挂 `add_done_callback(bg_tasks.discard)`，且在回调内显式读取 `task.exception()` 记录未处理异常。
- [ ] **测试与预发强制开启 `PYTHONASYNCIODEBUG=1` 并收紧慢回调阈值**：设置 `PYTHONASYNCIODEBUG=1` 且将 `loop.slow_callback_duration = 0.02`（20 ms，低于默认 100 ms）[[2]](https://github.com/python/cpython/blob/v3.15.3/Lib/asyncio/base_events.py)[[18]](https://docs.python.org/3/library/asyncio-dev.html)；集成测试日志出现 `Executing <Handle...> took` 或 `coroutine '...' was never awaited` 告警超过 0 条即阻断合入。
- [ ] **部署轻量事件循环滞后（Event Loop Lag）Watchdog 探针**：在主循环运行周期 100 ms 的探针协程，记录实际醒来间隔 `dt - 0.1` 并导出 Prometheus P99 直方图；稳态 P99 滞后超过 20 ms 触发预警，超过 100 ms 或伴随 `/health` 超过 50 ms 立即定位阻塞调用。
- [ ] **用进程外 `ps`/`pstree` 零侵入定位线上任务挂死与死锁环**：遇服务无报错却停止响应时，在目标实例运行 `python3.15 -m asyncio pstree <PID>` 与 `python3.15 -m asyncio ps <PID>`[[7]](https://github.com/python/cpython/blob/v3.15.3/Lib/asyncio/tools.py)[[20]](https://docs.python.org/3/whatsnew/3.14.html)；若返回 `CycleFoundException` 直接按输出环路解开互等锁，若大批任务停在同一外部 RPC 帧则排查下游超时配置。
- [ ] **结合 Python 3.15 Tachyon `--async-aware` 联动剖析 CPU 与异步栈**：分别执行 `python3.15 -m profiling.sampling dump <PID>` 与 `dump --async-aware <PID>` 获取原生线程与全量异步任务快照[[21]](https://docs.python.org/3/whatsnew/3.15.html)；若主事件循环线程反复落在同步序列化、正则、`open()` 或未卸载 SDK，优先替换为原生异步驱动或独立执行器。
- [ ] **审计跨线程回调禁用非安全 API**：全库扫描多线程向事件循环回传状态的代码，确认一律通过 `loop.call_soon_threadsafe()` 或 `asyncio.run_coroutine_threadsafe()` 而非裸调 `call_soon()` / `Future.set_result()`[[17]](https://docs.python.org/3/library/asyncio-eventloop.html)；在预发 debug 模式下验证零 `Non-thread-safe operation invoked on an event loop` 报错。
- [ ] **按业务隔离 `ThreadPoolExecutor` 并监控排队延迟**：不将高延迟阻塞 I/O 与关键路径混跑在默认线程池（4 vCPU 仅 8 线程）；为每类阻塞依赖创建显式上限的独立 `ThreadPoolExecutor`，在 `run_in_executor` 前后埋点记录入队到开始执行的等待耗时，排队 P99 超 50 ms 时扩容或限流。
- [ ] **区分放锁 I/O 与纯 Python CPU 卸载边界**：拟迁入 `to_thread()` / `run_in_executor()` 的函数先确认底层会释放 GIL（阻塞 I/O 或放锁 C/Rust 库）；对单次耗时超 10 ms 的纯 Python CPU 计算改走 `ProcessPoolExecutor`、PEP 734 `InterpreterPoolExecutor` 或独立计算 Worker，避免触发单 GIL 护航[[26]](https://github.com/vllm-project/vllm/pull/34789)。
- [ ] **审计所有 `CancelledError` 捕获与 `TaskGroup` 嵌套超时**：全库 `grep` 核查 `except.*CancelledError` 与裸 `except BaseException`，确认业务代码清理后必然重抛而不静默吞没；涉及 `TaskGroup.cancel()` 与外层 `asyncio.timeout()` 嵌套的模块，确认运行环境为含 `#155433` 修复的 CPython 3.15.0+（本卷基准 3.15.3）并配单测覆盖慢 `finally` 场景[[4]](https://github.com/python/cpython/blob/v3.15.3/Lib/asyncio/taskgroups.py)[[29]](https://github.com/python/cpython/issues/155433)。
- [ ] **审慎灰度 `eager_task_factory` 并验证取消回归**：仅在对短命高命中缓存协程有明确基准收益且运行版本含 `#128588` 修复（3.12.9+ / 3.13.2+ / 3.14+ / 3.15+）时开启 `loop.set_task_factory(asyncio.eager_task_factory)`[[28]](https://github.com/python/cpython/issues/128588)；上线前验证同步抛错子任务、`TaskGroup` 与递归创建任务的栈深边界。
- [ ] **核查 `asyncio.shield()` 强引用与高并发定时器堆指标**：所有 `asyncio.shield(x)` 传参先转为有强引用托管的 `Task` 再传入，避免外层取消后内层变自由飞行任务被 GC 销毁[[23]](https://github.com/python/cpython/issues/91887)；对单循环活跃任务超 50,000 或 `_scheduled` 定时器堆长期超 100,000 的网关，监控进程 RSS 与 `len(asyncio.all_tasks())`，防范慢消费者无限堆叠待处理任务。
- [ ] **评估 `uvloop` 替换与统一优雅关停流程**：Unix 高 QPS 网络服务在确认无阻塞热点后再压测切换 `uvloop.run()`，验证吞吐收益、信号处理及 `python3.15 -m asyncio pstree` 兼容性[[30]](https://github.com/MagicStack/uvloop)；主入口统一使用 `asyncio.run()` / `asyncio.Runner`，确保关停阶段有序执行任务取消、`shutdown_asyncgens()` 与执行器排空。

---

## 延伸阅读

- **本书相邻篇目**：
  - [PY-09｜语言机制与异步｜迭代器协议、生成器状态机与 yield from 委派](./09-iterators-generators-yield.md) — `PyGenObject` 与 `PyCoroObject` 共享的内嵌帧与委派链底层。
  - [PY-11｜语言机制与异步｜ContextVar、HAMT 持久化字典与异常组传播](./11-contextvars-hamt-exceptions.md) — `Handle`/`Task` 上下文 $`O(1)`$ 拷贝与 `TaskGroup` 依赖的 `ExceptionGroup` / `except*` 机制。
  - [PY-13｜并发与并行｜GIL 演化、PEP 703 Free-Threading 与子解释器](./13-gil-free-threading-subinterp.md) — 线程池卸载纯 Python CPU 时遭遇的 5 ms GIL 护航与多核并行替代路径。
  - [PY-15｜并发与并行｜threading、multiprocessing、fork 死锁与共享内存 IPC](./15-threading-multiprocessing-fork.md) — 多线程与多进程执行器的底层线程映射与 `forkserver` 边界。
  - [PY-16｜内存与回收｜引用计数、永生对象、弱引用与析构陷阱](./16-refcount-immortal-weakref.md) — 弱引用与析构回调为何会引发 `create_task()` 悬空回收。
  - [PY-17｜内存与回收｜循环垃圾回收：从三代分代到增量 GC 与无 GIL 停顿](./17-cyclic-gc-incremental.md) — 孤立任务引用环何时被循环 GC 扫除以及增量 GC 停顿控制。
  - [PY-22｜生态、扩展与诊断｜PEP 669 零开销监控、Tachyon 采样剖析与进程外调试](./22-monitoring-tachyon-debugging.md) — PEP 768 远程内存读取与 Tachyon `--async-aware` 采样架构。
- **兄弟系列在线对照**：
  - [SRE-Runtime · 06 事件循环、协程与 GIL 并发陷阱](https://zyaochen.github.io/sre-runtime/06-event-loop-async-gil/) — 跨 Python / Node.js 运行时的线上事件循环尾延迟与 SLO 治理视角。
  - [Go 源码长卷](https://zyaochen.github.io/go-source-scroll/) — 对照 Go 有栈协程、M:N GMP 调度器与内置 netpoller 模型。
  - [SRE-System](https://zyaochen.github.io/sre-system/) — `epoll` / `kqueue` 内核就绪队列、非阻塞套接字与上下文切换底层成本。

## 参考文献

[1] CPython Core Developers. CPython 3.15.3 `Modules/_asynciomodule.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Modules/_asynciomodule.c](https://github.com/python/cpython/blob/v3.15.3/Modules/_asynciomodule.c)

[2] CPython Core Developers. CPython 3.15.3 `Lib/asyncio/base_events.py` (2026) [https://github.com/python/cpython/blob/v3.15.3/Lib/asyncio/base_events.py](https://github.com/python/cpython/blob/v3.15.3/Lib/asyncio/base_events.py)

[3] CPython Core Developers. CPython 3.15.3 `Lib/asyncio/tasks.py` (2026) [https://github.com/python/cpython/blob/v3.15.3/Lib/asyncio/tasks.py](https://github.com/python/cpython/blob/v3.15.3/Lib/asyncio/tasks.py)

[4] CPython Core Developers. CPython 3.15.3 `Lib/asyncio/taskgroups.py` (2026) [https://github.com/python/cpython/blob/v3.15.3/Lib/asyncio/taskgroups.py](https://github.com/python/cpython/blob/v3.15.3/Lib/asyncio/taskgroups.py)

[5] CPython Core Developers. CPython 3.15.3 `Lib/asyncio/timeouts.py` (2026) [https://github.com/python/cpython/blob/v3.15.3/Lib/asyncio/timeouts.py](https://github.com/python/cpython/blob/v3.15.3/Lib/asyncio/timeouts.py)

[6] CPython Core Developers. CPython 3.15.3 `Lib/asyncio/selector_events.py` (2026) [https://github.com/python/cpython/blob/v3.15.3/Lib/asyncio/selector_events.py](https://github.com/python/cpython/blob/v3.15.3/Lib/asyncio/selector_events.py)

[7] CPython Core Developers. CPython 3.15.3 `Lib/asyncio/tools.py` (2026) [https://github.com/python/cpython/blob/v3.15.3/Lib/asyncio/tools.py](https://github.com/python/cpython/blob/v3.15.3/Lib/asyncio/tools.py)

[8] CPython Core Developers. CPython 3.15.3 `InternalDocs/asyncio.md` (2026) [https://github.com/python/cpython/blob/v3.15.3/InternalDocs/asyncio.md](https://github.com/python/cpython/blob/v3.15.3/InternalDocs/asyncio.md)

[9] CPython Core Developers. CPython 3.15.3 `Objects/genobject.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Objects/genobject.c](https://github.com/python/cpython/blob/v3.15.3/Objects/genobject.c)

[10] CPython Core Developers. CPython 3.15.3 `Include/internal/pycore_interpframe_structs.h` (2026) [https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_interpframe_structs.h](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_interpframe_structs.h)

[11] Guido van Rossum. PEP 3156 – Asynchronous IO Support Rebooted: the "asyncio" Module (2012) [https://peps.python.org/pep-3156/](https://peps.python.org/pep-3156/)

[12] Yury Selivanov. PEP 492 – Coroutines with async and await syntax (2015) [https://peps.python.org/pep-0492/](https://peps.python.org/pep-0492/)

[13] Yury Selivanov. PEP 525 – Asynchronous Generators (2016) [https://peps.python.org/pep-0525/](https://peps.python.org/pep-0525/)

[14] Irit Katriel, Yury Selivanov, Guido van Rossum. PEP 654 – Exception Groups and except* (2021) [https://peps.python.org/pep-0654/](https://peps.python.org/pep-0654/)

[15] Pablo Galindo Salgado, Matt Wozniski, Ivona Stojanovic. PEP 768 – Safe external debugger interface for CPython (2024) [https://peps.python.org/pep-0768/](https://peps.python.org/pep-0768/)

[16] Python Documentation. Coroutines and Tasks (`asyncio`) (2026) [https://docs.python.org/3/library/asyncio-task.html](https://docs.python.org/3/library/asyncio-task.html)

[17] Python Documentation. Event Loop (`asyncio`) (2026) [https://docs.python.org/3/library/asyncio-eventloop.html](https://docs.python.org/3/library/asyncio-eventloop.html)

[18] Python Documentation. Developing with `asyncio` (2026) [https://docs.python.org/3/library/asyncio-dev.html](https://docs.python.org/3/library/asyncio-dev.html)

[19] Python Documentation. Call Graph Introspection (`asyncio`) (2026) [https://docs.python.org/3/library/asyncio-graph.html](https://docs.python.org/3/library/asyncio-graph.html)

[20] Python Documentation. What's New In Python 3.14: Asyncio introspection capabilities (2025) [https://docs.python.org/3/whatsnew/3.14.html](https://docs.python.org/3/whatsnew/3.14.html)

[21] Python Documentation. What's New In Python 3.15: `TaskGroup.cancel()` & Tachyon `--async-aware` (2026) [https://docs.python.org/3/whatsnew/3.15.html](https://docs.python.org/3/whatsnew/3.15.html)

[22] Vincent Bernat (CPython). Issue #88831 (`bpo-44665`): `asyncio.create_task()` documentation should mention user needs to keep reference to the task (2021) [https://github.com/python/cpython/issues/88831](https://github.com/python/cpython/issues/88831)

[23] Alex Hartl et al. (CPython). Issue #91887: `asyncio`: Use strong references for free-flying tasks (2022–2026) [https://github.com/python/cpython/issues/91887](https://github.com/python/cpython/issues/91887)

[24] Will McGugan (Textualize). The Heisenbug lurking in your async code (2023) [https://textual.textualize.io/blog/2023/02/11/the-heisenbug-lurking-in-your-async-code/](https://textual.textualize.io/blog/2023/02/11/the-heisenbug-lurking-in-your-async-code/)

[25] Astral (Ruff Documentation). `asyncio-dangling-task` (`RUF006`) (2026) [https://docs.astral.sh/ruff/rules/asyncio-dangling-task/](https://docs.astral.sh/ruff/rules/asyncio-dangling-task/)

[26] vLLM Contributors. PR #34789: Offload blocking tokenizer ops to shared thread pool to unblock event loop (2026) [https://github.com/vllm-project/vllm/pull/34789](https://github.com/vllm-project/vllm/pull/34789)

[27] Home Assistant Developers. Blocking operations with `asyncio` (2026) [https://developers.home-assistant.io/docs/asyncio_blocking_operations/](https://developers.home-assistant.io/docs/asyncio_blocking_operations/)

[28] Thomas Grainger (CPython). Issue #128588: Cancellation leaks out of `asyncio.TaskGroup` on 3.12 when using eager tasks (2025) [https://github.com/python/cpython/issues/128588](https://github.com/python/cpython/issues/128588)

[29] CPython Contributors. Issue #155433: `asyncio.TaskGroup` swallows cancellations coming from outside of it (2026) [https://github.com/python/cpython/issues/155433](https://github.com/python/cpython/issues/155433)

[30] MagicStack Inc. `uvloop`: Ultra fast `asyncio` event loop (2026) [https://github.com/MagicStack/uvloop](https://github.com/MagicStack/uvloop)

---

上一篇：[PY-09｜语言机制与异步｜迭代器协议、生成器状态机与 yield from 委派](./09-iterators-generators-yield.md) · [目录](./README.md) · 下一篇：[PY-11｜语言机制与异步｜ContextVar、HAMT 持久化字典与异常组传播](./11-contextvars-hamt-exceptions.md)
