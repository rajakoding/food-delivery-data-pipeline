"""
Spark Structured Streaming dengan dua query:
  1. Kafka -> MinIO Bronze (data mentah, tanpa pembersihan).
  2. Kafka -> filter -> window 1 menit per zona -> alert di gold.realtime_zone_alerts.
     Angka alert bersifat sementara (tanpa deduplikasi); angka resmi ada di Gold batch.

Setiap pesan disimpan apa adanya (bytes) beserta topic, partition, dan offset,
sehingga data rusak pun tetap tersedia untuk diperiksa pada tahap Silver.
"""
import os
import pwd
import signal

from pyspark.sql import DataFrame, SparkSession
from pyspark.sql import functions as F
from pyspark.sql import types as T

BRONZE_PATH = "s3a://bronze/orders/raw"
CHECKPOINT_PATH = "/opt/spark/checkpoints/bronze_orders"
ALERT_CHECKPOINT_PATH = "/opt/spark/checkpoints/zone_alerts"

ORDER_SCHEMA = T.StructType([
    T.StructField("event_id", T.StringType()),
    T.StructField("zone_id", T.StringType()),
    T.StructField("order_status", T.StringType()),
    T.StructField("subtotal_idr", T.DoubleType()),
    T.StructField("event_timestamp", T.StringType()),
])
ZONES = [f"ZONE-{i:02d}" for i in range(1, 6)]

UPSERT_SQL = """
INSERT INTO gold.realtime_zone_alerts
  (window_start, window_end, zone_id, alert_type, created_orders, delivered_events, cancelled_events,
   cancelled_event_share, provisional_delivered_subtotal_idr, threshold_value, severity)
VALUES %s
ON CONFLICT (window_start, window_end, zone_id, alert_type) DO UPDATE SET
  created_orders = EXCLUDED.created_orders, delivered_events = EXCLUDED.delivered_events,
  cancelled_events = EXCLUDED.cancelled_events, cancelled_event_share = EXCLUDED.cancelled_event_share,
  provisional_delivered_subtotal_idr = EXCLUDED.provisional_delivered_subtotal_idr,
  threshold_value = EXCLUDED.threshold_value, severity = EXCLUDED.severity
"""

RUNNING = True


def _stop(signum, frame):
    global RUNNING
    RUNNING = False


def ensure_passwd_entry(path: str = "/etc/passwd") -> None:
    """Container berjalan sebagai HOST_UID yang tidak dikenal image. Tanpa entri passwd,
    Java/Hadoop gagal start. Image Airflow mengizinkan grup 0 menulis /etc/passwd."""
    try:
        pwd.getpwuid(os.getuid())
    except KeyError:
        with open(path, "a", encoding="utf-8") as f:
            f.write(f"spark:x:{os.getuid()}:0:spark:/tmp:/sbin/nologin\n")


def header(name: str):
    return F.expr(f"CAST(filter(headers, h -> h.key = '{name}')[0].value AS STRING)")


def to_bronze(kafka_df: DataFrame) -> DataFrame:
    return kafka_df.select(
        F.col("value").alias("raw_payload"),
        F.col("topic").alias("kafka_topic"),
        F.col("partition").alias("kafka_partition"),
        F.col("offset").alias("kafka_offset"),
        F.col("timestamp").alias("kafka_timestamp"),
        F.current_timestamp().alias("ingested_at"),
        header("pipeline_mode").alias("pipeline_mode"),
        header("batch_id").alias("batch_id"),
    )


def to_zone_windows(kafka_df: DataFrame) -> DataFrame:
    """Filtering + windowing: agregasi event valid per zona per 1 menit (event time)."""
    orders = (
        kafka_df.select(F.from_json(F.col("value").cast("string"), ORDER_SCHEMA).alias("o")).select("o.*")
        .withColumn("event_time", F.to_timestamp("event_timestamp"))
        .where(
            F.col("event_id").isNotNull() & F.col("event_time").isNotNull()
            & F.col("zone_id").isin(ZONES)
            & F.col("order_status").isin("CREATED", "DELIVERED", "CANCELLED")
            & (F.col("subtotal_idr") >= 0)
        )
    )

    def count_status(status):
        return F.sum(F.when(F.col("order_status") == status, 1).otherwise(0))

    return (
        orders.withWatermark("event_time", "2 minutes")
        .groupBy(F.window("event_time", "1 minute"), "zone_id")
        .agg(
            F.count("*").alias("total"),
            count_status("CREATED").alias("created"),
            count_status("DELIVERED").alias("delivered"),
            count_status("CANCELLED").alias("cancelled"),
            F.sum(F.when(F.col("order_status") == "DELIVERED", F.col("subtotal_idr")).otherwise(0)).alias("subtotal"),
        )
        .select(
            F.date_format("window.start", "yyyy-MM-dd HH:mm:ssXXX").alias("window_start"),
            F.date_format("window.end", "yyyy-MM-dd HH:mm:ssXXX").alias("window_end"),
            "zone_id", "total", "created", "delivered", "cancelled", "subtotal",
        )
    )


def build_alerts(rows, min_orders: int, min_cancel: int, share_threshold: float) -> list:
    alerts = []
    for r in rows:
        share = r["cancelled"] / r["total"]
        found = []
        if r["created"] >= min_orders:
            found.append(("HIGH_DEMAND", min_orders, r["created"]))
        if r["cancelled"] >= min_cancel and share >= share_threshold:
            found.append(("HIGH_CANCELLATION", share_threshold, share))
        for alert_type, threshold, value in found:
            alerts.append((
                r["window_start"], r["window_end"], r["zone_id"], alert_type, r["created"], r["delivered"],
                r["cancelled"], round(share, 4), r["subtotal"], threshold,
                "CRITICAL" if value >= 2 * threshold else "WARNING",
            ))
    return alerts


def write_alerts(batch_df: DataFrame, batch_id: int) -> None:
    import psycopg2
    from psycopg2.extras import execute_values

    alerts = build_alerts(
        batch_df.collect(),
        int(os.environ["SURGE_MIN_ORDERS_THRESHOLD"]),
        int(os.environ["SURGE_MIN_CANCEL_COUNT"]),
        float(os.environ["SURGE_CANCEL_SHARE_THRESHOLD"]),
    )
    if not alerts:
        return
    conn = psycopg2.connect(
        host=os.environ["POSTGRES_HOST"], port=os.environ["POSTGRES_PORT"], dbname=os.environ["DWH_DB_NAME"],
        user=os.environ["ETL_WRITER_USER"], password=os.environ["ETL_WRITER_PASSWORD"],
    )
    try:
        with conn, conn.cursor() as cur:
            execute_values(cur, UPSERT_SQL, alerts)
    finally:
        conn.close()
    print(f"alerts batch={batch_id} rows={len(alerts)}", flush=True)


def build_session() -> SparkSession:
    return (
        SparkSession.builder.appName("bronze-orders-stream")
        .master("local[1]")
        .config("spark.driver.memory", "512m")
        .config("spark.sql.shuffle.partitions", "1")
        .config("spark.sql.session.timeZone", "UTC")
        .config("spark.hadoop.fs.s3a.endpoint", os.environ["MINIO_ENDPOINT"])
        .config("spark.hadoop.fs.s3a.access.key", os.environ["AWS_ACCESS_KEY_ID"])
        .config("spark.hadoop.fs.s3a.secret.key", os.environ["AWS_SECRET_ACCESS_KEY"])
        .config("spark.hadoop.fs.s3a.path.style.access", "true")
        .config("spark.hadoop.fs.s3a.connection.ssl.enabled", "false")
        .getOrCreate()
    )


def main() -> None:
    ensure_passwd_entry()
    spark = build_session()
    spark.sparkContext.setLogLevel("WARN")

    source = (
        spark.readStream.format("kafka")
        .option("kafka.bootstrap.servers", os.environ["KAFKA_BOOTSTRAP_SERVERS"])
        .option("subscribe", os.environ["KAFKA_TOPIC_ORDERS"])
        .option("startingOffsets", "earliest")
        .option("includeHeaders", "true")
        .option("maxOffsetsPerTrigger", "2000")
        .load()
    )

    query = (
        to_bronze(source)
        .writeStream.format("parquet")
        .option("path", BRONZE_PATH)
        .option("checkpointLocation", CHECKPOINT_PATH)
        .partitionBy("pipeline_mode", "batch_id")
        .trigger(processingTime="15 seconds")
        .start()
    )

    alert_query = (
        to_zone_windows(source)
        .writeStream.outputMode("update")
        .foreachBatch(write_alerts)
        .option("checkpointLocation", ALERT_CHECKPOINT_PATH)
        .trigger(processingTime="15 seconds")
        .start()
    )
    print(
        "alert thresholds: min_orders={} min_cancel={} cancel_share={}".format(
            os.environ["SURGE_MIN_ORDERS_THRESHOLD"], os.environ["SURGE_MIN_CANCEL_COUNT"],
            os.environ["SURGE_CANCEL_SHARE_THRESHOLD"]),
        flush=True,
    )

    signal.signal(signal.SIGTERM, _stop)
    signal.signal(signal.SIGINT, _stop)
    print("bronze stream STARTED", flush=True)

    last_batch = -1
    while RUNNING:
        # awaitTermination melempar exception bila query gagal, sehingga container direstart.
        if spark.streams.awaitAnyTermination(5):
            break
        progress = query.lastProgress
        if progress and progress["batchId"] != last_batch and progress["numInputRows"] > 0:
            last_batch = progress["batchId"]
            print(f"batch={last_batch} rows={progress['numInputRows']}", flush=True)

    query.stop()
    alert_query.stop()
    spark.stop()


if __name__ == "__main__":
    main()
