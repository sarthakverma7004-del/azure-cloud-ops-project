#!/usr/bin/env bash
# End-to-end test of metrics and alerting with real binaries (no Docker):
# the API, Prometheus, Alertmanager and node-exporter on localhost.
#
#   tests/integration/test_monitoring_stack.sh
#
# Needs: prometheus, alertmanager, prometheus-node-exporter, promtool
# (Ubuntu: apt install prometheus prometheus-alertmanager prometheus-node-exporter)
# and the app's virtualenv active. Uses the repo's real alerts.yml.
#
# Checks: authenticated scraping, every dashboard query and alert expression
# runs, ApiDown and DeploymentFailed reach Alertmanager, and recover.
set -Eeuo pipefail

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
WORK=$(mktemp -d)
API_PORT=18100 PROM_PORT=19090 AM_PORT=19093 NODE_PORT=19100
TOKEN=test-$RANDOM-$RANDOM
PROM=http://127.0.0.1:$PROM_PORT
pids=()

# Ubuntu packages prefix the binaries with "prometheus-".
NODE_EXPORTER=$(command -v prometheus-node-exporter || command -v node_exporter)
ALERTMANAGER=$(command -v prometheus-alertmanager || command -v alertmanager)

cleanup() {
  for p in "${pids[@]}"; do kill "$p" 2>/dev/null || true; done
  wait 2>/dev/null || true
  rm -rf "$WORK"
}
trap cleanup EXIT

pass=0
fail=0
check() {
  local desc=$1
  shift
  if "$@"; then
    echo "  PASS  $desc"
    pass=$((pass + 1))
  else
    echo "  FAIL  $desc"
    fail=$((fail + 1))
  fi
}

start_api() {
  (cd "$ROOT" && METRICS_TOKEN=$TOKEN APP_VERSION=e2e exec python -m uvicorn app.main:app \
    --host 127.0.0.1 --port $API_PORT --log-level warning) &
  api_pid=$!
  pids+=("$api_pid")
}

wait_for() { # <seconds> <command...>
  local deadline=$((SECONDS + $1))
  shift
  until "$@"; do
    ((SECONDS < deadline)) || return 1
    sleep 2
  done
}

query() { # <promql> -> prints the first value, or nothing
  curl -sf --get "$PROM/api/v1/query" --data-urlencode "query=$1" |
    python3 -c 'import json,sys; r=json.load(sys.stdin)["data"]["result"]; print(r[0]["value"][1] if r else "")'
}

query_ok() { # <promql>: query executes without error (data optional)
  curl -sf --get "$PROM/api/v1/query" --data-urlencode "query=$1" |
    python3 -c 'import json,sys; sys.exit(0 if json.load(sys.stdin)["status"]=="success" else 1)'
}

am_has() { # <alertname>: alert is active in Alertmanager
  curl -sf "http://127.0.0.1:$AM_PORT/api/v2/alerts?active=true" 2>/dev/null |
    python3 2>/dev/null -c "import json,sys; sys.exit(0 if any(a['labels']['alertname']=='$1' for a in json.load(sys.stdin)) else 1)"
}

# Resolved means: Alertmanager reachable AND the alert is gone.
am_lacks() { curl -sf -o /dev/null "http://127.0.0.1:$AM_PORT/-/ready" && ! am_has "$1"; }

# --- Configuration: the real rules, with localhost targets and fast intervals.
mkdir -p "$WORK/textfile" "$WORK/prom" "$WORK/am"
printf '%s' "$TOKEN" >"$WORK/metrics_token"
cp "$ROOT/ops/monitoring/prometheus/alerts.yml" "$WORK/alerts.yml"
cat >"$WORK/prometheus.yml" <<EOF
global: { scrape_interval: 5s, evaluation_interval: 5s }
rule_files: ["$WORK/alerts.yml"]
alerting:
  alertmanagers: [{ static_configs: [{ targets: ["127.0.0.1:$AM_PORT"] }] }]
scrape_configs:
  - job_name: api
    authorization: { type: Bearer, credentials_file: "$WORK/metrics_token" }
    static_configs: [{ targets: ["127.0.0.1:$API_PORT"] }]
  - job_name: node
    static_configs: [{ targets: ["127.0.0.1:$NODE_PORT"] }]
EOF
cat >"$WORK/alertmanager.yml" <<EOF
route: { receiver: default, group_wait: 1s, group_interval: 5s }
receivers: [{ name: default }]
EOF
promtool check config "$WORK/prometheus.yml" >/dev/null

echo "1. start the API, node-exporter, Prometheus and Alertmanager"
start_api
"$NODE_EXPORTER" --web.listen-address=127.0.0.1:$NODE_PORT \
  --collector.textfile.directory="$WORK/textfile" >"$WORK/node.log" 2>&1 &
pids+=($!)
"$ALERTMANAGER" --config.file="$WORK/alertmanager.yml" --storage.path="$WORK/am" \
  --web.listen-address=127.0.0.1:$AM_PORT --cluster.listen-address= >"$WORK/am.log" 2>&1 &
pids+=($!)
prometheus --config.file="$WORK/prometheus.yml" --storage.tsdb.path="$WORK/prom" \
  --web.listen-address=127.0.0.1:$PROM_PORT >"$WORK/prom.log" 2>&1 &
pids+=($!)

check "API scraped with bearer token (up=1)" wait_for 60 bash -c "[[ \$(curl -sf --get $PROM/api/v1/query --data-urlencode 'query=up{job=\"api\"}' | grep -o '\"1\"]') ]]"
node_up() { [[ "$(query 'up{job="node"}')" == 1 ]]; }
check "node-exporter scraped (up=1)" wait_for 30 node_up
check "Alertmanager reachable" curl -sf -o /dev/null "http://127.0.0.1:$AM_PORT/-/ready"
check "/metrics rejects requests without the token" test "$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:$API_PORT/metrics)" = 401

echo "2. generate traffic, including errors and unknown paths"
for _ in $(seq 40); do
  curl -s -o /dev/null http://127.0.0.1:$API_PORT/
  curl -s -o /dev/null http://127.0.0.1:$API_PORT/health
  curl -s -o /dev/null http://127.0.0.1:$API_PORT/system-info
  curl -s -o /dev/null "http://127.0.0.1:$API_PORT/no-such-page-$RANDOM"
done
check "request counter visible in Prometheus" wait_for 30 bash -c "[[ -n \$(curl -sf --get $PROM/api/v1/query --data-urlencode 'query=sum(http_requests_total{job=\"api\",route=\"/health\"})' | grep -o '\"value\"') ]]"
check "unknown paths stored as one 'unmatched' series" test "$(query 'count(http_requests_total{job="api", status="404"})')" = 1
check "app version label = e2e" test "$(query 'count(app_info{version="e2e"})')" = 1
check "host CPU gauge from the app present" test -n "$(query 'system_cpu_usage_percent{job="api"}')"

echo "3. every dashboard query and alert expression runs"
bad=0
total=0
while IFS= read -r expr; do
  total=$((total + 1))
  query_ok "$expr" || {
    echo "    query failed: $expr"
    bad=$((bad + 1))
  }
done < <(python3 - "$ROOT" <<'PY'
import json, pathlib, sys
import yaml
root = pathlib.Path(sys.argv[1])
dash = json.loads((root / "ops/monitoring/grafana/dashboards/acop-overview.json").read_text())
for panel in dash["panels"]:
    for t in panel.get("targets", []):
        print(" ".join(t["expr"].split()))
rules = yaml.safe_load((root / "ops/monitoring/prometheus/alerts.yml").read_text())
for group in rules["groups"]:
    for rule in group["rules"]:
        print(" ".join(rule["expr"].split()))
PY
)
check "all $total queries executed without error" test "$bad" -eq 0

echo "4. ApiDown: stop the API and wait for the alert to reach Alertmanager"
kill "$api_pid"
check "ApiDown active in Alertmanager" wait_for 120 am_has ApiDown
start_api
check "ApiDown resolves after the API returns" wait_for 120 am_lacks ApiDown

echo "5. DeploymentFailed from deploy.sh's textfile metric"
printf 'acop_deploy_last_success 0\nacop_deploy_last_rolled_back 1\nacop_deploy_last_timestamp_seconds %s\n' "$(date +%s)" >"$WORK/textfile/acop_deploy.prom"
check "DeploymentFailed active in Alertmanager" wait_for 90 am_has DeploymentFailed
printf 'acop_deploy_last_success 1\nacop_deploy_last_rolled_back 0\nacop_deploy_last_timestamp_seconds %s\n' "$(date +%s)" >"$WORK/textfile/acop_deploy.prom"
prom_quiet() { # <alertname>: not pending or firing in Prometheus
  curl -sf "$PROM/api/v1/alerts" >"$WORK/alerts.json" && ! grep -q "\"alertname\":\"$1\"" "$WORK/alerts.json"
}
deploy_alert_resolved() { prom_quiet DeploymentFailed && am_lacks DeploymentFailed; }
check "DeploymentFailed resolves after a good deploy" wait_for 90 deploy_alert_resolved

echo "6. no unexpected alerts on a healthy system"
unexpected=$(curl -sf "$PROM/api/v1/alerts" | python3 -c '
import json,sys
names={a["labels"]["alertname"] for a in json.load(sys.stdin)["data"]["alerts"] if a["state"]=="firing"}
names-={"ApiContainerMissing"}  # expected here: no cAdvisor in this test
print(",".join(sorted(names)))')
check "nothing else firing (got: ${unexpected:-none})" test -z "$unexpected"

echo
echo "monitoring e2e: $pass passed, $fail failed"
[[ $fail -eq 0 ]]
