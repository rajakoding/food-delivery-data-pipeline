#!/bin/sh
set -eu

echo "=== [MinIO Init] Menghubungkan alias lokal ke http://minio:9000 ==="
mc alias set local http://minio:9000 "${MINIO_ROOT_USER}" "${MINIO_ROOT_PASSWORD}"

echo "=== [MinIO Init] Membuat bucket bronze & quarantine, mengaktifkan versioning quarantine, & aturan lifecycle multipart ==="
mc mb --ignore-existing local/bronze
mc mb --ignore-existing local/quarantine
mc version enable local/quarantine

# Konfigurasi S3 Lifecycle idempotent untuk membersihkan multipart upload tertinggal (orphan) akibat crash proses
mc ilm rule import local/bronze <<'EOF' || echo "[WARN] Lewati lifecycle local/bronze"
{
  "Rules": [
    {
      "ID": "AbortIncompleteMultipartOrdersBronze",
      "Status": "Enabled",
      "Filter": { "Prefix": "orders/" },
      "AbortIncompleteMultipartUpload": { "DaysAfterInitiation": 1 }
    }
  ]
}
EOF

mc ilm rule import local/quarantine <<'EOF' || echo "[WARN] Lewati lifecycle local/quarantine"
{
  "Rules": [
    {
      "ID": "AbortIncompleteMultipartOrdersQuarantine",
      "Status": "Enabled",
      "Filter": { "Prefix": "orders/" },
      "AbortIncompleteMultipartUpload": { "DaysAfterInitiation": 1 }
    }
  ]
}
EOF

upsert_policy() {
  policy_name="$1"
  policy_file="$2"
  if mc admin policy info local "${policy_name}" >/dev/null 2>&1; then
    echo "[INFO] Policy '${policy_name}' sudah ada, memperbarui definisi..."
  else
    echo "[CREATE] Membuat policy '${policy_name}'..."
  fi
  mc admin policy create local "${policy_name}" "${policy_file}"
  mc admin policy info local "${policy_name}" >/dev/null
}

reconcile_user_and_policy() {
  username="$1"
  password="$2"
  policy_name="$3"
  verify_bucket="$4"

  if mc admin user info local "${username}" >/dev/null 2>&1; then
    echo "[ROTATE/SYNC] User '${username}' sudah ada; menyelaraskan secret key dengan .env..."
  else
    echo "[CREATE] Menambahkan user '${username}'..."
  fi

  # Pada MinIO Server & mc 2024, 'mc admin user add' memperbarui secret key jika user sudah ada tanpa menghapus akun/policy
  mc admin user add local "${username}" "${password}"
  mc admin user enable local "${username}" >/dev/null

  # Cek asosiasi policy melalui 'mc admin policy entities' sebelum melakukan attach
  if mc admin policy entities local --policy "${policy_name}" 2>/dev/null | grep -Fq "${username}"; then
    echo "[INFO] Policy '${policy_name}' sudah terasosiasi dengan '${username}'."
  else
    attach_out=$(mc admin policy attach local "${policy_name}" --user "${username}" 2>&1) || {
      case "${attach_out}" in
        *"already attached"*|*"already in effect"*|*"no net effect"*)
          echo "[INFO] Policy '${policy_name}' sudah aktif pada '${username}'."
          ;;
        *)
          echo "[ERROR] Gagal memasang policy '${policy_name}' ke '${username}': ${attach_out}" >&2
          exit 1
          ;;
      esac
    }
  fi

  # Verifikasi akhir: user enabled, policy terasosiasi, dan autentikasi S3 dengan password terbaru berhasil
  user_status=$(mc admin user info local "${username}" | awk '/Status:/ {print $2}')
  if [ "${user_status}" != "enabled" ]; then
    echo "[ERROR] Status user '${username}' bukan enabled (${user_status})." >&2
    exit 1
  fi

  if ! mc admin policy entities local --policy "${policy_name}" | grep -Fq "${username}"; then
    echo "[ERROR] Verifikasi gagal: '${username}' tidak tercatat pada entitas '${policy_name}'." >&2
    exit 1
  fi

  verify_alias="verify_${username}"
  mc alias set "${verify_alias}" http://minio:9000 "${username}" "${password}" >/dev/null
  if ! mc ls "${verify_alias}/${verify_bucket}/orders" >/dev/null 2>&1; then
    mc alias remove "${verify_alias}" >/dev/null 2>&1 || true
    echo "[ERROR] Verifikasi autentikasi S3 gagal untuk '${username}' pada '${verify_bucket}/orders'." >&2
    exit 1
  fi
  mc alias remove "${verify_alias}" >/dev/null
  echo "[OK] User '${username}' aktif, terasosiasi dengan '${policy_name}', dan lulus uji autentikasi S3."
}

echo "=== [MinIO Init] Mendaftarkan 3 kebijakan IAM terpisah ==="
upsert_policy "spark_stream_writer_policy" "/policies/spark_stream_writer_policy.json"
upsert_policy "spark_batch_reader_policy" "/policies/spark_batch_reader_policy.json"
upsert_policy "spark_quarantine_writer_policy" "/policies/spark_quarantine_writer_policy.json"

echo "=== [MinIO Init] Membuat/merekonsiliasi 3 user IAM ==="
reconcile_user_and_policy "${MINIO_STREAM_WRITER_USER}" "${MINIO_STREAM_WRITER_PASSWORD}" "spark_stream_writer_policy" "bronze"
reconcile_user_and_policy "${MINIO_BATCH_READER_USER}" "${MINIO_BATCH_READER_PASSWORD}" "spark_batch_reader_policy" "bronze"
reconcile_user_and_policy "${MINIO_QUARANTINE_WRITER_USER}" "${MINIO_QUARANTINE_WRITER_PASSWORD}" "spark_quarantine_writer_policy" "quarantine"

echo "=== [MinIO Init] Konfigurasi bucket, versioning & lifecycle quarantine, IAM, dan rekonsiliasi kredensial selesai ==="
