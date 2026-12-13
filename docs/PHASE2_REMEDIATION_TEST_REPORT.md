# PHASE 2 Remediation Verification & Test Report (Iteration 2)

**Tanggal Audit:** 2026-12-05  
**Basis Source Code:** `food-delivery-data-pipeline-phase2-followup-remediated.zip` -> direvisi mengikuti `PHASE2_FOLLOWUP_REMEDIATION_SPEC_ITERATION2.md`  
**Lingkungan Eksekusi Pengujian:**
- **OS / Kernel:** Linux sandbox container
- **Python:** Python 3.x (stdlib `json`, `py_compile`, `subprocess`, `unittest`)
- **Shell:** GNU Bash & POSIX `sh`
- **Keterbatasan Lingkungan:** Tidak tersedia daemon/CLI `docker` (`which docker` kosong), tidak tersedia `gpg` keyring penerbit Maven Central, dan tidak tersedia akses jaringan keluar (`NO_EGRESS`).

---

## 1. Ringkasan Hasil Pengujian (14 Urutan Pengujian Wajib)

| No | Pengujian (`PHASE2_FOLLOWUP_REMEDIATION_SPEC_ITERATION2.md` §4) | Tipe | Status | Perintah, Exit Code, & Bukti Aktual |
| :-: | :--- | :---: | :---: | :--- |
| 1a | **YAML 1.2 Parse `docker-compose.yml` & Variabel `.env.example`** | Static | **PASS** | Validasi YAML 1.2 double-quoted escapes + verifikasi seluruh `${VAR}` pada `docker-compose.yml` eksis di `.env.example` (`exit 0`). |
| 1b | **`docker compose --profile tools config --quiet`** | Static / CLI | **NOT RUN** | CLI `docker` / `docker compose` tidak terpasang di lingkungan sandbox (`which docker` kosong). |
| 2 | **Sintaks Bash (`bash -n`), POSIX `sh` (`sh -n`), & Kompilasi Python (`py_compile`)** | Static | **PASS** | `bash -n` lulus (`exit 0`) untuk 4 file `.sh`; `sh -n` lulus (`exit 0`) untuk `minio/init_minio.sh`; `py_compile` lulus (`exit 0`) untuk seluruh 6 file `.py` (termasuk `tests/check_compose_loopback.py`). |
| 3 | **Validasi 3 IAM JSON Policies** | Static | **PASS** | `json.loads` lulus (`exit 0`); `s3:GetBucketLocation` terpisah tanpa `s3:prefix`, `s3:ListBucket` dibatasi ke `["orders/*", "orders"]` tanpa `""`, `s3:ListBucketMultipartUploads` dihilangkan, dan SID `quarantine` berlabel `ObjectLevelWriteWithoutDeleteQuarantineOrders`. |
| 4a | **Loopback Port-Check (`tests/check_compose_loopback.py`) via Synthetic JSON Lines Fixtures** | Unit | **PASS** | Diuji dengan 5 fixture JSON Lines (`exit 0` pada `URL=127.0.0.1` & `Publishers=null/[]/PublishedPort=0`; `exit 1` dengan pesan layanan/URL/port pada `URL=0.0.0.0`, `URL=::`, serta input JSON rusak/kosong). |
| 4b | **Loopback Port-Check terhadap Project Compose Berjalan** | Integration | **NOT RUN** | Memerlukan daemon Docker untuk menjalankan `docker compose ps --format json`. |
| 5 | **Unit Test Airflow Admin Detection (`airflow users list --output json`) & Process Supervision** | Unit | **PASS** | Diuji langsung terhadap `scripts/airflow_entrypoint.sh` dengan stub `airflow` (`exit 0` seluruh kasus): (1) user tidak ada -> `airflow users create` dipanggil tanpa password bocor ke log; (2) user sudah ada -> create dilewati; (3) user berbeda -> create dipanggil sekali; (4) JSON rusak / CLI gagal -> abort immediate (`exit 1` / `exit 2`) tanpa memanggil `users create`; (5) `db migrate` gagal, child exit non-zero, child exit 0 tak terduga, dan `SIGTERM` seluruhnya berperilaku sesuai kontrak. |
| 6 | **Build Custom Docker Images (`api`, `spark-airflow`, `generator`)** | Integration | **NOT RUN** | Tidak ada daemon Docker maupun akses internet (`NO_EGRESS`) untuk mengunduh base image/JAR. |
| 7 | **Fresh Volume Startup vs. Persistent Volume Preservation** | Integration | **NOT RUN** | Memerlukan daemon Docker. |
| 8 | **MinIO Initialization 2x pada Persistent Volume yang Sama** | Integration | **NOT RUN** | Skrip `minio/init_minio.sh` (termasuk `mc version enable` & `mc ilm import`) dan `tests/phase2_smoke_test.sh` siap, tetapi memerlukan daemon Docker. |
| 9 | **MinIO Password Rotation (`A -> B -> A`)** | Integration | **NOT RUN** | Skenario rotasi dua arah (`A -> B` menolak `A`, lalu `B -> A` menolak `B`) telah ditambahkan ke `tests/phase2_smoke_test.sh`, tetapi memerlukan daemon Docker. |
| 10 | **MinIO IAM Positive & Negative Tests (Lintas-Bucket, Prefix Luar `orders/`, `ListBucketMultipartUploads`, & Versioned Overwrite)** | Integration | **NOT RUN** | Skenario uji ada di `tests/phase2_s3a_iam_test.py`, tetapi memerlukan container MinIO aktif. |
| 11 | **S3A Normal Commit & Failed/Aborted Commit Multipart Cleanup Tests** | Integration | **NOT RUN** | Uji task failure Spark `DirectoryStagingCommitter` & simulasi orphan multipart upload cleanup telah ditambahkan di `tests/phase2_s3a_iam_test.py`, tetapi memerlukan container Spark + MinIO aktif. |
| 12 | **PostgreSQL RBAC & Default Privileges Tests** | Integration | **NOT RUN** | Memerlukan container PostgreSQL aktif. |
| 13 | **Eksekusi `make smoke-test-phase2` 2x Berturut-turut Tanpa Hapus Volume** | E2E | **NOT RUN** | Memerlukan daemon Docker. |
| 14a | **Unit Test Fail-Closed JAR Lockfile & `--lock` Audit Flow (`scripts/prepare_offline_artifacts.sh`)** | Unit | **PASS** | Diuji dengan mock repository `file://`: (1) eksekusi normal terhadap `UNVERIFIED_OFFLINE_SANDBOX` gagal tertutup (`exit 1`); (2) `--lock` memverifikasi `.sha1`, melaporkan `sha1=PASS` & `pgp=SKIPPED`, menulis 8 digest lowercase 64-hex + label `SHA1_HTTPS_BOOTSTRAPPED_REQUIRES_HUMAN_REVIEW`; (3) eksekusi normal berikutnya memverifikasi ulang file lokal (`exit 0`); (4) file JAR korup otomatis dideteksi & diganti ulang. |
| 14b | **Offline Bundle Export (`docker save`), Sidecar `.sha256` Check, `docker load` pada Host Bersih, & Offline `make up`** | E2E | **NOT RUN** | Uji unit resep fail-closed sidecar `.sha256` lulus (`exit 1` saat `.sha256` hilang), namun eksekusi `docker save` / `docker load` / `make up` memerlukan host Docker nyata. |

---

## 2. Status Lockfile JAR (`P2`)
- File `docker/spark-airflow/jars.expected.sha256` dalam arsip ini mempertahankan 8 entri `UNVERIFIED_OFFLINE_SANDBOX` karena sandbox audit terisolasi jaringan (`NO_EGRESS`).
- Tidak ada digest karangan yang dimasukkan ke dalam arsip. Pengguna wajib menjalankan `make lock-jars` satu kali pada host online tepercaya sebelum menjalankan `make prepare-offline` dan `make build`.
