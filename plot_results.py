#!/usr/bin/env python3
"""Plot eBPF observer JSON results from results/*.json into PNG charts."""

import argparse
from collections import defaultdict
import glob
import json
import os

import matplotlib
matplotlib.use("Agg")
import matplotlib.pyplot as plt
import matplotlib.ticker as ticker

BUCKET_LABELS = ["<10us", "<100us", "<1ms", "<10ms", ">=10ms"]
IPC_ORDER = ["shm", "unix", "net"]
IPC_COLORS = {"shm": "#2ca02c", "unix": "#1f77b4", "net": "#d62728"}
ROLE_ORDER = ["consumer", "producer"]


def parse_filename(path):
    """Extract (workload, ipc, role) from <workload>-<ipc>-<role>.json.

    Returns None for auxiliary bonus outputs (e.g. pair-*.json, stress-*.json).
    """
    stem = os.path.splitext(os.path.basename(path))[0]
    if stem.startswith(("pair-", "stress-")):
        return None
    parts = stem.rsplit("-", 2)
    if len(parts) == 3 and parts[1] in IPC_ORDER and parts[2] in ROLE_ORDER:
        return parts[0], parts[1], parts[2]
    return None


def load_results(input_dir):
    """Load all standard JSON-line files from input_dir grouped by (workload, role, ipc)."""
    data = defaultdict(dict)
    for path in sorted(glob.glob(os.path.join(input_dir, "*.json"))):
        parsed = parse_filename(path)
        if parsed is None:
            continue
        workload, ipc, role = parsed
        with open(path, encoding="utf-8") as fh:
            rows = [json.loads(line) for line in fh if line.strip()]
        if not rows:
            continue
        hist_totals = [
            sum(row["syscall_duration_histogram"][i] for row in rows)
            for i in range(len(BUCKET_LABELS))
        ]
        data[(workload, role)][ipc] = {
            "rows": rows,
            "counts": [row["syscall_count"] for row in rows],
            "errors": [row["syscall_errors"] for row in rows],
            "total_calls": sum(row["syscall_count"] for row in rows),
            "total_errors": sum(row["syscall_errors"] for row in rows),
            "hist": hist_totals,
        }
    return data


def ordered_keys(data):
    """Return sorted workloads and roles present in data."""
    workloads = sorted({w for w, _ in data})
    roles = sorted(
        {r for _, r in data},
        key=lambda r: (ROLE_ORDER.index(r) if r in ROLE_ORDER else 99, r),
    )
    return workloads, roles


def ordered_ipcs(ipc_map):
    """Return IPC names in canonical order."""
    return sorted(
        ipc_map,
        key=lambda k: (IPC_ORDER.index(k) if k in IPC_ORDER else 99, k),
    )


def format_count(val):
    """Format large integer counts compactly for bar labels."""
    if val >= 1000:
        return f"{val / 1000:.1f}k"
    return str(val)


def plot_over_time(data, workloads, roles, out_path):
    """Plot per-second syscall_count over elapsed time for each run."""
    fig, axes = plt.subplots(
        len(workloads),
        len(roles),
        figsize=(6.2 * len(roles), 3.6 * len(workloads)),
        squeeze=False,
    )

    for i, workload in enumerate(workloads):
        for j, role in enumerate(roles):
            ax = axes[i][j]
            ipc_map = data.get((workload, role), {})
            for ipc in ordered_ipcs(ipc_map):
                counts = ipc_map[ipc]["counts"]
                xs = list(range(1, len(counts) + 1))
                color = IPC_COLORS.get(ipc)
                ax.plot(
                    xs,
                    counts,
                    label=ipc,
                    color=color,
                    marker="o" if len(xs) <= 10 else None,
                    markersize=4,
                    linewidth=1.8,
                )
            ax.set_title(f"{workload} ({role})")
            ax.set_xlabel("Elapsed time (s)")
            ax.set_ylabel("Syscalls / sec")
            ax.xaxis.set_major_locator(ticker.MaxNLocator(integer=True))
            ax.set_ylim(bottom=-max(ax.get_ylim()[1] * 0.03, 0.05))
            ax.grid(True, linestyle="--", alpha=0.35)
            ax.yaxis.set_major_formatter(ticker.StrMethodFormatter("{x:,.0f}"))
            if ipc_map:
                ax.legend(title="IPC", fontsize=8, title_fontsize=8)

    fig.suptitle("Syscall Count Over Time", fontsize=14, fontweight="bold")
    fig.tight_layout(rect=[0, 0, 1, 0.96])
    fig.savefig(out_path, dpi=150)
    plt.close(fig)


def plot_histograms(data, workloads, roles, out_path):
    """Plot syscall duration bucket distributions per workload and role."""
    fig, axes = plt.subplots(
        len(workloads),
        len(roles),
        figsize=(6.5 * len(roles), 3.8 * len(workloads)),
        squeeze=False,
    )
    x_pos = list(range(len(BUCKET_LABELS)))

    for i, workload in enumerate(workloads):
        for j, role in enumerate(roles):
            ax = axes[i][j]
            ipc_map = data.get((workload, role), {})
            ipcs = ordered_ipcs(ipc_map)
            n_ipcs = max(len(ipcs), 1)
            width = 0.78 / n_ipcs
            max_val = max(
                (v for ipc in ipcs for v in ipc_map[ipc]["hist"]),
                default=0,
            )

            for k, ipc in enumerate(ipcs):
                hist = ipc_map[ipc]["hist"]
                offset = (k - (n_ipcs - 1) / 2.0) * width
                xs = [x + offset for x in x_pos]
                bars = ax.bar(
                    xs,
                    hist,
                    width=width,
                    label=ipc,
                    color=IPC_COLORS.get(ipc),
                    alpha=0.9,
                )
                for bar, val in zip(bars, hist):
                    if val > 0:
                        ax.text(
                            bar.get_x() + bar.get_width() / 2.0,
                            val,
                            format_count(val),
                            ha="center",
                            va="bottom",
                            fontsize=6.5,
                        )

            ax.set_title(f"{workload} ({role})")
            ax.set_xticks(x_pos)
            ax.set_xticklabels(BUCKET_LABELS)
            ax.set_ylabel("Completed syscalls")
            if max_val > 0:
                ax.set_yscale("log")
                ax.set_ylim(0.8, max_val * 3.5)
            else:
                ax.set_ylim(0, 1)
            ax.grid(True, axis="y", linestyle="--", alpha=0.35)
            if ipcs:
                ax.legend(title="IPC", fontsize=8, title_fontsize=8)

    fig.suptitle(
        "Syscall Duration Histograms (Log Scale)",
        fontsize=14,
        fontweight="bold",
    )
    fig.tight_layout(rect=[0, 0, 1, 0.96])
    fig.savefig(out_path, dpi=150)
    plt.close(fig)


def plot_totals(data, workloads, roles, out_path):
    """Plot total syscalls per (workload, IPC) for each role."""
    ipcs = ordered_ipcs(
        {ipc for ipc_map in data.values() for ipc in ipc_map}
    )
    fig, axes = plt.subplots(
        1,
        len(roles),
        figsize=(6.2 * len(roles), 4.2),
        squeeze=False,
    )
    x_pos = list(range(len(workloads)))
    width = 0.75 / max(len(ipcs), 1)

    for j, role in enumerate(roles):
        ax = axes[0][j]
        for k, ipc in enumerate(ipcs):
            vals = [
                data.get((w, role), {}).get(ipc, {}).get("total_calls", 0)
                for w in workloads
            ]
            offset = (k - (len(ipcs) - 1) / 2.0) * width
            xs = [x + offset for x in x_pos]
            bars = ax.bar(
                xs,
                vals,
                width=width,
                label=ipc,
                color=IPC_COLORS.get(ipc),
                alpha=0.9,
            )
            for bar, val in zip(bars, vals):
                if val > 0:
                    ax.text(
                        bar.get_x() + bar.get_width() / 2.0,
                        val,
                        format_count(val),
                        ha="center",
                        va="bottom",
                        fontsize=8,
                    )

        ax.set_title(f"Total Syscalls ({role})")
        ax.set_xticks(x_pos)
        ax.set_xticklabels(workloads)
        ax.set_ylabel("Total syscalls")
        ax.yaxis.set_major_formatter(ticker.StrMethodFormatter("{x:,.0f}"))
        ax.grid(True, axis="y", linestyle="--", alpha=0.35)
        ax.legend(title="IPC", fontsize=8, title_fontsize=8)

    fig.suptitle(
        "Total Syscalls by Workload and IPC",
        fontsize=14,
        fontweight="bold",
    )
    fig.tight_layout(rect=[0, 0, 1, 0.94])
    fig.savefig(out_path, dpi=150)
    plt.close(fig)


def main():
    parser = argparse.ArgumentParser(
        description="Plot eBPF observer results/*.json files."
    )
    parser.add_argument(
        "-i",
        "--input-dir",
        default="results",
        help="Directory containing *.json result files (default: results)",
    )
    parser.add_argument(
        "-o",
        "--output-dir",
        default="plots",
        help="Directory where PNG charts are written (default: plots)",
    )
    args = parser.parse_args()

    data = load_results(args.input_dir)
    if not data:
        raise SystemExit(f"No non-empty JSON files found in {args.input_dir!r}")

    os.makedirs(args.output_dir, exist_ok=True)
    workloads, roles = ordered_keys(data)

    out_time = os.path.join(args.output_dir, "syscall_over_time.png")
    out_hist = os.path.join(args.output_dir, "duration_histograms.png")
    out_totals = os.path.join(args.output_dir, "ipc_comparison.png")

    plot_over_time(data, workloads, roles, out_time)
    plot_histograms(data, workloads, roles, out_hist)
    plot_totals(data, workloads, roles, out_totals)

    print("Generated plots:")
    for path in (out_time, out_hist, out_totals):
        print(f"  {path}")


if __name__ == "__main__":
    main()
