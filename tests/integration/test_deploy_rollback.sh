#!/usr/bin/env bash
# Integration test for ops/bin/deploy.sh against a real Docker daemon.
#
#   GOOD_IMAGE=<built app image> tests/integration/test_deploy_rollback.sh
#
# Builds a second good tag, a crashing image and a hanging image from
# GOOD_IMAGE, then checks: first deploy, upgrade, automatic rollback for both
# failure modes, manual rollback, idempotent redeploy and lock contention.
set -Eeuo pipefail

GOOD_IMAGE=${GOOD_IMAGE:?set GOOD_IMAGE to a built app image}
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
DEPLOY="$ROOT/ops/bin/deploy.sh"
WORK=$(mktemp -d)
PORT=${TEST_PORT:-18080}

export ACOP_CONTAINER=acop-api-it ACOP_NETWORK=acop-it ACOP_HOST_PORT=$PORT \
  ACOP_STATE_DIR="$WORK/state" ACOP_CONFIG_DIR="$WORK/etc" \
  ACOP_LOCK_FILE="$WORK/deploy.lock" ACOP_HEALTH_TIMEOUT=25

V1=acop.test/acop-api:it-v1
V2=acop.test/acop-api:it-v2
CRASH=acop.test/acop-api:it-crash
HANG=acop.test/acop-api:it-hang

cleanup() {
  docker rm -f "$ACOP_CONTAINER" >/dev/null 2>&1 || true
  docker network rm "$ACOP_NETWORK" >/dev/null 2>&1 || true
  docker rmi "$V1" "$V2" "$CRASH" "$HANG" >/dev/null 2>&1 || true
  rm -rf "$WORK"
}
trap cleanup EXIT

pass=0
fail=0
check() { # <description> <command...>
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

running_image() { docker inspect --format '{{.Config.Image}}' "$ACOP_CONTAINER" 2>/dev/null; }
healthy() { curl -sf --max-time 2 "http://127.0.0.1:$PORT/health" >/dev/null; }
metric() { awk -v m="$1" '$1 == m {print $2}' "$ACOP_STATE_DIR/textfile/acop_deploy.prom"; }

# Run deploy.sh, capturing output and exit code without tripping set -e.
run_deploy() {
  set +e
  out=$("$DEPLOY" "$@" 2>"$WORK/stderr")
  rc=$?
  set -e
}

docker tag "$GOOD_IMAGE" "$V1"
docker tag "$GOOD_IMAGE" "$V2"
printf 'FROM %s\nCMD ["python","-c","import sys; sys.exit(3)"]\n' "$GOOD_IMAGE" | docker build -q -t "$CRASH" - >/dev/null
printf 'FROM %s\nCMD ["sleep","infinity"]\n' "$GOOD_IMAGE" | docker build -q -t "$HANG" - >/dev/null

echo "1. first deployment"
run_deploy "$V1"
check "exit code 0" test "$rc" -eq 0
check "reports success" grep -qx ACOP_DEPLOY_RESULT=success <<<"$out"
check "v1 running and healthy" bash -c "[[ \$(docker inspect --format '{{.Config.Image}}' $ACOP_CONTAINER) == $V1 ]] && curl -sf http://127.0.0.1:$PORT/health >/dev/null"
check "success metric = 1" test "$(metric acop_deploy_last_success)" = 1
check "APP_VERSION passed to the app" bash -c "docker exec $ACOP_CONTAINER printenv APP_VERSION | grep -qx it-v1"
check "container hardening applied" bash -c "docker inspect --format '{{.HostConfig.ReadonlyRootfs}} {{.HostConfig.CapDrop}} {{.HostConfig.Memory}} {{.HostConfig.RestartPolicy.Name}}' $ACOP_CONTAINER | grep -qx 'true \[ALL\] 268435456 unless-stopped'"

echo "2. upgrade to v2"
run_deploy "$V2"
check "exit code 0" test "$rc" -eq 0
check "v2 running" test "$(running_image)" = "$V2"
check "v1 recorded as previous" test "$(cat "$ACOP_STATE_DIR/previous_image")" = "$V1"

echo "3. image that crashes on start is rolled back"
crash_start=$SECONDS
run_deploy "$CRASH"
crash_took=$((SECONDS - crash_start))
check "crash detected without waiting for the timeout (${crash_took}s)" test "$crash_took" -lt 20
check "exit code non-zero" test "$rc" -ne 0
check "reports rolled_back" grep -qx ACOP_DEPLOY_RESULT=rolled_back <<<"$out"
check "v2 running again and healthy" bash -c "[[ \$(docker inspect --format '{{.Config.Image}}' $ACOP_CONTAINER) == $V2 ]] && curl -sf http://127.0.0.1:$PORT/health >/dev/null"
check "success metric = 0, rolled_back = 1" test "$(metric acop_deploy_last_success)$(metric acop_deploy_last_rolled_back)" = 01
check "current_image still v2" test "$(cat "$ACOP_STATE_DIR/current_image")" = "$V2"

echo "4. image that hangs (never answers /health) is rolled back"
run_deploy "$HANG"
check "reports rolled_back" grep -qx ACOP_DEPLOY_RESULT=rolled_back <<<"$out"
check "v2 running again" test "$(running_image)" = "$V2"
check "healthy after rollback" healthy

echo "5. manual rollback to the previous good version"
run_deploy --rollback
check "exit code 0" test "$rc" -eq 0
check "v1 running" test "$(running_image)" = "$V1"

echo "6. redeploying the running version is a no-op"
run_deploy "$V1"
check "reports success" grep -qx ACOP_DEPLOY_RESULT=success <<<"$out"
check "says nothing to do" grep -q "nothing to do" "$WORK/stderr"

echo "7. invalid image reference is refused"
run_deploy 'evil;rm -rf /'
check "exit code 2" test "$rc" -eq 2
check "v1 untouched" test "$(running_image)" = "$V1"

echo "8. concurrent deployment is refused"
exec 8>"$ACOP_LOCK_FILE"
flock -n 8
run_deploy "$V2"
check "refused while locked" grep -q "another deployment is in progress" "$WORK/stderr"
check "v1 untouched" test "$(running_image)" = "$V1"
flock -u 8

echo
echo "deploy integration: $pass passed, $fail failed"
[[ $fail -eq 0 ]]
