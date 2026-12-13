"""
Synthetic food-delivery order generator -> Apache Kafka.

Mode:
  phase2-stub       hanya menulis manifest kosong (dipakai smoke test Phase 2)
  stream            event valid terus-menerus (--count 0 = sampai Ctrl+C)
  dq-test           1.000 record: 850 valid, 150 anomali terukur
  schema-edge-test  20 record dengan skema rusak

batch_id dan pipeline_mode dikirim sebagai Kafka header, sehingga tetap terbaca
walaupun payload bukan JSON yang valid.
"""
import argparse
import json
import os
import random
import re
import signal
import time
import uuid
from collections import Counter
from datetime import datetime, timezone
from pathlib import Path

BATCH_ID_PATTERN = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_.-]{0,63}$")

# Master data: harus sama dengan isi tabel dimensi di schema gold.
RESTAURANT_IDS = [f"RST-{i:03d}" for i in range(1, 21)]
ZONE_IDS = [f"ZONE-{i:02d}" for i in range(1, 6)]
DRIVER_IDS = [f"DRV-{i:03d}" for i in range(1, 31)]

DQ_PLAN = {
    "VALID": 850,
    "MISSING_VALUE": 30,
    "INVALID_RANGE": 30,
    "INVALID_DOMAIN": 30,
    "DUPLICATE_RECORD": 40,
    "INVALID_SCHEMA": 20,
}

RUNNING = True


def validate_batch_id(batch_id: str) -> str:
    if not BATCH_ID_PATTERN.match(batch_id) or ".." in batch_id:
        raise ValueError(
            f"batch_id tidak valid ('{batch_id}'). Wajib cocok dengan pola ^[A-Za-z0-9][A-Za-z0-9_.-]{{0,63}}$ tanpa '..'."
        )
    return batch_id


def write_manifest(shared_dir: str, batch_id: str, payload: dict) -> Path:
    safe_batch_id = validate_batch_id(batch_id)
    base_dir = Path(shared_dir).resolve()
    manifests_dir = (base_dir / "manifests").resolve()
    manifests_dir.mkdir(parents=True, exist_ok=True)

    target_path = (manifests_dir / f"manifest_{safe_batch_id}.json").resolve()
    if target_path.parent != manifests_dir:
        raise ValueError("Path traversal terdeteksi pada target manifest.")

    unique_suffix = f"{os.getpid()}.{uuid.uuid4().hex[:8]}"
    tmp_path = manifests_dir / f".manifest_{safe_batch_id}.{unique_suffix}.tmp"
    try:
        with open(tmp_path, "w", encoding="utf-8") as f:
            json.dump(payload, f, indent=2)
            f.flush()
            os.fsync(f.fileno())
        os.replace(tmp_path, target_path)
    except Exception:
        tmp_path.unlink(missing_ok=True)
        raise
    return target_path


def write_stub_manifest(shared_dir: str, batch_id: str, mode: str) -> Path:
    return write_manifest(shared_dir, batch_id, {
        "batch_id": validate_batch_id(batch_id),
        "pipeline_mode": mode,
        "status": "PHASE2_STUB_ONLY",
        "kafka_events_produced": 0,
        "expected_total_records": 0,
        "expected_non_null_event_ids": 0,
        "expected_records": [],
        "generated_at_utc": datetime.now(timezone.utc).isoformat(),
    })


def make_order() -> dict:
    status = random.choices(["CREATED", "DELIVERED", "CANCELLED"], weights=[35, 55, 10])[0]
    delivered = status == "DELIVERED"
    return {
        "event_id": str(uuid.uuid4()),
        "order_id": f"ORD-{uuid.uuid4().hex[:12]}",
        "user_id": f"USR-{random.randint(1, 500):04d}",
        "restaurant_id": random.choice(RESTAURANT_IDS),
        "driver_id": random.choice(DRIVER_IDS) if delivered else None,
        "zone_id": random.choice(ZONE_IDS),
        "order_status": status,
        "subtotal_idr": random.randrange(15_000, 250_000, 500),
        "delivery_fee_idr": random.randrange(5_000, 30_000, 500),
        "driver_rating": random.choice([3.0, 3.5, 4.0, 4.5, 5.0]) if delivered else None,
        "event_timestamp": datetime.now(timezone.utc).isoformat(),
    }


def make_anomaly(category: str) -> dict:
    order = make_order()
    if category == "MISSING_VALUE":
        order[random.choice(["order_id", "user_id", "restaurant_id", "zone_id"])] = None
    elif category == "INVALID_RANGE":
        field = random.choice(["subtotal_idr", "delivery_fee_idr", "driver_rating"])
        order[field] = 9.0 if field == "driver_rating" else -5000
    elif category == "INVALID_DOMAIN":
        if random.random() < 0.5:
            order["order_status"] = "UNKNOWN_STATUS"
        else:
            order["zone_id"] = "ZONE-99"
    else:
        raise ValueError(category)
    return order


def make_broken(variant: int) -> bytes:
    order = make_order()
    kind = variant % 5
    if kind == 0:  # JSON terpotong
        return json.dumps(order)[:40].encode()
    if kind == 1:  # bukan object
        return json.dumps([order]).encode()
    if kind == 2:  # field hilang
        del order["event_id"]
    elif kind == 3:  # tipe salah
        order["subtotal_idr"] = "seratus ribu"
    else:  # field tak dikenal
        order["unexpected_field"] = True
    return json.dumps(order).encode()


def encode(order: dict) -> bytes:
    return json.dumps(order).encode()


def build_records(mode: str) -> list:
    """Mengembalikan list (kategori, event_id atau None, payload bytes)."""
    if mode == "schema-edge-test":
        records = []
        for i in range(20):
            payload = make_broken(i)
            event_id = None
            try:
                parsed = json.loads(payload)
                if isinstance(parsed, dict):
                    event_id = parsed.get("event_id")
            except json.JSONDecodeError:
                pass
            records.append(("INVALID_SCHEMA", event_id, payload))
        return records

    records, originals = [], []
    for _ in range(DQ_PLAN["VALID"]):
        order = make_order()
        record = ("VALID", order["event_id"], encode(order))
        records.append(record)
        originals.append(record)
    for category in ("MISSING_VALUE", "INVALID_RANGE", "INVALID_DOMAIN"):
        for _ in range(DQ_PLAN[category]):
            order = make_anomaly(category)
            records.append((category, order["event_id"], encode(order)))
    for record in build_records("schema-edge-test"):
        records.append(record)
    random.shuffle(records)
    # Duplikat disisipkan setelah record aslinya.
    for original in random.sample(originals, DQ_PLAN["DUPLICATE_RECORD"]):
        position = random.randint(records.index(original) + 1, len(records))
        records.insert(position, ("DUPLICATE_RECORD", original[1], original[2]))
    return records


def _stop(signum, frame):
    global RUNNING
    RUNNING = False


def run_kafka(mode: str, batch_id: str, count: int, rate: float, shared_dir: str) -> None:
    from confluent_kafka import Producer

    topic = os.environ["KAFKA_TOPIC_ORDERS"]
    producer = Producer({
        "bootstrap.servers": os.environ.get("KAFKA_BOOTSTRAP_SERVERS", "kafka:9092"),
        "enable.idempotence": True,
    })
    headers = [("batch_id", batch_id.encode()), ("pipeline_mode", mode.encode())]
    stats = {"delivered": 0, "failed": 0}
    expected = []

    def on_delivery(entry):
        def callback(err, msg):
            if err is not None:
                stats["failed"] += 1
                return
            stats["delivered"] += 1
            if entry is not None:
                entry["kafka_partition"] = msg.partition()
                entry["kafka_offset"] = msg.offset()
        return callback

    def send(payload, entry=None):
        producer.produce(topic, value=payload, headers=headers, on_delivery=on_delivery(entry))
        producer.poll(0)

    signal.signal(signal.SIGINT, _stop)
    signal.signal(signal.SIGTERM, _stop)
    categories = Counter()

    if mode == "stream":
        sent = 0
        while RUNNING and (count == 0 or sent < count):
            send(encode(make_order()))
            sent += 1
            categories["VALID"] += 1
            if sent % 100 == 0:
                print(f"terkirim {sent}", flush=True)
            time.sleep(1.0 / rate)
    else:
        for sequence, (category, event_id, payload) in enumerate(build_records(mode)):
            entry = {"sequence": sequence, "event_id": event_id, "expected_category": category}
            expected.append(entry)
            categories[category] += 1
            send(payload, entry)

    remaining = producer.flush(30)
    total = sum(categories.values())
    complete = remaining == 0 and stats["failed"] == 0 and stats["delivered"] == total
    path = write_manifest(shared_dir, batch_id, {
        "batch_id": batch_id,
        "pipeline_mode": mode,
        "status": "COMPLETE" if complete else "FAILED",
        "kafka_events_produced": stats["delivered"],
        "expected_total_records": total,
        "expected_non_null_event_ids": sum(1 for e in expected if e["event_id"]),
        "expected_counts": dict(categories),
        "expected_records": expected,
        "generated_at_utc": datetime.now(timezone.utc).isoformat(),
    })
    print(f"delivered={stats['delivered']}/{total} counts={dict(categories)}", flush=True)
    print(f"manifest: {path}", flush=True)
    if not complete:
        raise SystemExit(1)


def main() -> None:
    parser = argparse.ArgumentParser(description="Food Delivery Generator")
    parser.add_argument("--mode", default="phase2-stub",
                        choices=["phase2-stub", "stream", "dq-test", "schema-edge-test"])
    parser.add_argument("--batch-id", default="phase2_stub_batch")
    parser.add_argument("--count", type=int, default=0, help="mode stream: 0 = tanpa batas")
    parser.add_argument("--rate", type=float, default=5.0, help="mode stream: event per detik")
    args = parser.parse_args()

    validate_batch_id(args.batch_id)
    if args.rate <= 0 or args.count < 0:
        parser.error("--rate harus > 0 dan --count tidak boleh negatif")
    shared_dir = os.environ.get("SHARED_ALERTS_DIR", "/opt/shared_alerts")

    if args.mode == "phase2-stub":
        path = write_stub_manifest(shared_dir, args.batch_id, args.mode)
        print(f"[PHASE2-STUB] Manifest atomik berhasil ditulis ke: {path}", flush=True)
        return
    run_kafka(args.mode, args.batch_id, args.count, args.rate, shared_dir)


if __name__ == "__main__":
    main()
