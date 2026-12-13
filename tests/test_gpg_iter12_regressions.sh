#!/usr/bin/env bash
# Regresi ITER12 untuk temuan review V2: P1-01-A (exit code gpg), P1-01-B (multi-signature/NEWSIG),
# P1-01-C (unknown token), P1-01-D (errexit & cleanup sinyal), serta semantik pin primary vs subkey.
# gpg NYATA untuk multi-signature & subkey; fixture sintetis untuk kombinasi status yang tak bisa dibuat gpg.
# Fingerprint pada fixture sintetis adalah nilai buatan (bukan fingerprint penerbit mana pun).
set -Eeuo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "${ROOT}/scripts/lib/gpg_verify.sh"
command -v gpg >/dev/null || { echo "[SKIP] gpg tidak tersedia"; exit 77; }
W=$(mktemp -d); trap 'gpg_verify_cleanup; rm -rf "${W}"' EXIT
fails=0
ok()  { echo "[PASS] $1"; }
bad() { echo "[FAIL] $1"; fails=$((fails+1)); }
cls() { # classify synth: name status_file_content gpg_rc pinfile expected_class expected_rc
  printf '%s\n' "$2" > "${W}/s.txt"
  local rc=0; classify_gpg_status "${W}/s.txt" "$3" a.jar "$4" || rc=$?
  if [[ "${GPG_CLASS}" == "$5" && "${rc}" == "$6" ]]; then ok "$1 -> ${GPG_CLASS}"; else bad "$1 -> ${GPG_CLASS} rc=${rc}; want $5 rc=$6 | ${GPG_DETAIL}"; fi
}
# ---- fixture sintetis ----
PRI1=1111222233334444555566667777888899990000; SIG1=aaaabbbbccccddddeeeeffff0000111122223333
PRI2=2222333344445555666677778888999900001111; SIG2=bbbbccccddddeeeeffff00001111222233334444
KID1=${SIG1: -16}; KID2=${SIG2: -16}; KID1=${KID1^^}; KID2=${KID2^^}
good() { printf '[GNUPG:] NEWSIG\n[GNUPG:] KEY_CONSIDERED %s 0\n[GNUPG:] SIG_ID abc 2026-01-01 1\n[GNUPG:] GOODSIG %s Name <n@x.invalid>\n[GNUPG:] VALIDSIG %s 2026-01-01 1 0 4 0 22 8 00 %s\n[GNUPG:] TRUST_UNDEFINED 0 pgp\n' "$3" "$2" "${4^^}" "${5^^}"; }
G1="$(good x "${KID1}" "${PRI1}" "${SIG1}" "${PRI1}")"; G2="$(good x "${KID2}" "${PRI2}" "${SIG2}" "${PRI2}")"
printf '%s  a.jar\n' "${PRI1}" > "${W}/pin1"; printf '%s  a.jar\n%s  a.jar\n' "${PRI1}" "${PRI2}" > "${W}/pin12"; : > "${W}/pin0"
G1="$(printf '[GNUPG:] NEWSIG\n[GNUPG:] SIG_ID abc 2026-01-01 1\n[GNUPG:] GOODSIG %s N\n[GNUPG:] VALIDSIG %s 2026-01-01 1 0 4 0 22 8 00 %s\n' "${KID1}" "${SIG1^^}" "${PRI1}")"
G2="$(printf '[GNUPG:] NEWSIG\n[GNUPG:] SIG_ID def 2026-01-01 1\n[GNUPG:] GOODSIG %s N\n[GNUPG:] VALIDSIG %s 2026-01-01 1 0 4 0 22 8 00 %s\n' "${KID2}" "${SIG2^^}" "${PRI2}")"

echo "== R1 [P1-01-A] exit code gpg dipakai sebagai gerbang"
cls "valid+dipin, gpg rc=0"                           "${G1}" 0 "${W}/pin1" PASS_PINNED 0
cls "valid+dipin, gpg rc=2 (repro review V2)"         "${G1}" 2 "${W}/pin1" FAIL_GPG_EXIT 1
cls "valid+dipin, gpg rc=1"                           "${G1}" 1 "${W}/pin1" FAIL_GPG_EXIT 1
cls "valid+dipin, rc=0 tetapi ada token FAILURE"      "${G1}"$'\n[GNUPG:] FAILURE gpg-exit 33554433' 0 "${W}/pin1" FAIL_GPG_EXIT 1
cls "valid tanpa pin, gpg rc=2"                       "${G1}" 2 "${W}/pin0" FAIL_GPG_EXIT 1
NP=$'[GNUPG:] NEWSIG\n[GNUPG:] ERRSIG '"${KID1}"$' 22 10 00 1700000000 9 '"${SIG1^^}"$'\n[GNUPG:] NO_PUBKEY '"${KID1}"$'\n[GNUPG:] FAILURE gpg-exit 33554433'
cls "kunci hilang, rc=2 (kontrak gpg)"                "${NP}" 2 "${W}/pin1" SKIPPED_NO_PUBKEY 0
cls "kunci hilang tetapi gpg rc=0"                    "${NP}" 0 "${W}/pin1" FAIL_GPG_EXIT 1
cls "kunci hilang tetapi gpg rc=1"                    "${NP}" 1 "${W}/pin1" FAIL_GPG_EXIT 1
# wrapper-level: gpg palsu (PATH) menulis status valid tetapi keluar rc=2
mkdir -p "${W}/stubbin"; printf '%s\n' "${G1}" > "${W}/good_status.txt"
cat > "${W}/stubbin/gpg" <<STUB
#!/usr/bin/env bash
sf=""; while [[ \$# -gt 0 ]]; do [[ "\$1" == "--status-file" ]] && sf="\$2"; shift; done
cp "${W}/good_status.txt" "\${sf}"; exit "\${STUB_GPG_RC:-0}"
STUB
chmod +x "${W}/stubbin/gpg"; : > "${W}/a.jar"; : > "${W}/a.asc"
rc=0; PATH="${W}/stubbin:${PATH}" STUB_GPG_RC=2 run_gpg_verify "${W}/a.asc" "${W}/a.jar" a.jar "${W}/pin1" "" || rc=$?
[[ "${GPG_CLASS}" == FAIL_GPG_EXIT && "${rc}" == 1 ]] && ok "run_gpg_verify: gpg palsu status valid + exit 2 -> FAIL_GPG_EXIT" || bad "run_gpg_verify exit-gate (${GPG_CLASS} rc=${rc})"
rc=0; PATH="${W}/stubbin:${PATH}" STUB_GPG_RC=0 run_gpg_verify "${W}/a.asc" "${W}/a.jar" a.jar "${W}/pin1" "" || rc=$?
[[ "${GPG_CLASS}" == PASS_PINNED && "${rc}" == 0 ]] && ok "run_gpg_verify: gpg palsu status valid + exit 0 -> PASS_PINNED" || bad "run_gpg_verify exit 0 (${GPG_CLASS} rc=${rc})"

echo "== R3 [P1-01-B] korelasi per-NEWSIG (sintetis)"
cls "ERRSIG key A + NO_PUBKEY key B pada blok sama"   $'[GNUPG:] NEWSIG\n[GNUPG:] ERRSIG AAAAAAAAAAAAAAAA 22 10 00 1700000000 9 -\n[GNUPG:] NO_PUBKEY BBBBBBBBBBBBBBBB' 2 "${W}/pin1" FAIL_ERRSIG 1
cls "ERRSIG reason-4 + NO_PUBKEY key sama (bukan kunci-hilang murni)" $'[GNUPG:] NEWSIG\n[GNUPG:] ERRSIG AAAAAAAAAAAAAAAA 22 10 00 1700000000 4 -\n[GNUPG:] NO_PUBKEY AAAAAAAAAAAAAAAA' 2 "${W}/pin1" FAIL_ERRSIG 1
cls "ERRSIG di blok-1, NO_PUBKEY di blok-2 (lintas blok)" $'[GNUPG:] NEWSIG\n[GNUPG:] ERRSIG AAAAAAAAAAAAAAAA 22 10 00 1700000000 9 -\n[GNUPG:] NEWSIG\n[GNUPG:] NO_PUBKEY AAAAAAAAAAAAAAAA' 2 "${W}/pin1" FAIL_ERRSIG 1
cls "ERRSIG reason-4 di blok-2 setelah signature valid" "${G1}"$'\n[GNUPG:] NEWSIG\n[GNUPG:] ERRSIG CCCCCCCCCCCCCCCC 22 10 00 1700000000 4 -' 2 "${W}/pin1" FAIL_ERRSIG 1
cls "ERRSIG reason-4 di blok-1 sebelum signature valid"  $'[GNUPG:] NEWSIG\n[GNUPG:] ERRSIG CCCCCCCCCCCCCCCC 22 10 00 1700000000 4 -\n'"${G1}" 2 "${W}/pin1" FAIL_ERRSIG 1
cls "GOODSIG di blok-1, VALIDSIG di blok-2"           $'[GNUPG:] NEWSIG\n[GNUPG:] GOODSIG '"${KID1}"$' N\n[GNUPG:] NEWSIG\n[GNUPG:] VALIDSIG '"${SIG1^^}"$' 2026-01-01 1 0 4 0 22 8 00 '"${PRI1}" 0 "${W}/pin1" FAIL_UNCLASSIFIED 1
cls "key ID GOODSIG tidak cocok dengan VALIDSIG"      $'[GNUPG:] NEWSIG\n[GNUPG:] GOODSIG DEADBEEFDEADBEEF N\n[GNUPG:] VALIDSIG '"${SIG1^^}"$' 2026-01-01 1 0 4 0 22 8 00 '"${PRI1}" 0 "${W}/pin1" FAIL_UNCLASSIFIED 1
cls "VALIDSIG tanpa fingerprint primary (11 token)"   $'[GNUPG:] NEWSIG\n[GNUPG:] GOODSIG '"${KID1}"$' N\n[GNUPG:] VALIDSIG '"${SIG1^^}"$' 2026-01-01 1 0 4 0 22 8 00' 0 "${W}/pin1" FAIL_UNCLASSIFIED 1
cls "GOODSIG ganda dalam satu blok"                   "${G1}"$'\n[GNUPG:] GOODSIG '"${KID2}"$' N' 0 "${W}/pin1" FAIL_UNCLASSIFIED 1
cls "VALIDSIG ganda dalam satu blok"                  "${G1}"$'\n[GNUPG:] VALIDSIG '"${SIG2^^}"$' 2026-01-01 1 0 4 0 22 8 00 '"${PRI2}" 0 "${W}/pin12" FAIL_UNCLASSIFIED 1
cls "signature valid tanpa NEWSIG sama sekali"        "$(printf '%s\n' "${G1}" | grep -v NEWSIG)" 0 "${W}/pin1" FAIL_UNCLASSIFIED 1
cls "blok NEWSIG kosong"                              "${G1}"$'\n[GNUPG:] NEWSIG' 0 "${W}/pin1" FAIL_UNCLASSIFIED 1
cls "BADSIG di blok-2 setelah signature valid"        "${G1}"$'\n[GNUPG:] NEWSIG\n[GNUPG:] BADSIG BBBBBBBBBBBBBBBB N' 1 "${W}/pin1" FAIL_BADSIG 1

echo "== R3b [P1-01-B] kebijakan multi-signature: hasil TIDAK bergantung urutan (sintetis)"
for pair in "A:${G1}"$'\n'"${G2}" "B:${G2}"$'\n'"${G1}"; do o="${pair%%:*}"; st="${pair#*:}"
  cls "urutan ${o}: dua valid, dua dipin"             "${st}" 0 "${W}/pin12" PASS_PINNED 0
  cls "urutan ${o}: dua valid, hanya #1 dipin"        "${st}" 0 "${W}/pin1"  GOODSIG_UNPINNED 0
  cls "urutan ${o}: dua valid, tidak ada pin"         "${st}" 0 "${W}/pin0"  GOODSIG_UNPINNED 0
  cls "urutan ${o}: valid + kunci-hilang (gpg rc=2)"  "${st%%$'\n[GNUPG:] NEWSIG'*}"$'\n'"${NP//${KID1}/${KID2}}" 2 "${W}/pin12" FAIL_MULTISIG_PARTIAL 1
done
cls "kunci-hilang dulu lalu valid (urutan terbalik)"  "${NP//${KID1}/${KID2}}"$'\n'"${G1}" 2 "${W}/pin12" FAIL_MULTISIG_PARTIAL 1
cls "dua signature kunci-hilang"                      "${NP}"$'\n'"${NP//${KID1}/${KID2}}" 2 "${W}/pin1" SKIPPED_NO_PUBKEY 0
printf '%s\n' "${G1}"$'\n'"${G2}" > "${W}/s.txt"; classify_gpg_status "${W}/s.txt" 0 a.jar "${W}/pin12" || true; A_RES="${GPG_CLASS}|${GPG_KEYID}|${GPG_SIGNER_FPR}|${GPG_SIGNING_FPR}|${GPG_SIG_COUNT}"
printf '%s\n' "${G2}"$'\n'"${G1}" > "${W}/s.txt"; classify_gpg_status "${W}/s.txt" 0 a.jar "${W}/pin12" || true; B_RES="${GPG_CLASS}|${GPG_KEYID}|${GPG_SIGNER_FPR}|${GPG_SIGNING_FPR}|${GPG_SIG_COUNT}"
[[ "${A_RES}" == "${B_RES}" && "${GPG_SIG_COUNT}" == 2 ]] && ok "variabel audit (keyid/primary/signing/jumlah) identik untuk urutan A dan B" || bad "audit bergantung urutan: ${A_RES} vs ${B_RES}"

echo "== R4 [P1-01-C] token status tak dikenal => fatal walau ada signature valid"
cls "valid+dipin + FUTURE_TOKEN"                      "${G1}"$'\n[GNUPG:] FUTURE_TOKEN x y' 0 "${W}/pin1" FAIL_UNKNOWN_STATUS 1
cls "valid+dipin + token tak dikenal DI AWAL"         $'[GNUPG:] SURPRISE 1\n'"${G1}" 0 "${W}/pin1" FAIL_UNKNOWN_STATUS 1
cls "kunci-hilang + token tak dikenal"                "${NP}"$'\n[GNUPG:] FUTURE_TOKEN x' 2 "${W}/pin1" FAIL_UNKNOWN_STATUS 1
cls "baris non-status bercampur"                      "${G1}"$'\nrandom text line' 0 "${W}/pin1" FAIL_UNKNOWN_STATUS 1
cls "token error dikenal (ERROR)"                     "${G1}"$'\n[GNUPG:] ERROR verify.x 33554433' 0 "${W}/pin1" FAIL_GPG_STATUS_ERROR 1
cls "token informasional sah (TRUST_ULTIMATE,PLAINTEXT) tidak mengganggu" "${G1}"$'\n[GNUPG:] TRUST_ULTIMATE 0 pgp\n[GNUPG:] PLAINTEXT 62 1700000000 a.jar' 0 "${W}/pin1" PASS_PINNED 0

echo "== R5 gpg NYATA: multi-signature K1/K2 (urutan dibalik) & semantik pin primary vs signing-subkey"
mk() { export GNUPGHOME="${W}/$1"; mkdir -m700 "${GNUPGHOME}"; }
printf 'artifact' > "${W}/a.jar"
mk k1; gpg --batch -q --passphrase '' --quick-generate-key "K1 <k1@example.invalid>" ed25519 cert never 2>/dev/null
P1=$(gpg --batch --with-colons --list-keys | awk -F: '/^fpr/{print $10; exit}')
gpg --batch -q --passphrase '' --quick-add-key "${P1}" ed25519 sign never 2>/dev/null
S1=$(gpg --batch --with-colons --list-keys | awk -F: '/^fpr/{n++; if(n==2){print $10; exit}}')
gpg --batch --armor --detach-sign -o "${W}/k1.asc" "${W}/a.jar" 2>/dev/null; gpg --batch --armor --export -o "${W}/k1pub.asc" "${P1}"
mk k2; gpg --batch -q --passphrase '' --quick-generate-key "K2 <k2@example.invalid>" ed25519 sign never 2>/dev/null
P2=$(gpg --batch --with-colons --list-keys | awk -F: '/^fpr/{print $10; exit}')
gpg --batch --armor --detach-sign -o "${W}/k2.asc" "${W}/a.jar" 2>/dev/null; gpg --batch --armor --export -o "${W}/k2pub.asc" "${P2}"
unset GNUPGHOME
cat "${W}/k1.asc" "${W}/k2.asc" > "${W}/k1k2.asc"; cat "${W}/k2.asc" "${W}/k1.asc" > "${W}/k2k1.asc"
mkdir -p "${W}/kd_both" "${W}/kd_k1" "${W}/kd_none"; cp "${W}/k1pub.asc" "${W}/k2pub.asc" "${W}/kd_both/"; cp "${W}/k1pub.asc" "${W}/kd_k1/"
[[ "${P1}" != "${S1}" ]] && ok "fixture subkey: primary != signing-subkey" || bad "fixture subkey tidak berbeda"
real() { # name asc keysdir pinfile expected_class expected_rc
  local rc=0; run_gpg_verify "$2" "${W}/a.jar" a.jar "$4" "$3" || rc=$?
  if [[ "${GPG_CLASS}" == "$5" && "${rc}" == "$6" ]]; then ok "$1 -> ${GPG_CLASS}"; else bad "$1 -> ${GPG_CLASS} rc=${rc}; want $5 rc=$6 | ${GPG_DETAIL}"; fi
}
printf '%s  a.jar\n' "${P1}" > "${W}/rp_primary"; printf '%s  a.jar\n' "${S1}" > "${W}/rp_subkey"; printf '%s  a.jar\n' "${P2}" > "${W}/rp_k2only"
printf '%s  a.jar\n%s  a.jar\n' "${P1}" "${P2}" > "${W}/rp_both"
real "subkey: pin = PRIMARY"                       "${W}/k1.asc" "${W}/kd_k1" "${W}/rp_primary" PASS_PINNED 0
[[ "${GPG_SIGNER_FPR}" == "${P1^^}" && "${GPG_SIGNING_FPR}" == "${S1^^}" ]] && ok "audit: primary=${GPG_SIGNER_FPR:0:12}… signing-subkey=${GPG_SIGNING_FPR:0:12}… tercatat terpisah" || bad "audit primary/signing salah"
real "subkey: pin = SIGNING-SUBKEY (tidak dicocokkan)" "${W}/k1.asc" "${W}/kd_k1" "${W}/rp_subkey" GOODSIG_UNPINNED 0
real "subkey: pin = kunci lain"                    "${W}/k1.asc" "${W}/kd_k1" "${W}/rp_k2only" GOODSIG_UNPINNED 0
for o in k1k2 k2k1; do
  real "multisig ${o}: kedua kunci ada, kedua dipin"   "${W}/${o}.asc" "${W}/kd_both" "${W}/rp_both"   PASS_PINNED 0
  real "multisig ${o}: kedua kunci ada, hanya K1 dipin" "${W}/${o}.asc" "${W}/kd_both" "${W}/rp_primary" GOODSIG_UNPINNED 0
  real "multisig ${o}: hanya kunci K1 ada (K2 NO_PUBKEY)" "${W}/${o}.asc" "${W}/kd_k1"   "${W}/rp_both"   FAIL_MULTISIG_PARTIAL 1
  real "multisig ${o}: tidak ada kunci"               "${W}/${o}.asc" "${W}/kd_none" "${W}/rp_both"   SKIPPED_NO_PUBKEY 0
done
printf 'tampered' > "${W}/t.jar"
rc=0; run_gpg_verify "${W}/k1k2.asc" "${W}/t.jar" a.jar "${W}/rp_both" "${W}/kd_both" || rc=$?
[[ "${GPG_CLASS}" == FAIL_BADSIG && "${rc}" == 1 ]] && ok "multisig: artefak diubah -> FAIL_BADSIG" || bad "multisig BADSIG (${GPG_CLASS})"

echo "== R6 [P1-01-D] run_gpg_verify TIDAK mengubah errexit pemanggil"
for mode in off on; do
  flag=$(bash -c '
    [[ "'"${mode}"'" == on ]] && set -e || set +e
    source "'"${ROOT}"'/scripts/lib/gpg_verify.sh"
    run_gpg_verify "'"${W}"'/k1.asc" "'"${W}"'/a.jar" a.jar "'"${W}"'/rp_primary" "'"${W}"'/kd_k1" >/dev/null 2>&1 || true
    run_gpg_verify "'"${W}"'/k1.asc" "'"${W}"'/a.jar" a.jar "'"${W}"'/rp_primary" "'"${W}"'/kd_none" >/dev/null 2>&1 || true
    [[ $- == *e* ]] && echo ON || echo OFF')
  [[ "${flag}" == "${mode^^}" ]] && ok "errexit pemanggil tetap ${mode^^} setelah run_gpg_verify (sukses & NO_PUBKEY)" || bad "errexit pemanggil berubah: mode=${mode} hasil=${flag}"
done

echo "== R7 [P1-01-D] GNUPGHOME sementara dibersihkan saat sinyal (ITER14: signal supervisor; INT tidak lagi diwarisi sebagai ignored)"
cat > "${W}/stubbin/gpg" <<STUB
#!/usr/bin/env bash
[[ -d "\${GNUPGHOME}" ]] && echo "\${GNUPGHOME}" > "${W}/gh_path"; sleep 30
STUB
for sig in TERM INT; do
  rm -f "${W}/gh_path"; want=$([[ ${sig} == INT ]] && echo 2 || echo 15)
  out=$(PATH="${W}/stubbin:${PATH}" python3 "${ROOT}/tests/lib/signal_supervisor.py" --signal "${sig}" --ready-file "${W}/gh_path" --ready-timeout 10 --timeout 15 -- bash -c \
    'source "'"${ROOT}"'/scripts/lib/gpg_verify.sh"; trap gpg_verify_cleanup EXIT; run_gpg_verify "'"${W}"'/k1.asc" "'"${W}"'/a.jar" a.jar "'"${W}"'/rp_primary" ""' || true)
  ghp=$(cat "${W}/gh_path" 2>/dev/null || true)
  st=$(sed -nE 's/.* status=([^ ]+).*/\1/p' <<<"${out}"); el=$(sed -nE 's/.* elapsed_after_signal=([^ ]+).*/\1/p' <<<"${out}")
  if [[ -n "${ghp}" && ! -e "${ghp}" && "${out}" == *"ready=1"* && ( "${st}" == "sig:${want}" || "${st}" == "exit:$((128+want))" ) \
        && "${out}" == *"timed_out=0"* && "${out}" == *"group_clean=1"* ]] && awk -v e="${el:-99}" 'BEGIN{exit !(e<5)}'; then
    ok "SIG${sig}: GNUPGHOME ada saat gpg berjalan & terhapus oleh trap; dihentikan OLEH sinyal (status=${st}, ${el}s < sleep 30s)"
  else bad "SIG${sig}: ${out} gnupghome=${ghp:+ada}"; fi
done
gpg_verify_cleanup

if [[ "${fails}" -ne 0 ]]; then echo "=== ${fails} REGRESI GPG ITER12 GAGAL ==="; exit 1; fi
echo "=== SELURUH REGRESI GPG ITER12 LULUS ==="
