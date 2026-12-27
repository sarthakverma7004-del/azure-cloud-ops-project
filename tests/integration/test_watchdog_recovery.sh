#!/usr/bin/env bash
# Integration test for ops/bin/acop_watchdog.py against a real Docker daemon.
#
#   GOOD_IMAGE=<built app image> tests/integration/test_watchdog_recovery.sh
#
# Scenario A: the API process freezes (SIGSTOP). The watchdog must wait for
#             the failure threshold, restart once, and confirm recovery.
# Scenario B: an image that never becomes healthy. The watchdog must stop
#             after its restart budget instead of looping forever.
set -Eeuo pipefail

GOOD_IMAGE=${GOOD_IMAGE:?set GOOD_IMAGE to a built app image}
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
WD="$ROOT/ops/bin/acop_watchdog.py"
WORK=$(mktemp -d)
PORT=${TEST_PORT:-18090}
NAME=acop-api-wd
HANG=acop.test/acop-api:wd-hang

cleanup() {
  docker rm -f "$NAME" >/dev/null 2>&1 || true
  docker rmi "$HANG" >/dev/null 2>&1 || true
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

# Fast settings so the test runs in about a minute. The watchdog exits 1
# when it needs a person; that is an expected outcome here, not an error.
watchdog() {
  {
    python3 "$WD" --container "$NAME" --health-url "http://127.0.0.1:$PORT/health" \
    --failure-threshold 3 --cooldown-seconds 0 --max-restarts 2 --window-seconds 3600 \
    --recovery-timeout 20 --state-file "$WORK/state.json" --lock-file "$WORK/deploy.lock" \
    --textfile-dir "$WORK/textfile" 2>&1 || true
  } | tail -1
}
start() {
  docker rm -f "$NAME" >/dev/null 2>&1 || true
  docker run -d --name "$NAME" --restart unless-stopped -p "127.0.0.1:$PORT:8000" "$1" >/dev/null
}
wait_healthy() {
  for _ in $(seq 30); do
    curl -sf --max-time 2 "http://127.0.0.1:$PORT/health" >/dev/null && return 0
    sleep 1
  done
  return 1
}

echo "A. frozen API process is restarted and verified"
start "$GOOD_IMAGE"
wait_healthy
check "baseline outcome is healthy" test "$(watchdog)" = "outcome=healthy"
docker kill --signal SIGSTOP "$NAME" >/dev/null
check "1st failed check: waits" test "$(watchdog)" = "outcome=unhealthy_below_threshold"
check "2nd failed check: waits" test "$(watchdog)" = "outcome=unhealthy_below_threshold"
check "3rd failed check: restarts and recovers" test "$(watchdog)" = "outcome=restarted_and_recovered"
check "API answers again" curl -sf "http://127.0.0.1:$PORT/health" -o /dev/null
check "restart counted in metrics" grep -qx "acop_watchdog_restarts_total 1" "$WORK/textfile/acop_watchdog.prom"
check "next run is healthy" test "$(watchdog)" = "outcome=healthy"

echo "B. a deploy in progress is never interrupted"
docker kill --signal SIGSTOP "$NAME" >/dev/null
exec 8>"$WORK/deploy.lock"
flock -n 8
for _ in 1 2 3 4; do out=$(watchdog); done
check "skips while the deploy lock is held" test "$out" = "outcome=skipped_deploy_in_progress"
flock -u 8
docker kill --signal SIGCONT "$NAME" >/dev/null

echo "C. an app that never recovers: bounded restarts, then give up"
rm -f "$WORK/state.json"
printf 'FROM %s\nCMD ["sleep","infinity"]\n' "$GOOD_IMAGE" | docker build -q -t "$HANG" - >/dev/null
start "$HANG"
outcomes=()
for _ in $(seq 8); do outcomes+=("$(watchdog)"); done
restarts=$(grep -c "restarted_but_still_failing" <<<"$(printf '%s\n' "${outcomes[@]}")" || true)
check "exactly 2 restart attempts (max-restarts)" test "$restarts" -eq 2
check "final outcome is gave_up" test "${outcomes[-1]}" = "outcome=gave_up_restart_budget_exhausted"
check "gave_up metric = 1" grep -qx "acop_watchdog_gave_up 1" "$WORK/textfile/acop_watchdog.prom"

echo "D. a missing container is reported, not 'fixed'"
docker rm -f "$NAME" >/dev/null
check "outcome is container_missing" test "$(watchdog)" = "outcome=container_missing"

echo
echo "watchdog integration: $pass passed, $fail failed"
[[ $fail -eq 0 ]]
