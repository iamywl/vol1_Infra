#!/usr/bin/env python3
"""
Summarize Host <-> Cluster CPU/Memory correlation logs (.csv and .csv.gz)
over the last N days using Python 3 standard library only.
"""
from __future__ import annotations

import argparse
import csv
import gzip
import math
import pathlib
import time
from typing import Iterable


def _iter_csv_rows(log_dir: pathlib.Path, cutoff_epoch: float) -> Iterable[dict[str, str]]:
    files = sorted(
        list(log_dir.glob("corr-*.csv.gz")) + list(log_dir.glob("corr-*.csv")),
        key=lambda p: p.name,
    )
    for path in files:
        opener = gzip.open if path.name.endswith(".gz") else open
        with opener(path, "rt", encoding="utf-8", newline="") as fh:
            reader = csv.DictReader(fh)
            for row in reader:
                try:
                    ts = float(row.get("ts_epoch", "0") or 0)
                except ValueError:
                    continue
                if ts >= cutoff_epoch:
                    yield row


def _to_float(val: str | None) -> float | None:
    if val is None or val == "":
        return None
    try:
        return float(val)
    except ValueError:
        return None


def _percentile(sorted_vals: list[float], pct: float) -> float:
    if not sorted_vals:
        return 0.0
    idx = (len(sorted_vals) - 1) * pct
    lo = int(math.floor(idx))
    hi = int(math.ceil(idx))
    if lo == hi:
        return sorted_vals[lo]
    return sorted_vals[lo] + (sorted_vals[hi] - sorted_vals[lo]) * (idx - lo)


def _pearson(xs: list[float], ys: list[float]) -> float | None:
    n = len(xs)
    if n < 3 or len(ys) != n:
        return None
    mx = sum(xs) / n
    my = sum(ys) / n
    num = sum((x - mx) * (y - my) for x, y in zip(xs, ys))
    den_x = math.sqrt(sum((x - mx) ** 2 for x in xs))
    den_y = math.sqrt(sum((y - my) ** 2 for y in ys))
    if den_x == 0.0 or den_y == 0.0:
        return None
    return num / (den_x * den_y)


def main() -> int:
    parser = argparse.ArgumentParser(description="Host <-> Cluster Correlation Report")
    parser.add_argument("--days", type=int, default=7, help="Lookback window in days (default: 7)")
    parser.add_argument("--log-dir", default="/var/log/macprod-correlation", help="Correlation log directory")
    args = parser.parse_args()

    log_dir = pathlib.Path(args.log_dir)
    if not log_dir.is_dir():
        print(f"No correlation log directory found at {log_dir}")
        return 1

    cutoff = time.time() - (args.days * 86400)
    rows = list(_iter_csv_rows(log_dir, cutoff))
    if not rows:
        print(f"No samples found in {log_dir} for last {args.days} day(s).")
        return 0

    win_rows = [r for r in rows if r.get("sample_mode") == "window"]
    reach_rows = [r for r in rows if r.get("cluster_reachable") == "1"]
    lags = [v for r in rows if (v := _to_float(r.get("prom_lag_sec"))) is not None]

    print(f"=== Host <-> Cluster Correlation Report (last {args.days}d) ===")
    print(
        f"Samples: total={len(rows)} window={len(win_rows)} "
        f"cluster_reachable={len(reach_rows)}/{len(rows)} ({100*len(reach_rows)/len(rows):.1f}%)"
    )
    if lags:
        print(f"Prometheus Scrape Lag (prom_lag_sec): avg={sum(lags)/len(lags):.2f}s max={max(lags):.2f}s")
    print(f"Range: {rows[0].get('ts_utc')} .. {rows[-1].get('ts_utc')}")
    print("")

    # Summary distribution table (prefer window rows for CPU metrics, all rows for memory)
    metrics = [
        ("host_cpu_pct (%)", True),
        ("host_cpu_cores", True),
        ("qemu_cpu_cores", True),
        ("k8s_pod_cpu_cores", True),
        ("k8s_node_cpu_cores", True),
        ("cpu_temp_c (C)", False),
        ("host_mem_used_mib", False),
        ("host_mem_avail_mib", False),
        ("ksm_saved_mib", False),
        ("qemu_rss_sum_mib", False),
        ("k8s_pod_mem_ws_mib", False),
        ("psi_cpu_avg60", False),
        ("psi_mem_avg60", False),
    ]
    print(f"{'Metric':<24} {'N':>6} {'Min':>9} {'Avg':>9} {'P95':>9} {'Max':>9}")
    print("-" * 70)
    for label, win_only in metrics:
        col = label.split()[0]
        src = win_rows if (win_only and win_rows) else rows
        vals = sorted(v for r in src if (v := _to_float(r.get(col))) is not None)
        if not vals:
            continue
        print(
            f"{label:<24} {len(vals):>6} {vals[0]:>9.2f} "
            f"{(sum(vals)/len(vals)):>9.2f} {_percentile(vals, 0.95):>9.2f} {vals[-1]:>9.2f}"
        )

    print("\n=== Pearson Correlation (r, aligned 'window' samples) ===")
    corr_src = [r for r in win_rows if r.get("cluster_reachable") == "1"]
    pairs = [
        ("k8s_pod_cpu_cores", "host_cpu_cores"),
        ("k8s_node_cpu_cores", "host_cpu_cores"),
        ("k8s_pod_mem_ws_mib", "host_mem_used_mib"),
        ("host_cpu_cores", "cpu_temp_c"),
    ]
    if len(corr_src) < 3:
        print(f"Need >= 3 aligned window samples for correlation (currently {len(corr_src)}).")
    else:
        for a, b in pairs:
            xs, ys = [], []
            for r in corr_src:
                va, vb = _to_float(r.get(a)), _to_float(r.get(b))
                if va is not None and vb is not None:
                    xs.append(va)
                    ys.append(vb)
            r_val = _pearson(xs, ys)
            r_str = f"{r_val:+.4f}" if r_val is not None else "N/A (constant)"
            print(f"  {a:<22} <-> {b:<22} : r={r_str} (n={len(xs)})")

    print("\n=== GitHub ARC Impact (Idle vs Active Runner) ===")
    arc_idle = [r for r in reach_rows if (_to_float(r.get("arc_active_runners")) or 0) == 0]
    arc_busy = [r for r in reach_rows if (_to_float(r.get("arc_active_runners")) or 0) > 0]
    for tag, grp in (("ARC Idle (0 runners)", arc_idle), ("ARC Active (>0 runners)", arc_busy)):
        if not grp:
            print(f"  {tag:<24}: 0 samples")
            continue
        cpus = [v for r in grp if (v := _to_float(r.get("host_cpu_pct"))) is not None]
        temps = [v for r in grp if (v := _to_float(r.get("cpu_temp_c"))) is not None]
        avails = [v for r in grp if (v := _to_float(r.get("host_mem_avail_mib"))) is not None]
        print(
            f"  {tag:<24}: n={len(grp):>4} "
            f"avg_cpu={sum(cpus)/len(cpus) if cpus else 0:.2f}% "
            f"avg_temp={sum(temps)/len(temps) if temps else 0:.1f}C "
            f"avg_avail={sum(avails)/len(avails) if avails else 0:.0f}MiB"
        )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
