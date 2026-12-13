#!/usr/bin/env bash
set -Eeuo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
KEY_DIR="$ROOT/docker/spark-airflow/pgp-keys"
TMP_GNUPG="$(mktemp -d /tmp/food-delivery-pgp.XXXXXX)"
trap 'rm -rf "$TMP_GNUPG"' EXIT
chmod 700 "$TMP_GNUPG"
mkdir -p "$KEY_DIR"

# key-id -> expected primary fingerprint -> output file
KEY_IDS=(6606986CF5A8447C 6CCECEFAC04AC304 86FDC7E2A11262CB D22CF846DBB162A0 AC107B386692DADD 307A96FBA0292109)
FPRS=(0A2D660358B6F6F8071FD16F6606986CF5A8447C 42EFF58EC9BDFD20FA7DF8B16CCECEFAC04AC304 2DB4F1EF0FA761ECC4EA935C86FDC7E2A11262CB 38237EE425050285077DB57AD22CF846DBB162A0 FEB9209F2F2F3F4664841E55AC107B386692DADD 3750777B9C4B7D233B9D0C40307A96FBA0292109)
FILES=(apache-spark-3.5.3-haejoon.asc apache-kafka-luke-chen.asc apache-commons-gary-gregory.asc apache-hadoop-steve-loughran.asc aws-sdk-tools.asc pgjdbc-dave-cramer.asc)

for i in "${!KEY_IDS[@]}"; do
  keyid="${KEY_IDS[$i]}"; expected="${FPRS[$i]}"; file="${FILES[$i]}"
  imported=0
  for server in hkps://keys.openpgp.org hkps://keyserver.ubuntu.com; do
    if gpg --homedir "$TMP_GNUPG" --batch --keyserver "$server" --recv-keys "$keyid"; then imported=1; break; fi
  done
  [[ "$imported" -eq 1 ]] || { echo "[ERROR] Tidak dapat mengambil public key $keyid" >&2; exit 1; }
  actual="$(gpg --homedir "$TMP_GNUPG" --batch --with-colons --fingerprint --list-keys "$keyid" | awk -F: '$1=="fpr" {print toupper($10); exit}')"
  [[ "$actual" == "$expected" ]] || { echo "[ERROR] Fingerprint mismatch untuk $keyid: $actual" >&2; exit 1; }
  tmp="$KEY_DIR/$file.tmp"
  gpg --homedir "$TMP_GNUPG" --batch --armor --export "$keyid" > "$tmp"
  grep -q 'BEGIN PGP PUBLIC KEY BLOCK' "$tmp"
  mv "$tmp" "$KEY_DIR/$file"
  echo "[OK] $file ($actual)"
done

echo "[OK] Semua 6 public keys diimpor dan cocok dengan full primary fingerprints."
