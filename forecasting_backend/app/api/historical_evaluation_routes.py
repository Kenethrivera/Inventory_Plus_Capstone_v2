"""Opt-in staging-only historical forecast API; no operational writes."""
from __future__ import annotations

from dataclasses import asdict
from datetime import date, datetime, timedelta
from decimal import Decimal, InvalidOperation
from hashlib import sha256
import logging
import os
from pathlib import Path
from typing import Literal
from uuid import UUID

import httpx
from fastapi import FastAPI, Header, HTTPException
from pydantic import BaseModel

from app.forecasting.models import DataProvenance, ForecastProduct
from .contracts import AuthenticationError, AuthorizationError, DataUnavailableError
from .historical_evaluation import (
    FrozenHistoricalForecast, SalesDay, _digest, evaluate_frozen_forecast,
    freeze_historical_forecast, summarize_by_unit,
)
from .job_materialization import _implementation_digest
from .service import ForecastAnalysisService
from .settings import ApiSettings

LOG = logging.getLogger(__name__)
STAGING_URL = "https://skhguhocqjdhtsplncri.supabase.co"
TRAINING_END = date(2026, 10, 26)
CLASSIFICATION = "simulation"
PROVENANCE = DataProvenance.SYNTHETIC


class SummaryRequest(BaseModel):
    snapshot_ids: list[UUID]


def _object(value):
    if not isinstance(value, dict):
        raise ValueError("Expected an object")
    return value


def _uuid(value):
    return str(UUID(str(value)))


def _text(value):
    if not isinstance(value, str) or not value.strip():
        raise ValueError("Required text is missing")
    return value


def _optional_text(value):
    return None if value is None else _text(value)


def _decimal(value):
    if not isinstance(value, str):
        raise ValueError("Expected a decimal string")
    result = Decimal(value)
    if not result.is_finite() or result < 0:
        raise ValueError("Invalid quantity")
    return result


def _date(value):
    return date.fromisoformat(_text(value))


def _product(value):
    return ForecastProduct(location_id=_uuid(value['location_id']),
                           product_id=_uuid(value['product_id']),
                           product_name=_text(value['product_name']),
                           unit=_text(value['unit']), sku=_optional_text(value['sku']))


def _rows(value, product, start, count):
    if not isinstance(value, list) or len(value) != count:
        raise ValueError("Unexpected daily row count")
    rows = []
    for index, raw in enumerate(value):
        raw = _object(raw)
        row = SalesDay(business_date=_date(raw['business_date']),
                       location_id=_uuid(raw['location_id']), product_id=_uuid(raw['product_id']),
                       unit=_text(raw['unit']),
                       quantity=None if raw['quantity'] is None else _decimal(raw['quantity']),
                       completed_order_count=raw['completed_order_count'],
                       coverage_ref=_optional_text(raw['coverage_ref']),
                       availability=raw['availability'], availability_ref=_optional_text(raw['availability_ref']))
        row.validate(product)
        if row.business_date != start + timedelta(days=index) or row.payload() != raw:
            raise ValueError("Unexpected daily row order or contract")
        rows.append(row)
    return tuple(rows)


def _implementation_identity():
    # Reuse the operational source/runtime fingerprint, but also include this
    # evaluator and its adapter. No change to the operational cache identity.
    digest = sha256(_implementation_digest().encode('ascii'))
    for name in ('historical_evaluation.py', 'historical_evaluation_routes.py'):
        data = Path(__file__).with_name(name).read_bytes()
        digest.update(name.encode('ascii') + b'\0' + len(data).to_bytes(8, 'big') + data)
    return digest.hexdigest()


class _Rpc:
    def __init__(self, settings):
        self.url = settings.supabase_url.rstrip('/')
        secret = settings.supabase_secret_key
        self.headers = {'apikey': secret, 'Content-Type': 'application/json',
                        'Accept-Profile': 'public', 'Content-Profile': 'public'}
        if not secret.startswith('sb_secret_'):
            self.headers['Authorization'] = f'Bearer {secret}'
        self.timeout = settings.request_timeout_seconds

    def call(self, function, parameters):
        try:
            with httpx.Client(timeout=self.timeout, follow_redirects=False) as client:
                response = client.post(f'{self.url}/rest/v1/rpc/{function}',
                                       headers=self.headers, json=parameters)
            if not 200 <= response.status_code < 300:
                LOG.warning('historical_rpc_failed function=%s status=%d', function, response.status_code)
                raise HTTPException(503, 'Historical data operation unavailable; verify staging RPC and coverage')
            return response.json()
        except httpx.TimeoutException as exc:
            raise HTTPException(504, 'Historical data operation timed out') from exc
        except (httpx.HTTPError, ValueError) as exc:
            raise HTTPException(503, 'Historical data operation unavailable') from exc

    def days(self, token, product_id, start, count, location_id):
        raw = _object(self.call('historical_forecast_sales_days_v1', {
            'p_session_token': token, 'p_product_id': product_id,
            'p_classification': CLASSIFICATION, 'p_start': start.isoformat(),
            'p_end': (start + timedelta(days=count)).isoformat(),
        }))
        product = _product(_object(raw['product']))
        if (product.location_id, product.product_id, raw['classification']) != (location_id, product_id, CLASSIFICATION):
            raise ValueError('Historical sales scope mismatch')
        return product, _rows(raw['rows'], product, start, count), raw['rows']


def _restore(raw, location_id, cohort):
    """Check the durable envelope and canonical Stage A digests before scoring."""
    raw = _object(raw)
    snapshot = _object(raw['snapshot'])
    product = _product(snapshot)
    if (product.location_id != location_id or product.product_id not in cohort
        or raw['location_id'] != location_id or raw['product_id'] != product.product_id
        or raw['classification'] != CLASSIFICATION or raw['training_end'] != TRAINING_END.isoformat()
        or snapshot['training_end'] != TRAINING_END.isoformat()
        or snapshot['data_provenance'] != PROVENANCE.value
        or raw['requested_model'] != snapshot['requested_model']
        or snapshot['requested_model'] not in ('mean28','lightgbm','blend','seasonal_experimental')):
        raise ValueError('Saved forecast scope or protocol mismatch')
    if _digest(snapshot) != raw['snapshot_digest']:
        raise ValueError('Saved forecast digest mismatch')
    start = TRAINING_END - timedelta(days=13)
    rows = _rows(raw['training_rows'], product, start, 14)
    input_digest = _digest({'provenance': PROVENANCE.value, 'rows': [r.payload() for r in rows]})
    if input_digest != raw['training_input_digest'] or input_digest != snapshot['training_input_digest']:
        raise ValueError('Saved training digest mismatch')
    if any(r.quantity is None for r in rows):
        raise ValueError('Saved training coverage incomplete')
    stockouts = sum(r.availability == 'stockout' for r in rows)
    unknown = sum(r.availability == 'unknown' for r in rows)
    if stockouts == 14 or snapshot['history_sample_days'] != 14-stockouts or snapshot['training_stockout_days'] != stockouts or snapshot['training_unknown_availability_days'] != unknown:
        raise ValueError('Saved training evidence inconsistent')
    generated = datetime.fromisoformat(snapshot['generated_at'].replace('Z', '+00:00'))
    if generated.tzinfo is None or generated != datetime.fromisoformat(raw['generated_at'].replace('Z', '+00:00')):
        raise ValueError('Saved generation time mismatch')
    points = snapshot['predictions']
    if not isinstance(points, list) or len(points) != 28:
        raise ValueError('Invalid saved forecast horizon')
    predictions = tuple(_decimal(p['quantity']) for p in points)
    if snapshot['actual_model'] not in ('mean28', 'mean28_fallback') or snapshot['cold_start'] is not True:
        raise ValueError('Unexpected actual model for short-history protocol')
    restored = FrozenHistoricalForecast(
        product=product, training_start=start, training_end=TRAINING_END,
        generated_at=generated, requested_model=snapshot['requested_model'],
        actual_model=snapshot['actual_model'], model_version=_text(snapshot['model_version']),
        fallback_reason=_optional_text(snapshot['fallback_reason']),
        experimental_fallback_reason=_optional_text(snapshot['experimental_fallback_reason']),
        cold_start=True, cold_start_reason=_optional_text(snapshot['cold_start_reason']),
        history_sample_days=snapshot['history_sample_days'], training_input_digest=input_digest,
        training_unknown_availability_days=unknown, training_stockout_days=stockouts,
        provenance=PROVENANCE, predictions=predictions,
        warnings=tuple(snapshot['warnings']),
    )
    if restored.payload() != snapshot or restored.snapshot_digest != raw['snapshot_digest']:
        raise ValueError('Saved forecast serialization mismatch')
    _uuid(raw['id'])
    return restored


def _metric(value):
    # Return decimal strings to preserve the precision of Stage A calculations.
    result = asdict(value)
    result.update(daily_wape=value.daily_wape, cumulative_wape=value.cumulative_wape, signed_bias=value.signed_bias)
    return {k: format(v, 'f') if isinstance(v, Decimal) else v for k, v in result.items()}


def _summary_rows(rows):
    return [{k: format(v, 'f') if isinstance(v, Decimal) else v for k, v in row.items()} for row in rows]


def register_historical_evaluation_routes(app: FastAPI, *, service: ForecastAnalysisService, settings: ApiSettings):
    if os.getenv('FORECAST_HISTORICAL_EVALUATION_ENABLED', '').strip().lower() != 'true':
        return
    # Deliberately hard-bound to staging until the production migration and
    # actual receipt protocol are separately approved. Never accept client provenance.
    if (settings.mode != 'supabase' or settings.deployment_environment not in ('development', 'test')
        or (settings.supabase_url or '').rstrip('/') != STAGING_URL
        or not settings.supabase_secret_key or settings.supabase_secret_key == settings.supabase_publishable_key
        or settings.supabase_secret_key.startswith('sb_publishable_')):
        raise RuntimeError('Historical evaluation requires the staging Supabase project and server-only credentials')
    cohort = frozenset(_uuid(x.strip()) for x in os.getenv('FORECAST_HISTORICAL_EVALUATION_PRODUCT_IDS', '').split(',') if x.strip())
    if not 1 <= len(cohort) <= 20:
        raise RuntimeError('Configure an explicit historical evaluation cohort of 1 to 20 staging product UUIDs')
    allowed_location = _uuid(os.getenv('FORECAST_HISTORICAL_EVALUATION_LOCATION_ID', '').strip())
    rpc = _Rpc(settings)
    implementation = _implementation_identity()

    def authenticate(authorization):
        scheme, separator, token = (authorization or '').partition(' ')
        if scheme.lower() != 'bearer' or not separator or not token.strip():
            raise HTTPException(401, 'Bearer session token required')
        try:
            profile = service.authorize_admin(session_token=token.strip(), requested_location_id=None)
        except AuthenticationError as exc:
            raise HTTPException(401, 'Invalid or expired session') from exc
        except AuthorizationError as exc:
            raise HTTPException(403, 'Admin access required') from exc
        except (DataUnavailableError, httpx.HTTPError) as exc:
            raise HTTPException(503, 'Authentication data unavailable') from exc
        location_id = _uuid(profile.location_id)
        if location_id != allowed_location:
            raise HTTPException(403, 'Historical evaluation is restricted to the configured location')
        return token.strip(), location_id

    def load(token, location_id, snapshot_id):
        raw = rpc.call('historical_forecast_get_v1', {'p_session_token': token, 'p_snapshot_id': str(snapshot_id)})
        if raw is None:
            raise HTTPException(404, 'Historical forecast not found')
        restored = _restore(raw, location_id, cohort)
        if raw['id'] != str(snapshot_id):
            raise ValueError('Saved snapshot identifier mismatch')
        return raw, restored

    def evaluate(token, location_id, snapshot_id):
        raw, saved = load(token, location_id, snapshot_id)
        product, rows, _ = rpc.days(token, saved.product.product_id, saved.period_start, 28, location_id)
        if product.unit != saved.product.unit:
            raise ValueError('Current unit differs from saved forecast')
        evaluation = evaluate_frozen_forecast(snapshot=saved, actual_rows=rows, actual_provenance=PROVENANCE)
        return raw, saved, evaluation

    @app.get('/v1/forecasting/historical-evaluation/protocol')
    def protocol(authorization: str | None = Header(default=None)):
        authenticate(authorization)
        return {'evaluation_type':'retrospective_backtest','classification':CLASSIFICATION,
                'training_start':'2026-10-13','training_end':TRAINING_END.isoformat(),
                'forecast_period_start':'2026-10-27','forecast_period_end':'2026-11-23',
                'cohort_product_ids':sorted(cohort), 'implementation_digest':implementation,
                'target':'observed_completed_sales','staging_only':True}

    @app.post('/v1/forecasting/historical-evaluation/products/{product_id}/freeze')
    def freeze(product_id: UUID, model: Literal['mean28','lightgbm','blend','seasonal_experimental']='blend',
               authorization: str | None = Header(default=None)):
        token, location_id = authenticate(authorization)
        if str(product_id) not in cohort:
            raise HTTPException(404, 'Product not in historical evaluation cohort')
        try:
            product, rows, raw_rows = rpc.days(token, str(product_id), TRAINING_END-timedelta(days=13), 14, location_id)
            missing = [r.business_date.isoformat() for r in rows if r.quantity is None]
            if missing:
                raise HTTPException(409, {'reason':'incomplete_training_coverage','missing_dates':missing})
            if all(r.availability == 'stockout' for r in rows):
                raise HTTPException(409, 'No uncensored training days')
            frozen = freeze_historical_forecast(product=product, training_end=TRAINING_END,
                        training_rows=rows, executor=service._forecast_executor,
                        provenance=PROVENANCE, requested_model=model)
            raw = rpc.call('historical_forecast_save_v1', {
                'p_session_token':token,'p_classification':CLASSIFICATION,'p_snapshot':frozen.payload(),
                'p_training_rows':raw_rows,'p_snapshot_digest':frozen.snapshot_digest,
                'p_implementation_digest':implementation,
            })
            saved = _restore(raw, location_id, cohort)
            # On an idempotent replay the original generation timestamp wins.
            left, right = saved.payload(), frozen.payload()
            left.pop('generated_at'); right.pop('generated_at')
            if left != right or raw['implementation_digest'] != implementation or raw['training_rows'] != raw_rows:
                raise ValueError('Saved forecast differs from trusted computation')
            return {'snapshot_id':raw['id'],'snapshot_digest':raw['snapshot_digest'],
                    'implementation_digest':implementation,'snapshot':saved.payload()}
        except (ValueError, TypeError, KeyError, InvalidOperation, DataUnavailableError) as exc:
            LOG.warning('historical_freeze_failed category=%s', type(exc).__name__)
            raise HTTPException(503, 'Historical forecast input or stored snapshot failed validation') from exc

    @app.get('/v1/forecasting/historical-evaluation/snapshots/{snapshot_id}')
    def score(snapshot_id: UUID, authorization: str | None = Header(default=None)):
        token, location_id = authenticate(authorization)
        try:
            raw, saved, evaluation = evaluate(token, location_id, snapshot_id)
            return {'snapshot_id':raw['id'],'snapshot_digest':evaluation.snapshot_digest,
                    'implementation_digest':raw['implementation_digest'], 'snapshot':saved.payload(),
                    'evaluated_at':evaluation.evaluated_at.isoformat(), 'actual_input_digest':evaluation.actual_input_digest,
                    'actual_rows':[r.payload() for r in evaluation.actual_rows],
                    'first_14_days':_metric(evaluation.first_14_days), 'full_28_days':_metric(evaluation.full_28_days),
                    'target':'observed_completed_sales', 'evaluation_results_persisted':False}
        except (ValueError, TypeError, KeyError, InvalidOperation, DataUnavailableError) as exc:
            LOG.warning('historical_score_failed category=%s', type(exc).__name__)
            raise HTTPException(503, 'Historical evaluation data failed validation') from exc

    @app.post('/v1/forecasting/historical-evaluation/summary')
    def summary(request: SummaryRequest, authorization: str | None = Header(default=None)):
        token, location_id = authenticate(authorization)
        if len(request.snapshot_ids) != len(cohort) or len(set(request.snapshot_ids)) != len(cohort):
            raise HTTPException(422, 'Provide one unique snapshot ID per configured cohort product')
        try:
            values = [evaluate(token, location_id, x) for x in request.snapshot_ids]
            if {v[1].product.product_id for v in values} != cohort:
                raise HTTPException(422, 'Snapshots must cover the entire configured cohort')
            if len({(v[0]['implementation_digest'],v[1].requested_model) for v in values}) != 1:
                raise HTTPException(422, 'Do not mix implementation versions or requested models')
            results = [v[2] for v in values]
            return {'target':'observed_completed_sales','classification':CLASSIFICATION,
                    'snapshot_ids':[v[0]['id'] for v in values],
                    'actual_input_digests':[v[2].actual_input_digest for v in values],
                    'summaries':[row for h in (14,28) for active in (False,True)
                                 for row in _summary_rows(summarize_by_unit(results,horizon_days=h,active_only=active))],
                    'evaluation_results_persisted':False}
        except (ValueError, TypeError, KeyError, InvalidOperation, DataUnavailableError) as exc:
            LOG.warning('historical_summary_failed category=%s',type(exc).__name__)
            raise HTTPException(503,'Historical cohort evaluation failed validation') from exc
