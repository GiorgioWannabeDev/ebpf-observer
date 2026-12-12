#!/usr/bin/env bash
# Observe producer AND consumer simultaneously with one eBPF observer.
# Usage: ./bonuses/run_pair.sh <market-data|cpu-intensive|io-intensive> <shm|unix|net>

set -euo pipefail

workload=${1:-io-intensive}
ipc=${2:-shm}

case "$workload" in
market-data)   prefix=md ;;
cpu-intensive) prefix=cpuint ;;
io-intensive)  prefix=io ;;
*) echo "Invalid workload: $workload" >&2; exit 1 ;;
esac

case "$ipc" in
shm)  dir=shm ;;
unix) dir=unix-sock ;;
net)  dir=net-sock ;;
*) echo "Invalid ipc: $ipc" >&2; exit 1 ;;
esac

sudo=sudo
[ "$(id -u)" -eq 0 ] && sudo=
[ -n "$sudo" ] && $sudo -v

root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root"
bazel build //... >/dev/null

bin="$root/bazel-bin"
out="$root/results/pair-${workload}-${ipc}.json"
mkdir -p "$root/results"

pids=()
cleanup() {
	for p in "${pids[@]}"; do
		$sudo kill -TERM "$p" 2>/dev/null || true
	done
	wait 2>/dev/null || true
}
trap cleanup EXIT

cd "$root/$workload/$dir"

"$bin/$workload/$prefix-$ipc-producer" >/dev/null 2>&1 &
producer=$!
pids+=("$producer")
sleep 0.5

"$bin/$workload/$prefix-$ipc-consumer" >/dev/null 2>&1 &
consumer=$!
pids+=("$consumer")

# Single observer watching BOTH producer and consumer simultaneously!
$sudo "$bin/observer/observer" "$producer" "$consumer" >"$out" 2>/dev/null &
obs=$!
pids+=("$obs")

wait "$consumer" "$producer" 2>/dev/null || true
sleep 1.5
$sudo kill -TERM "$obs" 2>/dev/null || true
wait "$obs" 2>/dev/null || true
pids=()

echo "Saved paired telemetry: $out (producer PID=$producer, consumer PID=$consumer)"
echo ""

python3 - "$out" "$producer" "$consumer" "$workload" "$ipc" <<'PY'
import json, sys
from collections import OrderedDict

path, prod_pid, cons_pid, workload, ipc = sys.argv[1], int(sys.argv[2]), int(sys.argv[3]), sys.argv[4], sys.argv[5]

ticks = OrderedDict()
with open(path) as f:
    for line in f:
        line = line.strip()
        if not line.startswith("{"):
            continue
        d = json.loads(line)
        ticks.setdefault(d["timestamp"], {})[d["pid"]] = d

print(f"### Simultaneous Producer vs. Consumer (`{workload}` / `{ipc}`)\n")
print("| Tick (s) | Producer Syscalls | Producer `>=1ms` | Producer Histogram | Consumer Syscalls | Consumer `>=1ms` | Consumer Histogram |")
print("| ---: | ---: | ---: | :--- | ---: | ---: | :--- |")

t0 = next(iter(ticks), 0)
for ts, pair in ticks.items():
    p = pair.get(prod_pid, {})
    c = pair.get(cons_pid, {})
    ph = p.get("syscall_duration_histogram", [0]*5)
    ch = c.get("syscall_duration_histogram", [0]*5)
    pc = p.get("syscall_count", 0)
    cc = c.get("syscall_count", 0)
    if pc == 0 and cc == 0:
        continue
    print(f"| +{ts - t0}s | {pc} | {ph[3]+ph[4]} | `{ph}` | {cc} | {ch[3]+ch[4]} | `{ch}` |")
PY

