# PY-20｜生态、扩展与诊断｜C API、Stable ABI（abi3 / abi3t）、Buffer 协议与 Rust/C++ 扩展

> **一句话**：CPython 的扩展能力建在三条互相咬合的工程契约之上——以 `Include/pyabi.h` 与 PEP 803 `abi3t` 封住对象布局以换取跨版本兼通无 GIL 的二进制寿命，以 80 B `Py_buffer` 与 Arrow `PyCapsule` 绕开拷贝与装箱直通原生内存，再借现代 C++17（`nanobind`）与 Rust（`PyO3`）的所有权边界接管极易失手的引用计数与放锁语义。
>
> 🎯 **这篇文档解决什么问题**：从 CPython 3.15.3 一手头文件与实现源码出发，拆清四级 C API 稳定边界、Limited API `abi3` 与 Python 3.15 无 GIL 稳定 ABI `abi3t`（PEP 697 / 793 / 803 / 820）如何让单一二进制同时运行在 16 B 与 32 B 对象头之上；拆透 PEP 3118 Buffer Protocol 零拷贝视图、`_PyManagedBufferObject` 与 `Py_BEGIN_ALLOW_THREADS` 的生命周期契约；横向量化 `ctypes`、`cffi`、`Cython`、`pybind11`、`nanobind` 与 `PyO3` 的调用税与安全边界，并以三起真实公开事故、一组跨界容量算例与 12 条上线检查项收口。
>
> 使用方式：适合编写或维护 C/C++/Rust 扩展、评估迁向 `abi3` / `abi3t` 以压缩 Wheel 构建矩阵、排查原生扩展内存泄漏与 ABI 崩溃、以及设计 Python 与计算内核零拷贝数据通道的工程师。文中源码锚定 CPython 3.15.3，公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

- **结论 1（四级边界与全不透明 `abi3t`）**：CPython 3.15.3 在 `Include/pyabi.h` 中将 C 接口切分为内部私有层（`Py_BUILD_CORE`）、完整公开层（含 3.x.0 可变的 `PyUnstable_*`）、标准稳定 ABI `abi3`（PEP 384，在 `Misc/stable_abi.toml` 中登记 824 函数、143 项数据、30 结构体，共 1,248 项符号）及 Python 3.15 PEP 803 无 GIL 稳定 ABI `abi3t`[[1]](https://github.com/python/cpython/blob/v3.15.3/Include/pyabi.h)[[11]](https://github.com/python/cpython/blob/v3.15.3/Misc/stable_abi.toml)[[17]](https://peps.python.org/pep-0803/)。`abi3t` 借 `Py_TARGET_ABI3T` 开启 `_Py_OPAQUE_PYOBJECT`，联动 PEP 697、PEP 793 与 PEP 820 让单一 `.abi3t.so` 兼通 3.15+ GIL 与无 GIL 构建，把 6 平台 3.12–3.16 的轮子矩阵从 54 个压至 3.15+ 基线后的 6 个（缩减 88.9%）[[15]](https://peps.python.org/pep-0697/)[[16]](https://peps.python.org/pep-0793/)[[18]](https://peps.python.org/pep-0820/)。
- **结论 2（稳定 ABI 性能税取决于调用粒度）**：开启 `Py_LIMITED_API` / `Py_TARGET_ABI3T` 后，`Include/refcount.h` 将 `Py_INCREF` / `Py_DECREF` 转为 `_Py_IncRef` / `_Py_DecRef`（3.10+）函数调用，单次净增约 3.0 ns[[3]](https://github.com/python/cpython/blob/v3.15.3/Include/refcount.h)[[20]](https://docs.python.org/3/c-api/stable.html)。按 `calc/20.py` 复算，2,000 万次紧凑循环耗时从 30.0 ms 增至 90.0 ms（+60.0 ms），但在 50 µs、边界仅做 10 次计数的粗粒度内核中仅占 30.0 ns（0.06%）。
- **结论 3（80 B `Py_buffer` 与 Arrow `PyCapsule` 是零拷贝正解）**：自 3.11 起，LP64 占 80 B 的 `Py_buffer`（上限 `PyBUF_MAX_NDIM = 64`）已入稳定 ABI[[6]](https://github.com/python/cpython/blob/v3.15.3/Include/pybuffer.h)。跨界传递 256 MiB `float32` 张量（67,108,864 元素）时，`Py_buffer` 拷贝 0 B；连续 `memcpy`（25.0 GiB/s）耗时 10.0 ms 且峰值翻倍至 512.0 MiB；装箱为 `list[float]` 则在标准 GIL 膨胀至 2,048.0 MiB（8.0 倍）、无 GIL 膨胀至 3,072.0 MiB（12.0 倍）。列式表数据由 Apache Arrow PyCapsule 零拷贝接管[[23]](https://arrow.apache.org/docs/format/CDataInterface/PyCapsuleInterface.html)。
- **结论 4（放锁与引用计数契约是扩展头号事故源）**：`Py_BEGIN_ALLOW_THREADS` 区间脱离解释器线程态，接触 `PyObject *` 或 `Py_DECREF` 会直接引发竞态或段错误[[7]](https://github.com/python/cpython/blob/v3.15.3/Include/ceval.h)。Buffer 导出方靠 `ob_exports` 拦截并发 `resize`，`PyBuffer_Release()` 同步递减计数并释放 `view.obj`[[8]](https://github.com/python/cpython/blob/v3.15.3/Objects/memoryobject.c)。漏查 `PyBUF_WRITABLE` 酿成 `pyca/cryptography` CVE-2023-23931 覆写不可变 `bytes`[[27]](https://github.com/pyca/cryptography/security/advisories/GHSA-w7pp-m8wf-vj6r)。
- **结论 5（现代绑定全面转向 `nanobind` 与 `PyO3`）**：面向存量 C++17，`nanobind` 较 `pybind11` 编译快至多约 4 倍、体积小至多约 5 倍、调用税低至多约 10 倍[[24]](https://nanobind.readthedocs.io/en/latest/benchmark.html)；面向安全关键热路径，`PyO3` 0.21+ `Bound<'py, T>` 移除 `GILPool` 砍去约 30% 边界开销[[25]](https://github.com/PyO3/pyo3/issues/3382)，`pyca/cryptography` 迁 Rust 后 X.509 证书解析较 OpenSSL 3 提速 10 倍、端到端路径校验提速 60%[[26]](https://cryptography.io/en/latest/statements/state-of-openssl/)。

本篇沿全书四维展开：结构维度解剖 `Include/pyabi.h` 四级边界、PEP 697 负 `basicsize` 实例内存、12 B `PyABIInfo`、16 B `PySlot` 与 80 B `Py_buffer`；时序维度追踪 `Python/dynload_shlib.c` 后缀探测与 `PyABIInfo_Check()` 加载状态机、放锁区间 `ob_exports` 互斥握手及 `CVE-2023-23931` 覆写路径；成本维度量化 54→6 轮子矩阵缩减、内联宏与稳定 ABI 函数调用税边界、256 MiB 缓冲零拷贝与 8x/12x 装箱差额以及六类绑定的横向权衡；演进维度贯通 PEP 384 → 652 → 697 → 793 → 820 → 803 的十五年 ABI 封口主线，并以三起真实公开事故与 12 条 Runbook 落地。

![C API 经三代演化从裸结构体走向不透明 abi3t](assets/20-c-api-abi3-pyo3-extensions/fig-01.svg)

| 章节 | 回答的线上问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | C 扩展为何常随 Python 小版本升级崩溃，如何用稳定 ABI 降本 | 四级 API 边界、`Misc/stable_abi.toml`、PEP 697 负 `basicsize` | `Include/pyabi.h`、`-DPy_LIMITED_API` |
| 第 2 章 | 无 GIL 时代如何避免发双倍 Wheel，`abi3t` 的源码门槛是什么 | PEP 793 `PyModExport_*`、PEP 820 `PySlot`、PEP 803 `PyABIInfo_Check` | `Py_TARGET_ABI3T`、`maturin` / `meson-python` |
| 第 3 章 | 怎样在 Python 与 C/Rust 间零拷贝传百兆张量且不引发 UAF/泄漏 | PEP 3118 `Py_buffer`、`_PyManagedBufferObject`、`ob_exports`、放锁宏 | `memoryview`、Arrow `PyCapsule`、ASan |
| 第 4 章 | `ctypes`/`cffi`/`Cython`/`pybind11`/`nanobind`/`PyO3` 该怎么选 | 调用边界税、RAII 计数安全、`Bound<'py, T>`、`nb::ndarray` | `calc/20.py`、六方案选型决策树 |
| 第 5 章 | 真实项目在 Buffer、ABI 布局与 FFI 边界上踩过哪些致命事故 | `CVE-2023-23931`、NumPy 2.0 `dtype` ABI 崩塌、`CVE-2021-3177` | `GHSA`、`readelf`/`nm`、内存剖析 |
| 第 6 章 | 发布与验收 C/C++/Rust 扩展如何用量化门禁防 ABI 漂移与泄漏 | 12 条覆盖符号扫描、`abi3t` 校验、只读模糊测试与引用计数回归的检查项 | `abi3audit`、`auditwheel`、`-X dev` |

---

## 第 1 章 · CPython C API 的四级稳定边界与 `abi3` 基石

### 1.1 历史债务：直接解引用 `PyObject` 如何锁死运行时演进

CPython 之所以长期稳居科学计算、AI 训练与基础设施胶水语言的中心，直接受益于其早期极简的 C 扩展模型：任何 C 文件只需 `#include <Python.h>`，便可像访问普通 C 结构体一样直接读写 `op->ob_refcnt`、`op->ob_type`、`((PyVarObject *)op)->ob_size` 乃至 `PyList_GET_ITEM(list, i)` 底层指针数组。这一设计在 1990–2000 年代换来了近乎零开销的原生互操作，但同时也把解释器内部的数据布局焊死在成千上万个第三方二进制扩展中。

一旦 CPython 希望改进底层内存表示——例如 Python 3.6 改写 `dict` 紧凑双数组（见 [PY-04](./04-dict-set-frozendict.md)）、Python 3.12 推出永生对象复用高 16 位标志位（见 [PY-16](./16-refcount-immortal-weakref.md)）、或是 Python 3.13–3.15 为 Free-Threading 把 LP64 `PyObject` 头从 16 B 扩至 32 B（见 [PY-13](./13-gil-free-threading-subinterp.md)）——任何在编译期硬编码字段偏移量或结构体字节长度的扩展模块，在运行时都会读到错位内存，轻则抛出尺寸校验异常，重则静默损坏堆内存并触发段错误。

面对这一矛盾，CPython 3.15.3 在核心头文件 `Include/pyabi.h` 与官方文档 `Doc/c-api/stable.rst` 中，正式将全部 C 接口按二进制寿命划定为四道边界[[1]](https://github.com/python/cpython/blob/v3.15.3/Include/pyabi.h)[[20]](https://docs.python.org/3/c-api/stable.html)：

![CPython 3.15 将 C API 严格划定为四道稳定同心边界](assets/20-c-api-abi3-pyo3-extensions/fig-02.svg)

| 稳定层级 | 启用编译宏 / 目录位置 | 源码兼容策略 | 二进制 ABI 寿命 | 典型用途 |
|---|---|---|---|---|
| 内部私有层 | `Py_BUILD_CORE*`、`Include/internal/`、`_Py_*` | 无承诺，补丁版（如 3.15.1→3.15.2）即可删改 | 绑定精确补丁版（`PY_VERSION_HEX`） | 仅限 CPython 解释器内核与标准库内置模块 |
| 不稳定扩展层 | 默认头文件中的 `PyUnstable_*` 前缀 | 同一小版本内稳定，3.x.0 可无弃用期直接变更 | 绑定 3.x 小版本（`cp315` / `cp315t`） | 剖析器、调试器、JIT/覆盖率工具、紧密跟随 CPython 的底层库 |
| 完整公开层 | 默认 `#include <Python.h>`（`Include/cpython/`） | 遵循 PEP 387，删除前提供弃用期 | 绑定 3.x 小版本与 GIL/无 GIL 构建形态 | 极致吞吐数值核心、直接用 `PyList_GET_ITEM` 等宏的专用扩展 |
| 稳定 ABI 层 | `Py_LIMITED_API`（`abi3`）与 `Py_TARGET_ABI3T`（`abi3t`） | 仅暴露 `Misc/stable_abi.toml` 登记子集 | 跨 3.x 向上兼容；`abi3t` 额外兼通 3.15+ GIL 与无 GIL | 通用密码库、解析器、客户端 SDK、需最小化 Wheel 矩阵的分发包 |

翻开 `Include/pyabi.h` 第 107–121 行可以看到一条硬编译防线：只要用户定义了 `Py_LIMITED_API`，头文件会立刻执行 `#undef Py_BUILD_CORE`、`#undef Py_BUILD_CORE_BUILTIN` 与 `#undef Py_BUILD_CORE_MODULE`，从预处理器阶段彻底切断稳定扩展误引内部私有头文件的路径[[1]](https://github.com/python/cpython/blob/v3.15.3/Include/pyabi.h)。

### 1.2 PEP 384 与 PEP 652：`Misc/stable_abi.toml` 清单与版本演进

2009 年 Martin von Löwis 起草 PEP 384，在 Python 3.2 中首次引入 Limited C API 与 Stable ABI（通称 `abi3`）[[13]](https://peps.python.org/pep-0384/)。其核心约定直截了当：若扩展在 `#include <Python.h>` 之前定义目标最低版本的十六进制编码（如 `#define Py_LIMITED_API 0x030b0000` 对应 Python 3.11），头文件将屏蔽 `Include/cpython/` 下全部依赖版本内部布局的宏与字段；在 Windows 上则改为链接只导出稳定符号的转发库 `python3.dll`（而非绑定小版本的 `python315.dll`）[[20]](https://docs.python.org/3/c-api/stable.html)。

早期 PEP 384 缺乏机器可验证的单一事实源，偶发稳定符号遗漏导出或意外变更。2021 年 Petr Viktorin 推动 PEP 652 落地，把全部稳定 ABI 契约收敛进版本库中的声明式清单 `Misc/stable_abi.toml`，由构建脚本自动生成导出表、文档索引与 CI 回归测试[[14]](https://peps.python.org/pep-0652/)。统计 CPython 3.15.3 源码中的 `Misc/stable_abi.toml`（可由 `calc/20.py` 复核）[[11]](https://github.com/python/cpython/blob/v3.15.3/Misc/stable_abi.toml)：

- **总计 1,248 项稳定符号**：包含 824 个函数、143 项导出数据对象、30 个结构体定义、181 个常量、44 个 `typedef` 与 26 个宏（含静态内联辅助函数）。
- **函数集合的十五年扩充轨迹**：Python 3.2 首批冻结 576 个核心函数；3.3–3.6 仅零星补充 17 个；3.7 一举新增 63 个；3.10 补齐 `_Py_IncRef`/`_Py_DecRef` 等 31 个；3.11 新增 16 个并将 80 B `Py_buffer` 纳入稳定 ABI；3.12 新增 12 个（落地 PEP 697）；3.13 新增 35 个（引入 `Py_GetConstant`、`PyModule_Add` 等安全原语）；3.14 新增 19 个（`Py_TYPE`、`Py_REFCNT` 正式作为导出函数提供）；3.15 新增 42 个函数与 10 个结构体（支撑 `abi3t`、`PySlot`、`PyABIInfo`、`PyCriticalSection` 与 PEP 788 终结保护）[[11]](https://github.com/python/cpython/blob/v3.15.3/Misc/stable_abi.toml)。

此外，`Include/modsupport.h` 中对引用计数陷阱的治理同样直观体现了 C API 的演化方向：经典的 `PyModule_AddObject(mod, name, value)` 仅在返回 0 成功时窃取（steal）`value` 的引用、失败时不窃取，极易让作者在错误处理分支漏掉 `Py_DECREF` 或重复释放；Python 3.10 因此补充永远不窃取引用的 `PyModule_AddObjectRef()`，Python 3.13 进一步补充无论成功失败均窃取引用的 `PyModule_Add()`，并在头文件注释中明确提示新代码不要再使用旧的 `PyModule_AddObject()`[[4]](https://github.com/python/cpython/blob/v3.15.3/Include/modsupport.h)。同样地，Python 3.13 新增的 `Py_GetConstant(Py_CONSTANT_NONE)` / `Py_GetConstantBorrowed()` 取代了直接取静态全局符号 `&_Py_NoneStruct` 的地址，使稳定扩展不再依赖全局静态对象的符号布局[[2]](https://github.com/python/cpython/blob/v3.15.3/Include/object.h)。

### 1.3 `abi3` 的历史遗留裂口与 PEP 697 负 `basicsize` 破局

尽管 `abi3` 在 3.2 至 3.14 间把每平台轮子数从按次版本构建缩减为单份，它的 30 个结构体清单中暗藏着两处致命的历史妥协（可在 `Misc/stable_abi.toml` 的 `struct_abi_kind` 字段中直接读出）[[11]](https://github.com/python/cpython/blob/v3.15.3/Misc/stable_abi.toml)：

1. **`PyObject` 与 `PyVarObject` 标记为 `members` 而非 `opaque`**：旧版 `abi3` 仍把 `ob_refcnt`、`ob_type` 与 `ob_size` 暴露给编译器，允许扩展写出 `typedef struct { PyObject_HEAD int my_data; } CustomObject;` 并用 `.basicsize = sizeof(CustomObject)` 注册自定义类型。
2. **`PyModuleDef_Base` 与 `PyModuleDef` 内嵌 `PyObject_HEAD`**：传统 `PyInit_<mod>` 入口函数返回一个静态分配的 `PyModuleDef` 结构体，编译期即已把 16 B 的 `PyObject` 布局写死在 `.data` 段里。

当 Python 3.13 引入 Free-Threading（`Py_GIL_DISABLED`）并将 LP64 下的 `PyObject` 头从 16 B 翻倍至 32 B 后，上述两处妥协立刻导致旧版 `abi3` 二进制彻底无法在无 GIL 解释器上加载——只要 C 扩展执行 `((CustomObject *)obj)->my_data`，编译器生成的偏移量 `+16` 在 32 B 对象头下会直接砸进 `ob_ref_shared` 与 `ob_type` 内部。

拆掉第一处妥协的钥匙，是 Petr Viktorin 在 Python 3.12 提前埋下的 PEP 697（Limited C API for Extending Opaque Types）[[15]](https://peps.python.org/pep-0697/)。PEP 697 彻底改变了 C 扩展定义自定义类型实例数据的方式：

- 不再把 `PyObject_HEAD` 放进自定义结构体，而是仅声明本类独有的附加字段结构体（例如 24 B 的 `CustomObjectData`）；
- 在 `PyType_Spec` 中将 `.basicsize` 填为负数 `-(Py_ssize_t)sizeof(CustomObjectData)`，告知 CPython 运行时「由解释器把基类 `tp_basicsize` 对齐后加上这段附加字节数，无需编译期知晓基类大小」[[22]](https://docs.python.org/3/howto/abi3t-migration.html)；
- 配合 `PyMemberDef` 的 `Py_RELATIVE_OFFSET` 标志，成员偏移全部相对 `CustomObjectData` 起始地址计算；
- 访问实例数据时不再做 C 指针强转，而是调用 CPython 3.15.3 `Objects/typeobject.c` 第 6202 行的 `PyObject_GetTypeData(obj, cls)`：

```c
// Objects/typeobject.c (CPython 3.15.3, lines 6201-6212)
void *
PyObject_GetTypeData_DuringGC(PyObject *obj, PyTypeObject *cls)
{
    assert(PyObject_TypeCheck(obj, cls));
    return (char *)obj + _align_up(cls->tp_base->tp_basicsize);
}

void *
PyObject_GetTypeData(PyObject *obj, PyTypeObject *cls)
{
    return PyObject_GetTypeData_DuringGC(obj, cls);
}
```

这段 5 行实现把原本锁死在编译器的 `offsetof` 挪到了运行时一次极轻量的指针加法上。如下图所示，同一份编译产物在标准 GIL 构建下自动从 `+16 B` 读取 24 B `CustomObjectData`（若 Python 子类再定义两个 `__slots__` 指针，总长 56 B），在无 GIL 构建下自动从 `+32 B` 读取同一块数据（总长 72 B）[[2]](https://github.com/python/cpython/blob/v3.15.3/Include/object.h)[[22]](https://docs.python.org/3/howto/abi3t-migration.html)：

![PEP 697 负 basicsize 与 PyObject_GetTypeData 隔开对象头](assets/20-c-api-abi3-pyo3-extensions/fig-03.svg)

这里存在一个极易踩中的子类越界陷阱：`PyObject_GetTypeData(obj, cls)` 的第二个参数需要传入定义该 C 数据的确切类型对象 `cls`（通常经 `PyType_GetModuleByToken` 或 `METH_METHOD` 定义类参数获取）。若类型带有 `Py_TPFLAGS_BASETYPE` 允许 Python 子类化，且代码图省事写成 `PyObject_GetTypeData(obj, Py_TYPE(obj))`，一旦用户写出 `class Sub(Custom): __slots__ = ('a', 'b')`，`cls->tp_base->tp_basicsize` 会变成 `Custom` 的整块大小（标准 GIL 构建为 40 B，无 GIL 构建为 56 B），返回指针直接落进 `Sub.a` 的槽位并覆写子类属性[[22]](https://docs.python.org/3/howto/abi3t-migration.html)。

### 1.4 稳定 ABI 的函数调用成本量化

开启 `Py_LIMITED_API` 后，性能开销究竟来自何处？查看 CPython 3.15.3 `Include/refcount.h` 第 255–338 行可以找到精确答案[[3]](https://github.com/python/cpython/blob/v3.15.3/Include/refcount.h)：

```c
// Include/refcount.h (CPython 3.15.3)
static inline Py_ALWAYS_INLINE void Py_INCREF(PyObject *op)
{
#if defined(Py_LIMITED_API) || defined(_Py_OPAQUE_PYOBJECT)
    // gh-158401: The stable ABI now implements Py_INCREF() as a function
    // call on all limited C API versions.
#  if Py_LIMITED_API+0 >= _Py_PACK_VERSION(3, 10)
    _Py_IncRef(op);
#  else
    Py_IncRef(op);
#  endif
#else
    // Non-limited C API: inline ob_refcnt / ob_ref_local fast path
    ...
#endif
}
```

同样地，`Py_TYPE()`、`Py_SIZE()`、`Py_REFCNT()` 在 `abi3t` 与 3.14+/3.15+ Limited API 下全部转为导出函数调用，而 `PyList_GET_ITEM`、`PyTuple_GET_ITEM` 等跳越界检查的裸指针宏被移除，统一收口到带边界检查的 `PyList_GetItem` / `PyTuple_GetItem`[[2]](https://github.com/python/cpython/blob/v3.15.3/Include/object.h)[[20]](https://docs.python.org/3/c-api/stable.html)。

单次函数调用（经由 PLT / GOT 间接跳转加栈帧建立）较内联几条汇编指令多出的延迟量级通常在 2–4 ns。按 `calc/20.py` 以内联 1.5 ns、稳定 ABI 函数调用 4.5 ns（净增 3.0 ns/次）建模，可定量区分两类截然不同的工作负载：

| 工作负载形态（`calc/20.py`） | 计数 / 访问操作次数 | 内联非限制 API 耗时 | 稳定 ABI 函数调用耗时 | 额外增量与占比 | 工程决策建议 |
|---|---|---|---|---|---|
| 紧凑 Python 对象微循环 | 20,000,000 次 | 30.0 ms | 90.0 ms | +60.0 ms（+200.0%） | 将循环下沉为裸 C/Rust 数组运算，或保留版本绑定轮子 |
| 中粒度单次调用（2 µs 内核） | 20 次边界操作 | 2,030 ns | 2,090 ns | +60.0 ns（+3.0%） | 可接受，优先享跨版本维护收益 |
| 粗粒度解析 / 加密 / 张量内核（50 µs） | 10 次边界操作 | 50,015 ns | 50,045 ns | +30.0 ns（+0.06%） | 开销低于测量噪声，全面拥抱 `abi3` / `abi3t` |

这组对比揭示了一条核心工程原则：稳定 ABI 的代价只在「高频逐对象跨界操控 CPython 容器」时才会显性放大；只要扩展在边界一次拆出 `Py_buffer` 裸指针或批量转换原生结构体，内核内部不再频繁调用 `Py_INCREF`/`Py_DECREF`，`abi3` 与 `abi3t` 几乎零代价。

---

## 第 2 章 · Python 3.15 `abi3t`：面向无 GIL 时代的稳定 ABI 革命

### 2.1 三项 PEP 联手破局：PEP 793、PEP 820 与 PEP 803

如果说 PEP 697 隐藏了自定义类型的 `PyObject` 偏移，那么真正拆掉第二处历史妥协（静态 `PyModuleDef` 与 `PyInit_*` 入口）、让单一二进制彻底跨越 GIL 与无 GIL 鸿沟的，是 Python 3.15 同批落地的三项协同 PEP[[21]](https://docs.python.org/3/whatsnew/3.15.html)：

1. **PEP 793（`PyModExport_*` 导出钩子）**：Petr Viktorin 提出以返回静态槽数组指针的 `PyMODEXPORT_FUNC PyModExport_<modname>(void)` 替代传统 `PyInit_<modname>`[[16]](https://peps.python.org/pep-0793/)。模块不再依赖内嵌 `PyObject_HEAD` 的静态 `PyModuleDef`（`Misc/stable_abi.toml` 已将 `PyModuleDef` 与 `PyModuleDef_Base` 标为 `abi3t-opaque`），身份识别改用不透明令牌 `Py_mod_token` 及 `PyModule_GetToken()` / `PyType_GetModuleByToken()`[[11]](https://github.com/python/cpython/blob/v3.15.3/Misc/stable_abi.toml)[[22]](https://docs.python.org/3/howto/abi3t-migration.html)。
2. **PEP 820（`PySlot` 统一类型安全槽系统）**：旧 `PyModuleDef_Slot` / `PyType_Slot` 统一用 `void *` 强塞函数指针与数据指针。PEP 820 在 `Include/slots.h` 定义 16 B 的 `struct PySlot`，以 `sl_id`、`sl_flags`（支持 `PySlot_OPTIONAL` 前向忽略与 `PySlot_STATIC`）、`sl_reserved` 与 8 B 匿名联合体承载类型安全载荷[[5]](https://github.com/python/cpython/blob/v3.15.3/Include/slots.h)[[18]](https://peps.python.org/pep-0820/)。
3. **PEP 803（`abi3t` 无 GIL 稳定 ABI）**：Petr Viktorin 与 Nathan Goldbaum 引入编译宏 `Py_TARGET_ABI3T`（最低 `0x030f0000` 即 3.15）、`_Py_OPAQUE_PYOBJECT`、12 B `PyABIInfo` 与 `.abi3t.so` / `abi3.abi3t` Wheel 标签体系[[1]](https://github.com/python/cpython/blob/v3.15.3/Include/pyabi.h)[[17]](https://peps.python.org/pep-0803/)。

三者组合后，一个兼容 3.15+ 标准构建与无 GIL 构建的现代 C 扩展模块入口精炼如下（锚定 `Doc/howto/abi3t-migration.rst` 与 `Include/slots.h`）[[5]](https://github.com/python/cpython/blob/v3.15.3/Include/slots.h)[[22]](https://docs.python.org/3/howto/abi3t-migration.html)：

```c
// Targeting Python 3.15+ abi3t (compatible with both GIL and free-threaded builds)
#define Py_TARGET_ABI3T 0x030f0000
#include <Python.h>

static char my_module_token;
PyABIInfo_VAR(abi_info);  // 12 B static struct: STABLE | FREETHREADING_AGNOSTIC

static PySlot my_slots[] = {
    PySlot_STATIC_DATA(Py_mod_abi, &abi_info),
    PySlot_STATIC_DATA(Py_mod_name, "fastcodec"),
    PySlot_STATIC_DATA(Py_mod_token, &my_module_token),
    PySlot_SIZE(Py_mod_state_size, sizeof(FastCodecState)),
    PySlot_STATIC_DATA(Py_mod_methods, fastcodec_methods),
    PySlot_DATA(Py_mod_gil, Py_MOD_GIL_NOT_USED),
    PySlot_DATA(Py_mod_multiple_interpreters, Py_MOD_PER_INTERPRETER_GIL_SUPPORTED),
    PySlot_FUNC(Py_mod_exec, fastcodec_exec),
    PySlot_END
};

PyMODEXPORT_FUNC
PyModExport_fastcodec(void)
{
    return my_slots;
}
```

对照 `Include/pyabi.h` 第 61–105 行可见宏联动：定义 `Py_TARGET_ABI3T`（或在无 GIL 头文件下定义 `Py_LIMITED_API`）即自动置位 `_Py_OPAQUE_PYOBJECT` 隐藏 `struct _object` 成员，并在 `Include/modsupport.h` 中将 `abi_info.flags` 设为 `PyABIInfo_STABLE | PyABIInfo_FREETHREADING_AGNOSTIC`[[1]](https://github.com/python/cpython/blob/v3.15.3/Include/pyabi.h)[[4]](https://github.com/python/cpython/blob/v3.15.3/Include/modsupport.h)。CPython 内部测试套件在 GCC 下甚至以 `#pragma GCC poison Py_GIL_DISABLED` 验证 `Python.h` 在 `abi3t` 模式下不按 `Py_GIL_DISABLED` 分叉生成差异 ABI。

### 2.2 动态加载器后缀搜索与 `PyABIInfo_Check()` 四步防御

一个常被忽视的工程问题是：如果用户误把针对标准构建编译的 `.abi3.so` 或面向未来 Python 3.16 的扩展塞进 `python3.15t` 环境，CPython 会在哪一步把它拦住，避免静默踩坏内存？

答案由两道防线构成：文件名后缀隔离（`Python/dynload_shlib.c`）与入口期 ABI 契约校验（`Python/modsupport.c`）[[9]](https://github.com/python/cpython/blob/v3.15.3/Python/dynload_shlib.c)[[10]](https://github.com/python/cpython/blob/v3.15.3/Python/modsupport.c)：

```c
// Python/dynload_shlib.c (CPython 3.15.3)
const char *_PyImport_DynLoadFiletab[] = {
    "." SOABI ".so",
#ifdef ALT_SOABI
    "." ALT_SOABI ".so",
#endif
#ifndef Py_GIL_DISABLED
#ifdef SOABI_PLATFORM
    ".abi" PYTHON_ABI_STRING "-" SOABI_PLATFORM ".so",
#endif
    ".abi" PYTHON_ABI_STRING ".so",
#endif  /* Py_GIL_DISABLED */
#ifdef SOABI_PLATFORM
    ".abi" PYTHON_ABI_STRING "t-" SOABI_PLATFORM ".so",
#endif
    ".abi" PYTHON_ABI_STRING "t.so",
    ".so",
    NULL,
};
```

这段后缀探测表揭示了三条关键细节[[9]](https://github.com/python/cpython/blob/v3.15.3/Python/dynload_shlib.c)[[20]](https://docs.python.org/3/c-api/stable.html)：

1. **无 GIL 构建根本不查找 `.abi3.so`**：当 `Py_GIL_DISABLED` 启用时，搜索顺序为 `.cpython-315t-*.so` → `.abi3t-<platform>.so` → `.abi3t.so` → `.so`，彻底跳过旧 `.abi3.so`。
2. **标准 GIL 构建优先 `.abi3.so` 并自动回退 `.abi3t.so`**：因此同时支持两类构建的扩展只需分发 `.abi3t.so`（在 Windows 上链接 `python3t.dll`，CPython 3.15 标准构建通过 `Python/dynload_win.c` 中的 `abi3t-compat\python3t.dll` 转发适配层无缝加载，避开 3.15 混合目录安装下误载邻近 `python315t` 对应 DLL 的冲突）。
3. **Python 3.15 新增多架构稳定后缀 `.abi3-<platform>.so` / `.abi3t-<platform>.so`**：允许同一目录并存不同架构的稳定 ABI 扩展文件（例如 Linux 多架构容器或共享目录部署）[[21]](https://docs.python.org/3/whatsnew/3.15.html)。

命中共享库并执行 `PyModExport_<m>()` 取回 `PySlot[]` 后，`Python/import.c` 在实例化模块前调用 `Python/modsupport.c` 第 706 行的 `PyABIInfo_Check(PyABIInfo *info, const char *module_name)`，对 12 B 的 `PyABIInfo` 执行四项硬校验[[10]](https://github.com/python/cpython/blob/v3.15.3/Python/modsupport.c)：

![PyModExport 与 PyABIInfo 在加载期四步拦截 ABI 失配](assets/20-c-api-abi3-pyo3-extensions/fig-04.svg)

- **版本号结构校验**：`abiinfo_major_version > 1` 直接抛出 `ImportError`；
- **内部与稳定互斥校验**：同时设置 `PyABIInfo_STABLE` 与 `PyABIInfo_INTERNAL` 直接拒绝；若带 `PyABIInfo_INTERNAL`，要求 `abi_version == PY_VERSION_HEX` 精确到补丁版；
- **目标版本掩码校验**：对于 `PyABIInfo_STABLE`，按 `XY_MASK = 0xffff0000` 检查 `(info->abi_version & XY_MASK) <= (PY_VERSION_HEX & XY_MASK)` 且不低于 `3.2`（防止为 3.16 编译的 `abi3t` 模块被塞进 3.15）；非稳定扩展则要求主次版本精确相等；
- **GIL / Free-Threading 标志位校验**：在 `Py_GIL_DISABLED` 解释器中，若扩展只标记 `PyABIInfo_GIL` 则抛出 `incompatible with free-threaded CPython`；在标准构建中，若扩展只标记 `PyABIInfo_FREETHREADED` 则抛出 `only compatible with free-threaded CPython`。只有同时携带 `PyABIInfo_FREETHREADING_AGNOSTIC` 的 `abi3t` 扩展才能在两边畅通无阻[[4]](https://github.com/python/cpython/blob/v3.15.3/Include/modsupport.h)[[10]](https://github.com/python/cpython/blob/v3.15.3/Python/modsupport.c)。

### 2.3 Wheel 构建矩阵压缩算例与 `abi3t` 当前边界

为什么要推动整个生态迈向 `abi3t`？直接看 CI 构建矩阵的组合爆炸。假设一个主流扩展包需要覆盖 6 个主流平台（`linux_x86_64`、`linux_aarch64`、`macos_arm64`、`macos_x86_64`、`win_amd64`、`win_arm64`）与 Python 3.12–3.16 五个小版本（含 5 个 GIL 构建与 3.13t–3.16t 共 4 个无 GIL 构建），按 `calc/20.py` 与 `Doc/howto/abi3t-migration.rst` 矩阵复算[[22]](https://docs.python.org/3/howto/abi3t-migration.html)：

| 打包与 ABI 策略（6 平台 × Python 3.12–3.16） | 每平台 Wheel 数 | 单次发布总 Wheel 数 | 较无稳定 ABI 缩减 | 生态覆盖能力 |
|---|---|---|---|---|
| 策略 1：无稳定 ABI（`cp312`..`cp316` + `cp313t`..`cp316t`） | 9 | 54 | 基线（0.0%） | 每发 Python 新小版需全矩阵重编 |
| 策略 2：传统 `abi3` + 逐版本 `cp3XXt` | 5 | 30 | -44.4% | GIL 构建免重编，无 GIL 仍每版重编 |
| 策略 3：过渡期 `abi3`（3.12–3.14）+ `cp313t/314t` + `abi3t`（3.15+） | 4 | 24 | -55.6% | 3.15+ GIL 与无 GIL 开始收口 |
| 策略 4：3.15+ 基线全量 `abi3t`（`cp315-abi3.abi3t`） | 1 | 6 | -88.9% | 未来 3.15/3.16/3.17+ 零重编通吃双构建 |

现实世界里，`pyca/cryptography`、`meson-python`、`scikit-build-core` 与 `maturin` 均已将 `abi3t` 纳入正式工具链支持[[21]](https://docs.python.org/3/whatsnew/3.15.html)[[22]](https://docs.python.org/3/howto/abi3t-migration.html)。与此同时，`Include/critical_section.h` 在 Python 3.15 也把 16 B 的 `PyCriticalSection` 与 24 B 的 `PyCriticalSection2` 正式纳入稳定 ABI，使 `abi3t` 扩展无需条件编译即可直接调用 `Py_BEGIN_CRITICAL_SECTION(op)` 保护并发可变状态（在标准 GIL 构建下由运行时函数做轻量化空操作处理）[[11]](https://github.com/python/cpython/blob/v3.15.3/Misc/stable_abi.toml)。

不过迁移前仍需看清 Python 3.15 `abi3t` 的三条明确限制：

- **暂不支持变长内联类型（`tp_itemsize > 0`）**：`Doc/howto/abi3t-migration.rst` 明确说明使用 `Py_tp_itemsize` 或 `PyTypeObject.tp_itemsize` 的变长类型无法直接迁入 `abi3t` 3.15，需改为定长实例内持指针指向外部堆数组[[22]](https://docs.python.org/3/howto/abi3t-migration.html)。
- **旧版编译兼容需加条件宏**：`Py_TARGET_ABI3T` 要求 Python 3.15+ 头文件；同一份手写 C 源码若需兼顾 3.12–3.14，仍需以 `#ifdef Py_TARGET_ABI3T` 包裹 `PyModExport_*` 与旧 `PyInit_*`（Python 3.11 及以下因缺 PEP 697 成本更高）。
- **Setuptools Windows 链接器兼容坑**：旧版 Setuptools（如 84.0.0）在 Windows 自动追加 `/EXPORT:PyInit_<mod>` 链接参数，移除 `PyInit_*` 会触发 `LNK2001`；官方指南建议在 `meson-python` / `scikit-build-core` / `maturin` 之外若仍用旧 Setuptools，可保留一个恒报错的桩 `PyInit_<mod>` 绕过（CPython 3.15+ 检测到 `PyModExport_*` 时永远不会调用 `PyInit_*`）[[22]](https://docs.python.org/3/howto/abi3t-migration.html)。

---

## 第 3 章 · Buffer Protocol、Arrow PyCapsule 与跨界内存安全契约

### 3.1 PEP 3118 `Py_buffer`：80 字节描述符如何打通零拷贝生态

Python 本身没有统一的连续多维数值数组标准类型，却支撑起了全球最大的科学计算与深度学习生态，根基正是 2006 年 Travis Oliphant 与 Carl Banks 提出的 PEP 3118 Buffer Protocol[[19]](https://peps.python.org/pep-3118/)。它定义了一套语言无关的 C 级内存视图协议，让 `bytes`、`bytearray`、`array.array`、`mmap`、`memoryview`、`numpy.ndarray`、PyTorch CPU `Tensor` 与 Rust `Vec<f32>` 在不复制任何一个字节的前提下互相直读直写。

在 CPython 3.15.3 `Include/pybuffer.h` 中，自 Python 3.11 起 `Py_buffer` 的布局已被永久冻结为稳定 ABI（`abi3` 与 `abi3t` 均可用），LP64 平台固定占用 80 B，包含 11 个字段[[6]](https://github.com/python/cpython/blob/v3.15.3/Include/pybuffer.h)：

```c
// Include/pybuffer.h (CPython 3.15.3, Stable ABI since 3.11)
typedef struct {
    void *buf;              // 0  (8 B): 数据起始裸指针
    PyObject *obj;          // 8  (8 B): 导出方强引用
    Py_ssize_t len;         // 16 (8 B): 总字节数
    Py_ssize_t itemsize;    // 24 (8 B): 单元素字节宽
    int readonly;           // 32 (4 B): 1=只读, 0=可写
    int ndim;               // 36 (4 B): 维度数（上限 PyBUF_MAX_NDIM = 64）
    char *format;           // 40 (8 B): struct 格式串（NULL 等价于 "B"）
    Py_ssize_t *shape;      // 48 (8 B): 各维度长度
    Py_ssize_t *strides;    // 56 (8 B): 各维度字节步长
    Py_ssize_t *suboffsets; // 64 (8 B): 间接指针偏移
    void *internal;         // 72 (8 B): 导出方私有释放上下文
} Py_buffer;                // LP64 合计 80 B
```

![Py_buffer 80 字节视图用步长与只读位零拷贝共享裸内存](assets/20-c-api-abi3-pyo3-extensions/fig-05.svg)

这套描述符的威力体现在 `strides` 与 `flags` 两个设计点上：

- **步长寻址实现零拷贝切片与转置**：对一个维度为 `(shape[0], ..., shape[d-1])` 的视图，逻辑索引 $`(i_0, \dots, i_{d-1})`$ 对应的字节地址由单条线性表达式确定：

$$
\text{addr}(i_0, \dots, i_{d-1}) = \text{buf} + \sum_{k=0}^{d-1} i_k \cdot \text{strides}[k]
$$

  因此，对一个 256 MiB 矩阵做转置、步进切片 `arr[::2, ::-1]` 或提取子窗口时，导出方只需构造新的 `shape`/`strides` 数组并调整 `buf` 起点，底层 256 MiB 字节原地不动。消费方在 C/Rust 侧若只接受连续内存，可显式请求 `PyBUF_C_CONTIGUOUS` 或调用稳定 ABI 函数 `PyBuffer_IsContiguous(&view, 'C')` 校验，切勿在未检查 `strides` 的前提下对 `view.buf` 做线性遍历（否则遇到非连续切片会静默读错甚至越界）。
- **能力协商标志（`PyBUF_*`）**：消费方调用 `PyObject_GetBuffer(obj, &view, flags)` 时按需声明约束——最关键的是 `PyBUF_WRITABLE`（`0x0001`）、`PyBUF_FORMAT`（`0x0004`）、`PyBUF_ND`（`0x0008`）、`PyBUF_STRIDES`（`0x0010 | PyBUF_ND`）及 `PyBUF_C_CONTIGUOUS`（`0x0020 | PyBUF_STRIDES`）[[6]](https://github.com/python/cpython/blob/v3.15.3/Include/pybuffer.h)。如果消费方未传 `PyBUF_STRIDES`，则隐含要求数据为 C 连续（不连续视图导出方将直接返回 `-1` 并抛出 `BufferError`）；如果消费方计划往 `view.buf` 写数据却未传 `PyBUF_WRITABLE`，导出方会欣然把只读 `bytes` 的内存指针交出来——这正是后文 `CVE-2023-23931` 只读 `bytes` 被就地改写事故的直接诱因。

按 `calc/20.py` 量化传递一个 256 MiB `float32` 张量（$`67,108,864`$ 个元素）跨越 Python 与 C/Rust 边界的三种方案：

| 传递方式（256 MiB `float32` 张量，`calc/20.py`） | 跨界数据拷贝量 | 额外时间开销 | 峰值内存占用 | 内存膨胀倍数 |
|---|---|---|---|---|
| `Py_buffer` / `memoryview` / Arrow `PyCapsule` | 0 B（仅 80 B 描述符） | 微秒级指针移交 | 256.0 MiB | 1.0 倍 |
| 连续 `bytes` / `memcpy` 拷贝（25.0 GiB/s 内存带宽） | 256.0 MiB | 10.0 ms | 512.0 MiB | 2.0 倍 |
| 装箱为 `list[float]`（标准 GIL：24 B 对象 + 8 B 指针） | 2,048.0 MiB 新分配 | 数百毫秒 + GC 压力 | 2,048.0 MiB（不含原缓冲） | 8.0 倍 |
| 装箱为 `list[float]`（无 GIL：40 B 对象 + 8 B 指针） | 3,072.0 MiB 新分配 | 数百毫秒 + GC 压力 | 3,072.0 MiB（不含原缓冲） | 12.0 倍 |

### 3.2 `_PyManagedBufferObject`、`ob_exports` 锁与放锁区间红线

Buffer Protocol 之所以能在动态语言里维持内存安全，依赖两道隐藏在 `Objects/memoryobject.c`、`Objects/bytearrayobject.c` 与 `Objects/abstract.c` 中的生命周期锁[[8]](https://github.com/python/cpython/blob/v3.15.3/Objects/memoryobject.c)：

1. **链式视图快照 `_PyManagedBufferObject`**：对 `memoryview` 反复切片时，CPython 3.3 起在 `Objects/memoryobject.c` 以 `_PyManagedBufferObject` 向原始导出方申请唯一 `master` 主视图并维护 `mbuf->exports` 计数，直至最后一个派生视图释放才执行唯一一次 `PyBuffer_Release(&self->master)`[[8]](https://github.com/python/cpython/blob/v3.15.3/Objects/memoryobject.c)。
2. **可变容器防重分配计数器 `ob_exports`**：以 `bytearray` 为例，`bytearray_getbuffer()` 在 `Py_BEGIN_CRITICAL_SECTION(self)` 保护下递增 `obj->ob_exports`；只要 `ob_exports > 0`，并发调用 `append()` / `clear()` 触发 `_canresize()` 即抛出 `BufferError: Existing exports of data: object cannot be re-sized`，防止底层 `realloc()` 制造悬垂指针。消费方调用 `PyBuffer_Release(&view)` 后，解释器先回调 `bf_releasebuffer` 将 `ob_exports` 减 1，再置 `view->obj = NULL` 并执行 `Py_DECREF(obj)`[[8]](https://github.com/python/cpython/blob/v3.15.3/Objects/memoryobject.c)。

![跨界放锁须严守 C 对象与 Py_buffer 生命周期契约](assets/20-c-api-abi3-pyo3-extensions/fig-06.svg)

把 `Py_buffer` 与 `Include/ceval.h` 的放锁宏 `Py_BEGIN_ALLOW_THREADS` / `Py_END_ALLOW_THREADS` 组合使用时，存在四条不容逾越的并发与生命周期红线[[7]](https://github.com/python/cpython/blob/v3.15.3/Include/ceval.h)：

- **先取缓冲、再放锁，先重获锁、再释放缓冲**：`PyObject_GetBuffer()` 与 `PyBuffer_Release()` 均会修改对象引用计数与临界区状态，需在持有 GIL（或在无 GIL 构建下处于附着线程态 `attached thread state`）时执行；放锁区间内仅操作已固定下来的 `view.buf` 裸指针、长度与步长。
- **放锁区间零 CPython API 接触**：在 `Py_BEGIN_ALLOW_THREADS` 之后、恢复之前，调用 `Py_INCREF`、`Py_DECREF`、`PyErr_SetString` 甚至 `PyMem_Malloc` 都会脱离当前 `PyThreadState`，导致标准构建竞态损坏引用计数或直接中止进程。中途需要提前 `return` 报错时，务必先执行 `Py_BLOCK_THREADS` 再设置异常并返回。
- **不可嵌套放锁宏**：`Include/ceval.h` 头部注释用大写醒目警告：绝不嵌套 `Py_BEGIN_ALLOW_THREADS`（外层已分离线程态，内层再调用 `PyEval_SaveThread()` 会因 `tstate == NULL` 直接触发致命错误）[[7]](https://github.com/python/cpython/blob/v3.15.3/Include/ceval.h)。
- **无 GIL 构建下 `ob_exports` 仅拦扩容，不拦内容数据竞争**：在 `python3.15t` 中，若线程 A 持有 `bytearray` 的可写 `Py_buffer` 裸指针并原地写入，而线程 B 同时在 Python 侧切片读取同一段字节，不会抛 `BufferError`，但构成 C/C++/Rust 级的数据竞争（UB）；扩展需按 `Include/critical_section.h` 的 `Py_BEGIN_CRITICAL_SECTION(obj)` 或 Rust 原子/锁原语自行串行化可变视图。

### 3.3 跨库零拷贝：Apache Arrow PyCapsule 接口与 DLPack

PEP 3118 擅长表达单一均质连续/步长多维数值数组，却有两块先天盲区：第一，它难以表达带空值位图（validity bitmap）、变长字符串偏移表与嵌套结构体列的列式表格（DataFrame）；第二，`Py_buffer` 默认假定指针位于 CPU 宿主机内存，无法携带 CUDA / ROCm / Metal GPU 设备编号与异步计算流（stream）同步栅栏。

过去五年，Python 数据与 AI 生态用两项建立在 CPython `PyCapsule`（`Include/pycapsule.h`）之上的轻量协议补齐了这两块拼图：

- **Apache Arrow PyCapsule Interface**：通过标准魔术方法 `__arrow_c_schema__`、`__arrow_c_array__`、`__arrow_c_stream__`（以及设备感知版本 `__arrow_c_device_array__` 与 `__arrow_c_device_stream__`），把 Arrow C Data Interface 结构体指针装进自带析构回调的 `PyCapsule` 传递[[23]](https://arrow.apache.org/docs/format/CDataInterface/PyCapsuleInterface.html)。Polars、DuckDB、pandas、PyArrow、Ibis 与 Rust 的 `arro3` / `pyo3-arrow` 借此实现零拷贝列式互操作，消费方不再被迫引入动辄上百 MiB 的 `pyarrow` 作为硬依赖，并且一旦消费方取走结构体所有权，会按 C Data Interface 协议将原 `release` 回调置 `NULL` 防止双重释放。
- **DLPack（`__dlpack__` / `__dlpack_device__`）**：同样以 `PyCapsule` 承载带设备类型、设备 ID 与步长的张量描述符，让 PyTorch、JAX、CuPy、NumPy 与 `nanobind` 的 `nb::ndarray` 在 GPU 显存内零拷贝移交张量所有权，且不触发一次 PCIe 拷贝。

---

## 第 4 章 · 跨界绑定全景对比：`ctypes`、`cffi`、`Cython`、`pybind11`、`nanobind` 与 `PyO3`

### 4.1 六类绑定方案的底层机制与定量对照

真实工程里极少有人从零手写数千行裸 CPython C API。绝大多数团队都在六类主流绑定栈之间取舍，它们在调用路径、编译产物、内存安全与 `abi3`/`abi3t` 适配上形成了清晰的代际分层：

![六类 Python 跨界绑定在调用税、内存安全与 abi3t 间权衡](assets/20-c-api-abi3-pyo3-extensions/fig-07.svg)

1. **`ctypes`（标准库 / `libffi` 运行时反射）**：CPython 3.15.3 `Modules/_ctypes/callproc.c` 在运行时把参数拆箱为 `avalues[]`/`atypes[]`，组装 `ffi_cif`，默认（未设 `FUNCFLAG_PYTHONAPI`）以 `Py_UNBLOCK_THREADS` / `Py_BLOCK_THREADS` 放锁调用 `libffi`[[12]](https://github.com/python/cpython/blob/v3.15.3/Modules/_ctypes/callproc.c)。单次开销 300–500 ns 且无 C 头文件校验，写错 `argtypes`（如指针漏标被截为 32 位 `c_int`）直接段错误，仅适合低频粗粒度系统 DLL 胶水。
2. **`cffi`（API 编译模式）**：由 C 编译器直接核对 `.h` 头文件原型，消除签名错配并把边界税压至 80–150 ns，原生支持 `abi3` 与 PyPy，是封装存量纯 C 共享库的稳健方案。
3. **`Cython`（Python 超集转 C）**：借 `typed memoryview` 零开销访问 PEP 3118 缓冲并自动管计数，但产物偏大、编译偏慢，且默认易与第三方 C 结构体偏移深度耦合（见第 5.2 节）。
4. **`pybind11`（仅头文件 C++11）**：模板元编程映射 C++ 类与异常，但每编译单元重复实例化导致编译慢、二进制膨胀并依赖 LTO，共享全局表锁在早期子解释器与无 GIL 下也曾暴露瓶颈（见 [PY-13](./13-gil-free-threading-subinterp.md)）。
5. **`nanobind`（现代 C++17 二代方案）**：由 `pybind11` 原作者重写，抽离预编译核心库 `libnanobind`，实现零堆分配分发、细粒度无 GIL 锁与 `nb::ndarray`（对接 NumPy / PyTorch / DLPack）。官方微基准显示，较 `pybind11` 编译提速至多约 4 倍（2.7–4.4 倍）、体积缩小至多约 5 倍（3–5 倍）、运行时边界开销降低至多约 10 倍；较 Cython 体积缩小 3–12 倍、编译提速 1.6–4 倍[[24]](https://nanobind.readthedocs.io/en/latest/benchmark.html)。
6. **`PyO3`（Rust 所有权 + `maturin`）**：以 `'py`（`Python<'py>`）在编译期证明解释器附着态，借 `Bound<'py, T>` 把 `Py_INCREF`/`Py_DECREF` 绑定到 Rust RAII `Drop`，并以 `catch_unwind` 拦住 `panic`。David Hewitt 在 `PyO3/pyo3#3382` 推动 0.21 引入 `Bound<'py, T>` 并在 0.22–0.23 移除线程局部 `GILPool`，在高频对象创建与引用传递路径上避免每次进入 GILPool 链表登记与退出批量释放的额外开销[[25]](https://github.com/PyO3/pyo3/issues/3382)。PyO3 与 `maturin` 已率先支持 `abi3` 及 Python 3.15 `abi3t`（Rust 所有权对照见 [Rust 源码长卷](https://zyaochen.github.io/rust-source-scroll/)）。

### 4.2 真实大规模迁 Rust 收益与 `abi3` 轮子实证

`PyO3` 并非纸面基准优势，两家高流量基础库已公开给出长期生产数据：

- **PyCA `cryptography`（密码与 X.509 解析）**：维护者 Paul Kehrer 与 Alex Gaynor 在 2026 年 1 月官方声明《The State of OpenSSL for pyca/cryptography》中披露，将 X.509 证书解析从 OpenSSL 3 迁至自研 Rust（经 PyO3 暴露给 Python）后获得了 10 倍性能提升；后续将公钥解析迁至 Rust，直接把端到端 X.509 证书链校验速度推快了 60%，同时系统性规避了多起 OpenSSL C 解析器内存安全漏洞[[26]](https://cryptography.io/en/latest/statements/state-of-openssl/)。在分发侧，`cryptography` 长期依赖 PyO3 的 `abi3` 特性合并多版本 CI 轮子矩阵，并已在支持 Python 3.15 无 GIL 的发行版中跟进 `abi3.abi3t` 双标签轮子。
- **Pydantic V2（`pydantic-core` 数据校验引擎）**：作者 Samuel Colvin 将核心校验与序列化逻辑用约 3 万行 Rust 重写为 `pydantic-core`，经由 PyO3 与定制 Rust JSON 解析器 `jiter` 暴露给 Python，常规校验场景较纯 Python/Cython 的 Pydantic V1 实现 5–20 倍提速；后续同步采纳 PyO3 移除 `GILPool` 的 `Bound` API 又额外收获了显著加速。

### 4.3 跨语言扩展选型决策树

面对具体业务或基础库需求，可按四问决策路径快速定型，优先封堵高危反模式：

![跨语言扩展先判存量资产与调用粒度再定绑定栈与 ABI](assets/20-c-api-abi3-pyo3-extensions/fig-08.svg)

1. **封装存量纯 C 共享库、调用偏粗粒度 → 选 `cffi` API 模式 + `Py_buffer` + `abi3`**：借 C 编译器校验头文件防签名错配，产物小巧，兼通 PyPy。
2. **封装存量现代 C++17 库、涉及高频类方法或张量互操作 → 选 `nanobind` + `nb::ndarray` + `abi3`（或版本绑定 `cp3XXt`）**：削减编译时间与二进制体积，消除 `pybind11` 全局表瓶颈。
3. **全新编写安全关键解析器、协议编解码、数据校验或高并发无 GIL 核心 → 选 `PyO3 (Bound)` + `maturin` + `abi3` / `abi3t`**：以编译期所有权消除常见的手动引用计数泄漏、悬垂指针与缓冲区溢出（循环引用及 `unsafe` FFI 边界除外），直接拥抱 `abi3.abi3t` 最小轮子矩阵。
4. **既有纯 Python / NumPy 科学计算代码需渐进式局部提速且不愿引入 Rust/C++ 工具链 → 选 `Cython` + `typed memoryview`**：严控对外部第三方 C 结构体头文件的隐式布局耦合。
5. **明确规避的反模式**：在高频热循环里逐元素调用 `ctypes`，以及在多分支错误处理路径里手写裸 `Py_INCREF` / `Py_DECREF` 而不借助 RAII 包装。

---

## 第 5 章 · 典型故障与公开事故：只读缓冲覆写、结构体 ABI 崩塌与 FFI 栈溢出

### 5.1 【公开事故】PyCA `cryptography` `CVE-2023-23931`：Buffer 视图缺失可写校验致不可变 `bytes` 原地篡改（2023 年 2 月）

- **时间与组织**：2023 年 2 月 7 日由 Python Cryptographic Authority（PyCA）公开安全通告 `GHSA-w7pp-m8wf-vj6r`（编号 `CVE-2023-23931`），并在 `cryptography 39.0.1`（PR `#8230`）中发布修复[[27]](https://github.com/pyca/cryptography/security/advisories/GHSA-w7pp-m8wf-vj6r)。
- **影响范围与现象**：该缺陷自 `update_into` 在 `cryptography 1.8` 引入起潜伏近六年，波及 `>= 1.8` 且 `< 39.0.1` 的全部版本。当用户将不可变的 Python `bytes` 对象作为输出缓冲区传入 `Cipher.update_into(data, outbuf)` 时，API 未报错，而是直接把 AES 加密结果原地写进不可变 `bytes` 的堆内存[[27]](https://github.com/pyca/cryptography/security/advisories/GHSA-w7pp-m8wf-vj6r)：

```python
# Reproducer from GHSA-w7pp-m8wf-vj6r (cryptography < 39.0.1)
outbuf = b"\x00" * 32
c = ciphers.Cipher(AES(b"\x00" * 32), modes.ECB()).encryptor()
c.update_into(b"\x00" * 16, outbuf)
# outbuf is silently mutated in place to b'\xdc\x95\xc0x\xa2@\x89\x89...'
```

![未校验 PyBUF_WRITABLE 会让 C 扩展原地覆写不可变 bytes](assets/20-c-api-abi3-pyo3-extensions/fig-09.svg)

- **根因**：Python 的 `bytes` 实现 PEP 3118 Buffer Protocol，但将 `Py_buffer.readonly` 置为 1。`update_into` 底层通过 FFI / Buffer 接口获取输出缓冲裸指针时，未向导出方请求 `PyBUF_WRITABLE`（也未检查 `view.readonly == 0`），把只读内存当成可写输出交给 OpenSSL 覆写[[6]](https://github.com/python/cpython/blob/v3.15.3/Include/pybuffer.h)[[27]](https://github.com/pyca/cryptography/security/advisories/GHSA-w7pp-m8wf-vj6r)。在 CPython 中，被覆写的 `bytes` 可能正被驻留复用、或已作为 `dict` 键缓存了 `ob_shash` 哈希值，原地修改会直接击穿哈希表查找不变量，造成极难追踪的数据错乱。
- **修复与启示**：`cryptography 39.0.1` 补齐可写性强制校验，对传入不可变缓冲立刻抛出 `TypeError`。所有面向写出的原生扩展，在调用 `PyObject_GetBuffer(obj, &view, PyBUF_WRITABLE)` 时都应以内核标志位兜底，切勿先以 `PyBUF_SIMPLE` 取回指针再假定其可写。

### 5.2 【公开事故】NumPy 2.0 `PyArray_Descr` 布局变更触发全生态二进制 ABI 崩塌（2024 年 6 月起）

- **时间与组织**：2024 年 6 月 16 日 NumPy 正式发布 2.0.0（自 2006 年 1.0 以来首次主版本 ABI 破坏），官方《For downstream package authors》给出专项 ABI 迁移警示，下游受影响库（包括 `pandas`、`scipy`、`scikit-learn` 与 Explosion 的 `spaCy` 等）在 2024 至 2026 年间反复遭遇用户环境导入崩溃（例如 `explosion/spaCy#13985` 于 2026 年 6 月仍有复现报告）[[28]](https://numpy.org/doc/stable/dev/depending_on_numpy.html)[[29]](https://github.com/explosion/spaCy/issues/13985)。
- **线上现象**：升级至 `numpy >= 2.0` 的环境里，一旦导入仍使用 NumPy 1.x 头文件预编译的 C/Cython 扩展轮子，模块加载即抛出标志性异常[[29]](https://github.com/explosion/spaCy/issues/13985)：

```text
ValueError: numpy.dtype size changed, may indicate binary incompatibility.
Expected 96 from C header, got 88 from PyObject
```

- **根因**：NumPy 2.0 为支持可变长字符串等新特性调整了核心结构体 `PyArray_Descr`（即 `numpy.dtype`）的 C 内存布局与字节尺寸；而历史上大量未锁定 `numpy<2.0` 上界依赖的 Cython 扩展在编译期把旧头文件里的 `sizeof(PyArray_Descr)` 直接编进了模块初始化校验代码（并在 C 层直访结构体偏移）[[28]](https://numpy.org/doc/stable/dev/depending_on_numpy.html)。当 `pip`/`uv` 将新 `numpy 2.x` 与旧下游预编译轮子拼装进同一环境，运行期 `PyObject` 实际尺寸与编译期预期发生 96 B vs 88 B 冲突，立即中断导入。
- **修复与启示**：NumPy 2.0 采用不对称兼容策略——用 NumPy 2.x 头文件编译的轮子借助新兼容层与 `NPY_TARGET_VERSION` 可向下运行在 NumPy 1.xx 上，反之用 1.xx 编译的轮子永远无法运行在 2.0+ 上[[28]](https://numpy.org/doc/stable/dev/depending_on_numpy.html)。这场席卷全生态的 ABI 地震，正是 CPython 坚决推进 PEP 697 负 `basicsize` 与 PEP 803 全不透明 `PyObject` 的最好注脚：任何跨库暴露非不透明 C 结构体大小的契约，终将在下一次大演进时以全生态重编偿还技术债。

### 5.3 【公开事故】CPython `ctypes` `CVE-2021-3177`：`PyCArg_repr` 无界 `sprintf` 引发栈缓冲区溢出（2021 年 1 月）

- **时间与组织**：2021 年 1 月 16 日由安全研究员 Jordy Zomer 向 CPython 提交 `bpo-42938`（现 GitHub `python/cpython#87104`），2021 年 1 月 19 日公开编号 `CVE-2021-3177`（NVD CVSS v3 评分 9.8 Critical），两天内合入修复并随 Python 3.6.13、3.7.10、3.8.8、3.9.2 及 3.10.0 发布[[30]](https://github.com/python/cpython/issues/87104)。
- **现象与最小复现**：在受影响的 Python 3.x（至 3.9.1）中，只要将极大浮点数传入 `ctypes` 参数包装并触发 `repr()`，进程即因栈缓冲区溢出崩溃（开启 fortify 时直接中止）[[30]](https://github.com/python/cpython/issues/87104)：

```python
from ctypes import c_double
repr(c_double.from_param(1e300))
# Vulnerable Python <= 3.9.1: *** buffer overflow detected ***: terminated
```

- **根因**：旧版 `Modules/_ctypes/callproc.c` 的 `PyCArg_repr()` 使用固定栈数组配合无长度上限的 `sprintf(buffer, "<cparam '%c' (%f)>", self->tag, self->value.d)` 格式化 `double`；`%f` 将 `1e300` 展开为超过 300 位十进制数字，直接写穿固定栈帧，在接收外部浮点输入并转交 `ctypes` 的 Web 服务中构成远程代码执行风险[[30]](https://github.com/python/cpython/issues/87104)。
- **修复与启示**：CPython 3.15.3 源码 `Modules/_ctypes/callproc.c` 第 545–553 行已彻底弃用固定栈缓冲与 `sprintf`，改由 `PyFloat_FromDouble()` 构造安全 Python 浮点对象并交 `PyUnicode_FromFormat("<cparam '%s' (%R)>", self->tag, f)` 动态格式化，最后立即 `Py_DECREF(f)`[[12]](https://github.com/python/cpython/blob/v3.15.3/Modules/_ctypes/callproc.c)。这一高危漏洞直观提示：即便在 CPython 标准库自家 C 扩展里，手工管理固定缓冲区与字符串格式化同样防不胜防；面向不可信外部输入的新增原生解析逻辑，应优先选用带边界检查的 Rust（`PyO3`）而非裸 C。

### 5.4 【示意】4 核实时特征网关的逐条 `ctypes` 边界税与异常分支计数泄漏 OOM 算例

以下为按机制构造的示意场景，数字为算例（全部由 `calc/20.py` 复算产出），不对应任何真实公司。

某部署在 4 核、4 GiB 内存上限（基线常驻 800.0 MiB，剩余可用堆余量 3,200.0 MiB）容器内的在线特征网关，稳态流量 2,000 req/s；每请求需处理 250 条小特征记录（合计 500,000 records/s）并把一块 4.0 MiB `float32` 向量缓冲（1,048,576 个元素）送入原生 C/Rust 算子评分；其中 0.5% 的畸形输入请求（10.0 req/s）会命中参数校验异常早退分支。对比两种实现方案：

| 对比维度（`calc/20.py`） | 方案 A：逐条 `ctypes` + `list[float]` 装箱 + 手写 C 释放 | 方案 B：批量 `PyO3 (Bound)` + `abi3t` + `Py_buffer` 零拷贝 |
|---|---|---|
| 单请求跨界调用次数与边界税 | 250 次 × 380 ns = 95.0 µs/req | 1 次批量 × 25 ns = 0.025 µs/req（边界提速 3,800.0 倍） |
| 仅跨界 FFI 消耗的每秒 CPU | 190.0 ms/s（白耗 19.0% 单核） | 0.05 ms/s（可忽略） |
| 单并发请求 4.0 MiB 向量内存 | 装箱为 `list[float]` 膨胀至 32.0 MiB（8.0 倍） | 80 B `Py_buffer` 视图，0 B 拷贝，维持 4.0 MiB |
| 0.5% 异常分支内存行为 | C 侧早退漏 1 次 `PyBuffer_Release`/`Py_DECREF`：每秒漏 10.0 × 4.0 = 40.0 MiB/s（2.34 GiB/min） | Rust `Drop` 确定性释放 `PyBuffer` 与 `Bound`，泄漏速率 0.0 MiB/s |
| 容器 3,200.0 MiB 余量耗尽时间 | 仅 80.0 秒即触发容器 OOMKilled | 稳定运行无增长 |

该算例把跨界工程中最常见的三类失误集中在同一张对照表里：高频逐条调用把 95.0 µs 浪费在 `libffi` 拆装包上；把 4.0 MiB 向量装箱成 Python `list[float]` 制造 8.0 倍内存放大；而 C 扩展里一个仅占 0.5% 流量的异常早退分支，只要漏掉一次 `PyBuffer_Release()` 或 `Py_DECREF()`，就会把 4.0 MiB 底层导出对象永久钉在堆里，短短 80.0 秒打爆整台 4 GiB 容器。改为批量 `PyO3` + `Py_buffer` 后，三类瓶颈一次性归零。

---

## 第 6 章 · Runbook：C/C++/Rust 扩展 ABI 验收、Buffer 安全与泄漏治理

- [ ] **CI 强制扫描 `abi3` / `abi3t` 符号纯洁性**：构建出 `.abi3.so` 或 `.abi3t.so` 后运行 `abi3audit --strict dist/*.whl` 及 `nm -D <ext>.so | grep -E "Py_INCREF|_Py_"`；若检出未登记在目标版本 `Misc/stable_abi.toml` 中的符号或非预期私有 `_Py_*` 符号，直接阻断发版[[11]](https://github.com/python/cpython/blob/v3.15.3/Misc/stable_abi.toml)[[20]](https://docs.python.org/3/c-api/stable.html)。
- [ ] **验证 `abi3t` 编译宏与 `PyABIInfo` 运行时双构建加载**：在头文件引入后临时校验 `#if Py_TARGET_ABI3T+0 < 0x030f0000` 并确认 `PySlot` 表包含 `Py_mod_abi` 与 `Py_mod_gil`[[1]](https://github.com/python/cpython/blob/v3.15.3/Include/pyabi.h)[[4]](https://github.com/python/cpython/blob/v3.15.3/Include/modsupport.h)；CI 同时用标准 `python3.15` 与无 GIL `python3.15t` 执行 `import <ext>; assert not sys._is_gil_enabled()`（在 `3.15t` 下），双通过率要求 100%。
- [ ] **核查 `PyObject_GetTypeData` 子类化越界风险**：对所有启用 PEP 697 负 `basicsize` 且带 `Py_TPFLAGS_BASETYPE` 的类型，全局检索 `PyObject_GetTypeData(.*Py_TYPE\(`；凡传入 `Py_TYPE(obj)` 一律改传确切基类 `cls`，并编写定义 `__slots__` 的 Python 子类单测覆盖读写路径[[22]](https://docs.python.org/3/howto/abi3t-migration.html)。
- [ ] **审计所有写缓冲入口的 `PyBUF_WRITABLE` 校验**：扫描扩展源码中全部 `PyObject_GetBuffer`、Cython `memoryview` 与 PyO3 `PyBuffer` 写入点，要求写路径显式传入 `PyBUF_WRITABLE`（或校验 `readonly == 0`）；为每个写接口增加传入 `bytes` 与只读 `memoryview(b"...")` 的负向测试，预期 100% 抛出 `TypeError` 或 `BufferError`[[6]](https://github.com/python/cpython/blob/v3.15.3/Include/pybuffer.h)[[27]](https://github.com/pyca/cryptography/security/advisories/GHSA-w7pp-m8wf-vj6r)。
- [ ] **测试 `bytearray` 导出期并发扩容与释放回零**：在 C/Rust 扩展持有 `Py_buffer` 期间尝试对同一 `bytearray` 执行 `append()`，确认立即触发 `BufferError`；扩展返回后再次执行 `append()`，确认 `ob_exports` 已归 0 且不再阻塞，防止异常路径遗漏 `PyBuffer_Release()`[[8]](https://github.com/python/cpython/blob/v3.15.3/Objects/memoryobject.c)。
- [ ] **检查放锁区间零 CPython API 调用**：对 C/C++ 源码中每对 `Py_BEGIN_ALLOW_THREADS` / `Py_END_ALLOW_THREADS` 区块（及 Cython `with nogil:`）执行静态审阅与 Debug 构建回归，确认区内零 `PyObject *` 读写、零 `Py_DECREF`、零 `PyErr_*` 且无嵌套放锁；早退分支统一先 `Py_BLOCK_THREADS` 再设异常[[7]](https://github.com/python/cpython/blob/v3.15.3/Include/ceval.h)。
- [ ] **用 Debug Python 跑引用计数泄漏压力回归**：使用编译带 `--with-pydebug` 的解释器对扩展的正常路径与全部错误早退路径连续循环执行 10,000 次，比对循环前后的 `sys.gettotalrefcount()`；允许阈值增量 `delta == 0`（首次预热后稳态零增长），任何持续正漂移均视为阻断发布级泄漏。
- [ ] **开启 AddressSanitizer / UndefinedBehaviorSanitizer 跑跨界模糊测试**：在 CI 使用 `-fsanitize=address,undefined` 编译 C/C++ 扩展（Rust 侧执行 `cargo test` 配合 Miri / ASan），针对畸形输入、零长缓冲、负步长切片、超大浮点（如 `1e300`）与非连续张量运行至少 60 秒模糊测试，要求 0 例越界读写、UAF 或栈溢出[[30]](https://github.com/python/cpython/issues/87104)。
- [ ] **锁定第三方 C ABI 依赖版本边界并验证二进制兼容**：若扩展直接链接 NumPy、Arrow 或 OpenSSL 等外部 C ABI，在 `pyproject.toml` 明确声明构建期与运行期主版本约束（如按 NumPy 2.x 编译以向下兼容 1.xx，或对未适配 2.x 的旧包显式加 `numpy<2`）[[28]](https://numpy.org/doc/stable/dev/depending_on_numpy.html)；在最低与最高支持依赖版本矩阵中实测导入，零 `size changed` 异常。
- [ ] **压测跨界粒度并收口逐元素调用反模式**：用 `py-spy` 或 Python 3.15 `profiling.sampling` 采样热路径，若原生扩展调用频率超过 100,000 次/秒且单次函数内部纯计算耗时低于 1 µs，评估将循环下沉为批量向量/`Py_buffer` 接口，把边界调用税压低至总 CPU 时间的 5% 以下。
- [ ] **审计 C 扩展异常转换与 Rust `panic` 防逃逸**：确认 C++ 绑定层全部入口捕获 `std::exception` 与 `...` 转为 Python 异常，Rust 绑定采用 PyO3 默认 `catch_unwind`（不开启破坏边界捕获的 `panic = "abort"` 除非明确知晓代价），并在单测中注入触发越界/除零的用例验证解释器仅抛出 Python 异常而非 `SIGABRT` 宕机。
- [ ] **发布前校验 Wheel 标签与动态库自包含度**：在 Linux 运行 `auditwheel show dist/*.whl`、macOS 运行 `delocate-listdeps dist/*.whl`、Windows 运行 `delvewheel show dist/*.whl`，确认 `abi3` / `abi3t` / `cp315t` 标签与预期一致，无意外链接宿主机私有动态库（`libpython3.15.so` 在 Linux `manylinux` 轮子中通常不硬链接），并在干净最小容器内离线安装验收通过。

---

## 延伸阅读

- **本书相邻篇目**：
  - [PY-01｜对象与容器｜PyObject、PyTypeObject、属性查找与描述符协议](./01-pyobject-type-descriptor.md) — `PyObject` 与 `PyTypeObject` 底层内存布局及槽位分派基础。
  - [PY-08｜编译与虚拟机｜函数对象、闭包 Cell、绑定方法与 Vectorcall 协议](./08-functions-closures-vectorcall.md) — PEP 590 `vectorcall` 如何削减 C 扩展调用的参数元组与字典装箱税。
  - [PY-13｜并发与并行｜GIL 演化、PEP 703 Free-Threading 与子解释器](./13-gil-free-threading-subinterp.md) — `Py_MOD_GIL_NOT_USED` 声明缺失触发 `INT_MAX` 永久回退与子解释器 `PyGILState` 死锁机制。
  - [PY-14｜并发与并行｜无 GIL 内部基石：偏向引用计数、QSBR 与细粒度临界区](./14-brc-qsbr-critical-sections.md) — `Py_BEGIN_CRITICAL_SECTION` 死锁规避栈与 `ob_mutex` 底层实现。
  - [PY-16｜内存与回收｜引用计数、永生对象、弱引用与析构陷阱](./16-refcount-immortal-weakref.md) — PEP 683 永生对象如何兼容旧版 `abi3` 扩展的引用计数增减。
  - [PY-19｜生态、扩展与诊断｜import 系统、模块锁死锁、冻结模块与 PEP 810 延迟导入](./19-import-system-lazy-imports.md) — 动态扩展加载器与多阶段初始化在 `importlib` 中的完整调用链。
  - [PY-21｜生态、扩展与诊断｜打包、Wheel 二进制生态、venv 与现代解析器（pip / uv）](./21-packaging-wheel-venv-uv.md) — `manylinux` / `musllinux`、`abi3`/`abi3t` Wheel 标签匹配与 `uv` 现代构建生态。
- **兄弟系列在线对照**：
  - [Rust 源码长卷](https://zyaochen.github.io/rust-source-scroll/) — 对照 Rust 所有权、生命周期与 FFI 安全抽象如何支撑 `PyO3` 零泄漏跨界。
  - [Go 源码长卷](https://zyaochen.github.io/go-source-scroll/) — 对照 CGO 跨栈切换代价与 Go 运行时同原生 C 互操作的取舍。
  - [SRE-Runtime](https://zyaochen.github.io/sre-runtime/) — 生产容器 RSS 监控、原生内存泄漏排查与服务级 OOM 治理视角。

## 参考文献

[1] CPython Core Developers. CPython 3.15.3 `Include/pyabi.h` (2026) [https://github.com/python/cpython/blob/v3.15.3/Include/pyabi.h](https://github.com/python/cpython/blob/v3.15.3/Include/pyabi.h)

[2] CPython Core Developers. CPython 3.15.3 `Include/object.h` (2026) [https://github.com/python/cpython/blob/v3.15.3/Include/object.h](https://github.com/python/cpython/blob/v3.15.3/Include/object.h)

[3] CPython Core Developers. CPython 3.15.3 `Include/refcount.h` (2026) [https://github.com/python/cpython/blob/v3.15.3/Include/refcount.h](https://github.com/python/cpython/blob/v3.15.3/Include/refcount.h)

[4] CPython Core Developers. CPython 3.15.3 `Include/modsupport.h` (2026) [https://github.com/python/cpython/blob/v3.15.3/Include/modsupport.h](https://github.com/python/cpython/blob/v3.15.3/Include/modsupport.h)

[5] CPython Core Developers. CPython 3.15.3 `Include/slots.h` (2026) [https://github.com/python/cpython/blob/v3.15.3/Include/slots.h](https://github.com/python/cpython/blob/v3.15.3/Include/slots.h)

[6] CPython Core Developers. CPython 3.15.3 `Include/pybuffer.h` (2026) [https://github.com/python/cpython/blob/v3.15.3/Include/pybuffer.h](https://github.com/python/cpython/blob/v3.15.3/Include/pybuffer.h)

[7] CPython Core Developers. CPython 3.15.3 `Include/ceval.h` (2026) [https://github.com/python/cpython/blob/v3.15.3/Include/ceval.h](https://github.com/python/cpython/blob/v3.15.3/Include/ceval.h)

[8] CPython Core Developers. CPython 3.15.3 `Objects/memoryobject.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Objects/memoryobject.c](https://github.com/python/cpython/blob/v3.15.3/Objects/memoryobject.c)

[9] CPython Core Developers. CPython 3.15.3 `Python/dynload_shlib.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Python/dynload_shlib.c](https://github.com/python/cpython/blob/v3.15.3/Python/dynload_shlib.c)

[10] CPython Core Developers. CPython 3.15.3 `Python/modsupport.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Python/modsupport.c](https://github.com/python/cpython/blob/v3.15.3/Python/modsupport.c)

[11] CPython Core Developers. CPython 3.15.3 `Misc/stable_abi.toml` (2026) [https://github.com/python/cpython/blob/v3.15.3/Misc/stable_abi.toml](https://github.com/python/cpython/blob/v3.15.3/Misc/stable_abi.toml)

[12] CPython Core Developers. CPython 3.15.3 `Modules/_ctypes/callproc.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Modules/_ctypes/callproc.c](https://github.com/python/cpython/blob/v3.15.3/Modules/_ctypes/callproc.c)

[13] Martin von Löwis. PEP 384 – Defining a Stable ABI (2009) [https://peps.python.org/pep-0384/](https://peps.python.org/pep-0384/)

[14] Petr Viktorin. PEP 652 – Maintaining the Stable ABI (2021) [https://peps.python.org/pep-0652/](https://peps.python.org/pep-0652/)

[15] Petr Viktorin. PEP 697 – Limited C API for Extending Opaque Types (2022) [https://peps.python.org/pep-0697/](https://peps.python.org/pep-0697/)

[16] Petr Viktorin. PEP 793 – PyModExport: A new entry point for C extension modules (2025) [https://peps.python.org/pep-0793/](https://peps.python.org/pep-0793/)

[17] Petr Viktorin, Nathan Goldbaum. PEP 803 – "abi3t": Stable ABI for Free-Threaded Builds (2025) [https://peps.python.org/pep-0803/](https://peps.python.org/pep-0803/)

[18] Petr Viktorin. PEP 820 – PySlot: Unified slot system for the C API (2025) [https://peps.python.org/pep-0820/](https://peps.python.org/pep-0820/)

[19] Travis Oliphant, Carl Banks. PEP 3118 – Revising the buffer protocol (2006) [https://peps.python.org/pep-3118/](https://peps.python.org/pep-3118/)

[20] Python Documentation. C API and ABI Stability (2026) [https://docs.python.org/3/c-api/stable.html](https://docs.python.org/3/c-api/stable.html)

[21] Python Documentation. What's New In Python 3.15 (2026) [https://docs.python.org/3/whatsnew/3.15.html](https://docs.python.org/3/whatsnew/3.15.html)

[22] Python Documentation. Migrating to Stable ABI for free threading (`abi3t`) (2026) [https://docs.python.org/3/howto/abi3t-migration.html](https://docs.python.org/3/howto/abi3t-migration.html)

[23] Apache Arrow Documentation. The Arrow PyCapsule Interface (2026) [https://arrow.apache.org/docs/format/CDataInterface/PyCapsuleInterface.html](https://arrow.apache.org/docs/format/CDataInterface/PyCapsuleInterface.html)

[24] Wenzel Jakob. nanobind Documentation: Benchmarks (2026) [https://nanobind.readthedocs.io/en/latest/benchmark.html](https://nanobind.readthedocs.io/en/latest/benchmark.html)

[25] David Hewitt (PyO3). Issue #3382: Upcoming changes to PyO3's API in 0.21 (2023) [https://github.com/PyO3/pyo3/issues/3382](https://github.com/PyO3/pyo3/issues/3382)

[26] Paul Kehrer, Alex Gaynor (PyCA). The State of OpenSSL for pyca/cryptography (2026) [https://cryptography.io/en/latest/statements/state-of-openssl/](https://cryptography.io/en/latest/statements/state-of-openssl/)

[27] Python Cryptographic Authority (PyCA). Security Advisory GHSA-w7pp-m8wf-vj6r (CVE-2023-23931): Cipher.update_into can corrupt memory if passed an immutable python object (2023) [https://github.com/pyca/cryptography/security/advisories/GHSA-w7pp-m8wf-vj6r](https://github.com/pyca/cryptography/security/advisories/GHSA-w7pp-m8wf-vj6r)

[28] NumPy Developers. For downstream package authors: ABI compatibility & NumPy 2.0-specific advice (2024–2026) [https://numpy.org/doc/stable/dev/depending_on_numpy.html](https://numpy.org/doc/stable/dev/depending_on_numpy.html)

[29] Explosion (spaCy). Issue #13985: ValueError: numpy.dtype size changed, may indicate binary incompatibility (2026) [https://github.com/explosion/spaCy/issues/13985](https://github.com/explosion/spaCy/issues/13985)

[30] Jordy Zomer & CPython Core Developers. Issue #87104 (CVE-2021-3177): ctypes double representation buffer overflow (2021) [https://github.com/python/cpython/issues/87104](https://github.com/python/cpython/issues/87104)

---

上一篇：[PY-19｜生态、扩展与诊断｜import 系统、模块锁死锁、冻结模块与 PEP 810 延迟导入](./19-import-system-lazy-imports.md) · [目录](./README.md) · 下一篇：[PY-21｜生态、扩展与诊断｜打包、Wheel 二进制生态、venv 与现代解析器（pip / uv）](./21-packaging-wheel-venv-uv.md)
