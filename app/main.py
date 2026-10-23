import logging
from contextlib import asynccontextmanager

from fastapi import FastAPI, HTTPException
from pydantic import BaseModel

from app.system import CpuSampler, collect_system_info

logger = logging.getLogger(__name__)

cpu_sampler = CpuSampler()


@asynccontextmanager
async def lifespan(app: FastAPI):
    # Establish the CPU baseline once at startup so /system-info never blocks.
    cpu_sampler.prime()
    yield


app = FastAPI(
    title="Azure Cloud Ops - System Health API",
    description="System health monitoring API for the Azure Cloud Operations project",
    version="1.0.0",
    lifespan=lifespan,
)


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
