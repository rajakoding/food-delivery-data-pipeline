"""
PHASE 2 SMOKE TEST — Pengujian S3A Authentication (EnvironmentVariableCredentialsProvider),
S3A Directory Committer Parquet Write & Failure-Path Cleanup ke MinIO, serta Uji Positif/Negatif IAM Policy:
1. Pemisahan statement s3:GetBucketLocation dan s3:ListBucket (prefix orders/ only).
2. Penolakan eksplisit s3:ListBucketMultipartUploads di level bucket (orders/, outside_orders/, tanpa prefix).
3. Kontrak write-without-delete + bucket versioning pada quarantine (overwrite key mempertahankan versi historis
   tanpa DeleteObject; bukan S3 Object Lock/WORM).
4. Uji jalur kegagalan S3A (ISSUE-P1-02, ITER12): failure DISUNTIK PADA PARTISI KE-2 lewat HANDSHAKE DETERMINISTIK:
   partisi 1 menunggu observer mengonfirmasi MPU pending milik partisi 0 (key part-00000-*, run ID ini, di luar
   baseline pra-run) — tanpa sleep. Observer memakai identitas TERPISAH dari writer runtime (user observer
   least-privilege bila S3A_OBSERVER_USER/PASSWORD diset; selain itu fallback ke root DENGAN PERINGATAN).
   IAM writer TIDAK diperlebar. Dijalankan dengan fs.s3a.committer.abort.pending.uploads=false.
   Simulasi orphan (bagian C) hanya mensimulasikan upload yatim; ia TIDAK membuktikan aturan lifecycle 1 hari.
STATUS: belum pernah dijalankan pada stack nyata (butuh Docker + MinIO + pyspark). Lihat docs/PHASE2_ITER11_REMEDIATION.md.
"""
import os
import tempfile
import time
import uuid
from datetime import datetime, timezone
import boto3
from botocore.exceptions import ClientError
from pyspark.sql import SparkSession
from pyspark.sql.functions import col, udf
from pyspark.sql.types import StringType

import re

from s3a_multipart_probe import (
    AcceptancePolicyError,
    EXIT_POLICY,
    MultipartObserver,
    decide_run_mode,
    final_verdict,
    assert_multipart_started_before_failure,
    assert_observer_least_privilege,
    evaluate_committer_observation,
    list_all_multipart_uploads,
    read_marker_time,
)


def get_s3_client(access_key: str, secret_key: str):
    return boto3.client(
        "s3",
        endpoint_url=os.environ["MINIO_ENDPOINT"],
        aws_access_key_id=access_key,
        aws_secret_access_key=secret_key,
        region_name="us-east-1",
    )


def assert_access_denied(fn, description: str) -> None:
    try:
        fn()
        raise AssertionError(f"GAGAL: {description} seharusnya ditolak (AccessDenied)!")
    except ClientError as e:
        code = e.response["Error"]["Code"]
        assert code == "AccessDenied", f"Expected AccessDenied for {description}, got {code}"


def cleanup_smoke_prefix(s3_admin, bucket: str, prefix: str) -> None:
    # Batalkan seluruh multipart upload tertinggal di bawah prefix uji
    mpu_resp = s3_admin.list_multipart_uploads(Bucket=bucket, Prefix=prefix)
    for upload in mpu_resp.get("Uploads", []):
        s3_admin.abort_multipart_upload(
            Bucket=bucket, Key=upload["Key"], UploadId=upload["UploadId"]
        )

    # Hapus seluruh versi objek (penting untuk bucket quarantine yang mengaktifkan versioning)
    paginator = s3_admin.get_paginator("list_object_versions")
    for page in paginator.paginate(Bucket=bucket, Prefix=prefix):
        to_delete = []
        for ver in page.get("Versions", []):
            to_delete.append({"Key": ver["Key"], "VersionId": ver["VersionId"]})
        for dm in page.get("DeleteMarkers", []):
            to_delete.append({"Key": dm["Key"], "VersionId": dm["VersionId"]})
        if to_delete:
            s3_admin.delete_objects(Bucket=bucket, Delete={"Objects": to_delete})


def build_s3a_spark_session(app_name: str, abort_pending_uploads: bool = False) -> SparkSession:
    # local[2,1]: dua core (kedua partisi paralel; handshake yang menjamin urutan, bukan scheduling), tanpa retry task.
    return (
        SparkSession.builder.master("local[2,1]")
        .appName(app_name)
        .config("spark.driver.memory", "512m")
        .config("spark.sql.shuffle.partitions", "2")
        .config("spark.hadoop.fs.s3a.endpoint", os.environ["MINIO_ENDPOINT"])
        .config("spark.hadoop.fs.s3a.path.style.access", "true")
        .config("spark.hadoop.fs.s3a.connection.ssl.enabled", "false")
        .config("spark.hadoop.fs.s3a.impl", "org.apache.hadoop.fs.s3a.S3AFileSystem")
        .config(
            "spark.hadoop.fs.s3a.aws.credentials.provider",
            "com.amazonaws.auth.EnvironmentVariableCredentialsProvider",
        )
        .config(
            "spark.sql.sources.commitProtocolClass",
            "org.apache.spark.internal.io.cloud.PathOutputCommitProtocol",
        )
        .config(
            "spark.sql.parquet.output.committer.class",
            "org.apache.spark.internal.io.cloud.BindingParquetOutputCommitter",
        )
        .config(
            "spark.hadoop.mapreduce.outputcommitter.factory.scheme.s3a",
            "org.apache.hadoop.fs.s3a.commit.S3ACommitterFactory",
        )
        .config("spark.hadoop.fs.s3a.committer.name", "directory")
        .config("spark.hadoop.fs.s3a.committer.staging.conflict-mode", "fail")
        # ISSUE-P1-02: abort job tidak boleh bergantung pada s3:ListBucketMultipartUploads (ditolak IAM writer)
        .config("spark.hadoop.fs.s3a.committer.abort.pending.uploads", "true" if abort_pending_uploads else "false")
        .config("spark.hadoop.fs.s3a.buffer.dir", "/tmp/spark-s3a-buffer")
        .config("spark.hadoop.fs.s3a.committer.staging.tmp.path", "/tmp/spark-s3a-staging")
        .getOrCreate()
    )


def test_iam_boundaries(run_id: str) -> None:
    stream_user = os.environ["MINIO_STREAM_WRITER_USER"]
    stream_pwd = os.environ["MINIO_STREAM_WRITER_PASSWORD"]
    batch_user = os.environ["MINIO_BATCH_READER_USER"]
    batch_pwd = os.environ["MINIO_BATCH_READER_PASSWORD"]
    quar_user = os.environ["MINIO_QUARANTINE_WRITER_USER"]
    quar_pwd = os.environ["MINIO_QUARANTINE_WRITER_PASSWORD"]

    s3_stream = get_s3_client(stream_user, stream_pwd)
    s3_batch = get_s3_client(batch_user, batch_pwd)
    s3_quar = get_s3_client(quar_user, quar_pwd)

    bronze_test_key = f"orders/_phase2_smoke/{run_id}/test.json"
    bronze_mpu_key = f"orders/_phase2_smoke/{run_id}/mpu.bin"
    quar_test_key = f"orders/batch_id=smoke_{run_id}/attempt_run1/sample.txt"
    quar_mpu_key = f"orders/batch_id=smoke_{run_id}/attempt_run1/mpu.bin"

    # 1. Positif: spark_stream_writer dapat GetBucketLocation, ListPrefix orders/, PutObject, & object-level Multipart
    s3_stream.get_bucket_location(Bucket="bronze")
    s3_stream.list_objects_v2(Bucket="bronze", Prefix="orders/")
    s3_stream.put_object(Bucket="bronze", Key=bronze_test_key, Body=b'{"ok":true}')
    mpu = s3_stream.create_multipart_upload(Bucket="bronze", Key=bronze_mpu_key)
    part = s3_stream.upload_part(
        Bucket="bronze",
        Key=bronze_mpu_key,
        PartNumber=1,
        UploadId=mpu["UploadId"],
        Body=b"chunk_payload",
    )
    assert "ETag" in part
    s3_stream.abort_multipart_upload(
        Bucket="bronze", Key=bronze_mpu_key, UploadId=mpu["UploadId"]
    )
    print("[PASS] spark_stream_writer berhasil GetBucketLocation, ListPrefix, PutObject & object-level Multipart pada bronze/orders/")

    # 2. Negatif (ListBucketMultipartUploads ditolak sesuai kontrak least-privilege, plus lintas-bucket & luar prefix)
    assert_access_denied(
        lambda: s3_stream.list_multipart_uploads(Bucket="bronze", Prefix="orders/"),
        "spark_stream_writer ListBucketMultipartUploads pada bronze (orders/)",
    )
    assert_access_denied(
        lambda: s3_stream.list_multipart_uploads(Bucket="bronze", Prefix="outside_orders/"),
        "spark_stream_writer ListBucketMultipartUploads pada bronze (outside_orders/)",
    )
    assert_access_denied(
        lambda: s3_stream.list_multipart_uploads(Bucket="bronze"),
        "spark_stream_writer ListBucketMultipartUploads pada bronze (tanpa prefix)",
    )
    assert_access_denied(
        lambda: s3_stream.put_object(Bucket="quarantine", Key=f"orders/_phase2_smoke/{run_id}/illegal.json", Body=b"{}"),
        "spark_stream_writer PutObject ke quarantine",
    )
    assert_access_denied(
        lambda: s3_stream.list_objects_v2(Bucket="bronze"),
        "spark_stream_writer root listing pada bucket bronze",
    )
    assert_access_denied(
        lambda: s3_stream.list_objects_v2(Bucket="bronze", Prefix="outside_orders/"),
        "spark_stream_writer listing di luar prefix orders/ pada bronze",
    )
    assert_access_denied(
        lambda: s3_stream.put_object(Bucket="bronze", Key="outside_orders/illegal.json", Body=b"{}"),
        "spark_stream_writer PutObject di luar prefix orders/ pada bronze",
    )
    print("[PASS] spark_stream_writer ditolak (AccessDenied) pada ListBucketMultipartUploads, quarantine, root listing, & luar orders/")

    # 3. Positif: spark_batch_reader dapat GetBucketLocation, ListPrefix, & GetObject dari bronze/orders/
    s3_batch.get_bucket_location(Bucket="bronze")
    s3_batch.list_objects_v2(Bucket="bronze", Prefix="orders/")
    body = s3_batch.get_object(Bucket="bronze", Key=bronze_test_key)["Body"].read()
    assert body == b'{"ok":true}'
    print("[PASS] spark_batch_reader berhasil GetBucketLocation, ListPrefix & GetObject dari bronze/orders/")

    # 4. Negatif (lintas-bucket & intra-bucket): spark_batch_reader ditolak menulis, multipart, & root listing
    assert_access_denied(
        lambda: s3_batch.put_object(Bucket="bronze", Key=f"orders/_phase2_smoke/{run_id}/illegal.json", Body=b"{}"),
        "spark_batch_reader PutObject ke bronze/orders/",
    )
    assert_access_denied(
        lambda: s3_batch.create_multipart_upload(Bucket="bronze", Key=f"orders/_phase2_smoke/{run_id}/illegal_mpu.bin"),
        "spark_batch_reader CreateMultipartUpload ke bronze/orders/",
    )
    assert_access_denied(
        lambda: s3_batch.list_objects_v2(Bucket="bronze"),
        "spark_batch_reader root listing pada bucket bronze",
    )
    assert_access_denied(
        lambda: s3_batch.get_object(Bucket="bronze", Key="outside_orders/secret.json"),
        "spark_batch_reader GetObject di luar prefix orders/ pada bronze",
    )
    print("[PASS] spark_batch_reader ditolak (AccessDenied) pada PutObject, Multipart, root listing, & luar orders/")

    # 5. Positif: spark_quarantine_writer dapat GetBucketLocation, ListPrefix, PutObject & object-level Multipart di quarantine/orders/
    s3_quar.get_bucket_location(Bucket="quarantine")
    s3_quar.list_objects_v2(Bucket="quarantine", Prefix="orders/")
    put_v1 = s3_quar.put_object(
        Bucket="quarantine",
        Key=quar_test_key,
        Body=b"rejected_sample_v1",
    )
    q_mpu = s3_quar.create_multipart_upload(Bucket="quarantine", Key=quar_mpu_key)
    s3_quar.abort_multipart_upload(
        Bucket="quarantine",
        Key=quar_mpu_key,
        UploadId=q_mpu["UploadId"],
    )
    print("[PASS] spark_quarantine_writer berhasil GetBucketLocation, ListPrefix, PutObject & object-level Multipart pada quarantine/orders/")

    # 6. Uji Overwrite & Version Preservation pada quarantine (write-without-delete + bucket versioning; bukan Object Lock/WORM)
    put_v2 = s3_quar.put_object(
        Bucket="quarantine",
        Key=quar_test_key,
        Body=b"rejected_sample_v2_overwrite",
    )
    assert put_v1.get("VersionId") and put_v2.get("VersionId")
    assert put_v1["VersionId"] != put_v2["VersionId"], "Bucket quarantine wajib mempertahankan VersionId berbeda saat overwrite"
    v1_body = s3_quar.get_object(Bucket="quarantine", Key=quar_test_key, VersionId=put_v1["VersionId"])["Body"].read()
    assert v1_body == b"rejected_sample_v1", "Versi pertama objek quarantine wajib tetap dapat dipulihkan"
    print("[PASS] Kontrak version-preserving quarantine terverifikasi: PutObject ulang menghasilkan versi baru tanpa menghapus versi sebelumnya")

    # 7. Negatif: spark_quarantine_writer DITOLAK menghapus objek, ListBucketMultipartUploads, akses bronze, & luar prefix
    assert_access_denied(
        lambda: s3_quar.delete_object(Bucket="quarantine", Key=quar_test_key),
        "spark_quarantine_writer DeleteObject pada quarantine",
    )
    assert_access_denied(
        lambda: s3_quar.list_multipart_uploads(Bucket="quarantine", Prefix="orders/"),
        "spark_quarantine_writer ListBucketMultipartUploads pada quarantine (orders/)",
    )
    assert_access_denied(
        lambda: s3_quar.list_multipart_uploads(Bucket="quarantine", Prefix="outside_orders/"),
        "spark_quarantine_writer ListBucketMultipartUploads pada quarantine (outside_orders/)",
    )
    assert_access_denied(
        lambda: s3_quar.list_multipart_uploads(Bucket="quarantine"),
        "spark_quarantine_writer ListBucketMultipartUploads pada quarantine (tanpa prefix)",
    )
    assert_access_denied(
        lambda: s3_quar.get_object(Bucket="bronze", Key=bronze_test_key),
        "spark_quarantine_writer GetObject ke bronze",
    )
    assert_access_denied(
        lambda: s3_quar.list_objects_v2(Bucket="quarantine"),
        "spark_quarantine_writer root listing pada quarantine",
    )
    assert_access_denied(
        lambda: s3_quar.put_object(Bucket="quarantine", Key="outside_orders/illegal.json", Body=b"{}"),
        "spark_quarantine_writer PutObject di luar prefix orders/ pada quarantine",
    )
    print("[PASS] spark_quarantine_writer ditolak (AccessDenied) pada DeleteObject, ListBucketMultipartUploads, bronze, root listing, & luar orders/")


def make_observer_client(s3_admin, mode):
    """ITER13: acceptance WAJIB user observer dedicated (kebijakan di decide_run_mode). Root hanya untuk mode DIAGNOSTIK."""
    if mode.observer_kind == "dedicated":
        return get_s3_client(mode.observer_user, os.environ["S3A_OBSERVER_PASSWORD"]), f"dedicated:{mode.observer_user}"
    print("[DIAGNOSTIC — NOT ACCEPTANCE] Observer memakai identitas ROOT (S3A_DIAGNOSTIC_ALLOW_ROOT_OBSERVER=1). "
          "Hasil run ini TIDAK boleh dilaporkan sebagai PASS acceptance.")
    return s3_admin, "ADMIN-FALLBACK"


def observe_committer(spark, uri: str):
    """Amati class factory & committer lewat JVM. Kegagalan mengamati class committer TIDAK fatal (dilaporkan), factory fatal."""
    jvm = spark._jvm
    conf = spark.sparkContext._jsc.hadoopConfiguration()
    path = jvm.org.apache.hadoop.fs.Path(uri)
    factory = jvm.org.apache.hadoop.mapreduce.lib.output.PathOutputCommitterFactory.getCommitterFactory(path, conf)
    factory_cls = str(factory.getClass().getName())
    committer_cls, note = None, ""
    try:
        ctx = jvm.org.apache.hadoop.mapreduce.task.TaskAttemptContextImpl(conf, jvm.org.apache.hadoop.mapreduce.TaskAttemptID())
        committer_cls = str(factory.createOutputCommitter(path, ctx).getClass().getName())
    except Exception as exc:  # noqa: BLE001
        note = f"{type(exc).__name__}"
    return evaluate_committer_observation(factory_cls, committer_cls, note)


def exception_chain(exc: BaseException, limit: int = 6):
    chain, seen = [], set()
    while exc is not None and id(exc) not in seen and len(chain) < limit:
        seen.add(id(exc))
        chain.append(f"{type(exc).__name__}: {str(exc)[:400]}")
        exc = exc.__cause__ or exc.__context__
    return chain


def test_spark_s3a_directory_committer_and_failure_cleanup(run_id: str, s3_admin, mode) -> str:
    os.environ["AWS_ACCESS_KEY_ID"] = os.environ["MINIO_QUARANTINE_WRITER_USER"]
    os.environ["AWS_SECRET_ACCESS_KEY"] = os.environ["MINIO_QUARANTINE_WRITER_PASSWORD"]

    s3_quar = get_s3_client(
        os.environ["MINIO_QUARANTINE_WRITER_USER"],
        os.environ["MINIO_QUARANTINE_WRITER_PASSWORD"],
    )

    spark = build_s3a_spark_session(f"Phase2-S3A-Directory-Committer-{run_id}", abort_pending_uploads=False)
    success_prefix = f"orders/batch_id=batch_smoke_s3a/attempt_{run_id}"
    failed_prefix = f"orders/batch_id=batch_smoke_s3a/attempt_fail_{run_id}"
    target_uri = f"s3a://quarantine/{success_prefix}"
    failed_uri = f"s3a://quarantine/{failed_prefix}"
    hs_dir = tempfile.mkdtemp(prefix=f"s3a_hs_{run_id}_")
    marker_path = os.path.join(hs_dir, "marker.txt")
    arm_path = os.path.join(hs_dir, "task1_armed.json")
    confirm_path = os.path.join(hs_dir, "observer_confirmed.json")
    handshake_timeout = 120.0
    s3_observer, observer_identity = make_observer_client(s3_admin, mode)
    committer_status = "NOT_OBSERVED"

    try:
        # Pastikan konfigurasi efektif benar-benar fs.s3a.committer.abort.pending.uploads=false
        effective = spark.sparkContext._jsc.hadoopConfiguration().get("fs.s3a.committer.abort.pending.uploads")
        assert effective == "false", f"abort.pending.uploads efektif harus 'false', aktual: {effective!r}"
        print("[PASS] Konfigurasi efektif fs.s3a.committer.abort.pending.uploads=false")
        status, msg = observe_committer(spark, target_uri)
        assert status in ("OBSERVED_OK", "COMMITTER_UNOBSERVED"), f"Committer tidak sesuai desain: {status}: {msg}"
        committer_status = status
        print(f"[{'PASS' if status == 'OBSERVED_OK' else 'WARN'}] Observasi committer ({status}): {msg}")

        # A. Jalur Sukses: Directory Committer write + read-back Parquet
        df = spark.createDataFrame(
            [(f"evt_smoke_{run_id}", "batch_smoke_s3a", "INVALID_RANGE")],
            ["event_id", "batch_id", "anomaly_category"],
        )
        df.write.mode("errorifexists").parquet(target_uri)

        read_back = spark.read.parquet(target_uri).collect()
        assert len(read_back) == 1 and read_back[0]["event_id"] == f"evt_smoke_{run_id}"
        print(f"[PASS] Spark S3A Directory Committer berhasil menulis & membaca kembali Parquet: {target_uri}")

        # B. Jalur Kegagalan dengan HANDSHAKE deterministik (tanpa sleep sebagai sinkronisasi):
        #    partisi 0 commitTask => MPU pending; partisi 1 menunggu konfirmasi observer lalu gagal.
        spark.sparkContext.addPyFile(os.path.join(os.path.dirname(os.path.abspath(__file__)), "s3a_multipart_probe.py"))

        @udf(returnType=StringType())
        def fail_on_trigger(val: str) -> str:
            if val == "TRIGGER_FAIL":
                from s3a_multipart_probe import worker_handshake_gate, write_marker
                worker_handshake_gate(arm_path, confirm_path, handshake_timeout)  # HandshakeTimeout bila observer tak mengonfirmasi
                write_marker(marker_path)
                raise RuntimeError("Simulated Spark task failure during S3A commit")
            time.sleep(1.0)
            return val

        rdd = spark.sparkContext.parallelize([("OK_ROW",), ("TRIGGER_FAIL",)], 2)
        df_fail = spark.createDataFrame(rdd, ["marker"]).withColumn("checked", fail_on_trigger(col("marker")))

        # Verifikasi least-privilege identitas observer (hanya bila user khusus dipakai) & baseline MPU pra-run
        if observer_identity.startswith("dedicated:"):
            report = assert_observer_least_privilege(s3_observer, "quarantine", failed_prefix)
            print(f"[PASS] Observer {observer_identity} least-privilege: {report}")
        assert list_all_multipart_uploads(s3_observer, "quarantine", failed_prefix + "/") == [], \
            "Baseline MPU pada prefix run ini harus kosong sebelum failure injection"
        namespace_baseline = list_all_multipart_uploads(s3_observer, "quarantine", "orders/batch_id=batch_smoke_s3a/")
        baseline_ids = {u["UploadId"] for u in namespace_baseline}
        print(f"[INFO] Baseline MPU namespace smoke (pra-run, dikecualikan dari bukti): {len(baseline_ids)}")

        observer = MultipartObserver(
            s3_observer, "quarantine", failed_prefix + "/",
            baseline_ids=baseline_ids, run_id=run_id, confirm_path=confirm_path, arm_path=arm_path,
            expected_key_regex=r"^" + re.escape(failed_prefix) + r"/part-00000-[^/]+\.parquet$",
            forbidden_key_regex=r"/part-00001-",
        )
        observer.start()
        raised = None
        try:
            df_fail.write.mode("errorifexists").parquet(failed_uri)
        except Exception as exc:  # noqa: BLE001 — diperiksa ketat di bawah
            raised = exc
        finally:
            observer.stop()

        assert raised is not None, "Spark job seharusnya gagal akibat simulated task exception!"
        chain = exception_chain(raised)
        full_text = str(raised) + " ".join(chain)
        if "HANDSHAKE_TIMEOUT" in full_text:
            print(f"[DIAG-HS] polls={observer.polls} errors={observer.errors} first_seen={observer.first_seen} "
                  f"expected_seen={observer.expected_seen} foreign={observer.foreign} "
                  f"armed_at={observer.armed_at} confirmed_at={observer.confirmed_at}")
        assert "HANDSHAKE_TIMEOUT" not in full_text, f"Handshake observer timeout (bukan failure yang disuntik): {chain}"
        assert "Simulated Spark task failure" in full_text, f"Job gagal bukan karena failure yang disuntik: {chain}"
        print(f"[INFO] Rantai penyebab exception: {chain}")
        marker_time = read_marker_time(marker_path)
        started = assert_multipart_started_before_failure(observer, marker_time)
        print(f"[PASS] Handshake deterministik: MPU part-00000 run {run_id} terlihat SEBELUM failure ({len(started)} upload; "
              f"observer={observer_identity}; foreign={len(observer.foreign)}; baseline_diabaikan={len(observer.ignored_baseline)})")

        # Setelah abort: upload yang tadi terlihat harus sudah di-abort (via pendingset), 0 MPU & 0 objek tersisa.
        seen_ids = {uid for (_k, uid) in started}
        deadline = time.time() + 30
        while True:
            pending_after_fail = list_all_multipart_uploads(s3_admin, "quarantine", failed_prefix)
            if not pending_after_fail or time.time() > deadline:
                break
            time.sleep(1)
        leftover_seen = [u for u in pending_after_fail if u["UploadId"] in seen_ids]
        assert not leftover_seen, f"MPU yang terbukti dimulai tidak di-abort setelah job gagal: {leftover_seen}"
        assert len(pending_after_fail) == 0, f"Ditemukan multipart upload tertinggal: {pending_after_fail}"
        committed_after_fail = s3_admin.list_objects_v2(
            Bucket="quarantine", Prefix=failed_prefix
        ).get("Contents", [])
        assert len(committed_after_fail) == 0, f"Ditemukan objek parsial committed: {committed_after_fail}"
        print("[PASS] Setelah job gagal (abort.pending.uploads=false): 0 MPU tertinggal & 0 objek committed, tanpa ListBucketMultipartUploads writer")

        # C. Simulasi Crash Mendadak (UploadId hilang di memori) & Verifikasi Mekanisme Cleanup Lifecycle/Admin
        orphan_key = f"{failed_prefix}/orphaned_crash_part.parquet"
        orphan_mpu = s3_quar.create_multipart_upload(Bucket="quarantine", Key=orphan_key)
        s3_quar.upload_part(
            Bucket="quarantine",
            Key=orphan_key,
            PartNumber=1,
            UploadId=orphan_mpu["UploadId"],
            Body=b"uncommitted_crash_bytes",
        )
        # Writer terbatas ditolak melakukan list_multipart_uploads (sesuai kontrak least privilege)
        assert_access_denied(
            lambda: s3_quar.list_multipart_uploads(Bucket="quarantine", Prefix=failed_prefix),
            "spark_quarantine_writer mendeteksi orphan upload via ListBucketMultipartUploads",
        )
        # Admin / aturan S3 Lifecycle (AbortIncompleteMultipartUpload) mendeteksi & membersihkan upload tertinggal
        detected = s3_admin.list_multipart_uploads(
            Bucket="quarantine", Prefix=failed_prefix
        ).get("Uploads", [])
        assert any(u["UploadId"] == orphan_mpu["UploadId"] for u in detected)
        for u in detected:
            s3_admin.abort_multipart_upload(
                Bucket="quarantine", Key=u["Key"], UploadId=u["UploadId"]
            )
        remaining = s3_admin.list_multipart_uploads(
            Bucket="quarantine", Prefix=failed_prefix
        ).get("Uploads", [])
        assert len(remaining) == 0, "Orphan multipart upload gagal dibersihkan!"
        print("[PASS] Simulasi orphan multipart upload akibat crash terdeteksi & dibersihkan (0 pending uploads tersisa)")
        return committer_status
    finally:
        spark.stop()
        import shutil
        shutil.rmtree(hs_dir, ignore_errors=True)


if __name__ == "__main__":
    import sys
    try:
        run_mode = decide_run_mode(os.environ)
    except AcceptancePolicyError as exc:
        print(f"[POLICY] {exc}")
        sys.exit(EXIT_POLICY)
    run_id = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%S") + "Z_" + uuid.uuid4().hex[:8]
    print(f"=== Memulai Pengujian S3A & MinIO IAM (run_id={run_id}; mode={'ACCEPTANCE' if run_mode.acceptance else 'DIAGNOSTIC'}) ===")
    s3_admin = get_s3_client(os.environ["MINIO_ROOT_USER"], os.environ["MINIO_ROOT_PASSWORD"])
    exit_code, label = 1, "FAIL"
    try:
        test_iam_boundaries(run_id)
        committer_status = test_spark_s3a_directory_committer_and_failure_cleanup(run_id, s3_admin, run_mode)
        exit_code, label = final_verdict(run_mode, committer_status)
        banner = "=== SELURUH PENGUJIAN S3A & MINIO IAM LULUS (ACCEPTANCE) ===" if exit_code == 0 else f"=== TIDAK ADA PASS ACCEPTANCE: {label} ==="
        print(banner)
        print(f"S3A_RESULT={label.split(' ')[0].rstrip(':')}")
    finally:
        cleanup_smoke_prefix(s3_admin, "bronze", f"orders/_phase2_smoke/{run_id}/")
        cleanup_smoke_prefix(s3_admin, "quarantine", f"orders/batch_id=smoke_{run_id}/")
        cleanup_smoke_prefix(s3_admin, "quarantine", f"orders/batch_id=batch_smoke_s3a/attempt_{run_id}/")
        cleanup_smoke_prefix(s3_admin, "quarantine", f"orders/batch_id=batch_smoke_s3a/attempt_fail_{run_id}/")
    sys.exit(exit_code)
