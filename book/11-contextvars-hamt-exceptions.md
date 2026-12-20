# PY-11｜语言机制与异步｜ContextVar、HAMT 持久化字典与异常组传播

> **一句话**：单线程并发运行数千协程后，`threading.local` 与单异常栈模型同时失效，CPython 3.15 用不可变 32 路 HAMT 支撑 $`O(1)`$ 上下文快照（PEP 567），用可递归分裂的树状 `BaseExceptionGroup` 与 `except*` 承接并发多路失败（PEP 654），并在 `__traceback__` 与 GC 边界补齐断链与引用计数防线。
>
> 🎯 **这篇文档解决什么问题**：讲清 `Python/hamt.c` 如何用位图压缩与 16 项阈值平衡 $`O(1)`$ 拷贝与 $`O(\log_{32} N)`$ 路径复制，讲清 `Python/context.c` 的版本化单槽缓存、Token 跨界校验与 Python 3.14 新增上下文管理器及线程继承开关，拆解 `Python/traceback.c` 与 `Objects/exceptions.c` 中 `__traceback__` 持帧闭环与 `CHECK_EG_MATCH` / `_PyExc_PrepReraiseStar` 字节码拆分重组内核，并结合三起公开事故与可复算算例落到 12 条上线检查项。
>
> 使用方式：适合排查异步追踪上下文丢失或 Token 重置异常、定位异常处理链引发的 Worker RSS 缓慢爬升、以及迁移至 `asyncio.TaskGroup` 与 `except*` 的后端与基础设施工程师。文中源码锚定 CPython 3.15.3，公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

- **结论 1（32 路 HAMT 用结构共享换来 $`O(1)`$ 异步快照）**：PEP 567 在 `Python/hamt.c` 实现不可变 32 路哈希数组映射树，以 32 位异或折叠哈希每 5 位切分一层、最大树深 `_Py_HAMT_MAX_TREE_DEPTH = 8`[[1]](https://github.com/python/cpython/blob/v3.15.3/Python/hamt.c)[[2]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_hamt.h)[[5]](https://peps.python.org/pep-0567/)。`copy_context()` 仅分配一个 64 B `PyContext`（优先取自 255 槽 freelist）并对根节点引用计数加 1；1,000 个活跃 `ContextVar`、10,000 并发 Task 下，纯拷贝仅占 0.61 MiB（相对浅拷 `dict` 的 248.26 MiB 节省 99.75%），每 Task 修改 1 个变量也仅占 7.55 MiB（节省 96.96%）。
- **结论 2（`ContextVar` 单槽缓存与三大传播边界）**：标准 GIL 构建在 `PyContextVar`（80 B）内嵌 `var_cached` / `var_cached_tsid` / `var_cached_tsver` 单槽缓存，命中同线程同版本号时绕过 HAMT；无 GIL 构建（`Py_GIL_DISABLED`）则在编译期移除该缓存固定查树[[7]](https://github.com/python/cpython/blob/v3.15.3/Python/context.c)[[8]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_context.h)。跨界断点集中在三处：`ThreadPoolExecutor` 不自动继承上下文（需用 `asyncio.to_thread()` 或 `copy_context().run`）、PEP 568 延期导致异步生成器提前 `break` 时延后至 GC 在异上下文触发 `Token` 重置报 `ValueError`[[6]](https://peps.python.org/pep-0568/)[[25]](https://github.com/open-telemetry/opentelemetry-python/issues/2606)[[26]](https://github.com/python/cpython/issues/118944)，以及 Python 3.14 `sys.flags.thread_inherit_context` 在 GIL 构建默认 `0`（不继承）、无 GIL 构建默认 `1`（继承）[[12]](https://docs.python.org/3/whatsnew/3.14.html)。
- **结论 3（`__traceback__` 持帧闭环是长驻服务隐性 OOM 源头）**：异常展开栈时 `PyTraceBack_Here()` 物化每层 `PyFrameObject`，通过 `tb_frame` 强引用全部局部变量；异常一旦进入队列、缓存、`Future._exception` 或 `__context__` / `__cause__` 链，单条 2,584 B 元数据即可钉死 2 MiB 乃至 100 MiB 载荷[[13]](https://github.com/python/cpython/blob/v3.15.3/Python/traceback.c)[[18]](https://peps.python.org/pep-3134/)。仅清主异常而遗漏 `__context__` 链，或在老版本提前访问 `f_locals`，仍会持续推高 Worker RSS[[22]](https://docs.python.org/3/library/traceback.html)[[23]](https://github.com/python/cpython/issues/113939)[[27]](https://github.com/celery/celery/issues/8882)。
- **结论 4（PEP 654 异常组以递归分裂与叶子投影改写捕获协议）**：`BaseExceptionGroup`（112 B）与 `ExceptionGroup`（128 B）以只读元组 `excs` 表达并发失败树，全部子异常均属 `Exception` 时自动收窄为 `ExceptionGroup`[[14]](https://github.com/python/cpython/blob/v3.15.3/Objects/exceptions.c)[[19]](https://peps.python.org/pep-0654/)。`try/except*` 编译为 `CHECK_EG_MATCH` 循环调用 `split()`，收尾经 `PREP_RERAISE_STAR` 按叶子指针 ID 投影还原原始嵌套树，同时禁止 `except* ExceptionGroup`[[15]](https://github.com/python/cpython/blob/v3.15.3/Python/ceval.c)[[16]](https://github.com/python/cpython/blob/v3.15.3/Python/codegen.c)。
- **结论 5（三类公开事故给出直接防线）**：Datadog `dd-trace-py` 把 `Token` 塞回同 `ContextVar` 字典触发 CPython HAMT 分配期 GC 重入段错误（`cpython#148891`，3.15.3 已补强引用）[[24]](https://github.com/python/cpython/issues/148891)；Celery `#8882` 与 `aiohttp#10535` 暴露追踪链滞留导致的 Worker OOM 与流式连接泄漏[[27]](https://github.com/celery/celery/issues/8882)[[28]](https://github.com/aio-libs/aiohttp/issues/10535)；Starlette `#2893` 与 PR `#3341` 揭示 `except` 块内折叠异常组会造出 `exc.__context__ -> BaseExceptionGroup -> exc` 自引用环[[29]](https://github.com/Kludex/starlette/issues/2893)[[30]](https://github.com/Kludex/starlette/pull/3341)。

本篇沿全书四维展开：结构维度拆解 HAMT 三类节点、`PyContext`/`PyContextVar`/`PyContextToken`、`PyBaseExceptionGroupObject` 与 `PyTracebackObject` 的 LP64 排布；时序维度追踪版本号单槽缓存、异步生成器延后 GC 拦截及 `except*` 字节码状态流转；成本维度量化 10,000 并发 Task 下 HAMT 与 `dict.copy()` 交叉点、清帧释放率与 `split()` 遍历量；演进维度贯通 PEP 3110/3134、PEP 567/568、PEP 654/678 到 Python 3.14 PEP 758 与 3.15.3 加固，并以三起公开事故和 8,000 并发网关算例收口到 12 条 Runbook。

![上下文与异常传播从线程局部演进至持久化树与异常组](assets/11-contextvars-hamt-exceptions/fig-01.svg)

| 章节 | 回答的线上问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | 万级并发下拷贝上下文为何几乎不占内存，写操作代价多大 | 32 路 HAMT、`popcount` 压缩、`n >= 16` 晋升与路径复制 | `sys.getsizeof()`、`calc/11.py` |
| 第 2 章 | 线程池为何丢 trace_id、异步生成器为何报 `different Context` | `var_cached` 单槽缓存、`Token` 校验、Watcher、`thread_inherit_context` | `contextlib.aclosing`、`asyncio.to_thread()` |
| 第 3 章 | 异常已捕获退出，为何 Worker RSS 仍在涨、流连接不回收 | `__traceback__ -> tb_frame -> f_locals` 闭环、PEP 3110 与 `clear_frames()` | `memray`、`objgraph` |
| 第 4 章 | 迁入 `TaskGroup` 后 `except` 为何漏捕，`except*` 怎样拆树重组 | `BaseExceptionGroup` 收窄、`split()`/`derive()`、`PREP_RERAISE_STAR` | `dis.dis()`、PEP 654 `except*` |
| 第 5 章 | 真实系统在 HAMT、Traceback 与 ExceptionGroup 上踩过哪些坑 | Datadog `#148891`、Celery `#8882` / aiohttp `#10535`、Starlette `#2893` | `faulthandler`、`tracemalloc` |
| 第 6 章 | 上线前与排障时怎样用量化门槛守住上下文与异常边界 | 12 条覆盖上下文隔离、清帧断环、异常组匹配与内存告警的检查项 | `pytest`、静态扫描、`memray` |

---

## 第 1 章 · 32 路 HAMT 持久化字典：`Python/hamt.c` 的结构共享与写时路径复制

### 1.1 协程上下文的刚性矛盾：为何 `threading.local` 与 `dict.copy()` 双双失效

在多线程同步框架中，请求级元数据（`request_id`、分布式追踪 Span、`decimal` 精度或租户标识）存放在 `threading.local()` 里，每个 OS 线程独享字典，请求间天然隔离。但在单线程 `asyncio` 事件循环上（见 [PY-10](./10-coroutines-asyncio-loop.md)），数千并发协程交替在同一个 OS 线程内挂起与恢复：若继续把状态挂在 `threading.local()`，任意一次 `await` 切换都会导致协程 B 读到协程 A 未清理的请求标识，引发跨用户串味。

若改用普通 `dict` 在创建每个 `asyncio.Task` 时做 `dict.copy()`，又会撞上两重瓶颈：其一，拷贝复杂度为 $`O(N)`$，当活跃上下文变量达 200–1,000 个时，万级并发任务会把大量内存与 CPU 耗在搬运未改动的键值对上；其二，异步任务读写极不对称——绝大多数子任务只读上下文或只改写 1–3 个变量，99% 以上父条目原封不动。

2017 年 Yury Selivanov 提出 PEP 567[[5]](https://peps.python.org/pep-0567/)，借鉴 Phil Bagwell 2001 年《Ideal Hash Trees》[[4]](https://lampwww.epfl.ch/papers/idealhashtrees.pdf) 与 Clojure `PersistentHashMap`，在 CPython 3.7 引入不可变 32 路 HAMT，核心源码位于 `Python/hamt.c` 与 `Include/internal/pycore_hamt.h`[[1]](https://github.com/python/cpython/blob/v3.15.3/Python/hamt.c)[[2]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_hamt.h)。HAMT 将键的哈希按每 5 位（$`2^5 = 32`$ 路）切分，每段直接编码对应层级的槽位编号。64 位平台上 `hamt_hash()` 刻意将 64 位 `Py_hash_t` 异或折叠为 32 位整数：

```c
// Python/hamt.c (CPython 3.15.3, L394-433)
static inline int32_t
hamt_hash(PyObject *o)
{
    Py_hash_t hash = PyObject_Hash(o);
#if SIZEOF_PY_HASH_T <= 4
    return hash;
#else
    if (hash == -1) return -1;
    int32_t xored = (int32_t)(hash & 0xffffffffl) ^ (int32_t)(hash >> 32);
    return xored == -1 ? -2 : xored;
#endif
}

static inline uint32_t
hamt_mask(int32_t hash, uint32_t shift) { return (((uint32_t)hash >> shift) & 0x01f); }
```

32 位按每层 5 位切分至多 $`\lceil 32 / 5 \rceil = 7`$ 层索引节点（前 6 层各 5 位、第 7 层余 2 位），加上处理相同 32 位哈希冲突的 1 层碰撞节点，树深封顶为 `_Py_HAMT_MAX_TREE_DEPTH = 8`[[2]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_hamt.h)。若改用 64 位展开，最深达 14 层，对少于十亿级条目的上下文映射反而拉长迭代栈与路径复制深度；对 $`32^3 = 32{,}768`$ 个条目而言，32 路树通常只有 2–3 层，查改近似常数时间。

### 1.2 三类节点的 C 级布局与 `n >= 16` 升降级阈值

为避免稀疏节点浪费 32 槽指针数组，`Python/hamt.c` 与 `Include/internal/pycore_structs.h` 将节点分为三类 GC 追踪对象（LP64 GIL 构建含 16 B `PyGC_Head`）[[1]](https://github.com/python/cpython/blob/v3.15.3/Python/hamt.c)[[3]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_structs.h)：

```c
// Include/internal/pycore_structs.h (CPython 3.15.3, L42-53)
typedef struct {
    PyObject_HEAD
    PyHamtNode *h_root;          // 根节点指针（Bitmap / Array / Collision）
    PyObject *h_weakreflist;
    Py_ssize_t h_count;          // 键值对总数
} PyHamtObject;                  // LP64 + PyGC_Head = 56 B

typedef struct {
    PyObject_VAR_HEAD            // ob_size = 2 * k（k 为已占槽位数）
    uint32_t b_bitmap;           // 32 位位图：第 i 位为 1 表示逻辑槽 i 非空
    PyObject *b_array[1];        // 成对存放 (key, val) 或 (NULL, sub_node)
} PyHamtNode_Bitmap;             // LP64 + PyGC_Head = 48 + 16*k B

// Python/hamt.c (CPython 3.15.3, L314-330)
#define HAMT_ARRAY_NODE_SIZE 32
typedef struct {
    PyObject_HEAD
    PyHamtNode *a_array[HAMT_ARRAY_NODE_SIZE];  // 32 个子节点指针，不存 K/V
    Py_ssize_t a_count;                         // 非空子节点数（维持 >= 16）
} PyHamtNode_Array;              // LP64 + PyGC_Head = 296 B

typedef struct {
    PyObject_VAR_HEAD            // ob_size = 2 * m（m >= 2）
    int32_t c_hash;              // 共享 32 位折叠哈希
    PyObject *c_array[1];        // 线性存放冲突键 [k1, v1, k2, v2, ...]
} PyHamtNode_Collision;          // LP64 + PyGC_Head = 48 + 16*m B
```

![32 路 HAMT 用位图压缩与数组节点兼顾省内存与快查找](assets/11-contextvars-hamt-exceptions/fig-02.svg)

1. **BitmapNode（1–16 项，$`48 + 16k\,\text{B}`$）**：仅按实际项数 $`k`$ 分配 $`2k`$ 个指针。查第 $`I`$ 槽先判断 `b_bitmap & (1U << I)`，再经 `_Py_popcount32()` 算紧缩下标：

$$
\text{idx} = \text{popcount}\bigl(\text{b\_bitmap} \mathbin{\&} ((1 \ll I) - 1)\bigr)
$$

   `b_array[2*idx]` 非 `NULL` 时原地内联 `(key, val)`；为 `NULL` 时 `b_array[2*idx + 1]` 指向下层子节点并以 `shift + 5` 递归。空树复用运行时静态单例 `_Py_SINGLETON(hamt_bitmap_node_empty)` 与每解释器单例 `_empty_hamt`，零分配。
2. **ArrayNode（>16 项晋升，固定 296 B）**：只存 32 个子节点指针，查找直接下标 `self->a_array[hamt_mask(hash, shift)]` 省去 `popcount`。升级门槛定在 `n >= 16`（`hamt_node_bitmap_assoc()` 第 770 行）源于精确字节权衡：16 项 `BitmapNode` 占 $`48 + 16 \times 16 = 304\,\text{B}`$，已超 296 B 的 `ArrayNode`。第 17 项写入时，原内联键值对按 `shift + 5` 重新包装进单元素叶 `BitmapNode` 挂入新 `ArrayNode`；删除使 `new_count < 16`（`hamt_node_array_without()` 第 1742 行）则自动降级回 `BitmapNode` 并将单键子节点重新内联。
3. **CollisionNode（同 32 位哈希，$`48 + 16m\,\text{B}`$）**：仅在两个不同键的 32 位折叠哈希相等时创建，线性扫描 `PyObject_RichCompareBool(key, el, Py_EQ)`。若向该层插入不同哈希的新键，先新建 1 槽 `BitmapNode` 包住冲突节点再写入；删除至仅剩 1 键（`new_count == 1`）时折叠退回单键 `BitmapNode`。

### 1.3 写时路径复制、删除折叠与零分配遍历

HAMT 节点发布后完全不可变。`var.set(val)` 调用 `_PyHamt_Assoc()` 沿根到叶唯一路径自底向上克隆新节点，其余 31 支兄弟槽位仅 `Py_XNewRef` 原地共享[[1]](https://github.com/python/cpython/blob/v3.15.3/Python/hamt.c)。

![HAMT 写时仅复制根到叶路径并共享其余子树](assets/11-contextvars-hamt-exceptions/fig-03.svg)

三处源码细节直接决定运行时表现：

- **同值幂等短路**：`hamt_node_bitmap_assoc()`（第 721 行）与冲突节点路径检测 `val == val_or_node` 时直接返回原节点，顶层 `_PyHamt_Assoc()` 见 `new_root == o->h_root` 即零分配返回原 `PyHamtObject`（反复写入 `None` / `True` 等永生单例零拷贝）。
- **删除单叶上提折叠**：`hamt_node_bitmap_without()`（第 953 行）收到仅剩 1 组内联键值对（`b_array[0] != NULL`）的子 `BitmapNode` 时，直接把 `(key, val)` 抽回父节点内联，避免频繁 `set`/`reset` 残留空壳层；`b_array[0] == NULL` 的深层子节点则跳过，防止破坏 `shift` 对齐。
- **栈上零分配迭代**：`PyHamtIteratorState` 仅持根 `hi_obj` 一处强引用，在固定数组 `i_nodes[8]` 与 `i_pos[8]` 上深度优先遍历，全程无堆分配且不改沿途节点引用计数[[2]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_hamt.h)。

### 1.4 定量成本对照：HAMT 与 `dict.copy()` 的交叉点

用 `calc/11.py` 对 10,000 个并发 `asyncio.Task` 复算不同活跃变量数 $`N`$ 下的内存消耗（LP64 GIL 构建；`dict` 大小锚定 Python 3.14.7 `sys.getsizeof` 实测，与 3.15.3 一致）：

| 活跃 `ContextVar` 数 $`N`$ | 典型树深 | `dict.copy()` 单 Task / 万 Task | HAMT 仅 `copy_context()`（省幅） | HAMT 拷贝 + 1 次 `set()`（省幅） |
|---|---|---|---|---|
| 10 | 1 层 | 272 B / 2.59 MiB | 64 B / 0.61 MiB（省 76.47%） | 328 B / 3.13 MiB（多 20.59%） |
| 50 | 2 层 | 1,584 B / 15.11 MiB | 64 B / 0.61 MiB（省 95.96%） | 496 B / 4.73 MiB（省 68.69%） |
| 200 | 2 层 | 6,576 B / 62.71 MiB | 64 B / 0.61 MiB（省 99.03%） | 560 B / 5.34 MiB（省 91.48%） |
| 1,000 | 3 层 | 26,032 B / 248.26 MiB | 64 B / 0.61 MiB（省 99.75%） | 792 B / 7.55 MiB（省 96.96%） |

由此可见清晰的工程拐点：在 $`N = 10`$ 且每个任务立刻执行 `set()` 时，HAMT 克隆根 `BitmapNode`（208 B）加 `PyHamtObject`（56 B）与 `PyContext`（64 B）共 328 B，反比紧凑 `dict`（272 B）多 20.59%；但一旦服务存在大量只读子任务或活跃变量跨过 50 个，HAMT 立刻节省 68.69%–99.75% 内存。

---

## 第 2 章 · PEP 567 `ContextVar` 运行时：单槽缓存、`Token` 防护与跨边界传播

### 2.1 三大对象布局、地址异或哈希与版本化单槽缓存

`Python/context.c`、`Include/internal/pycore_context.h` 与 `Python/_contextvars.c` 在 HAMT 上封装出 `Context`、`ContextVar`、`Token`[[7]](https://github.com/python/cpython/blob/v3.15.3/Python/context.c)[[8]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_context.h)[[9]](https://github.com/python/cpython/blob/v3.15.3/Python/_contextvars.c)。`_contextvars` 模块已声明 `Py_MOD_PER_INTERPRETER_GIL_SUPPORTED` 与 `Py_MOD_GIL_NOT_USED`[[9]](https://github.com/python/cpython/blob/v3.15.3/Python/_contextvars.c)。LP64 GIL 构建实测 `sys.getsizeof` 分别为 64 B、80 B、64 B，与源码结构逐字节对应：

```c
// Include/internal/pycore_context.h (CPython 3.15.3, L23-51)
struct _pycontextobject {
    PyObject_HEAD
    PyContext *ctx_prev;         // 嵌套进入时的前驱上下文（退出时恢复）
    PyHamtObject *ctx_vars;      // 指向当前不可变 HAMT 根对象
    PyObject *ctx_weakreflist;
    int ctx_entered;             // 0=未进入, 1=已进入（防并发/重入）
};                               // LP64 + PyGC_Head = 64 B (freelist=255)

struct _pycontextvarobject {
    PyObject_HEAD
    PyObject *var_name;          // 调试名，不参与键同一性判断
    PyObject *var_default;       // 可选默认值（NULL 表示无默认）
#ifndef Py_GIL_DISABLED
    PyObject *var_cached;        // 借用指针：最近命中的值
    uint64_t var_cached_tsid;    // 对应 PyThreadState.id
    uint64_t var_cached_tsver;   // 对应 PyThreadState.context_ver
#endif
    Py_hash_t var_hash;          // Py_HashPointer(addr) ^ PyObject_Hash(name)
};                               // LP64 + PyGC_Head = 80 B (GIL 构建)

struct _pycontexttokenobject {
    PyObject_HEAD
    PyContext *tok_ctx;          // 强引用：创建时的活动 PyContext
    PyContextVar *tok_var;       // 强引用：对应 ContextVar
    PyObject *tok_oldval;        // 旧值（NULL 对应 Token.MISSING）
    int tok_used;                // 一次性标志，防二次 reset
};                               // LP64 + PyGC_Head = 64 B
```

四项运行时设计直接影响性能与并发安全：

1. **指针异或名称防碰撞**：同名 `ContextVar` 彼此独立；`contextvar_generate_hash()` 将 `Py_HashPointer(var)` 异或 `PyObject_Hash(name)` 并缓存至 `var_hash`，打散连续堆地址防止树形退化。`ContextVar` 宜在模块顶层静态定义，避免在请求热路径反复新建导致缓存永久失配。
2. **255 槽专属 freelist**：`Py_contexts_MAXFREELIST = 255`（`Include/internal/pycore_freelist_state.h`），`copy_context()` 高频创建销毁的 `PyContext` 直接在 freelist 复用，几乎不走分配器慢路径。
3. **版本化单槽读缓存与无 GIL 差异**：标准 GIL 构建中，`PyContextVar_Get()`（第 330 行）只校验 `var_cached != NULL && var_cached_tsid == ts->id && var_cached_tsver == ts->context_ver`，命中即 $`O(1)`$ 返回借用值，绕过 HAMT 遍历；每当 `context_switched()` 递增 `ts->context_ver` 或 `set`/`del` 刷新即自动失效。而在 `Py_GIL_DISABLED` 构建中，多核并发读共享 `ContextVar` 若读写非原子 `var_cached` 会造成竞态与缓存行乒乓，因此编译期直接裁剪这 3 个字段，固定在临界区取树后无锁读不可变 HAMT[[7]](https://github.com/python/cpython/blob/v3.15.3/Python/context.c)[[8]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_context.h)。
4. **临界区原子换根**：`context_get_vars()` 与 `context_set_vars()` 以 `Py_BEGIN_CRITICAL_SECTION(ctx)` 保护 `ctx->ctx_vars` 指针读取与替换，拿到 `PyHamtObject *` 强引用后即可在锁外安全遍历。

### 2.2 `Context.run()` 状态机与 Python 3.14 三项演进

`asyncio.Task` 步进或业务调用 `ctx.run(fn, *args)` 遵循对称压栈协议[[7]](https://github.com/python/cpython/blob/v3.15.3/Python/context.c)：`_PyContext_Enter()` 先原子检测并置位 `ctx->ctx_entered`（已为 1 则抛 `RuntimeError` 防跨线程/递归重入），保存 `ctx->ctx_prev = ts->context`，切换 `ts->context = ctx` 并递增 `ts->context_ver`；执行完成后 `_PyContext_Exit()` 校验 `ts->context == ctx`、恢复前驱并清零 `ctx_entered`（CPython 3.15.3 第 805–808 行已修复 `gh-120811` 中退出失败遗漏释放 `call_result` 的引用泄漏）。

![Task 步进靠版本号驱动单槽缓存与 Token 跨界拦截](assets/11-contextvars-hamt-exceptions/fig-04.svg)

`PyContextVar_Reset()`（第 420–454 行）顺序执行三道校验：`tok->tok_used`（重复重置抛 `RuntimeError`）、`var != tok->tok_var`（错变量抛 `ValueError`）与 `ctx != tok->tok_ctx`（异上下文抛 `ValueError: <Token ...> was created in a different Context`）；通过后置 `tok_used = 1`，按 `tok_oldval == NULL` 删键或写回旧值。

Python 3.14 针对多年生产痛点落地三项升级（均保留在 3.15.3）[[7]](https://github.com/python/cpython/blob/v3.15.3/Python/context.c)[[11]](https://docs.python.org/3/c-api/contextvars.html)[[12]](https://docs.python.org/3/whatsnew/3.14.html)：

- **`Token` 上下文管理器（`gh-129889`）**：`Token.__enter__` / `__exit__`（`Python/context.c` 第 1315–1349 行）让代码可直接写 `with req_id.set("r-42"):`，告别手工 `try/finally: var.reset(tok)` 漏写风险。
- **C API 切换观察器（`PyContext_AddWatcher` / `Py_CONTEXT_SWITCHED`）**：每解释器提供最多 `CONTEXT_MAX_WATCHERS = 8` 个 C 回调槽，在 `context_switched()` 时零字节码介入通知剖析器与 APM；回调不可覆盖已有挂起异常，自身报错经 `PyErr_FormatUnraisable` 打印而不中断主流程[[11]](https://docs.python.org/3/c-api/contextvars.html)。
- **线程继承开关 `sys.flags.thread_inherit_context`**：`Lib/threading.py` 为 `Thread.__init__` 增加 `context` 参数，未传时按该标志决定 `start()` 是否调用 `copy_context()`。Python 3.14/3.15 在无 GIL 构建默认 `1`（启用继承，保障 `warnings.catch_warnings` 与 `decimal` 线程安全），标准 GIL 构建默认 `0`（禁用）[[12]](https://docs.python.org/3/whatsnew/3.14.html)；跨构建服务宜显式传 `context=` 参数。

### 2.3 三道传播断裂边界：线程池、异步生成器与子任务隔离

![五类并发边界在上下文继承与隔离上的语义取舍](assets/11-contextvars-hamt-exceptions/fig-05.svg)

1. **线程池复用断裂**：`ThreadPoolExecutor` 复用常驻线程，裸调 `loop.run_in_executor(pool, fn)` 不会继承提交方 `ContextVar`。标准库 `Lib/asyncio/threads.py` 的 `asyncio.to_thread()` 通过 `ctx = copy_context()` 与 `functools.partial(ctx.run, func, *args, **kwargs)` 显式桥接[[10]](https://docs.python.org/3/library/contextvars.html)；自定义线程池需做同等封装。
2. **异步生成器延后终结（PEP 568 延期与 OpenTelemetry `#2606` / CPython `#118944`）**：PEP 568 仍为 `Deferred`[[6]](https://peps.python.org/pep-0568/)，生成器在 `yield` 处不切换独立上下文。若异步生成器内部用 `with tracer.start_as_current_span(...)` 或 `var.set()` 包裹 `yield`，调用方提前 `break` 时 `finally: var.reset(tok)` 会延后到 GC 经 `sys.set_asyncgen_hooks()` 创建的新任务中运行，因 `ctx != tok->tok_ctx` 抛出 `ValueError`[[25]](https://github.com/open-telemetry/opentelemetry-python/issues/2606)[[26]](https://github.com/python/cpython/issues/118944)。标准做法是不跨 `yield` 持 `Token`，并用 `async with contextlib.aclosing(agen):` 在原上下文同步关闭。
3. **子任务单向隔离**：`Modules/_asynciomodule.c`（第 2339–2353 行）在 `Task.__init__` 默认调用 `PyContext_CopyCurrent()` 捕获快照，子任务修改绝不回流父任务[[10]](https://docs.python.org/3/library/contextvars.html)。依赖子任务运行路由的中间件（如 Starlette `BaseHTTPMiddleware`）会令路由内设置的 `ContextVar` 在外层收尾与异常处理器不可见，迁至纯 ASGI 中间件即可消除割裂。

---

## 第 3 章 · 异常对象与 `__traceback__` 持帧引用环：内存留存与清理语义

### 3.1 `PyBaseExceptionObject` 与 `PyTracebackObject` 的 C 级对象图

PEP 3134 让异常实例直接背负栈追踪与因果链[[18]](https://peps.python.org/pep-3134/)。对照 CPython 3.15.3 `Include/cpython/pyerrors.h`、`Include/cpython/traceback.h` 与 `Python/traceback.c`[[13]](https://github.com/python/cpython/blob/v3.15.3/Python/traceback.c)：

```c
// Include/cpython/pyerrors.h (CPython 3.15.3, L8-15)
#define PyException_HEAD PyObject_HEAD PyObject *dict;\
             PyObject *args; PyObject *notes; PyObject *traceback;\
             PyObject *context; PyObject *cause;\
             char suppress_context;
typedef struct { PyException_HEAD } PyBaseExceptionObject;   // LP64 + GC = 88 B

// Include/cpython/traceback.h (CPython 3.15.3, L7-13)
struct _traceback {
    PyObject_HEAD
    PyTracebackObject *tb_next;   // 更内层调用帧追踪节点
    PyFrameObject *tb_frame;      // 强引用：已物化的完整 Python 栈帧
    int tb_lasti;                 // 字节码字节偏移
    int tb_lineno;                // 缓存行号（-1 按需查 PyCode_Addr2Line）
};                                // LP64 + GC = 56 B
```

正常路径在 Python 3.11+ 依赖 `co_exceptiontable` 与连续 C 栈轻量 `_PyInterpreterFrame`，不物化堆帧（见 [PY-06](./06-ceval-frames-bytecode.md)）。一旦异常沿栈回溯，每层都会调用 `PyTraceBack_Here(frame)`[[13]](https://github.com/python/cpython/blob/v3.15.3/Python/traceback.c)：物化堆上 `PyFrameObject`（LP64 约 256 B，强引用该帧全部 `localsplus` 局部槽位），分配 56 B `PyTracebackObject` 链接 `tb_frame` 与 `tb_next`，并挂到 `exc->traceback`（`tb_next` setter 同时做环检测防 `tb_next` 自环）。叠加隐式 `__context__`、显式 `__cause__` 与 PEP 678 `__notes__`[[20]](https://peps.python.org/pep-0678/)，一条异常常牵连数十个物化栈帧。

### 3.2 致命引用环与 PEP 3110 编译器自救

执行 `except SomeError as e:` 时，局部槽位 `e` 立刻闭合出强引用环：

```text
frame (PyFrameObject) -> localsplus["e"] -> e (Exception)
    -> e.__traceback__ (PyTracebackObject) -> tb_frame -> frame
```

![异常追踪链借栈帧形成闭环引用需显式清帧斩断](assets/11-contextvars-hamt-exceptions/fig-06.svg)

环未打破前引用计数永不归零，帧内请求体、DataFrame 或 GPU Tensor 只能滞留至循环 GC（见 [PY-17](./17-cyclic-gc-incremental.md)）。PEP 3110[[17]](https://peps.python.org/pep-3110/) 在 `Python/codegen.c`（第 2585–2610、2749–2791 行）为每个带 `as name` 的 `except` / `except*` 分支自动合成 `try/finally: name = None; del name`[[16]](https://github.com/python/cpython/blob/v3.15.3/Python/codegen.c)，退出分支即刻斩断 `frame -> e` 边。

然而以下四类路径会绕过编译器自救：

- **异常逃逸至外层变量或容器**：`errors.append(e)` 或写入延迟上报/重试队列后，新引用跳过 `del e`，钉死整条调用栈。
- **异步对象持久挂接 `_exception`**：`asyncio.Future`、`Task` 或 `aiohttp` 的 `DataQueue._exception`[[28]](https://github.com/aio-libs/aiohttp/issues/10535) 持有异常，而异常帧内局部变量又引用 `self` 形成跨对象环（`Lib/asyncio/taskgroups.py` 第 73–85 行特意在 `__aexit__` 写 `tb = None` 并在 `finally` 清空 `_parent_task`/`_errors`/`_base_error`/`exc` 正是为此）。
- **模块级单例异常复用**：全局常量 `ERR = TimeoutError()` 反复 `raise ERR` 会不断覆写追踪链并永久钉死最新调用帧局部对象。
- **`except` 块内直接重试重计算**：捕获 CUDA OOM 后在 `except` 内立刻重试，因尚未执行 `del e`，旧帧张量未释放导致二次立刻 OOM；应退出 `except` 块后再回收重试。

### 3.3 `traceback.clear_frames()`、活跃帧豁免与 `f_locals` 滞留坑

标准库 `Lib/traceback.py`（第 308–316 行）提供 `traceback.clear_frames(tb)` 逐节点调用 `tb.tb_frame.clear()` 并静默忽略 `RuntimeError`[[22]](https://docs.python.org/3/library/traceback.html)。底层 `Objects/frameobject.c`（第 2006–2025 行）的 `frame_clear_impl()` 对正在执行的 `FRAME_OWNED_BY_THREAD` 帧拒绝清理并抛 `RuntimeError`，对已退出的 `FRAME_OWNED_BY_FRAME_OBJECT` 帧调用 `frame_tp_clear()` 清空全部 `localsplus`，对生成器帧调用 `_PyGen_ClearFrame()`。

实务中有三处易漏点：第一，捕获异常的当前活跃帧无法被原地清空，要等该函数返回；第二，`clear_frames()` 仅沿单个 `tb_next` 走，不递归清理 `__context__`、`__cause__` 与 `BaseExceptionGroup.exceptions`，遗漏子链仍是 Celery `#8882` 的核心盲点[[27]](https://github.com/celery/celery/issues/8882)（递归时还需用 `seen: set[int]` 防异常上下文环）；第三，Python 3.12 早期若清理前访问过 `tb_frame.f_locals`，旧字典快照会导致局部引用滞留，直至 `cpython#113939`（2024 年 1 月修复）与 PEP 667（Python 3.13 `FrameLocalsProxy`）才彻底理顺[[23]](https://github.com/python/cpython/issues/113939)。

按 `calc/11.py`（8 层调用栈，每异常元数据 $`88 + 8 \times (56 + 256) = 2{,}584\,\text{B}`$）复算清帧收益：

| 滞留异常规模（`calc/11.py`） | 未清帧滞留内存 | 递归清帧后壳内存 | 释放比例 |
|---|---|---|---|
| 1,000 条 × 256 KiB 载荷 | 252.46 MiB（0.25 GiB） | 2.46 MiB | 99.024% |
| 1,000 条 × 2 MiB 载荷 | 2,002.46 MiB（1.96 GiB） | 2.46 MiB | 99.877% |
| 5,000 条 × 2 MiB 载荷 | 10,012.32 MiB（9.78 GiB） | 12.32 MiB | 99.877% |
| 40 条 × 100 MiB 载荷（Celery 4 GiB 限额参照） | 4,000.10 MiB（3.91 GiB） | 0.10 MiB | 99.998% |

对需跨请求留存或异步上报的异常，稳妥做法是当场用 `traceback.TracebackException.from_exception(exc)` 提取轻量摘要，随后递归清帧并置 `exc.__traceback__ = None`，不将原始异常滞留于长生命周期缓存。

---

## 第 4 章 · PEP 654 异常组与 `except*` 拆分传播内核

### 4.1 结构化并发的 `BaseExceptionGroup` 与类型自动收窄

Python 3.11 随 `asyncio.TaskGroup` 落地 PEP 654[[19]](https://peps.python.org/pep-0654/)，解决多子任务并发失败时单异常模型丢错的难题。`Include/cpython/pyerrors.h` 与 `Objects/exceptions.c`（第 869–1007 行）定义了 `PyBaseExceptionGroupObject`[[14]](https://github.com/python/cpython/blob/v3.15.3/Objects/exceptions.c)：

```c
// Include/cpython/pyerrors.h (CPython 3.15.3, L17-22)
typedef struct {
    PyException_HEAD            // 88 B（含 PyGC_Head）
    PyObject *msg;              // str 消息
    PyObject *excs;             // 只读非空 tuple（BaseException 或嵌套异常组）
    PyObject *excs_str;         // 非 list/tuple 序列的初始 repr 快照
} PyBaseExceptionGroupObject;   // BaseExceptionGroup: 112 B; ExceptionGroup: 128 B
```

`BaseExceptionGroup_new()` 在 C 层强守三条不变量：第一，`exceptions` 须为非空异常实例序列并立即冻结为只读 `tuple`；第二，`ExceptionGroup` 多继承 `(BaseExceptionGroup, Exception)`（带 16 B 托管字典前置头，LP64 实测 128 B），向其传入 `KeyboardInterrupt` 等非 `Exception` 子类会直接抛 `TypeError`，防止 `except Exception:` 吞掉取消与退出信号；第三，调用 `BaseExceptionGroup("m", excs)` 时若全部子异常均属 `Exception`，C 层（第 963–970 行）自动将分配类收窄为 `PyExc_ExceptionGroup`，让外层 `except Exception:` 可无缝兜底。

### 4.2 `split()`、`subgroup()` 递归保形分裂与 `derive()` 钩子

`BaseExceptionGroup.subgroup(cond)` 与 `split(cond)` 共用 `Objects/exceptions.c`（第 1232–1496 行）的 `exceptiongroup_split_recursive()` 递归引擎[[14]](https://github.com/python/cpython/blob/v3.15.3/Objects/exceptions.c)，支持三类匹配器：异常类或元组（`BY_TYPE`）、用户谓词函数（`BY_PREDICATE`）与解释器内部重抛专用的叶子地址集合（`INSTANCE_IDS`）。

遍历时若节点整体命中则整枝归入 `match`，未命中的叶异常归入 `rest`，部分命中的嵌套组递归分裂子节点并经 `exceptiongroup_subset()` 构造新组：空列表自动裁枝为 `None`（永不产生空组），非空列表调用虚方法 `orig.derive(sub_excs)` 创建派生组，再把原组的 `__traceback__`、`__context__`、`__cause__` 复制过去并对 `__notes__` 做浅列表拷贝（`PySequence_List`），使 `match` 与 `rest` 后续独立追加笔记互不干扰。自定义异常组子类只需覆写 `derive()` 即可在每次分裂中保留扩展字段。

### 4.3 `CHECK_EG_MATCH`、`PREP_RERAISE_STAR` 字节码与工程选型

在 Python 3.14.7 上对 `try: work() except* TimeoutError as eg: handle(eg)` 执行 `dis.dis()`，所得字节码与 CPython 3.15.3 `Python/codegen.c`（第 2625–2842 行）完全吻合[[16]](https://github.com/python/cpython/blob/v3.15.3/Python/codegen.c)：

```text
  L3:   PUSH_EXC_INFO                     # 压入活动异常，栈顶 [orig]
        BUILD_LIST               0        # 创建重抛/新抛收集列表 res=[]
        COPY                     2        # 复制 orig 作为当前剩余项 rest
        LOAD_GLOBAL              2 (TimeoutError)
        CHECK_EG_MATCH                    # 调 _PyEval_ExceptionGroupMatch -> [orig, res, rest, match]
        COPY                     1
        POP_JUMP_IF_NONE         (to L7)  # 未命中跳过分支
        STORE_FAST               0 (eg)
  L4:   ... handle(eg) ...                # 执行 except* 分支体
  L5:   LOAD_CONST               0 (None)
        STORE_FAST               0 (eg)
        DELETE_FAST              0 (eg)   # PEP 3110 合成清零断环
        LIST_APPEND              1        # 未处理 rest 入 res
  L8:   CALL_INTRINSIC_2         1 (INTRINSIC_PREP_RERAISE_STAR)
        COPY                     1
        POP_JUMP_IF_NOT_NONE     (to L12) # 重组结果非 None 则跳 L12 重抛
        POP_TOP / POP_EXCEPT / RETURN_VALUE
  L12:  SWAP 2 / POP_EXCEPT / RERAISE 0
```

![except* 靠递归分裂与叶子投影重组多路异常组](assets/11-contextvars-hamt-exceptions/fig-07.svg)

对照 `Python/ceval.c`（第 2301–2385、3429–3463 行）与 `Objects/exceptions.c`（第 1543–1702 行）[[14]](https://github.com/python/cpython/blob/v3.15.3/Objects/exceptions.c)[[15]](https://github.com/python/cpython/blob/v3.15.3/Python/ceval.c)，状态机分四步运转：

1. **拒绝捕获异常组本身**：`_PyEval_CheckExceptStarTypeValid()` 检测匹配类型若为 `BaseExceptionGroup` 或其子类即抛 `TypeError`，避免语义冲突。
2. **裸异常单元素包装与 `split()` 分发**：`_PyEval_ExceptionGroupMatch()` 遇到裸异常命中时，用 `_PyExc_CreateExceptionGroup("", (exc,))` 包装为单元素组并附着当前帧追踪，使业务 `except*` 永远拿到统一接口；遇到异常组则调 `split()` 更新 `match` 与缩减后的 `rest`。
3. **多分支串行剥离与新抛收集**：每个叶子至多命中一条 `except*`；分支内无论正常结束或 `raise` 均先执行 `eg = None; del eg` 断环，分支内抛出的异常经 `LIST_APPEND 3` 收入 `res`，其余 `except*` 继续在 `rest` 上运行。
4. **`PREP_RERAISE_STAR` 叶子指针投影重组**：`_PyExc_PrepReraiseStar(orig, res)` 若见 `orig` 为裸异常则原样返回；若为异常组，用 `is_same_exception_metadata()`（比对 `notes`/`traceback`/`cause`/`context` 指针）把 `res` 分为重抛组 `reraised_list` 与分支新抛组 `raised_list`。对 `reraised_list` 调 `exception_group_projection()` 收集所有叶子指针地址（`PyLong_FromVoidPtr`），再以 `INSTANCE_IDS` 模式对 `orig` 做保形提取还原原始嵌套树；若有新抛异常则与投影组平级合并为新异常组上抛，全部消化则返回 `None`。

Python 3.14 经 PEP 758 允许无括号写法 `except* ValueError, TimeoutError:`（加 `as eg` 仍需括号）[[12]](https://docs.python.org/3/whatsnew/3.14.html)[[21]](https://peps.python.org/pep-0758/)。按 `calc/11.py` 复算最坏遍历开销：$`L=8, H=3`$ 仅 21 次叶子检查、分配 7 个派生组（896 B）；$`L=128, H=5`$ 仅 630 次检查与 11 个派生组（1,408 B），真正内存成本在于各叶子携带的未清栈帧。

![上下文隔离、异常清理与异常组捕获的四步选型树](assets/11-contextvars-hamt-exceptions/fig-08.svg)

---

## 第 5 章 · 典型故障与公开事故：HAMT 悬垂崩塌、Traceback 泄漏与异常组环链

### 5.1 【公开事故】Datadog `dd-trace-py` 触发 CPython HAMT 垃圾回收悬垂指针段错误（2026 年 4–11 月）

- **时间与组织**：2026 年 4 月 8–9 日 Datadog `dd-trace-py` 工程师 Thomas Kowalski 在 `DataDog/dd-trace-py`（PR `#17407`）先行绕过线上崩溃，2026 年 4 月 22 日提交 `python/cpython#148891`，并于 2026 年 11 月 7 日经 PR `#148928` 合入 CPython（包含在 CPython 3.15.3）[[7]](https://github.com/python/cpython/blob/v3.15.3/Python/context.c)[[24]](https://github.com/python/cpython/issues/148891)。
- **线上现象**：接入 `dd-trace-py` 的生产服务（含 `uvloop` 异步应用，集中于 Python 3.10–3.12）偶发 `SIGSEGV`（`SEGV_MAPERR`），崩溃栈顶稳定落在 `PyObject_GC_UnTrack <- PyContextVar_Set <- _PyEval_EvalFrameDefault`[[24]](https://github.com/python/cpython/issues/148891)。
- **根因**：应用包装上下文把 `Token` 塞进了刚通过同一 `ContextVar.set()` 写入的字典：

```python
# DataDog/dd-trace-py 触发片段简析（cpython#148891）
def __enter__(self):
    token = self._storage.set({})
    self._storage.get()["__dd_wrapping_context_token__"] = token
    return self
```

  因 `PyContextToken.tok_ctx` 强引用 `PyContext`，形成 `PyContext -> PyHamtObject -> dict -> PyContextToken -> PyContext` 引用环。而历史版本 `Python/context.c` 在 `contextvar_set()` / `contextvar_del()` 中仅把借用指针 `ctx->ctx_vars` 直接传入 `_PyHamt_Assoc()` / `_PyHamt_Without()`；当新节点分配触发循环 GC、GC 唤起的终结器或弱引用回调重入 `contextvar_set()` 并释放旧 `PyHamtObject` 后，外层正在遍历旧树的 `_PyHamt_Assoc()` 读写已释放内存触发段错误[[24]](https://github.com/python/cpython/issues/148891)。
- **修复**：Datadog 侧拆开 `Token` 与值字典自环；CPython PR `#148928` 在 `Python/context.c` 第 871–875 行（`old_vars`）与第 904–907 行（`vars`）加 `Py_INCREF` / `Py_DECREF` 强引用保护，关闭重入释放窗口[[7]](https://github.com/python/cpython/blob/v3.15.3/Python/context.c)。

### 5.2 【公开事故】Celery 未处理异常与 `aiohttp` 流式断连：`__traceback__` 持帧致 Worker RSS 持续泄漏（2024 年 2 月–2025 年 7 月）

- **时间与组织**：Celery 社区于 2024 年 2 月 29 日开立 `celery/celery#8882`（2025 年 7 月 7 日经 PR `#9799` 修复关闭）[[27]](https://github.com/celery/celery/issues/8882)；`aiohttp` 于 2025 年 3 月 10–16 日在 `aio-libs/aiohttp#10535` 与 PR `#10556` 修复同源泄漏[[28]](https://github.com/aio-libs/aiohttp/issues/10535)。
- **线上现象**：Celery 5.3.6 + Python 3.11.8 中，1,000 次成功任务后基线 RSS 为 34,896 KiB；1,000 次未处理异常任务把 RSS 推至 107,168 KiB（净增 72,272 KiB，即 70.58 MiB，均增 72.27 KiB/次，压测顶至约 116 MiB），生产任务单次帧持 100 MiB 数据时，约 40 次异常即撞穿 4 GiB 限额崩溃[[27]](https://github.com/celery/celery/issues/8882)。`aiohttp` 3.11.11 + Python 3.12.9 中，流式读响应遇 `ServerDisconnectedError` 后，即便手动清零 `response` 与 `session`，`objgraph` 仍报告 `ClientResponse` 持续泄漏[[28]](https://github.com/aio-libs/aiohttp/issues/10535)。
- **根因与修复**：Celery 通过 `memray` 定位到 `billiard.einfo.ExceptionInfo` 持有追踪帧与 Python 3.11+ 字节码元数据，且旧 `traceback_clear()` 遗漏失败/重试/信号出口与 `__context__` 嵌套链，PR `#9799` 补齐递归清帧与 `finally: del tb`[[27]](https://github.com/celery/celery/issues/8882)。`aiohttp` 维护者定位到 `DataQueue` 与 `WebSocketDataQueue` 在关连接后仍保留 `self._exception` 构成追踪环，PR `#10556` 在连接关闭钩子清零 `self._exception = None`[[28]](https://github.com/aio-libs/aiohttp/issues/10535)。

### 5.3 【公开事故】Starlette `BaseHTTPMiddleware` 叠加 AnyIO `TaskGroup` 异常组重抛与 `__context__` 自引用环（2025 年 2 月–2026 年 6 月）

- **时间与组织**：2025 年 2 月 28 日提交 `Kludex/starlette#2893`（2025 年 4 月 13 日经 PR `#2911` 在 Starlette 0.46.2 修复）；由此暴露的 `__context__` 自引用环于 2026 年 6 月 24 日在 `Kludex/starlette#3341` 提出专项修复[[29]](https://github.com/Kludex/starlette/issues/2893)[[30]](https://github.com/Kludex/starlette/pull/3341)。
- **线上现象**：FastAPI `@app.middleware("http")` / Starlette `BaseHTTPMiddleware` 升级至 0.46.0 后，中间件 `try/except` 已捕获并转成自定义响应（如 408 / 501）的业务异常在返回后被再次抛出，多家团队被迫锁回 `starlette==0.45.3`；同时 `collapse_excgroups` 解包异常组后，遍历 `__context__` 的日志器与 Rich 格式化器陷入无限递归[[29]](https://github.com/Kludex/starlette/issues/2893)[[30]](https://github.com/Kludex/starlette/pull/3341)。

![三起公开事故暴露上下文悬垂、持帧泄漏与环链重抛](assets/11-contextvars-hamt-exceptions/fig-09.svg)

- **根因与修复**：`BaseHTTPMiddleware` 用 AnyIO `TaskGroup` 运行下游应用，异常被包裹进 `BaseExceptionGroup`。Starlette 在 `except BaseExceptionGroup` 块内解包并重抛单子异常 `exc`：0.46.0 重构遗漏“已处理”判断致二次重抛（0.46.2 PR `#2911` 修复），且在 `except` 块内原地 `raise exc` 触发 PEP 3134 自动写入 `exc.__context__ -> BaseExceptionGroup -> exceptions[0] -> exc` 闭环（PR `#3341` 移至 `except` 外重抛并守卫 `__suppress_context__`）。生产架构层面，以纯 ASGI 中间件替代 `BaseHTTPMiddleware` 可一并消除异常组折叠与 `ContextVar` 跨任务割裂。

### 5.4 【示意】8,000 并发异步 API 网关的上下文拷贝、持帧 OOM 与异常组漏捕混合算例

以下为按机制构造的示意场景，数字为算例（全部由 `calc/11.py` 复算产出），不对应任何真实公司。

某异步 API 网关部署在 4 GiB 限额容器（基线 RSS 512 MiB，余量 3,584 MiB），稳态 8,000 并发 `asyncio.Task`、500 req/s、每链路 128 个活跃 `ContextVar`。下游抖动引发 5% 失败率（25 failed req/s），单请求帧含 2.0 MiB 中间载荷与 8 层调用栈（2,584 B 元数据），失败异常原样存入 60 秒审计缓冲（1,500 条），同时路由层以 `asyncio.TaskGroup` 扇出 4 路子调用。对照如下：

| 维度（`calc/11.py`） | 缺陷形态（对照） | 规范形态（治理后） | 定量差额与结论 |
|---|---|---|---|
| 8,000 并发上下文（128 变量） | 假设浅拷贝 `dict`（3,328 B/Task） | CPython HAMT（路径共享，528 B/Task） | 25.39 MiB 降至 4.03 MiB，省 84.13% |
| 60 秒异常审计缓冲（1,500 条） | 原样留存 `Exception`（钉死 2.0 MiB 帧） | 抽 1 KiB 摘要 + 递归 `clear_frames()` | 3,003.70 MiB（2.93 GiB）降至 1.46 MiB，省 99.95% |
| 4 GiB 容器 OOM 倒计时 | 50.06 MiB/s 堆积，71.6 秒撞顶 | 稳定在 1.46 MiB 缓冲平台 | 窗口超 72 秒即 OOMKill |
| 4 路 `TaskGroup` 并发双失败 | 旧式 `except TimeoutError:` | 升级 `except* TimeoutError:` | 旧式命中率 0%（全漏 500）；`except*` 精准降级并保留 `ValueError` |

---

## 第 6 章 · Runbook：ContextVar 治理、Traceback 断链与 ExceptionGroup 上线检查

- [ ] **审计线程池入口是否显式桥接 `ContextVar`**：执行 `grep -rn "run_in_executor\|ThreadPoolExecutor" src/`，核查阻塞调用是否改用 `asyncio.to_thread()` 或显式包裹 `contextvars.copy_context().run`[[10]](https://docs.python.org/3/library/contextvars.html)；依赖追踪或租户上下文的裸 `submit()` 超过 0 处即统一封装。
- [ ] **排查异步生成器跨 `yield` 持 `Token` 与缺 `aclosing`**：AST 静态扫描含 `yield` 的异步生成器，确认未在 `with var.set(...)` 或追踪 Span 块内挂起，且可提前 `break` 的 `async for` 消费端均用 `async with contextlib.aclosing(agen):`[[25]](https://github.com/open-telemetry/opentelemetry-python/issues/2606)[[26]](https://github.com/python/cpython/issues/118944)；日志出现 `was created in a different Context` 高于 0 条列为阻塞修复。
- [ ] **核查 `Token` 自环与 CPython 3.15.3 基线**：运行 `python3 -c "import sys; print(sys.version)"` 确认已含 `cpython#148891` 修复，并审计 `.set(` 返回的 `Token` 未被写入同一 `ContextVar` 值容器[[7]](https://github.com/python/cpython/blob/v3.15.3/Python/context.c)[[24]](https://github.com/python/cpython/issues/148891)；Python 3.14+ 统一迁至 `with var.set(val):`[[12]](https://docs.python.org/3/whatsnew/3.14.html)。
- [ ] **固定跨 GIL / 无 GIL 构建的线程上下文继承**：运行 `python3 -c "import sys; print(sys.flags.thread_inherit_context)"` 确认构建差异（GIL 默认 `0`，`3.14t`/`3.15t` 默认 `1`）[[12]](https://docs.python.org/3/whatsnew/3.14.html)；双构建代码创建 `threading.Thread` 一律显式传 `context=` 参数。
- [ ] **用 `with var.set(...)` 替代手工 `try/finally` 重置**：扫描 Python 3.14+ 代码库中 `ContextVar.set(` 未配对 `with` 或同块 `reset(` 的路径[[7]](https://github.com/python/cpython/blob/v3.15.3/Python/context.c)，全量改为上下文管理器写法将上下文泄漏压至 0。
- [ ] **排查 ASGI 中间件是否仍继承 `BaseHTTPMiddleware`**：执行 `grep -rn 'BaseHTTPMiddleware\|@app\.middleware("http")' src/`[[29]](https://github.com/Kludex/starlette/issues/2893)[[30]](https://github.com/Kludex/starlette/pull/3341)；涉及 `ContextVar` 传态、流式响应或自定义异常拦截时改写为纯 ASGI 中间件，并规避 Starlette 0.46.0–0.46.1。
- [ ] **消除模块级单例异常与异常原样缓存**：静态扫描 `raise ` 语句与错误队列，禁用全局预实例化异常复用，不将原始 `Exception` 滞留内存超 5 秒；改用 `traceback.TracebackException.from_exception(exc)` 提取低于 2 KiB 的文本摘要[[22]](https://docs.python.org/3/library/traceback.html)。
- [ ] **为任务执行器与连接关闭路径补齐递归清帧**：核验自定义协议与队列 `close()` 钩子清空 `self._exception = None`[[28]](https://github.com/aio-libs/aiohttp/issues/10535)，需缓存异常时以带 `seen` 集合的递归函数遍历主异常、`__context__`、`__cause__` 与 `BaseExceptionGroup.exceptions` 统一调用 `traceback.clear_frames()` 并置 `__traceback__ = None`[[27]](https://github.com/celery/celery/issues/8882)；压测 1,000 次 2 MiB 载荷失败后 RSS 净增低于 10 MiB。
- [ ] **用 `memray` 与 `gc` 回归校验异常路径无帧泄漏**：对关键断连/失败分支跑 `memray run` 并结合 `gc.collect()` 统计 `types.FrameType` 与 `ClientResponse` 存活数；500 次模拟失败后残留帧净增超 5 个即用 `objgraph.show_backrefs()` 追查引用环[[28]](https://github.com/aio-libs/aiohttp/issues/10535)。
- [ ] **升级 `TaskGroup` 边界的旧式 `except` 为 `except*`**：执行 `grep -rn "TaskGroup\|create_task_group" src/`，将外层按错误类型拆分重试或降级的 `except` 全部升级为 PEP 654 `except*`，避免 `except* ExceptionGroup` 触发 `TypeError`[[15]](https://github.com/python/cpython/blob/v3.15.3/Python/ceval.c)[[19]](https://peps.python.org/pep-0654/)。
- [ ] **审计异常组子类 `derive()` 与单异常解包重抛**：检查 `BaseExceptionGroup` 子类是否覆写 `derive()` 保活扩展属性[[14]](https://github.com/python/cpython/blob/v3.15.3/Objects/exceptions.c)；存在单异常解包重抛适配层时，确认 `raise single_exc` 位于 `except BaseExceptionGroup` 块之外，且单测断言 `single_exc.__context__ is not group`[[30]](https://github.com/Kludex/starlette/pull/3341)。
- [ ] **压测日志与 APM 格式化器对嵌套异常组与环链的防卫**：构造 3 层嵌套 `ExceptionGroup`（含 PEP 678 `add_note()`）与异常上下文链，实测 `structlog` / `logging` / Rich / Sentry 序列化耗时低于 5 ms 且不触发 `RecursionError`[[20]](https://peps.python.org/pep-0678/)[[29]](https://github.com/Kludex/starlette/issues/2893)。

---

## 延伸阅读

- **本书相邻篇目**：
  - [PY-04｜对象与容器｜dict、set 与 frozendict：紧凑哈希、键共享与插入保序](./04-dict-set-frozendict.md) — 对照 CPython 紧凑字典与不可变 `frozendict` 布局。
  - [PY-06｜编译与虚拟机｜字节码虚拟机、零开销栈帧与异常表](./06-ceval-frames-bytecode.md) — 深入 `co_exceptiontable` 与 `_PyInterpreterFrame` 按需物化。
  - [PY-09｜语言机制与异步｜迭代器协议、生成器状态机与 yield from 委派](./09-iterators-generators-yield.md) — 理解生成器挂起帧与异步生成器 `aclose()` 终结机制。
  - [PY-10｜语言机制与异步｜async/await、asyncio 事件循环与 Task/Future 调度](./10-coroutines-asyncio-loop.md) — 查看 `Task` 步进如何驱动 `PyContext_Enter` / `Exit` 与 `TaskGroup`。
  - [PY-13｜并发与并行｜GIL 演化、PEP 703 Free-Threading 与子解释器](./13-gil-free-threading-subinterp.md) — 了解无 GIL 构建如何影响 `thread_inherit_context` 与对象头成本。
  - [PY-17｜内存与回收｜循环垃圾回收：从三代分代到增量 GC 与无 GIL 停顿](./17-cyclic-gc-incremental.md) — 深入 `__traceback__` 引用环如何依赖循环 GC 回收。
- **兄弟系列在线对照**：
  - [SRE-Runtime · 03 Python / Node.js 内存与 GC 治理](https://zyaochen.github.io/sre-runtime/03-python-node-memory-gc/) — 线上服务级 RSS 泄漏排查与容器内存预算视角。
  - [SRE-Runtime · 06 事件循环、协程与 GIL 并发陷阱](https://zyaochen.github.io/sre-runtime/06-event-loop-async-gil/) — 异步框架线上 SLO、超时取消与上下文治理实践。
  - [Go 源码长卷](https://zyaochen.github.io/go-source-scroll/) — 对照 Go 显式传参的 `context.Context` 值树与显式 `error` 模型。

## 参考文献

[1] CPython Core Developers. CPython 3.15.3 `Python/hamt.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Python/hamt.c](https://github.com/python/cpython/blob/v3.15.3/Python/hamt.c)

[2] CPython Core Developers. CPython 3.15.3 `Include/internal/pycore_hamt.h` (2026) [https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_hamt.h](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_hamt.h)

[3] CPython Core Developers. CPython 3.15.3 `Include/internal/pycore_structs.h` (2026) [https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_structs.h](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_structs.h)

[4] Phil Bagwell. Ideal Hash Trees (EPFL Technical Report, 2001) [https://lampwww.epfl.ch/papers/idealhashtrees.pdf](https://lampwww.epfl.ch/papers/idealhashtrees.pdf)

[5] Yury Selivanov. PEP 567 – Context Variables (2017) [https://peps.python.org/pep-0567/](https://peps.python.org/pep-0567/)

[6] Nathaniel J. Smith. PEP 568 – Generator-sensitivity for Context Variables (2018) [https://peps.python.org/pep-0568/](https://peps.python.org/pep-0568/)

[7] CPython Core Developers. CPython 3.15.3 `Python/context.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Python/context.c](https://github.com/python/cpython/blob/v3.15.3/Python/context.c)

[8] CPython Core Developers. CPython 3.15.3 `Include/internal/pycore_context.h` (2026) [https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_context.h](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_context.h)

[9] CPython Core Developers. CPython 3.15.3 `Python/_contextvars.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Python/_contextvars.c](https://github.com/python/cpython/blob/v3.15.3/Python/_contextvars.c)

[10] Python Documentation. `contextvars` — Context Variables (2026) [https://docs.python.org/3/library/contextvars.html](https://docs.python.org/3/library/contextvars.html)

[11] Python Documentation. Context Variables Objects — C API Reference (2026) [https://docs.python.org/3/c-api/contextvars.html](https://docs.python.org/3/c-api/contextvars.html)

[12] Python Documentation. What's New In Python 3.14: `Token` Context Manager, `thread_inherit_context` & PEP 758 (2025) [https://docs.python.org/3/whatsnew/3.14.html](https://docs.python.org/3/whatsnew/3.14.html)

[13] CPython Core Developers. CPython 3.15.3 `Python/traceback.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Python/traceback.c](https://github.com/python/cpython/blob/v3.15.3/Python/traceback.c)

[14] CPython Core Developers. CPython 3.15.3 `Objects/exceptions.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Objects/exceptions.c](https://github.com/python/cpython/blob/v3.15.3/Objects/exceptions.c)

[15] CPython Core Developers. CPython 3.15.3 `Python/ceval.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Python/ceval.c](https://github.com/python/cpython/blob/v3.15.3/Python/ceval.c)

[16] CPython Core Developers. CPython 3.15.3 `Python/codegen.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Python/codegen.c](https://github.com/python/cpython/blob/v3.15.3/Python/codegen.c)

[17] Collin Winter. PEP 3110 – Catching Exceptions in Python 3000 (2006) [https://peps.python.org/pep-3110/](https://peps.python.org/pep-3110/)

[18] Ka-Ping Yee. PEP 3134 – Exception Chaining and Embedded Tracebacks (2005) [https://peps.python.org/pep-3134/](https://peps.python.org/pep-3134/)

[19] Irit Katriel, Yury Selivanov, Guido van Rossum. PEP 654 – Exception Groups and `except*` (2021) [https://peps.python.org/pep-0654/](https://peps.python.org/pep-0654/)

[20] Zac Hatfield-Dodds. PEP 678 – Enriching Exceptions with Notes (2021) [https://peps.python.org/pep-0678/](https://peps.python.org/pep-0678/)

[21] Pablo Galindo Salgado, Brett Cannon. PEP 758 – Allow `except` and `except*` expressions without parentheses (2024) [https://peps.python.org/pep-0758/](https://peps.python.org/pep-0758/)

[22] Python Documentation. `traceback` — Print or retrieve a stack traceback (2026) [https://docs.python.org/3/library/traceback.html](https://docs.python.org/3/library/traceback.html)

[23] Albert Zeyer & CPython Core Developers. Issue #113939: `traceback.clear_frames` does not clear locals when there have been previous access to `f_locals` (2024) [https://github.com/python/cpython/issues/113939](https://github.com/python/cpython/issues/113939)

[24] Thomas Kowalski (Datadog `dd-trace-py`) & CPython Core Developers. Issue #148891 & PR #148928: Crash in HAMT during garbage collection (2026) [https://github.com/python/cpython/issues/148891](https://github.com/python/cpython/issues/148891)

[25] OpenTelemetry Python Contributors. Issue #2606: Runtime context fails to detach token (2022–2026) [https://github.com/open-telemetry/opentelemetry-python/issues/2606](https://github.com/open-telemetry/opentelemetry-python/issues/2606)

[26] Sylvain Mouquet, Thomas Grainger (CPython). Issue #118944: Contextvars + async generator + break + finally (2024) [https://github.com/python/cpython/issues/118944](https://github.com/python/cpython/issues/118944)

[27] Celery Contributors. Issue #8882 & PR #9799: Memory Leak on Unhandled Exceptions (2024–2025) [https://github.com/celery/celery/issues/8882](https://github.com/celery/celery/issues/8882)

[28] aiohttp Contributors. Issue #10535 & PR #10556: Memory Leak Due to Cyclic References in Traceback (2025) [https://github.com/aio-libs/aiohttp/issues/10535](https://github.com/aio-libs/aiohttp/issues/10535)

[29] Starlette Contributors. Issue #2893 & PR #2911: Raise exception from background task on `BaseHTTPMiddleware` introduced a bug (2025) [https://github.com/Kludex/starlette/issues/2893](https://github.com/Kludex/starlette/issues/2893)

[30] Starlette Contributors. PR #3341: Break the exception context cycle when collapsing task group errors (2026) [https://github.com/Kludex/starlette/pull/3341](https://github.com/Kludex/starlette/pull/3341)

---

上一篇：[PY-10｜语言机制与异步｜async/await、asyncio 事件循环与 Task/Future 调度](./10-coroutines-asyncio-loop.md) · [目录](./README.md) · 下一篇：[PY-12｜语言机制与异步｜元类构造协议、ABC 虚拟子类与 PEP 649 延迟注解](./12-metaclasses-abc-annotations.md)
