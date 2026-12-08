"""Read-only extension of /forecast-performance, using published daily forecasts.

No model execution, recommendation writes, or stock mutations. Operational runs
and retrospective backtests are distinguished; the actual sales classification
is determined by server configuration, never supplied by the client.
"""
from __future__ import annotations

from datetime import date, datetime, timedelta
from concurrent.futures import ThreadPoolExecutor
from decimal import Decimal
import logging
import os
from uuid import UUID
from zoneinfo import ZoneInfo

import httpx

from app.forecasting.models import ForecastProduct
from app.simulation.business_clock import business_date, selected_business_date
from .contracts import DataUnavailableError
from .historical_evaluation import SalesDay, WindowMetrics, _digest

LOG = logging.getLogger(__name__)
MANILA = ZoneInfo('Asia/Manila')
MODELS = {'mean28', 'lightgbm', 'blend', 'seasonal_experimental'}


def _date(x):
    return date.fromisoformat(str(x))


def _time(x):
    value = datetime.fromisoformat(str(x).replace('Z', '+00:00'))
    if value.tzinfo is None or value.utcoffset() is None:
        raise ValueError('Timestamp has no timezone')
    return value


def _decimal(x):
    if isinstance(x, bool) or x is None:
        raise ValueError('Invalid quantity')
    value = Decimal(str(x))
    if not value.is_finite() or value < 0:
        raise ValueError('Invalid quantity')
    return value


def _wire(value):
    return format(value, 'f') if isinstance(value, Decimal) else value


def _metric(m):
    return {k: _wire(v) for k, v in {
        'horizon_days': m.horizon_days, 'status': m.status,
        'verified_days': m.verified_days, 'missing_dates': m.missing_dates,
        'unknown_availability_days': m.unknown_availability_days,
        'stockout_days': m.stockout_days, 'predicted_total': m.predicted_total,
        'actual_total': m.actual_total, 'daily_absolute_error': m.daily_absolute_error,
        'cumulative_absolute_error': m.cumulative_absolute_error,
        'signed_error': m.signed_error, 'daily_wape': m.daily_wape,
        'cumulative_wape': m.cumulative_wape, 'signed_bias': m.signed_bias,
    }.items()}


def score_window(*, predictions, start, count, actual_rows, today):
    """Score the same frozen daily points for either 14 or 28 complete days."""
    if len(predictions) != 28 or count not in (14, 28):
        raise ValueError('Invalid horizon')
    dates = tuple(start + timedelta(days=i) for i in range(count))
    indexed = {r.business_date: r for r in actual_rows}
    if len(indexed) != len(actual_rows):
        raise ValueError('Duplicate actual sales date')
    eligible = [indexed[d] for d in dates if d in indexed and indexed[d].quantity is not None]
    missing = tuple(d.isoformat() for d in dates if d not in indexed or indexed[d].quantity is None)
    common = (count, len(eligible), missing,
              sum(r.availability == 'unknown' for r in eligible),
              sum(r.availability == 'stockout' for r in eligible))
    if dates[-1] >= today:
        return WindowMetrics(common[0], 'awaiting_completion', *common[1:])
    if missing:
        return WindowMetrics(common[0], 'incomplete_verified_coverage', *common[1:])
    actual = tuple(indexed[d].quantity for d in dates)
    pred = predictions[:count]
    total_a = sum(actual, Decimal(0))
    total_p = sum(pred, Decimal(0))
    signed = total_p - total_a
    return WindowMetrics(count, 'completed_zero_sales' if total_a == 0 else 'completed_evaluable',
                         count, (), common[3], common[4], total_p, total_a,
                         sum((abs(p-a) for p,a in zip(pred, actual, strict=True)), Decimal(0)),
                         abs(signed), signed)


def _parse_days(payload, product, classification, start, count):
    p = payload['product']
    if (str(p['location_id']), str(p['product_id']), p['unit'], payload['classification']) != (
        product.location_id, product.product_id, product.unit, classification):
        raise ValueError('Sales scope mismatch')
    raw = payload['rows']
    if not isinstance(raw, list) or len(raw) != count:
        raise ValueError('Unexpected sales coverage rows')
    rows = []
    for i, r in enumerate(raw):
        day = SalesDay(business_date=_date(r['business_date']), location_id=str(r['location_id']),
            product_id=str(r['product_id']), unit=r['unit'],
            quantity=None if r['quantity'] is None else _decimal(r['quantity']),
            completed_order_count=r['completed_order_count'], coverage_ref=r['coverage_ref'],
            availability=r['availability'], availability_ref=r['availability_ref'])
        day.validate(product)
        if day.business_date != start + timedelta(days=i):
            raise ValueError('Sales date mismatch')
        rows.append(day)
    return tuple(rows)


def _parse_run(row, product, classification):
    start, end = _date(row['period_start']), _date(row['period_end'])
    generated, published = _time(row['generated_at']), _time(row['published_at'])
    requested = row['requested_model']
    if requested not in MODELS or end != start + timedelta(days=27) or published < generated:
        raise ValueError('Invalid saved forecast envelope')
    kind = row['kind']
    if kind == 'operational_forecast':
        bundle = row['bundle']
        execution = bundle['execution']
        role = bundle['outputs']['requested_forecasts']
        if bundle['schema_version'] != 1 or role['status'] != 'available' or len(role['series']) != 1:
            raise ValueError('Invalid saved result bundle')
        s = role['series'][0]
        producer = s['producer']
        metadata = s['points'][0]['metadata']
        history = s['input']
        historical_simulation = classification == 'simulation' and selected_business_date() is not None
        if (execution['requested_model']['key'] != requested or execution['horizon_days'] != 28
            or execution['inventory_unit'] != product.unit or _date(execution['forecast_start_date']) != start
            or _date(execution['forecast_end_date']) != end or _date(s['forecast_start_date']) != start
            or _date(s['forecast_end_date']) != end or _date(history['history_end']) != start-timedelta(days=1)
            or (not historical_simulation and published.astimezone(MANILA).date() != start)
            or producer['key'] not in MODELS
            or metadata['model_name'] != producer['model_name'] or metadata['model_version'] != producer['version']):
            raise ValueError('Saved forecast identity mismatch')
        points = s['points']
        actual_model, version = producer['model_name'], producer['version']
        history_days = int(metadata['history_days_available'])
        samples = int(metadata['sample_days_used'])
        cold = metadata['is_cold_start']
        reason = role.get('fallback_reason') or metadata.get('fallback_reason')
        unknown_demand = history_days <= 0 or samples <= 0 or metadata.get('cold_start_reason') == 'no_history'
        if any(p['unit'] != product.unit or p['metadata']['model_name'] != actual_model
               or p['metadata']['model_version'] != version for p in points):
            raise ValueError('Mixed saved forecast points')
        # Existing worker did not bind operational/simulation order provenance.
        training_provenance = 'not_bound_in_original_worker_result'
        configuration_identity = _digest({'requested': execution['requested_model'], 'producer': producer})
    elif kind == 'retrospective_backtest':
        s = row['snapshot']
        provenance = 'real' if classification == 'operational' else 'synthetic'
        if (_digest(s) != row['snapshot_digest'] or s['data_provenance'] != provenance
            or s['evaluation_type'] != kind or s['location_id'] != product.location_id
            or s['product_id'] != product.product_id or s['unit'] != product.unit
            or s['requested_model'] != requested or _date(s['training_end']) != start-timedelta(days=1)
            or _date(s['forecast_period_start']) != start or _date(s['forecast_period_end']) != end
            or _time(s['generated_at']) != generated):
            raise ValueError('Retrospective snapshot identity mismatch')
        training_rows = _parse_days({'product': {'location_id': product.location_id,
            'product_id': product.product_id, 'unit': product.unit}, 'classification': classification,
            'rows': row['training_rows']}, product, classification, start-timedelta(days=14), 14)
        digest = _digest({'provenance': provenance, 'rows': [r.payload() for r in training_rows]})
        if digest != row['training_input_digest'] or digest != s['training_input_digest'] or any(r.quantity is None for r in training_rows):
            raise ValueError('Retrospective training evidence mismatch')
        points = s['predictions']
        actual_model, version = s['actual_model'], s['model_version']
        history_days, samples = 14, int(s['history_sample_days'])
        cold, reason = s['cold_start'], s.get('experimental_fallback_reason') or s.get('fallback_reason')
        if actual_model not in ('mean28','mean28_fallback') or cold is not True or samples != 14-sum(r.availability=='stockout' for r in training_rows):
            raise ValueError('Retrospective short-history metadata mismatch')
        unknown_demand = samples <= 0
        training_provenance = classification
        # The existing read RPC does not expose the retrospective implementation
        # digest. Do not pool distinct retrospective snapshots on model name alone.
        configuration_identity = 'retrospective:' + str(UUID(row['record_id']))
    else:
        raise ValueError('Unknown saved record type')
    if len(points) != 28 or type(cold) is not bool:
        raise ValueError('Invalid saved forecast horizon or metadata')
    quantities = []
    for i, point in enumerate(points):
        if _date(point['date']) != start + timedelta(days=i):
            raise ValueError('Non-contiguous saved predictions')
        quantities.append(_decimal(point['quantity']))
    return dict(record_id=str(UUID(row['record_id'])), evaluation_type=kind,
                requested_model=requested, forecast_model=actual_model, forecast_version=version,
                generated_at=generated.isoformat(), published_at=published.isoformat(),
                forecast_period_start=start.isoformat(), forecast_period_end=end.isoformat(),
                training_history_days=history_days, history_sample_days=samples, cold_start=cold,
                fallback_reason=reason, training_provenance=training_provenance,
                configuration_identity=configuration_identity), tuple(quantities), unknown_demand


def _grouped_summaries(items):
    """Pool error numerators only within matching model/configuration/window groups.

    Bounded per-product run summaries, not a store-wide estimate. Zero-actual
    windows contribute error but have no individual percentage denominator.
    """
    groups = {}
    for item in items:
        for field in ('first_14_days', 'full_28_days'):
            m = item[field]
            if m['status'] not in ('completed_evaluable', 'completed_zero_sales'):
                continue
            key = (item['evaluation_type'], item['requested_model'], item['forecast_model'],
                   item['forecast_version'], item['configuration_identity'], item['inventory_unit'],
                   item['actual_sales_classification'], item['training_provenance'], m['horizon_days'])
            groups.setdefault(key, []).append(m)
    result = []
    for key, windows in sorted(groups.items()):
        kind, requested, model, version, config, unit, classification, provenance, horizon = key
        actual = sum((Decimal(str(m['actual_total'])) for m in windows), Decimal(0))
        daily = sum((Decimal(str(m['daily_absolute_error'])) for m in windows), Decimal(0))
        cumulative = sum((Decimal(str(m['cumulative_absolute_error'])) for m in windows), Decimal(0))
        signed = sum((Decimal(str(m['signed_error'])) for m in windows), Decimal(0))
        result.append(dict(evaluation_type=kind, requested_model=requested, forecast_model=model,
            forecast_version=version, configuration_identity=config, inventory_unit=unit,
            actual_sales_classification=classification, training_provenance=provenance,
            horizon_days=horizon, evaluation_count=len(windows),
            daily_wape=_wire(daily / actual * 100) if actual else None,
            cumulative_wape=_wire(cumulative / actual * 100) if actual else None,
            signed_bias=_wire(signed / actual * 100) if actual else None))
    return result


def verified_accuracy_enabled():
    return os.getenv('FORECAST_VERIFIED_ACCURACY_ENABLED', '').strip().lower() == 'true'


class ForecastPerformanceV2:
    def __init__(self, settings):
        self.settings = settings
        self.classification = os.getenv('FORECAST_ACCURACY_CLASSIFICATION', 'operational').strip().lower()
        if self.classification not in ('operational', 'simulation'):
            raise DataUnavailableError('Invalid accuracy classification')
        if self.classification == 'simulation' and settings.deployment_environment not in ('development','test'):
            raise DataUnavailableError('Simulation accuracy is not permitted in production')
        secret = settings.supabase_secret_key
        if settings.mode != 'supabase' or not settings.supabase_url or not secret or secret == settings.supabase_publishable_key or secret.startswith('sb_publishable_'):
            raise DataUnavailableError('Verified forecast accuracy requires a server-only Supabase secret')
        self.headers = {'apikey': secret, 'Content-Type':'application/json', 'Accept-Profile':'public', 'Content-Profile':'public'}
        if not secret.startswith('sb_secret_'):
            self.headers['Authorization'] = f'Bearer {secret}'

    def _rpc(self, client, name, payload):
        try:
            response = client.post(f"{self.settings.supabase_url.rstrip('/')}/rest/v1/rpc/{name}", headers=self.headers, json=payload)
            response.raise_for_status()
            return response.json()
        except (httpx.HTTPError, ValueError) as exc:
            LOG.warning('forecast_performance_v2_rpc_failed function=%s category=%s', name, type(exc).__name__)
            raise DataUnavailableError('Verified forecast accuracy data unavailable') from exc

    def evaluate(self, *, profile, session_token, product_id, now, catalog=None, page=1, page_size=20, model_key='lightgbm'):
        if profile.role != 'admin' or now.tzinfo is None or now.utcoffset() is None:
            raise ValueError('Invalid accuracy evaluation scope')
        if model_key not in MODELS:
            raise ValueError('Invalid requested accuracy model')
        if product_id is not None:
            result = self._evaluate_product(profile=profile, session_token=session_token,
                                            product_id=product_id, now=now, model_key=model_key)
            result.update(total_items=len(result['items']), page=1, page_size=page_size,
                          product_count=1,
                          completed_14=sum(i['first_14_days']['status'].startswith('completed_') for i in result['items']),
                          completed_28=sum(i['full_28_days']['status'].startswith('completed_') for i in result['items']))
            return result
        if catalog is None:
            raise DataUnavailableError('Store accuracy catalog is unavailable')
        product_ids = catalog.list_active_products(profile=profile, session_token=session_token)
        if len(product_ids) > 500:
            raise DataUnavailableError('Store accuracy product scope exceeds the supported limit')
        def load(product):
            return self._evaluate_product(profile=profile, session_token=session_token,
                                          product_id=product, now=now, model_key=model_key)['items']
        with ThreadPoolExecutor(max_workers=8) as pool:
            items = [item for product_items in pool.map(load, product_ids) for item in product_items]
        items.sort(key=lambda item: (item['product_name'].casefold(), item['product_id'],
                                     item['forecast_period_start'], item['record_id']))
        summaries = _grouped_summaries(items)
        first = (page - 1) * page_size
        result = self._empty_report(now)
        result.update(scope='store_saved_daily_forecasts', items=items[first:first + page_size],
                      summaries=summaries, total_items=len(items), page=page,
                      page_size=page_size, product_count=len(product_ids),
                      completed_14=sum(i['first_14_days']['status'].startswith('completed_') for i in items),
                      completed_28=sum(i['full_28_days']['status'].startswith('completed_') for i in items))
        return result

    def _empty_report(self, now):
        return {'schema_version':'forecast-performance-v2','read_only':True,'business_timezone':'Asia/Manila',
                'generated_at':now.isoformat(),'scope':'bounded_saved_daily_forecasts','items':[],
                'classification':self.classification,'summaries':[],'limitations':[
                    'Observed completed sales, not unconstrained demand. Stock availability may be unknown.',
                    'Retrospective forecasts are not forecasts issued on the historical date.',
                    'Ordinary worker forecasts are evaluated at calendar-day resolution; publication can occur during the first forecast day.',
                    'Original worker training provenance is not bound to verified order classifications. Actual-sales coverage is independently checked.',
                    'Recent records only: up to eight completed and four ongoing ordinary forecasts and four retrospective forecasts per product; first publication per origin/requested model.',
                    'The same actual sales may occur in overlapping forecast windows. Do not pool different models or horizons as one accuracy metric.',
                    'Only completed windows with verified sales enter WAPE and Bias. Awaiting, incomplete, unavailable, and unknown-demand windows are excluded; zero-sales windows contribute errors but have undefined individual percentages.',
                ]}

    def _evaluate_product(self, *, profile, session_token, product_id, now, model_key):
        if profile.role != 'admin' or now.tzinfo is None or now.utcoffset() is None:
            raise ValueError('Invalid accuracy evaluation scope')
        today = business_date(now)
        params = {'p_session_token':session_token, 'p_product_id':product_id, 'p_classification':self.classification}
        with httpx.Client(timeout=self.settings.request_timeout_seconds, follow_redirects=False) as client:
            raw = self._rpc(client, 'forecast_performance_runs_v2', params)
            try:
                p = raw['product']
                product = ForecastProduct(location_id=str(p['location_id']), product_id=str(p['product_id']),
                                          product_name=p['product_name'], unit=p['unit'], sku=p.get('sku'))
                classification = raw['classification']
                runs = raw['runs']
            except (KeyError, TypeError, ValueError, AttributeError) as exc:
                raise DataUnavailableError('Malformed saved forecast history') from exc
            if (product.location_id, product.product_id, classification) != (profile.location_id, product_id, self.classification):
                raise DataUnavailableError('Forecast accuracy scope mismatch')
            if not isinstance(runs, list) or len(runs) > 16:
                raise DataUnavailableError('Invalid bounded forecast history')
            cache = {}
            items = []
            for row in runs:
                if row.get('requested_model') != model_key:
                    continue
                try:
                    info, predictions, unknown = _parse_run(row, product, self.classification)
                except (ValueError, KeyError, TypeError, ArithmeticError, IndexError) as exc:
                    # Fail closed rather than silently dropping a malformed forecast.
                    raise DataUnavailableError('Saved forecast history failed integrity validation') from exc
                start = _date(info['forecast_period_start'])
                count = 28 if start+timedelta(days=27)<today else 14 if start+timedelta(days=13)<today else 0
                if not unknown and count and (start,count) not in cache:
                    try:
                        sales = self._rpc(client, 'historical_forecast_sales_days_v1', {**params,'p_start':start.isoformat(),'p_end':(start+timedelta(days=count)).isoformat()})
                        cache[start,count] = _parse_days(sales, product, self.classification, start, count)
                    except (DataUnavailableError, ValueError, KeyError, TypeError, ArithmeticError):
                        cache[start,count] = None
                rows = cache.get((start,count)) if count and not unknown else ()
                metrics = []
                for h in (14,28):
                    if unknown:
                        m = WindowMetrics(h,'unknown_training_demand',0,(),0,0)
                    elif rows is None and h <= count:
                        m = WindowMetrics(h,'actual_data_unavailable',0,(),0,0)
                    else:
                        m = score_window(predictions=predictions,start=start,count=h,actual_rows=rows or (),today=today)
                    metrics.append(_metric(m))
                actual_by_date = {r.business_date:r for r in rows or ()}
                daily = []
                for i, quantity in enumerate(predictions):
                    d = start+timedelta(days=i)
                    actual = actual_by_date.get(d)
                    daily.append({'date':d.isoformat(),'prediction':_wire(quantity),
                        'actual':_wire(actual.quantity) if actual else None,
                        'availability':actual.availability if actual else 'unknown',
                        'coverage_verified':actual is not None and actual.quantity is not None})
                items.append({**info,'location_id':product.location_id,'product_id':product.product_id,
                    'product_name':product.product_name,'product_sku':product.sku,'inventory_unit':product.unit,
                    'actual_sales_classification':self.classification,'predicted_total':_wire(sum(predictions,Decimal(0))),
                    'actual_input_digest':_digest([r.payload() for r in rows]) if rows else None,
                    'first_14_days':metrics[0],'full_28_days':metrics[1], 'daily_points':daily})
        result = self._empty_report(now)
        result.update(items=items, summaries=_grouped_summaries(items))
        return result
