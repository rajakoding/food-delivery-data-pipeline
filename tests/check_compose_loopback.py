"""
Validasi JSON Lines output dari `docker compose ps --format json`.
Memastikan setiap port yang dipublikasikan ke host (`PublishedPort > 0`) terikat
secara eksklusif pada alamat loopback IPv4 `127.0.0.1` (`Publishers[].URL`).
"""
import json
import sys
from typing import Iterable, List, Tuple


def find_non_loopback_publishers(lines: Iterable[str]) -> Tuple[List[str], int]:
    violations: List[str] = []
    verified_count = 0
    parsed_records = 0

    for line_no, raw_line in enumerate(lines, start=1):
        line = raw_line.strip()
        if not line:
            continue
        try:
            record = json.loads(line)
        except json.JSONDecodeError as exc:
            raise ValueError(f"Baris JSON #{line_no} tidak valid: {exc}") from exc

        if not isinstance(record, dict):
            raise ValueError(f"Baris JSON #{line_no} bukan objek JSON.")

        parsed_records += 1
        service = record.get("Service") or record.get("Name") or f"container#{line_no}"
        publishers = record.get("Publishers")
        if not publishers:
            continue

        for pub in publishers:
            if not isinstance(pub, dict):
                continue
            published_port = pub.get("PublishedPort") or 0
            if int(published_port) <= 0:
                continue
            url = pub.get("URL", "")
            protocol = pub.get("Protocol", "tcp")
            if url != "127.0.0.1":
                violations.append(
                    f"Service '{service}' mempublikasikan port {published_port}/{protocol} "
                    f"pada alamat non-loopback '{url}' (wajib '127.0.0.1')."
                )
            else:
                verified_count += 1

    if parsed_records == 0:
        raise ValueError("Output 'docker compose ps --format json' kosong; tidak ada container yang diperiksa.")

    return violations, verified_count


def main() -> int:
    try:
        violations, verified_count = find_non_loopback_publishers(sys.stdin)
    except ValueError as exc:
        print(f"[FAIL] {exc}", file=sys.stderr)
        return 1

    if violations:
        for msg in violations:
            print(f"[FAIL] {msg}", file=sys.stderr)
        return 1

    print(
        f"  [OK] Seluruh {verified_count} port publik terverifikasi terikat eksklusif pada 127.0.0.1; "
        "service internal-only tanpa port publik aman."
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
