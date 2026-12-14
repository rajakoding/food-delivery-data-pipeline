# Panduan Pengujian

Jalankan dari folder proyek setelah `./scripts/run.sh` selesai dan semua service `healthy` (`minio-init` `Exited (0)`).

Angka pada "Hasil yang diharapkan" berlaku untuk sistem yang baru dijalankan. Gunakan `batch-id` baru setiap kali mengulang.

## 1. Fungsional dan integrasi

```bash
docker compose ps -a
docker compose run --rm --no-deps --pull never generator --mode stream --count 100 --batch-id uji-stream
```

Tunggu sekitar 6 menit (satu jadwal Airflow), lalu:

```bash
docker exec airflow airflow dags list-runs -d food_delivery_batch
docker exec postgres sh -c 'psql -U "$POSTGRES_USER" -d "$DWH_DB_NAME" -c "select batch_id,count(*) from gold.fact_orders group by 1 order by 1"'
```

**Hasil yang diharapkan:** generator menampilkan `delivered=100/100`, ada run `success`, dan `uji-stream` berisi 100 baris. Data tampil di Grafana (`http://localhost:3000`).

## 2. Data quality

```bash
docker compose run --rm --no-deps --pull never generator --mode dq-test --batch-id uji-dq
```

Tunggu sekitar 6 menit, lalu:

```bash
docker exec postgres sh -c 'psql -U "$POSTGRES_USER" -d "$DWH_DB_NAME" -c "select total_raw,total_valid,total_rejected,cnt_missing,cnt_invalid_range,cnt_invalid_domain,cnt_duplicate,cnt_invalid_schema from gold.v_dq_audit_summary where batch_id = '\''uji-dq'\''"'
```

**Hasil yang diharapkan:** 1000, 850, 150, lalu 30, 30, 30, 40, 20.

## 3. Alert real-time

```bash
docker compose run --rm --no-deps --pull never generator --mode stream --count 1200 --rate 20 --batch-id uji-surge
sleep 40
docker exec postgres sh -c 'psql -U "$POSTGRES_USER" -d "$DWH_DB_NAME" -c "select alert_type,severity,count(*) from gold.realtime_zone_alerts group by 1,2"'
```

**Hasil yang diharapkan:** ada alert `HIGH_DEMAND`. Jumlahnya dapat berbeda karena bergantung pada batas jendela waktu.

## 4. Penanganan kegagalan

```bash
docker exec airflow airflow dags trigger food_delivery_batch -c '{"batch_id":"tidak_ada"}'
sleep 180
docker exec airflow airflow dags list-runs -d food_delivery_batch | head -6
docker exec postgres sh -c 'psql -U "$POSTGRES_USER" -d "$DWH_DB_NAME" -c "select task_id,severity,created_at from gold.v_pipeline_alerts_serving"'
```

**Hasil yang diharapkan:** setelah 3 percobaan run berstatus `failed`, dan satu alert `silver_quality` tercatat.

## 5. Keamanan

Semua percobaan berikut harus **ditolak**. Data tidak berubah.

```bash
( set -a; source .env; set +a
docker exec postgres sh -c "psql -U \"\$POSTGRES_USER\" -d \"\$DWH_DB_NAME\" -c 'SET ROLE \"$GRAFANA_READER_USER\"' -c 'SELECT 1 FROM silver.clean_orders LIMIT 1' -c 'DELETE FROM gold.fact_orders WHERE false'"

docker exec -i spark-streaming python3 - <<'EOF'
import os, boto3
from botocore.exceptions import ClientError
s3 = boto3.client("s3", endpoint_url=os.environ["MINIO_ENDPOINT"], region_name="us-east-1")
tests = {
    "writer hapus data mentah": lambda: s3.delete_object(Bucket="bronze", Key="orders/raw/uji-tidak-ada"),
    "writer tulis ke quarantine": lambda: s3.put_object(Bucket="quarantine", Key="orders/uji", Body=b"x"),
    "writer tulis di luar orders/": lambda: s3.put_object(Bucket="bronze", Key="uji", Body=b"x"),
}
for name, run in tests.items():
    try:
        run(); print("GAGAL (diizinkan):", name)
    except ClientError as e:
        print("LOLOS (ditolak):", name, e.response["Error"]["Code"])
EOF
)

docker ps --format "table {{.Names}}\t{{.Ports}}"
```

**Hasil yang diharapkan:** dua pesan `permission denied`, tiga baris `LOLOS (ditolak)`, dan semua port yang dibuka ke host diawali `127.0.0.1`.

## 6. Performa dan resource

Panel *Latency*, *Throughput*, *Memori container*, dan *CPU container* ada di dashboard Grafana.

```bash
docker stats --no-stream
```

Latency dihitung dari saat event dibuat sampai masuk Gold, sehingga termasuk waktu menunggu jadwal Airflow.
