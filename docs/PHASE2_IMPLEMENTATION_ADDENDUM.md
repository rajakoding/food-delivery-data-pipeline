# PHASE 2 Implementation Addendum — Traceability, Security, Offline Deployment & Audit Log

Dokumen ini mencatat seluruh penyelarasan teknis berdasarkan `PHASE2_PRECHECK_REV3_2.md`, `Audit_Phase2_ZIP.md`, `PHASE2_GEMINI_REMEDIATION_SPEC.md`, `PHASE2_REMEDIATION_FOLLOWUP_SPEC.md`, dan `PHASE2_FOLLOWUP_REMEDIATION_SPEC_ITERATION2.md`:

## 1. Perbaikan Keamanan, IAM, dan RBAC
- **Akses Test dari Container Airflow:** Folder `./tests` di-mount secara *read-only* ke `/opt/spark/work-dir/tests` pada container `airflow` dengan direktori target berpemilik `1000:0` di `docker/spark-airflow/Dockerfile`.
- **Kontrak MinIO IAM Bucket-Level, Prefix Isolation, & Write-Without-Delete Versioned Quarantine:**
  - `s3:GetBucketLocation` dipisahkan ke statement bucket-level tersendiri tanpa kondisi `s3:prefix` agar SDK S3A/boto3 dapat memeriksa lokasi bucket tanpa bentrok kondisi prefix.
  - `s3:ListBucket` dibatasi pada kondisi `StringLike: {"s3:prefix": ["orders/*", "orders"]}` (tanpa prefix kosong `""`), sehingga listing root bucket maupun prefix di luar `orders/` ditolak (`AccessDenied`).
  - **Trade-off `s3:ListBucketMultipartUploads` vs. S3A Directory Committer:** `s3:ListBucketMultipartUploads` tetap **ditolak** pada ketiga IAM user runtime agar writer tidak dapat mengenumerasi multipart upload tertinggal di seluruh bucket lintas prefix. Pada kegagalan task/job Spark `DirectoryStagingCommitter` yang normal, pembatalan menggunakan `UploadId` yang sudah diketahui di memori melalui `s3:AbortMultipartUpload` pada `arn:aws:s3:::<bucket>/orders/*` (tanpa memerlukan `ListBucketMultipartUploads`). Untuk mengantisipasi *orphan multipart upload* akibat crash mendadak (`SIGKILL`/OOM) saat `UploadId` hilang di memori, `minio/init_minio.sh` mengonfigurasi aturan S3 Bucket Lifecycle (`AbortIncompleteMultipartUpload: DaysAfterInitiation=1` pada prefix `orders/`) di bucket `bronze` dan `quarantine`.
  - **Kontrak Quarantine (`write-without-delete` + `bucket versioning`):** Kebijakan `spark_quarantine_writer_policy.json` mencegah `s3:DeleteObject` pada `quarantine/orders/*`, sedangkan `minio/init_minio.sh` mengaktifkan **Bucket Versioning** (`mc version enable local/quarantine`). Penimpaan key yang sama akan membuat `VersionId` baru sambil mempertahankan versi sebelumnya agar tetap dapat diaudit. Fitur S3 Object Lock / WORM **tidak** diaktifkan pada Phase 2 sehingga dokumen ini secara eksplisit menyebutnya sebagai *write-without-delete, version-preserving quarantine* (bukan WORM/immutable).
- **Urutan Startup, Idempotency, & Rotasi Kredensial MinIO:**
  - `spark-streaming` dan `airflow` bergantung pada `minio-init` dengan `condition: service_completed_successfully` sehingga tidak mulai berjalan sebelum bucket, versioning, lifecycle rules, user, dan policy siap.
  - `minio/init_minio.sh` menyelaraskan secret key user dari `.env` (`mc admin user add`), memeriksa asosiasi entitas (`mc admin policy entities`), menangani status *policy already in effect* secara sempit, serta memverifikasi autentikasi S3 tiap user secara eksplisit.
- **Pemeriksaan Loopback Port Binding Berbasis JSON Lines (`tests/check_compose_loopback.py`):**
  - Mem-parse keluaran `docker compose ps --format json` sebagai JSON Lines dan memeriksa `Publishers[].URL == "127.0.0.1"` untuk setiap entri dengan `PublishedPort > 0`, menggantikan pencocokan string `grep` yang keliru memeriksa field `"IP"`.
- **Konsistensi Kontrak RBAC PostgreSQL:**
  - `etl_writer` dibatasi ketat pada operasi DML (`SELECT, INSERT, UPDATE, DELETE`) di schema `silver`, `gold`, dan `dq_audit` tanpa hak `CREATE`/DDL.
  - Role pemilik database/migrator (`${POSTGRES_USER}`) menjalankan DDL dan memiliki `ALTER DEFAULT PRIVILEGES FOR ROLE :"migrator_user"` agar tabel/view baru pada `gold` otomatis dapat dibaca (`SELECT`) oleh `api_reader` dan `grafana_reader`, sementara akses ke `silver` dan `dq_audit` (yang menyimpan `raw_payload_bytes BYTEA`) tetap tertutup.

## 2. Stabilitas Container, Dockerfile, dan Process Supervision
- **Sintaks YAML `docker-compose.yml`:** Healthcheck `spark-streaming` menggunakan `pgrep -f '[s]tream_processor[.]py' >/dev/null` (bebas escape invalid `\.` di dalam YAML double-quoted scalar).
- **Spark-Airflow Dockerfile Permission & Build Verification:** Direktori `/home/airflow/.local` dan jalur target Spark disiapkan dengan `1000:0` mode `775`, diverifikasi writability-nya (`test -w`), dan diuji import (`pyspark`, `airflow`, `boto3`, `psycopg2`) saat `docker build`.
- **Airflow Admin Reconciliation & Child-Process Supervision (`scripts/airflow_entrypoint.sh`):**
  - Pemeriksaan eksistensi user admin menggunakan `airflow users list --output json` dan parsing JSON eksak atas field `username` (gagal tertutup jika CLI error atau output JSON rusak; tidak pernah mencetak password ke log).
  - Menggunakan konstruksi `if wait -n ...; then ... else ... fi` dengan `set -Eeuo pipefail` sehingga setiap kegagalan atau penghentian child process tak terduga menghentikan proses pendamping dan keluar dengan kode error non-zero, sedangkan `SIGTERM`/`SIGINT` diteruskan secara bersih dengan exit code `0`.

## 3. Offline Deployment & Integritas JAR/Bundle
- **Prasyarat Versi Docker Compose:** Minimum **Docker Compose v2.21.0+** (diverifikasi oleh `make compose-version-check`).
- **Model Kepercayaan 8 JAR:** `scripts/prepare_offline_artifacts.sh` gagal tertutup (*fail closed*) apabila `docker/spark-airflow/jars.expected.sha256` belum berisi 8 digest 64-hex valid. Penguncian satu kali (`make lock-jars`) mengunduh ke file sementara `.part.$$`, memvalidasi `.sha1` dan memeriksa tanda tangan PGP `.asc` upstream Maven Central (gagal langsung jika signature buruk; mencatat status `PASS` atau `SKIPPED` per JAR), lalu melabeli lockfile sesuai tingkat verifikasi yang tercapai sebelum melakukan *atomic rename*.
- **Sidecar Checksum Wajib pada Offline Bundle:** `make load-offline-bundle` gagal tertutup (*fail closed*) bila `offline-bundles/food-delivery-phase2-images.tar.sha256` hilang atau tidak cocok sebelum menjalankan `docker load`.

## 4. Batas Konfigurasi Memori (`mem_limit`) per Container
Total batas maksimum konfigurasi (`mem_limit`) seluruh **9 layanan *long-running*** pada `docker-compose.yml` adalah **4.272 MiB (~4,17 GiB)** (atau **4.432 MiB / ~4,33 GiB** apabila layanan on-demand `generator` pada profile `tools` dijalankan bersamaan):

| Layanan | Tipe Siklus Hidup | Batas `mem_limit` | Keterangan |
| :--- | :--- | :---: | :--- |
| `postgres` | Long-running (1/9) | 384 MiB | `shared_buffers=96MB`, `max_connections=35` |
| `kafka` | Long-running (2/9) | 768 MiB | KRaft single-node, `KAFKA_HEAP_OPTS="-Xms320M -Xmx448M"` |
| `minio` | Long-running (3/9) | 256 MiB | Object storage lokal (`bronze` & `quarantine` versioned) |
| `docker-proxy` | Long-running (4/9) | 48 MiB | HAProxy read-only allowlist proxy |
| `fastapi-app` | Long-running (5/9) | 192 MiB | 1 worker Uvicorn (`/health` & `/metrics` scaffold) |
| `spark-streaming` | Long-running (6/9) | 960 MiB | Mode `STANDBY` pada PHASE 2 |
| `airflow` | Long-running (7/9) | 1.280 MiB | `LocalExecutor`, 1 webserver worker, `parallelism=2` |
| `prometheus` | Long-running (8/9) | 192 MiB | Retensi metrik 24 jam |
| `grafana` | Long-running (9/9) | 192 MiB | Auto-provisioned PostgreSQL & Prometheus datasources |
| `minio-init` | One-shot init | 96 MiB | Berhenti (`exited:0`) setelah inisialisasi selesai |
| `generator` | On-demand (`tools`) | 160 MiB | Stub CLI Phase 2 |

> **Catatan Penting:** Angka di atas merupakan batas maksimum konfigurasi (`mem_limit`), **bukan** hasil pengukuran konsumsi RAM aktual (*Resident Set Size* / RSS). Pengukuran RSS aktual dan uji beban pada perangkat target 4,5–5,5 GiB belum dijalankan (`NOT RUN`).
