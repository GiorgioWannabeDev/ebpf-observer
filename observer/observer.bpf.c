#include "vmlinux.h"
#include <bpf/bpf_helpers.h>
#include <bpf/bpf_tracing.h>
#include "observer.h"

#define NSEC_PER_USEC 1000ULL
#define NSEC_PER_MSEC 1000000ULL

char LICENSE[] SEC("license") = "Dual BSD/GPL";

/* Syscall entry time per thread */
struct {
	__uint(type, BPF_MAP_TYPE_HASH);
	__uint(max_entries, 16384);
	__type(key, __u64);   /* pid_tgid */
	__type(value, __u64); /* entry time, ns */
} syscall_start SEC(".maps");

/*
 * Watched processes & their per-CPU stats, keyed by tgid (user-space PID).
 * User space pre-populates one zeroed entry per target PID before attach:
 * lookup == NULL means the process is not being observed.
 */
struct {
	__uint(type, BPF_MAP_TYPE_PERCPU_HASH);
	__uint(max_entries, MAX_TARGETS);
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
	__u32 tgid = (__u32)(pid_tgid >> 32);

	return bpf_map_lookup_elem(&stats, &tgid);
}

static __always_inline bool is_target(__u64 pid_tgid)
{
	return target_stats(pid_tgid) != NULL;
}

static __always_inline __u32 duration_bucket(__u64 ns)
{
	if (ns < 10 * NSEC_PER_USEC)
		return 0;
	if (ns < 100 * NSEC_PER_USEC)
		return 1;
	if (ns < 1 * NSEC_PER_MSEC)
		return 2;
	if (ns < 10 * NSEC_PER_MSEC)
		return 3;
	return 4;
}

SEC("tracepoint/raw_syscalls/sys_enter")
int on_sys_enter(void *ctx)
{
	__u64 pid_tgid = bpf_get_current_pid_tgid();
	struct syscall_stats *st;
	__u64 ts;

	(void)ctx;
	st = target_stats(pid_tgid);
	if (!st)
		return 0;

	ts = bpf_ktime_get_ns();
	if (bpf_map_update_elem(&syscall_start, &pid_tgid, &ts, BPF_ANY) != 0)
		st->start_failures++;

	return 0;
}

SEC("tracepoint/raw_syscalls/sys_exit")
int on_sys_exit(struct trace_event_raw_sys_exit *ctx)
{
	__u64 pid_tgid = bpf_get_current_pid_tgid();
	struct syscall_stats *st;
	__u64 *start;
	__u64 start_ns, now, delta;
	__u32 bucket;

	st = target_stats(pid_tgid);
	if (!st)
		return 0;

	start = bpf_map_lookup_elem(&syscall_start, &pid_tgid);
	if (!start) {
		st->unmatched_exits++;
		return 0;
	}

	start_ns = *start;
	bpf_map_delete_elem(&syscall_start, &pid_tgid);

	now = bpf_ktime_get_ns();
	delta = now > start_ns ? now - start_ns : 0;

	bucket = duration_bucket(delta);
	if (bucket < SYSCALL_HIST_BUCKETS)
		st->duration_hist[bucket]++;

	if (ctx->ret < 0)
		st->errors++;

	return 0;
}

SEC("tracepoint/sched/sched_process_exit")
int on_thread_exit(void *ctx)
{
	__u64 pid_tgid = bpf_get_current_pid_tgid();
	__u32 tid;

	(void)ctx;
	if (!is_target(pid_tgid))
		return 0;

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