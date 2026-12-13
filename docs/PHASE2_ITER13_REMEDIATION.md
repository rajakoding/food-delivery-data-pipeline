> **Catatan Iterasi 14:** subtest SIGINT yang dijelaskan/diuji di Iterasi 13 ternyata vacuous (SIGINT diabaikan pada proses latar bash non-interaktif); diperbaiki di `docs/PHASE2_ITER14_REMEDIATION.md`.

# Phase 2 — Iterasi 13: Perbaikan setelah Verifikasi Independen Iterasi 12

**Status:** `REVIEW-12 FINDINGS FIXED IN SOURCE — UNIT/MUTATION TESTED IN SANDBOX — RUNTIME NOT RUN / BLOCKED`
Tidak ada issue ditutup. `ISSUE-P0-01` tetap `NOT RUN / BLOCKED`. Phase 3 tidak dimulai. Tidak ada volume disentuh. IAM runtime (`minio/policies/*`), `docker-compose.yml`, `minio/init_minio.sh`, `.env.example`, lockfile JAR **tidak berubah**. Fingerprint PGP tidak diisi.

## Perubahan per temuan
### P1-01 — false-positive `minio_verify_accept_reject()`
Akar masalah Iterasi 12: *semua* kegagalan `mc alias set`/`mc ls` pada tahap reject dianggap bukti password ditolak.
- Container menjalankan `mc --json` dan mencetak marker `@@STEP <nama> rc=<n>` + teks error; klasifikasi dilakukan di sisi host (`classify_verify_output`, `classify_reject_text`).
- **Hanya** `"status":"error"` + `"Code":"<kode>"` dengan kode ∈ `MINIO_AUTH_REJECT_CODES` (default **`SignatureDoesNotMatch`**) = `AUTH_REJECTED` (PASS). Indikator transport diperiksa lebih dulu dan menang atas kode auth.
- Verdict gagal: `DNS_ERROR`, `CONNECTION_ERROR`, `TIMEOUT`, `TLS_ERROR`, `ENDPOINT_ERROR` (exit 41); `AUTHZ_AMBIGUOUS` (AccessDenied), `UNKNOWN_ERROR` (exit 42); `HARNESS_ERROR` (marker hilang/terpotong; exit asli container dipertahankan, atau 43); `ACCEPT_SIDE_FAILED` (44); `ACCEPTED_UNEXPECTEDLY` (1; pesan lama dipertahankan).
- **Asumsi yang belum diverifikasi:** bentuk JSON error `mc` pada fixture bersifat SINTETIS. Prosedur menangkap bentuk nyata (tanpa secret) ada di bawah.

### P1-02 — observer S3A dedicated wajib untuk acceptance
- `decide_run_mode` (di `tests/s3a_multipart_probe.py`): tanpa `S3A_OBSERVER_USER/PASSWORD` ⇒ **exit 3** `NOT ACCEPTANCE`. Observer ≠ root dan ≠ writer runtime; konfigurasi setengah ⇒ ditolak.
- Mode diagnostik (root fallback) hanya dengan `S3A_DIAGNOSTIC_ALLOW_ROOT_OBSERVER=1`; hasilnya **exit 10** `DIAGNOSTIC_NOT_ACCEPTANCE`, tidak pernah exit 0.
- `final_verdict`: acceptance PASS (exit 0) hanya bila observer dedicated **dan** class committer `OBSERVED_OK`; `COMMITTER_UNOBSERVED` ⇒ **exit 4** `BLOCKED_NOT_VERIFIED`.
- Smoke test meneruskan variabel observer (nama saja) ke `docker exec`; tanpa observer, langkah 8 smoke test GAGAL (konsekuensi yang disengaja).
- Perbaikan regresi yang saya buat sendiri saat edit: sempat menyisipkan `return` sebelum bagian C (simulasi orphan) sehingga bagian itu menjadi kode mati — diperbaiki dan dijaga tes kontrak AST (dengan uji sensitivitas).
- IAM writer runtime tidak berubah; `s3:ListBucketMultipartUploads` tetap tidak ada pada policy runtime (dijaga tes).

### P1-03 — secret di argv
- Rotasi: `MINIO_BATCH_READER_PASSWORD="$B" minio_run_redacted minio-init` (prefiks environment; interpolasi compose: shell mengalahkan `.env`) — tidak lagi `-e KEY=VALUE`.
- Verifikasi: password lewat **berkas** di direktori 0700 (berkas 0600) yang di-mount read-only (`-v dir:/run/verify_secrets:ro`); hanya path yang muncul di argv. Direktori dihapus segera, dan oleh trap EXIT/INT/TERM bila terputus.
- **Cakupan diperluas dari permintaan:** `phase2_smoke_test.sh` juga mengirim *seluruh* password MinIO (blok S3A) dan 8× `PGPASSWORD` lewat `docker exec -e KEY=VALUE`. Semuanya kini memakai `-e NAMA` (nilai diwarisi dari environment CLI) / prefiks environment.
- Bukti (tanpa menampilkan secret): pemindaian statis 0 pola; argv mentah dari 30 panggilan: 0 kemunculan; `ps -eo args` selama stub tertidur: 0 kemunculan + kontrol positif (detektor melihat canary yang sengaja ditaruh di argv); izin berkas 0700/0600; dir terhapus.
- **Residual jujur:** nilai tetap ada di *environment proses* (`/proc/<pid>/environ`, hanya pemilik/root) dan di dalam container; `mc alias set` di dalam container memakai secret sebagai argumen (hanya terlihat di namespace container). Redaksi tetap string-persis.

### P1-04 — handshake
Diimplementasikan **dua arah**: worker menulis `arm`; observer baru menulis `confirm` bila (a) MPU `part-00000-*` milik run ini terlihat DAN (b) `arm` terbaca valid; bukti memeriksa urutan `arm ≤ confirm ≤ marker`. Tes: confirm menunggu arm walau MPU sudah terlihat; tidak pernah armed ⇒ tidak pernah confirm; arm rusak ⇒ error; urutan terbalik ditolak.

### P1-05 — class committer
Acceptance mensyaratkan `OBSERVED_OK` (lihat P1-02). Jika class tidak teramati: BLOCKED/NOT VERIFIED, bukan lulus.

## Prosedur runtime (BELUM DIJALANKAN — wajib sebelum menutup issue)
1. **Tangkap bentuk error `mc` nyata** (host uji disposable, password salah sengaja, hasil disanitasi): jalankan `mc --json ls` dengan kredensial salah terhadap MinIO terpin dan pastikan error memuat `"status":"error"` dan `"Code":"SignatureDoesNotMatch"`. Bila kode berbeda, perbarui fixture dan `MINIO_AUTH_REJECT_CODES` secara sadar (jangan melebarkan tanpa bukti).
2. **Verifikasi mekanisme argv:** (a) prefiks environment memengaruhi interpolasi `docker compose run` untuk `minio-init`; (b) `docker exec -e NAMA` mewarisi nilai (uji dengan canary non-rahasia, mis. `export CANARY=ok; docker exec -e CANARY <ctr> printenv CANARY`); (c) bind mount berkas rahasia terbaca oleh proses container (bila Docker rootless/userns-remap, izin 0700/0600 dapat menghalangi — sesuaikan tanpa menjadikan dunia-terbaca).
3. **Sediakan user observer** (prosedur di `docs/PHASE2_ITER12_REMEDIATION.md`, memakai `-e NAMA`), jalankan `phase2_s3a_iam_test.py` dan pastikan `S3A_RESULT=ACCEPTANCE_PASS`, exit 0; hapus user observer setelahnya (jangan hapus volume).
4. Kode keluar tes S3A: `0` acceptance pass · `1` gagal · `3` kebijakan (observer wajib) · `4` committer tak teramati · `10` diagnostik.

## NOT RUN
Semua runtime Docker/MinIO/S3A/pyspark, `make lock-jars` online, `make build/up`, `minio-init` 2×, RBAC/HAProxy, `make smoke-test-phase2` 2×, offline host bersih, penyediaan user observer.
