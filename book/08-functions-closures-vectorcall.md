# PY-08｜编译与虚拟机｜函数对象、闭包 Cell、绑定方法与 Vectorcall 协议

> **一句话**：CPython 3.15 把函数拆为编译期共享的不可变代码体（`PyCodeObject`）与 `def` 执行期装配的运行时壳层（`PyFunctionObject`），以共享 `PyCellObject` 承载词法闭包，用 PEP 590 Vectorcall 与 Python 3.11+ 帧内联消解调用期临时容器分配，并用 `LOAD_ATTR_METHOD` 与 `LOAD_SUPER_ATTR_METHOD` 把方法与零参数 `super()` 推入零分配快路径。
>
> 🎯 **这篇文档解决什么问题**：讲清 `def` 定义期求值默认参数如何埋下可变对象污染与 `exec()` 远程代码执行漏洞，讲清修改 `__defaults__`/`__code__` 为何触发 Stop-The-World 并使 `func_version` 永久失活，讲清 `PyCellObject` 间址如何同时制造循环延迟绑定与回调内存钉死，讲清 PEP 590 `PY_VECTORCALL_ARGUMENTS_OFFSET`、`METH_FASTCALL`、`LOAD_ATTR_METHOD` 与 `__classcell__` 魔术单元的源码边界，并给出可复算的分配与内存模型、三起公开事故复盘与 12 条上线检查项。
>
> 使用方式：适合排查热路径函数调用开销、改造旧式 `METH_VARARGS` C 扩展、诊断回调闭包的内存留存，以及编写自定义元类与类装饰器的工程师。文中源码锚定 CPython 3.15.3，公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

- **结论 1（函数拆层与定义期求值代价）**：LP64 标准构建下，`Include/cpython/funcobject.h` 的 `PyFunctionObject` 含 16 B GC 头共占 168 B[[1]](https://github.com/python/cpython/blob/v3.15.3/Include/cpython/funcobject.h)。`def` 执行期先于外层栈帧求值默认参数与装饰器，再经 `MAKE_FUNCTION` 与 `SET_FUNCTION_ATTRIBUTE` 写入 `func_defaults` 与 `func_kwdefaults`[[12]](https://github.com/python/cpython/blob/v3.15.3/Python/bytecodes.c)[[13]](https://github.com/python/cpython/blob/v3.15.3/Python/ceval.c)。这一早期求值契约令可变默认参数在多次调用间共享同一实例（如 ComfyUI 模型加载配置串扰[[26]](https://github.com/Comfy-Org/ComfyUI/issues/11657)），也令 Langflow 用 `exec()` 校验外部 `def` 时直接触发无鉴权远程代码执行（CVE-2025-3248，CVSS 9.8）[[24]](https://nvd.nist.gov/vuln/detail/CVE-2025-3248)[[25]](https://github.com/advisories/GHSA-rvqx-wpfh-mfx7)。
- **结论 2（`func_version` 单向失活不可逆）**：CPython 3.15.3 为每个 `PyCodeObject` 分配单调递增的 32 位 `co_version`（起始值 `FUNC_VERSION_FIRST_VALID = 2`），在 `MAKE_FUNCTION` 时写入 `func_version` 并登记到 4096 槽 `func_version_cache`[[2]](https://github.com/python/cpython/blob/v3.15.3/Objects/funcobject.c)[[4]](https://github.com/python/cpython/blob/v3.15.3/Objects/codeobject.c)。一旦在运行期改写 `__code__`、`__defaults__`、`__kwdefaults__` 或 `PyFunction_SetVectorcall()`，`Objects/funcobject.c` 会执行 `_PyEval_StopTheWorld()`、作废 Tier 2 依赖并将 `func_version` 永久写为 `FUNC_VERSION_CLEARED`（1），此后该函数全部调用点退回非特化慢路径。
- **结论 3（闭包 `PyCellObject` 间址的双刃剑）**：PEP 227 确立的扁平闭包由 `Objects/cellobject.c` 中 40 B 的 `PyCellObject` 实现[[5]](https://github.com/python/cpython/blob/v3.15.3/Objects/cellobject.c)[[14]](https://peps.python.org/pep-0227/)。单 Cell 闭包外壳（函数 168 B + 1 元组 56 B + Cell 40 B）合计 264 B；循环内构造的多个内层函数共享同一 `PyCellObject`，`STORE_DEREF` 每轮覆写 `ob_ref` 导致延迟绑定[[27]](https://github.com/PyCQA/flake8-bugbear/issues/263)；而长生命周期回调若直接捕获 256 KiB 请求载荷，10,000 个回调即可钉死 2,502.52 MiB（2.44 GiB），提前提取 64 B 标识串则压降至 3.13 MiB（节省 99.88%）。
- **结论 4（PEP 590 与 3.11 帧内联抹平临时装箱抖动）**：经典 `tp_call` 路径（`_PyObject_MakeTpCall`）在 2 位置 + 2 关键字参数调用下每次分配 64 B 元组与 184 B 字典，1,000 万次调用产生 2,365.11 MiB（2.31 GiB）堆抖动[[6]](https://github.com/python/cpython/blob/v3.15.3/Objects/call.c)。PEP 590 Vectorcall（`METH_FASTCALL` + `PY_VECTORCALL_ARGUMENTS_OFFSET` 原位前插 `args[-1]`）与 Python 3.11+ `CALL_PY_EXACT_ARGS` 帧内联（免 C 栈递归直拷至连续 `_PyInterpreterFrame`）将临时容器分配压至 0 B[[18]](https://peps.python.org/pep-0590/)[[22]](https://docs.python.org/3/whatsnew/3.11.html)。
- **结论 5（零分配方法调用与 `__classcell__` 契约）**：常规 `obj.m()` 借 `Py_TPFLAGS_METHOD_DESCRIPTOR` 与 `LOAD_ATTR_METHOD_*` 跳过 64 B `PyMethodObject` 分配[[10]](https://github.com/python/cpython/blob/v3.15.3/Objects/object.c)；Python 3.12+ `LOAD_SUPER_ATTR_METHOD` 进一步跳过 56 B `superobject` 与 64 B 绑定方法（每千万次省 1,144.41 MiB）[[11]](https://github.com/python/cpython/blob/v3.15.3/Objects/typeobject.c)[[23]](https://docs.python.org/3/whatsnew/3.12.html)。但其底层依赖 `__classcell__` 在 `type.__new__` 中先于类装饰器填充定义类——元类漏传该键（Django PR `#7653`）[[28]](https://github.com/django/django/pull/7653) 或编译器用装饰器返回值覆写该单元（Cython PR `#7722`）[[30]](https://github.com/cython/cython/pull/7722)，都会令 `super()` 报错或无限递归。

本篇沿全书四维展开：结构维度拆解 `PyFunctionObject`、`PyCodeObject`、`PyCellObject`、`PyMethodObject`、`PyCFunctionObject` 与 `superobject` 的 LP64 字节布局；时序维度追踪 `def` 装配、`func_version` 失活、Vectorcall `args[-1]` 原位前插、帧内联与 `__classcell__` 全链路；成本维度借 `calc/08.py` 量化千万次调用堆抖动、闭包内存钉死与 4 Worker 规则引擎 CPU 占比；演进维度串联 PEP 227 / 3104 / 3135 / 573 / 590 / 659 / 671 的替换链，并以三起公开事故与 12 条 Runbook 收口。

![CPython 函数调用从元组装箱走向帧内联的四代演进](assets/08-functions-closures-vectorcall/fig-01.svg)

| 章节 | 回答的线上问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | `def` 为何串改默认参数，热改函数属性为何拖慢全局 | `PyFunctionObject` / `PyCodeObject`、`SET_FUNCTION_ATTRIBUTE`、`func_version` | `dis.dis`、Ruff `B006` |
| 第 2 章 | 循环 `lambda` 为何全读末值，回调为何把 RSS 推高数百倍 | `PyCellObject`、`MAKE_CELL`、`COPY_FREE_VARS`、`LOAD_DEREF` | `fn.__closure__`、`tracemalloc`、Ruff `B023` |
| 第 3 章 | C 扩展与 Python 互调开销从哪来，3.11+ 帧内联省下了什么 | PEP 590 Vectorcall、`ARGUMENTS_OFFSET`、`CALL_PY_EXACT_ARGS` | `dis.dis(..., adaptive=True)`、Tachyon |
| 第 4 章 | `obj.m()` 与 `super().m()` 如何零分配，元类为何弄坏 `super()` | `LOAD_ATTR_METHOD_*`、`PyMethodObject` 池、`__classcell__`、`LOAD_SUPER_ATTR` | `sys.getsizeof`、`dis.dis` |
| 第 5 章 | 真实项目在默认参数、元类 `super()` 与编译类单元踩过哪些坑 | Langflow CVE-2025-3248、Django `#7653`、Cython `#7722` 与 4 Worker 算例 | `ast.parse`、元类单测、`calc/08.py` |
| 第 6 章 | 上线前与故障时如何用量化门槛守住调用性能与语义正确性 | 12 条覆盖 B006/B023、特化命中、闭包留存、`METH_FASTCALL` 与 `__classcell__` 的检查项 | `ruff`、`dis`、`objgraph`、`memray` |

---

## 第 1 章 · 函数对象的双层结构：代码体、壳层、默认参数与版本号

### 1.1 `PyCodeObject` 与 `PyFunctionObject` 的职责切分

CPython 把“函数”严格拆分为两类一等对象：`PyCodeObject`（`__code__`）是编译器为源码里每一段 `def` 或 `lambda` 生成的唯一不可变模板，存入外层代码对象的 `co_consts`；`PyFunctionObject`（`function`）则是每次执行 `def` 或 `lambda` 时在堆上新造的运行时壳层[[1]](https://github.com/python/cpython/blob/v3.15.3/Include/cpython/funcobject.h)[[3]](https://github.com/python/cpython/blob/v3.15.3/Include/cpython/code.h)。若循环体里写了一个内层 `def` 并跑一万次，CPython 始终共享同一份 `PyCodeObject`，但会分配一万个彼此独立的 `PyFunctionObject`，分别挂载当次执行捕获的默认参数、闭包元组与全局命名空间。

对照 `Include/cpython/funcobject.h`，LP64 标准构建下 `PyFunctionObject` 的完整字段布局如下[[1]](https://github.com/python/cpython/blob/v3.15.3/Include/cpython/funcobject.h)：

```c
// Include/cpython/funcobject.h (CPython 3.15.3, LP64)
#define _Py_COMMON_FIELDS(PREFIX) \
    PyObject *PREFIX ## globals;    /* 模块 __dict__ 强引用 */ \
    PyObject *PREFIX ## builtins;   /* 从 globals["__builtins__"] 缓存的 dict */ \
    PyObject *PREFIX ## name;       /* __name__ */ \
    PyObject *PREFIX ## qualname;   /* __qualname__ */ \
    PyObject *PREFIX ## code;       /* PyCodeObject *，即 __code__ */ \
    PyObject *PREFIX ## defaults;   /* NULL 或位置默认参数 tuple */ \
    PyObject *PREFIX ## kwdefaults; /* NULL 或仅关键字默认参数 dict */ \
    PyObject *PREFIX ## closure;    /* NULL 或 PyCellObject 组成的 tuple */

typedef struct {
    PyObject_HEAD                   // 16 B（含前导 16 B PyGC_Head 共 32 B）
    _Py_COMMON_FIELDS(func_)        // 8 个指针 = 64 B
    PyObject *func_doc;             // 8 B: __doc__
    PyObject *func_dict;            // 8 B: __dict__，延迟创建（默认 NULL）
    PyObject *func_weakreflist;     // 8 B: 弱引用链表头
    PyObject *func_module;          // 8 B: 创建时取自 globals["__name__"]
    PyObject *func_annotations;     // 8 B: __annotations__ 字典或 NULL
    PyObject *func_annotate;        // 8 B: PEP 649 延迟注解求值函数 __annotate__
    PyObject *func_typeparams;      // 8 B: PEP 695 泛型参数元组 __type_params__
    vectorcallfunc vectorcall;      // 8 B: PEP 590 快调用入口（默认 _PyFunction_Vectorcall）
    uint32_t func_version;          // 4 B + 4 B 对齐填充 = 8 B: 特化与 Tier 2 版本号
} PyFunctionObject;                 // 结构体 152 B + 16 B PyGC_Head = 168 B
```

与壳层配对的 `PyCodeObject` 定义在 `Include/cpython/code.h` 的 `_PyCode_DEF(SIZE)` 宏中[[3]](https://github.com/python/cpython/blob/v3.15.3/Include/cpython/code.h)。为了把虚拟机热循环高频读取的字段压进同一两条缓存行，CPython 3.15.3 把 `co_consts`、`co_names`、`co_exceptiontable` 与 `co_flags` 紧排在 `PyObject_VAR_HEAD` 后方；其后依次是参数计数、`co_framesize`、`co_nlocalsplus`、平铺所有局部/单元/自由变量名的 `co_localsplusnames`、每槽 1 字节位掩码 `co_localspluskinds`（`CO_FAST_LOCAL = 0x20`、`CO_FAST_CELL = 0x40`、`CO_FAST_FREE = 0x80`）、`co_version` 以及尾部内联变长字节码数组 `co_code_adaptive[]`。`co_varnames`、`co_cellvars` 与 `co_freevars` 退居 `_co_cached` 懒加载缓存，运行时虚拟机只按连续整数索引访问 `frame->localsplus[i]`。

![函数对象拆分为不可变代码体与可变运行时壳层](assets/08-functions-closures-vectorcall/fig-02.svg)

`PyCodeObject` 的哈希与相等比较特意把 `co_name` 与 `co_firstlineno` 纳入字段集，防止编译器常量去重时把不同行号的同构 `lambda` 折叠成同一个代码对象而破坏堆栈行号[[3]](https://github.com/python/cpython/blob/v3.15.3/Include/cpython/code.h)。此外，`Objects/funcobject.c` 在创建与校验函数对象时还埋着三处关键实现[[2]](https://github.com/python/cpython/blob/v3.15.3/Objects/funcobject.c)：

1. **文档串标志位（`CO_HAS_DOCSTRING = 0x4000000`）**：仅当该标志置位时才从 `co_consts[0]` 取 `__doc__`，否则直接指向 `Py_None`，省去无文档函数的常量占位。
2. **延迟引用计数分流（`CO_NESTED` vs `CO_METHOD`）**：`PyFunction_NewWithQualName()` 第 227–236 行检查 `((co_flags & CO_NESTED) == 0) || (co_flags & CO_METHOD)`——对模块顶层函数与类作用域方法（`CO_METHOD = 0x8000000`）开启 `_PyObject_SetDeferredRefcount()` 以减轻多线程引用计数乒乓，却刻意不对普通嵌套闭包开启，确保捕获了外层大对象的闭包能随引用归零立即释放。
3. **跨解释器无状态检查（`_PyFunction_VerifyStateless`）**：配合 Python 3.14+ 子解释器（见 [PY-13](./13-gil-free-threading-subinterp.md)），凡携带非空 `__defaults__`、`__kwdefaults__` 或 `__closure__` 的函数均被拒绝直接无状态重建，从侧面说明默认参数与闭包正是函数对象携带“有状态运行时壳层”的物理载体。

### 1.2 `MAKE_FUNCTION`、定义期求值与可变默认参数陷阱

Python 的 `def` 是可执行语句。执行 `def f(a, buf=[], *, opts={}): ...` 时，字节码顺序完成三步[[12]](https://github.com/python/cpython/blob/v3.15.3/Python/bytecodes.c)[[13]](https://github.com/python/cpython/blob/v3.15.3/Python/ceval.c)：

1. **在外层帧立即求值所有默认参数表达式**：外层先构造 `([],)` 与 `{'opts': {}}`。凡默认参数里含函数调用（如 `ts=time.time()` 或恶意表达式），均在 `def` 执行瞬间运行，与 `f` 之后是否被调用无关。
2. **构造壳层（`MAKE_FUNCTION`）**：压入 `co_consts` 中的 `PyCodeObject`，调 `PyFunction_New(codeobj, GLOBALS())` 并以 `_PyFunction_SetVersion()` 赋版本号。
3. **查偏移表挂载属性（`SET_FUNCTION_ATTRIBUTE`）**：CPython 3.13+ 将旧版多分支拆成独立指令，直接查 `Python/ceval.c` 第 454 行的静态表 `_Py_FunctionAttributeOffsets[]`，将栈顶对象写入 `((char *)func) + offset`：

```c
// Python/ceval.c (CPython 3.15.3)
const size_t _Py_FunctionAttributeOffsets[] = {
    [MAKE_FUNCTION_CLOSURE]     = offsetof(PyFunctionObject, func_closure),
    [MAKE_FUNCTION_ANNOTATIONS] = offsetof(PyFunctionObject, func_annotations),
    [MAKE_FUNCTION_KWDEFAULTS]  = offsetof(PyFunctionObject, func_kwdefaults),
    [MAKE_FUNCTION_DEFAULTS]    = offsetof(PyFunctionObject, func_defaults),
    [MAKE_FUNCTION_ANNOTATE]    = offsetof(PyFunctionObject, func_annotate),
};
```

因此整个函数对象在进程余生只持有一份 `func_defaults` 与一份 `func_kwdefaults`。每次省略默认参数调用 `f(1)` 时，`initialize_locals()` 仅把指针直接拷入新帧 `localsplus`，不克隆对象。函数体若对 `buf` 做原地修改，就会污染此后全部调用。

2026 年 1 月，生成式 AI 工作流引擎 ComfyUI 在 `Comfy-Org/ComfyUI#11657` 报告了这类真实故障[[26]](https://github.com/Comfy-Org/ComfyUI/issues/11657)：`comfy/sd.py`、`comfy/sd1_clip.py` 等加载器在签名里写了 `model_options={}`、`quant_config={}`。当进程先加载带量化参数的 `WanTEModel`（写入 `quant_config={'mixed_ops': True}`），再顺序加载无量化的 `FluxClipModel` 时，前一个模型写入的字典键经 `SDClipModel.__init__.__defaults__` 直接泄漏进第二个模型的初始化逻辑。

PEP 671（Chris Angelico，2021）曾提议增加延迟求值默认参数语法（`def f(x=>[])`）[[20]](https://peps.python.org/pep-0671/)，但截至 Python 3.15 未被采纳。工程上仍以 `None` 或独立私有哨兵 `_MISSING = object()` 配合函数体内惰性构造为标准解法，并在 CI 中启用 Ruff `B006` 拦截可变默认字面量。

### 1.3 `func_version`、4096 槽版本缓存与 STW 永久失活

Python 3.11 落地 PEP 659 自适应特化后[[19]](https://peps.python.org/pep-0659/)，热路径 `CALL` 需要用最低成本核验目标函数的 `__code__`、`__defaults__`、`__kwdefaults__`、`__closure__` 与 `vectorcall` 未曾变动。CPython 3.15.3 在 `Include/internal/pycore_function.h` 为 `func_version` 定义了三段语义[[1]](https://github.com/python/cpython/blob/v3.15.3/Include/cpython/funcobject.h)[[2]](https://github.com/python/cpython/blob/v3.15.3/Objects/funcobject.c)：

- `FUNC_VERSION_UNSET = 0`：刚分配，尚未登记版本。
- `FUNC_VERSION_CLEARED = 1`：关键属性曾被运行期修改，永久不可再特化。
- `FUNC_VERSION_FIRST_VALID = 2`：有效版本起点。每次新建 `PyCodeObject`，`Objects/codeobject.c` 第 561–566 行在 `interp->func_state.mutex` 保护下从 `next_version` 单调递增分配；若 `uint32_t` 在动态生成超 $`4.29 \times 10^9`$ 个代码对象的超长进程中回绕归零，则固定停在 0，此后所有新函数均不再获得特化资格[[4]](https://github.com/python/cpython/blob/v3.15.3/Objects/codeobject.c)。

标准构建下，`_PyFunction_SetVersion()` 同步把 `(func, func_code)` 写入 4096 槽（`FUNC_VERSION_CACHE_SIZE = 1 << 12`）的直映表 `func_version_cache[version % 4096]`，供 Tier 2 仅凭内联缓存里的版本号反查对象。Python 3.12+ 还开放了 `PyFunction_AddWatcher()` 供剖析器与 JIT 订阅六类函数生命周期事件[[23]](https://docs.python.org/3/whatsnew/3.12.html)。

![修改函数关键属性会使 func_version 永久清零](assets/08-functions-closures-vectorcall/fig-03.svg)

然而，运行期改写函数属性的代价极重。查看 `Objects/funcobject.c` 的 `PyFunction_SetDefaults()`、`PyFunction_SetVectorcall()` 与 `func_set_code()`[[2]](https://github.com/python/cpython/blob/v3.15.3/Objects/funcobject.c)：

```c
// Objects/funcobject.c (CPython 3.15.3)
handle_func_event(PyFunction_EVENT_MODIFY_DEFAULTS, func, defaults);
PyInterpreterState *interp = _PyInterpreterState_GET();
_PyEval_StopTheWorld(interp);
func_clear_version(interp, func);   // 写 func->func_version = FUNC_VERSION_CLEARED (1)
PyObject *old_defaults = func->func_defaults;
func->func_defaults = defaults;
_PyEval_StartTheWorld(interp);
```

这两步带来双重惩罚：其一，`handle_func_event()` 立刻调用 `_Py_Executors_InvalidateDependency()` 作废关联的 Tier 2 微操作链，随即 `_PyEval_StopTheWorld()` 暂停同解释器所有线程完成替换，在并发服务中引发停顿尖刺；其二，`func_version` 一旦写入 1（`FUNC_VERSION_CLEARED`），CPython 没有任何路径为该函数重新赋号，哪怕事后改回原值，全部调用点也会在进程余生永久失配 `_CHECK_FUNCTION_VERSION`，丧失 `CALL_PY_EXACT_ARGS` 帧内联优化[[12]](https://github.com/python/cpython/blob/v3.15.3/Python/bytecodes.c)。

---

## 第 2 章 · 词法闭包与 `PyCellObject`：扁平闭包、延迟绑定与内存钉死

### 2.1 PEP 227 扁平闭包与 `PyCellObject` 源码剖面

2001 年 PEP 227（Python 2.1/2.2）引入词法嵌套作用域（特意规定跳过直接外层的 `class` 作用域，避免与动态属性继承冲突），2006 年 PEP 3104（Python 3.0）补齐 `nonlocal` 关键字支持内层重绑定[[14]](https://peps.python.org/pep-0227/)[[15]](https://peps.python.org/pep-3104/)。CPython 采用扁平闭包（Flat Closure）：编译期符号表（`Python/symtable.c`）精确标出被内层引用的外层局部变量，仅将这些逃逸变量升级为单元变量（cellvar），并在内层标记为自由变量（freevar）；未逃逸的普通局部变量仍随外层栈帧弹出立即释放。

每个逃逸变量都装在一个 40 B 的间接容器 `PyCellObject` 里（`Include/cpython/cellobject.h`、`Objects/cellobject.c`）[[5]](https://github.com/python/cpython/blob/v3.15.3/Objects/cellobject.c)：

```c
// Include/cpython/cellobject.h (CPython 3.15.3)
typedef struct {
    PyObject_HEAD         // 16 B（含前导 16 B PyGC_Head 共 32 B）
    PyObject *ob_ref;     // 8 B: 指向真实对象，空单元时为 NULL
} PyCellObject;           // 结构体 24 B + 16 B PyGC_Head = 40 B
```

`PyCellObject` 带有 `Py_TPFLAGS_HAVE_GC` 参与循环垃圾回收；在 Free-Threading 构建下，`PyCell_GET` / `PyCell_SET` 及内部访问函数以每对象临界区（`Py_BEGIN_CRITICAL_SECTION(cell)`）保护 `ob_ref`，防止多线程并发执行 `nonlocal` 写入产生悬垂引用。

实测反汇编一段标准闭包（Python 3.14.7 输出，与 CPython 3.15.3 `Python/bytecodes.c` 第 2368–2450 行一致[[12]](https://github.com/python/cpython/blob/v3.15.3/Python/bytecodes.c)）：

```text
# def outer(x):
#     def inner(y): return x + y
#     return inner
--   MAKE_CELL                0 (x)         # 把参数 x 装入新建的 40 B PyCellObject
     RESUME                   0
     LOAD_FAST_BORROW         0 (x)         # 压入该 PyCellObject 指针（非其内容）
     BUILD_TUPLE              1             # 打包成 56 B 的 1 元组
     LOAD_CONST               0 (<code object inner>)
     MAKE_FUNCTION                          # 创建 168 B PyFunctionObject
     SET_FUNCTION_ATTRIBUTE   8 (closure)   # 写入 inner->func_closure
     STORE_FAST               1 (inner)
     LOAD_FAST_BORROW         1 (inner)
     RETURN_VALUE

# inner(y) 字节码：
--   COPY_FREE_VARS           1             # 从 func_closure[0] 拷入 localsplus[1]
     RESUME                   0
     LOAD_DEREF               1 (x)         # 解引用 PyCellObject->ob_ref
     LOAD_FAST_BORROW         0 (y)
     BINARY_OP                0 (+)
     RETURN_VALUE
```

四条指令勾勒出闭包的完整生命周期：外层入口 `MAKE_CELL` 在堆上分配 40 B 盒子并写回 `localsplus[0]`；外层此后读写全部改走 `STORE_DEREF` / `LOAD_DEREF`；创建内层函数时把盒子指针打包进 `func_closure` 元组；调用内层函数时 `COPY_FREE_VARS` 把 `func_closure` 拷入帧尾 `co_nlocalsplus - co_nfreevars` 起始的自由变量槽，从而令内外两帧透过同一块 `PyCellObject` 共享最新引用。

按 `calc/08.py` 核算单 Cell 闭包的固定外壳尺寸（Python 3.14+ 的 1 元组因新增 8 B `ob_hash` 占 56 B）：

$$
S_{\text{closure,1}} = \underbrace{168\,\text{B}}_{\text{PyFunctionObject}} + \underbrace{56\,\text{B}}_{\text{1-tuple}} + \underbrace{40\,\text{B}}_{\text{PyCellObject}} = 264\,\text{B}
$$

创建 100 万个独立单 Cell 闭包，仅外壳即占 251.77 MiB；若改用无状态函数加 `functools.partial` 或复用实例方法，可显著压缩常驻壳体。

### 2.2 循环变量延迟绑定与长生命周期回调的内存钉死

共享 `PyCellObject` 间址在工程中同时制造语义层的循环延迟绑定与资源层的堆内存钉死。

![闭包靠共享 Cell 间址连接外层栈帧与内层函数](assets/08-functions-closures-vectorcall/fig-04.svg)

第一类问题是循环变量延迟绑定（Late-Binding Closures）。Python 的 `for` 循环不建独立块作用域，循环变量 `i` 属于整个外层帧。循环内构造 `handlers.append(lambda: dispatch(i))` 时，`MAKE_CELL` 仅在外层入口为 `i` 分配唯一一个 `PyCellObject`。循环跑 $`n`$ 轮，`STORE_DEREF` 反复把同一个盒子的 `ob_ref` 覆写至终值 $`n - 1`$；所有 `lambda` 的 `func_closure[0]` 都指向这个盒子，延迟调用执行 `LOAD_DEREF` 时读到的全是终值。2022 年 6 月，Hypothesis 维护者 Zac Hatfield-Dodds 在 `PyCQA/flake8-bugbear#263` 披露团队在生产中踩中此坑，催生了静态规则 `B023`（现同时内置于 `flake8-bugbear` 与 `ruff`）[[27]](https://github.com/PyCQA/flake8-bugbear/issues/263)。工程修复有三条路径：默认参数快照 `lambda i=i: dispatch(i)`（零额外帧但会多出一个可选形参）、`functools.partial(dispatch, i)`（C 实现且无新增闭包 Cell）、以及独立工厂函数 `make_handler(item)`（每轮独立栈帧与独立 Cell，可读性最好）。

第二类问题是长生命周期回调钉死整棵对象图。只要内层回调哪怕只读取外层大对象的一个标量属性（如 `def on_done(): metrics.inc(req.trace_id)`），符号表仍会将整个 `req` 标为自由变量。外层请求返回后，引用链 `registry -> function -> func_closure -> PyCellObject -> req` 会把整份 256 KiB 请求载荷钉死在堆上直至回调注销。按 `calc/08.py` 复算 10,000 个驻留回调的常驻内存差异：

| 捕获策略（`calc/08.py`，$`N = 10,000`$ 个回调） | 单回调壳体 | 单回调被钉对象 | 总常驻内存 | 相对差异 |
|---|---|---|---|---|
| 直接捕获 `req`（256 KiB 报文对象） | 264 B | 262,144 B | 2,502.52 MiB（2.44 GiB） | 基准（800.0× 放大） |
| 提前提取标量 `trace_id`（64 B 字符串） | 264 B | 64 B | 3.13 MiB | 节省 99.88% |

若回调确需在存活前期持有大对象、后期释放，可在闭包内用 `nonlocal` 配合 `del big_obj` 触发 `DELETE_DEREF`（调用 `PyCell_SwapTakeRef(cell, NULL)` 立即断开强引用[[12]](https://github.com/python/cpython/blob/v3.15.3/Python/bytecodes.c)）。

---

## 第 3 章 · 从 `tp_call` 到 PEP 590 Vectorcall 与 Python 3.11+ 帧内联

### 3.1 经典 `tp_call` 的双重装箱税

Python 3.6 之前，CPython 统一经由 `tp_call`（`ternaryfunc(callable, args_tuple, kwargs_dict)`）分发全部可调用对象[[21]](https://docs.python.org/3/c-api/call.html)。调用方每次调用前都得把位置参数装入临时 `PyTupleObject`（LP64 下 0 元组 48 B、2 元组 64 B），若带关键字参数再分配临时 `PyDictObject`（2 键字典 184 B）逐键哈希插入；进入被调方后立即拆箱，返回后再释放。CPython 3.15.3 `Objects/call.c` 第 200–253 行的 `_PyObject_MakeTpCall()` 至今保留着这条慢路径——调用 `PyTuple_FromArray()` 与 `_PyStack_AsDict()` 构造容器，经 `_PyCFunctionWithKeywords_TrampolineCall()` 执行后再 `Py_DECREF`[[6]](https://github.com/python/cpython/blob/v3.15.3/Objects/call.c)。

按 `calc/08.py` 复算 1,000 万次“2 位置 + 2 关键字”调用的临时堆抖动：`tp_call` 每次装箱 $`64 + 184 = 248\,\text{B}`$，累计产生 2,365.11 MiB（2.31 GiB）短命容器；即便仅传 2 个位置参数也产生 610.35 MiB 元组周转。尽管元组缓存池（最大尺寸 20、每档 2000 槽）与字典池（80 槽）吸收了部分系统分配，哈希插入、引用计数与 GC 追踪的 CPU 税依然高企。

### 3.2 PEP 590 Vectorcall 协议与 `ARGUMENTS_OFFSET` 零拷贝前插

2019 年 Mark Shannon 与 Jeroen Demeyer 在 PEP 590 中将内部快速调用定型为公开协议 Vectorcall（3.8 暂行、3.9 正式、3.12 入 Limited API）[[18]](https://peps.python.org/pep-0590/)[[21]](https://docs.python.org/3/c-api/call.html)：

```c
// Include/object.h (CPython 3.15.3)
typedef PyObject *(*vectorcallfunc)(
    PyObject *callable,      // 被调用对象自身
    PyObject *const *args,   // 连续 C 指针数组：[pos_0..pos_{n-1}, kw_val_0..kw_val_{k-1}]
    size_t nargsf,           // 位置参数个数 | 可选最高位 PY_VECTORCALL_ARGUMENTS_OFFSET
    PyObject *kwnames        // NULL 或编译期常量关键字名元组
);
```

对应 `Include/internal/pycore_call.h` 与 `Objects/call.c`，这套协议有三处精巧设计[[6]](https://github.com/python/cpython/blob/v3.15.3/Objects/call.c)[[7]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_call.h)：

1. **按实例可变的 `vectorcallfunc` 指针**：类型在 `tp_flags` 置 `Py_TPFLAGS_HAVE_VECTORCALL`（`1UL << 11`），并用 `tp_vectorcall_offset` 指出实例内的指针偏移。`_PyVectorcall_FunctionInline()` 读出该指针即可分发，允许同一类型按具体实例挂载不同快入口（如 `PyCFunctionObject` 按 `ml_flags` 在创建期一次绑定 `NOARGS` / `O` / `FASTCALL` / `NULL`[[9]](https://github.com/python/cpython/blob/v3.15.3/Objects/methodobject.c)），同时把 `tp_call` 设为标准包装 `PyVectorcall_Call` 保持兼容。
2. **编译期常量 `kwnames` 取代临时字典**：调用 `f(x, y, mode="fast", retry=3)` 时，键名元组 `("mode", "retry")` 存于 `co_consts`，值直接连排在求值栈的位置参数之后，全程 0 B 堆分配；仅当显式传动态 `**kwargs` 字典（`PyObject_VectorcallDict`）时才经 `_PyStack_UnpackDict()` 临时分配 `(1 + nargs + nkwargs)` 数组（多留 1 槽以支持 `ARGUMENTS_OFFSET`）与新 `kwnames` 元组。
3. **最高位 `PY_VECTORCALL_ARGUMENTS_OFFSET` 零拷贝前插 `self`**：`Include/abstract.h` 第 286 行将该位定为 `((size_t)1 << (8 * sizeof(size_t) - 1))`。调用方在 `args[-1]` 预留可写槽位并置位该标志，授权绑定方法（`method_vectorcall`）原位写入 `im_self` 并在返回前恢复原值。

![ARGUMENTS_OFFSET 预留负一槽位零拷贝前插 self](assets/08-functions-closures-vectorcall/fig-06.svg)

核对 `Objects/call.c` 第 832–884 行的 `_PyObject_VectorcallPrepend()`[[6]](https://github.com/python/cpython/blob/v3.15.3/Objects/call.c)：置位偏移标志时直接令 `newargs = args - 1`、暂存 `tmp`、写入 `im_self`、以 `nargs + 1`（清除偏移位防越界写 `args[-2]`）直调下层并还原 `tmp`，实现 0 分配 0 拷贝；未置位时，总参不超 4（`_PY_FASTCALL_SMALL_STACK = 5`，C 栈 40 B[[7]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_call.h)）则拷贝到 C 栈数组，超过 4 个则退化为 `PyMem_Malloc` 加 `memcpy`。因此 `PyObject_CallOneArg()`、`PyObject_CallMethodNoArgs()` 与 `PyObject_VectorcallMethod()` 都自动按此约定预留负一槽位。

### 3.3 Python 3.11+ 帧内联：`CALL_PY_EXACT_ARGS` 如何绕过 C 栈递归

直到 Python 3.10，Python 函数调用 Python 函数仍需经 `_PyFunction_Vectorcall` → `_PyEval_Vector` 递归调用一次 C 层 `_PyEval_EvalFrame()`，使 Python 调用栈与 C 硬件栈强绑定。Python 3.11 将帧迁至线程私有连续数组 `_PyInterpreterFrame`（见 [PY-06](./06-ceval-frames-bytecode.md)），并引入帧内联调用[[12]](https://github.com/python/cpython/blob/v3.15.3/Python/bytecodes.c)[[22]](https://docs.python.org/3/whatsnew/3.11.html)。查看 `Python/bytecodes.c` 第 4596–4670 行的 `CALL_PY_EXACT_ARGS`：

```c
// Python/bytecodes.c (CPython 3.15.3)
macro(CALL_PY_EXACT_ARGS) =
    _RECORD_CALLABLE +
    unused/1 +                        // 跳过自适应退避计数器
    _CHECK_PEP_523 +                  // 确认无 PEP 523 自定义帧求值钩子
    _CHECK_FUNCTION_VERSION +         // 单次 uint32 核对 func->func_version
    _CHECK_FUNCTION_EXACT_ARGS +      // 确认 code->co_argcount == oparg + has_self
    _CHECK_STACK_SPACE +              // 确认连续帧栈余量 >= code->co_framesize
    _CHECK_RECURSION_REMAINING +      // 确认 py_recursion_remaining > 1
    _INIT_CALL_PY_EXACT_ARGS +        // 零分配划出新帧并直拷实参至 localsplus
    _SAVE_RETURN_OFFSET +             // 记录返回偏移
    _PUSH_FRAME;                      // 直接切 frame 与 IP=0，不发生 C 栈递归
```

![PEP 590 与 3.11 帧内联免去调用期临时容器分配](assets/08-functions-closures-vectorcall/fig-05.svg)

全命中时，`_INIT_CALL_PY_EXACT_ARGS`（经 `replicate(5)` 为 0–4 参展开定长循环）直接把求值栈上的 `self` 与位置参数移入新帧 `localsplus`，随后 `_PUSH_FRAME` 仅切换 `frame` 指针与 `IP = 0`，在同一个 C 栈帧内开始解释被调函数。含关键字、默认值或变长参数时退一步走 `CALL_PY_GENERAL`（同样内联帧，但调用 `Python/ceval.c` 的 `initialize_locals()`）[[13]](https://github.com/python/cpython/blob/v3.15.3/Python/ceval.c)。`initialize_locals()` 在匹配关键字名时先对驻留字符串做裸指针相等扫描（`varname == keyword`），全部失配才退回 `PyObject_RichCompareBool`；而 C 扩展跨界调用 Python 函数走 `_PyEval_Vector` 时，先借 C 栈 8 槽数组 `_PyStackRef stack_array[8]` 传参，总参超过 8 个才堆分配。

---

## 第 4 章 · 绑定方法、C 扩展方法约定与零参数 `super()` 魔术单元

### 4.1 描述符绑定与 `LOAD_ATTR_METHOD` 零分配路径

函数对象实现了非数据描述符 `func_descr_get()`：经类访问 `Cls.m` 返回原函数，经实例访问 `obj.m` 则调用 `Objects/classobject.c` 的 `PyMethod_New(func, obj)` 构造 64 B 的 `PyMethodObject`[[2]](https://github.com/python/cpython/blob/v3.15.3/Objects/funcobject.c)[[8]](https://github.com/python/cpython/blob/v3.15.3/Objects/classobject.c)：

```c
// Include/cpython/classobject.h (CPython 3.15.3)
typedef struct {
    PyObject_HEAD              // 16 B（含前导 16 B PyGC_Head 共 32 B）
    PyObject *im_func;         // 8 B: 底层函数（__func__）
    PyObject *im_self;         // 8 B: 绑定实例（__self__）
    PyObject *im_weakreflist;  // 8 B: 弱引用链表
    vectorcallfunc vectorcall; // 8 B: method_vectorcall
} PyMethodObject;              // 结构体 48 B + 16 B PyGC_Head = 64 B
```

若每次执行 `obj.m(x)` 都先分配再销毁 64 B 绑定方法，1,000 万次调用会产生 610.35 MiB 短命对象周转（即使有 20 槽 `pymethodobjects` 缓存池仍伴随出入池与 GC 追踪开销）。为此，CPython 3.11+ 将方法加载并入 `LOAD_ATTR` 的最低位（`oparg & 1`），配合 PEP 590 公开的 `Py_TPFLAGS_METHOD_DESCRIPTOR`（`1UL << 17`）与 `Objects/object.c` 的 `_PyObject_GetMethodStackRef()` 实现零分配方法调用[[10]](https://github.com/python/cpython/blob/v3.15.3/Objects/object.c)[[18]](https://peps.python.org/pep-0590/)：

1. **跳过 `tp_descr_get`**：在类 MRO 查出带 `Py_TPFLAGS_METHOD_DESCRIPTOR` 的描述符后不调用 `tp_descr_get`，仅标记 `meth_found = 1`。
2. **确认实例字典无遮蔽**：查 `obj` 的内联值或 `__dict__` 无同名属性后，直接将 `(descr, obj)` 成对压栈，全程 0 B 绑定方法分配。
3. **特化内联缓存**：热路径进一步特化为 `LOAD_ATTR_METHOD_WITH_VALUES`（守卫 `tp_version_tag` + 共享键 `dk_version`）、`LOAD_ATTR_METHOD_NO_DICT`（`__slots__` 或内建类型）与 `LOAD_ATTR_METHOD_LAZY_DICT`，将未绑定函数与 `self` 直接喂给 `CALL_PY_EXACT_ARGS`[[12]](https://github.com/python/cpython/blob/v3.15.3/Python/bytecodes.c)。
4. **`@classmethod` / `@staticmethod` 同步直通**：`_PyObject_GetMethodStackRef()` 第 1851–1862 行特判 48 B 的 `PyClassMethod_Type` 与 `PyStaticMethod_Type`，分别直接压栈 `(cm_callable, tp)` 与 `(sm_callable, NULL)`，同样免除 `PyMethod_New`。

一旦方法逃逸出直接调用（如 `cb = obj.m` 存入回调表），`LOAD_ATTR` 最低位为 0，必然分配 64 B `PyMethodObject`。虽然后续 `cb(x)` 仍可特化为 `CALL_BOUND_METHOD_EXACT_ARGS` 现场解包 `im_self` 入帧[[12]](https://github.com/python/cpython/blob/v3.15.3/Python/bytecodes.c)，但长生命周期表里大量存 `obj.m` 会借 `im_self` 强引用保活宿主对象，且在对象复制场景易把调用锁死在旧实例上。

### 4.2 C 扩展 `PyMethodDef` 的六种调用约定对照

C / C++ / Rust（PyO3）扩展由 `Include/methodobject.h` 的 `ml_flags` 决定调用约定，在 `Objects/methodobject.c` 的 `PyCMethod_New()` 中分配 `PyCFunctionObject`（72 B，16 槽池 `pycfunctionobject`）或 `PyCMethodObject`（80 B，多存 `mm_class` 定义类指针，16 槽池 `pycmethodobject`）[[9]](https://github.com/python/cpython/blob/v3.15.3/Objects/methodobject.c)。经类访问的内建方法描述符 `PyMethodDescrObject`（72 B）带有 `Py_TPFLAGS_METHOD_DESCRIPTOR`，在 `xs.append(v)` 等直调路径中由 `CALL_METHOD_DESCRIPTOR_*` 或 `CALL_LIST_APPEND` 直调底层 C 函数，同样免建 `PyCFunctionObject`[[12]](https://github.com/python/cpython/blob/v3.15.3/Python/bytecodes.c)。

| `ml_flags` 组合 | C 函数签名类型 | `vectorcall` 入口（`Objects/methodobject.c`） | 临时容器分配 | 适用场景 |
|---|---|---|---|---|
| `METH_NOARGS` | `PyObject *(self, NULL)` | `cfunction_vectorcall_NOARGS` | 0 B | 无参方法，可特化 `CALL_METHOD_DESCRIPTOR_NOARGS` |
| `METH_O` | `PyObject *(self, arg)` | `cfunction_vectorcall_O` | 0 B | 单参方法（如 `list.append`），特化 `CALL_BUILTIN_O` |
| `METH_FASTCALL` | `PyObject *(self, args, nargs)` | `cfunction_vectorcall_FASTCALL` | 0 B | 多位置参数热路径，免 `PyArg_ParseTuple` 装箱 |
| `METH_FASTCALL \| METH_KEYWORDS` | `PyObject *(self, args, nargs, kwnames)` | `cfunction_vectorcall_FASTCALL_KEYWORDS` | 0 B（常量 `kwnames`） | 带关键字参数的现代扩展首选（Argument Clinic 默认） |
| `METH_METHOD \| METH_FASTCALL \| METH_KEYWORDS` | `PyObject *(self, cls, args, nargs, kwnames)` | `cfunction_vectorcall_FASTCALL_KEYWORDS_METHOD` | 0 B | PEP 573 多阶段模块取 `PyType_GetModuleState(cls)`[[17]](https://peps.python.org/pep-0573/) |
| `METH_VARARGS`（可选 `\| METH_KEYWORDS`） | `PyObject *(self, args_tuple[, kwargs_dict])` | 刻意置 `NULL`，走 `cfunction_call` | 64 B 或 248 B/次 | 仅作旧扩展兼容，高频路径宜迁至 `METH_FASTCALL` |

`Objects/methodobject.c` 第 54–59 行特意把 `METH_VARARGS` 的 `vectorcall` 置 `NULL`，避免先走 Vectorcall 再拼装元组徒增中转。反之，若 FFI 侧已握有现成元组去调用纯 Python 的 `def foo(*args)`，因为被调方内部 `initialize_locals()` 仍需构造 `*args` 元组，强行拆包走 Vectorcall 也未必优于 `PyObject_Call`[[13]](https://github.com/python/cpython/blob/v3.15.3/Python/ceval.c)。

![五类可调用对象在分配开销、分发路径与缓存上的取舍](assets/08-functions-closures-vectorcall/fig-08.svg)

### 4.3 零参数 `super()`、`__classcell__` 魔术单元与 `LOAD_SUPER_ATTR_METHOD`

PEP 3135 在 Python 3.0 引入零参数 `super()`[[16]](https://peps.python.org/pep-3135/)。`super` 仍是普通内建类型 `PySuper_Type`（`Objects/typeobject.c`，`superobject` 仅存 `type`、`obj`、`obj_type` 三指针，含头共 56 B）[[11]](https://github.com/python/cpython/blob/v3.15.3/Objects/typeobject.c)。其零参数魔力由四个跨阶段锚点接力完成：

![零参数 super() 借 __classcell__ 跳过对象分配](assets/08-functions-closures-vectorcall/fig-07.svg)

1. **符号表注入自由变量（`Python/symtable.c`）**：只要类体内任意方法在 AST 中引用 `super` 或 `__class__`，符号表便为该方法添入隐式自由变量 `__class__`，并在类体作用域通过 `drop_class_free()` 置位 `ste_needs_class_closure = 1`。
2. **类体将 `__classcell__` 写入命名空间（`Python/codegen.c`）**：类体执行结束、调用 `type.__new__` 前，第 1650–1658 行把刚建好的空 `PyCellObject` 存入 `namespace['__classcell__']`，同时作为类体返回值交给 `__build_class__` 做校验。
3. **`type.__new__` 先于类装饰器回填定义类（`Objects/typeobject.c`）**：Python 3.6（`cpython#67910` / `bpo-23722`）之前，`__class__` 单元在元类返回后才填充，导致元类 `__init__` 里调用 `super()` 失败[[29]](https://github.com/python/cpython/issues/67910)。Python 3.6 起，`type_new_set_classcell()`（第 4776–4799 行）在 `type.__new__` 内校验 `__classcell__` 为 `PyCellObject`、调用 `PyCell_Set(cell, (PyObject *)type)` 并删除该字典键[[11]](https://github.com/python/cpython/blob/v3.15.3/Objects/typeobject.c)。这一回填严格早于任何 `@class_decorator` 的执行，确保即便装饰器返回包装子类，原方法的 `__class__` 依然锁定原始定义类。
4. **双轨运行查找与 Python 3.12+ 零分配 `LOAD_SUPER_ATTR_METHOD`**：
   - **通用路径（`super_init_without_args`，第 13151–13230 行）**：构造 56 B `superobject`，检查 `co_argcount > 0`，取 `localsplus[0]` 作 `obj`（若其自身是 Cell 则先解包），扫描自由变量区找到 `__class__` 单元取出 `type`；经 `supercheck()` 核验（支持代理对象自定义 `obj.__class__`），再由 `_PySuper_LookupDescr()` 沿 `su_obj_type->tp_mro` 跳过 `su_type` 顺序检索基类 `tp_dict`[[11]](https://github.com/python/cpython/blob/v3.15.3/Objects/typeobject.c)。方法内 `del self` 会报 `super(): arg[0] deleted`，类外定义硬塞进类字典则报 `super(): __class__ cell not found`。
   - **零分配快路径（`LOAD_SUPER_ATTR`，`Python/bytecodes.c` 第 2674–2799 行）**：Python 3.12 新增 `LOAD_SUPER_ATTR`[[12]](https://github.com/python/cpython/blob/v3.15.3/Python/bytecodes.c)[[23]](https://docs.python.org/3/whatsnew/3.12.html)。实测反汇编 `def f(self, x): return super().f(x)`（Python 3.14.7 输出，与 3.15.3 一致）：

```text
--   COPY_FREE_VARS           1             # 从 func_closure 拷入 __class__ cell
     RESUME                   0
     LOAD_GLOBAL              0 (super)     # 供守卫核验全局 super 未被替换
     LOAD_DEREF               2 (__class__) # 直接解引用 __class__ 单元
     LOAD_FAST_BORROW         0 (self)      # 直接压入首参 self
     LOAD_SUPER_ATTR          5 (f + NULL|self) # namei=1, bit0=1(方法), bit1=0(零参)
     LOAD_FAST_BORROW         1 (x)
     CALL                     1
     RETURN_VALUE
```

   编译期 `can_optimize_super_call()` 确认模块顶层未在符号表中绑定 `super` 且属性名非 `__class__` 时发射 `LOAD_SUPER_ATTR`；运行期特化为 `LOAD_SUPER_ATTR_METHOD`，验证 `global_super == &PySuper_Type` 与 `PyType_Check(class)` 后直调 `_PySuper_Lookup()` 压入 `(attr, self_or_null)`——同时跳过 56 B `superobject` 与 64 B `PyMethodObject`，按 `calc/08.py` 每 1,000 万次调用省去 1,144.41 MiB（1.12 GiB）临时堆分配。

---

## 第 5 章 · 典型故障与公开事故：定义期求值 RCE、元类丢单元与装饰器递归

### 5.1 【公开事故】Langflow `validate_code()` 滥用 `def` 定义期默认参数与装饰器求值引发无鉴权 RCE（2025 年 2–5 月）

- **时间、组织与编号**：2025 年 2 月 26 日由 Horizon3.ai 向 DataStax 报告，2025 年 3 月 4–5 日 Langflow 修复并随 1.3.0 发布，2025 年 4 月 7 日收录于 NVD `CVE-2025-3248`（CVSS v3.1 评分 9.8 Critical）与 GitHub 安全通告 `GHSA-rvqx-wpfh-mfx7`，2025 年 5 月 5 日列入 CISA 已知被利用漏洞清单（KEV）[[24]](https://nvd.nist.gov/vuln/detail/CVE-2025-3248)[[25]](https://github.com/advisories/GHSA-rvqx-wpfh-mfx7)。
- **线上现象**：面向公网的 Langflow（`< 1.3.0` 及 `langflow-base < 0.3.0`）即便开启了用户鉴权，攻击者向 `POST /api/v1/validate/code` 发送仅含函数定义的 Python 文本即可在服务端直接执行系统命令，窃取凭据与密钥[[24]](https://nvd.nist.gov/vuln/detail/CVE-2025-3248)[[25]](https://github.com/advisories/GHSA-rvqx-wpfh-mfx7)。
- **机制根因**：接口误以为先用 `ast.parse()` 限定仅允许 `import` 和 `def` 语句、再交给 `exec()` 执行即可安全校验代码。然而 `def` 属于运行期可执行语句，执行瞬间即于外层帧求值所有默认参数与装饰器表达式，随后才执行 `MAKE_FUNCTION` 与 `SET_FUNCTION_ATTRIBUTE`[[12]](https://github.com/python/cpython/blob/v3.15.3/Python/bytecodes.c)：

```python
def exploit(x=__import__("os").system("id")):
    pass
```

  无需调用 `exploit()`，`exec()` 读到该 `def` 即触发载荷执行，异常回显还可直接外带命令输出[[24]](https://nvd.nist.gov/vuln/detail/CVE-2025-3248)。
- **修复与演进**：Langflow 1.3.0 先补齐接口鉴权，随后进一步彻底弃用 `exec()` 改走纯 `ast.parse()` / `compile()` 静态语法校验。该事故说明对不可信 Python 源码只能编译解析、不可执行 `def`。

### 5.2 【公开事故】Django `ModelBase.__new__` 丢弃 `__classcell__` 导致模型 `super()` 全面报错（2016 年 12 月）

- **时间、组织与编号**：2016 年 12 月 2 日由 Django 维护者 Tim Graham 提交 `django/django#7653`（12 月 6 日合入），直接源于 Python 3.6 的 `cpython#67910`（`bpo-23722`）[[28]](https://github.com/django/django/pull/7653)[[29]](https://github.com/python/cpython/issues/67910)。
- **线上现象**：模型方法里写零参数 `super()`（如 `super().save()`）的 Django 应用升级至 Python 3.6 后满屏报 `DeprecationWarning: __class__ not set defining ... Was __classcell__ propagated to type.__new__?`；未升级的旧版 Django 运行在 Python 3.8+ 时升级为硬性 `RuntimeError`，启动即崩溃[[28]](https://github.com/django/django/pull/7653)[[29]](https://github.com/python/cpython/issues/67910)。
- **机制根因**：Python 3.6 将 `__class__` 单元回填移入 `type.__new__` 的 `type_new_set_classcell()`，靠类命名空间的 `__classcell__` 键传递该 `PyCellObject`[[11]](https://github.com/python/cpython/blob/v3.15.3/Objects/typeobject.c)。而 `django/db/models/base.py` 的 `ModelBase.__new__` 为剥离字段元数据，只取 `__module__` 构造新字典 `{'__module__': module}` 传给 `super().__new__`，把 `__classcell__` 悄悄丢弃。
- **修复与启示**：Django PR `#7653` 以四行代码透传该单元[[28]](https://github.com/django/django/pull/7653)：

```python
# django/db/models/base.py (PR #7653)
module = attrs.pop("__module__")
new_attrs = {"__module__": module}
classcell = attrs.pop("__classcell__", None)
if classcell is not None:
    new_attrs["__classcell__"] = classcell
new_class = super_new(cls, name, bases, new_attrs)
```

  任何新建 `new_attrs` 字典传给 `type.__new__` 的自定义元类，均需无条件透传 `__classcell__`（及 3.14+ 的 `__classdictcell__`）。

### 5.3 【公开事故】Cython 3.2 类装饰器把返回子类写入 `__class__` 单元引发 `super()` 无限递归（2026 年 5–7 月）

- **时间、组织与编号**：2026 年 5 月 26 日上报于 `cython/cython#7721`，5 月 27 日由 Cython 核心维护者 David Woods（`da-woods`）定位真正根因并提交 `cython/cython#7722`，2026 年 7 月 18 日合入主线（归属 Cython 3.3）[[30]](https://github.com/cython/cython/pull/7722)。
- **线上现象**：对 Cython 3.2.5 编译的类施加“返回包装子类”的类装饰器后，实例化时 `Child.__init__` 内的 `super().__init__()` 反复重入自身直至 `RecursionError`[[30]](https://github.com/cython/cython/pull/7722)。
- **机制根因**：复现代码直接触及 `__classcell__` 回填时序边界：

```python
def wrap_subclass(cls):
    class Wrapper(cls):
        pass
    return Wrapper

@wrap_subclass
class Child(Parent):
    def __init__(self):
        super().__init__()
```

  CPython 在 `type.__new__` 内先于装饰器把 `Child` 写入 `__class__` 单元，沿 MRO `(Wrapper, Child, Parent, object)` 准确命中 `Parent.__init__`[[11]](https://github.com/python/cpython/blob/v3.15.3/Objects/typeobject.c)。而 Cython 3.2 在装饰器返回后才把返回值 `Wrapper` 写入类单元，导致 `super()` 变为 `super(Wrapper, self)`，MRO 中紧跟 `Wrapper` 的下一个类恰好是 `Child` 本身，引发无限递归[[30]](https://github.com/cython/cython/pull/7722)。
- **修复与启示**：Cython PR `#7722` 将类单元回填前移至类创建完成、装饰器调用之前，与 CPython 时序对齐。`__class__` 单元锚定的始终是方法定义时的原始类对象，而非装饰后的外部绑定名。

### 5.4 【示意】4 Worker 规则引擎服务在混合调用反模式下的分配与 CPU 退化算例

以下为按机制构造的示意场景，数字为算例（全部由 `calc/08.py` 复算产出），不对应任何真实公司。

![热路径调用、闭包与扩展签名的零分配工程选型](assets/08-functions-closures-vectorcall/fig-09.svg)

假设一个 4 Worker 的在线风控规则引擎（总流量 4,000 req/s，每 Worker 1,000 req/s），单请求执行 250 次调用（集群 1,000,000 calls/s）：100 次带 2 位置 + 2 关键字的 C 扩展打分函数、100 次 Python 规则方法、50 次 `super().evaluate()` 继承链钩子。三种实现形态的定量对照如下（单调用分发延时为示意口径）：

| 运行形态（`calc/08.py`） | 单请求分发耗时 | 单 Worker 仅分发 CPU 占比 | 单请求临时分配 | 集群临时堆吞吐 | 关键机制差异 |
|---|---|---|---|---|---|
| 形态 A：遗留装箱与动态改写 | 85.00 µs | 8.50% | 37,200 B | 141.91 MiB/s | `METH_VARARGS\|KW`（248 B）+ 逃逸绑定方法（64 B）+ 遗留 `super()`（120 B）+ 失特化调用 |
| 形态 B：全链路零分配快路径 | 28.00 µs | 2.80% | 0 B | 0.00 MiB/s | `METH_FASTCALL\|KW` + `LOAD_ATTR_METHOD` + `CALL_PY_EXACT_ARGS` + `LOAD_SUPER_ATTR_METHOD` |
| 形态 C：改 C 扩展但热改 `__defaults__` | 46.50 µs | 4.65% | 0 B | 0.00 MiB/s | C 扩展与 `super()` 归零，但热改规则函数 `__defaults__` 令 100 次 Python 调用永久失特化 |

形态 A 到形态 B 仅消除调用层装箱与失特化即可削减 67.1% 分发 CPU（85.00 µs → 28.00 µs）并砍掉集群 141.91 MiB/s 短命堆吞吐；而形态 C 显示，哪怕全量改完 C 扩展，只要保留运行期覆写 `rule_fn.__defaults__`，每次热改既触发 `_PyEval_StopTheWorld()` 又把 `func_version` 永久置 1，令分发层比形态 B 持续多付 66.1% CPU 税。把配置改为不可变对象显式传参，才能同时保住热更新与零分配特化。

---

## 第 6 章 · Runbook：函数调用性能、闭包内存与元类 `super()` 检查清单

- [ ] **CI 静态拦截可变默认参数与循环延迟绑定**：启用 `ruff check --select B006,B023`[[26]](https://github.com/Comfy-Org/ComfyUI/issues/11657)[[27]](https://github.com/PyCQA/flake8-bugbear/issues/263)；要求命中数为 0，可变默认容器改 `None` 或私有哨兵，循环内回调改 `functools.partial` 或独立工厂函数。
- [ ] **核查外部代码校验路径无 `exec()` 定义执行**：审计插件校验、规则编译与表达式入口，检索 `exec(` 与 `eval(`；对非受信源码仅允许 `ast.parse()` 或 `compile()`，杜绝借 `def` 默认参数与装饰器定义期求值触发 RCE（CVE-2025-3248）[[24]](https://nvd.nist.gov/vuln/detail/CVE-2025-3248)[[25]](https://github.com/advisories/GHSA-rvqx-wpfh-mfx7)。
- [ ] **验证热路径 `CALL` 与 `LOAD_ATTR` 特化命中**：压测预热后运行 `dis.dis(fn, adaptive=True, show_caches=True)`[[12]](https://github.com/python/cpython/blob/v3.15.3/Python/bytecodes.c)；确认热点已特化为 `CALL_PY_EXACT_ARGS`、`CALL_BUILTIN_FAST` 与 `LOAD_ATTR_METHOD_*`，持续停留通用 `CALL` 时排查多态或属性热改。
- [ ] **清零运行期修改函数关键属性的写法**：全局检索 `.__defaults__ =`、`.__kwdefaults__ =`、`.__code__ =` 及 `PyFunction_SetDefaults` / `PyFunction_SetVectorcall`[[2]](https://github.com/python/cpython/blob/v3.15.3/Objects/funcobject.c)；热路径命中阈值须为 0，避免触发 STW 与 `func_version = 1` 永久失特化。
- [ ] **监控动态代码生成速率防范 `co_version` 溢出**：统计动态 `compile()` / 模板引擎每小时新建 `PyCodeObject` 数；单进程累计逼近 $`10^9`$ 级（`uint32_t` 上限 $`4.29 \times 10^9`$）[[4]](https://github.com/python/cpython/blob/v3.15.3/Objects/codeobject.c) 时启用模板缓存池，防回绕归零失特化。
- [ ] **审计长生命周期回调与闭包 Cell 引用留存**：对常驻服务做 `tracemalloc` 快照比对或 `objgraph.by_type("cell")` 抽查[[5]](https://github.com/python/cpython/blob/v3.15.3/Objects/cellobject.c)；若 `cell` 单调增长或单个 `cell_contents` 持超 64 KiB 大对象，先提取标量再建闭包，或消费后 `del` 触发 `DELETE_DEREF`。
- [ ] **排查热循环中的逃逸绑定方法分配**：核对超 10 万次/秒的热循环是否将 `obj.m(...)` 拆成反复构造的 `m = obj.m`；直接 `obj.m(...)` 保持 `LOAD_ATTR_METHOD_*` 0 B 快路径，长存回调表优先用 `weakref.WeakMethod` 防钉死宿主实例[[8]](https://github.com/python/cpython/blob/v3.15.3/Objects/classobject.c)[[10]](https://github.com/python/cpython/blob/v3.15.3/Objects/object.c)。
- [ ] **C 扩展高频导出接口迁出 `METH_VARARGS`**：扫描自研扩展 `PyMethodDef`，将超 10 万次/秒的 `METH_VARARGS` / `METH_VARARGS | METH_KEYWORDS` 入口按需改写为 `METH_NOARGS`、`METH_O`、`METH_FASTCALL` 或 PEP 573 `METH_METHOD`[[9]](https://github.com/python/cpython/blob/v3.15.3/Objects/methodobject.c)[[17]](https://peps.python.org/pep-0573/)，消除每千万次 2,365.11 MiB 装箱抖动。
- [ ] **C 扩展回调 Python 启用 `ARGUMENTS_OFFSET`**：将热路径 `PyObject_Call` / `PyObject_CallFunction` 替换为 `PyObject_CallNoArgs`、`PyObject_CallOneArg`、`PyObject_CallMethodNoArgs` 或置位 `PY_VECTORCALL_ARGUMENTS_OFFSET` 的 `PyObject_Vectorcall`[[6]](https://github.com/python/cpython/blob/v3.15.3/Objects/call.c)[[18]](https://peps.python.org/pep-0590/)，免除数组拷贝与堆分配。
- [ ] **确认热路径 `super().method()` 命中 `LOAD_SUPER_ATTR_METHOD`**：运行 `dis.dis(Cls.meth, adaptive=True)` 确认特化生效[[12]](https://github.com/python/cpython/blob/v3.15.3/Python/bytecodes.c)；若回退为 `LOAD_GLOBAL super` + `CALL 0`，检查模块顶层是否遮蔽或引用了 `super`，恢复每千万次省 1,144.41 MiB 的快路径。
- [ ] **自定义元类与类装饰器回归 `__classcell__` 契约**：为每个重写 `__new__` 的元类及返回包装子类的类装饰器编写零参数 `super()` 回归单测，确保透传 `__classcell__` 与 `__classdictcell__`[[11]](https://github.com/python/cpython/blob/v3.15.3/Objects/typeobject.c)[[28]](https://github.com/django/django/pull/7653)，且 Cython 包装类不触发递归[[30]](https://github.com/cython/cython/pull/7722)。
- [ ] **在生产采样剖析中核对调用分发栈占比**：用 `python3.15 -m profiling.sampling run -p <PID> -d 30` 或 `py-spy record --native` 采 30 秒火焰图；若 `_PyObject_MakeTpCall`、`_PyStack_UnpackDict`、`PyMethod_New` 或 `PyArg_ParseTupleAndKeywords` 合计占 CPU 超 5%，按第 3–4 章路径替换为 Vectorcall 与直调方法。

---

## 延伸阅读

- **本书相邻篇目**：
  - [PY-01｜对象与容器｜PyObject、PyTypeObject、属性查找与描述符协议](./01-pyobject-type-descriptor.md) — 描述符协议优先级与 `tp_descr_get` 分发基础。
  - [PY-05｜编译与虚拟机｜PEG 解析器、AST、符号表与字节码编译管线](./05-peg-parser-ast-compiler.md) — `Python/symtable.c` 推导 `CELL` / `FREE` 与 `ste_needs_class_closure` 的全过程。
  - [PY-06｜编译与虚拟机｜字节码虚拟机、零开销栈帧与异常表](./06-ceval-frames-bytecode.md) — `_PyInterpreterFrame` 连续帧栈、按需物化 `PyFrameObject` 与 `stackrefs`。
  - [PY-07｜编译与虚拟机｜PEP 659 自适应特化、Tier 2 微操作与 Copy-and-Patch JIT](./07-adaptive-specializer-jit.md) — `CALL_PY_EXACT_ARGS` 与 `func_version` 如何衔接 Tier 2 优化器。
  - [PY-09｜语言机制与异步｜迭代器协议、生成器状态机与 yield from 委派](./09-iterators-generators-yield.md) — `CO_GENERATOR` 函数如何在 `RETURN_GENERATOR` 中把调用帧固化为生成器状态机。
  - [PY-12｜语言机制与异步｜元类构造协议、ABC 虚拟子类与 PEP 649 延迟注解](./12-metaclasses-abc-annotations.md) — `type.__new__` 完整流程与 `func_annotate` 延迟注解求值。
  - [PY-20｜生态、扩展与诊断｜C API、Stable ABI（abi3 / abi3t）、Buffer 协议与 Rust/C++ 扩展](./20-c-api-abi3-pyo3-extensions.md) — PyO3、Cython 与 C 扩展对接 Vectorcall 与 `abi3t`。
- **兄弟系列在线对照**：
  - [SRE-Runtime · 03 Python 与 Node.js 内存与 GC 治理](https://zyaochen.github.io/sre-runtime/03-python-node-memory-gc/) — 线上服务级短命对象分配抖动与长生命周期引用泄漏治理。
  - [Go 源码长卷](https://zyaochen.github.io/go-source-scroll/) — 对照 Go 编译期逃逸分析、寄存器调用约定与闭包上下文结构体。
  - [SRE-System](https://zyaochen.github.io/sre-system/) — 函数调用栈帧、CPU 分支预测与指令缓存局部性底层视角。

## 参考文献

[1] CPython Core Developers. CPython 3.15.3 `Include/cpython/funcobject.h` (2026) [https://github.com/python/cpython/blob/v3.15.3/Include/cpython/funcobject.h](https://github.com/python/cpython/blob/v3.15.3/Include/cpython/funcobject.h)

[2] CPython Core Developers. CPython 3.15.3 `Objects/funcobject.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Objects/funcobject.c](https://github.com/python/cpython/blob/v3.15.3/Objects/funcobject.c)

[3] CPython Core Developers. CPython 3.15.3 `Include/cpython/code.h` (2026) [https://github.com/python/cpython/blob/v3.15.3/Include/cpython/code.h](https://github.com/python/cpython/blob/v3.15.3/Include/cpython/code.h)

[4] CPython Core Developers. CPython 3.15.3 `Objects/codeobject.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Objects/codeobject.c](https://github.com/python/cpython/blob/v3.15.3/Objects/codeobject.c)

[5] CPython Core Developers. CPython 3.15.3 `Objects/cellobject.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Objects/cellobject.c](https://github.com/python/cpython/blob/v3.15.3/Objects/cellobject.c)

[6] CPython Core Developers. CPython 3.15.3 `Objects/call.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Objects/call.c](https://github.com/python/cpython/blob/v3.15.3/Objects/call.c)

[7] CPython Core Developers. CPython 3.15.3 `Include/internal/pycore_call.h` (2026) [https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_call.h](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_call.h)

[8] CPython Core Developers. CPython 3.15.3 `Objects/classobject.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Objects/classobject.c](https://github.com/python/cpython/blob/v3.15.3/Objects/classobject.c)

[9] CPython Core Developers. CPython 3.15.3 `Objects/methodobject.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Objects/methodobject.c](https://github.com/python/cpython/blob/v3.15.3/Objects/methodobject.c)

[10] CPython Core Developers. CPython 3.15.3 `Objects/object.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Objects/object.c](https://github.com/python/cpython/blob/v3.15.3/Objects/object.c)

[11] CPython Core Developers. CPython 3.15.3 `Objects/typeobject.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Objects/typeobject.c](https://github.com/python/cpython/blob/v3.15.3/Objects/typeobject.c)

[12] CPython Core Developers. CPython 3.15.3 `Python/bytecodes.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Python/bytecodes.c](https://github.com/python/cpython/blob/v3.15.3/Python/bytecodes.c)

[13] CPython Core Developers. CPython 3.15.3 `Python/ceval.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Python/ceval.c](https://github.com/python/cpython/blob/v3.15.3/Python/ceval.c)

[14] Jeremy Hylton. PEP 227 – Statically Nested Scopes (2000–2001) [https://peps.python.org/pep-0227/](https://peps.python.org/pep-0227/)

[15] Ka-Ping Yee. PEP 3104 – Access to Names in Outer Scopes (2006) [https://peps.python.org/pep-3104/](https://peps.python.org/pep-3104/)

[16] Calvin Spealman, Tim Delaney, Lie Ryan. PEP 3135 – New Super (2007) [https://peps.python.org/pep-3135/](https://peps.python.org/pep-3135/)

[17] Petr Viktorin, Alyssa Coghlan, Eric Snow, Marcel Plch. PEP 573 – Module State Access from C Extension Methods (2016) [https://peps.python.org/pep-0573/](https://peps.python.org/pep-0573/)

[18] Mark Shannon, Jeroen Demeyer. PEP 590 – Vectorcall: a fast calling protocol for CPython (2019) [https://peps.python.org/pep-0590/](https://peps.python.org/pep-0590/)

[19] Mark Shannon. PEP 659 – Specializing Adaptive Interpreter (2021) [https://peps.python.org/pep-0659/](https://peps.python.org/pep-0659/)

[20] Chris Angelico. PEP 671 – Syntax for late-bound function argument defaults (2021) [https://peps.python.org/pep-0671/](https://peps.python.org/pep-0671/)

[21] Python Documentation. Call Protocol — Vectorcall & `tp_call` (2026) [https://docs.python.org/3/c-api/call.html](https://docs.python.org/3/c-api/call.html)

[22] Python Documentation. What's New In Python 3.11: Faster CPython (2022) [https://docs.python.org/3/whatsnew/3.11.html](https://docs.python.org/3/whatsnew/3.11.html)

[23] Python Documentation. What's New In Python 3.12: `LOAD_SUPER_ATTR`, PEP 695 & Function Watchers (2023) [https://docs.python.org/3/whatsnew/3.12.html](https://docs.python.org/3/whatsnew/3.12.html)

[24] National Vulnerability Database (NIST). CVE-2025-3248: Langflow Code Injection in `/api/v1/validate/code` (2025) [https://nvd.nist.gov/vuln/detail/CVE-2025-3248](https://nvd.nist.gov/vuln/detail/CVE-2025-3248)

[25] GitHub Advisory Database. GHSA-rvqx-wpfh-mfx7: Langflow Unauth RCE (2025) [https://github.com/advisories/GHSA-rvqx-wpfh-mfx7](https://github.com/advisories/GHSA-rvqx-wpfh-mfx7)

[26] ComfyUI Contributors. Issue #11657: Mutable default arguments cause state pollution across model loads (2026) [https://github.com/Comfy-Org/ComfyUI/issues/11657](https://github.com/Comfy-Org/ComfyUI/issues/11657)

[27] Zac Hatfield-Dodds et al. (`flake8-bugbear`). Issue #263: Check for late-binding closures (e.g. lambdas) in loops (2022) [https://github.com/PyCQA/flake8-bugbear/issues/263](https://github.com/PyCQA/flake8-bugbear/issues/263)

[28] Tim Graham (Django). Pull Request #7653: Fixed Python 3.6 deprecation warning for empty model `super()` calls (2016) [https://github.com/django/django/pull/7653](https://github.com/django/django/pull/7653)

[29] CPython Contributors. Issue #67910 (bpo-23722): During `metaclass.__init__`, `super()` of the constructed class does not work (2015–2018) [https://github.com/python/cpython/issues/67910](https://github.com/python/cpython/issues/67910)

[30] David Woods (Cython). Pull Request #7722: Fix class cell using the decorator result (2026) [https://github.com/cython/cython/pull/7722](https://github.com/cython/cython/pull/7722)

---

上一篇：[PY-07｜编译与虚拟机｜PEP 659 自适应特化、Tier 2 微操作与 Copy-and-Patch JIT](./07-adaptive-specializer-jit.md) · [目录](./README.md) · 下一篇：[PY-09｜语言机制与异步｜迭代器协议、生成器状态机与 yield from 委派](./09-iterators-generators-yield.md)
