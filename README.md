# Azure Cloud Deployment & Monitoring Platform

[![CI](https://github.com/sarthakverma7004-del/azure-cloud-ops-project/actions/workflows/ci.yml/badge.svg)](https://github.com/sarthakverma7004-del/azure-cloud-ops-project/actions/workflows/ci.yml)

A system-health API (Python, FastAPI) that is containerised with Docker,
provisioned on Azure with Terraform, delivered by an approval-gated GitHub
Actions pipeline, observed with Prometheus, Grafana and Alertmanager, and kept
running by a bounded self-healing watchdog.

```mermaid
flowchart LR
    push[git push] --> ci[CI: tests, scans,<br/>integration tests]
    ci --> approve{{manual approval}}
    approve -->|OIDC| acr[Azure Container Registry]
    approve -->|run-command| vm[Azure VM]
    acr -->|managed identity| vm
    vm --> api[API container]
    vm --> mon[Prometheus · Grafana<br/>Alertmanager]
    vm --> wd[Recovery watchdog]
    mon -->|alerts| you[You]
```

See [architecture](docs/architecture.md) for the full picture and the reasoning
behind each design choice.

## Status

| Phase | Status |
|---|---|
| 1. Stabilise the application | ✅ Done, tested |
| 2. Containerise with Docker | ✅ Done, tested |
| 3. Terraform for Azure | ✅ Written, validated and tested offline. **Apply pending** ([deployment](docs/deployment.md)) |
| 4. Deploy to the Azure VM, with rollback | ✅ Written, integration-tested with Docker. **First Azure deploy pending** |
| 5. CI/CD with GitHub Actions | ✅ Written and linted. **First run pending** (needs the repo variables) |
| 6. Monitoring: Prometheus, Grafana, Azure Monitor | ✅ Done, end-to-end tested with real Prometheus |
| 7. Alerting and runbooks | ✅ 13 rules, unit-tested; [runbooks](docs/runbooks.md) |
| 8. Automated recovery | ✅ Done, integration-tested with Docker |
| 9. Validation and documentation | ✅ [Verification report](docs/verification.md); live drills pending deploy |

"Pending" items need an Azure subscription and GitHub Actions, and haven't
been run yet. [verification.md](docs/verification.md) lists exactly what has
and hasn't been tested.

## API

| Method | Path | Purpose |
|---|---|---|
| GET | `/` | Service banner |
| GET | `/health` | Liveness check, no dependencies, always fast |
| GET | `/system-info` | Host CPU, memory, disk and uptime (`503` if they can't be read) |
| GET | `/metrics` | Prometheus metrics; requires `Authorization: Bearer <METRICS_TOKEN>` when set |
| GET | `/docs` | Interactive OpenAPI docs |

```json
{"hostname": "vm", "cpu_usage_percent": 0.5, "memory_usage_percent": 6.4,
 "disk_usage_percent": 30.0, "uptime_seconds": 47}
```

| Environment variable | Default | Meaning |
|---|---|---|
| `METRICS_TOKEN` | unset (open) | Bearer token required for `/metrics`. Always set in production; `install.sh` generates it |
| `APP_VERSION` | `dev` | Shown in the `app_info` metric and on the dashboard; the deploy sets it to the git SHA |

CPU usage is sampled without blocking. The original version slept for one
second per request, which starved the server's thread pool: `/health` rose
from 2 ms to 1.6 s under 80 concurrent requests. It now stays at about 55 ms.

## Run it locally

```bash
python3 -m venv venv && source venv/bin/activate
pip install -r requirements-dev.txt
uvicorn app.main:app --host 127.0.0.1 --port 8000     # then open http://127.0.0.1:8000/docs
```

Or in Docker:

```bash
docker build -t acop-api:local .
docker run -d --name acop-api -p 127.0.0.1:8000:8000 acop-api:local
scripts/container_smoke_test.sh acop-api:local
```

## Tests

| Command | What it checks |
|---|---|
| `pytest` | 59 unit tests: API, metrics, recovery logic, config rendering, docs consistency |
| `ruff check . && ruff format --check .` | Lint and formatting |
| `cd infra/terraform && terraform init -backend=false && terraform test` | Infrastructure rules, offline (mocked Azure) |
| `promtool test rules ops/monitoring/prometheus/tests/alerts.test.yml` | Every alert fires when it should and stays quiet otherwise |
| `scripts/container_smoke_test.sh <image>` | Image runs hardened, non-root, healthy, protected `/metrics` |
| `GOOD_IMAGE=<image> tests/integration/test_deploy_rollback.sh` | Deploy, upgrade, automatic and manual rollback (real Docker) |
| `GOOD_IMAGE=<image> tests/integration/test_watchdog_recovery.sh` | Restart of a frozen API, give-up after the restart budget (real Docker) |
| `tests/integration/test_monitoring_stack.sh` | Real Prometheus and Alertmanager: scraping, queries, alerts firing and resolving |

CI runs all of them on every push and pull request.

## Deploy to Azure

Follow [docs/deployment.md](docs/deployment.md). In short: `terraform apply`,
create a protected `production` environment on GitHub, set six repository
variables from `terraform output`, and merge to `main`. It costs about
US$45 a month while the VM runs; see [cost and cleanup](docs/cost-and-cleanup.md),
including how to pause it or delete everything.

## Repository layout

```
app/                     FastAPI application (config, metrics, system readings)
tests/                   unit tests; tests/integration/ for Docker and Prometheus tests
Dockerfile               python:3.14-slim, UID 10001, health check
infra/terraform/         Azure infrastructure, cloud-init, offline tests
ops/bin/                 deploy.sh, install.sh, acop_watchdog.py, render_alertmanager.py
ops/systemd/             watchdog service and timer
ops/monitoring/          docker compose stack, Prometheus rules and tests, Grafana
scripts/                 smoke test, remote deploy script builder
.github/                 CI and deploy workflows, Dependabot
docs/                    architecture, deployment, operations, runbooks, costs, verification
```

## Documentation

- [Architecture and design decisions](docs/architecture.md)
- [First-time deployment](docs/deployment.md)
- [Operations: deploy, roll back, rotate secrets, pause, failure drills](docs/operations.md)
- [Runbooks for every alert](docs/runbooks.md)
- [Cost and cleanup](docs/cost-and-cleanup.md)
- [Verification report](docs/verification.md)
- [Portfolio and résumé summary](docs/portfolio-summary.md)

## Security notes

- No secrets in Git or GitHub. CI logs in to Azure with OpenID Connect; the VM
  pulls images with its managed identity; runtime secrets are generated on the VM.
- Inbound access is limited to SSH from your IP and the API from configured
  CIDRs. Grafana, Prometheus and Alertmanager are reachable only through an SSH tunnel.
- The API container runs as a non-root user with a read-only filesystem, no
  Linux capabilities and resource limits.
- Accepted trade-offs (public IP, ACR Basic, outbound internet on 80/443) are
  documented next to the code they apply to.
