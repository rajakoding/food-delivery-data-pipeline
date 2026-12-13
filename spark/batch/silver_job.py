"""
Batch Silver: Bronze (MinIO) -> validasi & deduplikasi -> PostgreSQL + quarantine.

Aturan diperiksa berurutan, satu record hanya mendapat satu kategori:
  1. INVALID_SCHEMA   bukan JSON object, field kurang/berlebih, tipe salah
  2. MISSING_VALUE    field wajib null atau kosong
  3. INVALID_DOMAIN   status atau zona tidak dikenal
  4. INVALID_RANGE    nilai uang negatif/terlalu besar, rating di luar 1-5
  5. DUPLICATE_RECORD event_id yang sama sudah muncul pada offset lebih awal

Job aman dijalankan ulang: data batch yang sama diganti dalam satu transaksi.
"""
import argparse
import base64
import json
import math
import os
import time
import uuid
from collections import Counter
from datetime import datetime

from pyspark.sql import SparkSession, Window
from pyspark.sql import functions as F
from pyspark.sql import types as T

BRONZE_PATH = os.environ.get("BRONZE_PATH", "s3a://bronze/orders/raw")

STRING_FIELDS = ["event_id", "order_id", "user_id", "restaurant_id", "driver_id", "zone_id", "order_status"]
MONEY_FIELDS = ["subtotal_idr", "delivery_fee_idr"]
ALL_FIELDS = STRING_FIELDS + MONEY_FIELDS + ["driver_rating", "event_timestamp"]
NULLABLE = {"driver_id", "driver_rating"}
STATUSES = {"CREATED", "DELIVERED", "CANCELLED"}
ZONES = {f"ZONE-{i:02d}" for i in range(1, 6)}
CATEGORIES = ["MISSING_VALUE", "INVALID_RANGE", "INVALID_DOMAIN", "DUPLICATE_RECORD", "INVALID_SCHEMA"]


def _reject_constant(value):
    raise ValueError(f"konstanta tidak valid: {value}")


def _is_number(value) -> bool:
    return isinstance(value, (int, float)) and not isinstance(value, bool) and math.isfinite(value)


def validate(payload: bytes):
    """Mengembalikan (kategori atau None, alasan, dict hasil parse atau None)."""
    try:
        data = json.loads(bytes(payload).decode("utf-8"), parse_constant=_reject_constant)
    except (ValueError, TypeError, RecursionError):
        return "INVALID_SCHEMA", "payload bukan JSON yang valid", None
    if not isinstance(data, dict):
        return "INVALID_SCHEMA", "payload bukan JSON object", None
    if set(data) != set(ALL_FIELDS):
        return "INVALID_SCHEMA", "field kurang atau tidak dikenal", data

    for name in STRING_FIELDS + ["event_timestamp"]:
        value = data[name]
        if value is not None and (not isinstance(value, str) or "\x00" in value or len(value) > 64):
            return "INVALID_SCHEMA", f"tipe atau panjang salah: {name}", data
    for name in MONEY_FIELDS + ["driver_rating"]:
        if data[name] is not None and not _is_number(data[name]):
            return "INVALID_SCHEMA", f"bukan angka: {name}", data

    for name in ALL_FIELDS:
        value = data[name]
        if name not in NULLABLE and (value is None or (isinstance(value, str) and not value.strip())):
            return "MISSING_VALUE", f"field wajib kosong: {name}", data

    try:
        if datetime.fromisoformat(data["event_timestamp"].replace("Z", "+00:00")).tzinfo is None:
            return "INVALID_SCHEMA", "event_timestamp tanpa zona waktu", data
    except ValueError:
        return "INVALID_SCHEMA", "event_timestamp bukan ISO 8601", data

    if data["order_status"] not in STATUSES:
        return "INVALID_DOMAIN", "order_status tidak dikenal", data
    if data["zone_id"] not in ZONES:
        return "INVALID_DOMAIN", "zone_id tidak dikenal", data

    for name in MONEY_FIELDS:
        if not 0 <= data[name] < 10**10:
            return "INVALID_RANGE", f"di luar rentang: {name}", data
    rating = data["driver_rating"]
    if rating is not None and not 1.0 <= rating <= 5.0:
        return "INVALID_RANGE", "di luar rentang: driver_rating", data

    return None, None, data


RESULT_SCHEMA = T.StructType([
    T.StructField("category", T.StringType()),
    T.StructField("reason", T.StringType()),
    T.StructField("event_id", T.StringType()),
    T.StructField("data_json", T.StringType()),
])


def _validate_row(payload):
    category, reason, data = validate(payload)
    event_id = data.get("event_id") if isinstance(data, dict) else None
    if not isinstance(event_id, str) or "\x00" in event_id:
        event_id = None
    return category, reason, event_id[:64] if event_id else None, json.dumps(data) if data is not None else None


def classify(bronze_df):
    checked = bronze_df.withColumn("v", F.udf(_validate_row, RESULT_SCHEMA)("raw_payload")).select("*", "v.*").drop("v")
    # Duplikat hanya dinilai di antara record yang lolos aturan lain.
    window = Window.partitionBy("event_id", F.col("category").isNull()).orderBy("kafka_partition", "kafka_offset")
    duplicate = F.col("category").isNull() & (F.row_number().over(window) > 1)
    return (
        checked.withColumn("is_duplicate", duplicate)
        .withColumn("reason", F.when(F.col("is_duplicate"), F.lit("event_id sudah diproses")).otherwise(F.col("reason")))
        .withColumn("category", F.when(F.col("is_duplicate"), F.lit("DUPLICATE_RECORD")).otherwise(F.col("category")))
        .drop("is_duplicate")
    )


def load_postgres(conn, rows, batch_id, attempt_id, started):
    from psycopg2.extras import execute_values

    valid, rejected = [], []
    for row in rows:
        data = json.loads(row["data_json"]) if row["data_json"] else None
        kafka = (row["kafka_topic"], row["kafka_partition"], row["kafka_offset"])
        if row["category"] is None:
            valid.append(tuple(data[n] for n in ALL_FIELDS) + (row["pipeline_mode"], batch_id) + kafka)
            continue
        payload = bytes(row["raw_payload"])
        order_id = data.get("order_id") if isinstance(data, dict) else None
        order_id = order_id[:64] if isinstance(order_id, str) and "\x00" not in order_id else None
        json_text = row["data_json"]
        if json_text and "\\u0000" in json_text:  # jsonb menolak karakter NUL
            json_text = None
        rejected.append((
            "{}-{}-{}".format(*kafka)[:128], row["event_id"], order_id, batch_id, attempt_id,
            row["category"], row["reason"], payload,
            payload.decode("utf-8", "replace").replace("\x00", ""), json_text,
        ) + kafka)

    counts = Counter(row["category"] for row in rows if row["category"])
    with conn, conn.cursor() as cur:
        cur.execute("DELETE FROM silver.clean_orders WHERE batch_id = %s", (batch_id,))
        cur.execute("DELETE FROM dq_audit.rejected_records WHERE batch_id = %s", (batch_id,))
        execute_values(cur, f"""INSERT INTO silver.clean_orders
            ({", ".join(ALL_FIELDS)}, pipeline_mode, batch_id, kafka_topic, kafka_partition, kafka_offset)
            VALUES %s""", valid)
        execute_values(cur, """INSERT INTO dq_audit.rejected_records
            (audit_record_key, event_id, order_id, batch_id, attempt_id, anomaly_category, rejection_reason,
             raw_payload_bytes, raw_payload_text, raw_payload_json, kafka_topic, kafka_partition, kafka_offset)
            VALUES %s""", rejected)
        cur.execute("""INSERT INTO dq_audit.batch_runs
            (batch_id, attempt_id, pipeline_mode, total_raw, total_valid, total_rejected,
             cnt_missing, cnt_invalid_range, cnt_invalid_domain, cnt_duplicate, cnt_invalid_schema,
             execution_time_sec)
            VALUES (%s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s)
            ON CONFLICT (batch_id) DO UPDATE SET
              attempt_id = EXCLUDED.attempt_id, pipeline_mode = EXCLUDED.pipeline_mode,
              total_raw = EXCLUDED.total_raw, total_valid = EXCLUDED.total_valid,
              total_rejected = EXCLUDED.total_rejected, cnt_missing = EXCLUDED.cnt_missing,
              cnt_invalid_range = EXCLUDED.cnt_invalid_range, cnt_invalid_domain = EXCLUDED.cnt_invalid_domain,
              cnt_duplicate = EXCLUDED.cnt_duplicate, cnt_invalid_schema = EXCLUDED.cnt_invalid_schema,
              execution_time_sec = EXCLUDED.execution_time_sec, run_timestamp = NOW()""",
            (batch_id, attempt_id, rows[0]["pipeline_mode"], len(rows), len(valid), len(rejected),
             *[counts[c] for c in CATEGORIES], round(time.time() - started, 3)))
    return len(valid), dict(counts)


def write_quarantine(rows, batch_id, attempt_id):
    """Satu PUT per percobaan: tidak membutuhkan izin hapus."""
    import boto3

    lines = [json.dumps({
        "category": r["category"], "reason": r["reason"], "kafka_topic": r["kafka_topic"],
        "kafka_partition": r["kafka_partition"], "kafka_offset": r["kafka_offset"],
        "raw_payload_base64": base64.b64encode(bytes(r["raw_payload"])).decode(),
    }) for r in rows if r["category"]]
    if not lines:
        return
    client = boto3.client(
        "s3", endpoint_url=os.environ["MINIO_ENDPOINT"], region_name="us-east-1",
        aws_access_key_id=os.environ["MINIO_QUARANTINE_WRITER_USER"],
        aws_secret_access_key=os.environ["MINIO_QUARANTINE_WRITER_PASSWORD"],
    )
    key = f"orders/batch_id={batch_id}/attempt_id={attempt_id}/rejected.jsonl"
    client.put_object(Bucket="quarantine", Key=key, Body="\n".join(lines).encode())


def expected_records(batch_id: str):
    """Jumlah record menurut manifest generator; None bila manifest tidak ada."""
    shared = os.environ.get("SHARED_ALERTS_DIR", "/opt/shared_alerts")
    try:
        with open(os.path.join(shared, "manifests", f"manifest_{batch_id}.json"), encoding="utf-8") as f:
            return json.load(f).get("expected_total_records")
    except FileNotFoundError:
        return None


def build_session() -> SparkSession:
    builder = (
        SparkSession.builder.appName("silver-orders-batch")
        .master("local[1]")
        .config("spark.driver.memory", "512m")
        .config("spark.sql.shuffle.partitions", "1")
        .config("spark.sql.session.timeZone", "UTC")
    )
    if BRONZE_PATH.startswith("s3a://"):
        builder = (
            builder.config("spark.hadoop.fs.s3a.endpoint", os.environ["MINIO_ENDPOINT"])
            .config("spark.hadoop.fs.s3a.access.key", os.environ["MINIO_BATCH_READER_USER"])
            .config("spark.hadoop.fs.s3a.secret.key", os.environ["MINIO_BATCH_READER_PASSWORD"])
            .config("spark.hadoop.fs.s3a.path.style.access", "true")
            .config("spark.hadoop.fs.s3a.connection.ssl.enabled", "false")
        )
    return builder.getOrCreate()


def main() -> None:
    import psycopg2

    parser = argparse.ArgumentParser()
    parser.add_argument("--batch-id", required=True)
    args = parser.parse_args()
    started = time.time()
    attempt_id = uuid.uuid4().hex

    spark = build_session()
    spark.sparkContext.setLogLevel("ERROR")
    try:
        bronze = spark.read.parquet(BRONZE_PATH).where(F.col("batch_id") == args.batch_id)
        rows = classify(bronze).collect()  # volume batch kecil; cukup di driver
    finally:
        spark.stop()
    if not rows:
        raise SystemExit(f"Tidak ada data Bronze untuk batch_id={args.batch_id}")

    expected = expected_records(args.batch_id)
    if expected and len(rows) < expected:  # Bronze belum lengkap: gagal supaya Airflow mencoba lagi
        raise SystemExit(f"Bronze belum lengkap: {len(rows)}/{expected} untuk batch_id={args.batch_id}")

    write_quarantine(rows, args.batch_id, attempt_id)
    conn = psycopg2.connect(
        host=os.environ["POSTGRES_HOST"], port=os.environ["POSTGRES_PORT"], dbname=os.environ["DWH_DB_NAME"],
        user=os.environ["ETL_WRITER_USER"], password=os.environ["ETL_WRITER_PASSWORD"],
    )
    try:
        total_valid, counts = load_postgres(conn, rows, args.batch_id, attempt_id, started)
    finally:
        conn.close()
    print(f"SILVER batch={args.batch_id} raw={len(rows)} valid={total_valid} rejected={counts}", flush=True)


if __name__ == "__main__":
    main()
