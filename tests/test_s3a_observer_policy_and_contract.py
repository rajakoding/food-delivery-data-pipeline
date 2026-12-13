"""
Tes statis (tanpa Docker/pyspark): kontrak desain ITER12 untuk ISSUE-P1-02.
 - fixture policy observer = satu action (ListBucketMultipartUploads), satu bucket, TANPA wildcard, di LUAR minio/policies/
 - IAM runtime TIDAK dilonggarkan: tidak ada policy di minio/policies/ yang memuat ListBucketMultipartUploads;
   minio/init_minio.sh tidak menyediakan user observer di stack.
 - tests/phase2_s3a_iam_test.py: handshake (tanpa sleep di UDF), local[2,1], observer terpisah dari writer runtime,
   observer diberi baseline/run_id/key regex/confirm_path, class committer diobservasi.
Jalankan: python3 tests/test_s3a_observer_policy_and_contract.py
"""
import ast, glob, json, os, unittest

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
S3A_TEST = os.path.join(ROOT, "tests", "phase2_s3a_iam_test.py")


def load_tree():
    with open(S3A_TEST, encoding="utf-8") as fh:
        src = fh.read()
    return src, ast.parse(src)


def calls_named(node, name):
    return [n for n in ast.walk(node) if isinstance(n, ast.Call)
            and ((isinstance(n.func, ast.Name) and n.func.id == name) or (isinstance(n.func, ast.Attribute) and n.func.attr == name))]


class PolicyTests(unittest.TestCase):
    def test_observer_policy_is_minimal(self):
        with open(os.path.join(ROOT, "tests", "fixtures", "s3a_observer_policy.json"), encoding="utf-8") as fh:
            pol = json.load(fh)
        self.assertEqual(len(pol["Statement"]), 1)
        st = pol["Statement"][0]
        self.assertEqual(st["Effect"], "Allow")
        self.assertEqual(st["Action"], ["s3:ListBucketMultipartUploads"])
        self.assertEqual(st["Resource"], ["arn:aws:s3:::quarantine"])
        self.assertNotIn("*", json.dumps(st["Action"]))

    def test_runtime_policies_not_loosened(self):
        pols = glob.glob(os.path.join(ROOT, "minio", "policies", "*.json"))
        self.assertGreaterEqual(len(pols), 3)
        for p in pols:
            with open(p, encoding="utf-8") as fh:
                self.assertNotIn("ListBucketMultipartUploads", fh.read(), f"{p} tidak boleh memuat ListBucketMultipartUploads")
        self.assertFalse(os.path.exists(os.path.join(ROOT, "minio", "policies", "s3a_observer_policy.json")))

    def test_stack_does_not_provision_observer(self):
        for rel in ("minio/init_minio.sh", "docker-compose.yml", ".env.example"):
            with open(os.path.join(ROOT, rel), encoding="utf-8") as fh:
                txt = fh.read()
            self.assertNotIn("S3A_OBSERVER", txt, rel)
            self.assertNotIn("s3a-test-observer", txt, rel)


class ContractTests(unittest.TestCase):
    def setUp(self):
        self.src, self.tree = load_tree()

    def udf_fn(self):
        fns = [n for n in ast.walk(self.tree) if isinstance(n, ast.FunctionDef) and n.name == "fail_on_trigger"]
        self.assertEqual(len(fns), 1, "fungsi UDF fail_on_trigger harus tepat satu")
        return fns[0]

    def test_udf_uses_handshake_and_no_sleep(self):
        fn = self.udf_fn()
        self.assertTrue(calls_named(fn, "worker_handshake_gate"), "UDF harus memanggil worker_handshake_gate")
        self.assertTrue(calls_named(fn, "write_marker"))
        self.assertFalse(calls_named(fn, "sleep"), "UDF TIDAK boleh memakai sleep sebagai sinkronisasi")
        self.assertNotIn("hold_seconds", self.src)

    def test_two_cores_and_pyfile(self):
        self.assertIn('"local[2,1]"', self.src)
        self.assertNotIn('"local[1,1]"', self.src)
        self.assertTrue(calls_named(self.tree, "addPyFile"))

    def test_abort_pending_uploads_false(self):
        self.assertTrue(any(kw.arg == "abort_pending_uploads" and isinstance(kw.value, ast.Constant) and kw.value.value is False
                            for c in calls_named(self.tree, "build_s3a_spark_session") for kw in c.keywords))
        self.assertIn("fs.s3a.committer.abort.pending.uploads", self.src)

    def test_observer_is_separate_and_bound_to_run_and_key(self):
        ctor = [c for c in calls_named(self.tree, "MultipartObserver") if isinstance(c.func, ast.Name)]
        self.assertEqual(len(ctor), 1)
        c = ctor[0]
        self.assertIsInstance(c.args[0], ast.Name)
        self.assertEqual(c.args[0].id, "s3_observer", "observer harus memakai klien s3_observer (bukan s3_quar writer / root langsung)")
        kws = {k.arg for k in c.keywords}
        for need in ("baseline_ids", "run_id", "confirm_path", "arm_path", "expected_key_regex", "forbidden_key_regex"):
            self.assertIn(need, kws)
        self.assertIn("part-00000-", self.src)
        self.assertIn("MINIO_QUARANTINE_WRITER_USER", self.src)
        with open(os.path.join(ROOT, "tests", "s3a_multipart_probe.py"), encoding="utf-8") as fh:
            self.assertIn("TIDAK boleh memakai identitas writer runtime", fh.read())

    def test_acceptance_policy_wired_and_root_fallback_not_pass(self):
        # kebijakan acceptance dipakai di entry point; exit code ditentukan final_verdict; tidak ada fallback ke s3_admin tanpa mode
        self.assertTrue(calls_named(self.tree, "decide_run_mode"))
        self.assertTrue(calls_named(self.tree, "final_verdict"))
        self.assertTrue(calls_named(self.tree, "exit"), "entry point harus memanggil sys.exit(exit_code)")
        fn = [n for n in ast.walk(self.tree) if isinstance(n, ast.FunctionDef) and n.name == "make_observer_client"][0]
        self.assertEqual([a.arg for a in fn.args.args], ["s3_admin", "mode"])
        self.assertIn("mode.observer_kind", ast.unparse(fn))
        self.assertNotIn("S3A_REQUIRE_DEDICATED_OBSERVER", self.src, "kebijakan hanya di decide_run_mode")
        self.assertIn("DIAGNOSTIC", ast.unparse(fn))
        src_obs = [c for c in calls_named(self.tree, "MultipartObserver") if isinstance(c.func, ast.Name)][0]
        self.assertEqual(src_obs.args[0].id, "s3_observer")
        self.assertIn("committer_status", self.src)

    def test_no_unreachable_code_after_return_in_s3a_flow(self):
        """Regresi ITER13: `return` tidak boleh ditempatkan sebelum bagian C (simulasi orphan) -> kode mati."""
        fn = [n for n in ast.walk(self.tree) if isinstance(n, ast.FunctionDef)
              and n.name == "test_spark_s3a_directory_committer_and_failure_cleanup"][0]
        def check(body):
            for i, st in enumerate(body[:-1]):
                self.assertNotIsInstance(st, (ast.Return, ast.Raise), f"kode tak terjangkau setelah baris {st.lineno}")
            for st in body:
                for attr in ("body", "orelse", "finalbody"):
                    sub = getattr(st, attr, None)
                    if isinstance(sub, list) and sub and isinstance(sub[0], ast.stmt):
                        check(sub)
        check(fn.body)
        self.assertIn("orphaned_crash_part.parquet", self.src, "bagian C (simulasi orphan) harus tetap ada")
        returns = [n for n in ast.walk(fn) if isinstance(n, ast.Return) and isinstance(n.value, ast.Name) and n.value.id == "committer_status"]
        self.assertEqual(len(returns), 1, "tepat satu return (di akhir blok try) yang mengembalikan committer_status")

    def test_committer_observed_and_causes_checked(self):
        self.assertTrue(calls_named(self.tree, "observe_committer"))
        self.assertTrue(calls_named(self.tree, "evaluate_committer_observation"))
        self.assertIn("HANDSHAKE_TIMEOUT", self.src)
        self.assertIn("Simulated Spark task failure", self.src)
        self.assertTrue(calls_named(self.tree, "assert_multipart_started_before_failure"))


if __name__ == "__main__":
    unittest.main(verbosity=2)
