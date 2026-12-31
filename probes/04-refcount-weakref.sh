#!/usr/bin/env bash
set -Eeuo pipefail
command -v python3 >/dev/null 2>&1 || { echo "SKIP: python3 not found"; exit 0; }
python3 - <<'EOF'
import sys, weakref
print("Python:", sys.version.splitlines()[0])
class Node:
    pass
n = Node()
print("fresh Node refcount (incl. getrefcount arg):", sys.getrefcount(n))
print("None refcount (immortal on >=3.12):", sys.getrefcount(None))
r = weakref.ref(n, lambda _: print("weakref callback fired"))
del n
print("weakref alive after del:", r() is not None)
EOF
