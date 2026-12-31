#!/usr/bin/env bash
set -Eeuo pipefail
command -v python3 >/dev/null 2>&1 || { echo "SKIP: python3 not found"; exit 0; }
python3 - <<'EOF'
import gc, sys
print("Python:", sys.version.splitlines()[0])
class Box:
    pass
gc.collect()
for _ in range(500):
    a, b = Box(), Box()
    a.peer, b.peer = b, a
collected = gc.collect()
print("gc.get_threshold():", gc.get_threshold())
print("cyclic objects collected:", collected)
EOF
