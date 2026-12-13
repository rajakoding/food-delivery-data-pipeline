# Checklist Verifikasi Manual Fingerprint PGP (ISSUE-P1-01)

**Prinsip:** fingerprint TIDAK boleh berasal dari model/AI, README ini, atau satu sumber tunggal. Tidak ada fingerprint yang
dicantumkan di repositori ini; `docker/spark-airflow/pgp_pinned_fingerprints.txt` sengaja kosong.
Selama berkas pin kosong, `make lock-jars` memberi label `SHA1_HTTPS_BOOTSTRAPPED_REQUIRES_HUMAN_REVIEW`.

## Cara kerja skrip (ITER12)
`scripts/prepare_offline_artifacts.sh` memverifikasi `.asc` dengan `gpg --status-file` di `GNUPGHOME` sementara
(hanya mengimpor kunci dari `docker/spark-airflow/pgp-keys/`), memproses status **per blok `NEWSIG`** (satu blok = satu signature)
dan mengklasifikasikan. **Identitas pin = fingerprint PRIMARY key penerbit** (field terakhir `VALIDSIG`); fingerprint signing-subkey
dicatat di baris `# AUDIT:` (`pgp_signing_fpr=`) sebagai bukti, tetapi **tidak** dicocokkan dengan pin
(pin berisi fingerprint subkey => `GOODSIG_UNPINNED`). Ambil fingerprint primary dari baris `pub` pada `gpg --fingerprint`, bukan baris `sub`.

| Kelas | Arti | Perilaku |
|---|---|---|
| `PASS_PINNED` | gpg exit 0, semua signature valid **dan** primary fingerprint setiap signature dipin untuk JAR itu | lanjut |
| `GOODSIG_UNPINNED` | semua signature valid, tetapi ada primary fingerprint yang belum dipin | lanjut, **label HUMAN_REVIEW** |
| `SKIPPED_NO_PUBKEY` | SEMUA signature kuncinya hilang (ERRSIG reason 9 + NO_PUBKEY ber-key-ID sama, gpg exit 2) | lanjut, **label HUMAN_REVIEW**; key ID dicatat |
| `FAIL_GPG_EXIT` | status tampak valid/skip tetapi exit code gpg tidak sesuai kontrak (0 untuk valid, 2 untuk kunci hilang) atau ada token `FAILURE` | **fatal** |
| `FAIL_MULTISIG_PARTIAL` | campuran signature valid + signature kunci-hilang | **fatal** |
| `FAIL_UNKNOWN_STATUS` | token status tak dikenal (di luar allowlist informasional) / baris non-status | **fatal** |
| `FAIL_GPG_STATUS_ERROR` | `ERROR`/`UNEXPECTED`/`INV_SGNR`/`NO_SGNR` | **fatal** |
| `FAIL_BADSIG` / `FAIL_EXPIRED_OR_REVOKED` / `FAIL_ERRSIG` / `FAIL_NODATA` / `FAIL_MALFORMED` / `FAIL_UNCLASSIFIED` | integritas tidak terbukti / status ambigu (mis. GOODSIG tanpa VALIDSIG pada blok sama, key ID tidak cocok, tanpa NEWSIG, duplikat) | **fatal (exit 1)** |

**Kebijakan multi-signature (eksplisit, tidak bergantung urutan):** artefak diterima hanya bila *setiap* signature valid;
`PASS_PINNED` hanya bila *setiap* signature dipin; satu saja signature gagal/tidak dikenal/ambigu => ditolak.
Jika gpg Anda mengeluarkan token informasional baru yang sah, skrip akan menolak dengan `FAIL_UNKNOWN_STATUS`
menyebut token tersebut — tinjau manual sebelum menambahkannya ke allowlist (`_GPG_BENIGN_TOKENS`).

`REQUIRE_PGP_PINNED=1 make lock-jars` menjadikan semua selain `PASS_PINNED` fatal (disarankan untuk lock final).

## Langkah (per JAR, 8 JAR)
Catatan isian per JAR: nama JAR · groupId · URL `.asc` Maven Central · key ID dari audit (`pgp_keyid=` di `jars.expected.sha256`) · fingerprint penuh · sumber verifikasi 1 · sumber verifikasi 2 · tanggal · pemeriksa.

1. Jalankan `make lock-jars` pada host online tepercaya. Catat `pgp_keyid=` tiap JAR dari baris `# AUDIT:`.
2. Unduh daftar kunci **dari situs distribusi resmi proyek (bukan mirror, bukan Maven Central)**. Sumber yang sudah saya konfirmasi:
   - Apache Spark: `https://downloads.apache.org/spark/KEYS` (halaman unduh Spark & ASF menyebut KEYS dari distribusi utama).
   - Prosedur umum ASF: "Verifying Apache Software Foundation Releases" (`https://www.apache.org/info/verification.html`) — **belum saya buka ulang; cek sendiri**.
   - Kafka, Hadoop, Commons (`kafka-clients`, `hadoop-aws`, `commons-pool2`): ASF biasanya menerbitkan `KEYS` di `https://downloads.apache.org/<proyek>/KEYS`; **pola ini belum saya konfirmasi per proyek** — verifikasi URL dan pastikan key ID dari langkah 1 ada di sana.
   - `aws-java-sdk-bundle` (AWS SDK for Java v1) dan `postgresql` (pgjdbc): **saya TIDAK menemukan/mengonfirmasi sumber kunci resmi**. Cari di situs/repo resmi proyek (halaman rilis/SECURITY/README). Jika penerbit tidak mendokumentasikan kunci penandatangan, catat itu sebagai risiko dan jangan pin.
3. Cocokkan **key ID dari langkah 1** (ini key ID *signing key*, bisa subkey) dengan entri di KEYS/halaman resmi, lalu baca **fingerprint PRIMARY penuh** (40 hex) dari sumber resmi itu. Jika sumber resmi hanya memberi fingerprint subkey, telusuri primary-nya (`gpg --list-keys --with-subkey-fingerprints`) dan verifikasi kaitannya.
4. Konfirmasi independen kedua (mis. keyserver `keys.openpgp.org`, atau halaman identitas penerbit/committer) — fingerprint harus identik. Jika berbeda: **berhenti**.
5. Simpan kunci publik terverifikasi sebagai `docker/spark-airflow/pgp-keys/<nama>.asc`; setelah `gpg --import` (di GNUPGHOME sementara) pastikan `gpg --fingerprint` sama dengan yang Anda catat.
6. Tambahkan baris pin `FINGERPRINT  nama-file.jar` ke `pgp_pinned_fingerprints.txt` dalam commit tersendiri yang ditinjau orang lain.
7. Ulangi `REQUIRE_PGP_PINNED=1 make lock-jars` → semua JAR harus `pgp=PASS_PINNED`, label `PGP_PINNED_AND_SHA1_VERIFIED`; baru `make prepare-offline`.
8. Simpan bukti (URL, fingerprint, tanggal, pemeriksa, output sanitasi) di folder evidence. Jangan menyimpan secret.

## Kriteria menutup ISSUE-P1-01
Source fix diaudit ✔ · semua 8 fingerprint diverifikasi manusia & dipin ✔ · `make lock-jars` berhasil dengan `REQUIRE_PGP_PINNED=1` pada host online nyata ✔.
Jika penerbit tertentu tidak punya sumber kunci resmi, putuskan secara eksplisit (terima risiko `SHA1 + HTTPS` untuk JAR itu, atau ganti sumber) dan catat keputusan tertulis.
