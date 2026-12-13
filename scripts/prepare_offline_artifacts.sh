#!/usr/bin/env bash
set -Eeuo pipefail

JARS_DIR="${JARS_DIR:-docker/spark-airflow/jars}"
MANIFEST="${MANIFEST:-docker/spark-airflow/jars.manifest}"
EXPECTED_LOCK="${EXPECTED_LOCK:-docker/spark-airflow/jars.expected.sha256}"
PGP_PIN_FILE="${PGP_PIN_FILE:-docker/spark-airflow/pgp_pinned_fingerprints.txt}"
PGP_KEYS_DIR="${PGP_KEYS_DIR:-docker/spark-airflow/pgp-keys}"
REQUIRE_PGP_PINNED="${REQUIRE_PGP_PINNED:-0}"
SCRIPT_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib"
# shellcheck source=lib/gpg_verify.sh
source "${SCRIPT_LIB_DIR}/gpg_verify.sh"
BUILD_CHECKSUM_FILE="${JARS_DIR}/jars.sha256"
LOCK_MODE=0

if [[ "${1:-}" == "--lock" ]]; then
  LOCK_MODE=1
elif [[ -n "${1:-}" ]]; then
  echo "[ERROR] Argumen tidak dikenal: $1. Gunakan tanpa argumen atau '--lock'." >&2
  exit 1
fi

mkdir -p "${JARS_DIR}"

cleanup_temp() {
  gpg_verify_cleanup 2>/dev/null || true   # ITER12: hapus GNUPGHOME sementara juga saat INT/TERM
  rm -f "${JARS_DIR}"/*.part.* "${JARS_DIR}"/*.sha1.* "${JARS_DIR}"/*.asc.* ${EXPECTED_LOCK}.tmp.* 2>/dev/null || true
}
trap cleanup_temp EXIT

get_expected_sha256() {
  local fname="$1"
  awk -v f="${fname}" '!/^#/ && NF==2 && $2==f {print $1}' "${EXPECTED_LOCK}"
}

LAST_SHA1_STATUS="NOT_RUN"
LAST_PGP_STATUS="NOT_RUN"

verify_upstream_artifact() {
  local filename="$1"
  local url="$2"
  local tmp_jar="$3"
  local tmp_sha1="${JARS_DIR}/${filename}.sha1.$$"
  local tmp_asc="${JARS_DIR}/${filename}.asc.$$"

  LAST_SHA1_STATUS="FAIL"
  LAST_PGP_STATUS="SKIPPED"
  GPG_KEYID=""; GPG_SIGNER_FPR=""; GPG_SIGNING_FPR=""; GPG_CLASS=""; GPG_DETAIL=""

  # 1. Wajib cocok dengan .sha1 upstream Maven Central
  if ! curl -fsSL --retry 2 --connect-timeout 10 -o "${tmp_sha1}" "${url}.sha1"; then
    echo "[ERROR] [sha1=FAIL] Gagal mengunduh file verifikasi ${url}.sha1 dari Maven Central." >&2
    exit 1
  fi
  local upstream_sha1 actual_sha1
  upstream_sha1=$(awk '{print $1}' "${tmp_sha1}" | tr -d '[:space:]' | tr '[:upper:]' '[:lower:]')
  actual_sha1=$(sha1sum "${tmp_jar}" | awk '{print $1}' | tr '[:upper:]' '[:lower:]')
  if [[ -z "${upstream_sha1}" || "${upstream_sha1}" != "${actual_sha1}" ]]; then
    echo "[ERROR] [sha1=FAIL] SHA-1 ${filename} tidak cocok dengan Maven Central (${upstream_sha1} != ${actual_sha1})!" >&2
    exit 1
  fi
  LAST_SHA1_STATUS="PASS"
  echo "  [TRUST] ${filename}: sha1=PASS (${actual_sha1})"

  # 2. Periksa signature PGP (.asc) upstream Maven Central
  if curl -fsSL --retry 2 --connect-timeout 10 -o "${tmp_asc}" "${url}.asc"; then
    if ! grep -q "BEGIN PGP SIGNATURE" "${tmp_asc}"; then
      echo "[ERROR] [pgp=FAIL] File ${url}.asc bukan blok PGP signature yang valid." >&2
      exit 1
    fi
    if command -v gpg >/dev/null 2>&1; then
      # ISSUE-P1-01: klasifikasi via gpg --status-file (bukan grep teks bebas)
      local gpg_crc=0
      run_gpg_verify "${tmp_asc}" "${tmp_jar}" "${filename}" "${PGP_PIN_FILE}" "${PGP_KEYS_DIR}" || gpg_crc=$?
      LAST_PGP_STATUS="${GPG_CLASS}"
      if [[ "${gpg_crc}" -ne 0 ]]; then
        echo "[ERROR] [pgp=${GPG_CLASS}] ${filename}: ${GPG_DETAIL}" >&2
        exit 1
      fi
      case "${GPG_CLASS}" in
        PASS_PINNED)
          echo "  [TRUST] ${filename}: pgp=PASS_PINNED (${GPG_DETAIL})" ;;
        GOODSIG_UNPINNED)
          echo "  [TRUST] ${filename}: pgp=GOODSIG_UNPINNED — ${GPG_DETAIL}" ;;
        SKIPPED_NO_PUBKEY)
          echo "  [TRUST] ${filename}: pgp=SKIPPED_NO_PUBKEY — ${GPG_DETAIL}" ;;
      esac
    else
      LAST_PGP_STATUS="SKIPPED_NO_GPG"
      echo "  [TRUST] ${filename}: pgp=SKIPPED_NO_GPG (binary gpg tidak tersedia di host; human review wajib)"
    fi
  else
    LAST_PGP_STATUS="SKIPPED_NO_ASC"
    echo "  [TRUST] ${filename}: pgp=SKIPPED (file .asc tidak tersedia di upstream)"
  fi

  rm -f "${tmp_sha1}" "${tmp_asc}"
}

declare -a LOCK_ENTRIES=()
declare -a AUDIT_LINES=()
ALL_PGP_VERIFIED=1

download_and_verify_jar() {
  local filename="$1"
  local url="$2"
  local expected_sha="$3"
  local target_path="${JARS_DIR}/${filename}"
  local tmp_jar="${JARS_DIR}/${filename}.part.$$"

  if [[ "${LOCK_MODE}" -eq 0 ]] && ! [[ "${expected_sha}" =~ ^[0-9a-f]{64}$ ]]; then
    echo "[ERROR] Lockfile ${EXPECTED_LOCK} belum memiliki digest SHA-256 valid untuk '${filename}' (${expected_sha})." >&2
    echo "        Jalankan 'make lock-jars' pada mesin online tepercaya terlebih dahulu." >&2
    exit 1
  fi

  echo "[DOWNLOAD] ${filename} ke file sementara..."
  curl -fL --retry 3 --connect-timeout 15 -o "${tmp_jar}" "${url}"

  verify_upstream_artifact "${filename}" "${url}" "${tmp_jar}"

  local actual_sha256
  actual_sha256=$(sha256sum "${tmp_jar}" | awk '{print $1}' | tr '[:upper:]' '[:lower:]')

  if [[ "${LOCK_MODE}" -eq 1 ]]; then
    if [[ "${LAST_PGP_STATUS}" != "PASS_PINNED" ]]; then
      ALL_PGP_VERIFIED=0
      if [[ "${REQUIRE_PGP_PINNED}" == "1" ]]; then
        echo "[ERROR] REQUIRE_PGP_PINNED=1 tetapi ${filename} berstatus pgp=${LAST_PGP_STATUS}." >&2
        exit 1
      fi
    fi
    LOCK_ENTRIES+=("${actual_sha256}  ${filename}")
    AUDIT_LINES+=("# AUDIT: ${filename} | sha1=${LAST_SHA1_STATUS} | pgp=${LAST_PGP_STATUS} | pgp_keyid=${GPG_KEYID:-n/a} | pgp_primary_fpr=${GPG_SIGNER_FPR:-n/a} | pgp_signing_fpr=${GPG_SIGNING_FPR:-n/a} | sha256=${actual_sha256}")
    echo "  [LOCKED] ${filename} -> ${actual_sha256}"
  else
    if [[ "${actual_sha256}" != "${expected_sha}" ]]; then
      echo "[ERROR] SHA-256 ${filename} tidak cocok dengan ${EXPECTED_LOCK}!" >&2
      echo "        Expected: ${expected_sha}" >&2
      echo "        Actual  : ${actual_sha256}" >&2
      exit 1
    fi
    echo "  [OK] Cocok dengan lockfile SHA-256."
  fi

  mv -f "${tmp_jar}" "${target_path}"
}

echo "=== [1/3] Memvalidasi & mengunduh JAR Spark/Hadoop/Kafka/PostgreSQL ==="
expected_count=0
while IFS='|' read -r filename url; do
  [[ -z "${filename}" || "${filename}" =~ ^# ]] && continue
  expected_count=$((expected_count + 1))
  expected_sha=$(get_expected_sha256 "${filename}")
  if [[ -z "${expected_sha}" ]]; then
    echo "[ERROR] Entri '${filename}' tidak ditemukan di ${EXPECTED_LOCK}." >&2
    exit 1
  fi

  target_path="${JARS_DIR}/${filename}"
  if [[ -f "${target_path}" && "${LOCK_MODE}" -eq 0 ]]; then
    if [[ "${expected_sha}" =~ ^[0-9a-f]{64}$ ]]; then
      actual_existing=$(sha256sum "${target_path}" | awk '{print $1}' | tr '[:upper:]' '[:lower:]')
      if [[ "${actual_existing}" == "${expected_sha}" ]]; then
        echo "[VERIFIED] ${filename} sudah ada dan cocok dengan lockfile SHA-256."
        continue
      else
        echo "[WARN] File lokal ${filename} korup/tidak cocok dengan lockfile; mengunduh ulang..."
        rm -f "${target_path}"
      fi
    else
      echo "[ERROR] File lokal ${filename} ada tetapi ${EXPECTED_LOCK} belum dikunci." >&2
      exit 1
    fi
  fi

  download_and_verify_jar "${filename}" "${url}" "${expected_sha}"
done < "${MANIFEST}"

if [[ "${LOCK_MODE}" -eq 1 ]]; then
  tmp_lock="${EXPECTED_LOCK}.tmp.$$"
  lock_ts=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
  if [[ "${ALL_PGP_VERIFIED}" -eq 1 ]]; then
    trust_label="PGP_PINNED_AND_SHA1_VERIFIED"
  else
    trust_label="SHA1_HTTPS_BOOTSTRAPPED_REQUIRES_HUMAN_REVIEW"
  fi
  {
    echo "# Lockfile SHA-256 JAR Spark/Hadoop/Kafka/PostgreSQL"
    echo "# Generated UTC : ${lock_ts}"
    echo "# Trust Level   : ${trust_label}"
    for aline in "${AUDIT_LINES[@]}"; do
      echo "${aline}"
    done
    for lentry in "${LOCK_ENTRIES[@]}"; do
      echo "${lentry}"
    done
  } > "${tmp_lock}"
  mv -f "${tmp_lock}" "${EXPECTED_LOCK}"
  echo "=== [LOCK SUMMARY] Lockfile diperbarui dengan status kepercayaan: ${trust_label} ==="
fi

echo "=== [2/3] Menyusun & memverifikasi jars.sha256 untuk Docker build context ==="
if grep -Ev '^(#|$)' "${EXPECTED_LOCK}" | grep -qvE '^[0-9a-f]{64}  [^[:space:]]+\.jar$'; then
  echo "[ERROR] Terdapat entri non-64-hex atau placeholder pada ${EXPECTED_LOCK}." >&2
  exit 1
fi

lock_lines=$(grep -Ev '^(#|$)' "${EXPECTED_LOCK}" | wc -l | tr -d '[:space:]')
if [[ "${lock_lines}" -ne "${expected_count}" ]]; then
  echo "[ERROR] Jumlah entri lockfile (${lock_lines}) tidak sama dengan manifest (${expected_count})." >&2
  exit 1
fi

grep -Ev '^(#|$)' "${EXPECTED_LOCK}" > "${BUILD_CHECKSUM_FILE}"
(
  cd "${JARS_DIR}"
  sha256sum -c jars.sha256
)

echo "=== [3/3] Selesai. ${expected_count} JAR tervalidasi & siap untuk 'make build' ==="
