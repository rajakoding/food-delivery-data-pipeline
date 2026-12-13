#!/usr/bin/env bash
# Unit test ISSUE-P1-05 memakai stub `docker` & `mc` (TANPA Docker/MinIO nyata, TANPA volume).
# Stub mensimulasikan state password MinIO ("A"/"B") pada file; skrip verifikasi asli dari
# tests/lib/smoke_minio_rotation.sh dieksekusi lewat `sh -c` dengan `mc` palsu.
# Ini membuktikan LOGIKA urutan flag/trap/exit-code, BUKAN perilaku MinIO atau compose nyata.
set -Eeuo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
W=$(mktemp -d); trap 'rm -rf "${W}"' EXIT
mkdir -p "${W}/bin"

source "${ROOT}/tests/lib/minio_stubs.sh"; install_minio_stubs "${W}/bin"   # stub bersama (ITER13: tests/lib/minio_stubs.sh)
export STUB_BIN="${W}/bin" STUB_STATE="${W}/state" STUB_LOG="${W}/calls.log" STUB_ORIG_PWD="PwdA_ORIGINAL_s3cret"
export MINIO_BATCH_READER_USER=batch_reader MINIO_BATCH_READER_PASSWORD="PwdA_ORIGINAL_s3cret" MINIO_ROOT_PASSWORD="RootPwd_s3cret" \
       POSTGRES_USER=pg POSTGRES_PASSWORD="PgPwd_s3cret" DWH_DB_NAME=dwh RUN_TAG="T1"
export ROT_EXPECT_B="RotatedPhase2_T1_Secret!"

fails=0
# Menjalankan skenario di subshell bash baru: source lib + trap + set -Eeuo pipefail + <body>
scenario() { # name; body in $2; echo A state initial
  echo A > "${STUB_STATE}"; : > "${STUB_LOG}"; rm -f "${STUB_LOG}.restore"
  set +e
  PATH="${W}/bin:${PATH}" bash -c "
    set -Eeuo pipefail
    source '${ROOT}/tests/lib/smoke_minio_rotation.sh'
    trap cleanup_test_artifacts EXIT
    $2
  " > "${W}/out" 2> "${W}/err"
  SC_RC=$?
  set -e
  SC_RESTORES=$([[ -f "${STUB_LOG}.restore" ]] && wc -l < "${STUB_LOG}.restore" || echo 0)
  SC_STATE=$(cat "${STUB_STATE}")
}
check() { if eval "$2"; then echo "  [ok] $1"; else echo "  [FAIL] $1"; fails=$((fails+1)); fi; }
no_secrets() { ! grep -qE 'PwdA_ORIGINAL_s3cret|RootPwd_s3cret|PgPwd_s3cret|RotatedPhase2_T1_Secret' "${W}/out" "${W}/err" "${STUB_LOG}"; }
no_destructive() { ! grep -qE 'down|volume|prune|rm -v|system' "${STUB_LOG}" || ! grep -E 'down|volume|prune|system' "${STUB_LOG}" | grep -vq 'exec airflow rm -f'; }

echo "== S1 jalur sukses: A->B->A, flag kembali 0, trap tidak memulihkan ulang =="
scenario s1 'minio_rotation_phase; [[ "${MINIO_ROTATED}" -eq 0 ]]'
check "exit 0" '[[ ${SC_RC} -eq 0 ]]'
check "state akhir A" '[[ "${SC_STATE}" == A ]]'
check "restorasi minio-init hanya 1x (di fase, bukan trap)" '[[ ${SC_RESTORES} -eq 1 ]]'
check "tanpa secret di output/log" no_secrets
check "tanpa down/volume/prune" '! grep -qE "compose down|volume |prune|system " "${STUB_LOG}"'

echo "== S2 gagal setelah rotasi, sebelum restorasi (exit asli 42): trap memulihkan & exit 42 dipertahankan =="
scenario s2 'MINIO_ROTATED=1; MINIO_BATCH_READER_PASSWORD="RotatedPhase2_T1_Secret!" docker compose run --rm --no-deps --pull never minio-init; exit 42'
check "exit asli 42 dipertahankan" '[[ ${SC_RC} -eq 42 ]]'
check "trap memulihkan: state A" '[[ "${SC_STATE}" == A ]]'
check "trap menjalankan restorasi 1x" '[[ ${SC_RESTORES} -eq 1 ]]'
check "pesan pemulihan sukses di stderr" 'grep -q "dipulihkan & terverifikasi" "${W}/err"'
check "tanpa secret" no_secrets
check "tanpa down/volume/prune" '! grep -qE "compose down|volume |prune|system " "${STUB_LOG}"'

echo "== S3 restorasi gagal (rc stub 23) di dalam fase: exit 23 dipertahankan, diagnostik tanpa credential, state tetap B =="
echo A > "${STUB_STATE}"; : > "${STUB_LOG}"; rm -f "${STUB_LOG}.restore"; set +e
STUB_FAIL_RESTORE=1 STUB_FAIL_RC=23 PATH="${W}/bin:${PATH}" bash -c "
  set -Eeuo pipefail; source '${ROOT}/tests/lib/smoke_minio_rotation.sh'; trap cleanup_test_artifacts EXIT; minio_rotation_phase" >"${W}/out" 2>"${W}/err"
SC_RC=$?; set -e; SC_RESTORES=$([[ -f "${STUB_LOG}.restore" ]] && wc -l < "${STUB_LOG}.restore" || echo 0); SC_STATE=$(cat "${STUB_STATE}")
check "exit code kegagalan asli (23) tidak tertimpa" '[[ ${SC_RC} -eq 23 ]]'
check "trap mencoba memulihkan lagi (flag masih 1) -> total 2 percobaan" '[[ ${SC_RESTORES} -eq 2 ]]'
check "diagnostik CRITICAL + langkah manual tercetak" 'grep -q "CRITICAL" "${W}/err" && grep -q "ACTION REQUIRED" "${W}/err" && grep -q "JANGAN menghapus volume" "${W}/err"'
check "output mc ter-redact; tidak ada password" 'no_secrets && grep -q "REDACTED" "${W}/err"'
check "state tetap B (kegagalan tidak disembunyikan)" '[[ "${SC_STATE}" == B ]]'
check "tanpa down/volume/prune" '! grep -qE "compose down|volume |prune|system " "${STUB_LOG}"'

echo "== S4 tes 'lolos' (exit 0) tetapi flag masih 1 dan restorasi trap gagal: exit tidak boleh 0 =="
echo A > "${STUB_STATE}"; : > "${STUB_LOG}"; rm -f "${STUB_LOG}.restore"; set +e
STUB_FAIL_RESTORE=1 PATH="${W}/bin:${PATH}" bash -c "
  set -Eeuo pipefail; source '${ROOT}/tests/lib/smoke_minio_rotation.sh'; trap cleanup_test_artifacts EXIT; MINIO_ROTATED=1; true" >"${W}/out" 2>"${W}/err"
SC_RC=$?; set -e
check "exit 70 (CLEANUP_RESTORE_EXIT), bukan 0" '[[ ${SC_RC} -eq 70 ]]'
check "tanpa secret" no_secrets

echo "== S5 password lama tetap diterima setelah rotasi (verifikasi B-diterima/A-ditolak gagal): trap memulihkan =="
echo A > "${STUB_STATE}"; : > "${STUB_LOG}"; rm -f "${STUB_LOG}.restore"; set +e
STUB_ACCEPT_ALL=1 PATH="${W}/bin:${PATH}" bash -c "
  set -Eeuo pipefail; source '${ROOT}/tests/lib/smoke_minio_rotation.sh'; trap cleanup_test_artifacts EXIT; minio_rotation_phase" >"${W}/out" 2>"${W}/err"
SC_RC=$?; set -e; SC_RESTORES=$([[ -f "${STUB_LOG}.restore" ]] && wc -l < "${STUB_LOG}.restore" || echo 0); SC_STATE=$(cat "${STUB_STATE}")
check "exit non-zero (kegagalan terdeteksi)" '[[ ${SC_RC} -ne 0 ]]'
check "state A setelah trap" '[[ "${SC_STATE}" == A ]]'
check "pesan [FAIL] password lama tampil" 'grep -q "seharusnya ditolak\|masih diterima" "${W}/err"'

echo "== S6 urutan flag: restorasi OK tetapi B masih diterima pasca-restorasi => flag TETAP 1, trap mencoba lagi =="
echo A > "${STUB_STATE}"; : > "${STUB_LOG}"; rm -f "${STUB_LOG}.restore"; set +e
STUB_STALE_ACCEPTS=1 PATH="${W}/bin:${PATH}" bash -c "
  set -Eeuo pipefail; source '${ROOT}/tests/lib/smoke_minio_rotation.sh'; trap cleanup_test_artifacts EXIT; minio_rotation_phase" >"${W}/out" 2>"${W}/err"
SC_RC=$?; set -e; SC_RESTORES=$(wc -l < "${STUB_LOG}.restore" 2>/dev/null || echo 0)
check "fase gagal (exit non-zero)" '[[ ${SC_RC} -ne 0 ]]'
check "trap menjalankan restorasi tambahan (total 2) => MINIO_ROTATED tidak di-reset prematur" '[[ ${SC_RESTORES} -eq 2 ]]'
check "diagnostik CRITICAL verifikasi pasca-pemulihan gagal" 'grep -q "verifikasi pasca-pemulihan GAGAL" "${W}/err"'
check "tanpa secret" no_secrets

echo "== S7 trap tanpa rotasi (flag 0): tidak menjalankan restorasi, exit asli dipertahankan =="
scenario s7 'exit 9'
check "exit 9" '[[ ${SC_RC} -eq 9 ]]'
check "tidak ada restorasi" '[[ ${SC_RESTORES} -eq 0 ]]'

echo "== S8 [ITER12 regresi P1-05-A] minio-init SUKSES tetapi verifikasi pemulihan GAGAL (exit 23): fungsi HARUS non-zero (=23), flag tetap 1 =="
echo A > "${STUB_STATE}"; : > "${STUB_LOG}"; rm -f "${STUB_LOG}.restore"; set +e
STUB_VERIFY_RC=23 PATH="${W}/bin:${PATH}" bash -c "
  set -Eeuo pipefail; source '${ROOT}/tests/lib/smoke_minio_rotation.sh'
  MINIO_ROTATED=1; ROTATED_TEMP_PWD='RotatedPhase2_T1_Secret!'
  frc=0; restore_minio_credentials_in_trap || frc=\$?
  echo \"FUNC_RC=\${frc} FLAG=\${MINIO_ROTATED}\"" >"${W}/out" 2>"${W}/err"
SC_RC=$?; set -e
check "skrip uji selesai" '[[ ${SC_RC} -eq 0 ]]'
check "minio-init (restorasi) sungguh sukses: state A" '[[ "$(cat "${STUB_STATE}")" == A ]]'
check "fungsi mengembalikan exit code ASLI verifikasi (23), bukan 0" 'grep -q "FUNC_RC=23 " "${W}/out"'
check "flag MINIO_ROTATED tetap 1" 'grep -q "FLAG=1" "${W}/out"'
check "pesan CRITICAL menyebut exit=23 (bukan exit=0)" 'grep -q "verifikasi pasca-pemulihan GAGAL (exit=23)" "${W}/err" && ! grep -q "(exit=0)" "${W}/err"'
check "tanpa secret" no_secrets

echo "== S9 [ITER12] trap penuh: tes 'lolos' (exit 0) + minio-init sukses + verifikasi gagal => exit 70, ACTION REQUIRED, bukan 0 =="
echo A > "${STUB_STATE}"; : > "${STUB_LOG}"; rm -f "${STUB_LOG}.restore"; set +e
STUB_VERIFY_RC=23 PATH="${W}/bin:${PATH}" bash -c "
  set -Eeuo pipefail; source '${ROOT}/tests/lib/smoke_minio_rotation.sh'; trap cleanup_test_artifacts EXIT
  ROTATED_TEMP_PWD='RotatedPhase2_T1_Secret!'; MINIO_ROTATED=1; true" >"${W}/out" 2>"${W}/err"
SC_RC=$?; set -e
check "exit 70, TIDAK 0" '[[ ${SC_RC} -eq 70 ]]'
check "ACTION REQUIRED + larangan hapus volume dicetak" 'grep -q "ACTION REQUIRED" "${W}/err" && grep -q "JANGAN menghapus volume" "${W}/err"'
check "TIDAK mencetak pesan sukses pemulihan" '! grep -q "dipulihkan & terverifikasi" "${W}/err"'
check "tanpa secret" no_secrets
check "tanpa down/volume/prune" '! grep -qE "compose down|volume |prune|system " "${STUB_LOG}"'

echo "== S10 [ITER12] exit asli 42 + minio-init sukses + verifikasi gagal => exit 42 dipertahankan, ACTION REQUIRED =="
echo A > "${STUB_STATE}"; : > "${STUB_LOG}"; rm -f "${STUB_LOG}.restore"; set +e
STUB_VERIFY_RC=23 PATH="${W}/bin:${PATH}" bash -c "
  set -Eeuo pipefail; source '${ROOT}/tests/lib/smoke_minio_rotation.sh'; trap cleanup_test_artifacts EXIT
  ROTATED_TEMP_PWD='RotatedPhase2_T1_Secret!'; MINIO_ROTATED=1; exit 42" >"${W}/out" 2>"${W}/err"
SC_RC=$?; set -e
check "exit asli 42 dipertahankan" '[[ ${SC_RC} -eq 42 ]]'
check "ACTION REQUIRED dicetak" 'grep -q "ACTION REQUIRED" "${W}/err"'
check "tanpa secret" no_secrets

if [[ "${fails}" -ne 0 ]]; then echo "=== ${fails} PEMERIKSAAN GAGAL ==="; exit 1; fi
echo "=== SELURUH SKENARIO ROTASI/TRAP (STUB) LULUS ==="
