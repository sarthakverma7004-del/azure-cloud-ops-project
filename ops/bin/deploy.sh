#!/usr/bin/env bash
# Deploy the API container on this VM, with automatic rollback.
#
#   deploy.sh <image>     deploy <image>; if it is not healthy within the
#                         timeout, put the previous image back
#   deploy.sh --rollback  redeploy the previous known-good image
#   deploy.sh --status    print the current and previous images
#
# Prints a final line "ACOP_DEPLOY_RESULT=<success|rolled_back|failed>" that
# the CI pipeline reads, and exits non-zero unless the result is success.
set -Eeuo pipefail

CONTAINER=${ACOP_CONTAINER:-acop-api}
NETWORK=${ACOP_NETWORK:-acop}
CONFIG_DIR=${ACOP_CONFIG_DIR:-/etc/acop}
STATE_DIR=${ACOP_STATE_DIR:-/var/lib/acop}
TEXTFILE_DIR=${ACOP_TEXTFILE_DIR:-$STATE_DIR/textfile}
LOCK_FILE=${ACOP_LOCK_FILE:-/run/acop-deploy.lock}
HOST_PORT=${ACOP_HOST_PORT:-8000}
HEALTH_URL=${ACOP_HEALTH_URL:-http://127.0.0.1:$HOST_PORT/health}
HEALTH_TIMEOUT=${ACOP_HEALTH_TIMEOUT:-60}
APP_ENV_FILE=${ACOP_APP_ENV_FILE:-$CONFIG_DIR/secrets/app.env}

# Non-secret settings written by cloud-init (ACR_LOGIN_SERVER).
if [[ -r "$CONFIG_DIR/acop.env" ]]; then
  # shellcheck disable=SC1091
  source "$CONFIG_DIR/acop.env"
fi
ACR_LOGIN_SERVER=${ACR_LOGIN_SERVER:-}

log() {
  printf '%s acop-deploy: %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >&2
  logger -t acop-deploy -- "$*" 2>/dev/null || true
}

result() {
  echo "ACOP_DEPLOY_RESULT=$1"
}

# Image references must look like registry/name:tag (no shell metacharacters).
valid_image() {
  [[ "$1" =~ ^[a-z0-9]([a-z0-9._/-]*[a-z0-9])?(:[0-9]+)?(/[a-z0-9._-]+)*:[A-Za-z0-9._-]{1,128}$ ]]
}

write_metrics() { # <success 0|1> <rolled_back 0|1>
  mkdir -p "$TEXTFILE_DIR"
  local tmp
  tmp=$(mktemp "$TEXTFILE_DIR/.deploy.XXXXXX")
  cat >"$tmp" <<EOF
# HELP acop_deploy_last_success 1 if the last deployment succeeded, 0 if it failed.
# TYPE acop_deploy_last_success gauge
acop_deploy_last_success $1
# HELP acop_deploy_last_rolled_back 1 if the last deployment was rolled back.
# TYPE acop_deploy_last_rolled_back gauge
acop_deploy_last_rolled_back $2
# HELP acop_deploy_last_timestamp_seconds Unix time of the last deployment attempt.
# TYPE acop_deploy_last_timestamp_seconds gauge
acop_deploy_last_timestamp_seconds $(date +%s)
EOF
  chmod 0644 "$tmp"
  mv -f "$tmp" "$TEXTFILE_DIR/acop_deploy.prom" # atomic: node-exporter never reads half a file
}

# Log in to ACR with the VM's managed identity: no stored password.
# Same token exchange that "az acr login" performs, without the 600 MB CLI.
acr_login() {
  local image=$1
  [[ -n "$ACR_LOGIN_SERVER" && "$image" == "$ACR_LOGIN_SERVER/"* ]] || return 0
  local aad_token refresh_token
  aad_token=$(curl -sSf --max-time 10 -H Metadata:true \
    "http://169.254.169.254/metadata/identity/oauth2/token?api-version=2018-02-01&resource=https://management.azure.com/" |
    jq -er .access_token) || {
    log "could not get a managed-identity token (is the identity enabled?)"
    return 1
  }
  refresh_token=$(curl -sSf --max-time 15 -X POST \
    -H 'Content-Type: application/x-www-form-urlencoded' \
    --data-urlencode grant_type=access_token \
    --data-urlencode "service=$ACR_LOGIN_SERVER" \
    --data-urlencode "access_token=$aad_token" \
    "https://$ACR_LOGIN_SERVER/oauth2/exchange" | jq -er .refresh_token) || {
    log "ACR token exchange failed (does the VM identity have AcrPull?)"
    return 1
  }
  printf '%s' "$refresh_token" |
    docker login "$ACR_LOGIN_SERVER" --username 00000000-0000-0000-0000-000000000000 --password-stdin >/dev/null
}

pull() {
  local image=$1
  # Tags are immutable git SHAs, so an image already present is up to date.
  if docker image inspect "$image" >/dev/null 2>&1; then
    log "image already present locally"
    return 0
  fi
  acr_login "$image" || return 1
  # Keep the registry token on disk only as long as the pull needs it.
  local rc=0
  docker pull --quiet "$image" >/dev/null || rc=$?
  if [[ -n "$ACR_LOGIN_SERVER" ]]; then
    docker logout "$ACR_LOGIN_SERVER" >/dev/null 2>&1 || true
  fi
  return "$rc"
}

current_image() {
  docker inspect --format '{{.Config.Image}}' "$CONTAINER" 2>/dev/null || true
}

start_container() {
  local image=$1 version=${1##*:}
  local env_args=()
  [[ -r "$APP_ENV_FILE" ]] && env_args=(--env-file "$APP_ENV_FILE")

  docker network inspect "$NETWORK" >/dev/null 2>&1 || docker network create "$NETWORK" >/dev/null
  docker rm -f "$CONTAINER" >/dev/null 2>&1 || true
  docker run -d --name "$CONTAINER" \
    --restart unless-stopped \
    --network "$NETWORK" \
    --publish "$HOST_PORT:8000" \
    "${env_args[@]}" \
    --env "APP_VERSION=$version" \
    --read-only --tmpfs /tmp:size=16m \
    --cap-drop ALL --security-opt no-new-privileges:true \
    --memory 256m --cpus 1.0 --pids-limit 128 \
    --log-opt max-size=10m --log-opt max-file=3 \
    --label acop.role=api \
    "$image" >/dev/null
}

restart_count() {
  docker inspect --format '{{.RestartCount}}' "$CONTAINER" 2>/dev/null || echo 0
}

# Healthy = three consecutive 200s from /health before the deadline.
wait_healthy() {
  local deadline=$((SECONDS + HEALTH_TIMEOUT)) ok=0 restarts
  # The restart policy keeps a crashing container looking "running", so watch
  # the restart count too: a new restart means it crashed, no need to wait.
  restarts=$(restart_count)
  while ((SECONDS < deadline)); do
    if [[ "$(restart_count)" != "$restarts" ]]; then
      log "container is crash-looping"
      return 1
    fi
    if [[ "$(docker inspect --format '{{.State.Running}}' "$CONTAINER" 2>/dev/null)" != "true" ]]; then
      log "container is not running"
      return 1
    fi
    if curl -sf --max-time 2 -o /dev/null "$HEALTH_URL"; then
      ok=$((ok + 1))
      ((ok >= 3)) && return 0
    else
      ok=0
    fi
    sleep 1
  done
  log "no healthy response within ${HEALTH_TIMEOUT}s"
  return 1
}

deploy() {
  local target=$1 previous
  valid_image "$target" || {
    log "refusing invalid image reference: $target"
    result failed
    return 2
  }
  previous=$(current_image)

  log "pulling $target"
  if ! pull "$target"; then
    log "pull failed; current version left running"
    write_metrics 0 0
    result failed
    return 1
  fi

  if [[ "$previous" == "$target" ]] && wait_healthy; then
    log "$target is already running and healthy; nothing to do"
    result success
    return 0
  fi

  log "starting $target (previous: ${previous:-none})"
  if start_container "$target" && wait_healthy; then
    echo "$target" >"$STATE_DIR/current_image"
    if [[ -n "$previous" && "$previous" != "$target" ]]; then
      echo "$previous" >"$STATE_DIR/previous_image"
    fi
    write_metrics 1 0
    log "deployed $target"
    result success
    return 0
  fi

  log "new version unhealthy; last log lines:"
  docker logs --tail 30 "$CONTAINER" 2>&1 | sed 's/^/  | /' >&2 || true

  if [[ -z "$previous" ]]; then
    log "no previous version to roll back to"
    write_metrics 0 0
    result failed
    return 1
  fi

  log "rolling back to $previous"
  if start_container "$previous" && wait_healthy; then
    write_metrics 0 1
    log "rollback to $previous succeeded"
    result rolled_back
    return 1
  fi

  log "CRITICAL: rollback to $previous also failed; manual action needed"
  write_metrics 0 1
  result failed
  return 1
}

main() {
  if [[ $# -ne 1 ]]; then
    echo "usage: $0 <image> | --rollback | --status" >&2
    exit 2
  fi
  mkdir -p "$STATE_DIR"

  if [[ "$1" == "--status" ]]; then
    echo "running:  $(current_image)"
    echo "current:  $(cat "$STATE_DIR/current_image" 2>/dev/null || echo none)"
    echo "previous: $(cat "$STATE_DIR/previous_image" 2>/dev/null || echo none)"
    exit 0
  fi

  # One deployment at a time; the watchdog also skips while this lock is held.
  exec 9>"$LOCK_FILE"
  if ! flock -n 9; then
    log "another deployment is in progress"
    result failed
    exit 1
  fi

  local target=$1
  if [[ "$target" == "--rollback" ]]; then
    target=$(cat "$STATE_DIR/previous_image" 2>/dev/null || true)
    [[ -n "$target" ]] || {
      log "no previous image recorded"
      result failed
      exit 1
    }
    log "manual rollback requested"
  fi
  deploy "$target"
}

main "$@"
