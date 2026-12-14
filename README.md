# Online Food Delivery Data Pipeline

Final Project Pemrosesan dan Infrastruktur Data: pipeline end-to-end untuk memantau pesanan makanan daring, dari ingestion sampai dashboard. Seluruh data bersifat sintetis.

## Arsitektur

```
Generator ──> Kafka (orders_stream) ──> Spark Structured Streaming ──┬──> MinIO Bronze (data mentah)
                                                                     └──> window 1 menit ──> gold.realtime_zone_alerts

Airflow (tiap 5 menit):
  Bronze ──> Silver (validasi) ──┬──> silver.clean_orders
                                 └──> dq_audit + MinIO quarantine
  Silver + REST API (data master) ──> Gold (dimensi + fact_orders)

Grafana <── PostgreSQL (schema gold)          Prometheus <── FastAPI /metrics
```

| Lapisan | Teknologi |
|---|---|
| Ingestion | Python generator, Apache Kafka, FastAPI |
| Processing | Apache Spark (streaming dan batch), SQL |
| Storage | MinIO (Bronze, quarantine), PostgreSQL (Silver, Gold, audit) |
| Orkestrasi | Apache Airflow |
| Serving | Grafana |
| Monitoring | Prometheus, healthcheck Docker, log container |
| Deployment | Docker Compose |

## Prasyarat

- Linux atau WSL2, Docker Engine/Desktop, Docker Compose, GNU Make, Python 3
- Bundel Docker image proyek (lihat langkah di bawah)

## Menjalankan

1. Unduh bundel Docker image: https://drive.google.com/file/d/17_MMvsKAD4ZaB9x7MZSNJFKJtEppd2wc/view?usp=sharing
2. Jalankan:

```bash
./scripts/run.sh /lokasi/food-delivery-images.tar.gz
```

Skrip memuat image, membuat `.env` bila belum ada, menyalakan service, membuat topic Kafka, dan mengaktifkan DAG. Untuk menjalankan berikutnya cukup `./scripts/run.sh`.

Kirim data:

```bash
# event valid secara kontinu
docker compose run --rm --no-deps --pull never generator --mode stream --count 100 --batch-id stream001

# 1.000 record dengan 150 anomali
docker compose run --rm --no-deps --pull never generator --mode dq-test --batch-id dq001

# lonjakan pesanan untuk memicu alert
docker compose run --rm --no-deps --pull never generator --mode stream --count 1200 --rate 20 --batch-id surge001
```

Gunakan `batch-id` baru setiap kali mengirim data.

## Akses

| Layanan | Alamat |
|---|---|
| Airflow | http://localhost:8080 |
| Grafana (folder *Online Food Delivery Pipeline*) | http://localhost:3000 |
| FastAPI (`/health`, `/metrics`, `/api/v1/master/*`) | http://localhost:8000 |
| MinIO Console | http://localhost:9001 |
| Prometheus | http://localhost:9090 |

Kredensial ada di `.env` lokal dan tidak disimpan di repository. Semua port hanya terikat ke `127.0.0.1`.

## Struktur

| Path | Isi |
|---|---|
| `generator/producer.py` | Generator event dan manifest batch |
| `spark/streaming/stream_processor.py` | Bronze, windowing, alert |
| `spark/batch/silver_job.py` | Validasi, deduplikasi, quarantine |
| `spark/batch/gold_job.py` | Dimensi dan tabel fakta |
| `airflow/dags/food_delivery_batch.py` | Orkestrasi, retry, pencatatan alert |
| `api/main.py` | REST API data master dan metrik |
| `database/init/` | Skema, role, view, dan hak akses |
| `minio/` | Bucket dan kebijakan IAM |
| `monitoring/` | Grafana, Prometheus, HAProxy |

## Aturan data quality

Diperiksa berurutan; satu record hanya mendapat satu kategori.

| Kategori | Aturan |
|---|---|
| `INVALID_SCHEMA` | Bukan JSON object, field kurang atau berlebih, tipe salah |
| `MISSING_VALUE` | Field wajib null atau kosong |
| `INVALID_DOMAIN` | `order_status` atau `zone_id` tidak dikenal |
| `INVALID_RANGE` | Nilai uang negatif, rating di luar 1-5 |
| `DUPLICATE_RECORD` | `event_id` sama sudah muncul pada offset lebih awal |

Hasil uji `dq001`: 1.000 record, 850 valid, 150 ditolak (30 missing, 30 range, 30 domain, 40 duplikat, 20 skema).

## Keterbatasan

- Uji multipart upload (smoke test Phase 2 langkah `[8/8]b`) belum lolos.
- Lifecycle `AbortIncompleteMultipartUpload` tidak diterima MinIO.
- Job Silver mengumpulkan data ke driver, sehingga hanya cocok untuk volume kecil.
- Alert real-time bersifat sementara karena tanpa deduplikasi.

## Pengujian

Lihat [docs/PENGUJIAN.md](docs/PENGUJIAN.md).
