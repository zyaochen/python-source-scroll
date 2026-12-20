# PY-17｜内存与回收｜循环垃圾回收：从三代分代到增量 GC 与无 GIL 停顿

> **一句话**：CPython 循环 GC 在 3.14 到 3.15 经历了一次工程折返——Python 3.14.0–3.14.4 尝试用两代增量切片压低长尾停顿，却因负配额早退放大含外部大缓冲循环的 RSS，迫使 3.14.5 与 3.15.3 回退三代分代 `(2000, 10, 10)`；无 GIL 构建 `python3.15t` 则砍掉 `PyGC_Head` 与分代链表，转向两段 STW、mimalloc 全堆遍历与 256 槽软件预取。
>
> 🎯 **这篇文档解决什么问题**：讲清标准构建如何靠 16 B `PyGC_Head` 低位复用与 `O(1)` 额外空间引用减法破环并处理 PEP 442 复活，讲清三代 25% 护栏如何保住线性摊还却留住单次秒级停顿，还原 Python 3.14 增量切片算法及回退根因，拆解无 GIL 构建的双 STW、mimalloc 遍历与 20 万对象预取窗口，并给出三起公开事故复盘、可复算模型与 12 条 Runbook。
>
> 使用方式：适合排查线上服务周期性 P99 秒级毛刺、评估 3.14/3.15 升级与 `python3.15t` 停顿边界，以及为 C/Rust 扩展实现无泄漏 GC 协议的工程师。源码锚定 CPython 3.15.3（增量切片对照 `v3.14.0`/`v3.14.1`），公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

- **结论 1（引用减法与容器头零膨胀）**：CPython 3.15.3 默认循环 GC（`Python/gc.c`）只追踪容器，靠 16 B `PyGC_Head` 双指针低位复用在 `O(1)` 额外空间内完成引用减法与倒序回迁[[1]](https://github.com/python/cpython/blob/v3.15.3/Python/gc.c)[[2]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_gc.h)。LP64 下无 GIL 构建把 `PyObject` 扩至 32 B，但同步砍掉 16 B `PyGC_Head`，使追踪容器与含预头实例总头维持 32 B / 48 B，仅原子对象净增 16 B[[3]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_interp_structs.h)。
- **结论 2（25% 护栏保摊还，不保 P99）**：`gc_select_generation()` 要求 `long_lived_pending >= long_lived_total / 4` 才触发 Gen2 全扫[[1]](https://github.com/python/cpython/blob/v3.15.3/Python/gc.c)[[9]](https://mail.python.org/pipermail/python-dev/2008-June/080579.html)。10 万长至 1,000 万堆的累计访问量因此压低 13.5 倍（渐近 5.0 倍线性摊还），但单次全扫仍按 220 ns/对象停顿约 2.2 秒；Rippling 实测预热后 `gc.collect()` 加 `gc.freeze()` 可将 Gen2 均值从 2,191.2 ms 压至 440.3 ms（降 79.9%）[[26]](https://www.rippling.com/blog/the-garbage-collector-fights-back)。
- **结论 3（3.14 增量 GC 因负配额早退在 3.14.5 / 3.15 回退）**：Python 3.14.0–3.14.4 的两代增量 GC（`(2000, 10, 0)`）可将 1,000 万堆单次停顿压至 1.10–1.32 ms[[15]](https://github.com/python/cpython/issues/108362)[[16]](https://github.com/python/cpython/blob/v3.14.0/Python/gc.c)。但 3.14.1（`GH-140262` / 回移 PR `#140447`）加入 `work_to_do < 0` 早退后，`cpython#142001` 复现中的首次破环滞后从 3.14.0 的约 1,000 次迭代扩至 3.14.1+ 的约 4,600 次迭代，含大外部内存的循环在 `cpython#142516` 纯 Python 复现中达 5.42 GiB RSS[[19]](https://github.com/python/cpython/pull/140262)[[20]](https://github.com/python/cpython/issues/142516)。核心团队在 3.14.5（2026 年 5 月）与 3.15 回退三代分代（保留 `threshold0 = 2000`），并提出面向 3.16 的三代增量草案 PEP 848[[22]](https://discuss.python.org/t/reverting-the-incremental-gc-in-python-3-14-and-3-15/107014)[[24]](https://peps.python.org/pep-0848/)。
- **结论 4（无 GIL 靠双 STW 与 256 槽预取换并发安全）**：`Python/gc_free_threading.c` 废除分代链表，由 `mimalloc` 遍历全堆与遗弃段，并拆成两段 STW 把弱引用回调与 `tp_finalize` 放回并行世界防死锁；当 `long_lived_total > 200000` 时启用 256 槽 `PREFETCH_T1` 缓冲，大随机堆全扫提速 20%–40%[[4]](https://github.com/python/cpython/blob/v3.15.3/Python/gc_free_threading.c)[[6]](https://github.com/python/cpython/blob/v3.15.3/InternalDocs/garbage_collector.md)。
- **结论 5（扩展漏报 `tp_traverse` 制造永久盲区）**：C 堆类型（`PyType_FromSpec`）或 PyO3 Rust 结构体只要遗漏 `Py_TPFLAGS_HAVE_GC` 或某字段的 `tp_traverse`（如 `pydantic#5136`、`#13621`），残余 `gc_refs` 便永不归零，手动 `gc.collect()` 也无力回收[[8]](https://docs.python.org/3/c-api/gcsupport.html)[[28]](https://github.com/pydantic/pydantic/issues/5136)[[29]](https://github.com/pydantic/pydantic/issues/13621)。

![CPython 循环回收从三代走向增量试探与无锁重构](assets/17-cyclic-gc-incremental/fig-01.svg)

| 章节 | 回答的线上问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | 引用计数为何漏环，GC 怎样零额外堆空间破环 | `PyGC_Head` 复用、引用减法、倒序回迁、PEP 442 六步 | `gc.is_tracked()`、`gc.get_referents()` |
| 第 2 章 | 为何大堆总在 Gen2 抖动，3.14 增量又为何回退 | `(2000, 10, 10)` 与 25% 护栏、`gc.freeze()`、负配额早退 | `gc.callbacks`、`gc.get_stats()` |
| 第 3 章 | `python3.15t` 无分代链表怎样回收，STW 停多久 | `mimalloc` 全堆遍历、双 STW、`ob_tid` 复用、256 槽预取 | `gc.set_debug(gc.DEBUG_STATS)`、`perf` |
| 第 4 章 | 四种 GC 形态与扩展协议如何选型守底线 | 四形态停顿/RSS 矩阵、`tp_traverse`/`tp_clear` 契约 | `calc/17.py`、`WeakValueDictionary` |
| 第 5 章 | 生产团队在停顿、3.14 升级与 Rust 扩展踩过何坑 | Rippling、3.14 增量回退、Pydantic `tp_traverse` | `memray`、`/proc/self/smaps_rollup` |
| 第 6 章 | 上线前与故障时怎样守住延迟与内存预算 | 12 条观测、冻结、版本红线与泄漏巡检检查项 | `gc.get_freeze_count()`、Tachyon |

---

## 第 1 章 · 引用减法试探与对象头位复用：循环回收的底层机理

### 1.1 为什么引用计数挡不住环，以及 `Py_TPFLAGS_HAVE_GC` 追踪边界

如 [PY-16](./16-refcount-immortal-weakref.md) 所述，CPython 回收绝大多数短命对象依靠即时引用计数：`ob_refcnt` 归零即同步调用 `tp_dealloc`。一旦容器对象间形成闭合强引用图，即便所有外部栈帧与全局变量均已撤除引用，环内各节点 `ob_refcnt` 仍至少为 1，引用计数永不触发释放[[6]](https://github.com/python/cpython/blob/v3.15.3/InternalDocs/garbage_collector.md)。常见隐蔽闭环包括：捕获异常存入局部变量构成的 `exc -> __traceback__ -> tb_frame -> exc`（见 [PY-11](./11-contextvars-hamt-exceptions.md)）、函数 `__globals__` 与模块 `__dict__` 互指、类方法描述符与闭包 `cell` 自环，以及异步客户端的 `Response -> BoundAsyncStream -> Response`[[20]](https://github.com/python/cpython/issues/142516)。

循环 GC 仅追踪 `tp_flags` 置位 `Py_TPFLAGS_HAVE_GC` 且实现 `tp_traverse` 的容器类型，原子对象（`int`/`float`/`str`/`bytes`）从不入链[[8]](https://docs.python.org/3/c-api/gcsupport.html)。其中 `tuple` 与 `dict` 的追踪策略在 3.14 后显著分化：

- **`tuple` 保持延迟取消追踪**：空元组不追踪；非空元组创建时先入链，挺过任意一代 GC 时由 `untrack_tuples()` 检查其元素，若全部未被追踪则摘除链表（嵌套元组可能经历多轮才逐层摘除）[[1]](https://github.com/python/cpython/blob/v3.15.3/Python/gc.c)[[6]](https://github.com/python/cpython/blob/v3.15.3/InternalDocs/garbage_collector.md)。
- **`dict` 自 Python 3.14 起改为恒定追踪（`GH-127010`）**：3.13 及以前曾对空字典和纯原子值字典延迟追踪，每次写入均要经 `MAINTAIN_TRACKING` 判分支并在 Gen2 调 `_PyDict_MaybeUntrack`。自 3.11 实例属性迁入内联值数组后独立 `__dict__` 大减，Mark Shannon 在 `GH-127010` 移除了字典延迟追踪；在 3.14 与 3.15.3 中，所有 `dict` 从创建即被追踪且永不取消追踪（`gc.is_tracked({})` 恒为 `True`）[[13]](https://github.com/python/cpython/issues/127010)。

### 1.2 `PyGC_Head` 与无 GIL `ob_gc_bits` 布局对比

标准构建（`!Py_GIL_DISABLED`）在每个 GC 容器的 `PyObject` 之前前置 16 B 的 `PyGC_Head`，通过 `_Py_AS_GC(op)` 回退指针定位链表头[[2]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_gc.h)[[3]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_interp_structs.h)：

```c
// Include/internal/pycore_interp_structs.h (CPython 3.15.3, LP64)
typedef struct {
    // 下一节点指针；0 表示未追踪；回收期 bit 0 复用为 NEXT_MASK_UNREACHABLE (1)
    _Py_ALIGNED_DEF(_PyObject_MIN_ALIGNMENT, uintptr_t) _gc_next;
    // 上一节点指针；bit 0: _PyGC_PREV_MASK_FINALIZED (1)
    // bit 1: _PyGC_PREV_MASK_COLLECTING (2)；试探期高 62 位存 gc_refs (左移 2)
    uintptr_t _gc_prev;
} PyGC_Head;  // 16 B
```

因 64 位对象至少 8 字节对齐，指针低 3 位恒为零，CPython 得以在 `_gc_prev` 低 2 位与 `_gc_next` 低 1 位折入状态标志，并在试探期直接把 `_gc_prev` 高 62 位借作 `gc_refs` 计数器（双链表暂退化为单链表，扫完后顺手复原）[[1]](https://github.com/python/cpython/blob/v3.15.3/Python/gc.c)。对照 `Include/internal/pycore_object.h` 的 `_PyType_PreHeaderSize()` 可得精确字节布局：

```c
// Include/internal/pycore_object.h (CPython 3.15.3)
static inline size_t
_PyType_PreHeaderSize(PyTypeObject *tp)
{
    return (
#ifndef Py_GIL_DISABLED
        (size_t)_PyType_IS_GC(tp) * sizeof(PyGC_Head) +
#endif
        (size_t)_PyType_HasFeature(tp, Py_TPFLAGS_PREHEADER) * 2 * sizeof(PyObject *)
    );
}
```

![无 GIL 砍掉 PyGC_Head 抵消了容器头扩张](assets/17-cyclic-gc-incremental/fig-02.svg)

| 对象类别（LP64，`calc/17.py`） | 标准构建 `!Py_GIL_DISABLED` | 无 GIL 构建 `Py_GIL_DISABLED` | 头部差额 |
|---|---|---|---|
| 原子非 GC 对象（`int`/`float`/`str`） | 16 B（`PyObject`） | 32 B（无锁 `PyObject`） | +16 B（+100.0%） |
| 无预头 GC 容器（`list`/`dict`/`tuple`） | 32 B（16 B GC + 16 B 头） | 32 B（0 B GC + 32 B 头） | 0 B |
| 含预头类实例（`Py_TPFLAGS_PREHEADER`） | 48 B（16 B GC + 16 B 预头 + 16 B 头） | 48 B（0 B GC + 16 B 预头 + 32 B 头） | 0 B |

标准构建下 1,000 万个追踪容器单 `PyGC_Head` 即占 152.59 MiB；而 `Py_GIL_DISABLED` 删除 `PyGC_Head`，把 7 个 GC 状态位（`_PyGC_BITS_TRACKED`、`_PyGC_BITS_FINALIZED`、`_PyGC_BITS_UNREACHABLE`、`_PyGC_BITS_FROZEN`、`_PyGC_BITS_SHARED`、`_PyGC_BITS_ALIVE`、`_PyGC_BITS_DEFERRED`）压入 32 B `PyObject` 的 1 字节 `ob_gc_bits`[[2]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_gc.h)。因此 `python3.15t` 的容器头部零膨胀，额外内存开销主要来自原子对象扩张与分配器页留存。

### 1.3 `deduce_unreachable` 四步算法与倒序回迁优化

受限于庞大的 C API 生态，CPython 标准构建无法维护覆盖全部 C 栈帧和扩展静态变量的精确根表，遂采用反向的引用减法试探（`Python/gc.c` `deduce_unreachable()`），全程仅需 `O(1)` 额外栈空间、无递归[[1]](https://github.com/python/cpython/blob/v3.15.3/Python/gc.c)[[6]](https://github.com/python/cpython/blob/v3.15.3/InternalDocs/garbage_collector.md)：

1. **建立副本（`update_refs`）**：扫描候选链表 `base`。遇永生对象（`_Py_IsImmortal`）直接摘链；其余对象保留 `FINALIZED` 位、置位 `PREV_MASK_COLLECTING` 并将 `ob_refcnt` 拷贝至 `gc_refs`。调试构建遇 `gc_refs == 0` 立即断言失败，通常暴露 `tp_dealloc` 漏先调 `PyObject_GC_UnTrack()` 的双重释放隐患。
2. **扣除内部边（`subtract_refs`）**：对 `base` 每个容器调用 `tp_traverse(op, visit_decref, op)`，对同属本轮候选集（置位 `PREV_MASK_COLLECTING`）的目标执行 `gc_refs -= 1`；对延迟引用计数栈槽，`_PyGC_VisitStackRef` 在 `visit_decref` 时跳过扣减以防负溢出。结束后凡 `gc_refs > 0` 必有外部直接引用而存活；`gc_refs == 0` 者为待定节点。
3. **分离不可达与 BFS 回迁（`move_unreachable`）**：单趟扫描 `young`，同时用 `prev` 指针复原双链表结构：

```c
// Python/gc.c:594-645 节选 (CPython 3.15.3)
while (gc != young) {
    if (gc_get_refs(gc)) {
        PyObject *op = FROM_GC(gc);
        (void)Py_TYPE(op)->tp_traverse(op, visit_reachable, (void *)young);
        _PyGCHead_SET_PREV(gc, prev);
        gc_clear_collecting(gc);
        prev = gc;
    } else {
        prev->_gc_next = gc->_gc_next;
        PyGC_Head *last = GC_PREV(unreachable);
        last->_gc_next = (NEXT_MASK_UNREACHABLE | (uintptr_t)gc);
        _PyGCHead_SET_PREV(gc, last);
        gc->_gc_next = (NEXT_MASK_UNREACHABLE | (uintptr_t)unreachable);
        unreachable->_gc_prev = (uintptr_t)gc;
    }
    gc = (PyGC_Head *)prev->_gc_next;
}
```

`visit_reachable` 遇到 `young` 右侧的 0 值节点只需置 `gc_refs = 1`；遇到已移入 `unreachable`（命中 `NEXT_MASK_UNREACHABLE`）的节点则将其摘回追加到 `young` 尾部并置 1，使主循环以广度优先继续展开。选择搬运"不可达节点"而非"可达节点"暗含精妙的链表自稳定优化：若 C 指向 B、B 指向 A 且按 `[A, B, C]` 入链，首轮 A、B 被先移出再搬回尾部，链表永久翻转为拓扑序 `[C, B, A]`，此后无数轮老年代扫描先遇 C 再遇 B，全程零次搬迁[[1]](https://github.com/python/cpython/blob/v3.15.3/Python/gc.c)[[6]](https://github.com/python/cpython/blob/v3.15.3/InternalDocs/garbage_collector.md)。

### 1.4 不可达对象的六步安全销毁与 PEP 442 复活复检

因 `__del__` 终结器与弱引用回调可执行任意 Python 代码甚至让对象复活，`gc_collect_main()` 严格按六步销毁[[1]](https://github.com/python/cpython/blob/v3.15.3/Python/gc.c)[[11]](https://peps.python.org/pep-0442/)：

![引用减法与 PEP 442 四步剥离并破除不可达环](assets/17-cyclic-gc-incremental/fig-03.svg)

1. **剥离旧式 `tp_del`（`move_legacy_finalizers`）**：把仍使用 3.4 以前 `tp_del` 槽位的 C 扩展对象及其可达子图移出，收尾转存 `gc.garbage`（Python `__del__` 自 PEP 442 走 `tp_finalize`，不入 `gc.garbage`）。
2. **触发外部可达弱引用回调（`handle_weakref_callbacks`）**：对带回调弱引用先 `_PyWeakref_ClearRef` 置空，若弱引用自身也在 `unreachable` 中则跳过回调，仅对外部存活弱引用执行 `callback(wr)`。
3. **执行 `tp_finalize`（`finalize_garbage`）**：对未置位 `_PyGC_PREV_MASK_FINALIZED` 的对象置位该标志、临时 `Py_INCREF` 保活并调用终结器，保证纵使复活再死，`__del__` 至多执行一次[[11]](https://peps.python.org/pep-0442/)。
4. **复活复检（`handle_resurrected_objects`）**：清除 `PREV_MASK_COLLECTING` 后重跑 `deduce_unreachable()`，将被终结器重新挂回全局的复活对象及其闭包迁回老年代 `old`，其余进 `final_unreachable`。
5. **延迟清理剩余弱引用（`clear_weakrefs`）**：清理无回调弱引用与环内弱引用。依据 `GH-135552` 修复，因类 `tp_subclasses` 靠无回调弱引用维护，若在 `__del__` 前提前清零会导致 `PyType_Modified` 漏失效子类缓存并崩溃，故 3.14/3.15 刻意延后至终结器与复活复检之后执行[[12]](https://github.com/python/cpython/issues/135552)。
6. **破环销毁（`delete_garbage`）**：逐个调用 `tp_clear` 断开容器成员引用，使环内 `ob_refcnt` 级联归零交回常规释放链（开启 `DEBUG_SAVEALL` 时改为写入 `gc.garbage`）。

---

## 第 2 章 · 从经典三代到 3.14 增量试探、3.14.5 回退与 PEP 848 演进

### 2.1 三代分代、`GC_GENERATION_INIT` 与 25% 满代护栏

CPython 3.15.3 标准构建在 `Include/internal/pycore_interp_structs.h` 维持 `NUM_GENERATIONS = 3` 三条代链表外加一条不扫描的永久代 `permanent_generation`[[3]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_interp_structs.h)：

```c
// Include/internal/pycore_interp_structs.h (CPython 3.15.3, !Py_GIL_DISABLED)
#define NUM_GENERATIONS 3
#define GC_GENERATION_INIT \
    .generations = { \
        { .threshold = 2000, }, \
        { .threshold = 10, }, \
        { .threshold = 10, }, \
    }, \
    .heap_size = 0,
```

相比 3.13 及更早版本的 `(700, 10, 10)`，3.14 将幼年代阈值抬高至 2,000，且在 3.14.5 与 3.15.3 回退后予以保留[[6]](https://github.com/python/cpython/blob/v3.15.3/InternalDocs/garbage_collector.md)。每次容器分配递增 `generations[0].count`、常规释放递减该值；当净新增跨过 2,000 时，`_PyObject_GC_Link()` 通过 `_Py_ScheduleGC()` 置位 `eval_breaker` 的 `_PY_GC_SCHEDULED_BIT`，待字节码安全点进入 `_Py_RunGC()` 防止半初始化重入[[1]](https://github.com/python/cpython/blob/v3.15.3/Python/gc.c)。`gc_select_generation()` 从 Gen2 向 Gen0 逆序检查 `count > threshold`，选中 `g` 时合并 `0..g-1` 一同扫描、存活者晋升 `g + 1`；Gen2 结束时调用 `Python/gc_gil.c` 中的 `_PyGC_ClearAllFreeLists()` 清空各内置类型空闲链表以便 Arena 归还 OS[[5]](https://github.com/python/cpython/blob/v3.15.3/Python/gc_gil.c)。

![三代晋升靠 25% 满代门槛避免全堆二次方退化](assets/17-cyclic-gc-incremental/fig-04.svg)

若仅按固定计数触发 Gen2，连续构建含 $`N`$ 个长寿命容器的堆会每新增常数个对象就全扫老年代，总耗时退化为 $`O(N^2)`$（`bpo-4074`）[[10]](https://bugs.python.org/issue4074)。Martin von Löwis 于 2008 年提出动态比例护栏，现位于 `Python/gc.c:1400`[[1]](https://github.com/python/cpython/blob/v3.15.3/Python/gc.c)[[9]](https://mail.python.org/pipermail/python-dev/2008-June/080579.html)：

```c
// Python/gc.c:1400-1405 (CPython 3.15.3)
if (i == NUM_GENERATIONS - 1
    && gcstate->long_lived_pending < gcstate->long_lived_total / 4)
{
    continue;
}
```

仅当 Gen1 晋升增量 `long_lived_pending` 达到上次全扫存活总数 `long_lived_total` 的 25% 时才放行 Gen2，令相邻全扫间堆规模呈 1.25 倍等比增长，总访问量收敛至线性摊还：

$$
V_{\text{total}}(N) \approx N \sum_{k=0}^{\infty} \left(\frac{1}{1.25}\right)^k = 5.0\,N
$$

用 `calc/17.py` 复算堆从 10 万长至 1,000 万追踪容器的扫描总量与单次停顿：

| 构建策略或堆规模（`calc/17.py`） | Gen2 全扫次数 | 累计访问对象数 | 相对 3.13 无护栏 | 单次全扫估算耗时（220 ns/对象） |
|---|---|---|---|---|
| 无 25% 护栏，7 万步长（3.13 基线） | 141 次 | 714.87 M | 1.0x（二次方退化） | 末次 2,200.0 ms |
| 无 25% 护栏，20 万步长（3.15 基线） | 49 次 | 249.90 M | 2.9x（仍二次方） | 末次 2,200.0 ms |
| 启用 25% 护栏（3.15.3 默认） | 21 次 | 52.87 M（5.29x $`N`$） | 13.5x 减负（线性） | 末次 2,200.0 ms |
| 不同活跃 Gen2 规模单次全扫 | 10 万 / 100 万 / 400 万 | 1,000 万 / 5,000 万 | 与堆大小严格线性 | 22.0 / 220.0 / 880.0 / 2,200.0 / 11,000.0 ms |

25% 护栏救活了批处理吞吐，却未缩小单次全扫停顿：Daniel Lemire 在 2026 年 2 月实测驻留 5,000 万节点链表程序时，在 Python 3.12（Linux Ice Lake）测得 2,200 ms 停顿，在 Python 3.14（Apple M4）亦测得 320 ms 停顿[[27]](https://lemire.me/blog/2026/02/15/how-bad-can-python-stop-the-world-pauses-get/)。

### 2.2 `gc.freeze()` 永久代隔离与 3.15.3 观测增强

对启动期加载且永不释放的静态对象图（路由表、ORM 元数据、词典），`gc.freeze()` 会把 Gen0/Gen1/Gen2 全部并入 `permanent_generation` 并清零各代计数，此后自动与手动回收均跳过它们，既削减扫描基数，也避免 `fork` 子进程在全扫改写 `_gc_prev` 时触发 Copy-on-Write 内存膨胀（见 [PY-16](./16-refcount-immortal-weakref.md)）[[7]](https://docs.python.org/3/library/gc.html)。调用前宜先执行 `gc.collect()` 避免把启动垃圾一并冻结，需要时可用 `gc.unfreeze()` 迁回 Gen2。

同时，CPython 3.15.3 保留了 3.14/3.15 新增的观测基础设施：`gc.callbacks` 的 `info` 字典原生附带 `candidates`（候选容器数）与 `duration`（单调时钟秒数）；`struct gc_stats` 通过带顺序锁 `update_seq` 的环形缓冲（`young` 11 槽、`old[2]` 各 3 槽）与 `gcstate->frame` 供 Python 3.15 Tachyon 进程外剖析器零侵入归因 GC 暂停（见 [PY-22](./22-monitoring-tachyon-debugging.md)）[[1]](https://github.com/python/cpython/blob/v3.15.3/Python/gc.c)[[3]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_interp_structs.h)。

### 2.3 Python 3.14.0–3.14.4 增量 GC 切片源码剖析

2022 年底 Pablo Galindo Salgado 在 `cpython#100403` 指出，引用计数已回收绝大多数短命对象，剩余进入 GC 的对象存活率远高于纯追踪式语言，三代重复扫描回报偏低[[14]](https://github.com/python/cpython/issues/100403)。Mark Shannon 据此在 `cpython#108362` 设计增量循环 GC 并随 Python 3.14.0 上线[[15]](https://github.com/python/cpython/issues/108362)[[17]](https://docs.python.org/3/whatsnew/3.14.html)。核对 `v3.14.0/Python/gc.c`，其核心为四项机制[[16]](https://github.com/python/cpython/blob/v3.14.0/Python/gc.c)：

1. **两代 + 双老区空间**：取消 Gen2，改用 `young` 与 `old[2]`（默认阈值 `(2000, 10, 0)`，`work_to_do = -5000`），靠 `_PyGC_NEXT_MASK_OLD_SPACE_1` 区分已扫空间 `visited` 与待扫空间 `not_visited`。
2. **两阶段状态机**：大周期伊始执行 `GC_PHASE_MARK`（`mark_at_start()`），从全局字典与活动线程栈将直接可达老对象移入 `visited` 并从 `work_to_do` 扣除 `objects_marked`，随后进入 `GC_PHASE_COLLECT`。
3. **增量切片配额（`assess_work_to_do`）**：每次 `young` 达阈值时按堆规模与新增对象计算本轮切片上限：

```c
// Python/gc.c (CPython v3.14.0 增量切片配额)
#define SCAN_RATE_DIVISOR 10
static intptr_t
assess_work_to_do(GCState *gcstate)
{
    intptr_t scale_factor = gcstate->old[0].threshold;  // 默认 10
    if (scale_factor < 2) scale_factor = 2;
    intptr_t new_objects = gcstate->young.count;        // 约 2000
    intptr_t max_heap_fraction = new_objects * 3 / 2;   // v3.14.1+ 调为 new_objects * 2
    intptr_t heap_fraction = gcstate->heap_size / SCAN_RATE_DIVISOR / scale_factor;
    if (heap_fraction > max_heap_fraction) heap_fraction = max_heap_fraction;
    gcstate->young.count = 0;
    return new_objects + heap_fraction;
}
```

4. **局部闭环切片与翻转**：把 `young` 与从 `not_visited` 抽取并经 `expand_region_transitively_reachable()` 补全闭包的切片并入临时链表做局部回收，存活者归入 `visited`；待 `not_visited` 抽空时经 `completed_scavenge()` 翻转两空间角色并重回 `GC_PHASE_MARK`[[16]](https://github.com/python/cpython/blob/v3.14.0/Python/gc.c)。

按 `calc/17.py` 对 1,000 万堆（`new_objects = 2,000`）测算：名义 1% 切片 100,000 个对象受上限截断为 3,000（3.14.0）或 4,000（3.14.1+）个老对象，加上 `young` 单次仅扫 5,000–6,000 个对象，按 220 ns/对象单次停顿仅 1.10–1.32 ms，较 2,200 ms 全扫降三个数量级。

### 2.4 为什么 3.14.5 与 3.15 紧急回退：负配额早退与 3.16 PEP 848 路线

停顿压缩的代价很快在生产容器中反噬：对象一旦逃逸进 `not_visited`，在 1,000 万堆上需等 2,500–3,334 轮增量才被扫到；更具杀伤力的是 Python 3.14.1 为修 `GH-139951` 性能回归经回移 PR `#140447` 合入的 `GH-140262` 早退守卫[[19]](https://github.com/python/cpython/pull/140262)：

![3.14 增量 GC 切片压缩停顿却因负配额放大 RSS](assets/17-cyclic-gc-incremental/fig-05.svg)

```c
// Python/gc.c (CPython v3.14.1+ 增量早退路径)
gcstate->work_to_do += assess_work_to_do(gcstate);
if (gcstate->work_to_do < 0) return;
```

当 `GC_PHASE_MARK` 标记大量根可达对象将 `work_to_do` 扣成深负值后，连续多轮 `young` 达阈值都会直接早退，使 `cpython#142001` 复现中的首次破环滞后从 3.14.0 的约 1,000 次循环迭代拉长至 3.14.1+ 的约 4,600 次迭代[[21]](https://github.com/python/cpython/pull/142001)。由于 GC 不计外部 C 字节，含 800 KiB `ssl.SSLContext` 或 512 KiB `bytes` 缓冲的小循环在生产堆出数 GiB RSS（`cpython#142516` 纯 Python 复现达 5.42 GiB）[[20]](https://github.com/python/cpython/issues/142516)。

2026 年 4 月 16 日，发布经理 Hugo van Kemenade 在 Discourse `#107014` 公布核心团队与指导委员会决议：在提前发布的 Python 3.14.5（2026 年 5 月 10 日）与 Python 3.15 中彻底回退增量 GC，经 `gh-148726` 恢复三代分代并拒绝保留双 GC 启动开关[[17]](https://docs.python.org/3/whatsnew/3.14.html)[[18]](https://docs.python.org/3/whatsnew/3.15.html)[[22]](https://discuss.python.org/t/reverting-the-incremental-gc-in-python-3-14-and-3-15/107014)[[23]](https://github.com/python/cpython/issues/148726)。作为后续演进，Mark Shannon 于 2026 年 9 月 16 日提出面向 Python 3.16 的草案 PEP 848（Generational Incremental Garbage Collection）：恢复三代结构并交替执行"幼年代回收"与"老年代增量切片"，将小应用额外内存上限默认封顶在 24 MiB，宣称可获最高百倍停顿缩减与 3%–5% `pyperformance` 提速，并保留回退传统三代的选项[[24]](https://peps.python.org/pep-0848/)。

---

## 第 3 章 · 无 GIL 构建的循环回收：mimalloc 堆遍历、双 STW 与软件预取

### 3.1 为什么 `Py_GIL_DISABLED` 放弃 `PyGC_Head` 与分代链表

在无 GIL 构建（PEP 703）下，多线程并发创建销毁容器若共享全局分代双链表，锁争用将直接击穿多核扩展性[[25]](https://peps.python.org/pep-0703/)。CPython 3.15.3 的 `Python/gc_free_threading.c` 彻底取消 `PyGC_Head` 与分代链表，转而直接依赖嵌入的 `mimalloc` 分配器发现 GC 对象[[4]](https://github.com/python/cpython/blob/v3.15.3/Python/gc_free_threading.c)[[6]](https://github.com/python/cpython/blob/v3.15.3/InternalDocs/garbage_collector.md)。每个工作线程拥有专属堆数组 `m->heaps[]`，其中 GC 容器按是否含预头隔离分配在 `_Py_MIMALLOC_HEAP_GC` 与 `_Py_MIMALLOC_HEAP_GC_PRE`（详见 [PY-18](./18-pymalloc-mimalloc-arenas.md)）。

触发回收进入 `gc_visit_heaps()` 时，GC 线程在全局暂停下依次扫描：（1）所有活跃线程的上述两个 GC 专用堆（`mi_heap_visit_blocks`）；（2）已退出线程移交给解释器 `mi_subproc_t` 的遗弃段（`mi_abandoned_visit_blocks`），确保跨线程转交的循环无漏网之鱼[[4]](https://github.com/python/cpython/blob/v3.15.3/Python/gc_free_threading.c)。由于 `mimalloc` 按块大小分桶而非按年龄分代，无 GIL GC 当前为非分代全堆回收。

### 3.2 `gc_collect_internal()` 两段 Stop-The-World 时序与字段复用

若将 `__del__` 终结器与弱引用回调放在 Stop-The-World 内部执行，终结器申请任意被暂停线程持有的用户锁就会引发整进程死锁。因此 `gc_collect_internal()` 将一次回收精准拆为两段 STW 与两段并行窗口[[4]](https://github.com/python/cpython/blob/v3.15.3/Python/gc_free_threading.c)[[6]](https://github.com/python/cpython/blob/v3.15.3/InternalDocs/garbage_collector.md)：

![无 GIL 两段 STW 把终结器放回并行世界防死锁](assets/17-cyclic-gc-incremental/fig-06.svg)

- **STW #1（归并与不可达推导）**：调用 `_PyEval_StopTheWorld()` 暂停全部工作线程。先合并每线程类型计数、BRC 延迟合并队列（`merge_queued_objects`），推进 QSBR 写序号（`_Py_qsbr_advance`）并执行延迟释放（见 [PY-14](./14-brc-qsbr-critical-sections.md)）。若未启用 `gc.freeze()`，先运行 `gc_mark_alive_from_roots()` 给根可达对象置 `_PyGC_BITS_ALIVE`。随后 `deduce_unreachable_heap()` 跳过已标活与冻结对象，暂时复用 8 字节 `ob_tid` 充当 `gc_refs` 扣减内部边，扫描各线程栈帧补加延迟栈引用（遇 `GH-129236` 空栈帧则保守跳过延迟对象），经 `mark_heap_visitor` 传递清除可达对象的 `UNREACHABLE` 位；`scan_heap_visitor` 中对存活对象调 `gc_restore_tid()` 从所属 `mi_segment_t->thread_id` 恢复线程 ID（遗弃段转为合并态），对不可达对象关闭延迟计数、加 1 保活并以 `ob_tid` 串成单向工作链表，最后调用 `find_weakref_callbacks()` 并 `_PyEval_StartTheWorld()` 恢复并发。
- **并行窗口 #1（安全回调与终结）**：在并行世界释放归并期零计数非 GC 对象，依次运行 `call_weakref_callbacks()` 与 `finalize_garbage()`，避免终结器申请被 STW 暂停线程所持有的锁而引发死锁（同线程锁重入仍需按 PY-16 规避）。
- **STW #2（复活复检与清理）**：第二次 `_PyEval_StopTheWorld()`。因 `ob_tid` 正被工作链表占用，`handle_resurrected_objects()` 转而复用 4 字节 `ob_ref_local` 重算差值（扣除保活的 1 个引用，超 `INT32_MAX` 则永生化），剥离复活者；随后清空全线程 freelist（`_PyGC_ClearAllFreeLists`）、调用 `clear_weakrefs()`、更新 `long_lived_total`，最后第二次恢复世界。
- **并行窗口 #2（破环销毁）**：恢复并行后调用 `delete_garbage()` 执行 `tp_clear` 并归还工作链表强引用，再处理遗留 `tp_del` 进 `gc.garbage`。

由于遗弃段被接管或合并后 `gc_restore_tid()` 可能赋予对象不同于 GC 前的新 `ob_tid`，底层 C 扩展不可假设 `ob_tid` 跨 GC 保持不变[[4]](https://github.com/python/cpython/blob/v3.15.3/Python/gc_free_threading.c)[[6]](https://github.com/python/cpython/blob/v3.15.3/InternalDocs/garbage_collector.md)。

### 3.3 `gc_mark_alive_from_roots` 与 256 槽软件预取 FIFO

为避免在 STW #1 对占绝对多数的活跃对象重复执行引用减法与 `ob_tid` 改写再恢复，无 GIL GC 默认启用 `GC_ENABLE_MARK_ALIVE = 1` 与 `GC_ENABLE_PREFETCH_INSTRUCTIONS = 1`[[4]](https://github.com/python/cpython/blob/v3.15.3/Python/gc_free_threading.c)。`gc_mark_alive_from_roots()` 从 `sysdict`、`builtins`、内建/静态类型字典与全部线程栈出发标活可达子图并顺手取消纯原子 `tuple` 追踪；唯独在进程调用过 `gc.freeze()`（`freeze_active == 1`）时跳过该阶段，以免反复写脏冻结对象的 `ob_gc_bits` 破坏 `fork` 后的 Copy-on-Write 页共享。

当活跃堆超出 CPU L2 缓存时，随机跳转的 `tp_traverse` 频繁撞击主存延迟。`Python/gc_free_threading.c` 为此内置了不解引用指针的环形软件预取队列：

```c
// Python/gc_free_threading.c:515-577, 1399 (CPython 3.15.3)
#define BUFFER_SIZE 256   // 256 指针 = 2.0 KiB 环形 FIFO
#define BUFFER_HI   16    // 补水高水位
#define BUFFER_LO   8     // 触发补水低水位
#define prefetch(ptr) PREFETCH_T1(ptr)  // __builtin_prefetch(ptr, 0, 2)
mark_args.use_prefetch = interp->gc.long_lived_total > 200000;
```

按 `calc/17.py` 核对硬件尺度：无 GIL 最小对象为 32 B，4 MiB L2 缓存最多容纳 131,072 个对象；当 `long_lived_total > 200000`（最小工作集 6.10 MiB）时对象图必溢入 L3/主存。此时 `gc_propagate_alive_prefetch()` 入队即发 `PREFETCH_T1` 而不解引用，长 `list`/`tuple` 封装为 `gc_span_t` 分批补水（水位跌破 `BUFFER_LO = 8` 时补至 `BUFFER_HI = 16`）。官方在 Apple M3 Pro 与 AMD Ryzen 5 7600X 实测预取窗口中位数 14.0（均值 52.1），随机大堆完整 GC 提速 20%–40%（600 ms 的 STW #1 压至 360–480 ms）[[6]](https://github.com/python/cpython/blob/v3.15.3/InternalDocs/garbage_collector.md)。

### 3.4 线程本地分配缓冲与触发滞后边界

为消除每次分配的全局原子争用，`Python/gc_free_threading.c` 为每线程设本地计数器 `tstate->gc.alloc_count`（阈值 `LOCAL_ALLOC_COUNT_THRESHOLD = 512`），满 512 次才原子刷入全局 `young.count` 并检查 `gc_should_collect()`（须同时满足 `count > young.threshold` 且 `old[0].threshold == 0` 或 `count >= long_lived_total / 4`）[[4]](https://github.com/python/cpython/blob/v3.15.3/Python/gc_free_threading.c)。按 `calc/17.py` 估算，16 线程最多有 8,176 个、32 线程最多有 16,352 个净分配滞留在各线程本地尚未刷入全局；当 `long_lived_total` 达 400 万时，25% 门控意味着需净增 100 万容器才触发下一次全堆双 STW，因此 `python3.15t` 服务不可仅凭 `gc.get_count()` 估算外部大载荷循环的回收时效。

---

## 第 4 章 · 四种 GC 形态横向对比、成本模型与工程选型

### 4.1 四种 CPython 循环 GC 形态定量对照

![四种 CPython 循环 GC 形态在停顿与内存上的取舍](assets/17-cyclic-gc-incremental/fig-07.svg)

| 对比维度 | 3.13 经典三代 | 3.14.0–3.14.4 增量（已回退） | 3.15.3 标准三代（默认） | 3.15.3t 无锁全堆 |
|---|---|---|---|---|
| 核心实现 | `Python/gc.c` | `v3.14.0/Python/gc.c` | `Python/gc.c` + `gc_gil.c` | `Python/gc_free_threading.c` |
| 分代与阈值 | 3 代 `(700, 10, 10)` | 2 代 `(2000, 10, 0)` | 3 代 `(2000, 10, 10)` | 无分代（2000 + 25%） |
| 字典追踪 | 懒追踪 + Gen2 裁剪 | 恒追踪（`GH-127010`） | 恒追踪（`GH-127010`） | 恒追踪（`GH-127010`） |
| 1,000 万堆停顿 | Gen2 全扫 ~2,200 ms | 单轮切片 ~1.10–1.32 ms | Gen2 全扫 ~2,200 ms | 双 STW 全堆（>20 万开预取） |
| 大外部载荷 RSS 风险 | 低（满代及时清） | 高（3.14.1+ 滞后 ~4,600 次迭代） | 低（满代及时清 + 清 freelist） | 中（25% 门控 + 512 缓冲） |
| 选型建议 | 升 3.15.3 或配 `gc.freeze()` | 尽快升 3.14.5+ / 3.15.3 | 生产默认基线，大堆加冻结 | 仅多核共享堆，控容器基数 |

停留在 Python 3.14.0–3.14.4 属于最不利生态位：既背负已被官方撤回的 `cpython#142516` 积压风险，又错失后续修复；升至 3.14.5+ 或 3.15.3 既恢复稳态 RSS，又保留 `threshold0 = 2000` 与 Tachyon / `gc.callbacks` 新能力[[17]](https://docs.python.org/3/whatsnew/3.14.html)[[18]](https://docs.python.org/3/whatsnew/3.15.html)。

### 4.2 C/Rust 扩展 GC 协议契约与零泄漏规范

引用减法依赖全部参与环的容器如实汇报其持有的 `PyObject*` 边[[8]](https://docs.python.org/3/c-api/gcsupport.html)，原生扩展需恪守四条契约：

1. **堆类型设 `Py_TPFLAGS_HAVE_GC` 并访问自身类型**：`PyType_FromSpec()` 动态堆类型的实例借 `ob_type` 强引用类型，类型借 `ht_module` 关联模块；漏设标志或漏 `Py_VISIT(Py_TYPE(self))` 会导致类型与实例在退出时全部泄漏（`cpython#87138`）[[30]](https://github.com/python/cpython/issues/87138)。
2. **`tp_traverse` 完备幂等**：对每个强引用字段调用 `Py_VISIT(field)`，不遗漏嵌套向量/哈希表，且不在遍历期改图或回调 Python；PyO3 对应实现 `__traverse__`。
3. **可变容器配 `tp_clear`，不可变容器可省略**：`tp_clear` 用 `Py_CLEAR(field)` 先置 `NULL` 再减计数防重入悬空指针；语义不可变的扩展结构体只需完整实现 `tp_traverse`，由环上其他 Python 可变对象执行 `tp_clear` 破环[[28]](https://github.com/pydantic/pydantic/issues/5136)。
4. **分配与析构严格配对**：构造完所有字段再 `PyObject_GC_Track()`；`tp_dealloc` 首行即 `PyObject_GC_UnTrack(self)` 再 `Py_CLEAR` 成员，防止析构回调期被 GC 撞见零计数半销毁对象。

### 4.3 线上循环 GC 治理决策树与跨语言参照

![线上循环 GC 治理先测停顿与泄漏源再选处置动作](assets/17-cyclic-gc-incremental/fig-08.svg)

四条落地路径：（1）周期性 P99 停顿且 Gen2 候选多为静态启动对象 → 预热后 `gc.collect()` + `gc.freeze()`[[26]](https://www.rippling.com/blog/the-garbage-collector-fights-back)；（2）冻结后 Gen0/Gen1 仍频繁 → 阶梯调高 `threshold0`（如 20,000–50,000），仅单进程 Worker 考虑请求间隙手动回收，多线程与 `asyncio` 避免全量手调阻塞并发；（3）RSS 上涨且手动 `gc.collect()` 能立刻回落 → 检查 3.14.0–3.14.4 版本窗与大外部资源环[[20]](https://github.com/python/cpython/issues/142516)；（4）手动 `gc.collect()` 不回落 → 用 `gc.is_tracked()`、`gc.get_referents()` 与 `WeakValueDictionary` 排查扩展漏报 `tp_traverse` 或全局强引用[[28]](https://github.com/pydantic/pydantic/issues/5136)[[29]](https://github.com/pydantic/pydantic/issues/13621)。

横向对照兄弟长卷：[Go 源码长卷](https://zyaochen.github.io/go-source-scroll/) 无引用计数与裸 C 对象头约束，得以靠混合写屏障并发三色标记把停顿压至亚毫秒级，换取较高堆倍增（`GOGC=100`）；[Rust 源码长卷](https://zyaochen.github.io/rust-source-scroll/) 靠编译期所有权消除运行时 GC，仅 `Rc`/`Arc` 环需 `Weak` 手动破环。CPython 在引用计数与 C ABI 约束下采取混合架构，故始终在分代停顿、增量 RSS 与遍历完备性间权衡。

---

## 第 5 章 · 典型故障与公开事故：Gen2 停顿风暴、3.14 增量回归与扩展遗漏追踪

### 5.1 【公开事故】Rippling 生产 API 集群：Gen2 全量停顿 2–4 秒引发四分之一页面变慢（2023–2024 年）

- **时间与组织**：2023 年 9 月首发、2024 年 4 月 11 日更新，Rippling 工程师 Matt Hooks 在官方工程博客公开复盘[[26]](https://www.rippling.com/blog/the-garbage-collector-fights-back)。
- **线上现象**：多轮优化后接口 P50 已降至 50 ms，但约 25% 的页面加载依然缓慢且无特定业务聚集。排查发现 API P99 高悬约 3 秒；复杂页面并行发 30 个 API 请求，命中至少一次 P99 慢请求的概率为 $`1 - 0.99^{30} = 26.03\%`$（`calc/17.py`），精准解释了四分之一慢页面。
- **定位与根因**：排除 CPU、网络与 DB 后，DataDog 火焰图显示每次慢请求卡在不同函数——典型全局冻结。团队挂入自定义 `gc.callbacks` 探针后立即锁定根因：Django API Worker 在触发 Gen2 全扫时频繁停顿 2–4 秒。启动期常驻的庞大对象图虽受 25% 护栏保护不频繁触发，但每次落入请求窗口即阻塞数秒。
- **两阶段修复**：（1）在单进程 Gunicorn `SyncWorker` 覆写 `handle()`，将 `gc.collect()` 挪到响应写完并关闭连接后按间隔触发（`GEN_1_THRESH = 10`、`GEN_2_THRESH = 50`），首步即把 P99 延迟砍去 40%；（2）在 WSGI 预热后执行 `gc.collect()` + `gc.freeze()`。实测 5 次采样 Gen2 耗时从低垃圾工况下的均值 2,191.2 ms（2.202 / 2.157 / 2.181 / 2.188 / 2.228 s）降至满载工况下的 440.3 ms（502.6 / 669.3 / 396.7 / 259.3 / 373.5 ms），降幅 79.9%，综合使 P99 延迟降低超 50%[[26]](https://www.rippling.com/blog/the-garbage-collector-fights-back)。

### 5.2 【公开事故】Python 3.14.0–3.14.4 增量 GC 生产内存压力与 3.14.5 / 3.15 紧急回退（2025 年 12 月–2026 年 5 月）

- **时间与组织**：2025 年 12 月起多位社区开发者在 `python/cpython#142516` 报告生产容器 OOM，经 Neil Schemenauer、Sergey Miryanov、Hugo van Kemenade 与指导委员会联合定位，于 2026 年 4 月 16 日在 Discourse `#107014` 决定在 Python 3.14.5（5 月 10 日提前发布）与 3.15 紧急回退增量 GC[[20]](https://github.com/python/cpython/issues/142516)[[22]](https://discuss.python.org/t/reverting-the-incremental-gc-in-python-3-14-and-3-15/107014)[[23]](https://github.com/python/cpython/issues/148726)。
- **线上现象**：多支团队把 Kubernetes 上的 FastAPI / ASGI 服务（调用 `httpx.AsyncClient`、MSAL / `requests` 或 Prometheus `push_to_gateway`）从 3.13 升至 3.14.0–3.14.2 后，RSS 单调攀升并反复触发容器 OOM，且从 `3.14.0-slim` 升至 `3.14.2-slim` 后涨势明显加剧。
- **根因与量化**：`memray` 初指 `ssl.SSLContext.load_verify_locations`，Neil Schemenauer 随后分离出本质原因：`httpx` 的 `Response -> BoundAsyncStream -> Response` 仅占极少数容器，却挂着约 800 KiB 外部 C 内存的 `ssl.SSLContext`；手动破环或显式 `gc.collect()` 内存立平。叠加 3.14.1 合入 `GH-140262`（PR `#140447` 回移，令从 `3.14.0-slim` 升至 `3.14.2-slim` 时恶化明显）引入 `work_to_do < 0` 早退，`cpython#142001` 的 `ssl_context_size.py` 复现中首次破环滞后从 3.14.0 的约 1,000 次迭代拉长至 3.14.1+ 的 4,600 次迭代[[19]](https://github.com/python/cpython/pull/140262)[[21]](https://github.com/python/cpython/pull/142001)（按 `calc/17.py` 假定每环 8 容器估算 1,000 vs 4,600 容器滞后，则单 800 KiB `SSLContext` 积压由 97.7 MiB / 125 环放大至 449.2 MiB / 575 环；而单迭代即建 1 环的最小脚本在 3.14.1+ 上更可推高至数 GiB）。2026 年 3 月 Sergey Miryanov 构造无 `ssl` 的纯 Python 复现（循环 16,000 次生成挂 512 KiB `bytes` 的自引用 `Cell`），在 3.14 上 RSS 涨至 5,687,720.0 kB（5.42 GiB，约 11,109 环滞留）[[20]](https://github.com/python/cpython/issues/142516)。升级回退后的 3.14.5 RC，生产服务内存立即恢复平稳。

### 5.3 【公开事故】Pydantic（`pydantic-core` / PyO3）跨边界遗漏 `tp_traverse` 导致循环泄漏与两度复发（2023–2026 年）

- **时间与组织**：首案发生于 2023 年 3 月（`pydantic#5136` / `pydantic-core#416`），2026 年 8 月（`pydantic#13621` / `#13624`）与 11 月（`pydantic#14237` / `#14253`）两度因新字段遗漏复发[[28]](https://github.com/pydantic/pydantic/issues/5136)[[29]](https://github.com/pydantic/pydantic/issues/13621)。
- **线上与复现现象**：首案用 `WeakValueDictionary` 动态建丢 100 个 `BaseModel` 子类后连跑三代 `gc.collect()`，100 个类全部滞留；2026 年 8 月 Temporal 沙箱中含带方法 `Enum` 或 `Field(exclude_if=...)` 的临时模型随请求线性泄漏；11 月 Click `CliRunner` 中局部变量持有 `ValidationError` 借 traceback 栈帧形成闭环，校验失败模型永久泄漏。

![扩展遗漏 tp_traverse 会让跨界循环对 GC 隐身](assets/17-cyclic-gc-incremental/fig-09.svg)

- **根因与修复**：Python 类通过 `__pydantic_serializer__` / `__pydantic_validator__` 持有 Rust 侧 `SchemaSerializer` / `SchemaValidator`，后者又持指回类或回调的 `Py<PyAny>` 构成跨边界环。首案未实现 PyO3 `__traverse__`（`tp_traverse`），2026 年两案则分别在 `SerField`（`serialization_exclude_if`）、`EnumSerializer`（`class`）、`EnumValidator`（`lookup`）与 `ValidationError` 漏入遍历树，导致 `subtract_refs()` 少减边、`gc_refs` 恒大于 0。PyO3 维护者 David Hewitt 明确指出：不可变 Rust 结构体无需 `__clear__`，只要完整实现 `__traverse__`，GC 即可借助环上的 Python 类执行 `tp_clear` 破环[[28]](https://github.com/pydantic/pydantic/issues/5136)；两度复发则证明须把 `WeakValueDictionary` + `gc.collect()` 纳入 CI 回归门禁[[29]](https://github.com/pydantic/pydantic/issues/13621)。

### 5.4 【示意】4 核 4 GiB 在线服务在默认 Gen2、`gc.freeze()` 与盲目 `gc.disable()` 间的容量对照

以下为按机制构造的示意算例（数据全部由 `calc/17.py` 复算产出），不对应任何真实公司。

某 4 vCPU / 4 GiB 容器运行 4 个独立进程 Python 3.15.3 Worker（单 Worker 动态内存余量 1,024 MiB）。单 Worker 启动预热后常驻 4,000,000 个追踪容器（3,600,000 为静态只读规则与映射，400,000 为运行期可变缓存）；稳态流量 120 req/s，每请求 40 个净容器分配（4,800 个/秒）及 8 个各挂 4 KiB 载荷的请求级循环（32 KiB/请求）。四种配置定量对比如下：

| 治理方案（`calc/17.py`） | Gen0 间隔与频次 | Gen2 25% 护栏门槛 | 单次 Gen2 停顿（220 ns/对象） | 内存稳定性评估 |
|---|---|---|---|---|
| A：默认 `(2000, 10, 10)` | 0.417 s（143.9 次/分） | 1,000,000 晋升对象 | 880.0 ms | 内存稳，但停顿击穿 500 ms P99 SLO |
| B：预热后 `collect()` + `freeze()` | 0.417 s（143.9 次/分） | 100,000 晋升对象 | 88.0 ms（降 90.0%） | 停顿进百毫秒且满代滞后缩 10 倍 |
| C：方案 B + `(20000, 10, 10)` | 4.167 s（14.4 次/分） | 100,000 晋升对象 | 88.0 ms | Gen0 频次降 10 倍省 CPU，综合最优 |
| D：盲目 `gc.disable()` | 永不触发 | 无 | 0 ms | 每秒漏 3.75 MiB，273.1 s（4.55 分）OOM |

方案 C 同时收获 `gc.freeze()` 带来的 90.0% 停顿削减与 10 倍满代滞后缩短，并借抬高 `threshold0` 减少幼年代空扫；方案 D 在未消除循环前关闭 GC，不足 5 分钟即触发 OOM。

---

## 第 6 章 · Runbook：循环 GC 停顿观测、冻结调优与扩展泄漏排查

- [ ] **接入 `gc.callbacks` 上报分代停顿与候选数直方图**：启动期注册回调读取 CPython 3.15.3 原生 `info["duration"]` 与 `info["candidates"]` 按代（0/1/2）打点[[1]](https://github.com/python/cpython/blob/v3.15.3/Python/gc.c)；Gen2 P99 超接口 SLO 30% 即列入 P1 治理。
- [ ] **用 `gc.get_stats()` 盘点各代有效回收率**：采集三代 `collected / collections` 与候选数比值[[7]](https://docs.python.org/3/library/gc.html)；若 Gen2 扫描数百万对象而平均 `collected` 低于 0.1%，确认存在静态堆空转，优先规划冻结。
- [ ] **清查生产版本避开 Python 3.14.0–3.14.4 回归窗**：执行 `python3 -c "import sys, gc; print(sys.version, gc.get_threshold())"`；凡命中 3.14.0–3.14.4（默认 `(2000, 10, 0)`）的常驻服务尽快升级至 3.14.5+ 或 3.15.3（`(2000, 10, 10)`），消除 `cpython#142516` 积压风险[[17]](https://docs.python.org/3/whatsnew/3.14.html)[[22]](https://discuss.python.org/t/reverting-the-incremental-gc-in-python-3-14-and-3-15/107014)。
- [ ] **在预热完成后规范落地 `gc.collect()` + `gc.freeze()`**：在框架加载与首次预热后、`fork` 前依次调用 `gc.collect()`、`gc.freeze()` 并记录 `gc.get_freeze_count()` 基线[[7]](https://docs.python.org/3/library/gc.html)[[26]](https://www.rippling.com/blog/the-garbage-collector-fights-back)；验收灰度 Gen2 耗时降幅 ≥ 50%。
- [ ] **阶梯调优 `threshold0` 并审慎限定请求间隙 GC 适用模型**：压测 `gc.set_threshold(20000, 10, 10)`（区间 10,000–50,000）使 GC CPU 占比 < 1% 且峰值 RSS 增幅 < 10%；请求间隙手动 `gc.collect()` 仅用于单进程 Worker，多线程与 `asyncio` 服务不采用全量手调[[26]](https://www.rippling.com/blog/the-garbage-collector-fights-back)。
- [ ] **用显式 `gc.collect(2)` 二分法定位 RSS 爬坡根因**：灰度实例记录 `/proc/<PID>/smaps_rollup` 的 `Rss:` 后触发 `gc.collect(2)` 复测[[20]](https://github.com/python/cpython/issues/142516)；RSS 骤降 > 20% 指向回收滞后或大外部载荷环，无变化则查全局强引用或扩展漏追踪。
- [ ] **审计热点 HTTP/SSL 客户端与大载荷循环引用**：检查请求路径是否重复新建 `httpx.AsyncClient`、`aiohttp.ClientSession` 或 `ssl.create_default_context()`[[20]](https://github.com/python/cpython/issues/142516)；改为进程级连接池复用并在异常处理尾部断开局部变量引用。
- [ ] **在 CI 为 C/Rust 扩展建立 `WeakValueDictionary` 循环回归门禁**：动态建丢 100 次跨边界循环模型并 `gc.collect(2)` 后断言 `len(weak_cache) == 0`[[28]](https://github.com/pydantic/pydantic/issues/5136)[[29]](https://github.com/pydantic/pydantic/issues/13621)；失败即阻断发布并用 `gc.is_tracked()` 与 `gc.get_referents()` 查缺边。
- [ ] **审查 C 扩展 `PyType_FromSpec` 堆类型与 `tp_dealloc` 顺序**：静态核查所有堆类型置 `Py_TPFLAGS_HAVE_GC`、`tp_traverse` 含 `Py_VISIT(Py_TYPE(self))`、`tp_clear` 用 `Py_CLEAR`、`tp_dealloc` 首行调 `PyObject_GC_UnTrack(self)`[[8]](https://docs.python.org/3/c-api/gcsupport.html)[[30]](https://github.com/python/cpython/issues/87138)；在 `--with-pydebug` 构建下通过压测。
- [ ] **监控 `gc.garbage` 阻断遗留 `tp_del` 泄漏**：周期上报 `len(gc.garbage)`，基线恒为 0[[7]](https://docs.python.org/3/library/gc.html)；大于 0 时临时开 `gc.DEBUG_UNCOLLECTABLE` 定位旧 C 扩展类型并升级至 PEP 442 `tp_finalize`。
- [ ] **在 `python3.15t` 下观测双 STW 耗时、预取门槛与冻结取舍**：压测时采集双 STW 总停顿，核对 `long_lived_total` 是否越过 200,000 预取开启线及多线程 512 缓冲滞后[[4]](https://github.com/python/cpython/blob/v3.15.3/Python/gc_free_threading.c)；因 `gc.freeze()` 会令无 GIL GC 跳过 `mark_alive`，须实测前后 STW #1 停顿再决策。
- [ ] **设置 `gc.disable()` 禁令与 75% 内存自动恢复护栏**：生产默认禁止裸调 `gc.disable()`；极短批处理确需关闭时，强制每批末显式 `gc.collect()` 并绑定容器 `memory.max` 75% 警戒线自动 `gc.enable()` 告警，防分钟级 OOM。

---

## 延伸阅读

- **本书相邻篇目**：
  - [PY-14｜并发与并行｜无 GIL 内部基石：偏向引用计数、QSBR 与细粒度临界区](./14-brc-qsbr-critical-sections.md) — STW #1 合并 BRC 队列与推进 QSBR 宽限期的底层机制。
  - [PY-16｜内存与回收｜引用计数、永生对象、弱引用与析构陷阱](./16-refcount-immortal-weakref.md) — 前序篇：常规引用计数释放、PEP 683 永生对象与 `fork` CoW 保护。
  - [PY-18｜内存与回收｜内存分配器：pymalloc 三层池、mimalloc 切换与 RSS 留存](./18-pymalloc-mimalloc-arenas.md) — 后续篇：清 freelist 后 Arena 归还与 `mimalloc` 无 GIL 堆布局。
  - [PY-20｜生态、扩展与诊断｜C API、Stable ABI（abi3 / abi3t）、Buffer 协议与 Rust/C++ 扩展](./20-c-api-abi3-pyo3-extensions.md) — C 扩展与 PyO3 跨边界内存管理与 ABI 契约。
  - [PY-22｜生态、扩展与诊断｜PEP 669 零开销监控、Tachyon 采样剖析与进程外调试](./22-monitoring-tachyon-debugging.md) — Tachyon 如何经 `gcstate->frame` 与 `gc_stats` 环形缓冲零侵入归因 GC 停顿。
- **兄弟系列在线对照**：
  - [SRE-Runtime · 03 Python / Node 内存与 GC 治理](https://zyaochen.github.io/sre-runtime/03-python-node-memory-gc/) — 容器 OOM 治理与多语言运行时对照。
  - [Go 源码长卷](https://zyaochen.github.io/go-source-scroll/) — 混合写屏障并发三色标记清扫 GC 对照。
  - [Rust 源码长卷](https://zyaochen.github.io/rust-source-scroll/) — 编译期所有权模型与 `Rc`/`Arc` 弱引用破环对照。

## 参考文献

[1] CPython Core Developers. CPython 3.15.3 `Python/gc.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Python/gc.c](https://github.com/python/cpython/blob/v3.15.3/Python/gc.c)

[2] CPython Core Developers. CPython 3.15.3 `Include/internal/pycore_gc.h` (2026) [https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_gc.h](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_gc.h)

[3] CPython Core Developers. CPython 3.15.3 `Include/internal/pycore_interp_structs.h` (2026) [https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_interp_structs.h](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_interp_structs.h)

[4] CPython Core Developers. CPython 3.15.3 `Python/gc_free_threading.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Python/gc_free_threading.c](https://github.com/python/cpython/blob/v3.15.3/Python/gc_free_threading.c)

[5] CPython Core Developers. CPython 3.15.3 `Python/gc_gil.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Python/gc_gil.c](https://github.com/python/cpython/blob/v3.15.3/Python/gc_gil.c)

[6] Pablo Galindo Salgado, Irit Katriel & CPython Core Developers. CPython 3.15.3 `InternalDocs/garbage_collector.md` (2026) [https://github.com/python/cpython/blob/v3.15.3/InternalDocs/garbage_collector.md](https://github.com/python/cpython/blob/v3.15.3/InternalDocs/garbage_collector.md)

[7] Python Documentation. `gc` — Garbage Collector interface (2026) [https://docs.python.org/3/library/gc.html](https://docs.python.org/3/library/gc.html)

[8] Python Documentation. Supporting Cyclic Garbage Collection — Python C API (2026) [https://docs.python.org/3/c-api/gcsupport.html](https://docs.python.org/3/c-api/gcsupport.html)

[9] Martin von Löwis. [Python-Dev] Quadratic GC behavior and long-lived object ratio analysis (2008) [https://mail.python.org/pipermail/python-dev/2008-June/080579.html](https://mail.python.org/pipermail/python-dev/2008-June/080579.html)

[10] CPython Issue Tracker. Issue #4074: Quadratic GC slowdown when allocating large lists of tracked objects (2008) [https://bugs.python.org/issue4074](https://bugs.python.org/issue4074)

[11] Antoine Pitrou. PEP 442 – Safe object finalization (2013) [https://peps.python.org/pep-0442/](https://peps.python.org/pep-0442/)

[12] CPython Contributors. Issue #135552: Weakref clearing order before finalizers and `tp_subclasses` cache invalidation (2025) [https://github.com/python/cpython/issues/135552](https://github.com/python/cpython/issues/135552)

[13] Mark Shannon. CPython Issue #127010: Remove lazy dictionary tracking (2024) [https://github.com/python/cpython/issues/127010](https://github.com/python/cpython/issues/127010)

[14] Pablo Galindo Salgado. CPython Issue #100403: Improving GC collections: dynamic thresholds, single generation gc and time barriers (2022) [https://github.com/python/cpython/issues/100403](https://github.com/python/cpython/issues/100403)

[15] Mark Shannon. CPython Issue #108362: Incremental cycle GC (2023–2025) [https://github.com/python/cpython/issues/108362](https://github.com/python/cpython/issues/108362)

[16] CPython Core Developers. CPython 3.14.0 `Python/gc.c` (Incremental GC implementation) (2025) [https://github.com/python/cpython/blob/v3.14.0/Python/gc.c](https://github.com/python/cpython/blob/v3.14.0/Python/gc.c)

[17] Python Documentation. What's New In Python 3.14: Garbage collection & 3.14.5 revert (2026) [https://docs.python.org/3/whatsnew/3.14.html](https://docs.python.org/3/whatsnew/3.14.html)

[18] Python Documentation. What's New In Python 3.15: `gc` generational collector restored (2026) [https://docs.python.org/3/whatsnew/3.15.html](https://docs.python.org/3/whatsnew/3.15.html)

[19] Mark Shannon. CPython PR #140262: GH-139951 Fix major GC performance regression (2025) [https://github.com/python/cpython/pull/140262](https://github.com/python/cpython/pull/140262)

[20] HenriBlacksmith, Neil Schemenauer, Sergey Miryanov et al. CPython Issue #142516: Observed memory leak in ssl library — Python 3.14 GC issue (2025–2026) [https://github.com/python/cpython/issues/142516](https://github.com/python/cpython/issues/142516)

[21] Neil Schemenauer. CPython PR #142001: GH-142002 Revert GC changes to `work_to_do` logic (2025–2026) [https://github.com/python/cpython/pull/142001](https://github.com/python/cpython/pull/142001)

[22] Hugo van Kemenade & Python Core Team. Reverting the incremental GC in Python 3.14 and 3.15 (2026) [https://discuss.python.org/t/reverting-the-incremental-gc-in-python-3-14-and-3-15/107014](https://discuss.python.org/t/reverting-the-incremental-gc-in-python-3-14-and-3-15/107014)

[23] Sergey Miryanov. CPython Issue #148726: Forward-port generational GC (2026) [https://github.com/python/cpython/issues/148726](https://github.com/python/cpython/issues/148726)

[24] Mark Shannon. PEP 848 – Generational Incremental Garbage Collection (2026) [https://peps.python.org/pep-0848/](https://peps.python.org/pep-0848/)

[25] Sam Gross. PEP 703 – Making the Global Interpreter Lock Optional in CPython (2023) [https://peps.python.org/pep-0703/](https://peps.python.org/pep-0703/)

[26] Matt Hooks (Rippling Engineering). Scaling stories at Rippling: The garbage collector fights back (2024) [https://www.rippling.com/blog/the-garbage-collector-fights-back](https://www.rippling.com/blog/the-garbage-collector-fights-back)

[27] Daniel Lemire. How bad can Python stop-the-world pauses get? (2026) [https://lemire.me/blog/2026/02/15/how-bad-can-python-stop-the-world-pauses-get/](https://lemire.me/blog/2026/02/15/how-bad-can-python-stop-the-world-pauses-get/)

[28] David Montague, Adrian Garcia Badaracco, David Hewitt (Pydantic). Issue #5136: Memory leak in v2 / `pydantic-core` missing `__traverse__` (2023) [https://github.com/pydantic/pydantic/issues/5136](https://github.com/pydantic/pydantic/issues/5136)

[29] Pydantic Contributors. Issue #13621 (and #14237): Memory leak — transient models (`SerField`/`Enum`) & `ValidationError` missing GC traversal in `pydantic-core` (2026) [https://github.com/pydantic/pydantic/issues/13621](https://github.com/pydantic/pydantic/issues/13621)

[30] Victor Stinner. CPython Issue #87138 (bpo-42972): Heap types (`PyType_FromSpec`) must fully implement the GC protocol (2021–2022) [https://github.com/python/cpython/issues/87138](https://github.com/python/cpython/issues/87138)

---

上一篇：[PY-16｜内存与回收｜引用计数、永生对象、弱引用与析构陷阱](./16-refcount-immortal-weakref.md) · [目录](./README.md) · 下一篇：[PY-18｜内存与回收｜内存分配器：pymalloc 三层池、mimalloc 切换与 RSS 留存](./18-pymalloc-mimalloc-arenas.md)
