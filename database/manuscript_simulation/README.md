# Manuscript dataset integration: recovery and execution gate

Status: **operational SQL generated locally; live-schema review and clock integration remain required before execution**.
No SQL in this directory has been applied. This directory targets only the existing
simulation Supabase project `skhguhocqjdhtsplncri`. It must never be run against
the defense, production, or client project.

## Recovered evidence

| Scenario | Source recovered | Current finding |
|---|---|---|
| Inventory Simulation | `forecasting_backend/app/simulation/{models,generator,evaluation,inventory}.py` | Deterministic seed 2606, 100 products, two locations, 731 days, 146,200 product-location days. Three forecast origins: 2025-08-13, 2025-10-08, 2025-12-03. The source models are Mean28, LightGBM and calibrated blend. |
| Original Product | `forecasting_backend/app/simulation/full_inventory_fixture.py` | 13 products and 676 days. This is a generated fixture, not a frozen operational transaction export. |
| Expanded Seasonal | `forecasting_backend/app/simulation/{expanded_seasonal_fixture.py,expanded_seasonal_assumptions.json}` and `forecasting_backend/simulation_reports/EXPANDED_SEASONAL_DATASET_REPORT.md` | 24 products, 35,064 days/records, 16 categories; report records dataset SHA256 `f6f5d9773384ea5a468ccdd3d61e0a09800e980a75ee3d711bdc59e3f4b5dc72`. Must preserve separate model context and evaluation period. |
| Independent Intermittent | `forecasting_backend/app/simulation/{stage29a1_intermittent_experiment.py,stage29a1_experiment_manifest.json}` | 24 product experiment; final independent seed 29019991. No frozen operational transaction export recovered. |

Round37D/F/S archives were inspected. Round37D preserves original simulation source and benchmark outputs; Round37F is a Flutter research-page patch; Round37S preserves seasonal reference results. Round37H was not found in the accessible archive listing. The presence of a generator is not proof that its output is byte-identical to the original manuscript run; that requires comparing source/config and benchmark evidence with the archived originals.

Round37D's `PACKAGE_SHA256.json` **does** match the release copies of
`generator.py`, `models.py`, `evaluation.py`, and `inventory.py` byte for byte.
The regenerated export has 146,200 rows and the three evaluation origins above.
No archived hash of the complete 146,200 daily rows was located, so byte-level
identity of the generated dataset itself remains unverified.

## Operational mapping to implement

| Source field/evidence | Operational target | Rule |
|---|---|---|
| Location | `public.locations` | Two new deterministic UUIDs and distinct store keys; never reuse a client location. |
| Product policy | `public.products` | One row per product **per location**; deterministic UUID and globally unique SKU; preserve research product UUID in an import ledger. |
| Fulfilled daily sale | `public.orders` | One deterministic completed order for each positive product-location-day quantity; `items` contains mapped product UUID and exact fulfilled quantity. Zero sales create no order. Trigger populates `order_history`. Mark actor and time as reconstructed, not observed. |
| Sale deduction | `public.transaction_history` | One `checkout` movement per reconstructed order, negative exact quantity and reconciled running balance. Order insert itself does not deduct stock. |
| Opening stock | `public.transaction_history` | A dated opening movement on the product launch date. |
| Supplier delivery | `public.transaction_history` | Positive restock movement for original `reference_delivery_units`; separately preserve synthetic research provenance. |
| Returns | `public.transaction_history` | Positive return movement for original `returned_units`. |
| End stock | `public.products.product_quantity` | Must equal final movement balance at the visible simulation business date. |
| Stockout evidence | Availability evidence consumed by forecasting | Derive from original `unmet_demand > 0`; do not convert unmet demand to sales. |
| Supplier lead/MOQ/pack/safety/capacity | Existing replenishment configuration | Use policy values where schema supports them; label any absent supplier identity as supplementary. |

Each date's movements must be ordered opening, supplier delivery, return, sale.
The original generator also clips inventory to capacity. Any positive quantity
discarded by clipping needs an explicit capacity-adjustment movement; otherwise
the running balance cannot reconcile. All IDs and operation keys must be
deterministic so reruns cannot duplicate sales or deductions.

The normal worker currently uses `as_of_at` as a read bound. A correct simulation
clock must keep that timestamp as the real execution time while bounding sales
and stock reads to the **simulation business date**. Merely overriding the API
clock would misstate job execution time and leak held-out sales after release.
This clock and the matching frontend date source are not implemented yet.

## Local Stage 6A export

Run from repository root in PowerShell:

```powershell
$env:PYTHONPATH='.'
python tool/prepare_manuscript_stage6a.py --output outputs/manuscript_stage6a_source
python tool/build_stage6a_operational_sql.py --output outputs/manuscript_stage6a_sql
```

The export preserves all daily demand, fulfilled sales, returns, deliveries,
ending stock and stockout flags. It splits at the **first** manuscript origin.
The remaining 28,000 rows are held out and must remain unavailable to model
training until forecasts are frozen. Subsequent origins need sequential release
and forecast freezing; the two CSV files are research source artifacts, not
ready-to-import transaction files.

The operational builder emits `00_locations_products.sql`, bounded training
and holdout SQL chunks (500 statements per transaction), and final-balance
updates. Training has 167,037 statements; holdout has 39,198. Run the training
chunks in filename order, then `training_final_balances.sql`. Generate/freeze
forecasts before running any holdout chunk. Later manuscript origins require
additional sequential release boundaries; the current single holdout split is
insufficient for all three origin evaluations.

**Do not run generated SQL yet.** The actual simulation database schema has not
been inspected, and the generated SQL does not yet include replenishment
configuration, supplier references, explicit stockout availability records,
forecast input revisions, or guards against row content conflicts. It therefore
does not yet meet the full operational import acceptance criteria.

## Operational blockers before an import script can be safe

1. The previous integration workspace's `lib/.env.simulation.bak` identifies `skhguhocqjdhtsplncri` as its `SUPABASE_URL`. The currently connected MCP project `pzotcznujkuzymndluwl` is the defense database and must not be queried or modified further for this task. The simulation database has not been connected or schema-verified.
2. The normal worker reads `orders` and uses `as_of_at`, `as_of_business_date` and a forecast job's revision vector. A controlled business clock must be wired through job creation and worker reads. Future orders must be absent from every training read, not merely hidden in the UI.
3. The Stage 6A fixture has product IDs shared across two locations; `public.products` allows one location per product and requires globally unique SKU. Operational import therefore needs a stable per-location ID mapping, while retaining the original research ID in provenance. Product-specific seasonal context cannot be assumed to follow remapped IDs.
4. The source's stock path includes opening stock, deliveries, returns, sales, capacity clipping and stockout-censored demand. A naive bulk insert into `orders` and `transaction_history` would bypass checkout and snapshot triggers, and could double-deduct stock. The exact live trigger/RPC definitions and order-item JSON contract must be checked before generating mutations.
5. Stage 6A is a 2024–2025 simulation while the normal UI and worker use the current business date. The normal page cannot honestly display its historical forecast without an isolated clock and snapshot selection.
6. Stage 6A manuscript metrics score **underlying net demand**; the operational orders path observes **fulfilled sales**. Even with identical model code, its WAPE may differ. Report both targets explicitly; never relabel operational sales WAPE as manuscript demand WAPE.

## Manual verification gate

First confirm the Supabase project in the dashboard, then run
`00_preflight_read_only.sql` in that project's SQL Editor. Review the returned
columns, constraints, triggers and RPCs. Do not run any dataset import until the
clock, row mapping, stock reconciliation, and snapshot gates above are
implemented and independently reviewed.
