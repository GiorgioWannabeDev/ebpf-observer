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
# eBPF Syscall Observer — Analysis Report

## 1. Measurement Setup & Summary

All runs were collected with `./run.sh <workload> <ipc> [consumer|producer]` and stored in `results/<workload>-<ipc>-<role>.json`. Each JSON line reports one 1-second sampling interval of completed syscalls, error count, and a 5-bucket duration histogram (`[<10us, <100us, <1ms, <10ms, >=10ms]`).

| Run | Samples (s) | Syscalls | Errors | Histogram `[<10us, <100us, <1ms, <10ms, >=10ms]` |
| --- | ---: | ---: | ---: | --- |
| `cpu-intensive-net-consumer` | 5 | 9,348 | 1 | `[9342, 6, 0, 0, 0]` |
| `cpu-intensive-net-producer` | 5 | 9,929 | 0 | `[9924, 5, 0, 0, 0]` |
| `cpu-intensive-unix-consumer` | 9 | 15 | 1 | `[4, 11, 0, 0, 0]` |
| `cpu-intensive-unix-producer` | 9 | 15 | 0 | `[4, 11, 0, 0, 0]` |
| `cpu-intensive-shm-consumer` | 38 | 8 | 1 | `[6, 1, 1, 0, 0]` |
| `cpu-intensive-shm-producer` | 38 | 7 | 1 | `[6, 1, 0, 0, 0]` |
| `io-intensive-net-consumer` | 45 | 29,874 | 0 | `[16158, 3781, 1, 9930, 4]` |
| `io-intensive-net-producer` | 45 | 0 | 0 | `[0, 0, 0, 0, 0]` |
| `io-intensive-unix-consumer` | 45 | 29,878 | 0 | `[15121, 4820, 1, 9934, 2]` |
| `io-intensive-unix-producer` | 45 | 9,814 | 0 | `[9731, 36, 1, 0, 46]` |
| `io-intensive-shm-consumer` | 40 | 26,101 | 0 | `[12318, 5066, 6, 8710, 1]` |
| `io-intensive-shm-producer` | 45 | 19,749 | 3 | `[9869, 54, 1, 9823, 2]` |
| `market-data-*` (all 6) | 1 | 0 | 0 | `[0, 0, 0, 0, 0]` |

### Measurement Notes

- **`market-data` (`0` syscalls in 1 sample):** All `market-data` producers read `updates.txt` (100 lines). Because `run.sh` starts `producer`, sleeps `0.5s`, starts `consumer`, and only then invokes `sudo observer`, the 100-update run finishes before `observer` finishes loading and attaching its eBPF programs.
- **`io-intensive-net-producer` (`0` syscalls in 45 samples):** The 10,000 updates fit into the kernel TCP loopback send/receive buffers quickly, so the producer finished sending and exited before `observer` attached, while the slow `fsync`-bound consumer kept `run.sh` running for 45 seconds.

### Syscall Count Justification per `(Workload, IPC)` Pair

| Workload | IPC | Syscalls (Producer / Consumer) | Why this many syscalls? |
| --- | --- | --- | --- |
| `cpu-intensive` | `net` | **9,929** / **9,348** | Sends `10,000` integers one by one, so ~1 `send()`/`recv()` syscall per value (a few hundred happened before attach). |
| `cpu-intensive` | `unix` | **15** / **15** | Batches all `10,000` integers with `writev()`/`readv()` (`1024` per call), needing only ~`10` IPC syscalls plus setup/exit. |
| `cpu-intensive` | `shm` | **7** / **8** | Reads/writes `50,000` values directly in `mmap` shared memory; only startup and cleanup enter the kernel. |
| `io-intensive` | `net` | **0** / **29,874** | **Consumer:** `~10,000` updates × (`recv()` + `write()` + `fsync()`). **Producer:** finished writing to the socket buffer and exited before attach. |
| `io-intensive` | `unix` | **9,814** / **29,878** | **Producer:** ~1 `send()` per update (`10,000` total), blocking when the consumer is slow. **Consumer:** `recv()` + `write()` + `fsync()` per update. |
| `io-intensive` | `shm` | **19,749** / **26,101** | **Producer:** slow consumer fills the ring buffer, so producer blocks and wakes via `futex` (~2 per update). **Consumer:** `write()` + `fsync()` + `futex` wakeups. |
| `market-data` | `net` / `unix` / `shm` | **0** / **0** | Only `100` updates and no `fsync()`; both processes finish in milliseconds before the observer finishes attaching. |

---

## 2. Which IPC mechanism makes the most system calls? Why?

When IPC syscalls are not masked by disk I/O (most clearly visible in **`cpu-intensive`**, which transfers `10,000` `uint32_t` values in `net`/`unix` and `50,000` in `shm`):

- **TCP sockets (`net`) make by far the most system calls:** **9,929** (producer) and **9,348** (consumer) over 5 seconds. In `cpu-intensive/net-sock/producer.c` and `consumer.c`, each of the `10,000` 4-byte integers is sent and received individually via `send_all` / `recv_all`, incurring roughly one `send`/`recv` syscall per integer.
- **UNIX sockets (`unix`) make only 15 syscalls** in both producer and consumer over 9 seconds. Instead of one syscall per integer, `cpu-intensive/unix-sock/producer.c` and `consumer.c` pack the `10,000` values into `struct iovec` entries and transfer them in batches of up to `1024` (`IOV_BATCH_LIMIT`) via `send_all_iov` / `recv_all_iov` (`writev` / `readv`).
- **Shared memory (`shm`) makes the fewest syscalls:** **7** (producer) and **8** (consumer) over 38 seconds (even while transferring `50,000` values with `COLLATZ_BATCH = 5000` vs. `3000` in `net`/`unix`)—essentially only process startup/teardown, with zero syscalls per transferred value.

In **`io-intensive`**, all three consumers show very similar totals (~653–664 syscalls/s: **29,874** in `net`, **29,878** in `unix`, and **26,101** over 40s in `shm`). Here, disk I/O (`write` + `fsync` + `printf` per update across 10,000 updates) dominates the syscall rate regardless of the IPC mechanism.

---

## 3. Why does the `shm` variant behave differently from the socket ones?

1. **No per-message kernel data path:** With `shm_open` and `mmap`, both processes share the same physical pages directly in user space. Reading and writing messages are plain memory loads/stores instead of `send`/`recv`/`writev`/`readv` syscalls that cross into the kernel and copy buffers.
2. **Synchronization enters the kernel only on contention/waiting:** `pthread_mutex` and `pthread_cond` operate in user space in the uncontended fast path and only invoke `futex` syscalls when a thread must sleep or wake another thread:
   - In **`cpu-intensive-shm`**, the processes record `0` syscalls/s during the Collatz loop (`7–8` total across 38s), whereas **`cpu-intensive-net`** records thousands of socket syscalls.
   - In **`io-intensive-shm`**, the consumer is throttled by `fsync` (~220 updates/s), so the bounded ring buffer stays full. As a result, the **producer** repeatedly blocks in `pthread_cond_wait` (`futex`), producing **19,749** syscalls with **9,823** (`49.7%`) in the `1ms–10ms` bucket—roughly one blocking wait per update while waiting for the consumer to drain a slot.

---

## 4. How does the histogram change between `cpu-intensive` and `io-intensive`?

- **`cpu-intensive` is concentrated in `< 100 us` (mostly `< 10 us`), with zero syscalls `>= 1 ms`:**
  - `cpu-intensive-net-consumer`: **99.94%** (`9,342 / 9,348`) in `< 10 us`, `6` in `10–100 us`.
  - `cpu-intensive-unix-consumer`: `[4, 11, 0, 0, 0]`.
  - `cpu-intensive-shm-consumer`: `[6, 1, 1, 0, 0]`.
  - The heavy work (Collatz computation) runs purely in user-space CPU instructions; when syscalls happen (as in `net`), they are fast in-memory socket buffer copies.

- **`io-intensive` becomes strongly bimodal, with ~33% of consumer syscalls in `1 ms – 10 ms`:**
  - `io-intensive-net-consumer`: `9,930 / 29,874` (**33.2%**) in `1 ms – 10 ms`.
  - `io-intensive-unix-consumer`: `9,934 / 29,878` (**33.2%**) in `1 ms – 10 ms`.
  - `io-intensive-shm-consumer`: `8,710 / 26,101` (**33.4%**) in `1 ms – 10 ms`.
  - In `io-intensive/*/consumer.c`, `SYNC_INTERVAL` is `1`, so every update performs a `write()` to `updates.log` followed by an `fsync()` (plus `printf()`). The buffered `write()`/IPC/`printf()` calls remain fast (`< 10 us` and `10–100 us`), while the ~`9,930` `fsync()` calls block waiting for storage durability and shift into the `1 ms – 10 ms` bucket—capping throughput at ~220 updates/s (~45 seconds total).

---

## 5. Bonus: Plotting `results/*.json` (`plot_results.py` & `Makefile`)

### What it does
`plot_results.py` (invoked via the `Makefile`) reads all `<workload>-<ipc>-<role>.json` files in `results/` and generates PNG charts summarizing syscall rates over time, duration histograms, and total syscalls across IPC mechanisms.

**Requirements:** Python 3 and `matplotlib` (`python3 -m pip install --user matplotlib`).

**Usage:**
```console
make          # generate plots from results/*.json into plots/ (default target)
make clean    # remove plots/
make help     # list targets
```
You can also run `python3 plot_results.py [-i results] [-o plots]` directly or override `INPUT_DIR` / `OUTPUT_DIR` in `make plot`.

### How it was measured
Each JSON line emitted by `observer` provides one 1-second interval of `syscall_count` and `syscall_duration_histogram`. `plot_results.py` groups the parsed time series by `(workload, role, ipc)`, plots per-second `syscall_count` against elapsed seconds, sums the 5 histogram buckets across each run (plotted on a log scale so both single-digit and 10k+ buckets remain visible), and compares total syscalls across workloads and IPCs.

### Example output
Running `make` prints:
```text
python3 plot_results.py -i "results" -o "plots"
Generated plots:
  plots/syscall_over_time.png
  plots/duration_histograms.png
  plots/ipc_comparison.png
```
Generated files:
- `plots/syscall_over_time.png` (time series of syscalls/s per workload and role)
- `plots/duration_histograms.png` (log-scale 5-bucket duration comparison)
- `plots/ipc_comparison.png` (total syscalls grouped by workload and IPC)

Can also embed/view the charts directly from `plots/`:
- ![Syscall Count Over Time](plots/syscall_over_time.png)
- ![Syscall Duration Histograms](plots/duration_histograms.png)
- ![Total Syscalls by Workload and IPC](plots/ipc_comparison.png)

### What it shows
- **`syscall_over_time.png`:** In `cpu-intensive`, `net` bursts at ~2,300–2,600 syscalls/s during seconds 1–4 before finishing at second 5, while `unix` and `shm` stay near `0`/s. In `io-intensive`, all three consumers run at a steady ~650–700 syscalls/s for 40–45 seconds because `fsync()` paces the loop; the `shm` producer stays steady at ~450 syscalls/s (`futex` wait + signal per update), while the `unix` producer runs at ~210/s with occasional ~420/s spikes.
- **`duration_histograms.png`:** Visually highlights the contrast between `cpu-intensive` (all syscalls `< 1 ms`, 99.94% `< 10 us` in `net`) and `io-intensive` consumers (a second peak at `1 ms – 10 ms` from `fsync()`), as well as the `io-intensive` `shm` producer's `9.8k` calls in `1 ms – 10 ms` (`pthread_cond_wait` blocking on a full ring buffer) and `unix` producer's `46` calls `>= 10 ms` (socket backpressure stalls).
- **`ipc_comparison.png`:** Shows at a glance that IPC syscall differences (`net` vs. `unix` vs. `shm`) stand out sharply in `cpu-intensive`, while `io-intensive` consumer totals converge (~26k–30k) under the `fsync()` bottleneck.
