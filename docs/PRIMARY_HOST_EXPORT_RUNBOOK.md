# Primary host export — final runtime handoff assets

The ChatGPT environment cannot read the Docker Desktop image store or the owner's WSL home directory. Run the exporter from the **extracted Team Dump package** on the primary Ubuntu/WSL machine, while Docker Desktop is running. The exporter uses the package Makefile to verify/save the ten expected image tags, and optionally collects non-secret JAR/PGP/MinIO rebuild assets from the owner's real working directories.

## 1. Export all 10 images and optional rebuild inputs

Extract `Food_Delivery_Team_Dump_2026-12-11.zip` under `~/projects`, then run:

```bash
cd ~/projects/Food_Delivery_Team_Dump_2026-12-11/02_LATEST_PROJECT_SOURCE/food-delivery-data-pipeline
PRIMARY_PROJECT_ROOT="$HOME/projects/food-delivery-data-pipeline/food-delivery-data-pipeline" ./scripts/export_team_offline_images.sh
```

Verify:

```bash
cd offline-bundles
sha256sum -c food-delivery-phase2-images.tar.sha256
ls -lh food-delivery-phase2-images.tar*
```

This bundle includes 9 core runtime images plus `food-delivery-generator:0.2.0`. Do not include `.env`.

The script also attempts to create `food-delivery-primary-host-rebuild-assets.tar.gz` containing public PGP keys, JARs/lock data if present, MinIO Git bundles, and linker metadata if found. Missing MinIO source/metadata is reported as a warning; it does not invalidate the runtime image tar.

## 2. Preserve MinIO rebuild metadata (optional if image bundle is included)

The existing image builder refers to:

```text
~/projects/minio-source-baseline/minio-server
~/projects/minio-source-baseline/minio-client
~/projects/minio-build-metadata/server.ldflags
~/projects/minio-build-metadata/client.ldflags
```

To keep a rebuildable copy, package these two source repositories (including `.git`) and the two `.ldflags` files. Do not substitute source ZIP snapshots without Git metadata; `scripts/build_minio_local_images.sh` validates the exact tags and commits.

```bash
cd ~/projects
 tar -czf food-delivery-minio-rebuild-assets.tar.gz \
   minio-source-baseline minio-build-metadata
sha256sum food-delivery-minio-rebuild-assets.tar.gz > food-delivery-minio-rebuild-assets.tar.gz.sha256
```

## 3. Transfer guidance

- Code + documentation ZIP: suitable for WhatsApp as Document.
- `food-delivery-phase2-images.tar`: may be multi-gigabyte. Check its size; if it exceeds the channel's limit, upload it to Google Drive/OneDrive and share a restricted link.
- Always send the `.sha256` sidecar with the image archive.

## 4. Restore on a teammate's machine

Place `food-delivery-phase2-images.tar` and `.sha256` in the project `offline-bundles/` folder, then:

```bash
make load-offline-bundle
make verify-all-images
cp .env.example .env   # or run scripts/create_local_env.py
make config-check
make up
```

For the environment file, use `scripts/create_local_env.py` to create private random local credentials automatically. Never copy the owner's `.env`.
