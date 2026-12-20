# PY-05｜编译与虚拟机｜PEG 解析器、AST、符号表与字节码编译管线

> **一句话**：CPython 3.15 从源码到可执行字节码经过六道分工严密的阶段——词法切分、选择性记忆化的 PEG 解析器（PEP 617）、单池分配的 ASDL 抽象语法树、两遍静态符号表、基于控制流图的优化器与 16 位 wordcode 定点汇编器，最终经 16 B `.pyc` 头部（PEP 552）与 `marshal` v6 持久化落盘。
>
> 🎯 **这篇文档解决什么问题**：讲清 PEP 617 如何以 20 条 `(memo)` 规则和 10 条左递归种子循环取代沿用三十年的 LL(1) 解析器，讲清 `PyArena` 8,192 B 块池如何托管 AST 与 `Memo` 节点，讲清 `Python/symtable.c` 两遍遍历如何把变量静态收敛为五类作用域并内联推导式（PEP 709），讲清 `Python/flowgraph.c` 的常量折叠熔断、64 局部未初始化位掩码、超指令融合与冷块后置，拆解 `.pyc` 魔数 3666、整秒 `mtime` 碰撞与 `marshal` v6 栈深边界，并给出三起公开事故复盘、可复算算例与 12 条上线检查项。
>
> 使用方式：适合排查 Python 冷启动编译耗时、`.pyc` 陈旧缓存错乱、动态规则热更新失效、深层语法嵌套 OOM 与 `ast`/`marshal` 栈崩溃的工程师。文中源码锚定 CPython 3.15.3，公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

- **结论 1（PEG 以 10% 内开销换取无限前瞻与直出 AST）**：Python 3.9 经 PEP 617 用 `pegen` 生成的 C PEG 解析器取代 LL(1) 并取消中间 CST 层[[1]](https://github.com/python/cpython/blob/v3.15.3/InternalDocs/parser.md)[[17]](https://peps.python.org/pep-0617/)。CPython 3.15.3 的 `Grammar/python.gram` 含 278 条规则（生成 39,699 行 `Parser/parser.c`），仅对 20 条枢纽规则标注 `(memo)` 并对 10 条左递归 `_raw` 规则启用种子循环[[3]](https://github.com/python/cpython/blob/v3.15.3/Grammar/python.gram)[[6]](https://github.com/python/cpython/blob/v3.15.3/Parser/parser.c)。选择性 Packrat 把 10,000 token 模块的记忆化内存压在 937.50 KiB（较全量缓存的 7.63 MiB 省 8.33 倍），令速度与内存落回旧 LL(1) 的 10% 以内[[17]](https://peps.python.org/pep-0617/)，但漏标 `(memo)` 仍会把深层嵌套推入指数回溯[[25]](https://github.com/python/cpython/issues/93671)[[26]](https://github.com/python/cpython/pull/93680)。
- **结论 2（两遍符号表静态锁定作用域，PEP 709 消灭推导式帧开销）**：`Python/symtable.c` 第一遍向 7 类 `_Py_block_ty` 收集 `DEF_*` 标志，第二遍自顶向下传 `bound`、自底向上回传 `free`，把每个名字静态定为 `LOCAL`、`GLOBAL_EXPLICIT`、`GLOBAL_IMPLICIT`、`FREE`、`CELL` 五类[[8]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_symtable.h)[[9]](https://github.com/python/cpython/blob/v3.15.3/Python/symtable.c)。Python 3.12 的 PEP 709 把列表/集合/字典推导内联进宿主作用域（`ste_comp_inlined`），微基准提速最高达 2 倍、真实综合基准提速约 11%[[19]](https://peps.python.org/pep-0709/)。
- **结论 3（常量折叠下沉至 CFG，配合 64 局部掩码与超指令压榨字节码密度）**：CPython 3.15.3 将常量折叠收口于 `Python/flowgraph.c`，以 `MAX_INT_SIZE = 128` 位、`MAX_COLLECTION_SIZE = 256`、`MAX_STR_SIZE = 4096` 与 `MAX_TOTAL_ITEMS = 1024` 熔断编译期膨胀[[12]](https://github.com/python/cpython/blob/v3.15.3/Python/flowgraph.c)；`Python/ast_preprocess.c` 专注 `-O`/`-OO` 裁剪、`%` 格式化重写与 PEP 765 `finally` 控制流 `SyntaxWarning`[[10]](https://github.com/python/cpython/blob/v3.15.3/Python/ast_preprocess.c)[[20]](https://peps.python.org/pep-0765/)。随后 CFG 执行 64 局部未初始化分析、超指令与借用加载降级、冷块后置，再由 `Python/assemble.c` 定点求解 `EXTENDED_ARG` 偏移产出 `PyCodeObject`[[13]](https://github.com/python/cpython/blob/v3.15.3/Python/assemble.c)。
- **结论 4（`.pyc` 头部扩至 16 B，默认整秒 `mtime` 存在同秒同尺寸碰撞盲区）**：CPython 3.15.3 魔数为 `PYC_MAGIC_NUMBER = 3666`（`52 0e 0d 0a`）[[15]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_magic_number.h)，PEP 552 在 16 B 头部的 `[4:8]` 插入模式标志，并在 `[8:16]` 存放整秒 `mtime`+大小或 64 位 SipHash-1-3 摘要[[16]](https://github.com/python/cpython/blob/v3.15.3/Lib/importlib/_bootstrap_external.py)[[18]](https://peps.python.org/pep-0552/)。默认时间戳截断亚秒精度，同秒等长覆写会静默加载旧 `.pyc`[[28]](https://github.com/python/cpython/issues/75953)；而对 600 模块（14.65 MiB 源码）切 `CHECKED_HASH` 仅多耗 9.77 ms（+6.51%）即可彻底消除陈旧碰撞。
- **结论 5（`marshal` v6 为代码对象去重，但 `ast` 与 `marshal` 均非不可信输入防线）**：CPython 3.15.3 将 `Py_MARSHAL_VERSION` 升至 6（v5 加 `TYPE_SLICE`，v6 加 `TYPE_FROZENDICT`）[[14]](https://github.com/python/cpython/blob/v3.15.3/Python/marshal.c)[[23]](https://docs.python.org/3/library/marshal.html)，`FLAG_REF` + `TYPE_REF` 使 32 B 标识符重复 50 次由 1,700 B 压至 279 B（-83.6%）。但 Windows PGO 下 `marshal.loads()` 击穿 C 栈事故[[29]](https://github.com/python/cpython/issues/77901) 与 301 字符即可打崩 `ast.literal_eval()` 的限制[[30]](https://github.com/python/cpython/issues/83340) 表明，二者均不可直接暴露给不可信外部输入。

本篇按全书四维展开：结构维度解剖 LP64 下 `Token`（56 B）、`Memo`（32 B）、`PyArena` 8,192 B 块、7 类 `PySTEntryObject` 与 16 B `.pyc` 头；时序维度追踪 PEG 有序选择、左递归种子循环、两遍符号表传导与 `EXTENDED_ARG` 偏移定点收敛；成本维度借 `calc/05.py` 量化选择性记忆化内存、指数回溯放大、超指令压缩、`marshal` 去重与四种 `.pyc` 模式冷启动耗时；演进维度串联 LL(1) 到 PEP 617/552/709/765 与 `marshal` v6 的替换链，并以三起公开事故和 12 条 Runbook 收口。

![编译前端从 LL(1) 演进到 PEG 与 CFG](assets/05-peg-parser-ast-compiler/fig-01.svg)

| 章节 | 回答的线上问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | 换 PEG 后为何支持软关键字，又为何会在嵌套语法下内存猛涨 | PEP 617 有序选择、20 `(memo)` + 10 左递归 `_raw`、`PyArena` 8 KiB 块 | `python3 -d`、`ast.parse()` |
| 第 2 章 | 闭包、类体、推导式与延迟注解在编译期如何静态判定作用域 | ASDL AST、`ast_preprocess.c`、`symtable.c` 两遍五类作用域、PEP 709 | `symtable.symtable()`、`ast.dump()` |
| 第 3 章 | 哪些常量会被折叠，为何生成 `LOAD_FAST_BORROW_LOAD_FAST_BORROW` | `flowgraph.c` 折叠熔断、64 局部掩码、超指令融合、冷块后置与定点汇编 | `dis.dis(..., show_caches=True)` |
| 第 4 章 | 改了 `.py` 为何仍跑旧代码，`.pyc` 头部和 `marshal` 版本如何校验 | 魔数 3666、16 B PEP 552 头部、SipHash-1-3、`marshal` v6 `FLAG_REF` | `python3 -m compileall`、`importlib.util.MAGIC_NUMBER` |
| 第 5 章 | 真实团队在 PEG 回溯、`.pyc` 失效与 `marshal` 栈深上踩过哪些坑 | `cpython#93671` 24 GB OOM、Fedora `rpmlint` + `#75953`、Windows PGO `#77901` | `perf`、`py_compile`、`ulimit` |
| 第 6 章 | 上线前与故障时怎样守住编译确定性、缓存新鲜度与解析安全边界 | 12 条覆盖预编译模式、魔数清理、不可信解析隔离与语法告警的检查项 | `-B`、`--invalidation-mode`、`-W error::SyntaxWarning` |

---

## 第 1 章 · 从 LL(1) 到 PEP 617：PEG 解析器、Packrat 记忆化与 PyArena 内存模型

### 1.1 历史替换：为什么 LL(1) 走了三十年还是被换掉

Python 1.0 至 3.8 长期采用表驱动 LL(1) 解析器（`Parser/pgen`）：仅凭 1 个前瞻 token 查 DFA 状态表决定唯一分支，时间严格线性、内存极低。但随着语言持续演进，LL(1) 撞上三道结构墙[[17]](https://peps.python.org/pep-0617/)：

1. **无限前瞻无法表达**：如多上下文 `with (open(a) as f1, open(b) as f2):`，看到 `(` 后可能需越过任意多个 token 才能区分普通括号表达式与 `with` 项列表；赋值目标 `a, b = expr` 与表达式语句前缀重合，旧解析器只能先接受过宽的 `testlist_star_expr`，再在 AST 转换期靠数百行 C 补丁拒绝 `1 + 2 = 3` 这类非法左侧。
2. **CST/AST 双树搬运沉重**：LL(1) 先产出冗余的具体语法树（CST），再经数千行 `Python/ast.c` 逐层翻译为 AST，每添新语法都要同步改动两套结构且推高编译期峰值内存。
3. **软关键字难以落地**：LL(1) 靠全局硬关键字驱动表分叉，无法优雅支持仅在特定语句生效、其余位置仍可作变量名的上下文关键字[[1]](https://github.com/python/cpython/blob/v3.15.3/InternalDocs/parser.md)。

2020 年，Guido van Rossum、Pablo Galindo Salgado 与 Lysandros Nikolaou 提出 PEP 617，基于 Bryan Ford 在 ICFP 2002 奠定的 PEG 与 Packrat 理论[[21]](https://bford.info/pub/lang/packrat-icfp02/)，在 Python 3.9 切换为 `Tools/peg_generator/pegen` 生成的递归下降 C 解析器，并在 Python 3.10 彻底删除旧 LL(1) 与 CST 层。调优后新解析器在速度与峰值内存上均逼近旧版 10% 以内，部分大文件基准甚至反超旧 LL(1)（PEP 617 所录大文件编译对比中，旧版耗时 1.44 s、峰值 RSS 836 MiB，新版更快更省内存）[[17]](https://peps.python.org/pep-0617/)。

PEG 与上下文无关文法（CFG）的核心分水岭在于有序选择算子 `A | B`：按书写次序依次试探，首条匹配成功即立即采纳，哪怕外层后续失败也绝不回头改试 `B`。PEG 因而天然无二义性，却要求把更长的前缀分支写在更短分支之前——若把 `if expr then block` 写在 `if expr then block else block` 前面，带 `else` 的分支将永远不可达。同时，CPython 的 `pegen` 保留独立的词法前端（`Parser/lexer/` 与 `Parser/tokenizer/`），先把字符流切分为带缩进 `INDENT`/`DEDENT`、编码声明与 f-string/t-string 状态的 token 流，再由 PEG 规则直接经内嵌 C 动作 `{ _PyAST_... }` 产出 AST[[2]](https://github.com/python/cpython/blob/v3.15.3/InternalDocs/compiler.md)。

### 1.2 选择性 Packrat 记忆化与左递归种子循环

朴素递归下降实现 PEG 面临两道障碍：无限前瞻叠加回溯最坏退化为指数时间 $`O(2^n)`$；遇左递归产生式（如 `sum: sum '+' term | term`）则会零消耗无限自调用直至爆栈。Bryan Ford 的 Packrat 解析通过缓存每个（规则，token 位置）的匹配结果将时间压回线性 $`O(n)`$[[21]](https://bford.info/pub/lang/packrat-icfp02/)；Sérgio Medeiros、Fabio Mascarenhas 与 Roberto Ierusalimschy 的研究及 Warth 等人的种子增长法表明，复用该记忆化表即可在 PEG 中干净支持直接、间接及隐藏左递归[[1]](https://github.com/python/cpython/blob/v3.15.3/InternalDocs/parser.md)[[22]](https://arxiv.org/abs/1207.0443)。

但全量 Packrat 在 C 热路径上代价过高：简单规则查链表缓存往往比直接重算更慢，且会推高内存。核查 CPython 3.15.3 的 `Grammar/python.gram` 与生成的 39,699 行 `Parser/parser.c`，CPython 采用精准的"选择性记忆化"策略[[3]](https://github.com/python/cpython/blob/v3.15.3/Grammar/python.gram)[[6]](https://github.com/python/cpython/blob/v3.15.3/Parser/parser.c)：

- 全文法共 278 条规则，含 69 条仅出错时启用的 `invalid_*` 规则；
- 其余 209 条常规规则默认关闭缓存，仅对其中 19 条高回溯枢纽规则显式加注 `(memo)`（连同 `invalid_*` 中的 `invalid_named_expression`，全文件共计 20 条：`simple_stmt`、`import_stmt`、`block`、`closed_pattern`、`star_pattern`、`type_param`、`expression`、`star_expression`、`disjunction`、`conjunction`、`inversion`、`factor`、`await_primary`、`tstring`、`strings`、`arguments`、`star_target`、`target_with_star_atom`、`del_target`、`invalid_named_expression`）；
- 另有 10 条左递归规则（`dotted_name`、`attr`、`bitwise_or`、`bitwise_xor`、`bitwise_and`、`shift_expr`、`sum`、`term`、`primary`、`t_primary`）自动拆成 `*_rule` 包装器与 `*_raw` 产生式，强制利用记忆化驱动种子增长。

对照 CPython 3.15.3 `Parser/parser.c` 中 `sum_rule()` 的真实生成代码[[6]](https://github.com/python/cpython/blob/v3.15.3/Parser/parser.c)：

```c
// Parser/parser.c (CPython 3.15.3, generated from Grammar/python.gram)
#ifdef __wasi__
#  ifdef Py_DEBUG
#    define MAXSTACK 1000
#  else
#    define MAXSTACK 4000
#  endif
#else
#  define MAXSTACK 6000
#endif

static expr_ty
sum_rule(Parser *p)
{
    if (p->level++ == MAXSTACK || _Py_ReachedRecursionLimitWithMargin(PyThreadState_Get(), 1)) {
        _Pypegen_stack_overflow(p);
    }
    expr_ty _res = NULL;
    if (_PyPegen_is_memoized(p, sum_type, &_res)) {
        p->level--;
        return _res;
    }
    int _mark = p->mark;
    int _resmark = p->mark;
    while (1) {
        int tmpvar_6 = _PyPegen_update_memo(p, _mark, sum_type, _res);
        if (tmpvar_6) {
            p->level--;
            return _res;
        }
        p->mark = _mark;
        void *_raw = sum_raw(p);
        if (p->error_indicator) {
            p->level--;
            return NULL;
        }
        if (_raw == NULL || p->mark <= _resmark)
            break;
        _resmark = p->mark;
        _res = _raw;
    }
    p->mark = _resmark;
    p->level--;
    return _res;
}
```

![PEG 靠选择性记忆化与种子循环解左递归](assets/05-peg-parser-ast-compiler/fig-02.svg)

以左结合表达式 `a + b + c` 追踪 `sum_rule` 四步闭环：

1. **深度护栏与查表**：递增 `p->level` 并校验 `MAXSTACK`（常规平台 6,000，WASI 调试版 1,000 / 发布版 4,000）与硬件 C 栈安全边际，越界则调用 `_Pypegen_stack_overflow()` 抛出 `MemoryError`。随后 `_PyPegen_is_memoized()` 遍历 `p->tokens[p->mark]->memo` 单链表，命中时直接恢复 `p->mark = m->mark` 并返回缓存 AST[[5]](https://github.com/python/cpython/blob/v3.15.3/Parser/pegen.c)。
2. **播种 `NULL` 阻断死递归**：未命中时先用 `_PyPegen_update_memo(p, 0, sum_type, NULL)` 在 `Token[0].memo` 写入失败种子，再调 `sum_raw(p)`。`sum_raw` 首分支 `sum '+' term` 回访 `sum_rule` 时立即撞上 `NULL` 失败，转向基底分支 `term` 匹配 `a`（`mark = 1`）。
3. **迭代扩张种子**：因 `p->mark > _resmark`，循环将缓存原地更新为 `(a, mark=1)` 并重置 `p->mark = 0` 重进 `sum_raw`。第二轮命中 `a` 后吞下 `+ b` 产出 `BinOp(a, Add, b)`（`mark = 3`）；第三轮继续扩张为 `BinOp(BinOp(a, Add, b), Add, c)`（`mark = 5`）。
4. **不动点退出**：第四轮后继无加减运算符，位置不再推进，`break` 退出循环并将 `p->mark` 拨回 `_resmark`。

由此产生两条文法纪律[[1]](https://github.com/python/cpython/blob/v3.15.3/InternalDocs/parser.md)：文法动作不可原地修改下层返回的 AST 节点（该指针可能正挂在 `Token.memo` 里供其他分支复用）；确定语句分支后立即插入剪枝算子 `~`（cut），阻断无意义的跨分支回溯。

### 1.3 两遍 `invalid_` 错误恢复与五个软关键字

PEG 规则返回 `NULL` 只表示"改试下一分支"，天然缺乏语法错误点概念。当首遍解析彻底失败且未抛异常时，解析器默认采用"最远失败位置启发式"报错[[1]](https://github.com/python/cpython/blob/v3.15.3/InternalDocs/parser.md)。为在零常态损耗的前提下输出 Python 3.10+ 精准的范围错误提示，`Parser/pegen.c` 中的 `_PyPegen_run_parser()` 实施两遍解析[[5]](https://github.com/python/cpython/blob/v3.15.3/Parser/pegen.c)：

- **第一遍（`p->call_invalid_rules = 0`）**：完全跳过 69 条 `invalid_*` 规则，合法源码一遍直出 AST；若开启 `PyPARSE_ALLOW_INCOMPLETE_INPUT` 且失败于末尾，直接抛 `IncompleteInputError` 供 REPL 续行。
- **第二遍（`p->call_invalid_rules = 1`）**：仅当首遍失败时重启并激活 `invalid_*` 规则，经 `Parser/pegen.h` 的 `RAISE_SYNTAX_ERROR_KNOWN_RANGE` / `RAISE_SYNTAX_ERROR_KNOWN_LOCATION` 输出带行列区间高亮的 `SyntaxError`[[4]](https://github.com/python/cpython/blob/v3.15.3/Parser/pegen.h)；若二遍仍未命中专用规则，则回退首遍的最远失败坐标以免偏移定位。

关键字识别同样分设两关：35 个硬关键字在词法入队函数 `initialize_token()` 中经 `_get_keyword_or_name_type()` 按长度直查 `reserved_keywords[]`（`n_keyword_lists = 9`）立即转成专属 token 类型；软关键字则保持普通 `NAME` token，仅在特定产生式经 `_PyPegen_expect_soft_keyword()` 比对字面值。CPython 3.15.3 `Parser/parser.c` 中 `soft_keywords[]` 共收录 5 项：

```c
// Parser/parser.c (CPython 3.15.3)
static char *soft_keywords[] = {
    "_",      // PEP 634 (3.10): match/case 通配符
    "case",   // PEP 634 (3.10): case 子句
    "lazy",   // PEP 810 (3.15): lazy import 显式延迟导入
    "match",  // PEP 634 (3.10): 结构化模式匹配语句
    "type",   // PEP 695 (3.12): 泛型类型别名 type Alias[T] = ...
    NULL,
};
```

正靠 PEG 无限前瞻，Python 3.15 才能在不破坏存量 `lazy = True` 变量的前提下引入 `lazy import`（详见 [PY-19](./19-import-system-lazy-imports.md)）。

### 1.4 LP64 内存剖面：`Token`、`Memo` 与 8 KiB `PyArena`

对照 64 位 LP64 下 `Parser/pegen.h` 与 `Python/pyarena.c` 的精确字段布局[[4]](https://github.com/python/cpython/blob/v3.15.3/Parser/pegen.h)[[7]](https://github.com/python/cpython/blob/v3.15.3/Python/pyarena.c)：

```c
// Parser/pegen.h (CPython 3.15.3, LP64)
typedef struct _memo {
    int type;               // 4 B (+ 4 B 填充)
    void *node;             // 8 B: 缓存 AST 节点指针或 NULL
    int mark;               // 4 B (+ 4 B 填充): 匹配结束下标
    struct _memo *next;     // 8 B: 同 Token 链表后继
} Memo;                     // 合计: 32 B

typedef struct {
    int type;               // 4 B (+ 4 B 填充)
    PyObject *bytes;        // 8 B: 原始 token 字节对象
    int level;              // 4 B: 括号层级
    int lineno, col_offset, end_lineno, end_col_offset;  // 16 B (+ 4 B 填充)
    Memo *memo;             // 8 B: Packrat 缓存链表头
    PyObject *metadata;     // 8 B: f-string/t-string 元数据
} Token;                    // 合计: 56 B
```

所有 `Memo`、ASDL AST 节点与 `asdl_seq` 序列均不带引用计数，统一向 `Python/pyarena.c` 的 `PyArena` 顺序 bump 申请：`#define DEFAULT_BLOCK_SIZE 8192`、`#define ALIGNMENT 8`，每块前置 32 B `struct _block` 头部（共 8,224 B），单次超 8,192 B 则分配精确尺寸大块；`PyArena` 不提供单独释放，编译结束时由 `_PyArena_Free()` 一次性释放整条块链并对 `a_objects` 列表中登记的 `PyObject *` 统一 `Py_DECREF`[[7]](https://github.com/python/cpython/blob/v3.15.3/Python/pyarena.c)。

![Memo 挂在 Token 链表并由 Arena 批量释放](assets/05-peg-parser-ast-compiler/fig-03.svg)

按 `calc/05.py` 复算 10,000 token（约 1,500–2,000 行）模块的解析内存：

| 指标（LP64，CPython 3.15.3，`calc/05.py`） | 选择性记忆化（20 `(memo)` + 10 左递归） | 全量 Packrat（209 常规规则全缓存） | 比率 / 差值 |
|---|---|---|---|
| `Token` + `Token **` 指针表（10,000 项） | 625.00 KiB（56 B + 8 B / 项） | 625.00 KiB | 相同 |
| `Memo` 原始字节（32 B / 项） | 937.50 KiB（均 3 项 / token） | 7.63 MiB（均 25 项 / token） | 全量高 8.33x |
| `PyArena` 8,192 B 块数与含头总量 | 118 块（947.69 KiB） | 977 块（7.66 MiB） | 多占 859 块 |

反之，若可自嵌套规则漏标 `(memo)`（设分支因子 $`b = 2`$），访问次数随嵌套深度 $`d`$ 从线性 $`2d`$ 失控放大为 $`2^d`$；因 `PyArena` 只进不出，每次失败尝试分配的废弃节点全部滞留直至编译结束（按 `calc/05.py` 每步 100 B 估算）：

| 嵌套深度 $`d`$ | 无 `(memo)` 指数访问 $`2^d`$ | 启用 `(memo)` 线性上界 $`2d`$ | 无 `(memo)` 估测 `PyArena` 占用 |
|---|---|---|---|
| 10 | 1,024 | 20 | 100.00 KiB |
| 20 | 1,048,576 | 40 | 100.00 MiB |
| 28 | 268,435,456 | 56 | 25.00 GiB（触发 OOM） |
| 30 | 1,073,741,824 | 60 | 100.00 GiB |
| 100 | $`1.27 \times 10^{30}`$ | 200 | 物理上不可完成 |

---

## 第 2 章 · ASDL 抽象语法树、AST 预处理与两遍符号表分析

### 2.1 `Python.asdl`、双形态 AST 与不可信输入边界

PEG 规则动作直接产出符合 Zephyr ASDL 规范的抽象语法树[[2]](https://github.com/python/cpython/blob/v3.15.3/InternalDocs/compiler.md)。`Parser/Python.asdl` 定义了 4 类模块根、语句族 `stmt`、表达式族 `expr`、模式族 `pattern` 与泛型参数族 `type_param` 及其起止行列属性，由 `Parser/asdl_c.py` 自动生成两份 C 文件：

- `Include/internal/pycore_ast.h`：将各节点族生成为带 `enum kind` 标签的 `union` C 结构，由 `PyArena` 分配，供编译器各阶段零装箱高速遍历。
- `Python/Python-ast.c`：提供 `_PyAST_*` 构造函数及 C AST 与 Python `ast.AST` 对象之间的双向转换（`PyAST_mod2obj` / `PyAST_obj2mod`）。用户经 `ast.parse()` 修改树并传入 `compile()` 时，先由 `Python/ast.c` 的 `_PyAST_Validate()` 带 `Py_EnterRecursiveCall` 校验合法性，拦截畸形手工树致后端崩溃[[2]](https://github.com/python/cpython/blob/v3.15.3/InternalDocs/compiler.md)。

这里有一条高频误踩的安全边界：`ast.literal_eval()` 虽只求值字面量与容器，底层却仍调用 `ast.parse()` 走完整 PEG 解析与 AST 构造。Raymond Hettinger 在 `cpython#83340`（BPO-39159）指出，仅 301 个字符的深层嵌套表达式即可触发 `MemoryError` 或击穿 C 栈导致解释器硬崩溃[[30]](https://github.com/python/cpython/issues/83340)。面向不可信输入的数据交换应使用 `json.loads()`，确需解析外部 Python 片段则置于带 `RLIMIT_AS` 与 `RLIMIT_CPU` 的独立子进程中隔离。

### 2.2 `Python/ast_preprocess.c`：`-O`/`-OO` 裁剪与 PEP 765 静态告警

Python 3.7–3.13 曾把算术常量折叠放在 `Python/ast_opt.c`；CPython 3.14/3.15 将算术与容器折叠整体迁至下层 `Python/flowgraph.c`，原文件收口更名为 `Python/ast_preprocess.c`（入口 `_PyAST_Preprocess()`），在建符号表前执行四项前处理[[10]](https://github.com/python/cpython/blob/v3.15.3/Python/ast_preprocess.c)[[11]](https://github.com/python/cpython/blob/v3.15.3/Python/compile.c)：

1. **PEP 765 `finally` 控制流 `SyntaxWarning`（Python 3.14+）**：`ControlFlowInFinallyContext` 栈追踪 `in_finally`、`in_funcdef`、`in_loop` 三态，对直接跳出 `finally` 块的 `return`、`break`、`continue`（会静默吞掉 `try` 块未捕获异常）发出 `SyntaxWarning`[[10]](https://github.com/python/cpython/blob/v3.15.3/Python/ast_preprocess.c)[[20]](https://peps.python.org/pep-0765/)。
2. **`-O` 与 `-OO` 裁剪**：`optimize >= 1`（`-O`）在编译期剥离全部 `assert` 语句并设 `__debug__` 为 `False`；`optimize >= 2`（`-OO`）再剥离模块、类与函数文档字符串，缩减 `.pyc` 体积但会令依赖 `__doc__` 反射的框架失效。
3. **`%` 字符串格式化预处理**：`fold_binop()` 对 `"fmt" % (a, b)` 形式的字面量模板调用 `optimize_format()`，将其改写为与 f-string 共享通道的 `JoinedStr` / `FormattedValue`[[10]](https://github.com/python/cpython/blob/v3.15.3/Python/ast_preprocess.c)。
4. **模式匹配常量归一化**：`fold_const_match_patterns()` 对 `MatchValue` 与 `MatchMapping` 键做字面量符号归一化与语法校验。

### 2.3 `Python/symtable.c` 两遍静态作用域推导：7 类块与 5 类作用域

Python 变量类型动态，但词法作用域在编译期由 `_PySymtable_Build()` 完全静态锁死。核查 CPython 3.15.3 `Include/internal/pycore_symtable.h`，符号表定义 7 类 `_Py_block_ty`，并把低 12 位收集标志与位 13–16 的最终作用域编号（`SCOPE_OFFSET = 12`）压入同一枚 C `long` 存入 `ste_symbols`[[8]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_symtable.h)：

```c
// Include/internal/pycore_symtable.h (CPython 3.15.3)
typedef enum _block_type {
    FunctionBlock, ClassBlock, ModuleBlock,
    AnnotationBlock,        // PEP 649 延迟注解块 (__annotate__)
    TypeAliasBlock,         // PEP 695 type Alias[T] = ...
    TypeParametersBlock,    // PEP 695 def foo[T]() / class A[T]
    TypeVariableBlock,      // PEP 695 TypeVar 上界/约束/默认值
} _Py_block_ty;

#define DEF_GLOBAL     1          /* global 声明 */
#define DEF_LOCAL      2          /* 当前块内赋值绑定 */
#define DEF_PARAM      (2<<1)     /* 形参 */
#define DEF_NONLOCAL   (2<<2)     /* nonlocal 声明 */
#define USE            (2<<3)     /* 读取引用 */
#define DEF_IMPORT     (2<<6)     /* import 绑定 */
#define DEF_COMP_ITER  (2<<8)     /* 推导式迭代变量 */
#define DEF_COMP_CELL  (2<<10)    /* PEP 709 内联推导单元变量 */
#define DEF_BOUND      (DEF_LOCAL | DEF_PARAM | DEF_IMPORT)

#define SCOPE_OFFSET 12
#define LOCAL 1
#define GLOBAL_EXPLICIT 2
#define GLOBAL_IMPLICIT 3
#define FREE 4
#define CELL 5
```

由于单遍扫描读到外层 `y = 1` 时无法预知后文嵌套函数是否捕获 `y`，也不知函数尾部是否藏着 `x = 2`，`Python/symtable.c` 采用经典两遍算法[[9]](https://github.com/python/cpython/blob/v3.15.3/Python/symtable.c)：

![两遍符号表把变量静态收敛为五类作用域](assets/05-peg-parser-ast-compiler/fig-04.svg)

1. **第一遍（收集 `DEF_*` 与建块树）**：`_PySymtable_Build()` 递归访问 AST，遇新作用域即调 `symtable_enter_block()` 建 `PySTEntryObject` 并以 AST 节点地址为键登记进 `st->st_blocks` 供后端 $`O(1)`$ 反查；同时按位或记录全部 `DEF_*` / `USE` 标志，并对类内双下划线私有属性执行 `_Py_MaybeMangle()` 改写。
2. **第二遍（作用域求解与闭包提升）**：`symtable_analyze()` 后序遍历块树：
   - **初定五类作用域（`analyze_name()`）**：`DEF_GLOBAL` 定为 `GLOBAL_EXPLICIT`（与 `DEF_NONLOCAL` 冲突则抛 `SyntaxError`）；`DEF_NONLOCAL` 须命中外层 `bound` 后定为 `FREE`；任何含 `DEF_BOUND` 的名字——即便赋值写在永不执行的 `if False: x = 1` 内——一律锁死为 `LOCAL`（这就是赋值前读取即抛 `UnboundLocalError`、不会回退查全局的根源）；纯 `USE` 则命中外层 `bound` 时为 `FREE`，否则为 `GLOBAL_IMPLICIT`[[9]](https://github.com/python/cpython/blob/v3.15.3/Python/symtable.c)。
   - **下传 `bound`、回传 `free` 并升级 `CELL`（`analyze_cells()`）**：子块分析后将自由变量集 `allfree` 回传父块；父块凡属 `LOCAL` 且出现在 `allfree`（或 `inlined_cells`）中的名字，原地升级为 `CELL (5)` 并从 `allfree` 消去，剩余未匹配名继续向上冒泡建立跨多层闭包链[[9]](https://github.com/python/cpython/blob/v3.15.3/Python/symtable.c)。

### 2.4 PEP 709 内联推导式与 `ClassBlock` 隔离边界

两处作用域边界细节直接影响字节码生成与性能：

- **`ClassBlock` 不向方法传递局部绑定**：类体局部变量不会并入下传给方法的 `bound` 集合，因此方法内裸写同名变量会跳过类字典直查外层函数或全局。唯一例外是零参数 `super()` 依赖的 `__class__` 魔术单元，由 `drop_class_free()` 截获并置 `ste_needs_class_closure = 1`（详见 [PY-08](./08-functions-closures-vectorcall.md)）[[8]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_symtable.h)[[9]](https://github.com/python/cpython/blob/v3.15.3/Python/symtable.c)。
- **PEP 709 内联推导式（Python 3.12+）**：Python 3.0–3.11 把列表/集合/字典推导编成独立嵌套函数，每次运行都要 `MAKE_FUNCTION` 与建栈帧。Carl Meyer 的 PEP 709 将这三类推导式（生成器表达式除外）直接内联进宿主作用域（`ste_comp_inlined = 1`），进入前用 `LOAD_FAST_AND_CLEAR` 将同名外层局部暂存栈上、退出恢复，既隔离迭代变量又消灭帧开销，使推导式微基准提速最高达 2 倍、真实综合基准提速约 11%[[19]](https://peps.python.org/pep-0709/)。

在 Python 3.14.7（与 CPython 3.15.3 `symtable.c` 一致）实测含闭包、`global` 与列表推导代码的 `symtable.symtable()` 输出：

```text
Table top (module):
  x: ['local', 'global_implicit']
  outer: ['local', 'global_implicit']
  z: ['global_explicit']
  Table __annotate__ (annotation):          # PEP 649 延迟注解隔离块
    .format: ['local', 'param']
  Table outer (function):
    p: ['local', 'param']                   # 被 inner 引用 -> 升级 CELL
    y: ['local']                            # 被 inner 引用 -> 升级 CELL
    inner: ['local']
    Table inner (function):
      z: ['global_explicit']
      x: ['global_implicit']
      y: ['free', 'in_frees']
      p: ['free', 'in_frees']
      range: ['global_implicit']
      i: ['local']                          # PEP 709 内联进 inner，无 <listcomp> 子表
```

可见 `[i * i for i in range(5)]` 已不衍生 `<listcomp>` 子表，且 PEP 649 自动拆出独立的 `__annotate__` 注解块（详见 [PY-12](./12-metaclasses-abc-annotations.md)）。

---

## 第 3 章 · CFG 控制流图优化与 16 位 Wordcode 定点汇编

### 3.1 `_PyAST_Compile` 五阶段编译管线与伪指令序列

`Python/compile.c` 的 `_PyAST_Compile()` 统领后端编译，每个代码单元顺序流经五道阶段[[2]](https://github.com/python/cpython/blob/v3.15.3/InternalDocs/compiler.md)[[11]](https://github.com/python/cpython/blob/v3.15.3/Python/compile.c)：

![AST 经预处理、CFG 优化与定点汇编生成代码对象](assets/05-peg-parser-ast-compiler/fig-05.svg)

1. **特性合并与前置分析（`compiler_setup()`）**：建立模块共享常量缓存 `c_const_cache`，依次执行 `_PyFuture_FromAST()`、`_PyAST_Preprocess()` 与 `_PySymtable_Build()`。
2. **发射伪指令序列（`Python/compile.c` + `Python/instruction_sequence.c`）**：`compiler_codegen()` 按 AST 节点调用 `compiler_visit_*` 与 `compiler_nameop()`，以逻辑标签（`jump_target_label`）代替具体偏移，并给每条指令挂接 `_Py_SourceLocation` 四元组坐标（隐式 `return None` 等合成指令记 `NO_LOCATION`）[[2]](https://github.com/python/cpython/blob/v3.15.3/InternalDocs/compiler.md)[[8]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_symtable.h)。
3. **转控制流图（`_PyCfg_FromInstructionSequence()`）**：按跳转与标签切分单入口单出口的基本块（`basicblock`）有向图[[11]](https://github.com/python/cpython/blob/v3.15.3/Python/compile.c)。
4. **CFG 优化与拍平（`_PyCfg_OptimizeCodeUnit()`）**：执行常量折叠、不可达剪除、64 局部未初始化分析、超指令与借用降级、冷块后置与栈深计算，再转回优化后线性伪指令序列[[12]](https://github.com/python/cpython/blob/v3.15.3/Python/flowgraph.c)。
5. **定点汇编（`_PyAssemble_MakeCodeObject()`）**：降级为 16 位 wordcode、预留内联 `CACHE` 槽、迭代收敛 `EXTENDED_ARG` 相对偏移并装配位置表与异常表产出 `PyCodeObject`[[13]](https://github.com/python/cpython/blob/v3.15.3/Python/assemble.c)。

### 3.2 `Python/flowgraph.c` 四项核心优化与安全熔断

告别早期直接在字节数组上打补丁的 `peephole.c` 后，CPython 3.15.3 在 `Python/flowgraph.c` 中实现了四组清晰的数据流与结构优化[[12]](https://github.com/python/cpython/blob/v3.15.3/Python/flowgraph.c)：

**一、带熔断上限的常量折叠与不可达消除**

`optimize_cfg()` 先内联无行号短块、清除 `if 0:` 或 `return` 后的死块，再由 `optimize_basic_block()` 折叠连续 `LOAD_CONST` 运算、将 `in [1, 2, 3]` 冻结为常量元组/集合、把 `a, b = b, a` 的 `BUILD_TUPLE(2) + UNPACK_SEQUENCE(2)` 改写为单条 `SWAP(2)`，并由 `remove_unused_consts()` 清理残留常量。为防 `1 << 10_000_000` 或 `'a' * 10_000_000` 在编译瞬间撑爆内存与 `.pyc`，源码硬编码四道熔断上限：

```c
// Python/flowgraph.c (CPython 3.15.3)
#define MAX_INT_SIZE           128  /* bits: 整数乘法/幂/左移结果位宽上限 */
#define MAX_COLLECTION_SIZE    256  /* items: 元组/集合重复折叠元素上限 */
#define MAX_STR_SIZE          4096  /* characters: 字符串/字节串重复长度上限 */
#define MAX_TOTAL_ITEMS       1024  /* 含嵌套容器的总元素数上限 */
```

`const_folding_safe_multiply()`、`const_folding_safe_power()` 与 `const_folding_safe_lshift()` 在计算前先用 `_PyLong_NumBits()` 预估位宽，超限（如 `1 << 128`）或除零直接返回 `NULL` 放弃折叠，把求值与异常留到运行期。

**二、64 局部 `uint64_t` 未初始化静态分析**

`add_checks_for_loads_of_uninitialized_variables()` 用一枚 64 位无符号整数位掩码跨基本块追踪函数前 64 个局部变量的"可能未初始化"状态（形参初始 0，非形参初始 1，`STORE_FAST` 清零、`DELETE_FAST` 置位）。凡数据流证明已赋值的加载保持无判空快指令 `LOAD_FAST`，仅在可能未定义处才写为 `LOAD_FAST_CHECK`。局部变量超过 64 个时，为防 $`O(\text{nlocals}^2)`$ 编译退化，第 65 个及之后退回单基本块扫描 `fast_scan_many_locals()`。

**三、超指令融合与借用加载降级**

`insert_superinstructions()` 对同基本块、同行且操作数均小于 16（`oparg < 16`）的相邻局部指令做两两融合，将两参数打包进单字节 `(arg1 << 4) | arg2`：`LOAD_FAST+LOAD_FAST` → `LOAD_FAST_LOAD_FAST`、`STORE_FAST+LOAD_FAST` → `STORE_FAST_LOAD_FAST`、`STORE_FAST+STORE_FAST` → `STORE_FAST_STORE_FAST`。随后 `ref_stack` 逃逸分析对安全局部加载进一步降级为免增减引用计数的 `LOAD_FAST_BORROW` 与 `LOAD_FAST_BORROW_LOAD_FAST_BORROW`。在 Python 3.14.7（与 3.15.3 一致）反汇编 `def add_pair(a, b): x = a + b; y = a * b; return x + y`：

```text
  6           RESUME                   0
  7           LOAD_FAST_BORROW_LOAD_FAST_BORROW 1 (a, b)   # (0 << 4) | 1 = 1
              BINARY_OP                0 (+)
              STORE_FAST               2 (x)
  8           LOAD_FAST_BORROW_LOAD_FAST_BORROW 1 (a, b)
              BINARY_OP                5 (*)
              STORE_FAST               3 (y)
  9           LOAD_FAST_BORROW_LOAD_FAST_BORROW 35 (x, y)  # (2 << 4) | 3 = 35
              BINARY_OP                0 (+)
              RETURN_VALUE
```

按 `calc/05.py` 算例，120 条指令（240 B）中融合 24 对可把指令数压至 96 条、体积压至 192 B（-20.0%），同时省去大量引用计数写操作。

**四、冷块后置与迭代式栈深计算**

`push_cold_blocks_to_end()` 将仅由异常处理器进入的冷块移至字节码尾部（必要时补 `JUMP_NO_INTERRUPT`），保持热路径在 CPU I-Cache 中紧密连续[[12]](https://github.com/python/cpython/blob/v3.15.3/Python/flowgraph.c)。`calculate_stackdepth()` 则采用堆上显式栈迭代（早年递归版曾在编译 30 万行大文件时引发 `cpython#75296` Windows C 栈溢出）精确求出运行期最大求值栈深 `co_stacksize`。

### 3.3 `Python/assemble.c`：16 位 Wordcode、`EXTENDED_ARG` 定点迭代与元数据装配

Python 3.6 起字节码统一为固定 2 B `_Py_CODEUNIT`（1 B `opcode` + 1 B `oparg`），3.11+ 为 PEP 659 特化指令附带固定数量的 2 B 内联 `CACHE` 槽（详见 [PY-06](./06-ceval-frames-bytecode.md) 与 [PY-07](./07-adaptive-specializer-jit.md)）。参数超过 255 时，`Python/assemble.c` 通过最多 3 条 `EXTENDED_ARG` 前缀按 8 位向高位拼接[[13]](https://github.com/python/cpython/blob/v3.15.3/Python/assemble.c)：

```c
// Python/assemble.c (CPython 3.15.3)
static int
instr_size(instruction *instr)
{
    int opcode = instr->i_opcode;
    int oparg = instr->i_oparg;
    assert(!IS_PSEUDO_INSTR(opcode));
    assert(OPCODE_HAS_ARG(opcode) || oparg == 0);
    int extended_args = (0xFFFFFF < oparg) + (0xFFFF < oparg) + (0xFF < oparg);
    int caches = _PyOpcode_Caches[opcode];
    return extended_args + 1 + caches;   // 单位: 2 B _Py_CODEUNIT
}
```

按 `calc/05.py` 列出不含 `CACHE` 时的四档宽度：

| `oparg` 数值区间 | `EXTENDED_ARG` 前缀数 | `_Py_CODEUNIT` 数 | 字节数 |
|---|---|---|---|
| `0x00` .. `0xFF`（$`\le 255`$） | 0 | 1 | 2 B |
| `0x100` .. `0xFFFF`（$`\le 65,535`$） | 1 | 2 | 4 B |
| `0x10000` .. `0xFFFFFF`（$`\le 16,777,215`$） | 2 | 3 | 6 B |
| `0x1000000` .. `0xFFFFFFFF` | 3 | 4 | 8 B |

由于跳转距离跨 255 会增加一条 2 B `EXTENDED_ARG`、进而推长外层跨距可能引发连锁扩位，`resolve_jump_offsets()` 用单调递增的 `do { ... } while (extended_arg_recompile)` 定点循环反复重算所有指令偏移，因单指令前缀至多增长 3 次而必然在极少轮次收敛[[13]](https://github.com/python/cpython/blob/v3.15.3/Python/assemble.c)。随后 `assemble_emit()` 写出经 `const_cache` 去重的 `co_code`、PEP 657 紧凑位置表 `co_linetable` 与零开销异常表 `co_exceptiontable`，封装成只读 `PyCodeObject`[[13]](https://github.com/python/cpython/blob/v3.15.3/Python/assemble.c)。

---

## 第 4 章 · `.pyc` 十六字节头部、PEP 552 确定性校验与 `marshal` v6 序列化

### 4.1 `PYC_MAGIC_NUMBER = 3666` 与十六字节 `.pyc` 头部解剖

CPython 将编译产物缓存为 `__pycache__/<mod>.cpython-315.pyc`：前 16 B 为固定头部，其后为 `marshal` 序列化的顶层 `PyCodeObject`[[15]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_magic_number.h)[[16]](https://github.com/python/cpython/blob/v3.15.3/Lib/importlib/_bootstrap_external.py)。

![十六字节 pyc 头加 marshal v6 封装代码对象](assets/05-peg-parser-ast-compiler/fig-06.svg)

头部四个 32 位小端无符号字分工清晰：

- **字节 `[0:4]`（魔数 `MAGIC_NUMBER`）**：16 位小端 `PYC_MAGIC_NUMBER` + `\r\n`（嵌入 CRLF 以便文本传输破坏换行时即刻暴露）。自 Python 3.11 起 `3.n` 起始魔数为 $`2900 + 50n`$，不兼容变更递增 1（3.14.7 为 3627，CPython 3.15.3 为 3666，十六进制 `52 0e 0d 0a`，3.16 将始于 3700）[[15]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_magic_number.h)。`_classify_pyc()` 首检魔数，不符时重编或无源码报错。
- **字节 `[4:8]`（PEP 552 `bit_field`）**：Python 3.3–3.6 的 `.pyc` 头仅 12 B；2017 年 Benjamin Peterson 在 PEP 552（Python 3.7 落地）中插入该 4 B 标志位支持可复现构建[[18]](https://peps.python.org/pep-0552/)：`0` 表示默认 `TIMESTAMP`，`0b01` 表示 `UNCHECKED_HASH`，`0b11` 表示 `CHECKED_HASH`，其余高位非零均拒载。
- **字节 `[8:16]`（双模式校验区）**：`TIMESTAMP` 模式下存 32 位整秒 `mtime`（截断纳秒）+ 32 位文件大小；`HASH` 模式下存 64 位小端 SipHash-1-3 源码摘要（由 `Python/import.c` 的 `_imp_source_hash_impl()` 调 `Python/pyhash.c` `_Py_KeyedHash()` 以魔数作固定密钥计算）[[16]](https://github.com/python/cpython/blob/v3.15.3/Lib/importlib/_bootstrap_external.py)[[18]](https://peps.python.org/pep-0552/)。

```python
# Lib/importlib/_bootstrap_external.py (CPython 3.15.3)
def _code_to_timestamp_pyc(code, mtime=0, source_size=0):
    data = bytearray(MAGIC_NUMBER)
    data.extend(_pack_uint32(0))            # bit_field = 0 -> TIMESTAMP
    data.extend(_pack_uint32(mtime))        # 32 位整秒（截断亚秒）
    data.extend(_pack_uint32(source_size))  # 32 位源码字节数
    data.extend(marshal.dumps(code))
    return data

def _code_to_hash_pyc(code, source_hash, checked=True):
    data = bytearray(MAGIC_NUMBER)
    flags = 0b1 | checked << 1              # 0b11 (CHECKED) / 0b01 (UNCHECKED)
    data.extend(_pack_uint32(flags))
    assert len(source_hash) == 8            # 64-bit SipHash-1-3
    data.extend(source_hash)
    data.extend(marshal.dumps(code))
    return data
```

### 4.2 `Python/marshal.c` v0 → v6 演进：对象去重、新类型与栈深上限

`marshal` 专为 CPython 内部高速序列化代码对象设计，不承诺跨版本格式兼容，亦无面向恶意输入的防线[[14]](https://github.com/python/cpython/blob/v3.15.3/Python/marshal.c)[[23]](https://docs.python.org/3/library/marshal.html)：

| `marshal` 版本 | 引入版本 | 核心变化 | 工程收益 |
|---|---|---|---|
| Version 0–2 | 1.x – 2.5 | 二进制浮点 `'g'`、驻留串 `'t'`、集合 `'<'`/`'>'` | 替代文本浮点，提速解码 |
| Version 3 | Python 3.4 | `FLAG_REF`（`0x80`）与 `TYPE_REF`（`'r'` + 4 B 索引） | 支持共享重复对象与循环容器，消除冗余拷贝 |
| Version 4 | Python 3.4 | `TYPE_SHORT_ASCII`（`'z'`/`'Z'`）与 `TYPE_SMALL_TUPLE`（`')'`） | 短于 256 的 ASCII 串与元组改 1 B 长度，单串省 3 B |
| Version 5 | Python 3.14 | 新增 `TYPE_SLICE`（`':'`） | 支持常量切片入 `co_consts` |
| Version 6 | Python 3.15 | 新增 `TYPE_FROZENDICT`（`'}'`），`Py_MARSHAL_VERSION = 6` | 原生支持 PEP 814 `frozendict` 常量序列化[[14]](https://github.com/python/cpython/blob/v3.15.3/Python/marshal.c) |

按 `calc/05.py` 复算 32 B ASCII 标识符在模块内重复 50 次的字节消耗：Version 0 无共享需 1,850 B，Version 4 短 ASCII 无共享需 1,700 B；开启 `FLAG_REF` + `TYPE_REF` 后首次写出 34 B、其余 49 次各写 5 B，总计仅 279 B（较短 ASCII 省 83.6%，较 v0 省 84.9%）。

安全与防爆栈方面，Python 3.13 新增 `allow_code` 参数可在非代码场景拒收 `TYPE_CODE`[[23]](https://docs.python.org/3/library/marshal.html)；`Python/marshal.c` 的 `r_object()` 则按平台默认线程栈尺寸分设递归上限[[14]](https://github.com/python/cpython/blob/v3.15.3/Python/marshal.c)：

```c
// Python/marshal.c (CPython 3.15.3)
#if defined(MS_WINDOWS)
#  define MAX_MARSHAL_STACK_DEPTH 1000   // bpo-33720: 防 Windows PGO 击穿 2 MB 栈
#elif defined(__wasm__)
#  define MAX_MARSHAL_STACK_DEPTH 1500
#elif defined(__APPLE__) && defined(TARGET_OS_IPHONE) && TARGET_OS_IPHONE
#  define MAX_MARSHAL_STACK_DEPTH 1500
#else
#  define MAX_MARSHAL_STACK_DEPTH 2000   // Linux / macOS 等 POSIX 平台
#endif
```

### 4.3 四种字节码缓存模式定量对照与运行期行为

基于 `calc/05.py` 对 600 模块（14.65 MiB 源码 / 11.72 MiB `.pyc`）加 40 份亚秒级改写规则文件的定量对照如下[[16]](https://github.com/python/cpython/blob/v3.15.3/Lib/importlib/_bootstrap_external.py)[[18]](https://peps.python.org/pep-0552/)[[24]](https://docs.python.org/3/library/compileall.html)：

![四种字节码缓存策略在启动速度与新鲜度上的取舍](assets/05-peg-parser-ast-compiler/fig-07.svg)

常见参数误区在于 `--check-hash-based-pycs`（`default`/`always`/`never`）仅对 `bit_field` 第 0 位为 1 的哈希 `.pyc` 生效[[18]](https://peps.python.org/pep-0552/)[[24]](https://docs.python.org/3/library/compileall.html)。若目录中仍是默认 `TIMESTAMP` `.pyc`（`bit_field == 0`），传入 `--check-hash-based-pycs=always` 不会触发任何内容哈希校验，仍按整秒 `mtime` 判有效；唯有先用 `compileall --invalidation-mode checked-hash`（或构建期设 `SOURCE_DATE_EPOCH`）生成哈希 `.pyc` 方能生效。

### 4.4 编译与缓存选型决策树及跨语言参照

![按部署形态与源码可信度选择编译和缓存路径](assets/05-peg-parser-ast-compiler/fig-08.svg)

四条落地准则：

1. **不可信外部输入 → OS 进程隔离 + 禁直调 `marshal`/`ast`**：普通结构化数据改走 `json.loads()`；确需解析外部 Python 片段时切入带 `RLIMIT_AS`/`RLIMIT_CPU` 的独立子进程[[23]](https://docs.python.org/3/library/marshal.html)[[30]](https://github.com/python/cpython/issues/83340)。
2. **源码存在亚秒级热改写或变异测试 → `-B` 或 `checked-hash`**：绕开 32 位整秒 `mtime` 截断导致的陈旧缓存命中[[28]](https://github.com/python/cpython/issues/75953)。
3. **可复现构建或只读容器冷启动 → 构建期 `compileall --invalidation-mode`**：完全不可变镜像用 `unchecked-hash` 省去全部 `stat()` 与读盘；需保留线上临时改源码排查能力则用 `checked-hash`，仅多付约 6.5% 哈希耗时。
4. **常规静态发布 → 保留默认 `TIMESTAMP` + 预编译**：享近 10 倍冷启动加速，跨次版本升级前清空旧 `__pycache__`。

横向对照 [Go 源码长卷](https://zyaochen.github.io/go-source-scroll/)：Go 的 `cmd/compile` 在构建期一次性 AOT 编译为原生机器码，运行期零 `.pyc` 校验与魔数漂移风险，但放弃了运行期 `eval`/`exec` 与单一源码跨平台热加载；CPython 将编译拆为"轻量前端落盘 wordcode + 运行期 PEP 659 特化与 Tier 2 JIT"（见 [PY-07](./07-adaptive-specializer-jit.md)），用选择性 Packrat、CFG 优化与 PEP 552 把动态语言启动代价压至可控边界。

---

## 第 5 章 · 典型故障与公开事故：PEG 指数回溯、`.pyc` 缓存错乱与 `marshal` 栈溢出

### 5.1 【公开事故】CPython PEG 解析器模式匹配漏标 `(memo)` 触发指数回溯致 24 GB OOM（2022 年 6 月）

- **时间与组织**：2022 年 6 月 10 日上报于 `python/cpython#93671`，同日由 CPython 核心开发者 Pablo Galindo Salgado 提交 PR `#93680` 修复并回移至 Python 3.10 与 3.11[[25]](https://github.com/python/cpython/issues/93671)[[26]](https://github.com/python/cpython/pull/93680)。
- **现象**：开发者在 Python 3.10.5 编写深层嵌套结构化模式匹配（`match`/`case`）函数，尚未进入执行、仅在编译导入阶段即在数秒内吞掉约 24 GB 内存并遭 Linux OOM Killer 终止。Linux `perf` 热点直指 `_PyPegen_expect_token`（7.30%）、`__do_page_fault`（6.28%）、`closed_pattern_rule`（4.64%）与 `_PyArena_Malloc`（4.09%）。

![漏标 memo 触发指数回溯在 28 层吞尽内存](assets/05-peg-parser-ast-compiler/fig-09.svg)

- **根因**：Python 3.10 新增 PEP 634 模式匹配时，`Grammar/python.gram` 中的 `closed_pattern` 与 `star_pattern` 遗漏 `(memo)` 标记。深层嵌套序列/映射/类模式（如 `case [[[[...]]]]:`）在外层备选分支失败回退后反复重入内层规则，访问路径呈 $`2^d`$ 指数扩张；叠加 `PyArena` 只进不出，每次失败尝试分配的废弃 AST 节点不断堆积，按 `calc/05.py` 算得仅 28 层即达约 25.00 GiB。
- **修复**：PR `#93680` 仅对 `closed_pattern` 与 `star_pattern` 两行补加 `(memo)`，并在 `Lib/test/test_patma.py` 加入 100 层嵌套回归测试 `test_parser_deeply_nested_patterns()`，将 100 层访问压回 200 步以内。

### 5.2 【公开事故】Fedora `rpmlint` 误读 Python 3.7 PEP 552 头部与同秒 `mtime` 陈旧字节码（2017–2018 年）

- **时间与组织**：2017 年 10 月 12 日提交的 `python/cpython#75953`（原 BPO-31772）[[28]](https://github.com/python/cpython/issues/75953) 与 2018 年 3 月 1 日 Fedora 维护者 Miro Hrončok 上报的 Red Hat Bugzilla `#1550562`[[27]](https://bugzilla.redhat.com/show_bug.cgi?id=1550562)。
- **现象**：Fedora Rawhide 接入 `python37-3.7.0-0.12.b2` 时，`rpmlint` 对全部 Python 3.7 `.pyc` 刷屏报错 `python-bytecode-inconsistent-mtime`，统一读出时间戳 `1970-01-01T00:00:00`；而在高频代码生成与变异测试中，`cpython#75953` 复现了同秒内等长改写 `.py` 后 `import`/`reload` 静默执行陈旧 `.pyc` 的故障。
- **根因与修复**：PEP 552 将 `.pyc` 头部由 12 B 扩至 16 B，在 `[4:8]` 插入全零 `bit_field` 并把 `mtime` 后移至 `[8:12]`，旧版 `rpmlint` 沿用旧偏移误把 `0` 解成 1970 年纪元零点；同时 `TIMESTAMP` 模式舍弃亚秒精度只存 32 位整秒，同秒同字节覆写无法触发重编。Fedora 升级 `rpmlint` 按魔数区分头部长度，CPython 则引导高频改写与可复现构建改走 PEP 552 `checked-hash` 或 `-B`。

### 5.3 【公开事故】Windows PGO 构建下 `marshal.loads()` 在 2000 层上限前击穿 C 栈崩溃（2018 年 5–7 月）

- **时间与组织**：2018 年 5 月 31 日 Victor Stinner 上报于 `python/cpython#77901`（原 BPO-33720），经 PR `#8071` 等在 Python 3.7/3.8 修复，缺陷号至今刻在 `Python/marshal.c` 注释中[[14]](https://github.com/python/cpython/blob/v3.15.3/Python/marshal.c)[[29]](https://github.com/python/cpython/issues/77901)。
- **现象**：Windows 10 官方 PGO 优化构建的 Python 3.7b5 运行 `test_marshal`（`test_loads_recursion`）时未抛出 `ValueError`，而是直接触发原生 C 栈溢出硬崩溃。
- **根因与修复**：原全平台统一的 `MAX_MARSHAL_STACK_DEPTH = 2000` 在 Windows 2,000,000 B 保留线程栈下每帧仅有 1,000 B 预算；MSVC PGO 将 `r_object()` 中协议 0/1 浮点/复数的 256 B 局部缓冲合并抬升进热帧，单帧略超 1,050 B 便在约 1,904 层提前撞穿硬件栈。修复将浮点/复数解码拆出独立函数，并把 Windows 上限永久减半至 1,000（预算翻倍至 2,000 B/帧；Wasm/iOS 为 1,500，其余 POSIX 维持 2,000）。

### 5.4 【示意】600 模块微服务与亚秒级动态规则引擎的编译缓存选型算例

以下为按机制构造的示意场景，数字为算例（全部由 `calc/05.py` 复算产出），不对应任何真实公司。

某容器化风控决策服务冷启动需导入 600 个业务模块（均 25 KiB 源码、共 14.65 MiB；均 20 KiB `.pyc`、共 11.72 MiB），另有后台同步器每 200 ms 按定长模板覆写 40 份 4,096 B 规则文件（每秒 5 写）并 `importlib.reload()`。按全量编译 2.5 ms/模块、`stat()`+`marshal.loads()` 0.25 ms/模块、600 次 `stat()` 共 10.0 ms、SipHash-1-3 吞吐 1,500 MiB/s 复算四种形态：

| 运行形态（`calc/05.py`） | 600 模块冷启动耗时 | 相对 `-B` 加速 | 规则目录同秒覆写陈旧率 | 工程权衡 |
|---|---|---|---|---|
| 形态 A：全进程 `-B`（禁 `.pyc`） | 1,500.0 ms | 1.00x | 0.0% | 规则绝对新鲜，但每次扩容多烧 1.5 s 编译 CPU 与 `PyArena` 峰值内存 |
| 形态 B：默认 `TIMESTAMP` `.pyc` | 150.0 ms | 10.00x | 80.0%（5 写中 4 次同秒碰撞） | 静态业务极快，但定长规则热更新频现静默跑旧逻辑 |
| 形态 C：全量 `CHECKED_HASH`（PEP 552） | 159.77 ms（哈希占 9.77 ms） | 9.39x | 0.0% | 仅比时间戳慢 6.51%，兼得镜像可复现与逐字节新鲜度 |
| 形态 D：静态代码 `UNCHECKED_HASH` + 规则目录直编免缓存 | 140.0 ms（省 10.0 ms `stat()`） | 10.71x | 0.0% | 分层最优解：只读代码零校验极速启动，热变规则跳过 `__pycache__` |

算例表明，14.65 MiB 源码的 SipHash-1-3 校验仅耗 9.77 ms（占总加载 6.1%）；对"静态代码 + 高频规则"混合服务，构建期将静态代码预编译为哈希模式、热变规则走内存 `compile()` 直编或禁写 `.pyc`，可同时守住冷启动速度与规则新鲜度。

---

## 第 6 章 · Runbook：编译管线诊断、`.pyc` 缓存治理与不可信源码防线

- [ ] **构建期显式预编译并锁定 PEP 552 模式**：在镜像构建阶段执行 `python3.15 -m compileall -q --invalidation-mode=checked-hash /app`（只读不可变镜像可用 `unchecked-hash`）[[24]](https://docs.python.org/3/library/compileall.html)；要求退出码 0，消除冷启动前端编译并保障构建可复现。
- [ ] **升级 Python 次版本前清扫残留 `__pycache__`**：执行 `find /app -name '__pycache__' -type d` 并核对 `.pyc` 前 4 字节是否等于 `python3.15 -c "import importlib.util; print(importlib.util.MAGIC_NUMBER.hex())"`（3.15.3 为 `520e0d0a`，魔数 3666）[[15]](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_magic_number.h)；旧版本产物全部清空重建。
- [ ] **排查"改源码仍跑旧逻辑"先拆 16 B `.pyc` 头**：执行 `python3.15 -c "import struct,sys; d=open(sys.argv[1],'rb').read(16); print(struct.unpack('<H2sIII',d))"` 查第 3 项 `bit_field`[[16]](https://github.com/python/cpython/blob/v3.15.3/Lib/importlib/_bootstrap_external.py)；若 `bit_field == 0` 且处于亚秒级改写目录，改走 `-B`、内存 `compile()` 或 `checked-hash`，勿误信 `--check-hash-based-pycs=always` 能修时间戳 `.pyc`。
- [ ] **为 `UNCHECKED_HASH` 镜像预留临时热调试开关**：使用 `unchecked-hash`（`bit_field == 1`）的容器在挂载覆写 `.py` 排障时，启动命令追加 `python3.15 --check-hash-based-pycs=always` 或删除对应 `.pyc`[[18]](https://peps.python.org/pep-0552/)，防止改动被忽略。
- [ ] **CI 门禁把 PEP 765 等编译期 `SyntaxWarning` 升级为硬错误**：执行 `python3.15 -W error::SyntaxWarning -m compileall -q /app`[[10]](https://github.com/python/cpython/blob/v3.15.3/Python/ast_preprocess.c)[[20]](https://peps.python.org/pep-0765/)；捕获 `finally` 中 `return`/`break`/`continue` 或无效转义即阻断合并。
- [ ] **审计不可信输入的 `ast.literal_eval()` 与 `marshal.loads()`**：全局检索 `marshal.loads`/`load`、`ast.literal_eval` 与 `ast.parse`；外部数据解析改走 `json.loads()`，确需解析外部 Python 语法时迁入独立子进程并设 `RLIMIT_AS`（256 MiB）与 `RLIMIT_CPU`（2 s）[[23]](https://docs.python.org/3/library/marshal.html)[[30]](https://github.com/python/cpython/issues/83340)。
- [ ] **对自动生成的超大源码设嵌套深度与编译内存基线**：单文件超 50,000 行或嵌套超 20 层时，在 CI 用 `/usr/bin/time -l`（Linux 用 `-v`）测 `python3.15 -m py_compile` 耗时与峰值 RSS[[25]](https://github.com/python/cpython/issues/93671)；超 2 s 或 512 MiB 即改为外置 JSON/二进制资源表。
- [ ] **小栈线程（如 Alpine musl）执行动态编译前先扩栈**：musl 非主线程默认 C 栈仅约 128 KiB（远低于 glibc 8 MiB 与 Windows 2 MiB）[[29]](https://github.com/python/cpython/issues/77901)；工作线程需 `compile()`/`ast.parse()` 时在启动期设 `threading.stack_size(2 * 1024 * 1024)`，防早于深度检查段错误。
- [ ] **核验 `-O` / `-OO` 对 `assert` 与 `__doc__` 的裁剪副作用**：上线前核对启动参数与 `PYTHONOPTIMIZE`；确认无业务依赖 `assert` 做入参校验（`-O` 会整条删除）或依赖 `__doc__` 反射（`-OO` 会清空）后再开启[[10]](https://github.com/python/cpython/blob/v3.15.3/Python/ast_preprocess.c)。
- [ ] **用 `symtable` 与 `dis` 核查热点函数作用域与超指令融合**：执行 `python3.15 -m dis <file.py>` 检查热循环是否命中 `LOAD_FAST_BORROW_LOAD_FAST_BORROW` 而非 `LOAD_GLOBAL`/`LOAD_FAST_CHECK`[[12]](https://github.com/python/cpython/blob/v3.15.3/Python/flowgraph.c)；局部变量超 64 个或核心变量槽位 `>= 16` 时拆小函数即可恢复跨块初始化分析与超指令融合。
- [ ] **核查常量折叠熔断边界消除热循环重复构造**：检查 `fn.__code__.co_consts`，确认预期折叠常量未超 `MAX_INT_SIZE`（128 位）、`MAX_STR_SIZE`（4,096 字符）或 `MAX_COLLECTION_SIZE`（256 项）[[12]](https://github.com/python/cpython/blob/v3.15.3/Python/flowgraph.c)；超限大常量提升为模块级只读变量。
- [ ] **兼容历史内部 `marshal` 载荷时显式关闭 `allow_code`**：仅在完全受控的内部非代码数据路径中调用 `marshal.loads(buf, allow_code=False)`（3.13+）阻止意外载荷携带 `PyCodeObject`[[23]](https://docs.python.org/3/library/marshal.html)，并规划迁至 `json`/`msgpack`/`protobuf`。

---

## 延伸阅读

- **本书相邻篇目**：
  - [PY-04｜对象与容器｜dict、set 与 frozendict：紧凑哈希、键共享与插入保序](./04-dict-set-frozendict.md) — 详解 Python 3.15 PEP 814 `frozendict`（`marshal` v6 `TYPE_FROZENDICT` 对应对象）与 SipHash-1-3 基础。
  - [PY-06｜编译与虚拟机｜字节码虚拟机、零开销栈帧与异常表](./06-ceval-frames-bytecode.md) — 承接本篇产出的 `PyCodeObject`，拆解 `co_code`、`co_exceptiontable` 与 `_PyInterpreterFrame` 执行内核。
  - [PY-07｜编译与虚拟机｜PEP 659 自适应特化、Tier 2 微操作与 Copy-and-Patch JIT](./07-adaptive-specializer-jit.md) — 追踪 `assemble.c` 预留的 `CACHE` 槽如何在运行期自我重写为特化指令并晋升机器码。
  - [PY-08｜编译与虚拟机｜函数对象、闭包 Cell、绑定方法与 Vectorcall 协议](./08-functions-closures-vectorcall.md) — 深入 `symtable.c` 判定的 `CELL`/`FREE` 变量在运行期如何实例化为 `PyCellObject`。
  - [PY-12｜语言机制与异步｜元类构造协议、ABC 虚拟子类与 PEP 649 延迟注解](./12-metaclasses-abc-annotations.md) — 拆解 `AnnotationBlock` 与 `__annotate__` 延迟求值生命周期。
  - [PY-19｜生态、扩展与诊断｜import 系统、模块锁死锁、冻结模块与 PEP 810 延迟导入](./19-import-system-lazy-imports.md) — 追踪 `.pyc` 加载器调度链路与 `lazy` 软关键字运行期语义。
- **兄弟系列在线对照**：
  - [Go 源码长卷](https://zyaochen.github.io/go-source-scroll/) — 对照 AOT 静态编译管线与 CPython 动态字节码编译管线的架构取舍。
  - [SRE-Runtime](https://zyaochen.github.io/sre-runtime/) — 从容器冷启动、镜像体积与进程隔离视角审视运行时编译与缓存治理。

## 参考文献

[1] CPython Core Developers. CPython 3.15.3 `InternalDocs/parser.md`: Guide to the parser (2026) [https://github.com/python/cpython/blob/v3.15.3/InternalDocs/parser.md](https://github.com/python/cpython/blob/v3.15.3/InternalDocs/parser.md)

[2] CPython Core Developers. CPython 3.15.3 `InternalDocs/compiler.md`: Compiler design (2026) [https://github.com/python/cpython/blob/v3.15.3/InternalDocs/compiler.md](https://github.com/python/cpython/blob/v3.15.3/InternalDocs/compiler.md)

[3] CPython Core Developers. CPython 3.15.3 `Grammar/python.gram` (2026) [https://github.com/python/cpython/blob/v3.15.3/Grammar/python.gram](https://github.com/python/cpython/blob/v3.15.3/Grammar/python.gram)

[4] CPython Core Developers. CPython 3.15.3 `Parser/pegen.h` (2026) [https://github.com/python/cpython/blob/v3.15.3/Parser/pegen.h](https://github.com/python/cpython/blob/v3.15.3/Parser/pegen.h)

[5] CPython Core Developers. CPython 3.15.3 `Parser/pegen.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Parser/pegen.c](https://github.com/python/cpython/blob/v3.15.3/Parser/pegen.c)

[6] CPython Core Developers. CPython 3.15.3 `Parser/parser.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Parser/parser.c](https://github.com/python/cpython/blob/v3.15.3/Parser/parser.c)

[7] CPython Core Developers. CPython 3.15.3 `Python/pyarena.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Python/pyarena.c](https://github.com/python/cpython/blob/v3.15.3/Python/pyarena.c)

[8] CPython Core Developers. CPython 3.15.3 `Include/internal/pycore_symtable.h` (2026) [https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_symtable.h](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_symtable.h)

[9] CPython Core Developers. CPython 3.15.3 `Python/symtable.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Python/symtable.c](https://github.com/python/cpython/blob/v3.15.3/Python/symtable.c)

[10] CPython Core Developers. CPython 3.15.3 `Python/ast_preprocess.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Python/ast_preprocess.c](https://github.com/python/cpython/blob/v3.15.3/Python/ast_preprocess.c)

[11] CPython Core Developers. CPython 3.15.3 `Python/compile.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Python/compile.c](https://github.com/python/cpython/blob/v3.15.3/Python/compile.c)

[12] CPython Core Developers. CPython 3.15.3 `Python/flowgraph.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Python/flowgraph.c](https://github.com/python/cpython/blob/v3.15.3/Python/flowgraph.c)

[13] CPython Core Developers. CPython 3.15.3 `Python/assemble.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Python/assemble.c](https://github.com/python/cpython/blob/v3.15.3/Python/assemble.c)

[14] CPython Core Developers. CPython 3.15.3 `Python/marshal.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Python/marshal.c](https://github.com/python/cpython/blob/v3.15.3/Python/marshal.c)

[15] CPython Core Developers. CPython 3.15.3 `Include/internal/pycore_magic_number.h` (2026) [https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_magic_number.h](https://github.com/python/cpython/blob/v3.15.3/Include/internal/pycore_magic_number.h)

[16] CPython Core Developers. CPython 3.15.3 `Lib/importlib/_bootstrap_external.py` (2026) [https://github.com/python/cpython/blob/v3.15.3/Lib/importlib/_bootstrap_external.py](https://github.com/python/cpython/blob/v3.15.3/Lib/importlib/_bootstrap_external.py)

[17] Guido van Rossum, Pablo Galindo Salgado, Lysandros Nikolaou. PEP 617 – New PEG parser for CPython (2020) [https://peps.python.org/pep-0617/](https://peps.python.org/pep-0617/)

[18] Benjamin Peterson. PEP 552 – Deterministic pycs (2017) [https://peps.python.org/pep-0552/](https://peps.python.org/pep-0552/)

[19] Carl Meyer. PEP 709 – Inlined comprehensions (2023) [https://peps.python.org/pep-0709/](https://peps.python.org/pep-0709/)

[20] Irit Katriel, Alyssa Coghlan. PEP 765 – Disallow return/break/continue that exit a finally block (2024) [https://peps.python.org/pep-0765/](https://peps.python.org/pep-0765/)

[21] Bryan Ford. Packrat Parsing: Simple, Powerful, Lazy, Linear Time (ICFP 2002) [https://bford.info/pub/lang/packrat-icfp02/](https://bford.info/pub/lang/packrat-icfp02/)

[22] Sérgio Medeiros, Fabio Mascarenhas, Roberto Ierusalimschy. Left Recursion in Parsing Expression Grammars (2012–2014) [https://arxiv.org/abs/1207.0443](https://arxiv.org/abs/1207.0443)

[23] Python Documentation. `marshal` — Internal Python object serialization (2026) [https://docs.python.org/3/library/marshal.html](https://docs.python.org/3/library/marshal.html)

[24] Python Documentation. `compileall` — Byte-compile Python libraries (2026) [https://docs.python.org/3/library/compileall.html](https://docs.python.org/3/library/compileall.html)

[25] CPython Contributors. Issue #93671: Python 3.10.5 Pattern Matching Excessive Memory Consumption (2022) [https://github.com/python/cpython/issues/93671](https://github.com/python/cpython/issues/93671)

[26] Pablo Galindo Salgado (CPython). PR #93680: Avoid exponential backtracking in deeply nested sequence patterns in match statements (2022) [https://github.com/python/cpython/pull/93680](https://github.com/python/cpython/pull/93680)

[27] Miro Hrončok (Fedora / Red Hat Bugzilla). Bug #1550562: `python-bytecode-inconsistent-mtime` gives bogus result with Python 3.7 bytecode (2018) [https://bugzilla.redhat.com/show_bug.cgi?id=1550562](https://bugzilla.redhat.com/show_bug.cgi?id=1550562)

[28] CPython Contributors. Issue #75953 (BPO-31772): SourceLoader uses stale bytecode in case of equal mtime seconds (2017) [https://github.com/python/cpython/issues/75953](https://github.com/python/cpython/issues/75953)

[29] Victor Stinner, Steve Dower, Serhiy Storchaka (CPython). Issue #77901 (BPO-33720): `test_marshal` crash in Python 3.7b5 on Windows 10 (2018) [https://github.com/python/cpython/issues/77901](https://github.com/python/cpython/issues/77901)

[30] Raymond Hettinger (CPython). Issue #83340 (BPO-39159): Ideas for making `ast.literal_eval()` usable (2019) [https://github.com/python/cpython/issues/83340](https://github.com/python/cpython/issues/83340)

---

上一篇：[PY-04｜对象与容器｜dict、set 与 frozendict：紧凑哈希、键共享与插入保序](./04-dict-set-frozendict.md) · [目录](./README.md) · 下一篇：[PY-06｜编译与虚拟机｜字节码虚拟机、零开销栈帧与异常表](./06-ceval-frames-bytecode.md)
