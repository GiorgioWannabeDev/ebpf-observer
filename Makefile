BAZEL ?= bazel
PYTHON ?= python3
SUDO ?= $(if $(filter 0,$(shell id -u)),,sudo)

INPUT_DIR ?= results
OUTPUT_DIR ?= plots

# Parameters for single-feature targets (override on CLI, e.g. make run WORKLOAD=cpu-intensive IPC=net ROLE=producer)
WORKLOAD ?= io-intensive
IPC ?= unix
ROLE ?= consumer
WORKERS ?= $(shell nproc)
PIDS ?=

# Parameters for batch targets
WORKLOADS ?= market-data cpu-intensive io-intensive
IPCS ?= shm unix net
ROLES ?= consumer producer
PAIR_WORKLOAD ?= io-intensive
PAIR_IPCS ?= shm unix

.PHONY: all demo build run run-all pair pair-all stress observe plot clean clean-results help

# Single entry point: build, collect all baseline + bonus telemetry, and generate plots
all: build run-all pair-all stress plot

# Fast end-to-end demo exercising every feature once
demo: build run pair stress plot

build:
	$(BAZEL) build //...

run:
	./run.sh "$(WORKLOAD)" "$(IPC)" "$(ROLE)"

run-all:
	@set -e; \
	for w in $(WORKLOADS); do \
		for i in $(IPCS); do \
			for r in $(ROLES); do \
				echo "==> Running $$w / $$i / $$r"; \
				./run.sh "$$w" "$$i" "$$r"; \
			done; \
		done; \
	done

pair:
	./bonuses/run_pair.sh "$(WORKLOAD)" "$(IPC)"

pair-all:
	@set -e; \
	for i in $(PAIR_IPCS); do \
		echo "==> Running paired observation: $(PAIR_WORKLOAD) / $$i"; \
		./bonuses/run_pair.sh "$(PAIR_WORKLOAD)" "$$i"; \
	done

stress:
	./bonuses/stress_scenario.sh "$(WORKLOAD)" "$(IPC)" "$(ROLE)" "$(WORKERS)"

observe: build
	@if [ -z "$(PIDS)" ]; then \
		echo 'Usage: make observe PIDS="<pid1> [pid2 ...]"'; \
		exit 1; \
	fi
	$(SUDO) ./bazel-bin/observer/observer $(PIDS)

plot:
	$(PYTHON) plot_results.py -i "$(INPUT_DIR)" -o "$(OUTPUT_DIR)"

clean:
	rm -rf "$(OUTPUT_DIR)"

clean-results:
	rm -rf "$(INPUT_DIR)"

help:
	@echo "Single entry point for all eBPF observer features."
	@echo ""
	@echo "End-to-end targets:"
	@echo "  all            Full pipeline: build -> run-all (18 runs) -> pair-all -> stress -> plot (default)"
	@echo "  demo           Fast end-to-end run of every feature once: build -> run -> pair -> stress -> plot"
	@echo ""
	@echo "Feature targets:"
	@echo "  build          Build workloads and eBPF observer with Bazel"
	@echo "  run            Observe one workload via run.sh (WORKLOAD=$(WORKLOAD) IPC=$(IPC) ROLE=$(ROLE))"
	@echo "  run-all        Run full 18-combination baseline matrix into $(INPUT_DIR)/"
	@echo "  pair           Observe producer & consumer simultaneously (WORKLOAD=$(WORKLOAD) IPC=$(IPC))"
	@echo "  pair-all       Run paired observation for $(PAIR_WORKLOAD) across ($(PAIR_IPCS))"
	@echo "  stress         Run idle vs stress-ng contention scenario (WORKLOAD=$(WORKLOAD) IPC=$(IPC) ROLE=$(ROLE) WORKERS=$(WORKERS))"
	@echo "  observe        Attach observer directly to PIDs (requires PIDS=\"<pid1> [pid2 ...]\")"
	@echo "  plot           Generate PNG charts from $(INPUT_DIR)/*.json into $(OUTPUT_DIR)/"
	@echo ""
	@echo "Cleanup & info:"
	@echo "  clean          Remove generated $(OUTPUT_DIR)/ directory"
	@echo "  clean-results  Remove generated $(INPUT_DIR)/ directory"
	@echo "  help           Show this help message"
	@echo ""
	@echo "Note: submitted_artifacts/ holds a preserved copy of the submitted results & plots and is never modified by make."
