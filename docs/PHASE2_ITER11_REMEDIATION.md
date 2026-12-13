> **Catatan Iterasi 12:** dokumen ini bersifat historis. Klaim "fail-closed" GPG, sinkronisasi S3A, dan restorasi MinIO telah dikoreksi/diperkuat di `docs/PHASE2_ITER12_REMEDIATION.md` (bug exit-code `restore_minio_credentials_in_trap`, parser GPG per-`NEWSIG`, handshake MPU).

# Phase 2 — Iterasi 11: Remediasi Source (ISSUE-P1-01, P1-02, P1-05)

**Status keseluruhan:** `SOURCE FIXES IMPLEMENTED — UNIT-TESTED IN SANDBOX — RUNTIME NOT RUN / BLOCKED`
Tidak ada issue yang ditutup. `ISSUE-P0-01` tetap `NOT RUN / BLOCKED`. Phase 3 tidak dimulai. Tidak ada volume yang disentuh.
IAM policy, `docker-compose.yml`, `minio/init_minio.sh`, `.env.example`, `jars.manifest`, dan `jars.expected.sha256` **tidak berubah** (terverifikasi `cmp` terhadap ZIP baseline).

## Perubahan per issue
### ISSUE-P1-01 — GPG
- `scripts/lib/gpg_verify.sh` (baru): klasifikasi `gpg --status-file` (fail closed). Hanya `ERRSIG reason 9 + NO_PUBKEY` → `SKIPPED_NO_PUBKEY`.
  `BADSIG`, `EXPSIG/EXPKEYSIG/REVKEYSIG`, `ERRSIG` lain, `NODATA`, `BADARMOR`, status kosong/tak dikenal → fatal.
  `PASS_PINNED` hanya bila fingerprint ada di `pgp_pinned_fingerprints.txt` untuk JAR tsb; signature valid tanpa pin → `GOODSIG_UNPINNED` (bukan PASS).
- `prepare_offline_artifacts.sh`: memakai library di atas, `GNUPGHOME` sementara + impor dari `pgp-keys/`, `REQUIRE_PGP_PINNED=1`, key ID/fingerprint dicatat di baris `# AUDIT:`, label `PGP_PINNED_AND_SHA1_VERIFIED` hanya jika **semua** JAR `PASS_PINNED`. Perbaikan kecil: glob `${EXPECTED_LOCK}.tmp.*` pada cleanup tidak lagi di-quote (sebelumnya tidak pernah ter-expand).
- `pgp_pinned_fingerprints.txt` **kosong sengaja**; `docs/PGP_FINGERPRINT_VERIFICATION_CHECKLIST.md` untuk verifikasi manusia. **Tidak ada fingerprint dikarang.**

### ISSUE-P1-02 — S3A multipart
- Temuan desain: committer *directory* baru memulai MPU saat `commitTask`; UDF gagal pada task pertama (tes lama) tidak pernah memulai MPU, sehingga tes lama tidak membuktikan apa pun tentang MPU.
- `tests/phase2_s3a_iam_test.py`: 2 partisi (`local[1,1]`), partisi 0 commit, partisi 1 menahan 6 dtk, menulis marker waktu, lalu gagal. `tests/s3a_multipart_probe.py` mengamati MPU dengan kredensial **admin** dan menegaskan ada MPU dengan `first_seen < marker` (observer error / nol bukti ⇒ gagal). Konfigurasi efektif `fs.s3a.committer.abort.pending.uploads=false` diperiksa. Penyebab kegagalan harus string yang disuntik (`"Job aborted"` generik tidak lagi diterima). Setelah gagal: upload yang tadi terlihat harus ter-abort, 0 MPU, 0 objek.
- IAM tidak diubah; `s3:ListBucketMultipartUploads` tetap tidak ada.
- Bagian C (orphan) tetap hanya simulasi; **tidak** membuktikan lifecycle 1 hari (lihat daftar uji manual).

### ISSUE-P1-05 — Rotasi MinIO
- `tests/lib/smoke_minio_rotation.sh` (baru) + `phase2_smoke_test.sh` memanggilnya. `MINIO_ROTATED=1` sebelum rotasi dan baru `0` setelah **A diterima dan B ditolak** pasca-restorasi.
- Trap: menangkap exit asli; mencoba restorasi + verifikasi; gagal ⇒ diagnostik `CRITICAL` + langkah manual (tanpa credential, output di-redact, tanpa `down -v`/hapus volume); exit asli ≠ 0 dipertahankan; bila exit asli 0 tetapi pemulihan gagal ⇒ exit 70. `>/dev/null 2>&1 || true` pada pemulihan MinIO dihapus. Password verifikasi dikirim lewat env container, bukan disisipkan ke teks skrip.

## Hasil uji yang BENAR-BENAR dijalankan (sandbox; lihat `test_results.log`)
| Uji | Hasil | Cakupan / keterbatasan |
|---|---|---|
| Klasifikasi GPG (17 kasus, gpg 2.4.4 nyata + sintetis) | PASS | Kunci uji sementara; BUKAN kunci penerbit |
| Alur `--lock` via mirror `file://` (5 skenario) | PASS | NO_PUBKEY/UNPINNED/PINNED/BADSIG/REQUIRE_PINNED; bukan Maven Central |
| Probe MPU (6 unit test, klien S3 palsu) | PASS | Logika pembuktian saja, bukan MinIO/S3A |
| Rotasi/trap MinIO (7 skenario, stub `docker`+`mc`) | PASS | Logika flag/trap/exit code. Mutation test (flag di-reset prematur) membuat S6 GAGAL ⇒ tes sensitif |
| `bash -n`, `sh -n`, `py_compile`, JSON/YAML parse | PASS | Sintaks saja |
| Kontrol perubahan IAM/compose/init | PASS | `cmp` terhadap baseline: tak berubah |

## NOT RUN (butuh Docker/jaringan/pyspark)
`make config-check` · `make lock-jars` pada host online · `make build` · `make up` · `phase2_s3a_iam_test.py` (pyspark+MinIO) · `minio-init` 2× · cek lifecycle & versioning · RBAC PostgreSQL · HAProxy ACL · `make smoke-test-phase2` 2× · offline host bersih.

## Risiko yang belum terbukti (jujur)
1. **Hipotesis S3A:** MPU benar-benar muncul pada commitTask partisi 0 dan di-abort via pendingset saat `abort.pending.uploads=false` pada Hadoop 3.3.4 + MinIO terpinning. Tes dirancang fail-closed: bila hipotesis salah, tes **gagal** dengan pesan jelas (bukan lulus palsu). Hasil nyata bisa saja menuntut perubahan desain.
2. `docker compose run -e KEY=VAL` menaruh nilai di argv (terlihat di `ps` host uji). Sudah demikian di baseline; gunakan host uji khusus.
3. Stub `mc`/`docker` tidak membuktikan bahwa `mc admin user add` benar-benar merotasi secret pada MinIO terpinning.
