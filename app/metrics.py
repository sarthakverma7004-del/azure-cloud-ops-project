"""Prometheus instrumentation for the API.

Exposes request metrics (count, latency, errors) and the same host gauges as
/system-info. Labels are kept bounded: the route label is the matched route
template (e.g. "/system-info"), never the raw URL, and every unknown path
collapses to "unmatched". This stops a scanner hitting random URLs from
creating unlimited time series in Prometheus.
"""

import logging
import secrets
import time

import psutil
from prometheus_client import (
    CONTENT_TYPE_LATEST,
    CollectorRegistry,
    Counter,
    Gauge,
    Histogram,
    generate_latest,
)
from prometheus_client.core import GaugeMetricFamily
from prometheus_client.registry import Collector
from starlette.requests import Request
from starlette.responses import Response

from app.system import CpuSampler

logger = logging.getLogger(__name__)

UNMATCHED_ROUTE = "unmatched"

# Buckets sized for a lightweight JSON API: most requests take 1-50 ms.
LATENCY_BUCKETS = (0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1.0, 2.5, 5.0)


class SystemCollector(Collector):
    """Reads host gauges at scrape time, so values are never stale.

    A failing psutil call drops only that gauge and is logged, so one broken
    metric never takes down the whole /metrics response.
    """

    def __init__(self, cpu_sampler: CpuSampler) -> None:
        self._cpu = cpu_sampler

    def collect(self):
        readers = {
            "system_cpu_usage_percent": ("Host CPU usage percent.", self._cpu.read),
            "system_memory_usage_percent": (
                "Host memory usage percent.",
                lambda: psutil.virtual_memory().percent,
            ),
            "system_disk_usage_percent": (
                "Usage percent of the root filesystem.",
                lambda: psutil.disk_usage("/").percent,
            ),
            "system_uptime_seconds": (
                "Seconds since host boot.",
                lambda: time.time() - psutil.boot_time(),
            ),
        }
        for name, (doc, read) in readers.items():
            try:
                value = float(read())
            except Exception:
                logger.exception("Failed to read metric %s", name)
                continue
            yield GaugeMetricFamily(name, doc, value=value)


class Metrics:
    """All metrics live in their own registry so tests get a clean slate."""

    def __init__(self, cpu_sampler: CpuSampler, app_version: str) -> None:
        self.registry = CollectorRegistry()
        self.requests = Counter(
            "http_requests_total",
            "HTTP requests handled, by method, route template and status code.",
            ["method", "route", "status"],
            registry=self.registry,
        )
        self.latency = Histogram(
            "http_request_duration_seconds",
            "HTTP request latency in seconds, by method and route template.",
            ["method", "route"],
            buckets=LATENCY_BUCKETS,
            registry=self.registry,
        )
        self.in_progress = Gauge(
            "http_requests_in_progress",
            "HTTP requests currently being handled.",
            registry=self.registry,
        )
        info = Gauge(
            "app_info",
            "Constant 1, labelled with the running application version.",
            ["version"],
            registry=self.registry,
        )
        info.labels(version=app_version).set(1)
        self.registry.register(SystemCollector(cpu_sampler))

    def render(self) -> Response:
        return Response(generate_latest(self.registry), media_type=CONTENT_TYPE_LATEST)


def route_label(request: Request) -> str:
    # Starlette stores the matched route in the scope after routing.
    route = request.scope.get("route")
    path = getattr(route, "path", None)
    return path if isinstance(path, str) else UNMATCHED_ROUTE


def token_is_valid(authorization: str | None, expected: str) -> bool:
    if not authorization or not authorization.startswith("Bearer "):
        return False
    supplied = authorization.removeprefix("Bearer ").strip()
    # Constant-time comparison avoids leaking the token through timing.
    return secrets.compare_digest(supplied.encode(), expected.encode())
