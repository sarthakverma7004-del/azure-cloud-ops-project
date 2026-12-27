"""Generate the Grafana dashboard JSON.

Run after editing:  python ops/monitoring/grafana/build_dashboard.py
CI fails if the committed JSON is out of date (--check).
"""

import json
import sys
from pathlib import Path

OUT = Path(__file__).parent / "dashboards" / "acop-overview.json"
DS = {"type": "prometheus", "uid": "prometheus"}
REAL_TRAFFIC = 'job="api", route!="/metrics"'

_next_id = 0


def _id() -> int:
    global _next_id
    _next_id += 1
    return _next_id


def target(expr: str, legend: str = "", ref: str = "A") -> dict:
    return {"datasource": DS, "expr": expr, "legendFormat": legend, "refId": ref}


def stat(title, expr, x, y, w=4, h=4, unit="none", thresholds=None, mappings=None, desc=""):
    steps = thresholds or [{"color": "green", "value": None}]
    return {
        "id": _id(),
        "type": "stat",
        "title": title,
        "description": desc,
        "datasource": DS,
        "gridPos": {"x": x, "y": y, "w": w, "h": h},
        "targets": [target(expr)],
        "options": {
            "colorMode": "background",
            "graphMode": "none",
            "reduceOptions": {"calcs": ["lastNotNull"], "fields": "", "values": False},
            "textMode": "value",
        },
        "fieldConfig": {
            "defaults": {
                "unit": unit,
                "mappings": mappings or [],
                "thresholds": {"mode": "absolute", "steps": steps},
            },
            "overrides": [],
        },
    }


def timeseries(title, targets, x, y, w=12, h=8, unit="none", desc="", max_=None):
    defaults = {"unit": unit, "custom": {"lineWidth": 2, "fillOpacity": 10}}
    if max_ is not None:
        defaults["max"] = max_
        defaults["min"] = 0
    return {
        "id": _id(),
        "type": "timeseries",
        "title": title,
        "description": desc,
        "datasource": DS,
        "gridPos": {"x": x, "y": y, "w": w, "h": h},
        "targets": targets,
        "options": {
            "legend": {"displayMode": "list", "placement": "bottom"},
            "tooltip": {"mode": "multi"},
        },
        "fieldConfig": {"defaults": defaults, "overrides": []},
    }


def row(title, y):
    return {
        "id": _id(),
        "type": "row",
        "title": title,
        "collapsed": False,
        "gridPos": {"x": 0, "y": y, "w": 24, "h": 1},
        "panels": [],
    }


RED_GREEN = [{"color": "red", "value": None}, {"color": "green", "value": 1}]
UP_MAP = [{"type": "value", "options": {"0": {"text": "DOWN"}, "1": {"text": "UP"}}}]
PCT_STEPS = [
    {"color": "green", "value": None},
    {"color": "orange", "value": 75},
    {"color": "red", "value": 90},
]


def build() -> dict:
    p = []
    p.append(row("API", 0))
    p.append(
        stat(
            "API status",
            'max(up{job="api"})',
            0,
            1,
            mappings=UP_MAP,
            thresholds=RED_GREEN,
            desc="1 when Prometheus can scrape the API.",
        )
    )
    p.append(
        stat(
            "Requests / s",
            f"sum(rate(http_requests_total{{{REAL_TRAFFIC}}}[5m]))",
            4,
            1,
            unit="reqps",
        )
    )
    p.append(
        stat(
            "Error ratio (5xx)",
            f'(sum(rate(http_requests_total{{{REAL_TRAFFIC}, status=~"5.."}}[5m])) or vector(0))'
            f" / clamp_min(sum(rate(http_requests_total{{{REAL_TRAFFIC}}}[5m])), 1e-9)",
            8,
            1,
            unit="percentunit",
            thresholds=[
                {"color": "green", "value": None},
                {"color": "orange", "value": 0.01},
                {"color": "red", "value": 0.05},
            ],
        )
    )
    p.append(
        stat(
            "p95 latency",
            "histogram_quantile(0.95, sum by (le) "
            f"(rate(http_request_duration_seconds_bucket{{{REAL_TRAFFIC}}}[5m])))",
            12,
            1,
            unit="s",
            thresholds=[
                {"color": "green", "value": None},
                {"color": "orange", "value": 0.25},
                {"color": "red", "value": 0.5},
            ],
        )
    )
    p.append(stat("In-flight requests", 'sum(http_requests_in_progress{job="api"})', 16, 1))
    p.append(
        stat(
            "Deployed version",
            'app_info{job="api"}',
            20,
            1,
            desc="Version label of the running container.",
        )
    )
    p[-1]["options"]["textMode"] = "name"
    p[-1]["targets"][0]["legendFormat"] = "{{version}}"

    p.append(
        timeseries(
            "Request rate by route and status",
            [
                target(
                    f"sum by (route, status) (rate(http_requests_total{{{REAL_TRAFFIC}}}[5m]))",
                    "{{route}} {{status}}",
                ),
            ],
            0,
            5,
            unit="reqps",
        )
    )
    p.append(
        timeseries(
            "Latency percentiles",
            [
                target(
                    "histogram_quantile(0.50, sum by (le) "
                    f"(rate(http_request_duration_seconds_bucket{{{REAL_TRAFFIC}}}[5m])))",
                    "p50",
                    "A",
                ),
                target(
                    "histogram_quantile(0.95, sum by (le) "
                    f"(rate(http_request_duration_seconds_bucket{{{REAL_TRAFFIC}}}[5m])))",
                    "p95",
                    "B",
                ),
                target(
                    "histogram_quantile(0.99, sum by (le) "
                    f"(rate(http_request_duration_seconds_bucket{{{REAL_TRAFFIC}}}[5m])))",
                    "p99",
                    "C",
                ),
            ],
            12,
            5,
            unit="s",
        )
    )

    p.append(row("Host", 13))
    cpu = '100 * (1 - avg(rate(node_cpu_seconds_total{job="node", mode="idle"}[5m])))'
    mem = (
        '100 * (1 - node_memory_MemAvailable_bytes{job="node"} '
        '/ node_memory_MemTotal_bytes{job="node"})'
    )
    disk = (
        '100 * (1 - node_filesystem_avail_bytes{job="node", mountpoint="/"} '
        '/ node_filesystem_size_bytes{job="node", mountpoint="/"})'
    )
    p.append(stat("CPU", cpu, 0, 14, w=4, unit="percent", thresholds=PCT_STEPS))
    p.append(stat("Memory", mem, 4, 14, w=4, unit="percent", thresholds=PCT_STEPS))
    p.append(stat("Disk /", disk, 8, 14, w=4, unit="percent", thresholds=PCT_STEPS))
    p.append(stat("Uptime", 'time() - node_boot_time_seconds{job="node"}', 12, 14, w=4, unit="s"))
    p.append(
        timeseries(
            "CPU, memory and disk usage",
            [
                target(cpu, "CPU", "A"),
                target(mem, "Memory", "B"),
                target(disk, "Disk /", "C"),
            ],
            0,
            18,
            unit="percent",
            max_=100,
        )
    )
    p.append(
        timeseries(
            "Network traffic",
            [
                target(
                    'sum(rate(node_network_receive_bytes_total{job="node", device!="lo"}[5m]))',
                    "receive",
                    "A",
                ),
                target(
                    'sum(rate(node_network_transmit_bytes_total{job="node", device!="lo"}[5m]))',
                    "transmit",
                    "B",
                ),
            ],
            12,
            18,
            unit="Bps",
        )
    )

    p.append(row("Containers", 26))
    p.append(
        timeseries(
            "Container CPU (cores)",
            [
                target(
                    "sum by (name) "
                    '(rate(container_cpu_usage_seconds_total{job="cadvisor", name!=""}[5m]))',
                    "{{name}}",
                ),
            ],
            0,
            27,
        )
    )
    p.append(
        timeseries(
            "Container memory (working set)",
            [
                target(
                    'sum by (name) (container_memory_working_set_bytes{job="cadvisor", name!=""})',
                    "{{name}}",
                ),
            ],
            12,
            27,
            unit="bytes",
        )
    )

    p.append(row("Operations", 35))
    p.append(
        stat(
            "Last deploy",
            'acop_deploy_last_success{job="node"}',
            0,
            36,
            mappings=[{"type": "value", "options": {"0": {"text": "FAILED"}, "1": {"text": "OK"}}}],
            thresholds=RED_GREEN,
        )
    )
    p.append(
        stat(
            "Last deploy time",
            'acop_deploy_last_timestamp_seconds{job="node"} * 1000',
            4,
            36,
            unit="dateTimeFromNow",
        )
    )
    p.append(
        stat(
            "Watchdog restarts (24 h)",
            'increase(acop_watchdog_restarts_total{job="node"}[24h])',
            8,
            36,
            thresholds=[{"color": "green", "value": None}, {"color": "orange", "value": 1}],
        )
    )
    p.append(
        stat(
            "Watchdog",
            'acop_watchdog_gave_up{job="node"}',
            12,
            36,
            mappings=[
                {"type": "value", "options": {"0": {"text": "ACTIVE"}, "1": {"text": "GAVE UP"}}}
            ],
            thresholds=[{"color": "green", "value": None}, {"color": "red", "value": 1}],
        )
    )
    p.append(
        stat(
            "Firing alerts",
            'count(ALERTS{alertstate="firing"}) or vector(0)',
            16,
            36,
            w=8,
            thresholds=[{"color": "green", "value": None}, {"color": "red", "value": 1}],
        )
    )

    return {
        "uid": "acop-overview",
        "title": "Azure Cloud Ops - Overview",
        "tags": ["acop"],
        "timezone": "browser",
        "schemaVersion": 39,
        "version": 1,
        "editable": False,
        "refresh": "30s",
        "time": {"from": "now-6h", "to": "now"},
        "panels": p,
        "templating": {"list": []},
        "annotations": {"list": []},
    }


def render() -> str:
    global _next_id
    _next_id = 0
    return json.dumps(build(), indent=2) + "\n"


if __name__ == "__main__":
    text = render()
    if "--check" in sys.argv:
        if not OUT.exists() or OUT.read_text() != text:
            sys.exit(f"{OUT} is out of date: run python {Path(__file__).as_posix()}")
        print(f"{OUT.name} is up to date")
    else:
        OUT.parent.mkdir(parents=True, exist_ok=True)
        OUT.write_text(text)
        print(f"wrote {OUT}")
