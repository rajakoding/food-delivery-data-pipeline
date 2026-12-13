# Phase 2 — Iterasi 14: Keandalan Uji Sinyal (SIGINT) — hanya perbaikan harness uji

**Status:** `TEST-HARNESS DEFECT FIXED — UNIT/MUTATION TESTED IN SANDBOX — RUNTIME NOT RUN / BLOCKED`
Tidak ada perubahan pada kode produksi, IAM (`minio/policies/*`), compose, `init_minio.sh`, lockfile JAR, atau berkas pin PGP. Tidak ada issue ditutup; `ISSUE-P0-01` tetap `NOT RUN / BLOCKED`; Phase 3 tidak dimulai. **Iterasi ini tidak menambah remediasi lain; berikutnya adalah runtime acceptance Phase 2.**

## Akar masalah (direproduksi, bukan ditebak)
Bash non-interaktif menandai **SIGINT/SIGQUIT sebagai *ignored*** untuk proses latar (`cmd &`; `SigIgn=0x6` pada `/proc/<pid>/status`), dan disposisi *ignored* diwariskan melalui `exec` (juga lewat `setsid`). Uji lama `setsid bash -c ... &` + `kill -INT` karena itu:
1. **vacuous** — proses mengabaikan SIGINT, selesai normal beberapa detik kemudian, direktori rahasia dibersihkan oleh jalur normal (bukan trap) sehingga uji "lulus" tanpa menguji jalur sinyal;
2. **berpotensi menggantung** — `wait` tanpa batas pada proses yang mengabaikan sinyal (terlihat pada lingkungan verifikasi independen).
Kelas cacat yang sama ada pada subtest R7 (`SIGINT`) di `tests/test_gpg_iter12_regressions.sh`; diperbaiki dengan cara yang sama.

## Perbaikan
- `tests/lib/signal_supervisor.py` (baru, stdlib): menjalankan perintah di sesi/process group baru dengan **reset eksplisit** SIGINT/SIGTERM/SIGHUP/SIGQUIT ke default dan signal mask dikosongkan sebelum exec; menunggu kesiapan **berbatas**; mengirim sinyal ke seluruh group; menunggu berbatas; **SIGKILL group** bila timeout; menyapu sisa proses; selalu berakhir dalam waktu terbatas dan melaporkan `status=sig:N|exit:N`, `timed_out`, `leftovers_killed`, `group_clean`. Exit: 0 ok, 2 tidak siap, 3 group tidak bersih, 124 timeout.
- `tests/test_minio_verify_classification.sh` & `tests/test_gpg_iter12_regressions.sh`: subtest sinyal memakai supervisor, dengan asersi **anti-vacuous**: proses harus dihentikan *oleh sinyal* (`sig:N` atau `exit:128+N`) jauh lebih cepat dari `sleep` pada stub, `timed_out=0`, `group_clean=1`, direktori rahasia/GNUPGHOME dihapus oleh trap EXIT. Ditambah skenario `MINIO_ROTATED=1` + sinyal: trap memulihkan kredensial tepat 1× dan status terminasi asli tetap terjaga.
- `tests/test_signal_supervisor.sh` (baru, 10 pemeriksaan): kontrol bahwa metode lama memang mengabaikan SIGINT; supervisor menghentikan child walau launcher mengabaikan SIGINT; child keras kepala (timeout berbatas, exit 124, SIGKILL group); cucu yang mengabaikan sinyal dibersihkan; kondisi tidak siap berbatas; EXIT trap tetap berjalan.
- `tests/lib/minio_stubs.sh`: `STUB_SLEEP_VERIFY` (tidur sekali pada verifikasi pertama).
- `Makefile`: tiap suite di `test-unit-phase2` dibungkus `timeout $(TEST_TIMEOUT)` (default 600 dtk) bila `timeout` tersedia — hang menjadi GAGAL (exit 124), bukan menggantung.

## Catatan
- Status terminasi `sig:N` (proses dihentikan oleh sinyal setelah trap EXIT selesai) setara dengan exit code 128+N pada shell; kedua bentuk diterima uji.
- Hasil uji bersifat sintetis/stub; seluruh runtime Docker/MinIO/S3A tetap **NOT RUN** (lihat `docs/PHASE2_ITER13_REMEDIATION.md` untuk prosedur runtime).
