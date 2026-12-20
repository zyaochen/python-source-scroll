# PY-02｜对象与容器｜int、float、str 与 bytes 的内存布局与驻留

> **一句话**：CPython 的四类核心基础标量共享不可变值语义，在 C 内存层却各有权衡——`int` 以 `lv_tag` 位域和 30 位数组支持任意精度并在 3.15 将永生小整数池扩至 `[-5, 1024]`，`float` 以 24 B 固定装箱配 100 槽空闲链表压低分配损耗，`str` 靠 PEP 393 三档字符宽度与四态驻留兼顾紧凑与复用，`bytes`、`bytearray` 与 `memoryview` 则围绕拷贝放大与零拷贝所有权移交演进。
>
> 🎯 **这篇文档解决什么问题**：直读 CPython 3.15.3 源码，拆解 `PyLongObject`、`PyFloatObject`、`PyASCIIObject` / `PyCompactUnicodeObject`、`PyBytesObject`、`PyByteArrayObject` 与 `PyMemoryViewObject` 在 64 位 LP64 平台下的精确字节布局与 Free-Threaded 构建增量，讲清单个非 BMP 字符触发 4 倍扩容、`PyUnicode_AsUTF8` 懒缓存留存、`sys.intern()` 在无 GIL 下的永生泄漏、循环 `bytes` 切片 1,280 倍搬运放大，以及 Python 3.15 `bytearray.take_bytes()` 与 PEP 782 `PyBytesWriter` 的零拷贝机制，收口为三起公开事故复盘、一组百万事件综合算例与 12 条可落地 Runbook。
>
> 使用方式：适合排查 Python 进程常驻内存（RSS）异常偏高、字符串或二进制协议解析 CPU 热点、以及评估向 Python 3.15 与 Free-Threading 迁移的工程师。文中源码锚定 CPython 3.15.3，公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

- **结论 1（`int` 紧凑位域与 3.15 扩池）**：Python 3.12 以 `struct _PyLongValue`（8 B `lv_tag` + 4 B `digit` 数组）取代 `PyVarObject`[[1]](https://github.com/python/cpython/blob/v3.15.3/Include/cpython/longintrepr.h)[[19]](https://docs.python.org/3/whatsnew/3.12.html)，LP64 标准构建下 0 与单 digit 整数均占 28 B，64 位上限 $`2^{63}-1`$ 需 3 个 30 位 `digit`（36 B，为 C `int64_t` 的 4.5 倍；无 GIL 构建 52 B，达 6.5 倍）[[2]](https://github.com/python/cpython/blob/v3.15.3/Objects/longobject.c)。Python 3.15（`gh-133059`）将静态永生小整数池 `_PY_NSMALLPOSINTS` 从 257 扩至 1025，覆盖 `[-5, 1024]`（1,030 个对象仅占 32.19 KiB）[[4]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_runtime_structs.h)[[22]](https://docs.python.org/3/c-api/long.html)[[23]](https://github.com/python/cpython/issues/133059)，并保留默认 4,300 位十进制转换上限以阻断 CVE-2020-10735 DoS[[3]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_long.h)[[25]](https://github.com/python/cpython/issues/95778)。
- **结论 2（`float` 装箱倍率与 100 槽空闲链表）**：`PyFloatObject` 封装 8 B IEEE 754 `double`，标准构建占 24 B、无 GIL 构建占 40 B，不做值驻留，仅借每解释器 `Py_floats_MAXFREELIST = 100` 空闲链表（2.34 KiB）复用短命浮点[[5]](https://github.com/python/cpython/blob/v3.15.3/Objects/floatobject.c)[[6]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_freelist_state.h)。1,000 万个 `float` 存入 `list` 占 305.18 MiB（含扩容余量 314.71 MiB，无 GIL 下 457.76 MiB），相对 `array('d')` / NumPy `float64`（76.29 MiB）放大 4.0–6.0 倍。
- **结论 3（`str` 三档编码与 UTF-8 懒缓存放大）**：PEP 393 按最大码位动态选 1/2/4 B 字符数组[[14]](https://peps.python.org/pep-0393/)，PEP 623 在 Python 3.12 移除 `wstr` 将 LP64 头部缩至 40 B（ASCII）与 56 B（非 ASCII），千万条短串省出 76.29–152.59 MiB[[7]](https://github.com/python/cpython/blob/v3.15.3/Include/cpython/unicodeobject.h)[[15]](https://peps.python.org/pep-0623/)。但向 100 万字符 ASCII 串（0.95 MiB）混入 1 个 emoji 会令整串升级 UCS-4（3.81 MiB，4.0 倍），若 C 扩展再调用一次 `PyUnicode_AsUTF8AndSize()` 触发懒缓存，总体积升至 4.77 MiB（5.0 倍）且随对象终身不释放[[8]](https://github.com/python/cpython/blob/v3.15.3/Objects/unicodeobject.c)。
- **结论 4（字符串驻留四态与无 GIL 永生边界）**：CPython 3.15.3 以 `SSTATE_NOT_INTERNED`（0）到 `SSTATE_INTERNED_IMMORTAL_STATIC`（3）管理驻留生命周期[[9]](https://github.com/python/cpython/blob/v3.15.3/InternalDocs/string_interning.md)。标准构建中，`co_consts` 仅对满足 `[a-zA-Z0-9_]` 的 ASCII 字面量自动驻留，`sys.intern()` 走可回收态；但在 `Py_GIL_DISABLED` 构建下，所有常量与 `sys.intern()` 均强制永生，对高基数用户输入调 `sys.intern()` 会形成不可回收内存泄漏[[10]](https://github.com/python/cpython/blob/v3.15.3/Objects/codeobject.c)。
- **结论 5（`bytes` 切片二次放大与 3.15 零拷贝交接）**：`PyBytesObject` 仅对满切片 `b[:]` 复用自身，任何子切片均全量 `memcpy`[[11]](https://github.com/python/cpython/blob/v3.15.3/Objects/bytesobject.c)。10 MiB 网络帧按 4 KiB 循环执行 `buf = buf[4096:]` 在 2,560 轮内累计搬运 12.50 GiB（1,280.5 倍），改用 `memoryview` 切片可将拷贝归零（`urllib3#3711` 借此消除约 9 倍减速）[[13]](https://github.com/python/cpython/blob/v3.15.3/Objects/memoryobject.c)[[28]](https://github.com/urllib3/urllib3/pull/3711)。Python 3.15 让 `PyByteArrayObject` 直接内嵌 `ob_bytes_object`，新增 `bytearray.take_bytes()` 与 PEP 782 `PyBytesWriter` 消除转 `bytes` 时的双倍峰值[[12]](https://github.com/python/cpython/blob/v3.15.3/Objects/bytearrayobject.c)[[17]](https://peps.python.org/pep-0782/)[[20]](https://docs.python.org/3/whatsnew/3.15.html)。

本篇沿全书四维展开：结构维度逐字节拆解六类核心 C 结构体在 LP64 标准与无 GIL 构建下的排布；时序维度追踪 `SSTATE` 驻留流转、`unicode_fill_utf8` 懒加载、`bytes` 切片循环拷贝与 `ob_exports` 锁定触发 `BufferError` 的关键时刻；成本维度借纯标准库复算脚本量化千万级装箱与大帧解析倍率；演进维度串联 PEP 393、PEP 623、PEP 683、PEP 3118、PEP 782 与 Python 3.15 扩池及 `take_bytes()` 的工程取舍，并以三起公开事故与 12 条 Runbook 收口。

![CPython 基础类型在内存与安全间的三代演进](assets/02-int-float-str-bytes/fig-01.svg)

| 章节 | 回答的线上问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | 整数为何至少占 28 B、为何 3.15 中 `1000 is int("1000")` 为真、为何超长数字抛 `ValueError` | `_PyLongValue`、`lv_tag` 位域、`[-5, 1024]` 静态池、4,300 位限流与 `_pylong` | `sys.getsizeof()`、`sys.int_info`、`sys.get_int_max_str_digits()` |
| 第 2 章 | 为何百万级浮点列表内存膨胀 4–6 倍、为何 `float` 没有小值驻留池 | 24 B / 40 B 装箱、`Py_floats_MAXFREELIST = 100`、IEEE 754 与 `hash` 契约 | `array.array('d')`、`tracemalloc`、`memoryview` |
| 第 3 章 | 为何 1 个 emoji 让大字符串胀 4 倍、为何调一次 C 扩展内存回不去、`sys.intern()` 何时泄漏 | PEP 393 1/2/4 B、`PyUnicode_AsUTF8` 懒缓存、四态驻留与 `_PyUnicode_IsModifiable` | `sys._is_interned()`、`sys.getsizeof()`、`tracemalloc` |
| 第 4 章 | 为何网络帧切片拖垮 CPU、`bytearray` 扩容为何报 `BufferError`、3.15 如何零拷贝转 `bytes` | `bytes_subscript` 拷贝、`_PyManagedBufferObject`、`ob_exports`、`take_bytes()` 与 PEP 782 | `memoryview`、`with` 上下文、`bytearray.take_bytes()` |
| 第 5 章 | 大整数、驻留串与不可变字节在真实线上引发过哪些安全与内存故障 | CVE-2020-10735、CPython 3.12 `#110411/#113190` 泄漏、Starlette CVE-2024-47874 | LeakSanitizer、`line_profiler`、压力复现脚本 |
| 第 6 章 | 上线前与排障时怎样用量化门槛守住标量内存与零拷贝边界 | 12 条覆盖大整数限位、UTF-8 缓存、无 GIL 驻留、切片拷贝与 `take_bytes` 的检查项 | `PYTHONINTMAXSTRDIGITS`、`tracemalloc`、CI 静态与压测检查 |

---

## 第 1 章 · `int` 的任意精度布局、`lv_tag` 与小整数池扩围

### 1.1 从 `PyVarObject` 到 `_PyLongValue`：Python 3.12 的紧凑头与位域打包

在 C、Go 与 Rust 中，整数默认绑定固定字宽（`int32`、`int64`），溢出触发回绕或显式报错；Python 则要求 `int` 具备无缝任意精度——小到循环下标 0，大到 2,048 位加密模数，在用户侧均为同一个 `int` 类型。其底层实现由 `Include/cpython/longintrepr.h`、`Include/internal/pycore_long.h` 与 `Objects/longobject.c` 承担[[1]](https://github.com/python/cpython/blob/v3.15.3/Include/cpython/longintrepr.h)[[2]](https://github.com/python/cpython/blob/v3.15.3/Objects/longobject.c)[[3]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_long.h)。

Python 3.11 及以前，`PyLongObject` 沿用变长对象头 `PyObject_VAR_HEAD`，靠带符号的 `ob_size` 同时编码正负号与 `digit` 数组长度（正数 `ob_size > 0`、零 `ob_size == 0`、负数 `ob_size < 0`）。该布局在热路径算术中代价明显：取长度每次需取绝对值 `Py_ABS(Py_SIZE(a))`，判零、判负与判单字紧凑值又要经历多层分支。Python 3.12（`gh-101291`）重构 `PyLongObject`，剥离 `PyVarObject` 并引入紧凑的 `struct _PyLongValue`[[19]](https://docs.python.org/3/whatsnew/3.12.html)：

```c
// Include/cpython/longintrepr.h (CPython 3.15.3, 64-bit LP64)
#if PYLONG_BITS_IN_DIGIT == 30
typedef uint32_t digit;
typedef uint64_t twodigits;
#define PyLong_SHIFT          30
#define _PyLong_DECIMAL_SHIFT 9
#define _PyLong_DECIMAL_BASE  ((digit)1000000000)
#endif

typedef struct _PyLongValue {
    uintptr_t lv_tag;    /* 高 61 位: 无符号 ndigits; bit 2: 小整数位; bit 0..1: 符号 */
    digit ob_digit[1];   /* 变长 30 位进制数组，至少分配 1 个槽位 */
} _PyLongValue;

struct _longobject {
    PyObject_HEAD
    _PyLongValue long_value;
};

#define _PyLong_SIGN_MASK     3
#define _PyLong_NON_SIZE_BITS 3
```

`lv_tag` 是一次面向现代流水线的位域打包设计[[1]](https://github.com/python/cpython/blob/v3.15.3/Include/cpython/longintrepr.h)[[3]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_long.h)：

- **低 2 位（`lv_tag & 3`）编码符号**：0 表示正数、1 表示零、2 表示负数。符号提取简化为无分支减法 `sign = 1 - (lv_tag & 3)`（产出 `+1`、0、`-1`），取反 `2 - (lv_tag & 3)` 同样无分支。
- **第 3 位（bit 2，`IMMORTALITY_BIT_MASK = 4`）标记静态小整数**：热路径单次位与即可识别静态永生小整数，省去数值区间比较。
- **高 61 位（`lv_tag >> 3`）存无符号 `ndigits`**：读取长度退化为单条逻辑右移，省去 `abs()`。
- **单字紧凑整数快路径**：`_PyLong_IsCompact(op)`（公开为 `PyUnstable_Long_IsCompact`）仅判定 `lv_tag < (2 << 3)`（即 `ndigits <= 1`），`_PyLong_BothAreCompact(a, b)` 通过 `(a->lv_tag | b->lv_tag) < (2 << 3)` 一次位或同时检验双操作数。命中后 `_PyLong_CompactValue(op)` 两条指令解包出 C 原生带符号值，覆盖 $`[-(2^{30}-1), +(2^{30}-1)]`$（±1,073,741,823）内的绝大多数业务整数。

### 1.2 30 位进制与每档字节台阶：为何 0 占 28 B 而 64 位整数占 36 B

CPython 在 64 位平台选取 30 位而非 32 位作为单个 `digit` 基数，受四条不变量约束[[1]](https://github.com/python/cpython/blob/v3.15.3/Include/cpython/longintrepr.h)：顶部保留 2 位使 `2 * PyLong_BASE - 1` 永不溢出 `uint32_t`，减法借位可直接走无符号模运算；两个 30 位 `digit` 相乘结果至多 60 位，放入 64 位 `twodigits` 后仍留 4 位累加进位空间；单个 `digit` 恰好装下 9 位十进制数字（$`10^9 < 2^{30}`$）；且 30 为 32 位平台 15 位 `digit` 的整倍数，简化 `.pyc` 跨字宽 `marshal` 读写。任意整数 $`x`$ 的展开式为：

$$
|x| = \sum_{i=0}^{k-1} \text{ob\_digit}[i] \cdot 2^{30 i}, \qquad k = \max\left(1, \left\lceil \frac{\text{bit\_length}(|x|)}{30} \right\rceil\right)
$$

核查 `Objects/longobject.c`：`PyLong_Type.tp_basicsize = offsetof(PyLongObject, long_value.ob_digit)`（LP64 标准构建为 24 B，无 GIL 构建因 32 B 对象头扩至 40 B），`tp_itemsize = sizeof(digit) = 4` B；且 `int___sizeof___impl()` 强制以 `Py_MAX(_PyLong_DigitCount(self), 1)` 计算槽位数[[2]](https://github.com/python/cpython/blob/v3.15.3/Objects/longobject.c)。即便整数 0 的 `ndigits == 0`，CPython 仍保底分配 1 个置零的 `ob_digit[0]`，令所有快速路径可无条件读取 `ob_digit[0]`。因此 `sys.getsizeof(0)` 从 Python 3.11 的 24 B 变为 3.12–3.15.3 的 28 B。

![PyLongObject 以 lv_tag 与 30 位数组编码整数](assets/02-int-float-str-bytes/fig-02.svg)

按 `calc/02.py` 复算 LP64 平台各量级整数精确体积（本机 Python 3.14.7 实测与 CPython 3.15.3 源码定义完全一致）：

| 整数示例 | 30 位 `digit` 数 | LP64 标准构建 | LP64 无 GIL 构建 | 对比 C `int64_t`（8 B） |
|---|---|---|---|---|
| 0、1、$`2^{30}-1`$（1,073,741,823） | 1（0 保底 1 槽） | 28 B | 44 B | 3.50x / 5.50x |
| $`2^{30}`$ 至 $`2^{60}-1`$ | 2 | 32 B | 48 B | 4.00x / 6.00x |
| $`2^{60}`$ 至 $`2^{63}-1`$（雪花 ID / 纳秒时间戳） | 3 | 36 B | 52 B | 4.50x / 6.50x |
| $`2^{90}`$ | 4 | 40 B | 56 B | 5.00x / 7.00x |
| $`2^{2048}-1`$（2048 位 RSA 模数） | 69 | 300 B | 316 B | 无原生定宽对应 |
| 4,300 位十进制上限（约 14,285 位二进制） | 477 | 1,932 B | 1,948 B | 受安全护栏拦截上限 |

分布式业务最常见的 64 位雪花 ID、数据库 `BIGINT` 主键与纳秒时间戳普遍落在 $`[2^{60}, 2^{63}-1]`$，刚好跨过 60 位边界跌入 3 个 `digit` 档位（标准构建 36 B，无 GIL 构建 52 B）。1,000 万个此类 ID 放入 `list[int]` 仅对象本体即占 343.32 MiB，含 8 B 指针数组达 419.62 MiB（`array('q')` 仅 76.29 MiB）；在 `pymalloc` 的 16 B 分档池中，36 B 对象还会向上归入 48 B 尺寸类（详见 [PY-18](./18-pymalloc-mimalloc-arenas.md)），实际堆占用更高。

### 1.3 静态永生小整数池：Python 3.15 扩至 `[-5, 1024]` 与 `is` 语义陷阱

为了消除循环下标、状态码与逐字节访问（0..255）引发的高频堆分配，CPython 在 `_PyRuntime.static_objects.singletons.small_ints` 中静态预分配了一段永生小整数[[4]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_runtime_structs.h)[[16]](https://peps.python.org/pep-0683/)。

过去二十余年该缓存固定为 `[-5, 256]`（262 个，Python 3.14.7 实测 `int("256") is 256` 为 `True`、`int("257") is 257` 为 `False`）。在 Python 3.15 中，经 `python/cpython#133059` 微基准论证（HTTP 状态码 200–599、分页大小与 512/1024 缓冲尺寸高频落于 `[257, 1024]`），核心团队将 `_PY_NSMALLPOSINTS` 扩大四倍至 1025[[4]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_runtime_structs.h)[[22]](https://docs.python.org/3/c-api/long.html)[[23]](https://github.com/python/cpython/issues/133059)：

```c
// Include/internal/pycore_runtime_structs.h (CPython 3.15.3)
#define _PY_NSMALLPOSINTS           1025
#define _PY_NSMALLNEGINTS           5

struct _Py_static_objects {
    struct {
        /* 范围: [-5, 1024]，共 1,030 个静态永生 PyLongObject */
        PyLongObject small_ints[_PY_NSMALLNEGINTS + _PY_NSMALLPOSINTS];
        ...
    } singletons;
};
```

按 `calc/02.py` 核算：因 8 B 对齐，`sizeof(PyLongObject)` 数组步长为 32 B（24 B 头 + 4 B `digit[0]` + 4 B 尾填充），3.14 的 262 个小整数占 8.19 KiB，3.15 的 1,030 个占 32.19 KiB——整进程仅多付 24.0 KiB 静态内存，且依托 PEP 683 永生标记在 `fork` 写时复制与无 GIL 并发下零缓存行争用[[16]](https://peps.python.org/pep-0683/)。这一变更也敲响了 `is` 误用的警钟：`status is 404` 在 3.14 对动态值返回 `False`，升至 3.15 会悄然变为 `True`；官方文档明确指出 `[-5, 1024]` 仅属实现细节[[22]](https://docs.python.org/3/c-api/long.html)，整数比较一律采用 `==`。

### 1.4 算术快路径与进制转换护栏：Karatsuba、4,300 位限流与 `Lib/_pylong.py`

在运算与序列化边界上，`Objects/longobject.c` 与 `Include/internal/pycore_long.h` 设有三道分水岭[[2]](https://github.com/python/cpython/blob/v3.15.3/Objects/longobject.c)[[3]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_long.h)：

1. **单 digit 快速算术**：`_PyCompactLong_Add` / `Subtract` / `Multiply` 借 `_PyLong_BothAreCompact` 将 30 位内运算压入原生 `int64_t`，命中 `[-5, 1024]` 时直接返回永生单例。
2. **Karatsuba 乘法切档**：两乘数均超过 `KARATSUBA_CUTOFF = 70` 个 `digit`（约 2,100 位二进制）时，乘法从 $`O(n^2)`$ 竖式切至 $`O(n^{1.585})`$ 分治算法（平方阈值 `KARATSUBA_SQUARE_CUTOFF = 140`）。
3. **十进制转换护栏与 `_pylong` 分治**：2、4、8、16、32 进制按位打包严格为 $`O(n)`$；而十进制等非 2 次幂基在默认 `long_from_non_binary_base()` / `long_to_decimal_string_internal()` 中呈 $`O(n^2)`$，百万位数字串可卡死单核数秒（CVE-2020-10735）[[25]](https://github.com/python/cpython/issues/95778)[[26]](https://nvd.nist.gov/vuln/detail/CVE-2020-10735)。为此，CPython 固化默认上限 `_PY_LONG_DEFAULT_MAX_STR_DIGITS = 4300`（约 14,285 位二进制，超限抛 `ValueError`）与最小检查阈值 `_PY_LONG_MAX_STR_DIGITS_THRESHOLD = 640`（低于 640 位跳过检查保热路径）[[3]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_long.h)[[21]](https://docs.python.org/3/library/stdtypes.html)。Python 3.12 虽增补了 `Lib/_pylong.py` 亚二次分治转换（显式放宽上限后，`int -> str` 在 `size_a > 1000`、`str -> int` 在 `digits > 6000 && base == 10` 时自动切入），4,300 位默认安全阀仍作为防线保留至今。

---

## 第 2 章 · `float` 的 24 B 装箱、空闲链表与批量数值膨胀

### 2.1 `PyFloatObject` 极简布局与每解释器 100 槽空闲链表

Python 的 `float` 在现代 64 位平台直接封装 IEEE 754 binary64 `double`（52 位尾数，约 15–17 位十进制精度），结构体仅含对象头与 8 B 载荷：

```c
// Include/cpython/floatobject.h & Objects/floatobject.c (CPython 3.15.3)
typedef struct {
    PyObject_HEAD   // LP64 标准构建 16 B；Py_GIL_DISABLED 无 GIL 构建 32 B
    double ob_fval; // 8 B IEEE 754 binary64
} PyFloatObject;    // 总计: 24 B（标准）/ 40 B（无 GIL）

// Include/internal/pycore_freelist_state.h: #define Py_floats_MAXFREELIST 100
PyObject *
PyFloat_FromDouble(double fval)
{
    PyFloatObject *op = _Py_FREELIST_POP(PyFloatObject, floats);
    if (op == NULL) {
        op = PyObject_Malloc(sizeof(PyFloatObject));
        if (!op) return PyErr_NoMemory();
        _PyObject_Init((PyObject*)op, &PyFloat_Type);
    }
    op->ob_fval = fval;
    return (PyObject *) op;
}
```

表达式计算会高频产生微秒级短命临时浮点值。`Objects/floatobject.c` 借助每解释器 100 槽空闲链表 `floats`（满载仅 `100 * 24 B = 2,400 B`，约 2.34 KiB）实现 O(1) 弹出与回收[[5]](https://github.com/python/cpython/blob/v3.15.3/Objects/floatobject.c)[[6]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_freelist_state.h)。回收时 `float_dealloc()` 仅对精确 `float`（`PyFloat_CheckExact(op)`）归还空闲链表，自定义子类直走 `tp_free`；在 Python 3.13+ Free-Threaded 构建中，该空闲链表下沉至线程局部状态以消除跨核争用。

### 2.2 装箱税与缓存行局部性：1,000 万个 `float` 的 4×–6× 差距

空闲链表只加速临时周转，无法抵消常驻海量浮点的装箱体积。存入 `list[float]` 时，除 24 B（无 GIL 下 40 B）对象本体外，每个元素另占 8 B 指针槽位并叠加约 12.5% 扩容预留。

![四类数值载体在 LP64 下的装箱体积与千万元素开销](assets/02-int-float-str-bytes/fig-03.svg)

按 `calc/02.py` 复算 1,000 万个 64 位数值在 LP64 下的常驻开销：

| 存储载体（1,000 万元素） | 单元素净字节 | 总常驻内存 | 相对原生倍率 | CPU 64 B 缓存行与访存特征 |
|---|---|---|---|---|
| C `double` / `array('d')` / NumPy `float64` | 8 B | 76.29 MiB | 1.00x | 8 值/缓存行，顺序硬件预取与 SIMD 友好 |
| 标准 GIL `list[float]`（精确，不含扩容） | 32 B（24 + 8） | 305.18 MiB | 4.00x | 每元素 1 次指针追逐解引用 + 拆箱 |
| 标准 GIL `list[float]`（含 12.5% 扩容预留） | 33 B 均摊 | 314.71 MiB | 4.13x | 指针追逐 + 尾部空闲槽位 |
| 无 GIL `list[float]`（`Py_GIL_DISABLED`） | 48 B（40 + 8） | 457.76 MiB | 6.00x | 32 B 对象头把堆开销再推高 50% |
| 标准 GIL `list[int]`（64 位值，3 digits） | 44 B（36 + 8） | 419.62 MiB | 5.50x | 纯对象 343.32 MiB，分配器归入 48 B 档 |

除 4–6 倍空间膨胀外，遍历 `list[float]` 的指针追逐还会破坏 CPU L1 缓存局部性——64 B 缓存行在连续数组里装 8 个有效数，而在指针数组里只能触发随机堆地址解引用（详见 [PY-03](./03-list-tuple-deque.md)）。

### 2.3 IEEE 754 边界：`NaN` 恒等、`hash(float) == hash(int)` 与不做值驻留

1. **不做小浮点驻留的原因**：浮点数在实数轴上分布高熵，不像循环整数集中在 `[-5, 1024]`；且 IEEE 754 区分带符号零（`-0.0 == +0.0` 但 `math.copysign(1.0, -0.0)` 为 `-1.0`），在 `PyFloat_FromDouble()` 热路径加单例查表与符号位判定反而得不偿失。
2. **跨类型哈希相等契约**：为满足 `1 == 1.0` 时 `hash(1) == hash(1.0)`，CPython 统一选用 64 位梅森素数模数 `_PyHASH_MODULUS = (1 << 61) - 1`，将 `int`、`float`、`Fraction` 与 `Decimal` 按有理数对 $`2^{61}-1`$ 取模求哈希，保证即便 $`10^{20}`$ 级别的等值整数与浮点也能在 `dict` 中精准互查。
3. **`NaN` 混入字典键的静默泄漏**：虽然 `float('nan') != float('nan')`，但 Python 容器成员测试先判 `a is b` 再判 `a == b`。同一引用 `x` 放入字典后可凭 `is` 命中，而每次新解析出的 `float('nan')` 既不 `is` 也不 `==`，持续写入会让字典堆积无数永不命中的孤立槽位。

---

## 第 3 章 · `str` 的 PEP 393 紧凑表示、UTF-8 懒缓存与驻留状态机

### 3.1 从宽窄编译到 PEP 393 与 PEP 623：40 B / 56 B 头部与 1/2/4 B 编码阶梯

Python 3.2 及之前面临「窄构建 UCS-2 遇补充平面字符拆代理对」与「宽构建 UCS-4 让 ASCII 浪费 75% 内存」的两难。2010 年 Martin von Löwis 提出的 PEP 393 在 Python 3.3 落地[[14]](https://peps.python.org/pep-0393/)：按字符串最大 Unicode 码位（`maxchar`）动态选用 1 B、2 B 或 4 B 等宽数组，同时兼顾 $`O(1)`$ 下标索引与空间密度。

随后 Inada Naoki 提出 PEP 623，并于 Python 3.12 正式移除了为兼容旧 C API 保留的 `wstr`（8 B）与 `wstr_length`（8 B）成员[[15]](https://peps.python.org/pep-0623/)[[19]](https://docs.python.org/3/whatsnew/3.12.html)。核查 CPython 3.15.3 `Include/cpython/unicodeobject.h`，LP64 标准构建下三层结构体极为紧凑[[7]](https://github.com/python/cpython/blob/v3.15.3/Include/cpython/unicodeobject.h)：

```c
// Include/cpython/unicodeobject.h (CPython 3.15.3, LP64 标准构建)
typedef struct {
    PyObject_HEAD                  // 16 B（无 GIL 下 32 B）
    Py_ssize_t length;             // 8 B: 码位数量 len(s)
    Py_hash_t hash;                // 8 B: 缓存哈希值，未计算为 -1
    _Py_ALIGNED_DEF(4, struct _PyUnicodeObject_state) state; // 4 B 位域 + 4 B 对齐填充
} PyASCIIObject;                   // 合计: 40 B（PEP 623 前为 48 B）

typedef struct {
    PyASCIIObject _base;           // 40 B
    Py_ssize_t utf8_length;        // 8 B: 缓存 UTF-8 字节数（不含结尾 \0）
    char *utf8;                    // 8 B: 懒分配的 NUL 结尾 UTF-8 指针
} PyCompactUnicodeObject;          // 合计: 56 B（PEP 623 前为 72 B）

typedef struct {
    PyCompactUnicodeObject _base;  // 56 B
    union { void *any; Py_UCS1 *latin1; Py_UCS2 *ucs2; Py_UCS4 *ucs4; } data; // 8 B，仅用于子类
} PyUnicodeObject;                 // 合计: 64 B
```

按 `calc/02.py` 复算，仅 PEP 623 一项改动，每 1,000 万条短 ASCII 串即省 76.29 MiB，非 ASCII 串省 152.59 MiB[[15]](https://peps.python.org/pep-0623/)。老资料常见的「空串 49 B / 非 ASCII 头 72 B」已过时，Python 3.12–3.15.3 的准确基线是 40 B（空串 41 B）与 56 B。`PyUnicode_New(size, maxchar)` 在单次 `PyObject_Malloc` 中把头部、定宽数组与结尾 NUL 连续排布，构成四档紧凑形态[[8]](https://github.com/python/cpython/blob/v3.15.3/Objects/unicodeobject.c)：

| 紧凑形态 | 最大码位 `maxchar` | `state.kind` | LP64 头部 | 长度 $`n`$ 初始体积 | UTF-8 策略 |
|---|---|---|---|---|---|
| Compact ASCII | `U+0000 .. U+007F` | `1BYTE_KIND` (1) | 40 B | $`40 + (n + 1) \times 1`$ B | 数据区即 UTF-8，直接零拷贝复用 |
| Compact Latin-1 | `U+0080 .. U+00FF` | `1BYTE_KIND` (1) | 56 B | $`56 + (n + 1) \times 1`$ B | 初始 `utf8 = NULL`，按需懒分配 |
| Compact UCS-2（BMP） | `U+0100 .. U+FFFF` | `2BYTE_KIND` (2) | 56 B | $`56 + (n + 1) \times 2`$ B | 初始 `utf8 = NULL`，按需懒分配 |
| Compact UCS-4 | `U+10000 .. U+10FFFF` | `4BYTE_KIND` (4) | 56 B | $`56 + (n + 1) \times 4`$ B | 初始 `utf8 = NULL`，按需懒分配 |

实测中的有趣现象：256 个单字节 Latin-1 字符串（含 `"é"`）属于静态永生单例且在启动期即预填了 UTF-8 缓存（2 B + 1 B NUL），故 `sys.getsizeof("é")` 为 `56 + 2 + 3 = 61` B；而动态拼接的 `"é" + "é"` 未填 UTF-8 缓存，反而仅占 `56 + 3 = 59` B[[9]](https://github.com/python/cpython/blob/v3.15.3/InternalDocs/string_interning.md)。

### 3.2 单字符升级与 UTF-8 懒惰缓存：1 个 emoji 加一次 C API 放大 5 倍

PEP 393 用等宽数组保住 $`O(1)`$ 下标索引的副产品，是整条字符串的字节宽度由串内最大码位单方面决定：100 万字符纯 ASCII 串只要混入 1 个 4 B emoji（如 `U+1F680`），所有字符都被迫扩展为 `Py_UCS4`（4 倍内存）。

更隐蔽的第二重放大来自 C API 的 UTF-8 懒惰缓存。核查 `Objects/unicodeobject.c` 第 4150–4185 行与第 5785–5815 行：`PyUnicode_AsUTF8()` / `PyUnicode_AsUTF8AndSize()` 会进入临界区调用 `unicode_fill_utf8()`，单独分配一份 NUL 结尾 UTF-8 缓冲挂于 `compact->utf8`[[8]](https://github.com/python/cpython/blob/v3.15.3/Objects/unicodeobject.c)。需区分边界：纯 Python 的 `s.encode("utf-8")` 返回新 `bytes` 且不改写 `s` 的 `utf8` 槽（`"中" * 10` 调用前后 `sys.getsizeof()` 始终 78 B）；真正挂载并终身持有这份额外缓冲的是 C API `PyUnicode_AsUTF8AndSize()`（同一 `"中" * 10` 调用一次后立增 31 B 至 109 B）——而它正被 `json`、`sqlite3`、`os`、Protobuf/gRPC 及各类 C/Rust 扩展广泛调用。

![PEP 393 四种紧凑布局与 UTF-8 懒缓存放大效应](assets/02-int-float-str-bytes/fig-04.svg)

按 `calc/02.py` 复算 100 万字符（$`N = 10^6`$）长文本在四类字符分布与 UTF-8 缓存触发后的体积跃迁：

| 100 万字符长文本形态 | 初始 `sys.getsizeof()` | 触发 `PyUnicode_AsUTF8` 后 | 相对 ASCII 倍率 | 空间构成说明 |
|---|---|---|---|---|
| 纯 ASCII（`<= U+007F`） | 1,000,041 B（0.95 MiB） | 1,000,041 B（0.95 MiB） | 1.00x | 数据区直接充当 UTF-8，零冗余 |
| 999,999 ASCII + 1 个 Latin-1（`é`） | 1,000,057 B（0.95 MiB） | 2,000,059 B（1.91 MiB） | 2.00x | 失去共享，懒缓存整份另存 |
| 100 万纯中文（UCS-2） | 2,000,058 B（1.91 MiB） | 5,000,059 B（4.77 MiB） | 5.00x | 2 B/字 + 3 B/字 UTF-8 缓存（增 2.50x） |
| 999,999 ASCII + 1 个 emoji（UCS-4） | 4,000,060 B（3.81 MiB） | 5,000,064 B（4.77 MiB） | 5.00x | 1 个 emoji 拖累 4 倍 + 0.95 MiB 缓存 |

对长期常驻内存的中文或富文本缓存，直接存储 UTF-8 `bytes`（100 万中文 2.86 MiB、含 1 个 emoji 的 100 万 ASCII 仅 0.95 MiB）不仅大幅低于触发过 `PyUnicode_AsUTF8` 的 `str`（4.77 MiB），还彻底免疫单字符触发 4 倍跳变。

### 3.3 驻留四态状态机与编译期规则：GIL 可回收 vs Free-Threading 强制永生

CPython 的属性查找与字典探查高度依赖字符串键比较。驻留（Interning）保证同解释器内等值字符串指向同一地址，从而将 `a == b` 短路为单次指针相等判断[[9]](https://github.com/python/cpython/blob/v3.15.3/InternalDocs/string_interning.md)。CPython 3.15.3 用 `state.interned` 的四个离散状态管理驻留生命周期[[7]](https://github.com/python/cpython/blob/v3.15.3/Include/cpython/unicodeobject.h)[[8]](https://github.com/python/cpython/blob/v3.15.3/Objects/unicodeobject.c)[[9]](https://github.com/python/cpython/blob/v3.15.3/InternalDocs/string_interning.md)：

- **`SSTATE_NOT_INTERNED`（0）**：普通堆串，计数归零即回收。
- **`SSTATE_INTERNED_MORTAL`（1）**：经 `_PyUnicode_InternMortal`（即 `sys.intern()`）加入每解释器字典 `PyInterpreterState.cached_objects.interned_strings`（键值指向同一对象）；表的两处引用刻意不计入 `ob_refcnt`，外部引用归零时 `unicode_dealloc()` 同步摘表释放。
- **`SSTATE_INTERNED_IMMORTAL`（2）**：经 `_PyUnicode_InternImmortal` 调用 `_Py_SetImmortal()` 晋升为动态永生驻留对象，运行期不改计数、不回收，直至解释器关闭清理。
- **`SSTATE_INTERNED_IMMORTAL_STATIC`（3）**：启动期经 `_PyUnicode_InternStatic` 注册进跨解释器全局表 `_PyRuntime.cached_objects.interned_strings` 的编译期静态单例（空串、256 个单字节 Latin-1 串与 `_Py_ID` / `_Py_STR` 内部标识符），跨线程与子解释器无锁共享。

![字符串驻留四态流转决定对象能否被引用计数回收](assets/02-int-float-str-bytes/fig-05.svg)

工程上真正的分水岭在于编译期自动驻留规则与无 GIL 回收语义的分化。直读 `Objects/codeobject.c` 第 117–137 行[[10]](https://github.com/python/cpython/blob/v3.15.3/Objects/codeobject.c)：

```c
// Objects/codeobject.c (CPython 3.15.3)
static int
should_intern_string(PyObject *o)
{
#ifdef Py_GIL_DISABLED
    return 1; // Free-Threaded 构建驻留并永生化全部字符串常量
#else
    if (!PyUnicode_IS_ASCII(o)) return 0;
    const unsigned char *s = PyUnicode_1BYTE_DATA(o);
    const unsigned char *e = s + PyUnicode_GET_LENGTH(o);
    for (; s != e; s++) {
        if (!Py_ISALNUM(*s) && *s != '_') return 0; // 标准构建仅匹配 [a-zA-Z0-9_]
    }
    return 1;
#endif
}
```

配合 `Objects/unicodeobject.c` 中 `intern_common()` 在 `Py_GIL_DISABLED` 下无条件执行 `immortalize = 1` 的逻辑[[8]](https://github.com/python/cpython/blob/v3.15.3/Objects/unicodeobject.c)，两条边界清晰可见：在标准 GIL 构建中，`co_names` 等标识符永生驻留，`co_consts` 仅自动驻留 `[a-zA-Z0-9_]` 纯 ASCII 字面量（含空格、连字符、中文不自动驻留），`sys.intern()` 仍可随外部引用归零回收；而在 `python3.15t` 无 GIL 构建中，所有 `sys.intern()` 与代码对象字符串常量一律强制永生，将高基数用户输入送入 `sys.intern()` 或动态 `compile()`/`exec()` 海量字面量规则脚本都会直接造成不可回收内存泄漏。

### 3.4 `str +=` 原地扩容的 5 条严苛前提与退化陷阱

CPython 的 `PyUnicode_Append()` 确实存在原地 `realloc` 路径，但核查 `Objects/unicodeobject.c` 第 1748–1766 行与第 11447–11475 行可见，它受制于 5 条严苛前提[[8]](https://github.com/python/cpython/blob/v3.15.3/Objects/unicodeobject.c)：

1. 精确 `str` 类型（`PyUnicode_CheckExact`）；
2. 唯一引用（`_PyObject_IsUniquelyReferenced`，无 GIL 下还要求同创建线程）；
3. 尚未算过哈希（`PyUnicode_HASH(left) == -1`）；
4. 未处于驻留态（`!PyUnicode_CHECK_INTERNED(left)`）；
5. 编码宽度不升档（`PyUnicode_KIND(right) <= PyUnicode_KIND(left)`），且禁止从 `Compact ASCII` 原地升为 `Compact Latin-1`（头部由 40 B 变 56 B，原有数据仍需整体搬移）。

只要把半成品顺手存进调试列表（引用计数变 2）、查过一次字典（写入哈希）、跨线程传递，或纯 ASCII 串中途拼入一个中文字符，原地扩容便立刻静默退化为 $`O(n^2)`$ 重分配拷贝。多段大文本构造一律使用 `list.append()` 加单次 `"".join(parts)`——其内部先单遍扫描总长度与最大 `maxchar`，再一次分配精确大小的 `PyUnicode_New` 缓冲区，杜绝退化。

---

## 第 4 章 · `bytes`、`bytearray` 与 `memoryview`：从二次拷贝到 Python 3.15 零拷贝交接

### 4.1 `PyBytesObject` 33 B 基础头、256 单字节单例与循环切片 12.50 GiB 搬运放大

核查 `Include/cpython/bytesobject.h` 与 `Include/internal/pycore_bytesobject.h`，`PyBytesObject` 由 `PyObject_VAR_HEAD`（24 B）、已软弃用的缓存哈希 `ob_shash`（8 B）与柔性载荷 `ob_sval[1]` 组成，基础宏 `_PyBytesObject_SIZE = offsetof(PyBytesObject, ob_sval) + 1 = 33` B（刻意避开 `sizeof(PyBytesObject) = 40` B 末尾 7 B 填充），长度 $`n`$ 的 `bytes` 精确分配 `33 + n` B[[11]](https://github.com/python/cpython/blob/v3.15.3/Objects/bytesobject.c)。同时 `_PyRuntime.static_objects.singletons` 静态预分配了空字节串 `bytes_empty` 与全部 256 个单字节永生单例 `bytes_characters[256]`[[4]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_runtime_structs.h)。

线上最常见的二进制性能陷阱写在 `Objects/bytesobject.c` 的 `bytes_subscript()` 中[[11]](https://github.com/python/cpython/blob/v3.15.3/Objects/bytesobject.c)：仅当切片覆盖完整原对象且步长为 1 时才零拷贝返回 `Py_NewRef(self)`；任何非全量连续子切片一律调用 `PyBytes_FromStringAndSize()` 重新申请堆内存并全量 `memcpy`。在网络帧解析中若写出如下循环：

```python
# 反模式：每轮 buf = buf[4096:] 对全部剩余字节重新分配与 memcpy
while buf:
    chunk = buf[:4096]
    consume(chunk)
    buf = buf[4096:]
```

设帧长 $`N`$、消费块长 $`B`$、步数 $`K = N / B`$，循环内仅更新剩余缓冲与提取块产生的总搬运量为：

$$
C_{\text{rem}} = \sum_{i=1}^{K-1} (N - iB) = N \cdot \frac{K - 1}{2}, \qquad C_{\text{total}} = N \cdot \frac{K + 1}{2}
$$

按 `calc/02.py` 复算：10 MiB（10,485,760 B）帧按 4 KiB 步进 2,560 轮，仅剩余切片即搬运 12.50 GiB（1,279.5 倍放大；含 `chunk` 切片总倍率 1,280.5 倍）。每秒吞入 10 帧就会在单进程制造 125.0 GiB/s 的无效内存带宽消耗，把 CPU 锁死在 `memcpy` 上。

### 4.2 `memoryview` 与 `_PyManagedBufferObject`：零拷贝切片与 `ob_exports` 锁定守卫

PEP 3118 缓冲区协议与 `memoryview` 彻底切断了上述拷贝放大[[13]](https://github.com/python/cpython/blob/v3.15.3/Objects/memoryobject.c)[[18]](https://peps.python.org/pep-3118/)。其内部由 `_PyManagedBufferObject`（持有向底层导出者申请的唯一 `Py_buffer master` 与导出计数 `exports`）和 `PyMemoryViewObject`（LP64 一维视图占 184 B，持有指向共享 `mbuf` 的指针与私有偏移快照 `Py_buffer view`）两层构成。执行 `mv = memoryview(buf)` 并以 `mv[off : off + 4096]` 切片时，`memory_subscript()` 调用 `mbuf_add_view()` 与 `init_slice()`，仅分配 184 B 视图对象并前移 `view.buf` 指针：同一 10 MiB 帧 2,560 轮解析，数据拷贝量从 12.50 GiB 直降至 0 B，累计元对象分配总额仅 460.0 KiB（0.45 MiB，常驻 184 B）。

![bytes 切片循环复制 12.5 GiB，memoryview 零拷贝直达](assets/02-int-float-str-bytes/fig-06.svg)

开源生态实测也直接印证了这一收益：2025 年 11–12 月，`urllib3`（`#3710` / PR `#3711`）排查出下载 gzip 压缩且非分块响应（`decode_content=True`）时耗时比整包读取慢约 9 倍；`line_profiler` 将瓶颈定位到 `BytesQueueBuffer.get()` 对内部大缓冲重复执行 `bytes` 切片，改用 `memoryview` 后立即消除该退化[[28]](https://github.com/urllib3/urllib3/pull/3711)。

使用 `memoryview` 包裹可变 `bytearray` 时有一条硬边界：`bytearray_getbuffer_lock_held()` 会递增 `self->ob_exports`；只要 `ob_exports > 0`，`Objects/bytearrayobject.c` 的 `_canresize()` 会拒绝一切可能变更底层地址的操作（`append`、`extend`、`resize`、`clear`、`take_bytes`），抛出 `BufferError: Existing exports of data: object cannot be re-sized`[[12]](https://github.com/python/cpython/blob/v3.15.3/Objects/bytearrayobject.c)。因此对 `bytearray` 导出视图始终采用 `with memoryview(ba) as mv:`，在离开上下文瞬间确定性调用 `mbuf_release()` 归零 `ob_exports`。

### 4.3 Python 3.15 零拷贝突破：`bytearray.take_bytes()` 与 PEP 782 `PyBytesWriter`

在 Python 3.14 及更早版本，即便收包全程用预分配 `bytearray` 配合 `recv_into()` 零拷贝写入，最后对外返回不可变 `bytes` 仍需调用 `bytes(ba)`——把 10 MiB 数据完整 `memcpy` 一遍，令峰值内存瞬间翻倍至 20.0 MiB。另据 `Objects/bytearrayobject.c`，`bytearray` 自身在温和扩容（`size <= alloc * 1.125`）时按 `size + (size >> 3) + (size < 9 ? 3 : 6)` 过分配，缩至不足一半（`size < alloc / 2`）时缩容回精确长度[[12]](https://github.com/python/cpython/blob/v3.15.3/Objects/bytearrayobject.c)。

Python 3.15 以两项互补特性补齐了从可变缓冲到不可变 `bytes` 的零拷贝闭环：

1. **`bytearray.take_bytes(n=None)`（`gh-139871`）**：Python 3.15 重构 `PyByteArrayObject`（LP64 头部由 56 B 扩至 64 B），使其直接独占持有底层 `PyObject *ob_bytes_object`（空时指向永生空 `bytes`）[[12]](https://github.com/python/cpython/blob/v3.15.3/Objects/bytearrayobject.c)[[20]](https://docs.python.org/3/whatsnew/3.15.html)[[24]](https://github.com/python/cpython/issues/139871)。执行 `ba.take_bytes()`（或取走字节数 `to_take >= remaining_length`）时，先经 `_canresize()` 确认 `ob_exports == 0`，随后直接将 `ob_bytes_object` 所有权零拷贝交出为返回值并重置 `ba`；若仅从头部取走小段帧头（`to_take < remaining_length`），则只拷小段并后移 `ob_start` 实现 $`O(1)`$ 头部消费。10 MiB `bytearray` 转 `bytes` 峰值内存由 20.0 MiB 减半至 10.0 MiB、拷贝归零；CPython 3.15 将其接入 `asyncio.streams`（`gh-141863`），使 `asyncio_tcp` 基准提速超 10%[[24]](https://github.com/python/cpython/issues/139871)。
2. **PEP 782 `PyBytesWriter` C API**：Victor Stinner 主导的 PEP 782 在 Python 3.15 提供公开且带过分配策略的 `PyBytesWriter` 接口族（`Create` / `GetData` / `WriteBytes` / `Grow` / `Finish` / `Discard`），并软弃用破坏不可变约定的私有 `_PyBytes_Resize()` 与 `PyBytes_FromStringAndSize(NULL, size)`，让 C 扩展层也能在严守不可变语义下实现单次收口分配[[17]](https://peps.python.org/pep-0782/)[[20]](https://docs.python.org/3/whatsnew/3.15.html)。

![Python 3.15 用底层共享对象串起字节零拷贝交接](assets/02-int-float-str-bytes/fig-07.svg)

### 4.4 四类对象的工程选型决策树与跨语言参照

![数值、文本与字节选型先判规模、可变性与编码宽度](assets/02-int-float-str-bytes/fig-08.svg)

落地该决策树的四条准则：

1. **超 10 万同构 `int` / `float` → 改用 `array.array` / NumPy / Arrow**：单元素从 32–48 B 压回 8 B（省 75%–83% 内存）并恢复缓存行预取。
2. **大块二进制读切片 → `memoryview`；可变收包转 `bytes` → 3.15 `bytearray.take_bytes()`**：把 1,280 倍写放大压至 0 B，配合 `with` 释放视图防 `BufferError`。
3. **长文本多段拼接 → `list` + `"".join()`；高频缓存隔离 4 B 字符并留意 UTF-8 缓存**：阻断单字符 4 倍升档与双份缓冲留存。
4. **守住边界输入与驻留基数**：公网接口保持 4,300 位十进制限流；不对高基数用户输入调用 `sys.intern()`。

横向对照 [Go 源码长卷](https://zyaochen.github.io/go-source-scroll/) 与 [Rust 源码长卷](https://zyaochen.github.io/rust-source-scroll/)：Go 的 `string` 与 `[]byte` 天生共享底层数组实现零拷贝切片，代价是切出 10 B 子串若不 `strings.Clone` 会把 10 MiB 原数组钉死在堆上；Rust 靠定宽原生类型、UTF-8 切片与借用检查在编译期同时消除装箱税与悬垂借用；CPython 为守住动态类型、任意精度 `int` 与 $`O(1)`$ 码位索引付出装箱与切片成本，再以小整数扩池、空闲链表、PEP 393/623、`memoryview` 与 3.15 `take_bytes()` 在高频路径把代价逐层压平。

---

## 第 5 章 · 典型故障与公开事故：大整数 DoS、永生驻留泄漏与不可变字节 OOM

![三起公开事故与百万事件算例的根因与治理对照](assets/02-int-float-str-bytes/fig-09.svg)

### 5.1 【公开事故】CPython `CVE-2020-10735`：大整数十进制转换二次复杂度 DoS 与 4,300 位安全护栏（2020–2022）

- **时间与组织**：2020 年初起由多位研究者上报 Python Security Response Team；2022 年 8 月 8 日由 Gregory P. Smith（Google / CPython 核心开发者）在 `python/cpython#95778` 公开追踪，2022 年 9 月随 Python 3.11.0rc2 及 3.10.7、3.9.14、3.8.14、3.7.14 全线发布修复，登记为 NVD `CVE-2020-10735`[[25]](https://github.com/python/cpython/issues/95778)[[26]](https://nvd.nist.gov/vuln/detail/CVE-2020-10735)。
- **线上风险与现象**：CPython `int` 内部采用 30 位二进制存储，与十进制互转（`int()`、`str()`、`json`、`xmlrpc`、HTTP 字段与日志）长期使用 $`O(n^2)`$ 算法[[25]](https://github.com/python/cpython/issues/95778)。攻击者发送数十万至百万位纯数字载荷，或借线性时间的十六进制 YAML 字段注入超大整数再触发十进制日志格式化，就能以极低带宽令工作进程单核阻塞数秒至数分钟[[26]](https://nvd.nist.gov/vuln/detail/CVE-2020-10735)。
- **修复与演进**：全线安全版本默认启用 `_PY_LONG_DEFAULT_MAX_STR_DIGITS = 4300`（约 14,284 位二进制，现代云主机单次转换仅 125–311 µs，同时兼顾当时存量 NumPy 测试套件 `numpy#22098` 通过），并开放 `sys.set_int_max_str_digits()`、`-X int_max_str_digits` 与 `PYTHONINTMAXSTRDIGITS`（最小下限 640 位）[[3]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_long.h)[[21]](https://docs.python.org/3/library/stdtypes.html)。尽管微版本抛出 `ValueError` 一度促使部分金融与编码库紧急适配，随后 Python 3.12 补充了 `Lib/_pylong.py` 分治算法加速合法超长数场景，4,300 位默认安全护栏延续至 CPython 3.15.3[[2]](https://github.com/python/cpython/blob/v3.15.3/Objects/longobject.c)。

### 5.2 【公开事故】CPython 3.12 永生驻留字符串关闭期泄漏：子解释器持续涨内存与 LeakSanitizer 86,609 B 告警（2023–2025）

- **时间与组织**：2023 年 10 月 5 日社区开立 `python/cpython#110411`（子解释器创建销毁持续泄漏），2023 年 12 月 15 日开立 `python/cpython#113190`（Python 3.12.1 触发 LLVM LeakSanitizer 报错）；PEP 683 共同作者 Eddie Elizondo 通过 PR `#113601` 于 2024 年 8 月合入 `main`（Python 3.14）修复，维护者随后评估决定不回移植至 3.13/3.12（自动生成的回移植 PR `#130581` 与 `#130582` 均未合入关闭），两起 issue 分别于 2025 年 2 月与 10 月收口关闭[[29]](https://github.com/python/cpython/issues/110411)[[30]](https://github.com/python/cpython/issues/113190)。
- **现象**：最简命令 `PYTHONMALLOC=malloc python -c 'print("Hello")'` 在 LeakSanitizer 下，Python 3.10/3.11 报零泄漏，升级至 3.12.1 即报 `SUMMARY: AddressSanitizer: 86609 byte(s) leaked in 1677 allocation(s)`，直接阻断嵌入式 Python 与 C 扩展团队的 CI 内存检查[[30]](https://github.com/python/cpython/issues/113190)；循环创建销毁子解释器的进程则按周期持续上涨 RSS[[29]](https://github.com/python/cpython/issues/110411)。
- **根因与启示**：Python 3.12 落地 PEP 683 时将大量驻留字符串标为 `SSTATE_INTERNED_IMMORTAL`，但因初版尚不能确保 `Py_Finalize()` 后所有分配器状态完全干净，非调试发布构建在关闭路径直接跳过了永生驻留串回收[[16]](https://peps.python.org/pep-0683/)[[30]](https://github.com/python/cpython/issues/113190)。PR `#113601` 在补齐关闭期保证后重新启用清理。这起事故明确划出了永生机制边界：永生换来运行期零引用计数争用，却把回收推迟到解释器退出；在 `python3.15t` 中所有 `sys.intern()` 自动永生，若在业务路径误用，内存不会随请求结束回落。

### 5.3 【公开事故】Starlette `CVE-2024-47874`：无界 multipart 字段以不可变 `bytes` 缓冲触发内存耗尽 DoS（2024 年 10 月）

- **时间与组织**：2024 年 10 月 15 日由 Starlette（FastAPI 底层 ASGI 框架）团队发布高危安全通告 `GHSA-f96h-pmfr-66vw`（`CVE-2024-47874`），影响 `< 0.40.0`，在 0.40.0 修复[[27]](https://github.com/encode/starlette/security/advisories/GHSA-f96h-pmfr-66vw)。
- **线上现象**：任何通过 `await request.form()` 接收表单的 Starlette / FastAPI 服务，面对少量并发 `curl -F 'big=</dev/urandom'`（不含 `filename` 属性的大体积文本表单字段），即使前端反向代理设了常规请求大小限制，仍会因高频分配与复制显著拖慢进程、诱发系统 swap 直至触发内核 OOM Killer 击杀[[27]](https://github.com/encode/starlette/security/advisories/GHSA-f96h-pmfr-66vw)。
- **根因与修复**：Starlette 将无 `filename` 的分片视作文本表单字段，并在流式读取时无上限地累积到不可变 `bytes` 缓冲中；每次追加分片都重新 `malloc` 并把历史全部字节 `memcpy` 一遍。0.40.0 版本改用可变 `bytearray` 并强制施加字段大小上限根治漏洞[[27]](https://github.com/encode/starlette/security/advisories/GHSA-f96h-pmfr-66vw)；升级至 Python 3.15 后，同类解析器还可配合 `bytearray.take_bytes()` 消除交付不可变 `bytes` 时的最后一次拷贝[[12]](https://github.com/python/cpython/blob/v3.15.3/Objects/bytearrayobject.c)。

### 5.4 【示意】100 万条多语言事件缓存与 10 MiB 帧解析的综合内存与拷贝治理

以下为按机制构造的示意场景，数字为算例（全部由 `calc/02.py` 纯标准库复算产出），不对应任何真实公司。

某风控事件聚合服务在 64 位 Python 3.15 进程内常驻 1,000,000 条热点事件，每条采用紧凑槽位（4 个指针 = 32 B）存 1 个 64 位雪花整数 `event_id`（36 B）、2 个 `float` 风险分（48 B）与 1 条 120 字符摘要；同时每秒接收 10 个 10 MiB 批量二进制帧并按 4 KiB 切分解包。一次迭代在纯 ASCII 摘要末尾追加 1 个状态 emoji，下游 C 扩展 JSON 编码器又对其调用了 `PyUnicode_AsUTF8`：

| 演进形态（`calc/02.py` 复算） | 单条事件内存 | 100 万条常驻内存 | 相对 ASCII 基线 | 10 帧/秒解析拷贝速率 |
|---|---|---|---|---|
| 形态 A：纯 ASCII 摘要 + `bytes` 切片 | 277 B（32 + 36 + 48 + 161） | 264.17 MiB | 1.00x | 125.0 GiB/s（循环 `buf[4096:]`） |
| 形态 B：末尾混入 1 个 emoji（UCS-4） | 656 B（摘要 161 → 540 B） | 625.61 MiB | 2.37x | 125.0 GiB/s |
| 形态 C：形态 B + C 扩展触发 UTF-8 缓存 | 780 B（摘要再 +124 B → 664 B） | 743.87 MiB | 2.82x | 125.0 GiB/s |
| 形态 D：24 B 数值数组 + 剥离 emoji + `memoryview` | 193 B（24 + 8 + 161） | 184.06 MiB | 0.70x（较形态 C 省 75.3%） | 0 B/s（元对象仅 460.0 KiB/帧） |

仅 1 个 4 B 表情符号叠加一次 `PyUnicode_AsUTF8` 调用，就令百万条缓存从 264.17 MiB 增至 743.87 MiB（2.82 倍）；将 3 个装箱数值迁入 24 B 定宽紧凑数组、状态图标抽离为枚举守住 `Compact ASCII`、切片切至 `memoryview` 后，常驻堆内存降至 184.06 MiB（较形态 C 节省 75.3%），同时彻底归零每秒 125.0 GiB 的无效 `memcpy`。

---

## 第 6 章 · Runbook：标量内存审计、驻留防泄漏与零拷贝字节检查

- [ ] **核对大整数十进制转换安全上限**：执行 `python3 -c "import sys; print(sys.get_int_max_str_digits(), sys.int_info)"`[[21]](https://docs.python.org/3/library/stdtypes.html)；公网接口保持默认 4,300 位（不设 `PYTHONINTMAXSTRDIGITS=0`），合法大数链路按实际最大位数加 20% 设明确上限并在反序列化入口前置校验长度。
- [ ] **排查升级 Python 3.15 的 `is` 整数恒等误用**：运行 `grep -rnE '\bis\s+-?[0-9]+\b|\bis\s+not\s+-?[0-9]+\b' src/` 或启用 `ruff` 规则 `F632`；3.15 扩池至 `[-5, 1024]` 会改变 `[257, 1024]` 区间 `is` 真值[[23]](https://github.com/python/cpython/issues/133059)，整数比较一律改用 `==` / `!=`。
- [ ] **审计大集合装箱数值开销**：用 `tracemalloc` 定位单类列表或元组中超 100,000 个 `int` / `float` 的常驻容器；当单表 `list[float]` 超 30 MiB（约 100 万元素）或迁入 `python3.15t`（每元素 48 B）时，替换为 `array.array('d')` / `array('q')` 或 NumPy 连续数组，目标压降 75% 以上内存。
- [ ] **拦截字典键与缓存中混入 `NaN`**：对参与 `dict` / `set` 索引的浮点字段，入键前统一以 `math.isnan(x)` 归并为固定哨兵（如 `None`），避免因 `NaN != NaN` 引发缓存 0% 命中率与键数量无界增长。
- [ ] **抽检热缓存字符串的 PEP 393 宽度跃迁**：对单条超 4 KiB 或总量超 100,000 条的常驻 `str`，抽样计算 `sys.getsizeof(s) / max(len(s), 1)`；若英文主体串均摊超 3.5 B/字符，剥离引入非 BMP 字符（如 emoji）的字段为独立枚举，消除 4 倍膨胀。
- [ ] **核验 C 扩展触发的 `PyUnicode_AsUTF8` 懒缓存留存**：对常驻非 ASCII 大文本（如中文模板），在流经 `json`、`sqlite3`、Protobuf 或 C 扩展前后对比 `sys.getsizeof(s)`[[8]](https://github.com/python/cpython/blob/v3.15.3/Objects/unicodeobject.c)；若体积增长 100%–150%，优先以 UTF-8 `bytes` 存储长文本、仅在输出瞬间解码。
- [ ] **治理高基数与 Free-Threading 路径的 `sys.intern()` 风险**：检索全仓 `sys.intern(` 调用点并配合 `sys._is_interned()` 统计唯一键基数；仅限明确少于 50,000 键的有限枚举使用，不对请求 ID、URL 或用户输入调用，在 `python3.15t` 中将其列为发版阻断项[[8]](https://github.com/python/cpython/blob/v3.15.3/Objects/unicodeobject.c)[[9]](https://github.com/python/cpython/blob/v3.15.3/InternalDocs/string_interning.md)。
- [ ] **压测动态 `compile()` / `exec()` 在无 GIL 构建下的常量增长**：对含动态模板编译的服务，迁往 `python3.15t` 前压测 10,000 次不同表达式编译的 RSS 曲线；因 `Py_GIL_DISABLED` 永生化全部代码字符串常量[[10]](https://github.com/python/cpython/blob/v3.15.3/Objects/codeobject.c)，将可变参数抽离字面量改走入参并设严格 LRU 上限。
- [ ] **清理循环内 `str +=` 与 `bytes +=` 退化热点**：扫描 `for` / `while` 循环体中对 `str` / `bytes` 执行 `+=` 与 `buf = buf[n:]` 的路径；单载荷超 64 KiB 或循环超 256 次时，文本改用 `list.append()` 加 `"".join()`，二进制流改用 `bytearray` / `io.BytesIO` 并设容量上限，防范 Starlette `CVE-2024-47874` 同类 OOM[[27]](https://github.com/encode/starlette/security/advisories/GHSA-f96h-pmfr-66vw)。
- [ ] **大帧二进制解析切换 `memoryview` 并配 `with` 释放**：超 64 KiB 帧分片改用 `with memoryview(buf) as mv:` 偏移切片，核对 `tracemalloc` 累计分配降幅超 95%；避免未释放视图泄漏到对象属性导致 `bytearray` 扩容报 `BufferError`[[12]](https://github.com/python/cpython/blob/v3.15.3/Objects/bytearrayobject.c)[[13]](https://github.com/python/cpython/blob/v3.15.3/Objects/memoryobject.c)。
- [ ] **Python 3.15 可变缓冲交付升级 `bytearray.take_bytes()`**：在 3.15+ 检索 `bytes(buf); buf.clear()` 与 `return bytes(buf)` 模式，替换为 `buf.take_bytes()` 消除最后一次全量拷贝与双倍峰值[[12]](https://github.com/python/cpython/blob/v3.15.3/Objects/bytearrayobject.c)[[20]](https://docs.python.org/3/whatsnew/3.15.html)；单测覆盖先释放 `memoryview` 再 `take_bytes()` 的顺序。
- [ ] **自研 C 扩展清理 `_PyBytes_Resize` 并纳入 ASAN 退出回归**：检索 `_PyBytes_Resize` 与 `PyBytes_FromStringAndSize(NULL`，面向 3.15+ 迁往 PEP 782 公开 `PyBytesWriter`[[17]](https://peps.python.org/pep-0782/)；CI 启用 `PYTHONMALLOC=malloc` 配合 AddressSanitizer 跑退出回归，拦截类似 `cpython#113190` 的关闭期泄漏[[30]](https://github.com/python/cpython/issues/113190)。

---

## 延伸阅读

- **本书相邻篇目**：
  - [PY-01｜对象与容器｜PyObject、PyTypeObject、属性查找与描述符协议](./01-pyobject-type-descriptor.md) — 详解 `PyObject_HEAD` 16 B / 32 B 头部布局、类型对象与描述符查找链路。
  - [PY-03｜对象与容器｜list、tuple、deque 的扩容、Timsort 与对象数组代价](./03-list-tuple-deque.md) — 深入对象指针数组的扩容因子、缓存局部性与连续内存对比。
  - [PY-04｜对象与容器｜dict、set 与 frozendict：紧凑哈希、键共享与插入保序](./04-dict-set-frozendict.md) — 解析 `str` 驻留指针比较与缓存哈希如何加速字典探查。
  - [PY-13｜并发与并行｜GIL 演化、PEP 703 Free-Threading 与子解释器](./13-gil-free-threading-subinterp.md) — 详述 `Py_GIL_DISABLED` 32 B 对象头与 `memoryview` 跨子解释器零拷贝共享。
  - [PY-16｜内存与回收｜引用计数、永生对象、弱引用与析构陷阱](./16-refcount-immortal-weakref.md) — 拆解 PEP 683 永生对象如何保护静态小整数与驻留串免受写时复制风暴。
  - [PY-18｜内存与回收｜内存分配器：pymalloc 三层池、mimalloc 切换与 RSS 留存](./18-pymalloc-mimalloc-arenas.md) — 追踪 28 B `int`、24 B `float` 与短 `str` 如何落入 pymalloc 尺寸分级池。
  - [PY-20｜生态、扩展与诊断｜C API、Stable ABI（abi3 / abi3t）、Buffer 协议与 Rust/C++ 扩展](./20-c-api-abi3-pyo3-extensions.md) — 深入 PEP 3118 `Py_buffer` 与 PEP 782 在 C/Rust 扩展中的零拷贝互操作。
- **兄弟系列在线对照**：
  - [SRE-Runtime · 03 Python 与 Node.js/V8 内存运维](https://zyaochen.github.io/sre-runtime/03-python-node-memory-gc/) — 从线上容器 OOM 与 RSS 治理视角对照 CPython 对象内存开销。
  - [Go 源码长卷](https://zyaochen.github.io/go-source-scroll/) — 对照 Go 原生定宽整型、UTF-8 `string` 切片共享与子串钉死原缓冲问题。
  - [Rust 源码长卷](https://zyaochen.github.io/rust-source-scroll/) — 对照 Rust 零装箱标量、`&str` 借用切片与编译期所有权内存安全边界。

## 参考文献

[1] CPython Core Developers. CPython 3.15.3 `Include/cpython/longintrepr.h` (2026) [https://github.com/python/cpython/blob/v3.15.3/Include/cpython/longintrepr.h](https://github.com/python/cpython/blob/v3.15.3/Include/cpython/longintrepr.h)

[2] CPython Core Developers. CPython 3.15.3 `Objects/longobject.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Objects/longobject.c](https://github.com/python/cpython/blob/v3.15.3/Objects/longobject.c)

[3] CPython Core Developers. CPython 3.15.3 `Include/internal/pycore_long.h` (2026) [https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_long.h](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_long.h)

[4] CPython Core Developers. CPython 3.15.3 `Include/internal/pycore_runtime_structs.h` (2026) [https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_runtime_structs.h](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_runtime_structs.h)

[5] CPython Core Developers. CPython 3.15.3 `Objects/floatobject.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Objects/floatobject.c](https://github.com/python/cpython/blob/v3.15.3/Objects/floatobject.c)

[6] CPython Core Developers. CPython 3.15.3 `Include/internal/pycore_freelist_state.h` (2026) [https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_freelist_state.h](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_freelist_state.h)

[7] CPython Core Developers. CPython 3.15.3 `Include/cpython/unicodeobject.h` (2026) [https://github.com/python/cpython/blob/v3.15.3/Include/cpython/unicodeobject.h](https://github.com/python/cpython/blob/v3.15.3/Include/cpython/unicodeobject.h)

[8] CPython Core Developers. CPython 3.15.3 `Objects/unicodeobject.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Objects/unicodeobject.c](https://github.com/python/cpython/blob/v3.15.3/Objects/unicodeobject.c)

[9] CPython Core Developers. CPython 3.15.3 `InternalDocs/string_interning.md` (2026) [https://github.com/python/cpython/blob/v3.15.3/InternalDocs/string_interning.md](https://github.com/python/cpython/blob/v3.15.3/InternalDocs/string_interning.md)

[10] CPython Core Developers. CPython 3.15.3 `Objects/codeobject.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Objects/codeobject.c](https://github.com/python/cpython/blob/v3.15.3/Objects/codeobject.c)

[11] CPython Core Developers. CPython 3.15.3 `Objects/bytesobject.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Objects/bytesobject.c](https://github.com/python/cpython/blob/v3.15.3/Objects/bytesobject.c)

[12] CPython Core Developers. CPython 3.15.3 `Objects/bytearrayobject.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Objects/bytearrayobject.c](https://github.com/python/cpython/blob/v3.15.3/Objects/bytearrayobject.c)

[13] CPython Core Developers. CPython 3.15.3 `Objects/memoryobject.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Objects/memoryobject.c](https://github.com/python/cpython/blob/v3.15.3/Objects/memoryobject.c)

[14] Martin von Löwis. PEP 393 – Flexible String Representation (2010) [https://peps.python.org/pep-0393/](https://peps.python.org/pep-0393/)

[15] Inada Naoki. PEP 623 – Remove `wstr` from Unicode (2020) [https://peps.python.org/pep-0623/](https://peps.python.org/pep-0623/)

[16] Eric Snow, Eddie Elizondo. PEP 683 – Immortal Objects, Using a Fixed Refcount (2022) [https://peps.python.org/pep-0683/](https://peps.python.org/pep-0683/)

[17] Victor Stinner. PEP 782 – Add `PyBytesWriter` C API (2025) [https://peps.python.org/pep-0782/](https://peps.python.org/pep-0782/)

[18] Travis Oliphant, Carl Banks. PEP 3118 – Revising the buffer protocol (2006) [https://peps.python.org/pep-3118/](https://peps.python.org/pep-3118/)

[19] Python Documentation. What's New In Python 3.12: PEP 623 & `PyLongObject` Internals (2023) [https://docs.python.org/3/whatsnew/3.12.html](https://docs.python.org/3/whatsnew/3.12.html)

[20] Python Documentation. What's New In Python 3.15: `bytearray.take_bytes()` & PEP 782 `PyBytesWriter` (2026) [https://docs.python.org/3/whatsnew/3.15.html](https://docs.python.org/3/whatsnew/3.15.html)

[21] Python Documentation. Built-in Types: Integer String Conversion Limit, `bytes`, `bytearray` & `memoryview` (2026) [https://docs.python.org/3/library/stdtypes.html](https://docs.python.org/3/library/stdtypes.html)

[22] Python Documentation. Integer Objects C API (Python 3.15.3) (2026) [https://docs.python.org/3/c-api/long.html](https://docs.python.org/3/c-api/long.html)

[23] CPython Contributors. Issue #133059: Increase `_PY_NSMALLPOSINTS` size (2025) [https://github.com/python/cpython/issues/133059](https://github.com/python/cpython/issues/133059)

[24] Cody Maloney & CPython Contributors. Issue #139871: Add `.take_bytes([n])` a zero-copy path from `bytearray` to `bytes` (2025) [https://github.com/python/cpython/issues/139871](https://github.com/python/cpython/issues/139871)

[25] Gregory P. Smith (CPython). Issue #95778: CVE-2020-10735 Prevent DoS by large `int<->str` conversions (2022) [https://github.com/python/cpython/issues/95778](https://github.com/python/cpython/issues/95778)

[26] National Vulnerability Database (NIST). CVE-2020-10735 Detail (2022) [https://nvd.nist.gov/vuln/detail/CVE-2020-10735](https://nvd.nist.gov/vuln/detail/CVE-2020-10735)

[27] Starlette Maintainers (Encode / Kludex). Security Advisory GHSA-f96h-pmfr-66vw / CVE-2024-47874: Denial of service (DoS) via `multipart/form-data` (2024) [https://github.com/encode/starlette/security/advisories/GHSA-f96h-pmfr-66vw](https://github.com/encode/starlette/security/advisories/GHSA-f96h-pmfr-66vw)

[28] urllib3 Contributors. Pull Request #3711: Improve speed of `BytesQueueBuffer.get()` by using `memoryview` (2025) [https://github.com/urllib3/urllib3/pull/3711](https://github.com/urllib3/urllib3/pull/3711)

[29] CPython Contributors. Issue #110411: Sub-interpreters significant memory leak on shutdown (2023–2025) [https://github.com/python/cpython/issues/110411](https://github.com/python/cpython/issues/110411)

[30] CPython Contributors. Issue #113190: Python 3.12 introduces numerous memory leaks as reported by ASAN (2023–2025) [https://github.com/python/cpython/issues/113190](https://github.com/python/cpython/issues/113190)

---

上一篇：[PY-01｜对象与容器｜PyObject、PyTypeObject、属性查找与描述符协议](./01-pyobject-type-descriptor.md) · [目录](./README.md) · 下一篇：[PY-03｜对象与容器｜list、tuple、deque 的扩容、Timsort 与对象数组代价](./03-list-tuple-deque.md)
