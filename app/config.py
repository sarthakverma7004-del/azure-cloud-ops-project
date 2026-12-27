"""Runtime configuration, read from environment variables.

Kept apart from application logic so deployments change behaviour without
code changes. Values are read once at import time.
"""

import os
from dataclasses import dataclass


@dataclass(frozen=True)
class Settings:
    # When set, GET /metrics requires "Authorization: Bearer <token>".
    # Leave unset only for local development.
    metrics_token: str | None
    # Reported in the app_info metric so dashboards show what is deployed.
    app_version: str


def load_settings() -> Settings:
    token = os.environ.get("METRICS_TOKEN", "").strip() or None
    return Settings(
        metrics_token=token,
        app_version=os.environ.get("APP_VERSION", "dev").strip() or "dev",
    )


settings = load_settings()
