# PY-12｜语言机制与异步｜元类构造协议、ABC 虚拟子类与 PEP 649 延迟注解

> **一句话**：CPython 3.15 把类创建、接口契约与类型注解三条运行期元编程链路收拢为清晰的分层协议——用 `__build_class__` 与 PEP 487 把约 90% 的类定制迁出重型元类，用 `_abc` 弱引用缓存与全局失效计数刻画 `ABCMeta` 的性能与内存边界，并以 PEP 649 / PEP 749 的编译期 `__annotate__` 延迟求值正式替代 PEP 563 字符串化路线。
>
> 🎯 **这篇文档解决什么问题**：逐行拆解 `Python/bltinmodule.c` 与 `Objects/typeobject.c` 中的六步类构造管线、元类偏序冲突与 `__classcell__` / `__classdictcell__` 闭包注入；剖开 `Modules/_abc.c` 中 `_abc_data` 弱引用集合、`abc_invalidation_counter` 全局失效机制与 `O(N^2)` 负缓存雪崩的字节模型；讲清 `Python/codegen.c` 如何编译 `__annotate__` 与 `Lib/annotationlib.py` 如何借 `_StringifierDict` 重放 `ForwardRef`；并给出可复算算例、三起公开事故复盘与 12 条上线检查项。
>
> 使用方式：适合编写 ORM 与数据校验框架、排查动态建类服务内存膨胀、治理 `ABCMeta` 热点 `isinstance` 退化，以及将元类与注解反射迁至 Python 3.14 / 3.15 的工程师。文中源码锚定 CPython 3.15.3，公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

- **结论 1（类创建由 `__build_class__` 与 `type_new_impl` 严格分步编排）**：`class` 语句编译为 `LOAD_BUILD_CLASS` 调用 `Python/bltinmodule.c` 的 `builtin___build_class__()`[[1]](https://github.com/python/cpython/blob/v3.15.3/Python/bltinmodule.c)[[6]](https://github.com/python/cpython/blob/v3.15.3/Python/codegen.c)，依次执行 `update_bases()`（PEP 560 `__mro_entries__`）[[14]](https://peps.python.org/pep-0560/)、`_PyType_CalculateMetaclass()` 求解、`meta.__prepare__()`（PEP 3115）[[11]](https://peps.python.org/pep-3115/)、类体求值、调用 `meta(name, bases, ns, **mkw)` 与 `__classcell__` 终检。进入 `Objects/typeobject.c` 的 `type_new_impl()` 后，`__set_name__` 恒早于 `__init_subclass__`，二者均早于自定义元类 `__init__`[[2]](https://github.com/python/cpython/blob/v3.15.3/Objects/typeobject.c)[[13]](https://peps.python.org/pep-0487/)。
- **结论 2（PEP 487 与 PEP 560 消除约 90% 的元类冲突）**：`_PyType_CalculateMetaclass()` 要求获胜元类是所有基类元类的非严格子类，互不派生的元类组合即抛出 `TypeError: metaclass conflict`[[2]](https://github.com/python/cpython/blob/v3.15.3/Objects/typeobject.c)。使用 `__init_subclass__`、`__set_name__`[[13]](https://peps.python.org/pep-0487/) 与 `__class_getitem__` / `__mro_entries__`[[14]](https://peps.python.org/pep-0560/) 可让基类保持纯 `type`，既免除多继承冲突，又保留 `Objects/abstract.c` 中 `PyType_CheckExact` 的 C 级 `isinstance` 快路径[[5]](https://github.com/python/cpython/blob/v3.15.3/Objects/abstract.c)。
- **结论 3（`ABCMeta` 的全局失效计数与递归负缓存存在平方级内存陷阱）**：`Modules/_abc.c` 维护解释器级单枚 `uint64_t abc_invalidation_counter`，任意 ABC 调用 `.register()` 均使全进程全部 ABC 负缓存失效[[3]](https://github.com/python/cpython/blob/v3.15.3/Modules/_abc.c)[[19]](https://docs.python.org/3/library/abc.html)。`_abc_subclasscheck` 未命中时递归扫描 `cls.__subclasses__()` 并为每个子 ABC 写入 184 B 负缓存项（80 B `PyWeakReference` + 72 B `PyCFunctionObject` + 32 B 均摊槽位），双分支交叉检查 7,000 类即生成 2,450.7 万条弱引用、耗费 4.20 GiB，与 `pydantic#11605` 实测破 4 GB 吻合[[24]](https://github.com/python/cpython/issues/92810)[[26]](https://github.com/pydantic/pydantic/issues/11605)。
- **结论 4（PEP 649 / PEP 749 以编译期 `__annotate__` 替代 PEP 563）**：PEP 563 字符串化注解因丢弃局部闭包于 2021 年 4 月险些击穿 Pydantic 与 FastAPI 生态，迫使 Python 指导委员会紧急撤销其在 3.10 默认启用[[15]](https://peps.python.org/pep-0563/)[[22]](https://mail.python.org/archives/list/python-dev@python.org/thread/CLVXXPQ2T2LQ5MP2Y53VVQFCXYWQJHKZ/)[[23]](https://github.com/pydantic/pydantic/issues/2678)。Python 3.14 落地的 PEP 649/749（3.15.3 默认）将注解编译为独立 `__annotate__(format)` 闭包，在 12,000 单元 10% 反射算例中，导入期较急切求值快 41.7 倍（3.60 ms 对比 150.00 ms），反射期较 PEP 563 `eval()` 快 14.0 倍（15.00 ms 对比 210.00 ms）[[6]](https://github.com/python/cpython/blob/v3.15.3/Python/codegen.c)[[16]](https://peps.python.org/pep-0649/)[[17]](https://peps.python.org/pep-0749/)。
- **结论 5（元类直读 `namespace["__annotations__"]` 在 3.14+ 已失效）**：CPython 3.14+ 将类注解藏入 `__annotate_func__` 与 `__annotations_cache__` 以阻断实例穿透[[2]](https://github.com/python/cpython/blob/v3.15.3/Objects/typeobject.c)[[30]](https://github.com/python/cpython/issues/132261)。元类直读命名空间 `__annotations__` 或裸调 `getattr(cls, "__annotations__")` 易引发 `KeyError` / `NameError`（见 SQLAlchemy `cpython#133778` 与 `sqlalchemy#12952`），需统一改走 `annotationlib.get_annotate_from_class_namespace()` 与 `annotationlib.get_annotations()`[[7]](https://github.com/python/cpython/blob/v3.15.3/Lib/annotationlib.py)[[28]](https://github.com/python/cpython/issues/133778)[[29]](https://github.com/sqlalchemy/sqlalchemy/issues/12952)。

本篇沿全书四维展开：结构维度拆解 `type_new_ctx`、64 B `_abc_data` 与 184 B 负缓存项、168 B `PyFunctionObject` 与类字典隐藏键；时序维度追踪 `__build_class__` 六步握手、`ABCMeta.__subclasscheck__` 六级状态机及 `_StringifierDict` 虚拟重放；成本维度量化 `O(N^2)` 弱引用膨胀、全局失效风暴与三代注解耗时；演进维度串联 PEP 3115/3119 至 PEP 487/560 与 PEP 563/649/749，并以三起公开事故与多租户算例收口到 12 条 Runbook。

![类构造与注解协议从隐式元类走向按需延迟求值](assets/12-metaclasses-abc-annotations/fig-01.svg)

| 章节 | 回答的线上问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | `class` 语句底层经历哪几步，为何现元类冲突或 `__classcell__` 报错 | `builtin___build_class__`、`_PyType_CalculateMetaclass`、`type_new_impl`、PEP 487 | `dis.dis`、`inspect.getmro` |
| 第 2 章 | 为何挂上 `ABCMeta` 后 `isinstance` 变慢数十倍，动态建类还会 OOM | `PyType_CheckExact` 快路径、`_abc_data`、`abc_invalidation_counter`、`_add_to_weak_set` | `abc._dump_registry()`、`abc.get_cache_token()`、`memray` |
| 第 3 章 | PEP 649 如何做到零导入开销且免 `eval()`，元类怎样安全读注解 | `AnnotationBlock`、`__annotate_func__`、`__conditional_annotations__`、`_StringifierDict` | `annotationlib.get_annotations()`、`dis.dis` |
| 第 4 章 | 元类、PEP 487、ABC 与三代注解的量化成本与选型边界是什么 | 12,000 单元冷启动/反射算例、负缓存平方表与分流决策树 | `calc/12.py`、`timeit`、`tracemalloc` |
| 第 5 章 | 真实主流框架在 ABC、PEP 563 与 PEP 649 上踩过哪些生产级大坑 | Pydantic `#92810`/`#11605`、PEP 563 3.10 回滚、SQLAlchemy `#133778`/`#12952` | `memray`、`python3.15 -W error` |
| 第 6 章 | 上线前与排障时如何用量化门槛守住元编程性能与 3.14+/3.15 兼容 | 12 条覆盖元类收敛、ABC 缓存监控、全局失效审计与延迟注解迁移的检查项 | `abc.get_cache_token()`、CI 静态扫描 |

---

## 第 1 章 · 元类构造协议：`__build_class__`、偏序求解与 PEP 487

### 1.1 `class` 语句编译：从 `LOAD_BUILD_CLASS` 到隐藏闭包单元

在 Python 语义中，`class` 属于运行期可执行复合语句。查看 CPython 3.15.3 `Python/codegen.c` 的 `codegen_class_body()`（第 1591–1690 行）[[6]](https://github.com/python/cpython/blob/v3.15.3/Python/codegen.c)，编译器把类定义翻译为等价的运行期调用：

```python
<name> = __build_class__(<class_body_func>, <name>, *<bases>, **<keywords>)
```

编译器为类体单独开启 `COMPILE_SCOPE_CLASS` 作用域并编译零参代码对象 `<class_body_func>`。除用户属性与方法外，`codegen_class_body()` 在类体首尾自动注入四类内部元数据与闭包单元[[6]](https://github.com/python/cpython/blob/v3.15.3/Python/codegen.c)：

1. **身份与静态属性元信息**：写入 `__module__`、`__qualname__`、`__firstlineno__` 及类体末尾的 `__static_attributes__` 元组（供实例内联值表 `Py_TPFLAGS_INLINE_VALUES` 优化，见 [PY-01](./01-pyobject-type-descriptor.md)）。
2. **`__class__` 闭包单元（`__classcell__`）**：任一方法调用无参 `super()` 或访问 `__class__` 时，符号表置位 `ste_needs_class_closure`。类体结束前发射 `LOAD_CLOSURE __class__`，既写入类命名空间的 `__classcell__` 键，又作为类体函数返回值交给 `__build_class__` 核验[[1]](https://github.com/python/cpython/blob/v3.15.3/Python/bltinmodule.c)[[6]](https://github.com/python/cpython/blob/v3.15.3/Python/codegen.c)。
3. **`__classdict__` 闭包单元（`__classdictcell__`）**：Python 3.14+ 配合 PEP 649 与 PEP 695 新增。若类体延迟注解或类型参数引用了类作用域局部符号，类体开头执行 `LOAD_LOCALS` 与 `STORE_DEREF __classdict__`，末尾写入 `__classdictcell__`，由 `type_new_set_classdictcell()`（`Objects/typeobject.c:4802`）回填最终 `tp_dict` 并删除临时键[[2]](https://github.com/python/cpython/blob/v3.15.3/Objects/typeobject.c)。
4. **`__conditional_annotations__` 集合单元**：存在 `if`/`try` 条件分支内的注解赋值时，类体入口创建空 `set` 存入 cellvar，分支执行时记录序号，供延迟 `__annotate__` 过滤未执行分支[[6]](https://github.com/python/cpython/blob/v3.15.3/Python/codegen.c)。

### 1.2 六步构造协议：`builtin___build_class__()` 与 `type_new_impl()` 源码拆解

进入 `Python/bltinmodule.c`（第 102–247 行）的 `builtin___build_class__()` 与 `Objects/typeobject.c`（第 5035–5203 行）的 `type_new_impl()`，一个类型对象的诞生严格历经六步[[1]](https://github.com/python/cpython/blob/v3.15.3/Python/bltinmodule.c)[[2]](https://github.com/python/cpython/blob/v3.15.3/Objects/typeobject.c)：

![class 语句经六步协议把字节码变成类型对象](assets/12-metaclasses-abc-annotations/fig-02.svg)

1. **基类预处理（PEP 560 `update_bases()`）**：遍历显式基类；对非 `type` 且含 `__mro_entries__` 的对象（如 `Generic[T]`）展开为真实基类元组，并在类体执行后写入 `ns["__orig_bases__"]`[[1]](https://github.com/python/cpython/blob/v3.15.3/Python/bltinmodule.c)[[14]](https://peps.python.org/pep-0560/)。直接调用 `type(name, bases, ns)` 绕过 `__build_class__`，若基类含 `__mro_entries__`，`type_new_get_bases()`（第 5105 行）直接抛出 `TypeError` 并提示改用 `types.new_class()`[[2]](https://github.com/python/cpython/blob/v3.15.3/Objects/typeobject.c)。
2. **最派生元类求解（`_PyType_CalculateMetaclass()`）**：从 `mkw` 弹出 `metaclass`；未显式指定时，无基类取 `PyType_Type`，有基类取 `Py_TYPE(bases[0])`。只要候选元类是类对象，即调用 `_PyType_CalculateMetaclass(meta, bases)` 求解所有基类元类中的唯一最派生获胜者 `winner`[[1]](https://github.com/python/cpython/blob/v3.15.3/Python/bltinmodule.c)[[2]](https://github.com/python/cpython/blob/v3.15.3/Objects/typeobject.c)。若 `metaclass` 为普通可调用函数，则跳过偏序计算直接调用。
3. **命名空间准备（PEP 3115 `__prepare__`）**：查找并调用 `winner.__prepare__(name, bases, **mkw)`。默认 `type_prepare()`（`Objects/typeobject.c:7228`）返回新建 `PyDict_New()`；自定义元类可返回任意满足 `PyMapping_Check(ns)` 的映射（如 `enum.EnumType` 返回 `_EnumDict` 拦截重复成员名）[[1]](https://github.com/python/cpython/blob/v3.15.3/Python/bltinmodule.c)[[11]](https://peps.python.org/pep-3115/)。
4. **类体求值（`_PyEval_Vector()`）**：以 `ns` 作为局部命名空间执行 `<class_body_func>`，接住返回值 `cell`（`__classcell__` 或 `None`）[[1]](https://github.com/python/cpython/blob/v3.15.3/Python/bltinmodule.c)。
5. **元类调用与类型装配（`meta(name, bases, ns, **mkw)`）**：进入 `type_call()` → `type_new()` → `type_new_impl()` → `type.__init__`。CPython 3.15.3 的 `type_new()`（第 5166 行）已同时支持 `dict` 与 PEP 814 `frozendict`；无 GIL 构建下 `type_new_copy_dict()`（第 4931 行）会将 `str` 子类键规范化为精确 `str` 拷贝，避免槽位更新查表时重入用户 `__eq__`[[2]](https://github.com/python/cpython/blob/v3.15.3/Objects/typeobject.c)。`type_new_impl()` 按固定次序完成五步：

```c
// Objects/typeobject.c:5035-5072 (CPython 3.15.3)
static PyObject*
type_new_impl(type_new_ctx *ctx)
{
    PyTypeObject *type = type_new_init(ctx);         // 1. 分配 PyHeapTypeObject、拷贝 dict、处理 __slots__
    if (type_new_set_attrs(ctx, type) < 0)           // 2. 包装 __new__/__init_subclass__/__class_getitem__，填 __classcell__/__classdictcell__
        goto error;
    if (type_ready_publish(type, 1) < 0)             // 3. 计算 C3 MRO、填充 tp_* 槽位、挂入基类 tp_subclasses
        goto error;
    if (type_new_set_names(type) < 0)                // 4. 遍历 tp_dict 浅拷贝，触发描述符 __set_name__(type, key)
        goto error;
    if (type_new_init_subclass(type, ctx->kwds) < 0) // 5. 调用 super(type, type).__init_subclass__(**kwds)
        goto error;
    return (PyObject *)type;
}
```

6. **`__classcell__` 终检**：`meta(...)` 返回后，`builtin___build_class__()`（第 215–235 行）核对 `PyCell_GetRef(cell) == cls`[[1]](https://github.com/python/cpython/blob/v3.15.3/Python/bltinmodule.c)。若元类 `__new__` 过滤掉了 `ns["__classcell__"]`，即抛出 `RuntimeError: __class__ not set defining ... Was __classcell__ propagated to type.__new__?`；若元类返回了替换后的其他类型，则抛出 `TypeError`。

`type_new_impl()` 中有三处精细规则影响框架设计[[2]](https://github.com/python/cpython/blob/v3.15.3/Objects/typeobject.c)：
- **隐式装饰**：`type_new_set_attrs()`（第 4851–4862 行）自动把普通函数形式的 `__new__` 包装为 `staticmethod`，把 `__init_subclass__` 与 `__class_getitem__` 包装为 `classmethod`。
- **钩子先后次序**：`type_new_set_names()`（第 12587 行）先拷贝 `tp_dict` 逐项触发 `__set_name__`（允许回调修改类字典而不破坏遍历），完成后 `type_new_init_subclass()`（第 12633 行）再通过 `super(type, type)` 调用父类 `__init_subclass__(**kwds)`，二者均先于元类 `__init__` 执行。
- **关键字透传终点**：`object.__init_subclass__` 注册为 `METH_CLASS | METH_NOARGS`（第 8746 行），类头自定义关键字参数需由协作父类在 `__init_subclass__` 或元类 `__new__` 中消费剥离，否则在 `object` 处抛出 `TypeError`。

```python
class LeakyMeta(type):
    def __new__(mcls, name, bases, ns):
        # 反例：过滤全部双下划线键会丢弃 __classcell__、__classdictcell__ 与 __annotate_func__
        clean = {k: v for k, v in ns.items() if not k.startswith("__")}
        return super().__new__(mcls, name, bases, clean)

class SafeMeta(type):
    def __new__(mcls, name, bases, ns, **kwds):
        return super().__new__(mcls, name, bases, ns, **kwds)
```

### 1.3 元类偏序冲突与 `type.__call__` 实例化短路边界

多继承元类冲突源自 `Objects/typeobject.c:4179-4212` 的 `_PyType_CalculateMetaclass()`[[2]](https://github.com/python/cpython/blob/v3.15.3/Objects/typeobject.c)：

```c
// Objects/typeobject.c:4179-4212 (CPython 3.15.3)
PyTypeObject *
_PyType_CalculateMetaclass(PyTypeObject *metatype, PyObject *bases)
{
    Py_ssize_t nbases = PyTuple_GET_SIZE(bases);
    PyTypeObject *winner = metatype;
    for (Py_ssize_t i = 0; i < nbases; i++) {
        PyTypeObject *tmptype = Py_TYPE(PyTuple_GET_ITEM(bases, i));
        if (PyType_IsSubtype(winner, tmptype))
            continue;
        if (PyType_IsSubtype(tmptype, winner)) {
            winner = tmptype;
            continue;
        }
        PyErr_SetString(PyExc_TypeError,
                        "metaclass conflict: the metaclass of a derived class "
                        "must be a (non-strict) subclass of the metaclasses of all its bases");
        return NULL;
    }
    return winner;
}
```

![多继承元类冲突需收敛到唯一共同派生元类](assets/12-metaclasses-abc-annotations/fig-03.svg)

合法获胜元类 $`M^*`$ 需对全部基类元类 $`M_i`$ 满足 `issubclass(M*, Mi)`。若业务类同时继承两个互不派生的元类基类（如 `ABCMeta` 与某 ORM 的 `DeclarativeMeta`），偏序链断裂并立即报错；即使手工编写桥接元类 `class CombinedMeta(MetaA, MetaB): pass`，引入 $`m`$ 个独立元类框架时的潜在组合数仍以 $`2^m - m - 1`$ 扩张。

实例创建阶段（`cls(*args, **kwds)`）的 `type_call()`（第 2531–2594 行）同样有两条边界[[2]](https://github.com/python/cpython/blob/v3.15.3/Objects/typeobject.c)[[18]](https://docs.python.org/3/reference/datamodel.html)：第一，`type_vectorcall()`（第 5207 行）仅为精确 `PyType_Type` 的单参数 `type(x)` 提供零装箱快路径；第二，`type_call()` 在 `tp_new` 返回后检查 `if (!PyObject_TypeCheck(obj, type)) return obj;`，凡 `__new__` 返回非当前类（或其子类）实例时直接短路跳过 `__init__`。覆写元类 `__call__` 会令所有派生类的实例化退出 C 快路径转入 Python 帧分发。

### 1.4 什么时候用 PEP 487，什么时候确实需要元类

PEP 487[[13]](https://peps.python.org/pep-0487/) 与 PEP 560[[14]](https://peps.python.org/pep-0560/) 落地后，约 90% 的传统元类均可替换为无冲突机制：

| 常见框架需求 | 传统元类做法 | 现代无元类替代方案 | 收益与边界 |
|---|---|---|---|
| 自动将所有子类登记到插件/路由表 | `Meta.__init__` 收集 `cls` | 基类实现 `__init_subclass__(cls, **kw)` | 保持纯 `type` 元类，零多继承冲突 |
| ORM 字段或校验器感知属性名 | `Meta.__new__` 扫描 `namespace` | 描述符实现 `__set_name__(self, owner, name)` | `type_new_impl` 自动绑定，零继承传染 |
| 泛型参数下标 `Model[int]` | `GenericMeta.__getitem__` | `__class_getitem__` + `__mro_entries__`（PEP 560） | `typing` 与自定义类零冲突 |
| 类创建后批量生成方法 | `Meta.__new__` 改写 `cls` | 类装饰器（如 `@dataclasses.dataclass`） | 显式可见、无隐式元类扩散 |
| 拦截类体赋值顺序或重复键 | `Meta.__prepare__` 返回自定义 mapping | 仅元类可实现（如 `enum.EnumType`） | 无法用 `__init_subclass__` 替代 |
| 定制类对象本身的运算符或类型判定 | 元类定义 `__instancecheck__` / `__getattr__` | 仅元类可实现（特殊方法查类型的类型） | 如 `ABCMeta`、`EnumType` |

---

## 第 2 章 · ABC 虚拟子类：`_abc` C 引擎、全局计数与负缓存雪崩

### 2.1 `ABCMeta` 的三重职责：抽象阻断、虚拟注册与模式匹配标志

PEP 3119 在 Python 3.0 引入抽象基类[[12]](https://peps.python.org/pep-3119/)。CPython 3.7 起以 C 模块 `Modules/_abc.c` 加速（纯 Python 回退位于 `Lib/_py_abc.py`），并由 `Lib/abc.py` 的 `ABCMeta` 与带 `__slots__ = ()` 的辅助基类 `ABC` 对外暴露[[3]](https://github.com/python/cpython/blob/v3.15.3/Modules/_abc.c)[[4]](https://github.com/python/cpython/blob/v3.15.3/Lib/abc.py)。`ABCMeta.__new__` 调用 `_abc_init(cls)` 完成三件事：

1. **汇总抽象方法并置位 `Py_TPFLAGS_IS_ABSTRACT`**：`compute_abstract_methods()`（`Modules/_abc.c:362-482`）扫描本类及基类的 `__isabstractmethod__` 属性，将未实现方法名写入 `cls.__abstractmethods__ = frozenset(...)`，触发 `type_set_abstractmethods()`（`Objects/typeobject.c:1724`）在持有 `TYPE_LOCK` 与 `types_stop_world()` 期间设置或清除 `Py_TPFLAGS_IS_ABSTRACT`（`1UL << 20`，见 `Include/object.h:540`）并刷新类型缓存[[2]](https://github.com/python/cpython/blob/v3.15.3/Objects/typeobject.c)[[10]](https://github.com/python/cpython/blob/v3.15.3/Include/object.h)。实例化时 `object_new()`（第 7587 行）只需一次按位与测试即阻断抽象类创建；若类装饰器事后动态补齐实现，需显式调用 `abc.update_abstractmethods(cls)` 刷新标志位[[4]](https://github.com/python/cpython/blob/v3.15.3/Lib/abc.py)。
2. **挂接 64 B `_abc_data` 状态容器**：`_abc_init()` 分配 `_abc._abc_data` 实例挂至 `cls._abc_impl`（LP64 含 16 B `PyGC_Head` 共 64 B：头部 32 B + `_abc_registry`/`_abc_cache`/`_abc_negative_cache` 三个惰性集合指针 24 B + 8 B `_abc_negative_cache_version`）。在 `Py_GIL_DISABLED` 无 GIL 构建下，集合指针读写受 `Py_BEGIN_CRITICAL_SECTION(impl)` 保护，计数器以原子操作读写，模块同时声明 `Py_MOD_GIL_NOT_USED` 与 `Py_MOD_PER_INTERPRETER_GIL_SUPPORTED`（见 [PY-13](./13-gil-free-threading-subinterp.md)）[[3]](https://github.com/python/cpython/blob/v3.15.3/Modules/_abc.c)。
3. **传播 PEP 634 模式匹配标志**：`collections.abc.Sequence` 与 `Mapping` 经 `__abc_tpflags__` 携带 `Py_TPFLAGS_SEQUENCE`（`1 << 5`）或 `Py_TPFLAGS_MAPPING`（`1 << 6`，见 `Include/object.h:490-492`），`_abc_init()` 通过 `_PyType_SetFlags()` 给本类打标，`_abc_register()` 则通过 `_PyType_SetFlagsRecursive()` 递归打标至虚拟注册类及其子类，支撑 `match`/`case` 的 C 级判定[[3]](https://github.com/python/cpython/blob/v3.15.3/Modules/_abc.c)[[10]](https://github.com/python/cpython/blob/v3.15.3/Include/object.h)。

需要辨清虚拟子类的语义边界：`MyABC.register(ThirdParty)` 仅向 `_abc_registry` 写入弱引用，既不修改 `ThirdParty.__mro__`，也不赋予混入方法或 `super()` 分派，更不校验 `@abstractmethod` 是否已实现[[4]](https://github.com/python/cpython/blob/v3.15.3/Lib/abc.py)[[19]](https://docs.python.org/3/library/abc.html)：

```python
from abc import ABC, abstractmethod

class Storage(ABC):
    @abstractmethod
    def read(self) -> bytes: ...
    def read_text(self) -> str:
        return self.read().decode()

class EmptyDriver:
    pass  # 未实现 read()

Storage.register(EmptyDriver)
assert issubclass(EmptyDriver, Storage)     # True
assert Storage not in EmptyDriver.__mro__   # True：MRO 不含 Storage
drv = EmptyDriver()                         # 正常实例化，不触发 Py_TPFLAGS_IS_ABSTRACT
```

### 2.2 为什么 `isinstance(x, MyABC)` 绕开了 C 级快路径

`Objects/abstract.c:2639-2796` 揭示了 `type` 与 `ABCMeta` 在 `isinstance` 上的性能鸿沟[[5]](https://github.com/python/cpython/blob/v3.15.3/Objects/abstract.c)：

```c
// Objects/abstract.c:2639-2699 (CPython 3.15.3, 节选)
static int
object_recursive_isinstance(PyThreadState *tstate, PyObject *inst, PyObject *cls)
{
    if (Py_IS_TYPE(inst, (PyTypeObject *)cls)) return 1;        // 1. 精确类型指针相等
    if (PyType_CheckExact(cls)) return object_isinstance(inst, cls); // 2. 纯 type 快路径：扫 tp_mro
    /* 3. UnionType 与 tuple 展开 ... */
    PyObject *checker = _PyObject_LookupSpecial(cls, &_Py_ID(__instancecheck__));
    if (checker != NULL) {                                      // 4. 自定义元类慢路径
        PyObject *res = PyObject_CallOneArg(checker, inst);
        ...
    }
}
```

普通类命中 `PyType_CheckExact(cls)` 后直接在 C 层扫描 `tp_mro`，零分配、零 Python 栈帧。一旦基类挂上 `ABCMeta`（或其派生元类如 `typing._ProtocolMeta`、旧版 Pydantic `ModelMetaclass`），每次非精确匹配都被迫落入慢路径：查找并调用 Python 包装方法 `ABCMeta.__instancecheck__` → 进入 C 函数 `_abc._abc_instancecheck()`（C 实现 `_abc__abc_instancecheck_impl`，`Modules/_abc.c:622`）→ 取 `_abc_impl` → 在 `_in_weak_set()`（第 190 行）中调用 `PyWeakref_NewRef(obj, NULL)` 探测 `_abc_cache` → 核对全局计数器探测 `_abc_negative_cache` → 未命中时再次回调 Python 层 `__subclasscheck__`[[3]](https://github.com/python/cpython/blob/v3.15.3/Modules/_abc.c)。正因如此，Pandas 在 `ExtensionArray` 与 `ExtensionDtype` 注释中明确拒绝使用 `ABCMeta`，改由方法直接抛出 `AbstractMethodError`。

### 2.3 `_abc_subclasscheck` 六级状态机与全局 `abc_invalidation_counter`

缓存未命中时，`Modules/_abc.c:717-919` 的 `_abc__abc_subclasscheck_impl()` 按序经过六级状态流转[[3]](https://github.com/python/cpython/blob/v3.15.3/Modules/_abc.c)：

![ABCMeta 子类检查经六级状态流转并受全局计数失效](assets/12-metaclasses-abc-annotations/fig-04.svg)

1. **正缓存探测（`_abc_cache`）**：命中返回 `True`；因虚拟注册单调扩张，正缓存无需失效。
2. **负缓存与版本比对（`_abc_negative_cache`）**：对比 `impl->_abc_negative_cache_version` 与解释器全局 `state->abc_invalidation_counter`（即 `abc.get_cache_token()`）[[3]](https://github.com/python/cpython/blob/v3.15.3/Modules/_abc.c)[[19]](https://docs.python.org/3/library/abc.html)。一旦版本号落后，调用 `PySet_Clear()` 整表清空负缓存并同步版本号；否则查询负缓存，命中返回 `False`。
3. **结构钩子（`__subclasshook__`）**：返回 `True`/`False` 分别写入正/负缓存；返回 `NotImplemented` 继续向下。
4. **直系 MRO 检查**：调用 `PyType_IsSubtype(subclass, self)`，命中则写入正缓存并返回 `True`。
5. **虚拟注册表扫描（`subclasscheck_check_registry()`）**：先快查 `subclass` 是否直接位于 `_abc_registry`；未命中则在临界区读取注册表并调用 `PyFrozenSet_New()` 拷贝快照，逐一解引用弱引用递归调用 `PyObject_IsSubclass()`[[3]](https://github.com/python/cpython/blob/v3.15.3/Modules/_abc.c)。
6. **递归遍历直接子类（`self.__subclasses__()`）**：为满足“注册到子 ABC 亦视为父 ABC 子类”的传递律，逐个取出直接子类递归执行 `PyObject_IsSubclass(subclass, scls)`；全部返回 `False` 后才将 `subclass` 写入负缓存并返回 `False`[[3]](https://github.com/python/cpython/blob/v3.15.3/Modules/_abc.c)。

由于 `abc_invalidation_counter` 是全解释器共享的单枚计数器，任何无关 ABC 在运行期调用一次 `.register()` 都会令全进程所有热 ABC 的负缓存及 `functools.singledispatch` 缓存整体失效。按 `calc/12.py` 复算（单 ABC 缓存 $`K = 40`$ 个否定类、含 $`S = 25`$ 个直接子类与 $`R = 5`$ 个虚拟注册类，单次递归探测 1.5 µs）：

| 进程内热 ABC 数量 $`A`$（`calc/12.py`） | 单次无关 `register()` 触发的重建探测总数 | 重建纯 CPU 耗时 | 瞬时 WeakRef 分配抖动 |
|---|---|---|---|
| 50 个 | 60,000 次 | 90.00 ms | 0.351 MiB |
| 200 个 | 240,000 次 | 360.00 ms | 1.404 MiB |
| 500 个 | 600,000 次 | 900.00 ms | 3.510 MiB |
| 1,000 个 | 1,200,000 次 | 1,800.00 ms | 7.019 MiB |

### 2.4 184 B 负缓存项与交叉继承的 $`O(N^2)`$ 内存膨胀模型

查看 `Modules/_abc.c:223-257` 的 `_add_to_weak_set()`，每向负缓存写入一条记录均发生三次分配[[3]](https://github.com/python/cpython/blob/v3.15.3/Modules/_abc.c)：

```c
// Modules/_abc.c:236-256 (CPython 3.15.3)
wr = PyWeakref_NewRef(set, NULL);                       // 无回调弱引用：每个 set 仅分配一次并复用
destroy_cb = PyCFunction_NewEx(&_destroy_def, wr, NULL);// 每次新分配 72 B PyCFunctionObject
ref = PyWeakref_NewRef(obj, destroy_cb);                // 带回调弱引用不可复用：每次新分配 80 B PyWeakReference
int ret = PySet_Add(set, ref);                          // 占用 1 个 setentry（16 B，50% 负载均摊 32 B）
```

在 64 位 LP64 标准构建下（经 64 位 Python 3.14.7 `sys.getsizeof()` 实测并核对 CPython 3.15.3 结构），单条负缓存项的净堆内存消耗为：

$$
B_{\text{entry}} = 80\,\text{B}\;(\text{PyWeakReference}) + 72\,\text{B}\;(\text{PyCFunctionObject}) + 32\,\text{B}\;(\text{setentry 50\% 均摊}) = 184\,\text{B}
$$

![单条 ABC 负缓存项消耗 184 B 并在交叉继承下平方膨胀](assets/12-metaclasses-abc-annotations/fig-05.svg)

在双分支兄弟基类场景中（同属 `ABCMeta` 的 `Base1` 与 `Base2` 各有 $`N/2`$ 个直接子类），交叉执行否定 `isinstance` / `issubclass` 检查时，每次未命中都在第 6 步递归扫描对方全部 $`N/2`$ 个子类并在每个子类中各写一条 184 B 负缓存项，累计条目数呈二次方增长：

$$
E_{\text{neg}}(N) = 2 \cdot \frac{N}{2} \cdot \left(\frac{N}{2} + 1\right) = \frac{N^2}{2} + N
$$

按 `calc/12.py` 复算不同类规模的负缓存净占用：

| 总子类数 $`N`$（双分支各 $`N/2`$） | 负缓存弱引用条目数 $`E_{\text{neg}}(N)`$ | 理论内存占用（MiB） | 理论内存占用（GiB） |
|---|---|---|---|
| 500 类 | 125,500 条 | 22.02 MiB | 0.02 GiB |
| 1,000 类 | 501,000 条 | 87.91 MiB | 0.09 GiB |
| 2,000 类 | 2,002,000 条 | 351.30 MiB | 0.34 GiB |
| 4,000 类 | 8,004,000 条 | 1,404.51 MiB | 1.37 GiB |
| 7,000 类 | 24,507,000 条 | 4,300.39 MiB | 4.20 GiB |
| 10,000 类 | 50,010,000 条 | 8,775.56 MiB | 8.57 GiB |

7,000 类预测值 4.20 GiB 与第 5.1 节 `pydantic#11605` 的 `memray` 破 4 GB 实测高度吻合[[26]](https://github.com/pydantic/pydantic/issues/11605)。需注意版本时间线：`python/cpython#92810` 直到 2026 年 11 月 26 日才经无锁缓存重写 PR 合入 CPython `main` 分支（面向 Python 3.16）[[24]](https://github.com/python/cpython/issues/92810)；在 CPython 3.15.3 及之前全部稳定版本中，上述递归负缓存路径依然有效。

---

## 第 3 章 · PEP 649 / PEP 749 延迟注解：编译期 `__annotate__` 与 `annotationlib`

### 3.1 三代注解演进：急切求值、PEP 563 困局与 PEP 649 破局

Python 类型注解在求值时机上历经三代演化：

1. **急切求值（Python 3.0–3.13 默认）**：定义模块、函数与类时立即求值并构造 `__annotations__`。未在运行期反射的 90% 代码也白付导入 CPU 与泛型对象内存，且无法无引号前向引用。
2. **PEP 563 字符串化（Python 3.7 `from __future__ import annotations`）**[[15]](https://peps.python.org/pep-0563/)：开启 `CO_FUTURE_ANNOTATIONS` 后在编译期将注解反解析为字符串字面量。导入开销极低，但运行时消费者需用 `typing.get_type_hints()` 反复 `compile()` + `eval()`，不仅慢一个数量级，且丢失函数局部作用域闭包[[23]](https://github.com/pydantic/pydantic/issues/2678)：

```python
def build_handler():
    class LocalPayload:
        pass
    def handle(item: LocalPayload) -> list[LocalPayload]:
        return [item]
    return handle
# PEP 563: typing.get_type_hints(build_handler()) -> NameError: 'LocalPayload' is not defined
# PEP 649 (3.14+/3.15.3): __annotate__ 通过 closure cell 捕获 LocalPayload，正常返回真实类型
```

3. **PEP 649 与 PEP 749 延迟求值（Python 3.14 默认，CPython 3.15.3 持续完善）**[[16]](https://peps.python.org/pep-0649/)[[17]](https://peps.python.org/pep-0749/)[[21]](https://docs.python.org/3/whatsnew/3.14.html)：编译器把模块、类与函数的注解编译为独立 `__annotate__(format)` 闭包函数，保留完整词法作用域并把求值推迟到首次读取。Python 3.14 文档已宣布 `from __future__ import annotations` 弃用，但明确承诺在 Python 3.13 结束生命周期（2029 年）之前不会移除[[21]](https://docs.python.org/3/whatsnew/3.14.html)。

### 3.2 `Python/codegen.c` 如何编译 `__annotate__`、探针序言与条件注解

核对 CPython 3.15.3 `Python/codegen.c`（第 711–970 行与 1172–1203 行）[[6]](https://github.com/python/cpython/blob/v3.15.3/Python/codegen.c)，未开启 `CO_FUTURE_ANNOTATIONS` 时，编译器为带注解宿主生成独立的 `COMPILE_SCOPE_ANNOTATIONS` 代码对象：

- **形参改名防遮蔽**：符号表阶段形参名为 `.format`（避免遮蔽注解内同名符号 `format`），组装完 `PyCodeObject` 后由 `codegen_finish_annotations_scope()`（第 774 行）把 `co->co_localsplusnames[0]` 改为 `"format"` 供 `inspect.signature()` 展示[[6]](https://github.com/python/cpython/blob/v3.15.3/Python/codegen.c)。
- **探针守卫序言**：`codegen_emit_annotations_prologue()`（第 712–731 行）在函数开头生成固定比较。以下为 Python 3.14.7 对 `def make_ref(x: MissingType) -> list[MissingType]: ...` 的 `dis.dis(make_ref.__annotate__)` 实测输出（与 CPython 3.15.3 `Python/codegen.c` 完全一致）：

```text
  LOAD_FAST_BORROW         0 (format)
  LOAD_SMALL_INT           2            # Format.VALUE_WITH_FAKE_GLOBALS == 2
  COMPARE_OP             132 (>)
  POP_JUMP_IF_FALSE        3 (to L1)
  NOT_TAKEN
  LOAD_COMMON_CONSTANT     1 (NotImplementedError)
  RAISE_VARARGS            1
L1:
  LOAD_CONST               1 ('x')
  LOAD_GLOBAL              0 (MissingType)
  LOAD_CONST               2 ('return')
  LOAD_GLOBAL              2 (list)
  LOAD_GLOBAL              0 (MissingType)
  BINARY_OP               26 ([])
  BUILD_MAP                2
  RETURN_VALUE
```

编译器原生字节码仅处理 `Format.VALUE`（1）与内部重放用的 `Format.VALUE_WITH_FAKE_GLOBALS`（2）；遇到 `FORWARDREF`（3）或 `STRING`（4）即抛出 `NotImplementedError`，交由 `Lib/annotationlib.py` 接管[[6]](https://github.com/python/cpython/blob/v3.15.3/Python/codegen.c)[[7]](https://github.com/python/cpython/blob/v3.15.3/Lib/annotationlib.py)。
- **条件注解精确回放**：`codegen_annassign()`（第 5723–5736 行）在条件分支内向 `__conditional_annotations__` 集合记录执行过的注解序号，`codegen_deferred_annotations_body()`（第 822–835 行）求值前先以 `CONTAINS_OP` 校验，未执行的分支自动跳过[[6]](https://github.com/python/cpython/blob/v3.15.3/Python/codegen.c)。

### 3.3 隐藏键、专用槽位与三类宿主的描述符缓存协议

为防止普通实例通过属性查找意外“继承”类注解并避免与 `type_getsets` 数据描述符（`Objects/typeobject.c:2487-2488`）冲突，CPython 3.14+ 将类注解迁移至隐藏键 `__annotate_func__` 与 `__annotations_cache__`（见 `python/cpython#132261`）[[2]](https://github.com/python/cpython/blob/v3.15.3/Objects/typeobject.c)[[30]](https://github.com/python/cpython/issues/132261)。

![延迟注解把类与函数元数据藏进隐藏键和专用槽位](assets/12-metaclasses-abc-annotations/fig-07.svg)

对照 CPython 3.15.3 三类宿主的存储协议[[2]](https://github.com/python/cpython/blob/v3.15.3/Objects/typeobject.c)[[8]](https://github.com/python/cpython/blob/v3.15.3/Objects/funcobject.c)[[9]](https://github.com/python/cpython/blob/v3.15.3/Include/cpython/funcobject.h)：

| 宿主类型 | 源码锚点 | 延迟函数位置 | 缓存字典位置 | 写入 `__annotations__` 时的联动 |
|---|---|---|---|---|
| 堆类型（`class`） | `Objects/typeobject.c:2188-2408` | `tp_dict["__annotate_func__"]` | `tp_dict["__annotations_cache__"]`（PEP 563 仍用 `"__annotations__"`） | 弹出 `__annotate_func__` / `__annotate__` 并调 `PyType_Modified` |
| 函数（`def`） | `Include/cpython/funcobject.h:43-44`、`Objects/funcobject.c:559-622` | 槽位 `op->func_annotate`（LP64 168 B，+8 B） | 槽位 `op->func_annotations` | 临界区内原子替换两指针并 `_PyObject_XDecRefDelayed` 释放 |
| 模块（`module`） | `Objects/moduleobject.c:1626-1788` | `md_dict["__annotate__"]` | `md_dict["__annotations__"]` | 覆盖 `md_dict["__annotations__"]` 并弹出 `md_dict["__annotate__"]` |

此外，`Objects/funcobject.c:1654` 与 `1923` 为 `classmethod` 和 `staticmethod` 提供了 `__annotate__` 透明代理；而堆类型在定义刚完成时 `cls.__dict__` 仅含 `__annotate_func__`、不含 `__annotations__`，首次访问 `cls.__annotations__` 才会调用 `__annotate__(1)` 并写入 `__annotations_cache__`[[2]](https://github.com/python/cpython/blob/v3.15.3/Objects/typeobject.c)[[8]](https://github.com/python/cpython/blob/v3.15.3/Objects/funcobject.c)。

### 3.4 `Lib/annotationlib.py`：`_StringifierDict` 虚拟重放与 `transmogrify()` 就地变形

编译器不保存注解源码文本，却能在 `MissingType` 尚未定义时支持 `Format.FORWARDREF`（3）与 `Format.STRING`（4），核心在 `Lib/annotationlib.py:687-917` 的 `call_annotate_function()`[[7]](https://github.com/python/cpython/blob/v3.15.3/Lib/annotationlib.py)[[20]](https://docs.python.org/3/library/annotationlib.html)：

![PEP 649 用虚拟全局与就地变形把函数重放为前向引用](assets/12-metaclasses-abc-annotations/fig-06.svg)

1. **捕获 `NotImplementedError` 并注入虚拟全局**：`call_annotate_function()` 试调 `annotate(format)` 捕获序言抛出的 `NotImplementedError` 后，构造 `_StringifierDict`。在 `FORWARDREF` 模式下填入 `annotate.__builtins__` 与 `annotate.__globals__` 的合并映射，并由 `_build_closure()` 沿用已绑定闭包 cell、仅把空 cell 包装为 `_Stringifier`；在 `STRING` 模式下传入空字典且全部闭包均包为 `_Stringifier`。随即以 `types.FunctionType(annotate.__code__, fake_globals, closure=closure, ...)` 克隆临时函数并以 `Format.VALUE_WITH_FAKE_GLOBALS`（2）重放[[7]](https://github.com/python/cpython/blob/v3.15.3/Lib/annotationlib.py)。
2. **运算符重载重建 AST**：未定义名称触发 `_StringifierDict.__missing__()` 返回 `_Stringifier` 代理。`_Stringifier` 重载下标、属性访问、调用及全部二元/比较/一元运算符，在运行字节码的同时自动拼接 `ast.AST` 树，`STRING` 模式据此调用 `ast.unparse()` 近似还原源码[[7]](https://github.com/python/cpython/blob/v3.15.3/Lib/annotationlib.py)。
3. **共享 13 个 `_SLOTS` 实现零拷贝 `transmogrify()`**：因 `ForwardRef.__eq__` 需返回布尔值而重放期 `_Stringifier.__eq__` 需构造 `ast.Compare`，二者在 `Lib/annotationlib.py:37-51` 共享完全相同的 13 个 `__slots__`（`_SLOTS`）；重放结束后 `transmogrify()` 逐个执行 `obj.__class__ = ForwardRef`，在内存中就地零拷贝变形[[7]](https://github.com/python/cpython/blob/v3.15.3/Lib/annotationlib.py)。
4. **`ForwardRef.evaluate()` 与 PEP 810 协同**：求值顺序为闭包 `__cell__` → `type_params`/`nonlocal`/`extra_names` → `locals`（含 `vars(owner)`）→ `globals` → `builtins`。CPython 3.15.3 在 `Lib/annotationlib.py:203-213` 新增对 PEP 810 `types.LazyImportType` 的识别：`VALUE` 模式调用 `.resolve()` 实体化，`FORWARDREF` 模式在解析失败时回退原 `ForwardRef`（见 [PY-19](./19-import-system-lazy-imports.md)）[[7]](https://github.com/python/cpython/blob/v3.15.3/Lib/annotationlib.py)。

---

## 第 4 章 · 量化成本模型与工程选型决策

### 4.1 三代注解方案的启动、反射与内存算例

在典型在线服务中，需要运行时注解反射的路由、校验模型与 ORM 仅占全部带注解定义的 5%–15%。在 `calc/12.py` 中以 10,000 个函数 + 2,000 个类（共 12,000 单元、平均 5 条注解即 60,000 条表达式、10% 运行时反射）为基准（急切/延迟单表达式求值 2.5 µs、PEP 563 导入装填 0.25 µs 与运行时 `compile()+eval()` 35.0 µs、PEP 649 定义绑定 0.30 µs/单元、5 键字典 184 B、`PyFunctionObject` 168 B）复算三代方案：

| 注解策略（`calc/12.py`，12,000 单元，10% 反射） | 导入/定义耗时 | 10% 反射耗时 | 启动总耗时 | 稳态注解内存 | 核心边界 |
|---|---|---|---|---|---|
| 急切求值（3.6–3.13 无 future） | 150.00 ms | 0.24 ms | 150.24 ms | 3.94 MiB | 未反射的 90% 单元白付导入税与泛型内存；不支持无引号前向引用 |
| PEP 563（`from __future__ import annotations`） | 15.00 ms | 210.00 ms | 225.00 ms | 2.11 MiB | 运行时 `eval()` 慢 14.0 倍且丢失局部闭包；3.14 起正式弃用 |
| PEP 649 / 749（3.14+ / 3.15.3 默认） | 3.60 ms | 15.00 ms | 18.60 ms | 2.39 MiB | 元类不可再直读类字典 `__annotations__`，需迁至 `annotationlib` |

![类定制与注解三代方案在启动、内存与冲突率上的取舍](assets/12-metaclasses-abc-annotations/fig-08.svg)

PEP 649 在三项指标上同时占优：导入期较急切求值快 41.7 倍（150.00 ms → 3.60 ms）；反射期较 PEP 563 快 14.0 倍（210.00 ms → 15.00 ms），启动总耗时较 PEP 563 快 12.1 倍；尽管每函数多出 8 B `func_annotate` 指针，由于 90% 未反射单元不物化注解字典与泛型别名，稳态内存仍较急切求值低 39.3%（节省 1.55 MiB）。

### 4.2 类扩展与类型检查的工程选型决策树

![类扩展与类型检查先判虚拟子类与作用域再选机制](assets/12-metaclasses-abc-annotations/fig-09.svg)

沿决策树落地的四条准则：
1. **默认走 PEP 487（`__init_subclass__` + `__set_name__`）或类装饰器**：覆盖约 90% 的子类登记、字段绑定与校验器生成需求，保持纯 `type` 元类，零冲突且守住 `PyType_CheckExact` 快路径。
2. **仅在需要 `__prepare__` 或重载类对象协议时写最小元类**：透传 `__classcell__` / `__classdictcell__`，读注解改用 `annotationlib.get_annotate_from_class_namespace(ns)` + `call_annotate_function(..., Format.FORWARDREF)` 并兼容 PEP 563 的 `ns.get("__annotations__")`[[7]](https://github.com/python/cpython/blob/v3.15.3/Lib/annotationlib.py)[[21]](https://docs.python.org/3/whatsnew/3.14.html)。
3. **收敛 `ABCMeta` 的使用半径**：仅限固定、小规模且确实需要 `.register()` 的抽象接口；杜绝在海量动态建类的根基类上挂 `ABCMeta`，杜绝稳态期周期调用 `.register()`。静态约束用 `typing.Protocol`（不加 `@runtime_checkable`），阻断基类实例化直接覆写 `__new__` 判断 `if cls is Base`。
4. **跨语言参照**：对照 [Go 源码长卷](https://zyaochen.github.io/go-source-scroll/)，Go 以编译期隐式接口与静态 `itab` 缓存规避了运行期元类冲突和递归子类扫描；CPython 以运行期全对象化换取动态元编程能力，因此需要开发者主动规避 `O(N^2)` 慢路径。

---

## 第 5 章 · 典型故障与公开事故：ABC 负缓存雪崩、PEP 563 回滚与 PEP 649 隐藏键冲突

### 5.1 【公开事故】Pydantic 与 CPython `ABCMeta.__subclasscheck__` 平方级负缓存内存雪崩（2022 年 5 月–2025 年 9 月）

- **时间与组织**：2022 年 5 月 14 日 Pydantic 作者 Samuel Colvin 提报 `python/cpython#92810`[[24]](https://github.com/python/cpython/issues/92810)；2024 年 12 月爆发 `pydantic/pydantic#11100`[[25]](https://github.com/pydantic/pydantic/issues/11100)；2025 年 3 月社区复现 `pydantic/pydantic#11605`[[26]](https://github.com/pydantic/pydantic/issues/11605)；2025 年 9 月维护者 `@Viicos` 合入 PR `#11669`（Pydantic v2.12）收口[[27]](https://github.com/pydantic/pydantic/pull/11669)。
- **线上与复现现象**：
  - 2022 年初，Samuel Colvin 用 `memray` 排查 Pydantic 内存泄漏时观测到 `_abc._abc_subclasscheck` 单独占用 2.8 GB 内存；其 5,000 轮最小复现脚本在 `ABCMeta` 下耗时 14 秒，仅将元类换回普通 `type` 后降至 121 ms（快约 116 倍）[[24]](https://github.com/python/cpython/issues/92810)。
  - 2024 年 12 月，`pydantic#11100` 报告生产服务在约 5,000 次 `create_model()` 动态建类后内存突破 30 GB+ 并崩溃，`memray` 火焰图直指 `lenient_issubclass()` 内的 `issubclass(x, BaseModel)`[[25]](https://github.com/pydantic/pydantic/issues/11100)。
  - 2025 年 3 月，`pydantic#11605` 显示即便 v2.11 增加了属性守卫，交替继承两个 `BaseModel` 子基类的 7,000 个模型做 `isinstance` 仍耗时 45 秒、内存超 4 GB，扩至 10,000 类直接 OOM 击杀[[26]](https://github.com/pydantic/pydantic/issues/11605)。
- **根因与修复**：`BaseModel` 历史元类继承 `ABCMeta`，交叉否定检查跌入 `Modules/_abc.c` 第 6 步递归扫描 `__subclasses__()`，按 184 B/条写入 $`O(N^2)`$ 弱引用负缓存（`calc/12.py` 对 7,000 类预测 4.20 GiB）[[3]](https://github.com/python/cpython/blob/v3.15.3/Modules/_abc.c)。Pydantic v2.12（PR `#11669`）正式放弃 `BaseModel` 虚拟子类 `register()` 支持、改走直接 MRO 判定，使 7,000 类耗时由 45 秒降至约 1 秒、内存由超 4 GB 降至不足 100 MB[[26]](https://github.com/pydantic/pydantic/issues/11605)[[27]](https://github.com/pydantic/pydantic/pull/11669)。CPython 上游至 2026 年 11 月才面向 3.16 `main` 合入无锁缓存修复关闭 `#92810`[[24]](https://github.com/python/cpython/issues/92810)。

### 5.2 【公开事故】PEP 563 默认激活险些击穿 Pydantic / FastAPI 生态引发 Python 3.10 紧急回滚（2021 年 4 月）

- **时间与组织**：2021 年 4 月 15 日 Samuel Colvin 开立 `pydantic/pydantic#2678` 并联合 FastAPI 作者 Sebastián Ramírez 在 `python-dev` 预警[[23]](https://github.com/pydantic/pydantic/issues/2678)；4 月 20 日 Thomas Wouters 代表 Python 指导委员会发布紧急回滚公告[[22]](https://mail.python.org/archives/list/python-dev@python.org/thread/CLVXXPQ2T2LQ5MP2Y53VVQFCXYWQJHKZ/)。
- **事件与根因**：PEP 563 原计划在距 Python 3.10 特性冻结仅约三周时切换为全局默认且不留回退开关[[15]](https://peps.python.org/pep-0563/)[[23]](https://github.com/pydantic/pydantic/issues/2678)。Samuel Colvin 在 `#2678` 汇总了自 Pydantic v0.18.0 以来积压的 22 个故障 Issue，指出依赖 `typing.get_type_hints()` 对字符串执行 `eval()` 既无法访问函数局部模型、闭包与 FastAPI 局部 `Annotated` 依赖，又付出高昂解析与编译性能税[[23]](https://github.com/pydantic/pydantic/issues/2678)。
- **决策与影响**：5 天后 Python 指导委员会一致撤销 PEP 563 在 Python 3.10 的默认启用，承认运行时类型注解为合法一等用例[[22]](https://mail.python.org/archives/list/python-dev@python.org/thread/CLVXXPQ2T2LQ5MP2Y53VVQFCXYWQJHKZ/)，直接推动 PEP 649 与 PEP 749 在 Python 3.14 成为最终方案[[16]](https://peps.python.org/pep-0649/)[[17]](https://peps.python.org/pep-0749/)。

### 5.3 【公开事故】SQLAlchemy 声明式元类撞上 Python 3.14 PEP 649 隐藏命名空间键与缓存错位（2025 年 5 月–10 月）

- **时间与组织**：2025 年 5 月 9 日 SQLAlchemy 作者 Mike Bayer（`zzzeek`）提报 `python/cpython#133778`[[28]](https://github.com/python/cpython/issues/133778)；2025 年 10 月 31 日修复 `sqlalchemy/sqlalchemy#12952`[[29]](https://github.com/sqlalchemy/sqlalchemy/issues/12952)，二者均源于 `python/cpython#132261` 的隐藏键改造[[30]](https://github.com/python/cpython/issues/132261)。
- **现象与根因**：
  - `cpython#133778`（2025-05）：在 Python 3.14.0b1 下对带 `from __future__ import annotations` 的类执行 `A.__annotations__ = {"a": str}` 竟毫无效果，读取仍返回旧值 `{'a': 'int'}`——因 `type_set_annotations()` 误将新字典写入 `__annotations_cache__`，而被 `tp_dict` 中原有 `"__annotations__"` 键遮蔽。CPython 随即修复 `Objects/typeobject.c:2350-2374` 同步覆写并清空缓存[[2]](https://github.com/python/cpython/blob/v3.15.3/Objects/typeobject.c)[[28]](https://github.com/python/cpython/issues/133778)。
  - `sqlalchemy#12952`（2025-10）：用户在 Python 3.14 移除 PEP 563 后，在 `if TYPE_CHECKING:` 下导入关联类并混入 `DeclarativeBase` 与 `MappedAsDataclass`，因 `_ClassScanAbstractConfig` 执行 `getattr(klass, "__annotations__", None)` 触发 `Format.VALUE` 急切求值而报 `NameError`；SQLAlchemy 改为 `util.get_annotations(klass)` 当日修复[[29]](https://github.com/sqlalchemy/sqlalchemy/issues/12952)。

### 5.4 【示意】多租户动态 Schema 网关的 ABC 雪崩与注解启动税对照

以下为按机制构造的示意场景，数字为算例（全部由 `calc/12.py` 复算产出），不对应任何真实公司。

某多租户 API 网关托管 $`N = 4,000`$ 个租户模型类，平分在两个兄弟基类（各 2,000 子类）下，每类含 8 个注解字段（32,000 条注解）；单个 Worker 仅挂载 12% 活跃路由（480 类、3,840 字段）。进程内另有遗留扫描器每 60 秒调用一次 `LegacyABC.register()`。三种形态对照如下：

| 架构形态（`calc/12.py`，4,000 类，12% 活跃） | ABC 负缓存条目 | 负缓存内存 | 每 60 s `register()` 尖峰 | 冷启动注解耗时 |
|---|---|---|---|---|
| 形态 A：`ABCMeta` + 定时 `register()` + 急切注解 | 8,004,000 条 | 1,404.51 MiB（1.37 GiB） | 1,440.0 ms（96 万探测） | 80.00 ms |
| 形态 B：纯 `type` + `__init_subclass__` + PEP 649 | 0 条 | 0.00 MiB | 0.0 ms | 10.80 ms |
| 形态 C：纯 `type` + `__init_subclass__` + PEP 563 `eval()` | 0 条 | 0.00 MiB | 0.0 ms | 142.40 ms |

形态 A 仅 4,000 个动态类即堆出 1.37 GiB 弱引用负缓存，且每分钟被无关 `register()` 打穿引发 1.44 秒抖动；形态 C 虽去掉 `ABCMeta`，但对 3,840 条活跃字段做 PEP 563 `eval()` 反把冷启动推至 142.40 ms；形态 B 以纯 `type` + `__init_subclass__` 配合 PEP 649 延迟求值实现零负缓存、零尖峰，并将冷启动压至 10.80 ms（较形态 A 快 7.41 倍、较形态 C 快 13.19 倍）。

---

## 第 6 章 · Runbook：元类冲突治理、ABC 缓存监控与 PEP 649 迁移检查

- [ ] **清查自定义元类数量与多继承冲突面**：运行 `rg -n "class .*\((type|ABCMeta|.*Meta)\)" src/` 统计非标准库元类；未覆写 `__prepare__` 或类对象特殊协议的元类均重构为 PEP 487 的 `__init_subclass__` + `__set_name__`，将业务元类总数收敛在 2 个以内[[13]](https://peps.python.org/pep-0487/)。
- [ ] **核验元类透传 `__classcell__` 与 `__classdictcell__`**：审计所有元类 `__new__` 对 `namespace` 的拷贝过滤逻辑，并补充含无参 `super()` 与类体延迟注解的单测，确保无 `RuntimeError: __class__ not set` 或类局部符号缺失[[1]](https://github.com/python/cpython/blob/v3.15.3/Python/bltinmodule.c)[[2]](https://github.com/python/cpython/blob/v3.15.3/Objects/typeobject.c)。
- [ ] **拦截海量动态类根基类上的 `ABCMeta`**：启动自检执行 `python3 -c "import abc, app; print([c for c in app.BASE_CLASSES if isinstance(c, abc.ABCMeta)])"`；预期子类超 500 个且不依赖虚拟子类的基类剥离 `ABCMeta`，改用纯 `type` 与 MRO 判定[[24]](https://github.com/python/cpython/issues/92810)[[27]](https://github.com/pydantic/pydantic/pull/11669)。
- [ ] **监控 `abc.get_cache_token()` 稳态漂移**：指标周期上报 `abc.get_cache_token()`[[19]](https://docs.python.org/3/library/abc.html)；冷启动完成后稳态增速目标为 0 次/分钟，超过 1 次/分钟即定位运行期 `.register()` 调用并迁回启动阶段[[3]](https://github.com/python/cpython/blob/v3.15.3/Modules/_abc.c)。
- [ ] **抽检核心 ABC 负缓存规模**：压测环境调用 `MyABC._dump_registry()` 或 `_abc._get_dump(MyABC)`[[4]](https://github.com/python/cpython/blob/v3.15.3/Lib/abc.py)，汇总其与子 ABC 的 `_abc_negative_cache` 条目数；单进程累计超 50,000 条（约 9 MiB 弱引用并拖慢 GC）时改走精确类型判定或免 ABC 实现。
- [ ] **核对类装饰器与 `abc.update_abstractmethods()` 配合**：审计同时使用 `@abstractmethod` 与动态注入方法类装饰器的模型，确认返回前调用 `abc.update_abstractmethods(cls)` 刷新 `Py_TPFLAGS_IS_ABSTRACT`[[2]](https://github.com/python/cpython/blob/v3.15.3/Objects/typeobject.c)[[4]](https://github.com/python/cpython/blob/v3.15.3/Lib/abc.py)。
- [ ] **治理热路径 `@runtime_checkable` `typing.Protocol`**：扫描 QPS 超 1,000 路径上的 `@runtime_checkable` 协议 `isinstance()` 检查，改为精确基类、类型元组或显式分派表，恢复 `Objects/abstract.c` 的 `PyType_CheckExact` 快路径[[5]](https://github.com/python/cpython/blob/v3.15.3/Objects/abstract.c)。
- [ ] **消除元类直读 `namespace["__annotations__"]` 的 3.14+ 断点**：运行 `rg -n '\[.__annotations__.\]|get\(["'\'']__annotations__' src/`，统一迁往 `annotationlib.get_annotate_from_class_namespace(ns)` + `call_annotate_function(..., Format.FORWARDREF)` 并保留 PEP 563 兼容分支[[7]](https://github.com/python/cpython/blob/v3.15.3/Lib/annotationlib.py)[[21]](https://docs.python.org/3/whatsnew/3.14.html)。
- [ ] **替换反射框架中裸读 `cls.__annotations__` 与 `getattr(cls, "__annotations__")`**：禁止直接触发 `Format.VALUE`（遇 `if TYPE_CHECKING:` 前向引用即抛 `NameError`，见 `sqlalchemy#12952`）[[29]](https://github.com/sqlalchemy/sqlalchemy/issues/12952)，统一改用 `annotationlib.get_annotations(obj, format=Format.FORWARDREF)`[[20]](https://docs.python.org/3/library/annotationlib.html)。
- [ ] **清理依赖旧版实例注解穿透的调用点**：在 Python 3.15 测试中扫描对普通实例调用 `inst.__annotations__` 或 `get_annotations(inst)` 的逻辑，显式改为传入 `type(inst)`[[21]](https://docs.python.org/3/whatsnew/3.14.html)[[30]](https://github.com/python/cpython/issues/132261)。
- [ ] **规划 `from __future__ import annotations` 退场**：仅支持 Python 3.14+ 的服务仓库分模块移除 PEP 563 并跑全量反射回归；需兼容 3.13 的公共库在 2029 年前借 `typing_extensions` 平滑过渡[[17]](https://peps.python.org/pep-0749/)[[21]](https://docs.python.org/3/whatsnew/3.14.html)。
- [ ] **在内存剖析门禁中加入 WeakRef 与动态类阈值**：CI 压测执行 `memray run`，要求千次请求循环后动态堆 `type` 净增为 0、`PyWeakReference` 占比低于总堆 2%，拦截热路径动态建类泄漏[[24]](https://github.com/python/cpython/issues/92810)[[25]](https://github.com/pydantic/pydantic/issues/11100)。

---

## 延伸阅读

- **本书相邻篇目**：
  - [PY-01｜对象与容器｜PyObject、PyTypeObject、属性查找与描述符协议](./01-pyobject-type-descriptor.md) — `PyTypeObject` 槽位布局、C3 MRO、`__slots__` 与描述符查找优先级底层细节。
  - [PY-05｜编译与虚拟机｜PEG 解析器、AST、符号表与字节码编译管线](./05-peg-parser-ast-compiler.md) — `Python/symtable.c` 与 `Python/codegen.c` 如何划分作用域与自由变量。
  - [PY-08｜编译与虚拟机｜函数对象、闭包 Cell、绑定方法与 Vectorcall 协议](./08-functions-closures-vectorcall.md) — `PyFunctionObject` 内部字段、`__class__` 魔术闭包单元与无参 `super()`。
  - [PY-11｜语言机制与异步｜ContextVar、HAMT 持久化字典与异常组传播](./11-contextvars-hamt-exceptions.md) — 上一篇语言机制：异步上下文隔离与异常组传播。
  - [PY-13｜并发与并行｜GIL 演化、PEP 703 Free-Threading 与子解释器](./13-gil-free-threading-subinterp.md) — 下一篇并发主线：`_abc.c` 在无 GIL 构建下如何配合临界区与原子计数。
  - [PY-16｜内存与回收｜引用计数、永生对象、弱引用与析构陷阱](./16-refcount-immortal-weakref.md) — `Objects/weakrefobject.c` 回调链表与带回调弱引用不可复用的内存代价。
  - [PY-19｜生态、扩展与诊断｜import 系统、模块锁死锁、冻结模块与 PEP 810 延迟导入](./19-import-system-lazy-imports.md) — PEP 810 `LazyImportType` 如何与 `annotationlib.ForwardRef.evaluate()` 协同。
- **兄弟系列在线对照**：
  - [SRE-Runtime](https://zyaochen.github.io/sre-runtime/) — 线上 Python 进程内存治理、RSS 增长排查与容器 OOM 止损视角。
  - [Go 源码长卷](https://zyaochen.github.io/go-source-scroll/) — 对照编译期隐式接口满足、`itab` 缓存与静态反射的工程取舍。

## 参考文献

[1] CPython Core Developers. CPython 3.15.3 `Python/bltinmodule.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Python/bltinmodule.c](https://github.com/python/cpython/blob/v3.15.3/Python/bltinmodule.c)

[2] CPython Core Developers. CPython 3.15.3 `Objects/typeobject.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Objects/typeobject.c](https://github.com/python/cpython/blob/v3.15.3/Objects/typeobject.c)

[3] CPython Core Developers. CPython 3.15.3 `Modules/_abc.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Modules/_abc.c](https://github.com/python/cpython/blob/v3.15.3/Modules/_abc.c)

[4] CPython Core Developers. CPython 3.15.3 `Lib/abc.py` (2026) [https://github.com/python/cpython/blob/v3.15.3/Lib/abc.py](https://github.com/python/cpython/blob/v3.15.3/Lib/abc.py)

[5] CPython Core Developers. CPython 3.15.3 `Objects/abstract.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Objects/abstract.c](https://github.com/python/cpython/blob/v3.15.3/Objects/abstract.c)

[6] CPython Core Developers. CPython 3.15.3 `Python/codegen.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Python/codegen.c](https://github.com/python/cpython/blob/v3.15.3/Python/codegen.c)

[7] CPython Core Developers. CPython 3.15.3 `Lib/annotationlib.py` (2026) [https://github.com/python/cpython/blob/v3.15.3/Lib/annotationlib.py](https://github.com/python/cpython/blob/v3.15.3/Lib/annotationlib.py)

[8] CPython Core Developers. CPython 3.15.3 `Objects/funcobject.c` (2026) [https://github.com/python/cpython/blob/v3.15.3/Objects/funcobject.c](https://github.com/python/cpython/blob/v3.15.3/Objects/funcobject.c)

[9] CPython Core Developers. CPython 3.15.3 `Include/cpython/funcobject.h` (2026) [https://github.com/python/cpython/blob/v3.15.3/Include/cpython/funcobject.h](https://github.com/python/cpython/blob/v3.15.3/Include/cpython/funcobject.h)

[10] CPython Core Developers. CPython 3.15.3 `Include/object.h` (2026) [https://github.com/python/cpython/blob/v3.15.3/Include/object.h](https://github.com/python/cpython/blob/v3.15.3/Include/object.h)

[11] Talin. PEP 3115 – Metaclasses in Python 3000 (2007) [https://peps.python.org/pep-3115/](https://peps.python.org/pep-3115/)

[12] Guido van Rossum, Talin. PEP 3119 – Introducing Abstract Base Classes (2007) [https://peps.python.org/pep-3119/](https://peps.python.org/pep-3119/)

[13] Martin Teichmann. PEP 487 – Simpler customisation of class creation (2015) [https://peps.python.org/pep-0487/](https://peps.python.org/pep-0487/)

[14] Ivan Levkivskyi. PEP 560 – Core support for typing module and generic types (2017) [https://peps.python.org/pep-0560/](https://peps.python.org/pep-0560/)

[15] Łukasz Langa. PEP 563 – Postponed Evaluation of Annotations (2017) [https://peps.python.org/pep-0563/](https://peps.python.org/pep-0563/)

[16] Larry Hastings. PEP 649 – Deferred Evaluation Of Annotations Using Descriptors (2021) [https://peps.python.org/pep-0649/](https://peps.python.org/pep-0649/)

[17] Jelle Zijlstra. PEP 749 – Implementing PEP 649 (2024) [https://peps.python.org/pep-0749/](https://peps.python.org/pep-0749/)

[18] Python Documentation. Data model — Customizing class creation (2026) [https://docs.python.org/3/reference/datamodel.html](https://docs.python.org/3/reference/datamodel.html)

[19] Python Documentation. `abc` — Abstract Base Classes (2026) [https://docs.python.org/3/library/abc.html](https://docs.python.org/3/library/abc.html)

[20] Python Documentation. `annotationlib` — Functionality for introspecting annotations (2026) [https://docs.python.org/3/library/annotationlib.html](https://docs.python.org/3/library/annotationlib.html)

[21] Python Documentation. What's New In Python 3.14: PEP 649 & PEP 749 (2025) [https://docs.python.org/3/whatsnew/3.14.html](https://docs.python.org/3/whatsnew/3.14.html)

[22] Thomas Wouters (Python Steering Council). PEP 563 and Python 3.10 — python-dev announcement (2021) [https://mail.python.org/archives/list/python-dev@python.org/thread/CLVXXPQ2T2LQ5MP2Y53VVQFCXYWQJHKZ/](https://mail.python.org/archives/list/python-dev@python.org/thread/CLVXXPQ2T2LQ5MP2Y53VVQFCXYWQJHKZ/)

[23] Samuel Colvin (Pydantic). Issue #2678: PEP 563, PEP 649 and pydantic (2021) [https://github.com/pydantic/pydantic/issues/2678](https://github.com/pydantic/pydantic/issues/2678)

[24] Samuel Colvin (CPython). Issue #92810: `_abc._abc_subclasscheck` has very poor performance and a memory leak (2022–2026) [https://github.com/python/cpython/issues/92810](https://github.com/python/cpython/issues/92810)

[25] Pydantic Contributors. Issue #11100: Memory leak with `issubclass(x, BaseModel)` (2024) [https://github.com/pydantic/pydantic/issues/11100](https://github.com/pydantic/pydantic/issues/11100)

[26] Pydantic Contributors. Issue #11605: pydantic using abc which can have memory and performance issues (2025) [https://github.com/pydantic/pydantic/issues/11605](https://github.com/pydantic/pydantic/issues/11605)

[27] Viicos (Pydantic). Pull Request #11669: Warn if registering virtual subclasses on Pydantic models (2025) [https://github.com/pydantic/pydantic/pull/11669](https://github.com/pydantic/pydantic/pull/11669)

[28] Mike Bayer (CPython / SQLAlchemy). Issue #133778: assigning to `__annotations__` has no effect in 3.14.0b1 under `from __future__ import annotations` (2025) [https://github.com/python/cpython/issues/133778](https://github.com/python/cpython/issues/133778)

[29] Mike Bayer (SQLAlchemy). Issue #12952: Runtime error in Python 3.14 with deferred annotations (2025) [https://github.com/sqlalchemy/sqlalchemy/issues/12952](https://github.com/sqlalchemy/sqlalchemy/issues/12952)

[30] David C. Ellis, Jelle Zijlstra (CPython). Issue #132261: `[3.14] annotationlib` — calling `get_annotations` on instances gets an unexpected error (2025) [https://github.com/python/cpython/issues/132261](https://github.com/python/cpython/issues/132261)

---

上一篇：[PY-11｜语言机制与异步｜ContextVar、HAMT 持久化字典与异常组传播](./11-contextvars-hamt-exceptions.md) · [目录](./README.md) · 下一篇：[PY-13｜并发与并行｜GIL 演化、PEP 703 Free-Threading 与子解释器](./13-gil-free-threading-subinterp.md)
