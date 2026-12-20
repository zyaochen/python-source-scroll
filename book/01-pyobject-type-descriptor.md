# PY-01｜对象与容器｜PyObject、PyTypeObject、属性查找与描述符协议

> **一句话**：Python 一切皆对象的底层由固定对象头、负偏移预头、内联值数组、4,096 槽类型版本缓存与描述符协议五层机制拼成；读懂它们，就能看清百万小对象的真实内存、动态属性查找的延迟构成，以及无 GIL 与 `abi3t` 演进的结构代价。
>
> 🎯 **这篇文档解决什么问题**：锚定 CPython 3.15.3 一手源码，逐字节拆解标准与 `Py_GIL_DISABLED` 构建下的 `PyObject`、`PyVarObject`、预头与内联 `PyDictValues`；讲清 `type`/`object` 自举闭环、`PyHeapTypeObject`、C3 MRO 与 `tp_version_tag` 千次熔断状态机；还原实例、类对象与 `super()` 三条属性查找路径及六类描述符优先级；用可复算的字节矩阵与 Python 3.14.7 `tracemalloc` 实测给出 `__slots__` 的现代收益与六大误用陷阱，并以三起公开事故、一组示意算例和 12 条 Runbook 收口。
>
> 使用方式：适合排查 Python 服务高 RSS、评估 `__slots__` 与 `@dataclass(slots=True)` 收益、定位元编程与描述符隐蔽故障，以及遵循 `PyType_Modified()` 与 `abi3t` 契约的工程师。文中源码锚定 CPython 3.15.3，公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

- **结论 1（内联值改写普通类内存结构，`sys.getsizeof` 存在盲区）**：LP64 标准构建的 CPython 3.15.3 中，4 属性普通类实例实际分配 104 B（32 B 预头含 `PyGC_Head` + 16 B `PyObject` + 56 B 内联 `PyDictValues`），而 `sys.getsizeof(obj)` 因未计 `_PyInlineValuesSize` 仅报 48 B[[4]](https://github.com/python/cpython/blob/v3.15.3/Objects/object_layout.md)[[6]](https://github.com/python/cpython/blob/v3.15.3/Objects/typeobject.c)[[10]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_dict.h)。访问 `obj.__dict__` 或 `vars(obj)` 会物化 64 B 的 `PyDictObject` 外壳升至 168 B；动态写入新键退化为 combined dict 后升至 288 B[[8]](https://github.com/python/cpython/blob/v3.15.3/Objects/dictobject.c)。
- **结论 2（无 GIL 头部翻倍在 GC 普通类上恰好抵消，却击中非 GC 原语）**：启用 `Py_GIL_DISABLED`（PEP 703）后，`PyObject` 头从 16 B 扩至 32 B[[1]](https://github.com/python/cpython/blob/v3.15.3/Include/object.h)[[23]](https://peps.python.org/pep-0703/)，但 `_PyType_PreHeaderSize()` 同时移除了 16 B `PyGC_Head`（改由 `mimalloc` 堆遍历回收）[[9]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_object.h)。因此 4 属性普通类在两种构建下同为 104 B、`__slots__` 同为 64 B，而无 GC 头的 `float` 从 24 B 实增至 40 B（+66.7%）。
- **结论 3（`tp_version_tag` 同时守卫 4,096 槽类型缓存与 PEP 659 特化）**：每解释器维护 4,096 槽（96.0 KiB）直接映射 `type_cache`[[11]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_interp_structs.h)，并由 `Python/specialize.c` 复用 `tp_version_tag` 将热路径 `LOAD_ATTR` 降为单次偏移读[[12]](https://github.com/python/cpython/blob/v3.15.3/Python/specialize.c)[[21]](https://peps.python.org/pep-0659/)。改写类属性经 `PyType_Modified()` 递归清零子类版本号；单类耗尽 `MAX_VERSIONS_PER_CLASS = 1000` 次后永久停发，200 req/s 改类只需 5.0 s 即永久熔断缓存与特化[[6]](https://github.com/python/cpython/blob/v3.15.3/Objects/typeobject.c)。
- **结论 4（描述符优先级只看 `tp_descr_set`，且描述符活在类上）**：`PyDescr_IsData()` 仅判断 `Py_TYPE(ob)->tp_descr_set != NULL`[[7]](https://github.com/python/cpython/blob/v3.15.3/Objects/descrobject.c)。只读 `@property` 与 `__slots__` 成员属于数据描述符、压过实例字典；函数、`classmethod`、`staticmethod` 与 `functools.cached_property` 属于非数据描述符、可被实例属性遮蔽[[5]](https://github.com/python/cpython/blob/v3.15.3/Objects/object.c)[[13]](https://docs.python.org/3/howto/descriptor.html)。描述符由全类共享，挂锁会演化为全类锁争用（`cpython#87634`），挂普通字典会泄漏全部实例[[26]](https://github.com/python/cpython/issues/87634)。
- **结论 5（3.15 下 `__slots__` 仍有 25.9%–45.5% 净省，子类漏写则反亏）**：4 属性 `__slots__` 占 64 B，较普通内联类（104 B）省 38.5%、较物化 `__dict__`（168 B）省 61.9%、较 4 字段 `namedtuple`（80 B，含 3.14/3.15 `ob_hash`）也省 16 B；但子类忘写 `__slots__ = ()` 会同时背负槽偏移与完整字典，内存反超普通类[[14]](https://docs.python.org/3/reference/datamodel.html)。

本篇沿四维展开：结构维度拆解 `PyObject`、永生哨兵、预头偏移、内联 `PyDictValues` 与 `PyHeapTypeObject`；时序维度追踪 `obj.x` 穿过特化缓存、类型缓存与描述符链的过程及 `tp_version_tag` 熔断状态机；成本维度经 `calc/01.py` 量化 2/4/8/16 属性千万实例内存矩阵与缓存碰撞率；演进维度串联 PEP 252/253、PEP 412、3.11–3.14 内联值、PEP 683 至 PEP 803 `abi3t`，以三起公开事故、一组示意算例与 12 条 Runbook 落地。

![CPython 对象布局从独立字典走向内联值与不透明头](assets/01-pyobject-type-descriptor/fig-01.svg)

| 章节 | 回答的线上问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | 对象真实占用多少字节，`sys.getsizeof` 为何漏算 | `PyObject` 16 B/32 B、PEP 683 永生哨兵、预头与内联值 | `tracemalloc`、`__basicsize__`、`__flags__` |
| 第 2 章 | 多继承顺序如何计算，动态改类为何令热路径退化 | `type`/`object` 闭环、`pmerge()` C3、`type_cache` 与版本标签 | `cls.__mro__`、`dis.dis(..., adaptive=True)` |
| 第 3 章 | `@property`、方法、`cached_property` 与实例属性优先级 | `_PyObject_GenericGetAttrWithDict`、`_Py_type_getattro_stackref`、`PyDescr_IsData` | `inspect.getattr_static()`、`cls.__dict__` |
| 第 4 章 | 3.15 内联值时代何时用 `__slots__`，混用子类有何代价 | `type_new_descriptors()`、`dataclasses._add_slots` 与字节矩阵 | `calc/01.py`、`tracemalloc`、CI 断言 |
| 第 5 章 | 真实团队在对象内存、描述符锁与缓存标志上踩过哪些坑 | Oyster.com `__slots__`、`cached_property` 三连事故、SWIG `#99293` | `tracemalloc`、`memray`、`gdb` |
| 第 6 章 | 上线前与故障时怎样用量化阈值守住对象布局与缓存健康 | 12 条覆盖物化、槽继承、版本熔断、描述符与 C API 检查项 | `pytest` 守卫、`-X dev`、调试构建 |

---

## 第 1 章 · `PyObject`、预头与内联值：Python 对象的物理内存剖面

### 1.1 `Include/object.h`：C 手工继承、`PyObject` 与 `PyVarObject`

CPython 在 C 中通过结构体首成员零偏移对齐实现手工继承：每个 Python 对象结构体都把 `PyObject_HEAD`（`PyObject ob_base;`）置于偏移 0，使任意对象指针都能安全转为 `PyObject *` 统一读取引用计数与类型指针；变长对象（`tuple`、`list`、`bytes`、`PyTypeObject` 等）则在首部放 `PyObject_VAR_HEAD`（`PyVarObject ob_base;`），紧跟 8 B 元素计数 `Py_ssize_t ob_size`[[1]](https://github.com/python/cpython/blob/v3.15.3/Include/object.h)。对象一旦在堆上分配，其地址与自身结构体尺寸在生命周期内固定不变——`list` 与 `dict` 靠内部指针指向独立 `realloc` 缓冲区实现扩容，而 `tuple` 与 `bytes` 将元素内联于尾部一次分配。

对照 CPython 3.15.3 `Include/object.h` 第 124–180 行，LP64 平台存在三种编译视图[[1]](https://github.com/python/cpython/blob/v3.15.3/Include/object.h)：

```c
// Include/object.h (CPython 3.15.3, LP64)
#ifdef _Py_OPAQUE_PYOBJECT
  /* PyObject is opaque (PEP 803 abi3t) */
#elif !defined(Py_GIL_DISABLED)
struct _object {
    _Py_ANONYMOUS union {
        int64_t ob_refcnt_full;
        struct { uint32_t ob_refcnt; uint16_t ob_overflow; uint16_t ob_flags; };
        _Py_ALIGNED_DEF(4, char) _aligner;
    };
    PyTypeObject *ob_type; // 8 B; 标准构建合计 16 B
};
#else /* Py_GIL_DISABLED (PEP 703) */
struct _object {
    _Py_ALIGNED_DEF(4, uintptr_t) ob_tid; // 8 B: 归属线程 ID (0=无主/永生)
    uint16_t ob_flags;                    // 2 B: 永生/延迟计数标志
    PyMutex ob_mutex;                     // 1 B: 每对象轻量级锁
    uint8_t ob_gc_bits;                   // 1 B: GC 状态位
    uint32_t ob_ref_local;                // 4 B: 非原子本地引用计数
    Py_ssize_t ob_ref_shared;             // 8 B: 原子共享计数 + 低 2 位标志
    PyTypeObject *ob_type;                // 8 B; 无 GIL 构建合计 32 B
};
#endif

struct PyVarObject { PyObject ob_base; Py_ssize_t ob_size; }; // 24 B (std) / 40 B (ft)
```

四处源码细节直接关系到内存布局与 ABI 演进：

1. **4 字节最低对齐（`_PyObject_MIN_ALIGNMENT = 4`）**：保证对象指针最低两位恒为 0，供循环 GC 在链表指针中复用低位存状态标志[[1]](https://github.com/python/cpython/blob/v3.15.3/Include/object.h)。
2. **64 位标准构建的 `32 + 16 + 16` 拆分**：自 Python 3.12 起，小端 LP64 不再将整 64 位字全部用作引用计数，而是低 32 位存 `ob_refcnt`、中 16 位作 `ob_overflow`、高 16 位拆出 `ob_flags`，大端平台反向排列。
3. **无 GIL 16 B 增量的结构归宿**：`Py_GIL_DISABLED` 新增字段精确对应偏向引用计数（`ob_tid` + `ob_ref_local` + `ob_ref_shared`，其中 `ob_ref_shared` 低 2 位记录 `_Py_REF_MAYBE_WEAKREF` / `_Py_REF_QUEUED` / `_Py_REF_MERGED`）、每对象细粒度临界区锁（`ob_mutex`）与免链表头的 GC 位图（`ob_gc_bits`）[[3]](https://github.com/python/cpython/blob/v3.15.3/Include/refcount.h)[[23]](https://peps.python.org/pep-0703/)。
4. **PEP 803 `_Py_OPAQUE_PYOBJECT` 解耦二进制 ABI**：历史 C 扩展习惯直访 `ob->ob_refcnt` 与 `ob->ob_type`，锁死了对象头演进。Python 3.15 通过 PEP 803 推出无 GIL 稳定 ABI `abi3t`[[24]](https://peps.python.org/pep-0803/)：定义 `_Py_OPAQUE_PYOBJECT`（或 Limited API 3.14/3.15+）后，`struct _object` 彻底对外隐藏，`Py_TYPE()`、`Py_SIZE()`、`Py_REFCNT()`、`Py_INCREF()`、`Py_DECREF()` 全部转为导出函数调用（详见 [PY-20](./20-c-api-abi3-pyo3-extensions.md)）。

### 1.2 PEP 683 永生对象哨兵：零写冲突的对象头复用

Python 3.11 及以前，全局单例 `None`、`True`、`False`、小整数与静态类型每次被引用都要写 `ob_refcnt`，在多进程 `fork` 下触发写时复制（CoW）页分裂，在多解释器（PEP 684）或无 GIL 多线程（PEP 703）下制造跨核缓存行乒乓。Python 3.12 落地的 PEP 683 引入固定哨兵计数消除这类无效写入[[22]](https://peps.python.org/pep-0683/)。核对 CPython 3.15.3 `Include/refcount.h` 第 47–149 行[[3]](https://github.com/python/cpython/blob/v3.15.3/Include/refcount.h)：

```c
// Include/refcount.h (CPython 3.15.3, LP64)
#define _Py_IMMORTAL_INITIAL_REFCNT (3ULL << 30)   // 0xC0000000
#define _Py_IMMORTAL_MINIMUM_REFCNT (1ULL << 31)   // 0x80000000
#define _Py_STATIC_FLAG_BITS ((Py_ssize_t)(_Py_STATICALLY_ALLOCATED_FLAG | _Py_IMMORTAL_FLAGS))
#define _Py_STATIC_IMMORTAL_INITIAL_REFCNT (((Py_ssize_t)_Py_IMMORTAL_INITIAL_REFCNT) | (_Py_STATIC_FLAG_BITS << 48))
#ifdef Py_GIL_DISABLED
#define _Py_IMMORTAL_REFCNT_LOCAL UINT32_MAX       // 0xFFFFFFFF
#endif
static inline int _Py_IsImmortal(PyObject *op) {
#if defined(Py_GIL_DISABLED)
    return _Py_atomic_load_uint32_relaxed(&op->ob_ref_local) == _Py_IMMORTAL_REFCNT_LOCAL;
#elif SIZEOF_VOID_P > 4
    return _Py_CAST(int32_t, op->ob_refcnt) < 0;
#endif
}
```

初始值选在 $`3 \times 2^{30}`$（无符号区间 $`[2^{31}, 2^{32})`$ 中点），令针对 Python 3.11 或更早 Stable ABI 编译、未做永生检查的旧扩展即便对 `None` 做多达约 10 亿次无感知增减，第 31 位符号位仍保持为 1；同时 `PyObject_HEAD_INIT(type)` 置入 `_Py_STATICALLY_ALLOCATED_FLAG` 区分静态数据段单例与运行期晋升的堆永生对象，便于解释器终结期精准清理[[1]](https://github.com/python/cpython/blob/v3.15.3/Include/object.h)[[3]](https://github.com/python/cpython/blob/v3.15.3/Include/refcount.h)。在 `Py_GIL_DISABLED` 下则以 `ob_tid = 0` 且 `ob_ref_local = UINT32_MAX` 标记永生，零原子操作跳过引用计数（详见 [PY-16](./16-refcount-immortal-weakref.md)）。

### 1.3 预头与内联值演进（Python 3.11 → 3.15）：真实字节布局拆解

在 CPython 中，`PyObject *obj` 常指向堆块的中间位置：参与 GC 或托管字典/弱引用的对象在 `obj` 之前带负偏移预头（Pre-header），在 `obj + tp_basicsize` 之后紧贴尾部内联值数组（Inline Values）[[4]](https://github.com/python/cpython/blob/v3.15.3/Objects/object_layout.md)。按 `Objects/object_layout.md` 梳理五代演进：

- **Python 3.10 及以前**：预头仅有 16 B `PyGC_Head`；实例的 `__dict__` 与 `__weakref__` 指针放在正偏移，每次实例化另行 `malloc` 物理字典与值数组。
- **Python 3.11**：托管字典（Managed Dict）将 `dict` 与 `values` 两指针（16 B）迁入固定负偏移预头，实现惰性创建 `__dict__` 并消除多继承偏移冲突，但 `values` 仍是独立堆块。
- **Python 3.12**：`weakreflist` 迁入预头；`dict` 与 `values` 合并为低位标记指针 `dict_or_values`（低位 1 指向值数组、0 指向物理字典以兼容 `_PyObject_GetDictPtr()`）。
- **Python 3.13**：推出内联值（`Py_TPFLAGS_INLINE_VALUES`），将 `PyDictValues` 嵌入 `obj + tp_basicsize`，省去第二次 `malloc` 与指针跳转，预头简化为干净的 `weakreflist` + `dict_pointer`；3.13 仅对 `tp_basicsize == sizeof(PyObject)` 的纯 Python 类开启。
- **Python 3.14 / 3.15**：`Objects/typeobject.c:9702` 的 `type_ready_managed_dict()` 放宽至所有带 `Py_TPFLAGS_MANAGED_DICT` 且 `tp_itemsize == 0` 的堆类型[[4]](https://github.com/python/cpython/blob/v3.15.3/Objects/object_layout.md)[[6]](https://github.com/python/cpython/blob/v3.15.3/Objects/typeobject.c)。

核对 `Include/internal/pycore_object.h:855-958` 的预头尺寸与负偏移定义[[9]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_object.h)：

```c
// Include/internal/pycore_object.h (CPython 3.15.3)
static inline size_t _PyType_PreHeaderSize(PyTypeObject *tp) {
    return (
#ifndef Py_GIL_DISABLED
        (size_t)_PyType_IS_GC(tp) * sizeof(PyGC_Head) +   // 标准构建: 16 B
#endif
        (size_t)_PyType_HasFeature(tp, Py_TPFLAGS_PREHEADER) * 2 * sizeof(PyObject *)
    );
}
#ifdef Py_GIL_DISABLED
#  define MANAGED_DICT_OFFSET    (((Py_ssize_t)sizeof(PyObject *))*-1)  // -8 B
#  define MANAGED_WEAKREF_OFFSET (((Py_ssize_t)sizeof(PyObject *))*-2)  // -16 B
#else
#  define MANAGED_DICT_OFFSET    (((Py_ssize_t)sizeof(PyObject *))*-3)  // -24 B
#  define MANAGED_WEAKREF_OFFSET (((Py_ssize_t)sizeof(PyObject *))*-4)  // -32 B
#endif
```

由此浮现一条关键跨构建对称性：`Py_GIL_DISABLED` 下循环 GC 直接遍历 `mimalloc` 堆页而不设 `PyGC_Head`，省下的 16 B 恰好抵消 `PyObject` 从 16 B 增至 32 B 的增量。因此带 GC 的 4 属性普通类（104 B）与 `__slots__`（64 B）在标准与无 GIL 构建下对象壳尺寸完全一致；实打实承受 +16 B 增长的是不带 GC 头的非容器原语，如 `float` 从 24 B 涨至 40 B（+66.7%）、裸 `object()` 从 16 B 涨至 32 B。

再核对尾部内联值（`Include/internal/pycore_dict.h:254-383` 与 `Objects/dictobject.c:7334-7367`）[[8]](https://github.com/python/cpython/blob/v3.15.3/Objects/dictobject.c)[[10]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_dict.h)：

```c
// Include/internal/pycore_dict.h (CPython 3.15.3)
#define SHARED_KEYS_MAX_SIZE 30
struct _dictvalues {
    uint8_t capacity, size, embedded, valid;  // 4 B 元数据 + 4 B 对齐填充
    PyObject *values[1];                      // 变长属性值指针槽
};
static inline size_t _PyInlineValuesSize(PyTypeObject *tp) {
    PyDictKeysObject *keys = ((PyHeapTypeObject*)tp)->ht_cached_keys;
    size_t size = shared_keys_usable_size(keys);              // dk_nentries + dk_usable
    size_t prefix_size = _Py_SIZE_ROUND_UP(size, sizeof(PyObject *));
    return prefix_size + (size + 1) * sizeof(PyObject *);
}
```

每次实例化时 `_PyObject_InitInlineValues()` 将 `keys->dk_usable` 递减至 1，使预热后的槽位数收敛为 $`\text{size} = k + 1`$（$`k`$ 为类固定属性数，余 1 槽留作扩展）。拥有 $`k`$ 个属性的普通类实例总分配字节数为：

$$
\text{Total}_{\text{plain}(k)} = \underbrace{16_{\text{GC}} + 16_{\text{PreHeader}}}_{\text{presize} = 32\,\text{B}} + \underbrace{16_{\text{PyObject}}}_{\text{basicsize}} + \underbrace{\lceil (k+1)/8 \rceil \cdot 8 + (k+2) \cdot 8}_{\text{\_PyInlineValuesSize}}
$$

代入 $`k = 4`$（$`\text{size} = 5`$）：插入序前缀 `prefix_size = 8 B`，元数据与 5 个槽占 48 B，内联值共 56 B，单实例总分配恒为 $`32 + 16 + 56 = 104\,\text{B}`$（`calc/01.py` 复算与 Python 3.14.7 `tracemalloc` 实测 104.2–104.4 B 吻合）。

![标准与无 GIL 构建的普通对象同为 104 B 但结构迥异](assets/01-pyobject-type-descriptor/fig-02.svg)

线上排查最常踩的测量误区在于 `sys.getsizeof()`：`Objects/typeobject.c:8669` 的 `object___sizeof___impl()` 只返回 `tp_basicsize + ob_size * tp_itemsize`，未计入 `_PyInlineValuesSize(tp)`[[6]](https://github.com/python/cpython/blob/v3.15.3/Objects/typeobject.c)，导致 4 属性普通类仅报 48 B（低估 53.8%）。而一旦调用 `obj.__dict__` 或 `vars(obj)`，`_PyObject_MaterializeManagedDict()`（`Objects/dictobject.c:7386`）会分配 64 B 的 `PyDictObject` 外壳（48 B 结构 + 16 B `PyGC_Head`）复用内嵌 `values`（`embedded = 1`），真实占用升至 168 B（`tracemalloc` 实测 168.0 B），而 `sys.getsizeof(obj) + sys.getsizeof(obj.__dict__)` 在首个冷实例上因 `dk_usable` 尚未收缩而虚高报 344 B（48 + 296 B），预热稳态后又因漏计 16 B 内联值元数据与前缀仅报 152 B（48 + 104 B），同样偏离真实的 168 B。容量测算以 `tracemalloc` 批量快照差值或 `memray` 为准。

---

## 第 2 章 · `PyTypeObject`、C3 MRO 与 4,096 槽类型属性缓存

### 2.1 `type` 与 `object` 的自举闭环、`PyTypeObject` 与 `PyHeapTypeObject`

2001 年 Guido van Rossum 借 PEP 252 与 PEP 253 完成内建类型与用户类的统一[[17]](https://peps.python.org/pep-0252/)[[18]](https://peps.python.org/pep-0253/)：每个对象靠 `ob_type` 指向类型，而类型自身也是以 `PyObject_VAR_HEAD` 开头的对象，在根部构成自举闭环（`Objects/typeobject.c`）[[6]](https://github.com/python/cpython/blob/v3.15.3/Objects/typeobject.c)：

- **`object`（`PyBaseObject_Type`）**：`ob_type == &PyType_Type`，`tp_base == NULL`（继承链终点），`tp_basicsize == sizeof(PyObject)`。
- **`type`（`PyType_Type`）**：`ob_type == &PyType_Type`（自指），`tp_base == &PyBaseObject_Type`（继承 `object`），`tp_basicsize == sizeof(PyHeapTypeObject)`。
- **用户堆类型 `class Sub(Base)`**：在堆上分配为 `PyHeapTypeObject`（带 `Py_TPFLAGS_HEAPTYPE`），`ob_type` 指向 `&PyType_Type` 或自定义元类，`tp_mro` 保存只读线性化元组 `(Sub, Base, object)`。

![type 与 object 自举闭环并由 MRO 贯通属性查找](assets/01-pyobject-type-descriptor/fig-03.svg)

对照 `Include/cpython/object.h:148-296`，静态内建类型（带 `Py_TPFLAGS_IMMUTABLETYPE`，`1UL << 8`）仅为 `PyTypeObject`，Python `class` 语句生成的堆类型则将其包在 `PyHeapTypeObject` 首部[[2]](https://github.com/python/cpython/blob/v3.15.3/Include/cpython/object.h)：

```c
// Include/cpython/object.h (CPython 3.15.3)
struct _typeobject {
    PyObject_VAR_HEAD
    const char *tp_name;
    Py_ssize_t tp_basicsize, tp_itemsize;
    PyAsyncMethods *tp_as_async; PyNumberMethods *tp_as_number;
    PySequenceMethods *tp_as_sequence; PyMappingMethods *tp_as_mapping;
    PyBufferProcs *tp_as_buffer;
    getattrofunc tp_getattro; setattrofunc tp_setattro;
    unsigned long tp_flags; Py_ssize_t tp_weaklistoffset;
    PyObject *tp_dict; // 对外暴露为只读 mappingproxy
    descrgetfunc tp_descr_get; descrsetfunc tp_descr_set;
    Py_ssize_t tp_dictoffset; PyObject *tp_bases, *tp_mro;
    unsigned int tp_version_tag; uint16_t tp_versions_used; // 上限 1000 或 30000 禁用
};

typedef struct _heaptypeobject {
    PyTypeObject ht_type;
    PyAsyncMethods as_async; PyNumberMethods as_number;
    PyMappingMethods as_mapping; PySequenceMethods as_sequence; // mapping 优先
    PyBufferProcs as_buffer;
    PyObject *ht_name, *ht_slots, *ht_qualname;
    struct _dictkeysobject *ht_cached_keys; // PEP 412 共享键表
    PyObject *ht_module;
    struct _specialization_cache _spec_cache; // 缓存 __getitem__ / __init__
    /* 末尾紧跟 __slots__ 编译生成的 PyMemberDef 数组 */
} PyHeapTypeObject;
```

三处底层契约值得牢记：第一，运算符与内建函数（`+`、`len()`、`obj[k]`）直接解引用 C 槽函数指针，修改类魔术方法时 `update_slot()` 自动同步槽位（无 GIL 下经 `types_stop_world()` 暂停切换），因此往实例 `__dict__` 写 `obj.__len__` 不会影响 `len(obj)`[[6]](https://github.com/python/cpython/blob/v3.15.3/Objects/typeobject.c)[[14]](https://docs.python.org/3/reference/datamodel.html)；第二，`as_sequence` 排在 `as_mapping` 之后使同时定义映射与序列槽的 `__getitem__` 优先落入 `as_mapping`；第三，为支撑 PEP 684 多解释器隔离，静态内建类型的 `tp_dict`、`tp_subclasses` 与 `tp_weaklist` 已下沉到每解释器独立的 `managed_static_type_state` 表（`Include/internal/pycore_interp_structs.h:576`）[[11]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_interp_structs.h)。

### 2.2 C3 线性化算法源码拆解：为何多继承有时直接抛出 `TypeError`

Python 2.3 起采用 C3 超类线性化算法取代早期深度优先加去重[[16]](https://www.python.org/download/releases/2.3/mro/)，严格保障**局部优先序**（`class C(A, B)` 中 `A` 恒先于 `B`）与**单调性**（父类 MRO 中 `A` 先于 `B` 则一切子类亦然）。线性化递推定义为：

$$
L[C] = [C] + \operatorname{merge}\bigl(L[B_1],\, L[B_2],\, \dots,\, L[B_n],\, [B_1, B_2, \dots, B_n]\bigr)
$$

在 `Objects/typeobject.c:3465-3620` 中，`mro_implementation_unlocked()` 与 `pmerge()` 直接落地该算法[[6]](https://github.com/python/cpython/blob/v3.15.3/Objects/typeobject.c)：

1. **单基类快路径（第 3557 行）**：直接基类数 $`n = 1`$ 时，直接分配长度 $`k+1`$ 的元组，写入 `type` 后顺序拷贝 `base->tp_mro`，跳过归并。
2. **多基类游标归并（`pmerge`，第 3465 行）**：构造长度 $`n+1`$ 的待合并数组 `to_merge`（各基类 `tp_mro` 外加 `bases`）及未消费下标数组 `remain[]`（免切片拷贝）。每轮顺序选 `candidate = to_merge[i][remain[i]]`，只要 `tail_contains(to_merge[j], remain[j], candidate)` 对所有 `j` 均为假（不落在任何子序列尾部），即加入结果并推进匹配游标。
3. **拓扑死锁报错（第 3523 行）**：若一轮扫描无任何合法候选（例如 `class X(A, B)`、`class Y(B, A)`、`class Z(X, Y)` 令 `A` 与 `B` 互锁在对方尾部），调用 `set_mro_error()` 抛出 `TypeError: Cannot create a consistent method resolution order (MRO)`。

若自定义元类覆写了 `mro()` 方法，`type_mro_modified()`（第 1304 行）会检测到 `has_custom_mro(type)` 为真，直接将 `tp_versions_used` 置为 `_Py_ATTR_CACHE_UNUSED`（`30000`），永久关闭该类及其子类的属性缓存与特化加速[[2]](https://github.com/python/cpython/blob/v3.15.3/Include/cpython/object.h)[[6]](https://github.com/python/cpython/blob/v3.15.3/Objects/typeobject.c)。

### 2.3 4,096 槽 `type_cache`、`tp_version_tag` 与千次熔断状态机

为避免每次属性访问都沿 `tp_mro` 逐层查表，CPython 为每个解释器维护 4,096 槽直接映射类型属性缓存 `PyInterpreterState.types.type_cache`（`Include/internal/pycore_interp_structs.h:561-574` 与 `Objects/typeobject.c:48-59, 1397, 6454-6542`）[[6]](https://github.com/python/cpython/blob/v3.15.3/Objects/typeobject.c)[[11]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_interp_structs.h)：

```c
// Include/internal/pycore_interp_structs.h & Objects/typeobject.c (CPython 3.15.3)
#define MCACHE_SIZE_EXP         12                  // 2^12 = 4,096 槽
#define MCACHE_MAX_ATTR_SIZE    100                 // 超过 100 字符属性名不入表
#define MAX_VERSIONS_PER_CLASS  1000                // 单类版本分配硬上限

struct type_cache_entry {
    unsigned int version;       // 4 B: 对应 type->tp_version_tag
#ifdef Py_GIL_DISABLED
    _PySeqLock sequence;        // 4 B: 无 GIL 顺序锁（恰好填入原 4 B 对齐空洞）
#endif
    PyObject *name;             // 8 B: 精确 str 强引用或 Py_None
    PyObject *value;            // 8 B: 借用引用；NULL 表示负缓存（MRO 不存在该名）
};                              // 两种构建均 24 B，整表 96.0 KiB

#define MCACHE_HASH_METHOD(type, name) \
    ((((unsigned int)FT_ATOMIC_LOAD_UINT_RELAXED((type)->tp_version_tag) \
       ^ (unsigned int)(((Py_ssize_t)(name)) >> 3)) & ((1 << 12) - 1)))
```

这组实现确立了五条运行边界：

1. **96.0 KiB 常驻 L2 与负缓存**：整表固定 96.0 KiB（无 GIL 下 `_PySeqLock` 填入 4 B 对齐填充，表尺寸不变）；当 `find_name_in_mro()` 确认某属性名不在类 MRO 中时将 `value = NULL` 写入槽位，防止高频读取普通实例属性时反复扫 MRO。
2. **按指针地址而非字符串哈希寻址**：`MCACHE_HASH_METHOD` 用 `((Py_ssize_t)name) >> 3` 异或版本号并做指针判等 `entry->name == name`。编译期驻留的属性标识符恒定命中，但热路径若向 `getattr(obj, f"col_{i}")` 传入非驻留临时串则会 100% 穿透并驱逐同槽热项。
3. **直接映射碰撞边界**：按 `calc/01.py` 复算 $`1 - (1 - 1/4096)^{M-1}`$，活跃 `(type, name)` 组合数为 256 时碰撞率 6.0%、1,024 时 22.1%、2,048 时 39.3%、4,096 时达 63.2%。
4. **`PyType_Modified()` 递归清零与千次熔断**：任意 `type_setattro()` 修改类属性都会调 `type_modified_unlocked()` 递归清零本类及全部子类的 `tp_version_tag` 与 `_spec_cache`；下次查找由 `assign_version_tag()` 递归校验所有基类并递增 `tp_versions_used`。单类耗满 `MAX_VERSIONS_PER_CLASS = 1000` 次后（50 req/s 改类只需 20.0 s，500 req/s 仅 2.0 s），该类与全部子类永久返回版本号 0，彻底退回线性 MRO 扫描[[6]](https://github.com/python/cpython/blob/v3.15.3/Objects/typeobject.c)。
5. **无 GIL `_PySeqLock` 无锁乐观读**：`Py_GIL_DISABLED` 下读路径经 `_PySeqLock_BeginRead()` / `_Py_TryXGetStackRef()` / `_PySeqLock_EndRead()` 实现无锁校验，写路径最后以 release 语义写入 `entry->version` 杜绝悬垂读[[6]](https://github.com/python/cpython/blob/v3.15.3/Objects/typeobject.c)。

![tp_version_tag 变更超千次即永久熔断类型缓存](assets/01-pyobject-type-descriptor/fig-04.svg)

### 2.4 与 PEP 659 自适应特化的联动

Python 3.11 落地的 PEP 659 特化器（`Python/specialize.c:840-1090`）直接以 `tp_version_tag != 0` 为守卫，将热点 `LOAD_ATTR` / `STORE_ATTR` 压缩为单条特化指令[[12]](https://github.com/python/cpython/blob/v3.15.3/Python/specialize.c)[[21]](https://peps.python.org/pep-0659/)：

- **`LOAD_ATTR_INSTANCE_VALUE`**：类无覆盖型描述符且启用 `Py_TPFLAGS_INLINE_VALUES` 时，在 `CACHE` 槽缓存类型版本、共享键表版本与内联槽下标 `index`，执行期直取 `values->values[index]`。
- **`LOAD_ATTR_SLOT` / `STORE_ATTR_SLOT`**：命中 `__slots__` 的 `PyMemberDescrObject`（`Py_T_OBJECT_EX`、非 `_Py_AFTER_ITEMS`、无审计读标志）时，将字节偏移 `dmem->offset` 直接写入 `cache->index`，绕过整个 `member_get()` / `member_set()` 调用；连 `obj.__class__` 也特判为 `offsetof(PyObject, ob_type)` 复用此路径。
- **`LOAD_ATTR_PROPERTY`**：命中纯 Python getter 的 `@property` 时缓存 `tp_version_tag`、`func_version` 与 `fget` 指针（无 GIL 下要求延迟引用计数），在虚拟机循环内直接建帧执行 getter。

一旦 `tp_version_tag` 熔断或被外部扩展破坏，以上全部特化快路径都会失效或读出脏值（完整机制见 [PY-07](./07-adaptive-specializer-jit.md)）。

---

## 第 3 章 · 属性查找五步协议与描述符机制

### 3.1 实例属性读写协议：`_PyObject_GenericGetAttrWithDict` 逐行拆解

实例属性查找规则硬编码在 `Objects/object.c:1893-2127` 的 `_PyObject_GenericGetAttrWithDict()` 与 `_PyObject_GenericSetAttrWithDict()` 中[[5]](https://github.com/python/cpython/blob/v3.15.3/Objects/object.c)[[14]](https://docs.python.org/3/reference/datamodel.html)。慢路径读取 `obj.name` 严格按五步执行：

1. **查类型 MRO 并截获数据描述符（第 1925–1939 行）**：经 `_PyType_LookupStackRefAndVersion(tp, name, &cref.ref)` 取得类层对象 `descr`。若 `f = Py_TYPE(descr)->tp_descr_get` 非空且 `PyDescr_IsData(descr)` 为真，立刻调用 `f(descr, obj, (PyObject *)tp)` 返回，完全不看实例数据。
2. **查实例内联值或 `__dict__`（第 1940–1985 行）**：若带 `Py_TPFLAGS_INLINE_VALUES` 且 `name` 为精确 `str`，先走 `_PyObject_TryGetInstanceAttribute(obj, name, &res)` 直查尾部内联槽（零字典物化）；仅当 `name` 为 `str` 子类等边界情形时才调 `_PyObject_MaterializeManagedDict(obj)`。其余托管或自定义偏移字典走 `PyDict_GetItemRef()`。
3. **调非数据描述符（第 1987–1994 行）**：实例层落空时，若第 1 步取得 `f != NULL`（仅有 `__get__` 无 `__set__`/`__delete__`），此时执行 `f(descr, obj, (PyObject *)tp)`——普通方法绑定 `self` 与 `cached_property` 首次求值均在此步完成。
4. **返回普通类属性（第 1996–2000 行）**：`descr != NULL` 且 `f == NULL` 时直接返回类常量。
5. **抛 `AttributeError` 与 `__getattr__` 兜底（第 2002–2008 行）**：全步未命中则构造带拼写建议的 `AttributeError`；仅当类定义了 `__getattr__` 时，`slot_tp_getattr_hook()` 才捕获该异常并回调 `__getattr__(self, name)`。

![一次 obj.x 读取穿过特化缓存、类型缓存与描述符链](assets/01-pyobject-type-descriptor/fig-05.svg)

覆写这两个钩子有两条常见坑：在 `__getattribute__` 内直接写 `self.x` 或 `self.__dict__` 会引发无限递归，需改调 `object.__getattribute__(self, name)`；在 `__getattr__` 内若业务代码意外抛出 `AttributeError`，外层 `hasattr()` 或 `getattr(obj, k, default)` 会把真实 bug 静默吞成属性缺失。

写路径 `_PyObject_GenericSetAttrWithDict(obj, name, value, dict)`（`del` 传 `value == NULL`）则更干脆：先查 MRO，只要 `Py_TYPE(descr)->tp_descr_set != NULL` 就无条件交给描述符；否则带 `Py_TPFLAGS_INLINE_VALUES` 的对象走 `_PyObject_StoreInstanceAttribute()` 原地写内联槽（仅在超 `SHARED_KEYS_MAX_SIZE = 30` 或键冲突时脱离物化字典）[[8]](https://github.com/python/cpython/blob/v3.15.3/Objects/dictobject.c)；既无字典又无写描述符时，对不存在属性报 `no __dict__ for setting new attributes`，对只读类属性报 `attribute '...' is read-only`[[5]](https://github.com/python/cpython/blob/v3.15.3/Objects/object.c)。

### 3.2 类对象查找与 `super()` 查找：三条路径的精确分叉

访问 `Cls.name` 时执行 `PyType_Type.tp_getattro` 指向的 `_Py_type_getattro_stackref()`（`Objects/typeobject.c:6723-6841`）[[6]](https://github.com/python/cpython/blob/v3.15.3/Objects/typeobject.c)：

1. 先查元类 `metatype = Py_TYPE(type)` 的 MRO，若命中数据描述符则以 `(meta_attr, type, metatype)` 调用并返回；
2. 否则沿 `type.__mro__` 查找 `attr_obj`；若带 `tp_descr_get`，对 `PyStaticMethod_Type` 特判直接返回底层函数免描述符调用，其余以第二参数为 `NULL` 调用 `local_get(attr_obj, NULL, (PyObject *)type)`（因此 `Cls.method` 返回原函数、`Cls.prop` 返回 `property` 本身、`Cls.cm` 绑定 `Cls`）；
3. 仍未命中才回退元类非数据描述符或元类普通属性。

而 `super(Cls, obj).name` 走 `super_getattro()`（`Objects/typeobject.c:13025`）[[6]](https://github.com/python/cpython/blob/v3.15.3/Objects/typeobject.c)：除特判 `__class__` 返回 `super` 类型外，进入 `do_super_lookup()` 跳过 `obj.__dict__`，直接从 `su->obj_type->tp_mro` 中 `su->type` 的下一个位置起逐类查 `tp_dict` 并调用 `tp_descr_get`[[13]](https://docs.python.org/3/howto/descriptor.html)。因此 `super().x` 只能解析类层方法与描述符，读不到父类写进实例字典的普通属性。

### 3.3 描述符全家桶源码对照：数据 vs 非数据与 `__set_name__`

`Objects/descrobject.c:1029` 用三行代码划定数据描述符与非数据描述符的唯一分界[[7]](https://github.com/python/cpython/blob/v3.15.3/Objects/descrobject.c)：

```c
// Objects/descrobject.c (CPython 3.15.3)
int PyDescr_IsData(PyObject *ob) {
    return Py_TYPE(ob)->tp_descr_set != NULL;
}
```

只要定义了 `tp_descr_set`（Python 层定义 `__set__` 或 `__delete__` 之一），就是数据描述符；仅有 `tp_descr_get` 则是非数据描述符[[13]](https://docs.python.org/3/howto/descriptor.html)。

![六类描述符由 tp_descr_set 决定是否压过实例字典](assets/01-pyobject-type-descriptor/fig-06.svg)

六类内建与标准库描述符的行为对照如下：

- **`PyProperty_Type`（`Objects/descrobject.c:1685, 2068`）**：即便不写 setter，C 层仍固定填入 `property_descr_set`，因此只读 `@property` 也是数据描述符；对其赋值会因 `gs->prop_set == NULL` 抛 `AttributeError`，不会被实例字典静默遮蔽[[7]](https://github.com/python/cpython/blob/v3.15.3/Objects/descrobject.c)。
- **`PyMemberDescr_Type`（`Objects/descrobject.c:163, 233`）**：由 `__slots__` 或 C 扩展 `tp_members` 生成，数据描述符，直读 `(char *)obj + offset` 并可被特化为 `LOAD_ATTR_SLOT`[[12]](https://github.com/python/cpython/blob/v3.15.3/Python/specialize.c)。
- **`PyGetSetDescr_Type`（`Objects/descrobject.c:184, 243`）**：C 级动态属性，类上的 `__dict__` 与 `__weakref__` 自身就是经 `subtype_getset_dict` / `subtype_getset_weakref` 注入的此类描述符[[6]](https://github.com/python/cpython/blob/v3.15.3/Objects/typeobject.c)。
- **`PyFunction_Type`（`Objects/funcobject.c:1293`）**：仅实现 `func_descr_get`，非数据描述符，实例读取时生成绑定方法（直接调用 `obj.m()` 走 `LOAD_METHOD` 零分配，见 [PY-08](./08-functions-closures-vectorcall.md)），可被同名实例属性覆盖。
- **`PyClassMethod_Type` / `PyStaticMethod_Type`（`Objects/funcobject.c:1561, 1825`）**：仅实现 `tp_descr_get`，非数据描述符。
- **`functools.cached_property`（`Lib/functools.py:1137`）**：刻意只写 `__get__` 的非数据描述符。首次访问写入 `instance.__dict__[self.attrname] = val`，后续访问在查找第 2 步直中实例字典；借 PEP 487 的 `__set_name__(self, owner, name)` 自动获取绑定名[[20]](https://peps.python.org/pep-0487/)，但依赖 `__dict__`（与纯 `__slots__` 互斥）且可被外部赋值覆盖。

描述符实例挂在 `cls.__dict__` 上由全类实例共享。自定义校验描述符若在 `self._data[instance] = v` 中用普通字典存每实例状态，会永久锁死所有访问过的实例造成泄漏；正确做法是存回实例私有属性，或对支持弱引用的类使用 `weakref.WeakKeyDictionary`[[13]](https://docs.python.org/3/howto/descriptor.html)。

---

## 第 4 章 · `__slots__`、内联值与数据容器选型：定量算例与误用陷阱

### 4.1 `__slots__` 在 `type_new_descriptors()` 与 `dataclasses._add_slots()` 中的底层实现

定义 `__slots__ = ("a", "b", "c", "d")` 时，`Objects/typeobject.c:4384-4753` 执行三步改写[[6]](https://github.com/python/cpython/blob/v3.15.3/Objects/typeobject.c)：第一，因未包含 `"__dict__"` 与 `"__weakref__"`，`type_new_slots()` 置 `add_dict = 0`、`add_weak = 0`，一举剥离尾部内联值数组与 16 B 的 `Py_TPFLAGS_PREHEADER`[[9]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_object.h)；第二，`type_new_descriptors()` 从 `base->tp_basicsize`（16 B）起步按每槽 8 B 填充 `PyHeapTypeObject` 尾部的 `Py_T_OBJECT_EX` `PyMemberDef` 数组并更新 `tp_basicsize`，随后封装成 `PyMemberDescrObject` 写入类字典；第三，拦截非 `tuple` 的变长内建子类（`tp_itemsize != 0`，如 `int`/`str`/`bytes`）直接抛 `TypeError`。

由于 `tp_basicsize` 只能在类创建期确定，`Lib/dataclasses.py:1345` 的 `@dataclass(slots=True)` 在 `_add_slots()` 中无法原地改类，而是复制原类字典、剥离同名类默认值与旧 `__dict__`/`__weakref__`、自动过滤父类已有的 `inherited_slots`（天然避免双槽遮蔽），调用 `type(cls)(cls.__name__, cls.__bases__, cls_dict)` 创建并返回全新类对象，同时修正方法闭包里的 `__classcell__` 保证零参数 `super()` 指向新类。若外部元类在 `__init_subclass__` 中登记类引用，会看到钩子触发两次，需以最终返回的类为准。

### 4.2 全景字节矩阵：2 / 4 / 8 / 16 属性的现代复算对照

下表全部数字由 `calc/01.py` 按 CPython 3.15.3 LP64 源码公式复算，并经 Python 3.14.7 `tracemalloc` 逐行核验（统计对象壳与属性容器净占用，不含字段值本身）：

| 属性数 $`k`$ | `__slots__` | `__slots__` + `__weakref__` | `namedtuple` | 普通类（内联值） | 普通类（物化 `__dict__`） | 普通类（退化 combined dict） | `__slots__` 省比（对内联 / 物化 / 退化） |
|---|---|---|---|---|---|---|---|
| $`k = 2`$ | 48 B（457.8 MiB） | 64 B | 64 B | 88 B（839.2 MiB） | 152 B（1,449.6 MiB） | 272 B（2,594.0 MiB） | 45.5% / 68.4% / 82.4% |
| $`k = 4`$ | 64 B（610.4 MiB） | 80 B | 80 B | 104 B（991.8 MiB） | 168 B（1,602.2 MiB） | 288 B（2,746.6 MiB） | 38.5% / 61.9% / 77.8% |
| $`k = 8`$ | 96 B（915.5 MiB） | 112 B | 112 B | 144 B（1,373.3 MiB） | 208 B（1,983.6 MiB） | 416 B（3,967.3 MiB） | 33.3% / 53.8% / 76.9% |
| $`k = 16`$ | 160 B（1,525.9 MiB） | 176 B | 176 B | 216 B（2,059.9 MiB） | 280 B（2,670.3 MiB） | 680 B（6,485.0 MiB） | 25.9% / 42.9% / 76.5% |

*注：括号内为 1,000 万个实例净占用（`calc/01.py`）。`@dataclass(slots=True)` 与 `__slots__` 字节一致；`Py_GIL_DISABLED` 下带 GC 对象壳字节同上，无 GC 标量字段每对象 +16 B。*

![4 属性实例在普通类、物化字典与 slots 间差出百字节](assets/01-pyobject-type-descriptor/fig-07.svg)

四条量化判断值得沉淀为设计口径：

1. **内联值已砍掉历史一半浪费，但 `__slots__` 仍保有 25.9%–45.5% 净省**：1,000 万个 4 属性实例从 991.8 MiB 压至 610.4 MiB，单进程立省 381.4 MiB，且省去预头与内联元数据初始化使实例化略快约 10%–15%；单次属性读取则因双方均被 PEP 659 特化而基本持平。
2. **最隐蔽的膨胀来自 `__dict__` 物化与 combined dict 退化**：热路径一旦调用 `vars(obj)`，4 属性对象立刻涨到 168 B（1,000 万实例 1,602.2 MiB）并向循环 GC 多塞入 1,000 万个待扫描字典；动态键突破 `SHARED_KEYS_MAX_SIZE = 30` 后，8 属性对象膨胀至 416 B（3,967.3 MiB），`__slots__` 省幅达 76.9%–82.4%。
3. **只加 `"__weakref__"` 仍支付整 16 B 预头**：`_PyType_PreHeaderSize()` 以 `Py_TPFLAGS_PREHEADER` 整体分配两指针（16 B），故 4 属性加弱引用从 64 B 跳至 80 B[[9]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_object.h)。
4. **`namedtuple` 已比同字段 `__slots__` 多 16 B**：CPython 3.14 / 3.15 `Include/cpython/tupleobject.h` 为 `PyTupleObject` 新增了 8 B `Py_hash_t ob_hash` 缓存，叠加 `PyVarObject`（24 B）、`PyGC_Head`（16 B）与 4 个指针共 80 B，大于同字段 `__slots__` 的 64 B。

### 4.3 `__slots__` 的六大工程误用陷阱

1. **子类漏写 `__slots__` 静默复活完整字典**：`__slots__` 不自动向下遗传。`class Child(SlottedParent): pass` 会重新开启 `MANAGED_DICT`、`INLINE_VALUES` 与 `MANAGED_WEAKREF`，令实例同时背负父类槽位与新增预头/字典，物化后总占用反而超过纯普通类[[6]](https://github.com/python/cpython/blob/v3.15.3/Objects/typeobject.c)[[14]](https://docs.python.org/3/reference/datamodel.html)。
2. **父子类声明同名槽位造成双槽遮蔽**：子类重申父类槽名不报错，但额外浪费 8 B 偏移并遮蔽父类 `member_descriptor`，令 `Parent.a.__get__(child)` 抛 `AttributeError`（`@dataclass(slots=True)` 可自动去重）。
3. **默认丧失弱引用能力**：移除 `MANAGED_WEAKREF` 后无法进入 `weakref.ref` 或 `WeakValueDictionary`，需按需加 `"__weakref__"`（+16 B）。
4. **与 `functools.cached_property` 互斥**：纯 `__slots__` 无 `__dict__`，访问 `cached_property` 直接抛 `TypeError`，需改用私有槽配普通 `@property`。
5. **多继承非空 `__slots__` 触发 C 布局冲突**：两个非空槽基类偏移无法叠合，类定义即抛 `TypeError: multiple bases have instance lay-out conflict`；所有 Mixin 均声明 `__slots__ = ()`[[14]](https://docs.python.org/3/reference/datamodel.html)。
6. **类变量默认值与反射框架摩擦**：槽名与同名类变量共存触发 `ValueError`；部分往 `obj.__dict__` 强行注入标记的老旧 ORM 或测试 mock 工具需额外适配。

### 4.4 工程选型决策树与跨语言对照

![数据载体先看实例规模与动态性再选 slots 或普通类](assets/01-pyobject-type-descriptor/fig-08.svg)

四条落地准则：

1. **常驻同类型实例低于 10 万个 → 普通类或标准 `@dataclass`**：1 万个 4 属性实例仅差 0.38 MiB，保留弱引用、`cached_property` 与调试便利更划算。
2. **常驻 10 万至千万级且字段固定 → 首选 `@dataclass(slots=True)`**：字节等价手写 `__slots__` 且自动防重槽；需要不可变再加 `frozen=True`（比 `namedtuple` 省 16 B），并配 CI 断言拦住子类漏声明。
3. **需要元组解包、位置下标或 O(1) 缓存哈希 → `NamedTuple` / `namedtuple`**：接受多 16 B 换取不可变序列协议。
4. **确需动态扩展属性且规模庞大 → 普通类 + 严控共享键表**：在 `__init__` 固定顺序初始化稳定字段（键数 $`\le 30`$），禁用热路径 `vars()`，把随机标签收拢到单一 `extra: dict | None = None` 字段。

横向对照 [Go 源码长卷](https://zyaochen.github.io/go-source-scroll/)：Go 的值 `struct` 在编译期固定偏移，4 个 `int64` 连续占 32 B，无对象头、无引用计数、切片内缓存行连续；CPython 即便用上 `__slots__`，4 字段对象壳仍占 64 B，再加 4 个堆上独立装箱的 `int`/`float`（各 24–40 B），两层合计达 160–224 B，是 Go 的 5–7 倍。海量数值记录在用完 `__slots__` 后仍需下沉至 `array`、NumPy 结构化数组或 Arrow 列式缓冲（详见 [PY-02](./02-int-float-str-bytes.md) 与 [PY-03](./03-list-tuple-deque.md)）。

---

## 第 5 章 · 典型故障与公开事故：对象膨胀、描述符共享锁与类型缓存撕裂

### 5.1 【公开事故】Oyster.com 静态内容缓存：`__slots__` 单行改动在 4 台 6 GB 进程上节省超 9 GB 内存（2013 年 11 月）

- **时间与组织**：2013 年 11 月由 Oyster.com 工程师 Ben Hoyt 公开复盘《Saving 9 GB of RAM with Python `__slots__`》（归档于 `benhoyt.com`）[[25]](https://benhoyt.com/writings/save-ram-with-python-slots/)。
- **线上现象**：Oyster.com 的 4 个 6 GB Python Web 进程将海量静态内容缓存在进程内字典中，其中三属性 `Image` 类（`id`、`caption`、`url`）常驻约 100 万个实例，长期推高 RSS[[25]](https://benhoyt.com/writings/save-ram-with-python-slots/)。
- **根因与修复**：当时运行时无内联值数组，100 万个 `Image` 各自携带一张独立 `__dict__` 重复存相同键名与空槽。团队仅加一行 `__slots__ = ['id', 'caption', 'url']`，4 个 6 GB 进程各省超 2 GB、合计释放超 9 GB RAM[[25]](https://benhoyt.com/writings/save-ram-with-python-slots/)。Ben Hoyt 同时提醒仅对数千至百万级实例的小类使用 `__slots__`，避免过早优化。
- **CPython 3.15.3 与 2026 生态再校准**：用 `calc/01.py` 复算同规格 100 万个 3 属性对象，在 PEP 412 共享键表[[19]](https://peps.python.org/pep-0412/) 与 3.13/3.14 内联值加持下，普通类壳已压至 96 B（91.6 MiB），`__slots__` 为 56 B（53.4 MiB），净省 38.1 MiB（41.7%）；但若发生 `__dict__` 物化（160 B）或退化为 combined dict（280 B），单进程差额立即反弹至 99.2 MiB（65.0%）或 213.6 MiB（80.0%）。2026 年 3 月 Pydantic 官方工程复盘进一步印证了现代对象治理的侧重点[[30]](https://pydantic.dev/articles/pydantic-bitset-performance)：Victorien Plot 发现模型内存大头不在 PEP 412 而在每实例持有的 `model_fields_set` 集合（测试负载占约 800 MB）；底层改为 Rust `u8`/`u16`/`fixedbitset` 位图后内存最多省 55%、多字段模型校验速度亦显著提升，但因对外通过 `@property` 暴露为 `set[str]`，仍需严守既有描述符兼容契约[[30]](https://pydantic.dev/articles/pydantic-bitset-performance)。

### 5.2 【公开事故】CPython `functools.cached_property` 类级全局锁争用与 Python 3.12 数据描述符回归（2021–2023 年）

- **时间与组织**：横跨 CPython 核心团队与 Celery/Kombu 生态的三连公开事件——`python/cpython#87634`（2021-03 至 2023-03）[[26]](https://github.com/python/cpython/issues/87634)、`python/cpython#106292`（2023-06 至 07）[[27]](https://github.com/python/cpython/issues/106292) 与 `celery/kombu#1804`（2023-10）[[28]](https://github.com/celery/kombu/issues/1804)。
- **三层连锁故障**：
  1. **描述符挂在类上制造跨实例全局锁（`cpython#87634`）**：Python 3.8 的 `functools.cached_property` 在 `__init__` 内创建了一把未文档化的 `self.lock = RLock()`。因描述符归属类字典，这把锁成为全类共享锁，令多线程 Web 框架中互不相干的请求对象并发首次读同一延迟属性时互相阻塞[[26]](https://github.com/python/cpython/issues/87634)。PR `#101890` 于 2023 年 2 月先期合入 Python 3.12 移除该锁，2023 年 3 月指导委员会裁定（`steering-council#172`）维持该移除决策。
  2. **去锁误删 `__dict__` 检查，击穿数据描述符子类（`cpython#106292`）**：PR `#101890` 认为普通非数据描述符第二次读取不会再进 `__get__`，顺手删掉了 `__get__` 内的 `instance.__dict__` 查表。Python 3.12.0b3 发布后 Trey Hunner 报出回归：继承 `cached_property` 并加 `__set__` 的子类（如 `settable_cached_property` 与 Dask 工具类）因 `PyDescr_IsData()` 为真升级为数据描述符，每次读取都先调 `__get__`，失去查表后变成每次重算[[27]](https://github.com/python/cpython/issues/106292)。CPython 在 3.12 正式版前经 PR `#106380`/`#106469` 恢复了 `__dict__` 校验。
  3. **下游依赖未文档化 `.lock` 升级即崩溃（`celery/kombu#1804`）**：Python 3.12.0（2023 年 10 月 2 日）发布仅 3 天后，2023 年 10 月 5 日 `celery/kombu#1804` 报告 Celery 5.3.4 / Kombu 5.3.2 执行 `c.Task = MyTask` 在 Kombu 子类 `__set__` 的 `with self.lock:` 处直接抛 `AttributeError: 'cached_property' object has no attribute 'lock'`[[28]](https://github.com/celery/kombu/issues/1804)，随后由 Kombu PR `#1811` 改为自建锁修复。

### 5.3 【公开事故】SWIG 扩展直清 `Py_TPFLAGS_VALID_VERSION_TAG` 破坏类型缓存与特化守卫（2022 年 11 月–2023 年 2 月）

- **时间与组织**：2022 年 11 月 9 日由 Python 核心开发者 Thomas Wouters 在 `python/cpython#99293` 披露，波及 SWIG < 4.1.0 及大量检入 SWIG 生成封装代码的下游项目（如 OSGeo/GDAL）[[29]](https://github.com/python/cpython/issues/99293)。
- **根因与影响**：`type_cache` 与 Python 3.11+ 的 PEP 659 特化指令以 `tp_version_tag` 为守卫。SWIG 4.1.0 之前的模板在改写类型属性后既未调 `PyType_Modified(type)` 也未清零 `tp_version_tag`，而是直接按位清掉了内部标志 `Py_TPFLAGS_VALID_VERSION_TAG`[[29]](https://github.com/python/cpython/issues/99293)。后果一是在 `--with-pydebug` 调试构建触发一致性断言崩溃；后果二是在关闭断言的生产构建中，`tp_version_tag` 维持非零旧值让特化指令继续命中过期缓存，且漏掉对全部子类的递归版本失效，导致子类在历史版本中也可能读到脏属性。
- **修复与启示**：SWIG 4.1.0 改调 `PyType_Modified()`，CPython 亦经 PR `#101736` 在 `PyTypeObject` 官方文档将 `Py_TPFLAGS_VALID_VERSION_TAG` 标为内部特征禁止读写[[15]](https://docs.python.org/3/c-api/typeobj.html)[[29]](https://github.com/python/cpython/issues/99293)。

![四类对象与描述符事故分别击穿布局、锁与缓存守卫](assets/01-pyobject-type-descriptor/fig-09.svg)

### 5.4 【示意】高频风控特征缓存千万级实例的布局退化与 `tp_version_tag` 熔断算例

以下为按机制构造的示意场景，数字为算例（全部由 `calc/01.py` 复算产出），不对应任何真实公司。

某风控特征缓存部署于 2.0 GiB（2,048 MiB）容器，扣去基础运行时与只读表 300 MiB 后，留给 800 万个 8 属性 `FeatureRecord` 实例的预算为 1,748.0 MiB；服务在 5 层继承链的规则类上以 200 req/s 每请求执行 40 次属性读取：

| 运行形态（`calc/01.py` 复算） | 单实例对象壳 | 800 万实例净内存 | 相对 1,748 MiB 预算 | 属性查找延迟与缓存状态 |
|---|---|---|---|---|
| 形态 A：`@dataclass(slots=True)` 基线 | 96 B | 732.4 MiB（0.72 GiB） | 富余 1,015.6 MiB | `LOAD_ATTR_SLOT`（~8 ns/次），40 次共 0.32 µs |
| 形态 B1：子类漏写 `__slots__` + 审计调 `vars()` | 208 B（144 B + 64 B） | 1,586.9 MiB | 仅余 161.1 MiB | 仍可特化，但 GC 额外追踪 800 万个字典 |
| 形态 B2：同子类写入每实例不同动态标签键 | 328 B（144 B + 184 B） | 2,502.4 MiB（2.44 GiB） | 超预算 754.4 MiB，触发 OOMKill | 共享键表退化，失去内联值局部性 |
| 形态 C：叠加每请求写入类属性 `Rule._last_seen` | 同上 | 同上 | 同上 | 200 req/s 下 5.0 s 耗尽 1,000 版本熔断，5 层 MRO 扫描（~110 ns）令 40 次读取升至 4.40 µs（慢 13.75 倍） |

一条遗漏 `__slots__` 的子类定义叠加 `vars()` 与动态键，让 800 万对象从 732.4 MiB 膨胀到 2.44 GiB 击穿容器限额；热路径顺手写类属性更会在 5.0 s 内永久废掉整棵规则树的 `type_cache` 与 PEP 659 特化。

---

## 第 6 章 · Runbook：对象内存审计、属性缓存健康度与描述符安全上线检查

- [ ] **用 `tracemalloc` 替代 `sys.getsizeof` 核算大对象池内存**：对常驻超 10 万个实例的核心类，采样创建 10,000 个实例前后的 `tracemalloc` `size_diff` 并扣除列表指针；若单实例净分配超 `32 + 8k` B 理论值 1.5 倍且对象池占容器预算超 35%，优先迁至 `@dataclass(slots=True)`[[6]](https://github.com/python/cpython/blob/v3.15.3/Objects/typeobject.c)[[10]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_dict.h)。
- [ ] **CI 强断言拦截 `__slots__` 继承链漏声明**：递归遍历所有 slotted 基类的 `__subclasses__()`，执行 `assert "__dict__" not in sub.__dict__ and not (sub.__flags__ & (1 << 4))` 校验未开启 `Py_TPFLAGS_MANAGED_DICT`[[1]](https://github.com/python/cpython/blob/v3.15.3/Include/object.h)；任意子类遗漏 `__slots__ = ()` 即阻断合并。
- [ ] **排查热路径 `__dict__` 物化与 combined dict 退化**：核对大对象类 `cls.__flags__ & (1 << 2)`（`Py_TPFLAGS_INLINE_VALUES`）并扫描热路径 `vars(` / `.__dict__` 调用；若共享键数超 `SHARED_KEYS_MAX_SIZE = 30` 或高频物化字典，将动态字段收拢至单一字典属性并改用显式字段元组序列化[[8]](https://github.com/python/cpython/blob/v3.15.3/Objects/dictobject.c)。
- [ ] **静态检测父子类同名 `__slots__` 重复声明**：CI 校验 `set(cls.__slots__) & set(ancestor_slots) == set()`，清除重复槽名或统一改用 `@dataclass(slots=True)` 借 `_add_slots()` 自动过滤继承槽位，杜绝双槽浪费与父类描述符 `AttributeError`。
- [ ] **用 `dis.dis(..., adaptive=True)` 抽检 `tp_version_tag` 熔断**：对热点函数预热 1,000 次后反汇编确认 `LOAD_ATTR` 已特化为 `LOAD_ATTR_INSTANCE_VALUE`、`LOAD_ATTR_SLOT` 或 `LOAD_ATTR_PROPERTY`[[12]](https://github.com/python/cpython/blob/v3.15.3/Python/specialize.c)；若仍停留通用 `LOAD_ATTR`，排查是否存在请求期改类属性（超 `MAX_VERSIONS_PER_CLASS = 1000`）或覆写元类 `mro()`（`_Py_ATTR_CACHE_UNUSED = 30000`）[[6]](https://github.com/python/cpython/blob/v3.15.3/Objects/typeobject.c)。
- [ ] **清理热路径非驻留动态字符串属性名**：审计循环内 `getattr(obj, name)` / `setattr(obj, name, v)`，对动态拼接或长度超 100 字符（`MCACHE_MAX_ATTR_SIZE = 100`）的属性名改为 `sys.intern()` 预驻留或直接改用 `dict` 查表，防止 4,096 槽 `type_cache` 持续穿透[[6]](https://github.com/python/cpython/blob/v3.15.3/Objects/typeobject.c)。
- [ ] **审计自定义描述符存储防强引用泄漏**：检索仓库全部 `__get__`/`__set__` 描述符实现，核验未用普通 `dict` 以业务实例作键保存状态；改存实例私有属性或 `weakref.WeakKeyDictionary`，并跑 10 万次创建-销毁回归验证 `gc.collect()` 后存活增量为 0[[13]](https://docs.python.org/3/howto/descriptor.html)。
- [ ] **升级 Python 3.12+ 前审计全部 `cached_property` 与子类**：对跨线程共享且非幂等 getter 自加每实例锁；清理对已移除内部属性 `self.lock` 的引用（`celery/kombu#1804`）；对添加 `__set__` 的数据描述符子类补单测验证连续两次读取仅求值一次[[26]](https://github.com/python/cpython/issues/87634)[[27]](https://github.com/python/cpython/issues/106292)[[28]](https://github.com/celery/kombu/issues/1804)。
- [ ] **用 `inspect.getattr_static` 零副作用定位描述符遮蔽**：排查方法被覆盖或属性返回旧值时，通过 `inspect.getattr_static(obj, attr)` 绕过 `__get__` 与 `__getattr__` 检查原始类字典对象并核验 `hasattr(type(d), "__set__")`，避免用 `hasattr(obj, attr)` 触发业务副作用[[13]](https://docs.python.org/3/howto/descriptor.html)。
- [ ] **核验多继承 MRO 深度与 Mixin 槽位规范**：对超 4 层或多基类模型在启动测试打印 `cls.__mro__`，要求 Mixin 一律声明 `__slots__ = ()` 且不覆写元类 `mro()`；遇 C3 冲突或 `instance lay-out conflict` 改用组合[[16]](https://www.python.org/download/releases/2.3/mro/)。
- [ ] **迁往 `python3.15t` 前分拆 GC 容器与非 GC 标量预算**：对比自定义类（`PyGC_Head` 与 32 B 头相抵）与海量非 GC 标量（`float`/`int` 每对象实增 16 B）的峰值 RSS；若标量占比过高致 RSS 增幅超 25%，将数值列迁入 `array` / NumPy 连续缓冲[[1]](https://github.com/python/cpython/blob/v3.15.3/Include/object.h)[[9]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_object.h)。
- [ ] **用调试版 CPython 校验扩展的 `PyType_Modified` 与 `abi3t`**：对自研与 SWIG 生成源码执行 `grep -rn "Py_TPFLAGS_VALID_VERSION_TAG\|->ob_refcnt\|->ob_type" src/` 并跑 `--with-pydebug` 回归；清标志全改 `PyType_Modified()`，直访成员全迁至 `Py_TYPE()` / `Py_REFCNT()` 适配 PEP 803 `abi3t`[[15]](https://docs.python.org/3/c-api/typeobj.html)[[24]](https://peps.python.org/pep-0803/)[[29]](https://github.com/python/cpython/issues/99293)。

---

## 延伸阅读

- **本书相邻篇目**：
  - [PY-02｜对象与容器｜int、float、str 与 bytes 的内存布局与驻留](./02-int-float-str-bytes.md) — 承接本篇，拆解基础标量与 PEP 393 紧凑 Unicode 的装箱字节与驻留池。
  - [PY-03｜对象与容器｜list、tuple、deque 的扩容、Timsort 与对象数组代价](./03-list-tuple-deque.md) — 展开 `PyTupleObject` 缓存哈希与指针数组缓存局部性对比。
  - [PY-04｜对象与容器｜dict、set 与 frozendict：紧凑哈希、键共享与插入保序](./04-dict-set-frozendict.md) — 深入 `Objects/dictobject.c` 的 PEP 412 共享键表、退化与 PEP 814 `frozendict`。
  - [PY-07｜编译与虚拟机｜PEP 659 自适应特化、Tier 2 微操作与 Copy-and-Patch JIT](./07-adaptive-specializer-jit.md) — 看清 `tp_version_tag` 如何驱动 `LOAD_ATTR` 特化与去优化护栏。
  - [PY-08｜编译与虚拟机｜函数对象、闭包 Cell、绑定方法与 Vectorcall 协议](./08-functions-closures-vectorcall.md) — 深入 `func_descr_get` 与 `LOAD_METHOD` 零分配调用。
  - [PY-12｜语言机制与异步｜元类构造协议、ABC 虚拟子类与 PEP 649 延迟注解](./12-metaclasses-abc-annotations.md) — 展开 `type.__prepare__`/`__new__`/`__init__` 与 `__init_subclass__`。
  - [PY-13｜并发与并行｜GIL 演化、PEP 703 Free-Threading 与子解释器](./13-gil-free-threading-subinterp.md) — 结合无 GIL 32 B 对象头评估多核并行的 CPU 与内存成本。
  - [PY-16｜内存与回收｜引用计数、永生对象、弱引用与析构陷阱](./16-refcount-immortal-weakref.md) — 深挖 PEP 683 永生对象、弱引用预头链表与析构语义。
  - [PY-17｜内存与回收｜循环垃圾回收：从三代分代到增量 GC 与无 GIL 停顿](./17-cyclic-gc-incremental.md) — 解释 `PyGC_Head` 在标准构建与无 GIL `mimalloc` 堆遍历中的演进。
  - [PY-20｜生态、扩展与诊断｜C API、Stable ABI（abi3 / abi3t）、Buffer 协议与 Rust/C++ 扩展](./20-c-api-abi3-pyo3-extensions.md) — 详解 PEP 803 `_Py_OPAQUE_PYOBJECT` 与 `abi3t` 跨版本分发。
- **兄弟系列在线对照**：
  - [SRE-Runtime · 03 Python 与 Node.js/V8 内存运维](https://zyaochen.github.io/sre-runtime/03-python-node-memory-gc/) — 从线上容器 OOM 与 RSS 治理视角对照 CPython 对象布局与分配器。
  - [Go 源码长卷](https://zyaochen.github.io/go-source-scroll/) — 对照编译期确定偏移的零头值类型 `struct` 与接口双指针模型。
  - [SRE-System](https://zyaochen.github.io/sre-system/) — 硬件缓存行对齐、局部性与写时复制底层原理。

## 参考文献

[1] CPython Core Developers. CPython 3.15.3 `Include/object.h` (2026) [https://github.com/python/cpython/blob/v3.15.3/Include/object.h](https://github.com/python/cpython/blob/v3.15.3/Include/object.h)

[2] CPython Core Developers. CPython 3.15.3 `Include/cpython/object.h` (2026) [https://github.com/python/cpython/blob/v3.15.3/Include/cpython/object.h](https://github.com/python/cpython/blob/v3.15.3/Include/cpython/object.h)

[3] CPython Core Developers. CPython 3.15.3 `Include/refcount.h` (2026) [https://github.com/python/cpython/blob/v3.15.3/Include/refcount.h](https://github.com/python/cpython/blob/v3.15.3/Include/refcount.h)

[4] CPython Core Developers. CPython 3.15.3 `Objects/object_layout.md` (2026) [https://github.com/python/cpython/blob/v3.15.3/Objects/object_layout.md](https://github.com/python/cpython/blob/v3.15.3/Objects/object_layout.md)

[5] CPython Core Developers. CPython 3.15.3 `Objects/object.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Objects/object.c](https://github.com/python/cpython/blob/v3.15.3/Objects/object.c)

[6] CPython Core Developers. CPython 3.15.3 `Objects/typeobject.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Objects/typeobject.c](https://github.com/python/cpython/blob/v3.15.3/Objects/typeobject.c)

[7] CPython Core Developers. CPython 3.15.3 `Objects/descrobject.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Objects/descrobject.c](https://github.com/python/cpython/blob/v3.15.3/Objects/descrobject.c)

[8] CPython Core Developers. CPython 3.15.3 `Objects/dictobject.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Objects/dictobject.c](https://github.com/python/cpython/blob/v3.15.3/Objects/dictobject.c)

[9] CPython Core Developers. CPython 3.15.3 `Include/internal/pycore_object.h` (2026) [https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_object.h](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_object.h)

[10] CPython Core Developers. CPython 3.15.3 `Include/internal/pycore_dict.h` (2026) [https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_dict.h](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_dict.h)

[11] CPython Core Developers. CPython 3.15.3 `Include/internal/pycore_interp_structs.h` (2026) [https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_interp_structs.h](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_interp_structs.h)

[12] CPython Core Developers. CPython 3.15.3 `Python/specialize.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Python/specialize.c](https://github.com/python/cpython/blob/v3.15.3/Python/specialize.c)

[13] Raymond Hettinger (Python Documentation). Descriptor Guide (2026) [https://docs.python.org/3/howto/descriptor.html](https://docs.python.org/3/howto/descriptor.html)

[14] Python Documentation. 3. Data model (2026) [https://docs.python.org/3/reference/datamodel.html](https://docs.python.org/3/reference/datamodel.html)

[15] Python Documentation. Type Object Structures (2026) [https://docs.python.org/3/c-api/typeobj.html](https://docs.python.org/3/c-api/typeobj.html)

[16] Michele Simionato. The Python 2.3 Method Resolution Order (2003) [https://www.python.org/download/releases/2.3/mro/](https://www.python.org/download/releases/2.3/mro/)

[17] Guido van Rossum. PEP 252 – Making Types Look More Like Classes (2001) [https://peps.python.org/pep-0252/](https://peps.python.org/pep-0252/)

[18] Guido van Rossum. PEP 253 – Subtyping Built-in Types (2001) [https://peps.python.org/pep-0253/](https://peps.python.org/pep-0253/)

[19] Mark Shannon. PEP 412 – Key-Sharing Dictionary (2012) [https://peps.python.org/pep-0412/](https://peps.python.org/pep-0412/)

[20] Martin Teichmann. PEP 487 – Simpler customisation of class creation (2015) [https://peps.python.org/pep-0487/](https://peps.python.org/pep-0487/)

[21] Mark Shannon. PEP 659 – Specializing Adaptive Interpreter (2021) [https://peps.python.org/pep-0659/](https://peps.python.org/pep-0659/)

[22] Eric Snow, Eddie Elizondo. PEP 683 – Immortal Objects, Using a Fixed Refcount (2022) [https://peps.python.org/pep-0683/](https://peps.python.org/pep-0683/)

[23] Sam Gross. PEP 703 – Making the Global Interpreter Lock Optional in CPython (2023) [https://peps.python.org/pep-0703/](https://peps.python.org/pep-0703/)

[24] Petr Viktorin, Nathan Goldbaum. PEP 803 – "abi3t": Stable ABI for Free-Threaded Builds (2025) [https://peps.python.org/pep-0803/](https://peps.python.org/pep-0803/)

[25] Ben Hoyt (Oyster.com). Saving 9 GB of RAM with Python `__slots__` (2013) [https://benhoyt.com/writings/save-ram-with-python-slots/](https://benhoyt.com/writings/save-ram-with-python-slots/)

[26] CPython Contributors. Issue #87634: `functools.cached_property` incorrectly locks the entire descriptor on class instead of per-instance locking (2021–2023) [https://github.com/python/cpython/issues/87634](https://github.com/python/cpython/issues/87634)

[27] Trey Hunner, Carl Meyer (CPython). Issue #106292: `cached_property` no longer works as a data descriptor in Python 3.12 (2023) [https://github.com/python/cpython/issues/106292](https://github.com/python/cpython/issues/106292)

[28] Adrian Moennich, Omer Katz (Celery/Kombu). Issue #1804: Assigning to `cached_property` is broken on Python 3.12 (2023) [https://github.com/celery/kombu/issues/1804](https://github.com/celery/kombu/issues/1804)

[29] Thomas Wouters et al. (CPython). Issue #99293: Assertion errors/stale cache in `typeobject.c` when `tp_version_tag` is not cleared (2022–2023) [https://github.com/python/cpython/issues/99293](https://github.com/python/cpython/issues/99293)

[30] Victorien Plot (Pydantic). Reducing Pydantic's Memory Footprint by 55% Using Bitsets (2026) [https://pydantic.dev/articles/pydantic-bitset-performance](https://pydantic.dev/articles/pydantic-bitset-performance)

---

上一篇：[PY-00｜索引｜Python 源码长卷：地图、篇目与阅读路径](./README.md) · [目录](./README.md) · 下一篇：[PY-02｜对象与容器｜int、float、str 与 bytes 的内存布局与驻留](./02-int-float-str-bytes.md)
