#!/usr/bin/env python3
"""
Collect window-aligned host (CPU/RAM/KSM/PSI/Thermal/QEMU) and Kubernetes
Prometheus (cluster/pod/node CPU & memory + ARC runner count) correlation metrics.
Uses Python 3 standard library only for zero external runtime dependencies.
"""
from __future__ import annotations

import csv
import json
import os
import pathlib
import re
import shutil
import subprocess
import time
import urllib.parse
from datetime import datetime, timezone
from typing import Any

SCHEMA_VERSION = 1
ROOT_DIR = pathlib.Path(__file__).resolve().parents[2]
LOG_DIR = pathlib.Path(os.environ.get("LOG_DIR", "/var/log/macprod-correlation"))
KUBECONFIG = os.environ.get("KUBECONFIG", str(ROOT_DIR / ".kube" / "config"))
PROM_WINDOW = os.environ.get("PROM_WINDOW", "1m")
PROM_PROXY_BASE = (
    "/api/v1/namespaces/observability/services/"
    "kps-kube-prometheus-stack-prometheus:9090/proxy/api/v1/query?query="
)

GUEST_RE = re.compile(r"-name\s+guest=([^,\s]+)")
CLK_TCK = os.sysconf("SC_CLK_TCK") if hasattr(os, "sysconf") else 100
PAGE_SIZE = os.sysconf("SC_PAGE_SIZE") if hasattr(os, "sysconf") else 4096

CSV_COLUMNS = [
    "schema_version",
    "ts_epoch",
    "ts_utc",
    "window_sec",
    "sample_mode",
    "prom_lag_sec",
    "host_cpu_pct",
    "host_cpu_usr_pct",
    "host_cpu_sys_pct",
    "host_cpu_iow_pct",
    "host_cpu_cores",
    "load_1m",
    "load_5m",
    "load_15m",
    "cpu_temp_c",
    "host_mem_total_mib",
    "host_mem_used_mib",
    "host_mem_avail_mib",
    "host_swap_used_mib",
    "ksm_saved_mib",
    "ksm_pages_sharing",
    "ksm_full_scans",
    "psi_cpu_avg60",
    "psi_mem_avg60",
    "vm_running_cnt",
    "qemu_cpu_cores",
    "qemu_rss_sum_mib",
    "cp_rss_mib",
    "wk_rss_mib",
    "ops_rss_mib",
    "cluster_reachable",
    "k8s_pod_cpu_cores",
    "k8s_pod_mem_ws_mib",
    "k8s_node_cpu_cores",
    "k8s_node_mem_used_mib",
    "pod_total",
    "pod_non_ready",
    "arc_active_runners",
    "ksm_compression_ratio",
    "cpu_overhead_cores",
    "mem_overhead_mib",
]


def _find_kubectl() -> str | None:
    for candidate in (
        shutil.which("kubectl", path="/usr/local/bin:/usr/bin:/bin"),
        "/usr/local/bin/kubectl",
        "/usr/bin/kubectl",
    ):
        if candidate and pathlib.Path(candidate).is_file():
            return candidate
    return None


def _read_proc_stat() -> dict[str, int]:
    """Read aggregate CPU jiffies from /proc/stat."""
    with open("/proc/stat", "r", encoding="utf-8") as fh:
        parts = fh.readline().split()[1:9]
    vals = [int(x) for x in parts]
    while len(vals) < 8:
        vals.append(0)
    usr, nice, sys_, idle, iow, irq, softirq, steal = vals
    total = sum(vals)
    return {
        "usr": usr + nice,
        "sys": sys_ + irq + softirq + steal,
        "iow": iow,
        "idle": idle,
        "total": total,
    }


def _read_meminfo() -> dict[str, float]:
    info: dict[str, int] = {}
    with open("/proc/meminfo", "r", encoding="utf-8") as fh:
        for line in fh:
            if ":" not in line:
                continue
            k, v = line.split(":", 1)
            fields = v.strip().split()
            if fields:
                info[k] = int(fields[0])
    total_kib = info.get("MemTotal", 0)
    avail_kib = info.get("MemAvailable", info.get("MemFree", 0))
    swap_total = info.get("SwapTotal", 0)
    swap_free = info.get("SwapFree", 0)
    return {
        "total_mib": round(total_kib / 1024.0, 2),
        "used_mib": round(max(0, total_kib - avail_kib) / 1024.0, 2),
        "avail_mib": round(avail_kib / 1024.0, 2),
        "swap_used_mib": round(max(0, swap_total - swap_free) / 1024.0, 2),
    }


def _read_ksm() -> dict[str, Any]:
    base = pathlib.Path("/sys/kernel/mm/ksm")
    def _int(name: str) -> int:
        try:
            return int((base / name).read_text(encoding="utf-8").strip())
        except OSError:
            return 0

    sharing = _int("pages_sharing")
    full_scans = _int("full_scans")
    saved_mib = round((sharing * PAGE_SIZE) / 1048576.0, 2)
    return {
        "saved_mib": saved_mib,
        "pages_sharing": sharing,
        "full_scans": full_scans,
    }


def _read_cpu_temp() -> float | None:
    zones = sorted(pathlib.Path("/sys/class/thermal").glob("thermal_zone*"))
    fallback: float | None = None
    for z in zones:
        try:
            ztype = (z / "type").read_text(encoding="utf-8").strip()
            raw_temp = int((z / "temp").read_text(encoding="utf-8").strip())
        except (OSError, ValueError):
            continue
        temp_c = round(raw_temp / 1000.0, 1)
        if ztype == "x86_pkg_temp":
            return temp_c
        if fallback is None and raw_temp > 0:
            fallback = temp_c
    return fallback


def _read_loadavg() -> tuple[float, float, float]:
    parts = pathlib.Path("/proc/loadavg").read_text(encoding="utf-8").split()
    return float(parts[0]), float(parts[1]), float(parts[2])


def _read_psi_avg60(kind: str) -> float:
    path = pathlib.Path(f"/proc/pressure/{kind}")
    try:
        text = path.read_text(encoding="utf-8")
    except OSError:
        return 0.0
    m = re.search(r"some\s+[^\n]*avg60=([0-9.]+)", text)
    return float(m.group(1)) if m else 0.0


def _read_qemu_procs() -> dict[str, dict[str, Any]]:
    """Return {guest_name: {'pid': int, 'ticks': int, 'rss_mib': float}}."""
    guests: dict[str, dict[str, Any]] = {}
    proc_root = pathlib.Path("/proc")
    for entry in proc_root.iterdir():
        if not entry.name.isdigit():
            continue
        try:
            cmd = (entry / "cmdline").read_bytes().replace(b"\x00", b" ").decode("utf-8", errors="ignore")
            if "qemu-system" not in cmd:
                continue
            m = GUEST_RE.search(cmd)
            if not m:
                continue
            guest = m.group(1)
            stat_text = (entry / "stat").read_text(encoding="utf-8")
            rparen = stat_text.rfind(")")
            fields = stat_text[rparen + 2 :].split()
            utime = int(fields[11])
            stime = int(fields[12])
            rss_mib = 0.0
            for ln in (entry / "status").read_text(encoding="utf-8").splitlines():
                if ln.startswith("VmRSS:"):
                    rss_mib = round(int(ln.split()[1]) / 1024.0, 2)
                    break
            guests[guest] = {
                "pid": int(entry.name),
                "ticks": utime + stime,
                "rss_mib": rss_mib,
            }
        except (OSError, ValueError, IndexError):
            continue
    return guests


def _prom_query(kubectl_bin: str, promql: str) -> tuple[float | None, float | None]:
    """Query Prometheus via kubectl proxy. Returns (value, sample_ts_epoch)."""
    url = PROM_PROXY_BASE + urllib.parse.quote(promql, safe="")
    env = {**os.environ, "KUBECONFIG": KUBECONFIG}
    res = subprocess.run(
        [kubectl_bin, "get", "--raw", url],
        capture_output=True,
        text=True,
        timeout=8,
        env=env,
        check=False,
    )
    if res.returncode != 0 or not res.stdout.strip():
        return None, None
    payload = json.loads(res.stdout)
    if payload.get("status") != "success":
        return None, None
    results = payload.get("data", {}).get("result", [])
    if not results:
        return None, None
    val_pair = results[0].get("value", [])
    if len(val_pair) != 2:
        return None, None
    return float(val_pair[1]), float(val_pair[0])


def _read_cluster_metrics(now_epoch: float) -> dict[str, Any]:
    out: dict[str, Any] = {
        "cluster_reachable": 0,
        "prom_lag_sec": None,
        "k8s_pod_cpu_cores": None,
        "k8s_pod_mem_ws_mib": None,
        "k8s_node_cpu_cores": None,
        "k8s_node_mem_used_mib": None,
        "pod_total": None,
        "pod_non_ready": None,
        "arc_active_runners": None,
    }
    kubectl_bin = _find_kubectl()
    if not kubectl_bin or not pathlib.Path(KUBECONFIG).is_file():
        return out

    try:
        pod_cpu, _ = _prom_query(
            kubectl_bin,
            f'sum(rate(container_cpu_usage_seconds_total{{container!="",container!="POD"}}[{PROM_WINDOW}]))',
        )
        pod_mem, _ = _prom_query(
            kubectl_bin,
            'sum(container_memory_working_set_bytes{container!="",container!="POD"})/1048576',
        )
        node_cpu, _ = _prom_query(
            kubectl_bin,
            f'sum(rate(node_cpu_seconds_total{{mode!="idle"}}[{PROM_WINDOW}]))',
        )
        node_mem, _ = _prom_query(
            kubectl_bin,
            'sum(node_memory_MemTotal_bytes - node_memory_MemAvailable_bytes)/1048576',
        )
        scrape_ts, _ = _prom_query(
            kubectl_bin,
            'max(timestamp(node_cpu_seconds_total{mode="idle"}))',
        )
    except (subprocess.TimeoutExpired, OSError, json.JSONDecodeError, ValueError):
        return out

    if node_cpu is None and pod_cpu is None:
        return out

    out["cluster_reachable"] = 1
    out["k8s_pod_cpu_cores"] = round(pod_cpu, 4) if pod_cpu is not None else None
    out["k8s_pod_mem_ws_mib"] = round(pod_mem, 2) if pod_mem is not None else None
    out["k8s_node_cpu_cores"] = round(node_cpu, 4) if node_cpu is not None else None
    out["k8s_node_mem_used_mib"] = round(node_mem, 2) if node_mem is not None else None
    if scrape_ts is not None:
        out["prom_lag_sec"] = round(max(0.0, now_epoch - scrape_ts), 2)

    try:
        env = {**os.environ, "KUBECONFIG": KUBECONFIG}
        res = subprocess.run(
            [kubectl_bin, "get", "pods", "-A", "--no-headers"],
            capture_output=True,
            text=True,
            timeout=8,
            env=env,
            check=False,
        )
        if res.returncode == 0:
            total = 0
            non_ready = 0
            arc_runners = 0
            for ln in res.stdout.splitlines():
                cols = ln.split()
                if len(cols) < 4:
                    continue
                ns, _, ready_col, status_col = cols[:4]
                total += 1
                if ns == "arc-runners":
                    arc_runners += 1
                if status_col not in ("Running", "Completed", "Succeeded"):
                    non_ready += 1
                elif "/" in ready_col:
                    r_a, r_b = ready_col.split("/", 1)
                    if r_a != r_b and status_col != "Completed":
                        non_ready += 1
            out["pod_total"] = total
            out["pod_non_ready"] = non_ready
            out["arc_active_runners"] = arc_runners
    except (subprocess.TimeoutExpired, OSError):
        pass

    return out


def _load_state(path: pathlib.Path) -> dict[str, Any] | None:
    try:
        return json.loads(path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError):
        return None


def _save_state_atomic(path: pathlib.Path, data: dict[str, Any]) -> None:
    tmp = path.with_suffix(".json.tmp")
    tmp.write_text(json.dumps(data), encoding="utf-8")
    os.replace(tmp, path)


def main() -> int:
    LOG_DIR.mkdir(parents=True, exist_ok=True)
    state_path = LOG_DIR / ".state.json"

    prev = _load_state(state_path)
    now_mono = time.monotonic()
    now_epoch = time.time()
    host_cpus = os.cpu_count() or 1

    stat_now = _read_proc_stat()
    qemu_now = _read_qemu_procs()

    sample_mode = "bootstrap"
    window_sec = 0.0
    stat_prev: dict[str, int] | None = None
    qemu_prev: dict[str, Any] | None = None

    if prev is not None and isinstance(prev.get("ts_epoch"), (int, float)):
        dt_wall = now_epoch - float(prev["ts_epoch"])
        dt_mono = now_mono - float(prev.get("ts_mono", now_mono))
        # Valid window only without reboot and within 5s..600s
        if 5.0 <= dt_wall <= 600.0 and dt_mono > 0 and isinstance(prev.get("cpu"), dict):
            stat_prev = prev["cpu"]
            qemu_prev = prev.get("qemu", {})
            window_sec = round(dt_wall, 2)
            sample_mode = "window"

    if stat_prev is None:
        # First sample / post-reboot bootstrap uses short 0.5s delta
        stat_prev = stat_now
        time.sleep(0.5)
        stat_now = _read_proc_stat()
        now_epoch = time.time()
        now_mono = time.monotonic()
        qemu_now = _read_qemu_procs()

    d_tot = max(1, stat_now["total"] - stat_prev["total"])
    d_usr = max(0, stat_now["usr"] - stat_prev["usr"])
    d_sys = max(0, stat_now["sys"] - stat_prev["sys"])
    d_iow = max(0, stat_now["iow"] - stat_prev["iow"])
    d_idle = max(0, stat_now["idle"] - stat_prev["idle"])
    d_busy = max(0, d_tot - d_idle - d_iow)

    host_cpu_pct = round(100.0 * d_busy / d_tot, 2)
    host_cpu_usr_pct = round(100.0 * d_usr / d_tot, 2)
    host_cpu_sys_pct = round(100.0 * d_sys / d_tot, 2)
    host_cpu_iow_pct = round(100.0 * d_iow / d_tot, 2)
    host_cpu_cores = round((d_busy / d_tot) * host_cpus, 4)

    mem = _read_meminfo()
    ksm = _read_ksm()
    temp_c = _read_cpu_temp()
    load_1m, load_5m, load_15m = _read_loadavg()
    psi_cpu = _read_psi_avg60("cpu")
    psi_mem = _read_psi_avg60("memory")

    vm_details: dict[str, dict[str, Any]] = {}
    qemu_cpu_cores_sum = 0.0 if sample_mode == "window" else None
    qemu_rss_sum = 0.0
    cp_rss = 0.0
    wk_rss = 0.0
    ops_rss = 0.0

    for gname, ginfo in sorted(qemu_now.items()):
        rss = float(ginfo["rss_mib"])
        qemu_rss_sum += rss
        if gname.startswith("macprod-cp-"):
            cp_rss += rss
        elif gname.startswith("macprod-wk-"):
            wk_rss += rss
        elif gname == "macprod-ops":
            ops_rss += rss

        vm_cpu_cores: float | None = None
        if sample_mode == "window" and qemu_prev and gname in qemu_prev:
            prev_g = qemu_prev[gname]
            if prev_g.get("pid") == ginfo["pid"] and window_sec > 0:
                dticks = max(0, ginfo["ticks"] - int(prev_g.get("ticks", 0)))
                vm_cpu_cores = round(dticks / (CLK_TCK * window_sec), 4)
                assert qemu_cpu_cores_sum is not None
                qemu_cpu_cores_sum += vm_cpu_cores

        vm_details[gname] = {
            "pid": ginfo["pid"],
            "rss_mib": rss,
            "cpu_cores": vm_cpu_cores,
        }

    if qemu_cpu_cores_sum is not None:
        qemu_cpu_cores_sum = round(qemu_cpu_cores_sum, 4)
    qemu_rss_sum = round(qemu_rss_sum, 2)
    cp_rss = round(cp_rss, 2)
    wk_rss = round(wk_rss, 2)
    ops_rss = round(ops_rss, 2)

    cluster = _read_cluster_metrics(now_epoch)

    ksm_comp = round(qemu_rss_sum / mem["used_mib"], 3) if mem["used_mib"] > 0 else None
    cpu_overhead = (
        round(host_cpu_cores - cluster["k8s_pod_cpu_cores"], 4)
        if cluster["k8s_pod_cpu_cores"] is not None
        else None
    )
    mem_overhead = (
        round(mem["used_mib"] - cluster["k8s_pod_mem_ws_mib"], 2)
        if cluster["k8s_pod_mem_ws_mib"] is not None
        else None
    )

    dt_utc = datetime.fromtimestamp(now_epoch, tz=timezone.utc)
    month_tag = dt_utc.strftime("%Y-%m")
    ts_utc = dt_utc.strftime("%Y-%m-%dT%H:%M:%SZ")

    row: dict[str, Any] = {
        "schema_version": SCHEMA_VERSION,
        "ts_epoch": int(round(now_epoch)),
        "ts_utc": ts_utc,
        "window_sec": window_sec,
        "sample_mode": sample_mode,
        "prom_lag_sec": cluster["prom_lag_sec"],
        "host_cpu_pct": host_cpu_pct,
        "host_cpu_usr_pct": host_cpu_usr_pct,
        "host_cpu_sys_pct": host_cpu_sys_pct,
        "host_cpu_iow_pct": host_cpu_iow_pct,
        "host_cpu_cores": host_cpu_cores,
        "load_1m": load_1m,
        "load_5m": load_5m,
        "load_15m": load_15m,
        "cpu_temp_c": temp_c,
        "host_mem_total_mib": mem["total_mib"],
        "host_mem_used_mib": mem["used_mib"],
        "host_mem_avail_mib": mem["avail_mib"],
        "host_swap_used_mib": mem["swap_used_mib"],
        "ksm_saved_mib": ksm["saved_mib"],
        "ksm_pages_sharing": ksm["pages_sharing"],
        "ksm_full_scans": ksm["full_scans"],
        "psi_cpu_avg60": psi_cpu,
        "psi_mem_avg60": psi_mem,
        "vm_running_cnt": len(qemu_now),
        "qemu_cpu_cores": qemu_cpu_cores_sum,
        "qemu_rss_sum_mib": qemu_rss_sum,
        "cp_rss_mib": cp_rss,
        "wk_rss_mib": wk_rss,
        "ops_rss_mib": ops_rss,
        "cluster_reachable": cluster["cluster_reachable"],
        "k8s_pod_cpu_cores": cluster["k8s_pod_cpu_cores"],
        "k8s_pod_mem_ws_mib": cluster["k8s_pod_mem_ws_mib"],
        "k8s_node_cpu_cores": cluster["k8s_node_cpu_cores"],
        "k8s_node_mem_used_mib": cluster["k8s_node_mem_used_mib"],
        "pod_total": cluster["pod_total"],
        "pod_non_ready": cluster["pod_non_ready"],
        "arc_active_runners": cluster["arc_active_runners"],
        "ksm_compression_ratio": ksm_comp,
        "cpu_overhead_cores": cpu_overhead,
        "mem_overhead_mib": mem_overhead,
    }

    csv_path = LOG_DIR / f"corr-{month_tag}.csv"
    write_header = not csv_path.exists() or csv_path.stat().st_size == 0
    with open(csv_path, "a", encoding="utf-8", newline="") as fh:
        writer = csv.writer(fh)
        if write_header:
            writer.writerow(CSV_COLUMNS)
        writer.writerow(["" if row[col] is None else row[col] for col in CSV_COLUMNS])

    jsonl_row = {**row, "vms": vm_details}
    jsonl_path = LOG_DIR / f"corr-{month_tag}.jsonl"
    with open(jsonl_path, "a", encoding="utf-8") as fh:
        fh.write(json.dumps(jsonl_row, separators=(",", ":")) + "\n")

    _save_state_atomic(
        state_path,
        {
            "ts_epoch": now_epoch,
            "ts_mono": now_mono,
            "cpu": stat_now,
            "qemu": qemu_now,
        },
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
