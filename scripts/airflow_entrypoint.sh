#!/usr/bin/env bash
set -Eeuo pipefail



export HOME="/home/airflow"
if ! python3 -c "import os, pwd; pwd.getpwuid(os.getuid())" >/dev/null 2>&1; then
  UID_NOW="$(id -u)"
  GID_NOW="$(id -g)"
  if [[ -w /etc/passwd ]] && ! grep -q "^[^:]*:[^:]*:${UID_NOW}:" /etc/passwd 2>/dev/null; then
    echo "airflow:x:${UID_NOW}:${GID_NOW}:Airflow User:/home/airflow:/bin/bash" >> /etc/passwd
  fi
fi

echo "=== [Airflow Startup] Menjalankan migrasi metadata database (airflow db migrate) ==="
airflow db migrate

echo "=== [Airflow Startup] Memastikan akun admin tersedia ==="
if ! USERS_JSON="$(airflow users list --output json)"; then
  echo "[ERROR] Gagal menjalankan 'airflow users list --output json'." >&2
  exit 1
fi

USER_EXISTS="$(
  USERS_JSON_PAYLOAD="${USERS_JSON}" TARGET_ADMIN_USER="${AIRFLOW_ADMIN_USER}" python3 -c '
import json
import os
import sys

raw = os.environ.get("USERS_JSON_PAYLOAD", "")
target = os.environ.get("TARGET_ADMIN_USER", "")
if not target:
    print("[ERROR] AIRFLOW_ADMIN_USER tidak boleh kosong.", file=sys.stderr)
    sys.exit(2)

try:
    users = json.loads(raw)
except json.JSONDecodeError as exc:
    print(f"[ERROR] Output JSON dari airflow users list tidak valid: {exc}", file=sys.stderr)
    sys.exit(2)

if not isinstance(users, list):
    print("[ERROR] Format output airflow users list bukan JSON array.", file=sys.stderr)
    sys.exit(2)

for entry in users:
    if not isinstance(entry, dict) or not isinstance(entry.get("username"), str):
        print("[ERROR] Entri user tidak memiliki field username string yang valid.", file=sys.stderr)
        sys.exit(2)
    if entry["username"] == target:
        print("true")
        sys.exit(0)

print("false")
'
)"

if [[ "${USER_EXISTS}" == "true" ]]; then
  echo "[INFO] Akun admin '${AIRFLOW_ADMIN_USER}' sudah terdaftar di metadata database."
elif [[ "${USER_EXISTS}" == "false" ]]; then
  echo "[CREATE] Membuat akun admin '${AIRFLOW_ADMIN_USER}'..."
  airflow users create     --username "${AIRFLOW_ADMIN_USER}"     --password "${AIRFLOW_ADMIN_PASSWORD}"     --firstname Admin     --lastname User     --role Admin     --email admin@local.test
else
  echo "[ERROR] Hasil pemeriksaan akun admin tidak terduga." >&2
  exit 1
fi

WEBSERVER_PID=""
SCHEDULER_PID=""
SHUTTING_DOWN=0

terminate_children() {
  for pid in "${WEBSERVER_PID}" "${SCHEDULER_PID}"; do
    if [[ -n "${pid}" ]] && kill -0 "${pid}" 2>/dev/null; then
      kill -TERM "${pid}" 2>/dev/null || true
    fi
  done
  for pid in "${WEBSERVER_PID}" "${SCHEDULER_PID}"; do
    if [[ -n "${pid}" ]]; then
      wait "${pid}" 2>/dev/null || true
    fi
  done
}

handle_shutdown_signal() {
  SHUTTING_DOWN=1
  echo "=== [Airflow Startup] Menerima sinyal terminasi, menghentikan webserver & scheduler ==="
  terminate_children
  exit 0
}
trap handle_shutdown_signal SIGTERM SIGINT

echo "=== [Airflow Startup] Menjalankan Airflow Webserver & Scheduler ==="
airflow webserver --port 8080 &
WEBSERVER_PID=$!

airflow scheduler &
SCHEDULER_PID=$!

if wait -n "${WEBSERVER_PID}" "${SCHEDULER_PID}"; then
  CHILD_EXIT=0
else
  CHILD_EXIT=$?
fi

if [[ "${SHUTTING_DOWN}" -eq 1 ]]; then
  exit 0
fi

echo "[ERROR] Salah satu proses Airflow berhenti tak terduga (child exit code: ${CHILD_EXIT}). Menghentikan proses pendamping..." >&2
terminate_children

if [[ "${CHILD_EXIT}" -eq 0 ]]; then
  exit 1
fi
exit "${CHILD_EXIT}"
