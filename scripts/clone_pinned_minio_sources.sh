#!/usr/bin/env bash
set -Eeuo pipefail
ROOT="${MINIO_SOURCE_ROOT:-$HOME/projects/minio-source-baseline}"
mkdir -p "$ROOT"

clone_or_check() {
  local repo="$1" tag="$2" commit="$3" dir="$4"
  if [[ ! -d "$dir/.git" ]]; then
    git clone --depth 1 --branch "$tag" "$repo" "$dir"
  fi
  actual_tag="$(git -C "$dir" describe --tags --exact-match HEAD)"
  actual_commit="$(git -C "$dir" rev-parse HEAD)"
  [[ "$actual_tag" == "$tag" ]] || { echo "[ERROR] Tag mismatch: $actual_tag" >&2; exit 1; }
  [[ "$actual_commit" == "$commit" ]] || { echo "[ERROR] Commit mismatch: $actual_commit" >&2; exit 1; }
  [[ -z "$(git -C "$dir" status --porcelain)" ]] || { echo "[ERROR] Working tree dirty: $dir" >&2; exit 1; }
  echo "[OK] $tag @ $commit"
}

clone_or_check https://github.com/minio/minio.git RELEASE.2024-10-02T17-50-41Z ded0b19d97bb9f73f4d78382eb131ff80003e272 "$ROOT/minio-server"
clone_or_check https://github.com/minio/mc.git RELEASE.2024-10-02T08-27-28Z ce0b4341521de16ae2172d42054bbe054f9c9651 "$ROOT/minio-client"
