#!/usr/bin/env bash
# Integrasi ISSUE-P1-01: alur --lock pada mirror file:// lokal dengan gpg nyata (tanpa jaringan, tanpa Docker).
set -Eeuo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"; cd "${ROOT}"
command -v gpg >/dev/null || { echo "[SKIP] gpg tidak tersedia"; exit 77; }
T=$(mktemp -d); trap 'rm -rf "${T}"' EXIT; mkdir -p "$T/repo" "$T/jars"
export GNUPGHOME="$T/gh"; mkdir -m700 "$GNUPGHOME"
gpg --batch -q --passphrase "" --quick-generate-key "T <t@example.invalid>" ed25519 sign never 2>/dev/null
FPR=$(gpg --batch --with-colons --list-keys | awk -F: '/^fpr/ {print $10; exit}')
gpg --batch --armor --export -o "$T/pub.asc" "$FPR"
echo data > "$T/repo/x.jar"; sha1sum "$T/repo/x.jar" | cut -d" " -f1 > "$T/repo/x.jar.sha1"
gpg --batch --armor --detach-sign -o "$T/repo/x.jar.asc" "$T/repo/x.jar" 2>/dev/null
unset GNUPGHOME
echo "x.jar|file://$T/repo/x.jar" > "$T/m"
run() { JARS_DIR="$T/jars" MANIFEST="$T/m" EXPECTED_LOCK="$T/lock" PGP_PIN_FILE="$T/pin" PGP_KEYS_DIR="$T/keys" "${@}" ./scripts/prepare_offline_artifacts.sh --lock; }
reset() { echo "UNVERIFIED  x.jar" > "$T/lock"; rm -f "$T/jars"/*; }
f=0; ok() { echo "[PASS] $1"; }; bad() { echo "[FAIL] $1"; f=$((f+1)); }

reset; : > "$T/pin"; mkdir -p "$T/keys"
run env > "$T/o1" 2>&1 && grep -q "pgp=SKIPPED_NO_PUBKEY" "$T/o1" && grep -q "SHA1_HTTPS_BOOTSTRAPPED_REQUIRES_HUMAN_REVIEW" "$T/lock" && grep -q "pgp_keyid=" "$T/lock" && ok "NO_PUBKEY -> lock selesai, label REQUIRES_HUMAN_REVIEW, keyid dicatat" || bad "NO_PUBKEY flow"
reset; if run env REQUIRE_PGP_PINNED=1 > "$T/o2" 2>&1; then bad "REQUIRE_PGP_PINNED=1 harus gagal saat NO_PUBKEY"; else ok "REQUIRE_PGP_PINNED=1 gagal tertutup saat belum dipin"; fi
reset; cp "$T/pub.asc" "$T/keys/"; run env > "$T/o3" 2>&1 && grep -q "pgp=GOODSIG_UNPINNED" "$T/o3" && grep -q "REQUIRES_HUMAN_REVIEW" "$T/lock" && ok "kunci diimpor tetapi belum dipin -> GOODSIG_UNPINNED, tetap HUMAN_REVIEW" || bad "GOODSIG_UNPINNED flow"
reset; echo "$FPR  x.jar" > "$T/pin"; run env > "$T/o4" 2>&1 && grep -q "pgp=PASS_PINNED" "$T/o4" && grep -q "PGP_PINNED_AND_SHA1_VERIFIED" "$T/lock" && ok "kunci diimpor + dipin -> PASS_PINNED, label PGP_PINNED_AND_SHA1_VERIFIED" || bad "PASS_PINNED flow"
grep -q "pgp_primary_fpr=${FPR^^}" "$T/lock" && grep -q "pgp_signing_fpr=" "$T/lock" && ok "[ITER12] baris AUDIT mencatat primary & signing fingerprint terpisah" || bad "AUDIT primary/signing fpr"
reset; echo tamper > "$T/repo/x.jar"; sha1sum "$T/repo/x.jar" | cut -d" " -f1 > "$T/repo/x.jar.sha1"
if run env > "$T/o5" 2>&1; then bad "BADSIG harus fatal"; else grep -q "pgp=FAIL_BADSIG" "$T/o5" && ok "artefak diubah setelah ditandatangani -> FAIL_BADSIG fatal (exit non-zero)" || bad "BADSIG pesan"; fi
[[ "${f}" -eq 0 ]] && echo "=== ALUR PGP prepare_offline_artifacts.sh LULUS ===" || { echo "=== ${f} GAGAL ==="; exit 1; }
