"""System metrics collection.

Kept separate from the HTTP layer so it can be unit-tested and later reused
by a Prometheus metrics exporter.
"""

import socket
import threading
import time
from collections.abc import Callable

import psutil

# psutil documents that CPU percentages measured over windows shorter than
# ~0.1 s are unreliable. Readings closer together than this reuse the last value.
MIN_SAMPLE_INTERVAL_SECONDS = 0.5


class CpuSampler:
    """Non-blocking CPU usage reader.

    psutil.cpu_percent(interval=N) sleeps the calling thread for N seconds.
    In FastAPI, sync handlers run in a shared thread pool (40 threads by
    default), so concurrent slow calls starve every other endpoint,
    including /health.

    interval=None instead returns usage since the previous call, instantly.
    This class primes that baseline once and enforces a minimum window so
    back-to-back requests don't report noise from a few-millisecond window.
    """

    def __init__(
        self,
        cpu_percent: Callable[..., float] = psutil.cpu_percent,
        clock: Callable[[], float] = time.monotonic,
        min_interval: float = MIN_SAMPLE_INTERVAL_SECONDS,
    ) -> None:
        self._cpu_percent = cpu_percent
        self._clock = clock
        self._min_interval = min_interval
        self._lock = threading.Lock()
        self._value: float | None = None
        self._last_sample: float | None = None

    def prime(self) -> None:
        """Take one short blocking sample so the first request gets real data.

        Called once at application startup, not per request.
        """
        with self._lock:
            self._value = self._cpu_percent(interval=0.1)
            self._last_sample = self._clock()

    def read(self) -> float:
        with self._lock:
            if self._last_sample is None:
                # Not primed (e.g. used outside the app lifespan): establish a
                # baseline now. This costs at most 0.1 s, once.
                self._value = self._cpu_percent(interval=0.1)
                self._last_sample = self._clock()
            elif self._clock() - self._last_sample >= self._min_interval:
                self._value = self._cpu_percent(interval=None)
                self._last_sample = self._clock()
            return self._value


def collect_system_info(cpu_sampler: CpuSampler) -> dict:
    """Return a snapshot of host health. Raises psutil/OS errors to the caller."""
    return {
        "hostname": socket.gethostname(),
        "cpu_usage_percent": cpu_sampler.read(),
        "memory_usage_percent": psutil.virtual_memory().percent,
        "disk_usage_percent": psutil.disk_usage("/").percent,
        "uptime_seconds": int(time.time() - psutil.boot_time()),
    }
