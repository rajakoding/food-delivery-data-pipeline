> **Catatan Iterasi 13:** dokumen ini historis. Fallback observer ke root (S3A), istilah "handshake", klasifikasi reject MinIO, dan password di argv dikoreksi di `docs/PHASE2_ITER13_REMEDIATION.md`.

# Phase 2 — Iterasi 12: Perbaikan setelah Review Independen V2

**Status keseluruhan:** `SOURCE DEFECTS FROM REVIEW V2 FIXED IN SOURCE — UNIT/MUTATION TESTED IN SANDBOX — RUNTIME NOT RUN / BLOCKED`
Tidak ada issue yang ditutup. `ISSUE-P0-01` tetap `NOT RUN / BLOCKED`. Phase 3 tidak dimulai. Tidak ada volume disentuh.
IAM policy (`minio/policies/*`), `docker-compose.yml`, `minio/init_minio.sh`, `.env.example`, `jars.manifest`, `jars.expected.sha256` **tidak berubah** terhadap baseline Iterasi 11.

## Perubahan per temuan
### P1-05-A — false success `restore_minio_credentials_in_trap()`
- Akar masalah: `if ! out=$(cmd); then rc=$?` — di cabang `then`, `$?` adalah hasil negasi (0). Diperbaiki menjadi `out=$(cmd) || rc=$?` (tanpa negasi) untuk kedua langkah (restorasi & verifikasi). Tidak ada lagi pola `if ! … $?` pada `scripts/` dan `tests/`.
- Regresi (S8–S10): `minio-init` sukses tetapi verifikasi gagal (exit 23) => fungsi mengembalikan 23, flag `MINIO_ROTATED` tetap 1, `ACTION REQUIRED` tercetak, trap penuh keluar 70 (bukan 0) atau mempertahankan exit asli 42. Dibuktikan: library Iterasi 11 dijalankan dengan harness baru => 6 pemeriksaan GAGAL.

### P1-01 — parser GPG (`scripts/lib/gpg_verify.sh`, ditulis ulang)
- Gerbang exit code gpg: sukses hanya bila rc=0 & tanpa token `FAILURE`; kunci-hilang hanya bila rc=2.
- Pemrosesan per blok `NEWSIG`; GOODSIG↔VALIDSIG (key ID = 16 hex terakhir fingerprint signing-key) dan ERRSIG↔NO_PUBKEY (key ID sama) dikaitkan pada blok yang sama; duplikat/lintas-blok/tanpa NEWSIG => fatal.
- Kebijakan multi-signature eksplisit dan tidak bergantung urutan (lihat checklist PGP). Token tak dikenal => fatal (allowlist didasarkan pada token yang benar-benar dikeluarkan gpg 2.4.x: NEWSIG, KEY_CONSIDERED, SIG_ID, TRUST_*, FAILURE, dst.).
- Pin = primary fingerprint; signing-subkey dicatat terpisah di audit (`pgp_primary_fpr=`, `pgp_signing_fpr=`).
- `run_gpg_verify` tidak lagi mengubah `errexit` pemanggil; `gpg_verify_cleanup` (dipanggil dari `cleanup_temp` skrip utama) menghapus GNUPGHOME sementara saat INT/TERM.
- Pin file tetap KOSONG; tidak ada fingerprint dikarang.

### P1-02 — hardening tes S3A (`tests/phase2_s3a_iam_test.py`, `tests/s3a_multipart_probe.py`)
- Sinkronisasi `sleep(6)` diganti **handshake dua arah**: Spark `local[2,1]` (urutan scheduling tidak diandalkan); partisi 1 menulis `armed` lalu menunggu berkas `confirm` dari observer (timeout 120 dtk => `HANDSHAKE_TIMEOUT`, dibedakan dari failure yang disuntik). Observer menulis `confirm` hanya setelah melihat MPU `part-00000-*` milik run ini.
- Bukti dikaitkan ke key output & run ID: regex `^<prefix>/part-00000-[^/]+\.parquet$`, filter run ID, snapshot baseline MPU (pra-run, dikecualikan), MPU `part-00001` sebelum failure => bukti dibatalkan, paginasi `list_multipart_uploads`, rantai penyebab exception dicetak.
- Class committer: factory harus `org.apache.hadoop.fs.s3a.commit.S3ACommitterFactory` (fatal bila beda); class committer diamati lewat JVM (`DirectoryStagingCommitter` diharapkan) — bila tidak dapat diamati dilaporkan `COMMITTER_UNOBSERVED` (peringatan, **bukan bukti**).
- Observer least-privilege: lihat bagian evaluasi di bawah. IAM runtime writer **tidak diubah**.

## Evaluasi observer least-privilege (S3A-G3)
Kebutuhan observer hanya `s3:ListBucketMultipartUploads` pada bucket `quarantine`. Fixture: `tests/fixtures/s3a_observer_policy.json` (di luar `minio/policies/`, sehingga **tidak** diprovision oleh stack; tes statis menjaga ini). Tes memakai user itu bila `S3A_OBSERVER_USER`/`S3A_OBSERVER_PASSWORD` diset (dan memverifikasi ia ditolak untuk Put/Delete/Get/ListObjects/Abort dan tidak sama dengan writer/root); jika tidak diset, **fallback ke root dengan peringatan** (`S3A_REQUIRE_DEDICATED_OBSERVER=1` menjadikannya fatal). Verifikasi pasca-failure dan cleanup tetap memakai root (admin harness).
Batasan: tidak memakai kondisi `s3:prefix` (dukungan MinIO untuk action ini belum diverifikasi) — hak observer bersifat bucket-level (metadata MPU, tanpa baca/tulis objek).
Prosedur penyediaan (host uji disposable; **BELUM DIJALANKAN — verifikasi sendiri sintaks `mc` pada versi terpin**), tanpa menaruh password di argv:
```bash
export S3A_OBSERVER_USER=s3a_test_observer S3A_OBSERVER_PASSWORD="<kredensial uji sementara>"
docker compose run --rm --no-deps --pull never -v "$PWD/tests/fixtures:/fixtures:ro" \
  -e S3A_OBSERVER_USER -e S3A_OBSERVER_PASSWORD --entrypoint /bin/sh minio-init -c '
  mc alias set t http://minio:9000 "$MINIO_ROOT_USER" "$MINIO_ROOT_PASSWORD" >/dev/null &&
  mc admin policy create t s3a-test-observer /fixtures/s3a_observer_policy.json &&
  mc admin user add t "$S3A_OBSERVER_USER" "$S3A_OBSERVER_PASSWORD" &&
  mc admin policy attach t s3a-test-observer --user "$S3A_OBSERVER_USER"'
# ... jalankan tes ... lalu hapus (jangan menghapus volume):
#   mc admin user remove t "$S3A_OBSERVER_USER"; mc admin policy remove t s3a-test-observer
```

## Hasil uji yang dijalankan di sandbox
Lihat `test_results.log` (perintah, versi, exit code; unit / mutation / probe / NOT RUN dipisah).

## NOT RUN (butuh Docker/jaringan/pyspark)
`docker compose config`, `make lock-jars` online, `make build`, `make up`, `phase2_s3a_iam_test.py` (pyspark 3.5.3 + hadoop-aws 3.3.4 + MinIO terpinning), `minio-init` 2×, lifecycle/versioning, RBAC PostgreSQL, HAProxy ACL, `make smoke-test-phase2` 2×, offline host bersih.

## Risiko yang masih terbuka
1. Hipotesis S3A (MPU muncul pada commitTask; abort via pendingset) tetap belum terbukti pada stack nyata; observasi class committer lewat JVM belum diuji dan bisa gagal diamati.
2. Handshake mengandalkan `addPyFile` + berkas di `/tmp` bersama (mode `local`); belum diuji di pyspark nyata.
3. Password masih di argv pada `docker compose run -e KEY=VALUE` (smoke test MinIO) — belum dimitigasi pada Iterasi 12 (hanya prosedur observer baru yang memakai `-e KEY`).
4. Redaksi password hanya string-persis; stub bukan MinIO nyata.
