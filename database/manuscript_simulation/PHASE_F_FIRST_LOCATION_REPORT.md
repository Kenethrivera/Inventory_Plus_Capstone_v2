# Phase F: first-location holdout release

Simulation project: `skhguhocqjdhtsplncri`. Live location:
`5720f8c6-63e4-4422-924c-f12e096dcebb`. Imported business dates:
2025-08-14 through 2025-09-10, inclusive. The second location was not imported.

## Frozen result gate

The original requested fingerprint `5a5f188e0f851d98ade6bc19f7358af7` had no
supplied hashing recipe and did not match common ID or bundle hashes. The user
authorized a new verified fingerprint. For each product and requested model,
select the latest 28-day result by `as_of_business_date DESC, created_at DESC,
id DESC`, then calculate
`md5(string_agg(id::text || ':' || md5(output_bundle::text), '|' ORDER BY
product_id, requested_model_key))`. The result was
`191295891310008b2a8f5619651804a2` before and after import. The selected
400 results cover 100 products and four requested models. All have 28 daily
points and the 2025-08-14 through 2025-09-10 forecast period. There are 413
stored rows including earlier duplicate runs; none were modified. The 400
selected IDs match the performance RPC's simulation selection.

## Import and reconciliation

The original holdout CSV SHA-256 is
`b596e346a9545ff2853a24ccd6b66c3cb0b5a92df44abd7065d178398a1baea9`.
The import used `tool/import_phase_f_first_location.py`, one atomic day at a
time, with a date guard, prior-balance gate, frozen-result fingerprint gate,
and per-day import ledger. All 28 days are recorded in
`private.stage6a_phase_f_import_batches`.
The source contains daily aggregates, not individual receipt IDs or event
times. Each nonzero product day was represented by one deterministic
reconstructed order; movement quantities and daily balances follow the
original source exactly. The records are labeled as simulation provenance.
The simulation project's migration history records
`stage6a_phase_f_first_location_date_guard`,
`stage6a_phase_f_advance_first_location_clock`, and
`stage6a_phase_f_monitoring_clock`.

| Measure | Reconciled count |
| --- | ---: |
| Product days | 2,800 |
| Completed orders and simulation provenance rows | 1,770 each |
| Fulfilled sales units | 7,614 |
| Genuine zero-sales product days | 1,030 |
| Stock movements | 2,176 |
| Supplier stock-in units | 7,401 |
| Return units | 144 |
| Checkout movement units | -7,614 |
| Daily availability intervals | 2,800 |
| Verified coverage product days | 2,800 |
| Missing coverage or availability | 0 |
| Per-day sales or availability mismatches against source CSV | 0 |
| Final inventory units, source and database | 4,070 each |
| Per-product inventory and latest-movement balance mismatches | 0 |
| New forecast jobs or results since import start | 0 |
| Second-location holdout orders or movements | 0 |

Starting inventory was 4,139 units. The movement equation
`4,139 + 7,401 + 144 - 7,614 = 4,070` matches the source and database final
inventory. No capacity adjustment was needed in this interval.

The completed `order_history` path independently contains 1,770 orders and
7,614 units, all with simulation provenance. Verified sales coverage spans
2025-08-14 through 2025-09-11 exclusively for all 100 products. The backend,
Flutter compile-time flag, and simulation-specific database read functions
use 2025-09-11 as the business date. Maintenance origin allowlists remain
frozen; the API launcher disables job materialization and worker execution.
The backend simulation clock explicitly accepts this verified evaluation date,
and the frontend's Manila business date resolves to September 11 on the
authorized local simulation URL. Both servers were restarted after that fix.

## Pooled fulfilled-sales metrics

Each model uses the same 100 products and saved result IDs selected before
evaluation. WAPE and Bias pool eligible forecast errors and fulfilled sales
across products. The 14-day and 28-day windows remain separate. The denominators
are 3,834 and 7,614 actual units respectively. Five 14-day and three 28-day
product windows have zero actual sales; their individual percentages are
undefined, while their errors remain in the pooled numerators. A separate
client calculation against the original CSV matched the SQL results to three
decimals.

| Requested model | Actual producer | Days | Daily WAPE | Cumulative WAPE | Bias |
| --- | --- | ---: | ---: | ---: | ---: |
| Mean28 | Mean28 | 14 | 50.019% | 16.784% | +4.238% |
| Mean28 | Mean28 | 28 | 50.136% | 14.513% | +4.978% |
| LightGBM | LightGBM | 14 | 47.986% | 17.055% | +4.357% |
| LightGBM | LightGBM | 28 | 48.439% | 13.719% | +4.909% |
| Calibrated Blend | Calibrated Blend | 14 | 49.256% | 17.860% | +7.971% |
| Calibrated Blend | Calibrated Blend | 28 | 49.465% | 15.180% | +8.660% |
| Seasonal Experimental | **LightGBM fallback** | 14 | 47.986% | 17.055% | +4.357% |
| Seasonal Experimental | **LightGBM fallback** | 28 | 48.439% | 13.719% | +4.909% |

The API and web server started on ports 8000 and 8780. An `OPTIONS` request
from `http://127.0.0.1:8780` to the Accuracy API returned HTTP 200 with that
exact `Access-Control-Allow-Origin`. The actual middleware retains an explicit
origin allowlist, limited methods and headers, and `allow_credentials=False`.
The unauthenticated accuracy endpoint returned 401, preserving the Admin gate.
Browser automation failed to initialize, but a later authenticated user
screenshot verified the normal Accuracy tab's 14-day and 28-day rows, as
documented below. The research comparison above is a separate read-only
calculation, not a model rerun.

## Restart commands

From `C:\inventory_plus_capstone_v2\Inventory_Plus_Release`, run these in
separate PowerShell terminals:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tool\start_stage6a_forecasting_api.ps1
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tool\start_stage6a_flutter_web.ps1
```

## Monitoring actual-sales correction

The monitoring API previously read `forecast_daily_demand_v1`, whose rows
exist only for product days with completed sales. It treated omitted rows as
unavailable. The Overview chart correctly requires every forecasted product
to have an observation before plotting an aggregate date; consequently its
observed-day count fell as the product scope grew. Across the frozen period,
1,770 product days had positive sales and 1,030 had verified zero sales.
Each of the 28 dates has verified coverage for all 100 products, although
only 56–68 products have a positive-sale order on any one date.

`forecast_simulation_monitoring_sales_v1` now provides a bounded, Admin-gated,
server-only bulk read for the exact first-location August 14–September 10
window. It delegates each product's sales evidence to the same
`historical_forecast_sales_days_v1` function used by Forecast Accuracy. This
distinguishes a verified zero (`quantity: "0"`) from an unverified day
(`quantity: null`). The monitoring API plots only non-null observations,
including zeroes. It does not synthesize missing coverage. The frontend
continues to sum predicted and actual quantities over the same saved
monitoring cohort and plots an aggregate actual only when every product in
that cohort has a verified daily value. Simulation labeling is retained.

The database function permits 1–50 active products at the authorized first
location, checks the Admin session and exact dates, and grants execution only
to `service_role`; `anon` and `authenticated` have no execute privilege.
The new read is only selected by the API when its monitoring business date is
September 11, 2025. Other monitoring paths remain unchanged.

Read-only verification found 100 of 100 monitored LightGBM results match the
canonical frozen IDs and forecast window. All 100 products have a verified
28-day interval, giving 2,800 verified product days. Independent SQL scoring
against the frozen predictions and original completed sales reproduced every
metric in the table above to three decimals. The 400-result fingerprint
remains `191295891310008b2a8f5619651804a2` and 413 result rows remain stored.
The API and Flutter web server were restarted; the web server returned HTTP
200, monitoring preflight returned HTTP 200, and an unauthenticated monitoring
request returned HTTP 401.

An authenticated screenshot of the Forecast Accuracy tab shows All Products,
100 saved forecasts, 100 completed eligible evaluations, and 100 of 100
completed 14-day evaluations. Its first product shows 14/14 and 28/28
coverage. The displayed values for Synthetic hardware item 0001 match an
independent query of frozen result
`260250d1-f0c7-49fb-8329-0f2b9c765a22` and the imported orders exactly:
14 days, forecast 5.79, actual 2, Daily WAPE 374.533%, Cumulative WAPE
189.475%, Bias +189.475%; 28 days, forecast 11.41, actual 5, Daily WAPE
308.169%, Cumulative WAPE 128.179%, Bias +128.179%. The screenshot does not
show the store-wide summary below the visible table; its pooled metrics were
verified independently as reported above.

An authenticated Overview screenshot after the restart shows the All pcs,
Calibrated Blend, planning-period graph with 28 observed days and 25 of 25
products in its visible page cohort. An independent query selected those exact
25 products and saved monitoring forecasts. It found 28 dates, 25 matched
products on every date, forecast total 2,081.04 pcs, and actual total 1,932
pcs. The graph's accumulated daily aggregate WAPE is 14.613% and Bias is
+7.714%, matching its displayed 14.6% and +7.71%. This graph metric compares
the page cohort's daily totals; it is distinct from the pooled product-level
28-day Calibrated Blend Daily WAPE of 49.465% in Forecast Accuracy.

The same page contains eight fast, eight medium, and nine slow products.
Database coverage confirms all three category cohorts have 28 fully verified
days, and all 100 first-location products have 28 fully verified days.
Category and individual-product graph screenshots have not yet been supplied;
their UI observed-day counts remain the final visual check. Unverified days
would remain unavailable rather than becoming zero.
