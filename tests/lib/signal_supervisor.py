#!/usr/bin/env python3
"""
Signal supervisor untuk uji sinyal yang DETERMINISTIK dan TERBATAS WAKTU (ITER14).

Masalah yang diselesaikan: bash non-interaktif menandai SIGINT/SIGQUIT sebagai *ignored* untuk proses latar (`cmd &`), dan
disposisi 'ignored' diwariskan lewat exec. Uji lama (`setsid bash -c ... &` + `kill -INT`) karenanya (a) tidak pernah
menguji jalur trap SIGINT (vacuous: proses selesai normal), dan (b) bisa menggantung karena `wait` tanpa batas.

Perilaku:
  1. Menjalankan perintah di SESI/PROCESS GROUP baru, dengan disposisi SIGINT/SIGTERM/SIGHUP/SIGQUIT di-reset EKSPLISIT ke
     default dan signal mask dikosongkan SEBELUM exec (tidak mewarisi 'ignored' dari launcher).
  2. Menunggu kondisi siap (--ready-dir non-kosong atau --ready-file ada) paling lama --ready-timeout.
  3. Mengirim sinyal ke SELURUH process group, lalu menunggu paling lama --timeout.
  4. Bila melewati batas: SIGKILL ke process group (timed_out=1). Sisa proses di group dibunuh (leftovers_killed=1).
  5. Selalu berakhir dalam waktu terbatas; mencetak satu baris `SUPERVISOR key=value ...`.
Exit code: 0 ok | 2 tidak siap | 3 sisa proses/group tidak bersih | 124 timeout (child tidak berhenti oleh sinyal).
Stdlib saja.
"""
import argparse
import os
import signal
import subprocess
import sys
import time

SIGNALS = {"INT": signal.SIGINT, "TERM": signal.SIGTERM, "HUP": signal.SIGHUP}


def _reset_child():
    for s in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP, signal.SIGQUIT):
        signal.signal(s, signal.SIG_DFL)          # reset eksplisit: 'ignored' dari launcher TIDAK diwarisi
    signal.pthread_sigmask(signal.SIG_SETMASK, set())
    os.setsid()                                     # sesi + process group baru (pgid == pid)


def _group_alive(pgid):
    try:
        os.killpg(pgid, 0)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        return True


def _kill_group(pgid, sig):
    try:
        os.killpg(pgid, sig)
    except (ProcessLookupError, PermissionError):
        pass


def _ready(args):
    if args.ready_dir:
        try:
            return bool(os.listdir(args.ready_dir))
        except OSError:
            return False
    if args.ready_file:
        return os.path.exists(args.ready_file)
    return True


def main():
    ap = argparse.ArgumentParser(allow_abbrev=False)
    ap.add_argument("--signal", choices=sorted(SIGNALS), default="TERM")
    ap.add_argument("--ready-dir"); ap.add_argument("--ready-file")
    ap.add_argument("--ready-timeout", type=float, default=10.0)
    ap.add_argument("--timeout", type=float, default=10.0)
    ap.add_argument("cmd", nargs=argparse.REMAINDER)
    args = ap.parse_args()
    cmd = args.cmd[1:] if args.cmd and args.cmd[0] == "--" else args.cmd
    if not cmd:
        print("SUPERVISOR error=no-command"); return 2

    proc = subprocess.Popen(cmd, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                            preexec_fn=_reset_child)
    pgid = proc.pid
    t_start = time.time()
    ready = False
    while time.time() - t_start < args.ready_timeout:
        if _ready(args):
            ready = True
            break
        if proc.poll() is not None:
            break
        time.sleep(0.05)
    status, timed_out, leftovers = None, False, False
    if not ready:
        _kill_group(pgid, signal.SIGKILL)
        try:
            proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            pass
        exited_early = proc.returncode is not None and (time.time() - t_start) < args.ready_timeout
        clean = not _group_alive(pgid)
        print(f"SUPERVISOR ready=0 signal={args.signal} exited_before_ready={int(exited_early)} group_clean={int(clean)}")
        return 2
    t_sig = time.time()
    _kill_group(pgid, SIGNALS[args.signal])
    try:
        rc = proc.wait(timeout=args.timeout)
    except subprocess.TimeoutExpired:
        timed_out = True
        _kill_group(pgid, signal.SIGKILL)
        try:
            rc = proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            rc = None
    elapsed = time.time() - t_sig
    if rc is None:
        status = "unreaped"
    elif rc < 0:
        status = f"sig:{-rc}"
    else:
        status = f"exit:{rc}"
    # sisa proses (mis. cucu yang mengabaikan sinyal) harus dibersihkan; group harus kosong di akhir
    if _group_alive(pgid):
        leftovers = True
        _kill_group(pgid, signal.SIGKILL)
        for _ in range(40):
            if not _group_alive(pgid):
                break
            time.sleep(0.05)
    clean = not _group_alive(pgid)
    print(f"SUPERVISOR ready=1 signal={args.signal} status={status} elapsed_after_signal={elapsed:.2f} "
          f"timed_out={int(timed_out)} leftovers_killed={int(leftovers)} group_clean={int(clean)}")
    if timed_out:
        return 124
    return 0 if clean else 3


if __name__ == "__main__":
    sys.exit(main())
