#!/usr/bin/env bash
# Compile and run the eBPF observer and all features via the unified Makefile.
# Preserved submission artefacts live in submitted_artifacts/ and are never overwritten.
#
# Usage:
#   ./compile_and_run.sh                 # fast end-to-end demo (build, run, pair, stress, plot)
#   ./compile_and_run.sh all             # full pipeline (build, all 18 baselines, pair-all, stress, plot)
#   ./compile_and_run.sh <target> [...]  # pass any Makefile target / overrides (e.g. run WORKLOAD=cpu-intensive IPC=net)

set -euo pipefail

root=$(cd "$(dirname "$0")" && pwd)
cd "$root"

if [ $# -eq 0 ]; then
	target=demo
	args=()
else
	target=$1
	shift
	args=("$@")
fi

echo "==> Running Makefile target: $target ${args[*]:-}"
echo "==> Preserved submission artefacts in submitted_artifacts/ will NOT be modified."
make "$target" "${args[@]}"

echo ""
echo "==> Done."
echo "    Fresh run outputs:     results/ and plots/"
echo "    Preserved artefacts:   submitted_artifacts/results/ and submitted_artifacts/plots/"
