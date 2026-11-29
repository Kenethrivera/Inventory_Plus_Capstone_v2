"""Retrospective 14-day training / 28-day observed-sales evaluation.

Internal domain layer only. The caller must authenticate the admin, verify
receipt coverage and inventory evidence, and persist the resulting snapshot
server-side before loading evaluation observations. No recommendation, stock,
job, or approval records are written by this module.
"""
from __future__ import annotations

from dataclasses import dataclass
from datetime import date, datetime, timedelta, timezone
from decimal import Decimal
from hashlib import sha256
import json
from typing import Iterable, Literal
from zoneinfo import ZoneInfo

from app.data.models import DailyDemand
from app.forecasting.execution import DemandForecastExecutionInput, DemandForecastExecutor
from app.forecasting.models import (
    AvailabilityEvidence, AvailabilityStatus, DataProvenance,
    ForecastProduct, HistoricalDemandDataset,
)

MANILA = ZoneInfo("Asia/Manila")
TRAINING_DAYS = 14
HORIZON_DAYS = 28
MODEL_KEYS = frozenset({"mean28", "lightgbm", "blend", "seasonal_experimental"})
SCHEMA_VERSION = "historical-evaluation-v1"
Availability = Literal["in_stock", "stockout", "unknown"]


def _days(start: date, count: int) -> tuple[date, ...]:
    return tuple(start + timedelta(days=i) for i in range(count))


def _digest(payload: object) -> str:
    raw = json.dumps(payload, sort_keys=True, separators=(",", ":"), ensure_ascii=False)
    return sha256(raw.encode("utf-8")).hexdigest()


def _quantity(value: Decimal) -> str:
    if not isinstance(value, Decimal) or not value.is_finite() or value < 0:
        raise ValueError("Sales and forecast quantities must be finite nonnegative Decimals")
    return format(value, "f")


@dataclass(frozen=True)
class SalesDay:
    """One calendar day, established by a trusted receipt/coverage source.

    None quantity means incomplete/unverified coverage. A verified zero must
    have an explicit zero quantity and coverage reference. Availability can
    remain unknown; a stockout requires separate supporting evidence.
    References are audit identifiers, not proof by themselves.
    """
    business_date: date
    location_id: str
    product_id: str
    unit: str
    quantity: Decimal | None
    completed_order_count: int | None
    coverage_ref: str | None
    availability: Availability = "unknown"
    availability_ref: str | None = None

    def validate(self, product: ForecastProduct) -> None:
        if (self.location_id, self.product_id, self.unit) != (
            product.location_id, product.product_id, product.unit
        ):
            raise ValueError("Sales day is outside the forecast product/location/unit scope")
        if self.availability not in ("in_stock", "stockout", "unknown"):
            raise ValueError("Invalid stock availability status")
        if self.availability != "unknown" and not (self.availability_ref or "").strip():
            raise ValueError("Known stock availability requires an evidence reference")
        if self.quantity is None:
            if self.completed_order_count is not None:
                raise ValueError("Unverified sales must not supply an order count")
        else:
            _quantity(self.quantity)
            if not (self.coverage_ref or "").strip():
                raise ValueError("Verified sales, including zero, require a coverage reference")
            if type(self.completed_order_count) is not int or self.completed_order_count < 0:
                raise ValueError("Verified sales require a nonnegative integer order count")
            if self.quantity > 0 and self.completed_order_count == 0:
                raise ValueError("Positive completed sales require a completed order count")

    def payload(self) -> dict[str, object]:
        return {
            "business_date": self.business_date.isoformat(),
            "location_id": self.location_id, "product_id": self.product_id,
            "unit": self.unit,
            "quantity": None if self.quantity is None else _quantity(self.quantity),
            "completed_order_count": self.completed_order_count,
            "coverage_ref": self.coverage_ref, "availability": self.availability,
            "availability_ref": self.availability_ref,
        }


def _index_days(product: ForecastProduct, rows: Iterable[SalesDay],
                expected: tuple[date, ...]) -> dict[date, SalesDay]:
    allowed = set(expected)
    result: dict[date, SalesDay] = {}
    for row in rows:
        row.validate(product)
        if row.business_date not in allowed:
            raise ValueError("Sales day is outside the requested date window")
        if row.business_date in result:
            raise ValueError("Duplicate sales day")
        result[row.business_date] = row
    return result


@dataclass(frozen=True)
class FrozenHistoricalForecast:
    product: ForecastProduct
    training_start: date
    training_end: date
    generated_at: datetime
    requested_model: str
    actual_model: str
    model_version: str
    fallback_reason: str | None
    experimental_fallback_reason: str | None
    cold_start: bool
    cold_start_reason: str | None
    history_sample_days: int
    training_input_digest: str
    training_unknown_availability_days: int
    training_stockout_days: int
    provenance: DataProvenance
    # Daily predictions in ascending order beginning the day after training_end.
    predictions: tuple[Decimal, ...]
    warnings: tuple[str, ...]

    @property
    def period_start(self) -> date:
        return self.training_end + timedelta(days=1)

    @property
    def period_end(self) -> date:
        return self.training_end + timedelta(days=HORIZON_DAYS)

    def payload(self) -> dict[str, object]:
        return {
            "schema_version": SCHEMA_VERSION,
            "evaluation_type": "retrospective_backtest",
            "business_timezone": "Asia/Manila",
            "location_id": self.product.location_id,
            "product_id": self.product.product_id,
            "product_name": self.product.product_name,
            "sku": self.product.sku, "unit": self.product.unit,
            "training_start": self.training_start.isoformat(),
            "training_end": self.training_end.isoformat(),
            "forecast_period_start": self.period_start.isoformat(),
            "forecast_period_end": self.period_end.isoformat(),
            "generated_at": self.generated_at.isoformat(),
            "requested_model": self.requested_model,
            "actual_model": self.actual_model, "model_version": self.model_version,
            "fallback_reason": self.fallback_reason,
            "experimental_fallback_reason": self.experimental_fallback_reason,
            "cold_start": self.cold_start, "cold_start_reason": self.cold_start_reason,
            "history_sample_days": self.history_sample_days,
            "training_input_digest": self.training_input_digest,
            "training_unknown_availability_days": self.training_unknown_availability_days,
            "training_stockout_days": self.training_stockout_days,
            "data_provenance": self.provenance.value,
            "predictions": [
                {"date": day.isoformat(), "quantity": _quantity(quantity)}
                for day, quantity in zip(_days(self.period_start, HORIZON_DAYS),
                                         self.predictions, strict=True)
            ],
            "warnings": list(self.warnings),
        }

    @property
    def snapshot_digest(self) -> str:
        return _digest(self.payload())


def freeze_historical_forecast(
    *, product: ForecastProduct, training_end: date, training_rows: Iterable[SalesDay],
    executor: DemandForecastExecutor, provenance: DataProvenance,
    requested_model: str = "blend",
) -> FrozenHistoricalForecast:
    """Generate from the 14 training days ONLY; never accept evaluation sales.

    The supplied executor must be the existing configured operational executor.
    The actual wall-clock generation timestamp is not the historical origin.
    This function is internal and must not be exposed to arbitrary client inputs.
    """
    if requested_model not in MODEL_KEYS:
        raise ValueError("Unknown requested model")
    if not isinstance(provenance, DataProvenance):
        raise ValueError("Trusted real/synthetic data provenance is required")
    training_start = training_end - timedelta(days=TRAINING_DAYS - 1)
    expected = _days(training_start, TRAINING_DAYS)
    origin = datetime.combine(training_end + timedelta(days=1), datetime.min.time(), MANILA)
    if origin > datetime.now(timezone.utc):
        raise ValueError("Training window has not ended")
    indexed = _index_days(product, training_rows, expected)
    missing = [day.isoformat() for day in expected
               if day not in indexed or indexed[day].quantity is None]
    if missing:
        raise ValueError("Incomplete training coverage: " + ", ".join(missing))
    rows = tuple(indexed[day] for day in expected)
    stockout_days = sum(row.availability == "stockout" for row in rows)
    unknown_days = sum(row.availability == "unknown" for row in rows)
    if stockout_days == TRAINING_DAYS:
        raise ValueError("No uncensored training days; demand is unknown")
    observations = tuple(
        DailyDemand(business_date=row.business_date, location_id=product.location_id,
                    product_id=product.product_id, product_name=product.product_name,
                    sku=product.sku, unit=product.unit, quantity=row.quantity,
                    completed_order_count=row.completed_order_count)
        for row in rows
        if row.quantity is not None and row.completed_order_count is not None
    )
    evidence = tuple(
        AvailabilityEvidence(row.business_date, AvailabilityStatus(row.availability))
        for row in rows if row.availability != "unknown"
    )
    history = HistoricalDemandDataset(
        product=product, history_start=training_start, history_end=training_end,
        observations=observations, availability_evidence=evidence, provenance=provenance,
    )
    execution = executor.execute(DemandForecastExecutionInput(
        history=history, model=requested_model, horizon_days=HORIZON_DAYS,
        as_of=origin, source_data_as_of=origin, preliminary_horizon_days=HORIZON_DAYS,
    ))
    forecasts = execution.requested_forecasts
    if len(forecasts) != HORIZON_DAYS:
        raise ValueError("Existing forecast executor returned an invalid horizon")
    metadata = forecasts[0].metadata
    if metadata.history_start != training_start or metadata.history_end != training_end:
        raise ValueError("Forecast metadata does not match the frozen training bounds")
    if metadata.data_provenance is not provenance:
        raise ValueError("Forecast provenance does not match the training input")
    if metadata.history_days_available != TRAINING_DAYS or metadata.forecast_horizon_days != HORIZON_DAYS:
        raise ValueError("Forecast metadata does not match the protocol")
    if metadata.sample_days_used <= 0:
        raise ValueError("Forecast has no usable historical observations")
    for day, value in zip(_days(origin.date(), HORIZON_DAYS), forecasts, strict=True):
        if (value.forecast_date != day or value.location_id != product.location_id
                or value.product_id != product.product_id or value.unit != product.unit
                or value.metadata != metadata):
            raise ValueError("Forecast series has inconsistent dates, scope or metadata")
        _quantity(value.quantity)
    # The short-history protocol is specifically a cold-start Mean28 evaluation.
    # Reject unexpected model changes instead of silently reporting them as comparable.
    if metadata.model_name not in {"mean28", "mean28_fallback"} or not metadata.is_cold_start:
        raise ValueError("14-day protocol expected the existing cold-start Mean28 path")
    warnings = tuple(dict.fromkeys((*metadata.data_quality.warnings,
        "retrospective_backtest_not_a_forecast_issued_on_historical_date",
        "accuracy_target_is_observed_completed_sales_not_unconstrained_demand",
    )))
    return FrozenHistoricalForecast(
        product=product, training_start=training_start, training_end=training_end,
        generated_at=datetime.now(timezone.utc), requested_model=requested_model,
        actual_model=metadata.model_name, model_version=metadata.model_version,
        fallback_reason=metadata.fallback_reason,
        experimental_fallback_reason=execution.experimental_fallback_reason,
        cold_start=metadata.is_cold_start,
        cold_start_reason=(metadata.cold_start_reason.value if metadata.cold_start_reason else None),
        history_sample_days=metadata.sample_days_used,
        training_input_digest=_digest({"provenance": provenance.value,
                                     "rows": [row.payload() for row in rows]}),
        training_unknown_availability_days=unknown_days, training_stockout_days=stockout_days,
        provenance=provenance, predictions=tuple(value.quantity for value in forecasts),
        warnings=warnings,
    )


@dataclass(frozen=True)
class WindowMetrics:
    horizon_days: int
    status: str
    verified_days: int
    missing_dates: tuple[str, ...]
    unknown_availability_days: int
    stockout_days: int
    predicted_total: Decimal | None = None
    actual_total: Decimal | None = None
    daily_absolute_error: Decimal | None = None
    cumulative_absolute_error: Decimal | None = None
    signed_error: Decimal | None = None

    @property
    def daily_wape(self) -> Decimal | None:
        return self._percent(self.daily_absolute_error)

    @property
    def cumulative_wape(self) -> Decimal | None:
        return self._percent(self.cumulative_absolute_error)

    @property
    def signed_bias(self) -> Decimal | None:
        return self._percent(self.signed_error)

    def _percent(self, numerator: Decimal | None) -> Decimal | None:
        if numerator is None or self.actual_total is None or self.actual_total <= 0:
            return None
        return numerator / self.actual_total * Decimal(100)


@dataclass(frozen=True)
class HistoricalEvaluation:
    snapshot_digest: str
    product: ForecastProduct
    training_end: date
    provenance: DataProvenance
    actual_model: str
    model_version: str
    evaluated_at: datetime
    actual_input_digest: str
    actual_rows: tuple[SalesDay, ...]
    first_14_days: WindowMetrics
    full_28_days: WindowMetrics


def evaluate_frozen_forecast(*, snapshot: FrozenHistoricalForecast,
                             actual_rows: Iterable[SalesDay],
                             actual_provenance: DataProvenance) -> HistoricalEvaluation:
    """Score saved daily predictions without executing any forecasting model."""
    if actual_provenance is not snapshot.provenance:
        raise ValueError("Evaluation and training provenance must match")
    if len(snapshot.predictions) != HORIZON_DAYS:
        raise ValueError("Invalid frozen forecast horizon")
    for value in snapshot.predictions:
        _quantity(value)
    dates = _days(snapshot.period_start, HORIZON_DAYS)
    indexed = _index_days(snapshot.product, actual_rows, dates)
    evaluated_at = datetime.now(timezone.utc)
    today = evaluated_at.astimezone(MANILA).date()
    if any(day >= today and row.quantity is not None for day, row in indexed.items()):
        raise ValueError("A current or future business day cannot be marked complete")

    def window(count: int) -> WindowMetrics:
        days = dates[:count]
        valid = [indexed[day] for day in days if day in indexed and indexed[day].quantity is not None]
        missing = tuple(day.isoformat() for day in days
                        if day not in indexed or indexed[day].quantity is None)
        unknown = sum(row.availability == "unknown" for row in valid)
        stockouts = sum(row.availability == "stockout" for row in valid)
        if days[-1] >= today:
            return WindowMetrics(count, "awaiting_completion", len(valid), missing, unknown, stockouts)
        if missing:
            return WindowMetrics(count, "incomplete_verified_coverage", len(valid), missing, unknown, stockouts)
        actual = tuple(row.quantity for row in valid if row.quantity is not None)
        predicted = snapshot.predictions[:count]
        total_actual = sum(actual, Decimal(0))
        total_predicted = sum(predicted, Decimal(0))
        signed = total_predicted - total_actual
        daily_absolute = sum((abs(p - a) for p, a in zip(predicted, actual, strict=True)), Decimal(0))
        return WindowMetrics(count, "completed_zero_sales" if total_actual == 0 else "completed_evaluable",
                             count, (), unknown, stockouts, total_predicted, total_actual,
                             daily_absolute, abs(signed), signed)

    rows = tuple(indexed[day] for day in dates if day in indexed)
    return HistoricalEvaluation(
        snapshot.snapshot_digest, snapshot.product, snapshot.training_end, snapshot.provenance,
        snapshot.actual_model, snapshot.model_version, evaluated_at,
        _digest({"provenance": actual_provenance.value, "rows": [row.payload() for row in rows]}),
        rows, window(14), window(28),
    )


def summarize_by_unit(evaluations: Iterable[HistoricalEvaluation], *, horizon_days: int,
                      active_only: bool = False) -> list[dict[str, object]]:
    """Pool numerator/denominator within the same unit, never across units.

    Default includes the absolute errors of complete zero-sales products in
    pooled WAPE. active_only=True explicitly excludes those products for an
    active-SKU-only comparison; both scopes disclose all exclusion counts.
    """
    if horizon_days not in (14, 28):
        raise ValueError("Horizon must be 14 or 28 days")
    groups: dict[str, list[WindowMetrics]] = {}
    seen: set[tuple[str, str]] = set()
    protocol = None
    for evaluation in evaluations:
        identity = (evaluation.product.location_id, evaluation.product.product_id)
        if identity in seen:
            raise ValueError("Each product/location may appear only once per summary")
        seen.add(identity)
        current = (evaluation.product.location_id, evaluation.training_end,
                   evaluation.provenance, evaluation.actual_model, evaluation.model_version)
        if protocol is not None and current != protocol:
            raise ValueError("Cannot pool different locations, origins, provenance or actual models")
        protocol = current
        metric = evaluation.first_14_days if horizon_days == 14 else evaluation.full_28_days
        groups.setdefault(evaluation.product.unit, []).append(metric)
    output = []
    for unit, metrics in sorted(groups.items()):
        complete = [m for m in metrics if m.status in ("completed_evaluable", "completed_zero_sales")]
        zero = sum(m.status == "completed_zero_sales" for m in complete)
        included = [m for m in complete if not active_only or m.status == "completed_evaluable"]
        # Complete windows always have these numerators and totals.
        def total(field: str) -> Decimal:
            return sum((getattr(m, field) for m in included), Decimal(0))
        actual = total("actual_total")
        def percent(field: str) -> Decimal | None:
            return total(field) / actual * Decimal(100) if actual > 0 else None
        output.append({"unit": unit, "horizon_days": horizon_days,
                       "scope": "active_products_only" if active_only else "all_complete_products",
                       "product_count": len(metrics), "included_count": len(included),
                       "incomplete_count": len(metrics) - len(complete), "zero_sales_count": zero,
                       "actual_total": actual if included else None,
                       "predicted_total": total("predicted_total") if included else None,
                       "daily_wape": percent("daily_absolute_error"),
                       "cumulative_wape": percent("cumulative_absolute_error"),
                       "signed_bias": percent("signed_error")})
    return output
