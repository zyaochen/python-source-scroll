# PY-14｜并发与并行｜无 GIL 内部基石：偏向引用计数、QSBR 与细粒度临界区

> **一句话**：拆掉 GIL 后 CPython 3.15.3 之所以还能把单线程代价压在 5%–10% 且不陷入嵌套死锁与内存损坏，依靠的是四根互相咬合的内部支柱——偏向引用计数（BRC）、基于静默态的宽限期回收（QSBR）、按需挂起的每对象临界区栈，以及 1 B 轻量级 `PyMutex` 与 257 桶用户态泊车表。
>
> 🎯 **这篇文档解决什么问题**：深入 CPython 3.15.3 的 `Python/brc.c`、`Python/qsbr.c`、`Objects/obmalloc.c`、`Python/critical_section.c`、`Python/lock.c` 与 `Python/parking_lot.c` 一手源码，讲清双段引用计数如何用低 2 位状态机隔离本地与跨核修改，讲清奇数写序号 `wr_seq` 与 `eval_breaker` 静默打卡如何保护无锁容器读与 `mimalloc` 页复用，讲清临界区挂起栈如何在嵌套回调中打破死锁却让出强互斥语义，讲清 1 B 互斥锁的 40 次微自旋与 1 ms 公平交接，并结合三起真实公开事故、可复算算例与 12 条 Runbook 给出工程治理闭环。
>
> 使用方式：承接 [PY-13｜并发与并行｜GIL 演化、PEP 703 Free-Threading 与子解释器](./13-gil-free-threading-subinterp.md)，适合正在迁往 `python3.15t`、编写无 GIL C/C++/Rust 扩展，或排查 Free-Threading 模式下多核内存滞留、数据竞争与死锁的工程师。文中源码锚定 CPython 3.15.3，公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

- **结论 1（偏向引用计数消除 90% 以上单核原子指令）**：早期无 GIL 尝试把 `ob_refcnt` 全部改成原子增减，令单线程耗时近乎翻倍；学术界对实时引用计数负载的剖析表明，客户端 99.98%、服务端 93.08% 的对象在整个生命周期仅由创建线程访问[[20]](https://iacoma.cs.uiuc.edu/iacoma-papers/pact18.pdf)。CPython 3.15.3 在 `Py_GIL_DISABLED` 构建中用 `ob_tid`、非原子 `ob_ref_local` 与原子 `ob_ref_shared`（高 62 位有符号计数、低 2 位四态标志）实现偏向引用计数[[3]](https://github.com/python/cpython/blob/v3.15.3/Include/refcount.h)[[4]](https://github.com/python/cpython/blob/v3.15.3/Objects/object.c)，配合 257 桶合并队列与 `gh-157838` 新增的 detached 归属线程代合并机制，兼顾单核吞吐与跨线程大对象及时释放[[1]](https://github.com/python/cpython/blob/v3.15.3/Python/brc.c)[[24]](https://github.com/python/cpython/issues/157838)。
- **结论 2（QSBR 保护无锁容器读与 `mimalloc` 页安全复用）**：`list` 后备数组 `_PyListArray`、`dict` 键表 `PyDictKeysObject` 与空闲 `mimalloc` 页在并发无锁读期间无法立即 `free`[[8]](https://github.com/python/cpython/blob/v3.15.3/InternalDocs/qsbr.md)[[10]](https://github.com/python/cpython/blob/v3.15.3/Objects/listobject.c)。CPython 借鉴 FreeBSD Global Unbounded Sequences（GUS）实现 QSBR：全局写序号 `wr_seq` 从 1 起每次加 2 恒为奇数，detached 线程记为 `QSBR_OFFLINE = 0`，活跃线程在 `check_periodics` 打卡同步读序号[[6]](https://github.com/python/cpython/blob/v3.15.3/Python/qsbr.c)[[7]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_qsbr.h)。CPython 3.15.3 在 `Objects/obmalloc.c` 已将推进阈值演进为 127 项与 1 MiB 字节额度双触发，阻断 `gh-132519` 曾导致的大块内存放大 49.61 倍问题[[9]](https://github.com/python/cpython/blob/v3.15.3/Objects/obmalloc.c)[[27]](https://github.com/python/cpython/issues/132519)。
- **结论 3（细粒度临界区靠惰性挂起防死锁，但不再提供强互斥）**：容器操作常触发 `__hash__`、`__eq__`、`__del__` 等任意 Python 回调，直接持每对象锁嵌套极易互锁[[17]](https://peps.python.org/pep-0703/)。CPython 在 `PyThreadState.critical_section` 维护一条 2-bit 标记指针链表栈：无争用时不放外层锁，仅当线程真正阻塞进入 `_PyThreadState_Detach()` 时才经 `_PyCriticalSection_SuspendAll()` 释放全部外层锁，双锁场景经 `Py_BEGIN_CRITICAL_SECTION2` 按内存地址升序加锁[[11]](https://github.com/python/cpython/blob/v3.15.3/Python/critical_section.c)[[12]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_critical_section.h)[[16]](https://github.com/python/cpython/blob/v3.15.3/Python/pystate.c)。代价在于内层阻塞或 `Py_DECREF` 会静默暂停外层锁，容器不变量在可能阻塞前需保持完整自洽[[30]](https://github.com/python/cpython/issues/163204)。
- **结论 4（1 B `PyMutex` 与 257 桶泊车表将每对象锁体积压降 97.5% 以上）**：Linux 40 B 或 macOS 64 B 的 `pthread_mutex_t` 塞入 1,000 万个对象需耗费 381.47–610.35 MiB。借鉴 WebKit `WTF::Lock`[[22]](https://webkit.org/blog/6161/locking-in-webkit/)，`PyMutex` 仅占 1 B（低 2 位编码锁与泊车态），1,000 万对象仅占 9.54 MiB，较 Linux 节省 97.5%、较 macOS 节省 98.4%[[15]](https://github.com/python/cpython/blob/v3.15.3/Include/cpython/pylock.h)。争用路径先执行最多 40 次 `_Py_yield()` 微自旋，再将栈上 `struct wait_entry` 挂入全局 257 桶静态 `ParkingLot`（仅 8.03 KiB），等待超 1 ms 触发公平所有权交接防止饥饿[[13]](https://github.com/python/cpython/blob/v3.15.3/Python/lock.c)[[14]](https://github.com/python/cpython/blob/v3.15.3/Python/parking_lot.c)。
- **结论 5（四根支柱在 `eval_breaker`、STW 与 `fork` 处深度耦合）**：`check_periodics()` 同时承担 QSBR 静默态打卡、BRC 队列合并、延迟释放队列清空与 Stop-The-World（STW）响应；`PyMutex` 1 ms 公平交接曾与 STW 暂停冲突导致临界区死锁（`gh-144513`），3.15.3 已在临界区慢路径补充 `world_stopped` 检查封口[[11]](https://github.com/python/cpython/blob/v3.15.3/Python/critical_section.c)[[28]](https://github.com/python/cpython/issues/144513)。任何在无 GIL 模式下长时间不 detach 的纯 C 循环，都会同步拖慢 QSBR 回收与 STW 停顿。

本篇沿全书四维展开：结构维度拆解 `PyObject` BRC 双段位域、257 桶哈希表、64 B 填充 `_qsbr_pad` 与 4096 B `_mem_work_chunk`、16/24 B 临界区栈帧与 1 B `PyMutex`；时序维度追踪跨核减计数入队与 detached 代合并、奇数写序号宽限期握手、临界区按需挂起与逐层恢复、以及自旋转泊车交接；成本维度用 `calc/14.py` 复算不同局部性下的引用计数加速、千线程 QSBR 扫描延迟与千万对象锁体积差额；演进维度结合 Swift BRC、FreeBSD GUS 与 WebKit `WTF::Lock` 脉络，以三起真实 CPython 公开事故与 16 核流水线算例收束至 12 条 Runbook。

![四根内部支柱合力拆掉 GIL 并守住单线程性能](assets/14-brc-qsbr-critical-sections/fig-01.svg)

| 章节 | 回答的线上问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | 无 GIL 为何没有让单线程引用计数慢 5 倍，跨线程大对象为何曾滞留 | BRC 双段计数、`ob_ref_shared` 低 2 位、257 桶合并与 detached 代合并 | `sys.getrefcount()`、`tracemalloc`、`perf` |
| 第 2 章 | `list`/`dict` 并发无锁读如何防 UAF，为何曾现近 50 倍峰值 RSS | FreeBSD GUS 奇数写序号、`eval_breaker` 打卡、127 项 / 1 MiB 双阈值 | `gc.collect()` 对照、`/proc/<pid>/status` `VmHWM` |
| 第 3 章 | 容器嵌套 `__hash__`/`__del__` 为何不死锁，为何扩展改写会暴露半更新态 | 2-bit 标记指针挂起栈、`SuspendAll`/`Resume`、双锁地址排序 | `Py_DEBUG` 断言、ThreadSanitizer（TSan） |
| 第 4 章 | 千万级对象头为何塞得下每对象锁，不同纯 C 扩展该选哪类锁 | 1 B `PyMutex`、40 次自旋、1 ms 公平交接、257 桶 `ParkingLot`、`_PySeqLock` | `samply` / `perf`、`_PyMutex` 争用统计 |
| 第 5 章 | 真实无 GIL 负载在四根支柱上踩过哪些翻倍内存、OOM 与死锁坑 | PyTorch 3.14t BRC 滞留、QSBR 50 倍放大、STW 公平交接死锁 | `gdb` 全线程堆栈、TSan / ASan |
| 第 6 章 | 上线 `python3.15t` 与审计无 GIL 扩展该卡住哪 12 条量化门禁 | detached 放锁、热对象永生、双锁规范、`PyDict_Next` 持锁与 TSan 回归 | `PYTHON_GIL=1`、`python3.15t -X tracemalloc` |

---

## 第 1 章 · 偏向引用计数（BRC）：双段计数与跨线程合并队列

### 1.1 为什么不能把 `ob_refcnt` 直接改成全原子操作

经典 GIL 构建中，`Py_INCREF` 与 `Py_DECREF` 只是对 `ob_refcnt` 的普通非原子整数加减（约 1–2 ns）。去掉 GIL 后若把所有引用计数改为原子 RMW（x86-64 `lock xadd` / ARM64 `ldadd`），会立刻遭遇两层物理惩罚：一是无争用单核税——即便对象从未离开创建线程，单条原子指令仍耗时约 6–10 ns 并阻断编译器合并优化，将纯 Python 单线程吞吐拖慢 30%–50% 以上（1999 年 Greg Stein 无 GIL 补丁与 Gilectomy 均受困于此）；二是多核缓存行乒乓——多核并发改写 `None`、模块、类型或共享容器时，同一 64 B 缓存行在 MESI 协议的 M/I 状态间跨核迁移，耗时升至 40–100 ns，核心越多吞吐反而下降。

2018 年 Jiho Choi、Thomas Shull 与 Josep Torrellas 在 PACT 2018 发表偏向引用计数论文[[20]](https://iacoma.cs.uiuc.edu/iacoma-papers/pact18.pdf)，对 Swift 实时引用计数负载的剖析显示：客户端 99.98%、服务端 93.08% 的对象全生命周期仅被单一创建线程访问。BRC 据此将每个对象偏向绑定创建线程，拆为归属线程非原子更新的本地计数与他核原子更新的共享计数，在 Swift 上令客户端执行时间平均缩短 22.5%、服务端吞吐提升 7.3%[[20]](https://iacoma.cs.uiuc.edu/iacoma-papers/pact18.pdf)。PEP 703 将其引入 CPython 无 GIL 运行时并补齐异步合并队列[[17]](https://peps.python.org/pep-0703/)。按 `calc/14.py`（本地非原子 1.5 ns、无争用原子 8.0 ns、8 核乒乓 45.0 ns）复算 1 亿次引用计数操作：

| 访问局部性场景（`calc/14.py`） | 归属线程访问占比 | 全原子计数耗时 | BRC 双段计数耗时 | 相对加速比 | 节省开销 |
|---|---|---|---|---|---|
| 客户端典型（Choi et al. PACT 2018） | 99.98% | 800.7 ms | 150.9 ms | 5.31x | 81.2% |
| 服务端典型（Choi et al. PACT 2018） | 93.08% | 1,056.0 ms | 451.0 ms | 2.34x | 57.3% |
| 高共享混合业务 | 80.00% | 1,540.0 ms | 1,020.0 ms | 1.51x | 33.8% |
| 读写均分跨核共享 | 50.00% | 2,650.0 ms | 2,325.0 ms | 1.14x | 12.3% |
| 纯跨线程热点对象（非永生） | 0.00% | 4,500.0 ms | 4,500.0 ms | 1.00x | 0.0% |

93% 以上归属访问时 BRC 可削减 57.3%–81.2% 计数开销；若非永生热点对象被大量非归属线程高频并发读写，则会退化至与全原子相同的 45.0 ns 乒乓，需结合 PEP 683 永生对象与延迟引用计数兜底。

### 1.2 对象头三字段与 `ob_ref_shared` 低 2 位状态机

LP64 启用 `Py_GIL_DISABLED` 后，32 B `PyObject` 头部中有 20 B 服务于 BRC：`ob_tid`（8 B）、`ob_ref_local`（4 B）与 `ob_ref_shared`（8 B）。`Include/refcount.h` 定义了完整的位编码[[3]](https://github.com/python/cpython/blob/v3.15.3/Include/refcount.h)：

```c
// Include/refcount.h (CPython 3.15.3, Py_GIL_DISABLED)
#define _Py_IMMORTAL_REFCNT_LOCAL   UINT32_MAX
#define _Py_REF_SHARED_SHIFT        2
#define _Py_REF_SHARED_FLAG_MASK    0x3
#define _Py_REF_SHARED_INIT         0x0  // 初始归属态
#define _Py_REF_MAYBE_WEAKREF       0x1  // 可能存在弱引用或跨核无锁借读
#define _Py_REF_QUEUED              0x2  // 已推入归属线程 BRC 队列待合并
#define _Py_REF_MERGED              0x3  // 已放弃偏向，ob_tid=0, local=0
```

对象逻辑引用计数恒为两段之和（`_Py_REFCNT()` 使用算术右移 `Py_ARITHMETIC_RIGHT_SHIFT`）：

$$
\text{refcnt}(o) = o.\text{ob\_ref\_local} + \left\lfloor \frac{o.\text{ob\_ref\_shared}}{4} \right\rfloor
$$

`ob_ref_shared` 高 62 位为有符号整数。当线程 A 创建对象（`local = 2, shared = 0`）并分给线程 B、C 后，线程 B 先 `Py_DECREF` 把 `shared` 置为 `_Py_REF_QUEUED`（队列代持 1 份引用），线程 C 紧接着在合并前再 `Py_DECREF`，高 62 位计数便会暂时变为 -1，但 `local + (shared >> 2)` 始终非负[[1]](https://github.com/python/cpython/blob/v3.15.3/Python/brc.c)。归属判定 `_Py_IsOwnedByCurrentThread(op)` 在 `Include/cpython/object.h` 直接比对 `op->ob_tid == _Py_ThreadId()`，后者经架构线程指针寄存器（x86-64 `%fs`/`%gs`、ARM64 `TPIDR_EL0`、RISC-V `tp`）单指令取值（< 1 ns）。永生对象固定 `ob_tid = 0` 且 `ob_ref_local = UINT32_MAX`，使 `Py_INCREF` 靠单次 `new_local == 0` 溢出检查即零写返回。

![偏向引用计数靠低 2 位状态机隔离本地与跨核写](assets/14-brc-qsbr-critical-sections/fig-02.svg)

### 1.3 `Py_INCREF` / `Py_DECREF` 快慢路径与 `gh-119999` 内存序

对照 `Include/refcount.h` 与 `Objects/object.c`，无 GIL 引用计数按归属拆分快慢路径[[3]](https://github.com/python/cpython/blob/v3.15.3/Include/refcount.h)[[4]](https://github.com/python/cpython/blob/v3.15.3/Objects/object.c)：

1. **归属线程快路径**：`Py_INCREF` 仅做 relaxed 读写 `ob_ref_local`；`Py_DECREF` 在 `local > 0` 时同样零总线锁，仅当 `local` 减至 0 才调 `_Py_MergeZeroLocalRefcount(op)`——若 acquire 读到 `ob_ref_shared == 0`（从未逃逸且无弱引用），直接 `_Py_Dealloc(op)` 销毁；否则先写 `ob_tid = 0`，再用 CAS 把低 2 位置为 `_Py_REF_MERGED`，若高 62 位同为 0 则销毁，否则转入全原子态。
2. **非归属线程路径（`_Py_DecRefSharedIsDead()`）**：CAS 读取 `ob_ref_shared`，若为 `0` 或 `_Py_REF_MAYBE_WEAKREF`（高 62 位为 0 且未入队/未合并），不减计数而是 CAS 置 `_Py_REF_QUEUED` 将当前引用转交队列代持并入队；其余态直接原子减 `1 << 2`，仅当结果恰为 `_Py_REF_MERGED` 才销毁。
3. **无锁试探加计数（`_Py_TryIncRefShared()`）**：在弱引用与无锁容器读中，`Include/internal/pycore_object.h` 检查 `if (shared == 0 || shared == _Py_REF_MERGED) return 0;` 拒绝复活死对象；写端发布对象前则经 `_PyObject_SetMaybeWeakref()` 点亮 `0x1` 位，迫使归属线程放弃无 CAS 销毁快路径以与读线程同步[[5]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_object.h)。

负责两段合一的 `_Py_ExplicitMergeRefcount(PyObject *op, Py_ssize_t extra)` 在 `Objects/object.c` 第 482 行专门标出了 `gh-119999` 顺序不变量[[4]](https://github.com/python/cpython/blob/v3.15.3/Objects/object.c)：

```c
// Objects/object.c (CPython 3.15.3)
if (_Py_IsImmortal(op)) return _Py_IMMORTAL_INITIAL_REFCNT;
// gh-119999: Write to ob_ref_local and ob_tid before merging the refcount.
Py_ssize_t local = (Py_ssize_t)op->ob_ref_local;
_Py_atomic_store_uint32_relaxed(&op->ob_ref_local, 0);
_Py_atomic_store_uintptr_relaxed(&op->ob_tid, 0);
Py_ssize_t refcnt, new_shared, shared = _Py_atomic_load_ssize_relaxed(&op->ob_ref_shared);
do {
    refcnt = Py_ARITHMETIC_RIGHT_SHIFT(Py_ssize_t, shared, _Py_REF_SHARED_SHIFT) + local + extra;
    new_shared = _Py_REF_SHARED(refcnt, _Py_REF_MERGED);
} while (!_Py_atomic_compare_exchange_ssize(&op->ob_ref_shared, &shared, new_shared));
return refcnt;
```

先清零 `ob_ref_local` 与 `ob_tid`、再通过带 release-acquire 语义的 CAS 写入 `_Py_REF_MERGED` 是内存安全的关键：一旦 `_Py_REF_MERGED` 对他核可见，他核可能立刻将 `ob_ref_shared` 减至 0 并复用该内存槽，若 `ob_tid = 0` 延迟落地就会覆写新对象头部。

### 1.4 257 桶合并队列与 `gh-157838` Detached 代合并

`Python/brc.c` 与 `Include/internal/pycore_brc.h` 为每个解释器维护一张 257 桶质数哈希表（`_Py_BRC_NUM_BUCKETS = 257`，每桶 24 B 共 6.02 KiB，见 `calc/14.py`），每桶持一把 1 B `PyMutex` 保护线程链表；每线程挂接的 `_PyObjectStackChunk` 容纳 254 个指针（`Include/internal/pycore_object_stack.h`），含头恰为 2,048 B（2 KiB）[[1]](https://github.com/python/cpython/blob/v3.15.3/Python/brc.c)[[2]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_brc.h)。

![跨线程减计数推入 BRC 队列并在安全点或代合并清零](assets/14-brc-qsbr-critical-sections/fig-03.svg)

`_Py_brc_queue_object(PyObject *ob)` 分四条分支处理入队[[1]](https://github.com/python/cpython/blob/v3.15.3/Python/brc.c)：

1. **已放弃归属（`ob_tid == 0`）**：直接补调 `Py_DECREF(ob)` 返回。
2. **归属线程已退出（`find_thread_state() == NULL`）**：线程退出前在 `_Py_brc_remove_thread()` 排空所有队列后才摘链，此时入队者在桶锁内调 `_Py_ExplicitMergeRefcount(ob, -1)`，放开桶锁后再按需 `_Py_Dealloc(ob)`（避免 `__del__` 持桶锁重入自死锁）。
3. **新块分配失败回退 STW**：`_PyObjectStack_Push()` 失败时放开桶锁，调用 `_PyEval_StopTheWorld(interp)` 暂停全部线程安全合并后再恢复。
4. **活跃通知 vs Detached 代合并（`gh-157838`）**：若归属线程正附着运行字节码，入队线程置位其 `_PY_EVAL_EXPLICIT_MERGE_BIT`（`1U << 6`），待归属线程在 `_Py_HandlePending()` 中调用 `_Py_brc_merge_refcounts()` 将桶队列 O(1) 并入私有 `local_objects_to_merge` 后放锁销毁；若归属线程正处于 `_Py_THREAD_DETACHED`（如阻塞在 I/O、锁或队列），`Python/brc.c` 第 118 行调用 `_PyThreadState_TrySuspendDetached()` 将其原子转为 `_Py_THREAD_SUSPENDED`（阻断 attach 修改 `ob_ref_local`），代为以 `extra = 0` 合并全部入队对象，随后 `_PyThreadState_ResumeDetached()` 并放开桶锁，最后在锁外经 `decref_merged_objects()` 释放引用[[1]](https://github.com/python/cpython/blob/v3.15.3/Python/brc.c)[[16]](https://github.com/python/cpython/blob/v3.15.3/Python/pystate.c)。`fork()` 后子进程则借 `_Py_brc_after_fork()` 重置全部 257 桶锁。

---

## 第 2 章 · QSBR 宽限期回收：无锁读与内存复用的安全网

### 2.1 无锁读与 `mimalloc` 页复用为何绕不开安全内存回收（SMR）

若每次 `lst[i]` 或 `d[k]` 读操作都先抢 `ob_mutex`，多核读同一共享容器仍会撞在锁争用墙上。CPython 3.15.3 在 `Objects/listobject.c` 与 `Objects/dictobject.c` 中为热读路径设计了无锁快路径。以 `_PyList_GetItemRefNoLock()` 为例[[10]](https://github.com/python/cpython/blob/v3.15.3/Objects/listobject.c)：

```c
// Objects/listobject.c (CPython 3.15.3, Py_GIL_DISABLED)
typedef struct {
    Py_ssize_t allocated;    // 容量随旧数组一体延迟释放，避免与 ob_item 撕裂
    PyObject *ob_item[];
} _PyListArray;

int _PyList_GetItemRefNoLock(PyListObject *list, Py_ssize_t i, _PyStackRef *result) {
    if (!valid_index(i, PyList_GET_SIZE(list))) return 0;
    PyObject **ob_item = _Py_atomic_load_ptr(&list->ob_item);
    if (ob_item == NULL || !valid_index(i, list_capacity(ob_item))) return 0;
    PyObject *obj = _Py_atomic_load_ptr(&ob_item[i]);
    if (obj == NULL || !_Py_TryIncrefCompareStackRef(&ob_item[i], obj, result)) return -1;
    return 1;
}
```

无锁读暴露出两类无法单靠引用计数解决的生命周期难题[[8]](https://github.com/python/cpython/blob/v3.15.3/InternalDocs/qsbr.md)[[23]](https://github.com/python/cpython/issues/115103)：第一，`_PyListArray`、`PyDictKeysObject`、`PyDictValues`、`setentry` 数组与线程局部字节码表 `tlbc` 自身无引用计数，若写线程扩容发布新指针后立即 `PyMem_Free(old)`，正在读取旧数组的读线程会直接踩中悬垂内存（UAF）；第二，读线程对刚加载的 `obj` 调用 `_Py_TryIncrefCompare()` 时依赖 Type-Stable Memory——只有当空 `mimalloc` 页（`mi_page_t`）暂不归还 OS 且不被转给其他尺寸类时，读取 `obj->ob_ref_shared` 才安全可控[[5]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_object.h)[[8]](https://github.com/python/cpython/blob/v3.15.3/InternalDocs/qsbr.md)。对于从未被非归属线程触碰的私有容器，`ensure_shared_on_resize()` 不打共享标记，扩容时直接同步释放，免除单线程滞留[[10]](https://github.com/python/cpython/blob/v3.15.3/Objects/listobject.c)。

### 2.2 源自 FreeBSD GUS 的奇数写序号与宽限期源码剖析

`Python/qsbr.c` 衍生自 Jeffrey Roberson 为 FreeBSD 内核设计的 Global Unbounded Sequences（GUS）算法[[6]](https://github.com/python/cpython/blob/v3.15.3/Python/qsbr.c)[[21]](https://people.kernel.org/joelfernandes/gus-vs-rcu)，用 `2 + T` 个 64 位无界单调序号取代传统 3 纪元循环（`Include/internal/pycore_qsbr.h`）[[7]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_qsbr.h)：

```c
// Include/internal/pycore_qsbr.h (CPython 3.15.3)
#define QSBR_OFFLINE 0   // 线程已 detach，跳过不计入最小读序号
#define QSBR_INITIAL 1   // 写序号初值（奇数）
#define QSBR_INCR    2   // 步长 2，确保全部有效序号恒为奇数

struct _qsbr_pad {
    struct _qsbr_thread_state qsbr;
    char __padding[64 - sizeof(struct _qsbr_thread_state)];  // 独占 64 B 缓存行防伪共享
};
```

`grow_thread_array()` 分配线程槽数组（初值 `MIN_ARRAY_SIZE = 8`）时显式按 64 B 对齐消除伪共享；每当线程数突破 8/16/32/64 倍增扩容时，`_Py_qsbr_reserve()` 会触发一次 `_PyEval_StopTheWorld(interp)` 刷新各线程 `tstate->qsbr` 指针[[6]](https://github.com/python/cpython/blob/v3.15.3/Python/qsbr.c)。

![QSBR 靠奇数写序号与静默态打卡护住无锁读释放](assets/14-brc-qsbr-critical-sections/fig-04.svg)

一次完整的 QSBR 宽限期周期包含四步[[6]](https://github.com/python/cpython/blob/v3.15.3/Python/qsbr.c)[[16]](https://github.com/python/cpython/blob/v3.15.3/Python/pystate.c)：

1. **读端零锁、安全点统一打卡**：无锁读路径不碰 QSBR 计数器；线程抵达字节码回边或调用返回的 `check_periodics()` 时调用 `_Py_qsbr_quiescent_state()`，以 acquire 读 `shared->wr_seq` 并 release 写入本线程 `qsbr->seq`，宣告此刻不再持有无保护共享裸指针。
2. **Detach 即离线免拖累**：`_PyThreadState_Detach()` 调 `_Py_qsbr_detach()` 写 `QSBR_OFFLINE`（0），`_PyThreadState_Attach()` 调 `_Py_qsbr_attach()` 以 `seq_cst` 写回当前 `wr_seq`，使 I/O 阻塞线程不拖慢宽限期。
3. **写端摘链并打标 `qsbr_goal`**：原子发布新结构后，旧块按 `wr_seq + 2` 或立即 `_Py_qsbr_advance()` 打标入队[[9]](https://github.com/python/cpython/blob/v3.15.3/Objects/obmalloc.c)。
4. **宽限期扫描（`qsbr_poll_scan()`）**：`_Py_qsbr_poll()` 先快检 `QSBR_LEQ(goal, shared->rd_seq)`；未达标则发 `_Py_atomic_fence_seq_cst()`（与 attach 配对防乱序误读为 0），遍历全部非 0 线程槽求最小值 `min_seq` 并 CAS 推进 `shared->rd_seq`。`goal <= rd_seq` 成立即证明全部历史读者已过静默态，安全 `PyMem_Free()`。

### 2.3 延迟推进三阈值、4 KiB 块与 `mimalloc` 页协同

为降低多核写 `shared->wr_seq` 争用，`Objects/obmalloc.c` 引入延迟推进与 4096 B 块式队列。需要留意的是，`InternalDocs/qsbr.md` 仍写着旧值 `10`[[8]](https://github.com/python/cpython/blob/v3.15.3/InternalDocs/qsbr.md)，而 CPython 3.15.3 源码 `Objects/obmalloc.c`（第 136 行与第 1346–1432 行）在吸收 `gh-132519` 教训后已演进为三阈值协同[[9]](https://github.com/python/cpython/blob/v3.15.3/Objects/obmalloc.c)[[27]](https://github.com/python/cpython/issues/132519)：

```c
// Objects/obmalloc.c (CPython 3.15.3, Py_GIL_DISABLED)
#define WORK_ITEMS_PER_CHUNK  254         // 32 B 头 + 254 * 16 B = 精确 4096 B 单页
#define QSBR_DEFERRED_LIMIT   127         // 半页（127 项）即推进 wr_seq
#define QSBR_FREE_MEM_LIMIT   (1024*1024) // 单次或累计滞留 > 1 MiB 立即推进 wr_seq
#define QSBR_PAGE_MEM_LIMIT   (4096*20)   // mimalloc 空页滞留 > 80 KiB 立即推进 wr_seq
```

![QSBR 靠 64 B 填充与 4 KiB 块消除伪共享](assets/14-brc-qsbr-critical-sections/fig-05.svg)

`Objects/obmalloc.c` 的三项关键取舍值得留意[[9]](https://github.com/python/cpython/blob/v3.15.3/Objects/obmalloc.c)：其一，`struct _mem_work_item` 的 `ptr` 最低位复用为标签（0 调 `PyMem_Free`，1 调 `Py_DECREF` 服务 `_PyObject_XDecRefDelayed`）；其二，命中 127 项或 1 MiB 阈值时只推进 `wr_seq` 并置位 `_PY_EVAL_PROCESS_DELAYED_BIT`（`1U << 8`），把真实释放推迟到 `_Py_HandlePending()` 执行，既留足宽限期又避开容器改写中途触发 `__del__` 重入；其三，线程退出时 `_PyMem_AbandonDelayed()` 把残留块并入解释器共享队列并按 `gh-130794` 当场清理[[26]](https://github.com/python/cpython/issues/130794)，而空闲 `mimalloc` 页在等待 `page->qsbr_goal` 期间仍允许本线程同尺寸类热复用（`gh-145615`），不提前交还 OS 或跨尺寸类改写。

### 2.4 千线程下的 $`O(T)`$ 扫描代价与内存边界

正如 Joel Fernandes 对比 GUS 与 Linux Tree RCU 所指出的[[21]](https://people.kernel.org/joelfernandes/gus-vs-rcu)，GUS 的 `qsbr_poll_scan()` 线性扫描全部线程槽，复杂度为 $`O(T)`$；`InternalDocs/qsbr.md` 亦提示 1,000 线程以上可能成为瓶颈[[8]](https://github.com/python/cpython/blob/v3.15.3/InternalDocs/qsbr.md)。按 `calc/14.py`（每 64 B 槽跨核 L2/L3 读约 12 ns）复算：

| 线程槽规模 $`T`$（`calc/14.py`） | `_qsbr_shared.array` 内存占用 | 单次 `qsbr_poll_scan()` 估算耗时 | 工程观察 |
|---|---|---|---|
| 8 线程（`MIN_ARRAY_SIZE`） | 0.50 KiB | 0.10 µs | 单 L1 缓存即可容纳，几乎无感 |
| 16 线程 | 1.00 KiB | 0.19 µs | 16 核服务器计算池最优区间 |
| 64 线程 | 4.00 KiB | 0.77 µs | 维持亚微秒级，不影响吞吐 |
| 256 线程 | 16.00 KiB | 3.07 µs | 跨 NUMA 节点出现微秒级扫描毛刺 |
| 1,024 线程 | 64.00 KiB | 12.29 µs | 逼近 `InternalDocs/qsbr.md` 千线程警示线 |
| 2,048 线程 | 128.00 KiB | 24.58 µs | 高频扩容时多线程轮番扫描抬高总线带宽压力 |

在 `python3.15t` 中宜用 `asyncio` 承担海量 I/O 连接，将计算线程池收敛在物理核数 1×–2×（8–64 线程），把 QSBR 扫描稳在亚微秒内并规避运行期数组倍增 STW。

---

## 第 3 章 · 每对象细粒度临界区：防死锁挂起栈与双锁排序

### 3.1 直接对每个对象加互斥锁为何必死锁

去掉 GIL 后，`dict`、`list`、`set` 等可变内建容器的写入需要互斥保护，但直接给每对象加普通互斥锁会在日常 Python 代码里随时死锁：一是自定义 `__hash__` / `__eq__` 构造 AB-BA 死锁环——线程 1 锁 `d1` 后回调访问 `d2`，线程 2 锁 `d2` 后回调访问 `d1`；二是 `lst.clear()` 持锁期间 `Py_DECREF` 触发 `__del__` 重入 `lst` 或等待另一线程持有的 `threading.Lock` 引发自死锁/锁序反转；三是回调内遇到阻塞 I/O 或 GC STW 会拖死全部等锁线程。PEP 703 据此在每对象 1 B `ob_mutex` 之上叠加了一层线程本地防死锁挂起栈（Python Critical Sections）[[17]](https://peps.python.org/pep-0703/)[[18]](https://docs.python.org/3/c-api/synchronization.html)。

### 3.2 `PyCriticalSection` 栈与 2-bit Tagged Pointer 源码剖析

`Include/critical_section.h` 与 `Include/internal/pycore_critical_section.h` 将临界区记录直接分配在 C 调用栈上（零堆分配）[[12]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_critical_section.h)：

```c
// Include/critical_section.h & pycore_critical_section.h (CPython 3.15.3, LP64)
typedef struct PyCriticalSection {
    uintptr_t _cs_prev;          // 8 B: 指向上一层临界区的带标签指针（低 2 位存标志）
    struct PyMutex *_cs_mutex;   // 8 B: 当前锁指针（NULL 表示免锁直通）
} PyCriticalSection;             // 合计 16 B

typedef struct PyCriticalSection2 {
    PyCriticalSection _cs_base;  // 16 B
    struct PyMutex *_cs_mutex2;  // 8 B: 第二把锁指针（m1 < m2 升序）
} PyCriticalSection2;            // 合计 24 B

#define _Py_CRITICAL_SECTION_INACTIVE     0x1  // bit 0: 该层锁已被挂起释放
#define _Py_CRITICAL_SECTION_TWO_MUTEXES  0x2  // bit 1: 双锁节点
```

`Python/critical_section.c` 以 `static_assert(_Alignof(PyCriticalSection) >= 4)` 保证节点地址低 2 位空闲[[11]](https://github.com/python/cpython/blob/v3.15.3/Python/critical_section.c)。标准 GIL 构建下这些宏展开为空块；无 GIL 快路径仅做一次 `PyMutex_LockFast(m)` 并压入 `tstate->critical_section`。CAS 失败跌入 `_PyCriticalSection_BeginSlow()` 时依次走三步[[11]](https://github.com/python/cpython/blob/v3.15.3/Python/critical_section.c)：
1. **顶层同锁重入免加锁**：栈顶临界区已持有 `m` 时置 `c->_cs_mutex = NULL` 直接返回，退出时跳过解锁。
2. **STW 期间跳过加锁（`gh-144513`）**：检测到 `tstate->interp->stoptheworld.world_stopped` 为真时直接免锁直通[[28]](https://github.com/python/cpython/issues/144513)。
3. **先压栈再阻塞取锁**：先以 `c->_cs_mutex = NULL` 压栈，再调用 `PyMutex_Lock(m)`，拿锁后再写实 `c->_cs_mutex = m`。针对高频 `PySequence_Fast()`，内部还提供 `Py_BEGIN_CRITICAL_SECTION_SEQUENCE_FAST` 宏，仅当对象确为 `list` 时加锁，跳过不可变 `tuple`[[12]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_critical_section.h)。

### 3.3 惰性挂起（Lazy Suspension）与双锁地址排序

![临界区借按需挂起栈与地址排序消除嵌套双锁死锁](assets/14-brc-qsbr-critical-sections/fig-06.svg)

临界区破环依赖三项协同[[11]](https://github.com/python/cpython/blob/v3.15.3/Python/critical_section.c)[[16]](https://github.com/python/cpython/blob/v3.15.3/Python/pystate.c)：
1. **无争用不挂起**：内层锁空闲时 `PyMutex_LockFast()` 直接成功，不反复释放再重取外层锁。
2. **真阻塞全栈挂起**：一旦内层 `PyMutex_Lock()` 需泊车或触发阻塞 I/O，底层进入 `detach_thread()` 调用 `_PyCriticalSection_SuspendAll(tstate)`，沿 `tstate->critical_section` 释放全部活跃外层锁并标上 `INACTIVE`（`0x1`），强行打断「持有并等待」死锁环。
3. **唤醒与弹栈仅恢复栈顶**：`_PyThreadState_Attach()` 与 `_PyCriticalSection_Pop()` 见栈顶带 `0x1` 位时调用 `_PyCriticalSection_Resume()`，只重取当前最顶层锁并清 `0x1` 位，按 LIFO 逐层归位。
4. **双锁按地址升序**：`dict.update(other)`、`list.extend(other)` 等需同时锁两对象时，调用 `Py_BEGIN_CRITICAL_SECTION2(a, b)`（及 Python 3.14 新增的 `Py_BEGIN_CRITICAL_SECTION2_MUTEX(m1, m2)`[[18]](https://docs.python.org/3/c-api/synchronization.html)），先判断 `m1 == m2` 退化为单锁，否则按 `(uintptr_t)m1 < (uintptr_t)m2` 排序加锁、反序解锁，杜绝 AB-BA 死锁[[12]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_critical_section.h)。

### 3.4 临界区并非传统强互斥锁：三条语义红线

编写无 GIL C 扩展需留意临界区与传统强互斥锁的三条核心差异[[18]](https://docs.python.org/3/c-api/synchronization.html)[[19]](https://docs.python.org/3/howto/free-threading-extensions.html)：
1. **不可靠嵌套单锁同时保护两个对象**：仅最顶层临界区保证持锁，嵌套单锁遇争用会释放外层锁；双对象操作需用 `Py_BEGIN_CRITICAL_SECTION2`。
2. **临界区内任何可能阻塞的调用都会静默放锁，含 `Py_DECREF`**：跨线程 `Py_DECREF` 争抢 BRC 桶锁或触发 `__del__` 均会触发外层挂起，导致并发线程看到半更新对象字段（见 5.3 节 `gh-163204`）[[30]](https://github.com/python/cpython/issues/163204)。安全做法是在临界区内先把内部指针与长度不变量闭合，把待释放旧对象暂存局部变量，退出 `Py_END_CRITICAL_SECTION()` 后再统一 `Py_XDECREF`。
3. **`PyDict_Next()` 由调用方在外部持锁（`gh-120858`）**：CPython 移除了 `PyDict_Next()` 内部临界区——单次加锁无法保护迭代间隙的借用引用与游标 `pos`，且内层锁会挂起调用方外层锁；遍历字典需在整条 `while` 循环外侧包裹 `Py_BEGIN_CRITICAL_SECTION(dict)`[[18]](https://docs.python.org/3/c-api/synchronization.html)[[29]](https://github.com/python/cpython/issues/120858)。

---

## 第 4 章 · 1 B `PyMutex` 与 `ParkingLot`：轻量锁、自旋泊车与同步原语家族

### 4.1 为什么对象头只能承受 1 B 锁

标准 `pthread_mutex_t` 在 Linux glibc x86-64 上占 40 B、macOS Darwin LP64 上占 64 B，直接塞入对象头会让千万级对象堆膨胀近半 GiB 并击穿缓存行。按 `calc/14.py` 复算 1,000 万个堆对象内嵌锁字段的内存总量：

| 锁实现（`calc/14.py`，1,000 万对象） | 单锁体积 | 1,000 万对象锁总内存 | 相对 `PyMutex` 倍数 | `PyMutex` 节省比例 |
|---|---|---|---|---|
| CPython `PyMutex`（`uint8_t _bits`） | 1 B | 9.54 MiB | 1.0x（基准） | — |
| Linux glibc `pthread_mutex_t` | 40 B | 381.47 MiB | 40.0x | 节省 97.5% |
| macOS Darwin `pthread_mutex_t` | 64 B | 610.35 MiB | 64.0x | 节省 98.4% |

CPython 借鉴 WebKit 的 `WTF::Lock` + `WTF::ParkingLot` 架构[[22]](https://webkit.org/blog/6161/locking-in-webkit/)：同一时刻真正排队的线程数受限于活跃 OS 线程总数，因此只需在对象头留 1 B 状态位，把等待队列外置到全局泊车表按锁地址动态挂接。`Include/cpython/pylock.h` 仅用低 2 位编码 4 态（`0b00` 未锁、`0b01` 已锁、`0b10` 未锁有泊车、`0b11` 已锁有泊车），无争用加解锁全部内联为 1 B CAS，支持 `{0}` 零初始化，唯一契约是不可拷贝或 `realloc` 搬迁地址[[15]](https://github.com/python/cpython/blob/v3.15.3/Include/cpython/pylock.h)[[18]](https://docs.python.org/3/c-api/synchronization.html)。

### 4.2 自适应 40 次微自旋、1 ms 公平交接与 257 桶泊车表

单字节 CAS 失败后，线程进入 `Python/lock.c` 的 `_PyMutex_LockTimed()`（默认带 `_PY_LOCK_DETACH`）按三阶段处理争用[[13]](https://github.com/python/cpython/blob/v3.15.3/Python/lock.c)：
1. **微争用自旋（`MAX_SPIN_COUNT = 40`）**：仅 `Py_GIL_DISABLED` 启用（标准构建为 0）。未见 `_Py_HAS_PARKED` 时执行最多 40 次 `_Py_yield()`（`sched_yield()` / `SwitchToThread()`）并重试 CAS，用用户态短让步消化纳秒级容器短锁。
2. **置位并泊车**：自旋耗尽或已有等待者时，在 C 原生栈上构造 `struct mutex_entry`（写入 `time_to_be_fair = now + TIME_TO_BE_FAIR_NS`，其中 `TIME_TO_BE_FAIR_NS = 1,000,000` ns 即 1 ms），置位 `_Py_HAS_PARKED` 后进入 `_PyParkingLot_Park()`；若带 `_PY_LOCK_PYTHONLOCK` 且处于 `Py_IsFinalizing()` 关机期则直接抛 `PythonFinalizationError` 防挂死。
3. **非公平吞吐优先 + 1 ms 公平交接**：解锁路径 `_PyMutex_TryUnlock()` 经 `mutex_unpark()` 检查队首等待时长——未超 1 ms 清零 `_Py_LOCKED` 允许热核新线程插队（Barging）保吞吐；超过 1 ms 设 `handed_off = 1` 并保持 `_Py_LOCKED = 1` 直接移交所有权防饥饿。

![1 B 互斥锁借 257 桶泊车表把队列移出对象头](assets/14-brc-qsbr-critical-sections/fig-07.svg)

`Python/parking_lot.c` 用 257 个质数静态桶（`NUM_BUCKETS = 257`，每桶 32 B 共 8.03 KiB，见 `calc/14.py`）承载所有睡眠队列[[14]](https://github.com/python/cpython/blob/v3.15.3/Python/parking_lot.c)：桶锁采用不依赖泊车表的 8 B 字长锁 `_PyRawMutex`（低 1 位锁标志、高 63 位直链等待者栈上 `raw_mutex_entry`，对标 WebKit `WTF::WordLock`）；入队前在桶锁内执行 `atomic_memcmp()` 复核锁字节防丢唤醒，释放桶锁后先 `PyEval_ReleaseThread()` detach 再休眠于栈上平台 `_PySemaphore`（Linux `sem_clockwait(CLOCK_MONOTONIC)`、macOS `pthread_cond_timedwait_relative_np`、Windows `CreateSemaphore` + `SIGINT`）；超时醒来若见 `wait.is_unparking` 为真则等完唤醒信号再销毁栈信号量防 UAF；`_PyParkingLot_Unpark()` 在桶锁外执行唤醒，`_PyParkingLot_AfterFork()` 在子进程清零重建全部 257 桶。

### 4.3 同步原语家族横向对照与扩展选型树

基于同一泊车表，`Python/lock.c` 派生出完整无 GIL 原语家族[[13]](https://github.com/python/cpython/blob/v3.15.3/Python/lock.c)：1 B `PyEvent` 与 `_PyOnceFlag`（`_PyParkingLot_UnparkAll` 广播唤醒）、24 B `_PyRecursiveMutex`（`threading.RLock` 与 `gh-126688` fork 重置）、8 B 写优先 `_PyRWMutex`（高 62 位读者计数，见等待写者即拦新读者，但多核纯读仍写共享缓存行），以及 4 B `_PySeqLock`（偶数空闲/奇数写锁，读者零写操作并借 `gh-121368` 新增的 `_Py_atomic_fence_acquire()` 校验序号，专攻类型属性查找等极短无副作用热读缓存）。

![无 GIL 六类同步与回收原语的体积、屏障与语义对照](assets/14-brc-qsbr-critical-sections/fig-08.svg)

结合官方同步原语文档[[18]](https://docs.python.org/3/c-api/synchronization.html)与扩展移植指南[[19]](https://docs.python.org/3/howto/free-threading-extensions.html)，C/C++/Rust 扩展可按四步决策树落位：

![无 GIL C 扩展选锁先判阻塞回调再定临界区或原语](assets/14-brc-qsbr-critical-sections/fig-09.svg)

对照 [Rust 源码长卷](https://zyaochen.github.io/rust-source-scroll/) 与 [Go 源码长卷](https://zyaochen.github.io/go-source-scroll/)：Rust `parking_lot` 同源 WebKit 1 B 思路并借编译期所有权消解数据竞争；Go `sync.Mutex` 同样以 1 ms 为阈值切入饥饿模式。CPython 为兼容三十年动态重入对象协议，在 1 B `PyMutex` 之上叠出惰性挂起临界区栈，以放弃外层强互斥换取全生态无死锁演进。

---

## 第 5 章 · 典型故障与公开事故：BRC 滞留翻倍、QSBR 内存失控与 STW 公平交接死锁

### 5.1 【公开事故】PyTorch `BEVFormer` 迁往 Python 3.14t 内存翻倍（10 GB → 20 GB）：Detached 归属线程滞留 BRC 队列（2026 年 9 月）

- **时间与组织**：2026 年 9 月由社区工程师 Xiaowei Lu（`weixlu`）在 Python 官方 Discourse 论坛公开报告（*"Py314t uses 2× memory"*）[[25]](https://discuss.python.org/t/py314t-uses-2x-memory/108941)；2026 年 9 月 20 日由 CPython 核心开发者 Kumar Aditya（`kumaraditya303`）立案 `python/cpython#157838`，PR `#157839` 于 2026 年 9 月 23 日合入主线并回移植至 Python 3.14 与 3.15 分支，issue `#157838` 于 9 月 29 日关闭[[24]](https://github.com/python/cpython/issues/157838)。
- **现象**：将自动驾驶感知模型 `BEVFormer` 的 PyTorch 训练框架从标准 Python 3.14 迁至无 GIL 的 Python 3.14t 后，训练进程常驻内存从约 10 GB 攀升至约 20 GB（精确翻倍），同时 `/dev/shm/torch` 共享内存分区持续堆积大量未释放张量文件[[24]](https://github.com/python/cpython/issues/157838)[[25]](https://discuss.python.org/t/py314t-uses-2x-memory/108941)。
- **根因**：`torch.DataLoader` 借助 `multiprocessing.Queue` 在线程与进程间搬运大体积 PyTorch Tensor。这些 Tensor 对象由主线程或生产线程创建（`ob_tid` 指向创建线程），随后推入 `Queue` 内置的 `collections.deque` 缓冲；由后台 `_feed` 线程逐一取出序列化发往管道后调用 `Py_DECREF`。当 `_feed` 线程将 Tensor 的 `ob_ref_shared` 减为 0 时，BRC 将对象推入创建线程的 `objects_to_merge` 队列并置位 `_PY_EVAL_EXPLICIT_MERGE_BIT`。问题在于，创建线程此时正长时间处于 `_Py_THREAD_DETACHED` 状态（阻塞在锁、管道或系统调用中），迟迟不回到 Python 字节码安全点消费合并队列。尽管循环 GC 运行时会强行排空各线程的 BRC 队列，但每个 PyTorch Tensor 在 Python 堆上只是一个极轻的对象壳，背后挂载着数十至数百 MiB 的张量底层内存——对象总数远达不到触发循环 GC 的计数门槛，致使成百上千 MiB 底层张量被长久滞留在 BRC 队列中[[24]](https://github.com/python/cpython/issues/157838)[[25]](https://discuss.python.org/t/py314t-uses-2x-memory/108941)。
- **修复与实测效果**：社区先测试了在 `deque_append_impl` 入队时提前调用 `_Py_ExplicitMergeRefcount` 主动放弃偏向的方案，虽能让 `/dev/shm/torch` 归零，但会给单线程 `deque` 引入额外原子开销。最终 PR `#157839` 在 `Python/brc.c` 实现了通用机制：当入队线程发现归属线程处于 detached 状态时，通过 `_PyThreadState_TrySuspendDetached()` 原子挂起归属线程（复用 STW 状态机），代为合并其 `objects_to_merge` 队列，再恢复归属线程并在桶锁外调用 `decref_merged_objects()` 立即销毁对象[[1]](https://github.com/python/cpython/blob/v3.15.3/Python/brc.c)[[24]](https://github.com/python/cpython/issues/157838)。作者验证该修复后，`BEVFormer` 训练内存从 20 GB 完整回落至 10 GB 基线[[25]](https://discuss.python.org/t/py314t-uses-2x-memory/108941)。

### 5.2 【公开事故】高线程周转与大块列表扩容引发 QSBR 延迟队列膨胀 49.61 倍与 OOM（2025 年 3–6 月）

- **时间与组织**：2025 年 3 月 3 日与 4 月 14 日由开发者 Tom Pytel（`tom-pytel`）在 CPython 仓库连续报告两起关联 QSBR 内存缺陷：`python/cpython#130794`（高线程周转 OOM，3 月 11 日修复关闭）[[26]](https://github.com/python/cpython/issues/130794)与 `python/cpython#132519`（大块延迟释放内存失控，6 月 10 日并入 `#133136` 关闭，随后由 Neil Schemenauer 的 PR `#135473` 于 6 月 25 日合入修复并经 `#135912` / `#136480` 回移植至 3.14 / 3.13）[[27]](https://github.com/python/cpython/issues/132519)。
- **实测现象**：
  - 在 `#130794` 中，程序在循环中每轮派生 10 个短命工作线程，每个线程对共享列表做一次 `l *= 2` 扩容后即退出销毁；在不手动调用 `gc.collect()` 的情况下，延迟释放块持续累积直至进程耗尽全部内存触发 OOM[[26]](https://github.com/python/cpython/issues/130794)。
  - 在 `#132519` 中，主线程循环创建大小约 23.73 MiB（`3840 * 2160 * 3 = 24,883,200` B，等价于一张 4K RGB 图像缓冲区）的列表，经 `queue.Queue` 传给工作线程执行 `l.append(0)` 触发非归属线程扩容与 `_PyMem_FreeDelayed()`。进程峰值物理内存 `VmHWM` 实测数据与 `calc/14.py` 复算比例如下[[27]](https://github.com/python/cpython/issues/132519)：
    - 标准 GIL 构建基线：135,104 kB（131.94 MiB）
    - 修复前无 GIL QSBR：6,702,788 kB（6,545.69 MiB / 6.39 GiB），相对 GIL 基线放大 49.61 倍。
- **根因**：两起案例精准打在早期 QSBR 的两处策略缺陷上。其一，短命线程各自只产生 1 个延迟释放项（远低于 `QSBR_DEFERRED_LIMIT`），退出前调用旧版 `_PyMem_AbandonDelayed()` 仅把未处理块拼入解释器共享队列 `interp->mem_free_queue` 而未触发清理；若其余活线程从未命中自身阈值调用 `_PyMem_ProcessDelayed()`，共享队列就成了单向内存黑洞[[26]](https://github.com/python/cpython/issues/130794)。其二，早期 QSBR 仅按对象个数而非字节总量决定是否推进 `wr_seq`，导致上百个 23.73 MiB 的旧数组迟迟不推进宽限期，在数秒内吞掉 6.39 GiB 物理内存[[27]](https://github.com/python/cpython/issues/132519)。
- **修复**：CPython 在 `Objects/obmalloc.c` 同时落地两项改进：`_PyMem_AbandonDelayed()` 合并队列后立即执行 `process_interp_queue()` 清理已跨宽限期的旧块；同时引入字节容量双阈——`QSBR_FREE_MEM_LIMIT = 1024*1024`（1 MiB）与 `QSBR_PAGE_MEM_LIMIT = 4096*20`（80 KiB），单次或累计滞留超过 1 MiB 立即推进 `wr_seq` 并唤醒当前线程的 `_PY_EVAL_PROCESS_DELAYED_BIT`[[9]](https://github.com/python/cpython/blob/v3.15.3/Objects/obmalloc.c)。

### 5.3 【公开事故】`PyMutex` 1 ms 公平交接撞上 STW 暂停引发临界区死锁与临界区内 `Py_DECREF` 状态撕裂（2026 年 2 月 & 12 月）

- **时间与组织**：
  - 案例 A：2026 年 2 月 5 日由 PEP 703 作者 Sam Gross（`colesbury`）提交 `python/cpython#144513`，次日经 PR `#144524` 修复关闭并回移植至 3.14[[28]](https://github.com/python/cpython/issues/144513)。
  - 案例 B：2026 年 12 月 5 日由社区贡献者 `espressolee` 提交 `python/cpython#163204`，集中披露标准库多处在临界区内调用 `Py_DECREF` 引发半更新状态竞态与崩溃（其中 `io.BytesIO` 复现脚本在 macOS arm64 无 GIL 构建上 10/10 崩溃，开启 `-X gil=1` 后 0/10）[[30]](https://github.com/python/cpython/issues/163204)。
- **根因机制 A（`#144513`：STW 与公平交接的四方死锁）**：按常规设计，所有线程响应 Stop-The-World 请求调用 `_PyThreadState_Detach()` 时，都会借 `_PyCriticalSection_SuspendAll()` 释放所持全部临界区锁，因此 STW 暂停期间对象锁理应处于全空闲状态。但高争用下存在一条隐蔽时序缝隙：
  1. 线程 B 在 `PyMutex_Lock()` 排队超过 `TIME_TO_BE_FAIR_NS`（1 ms），泊车前已经 detach，并恰好在休眠中响应 STW 计入暂停安全点（`_Py_THREAD_SUSPENDED`）。
  2. 原持锁线程 A 在响应 STW 时释放其临界区调用 `PyMutex_Unlock()`，进入 `mutex_unpark()` 发现队首线程 B 排队时长已超过 1 ms，于是触发公平交接（`entry->handed_off = 1`），保持 `_Py_LOCKED = 1` 不清零，把锁所有权直接交给此刻正沉睡在 STW 安全点上的线程 B。
  3. STW 发起线程（如循环 GC 或运行时检查）此刻若对同一对象进入 `Py_BEGIN_CRITICAL_SECTION`，看到 `_Py_LOCKED == 1` 就会陷入等待线程 B 放锁；而线程 B 醒来后被拦在 `_PyThreadState_Attach()` 里等 STW 结束——双方永久互锁，且因窗口极窄，常规单测几乎无法触发[[28]](https://github.com/python/cpython/issues/144513)。
- **根因机制 B（`#163204`：临界区内 `Py_DECREF` 暴露半更新状态）**：`io.BytesIO.write()`、`bytearray` 并发 resize、`io.TextIOWrapper` 解码状态以及 `itertools.product`/`combinations`/`permutations` 等 C 实现，曾在持有对象临界区且内部缓冲区指针或迭代游标尚未更新完毕时调用 `Py_DECREF` 释放旧元素；无 GIL 下 `Py_DECREF` 跨线程入 BRC 队列争抢桶锁或运行析构会触发线程 detach 挂起外层临界区，另一线程随即进入该临界区读到半更新的指针与长度（例如 `io.BytesIO` 用例在 release 与 debug 无 GIL 构建上均 10/10 崩溃，`io.TextIOWrapper` 在 release/debug 下分别 3/30 与 15/30 触发异常）[[30]](https://github.com/python/cpython/issues/163204)。
- **修复与启示**：PR `#144524` 在 `_PyCriticalSection_BeginSlow` 与 `_PyCriticalSection2_BeginSlow` 增补 `if (tstate->interp->stoptheworld.world_stopped)` 判断，STW 期间直接置 `NULL` 免锁直通[[11]](https://github.com/python/cpython/blob/v3.15.3/Python/critical_section.c)；`#163204` 已提交系列修复 PR（`#163301`、`#163261`、`#163284`、`#163285`，截至 2026 年 12 月仍在评审中）以逐一将临界区内的引用释放移至不变量闭合后或临界区外执行[[30]](https://github.com/python/cpython/issues/163204)。两起事故合在一起划清了无 GIL 开发的底线：临界区与 `PyMutex` 公平交接深度耦合运行时生命周期，切忌套用传统强互斥锁的直觉写代码。

### 5.4 【示意】16 核跨线程推理流水线的 BRC 积压、计数乒乓与 QSBR 停滞算例

以下为按机制构造的示意场景，数字为算例（全部由 `calc/14.py` 复算产出），不对应任何真实公司。

某部署在 16 核容器上的无 GIL 图像特征推理流水线采用 2 个生产线程 + 14 个消费线程：2 个生产线程合计每秒构造 8,000 个封装 256 KiB 特征缓冲的批次对象（分配速率 2,000.0 MiB/s）经队列分发给 14 个消费线程处理并释放；同时，14 个消费线程每线程每秒对同一份未永生化的全局模型句柄执行 160 万次跨线程引用计数增减（合计每秒 2,240 万次原子 RMW）；此外，一后台共享状态表每秒跨线程扩容 1,000 次，每次经 QSBR 延迟释放 2.0 MiB 旧数组。对比三种运行形态的量化表现：

| 运行形态（`calc/14.py`） | BRC 额外滞留 RSS | 跨核计数乒乓 CPU 损耗 | QSBR 额外钉死 RSS | 根因与治理动作 |
|---|---|---|---|---|
| 形态 A：无 detached 代合并 + 热句柄非永生 | 1,000.0 MiB（0.98 GiB，4,000 对象 / 16 块 32.0 KiB） | 1.008 核秒/s（22.4 Mops/s × 45 ns） | 4.0 MiB | 生产者 I/O 阻塞 500 ms 期间 BRC 队列不消费；热句柄在 14 核间持续 MESI 乒乓 |
| 形态 B：1 个线程陷入 200 ms 未 detach 的纯 C 循环 | 4.0 MiB | 1.008 核秒/s | 400.0 MiB（200 个 2.0 MiB 数组） | 未调 `Py_BEGIN_ALLOW_THREADS` 导致该线程既不置 `QSBR_OFFLINE` 也不打卡，全局 `rd_seq` 冻结 200 ms |
| 形态 C：CPython 3.15.3 规范治理态 | 4.0 MiB（瞬态） | 0.034 核秒/s（降幅 96.7%） | 4.0 MiB（瞬态，合计 8.0 MiB） | 3.15.3 detached 代合并清零 BRC 积压 + 热句柄永生化 + 纯 C 耗时循环前正确 detach |

同一套业务流量下，仅仅因为未升级含 `gh-157838` 修复的运行时、热点全局只读句柄未永生化，或在扩展里遗漏一对 `Py_BEGIN_ALLOW_THREADS`/`Py_END_ALLOW_THREADS`，进程就会平白多出 400.0 MiB 至 1,000.0 MiB 峰值常驻内存并浪费超过 1 整颗 CPU 核心的缓存一致性带宽；完成三项治理后，额外滞留压降至 8.0 MiB 瞬态窗口，跨核引用计数损耗降幅达 96.7%。

---

## 第 6 章 · Runbook：无 GIL 内部基石排障、扩展审计与上线检查

- [ ] **核验生产 `python3.15t` 补丁基线已包含 BRC 与 QSBR 关键修复**：执行 `python3.15t -VV` 确认版本不低于 CPython 3.15.3（或已合入 `gh-157838`、`gh-130794`、`gh-132519`、`gh-144513` 回移植的 3.14 补丁版）[[24]](https://github.com/python/cpython/issues/157838)[[27]](https://github.com/python/cpython/issues/132519)[[28]](https://github.com/python/cpython/issues/144513)；若仍停留在未修复旧版且业务存在跨线程传递大 Tensor 或大缓冲，先升级解释器基线再放量。
- [ ] **诊断跨线程生产-消费内存翻倍与 BRC 队列滞留**：若 `python3.15t` 稳态 `VmRSS` 较标准 GIL 构建高出 30% 以上，在压测态对比调用一次 `gc.collect()` 前后的 `/proc/<pid>/status` `VmRSS`；若 `gc.collect()` 瞬间回收超 20% 物理内存且 `len(gc.get_objects())` 变化极小，用 `gdb -batch -ex "thread apply all bt"` 检查对象创建线程是否长期停在 detached 阻塞点，排查跨线程大对象归属与运行时版本。
- [ ] **审计 C/C++ 扩展长耗时计算是否正确包裹 `Py_BEGIN_ALLOW_THREADS`**：对无 GIL 环境下任何单次持续超 5 ms 的纯 C、SIMD 或阻塞 I/O 代码段，核对源码是否在进入前调用 `Py_BEGIN_ALLOW_THREADS` 触发 `_PyThreadState_Detach()`；未 detach 的长循环会把该线程 `qsbr->seq` 钉死在旧值，不仅拉长 STW 停顿，还会直接卡死整进程的 QSBR 延迟回收[[6]](https://github.com/python/cpython/blob/v3.15.3/Python/qsbr.c)[[16]](https://github.com/python/cpython/blob/v3.15.3/Python/pystate.c)。
- [ ] **限制高周转短命线程与千线程规模上限**：采集 `cat /proc/<pid>/status | grep Threads` 与 `threading.active_count()`，将 `python3.15t` 计算工作线程池固定在物理核数 1×–2×（建议不超过 256 线程），避免按请求创建销毁短命线程；若活跃线程长期超 1,000，用 `perf` 核查 `qsbr_poll_scan()` 采样占比（红线 > 2%），并将海量连接 I/O 迁往 `asyncio` 协程[[8]](https://github.com/python/cpython/blob/v3.15.3/InternalDocs/qsbr.md)。
- [ ] **采样定位热点非永生共享对象的 BRC 缓存行乒乓**：在 8/16 核阶梯压测中运行 `perf record -g -e cache-misses` 或 `samply record`，若 `_Py_DecRefShared`、`Py_INCREF` 或某全局只读 `PyCapsule`/句柄占 CPU 采样超 5%，评估将该只读句柄永生化（参考 PY-13 中 NumPy `#30494` 治理）或改为线程局部缓存，消除跨核原子 RMW 乒乓[[3]](https://github.com/python/cpython/blob/v3.15.3/Include/refcount.h)[[20]](https://iacoma.cs.uiuc.edu/iacoma-papers/pact18.pdf)。
- [ ] **全量审计 C/Cython 扩展中 `PyDict_Next()` 的外部临界区包裹**：在扩展源码树执行 `grep -rn "PyDict_Next" src/`，逐处确认整条 `while (PyDict_Next(...))` 循环外侧已包裹 `Py_BEGIN_CRITICAL_SECTION(dict)`，且循环体内不执行可能触发挂起外层锁的未知 Python 回调[[18]](https://docs.python.org/3/c-api/synchronization.html)[[29]](https://github.com/python/cpython/issues/120858)；若循环内确需执行回调，改用先收集强引用快照再遍历。
- [ ] **审查临界区内 `Py_DECREF` 顺序杜绝半更新状态暴露**：排查自研扩展全部 `Py_BEGIN_CRITICAL_SECTION` / `Py_BEGIN_CRITICAL_SECTION2` 代码段，确认不使用嵌套单锁代替双锁，且在结构指针、长度与游标全部闭合前不执行可能阻塞的 `Py_DECREF`——将待释放旧指针移入局部 C 变量，待退出 `Py_END_CRITICAL_SECTION()` 后统一 `Py_XDECREF`[[30]](https://github.com/python/cpython/issues/163204)。
- [ ] **核查 `PyMutex` 不可拷贝、零初始化与纯 C 叶子红线**：静态扫描扩展中的 `PyMutex` 字段，确认全部位于地址固定的结构体且以 `{0}` 零初始化（绝不放入会 `realloc` 搬迁地址的连续数组）；凡持有裸 `PyMutex`（而非临界区）的代码区间，核验内部仅含纯 C 叶子逻辑，不调用任意 Python 回调或可能触发 GC/STW 的 C-API[[15]](https://github.com/python/cpython/blob/v3.15.3/Include/cpython/pylock.h)[[18]](https://docs.python.org/3/c-api/synchronization.html)。
- [ ] **监控大容器高频扩容下的 `VmHWM / VmRSS` 峰值比**：对高频跨线程扩容大列表或大字典的负载，压测记录 `VmHWM` 与稳态 `VmRSS`；若比值超 1.5x，检查延迟块是否持续撞击 1 MiB `QSBR_FREE_MEM_LIMIT` 阈值、是否存在卡住静默态的扩展线程，并对已知规模的容器预分配容量降低 resize 频次[[9]](https://github.com/python/cpython/blob/v3.15.3/Objects/obmalloc.c)[[27]](https://github.com/python/cpython/issues/132519)。
- [ ] **在 CI 中强制接入 ThreadSanitizer（TSan）无 GIL 并发套件**：使用 `--disable-gil --with-thread-sanitizer` 构建测试解释器，对扩展执行至少 8 线程 60 秒并发压力回归，将任意 Data Race、Use-After-Free 与 `Py_DEBUG` 模式下的 `_Py_CRITICAL_SECTION_ASSERT_OBJECT_LOCKED` 断言失败设为合并门禁[[12]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_critical_section.h)[[19]](https://docs.python.org/3/howto/free-threading-extensions.html)。
- [ ] **预案化临界区/STW/泊车死锁的现场堆栈取证**：当 `python3.15t` 进程卡死且 CPU 利用率跌至 0% 时，向进程发送 `SIGUSR1`（触发 `faulthandler`）并执行 `gdb -p <PID> -batch -ex "thread apply all bt"` 抓取全线程 C/Python 堆栈；若同时观察到线程阻塞于 `_PyParkingLot_Park` / `_PyMutex_LockTimed` 与 `_PyEval_StopTheWorld`，保留转储重点排查裸 `PyMutex` 内回调 Python 的违规路径。
- [ ] **保留 `PYTHON_GIL=1` 对照开关做秒级止血与竞态归因**：线上出现仅在无 GIL 构建偶发的段错误、数据损坏或异常 RSS 尖峰时，在灰度实例临时注入 `PYTHON_GIL=1` 重启对照；若故障完全消失（类似 `gh-163204` 无 GIL 10/10 对比 `-X gil=1` 0/10），即可快速止血回滚并锁定为无 GIL 同步/引用计数缺陷，再于离线 TSan 环境中定位根治[[30]](https://github.com/python/cpython/issues/163204)。

---

## 延伸阅读

- **本书相邻篇目**：
  - [PY-13｜并发与并行｜GIL 演化、PEP 703 Free-Threading 与子解释器](./13-gil-free-threading-subinterp.md) — 宏观拆解 5 ms GIL、PEP 703/779/803 演进路径与子解释器并发选型。
  - [PY-15｜并发与并行｜threading、multiprocessing、fork 死锁与共享内存 IPC](./15-threading-multiprocessing-fork.md) — `_Py_brc_after_fork`、`_Py_qsbr_after_fork`、`_PyParkingLot_AfterFork` 在多线程 `fork` 下的死锁边界与 `forkserver` 默认切换。
  - [PY-16｜内存与回收｜引用计数、永生对象、弱引用与析构陷阱](./16-refcount-immortal-weakref.md) — 深入 PEP 683 永生对象如何协同 BRC 扫除跨核热点计数乒乓，以及 `_Py_REF_MAYBE_WEAKREF` 弱引用链路。
  - [PY-17｜内存与回收｜循环垃圾回收：从三代分代到增量 GC 与无 GIL 停顿](./17-cyclic-gc-incremental.md) — 无 GIL 构建下 STW 暂停、BRC 队列合并与 `mimalloc` 堆遍历回收的完整交互。
  - [PY-18｜内存与回收｜内存分配器：pymalloc 三层池、mimalloc 切换与 RSS 留存](./18-pymalloc-mimalloc-arenas.md) — `mimalloc` 线程局部堆与 `mi_page_t` QSBR 延迟复用底层机制。
  - [PY-20｜生态、扩展与诊断｜C API、Stable ABI（abi3 / abi3t）、Buffer 协议与 Rust/C++ 扩展](./20-c-api-abi3-pyo3-extensions.md) — PEP 803 `abi3t` 与 PyO3/Cython 无 GIL 临界区与互斥锁适配实践。
- **兄弟系列在线对照**：
  - [SRE-Runtime · 06 事件循环、协程与 GIL 并发陷阱](https://zyaochen.github.io/sre-runtime/06-event-loop-async-gil/) — 线上服务视角下的尾延迟与并发内存治理。
  - [Rust 源码长卷](https://zyaochen.github.io/rust-source-scroll/) — 对照 `parking_lot` 泊车表与编译期所有权消除引用计数争用的路线。
  - [Go 源码长卷](https://zyaochen.github.io/go-source-scroll/) — 对照 `sync.Mutex` 1 ms 饥饿模式切换与并发三色 GC 的取舍。
  - [SRE-System](https://zyaochen.github.io/sre-system/) — CPU 缓存一致性（MESI）、内存屏障（acquire/release/seq_cst）与 `futex` 内核原语。

## 参考文献

[1] CPython Core Developers. CPython 3.15.3 `Python/brc.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Python/brc.c](https://github.com/python/cpython/blob/v3.15.3/Python/brc.c)

[2] CPython Core Developers. CPython 3.15.3 `Include/internal/pycore_brc.h` (2026) [https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_brc.h](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_brc.h)

[3] CPython Core Developers. CPython 3.15.3 `Include/refcount.h` (2026) [https://github.com/python/cpython/blob/v3.15.3/Include/refcount.h](https://github.com/python/cpython/blob/v3.15.3/Include/refcount.h)

[4] CPython Core Developers. CPython 3.15.3 `Objects/object.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Objects/object.c](https://github.com/python/cpython/blob/v3.15.3/Objects/object.c)

[5] CPython Core Developers. CPython 3.15.3 `Include/internal/pycore_object.h` (2026) [https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_object.h](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_object.h)

[6] CPython Core Developers. CPython 3.15.3 `Python/qsbr.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Python/qsbr.c](https://github.com/python/cpython/blob/v3.15.3/Python/qsbr.c)

[7] CPython Core Developers. CPython 3.15.3 `Include/internal/pycore_qsbr.h` (2026) [https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_qsbr.h](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_qsbr.h)

[8] CPython Core Developers. CPython 3.15.3 `InternalDocs/qsbr.md` (2026) [https://github.com/python/cpython/blob/v3.15.3/InternalDocs/qsbr.md](https://github.com/python/cpython/blob/v3.15.3/InternalDocs/qsbr.md)

[9] CPython Core Developers. CPython 3.15.3 `Objects/obmalloc.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Objects/obmalloc.c](https://github.com/python/cpython/blob/v3.15.3/Objects/obmalloc.c)

[10] CPython Core Developers. CPython 3.15.3 `Objects/listobject.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Objects/listobject.c](https://github.com/python/cpython/blob/v3.15.3/Objects/listobject.c)

[11] CPython Core Developers. CPython 3.15.3 `Python/critical_section.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Python/critical_section.c](https://github.com/python/cpython/blob/v3.15.3/Python/critical_section.c)

[12] CPython Core Developers. CPython 3.15.3 `Include/internal/pycore_critical_section.h` (2026) [https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_critical_section.h](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_critical_section.h)

[13] CPython Core Developers. CPython 3.15.3 `Python/lock.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Python/lock.c](https://github.com/python/cpython/blob/v3.15.3/Python/lock.c)

[14] CPython Core Developers. CPython 3.15.3 `Python/parking_lot.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Python/parking_lot.c](https://github.com/python/cpython/blob/v3.15.3/Python/parking_lot.c)

[15] CPython Core Developers. CPython 3.15.3 `Include/cpython/pylock.h` (2026) [https://github.com/python/cpython/blob/v3.15.3/Include/cpython/pylock.h](https://github.com/python/cpython/blob/v3.15.3/Include/cpython/pylock.h)

[16] CPython Core Developers. CPython 3.15.3 `Python/pystate.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Python/pystate.c](https://github.com/python/cpython/blob/v3.15.3/Python/pystate.c)

[17] Sam Gross. PEP 703 – Making the Global Interpreter Lock Optional in CPython (2023) [https://peps.python.org/pep-0703/](https://peps.python.org/pep-0703/)

[18] Python Documentation. Synchronization primitives — Python 3.15.3 C-API Reference (2026) [https://docs.python.org/3/c-api/synchronization.html](https://docs.python.org/3/c-api/synchronization.html)

[19] Python Documentation. C API extension support for free threading (2026) [https://docs.python.org/3/howto/free-threading-extensions.html](https://docs.python.org/3/howto/free-threading-extensions.html)

[20] Jiho Choi, Thomas Shull, Josep Torrellas (UIUC). Biased Reference Counting: Minimizing Atomic Operations in Garbage Collection (PACT 2018) [https://iacoma.cs.uiuc.edu/iacoma-papers/pact18.pdf](https://iacoma.cs.uiuc.edu/iacoma-papers/pact18.pdf)

[21] Joel Fernandes. GUS (Global Unbounded Sequences) vs RCU (2020) [https://people.kernel.org/joelfernandes/gus-vs-rcu](https://people.kernel.org/joelfernandes/gus-vs-rcu)

[22] Filip Pizlo (WebKit). Locking in WebKit (2016) [https://webkit.org/blog/6161/locking-in-webkit/](https://webkit.org/blog/6161/locking-in-webkit/)

[23] Sam Gross (CPython). Issue #115103: Add delayed reclamation mechanism for free-threaded build (QSBR) (2024) [https://github.com/python/cpython/issues/115103](https://github.com/python/cpython/issues/115103)

[24] Kumar Aditya (CPython). Issue #157838: Memory held for too long by the BRC queue while the owning thread is detached (2026) [https://github.com/python/cpython/issues/157838](https://github.com/python/cpython/issues/157838)

[25] Xiaowei Lu et al. (Python Discourse). Py314t uses 2× memory (2026) [https://discuss.python.org/t/py314t-uses-2x-memory/108941](https://discuss.python.org/t/py314t-uses-2x-memory/108941)

[26] Tom Pytel (CPython). Issue #130794: Free-threading QSBR delayed free mem fails in high thread turnover environment (2025) [https://github.com/python/cpython/issues/130794](https://github.com/python/cpython/issues/130794)

[27] Tom Pytel (CPython). Issue #132519: Excessive QSBR memory usage when delay freeing large blocks (2025) [https://github.com/python/cpython/issues/132519](https://github.com/python/cpython/issues/132519)

[28] Sam Gross (CPython). Issue #144513: Improve critical sections and stop-the-world interoperability (2026) [https://github.com/python/cpython/issues/144513](https://github.com/python/cpython/issues/144513)

[29] Sam Gross (CPython). Issue #120858: `PyDict_Next` should not lock the dict (2024) [https://github.com/python/cpython/issues/120858](https://github.com/python/cpython/issues/120858)

[30] CPython Contributors. Issue #163204: Free-threading: releasing a reference while holding an object's critical section can expose half-updated state (2026) [https://github.com/python/cpython/issues/163204](https://github.com/python/cpython/issues/163204)

---

上一篇：[PY-13｜并发与并行｜GIL 演化、PEP 703 Free-Threading 与子解释器](./13-gil-free-threading-subinterp.md) · [目录](./README.md) · 下一篇：[PY-15｜并发与并行｜threading、multiprocessing、fork 死锁与共享内存 IPC](./15-threading-multiprocessing-fork.md)
