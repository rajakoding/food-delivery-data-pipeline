"""
ISSUE-P1-02 (ITER12) — Pembuktian bahwa multipart upload (MPU) S3A BENAR-BENAR dimulai sebelum failure injection,
dengan HANDSHAKE DETERMINISTIK (bukan sleep) dan bukti yang dikaitkan ke key output partisi + run ID.

Alur (dua partisi, Spark `local[2,1]` => kedua task berjalan paralel; urutan scheduling TIDAK diandalkan):
  1. Partisi 0 menulis & `commitTask` => committer directory memulai MPU pending untuk key `<prefix>/part-00000-*.parquet`.
  2. Partisi 1 (UDF) memanggil `worker_handshake_gate`: menulis berkas `arm`, lalu MENUNGGU berkas `confirm` (timeout, bukan sleep tetap).
  3. Observer (thread di driver, identitas observer terpisah dari writer runtime) polling `ListBucketMultipartUploads`
     dengan paginasi; abaikan MPU baseline (pra-run), abaikan key yang tidak memuat run ID. HANDSHAKE DUA ARAH (ITER13):
     observer baru menulis `confirm` (atomik) bila (a) melihat MPU yang cocok `expected_key_regex` (part-00000) DAN
     (b) berkas `arm` milik worker sudah ada dan valid. Urutan yang dibuktikan: arm <= confirm <= marker failure.
     TIDAK ada kerja task yang bergantung pada sleep.
  4. Partisi 1 melihat `confirm`, menulis marker waktu, lalu melempar exception yang disuntik => job abort.
  5. Bukti sah hanya jika: ada MPU part-00000 yang first_seen < marker, arm <= confirm <= marker,
     dan TIDAK ada MPU part-00001 terlihat sebelum marker. Observer error / nol bukti / timeout => tes GAGAL (fail-closed).
Modul ini stdlib-only (tanpa pyspark/boto3) agar bisa di-unit-test tanpa Docker dan dikirim ke worker via `addPyFile`.
"""
import json
import os
import re
import tempfile
import threading
import time
from typing import Dict, List, Optional, Tuple

S3A_FACTORY_FQCN = "org.apache.hadoop.fs.s3a.commit.S3ACommitterFactory"
DIRECTORY_COMMITTER_FQCN = "org.apache.hadoop.fs.s3a.commit.staging.DirectoryStagingCommitter"


class HandshakeTimeout(Exception):
    """Observer tidak mengonfirmasi MPU partisi 0 dalam batas waktu (task gagal dengan pesan HANDSHAKE_TIMEOUT)."""


def _atomic_write(path: str, text: str) -> None:
    directory = os.path.dirname(path) or "."
    fd, tmp = tempfile.mkstemp(prefix=".hs_", dir=directory)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            fh.write(text)
        os.replace(tmp, path)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


def list_all_multipart_uploads(s3_client, bucket: str, prefix: str, max_pages: int = 1000) -> List[dict]:
    """list_multipart_uploads dengan paginasi (KeyMarker/UploadIdMarker). Klien tanpa IsTruncated = satu halaman."""
    uploads: List[dict] = []
    kwargs = {"Bucket": bucket, "Prefix": prefix}
    for _ in range(max_pages):
        resp = s3_client.list_multipart_uploads(**kwargs)
        uploads.extend(resp.get("Uploads", []) or [])
        if not resp.get("IsTruncated"):
            return uploads
        key_marker, upload_marker = resp.get("NextKeyMarker"), resp.get("NextUploadIdMarker")
        if key_marker is None and upload_marker is None:
            raise RuntimeError("list_multipart_uploads IsTruncated tanpa marker lanjutan")
        kwargs["KeyMarker"], kwargs["UploadIdMarker"] = key_marker, upload_marker
    raise RuntimeError(f"list_multipart_uploads melebihi {max_pages} halaman")


class MultipartObserver(threading.Thread):
    """Polling MPU; mencatat first_seen per (Key, UploadId). Parameter keyword-only bersifat opsional (perilaku lama dipertahankan)."""

    def __init__(self, s3_client, bucket: str, prefix: str, interval: float = 0.25, *,
                 baseline_ids=None, expected_key_regex: Optional[str] = None,
                 forbidden_key_regex: Optional[str] = None, run_id: Optional[str] = None,
                 confirm_path: Optional[str] = None, arm_path: Optional[str] = None):
        super().__init__(daemon=True)
        self._s3, self._bucket, self._prefix, self._interval = s3_client, bucket, prefix, interval
        self._stop_evt = threading.Event()
        self.baseline_ids = set(baseline_ids or [])
        self.expected_key_regex = expected_key_regex
        self._expected = re.compile(expected_key_regex) if expected_key_regex else None
        self._forbidden = re.compile(forbidden_key_regex) if forbidden_key_regex else None
        self.run_id = run_id
        self.confirm_path = confirm_path
        self.arm_path = arm_path
        self.armed_at: Optional[float] = None
        self.first_seen: Dict[Tuple[str, str], float] = {}      # MPU baru milik run ini
        self.expected_seen: Dict[Tuple[str, str], float] = {}   # subset: cocok key output yang diharapkan
        self.forbidden_seen: Dict[Tuple[str, str], float] = {}  # subset: key yang TIDAK boleh ada sebelum failure
        self.foreign: Dict[Tuple[str, str], float] = {}         # di prefix tetapi key tanpa run ID: bukan bukti
        self.ignored_baseline = set()
        self.errors: List[str] = []
        self.polls = 0
        self.confirmed_at: Optional[float] = None
        self.confirmed_event = threading.Event()

    def _worker_armed(self) -> bool:
        """True bila worker sudah menulis berkas arm yang valid (dibaca; tidak sekadar ada)."""
        if self.arm_path is None or self.armed_at is not None:
            return True
        try:
            with open(self.arm_path, "r", encoding="utf-8") as fh:
                self.armed_at = float(json.load(fh)["armed_at"])
            return True
        except FileNotFoundError:
            return False
        except (OSError, ValueError, KeyError, TypeError) as exc:
            self.errors.append(f"arm file tidak valid: {type(exc).__name__}")
            return False

    def _confirm(self, now: float) -> None:
        self.confirmed_at = now
        if self.confirm_path:
            payload = {"confirmed_at": now, "uploads": sorted(f"{k}#{u}" for (k, u) in self.expected_seen or self.first_seen)}
            _atomic_write(self.confirm_path, json.dumps(payload))
        self.confirmed_event.set()

    def run(self) -> None:
        while not self._stop_evt.is_set():
            try:
                uploads = list_all_multipart_uploads(self._s3, self._bucket, self._prefix)
                now = time.time()
                for up in uploads:
                    ident = (up["Key"], up["UploadId"])
                    if up["UploadId"] in self.baseline_ids:
                        self.ignored_baseline.add(ident)
                        continue
                    if self.run_id and self.run_id not in up["Key"]:
                        self.foreign.setdefault(ident, now)
                        continue
                    self.first_seen.setdefault(ident, now)
                    if self._expected and self._expected.search(up["Key"]):
                        self.expected_seen.setdefault(ident, now)
                    if self._forbidden and self._forbidden.search(up["Key"]):
                        self.forbidden_seen.setdefault(ident, now)
                self.polls += 1
                trigger = self.expected_seen if self._expected else self.first_seen
                if trigger and self.confirmed_at is None and self._worker_armed():
                    self._confirm(now)
            except Exception as exc:  # observer yang buta tidak boleh dianggap bukti
                self.errors.append(f"{type(exc).__name__}: {exc}")
            self._stop_evt.wait(self._interval)

    def stop(self) -> None:
        self._stop_evt.set()
        self.join(timeout=10)


# ---------------- sisi worker (stdlib-only; dikirim via sc.addPyFile) ----------------
def worker_handshake_gate(arm_path: str, confirm_path: str, timeout: float, poll: float = 0.1) -> None:
    """Tandai 'armed', lalu tunggu konfirmasi observer. Gagal dengan HandshakeTimeout bila melewati timeout."""
    _atomic_write(arm_path, json.dumps({"armed_at": time.time(), "pid": os.getpid()}))
    deadline = time.time() + timeout
    while True:
        if os.path.exists(confirm_path):
            return
        if time.time() >= deadline:
            raise HandshakeTimeout(
                f"HANDSHAKE_TIMEOUT: observer tidak mengonfirmasi MPU partisi 0 dalam {timeout}s"
            )
        time.sleep(poll)


def write_marker(marker_path: str) -> None:
    _atomic_write(marker_path, repr(time.time()))


def read_marker_time(marker_path: str) -> Optional[float]:
    try:
        with open(marker_path, "r", encoding="utf-8") as fh:
            return float(fh.read().strip())
    except (OSError, ValueError):
        return None


# ---------------- pembuktian ----------------
def assert_multipart_started_before_failure(observer: MultipartObserver, marker_time: Optional[float]) -> List[Tuple[str, str]]:
    """Fail closed. Mengembalikan daftar (Key, UploadId) yang terbukti ada SEBELUM failure injection."""
    if observer.errors:
        raise AssertionError(f"Observer MPU error (bukti tidak sah): {observer.errors[:3]}")
    if observer.polls == 0:
        raise AssertionError("Observer MPU tidak pernah berhasil polling; tidak ada bukti.")
    if marker_time is None:
        raise AssertionError("Marker failure-injection tidak ditemukan: UDF gagal tidak pernah dijalankan?")
    strict = observer.expected_key_regex is not None
    pool = observer.expected_seen if strict else observer.first_seen
    before = [k for k, t in pool.items() if t < marker_time]
    if not before:
        raise AssertionError(
            "TIDAK ADA multipart upload yang terlihat SEBELUM failure injection "
            f"(terlihat total={len(observer.first_seen)}, cocok key diharapkan={len(observer.expected_seen)}, "
            f"asing={len(observer.foreign)}, baseline_diabaikan={len(observer.ignored_baseline)}). "
            "Uji tidak membuktikan failure-path MPU."
        )
    if strict:
        if observer.confirm_path and observer.confirmed_at is None:
            raise AssertionError("Handshake tidak pernah dikonfirmasi observer.")
        if observer.confirmed_at is not None and observer.confirmed_at > marker_time:
            raise AssertionError("Urutan terbalik: konfirmasi observer terjadi SETELAH marker failure.")
        if observer.arm_path:
            if observer.armed_at is None:
                raise AssertionError("Worker partisi 1 tidak pernah armed (berkas arm tidak terbaca): handshake dua arah tidak terbukti.")
            if observer.confirmed_at is not None and observer.confirmed_at < observer.armed_at:
                raise AssertionError("Urutan terbalik: konfirmasi observer terjadi SEBELUM worker armed.")
            if observer.armed_at > marker_time:
                raise AssertionError("Urutan terbalik: worker armed SETELAH marker failure.")
        early_forbidden = [k for k, t in observer.forbidden_seen.items() if t < marker_time]
        if early_forbidden:
            raise AssertionError(f"MPU partisi yang seharusnya belum commit sudah terlihat sebelum failure: {early_forbidden}")
    return before


# ---------------- evaluasi committer & least-privilege ----------------
def evaluate_committer_observation(factory_cls: Optional[str], committer_cls: Optional[str], note: str = "") -> Tuple[str, str]:
    """Keputusan murni (tanpa JVM). Status: FACTORY_MISMATCH | OBSERVED_MISMATCH (fatal), OBSERVED_OK, COMMITTER_UNOBSERVED (peringatan)."""
    if factory_cls != S3A_FACTORY_FQCN:
        return "FACTORY_MISMATCH", f"factory teramati {factory_cls!r}, diharapkan {S3A_FACTORY_FQCN}"
    if committer_cls is None:
        return "COMMITTER_UNOBSERVED", f"class committer TIDAK teramati ({note or 'tanpa alasan'}); hanya factory terbukti"
    if committer_cls != DIRECTORY_COMMITTER_FQCN:
        return "OBSERVED_MISMATCH", f"committer teramati {committer_cls!r}, diharapkan {DIRECTORY_COMMITTER_FQCN}"
    return "OBSERVED_OK", f"factory={factory_cls} committer={committer_cls}"


def _error_code(exc: Exception) -> Optional[str]:
    return getattr(exc, "response", {}).get("Error", {}).get("Code") if hasattr(exc, "response") else None


def assert_observer_least_privilege(s3_observer, bucket: str, probe_prefix: str) -> Dict[str, str]:
    """Identitas observer harus HANYA bisa list MPU: Put/Delete/Get/List objek/Abort harus AccessDenied."""
    ops = {
        "PutObject": lambda: s3_observer.put_object(Bucket=bucket, Key=f"{probe_prefix}/_observer_probe", Body=b"x"),
        "DeleteObject": lambda: s3_observer.delete_object(Bucket=bucket, Key=f"{probe_prefix}/_observer_probe"),
        "GetObject": lambda: s3_observer.get_object(Bucket=bucket, Key=f"{probe_prefix}/_observer_probe"),
        "ListObjectsV2": lambda: s3_observer.list_objects_v2(Bucket=bucket, Prefix=probe_prefix),
        "AbortMultipartUpload": lambda: s3_observer.abort_multipart_upload(
            Bucket=bucket, Key=f"{probe_prefix}/_observer_probe", UploadId="observer-probe-nonexistent"),
    }
    report: Dict[str, str] = {}
    for name, op in ops.items():
        try:
            op()
        except Exception as exc:  # noqa: BLE001
            code = _error_code(exc)
            if code != "AccessDenied":
                raise AssertionError(f"Observer {name}: diharapkan AccessDenied, mendapat {code or type(exc).__name__}") from exc
            report[name] = "AccessDenied"
        else:
            raise AssertionError(f"Observer MELANGGAR least-privilege: {name} berhasil (seharusnya AccessDenied)")
    list_all_multipart_uploads(s3_observer, bucket, probe_prefix + "/")  # harus tetap diizinkan
    report["ListBucketMultipartUploads"] = "Allowed"
    return report


# ---------------- ITER13: kebijakan acceptance (root/admin TIDAK boleh menghasilkan PASS acceptance) ----------------
class AcceptancePolicyError(Exception):
    """Konfigurasi tes tidak memenuhi syarat acceptance dan tidak diizinkan sebagai diagnostik."""


class RunMode:
    def __init__(self, acceptance: bool, observer_kind: str, observer_user: Optional[str]):
        self.acceptance, self.observer_kind, self.observer_user = acceptance, observer_kind, observer_user


EXIT_ACCEPTANCE_PASS, EXIT_BLOCKED_COMMITTER, EXIT_POLICY, EXIT_DIAGNOSTIC = 0, 4, 3, 10


def decide_run_mode(env) -> RunMode:
    """ACCEPTANCE hanya bila user observer dedicated (bukan root, bukan writer runtime). Tanpa itu: AcceptancePolicyError,
    kecuali S3A_DIAGNOSTIC_ALLOW_ROOT_OBSERVER=1 => mode DIAGNOSTIK (tidak pernah menghasilkan PASS acceptance)."""
    user, pwd = env.get("S3A_OBSERVER_USER"), env.get("S3A_OBSERVER_PASSWORD")
    if user and pwd:
        if user == env.get("MINIO_ROOT_USER"):
            raise AcceptancePolicyError("S3A_OBSERVER_USER tidak boleh sama dengan root")
        if user == env.get("MINIO_QUARANTINE_WRITER_USER"):
            raise AcceptancePolicyError("Observer TIDAK boleh memakai identitas writer runtime")
        return RunMode(True, "dedicated", user)
    if bool(user) != bool(pwd):
        raise AcceptancePolicyError("S3A_OBSERVER_USER dan S3A_OBSERVER_PASSWORD harus diset berpasangan")
    if env.get("S3A_REQUIRE_DEDICATED_OBSERVER") == "1":
        raise AcceptancePolicyError("S3A_REQUIRE_DEDICATED_OBSERVER=1 tetapi user observer dedicated tidak diset")
    if env.get("S3A_DIAGNOSTIC_ALLOW_ROOT_OBSERVER") == "1":
        return RunMode(False, "root-fallback", None)
    raise AcceptancePolicyError(
        "NOT ACCEPTANCE: observer dedicated least-privilege WAJIB (set S3A_OBSERVER_USER/S3A_OBSERVER_PASSWORD; lihat "
        "docs/PHASE2_ITER13_REMEDIATION.md). Eksperimen diagnostik disposable: S3A_DIAGNOSTIC_ALLOW_ROOT_OBSERVER=1 "
        "(hasilnya BUKAN acceptance dan exit code non-zero)."
    )


def final_verdict(mode: RunMode, committer_status: str) -> Tuple[int, str]:
    """(exit_code, label). Hanya ACCEPTANCE + class committer TERAMATI (OBSERVED_OK) yang bernilai PASS (exit 0)."""
    if not mode.acceptance:
        return EXIT_DIAGNOSTIC, "DIAGNOSTIC_NOT_ACCEPTANCE (observer root fallback; BUKAN bukti acceptance)"
    if committer_status != "OBSERVED_OK":
        return EXIT_BLOCKED_COMMITTER, f"BLOCKED_NOT_VERIFIED: class committer tidak teramati ({committer_status}); acceptance tidak dapat diklaim"
    return EXIT_ACCEPTANCE_PASS, "ACCEPTANCE_PASS"
