# Portfolio and résumé summary

Use only the lines you can back up. The ones marked † become true once you
have deployed to Azure and run the drills; until then, leave them out.

## One-paragraph summary

Built and operated a containerised Python API on Azure, end to end:
infrastructure as code with Terraform (VNet, NSG, VM, container registry,
managed identities, Azure Monitor alerts and a budget), CI/CD with GitHub
Actions using OpenID Connect and a manual approval gate, deployments with
automatic health-checked rollback, Prometheus, Grafana and Alertmanager
monitoring with 13 unit-tested alert rules and runbooks, and a bounded
self-healing watchdog. Every component is covered by automated tests, from
unit tests to integration tests against a real Docker daemon and a real
Prometheus/Alertmanager stack.

## Résumé bullets

- Provisioned Azure infrastructure (26 resources) with Terraform: least-privilege NSG rules, SSH-key-only VM, Entra ID managed identities instead of registry passwords, and Azure Monitor and budget alerts; enforced the security rules with offline `terraform test` cases, Trivy and Checkov in CI.
- Built a GitHub Actions pipeline with OIDC federation (no stored cloud secrets), a manual approval environment, image vulnerability scanning and SHA-tagged images, deploying through `az vm run-command` so CI never needs SSH access.
- Wrote a deployment script that health-checks every release and automatically rolls back crashing or hanging versions; covered it with a 25-check integration test against real Docker.
- Instrumented a FastAPI service with Prometheus metrics (request rate, latency histogram, errors; bounded label cardinality; token-protected endpoint) and built Grafana dashboards and 13 alert rules with promtool unit tests and runbooks.
- Implemented automated recovery with retry thresholds, cooldowns and a restart budget, distinguishing app failures from host failures (Docker down, disk full) to avoid restart loops.
- Found and fixed a thread-pool starvation bug in which a blocking CPU sample raised health-check latency from 2 ms to 1.6 s under load (now 55 ms), and added a regression test for it.
- † Ran failure drills on the live system (frozen process, bad release, disk pressure, VM outage) and verified detection, alerting and recovery for each.

## Talking points for interviews

- **Why a VM and not Kubernetes?** To show the fundamentals (networking,
  identity, service management, observability) at hobby-project cost. The same
  patterns map to AKS: health probes, rollouts, Prometheus.
- **How do you stop a self-healing script making things worse?** Threshold,
  cooldown, restart budget, no action on host problems or during deploys, and
  an alert when it gives up.
- **What happens if the VM itself dies?** In-VM monitoring dies too, so Azure
  Monitor alerts on platform metrics cover that case.
- **How are secrets handled?** No secrets in Git or GitHub. OIDC for CI,
  managed identity for registry pulls, and runtime secrets generated on the VM
  with each container mounting only its own.
- **What would you change for production?** Two instances behind a load
  balancer with TLS, remote Terraform state, ACR Premium with a private
  endpoint, and monitoring off the monitored host.
