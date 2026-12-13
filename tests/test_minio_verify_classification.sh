#!/usr/bin/env bash
# ITER13 — regresi P1-01 (false-positive reject) & P1-03 (secret di argv) review Iterasi 12.
# Stub docker/mc (TANPA Docker/MinIO nyata). Bentuk JSON error mc pada stub = SINTETIS (belum diverifikasi vs mc terpin).
# Semua password di sini adalah canary uji; hanya JUMLAH kemunculan yang dilaporkan, tidak pernah nilainya.
set -Eeuo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
W=$(mktemp -d); trap 'rm -rf "${W}"' EXIT
export MINIO_BATCH_READER_USER=batch_reader MINIO_BATCH_READER_PASSWORD="PwdA_CANARY_s3cret" MINIO_ROOT_PASSWORD="RootPwd_CANARY" \
       POSTGRES_PASSWORD="PgPwd_CANARY" RUN_TAG=T1 ROT_EXPECT_B="RotatedPhase2_T1_Secret!" STUB_ORIG_PWD="PwdA_CANARY_s3cret" \
       STUB_BIN="${W}/bin" STUB_STATE="${W}/state" STUB_LOG="${W}/calls.log" TMPDIR="${W}/tmp"
mkdir -p "${TMPDIR}"
source "${ROOT}/tests/lib/minio_stubs.sh"; install_minio_stubs "${W}/bin"
source "${ROOT}/tests/lib/smoke_minio_rotation.sh"
export PATH="${W}/bin:${PATH}"
fails=0; ok() { echo "  [ok] $1"; }; bad() { echo "  [FAIL] $1"; fails=$((fails+1)); }
CANARIES='PwdA_CANARY_s3cret|RootPwd_CANARY|PgPwd_CANARY|RotatedPhase2_T1_Secret'

mc_text() { echo A > "${STUB_STATE}"; STUB_MC_REJECT_MODE="ls:$1" "${W}/bin/mc" --json ls v_reject/bronze/orders 2>&1 || true; }
mkraw() { # areaRc alsRc rjAliasRc rjLsRc rejectText [noend]
  local r; r="@@STEP accept_alias rc=$1"$'\n'
  [[ "$1" == 0 ]] || r+="${5}"$'\n'
  [[ "$1" == 0 ]] || { printf '%s' "${r}"; return; }
  r+="@@STEP accept_ls rc=$2"$'\n'; [[ "$2" == 0 ]] || { r+="${5}"$'\n'; printf '%s' "${r}"; return; }
  [[ "${6:-}" == noend ]] && { printf '%s' "${r}"; return; }
  r+="@@STEP reject_alias rc=$3"$'\n'; [[ "$3" == 0 ]] || r+="${5}"$'\n'
  if [[ "$3" == 0 ]]; then r+="@@STEP reject_ls rc=$4"$'\n'; [[ "$4" == 0 ]] || r+="${5}"$'\n'; fi
  r+="@@END"$'\n'; printf '%s' "${r}"
}
cv() { # name raw expected_verdict expected_rc
  local rc=0; classify_verify_output 0 "$2" || rc=$?
  if [[ "${VERIFY_VERDICT}" == "$3" && "${rc}" == "$4" ]]; then ok "$1 -> ${VERIFY_VERDICT} (rc=${rc})"; else bad "$1 -> ${VERIFY_VERDICT} rc=${rc}; want $3 rc=$4 | ${VERIFY_DETAIL}"; fi
}

if [[ -z "${MINIO_SIGNAL_ONLY:-}" ]]; then   # ITER15: MINIO_SIGNAL_ONLY=1 hanya menjalankan skenario sinyal (untuk uji berulang/race)
echo "== C1 klasifikasi: HANYA penolakan autentikasi tervalidasi yang PASS"
cv "auth (SignatureDoesNotMatch) pada ls"      "$(mkraw 0 0 0 1 "$(mc_text auth)")" AUTH_REJECTED 0
cv "auth pada alias set"                        "$(mkraw 0 0 1 0 "$(mc_text auth)")" AUTH_REJECTED 0
cv "InvalidAccessKeyId (di luar kode default)"  "$(mkraw 0 0 0 1 "$(mc_text invalidkey)")" UNKNOWN_ERROR 42
MINIO_AUTH_REJECT_CODES="SignatureDoesNotMatch,InvalidAccessKeyId" cv "InvalidAccessKeyId bila kode ditambahkan eksplisit" "$(mkraw 0 0 0 1 "$(mc_text invalidkey)")" AUTH_REJECTED 0
MINIO_AUTH_REJECT_CODES='Sig.*' cv "env kode berisi karakter regex diabaikan" "$(mkraw 0 0 0 1 "$(mc_text auth)")" UNKNOWN_ERROR 42
cv "connection refused"                         "$(mkraw 0 0 0 1 "$(mc_text conn_refused)")" CONNECTION_ERROR 41
cv "DNS (no such host)"                         "$(mkraw 0 0 1 0 "$(mc_text dns)")" DNS_ERROR 41
cv "timeout (deadline exceeded)"                "$(mkraw 0 0 0 1 "$(mc_text timeout)")" TIMEOUT 41
cv "TLS/x509"                                   "$(mkraw 0 0 0 1 "$(mc_text tls)")" TLS_ERROR 41
cv "endpoint ServiceUnavailable"                "$(mkraw 0 0 0 1 "$(mc_text endpoint)")" ENDPOINT_ERROR 41
cv "NoSuchBucket"                               "$(mkraw 0 0 0 1 "$(mc_text nosuchbucket)")" ENDPOINT_ERROR 41
cv "AccessDenied (ambigu otorisasi)"            "$(mkraw 0 0 0 1 "$(mc_text accessdenied)")" AUTHZ_AMBIGUOUS 42
cv "error tak dikenal"                          "$(mkraw 0 0 0 1 "$(mc_text unknown)")" UNKNOWN_ERROR 42
cv "kode auth + indikator timeout => transport menang" "$(mkraw 0 0 0 1 "$(mc_text mixed)")" TIMEOUT 41
cv "teks SignatureDoesNotMatch tanpa JSON error" "$(mkraw 0 0 0 1 "$(mc_text authnojson)")" UNKNOWN_ERROR 42
cv "reject gagal tanpa output sama sekali"      "$(mkraw 0 0 0 1 "")" UNKNOWN_ERROR 42
cv "server MENERIMA password salah (alias+ls rc=0)" "$(mkraw 0 0 0 0 "")" ACCEPTED_UNEXPECTEDLY 1
cv "sisi accept gagal (alias set)"              "$(mkraw 1 0 0 1 "$(mc_text auth)")" ACCEPT_SIDE_FAILED 44
cv "sisi accept gagal (ls)"                     "$(mkraw 0 1 0 1 "$(mc_text conn_refused)")" ACCEPT_SIDE_FAILED 44
cv "output terpotong (tanpa @@END)"             "$(mkraw 0 0 0 1 "$(mc_text auth)" noend)" HARNESS_ERROR 43
cv "output kosong total"                        "" HARNESS_ERROR 43
cv "reject_alias OK tetapi marker reject_ls hilang" $'@@STEP accept_alias rc=0\n@@STEP accept_ls rc=0\n@@STEP reject_alias rc=0\n@@END\n' HARNESS_ERROR 43

echo "== C2 end-to-end via stub docker+mc (minio_verify_accept_reject)"
e2e() { # name accept_pwd reject_pwd expect_rc expect_verdict_text [VAR=VAL...]
  local name="$1" ap="$2" rp="$3" erc="$4" evt="$5"; shift 5; local rc=0
  echo A > "${STUB_STATE}"; : > "${STUB_LOG}"
  env "$@" bash -c "source '${ROOT}/tests/lib/smoke_minio_rotation.sh'; ROTATED_TEMP_PWD='${ROT_EXPECT_B}'; minio_verify_accept_reject '${ap}' '${rp}'" >"${W}/o" 2>"${W}/e" || rc=$?
  local leak; leak=$( (cat "${W}/o" "${W}/e"; true) | grep -cE "${CANARIES}" || true )
  if [[ "${rc}" == "${erc}" && ( -z "${evt}" || "$(cat "${W}/e")" == *"${evt}"* ) && "${leak}" == 0 ]]; then ok "${name} (rc=${rc}, bocor=0)"
  else bad "${name}: rc=${rc} (want ${erc}) bocor=${leak} stderr[$(head -c 160 "${W}/e" | tr '\n' ' ')]"; fi
}
e2e "benar: A diterima, B ditolak (auth)"         "${MINIO_BATCH_READER_PASSWORD}" "${ROT_EXPECT_B}" 0 "" X=1
e2e "reject gagal di alias set dgn auth"          "${MINIO_BATCH_READER_PASSWORD}" "${ROT_EXPECT_B}" 0 "" STUB_MC_REJECT_MODE=auth
for k in conn_refused dns timeout tls endpoint unknown accessdenied empty mixed authnojson; do
  want=41; case $k in unknown|accessdenied|empty|authnojson) want=42;; esac
  e2e "reject ls: ${k} => GAGAL" "${MINIO_BATCH_READER_PASSWORD}" "${ROT_EXPECT_B}" "${want}" "Verifikasi password" STUB_MC_REJECT_MODE="ls:${k}"
done
for k in conn_refused dns timeout; do
  e2e "reject alias set: ${k} => GAGAL" "${MINIO_BATCH_READER_PASSWORD}" "${ROT_EXPECT_B}" 41 "Verifikasi password" STUB_MC_REJECT_MODE="${k}"
done
e2e "endpoint mati di sisi accept => GAGAL"      "${MINIO_BATCH_READER_PASSWORD}" "${ROT_EXPECT_B}" 44 "ACCEPT_SIDE_FAILED" STUB_MC_ACCEPT_MODE=conn_refused
e2e "password accept salah => GAGAL"             "${ROT_EXPECT_B}" "${MINIO_BATCH_READER_PASSWORD}" 44 "ACCEPT_SIDE_FAILED" X=1
e2e "server menerima password salah => GAGAL"    "${MINIO_BATCH_READER_PASSWORD}" "${ROT_EXPECT_B}" 1 "masih diterima" STUB_ACCEPT_ALL=1
e2e "kegagalan container (exit 23) dipertahankan" "${MINIO_BATCH_READER_PASSWORD}" "${ROT_EXPECT_B}" 23 "HARNESS_ERROR" STUB_VERIFY_RC=23

echo "== C3 [P1-03] password TIDAK ada di argv / daftar proses"
# a. pemindaian statis: tidak ada `-e/--env NAMA_PASSWORD=...` pada skrip uji/produksi (komentar diabaikan)
HITS=$(grep -rnE '(^|[[:space:]])(-e|--env)[[:space:]=]+["'"'"']?[A-Za-z_]*(PASSWORD|PWD|SECRET|TOKEN)[A-Za-z_]*=' "${ROOT}/scripts" "${ROOT}/tests" --include='*.sh' | grep -vE ':[0-9]+:[[:space:]]*#' | grep -v 'test_minio_verify_classification.sh' | wc -l || true)
[[ "${HITS}" == 0 ]] && ok "pemindaian statis: 0 pola '-e NAMA_PASSWORD=NILAI' di scripts/ & tests/" || bad "pemindaian statis menemukan ${HITS} pola -e SECRET=NILAI"
# b. argv mentah dari stub selama fase rotasi penuh
echo A > "${STUB_STATE}"; : > "${STUB_LOG}"; rm -f "${STUB_LOG}.env"; export STUB_ARGV_LOG="${W}/argv.log"; : > "${STUB_ARGV_LOG}"
bash -c "source '${ROOT}/tests/lib/smoke_minio_rotation.sh'; minio_rotation_phase" >"${W}/o" 2>"${W}/e" && rcp=0 || rcp=$?
n=$(grep -cE "${CANARIES}" "${STUB_ARGV_LOG}" || true); calls=$(wc -l < "${STUB_ARGV_LOG}")
[[ "${rcp}" == 0 ]] && ok "fase rotasi penuh selesai (rc=0)" || bad "fase rotasi rc=${rcp}"
[[ "${n}" == 0 && "${calls}" -ge 4 ]] && ok "argv mentah dari ${calls} panggilan docker: 0 kemunculan secret" || bad "argv mengandung secret: ${n} (panggilan=${calls})"
[[ "$(grep -c 'ENV_OVERRIDE=yes' "${STUB_LOG}.env" 2>/dev/null || echo 0)" == 1 ]] && ok "mekanisme jalan: override password sementara diterima stub lewat ENVIRONMENT proses (1x)" || bad "override via environment tidak terdeteksi"
grep -q 'verify_secrets:ro' "${STUB_ARGV_LOG}" && ok "verifikasi memakai mount berkas rahasia (hanya path di argv)" || bad "mount verify_secrets tidak ditemukan"
unset STUB_ARGV_LOG
# c. daftar proses nyata (ps) saat stub docker tertidur; + KONTROL POSITIF agar detektor terbukti bekerja
bash -c 'sleep 3' ctrl_proc "PwdA_CANARY_s3cret" & ctrl=$!; sleep 0.3
ctrl_hits=$(ps -eo args | grep -c "PwdA_CANARY_s3cret" || true); kill "${ctrl}" 2>/dev/null; wait "${ctrl}" 2>/dev/null || true
[[ "${ctrl_hits}" -ge 1 ]] && ok "kontrol positif: detektor ps melihat secret yang SENGAJA ditaruh di argv (${ctrl_hits}x)" || bad "detektor ps tidak bekerja (kontrol positif gagal)"
echo A > "${STUB_STATE}"; : > "${STUB_LOG}"
STUB_SLEEP=1 bash -c "source '${ROOT}/tests/lib/smoke_minio_rotation.sh'; minio_rotation_phase" >/dev/null 2>&1 & ph=$!
seen=0; for _ in $(seq 1 40); do c=$(ps -eo args | grep -E "${CANARIES}" | grep -vc grep || true); seen=$((seen+c)); kill -0 "${ph}" 2>/dev/null || break; sleep 0.1; done
wait "${ph}" 2>/dev/null || true
[[ "${seen}" == 0 ]] && ok "ps -eo args selama fase rotasi (stub tertidur): 0 kemunculan secret" || bad "secret terlihat di daftar proses: ${seen}"
# d. berkas rahasia: izin ketat & dibersihkan
rm -rf "${TMPDIR:?}"/*; echo A > "${STUB_STATE}"; rm -f "${STUB_LOG}.perms"
bash -c "source '${ROOT}/tests/lib/smoke_minio_rotation.sh'; ROTATED_TEMP_PWD='${ROT_EXPECT_B}'; minio_verify_accept_reject '${MINIO_BATCH_READER_PASSWORD}' '${ROT_EXPECT_B}'" >/dev/null 2>&1 || true
{ grep -q 'dir=700' "${STUB_LOG}.perms" && [[ "$(grep -c 'file=600' "${STUB_LOG}.perms")" == 2 ]]; } && ok "direktori rahasia 0700, 2 berkas 0600" || bad "izin berkas rahasia salah: $(tr '\n' ' ' < "${STUB_LOG}.perms")"
[[ -z "$(ls -A "${TMPDIR}")" ]] && ok "direktori rahasia dihapus setelah verifikasi" || bad "direktori rahasia tertinggal"
bash -c "source '${ROOT}/tests/lib/smoke_minio_rotation.sh'; trap cleanup_test_artifacts EXIT; _minio_make_secret_dir; echo x > \"\${_MINIO_LAST_SECRET_DIR}/accept\"; exit 5" >/dev/null 2>&1 && r=0 || r=$?
[[ "${r}" == 5 && -z "$(ls -A "${TMPDIR}")" ]] && ok "trap EXIT membersihkan dir rahasia tertinggal; exit asli 5 dipertahankan" || bad "trap tidak membersihkan (rc=${r})"
fi   # akhir bagian non-sinyal

# ===================== ITER15: skenario sinyal dengan BARIKADE KESIAPAN spesifik-tahap =====================
# Sinyal HANYA boleh dikirim setelah stub mencapai tahap verifikasi yang sengaja ditunda. Barikade = marker
# "${STUB_STATE}.slept", dibuat stub TEPAT sebelum `sleep` dan HANYA pada panggilan verifikasi pertama (--entrypoint).
# TMPDIR non-kosong (ITER14) TIDAK dipakai: ia sudah terpenuhi begitu `mktemp -d` berjalan, sebelum stub dipanggil.
SUP="${ROOT}/tests/lib/signal_supervisor.py"
STAGE_MARKER="${STUB_STATE}.slept"
SC_WHY=""; SC_OK=()

sup_eval() { # out sig -> 0 bila dihentikan OLEH sinyal setelah barikade; mengisi SC_WHY/SC_OK
  local out="$1" sig="$2" want st el
  want=$([[ ${sig} == INT ]] && echo 2 || echo 15)
  st=$(sed -nE 's/.* status=([^ ]+).*/\1/p' <<<"${out}"); el=$(sed -nE 's/.* elapsed_after_signal=([^ ]+).*/\1/p' <<<"${out}")
  if [[ "${out}" == *"ready=1"* && ( "${st}" == "sig:${want}" || "${st}" == "exit:$((128+want))" ) && "${out}" == *"timed_out=0"* \
        && "${out}" == *"group_clean=1"* ]] && awk -v e="${el:-99}" 'BEGIN{exit !(e<4)}'; then
    SC_OK+=("dihentikan OLEH sinyal (status=${st}, ${el}s < STUB_SLEEP_VERIFY=6s => bukan selesai normal), group bersih"); return 0
  fi
  SC_WHY="${out}"; return 1
}

prepare_signal_scenario() { # bersihkan sisa run lama; marker TIDAK boleh ada sebelum skenario dimulai
  rm -rf "${TMPDIR:?}"/*; rm -f "${STAGE_MARKER}"
  [[ ! -e "${STAGE_MARKER}" ]] || { SC_WHY="marker basi tidak dapat dihapus"; return 1; }
}

# run_signal_scenario <sig> <rotated 0|1> [nosleep]  -> 0 bila SEMUA asersi lulus; selain itu 1 dengan SC_WHY
run_signal_scenario() {
  local sig="$1" rotated="$2" mode="${3:-}" out child rt
  local -a envargs
  SC_WHY=""; SC_OK=()
  prepare_signal_scenario || return 1
  if [[ "${rotated}" == 1 ]]; then echo B > "${STUB_STATE}"; : > "${STUB_LOG}"; rm -f "${STUB_LOG}.restore"
    child="source '${ROOT}/tests/lib/smoke_minio_rotation.sh'; trap cleanup_test_artifacts EXIT; ROTATED_TEMP_PWD='${ROT_EXPECT_B}'; MINIO_ROTATED=1; minio_verify_accept_reject '${ROT_EXPECT_B}' '${MINIO_BATCH_READER_PASSWORD}'"
  else echo A > "${STUB_STATE}"
    child="source '${ROOT}/tests/lib/smoke_minio_rotation.sh'; trap cleanup_test_artifacts EXIT; ROTATED_TEMP_PWD='${ROT_EXPECT_B}'; minio_verify_accept_reject '${MINIO_BATCH_READER_PASSWORD}' '${ROT_EXPECT_B}'"
  fi
  # ITER16: mode nosleep HARUS hermetik: STUB_SLEEP_VERIFY di-UNSET eksplisit (`env -u`), sehingga stub tidak pernah mencapai tahap
  # tunda/marker walau pemanggil mengekspor STUB_SLEEP_VERIFY. Mode normal selalu menetapkan STUB_SLEEP_VERIFY=6.
  if [[ "${mode}" == nosleep ]]; then envargs=(-u STUB_SLEEP_VERIFY); rt=3; else envargs=(STUB_SLEEP_VERIFY=6); rt=15; fi
  out=$(env "${envargs[@]}" python3 "${SUP}" --signal "${sig}" --ready-file "${STAGE_MARKER}" --ready-timeout "${rt}" --timeout 20 -- bash -c "${child}" || true)
  sup_eval "${out}" "${sig}" || return 1
  [[ -e "${STAGE_MARKER}" ]] || { SC_WHY="marker tahap verifikasi tidak ada setelah skenario: sinyal tidak terbukti dikirim SETELAH tahap itu"; return 1; }
  SC_OK+=("sinyal dikirim hanya setelah marker tahap verifikasi muncul (ready=1 via ${STAGE_MARKER##*/})")
  if [[ "${rotated}" == 1 ]]; then
    [[ "$(cat "${STUB_STATE}")" == A && "$(wc -l < "${STUB_LOG}.restore" 2>/dev/null || echo 0)" == 1 ]] \
      && SC_OK+=("trap memulihkan kredensial (state A, restorasi 1x) tanpa mengubah exit asli") \
      || { SC_WHY="pemulihan oleh trap tidak sesuai (state=$(cat "${STUB_STATE}"), restorasi=$(wc -l < "${STUB_LOG}.restore" 2>/dev/null || echo 0))"; return 1; }
  else
    [[ -z "$(ls -A "${TMPDIR}")" ]] && SC_OK+=("direktori rahasia dihapus oleh trap EXIT") || { SC_WHY="direktori rahasia tertinggal"; return 1; }
  fi
  return 0
}

for rep in $(seq 1 "${SIGNAL_REPEAT:-1}"); do
  tag=""; [[ "${SIGNAL_REPEAT:-1}" -gt 1 ]] && tag=" [ulangan ${rep}]"
  for sig in TERM INT; do
    for rotated in 0 1; do
      label="SIG${sig} saat $([[ ${rotated} == 1 ]] && echo 'MINIO_ROTATED=1' || echo 'verifikasi')${tag}"
      if run_signal_scenario "${sig}" "${rotated}"; then for m in "${SC_OK[@]}"; do ok "${label}: ${m}"; done; else bad "${label}: ${SC_WHY}"; fi
    done
  done
done

echo "== C4 [ITER15] barikade kesiapan: marker basi, marker tak pernah muncul, penempatan marker, pemeriksaan statis"
# (1) marker BASI (berisi STALE) sebelum skenario: harus dihapus; skenario tetap lulus dan marker yang ada kini DIBUAT STUB (kosong)
echo STALE > "${STAGE_MARKER}"
if run_signal_scenario TERM 0 && [[ ! -s "${STAGE_MARKER}" ]]; then ok "marker basi dihapus sebelum skenario; marker akhir dibuat ulang oleh stub (kosong), bukan warisan run lama"
else bad "marker basi: ${SC_WHY:-marker akhir masih berisi isi lama (tidak dibuat ulang oleh stub)}"; fi
# (2) marker TIDAK pernah muncul (stub tidak mencapai tahap tunda): GAGAL JELAS (ready=0), berbatas, group bersih — bukan pass palsu;
#     dan marker TIDAK boleh dibuat oleh skenario ini
t0=$(date +%s)
if run_signal_scenario TERM 0 nosleep; then bad "marker tak pernah muncul tetapi skenario dinyatakan LULUS (pass palsu)"
elif [[ "${SC_WHY}" == *"ready=0"* && "${SC_WHY}" == *"group_clean=1"* && $(( $(date +%s)-t0 )) -lt 8 && ! -e "${STAGE_MARKER}" ]]; then ok "marker tak pernah muncul => GAGAL jelas (ready=0, group_clean=1, $(( $(date +%s)-t0 ))s < 8s), marker tahap TIDAK dibuat, tanpa sinyal dikirim"
else bad "kegagalan marker-hilang tidak jelas/berbatas atau marker dibuat: ${SC_WHY} marker_ada=$([[ -e ${STAGE_MARKER} ]] && echo ya || echo tidak)"; fi
# (2b) ITER16 — hermetik terhadap lingkungan pemanggil: walau STUB_SLEEP_VERIFY DIEKSPOR (nilai apa pun, termasuk 6), skenario nosleep
#      tetap tidak boleh mencapai tahap tunda: ready=0, group bersih, marker tidak dibuat.
for inherited in 6 1 99; do
  t0=$(date +%s)
  if STUB_SLEEP_VERIFY="${inherited}" run_signal_scenario INT 0 nosleep; then bad "lingkungan terwariskan STUB_SLEEP_VERIFY=${inherited}: skenario nosleep dinyatakan LULUS (pass palsu)"
  elif [[ "${SC_WHY}" == *"ready=0"* && "${SC_WHY}" == *"group_clean=1"* && $(( $(date +%s)-t0 )) -lt 8 && ! -e "${STAGE_MARKER}" ]]; then ok "STUB_SLEEP_VERIFY=${inherited} terwariskan: nosleep tetap GAGAL jelas (ready=0, group_clean=1, marker tidak dibuat) — hermetik"
  else bad "STUB_SLEEP_VERIFY=${inherited} terwariskan: perilaku nosleep tidak hermetik: ${SC_WHY} marker_ada=$([[ -e ${STAGE_MARKER} ]] && echo ya || echo tidak)"; fi
done
# (3) penempatan marker: TIDAK dibuat oleh panggilan non-verifikasi (rotasi/restorasi); dibuat segera pada verifikasi, sebelum sleep selesai
rm -f "${STAGE_MARKER}"; echo A > "${STUB_STATE}"
STUB_SLEEP_VERIFY=2 "${W}/bin/docker" compose run --rm --no-deps minio-init >/dev/null 2>&1
[[ ! -e "${STAGE_MARKER}" ]] && ok "marker TIDAK dibuat oleh panggilan non-verifikasi (minio-init) — bukan di tahap persiapan awal" || bad "marker dibuat terlalu awal oleh panggilan non-verifikasi"
mkdir -p "${W}/sd" && printf x > "${W}/sd/accept" && printf y > "${W}/sd/reject"
STUB_SLEEP_VERIFY=2 "${W}/bin/docker" compose run --rm --no-deps --entrypoint /bin/sh -v "${W}/sd:/run/verify_secrets:ro" minio-init -c 'exit 0' >/dev/null 2>&1 & vp=$!
seen=0; for _ in $(seq 1 15); do [[ -e "${STAGE_MARKER}" ]] && { seen=1; break; }; sleep 0.05; done
alive=0; kill -0 "${vp}" 2>/dev/null && alive=1
wait "${vp}" 2>/dev/null || true
[[ "${seen}" == 1 && "${alive}" == 1 ]] && ok "marker muncul pada panggilan verifikasi ketika stub MASIH tidur (dibuat tepat sebelum sleep)" || bad "penempatan marker salah (muncul=${seen}, stub masih tidur=${alive})"
rm -f "${STAGE_MARKER}"
# (4) pemeriksaan statis: skenario sinyal tidak boleh memakai kesiapan berbasis direktori (premature); marker dipakai tepat sekali
SELF="${BASH_SOURCE[0]}"; pd="--ready-""dir"; pf='--ready-file "${STAGE_MARKER}"'     #static-ready-check
nd=$(grep -v 'static-ready-check' "${SELF}" | grep -c -- "${pd}" || true); nm=$(grep -v 'static-ready-check' "${SELF}" | grep -cF -- "${pf}" || true)     #static-ready-check
[[ "${nd}" == 0 && "${nm}" == 1 ]] && ok "statis: 0 pemakaian kesiapan berbasis direktori; 1 pemakaian ready-file marker tahap (STAGE_MARKER)" || bad "statis: ready-dir=${nd} (harus 0), ready-file marker=${nm} (harus 1)"

if [[ "${fails}" -ne 0 ]]; then echo "=== ${fails} PEMERIKSAAN VERIFIKASI MINIO GAGAL ==="; exit 1; fi
echo "=== SELURUH REGRESI VERIFIKASI MINIO (KLASIFIKASI + ARGV) LULUS ==="
