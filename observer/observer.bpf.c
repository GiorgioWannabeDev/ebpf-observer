#include "vmlinux.h"
#include <bpf/bpf_helpers.h>
#include <bpf/bpf_tracing.h>
#include "observer.h"

#define NSEC_PER_USEC 1000ULL
#define NSEC_PER_MSEC 1000000ULL

char LICENSE[] SEC("license") = "Dual BSD/GPL";

const volatile __u32 target_tgid;

/* Syscall entry time per thread */
struct {
	__uint(type, BPF_MAP_TYPE_HASH);
	__uint(max_entries, 16384);
	__type(key, __u64);   /* pid_tgid */
	__type(value, __u64); /* entry time, ns */
} syscall_start SEC(".maps");

struct {
	__uint(type, BPF_MAP_TYPE_PERCPU_ARRAY);
	__uint(max_entries, 1);
	__type(key, __u32);
	__type(value, struct syscall_stats);
} stats SEC(".maps");

/* On-CPU start time per thread */
struct {
	__uint(type, BPF_MAP_TYPE_HASH);
	__uint(max_entries, 16384);
	__type(key, __u32);   /* kernel tid */
	__type(value, __u64); /* sched-in time, ns */
} cpu_start SEC(".maps");

static __always_inline bool is_target(__u64 pid_tgid)
{
	return (pid_tgid >> 32) == target_tgid;
}

static __always_inline struct syscall_stats *this_cpu_stats(void)
{
	__u32 zero = 0;

	return bpf_map_lookup_elem(&stats, &zero);
}

static __always_inline __u32 duration_bucket(__u64 ns)
{
	/* TODO 1: Map ns to a bucket: <10us, <100us, <1ms, <10ms, >=10ms. */
	if (ns < 10 * NSEC_PER_USEC)
		return 0;
	if (ns < 100 * NSEC_PER_USEC)
		return 1;
	if (ns < NSEC_PER_MSEC)
		return 2;
	if (ns < 10 * NSEC_PER_MSEC)
		return 3;
	return 4;
}

SEC("tracepoint/raw_syscalls/sys_enter")
int on_sys_enter(void *ctx)
{
	/*
	 * TODO 2: If the current thread belongs to target_tgid, store the
	 * entry timestamp (bpf_ktime_get_ns()) in syscall_start, keyed by
	 * pid_tgid. Increment start_failures if the update fails.
	 */
	__u64 pid_tgid = bpf_get_current_pid_tgid();
	__u64 ts;

	(void)ctx;
	if (!is_target(pid_tgid))
		return 0;

	ts = bpf_ktime_get_ns();
	if (bpf_map_update_elem(&syscall_start, &pid_tgid, &ts, BPF_ANY) != 0) {
		struct syscall_stats *st = this_cpu_stats();

		// eBPF require a null check
		if (st)
			st->start_failures++;
	}
	return 0;
}

SEC("tracepoint/raw_syscalls/sys_exit")
int on_sys_exit(struct trace_event_raw_sys_exit *ctx)
{
	/*
	 * TODO 3: For target threads:
	 *  - look up the entry timestamp; if missing, increment unmatched_exits
	 *  - compute the duration, delete the entry from syscall_start
	 *  - increment the matching duration_hist bucket
	 *  - increment errors if ctx->ret < 0
	 */
	__u64 pid_tgid = bpf_get_current_pid_tgid();
	__u64 now, dur;
	__u32 bucket;

	// Check if this is the target thread
	if (!is_target(pid_tgid)) {
		return 0;
	}

	struct syscall_stats *st = this_cpu_stats();
	// eBPF require a null check
	if (!st) {
		return 0;
	}
	
	__u64 *start = bpf_map_lookup_elem(&syscall_start, &pid_tgid);
	if (!start) {
		st->unmatched_exits++;
		return 0;
	}

	now = bpf_ktime_get_ns();
	if (now > *start) {
		dur = now - *start;
	} else {
		dur = 0;
	}

	bpf_map_delete_elem(&syscall_start, &pid_tgid);

	bucket = duration_bucket(dur);
	if (bucket < SYSCALL_HIST_BUCKETS) {
		st->duration_hist[bucket]++;
	}
	
	if (ctx->ret < 0) {
		st->errors++;
	}
	
	return 0;
}

SEC("tracepoint/sched/sched_process_exit")
int on_thread_exit(void *ctx)
{
	/* TODO 4: Remove the exiting target thread's entry from syscall_start. */
	(void) ctx;

	__u64 pid_tgid = bpf_get_current_pid_tgid();
	__u32 tid;

	if (!is_target(pid_tgid)) {
		return 0;
	}

	bpf_map_delete_elem(&syscall_start, &pid_tgid);
	tid = (__u32)pid_tgid;
	bpf_map_delete_elem(&cpu_start, &tid);

	return 0;
}

SEC("tp_btf/sched_switch")
int BPF_PROG(on_sched_switch, bool preempt,
	     struct task_struct *prev, struct task_struct *next)
{
	__u32 prev_tgid = prev->tgid;
	__u32 next_tgid = next->tgid;
	__u64 now;

	(void)preempt;
	if (prev_tgid != target_tgid && next_tgid != target_tgid)
		return 0;

	now = bpf_ktime_get_ns();

	if (prev_tgid == target_tgid) {
		__u32 prev_tid = prev->pid;
		__u64 *start = bpf_map_lookup_elem(&cpu_start, &prev_tid);

		if (start) {
			__u64 dur = now > *start ? now - *start : 0;
			struct syscall_stats *st = this_cpu_stats();

			bpf_map_delete_elem(&cpu_start, &prev_tid);
			if (st)
				st->cpu_time_ns += dur;
		}
	}

	if (next_tgid == target_tgid) {
		__u32 next_tid = next->pid;

		bpf_map_update_elem(&cpu_start, &next_tid, &now, BPF_ANY);
	}

	return 0;
}
