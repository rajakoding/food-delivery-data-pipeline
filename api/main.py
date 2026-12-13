"""
FastAPI Application Entrypoint.
- /health untuk verifikasi kesiapan layanan.
- /metrics (baseline exporter) untuk scrape Prometheus.
- /api/v1/master/* : data master sintetis (deterministik), sumber dimensi Gold.
"""
from datetime import datetime, timezone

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
    return Response(content=generate_latest(), media_type=CONTENT_TYPE_LATEST)
