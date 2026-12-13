# Latest source snapshot — team handoff

This source tree is reconstructed from the Iteration 16 source archive plus the later changes explicitly supplied in the conversation and the user's latest confirmed terminal outputs.

## Included post-Iteration-16 changes

- `docker/spark-airflow/Dockerfile`: Airflow pip install no longer uses `--user`; Python import probe is executed after `cd /` once `/tmp/spark-jars` is removed.
- `docker/minio-server/Dockerfile` and `docker/minio-client/Dockerfile`: multi-stage Go builds pinned to MinIO Server/Client 2024 release sources.
- `scripts/build_minio_local_images.sh`: pinned local source image build helper.
- `docker-compose.yml`: MinIO Server/Client service names use local image tags `food-delivery-minio` and `food-delivery-mc`.
- `Makefile`: five registry images are external pulls; MinIO Server/Client are local builds; `build-minio-local` added; 9 core images and 10 total images are verified/exported.
- `docker/spark-airflow/pgp_pinned_fingerprints.txt`: current human-reviewed primary fingerprints recorded in the project execution history.
- Added `scripts/bootstrap_pgp_keys.sh`, `scripts/clone_pinned_minio_sources.sh`, `scripts/create_local_env.py`, and `scripts/export_team_offline_images.sh` for teammate setup/transfer.

## Important provenance limitation

This is **not a byte-for-byte export from the owner's live WSL working directory**. The uploaded source archive only contained the Iteration 16 baseline. The latest Dockerfiles, Makefile and Compose updates were reconstructed from the exact file contents and patch instructions recorded in the conversation. The user's terminal then confirmed `make config-check` PASS and `make verify-core-images` PASS (9/9), but this package itself has not been run against a Docker daemon here.

The archive does not include the owner's locally built Docker image store, the private WSL Git checkout directories, `server.ldflags` / `client.ldflags`, the actual PGP `.asc` files, or the downloaded JAR binaries. Use `scripts/export_team_offline_images.sh` on the primary machine to export the ten built images. For reproducible rebuilds, transfer the MinIO `.git` repositories and the two linker metadata files from the primary build machine or follow the pinned-source runbook.

The source archive's `jars.expected.sha256` is the Iteration 16 audit placeholder. On a fresh online machine, run `scripts/bootstrap_pgp_keys.sh`, then `REQUIRE_PGP_PINNED=1 make lock-jars`, followed by `make prepare-offline`. Never treat the placeholder file as a verified lock.
