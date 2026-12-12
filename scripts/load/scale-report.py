#!/usr/bin/env python3
"""Builds the scale/load report (Markdown + JSON) from k6 outputs and the
cluster snapshots collected by 07-load-test.sh.

Inputs (inside --reports-dir):
  k6-summary.json       k6 --summary-export (aggregate metrics)
  k6-results.json       k6 --out json=... (per-point metrics; p99 source)
  load-snapshots/*.json kubectl get hpa,pods,deploy -o json per snapshot
  load-snapshots/*.top.txt  kubectl top pods per snapshot (same stem)
  whoami-samples.txt    one /whoami response per line (optional)

Outputs: scale-report.md and scale-report.json in --reports-dir.
Percentiles are recomputed from the k6 points so p99 is exact, not sampled.
"""
import argparse
import json
import os
import statistics
import sys
from collections import Counter
from glob import glob


def clean(text):
    return str(text or "").replace("\n", " ").replace("|", "\\|")[:200]


def percentile(values, pct):
    if not values:
        return None
    ordered = sorted(values)
    if len(ordered) == 1:
        return ordered[0]
    rank = (pct / 100.0) * (len(ordered) - 1)
    low = int(rank)
    high = min(low + 1, len(ordered) - 1)
    frac = rank - low
    return ordered[low] * (1 - frac) + ordered[high] * frac


def fmt_ms(value):
    return "n/d" if value is None else f"{value:.1f} ms"


def fmt_num(value, digits=1):
    return "n/d" if value is None else f"{value:.{digits}f}"


def load_k6_points(path):
    """Returns (durations_ms, failed, total_requests, checks_pass, checks_total, span_s)."""
    durations, failed, total, cpass, ctotal = [], 0, 0, 0, 0
    times = []
    if not os.path.exists(path):
        return durations, failed, total, cpass, ctotal, None
    with open(path) as fh:
        for line in fh:
            line = line.strip()
            if not line:
                continue
            try:
                record = json.loads(line)
            except ValueError:
                continue
            if record.get("type") != "Point":
                continue
            data = record.get("data") or {}
            if data.get("time"):
                times.append(data["time"])
            metric = record.get("metric")
            value = data.get("value")
            if metric == "http_req_duration" and isinstance(value, (int, float)):
                durations.append(value)
            elif metric == "http_req_failed" and isinstance(value, (int, float)):
                total += 1
                if value:
                    failed += 1
            elif metric == "checks" and isinstance(value, (int, float)):
                ctotal += 1
                if value:
                    cpass += 1
    span = None
    if len(times) >= 2:
        from datetime import datetime

        def parse(ts):
            return datetime.fromisoformat(ts.replace("Z", "+00:00")).timestamp()

        try:
            span = parse(max(times)) - parse(min(times))
        except ValueError:
            span = None
    return durations, failed, total, cpass, ctotal, span


def load_snapshots(snap_dir, hpa_name):
    """Returns list of dicts sorted by epoch, one per snapshot file."""
    snapshots = []
    for path in sorted(glob(os.path.join(snap_dir, "*.json"))):
        stem = os.path.basename(path)[:-len(".json")]
        try:
            epoch = int(stem.split("-")[0])
        except (ValueError, IndexError):
            continue
        try:
            with open(path) as fh:
                objects = json.load(fh)
        except (OSError, ValueError):
            continue
        items = objects.get("items") or []
        hpa = None
        pods = []
        for item in items:
            meta = item.get("metadata") or {}
            name = meta.get("name") or ""
            kind = item.get("kind") or ""
            if kind == "HorizontalPodAutoscaler" and name == hpa_name:
                hpa = item
            elif kind == "Pod":
                labels = meta.get("labels") or {}
                if labels.get("app.kubernetes.io/instance") == hpa_name or name.startswith(hpa_name + "-"):
                    pods.append(item)
        top = {}
        top_path = os.path.join(snap_dir, stem + ".top.txt")
        if os.path.exists(top_path):
            with open(top_path) as fh:
                for line in fh:
                    parts = line.split()
                    if len(parts) >= 3 and parts[0] != "NAME":
                        top[parts[0]] = {"cpu": parts[1], "memory": parts[2]}
        snapshots.append({"epoch": epoch, "hpa": hpa, "pods": pods, "top": top})
    snapshots.sort(key=lambda s: s["epoch"])
    return snapshots


def hpacpu_millis(value):
    """Converts a kubectl top CPU token ('478m', '2', '1500u') to millicores."""
    if value is None:
        return None
    text = str(value)
    try:
        if text.endswith("m"):
            return float(text[:-1])
        if text.endswith("u"):
            return float(text[:-1]) / 1000.0
        return float(text) * 1000.0
    except ValueError:
        return None


def main():
    parser = argparse.ArgumentParser(description="Gera o relatório de escala (k6 + snapshots do cluster).")
    parser.add_argument("--reports-dir", required=True)
    parser.add_argument("--track", default="")
    parser.add_argument("--namespace", default="apps")
    parser.add_argument("--app-name", default="spring-app")
    parser.add_argument("--url", default="")
    parser.add_argument("--rate", default="")
    parser.add_argument("--duration", default="")
    parser.add_argument("--k6-exit", default="0")
    args = parser.parse_args()

    reports = args.reports_dir
    hpa_name = f"{args.app_name}-{args.track}" if args.track else args.app_name

    durations, failed, total, cpass, ctotal, span = load_k6_points(
        os.path.join(reports, "k6-results.json")
    )
    summary = {}
    summary_path = os.path.join(reports, "k6-summary.json")
    if os.path.exists(summary_path):
        try:
            with open(summary_path) as fh:
                summary = json.load(fh)
        except (OSError, ValueError):
            summary = {}
    if not total:
        metrics = summary.get("metrics") or {}
        http_reqs = metrics.get("http_reqs") or {}
        total = int(http_reqs.get("count") or 0)
        failed_metric = metrics.get("http_req_failed") or {}
        total = total or int((failed_metric.get("passes") or 0) + (failed_metric.get("fails") or 0))
        failed = int(failed_metric.get("passes") or 0)

    snapshots = load_snapshots(os.path.join(reports, "load-snapshots"), hpa_name)
    replica_series = []
    pod_series = []
    peak_cpu = None
    peak_cpu_pod = ""
    initial_replicas = None
    max_replicas = None
    first_scale_epoch = None
    hpa_spec = {}
    for snap in snapshots:
        hpa = snap["hpa"]
        if hpa:
            status = hpa.get("status") or {}
            spec = hpa.get("spec") or {}
            hpa_spec = spec
            current = status.get("currentReplicas")
            if current is not None:
                replica_series.append(current)
                if initial_replicas is None:
                    initial_replicas = current
                if max_replicas is None or current > max_replicas:
                    max_replicas = current
                if initial_replicas is not None and current > initial_replicas and first_scale_epoch is None:
                    first_scale_epoch = snap["epoch"]
        ready = 0
        for pod in snap["pods"]:
            statuses = (pod.get("status") or {}).get("containerStatuses") or []
            if statuses and statuses[0].get("ready"):
                ready += 1
        pod_series.append(ready)
        for pod_name, usage in snap["top"].items():
            if hpa_name in pod_name:
                cpu = hpacpu_millis(usage.get("cpu"))
                if cpu is not None and (peak_cpu is None or cpu > peak_cpu):
                    peak_cpu, peak_cpu_pod = cpu, pod_name

    start_epoch = snapshots[0]["epoch"] if snapshots else None
    time_to_scale = None
    if first_scale_epoch is not None and start_epoch is not None:
        time_to_scale = first_scale_epoch - start_epoch

    whoami_counts = Counter()
    whoami_path = os.path.join(reports, "whoami-samples.txt")
    if os.path.exists(whoami_path):
        with open(whoami_path) as fh:
            for line in fh:
                line = line.strip()
                if line.startswith("pong from "):
                    whoami_counts[line[len("pong from "):]] += 1

    error_rate = (failed / total * 100.0) if total else None
    check_rate = (cpass / ctotal * 100.0) if ctotal else None
    p50 = percentile(durations, 50)
    p90 = percentile(durations, 90)
    p95 = percentile(durations, 95)
    p99 = percentile(durations, 99)
    max_latency = max(durations) if durations else None
    mean_latency = statistics.fmean(durations) if durations else None

    target_cpu = None
    for metric in (hpa_spec.get("metrics") or []):
        res = ((metric.get("resource") or {}).get("target") or {})
        if "averageUtilization" in res:
            target_cpu = res["averageUtilization"]

    lines = []
    lines.append("# Relatório de carga e escala (k6 + HPA)")
    lines.append("")
    lines.append("| Campo | Valor |")
    lines.append("| --- | --- |")
    lines.append(f"| Namespace | `{clean(args.namespace)}` |")
    lines.append(f"| HPA / release | `{clean(hpa_name)}` |")
    if args.track:
        lines.append(f"| Trilha | `{clean(args.track)}` |")
    if args.url:
        lines.append(f"| URL alvo | `{clean(args.url)}` |")
    if args.rate:
        lines.append(f"| Taxa alvo (sustain) | `{clean(args.rate)}` req/s |")
    if args.duration:
        lines.append(f"| Duração do sustain | `{clean(args.duration)}` |")
    lines.append(f"| Exit code do k6 | `{clean(args.k6_exit)}` (0 = thresholds OK) |")
    lines.append("")
    lines.append("## Resultados do k6")
    lines.append("")
    lines.append("| Métrica | Valor |")
    lines.append("| --- | --- |")
    lines.append(f"| Requisições HTTP | {total} |")
    lines.append(f"| Falhas HTTP | {failed} ({fmt_num(error_rate)}%) |")
    lines.append(f"| Checks aprovados | {cpass}/{ctotal} ({fmt_num(check_rate)}%) |")
    lines.append(f"| Duração observada (pontos) | {fmt_num(span, 1)} s |" if span else "| Duração observada (pontos) | n/d |")
    lines.append(f"| Latência média | {fmt_ms(mean_latency)} |")
    lines.append(f"| Latência p50 | {fmt_ms(p50)} |")
    lines.append(f"| Latência p90 | {fmt_ms(p90)} |")
    lines.append(f"| Latência p95 | {fmt_ms(p95)} |")
    lines.append(f"| Latência p99 | {fmt_ms(p99)} |")
    lines.append(f"| Latência máxima | {fmt_ms(max_latency)} |")
    lines.append("")
    lines.append("## Escala observada no cluster")
    lines.append("")
    lines.append("| Métrica | Valor |")
    lines.append("| --- | --- |")
    lines.append(f"| Snapshots coletados | {len(snapshots)} |")
    lines.append(f"| HPA minReplicas | {hpa_spec.get('minReplicas', 'n/d')} |")
    lines.append(f"| HPA maxReplicas | {hpa_spec.get('maxReplicas', 'n/d')} |")
    lines.append(f"| HPA target CPU | {target_cpu if target_cpu is not None else 'n/d'}% |")
    lines.append(f"| Réplicas HPA (inicial → máxima) | {initial_replicas if initial_replicas is not None else 'n/d'} → {max_replicas if max_replicas is not None else 'n/d'} |")
    lines.append(f"| Pods Ready (máximo) | {max(pod_series) if pod_series else 'n/d'} |")
    lines.append(f"| Tempo até o primeiro scale-out | {time_to_scale}s |" if time_to_scale is not None else "| Tempo até o primeiro scale-out | não observado |")
    if peak_cpu is not None:
        lines.append(f"| Pico de CPU por pod | {peak_cpu:.0f}m (`{clean(peak_cpu_pod)}`) |")
    else:
        lines.append("| Pico de CPU por pod | n/d |")
    scaled = max_replicas is not None and initial_replicas is not None and max_replicas > initial_replicas
    lines.append(f"| Escala horizontal observada | {'sim' if scaled else 'não'} |")
    lines.append("")
    if whoami_counts:
        lines.append("## Distribuição por pod (`/whoami`, amostras pós-teste)")
        lines.append("")
        for pod, count in sorted(whoami_counts.items()):
            lines.append(f"- `{clean(pod)}`: {count}")
        lines.append("")
    lines.append("## Arquivos")
    lines.append("")
    lines.append("- `k6-summary.json` / `k6-results.json`: métricas brutas do k6.")
    lines.append("- `load-snapshots/`: `kubectl get hpa,pods,deploy -o json` + `top pods` durante o teste.")
    lines.append("- `whoami-samples.txt`: respostas de `/whoami` logo após o teste.")
    lines.append("")
    report_md = "\n".join(lines) + "\n"

    data = {
        "namespace": args.namespace,
        "release": hpa_name,
        "track": args.track,
        "url": args.url,
        "rate": args.rate,
        "duration": args.duration,
        "k6_exit": args.k6_exit,
        "requests": total,
        "failed": failed,
        "error_rate_pct": error_rate,
        "checks_passed": cpass,
        "checks_total": ctotal,
        "latency_ms": {
            "mean": mean_latency,
            "p50": p50,
            "p90": p90,
            "p95": p95,
            "p99": p99,
            "max": max_latency,
        },
        "hpa": {
            "min_replicas": hpa_spec.get("minReplicas"),
            "max_replicas_spec": hpa_spec.get("maxReplicas"),
            "target_cpu_pct": target_cpu,
            "initial_replicas": initial_replicas,
            "max_replicas_observed": max_replicas,
            "time_to_first_scale_out_s": time_to_scale,
            "peak_pod_cpu_millicores": peak_cpu,
        },
        "snapshots": len(snapshots),
        "whoami_distribution": dict(whoami_counts),
        "scaled": scaled,
    }

    with open(os.path.join(reports, "scale-report.md"), "w") as fh:
        fh.write(report_md)
    with open(os.path.join(reports, "scale-report.json"), "w") as fh:
        json.dump(data, fh, indent=2, ensure_ascii=False)
        fh.write("\n")
    sys.stdout.write(report_md)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
