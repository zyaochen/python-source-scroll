# PY-04｜对象与容器｜dict、set 与 frozendict：紧凑哈希、键共享与插入保序

> **一句话**：CPython 的哈希容器从 Python 3.3 键共享、3.4 SipHash、3.6 紧凑双数组、3.11 Unicode 专表与对象内联值，一路演进至 Python 3.15 的 PEP 814 内建 `frozendict`，每一代改动都在用更密的字节排布与更窄的锁边界换取内存效率、缓存局部性与并发安全。
>
> 🎯 **这篇文档解决什么问题**：逐字段拆解 CPython 3.15.3 中 `PyDictObject`、`PyDictKeysObject`、`PyDictUnicodeEntry`、`PySetObject` 与 `PyFrozenDictObject` 的内存排布与探查算法，讲清 `dict` 为何插入保序且只删不缩容、`set` 为何坚持 9 步线性扫描、SipHash-1-3 如何挡住 HashDoS 却不覆盖整数取模碰撞、以及 PEP 814 `frozendict` 如何在无 GIL 下堵住构造期 GC 竞态，并给出可复算的字节算例、三起公开事故复盘与 12 条上线检查项。
>
> 使用方式：适合排查字典内存留存、实例属性退化、哈希碰撞抖动，以及评估 Python 3.15 `frozendict` 与无 GIL 并发读写的工程师。文中源码锚定 CPython 3.15.3，公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

- **结论 1（紧凑双数组与 Unicode 专表的双重压薄）**：Python 3.6 落地 Raymond Hettinger 的紧凑双数组方案[[10]](https://mail.python.org/pipermail/python-dev/2012-December/123028.html)[[18]](https://docs.python.org/3/whatsnew/3.6.html)，将哈希桶拆成 1/2/4/8 B 变宽有符号索引 `dk_indices[]` 与追加式实体 `dk_entries[]`，将 3.5 的稀疏内存压降 20%–25%，并使插入保序于 3.7 正式纳入语言规范[[19]](https://docs.python.org/3/whatsnew/3.7.html)。Python 3.11 进一步为纯 `str` 键拆出 16 B 的 `PyDictUnicodeEntry`（复用 `PyASCIIObject.hash` 缓存，较 24 B `PyDictKeyEntry` 每槽省 8 B）[[2]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_dict.h)[[20]](https://docs.python.org/3/whatsnew/3.11.html)：LP64 下 1,000 项 `str` 字典仅占 26,032 B，较通用表省 29.6%，较 3.5 旧表省 47.1%。
- **结论 2（键共享与内联值压薄实例属性，但存在明确退化红线）**：PEP 412 分体键表（`DICT_KEYS_SPLIT`）让同类实例共享类型 `ht_cached_keys` 上唯一一份纯 `str` 键表（上限 `SHARED_KEYS_MAX_SIZE = 30`）[[11]](https://peps.python.org/pep-0412/)；Python 3.11 起 `Py_TPFLAGS_INLINE_VALUES` 直接将 `PyDictValues` 嵌进对象本体并惰性物化 `__dict__`[[1]](https://github.com/python/cpython/blob/v3.15.3/Objects/dictobject.c)。100 万个 8 属性实例走内联值仅占 91.55 MiB（96 B/例）；若动态属性破 30 槽或混入 1 个非精确 `str` 键退化为合并表，字典存储升至 259.40 MiB（2.83 倍）乃至 602.72 MiB（6.58 倍）。
- **结论 3（`del` 永不缩容且无 GIL 禁复用墓碑）**：`delitem_common()` 仅在 `dk_indices[]` 写入墓碑 `DKIX_DUMMY`（`-2`）并递减 `ma_used`，既不回增 `dk_usable` 也不触发 `dictresize()`[[1]](https://github.com/python/cpython/blob/v3.15.3/Objects/dictobject.c)。曾装入 50,000 个字符串键的表删至 100 项后仍留存 1,922,480 B，是新建同规模表（3,328 B）的 577.7 倍。在 `Py_GIL_DISABLED` 下，`is_unusable_slot()` 更禁止插入时复用 `DKIX_DUMMY`，以换取并发无锁读一致性。
- **结论 4（`set` 坚持混合线性探查，SipHash-1-3 只防字节串不防整数）**：`Objects/setobject.c` 面向高比例未命中成员测试，保留内嵌 `smalltable[8]`（216 B）、60% 负载阈值、`LINEAR_PROBES = 9` 连续缓存行扫描与 4×/2× 分段扩容[[5]](https://github.com/python/cpython/blob/v3.15.3/Objects/setobject.c)[[6]](https://github.com/python/cpython/blob/v3.15.3/Include/cpython/setobject.h)。字符串经 28C3 HashDoS（CVE-2012-1150）[[23]](https://nvd.nist.gov/vuln/detail/CVE-2012-1150)[[24]](https://www.ocert.org/advisories/ocert-2011-003.html)后从 FNV 迁至 PEP 456 SipHash-2-4[[13]](https://peps.python.org/pep-0456/)，又于 3.11 切至默认 SipHash-1-3[[7]](https://github.com/python/cpython/blob/v3.15.3/Python/pyhash.c)[[25]](https://github.com/python/cpython/issues/73596)；但整数、浮点与 `Decimal` 仍对梅森素数 $`2^{61} - 1`$ 确定性取模，不受 `PYTHONHASHSEED` 保护。
- **结论 5（Python 3.15 PEP 814 `frozendict` 补齐不可变哈希映射）**：历经 PEP 416 被拒[[12]](https://peps.python.org/pep-0416/)与 PEP 603 HAMT 分叉[[16]](https://peps.python.org/pep-0603/)后，Python 3.15 借 PEP 814 引入内建 `frozendict`[[17]](https://peps.python.org/pep-0814/)[[21]](https://docs.python.org/3/whatsnew/3.15.html)。它直接继承 `object`，在 `PyDictObject` 后追加 8 B `ma_hash`（空表 72 B），兼顾 $`O(1)`$ 查询、保序迭代、顺序无关哈希与 $`O(1)`$ 浅拷贝；经 `cpython#151722` 修复后推迟至构造完成才调用 `_PyObject_GC_TRACK()`，消除无 GIL 并发读取半成品的竞态[[27]](https://github.com/python/cpython/issues/151722)。

本篇沿全书四维展开：结构维度拆解 `PyDictKeysObject` 双数组、`PyDictUnicodeEntry`、类共享内联值、`PySetObject` 与 `PyFrozenDictObject` 的 LP64 布局；时序维度追踪二次探查、`set` 9 步缓存行扫描、迭代重入校验与 `frozendict` 构造竞态；成本维度量化 3.5 至 3.15 体积降幅、键共享退化放大倍数、删不缩容留存与 HashDoS $`O(n^2)`$ 比较次数；演进维度串联 PEP 412 / 416 / 456 / 468 / 584 / 603 / 814 的取舍，并以三起公开事故与百万实例算例收口到 12 条 Runbook。

![CPython 哈希容器从稀疏单表走向紧凑与不可变](assets/04-dict-set-frozendict/fig-01.svg)

| 章节 | 回答的线上问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | `dict` 如何做到省内存又保序，为何删光键后内存不降 | 紧凑双数组、`PyDictUnicodeEntry`、`perturb >>= 5` 与 `DKIX_DUMMY` | `sys.getsizeof()`、`tracemalloc` |
| 第 2 章 | 为何百万级业务对象内存陡增数倍，动态属性何时退化 | PEP 412 分体键表（30 槽上限）、内联值与退化红线 | `sys.getsizeof(obj.__dict__)`、`__static_attributes__` |
| 第 3 章 | `set` 查找为何更吃缓存行，SipHash-1-3 防不住什么 | `LINEAR_PROBES = 9`、60% 负载、SipHash-1-3 与 $`2^{61}-1`$ 取模 | `sys.hash_info`、`PYTHONHASHSEED` |
| 第 4 章 | `frozendict` 比 `MappingProxyType` 强在哪，容器如何选型 | `PyFrozenDictObject` 8 B `ma_hash`、顺序无关哈希与选型决策树 | `calc/04.py`、`collections.abc.Mapping` |
| 第 5 章 | 哈希碰撞、键共享与无 GIL 不可变容器踩过哪些真实漏洞 | CVE-2012-1150、`cpython#161693`/`#140551`、`cpython#151722`/`#152235` | AddressSanitizer、ThreadSanitizer、`gdb` |
| 第 6 章 | 生产环境如何守住内存、抗碰撞与并发安全基线 | 12 条覆盖种子审计、删不缩容巡检、键共享与 `frozendict` 的检查项 | CI 扫描、堆采样与内存预算门禁 |

---

## 第 1 章 · 紧凑双数组与开放寻址：`PyDictObject` 的结构、探查与扩容

### 1.1 从稀疏单表到紧凑双数组：一次重构同时解决内存、缓存与保序

Python 3.5 及更早版本的 `dict` 采用单数组开放寻址表：长度为 $`2^k`$ 的数组中每个桶直接存放 24 B 的 `PyDictKeyEntry`（`me_hash`、`me_key`、`me_value` 各 8 B）。由于开放寻址将负载上限限制在 2/3，整张表至少有三分之一的 24 B 桶常年空置或留存墓碑；迭代 `d.items()` 需扫过全部 $`2^k`$ 槽位跳过空洞，缓存利用率低且顺序受哈希散布支配。

2012 年 12 月 Raymond Hettinger 提出紧凑双数组方案[[10]](https://mail.python.org/pipermail/python-dev/2012-December/123028.html)：将单表劈成前后两段——前段 `dk_indices[]` 只存自适应宽度的有符号整型下标（1 / 2 / 4 / 8 B）负责哈希寻址，后段 `dk_entries[]` 仅分配 `USABLE_FRACTION(dk_size)` 个槽位，按插入顺序紧密追加实体。PyPy 率先验证后，Inada Naoki 在 Python 3.6 合入 CPython，典型字典内存缩减 20%–25%，同步支撑了 PEP 468 保留 `**kwargs` 顺序[[14]](https://peps.python.org/pep-0468/)[[18]](https://docs.python.org/3/whatsnew/3.6.html)；Python 3.7 正式将插入保序写入语言规范[[19]](https://docs.python.org/3/whatsnew/3.7.html)。

### 1.2 `PyDictObject`、`PyDictKeysObject` 与 `PyDictUnicodeEntry` 源码拆解

对照 CPython 3.15.3 的 `Include/cpython/dictobject.h` 与 `Include/internal/pycore_dict.h`，一张字典由外壳 `PyDictObject`、键表 `PyDictKeysObject` 及分体模式下的 `PyDictValues` 组成[[2]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_dict.h)[[3]](https://github.com/python/cpython/blob/v3.15.3/Include/cpython/dictobject.h)[[4]](https://github.com/python/cpython/blob/v3.15.3/Objects/dictnotes.txt)：

```c
// Include/cpython/dictobject.h (CPython 3.15.3, LP64 标准构建 = 48 B; 含 PyGC_Head = 64 B)
typedef struct {
    PyObject_HEAD                  // 16 B (Py_GIL_DISABLED 下为 32 B)
    Py_ssize_t ma_used;            // 8 B: 当前活跃键值对数量
    uint64_t _ma_watcher_tag;      // 8 B: [0..7] watcher, [8..11] 变更计数, [32..63] 无GIL唯一ID
    PyDictKeysObject *ma_keys;     // 8 B: 指向哈希索引 + 实体（空字典指向永生 Py_EMPTY_KEYS）
    PyDictValues *ma_values;       // 8 B: NULL=合并表; 非NULL=分体表值数组
} PyDictObject;
```

核心键表 `struct _dictkeysobject` 头部仅 32 B，尾部柔性数组 `char dk_indices[]` 连续拼接索引表与实体数组[[2]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_dict.h)：

```c
// Include/internal/pycore_dict.h (CPython 3.15.3, LP64 标准构建头部 = 32 B)
typedef enum {
    DICT_KEYS_GENERAL = 0,         // 通用键表：实体为 24 B PyDictKeyEntry
    DICT_KEYS_UNICODE = 1,         // 纯精确 str 合并表：实体为 16 B PyDictUnicodeEntry
    DICT_KEYS_SPLIT   = 2          // 类实例共享分体表：纯 str 键，值存 ma_values
} DictKeysKind;

typedef struct { Py_hash_t me_hash; PyObject *me_key; PyObject *me_value; } PyDictKeyEntry;     // 24 B
typedef struct { PyObject *me_key; PyObject *me_value; } PyDictUnicodeEntry;                    // 16 B

struct _dictkeysobject {
    Py_ssize_t dk_refcnt;          // 8 B: 键表引用计数（Py_EMPTY_KEYS 为 PY_SSIZE_T_MIN 永生）
    uint8_t dk_log2_size;          // 1 B: 桶数 = 1 << dk_log2_size
    uint8_t dk_log2_index_bytes;   // 1 B: dk_indices[] 字节数 = 1 << dk_log2_index_bytes
    uint8_t dk_kind;               // 1 B: DictKeysKind
#ifdef Py_GIL_DISABLED
    PyMutex dk_mutex;              // 1 B: 无 GIL 保护共享键表修改（标准构建为 1 B 对齐填充）
#endif
    uint32_t dk_version;           // 4 B: 键版本标签，供 PEP 659 特化与 JIT 校验，变更即清零
    Py_ssize_t dk_usable;          // 8 B: dk_entries[] 剩余可追加槽位数
    Py_ssize_t dk_nentries;        // 8 B: dk_entries[] 已追加高水位（含已删空洞）
    char dk_indices[];             // 后接 (1 << dk_log2_index_bytes) B 索引 + usable * entry_size
};
```

这套布局包含四处关键工程折中[[1]](https://github.com/python/cpython/blob/v3.15.3/Objects/dictobject.c)：

1. **有符号自适应索引宽度**：`dk_indices[]` 需用 `-1` 表示空桶 `DKIX_EMPTY`、`-2` 表示墓碑 `DKIX_DUMMY`，因而采用有符号整型。`dictkeys_get_index()` 按 `dk_log2_size` 分四档取值：$`\text{dk\_size} \le 128`$ 用 1 B `int8_t`（正下标上限 127，覆盖 `USABLE_FRACTION(128) = 85`）；$`256 \le \text{dk\_size} \le 32,768`$ 用 2 B `int16_t`；$`2^{16} \le \text{dk\_size} \le 2^{31}`$ 用 4 B `int32_t`；更大表升至 8 B `int64_t`。
2. **Python 3.11 的 `PyDictUnicodeEntry` 专表优化**：模块全局表、`**kwargs`、JSON 对象与实例属性绝大多数仅用精确 `str` 作键，而 `PyUnicodeObject` 已在 `PyASCIIObject.hash` 缓存了哈希值（见 [PY-02](./02-int-float-str-bytes.md)）。`DICT_KEYS_UNICODE` 直接砍掉实体里的 8 B `me_hash`，查询时经 `unicode_get_hash()` 零计算读取，每槽由 24 B 压至 16 B[[20]](https://docs.python.org/3/whatsnew/3.11.html)。一旦插入任意非精确 `str` 键（如 `int` 或 `str` 子类），`insert_combined_dict()` 会立即调用 `insertion_resize(mp, 0)` 将其永久降级为 24 B/槽的 `DICT_KEYS_GENERAL`。
3. **空字典共享永生 `Py_EMPTY_KEYS`**：`{}` 与 `dict()` 将 `ma_keys` 指向静态永生对象 `empty_keys_struct`（`dk_refcnt = PY_SSIZE_T_MIN`），零堆分配且无跨核计数争用；首次写入才经 `insert_to_emptydict()` 分配最小表（`PyDict_MINSIZE = 8`，`USABLE_FRACTION(8) = 5`）。
4. **单块分配与 Freelist**：`new_keys_object()` 一次 `PyMem_Malloc()` 连续分配头部、索引与实体，并为 `PyDictObject` 与 `dk_size = 8` 纯 `str` 键表维护解释器级 freelist，削减短命关键字参数字典的分配开销。

![紧凑双数组与 Unicode 专表把每槽压薄至 16 B](assets/04-dict-set-frozendict/fig-02.svg)

按 `calc/04.py` 复算 LP64 标准构建下（`sys.getsizeof()` 含 16 B `PyGC_Head`）四种布局的精确字节占用（与 Python 3.14.7 实测逐字节吻合）：

| 键值对数 $`n`$ | 桶数 `dk_size` | 3.5 稀疏单表 | 3.6–3.10 通用紧凑表（24 B/槽） | 3.11+ Unicode 紧凑表（16 B/槽） | 3.15 `frozendict`（Unicode） | Unicode 较 3.5 节余 | Unicode 较通用表节余 |
|---|---|---|---|---|---|---|---|
| 0（空表） | 0（共享空键） | 288 B | 64 B | 64 B | 72 B | 77.8% | 0.0% |
| 5 | 8 | 288 B | 224 B | 184 B | 192 B | 36.1% | 17.9% |
| 6 | 16 | 480 B | 352 B | 272 B | 280 B | 43.3% | 22.7% |
| 10 | 16 | 480 B | 352 B | 272 B | 280 B | 43.3% | 22.7% |
| 100 | 256 | 6,240 B | 4,688 B | 3,328 B | 3,336 B | 46.7% | 29.0% |
| 1,000 | 2,048 | 49,248 B | 36,952 B | 26,032 B | 26,040 B | 47.1% | 29.6% |
| 50,000 | 131,072 | 3,145,824 B | 2,621,528 B | 1,922,480 B | 1,922,488 B | 38.9% | 26.7% |
| 100,000 | 262,144 | 6,291,552 B | 5,242,960 B | 3,844,864 B | 3,844,872 B | 38.9% | 26.7% |

当 `dk_size` 跨过 65,536（50,000 项）时，`dk_indices[]` 从 2 B `int16_t` 升档为 4 B `int32_t`，Unicode 表相对 3.5 旧表的节余率由 47.1% 略降至 38.9%，但依然稳定节省近四成内存。

### 1.3 二次探查、墓碑状态与 `GROWTH_RATE` 扩容规则

`Objects/dictobject.c` 的 `do_lookup()` 保留了 Tim Peters 定型的扰动线性同余开放寻址[[1]](https://github.com/python/cpython/blob/v3.15.3/Objects/dictobject.c)：

```c
// Objects/dictobject.c (CPython 3.15.3, #define PERTURB_SHIFT 5)
size_t mask = DK_MASK(dk);         // dk_size - 1
size_t perturb = hash;             // 无符号右移，高位逐步介入
size_t i = (size_t)hash & mask;    // 首探取低位，连续整数零冲突
for (;;) {
    ix = dictkeys_get_index(dk, i);
    if (ix >= 0) {
        int cmp = check_lookup(mp, dk, ep0, ix, key, hash);
        if (cmp < 0) return cmp;
        else if (cmp) return ix;
    }
    else if (ix == DKIX_EMPTY) return DKIX_EMPTY;
    perturb >>= PERTURB_SHIFT;
    i = mask & (i * 5 + perturb + 1);
}
```

这段探查循环建立在三条核心性质上：第一，首探 `hash & mask` 让连续整数键 `0, 1, 2, ...` 零冲突落入连续槽；第二，不含扰动时 $`j_{t+1} = (5j_t + 1) \bmod 2^k`$ 是满周期 $`2^k`$ 的全槽位遍历（如 8 槽表按 `0->1->6->7->4->5->2->3` 走遍全表），叠加 `perturb >>= 5` 后哈希高位迅速打散低位相同的聚集键，且当无符号 `perturb` 最终归零时仍保证在有限步内触达 `DKIX_EMPTY` 终止；第三，`Objects/dictnotes.txt` 实验表明字典热键常驻缓存且命中率高，冲突时线性扫描相邻槽反增聚集，因此 `do_lookup()` 不做线性扫描，只手工两路展开循环并为精确 `str` 提供 `compare_unicode_unicode()`（先比指针同一性再比哈希与 `unicode_eq`，不触发任意 Python `__eq__`）[[4]](https://github.com/python/cpython/blob/v3.15.3/Objects/dictnotes.txt)。

![dict 槽位与键表形态在删改与混键下的状态流转](assets/04-dict-set-frozendict/fig-03.svg)

理解探查链即可理清负载、删除与无 GIL 的三条硬机制[[1]](https://github.com/python/cpython/blob/v3.15.3/Objects/dictobject.c)：

- **66.7% 负载上限与 `GROWTH_RATE = ma_used * 3`**：`#define USABLE_FRACTION(n) (((n) << 1) / 3)` 决定可写槽位上限（`8 -> 5`、`16 -> 10`）。`dk_usable` 归零触发 `insertion_resize()` 时，按 `GROWTH_RATE(d) = d->ma_used * 3` 取不小于该值的最小 2 的幂。该公式历经四代演进：3.2 的 `used * 4` → 3.3 的 `used * 2` → 3.4–3.6.0（`bpo-17563`）的 `used * 2 + capacity / 2` → 3.7（`bpo-33205`）定型的 `used * 3`。旧 `+ capacity / 2` 在 3.6 紧凑表下因实体槽不再原地复用导致大表几乎永不缩容，改为 `used * 3` 后既在纯增长时精准翻倍（$`3 \cdot \frac{2}{3}N = 2N`$），又允许删空大半后在下一次 `insertion_resize()` 按需缩容。
- **`del d[k]` 永不缩容与 `popitem()` 特例**：`delitem_common()` 仅写 `DKIX_DUMMY`（`-2`）、清空实体槽指针并减 `ma_used`，不递增 `dk_usable`、不回退 `dk_nentries`、也不调用 `dictresize()`。按 `calc/04.py` 算例，50,000 项 `str` 字典（1,922,480 B）删至 100 项后体积纹丝不动，是同规模新建表（3,328 B）的 577.7 倍。唯有 `dict_popitem_impl()` 从 `dk_entries[]` 尾部跳过空洞弹出最后一项并回退 `dk_nentries` 保摊还 $`O(1)`$，但仍因索引留墓碑而不能增加 `dk_usable`。
- **标准构建 vs 无 GIL 的墓碑分歧**：`Objects/dictobject.c` 第 1833 行 `is_unusable_slot()` 规定：

```c
// Objects/dictobject.c:1832-1840 (CPython 3.15.3)
static inline int
is_unusable_slot(Py_ssize_t ix)
{
#ifdef Py_GIL_DISABLED
    return ix >= 0 || ix == DKIX_DUMMY;   // 无 GIL 禁止复用墓碑，保护无锁读探查链
#else
    return ix >= 0;                       // 标准 GIL 允许 find_empty_slot 复用 DKIX_DUMMY
#endif
}
```

无 GIL 模式下，并发无锁读（`_Py_dict_lookup_threadsafe`）可能正遍历索引表，若写线程将 `DKIX_DUMMY` 原地覆盖为新下标会引发错读或漏读，因而禁止复用直到 `dictresize()` 经 QSBR 延迟回收旧表（详见 [PY-14](./14-brc-qsbr-critical-sections.md)）。

---

## 第 2 章 · 键共享（Split Table）与对象内联值：把类实例字典压薄 60%

### 2.1 PEP 412 分体键表与 Python 3.11+ 对象内联值机制

典型 Python 服务里数量最多的字典并非显式 `{}`，而是百万级同类对象的 `obj.__dict__`。同类实例在 `__init__` 里写入几乎一致的属性名集合，若每例各自持有一份 `PyDictKeysObject`，哈希索引与键指针便被重复拷贝百万次。2012 年 Mark Shannon 在 PEP 412 提出键共享分体字典（Python 3.3 落地）[[11]](https://peps.python.org/pep-0412/)；Python 3.11 进一步引入 `Py_TPFLAGS_INLINE_VALUES` 与 `Py_TPFLAGS_MANAGED_DICT`，直接把值数组 `PyDictValues` 嵌进实例内存尾部，连 `PyDictObject` 外壳都推迟到访问 `obj.__dict__` 时再按需物化[[1]](https://github.com/python/cpython/blob/v3.15.3/Objects/dictobject.c)[[20]](https://docs.python.org/3/whatsnew/3.11.html)。

对照 `Objects/dictobject.c`（第 7304–7404 行）与 `Include/internal/pycore_dict.h`，整条快路径分三步[[1]](https://github.com/python/cpython/blob/v3.15.3/Objects/dictobject.c)[[2]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_dict.h)：

1. **类创建期预建共享键表（`_PyDict_NewKeysForClass`）**：在 `PyHeapTypeObject->ht_cached_keys` 上分配一份 `DICT_KEYS_SPLIT` 键表，固定取 `NEXT_LOG2_SHARED_KEYS_MAX_SIZE = 6`（`dk_size = 64`，总计 768 B），并将 `dk_usable` 封顶为 `SHARED_KEYS_MAX_SIZE = 30`。若编译器收集到了类的 `__static_attributes__` 元组，还会预先把这些静态属性名填入共享键表。
2. **实例化期收缩预留与内联值布局（`_PyObject_InitInlineValues`）**：每新建一个实例，若 `keys->dk_usable > 1` 则将其减 1，使 `shared_keys_usable_size(keys) = dk_nentries + dk_usable` 在热身约 30 个实例后紧缩至“实际属性数 + 1”。对象本体尾部直接按 `_PyInlineValuesSize(tp)` 划出 `PyDictValues`：4 B 元数据（`capacity`/`size`/`embedded=1`/`valid=1`）、`values[capacity]` 指针数组（未赋值属性填 `NULL`，构成 `Pending` 槽），以及尾随 `uint8_t` 插入顺序数组——因 `30 < 256`，单字节下标即可让不同实例即便赋值顺序不同也各自严格保序。
3. **按需物化（`_PyObject_MaterializeManagedDict`）**：只用 `obj.x` 访问属性时零 `PyDictObject` 分配；访问 `vars(obj)` 或 `obj.__dict__` 时才分配 `PyDictObject`，将其 `ma_keys` 指向 `ht_cached_keys`、`ma_values` 指向内联数组，不复制任何键值。

![同类实例共享键表并内联值数组以压薄 65% 内存](assets/04-dict-set-frozendict/fig-04.svg)

按 `calc/04.py` 精确核算 100 万个 5 属性与 8 属性实例在四种形态下的字典内存（含类上唯一 768 B `ht_cached_keys`，与 Python 3.14.7 实测逐字节核对）：

| 实例属性形态（`calc/04.py`） | 5 属性单实例 | 5 属性百万实例总计 | 8 属性单实例 | 8 属性百万实例总计 | 8 属性相对独立 Unicode 表 |
|---|---|---|---|---|---|
| 路径 1：3.11+ 内联值（未物化 `__dict__`） | 64 B | 61.04 MiB | 96 B | 91.55 MiB | 节省 64.7% |
| 路径 2：物化分体 `__dict__`（共享键表） | 112 B | 106.81 MiB | 136 B | 129.70 MiB | 节省 50.0% |
| 路径 3：退化为独立 `DICT_KEYS_UNICODE` | 184 B | 175.48 MiB | 272 B | 259.40 MiB | 基准（1.00×） |
| 路径 4：混入 1 个非 `str` 键退化 `GENERAL` | 352 B | 335.69 MiB | 632 B | 602.72 MiB | 增至 2.32×（较内联 6.58×） |

向已含 8 个属性的实例 `__dict__` 塞入仅 1 个非精确 `str` 键（如 `int` 或 `StrEnum`）时，CPython 无法走共享路径而调用 `insertion_resize(mp, 0)`：`GROWTH_RATE = 8 * 3 = 24` 将新表桶数一步推升至 `dk_size = 32`（`usable = 21`）且切换 24 B `PyDictKeyEntry`，单实例存储由 96 B 陡增至 632 B（6.58 倍）。

### 2.2 共享退化红线与 `Pending` 槽位的隐藏代价

以下四类操作中的任意一种都会迫使实例脱离 `DICT_KEYS_SPLIT` 转为独立合并表[[1]](https://github.com/python/cpython/blob/v3.15.3/Objects/dictobject.c)：

1. **写入非精确 `str` 键**：`PyUnicode_CheckExact(key)` 为假（含 `int`、`tuple`、`str` 子类与 `enum.StrEnum`）直接触发降级为 `DICT_KEYS_GENERAL`。
2. **类级不同属性名总数超 `SHARED_KEYS_MAX_SIZE = 30`**：若用 `setattr(obj, dynamic_key, val)` 把动态业务键挂在实例上，写满 30 个不同名字后，后续新属性名均迫使实例复制建合并表。
3. **热身收缩后新增未见属性**：前 30 个实例若因 `__init__` 条件分支漏赋可选属性导致 `dk_usable` 缩至 1，后续实例新增未见属性名易耗尽余量退化。在 `__init__` 中将全部可选属性显式置为 `None`，可保证 `__static_attributes__` 静态捕获并保住内联快路径。
4. **调用 `obj.__dict__.popitem()`**：`dict_popitem_impl()` 遇分体表即先调用 `dictresize()` 合并再弹尾项。相比之下，`del obj.attr` 保留分体表，仅将 `ma_values->values[ix]` 置 `NULL` 并更新顺序数组——但这会留下 `key != NULL, value == NULL` 的 `Pending` 槽位，成为第 5.2 节 `cpython#161693` 段错误的直接诱因[[29]](https://github.com/python/cpython/issues/161693)。

### 2.3 迭代变更拦截、`dk_version` 与 PEP 659 字典守卫

查看 `Objects/dictobject.c`（第 5743–5807 行）的 `dictiter_iternextkey_lock_held()`，字典迭代器靠双防线拦截并发或重入修改[[1]](https://github.com/python/cpython/blob/v3.15.3/Objects/dictobject.c)：首行校验 `di->di_used != d->ma_used`（不等即抛 `RuntimeError: dictionary changed size during iteration` 并锁死 `di_used = -1`）；在扫描到下一个非空实体槽后追加检查 `if (di->len == 0)`，拦截“迭代中先删一旧键再插一新键维持长度不变”的绕过，抛出 `RuntimeError: dictionary keys changed during iteration`。

同时，CPython 3.12–3.15 通过 `dk_version` 与 `_ma_watcher_tag` 将字典与自适应特化及 Tier 2 深度绑定[[2]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_dict.h)[[3]](https://github.com/python/cpython/blob/v3.15.3/Include/cpython/dictobject.h)：键结构稳定时分配非零 `dk_version` 供 PEP 659 `LOAD_GLOBAL`/`LOAD_ATTR` 缓存槽位偏移直读（详见 [PY-07](./07-adaptive-specializer-jit.md)），一旦增删键或扩容即清零失效；`_ma_watcher_tag` 低 8 位支撑 `PyDict_AddWatcher()`（预留 ID `0/1/2` 给 builtins/globals/module），高 32 位在无 GIL 构建下存放每字典唯一 ID 以启用线程本地延迟引用计数。

---

## 第 3 章 · `set`/`frozenset` 混合探查与 `Python/pyhash.c` 的 HashDoS 防线

### 3.1 为何 `set` 放弃紧凑双数组而坚守 9 步线性扫描

`dict` 早在 3.6 就迁移至紧凑双数组，但同出 Raymond Hettinger 之手的 `set` 与 `frozenset` 截至 CPython 3.15.3 仍保持单数组稀疏表。其根因刻在 `Include/cpython/setobject.h` 与 `Objects/setobject.c` 中[[5]](https://github.com/python/cpython/blob/v3.15.3/Objects/setobject.c)[[6]](https://github.com/python/cpython/blob/v3.15.3/Include/cpython/setobject.h)：

```c
// Include/cpython/setobject.h (CPython 3.15.3, LP64 标准构建 = 200 B; 含 PyGC_Head = 216 B)
#define PySet_MINSIZE 8
typedef struct { PyObject *key; Py_hash_t hash; } setentry; // 16 B（64 B 缓存行恰好装 4 槽）

typedef struct {
    PyObject_HEAD
    Py_ssize_t fill;                    // Active + Dummy 总数（触发扩容依据）
    Py_ssize_t used;                    // Active 元素数
    Py_ssize_t mask;                    // 表长 - 1（总为 2^k - 1）
    setentry *table;                    // 指向 smalltable 或 malloc 表，永不为 NULL
    Py_hash_t hash;                     // 仅 frozenset 惰性缓存哈希（set 恒为 -1）
    Py_ssize_t finger;                  // set.pop() 游标
    setentry smalltable[PySet_MINSIZE]; // 8 * 16 = 128 B 内嵌小表
    PyObject *weakreflist;
} PySetObject;
```

与 `dict` 多为“已存在键取值 + 保序 + 值指针”不同，`set` 无须保序、无值指针，核心场景是“命中与未命中各占高比例”的成员判定 `x in s` 及集合运算。据此 `Objects/setobject.c` 做了五项差异化设计[[5]](https://github.com/python/cpython/blob/v3.15.3/Objects/setobject.c)：

1. **内嵌 `smalltable[8]` 免二次分配**：4 个及以内元素全程零额外堆分配，但代价是空 `set()` 固定占 216 B（为空 `{}` 64 B 的 3.38 倍），在百万实例里预建空集合会额外消耗约 206 MiB，宜按需延迟初始化。
2. **`LINEAR_PROBES = 9` 混合探查榨干 CPU 缓存行**：`set_do_lookup()`（第 220–248 行）定位首槽 `i = hash & mask` 后，若 `i + 9 <= mask` 则连续用 `entry++` 扫描紧邻 9 个槽位（共 10 槽 = 160 B，仅跨越 2.5–3 条连续 64 B 缓存行，顺应硬件预取）；全部未命中才执行 `perturb >>= 5; i = (i * 5 + 1 + perturb) & mask` 远跳拆链。若改双数组，每次比对反多一次索引解引用与缓存失效。

![set 用 9 步线性扫描榨干缓存行再做随机跳跃](assets/04-dict-set-frozendict/fig-05.svg)

3. **60% 负载阈值与 4×/2× 分段扩容**：为压制线性扫描聚集，`set_add_entry_takeref()` 将扩容阈值收紧至 60%（`so->fill * 5 >= mask * 3` 即扩容），且按 `so->used > 50000 ? so->used * 2 : so->used * 4` 扩表，中小集合每次扩容后瞬时负载压低至约 15%。按 `calc/04.py` 复算顺序 `set.add()` 的扩容台阶（与 Python 3.14.7 实测完全一致）：

| 触发扩容的元素序号 $`n`$ | 扩容后槽位数 | `sys.getsizeof(s)` | 扩容后瞬时负载率 |
|---|---|---|---|
| 5 | 32 | 728 B | 15.6% |
| 19 | 128 | 2,264 B | 14.8% |
| 77 | 512 | 8,408 B | 15.0% |
| 307 | 2,048 | 32,984 B | 15.0% |
| 1,229 | 8,192 | 131,288 B | 15.0% |
| 4,915 | 32,768 | 524,504 B | 15.0% |
| 19,661 | 131,072 | 2,097,368 B | 15.0% |
| 78,643（跨 50,000 切 2×） | 262,144 | 4,194,520 B | 30.0% |

需留意字面量差异：常量字面量 `{1, 2, 3, 4, 5}` 会被编译器折叠为 `frozenset` 后经 `set_update_internal()` 按 `used * 2` 预扩至 16 槽（472 B），而空集合逐项 `add()` 5 次则扩至 32 槽（728 B）。

4. **`finger` 游标保障连续 `set.pop()` 摊还 $`O(1)`$**：`set_pop_impl()` 记住上次弹出的槽位 `so->finger`，下次弹出从 `finger & mask` 续扫回绕，防止逐项清空稀疏表退化为 $`O(N^2)`$。
5. **`frozenset` 免锁读与顺序无关混洗哈希**：`set_compare_frozenset()` 无需加锁与表变更复核；`frozenset_hash()` 对每个元素哈希先做非线性混洗 `_shuffle_bits(h) = ((h ^ 89869747UL) ^ (h << 16)) * 3644798167UL` 再逐项异或并混入 `used`，既屏蔽迭代顺序又防止对称异或抵消，结果原子缓存至 `so->hash`。该算法后来被 PEP 814 复用到 `frozendict_hash()` 中[[1]](https://github.com/python/cpython/blob/v3.15.3/Objects/dictobject.c)。

### 3.2 `Python/pyhash.c` 与 SipHash-1-3：从 HashDoS 破防到速度与安全平衡

当攻击者向开放寻址哈希表连续塞入 $`n`$ 个完全碰撞的键，总比较次数将按二次曲线攀升：

$$
C_{\text{collision}}(n) = \sum_{k=0}^{n-1} k = \frac{n(n - 1)}{2}
$$

按 `calc/04.py` 估算（设单次冲突比对耗时 20 ns）：1,000 个碰撞键仅需 499,500 次比较（约 0.01 s）；10,000 键升至 49,995,000 次（约 1.0 s）；65,536 键高达 2,147,450,880 次（约 42.95 s 独占单核与 GIL）；100,000 键逼近 50 亿次（约 100 s）。

为此 CPython 字符串/字节串哈希历经三代演进（锚定 `Python/pyhash.c`、`Include/pyhash.h` 与 `Python/bootstrap_hash.c`）[[7]](https://github.com/python/cpython/blob/v3.15.3/Python/pyhash.c)[[8]](https://github.com/python/cpython/blob/v3.15.3/Include/pyhash.h)[[9]](https://github.com/python/cpython/blob/v3.15.3/Python/bootstrap_hash.c)：

1. **第一代（≤ 3.3）：修改版 FNV + 随机盐**：早期无密钥 FNV 于 2011 年底在 28C3 遭公开击穿[[23]](https://nvd.nist.gov/vuln/detail/CVE-2012-1150)[[24]](https://www.ocert.org/advisories/ocert-2011-003.html)；2.7.3/3.2.3 急补 `-R` 随机化、3.3 默认开启，但 FNV 缺乏密码学扩散，即使加 128-bit 前后缀盐仍存在通用等价碰撞。
2. **第二代（3.4–3.10）：PEP 456 切换 SipHash-2-4**：Christian Heimes 在 PEP 456 引入 Jean-Philippe Aumasson 与 Daniel J. Bernstein 的 SipHash-2-4（128-bit 随机密钥 `k0/k1`，每 8 B 2 轮压缩 + 4 轮终结）[[13]](https://peps.python.org/pep-0456/)，彻底堵住远程碰撞构造，但在占比最高的短字符串（<16 B）上计算偏重。
3. **第三代（3.11–3.15.3）：默认切换 SipHash-1-3**：经 `cpython#73596` 评估，Python 3.11 将默认算法改为 `Py_HASH_SIPHASH13`（1 轮压缩 + 3 轮终结），保持抗 HashDoS 安全边际的同时使短串哈希提速约 30%[[20]](https://docs.python.org/3/whatsnew/3.11.html)[[25]](https://github.com/python/cpython/issues/73596)；且 `Py_HASH_CUTOFF` 默认置 `0` 禁用短串 DJBX33A 优化，防止短键暴露碰撞缺口。

![CPython 字符串哈希经三代演进走向 SipHash-1-3](assets/04-dict-set-frozendict/fig-06.svg)

工程落地须牢记三条边界[[7]](https://github.com/python/cpython/blob/v3.15.3/Python/pyhash.c)[[9]](https://github.com/python/cpython/blob/v3.15.3/Python/bootstrap_hash.c)：

- **`PYTHONHASHSEED=0` 令密钥归零**：默认启动通过 `getrandom()` / `getentropy()` / `BCryptGenRandom()` 填充 24 B `_Py_HashSecret`；若生产环境设置 `PYTHONHASHSEED=0`，`bootstrap_hash.c` 直接 `memset(secret, 0, secret_size)` 使 SipHash-1-3 沦为公开密钥确定性函数，固定非零整数亦仅走 `lcg_urandom()`，均只适用于离线测试。
- **数值哈希不加盐，按 $`2^{61} - 1`$ 确定性取模**：为守住 `1 == 1.0 == Decimal('1')` 同哈希的语言不变量，`Python/pyhash.c` 对全部数值统一模梅森素数 $`P = 2^{61} - 1 = 2,305,843,009,213,693,951`$（LP64 下 `PyHASH_BITS = 61`），绝不混入 `_Py_HashSecret`。外部可控的大整数数组 `[k * (2**61 - 1) for k in range(50000)]` 可全数撞进哈希值 0，直接绕过 SipHash-1-3。
- **哨兵 `-1` 映为 `-2` 与 `NaN` 指针哈希**：因 C API 以 `-1` 代表异常，所有哈希函数算得 `-1` 均改写为 `-2`（故 `hash(-1) == hash(-2) == -2`）；`_Py_HashDouble()` 遇 `NaN` 改走 `PyObject_GenericHash(inst)`（指针右旋 4 位），避免不同 `NaN` 实例恒撞同槽。

---

## 第 4 章 · Python 3.15 PEP 814 `frozendict` 与容器成本算例、工程选型

### 4.1 十四年长跑：从 PEP 416 被拒、PEP 603 分叉到 PEP 814 落地

Python 长期拥有 `set`/`frozenset` 成对集合，却缺少原生不可变字典：2012 年 Victor Stinner 提出的 PEP 416 因沙箱定位不足被 Guido van Rossum 否决[[12]](https://peps.python.org/pep-0416/)，转而引入 `types.MappingProxyType`；2019 年 Yury Selivanov 提出基于 32 路 HAMT 的持久化映射 PEP 603（`collections.frozenmap`）[[16]](https://peps.python.org/pep-0603/)，虽支持 $`O(\log_{32} n)`$ 结构共享派生，但查询慢于紧凑哈希表且不保序，长期搁置。随着 Free-Threading 并发共享只读配置、`lru_cache` 字典参数与不可变默认参数诉求走强，Victor Stinner 与 Donghee Na 联合提出的 PEP 814 于 2026 年 2 月获批，经 `cpython#141510` 随 Python 3.15 正式进入 `builtins`[[17]](https://peps.python.org/pep-0814/)[[21]](https://docs.python.org/3/whatsnew/3.15.html)[[30]](https://github.com/python/cpython/issues/141510)。

`MappingProxyType` 无法取代 `frozendict` 的四条硬伤：它只是底层可变 `dict` 的 40 B 代理视图，原持有者仍可原地篡改；本身不可哈希；每次查询多一层解引用；且经 `gc.get_referents(proxy)` 即可直接取得底层可变 `dict`[[17]](https://peps.python.org/pep-0814/)。

### 4.2 `PyFrozenDictObject` 在 CPython 3.15.3 中的精准源码实现

PEP 814 直接复用 `Objects/dictobject.c` 的紧凑双数组引擎，零成本继承 `PyDictUnicodeEntry` 16 B 专表、永生 `Py_EMPTY_KEYS` 与插入保序[[1]](https://github.com/python/cpython/blob/v3.15.3/Objects/dictobject.c)[[2]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_dict.h)：

```c
// Include/internal/pycore_dict.h:448-451 (CPython 3.15.3, LP64 标准构建 = 56 B; 含 PyGC_Head = 72 B)
typedef struct {
    PyDictObject ob_base;    // 48 B: 复用 ma_used, _ma_watcher_tag, ma_keys, ma_values
    Py_hash_t ma_hash;       // 8 B: 惰性缓存哈希，初始 -1
} PyFrozenDictObject;
```

核查 `Objects/dictobject.c`（第 5240–5508 行、第 8377–8649 行），五项实现细节直接决定其工程边界[[1]](https://github.com/python/cpython/blob/v3.15.3/Objects/dictobject.c)：

1. **直接继承 `object` 而非 `dict`**：禁用了全部原地修改方法并经 `PyFrozenDict_Check()` 拦截 C API 写入口，彻底堵死 `dict.__setitem__(fd, k, v)` 绕过。代价是 `isinstance(fd, dict)` 返回 `False`；只读接口需改用 `isinstance(x, (dict, frozendict))`、`collections.abc.Mapping` 或 Python 3.15 C API 新增的 `PyAnyDict_Check()`[[3]](https://github.com/python/cpython/blob/v3.15.3/Include/cpython/dictobject.h)[[21]](https://docs.python.org/3/whatsnew/3.15.html)。
2. **零拷贝快路径（$`O(1)`$）**：对精确 `frozendict`，`frozendict(fd)`、`PyFrozenDict_New(fd)`、`fd.copy()` 以及与空映射做并集 `frozendict() | fd`、`fd | {}` 全部直接 `Py_NewRef(self)` 返回，零分配；而从可变 `dict` 构造 `frozendict(d)` 执行 $`O(n)`$ 浅拷贝，高频热点应避免反复冻结大表。
3. **保序迭代，但顺序无关的比较与哈希**：`frozendict` 复用 `dict_richcompare`（`frozendict(a=1, b=2) == {'b': 2, 'a': 1}`），`frozendict_hash()` 对每对键值调用免临时元组的 `frozendict_pair_hash(key_hash, value)` 后再以 `_shuffle_bits()` 异或累加并混入 `ma_used`，原子缓存于 `self->ma_hash`；并用 `_Py_EnterRecursiveCall()` 防止深嵌套溢出 C 栈。注意它属于浅不可变：若包含 `list` 等不可哈希值，对象可正常读但 `hash(fd)` 抛 `TypeError`。
4. **标准库原生接纳**：Python 3.15 的 `copy`、`decimal`、`json`、`marshal`、`plistlib`、`pickle`、`pprint`、`xml.etree.ElementTree`，以及 `eval()`/`exec()`、`type()` 与 `str.maketrans()` 均已支持 `frozendict`[[21]](https://docs.python.org/3/whatsnew/3.15.html)；支持 PEP 584 风格的 `|`（未实现原地 `.nb_inplace_or`，`|=` 回退至 `__or__` 构造新对象而非原地修改）[[15]](https://peps.python.org/pep-0584/)[[17]](https://peps.python.org/pep-0814/)，暂不设专用字面量语法。
5. **无 GIL 免锁读与延迟 GC 追踪**：冻结后读路径、`copy_lock_held_untracked()` 与哈希缓存均无需获取临界区锁；`frozendict_new_untracked()` 推迟至填充完毕才调用 `_PyObject_GC_TRACK()`，并由 `can_modify_dict()` 断言 `!_PyObject_GC_IS_TRACKED(mp)` 且引用唯一。

### 4.3 五类哈希容器横向对照与工程选型决策树

将五类核心哈希容器置于同一对照矩阵，按布局体积、可哈希性与并发边界一览取舍[[22]](https://docs.python.org/3/library/stdtypes.html)：

![五类哈希容器在布局、可哈希性与并发边界上的取舍](assets/04-dict-set-frozendict/fig-07.svg)

按四步选型决策树落地工程选型：

![选哈希容器先判可变性与键共享再定内存模型](assets/04-dict-set-frozendict/fig-08.svg)

1. **纯成员测试与集合代数 → `set` / `frozenset`**：动态去重选 `set` 享 9 步线性扫描；静态白名单选 `frozenset` 享常量折叠与无锁读；可选空集合字段延迟初始化避开 216 B 固定体积。
2. **只读配置快照、默认参数映射、缓存键或多线程共享表 → `frozendict`（Python 3.15+）**：取代 `MappingProxyType` 与防御性 `.copy()`，在 Free-Threading 下兼得零锁读与 $`O(1)`$ 浅拷贝。
3. **百万级同类数据对象（固定属性 ≤ 30 个）→ 规整 `__init__` 保内联值，或 `__slots__`**：全部属性在 `__init__` 显式赋初值且仅用精确 `str` 键（8 属性百万例仅 91.55 MiB）；追求极致紧致且不需动态属性时改用 `__slots__`（详见 [PY-01](./01-pyobject-type-descriptor.md)）。
4. **高频增删动态映射 → `dict`（按需重建防留存，LRU 选 `OrderedDict`）**：峰值萎缩后用 `d = dict(d)` 主动释放旧大表；需要 $`O(1)`$ 调整已有键顺序时继续使用 `OrderedDict.move_to_end()`。

横向对照：Go 1.24+ 在 [Go 源码长卷](https://zyaochen.github.io/go-source-scroll/) 中将 `map` 迁至 SIMD 16 槽控制字节的 Swiss Table，与 Rust `hashbrown`（[Rust 源码长卷](https://zyaochen.github.io/rust-source-scroll/)）一脉相承，二者无须保序且按编译期值类型内联键值；CPython `dict` 则在全动态 `PyObject *` 多态、插入保序、类键共享与 PEP 659 槽位缓存四重约束下，演进出“变宽索引 + 追加实体 + 内联值”的独立路线。

---

## 第 5 章 · 典型故障与公开事故：HashDoS 退化、键共享段错误与 `frozendict` 构造竞态

### 5.1 【公开事故】28C3 哈希碰撞 DoS 漏洞（oCERT-2011-003 / CVE-2012-1150）：FNV 碰撞打满 Web 进程 CPU（2011 年 12 月–2012 年 4 月）

- **时间与组织**：2011 年 12 月 28 日，Alexander Klink 与 Julian Wälde 在第 28 届 Chaos Communication Congress（28C3）披露多语言哈希碰撞 DoS，由 oCERT 发布 `oCERT-2011-003` 通告[[24]](https://www.ocert.org/advisories/ocert-2011-003.html)；2012 年 3 月 10 日 Red Hat 安全团队为 Python 分配 `CVE-2012-1150`（CVSS v2 5.0）[[23]](https://nvd.nist.gov/vuln/detail/CVE-2012-1150)，CPython 以 `bpo-13703` 响应。
- **线上影响与根因**：Python、PHP、Ruby 1.8、Java/Tomcat、V8 等运行时当时均使用无密钥确定性字符串哈希[[24]](https://www.ocert.org/advisories/ocert-2011-003.html)。Web 框架将不可信 HTTP `POST` 表单或 JSON 键直接写入 Python `dict`；攻击者离线用中途相遇法针对 CPython 修改版 FNV 构造数万个完全碰撞的短键，极小流量即可将表单构建退化为 $`O(n^2)`$，长期占满 CPU 致服务拒绝[[23]](https://nvd.nist.gov/vuln/detail/CVE-2012-1150)。
- **修复与长期演进**：2012 年 4 月 Python 2.6.8/2.7.3/3.1.5/3.2.3 急补 `-R` 与 `PYTHONHASHSEED`；3.3 默认开启随机化；3.4 经 PEP 456 迁至 128-bit 随机密钥 SipHash-2-4[[13]](https://peps.python.org/pep-0456/)；3.11 升级至 SipHash-1-3[[25]](https://github.com/python/cpython/issues/73596)。公网服务不可设 `PYTHONHASHSEED=0`，且上游需对大整数键集合限流限量。

### 5.2 【公开事故】CPython 3.15.2 实例键共享 `setdefault` 空指针段错误与 `__eq__` 清表堆越界（2025 年 10 月–2026 年 11 月）

- **时间与组织**：两起针对紧凑/分体字典内部不变量的内存安全漏洞分别在 2025 年 10 月 24 日（`cpython#140551`，YuanchengJiang 模糊测试提报，Mikhail Efimov 与 Inada Naoki 修复）[[26]](https://github.com/python/cpython/issues/140551)与 2026 年 11 月 9 日（`cpython#161693`，研究者在构建 CPython Lean 4 形式化模型时发现并复现于 Python 3.15.2）[[29]](https://github.com/python/cpython/issues/161693)公开披露。
- **事故 A（`cpython#161693`，Python 3.15.2 分体表空指针 SIGSEGV）**：无需多线程、回调或 C 扩展，10 行纯 Python 即可在 3.15.2 稳定触发段错误[[29]](https://github.com/python/cpython/issues/161693)：

```python
class C:
    pass

a = C(); a.x = 1          # 将 'x' 写入 C 的类共享键表 ht_cached_keys
b = C(); b.y = 2          # b.__dict__ 为分体表，'x' 槽值为 NULL（Pending）
class S(str):
    pass                  # 换成标准库 enum.StrEnum 成员同样稳定复现

b.__dict__.setdefault(S('x'), 5)   # Python 3.15.2 SIGSEGV，3.15.3 已修复
```

  **根因与修复**：`dict_setdefault_ref_lock_held()` 仅对精确 `str` 走分体插入快路径；传入 `str` 子类时落入通用 `_Py_dict_lookup()`，命中类共享键 `'x'` 却因本例未赋值而返回非负下标 `ix >= 0` 与 `value == NULL`（`Pending` 槽）。Python 3.15.2 缺失分支仅判定了 `if (ix == DKIX_EMPTY)`，跳过插入直接对 `NULL` 调用 `Py_NewRef(value)` 导致段错误；CPython 次日修复并随 3.15.3 发布，将 `Objects/dictobject.c` 第 4915 行补为 `if (ix == DKIX_EMPTY || value == NULL)`[[1]](https://github.com/python/cpython/blob/v3.15.3/Objects/dictobject.c)[[29]](https://github.com/python/cpython/issues/161693)。
- **事故 B（`cpython#140551`，`__eq__` 清表引发 Unicode 专表堆越界）**：自定义键在 `insertdict()` 查找期借 `__eq__` 回调 `d.clear()`，将 `ma_keys` 重置回标记为 `DICT_KEYS_UNICODE` 的 `Py_EMPTY_KEYS`，绕过入口检查把非 `str` 键写入纯 Unicode 专表；随后 `repr(d)` 经 `unicode_get_hash()` 按字符串头偏移强读 24 B `PyFloatObject`，触发 AddressSanitizer 8 字节 `heap-buffer-overflow`[[26]](https://github.com/python/cpython/issues/140551)。修复在 `insert_combined_dict()` 第 1873 行增加二次校验，发现非精确 `str` 键立即 `insertion_resize(mp, 0)` 转为通用表并反向移植至 3.13/3.14[[1]](https://github.com/python/cpython/blob/v3.15.3/Objects/dictobject.c)。两案共同揭示：`DICT_KEYS_SPLIT` 与 `DICT_KEYS_UNICODE` 隐含严格的类型与空值不变量，凡绕过精确 `str` 快路径或重入清表的边界都极易击穿假设。

### 5.3 【公开事故】Python 3.15 无 GIL 构建下 `frozendict` 与 `frozenset` 构造期 GC 竞态（2026 年 6–7 月）

- **时间与组织**：2026 年 6 月 19 日由 `tonghuaroot` 提报 `cpython#151722`（6 月 29 日由 Donghee Na 与 Victor Stinner 修复关闭）[[27]](https://github.com/python/cpython/issues/151722)；6 月 25 日 Donghee Na（`corona10`）同步查出 `frozenset`/`set` 同源问题 `cpython#152235`（7 月 14 日收口）[[28]](https://github.com/python/cpython/issues/152235)。
- **现象与复现**：在 `--disable-gil --with-thread-sanitizer` 构建上，从自定义映射构造 `frozendict(Evil())` 时，ThreadSanitizer 在 `frozendict_length`、`dictresize` 与 `_PyDict_Next` 实报 Data Race；并发读线程调用 `len()` 观测到同一枚“不可变” `frozendict` 长度按 `0 -> 499 -> 999 -> 1899` 实时增长[[27]](https://github.com/python/cpython/issues/151722)，`frozenset` 构造竞态更直接触发 `set_repr` 段错误[[28]](https://github.com/python/cpython/issues/152235)。

![frozendict 推迟 GC 追踪堵住构造期无锁读竞态](assets/04-dict-set-frozendict/fig-09.svg)

- **根因与根治**：无 GIL 下 `frozendict` 的读与拷贝路径刻意免锁，依赖“对象对外可见后永不变更”的前提。但旧代码在空表刚分配时即调用 `_PyObject_GC_TRACK()` 挂进 GC 链表；`dict_merge()` 回调用户映射 `__getitem__` 期间，代码可通过 `gc.get_objects()` 拿到半成品交给另一线程并发读取，正面撞上主线程的 `insertdict()` 与 `dictresize()`[[27]](https://github.com/python/cpython/issues/151722)。Mark Shannon 指出，对外暴露仍在被修改的不可变对象属于类型语义错误。最终 CPython 团队引入 `frozendict_new_untracked()` 等未追踪构造器，令 `frozendict` 与 `frozenset` 在脱离 GC 链表的私有状态下填满全部条目，返回前才 `_PyObject_GC_TRACK()` 发布，并在 `can_modify_dict()` 中用 `assert(!_PyObject_GC_IS_TRACKED(mp))` 锁定不变量[[1]](https://github.com/python/cpython/blob/v3.15.3/Objects/dictobject.c)。

### 5.4 【示意】百万特征实例键共享退化与大表删不缩容叠加引发的 4 GiB 内存膨胀

以下为按机制构造的示意场景，数字为算例（全部由 `calc/04.py` 精确复算产出），不对应任何真实公司。

某单进程在线特征服务常驻两类哈希结构：1,000,000 个用户特征记录 `FeatureRecord`（稳态含 8 个字符串属性），以及 2,000 个租户会话缓存字典（常规活跃 100 项，但每日峰值曾涌入 50,000 个字符串键，峰值后由定时任务逐键 `del cache[k]` 清理回 100 项）。三种工程实现下的纯哈希结构内存对比如下：

| 工程实现路径（`calc/04.py`） | 百万实例属性存储 | 2,000 张会话字典存储 | 合计占用 | 相对最差方案节余 |
|---|---|---|---|---|
| 劣质实现 C：实例混写 1 个整型键（632 B/例）+ 会话表仅 `del` 不重建 | 602.72 MiB（6.58× 内联） | 3,666.8 MiB（每表留存 1,922,480 B） | 4,269.5 MiB | 基准（4.17 GiB） |
| 过渡实现 B：去整型键但动态属性破 30 槽退化 `UNICODE`（272 B/例）+ 仅 `del` | 259.40 MiB（2.83× 内联） | 3,666.8 MiB | 3,926.2 MiB | 节省 8.0% |
| 规范实现 A：固定 8 属性保内联值（96 B/例）+ 缩容阈值触发 `dict(cache)` 重建 | 91.55 MiB | 6.35 MiB（每表 3,328 B） | 97.9 MiB | 节省 97.7%（省 4,171.6 MiB） |

此类故障极具隐蔽性：业务监控显示对象数仍是 100 万、每张缓存 `len(cache)` 仅 100 项，无显式引用泄漏，而进程 RSS 却稳定停在 4 GiB 以上。百万实例因混入整型键或超 30 个动态属性破坏键共享多占 167.85–511.17 MiB，2,000 张会话表则因峰值后只删不重建把 3,660.5 MiB 空洞永久钉在堆上；将属性固定在 `__init__` 并对高水位回落的长驻大表执行 `dict(cache)` 重建，总占用即可由 4,269.5 MiB 压回 97.9 MiB。

---

## 第 6 章 · Runbook：哈希表内存诊断、抗碰撞基线与不可变映射治理

- [ ] **审计生产环境 `PYTHONHASHSEED` 与算法基线**：启动自检运行 `python3.15 -c "import os, sys; hi=sys.hash_info; assert hi.algorithm=='siphash13' and os.environ.get('PYTHONHASHSEED','') in ('','random')"`[[7]](https://github.com/python/cpython/blob/v3.15.3/Python/pyhash.c)[[9]](https://github.com/python/cpython/blob/v3.15.3/Python/bootstrap_hash.c)；若镜像固定了 `PYTHONHASHSEED=0` 或常数种子，立即移除生产环境变量，仅保留在 CI 单测中，杜绝重开 CVE-2012-1150 缺口[[23]](https://nvd.nist.gov/vuln/detail/CVE-2012-1150)。
- [ ] **限制公网接口映射键数量与外部整数集合输入**：在网关与 JSON/表单解析层为单请求键数设硬上限（如 ≤ 5,000 键）并校验超大整数；因数值哈希按 $`2^{61} - 1`$ 确定性取模不加盐[[7]](https://github.com/python/cpython/blob/v3.15.3/Python/pyhash.c)，避免将未限量外部整型数组直接塞进 `set()` 或作 `dict` 键。
- [ ] **巡检大字典删不缩容空洞留存**：对常驻缓存抽样计算 `sys.getsizeof(d) / max(len(d), 1)`[[1]](https://github.com/python/cpython/blob/v3.15.3/Objects/dictobject.c)；纯 `str` 字典均摊超 128 B（正常满载约 24–38 B/项）且 `len(d)` 较峰值回落超 75% 时，主动执行 `d = dict(d)` 重建或改用定容 `OrderedDict` 释放旧键表。
- [ ] **核验百万级数据类键共享与内联值是否生效**：对高频业务类建 100 个实例后检查 `sys.getsizeof(objs[-1].__dict__)`，对照 `64 + (n_attrs + 1) * 8` 预期分体字节数[[2]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_dict.h)；若跃至合并表量级（如 8 属性从 136 B 升至 272 B 或 632 B），排查是否超 `SHARED_KEYS_MAX_SIZE = 30`、条件漏赋属性或混入非精确 `str` 键。
- [ ] **禁止向 `__dict__` 写入动态业务键或 `StrEnum` 并升至 3.15.3**：静态检查拦截将日期、租户 ID 或枚举成员直接写入实例 `__dict__` 的用法，改为独立子字典字段；仍在运行 Python 3.15.2 及更早 3.15 预览版的集群尽快升至 3.15.3，修复 `cpython#161693` 分体表 `setdefault()` 空指针段错误[[29]](https://github.com/python/cpython/issues/161693)。
- [ ] **治理百万对象预建空 `set()` 的固定内存税**：用 `tracemalloc` 聚合 `Objects/setobject.c` 分配热点，若大量实例在 `__init__` 里预置长期为空的 `set()`（单例 216 B，百万例占 206 MiB）[[6]](https://github.com/python/cpython/blob/v3.15.3/Include/cpython/setobject.h)，改用 `None` 或共享空 `frozenset()` 延迟初始化。
- [ ] **杜绝迭代期原地增删键与带副作用的 `__eq__`**：遍历需删除元素时改用 `for k in list(d):` 或字典推导式；评审自定义键类型的 `__eq__`/`__hash__` 禁止修改容器自身，避免 `RuntimeError` 或类似 `cpython#140551` 的重入状态错配[[26]](https://github.com/python/cpython/issues/140551)。
- [ ] **将只读配置与默认参数映射迁往 `frozendict`（Python 3.15+）**：替换 `MappingProxyType` 包装与可变默认参数样板，消除代理层解引用并获得无 GIL 免锁读[[17]](https://peps.python.org/pep-0814/)[[21]](https://docs.python.org/3/whatsnew/3.15.html)；用作 `lru_cache` 实参前先单测验证嵌套值全部可哈希。
- [ ] **升级只读接口对 `frozendict` 的类型判定**：迁移前全局检索 `isinstance(..., dict)` 与 C 扩展中的 `PyDict_Check` / `PyDict_CheckExact`，只读入口改为 `collections.abc.Mapping` 或 `PyAnyDict_Check()`，防止因 `frozendict` 不继承 `dict` 误抛 `TypeError`[[3]](https://github.com/python/cpython/blob/v3.15.3/Include/cpython/dictobject.h)。
- [ ] **压测无 GIL 下高频删除字典的墓碑扩容抖动**：`python3.15t` 中 `is_unusable_slot()` 禁止复写 `DKIX_DUMMY` 槽位，高频删增队列型字典会更频繁触发 `dictresize()` 与 QSBR 延迟回收[[1]](https://github.com/python/cpython/blob/v3.15.3/Objects/dictobject.c)；若 `3.15t` 峰值 RSS 较标准构建增幅超 20%，改用 `collections.deque` 或分片 LRU 替代单张大表。
- [ ] **避免热循环动态增删键击穿 PEP 659 特化**：禁止在热路径反复增删模块 `globals()`、类 `__dict__` 或实例属性名——每次键变更均清零 `dk_version` 并触发 `_PyDict_NotifyEvent`，迫使 `LOAD_GLOBAL` / `LOAD_ATTR` 退回慢路径哈希查询[[2]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_dict.h)。
- [ ] **为自定义映射构造不可变容器增加并发 TSan 回归**：在 `python3.15t` 或自研扩展中通过自定义 `Mapping` 构造 `frozendict` / `frozenset` 时，锁定含 `cpython#151722` 与 `#152235` 修复的 3.15.3 基线，并在 CI 加入多线程并发读回归确认无构造期竞态[[27]](https://github.com/python/cpython/issues/151722)[[28]](https://github.com/python/cpython/issues/152235)。

---

## 延伸阅读

- **本书相邻篇目**：
  - [PY-01｜对象与容器｜PyObject、PyTypeObject、属性查找与描述符协议](./01-pyobject-type-descriptor.md) — `PyHeapTypeObject`、`__slots__` 与实例内联值的对象头基础。
  - [PY-02｜对象与容器｜int、float、str 与 bytes 的内存布局与驻留](./02-int-float-str-bytes.md) — `PyASCIIObject.hash` 缓存与字符串驻留如何加速 `DICT_KEYS_UNICODE`。
  - [PY-03｜对象与容器｜list、tuple、deque 的扩容、Timsort 与对象数组代价](./03-list-tuple-deque.md) — 顺序容器扩容策略与哈希容器局部性对照。
  - [PY-07｜编译与虚拟机｜PEP 659 自适应特化、Tier 2 微操作与 Copy-and-Patch JIT](./07-adaptive-specializer-jit.md) — `dk_version` 与 `_ma_watcher_tag` 驱动的内联属性/全局缓存。
  - [PY-11｜语言机制与异步｜ContextVar、HAMT 持久化字典与异常组传播](./11-contextvars-hamt-exceptions.md) — 对照 PEP 603 背后的 32 路 HAMT 持久化映射。
  - [PY-14｜并发与并行｜无 GIL 内部基石：偏向引用计数、QSBR 与细粒度临界区](./14-brc-qsbr-critical-sections.md) — `dict` / `set` 在无 GIL 构建下的 QSBR 延迟回收与临界区细节。
  - [PY-18｜内存与回收｜内存分配器：pymalloc 三层池、mimalloc 切换与 RSS 留存](./18-pymalloc-mimalloc-arenas.md) — 大哈希表重建与释放后内存如何归还操作系统。
- **兄弟系列在线对照**：
  - [SRE-Runtime · 03 Python / Node 内存与 GC 治理](https://zyaochen.github.io/sre-runtime/03-python-node-memory-gc/) — 从线上容器 OOM 视角排查字典驻留与 RSS 留存。
  - [Go 源码长卷](https://zyaochen.github.io/go-source-scroll/) — 对照 Go Swiss Table 哈希表的 SIMD 控制字节与无序设计。
  - [Rust 源码长卷](https://zyaochen.github.io/rust-source-scroll/) — 对照 Rust `HashMap`（`hashbrown`）与 SipHash-1-3 默认哈希选型。

## 参考文献

[1] CPython Core Developers. CPython 3.15.3 `Objects/dictobject.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Objects/dictobject.c](https://github.com/python/cpython/blob/v3.15.3/Objects/dictobject.c)

[2] CPython Core Developers. CPython 3.15.3 `Include/internal/pycore_dict.h` (2026) [https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_dict.h](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_dict.h)

[3] CPython Core Developers. CPython 3.15.3 `Include/cpython/dictobject.h` (2026) [https://github.com/python/cpython/blob/v3.15.3/Include/cpython/dictobject.h](https://github.com/python/cpython/blob/v3.15.3/Include/cpython/dictobject.h)

[4] CPython Core Developers. CPython 3.15.3 `Objects/dictnotes.txt` (2026) [https://github.com/python/cpython/blob/v3.15.3/Objects/dictnotes.txt](https://github.com/python/cpython/blob/v3.15.3/Objects/dictnotes.txt)

[5] CPython Core Developers. CPython 3.15.3 `Objects/setobject.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Objects/setobject.c](https://github.com/python/cpython/blob/v3.15.3/Objects/setobject.c)

[6] CPython Core Developers. CPython 3.15.3 `Include/cpython/setobject.h` (2026) [https://github.com/python/cpython/blob/v3.15.3/Include/cpython/setobject.h](https://github.com/python/cpython/blob/v3.15.3/Include/cpython/setobject.h)

[7] CPython Core Developers. CPython 3.15.3 `Python/pyhash.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Python/pyhash.c](https://github.com/python/cpython/blob/v3.15.3/Python/pyhash.c)

[8] CPython Core Developers. CPython 3.15.3 `Include/pyhash.h` (2026) [https://github.com/python/cpython/blob/v3.15.3/Include/pyhash.h](https://github.com/python/cpython/blob/v3.15.3/Include/pyhash.h)

[9] CPython Core Developers. CPython 3.15.3 `Python/bootstrap_hash.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Python/bootstrap_hash.c](https://github.com/python/cpython/blob/v3.15.3/Python/bootstrap_hash.c)

[10] Raymond Hettinger. [Python-Dev] More compact dictionaries with faster iteration (2012) [https://mail.python.org/pipermail/python-dev/2012-December/123028.html](https://mail.python.org/pipermail/python-dev/2012-December/123028.html)

[11] Mark Shannon. PEP 412 – Key-Sharing Dictionary (2012) [https://peps.python.org/pep-0412/](https://peps.python.org/pep-0412/)

[12] Victor Stinner. PEP 416 – Add a frozendict builtin type (2012) [https://peps.python.org/pep-0416/](https://peps.python.org/pep-0416/)

[13] Christian Heimes. PEP 456 – Secure and interchangeable hash algorithm (2013) [https://peps.python.org/pep-0456/](https://peps.python.org/pep-0456/)

[14] Eric Snow. PEP 468 – Preserving the order of `**kwargs` in a function (2014) [https://peps.python.org/pep-0468/](https://peps.python.org/pep-0468/)

[15] Steven D'Aprano, Brandt Bucher. PEP 584 – Add Union Operators To dict (2019) [https://peps.python.org/pep-0584/](https://peps.python.org/pep-0584/)

[16] Yury Selivanov. PEP 603 – Adding a frozenmap type to collections (2019) [https://peps.python.org/pep-0603/](https://peps.python.org/pep-0603/)

[17] Victor Stinner, Donghee Na. PEP 814 – Add frozendict built-in type (2025) [https://peps.python.org/pep-0814/](https://peps.python.org/pep-0814/)

[18] Python Documentation. What's New In Python 3.6: New dict implementation (2016) [https://docs.python.org/3/whatsnew/3.6.html](https://docs.python.org/3/whatsnew/3.6.html)

[19] Python Documentation. What's New In Python 3.7: Dictionary insertion order guaranteed (2018) [https://docs.python.org/3/whatsnew/3.7.html](https://docs.python.org/3/whatsnew/3.7.html)

[20] Python Documentation. What's New In Python 3.11: Faster CPython, inline values & SipHash-1-3 (2022) [https://docs.python.org/3/whatsnew/3.11.html](https://docs.python.org/3/whatsnew/3.11.html)

[21] Python Documentation. What's New In Python 3.15: PEP 814 `frozendict` built-in type (2026) [https://docs.python.org/3/whatsnew/3.15.html](https://docs.python.org/3/whatsnew/3.15.html)

[22] Python Documentation. Built-in Types: `dict`, `frozendict`, `set`, `frozenset` (2026) [https://docs.python.org/3/library/stdtypes.html](https://docs.python.org/3/library/stdtypes.html)

[23] NIST National Vulnerability Database. CVE-2012-1150: Python hash table collision CPU DoS (2012) [https://nvd.nist.gov/vuln/detail/CVE-2012-1150](https://nvd.nist.gov/vuln/detail/CVE-2012-1150)

[24] oCERT. Advisory oCERT-2011-003: Multiple implementations denial-of-service via hash algorithm collision (2011) [https://www.ocert.org/advisories/ocert-2011-003.html](https://www.ocert.org/advisories/ocert-2011-003.html)

[25] Inada Naoki et al. (CPython). Issue #73596 (bpo-29410): Moving to SipHash-1-3 (2017–2021) [https://github.com/python/cpython/issues/73596](https://github.com/python/cpython/issues/73596)

[26] YuanchengJiang, Mikhail Efimov, Inada Naoki (CPython). Issue #140551: Crash in `dict` if `__eq__` clears dict during lookup (2025) [https://github.com/python/cpython/issues/140551](https://github.com/python/cpython/issues/140551)

[27] tonghuaroot, Donghee Na, Victor Stinner (CPython). Issue #151722: Data race on `frozendict` reads during construction in the free-threading build (2026) [https://github.com/python/cpython/issues/151722](https://github.com/python/cpython/issues/151722)

[28] Donghee Na (CPython). Issue #152235: Need to defer GC tracking of `frozenset`/`set` construction (2026) [https://github.com/python/cpython/issues/152235](https://github.com/python/cpython/issues/152235)

[29] Broyojo et al. (CPython). Issue #161693: `dict.setdefault()` segfaults on an instance dict with an absent shared key passed as a `str` subclass (2026) [https://github.com/python/cpython/issues/161693](https://github.com/python/cpython/issues/161693)

[30] Victor Stinner, Donghee Na (CPython). Issue #141510: PEP 814: Add built-in `frozendict` type (2025–2026) [https://github.com/python/cpython/issues/141510](https://github.com/python/cpython/issues/141510)

---

上一篇：[PY-03｜对象与容器｜list、tuple、deque 的扩容、Timsort 与对象数组代价](./03-list-tuple-deque.md) · [目录](./README.md) · 下一篇：[PY-05｜编译与虚拟机｜PEG 解析器、AST、符号表与字节码编译管线](./05-peg-parser-ast-compiler.md)
