"""Unit test (tanpa Docker/pyspark/boto3) untuk tests/s3a_multipart_probe.py. Jalankan: python3 tests/test_s3a_multipart_probe.py"""
import os, sys, tempfile, time, unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import json, threading
from s3a_multipart_probe import (
    MultipartObserver, assert_multipart_started_before_failure, read_marker_time,
    HandshakeTimeout, list_all_multipart_uploads, worker_handshake_gate, write_marker,
    evaluate_committer_observation, assert_observer_least_privilege,
    AcceptancePolicyError, RunMode, decide_run_mode, final_verdict,
    S3A_FACTORY_FQCN, DIRECTORY_COMMITTER_FQCN,
)


class FakeS3:
    def __init__(self, script):
        self.script, self.calls = list(script), 0

    def list_multipart_uploads(self, Bucket, Prefix):
        self.calls += 1
        item = self.script[min(self.calls - 1, len(self.script) - 1)]
        if isinstance(item, Exception):
            raise item
        return {"Uploads": [{"Key": k, "UploadId": u} for k, u in item]}


def run_observer(script, hold=0.6):
    obs = MultipartObserver(FakeS3(script), "quarantine", "orders/x/", interval=0.02)
    obs.start(); time.sleep(hold); obs.stop()
    return obs


class ProbeTests(unittest.TestCase):
    def test_mpu_seen_before_marker_passes(self):
        obs = run_observer([[], [("k", "u1")]])
        marker = time.time() + 1  # failure terjadi SETELAH MPU terlihat
        self.assertEqual(assert_multipart_started_before_failure(obs, marker), [("k", "u1")])

    def test_mpu_only_after_marker_fails(self):
        marker = time.time() - 10  # failure "terjadi" sebelum MPU pertama terlihat
        obs = run_observer([[("k", "u1")]])
        with self.assertRaises(AssertionError):
            assert_multipart_started_before_failure(obs, marker)

    def test_no_mpu_at_all_fails(self):
        obs = run_observer([[]])
        with self.assertRaises(AssertionError) as cm:
            assert_multipart_started_before_failure(obs, time.time() + 1)
        self.assertIn("TIDAK ADA multipart upload", str(cm.exception))

    def test_observer_errors_invalidate_evidence(self):
        obs = run_observer([RuntimeError("AccessDenied")])
        with self.assertRaises(AssertionError) as cm:
            assert_multipart_started_before_failure(obs, time.time() + 1)
        self.assertIn("bukti tidak sah", str(cm.exception))

    def test_missing_marker_fails(self):
        obs = run_observer([[("k", "u1")]])
        with self.assertRaises(AssertionError):
            assert_multipart_started_before_failure(obs, None)

    def test_marker_reader(self):
        with tempfile.NamedTemporaryFile("w", delete=False) as fh:
            fh.write("1234.5\n")
        try:
            self.assertEqual(read_marker_time(fh.name), 1234.5)
        finally:
            os.unlink(fh.name)
        self.assertIsNone(read_marker_time("/nonexistent/marker"))


# ===================== ITER12: handshake deterministik, baseline, key/run ID, paginasi, least-privilege =====================
RUN = "20260101T000000Z_abcd1234"
PFX = f"orders/batch_id=batch_smoke_s3a/attempt_fail_{RUN}"
EXPECT = r"^" + PFX.replace("=", "=") .replace(".", r"\.") + r"/part-00000-[^/]+\.parquet$"
K0 = f"{PFX}/part-00000-uuid-c000.snappy.parquet"
K1 = f"{PFX}/part-00001-uuid-c000.snappy.parquet"


class TimedFakeS3:
    """MPU baru muncul setelah `delay` detik sejak start (mensimulasikan commitTask partisi 0)."""
    def __init__(self, uploads_after, delay=0.2, filter_prefix=True):
        self.t0, self.delay, self.uploads_after, self.filter_prefix = time.time(), delay, uploads_after, filter_prefix

    def list_multipart_uploads(self, Bucket, Prefix, **kw):
        ups = self.uploads_after if time.time() - self.t0 >= self.delay else []
        return {"Uploads": [{"Key": k, "UploadId": u} for k, u in ups if (k.startswith(Prefix) or not self.filter_prefix)]}


class PagedFakeS3:
    def __init__(self, pages, missing_marker=False):
        self.pages, self.calls, self.missing_marker = pages, [], missing_marker

    def list_multipart_uploads(self, **kw):
        self.calls.append(dict(kw)); i = len(self.calls) - 1; last = i == len(self.pages) - 1
        resp = {"Uploads": [{"Key": k, "UploadId": u} for k, u in self.pages[i]], "IsTruncated": not last}
        if not last and not self.missing_marker:
            resp.update(NextKeyMarker=self.pages[i][-1][0], NextUploadIdMarker=self.pages[i][-1][1])
        return resp


class FakeClientError(Exception):
    def __init__(self, code):
        super().__init__(code); self.response = {"Error": {"Code": code}}


def strict_observer(s3, tmp, baseline=None, run_id=RUN):
    return MultipartObserver(s3, "quarantine", PFX + "/", interval=0.02, baseline_ids=baseline, run_id=run_id,
                             confirm_path=os.path.join(tmp, "confirm.json"), expected_key_regex=EXPECT,
                             forbidden_key_regex=r"/part-00001-")


class Iter12Tests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="s3a_unit_")

    def test_pagination_collects_all_pages(self):
        s3 = PagedFakeS3([[("a", "1"), ("b", "2")], [("c", "3")], [("d", "4"), ("e", "5")]])
        ups = list_all_multipart_uploads(s3, "b", "p/")
        self.assertEqual([u["UploadId"] for u in ups], ["1", "2", "3", "4", "5"])
        self.assertEqual(s3.calls[1]["KeyMarker"], "b"); self.assertEqual(s3.calls[1]["UploadIdMarker"], "2")

    def test_truncated_without_marker_is_error(self):
        with self.assertRaises(RuntimeError):
            list_all_multipart_uploads(PagedFakeS3([[("a", "1")], [("b", "2")]], missing_marker=True), "b", "p/")

    def test_baseline_mpu_is_never_evidence_nor_confirms(self):
        obs = strict_observer(TimedFakeS3([(K0, "OLD-UPLOAD")], delay=0), self.tmp, baseline={"OLD-UPLOAD"})
        obs.start(); time.sleep(0.4); obs.stop()
        self.assertIn((K0, "OLD-UPLOAD"), obs.ignored_baseline)
        self.assertFalse(obs.expected_seen); self.assertIsNone(obs.confirmed_at)
        self.assertFalse(os.path.exists(os.path.join(self.tmp, "confirm.json")))
        with self.assertRaises(AssertionError):
            assert_multipart_started_before_failure(obs, time.time() + 1)

    def test_foreign_run_id_key_is_not_evidence(self):
        foreign = "orders/batch_id=batch_smoke_s3a/attempt_fail_20250101T000000Z_deadbeef/part-00000-x-c000.snappy.parquet"
        self.assertNotIn(RUN, foreign)
        obs = strict_observer(TimedFakeS3([(foreign, "U9")], delay=0, filter_prefix=False), self.tmp)
        obs.start(); time.sleep(0.3); obs.stop()
        self.assertTrue(obs.foreign); self.assertFalse(obs.expected_seen); self.assertIsNone(obs.confirmed_at)

    def test_only_partition1_mpu_does_not_confirm_and_is_forbidden(self):
        obs = strict_observer(TimedFakeS3([(K1, "U1")], delay=0), self.tmp)
        obs.start(); time.sleep(0.3); obs.stop()
        self.assertIsNone(obs.confirmed_at); self.assertTrue(obs.forbidden_seen)
        with self.assertRaises(AssertionError):
            assert_multipart_started_before_failure(obs, time.time() + 1)

    def test_partition0_mpu_confirms_and_writes_latch(self):
        obs = strict_observer(TimedFakeS3([(K0, "U0")], delay=0), self.tmp)
        obs.start(); self.assertTrue(obs.confirmed_event.wait(3)); obs.stop()
        with open(os.path.join(self.tmp, "confirm.json"), encoding="utf-8") as fh:
            data = json.load(fh)
        self.assertIn(f"{K0}#U0", data["uploads"])

    def test_partition1_mpu_before_marker_invalidates_evidence(self):
        obs = strict_observer(TimedFakeS3([(K0, "U0"), (K1, "U1")], delay=0), self.tmp)
        obs.start(); time.sleep(0.3); obs.stop()
        with self.assertRaises(AssertionError) as cm:
            assert_multipart_started_before_failure(obs, time.time() + 1)
        self.assertIn("belum commit", str(cm.exception))

    def test_confirm_after_marker_is_rejected(self):
        obs = strict_observer(TimedFakeS3([(K0, "U0")], delay=0), self.tmp)
        obs.start(); obs.confirmed_event.wait(3); obs.stop()
        with self.assertRaises(AssertionError):
            assert_multipart_started_before_failure(obs, obs.confirmed_at - 1)  # marker lebih awal dari konfirmasi / MPU

    def test_full_handshake_is_deterministic_without_sleep_sync(self):
        arm, confirm, marker = (os.path.join(self.tmp, n) for n in ("armed.json", "confirm.json", "marker.txt"))
        obs = strict_observer(TimedFakeS3([(K0, "U0")], delay=0.5), self.tmp)   # MPU baru muncul 0.5s SETELAH worker armed
        result = {}

        def worker():
            t = time.time()
            worker_handshake_gate(arm, confirm, timeout=10, poll=0.02)
            result["waited"] = time.time() - t
            write_marker(marker)
        th = threading.Thread(target=worker); obs.start(); th.start(); th.join(15); obs.stop()
        self.assertFalse(th.is_alive()); self.assertTrue(os.path.exists(arm))
        self.assertGreaterEqual(result["waited"], 0.4)            # worker BENAR-BENAR menunggu observer
        mt = read_marker_time(marker)
        self.assertGreater(mt, obs.confirmed_at)                  # marker (failure) setelah konfirmasi
        self.assertEqual(assert_multipart_started_before_failure(obs, mt), [(K0, "U0")])

    def test_handshake_timeout_when_observer_never_sees_mpu(self):
        arm, confirm = os.path.join(self.tmp, "armed.json"), os.path.join(self.tmp, "confirm.json")
        obs = strict_observer(TimedFakeS3([], delay=0), self.tmp)
        obs.start()
        with self.assertRaises(HandshakeTimeout) as cm:
            worker_handshake_gate(arm, confirm, timeout=0.6, poll=0.02)
        obs.stop()
        self.assertIn("HANDSHAKE_TIMEOUT", str(cm.exception)); self.assertTrue(os.path.exists(arm))
        self.assertFalse(os.path.exists(confirm))

    def test_committer_evaluation(self):
        self.assertEqual(evaluate_committer_observation(S3A_FACTORY_FQCN, DIRECTORY_COMMITTER_FQCN)[0], "OBSERVED_OK")
        self.assertEqual(evaluate_committer_observation(S3A_FACTORY_FQCN, None, "Py4JError")[0], "COMMITTER_UNOBSERVED")
        self.assertEqual(evaluate_committer_observation(S3A_FACTORY_FQCN, "org.apache.hadoop.fs.s3a.commit.magic.MagicS3GuardCommitter")[0], "OBSERVED_MISMATCH")
        self.assertEqual(evaluate_committer_observation("org.apache.hadoop.mapreduce.lib.output.FileOutputCommitterFactory", None)[0], "FACTORY_MISMATCH")
        self.assertEqual(evaluate_committer_observation(None, None)[0], "FACTORY_MISMATCH")

    def test_observer_least_privilege_pass_and_violations(self):
        class Denied:
            def __getattr__(self, name):
                def f(**kw):
                    if name == "list_multipart_uploads":
                        return {"Uploads": []}
                    raise FakeClientError("AccessDenied")
                return f
        rep = assert_observer_least_privilege(Denied(), "quarantine", PFX)
        self.assertEqual(rep["PutObject"], "AccessDenied"); self.assertEqual(rep["ListBucketMultipartUploads"], "Allowed")

        class CanPut(Denied):
            def put_object(self, **kw): return {}
        with self.assertRaises(AssertionError) as cm: assert_observer_least_privilege(CanPut(), "quarantine", PFX)
        self.assertIn("PutObject", str(cm.exception))

        class OtherCode(Denied):
            def get_object(self, **kw): raise FakeClientError("NoSuchKey")
        with self.assertRaises(AssertionError) as cm: assert_observer_least_privilege(OtherCode(), "quarantine", PFX)
        self.assertIn("GetObject", str(cm.exception))

        class CannotList(Denied):
            def list_multipart_uploads(self, **kw): raise FakeClientError("AccessDenied")
        with self.assertRaises(FakeClientError): assert_observer_least_privilege(CannotList(), "quarantine", PFX)



# ===================== ITER13: handshake DUA ARAH (arm -> confirm) & kebijakan acceptance =====================
def arm_observer(s3, tmp, arm_path):
    return MultipartObserver(s3, "quarantine", PFX + "/", interval=0.02, run_id=RUN,
                             confirm_path=os.path.join(tmp, "confirm.json"), arm_path=arm_path,
                             expected_key_regex=EXPECT, forbidden_key_regex=r"/part-00001-")


class Iter13HandshakeTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="s3a_unit13_")
        self.arm = os.path.join(self.tmp, "armed.json")

    def test_confirm_waits_for_worker_arm_even_if_mpu_already_visible(self):
        obs = arm_observer(TimedFakeS3([(K0, "U0")], delay=0), self.tmp, self.arm)   # MPU langsung terlihat
        obs.start(); time.sleep(0.4)
        self.assertIsNone(obs.confirmed_at, "observer TIDAK boleh mengonfirmasi sebelum worker armed")
        self.assertFalse(os.path.exists(os.path.join(self.tmp, "confirm.json")))
        t_arm = time.time()
        with open(self.arm, "w", encoding="utf-8") as fh:
            json.dump({"armed_at": t_arm}, fh)
        self.assertTrue(obs.confirmed_event.wait(3)); obs.stop()
        self.assertGreaterEqual(obs.confirmed_at, obs.armed_at)
        write_marker(os.path.join(self.tmp, "m.txt"))
        mt = read_marker_time(os.path.join(self.tmp, "m.txt"))
        self.assertEqual(assert_multipart_started_before_failure(obs, mt), [(K0, "U0")])

    def test_never_armed_never_confirms(self):
        obs = arm_observer(TimedFakeS3([(K0, "U0")], delay=0), self.tmp, self.arm)
        obs.start(); time.sleep(0.4); obs.stop()
        self.assertIsNone(obs.confirmed_at)
        with self.assertRaises(AssertionError):
            assert_multipart_started_before_failure(obs, time.time() + 1)

    def test_full_two_way_order_arm_confirm_marker(self):
        confirm, marker = os.path.join(self.tmp, "confirm.json"), os.path.join(self.tmp, "marker.txt")
        obs = arm_observer(TimedFakeS3([(K0, "U0")], delay=0.3), self.tmp, self.arm)
        th = threading.Thread(target=lambda: (worker_handshake_gate(self.arm, confirm, timeout=10, poll=0.02), write_marker(marker)))
        obs.start(); th.start(); th.join(15); obs.stop()
        self.assertFalse(th.is_alive())
        mt = read_marker_time(marker)
        self.assertLessEqual(obs.armed_at, obs.confirmed_at); self.assertLessEqual(obs.confirmed_at, mt)
        assert_multipart_started_before_failure(obs, mt)

    def test_malformed_arm_file_is_error_not_confirmation(self):
        with open(self.arm, "w", encoding="utf-8") as fh:
            fh.write("{not json")
        obs = arm_observer(TimedFakeS3([(K0, "U0")], delay=0), self.tmp, self.arm)
        obs.start(); time.sleep(0.3); obs.stop()
        self.assertIsNone(obs.confirmed_at); self.assertTrue(obs.errors)
        with self.assertRaises(AssertionError):
            assert_multipart_started_before_failure(obs, time.time() + 1)

    def test_armed_after_marker_or_confirm_before_arm_rejected(self):
        obs = arm_observer(TimedFakeS3([(K0, "U0")], delay=0), self.tmp, self.arm)
        obs.start(); time.sleep(0.15)
        with open(self.arm, "w", encoding="utf-8") as fh:
            json.dump({"armed_at": time.time()}, fh)
        obs.confirmed_event.wait(3); obs.stop()
        with self.assertRaises(AssertionError):
            assert_multipart_started_before_failure(obs, obs.armed_at - 0.001)       # marker lebih awal dari arm
        obs.confirmed_at = obs.armed_at - 1                                          # konfirmasi "sebelum" arm
        with self.assertRaises(AssertionError):
            assert_multipart_started_before_failure(obs, time.time() + 1)


BASE_ENV = {"MINIO_ROOT_USER": "rootu", "MINIO_QUARANTINE_WRITER_USER": "qwriter"}


class Iter13AcceptancePolicyTests(unittest.TestCase):
    def test_no_observer_is_policy_error(self):
        with self.assertRaises(AcceptancePolicyError) as cm:
            decide_run_mode(dict(BASE_ENV))
        self.assertIn("NOT ACCEPTANCE", str(cm.exception))

    def test_dedicated_observer_is_acceptance(self):
        m = decide_run_mode({**BASE_ENV, "S3A_OBSERVER_USER": "obs", "S3A_OBSERVER_PASSWORD": "x"})
        self.assertTrue(m.acceptance); self.assertEqual(m.observer_kind, "dedicated")

    def test_observer_equal_root_or_writer_rejected(self):
        for u in ("rootu", "qwriter"):
            with self.assertRaises(AcceptancePolicyError):
                decide_run_mode({**BASE_ENV, "S3A_OBSERVER_USER": u, "S3A_OBSERVER_PASSWORD": "x"})

    def test_half_configured_observer_rejected_even_in_diagnostic(self):
        for env in ({"S3A_OBSERVER_USER": "obs"}, {"S3A_OBSERVER_PASSWORD": "x"}):
            with self.assertRaises(AcceptancePolicyError):
                decide_run_mode({**BASE_ENV, **env, "S3A_DIAGNOSTIC_ALLOW_ROOT_OBSERVER": "1"})

    def test_root_fallback_only_diagnostic_never_pass(self):
        m = decide_run_mode({**BASE_ENV, "S3A_DIAGNOSTIC_ALLOW_ROOT_OBSERVER": "1"})
        self.assertFalse(m.acceptance)
        code, label = final_verdict(m, "OBSERVED_OK")
        self.assertNotEqual(code, 0); self.assertIn("NOT_ACCEPTANCE", label)

    def test_require_dedicated_flag_blocks_diagnostic(self):
        with self.assertRaises(AcceptancePolicyError):
            decide_run_mode({**BASE_ENV, "S3A_DIAGNOSTIC_ALLOW_ROOT_OBSERVER": "1", "S3A_REQUIRE_DEDICATED_OBSERVER": "1"})

    def test_diagnostic_flag_ignored_when_dedicated_present(self):
        m = decide_run_mode({**BASE_ENV, "S3A_OBSERVER_USER": "obs", "S3A_OBSERVER_PASSWORD": "x", "S3A_DIAGNOSTIC_ALLOW_ROOT_OBSERVER": "1"})
        self.assertTrue(m.acceptance)

    def test_acceptance_requires_observed_committer(self):
        m = RunMode(True, "dedicated", "obs")
        self.assertEqual(final_verdict(m, "OBSERVED_OK"), (0, "ACCEPTANCE_PASS"))
        for st in ("COMMITTER_UNOBSERVED", "NOT_OBSERVED", "OBSERVED_MISMATCH", "FACTORY_MISMATCH"):
            code, label = final_verdict(m, st)
            self.assertNotEqual(code, 0, st); self.assertIn("BLOCKED", label)


if __name__ == "__main__":
    unittest.main(verbosity=2)
