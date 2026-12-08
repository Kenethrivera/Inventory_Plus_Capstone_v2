# Phase 6 second-location status — import paused

Simulation project: `skhguhocqjdhtsplncri`. Original second-location ID:
`1c9820d2-00e2-59fb-a604-6445d3490195`; mapped simulation location:
`e87bda87-9bb0-5ee5-829e-a5e4d3ae9102`.

The original seed-2606 policy, training, and holdout source hashes still match
their manifest. The training-only option in `tool/build_stage6a_operational_sql.py`
emits bootstrap plus atomic 500-statement training batches, without release
files. Training ends August 13, 2025. Database triggers allow those Location 2
dates under an explicit training-import flag; August 14–September 10 holdout
inserts require an exact-day flag and a recorded gate for 400 frozen forecasts.
The Location 1 Phase F date guard remains in place.

## Completed and reconciled so far

| Measure | Location 2 now | Original full training source |
| --- | ---: | ---: |
| Products | 100 | 100 |
| Replenishment configurations | 100 | 100 |
| Completed training orders | 2,022 | 37,190 |
| Training sales units | 11,306 | 190,771 |
| Stock movements imported | 2,482 | Pending full reconciliation |
| Availability intervals imported | 2,974 | Pending full reconciliation |
| Training product days | Partial | 59,100 |
| Final inventory units | Not applied | 4,036 |
| Forecast jobs/results | 0/0 | 400 results required before holdout |
| Holdout orders | 0 | Not released |

The first 13 generated training batches were applied; batch 14 is the next
resume point. The 100 product rows still show zero initial quantity because
final balances must be applied only after all training batches reconcile.
The temporary generated SQL directory was removed after the review block,
freeing 98,128,267 bytes; the source and generator remain for regeneration.
The Location 2 Admin profile `forecast_sim_admin_2` was created with the
existing simulation Admin credential but is **inactive** while the import is
incomplete. It has no active sessions. Location 1 remains operational: 100
products, 4,070 final inventory units, 413 stored forecast results, and the
same independently verified 400-result fingerprint
`191295891310008b2a8f5619651804a2`. The older stated fingerprint
`5a5f188e0f851d98ade6bc19f7358af7` uses an unspecified recipe; it was
not used as an import gate.

## Approval review blocker

Automatic approval review repeatedly rejected generated Location 2 training
batches 14–16 as allegedly containing post-August 13 order/stock events and
holdout data. A read-only inspection found that their latest order or stock
event is August 11. The sole August 14 timestamp is the **exclusive end** of
one August 13 availability interval. The user explicitly approved retrying
that checked batch, but automatic review rejected the retry as broader than
the approval. No further import was attempted. The blocked operation is the
persistent insert of training orders, movements, availability, and provenance
from those generated SQL files.

One earlier retry exposed a resumability issue in the original generator:
`forecast_order_provenance_v1` keys include `recorded_at`, so replaying an
`ON CONFLICT DO NOTHING` row with a new `now()` can create duplicates. There
are 2,361 Location 2 provenance rows for 2,022 distinct orders, or 339 extra
same-classification, same-evidence rows. All 2,022 orders have provenance and
order-history rows. The generator now uses `WHERE NOT EXISTS` on location,
order, classification, and evidence reference to prevent more duplicates on
resume. Existing duplicate rows were left in place pending controlled
reconciliation; no Location 1 row was changed.

## Remaining work after review unblocks the training import

Regenerate training SQL with:

```powershell
.\forecasting_backend\.venv3123\Scripts\python.exe -m tool.build_stage6a_operational_sql --location-index 2 --training-only --output .\.runtime\stage6a_second_training
```

Then resume at `training_0014.sql`, finish the bounded training batches,
apply training coverage and final balances, and reconcile all original sales
and stock movements before activating the Location 2 Admin or preparing
forecasts. Only then queue and complete 100 jobs for each of the four existing
models, verify and record the 400-result fingerprint, release the 28 holdout
days under the frozen gate, advance Location 2's database read clock to
September 11, and calculate separate and pooled metrics. No Location 2
accuracy or combined accuracy number is valid yet.

The existing Location 1 API and Flutter restart commands remain:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tool\start_stage6a_forecasting_api.ps1
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tool\start_stage6a_flutter_web.ps1
```

For a future authorized Location 2 forecast batch after full reconciliation,
`tool/run_stage6a_bulk_forecasts.ps1` accepts `-LocationIndex 2` and keeps
its state file separate from Location 1. Do not run it in the current partial
state.
