#!/usr/bin/env bash
# Smoke-test a built image the way production runs it.
#
#   scripts/container_smoke_test.sh <image>
#
# Starts the container hardened like deploy.sh does, then checks that it runs
# as non-root, becomes healthy, serves every endpoint, protects /metrics and
# carries no files it should not.
set -Eeuo pipefail

IMAGE=${1:?usage: $0 <image>}
NAME=acop-smoke-$$
PORT=${SMOKE_PORT:-18200}
TOKEN=smoke-$RANDOM
BASE=http://127.0.0.1:$PORT

cleanup() { docker rm -f "$NAME" >/dev/null 2>&1 || true; }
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
status() { curl -s -o /dev/null -w '%{http_code}' "$@"; }

docker run -d --name "$NAME" -p "127.0.0.1:$PORT:8000" \
  -e METRICS_TOKEN="$TOKEN" -e APP_VERSION=smoke \
  --read-only --tmpfs /tmp:size=16m --cap-drop ALL --security-opt no-new-privileges:true \
  "$IMAGE" >/dev/null

healthy() { [[ "$(docker inspect --format '{{.State.Health.Status}}' "$NAME")" == healthy ]]; }
for _ in $(seq 40); do healthy && break; sleep 1; done

check "Docker HEALTHCHECK reports healthy" healthy
check "runs as non-root (uid 10001)" test "$(docker exec "$NAME" id -u)" = 10001
check "GET / returns 200" test "$(status "$BASE/")" = 200
check "GET /health returns 200" test "$(status "$BASE/health")" = 200
check "GET /system-info returns 200 with JSON" bash -c "curl -sf $BASE/system-info | python3 -c 'import json,sys; d=json.load(sys.stdin); assert 0 <= d[\"cpu_usage_percent\"] <= 100'"
check "GET /metrics without token returns 401" test "$(status "$BASE/metrics")" = 401
check "GET /metrics with token returns 200" test "$(status -H "Authorization: Bearer $TOKEN" "$BASE/metrics")" = 200
check "app_info reports the version" bash -c "curl -sf -H 'Authorization: Bearer $TOKEN' $BASE/metrics | grep -q 'app_info{version=\"smoke\"} 1.0'"
check "no tests, .env or .git in the image" bash -c "! docker exec $NAME sh -c 'ls -A /app' | grep -qE '^(tests|\\.env|\\.git|venv)$'"
check "pip is not in the image" bash -c "! docker exec $NAME python -c 'import pip' 2>/dev/null"
check "app code not writable by the app" bash -c "! docker exec $NAME sh -c 'echo x >> /app/app/main.py' 2>/dev/null"

start=$(date +%s%N)
docker stop "$NAME" >/dev/null
stop_ms=$((($(date +%s%N) - start) / 1000000))
check "graceful stop under 5 s (took ${stop_ms} ms)" test "$stop_ms" -lt 5000
check "exit code 0 after SIGTERM" test "$(docker inspect --format '{{.State.ExitCode}}' "$NAME")" = 0

echo
echo "smoke test: $pass passed, $fail failed"
[[ $fail -eq 0 ]]
