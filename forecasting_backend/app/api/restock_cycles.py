"""Read recent restock dates for the Store Restock Priorities cycle gate.

Kept out of ``adapters.py`` on purpose: ``SupabaseForecastAdapter``'s source
file is an input to the forecast implementation digest
(``job_materialization._implementation_digest``). Editing it would change the
identity the API host and the Azure worker/maintenance processes must agree
on. This module is not a digest input, so the gate can ship without touching
forecast jobs or snapshots.
"""

from __future__ import annotations

from datetime import datetime, timezone
from typing import Any, Mapping

RESTOCK_CYCLES_RPC = "forecast_restock_cycles_v1"


def _parse_timestamp(value: Any) -> datetime:
    text = str(value or "").strip().replace("Z", "+00:00")
    parsed = datetime.fromisoformat(text)
    return parsed if parsed.tzinfo is not None else parsed.replace(tzinfo=timezone.utc)


def parse_restock_cycle_rows(rows: Any) -> dict[str, list[datetime]]:
    """``[{product_id, restock_dates: [...]}, ...]`` -> ``{product_id: [datetime, ...]}``."""
    if not isinstance(rows, list):
        raise ValueError(f"{RESTOCK_CYCLES_RPC} returned an invalid row set")
    cycles: dict[str, list[datetime]] = {}
    for row in rows:
        if not isinstance(row, Mapping):
            continue
        product_id = str(row.get("product_id") or "").strip()
        dates = row.get("restock_dates")
        if not product_id or not isinstance(dates, list):
            continue
        cycles[product_id] = sorted(_parse_timestamp(value) for value in dates)
    return cycles


def load_restock_cycles(adapter: Any, session_token: str) -> dict[str, list[datetime]] | None:
    """Return restock dates per product, or ``None`` when they can't be read.

    Uses an adapter-provided ``load_restock_cycles`` when present (test doubles),
    otherwise the Supabase adapter's REST client. Adapters without either (for
    example the synthetic adapter) return ``None``: the gate stays off.
    """
    custom = getattr(adapter, "load_restock_cycles", None)
    if callable(custom):
        loaded = custom(session_token)
        return loaded if isinstance(loaded, dict) else None
    client = getattr(adapter, "_client", None)
    call_rows = getattr(client, "call_rpc_rows", None)
    if not callable(call_rows):
        return None
    return parse_restock_cycle_rows(
        call_rows(RESTOCK_CYCLES_RPC, {"p_session_token": session_token})
    )
