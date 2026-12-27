#!/usr/bin/env bash
# Install or update the operations bundle on the VM. Safe to run repeatedly.
#
#   sudo install.sh <bundle-dir>
#
# <bundle-dir> contains bin/, monitoring/ and systemd/ from the repo's ops/
# directory. Run by the deploy pipeline before every deployment.
set -Eeuo pipefail

SRC=${1:?usage: install.sh <bundle-dir>}
PREFIX=${ACOP_PREFIX:-/opt/acop}
CONF=${ACOP_CONFIG_DIR:-/etc/acop}
SECRETS=$CONF/secrets
STATE=${ACOP_STATE_DIR:-/var/lib/acop}
NETWORK=acop
SYSTEMD_DIR=/etc/systemd/system

log() { printf '%s acop-install: %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >&2; }

[[ $EUID -eq 0 ]] || {
  log "must run as root"
  exit 1
}
for d in bin monitoring systemd; do
  [[ -d "$SRC/$d" ]] || {
    log "bundle is missing $d/"
    exit 1
  }
done

install -d -m 0755 "$PREFIX" "$STATE" "$STATE/textfile"
install -d -m 0755 "$CONF"
install -d -m 0700 "$SECRETS"

# --- Files: copy beside the old version, then swap, so a failed copy never
# leaves a half-updated install.
log "installing files into $PREFIX"
staging=$(mktemp -d "$PREFIX/.staging.XXXXXX")
trap 'rm -rf "$staging"' EXIT
cp -a "$SRC/bin" "$SRC/monitoring" "$SRC/systemd" "$staging/"
chmod 0755 "$staging"/bin/*
for d in bin monitoring systemd; do
  rm -rf "${PREFIX:?}/$d.old"
  [[ -e "$PREFIX/$d" ]] && mv "$PREFIX/$d" "$PREFIX/$d.old"
  mv "$staging/$d" "$PREFIX/$d"
  rm -rf "${PREFIX:?}/$d.old"
done

# --- Secrets: generated on the VM on first install, never leave it.
new_secret() { # <file> <owner-group-id>
  if [[ ! -s "$1" ]]; then
    (umask 077 && python3 -c 'import secrets; print(secrets.token_urlsafe(32))' >"$1")
    log "generated $(basename "$1")"
  fi
  chown "root:$2" "$1"
  chmod 0640 "$1"
}
new_secret "$SECRETS/metrics_token" 65534          # read by Prometheus (nobody)
new_secret "$SECRETS/grafana_admin_password" 472   # read by Grafana (uid 472)
[[ -e "$SECRETS/smtp_password" ]] || : >"$SECRETS/smtp_password"
chown root:65534 "$SECRETS/smtp_password"          # read by Alertmanager (nobody)
chmod 0640 "$SECRETS/smtp_password"
(umask 077 && printf 'METRICS_TOKEN=%s\n' "$(cat "$SECRETS/metrics_token")" >"$SECRETS/app.env")

# --- Alertmanager config: email only if /etc/acop/alerting.env is filled in.
log "rendering alertmanager.yml"
python3 - "$PREFIX/monitoring/alertmanager" "$CONF/alerting.env" <<'PY'
import re, string, sys
from pathlib import Path

out_dir, env_file = Path(sys.argv[1]), Path(sys.argv[2])
env = {}
if env_file.exists():
    for line in env_file.read_text().splitlines():
        line = line.strip()
        if line and not line.startswith("#") and "=" in line:
            k, v = line.split("=", 1)
            env[k.strip()] = v.strip().strip('"').strip("'")

keys = ["ALERT_EMAIL_TO", "SMTP_SMARTHOST", "SMTP_FROM", "SMTP_USERNAME"]
safe = re.compile(r"^[A-Za-z0-9@._:+-]+$")  # no quotes or newlines: no YAML injection
smtp_global = email_configs = ""
if all(env.get(k) for k in keys):
    bad = [k for k in keys if not safe.match(env[k])]
    if bad:
        sys.exit(f"alerting.env: invalid characters in {', '.join(bad)}")
    smtp_global = (
        f"  smtp_smarthost: '{env['SMTP_SMARTHOST']}'\n"
        f"  smtp_from: '{env['SMTP_FROM']}'\n"
        f"  smtp_auth_username: '{env['SMTP_USERNAME']}'\n"
        "  smtp_auth_password_file: /run/secrets/smtp_password\n"
        "  smtp_require_tls: true\n"
    )
    email_configs = (
        "    email_configs:\n"
        f"      - to: '{env['ALERT_EMAIL_TO']}'\n"
        "        send_resolved: true\n"
    )
    print("email notifications enabled", file=sys.stderr)
else:
    print("email not configured; alerts visible in the UIs only", file=sys.stderr)

tmpl = string.Template((out_dir / "alertmanager.yml.tmpl").read_text())
(out_dir / "alertmanager.yml").write_text(
    tmpl.substitute(smtp_global=smtp_global, email_configs=email_configs)
)
PY

# --- Recovery watchdog.
log "installing systemd units"
install -m 0644 "$PREFIX/systemd/acop-watchdog.service" "$PREFIX/systemd/acop-watchdog.timer" "$SYSTEMD_DIR/"
systemctl daemon-reload
systemctl enable --now acop-watchdog.timer >/dev/null

# --- Monitoring stack.
docker network inspect "$NETWORK" >/dev/null 2>&1 || docker network create "$NETWORK" >/dev/null
log "starting monitoring stack"
docker compose -f "$PREFIX/monitoring/docker-compose.yml" up -d --remove-orphans --quiet-pull
# Bind-mounted config changes are not noticed by `up`; tell the services.
docker compose -f "$PREFIX/monitoring/docker-compose.yml" kill -s SIGHUP prometheus alertmanager >/dev/null 2>&1 || true

log "install complete"
