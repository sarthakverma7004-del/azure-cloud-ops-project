# Verification report

What has been tested, how, and with what result. "Verified" means the check
was actually run and passed. Anything not run is listed as unverified.

## Environment used

The project was built and tested in an isolated Linux sandbox (Ubuntu 24.04,
Docker 29, Python 3.14.6 and 3.12), not in Azure. That sandbox could not reach
Docker Hub, so container tests used a stand-in base image: the same CPython
3.14 on an Ubuntu minimal root filesystem. The `Dockerfile` itself is
unchanged and defaults to the official `python:3.14-slim`.

Phase 1 was also verified on the developer's Ubuntu 26.04 VM (11/11 tests on
Python 3.14.4).

## Results

| Area | Check | Tool | Result |
|---|---|---|---|
| App | Unit tests: endpoints, failure handling, metrics, auth, cardinality | pytest | 59/59 passed |
| App | Lint and formatting | ruff | clean |
| App | `/system-info` latency, 1 request | curl | 1,003 ms → 1.9 ms after the Phase 1 fix |
| App | `/health` latency during 80 concurrent `/system-info` requests | curl | 1,622 ms → 55 ms |
| Container | Smoke test: non-root, healthy, endpoints, 401 on `/metrics`, no `.env`/tests in image, read-only code, graceful stop | `scripts/container_smoke_test.sh` | 13/13 passed; stop in 467 ms |
| Container | Dockerfile lint | hadolint | clean |
| Container | App layers on top of the base image | docker history | 20.1 MB dependencies, 33 kB code |
| Terraform | Format and validation against azurerm 5.16 | `terraform fmt`, `terraform validate` | valid |
| Terraform | Offline plan and apply tests with a mocked provider: NSG rules, no password login, ACR admin off, OIDC subject, role scopes, input validation | `terraform test` | 5 runs, 12 assertions, all passed |
| Terraform | Security scan | trivy config | 0 findings (3 accepted with written justification) |
| Terraform | Security scan | checkov | 172 passed, 0 failed, 10 skipped (all need ACR Premium or are documented trade-offs) |
| Terraform | First-boot config | cloud-init schema | valid |
| Deploy | First deploy, upgrade, crash-on-start rolled back, hang rolled back, manual rollback, idempotent redeploy, injection refused, concurrent deploy refused, container hardening applied | `tests/integration/test_deploy_rollback.sh` with real Docker | 26/26 passed; a crashing release is rolled back in about 6 s |
| Deploy | VM installer: secret permissions, idempotency, email on/off, injection rejected, self-reinstall | throwaway container, stubbed systemd | passed |
| Deploy | Remote script builder rejects shell injection in the image name | bash | passed |
| Alerting | Rule syntax | promtool check rules | 13 rules |
| Alerting | Rule unit tests: firing and non-firing cases | promtool test rules | 14 test groups, 23 evaluations, all passed |
| Alerting | Alertmanager config, with and without email | amtool check-config | valid |
| Monitoring | Real Prometheus 2.45, Alertmanager 0.26, node-exporter 1.7 against the real app: token-authenticated scrape, bounded labels, all 39 dashboard and alert queries run, ApiDown and DeploymentFailed reach Alertmanager and resolve, no false alerts | `tests/integration/test_monitoring_stack.sh` | 14/14 passed |
| Monitoring | Compose file | docker compose config | valid |
| Monitoring | Dashboard JSON matches its generator | build_dashboard.py --check | up to date |
| Recovery | Decision logic: threshold, blips, cooldown, budget and refill, host problems, deploy lock, corrupt state | pytest (19 tests) | passed |
| Recovery | Frozen API restarted and verified; deploy never interrupted; never-healthy app gets exactly 2 restarts then gives up; missing container reported | `tests/integration/test_watchdog_recovery.sh` with real Docker | 12/12 passed |
| Recovery | Runs on the VM's Python 3.12 | pytest on 3.12 | 28/28 passed |
| CI/CD | Workflow syntax, expressions and embedded shell | actionlint (+ shellcheck) | clean |
| Shell | All scripts | shellcheck | clean |
| Docs | Every alert links to an existing runbook section and has a unit test | pytest | passed |

## Not yet verified (needs your Azure account and GitHub)

| Item | Why not | How to verify |
|---|---|---|
| `terraform plan` / `apply` against real Azure | Needs your subscription; costs money | [deployment.md](deployment.md) step 4. Expect 26 resources |
| ACR pull with the VM's managed identity | Needs a real VM and ACR | First deploy succeeds; `journalctl -t acop-deploy` shows the pull |
| GitHub Actions runs (CI and deploy) | Needs the repo on GitHub with Actions | Push; every CI job is green |
| OIDC login and run-command deploy | Needs Azure and GitHub together | First approved Deploy run ends with `result=success` |
| Official `python:3.14-slim` image size | Docker Hub unreachable here | `docker images acop-api` on your VM or in CI's summary |
| Grafana rendering the dashboard | Grafana unavailable here; queries were checked against Prometheus | Open the dashboard through the tunnel |
| cAdvisor metrics and the two container alerts | cAdvisor unavailable here; alert logic unit-tested | Prometheus target `cadvisor` is UP; run drill 1 |
| Prometheus 3.5 / Alertmanager 0.28 (the versions in compose) | Tested with Ubuntu's 2.45 / 0.26; configs use no version-specific features | `docker compose logs prometheus` shows no config errors |
| Azure Monitor alerts and budget emails | Needs Azure | Drill 5 in [operations](operations.md#failure-drills-portfolio-evidence) |
| Email delivery from Alertmanager | Needs SMTP credentials | Deployment step 8, then drill 1 |

After deploying, run the five failure drills in
[operations.md](operations.md#failure-drills-portfolio-evidence) and keep the
screenshots. They are the evidence that closes this table.
