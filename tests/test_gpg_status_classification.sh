#!/usr/bin/env bash
# Unit test ISSUE-P1-01: klasifikasi gpg --status-file memakai gpg NYATA dengan kunci uji sementara.
# Tidak butuh jaringan/Docker. Kunci uji dibuat di GNUPGHOME sementara dan dibuang; BUKAN fingerprint penerbit nyata.
set -Eeuo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "${ROOT}/scripts/lib/gpg_verify.sh"
command -v gpg >/dev/null || { echo "[SKIP] gpg tidak tersedia"; exit 77; }

W=$(mktemp -d); trap 'rm -rf "${W}"' EXIT
export GNUPGHOME="${W}/signer"; mkdir -m 700 "${GNUPGHOME}"
gpg --batch --quiet --passphrase '' --quick-generate-key "Test Signer <t@example.invalid>" ed25519 sign never 2>/dev/null
FPR=$(gpg --batch --with-colons --list-keys | awk -F: '/^fpr/ {print $10; exit}')
printf 'artifact-bytes' > "${W}/a.jar"
gpg --batch --armor --detach-sign -o "${W}/a.jar.asc" "${W}/a.jar" 2>/dev/null
gpg --batch --armor --export -o "${W}/pub.asc" "${FPR}"
printf 'tampered' > "${W}/b.jar"
printf -- '-----BEGIN PGP SIGNATURE-----\n\nnot-a-real-sig\n-----END PGP SIGNATURE-----\n' > "${W}/malformed.asc"
printf 'plain text, no signature' > "${W}/nodata.asc"
unset GNUPGHOME
mkdir -p "${W}/keys" "${W}/nokeys"; cp "${W}/pub.asc" "${W}/keys/"
printf '%s  a.jar\n' "${FPR}" > "${W}/pin_ok.txt"
printf '%s  other.jar\n' "${FPR}" > "${W}/pin_wrongfile.txt"
printf '# kosong\n' > "${W}/pin_empty.txt"

fails=0
expect() { # name expected_class expected_rc asc jar pin keysdir
  local rc=0; run_gpg_verify "$4" "$5" "a.jar" "$6" "$7" || rc=$?
  if [[ "${GPG_CLASS}" == "$2" && "${rc}" == "$3" ]]; then echo "[PASS] $1 -> ${GPG_CLASS} (rc=${rc})"
  else echo "[FAIL] $1 -> got ${GPG_CLASS} rc=${rc}; want $2 rc=$3 | ${GPG_DETAIL}"; fails=$((fails+1)); fi
}
expect "valid + pinned"                PASS_PINNED        0 "${W}/a.jar.asc" "${W}/a.jar" "${W}/pin_ok.txt"        "${W}/keys"
expect "valid + pin kosong"            GOODSIG_UNPINNED   0 "${W}/a.jar.asc" "${W}/a.jar" "${W}/pin_empty.txt"     "${W}/keys"
expect "valid + pin file lain"         GOODSIG_UNPINNED   0 "${W}/a.jar.asc" "${W}/a.jar" "${W}/pin_wrongfile.txt" "${W}/keys"
expect "NO_PUBKEY (kunci tak ada)"     SKIPPED_NO_PUBKEY  0 "${W}/a.jar.asc" "${W}/a.jar" "${W}/pin_ok.txt"        "${W}/nokeys"
expect "BADSIG (artefak diubah)"       FAIL_BADSIG        1 "${W}/a.jar.asc" "${W}/b.jar" "${W}/pin_ok.txt"        "${W}/keys"
expect "NODATA (bukan signature)"      FAIL_NODATA        1 "${W}/nodata.asc" "${W}/a.jar" "${W}/pin_ok.txt"       "${W}/keys"
# gpg 2.x melaporkan armor sah-secara-bentuk-tetapi-isi-rusak sebagai NODATA/BADARMOR (tergantung versi): keduanya FATAL.
rc=0; run_gpg_verify "${W}/malformed.asc" "${W}/a.jar" a.jar "${W}/pin_ok.txt" "${W}/keys" || rc=$?
if [[ "${rc}" == 1 && ( "${GPG_CLASS}" == FAIL_MALFORMED || "${GPG_CLASS}" == FAIL_NODATA ) ]]; then
  echo "[PASS] malformed armored signature -> ${GPG_CLASS} (fatal; gpg $(gpg --version | head -1 | awk '{print $3}'))"
else echo "[FAIL] malformed armored signature -> ${GPG_CLASS} rc=${rc}"; fails=$((fails+1)); fi

# Sintetis: ERRSIG selain missing-key harus FATAL, bukan skip; status kosong fatal; NO_PUBKEY murni = skip
synth() { printf '%s\n' "$2" > "${W}/s.txt"; classify_gpg_status "${W}/s.txt" 2 a.jar "${W}/pin_empty.txt" && local rc=0 || local rc=$?
  if [[ "${GPG_CLASS}" == "$3" && "${rc}" == "$4" ]]; then echo "[PASS] $1 -> ${GPG_CLASS}"; else echo "[FAIL] $1 -> ${GPG_CLASS} rc=${rc}"; fails=$((fails+1)); fi; }
synth "ERRSIG algo tak didukung (reason 4)" $'[GNUPG:] NEWSIG\n[GNUPG:] ERRSIG AAAA 22 8 00 1700000000 4 -' FAIL_ERRSIG 1
synth "ERRSIG reason 9 tanpa NO_PUBKEY"     $'[GNUPG:] NEWSIG\n[GNUPG:] ERRSIG AAAA 22 8 00 1700000000 9 -' FAIL_ERRSIG 1
synth "ERRSIG 9 + NO_PUBKEY"                $'[GNUPG:] NEWSIG\n[GNUPG:] ERRSIG AAAA 22 8 00 1700000000 9 -\n[GNUPG:] NO_PUBKEY AAAA' SKIPPED_NO_PUBKEY 0
synth "NO_PUBKEY saja (tanpa ERRSIG)"       $'[GNUPG:] NO_PUBKEY AAAA' FAIL_UNCLASSIFIED 1
synth "EXPKEYSIG"                           $'[GNUPG:] EXPKEYSIG AAAA name' FAIL_EXPIRED_OR_REVOKED 1
synth "REVKEYSIG"                           $'[GNUPG:] REVKEYSIG AAAA name' FAIL_EXPIRED_OR_REVOKED 1
synth "GOODSIG tanpa VALIDSIG"              $'[GNUPG:] GOODSIG AAAA name' FAIL_UNCLASSIFIED 1
synth "BADARMOR"                            $'[GNUPG:] BADARMOR' FAIL_MALFORMED 1
synth "BADSIG mengalahkan NO_PUBKEY"        $'[GNUPG:] NO_PUBKEY AAAA\n[GNUPG:] BADSIG AAAA name' FAIL_BADSIG 1
: > "${W}/s.txt"; classify_gpg_status "${W}/s.txt" 2 a.jar "${W}/pin_empty.txt" && rc=0 || rc=$?
[[ "${GPG_CLASS}" == FAIL_UNCLASSIFIED && "${rc}" == 1 ]] && echo "[PASS] status kosong -> fatal" || { echo "[FAIL] status kosong"; fails=$((fails+1)); }

if [[ "${fails}" -ne 0 ]]; then echo "=== ${fails} KASUS GAGAL ==="; exit 1; fi
echo "=== SELURUH KASUS KLASIFIKASI GPG LULUS ==="
