"""Historical business cutoff, restricted to the archived simulation project.

The returned date is a data cutoff. Job created_at/started_at/completed_at remain
real database/worker timestamps.
"""
from __future__ import annotations

import os
from datetime import date, datetime, timedelta
from urllib.parse import urlparse

ALLOWED_PROJECT = "skhguhocqjdhtsplncri.supabase.co"
ORIGINS = frozenset((date(2025, 8, 13), date(2025, 10, 8), date(2025, 12, 3)))
EVALUATION_DATES = frozenset((date(2025, 9, 11),))


def selected_business_date() -> date | None:
    raw = os.environ.get("INVENTORY_SIMULATION_BUSINESS_DATE", "").strip()
    if not raw:
        return None
    url = (os.environ.get("SUPABASE_URL") or os.environ.get("FORECAST_SUPABASE_URL") or "").strip()
    if urlparse(url).hostname != ALLOWED_PROJECT:
        raise RuntimeError("Simulation business clock requires the archived simulation Supabase project")
    selected = date.fromisoformat(raw)
    if selected not in ORIGINS | EVALUATION_DATES:
        raise ValueError("Simulation business date must be an original forecast origin or verified evaluation date")
    return selected


def business_date(real_now: datetime) -> date:
    from zoneinfo import ZoneInfo
    origin = selected_business_date()
    return (origin if origin in EVALUATION_DATES else origin + timedelta(days=1)) if origin else real_now.astimezone(ZoneInfo("Asia/Manila")).date()
