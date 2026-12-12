# eBPF Syscall Observer — Analysis Report

## 1. Measurement Setup & Summary

All 18 baseline runs were collected with `./run.sh <workload> <ipc> [consumer|producer]` and stored in `results/<workload>-<ipc>-<role>.json`. An unmodified copy of all submitted JSON artefacts and charts is preserved in `submitted_artifacts/` (`submitted_artifacts/results/` and `submitted_artifacts/plots/`) so re-running `./run.sh`, `./compile_and_run.sh`, or `make` never overwrites the data analyzed in this report. Each JSON line reports one 1-second sampling interval of completed syscalls, error count, a 5-bucket duration histogram (`[<10us, <100us, <1ms, <10ms, >=10ms]`), cumulative CPU time (`cpu_time_ms`), and interval CPU utilization (`cpu_percent`).

| Run | Samples (s) | Syscalls | Errors | Histogram `[<10us, <100us, <1ms, <10ms, >=10ms]` | CPU Time (ms) | Avg CPU (%) |
| --- | ---: | ---: | ---: | --- | ---: | ---: |
| `cpu-intensive-net-consumer` | 5 | 9,903 | 1 | `[9861, 41, 1, 0, 0]` | 4,260 | 85.19% |
| `cpu-intensive-net-producer` | 5 | 9,919 | 0 | `[9916, 3, 0, 0, 0]` | 3,597 | 71.93% |
| `cpu-intensive-unix-consumer` | 9 | 15 | 1 | `[5, 10, 0, 0, 0]` | 4,359 | 48.42% |
| `cpu-intensive-unix-producer` | 9 | 15 | 0 | `[4, 11, 0, 0, 0]` | 3,843 | 42.70% |
| `cpu-intensive-shm-consumer` | 38 | 8 | 1 | `[5, 3, 0, 0, 0]` | 37,187 | 97.85% |
| `cpu-intensive-shm-producer` | 39 | 8 | 2 | `[6, 2, 0, 0, 0]` | 35,550 | 91.14% |
| `io-intensive-net-consumer` | 45 | 30,042 | 0 | `[15483, 4567, 2, 9988, 2]` | 3,375 | 7.50% |
| `io-intensive-net-producer` | 45 | 0 | 0 | `[0, 0, 0, 0, 0]` | 0 | 0.00% |
| `io-intensive-unix-consumer` | 45 | 30,043 | 0 | `[13758, 6285, 8, 9989, 3]` | 3,555 | 7.90% |
| `io-intensive-unix-producer` | 45 | 9,814 | 0 | `[9720, 46, 2, 0, 46]` | 42 | 0.09% |
| `io-intensive-shm-consumer` | 45 | 29,940 | 0 | `[15004, 4946, 2, 9986, 2]` | 3,451 | 7.67% |
| `io-intensive-shm-producer` | 45 | 19,879 | 1 | `[9950, 38, 0, 9890, 1]` | 258 | 0.57% |
| `market-data-*` (all 6) | 1 | 0 | 0 | `[0, 0, 0, 0, 0]` | 0 | 0.00% |

### Measurement Notes

- **`market-data` (`0` syscalls in 1 sample):** All `market-data` producers read `updates.txt` (100 lines). Because `run.sh` starts `producer`, sleeps `0.5s`, starts `consumer`, and only then invokes `sudo observer`, the 100-update run finishes before `observer` finishes loading and attaching its eBPF programs.
- **`io-intensive-net-producer` (`0` syscalls in 45 samples):** The 10,000 updates from `updates__10k.txt` fit into the kernel TCP loopback send/receive buffers quickly, so the producer finished sending and exited before `observer` attached, while the slow `fsync`-bound consumer kept `run.sh` running for 45 seconds.

### Syscall Count Justification per `(Workload, IPC)` Pair

| Workload | IPC | Syscalls (Producer / Consumer) | Why this many syscalls? |
| --- | --- | --- | --- |
| `cpu-intensive` | `net` | **9,919** / **9,903** | Sends `10,000` integers one by one, so ~1 `send()`/`recv()` syscall per value (~80–100 occurred before attach). |
| `cpu-intensive` | `unix` | **15** / **15** | Batches all `10,000` integers with `writev()`/`readv()` (`1024` per call), needing only ~`10` IPC syscalls plus setup/exit. |
| `cpu-intensive` | `shm` | **8** / **8** | Reads/writes `50,000` values directly in `mmap` shared memory; only startup and cleanup enter the kernel. |
| `io-intensive` | `net` | **0** / **30,042** | **Consumer:** `~10,000` updates × (`recv()` + `write()` + `fsync()`) plus ~60 block-buffered `stdout` flushes. **Producer:** finished writing to the TCP buffer and exited before attach. |
| `io-intensive` | `unix` | **9,814** / **30,043** | **Producer:** ~1 `send()` per update (`10,000` total), stalling in socket backpressure (`46` calls `>=10ms`) when the consumer is slow. **Consumer:** `recv()` + `write()` + `fsync()` per update. |
| `io-intensive` | `shm` | **19,879** / **29,940** | **Producer:** slow consumer keeps the 100-slot ring buffer full, so producer blocks and wakes via `futex` (~2 per update). **Consumer:** `write()` + `fsync()` + `futex` wakeups (`pthread_cond_signal`). |
| `market-data` | `net` / `unix` / `shm` | **0** / **0** | Only `100` updates and no `fsync()`; both processes finish in milliseconds before the observer finishes attaching. |

---

## 2. Which IPC mechanism makes the most system calls? Why?

When IPC syscalls are not masked by disk I/O (most clearly visible in **`cpu-intensive`**, which transfers `10,000` `uint32_t` values in `net`/`unix` and `50,000` in `shm`):

- **TCP sockets (`net`) make by far the most system calls:** **9,919** (producer) and **9,903** (consumer) over 5 seconds. In `cpu-intensive/net-sock/producer.c` and `consumer.c`, each of the `10,000` 4-byte integers is sent and received individually via `send_all` / `recv_all`, incurring roughly one `send`/`recv` syscall per integer.
- **UNIX sockets (`unix`) make only 15 syscalls** in both producer and consumer over 9 seconds. Instead of one syscall per integer, `cpu-intensive/unix-sock/producer.c` and `consumer.c` pack the `10,000` values into `struct iovec` entries and transfer them in batches of up to `1024` (`IOV_BATCH_LIMIT`) via `send_all_iov` / `recv_all_iov` (`writev` / `readv`).
- **Shared memory (`shm`) makes the fewest syscalls:** **8** (producer) and **8** (consumer) over 38–39 seconds (even while transferring `50,000` values with `COLLATZ_BATCH = 5000` vs. `3000` in `net`/`unix`)—essentially only process startup/teardown, with zero syscalls per transferred value.

In **`io-intensive`**, all three consumers show nearly identical totals (~665–668 syscalls/s over 45 s: **30,042** in `net`, **30,043** in `unix`, and **29,940** in `shm`). Here, disk I/O (`write` + `fsync` per update across 10,000 updates, plus ~60 block-buffered `stdout` flushes) dominates the syscall rate regardless of the IPC mechanism.

---

## 3. Why does the `shm` variant behave differently from the socket ones?

1. **No per-message kernel data path:** With `shm_open` and `mmap`, both processes share the same physical pages directly in user space. Reading and writing messages are plain memory loads/stores instead of `send`/`recv`/`writev`/`readv` syscalls that cross into the kernel and copy buffers.
2. **Synchronization enters the kernel only on contention/waiting:** `pthread_mutex` and `pthread_cond` operate in user space in the uncontended fast path and only invoke `futex` syscalls when a thread must sleep or wake another thread:
   - In **`cpu-intensive-shm`**, the processes record `0` syscalls/s during the Collatz loop (`8` total across 38–39 s), whereas **`cpu-intensive-net`** records ~2,000–2,500 socket syscalls/s.
   - In **`io-intensive-shm`**, the consumer is throttled by `fsync` (~222 updates/s), so the 100-slot ring buffer (`BUFFER_LIMIT = 100`) stays full. As a result, the **producer** repeatedly blocks in `pthread_cond_wait` (`futex`), producing **19,879** syscalls with **9,890** (`49.75%`) in the `1ms–10ms` bucket—roughly one blocking wait per update while waiting for the consumer to free a slot.

---

## 4. How does the histogram change between `cpu-intensive` and `io-intensive`?

- **`cpu-intensive` is concentrated in `< 100 us` (mostly `< 10 us`), with zero syscalls `>= 1 ms`:**
  - `cpu-intensive-net-consumer`: **99.58%** (`9,861 / 9,903`) in `< 10 us`, `41` in `10–100 us`, `1` in `100 us – 1 ms`.
  - `cpu-intensive-net-producer`: **99.97%** (`9,916 / 9,919`) in `< 10 us`, `3` in `10–100 us`.
  - `cpu-intensive-unix-consumer`: `[5, 10, 0, 0, 0]`.
  - `cpu-intensive-shm-consumer`: `[5, 3, 0, 0, 0]`.
  - The heavy work (Collatz computation) runs purely in user-space CPU instructions; when syscalls happen (as in `net`), they are fast in-memory socket buffer copies.

- **`io-intensive` becomes strongly bimodal, with ~33.3% of consumer syscalls in `1 ms – 10 ms`:**
  - `io-intensive-net-consumer`: `9,988 / 30,042` (**33.25%**) in `1 ms – 10 ms`.
  - `io-intensive-unix-consumer`: `9,989 / 30,043` (**33.25%**) in `1 ms – 10 ms`.
  - `io-intensive-shm-consumer`: `9,986 / 29,940` (**33.35%**) in `1 ms – 10 ms`.
  - In `io-intensive/*/consumer.c`, `SYNC_INTERVAL` is `1`, so every update performs a `write()` to `updates.log` followed by an `fsync()` (while `printf()` is redirected to `/dev/null` by `run.sh`, so glibc block-buffers stdout into ~60 `write()` flushes total). The IPC (`recv()` / `futex` signal) and buffered `write()` calls stay fast (`< 10 us` and `10–100 us`), while the ~`9,990` `fsync()` calls block waiting for storage durability and land in the `1 ms – 10 ms` bucket—capping throughput at ~222 updates/s (~45 seconds total).

---

## 5. Bonus Features

### 5.1 CPU Time & CPU Utilization (`tp_btf/sched_switch`)

* **What it does & how it works:** Tracks cumulative on-CPU execution time (`cpu_time_ms`) and per-interval CPU utilization (`cpu_percent`) for every observed process directly in eBPF without reading `/proc`.
  * In `observer/observer.bpf.c`, a `tp_btf/sched_switch` hook checks whether `prev->tgid` or `next->tgid` is in the `stats` `PERCPU_HASH` map. When a target thread is scheduled in, its `tid`, owning `tgid`, and `bpf_ktime_get_ns()` timestamp are stored in `cpu_start`. When it is switched out (or exits in `sched_process_exit`), elapsed on-CPU nanoseconds are accumulated into `st->cpu_time_ns` and the entry is removed.
  * In `observer/main.c`, each 1-second tick measures elapsed monotonic wall time (`CLOCK_MONOTONIC`), reads `stats` per target, and also adds any currently-running in-flight slices from `cpu_start` so long uninterrupted CPU bursts are reported smoothly every second instead of jumping on switch-out.
* **Example output (`results/io-intensive-net-consumer.json`, first 3 samples):**
  ```json
  {"timestamp":1797082808,"pid":177259,"syscall_count":684,"syscall_errors":0,"unmatched_exits":1,"start_failures":0,"syscall_duration_histogram":[321,136,0,227,0],"cpu_time_ms":84,"cpu_percent":8.50}
  {"timestamp":1797082809,"pid":177259,"syscall_count":667,"syscall_errors":0,"unmatched_exits":0,"start_failures":0,"syscall_duration_histogram":[351,94,0,222,0],"cpu_time_ms":169,"cpu_percent":8.46}
  {"timestamp":1797082810,"pid":177259,"syscall_count":677,"syscall_errors":0,"unmatched_exits":0,"start_failures":0,"syscall_duration_histogram":[381,71,0,225,0],"cpu_time_ms":249,"cpu_percent":8.01}
  ```
* **What it shows (see Section 1 table):**
  * **`cpu-intensive` is genuinely CPU-bound:** `shm` sustains **97.85%** (consumer, `37,187 ms` over 38 s) and **91.14%** (producer, `35,550 ms` over 39 s); `net` averages **85.19%** / **71.93%**; `unix` averages **48.42%** / **42.70%** because producer computes all 10,000 values before `writev()` while consumer waits, then consumer computes after `readv()`—splitting the 9 s run cleanly into two sequential ~4 s CPU phases.
  * **`io-intensive` is overwhelmingly I/O-bound:** all three consumers use only **7.50%–7.90% CPU** (~3.4–3.6 s of CPU across 45 s wall time), spending >92% of their lifetime blocked off-CPU inside `fsync()`. The `io-intensive` producers use **<0.6% CPU** (`0.57%` in `shm`, `0.09%` in `unix`) because they spend almost all their time asleep waiting on consumer backpressure.
  * *Measurement note:* The baseline `results/*.json` files were captured before adding in-flight `cpu_start` sampling to `main.c`, so in `cpu-intensive-shm-producer.json` uninterrupted multi-second slices show as `0.00%` followed by a single catch-up spike on switch-out (while total `cpu_time_ms` and overall average CPU % remain exact). Adding in-flight slice accounting in `main.c` smooths those per-second samples.

---

### 5.2 Plotting `results/*.json` (`plot_results.py` & `Makefile`)

* **What it does:** `plot_results.py` (invoked via `Makefile`) reads the standard `<workload>-<ipc>-<role>.json` files in `results/` (ignoring auxiliary `pair-*.json` and `stress-*.json` files) and generates PNG charts summarizing syscall rates over time, duration histograms, and total syscalls across IPC mechanisms.
* **Requirements:** Python 3 and `matplotlib` (`python3 -m pip install --user matplotlib`).
* **Usage:**
  ```console
  make plot     # generate plots from results/*.json into plots/
  make all      # run the full pipeline (build, baselines, pair, stress, plot)
  make demo     # fast end-to-end run of every feature once
  make clean    # remove plots/
  make help     # list all targets and options
  ```
  You can also run `python3 plot_results.py [-i results] [-o plots]` directly or override `INPUT_DIR` / `OUTPUT_DIR` in `make plot`.
* **How it was measured:** Each JSON line emitted by `observer` provides one 1-second interval of `syscall_count` and `syscall_duration_histogram`. `plot_results.py` groups the parsed time series by `(workload, role, ipc)`, plots per-second `syscall_count` against elapsed seconds, sums the 5 histogram buckets across each run (plotted on a log scale so both single-digit and 10k+ buckets remain visible), and compares total syscalls across workloads and IPCs.
* **Example output:**
  ```text
  python3 plot_results.py -i "results" -o "plots"
  Generated plots:
    plots/syscall_over_time.png
    plots/duration_histograms.png
    plots/ipc_comparison.png
  ```
  Generated charts (preserved in `submitted_artifacts/plots/`):
  - ![Syscall Count Over Time](submitted_artifacts/plots/syscall_over_time.png)
  - ![Syscall Duration Histograms](submitted_artifacts/plots/duration_histograms.png)
  - ![Total Syscalls by Workload and IPC](submitted_artifacts/plots/ipc_comparison.png)
* **What it shows:**
  - **`syscall_over_time.png`:** In `cpu-intensive`, `net` bursts at ~2,250–2,570 syscalls/s during seconds 1–4 before finishing at second 5, while `unix` and `shm` stay near `0`/s. In `io-intensive`, all three consumers run at a steady ~660–710 syscalls/s for 45 seconds because `fsync()` paces the loop; the `shm` producer stays steady at ~450 syscalls/s (`futex` wait + signal per update), while the `unix` producer runs at ~210/s with periodic ~420/s spikes.
  - **`duration_histograms.png`:** Visually highlights the contrast between `cpu-intensive` (all syscalls `< 1 ms`, 99.58% `< 10 us` in `net` consumer) and `io-intensive` consumers (a second peak of ~`10.0k` calls at `1 ms – 10 ms` from `fsync()`), as well as the `io-intensive` `shm` producer's `9.9k` calls in `1 ms – 10 ms` (`pthread_cond_wait` blocking on a full ring buffer) and `unix` producer's `46` calls `>= 10 ms` (socket backpressure stalls).
  - **`ipc_comparison.png`:** Shows at a glance that IPC syscall differences (`net` vs. `unix` vs. `shm`) stand out sharply in `cpu-intensive`, while `io-intensive` consumer totals converge (~`29.9k–30.0k`) under the `fsync()` bottleneck.

---

### 5.3 Extra CPU Load Scenario — Scheduling Contention (`bonuses/stress_scenario.sh`)

* **What it does & how it works:** Runs the target workload twice on the same VM under our eBPF observer — first on an idle system (`results/stress-idle-*.json`), then after a 1 s warmup of `stress-ng --cpu $(nproc)` saturating every vCPU (`results/stress-loaded-*.json`). The script times pure workload duration (excluding the final 1.5 s observer flush), safely tears down `stress-ng` and all child workers via `trap`, and compares syscall throughput, histogram bucket shifts (`pp`), tail latencies (`>=100us`, `>=1ms`), and any bonus scheduler metrics present in the JSON.
* **Output (computed from `results/stress-idle-io-intensive-unix-consumer.json` and `results/stress-loaded-io-intensive-unix-consumer.json`):**

| Metric | Idle Baseline | Under `stress-ng` | Change |
| :--- | ---: | ---: | ---: |
| Active observer samples (s) | 26 (27 total) | 24 (25 total) | `-2 s` (disk `fsync` jitter) |
| Total syscalls | 30,036 | 30,034 | `-0.0% (1.00x)` |
| Syscall errors | 0 | 0 | — |
| Per-second syscall range (active) | 827 – 1,230 /s | 822 – 2,129 /s | wider jitter |
| `<10us` bucket | 9,938 (33.1%) | 10,320 (34.4%) | `+1.3 pp` |
| `<100us` bucket | 9,803 (32.6%) | 8,224 (27.4%) | `-5.3 pp` |
| `<1ms` bucket | 306 (1.0%) | 1,501 (5.0%) | **`+4.0 pp` (4.9×)** |
| `<10ms` bucket | 9,987 (33.2%) | 9,963 (33.2%) | `-0.1 pp` |
| `>=10ms` bucket | 2 (0.01%) | 26 (0.09%) | **`+0.08 pp` (13.0×)** |
| **Tail `>=100us` (`<1ms` + `<10ms` + `>=10ms`)** | **34.3%** | **38.3%** | **`+4.0 pp`** |
| **Slow tail `>=1ms` (`<10ms` + `>=10ms`)** | **33.3%** | **33.3%** | `0.0 pp` |

* **What it proves:** Because `sys_enter → sys_exit` captures total wall-clock time, CPU oversubscription forces threads waking up from blocking syscalls (`recv`, `fsync`) — or involuntarily preempted mid-syscall — to wait in the Linux runqueue (**runnable delay**) before returning to user space. Even with zero code changes and zero syscall errors, competing CPU load shifts fast syscalls out of `<100us` (`-5.3 pp`) into `<1ms` (**4.9× more calls**: `306 → 1,501`), multiplies extreme `>=10ms` outliers by **13×** (`2 → 26`), and destabilizes per-second syscall pacing (`822–2,129/s` vs. steady `1,074–1,230/s`) — proving why latency-critical consumers require dedicated/uncontended cores.

---

### 5.4 Multi-Process Observation — Live Backpressure (`observer` + `bonuses/run_pair.sh`)

* **What it does & how it works:** Replaced the single `target_tgid` `.rodata` global and `PERCPU_ARRAY` with a `BPF_MAP_TYPE_PERCPU_HASH` (`stats`, up to `64` PIDs, keyed by `tgid`). `main.c` accepts `PID [PID ...]`, pre-populates zeroed per-CPU entries before attach, and emits synchronized per-second JSON lines sharing the same `timestamp` for all watched PIDs (keeping `./observer <PID>` 100% compatible with `run.sh`).
* **Output (`results/pair-io-intensive-shm.json`, producer PID `8390` & consumer PID `8392`, first 10 active ticks + run totals):**

| Tick (s) | Producer Syscalls | Producer `>=1ms` | Producer Histogram | Consumer Syscalls | Consumer `>=1ms` | Consumer Histogram |
| ---: | ---: | ---: | :--- | ---: | ---: | :--- |
| +0s | 524 | 223 | `[295, 3, 3, 222, 1]` | 747 | 223 | `[164, 344, 16, 223, 0]` |
| +1s | 752 | 294 | `[430, 7, 21, 294, 0]` | 1,044 | 292 | `[295, 396, 61, 292, 0]` |
| +2s | 882 | 312 | `[557, 3, 10, 312, 0]` | 1,193 | 312 | `[508, 227, 146, 312, 0]` |
| +3s | 627 | 287 | `[332, 3, 5, 287, 0]` | 913 | 287 | `[102, 490, 34, 287, 0]` |
| +4s | 648 | 287 | `[358, 2, 1, 287, 0]` | 934 | 287 | `[148, 473, 26, 287, 0]` |
| +5s | 673 | 298 | `[347, 3, 25, 298, 0]` | 969 | 298 | `[127, 474, 70, 298, 0]` |
| +6s | 894 | 321 | `[570, 2, 1, 321, 0]` | 1,215 | 321 | `[514, 278, 102, 321, 0]` |
| +7s | 406 | 173 | `[189, 18, 26, 173, 0]` | 577 | 172 | `[58, 148, 199, 172, 0]` |
| +8s | 323 | 150 | `[153, 1, 19, 148, 2]` | 472 | 149 | `[10, 175, 138, 149, 0]` |
| +9s | 368 | 141 | `[145, 70, 12, 136, 5]` | 506 | 139 | `[121, 166, 80, 136, 3]` |
| **Total (58 s)** | **24,178** | **9,923** | `[11187, 2048, 1020, 9832, 91]` | **34,247** | **10,001** | `[5419, 10916, 7911, 9948, 53]` |

* **Comparison with `results/pair-io-intensive-unix.json` (31 s, producer PID `8765` & consumer PID `8767`):**
  * **Producer:** `9,814` syscalls (`0` errors), histogram `[9747, 16, 5, 0, 46]` (`46` stalls `>=10ms`, `0` in `<10ms`).
  * **Consumer:** `30,031` syscalls (`0` errors), histogram `[9846, 6818, 3379, 9982, 6]` (`9,988` `>=1ms` `fsync()` stalls).
* **What it proves:** Watching both ends of the IPC channel simultaneously exposes **live backpressure** with 1-second lockstep visibility:
  * In **`shm`**, every single second the producer's `>=1ms` count (`223, 294, 312, 287, 287, 298, 321, 173, 150, 141`) mirrors the consumer's `>=1ms` `fsync()` count (`223, 292, 312, 287, 287, 298, 321, 172, 149, 139`) almost **1-to-1** (`9,923` vs. `10,001` overall). Once the 100-slot ring buffer fills up, every `fsync()` stall on the consumer immediately translates into a matching `futex()` (`pthread_cond_wait`) stall on the producer.
  * In **`unix`**, the kernel socket buffer absorbs ~210 updates between stalls, so the producer bursts fast `<10us` `send()` calls and only stalls `1–2` times/s in `>=10ms` (`46` stalls total) whenever the socket buffer fills, proving how IPC buffering shapes backpressure propagation.

---

## 6. Thought Process, Design Decisions & LLM Usage

### 6.1 Engineering Thought Process

We approached the project iteratively in five stages, validating every hypothesis against real kernel measurements on the VM before moving on:

1. **Core eBPF syscall observer first (TODO 1–6):**
   We started by splitting the kernel side ([observer/observer.bpf.c](observer/observer.bpf.c)) and user side ([observer/main.c](observer/main.c)) cleanly:
   - Keying `syscall_start` by full `pid_tgid` rather than `tgid` alone so multi-threaded processes cannot overwrite each other's in-flight timestamps.
   - Using per-CPU maps for counters and histogram buckets to avoid cross-core atomic contention on every syscall.
   - Hooking `sched_process_exit` so terminating threads never leak stale entries in `syscall_start`.
   - Keeping user space simple: reading per-CPU arrays across `libbpf_num_possible_cpus()`, summing into a total struct, and taking per-second deltas (`stats_sub`) so each JSON line describes an isolated 1-second interval.

2. **Running all 18 baselines and questioning every "weird" number:**
   Instead of stopping at raw tables, we cross-checked every surprising result directly against the workload C source code:
   - Why did `cpu-intensive-unix` make only **15 syscalls** while `cpu-intensive-net` made **~9,900**? Inspecting `cpu-intensive/unix-sock/` revealed `writev`/`readv` batching (`IOV_BATCH_LIMIT = 1024`), whereas `net-sock` called `send`/`recv` per integer.
   - Why did `io-intensive` consumers have **~30,000 syscalls** with **33.3% in `1–10ms`**? Inspecting `io-intensive/*/consumer.c` showed `SYNC_INTERVAL = 1` (`write` + `fsync` per update across 10,000 updates), while `printf` stayed block-buffered (~60 flushes) because `run.sh` redirects stdout to `/dev/null`.
   - Why did `market-data-*` and `io-intensive-net-producer` report **0 syscalls**? Because they finish (or fill the kernel loopback socket buffer and exit) before `observer` finishes loading and attaching its tracepoints.

3. **Turning raw JSON-lines into visual evidence (`plot_results.py`):**
   With 18 baseline JSON files, scanning numbers in tables hides temporal patterns (like bursts vs. steady pacing). We built `plot_results.py` to generate time-series, log-scale duration histograms (so single-digit buckets and 10k+ buckets remain visible together), and IPC comparisons, wired to a `Makefile`.

4. **Choosing bonuses that directly answer open questions from the baseline analysis:**
   Each bonus was chosen to prove a specific hypothesis raised by the baseline data:
   - **CPU time & utilization (`tp_btf/sched_switch`):** Baseline syscall counts alone showed `cpu-intensive-shm` doing almost 0 syscalls/s for 38 seconds; adding on-CPU tracking directly proved it was spending **91–98% CPU** in user space, while `io-intensive` consumers spent **>92% off-CPU** waiting on `fsync`.
   - **Multi-process observation (`PERCPU_HASH` + `bonuses/run_pair.sh`):** Baseline single-PID runs suggested `io-intensive-shm` producer stalls were caused by consumer `fsync` backpressure. Refactoring `stats` from a single-PID `.rodata` global + `PERCPU_ARRAY` to a `BPF_MAP_TYPE_PERCPU_HASH` (up to 64 PIDs) let one observer watch both processes simultaneously and prove the 1-to-1 lockstep correlation in real time.
   - **CPU contention scenario (`bonuses/stress_scenario.sh`):** Because `sys_enter → sys_exit` measures wall-clock duration, we hypothesized that CPU oversubscription would inflate syscall tail latency via runqueue delay. Running an idle baseline immediately followed by `stress-ng --cpu $(nproc)` confirmed a **4.9× jump** in `<1ms` syscalls and **13× more** `>=10ms` outliers.

5. **Integration debugging & unifying the workflow:**
   Merging parallel feature branches surfaced real edge cases that we diagnosed and fixed:
   - **Uninterrupted CPU bursts reporting `0.00%`:** Initially, `cpu_time_ns` was only accumulated on `sched_switch` out, so a thread spinning undisturbed across multiple 1-second ticks printed `0.00%` followed by a catch-up spike. We fixed this by storing `{start_ns, tgid}` in `cpu_start` and having `main.c` (`add_inflight_cpu`) fold currently-running slices into each tick while also flushing `cpu_start` on `sched_process_exit`.
   - **Auxiliary JSON files breaking plotting:** Once `pair-*.json` and `stress-*.json` were added to `results/`, `plot_results.py` had to explicitly filter out non-baseline prefixes in `parse_filename()`.
   - **Single entry point:** We expanded `Makefile` into one unified interface (`make all`, `make demo`, `make build`, `make run`, `make run-all`, `make pair`, `make stress`, `make observe`, `make plot`, `make help`) so every feature can be built and reproduced from a single entry point.

---

### 6.2 How We Used LLMs (and Our Train of Thought)

We used an LLM coding assistant as a **pair programmer and eBPF reference**, keeping engineering decisions, verification, and root-cause checks grounded in actual runs on the course VM:

- **eBPF API & verifier guidance:** When extending the observer beyond the starter TODOs—especially switching to `tp_btf/sched_switch` (`BPF_PROG`) and refactoring from a single `.rodata` `target_tgid` to a `BPF_MAP_TYPE_PERCPU_HASH`—we asked the LLM about safe BPF map layouts, `libbpf` per-CPU lookup/update sizing, and verifier-friendly patterns (e.g., pre-populating zeroed per-CPU entries before attach so kernel-side filtering is a single hash lookup).
- **Iterative debugging when measurements looked off:** Rather than accepting generated code blindly, we inspected actual `results/*.json` outputs. For example, noticing the `0.00%` / catch-up spike artifact in `cpu-intensive-shm` prompted us to discuss in-flight slice accounting with the LLM, leading to `struct cpu_slice` + `add_inflight_cpu()` in `main.c` and cleanup in `on_thread_exit`.
- **Tooling & experiment scaffolding:** We used the LLM to accelerate boilerplate around the core C/eBPF work—specifically `plot_results.py` (`matplotlib` layout and log-scale labels), `bonuses/stress_scenario.sh` (clean `trap` teardown and Markdown summary generator), `bonuses/run_pair.sh`, and the unified `Makefile`.
- **Report structuring & data cross-checking:** After collecting all JSON files on the VM, we used the LLM to help aggregate exact numbers from `results/*.json`, verify that our explanations matched the workload source files (`cpu-intensive/`, `io-intensive/`, `market-data/`), and organize the findings clearly in `REPORT.md`. Every claim, table, and command was checked against the actual repository files and executed on the VM.
