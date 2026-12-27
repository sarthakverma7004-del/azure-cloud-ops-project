# Azure Cloud Deployment & Monitoring Platform

A system-health API built with FastAPI, intended to be containerized, deployed to
an Azure Linux VM with Terraform, and operated with CI/CD, Prometheus/Grafana
monitoring, alerting and controlled automated recovery.

> **Status:** Phases 1–2 complete (stable, tested API; Docker image). Azure,
> CI/CD and monitoring are not yet implemented; see [Roadmap](#roadmap).

## API

| Method | Path | Purpose | Success |
|---|---|---|---|
| GET | `/` | Service banner | `200 {"message": "..."}` |
| GET | `/health` | Liveness check, no dependencies | `200 {"status": "healthy"}` |
| GET | `/system-info` | Host CPU, memory, disk, uptime | `200` (see below) |
| GET | `/docs` | Interactive OpenAPI docs | `200` |

Example `/system-info` response:

```json
{
  "hostname": "vm",
  "cpu_usage_percent": 0.5,
  "memory_usage_percent": 6.4,
  "disk_usage_percent": 30.0,
  "uptime_seconds": 47
}
```

If metrics cannot be read, `/system-info` returns `503 {"detail": "System metrics
unavailable"}` and the cause is logged server-side. `/health` is unaffected.

### How CPU usage is measured

`cpu_usage_percent` is non-blocking. A baseline is taken once at startup
(0.1 s), and each reading reports average usage since the previous one. Readings
less than 0.5 s apart reuse the last value, because psutil measurements over
very short windows are unreliable. The previous implementation slept for 1 s per
request, which could exhaust the server's thread pool and delay `/health` under
load (measured: 2 ms → 1.6 s with 80 concurrent requests; now about 55 ms).

## Local development

Requirements: Python 3.12+ (developed on 3.14), Ubuntu or another Linux.

```bash
python3 -m venv venv
source venv/bin/activate
pip install -r requirements-dev.txt
```

Run the API:

```bash
uvicorn app.main:app --host 127.0.0.1 --port 8000
```

Then open <http://127.0.0.1:8000/docs>.

Run checks (the same ones CI will run):

```bash
pytest -v              # tests
ruff check .           # lint
ruff format --check .  # formatting
```

## Docker

Build and run:

```bash
docker build -t acop-api:local .
docker run -d --name acop-api -p 127.0.0.1:8000:8000 acop-api:local
curl http://127.0.0.1:8000/health
docker inspect acop-api --format '{{.State.Health.Status}}'   # "healthy" after ~10 s
```

Stop and remove: `docker stop acop-api && docker rm acop-api`.

Image design:

| Choice | Reason |
|---|---|
| `python:3.14-slim` base (overridable via `--build-arg PYTHON_IMAGE=...`) | Official, maintained, small; can be pinned to a digest |
| Dependencies installed before app code is copied | Code-only rebuilds reuse the cached dependency layer (~0.4 s) |
| Runs as `appuser` (UID 10001), code owned by root | A compromised process cannot modify the app or act as root |
| Allowlist `.dockerignore` (only `app/` and `requirements.txt`) | `.env`, keys, tests, `venv/` and `.git` can never enter the image |
| `HEALTHCHECK` on `/health` (30 s interval, 3 s timeout, 3 retries) | Docker marks a hung app `unhealthy` |
| Exec-form `CMD`, uvicorn as PID 1 | Receives `SIGTERM` directly; clean shutdown on `docker stop` |

Verified behaviour (container tests):

- Endpoints reachable from the host; startup to first healthy response ~0.9 s
- Idle memory ~33 MiB; dependency layer 18.4 MB on top of the base image
- `docker stop` completes in ~0.4 s with exit code 0
- A frozen process is marked `unhealthy` after 3 failed probes and returns to
  `healthy` once it resumes

## Project layout

```
app/
  main.py      HTTP endpoints, app startup, error handling
  system.py    metrics collection (CpuSampler, collect_system_info)
tests/
  test_api.py     endpoint behaviour, failure handling, latency regression
  test_system.py  CPU sampler unit tests (fake clock, no sleeping)
Dockerfile            container image definition
.dockerignore         allowlist of files sent to the Docker build
requirements.txt      runtime dependencies (pinned)
requirements-dev.txt  test and lint tools (never shipped in the image)
pyproject.toml        pytest and ruff configuration
```

## Known limitations

- **Inside a container**, `/system-info` describes the host, not the
  container. Measured with a 256 MB limit: psutil reported 8.0% memory (of the
  host's 7.8 GB) while the container actually used 12.8% of its limit.
  `uptime_seconds` is host uptime and `hostname` is the container ID.
  Container-level metrics will come from a dedicated exporter in Phase 6.
- `/health` is a liveness check only. It does not verify that metrics
  collection works.

## Roadmap

1. ✅ Audit and stabilize the application
2. ✅ Containerize with Docker
3. ⬜ Provision Azure infrastructure with Terraform
4. ⬜ Deploy to an Azure Linux VM
5. ⬜ CI/CD with GitHub Actions
6. ⬜ Monitoring with Prometheus, Grafana and Azure Monitor
7. ⬜ Alerting and incident response
8. ⬜ Controlled automated recovery
9. ⬜ End-to-end validation and documentation
