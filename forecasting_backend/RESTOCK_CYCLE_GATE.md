# Restock cycle gate (Store Restock Priorities)

Implements the paper's rule: a restock decision uses the **last 3 restocks within
180 days** together with the **28-day LightGBM forecast**, and the cycle math is
**capped at the 28-day forecast horizon** so it can never contradict the forecast.

Store Restock Priorities (`GET /v1/forecasting/restock-priorities`) has final say
on whether, and how much, to restock. The Overview stock alerts only warn.

## What changed

| File | Change |
|---|---|
| `database/restock_cycle_reads_v1.sql` (new) | Read-only RPC `public.forecast_restock_cycles_v1(p_session_token text)` → `(product_id uuid, restock_dates timestamptz[])`. Admin session only (`private.require_app_session_v1`), `SECURITY DEFINER`, `search_path = pg_catalog`, execute granted to `anon, service_role` only. It returns the last 3 `transaction_history` rows per product in the session's location where `transaction_type = 'stock_in'`, `quantity_change > 0` and `created_at >= now() - 180 days`. |
| `app/api/restock_cycles.py` (new) | `load_restock_cycles(adapter, session_token)` calls the RPC once per ranking build through the Supabase adapter's REST client and returns `{product_id: [datetime, ...]}`. |
| `app/api/restock_priorities.py` | The gate (`_apply_restock_cycle_gate`) runs after `current_stock_analysis`. |
| `tests/test_restock_cycle_gate.py` (new) | Tests for the gate and the adapter parsing. |

**The forecast implementation digest is unchanged.** `adapters.py` is one of the
digest inputs in `job_materialization._implementation_digest`, which the API
host and the worker/maintenance processes must agree on. It is byte-identical to
before this change, and the new code lives only in files that are not digest
inputs. Forecast job identities and saved snapshots are not affected.

Nothing else changed: `adapters.py`, `preliminary.py`, `engine.py`, `snapshot_guidance.py`, the
serializers, the forecast models, jobs, worker, snapshots and WAPE tracking are
untouched, and so are the other endpoints.

## Gate logic (per product)

1. If the product has 3 restocks in the window:
   - `cycle_days` = mean gap between the 3 dates = (newest − oldest) / 2, **clamped to [1, 28]**.
   - `daily_demand` = `preliminary_restocking_insight.predicted_demand / 28`.
   - `cycle_reorder_point` = `daily_demand × cycle_days`.
   - If `available_inventory > cycle_reorder_point`, the status becomes `sufficient_inventory`, so the item is no longer actionable.
   - Otherwise the engine's status and suggested quantity are kept **unchanged**.
2. If there are fewer than 3 restocks, the preliminary insight is missing, the RPC is not installed, or the read fails, the result is exactly what the engine returns today.

The gate can only remove a restock. It never turns a `sufficient_inventory` item into an order and never changes a quantity.

New informational fields on each row (the Flutter parser ignores them):

- `restock_cycle_days`: string, e.g. `"7.00"`, or `null`.
- `cycle_reorder_point`: string, e.g. `"14.0000"`, or `null`.
- `restock_gate`: one of
  - `above_cycle_reorder_point`
  - `at_or_below_cycle_reorder_point`
  - `insufficient_restock_history`
  - `forecast_inputs_unavailable`
  - `restock_cycles_unavailable`
  - `null` (no completed forecast)

All existing top-level response keys and status values are unchanged.

## Deploy steps (collaborator)

1. **Apply the SQL** in the Supabase SQL editor (or with `psql`): run `database/restock_cycle_reads_v1.sql`.
   - It is additive and read-only. `CREATE FUNCTION` fails on purpose if the function already exists.
   - To check it: `select * from public.forecast_restock_cycles_v1('<admin session token>') limit 5;`
2. **Run the tests**, from `forecasting_backend/`:
   ```
   python -m pytest -q tests/test_restock_cycle_gate.py tests/test_restock_priorities.py tests/test_snapshot_guidance.py tests/test_preliminary_restocking_insight.py tests/test_snapshot_reads.py tests/test_daily_forecast_policy.py
   ```
3. **Redeploy the host that serves the FastAPI API** (`GET /v1/forecasting/restock-priorities`) the usual way. No new environment variables are needed.
   - Only the API process needs the new code. The forecast worker and maintenance services don't use it; deploying it there too is harmless, since the implementation digest is unchanged.
   - `deployment/ALL_MODEL_BUILD_AND_PILOT.md` describes the API on a local Windows host and the worker/maintenance on the Azure VM (`/opt/inventory-plus/forecasting_backend`). Use whichever is current.
   - The order of steps 1 and 3 doesn't matter. If the backend goes out before the SQL, the gate stays off (`restock_cycles_unavailable`) until the function exists.

## Expected behaviour after deploy

- Store Restock Priorities still loads with the same layout.
- It lists only items that are at or below their cycle reorder point. Items with fewer than 3 recent restocks show the unchanged engine result.
- Items whose stock covers their own restock cycle drop out of the actionable list. `total_count` falls accordingly.

## Rollback

- **Backend:** revert `restock_priorities.py`, or remove the `if cycles_loaded: ... else: ...` call inside `evaluate`, then redeploy the API. `restock_cycles.py` can stay; it is unused without that call.
- **SQL:** the function is harmless to leave in place. To remove it: `DROP FUNCTION public.forecast_restock_cycles_v1(text);`
