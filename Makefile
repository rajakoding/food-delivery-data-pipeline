SHELL := /bin/bash

EXTERNAL_IMAGES := \
	postgres:16.4-alpine \
	apache/kafka:3.8.0 \
	haproxy:3.0.6-alpine \
	prom/prometheus:v2.55.1 \
	grafana/grafana:11.3.0

CORE_IMAGES := \
	$(EXTERNAL_IMAGES) \
	food-delivery-minio:RELEASE.2024-10-02T17-50-41Z \
	food-delivery-mc:RELEASE.2024-10-02T08-27-28Z \
	food-delivery-api:0.2.0 \
	food-delivery-spark-airflow:0.2.0

ALL_IMAGES := $(CORE_IMAGES) food-delivery-generator:0.2.0

.PHONY: help env-check compose-version-check config-check lock-jars prepare-offline pull-external build build-minio-local \
	prepare-all-online verify-core-images verify-all-images save-offline-bundle \
	load-offline-bundle bootstrap-pgp-keys up down ps logs smoke-test-phase2 test-unit-phase2

help:
	@echo "Perintah tersedia untuk PHASE 2 (Prasyarat: Docker Compose >= v2.21.0):"
	@echo "  make env-check           - Validasi keberadaan .env dan bebas placeholder CHANGE_ME_"
	@echo "  make config-check        - Validasi sintaks dan interpolasi docker compose config"
	@echo "  make lock-jars           - [Online] Verifikasi upstream Maven Central (.sha1/.asc) & kunci jars.expected.sha256"
	@echo "  make prepare-offline     - [Online] Unduh 8 JAR Spark & validasi terhadap lockfile jars.expected.sha256"
	@echo "  make bootstrap-pgp-keys  - Unduh public keys dan verifikasi full fingerprints yang dipin"
	@echo "  make pull-external       - [Online] Tarik 5 image eksternal (PostgreSQL, Kafka, HAProxy, Prometheus, Grafana)"
	@echo "  make build-minio-local   - Build MinIO Server dan mc dari source Git yang dipin"
	@echo "  make build               - [Online] Build 3 custom image (api, spark-airflow, generator)"
	@echo "  make prepare-all-online  - JAR + MinIO local + 5 external + 3 custom images"
	@echo "  make save-offline-bundle - Ekspor seluruh 10 image + SHA-256 wajib ke offline-bundles/"
	@echo "  make load-offline-bundle - Muat seluruh 10 image dari offline-bundles/ (fail closed jika .sha256 hilang/rusak)"
	@echo "  make up                  - [Offline] Jalankan layanan inti (--no-build --pull never)"
	@echo "  make down                - Hentikan seluruh container (volume persisten tetap aman)"
	@echo "  make ps                  - Tampilkan status container dan healthcheck"
	@echo "  make smoke-test-phase2   - Jalankan smoke test PHASE 2 secara deterministik"
	@echo "  make test-unit-phase2    - [Tanpa Docker/jaringan] Unit test harness (bukan runtime acceptance)"

env-check:
	@test -f .env || (echo "[ERROR] File .env belum dibuat. Jalankan: cp .env.example .env" && exit 1)
	@! grep -q "CHANGE_ME_" .env || (echo "[ERROR] Masih terdapat nilai CHANGE_ME_ di .env. Ganti seluruh password terlebih dahulu." && exit 1)
	@echo "[OK] File .env valid dan bebas placeholder."

compose-version-check:
	@ver=$$(docker compose version --short 2>/dev/null | sed 's/^v//'); \
	if [ -z "$$ver" ]; then echo "[ERROR] Docker Compose v2 tidak ditemukan (minimum v2.21.0)." && exit 1; fi; \
	major=$$(echo "$$ver" | cut -d. -f1); minor=$$(echo "$$ver" | cut -d. -f2); \
	if [ "$$major" -lt 2 ] || { [ "$$major" -eq 2 ] && [ "$$minor" -lt 21 ]; }; then \
		echo "[ERROR] Versi Docker Compose $$ver terlalu lama; minimum v2.21.0 diperlukan." && exit 1; fi; \
	echo "[OK] Docker Compose v$$ver memenuhi syarat minimum (>= v2.21.0)."

config-check: env-check compose-version-check
	docker compose --profile tools config --quiet
	@echo "[OK] Konfigurasi docker-compose.yml (termasuk profile tools) valid."

lock-jars:
	@chmod +x scripts/prepare_offline_artifacts.sh
	@./scripts/prepare_offline_artifacts.sh --lock

prepare-offline:
	@chmod +x scripts/prepare_offline_artifacts.sh
	@./scripts/prepare_offline_artifacts.sh

bootstrap-pgp-keys:
	@chmod +x scripts/bootstrap_pgp_keys.sh
	@./scripts/bootstrap_pgp_keys.sh

pull-external: config-check
	@set -e; for img in $(EXTERNAL_IMAGES); do echo "[PULL] $$img"; docker pull "$$img"; done
	@echo "[OK] Seluruh 5 image eksternal berhasil ditarik ke local Docker cache."

build-minio-local:
	@chmod +x scripts/build_minio_local_images.sh
	@./scripts/build_minio_local_images.sh

build: config-check
	@test -f docker/spark-airflow/jars/jars.sha256 || (echo "[ERROR] Jalankan 'make prepare-offline' terlebih dahulu." && exit 1)
	@test "$$(wc -l < docker/spark-airflow/jars/jars.sha256)" -eq 8 || (echo "[ERROR] jars.sha256 harus berisi tepat 8 entri." && exit 1)
	docker compose --profile tools build
	@echo "[OK] Seluruh 3 custom image (api, spark-airflow, generator) berhasil dibangun."

prepare-all-online: prepare-offline build-minio-local pull-external build verify-all-images
	@echo "[OK] Seluruh artefak JAR dan 10 Docker image siap untuk offline runtime / bundle export."

verify-core-images:
	@missing=0; \
	for img in $(CORE_IMAGES); do \
		if ! docker image inspect "$$img" >/dev/null 2>&1; then echo "[ERROR] Core image belum tersedia di lokal: $$img"; missing=1; fi; \
	done; \
	if [ "$$missing" -ne 0 ]; then echo "[HINT] Jalankan 'make prepare-all-online' (saat online) atau 'make load-offline-bundle' (saat offline)."; exit 1; fi; \
	echo "[OK] Seluruh 9 core runtime image terverifikasi tersedia di lokal."

verify-all-images: verify-core-images
	@if ! docker image inspect food-delivery-generator:0.2.0 >/dev/null 2>&1; then \
		echo "[ERROR] Image tools belum tersedia di lokal: food-delivery-generator:0.2.0"; \
		echo "[HINT] Jalankan 'make build' atau 'make load-offline-bundle'."; exit 1; fi
	@echo "[OK] Seluruh 10 image (core + tools) terverifikasi tersedia di lokal."

save-offline-bundle: verify-all-images
	@mkdir -p offline-bundles
	docker save -o offline-bundles/food-delivery-phase2-images.tar $(ALL_IMAGES)
	(cd offline-bundles && sha256sum food-delivery-phase2-images.tar > food-delivery-phase2-images.tar.sha256)
	@echo "[OK] Bundle offline image & sidecar .sha256 tersimpan di offline-bundles/"

load-offline-bundle:
	@test -f offline-bundles/food-delivery-phase2-images.tar || (echo "[ERROR] File offline-bundles/food-delivery-phase2-images.tar tidak ditemukan." && exit 1)
	@test -f offline-bundles/food-delivery-phase2-images.tar.sha256 || (echo "[ERROR] Sidecar checksum wajib offline-bundles/food-delivery-phase2-images.tar.sha256 tidak ditemukan." && exit 1)
	(cd offline-bundles && sha256sum -c food-delivery-phase2-images.tar.sha256)
	docker load -i offline-bundles/food-delivery-phase2-images.tar
	@$(MAKE) verify-all-images

up: config-check verify-core-images
	docker compose up -d --no-build --pull never

down:
	docker compose --profile tools down

ps:
	docker compose ps

logs:
	docker compose logs -f --tail=100

smoke-test-phase2: config-check verify-all-images
	@chmod +x tests/phase2_smoke_test.sh
	@./tests/phase2_smoke_test.sh

TEST_TIMEOUT ?= 600
TIMEOUT_CMD  := $(shell command -v timeout 2>/dev/null)
RUN_BOUNDED   = $(if $(TIMEOUT_CMD),$(TIMEOUT_CMD) $(TEST_TIMEOUT),)

test-unit-phase2:
	@$(RUN_BOUNDED) bash tests/test_signal_supervisor.sh
	@$(RUN_BOUNDED) bash tests/test_gpg_status_classification.sh
	@$(RUN_BOUNDED) bash tests/test_gpg_iter12_regressions.sh
	@$(RUN_BOUNDED) bash tests/test_prepare_offline_pgp_flow.sh
	@$(RUN_BOUNDED) python3 tests/test_s3a_multipart_probe.py
	@$(RUN_BOUNDED) python3 tests/test_s3a_observer_policy_and_contract.py
	@$(RUN_BOUNDED) bash tests/test_smoke_minio_rotation.sh
	@$(RUN_BOUNDED) bash tests/test_minio_verify_classification.sh
