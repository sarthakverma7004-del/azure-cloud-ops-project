import logging
import time
from contextlib import asynccontextmanager

from fastapi import FastAPI, HTTPException, Request
from pydantic import BaseModel

from app.config import settings
from app.metrics import Metrics, route_label, token_is_valid
from app.system import CpuSampler, collect_system_info

logger = logging.getLogger(__name__)

cpu_sampler = CpuSampler()
metrics = Metrics(cpu_sampler, settings.app_version)


@asynccontextmanager
async def lifespan(app: FastAPI):
    # Establish the CPU baseline once at startup so /system-info never blocks.
    cpu_sampler.prime()
    if settings.metrics_token is None:
        logger.warning("METRICS_TOKEN is not set: /metrics is unauthenticated")
    yield


app = FastAPI(
    title="Azure Cloud Ops - System Health API",
    description="System health monitoring API for the Azure Cloud Operations project",
    version="1.0.0",
    lifespan=lifespan,
)


@app.middleware("http")
async def record_metrics(request: Request, call_next):
    start = time.perf_counter()
    metrics.in_progress.inc()
    status = 500  # recorded if the handler raises an unhandled exception
    try:
        response = await call_next(request)
        status = response.status_code
        return response
    finally:
        metrics.in_progress.dec()
        route = route_label(request)
        metrics.requests.labels(request.method, route, str(status)).inc()
        metrics.latency.labels(request.method, route).observe(time.perf_counter() - start)


class SystemInfo(BaseModel):
    hostname: str
    cpu_usage_percent: float
    memory_usage_percent: float
    disk_usage_percent: float
    uptime_seconds: int


@app.get("/")
def root():
    return {"message": "Azure Cloud Ops API is running"}


@app.get("/health")
def health():
    # Liveness only: answers "is the process serving requests?".
    # Deliberately has no dependencies so it stays fast under load.
    return {"status": "healthy"}


@app.get("/system-info", response_model=SystemInfo)
def system_info():
    try:
        return collect_system_info(cpu_sampler)
    except Exception as exc:
        # Log the full error server-side; don't leak internals to the client.
        logger.exception("Failed to collect system metrics")
        raise HTTPException(status_code=503, detail="System metrics unavailable") from exc


@app.get("/metrics", include_in_schema=False)
def prometheus_metrics(request: Request):
    if settings.metrics_token is not None and not token_is_valid(
        request.headers.get("authorization"), settings.metrics_token
    ):
        raise HTTPException(
            status_code=401,
            detail="Unauthorized",
            headers={"WWW-Authenticate": "Bearer"},
        )
    return metrics.render()
