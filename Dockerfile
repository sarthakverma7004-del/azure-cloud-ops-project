# Base image is a build argument so it can be pinned or swapped without
# editing this file, e.g. --build-arg PYTHON_IMAGE=python:3.14-slim@sha256:...
ARG PYTHON_IMAGE=python:3.14-slim
FROM ${PYTHON_IMAGE}

# No .pyc files (the app directory is read-only to the runtime user anyway)
# and unbuffered output so logs reach `docker logs` immediately.
ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1

WORKDIR /app

# Dependencies before source code: this layer stays cached until
# requirements.txt changes, so code-only rebuilds take seconds.
COPY requirements.txt .
# pip is removed afterwards: the running app never needs it, and the copy of
# setuptools it bundles is flagged by the vulnerability scan (CVE-2025-47273).
RUN pip install --no-cache-dir --disable-pip-version-check -r requirements.txt \
 && pip uninstall --yes --quiet pip

# Unprivileged user with a fixed UID/GID for predictable file ownership.
RUN groupadd --system --gid 10001 appuser \
 && useradd --system --uid 10001 --gid appuser --no-create-home \
    --shell /usr/sbin/nologin appuser

# Source stays owned by root: the app can read its code but not modify it.
COPY app/ ./app/

# Numeric so any runtime (e.g. Kubernetes runAsNonRoot) can verify it is not root.
USER 10001:10001

EXPOSE 8000

# /health has no dependencies and never blocks, so it is safe to probe often.
# Uses Python's standard library because slim images do not include curl.
HEALTHCHECK --interval=30s --timeout=3s --start-period=10s --retries=3 \
  CMD ["python", "-c", "import urllib.request; urllib.request.urlopen('http://127.0.0.1:8000/health', timeout=2)"]

# Exec form: uvicorn is PID 1 and receives SIGTERM directly for clean shutdown.
CMD ["uvicorn", "app.main:app", "--host", "0.0.0.0", "--port", "8000"]
