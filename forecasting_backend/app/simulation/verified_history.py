"""Decode the existing verified simulation RPC; no synthetic fixtures or fabricated sales."""
from datetime import date, timedelta
from decimal import Decimal
from app.api.contracts import DataUnavailableError
from app.data.models import DailyDemand
from app.forecasting.models import (AvailabilityEvidence, AvailabilityStatus,
    ForecastProduct, HistoricalDemandDataset)


def verified_history(payload, *, product, business_date, history_days):
    if (not isinstance(payload, dict) or payload.get("classification") != "simulation"
            or payload.get("verified_sales_coverage") is not True
            or payload.get("product_id") != product.product_id
            or payload.get("location_id") != product.location_id
            or payload.get("unit") != product.unit
            or payload.get("product_name") != product.product_name
            or payload.get("sku") != product.sku):
        raise DataUnavailableError("Verified simulation input scope/coverage mismatch")
    start = date.fromisoformat(payload["history_start"])
    end = date.fromisoformat(payload["history_end_exclusive"])
    if end != business_date or not business_date-timedelta(days=history_days) <= start < end:
        raise DataUnavailableError("Verified simulation history bounds mismatch")
    observations = []
    evidence = []
    for row in payload["sales"]:
        day = date.fromisoformat(row["business_date"])
        quantity = Decimal(str(row["quantity"]))
        count = int(row["completed_order_count"])
        if not start <= day < end or not quantity.is_finite() or quantity <= 0 or count <= 0:
            raise DataUnavailableError("Invalid verified simulation sale")
        observations.append(DailyDemand(business_date=day, location_id=product.location_id,
            product_id=product.product_id, product_name=product.product_name, unit=product.unit,
            quantity=quantity, completed_order_count=count, sku=product.sku))
    for row in payload["availability"]:
        day = date.fromisoformat(row["business_date"])
        if not start <= day < end:
            raise DataUnavailableError("Invalid verified availability date")
        if row["status"] == "unknown":
            continue
        evidence.append(AvailabilityEvidence(day, AvailabilityStatus(row["status"])))
    # REAL here means observations retrieved from persisted orders, not real client demand.
    # The database classification remains simulation and the environment is isolated.
    return HistoricalDemandDataset.from_real_observations(product=product,
        history_start=start, history_end=end-timedelta(days=1), observations=observations,
        availability_evidence=evidence)
