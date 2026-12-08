"""Build deterministic, bounded SQL files from the original Stage 6A scenario.

No database connection. SQL must be reviewed against the simulation preflight.
"""
from __future__ import annotations

import argparse
import json
from collections import defaultdict
from datetime import datetime, time, timedelta
from decimal import Decimal
from pathlib import Path
from uuid import NAMESPACE_URL, uuid5

from forecasting_backend.app.simulation.generator import SyntheticHardwareStoreGenerator
from forecasting_backend.app.simulation.models import SimulationConfig

ORIGINS = (datetime(2025, 8, 13).date(), datetime(2025, 10, 8).date(), datetime(2025, 12, 3).date())
EXISTING_LOCATION = "5720f8c6-63e4-4422-924c-f12e096dcebb"
PREFIX = "stage6a-original-2606"


def ident(kind: str, *parts: object) -> str:
    return str(uuid5(NAMESPACE_URL, ":".join((PREFIX, kind, *(str(x) for x in parts)))))


def lit(value: object) -> str:
    return "'" + str(value).replace("'", "''") + "'"


def emit(path: Path, statements: list[str], *, training_only: bool = False) -> None:
    path.write_text("-- SIMULATION PROJECT ONLY: skhguhocqjdhtsplncri\n"
                    "-- Review against 00_preflight_read_only.sql before manual execution.\n"
                    "BEGIN;\n"
                    + ("SET LOCAL phase6.training_import = 'true';\n" if training_only else "")
                    + "DO $$ BEGIN IF NOT EXISTS (SELECT 1 FROM public.locations "
                    "WHERE id='5720f8c6-63e4-4422-924c-f12e096dcebb'::uuid "
                    "AND location_name='Forecasting Accuracy Simulation') "
                    "THEN RAISE EXCEPTION 'Wrong database: simulation anchor absent'; "
                    "END IF; END $$;\n" + "\n".join(statements) + "\nCOMMIT;\n", encoding="utf-8")


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--pilot", action="store_true", help="emit one original product in the authorized location through the first origin")
    parser.add_argument("--location-index", type=int, choices=(1, 2),
                        help="emit only one original research location")
    parser.add_argument("--training-only", action="store_true",
                        help="emit bootstrap and first-origin training batches only")
    args = parser.parse_args()
    output = args.output.resolve()
    output.mkdir(parents=True, exist_ok=True)
    scenario = SyntheticHardwareStoreGenerator().generate(SimulationConfig())
    original_locations = list(dict.fromkeys(p.location_id for p in scenario.policies))
    selected_policies = (tuple(p for p in scenario.policies if p.sku == 'SYN-0001' and p.location_id == original_locations[0])
                         if args.pilot else tuple(p for p in scenario.policies
                                                  if args.location_index is None or p.location_id == original_locations[args.location_index - 1]))
    selected_keys = {p.key for p in selected_policies}
    mapped_locations = {original_locations[0]: EXISTING_LOCATION,
                        original_locations[1]: ident("location", original_locations[1])}
    by_key = {p.key: p for p in scenario.policies}
    balances: dict[tuple[str, str], Decimal] = defaultdict(Decimal)
    stage_balances: dict[str, dict[tuple[str, str], Decimal]] = {
        "training": {}, "release_1": {}, "release_2": {}, "release_3": {}}
    files: dict[str, list[str]] = {name: [] for name in ("training", "release_1", "release_2", "release_3")}
    bootstrap: list[str] = []
    for location_index, original in enumerate(dict.fromkeys(p.location_id for p in scenario.policies), 1):
        location = mapped_locations[original]
        if location_index == 1 or args.pilot or (args.location_index is not None and location_index != args.location_index):
            continue
        bootstrap.append(
            "INSERT INTO public.locations(id,location_name,store_key,address) VALUES "
            f"({lit(location)},'Stage 6A Research Store {location_index}',"
            f"'STAGE6A-2606-{location_index}','Synthetic research location') "
            "ON CONFLICT (id) DO NOTHING;")
    for p in selected_policies:
        product = ident("product", p.location_id, p.product_id)
        location = mapped_locations[p.location_id]
        sku = f"STAGE6A-{p.sku}-{location[-6:]}"
        bootstrap.append(
            "INSERT INTO public.products(id,sku,product_name,category,unit,location_id,"
            "product_quantity,max_quantity,description,created_at) VALUES "
            f"({lit(product)},{lit(sku)},{lit(p.name)},{lit(p.category.value)},"
            f"{lit(p.unit)},{lit(location)},0,{p.capacity},"
            f"{lit('Synthetic Stage 6A seed 2606; original product '+p.product_id)},"
            f"{lit(datetime.combine(p.launch_date,time.min).isoformat()+'+08:00')}) "
            "ON CONFLICT (id) DO NOTHING;")
        bootstrap.append(
            "INSERT INTO public.forecast_replenishment_configs"
            "(product_id,location_id,supplier_lead_time_days,review_period_days,safety_stock,"
            "minimum_order_quantity,supplier_pack_size,supplier_order_unit,unit_conversion_factor,"
            "supplier_availability,data_source,source_captured_at,rationale,updated_by_profile_id) VALUES "
            f"({lit(product)},{lit(location)},{p.lead_time_days},7,{p.safety_stock},"
            f"{p.minimum_order_quantity},{p.pack_size},{lit(p.unit)},1,'unknown',"
            "'admin_estimate',now(),"
            f"{lit('Synthetic Stage 6A policy; supplier identity and availability not evidenced')},1) "
            "ON CONFLICT (product_id,location_id) DO NOTHING;")
    emit(output / "00_locations_products.sql", bootstrap, training_only=args.training_only)

    def movement(stage: str, day, kind: str, delta: Decimal, balance: Decimal, ordinal: int) -> None:
        if delta == 0:
            return
        product = ident("product", day.location_id, day.product_id)
        location = mapped_locations[day.location_id]
        stamp = datetime.combine(day.business_date, time(8 + ordinal, 0)).isoformat() + "+08:00"
        op = f"{PREFIX}:{kind}:{day.business_date}:{day.location_id}:{day.product_id}"
        files[stage].append(
            "INSERT INTO public.transaction_history(id,created_at,product_id,location_id,"
            "transaction_type,quantity_change,new_quantity,note,operation_id,operation_scope) VALUES "
            f"({lit(ident('movement',op))},{lit(stamp)},{lit(product)},{lit(location)},"
            f"{lit({'restock':'stock_in','opening_stock':'add','capacity_adjustment':'write_off','return':'add'}.get(kind,kind))},{delta},{balance},{lit('Reconstructed Stage 6A research movement; no observed staff/time')},"
            f"{lit(op)},'manuscript_simulation') ON CONFLICT (id) DO NOTHING;")

    for day in scenario.days:
        if day.key not in selected_keys or (args.pilot and day.business_date > ORIGINS[0]):
            continue
        if args.training_only and day.business_date > ORIGINS[0]:
            continue
        p = by_key[day.key]
        stage = ("training" if day.business_date <= ORIGINS[0] else
                 "release_1" if day.business_date <= ORIGINS[1] else
                 "release_2" if day.business_date <= ORIGINS[2] else "release_3")
        balance = balances[day.key]
        if day.business_date == p.launch_date:
            balance += p.opening_stock
            movement(stage, day, "opening_stock", p.opening_stock, balance, 0)
        balance += day.reference_delivery_units
        movement(stage, day, "restock", day.reference_delivery_units, balance, 1)
        clipped = max(Decimal(0), balance - p.capacity)
        if clipped:
            balance -= clipped
            movement(stage, day, "capacity_adjustment", -clipped, balance, 2)
        returned = min(day.returned_units, max(Decimal(0), p.capacity - balance))
        balance += returned
        movement(stage, day, "return", returned, balance, 3)
        balance -= day.fulfilled_sales
        movement(stage, day, "checkout", -day.fulfilled_sales, balance, 4)
        if balance != day.reference_on_hand_end or balance < 0:
            raise ValueError(f"Original stock path mismatch: {day.key} {day.business_date}")
        balances[day.key] = balance
        if day.business_date >= p.launch_date:
            product = ident("product", day.location_id, day.product_id)
            location = mapped_locations[day.location_id]
            # A day with both fulfilled sales and unmet demand is a partial
            # stockout. The evidence table models full-day states, so mark
            # the full-day interval unknown while retaining the original
            # stockout flag and unmet units in the source export.
            status = ("unknown" if day.stockout and day.fulfilled_sales > 0 else
                      "stockout" if day.stockout else
                      "in_stock" if balance > 0 else "unknown")
            start = datetime.combine(day.business_date, time.min).isoformat() + "+08:00"
            end = datetime.combine(day.business_date + timedelta(days=1), time.min).isoformat() + "+08:00"
            source = f"{PREFIX}:availability:{day.business_date}:{day.location_id}:{day.product_id}"
            files[stage].append(
                "INSERT INTO private.forecast_availability_intervals_v1"
                "(id,location_id,product_id,unit,interval_start,interval_end,recorded_at,status,source_ref,source_classification) VALUES "
                f"({lit(ident('availability',source))},{lit(location)},{lit(product)},{lit(p.unit)},"
                f"{lit(start)},{lit(end)},now(),{lit(status)},{lit(source)},'simulation') "
                "ON CONFLICT (id) DO NOTHING;")
        if day.business_date == ORIGINS[0]:
            stage_balances["training"][day.key] = balance
        elif day.business_date == ORIGINS[1]:
            stage_balances["release_1"][day.key] = balance
        elif day.business_date == ORIGINS[2]:
            stage_balances["release_2"][day.key] = balance
        if day.fulfilled_sales > 0:
            product = ident("product", day.location_id, day.product_id)
            location = mapped_locations[day.location_id]
            order = ident("order", day.business_date, day.location_id, day.product_id)
            stamp = datetime.combine(day.business_date, time(12, 0)).isoformat() + "+08:00"
            item = json.dumps([{"product_id": product, "productId": product,
                                "quantity": int(day.fulfilled_sales), "unit": p.unit,
                                "product_name": p.name, "productName": p.name,
                                "sku": f"STAGE6A-{p.sku}-{location[-6:]}"}], separators=(",", ":"))
            files[stage].append(
                "INSERT INTO public.orders(id,status,items,location_id,created_at,updated_at,"
                "completed_at,total_amount,payment_mode,created_by_name,completed_by_name,checkout_operation_id) VALUES "
                f"({lit(order)},'completed',{lit(item)}::jsonb,{lit(location)},{lit(stamp)},"
                f"{lit(stamp)},{lit(stamp)},0,'Synthetic Research',"
                "'Reconstructed aggregate','Reconstructed aggregate',"
                f"{lit(PREFIX+':'+order)}) ON CONFLICT (id) DO NOTHING;")
            files[stage].append(
                "INSERT INTO private.forecast_order_provenance_v1"
                "(location_id,order_id,recorded_at,classification,evidence_ref) SELECT "
                f"{lit(location)},{lit(order)},now(),'simulation',{lit(PREFIX+':'+order)} "
                "WHERE NOT EXISTS (SELECT 1 FROM private.forecast_order_provenance_v1 p "
                f"WHERE p.location_id={lit(location)}::uuid AND p.order_id={lit(order)} "
                f"AND p.classification='simulation' AND p.evidence_ref={lit(PREFIX+':'+order)}) "
                "ON CONFLICT DO NOTHING;")
    for stage, statements in files.items():
        if args.training_only and stage != "training":
            continue
        for offset in range(0, len(statements), 500):
            emit(output / f"{stage}_{offset//500+1:04d}.sql", statements[offset:offset+500],
                 training_only=args.training_only)
    if not args.training_only:
        stage_balances["release_3"] = dict(balances)
    for stage, values in stage_balances.items():
        if args.training_only and stage != "training":
            continue
        updates = []
        for key, quantity in values.items():
            product = ident("product", key[0], key[1])
            updates.append(f"UPDATE public.products SET product_quantity={quantity},updated_at=now() "
                           f"WHERE id={lit(product)} AND sku LIKE 'STAGE6A-%';")
        emit(output / f"{stage}_final_balances.sql", updates, training_only=args.training_only)
    coverage_ranges = (("training", scenario.config.start_date, ORIGINS[0]),
                       ("release_1", ORIGINS[0]+timedelta(days=1), ORIGINS[1]),
                       ("release_2", ORIGINS[1]+timedelta(days=1), ORIGINS[2]),
                       ("release_3", ORIGINS[2]+timedelta(days=1),
                        scenario.config.start_date+timedelta(days=scenario.config.days-1)))
    for stage, start, end in coverage_ranges:
        if args.training_only and stage != "training":
            continue
        rows = []
        for p in selected_policies:
            first = max(start, p.launch_date)
            if first > end:
                continue
            product = ident("product", p.location_id, p.product_id)
            location = mapped_locations[p.location_id]
            evidence = f"{PREFIX}:coverage:{stage}:{p.location_id}:{p.product_id}"
            rows.append(
                "INSERT INTO private.forecast_verified_sales_coverage_v1"
                "(id,location_id,product_id,unit,classification,start_date,end_date,recorded_at,status,evidence_ref) VALUES "
                f"({lit(ident('coverage',evidence))},{lit(location)},{lit(product)},{lit(p.unit)},"
                f"'simulation',{lit(first)},{lit(end)},now(),'verified',{lit(evidence)}) ON CONFLICT (id) DO NOTHING;")
        emit(output / f"{stage}_coverage.sql", rows, training_only=args.training_only)
    # The verified runtime snapshot requires coverage bounds to match exactly.
    for stage, origin in zip(("training", "release_1", "release_2"), ORIGINS):
        if args.training_only and stage != "training":
            continue
        rows = []
        for p in selected_policies:
            job_day = origin + timedelta(days=1)
            first = max(job_day - timedelta(days=365), p.launch_date)
            if first >= job_day:
                continue
            product = ident("product", p.location_id, p.product_id)
            location = mapped_locations[p.location_id]
            evidence = f"{PREFIX}:runtime-window:{stage}:{p.location_id}:{p.product_id}"
            rows.append(
                "INSERT INTO private.forecast_verified_sales_coverage_v1"
                "(id,location_id,product_id,unit,classification,start_date,end_date,recorded_at,status,evidence_ref) VALUES "
                f"({lit(ident('coverage',evidence))},{lit(location)},{lit(product)},{lit(p.unit)},"
                f"'simulation',{lit(first)},{lit(job_day)},now(),'verified',{lit(evidence)}) ON CONFLICT (id) DO NOTHING;")
        emit(output / f"{stage}_runtime_coverage.sql", rows, training_only=args.training_only)
    print("Generated " + ", ".join(f"{name}={len(rows)}" for name, rows in files.items()) + " statements")


if __name__ == "__main__":
    main()
