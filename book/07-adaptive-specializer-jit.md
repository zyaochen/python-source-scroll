# PY-07｜编译与虚拟机｜PEP 659 自适应特化、Tier 2 微操作与 Copy-and-Patch JIT

> **一句话**：CPython 3.15 将字节码加速拆为两道前后衔接的引擎——默认开启的 PEP 659 自适应特化器原地改写热指令并用指数退避隔离多态抖动；实验性 Tier 2 在热循环录制真实执行路径、经抽象解释与三槽栈顶寄存器缓存优化为微操作，再由 PEP 744 Copy-and-Patch 编译器把预编译机器码模板拼进只读可执行页。
>
> 🎯 **这篇文档解决什么问题**：讲清 `Python/specialize.c` 的 Quickening、`CACHE` 槽布局、`tp_version_tag` 守卫与 53 次冷却加质数退避如何划定特化盈亏线，讲清 `Python/optimizer.c` 与 `Python/optimizer_analysis.c` 如何在 3.15 转向 `TRACE_RECORD` 真实追踪并用 256 位布隆过滤器维护依赖失效，讲清 `Python/jit.c` 零运行期 LLVM 依赖的页布局与 16 KiB 页对齐内存税、2026 年 10 月 PEP 836 撤回与 12 月指导委员会拟移出主线后的走向，并给出五类执行引擎选型矩阵、三起公开事故复盘与 12 条 Runbook 检查项。
>
> 使用方式：适合排查纯 Python 计算热点、诊断多态调用点与元编程性能退化、评估启用 `PYTHON_JIT=1` 或迁往 PyPy / CinderX / 原生扩展的工程师。文中源码锚定 CPython 3.15.3，公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

- **结论 1（PEP 659 靠内联缓存与指数退避控住成本）**：CPython 3.15.3 为 22 个操作码预留内联 `CACHE` 槽（18 个自适应家族共 91 条特化指令，含 90 条 `129..218` 含参特化码与无参 `BINARY_OP_INPLACE_ADD_UNICODE = 3`，外加 4 条 `0x5555` 分支历史指令）[[1]](https://peps.python.org/pep-0659/)[[3]](https://github.com/python/cpython/blob/v3.15.3/Python/specialize.c)[[4]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_code.h)。热指令第 2 次执行触发特化（`ADAPTIVE_WARMUP_VALUE = 1`），命中零计数写回；守卫失效经 53 次冷却（`ADAPTIVE_COOLDOWN_VALUE = 52`）再重特化，失败按 2 → 7 → 31 → 127 → 509 → 2,053 → 8,191 质数阶退避[[5]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_backoff.h)。
- **结论 2（单指令特化存在版本熔断与跨指令天花板）**：属性与方法特化依赖 `tp_version_tag`（`MAX_VERSIONS_PER_CLASS = 1000`，全局静态上限 `_Py_MAX_GLOBAL_TYPE_VERSION_TAG = 131071`）[[6]](https://github.com/python/cpython/blob/v3.15.3/Objects/typeobject.c)。虽在 Python 3.11 带来 10%–60% 提速（几何平均约 1.25x）[[2]](https://docs.python.org/3/whatsnew/3.11.html)，但单字节码视野无法消除相邻指令间的重复守卫、临时引用计数与栈搬运。
- **结论 3（Tier 2 在 3.15 升级为真实路径录制与三槽寄存器缓存）**：Python 3.15 用 `TRACE_RECORD` 真实录制替代 3.14 静态投影[[12]](https://github.com/python/cpython/blob/v3.15.3/InternalDocs/jit.md)[[19]](https://docs.python.org/3/whatsnew/3.15.html)。回边 4,001 次或函数入口 8,191 次触发追踪，单迹预算 `FITNESS_INITIAL = 2500`（上限 `UOP_MAX_TRACE_LENGTH = 2510`）、内联深上限 16、侧退出链深上限 4[[8]](https://github.com/python/cpython/blob/v3.15.3/Python/optimizer.c)[[10]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_optimizer.h)。抽象解释器在 655 条基础微操作上做类型传播与唯一引用就地算术，经 `stack_allocate()` 叠加 3 槽栈顶缓存（扩至 1,663 条变体），以 256 位（`k = 6`）布隆过滤器追踪依赖失效[[9]](https://github.com/python/cpython/blob/v3.15.3/Python/optimizer_analysis.c)。
- **结论 4（Copy-and-Patch JIT 在 3.15 提速 7%–12%，但 3.16 将暂退主线）**：`Python/jit.c` 借构建期 LLVM 21 生成的模板在运行期零依赖拼装可执行页（上限 `PY_MAX_JIT_CODE_SIZE = 1 MiB - 1`）并切为 W^X[[13]](https://github.com/python/cpython/blob/v3.15.3/Python/jit.c)[[14]](https://peps.python.org/pep-0744/)。Python 3.15 官方 `pyperformance` 几何平均提速达 x86-64 Linux 7%–8%、AArch64 macOS 11%–12%（区间 -15% 至 >+100%），伴随约 10%–20% 内存代价且互斥 Free-Threading[[18]](https://docs.python.org/3/whatsnew/3.14.html)[[19]](https://docs.python.org/3/whatsnew/3.15.html)。2026 年 10 月 PEP 836 撤回后，指导委员会于 12 月通知从 `main`（3.16）移出实验性 JIT，3.13–3.15 保留可选并继续修补[[20]](https://peps.python.org/pep-0836/)[[21]](https://discuss.python.org/t/an-announcement-from-the-steering-council-regarding-the-jit-project/107638/45)。
- **结论 5（真实故障集中在版本失效、页对齐税与特化盲区）**：元类修改未联动失效子类 `tp_version_tag` 曾致 SymPy 非确定性报错（`cpython#94822`）[[27]](https://github.com/python/cpython/issues/94822)；页粒度 `mmap` 在 16 KiB 页 macOS 上造成 71.0% 填充浪费并推高 M1 RSS 至约 80%（`cpython#116017`/`#119730`）[[28]](https://github.com/python/cpython/issues/116017)[[29]](https://github.com/python/cpython/issues/119730)；全局字符串 `+=` 落入特化盲区引发约 100 倍退化（`cpython#99862`）[[30]](https://github.com/python/cpython/issues/99862)。

本篇沿全书四维展开：结构维度拆解 `CACHE` 槽、24 B 微操作、256 位布隆数组与六段可执行页；时序维度追踪热身 → 特化 → 53 次冷却 → 质数退避，以及 `TRACE_RECORD` 录制与侧退出链；成本维度用 `calc/07.py` 量化命中率盈亏线、布隆误报率、4 KiB / 16 KiB 页浪费率与多态引擎算例；演进维度串联 3.10 至 PEP 836 撤回并对照 PyPy / CinderX / Pyston，收口于三起公开事故与 12 条 Runbook。

![CPython 执行引擎历经四代演进走向模板 JIT](assets/07-adaptive-specializer-jit/fig-01.svg)

| 章节 | 回答的线上问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | 为何单态循环快 3 倍而多态调用点反慢 | `_PyCode_Quicken`、`CACHE` 槽、53 次冷却与质数退避、`tp_version_tag` | `dis.dis(..., adaptive=True, show_caches=True)` |
| 第 2 章 | Tier 2 如何跨字节码消守卫与栈搬运，怎样保一致性 | `TRACE_RECORD`、抽象解释、3 槽寄存器缓存、256 位布隆过滤器与冷回收 | `PYTHON_OPT_DEBUG`、`--enable-pystats` |
| 第 3 章 | Copy-and-Patch 如何零运行期 LLVM，为何 16 KiB 页费内存 | LLVM 21 模板、`_PyJIT_Compile` 六段页、重定位松弛、W^X 与 PEP 836 | `sys._jit`、`PYTHON_JIT=1`、`/proc/<pid>/smaps` |
| 第 4 章 | 纯 Python 瓶颈何时留 Tier 1、开 JIT 或换 PyPy / CinderX | 五类执行引擎横向矩阵与三层工程选型决策树 | `pyperformance`、Tachyon 采样剖析 |
| 第 5 章 | 特化与轻量 JIT 在真实生态中踩过哪些隐蔽坑 | SymPy `#94822`、JIT 页浪费 `#116017`/`#119730`、全局 `+=` `#99862` | `gdb`、RSS 采样、`calc/07.py` |
| 第 6 章 | 上线与排障时如何守住特化命中率与 JIT 内存边界 | 12 条覆盖反汇编核查、多态分桶、页预算、W^X 与回滚开关的检查项 | `PYTHON_JIT=0`、`sys._jit.is_active()` |

---

## 第 1 章 · PEP 659 自适应特化器：Quickening、内联缓存与指数退避

### 1.1 动态字节码的重复税：为什么通用解释器要做运行时特化

Python 3.10 及更早版本的编译器面对 `a + b` 或 `obj.x` 时没有静态类型，只能发射通用的 `BINARY_ADD` 与 `LOAD_ATTR`。每次执行 `a + b` 都要查 `tp_as_number->nb_add`、处理反射方法 `__radd__` 与 `NotImplemented`；每次执行 `obj.x` 都要走完 `PyObject_GenericGetAttr` 完整描述符查找链（数据描述符 → 实例字典 → 非数据描述符，见 [PY-01](./01-pyobject-type-descriptor.md)）；每次调用都要解析 `tp_call` 与参数打包（见 [PY-08](./08-functions-closures-vectorcall.md)）。

生产代码却呈现强局部稳定性：循环里同一条 `LOAD_ATTR` 往往 99% 以上面对同一用户类且属性落在实例内联值数组固定槽位；同一条 `BINARY_OP` 反复处理紧凑小整数或 `float`；模块全局变量在导入后基本只读。2021 年 Mark Shannon 提出 PEP 659（Specializing Adaptive Interpreter）并在 Python 3.11 落地[[1]](https://peps.python.org/pep-0659/)[[2]](https://docs.python.org/3/whatsnew/3.11.html)：不引入原生机器码后端，而是依据运行时类型直接原地改写通用指令为带极窄守卫（Guard）的专用指令，失配时退回通用路径。该机制与零开销栈帧合力使 Python 3.11 在官方 `pyperformance` 上较 3.10 提速 10%–60%（几何平均约 1.25x）[[2]](https://docs.python.org/3/whatsnew/3.11.html)。

### 1.2 `_PyCode_Quicken` 与内联 `CACHE` 槽内存布局

为避免额外哈希表间接寻址并保证原地改写不移动跳转目标，CPython 直接将特化缓存嵌进字节码流。每个码元 `_Py_CODEUNIT` 占 2 字节（1 B `opcode` + 1 B `oparg`），编译器在 `co_code_adaptive` 中紧随可特化指令后预留固定数量全零 `CACHE` 码元[[7]](https://github.com/python/cpython/blob/v3.15.3/InternalDocs/interpreter.md)。同族指令（如 `LOAD_ATTR` 与其 13 条特化形态）槽数严格相等，执行完统一推进 `next_instr += 1 + caches`，因此切换特化只需原子覆写首字节 `opcode`，不改代码长度、跳转偏移与异常表[[3]](https://github.com/python/cpython/blob/v3.15.3/Python/specialize.c)。

代码对象构造时，`Objects/codeobject.c` 调用 `Python/specialize.c` 的 `_PyCode_Quicken()` 初始化首槽计数器（3.12+ 直接在代码对象尾部原地初始化，告别 3.11 的独立拷贝）：

- `JUMP_BACKWARD` 写 `initial_jump_backoff_counter()`（初值 4000，阶 6）；
- `RESUME` 写 `initial_resume_backoff_counter()`（初值 8190，阶 6）；
- 四条 `POP_JUMP_IF_*` 写 `0x5555`（0/1 交替的 16 位分支历史寄存器，供 Tier 2 判断分支偏向）；
- 其余 16 个自适应家族写 `adaptive_counter_warmup()`（初值 1，阶 1）[[3]](https://github.com/python/cpython/blob/v3.15.3/Python/specialize.c)[[4]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_code.h)。

核查 `Include/internal/pycore_code.h` 与 `_PyOpcode_Caches[256]`，全表共 22 个操作码带内联缓存，核心布局如下（32/64 位字段均拆成 `uint16_t` 数组并经 `memcpy` 读写以规避 2 字节对齐限制）[[4]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_code.h)：

```c
// Include/internal/pycore_code.h (CPython 3.15.3)
typedef struct {
    _Py_BackoffCounter counter;       // 2 B: 首槽恒为 16 位退避计数器
    uint16_t type_version[2];         // 4 B: 32 位 tp_version_tag
    union {
        uint16_t keys_version[2];     // 4 B: 共享键表版本或实例属性槽位
        uint16_t dict_offset;         // 2 B: 托管字典偏移
    };
    uint16_t descr[4];                // 8 B: 缓存的方法/描述符指针
} _PyLoadMethodCache;                 // 9 码元 = 18 B (+2 B 指令 = 20 B)

typedef struct {
    _Py_BackoffCounter counter;       // 2 B
    uint16_t external_cache[4];       // 8 B: 供 BINARY_OP_EXTEND 挂载扩展算子
} _PyBinaryOpCache;                   // 5 码元 = 10 B (+2 B 指令 = 12 B)

typedef struct {
    _Py_BackoffCounter counter;       // 2 B
    uint16_t module_keys_version;     // 2 B: globals 键版本低 16 位
    uint16_t builtin_keys_version;    // 2 B: builtins 键版本低 16 位
    uint16_t index;                   // 2 B: PyDictUnicodeEntry 下标
} _PyLoadGlobalCache;                 // 4 码元 = 8 B (+2 B 指令 = 10 B)

typedef struct {
    _Py_BackoffCounter counter;       // 2 B
    uint16_t func_version[2];         // 4 B: 32 位函数版本号
} _PyCallCache;                       // 3 码元 = 6 B (+2 B 指令 = 8 B)
```

![内联缓存紧贴字节码排布消除重复查表](assets/07-adaptive-specializer-jit/fig-02.svg)

按 `calc/07.py` 汇总 22 个带缓存操作码的槽位与指令总长（`Include/opcode_ids.h` `MIN_SPECIALIZED_OPCODE = 129` 至 `MIN_INSTRUMENTED_OPCODE = 233` 共 90 条含参特化指令，另加无参 `BINARY_OP_INPLACE_ADD_UNICODE = 3` 合计 91 条）：

| 操作码家族（`pycore_opcode_metadata.h`） | 缓存码元 | 缓存字节 | 指令总长 | 特化变体数 | 典型特化指令 |
|---|---|---|---|---|---|
| `LOAD_ATTR` | 9 | 18 B | 20 B | 13 | `LOAD_ATTR_INSTANCE_VALUE`、`LOAD_ATTR_SLOT` |
| `BINARY_OP` | 5 | 10 B | 12 B | 16（含无参 1 条） | `BINARY_OP_ADD_INT`、`BINARY_OP_INPLACE_ADD_UNICODE` |
| `LOAD_GLOBAL` / `STORE_ATTR` | 4 | 8 B | 10 B | 2 / 3 | `LOAD_GLOBAL_MODULE`、`STORE_ATTR_INSTANCE_VALUE` |
| `CALL` / `CALL_KW` / `TO_BOOL` | 3 | 6 B | 8 B | 20 / 3 / 6 | `CALL_PY_EXACT_ARGS`、`CALL_ALLOC_AND_ENTER_INIT` |
| `FOR_ITER` / `COMPARE_OP` 等 11 项 | 1 | 2 B | 4 B | 28（合计） | `FOR_ITER_LIST`、`FOR_ITER_RANGE`、`JUMP_BACKWARD_JIT` |
| `POP_JUMP_IF_*`（4 条分支） | 1 | 2 B | 4 B | 0（历史位） | `0x5555` 移位寄存器追踪近 16 次分支方向 |

序列化至 `.pyc` 时缓存槽保持全零，加载后再由 `_PyCode_Quicken()` 重置[[7]](https://github.com/python/cpython/blob/v3.15.3/InternalDocs/interpreter.md)。以 `dis.dis(dist_sq, adaptive=True, show_caches=True)` 观察 `return p.x * p.x + p.y * p.y` 的真实原地改写（采自 Python 3.14.7，槽位布局与 3.15.3 一致；3.14.7 的 `BACKOFF_BITS = 4` 故热身/冷却编码为 17 与 832，3.15.3 缩为 3 位扩出 13 位计数，对应 9 与 416）：

```text
# --- 热身前 ---
  LOAD_ATTR                0 (x)          # 通用指令 + 9 CACHE (18 B)
  CACHE                    0 (counter: 17)
  BINARY_OP                5 (*)          # 通用指令 + 5 CACHE (10 B)
# --- 调用 5 次后（原地特化完成）---
  RESUME_CHECK             0
  LOAD_ATTR_INSTANCE_VALUE 0 (x)          # version=131253 (>131072 堆类型), offset=24
  CACHE                    0 (counter: 832)
  BINARY_OP_MULTIPLY_FLOAT 5 (*)          # 直接拆出 double 走硬件浮点乘
  BINARY_OP_ADD_FLOAT      0 (+)
```

### 1.3 16 位退避计数器与热身/冷却/质数退避状态机

为兼顾「冷代码不浪费特化」与「多态点不频繁抖动」，`Include/internal/pycore_backoff.h` 用 2 字节位打包结构 `_Py_BackoffCounter`（高 13 位倒计时 `value` 0..8191 + 低 3 位退避阶 `backoff` 0..7）驱动全套状态迁移[[5]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_backoff.h)：

```c
// Include/internal/pycore_backoff.h (CPython 3.15.3)
#define BACKOFF_BITS 3
#define MAX_BACKOFF 6
#define UNREACHABLE_BACKOFF 7
#define MAKE_VALUE_AND_BACKOFF(v, b) ((uint16_t)(((v) << BACKOFF_BITS) | (b)))

static const uint16_t value_and_backoff_next[] = {
    MAKE_VALUE_AND_BACKOFF(1, 1),     // backoff=0 -> 第 2 次触发
    MAKE_VALUE_AND_BACKOFF(6, 2),     // backoff=1 -> 第 7 次触发（质数）
    MAKE_VALUE_AND_BACKOFF(30, 3),    // backoff=2 -> 第 31 次触发（质数）
    MAKE_VALUE_AND_BACKOFF(126, 4),   // backoff=3 -> 第 127 次触发（质数）
    MAKE_VALUE_AND_BACKOFF(508, 5),   // backoff=4 -> 第 509 次触发（质数）
    MAKE_VALUE_AND_BACKOFF(2052, 6),  // backoff=5 -> 第 2,053 次触发（质数）
    MAKE_VALUE_AND_BACKOFF(8190, 6),  // backoff=6 -> 第 8,191 次触发（梅森质数 2^13-1）
    MAKE_VALUE_AND_BACKOFF(8190, 6),
};
```

触发判定 `backoff_counter_triggers()` 仅需一次比较 `value_and_backoff < 7`，递减仅减 `8`（`1 << 3`），不干扰低 3 位退避阶；将低 3 位写为 `7`（`UNREACHABLE_BACKOFF`）即可无分支禁能。

![PEP 659 靠冷却计数与质数退避隔离多态抖动](assets/07-adaptive-specializer-jit/fig-03.svg)

对照 `Python/specialize.c` 与 `Python/generated_cases.c.h`，指令完整走过五态[[3]](https://github.com/python/cpython/blob/v3.15.3/Python/specialize.c)[[4]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_code.h)：

1. **热身态**：初值 `(value=1, backoff=1)`，首次执行走通用路径并减至 0，第 2 次触发 `_Py_Specialize_*()`，过滤一次性初始化代码。
2. **稳态命中**：`specialize()` 原地覆写特化 `opcode`（无 GIL 构建用 `_Py_atomic_compare_exchange_uint8` 避开 PEP 669 插桩竞态）并写入冷却初值 `adaptive_counter_cooldown()` = `(52, 0)`。此后命中路径完全不碰 `counter`，零计数写回。
3. **偶发失效冷却**：`DEOPT_IF` 失配时跳至 `PREDICTED_*` 通用入口，前 52 次仅将 `value` 减 1 并执行一次通用查找，特化指令本身保持不动，吸收偶发异类样本。
4. **第 53 次失效重特化**：第 53 次（`52 + 1`，质数）`value` 归零，重新调用族特化函数。若工作负载已切相则原地换新特化并重置冷却；若失败则调用 `unspecialize()` 还原通用码并进入退避表。
5. **质数指数退避**：连续 7 次失败间隔依次拉长至 2 → 7 → 31 → 127 → 509 → 2,053 → 8,191 次（累计 10,920 次执行），最终封顶于 8,191（梅森质数），避免与固定周期的交替输入共振（`pycore_backoff.h` 注释明确指出 `4095` 曾在 `nqueens` 基准与循环步长共振导致追踪反复中止）[[5]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_backoff.h)。

### 1.4 `tp_version_tag` 版本守卫、多态退化与特化收益模型

`LOAD_ATTR_INSTANCE_VALUE` 执行前仅校验 `Py_TYPE(owner)->tp_version_tag == type_version` 与键版本，通过即按 16 位下标直读实例内联值数组，跳过哈希、MRO 与描述符分类。版本号由 `Objects/typeobject.c` 维护[[6]](https://github.com/python/cpython/blob/v3.15.3/Objects/typeobject.c)：

- 任何类字典或继承链修改均触发 `PyType_Modified()` 递归清零该类及所有子类的 `tp_version_tag`；
- `assign_version_tag()` 先递归确保父类有效，再对不可变静态类型取全局版本（上限 `_Py_MAX_GLOBAL_TYPE_VERSION_TAG = 131071`），对堆类型取每解释器版本（起始 131,072）；
- 为防热循环 `setattr(cls, ...)` 耗尽 32 位版本空间，单类硬熔断阈值设为 `MAX_VERSIONS_PER_CLASS = 1000`——一旦 `tp_versions_used >= 1000`，该类及全部子类永久丧失特化缓存资格。

面对多态调用点，`InternalDocs/interpreter.md` 给出特化净收益模型[[7]](https://github.com/python/cpython/blob/v3.15.3/InternalDocs/interpreter.md)：

$$
T_{\text{adaptive}} = \frac{\sum T_i N_i + T_{\text{miss}} N_{\text{miss}}}{\sum N_i + N_{\text{miss}}} = h \cdot T_{\text{spec}} + (1 - h) \cdot T_{\text{miss,eff}}
$$

按 `calc/07.py` 算例（通用 $`T_{\text{base}} = 100.0\,\text{ns}`$、特化 $`T_{\text{spec}} = 32.0\,\text{ns}`$、失效回退 120.0 ns 叠加每 53 次失效 250 ns 重特化摊销得 $`T_{\text{miss,eff}} = 124.72\,\text{ns}`$）复算各命中率净加速比：

| 命中率 $`h`$（`calc/07.py`） | 单次等效耗时 $`T_{\text{adaptive}}`$ | 相对通用字节码加速比 | 工程含义 |
|---|---|---|---|
| 99.9% | 32.09 ns | 3.12x | 典型单态热循环，贴近特化极限 |
| 99.0% | 32.93 ns | 3.04x | 偶发边缘类型，53 次冷却完全吸收 |
| 95.0% | 36.64 ns | 2.73x | 主流单态带 5% 异类，收益可观 |
| 90.0% | 41.27 ns | 2.42x | 轻度偏斜双态，收益开始收窄 |
| 80.0% | 50.54 ns | 1.98x | 明显多态，半数红利被失配吃掉 |
| 50.0% | 78.36 ns | 1.28x | 双态交替，频繁触及冷却重特化 |
| 25.0% | 101.54 ns | 0.98x | 跌破 26.7% 盈亏线，特化反不如通用 |

盈亏线清晰落在 $`h^* = 26.7\%`$：4 种以上类型交替轮转时，单态命中率跌至 25% 以下，每次白付守卫检查与回退跳转，耗时反超未特化基线。

---

## 第 2 章 · Tier 2 微操作引擎：真实路径追踪、抽象解释与布隆失效

### 2.1 跨越字节码边界：从 3.14 静态投影到 3.15 `TRACE_RECORD` 真实录制

即便 Tier 1 命中率达 99.9%，单指令视野仍有天花板：在 `p.x * p.x + p.y * p.y` 中，四条 `LOAD_ATTR_INSTANCE_VALUE` 把同一个 `p` 的 `tp_version_tag` 反复核对四遍；`BINARY_OP_ADD_FLOAT` 无法知道前两条乘法产出必为唯一引用的 `float`，仍要重做类型检查并再分配临时 `PyFloatObject`；每两条指令间还伴随求值栈写回弹出与分派跳转。

Tier 2 将字节码拆解为细粒度微操作（uop）序列（Superblock / Trace），跨指令做数据流优化并封装为 `_PyExecutorObject`[[11]](https://github.com/python/cpython/blob/v3.15.3/Python/tier2_engine.md)[[12]](https://github.com/python/cpython/blob/v3.15.3/InternalDocs/jit.md)。Python 3.15 对前端构迹机制做了根本重写：

- **Python 3.13–3.14（静态投影）**：离线读取字节码与内联缓存推测下一条路径，遇到未特化动态分发、运算符重载或生成器时因缺运行期活值而频繁中止。
- **Python 3.15（真实路径录制 `TRACE_RECORD`）**：由 Ken Jin（`gh-139109`）与 Mark Shannon（`gh-141703`）重写[[19]](https://docs.python.org/3/whatsnew/3.15.html)。当 `JUMP_BACKWARD_JIT` 满 4,001 次回边或 `RESUME_CHECK_JIT` 满 8,191 次调用（刻意设为回边阈值的 2 倍以上，确保先形成跨函数内联的循环迹）[[5]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_backoff.h)，解释器调用 `_PyJit_TryInitializeTracing()` 并经 `ENTER_TRACING()` 切换分派表（正常解释循环零分支开销），每条字节码后转入 `TRACE_RECORD` 记录指令与最多 3 个现场活值（`MAX_RECORDED_VALUES = 3`），实时译为微操作并重置沿途计数器，自然覆盖简单对象构造 `__init__`、运算符重载与部分生成器[[10]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_optimizer.h)[[12]](https://github.com/python/cpython/blob/v3.15.3/InternalDocs/jit.md)。

![热循环经真实路径录制并优化为微操作执行器](assets/07-adaptive-specializer-jit/fig-04.svg)

四道硬预算守住追踪边界（`pycore_uop.h`、`pycore_optimizer.h`、`pycore_optimizer_types.h`）[[8]](https://github.com/python/cpython/blob/v3.15.3/Python/optimizer.c)[[10]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_optimizer.h)：

- **轨迹预算**：`FITNESS_INITIAL = 2500`（调试 JIT 为 1000），单迹最大 `UOP_MAX_TRACE_LENGTH = 2510`；每译一条字节码按槽位消耗、均衡分支惩罚（约 7 个均衡分支耗尽至 `EXIT_QUALITY_DEFAULT = FITNESS_INITIAL / 40`）与帧深扣减，跌破阈值或闭合循环即 `LEAVE_TRACING()`；
- **内联帧深**：`MAX_ABSTRACT_FRAME_DEPTH = 16`（最多展开 15 层被调帧）；
- **单代码对象执行器上限**：`MAX_EXECUTORS_SIZE = 256`（由 `ENTER_EXECUTOR` 8 位 `oparg` 索引决定）；
- **侧退出链深上限**：`MAX_CHAIN_DEPTH = 4`，限制单条追踪树最多容忍 4 路多态分叉，满深后须向前推进并写回新 `ENTER_EXECUTOR`。

### 2.2 `_PyUOpInstruction` 与三阶段微操作优化管线

每条微操作在发布构建下占 24 B（`Include/internal/pycore_uop.h`）：

```c
// Include/internal/pycore_uop.h (CPython 3.15.3)
typedef struct _PyUOpInstruction {
    uint16_t opcode:15;       // 基础 MAX_UOP_ID=655，含寄存器缓存 MAX_UOP_REGS_ID=1663
    uint16_t format:1;        // 0=Tier1 target 偏移; 1=uop jump_target/error_target
    uint16_t oparg;
    union {
        uint32_t target;
        struct { uint16_t jump_target; uint16_t error_target; };
    };
    uint64_t operand0;        // 64 位内联操作数（版本号、指针、常量）
    uint64_t operand1;
} _PyUOpInstruction;          // 发布构建 24 B
```

封迹后，`uop_optimize()` 串联三阶段优化[[8]](https://github.com/python/cpython/blob/v3.15.3/Python/optimizer.c)[[9]](https://github.com/python/cpython/blob/v3.15.3/Python/optimizer_analysis.c)：

1. **阶段一：符号抽象解释（`optimize_uops()`，`Python/optimizer_analysis.c`）**。在 256 槽抽象栈与 512 槽局部数组上追踪 14 类 `JitSymType` 符号及 `JitOptRef` 引用标记（`REF_IS_BORROWED = 1`、`REF_IS_UNIQUE = 2`）：
   - **冗余守卫消除与谓词窄化**：同一槽位验证 `KNOWN_CLASS` 或 `TYPE_VERSION` 后删除后续重复守卫，并将 `is None` / `==` 分支真假窄化到下游；
   - **全局与内建常量化（`convert_global_to_const()`）**：只要 `globals` 变更未超 `_Py_MAX_ALLOWED_GLOBALS_MODIFICATIONS = 6`（`builtins` 未超 3），注册 `PyDict_Watch` 并把全局查找直接替换为 `_LOAD_CONST_INLINE` 或永生免计数 `_LOAD_CONST_INLINE_BORROW`；
   - **唯一引用消除与就地算术**：Python 3.15 追踪唯一引用（`gh-143414`/`#146306`）[[19]](https://docs.python.org/3/whatsnew/3.15.html)，证明临时 `int`/`float` 独占未逃逸时省略引用计数并就地复用对象内存。
2. **阶段二：死指令清理（`remove_unneeded_uops()`）**。删除无逃逸/无异常风险的 `_SET_IP` 与 `_CHECK_VALIDITY`，并循环对消相邻 `push + pop` 组合（如 `_LOAD_FAST + _POP_TOP` 化为 `_NOP`）[[9]](https://github.com/python/cpython/blob/v3.15.3/Python/optimizer_analysis.c)。
3. **阶段三：三槽栈顶寄存器分配（`stack_allocate()`，`Python/optimizer.c`）**。Python 3.15 引入 `MAX_CACHED_REGISTER = 3` 个栈顶缓存寄存器（`_tos_cache0..2`，`gh-135379`）[[8]](https://github.com/python/cpython/blob/v3.15.3/Python/optimizer.c)[[19]](https://docs.python.org/3/whatsnew/3.15.html)，查 `_PyUop_Caching` 表将 655 条基础 uop 映射至 1,663 条缓存变体，仅在深度不匹配时插入 `_PyUop_SpillsAndReloads`，把绝大部分求值栈读写留在硬件寄存器内。

### 2.3 去优化护栏、256 位布隆过滤器与冷执行器回收

优化完成后的 `_PyExecutorObject` 挂载于 `code->co_executors`，原热指令覆写为 `ENTER_EXECUTOR <index>`[[8]](https://github.com/python/cpython/blob/v3.15.3/Python/optimizer.c)。退出 Tier 2 严格区分两类护栏[[12]](https://github.com/python/cpython/blob/v3.15.3/InternalDocs/jit.md)：

- **侧退出（`EXIT_IF`）**：正常分支偏离或第二类型出现。每次递减 `_PyExitData.temperature`，满 4,001 次且链深小于 4 时触发新录制并直挂 `exit->executor`，后续执行器间借 `TIER2_TO_TIER2` 尾调用零回退跳转，旧执行器指针经 `tstate->previous_executor` 传递释引用以省尾调用参数寄存器[[11]](https://github.com/python/cpython/blob/v3.15.3/Python/tier2_engine.md)。
- **去优化（`DEOPT_IF`）**：信号中断、`eval_breaker`、PEP 669 插桩或对象锁冲突等意外条件，直接退回 Tier 1 且绝不触发新录制。

依赖一致性由连续内存的 256 位布隆过滤器数组（`interp->executor_blooms` 与 `executor_ptrs`，`_Py_BLOOM_FILTER_K = 6`）守卫[[8]](https://github.com/python/cpython/blob/v3.15.3/Python/optimizer.c)[[10]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_optimizer.h)：

![布隆过滤器与冷回收守住执行器依赖边界](assets/07-adaptive-specializer-jit/fig-05.svg)

编译期把 trace 依赖的可变类型（永生不可变类型跳过）与模块字典指针写入 256 位指纹；当 `globals_watcher_callback()` 或 `type_watcher_callback()` 触发时，`_Py_Executors_InvalidateDependency()` 线性扫过缓存友好的连续数组，命中指纹即 `executor_invalidate()` + `_Py_ExecutorDetach()` 还原原始字节码，并以 swap-remove 移出活跃数组。布隆过滤器零假阴性（绝不漏失效），偶发假阳性仅触发重编。按 `calc/07.py` 复算 `m = 256` 下 `k = 6` 与 `k = 8` 精确误报率 $`(1 - e^{-kn/m})^k`$ 与源码上界 $`(kn/m)^k`$[[10]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_optimizer.h)：

| 依赖对象数 $`n`$（`calc/07.py`） | `k = 6` 精确误报率 | `k = 6` 源码上界 | `k = 8` 精确误报率 | `k = 8` 源码上界 |
|---|---|---|---|---|
| 5 | 0.00018% | 0.00026% | 0.00002% | 0.00004% |
| 10 | 0.00832% | 0.01658% | 0.00269% | 0.00909% |
| 15 | 0.06782% | 0.18881% | 0.03846% | 0.23309% |
| 20 | 0.27462% | 1.06083% | 0.21761% | 2.32831% |
| 30 | 1.65792% | 12.08357% | 1.87707% | 59.67195% |

高依赖数（`n = 30`）下 `k = 6`（1.66%）反低于 `k = 8`（1.88%），增长更平缓。内存生命周期再由两道机制收口：每创建 `JIT_CLEANUP_THRESHOLD = 1000` 个执行器触发 `_Py_Executors_InvalidateCold()` 两轮标记清理冷执行器（热迹由首位 `_MAKE_WARM` 清冷标）；失效执行器先挂 `executor_deletion_list_head`，待 `_Py_ClearExecutorDeletionList()` 确认全线程无 `current_executor` 在执行且引用归零后才真正 `_PyJIT_Free()`[[8]](https://github.com/python/cpython/blob/v3.15.3/Python/optimizer.c)。

---

## 第 3 章 · PEP 744 Copy-and-Patch JIT：模板编译、指令松弛与页内存代价

### 3.1 构建期 LLVM 21 与运行期零依赖：Stencil 模板如何生成

Tier 2 解释器（`--enable-experimental-jit=interpreter`）虽消除了跨字节码守卫，但仍需遍历 `executor_cases.c.h` 的 `switch` 分派；而内嵌完整 LLVM 运行时又会带来百兆体积与漫长编译延迟[[12]](https://github.com/python/cpython/blob/v3.15.3/InternalDocs/jit.md)[[14]](https://peps.python.org/pep-0744/)。

Haoran Xu 与 Fredrik Kjolstad 在 OOPSLA 2021 提出 Copy-and-Patch 编译算法，2023 年 Haoran Xu 进一步展示基于 Clang 尾调用延续传递的 Lua 模板 JIT[[15]](https://arxiv.org/abs/2011.13127)[[16]](https://sillycross.github.io/2023/05/12/2023-05-12/)。Brandt Bucher 将其引入 CPython（PEP 744），自 3.13 合入实验性 JIT[[14]](https://peps.python.org/pep-0744/)[[17]](https://docs.python.org/3/whatsnew/3.13.html)。它将重优化全部前移至构建期：

1. **单一真相源**：`Python/bytecodes.c` 的 DSL 同时生成 Tier 1、Tier 2 解释器与 `Tools/jit/template.c` 模板源码，改字节码语义无需手改机器码后端。
2. **构建期 LLVM 21 编译**：CPython 3.15 指定 LLVM 21 工具链（`clang`、`llvm-readobj`、`llvm-objdump`、`llvm-dwarfdump`）将每条微操作编译成目标平台对象文件，解析机器码与重定位表生成静态头文件 `jit_stencils.h`[[12]](https://github.com/python/cpython/blob/v3.15.3/InternalDocs/jit.md)[[19]](https://docs.python.org/3/whatsnew/3.15.html)。强依赖 Clang 源于 `__attribute__((musttail))` 保证模板间零栈增长尾调用，并借 `preserve_none` 调用约定将三槽栈顶缓存常驻寄存器：

```c
// Include/internal/pycore_jit.h (CPython 3.15.3)
#define PY_MAX_JIT_CODE_SIZE ((1 << 20) - 1)   // 单执行器上限 1 MiB - 1

typedef _Py_CODEUNIT *(*jit_func)(
    _PyExecutorObject *executor, _PyInterpreterFrame *frame,
    _PyStackRef *stack_pointer, PyThreadState *tstate,
    _PyStackRef _tos_cache0, _PyStackRef _tos_cache1, _PyStackRef _tos_cache2
);
```

3. **运行期零 LLVM 依赖**：分发二进制仅含 `stencil_groups[]` 字节数组与不足千行的 `Python/jit.c`，运行期编译退化为微秒级内存拷贝加整数补丁[[13]](https://github.com/python/cpython/blob/v3.15.3/Python/jit.c)。

### 3.2 `_PyJIT_Compile` 源码剖析：六段页布局、重定位松弛与 W^X 保护

`Python/jit.c`（第 643–726 行）的 `_PyJIT_Compile()` 仅走两遍线性扫描即产出可执行机器码[[13]](https://github.com/python/cpython/blob/v3.15.3/Python/jit.c)：

1. **测算六段页布局**：首遍累加各 `StencilGroup` 的 `code_size`、`data_size`（末尾追加 `_FATAL_ERROR_r00` 哨兵防滑入数据区），合并跳板位图（`TRAMPOLINE_SIZE = 16 B`）与 GOT 位图（`GOT_SLOT_SIZE = 8 B`），总尺寸向上对齐 OS 页（Linux x86-64 为 4 KiB，Apple Silicon 为 16 KiB）；超 `PY_MAX_JIT_CODE_SIZE` 则发 `RuntimeWarning` 放弃。
2. **匿名页映射与标注**：Unix 调用 `mmap(..., PROT_READ | PROT_WRITE, MAP_ANONYMOUS | MAP_PRIVATE, ...)` 并以 `_PyAnnotateMemoryMap(..., "cpython:jit")` 在 `/proc/<pid>/smaps` 标记为 `anon:cpython:jit` 便于隔离监控。
3. **拷贝、指令松弛与超距跳板**：次遍 `group->emit()` 顺序拷贝模板（消除相邻尾调用跳转）并填补运行期地址与常量。`patch_x86_64_32rx()` 将 ±2 GiB 内的 GOT 间接访存松弛改写为 `lea` / 直接 `call` / `jmp`（覆写前导字节 `0x8B → 0x8D`、`0xFF 0x15 → 0x90 0xE8`）；`patch_aarch64_33rx()` 把 `adrp + ldr` 松弛为 `movz + nop`、`movz + movk` 或 `adrp + add`；当 AArch64 目标超出 ±128 MiB 相对分支范围，`patch_aarch64_trampoline()` 在跳板区发射 16 B `ldr x8, #8; br x8; <64-bit addr>` 长跳。
4. **W^X 切权与调试栈展开**：`mark_executable()` 先调 `__builtin___clear_cache()` 清指令缓存（防止 AArch64 执行陈旧缓存崩溃），再调 `mprotect(..., PROT_EXEC | PROT_READ)` 剥夺写权限守住 W^X。Python 3.15 还经 `_PyJit_RegisterCode()` 向 GDB JIT 接口与 `libgcc` 注册帧展开信息，补齐 3.14 时期 `gdb` / `backtrace()` 无法穿透 JIT 栈帧的短板（`gh-146071`/`#149104`）[[13]](https://github.com/python/cpython/blob/v3.15.3/Python/jit.c)[[19]](https://docs.python.org/3/whatsnew/3.15.html)。

![模板编译将机器码与跳转表拼进可执行页](assets/07-adaptive-specializer-jit/fig-06.svg)

### 3.3 页粒度对齐的隐蔽内存税与定量模型

每条执行器独占一次页对齐 `mmap` 虽免除了跨执行器页面锁，但只要页内写入 1 字节，整个物理页就会计入 RSS[[28]](https://github.com/python/cpython/issues/116017)。结合 `cpython#119730` 在 macOS 16 KiB 页测得的均长载荷 5,229.8 B[[29]](https://github.com/python/cpython/issues/119730)，用 `calc/07.py` 复算 4 KiB 与 16 KiB 页浪费率及 5,000 条活跃执行器的 JIT 页 RSS：

| 单 Trace 载荷（`calc/07.py`） | 4 KiB 单页浪费 | 16 KiB 单页浪费 | 旧 16 KiB 双页浪费 | 5,000 条（4 KiB 单页） | 5,000 条（16 KiB 单页） | 5,000 条（16 KiB 双页） |
|---|---|---|---|---|---|---|
| 1,024 B | 75.0% | 93.8% | 96.9% | 19.53 MiB | 78.12 MiB | 156.25 MiB |
| 2,048 B | 50.0% | 87.5% | 93.8% | 19.53 MiB | 78.12 MiB | 156.25 MiB |
| 5,230 B（`#119730` 均值） | 36.2% | 68.1% | 84.0% | 39.06 MiB | 78.12 MiB | 156.25 MiB |
| 10,240 B | 16.7% | 37.5% | 68.8% | 58.59 MiB | 78.12 MiB | 156.25 MiB |

单页合并（PR `#116845`）将 16 KiB 页最小分配砍半，但在跨执行器 Slab 共享页落地前，16 KiB 页 ARM64 机器对短 trace 仍要支付 68.1%–93.8% 对齐税。

### 3.4 Python 3.13 → 3.14 → 3.15 实测演进与 2026 年 12 月治理转折

| 里程碑 | 时间 | 状态与关键机制 | 官方性能与内存口径 |
|---|---|---|---|
| Python 3.13（PEP 744） | 2024-10 | 首次合入实验性 JIT（需 `--enable-experimental-jit`）[[14]](https://peps.python.org/pep-0744/)[[17]](https://docs.python.org/3/whatsnew/3.13.html) | 速度与特化解释器大致持平；内存增约 10%–20%（ARM64 居上沿） |
| Python 3.14 | 2025-10 | macOS/Windows 官方包自带关闭态 JIT（`PYTHON_JIT=1` 开启），新增 `sys._jit`[[18]](https://docs.python.org/3/whatsnew/3.14.html) | 介于 -10% 退化至 +20% 提速；不支持无 GIL 构建，缺原生栈展开 |
| Python 3.15（3.15.3 基线） | 2026-10 | LLVM 21、`TRACE_RECORD` 真实追踪、3 槽寄存器缓存、唯一引用就地算术与 GDB 展开[[19]](https://docs.python.org/3/whatsnew/3.15.html) | Linux x86-64 +7%–8%、macOS AArch64 +11%–12%（区间 -15% 至 >+100%）；PEP 836 实测 `jones 1.126x / sulaco 1.073x / ripley 1.069x`[[20]](https://peps.python.org/pep-0836/) |
| PEP 836 撤回与主线移出 | 2026-06 至 2026-12 | 6 月指导委员会冻结新特性限期 6 个月过标准 PEP；7 月提 PEP 836（定 3.17 达 20% + 无 GIL 兼容门槛），10 月 19 日作者因精力不足撤回，12 月 15 日指导委员会通知从 `main`（3.16）移出[[20]](https://peps.python.org/pep-0836/)[[21]](https://discuss.python.org/t/an-announcement-from-the-steering-council-regarding-the-jit-project/107638/45) | 3.13–3.15 已发布分支保留并继续修补；Tier 1 字节码 DSL 留存 `main`；未来 JIT 在独立分支孵化后再走 PEP |

这段 2026 年底的治理结论直接约束工程选型：`PYTHON_JIT=1` 在 Python 3.15 上可为纯 Python 循环带来可观灰度收益，但不构成通往 3.16 的默认承诺，且与 PEP 703 Free-Threading 互斥。

---

## 第 4 章 · Python JIT 路线全景对照与工程选型

### 4.1 五类 Python 执行引擎的架构权衡矩阵

把 CPython Tier 1、PEP 744 JIT 与 PyPy、Meta CinderX、Pyston 并置对照，可看清峰值提速、内存热身、C API 兼容性与维护成本的硬权衡[[14]](https://peps.python.org/pep-0744/)[[22]](https://doc.pypy.org/en/latest/architecture.html)[[24]](https://engineering.fb.com/2022/05/02/open-source/cinder-jits-instagram/)[[26]](https://github.com/pyston/pyston)：

![五类 Python 执行引擎在提速、内存与生态上的取舍](assets/07-adaptive-specializer-jit/fig-07.svg)

核心架构分水岭落在两处：

1. **是否放弃引用计数与原版对象模型（PyPy）**：PyPy 用 RPython 解释器配合元追踪 JIT 实施逃逸分析、虚拟对象消除与原生数字拆箱，在 `speed.pypy.org` 达成约 3.3x 几何平均提速（纯数值循环数十倍）[[22]](https://doc.pypy.org/en/latest/architecture.html)[[23]](https://speed.pypy.org/)；但基线解释器慢、热身长、追踪 GC 内存基数高，且 `cpyext` 模拟引用计数导致 NumPy/PyTorch 等重 C 扩展场景反慢，小版本与无 GIL 生态亦滞后。
2. **重型 SSA 方法编译器 vs 轻量模板（CinderX / Pyston / PEP 744）**：
   - **Meta Cinder / CinderX**：为 Instagram Django 服务打造整函数方法 JIT（`字节码 → CFG → HIR/SSA → LIR → 原生汇编`），辅以 Shadowcode 内联缓存、按需物化的两字宽 Shadow Frame、`GuardIs` 守卫内联与预分叉共享页[[24]](https://engineering.fb.com/2022/05/02/open-source/cinder-jits-instagram/)；现已抽离为 MIT 开源扩展 CinderX，直接支持原版 Python 3.14+[[25]](https://github.com/facebookincubator/cinderx)。
   - **Pyston v2 / Lite**：放弃早期重型 LLVM（v1），改用 LuaJIT DynASM 汇编器实现无 IR 方法模板 JIT，在 CPython 3.8 Web 宏基准提速 20%–30%（`pyperformance` 最高 66%），但停留于 3.8–3.10 生态，多项缓存优化已被 PEP 659 吸收[[26]](https://github.com/pyston/pyston)。
   - **CPython PEP 744**：以千行级运行期 C 守住 100% C API 兼容，却因保留装箱模型且无全局逃逸分析，使 3.15 综合提速止步于 7%–12%，成为 PEP 836 难以跨越 20% + 无 GIL 双门槛的深层技术原因[[19]](https://docs.python.org/3/whatsnew/3.15.html)[[20]](https://peps.python.org/pep-0836/)。

### 4.2 工程选型决策树与跨语言参照

![先判热点与类型形态再决定加速执行路线](assets/07-adaptive-specializer-jit/fig-08.svg)

1. **瓶颈在 I/O 或已放锁 C/Rust 库 → 留守 Tier 1**：火焰图超 70% 落在网络、DB 驱动或 NumPy 算子时，开 JIT 徒增页内存；优先优化批处理与并发（见 [PY-10](./10-coroutines-asyncio-loop.md)、[PY-13](./13-gil-free-threading-subinterp.md)）。
2. **纯 Python 热点但多态/动态元编程密集 → 先治类型与作用域**：将热循环收进局部作用域、按类型分桶微批、收敛类级动态 `setattr`，常可在默认 Tier 1 拿回 2–5 倍吞吐。
3. **单态长驻纯 Python 算力瓶颈 → 按兼容与倍速择路**：无重 C 扩展且需 3x 以上提速可评估 PyPy；需原版生态则在 3.15 灰度压测 `PYTHON_JIT=1`（或 3.14+ 评估 CinderX）并预留 25% 内存余量；既要 10x 单核提速又要无 GIL 多核扩展，用 Rust（PyO3）或 Cython 下沉热核最稳妥（见 [PY-20](./20-c-api-abi3-pyo3-extensions.md)）。

对照 [Go 源码长卷](https://zyaochen.github.io/go-source-scroll/)（编译期 SSA 与去虚化）与 [Rust 源码长卷](https://zyaochen.github.io/rust-source-scroll/)（编译期单态化），CPython 的缓存、版本标签与布隆过滤器本质上都是在保留动态运行时可变性的前提下，事后向运行时借回静态确定性。

---

## 第 5 章 · 典型故障与公开事故：元类特化错乱、JIT 页填充膨胀与覆盖盲区退化

### 5.1 【公开事故】SymPy 与 CPython 3.11 元类属性特化错乱：`tp_version_tag` 漏失联动失效（2022 年 7 月）

- **时间与组织**：2022 年 7 月 13 日由 SymPy 维护者 Oscar Benjamin 报告（`sympy/sympy#23774` → `python/cpython#94822`），Brandt Bucher 定位并经 PR `#94892` 修复，9 月 17 日关闭[[27]](https://github.com/python/cpython/issues/94822)。
- **现象**：SymPy CI 升级至 CPython 3.11.0b4 后，`test_subs_in_derivative` 出现非确定性 `TypeError: Basic.xreplace() missing 1 required positional argument: 'rule'`——访问带元类属性描述符的 `B.method(1)` 在运行多轮后错解析为父类实例方法 `A.method(1)`。
- **根因与演进**：`specialize_class_load_attr()` 将 `LOAD_ATTR` 特化为 `LOAD_ATTR_CLASS` 时仅核验类自身 `tp_version_tag`，而修改元类描述符并不会联动失效其创建类的 `tp_version_tag`（内建 `type` 自身描述符亦可能冲突）[[27]](https://github.com/python/cpython/issues/94822)。3.11 紧急对自定义元类禁特化止血，后续演化为 3.15.3 的专用指令 `LOAD_ATTR_CLASS_WITH_METACLASS_CHECK` 同步守卫元类版本[[3]](https://github.com/python/cpython/blob/v3.15.3/Python/specialize.c)。

### 5.2 【公开事故】CPython Copy-and-Patch JIT 页对齐填充浪费 71% 与 M1 Mac RSS 涨至 80%（2024 年 2–5 月）

- **时间与组织**：2024 年 2 月 28 日 Brandt Bucher 开立 `python/cpython#116017`，5 月 29 日 Arm 工程师 Diego Russo 在 `python/cpython#119730` 补全剖析数据，后续经 PR `#116845`、`#120960` 与 `#124443` 治理[[28]](https://github.com/python/cpython/issues/116017)[[29]](https://github.com/python/cpython/issues/119730)。
- **现象与实测**：
  1. 早期 JIT 将代码与数据分占两页（Linux 最小 8 KiB，Apple Silicon 16 KiB 页最小 32 KiB），仅 512 个冷出口执行器即占 4 MiB（macOS 16 MiB，紧凑打包仅需约 200 KiB）；PR `#114142` 引入侧退出拼接后，基准最大 RSS 增幅在 Linux 从约 5% 跳至 15%，M1 Mac 从约 15% 跳至约 80%（解释态 Tier 2 仅约 1%）[[28]](https://github.com/python/cpython/issues/116017)。
  2. Diego Russo 在 macOS 对 `_PyJIT_Compile()` 插桩跑 1,288,249 次编译，测得页对齐填充 16,490,764,792 B（15.36 GiB）对比实际代码数据 6,737,241,608 B（6.27 GiB）——71.0% 内存浪费在页末空白，仅 29.0% 为有效载荷[[29]](https://github.com/python/cpython/issues/119730)。

![JIT 页对齐浪费七成内存并借合页与冷回收收敛](assets/07-adaptive-specializer-jit/fig-09.svg)

- **治理与边界**：单 trace 均长仅 5,229.8 B，远小于 16 KiB 页。PR `#116845` 合并单页六段布局将最小分配砍半，PR `#120960` 移除冗余冷表，PR `#124443` 引入每 1,000 次创建的冷执行器回收[[8]](https://github.com/python/cpython/blob/v3.15.3/Python/optimizer.c)[[13]](https://github.com/python/cpython/blob/v3.15.3/Python/jit.c)。在跨执行器 Slab 共享页落地前，16 KiB 页宿主机仍需按页粒度核定容器内存余量。

### 5.3 【公开事故】CPython 3.11 全局变量字符串拼接百倍退化：`BINARY_OP_INPLACE_ADD_UNICODE` 的局部作用域边界（2022 年 11–12 月）

- **时间与组织**：2022 年 11 月 29 日社区报告于 `python/cpython#99862`，Pablo Galindo Salgado、Mark Shannon 与 Dennis Sweeney 定位并于 12 月 21 日定性关闭[[30]](https://github.com/python/cpython/issues/99862)。
- **现象与根因**：模块顶层 100 万次循环 `a += 'a'` 从 3.10.8 迁至 3.11.0 慢约 100 倍（线性 $`O(N)`$ 退化为平方级 $`O(N^2)`$）；相同代码移入函数内则只需 90 ms（快于 3.10.8 的 140 ms）。根因在于 3.11 将 `INPLACE_ADD` 归入 PEP 659 特化指令 `BINARY_OP_INPLACE_ADD_UNICODE`，为免去全局字典逃逸检查仅覆盖函数快速局部变量（`LOAD_FAST` + `STORE_FAST`），全局变量退回整串拷贝的 `PyUnicode_Concat()`[[30]](https://github.com/python/cpython/issues/99862)。核心团队决定 3.12+ 不恢复全局偷看优化，工程上循环拼接改用 `"".join()` 并将热循环收进函数局部作用域。

### 5.4 【示意】高频多态规则引擎遭遇特化失效抖动与 JIT 侧退出链溢出的吞吐塌陷

以下为按机制构造的示意场景，数字为算例（全部由 `calc/07.py` 复算产出），不对应任何真实公司。

某纯 Python 规则引擎每批处理 2,000,000 条异构事件，每条执行 12 次热点属性与方法操作（共 24,000,000 次）。通用路径 95.0 ns/次，Tier 1 命中 34.0 ns/次，失配加 53 次冷却摊销 124.72 ns/次，Tier 2 单态热迹 22.0 ns/次；侧退出回退 Tier 1 另付 180.0 ns/事件。三种输入形态定量对照：

| 运行形态（`calc/07.py`） | 命中率 | 单操作耗时 | 200 万事件耗时 | 相对变化 | 底层机制 |
|---|---|---|---|---|---|
| 基线：关闭特化 | 0.0% | 95.00 ns | 2.280 s | 1.00x | 全程通用属性查找 |
| A1：单态 + 默认 Tier 1 | 99.5% | 34.45 ns | 0.827 s | 提速 2.76x | `LOAD_ATTR_INSTANCE_VALUE` 零计数命中 |
| A2：单态 + Tier 2 JIT | 99.5% | 22.51 ns | 0.540 s | 提速 4.22x | 消冗余守卫 + 3 槽寄存器缓存 |
| B1：6 类轮转 + 默认 Tier 1 | 16.7% | 109.60 ns | 2.630 s | 倒慢 15.4%（较 A1 慢 3.18x） | 跌破 26.7% 盈亏线，持续撞 `DEOPT_IF` |
| B2：6 类轮转 + Tier 2 JIT | 16.7% | 109.60 ns + 退出税 | 2.750 s | 较 A2 慢 5.09x | 6 类超 `MAX_CHAIN_DEPTH = 4`，2 类反复侧退出 |
| C：按类型分桶（256/批）+ JIT | 99.61% | 22.40 ns + 0.03 s 排序 | 0.568 s | 较 B2 提速 4.85x | 每桶仅首条切相，后 255 条稳态命中热迹 |

多态轮转下盲开 `PYTHON_JIT=1` 会因链深溢出反慢于关特化基线 20.6%；热循环前按 `type(event)` 做 256 条微批分桶即可把命中率拉回 99.61%，拿回 4.85 倍吞吐。

---

## 第 6 章 · Runbook：PEP 659 特化命中观测、JIT 灰度验证与退化止损

- [ ] **反汇编核验热函数内联特化形态**：热身 2 次以上后跑 `python3.15 -c "import dis; dis.dis(hot_fn, adaptive=True, show_caches=True)"`[[1]](https://peps.python.org/pep-0659/)；确认热 `LOAD_ATTR` / `BINARY_OP` / `CALL` 已改写为特化码；若仍停在通用码且 `counter` 拉高，排查自定义描述符或非常规类型。
- [ ] **用 `--enable-pystats` 量化特化命中率**：预发以 `-X pystats` 跑代表性压测并经 `summarize_stats.py` 导出 `hit / miss / failure_kinds`[[3]](https://github.com/python/cpython/blob/v3.15.3/Python/specialize.c)；核心热点命中率低于 85%（或逼近 26.7% 盈亏线）时做类型分桶或拆入口。
- [ ] **清理热路径类级与元类动态修改**：扫描热循环内 `setattr(cls, ...)` 与元类动态改写，防 `PyType_Modified()` 级联清零 `tp_version_tag` 或触发 `MAX_VERSIONS_PER_CLASS = 1000` 永久熔断[[6]](https://github.com/python/cpython/blob/v3.15.3/Objects/typeobject.c)[[27]](https://github.com/python/cpython/issues/94822)；类级补丁一律收口至导入期。
- [ ] **收口模块全局变量修改与顶层循环**：控制模块 `globals` 修改低于 6 次、`builtins` 低于 3 次以保留 Tier 2 常量化并减少布隆失效[[9]](https://github.com/python/cpython/blob/v3.15.3/Python/optimizer_analysis.c)[[10]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_optimizer.h)；热循环迁入函数局部，循环字符串拼接改用 `"".join()` 避开 `cpython#99862`[[30]](https://github.com/python/cpython/issues/99862)。
- [ ] **多态管道按类型微批分桶**：同一热循环混入超 4 类对象（破 `MAX_CHAIN_DEPTH = 4`）时，按 `type(item)` 做 128–512 条微批分桶再分发，验证单态命中率恢复至 95% 以上。
- [ ] **核验二进制 JIT 可用性与激活态**：跑 `python3.15 -c "import sys; print(sys._jit.is_available(), sys._jit.is_enabled())"` 并在热循环抽检 `sys._jit.is_active()`[[18]](https://docs.python.org/3/whatsnew/3.14.html)；`python3.15t` 无 GIL 构建不支持 JIT，不配置无效 `PYTHON_JIT=1`。
- [ ] **灰度开启 `PYTHON_JIT=1` 前过 A/B 基准门禁**：同流量对比 `PYTHON_JIT=0` 与 `1` 的吞吐、P99 与峰值 RSS[[19]](https://docs.python.org/3/whatsnew/3.15.html)；仅纯 Python P99 改善超 5% 且无单项退化超 3% 时放量，短命 CLI 与 I/O 服务保持 `0`。
- [ ] **按页粒度监控 `cpython:jit` 匿名页 RSS**：在 Linux 定期查 `grep -A 15 "cpython:jit" /proc/<PID>/smaps` 并核对 `getconf PAGESIZE`[[13]](https://github.com/python/cpython/blob/v3.15.3/Python/jit.c)；开启 JIT 时容器 `memory.max` 至少多留 25% 余量，16 KiB 页 ARM64 实例上 `cpython:jit` 超总 RSS 20% 即评估退回 Tier 1[[28]](https://github.com/python/cpython/issues/116017)[[29]](https://github.com/python/cpython/issues/119730)。
- [ ] **校验容器安全策略与 W^X 权限**：SELinux（`execmem`）或严苛 seccomp 环境下启动日志出现 `JIT unable to protect executable memory` 告警时直接锁定 `PYTHON_JIT=0`，不为实验 JIT 放宽权限[[13]](https://github.com/python/cpython/blob/v3.15.3/Python/jit.c)。
- [ ] **实测原生调试器与监控插桩兼容**：在 3.15 JIT 实例验证 `gdb -batch -ex bt -p <PID>` 与 `profiling.sampling` 栈展开正常[[19]](https://docs.python.org/3/whatsnew/3.15.html)；开启 PEP 669 字节码事件监听后 `ENTER_EXECUTOR` 会回退 Tier 1，排障完毕及时卸载工具。
- [ ] **不将长期 SLA 绑定在 3.15 实验 JIT**：鉴于 2026 年 12 月指导委员会通知 3.16 从 `main` 移出实验性 JIT[[20]](https://peps.python.org/pep-0836/)[[21]](https://discuss.python.org/t/an-announcement-from-the-steering-council-regarding-the-jit-project/107638/45)，长期需 2x–10x 提速的核心算子规划迁往 Rust（PyO3）、Cython 或 CinderX[[25]](https://github.com/facebookincubator/cinderx)。
- [ ] **预置 `PYTHON_JIT=0` 零改码秒级止血开关**：部署清单保留 `PYTHON_JIT=0` 回滚项；灰度期遇异常崩溃、RSS 越 85% 或尾延迟反升，立即切 `PYTHON_JIT=0` 滚动重启退回 Tier 1，再留转储与 `PYTHON_OPT_DEBUG` 轨迹离线排查。

---

## 延伸阅读

- **本书相邻篇目**：
  - [PY-01｜对象与容器｜PyObject、PyTypeObject、属性查找与描述符协议](./01-pyobject-type-descriptor.md) — `PyTypeObject` 与实例内联值数组底层布局。
  - [PY-05｜编译与虚拟机｜PEG 解析器、AST、符号表与字节码编译管线](./05-peg-parser-ast-compiler.md) — 编译期预留全零 `CACHE` 槽位。
  - [PY-06｜编译与虚拟机｜字节码虚拟机、零开销栈帧与异常表](./06-ceval-frames-bytecode.md) — `_PyInterpreterFrame`、3.14 尾调用解释器与 `stackrefs`。
  - [PY-08｜编译与虚拟机｜函数对象、闭包 Cell、绑定方法与 Vectorcall 协议](./08-functions-closures-vectorcall.md) — `CALL_PY_EXACT_ARGS` 与 `func_version` 调用快路径。
  - [PY-12｜语言机制与异步｜元类构造协议、ABC 虚拟子类与 PEP 649 延迟注解](./12-metaclasses-abc-annotations.md) — 元类描述符优先级规则。
  - [PY-13｜并发与并行｜GIL 演化、PEP 703 Free-Threading 与子解释器](./13-gil-free-threading-subinterp.md) — 无 GIL 重开 PEP 659 特化与暂互斥 JIT 边界。
  - [PY-16｜内存与回收｜引用计数、永生对象、弱引用与析构陷阱](./16-refcount-immortal-weakref.md) — 永生对象支撑 `_LOAD_CONST_INLINE_BORROW`。
  - [PY-22｜生态、扩展与诊断｜PEP 669 零开销监控、Tachyon 采样剖析与进程外调试](./22-monitoring-tachyon-debugging.md) — `_co_instrumentation_version` 穿透执行器。
- **兄弟系列在线对照**：
  - [SRE-Runtime](https://zyaochen.github.io/sre-runtime/) — 运行时预热、内存治理与线上 SLO 视角。
  - [Go 源码长卷](https://zyaochen.github.io/go-source-scroll/) — 对照静态 AOT 编译与 SSA 优化管线。
  - [Rust 源码长卷](https://zyaochen.github.io/rust-source-scroll/) — 对照编译期单态化与 PyO3 热核下沉实践。
  - [SRE-System](https://zyaochen.github.io/sre-system/) — 4 KiB / 16 KiB 虚拟内存页、`mmap`、`mprotect` W^X 与指令缓存一致性。

## 参考文献

[1] Mark Shannon. PEP 659 – Specializing Adaptive Interpreter (2021) [https://peps.python.org/pep-0659/](https://peps.python.org/pep-0659/)

[2] Python Documentation. What's New In Python 3.11: Faster CPython (2022) [https://docs.python.org/3/whatsnew/3.11.html](https://docs.python.org/3/whatsnew/3.11.html)

[3] CPython Core Developers. CPython 3.15.3 `Python/specialize.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Python/specialize.c](https://github.com/python/cpython/blob/v3.15.3/Python/specialize.c)

[4] CPython Core Developers. CPython 3.15.3 `Include/internal/pycore_code.h` (2026) [https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_code.h](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_code.h)

[5] CPython Core Developers. CPython 3.15.3 `Include/internal/pycore_backoff.h` (2026) [https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_backoff.h](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_backoff.h)

[6] CPython Core Developers. CPython 3.15.3 `Objects/typeobject.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Objects/typeobject.c](https://github.com/python/cpython/blob/v3.15.3/Objects/typeobject.c)

[7] CPython Core Developers. CPython 3.15.3 `InternalDocs/interpreter.md` (2026) [https://github.com/python/cpython/blob/v3.15.3/InternalDocs/interpreter.md](https://github.com/python/cpython/blob/v3.15.3/InternalDocs/interpreter.md)

[8] CPython Core Developers. CPython 3.15.3 `Python/optimizer.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Python/optimizer.c](https://github.com/python/cpython/blob/v3.15.3/Python/optimizer.c)

[9] CPython Core Developers. CPython 3.15.3 `Python/optimizer_analysis.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Python/optimizer_analysis.c](https://github.com/python/cpython/blob/v3.15.3/Python/optimizer_analysis.c)

[10] CPython Core Developers. CPython 3.15.3 `Include/internal/pycore_optimizer.h` (2026) [https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_optimizer.h](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_optimizer.h)

[11] CPython Core Developers. CPython 3.15.3 `Python/tier2_engine.md` (2026) [https://github.com/python/cpython/blob/v3.15.3/Python/tier2_engine.md](https://github.com/python/cpython/blob/v3.15.3/Python/tier2_engine.md)

[12] CPython Core Developers. CPython 3.15.3 `InternalDocs/jit.md` (2026) [https://github.com/python/cpython/blob/v3.15.3/InternalDocs/jit.md](https://github.com/python/cpython/blob/v3.15.3/InternalDocs/jit.md)

[13] CPython Core Developers. CPython 3.15.3 `Python/jit.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Python/jit.c](https://github.com/python/cpython/blob/v3.15.3/Python/jit.c)

[14] Brandt Bucher, Savannah Ostrowski. PEP 744 – JIT Compilation (2024) [https://peps.python.org/pep-0744/](https://peps.python.org/pep-0744/)

[15] Haoran Xu, Fredrik Kjolstad. Copy-and-Patch Compilation: A fast compilation algorithm for high-level languages and bytecode (2021) [https://arxiv.org/abs/2011.13127](https://arxiv.org/abs/2011.13127)

[16] Haoran Xu. Building a baseline JIT for Lua automatically (2023) [https://sillycross.github.io/2023/05/12/2023-05-12/](https://sillycross.github.io/2023/05/12/2023-05-12/)

[17] Python Documentation. What's New In Python 3.13: Experimental JIT compiler (2024) [https://docs.python.org/3/whatsnew/3.13.html](https://docs.python.org/3/whatsnew/3.13.html)

[18] Python Documentation. What's New In Python 3.14: Binary releases for the experimental JIT & `sys._jit` (2025) [https://docs.python.org/3/whatsnew/3.14.html](https://docs.python.org/3/whatsnew/3.14.html)

[19] Python Documentation. What's New In Python 3.15: Upgraded experimental JIT compiler (2026) [https://docs.python.org/3/whatsnew/3.15.html](https://docs.python.org/3/whatsnew/3.15.html)

[20] Savannah Ostrowski, Ken Jin, Brandt Bucher. PEP 836 – JIT Go Brrr: The Path to a Supported JIT Compiler for CPython (Withdrawn, 2026) [https://peps.python.org/pep-0836/](https://peps.python.org/pep-0836/)

[21] Python Steering Council. An announcement from the Steering Council regarding the JIT project (2026-12-15) [https://discuss.python.org/t/an-announcement-from-the-steering-council-regarding-the-jit-project/107638/45](https://discuss.python.org/t/an-announcement-from-the-steering-council-regarding-the-jit-project/107638/45)

[22] PyPy Team. Goals and Architecture Overview (2026) [https://doc.pypy.org/en/latest/architecture.html](https://doc.pypy.org/en/latest/architecture.html)

[23] PyPy Team. PyPy Speed Center Benchmarks (2026) [https://speed.pypy.org/](https://speed.pypy.org/)

[24] Max Bernstein (Engineering at Meta). How the Cinder JIT's function inliner helps us optimize Instagram (2022) [https://engineering.fb.com/2022/05/02/open-source/cinder-jits-instagram/](https://engineering.fb.com/2022/05/02/open-source/cinder-jits-instagram/)

[25] Meta Open Source. CinderX: High-performance Python runtime extension (2026) [https://github.com/facebookincubator/cinderx](https://github.com/facebookincubator/cinderx)

[26] Pyston Team. Pyston: A faster and highly-compatible implementation of the Python programming language (2023) [https://github.com/pyston/pyston](https://github.com/pyston/pyston)

[27] Oscar Benjamin, Brandt Bucher (CPython). Issue #94822: Optimiser breaks attribute lookup from metaclass property (2022) [https://github.com/python/cpython/issues/94822](https://github.com/python/cpython/issues/94822)

[28] Brandt Bucher (CPython). Issue #116017: Compiling tiny traces wastes lots of memory (2024) [https://github.com/python/cpython/issues/116017](https://github.com/python/cpython/issues/116017)

[29] Diego Russo, Brandt Bucher (CPython). Issue #119730: JIT: improve memory allocation (2024) [https://github.com/python/cpython/issues/119730](https://github.com/python/cpython/issues/119730)

[30] CPython Contributors. Issue #99862: Slower string concatenation in CPython 3.11 (2022) [https://github.com/python/cpython/issues/99862](https://github.com/python/cpython/issues/99862)

---

上一篇：[PY-06｜编译与虚拟机｜字节码虚拟机、零开销栈帧与异常表](./06-ceval-frames-bytecode.md) · [目录](./README.md) · 下一篇：[PY-08｜编译与虚拟机｜函数对象、闭包 Cell、绑定方法与 Vectorcall 协议](./08-functions-closures-vectorcall.md)
