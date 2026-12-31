# Python 源码长卷

一本按「机制 → 源码 → 演进」三步讲清 CPython 从 2.5 到 3.15 的手绘读本。

正文在 [`book/`](book/README.md)，从总览 PY-00 读起。在线阅读：<https://zyaochen.github.io/python-source-scroll/>；本地预览：`pip install -r docs-site/requirements.txt && mkdocs serve`。

所属系列：[语言源码长卷与 nginx](https://zyaochen.github.io/lang.html)（跨书检索与运行时对比实验台）。

## 这本书在做什么

Python 走过三十多年，真正在演化的是 CPython 如何在兼容庞大 C 扩展生态的前提下，把对象布局、紧凑字典、PEG 解析器、零开销栈帧、PEP 659 自适应特化、PEP 703 无 GIL、mimalloc、延迟导入与原生采样剖析一层层落地到 C 源码里。

这本书的目标很朴素：让你写下一行类定义、`dict` 操作、`async/await`、`multiprocessing` 或 `import` 时，知道它在 `Objects/`、`Python/`、`Include/internal/` 里对应哪段 C 代码、是哪个 PEP 改的、为什么改、历史上踩过哪些生产坑。

- **22 篇正文 + 1 篇总览**，六阶段：对象与容器 → 编译与虚拟机 → 语言机制与异步 → 并发与并行 → 内存与回收 → 生态、扩展与诊断
- **199 张手绘 SVG**（每篇 9 张 + 总览 1 张，统一由 [sketch-figure](https://github.com/zyaochen/skills) 引擎在 spec 上确定性生成，禁止 `<foreignObject>` 与外链字体）
- **66 起公开事故**（全部来自 CPython Issue / CVE / GHSA / 一线工程团队公开复盘）与 **6 条单命令探针**（[`probes/`](probes/README.md)：用本机 `python3` 直接观察对象大小、自适应字节码、整数驻留、引用计数、循环 GC 与 `tracemalloc`）
- **658 条一手引用**，全部来自 docs.python.org、peps.python.org、python/cpython 源码与公开工程复盘

它不教「Python 语法怎么写」。它聚焦在：为什么 CPython 在这里耗内存或变慢、标准库与 C 层到底做了什么、跨版本演进替换了什么。

## 它建立在三份公开源码导读之上

- 陈儒《Python 源码剖析》
- Anthony Shaw《CPython Internals》
- [CPython Developer's Guide](https://devguide.python.org/) 与仓库内置 `InternalDocs/`

本书重写了其中机制主线，逐条对齐到 **CPython 3.15.3**（`3c3c05ec04`，2026-12-08 发布）源码、PEP 与官方 What's New；原读本未覆盖的新演进（PEP 659 特化器与 PEP 744 Copy-and-Patch JIT、Tail-Call 解释器、PEP 703 Free-Threading / BRC / QSBR / 临界区、PEP 734 子解释器、3.14 增量 GC 回退与无 GIL GC、LP64 1 MiB pymalloc 与 mimalloc v2.5.2、PEP 649 延迟注解、PEP 810 `lazy import`、PEP 814 `frozendict`、PEP 803 `abi3t`、PEP 669 `sys.monitoring`、Tachyon 采样剖析器与 PEP 768 远程调试等）均按一手源码与公开文档续写。

## 目录结构

| 路径 | 内容 |
|---|---|
| `book/README.md` | PY-00 总览、阅读路线与问题速查 |
| `book/NN-slug.md` | 第 NN 篇正文，文件名编号与标题里的 `PY-NN` 一致 |
| `book/assets/NN-slug/fig-KK.svg` | 配图 SVG（已生成可直接浏览） |
| `figures/NN-slug/KK.json` | 配图 spec：判断句标题、结构要素、数字与来源 |
| `probes/` | 单命令编译器/运行时探针，说明见 [`probes/README.md`](probes/README.md) |
| `book.json` | 篇号前缀、阶段名与门禁阈值 |
| `tools/check_book.py` | 全书门禁：标题格式、引用一一对应、配图标题对账、Runbook 清单、篇幅与禁用词 |
| `tools/build_figures.py` | 从 spec 生成 SVG；`--check` 校验已提交的 SVG 是否与 spec 一致 |
| `mkdocs.yml`、`docs-site/` | 在线阅读站配置、构建钩子与锁定依赖 |

## 本地校验

```bash
python3 -m unittest discover -s tools     # check_book 单测
python3 -m unittest discover -s docs-site # MkDocs 构建钩子单测
python3 tools/check_book.py --all         # 全部 Markdown 门禁检查
python3 tools/build_figures.py --check    # 配图 spec ↔ SVG 一致性
```

## 限制

- 所有事实只用公开来源。「公开事故」标【公开事故】并附复盘或通告链接；按机制构造的算例标【示意】，参数与算式在正文给出；`probes/` 仅作机制层面的可复现观察，不替代真实线上负载压测。
- 算例与布局模型锚定 64 位 LP64 与 CPython 3.15.3 源码，不替代真实线上负载的基准压测。
- 版本号、内部结构体字段与前沿特性（如 JIT 与无 GIL）随 CPython 迭代会持续变化。如发现过期或疏漏，欢迎提 Issue。

## 许可

[MIT](LICENSE)。文中引用的官方文档、PEP、论文与公开技术复盘，版权归原作者所有。
