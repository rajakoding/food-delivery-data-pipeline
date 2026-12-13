#!/usr/bin/env bash
# ISSUE-P1-05 — Rotasi kredensial MinIO (A -> B -> A) & cleanup trap yang jujur.
# Di-source oleh tests/phase2_smoke_test.sh dan tests/test_smoke_minio_rotation.sh.
# Prasyarat (diekspor pemanggil): RUN_TAG, MINIO_BATCH_READER_USER/PASSWORD (A), serta secret lain dari .env.
# Tidak pernah menghapus volume; tidak pernah mencetak password.

MINIO_ROTATED=0
ROTATED_TEMP_PWD=""
# ITER13: snapshot password A (asli) agar tetap ter-redact saat MINIO_BATCH_READER_PASSWORD di-override sementara
_MINIO_PWD_A="${MINIO_BATCH_READER_PASSWORD:-}"
_MINIO_SECRET_DIRS=()
_MINIO_LAST_SECRET_DIR=""
# Kode error mc/MinIO yang SAH membuktikan password ditolak (daftar dipisah koma). Default: hanya SignatureDoesNotMatch.
# Ubah hanya setelah menangkap error nyata dari mc terpin (lihat docs/PHASE2_ITER13_REMEDIATION.md).
MINIO_AUTH_REJECT_CODES="${MINIO_AUTH_REJECT_CODES:-SignatureDoesNotMatch}"
CLEANUP_RESTORE_EXIT=70   # exit code bila tes lolos tetapi pemulihan kredensial gagal di trap

# Mengganti nilai secret yang dikenal dengan [REDACTED] pada stdin.
redact_secrets() {
  local text v name
  text=$(cat)
  for name in MINIO_ROOT_PASSWORD MINIO_STREAM_WRITER_PASSWORD MINIO_BATCH_READER_PASSWORD \
              MINIO_QUARANTINE_WRITER_PASSWORD POSTGRES_PASSWORD ETL_WRITER_PASSWORD \
              API_READER_PASSWORD GRAFANA_READER_PASSWORD ROTATED_TEMP_PWD _MINIO_PWD_A; do
    v="${!name:-}"
    [[ -n "${v}" ]] && text="${text//"${v}"/[REDACTED]}"
  done
  printf '%s\n' "${text}"
}

minio_run() { docker compose run --rm --no-deps --pull never "$@"; }

# Seperti minio_run, tetapi output di-redact; exit code asli dipertahankan.
# Output sukses -> stdout; output kegagalan -> stderr.
minio_run_redacted() {
  local out rc=0
  out=$(minio_run "$@" 2>&1) || rc=$?
  if [[ "${rc}" -eq 0 ]]; then
    [[ -z "${out}" ]] || printf '%s\n' "${out}" | redact_secrets
  else
    printf '%s\n' "${out}" | redact_secrets >&2
  fi
  return "${rc}"
}

# ---------------- ITER13: verifikasi accept/reject dengan KLASIFIKASI error ----------------
# Password $1 harus DITERIMA dan password $2 harus DITOLAK untuk batch reader.
#  - "Ditolak" HANYA terbukti oleh error autentikasi tervalidasi (mc --json: status=error + Code di MINIO_AUTH_REJECT_CODES).
#    Error jaringan/DNS/timeout/TLS/endpoint/tak dikenal => GAGAL (bukan bukti penolakan).
#  - Password dikirim lewat BERKAS rahasia (dir 0700, berkas 0600) yang di-mount read-only; TIDAK ada nilai secret di argv.
MINIO_VERIFY_SCRIPT=$(cat <<'EOS'
set -u
U="${MINIO_BATCH_READER_USER}"
A=$(cat /run/verify_secrets/accept) || exit 21
R=$(cat /run/verify_secrets/reject) || exit 22
step() { _n="$1"; shift; _o=$("$@" 2>&1); _rc=$?
  if [ "$_rc" -eq 0 ]; then printf '@@STEP %s rc=0\n' "$_n"; else printf '@@STEP %s rc=%s\n%s\n' "$_n" "$_rc" "$_o"; fi; return "$_rc"; }
step accept_alias mc --json alias set v_accept http://minio:9000 "$U" "$A" || exit 31
step accept_ls mc --json ls v_accept/bronze/orders || exit 32
mc alias remove v_accept >/dev/null 2>&1
step reject_alias mc --json alias set v_reject http://minio:9000 "$U" "$R"; ra=$?
if [ "$ra" -eq 0 ]; then step reject_ls mc --json ls v_reject/bronze/orders; fi
mc alias remove v_reject >/dev/null 2>&1
printf '@@END\n'
exit 0
EOS
)

_mc_step_rc()   { printf '%s\n' "$1" | awk -v s="$2" '$1=="@@STEP" && $2==s {sub(/^rc=/,"",$3); print $3; exit}'; }
_mc_step_text() { printf '%s\n' "$1" | awk -v s="$2" 'f && /^@@/ {exit} f {print} $1=="@@STEP" && $2==s {f=1}'; }

# classify_reject_text <teks error dari langkah reject yang gagal>. Mengisi VERIFY_VERDICT/VERIFY_DETAIL.
# Return: 0 hanya untuk AUTH_REJECTED; 41 transport/endpoint; 42 tak dikenal/ambigu.
classify_reject_text() {
  local text="$1" low c pat
  local -a codes=()
  VERIFY_VERDICT=""; VERIFY_DETAIL=""
  low=$(printf '%s' "${text}" | tr '[:upper:]' '[:lower:]')
  if [[ -z "${low//[[:space:]]/}" ]]; then VERIFY_VERDICT=UNKNOWN_ERROR; VERIFY_DETAIL="langkah reject gagal tanpa output"; return 42; fi
  if   [[ "${low}" =~ (no\ such\ host|lookup\ [a-z0-9._-]+\ on|name\ or\ service\ not\ known|temporary\ failure\ in\ name\ resolution|server\ misbehaving|could\ not\ resolve) ]]; then
    VERIFY_VERDICT=DNS_ERROR; VERIFY_DETAIL="kegagalan resolusi DNS (bukan penolakan password)"; return 41
  elif [[ "${low}" =~ (connection\ refused|connection\ reset|connection\ closed|no\ route\ to\ host|network\ is\ unreachable|broken\ pipe|(^|[^a-z])eof([^a-z]|$)) ]]; then
    VERIFY_VERDICT=CONNECTION_ERROR; VERIFY_DETAIL="kegagalan koneksi ke endpoint (bukan penolakan password)"; return 41
  elif [[ "${low}" =~ (timeout|timed\ out|deadline\ exceeded) ]]; then
    VERIFY_VERDICT=TIMEOUT; VERIFY_DETAIL="timeout (bukan penolakan password)"; return 41
  elif [[ "${low}" =~ (x509|tls:|certificate) ]]; then
    VERIFY_VERDICT=TLS_ERROR; VERIFY_DETAIL="kegagalan TLS/sertifikat (bukan penolakan password)"; return 41
  elif [[ "${low}" =~ (serviceunavailable|service\ unavailable|internalerror|slowdown|bad\ gateway|nosuchbucket|invalid\ endpoint|unsupported\ protocol|http\ 5[0-9][0-9]|status\ code:\ 5[0-9][0-9]) ]]; then
    VERIFY_VERDICT=ENDPOINT_ERROR; VERIFY_DETAIL="error endpoint/server/bucket (bukan penolakan password)"; return 41
  fi
  if [[ "${text}" =~ \"status\"[[:space:]]*:[[:space:]]*\"error\" ]]; then
    IFS=',' read -r -a codes <<< "${MINIO_AUTH_REJECT_CODES}"
    for c in "${codes[@]}"; do
      [[ "${c}" =~ ^[A-Za-z]+$ ]] || continue
      pat="\"Code\"[[:space:]]*:[[:space:]]*\"${c}\""
      if [[ "${text}" =~ ${pat} ]]; then VERIFY_VERDICT=AUTH_REJECTED; VERIFY_DETAIL="password ditolak (Code=${c})"; return 0; fi
    done
  fi
  if [[ "${low}" =~ (accessdenied|access\ denied) ]]; then
    VERIFY_VERDICT=AUTHZ_AMBIGUOUS; VERIFY_DETAIL="AccessDenied ambigu (bisa otorisasi, bukan autentikasi); ditolak sebagai bukti"; return 42
  fi
  VERIFY_VERDICT=UNKNOWN_ERROR; VERIFY_DETAIL="error tidak dikenal; bukan bukti penolakan autentikasi yang tervalidasi"; return 42
}

# classify_verify_output <exit code container> <raw output container>. Return 0 hanya bila accept OK DAN reject = AUTH_REJECTED.
classify_verify_output() {
  local crc="$1" raw="$2" r1 r2 fstep
  VERIFY_VERDICT=""; VERIFY_DETAIL=""
  r1=$(_mc_step_rc "${raw}" accept_alias)
  if [[ -z "${r1}" ]]; then VERIFY_VERDICT=HARNESS_ERROR; VERIFY_DETAIL="skrip verifikasi tidak menghasilkan marker (container exit=${crc})"; return 43; fi
  if [[ "${r1}" != "0" ]]; then VERIFY_VERDICT=ACCEPT_SIDE_FAILED; VERIFY_DETAIL="password yang seharusnya DITERIMA gagal pada alias set (rc=${r1})"; return 44; fi
  r2=$(_mc_step_rc "${raw}" accept_ls)
  if [[ -z "${r2}" ]]; then VERIFY_VERDICT=HARNESS_ERROR; VERIFY_DETAIL="marker accept_ls hilang (container exit=${crc})"; return 43; fi
  if [[ "${r2}" != "0" ]]; then VERIFY_VERDICT=ACCEPT_SIDE_FAILED; VERIFY_DETAIL="password yang seharusnya DITERIMA gagal pada ls (rc=${r2})"; return 44; fi
  if [[ "${raw}" != *"@@END"* ]]; then VERIFY_VERDICT=HARNESS_ERROR; VERIFY_DETAIL="marker @@END hilang (output terpotong; container exit=${crc})"; return 43; fi
  r1=$(_mc_step_rc "${raw}" reject_alias)
  if [[ -z "${r1}" ]]; then VERIFY_VERDICT=HARNESS_ERROR; VERIFY_DETAIL="marker reject_alias hilang"; return 43; fi
  if [[ "${r1}" == "0" ]]; then
    r2=$(_mc_step_rc "${raw}" reject_ls)
    if [[ -z "${r2}" ]]; then VERIFY_VERDICT=HARNESS_ERROR; VERIFY_DETAIL="marker reject_ls hilang setelah reject_alias sukses"; return 43; fi
    if [[ "${r2}" == "0" ]]; then
      VERIFY_VERDICT=ACCEPTED_UNEXPECTEDLY; VERIFY_DETAIL="Password yang seharusnya ditolak ternyata masih diterima!"; return 1
    fi
    fstep=reject_ls
  else
    fstep=reject_alias
  fi
  classify_reject_text "$(_mc_step_text "${raw}" "${fstep}")"
}

_minio_make_secret_dir() {
  local d
  d=$(mktemp -d) || return 1
  chmod 700 "${d}"
  _MINIO_SECRET_DIRS+=("${d}")
  _MINIO_LAST_SECRET_DIR="${d}"
}

minio_secret_dir_cleanup() {
  local d
  for d in "${_MINIO_SECRET_DIRS[@]:-}"; do [[ -n "${d}" ]] && rm -rf "${d}"; done
  _MINIO_SECRET_DIRS=()
}

minio_verify_accept_reject() {
  local accept_pwd="$1" reject_pwd="$2" raw rc=0 vrc=0 dir
  _minio_make_secret_dir || { echo "[FAIL] gagal membuat direktori rahasia sementara" >&2; return 43; }
  dir="${_MINIO_LAST_SECRET_DIR}"
  ( umask 077; printf '%s' "${accept_pwd}" > "${dir}/accept"; printf '%s' "${reject_pwd}" > "${dir}/reject" )
  raw=$(minio_run --entrypoint /bin/sh -v "${dir}:/run/verify_secrets:ro" minio-init -c "${MINIO_VERIFY_SCRIPT}" 2>&1) || rc=$?
  minio_secret_dir_cleanup
  classify_verify_output "${rc}" "${raw}" || vrc=$?
  if [[ "${vrc}" -eq 0 ]]; then return 0; fi
  echo "[FAIL] Verifikasi password: ${VERIFY_VERDICT} — ${VERIFY_DETAIL}" >&2
  if [[ "${VERIFY_VERDICT}" != "ACCEPTED_UNEXPECTEDLY" ]]; then
    printf '%s\n' "${raw}" | tail -n 8 | redact_secrets | sed 's/^/[verify] /' >&2
  fi
  # pertahankan exit code asli container bila kegagalan harness/container (bukan keputusan klasifikasi)
  if [[ "${VERIFY_VERDICT}" == "HARNESS_ERROR" && "${rc}" -ne 0 ]]; then vrc="${rc}"; fi
  return "${vrc}"
}

# Alur rotasi lengkap. MINIO_ROTATED=1 diset SEBELUM rotasi dimulai (rotasi bisa gagal sebagian) dan
# baru kembali 0 setelah KEDUA verifikasi pasca-restorasi (A diterima & B ditolak) lulus.
minio_rotation_phase() {
  ROTATED_TEMP_PWD="RotatedPhase2_${RUN_TAG}_Secret!"
  MINIO_ROTATED=1
  # ITER13: password sementara lewat ENVIRONMENT proses (interpolasi compose: shell > .env), BUKAN argv `-e KEY=VALUE`
  MINIO_BATCH_READER_PASSWORD="${ROTATED_TEMP_PWD}" minio_run_redacted minio-init
  minio_verify_accept_reject "${ROTATED_TEMP_PWD}" "${MINIO_BATCH_READER_PASSWORD}"   # B diterima, A ditolak
  minio_run_redacted minio-init                                                        # restorasi A dari .env
  minio_verify_accept_reject "${MINIO_BATCH_READER_PASSWORD}" "${ROTATED_TEMP_PWD}"   # A diterima, B ditolak
  MINIO_ROTATED=0                                                                      # hanya setelah keduanya lulus
}

# Pemulihan di dalam trap. Return 0 HANYA bila restore + verifikasi A-diterima/B-ditolak lulus.
# ITER12 (P1-05-A): exit code asli ditangkap dengan `cmd || rc=$?` — JANGAN memakai `if ! cmd; then rc=$?`,
# karena di cabang `then` nilai $? adalah hasil negasi (0), bukan exit code asli (false success).
restore_minio_credentials_in_trap() {
  local out restore_rc=0 verify_out verify_rc=0
  out=$(minio_run minio-init 2>&1) || restore_rc=$?
  if [[ "${restore_rc}" -ne 0 ]]; then
    echo "[CLEANUP][CRITICAL] Pemulihan kredensial MinIO GAGAL (minio-init exit=${restore_rc})." >&2
    printf '%s\n' "${out}" | tail -n 15 | redact_secrets | sed 's/^/[CLEANUP][minio-init] /' >&2
    return "${restore_rc}"
  fi
  verify_out=$(minio_verify_accept_reject "${MINIO_BATCH_READER_PASSWORD}" "${ROTATED_TEMP_PWD}" 2>&1) || verify_rc=$?
  if [[ "${verify_rc}" -ne 0 ]]; then
    echo "[CLEANUP][CRITICAL] minio-init selesai tetapi verifikasi pasca-pemulihan GAGAL (exit=${verify_rc})." >&2
    printf '%s\n' "${verify_out}" | tail -n 15 | redact_secrets | sed 's/^/[CLEANUP][verify] /' >&2
    return "${verify_rc}"
  fi
  return 0
}

print_manual_recovery_steps() {
  cat >&2 <<'MSG'
[CLEANUP][ACTION REQUIRED] Kredensial MinIO pada volume persisten mungkin masih berisi password SEMENTARA.
  1) Pulihkan sesuai .env : docker compose run --rm --no-deps --pull never minio-init
  2) Verifikasi          : password asli dari .env diterima, password sementara ditolak
  3) JANGAN menghapus volume (jangan 'docker compose down -v', 'docker volume rm', maupun 'prune').
  4) Catat insiden pemulihan pada folder evidence sebelum mengulang smoke test.
MSG
}

cleanup_test_artifacts() {
  local orig_rc=$?
  trap - EXIT
  set +e
  local final_rc="${orig_rc}"
  minio_secret_dir_cleanup   # berkas rahasia verifikasi tidak boleh tertinggal (INT/TERM/exit)

  if [[ "${MINIO_ROTATED}" -eq 1 ]]; then
    echo "[CLEANUP] Rotasi MinIO belum dipulihkan (exit asli=${orig_rc}); memulihkan kredensial dari .env..." >&2
    if restore_minio_credentials_in_trap; then
      MINIO_ROTATED=0
      echo "[CLEANUP] Kredensial MinIO dipulihkan & terverifikasi (A diterima, B ditolak)." >&2
    else
      print_manual_recovery_steps
      if [[ "${orig_rc}" -eq 0 ]]; then final_rc="${CLEANUP_RESTORE_EXIT}"; fi   # jangan menutupi kegagalan; exit asli != 0 dipertahankan
    fi
  fi

  # Pembersihan best-effort lain: kegagalan dicatat (tanpa secret) tetapi tidak mengubah exit code
  docker start spark-streaming >/dev/null 2>&1 || echo "[CLEANUP][WARN] gagal menyalakan spark-streaming (abaikan bila tidak dihentikan)." >&2
  docker exec airflow rm -f "/opt/shared_alerts/manifests/manifest_phase2_probe_${RUN_TAG}.json" >/dev/null 2>&1 || echo "[CLEANUP][WARN] gagal menghapus manifest probe." >&2
  PGPASSWORD="${POSTGRES_PASSWORD:-}" docker exec -e PGPASSWORD postgres psql -v ON_ERROR_STOP=1 -U "${POSTGRES_USER:-}" -d "${DWH_DB_NAME:-}" \
    -c "DROP TABLE IF EXISTS gold._phase2_rbac_probe_${RUN_TAG};" >/dev/null 2>&1 || echo "[CLEANUP][WARN] gagal DROP tabel probe RBAC." >&2

  exit "${final_rc}"
}
