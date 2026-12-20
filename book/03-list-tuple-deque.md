# PY-03｜对象与容器｜list、tuple、deque 的扩容、Timsort 与对象数组代价

> **一句话**：CPython 3.15 的三大内置顺序容器围绕指针数组、单块不可变与 64 槽双端块链三条结构分叉演进——`list` 用 1.125 倍温和扩容与 Powersort 守住通用动态场景，`tuple` 以单块布局、8 B `ob_hash` 缓存与 20 桶空闲池压低固定记录开销，`deque` 以零 `realloc` 块链保证两端常数操作；但只要装入百万级标量数值，三者都绕不开 `PyObject *` 双重间接寻址与装箱膨胀。
>
> 🎯 **这篇文档解决什么问题**：讲清 `Objects/listobject.c` 中 `((newsize + (newsize >> 3) + 6) & ~3)` 扩容与 `LIST_SMALL_ALLOCATED = 32` 缩容止抖机制，讲清 `list.sort()` 如何借五类同质比较快路径、Python 3.11 Powersort 合并树、Python 3.15 变长 `minrun` 与 `allocated = -1` 置空护栏兼顾吞吐与内存安全，讲清 `PyTupleObject` 单块哈希缓存和 `collections.deque` 64 槽居中块链的精确字节排布，并量化指针数组与 `array.array` / NumPy 的 4.06 倍内存差额，配三起公开事故、一组滑动窗口算例与 12 条 Runbook 检查项。
>
> 使用方式：适合需要优化 Python 批处理内存峰值、排查 `list.pop(0)` 尾延迟与排序退化、或评估 `list` / `tuple` / `deque` / `array.array` / NumPy 选型边界的工程师。文中源码锚定 CPython 3.15.3（LP64 标准构建，无 GIL 差异单列说明），公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

- **结论 1（`list` 温和扩容与 3.15.1 缩容止抖）**：`Objects/listobject.c` 按 `((size_t)newsize + (newsize >> 3) + 6) & ~(size_t)3` 做约 1.125 倍扩容；`append` 填满 100 万项经 86 次重分配、容量 1,056,084 槽、闲置率 5.31%（2 倍扩张最坏闲置 50.0%），累计搬移 64.43 MiB 指针（均摊 8.45 次/项）[[1]](https://github.com/python/cpython/blob/v3.15.3/Objects/listobject.c)。长度跌破半容时缩容，Python 3.15.1（`gh-158592`）补齐 `del list[index]` 缩容并用 `LIST_SMALL_ALLOCATED = 32` 跳过小列表 `realloc`[[22]](https://github.com/python/cpython/issues/158592)。
- **结论 2（`list.sort()` 由三代演进与两次形式化验证塑形）**：Timsort 围绕最小化 Python 比较次数设计，预检同质类型后切入 `unsafe_*` 快路径，并以 `allocated = -1` 置空防重入[[1]](https://github.com/python/cpython/blob/v3.15.3/Objects/listobject.c)[[3]](https://github.com/python/cpython/blob/v3.15.3/Objects/listsort.txt)。2015 年 KeY 证明揭露原 3 段栈越界缺陷（`bpo-23515`）[[16]](https://link.springer.com/chapter/10.1007/978-3-319-21690-4_16)[[17]](https://github.com/python/cpython/issues/67703)，推动 Python 3.11 切至 Munro & Wild Powersort（`bpo-34561`）[[18]](https://arxiv.org/abs/1805.04154)[[19]](https://github.com/python/cpython/issues/78742)；Python 3.15 引入变长 `minrun`（`gh-135551`）[[20]](https://github.com/python/cpython/issues/135551)，Python 3.15.1 由 Meta ATLAS Lean 揪出 `1 << ms->mr_e` 移位溢出（`gh-158486`）[[21]](https://github.com/python/cpython/issues/158486)。
- **结论 3（`tuple` 单块布局、哈希缓存与 20 桶池）**：`PyTupleObject` 内联 `ob_item[n]` 免二次堆分配；Python 3.14（`gh-131525`）新增 8 B `ob_hash` 缓存 xxHash 结果（空元组 40 B 增至 48 B，`mdp` 基准提速 86%）[[4]](https://github.com/python/cpython/blob/v3.15.3/Objects/tupleobject.c)[[5]](https://github.com/python/cpython/blob/v3.15.3/Include/cpython/tupleobject.h)[[23]](https://github.com/python/cpython/issues/131525)。空元组复用永生单例，长度 1–20 入 20 桶每桶 2,000 个的空闲池（上限 40,000 个、5.04 MiB）[[6]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_freelist_state.h)[[24]](https://github.com/python/cpython/issues/121439)，纯原子元组由 `_PyTuple_MaybeUntrack()` 摘出循环 GC。
- **结论 4（`deque` 64 槽双端块链消除头部搬移）**：`Modules/_collectionsmodule.c` 以每块 528 B（`BLOCKLEN = 64`）双向块链存数据，空实例占 760 B（232 B 头含 `freeblocks[16]` + 1 块默认节点），两端严格 $`O(1)`$[[7]](https://github.com/python/cpython/blob/v3.15.3/Modules/_collectionsmodule.c)[[9]](https://docs.python.org/3/library/collections.html)。相反，`list.pop(0)` 排空 32 万项搬移 381.47 GiB 指针，已在 2026 年引发 NLTK（`CVE-2026-126298`）与 CairoSVG（`CVE-2026-107378`）高危 DoS[[26]](https://github.com/nltk/nltk/security/advisories/GHSA-r53h-rw34-8h97)[[27]](https://github.com/Kozea/CairoSVG/security/advisories/GHSA-c3jg-qh8m-j3h2)。
- **结论 5（百万标量须跨出对象指针数组）**：LP64 标准构建存放 100 万个独立 `float` 时，`list` 占 30.95 MiB、`deque` 占 30.76 MiB、`tuple` 占 30.52 MiB（装箱 `PyFloatObject` 占 22.89 MiB）；换用 `array.array('d')` 或 `numpy.ndarray(float64)` 仅占 7.63 MiB，省 75.3% 内存（缩小 4.06 倍）且消除指针跳转与 GC 扫描[[8]](https://github.com/python/cpython/blob/v3.15.3/Modules/arraymodule.c)[[10]](https://docs.python.org/3/library/array.html)[[28]](https://numpy.org/doc/stable/user/whatisnumpy.html)。

本篇沿全书四维展开：结构维度剖开 `PyListObject` 双块头、`PyTupleObject` 单块内联与 `deque` 64 槽块链；时序维度追踪 `list_resize()` 分流、`list.sort()` 置空到 Powersort 归并与 `pop(0)` 带宽分岔；成本维度用 `calc/03.py` 复算扩容搬移、空闲池上限与百万浮点内存；演进维度串联 Timsort、Powersort、变长 `minrun`、`ob_hash` 缓存与两次形式化修复，收口于三起公开事故与 12 条 Runbook。

![CPython 顺序容器与排序的三代工程演进](assets/03-list-tuple-deque/fig-01.svg)

| 章节 | 回答的线上问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | `list` 追加为何既省内存又会偶发抖动，删元素何时才还内存 | 1.125 倍扩容、`LIST_SMALL_ALLOCATED = 32` 止抖与无 GIL QSBR | `sys.getsizeof()`、`tracemalloc` |
| 第 2 章 | `list.sort()` 为何对现实数据奇快，排序回调改列表会怎样 | 同质预检快路径、Powersort `powerloop()`、3.15 变长 `minrun`、`allocated = -1` | `timeit`、`cProfile` |
| 第 3 章 | `tuple` 为何省内存又快，`deque` 两端常数操作有何隐藏代价 | 单块 `48 + 8n` B、`ob_hash` 缓存、20 桶池、64 槽双端块链 | `gc.is_tracked()`、`sys.getsizeof()` |
| 第 4 章 | 存百万浮点为何 `list` 撑爆容器内存，何时该换 `array` 或 NumPy | 双重间接寻址、64 B 缓存行失配、五类顺序容器横向对照 | `calc/03.py`、`array.array`、`memoryview` |
| 第 5 章 | 排序算法、类型预检与 `list.pop(0)` 在真实世界酿成过哪些故障 | Timsort/Lean 形式化缺陷、`unsafe_tuple_compare` 段错误、NLTK/CairoSVG DoS | `faulthandler`、`profiling.sampling` |
| 第 6 章 | 上线前与排障时如何用量化门槛守住顺序容器的内存与复杂度 | 12 条覆盖扩容预分配、头部队列审计、排序契约与数值缓冲的检查项 | `ruff`、`memray`、`tracemalloc` |

---

## 第 1 章 · `PyListObject` 与动态扩容：`(newsize >> 3) + 6`、缩容阈值与无 GIL 数组替换

### 1.1 `PyListObject` 双块结构与空闲列表

Python 里的 `list` 本质上是一段可动态伸缩的对象指针数组，而非链表。在 LP64 标准构建（`!Py_GIL_DISABLED`）下，CPython 3.15.3 将其头部定义于 `Include/cpython/listobject.h`[[2]](https://github.com/python/cpython/blob/v3.15.3/Include/cpython/listobject.h)：

```c
// Include/cpython/listobject.h (CPython 3.15.3)
typedef struct {
    PyObject_VAR_HEAD         // 24 B: ob_refcnt_full(8) + ob_type(8) + ob_size(8)
    PyObject **ob_item;       // 8 B: 指向独立堆上的指针数组，空列表时为 NULL
    Py_ssize_t allocated;     // 8 B: ob_item 已分配槽位数（>= ob_size；排序期临时置 -1）
} PyListObject;               // 结构体本体 40 B + PyGC_Head 16 B = 56 B
```

由于 `PyList_Type` 声明了 `Py_TPFLAGS_HAVE_GC`，每个列表对象在堆上都会前置 16 B 的 `PyGC_Head`（`Include/internal/pycore_gc.h`），于是 `sys.getsizeof([])` 恒为 56 B。元素指针槽并不内联在 `PyListObject` 尾部，而是单独分配在 `ob_item` 指向的另一块连续内存区域。这种双块分离设计源于 Python 的对象标识语义：无论列表扩容、缩容多少次，外界持有的 `PyListObject *` 指针（即 `id(lst)`）都不能改变，因此只能把真正变长的指针数组放到二级堆块中按需 `realloc`[[1]](https://github.com/python/cpython/blob/v3.15.3/Objects/listobject.c)。与之相伴的固定不变量同样刻在头注释里：`0 <= ob_size <= allocated`，且当 `ob_item == NULL` 时恒有 `ob_size == allocated == 0`（除非正处于 `list.sort()` 置空期）。

![list 双块与 tuple 单块对象头字节剖面](assets/03-list-tuple-deque/fig-02.svg)

对象回收时，`list_dealloc()`（`Objects/listobject.c` 第 577 行）按逆序（`while (--i >= 0)`）递减元素引用计数以减少大列表即建即删时的分配器抖动；随即释放 `ob_item` 数组，并将 56 B 头部压入解释器 `lists` 空闲池（`Py_lists_MAXFREELIST = 80`，上限 4,480 B）[[1]](https://github.com/python/cpython/blob/v3.15.3/Objects/listobject.c)[[6]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_freelist_state.h)。空闲池只保留 56 B 头部而不滞留旧 `ob_item` 数组，且子类（`!PyList_CheckExact`）直接交回 `PyObject_GC_Del`。

### 1.2 扩容公式 `((newsize + (newsize >> 3) + 6) & ~3)` 与 1.125 倍取舍

追加元素时，`_PyList_AppendTakeRef()`（`Include/internal/pycore_list.h`）命中 `allocated > len` 即直接写入 `ob_item[len]` 并递增 `ob_size`；容量耗尽则进入 `list_resize()` 与 `py_list_resize()`（第 133 行）[[1]](https://github.com/python/cpython/blob/v3.15.3/Objects/listobject.c)：

```c
// Objects/listobject.c (CPython 3.15.3)
new_allocated = ((size_t)newsize + (newsize >> 3) + 6) & ~(size_t)3;
/* 批量扩张跨度超过预留余量时，不再额外过度分配 */
if (newsize - Py_SIZE(self) > (Py_ssize_t)(new_allocated - newsize))
    new_allocated = ((size_t)newsize + 3) & ~(size_t)3;

if (newsize == 0)
    new_allocated = 0;
```

这段位运算包含四层设计：

1. **温和增长（$`\approx 1.125\times`$）与 4 槽对齐**：`newsize >> 3` 提供约 12.5% 余量，`& ~(size_t)3` 保持 4 槽（32 B）对齐，逐项 `append` 的容量序列为 `0, 4, 8, 16, 24, 32, 40, 52, 64, 76, 92, 108, 128, 148, ...`。
2. **反过度分配保护**：对空列表大批量 `extend(range(10000))` 时，`newsize - oldsize` 大于 `new_allocated - newsize`，容量直接贴紧 `newsize` 取 4 的倍数（10,000），避免白占 12.5% 内存。
3. **已知长度精确预分配**：列表推导式、`[None] * n`、`lst.copy()` 与 `list(tuple_obj)` 调用 `list_preallocate_exact()`（第 219 行），仅做 `(size + 1) & ~(size_t)1` 偶对齐（契合 64 位 `pymalloc` 16 B 步长）而不额外过度分配[[1]](https://github.com/python/cpython/blob/v3.15.3/Objects/listobject.c)。
4. **1.125 倍 vs 2 倍定量权衡**：`calc/03.py` 模拟逐项 `append` 至 100 万项，及刚跨过 $`2^{20}`$（1,048,577 项）的表现：

| 扩容策略（`calc/03.py`） | 100 万项重分配次数 | 100 万项累计搬移指针 | 均摊搬移（次/项） | 100 万项闲置率 | 1,048,577 项最坏闲置率 |
|---|---|---|---|---|---|
| CPython 3.15.3（$`\approx 1.125\times`$） | 86 次 | 8,445,096（64.43 MiB） | 8.45 次 | 5.31%（56,084 槽） | 11.11%（1,179,652 槽） |
| 经典 2 倍扩张（起始 4 槽） | 19 次 | 1,048,572（8.00 MiB） | 1.05 次 | 4.63%（48,576 槽） | 50.00%（2,097,152 槽） |

Python 进程常驻大量中小型列表，把最坏闲置压死在 11.11%（对比 2 倍扩张的 50.0%）比省下几次 `realloc` 更利好整体 RSS；且现代分配器（如 Linux `mremap`）常可原地扩展而大幅摊薄搬移开销。对尾延迟敏感的百万级构造，优先使用推导式或预分配规避单次 8 MiB 重分配毛刺。

### 1.3 缩容条件、`LIST_SMALL_ALLOCATED = 32` 止抖与重入安全

元素减少时，`list_resize()`（第 111 行）设置半容迟滞以防在边界反复 `append` / `pop` 触发 `realloc` 抖动[[1]](https://github.com/python/cpython/blob/v3.15.3/Objects/listobject.c)：

```c
// Objects/listobject.c (CPython 3.15.3)
#define LIST_SMALL_ALLOCATED 32

static inline Py_ALWAYS_INLINE int
list_resize(PyListObject *self, Py_ssize_t newsize)
{
    Py_ssize_t allocated = self->allocated;

    if (allocated >= newsize
        && (newsize >= (allocated >> 1) || allocated <= LIST_SMALL_ALLOCATED))
    {
        assert(self->ob_item != NULL || newsize == 0);
        Py_SET_SIZE(self, newsize);
        return 0;
    }
    return py_list_resize(self, newsize);
}
```

三条源码边界值得记牢：

1. **半容迟滞与缩容免报错**：仅当 `newsize < (allocated >> 1)` 时才缩容；按 `calc/03.py` 模拟，从 1,000 项（容量 1,100 槽）逐一缩减会在长度 549、309、175、99、57、33、19 触发 7 次缩容（容量依次降至 620、352、200、116、68、40、24）。即便内存极度紧张导致缩容 `realloc` 返回 `NULL`，`py_list_resize()`（第 202 行）也只更新 `ob_size` 而绝不抛 `MemoryError`。
2. **Python 3.15.1 修补（`gh-158592`）**：Python 3.13–3.15.0 因线程安全重构拆离 `del list[index]` 导致删空 1,000 项后 `sys.getsizeof(seq)` 仍停在 8,056 B[[22]](https://github.com/python/cpython/issues/158592)。Python 3.15.1 在 `list_ass_item_lock_held()` 补回 `list_resize(a, size - 1)` 并加入 `LIST_SMALL_ALLOCATED = 32` 跳过 ≤ 32 槽小列表缩容[[15]](https://docs.python.org/3/whatsnew/3.15.html)[[22]](https://github.com/python/cpython/issues/158592)。细微差异在于：`list_pop_impl()`（第 1627 行）在 `len == 1` 时直调 `list_clear()` 将容量归零（56 B），而 `del list[-1]` 删空时停留在 24 槽（248 B）直至 `clear()` 或销毁。
3. **析构重入防线**：为防 `__del__()` 在 `Py_DECREF` 期间反向修改列表，`list_clear_impl()`（第 895 行）先置空 `ob_size`/`ob_item`/`allocated` 再递减计数；切片赋值 `list_ass_slice_lock_held()`（第 972 行）先将待删项拷入栈上 `recycle_on_stack[8]`（超 8 项临时堆分配），等列表恢复合法不变量后再统一 `Py_DECREF`[[1]](https://github.com/python/cpython/blob/v3.15.3/Objects/listobject.c)。

![list 扩缩容阈值与排序置空防重入状态机](assets/03-list-tuple-deque/fig-03.svg)

### 1.4 头部删改的 $`O(n)`$ 代价与无 GIL 构建的 `_PyListArray`

由于 `ob_item` 连续存储，尾端 `append`/`pop` 与随机下标均为 $`O(1)`$，但 `insert(0, x)`、`pop(0)`、`del lst[0]` 均须通过 `ptr_wise_atomic_memmove()` 搬移右侧全部指针，单次 $`O(n)`$[[1]](https://github.com/python/cpython/blob/v3.15.3/Objects/listobject.c)[[12]](https://wiki.python.org/moin/TimeComplexity)；在循环中用 `pop(0)` 排空 $`n`$ 项累计搬移 $`n(n - 1) / 2 = O(n^2)`$ 且全程持 GIL。

在 Free-Threading（`Py_GIL_DISABLED`）构建中，`Objects/listobject.c` 第 31 行改用带容量前缀的 `_PyListArray { Py_ssize_t allocated; PyObject *ob_item[]; }` 支持无锁并发读 `_PyList_GetItemRefNoLock()`：共享列表扩容时分配全新 `_PyListArray`、以 release 原子写切换 `ob_item`，旧数组经 `_PyMem_FreeDelayed()` 交由 QSBR 宽限期回收；写路径由每对象临界区 `Py_BEGIN_CRITICAL_SECTION(self)` 串行保护，且对共享列表的搬移退化为逐指针 release 原子写防撕裂读（详见 [PY-14](./14-brc-qsbr-critical-sections.md)）[[1]](https://github.com/python/cpython/blob/v3.15.3/Objects/listobject.c)。

---

## 第 2 章 · `list.sort()` 内核：Timsort、3.11 Powersort 合并策略与 3.15 变长 `minrun`

### 2.1 为什么 CPython 排序一切围绕「少比较」与五类预检快路径

教科书里的快速排序在 C 语言数组上极快，因为两个 `int64_t` 比较只需一条 CPU 指令。但在 Python 中，任意两个对象比较 `a < b` 都要经由 `PyObject_RichCompareBool()` 查类型槽、派发 `tp_richcompare` 甚至切入 Python 字节码执行 `__lt__`，单次比较的开销远高于复制一个 8 B 指针。2002 年 Tim Peters 在 `Objects/listsort.txt` 中明确奠定了设计纲领：不惜付出少量线性预扫描与指针搬移，千方百计榨干数据中已有的局部有序性，把比较次数压到贴近甚至远低于信息论下界 $`\lg(n!)`$，同时严格保证稳定排序（相等元素维持原相对顺序）[[3]](https://github.com/python/cpython/blob/v3.15.3/Objects/listsort.txt)[[11]](https://docs.python.org/3/howto/sorting.html)。

对照 `Objects/listsort.txt` 记录的 1,048,576 项标准基准（理论下界 $`\lg(n!) = 19,458,756`$ 次比较），Timsort 在纯随机数据（`*sort`）上仅耗 19,606,028 次比较（距信息论下界不到 0.8%，而标准三数取中快排会多比约 19%）；在「有序序列随机交换 3 对元素」（`3sort`）上仅需 1,048,958 次比较（旧 samplesort 耗 19,838,588 次，比 Timsort 多 1,791%，即 Timsort 少 94.7%）；在「有序序列随机替换 1% 元素」（`%sort`）上仅需 1,694,896 次比较（旧 samplesort 耗 19,912,134 次，比 Timsort 多 1,075%，即 Timsort 少 91.5%）[[3]](https://github.com/python/cpython/blob/v3.15.3/Objects/listsort.txt)。

在真正进入归并前，`list_sort_impl()`（`Objects/listobject.c` 第 3034 行）还会对全部键做一遍 $`O(n)`$ 同质性扫描，依据元素类型将 `ms.key_compare` 静态特化为五条快路径之一，绕过通用 `PyObject_RichCompareBool()` 分派开销[[1]](https://github.com/python/cpython/blob/v3.15.3/Objects/listobject.c)：

| 预检命中条件 | 选中的 C 比较函数 | 绕过的开销 | 源码位置 |
|---|---|---|---|
| 全为 1 字节 Latin-1 / ASCII `str` | `unsafe_latin_compare` | 直调 `memcmp(PyUnicode_DATA(v), ...)` | `Objects/listobject.c:2837` |
| 全为单机器字紧凑 `int`（`_PyLong_IsCompact`） | `unsafe_long_compare` | 直取 `_PyLong_CompactValue` 做 `v0 < w0` | `Objects/listobject.c:2861` |
| 全为 `float` | `unsafe_float_compare` | 直接比较 `PyFloat_AS_DOUBLE(v) < ...` | `Objects/listobject.c:2886` |
| 全为同类型非空 `tuple` | `unsafe_tuple_compare` | 首元素递归复用上述特化比较器 `tuple_elem_compare` | `Objects/listobject.c:2906` |
| 全为同一自定义类型且有 `tp_richcompare` | `unsafe_object_compare` | 缓存 `key_richcompare` 函数指针直接调用 | `Objects/listobject.c:2800` |

只要列表里混入一个不同类型对象（例如 `[1, 2, 3.0]` 中的 `float`），或包含任意超单字大整数 / 非 Latin-1 中文字符，预检立即降级为 `safe_object_compare`（调用 `PyObject_RichCompareBool`）。对于常见的 `list.sort(key=...)` 装饰排序（DSU 模式），CPython 会先把所有 `key` 求值存入连续数组 `keys[]`（长度小于 `MERGESTATE_TEMP_SIZE / 2 = 128` 时直接复用栈上 `ms.temparray`，免除 `malloc`），再让 `sortslice` 同步搬移 `keys` 与 `values` 两个指针数组，使每个元素只调一次 `key` 函数；若 `reverse=True`，则先将原数组原地翻转、执行稳定的正向排序后再整体翻转，既不写两套比较逻辑又完美维持相等键的原始先后顺序[[1]](https://github.com/python/cpython/blob/v3.15.3/Objects/listobject.c)。

### 2.2 自然 Run 探测、暂存区控制与 Galloping 指数搜索

Timsort 的主循环从左向右单趟扫描列表，将整个过程拆成「发现自然段（Run）→ 补齐短段 → 压栈按策略归并」三步[[3]](https://github.com/python/cpython/blob/v3.15.3/Objects/listsort.txt)：

1. **自然 Run 探测与短段补齐（`count_run()` + `binarysort()`）**：识别连续非降段或非升段；扫描降序段时遇到相等子段先局部翻转，等整段翻转时双重反转刚好还原原始顺序，并尝试衔接后续升序段[[3]](https://github.com/python/cpython/blob/v3.15.3/Objects/listsort.txt)。若自然段短于当前 `minrun`（上限 `MAX_MINRUN = 64`），则以稳定二分插入排序补齐——在 64 指针（512 B，装入 L1 缓存）内搬移极快，且把比较次数压到 $`O(\text{minrun}\log\text{minrun})`$。
2. **半量暂存区与前导剪枝（`merge_lo` / `merge_hi`）**：归并相邻两段 `A` 与 `B` 前，先以 `gallop_right` 找 `B[0]` 在 `A` 的位置、以 `gallop_left` 找 `A[-1]` 在 `B` 的位置（左段搜最右等值之后、右段搜最左等值之前，严格守住稳定性），两侧已就位区间直接跳过。随后仅拷贝较短一段入暂存区（`A <= B` 走 `merge_lo`，`A > B` 走 `merge_hi`），最坏仅占 $`\lfloor N / 2 \rfloor`$ 槽；短段不超过 `MERGESTATE_TEMP_SIZE = 256` 槽（2 KiB）时直接复用栈上 `ms.temparray[256]`。按 `calc/03.py` 复算，100 万项随机列表无 `key` 最坏占 3.81 MiB 归并暂存；传入 `key=` 时还需 7.63 MiB `keys[]` + 最坏 7.63 MiB 双列暂存（合计峰值额外约 15.26 MiB）[[1]](https://github.com/python/cpython/blob/v3.15.3/Objects/listobject.c)[[3]](https://github.com/python/cpython/blob/v3.15.3/Objects/listsort.txt)。
3. **自适应 Galloping 模式（`MIN_GALLOP = 7`）**：同一段连续胜出达 `ms->min_gallop`（初值 7）次时切入指数搜索（偏移 `1, 3, 7, ..., 2^k - 1` 定位后做 $`k - 1`$ 次二分）整块 `memcpy`。插入下标 $`i < 6`$ 时 Galloping 可能反亏（如 $`i = 2`$ 多比 33%），$`i \ge 6`$ 则恒胜；因此连续命中时递减 `min_gallop`（最低 1），失利时递增门槛以消除随机数据误触发[[3]](https://github.com/python/cpython/blob/v3.15.3/Objects/listsort.txt)。

![list.sort 预检置空与 Powersort 归并时序](assets/03-list-tuple-deque/fig-04.svg)

### 2.3 合并树调度演进：从斐波那契栈到 Python 3.11 Powersort

为了兼顾缓存热度与归并平衡，所有已扫描但尚未合并的 Run 保存在固定大小的栈 `ms.pending[MAX_MERGE_PENDING]` 中，且因稳定性约束，只允许合并栈上相邻的两段。Tim Peters 最初凭直觉设计了两条仿斐波那契栈不变式（记栈顶三段长度为 $`C, B, A`$）：要求 $`C > B + A`$ 且 $`B > A`$，以为这样能保证栈高严格不超过 85。然而 2015 年 Stijn de Gouw 等人借助 KeY 形式化验证工具证明，仅检查栈顶三段无法维持整栈不变式，构造特定段长序列可致栈深越界崩溃（第 5.1 节详述）[[16]](https://link.springer.com/chapter/10.1007/978-3-319-21690-4_16)[[17]](https://github.com/python/cpython/issues/67703)。

这场风波直接催生了算法界对最优在线归并树的研究。2018 年 J. Ian Munro 与 Sebastian Wild 在 ESA 2018 提出 Powersort[[18]](https://arxiv.org/abs/1805.04154)，随后 Tim Peters 在 `bpo-34561`（`python/cpython#78742`）实现并于 Python 3.11 正式替换掉旧的 `merge_collapse()` 合并规则[[13]](https://docs.python.org/3/whatsnew/3.11.html)[[19]](https://github.com/python/cpython/issues/78742)。

Powersort 的核心思想极为优雅：把总长为 $`n`$ 的数组想象为一棵理想二叉树，任意相邻两段（第一段起于 $`s_1`$ 长 $`n_1`$，第二段起于 $`s_2 = s_1 + n_1`$ 长 $`n_2`$）各自的中点归一化到 $`[0, 1]`$ 区间，形成半开区间：

$$
\left(\frac{s_1 + n_1 / 2}{n},\; \frac{s_2 + n_2 / 2}{n}\right]
$$

区间内唯一最小分母 $`2^L`$ 对应的整数 $`L`$，即为第一段在理想合并树里的节点深度（称作 `power`，根节点深度 1，越深越大）；等价地，$`L`$ 就是两中点二进制小数展开中首个出现差异的比特位（左端点为 0、右端点为 1）。CPython 3.15.3 的 `powerloop()` 与 `found_new_run()`（`Objects/listobject.c` 第 2680–2744 行）用纯整数移位与减法逐位模拟该除法，无需跨平台前导零指令或双倍宽整数[[1]](https://github.com/python/cpython/blob/v3.15.3/Objects/listobject.c)：

```c
// Objects/listobject.c (CPython 3.15.3)
static int
powerloop(Py_ssize_t s1, Py_ssize_t n1, Py_ssize_t n2, Py_ssize_t n)
{
    int result = 0;
    Py_ssize_t a = 2 * s1 + n1;  /* 2 * midpoint_1 */
    Py_ssize_t b = a + n1 + n2;  /* 2 * midpoint_2 */
    for (;;) {
        ++result;
        if (a >= n) { a -= n; b -= n; }
        else if (b >= n) { break; }
        a <<= 1;
        b <<= 1;
    }
    return result;
}
```

每识别出新 Run（长 $`n_2`$），`found_new_run()` 计算栈顶已有 Run 的 `power`；只要次栈顶的 `p[ms->n - 2].power > power`，便立即合并 `p[n-2]` 与 `p[n-1]`，保证栈内 `power` 自底向上严格递增（从栈顶向下看严格递减）。由此导出两项强理论保障：

- **近熵最优归并代价**：总归并元素搬移量被证明距信息熵最优解仅差线性常数项；以 `calc/03.py` 复算三段长度 `(100, 20, 10)` 为例，`powerloop` 给 `(100, 20)` 算出深度 1、给 `(20, 10)` 算出深度 3，于是优先合并较短的 `20 + 10` 再与 `100` 归并（而在对称 `(100, 20, 100)` 下两深度为 `(1, 2)`），对任意三段组合均严格最优[[3]](https://github.com/python/cpython/blob/v3.15.3/Objects/listsort.txt)[[18]](https://arxiv.org/abs/1805.04154)。
- **栈深绝对有界**：因为 `power` 严格递增且不大于 $`\lfloor \log_2 n \rfloor + 1`$，`MAX_MERGE_PENDING` 直接定为 `SIZEOF_SIZE_T * 8`（64 位平台为 64），在数学上彻底杜绝栈溢出[[1]](https://github.com/python/cpython/blob/v3.15.3/Objects/listobject.c)。

### 2.4 Python 3.15 变长 `minrun` 与 `allocated = -1` 置空护栏

解决合并树调度后，排序在随机数据上还剩最后一块短板：旧的固定 `minrun` 启发式算法在非 2 的幂长度下常留下失衡尾段。例如对长度为 $`32,769 = 2^{15} + 1`$ 的随机列表，旧算法选固定 `minrun = 33`，切出 993 段——993 既不是 2 的幂，最后一轮合并也会出现悬殊比例。

2025 年 6 月，Tim Peters 采纳 Stefan Pochmann 提出的变长 `minrun` 方案（`gh-135551`），落地于 Python 3.15[[3]](https://github.com/python/cpython/blob/v3.15.3/Objects/listsort.txt)[[15]](https://docs.python.org/3/whatsnew/3.15.html)[[20]](https://github.com/python/cpython/issues/135551)。在 `merge_init()`（第 2284 行）找到最小非负整数 `mr_e` 使 `list_size >> mr_e < MAX_MINRUN`（64），令 `mr_mask = ((Py_ssize_t)1 << ms->mr_e) - 1`，每次通过 `minrun_next()` 执行整数定点累加：

```c
// Objects/listobject.c (CPython 3.15.3)
ms->mr_current += ms->listlen;
Py_ssize_t result = ms->mr_current >> ms->mr_e;
ms->mr_current &= ms->mr_mask;
```

用 `calc/03.py` 复算两组典型长度：当 $`n = 315`$ 时，理想段长为 $`315 / 8 = 39.375`$，新算法产出恰好 8 段 `[39, 39, 40, 39, 39, 40, 39, 40]`，归并树每一层左右段长之差不超过 1（`78/79`、`157/158`）；当 $`n = 32,769`$ 时产出恰好 1,024 段（1,023 段长 32 + 1 段长 33），把原本 993 段的失衡树变成完美平衡的 2 的幂满二叉树。

与此同时，为防止用户自定义的 `key` 函数或 `__lt__` 方法在排序中途对正在排序的列表执行 `append()`、`pop()`、`clear()` 进而触发 `realloc` 造成悬垂指针段错误，`list_sort_impl()`（第 2990 行）在排序启动前先把 `saved_ob_item`、`saved_ob_size`、`saved_allocated` 存入局部 C 变量，随即把列表本体临时置空并把 `self->allocated` 设为哨兵 `-1`[[1]](https://github.com/python/cpython/blob/v3.15.3/Objects/listobject.c)[[2]](https://github.com/python/cpython/blob/v3.15.3/Include/cpython/listobject.h)。排序过程中若任何 Python 回调修改了该列表，列表的 `allocated` 会被改写为非负值；排序结束回收前第 3194 行校验 `self->allocated != -1`，一旦命中立即抛出 `ValueError: list modified during sort`，先恢复原排好序的 `saved_ob_item`，再安全释放回调期间偷偷塞进来的 `final_ob_item` 元素（哪怕排序中途比较函数抛异常，`fail:` 标签也会确保原列表是输入元素的一个合法排列，绝不丢项也不产生重复引用）。代价在于排序进行时同一列表对外暂时表现为 `[]`（`len == 0`），哪怕在无 GIL 多线程下其他线程并发查看也同样看见空列表，这是 CPython 显式声明的未定义并发视图边界。

---

## 第 3 章 · `PyTupleObject` 与 `collections.deque`：单块不可变与 64 槽双向块链

### 3.1 `PyTupleObject` 单块变长分配、永生空单例与 Python 3.14 `ob_hash` 缓存

因为元组一经创建长度不可变，CPython 不必像 `list` 那样为它准备二级堆块，而是把全部元素指针直接拼在对象结构体尾部的变长数组中（`Include/cpython/tupleobject.h`）[[5]](https://github.com/python/cpython/blob/v3.15.3/Include/cpython/tupleobject.h)：

```c
// Include/cpython/tupleobject.h (CPython 3.15.3)
typedef struct {
    PyObject_VAR_HEAD         // 24 B: ob_refcnt_full(8) + ob_type(8) + ob_size(8)
    Py_hash_t ob_hash;        // 8 B: Python 3.14 (gh-131525) 新增哈希缓存，初始 -1
    PyObject *ob_item[1];     // 变长内联数组：紧随头部连续存放 ob_size 个 PyObject*
} PyTupleObject;              // tp_basicsize = 32 B (+ 16 B PyGC_Head = 48 B), tp_itemsize = 8 B
```

单块布局带来三项直接收益：创建与销毁只需一次内存分配/释放；访问 `t[i]` 少一次 `ob_item` 指针跳转；零过度分配，长度 $`n`$ 的元组总尺寸精确为 $`48 + 8n`$ B（对比同等长度通过 `append` 构造的 `list` 省下 8 B 固定头以及全部冗余槽位）。而长度为 0 的空元组甚至零堆分配——`PyTuple_New(0)` 直接返回全局静态永生单例 `&_Py_SINGLETON(tuple_empty)`，既不进入 GC 追踪链表，也无需引用计数写竞争[[4]](https://github.com/python/cpython/blob/v3.15.3/Objects/tupleobject.c)。

一个在 Python 3.14 落地的重大变化是 `ob_hash` 缓存字段（`gh-131525`）[[14]](https://docs.python.org/3/whatsnew/3.14.html)[[23]](https://github.com/python/cpython/issues/131525)。此前（Python 3.13 及以前）`PyTupleObject` 不缓存哈希值，空元组 `sys.getsizeof(())` 为 40 B；每当复合键元组反复查 `dict`、入 `set` 或命中 `functools.lru_cache` 时，解释器都得重新遍历每个元素跑一遍基于 xxHash 素数常量的 `tuple_hash()`（`Objects/tupleobject.c` 第 372 行）[[4]](https://github.com/python/cpython/blob/v3.15.3/Objects/tupleobject.c)：

```c
// Objects/tupleobject.c (CPython 3.15.3)
Py_uhash_t acc = FT_ATOMIC_LOAD_SSIZE_RELAXED(v->ob_hash);
if (acc != (Py_uhash_t)-1) {
    return acc;                                  // 命中缓存，O(1) 返回
}
acc = _PyTuple_HASH_XXPRIME_5;
for (Py_ssize_t i = 0; i < len; i++) {
    Py_uhash_t lane = PyObject_Hash(item[i]);
    if (lane == (Py_uhash_t)-1) { /* 含不可哈希元素（如 list） */ return -1; }
    acc += lane * _PyTuple_HASH_XXPRIME_2;
    acc = _PyTuple_HASH_XXROTATE(acc);           // 64 位左旋 31 位
    acc *= _PyTuple_HASH_XXPRIME_1;
}
acc += len ^ (_PyTuple_HASH_XXPRIME_5 ^ 3527539UL);
if (acc == (Py_uhash_t)-1) acc = 1546275796;     // 避开哨兵值 -1
FT_ATOMIC_STORE_SSIZE_RELAXED(v->ob_hash, acc);
```

该实现同时由 `_Py_EnterRecursiveCall` 保护深层嵌套元组不爆 C 栈，并在无 GIL 构建中以 relaxed 原子读写消除数据竞争。2025 年 3 月 Faster CPython 团队压测证实，加上 8 B `ob_hash`（并在元组归还复用池时由 `_PyTuple_RESET_HASH_CACHE()` 重置为 `-1`）后，`pyperformance` 的 `mdp` 基准提速高达 86%，而整体 `max_rss` 几乎无可见上升，同时 `functools.lru_cache` 得以移除纯 Python `_HashedSeq` 包装类进一步减负[[23]](https://github.com/python/cpython/issues/131525)。这正是 `sys.getsizeof(())` 从 3.13 的 40 B 变为 3.14/3.15 的 48 B 的源码根因。

### 3.2 20 桶元组空闲池与 `_PyTuple_MaybeUntrack()` GC 摘除

Python 高频创建销毁长度 1–20 的短元组（多返回值、位置参数、`dict.items()`、`zip()`）。`Include/internal/pycore_freelist_state.h` 按长度设置 20 桶空闲池：`PyTuple_MAXSAVESIZE = 20`、`Py_tuple_MAXFREELIST = 2000`（Python 3.14 的 `gh-121439` 修复了长度 20 元组只进不出的边界差一缺陷）[[4]](https://github.com/python/cpython/blob/v3.15.3/Objects/tupleobject.c)[[6]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_freelist_state.h)[[24]](https://github.com/python/cpython/issues/121439)。由 `calc/03.py` 汇总，20 桶全满最多滞留 40,000 个元组、5,280,000 B（5.04 MiB），可在 `gc.collect()` 时清退；Python 3.14（`gh-126703`）另增 `list_iters` / `tuple_iters` 空闲池（各 10 槽）[[6]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_freelist_state.h)[[14]](https://docs.python.org/3/whatsnew/3.14.html)。

另一项常被低估的红利是 GC 摘除：元组不可变，构造完毕即不可能新添可变引用。`PyTuple_Pack()`、`_PyTuple_FromPairSteal()` 与 `PyTuple_FromArray()` 若确认全部元素均为非 GC 类型（`int`/`float`/`str`/`bytes`/`bool`/`None`），压根不调用 `_PyObject_GC_TRACK()`；对已追踪的嵌套元组，循环 GC 也会经 `_PyTuple_MaybeUntrack()` 复查并永久摘除[[4]](https://github.com/python/cpython/blob/v3.15.3/Objects/tupleobject.c)。而 `list` 随时可被 `append(self)` 造环，永远无法摘出 GC 扫描（见 [PY-17](./17-cyclic-gc-incremental.md)）。

### 3.3 `collections.deque`：64 槽双向块链、居中索引与 16 块内嵌池

为克服 `list` 头部 $`O(n)`$ 搬移与单节点链表 200% 链指针开销的双重短板，Raymond Hettinger 在 `Modules/_collectionsmodule.c` 中用定长块双向链表（每块 64 槽、528 B）实现 `deque`[[7]](https://github.com/python/cpython/blob/v3.15.3/Modules/_collectionsmodule.c)[[9]](https://docs.python.org/3/library/collections.html)：

```c
// Modules/_collectionsmodule.c (CPython 3.15.3)
#define BLOCKLEN 64
#define CENTER ((BLOCKLEN - 1) / 2)   // 31
#define MAXFREEBLOCKS 16

typedef struct BLOCK {
    struct BLOCK *leftlink;           // 8 B
    PyObject *data[BLOCKLEN];         // 64 * 8 B = 512 B
    struct BLOCK *rightlink;          // 8 B
} block;                              // 每块固定 528 B

struct dequeobject {
    PyObject_VAR_HEAD                 // 24 B (+ 16 B PyGC_Head = 40 B)
    block *leftblock, *rightblock;    // 16 B: 首尾块指针（永不为 NULL）
    Py_ssize_t leftindex, rightindex; // 16 B: 首尾闭区间下标 [0, 63]
    size_t state;                     // 8 B: 迭代防篡改版本号
    Py_ssize_t maxlen;                // 8 B: -1 表示无界
    Py_ssize_t numfreeblocks;         // 8 B: 已缓存空闲块数
    block *freeblocks[MAXFREEBLOCKS]; // 128 B: 内嵌 16 槽空闲块缓存
    PyObject *weakreflist;            // 8 B
};                                    // 含 PyGC_Head 共 232 B
```

![deque 用 64 槽双端块链换取两端常数增删](assets/03-list-tuple-deque/fig-05.svg)

四项关键源码细节直接影响线上内存与延迟：

1. **居中初始化（`CENTER = 31`）**：空 `deque` 预挂 1 块 528 B 节点并置 `leftindex = 32`、`rightindex = 31`，故 `sys.getsizeof(deque()) = 760 B`（为空 `list` 56 B 的 13.6 倍）；单向 `deque(range(64))` 先填满 Block 0 右半 32 槽再申请 Block 1 填左半 32 槽，共占 2 块（1,288 B）。
2. **零 `realloc` 与内嵌 `freeblocks[16]`**：满块只挂新 528 B 节点、绝不搬移既有元素；弹空块暂存至 `freeblocks[16]`（上限 8,448 B）供稳态吞吐零分配复用。需留意 `deque.__sizeof__()` 仅统计活跃块数 `(leftindex + len + 63) // 64`，不含 `freeblocks[]` 留存，且 760 B 起步基线使 `deque` 不适合存放数十万个极短列表。
3. **无分支 `maxlen` 裁剪**：`#define NEEDS_TRIM(deque, maxlen) ((size_t)(maxlen) < (size_t)(Py_SIZE(deque)))`（第 338 行）借负数转无符号得 `SIZE_MAX` 实现单条比较，超限时对端常数弹出淘汰旧项。
4. **版本号 `state`、`rotate()` 与中段 $`O(n)`$**：每次结构变更递增 `state`，迭代/搜索检出变动即抛 `RuntimeError: deque mutated during iteration`（`remove()` 第 1478 行抛 `IndexError`）；`_deque_rotate()`（第 955 行）归一至最短方向 $`[-len/2, len/2]`$ 成块拷贝并就地回收腾空的整块。但中段索引 `d[n // 2]` 需沿链表跳约 $`n / 128`$ 块（$`O(n)`$），`insert(i, x)` / `del d[i]` 亦经两次 `_deque_rotate` 完成[[7]](https://github.com/python/cpython/blob/v3.15.3/Modules/_collectionsmodule.c)[[12]](https://wiki.python.org/moin/TimeComplexity)。

---

## 第 4 章 · 对象指针数组代价：`list`/`tuple`/`deque` vs `array.array` / NumPy 与工程选型

### 4.1 双重间接寻址的硬件成本：64 B 缓存行只装 8 个指针

`list`、`tuple` 与 `deque` 在 C 层均只存放 `PyObject *` 指针数组。这种设计支持异构混装，但在百万级同质数值场景下付出三重硬件代价：

1. **装箱体积放大 3 倍以上**：LP64 标准构建下单个 `PyFloatObject` 占 24 B（无 GIL 构建下因 32 B 头涨至 40 B），加 8 B 容器指针达 32 B（无 GIL 48 B），而裸 `double` 仅 8 B。
2. **64 B 缓存行失配**：连续 `double` 数组每条 64 B 缓存行可直算 8 个值（4,096 个恰好装满 32 KiB L1d），硬件预取近 100% 命中；而 `list[float]` 拉入 1 条缓存行仅获 8 个指针，随后解引用多达 8 条离散缓存行，32 KiB L1d 甚至放不下 1,000 个分散装箱对象。
3. **引用计数与循环 GC 扫描**：切片、传参和销毁均须逐项增减计数，`list` 与 `deque` 每次回收还要经 `tp_traverse` 通扫百万指针。

标准库 `Modules/arraymodule.c` 的 `arrayobject` 构成了清晰分水岭[[8]](https://github.com/python/cpython/blob/v3.15.3/Modules/arraymodule.c)：

```c
// Modules/arraymodule.c (CPython 3.15.3)
typedef struct arrayobject {
    PyObject_VAR_HEAD                  // 24 B (+ 16 B PyGC_Head = 40 B)
    char *ob_item;                     // 8 B: 指向连续裸 C 标量数组（如 double[n]）
    Py_ssize_t allocated;              // 8 B: 已分配标量槽数
    const struct arraydescr *ob_descr; // 8 B: 类型描述符（'d' -> itemsize = 8）
    PyObject *weakreflist;             // 8 B
    Py_ssize_t ob_exports;             // 8 B: Buffer Protocol 导出视图计数
} arrayobject;                         // 含 PyGC_Head 共 80 B，零子对象指针
```

`array.array` 头部占 80 B，但 `ob_item` 紧密排列裸 C 标量、零子对象遍历，并原生支持 PEP 3118 Buffer Protocol（`memoryview(arr)` 可零拷贝透传给 `socket`、共享内存、`concurrent.interpreters` 或 NumPy）。

### 4.2 100 万个 `float64` 内存与扩展代价定量复算

利用 `calc/03.py` 按 CPython 3.15.3 结构体精确复算存放 100 万个独立 `float`（LP64 标准构建，`PyFloatObject = 24 B`）的内存占用：

| 顺序容器（`calc/03.py`） | 容器自身内存 | 100 万装箱对象 | 合计内存 | 相对 `list` 节省 | 无 GIL (`3.15t`) 额外增幅 |
|---|---|---|---|---|---|
| `list[float]`（`append` 逐项扩容） | 8.06 MiB（1,056,084 槽） | 22.89 MiB | 30.95 MiB | 基准 | +15.26 MiB（装箱对象头 +16 B） |
| `list[float]`（已知长度预分配） | 7.63 MiB（1,000,000 槽） | 22.89 MiB | 30.52 MiB | 节省 1.4% | +15.26 MiB |
| `collections.deque[float]`（15,626 块） | 7.87 MiB（每块 528 B） | 22.89 MiB | 30.76 MiB | 节省 0.6% | +15.26 MiB |
| `tuple[float]`（单块 `48 + 8n` B） | 7.63 MiB（零冗余槽） | 22.89 MiB | 30.52 MiB | 节省 1.4% | +15.26 MiB |
| `array.array('d')`（80 B 头 + `double[]`） | 7.63 MiB | 0 MiB（无装箱） | 7.63 MiB | 节省 75.3% | +0 MiB（仅头部 +16 B） |
| `numpy.ndarray(float64)`（112 B 头） | 7.63 MiB | 0 MiB（无装箱） | 7.63 MiB | 节省 75.3% | +0 MiB（仅头部 +16 B） |

可见把 `list[float]` 换成 `tuple[float]` 只省 0.43 MiB（1.4%），74%–75% 空间仍被装箱 `PyFloatObject` 吃掉；唯有切至 `array.array('d')`[[8]](https://github.com/python/cpython/blob/v3.15.3/Modules/arraymodule.c)[[10]](https://docs.python.org/3/library/array.html) 或 `numpy.ndarray`[[28]](https://numpy.org/doc/stable/user/whatisnumpy.html)，总占用才降至 7.63 MiB（省 75.3%、缩小 4.06 倍），且在 `python3.15t` 下免付每百万项 15.26 MiB 对象头增量。需区分计算边界：`array.array` 零第三方依赖、适合缓冲存储与 `memoryview` 零拷贝，但 Python `for` 逐项读取仍会临时装箱；批量求和、过滤与矩阵运算应交给 `numpy.ndarray` 走 C/SIMD 向量化。

### 4.3 五类顺序容器横向对照与工程选型决策树

![五类顺序容器在内存、缓存与操作上的四维对照](assets/03-list-tuple-deque/fig-06.svg)

![Python 顺序容器先判形态与规模再选底层结构](assets/03-list-tuple-deque/fig-07.svg)

四条落地选型准则：

1. **超 1 万项同质数值或定长字节流 → `array.array` / `memoryview` / `numpy.ndarray`**：仅缓冲存储与 IPC 零拷贝用 `array.array` + `memoryview`，批量数值运算用 `numpy.ndarray`。
2. **只读记录或 `dict` / `set` 复合键 → `tuple`**：兼得单块零冗余、1–20 桶空闲池、3.14+ 哈希缓存与纯原子免 GC 扫描。
3. **FIFO 队列、BFS 或定长滑动窗口 → `collections.deque`（配 `maxlen`）**：两端严格 $`O(1)`$ 根除头部搬移；仅在数十万微型（< 5 项）队列场景注意其 760 B 起步成本。
4. **通用可变序列、随机索引与稳定排序 → `list`**：批量构造优先推导式或预分配，远离热路径 `pop(0)` / `insert(0)`。

横向对照 [Go 源码长卷](https://zyaochen.github.io/go-source-scroll/) 与 [Rust 源码长卷](https://zyaochen.github.io/rust-source-scroll/)：Go 的 `[]float64` 与 Rust 的 `Vec<f64>` / `VecDeque<f64>` 靠静态类型单态化天然把值连续排在堆数组里；CPython 受动态 `PyObject *` 模型制约，才拆出「通用对象容器」与「紧凑数值缓冲」两套互补体系。

---

## 第 5 章 · 典型故障与公开事故：排序栈缺陷、预检段错误与 `list.pop(0)` 复杂度 DoS

### 5.1 【公开事故】从 KeY 揭露 Timsort 栈不变式缺陷（2015 年 2 月）到 Meta ATLAS Lean 揪出 3.15 Powersort 掩码溢出（2026 年 9 月）

- **时间与组织**：2015 年 2 月由荷兰 CWI、莱顿大学与达姆施塔特工大联合 EU Envisage 项目团队（Stijn de Gouw、Jurriaan Rot、Frank S. de Boer、Richard Bubel、Reiner Hähnle）公开披露并发表于 CAV 2015[[16]](https://link.springer.com/chapter/10.1007/978-3-319-21690-4_16)，Tim Peters 同月 24 日在 CPython 立案 `bpo-23515`（`python/cpython#67703`）[[17]](https://github.com/python/cpython/issues/67703)；十一年后的 2026 年 9 月 30 日，Meta ATLAS Lean 形式化验证项目（`facebookresearch/atlas-lean#8`）再次在 CPython 3.15 排序代码中发现移位溢出缺陷并提交 `python/cpython#158486`[[21]](https://github.com/python/cpython/issues/158486)。
- **2015 年 Timsort 栈缺陷与影响**：研究团队使用 KeY 演绎验证器形式化证明 OpenJDK 移植自 Python 的 `TimSort` 时，发现 `mergeCollapse()` 无法通过不变式证明——原算法只检查栈顶 3 段（记为 $`A, B, C`$）是否满足 $`A > B + C`$ 与 $`B > C`$，当栈内出现类似 `[120, 80, 25, 20, 30]` 的段长序列时，合并后两段变成 `[120, 80, 25, 50]` 再合并成 `[120, 80, 75]`，此时新栈顶虽满足局部 3 段条件，深处却已悄悄破坏不变式（$`120 \le 80 + 75`$）[[16]](https://link.springer.com/chapter/10.1007/978-3-319-21690-4_16)。在 Java 与 Android 的 `TimSort` 中，固定栈大小（例如长度 ≥ 119,151 对应栈深 40）可被构造数组直接击穿，在 6,710 万元素输入上稳定抛出 `ArrayIndexOutOfBoundsException` 崩溃；CPython 因预留了 `MAX_MERGE_PENDING = 85`（需约 $`2^{49}`$ 元素才越界）在当年物理内存上难以触发，但仍违背设计契约，Benjamin Peterson 于次日将补丁（扩检栈顶 4 段）合入 Python 2.7、3.4 与 3.5[[17]](https://github.com/python/cpython/issues/67703)。这次缺陷也推动了 Munro & Wild 提出 Powersort 以及 Python 3.11 彻底更换合并栈规则[[18]](https://arxiv.org/abs/1805.04154)[[19]](https://github.com/python/cpython/issues/78742)。
- **2026 年 3.15 Powersort 掩码溢出与修复**：Python 3.15 引入 Stefan Pochmann 变长 `minrun` 后，`merge_init()` 原写作 `ms->mr_mask = (1 << ms->mr_e) - 1;`。Meta ATLAS 团队在 Lean 中将 C 代码精确建模到机器整数位宽时立刻发现：`mr_mask` 与 `mr_e` 虽然都是 64 位 `Py_ssize_t`，但左操作数字面量 `1` 却是 32 位有符号 `int`[[21]](https://github.com/python/cpython/issues/158486)。按 `calc/03.py` 推算，一旦列表长度达到 $`64 \times 2^{30} = 2^{36} = 68,719,476,736`$ 项（仅指针数组占 512.0 GiB，在 1 TiB+ 内存服务器上已可达），`mr_e >= 31` 触发 32 位有符号移位未定义行为，在受影响架构上 `1 << ms->mr_e` 归零、`mr_mask` 变成 `-1`，导致 `minrun_next()` 彻底失灵并严重劣化排序性能[[21]](https://github.com/python/cpython/issues/158486)。该缺陷在 2026 年 10 月由 PR `#158487` / `#158869` 改为 `((Py_ssize_t)1 << ms->mr_e) - 1` 并在 Python 3.15.1 发布修复[[1]](https://github.com/python/cpython/blob/v3.15.3/Objects/listobject.c)[[15]](https://docs.python.org/3/whatsnew/3.15.html)。

![从 Timsort 栈缺陷到 Powersort 演进](assets/03-list-tuple-deque/fig-08.svg)

### 5.2 【公开事故】CPython `list.sort()` `unsafe_tuple_compare` 预检漏判引发异构列表段错误（2019 年 3 月）

- **时间与组织**：2019 年 3 月 6 日由 Lyn Levenick 报告至 CPython 问题追踪系统 `bpo-36218`（`python/cpython#80399`），3 月 7 日由 Rémi Lapeyre 与 Elliot Gorokhovsky 提交修复 PR `#12209` 并回移 Python 3.7（PR `#12532`），3 月 25 日由 Raymond Hettinger 关闭[[25]](https://github.com/python/cpython/issues/80399)。
- **线上与复现现象**：在 Python 3.7.1 与 3.7.2 的 macOS、Linux 与 Windows 发布构建中，仅需执行一行包含 3 个元素的合法 Python 代码即可稳定触发整进程段错误（`Segmentation fault: 11`），甚至不会抛出正常的 `TypeError`[[25]](https://github.com/python/cpython/issues/80399)：

```python
[(1.0, 1.0), (False, "A"), 6].sort()
```

  在调试构建中则直接触发断言失败：`Assertion failed: (v->ob_type == w->ob_type), function unsafe_tuple_compare, file Objects/listobject.c`。
- **根因与修复**：CPython 3.7 为加速元组列表排序引入了第 2.1 节所述的同质性预检循环。该循环发现首元素 `(1.0, 1.0)` 是非空元组时将 `keys_are_in_tuples` 置 1，同时记下首元素第 0 槽类型 `key_type = float`；遍历到第 2 项 `(False, "A")` 时发现 `bool != float`，把 `keys_are_all_same_type` 置 0 后立刻 `break` 提前跳出了循环——压根没检查到第 3 项整数 `6` 不是元组，导致 `keys_are_in_tuples` 保持为 1，最终错误地将 `ms.key_compare` 设为假定「所有元素都是 `PyTupleObject`」的 `unsafe_tuple_compare`，解引用整数 `6` 的不存在字段直接踩空崩溃[[25]](https://github.com/python/cpython/issues/80399)。修复逻辑如今回荡在 CPython 3.15.3 `Objects/listobject.c` 第 3066–3070 行的明确注释中：`if (!keys_are_in_tuples) break;`——当候选模式是元组列表时，即便首槽类型不一致，也绝不能提前跳出，必须扫完整个列表确认每一项都是非空元组后才允许启用 `unsafe_tuple_compare`[[1]](https://github.com/python/cpython/blob/v3.15.3/Objects/listobject.c)。这起事故清楚警示了「为了省比较而绕过动态类型检查」的边界风险。

### 5.3 【公开事故】NLTK（`CVE-2026-126298`）与 CairoSVG（`CVE-2026-107378`）因 `list.pop(0)` 引发高危 $`O(n^2)`$ CPU DoS（2026 年 9–11 月）

- **时间与组织**：2026 年 9 月 7 日 Kozea CairoSVG 发布安全通告 `GHSA-c3jg-qh8m-j3h2`（`CVE-2026-107378`，CVSS v4.0 评分 8.7 高危，修复版本 `2.9.1`）[[27]](https://github.com/Kozea/CairoSVG/security/advisories/GHSA-c3jg-qh8m-j3h2)；2026 年 10 月 26 日（11 月中旬公开分配 CVE）NLTK 发布安全通告 `GHSA-r53h-rw34-8h97`（`CVE-2026-126298`，CVSS v3.1 评分 7.5 高危，修复版本 `3.10.4`）[[26]](https://github.com/nltk/nltk/security/advisories/GHSA-r53h-rw34-8h97)。
- **故障机制与实测数据**：两起漏洞相隔仅数周，均属于 CWE-407（低效算法复杂度），且都在对外暴露的解析渲染热路径中误用 `list.pop(0)` 排空不受控长度的列表：
  1. **NLTK `Tree.chomsky_normal_form()`**：在 `nltk/tree/transforms.py` 的默认右因子二元化分支中，循环对节点的 $`N`$ 个子节点反复执行 `curNode[0:] = [nodeCopy.pop(0), newNode]`（而左因子对照分支使用尾部 `nodeCopy.pop()` 为 $`O(1)`$）。通告附带的实测基准显示：面对宽扁句法树 `"(S " + "(A a)" * N + ")"`，右因子耗时随规模超线性攀升——$`N = 80,000`$ 耗时 1.972 s，$`N = 160,000`$ 耗时 5.004 s（2.54 倍），$`N = 320,000`$（约 1.5 MB 文本输入）耗时 14.518 s（再翻 2.90 倍），且彻底绕过 NLTK 仅包裹正则匹配的超时护栏；对照的左因子 `pop()` 分支在 80k / 160k / 320k 依次为 1.399 s / 2.731 s / 5.379 s，严格呈线性增长[[26]](https://github.com/nltk/nltk/security/advisories/GHSA-r53h-rw34-8h97)。按 `calc/03.py` 复算，仅 `list.pop(0)` 一项在排空 320,000 个元素时就要累计搬移 51,199,840,000 次指针，等价于在单核内存总线上硬拖 381.47 GiB 数据。NLTK PR `#3909` 将该列表替换为 `collections.deque` + `deque.popleft()` 并增设 `MAX_TREE_DEPTH` 深度护栏根治。
  2. **CairoSVG `draw_markers()` 与 `<path>` 解析**：在 `cairosvg/path.py` 中，标记渲染通过 `while node.vertices: ... node.vertices.pop(0)` 排空顶点 `list`，与路径字符串反复切片叠加形成双重 $`O(n^2)`$ 热点。在 `cairosvg 2.9.0` 的 `svg2png` PoC 中：50,000 段路径（244 KB SVG）耗时 1.14 s，100,000 段（488 KB）耗时 4.36 s，200,000 段（约 960 KB、不足 1 MiB）升至约 18 s（段数翻倍、耗时增约 4 倍），足以用不足 1 MiB 的头像或图标 SVG 拖死整台在线渲染 Worker[[27]](https://github.com/Kozea/CairoSVG/security/advisories/GHSA-c3jg-qh8m-j3h2)。CairoSVG `2.9.1`（commit `a4d585eb`）将顶点队列迁至 `collections.deque` + `popleft()` 并改用正则迭代器消除切片重扫。

### 5.4 【示意】实时指标滑动窗口服务误用 `list.pop(0)` 与装箱浮点的双重瓶颈

以下为按机制构造的示意场景，数字为算例（全部由 `calc/03.py` 复算产出），不对应任何真实公司。

某单进程实时指标聚合 Worker 维护 16 个指标分片，每个分片保留最近 $`W = 200,000`$ 条 `float` 采样点（总计 320 万条活跃样本），总写入速率 4,000 次/秒（每分片 250 次/秒）。三种容器实现方案定量对照如下：

| 方案实现（`calc/03.py`） | 单次淘汰搬移量 | 4,000 次/秒内存带宽 | 单核 `memmove` CPU 占比（按 20 GiB/s 估） | 16 分片总内存（320 万样本） |
|---|---|---|---|---|
| 方案 A：`list` + `pop(0)` + `append(x)` | 1.53 MiB（199,999 指针） | 5.96 GiB/s | 298.0 ms/s（约占满 30% 单核且全程持 GIL） | 98.02 MiB |
| 方案 B：`collections.deque(maxlen=200_000)` | 0 B（`NEEDS_TRIM` 常数出队） | ~0 GiB/s | < 1 ms/s（零搬移） | 98.43 MiB |
| 方案 C：`array.array('d')` 环形缓冲（写游标取模） | 0 B（原地覆盖 8 B `double`） | ~0 GiB/s | < 1 ms/s（零搬移 + 零 GC 扫描） | 24.42 MiB（省 75.1%） |

![list.pop(0) 线性搬移与 deque 出队时序对照](assets/03-list-tuple-deque/fig-09.svg)

方案 A 暴露了生产中最隐蔽的组合故障：单条写入的 `list.pop(0)` 在测试集 $`W = 1,000`$ 时仅搬移 8 KiB 毫无感知，上线后窗口扩至 200,000 时，每秒 4,000 次淘汰就在 C 层 `ptr_wise_atomic_memmove()` 里默默吞掉 5.96 GiB/s 内存带宽、烧掉近 30% 单核时间，且因该 C 循环全程持有 GIL，同步把同进程内其余请求拖入护航排队（见 [PY-13](./13-gil-free-threading-subinterp.md)）；切至方案 B 立刻抹平 CPU 带宽毛刺，而对内存敏感的数值服务进一步改用方案 C（定长 `array.array('d')` 环形缓冲或 NumPy 环）后，16 分片常驻内存从 98.02 MiB 压低至 24.42 MiB，直接释放 75.1% 堆空间并彻底摘除循环 GC 遍历负担。

---

## 第 6 章 · Runbook：顺序容器内存预算、排序健壮性与队列复杂度检查

- [ ] **静态扫描并清零循环内的 `list.pop(0)` 与 `list.insert(0, ...)`**：在代码库执行 `grep -rnE '\.(pop\(0\)|insert\(0,' src/` 或接入 `ruff` 静态规则检查，重点排查处理外部用户输入（XML/SVG/树/JSON 列表）的循环；凡队列规模可能超过 1,000 项处一律改用 `collections.deque` 的 `popleft()` / `appendleft()`，防止 CWE-407 算法复杂度 DoS[[26]](https://github.com/nltk/nltk/security/advisories/GHSA-r53h-rw34-8h97)[[27]](https://github.com/Kozea/CairoSVG/security/advisories/GHSA-c3jg-qh8m-j3h2)。
- [ ] **审计有界滑动窗口的容器实现**：检查缓存窗口、限流队列与指标滑窗是否手动维护 `if len(buf) > N: buf.pop(0)`；窗口大小超过 1,000 时，异构对象改用 `collections.deque(maxlen=N)` 借 C 层 `NEEDS_TRIM` 零搬移裁剪，纯数值样本改用 `array.array('d')` 或 `numpy.ndarray` 环形缓冲[[7]](https://github.com/python/cpython/blob/v3.15.3/Modules/_collectionsmodule.c)[[10]](https://docs.python.org/3/library/array.html)。
- [ ] **核查百万级数值集合的装箱内存膨胀**：通过 `python3 -X tracemalloc=5` 或 `memray` 抽样常驻内存，若单进程持有超 100 万个 `float` / `int` 且以 `list` / `tuple` 存放（每百万 `float` 约占 30.5–31.0 MiB，在 `3.15t` 下再增 15.26 MiB），迁移至 `array.array` 或 `numpy.ndarray` 将单百万项压回 7.63 MiB 级[[8]](https://github.com/python/cpython/blob/v3.15.3/Modules/arraymodule.c)[[28]](https://numpy.org/doc/stable/user/whatisnumpy.html)。
- [ ] **避免对百万个微型序列滥用 `collections.deque`**：审计进程内活跃 `deque` 实例数量；因每个空 `deque` 起步即占 760 B（含 528 B 默认块，是空 `list` 56 B 的 13.6 倍），当对象数超 10 万且平均长度小于 8 时，优先改用 `list` 或 `tuple` 以避免仅容器骨架就吃掉超 70 MiB 内存[[7]](https://github.com/python/cpython/blob/v3.15.3/Modules/_collectionsmodule.c)。
- [ ] **核验 `del list[index]` 缩容行为与小版本基线**：在 Python 3.13–3.15.0 环境下执行 `python3 -c "import sys; s=list(range(10000)); [s.__delitem__(-1) for _ in range(10000)]; print(sys.getsizeof(s))"`；若输出仍为 80,056 B 而非 248 B 或 56 B，说明受 `gh-158592` 影响，批量清空改用 `s.clear()` 或升级至 Python 3.15.1+[[22]](https://github.com/python/cpython/issues/158592)。
- [ ] **校验 `deque` 中段索引与高频切片误用**：排查热路径中是否存在 `d[len(d) // 2]`、`d.insert(mid, x)` 或 `itertools.islice(d, k, k+1)` 的高频随机访问；若随机下标占比超过总操作的 20% 且队列长超 10,000 项（单次跳块达数十次），改用支持 $`O(1)`$ 索引的环形 `list` 或分段缓冲[[7]](https://github.com/python/cpython/blob/v3.15.3/Modules/_collectionsmodule.c)[[12]](https://wiki.python.org/moin/TimeComplexity)。
- [ ] **利用已知长度预分配压降列表构造搬移**：在热路径批量构建超 10 万项的 `list` 时，优先使用列表推导式、`list(iterable)` 或 `[None] * n` 触发 `list_preallocate_exact()`，消除 80+ 次 `py_list_resize()` 重分配与约 5%–11% 的闲置槽位[[1]](https://github.com/python/cpython/blob/v3.15.3/Objects/listobject.c)。
- [ ] **只读常驻表与复合哈希键统一改用 `tuple` 并核验 GC 摘除**：在启动加载完毕后对千万级只读查找记录执行 `gc.is_tracked(sample_tuple)` 检查；确保记录仅含不可变原子字段（`int`/`str`/`float`/`bytes`）返回 `False`，既命中 3.14+ `ob_hash` 缓存，又将该批对象彻底移出循环 GC 扫描[[4]](https://github.com/python/cpython/blob/v3.15.3/Objects/tupleobject.c)[[23]](https://github.com/python/cpython/issues/131525)。
- [ ] **为 `list.sort()` 保持键类型同质以命中 C 特化比较器**：用 `timeit` 对热路径排序做前后对照；若待排序列表混入 `int` 与 `float`、或混入 `None` 与 `str`，先在 `key=` 阶段统一为纯 `float`、紧凑 `int` 或 1 字节 ASCII 键，使预检命中 `unsafe_float_compare` / `unsafe_long_compare` / `unsafe_latin_compare`[[1]](https://github.com/python/cpython/blob/v3.15.3/Objects/listobject.c)。
- [ ] **预留超大 `list.sort(key=...)` 的峰值暂存内存**：对超过 500 万项的列表执行带 `key=` 的排序前，按「`keys[]` 占 $`8N`$ B + 最坏归并暂存占 $`8N`$ B（合计每百万项约 15.26 MiB）」核算容器内存水位；内存紧张时分块排序再走 `heapq.merge()` 流式归并，避免触发容器 OOMKilled[[3]](https://github.com/python/cpython/blob/v3.15.3/Objects/listsort.txt)。
- [ ] **禁止排序回调访问或修改目标列表**：在自定义 `__lt__`、`key` 函数或多线程共享列表场景下做并发审计；若业务日志出现 `ValueError: list modified during sort` 或并发线程读到偶发 `len(lst) == 0`，确认系 `list_sort_impl()` 的 `allocated = -1` 置空护栏触发，改用 `sorted(lst.copy())` 隔离排序视图[[1]](https://github.com/python/cpython/blob/v3.15.3/Objects/listobject.c)。
- [ ] **监控高水位任务后的空闲池与大块留存**：在批处理峰值结束并释放数百万个短元组后，若需立即压低常驻 RSS（20 桶元组池上限 5.04 MiB，单个大 `deque` 内嵌空闲块上限 8,448 B），显式执行一次 `gc.collect()` 清理各解释器 freelist，并结合 `tracemalloc.take_snapshot()` 比对真实对象留存[[6]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_freelist_state.h)[[7]](https://github.com/python/cpython/blob/v3.15.3/Modules/_collectionsmodule.c)。

---

## 延伸阅读

- **本书相邻篇目**：
  - [PY-01｜对象与容器｜PyObject、PyTypeObject、属性查找与描述符协议](./01-pyobject-type-descriptor.md) — `PyObject_VAR_HEAD`、`PyGC_Head` 与无 GIL 32 B 对象头基础。
  - [PY-02｜对象与容器｜int、float、str 与 bytes 的内存布局与驻留](./02-int-float-str-bytes.md) — `PyFloatObject`（24 B）、紧凑 `PyLongObject` 与 `memoryview` 零拷贝机制。
  - [PY-04｜对象与容器｜dict、set 与 frozendict：紧凑哈希、键共享与插入保序](./04-dict-set-frozendict.md) — `tuple` 缓存的 `ob_hash` 如何直接服务开放寻址哈希表查找。
  - [PY-13｜并发与并行｜GIL 演化、PEP 703 Free-Threading 与子解释器](./13-gil-free-threading-subinterp.md) — 持 GIL 的长耗时 `memmove` 为何引发 I/O 护航，以及 `3.15t` 对象头翻倍代价。
  - [PY-14｜并发与并行｜无 GIL 内部基石：偏向引用计数、QSBR 与细粒度临界区](./14-brc-qsbr-critical-sections.md) — `_PyListArray` 与 `_PyMem_FreeDelayed()` QSBR 延迟回收的底层实现。
  - [PY-17｜内存与回收｜循环垃圾回收：从三代分代到增量 GC 与无 GIL 停顿](./17-cyclic-gc-incremental.md) — `_PyTuple_MaybeUntrack()` 如何帮百万级只读元组跳过循环 GC 扫描。
  - [PY-20｜生态、扩展与诊断｜C API、Stable ABI（abi3 / abi3t）、Buffer 协议与 Rust/C++ 扩展](./20-c-api-abi3-pyo3-extensions.md) — `array.array` 与 NumPy 共享内存所依赖的 PEP 3118 `Py_buffer` 协议。
- **兄弟系列在线对照**：
  - [SRE-Runtime · 03 Python 与 Node.js/V8 内存运维](https://zyaochen.github.io/sre-runtime/03-python-node-memory-gc/) — 容器内存水位、RSS 碎片与线上 OOM 治理视角。
  - [Go 源码长卷](https://zyaochen.github.io/go-source-scroll/) — 对照 Go slice 的值类型连续存储与平滑扩容策略。
  - [Rust 源码长卷](https://zyaochen.github.io/rust-source-scroll/) — 对照 Rust `Vec<T>` 与 `VecDeque<T>` 的零装箱单态化内存布局。

## 参考文献

[1] CPython Core Developers. CPython 3.15.3 `Objects/listobject.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Objects/listobject.c](https://github.com/python/cpython/blob/v3.15.3/Objects/listobject.c)

[2] CPython Core Developers. CPython 3.15.3 `Include/cpython/listobject.h` (2026) [https://github.com/python/cpython/blob/v3.15.3/Include/cpython/listobject.h](https://github.com/python/cpython/blob/v3.15.3/Include/cpython/listobject.h)

[3] Tim Peters & CPython Core Developers. CPython 3.15.3 `Objects/listsort.txt` (2026) [https://github.com/python/cpython/blob/v3.15.3/Objects/listsort.txt](https://github.com/python/cpython/blob/v3.15.3/Objects/listsort.txt)

[4] CPython Core Developers. CPython 3.15.3 `Objects/tupleobject.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Objects/tupleobject.c](https://github.com/python/cpython/blob/v3.15.3/Objects/tupleobject.c)

[5] CPython Core Developers. CPython 3.15.3 `Include/cpython/tupleobject.h` (2026) [https://github.com/python/cpython/blob/v3.15.3/Include/cpython/tupleobject.h](https://github.com/python/cpython/blob/v3.15.3/Include/cpython/tupleobject.h)

[6] CPython Core Developers. CPython 3.15.3 `Include/internal/pycore_freelist_state.h` (2026) [https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_freelist_state.h](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_freelist_state.h)

[7] Raymond Hettinger & CPython Core Developers. CPython 3.15.3 `Modules/_collectionsmodule.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Modules/_collectionsmodule.c](https://github.com/python/cpython/blob/v3.15.3/Modules/_collectionsmodule.c)

[8] CPython Core Developers. CPython 3.15.3 `Modules/arraymodule.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Modules/arraymodule.c](https://github.com/python/cpython/blob/v3.15.3/Modules/arraymodule.c)

[9] Python Documentation. `collections` — Container datatypes (2026) [https://docs.python.org/3/library/collections.html](https://docs.python.org/3/library/collections.html)

[10] Python Documentation. `array` — Efficient arrays of numeric values (2026) [https://docs.python.org/3/library/array.html](https://docs.python.org/3/library/array.html)

[11] Python Documentation. Sorting Techniques (2026) [https://docs.python.org/3/howto/sorting.html](https://docs.python.org/3/howto/sorting.html)

[12] Python Wiki. TimeComplexity (2026) [https://wiki.python.org/moin/TimeComplexity](https://wiki.python.org/moin/TimeComplexity)

[13] Python Documentation. What's New In Python 3.11 (2022) [https://docs.python.org/3/whatsnew/3.11.html](https://docs.python.org/3/whatsnew/3.11.html)

[14] Python Documentation. What's New In Python 3.14 (2025) [https://docs.python.org/3/whatsnew/3.14.html](https://docs.python.org/3/whatsnew/3.14.html)

[15] Python Documentation. What's New In Python 3.15 (2026) [https://docs.python.org/3/whatsnew/3.15.html](https://docs.python.org/3/whatsnew/3.15.html)

[16] Stijn de Gouw, Jurriaan Rot, Frank S. de Boer, Richard Bubel, Reiner Hähnle. OpenJDK's Java.utils.Collection.sort() Is Broken: The Good, the Bad and the Worst Case, CAV 2015 LNCS 9206 pp. 273–289 (2015) [https://link.springer.com/chapter/10.1007/978-3-319-21690-4_16](https://link.springer.com/chapter/10.1007/978-3-319-21690-4_16)

[17] Tim Peters (CPython). Issue #67703 (bpo-23515): Bad logic in timsort's merge_collapse (2015) [https://github.com/python/cpython/issues/67703](https://github.com/python/cpython/issues/67703)

[18] J. Ian Munro, Sebastian Wild. Nearly-Optimal Mergesorts: Fast, Practical Sorting Methods That Optimally Adapt to Existing Runs, ESA 2018 (2018) [https://arxiv.org/abs/1805.04154](https://arxiv.org/abs/1805.04154)

[19] Tim Peters (CPython). Issue #78742 (bpo-34561): Replace list sorting merge_collapse()? (2018–2021) [https://github.com/python/cpython/issues/78742](https://github.com/python/cpython/issues/78742)

[20] Tim Peters (CPython). Issue #135551: Change how sorting picks minimum run length (2025) [https://github.com/python/cpython/issues/135551](https://github.com/python/cpython/issues/135551)

[21] Neel Somani, Meta ATLAS Lean Team (CPython). Issue #158486: list.sort() minrun computation is incorrect for very large lists on some architectures (2026) [https://github.com/python/cpython/issues/158486](https://github.com/python/cpython/issues/158486)

[22] CPython Contributors. Issue #158592: `del list[index]` never reallocates the array (2026) [https://github.com/python/cpython/issues/158592](https://github.com/python/cpython/issues/158592)

[23] Michael Droettboom (CPython). Issue #131525: Caching the tuple hash calculation speeds up some code significantly (2025) [https://github.com/python/cpython/issues/131525](https://github.com/python/cpython/issues/131525)

[24] CPython Contributors. Issue #121439: PyTupleObjects with an ob_size of 20 are not reused (2024) [https://github.com/python/cpython/issues/121439](https://github.com/python/cpython/issues/121439)

[25] Lyn Levenick, Rémi Lapeyre, Raymond Hettinger (CPython). Issue #80399 (bpo-36218): .sort() segfaults consistently on crafted input (2019) [https://github.com/python/cpython/issues/80399](https://github.com/python/cpython/issues/80399)

[26] NLTK Security Advisory. GHSA-r53h-rw34-8h97 (CVE-2026-126298): Quadratic-time CPU denial of service in NLTK Tree.chomsky_normal_form right-factor binarization via list.pop(0) (2026) [https://github.com/nltk/nltk/security/advisories/GHSA-r53h-rw34-8h97](https://github.com/nltk/nltk/security/advisories/GHSA-r53h-rw34-8h97)

[27] Kozea CairoSVG Security Advisory. GHSA-c3jg-qh8m-j3h2 (CVE-2026-107378): Quadratic-time DoS parsing a crafted SVG path in CairoSVG (2026) [https://github.com/Kozea/CairoSVG/security/advisories/GHSA-c3jg-qh8m-j3h2](https://github.com/Kozea/CairoSVG/security/advisories/GHSA-c3jg-qh8m-j3h2)

[28] NumPy Developers. What is NumPy? — NumPy v2.5 Manual (2026) [https://numpy.org/doc/stable/user/whatisnumpy.html](https://numpy.org/doc/stable/user/whatisnumpy.html)

---

上一篇：[PY-02｜对象与容器｜int、float、str 与 bytes 的内存布局与驻留](./02-int-float-str-bytes.md) · [目录](./README.md) · 下一篇：[PY-04｜对象与容器｜dict、set 与 frozendict：紧凑哈希、键共享与插入保序](./04-dict-set-frozendict.md)
