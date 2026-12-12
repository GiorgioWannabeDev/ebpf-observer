### 3.2 Extra CPU Load Scenario — Scheduling Contention (`bonuses/stress_scenario.sh`)
* **What it does & how it works:** Runs the target workload twice on the same VM under our eBPF observer — first on an idle system (`results/stress-idle-*.json`), then after a 1 s warmup of `stress-ng --cpu $(nproc)` saturating every vCPU (`results/stress-loaded-*.json`). The script times pure workload duration (excluding the final 1.5 s observer flush), safely tears down `stress-ng` and all child workers via `trap`, and compares wall-clock slowdown, average syscalls/sec, histogram bucket shifts (`pp`), and tail latencies (`>=100us`, `>=1ms`).
* **Output (`./bonuses/stress_scenario.sh io-intensive unix consumer`):**

<!-- Paste the Markdown table printed by ./bonuses/stress_scenario.sh io-intensive unix consumer -->

* **What it proves:** Because `sys_enter → sys_exit` captures total wall-clock time, CPU oversubscription forces threads waking up from blocking syscalls (`recv`, `futex`, `fsync`) — or involuntarily preempted mid-syscall — to wait in the Linux runqueue (**runnable delay**) before returning to user space. Even with zero code changes and zero syscall errors, competing CPU load shifts the duration histogram right (inflating the `>=100us`/`>=1ms` tail), lowers syscall throughput, and stretches total runtime — proving why latency-critical consumers require dedicated/uncontended cores.

### 3.3 Multi-Process Observation — Live Backpressure (`observer` + `bonuses/run_pair.sh`)
* **What it does & how it works:** Replaced the single `target_tgid` `.rodata` global and `PERCPU_ARRAY` with a `BPF_MAP_TYPE_PERCPU_HASH` (`stats`, up to 64 PIDs, keyed by `tgid`). `main.c` accepts `PID [PID ...]`, pre-populates zeroed per-CPU entries before attach, and emits synchronized per-second JSON lines sharing the same `timestamp` for all watched PIDs (keeping `./observer <PID>` 100% compatible with `run.sh`).
* **Output (`./bonuses/run_pair.sh io-intensive shm`):**

<!-- Paste the Markdown table printed by ./bonuses/run_pair.sh io-intensive shm -->

* **What it proves:** Watching both ends of the IPC channel simultaneously exposes **live backpressure**: as the consumer stalls in multi-millisecond `fsync()` calls (`<10ms`/`>=10ms` buckets), the shared circular buffer fills up and the producer immediately begins stalling at the exact same rate inside `futex()` (`pthread_cond_wait`) — or in kernel socket buffers (`sendto`) for `unix`/`net` — proving that slow consumers propagate latency directly backward to the producer.
