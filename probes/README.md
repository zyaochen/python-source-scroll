# Python 源码长卷 · 单命令探针集（`probes/`）

本目录提供 6 条单命令探针，使用本机 `python3` 直接观察《Python 源码长卷》中的对象内存布局、PEP 659 自适应特化字节码、小整数驻留、引用计数、循环垃圾回收与 `tracemalloc` 分配统计。

> 说明：`probes/` 用于机制层面的可复现观察，不是正文示意算例的基准复算脚本；不同 CPython 版本输出字节数与指令名略有差异（书中基线为 CPython 3.15.3）。

## 探针清单

| 脚本 | 观察机制 | 所需工具链 | 对应篇目 |
|---|---|---|---|
| `bash probes/01-object-sizes.sh` | `sys.getsizeof` 对比 `int`/`str`/`list`/`dict`/`__slots__` 字节占用 | `python3` | PY-01, PY-02, PY-04 |
| `bash probes/02-adaptive-bytecode.sh` | `dis.dis(..., adaptive=True)` 观察热循环特化前后的字节码变化 | `python3` (≥3.11) | PY-06, PY-07 |
| `bash probes/03-small-int-intern.sh` | 小整数缓存区间（`-5..256`）与标识符驻留行为 | `python3` | PY-02 |
| `bash probes/04-refcount-weakref.sh` | `sys.getrefcount`、永生对象高引用计数与 `weakref` 回调 | `python3` | PY-16 |
| `bash probes/05-cyclic-gc.sh` | `gc.DEBUG_STATS` 观察循环引用构造与分代回收 | `python3` | PY-17 |
| `bash probes/06-tracemalloc.sh` | `tracemalloc` 捕获热点分配调用栈与峰值字节 | `python3` | PY-18, PY-22 |
