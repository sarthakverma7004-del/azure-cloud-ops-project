import uuid

import psutil
import pytest
from fastapi.testclient import TestClient

import app.main as main
from app.config import Settings
from app.metrics import token_is_valid


@pytest.fixture
def client():
    with TestClient(main.app) as c:
        yield c


def sample(name, **labels):
    return main.metrics.registry.get_sample_value(name, labels) or 0.0


def test_metrics_endpoint_exposes_expected_families(client):
    r = client.get("/metrics")
    assert r.status_code == 200
    assert r.headers["content-type"].startswith("text/plain")
    body = r.text
    for family in (
        "http_requests_total",
        "http_request_duration_seconds_bucket",
        "http_requests_in_progress",
        "app_info",
        "system_cpu_usage_percent",
        "system_memory_usage_percent",
        "system_disk_usage_percent",
        "system_uptime_seconds",
    ):
        assert family in body, family


def test_requests_are_counted_by_route_and_status(client):
    before = sample("http_requests_total", method="GET", route="/health", status="200")
    client.get("/health")
    client.get("/health")
    after = sample("http_requests_total", method="GET", route="/health", status="200")
    assert after - before == 2


def test_latency_is_observed(client):
    before = sample("http_request_duration_seconds_count", method="GET", route="/")
    client.get("/")
    assert sample("http_request_duration_seconds_count", method="GET", route="/") == before + 1


def test_unknown_paths_collapse_to_one_series(client):
    before = sample("http_requests_total", method="GET", route="unmatched", status="404")
    for _ in range(25):
        client.get(f"/scan/{uuid.uuid4()}")
    after = sample("http_requests_total", method="GET", route="unmatched", status="404")
    assert after - before == 25
    # No raw URL ever becomes a label value.
    assert "/scan/" not in client.get("/metrics").text


def test_errors_are_counted_with_their_status(client, monkeypatch):
    monkeypatch.setattr(psutil, "virtual_memory", lambda: 1 / 0)
    before = sample("http_requests_total", method="GET", route="/system-info", status="503")
    assert client.get("/system-info").status_code == 503
    after = sample("http_requests_total", method="GET", route="/system-info", status="503")
    assert after - before == 1


def test_broken_gauge_is_skipped_not_fatal(client, monkeypatch):
    monkeypatch.setattr(psutil, "disk_usage", lambda _: 1 / 0)
    r = client.get("/metrics")
    assert r.status_code == 200
    assert "system_disk_usage_percent" not in r.text
    assert "system_memory_usage_percent" in r.text


def test_in_progress_returns_to_zero(client):
    client.get("/health")
    assert sample("http_requests_in_progress") == 0


@pytest.fixture
def token_client(monkeypatch):
    monkeypatch.setattr(main, "settings", Settings(metrics_token="s3cret", app_version="t"))
    with TestClient(main.app) as c:
        yield c


def test_metrics_requires_token_when_configured(token_client):
    assert token_client.get("/metrics").status_code == 401
    wrong = {"Authorization": "Bearer nope"}
    assert token_client.get("/metrics", headers=wrong).status_code == 401
    right = {"Authorization": "Bearer s3cret"}
    assert token_client.get("/metrics", headers=right).status_code == 200


def test_token_does_not_protect_other_endpoints(token_client):
    assert token_client.get("/health").status_code == 200


@pytest.mark.parametrize(
    ("header", "expected"),
    [
        (None, False),
        ("", False),
        ("s3cret", False),
        ("Basic s3cret", False),
        ("Bearer wrong", False),
        ("Bearer s3cret", True),
        ("Bearer  s3cret ", True),
    ],
)
def test_token_is_valid(header, expected):
    assert token_is_valid(header, "s3cret") is expected


def test_unhandled_exception_counted_as_500():
    def boom():
        raise RuntimeError("simulated bug")

    main.app.add_api_route("/__boom", boom)
    try:
        with TestClient(main.app, raise_server_exceptions=False) as c:
            before = sample("http_requests_total", method="GET", route="/__boom", status="500")
            assert c.get("/__boom").status_code == 500
            after = sample("http_requests_total", method="GET", route="/__boom", status="500")
        assert after - before == 1
        assert sample("http_requests_in_progress") == 0
    finally:
        main.app.router.routes[:] = [
            r for r in main.app.router.routes if getattr(r, "path", None) != "/__boom"
        ]
