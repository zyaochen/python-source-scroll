#!/usr/bin/env bash
set -Eeuo pipefail
command -v python3 >/dev/null 2>&1 || { echo "SKIP: python3 not found"; exit 0; }
python3 - <<'EOF'
import sys
print("Python:", sys.version.splitlines()[0])
class Plain:
    def __init__(self, x, y): self.x, self.y = x, y
class Slotted:
    __slots__ = ("x", "y")
    def __init__(self, x, y): self.x, self.y = x, y
p, s = Plain(1, 2), Slotted(1, 2)
for label, obj in [
    ("int(0)", 0), ("int(1<<60)", 1 << 60),
    ("str('')", ""), ("str('ascii')", "ascii"), ("str('中文')", "中文"),
    ("list([])", []), ("dict({})", {}),
    ("Plain + __dict__", p), ("Slotted", s),
]:
    extra = f" (+__dict__ {sys.getsizeof(obj.__dict__)} B)" if hasattr(obj, "__dict__") else ""
    print(f"{label:18s} = {sys.getsizeof(obj):4d} B{extra}")
EOF
