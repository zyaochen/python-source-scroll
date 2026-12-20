# PY-18｜内存与回收｜内存分配器：pymalloc 三层池、mimalloc 切换与 RSS 留存

> **一句话**：CPython 3.15 针对单锁与无锁两类运行时给出了分工明确的内存分配管线——标准构建下由 64 位 1 MiB Arena / 16 KiB Pool 的 `pymalloc` 承接 ≤512 B 小对象、系统 `malloc` 承接大块与原生扩展；无 GIL 构建（`Py_GIL_DISABLED`）下由 `mimalloc` v2.5.2 以每线程四类私有堆接管全部三域，并用延迟页归还换取多核扩展性。
>
> 🎯 **这篇文档解决什么问题**：讲清 64 位 CPython 3.10 至 3.15 `pymalloc` 为何早已从经典 256 KiB / 4 KiB 升级为 1 MiB Arena / 16 KiB Pool 与 32 档 16 B 对齐块，讲清对象引用归零后容器 RSS 仍居高不下的三道归还闸门（对象池、`pymalloc` 全空闸门与 `glibc`/`musl` 页滞留），讲清无 GIL 强制切换至 `mimalloc` 后的每线程四堆、QSBR 延迟释放与 `MADV_DONTNEED` 延迟归还如何推高 RSS 甚至反噬 3.14t 垃圾回收触发器，并给出 `calc/18.py` 复算算例、三起真实公开事故复盘与 12 条线上排障 Runbook。
>
> 使用方式：适合排查 Python 容器 RSS 阶梯上涨、评估 `LD_PRELOAD` 切换 `jemalloc`、开启 `PYTHONMALLOC=mimalloc` 或迁往 `python3.15t` / `--with-pymalloc-hugepages` 的工程师。文中源码锚定 CPython 3.15.3，公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

- **结论 1（64 位 `pymalloc` 早已告别 256 KiB / 4 KiB）**：自 Python 3.10 引入 3 级基数树（PR `#14474` / `bpo-37448`）以来[[19]](https://github.com/python/cpython/pull/14474)，CPython 3.15.3 在 64 位 LP64 平台默认启用 `USE_LARGE_ARENAS` 与 `USE_LARGE_POOLS`——Arena 为 1 MiB（`ARENA_BITS = 20`），含 64 个 16 KiB Pool（`POOL_BITS = 14`），按 16 B 步长将 1–512 B 划为 32 档（仅 32 位沿用 256 KiB / 4 KiB / 64 档）[[2]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_obmalloc.h)[[11]](https://docs.python.org/3/c-api/memory.html)。512 B 档利用率从 87.5% 升至 96.88%，但单活块钉死整 Arena 的理论放大倍数也升至 65,536 倍。
- **结论 2（对象归零不等于 RSS 下降，须过三道归还闸门）**：对象释放后依次经过类型 freelist、`pymalloc` 1 MiB Arena 全空检查（64/64 Pool 全空且非 `usable_arenas` 末块才 `munmap`[[1]](https://github.com/python/cpython/blob/v3.15.3/Objects/obmalloc.c)）及 >512 B 路径下的 `glibc`/`musl` 原生堆。线上“Python 堆平稳而容器 RSS 线性攀升”，常源自 C 扩展大缓冲穿透 `pymalloc` 后的底层分配器滞留[[27]](https://zapier.com/engineering/celery-python-jemalloc/)[[28]](https://build.betterup.com/chasing-a-memory-leak-in-our-async-fastapi-service-how-jemalloc-fixed-our-rss-creep/)。
- **结论 3（`mimalloc` 接管无 GIL 全三域，并成为标准构建可选项）**：CPython 3.13 内置 Microsoft `mimalloc`[[14]](https://docs.python.org/3/whatsnew/3.13.html)[[18]](https://peps.python.org/pep-0703/)，3.15.3 升级至 v2.5.2 并在无 GIL 构建下将 `PyMem_RawMalloc` 一并切至 `mimalloc`（`gh-144914`）[[15]](https://docs.python.org/3/whatsnew/3.15.html)[[22]](https://github.com/python/cpython/issues/144914)。`Py_GIL_DISABLED` 为每线程拆出 4 个私有 `mi_heap_t`（`MEM` / `OBJECT` / `GC` / `GC_PRE`）与每页三条自由链表消除锁争用[[4]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_mimalloc.h)[[5]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/mimalloc/mimalloc/types.h)；标准构建可通过 `PYTHONMALLOC=mimalloc` 全域切换。
- **结论 4（`mimalloc` 以延迟归还换吞吐，带来新的 RSS 与虚存边界）**：`mimalloc` 在 64 位下默认预留 1 GiB 虚拟 Arena，经段级 10 ms / Arena 级 100 ms 延迟后才通过 `MADV_DONTNEED` 退还物理页，且 CPython 硬编码 `MI_NO_THP = 1`[[6]](https://github.com/python/cpython/blob/v3.15.3/Objects/mimalloc/options.c)[[8]](https://github.com/python/cpython/blob/v3.15.3/Objects/mimalloc/prim/unix/prim.c)。CPython `#135153` 实测 `bench_tomllib_mem.py` RSS 由 `pymalloc` 的 70 MB 增至 `mimalloc` 的 94 MB（+34.3%）与 3.14t 的 106 MB（+51.4%）；延迟归还还曾使 3.14t 基于 OS RSS 的 GC 门控将触发阈值等效放大 40 倍（`#148937`）[[24]](https://github.com/python/cpython/issues/135153)[[25]](https://github.com/python/cpython/issues/148937)。
- **结论 5（Python 3.15 补齐 2 MiB 大页与 VMA 注释，但排障须先定归属域）**：Python 3.15 新增 `--with-pymalloc-hugepages`（2 MiB Arena + `MAP_HUGETLB`，将 128 MiB 堆的 4 KiB TLB 项由 32,768 条压至 64 条）与 Linux `PR_SET_VMA_ANON_NAME` 映射注释[[21]](https://github.com/python/cpython/issues/144319)[[23]](https://github.com/python/cpython/issues/141770)。`tracemalloc` 每追踪一个活块至少消耗 64 B 元数据（1,000 万块多占 610.35 MiB）且对未接入的 C 扩展盲视，排障需联合 `sys._debugmallocstats()`、`/proc/<pid>/maps` 与 `Memray --native`[[9]](https://github.com/python/cpython/blob/v3.15.3/Python/tracemalloc.c)[[30]](https://bloomberg.github.io/memray/)。

本篇沿全书四维展开：结构维度拆解三域接口、64 位 `pymalloc`（1 MiB Arena / 16 KiB Pool / 48 B 头 / 3 级基数树）与 `mimalloc` v2.5.2（32 MiB 段 / 64 KiB Slice / 四类每线程堆）；时序维度追踪 Pool 三态与 Arena 归还守卫、突发后跨层滞留及 QSBR 延迟归还链路；成本维度量化 64 位利用率、单块钉死放大与 `tracemalloc` / 调试钩子税负；演进维度串联 Python 2.3 至 3.15 替换史与三起公开事故，最终收口到 12 条 Runbook。

![CPython 分配器从三层池走向分治与大页](assets/18-pymalloc-mimalloc-arenas/fig-01.svg)

| 章节 | 回答的线上问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | 64 位 Python 小对象到底按多大块切分，何时归还内核 | 三域路由、1 MiB Arena / 16 KiB Pool、3 级基数树、`nfp2lasta` 与 2 MiB 大页 | `sys._debugmallocstats()`、`/proc/<pid>/maps` |
| 第 2 章 | 对象明明释放了，为何容器 RSS 不降反升甚至 OOM | Freelist、Arena 全空闸门、`glibc` 8×核数 arena、`musl` span 与 `malloc_trim` | `MALLOC_ARENA_MAX`、`LD_PRELOAD` `jemalloc` |
| 第 3 章 | 无 GIL 为何强制切 `mimalloc`，开启后为何 RSS 与虚存变大 | 每线程四堆、三自由链表分片、1 GiB 虚存预留、QSBR 与 `MADV_DONTNEED` | `PYTHONMALLOC=mimalloc`、`MIMALLOC_SHOW_STATS=1` |
| 第 4 章 | 五类分配器怎么选，`tracemalloc` 为何与容器监控对不上 | 五方案对照、`tracemalloc` 64 B/块税负与盲区、排障决策树 | `tracemalloc`、`memray --native` |
| 第 5 章 | 真实生产团队在分配器留存与 `mimalloc` 上踩过哪些坑 | Zapier Celery 降 40%、BetterUp `musl` 爬升、CPython `#135153`/`#148937` | `Datadog` / `Memray` / `MIMALLOC_PURGE_DELAY` |
| 第 6 章 | 上线前与排障时怎样用命令和阈值管住 RSS 与大页风险 | 12 条覆盖三层归因、`jemalloc`/`mimalloc` 调优、大页 `SIGBUS` 防护的检查项 | `PYTHONMALLOCSTATS=1`、`-X dev` |

---

## 第 1 章 · CPython 内存分层、三域接口与 pymalloc 三层池内核

### 1.1 四层内存架构与三域分配器接口（PEP 445）

CPython 内存栈按调用方与生命周期分为四层（见 `Include/internal/pycore_obmalloc.h` 架构注释[[2]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_obmalloc.h)）：

- **第 +3 层（类型专属对象池 / Freelist）**：`float`、`tuple`（长度 1–20）、`list`、`dict` 与 `PyDictKeysObject` 释放后先挂入解释器或线程私有定长链表以 $`O(1)`$ 复用。
- **第 +2 层（对象分配器 `PyObject_Malloc`）**：承接绝大多数 Python 对象，标准构建默认走 `pymalloc`，无 GIL 构建强制走 `mimalloc`。
- **第 +1 层（原始与通用内存域 `PyMem_RawMalloc` / `PyMem_Malloc`）**：服务解释器内部缓冲区、语法树、哈希表节点与 C 扩展。
- **第 0 层与 -1 层（C 库分配器与 OS VMM）**：经系统 `malloc`/`free` 或匿名 `mmap`/`munmap`（Windows 为 `VirtualAlloc`/`VirtualFree`）向内核申退页帧。

2013 年 PEP 445 将第 +1/+2 层抽象为三个正交域（`PyMemAllocatorDomain`），支持经 `PyMem_SetAllocator()` 挂钩或替换[[16]](https://peps.python.org/pep-0445/)[[11]](https://docs.python.org/3/c-api/memory.html)：`PYMEM_DOMAIN_RAW` 无需持有 GIL（适合引导期与原生回调）；`PYMEM_DOMAIN_MEM` 承接持有 GIL 的内部缓冲；`PYMEM_DOMAIN_OBJ` 专用于 Python 对象（无 GIL 下按是否受 GC 追踪细分为多堆）。

对照 `Objects/obmalloc.c` 第 432–445 行与第 815–900 行，CPython 3.15.3 四种配置的真实三域路由如下[[1]](https://github.com/python/cpython/blob/v3.15.3/Objects/obmalloc.c)：

| 启动配置（CPython 3.15.3） | `PYMEM_DOMAIN_RAW` | `PYMEM_DOMAIN_MEM` | `PYMEM_DOMAIN_OBJ` | 合法 `PYTHONMALLOC` 取值 |
|---|---|---|---|---|
| 标准构建默认（`!Py_GIL_DISABLED`） | `MALLOC_ALLOC`（系统 `malloc`） | `PYMALLOC_ALLOC`（≤512 B 走池，>512 B 回退 Raw） | `PYMALLOC_ALLOC` | `default` / `debug` / `pymalloc` / `mimalloc` / `malloc` 及 `*_debug` |
| 标准构建 `PYTHONMALLOC=mimalloc` | `MIMALLOC_RAWALLOC` | `MIMALLOC_ALLOC` | `MIMALLOC_OBJALLOC` | 全三域切至 `mimalloc`（`cmdline.rst` 仍留旧述，以 `obmalloc.c:859` 为准） |
| 标准构建 `PYTHONMALLOC=malloc` | `MALLOC_ALLOC` | `MALLOC_ALLOC` | `MALLOC_ALLOC` | 彻底绕过 `pymalloc` 与 `mimalloc` |
| 无 GIL 构建默认（`Py_GIL_DISABLED`） | `MIMALLOC_RAWALLOC`（3.15 新增，原为系统 `malloc`） | `MIMALLOC_ALLOC`（每线程 `HEAP_MEM`） | `MIMALLOC_OBJALLOC`（每线程对象/GC 堆） | 仅接受 `default` / `debug` / `mimalloc` / `mimalloc_debug`[[13]](https://docs.python.org/3/using/cmdline.html) |

需注意一处 3.15 源码变化：`Objects/obmalloc.c` 第 434 行与第 859 行已将无 GIL 默认构建及标准构建 `PYTHONMALLOC=mimalloc` 的 `PYMEM_DOMAIN_RAW` 一并切换至 `MIMALLOC_RAWALLOC`（`gh-144914`）[[22]](https://github.com/python/cpython/issues/144914)，仅不可替换的引导期 `_PyMem_DefaultRawMalloc` 仍直连系统 `malloc`。此外，三域入口统一拒绝超 `PY_SSIZE_T_MAX` 的请求防有符号溢出，并将零字节请求改写为 1 B 以屏蔽平台差异。

### 1.2 64 位 pymalloc 三层几何：1 MiB Arena、16 KiB Pool 与 32 档 Block

许多旧文至今沿用“Arena 256 KiB、Pool 4 KiB、8 B 对齐 64 档”的说法。核对 CPython 3.15.3 的 `Include/internal/pycore_obmalloc.h` 第 137–252 行可知，该参数仅适用于 32 位平台，64 位 LP64 默认早已放大四倍[[2]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_obmalloc.h)：

```c
// Include/internal/pycore_obmalloc.h (CPython 3.15.3)
#if SIZEOF_VOID_P > 4
#  define ALIGNMENT              16     /* 64 位 16 B 对齐 */
#  define ALIGNMENT_SHIFT         4
#  define USE_LARGE_ARENAS
#  if WITH_PYMALLOC_RADIX_TREE
#    define USE_LARGE_POOLS
#  endif
#else
#  define ALIGNMENT               8     /* 32 位 8 B 对齐 */
#  define ALIGNMENT_SHIFT         3
#endif
#define SMALL_REQUEST_THRESHOLD 512
#define NB_SMALL_SIZE_CLASSES   (SMALL_REQUEST_THRESHOLD / ALIGNMENT) // 64位=32, 32位=64
#ifdef USE_LARGE_ARENAS
#  define ARENA_BITS  (defined(PYMALLOC_USE_HUGEPAGES) ? 21 : 20)     /* 2 MiB 或 1 MiB */
#else
#  define ARENA_BITS  18                                              /* 256 KiB */
#endif
#define POOL_BITS     (defined(USE_LARGE_POOLS) ? 14 : 12)            /* 16 KiB 或 4 KiB */
#define MAX_POOLS_IN_ARENA (ARENA_SIZE / POOL_SIZE)                   // 默认 64 个 Pool
```

![64 位 pymalloc 的 1 MiB 区与 16 KiB 池剖面](assets/18-pymalloc-mimalloc-arenas/fig-02.svg)

三层结构在 64 位 LP64 平台上的精确字节布局如下（经 `calc/18.py` 与本机 Python 3.14.7 `sys._debugmallocstats()` 核验）：

1. **Block（32 个尺寸类，16–512 B）**：请求满足 $`1 \le n \le 512`$ 时，经 `(nbytes - 1) >> 4` 映射至 `szidx` 0..31，分配尺寸 `INDEX2SIZE(I) = (I + 1) * 16`（512 B 阈值确保 64 位新建 `dict` 哈希表命中快路径）。请求为 0 或 >512 B 时，`pymalloc_alloc()` 返回 `NULL`，由 `_PyObject_Malloc()` 回退至 `PyMem_RawMalloc()` 并递增 `raw_allocated_blocks`。
2. **Pool（16 KiB = 16,384 B）**：头部放置 `struct pool_header`（4 个 8 B 字段 `ref` / `freeblock` / `nextpool` / `prevpool` + 4 个 4 B 字段 `arenaindex` / `szidx` / `nextoffset` / `maxnextoffset` = 48 B），`POOL_OVERHEAD = 48 B`，可用载荷 16,336 B。每个 Pool 仅服务单一尺寸类，可容块数为：

$$
\text{NUMBLOCKS}(I) = \left\lfloor \frac{\text{POOL\_SIZE} - \text{POOL\_OVERHEAD}}{(I + 1) \times \text{ALIGNMENT}} \right\rfloor = \left\lfloor \frac{16336}{16(I + 1)} \right\rfloor
$$

3. **Arena（1 MiB = 64 个 Pool）**：经 `_PyMem_ArenaAlloc()` 匿名 `mmap`（Windows 用 `VirtualAlloc`）向 OS 批发，由独立倍增数组 `allarenas`（初值 16 槽）追踪元数据。若返回地址未 16 KiB 对齐，首池向上对齐并少计 1 个 Pool（`ntotalpools = 63`）。

按 `calc/18.py` 复算 64 位 16 KiB Pool 的典型尺寸类利用率与尾部量化浪费（$`16336 \bmod \text{block\_size}`$）：

| 尺寸类 `szidx` | Block 大小 | 每 16 KiB Pool 块数 | 尾部量化浪费 | Pool 净利用率（`calc/18.py`） | 典型对应 Python 对象（LP64 标准构建） |
|---|---|---|---|---|---|
| 0 | 16 B | 1,021 | 0 B | 99.71% | 极小内部缓冲 |
| 1 | 32 B | 510 | 16 B | 99.61% | `float`（24 B）、小 `int`（28 B）、`PyDictKeysObject` |
| 2 | 48 B | 340 | 16 B | 99.61% | `list` 头（40 B）、`dict` 头（48 B）、短 `tuple` |
| 3 | 64 B | 255 | 16 B | 99.61% | 短 ASCII `str`（49–64 B）、GC 容器对象 |
| 7 | 128 B | 127 | 80 B | 99.22% | 中等 `str` / 函数与栈帧元数据 |
| 15 | 256 B | 63 | 208 B | 98.44% | 实例内联值数组、中等哈希表 |
| 31 | 512 B | 31 | 464 B | 96.88% | 新建 `dict` 哈希表、较大固定缓冲 |

对比 32 位 4 KiB Pool（可用 4,064 B）：512 B 档在 32 位下仅装 7 块、浪费 480 B（利用率 87.5%），64 位 16 KiB Pool 装 31 块、利用率跃升至 96.88% 且换池频率降为四分之一；同时 16 B 对齐将热表 `usedpools` 档位减半（64 → 32），提升 L1 缓存命中率，代价是 24 B 的 `float` 向上落入 32 B 块多付 8 B 内部填充。

### 1.3 Pool 三态流转、懒切分快路径与 `usedpools` 哨兵奇技

`pymalloc` 在 Arena、Pool、Block 三层均贯彻按需触碰原则，避免提前写入未用虚拟页触发缺页中断白占 RSS。在 `Objects/obmalloc.c` 第 2488–2532 行快路径中[[1]](https://github.com/python/cpython/blob/v3.15.3/Objects/obmalloc.c)：

1. **懒切分（High-Water Mark Bump）**：`allocate_from_new_pool()` 初始化新 Pool 时仅返回第 1 块、把第 2 块挂到 `pool->freeblock`，记下 `nextoffset = POOL_OVERHEAD + 2 * size` 与 `maxnextoffset = POOL_SIZE - size`。后续优先 LIFO 复用 `freeblock` 温热块，耗尽后才由 `pymalloc_pool_extend()` 推进 `nextoffset` 切出新块；因此刚 `mmap` 的 1 MiB Arena 几乎零物理 RSS。
2. **`usedpools[size + size]` 双指针伪装**：为让热表常驻 L1 缓存，`usedpools` 不存完整 48 B 头，仅每档存 2 个指针槽并偏移 `- 2 * sizeof(pymem_block *)`，使 `usedpools[2 * i]` 的 `nextpool`/`prevpool` 刚好落入这两槽。非空快路径只需一次数组寻址、一次指针解引用与 `++pool->ref.count`。

![Pool 三态流转与全空闸门决定 Arena 何时归还 OS](assets/18-pymalloc-mimalloc-arenas/fig-03.svg)

Pool 切出后永久在三态间流转：`used`（$`1 \le \text{ref.count} < N`$，挂于 `usedpools[2 * i]`）、`full`（耗尽后摘离全部链表，任一块释放时由 `insert_to_usedpool()` 插回表头实现近似 LRU 复用）与 `empty`（`ref.count == 0`，摘离 `usedpools` 并挂入 `ao->freepools`，下次可复用于任意尺寸类）。

决定 Arena 能否退还 OS 的代码在 `insert_to_freepool()` 第 2638 行[[1]](https://github.com/python/cpython/blob/v3.15.3/Objects/obmalloc.c)：

```c
// Objects/obmalloc.c:2638 (CPython 3.15.3)
if (nf == ao->ntotalpools && ao->nextarena != NULL) {
    arena_map_mark_used(state, ao->address, 0);
    _PyObject_Arena.free(_PyObject_Arena.ctx, (void *)ao->address, ARENA_SIZE);
    ao->address = 0;
    --narenas_currently_allocated;
    return;
}
```

两条守卫缺一不可：全空守卫 `nf == ao->ntotalpools` 要求 64/64 个 Pool 全部 `ref.count == 0`；防抖守卫 `ao->nextarena != NULL`（`bpo-37257`）故意保留 `usable_arenas` 末位 1 个全空 Arena，避免循环边界反复 `mmap`/`munmap` 抖动。子解释器销毁时，仅当 `leaked == 0` 才释放独立 Arena 与基数树节点，防扩展悬空引用崩溃。

### 1.4 3 级基数树、`nfp2lasta` 排序与 3.15 大页 / VMA 注释演进

`_PyObject_Free(p)` 需判定任意指针 `p` 属于 `pymalloc` 还是系统 `malloc`。Python 3.9 及以前通过向下对齐 4 KiB 试探性读 `pool->arenaindex` 完成判定，不仅把 Pool 锁死在 4 KiB OS 页，还会触发 ASan/Valgrind 误报。

Python 3.10 通过 PR `#14474`（`bpo-37448`）默认启用 3 级基数树（`WITH_PYMALLOC_RADIX_TREE = 1`）[[19]](https://github.com/python/cpython/pull/14474)[[2]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_obmalloc.h)：将 64 位地址高 44 位切为 `15 (TOP) + 15 (MID) + 14 (BOT)`（低 20 位为 1 MiB 偏移），根节点 256 KiB 居 BSS 按需缺页，中间节点 256 KiB，叶节点 128 KiB（存 `tail_hi`/`tail_lo` 处理非理想对齐）。不解引用未知指针即可判定归属，直接解锁 16 KiB Pool 与 1 MiB Arena。与此同时，Python 3.8（`bpo-37029`）引入长度 65 的 `nfp2lasta` 搜寻指针数组，将 `usable_arenas` 按 `nfreepools` 升序维护（最满优先分配，让近空 Arena 尽快排空）的开销由 $`O(N^2)`$ 压到 $`O(1)`$。

Python 3.15 为 `pymalloc` 再添两项底层特性[[15]](https://docs.python.org/3/whatsnew/3.15.html)：

1. **2 MiB 显式大页与 THP 提示（`gh-144319`）**：x86_64 的 4 KiB dTLB 仅 64–128 项，单个 1 MiB Arena（256 页）即可打穿[[21]](https://github.com/python/cpython/issues/144319)。3.15 一方面在普通 `mmap` 后追加 `madvise(MADV_HUGEPAGE)`，另一方面提供 `--with-pymalloc-hugepages` 与运行期 `PYTHON_PYMALLOC_HUGEPAGES=1`，将 Arena 扩至 2 MiB（128 个 Pool）并尝试 `MAP_HUGETLB` / `MEM_LARGE_PAGES`（自动回退常规页），128 MiB 堆所需 TLB 项由 32,768 条降至 64 条（512:1）。代价是两条红线：Linux 大页池耗尽时连 `os.fork()` COW 缺页也会直接送出 `SIGBUS` 杀进程[[13]](https://docs.python.org/3/using/cmdline.html)，且单 16 B 块钉死放大升至 131,072 倍。
2. **Linux 匿名 VMA 注释（`gh-141770`）**：Linux 5.17+ 开启 `-X dev` 或调试构建时，经 `PR_SET_VMA_ANON_NAME` 将 Arena 标为 `[anon:cpython:pymalloc]`（或 `[anon:cpython:pymalloc:hugepage]`），在 `/proc/<pid>/maps` 直接剥离 `pymalloc` 占比[[23]](https://github.com/python/cpython/issues/141770)。

---

## 第 2 章 · RSS 留存的双重真相：pymalloc 钉死、系统分配器滞留与 `malloc_trim`

### 2.1 对象归零而 RSS 不降：三道归还闸门与 65,536 倍钉死算例

批量导入或大报文解析后，`gc.collect()` 已完成、Python 活对象数已回落，但进程 RSS 仍停在高位，根因是释放一条对象到物理页离开 RSS 需连续通过三道闸门：

- **第一道闸门（类型 Freelist 截留）**：`float`、`list`、`dict`、`tuple`（长度 1–20）释放后先留类型缓存池。总量通常仅数 KiB 至数 MiB，不致百 MiB 级 RSS 留存，但 3.13+ 需借 `_PyTraceMalloc_TraceRef` 在复用时刷新栈归属[[9]](https://github.com/python/cpython/blob/v3.15.3/Python/tracemalloc.c)。
- **第二道闸门（`pymalloc` 1 MiB Arena 全空闸门）**：对象回到 Pool `freeblock` 后，即便 255 个 64 B 块已释放 254 个，只要残留 1 个长命对象（缓存键、日志句柄、标签串），该 Pool 无法转 `empty`，所在 1 MiB Arena 也因 `nf < ntotalpools` 无法 `munmap`。
- **第三道闸门（底层 `glibc` / `musl` 堆留存）**：>512 B Python 对象（长字符串、大 `list`/`dict` 数组）与 NumPy、PyArrow、OpenSSL、数据库驱动直接调用的 C `malloc` 全部绕过 `pymalloc`，退还时机完全由底层 C 库决定。

![突发释放后 pymalloc 钉死与底层分配器归还时序对照](assets/18-pymalloc-mimalloc-arenas/fig-04.svg)

按 `calc/18.py` 量化第二道闸门：高峰期生成 1,044,480 个 64 B 对象（每 16 KiB Pool 255 块，每 1 MiB Arena 16,320 块，占满 64 个 Arena、净载荷 63.75 MiB）。峰后释放 99.9939%，仅在 64 个 Arena 各留 1 个 64 B 字符串（4.0 KiB 活数据）。因全部 Arena 满足 `nfreepools == 63 < 64`，无法 `munmap`，4.0 KiB 活数据钉死 64.0 MiB RSS（放大 16,384 倍）；若残留 16 B 最小块，单块钉死 1 MiB 放大 65,536 倍（较 32 位 256 KiB 时代的 16,384 倍放大 4 倍）。好在被钉死的 63.99 MiB 空槽位可被后续 ≤512 B 分配复用，正常稳态表现为平台期驻留；唯有每次突发都把新长命对象撒进新 Arena 时，RSS 才会阶梯攀升。

### 2.2 穿透 >512 B 边界：`glibc`、`musl`、`jemalloc` 与 `malloc_trim(0)` 边界

生产容器 OOM 更多源于第三道闸门（>512 B 对象与 C/C++/Rust 扩展原生缓冲），三大常见 C 分配器差异显著：

1. **`glibc ptmalloc2`（Debian/Ubuntu/CentOS 默认）**：64 位 Linux 默认裂出至多 $`8 \times \text{CPU 核数}`$ 个 `glibc` arena（8 核即达 64 个），堆顶收缩极易被末尾单个活块阻断，且动态 `M_TRIM_THRESHOLD` 会自适应上调。
   - **限制 arena 数**：设 `MALLOC_ARENA_MAX=2`（或 4）把碎片压在 2–4 个区内，常可降 RSS 数十个百分点。
   - **显式 `malloc_trim(0)`**：在 `glibc` 下可通过 `ctypes.CDLL("libc.so.6").malloc_trim(0)` 或设 `MALLOC_TRIM_THRESHOLD_=65536`（Dask Nanny 默认做法[[29]](https://distributed.dask.org/en/stable/worker-memory.html)）退还空闲连续页。两条红线：对 `pymalloc` 1 MiB 匿名映射完全无效；通过 `LD_PRELOAD` 切至 `jemalloc` 后严禁再调 `libc.so.6` `malloc_trim(0)`，否则可能跨分配器崩溃。
2. **`musl`（Alpine 默认）**：`mallocng` 按多页连续 span 管理，仅当整条 span 全空才退还 OS。高并发异步服务中各请求的 Arrow/SSL 缓冲交错落入同一 span，产生大量半空 span，使 RSS 近似线性缓爬[[28]](https://build.betterup.com/chasing-a-memory-leak-in-our-async-fastapi-service-how-jemalloc-fixed-our-rss-creep/)。
3. **`jemalloc`（`LD_PRELOAD=.../libjemalloc.so.2`）**：定长 bin + 独立 extent + 后台线程（`background_thread:true`），把闲置页分 `dirty` 与 `muzzy`（`MADV_FREE`），按 `dirty_decay_ms`/`muzzy_decay_ms`（如 1,000 ms）半衰期异步 `madvise` 归还内核，平滑抑制碎片[[27]](https://zapier.com/engineering/celery-python-jemalloc/)。

### 2.3 调试钩子（`PYTHONMALLOC=debug`）的字节哨兵与内存税

排查 C 扩展越界、Use-After-Free 或跨域误释放时，可在发布版直接设 `PYTHONMALLOC=debug`（或 `pymalloc_debug`/`mimalloc_debug`/`malloc_debug`）挂入三域包装器。对照 `Objects/obmalloc.c` 第 2976–3167 行与 `Include/internal/pycore_pymem.h` 第 40–42 行，LP64 每块额外包覆 `PYMEM_DEBUG_EXTRA_BYTES = 24 B`（未开序列号时）[[3]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_pymem.h)：

```text
[ nbytes (8 B, big-endian) | api_id (1 B) | 0xFD * 7 | 载荷 nbytes (初值 0xCD, 释放涂 0xDD) | 0xFD * 8 ]
^--- 底层块首地址 p                                   ^--- 返回调用方指针 data = p + 16
```

头部 16 B 存大端序 `nbytes`、域标记 `api_id`（`'r'`/`'m'`/`'o'`）与 7 B 下溢哨兵 `PYMEM_FORBIDDENBYTE = 0xFD`；载荷分配涂 `0xCD`、释放涂 `0xDD`（无 GIL 下跳过对象头前 `debug_offset` 字节以兼容 QSBR 并发读）；尾部 8 B 涂 `0xFD` 防上溢。按 `calc/18.py` 复算，1,000 万活块仅包装就多耗 228.88 MiB，且 64 B 请求加 24 B 变为 88 B 后落入 96 B 档（多占 32 B、+50%），叠加全量 `memset` 涂字节，仅宜用于测试与 CI。

---

## 第 3 章 · mimalloc 架构、Free-Threading 强制切换与 QSBR 页回收

### 3.1 为什么无 GIL 需要抛弃 pymalloc：每线程四类私有堆与遗弃段托管

`pymalloc` 的 `usedpools`、`usable_arenas` 与基数树全靠 GIL 隐式串行化。PEP 703 拆掉 GIL 后，给 `pymalloc` 加全局互斥锁会让多核小对象分配退化为单核排队；同时无 GIL 需要 GC 脱离全局 `PyGC_Head` 双链表（避免跨核缓存行乒乓）直接遍历容器对象[[18]](https://peps.python.org/pep-0703/)[[20]](https://github.com/python/cpython/issues/113141)。因此 CPython 3.13 内置 Microsoft Research 的 `mimalloc`[[26]](https://github.com/microsoft/mimalloc)，3.15.3 升级至 v2.5.2（`MI_MALLOC_VERSION = 20502`，定义于 `Include/internal/mimalloc/mimalloc.h`）[[4]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_mimalloc.h)。

![无 GIL 下四类线程局部堆与遗弃段跨线程回收拓扑](assets/18-pymalloc-mimalloc-arenas/fig-05.svg)

`Include/internal/pycore_mimalloc.h` 第 12–74 行展示了 `Py_GIL_DISABLED` 下的定制结构[[4]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_mimalloc.h)：

```c
// Include/internal/pycore_mimalloc.h (CPython 3.15.3)
typedef enum {
    _Py_MIMALLOC_HEAP_MEM = 0,      // PyMem_Malloc() 内部缓冲
    _Py_MIMALLOC_HEAP_OBJECT = 1,   // 非 GC 对象（float / str / bytes）
    _Py_MIMALLOC_HEAP_GC = 2,       // 无前置头 GC 容器对象
    _Py_MIMALLOC_HEAP_GC_PRE = 3,   // 带前置头（__dict__ / weakref）GC 对象
    _Py_MIMALLOC_HEAP_COUNT         // = 4
} _Py_mimalloc_heap_id;

#define MI_NO_THP 1                 // 禁用 Linux THP 防 RSS 膨胀
#define MI_GUARDED 0                // 禁用 guard page 防干扰 GC 块布局
#define MI_VISIT_ABANDONED 1        // 允许 GC 遍历退出线程遗弃段

struct _mimalloc_interp_state { mi_subproc_t *subproc; };
struct _mimalloc_thread_state {
    mi_heap_t *current_object_heap;
    mi_heap_t heaps[_Py_MIMALLOC_HEAP_COUNT];
    mi_tld_t tld;                   // 线程局部数据，分配无锁
    int initialized;
    struct llist_node page_list;    // 待过 QSBR 宽限期的空页链表
};
```

这套结构带来三项核心收益：（1）每线程仅操作自身 `heaps[0..3]`，热路径零全局锁；（2）无 GIL GC（见 [PY-17](./17-cyclic-gc-incremental.md)）直接调用 `mi_heap_visit_blocks()` 扫描 `HEAP_GC`/`HEAP_GC_PRE` 对应页，省去 16 B `PyGC_Head` 双链表且跳过非 GC 对象；（3）线程退出时残留活块的段转入解释器级 `interp->mimalloc.subproc` 成为遗弃段，由其他线程按 `max_segment_reclaim`（默认 10%）认领复用，并经 `MI_VISIT_ABANDONED = 1` 照常纳入 GC 扫描。

### 3.2 mimalloc v2.5.2 内存层次与三自由链表分片

与 `pymalloc` 仅管 ≤512 B 不同，`mimalloc` 覆盖全尺寸。对照 CPython 3.15.3 `types.h` 与 `Objects/mimalloc/arena.c`[[7]](https://github.com/python/cpython/blob/v3.15.3/Objects/mimalloc/arena.c)，64 位四层布局为：

- **Arena（默认 1 GiB 虚拟预留）**：`MI_DEFAULT_ARENA_RESERVE = 1024 * 1024` KiB（32 位 128 MiB），原子位图供全进程并发切分；超 8 个后每 8 个尺寸倍增（上限 `MI_MAX_ARENAS = 132`）。
- **Segment（32 MiB 线程段）**：按 32 MiB 对齐，切为 512 个 64 KiB Slice，以 512 位 `mi_commit_mask_t` 实现 64 KiB 粒度提交/反提交。任意指针借 `p & ~(32 MiB - 1)` 即可 $`O(1)`$ 定位段头与 `mi_page_t`，无需基数树。
- **Page（逻辑页，73 个尺寸类 `MI_BIN_HUGE = 73`，约 12.5% 几何步长）**：Small Page（64 KiB / 1 Slice，对象 ≤8 KiB）、Medium Page（512 KiB / 8 Slice，8–64 KiB）、Large Page（独占连续 Slice，64 KiB–16 MiB）与 Huge Page（独立 `MI_SEGMENT_HUGE` 映射，>16 MiB）。

多核吞吐的核心是每页三条自由链表分片（`struct mi_page_s`，`types.h:339–355`）：`free` 仅由归属线程无锁弹出分配；`local_free` 承接本线程释放，迫使 `free` 定期耗尽以触发轻量批处理心跳；`xthread_free` 承接跨线程释放，远端线程单次原子 CAS 压栈不扰主线程，待归属线程 `free` 耗尽时一次原子交换批量接管。

### 3.3 QSBR 宽限期、延迟归还与标准构建切换边界

无 GIL 下允许其他线程无锁读刚释放对象的元数据，故空页须先经 QSBR（详见 [PY-14](./14-brc-qsbr-critical-sections.md)）宽限期方可复用或归还 OS。

![mimalloc 跨线程释放经 QSBR 宽限期再延迟归还 OS](assets/18-pymalloc-mimalloc-arenas/fig-06.svg)

核对 `Objects/obmalloc.c` 第 131–258 行与第 1345–1507 行，CPython 3.15.3 设下四道量化阈值：

- **空页延迟回收（`_PyMem_mi_page_maybe_free`）**：`use_qsbr = 1` 的空页打上 `qsbr_goal` 挂入 `page_list`，累计达 `QSBR_PAGE_MEM_LIMIT = 80 KiB` 才推进全局序号，待全活线程过静默点后放行（3.15 修 `gh-145615` 先 `_mi_page_unfull()` 防满页泄漏）。
- **对象延迟释放队列（`_PyMem_FreeDelayed`）**：`struct _mem_work_chunk` 对齐 4,096 B（`WORK_ITEMS_PER_CHUNK = 254`）；达 `QSBR_DEFERRED_LIMIT = 127` 条或 `QSBR_FREE_MEM_LIMIT = 1 MiB` 时置位 `_PY_EVAL_PROCESS_DELAYED_BIT` 在字节码安全点清扫。
- **OS 延迟归还（`purge_delay` + `MADV_DONTNEED`）**：页归还段/区后并不立刻系统调用，由 `Objects/mimalloc/options.c` 计时[[6]](https://github.com/python/cpython/blob/v3.15.3/Objects/mimalloc/options.c)——Segment 级默认 `purge_delay = 10 ms`（`MIMALLOC_PURGE_DELAY` 可调），Arena 级 `10 × 10 = 100 ms`；到期后经 `prim/unix/prim.c` 在 Linux 调 `MADV_DONTNEED`（macOS 用 `MADV_FREE_REUSABLE`）保留虚存并立刻扣减 RSS[[8]](https://github.com/python/cpython/blob/v3.15.3/Objects/mimalloc/prim/unix/prim.c)。
- **缩容 `realloc` 差异**：`pymalloc_realloc()` 缩容 ≥25%（`4 * nbytes <= 3 * size`）即搬迁；`mimalloc` 仅在 `nbytes < size / 2` 时搬迁，减少拷贝但留更多内部余量。

上线 `mimalloc` 前需核对两条容器边界：其一，CPython 硬编码 `MI_NO_THP = 1` 禁 Linux THP 防 RSS 膨胀；其二，64 位默认预留 1 GiB 虚拟 Arena 且 `arena_eager_commit = 2`，在严设 `RLIMIT_AS`（`ulimit -v`）或 `vm.overcommit_memory = 2` 的容器中易触发 `MemoryError`，需用 `MIMALLOC_ARENA_RESERVE` 与 `MIMALLOC_ARENA_EAGER_COMMIT=0` 收窄。

---

## 第 4 章 · 分配器横向对照、诊断观测工具链与选型决策

### 4.1 五类 CPython 分配器配置横向对照

五类常见部署方案在三域路由、OS 归还粒度、多核扩展与 RSS 上的取舍如下：

![五类 CPython 分配器方案在吞吐与 RSS 归还上的取舍](assets/18-pymalloc-mimalloc-arenas/fig-07.svg)

对照时需分清两条边界：（1）标准构建下 `LD_PRELOAD` `jemalloc` 管住的是 >512 B Python 大块与 C/C++/Rust 扩展的原生 `malloc`（≤512 B 仍走 `pymalloc`）；而 `PYTHONMALLOC=mimalloc` 替换 Python 三域、打破 1 MiB 钉死，但默认不拦截 C 扩展直调的系统 `malloc`。（2）`PYTHONMALLOC=malloc` 透传全部分配至系统库，小对象吞吐降 10%–30%，但剥离池化遮蔽，专用于配合 Valgrind / ASan / `jemalloc prof` 精查越界与泄漏。

### 4.2 观测工具链：`sys._debugmallocstats()`、`tracemalloc` 税负盲区与 `Memray`

不同工具观测四层栈的不同切面，混用口径极易误判：

| 工具 / 接口 | 观测层级 | 可见 `pymalloc` 留存 | 可见 C 扩展 `malloc` | 线上常驻开销 |
|---|---|---|---|---|
| `sys._debugmallocstats()` | 第 +2/+3 层（分配器 + freelist） | 是（逐档 Pool 与 Arena 数） | 否（仅 `raw_allocated_blocks`） | 瞬时极低，可配 `PYTHONMALLOCSTATS=1` |
| `tracemalloc`（PEP 454）[[17]](https://peps.python.org/pep-0454/) | 第 +1/+2 层（挂钩三域） | 否（仅存活用户请求字节） | 仅见显式调 `PyTraceMalloc_Track` 库 | 高：每活块 ≥64 B + 全局 `TABLES_LOCK()` |
| `/proc/<pid>/maps`（3.15 `-X dev`） | 第 -1 层（内核 VMA） | 是（`[anon:cpython:pymalloc]`） | 是（`[heap]` 与其余匿名 `mmap`） | 极低（内核静态元数据） |
| Bloomberg `Memray --native`[[30]](https://bloomberg.github.io/memray/) | 第 0/+1/+2 层全栈 | 结合高水位与原生符号 | 是（拦截 `malloc`/`mmap` 与 C++/Rust 栈） | 中（适合灰度/压测/按需 attach） |

核对 `Python/tracemalloc.c` 与 `Include/internal/pycore_tracemalloc.h` 可解释为何生产切忌长开 `tracemalloc.start(25)`[[10]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_tracemalloc.h)[[12]](https://docs.python.org/3/library/tracemalloc.html)：其一，每次三域分配/释放均需争抢进程全局互斥锁 `TABLES_LOCK()`，在无 GIL `3.15t` 下也会重新串行化全进程分配（未开启时借原子读 `tracing` 零锁跳过）；其二，64 位下每追踪一个活块至少消耗 64 B（`trace_t` 16 B + `_Py_hashtable_entry_t` 32 B + 均摊桶槽 16 B），一条 25 帧 packed 调用栈另占 312 B，1,000 万活块仅哈希表元数据就吃掉 610.35 MiB；其三，`tracemalloc.get_traced_memory()` 既不计入 `pymalloc` 被钉死的空闲 Arena，也看不见 Arrow、`libsnowflakeclient`、OpenSSL 等原生 `malloc` 缓冲，因此 RSS 与 `tracemalloc` 出现数百 MiB 差值时须立即转用 `sys._debugmallocstats()` 与 `Memray --native`。

### 4.3 生产分配器排障与切换决策树

![排查线上 RSS 居高不下先定归属域再选分配器调优](assets/18-pymalloc-mimalloc-arenas/fig-08.svg)

落地四步准则：

1. **先判真泄漏**：若 `tracemalloc` / `gc.get_objects()` 与 RSS 同斜率增长，先修全局缓存、闭包或 `__traceback__` 引用滞留（见 [PY-11](./11-contextvars-hamt-exceptions.md)、[PY-16](./16-refcount-immortal-weakref.md)）。
2. **原生/大块占大头 → `LD_PRELOAD` `jemalloc`**：`Memray --native` 或 `smaps_rollup` 确认增量在原生堆时，Alpine/`musl` 与多核 `glibc` 服务首选 `libjemalloc.so.2` + `background_thread:true,dirty_decay_ms:1000,muzzy_decay_ms:1000`；无法换 `.so` 则先压 `MALLOC_ARENA_MAX=2`。
3. **`pymalloc` 低占用 Arena 堆积 → 隔离生命周期或评估 `mimalloc`**：`sys._debugmallocstats()` 见可用块与空池占比超 40% 时，批处理任务优先拆独立短命子进程，长驻服务可灰度对比 `PYTHONMALLOC=mimalloc`。
4. **已在 `mimalloc`/`3.15t` 高 RSS → 观测再调优**：先看 `MIMALLOC_SHOW_STATS=1`，无 GIL 容器预留 +25% 预算，勿盲设 `MIMALLOC_PURGE_DELAY=0` 换吞吐崩塌。

横向对照 [Go 源码长卷](https://zyaochen.github.io/go-source-scroll/) 与 [SRE-Runtime · 03 Python 与 Node.js/V8 内存运维](https://zyaochen.github.io/sre-runtime/03-python-node-memory-gc/)：Go 由统一分级堆与后台 `scavenger` 管住全部分配，而 CPython 生态横跨 Python 池与原生 C 库，治理必须盯紧双域。

---

## 第 5 章 · 典型故障与公开事故：碎片放大、跨层盲区与延迟归还反噬

### 5.1 【公开事故】Zapier Celery Python 工作池碎片与 Swap 膨胀：切换 `jemalloc` 压降 40% 峰值内存（2017 年 12 月）

- **时间与组织**：2017 年 12 月 14 日由 Zapier 联合创始人兼 CTO Bryan Helmig 在 Zapier 工程博客公开复盘[[27]](https://zapier.com/engineering/celery-python-jemalloc/)。
- **线上现象**：生产环境约 150 个 Python + Celery 实例（AWS `m3.2xlarge`、`-w 92`、单进程约 320 MB）运行数小时后，单节点频繁出现 8–12 GB Swap 占用，但任务吞吐未显著下滑；重度依赖 Swap 还阻塞了团队向无高速本地盘的新一代 AWS 机型迁移。
- **根因诊断**：高 Swap 却低缺页劣化正是典型的分配器冷碎片指纹——海量逻辑已释放、不再触碰的冷页滞留在底层 `glibc` 堆中未还给内核，OS 被迫将其换出至 Swap。
- **处置与量化效果**：零业务代码改动，仅通过 `LD_PRELOAD=/usr/local/lib/libjemalloc.so` 切换底层分配器，同流量下平均峰值内存从 `glibc` 的 38.8 GB 降至 `jemalloc 3.5.1` 的 26.6 GB（-30%），升至 `jemalloc 5.0.1` 后再降至 22.7 GB（-40%），解除 Swap 与机型升级阻塞。

### 5.2 【公开事故】BetterUp 异步 FastAPI 特征服务 `Lens` 线性 RSS 攀升：Python 堆平稳下的 `musl` 跨页钉死（2025 年 9 月）

- **时间与组织**：2025 年 9 月 22 日由 BetterUp 机器学习工程师 Jesse Sun 在 BetterUp 工程博客公开复盘[[28]](https://build.betterup.com/chasing-a-memory-leak-in-our-async-fastapi-service-how-jemalloc-fixed-our-rss-creep/)。
- **线上现象**：基于 `python:3.13-alpine` 与异步 FastAPI 的特征服务 `Lens` 于 8 月 6 日接入 `snowflake-python-connector` 后，容器 RSS 自 180 MB 基线以约 1.25 MB/小时 近似线性爬升，触发基于内存利用率的 Kubernetes HPA 冗余扩容，低峰期也将 Pod 拉至上限推高 AWS 成本。
- **根因拆解**：Datadog 持续剖析显示 Python 堆平稳，排除连接/游标泄漏。深挖依赖链确认 `libsnowflakeclient` 与 Apache Arrow 分配的大量 >512 B 列式缓冲绕过 `pymalloc` 直达 Alpine `musl` `malloc`；异步并发下不同请求缓冲交错落入同一 span，而 `musl` 仅在整条 span 全空时归还 OS，致半空 span 持续累积呈伪泄漏斜率。
- **处置与量化效果**：通过 `LD_PRELOAD=/usr/lib/libjemalloc.so.2` 与 `background_thread:true,dirty_decay_ms:1000,muzzy_decay_ms:1000` 替换原生分配器；上线观测 9 小时（含两次约 8 倍突发流量），RSS 爬升率从 1.25 MB/小时 压降一个数量级至 0.12 MB/小时。

### 5.3 【公开事故】CPython 3.14t `mimalloc` 延迟归还推高基准 RSS 并反噬分代 GC 触发器（2025 年 6 月–2026 年 10 月）

- **时间与组织**：2025 年 6 月至 2026 年 10 月由 CPython 核心开发者 Neil Schemenauer、Sam Gross 与 Tim Peters 在 `python/cpython#135153` 与 `python/cpython#148937` 诊断收口[[24]](https://github.com/python/cpython/issues/135153)[[25]](https://github.com/python/cpython/issues/148937)。

![mimalloc 延迟归还推高基准 RSS 并拖慢 3.14t 回收](assets/18-pymalloc-mimalloc-arenas/fig-09.svg)

- **现象一（`#135153`：`mimalloc` 延迟归还放大基准 RSS 34%–51%）**：Python 3.14 下 `bench_tomllib_mem.py` 五组实测对照如下（百分比经 `calc/18.py` 复算）：标准 `pymalloc` 基线 70 MB；标准 `PYTHONMALLOC=mimalloc` 升至 94 MB（+34.3%），但仅设 `MIMALLOC_PURGE_DELAY=0` 即回落至 72 MB（+2.9%，单靠清零延迟抹掉 22 MB 差额）；无 GIL `3.14t` 默认达 106 MB（+51.4%），设 `MIMALLOC_PURGE_DELAY=0` 回落至 88 MB（+25.7%，余 18 MB 为 32 B 头、四类线程堆与 QSBR 队列）。叠加 `mimalloc` 缩容搬迁门限更保守（<50% 对比 `pymalloc` ≤75%），核心团队确认该增幅是吞吐换短期 RSS 的取舍，不宜默认清零 `purge_delay`。
- **现象二（`#148937`：延迟归还反噬 OS RSS 门控，3.14t GC 阈值膨胀 40 倍）**：3.14.0 曾加入“自上次 GC 起 OS RSS 增幅不足 10% 则推迟 GC”的优化。但在 `mimalloc` 延迟归还下，GC 释放后物理页未立即退还导致 OS RSS 停在高位，后续新循环垃圾直接复用缓存空页使 RSS 迟迟不达 +10%，最终将 3.14t 回收阈值等效推迟 40 倍（净增 80,000 对象才全量回收）。社区于 2026 年彻底移除基于 OS RSS 的推迟逻辑，改用未追踪纯元组优化（`gh-142562`）将基准从 2.3 s 压至 0.19 s。另据 [PY-13](./13-gil-free-threading-subinterp.md)，3.15 在 `#144914` 将无 GIL Raw 域一并切至 `mimalloc`，三域现已全面服从延迟归还语义。

### 5.4 【示意】大促后 RSS 阶梯留存与 `tracemalloc` 盲区算例

以下为按机制构造的示意场景，数字为算例（全部由 `calc/18.py` 复算），不对应真实公司。

某 4 核、1 GiB `memory.max` 容器上的 Python 3.15 聚合 API，稳态 RSS 160.0 MiB（运行时基础 48.0 MiB + Python 活堆 80.0 MiB + 原生缓冲 32.0 MiB），默认 4 核 `glibc` 允许裂出 32 个 arena。大促峰值瞬时生成 128 MiB ≤512 B 小对象（128 个 1 MiB `pymalloc` Arena）与 240.0 MiB >512 B 原生缓冲，峰值 RSS 528.0 MiB。峰后释放 99.9% 小对象与 98% 原生缓冲，仅 0.13 MiB 缓存键散落于 96 个 Arena（余 32 个全空，31 个 `munmap` 归还，1 个按 `bpo-37257` 防抖保留，故 `pymalloc` 留存 97.0 MiB）。三种配置对比如下（`calc/18.py`）：

| 运行配置（`calc/18.py`） | 小对象池留存 | 原生缓冲留存 | 峰后真实 RSS | `tracemalloc` 活堆 | 监控盲区（RSS − tracemalloc） |
|---|---|---|---|---|---|
| 方案 A：默认 `pymalloc` + `glibc`（75% 碎片留存） | 97.0 MiB（活数据 0.13 MiB） | 180.0 MiB | 437.0 MiB | 80.13 MiB | 356.87 MiB |
| 方案 B：`pymalloc` + `LD_PRELOAD` `jemalloc`（10% 留存） | 97.0 MiB | 24.0 MiB | 281.0 MiB（-35.7%） | 80.13 MiB | 200.87 MiB |
| 方案 C：`PYTHONMALLOC=mimalloc` + `jemalloc`（64 KiB 归还） | 6.0 MiB（96 × 64 KiB 页） | 24.0 MiB | 190.0 MiB | 80.13 MiB | 109.87 MiB |

方案 A 中，容器 RSS 停在 437.0 MiB 而 `tracemalloc` 仅报 80.13 MiB，356.87 MiB 隐没于 `pymalloc` 钉死（96.87 MiB）与 `glibc` 32 个 arena（180.0 MiB）；单靠 `LD_PRELOAD` `jemalloc` 即可降峰后 RSS 35.7% 至 281.0 MiB，配合 64 KiB 页级归还或短命子进程隔离可进一步压回 190.0 MiB。

---

## 第 6 章 · Runbook：RSS 留存排障、分配器切换与 `mimalloc` / 大页上线检查

- [ ] **用 `sys._debugmallocstats()` 量化 `pymalloc` 钉死率**：执行 `python3.15 -c "import sys; sys._debugmallocstats()"` 或设 `PYTHONMALLOCSTATS=1`；若可用块加空池字节占比超 Arena 总容量 40%，确认 1 MiB 钉死，将批处理拆入短命子进程或灰度评估 `PYTHONMALLOC=mimalloc`。
- [ ] **拆解容器 RSS 与 Python 活堆跨层归属**：Linux 5.17+ 开启 `-X dev` 检查 `/proc/<PID>/maps` 中的 `[anon:cpython:pymalloc]` 与 `[heap]`，对照 `tracemalloc.get_traced_memory()`；若 RSS 超 `tracemalloc` 2 倍且 `pymalloc` 占比 <35%，锁定原生缓冲路径。
- [ ] **用 `Memray --native` 追查隐藏 C 扩展碎片**：灰度执行 `memray run --native -o /tmp/trace.bin <app>` 并生成 `memray flamegraph --leaks /tmp/trace.bin`，排查 Arrow、`libsnowflakeclient`、OpenSSL、NumPy 等高水位，区分线性真泄漏与阶梯碎片。
- [ ] **严控生产 `tracemalloc` 帧深与时长**：勿在千万活块服务常驻 `tracemalloc.start(25)`（每块 ≥64 B、总元数据可超 610 MiB 且全局锁串行化分配）；按需采样限帧深 ≤3、时长 ≤5 分钟，结束后调 `tracemalloc.stop()`。
- [ ] **多核 `glibc` 容器先行收窄 `MALLOC_ARENA_MAX`**：≥4 核容器暂不换 `.so` 时设 `MALLOC_ARENA_MAX=2`（重 C 并发放宽至 4），压测确认 P99 退化 <3% 且 RSS 降幅 >15% 后固化。
- [ ] **Alpine/`musl` 或重原生服务灰度切 `jemalloc`**：配 `LD_PRELOAD=/usr/lib/libjemalloc.so.2` 与 `MALLOC_CONF="background_thread:true,dirty_decay_ms:1000,muzzy_decay_ms:1000"`，验收连续 6 小时含突发压测 RSS 斜率 <0.2 MiB/小时，并清除全部 `ctypes` 调 `libc.so.6` `malloc_trim(0)` 代码防崩溃。
- [ ] **隔离 `PYTHONMALLOC=debug` 仅跑 CI 与复现**：在 CI 跑 `PYTHONMALLOC=debug pytest` 捕 `0xFD` 越界、`0xDD` 释放后读与跨域误释放；生产部署清单拦截 `*_debug`，避免 24 B/块包装及档位跳升带来 30%–50% 堆膨胀。
- [ ] **核验 `mimalloc` 与容器 `RLIMIT_AS` / `overcommit` 兼容**：启用 `PYTHONMALLOC=mimalloc` 或 `python3.15t` 前查 `ulimit -v` 与 `vm.overcommit_memory`；若设 `overcommit_memory=2` 或 `RLIMIT_AS < 2 GiB`，显式收窄 `MIMALLOC_ARENA_RESERVE` 并置 `MIMALLOC_ARENA_EAGER_COMMIT=0` 防启动 `MemoryError`。
- [ ] **用 `MIMALLOC_SHOW_STATS=1` 评估延迟归还而非盲清零**：预发核对 `reserved`/`committed`/`purged`；仅内存极紧且允许吞吐换内存时微调 `MIMALLOC_PURGE_DELAY`（默认 10 ms）并压测，勿直接硬设 0。
- [ ] **为 `python3.15t` 预留内存预算并清理非法 `PYTHONMALLOC`**：容器 `memory.max` 较标准 `3.15` 预留 ≥+25% 余量（吸收 32 B 头、四类线程堆与 QSBR 80 KiB/1 MiB 队列），并清除不兼容的 `PYTHONMALLOC=pymalloc`/`malloc`。
- [ ] **启用 3.15 2 MiB 大页前核查大页池与 `fork` 红线**：配 `PYTHON_PYMALLOC_HUGEPAGES=1` 前确认宿主机 `nr_hugepages` 容余 ≥1.5 倍峰值堆且运行期无 `os.fork()`（大页耗尽 COW 缺页直接 `SIGBUS` 杀进程）；多进程改 `spawn` 或保持默认 1 MiB Arena。
- [ ] **固化环境变量秒级回退与水位熔断**：`LD_PRELOAD`/`MALLOC_CONF`/`PYTHONMALLOC`/`MIMALLOC_*` 全走部署环境变量；灰度 RSS 越 `memory.max` 80% 或 P99 涨超 15% 时先摘除覆盖变量回退止血再离线复盘。

---

## 延伸阅读

- **本书相邻篇目**：
  - [PY-01｜对象与容器｜PyObject、PyTypeObject、属性查找与描述符协议](./01-pyobject-type-descriptor.md) — LP64 下 16 B 与 32 B 对象头如何决定对象落入哪个 `pymalloc` 尺寸类。
  - [PY-02｜对象与容器｜int、float、str 与 bytes 的内存布局与驻留](./02-int-float-str-bytes.md) — 小对象紧凑表示与类型专属 freelist 细节。
  - [PY-11｜语言机制与异步｜ContextVar、HAMT 持久化字典与异常组传播](./11-contextvars-hamt-exceptions.md) — `__traceback__` 持帧引发的对象滞留与循环引用。
  - [PY-13｜并发与并行｜GIL 演化、PEP 703 Free-Threading 与子解释器](./13-gil-free-threading-subinterp.md) — 无 GIL 构建的 15%–20% 内存税与 `cpython#144914` Raw 域切换背景。
  - [PY-14｜并发与并行｜无 GIL 内部基石：偏向引用计数、QSBR 与细粒度临界区](./14-brc-qsbr-critical-sections.md) — 支撑 `mimalloc` 安全页回收的 QSBR 宽限期原理。
  - [PY-16｜内存与回收｜引用计数、永生对象、弱引用与析构陷阱](./16-refcount-immortal-weakref.md) — `fork()` 写时复制页雪崩与 PEP 683 永生对象。
  - [PY-17｜内存与回收｜循环垃圾回收：从三代分代到增量 GC 与无 GIL 停顿](./17-cyclic-gc-incremental.md) — 无 GIL GC 如何直接遍历 `HEAP_GC` / `HEAP_GC_PRE` 与遗弃段。
  - [PY-22｜生态、扩展与诊断｜PEP 669 零开销监控、Tachyon 采样剖析与进程外调试](./22-monitoring-tachyon-debugging.md) — 线上内存与 CPU 联合剖析方法。
- **兄弟系列在线对照**：
  - [SRE-Runtime · 03 Python 与 Node.js/V8 内存运维](https://zyaochen.github.io/sre-runtime/03-python-node-memory-gc/) — 容器 OOM 治理、cgroup 内存口径与多语言运行时对照。
  - [Go 源码长卷](https://zyaochen.github.io/go-source-scroll/) — 对照 Go 原生分级分配器（`mcache`/`mcentral`/`mheap`）与后台 `scavenger` 归还机制。
  - [SRE-System](https://zyaochen.github.io/sre-system/) — 虚拟内存、缺页中断、TLB 大页与 `MADV_DONTNEED` / `MADV_FREE` 内核语义。

## 参考文献

[1] CPython Core Developers. CPython 3.15.3 `Objects/obmalloc.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Objects/obmalloc.c](https://github.com/python/cpython/blob/v3.15.3/Objects/obmalloc.c)

[2] CPython Core Developers. CPython 3.15.3 `Include/internal/pycore_obmalloc.h` (2026) [https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_obmalloc.h](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_obmalloc.h)

[3] CPython Core Developers. CPython 3.15.3 `Include/internal/pycore_pymem.h` (2026) [https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_pymem.h](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_pymem.h)

[4] CPython Core Developers. CPython 3.15.3 `Include/internal/pycore_mimalloc.h` (2026) [https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_mimalloc.h](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_mimalloc.h)

[5] Microsoft Research / CPython Core Developers. CPython 3.15.3 `Include/internal/mimalloc/mimalloc/types.h` (2026) [https://github.com/python/cpython/blob/v3.15.3/Include/internal/mimalloc/mimalloc/types.h](https://github.com/python/cpython/blob/v3.15.3/Include/internal/mimalloc/mimalloc/types.h)

[6] Microsoft Research / CPython Core Developers. CPython 3.15.3 `Objects/mimalloc/options.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Objects/mimalloc/options.c](https://github.com/python/cpython/blob/v3.15.3/Objects/mimalloc/options.c)

[7] Microsoft Research / CPython Core Developers. CPython 3.15.3 `Objects/mimalloc/arena.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Objects/mimalloc/arena.c](https://github.com/python/cpython/blob/v3.15.3/Objects/mimalloc/arena.c)

[8] Microsoft Research / CPython Core Developers. CPython 3.15.3 `Objects/mimalloc/prim/unix/prim.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Objects/mimalloc/prim/unix/prim.c](https://github.com/python/cpython/blob/v3.15.3/Objects/mimalloc/prim/unix/prim.c)

[9] CPython Core Developers. CPython 3.15.3 `Python/tracemalloc.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Python/tracemalloc.c](https://github.com/python/cpython/blob/v3.15.3/Python/tracemalloc.c)

[10] CPython Core Developers. CPython 3.15.3 `Include/internal/pycore_tracemalloc.h` (2026) [https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_tracemalloc.h](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_tracemalloc.h)

[11] Python Documentation. Memory Management — C API Reference (2026) [https://docs.python.org/3/c-api/memory.html](https://docs.python.org/3/c-api/memory.html)

[12] Python Documentation. `tracemalloc` — Trace memory allocations (2026) [https://docs.python.org/3/library/tracemalloc.html](https://docs.python.org/3/library/tracemalloc.html)

[13] Python Documentation. Command line and environment (`PYTHONMALLOC`, `PYTHONMALLOCSTATS`, `PYTHON_PYMALLOC_HUGEPAGES`) (2026) [https://docs.python.org/3/using/cmdline.html](https://docs.python.org/3/using/cmdline.html)

[14] Python Documentation. What's New In Python 3.13: Bundled mimalloc library (2024) [https://docs.python.org/3/whatsnew/3.13.html](https://docs.python.org/3/whatsnew/3.13.html)

[15] Python Documentation. What's New In Python 3.15: Raw mimalloc, pymalloc hugepages & VMA naming (2026) [https://docs.python.org/3/whatsnew/3.15.html](https://docs.python.org/3/whatsnew/3.15.html)

[16] Victor Stinner. PEP 445 – Add new APIs to customize Python memory allocators (2013) [https://peps.python.org/pep-0445/](https://peps.python.org/pep-0445/)

[17] Victor Stinner. PEP 454 – Add a new tracemalloc module to trace Python memory allocations (2013) [https://peps.python.org/pep-0454/](https://peps.python.org/pep-0454/)

[18] Sam Gross. PEP 703 – Making the Global Interpreter Lock Optional in CPython (2023) [https://peps.python.org/pep-0703/](https://peps.python.org/pep-0703/)

[19] Neil Schemenauer (CPython). PR #14474 (`bpo-37448`): Add radix tree implementation for obmalloc `address_in_range()` (2021) [https://github.com/python/cpython/pull/14474](https://github.com/python/cpython/pull/14474)

[20] Sam Gross (CPython). Issue #113141: Mimalloc differences from upstream (2023–2026) [https://github.com/python/cpython/issues/113141](https://github.com/python/cpython/issues/113141)

[21] Pablo Galindo Salgado (CPython). Issue #144319: Add huge pages support for pymalloc (2026) [https://github.com/python/cpython/issues/144319](https://github.com/python/cpython/issues/144319)

[22] Kumar Aditya (CPython). Issue #144914: Use mimalloc as raw memory allocator in free-threading (2026) [https://github.com/python/cpython/issues/144914](https://github.com/python/cpython/issues/144914)

[23] Roman Donchenko, Donghee Na (CPython). Issue #141770: Name arenas allocated by `mmap` in `_PyMem_ArenaAlloc` for debugging (2025–2026) [https://github.com/python/cpython/issues/141770](https://github.com/python/cpython/issues/141770)

[24] Neil Schemenauer, Tim Peters, Antoine Pitrou (CPython). Issue #135153: Increased memory usage with mimalloc (2025–2026) [https://github.com/python/cpython/issues/135153](https://github.com/python/cpython/issues/135153)

[25] Neil Schemenauer, Sam Gross (CPython). Issue #148937: GC in 3.14t can defer too much, resulting in high memory use (2026) [https://github.com/python/cpython/issues/148937](https://github.com/python/cpython/issues/148937)

[26] Daan Leijen (Microsoft Research). mimalloc: A compact general purpose allocator with excellent performance (2019–2026) [https://github.com/microsoft/mimalloc](https://github.com/microsoft/mimalloc)

[27] Bryan Helmig (Zapier Engineering). Decreasing RAM Usage by 40% Using jemalloc with Python & Celery (2017) [https://zapier.com/engineering/celery-python-jemalloc/](https://zapier.com/engineering/celery-python-jemalloc/)

[28] Jesse Sun (BetterUp Engineering). Chasing a Memory 'Leak' in our Async FastAPI Service: How jemalloc Fixed Our RSS Creep (2025) [https://build.betterup.com/chasing-a-memory-leak-in-our-async-fastapi-service-how-jemalloc-fixed-our-rss-creep/](https://build.betterup.com/chasing-a-memory-leak-in-our-async-fastapi-service-how-jemalloc-fixed-our-rss-creep/)

[29] Dask Distributed Contributors. Worker Memory Management Documentation (2026) [https://distributed.dask.org/en/stable/worker-memory.html](https://distributed.dask.org/en/stable/worker-memory.html)

[30] Bloomberg. Memray: The endgame memory profiler for Python (2026) [https://bloomberg.github.io/memray/](https://bloomberg.github.io/memray/)

---

上一篇：[PY-17｜内存与回收｜循环垃圾回收：从三代分代到增量 GC 与无 GIL 停顿](./17-cyclic-gc-incremental.md) · [目录](./README.md) · 下一篇：[PY-19｜生态、扩展与诊断｜import 系统、模块锁死锁、冻结模块与 PEP 810 延迟导入](./19-import-system-lazy-imports.md)
