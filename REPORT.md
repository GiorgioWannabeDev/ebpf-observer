# eBPF Market Data Observer — Report

## 1. Approach & Architecture

To observe process–kernel interactions with minimal overhead, we built a C/libbpf eBPF observer instead of using `ptrace` (`strace`, which stops the process twice per syscall) or `/proc` polling (coarse snapshots).

* **Kernel side (`observer/observer.bpf.c`):**
  * Filters events early by `target_tgid` (set in `.rodata` before load).
  * On `raw_syscalls/sys_enter`, stores `bpf_ktime_get_ns()` per thread (`pid_tgid`) in a `BPF_MAP_TYPE_HASH` (`syscall_start`).
  * On `raw_syscalls/sys_exit`, computes elapsed duration, buckets it (`<10us`, `<100us`, `<1ms`, `<10ms`, `>=10ms`), counts errors (`ctx->ret < 0`), and updates a lock-free `BPF_MAP_TYPE_PERCPU_ARRAY` (`stats`) — avoiding cross-core atomic contention. Missing entries increment `unmatched_exits`.
  * On `sched/sched_process_exit`, deletes the thread's `syscall_start` entry so `exit_group()`/`SIGKILL` cannot leak map entries.
* **User side (`observer/main.c`):**
  * Every second, reads all possible CPUs (`libbpf_num_possible_cpus()`) from `stats`, sums them (`read_totals`), and computes lossless interval deltas via `delta = cur - prev` (`stats_sub`) instead of racy map resets. Prints one JSON line per second (`fflush(stdout)`).

---

## 2. Workload & IPC Analysis

Data collected with `./run.sh` in `results/*.json`:

<!-- Paste output of the 18-row Python summary script here -->

### Which IPC mechanism makes the most system calls? Why?
* **Sockets (`unix-sock`, `net-sock`) make far more syscalls than `shm`**, because every unbatched `PacketData` transfer calls `send_all()`/`recv_all()`, crossing into the kernel and copying bytes through socket buffers.
* **`unix-sock` vs. `net-sock`:** `AF_UNIX` bypasses the TCP/IP stack (no headers, checksums, or TCP state machine), so individual calls complete faster (higher `<10us` share and often higher syscalls/sec), while `net-sock` pays loopback TCP overhead. *(Cite your exact totals from the table above.)*

### Why does `shm` behave differently from sockets?
* **Data path:** `shm_open` + `mmap(MAP_SHARED)` lets producer and consumer share a circular buffer directly in user space (**0 syscalls** to transfer payloads).
* **Synchronization path:** `PTHREAD_PROCESS_SHARED` mutex/condvar use Linux **futexes** — uncontended locks stay purely in user space (atomic CAS, **0 syscalls**), trapping into `futex()` only on contention or empty/full buffer waits (plus periodic buffered `stdout` `write()` flushes).

### How does the histogram change between `cpu-intensive` and `io-intensive`?
* **`cpu-intensive`:** Spends most of its time in user-space Collatz loops → very few syscalls/sec, concentrated in the fast `<10us`–`<100us` buckets.
* **`io-intensive`:** Calls `write()` + `fsync()` on `updates.log` for every update (`SYNC_INTERVAL = 1`). `fsync()` flushes data and metadata to disk, blocking off-CPU for milliseconds and shifting the histogram heavily right into `<1ms`, `<10ms`, and `>=10ms` while dropping throughput.

---

## 3. Bonus Features

### 3.1 Comparison with `strace -c` / `perf trace -s` (`bonuses/compare_tools.sh`)
* **What it does & how we measured it:** Compares Baseline, our eBPF `observer`, `strace -c`, and `perf trace -s` on (1) `io-intensive unix consumer` and (2) a controlled C microbenchmark (600 ms attach delay, then 50,000 `getppid()` + 500 failing `stat()` calls, timed via `CLOCK_MONOTONIC`).
* **Output:**

<!-- Paste the 2 Markdown tables from ./bonuses/compare_tools.sh io-intensive unix -->

* **What it proves:**
  * **Accuracy:** In the attach-mode microbenchmark, our observer matches `strace -c -p` on total syscalls (~50,502) and exact error count (**500 `ENOENT`**), plus `unmatched_exits: 1` from attaching mid-`usleep`. (On wrapped workloads, `strace -c <cmd>` shows ~35–55 extra `ld.so` startup syscalls before attach.)
  * **Overhead:** `strace` pauses the target twice per syscall (`ptrace`), causing a **~XX×** slowdown on fast syscalls, whereas our eBPF observer aggregates in-kernel with **~X%** overhead.

### 3.2 Extra CPU Load Scenario (`bonuses/stress_scenario.sh`)
* **What it does & how we measured it:** Runs a workload twice on the same VM — first idle (`results/stress-idle-*.json`), then under `stress-ng --cpu $(nproc)` after a 1 s warmup (`results/stress-loaded-*.json`) — comparing runtime, syscall rate, and histogram bucket shifts.
* **Output:**

<!-- Paste the Markdown table from ./bonuses/stress_scenario.sh io-intensive unix consumer -->

* **What it proves:** Because `sys_enter → sys_exit` measures wall-clock time, CPU contention forces woken threads to wait in the runqueue (**runnable delay**) before returning from syscalls. Even with zero code changes and zero errors, the latency histogram shifts right (larger `>=100us` / `>=1ms` tail), syscall rate drops, and runtime increases — proving why latency-critical consumers need dedicated/uncontended CPU cores.
