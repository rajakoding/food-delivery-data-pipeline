#!/usr/bin/env bash
set -Eeuo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SRC_ROOT="${MINIO_SOURCE_ROOT:-$HOME/projects/minio-source-baseline}"
META_ROOT="${MINIO_METADATA_ROOT:-$HOME/projects/minio-build-metadata}"
PRIMARY_PROJECT_ROOT="${PRIMARY_PROJECT_ROOT:-$HOME/projects/food-delivery-data-pipeline/food-delivery-data-pipeline}"
[[ -d "$PRIMARY_PROJECT_ROOT/docker/spark-airflow" ]] || PRIMARY_PROJECT_ROOT="$ROOT"
cd "$ROOT"

make verify-all-images
make save-offline-bundle
(
  cd offline-bundles
  sha256sum -c food-delivery-phase2-images.tar.sha256
)

# Bundle non-secret provenance/rebuild inputs when present. Never copy .env or private keys.
ASSET_TMP="$(mktemp -d /tmp/food-delivery-rebuild-assets.XXXXXX)"
trap 'rm -rf "$ASSET_TMP"' EXIT
mkdir -p "$ASSET_TMP/project/docker/spark-airflow" "$ASSET_TMP/minio-build-metadata"
cp "$PRIMARY_PROJECT_ROOT/docker/spark-airflow/jars.expected.sha256" "$ASSET_TMP/project/docker/spark-airflow/"
cp "$PRIMARY_PROJECT_ROOT/docker/spark-airflow/pgp_pinned_fingerprints.txt" "$ASSET_TMP/project/docker/spark-airflow/"
cp -a "$PRIMARY_PROJECT_ROOT/docker/spark-airflow/pgp-keys" "$ASSET_TMP/project/docker/spark-airflow/" 2>/dev/null || true
cp -a "$PRIMARY_PROJECT_ROOT/docker/spark-airflow/jars" "$ASSET_TMP/project/docker/spark-airflow/" 2>/dev/null || true

if [[ -s "$SRC_ROOT/minio-server/.git/HEAD" && -s "$SRC_ROOT/minio-client/.git/HEAD" ]]; then
  git -C "$SRC_ROOT/minio-server" bundle create "$ASSET_TMP/minio-build-metadata/minio-server.bundle" --all
  git -C "$SRC_ROOT/minio-client" bundle create "$ASSET_TMP/minio-build-metadata/minio-client.bundle" --all
else
  echo "[WARN] Source Git MinIO tidak ditemukan; image tar tetap lengkap untuk runtime." >&2
fi
for f in server.ldflags client.ldflags; do
  [[ -s "$META_ROOT/$f" ]] && cp "$META_ROOT/$f" "$ASSET_TMP/minio-build-metadata/" || echo "[WARN] Metadata tidak ada: $META_ROOT/$f" >&2
done

tar -czf offline-bundles/food-delivery-primary-host-rebuild-assets.tar.gz -C "$ASSET_TMP" .
(
  cd offline-bundles
  sha256sum food-delivery-primary-host-rebuild-assets.tar.gz > food-delivery-primary-host-rebuild-assets.tar.gz.sha256
  sha256sum -c food-delivery-primary-host-rebuild-assets.tar.gz.sha256
)

echo ""
echo "[OK] Runtime images: $ROOT/offline-bundles/food-delivery-phase2-images.tar"
echo "[OK] Runtime images checksum: $ROOT/offline-bundles/food-delivery-phase2-images.tar.sha256"
echo "[OK] Optional rebuild assets: $ROOT/offline-bundles/food-delivery-primary-host-rebuild-assets.tar.gz"
echo "[OK] Rebuild assets checksum: $ROOT/offline-bundles/food-delivery-primary-host-rebuild-assets.tar.gz.sha256"
du -h offline-bundles/food-delivery-phase2-images.tar offline-bundles/food-delivery-primary-host-rebuild-assets.tar.gz
