#include <errno.h>
#include <limits.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <linux/bpf.h>
#include <linux/types.h>
#include <bpf/libbpf.h>

#include "observer.h"
#include "observer.skel.h"

#define SAMPLE_INTERVAL_SEC 1

struct target_proc {
	pid_t pid;
	struct syscall_stats prev;
	__u64 prev_cpu_ns;
};

static volatile sig_atomic_t stopping;

static void on_signal(int sign)
{
	(void)sign;
	stopping = 1;
}

static int parse_pid(const char *str, pid_t *pid)
{
	char *end;
	long val;

	errno = 0;
	val = strtol(str, &end, 10);
	if (errno || end == str || *end || val <= 0 || val > INT_MAX)
		return -1;

	*pid = (pid_t)val;
	return 0;
}

static void stats_add(struct syscall_stats *dst,
		      const struct syscall_stats *src)
{
	int b;

	for (b = 0; b < SYSCALL_HIST_BUCKETS; b++)
		dst->duration_hist[b] += src->duration_hist[b];

	dst->errors += src->errors;
	dst->unmatched_exits += src->unmatched_exits;
	dst->start_failures += src->start_failures;
	dst->cpu_time_ns += src->cpu_time_ns;
}

static void stats_sub(struct syscall_stats *dst,
		      const struct syscall_stats *src)
{
	int b;

	for (b = 0; b < SYSCALL_HIST_BUCKETS; b++)
		dst->duration_hist[b] -= src->duration_hist[b];

	dst->errors -= src->errors;
	dst->unmatched_exits -= src->unmatched_exits;
	dst->start_failures -= src->start_failures;
	dst->cpu_time_ns -= src->cpu_time_ns;
}

static int read_totals(const struct bpf_map *map, __u32 tgid,
		       struct syscall_stats *percpu, int ncpus,
		       struct syscall_stats *total)
{
	int cpu;
	int err;

	memset(total, 0, sizeof(*total));
	err = bpf_map__lookup_elem(map, &tgid, sizeof(tgid),
				   percpu, (size_t)ncpus * sizeof(*percpu), 0);
	if (err)
		return err;

	for (cpu = 0; cpu < ncpus; cpu++)
		stats_add(total, &percpu[cpu]);

	return 0;
}

static __u64 monotonic_ns(void)
{
	struct timespec ts;

	if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0)
		return 0;

	return (__u64)ts.tv_sec * 1000000000ULL + (__u64)ts.tv_nsec;
}

static void add_inflight_cpu(const struct bpf_map *cpu_start_map, __u64 now_ns,
			     const struct target_proc *targets, int ntargets,
			     __u64 *inflight_ns)
{
	__u32 key, next_key;
	const __u32 *cur_key = NULL;
	int i;

	memset(inflight_ns, 0, (size_t)ntargets * sizeof(*inflight_ns));

	while (bpf_map__get_next_key(cpu_start_map, cur_key, &next_key,
				     sizeof(next_key)) == 0) {
		struct cpu_slice slice;

		if (bpf_map__lookup_elem(cpu_start_map, &next_key,
					 sizeof(next_key), &slice,
					 sizeof(slice), 0) == 0 &&
		    now_ns > slice.start_ns) {
			for (i = 0; i < ntargets; i++) {
				if ((__u32)targets[i].pid == slice.tgid) {
					inflight_ns[i] += now_ns - slice.start_ns;
					break;
				}
			}
		}
		key = next_key;
		cur_key = &key;
	}
}

static void print_sample(time_t ts, pid_t pid, const struct syscall_stats *s,
			 __u64 cpu_time_ms, double cpu_percent)
{
	unsigned long long calls = 0;
	int b;

	for (b = 0; b < SYSCALL_HIST_BUCKETS; b++)
		calls += s->duration_hist[b];

	printf("{\"timestamp\":%lld,\"pid\":%d", (long long)ts, pid);
	printf(",\"syscall_count\":%llu", calls);
	printf(",\"syscall_errors\":%llu", (unsigned long long)s->errors);
	printf(",\"unmatched_exits\":%llu",
	       (unsigned long long)s->unmatched_exits);
	printf(",\"start_failures\":%llu",
	       (unsigned long long)s->start_failures);
	printf(",\"syscall_duration_histogram\":[");
	for (b = 0; b < SYSCALL_HIST_BUCKETS; b++)
		printf("%s%llu", b ? "," : "",
		       (unsigned long long)s->duration_hist[b]);
	printf("]");
	printf(",\"cpu_time_ms\":%llu", (unsigned long long)cpu_time_ms);
	printf(",\"cpu_percent\":%.2f", cpu_percent);
	printf("}\n");
	fflush(stdout);
}

int main(int argc, char **argv)
{
	struct target_proc targets[MAX_TARGETS];
	struct syscall_stats cur[MAX_TARGETS];
	struct syscall_stats delta;
	struct syscall_stats *percpu = NULL;
	struct observer_bpf *skel = NULL;
	__u64 prev_ns, now_ns, wall_ns;
	int ntargets = 0;
	int ret = 1;
	int ncpus;
	int i, j;
	int err;

	if (argc < 2) {
		fprintf(stderr, "Usage: %s PID [PID ...]\n", argv[0]);
		return 1;
	}

	for (i = 1; i < argc; i++) {
		pid_t pid;
		int dup = 0;

		if (parse_pid(argv[i], &pid)) {
			fprintf(stderr, "Invalid PID: %s\n", argv[i]);
			return 1;
		}
		for (j = 0; j < ntargets; j++) {
			if (targets[j].pid == pid) {
				dup = 1;
				break;
			}
		}
		if (dup)
			continue;

		if (ntargets >= MAX_TARGETS) {
			fprintf(stderr, "Too many PIDs (max %d)\n",
				MAX_TARGETS);
			return 1;
		}
		targets[ntargets].pid = pid;
		memset(&targets[ntargets].prev, 0,
		       sizeof(targets[ntargets].prev));
		targets[ntargets].prev_cpu_ns = 0;
		ntargets++;
	}

	ncpus = libbpf_num_possible_cpus();
	if (ncpus <= 0) {
		fprintf(stderr, "Cannot determine CPU count: %s\n",
			strerror(-ncpus));
		return 1;
	}

	percpu = calloc(ncpus, sizeof(*percpu));
	if (!percpu) {
		perror("calloc");
		goto out;
	}

	skel = observer_bpf__open();
	if (!skel) {
		fprintf(stderr, "Failed to open BPF object\n");
		goto out;
	}

	err = observer_bpf__load(skel);
	if (err) {
		fprintf(stderr, "Failed to load BPF programs: %s\n",
			strerror(-err));
		goto out;
	}

	/* Pre-populate stats map with zeroed per-CPU entries for each target. */
	for (i = 0; i < ntargets; i++) {
		__u32 tgid = (__u32)targets[i].pid;

		err = bpf_map__update_elem(skel->maps.stats, &tgid,
					   sizeof(tgid), percpu,
					   (size_t)ncpus * sizeof(*percpu),
					   BPF_ANY);
		if (err) {
			fprintf(stderr, "Failed to register PID %d: %s\n",
				targets[i].pid, strerror(-err));
			goto out;
		}
	}

	err = observer_bpf__attach(skel);
	if (err) {
		fprintf(stderr, "Failed to attach BPF programs: %s\n",
			strerror(-err));
		goto out;
	}

	signal(SIGINT, on_signal);
	signal(SIGTERM, on_signal);
	fprintf(stderr, "Watching %d PID(s):", ntargets);
	for (i = 0; i < ntargets; i++)
		fprintf(stderr, " %d", targets[i].pid);
	fprintf(stderr, "; Ctrl-C to stop.\n");

	prev_ns = monotonic_ns();
	while (!stopping) {
		__u64 inflight_ns[MAX_TARGETS];
		time_t ts;

		sleep(SAMPLE_INTERVAL_SEC);
		if (stopping)
			break; /* don't emit a partial interval */

		ts = time(NULL);
		for (i = 0; i < ntargets; i++) {
			err = read_totals(skel->maps.stats,
					  (__u32)targets[i].pid,
					  percpu, ncpus, &cur[i]);
			if (err) {
				fprintf(stderr,
					"Failed to read stats for PID %d: %s\n",
					targets[i].pid, strerror(-err));
				goto out;
			}
		}

		now_ns = monotonic_ns();
		wall_ns = now_ns > prev_ns ? now_ns - prev_ns : 0;
		prev_ns = now_ns;

		add_inflight_cpu(skel->maps.cpu_start, now_ns,
				 targets, ntargets, inflight_ns);

		for (i = 0; i < ntargets; i++) {
			__u64 effective_cpu_ns;
			__u64 delta_cpu_ns;
			__u64 cpu_time_ms;
			double cpu_percent;

			delta = cur[i];
			stats_sub(&delta, &targets[i].prev);
			targets[i].prev = cur[i];

			effective_cpu_ns = cur[i].cpu_time_ns + inflight_ns[i];
			if (effective_cpu_ns > targets[i].prev_cpu_ns) {
				delta_cpu_ns = effective_cpu_ns -
					       targets[i].prev_cpu_ns;
				targets[i].prev_cpu_ns = effective_cpu_ns;
			} else {
				delta_cpu_ns = 0;
			}

			cpu_time_ms = targets[i].prev_cpu_ns / 1000000ULL;
			cpu_percent = wall_ns ?
				(double)delta_cpu_ns / (double)wall_ns * 100.0 :
				0.0;

			print_sample(ts, targets[i].pid, &delta,
				     cpu_time_ms, cpu_percent);
		}
	}
	ret = 0;

out:
	observer_bpf__destroy(skel);
	free(percpu);
	return ret;
}
