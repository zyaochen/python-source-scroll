#!/usr/bin/env bash
set -Eeuo pipefail
command -v python3 >/dev/null 2>&1 || { echo "SKIP: python3 not found"; exit 0; }
python3 - <<'EOF'
import sys, tracemalloc
print("Python:", sys.version.splitlines()[0])
tracemalloc.start()
data = [bytes(1024) for _ in range(256)]
cur, peak = tracemalloc.get_traced_memory()
snap = tracemalloc.take_snapshot()
print(f"current={cur/1024:.1f} KiB, peak={peak/1024:.1f} KiB")
for st in snap.statistics("lineno")[:3]:
    print(" ", st)
del data
tracemalloc.stop()
EOF
