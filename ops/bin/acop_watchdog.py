#!/usr/bin/env python3
"""Controlled automated recovery for the acop-api container.

Run once per invocation by a systemd timer (every 30 s). Each run:

1. Skips entirely while a deployment holds the deploy lock.
2. Checks the host first. If Docker is down or the disk is nearly full, a
   container restart cannot help, so it only reports the host problem.
3. Checks /health. Healthy resets the failure count.
4. Restarts the container only after N consecutive failed checks, never
   twice within the cooldown, and at most M times per hour. When the budget
   is used up it gives up and says so, instead of looping forever.
5. After a restart, waits for /health to answer before reporting success.

Every decision is logged to the journal; state lives in a JSON file and
metrics are written for node-exporter's textfile collector.

Uses only the Python standard library so it runs on a stock Ubuntu host.
"""

from __future__ import annotations

import argparse
import fcntl
import json
import logging
import os
import shutil
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request
from collections.abc import Callable
from dataclasses import asdict, dataclass, field
from enum import StrEnum
from pathlib import Path
from typing import Protocol

log = logging.getLogger("acop-watchdog")


class Outcome(StrEnum):
    SKIPPED_DEPLOY = "skipped_deploy_in_progress"
    HOST_DOCKER_DOWN = "host_docker_down"
    HOST_DISK_FULL = "host_disk_full"
    CONTAINER_MISSING = "container_missing"
    HEALTHY = "healthy"
    UNHEALTHY_WAITING = "unhealthy_below_threshold"
    COOLDOWN = "unhealthy_in_cooldown"
    GAVE_UP = "gave_up_restart_budget_exhausted"
    RESTARTED_RECOVERED = "restarted_and_recovered"
    RESTARTED_STILL_FAILING = "restarted_but_still_failing"


@dataclass
class Config:
    container: str = "acop-api"
    health_url: str = "http://127.0.0.1:8000/health"
    health_timeout: float = 3.0
    failure_threshold: int = 3  # consecutive failed checks before acting
    cooldown_seconds: int = 300  # minimum gap between restarts
    max_restarts: int = 3  # per window
    window_seconds: int = 3600
    recovery_timeout: int = 60  # how long to wait for /health after a restart
    min_free_disk_percent: float = 5.0
    disk_path: str = "/"
    state_file: Path = Path("/var/lib/acop/watchdog.json")
    lock_file: Path = Path("/run/acop-deploy.lock")
    textfile_dir: Path | None = Path("/var/lib/acop/textfile")


@dataclass
class State:
    consecutive_failures: int = 0
    restart_times: list[float] = field(default_factory=list)
    restarts_total: int = 0
    gave_up: bool = False
    last_outcome: str = ""

    @classmethod
    def load(cls, path: Path) -> State:
        try:
            data = json.loads(path.read_text())
            return cls(**{k: v for k, v in data.items() if k in cls.__dataclass_fields__})
        except FileNotFoundError:
            return cls()
        except (ValueError, TypeError):
            log.warning("state file %s is corrupt; starting fresh", path)
            return cls()

    def save(self, path: Path) -> None:
        path.parent.mkdir(parents=True, exist_ok=True)
        _atomic_write(path, json.dumps(asdict(self), indent=2))


class Docker(Protocol):
    def daemon_ok(self) -> bool: ...
    def container_status(self, name: str) -> str | None: ...  # None = no such container
    def restart(self, name: str) -> bool: ...


class DockerCli:
    """Thin wrapper around the docker CLI, with timeouts on every call."""

    def _run(self, *args: str, timeout: int = 15) -> subprocess.CompletedProcess:
        return subprocess.run(
            ["docker", *args], capture_output=True, text=True, timeout=timeout, check=False
        )

    def daemon_ok(self) -> bool:
        try:
            return self._run("info", "--format", "{{.ServerVersion}}", timeout=10).returncode == 0
        except (subprocess.TimeoutExpired, FileNotFoundError):
            return False

    def container_status(self, name: str) -> str | None:
        try:
            r = self._run("inspect", "--format", "{{.State.Status}}", name)
        except subprocess.TimeoutExpired:
            return "unknown"
        return r.stdout.strip() if r.returncode == 0 else None

    def restart(self, name: str) -> bool:
        try:
            r = self._run("restart", "--time", "10", name, timeout=60)
        except subprocess.TimeoutExpired:
            log.error("docker restart %s timed out", name)
            return False
        if r.returncode != 0:
            log.error("docker restart %s failed: %s", name, r.stderr.strip())
        return r.returncode == 0


def http_healthy(url: str, timeout: float) -> bool:
    try:
        with urllib.request.urlopen(url, timeout=timeout) as resp:  # noqa: S310 (fixed local URL)
            return resp.status == 200
    except (urllib.error.URLError, TimeoutError, ConnectionError, OSError):
        return False


def disk_free_percent(path: str) -> float:
    usage = shutil.disk_usage(path)
    return 100.0 * usage.free / usage.total


def deploy_in_progress(lock_file: Path) -> bool:
    """True if deploy.sh currently holds its flock on the lock file."""
    try:
        fd = os.open(lock_file, os.O_RDONLY)
    except FileNotFoundError:
        return False
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        fcntl.flock(fd, fcntl.LOCK_UN)
        return False
    except BlockingIOError:
        return True
    finally:
        os.close(fd)


class Watchdog:
    def __init__(
        self,
        cfg: Config,
        docker: Docker,
        health: Callable[[], bool],
        clock: Callable[[], float] = time.time,
        sleep: Callable[[float], None] = time.sleep,
        disk_free: Callable[[], float] | None = None,
        deploying: Callable[[], bool] | None = None,
    ) -> None:
        self.cfg = cfg
        self.docker = docker
        self.health = health
        self.clock = clock
        self.sleep = sleep
        self.disk_free = disk_free or (lambda: disk_free_percent(cfg.disk_path))
        self.deploying = deploying or (lambda: deploy_in_progress(cfg.lock_file))

    def run_once(self, state: State) -> Outcome:
        outcome = self._decide_and_act(state)
        state.last_outcome = outcome.value
        return outcome

    def _decide_and_act(self, s: State) -> Outcome:
        cfg = self.cfg
        now = self.clock()
        s.restart_times = [t for t in s.restart_times if now - t < cfg.window_seconds]

        if self.deploying():
            log.info("deployment in progress; not interfering")
            return Outcome.SKIPPED_DEPLOY

        # Host problems: restarting the container would not fix them and
        # could make things worse, so report and leave them to a person.
        if not self.docker.daemon_ok():
            log.error("HOST problem: Docker daemon is not responding; not restarting the app")
            s.gave_up = True
            return Outcome.HOST_DOCKER_DOWN
        free = self.disk_free()
        if free < cfg.min_free_disk_percent:
            log.error("HOST problem: only %.1f%% disk free; not restarting the app", free)
            s.gave_up = True
            return Outcome.HOST_DISK_FULL

        status = self.docker.container_status(cfg.container)
        if status is None:
            log.error("container %s does not exist; a deployment is needed", cfg.container)
            s.gave_up = True
            return Outcome.CONTAINER_MISSING

        if status == "running" and self.health():
            if s.consecutive_failures or s.gave_up:
                log.info("healthy again after %d failed checks", s.consecutive_failures)
            s.consecutive_failures = 0
            s.gave_up = False
            return Outcome.HEALTHY

        s.consecutive_failures += 1
        log.warning(
            "health check failed (%d/%d), container status=%s",
            s.consecutive_failures,
            cfg.failure_threshold,
            status,
        )
        if s.consecutive_failures < cfg.failure_threshold:
            return Outcome.UNHEALTHY_WAITING

        if s.restart_times and now - s.restart_times[-1] < cfg.cooldown_seconds:
            wait = cfg.cooldown_seconds - (now - s.restart_times[-1])
            log.warning("in cooldown after the last restart; next restart allowed in %.0fs", wait)
            return Outcome.COOLDOWN

        if len(s.restart_times) >= cfg.max_restarts:
            if not s.gave_up:
                log.critical(
                    "restart budget used up (%d restarts in %ds); giving up, manual action needed",
                    len(s.restart_times),
                    cfg.window_seconds,
                )
            s.gave_up = True
            return Outcome.GAVE_UP

        log.warning("restarting %s", cfg.container)
        s.restart_times.append(now)
        s.restarts_total += 1
        restarted = self.docker.restart(cfg.container)

        if restarted and self._wait_for_recovery():
            log.info("recovered: %s answers /health after restart", cfg.container)
            s.consecutive_failures = 0
            s.gave_up = False
            return Outcome.RESTARTED_RECOVERED

        log.error("%s is still unhealthy after restart", cfg.container)
        return Outcome.RESTARTED_STILL_FAILING

    def _wait_for_recovery(self) -> bool:
        deadline = self.clock() + self.cfg.recovery_timeout
        while self.clock() < deadline:
            if self.health():
                return True
            self.sleep(2)
        return False


def write_metrics(textfile_dir: Path, s: State, now: float) -> None:
    textfile_dir.mkdir(parents=True, exist_ok=True)
    body = (
        "# HELP acop_watchdog_last_run_timestamp_seconds Unix time of the last watchdog run.\n"
        "# TYPE acop_watchdog_last_run_timestamp_seconds gauge\n"
        f"acop_watchdog_last_run_timestamp_seconds {now:.0f}\n"
        "# HELP acop_watchdog_consecutive_failures Consecutive failed health checks.\n"
        "# TYPE acop_watchdog_consecutive_failures gauge\n"
        f"acop_watchdog_consecutive_failures {s.consecutive_failures}\n"
        "# HELP acop_watchdog_restarts_total Restarts performed by the watchdog.\n"
        "# TYPE acop_watchdog_restarts_total counter\n"
        f"acop_watchdog_restarts_total {s.restarts_total}\n"
        "# HELP acop_watchdog_gave_up 1 when the watchdog needs a person to step in.\n"
        "# TYPE acop_watchdog_gave_up gauge\n"
        f"acop_watchdog_gave_up {int(s.gave_up)}\n"
    )
    _atomic_write(textfile_dir / "acop_watchdog.prom", body, mode=0o644)


def _atomic_write(path: Path, text: str, mode: int = 0o600) -> None:
    fd, tmp = tempfile.mkstemp(dir=path.parent, prefix=f".{path.name}.")
    try:
        with os.fdopen(fd, "w") as f:
            f.write(text)
        os.chmod(tmp, mode)
        os.replace(tmp, path)
    except BaseException:
        Path(tmp).unlink(missing_ok=True)
        raise


def parse_args(argv: list[str]) -> Config:
    d = Config()
    p = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    p.add_argument("--container", default=d.container)
    p.add_argument("--health-url", default=d.health_url)
    p.add_argument("--failure-threshold", type=int, default=d.failure_threshold)
    p.add_argument("--cooldown-seconds", type=int, default=d.cooldown_seconds)
    p.add_argument("--max-restarts", type=int, default=d.max_restarts)
    p.add_argument("--window-seconds", type=int, default=d.window_seconds)
    p.add_argument("--recovery-timeout", type=int, default=d.recovery_timeout)
    p.add_argument("--min-free-disk-percent", type=float, default=d.min_free_disk_percent)
    p.add_argument("--state-file", type=Path, default=d.state_file)
    p.add_argument("--lock-file", type=Path, default=d.lock_file)
    p.add_argument("--textfile-dir", type=Path, default=d.textfile_dir)
    a = p.parse_args(argv)
    return Config(
        container=a.container,
        health_url=a.health_url,
        failure_threshold=a.failure_threshold,
        cooldown_seconds=a.cooldown_seconds,
        max_restarts=a.max_restarts,
        window_seconds=a.window_seconds,
        recovery_timeout=a.recovery_timeout,
        min_free_disk_percent=a.min_free_disk_percent,
        state_file=a.state_file,
        lock_file=a.lock_file,
        textfile_dir=a.textfile_dir,
    )


def main(argv: list[str] | None = None) -> int:
    logging.basicConfig(level=logging.INFO, format="%(levelname)s %(message)s", stream=sys.stdout)
    cfg = parse_args(sys.argv[1:] if argv is None else argv)
    state = State.load(cfg.state_file)
    watchdog = Watchdog(cfg, DockerCli(), lambda: http_healthy(cfg.health_url, cfg.health_timeout))
    outcome = watchdog.run_once(state)
    state.save(cfg.state_file)
    if cfg.textfile_dir:
        write_metrics(cfg.textfile_dir, state, time.time())
    print(f"outcome={outcome.value}")
    # Non-zero only when a person is needed, so `systemctl status` shows it.
    return 1 if state.gave_up else 0


if __name__ == "__main__":
    sys.exit(main())
