# PY-09｜语言机制与异步｜迭代器协议、生成器状态机与 yield from 委派

> **一句话**：CPython 3.15 用三层机制把懒求值压到物理边界——`list`/`tuple`/`str`/`bytes` 通过 `_tp_iteritem` 虚拟迭代器零堆分配遍历，生成器通过 `PyGenObject` 内嵌 `_PyInterpreterFrame` 与 `SEND_GEN` 内联分派消除双堆分配和 C 栈递归，`itertools` 则用 48–88 B 纯 C 状态机绕开字节码往返；真正决定线上稳定性的风险，已转向 `FRAME_EXECUTING` 并发关闭、PEP 479 异常边界与 `tee` 57 槽链节滞留。
>
> 🎯 **这篇文档解决什么问题**：讲清 `PyObject_GetIter()`、`PyIter_NextItem()` 与 Python 3.15 虚拟迭代器如何省去 48 B 堆迭代器分配，讲清 `PyGenObject` 在 LP64 标准与无 GIL 构建下同为 168 + 8 × slots B 的单块布局及 `gi_frame_state` 六态原子流转，讲清 `yield from` 委派、`CLEANUP_THROW`、PEP 479 清理块与深度 1 快路径关闭的精确源码，讲清 `itertools.tee` 中 `LINKCELLS = 57` 的缓存对齐与延迟释放矛盾，并给出三起公开事故、百万日志 ETL 算例与 12 条检查项。
>
> 使用方式：适合排查生成器资源泄漏、跨线程取消报错、流式 ETL 峰值内存异常上涨及评估迭代方案选型的工程师。文中源码锚定 CPython 3.15.3，公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

- **结论 1（Python 3.15 虚拟迭代器实现零堆分配遍历）**：传统 `for x in seq:` 每进入循环都需在堆上分配 48 B 的 GC 追踪迭代器（`listiterobject` / `seqiterobject`）[[6]](https://github.com/python/cpython/blob/v3.15.3/Objects/iterobject.c)。CPython 3.15 为 `list`/`tuple`/`str`/`bytes` 新增 `_tp_iteritem` 槽位，`GET_ITER_VIRTUAL` 直接在求值栈压入带标签整数 0 跳过堆分配[[8]](https://github.com/python/cpython/blob/v3.15.3/Python/bytecodes.c)；1,000 万次短列表循环省去 457.76 MiB 瞬态分配（`calc/09.py`）。Python 3.14 新增的 `PyIter_NextItem()` 以三态返回值 1/0/-1 消除了旧 `PyIter_Next()` 的 `NULL` 二义性[[7]](https://github.com/python/cpython/blob/v3.15.3/Objects/abstract.c)[[22]](https://docs.python.org/3/whatsnew/3.14.html)。
- **结论 2（`PyGenObject` 单块内嵌帧且在标准与无 GIL 构建下等大）**：自 Python 3.11 起，`PyGenObject` 内嵌 `_PyInterpreterFrame`（`gi_iframe`），把双堆分配压为单块，仅访问 `gi_frame` 时才懒物化 `PyFrameObject`[[1]](https://github.com/python/cpython/blob/v3.15.3/Objects/genobject.c)[[3]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_interpframe_structs.h)[[5]](https://github.com/python/cpython/blob/v3.15.3/InternalDocs/generators.md)。LP64 下标准构建为 152 B `tp_basicsize` + 16 B `PyGC_Head` = 168 + 8 × slots B；无 GIL 构建对象头增 16 B 但省去独立 `PyGC_Head`，且 `int32_t tlbc_index` 填满帧内 4 B 对齐缝隙，总尺寸同样是 168 + 8 × slots B（极简 2 槽 184 B，5 槽生成器表达式 208 B，较 100 万元素列表 7.63 MiB 指针数组低 38,461.8 倍）。
- **结论 3（`gi_frame_state` 六态机与 `generator_return_kind` 守住无锁并发）**：CPython 3.15 维护 6 个 `PyFrameState` 枚举态，暴露 `gi_state` 属性，并借 `FRAME_SUSPENDED_YIELD_FROM_LOCKED` 与线程私有 `tstate->generator_return_kind` 消除无 GIL 回读竞态[[1]](https://github.com/python/cpython/blob/v3.15.3/Objects/genobject.c)[[4]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_frame.h)[[23]](https://docs.python.org/3/whatsnew/3.15.html)。任何线程对 `FRAME_EXECUTING` 生成器调用 `next`/`send`/`throw`/`close` 均立抛 `ValueError: generator already executing`，这正是 Gradio 6.10 同步流取消回归的直接根因[[24]](https://github.com/gradio-app/gradio/issues/13133)。
- **结论 4（`yield from` 零 C 栈递归，PEP 479 与深度 1 快关收口退出）**：`yield from` 编译为 `GET_ITER(GET_ITER_YIELD_FROM)` + `SEND` + `YIELD_VALUE 1` + `CLEANUP_THROW` + `END_SEND` 回路，`SEND_GEN` 内联切帧零 C 栈增量，`throw()`/`close()` 直接窥视栈顶偏移 2 在 C 层透传[[1]](https://github.com/python/cpython/blob/v3.15.3/Objects/genobject.c)[[8]](https://github.com/python/cpython/blob/v3.15.3/Python/bytecodes.c)[[9]](https://github.com/python/cpython/blob/v3.15.3/Python/codegen.c)。PEP 479 借外层 `SETUP_CLEANUP` 与 `stopiteration_error()` 将泄漏的 `StopIteration` 转为 `RuntimeError`[[10]](https://github.com/python/cpython/blob/v3.15.3/Python/intrinsics.c)[[17]](https://peps.python.org/pep-0479/)；Python 3.13 的 `RESUME_OPARG_DEPTH1_MASK` 快路径关闭 10 万个无清理块生成器可省约 8.39 MiB `GeneratorExit` 分配[[21]](https://docs.python.org/3/whatsnew/3.13.html)。
- **结论 5（`itertools.tee` 57 槽链节对齐缓存行，却制造同步滞留与高滞后放大）**：`LINKCELLS = 57` 让 `teedataobject` 含 GC 头恰好占 512 B（8 条缓存行与 `pymalloc` 上限）[[11]](https://github.com/python/cpython/blob/v3.15.3/Modules/itertoolsmodule.c)。但对象按整链节释放：即便步调完全同步（滞后 0），前 56 项仍被钉住至第 57 槽退休，64 MiB PyTorch CUDA 张量最多滞留 3.50 GiB 显存（`cpython#138765`）[[28]](https://github.com/python/cpython/issues/138765)；滞后 100 万条时仅链节元数据就达 8.57 MiB，反超单 `list` 指针数组（7.63 MiB）。

本篇沿全书四维展开：结构维度拆解 `seqiterobject`、`PyGenObject` 内嵌帧与 `teedataobject` 512 B 链节的 LP64 布局；时序维度追踪虚拟迭代、`gi_frame_state` 六态切换、`SEND_GEN` 委派与 `GeneratorExit` 清理；成本维度量化短循环堆分配、38,461.8 倍内存差、`tee` 滞后曲线与百万日志 ETL 20,927 倍工作集差距；演进维度串联 PEP 234 到 Python 3.15 虚拟迭代、PEP 798 与并发包装，并以三起公开事故和 12 条 Runbook 收口。

![迭代与生成器经六代 PEP 走向零分配与内联帧](assets/09-iterators-generators-yield/fig-01.svg)

| 章节 | 回答的线上问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | 同为 `for x in data:`，为何不同协议的分配开销差一个数量级 | `tp_iter` / `PySeqIter`、`PyIter_NextItem` 与 3.15 `_tp_iteritem` 虚拟迭代 | `dis.dis(..., adaptive=True)`、`tracemalloc` |
| 第 2 章 | 生成器挂起占多少字节，跨线程并发推进为何立抛 `ValueError` | `PyGenObject` 内嵌 `gi_iframe`、`gi_frame_state` 六态与 `generator_return_kind` | `sys.getsizeof()`、`gen.gi_state` |
| 第 3 章 | `yield from` 如何转发异常与关闭，裸 `next()` 为何变 `RuntimeError` | `SEND_GEN` 内联压帧、`CLEANUP_THROW`、PEP 479 与 `DEPTH1` 快关 | `dis.dis(..., show_caches=True)`、`contextlib.closing()` |
| 第 4 章 | 何时用 `itertools` 替代生成器，为何 `tee` 同步推进也钉死显存 | `chain`/`batched`/`groupby` C 结构体与 `LINKCELLS = 57` 512 B 链节 | `gc.get_referents()`、`threading.serialize_iterator` |
| 第 5 章 | 真实项目在并发关闭、PEP 479 与 `tee` 缓冲上踩过哪些坑 | Gradio `#13133`、Pylint `#2317` / AllenAI `#170`、`cpython#138765` / `#115874` | `faulthandler`、`pytest -W error`、`calc/09.py` |
| 第 6 章 | 上线前如何用量化阈值守住流式管线的内存与句柄关闭红线 | 12 条覆盖关闭守卫、PEP 479、`tee` 滞后、无 GIL 并发与压测的检查项 | `ruff`、`memray`、`profiling.sampling` |

---

## 第 1 章 · 迭代器协议、C API 演进与 Python 3.15 虚拟迭代器

### 1.1 双层协议契约：`PyObject_GetIter`、`PySeqIter` 与 `PyCallIter`

2001 年 PEP 234 为 Python 确立了沿用至今的迭代器协议（Python 2.2 落地），刻意把「数据容器（Iterable）」与「遍历游标（Iterator）」解耦[[12]](https://peps.python.org/pep-0234/)：可迭代对象实现 `__iter__()`（C 槽位 `tp_iter`）每次返回新游标，从而支持对同一容器发起多次独立遍历；迭代器同时实现 `__iter__()`（统一复用 `PyObject_SelfIter` 返回 `self`）与 `__next__()`（`tp_iternext`），耗尽后抛 `StopIteration`（C 层只需返回 `NULL`）且永不回卷。

`Objects/abstract.c:2813` 的 `PyObject_GetIter()` 固定了分派顺序[[7]](https://github.com/python/cpython/blob/v3.15.3/Objects/abstract.c)：

```c
// Objects/abstract.c:2812-2834 (CPython 3.15.3)
PyObject *
PyObject_GetIter(PyObject *o)
{
    PyTypeObject *t = Py_TYPE(o);
    getiterfunc f = t->tp_iter;
    if (f == NULL) {
        if (PySequence_Check(o))
            return PySeqIter_New(o);
        return type_error("'%.200s' object is not iterable", o);
    }
    PyObject *res = (*f)(o);
    if (res != NULL && !PyIter_Check(res)) {
        PyErr_Format(PyExc_TypeError,
                     "%T.__iter__() must return an iterator, not %T", o, res);
        Py_SETREF(res, NULL);
    }
    return res;
}
```

其中 `PyIter_Check()` 检查 `tp->tp_iternext != NULL && tp->tp_iternext != &_PyObject_NextNotImplemented`。若类未定义 `__iter__` 但支持整数下标 `__getitem__`，CPython 通过 `Objects/iterobject.c` 中的两类 48 B（32 B 本体 + 16 B `PyGC_Head`）通用包装器补齐协议[[6]](https://github.com/python/cpython/blob/v3.15.3/Objects/iterobject.c)：

1. **序列兜底迭代器 `PySeqIter_Type`（`seqiterobject`）**：保存 `Py_ssize_t it_index` 与 `PyObject *it_seq`，按 `0, 1, 2, ...` 调用 `PySequence_GetItem()`，遇 `IndexError` 或 `StopIteration` 将 `it_index` 原子置 -1 标记耗尽。无 GIL 构建（`Py_GIL_DISABLED`）下耗尽后特意保留 `it_seq` 直至 `iter_dealloc()`，避免并发读取线程解引用空指针；同时提供 `__length_hint__`（`iter_len`）辅助 `list(it)` 一次性预分配容量[[6]](https://github.com/python/cpython/blob/v3.15.3/Objects/iterobject.c)。
2. **哨兵迭代器 `PyCallIter_Type`（`calliterobject`）**：由双参 `iter(callable, sentinel)` 构造，每步调用 `_PyObject_CallNoArgs(it_callable)` 并用 `PyObject_RichCompareBool(..., Py_EQ)` 比对哨兵，命中或遇 `StopIteration` 时清空双指针结束遍历，适合将定长读文件（`iter(partial(fp.read, 65536), b"")`）或队列拉取无缝接入原生 `for` 循环[[6]](https://github.com/python/cpython/blob/v3.15.3/Objects/iterobject.c)。

### 1.2 从 `PyIter_Next` 到 `PyIter_NextItem` 与 `PyIter_Send`

在 Python 3.13 及以前，C 扩展普遍调用 `PyIter_Next(iter)`；但其返回值把「正常耗尽」与「发生异常」同时编码为 `NULL`，调用方一旦漏检 `PyErr_Occurred()` 就会静默吞掉上游异常。Python 3.14（`gh-105201`）在 `Objects/abstract.c:2900` 新增 `PyIter_NextItem(PyObject *iter, PyObject **item)`，直接返回三态整数：1 表示取出元素，0 表示正常耗尽（已清 `StopIteration`），-1 表示异常置位[[7]](https://github.com/python/cpython/blob/v3.15.3/Objects/abstract.c)[[22]](https://docs.python.org/3/whatsnew/3.14.html)。

双向驱动则由 `Objects/abstract.c:2931` 的 `PyIter_Send(iter, arg, &result)` 统一承担[[7]](https://github.com/python/cpython/blob/v3.15.3/Objects/abstract.c)：若对象在 `tp_as_async->am_send` 挂有原生槽位（`PyGen_Type`、`PyCoro_Type` 与 `_PyAsyncGenASend_Type` 均已填充），直接返回 `PYGEN_NEXT` / `PYGEN_RETURN` / `PYGEN_ERROR`，正常返回时经 `*result` 传出返回值，全程不构造 `StopIteration` 对象；否则在 `arg == Py_None` 时走 `tp_iternext`，非 `None` 时回退调用 Python 方法 `iter.send(arg)` 并用 `_PyGen_FetchStopIterationValue()` 拆包。

### 1.3 Python 3.15 虚拟迭代器（`_tp_iteritem`）与 `FOR_ITER` 特化簇

在 Python 3.14 及以前，每次执行 `for x in small_list:` 都要为 `GET_ITER` 堆分配一个 48 B 的 `listiterobject`，插入 GC 链表后再迅速销毁。CPython 3.15 在 `Include/cpython/object.h:248` 新增 `_Py_iteritemfunc _tp_iteritem` 槽位，并在 `list`（`list_iteritem`）、`tuple`（`tuple_iteritem`）、`str`（`unicode_iteritem`）与 `bytes`（`bytes_iteritem`）四个内建类型落地实现，配套重构了 `GET_ITER`、`FOR_ITER` 与 `SEND` 的双栈槽协议[[8]](https://github.com/python/cpython/blob/v3.15.3/Python/bytecodes.c)：

![三层迭代协议通过槽位与虚拟索引统一分派](assets/09-iterators-generators-yield/fig-02.svg)

核对 `Python/ceval.c:1159` 的 `_PyEval_GetIter()` 与 `Python/bytecodes.c:3719-4051`[[8]](https://github.com/python/cpython/blob/v3.15.3/Python/bytecodes.c)：

- **双栈槽 `(iter, index_or_null)`**：`GET_ITER` 压入容器与辅助槽。当 `tp->_tp_iteritem != NULL` 时，容器原地留在栈上，辅助槽直接写入带标签整数 `PyStackRef_TagInt(0)`，全程零堆分配、零 GC 链表操作；PEP 659 热身后原地特化为 `GET_ITER_VIRTUAL`（对生成器与 `itertools` 则特化为 `GET_ITER_SELF` 压入 `NULL`）。
- **`FOR_ITER` 五路特化与无锁读退化**：分化为 `FOR_ITER_LIST`、`FOR_ITER_TUPLE`、`FOR_ITER_RANGE`、`FOR_ITER_GEN` 与 `FOR_ITER_VIRTUAL`。标准构建下 `FOR_ITER_LIST` 直取 `PyList_GET_ITEM` 并原地递增带标签整数；无 GIL 构建调用 `_PyList_GetItemRefNoLock()` 做乐观无锁读，若遇并发扩容竞争则 `DEOPT_IF(result < 0)` 退回安全路径。耗尽时特化指令直接 `JUMPBY(oparg + 1)` 跳过随后的 `END_FOR` 省去一次分派。

按 `calc/09.py` 复算 48 B 瞬态堆分配的消除收益：

| 短循环执行次数（`list`/`tuple`） | Python 3.14 及以前堆分配（48 B/次） | CPython 3.15 `GET_ITER_VIRTUAL` | 省去 GC 追踪/摘链对数 |
|---|---|---|---|
| 100,000 次 | 4.58 MiB | 0 B | 100,000 对 |
| 1,000,000 次 | 45.78 MiB | 0 B | 1,000,000 对 |
| 10,000,000 次 | 457.76 MiB | 0 B | 10,000,000 对 |

注意两条语义边界：显式调用 `iter(seq)` 仍分配 48 B `listiterobject`（40 B `range_iterator` 亦同），因为该对象可能逃逸出当前求值栈；另外，虚拟迭代与 `listiterobject` 一样只记录裸下标，遍历 `list` 期间原地删除会静默跳过相邻元素，而 `dict`/`set` 遍历期间修改大小则会立刻抛出 `RuntimeError` 快速失败。

---

## 第 2 章 · `PyGenObject` 内嵌帧与六态生命周期状态机

### 2.1 `PyGenObject` 与 `_PyInterpreterFrame` 的单块连续布局

普通函数在线程私有 16 KiB `_PyStackChunk` 上临时划帧、返回即弹栈；而 PEP 255 引入的生成器函数（`CO_GENERATOR`）在 `yield` 挂起后需保留局部变量、闭包 cell、求值栈内容、`instr_ptr` 与 `_PyErr_StackItem` 异常栈[[13]](https://peps.python.org/pep-0255/)。Python 3.10 及以前为此分别堆分配 `PyGenObject` 与 `PyFrameObject` 两块 GC 内存；自 Python 3.11 延续至 CPython 3.15.3，`Include/internal/pycore_interpframe_structs.h:29-87` 用 `_PyGenObject_HEAD(prefix)` 将变长 `_PyInterpreterFrame` 直接尾部内嵌到单一连续块中（`PyGenObject`、`PyCoroObject` 与 `PyAsyncGenObject` 共用完全相同的头部布局）[[3]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_interpframe_structs.h)[[5]](https://github.com/python/cpython/blob/v3.15.3/InternalDocs/generators.md)：

```c
// Include/internal/pycore_interpframe_structs.h:58-78 (CPython 3.15.3)
#define _PyGenObject_HEAD(prefix)                                           \
    PyObject_HEAD                                                           \
    PyObject *prefix##_weakreflist;          /* 弱引用链表 */                 \
    PyObject *prefix##_name;                 /* __name__ */                 \
    PyObject *prefix##_qualname;             /* __qualname__ */             \
    _PyErr_StackItem prefix##_exc_state;     /* 16 B: exc_value + previous_item */ \
    PyObject *prefix##_origin_or_finalizer;  /* 协程起源栈 / 异步生成器终结器 */\
    char prefix##_hooks_inited;                                             \
    char prefix##_closed;                                                   \
    char prefix##_running_async;                                            \
    int8_t prefix##_frame_state;             /* PyFrameState 六态枚举 */      \
    _PyInterpreterFrame prefix##_iframe;     /* 固定头 80 B + localsplus[N] */
```

这种内嵌布局使 `Include/internal/pycore_genobject.h:17` 的 `_PyGen_GetGeneratorFromFrame(frame)` 仅需一次编译期偏移减法 `((char *)frame) - offsetof(PyGenObject, gi_iframe)` 即可从帧反推生成器对象，省去反向指针[[2]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_genobject.h)。

![PyGenObject 内嵌帧把两次堆分配压成单块](assets/09-iterators-generators-yield/fig-03.svg)

对照 `Objects/genobject.c:1011` 的 `gen_sizeof()` 与 `PyGen_Type.tp_basicsize = offsetof(PyGenObject, gi_iframe.localsplus)`，LP64 下精确尺寸如下（由 `calc/09.py` 复算并在本机 Python 3.14.7 实测逐字节一致）[[1]](https://github.com/python/cpython/blob/v3.15.3/Objects/genobject.c)：

- **标准 GIL 构建**：生成器前缀 72 B（16 B `PyObject_HEAD` + 24 B 三指针 + 16 B `_PyErr_StackItem` + 8 B `origin` + 4 B 标志 + 4 B 填充）+ `_PyInterpreterFrame` 固定头 80 B（9 个 8 B 指针/栈引用 + 2 B `return_offset` + 1 B `owner` + 1 B `visited` + 4 B 填充）= `tp_basicsize` 152 B；叠加 16 B `PyGC_Head` 得固定底噪 168 B：

$$
\text{Size}_{\text{PyGen}}(\text{slots}) = 168 + 8 \times \text{slots}\quad(\text{B},\;\text{LP64})
$$

其中 `slots = _PyFrame_NumSlotsForCodeObject(code) = code->co_framesize - FRAME_SPECIALS_SIZE`。

- **Free-Threaded 无 GIL 构建（`Py_GIL_DISABLED`）**：`PyObject_HEAD` 扩至 32 B（+16 B），但不再前置独立 16 B `PyGC_Head`（-16 B，GC 标记并入 `ob_gc_bits`）；同时 `_PyInterpreterFrame` 新增的 4 B `int32_t tlbc_index` 恰好填满原有的 4 B 对齐空隙（0 B 净增）[[3]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_interpframe_structs.h)。因此 LP64 无 GIL 构建下 `PyGenObject` 实际占用依然是精确的 168 + 8 × slots B。

下表量化不同复杂度生成器与 100 万元素列表的内存对比（来源：`calc/09.py`）：

| 对象形态 | 槽数 `slots` | 单对象占用（LP64） | 对比 100 万元素 `list` 指针（7.63 MiB） | 对比含 32 B `int` 的 100 万 `list`（38.15 MiB） |
|---|---|---|---|---|
| 极简 `def g(): yield 1` | 2 | 184 B | 1 / 43,478.6 | 1 / 217,391.6 |
| 生成器表达式 `(x * 2 for x in range(10**6))` | 5 | 208 B | 1 / 38,461.8 | 1 / 192,308.0 |
| 5 局部变量 + 2 栈深业务生成器 | 7 | 224 B | 1 / 35,714.5 | 1 / 178,571.7 |
| 典型 12 槽流式 ETL 阶段生成器 | 12 | 264 B | 1 / 30,303.2 | 1 / 151,515.4 |
| 深度 32 槽复杂状态解析生成器 | 32 | 424 B | 1 / 18,868.1 | 1 / 94,339.8 |

PEP 289 生成器表达式（Python 2.4 引入[[14]](https://peps.python.org/pep-0289/)）复用同一 `PyGen_Type`，唯一编译差异在于 `Python/codegen.c:5034` 将最外层 `for` 的 `GET_ITER` 置于 `RETURN_GENERATOR` 之前[[9]](https://github.com/python/cpython/blob/v3.15.3/Python/codegen.c)：最外层源对象在构造表达式时立刻校验并捕获，而内层 `for` 与 `if` 条件则延迟到每次迭代求值。

### 2.2 `RETURN_GENERATOR`、`FOR_ITER_GEN` 与 `PyFrameObject` 懒物化

生成器从创建到销毁经历四步核心流转[[1]](https://github.com/python/cpython/blob/v3.15.3/Objects/genobject.c)[[5]](https://github.com/python/cpython/blob/v3.15.3/InternalDocs/generators.md)[[8]](https://github.com/python/cpython/blob/v3.15.3/Python/bytecodes.c)：

1. **创建拷贝（`RETURN_GENERATOR`，`Python/bytecodes.c:5839`）**：调用 `my_gen(a, b)` 先在线程帧栈绑定实参，首条指令 `RETURN_GENERATOR` 经 `_Py_MakeCoro` → `make_gen` 单次分配 `PyGenObject`，前移 `instr_ptr`，执行 `_PyFrame_Copy(frame, gen_frame)` 将帧移入 `gi_iframe`，设 `gi_frame_state = FRAME_CREATED` 与 `owner = FRAME_OWNED_BY_GENERATOR`，弹出临时帧返回对象。
2. **双路推进**：直接调 `next(g)`/`g.send(v)` 走 `gen_send_ex()` → `gen_send_ex2()` 挂接 `tstate->exc_info` 后进 `_PyEval_EvalFrame()`；热循环 `for x in g:` 特化为 `FOR_ITER_GEN`（`Python/bytecodes.c:4103`），原地链接 `pushed_frame->previous = frame` 并 `_PUSH_FRAME` 切换，零 C 栈递归。
3. **挂起（`YIELD_VALUE`，`Python/bytecodes.c:1851`）**：先运行 `_MAKE_HEAP_SAFE` 将栈引用转为堆安全强引用，再推进 `instr_ptr`、恢复调用方 `tstate->exc_info`、写 `tstate->generator_return_kind = GENERATOR_YIELD`、以 release 语义置 `gi_frame_state = FRAME_SUSPENDED + oparg`，并将产出值留在父帧栈顶。
4. **懒物化帧与 GC 交互**：平时 `gi_iframe.frame_obj == NULL`，仅当调试器、回溯或代码访问 `gen.gi_frame` 时才在 `_gen_getframe()` 按需物化 `PyFrameObject`。若生成器销毁时该 `PyFrameObject` 仍有外部持有者（引用计数大于 1），`_PyFrame_ClearExceptCode()` 调用 `take_ownership()` 将帧拷贝转移给 `PyFrameObject._f_frame_data`。此外，`gen_traverse()`（`Objects/genobject.c:82`）即便在 `FRAME_CLEARED` 态仍坚持遍历 `gi_iframe.f_executable` 保护延迟引用计数的代码对象；`gen_dealloc()`（第 216 行）则通过 `PyObject_CallFinalizerFromDealloc()` 拦截在 `finally:` 中将 `self` 复活的极端情形。

### 2.3 `gi_frame_state` 六态机与 Free-Threading 并发加固

`Include/internal/pycore_frame.h:47-57` 定义了六态枚举 `PyFrameState`[[4]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_frame.h)：

```c
// Include/internal/pycore_frame.h:47-57 (CPython 3.15.3)
typedef enum _framestate {
    FRAME_CREATED = 0,                      // 未启动，仅接受 send(None)
    FRAME_SUSPENDED = 1,                    // 普通 yield 挂起 (YIELD_VALUE 0)
    FRAME_SUSPENDED_YIELD_FROM = 2,         // yield from / await 挂起 (YIELD_VALUE 1)
    FRAME_SUSPENDED_YIELD_FROM_LOCKED = 3,  // 无 GIL 读取 gi_yieldfrom 的短暂锁态
    FRAME_EXECUTING = 4,                    // 正在执行，拒绝一切重入
    FRAME_CLEARED = 5                       // 终态，局部变量槽已释放
} PyFrameState;
```

Python 3.15 新增只读属性 `gen.gi_state`（`Objects/genobject.c:934`），查表原子返回 `"GEN_CREATED"` / `"GEN_SUSPENDED"` / `"GEN_RUNNING"` / `"GEN_CLOSED"`，既无需调用 `inspect.getgeneratorstate()` 物化 `gi_frame`，又避免多属性读撕裂[[1]](https://github.com/python/cpython/blob/v3.15.3/Objects/genobject.c)[[23]](https://docs.python.org/3/whatsnew/3.15.html)。

![gi_frame_state 六态守住执行与无锁安全](assets/09-iterators-generators-yield/fig-04.svg)

为适配 PEP 703 Free-Threading，CPython 3.15 在 `Objects/genobject.c` 与标准库落下了四道并发防线[[1]](https://github.com/python/cpython/blob/v3.15.3/Objects/genobject.c)[[23]](https://docs.python.org/3/whatsnew/3.15.html)：

1. **原子 CAS 与读锁礼让**：`gen_try_set_frame_state()` 以原子 CAS 将状态切为 `FRAME_EXECUTING`；无 GIL 下读取 `gen.gi_yieldfrom` 会短暂 CAS 切至 `FRAME_SUSPENDED_YIELD_FROM_LOCKED` 保护子迭代器取引用，撞上该锁态的线程 `_Py_yield()` 自旋礼让；撞上 `FRAME_EXECUTING` 则立抛 `ValueError: generator already executing`。
2. **`generator_return_kind` 消除返回态竞态**：Python 3.14 及以前在 `_PyEval_EvalFrame()` 返回后回读 `gi_frame_state` 区分 `yield` 与 `return`，在无 GIL 下可能被另一核抢先恢复的线程覆盖状态；3.15 改读线程私有 `tstate->generator_return_kind`（`GENERATOR_YIELD` / `GENERATOR_RETURN`），彻底消除跨核竞态。
3. **QSBR 延迟释放元信息**：`gen_set_name()` 与 `gen_set_qualname()` 用 `Py_BEGIN_CRITICAL_SECTION(self)` + `_PyObject_XSetRefDelayed()` 更新字符串，消除并发 `repr()` 的释放后使用风险（`gh-133931`）。
4. **Python 3.15 `threading` 并发迭代器包装（`gh-124397`）**：裸生成器仍不支持多线程同时推进，Python 3.15 在 `threading` 新增 `serialize_iterator`、`synchronized_iterator` 与 `concurrent_tee`，用内部互斥锁串行化跨线程消费。

单线程下同样需留意两条校验：向 `FRAME_CREATED` 生成器 `send(非 None)` 会抛 `TypeError`；对 `FRAME_CLEARED` 生成器再次 `next()`/`send()` 静默抛 `StopIteration`，但对已耗尽的原生协程（`PyCoroObject`）再次 `send()`/`throw()` 会抛 `RuntimeError: cannot reuse already awaited coroutine`[[1]](https://github.com/python/cpython/blob/v3.15.3/Objects/genobject.c)[[20]](https://docs.python.org/3/reference/expressions.html)。

---

## 第 3 章 · `yield from` 委派链路、PEP 479 与 `GeneratorExit` 回收语义

### 3.1 PEP 380 `yield from` 编译展开与 `SEND_GEN` 内联透传

2005 年 PEP 342 为生成器加入了 `send()`、`throw()` 与 `close()`[[15]](https://peps.python.org/pep-0342/)，2009 年 Gregory Ewing 的 PEP 380（Python 3.3 落地）则用 `result = yield from sub_expr` 补齐了多层子生成器的透明双向委派与 `StopIteration.value` 返回值捕获[[16]](https://peps.python.org/pep-0380/)。CPython 3.15.3 已将旧式单一 `YIELD_FROM` 指令拆成 `Python/codegen.c:495-515` 生成的精简字节码回路（与 `await` 共用 `ADD_YIELD_FROM` 骨架）[[9]](https://github.com/python/cpython/blob/v3.15.3/Python/codegen.c)：

```text
// Python/codegen.c:495-515, 5475-5478 (CPython 3.15.3)
// result = yield from expr
        <evaluate expr>
        GET_ITER        GET_ITER_YIELD_FROM   // 产出 (sub_iter, index_or_null)，兼容虚拟迭代
        LOAD_CONST      None                  // 首次启动子迭代器发送 None
send:   SEND            exit                  // 推进子迭代器；PYGEN_RETURN 跳 exit，产出留栈顶
        SETUP_FINALLY   fail                  // 零开销异常表项：仅接管 throw()/close() 抛出的异常
        YIELD_VALUE     1                     // oparg=1 -> 置 gi_frame_state = FRAME_SUSPENDED_YIELD_FROM
        POP_BLOCK
        RESUME          RESUME_AFTER_YIELD_FROM
        JUMP_NO_INTERRUPT send                // 将外层 send(x) 传入的值继续送给子迭代器
fail:   CLEANUP_THROW                         // 匹配 StopIteration 提取 .value 进 exit；否则重抛
exit:   END_SEND                              // 弹出 sub_iter 与 index_or_null，仅留 result
```

![yield from 借 SEND_GEN 透传数据与关闭](assets/09-iterators-generators-yield/fig-05.svg)

对照 `Python/bytecodes.c:1676-1745` 与 `Objects/genobject.c:493-717`，这条委派管线有四个核心机制[[1]](https://github.com/python/cpython/blob/v3.15.3/Objects/genobject.c)[[8]](https://github.com/python/cpython/blob/v3.15.3/Python/bytecodes.c)：

1. **`SEND_GEN` 零 C 栈递归**：接收者为 `PyGen_Type` 或 `PyCoro_Type` 且无 PEP 523 钩子时，`_SEND` 与特化后的 `SEND_GEN` 直接向 `gen->gi_iframe` 压参并原地 `_PUSH_FRAME` 切入字节码，额外 C 栈帧增量恒为 0（`calc/09.py`）；若委派对象是 `list`/`tuple`，则走 `_SEND_VIRTUAL` 零堆分配步进。
2. **Python 帧跳数仍为 $`D \times N`$**：消除 C 栈递归并未消除每层 Python 帧的挂起恢复。产出 100 万元素时，委派深度 $`D = 1, 2, 4, 8, 16`$ 依次对应 100 万、200 万、400 万、800 万、1,600 万次 Python 帧往返（`calc/09.py`）；极深递归树遍历热点宜改用显式迭代栈或 `itertools.chain`。
3. **无独立字段的 `gi_yieldfrom` 栈窥视**：`PyGenObject` 不存 `gi_yieldfrom` 字段；`YIELD_VALUE 1` 挂起时栈顶下偏移 2（`_PyFrame_StackPeek(&gen->gi_iframe, 2)`）恒定是当前子迭代器 `yf`，省下每对象 8 B 且保证与求值栈强一致。
4. **`_gen_throw()` C 层透传与 `CLEANUP_THROW` 收口**：外层调用 `throw()` 时，若处于 `FRAME_SUSPENDED_YIELD_FROM`，`_gen_throw()` 先把外层帧临时链入 `tstate->current_frame` 保留完整回溯，再直接递归 `_gen_throw((PyGenObject *)yf, ...)`（或查可选 `.throw()` 方法）；若子生成器捕获异常后 `return res` 抛出 `StopIteration(res)`，外层 `CLEANUP_THROW`（`Python/bytecodes.c:1960`）提取 `((PyStopIterationObject *)exc_value)->value` 交给 `END_SEND` 继续外层执行。注意 Python 3.12 起已弃用三参数 `gen.throw(type, val, tb)`，应统一传单参数异常实例 `gen.throw(exc)`[[1]](https://github.com/python/cpython/blob/v3.15.3/Objects/genobject.c)[[20]](https://docs.python.org/3/reference/expressions.html)。

### 3.2 PEP 479：零开销异常表终结 `StopIteration` 静默截断

Python 3.6 及以前，生成器内部若执行裸 `next(sub)` 且 `sub` 提前耗尽，冒出的 `StopIteration` 会被外层 `for` 当成「当前生成器正常结束」而静默截断后续数据。2014 年 Chris Angelico 与 Guido van Rossum 提出 PEP 479（Python 3.5 可选、Python 3.7 强制启用）[[17]](https://peps.python.org/pep-0479/)：生成器正常结束只能靠 `return`，任何未捕获的 `StopIteration` 一律转为 `RuntimeError` 并保留 `__cause__` 与 `__context__`。

`Python/codegen.c:1236` 的 `codegen_wrap_in_stopiteration_handler()` 在 `RETURN_GENERATOR; POP_TOP` 后插入覆盖全函数体的零开销异常表项 `SETUP_CLEANUP`，正常执行路径零指令开销；仅当异常逃逸出函数体时才跳至 `INTRINSIC_STOPITERATION_ERROR`，由 `Python/intrinsics.c:141` 的 `stopiteration_error()` 按 `co_flags` 转为 `"generator raised StopIteration"`、`"coroutine raised StopIteration"`、`"async generator raised StopIteration"` 或 `"async generator raised StopAsyncIteration"`[[9]](https://github.com/python/cpython/blob/v3.15.3/Python/codegen.c)[[10]](https://github.com/python/cpython/blob/v3.15.3/Python/intrinsics.c)。此外，`Objects/genobject.c:783` 的 `_PyGen_SetStopIterationValue()` 刻意通过 `PyObject_CallOneArg(PyExc_StopIteration, value)` 构造异常，避免 `PyErr_SetObject` 在 `return (1, 2)` 时把元组误解包成位置参数丢掉后续元素[[1]](https://github.com/python/cpython/blob/v3.15.3/Objects/genobject.c)。

### 3.3 `gen.close()`、深度 1 快路径与析构顺序陷阱

消费方 `break`、`islice` 截断或异常退出时，`gen.close()` 通过注入继承自 `BaseException` 的 `GeneratorExit` 触发挂起生成器内的 `try/finally` 与 `with` 清理[[15]](https://peps.python.org/pep-0342/)[[20]](https://docs.python.org/3/reference/expressions.html)。

![PEP 479 与深度一快路径收口异常与退出语义](assets/09-iterators-generators-yield/fig-06.svg)

核对 `Objects/genobject.c:464-541` 的 `gen_close()` 五路分流[[1]](https://github.com/python/cpython/blob/v3.15.3/Objects/genobject.c)：

```c
// Objects/genobject.c:493-539 (CPython 3.15.3, 核心分支)
    if (frame_state == FRAME_SUSPENDED_YIELD_FROM) {
        PyObject *yf = PyStackRef_AsPyObjectNew(_PyFrame_StackPeek(frame, 2));
        err = gen_close_iter(yf);
        Py_DECREF(yf);
    }
    if (is_resume(frame->instr_ptr)) {
        bool no_unwind_tools = _PyEval_NoToolsForUnwind(_PyThreadState_GET(), frame);
        if ((frame->instr_ptr->op.arg & RESUME_OPARG_DEPTH1_MASK) && no_unwind_tools) {
            FT_ATOMIC_STORE_INT8_RELEASE(gen->gi_frame_state, FRAME_CLEARED);
            gen_clear_frame(gen);
            Py_RETURN_NONE;  // 3.13+ 深度 1 快路径：无用户 try/finally，0 异常分配
        }
    }
    if (err == 0) PyErr_SetNone(PyExc_GeneratorExit);
    PyObject *retval;
    if (gen_send_ex2(gen, Py_None, &retval, 1) == PYGEN_RETURN) {
        return retval;       // 3.13+ 透传关闭时 return 的值
    }
    else if (retval) {
        Py_DECREF(retval);
        PyErr_SetString(PyExc_RuntimeError, "generator ignored GeneratorExit");
        return NULL;
    }
    if (PyErr_ExceptionMatches(PyExc_GeneratorExit)) {
        PyErr_Clear();
        Py_RETURN_NONE;
    }
    return NULL;
```

三条关键工程要点：

- **Python 3.13 深度 1 快关与返回值透传**：若挂起处仅有 PEP 479 自动包裹的第 1 级清理块（`RESUME_OPARG_DEPTH1_MASK = 0x8`）且无 PEP 669 展开监控，`gen_close()` 直接清理帧返回 `None`——关闭 100,000 个此类生成器可省约 8.39 MiB `GeneratorExit` 瞬态分配（`calc/09.py` 按 88 B `PyBaseExceptionObject` 核定）；若存在清理块并捕获 `GeneratorExit` 后 `return summary`，Python 3.13+ 会由 `close()` 返回 `summary`（3.12 及以前恒返 `None`）；若捕获后再次 `yield` 则立抛 `RuntimeError: generator ignored GeneratorExit`[[21]](https://docs.python.org/3/whatsnew/3.13.html)。
- **依赖 GC 被动 `gen_finalize()` 的失控风险**：未显式 `close()` 时，生成器要等到引用归零或循环 GC 才经 `gen_finalize()` 关闭，不仅令文件/数据库连接长期悬持，清理期异常也只能刷向 `PyErr_FormatUnraisable()` 被主流程忽略。对持有外部句柄的生成器，用 `with contextlib.closing(gen):` 锁死关闭点最稳妥。
- **框架 teardown 错位与 3.15 `ContextDecorator` 修复**：FastAPI 在 2025 年 9 月通过 PR `fastapi/fastapi#14099` 引入 `AsyncExitStack` 中间件，修正了 `yield` 依赖在 `StreamingResponse` 发送完之前过早关闭数据库会话的缺陷[[30]](https://github.com/fastapi/fastapi/pull/14099)；Python 3.15（`gh-125862`）亦增强 `contextlib.ContextDecorator`（含 `@contextmanager` 装饰器），使其修饰生成器或协程函数时把上下文维持到整个迭代结束或关闭，不再于返回生成器对象瞬间提前退出[[23]](https://docs.python.org/3/whatsnew/3.15.html)。

---

## 第 4 章 · `itertools` C 级状态机、`tee` 57 槽缓冲与工程选型

### 4.1 绕开字节码往返：核心 C 迭代器的结构体解剖

纯 Python 生成器每产出 1 条记录仍需执行字节码取指与 `YIELD_VALUE`/`RESUME` 切换；标准流式组合算子应优先落到 `Modules/itertoolsmodule.c` 的 48–88 B 纯 C 状态机，在 `tp_iternext` 内直接推进指针零帧开销[[11]](https://github.com/python/cpython/blob/v3.15.3/Modules/itertoolsmodule.c)[[19]](https://docs.python.org/3/library/itertools.html)。LP64 标准构建（含 16 B `PyGC_Head`，均经 `calc/09.py` 与 Python 3.14.7 实测核对）：

| `itertools` 算子 | C 结构体 | LP64 占用 | 核心字段与机制 | 常见误用与边界 |
|---|---|---|---|---|
| `chain` / `from_iterable` | `chainobject` | 48 B | `source` + `active`，耗尽即切下一个子流 | `chain(*big_gen)` 先全量解包建元组，应改 `chain.from_iterable(big_gen)` |
| `batched`（3.12+ / 3.13 `strict`） | `batchedobject` | 56 B | `it` + `batch_size` + `bool strict`，C 层直填元组 | 3.13 `strict=True` 拦截残缺尾批，省去两层 `islice` Python 帧[[21]](https://docs.python.org/3/whatsnew/3.13.html) |
| `count` | `countobject` | 56 B | `Py_ssize_t cnt` 整型快路径 + 溢出回退 `PyLong` | 未溢出前接近 C 整数自增 |
| `cycle` | `cycleobject` | 56 B | `it` + `saved`（内部 `list`）+ `index` | 首轮迭代缓存全部上游元素，大流会退化为 O(N) 内存 |
| `tee` | `teeobject` + `teedataobject` | 64 B + 512 B/节 | 多分支共享 57 槽单向链表 `teedataobject` | 见 4.2 节：同步推进滞留 56 项，大滞后反超单 `list` |
| `islice` | `isliceobject` | 72 B | `it` + `next` + `stop` + `step` + `cnt` | 跳过前 `start` 项需 O(start) 逐条推进，非随机寻址 |
| `groupby` | `groupbyobject` + `_grouper` | 88 B | `it` + `keyfunc` + `tgtkey`/`currkey`/`currgrouper` | 仅合并相邻同键（未排序会碎片化）；外层步进令旧 `_grouper` 立即失效 |

`groupby` 的 `_grouper` 靠比对 `gbo->currgrouper == igo` 判定有效性：把 `(k, g)` 收集进列表后再消费会得到全空分组，需在当轮循环立即消费或转 `list(g)`[[11]](https://github.com/python/cpython/blob/v3.15.3/Modules/itertoolsmodule.c)。另需注意两项演进：Python 3.14（`gh-101588`）彻底移除了 `itertools` 对象的 `copy`/`deepcopy`/`pickle` 支持[[22]](https://docs.python.org/3/whatsnew/3.14.html)；Python 3.15 通过 PEP 798（`gh-143055`）支持在推导式与生成器表达式中写 `*`/`**` 解包，如 `(*chunk for chunk in chunks)` 等价于嵌套双 `for`，与 `chain.from_iterable` 形成清晰互补[[18]](https://peps.python.org/pep-0798/)[[23]](https://docs.python.org/3/whatsnew/3.15.html)。

### 4.2 `itertools.tee` 源码解剖：`LINKCELLS = 57` 的缓存对齐与延迟释放

`Modules/itertoolsmodule.c:728-747` 用 57 槽单向链表 `teedataobject` 为 `itertools.tee()` 提供多路缓冲[[11]](https://github.com/python/cpython/blob/v3.15.3/Modules/itertoolsmodule.c)：

```c
// Modules/itertoolsmodule.c:728-747 (CPython 3.15.3)
#define LINKCELLS 57

typedef struct {
    PyObject_HEAD                  // 16 B
    PyObject *it;                  // 8 B: 上游源迭代器
    int numread;                   // 4 B: 本节已读槽数 [0, 57]
    int running;                   // 4 B: 重入守卫
    PyObject *nextlink;            // 8 B: 下一链节指针
    PyObject *(values[LINKCELLS]); // 57 * 8 = 456 B: 元素强引用数组
} teedataobject;                   // sizeof = 496 B; + 16 B PyGC_Head = 512 B
```

选择 `LINKCELLS = 57` 的物理原因由加法直接给出（`calc/09.py`，Python 3.14.7 `gc.get_referents()` 实测 `496 B / 512 B` 吻合）：

$$
16\;(\text{PyGC\_Head}) + 16\;(\text{PyObject\_HEAD}) + 8\;(\text{it}) + 4\;(\text{numread}) + 4\;(\text{running}) + 8\;(\text{nextlink}) + 57 \times 8\;(\text{values}) = 512\;\text{B}
$$

512 B 恰好等于 8 条 64 B CPU 缓存行，也是 `pymalloc` 小块分配上限（`SMALL_REQUEST_THRESHOLD = 512` B），每槽分摊开销 8.98 B。CPython 还在 `teedataobject_safe_decref()`（第 832 行）用迭代 `while` 拆链避免释放万级链节时爆 C 栈，并在 3.15 中以 `Py_BEGIN_CRITICAL_SECTION(tdo)` 保护单链节并发访问[[11]](https://github.com/python/cpython/blob/v3.15.3/Modules/itertoolsmodule.c)。

![tee 用 57 槽 512 B 链节换缓存对齐却埋下延迟释放](assets/09-iterators-generators-yield/fig-07.svg)

整块 57 槽管理带来了两处显著的内存代价：

1. **同步消费滞留最多 56 项（`cpython#138765`）**：即便所有分支步调完全一致（滞后 0），链节也不会逐槽释放已读元素，前 56 个槽位一直保持强引用直至所有分支越过第 57 槽跳入 `nextlink`[[28]](https://github.com/python/cpython/issues/138765)。若流内产出 64 MiB PyTorch CUDA 张量，56 槽滞留会多钉死 3,584 MiB（3.50 GiB）显存。
2. **分支滞后 $`L`$ 的线性放大**：快分支超前慢分支 $`L`$ 条将钉死 $`\lfloor L / 57 \rfloor + 1`$ 个 512 B 链节（256 B 记录算例，来源 `calc/09.py`）：

| 分支滞后 $`L`$（条） | 活跃 512 B 链节数 | 链节元数据占用 | 最坏钉住对象数 | 256 B 载荷占用 | 合计辅助内存 |
|---|---|---|---|---|---|
| 0（完全同步） | 1 | 0.50 KiB | 56 | 0.01 MiB | 0.01 MiB |
| 57（差 1 块） | 2 | 1.00 KiB | 113 | 0.03 MiB | 0.03 MiB |
| 1,000 | 18 | 9.00 KiB | 1,026 | 0.25 MiB | 0.26 MiB |
| 10,000 | 176 | 88.00 KiB | 10,032 | 2.45 MiB | 2.54 MiB |
| 200,000 | 3,509 | 1.71 MiB | 200,013 | 48.83 MiB | 50.54 MiB |
| 1,000,000（先跑完一支） | 17,544 | 8.57 MiB | 1,000,008 | 244.14 MiB | 252.71 MiB |

滞后 100 万条时仅链节元数据就占 8.57 MiB，已高于单个 `list` 指针数组（7.63 MiB），还多出 17,544 个 GC 容器扫描开销。大滞后分叉直接物化 `list` 或重读廉价数据源通常更优[[19]](https://docs.python.org/3/library/itertools.html)。

### 4.3 面向 CPython 3.15 的工程选型决策树

![按复用、滞后与吞吐选定列表、生成器或 itertools](assets/09-iterators-generators-yield/fig-08.svg)

- **需随机访问、排序或多轮遍历且内存放得下**：直接用 `list`/`tuple`，配合 3.15 虚拟迭代器享受零分配遍历，不用 `tee` 伪装容器。
- **单路海量流的标准拼接/切片/分批/过滤**：首选 `itertools` C 积木（48–88 B）；3.15+ 单层展平可结合 PEP 798 的 `(*chunk for chunk in chunks)`。
- **多状态业务逻辑、双向 `send`/`throw` 或持有外部句柄**：用 `def` 生成器 + `yield from`，内部 `next(it, _SENTINEL)` 守 PEP 479，外层配 `contextlib.closing()`。
- **多线程或 `python3.15t` 共享上游流**：改用 3.15 `threading.serialize_iterator` / `synchronized_iterator` / `concurrent_tee` 或有界 `queue.Queue`，不暴露裸生成器与裸 `tee`[[23]](https://docs.python.org/3/whatsnew/3.15.html)。

---

## 第 5 章 · 典型故障与公开事故：并发关闭、PEP 479 截断与 `tee` 缓冲滞留

### 5.1 【公开事故】Gradio `ChatInterface` 取消同步生成器触发 `ValueError: generator already executing`（2026 年 3 月）

- **时间与组织**：2026 年 3 月 25 日由 Hugging Face / Gradio 维护者 `hysts` 提交于 `gradio-app/gradio#13133`，次日由 PR `gradio-app/gradio#13134` 修复关闭[[24]](https://github.com/gradio-app/gradio/issues/13133)[[25]](https://github.com/gradio-app/gradio/pull/13134)。
- **线上现象**：Gradio 6.10 经 PR `#13047` 在 `ChatInterface._stream_fn` 引入 `async with aclosing(generator):`，意图修复 6.9 版取消同步流后生成器在后台空跑的问题。上线后，当同步流式生成器正阻塞于慢计算或网络 I/O（复现样例 `slow_echo` 内每步 `time.sleep(1)`）时，用户点击停止立刻触发未捕获的 `ValueError: generator already executing`[[24]](https://github.com/gradio-app/gradio/issues/13133)。
- **根因与处置**：`SyncToAsyncIterator` 在后台线程池执行 `next(self.iterator)`；工作线程阻塞期间，即便底层 I/O 释放了 GIL，生成器的 `gi_frame_state` 仍停留在 `FRAME_EXECUTING`[[1]](https://github.com/python/cpython/blob/v3.15.3/Objects/genobject.c)。事件循环取消触发 `aclose()` 直接调用 `self.iterator.close()`，正面撞上 `Objects/genobject.c:483` 的重入守卫报错。PR `#13134` 将原本位于 `safe_aclose_iterator()` 的退避重试逻辑迁入 `SyncToAsyncIterator.aclose()`（并将 `safe_aclose_iterator()` 简化为直接委派），使 `aclosing` 等所有关闭路径都能等工作线程完成当前步退出 `FRAME_EXECUTING` 后再安全关闭[[25]](https://github.com/gradio-app/gradio/pull/13134)。

### 5.2 【公开事故】Python 3.7 强制 PEP 479 引发的静默终止转崩溃：Pylint/Astroid `#2317` 与 AllenAI `bilm-tf#170`（2018–2019 年）

- **时间与组织**：2018 年 7 月 PyCQA 工具链爆发 `pylint-dev/pylint#2317`（由 `pylint-dev/astroid#598` 修复）[[26]](https://github.com/pylint-dev/pylint/issues/2317)；2019 年 2 月至 5 月艾伦人工智能研究所（AllenAI）ELMo 训练仓库爆发 `allenai/bilm-tf#170`[[27]](https://github.com/allenai/bilm-tf/issues/170)。
- **线上现象**：升级至 Python 3.7 后，两套工具在原本静默结束的旧路径上突然抛出 `RuntimeError: generator raised StopIteration`——Pylint 分析仅三层 `super().get_context_data(**kwargs)` 继承的 Django 视图即崩溃；AllenAI `bilm-tf` 运行 `bin/run_test.py` 在 `bilm/data.py` 分片加载处中断[[26]](https://github.com/pylint-dev/pylint/issues/2317)[[27]](https://github.com/allenai/bilm-tf/issues/170)。
- **根因与处置**：分别对应 PEP 479 拦截的两类根因——`astroid/arguments.py:77` 在 `_unpack_keywords()` 中裸调 `next(value.infer(context=context))` 冒泡出生成器 `_arguments_infer_argname`，而 `bilm/data.py:358` 的 `_load_random_shard()` 直接写了 `raise StopIteration`[[26]](https://github.com/pylint-dev/pylint/issues/2317)[[27]](https://github.com/allenai/bilm-tf/issues/170)。两者在 Python 3.7+ 命中 `codegen_wrap_in_stopiteration_handler` 与 `stopiteration_error()` 被显式拦断；统一将 `raise StopIteration` 改为 `return`、裸 `next()` 改为带哨兵默认值后彻底消除隐患[[9]](https://github.com/python/cpython/blob/v3.15.3/Python/codegen.c)[[10]](https://github.com/python/cpython/blob/v3.15.3/Python/intrinsics.c)。

### 5.3 【公开事故】CPython `itertools.tee` 57 槽链节延迟释放与退出段错误：`cpython#138765` 与 `cpython#115874`（2024–2025 年）

- **时间与组织**：CPython 官方仓库先后记录退出段错误 `python/cpython#115874`（2024 年 2–4 月，PR `#116204` 修复）[[29]](https://github.com/python/cpython/issues/115874) 与延迟释放事件 `python/cpython#138765`（2025 年 9 月）[[28]](https://github.com/python/cpython/issues/138765)。
- **线上现象**：`#115874` 中不到 25 行结合 `@dataclass`、`Optional` 与 `itertools.tee()` 的脚本在 Linux Python 3.12/3.13 退出时稳定触发 `SEGV`（停在 `teedataobject_clear` → `teedataobject_dealloc` → `tee_clear`）[[29]](https://github.com/python/cpython/issues/115874)；`#138765` 中开发者观测到所有 `tee` 分支同步消费完毕并 `gc.collect()` 后对象仍不回收、弱引用仍存活，导致 PyTorch CUDA 张量显存延迟释放[[28]](https://github.com/python/cpython/issues/138765)。
- **根因与处置**：`#115874` 因 3.12 堆类型退出清理顺序令 `itertoolsmodule_clear()` 抢在残留 `teedataobject` 析构前把 `ht_module` 清空，PR `#116204` 移除 `tp_dealloc` 对模块状态的访问根治；`#138765` 经 Serhiy Storchaka 与 Valgrind（0 bytes lost）确认源于 `LINKCELLS = 57` 整块引用持有机制，重型 GPU/文件句柄对象不应直接穿过 `tee`[[11]](https://github.com/python/cpython/blob/v3.15.3/Modules/itertoolsmodule.c)[[28]](https://github.com/python/cpython/issues/138765)。

### 5.4 【示意】100 万条日志四阶段 ETL 管线的四种迭代架构定量对照

以下为按机制构造的示意场景，数字为算例（全部由 `calc/09.py` 复算产出），不对应任何真实公司。

某部署在 512 MiB 容器中的日志清洗任务需处理 1,000,000 条 512 B 日志字典，经四阶段：1）解析 100 万条原始记录；2）过滤保留 50%（50 万条）；3）追加 64 B 字段生成新的 576 B 丰富字典；4）按每批 64 条打成元组写入下游（7,813 批）。四种方案的峰值工作集对照如下：

![百万日志 ETL 四种方案在峰值内存与吞吐上差两万倍](assets/09-iterators-generators-yield/fig-09.svg)

| 管线方案（`calc/09.py`） | 峰值工作集 | 相对方案 B 倍数 | 核心内存构成 | 512 MiB 容器存活表现 |
|---|---|---|---|---|
| 方案 A：四段物化 `list` | 778.20 MiB（显式 `del` 仍需 526.43 MiB） | 20,927x | 阶段 1（495.91 MiB）+ 阶段 2 指针（3.81 MiB）+ 阶段 3（278.47 MiB） | 两种写法均击穿 512 MiB 触发 OOMKilled |
| 方案 B：四段 Python 生成器 | 38.08 KiB（38,992 B） | 1.0x | 4 个 12 槽 `PyGenObject`（1,056 B）+ 1 个 64 条批元组（37,424 B）+ 1 条在途记录（512 B） | 恒定 O(batch_size)，RSS 贴近运行时基线 |
| 方案 C：`itertools` C 管线 | 37.26 KiB（38,152 B） | 0.98x | 4 个 C 迭代器（216 B）+ 同上 1 批元组与 1 条在途记录 | 恒定 O(batch_size) 且过滤/分批零 Python 帧切换 |
| 方案 D：高滞后 `tee` 双路 | 滞后 20 万：99.37 MiB；滞后 100 万：496.85 MiB | 2,672x–13,361x | 3,509–17,544 个 512 B `teedataobject`（1.71–8.57 MiB）+ 钉住记录 | 滞后 100 万叠 30 MiB 基线即越过 512 MiB 上限 |

20,927 倍的峰值工作集差额源于用 O(batch_size) 在途窗口替代阶段间全量副本；而方案 D 则说明引入 `itertools` 并不自动保底 O(1) 内存——异步调 `tee`（或 `cycle`）会静默退化成比单列表更重的隐性缓存。

---

## 第 6 章 · Runbook：迭代器泄漏、生成器关闭与流式管线上线检查

- [ ] **CI 静态拦截生成器内裸 `next()` 与 `raise StopIteration`**：执行 `ruff check --select B901,RUF` 并检索生成器内的 `raise StopIteration` 与单参 `next(`；未带哨兵默认值的 `next(it)` 或显式 `raise StopIteration` 阻断合入，改为 `next(it, _SENTINEL)` 与 `return`[[17]](https://peps.python.org/pep-0479/)[[26]](https://github.com/pylint-dev/pylint/issues/2317)。
- [ ] **持有外部句柄的生成器调用点包裹 `contextlib.closing()`**：审计包含 `open()`、数据库连接、事务或锁的生成器；存在 `break`、`islice` 或异常早退的消费点统一用 `with contextlib.closing(gen):` 确定性关闭，不依赖 `gen_finalize()`[[1]](https://github.com/python/cpython/blob/v3.15.3/Objects/genobject.c)[[20]](https://docs.python.org/3/reference/expressions.html)。
- [ ] **单测验证清理块不吞 `GeneratorExit` 且不再次 `yield`**：审计生成器中的裸 `except:`、`except BaseException:` 与 `finally:`，单测消费 1 项后调用 `gen.close()`；要求无 `RuntimeError: generator ignored GeneratorExit` 且自定义 `sys.unraisablehook` 捕获为 0[[1]](https://github.com/python/cpython/blob/v3.15.3/Objects/genobject.c)。
- [ ] **核对 Web 流式响应与 `yield` 依赖的关闭时序**：对 FastAPI/Starlette/Flask 中组合 `yield` 依赖与 `StreamingResponse` 的接口做中途断连压测；确认 FastAPI 已含 PR `#14099` 使清理延后到流结束，且断连 5 秒内连接池 `checkedout` 归零[[30]](https://github.com/fastapi/fastapi/pull/14099)。
- [ ] **异步桥接同步生成器时不跨线程直调 `close()`**：审查线程池包装同步生成器的取消逻辑（对照 Gradio `#13133`）；改为置取消标志并等工作线程离开 `FRAME_EXECUTING`（校验 `gen.gi_state != "GEN_RUNNING"` 或退避重试）后再关闭，压测中 `ValueError: generator already executing` 计数保持 0[[24]](https://github.com/gradio-app/gradio/issues/13133)[[25]](https://github.com/gradio-app/gradio/pull/13134)。
- [ ] **审计 `itertools.tee` 的滞后上限与重资源载荷**：检索全仓 `itertools.tee(`；确认上游不产出 GPU 张量、大文件 mmap 等重资源（规避 `LINKCELLS = 57` 延迟滞留），且最大滞后 $`L \times \text{record\_size}`$ 低于容器可用内存 10%，超界则改 `list` 或双次扫描[[11]](https://github.com/python/cpython/blob/v3.15.3/Modules/itertoolsmodule.c)[[28]](https://github.com/python/cpython/issues/138765)。
- [ ] **排查 `cycle`、`groupby` 与 `chain(*gen)` 三类高频误用**：核对 `cycle()` 输入规模是否超 10 万条（防 O(N) `saved` 缓存）；核对 `groupby()` 输入已按 `key` 排序且当轮消费子组；将 `chain(*huge_iter)` 替换为惰性 `chain.from_iterable(huge_iter)`[[11]](https://github.com/python/cpython/blob/v3.15.3/Modules/itertoolsmodule.c)[[19]](https://docs.python.org/3/library/itertools.html)。
- [ ] **清零对 `itertools` 迭代器的 `copy`/`pickle` 依赖（兼容 3.14+）**：在测试套件执行 `python3 -W error::DeprecationWarning -m pytest`，定位对 `itertools` 对象调用 `copy`/`deepcopy`/`pickle` 的路径，改传原始数据源参数以兼容 Python 3.14/3.15[[22]](https://docs.python.org/3/whatsnew/3.14.html)。
- [ ] **验收 CPython 3.15 虚拟迭代器与特化指令命中**：对热点函数热身 50 次后跑 `python3.15 -c "import dis; dis.dis(fn, adaptive=True, show_caches=True)"`，确认序列循环特化为 `GET_ITER_VIRTUAL` + `FOR_ITER_LIST`/`FOR_ITER_TUPLE`，生成器循环命中 `FOR_ITER_GEN` / `SEND_GEN`；未命中时排查多态容器混入[[8]](https://github.com/python/cpython/blob/v3.15.3/Python/bytecodes.c)。
- [ ] **无 GIL（`python3.15t`）多线程共享迭代器统一加并发包装**：迁往 Free-Threading 前，将跨线程共享的生成器与 `itertools` 实例替换为 Python 3.15 `threading.serialize_iterator`、`synchronized_iterator` 或 `concurrent_tee`，并在 CI 加跑 8 线程并发拉取回归[[23]](https://docs.python.org/3/whatsnew/3.15.html)。
- [ ] **升级自研 C 扩展中的 `PyIter_Next` 至 `PyIter_NextItem`**：检索扩展源码 `PyIter_Next(`；面向 Python 3.14+ 构建改用 `PyIter_NextItem(iter, &item)` 并显式分支处理 1 / 0 / -1，消除漏检 `PyErr_Occurred()` 导致的静默异常吞噬[[7]](https://github.com/python/cpython/blob/v3.15.3/Objects/abstract.c)[[22]](https://docs.python.org/3/whatsnew/3.14.html)。
- [ ] **双档规模压测验收流式管线 O(1) 峰值内存基线**：以 10 万条与 100 万条输入分别压测管线并记录峰值堆内存；要求输入放大 10 倍时峰值内存增幅低于 15%，若呈线性增长则用 `memray flamegraph --leaks` 或 `tracemalloc.take_snapshot()` 定位隐性 `list()` 物化、`cycle()` 或滞后 `tee` 分支。

---

## 延伸阅读

- **本书相邻篇目**：
  - [PY-06｜编译与虚拟机｜字节码虚拟机、零开销栈帧与异常表](./06-ceval-frames-bytecode.md) — 深入 `_PyInterpreterFrame` 连续帧栈、`co_exceptiontable` 零开销异常表与 `_PyStackRef`。
  - [PY-07｜编译与虚拟机｜PEP 659 自适应特化、Tier 2 微操作与 Copy-and-Patch JIT](./07-adaptive-specializer-jit.md) — 详述 `GET_ITER` / `FOR_ITER` / `SEND` 指令族的自适应特化与退化护栏。
  - [PY-08｜编译与虚拟机｜函数对象、闭包 Cell、绑定方法与 Vectorcall 协议](./08-functions-closures-vectorcall.md) — 对照普通函数调用帧与 `RETURN_GENERATOR` 拷贝帧的创建路径。
  - [PY-10｜语言机制与异步｜async/await、asyncio 事件循环与 Task/Future 调度](./10-coroutines-asyncio-loop.md) — 从 `PyGenObject` 走向 `PyCoroObject`、`PyAsyncGenObject`、`aclose()` 与事件循环调度。
  - [PY-11｜语言机制与异步｜ContextVar、HAMT 持久化字典与异常组传播](./11-contextvars-hamt-exceptions.md) — 剖析生成器交替挂起恢复时的异常上下文与 `ContextVar` 隔离边界。
  - [PY-13｜并发与并行｜GIL 演化、PEP 703 Free-Threading 与子解释器](./13-gil-free-threading-subinterp.md) — 了解 `Py_GIL_DISABLED` 32 B 对象头、临界区与无 GIL 运行时演进全貌。
  - [PY-17｜内存与回收｜循环垃圾回收：从三代分代到增量 GC 与无 GIL 停顿](./17-cyclic-gc-incremental.md) — 追踪未关闭生成器落入循环 GC 并延迟执行 `gen_finalize()` 的完整路径。
- **兄弟系列在线对照**：
  - [SRE-Runtime · 06 事件循环、协程与 GIL 并发陷阱](https://zyaochen.github.io/sre-runtime/06-event-loop-async-gil/) — 线上服务级流式响应、协程取消与尾延迟治理视角。
  - [Go 源码长卷](https://zyaochen.github.io/go-source-scroll/) — 对照 Go 1.23+ range-over-func 推送式迭代器与编译器闭包转换模型。
  - [Rust 源码长卷](https://zyaochen.github.io/rust-source-scroll/) — 对照 Rust 零成本静态分派 `Iterator` trait 与无栈状态机编译。

## 参考文献

[1] CPython Core Developers. CPython 3.15.3 `Objects/genobject.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Objects/genobject.c](https://github.com/python/cpython/blob/v3.15.3/Objects/genobject.c)

[2] CPython Core Developers. CPython 3.15.3 `Include/internal/pycore_genobject.h` (2026) [https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_genobject.h](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_genobject.h)

[3] CPython Core Developers. CPython 3.15.3 `Include/internal/pycore_interpframe_structs.h` (2026) [https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_interpframe_structs.h](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_interpframe_structs.h)

[4] CPython Core Developers. CPython 3.15.3 `Include/internal/pycore_frame.h` (2026) [https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_frame.h](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_frame.h)

[5] CPython Core Developers. CPython 3.15.3 `InternalDocs/generators.md` (2026) [https://github.com/python/cpython/blob/v3.15.3/InternalDocs/generators.md](https://github.com/python/cpython/blob/v3.15.3/InternalDocs/generators.md)

[6] CPython Core Developers. CPython 3.15.3 `Objects/iterobject.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Objects/iterobject.c](https://github.com/python/cpython/blob/v3.15.3/Objects/iterobject.c)

[7] CPython Core Developers. CPython 3.15.3 `Objects/abstract.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Objects/abstract.c](https://github.com/python/cpython/blob/v3.15.3/Objects/abstract.c)

[8] CPython Core Developers. CPython 3.15.3 `Python/bytecodes.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Python/bytecodes.c](https://github.com/python/cpython/blob/v3.15.3/Python/bytecodes.c)

[9] CPython Core Developers. CPython 3.15.3 `Python/codegen.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Python/codegen.c](https://github.com/python/cpython/blob/v3.15.3/Python/codegen.c)

[10] CPython Core Developers. CPython 3.15.3 `Python/intrinsics.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Python/intrinsics.c](https://github.com/python/cpython/blob/v3.15.3/Python/intrinsics.c)

[11] CPython Core Developers. CPython 3.15.3 `Modules/itertoolsmodule.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Modules/itertoolsmodule.c](https://github.com/python/cpython/blob/v3.15.3/Modules/itertoolsmodule.c)

[12] Ka-Ping Yee, Guido van Rossum. PEP 234 – Iterators (2001) [https://peps.python.org/pep-0234/](https://peps.python.org/pep-0234/)

[13] Neil Schemenauer, Tim Peters, Magnus Lie Hetland. PEP 255 – Simple Generators (2001) [https://peps.python.org/pep-0255/](https://peps.python.org/pep-0255/)

[14] Raymond Hettinger. PEP 289 – Generator Expressions (2002) [https://peps.python.org/pep-0289/](https://peps.python.org/pep-0289/)

[15] Guido van Rossum, Phillip J. Eby. PEP 342 – Coroutines via Enhanced Generators (2005) [https://peps.python.org/pep-0342/](https://peps.python.org/pep-0342/)

[16] Gregory Ewing. PEP 380 – Syntax for Delegating to a Subgenerator (2009) [https://peps.python.org/pep-0380/](https://peps.python.org/pep-0380/)

[17] Chris Angelico, Guido van Rossum. PEP 479 – Change StopIteration handling inside generators (2014) [https://peps.python.org/pep-0479/](https://peps.python.org/pep-0479/)

[18] Adam Hartz, Erik Demaine. PEP 798 – Unpacking in Comprehensions (2025) [https://peps.python.org/pep-0798/](https://peps.python.org/pep-0798/)

[19] Python Documentation. `itertools` — Functions creating iterators for efficient looping (2026) [https://docs.python.org/3/library/itertools.html](https://docs.python.org/3/library/itertools.html)

[20] Python Documentation. The Python Language Reference: Expressions (Yield expressions) (2026) [https://docs.python.org/3/reference/expressions.html](https://docs.python.org/3/reference/expressions.html)

[21] Python Documentation. What's New In Python 3.13: Generator close return value & `itertools.batched` strict (2024) [https://docs.python.org/3/whatsnew/3.13.html](https://docs.python.org/3/whatsnew/3.13.html)

[22] Python Documentation. What's New In Python 3.14: `PyIter_NextItem` & `itertools` serialization removal (2025) [https://docs.python.org/3/whatsnew/3.14.html](https://docs.python.org/3/whatsnew/3.14.html)

[23] Python Documentation. What's New In Python 3.15: PEP 798, `gi_state`, `ContextDecorator` & `threading` iterators (2026) [https://docs.python.org/3/whatsnew/3.15.html](https://docs.python.org/3/whatsnew/3.15.html)

[24] hysts (Hugging Face / Gradio). Issue #13133: `ValueError: generator already executing` when cancelling sync generators (2026) [https://github.com/gradio-app/gradio/issues/13133](https://github.com/gradio-app/gradio/issues/13133)

[25] hysts (Hugging Face / Gradio). Pull Request #13134: Fix sync generator cancel ValueError (2026) [https://github.com/gradio-app/gradio/pull/13134](https://github.com/gradio-app/gradio/pull/13134)

[26] Pylint / Astroid Contributors. Issue #2317: `RuntimeError: generator raised StopIteration` (2018) [https://github.com/pylint-dev/pylint/issues/2317](https://github.com/pylint-dev/pylint/issues/2317)

[27] AllenAI (`bilm-tf`). Issue #170: Python 3.7 - `RuntimeError: generator raised StopIteration` (2019) [https://github.com/allenai/bilm-tf/issues/170](https://github.com/allenai/bilm-tf/issues/170)

[28] Atry, Serhiy Storchaka (CPython). Issue #138765: `itertools.tee` causes memory leak by not releasing cached items once consumed by all iterators (2025) [https://github.com/python/cpython/issues/138765](https://github.com/python/cpython/issues/138765)

[29] CPython Contributors. Issue #115874: Segfaults when accessing module state in `tp_dealloc` (`itertools` `teedataobject` clear) (2024) [https://github.com/python/cpython/issues/115874](https://github.com/python/cpython/issues/115874)

[30] Sebastián Ramírez (FastAPI). Pull Request #14099: Fix support for `StreamingResponse`s with dependencies with `yield` (2025) [https://github.com/fastapi/fastapi/pull/14099](https://github.com/fastapi/fastapi/pull/14099)

---

上一篇：[PY-08｜编译与虚拟机｜函数对象、闭包 Cell、绑定方法与 Vectorcall 协议](./08-functions-closures-vectorcall.md) · [目录](./README.md) · 下一篇：[PY-10｜语言机制与异步｜async/await、asyncio 事件循环与 Task/Future 调度](./10-coroutines-asyncio-loop.md)
