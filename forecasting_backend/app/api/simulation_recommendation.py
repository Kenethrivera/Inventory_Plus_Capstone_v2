"""Trusted Location 1 recommendation evidence for the frozen simulation clock.

The saved forecast is decoded and the existing preliminary calculator is run
against current stock. No forecasting model is fitted or published here.
"""
from __future__ import annotations

from datetime import date, datetime, time, timedelta, timezone
from decimal import Decimal
from typing import Any, Mapping
from uuid import UUID
from zoneinfo import ZoneInfo

from app.simulation.business_clock import selected_business_date

from .contracts import (
    DataUnavailableError,
    RecommendationConflictError,
    SessionProfile,
    TrustedRecommendationSnapshot,
)
from .job_materialization import _implementation_digest
from .snapshot_guidance import current_stock_analysis


LOCATION_ID = "5720f8c6-63e4-4422-924c-f12e096dcebb"
BUSINESS_DATE = date(2025, 9, 11)
BUSINESS_NOW = datetime.combine(BUSINESS_DATE, time.min, ZoneInfo("Asia/Manila"))


def enabled_for(location_id: str) -> bool:
    # selected_business_date also verifies the simulation Supabase hostname.
    return location_id == LOCATION_ID and selected_business_date() == BUSINESS_DATE


def trusted_saved_recommendation(
    *, snapshots: Any, adapter: Any, service: Any, profile: SessionProfile,
    session_token: str, product_id: str, result_id: UUID, now: datetime,
) -> TrustedRecommendationSnapshot:
    if not enabled_for(profile.location_id) or now != BUSINESS_NOW:
        raise DataUnavailableError("Simulation recommendation clock is unavailable")
    page = snapshots.product(
        location_id=profile.location_id, product_id=product_id,
        model_key="lightgbm",
    )
    items = page.get("items")
    if not isinstance(items, list) or len(items) != 1:
        raise DataUnavailableError("Current saved LightGBM result is unavailable")
    item = items[0]
    snapshot = item.get("snapshot")
    product = item.get("product")
    job = item.get("job")
    if (
        item.get("status") != "completed"
        or not isinstance(snapshot, Mapping)
        or not isinstance(product, Mapping)
        or not isinstance(job, Mapping)
        or job.get("status") != "succeeded"
        or product.get("location_id") != profile.location_id
        or product.get("product_id") != product_id
        or snapshot.get("result_id") != str(result_id)
        or snapshot.get("as_of_business_date") != BUSINESS_DATE.isoformat()
        or snapshot.get("forecast_start_date") != BUSINESS_DATE.isoformat()
        or snapshot.get("forecast_end_date") != (BUSINESS_DATE + timedelta(days=27)).isoformat()
        or snapshot.get("history_window_days") != 365
        or snapshot.get("horizon_days") != 28
    ):
        raise RecommendationConflictError("Saved forecast result is stale or outside this simulation cycle")
    model = snapshot.get("requested_model")
    revisions = snapshot.get("source_revisions")
    if (
        not isinstance(model, Mapping)
        or model.get("key") != "lightgbm"
        or model.get("version") != "1"
        or model.get("implementation_digest") != _implementation_digest()
        or not isinstance(revisions, Mapping)
        or not isinstance(revisions.get("sales_revision"), int)
        or not isinstance(revisions.get("product_revision"), int)
    ):
        raise RecommendationConflictError("Saved forecast identity or revisions do not match the current implementation")
    try:
        source_at = datetime.fromisoformat(str(snapshot["source_data_as_of"]).replace("Z", "+00:00"))
        created_at = datetime.fromisoformat(str(snapshot["created_at"]).replace("Z", "+00:00"))
    except (KeyError, TypeError, ValueError) as error:
        raise DataUnavailableError("Saved forecast timestamps are invalid") from error
    if (
        source_at.tzinfo is None or source_at != BUSINESS_NOW
        or created_at.tzinfo is None
        or created_at > datetime.now(timezone.utc) + timedelta(minutes=5)
    ):
        raise RecommendationConflictError("Saved forecast is outside the authorized simulation clock")

    context = adapter.load_operational_context(
        profile=profile, session_token=session_token,
        product_id=product_id, now=now,
    )
    analysis = current_stock_analysis(
        service=service, profile=profile, context=context,
        snapshot={**snapshot, "product_id": product_id,
                  "location_id": profile.location_id}, now=now,
    )
    forecast = analysis["forecast"]
    insight = analysis["preliminary_restocking_insight"]
    if (
        forecast["requested_model"] != "lightgbm"
        or forecast["model"] != "lightgbm"
        or forecast["period_start"] != BUSINESS_DATE.isoformat()
        or forecast["period_end"] != (BUSINESS_DATE + timedelta(days=27)).isoformat()
        or forecast["horizon_days"] != 28
        or insight["forecast_basis"]["model"] != "lightgbm"
        or insight["forecast_basis"]["version"] != "1"
        or insight["reliability"] != "normal"
        or any(insight[key] is None for key in (
            "predicted_demand", "available_inventory", "suggested_restock_quantity"
        ))
    ):
        raise DataUnavailableError("A complete current LightGBM recommendation is required")
    try:
        demand = Decimal(str(insight["predicted_demand"]))
        stock = Decimal(str(insight["available_inventory"]))
        quantity = Decimal(str(insight["suggested_restock_quantity"]))
    except (ValueError, TypeError) as error:
        raise DataUnavailableError("Current recommendation quantities are invalid") from error
    if not all(value.is_finite() and value >= 0 for value in (demand, stock, quantity)):
        raise DataUnavailableError("Current recommendation quantities are invalid")
    return TrustedRecommendationSnapshot(
        location_id=profile.location_id,
        product_id=product_id,
        forecast_model="lightgbm",
        forecast_version="1",
        training_history_days=365,
        experimental_model=False,
        forecast_generated_at=BUSINESS_NOW,
        forecast_source_data_as_of=source_at,
        planning_horizon_days=28,
        forecast_period_start=BUSINESS_DATE,
        forecast_period_end=BUSINESS_DATE + timedelta(days=27),
        predicted_demand=demand,
        available_inventory=stock,
        recommended_restock_quantity=quantity,
        inventory_unit=str(insight["inventory_unit"]),
        assumptions=tuple(str(value) for value in insight["assumptions"]),
    )
