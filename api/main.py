"""
FastAPI Application Entrypoint.
- /health untuk verifikasi kesiapan layanan.
- /metrics (baseline exporter) untuk scrape Prometheus.
- /api/v1/master/* : data master sintetis (deterministik), sumber dimensi Gold.
"""
import os
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timezone

import requests
from fastapi import FastAPI, Response
from prometheus_client import CONTENT_TYPE_LATEST, Gauge, generate_latest

app = FastAPI(
    title="Online Food Delivery Data Pipeline API",
    version="0.3.0",
)

PIPELINE_PHASE_INFO = Gauge(
    "pipeline_scaffold_info",
    "Baseline status scaffold FastAPI (1 = aktif)",
    ["phase", "analytics_implemented"],
)
PIPELINE_PHASE_INFO.labels(phase="phase2_infrastructure", analytics_implemented="false").set(1)

# Pemakaian resource per container, dibaca lewat docker-proxy (hanya GET yang diizinkan).
MEMORY_BYTES = Gauge("pipeline_container_memory_bytes", "Memori terpakai", ["container"])
MEMORY_PERCENT = Gauge("pipeline_container_memory_percent", "Memori terhadap limit (%)", ["container"])
CPU_PERCENT = Gauge("pipeline_container_cpu_percent", "Pemakaian CPU (%)", ["container"])
STATS_UP = Gauge("pipeline_docker_stats_up", "1 jika statistik container terbaca")


def parse_stats(stats: dict):
    """Rumus yang sama dengan perintah docker stats."""
    memory = stats["memory_stats"]
    used = memory["usage"] - memory.get("stats", {}).get("inactive_file", 0)
    cpu, previous = stats["cpu_stats"], stats["precpu_stats"]
    cpu_delta = cpu["cpu_usage"]["total_usage"] - previous["cpu_usage"]["total_usage"]
    system_delta = cpu.get("system_cpu_usage", 0) - previous.get("system_cpu_usage", 0)
    percent = cpu_delta / system_delta * cpu.get("online_cpus", 1) * 100 if system_delta > 0 else 0.0
    return used, used / memory["limit"] * 100, percent


def collect_container_stats() -> None:
    base = os.environ.get("DOCKER_PROXY_URL", "http://docker-proxy:2375")

    def fetch(name):
        try:
            response = requests.get(f"{base}/containers/{name}/stats?stream=false", timeout=6)
            response.raise_for_status()
            return name, parse_stats(response.json())
        except (requests.RequestException, KeyError, ValueError, ZeroDivisionError):
            return name, None

    for gauge in (MEMORY_BYTES, MEMORY_PERCENT, CPU_PERCENT):
        gauge.clear()
    try:
        response = requests.get(f"{base}/containers/json", timeout=3)
        response.raise_for_status()
        names = [c["Names"][0].lstrip("/") for c in response.json()]
    except (requests.RequestException, KeyError, ValueError, IndexError):
        STATS_UP.set(0)
        return
    with ThreadPoolExecutor(max_workers=10) as pool:
        for name, values in pool.map(fetch, names):
            if values:
                MEMORY_BYTES.labels(name).set(values[0])
                MEMORY_PERCENT.labels(name).set(values[1])
                CPU_PERCENT.labels(name).set(values[2])
    STATS_UP.set(1)

# ID harus sama dengan yang dipakai generator.
CATEGORIES = [("CAT-01", "Nasi & Lauk"), ("CAT-02", "Mie & Bakso"), ("CAT-03", "Ayam"),
              ("CAT-04", "Minuman"), ("CAT-05", "Camilan")]
RESTAURANTS = [
    {
        "restaurant_id": f"RST-{i:03d}",
        "restaurant_name": f"Resto Sintetis {i:02d}",
        "menu_category_id": CATEGORIES[i % 5][0],
        "menu_category_name": CATEGORIES[i % 5][1],
        "avg_prep_time_min": 10 + (i % 6) * 5,
        "city": "Malang",
    }
    for i in range(1, 21)
]
ZONES = [
    {"zone_id": f"ZONE-{i:02d}", "zone_name": f"Zona {name}", "district": name, "base_demand_tier": tier}
    for i, (name, tier) in enumerate(
        [("Lowokwaru", "HIGH"), ("Klojen", "HIGH"), ("Blimbing", "MEDIUM"),
         ("Sukun", "MEDIUM"), ("Kedungkandang", "LOW")], start=1)
]
DRIVERS = [
    {
        "driver_id": f"DRV-{i:03d}",
        "driver_name": f"Driver Sintetis {i:02d}",
        "vehicle_type": "MOTOR",
        "driver_tier": ["BRONZE", "SILVER", "GOLD"][i % 3],
    }
    for i in range(1, 31)
]


@app.get("/health")
def healthcheck() -> dict:
    return {
        "status": "healthy",
        "phase": "phase-2-infrastructure-scaffold",
        "master_api": "NOT_IMPLEMENTED_PHASE_3",
        "analytics_api": "NOT_IMPLEMENTED_PHASE_6",
        "timestamp_utc": datetime.now(timezone.utc).isoformat(),
    }


@app.get("/api/v1/master/restaurants")
def restaurants() -> list:
    return RESTAURANTS


@app.get("/api/v1/master/zones")
def zones() -> list:
    return ZONES


@app.get("/api/v1/master/drivers")
def drivers() -> list:
    return DRIVERS


@app.get("/metrics")
def metrics() -> Response:
    collect_container_stats()
    return Response(content=generate_latest(), media_type=CONTENT_TYPE_LATEST)
