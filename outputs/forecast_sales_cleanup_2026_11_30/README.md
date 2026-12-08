# Forecast sales cleanup, 2026-10-27 through 2026-11-09

Source workbooks: `Paint_and_Hardware_Materials_Transcription-v7.xlsx` (`All Items`) and `Sales_Categorized_Fixed_v3 (1) (1).xlsx` (`Nov 2-9`) in `C:\Users\USER\Downloads\DATASET`. Originals were not edited. The database catalog and frozen mean28 forecast were read on 2026-11-30.

## Files

- `cleaned_sales_lines.csv`: 265 positive-quantity source lines, with source location, original article/unit/amount, normalized date/unit, SKU decision, and review flags.
- `mapping_review.csv`: unresolved/ambiguous lines and any flagged mapped lines, with candidate catalog products for human review. Suggestions are not assignments.
- `daily_coverage.csv`: source and mapped line counts by date.
- `forecast_product_day_panel.csv`: all 104 forecast SKUs across all 14 days (1,456 rows). Known matched sales are partial. Unknown actuals are blank; they are not converted to zero.

## Decisions and limits

- Nov 1 is recorded as `verified_store_closed_zero` for every forecast SKU, based on the store owner's statement. Daily WAPE is undefined on this date because total actual sales are zero. Its forecast error must be included in a complete 14-day numerator.
- Nov 6 receipt 0589 is 1 gallon and ₱690, but the source article is blank. The identity cannot be recovered from either supplied workbook or the embedded source transcription. It remains unresolved.
- 139 lines map to forecast SKUs; 33 map to catalog SKUs outside this frozen forecast; 90 are unresolved and 3 ambiguous. Six of the 139/33 mappings were selected by an exact catalog price among multiple historical candidates and are flagged for review.
- Eleven rows have a quantity × listed unit price different from the written amount. The written amount is preserved; no correction is inferred. Eighteen rows have blank articles and five have blank units.
- An absent product line on an open day is not yet treated as a verified zero because unresolved source lines could belong to that product.
- No complete 14-day WAPE is calculated from this file set until source identities, receipt coverage, stockouts, and zero-sale status are verified. Cleaning can raise or lower the measured WAPE.

## Evaluation formulas

Daily quantity WAPE: `sum(abs(forecast_units - actual_units)) / sum(actual_units)` across the defined product panel on that day. If the denominator is zero, report undefined, not 0%.

Seven-day quantity WAPE: first sum forecast and actual units for each SKU over the seven dates, then `sum(abs(product_week_forecast - product_week_actual)) / sum(product_week_actual)`. For Oct 27–Nov 9, the weeks are Oct 27–Nov 2 and Nov 3–9.

Fourteen-day daily-error WAPE: sum all product-day absolute errors / sum all actual product-day units. Fourteen-day cumulative WAPE: sum each product's 14-day units first, then calculate absolute errors. These are different metrics and should be labeled separately.
