#!/usr/bin/env bash
# Compare a workload under Idle VM vs CPU Contention (stress-ng --cpu N)
# Usage: ./bonuses/stress_scenario.sh [workload] [ipc] [role] [workers]
#   workload: market-data | cpu-intensive | io-intensive  (default: io-intensive)
#   ipc:      shm | unix | net                            (default: unix)
#   role:     consumer | producer                         (default: consumer)
#   workers:  number of stress-ng CPU workers             (default: $(nproc))

set -euo pipefail

workload=${1:-io-intensive}
ipc=${2:-unix}
role=${3:-consumer}
ncpus=$(nproc)
workers=${4:-$ncpus}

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

case "$role" in
consumer | producer) ;;
*) echo "Invalid role: $role" >&2; exit 1 ;;
esac

if command -v stress-ng >/dev/null 2>&1; then
	stress_mode="stress-ng"
else
	stress_mode="builtin-cpu"
	echo "Note: stress-ng not found; using built-in $workers-worker CPU burner fallback." >&2
fi

sudo=sudo
[ "$(id -u)" -eq 0 ] && sudo=

# Authenticate sudo once before any timed runs
if [ -n "$sudo" ]; then
	$sudo -v
fi

root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root"

echo "==> Building binaries..."
bazel build //... >/dev/null

bin="$root/bazel-bin"
prod_bin="$bin/$workload/$prefix-$ipc-producer"
cons_bin="$bin/$workload/$prefix-$ipc-consumer"
obs_bin="$bin/observer/observer"

outdir="$root/results"
mkdir -p "$outdir"

idle_json="$outdir/stress-idle-${workload}-${ipc}-${role}.json"
load_json="$outdir/stress-loaded-${workload}-${ipc}-${role}.json"

bg_pids=()
stress_pids=()

start_stress() {
	stress_pids=()
	if [ "$stress_mode" = "stress-ng" ]; then
		echo "[2/2] Starting stress-ng --cpu $workers (1s warmup)..."
		stress-ng --cpu "$workers" --timeout 180s --quiet >/dev/null 2>&1 &
		stress_pids=("$!")
	else
		echo "[2/2] Starting $workers built-in CPU burner workers (1s warmup)..."
		local i
		for ((i = 0; i < workers; i++)); do
			python3 -c 'import time
end = time.monotonic() + 180.0
x = 1
while time.monotonic() < end:
    for _ in range(10000):
        x = (x * 1664525 + 1013904223) & 0xffffffff' >/dev/null 2>&1 &
			stress_pids+=("$!")
		done
	fi
}

stop_stress() {
	if [ "${#stress_pids[@]}" -gt 0 ]; then
		local p
		for p in "${stress_pids[@]}"; do
			kill -TERM "$p" 2>/dev/null || true
			pkill -TERM -P "$p" 2>/dev/null || true
		done
		for p in "${stress_pids[@]}"; do
			wait "$p" 2>/dev/null || true
		done
		stress_pids=()
	fi
}

cleanup() {
	stop_stress
	for p in "${bg_pids[@]}"; do
		$sudo kill -TERM "$p" 2>/dev/null || true
	done
	wait 2>/dev/null || true
}
trap cleanup EXIT

now_ns() {
	date +%s%N
}

elapsed_ms() {
	python3 -c "print(f'{($2 - $1) / 1e6:.2f}')"
}

# Runs one observed workload and writes exact wall-clock ms into global LAST_MS
run_observed() {
	local out_json=$1
	cd "$root/$workload/$dir"

	"$prod_bin" >/dev/null 2>&1 &
	local prod=$!
	bg_pids=("$prod")
	sleep 0.5

	local t0 t1
	t0=$(now_ns)
	"$cons_bin" >/dev/null 2>&1 &
	local cons=$!
	bg_pids+=("$cons")

	local target=$prod
	[ "$role" = consumer ] && target=$cons

	$sudo "$obs_bin" "$target" >"$out_json" 2>/dev/null &
	local obs=$!
	bg_pids+=("$obs")

	wait "$cons" "$prod" 2>/dev/null || true
	t1=$(now_ns)

	# Let observer flush its final 1-second interval (excluded from wall time!)
	sleep 1.5
	$sudo kill -TERM "$obs" 2>/dev/null || true
	wait "$obs" 2>/dev/null || true
	bg_pids=()

	LAST_MS=$(elapsed_ms "$t0" "$t1")
}

echo ""
echo "================================================================="
echo " Stress Scenario: $workload / $ipc / $role"
echo " VM vCPUs: $ncpus | CPU load workers: $workers ($stress_mode)"
echo "================================================================="

# 1. Idle baseline run FIRST (zero residual load)
echo "[1/2] Running IDLE baseline..."
run_observed "$idle_json"
idle_ms="$LAST_MS"
echo "      Done in ${idle_ms} ms -> $idle_json"

sleep 0.5

# 2. Loaded run under CPU contention
start_stress
sleep 1

echo "      Running workload under CPU contention..."
run_observed "$load_json"
load_ms="$LAST_MS"

stop_stress
echo "      Done in ${load_ms} ms -> $load_json"

# ==============================================================================
# ANALYZE BOTH JSON FILES & PRINT MARKDOWN TABLES FOR REPORT.md
# ==============================================================================
echo ""
echo "================================================================="
echo " MARKDOWN TABLES (copy straight into REPORT.md)"
echo "================================================================="

python3 - "$workload" "$ipc" "$role" "$ncpus" "$workers" \
	"$idle_json" "$idle_ms" "$load_json" "$load_ms" <<'PY'
import json, sys

workload, ipc, role, ncpus, workers, idle_path, idle_ms, load_path, load_ms = sys.argv[1:]
idle_ms, load_ms = float(idle_ms), float(load_ms)

def load_metrics(path):
    samples = []
    with open(path) as f:
        for line in f:
            line = line.strip()
            if line.startswith("{"):
                samples.append(json.loads(line))
    hist = [0, 0, 0, 0, 0]
    calls = errs = unm = sf = 0
    active_secs = 0
    for s in samples:
        c = int(s.get("syscall_count", 0))
        calls += c
        if c > 0:
            active_secs += 1
        errs += int(s.get("syscall_errors", 0))
        unm += int(s.get("unmatched_exits", 0))
        sf += int(s.get("start_failures", 0))
        h = s.get("syscall_duration_histogram", [0]*5)
        for i in range(min(5, len(h))):
            hist[i] += int(h[i])
    return {
        "samples": samples,
        "n": len(samples),
        "active_secs": max(active_secs, 1),
        "calls": calls,
        "errs": errs,
        "unm": unm,
        "sf": sf,
        "hist": hist,
    }

I = load_metrics(idle_path)
L = load_metrics(load_path)

def pct(part, total):
    return (100.0 * part / total) if total > 0 else 0.0

def diff_pct(base, val):
    if base <= 0:
        return "N/A"
    return f"{(val - base) / base * 100.0:+.1f}% ({val / base:.2f}x)"

i_rate = I["calls"] / (idle_ms / 1000.0) if idle_ms > 0 else 0.0
l_rate = L["calls"] / (load_ms / 1000.0) if load_ms > 0 else 0.0
i_tail1 = pct(I["hist"][3] + I["hist"][4], I["calls"])   # >= 1ms
l_tail1 = pct(L["hist"][3] + L["hist"][4], L["calls"])
i_tail100 = pct(I["hist"][2] + I["hist"][3] + I["hist"][4], I["calls"])  # >= 100us
l_tail100 = pct(L["hist"][2] + L["hist"][3] + L["hist"][4], L["calls"])

print(f"### CPU Contention Scenario: `{workload}` (`{ipc}`, `{role}`) — `{workers}` `stress-ng` workers on `{ncpus}` vCPUs\n")
print("| Metric | Idle Baseline | Under `stress-ng` | Change |")
print("| :--- | ---: | ---: | ---: |")
print(f"| Wall-clock runtime (ms) | {idle_ms:.2f} | {load_ms:.2f} | {diff_pct(idle_ms, load_ms)} |")
print(f"| Total syscalls | {I['calls']} | {L['calls']} | {diff_pct(I['calls'], L['calls'])} |")
print(f"| Avg syscall rate (calls/sec) | {i_rate:.1f} | {l_rate:.1f} | {diff_pct(i_rate, l_rate)} |")
print(f"| Syscall errors | {I['errs']} | {L['errs']} | — |")
print(f"| `<10us` bucket | {I['hist'][0]} ({pct(I['hist'][0], I['calls']):.1f}%) | {L['hist'][0]} ({pct(L['hist'][0], L['calls']):.1f}%) | {pct(L['hist'][0], L['calls']) - pct(I['hist'][0], I['calls']):+.1f} pp |")
print(f"| `<100us` bucket | {I['hist'][1]} ({pct(I['hist'][1], I['calls']):.1f}%) | {L['hist'][1]} ({pct(L['hist'][1], L['calls']):.1f}%) | {pct(L['hist'][1], L['calls']) - pct(I['hist'][1], I['calls']):+.1f} pp |")
print(f"| `<1ms` bucket | {I['hist'][2]} ({pct(I['hist'][2], I['calls']):.1f}%) | {L['hist'][2]} ({pct(L['hist'][2], L['calls']):.1f}%) | {pct(L['hist'][2], L['calls']) - pct(I['hist'][2], I['calls']):+.1f} pp |")
print(f"| `<10ms` bucket | {I['hist'][3]} ({pct(I['hist'][3], I['calls']):.1f}%) | {L['hist'][3]} ({pct(L['hist'][3], L['calls']):.1f}%) | {pct(L['hist'][3], L['calls']) - pct(I['hist'][3], I['calls']):+.1f} pp |")
print(f"| `>=10ms` bucket | {I['hist'][4]} ({pct(I['hist'][4], I['calls']):.1f}%) | {L['hist'][4]} ({pct(L['hist'][4], L['calls']):.1f}%) | {pct(L['hist'][4], L['calls']) - pct(I['hist'][4], I['calls']):+.1f} pp |")
print(f"| **Tail `>=100us` (`<1ms` + `<10ms` + `>=10ms`)** | **{i_tail100:.1f}%** | **{l_tail100:.1f}%** | **{l_tail100 - i_tail100:+.1f} pp** |")
print(f"| **Slow tail `>=1ms` (`<10ms` + `>=10ms`)** | **{i_tail1:.1f}%** | **{l_tail1:.1f}%** | **{l_tail1 - i_tail1:+.1f} pp** |")

# Optional bonus scheduler metrics (auto-printed if present in JSON!)
sched_keys = [
    ("cpu_percent", "Avg CPU utilization (%)", "avg"),
    ("runnable_delay_ms", "Total runnable delay (ms)", "sum"),
    ("blocked_time_ms", "Total blocked time (ms)", "sum"),
    ("vol_ctx_switches", "Voluntary context switches", "sum"),
    ("invol_ctx_switches", "Involuntary context switches", "sum"),
    ("context_switches", "Total context switches", "sum"),
    ("cpu_migrations", "CPU migrations", "sum"),
]

present = [k for k in sched_keys if any(k[0] in s for s in I["samples"] + L["samples"])]
if present:
    print("\n#### Bonus Scheduler Metrics (auto-detected from JSON)\n")
    print("| Scheduler Metric | Idle Baseline | Under `stress-ng` | Change |")
    print("| :--- | ---: | ---: | ---: |")
    for key, label, mode in present:
        iv = [float(s.get(key, 0)) for s in I["samples"] if key in s]
        lv = [float(s.get(key, 0)) for s in L["samples"] if key in s]
        i_val = (sum(iv) / len(iv)) if (mode == "avg" and iv) else sum(iv)
        l_val = (sum(lv) / len(lv)) if (mode == "avg" and lv) else sum(lv)
        print(f"| {label} | {i_val:.2f} | {l_val:.2f} | {diff_pct(i_val, l_val)} |")
PY
