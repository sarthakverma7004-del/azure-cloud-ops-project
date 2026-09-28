from fastapi import FastAPI
import socket
import time

import psutil


app = FastAPI(
    title="Azure Cloud Ops - System Health API",
    description="System health monitoring API for the Azure Cloud Operations project",
    version="1.0.0",
)


@app.get("/")
def root():
    return {
        "message": "Azure Cloud Ops API is running"
    }


@app.get("/health")
def health():
    return {
        "status": "healthy"
    }


@app.get("/system-info")
def system_info():
    uptime_seconds = int(time.time() - psutil.boot_time())

    return {
        "hostname": socket.gethostname(),
        "cpu_usage_percent": psutil.cpu_percent(interval=1),
        "memory_usage_percent": psutil.virtual_memory().percent,
        "disk_usage_percent": psutil.disk_usage("/").percent,
        "uptime_seconds": uptime_seconds,
    }
