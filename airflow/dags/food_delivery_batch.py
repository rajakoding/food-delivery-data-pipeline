"""
Orkestrasi batch: cari batch baru -> Silver (validasi) -> Gold (star schema).

Terjadwal tiap 5 menit, satu batch per run. Bisa dipicu manual dengan
config {"batch_id": "..."} untuk memproses ulang batch tertentu.
"""
import json
import os
import re
from datetime import datetime, timedelta
from pathlib import Path

from airflow import DAG
from airflow.operators.bash import BashOperator
from airflow.operators.python import ShortCircuitOperator

BATCH_ID_PATTERN = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_.-]{0,63}$")
JOBS = "/opt/spark/work-dir/spark/batch"


def connect():
    import psycopg2

    return psycopg2.connect(
        host=os.environ["POSTGRES_HOST"], port=os.environ["POSTGRES_PORT"], dbname=os.environ["DWH_DB_NAME"],
        user=os.environ["ETL_WRITER_USER"], password=os.environ["ETL_WRITER_PASSWORD"],
    )


def completed_batches(manifest_dir: Path) -> list:
    """Batch yang selesai dikirim generator, urut dari yang paling lama."""
    found = []
    for path in manifest_dir.glob("manifest_*.json"):
        try:
            data = json.loads(path.read_text(encoding="utf-8"))
        except (OSError, ValueError):
            continue
        batch_id = str(data.get("batch_id", ""))
        if (data.get("status") == "COMPLETE" and data.get("expected_total_records")
                and BATCH_ID_PATTERN.match(batch_id)):
            found.append((data.get("generated_at_utc", ""), batch_id))
    return [batch_id for _, batch_id in sorted(found)]


def finished_batches(conn) -> set:
    with conn, conn.cursor() as cur:
        cur.execute("""SELECT b.batch_id FROM dq_audit.batch_runs b
                       WHERE b.total_valid = 0
                          OR EXISTS (SELECT 1 FROM gold.fact_orders f WHERE f.batch_id = b.batch_id)""")
        return {row[0] for row in cur.fetchall()}


def pick_batch(**context):
    """Mengembalikan batch_id berikutnya, atau False agar task selanjutnya dilewati."""
    requested = (context["dag_run"].conf or {}).get("batch_id")
    if requested:
        if not BATCH_ID_PATTERN.match(str(requested)):
            raise ValueError("batch_id tidak valid")
        return requested
    shared = Path(os.environ.get("SHARED_ALERTS_DIR", "/opt/shared_alerts"))
    conn = connect()
    try:
        done = finished_batches(conn)
    finally:
        conn.close()
    return next((b for b in completed_batches(shared / "manifests") if b not in done), False)


def record_alert(context):
    """Notifikasi kegagalan: dicatat di dq_audit.pipeline_alerts (dibaca dashboard)."""
    ti = context["task_instance"]
    message = str(context.get("exception"))[:2000]
    print(f"[ALERT] {ti.dag_id}.{ti.task_id} gagal: {message}", flush=True)
    conn = connect()
    try:
        with conn, conn.cursor() as cur:
            cur.execute("""INSERT INTO dq_audit.pipeline_alerts (dag_id, task_id, run_id, severity, error_message)
                           VALUES (%s, %s, %s, 'ERROR', %s)""", (ti.dag_id, ti.task_id, ti.run_id, message))
    finally:
        conn.close()


with DAG(
    dag_id="food_delivery_batch",
    start_date=datetime(2026, 12, 1),
    schedule="*/5 * * * *",
    catchup=False,
    max_active_runs=1,
    default_args={
        "retries": 2,
        "retry_delay": timedelta(seconds=30),
        "execution_timeout": timedelta(minutes=5),
        "on_failure_callback": record_alert,
    },
    tags=["food-delivery"],
) as dag:
    discover = ShortCircuitOperator(task_id="discover_batch", python_callable=pick_batch)
    batch = "{{ ti.xcom_pull(task_ids='discover_batch') }}"
    silver = BashOperator(task_id="silver_quality", bash_command=f"python3 {JOBS}/silver_job.py --batch-id '{batch}'")
    gold = BashOperator(task_id="gold_star_schema", bash_command=f"python3 {JOBS}/gold_job.py --batch-id '{batch}'")
    discover >> silver >> gold
