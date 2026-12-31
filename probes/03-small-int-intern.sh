#!/usr/bin/env bash
set -Eeuo pipefail
command -v python3 >/dev/null 2>&1 || { echo "SKIP: python3 not found"; exit 0; }
python3 - <<'EOF'
import sys
print("Python:", sys.version.splitlines()[0])
for n in (-6, -5, 0, 256, 257, 1000):
    a = int(str(n))
    b = int(str(n))
    print(f"n={n:4d}  a is b -> {a is b}")
EOF
