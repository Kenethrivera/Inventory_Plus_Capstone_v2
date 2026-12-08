"""Export the unchanged Stage 6A generator output for a guarded operational import.

This command only writes local files. It never connects to Supabase.
"""
from __future__ import annotations

import argparse
import csv
import hashlib
import json
from dataclasses import asdict
from datetime import date, timedelta
from pathlib import Path

from forecasting_backend.app.simulation.generator import SyntheticHardwareStoreGenerator
from forecasting_backend.app.simulation.models import SimulationConfig


FIELDS = (
    "business_date", "location_id", "product_id", "customer_demand",
    "cancelled_units", "underlying_net_demand", "returned_units",
    "fulfilled_sales", "unmet_demand", "supplier_delay_days",
    "reference_delivery_units", "reference_on_hand_end", "stockout",
)


def write_csv(path: Path, rows: list[dict]) -> str:
    digest = hashlib.sha256()
    with path.open("w", newline="", encoding="utf-8") as handle:
        writer = csv.DictWriter(handle, fieldnames=FIELDS, lineterminator="\n")
        writer.writeheader()
        for row in rows:
            writer.writerow(row)
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    target = args.output.resolve()
    target.mkdir(parents=True, exist_ok=True)
    config = SimulationConfig()
    scenario = SyntheticHardwareStoreGenerator().generate(config)
    end = config.start_date + timedelta(days=config.days - 1)
    origins = sorted(end - timedelta(days=config.forecast_horizon_days + i * config.origin_spacing_days)
                     for i in range(config.evaluation_origins))
    first_cutoff = origins[0]
    policy_path = target / "policies.json"
    policy_path.write_text(json.dumps([asdict(p) for p in scenario.policies], default=str,
                                      indent=2, sort_keys=True) + "\n", encoding="utf-8")
    training, holdout = [], []
    balances = {policy.key: 0 for policy in scenario.policies}
    policies = {policy.key: policy for policy in scenario.policies}
    for day in scenario.days:
        policy = policies[day.key]
        prior = balances[day.key]
        if day.business_date == policy.launch_date:
            prior = policy.opening_stock
        expected = min(policy.capacity, prior + day.reference_delivery_units)
        expected = min(policy.capacity, expected + day.returned_units)
        expected -= day.fulfilled_sales
        if expected != day.reference_on_hand_end or expected < 0:
            raise ValueError(f"Inventory path does not reconcile: {day.key} {day.business_date}")
        if day.underlying_net_demand != day.fulfilled_sales + day.unmet_demand:
            raise ValueError(f"Demand path does not reconcile: {day.key} {day.business_date}")
        if day.stockout != (day.unmet_demand > 0):
            raise ValueError(f"Stockout flag does not reconcile: {day.key} {day.business_date}")
        balances[day.key] = expected
        row = {field: getattr(day, field) for field in FIELDS}
        row = {key: value.isoformat() if isinstance(value, date) else str(value)
               for key, value in row.items()}
        (training if day.business_date <= first_cutoff else holdout).append(row)
    train_path = target / "training_daily.csv"
    holdout_path = target / "holdout_daily.csv"
    manifest = {
        "provenance": scenario.provenance,
        "source": "forecasting_backend.app.simulation.generator.SyntheticHardwareStoreGenerator",
        "seed": config.seed,
        "products": config.product_count,
        "locations": config.location_count,
        "days": config.days,
        "series": len(scenario.policies),
        "records": len(scenario.days),
        "first_date": config.start_date.isoformat(),
        "last_date": end.isoformat(),
        "evaluation_origins": [day.isoformat() for day in origins],
        "forecast_horizon_days": config.forecast_horizon_days,
        "training_rows": len(training),
        "holdout_rows": len(holdout),
        "training_sha256": write_csv(train_path, training),
        "holdout_sha256": write_csv(holdout_path, holdout),
        "policies_sha256": hashlib.sha256(policy_path.read_bytes()).hexdigest(),
        "note": "Original deterministic generator output; no quantities altered. Holdout must remain inaccessible until forecasts are saved.",
    }
    (target / "manifest.json").write_text(json.dumps(manifest, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    print(json.dumps(manifest, indent=2, sort_keys=True))


if __name__ == "__main__":
    main()
