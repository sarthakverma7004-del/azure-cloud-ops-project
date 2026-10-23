import time

import psutil
import pytest
from fastapi.testclient import TestClient

from app.main import app

EXPECTED_KEYS = {
    "hostname",
    "cpu_usage_percent",
    "memory_usage_percent",
    "disk_usage_percent",
    "uptime_seconds",
}


@pytest.fixture
def client():
    # The context manager runs the app's startup (lifespan), which primes
    # the CPU sampler, exactly as uvicorn does in production.
    with TestClient(app) as c:
        yield c


def test_root(client):
    r = client.get("/")
    assert r.status_code == 200
    assert r.json() == {"message": "Azure Cloud Ops API is running"}


def test_health(client):
    r = client.get("/health")
    assert r.status_code == 200
    assert r.json() == {"status": "healthy"}


def test_system_info_shape_and_ranges(client):
    r = client.get("/system-info")
    assert r.status_code == 200
    data = r.json()
    assert set(data) == EXPECTED_KEYS
    assert isinstance(data["hostname"], str) and data["hostname"]
    for key in ("cpu_usage_percent", "memory_usage_percent", "disk_usage_percent"):
        assert 0.0 <= data[key] <= 100.0, key
    assert isinstance(data["uptime_seconds"], int)
    assert data["uptime_seconds"] >= 0


def test_system_info_does_not_block(client):
    # Regression test: the original code slept 1 s per request.
    start = time.perf_counter()
    for _ in range(10):
        assert client.get("/system-info").status_code == 200
    assert time.perf_counter() - start < 1.0


def test_system_info_returns_503_when_metrics_fail(client, monkeypatch, caplog):
    def broken():
        raise OSError("simulated /proc read failure")

    monkeypatch.setattr(psutil, "virtual_memory", broken)
    r = client.get("/system-info")
    assert r.status_code == 503
    assert r.json() == {"detail": "System metrics unavailable"}
    # Internal error text must not leak to the client, but must be logged.
    assert "simulated" not in r.text
    assert "simulated /proc read failure" in caplog.text


def test_health_unaffected_by_metrics_failure(client, monkeypatch):
    monkeypatch.setattr(psutil, "disk_usage", lambda _: 1 / 0)
    assert client.get("/system-info").status_code == 503
    assert client.get("/health").status_code == 200


def test_unknown_route_returns_404(client):
    assert client.get("/does-not-exist").status_code == 404
