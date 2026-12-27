# Operations guide

Day-to-day tasks once the platform is deployed. Alert-specific steps are in
the [runbooks](runbooks.md).

## Open the admin UIs

Grafana, Prometheus and Alertmanager listen only on the VM's localhost.
Forward them over SSH:

```bash
cd infra/terraform && $(terraform output -raw admin_tunnel_command)
```

Then browse to <http://localhost:3000> (Grafana), <http://localhost:9090>
(Prometheus) or <http://localhost:9093> (Alertmanager).

## Deploy a change

Merge to `main`. The Deploy workflow runs CI, waits for your approval in the
`production` environment, then deploys. If the new version fails its health
check, it is rolled back automatically and the run fails, so a red run always
means "not live".

## Roll back

Any one of these works:

| Situation | Do this |
|---|---|
| From GitHub | **Actions → Deploy → Run workflow**, set `image_tag` to an earlier commit SHA (first 12 characters) |
| On the VM, previous version | `sudo /opt/acop/bin/deploy.sh --rollback` |
| On the VM, a specific version | `sudo /opt/acop/bin/deploy.sh <acr>.azurecr.io/acop-api:<tag>` |

`sudo /opt/acop/bin/deploy.sh --status` shows what is running, current and previous.
`az acr repository show-tags -n <acr> --repository acop-api -o table` lists the available tags.

## Check health at a glance

```bash
ssh azureuser@<vm-ip> '
  sudo docker ps --format "table {{.Names}}\t{{.Status}}";
  sudo /opt/acop/bin/deploy.sh --status;
  systemctl list-timers acop-watchdog.timer --no-pager;
  journalctl -u acop-watchdog -n 3 --no-pager'
```

## Rotate secrets

All three secrets live only on the VM, in `/etc/acop/secrets/`.

| Secret | Rotate with |
|---|---|
| Metrics token (Prometheus ↔ API) | `sudo rm /etc/acop/secrets/metrics_token && sudo /opt/acop/bin/install.sh /opt/acop && sudo docker rm -f acop-api && sudo /opt/acop/bin/deploy.sh "$(cat /var/lib/acop/current_image)"` |
| Grafana admin password | Change it in Grafana (**Profile → Change password**). The file is only read on the first start. |
| SMTP password | Overwrite `/etc/acop/secrets/smtp_password`, then `sudo docker restart acop-monitoring-alertmanager-1` |

## Pause and resume (save money)

```bash
az vm deallocate -g <resource-group> -n <vm-name>   # stops compute billing
az vm start      -g <resource-group> -n <vm-name>   # everything comes back
```

A deallocated VM keeps its disk, static IP and configuration. Docker restarts
every container on boot, and the watchdog resumes. The Azure availability
alert fires while it is stopped; that is expected.

## Failure drills (portfolio evidence)

Run these to prove that detection and recovery work, and take screenshots of
Grafana, Alertmanager and the alert emails as you go. Each drill restores
itself or tells you how to undo it.

**1. Frozen API, automatic recovery (about 2 minutes)**

```bash
sudo docker kill --signal SIGSTOP acop-api        # API stops answering
journalctl -u acop-watchdog -f                    # watch: 3 failed checks, restart, recovered
```

Expect: `ApiDown` may fire briefly, then the watchdog restarts the container,
`WatchdogRestartedApi` fires, and the API answers again.

**2. Bad release, automatic rollback**

```bash
CUR=$(cat /var/lib/acop/current_image)
printf 'FROM %s\nCMD ["python","-c","raise SystemExit(3)"]\n' "$CUR" | sudo docker build -q -t "${CUR%:*}:drill-crash" -
sudo /opt/acop/bin/deploy.sh "${CUR%:*}:drill-crash"
```

Expect: `ACOP_DEPLOY_RESULT=rolled_back`, the old version still serving, and
`DeploymentFailed` firing. Clear it by redeploying the good version:
`sudo /opt/acop/bin/deploy.sh "$CUR"`.

**3. Disk filling up**

```bash
FREE=$(df --output=avail -B1 / | tail -1); SIZE=$(df --output=size -B1 / | tail -1)
sudo fallocate -l $((FREE - SIZE * 12 / 100)) /var/tmp/drill.fill   # leave about 12% free
# wait about 10 minutes: HostDiskSpaceLow fires
sudo rm /var/tmp/drill.fill                                         # undo
```

**4. Watchdog gives up instead of looping**

Simulate an app that keeps failing after every restart by pointing a manual
watchdog run at a port where nothing listens. Each restart briefly restarts
the real API.

```bash
sudo systemctl stop acop-watchdog.timer
for i in $(seq 8); do
  sudo python3 /opt/acop/bin/acop_watchdog.py --health-url http://127.0.0.1:8001/health \
    --cooldown-seconds 0 --recovery-timeout 5 | tail -1
done
# expect: 2 x waiting, 3 x restarted_but_still_failing, then gave_up_restart_budget_exhausted
sudo systemctl start acop-watchdog.timer   # undo: the next normal run sees a healthy API and clears it
```

Expect `WatchdogGaveUp` and `WatchdogRestartedApi` to fire, then clear.

**5. VM down (Azure Monitor)**

`az vm stop -g <rg> -n <vm>`. Within about 5 minutes you get the
`VMUnavailable` email from Azure. Then `az vm start -g <rg> -n <vm>`.

## Update the monitoring configuration

Edit files under `ops/` (alert rules, dashboard generator, compose file) and
deploy as usual: every deployment reinstalls the bundle and reloads Prometheus
and Alertmanager. After changing the dashboard generator, run
`python ops/monitoring/grafana/build_dashboard.py`. CI fails if you forget.
