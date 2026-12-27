# Runbooks

One section per alert. Each alert's `runbook` annotation links here.

**Before you start:** open the admin tunnel from your machine (see
[operations](operations.md#open-the-admin-uis)), then SSH in:

```bash
ssh azureuser@<vm-ip>
```

Useful on the VM:

| Command | Shows |
|---|---|
| `sudo docker ps -a` | Every container and its state |
| `sudo docker logs --tail 100 acop-api` | Recent API logs |
| `sudo /opt/acop/bin/deploy.sh --status` | Running, current and previous image |
| `journalctl -t acop-deploy -n 50` | Deployment history |
| `journalctl -u acop-watchdog -n 50` | Every watchdog decision |
| `systemctl list-timers acop-watchdog.timer` | When the watchdog last and next runs |
| `df -h /` and `free -m` | Disk and memory |

---

## ApiDown

**Detects:** Prometheus has failed to scrape the API for 1 minute.
**Why it matters:** the service is down for users, or Prometheus can no longer see it.
**Trigger:** `up{job="api"} == 0` for 1 m. Critical.

**Investigate**
1. `curl -s localhost:8000/health` on the VM. If it answers, the API is up and the problem is the scrape. Go to step 4.
2. `sudo docker ps -a --filter name=acop-api`. Is it `Up`, `Restarting` or `Exited`?
3. `sudo docker logs --tail 100 acop-api` for the crash reason. `journalctl -u acop-watchdog -n 20` shows whether the watchdog has already acted.
4. If the API answers but the scrape fails, open Prometheus at <http://localhost:9090/targets>. A `401` there means the metrics token in the app and in Prometheus differ. Re-run the deploy, which rewrites both from `/etc/acop/secrets/metrics_token`.

**Fix**
- Crashing after a deploy: roll back with `sudo /opt/acop/bin/deploy.sh --rollback`, or re-run the Deploy workflow with an earlier `image_tag`.
- Stopped by hand: `sudo docker start acop-api`.
- Host problem (disk, memory): see the matching runbook below.

**Verify recovery:** `curl -s localhost:8000/health` returns `{"status":"healthy"}`; the target is `UP` in Prometheus; the alert resolves within about 1 minute.

## ApiHighErrorRate

**Detects:** more than 5% of real requests (not `/metrics`) return 5xx for 5 minutes, at more than 0.1 requests/s.
**Why it matters:** users are getting errors while the service still looks "up".
**Trigger:** see `alerts.yml`. Warning.

**Investigate**
1. In Grafana, check **Request rate by route and status** to see which route returns 5xx.
2. `503` from `/system-info` means psutil could not read host metrics. `sudo docker logs acop-api | grep "Failed to collect"` shows the cause.
3. `500` means an unhandled exception. The traceback is in `docker logs`.
4. Did it start right after a deploy? Compare the time with `journalctl -t acop-deploy`.

**Fix:** roll back if it began with a release. For 503s from `/system-info`, check the host first: a full disk or a missing `/proc` mount.
**Verify recovery:** the error ratio panel drops below 1% and the alert resolves after 5 minutes.

## ApiHighLatency

**Detects:** p95 latency of real requests above 500 ms for 10 minutes.
**Why it matters:** this API normally answers in a few milliseconds, so slowness means resource starvation.
**Trigger:** histogram p95 over 5 m > 0.5 s for 10 m. Warning.

**Investigate**
1. Grafana **Host** row: is CPU at 100%? On a B-series VM, check the `CPU Credits Remaining` metric in the Azure portal. When credits run out, the VM is throttled.
2. **Containers** row: is `acop-api` near its 1-CPU or 256 MiB limit?
3. **Request rate**: a traffic spike? `sudo docker logs acop-api | tail` shows the clients.

**Fix:** stop the noisy neighbour (`docker stats` shows which container). Block abusive clients by tightening `api_source_cidrs` in Terraform. Move to a non-burstable size (`vm_size`) if credits keep running out.
**Verify recovery:** the p95 panel returns to single-digit milliseconds.

## HostHighCpu

**Detects:** host CPU above 90% for 15 minutes. Azure Monitor sends a matching email alert, plus one when CPU credits run low.
**Why it matters:** B-series VMs are throttled to a baseline once credits are gone, which slows everything.
**Trigger:** node-exporter CPU > 90% for 15 m. Warning.

**Investigate:** `top -o %CPU` on the VM; `sudo docker stats --no-stream` to see per-container CPU.
**Fix:** stop or limit the process responsible. If the load is legitimate, resize the VM: change `vm_size` and run `terraform apply`. The VM restarts during the resize.
**Verify recovery:** the CPU panel stays below 70%.

## HostHighMemory

**Detects:** host memory above 90% for 10 minutes.
**Why it matters:** the kernel's OOM killer will start killing processes, possibly Docker or Prometheus.
**Trigger:** `1 - MemAvailable/MemTotal > 90%` for 10 m. Warning.

**Investigate:** `free -m`; `sudo docker stats --no-stream`; `ps aux --sort=-rss | head`.
**Fix:** each container has a memory limit (API 256 MiB, Prometheus 512 MiB). If Prometheus is growing, lower `--storage.tsdb.retention.time` in the compose file. If the whole stack legitimately needs more, use a larger `vm_size`.
**Verify recovery:** the memory panel falls below 80%.

## HostDiskSpaceLow

Covers **HostDiskSpaceLow** (below 15% free, warning) and **HostDiskSpaceCritical** (below 5% free, critical).

**Why it matters:** with a full disk, Docker cannot write logs or layers, Prometheus stops storing data and the API can fail. Below 5% free, the watchdog deliberately does **not** restart the API, because that would not help.

**Investigate:** `df -h /`; `sudo du -xh --max-depth=2 /var/lib | sort -h | tail`; `sudo docker system df`.

**Fix, safest first**
1. Remove unused images: `sudo docker image prune -a` (keeps images in use).
2. Trim the journal: `sudo journalctl --vacuum-size=200M`.
3. Container logs are already capped at 3 × 10 MB per container.
4. Shrink Prometheus retention (`--storage.tsdb.retention.size`).
5. To grow the disk: raise `disk_size_gb` in `main.tf`, `terraform apply`, then `sudo growpart /dev/sda 1 && sudo resize2fs /dev/sda1`.

**Verify recovery:** `df -h /` shows more than 15% free and both alerts resolve.

## ApiContainerMissing

**Detects:** cAdvisor has not reported any container named `acop-api` for 2 minutes.
**Why it matters:** no container means no service, and the watchdog cannot restart something that does not exist.
**Trigger:** `absent(container_last_seen{name="acop-api"})` for 2 m. Critical. It suppresses ApiDown so you get one alert, not two.

**Investigate:** `sudo docker ps -a | grep acop-api`; `journalctl -t acop-deploy -n 30`. Was a deploy interrupted?
**Fix:** redeploy the last good image with `sudo /opt/acop/bin/deploy.sh "$(cat /var/lib/acop/current_image)"`, or re-run the Deploy workflow.
**Verify recovery:** `sudo docker ps` shows `acop-api` as `Up (healthy)`.

## ApiContainerMemoryHigh

**Detects:** `acop-api` above 90% of its 256 MiB memory limit for 10 minutes.
**Why it matters:** at 100% the kernel kills it (exit code 137). Docker restarts it, but requests in flight fail.
**Investigate:** `sudo docker stats acop-api`. Does memory grow steadily (a leak) or jump with traffic? `sudo docker inspect acop-api --format '{{.State.OOMKilled}}'` shows whether it was already killed.
**Fix:** a restart (`sudo docker restart acop-api`) buys time. Then find the leak in a staging run, or raise `--memory` in `deploy.sh` if the usage is legitimate.
**Verify recovery:** memory settles well below the limit.

## DeploymentFailed

**Detects:** the last run of `deploy.sh` did not put the new version live.
**Why it matters:** the change you shipped is not running. If it was rolled back, users are fine, but your fix or feature is not live.
**Trigger:** `acop_deploy_last_success == 0` (written by `deploy.sh`). Critical. The GitHub Deploy run also fails and emails you.

**Investigate**
1. Read the failed GitHub Actions run. Its output includes the last 30 log lines of the new container.
2. On the VM: `journalctl -t acop-deploy -n 50`; `sudo /opt/acop/bin/deploy.sh --status`.
3. Pull failures point to ACR access. Check that the VM identity still has `AcrPull` with `az role assignment list --scope <acr-id>`.

**Fix:** fix the bug and push again. To get the alert to clear, deploy any good version: a successful deploy resets the metric.
**Verify recovery:** `acop_deploy_last_success` is 1, and the Grafana **Last deploy** panel shows OK.

## WatchdogRestartedApi

**Detects:** the recovery watchdog restarted the API in the last hour.
**Why it matters:** recovery worked, but something made the API stop answering, and it will probably happen again.
**Investigate:** `journalctl -u acop-watchdog --since "1 hour ago"` shows the failed checks and the restart; `sudo docker logs --since 1h acop-api` shows what the app was doing. Check Grafana for CPU or memory spikes at that time.
**Fix:** treat it like an ApiDown that healed itself. Find the cause before it exhausts the restart budget.
**Verify recovery:** the alert clears an hour after the last restart.

## WatchdogGaveUp

**Detects:** the watchdog needs a person. Either the restart budget is used up (3 restarts per hour), or the problem is on the host: Docker down, disk nearly full, or the container missing.
**Why it matters:** automatic recovery is deliberately paused to avoid a restart loop.
**Trigger:** `acop_watchdog_gave_up == 1`. Critical.

**Investigate:** `journalctl -u acop-watchdog -n 30`. The last lines say exactly which case it is: `HOST problem: Docker daemon...`, `HOST problem: only X% disk free`, `container ... does not exist`, or `restart budget used up`.

**Fix**
- Docker down: `sudo systemctl status docker`, then `sudo systemctl restart docker`. Containers come back because of their restart policy.
- Disk full: see [HostDiskSpaceLow](#hostdiskspacelow).
- Container missing: see [ApiContainerMissing](#apicontainermissing).
- Budget used up: the app fails again right after each restart. Roll back to the previous version.

**Verify recovery:** once `/health` answers, the next watchdog run clears `gave_up` and the alert resolves within a minute.

## WatchdogNotRunning

**Detects:** the watchdog has not written its heartbeat for 5 minutes.
**Why it matters:** automatic recovery is off without anyone noticing.
**Investigate:** `systemctl status acop-watchdog.timer acop-watchdog.service`; `journalctl -u acop-watchdog -n 20`.
**Fix:** `sudo systemctl enable --now acop-watchdog.timer`. If the service fails on start, run it by hand with `sudo python3 /opt/acop/bin/acop_watchdog.py` to see the error. Re-running a deploy reinstalls the units.
**Verify recovery:** `systemctl list-timers acop-watchdog.timer` shows a recent run and the alert resolves.

## VMUnavailable

Azure Monitor alert, emailed to `alert_email`. It fires when the VM itself is down, which in-VM monitoring cannot report because Prometheus runs on the same VM.

**Investigate:** Azure portal → the VM → **Overview** (running or stopped?) and **Resource health**. **Boot diagnostics** shows the serial log and a screenshot if it will not boot.
**Fix:** start it (`az vm start -g <rg> -n <vm>`). If Azure reports a platform problem, wait or redeploy the VM (`az vm redeploy`), which moves it to new hardware.
**Verify recovery:** SSH works, `curl <vm-ip>:8000/health` answers from your machine, and the alert resolves.
