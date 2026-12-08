"""Read-only date and stage audit for generated Stage 6A SQL files."""
from __future__ import annotations

import argparse
import json
import re
from collections import Counter
from datetime import date
from pathlib import Path

CUTOFF = date(2025, 8, 13)
ROW_DATE = re.compile(r"'((?:2024|2025)-\d{2}-\d{2})T")


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("directory", type=Path)
    args = parser.parse_args()
    files = sorted(args.directory.glob("training_[0-9][0-9][0-9][0-9].sql"))
    if not files:
        raise SystemExit("No numbered training SQL files found")
    counts: Counter[str] = Counter()
    first: date | None = None
    last: date | None = None
    violations: list[str] = []
    for path in files:
        for line_number, line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
            if line.startswith("INSERT INTO public.orders"):
                kind = "orders"
            elif line.startswith("INSERT INTO public.transaction_history"):
                kind = "movements"
            elif line.startswith("INSERT INTO private.forecast_availability_intervals_v1"):
                counts["availability"] += 1
                continue
            elif line.startswith("INSERT INTO private.forecast_order_provenance_v1"):
                counts["provenance"] += 1
                continue
            else:
                continue
            match = ROW_DATE.search(line)
            if not match:
                violations.append(f"{path.name}:{line_number}:missing business timestamp")
                continue
            business_day = date.fromisoformat(match.group(1))
            counts[kind] += 1
            first = min(first, business_day) if first else business_day
            last = max(last, business_day) if last else business_day
            if business_day > CUTOFF:
                violations.append(f"{path.name}:{line_number}:{business_day}")
    result = {"cutoff": CUTOFF.isoformat(), "chunks": len(files),
              "counts": dict(counts), "first_transaction_date": first.isoformat() if first else None,
              "last_transaction_date": last.isoformat() if last else None,
              "post_cutoff_transaction_violations": violations}
    print(json.dumps(result, indent=2, sort_keys=True))
    if violations:
        raise SystemExit(1)


if __name__ == "__main__":
    main()
