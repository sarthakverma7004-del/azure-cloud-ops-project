#!/usr/bin/env python3
"""Render alertmanager.yml from its template.

    render_alertmanager.py <alertmanager-dir> [alerting.env]

Email is enabled only when alerting.env sets ALERT_EMAIL_TO, SMTP_SMARTHOST,
SMTP_FROM and SMTP_USERNAME. The SMTP password is never in this file: it is
read by Alertmanager from /run/secrets/smtp_password.
"""

from __future__ import annotations

import re
import string
import sys
from pathlib import Path

KEYS = ("ALERT_EMAIL_TO", "SMTP_SMARTHOST", "SMTP_FROM", "SMTP_USERNAME")
# No quotes, spaces or newlines, so a value can never break out of the YAML.
SAFE = re.compile(r"^[A-Za-z0-9@._:+-]+$")


def parse_env(path: Path | None) -> dict[str, str]:
    env: dict[str, str] = {}
    if path is None or not path.exists():
        return env
    for raw in path.read_text().splitlines():
        line = raw.strip()
        if line and not line.startswith("#") and "=" in line:
            key, value = line.split("=", 1)
            env[key.strip()] = value.strip().strip("'\"")
    return env


def render(template: str, env: dict[str, str]) -> tuple[str, bool]:
    if not all(env.get(k) for k in KEYS):
        return string.Template(template).substitute(smtp_global="", email_configs=""), False
    bad = [k for k in KEYS if not SAFE.match(env[k])]
    if bad:
        raise ValueError(f"invalid characters in {', '.join(bad)}")
    smtp_global = (
        f"  smtp_smarthost: '{env['SMTP_SMARTHOST']}'\n"
        f"  smtp_from: '{env['SMTP_FROM']}'\n"
        f"  smtp_auth_username: '{env['SMTP_USERNAME']}'\n"
        "  smtp_auth_password_file: /run/secrets/smtp_password\n"
        "  smtp_require_tls: true\n"
    )
    email_configs = (
        f"    email_configs:\n      - to: '{env['ALERT_EMAIL_TO']}'\n        send_resolved: true\n"
    )
    out = string.Template(template).substitute(smtp_global=smtp_global, email_configs=email_configs)
    return out, True


def main(argv: list[str]) -> int:
    if len(argv) not in (1, 2):
        print(__doc__, file=sys.stderr)
        return 2
    out_dir = Path(argv[0])
    env = parse_env(Path(argv[1]) if len(argv) == 2 else None)
    try:
        text, email = render((out_dir / "alertmanager.yml.tmpl").read_text(), env)
    except ValueError as exc:
        print(f"alerting.env: {exc}", file=sys.stderr)
        return 1
    (out_dir / "alertmanager.yml").write_text(text)
    print("email notifications enabled" if email else "email not configured", file=sys.stderr)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
