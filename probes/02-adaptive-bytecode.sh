#!/usr/bin/env bash
set -Eeuo pipefail
command -v python3 >/dev/null 2>&1 || { echo "SKIP: python3 not found"; exit 0; }
python3 - <<'EOF'
import dis, sys
print("Python:", sys.version.splitlines()[0])
def add_loop(a, b):
    s = 0
    for _ in range(100):
        s = a + b + s
    return s
print("--- Before warmup ---")
dis.dis(add_loop)
for _ in range(20):
    add_loop(3, 5)
print("--- After warmup (adaptive=True if >=3.11) ---")
if sys.version_info >= (3, 11):
    dis.dis(add_loop, adaptive=True)
else:
    print("NOTE: adaptive bytecode requires Python >= 3.11")
EOF
