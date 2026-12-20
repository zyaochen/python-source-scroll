# PY-06｜编译与虚拟机｜字节码虚拟机、零开销栈帧与异常表

> **一句话**：CPython 3.15 没有改变 Python 的动态语义，而是借连续帧栈 `_PyInterpreterFrame`、按需物化 `PyFrameObject`、静态异常表 `co_exceptiontable`、带标签栈引用 `_PyStackRef` 与尾调用分派引擎，把调用、借用、非抛错 `try` 与指令分派从高开销路径逐层剥离。
>
> 🎯 **这篇文档解决什么问题**：讲清定长 16 位 `_Py_CODEUNIT` 如何借 `EXTENDED_ARG` 与内联缓存驱动执行循环，拆解 `switch-case`、`computed-gotos` 与 Python 3.14/3.15 尾调用解释器（`musttail` + `preserve_none`）的底层取舍，剖析 16 KiB `_PyStackChunk` 连续压帧、内联调用免 C 栈、四态帧所有权与 `take_ownership()` 接管链，复算 `co_exceptiontable` 6-bit varint 编码与二分退栈成本，讲透 Python 3.14/3.15 硬件 C 栈保护与 musl/切栈冲突，并交付三起公开事故复盘、一组算例与 12 条上线检查项。
>
> 使用方式：适合排查函数调用与帧物化开销、定位 `RecursionError` 与 C 栈崩溃、评估 Tail-Call 解释器构建以及编写字节码插桩或切栈扩展的工程师。文中源码锚定 CPython 3.15.3，公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

- **结论 1（连续栈帧与内联调用斩断调用与 C 栈耦合）**：Python 3.11 起，常规函数调用不再堆分配 `PyFrameObject`，改为在每线程 16 KiB `_PyStackChunk` 上连续压入 `_PyInterpreterFrame`（LP64 Specials 固定 80 B，14 槽函数单帧仅占 192 B，单块连放 85 帧）[[2]](https://github.com/python/cpython/blob/v3.15.3/InternalDocs/frames.md)[[10]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_interpframe_structs.h)。`CALL_PY_EXACT_ARGS` 将 Python 互调内联于同一 `_PyEval_EvalFrameDefault()` 循环，零 C 栈增长，在 `pyperformance` 中为帧优化贡献 3%–7%、内联调用贡献 1%–3%（简单递归快 1.7x）[[13]](https://docs.python.org/3/whatsnew/3.11.html)。
- **结论 2（按需物化与四态所有权划定帧安全边界）**：仅当 `sys._getframe()`、调试器或回溯访问帧对象时，`_PyFrame_MakeAndSetFrameObject()` 才堆分配 `PyFrameObject`（14 槽 LP64 均占 280 B：标准构建含 16 B `PyGC_Head` 与 72 B 壳，无 GIL 无 `PyGC_Head` 但 32 B 对象头使壳占 88 B），与栈帧并存时总占 472 B（+145.8%）[[9]](https://github.com/python/cpython/blob/v3.15.3/Python/frame.c)[[11]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_frame.h)。帧逃逸出栈时经 `take_ownership()` 拷贝脱借，并守住「先摘链后清理」不变量，避免类似 `cpython#106092` 的释放后使用段错误[[30]](https://github.com/python/cpython/issues/106092)。
- **结论 3（零开销异常表将 `try` 成本归零）**：组装期抹去 `SETUP_FINALLY` 与 `POP_BLOCK` 伪指令，把 `(start, size, target, depth<<1 | lasti)` 压成 6-bit varint 字节串 `co_exceptiontable`（单条典型 4–5 B）[[3]](https://github.com/python/cpython/blob/v3.15.3/InternalDocs/exception_handling.md)。1,000 万轮不抛错 `try` 循环直接省 2,000 万次分派；抛错时 `get_exception_handler()` 在超 40 B 时先二分定位条目首字节再线性扫描[[8]](https://github.com/python/cpython/blob/v3.15.3/Python/bytecodes.c)。
- **结论 4（`_PyStackRef` 与 Tail-Call 逼近 Tier 1 极限）**：64 位带 2 位标签的 `_PyStackRef` 使 `LOAD_FAST_BORROW` 跳过临时引用计数（1,000 万轮双局部循环省 4,000 万次计数写与 1,000 万次分派），`Py_INT_TAG` 让 62 位整数免装箱驻栈[[4]](https://github.com/python/cpython/blob/v3.15.3/InternalDocs/stackrefs.md)[[12]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_stackref.h)。Tail-Call 解释器在修正 LLVM 19 基线退化误报后对 Clang 19+ 净提速 3%–5%，Python 3.15 Win64 官方包改用 MSVC 18 尾调用较 `switch-case` 提速 15%–20%[[15]](https://docs.python.org/3/whatsnew/3.14.html)[[16]](https://docs.python.org/3/whatsnew/3.15.html)[[26]](https://blog.nelhage.com/post/cpython-tail-call/)。
- **结论 5（双层栈保护解耦 Python 递归与硬件 C 栈）**：Python 3.12 拆离 `sys.setrecursionlimit()` 与 C 递归保护，3.14 升级为比对 OS 硬件栈指针与软硬红线（Release LP64 软红线 32 KiB、硬红线 16 KiB）[[5]](https://github.com/python/cpython/blob/v3.15.3/InternalDocs/stack_protection.md)[[14]](https://docs.python.org/3/whatsnew/3.12.html)。Alpine `musl` 128 KiB 线程栈仅余 92 KiB 可用，Boost/Halide 用户态切栈会触发误杀；Python 3.15 通过窄窗口护栏与 `PyUnstable_ThreadState_SetStackProtection()` 补齐契约[[6]](https://github.com/python/cpython/blob/v3.15.3/Python/ceval.c)[[28]](https://github.com/python/cpython/issues/131338)[[29]](https://github.com/python/cpython/issues/139653)。

本篇沿全书四维展开：结构维度拆解 `_Py_CODEUNIT`、`_PyStackRef`、`_PyInterpreterFrame`、`PyFrameObject` 与 `co_exceptiontable`；时序维度追踪内联调用、垫片退出、`take_ownership()` 与 `exception_unwind`；成本维度量化帧块密度、帧物化放大、借用省计数与分派加速比；演进维度串联 3.10–3.15 四代虚拟机变迁，落脚三起公开事故、一组 2,000 req/s 算例与 12 条 Runbook。

![CPython 虚拟机四代演进：从巨型堆帧到尾调用分派](assets/06-ceval-frames-bytecode/fig-01.svg)

| 章节 | 回答的线上问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | 字节码如何解码分派，Tail-Call 真实收益多大 | `_Py_CODEUNIT`、三套分派后端、`musttail`/`preserve_none`、`_PyStackRef` | `dis.dis(..., show_caches=True)`、`objdump` |
| 第 2 章 | 为何调用更省内存，热路径调 `sys._getframe()` 却拖慢延迟 | 16 KiB `_PyStackChunk`、内联调用、按需物化、`take_ownership()`、PEP 667 | `sys.getsizeof()`、`tracemalloc`、`logging._srcfile` |
| 第 3 章 | 为何 3.11+ `try` 不抛错免费，改写 `co_code` 却吞异常 | `co_exceptiontable` 6-bit varint、`MAX_LINEAR_SEARCH = 40`、`co_positions()` | `dis.dis()`、`-X no_debug_ranges` |
| 第 4 章 | 同样递归 30 层，为何在 Alpine musl 或 Boost 协程报栈溢出 | `_PyOS_STACK_MARGIN_BYTES`、软硬红线、窗口护栏、PEP 831 帧指针 | `threading.stack_size()`、`sys.getrecursionlimit()` |
| 第 5 章 | 虚拟机演进触发过哪些基准误判、崩溃与段错误 | LLVM 19 尾复制退化、musl/KiCad 误杀、Zulip 帧所有权 UAF | `objdump`、`gdb`、`faulthandler` |
| 第 6 章 | 上线前与故障时怎样守住分派、帧内存与 C 栈边界 | 12 条覆盖分派校验、帧物化压测、异常表审计与栈预算的检查项 | `sysconfig`、`py-spy` / `perf`、CI 回归门禁 |

---

## 第 1 章 · 字节码虚拟机内核：定长指令流、三种分派引擎与 `_PyStackRef` 栈引用

### 1.1 定长 16 位 `_Py_CODEUNIT`、`EXTENDED_ARG` 与 245 个操作码分区

经过 [PY-05](./05-peg-parser-ast-compiler.md) 阐述的 PEG 解析与 CFG 编译后，源码编译为 `PyCodeObject` 中的自适应字节码数组 `co_code_adaptive`。自 Python 3.6 切为定长字码（wordcode）以来，CPython 3.15.3 在 `Include/internal/pycore_structs.h` 将每个代码单元锁定为 2 B 联合体 `_Py_CODEUNIT`[[1]](https://github.com/python/cpython/blob/v3.15.3/InternalDocs/interpreter.md)：

```c
// Include/internal/pycore_structs.h (CPython 3.15.3)
typedef union {
    uint16_t cache;
    struct {
        uint8_t code;              // 字节 0：8 位操作码（0..255）
        uint8_t arg;               // 字节 1：8 位无符号操作数（0..255）
    } op;
    _Py_BackoffCounter counter;    // 可特化指令紧邻的首个内联缓存退避计数器
} _Py_CODEUNIT;
```

定长 2 B 设计消除了指令边界分支：`next_instr` 每次恒进 2 B 且字节序无关（`code` 恒在低字节，`arg` 恒在高字节）。核查 CPython 3.15.3 `Include/opcode_ids.h`，245 个已定义操作码 ID 划为四区：

| 区间 | 编号范围 | 数量 | 职责与代表指令 |
|---|---|---|---|
| 基础操作码 | 0–128（`HAVE_ARGUMENT = 41`） | 121 | 通用指令：`POP_TOP`、`RETURN_VALUE`、`LOAD_FAST_BORROW`、`CALL`、`EXTENDED_ARG` |
| PEP 659 特化操作码 | 129–232（`MIN_SPECIALIZED_OPCODE = 129`） | 90 | 运行期原地覆写的类型稳定快路径，如 `CALL_PY_EXACT_ARGS`、`LOAD_GLOBAL_MODULE`（见 [PY-07](./07-adaptive-specializer-jit.md)） |
| 插桩与 Tier 2 入口 | 233–255（`MIN_INSTRUMENTED_OPCODE = 233`） | 23 | PEP 669 局部插桩（`INSTRUMENTED_CALL` 等）与 `ENTER_EXECUTOR = 254`、`TRACE_RECORD = 255` |
| 编译期伪指令 | 256–266 | 11 | 仅存在编译中间流，汇编期消除，如 `SETUP_FINALLY = 264`、`POP_BLOCK = 262` |

单字码 `arg` 仅容 0..255。当偏移或索引超 255 时，编译器在主指令前插入 1–3 条 `EXTENDED_ARG` 前缀，拼出最高 32 位无符号参数（最大 $`2^{32} - 1`$）。CPython 3.15.3 不在共用解码头放 `while (opcode == EXTENDED_ARG)`，以免 99% 无前缀热路径白做分支预测，而是直接将 `EXTENDED_ARG` 实现为一级指令就地移位派发[[8]](https://github.com/python/cpython/blob/v3.15.3/Python/bytecodes.c)：

```c
// Python/bytecodes.c (CPython 3.15.3)
tier1 inst(EXTENDED_ARG, ( -- )) {
    assert(oparg);
    opcode = next_instr->op.code;
    oparg = oparg << 8 | next_instr->op.arg;
    PRE_DISPATCH_GOTO();
    DISPATCH_GOTO();
}
```

序列 `EXTENDED_ARG 1`、`EXTENDED_ARG 0`、`LOAD_CONST 2` 经两次左移拼出 `oparg = 0x010002`（65,538），短指令零额外分支。CPython 3.11 起 `Python/bytecodes.c` 引入专用 DSL，由 `Tools/cases_generator/` 自动生成 `Python/generated_cases.c.h`、`Python/opcode_targets.h`、Tier 2 微操作与栈效应表，杜绝了手写 `ceval.c` 时多后端失步的隐患[[1]](https://github.com/python/cpython/blob/v3.15.3/InternalDocs/interpreter.md)。

### 1.2 三种分派后端：`switch-case`、`computed-gotos` 与 Tail-Call 解释器

虚拟机微架构的首要瓶颈是指令分派（Dispatch）。CPython 3.15.3 在 `Python/ceval_macros.h` 中维护三套互斥后端[[7]](https://github.com/python/cpython/blob/v3.15.3/Python/ceval_macros.h)：

![三种字节码分派后端在分支预测与编译器门槛上的取舍](assets/06-ceval-frames-bytecode/fig-02.svg)

```c
// Python/ceval_macros.h (CPython 3.15.3)
#if _Py_TAIL_CALL_INTERP
#   if defined(_MSC_VER) && !defined(__clang__)
#      define Py_MUSTTAIL [[msvc::musttail]]
#      define Py_PRESERVE_NONE_CC __preserve_none
#   else
#       define Py_MUSTTAIL __attribute__((musttail))
#       define Py_PRESERVE_NONE_CC __attribute__((preserve_none))
#   endif
    typedef PyObject *(Py_PRESERVE_NONE_CC *py_tail_call_funcptr)(TAIL_CALL_PARAMS);
#   define TARGET(op) Py_NO_INLINE PyObject *Py_PRESERVE_NONE_CC _TAIL_CALL_##op(TAIL_CALL_PARAMS)
#   define DISPATCH_GOTO() \
        do { \
            Py_MUSTTAIL return (((py_tail_call_funcptr *)instruction_funcptr_table)[opcode])(TAIL_CALL_ARGS); \
        } while (0)
#elif USE_COMPUTED_GOTOS
#   define TARGET(op) TARGET_##op:
#   define DISPATCH_GOTO() goto *opcode_targets[opcode]
#else
#   define TARGET(op) case op: TARGET_##op:
#   define DISPATCH_GOTO() dispatch_code = opcode | tracing_mode; goto dispatch_opcode
#endif
```

三种后端在 CPU 预测器与编译器上的差异决定其适用边界：

1. **传统 `switch-case`（全编译器兜底）**：全部指令共用同一 `dispatch_opcode` 间接跳转点。CPU 分支目标缓冲（BTB）按跳转指令 PC 建历史，全指令混用单一 PC 导致预测几乎次次落空，反复冲刷流水线[[7]](https://github.com/python/cpython/blob/v3.15.3/Python/ceval_macros.h)。
2. **`computed-gotos`（Unix 传统默认）**：借 GCC/Clang 的 Labels as Values（`&&TARGET_op` 与 `goto *opcode_targets[opcode]`）[[23]](https://gcc.gnu.org/onlinedocs/gcc/Labels-as-Values.html) 为每条指令生成独立跳转点，预测器得以关联相邻指令对，较 `switch-case` 提速 15%–20%[[7]](https://github.com/python/cpython/blob/v3.15.3/Python/ceval_macros.h)。但其全指令仍挤在单一巨型 `_PyEval_EvalFrameDefault()` 内，冷热混杂易触发寄存器溢出，且 MSVC 不支持该扩展。
3. **Tail-Call 解释器（3.14 `--with-tail-call-interp` 可选，3.15 Win64 官方默认）**：Ken Jin 在 `cpython#128563` 引入[[25]](https://github.com/python/cpython/issues/128563)，把每条指令拆为独立 `Py_NO_INLINE` 小函数 `_TAIL_CALL_<op>(frame, stack_pointer, tstate, next_instr, instruction_funcptr_table, oparg)`，尾部借 `Py_MUSTTAIL` 做不增栈尾跳，并借 `Py_PRESERVE_NONE_CC` 省去常规被调用者寄存器保存，让 6 个热状态变量稳驻寄存器[[24]](https://clang.llvm.org/docs/AttributeReference.html)。

两条边界须分清：第一，Tail-Call 解释器属 C 层分派实现，绝不为 Python 语言增加尾递归消除（TCO）[[15]](https://docs.python.org/3/whatsnew/3.14.html)；第二，净收益取决于基线——Unix Clang 19+ 相对正常 `computed-gotos` 几何平均提速 3%–5%（初版误报 10%–15% 见第 5.1 节）[[15]](https://docs.python.org/3/whatsnew/3.14.html)[[26]](https://blog.nelhage.com/post/cpython-tail-call/)，而 Python 3.15 Windows 64 位官方包借 MSVC 18 直接跨过缺失的 `computed-gotos` 取代 `switch-case`，在 AMD Ryzen 7 5800X 上实测 `pyperformance` 几何平均提速 15%–20%（大型纯 Python 库约 14%，长跑脚本可达 40%）[[16]](https://docs.python.org/3/whatsnew/3.15.html)。`Python/ceval.c:1275` 仍为 `_PyEval_EvalFrameDefault` 保留 `Py_NO_INLINE`（并针对 GCC 10–15 x86-64 关掉 SLP 自动向量化 `DONT_SLP_VECTORIZE`），防止尾调用入口过小被 PGO 内联而令剖析器丢失解释器帧标识[[6]](https://github.com/python/cpython/blob/v3.15.3/Python/ceval.c)。

### 1.3 求值栈与 `_PyStackRef`：低 2 位标签、借用指令与 62 位内联整数

CPython 是基于栈的虚拟机，最大栈深静态算入 `co_stacksize`。Python 3.13 及以前，栈槽直接存裸 `PyObject *`，每次压入局部变量都要 `Py_INCREF`、消费完再 `Py_DECREF`。CPython 3.14–3.15 将局部与求值栈槽统一封装为 8 B 带标签值 `_PyStackRef`（`Include/internal/pycore_stackref.h`）[[4]](https://github.com/python/cpython/blob/v3.15.3/InternalDocs/stackrefs.md)[[12]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_stackref.h)。借 8 B 对齐指针最低 2 位恒为 0 的特性，`Py_TAG_BITS = 3` 与 `Py_TAGGED_SHIFT = 2` 区分四类值：

![16 位字节码单元与 64 位带标签栈引用的底层排布](assets/06-ceval-frames-bytecode/fig-03.svg)

| 低 2 位标签 | 宏名与数值 | 语义与关闭动作 | 典型场景 |
|---|---|---|---|
| `0b00` | `Py_TAG_REFCNT` 清零 | 强引用普通 `PyObject *`；`PyStackRef_CLOSE()` 执行 `Py_DECREF` | 新建结果、移出局部的唯一引用 |
| `0b01` | `Py_TAG_REFCNT = 1` | 借用引用、永生对象（`None`/`True`/`False`）或无 GIL 延迟计数对象；关闭跳过 `Py_DECREF` | `LOAD_FAST_BORROW`、`LOAD_CONST`、`LOAD_SMALL_INT` |
| `0b10` | `Py_TAG_INVALID = 2` | `PyStackRef_ERROR` 错误哨兵，或调试期封装裸指针（`PyStackRef_Wrap`） | 帧创建中间传递、异常哨兵 |
| `0b11` | `Py_INT_TAG = 3` | 62 位有符号内联整数（值域 $`[-2^{61}, 2^{61}-1]`$），零堆分配、关闭零操作 | `GET_ITER` 虚拟索引 0、异常展开 `lasti` |

当编译器确认局部变量寿命覆盖其在栈上的消费窗口，就生成 Python 3.14 新增的 `LOAD_FAST_BORROW` 或融合双指令 `LOAD_FAST_BORROW_LOAD_FAST_BORROW`（`Python/bytecodes.c:288-310`）[[8]](https://github.com/python/cpython/blob/v3.15.3/Python/bytecodes.c)[[15]](https://docs.python.org/3/whatsnew/3.14.html)：

```c
// Python/bytecodes.c (CPython 3.15.3)
replicate(8) pure inst (LOAD_FAST_BORROW, (-- value)) {
    assert(!PyStackRef_IsNull(GETLOCAL(oparg)));
    value = PyStackRef_Borrow(GETLOCAL(oparg));
}

inst(LOAD_FAST_BORROW_LOAD_FAST_BORROW, ( -- value1, value2)) {
    uint32_t oparg1 = oparg >> 4;
    uint32_t oparg2 = oparg & 15;
    value1 = PyStackRef_Borrow(GETLOCAL(oparg1));
    value2 = PyStackRef_Borrow(GETLOCAL(oparg2));
}
```

`PyStackRef_Borrow()` 仅执行单条按位或 `ref.bits | Py_TAG_REFCNT`。按 `calc/06.py` 复算：每轮读 2 个局部变量的 1,000 万次循环中，传统 `LOAD_FAST` 制造 2,000 万次 `Py_INCREF` 加 2,000 万次 `Py_DECREF`（共 4,000 万次计数写）；改用 `LOAD_FAST_BORROW_LOAD_FAST_BORROW` 后计数写入归零，同时把 2,000 万次分派减半至 1,000 万次。

借用槽绝不可直接逃逸至脱离本帧寿命的堆结构。因此 `RETURN_VALUE` 宏（`Python/bytecodes.c:1591`）在退帧前先经 `_MAKE_HEAP_SAFE` 调 `PyStackRef_MakeHeapSafe()` 将普通借用转为强引用；调试期开启 `Py_STACKREF_DEBUG` 时，CPython 将标签换为表索引，严格抓捕双重关闭、悬空借用与引用泄漏[[4]](https://github.com/python/cpython/blob/v3.15.3/InternalDocs/stackrefs.md)。

### 1.4 内联缓存跳过与 PEP 523 帧求值钩子边界

可特化指令后方在 `co_code_adaptive` 中预留若干清零的 2 B `CACHE` 槽位，存放退避计数、版本号或槽偏移。误执行 `CACHE` 会直接触发 `Py_FatalError("Executing a cache.")`（`Python/bytecodes.c:6062`），每条带缓存指令靠 `JUMPBY(n)` 跳过缓存区，`marshal` 序列化 `.pyc` 时忽略运行期填入的缓存字节以保持跨端序一致[[1]](https://github.com/python/cpython/blob/v3.15.3/InternalDocs/interpreter.md)。自适应特化与 JIT 展开见 [PY-07](./07-adaptive-specializer-jit.md)。

虚拟机入口 `_PyEval_EvalFrame()` 保留了 Python 3.6 PEP 523 的可插拔钩子 `interp->eval_frame`[[19]](https://peps.python.org/pep-0523/)。一旦旧式调试器（如 `pydevd`）或外部 JIT 替换了该指针，`CALL_PY_EXACT_ARGS` 中的 `_CHECK_PEP_523` 护栏便主动去优化，放弃无 C 栈递归的栈帧内联快路径，令每次 Python 调用重回 C 栈钩子；Python 3.12+ 应改用 PEP 669 `sys.monitoring`（见 [PY-22](./22-monitoring-tachyon-debugging.md)）。

---

## 第 2 章 · 零开销栈帧：连续帧栈、内联调用与按需物化 `PyFrameObject`

### 2.1 `_PyInterpreterFrame` 与 16 KiB `_PyStackChunk` 连续压栈

Python 3.10 及以前将每次调用分配为带 `PyGC_Head` 的完整堆对象 `PyFrameObject` 并以 `f_back` 串链，令短小函数付出沉重分配与缓存失配代价。Python 3.11（`bpo-44590`，Mark Shannon）将「解释器执行帧」与「Python 反射对象」解耦[[13]](https://docs.python.org/3/whatsnew/3.11.html)。CPython 3.15.3 在 `Include/internal/pycore_interpframe_structs.h` 定义 `_PyInterpreterFrame`，按 `Specials | Locals | Stack` 连续排布[[2]](https://github.com/python/cpython/blob/v3.15.3/InternalDocs/frames.md)[[10]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_interpframe_structs.h)：

```c
// Include/internal/pycore_interpframe_structs.h (CPython 3.15.3)
struct _PyInterpreterFrame {
    _PyStackRef f_executable;               // 8 B: PyCodeObject 或 None
    struct _PyInterpreterFrame *previous;   // 8 B: 调用者内部帧指针
    _PyStackRef f_funcobj;                  // 8 B: 强引用函数，免去 globals/builtins 各自 INCREF
    PyObject *f_globals;                    // 8 B: 借用全局字典
    PyObject *f_builtins;                   // 8 B: 借用内建字典
    PyObject *f_locals;                     // 8 B: 强引用（仅 eval/类体非 NULL）
    PyFrameObject *frame_obj;               // 8 B: 按需物化的 PyFrameObject，默认 NULL
    _Py_CODEUNIT *instr_ptr;                // 8 B: 当前指令指针
    _PyStackRef *stackpointer;              // 8 B: 求值栈顶指针
#ifdef Py_GIL_DISABLED
    int32_t tlbc_index;                     // 4 B: 无 GIL 线程本地字节码索引
#endif
    uint16_t return_offset;                 // 2 B: 返回到调用者的指令偏移
    char owner;                             // 1 B: 0=THREAD, 1=GENERATOR, 2=FRAME_OBJECT, 3=INTERPRETER
    uint8_t visited;                        // 1 B: GC 扫描标记
    _PyStackRef localsplus[1];              // 变长：前 co_nlocalsplus 为局部/cell/free，后 co_stacksize 为求值栈
};
```

逐字节核对 LP64 对齐：前 9 个 8 B 字段占 72 B，后续 `return_offset`（2 B）+ `owner`（1 B）+ `visited`（1 B）占 4 B。标准构建在 `localsplus[1]` 前补 4 B 填充，使 Specials 恰好 80 B（`FRAME_SPECIALS_SIZE = (88 - 1) / 8 = 10` 槽）；而 `Py_GIL_DISABLED` 新增的 `int32_t tlbc_index`（4 B）正好填平这 4 B 空洞，两种构建头部均为 80 B。Python 3.11 alpha 曾试过 `Locals | Specials | Stack` 以省去传参拷贝，却因多占一个硬件寄存器存放局部基址而减速，最终定型现有布局[[2]](https://github.com/python/cpython/blob/v3.15.3/InternalDocs/frames.md)。

常规帧直接压入每线程连续帧栈 `tstate->datastack_chunk`（`Include/cpython/pystate.h`、`Python/pystate.c:3316-3389`）：单块 `_PY_DATA_STACK_CHUNK_SIZE = 16 * 1024`（16 KiB），扣去 24 B 块头余 16,360 B（根块跳过 `data[0]` 净余 2,044 槽）。压帧快路径 `_PyFrame_PushUnchecked()` 仅将 `tstate->datastack_top` 推进 `code->co_framesize` 字长，块满时才调 `push_chunk()` 复用单块缓存 `datastack_cached_chunk` 或分配新块；退帧仅将 `datastack_top` 拨回原位。

![连续帧栈与按需物化帧对象在 LP64 下的内存剖面](assets/06-ceval-frames-bytecode/fig-04.svg)

按 `calc/06.py` 以典型函数（`co_nlocalsplus = 6`、`co_stacksize = 8`，共 14 槽 = 112 B）做 LP64 复算：

| 帧形态（14 槽典型函数，`calc/06.py`） | 单帧尺寸 | 1,000 层递归内存 | 堆分配次数（1,000 层） | 循环 GC 追踪 |
|---|---|---|---|---|
| 热路径 `_PyInterpreterFrame`（`datastack`） | 192 B（24 槽） | 187.50 KiB（12 个 16 KiB 块 = 192.0 KiB） | 12 次块分配（复用后 0 次） | 否（GC 扫线程栈） |
| 物化 `PyFrameObject`（标准 LP64） | 280 B（16 B GC + 72 B 壳 + 80 B Specials + 112 B 槽） | 273.44 KiB | 1,000 次 `PyObject_GC_NewVar` | 逃逸后入 GC |
| 物化 `PyFrameObject`（`Py_GIL_DISABLED`） | 280 B（无 `PyGC_Head`，32 B 对象头使壳占 88 B + 80 B Specials + 112 B 槽） | 273.44 KiB | 1,000 次堆分配 | 逃逸后入 GC |
| 活跃帧物化并存（标准 LP64） | 192 + 280 = 472 B（+145.8%） | 460.94 KiB | 1,000 次 + 块分配 | 逃逸后入 GC |

单个 16 KiB 根块可连装 `2044 // 24 = 85` 帧，稳稳留在 L1 数据缓存内，解释了 Python 3.11 仅靠帧布局就拿到 3%–7% 提速的物理根因[[13]](https://docs.python.org/3/whatsnew/3.11.html)。

### 2.2 内联 Python 互调、`_PyEntryFrame` 垫片与远程采样帧缓存

Python 3.10 及以前，Python 互调每层都经 `tp_call` 递归重入 `_PyEval_EvalFrameDefault()`，每层消耗数 KiB 机器 C 栈。Python 3.11（`bpo-45256`，Pablo Galindo 与 Mark Shannon）起，`CALL_PY_EXACT_ARGS`（`Python/bytecodes.c:4615-4669`）在同一 C 帧内直接切帧执行[[8]](https://github.com/python/cpython/blob/v3.15.3/Python/bytecodes.c)[[13]](https://docs.python.org/3/whatsnew/3.11.html)：

![内联调用免去 C 栈帧并在返回时沿垫片安全退出](assets/06-ceval-frames-bytecode/fig-05.svg)

1. **压入 `_PyEntryFrame` 垫片**：从 C 进入 `_PyEval_EvalFrameDefault()`（`Python/ceval.c:1300-1336`）时，在 C 栈压入 `owner = FRAME_OWNED_BY_INTERPRETER` 的 `entry.frame`，其 `instr_ptr` 指向 `INTERPRETER_EXIT`，使 `RETURN_VALUE`、`YIELD_VALUE` 无需逐次判断自己是否为入口帧[[2]](https://github.com/python/cpython/blob/v3.15.3/InternalDocs/frames.md)[[6]](https://github.com/python/cpython/blob/v3.15.3/Python/ceval.c)。
2. **护栏校验与压帧**：`CALL_PY_EXACT_ARGS` 依次校验 `_CHECK_PEP_523`、函数版本、形参匹配、`datastack` 剩余空间与 `py_recursion_remaining > 1`，随后 `_PyFrame_PushUnchecked()` 原地建帧并拷贝实参。
3. **写 `return_offset` 并切帧**：`_SAVE_RETURN_OFFSET` 记下返回偏移，保持调用者 `instr_ptr` 指向 `CALL` 本身以确保异常行号准确；`_PUSH_FRAME` 递减 `py_recursion_remaining` 并切换 `tstate->current_frame`，零 C 栈消耗[[2]](https://github.com/python/cpython/blob/v3.15.3/InternalDocs/frames.md)。
4. **先摘链再清理（`_RETURN_VALUE`）**：`RETURN_VALUE`（`Python/bytecodes.c:1573-1593`）先调 `_MAKE_HEAP_SAFE` 脱借返回值，将 `frame = tstate->current_frame = dying->previous` 切回父帧，再调 `_PyEval_FrameClearAndPop()` 清理退栈，按 `LOAD_IP(frame->return_offset)` 续跑父帧[[8]](https://github.com/python/cpython/blob/v3.15.3/Python/bytecodes.c)。
5. **命中垫片退回 C**：顶层返回落至 `entry.frame` 时执行 `INTERPRETER_EXIT`（`Python/bytecodes.c:1544`），恢复 `tstate->current_frame` 并直接返回 C 调用方。

CPython 3.15.3 还在帧链中为进程外采样器（如 Python 3.15 Tachyon，见 [PY-22](./22-monitoring-tachyon-debugging.md)）埋入两项零热路径税设施[[2]](https://github.com/python/cpython/blob/v3.15.3/InternalDocs/frames.md)：一是每个 `_PyThreadStateImpl` 内嵌的 `base_frame` 哨兵（`owner = FRAME_OWNED_BY_INTERPRETER`），外部采样器爬栈未抵 `base_frame` 即判定撞上并发压退帧竞态而丢弃残缺样本；二是 `last_profiled_frame` 与单调序号 `last_profiled_frame_seq` 高水位线，仅在弹出的正是该帧时才回拨父帧并增序，避免深栈远程剖析重复读取稳态栈底。

### 2.3 按需物化 `PyFrameObject` 与四态所有权状态机

常规执行中 `frame->frame_obj` 恒为 `NULL`。一旦 `sys._getframe()`、调试器或异常回溯索取帧对象，`_PyFrame_MakeAndSetFrameObject()`（`Python/frame.c:20-45`）按两阶段完成物化与逃逸接管[[9]](https://github.com/python/cpython/blob/v3.15.3/Python/frame.c)：

- **阶段 1（薄壳视图，零拷贝）**：`_PyFrame_New_NoTrack(code)` 堆分配 `PyFrameObject`（按 `PyFrame_Type` 预留内嵌 `_f_frame_data`），置 `f->f_frame = frame` 指向仍在 `datastack` 或生成器内活跃的 `_PyInterpreterFrame`，不拷贝局部也不挂 GC。
- **阶段 2（逃逸接管，`take_ownership()`）**：帧退出进入 `_PyFrame_ClearExceptCode()`（`Python/frame.c:106-128`）时，若 `!_PyObject_IsUniquelyReferenced(f)` 说明外部仍持引用，`take_ownership(f, frame)`（`Python/frame.c:48-90`）在临界区保护下将整份 `_PyInterpreterFrame` 拷入 `f->_f_frame_data`，逐槽 `PyStackRef_MakeHeapSafe()` 脱借，改写 `owner = FRAME_OWNED_BY_FRAME_OBJECT`，递归补齐 `f->f_back` 强引用，最后将 `f` 挂入循环 GC 追踪[[9]](https://github.com/python/cpython/blob/v3.15.3/Python/frame.c)。

![帧所有权四态机与按需物化接管守住悬空指针边界](assets/06-ceval-frames-bytecode/fig-06.svg)

双结构体分离固化了两条安全不变量（见 `Python/frame.c:113` 与 `Python/bytecodes.c:1581`）：第一，「先摘链，再清理」（`GH-99729`），防止局部变量 `__del__` 终结器回调 Python 时看见正在销毁的半死帧；第二，「逃逸必脱借且父链转强引用」，切断对可复用 `datastack` 地址的一切依赖（违反所有权时序的 Zulip 真实段错误见第 5.3 节）[[9]](https://github.com/python/cpython/blob/v3.15.3/Python/frame.c)[[30]](https://github.com/python/cpython/issues/106092)。

### 2.4 `frame.f_locals` 语义收口（PEP 667）与热路径物化陷阱

Python 3.13 落地的 PEP 667 终结了 `frame.f_locals` 与 `locals()` 长期不一致的历史包袱[[21]](https://peps.python.org/pep-0667/)：函数作用域内 `locals()` 每次返回独立 `dict` 快照，而 `frame.f_locals`（及 `PyFrame_GetLocals()`）返回直写代理 `FrameLocalsProxy`，读写即时同步到底层 `localsplus` 与非快变量扩展字典 `f_extra_locals`；当调试器经代理覆写某个快局部时，`Include/internal/pycore_frame.h:36` 的 `f_overwritten_fast_locals` 元组会把旧值保活，防止浅层帧上残留的借用 `_PyStackRef` 悬空[[11]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_frame.h)。

线上最常见的帧物化陷阱藏在标准库 `logging` 与自研中间件中：`logging` 每次通过级别过滤的日志默认调 `findCaller()` → `sys._getframe()` 爬栈取文件名与行号——即便格式串未输出它们；每爬一层就迫使活跃帧物化 280 B 堆壳。若异常上报或审计缓存顺手留住帧对象或 `exc.__traceback__`，单条记录就会沿 `f_back` 钉死整条调用链的局部变量（见第 5.4 节算例与 [PY-11](./11-contextvars-hamt-exceptions.md)）。

---

## 第 3 章 · 零开销异常表：`co_exceptiontable` 变长编码、二分查找与细粒度回溯

### 3.1 从 `SETUP_FINALLY` 块栈到静态只读异常表

Python 3.10 及以前靠运行时块栈管理异常作用域，每次进入与正常退出 `try:` 都要执行 `SETUP_FINALLY` 与 `POP_BLOCK`，令不抛错的 99.99% 正常请求白付两条指令分派。Python 3.11（`bpo-40222`，Mark Shannon）引入零开销异常处理[[3]](https://github.com/python/cpython/blob/v3.15.3/InternalDocs/exception_handling.md)[[13]](https://docs.python.org/3/whatsnew/3.11.html)：前端仍产出 `SETUP_FINALLY` / `POP_BLOCK` 等伪指令（编号 262–265），但在 `Python/assemble.c` 组装期彻底抹除，改将受保护指令区间编译进只读字节串 `PyCodeObject.co_exceptiontable`。

按 `calc/06.py` 复算：1,000 万轮不抛错 `try/except` 循环直接省去 2,000 万次分派（按 4 ns/次约省 80.0 ms）；配合同期 Python 3.11 精简异常内部表示（`bpo-45711`），即便真正捕获异常的冷路径耗时也反而缩减约 10%[[13]](https://docs.python.org/3/whatsnew/3.11.html)。

### 3.2 `SXdddddd` 6-bit varint 编码拆解与真实字节码验证

异常表逻辑上是一组按 2 B 代码单元偏移升序排列的 5 元组 `(start, end, target, depth, push_lasti)`[[3]](https://github.com/python/cpython/blob/v3.15.3/InternalDocs/exception_handling.md)。为兼顾紧凑存储与变长二分查找，`Python/assemble.c` 采用带起始哨兵位的 6-bit varint（`SXdddddd`）：

- 先压缩为四整数 `(start, end - start, target, (depth << 1) | lasti)`；
- 字节位域中，bit 7（`S = 0x80`）仅在条目首字节置 1 充当二分回退边界，bit 6（`X = 0x40`）为大端续传位，低 6 位 `dddddd` 承载有效载荷（单字节覆盖 0..63，五字节覆盖上限 $`2^{30}`$ 代码单元）。

校验 `InternalDocs/exception_handling.md` 规范算例：`(start=20, end=28, target=100, depth=3, lasti=False)` 化为 `(20, 8, 100, 6)`，其中 `target = 100 = (1 << 6) + 36` 编码为 `65, 36`，首字节 `128 | 20 = 148`，整条仅占 5 B：`[148, 8, 65, 36, 6]`[[3]](https://github.com/python/cpython/blob/v3.15.3/InternalDocs/exception_handling.md)。

在本机实测 Python 3.14.7（编码与 CPython 3.15.3 `Python/assemble.c` 完全一致）反汇编最小函数，直观可见零开销 `try` 路径与 12 B 异常表[[17]](https://docs.python.org/3/library/dis.html)：

```python
# 本地实测环境：Python 3.14.7（与 CPython 3.15.3 assemble_exception_table 一致）
def f(x):
    try:
        return x + 1
    except TypeError:
        return -1
```

`dis.dis(f)` 真实输出（摘录核心指令与 `ExceptionTable`）：

```text
   3           RESUME                   0
   4           NOP
   5   L1:     LOAD_FAST_BORROW         0 (x)
               LOAD_SMALL_INT           1
               BINARY_OP                0 (+)
       L2:     RETURN_VALUE

  --   L3:     PUSH_EXC_INFO
   6           LOAD_GLOBAL              0 (TypeError)
               CHECK_EXC_MATCH
               POP_JUMP_IF_FALSE        6 (to L5)
               ...
   7           LOAD_CONST               1 (-1)
               SWAP                     2
       L4:     POP_EXCEPT
               RETURN_VALUE

   6   L5:     RERAISE                  0
  --   L6:     COPY                     3
               POP_EXCEPT
               RERAISE                  1
ExceptionTable:
  L1 to L2 -> L3 [0]
  L3 to L4 -> L6 [1] lasti
  L5 to L6 -> L6 [1] lasti
# list(f.__code__.co_exceptiontable) == [130, 8, 11, 0, 139, 13, 27, 3, 154, 1, 27, 3] (12 B)
```

对照 `calc/06.py` 复算，12 B 对应 3 条各 4 B 表项：首条 `[130, 8, 11, 0]` 覆盖偏移 `130 - 128 = 2`（`L1`）起 8 个代码单元（含内联缓存）至 `L2`，抛错跳 `11`（`L3`）、栈深 0、`lasti = False`；后两条 `[139, 13, 27, 3]` 与 `[154, 1, 27, 3]` 保护 `except` 块内部，栈深 `3 >> 1 = 1` 且 `lasti = 1`，确保 `RERAISE 1` 保留原始报错偏移。整个 `L1 -> L2` 热路径无任何异常指令。

### 3.3 `get_exception_handler()` 混合查找与 `exception_unwind` 退栈展开

字节码触发 `ERROR_IF` 跳转至 `Python/bytecodes.c:6475-6560` 后，按四步接管控制流[[8]](https://github.com/python/cpython/blob/v3.15.3/Python/bytecodes.c)：

![零开销异常表经二分查找与退栈展开接管控制流](assets/06-ceval-frames-bytecode/fig-07.svg)

1. **物化帧并挂接回溯**：若帧已完整，调 `_PyFrame_GetFrameObject()` 与 `PyTraceBack_Here(f)` 追加回溯节点并触发 PEP 669 监控回调。
2. **混合二分 + 线性查表（`Python/ceval.h:458-508`）**：以 `offset = INSTR_OFFSET() - 1` 查表。表长超过 `MAX_LINEAR_SEARCH = 40` 字节时，每次取中点 `mid` 后向左回退至最近的 `MSB == 1` 首字节比较 `start_offset` 折半收窄，直至窗口不超 40 B 再转顺序扫描。按 `calc/06.py` 复算：32 B 短表 0 次二分；250 B 表（约 50 个 `try` 块）仅 3 次折半；4,096 B 巨表亦仅 7 次折半。
3. **退栈清槽与零分配压 `lasti`**：命中后将求值栈弹出至 `stackbase + level` 并对临时值执行 `PyStackRef_XCLOSE()`；若 `lasti` 为真，以 `PyStackRef_TagInt(frame_lasti)` 将指令偏移做成 62 位内联标签整数直接压栈（免堆分配），再压入异常对象并置 `next_instr = bytecode + handler` 重新派发[[8]](https://github.com/python/cpython/blob/v3.15.3/Python/bytecodes.c)。
4. **未命中冒泡父帧（`exit_unwind`）**：若 `handled == 0`，清栈、先摘链再退帧；若父帧 `owner == FRAME_OWNED_BY_INTERPRETER` 则直接向 C 返回 `NULL`，否则在父帧以 `CALL` 偏移继续展开。

### 3.4 与 PEP 657 细粒度列定位协同及字节码改写陷阱

与 `co_exceptiontable`（`bpo-40222`，管控制流跳转）同期在 Python 3.11 落地的是 PEP 657（Pablo Galindo Salgado、Batuhan Taskaya、Ammar Askar）——细粒度错误列定位表[[20]](https://peps.python.org/pep-0657/)。PEP 657 将每条指令的起止行列变长编码进 `co_linetable`（经 `code.co_positions()` 与 `PyCode_Addr2Location()` 暴露），支撑回溯打印 `^^^` 精准标出出错子表达式；内存敏感部署可通过 `-X no_debug_ranges` 或 `PYTHONNODEBUGRANGES=1` 关闭列定位，但 `co_exceptiontable` 关乎执行语义不可关闭。

零开销异常表也带来一项硬约束：凡字节码插桩工具调用 `code.replace(co_code=...)` 改动指令长度却不同步重写 `co_exceptiontable` 与 `co_linetable`，Python 3.11+ 不会在替换时报错，而会在抛错时悄然漏捕 `except` 甚至跳进 `CACHE` 槽触发 `Py_FatalError`[[1]](https://github.com/python/cpython/blob/v3.15.3/InternalDocs/interpreter.md)。所有 3.11+ 字节码改写器须将三者视作绑定三元组，或迁往 PEP 669 `sys.monitoring`。

---

## 第 4 章 · 双层栈保护：纯 Python 递归、硬件 C 栈红线与用户态切栈适配

### 4.1 从 C 递归计数器到 OS 硬件栈指针：3.12 → 3.14 → 3.15 演进

内联调用落地后，递归裂为两条物理边界迥异的路径：纯 Python 递归只耗每线程堆 `datastack`（14 槽函数每层 192 B）与 `py_recursion_remaining`（默认 `Py_DEFAULT_RECURSION_LIMIT = 1000`，受 `sys.setrecursionlimit()` 控制）[[18]](https://docs.python.org/3/library/sys.html)，零 C 栈增长；C 重入递归（C 扩展回调、内建类型 `__repr__`/`__eq__`、`json`/`pickle` 深层解析或 PEP 523 钩子）每层实打实吃掉数 KiB 原生 C 栈，击穿栈底保护页即硬崩溃 `SIGSEGV`。

Python 3.12 先将 `sys.setrecursionlimit()` 收窄为仅限 Python 代码并增设 C 递归计数器[[14]](https://docs.python.org/3/whatsnew/3.12.html)；但固定步数无法适配不同编译优化级别（`-O0` 与 `-O2` 栈帧差数倍）与不同平台线程栈大小。Python 3.14 遂移除 `c_recursion_remaining`[[15]](https://docs.python.org/3/whatsnew/3.14.html)，在 `Python/ceval.c:157-364` 直接向 OS 查询真实线程栈上下界，在 `_Py_EnterRecursiveCall()` 比对硬件栈指针与软硬红线[[5]](https://github.com/python/cpython/blob/v3.15.3/InternalDocs/stack_protection.md)[[6]](https://github.com/python/cpython/blob/v3.15.3/Python/ceval.c)：

```c
// Include/internal/pycore_pythonrun.h & Python/ceval.c (CPython 3.15.3)
#if (defined(Py_DEBUG) || defined(_Py_ADDRESS_SANITIZER) || defined(_Py_THREAD_SANITIZER))
#  define _PyOS_LOG2_STACK_MARGIN 12
#else
#  define _PyOS_LOG2_STACK_MARGIN 11
#endif
#define _PyOS_STACK_MARGIN (1 << _PyOS_LOG2_STACK_MARGIN)
#define _PyOS_STACK_MARGIN_BYTES (_PyOS_STACK_MARGIN * sizeof(void *))  // LP64: 16 KiB (Release) / 32 KiB (Debug)
#define _PyOS_MIN_STACK_SIZE (_PyOS_STACK_MARGIN_BYTES * 3)             // LP64 Release: 48 KiB (TSan: 192 KiB)

// 栈向低地址增长时：
//   c_stack_hard_limit = base + _PyOS_STACK_MARGIN_BYTES       (距栈底 16 KiB)
//   c_stack_soft_limit = base + _PyOS_STACK_MARGIN_BYTES * 2   (距栈底 32 KiB)
```

`_Py_CheckRecursiveCall()`（`Python/ceval.c:326-364`）按三区处置：安全区（`sp >= soft_limit`）内联单次比较零开销放行；软红线（`hard_limit <= sp < soft_limit`）留 16–32 KiB 空间抛出可捕获的 `RecursionError: Stack overflow (used <N> kB)`；硬红线（`base <= sp < hard_limit`）说明异常处理自身耗尽余量，调 `Py_FatalError("Unrecoverable stack overflow")` 优雅中止[[5]](https://github.com/python/cpython/blob/v3.15.3/InternalDocs/stack_protection.md)。跨平台栈界由 `hardware_stack_limits()` 获取（Windows `GetCurrentThreadStackLimits`、macOS `pthread_get_stackaddr_np`/`stacksize_np`、Linux/BSD `pthread_getattr_np` 扣 `guard_size`），无 OS 接口时退回 `Py_C_STACK_SIZE`（默认 4,000,000 B 即 3.81 MiB，Android 1.14 MiB，s390x 312.50 KiB）[[6]](https://github.com/python/cpython/blob/v3.15.3/Python/ceval.c)。

### 4.2 glibc 8 MiB vs Alpine musl 128 KiB 的定量鸿沟与栈窗口护栏

硬件栈检测立刻放大了容器基础镜像的栈容量差异。按 `calc/06.py` 复算（LP64 Release，扣 32 KiB 软红线，按 4 KiB/层 C 重入帧估算）：

| 运行环境（`calc/06.py`） | 默认线程 C 栈 | 扣保护页与 32 KiB 软红线后可用空间 | 约可承受 C 重入深度（4 KiB/层） | 纯 Python 内联 1,000 层 C 栈消耗 |
|---|---|---|---|---|
| Linux glibc 主/工作线程 | 8,192 KiB（8 MiB） | 8,160.0 KiB | ~2,040 层 | 0 B（`datastack` 占 187.50 KiB） |
| macOS `pthread` 工作线程 | 512 KiB | 480.0 KiB | ~120 层 | 0 B |
| Alpine Linux `musl` 工作线程 | 128 KiB（含 4 KiB 保护页） | 92.0 KiB | ~23 层 | 0 B |

同一份含 C 扩展递归回调的服务，在 glibc 镜像可跑百余层，换上 Alpine `musl` 后工作线程过第 23 层便精准触发 `RecursionError: Stack overflow`。且 `musl` 主线程的 `pthread_getattr_np()` 仅返回当前已映射栈页而非完整 `RLIMIT_STACK`，CPython 3.15.3 已在 `Python/ceval.c:192-213` 针对主线程（`gettid() == getpid()`）以 `getrlimit(RLIMIT_STACK)` 修正（见第 5.2 节 `cpython#131338`）[[6]](https://github.com/python/cpython/blob/v3.15.3/Python/ceval.c)[[28]](https://github.com/python/cpython/issues/131338)。

而面对 C++ Boost `make_fcontext()`、`swapcontext`、Windows Fibers 或 `greenlet` 等用户态切栈，切入堆上备用栈后栈指针跳出原 `[base, top]` 区间；CPython 3.15.3 在 `Include/internal/pycore_ceval.h:218` 将 `_Py_MakeRecCheck()` 收窄为 32 KiB 窗口 `[soft_limit - 2 * MARGIN, soft_limit)`，仅在栈指针真正逼近本线程已知栈底时触发检查，放行合法异栈执行[[5]](https://github.com/python/cpython/blob/v3.15.3/InternalDocs/stack_protection.md)[[29]](https://github.com/python/cpython/issues/139653)。

### 4.3 Python 3.15 `SetStackProtection` C API 与 PEP 831 默认帧指针

为让备用协程栈本身同样受 CPython 栈保护守护，Python 3.15（`gh-139653`，Victor Stinner）在 `Python/ceval.c:291-320` 新增两个非稳定 C API[[6]](https://github.com/python/cpython/blob/v3.15.3/Python/ceval.c)[[16]](https://docs.python.org/3/whatsnew/3.15.html)：

- `PyUnstable_ThreadState_SetStackProtection(tstate, stack_start_addr, stack_size)`：切入协程栈时登记新栈地址与尺寸（强校验 `stack_size >= 48 KiB`，TSan 下 `>= 192 KiB`）。
- `PyUnstable_ThreadState_ResetStackProtection(tstate)`：切回 OS 原生线程栈时从 `c_stack_init_base` / `c_stack_init_top` 一键复原。

同期落地的 PEP 831（Pablo Galindo Salgado、Ken Jin、Savannah Ostrowski、Diego Russo，Python 3.15）在支持平台默认启用 `-fno-omit-frame-pointer` 与 `-mno-omit-leaf-frame-pointer` 并透传至 `sysconfig`，令 `perf`、eBPF 与 `py-spy` 无需 DWARF 即可高速贯通原生 C 栈与 Python 帧栈（提供 `--without-frame-pointers` 退出项）[[16]](https://docs.python.org/3/whatsnew/3.15.html)[[22]](https://peps.python.org/pep-0831/)。

![遇到栈溢出先判纯 Python 还是 C 栈切栈边界](assets/06-ceval-frames-bytecode/fig-08.svg)

线上遇栈溢出可按上图四步分流：看文案分清 `maximum recursion depth exceeded`（纯 Python 计数）与 `Stack overflow (used X kB)`（硬件 C 栈）；纯 Python 改迭代或预算 `datastack` 内存后再调上限；C 栈告警排查 Alpine `musl` 线程栈（`threading.stack_size()`）或切栈宿主接入 `SetStackProtection`；切忌用 `sys.setrecursionlimit(100000)` 企图绕过 C 栈红线。

---

## 第 5 章 · 典型故障与公开事故：编译器基线退化、硬件栈误杀与帧所有权悬空指针

### 5.1 【公开事故】Python 3.14 Tail-Call 解释器基准误算事件：LLVM 19 尾复制退化把基线跳点从 332 压到 3（2025 年 1–3 月）

- **时间与组织**：2025 年 1 月 6 日 Ken Jin 提交 `python/cpython#128563` 引入尾调用解释器[[25]](https://github.com/python/cpython/issues/128563)；2025 年 3 月 9 日系统工程师 Nelson Elhage 公开反汇编调查报告[[26]](https://blog.nelhage.com/post/cpython-tail-call/)；同月 LLVM 合入修复 PR `#114990`[[27]](https://github.com/llvm/llvm-project/pull/114990)，CPython 随后更正官方基准数据[[15]](https://docs.python.org/3/whatsnew/3.14.html)。
- **现象**：`--with-tail-call-interp` 合入初期公布跨平台 `pyperformance` 几何平均提速 10%–15%，多位使用 Clang 19 复测的开发者亦跑出约 10% 幅度[[26]](https://blog.nelhage.com/post/cpython-tail-call/)。
- **根因**：Nelson Elhage 交叉对照 GCC 与 Clang 18 时发现 Clang 19 编译的普通对照组异常偏慢，反汇编 `_PyEval_EvalFrameDefault` 统计间接跳转指令 `egrep -c 'jmp\s+\*'` 给出铁证：Clang 18 存在 332 条独立 `jmp *`，而 Clang 19 骤降至仅 3 条[[26]](https://blog.nelhage.com/post/cpython-tail-call/)。原来 LLVM 处理 `computed-gotos` 时先合并为单个 `indirectbr`，代码生成阶段再靠 `TailDuplicator` 复制回各操作码尾部；LLVM 19 新增默认阈值 16 的尾复制规模上限，导致巨型解释器循环触发熔断放弃复制，对照组退化回单跳转点 `switch-case`，平白虚增约 10% 相对差幅[[26]](https://blog.nelhage.com/post/cpython-tail-call/)[[27]](https://github.com/llvm/llvm-project/pull/114990)。

![LLVM 19 尾复制退化把基线拖慢制造尾调用虚高收益](assets/06-ceval-frames-bytecode/fig-09.svg)

- **修复与后续**：LLVM PR `#114990` 豁免 `computed-gotos` 后恢复正常跳点数（Clang 19 旧版可传 `-mllvm -tail-dup-pred-size=5000` 绕过）；Ken Jin 在 `cpython#128563` 与 Python 3.14 What's New 公开致歉并将 Clang 19+ 真实收益下修至 3%–5%[[15]](https://docs.python.org/3/whatsnew/3.14.html)[[25]](https://github.com/python/cpython/issues/128563)。尾调用架构仍于 Python 3.15 在长期无 `computed-gotos` 的 Windows MSVC 18 上兑现了扎实的 15%–20% 实测提速[[16]](https://docs.python.org/3/whatsnew/3.15.html)。

### 5.2 【公开事故】Python 3.14 硬件 C 栈保护误伤 Alpine musl 与 KiCad / Halide 用户态切栈（2025 年 3–11 月）

- **时间与组织**：先后报于 `python/cpython#131338`（2025 年 3 月 16 日，Alpine Linux `musl` 构建）[[28]](https://github.com/python/cpython/issues/131338) 与 `python/cpython#139653`（2025 年 10 月 6 日，Victor Stinner 围绕开源 EDA 软件 KiCad 提交，编译器框架 Halide 维护者随后确认同款崩溃）[[29]](https://github.com/python/cpython/issues/139653)。
- **现象**：Alpine `musl` 上合入硬件栈检查（`GH-130398`）后，`test_lru_recursion` 等正常单测直接报 `RecursionError: Stack overflow (used 96 kB) while calling a Python object`；KiCad（Boost `make_fcontext()` 协程）与 Halide（`makecontext`/`swapcontext` 与 Windows Fibers）切入备用栈回调 Python 3.14 时，立即触发带负数已用栈体积的 `Fatal Python error: Unrecoverable stack overflow` 强行中止进程[[28]](https://github.com/python/cpython/issues/131338)[[29]](https://github.com/python/cpython/issues/139653)。
- **根因与修复**：`musl` 主线程 `pthread_getattr_np()` 仅报已映射栈页而非完整 `RLIMIT_STACK`，CPython 在 `Python/ceval.c:192-213` 为主线程回退 `getrlimit(RLIMIT_STACK)`；切栈崩溃源于单侧栈底比对，CPython 将 `_Py_MakeRecCheck()` 改为 32 KiB 窄窗口护栏（`GH-141711`）并在 3.15 新增 `PyUnstable_ThreadState_SetStackProtection()` 根治[[6]](https://github.com/python/cpython/blob/v3.15.3/Python/ceval.c)[[29]](https://github.com/python/cpython/issues/139653)。

### 5.3 【公开事故】Zulip 测试套件在 Python 3.11 零开销栈帧下触发 `_PyInterpreterFrame` 所有权悬空指针段错误（2023 年 6–8 月）

- **时间与组织**：2023 年 6 月 25 日 Zulip 维护者 Anders Kaseorg 提交 `python/cpython#106092`（2023 年 8 月 1 日修复关闭，从 Zulip 基于 Django 与 `coverage --timid` 的测试套件提取最小复现），影响 Python 3.11.4 与 3.12.0b3[[30]](https://github.com/python/cpython/issues/106092)。
- **现象与根因**：深层对象图销毁触及递归销毁阈值时，`_PyTrash_begin` 将 `PyFrameObject` 延后放入垃圾桶（trashcan），而其底层 `_PyInterpreterFrame` 已先一步释放或复用；稍后垃圾桶清空调用 `frame_dealloc` 解引用 `f->f_frame`，触发释放后使用段错误（`SIGSEGV`）[[30]](https://github.com/python/cpython/issues/106092)。
- **修复与演进**：CPython 修复了 `frame_dealloc` 在垃圾桶路径的生命周期解耦，并连同 `GH-99729`（先摘链后清理）、显式四态 `owner` 枚举与 `take_ownership()` 临界区保护固化了帧所有权状态机[[9]](https://github.com/python/cpython/blob/v3.15.3/Python/frame.c)。

### 5.4 【示意】2,000 req/s 在线规则引擎在热路径帧物化与 musl 缩栈下的内存泄漏与崩溃算例

以下为按机制构造的示意场景，数字为算例（全部由 `calc/06.py` 复算产出），不对应任何真实公司。

某部署在 Python 3.15 容器中的规则引擎，单 Worker 承载 2,000 req/s，每请求穿过 12 层纯 Python 调用（平均 14 槽/帧，标准 LP64 `_PyInterpreterFrame` 占 192 B，物化 `PyFrameObject` 占 280 B）。三种运维形态定量对照如下：

| 配置形态（`calc/06.py`） | 每秒帧物化数 | 帧内存周转 / 滞留规模 | 故障特征 |
|---|---|---|---|
| 形态 A：正常热路径（无 `sys._getframe`） | 0 个/s | 单请求仅在 16 KiB `datastack` 移动 2,304 B，返回即拨回 | 零堆分配、零 GC 追踪，单块连放 85 帧 |
| 形态 B：热路径审计中间件每请求爬 12 帧并缓存 10,000 条 | 24,000 个/s | 每秒堆分配 6.41 MiB 帧壳；缓存 10,000 条最内帧钉死 32.04 MiB 帧链 + 156.25 MiB 局部（16 KiB/请求）= 188.29 MiB 永久滞留 | 高频分配推高 GC 停顿，环形缓存不剥离帧对象致单 Worker 稳态虚高 188.29 MiB RSS |
| 形态 C：切 Alpine `musl` 128 KiB 工作线程且含 30 层 C→Python 回调 | 按需触发 | 30 层 C 重入需 120.0 KiB，超 musl 扣保护页与 32 KiB 软红线后的 92.0 KiB 上限 | 第 23 层必抛 `RecursionError: Stack overflow`；对照纯 Python 500 层仅用 93.75 KiB `datastack` 与 0 B C 栈 |

---

## 第 6 章 · Runbook：虚拟机分派验证、帧物化治理与双层栈保护上线检查

- [ ] **核验解释器分派后端与间接跳转点数**：执行 `python3.15 -c "import sysconfig; print(sysconfig.get_config_var('CONFIG_ARGS'), sysconfig.get_config_var('CC'))"`，并用 `objdump -d $(which python3.15) | grep -A 5000 '<_PyEval_EvalFrameDefault>:' | grep -c 'jmp.*\*'` 抽检跳转点[[26]](https://blog.nelhage.com/post/cpython-tail-call/)；Clang 19 `computed-gotos` 跳点少于 50 时，升级至含 LLVM PR `#114990` 的 LLVM 20.1.1+ 或开启 `--with-tail-call-interp` + PGO[[27]](https://github.com/llvm/llvm-project/pull/114990)。
- [ ] **尾调用构建必配 PGO 并做双基线压测**：启用 `--with-tail-call-interp` 时同时开启 `--enable-optimizations`（PGO），对照 GCC 与正常 Clang `computed-gotos` 双基线核验业务收益[[15]](https://docs.python.org/3/whatsnew/3.14.html)；Windows 64 位升至 3.15 后确认命中 MSVC 18 尾调用构建并复核 CPU 降幅（预期 14%–20%）[[16]](https://docs.python.org/3/whatsnew/3.15.html)。
- [ ] **关闭热路径标准库 `logging` 无谓爬栈**：若高频日志 `Formatter` 未用 `%(filename)s`、`%(lineno)d`、`%(funcName)s`，初始化阶段置 `logging._srcfile = None` 并关闭 `logThreads`/`logProcesses`；压测验证每秒 `PyFrameObject` 分配趋近 0。
- [ ] **清查热路径 `sys._getframe()` 与 `inspect.stack()`**：全局扫描 `sys._getframe`、`inspect.currentframe`、`inspect.stack` 与 `traceback.extract_stack`，>100 QPS 路径禁用 `inspect.stack()`；确需采样调用方时限深度且只取字符串 `(co_filename, f_lineno, co_name)`，不在缓存或队列留存帧对象。
- [ ] **压测校验帧与异常回溯零滞留**：含 1% 报错率压测 10 分钟后统计 `gc.get_objects()` 中 `types.FrameType` 实例数；稳态超过工作线程数 5 倍时，定位持 `f_back` 或 `__traceback__` 的容器并改存文本或显式调 `frame.clear()`。
- [ ] **审计第三方字节码改写库与 `co_exceptiontable` 兼容性**：升级 Python 3.11+（含 3.15）前扫描 `CodeType.replace(co_code=...)` 调用；凡未同步重写 `co_exceptiontable` 与 `co_linetable` 的插桩工具迁至 PEP 669 `sys.monitoring`，并在 CI 加跑 `try/except/finally` 与 `except*` 回归。
- [ ] **按内存预算权衡 PEP 657 `-X no_debug_ranges`**：超大规模边缘/无服务器镜像可实测 `PYTHONNODEBUGRANGES=1` 省下的常驻内存[[20]](https://peps.python.org/pep-0657/)；常规在线服务保持默认以保留精准 `^^^` 列定位。
- [ ] **拦截生产误挂 PEP 523 `eval_frame` 钩子**：启动自检确认未加载老式接管 `interp->eval_frame` 的调试或 APM 代理，防止 `CALL_PY_EXACT_ARGS` 退化令纯 Python 调用回落 C 栈重入[[19]](https://peps.python.org/pep-0523/)。
- [ ] **核对 Alpine `musl` 工作线程 C 栈预算**：容器内检查 `threading.stack_size()` 与 `ulimit -s`；`musl` 镜像（默认 128 KiB 仅余 92 KiB）存在 C 扩展回调时，启动早期设 `threading.stack_size(2 * 1024 * 1024)` 或切回 glibc 基础镜像[[28]](https://github.com/python/cpython/issues/131338)。
- [ ] **为用户态切栈宿主接入 3.15 栈保护 API**：Boost `make_fcontext`、`swapcontext` 或 `greenlet` 宿主升级至 3.15（或含 `GH-141711` 的 3.14 补丁），切栈点成对调用 `PyUnstable_ThreadState_SetStackProtection()` / `ResetStackProtection()`，并保证协程栈 `>= 48 KiB`（TSan `>= 192 KiB`）[[6]](https://github.com/python/cpython/blob/v3.15.3/Python/ceval.c)[[29]](https://github.com/python/cpython/issues/139653)。
- [ ] **收敛 `sys.setrecursionlimit()` 上限并开启 `faulthandler`**：审计代码禁止为掩盖 C 栈溢出把上限盲调至 >5,000；生产入口开启 `-X faulthandler`，确保第三方 C 扩展漏检栈红线致 `SIGSEGV` 时仍能打印完整 Python 调用栈[[18]](https://docs.python.org/3/library/sys.html)。
- [ ] **校验 PEP 831 默认帧指针链路完整**：在 Python 3.15 宿主机跑 `python3.15 -c "import sysconfig; print(sysconfig.get_config_var('CFLAGS'))"` 确认含 `-fno-omit-frame-pointer`[[22]](https://peps.python.org/pep-0831/)，并核查自研 C/Rust 扩展未误加 `-fomit-frame-pointer`，保障 `perf`、eBPF 与 Tachyon 采样不断栈。

---

## 延伸阅读

- **本书相邻篇目**：
  - [PY-05｜编译与虚拟机｜PEG 解析器、AST、符号表与字节码编译管线](./05-peg-parser-ast-compiler.md) — 字节码流、`co_exceptiontable` 与 `co_linetable` 在 `Python/assemble.c` 中的生成过程。
  - [PY-07｜编译与虚拟机｜PEP 659 自适应特化、Tier 2 微操作与 Copy-and-Patch JIT](./07-adaptive-specializer-jit.md) — `co_code_adaptive` 内联缓存如何原地特化并晋升至 Tier 2 微操作与 JIT。
  - [PY-08｜编译与虚拟机｜函数对象、闭包 Cell、绑定方法与 Vectorcall 协议](./08-functions-closures-vectorcall.md) — 实参如何沿 Vectorcall 与内联帧高效传递。
  - [PY-09｜语言机制与异步｜迭代器协议、生成器状态机与 yield from 委派](./09-iterators-generators-yield.md) — `_PyGenObject` 内嵌 `_PyInterpreterFrame` 与 `FRAME_OWNED_BY_GENERATOR` 挂起恢复机制。
  - [PY-11｜语言机制与异步｜ContextVar、HAMT 持久化字典与异常组传播](./11-contextvars-hamt-exceptions.md) — `__traceback__` 持帧循环引用与 PEP 654 `except*` 展开细节。
  - [PY-22｜生态、扩展与诊断｜PEP 669 零开销监控、Tachyon 采样剖析与进程外调试](./22-monitoring-tachyon-debugging.md) — `base_frame` 哨兵、`last_profiled_frame` 高水位缓存与 PEP 669 局部插桩。
- **兄弟系列在线对照**：
  - [SRE-Runtime](https://zyaochen.github.io/sre-runtime/) — 线上多语言运行时内存、帧与尾延迟治理视角。
  - [Go 源码长卷](https://zyaochen.github.io/go-source-scroll/) — 对照 Go 可扩容连续 goroutine 栈（2 KiB 起步）与 CPython 双栈设计的架构分野。
  - [SRE-System](https://zyaochen.github.io/sre-system/) — CPU 分支目标缓冲（BTB）、栈保护页与 glibc / musl 线程栈底层机理。

## 参考文献

[1] CPython Core Developers. CPython 3.15.3 `InternalDocs/interpreter.md` (2026) [https://github.com/python/cpython/blob/v3.15.3/InternalDocs/interpreter.md](https://github.com/python/cpython/blob/v3.15.3/InternalDocs/interpreter.md)

[2] CPython Core Developers. CPython 3.15.3 `InternalDocs/frames.md` (2026) [https://github.com/python/cpython/blob/v3.15.3/InternalDocs/frames.md](https://github.com/python/cpython/blob/v3.15.3/InternalDocs/frames.md)

[3] CPython Core Developers. CPython 3.15.3 `InternalDocs/exception_handling.md` (2026) [https://github.com/python/cpython/blob/v3.15.3/InternalDocs/exception_handling.md](https://github.com/python/cpython/blob/v3.15.3/InternalDocs/exception_handling.md)

[4] CPython Core Developers. CPython 3.15.3 `InternalDocs/stackrefs.md` (2026) [https://github.com/python/cpython/blob/v3.15.3/InternalDocs/stackrefs.md](https://github.com/python/cpython/blob/v3.15.3/InternalDocs/stackrefs.md)

[5] CPython Core Developers. CPython 3.15.3 `InternalDocs/stack_protection.md` (2026) [https://github.com/python/cpython/blob/v3.15.3/InternalDocs/stack_protection.md](https://github.com/python/cpython/blob/v3.15.3/InternalDocs/stack_protection.md)

[6] CPython Core Developers. CPython 3.15.3 `Python/ceval.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Python/ceval.c](https://github.com/python/cpython/blob/v3.15.3/Python/ceval.c)

[7] CPython Core Developers. CPython 3.15.3 `Python/ceval_macros.h` (2026) [https://github.com/python/cpython/blob/v3.15.3/Python/ceval_macros.h](https://github.com/python/cpython/blob/v3.15.3/Python/ceval_macros.h)

[8] CPython Core Developers. CPython 3.15.3 `Python/bytecodes.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Python/bytecodes.c](https://github.com/python/cpython/blob/v3.15.3/Python/bytecodes.c)

[9] CPython Core Developers. CPython 3.15.3 `Python/frame.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Python/frame.c](https://github.com/python/cpython/blob/v3.15.3/Python/frame.c)

[10] CPython Core Developers. CPython 3.15.3 `Include/internal/pycore_interpframe_structs.h` (2026) [https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_interpframe_structs.h](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_interpframe_structs.h)

[11] CPython Core Developers. CPython 3.15.3 `Include/internal/pycore_frame.h` (2026) [https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_frame.h](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_frame.h)

[12] CPython Core Developers. CPython 3.15.3 `Include/internal/pycore_stackref.h` (2026) [https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_stackref.h](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_stackref.h)

[13] Python Documentation. What's New In Python 3.11: Faster CPython (2022) [https://docs.python.org/3/whatsnew/3.11.html](https://docs.python.org/3/whatsnew/3.11.html)

[14] Python Documentation. What's New In Python 3.12: Stack Overflow Protection & Recursion Limit (2023) [https://docs.python.org/3/whatsnew/3.12.html](https://docs.python.org/3/whatsnew/3.12.html)

[15] Python Documentation. What's New In Python 3.14: Tail-Calling Interpreter & Borrow Opcodes (2025) [https://docs.python.org/3/whatsnew/3.14.html](https://docs.python.org/3/whatsnew/3.14.html)

[16] Python Documentation. What's New In Python 3.15: Windows Tail-Calling Interpreter, PEP 831 & Stack Protection API (2026) [https://docs.python.org/3/whatsnew/3.15.html](https://docs.python.org/3/whatsnew/3.15.html)

[17] Python Documentation. `dis` — Disassembler for Python bytecode (2026) [https://docs.python.org/3/library/dis.html](https://docs.python.org/3/library/dis.html)

[18] Python Documentation. `sys` — System-specific parameters and functions (2026) [https://docs.python.org/3/library/sys.html](https://docs.python.org/3/library/sys.html)

[19] Brett Cannon, Dino Viehland. PEP 523 – Adding a frame evaluation API to CPython (2016) [https://peps.python.org/pep-0523/](https://peps.python.org/pep-0523/)

[20] Pablo Galindo Salgado, Batuhan Taskaya, Ammar Askar. PEP 657 – Include Fine Grained Error Locations in Tracebacks (2021) [https://peps.python.org/pep-0657/](https://peps.python.org/pep-0657/)

[21] Mark Shannon, Tian Gao. PEP 667 – Consistent views of namespaces (2024) [https://peps.python.org/pep-0667/](https://peps.python.org/pep-0667/)

[22] Pablo Galindo Salgado, Ken Jin, Savannah Ostrowski, Diego Russo. PEP 831 – Frame Pointers Everywhere: Enabling System-Level Observability for Python (2026) [https://peps.python.org/pep-0831/](https://peps.python.org/pep-0831/)

[23] GNU Project. Labels as Values — Using the GNU Compiler Collection (GCC) (2026) [https://gcc.gnu.org/onlinedocs/gcc/Labels-as-Values.html](https://gcc.gnu.org/onlinedocs/gcc/Labels-as-Values.html)

[24] LLVM / Clang Project. Attributes in Clang: `musttail` and `preserve_none` (2026) [https://clang.llvm.org/docs/AttributeReference.html](https://clang.llvm.org/docs/AttributeReference.html)

[25] Ken Jin (CPython). Issue #128563: A new tail-calling interpreter for significantly better interpreter performance (2025) [https://github.com/python/cpython/issues/128563](https://github.com/python/cpython/issues/128563)

[26] Nelson Elhage. Performance of the Python 3.14 tail-call interpreter (2025) [https://blog.nelhage.com/post/cpython-tail-call/](https://blog.nelhage.com/post/cpython-tail-call/)

[27] LLVM Project (`dianqk`). Pull Request #114990: [TailDuplicator] Do not restrict the computed gotos (2024–2025) [https://github.com/llvm/llvm-project/pull/114990](https://github.com/llvm/llvm-project/pull/114990)

[28] CPython Contributors. Issue #131338: Stack overflow test errors in Alpine after GH-130398 (2025) [https://github.com/python/cpython/issues/131338](https://github.com/python/cpython/issues/131338)

[29] Victor Stinner et al. (CPython). Issue #139653: Python 3.14 stack overflow detection is incompatible with C++ Boost `make_fcontext()` coroutines (2025) [https://github.com/python/cpython/issues/139653](https://github.com/python/cpython/issues/139653)

[30] Anders Kaseorg et al. (Zulip / CPython). Issue #106092: Segmentation fault in 3.11.4, 3.12.0b3; `_PyInterpreterFrame` ownership issue (2023) [https://github.com/python/cpython/issues/106092](https://github.com/python/cpython/issues/106092)

---

上一篇：[PY-05｜编译与虚拟机｜PEG 解析器、AST、符号表与字节码编译管线](./05-peg-parser-ast-compiler.md) · [目录](./README.md) · 下一篇：[PY-07｜编译与虚拟机｜PEP 659 自适应特化、Tier 2 微操作与 Copy-and-Patch JIT](./07-adaptive-specializer-jit.md)
