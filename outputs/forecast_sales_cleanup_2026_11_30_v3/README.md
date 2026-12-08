# Forecast evaluation dataset, Oct 27–Nov 23, 2026

The frozen forecast contains 104 products and 28 daily points per product. This local dataset combines the v8 transcription (`All Items`) for Oct 27–31 and Nov 10–14 with the categorized sales workbook (`Nov 2-9`, `Nov 18-23`, and `Sheet2`). The source workbooks and Supabase database were not changed.

## Included and excluded records

- `cleaned_sales_lines.csv`: 494 observed source lines with nonblank article names. No Nov 6 line is included.
- `excluded_sales_lines.csv`: 19 blank-article lines, including Nov 6 receipt 0589. These are audit evidence only and do not enter scoring.
- `mock_sales_lines_nov15_17.csv`: 28 explicitly synthetic lines. Nov 15 copies the cleaned Nov 8 lines; Nov 16 copies Nov 9; Nov 17 copies Nov 10. This is a deterministic prior-week weekday replay, not observed sales.
- `scenario_sales_lines.csv`: included observed lines plus the 28 mock lines, with `provenance` and `mock_basis_date` columns.
- `mapping_review.csv`: unresolved source names, provisional SKU guesses, price-assisted matches, and source arithmetic discrepancies.
- `daily_coverage.csv`: 28 date-level coverage statuses.
- `forecast_product_day_panel.csv`: 104 × 28 SKU/date rows, retaining unknown actuals as blank. Nov 1 is zero because the owner said the store was closed. Nov 6 is zero only as a scenario assumption after excluding its invalid sole receipt.

The two late-November sales sheets were treated as distinct sources. There were no exact cross-sheet matches on date, article, normalized unit, quantity, and amount.

## Exploratory metrics

- `scenario_daily_by_date_unit.csv`: per-date product-level WAPE and bias by inventory unit.
- `scenario_weekly_by_unit.csv`: nonoverlapping 7-day product-total WAPE and bias by inventory unit.
- `scenario_28day_metrics_by_unit.csv`: pooled daily, pooled weekly, and full 28-day product-total WAPE and bias by inventory unit.

These calculations follow the app's `bucketDays` method: sum absolute errors at each product/day, product/week, or product/28-day bucket, then divide by total actual units in that inventory-unit group. Bias is `(forecast − actual) / actual`. Zero actual totals have blank percentages.

**These are scenario diagnostics, not certified forecast accuracy.** The mock dates, 135 unresolved observed lines, 41 provisional mappings, and unverified zero-sale assumptions prevent an official score. The script uses mapped and provisional forecast-SKU lines and treats absent lines as zero in the scenario; unresolved lines may belong to forecast SKUs, so this assumption can materially inflate errors. Keep `synthetic_weekday_replay` separate from operational actuals.

## Rebuild

Run `python tool/clean_forecast_sales_2026.py`, then `python tool/score_forecast_scenario_28day.py` from the project root. The scripts read the source workbooks and frozen forecast extracts and write only to this output directory.

## Cold-start sensitivity test

`cold_start_sensitivity.csv` compares the frozen mean forecast with three hypothetical rules derived only from the Oct 13–26 training counts. The one-day bulk rule applies only when a product sold on one training day and had at least 20 training units; in this dataset it affects Blind Rivet alone (100 pieces on Oct 18). The `sparse_half` rule halves forecasts for products active on at most two training days. These rules were selected after inspecting this case and scored against the same partly synthetic scenario; they are exploratory, not independent validation or a deployed model change. Run `python tool/test_cold_start_bulk_guard.py` to reproduce.
