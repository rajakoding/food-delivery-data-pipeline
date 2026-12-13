"""
Gold (ELT): data master dari REST API -> dimensi, lalu silver.clean_orders -> gold.fact_orders.
Aman dijalankan ulang; seluruh perubahan berada dalam satu transaksi.
"""
import argparse
import os

import psycopg2
import requests
from psycopg2.extras import execute_values

DIMENSIONS = {
    "restaurants": ("gold.dim_restaurants", "restaurant_id",
                    ["restaurant_id", "restaurant_name", "menu_category_id", "menu_category_name",
                     "avg_prep_time_min", "city"]),
    "zones": ("gold.dim_zones", "zone_id", ["zone_id", "zone_name", "district", "base_demand_tier"]),
    "drivers": ("gold.dim_drivers", "driver_id", ["driver_id", "driver_name", "vehicle_type", "driver_tier"]),
}

FACT_SQL = """
INSERT INTO gold.fact_orders
  (event_id, order_id, user_id, restaurant_sk, zone_sk, driver_sk, order_status, subtotal_idr,
   delivery_fee_idr, customer_charge_idr, driver_rating, event_timestamp, order_date, order_hour, batch_id)
SELECT s.event_id, s.order_id, s.user_id, r.restaurant_sk, z.zone_sk, d.driver_sk, s.order_status,
       s.subtotal_idr, s.delivery_fee_idr, s.subtotal_idr + s.delivery_fee_idr, s.driver_rating,
       s.event_timestamp, (s.event_timestamp AT TIME ZONE 'UTC')::date,
       EXTRACT(HOUR FROM s.event_timestamp AT TIME ZONE 'UTC'), s.batch_id
FROM silver.clean_orders s
JOIN gold.dim_restaurants r ON r.restaurant_id = s.restaurant_id
JOIN gold.dim_zones z ON z.zone_id = s.zone_id
JOIN gold.dim_drivers d ON d.driver_id = COALESCE(s.driver_id, 'UNKNOWN')
WHERE s.batch_id = %s
"""


def fetch_master(base_url: str) -> dict:
    result = {}
    for name in DIMENSIONS:
        response = requests.get(f"{base_url}/api/v1/master/{name}", timeout=10)
        response.raise_for_status()
        result[name] = response.json()
    return result


def load_gold(conn, master: dict, batch_id: str) -> int:
    with conn, conn.cursor() as cur:
        for name, (table, key, columns) in DIMENSIONS.items():
            updates = ", ".join(f"{c} = EXCLUDED.{c}" for c in columns if c != key)
            execute_values(
                cur,
                f"INSERT INTO {table} ({', '.join(columns)}) VALUES %s "
                f"ON CONFLICT ({key}) DO UPDATE SET {updates}, updated_at = NOW()",
                [tuple(item[c] for c in columns) for item in master[name]],
            )
        cur.execute("SELECT COUNT(*) FROM silver.clean_orders WHERE batch_id = %s", (batch_id,))
        expected = cur.fetchone()[0]
        if expected == 0:
            cur.execute("SELECT total_valid FROM dq_audit.batch_runs WHERE batch_id = %s", (batch_id,))
            run = cur.fetchone()
            if run and run[0] == 0:  # seluruh record batch ini ditolak: sah, tidak ada fakta
                return 0
            raise RuntimeError(f"Tidak ada data Silver untuk batch_id={batch_id}")
        cur.execute("DELETE FROM gold.fact_orders WHERE batch_id = %s", (batch_id,))
        cur.execute(FACT_SQL, (batch_id,))
        loaded = cur.rowcount
        if loaded != expected:  # ID tanpa pasangan di dimensi: batalkan, jangan hilang diam-diam
            raise RuntimeError(f"Rekonsiliasi gagal: silver={expected} fact={loaded}")
    return loaded


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--batch-id", required=True)
    args = parser.parse_args()
    master = fetch_master(os.environ.get("MASTER_API_URL", "http://fastapi-app:8000"))
    conn = psycopg2.connect(
        host=os.environ["POSTGRES_HOST"], port=os.environ["POSTGRES_PORT"], dbname=os.environ["DWH_DB_NAME"],
        user=os.environ["ETL_WRITER_USER"], password=os.environ["ETL_WRITER_PASSWORD"],
    )
    try:
        loaded = load_gold(conn, master, args.batch_id)
    finally:
        conn.close()
    print(f"GOLD batch={args.batch_id} fact_rows={loaded}", flush=True)


if __name__ == "__main__":
    main()
