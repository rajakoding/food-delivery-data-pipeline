#!/usr/bin/env bash
set -Eeuo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SRC_ROOT="${MINIO_SOURCE_ROOT:-$HOME/projects/minio-source-baseline}"
META_ROOT="${MINIO_METADATA_ROOT:-$HOME/projects/minio-build-metadata}"

SERVER_TAG="RELEASE.2024-10-02T17-50-41Z"
CLIENT_TAG="RELEASE.2024-10-02T08-27-28Z"
SERVER_COMMIT="ded0b19d97bb9f73f4d78382eb131ff80003e272"
CLIENT_COMMIT="ce0b4341521de16ae2172d42054bbe054f9c9651"
SERVER_IMAGE="food-delivery-minio:${SERVER_TAG}"
CLIENT_IMAGE="food-delivery-mc:${CLIENT_TAG}"
SERVER_SRC="${SRC_ROOT}/minio-server"
CLIENT_SRC="${SRC_ROOT}/minio-client"
SERVER_FLAGS_FILE="${META_ROOT}/server.ldflags"
CLIENT_FLAGS_FILE="${META_ROOT}/client.ldflags"

die() { echo "[ERROR] $*" >&2; exit 1; }

verify_source() {
    local dir="$1" expected_tag="$2" expected_commit="$3"
    [[ -d "${dir}/.git" ]] || die "Git metadata tidak ditemukan: ${dir}"
    local actual_tag actual_commit
    actual_tag="$(git -C "$dir" describe --tags --exact-match HEAD)"
    actual_commit="$(git -C "$dir" rev-parse HEAD)"
    [[ "$actual_tag" == "$expected_tag" ]] || die "Tag tidak cocok: ${actual_tag}"
    [[ "$actual_commit" == "$expected_commit" ]] || die "Commit tidak cocok: ${actual_commit}"
    [[ -z "$(git -C "$dir" status --porcelain)" ]] || die "Source memiliki perubahan lokal: ${dir}"
    echo "[OK] ${expected_tag}"
    echo "[OK] Commit ${actual_commit}"
}

verify_flags() {
    local file="$1" expected_commit="$2" expected_release="$3" flags
    [[ -s "$file" ]] || die "LDFLAGS tidak tersedia: ${file}"
    [[ "$(wc -l < "$file")" -eq 1 ]] || die "LDFLAGS harus tepat satu baris: ${file}"
    flags="$(cat "$file")"
    [[ "$flags" == "-s -w "* ]] || die "Format LDFLAGS tidak sesuai: ${file}"
    [[ "$flags" == *"CommitID=${expected_commit}"* ]] || die "CommitID tidak cocok pada ${file}"
    [[ "$flags" == *"ReleaseTag=${expected_release}"* ]] || die "ReleaseTag tidak cocok pada ${file}"
    echo "[OK] LDFLAGS cocok: ${file}"
}

echo "========== 1. VERIFY SOURCE =========="
verify_source "$SERVER_SRC" "$SERVER_TAG" "$SERVER_COMMIT"
verify_source "$CLIENT_SRC" "$CLIENT_TAG" "$CLIENT_COMMIT"

echo "========== 2. VERIFY LINKER FLAGS =========="
verify_flags "$SERVER_FLAGS_FILE" "$SERVER_COMMIT" "$SERVER_TAG"
verify_flags "$CLIENT_FLAGS_FILE" "$CLIENT_COMMIT" "$CLIENT_TAG"
SERVER_LDFLAGS="$(cat "$SERVER_FLAGS_FILE")"
CLIENT_LDFLAGS="$(cat "$CLIENT_FLAGS_FILE")"

echo "========== 3. CREATE PINNED SOURCE SNAPSHOTS =========="
BUILD_TMP="$(mktemp -d /tmp/minio-local-build.XXXXXX)"
trap 'rm -rf "$BUILD_TMP"' EXIT
mkdir -p "$BUILD_TMP/server" "$BUILD_TMP/client"
git -C "$SERVER_SRC" archive --format=tar "$SERVER_COMMIT" | tar -xf - -C "$BUILD_TMP/server"
git -C "$CLIENT_SRC" archive --format=tar "$CLIENT_COMMIT" | tar -xf - -C "$BUILD_TMP/client"
for file in "$BUILD_TMP/server/LICENSE" "$BUILD_TMP/server/CREDITS" \
            "$BUILD_TMP/server/dockerscripts/docker-entrypoint.sh" \
            "$BUILD_TMP/client/LICENSE" "$BUILD_TMP/client/CREDITS"; do
    [[ -s "$file" ]] || die "File source wajib tidak ditemukan: $file"
done
echo "[OK] Source snapshots berhasil dibuat."

echo "========== 4. BUILD MINIO SERVER =========="
docker build --pull=false \
    --build-arg "LDFLAGS=${SERVER_LDFLAGS}" \
    --build-arg "SOURCE_COMMIT=${SERVER_COMMIT}" \
    --build-arg "RELEASE_TAG=${SERVER_TAG}" \
    --tag "$SERVER_IMAGE" \
    --file "$ROOT_DIR/docker/minio-server/Dockerfile" \
    "$BUILD_TMP/server"

echo "========== 5. BUILD MINIO CLIENT =========="
docker build --pull=false \
    --build-arg "LDFLAGS=${CLIENT_LDFLAGS}" \
    --build-arg "SOURCE_COMMIT=${CLIENT_COMMIT}" \
    --build-arg "RELEASE_TAG=${CLIENT_TAG}" \
    --tag "$CLIENT_IMAGE" \
    --file "$ROOT_DIR/docker/minio-client/Dockerfile" \
    "$BUILD_TMP/client"

echo "========== 6. VERIFY IMAGES =========="
docker image inspect "$SERVER_IMAGE" >/dev/null
docker image inspect "$CLIENT_IMAGE" >/dev/null
echo "[OK] MinIO Server image tersedia: $SERVER_IMAGE"
echo "[OK] MinIO Client image tersedia: $CLIENT_IMAGE"

echo "========== 7. VERIFY BINARY VERSIONS =========="
docker run --rm --entrypoint /usr/bin/minio "$SERVER_IMAGE" --version
docker run --rm "$CLIENT_IMAGE" --version
echo "========== BUILD COMPLETE =========="
