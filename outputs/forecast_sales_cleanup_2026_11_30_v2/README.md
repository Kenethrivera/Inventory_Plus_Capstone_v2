# Revised forecast sales cleanup, Oct 27–Nov 9, 2026

This version applies the owner's instruction to treat Nov 1 as a closed zero-sales day and to exclude the erroneous Nov 6 receipt from evaluation. Source workbooks and the Supabase database were not changed.

## Outputs

- `cleaned_sales_lines.csv`: 264 included source lines, with original article, unit, amount, source row, standardized date/unit, assigned SKU, method, and review flags.
- `excluded_sales_lines.csv`: the single Nov 6 receipt 0589 line (blank article, 1 gallon, ₱690), retained only as audit evidence.
- `mapping_review.csv`: unresolved lines, provisional best guesses, price-based matches, and arithmetic/blank-field flags.
- `daily_coverage.csv`: 14-day status and match coverage. Nov 6 is `excluded_user_identified_error`.
- `forecast_product_day_panel.csv`: 104 forecast products × 14 dates. Nov 1 actuals are verified zero; Nov 6 actuals are blank and excluded.

## Match status

| Status | Lines | Meaning |
|---|---:|---|
| `mapped_forecast` | 145 | Identity supported by historical source mapping, catalog name/unit, or curated unique alias. |
| `mapped_outside_forecast` | 38 | Product identified, but absent from the frozen 104-product forecast. |
| `provisional_forecast` | 17 | Best-guess SKU in the forecast; review before official scoring. |
| `provisional_other` | 8 | Best-guess SKU outside the forecast; review before official scoring. |
| `unresolved` | 56 | No defensible catalog identity; 17 of these have blank article names. |

Six mapped lines use unique catalog price to distinguish an otherwise ambiguous historical name; they carry `price_based_identity_review`. Eleven source lines have written amounts that disagree with quantity × listed price. The original amounts are preserved.

The `candidate_skus` field is advisory. A vague name or a missing catalog variant is not assigned to a different color, formulation, or package solely to fill a cell. Provisional mappings are excluded from the `known_actual` values in the product-day panel until reviewed.

## Scoring

Nov 1 has zero actual sales, so its individual daily WAPE is undefined, but its forecast error belongs in an otherwise complete 14-day error numerator. Nov 6 is excluded from evaluation by owner instruction; report any resulting score as a **13-day evaluated-window WAPE**, not a complete 14-day WAPE. Remaining unresolved/provisional lines and zero-sale coverage must be resolved or explicitly scoped before calculating an official WAPE.
