"""Emit one guarded, resumable Stage 6A holdout day from the frozen CSV.

The SQL is printed to stdout for execution against the simulation project only.
No forecast calculation or local output files are created.
"""
from __future__ import annotations

import argparse
import csv
import hashlib
import json
from datetime import date, datetime, time, timedelta
from pathlib import Path
from uuid import NAMESPACE_URL, uuid5

ROOT = Path(__file__).resolve().parents[1]
SOURCE = ROOT / "outputs/manuscript_stage6a_source"
LOCATION = "5720f8c6-63e4-4422-924c-f12e096dcebb"
ORIGINAL = "f3a90b50-ac84-5967-99e2-8dec64ce802e"
PREFIX = "stage6a-original-2606"
FIRST, LAST = date(2025, 8, 14), date(2025, 9, 10)
SOURCE_SHA256 = "b596e346a9545ff2853a24ccd6b66c3cb0b5a92df44abd7065d178398a1baea9"
FROZEN_FINGERPRINT = "191295891310008b2a8f5619651804a2"


def ident(kind: str, *parts: object) -> str:
    return str(uuid5(NAMESPACE_URL, ":".join((PREFIX, kind, *(str(x) for x in parts)))))


def lit(value: object) -> str:
    return "'" + str(value).replace("'", "''") + "'"


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--day", type=date.fromisoformat, required=True)
    args = parser.parse_args()
    day = args.day
    if not FIRST <= day <= LAST:
        raise ValueError("Phase F imports only August 14 through September 10, 2025")
    raw = (SOURCE / "holdout_daily.csv").read_bytes()
    if hashlib.sha256(raw).hexdigest() != SOURCE_SHA256:
        raise ValueError("Original holdout CSV fingerprint changed")
    policies = {p["product_id"]: p for p in json.loads((SOURCE / "policies.json").read_text())
                if p["location_id"] == ORIGINAL}
    with (SOURCE / "holdout_daily.csv").open(newline="") as handle:
        rows = [r for r in csv.DictReader(handle) if r["location_id"] == ORIGINAL
                and r["business_date"] == day.isoformat()]
    if len(rows) != 100 or len({r["product_id"] for r in rows}) != 100:
        raise ValueError("Expected exactly 100 original first-location product days")
    prior_date = (day - timedelta(days=1)).isoformat()
    prior_file = "training_daily.csv" if day == FIRST else "holdout_daily.csv"
    with (SOURCE / prior_file).open(newline="") as handle:
        previous = {r["product_id"]: int(r["reference_on_hand_end"])
                    for r in csv.DictReader(handle) if r["location_id"] == ORIGINAL
                    and r["business_date"] == prior_date}
    if len(previous) != 100 or set(previous) != {r["product_id"] for r in rows}:
        raise ValueError("Previous-day balance scope is incomplete")
    rows.sort(key=lambda r: r["product_id"])
    day_digest = hashlib.sha256(json.dumps(rows, sort_keys=True, separators=(",", ":")).encode()).hexdigest()
    statements = ["BEGIN;", f"SET LOCAL phase_f.import_day = {lit(day.isoformat())};"]
    values = ",".join(f"({lit(ident('product', ORIGINAL, r['product_id']))}::uuid,{previous[r['product_id']]}::numeric)" for r in rows)
    statements.append("DO $guard$ BEGIN "
        f"IF NOT EXISTS (SELECT 1 FROM public.locations WHERE id={lit(LOCATION)}::uuid AND location_name='Forecasting Accuracy Simulation') THEN RAISE EXCEPTION 'Wrong simulation project'; END IF; "
        f"IF EXISTS (SELECT 1 FROM private.stage6a_phase_f_import_batches WHERE import_date={lit(day.isoformat())}::date) THEN RAISE EXCEPTION 'Phase F day already imported'; END IF; "
        "IF (WITH ranked AS (SELECT r.*,row_number() OVER (PARTITION BY product_id,requested_model_key ORDER BY as_of_business_date DESC,created_at DESC,id DESC) rn FROM private.forecast_execution_results r WHERE location_id='5720f8c6-63e4-4422-924c-f12e096dcebb'::uuid AND horizon_days=28) "
        "SELECT md5(string_agg(id::text||':'||md5(output_bundle::text),'|' ORDER BY product_id,requested_model_key)) FROM ranked WHERE rn=1) "
        f"IS DISTINCT FROM {lit(FROZEN_FINGERPRINT)} THEN RAISE EXCEPTION 'Frozen forecast fingerprint changed'; END IF; "
        f"IF (SELECT count(*) FROM (VALUES {values}) v(id,previous_quantity) JOIN public.products p ON p.id=v.id AND p.location_id={lit(LOCATION)}::uuid AND p.product_quantity=v.previous_quantity AND p.sku LIKE 'STAGE6A-%') <> 100 THEN RAISE EXCEPTION 'Previous-day product balances differ'; END IF; "
        "END $guard$;")
    movement_count = order_count = 0
    for r in rows:
        original_product = r["product_id"]
        policy = policies[original_product]
        product = ident("product", ORIGINAL, original_product)
        balance = previous[original_product]
        capacity = int(policy["capacity"])

        def movement(kind: str, delta: int, ordinal: int) -> None:
            nonlocal balance, movement_count
            if delta == 0:
                return
            balance += delta
            stamp = datetime.combine(day, time(8 + ordinal)).isoformat() + "+08:00"
            op = f"{PREFIX}:{kind}:{day}:{ORIGINAL}:{original_product}"
            transaction_type = {"restock": "stock_in", "capacity_adjustment": "write_off",
                                "return": "add"}.get(kind, kind)
            statements.append("INSERT INTO public.transaction_history(id,created_at,product_id,location_id,transaction_type,quantity_change,new_quantity,note,operation_id,operation_scope) VALUES "
                f"({lit(ident('movement', op))},{lit(stamp)},{lit(product)},{lit(LOCATION)},{lit(transaction_type)},{delta},{balance},"
                f"{lit('Reconstructed Stage 6A research movement; no observed staff/time')},{lit(op)},'manuscript_simulation') ON CONFLICT (id) DO NOTHING;")
            movement_count += 1

        movement("restock", int(r["reference_delivery_units"]), 1)
        movement("capacity_adjustment", -max(0, balance - capacity), 2)
        movement("return", min(int(r["returned_units"]), max(0, capacity - balance)), 3)
        sales = int(r["fulfilled_sales"])
        movement("checkout", -sales, 4)
        if balance != int(r["reference_on_hand_end"]) or balance < 0:
            raise ValueError(f"Original stock path mismatch for {original_product} {day}")
        status = ("unknown" if r["stockout"] == "True" and sales > 0 else
                  "stockout" if r["stockout"] == "True" else
                  "in_stock" if balance > 0 else "unknown")
        start = datetime.combine(day, time.min).isoformat() + "+08:00"
        end = datetime.combine(day + timedelta(days=1), time.min).isoformat() + "+08:00"
        source = f"{PREFIX}:availability:{day}:{ORIGINAL}:{original_product}"
        statements.append("INSERT INTO private.forecast_availability_intervals_v1(id,location_id,product_id,unit,interval_start,interval_end,recorded_at,status,source_ref,source_classification) VALUES "
            f"({lit(ident('availability', source))},{lit(LOCATION)},{lit(product)},{lit(policy['unit'])},{lit(start)},{lit(end)},now(),{lit(status)},{lit(source)},'simulation') ON CONFLICT (id) DO NOTHING;")
        if sales:
            order = ident("order", day, ORIGINAL, original_product)
            stamp = datetime.combine(day, time(12)).isoformat() + "+08:00"
            item = [{"product_id": product, "productId": product, "quantity": sales,
                     "unit": policy["unit"], "product_name": policy["name"],
                     "productName": policy["name"],
                     "sku": f"STAGE6A-{policy['sku']}-{LOCATION[-6:]}"}]
            statements.append("INSERT INTO public.orders(id,status,items,location_id,created_at,updated_at,completed_at,total_amount,payment_mode,created_by_name,completed_by_name,checkout_operation_id) VALUES "
                f"({lit(order)},'completed',{lit(json.dumps(item, separators=(',', ':')))}::jsonb,{lit(LOCATION)},{lit(stamp)},"
                f"{lit(stamp)},{lit(stamp)},0,'Synthetic Research','Reconstructed aggregate','Reconstructed aggregate',{lit(PREFIX + ':' + order)}) ON CONFLICT (id) DO NOTHING;")
            statements.append("INSERT INTO private.forecast_order_provenance_v1(location_id,order_id,recorded_at,classification,evidence_ref) VALUES "
                f"({lit(LOCATION)},{lit(order)},now(),'simulation',{lit(PREFIX + ':' + order)}) ON CONFLICT DO NOTHING;")
            order_count += 1
    for r in rows:
        product = ident("product", ORIGINAL, r["product_id"])
        statements.append(f"UPDATE public.products SET product_quantity={int(r['reference_on_hand_end'])},updated_at=now() WHERE id={lit(product)}::uuid AND location_id={lit(LOCATION)}::uuid AND product_quantity={previous[r['product_id']]};")
    statements.append("INSERT INTO private.stage6a_phase_f_import_batches(import_date,source_sha256,source_rows,order_count,movement_count) VALUES "
        f"({lit(day.isoformat())},{lit(day_digest)},100,{order_count},{movement_count});")
    statements.append("COMMIT;")
    statements.append(f"SELECT import_date,source_rows,order_count,movement_count FROM private.stage6a_phase_f_import_batches WHERE import_date={lit(day.isoformat())};")
    print("\n".join(statements))


if __name__ == "__main__":
    main()
