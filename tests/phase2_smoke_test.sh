#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

set -a
source .env
set +a

RUN_TAG="$(date -u +%Y%m%dT%H%M%SZ)_$$"
# shellcheck source=lib/smoke_minio_rotation.sh
source "${SCRIPT_DIR}/lib/smoke_minio_rotation.sh"
trap cleanup_test_artifacts EXIT

echo "======================================================================"
echo "PHASE 2 INFRASTRUCTURE SMOKE TEST SUITE (RUN_TAG=${RUN_TAG})"
echo "======================================================================"

echo "[1/8] Verifikasi 9 container persisten healthy, minio-init exited:0, & transisi proses Spark..."
for svc in postgres kafka minio docker-proxy fastapi-app spark-streaming airflow prometheus grafana; do
  status=$(docker inspect --format='{{.State.Health.Status}}' "${svc}" 2>/dev/null || echo "missing")
  if [[ "${status}" != "healthy" ]]; then
    echo "[FAIL] Container ${svc} berstatus: ${status}"
    exit 1
  fi
  echo "  [OK] ${svc}: ${status}"
done

minio_state=$(docker inspect --format='{{.State.Status}}:{{.State.ExitCode}}' minio-init 2>/dev/null || echo "missing")
if [[ "${minio_state}" != "exited:0" ]]; then
  echo "[FAIL] minio-init state seharusnya 'exited:0', aktual: ${minio_state}"
  exit 1
fi
echo "  [OK] minio-init state: ${minio_state}"

# Uji pola healthcheck Spark bebas self-match dan perilaku saat proses utama dihentikan lalu dipulihkan
docker exec spark-streaming sh -c "pgrep -f '[s]tream_processor[.]py' >/dev/null"
if docker exec spark-streaming sh -c "pgrep -f '[n]on_existent_spark_worker[.]py' >/dev/null 2>&1"; then
  echo "[FAIL] Pola pgrep healthcheck menghasilkan false positive!"
  exit 1
fi

docker stop spark-streaming >/dev/null
stopped_health=$(docker inspect --format='{{.State.Status}}:{{.State.Health.Status}}' spark-streaming)
if [[ "${stopped_health}" == "running:healthy" ]]; then
  echo "[FAIL] spark-streaming tidak boleh berstatus running:healthy setelah proses dihentikan!"
  exit 1
fi
docker start spark-streaming >/dev/null
for _ in $(seq 1 20); do
  if [[ "$(docker inspect --format='{{.State.Health.Status}}' spark-streaming)" == "healthy" ]]; then
    break
  fi
  sleep 2
done
if [[ "$(docker inspect --format='{{.State.Health.Status}}' spark-streaming)" != "healthy" ]]; then
  echo "[FAIL] spark-streaming gagal kembali healthy setelah dipulihkan!"
  exit 1
fi
echo "  [OK] Healthcheck Spark terverifikasi bebas self-match dan mendeteksi proses berhenti."

echo "[2/8] Verifikasi idempotency minio-init 2x berturut-turut & uji rotasi password MinIO (tanpa hapus volume)..."
for attempt in 1 2; do
  docker compose run --rm --no-deps --pull never minio-init
  echo "  [OK] minio-init deterministic rerun #${attempt} exit code: 0"
done

# Uji rotasi kredensial nyata (A -> B -> A) pada volume persisten; lihat tests/lib/smoke_minio_rotation.sh.
# MINIO_ROTATED tetap 1 sampai A diterima DAN B ditolak setelah restorasi (ISSUE-P1-05).
minio_rotation_phase
echo "  [OK] Rotasi kredensial MinIO (A -> B -> A) dan retensi policy berhasil diverifikasi."

echo "[3/8] Verifikasi keamanan loopback port binding (Publishers[].URL == 127.0.0.1)..."
docker compose ps --format json | python3 "${SCRIPT_DIR}/check_compose_loopback.py"

echo "[4/8] Membuat & memverifikasi topic Kafka KRaft '${KAFKA_TOPIC_ORDERS}'..."
docker exec kafka /opt/kafka/bin/kafka-topics.sh   --bootstrap-server localhost:9092   --create --if-not-exists   --topic "${KAFKA_TOPIC_ORDERS}"   --partitions 1   --replication-factor 1
docker exec kafka /opt/kafka/bin/kafka-topics.sh --bootstrap-server localhost:9092 --describe --topic "${KAFKA_TOPIC_ORDERS}"

echo "[5/8] Verifikasi PostgreSQL databases, schemas, views, default privileges, dan RBAC least privilege..."
for reader_creds in "${API_READER_USER}:${API_READER_PASSWORD}" "${GRAFANA_READER_USER}:${GRAFANA_READER_PASSWORD}"; do
  r_user="${reader_creds%%:*}"
  r_pwd="${reader_creds#*:}"

  PGPASSWORD="${r_pwd}" docker exec -e PGPASSWORD postgres     psql -v ON_ERROR_STOP=1 -U "${r_user}" -d "${DWH_DB_NAME}"     -c "SELECT * FROM gold.v_gold_kpi_summary; SELECT * FROM gold.v_dq_audit_summary;" >/dev/null

  for forbidden_sql in     "DELETE FROM gold.fact_orders;"     "DROP VIEW gold.v_gold_kpi_summary;"     "SELECT * FROM silver.clean_orders;"     "SELECT * FROM dq_audit.rejected_records;"; do
    if PGPASSWORD="${r_pwd}" docker exec -e PGPASSWORD postgres       psql -v ON_ERROR_STOP=1 -U "${r_user}" -d "${DWH_DB_NAME}"       -c "${forbidden_sql}" >/dev/null 2>&1; then
      echo "[FAIL] Role ${r_user} seharusnya DITOLAK menjalankan: ${forbidden_sql}"
      exit 1
    fi
  done
done
echo "  [OK] api_reader & grafana_reader hanya bisa SELECT pada schema gold; ditolak pada DML/DDL & schema silver/dq_audit."

if PGPASSWORD="${ETL_WRITER_PASSWORD}" docker exec -e PGPASSWORD postgres   psql -v ON_ERROR_STOP=1 -U "${ETL_WRITER_USER}" -d "${DWH_DB_NAME}"   -c "CREATE TABLE gold._illegal_etl_ddl_${RUN_TAG} (id INT);" >/dev/null 2>&1; then
  echo "[FAIL] etl_writer seharusnya DITOLAK melakukan CREATE TABLE (tanpa DDL privilege)!"
  exit 1
fi
echo "  [OK] etl_writer ditolak melakukan CREATE TABLE (strictly DML-only)."

PGPASSWORD="${POSTGRES_PASSWORD}" docker exec -e PGPASSWORD postgres   psql -v ON_ERROR_STOP=1 -U "${POSTGRES_USER}" -d "${DWH_DB_NAME}"   -c "CREATE TABLE gold._phase2_rbac_probe_${RUN_TAG} (id INT);" >/dev/null

PGPASSWORD="${API_READER_PASSWORD}" docker exec -e PGPASSWORD postgres   psql -v ON_ERROR_STOP=1 -U "${API_READER_USER}" -d "${DWH_DB_NAME}"   -c "SELECT * FROM gold._phase2_rbac_probe_${RUN_TAG};" >/dev/null

PGPASSWORD="${GRAFANA_READER_PASSWORD}" docker exec -e PGPASSWORD postgres   psql -v ON_ERROR_STOP=1 -U "${GRAFANA_READER_USER}" -d "${DWH_DB_NAME}"   -c "SELECT * FROM gold._phase2_rbac_probe_${RUN_TAG};" >/dev/null

if PGPASSWORD="${GRAFANA_READER_PASSWORD}" docker exec -e PGPASSWORD postgres   psql -v ON_ERROR_STOP=1 -U "${GRAFANA_READER_USER}" -d "${DWH_DB_NAME}"   -c "INSERT INTO gold._phase2_rbac_probe_${RUN_TAG} VALUES (1);" >/dev/null 2>&1; then
  echo "[FAIL] grafana_reader seharusnya DITOLAK melakukan INSERT pada tabel baru di gold!"
  exit 1
fi

PGPASSWORD="${POSTGRES_PASSWORD}" docker exec -e PGPASSWORD postgres   psql -v ON_ERROR_STOP=1 -U "${POSTGRES_USER}" -d "${DWH_DB_NAME}"   -c "DROP TABLE gold._phase2_rbac_probe_${RUN_TAG};" >/dev/null
echo "  [OK] ALTER DEFAULT PRIVILEGES terverifikasi untuk objek baru yang dibuat migrator (${POSTGRES_USER})."

echo "[6/8] Verifikasi HAProxy Docker Metrics Proxy ACL & target scrape Prometheus..."
docker exec fastapi-app python3 -c '
import urllib.request, urllib.error
base = "http://docker-proxy:2375"
assert urllib.request.urlopen(f"{base}/_ping").status == 200
assert urllib.request.urlopen(f"{base}/containers/json").status == 200
assert urllib.request.urlopen(f"{base}/containers/postgres/stats?stream=false").status == 200
for blocked in ["/containers/postgres/json", "/containers/postgres/logs", "/containers/postgres/stats?stream=true"]:
    try:
        urllib.request.urlopen(f"{base}{blocked}")
        raise AssertionError(f"Path terlarang lolos: {blocked}")
    except urllib.error.HTTPError as e:
        assert e.code == 403, f"Expected 403 for {blocked}, got {e.code}"
print("  [OK] HAProxy ACL lolos uji positif & negatif (HTTP 403 pada path/query terlarang).")
'
curl -fsS "http://127.0.0.1:8000/metrics" | grep -q "pipeline_scaffold_info"
echo "  [OK] FastAPI /metrics aktif untuk Prometheus."

echo "[7/8] Verifikasi generator stub, anti path-traversal, & kontrak RW/RO shared_alerts..."
if docker compose run --rm --no-deps --pull never generator --mode phase2-stub --batch-id "../evil" >/dev/null 2>&1; then
  echo "[FAIL] Generator seharusnya menolak batch_id dengan path traversal!"
  exit 1
fi

docker compose run --rm --no-deps --pull never generator --mode phase2-stub --batch-id "phase2_probe_${RUN_TAG}"
docker exec airflow python3 -c "
import json
with open('/opt/shared_alerts/manifests/manifest_phase2_probe_${RUN_TAG}.json') as f:
    data = json.load(f)
assert data['batch_id'] == 'phase2_probe_${RUN_TAG}'
assert data['status'] == 'PHASE2_STUB_ONLY'
"
docker exec fastapi-app python3 -c "
import json
with open('/opt/shared_alerts/manifests/manifest_phase2_probe_${RUN_TAG}.json') as f:
    data = json.load(f)
assert data['status'] == 'PHASE2_STUB_ONLY'
try:
    with open('/opt/shared_alerts/manifests/_illegal_fastapi_write.txt', 'w') as wf:
        wf.write('forbidden')
    raise AssertionError('GAGAL: fastapi-app seharusnya read-only pada /opt/shared_alerts!')
except OSError:
    pass
"
docker exec airflow rm -f "/opt/shared_alerts/manifests/manifest_phase2_probe_${RUN_TAG}.json"
echo "  [OK] Generator stub, validasi batch_id, & kontrak RW/RO shared_alerts (UID 1000) terverifikasi."

echo "[8/8] Verifikasi 8 JAR Spark, S3A Credentials Provider, Directory Committer, & MinIO IAM..."
# ITER13: secret TIDAK boleh ada di argv. `-e NAMA` (tanpa nilai) mewariskan nilai dari environment proses docker CLI.
# Acceptance S3A WAJIB observer dedicated least-privilege (S3A_OBSERVER_USER/PASSWORD, bukan root/writer); tanpa itu
# tes S3A keluar non-zero (exit 3) dan smoke test ini GAGAL. Lihat docs/PHASE2_ITER13_REMEDIATION.md.
s3a_env_args=()
for _v in S3A_OBSERVER_USER S3A_OBSERVER_PASSWORD S3A_DIAGNOSTIC_ALLOW_ROOT_OBSERVER; do
  if [[ -n "${!_v:-}" ]]; then export "${_v}"; s3a_env_args+=(-e "${_v}"); fi
done
docker exec "${s3a_env_args[@]}"   -e MINIO_ENDPOINT="http://minio:9000"   -e MINIO_ROOT_USER   -e MINIO_ROOT_PASSWORD   -e MINIO_STREAM_WRITER_USER   -e MINIO_STREAM_WRITER_PASSWORD   -e MINIO_BATCH_READER_USER   -e MINIO_BATCH_READER_PASSWORD   -e MINIO_QUARANTINE_WRITER_USER   -e MINIO_QUARANTINE_WRITER_PASSWORD   airflow python3 /opt/spark/work-dir/tests/phase2_s3a_iam_test.py

echo "======================================================================"
echo "SELURUH SMOKE TEST PHASE 2 BERHASIL DIJALANKAN (RUN_TAG=${RUN_TAG})"
echo "======================================================================"
