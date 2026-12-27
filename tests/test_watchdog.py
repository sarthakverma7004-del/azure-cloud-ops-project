"""Unit tests for the recovery watchdog's decision logic (no Docker needed)."""

import fcntl
import json
import os

import pytest

from acop_watchdog import Config, Outcome, State, Watchdog, deploy_in_progress, write_metrics


class FakeClock:
    def __init__(self, now: float = 10_000.0) -> None:
        self.now = now

    def __call__(self) -> float:
        return self.now

    def sleep(self, seconds: float) -> None:
        self.now += seconds


class FakeDocker:
    def __init__(self) -> None:
        self.daemon = True
        self.status: str | None = "running"
        self.restarts = 0
        self.restart_succeeds = True
        self.on_restart = None

    def daemon_ok(self) -> bool:
        return self.daemon

    def container_status(self, name: str) -> str | None:
        return self.status

    def restart(self, name: str) -> bool:
        self.restarts += 1
        if self.on_restart:
            self.on_restart()
        return self.restart_succeeds


class FakeHealth:
    def __init__(self, healthy: bool = True) -> None:
        self.healthy = healthy

    def __call__(self) -> bool:
        return self.healthy


@pytest.fixture
def env():
    clock, docker, health = FakeClock(), FakeDocker(), FakeHealth()
    state = {"disk": 50.0, "deploying": False}
    cfg = Config(
        failure_threshold=3,
        cooldown_seconds=300,
        max_restarts=3,
        window_seconds=3600,
        recovery_timeout=20,
    )
    wd = Watchdog(
        cfg,
        docker,
        health,
        clock=clock,
        sleep=clock.sleep,
        disk_free=lambda: state["disk"],
        deploying=lambda: state["deploying"],
    )
    return wd, State(), clock, docker, health, state


def fail_until_restart(docker, health):
    """App stays down until restarted, then recovers."""
    health.healthy = False
    docker.on_restart = lambda: setattr(health, "healthy", True)


def test_healthy_resets_counter(env):
    wd, s, _, docker, _, _ = env
    s.consecutive_failures = 2
    assert wd.run_once(s) is Outcome.HEALTHY
    assert s.consecutive_failures == 0
    assert docker.restarts == 0


def test_waits_for_threshold_before_restarting(env):
    wd, s, _, docker, health, _ = env
    fail_until_restart(docker, health)
    assert wd.run_once(s) is Outcome.UNHEALTHY_WAITING
    assert wd.run_once(s) is Outcome.UNHEALTHY_WAITING
    assert docker.restarts == 0
    assert wd.run_once(s) is Outcome.RESTARTED_RECOVERED
    assert docker.restarts == 1
    assert s.consecutive_failures == 0
    assert s.restarts_total == 1


def test_single_blip_never_restarts(env):
    wd, s, _, docker, health, _ = env
    health.healthy = False
    wd.run_once(s)
    health.healthy = True
    wd.run_once(s)
    health.healthy = False
    wd.run_once(s)
    assert docker.restarts == 0


def test_cooldown_blocks_back_to_back_restarts(env):
    wd, s, clock, docker, health, _ = env
    health.healthy = False  # restart does not fix it
    for _ in range(3):
        wd.run_once(s)
    assert docker.restarts == 1
    clock.now += 60
    assert wd.run_once(s) is Outcome.COOLDOWN
    assert docker.restarts == 1
    clock.now += 300
    assert wd.run_once(s) is Outcome.RESTARTED_STILL_FAILING
    assert docker.restarts == 2


def test_gives_up_after_budget_and_stops_restarting(env):
    wd, s, clock, docker, health, _ = env
    health.healthy = False
    outcomes = []
    for _ in range(40):  # 40 checks, 31 s apart: ~20 minutes of an outage
        outcomes.append(wd.run_once(s))
        clock.now += 31
    assert docker.restarts == 3, "never more than max_restarts per window"
    assert Outcome.GAVE_UP in outcomes
    assert s.gave_up is True
    assert outcomes[-1] is Outcome.GAVE_UP


def test_budget_refills_after_window(env):
    wd, s, clock, docker, health, _ = env
    health.healthy = False
    for _ in range(40):
        wd.run_once(s)
        clock.now += 31
    assert docker.restarts == 3
    clock.now += 3600
    wd.run_once(s)
    assert docker.restarts == 4


def test_recovery_clears_gave_up(env):
    wd, s, _, _, health, _ = env
    s.gave_up = True
    s.consecutive_failures = 9
    health.healthy = True
    assert wd.run_once(s) is Outcome.HEALTHY
    assert s.gave_up is False


@pytest.mark.parametrize("status", ["exited", "restarting", "paused"])
def test_non_running_container_counts_as_failure(env, status):
    wd, s, _, docker, health, _ = env
    docker.status = status
    health.healthy = True  # even if something else answers on the port
    assert wd.run_once(s) is Outcome.UNHEALTHY_WAITING


def test_docker_down_is_a_host_problem(env):
    wd, s, _, docker, health, _ = env
    docker.daemon = False
    health.healthy = False
    for _ in range(5):
        assert wd.run_once(s) is Outcome.HOST_DOCKER_DOWN
    assert docker.restarts == 0
    assert s.gave_up is True


def test_full_disk_is_a_host_problem(env):
    wd, s, _, docker, health, st = env
    st["disk"] = 2.0
    health.healthy = False
    for _ in range(5):
        assert wd.run_once(s) is Outcome.HOST_DISK_FULL
    assert docker.restarts == 0


def test_missing_container_needs_a_deploy(env):
    wd, s, _, docker, _, _ = env
    docker.status = None
    assert wd.run_once(s) is Outcome.CONTAINER_MISSING
    assert docker.restarts == 0
    assert s.gave_up is True


def test_never_interferes_with_a_deploy(env):
    wd, s, _, docker, health, st = env
    st["deploying"] = True
    health.healthy = False
    for _ in range(10):
        assert wd.run_once(s) is Outcome.SKIPPED_DEPLOY
    assert docker.restarts == 0
    assert s.consecutive_failures == 0


def test_failed_docker_restart_is_reported(env):
    wd, s, _, docker, health, _ = env
    health.healthy = False
    docker.restart_succeeds = False
    for _ in range(3):
        outcome = wd.run_once(s)
    assert outcome is Outcome.RESTARTED_STILL_FAILING


def test_state_round_trip_and_corruption(tmp_path):
    p = tmp_path / "state.json"
    State(consecutive_failures=2, restarts_total=5, restart_times=[1.0], gave_up=True).save(p)
    loaded = State.load(p)
    assert (loaded.consecutive_failures, loaded.restarts_total, loaded.gave_up) == (2, 5, True)
    p.write_text("{not json")
    assert State.load(p) == State()
    assert State.load(tmp_path / "missing.json") == State()


def test_metrics_file(tmp_path):
    write_metrics(tmp_path, State(consecutive_failures=1, restarts_total=4, gave_up=True), 123.0)
    text = (tmp_path / "acop_watchdog.prom").read_text()
    assert "acop_watchdog_restarts_total 4" in text
    assert "acop_watchdog_gave_up 1" in text
    assert "acop_watchdog_last_run_timestamp_seconds 123" in text
    assert oct((tmp_path / "acop_watchdog.prom").stat().st_mode & 0o777) == "0o644"


def test_deploy_lock_detection(tmp_path):
    lock = tmp_path / "deploy.lock"
    assert deploy_in_progress(lock) is False  # no file yet
    fd = os.open(lock, os.O_CREAT | os.O_WRONLY)
    try:
        assert deploy_in_progress(lock) is False  # file exists, nobody holds it
        fcntl.flock(fd, fcntl.LOCK_EX)
        assert deploy_in_progress(lock) is True
    finally:
        os.close(fd)
    assert deploy_in_progress(lock) is False


def test_state_file_is_valid_json(tmp_path):
    p = tmp_path / "s.json"
    State().save(p)
    assert json.loads(p.read_text())["consecutive_failures"] == 0
