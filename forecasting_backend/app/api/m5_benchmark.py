"""Fixed M5 observed-sales benchmark; isolated from operational data and writes."""
from __future__ import annotations

import csv
import hashlib
import io
import json
import math
import os
import uuid
import zipfile
from dataclasses import asdict
from datetime import date, datetime, timedelta
from decimal import Decimal
from importlib import metadata
from pathlib import Path
from zoneinfo import ZoneInfo

from app.data.models import DailyDemand
from app.forecasting.execution import DemandForecastExecutionInput
from app.forecasting.models import ForecastProduct, HistoricalDemandDataset
from .job_materialization import forecast_model_identity

CUT = date(2016, 4, 24)
HORIZON = 28
TRAIN_DATES = [(date(2011, 1, 29) + timedelta(days=i)).isoformat() for i in range(1913)]
HOLD_DATES = [(CUT + timedelta(days=i)).isoformat() for i in range(1, 29)]
EXPECTED_DEPS = {'lightgbm': '4.7.0', 'numpy': '2.5.4', 'scikit-learn': '1.9.1'}
EXPECTED_SOURCE = {
    'api/service.py': '7ad96106ed37287725833990ad76221441e095d2672af9abd5f42bcdd33317e1',
    'forecasting/execution.py': '5489baffee6d83db61c5816dac1c52c84ca2400cdc40b46ec8e3fa98d2d4b811',
    'forecasting/mean28.py': 'ea59d5ed9cb1213919878b5fd337d62387ad7f20f4c2ee920533b5e3332aaf9c',
    'forecasting/lightgbm_model.py': 'c8db1cc9749227e7abd64b84274ccacc957df8455c43961e3a422ee4632e5a4d',
    'forecasting/blend.py': '5263e19f20e34ac8978f0b290ae0961d7131eacbd97e714e3822688870ec69a7',
    'forecasting/product_specific_seasonal_lightgbm.py': '2190d0dcf40783824e45f283654a4d1d558fa783592672b9f8435699882db83d',
}
EXPECTED_INPUT = {
    'm5_train_only.zip': 'a6c2a73b09ca0300bbb23e24175638fd7a4ca3201edaa38610e93991ac3f3b5b',
    'm5_holdout_only.zip': '0f554236e836b535d92fdccfe04344297a974fd321d3fe4c2cd68bc880d9a026',
    'sample_selection.json': '9e44e5020ea5449732cf6290104e2b9ef054b763dfe5d912fc26529c685fbf31',
}


def require(condition, message):
    if not condition:
        raise ValueError(message)


def checked_bytes(folder, name):
    raw = (folder / name).read_bytes()
    require(hashlib.sha256(raw).hexdigest() == EXPECTED_INPUT[name], f'{name} SHA-256 mismatch')
    return raw


def read_zip(raw, names):
    with zipfile.ZipFile(io.BytesIO(raw)) as z:
        require(sorted(z.namelist()) == sorted(names) and z.testzip() is None, 'Invalid dataset archive')
        return {name: list(csv.DictReader(io.StringIO(z.read(name).decode('utf-8')))) for name in names}


def training_input(folder):
    # This function never opens the holdout archive.
    selection = json.loads(checked_bytes(folder, 'sample_selection.json'))
    rows = read_zip(checked_bytes(folder, 'm5_train_only.zip'), ['catalog.csv', 'sales_training.csv'])
    catalog = rows['catalog.csv']
    train = rows['sales_training.csv']
    ids = {r['series_id'] for r in catalog}
    require(len(catalog) == len(train) == len(ids) == 100 and ids == set(selection['selected_ids']) == {r['series_id'] for r in train}, 'Invalid series scope')
    require(len({r['item_id'] for r in catalog}) == 100, 'Duplicate M5 item')
    for row in train:
        require(list(row) == ['series_id', *TRAIN_DATES] and all(int(row[d]) >= 0 for d in TRAIN_DATES), 'Invalid training observations')
    return catalog, {r['series_id']: r for r in train}, selection


def catalog_response(folder):
    catalog, _, selection = training_input(folder)
    return {'products': catalog, 'training_end': CUT.isoformat(), 'forecast_start': HOLD_DATES[0], 'forecast_end': HOLD_DATES[-1], 'selection_seed': selection['seed']}


def metrics(pred, actual):
    den = sum(actual)
    weekly_error = math.fsum(abs(math.fsum(pred[i:i+7]) - sum(actual[i:i+7])) for i in range(0, 28, 7))
    signed = math.fsum(pred) - den
    return {'daily_wape_pct': 100 * math.fsum(abs(p-a) for p,a in zip(pred, actual)) / den if den else None,
            'weekly_wape_pct': 100 * weekly_error / den if den else None,
            'wape_28day_pct': 100 * abs(signed) / den if den else None,
            'bias_pct': 100 * signed / den if den else None,
            'actual_total': den, 'forecast_total': math.fsum(pred)}


def simulate(folder, service, series_id, model='lightgbm', profile='deployed'):
    model = {'calibrated_blend': 'blend'}.get(model, model)
    require(model in {'mean28', 'lightgbm', 'blend', 'seasonal_experimental'}, 'Unsupported M5 model')
    require(profile in {'deployed', 'manuscript'}, 'Unsupported profile')
    require(profile == 'deployed' or model != 'seasonal_experimental', 'No manuscript seasonal configuration for M5')
    catalog, train, selection = training_input(folder)
    product_row = next((p for p in catalog if p['series_id'] == series_id), None)
    if product_row is None:
        raise KeyError(series_id)
    source_root = Path(__file__).resolve().parents[1]
    source = {name: hashlib.sha256((source_root / name).read_bytes()).hexdigest() for name in EXPECTED_SOURCE}
    require(source == EXPECTED_SOURCE, 'Forecast source differs from frozen benchmark; review before running')
    versions = {name: metadata.version(name) for name in EXPECTED_DEPS}
    p = product_row
    pid = str(uuid.uuid5(uuid.NAMESPACE_URL, 'inventoryplus-m5-item:' + series_id))
    lid = str(uuid.uuid5(uuid.NAMESPACE_URL, 'inventoryplus-m5-store:' + p['store_id']))
    product = ForecastProduct(location_id=lid, product_id=pid, product_name=p['item_id'], unit='pcs', sku=p['item_id'])
    history_days = service.EXPERIMENTAL_HISTORY_DAYS if model == 'seasonal_experimental' else service.STANDARD_HISTORY_DAYS
    start = max(date.fromisoformat(p['first_positive_sale_date']), CUT - timedelta(days=history_days-1))
    obs = []
    for i in range((CUT-start).days+1):
        dt = start + timedelta(days=i)
        q = int(train[series_id][dt.isoformat()])
        if q:
            obs.append(DailyDemand(business_date=dt, location_id=lid, product_id=pid, product_name=p['item_id'], unit='pcs', quantity=Decimal(q), completed_order_count=0, sku=p['item_id']))
    history = HistoricalDemandDataset.from_real_observations(product=product, history_start=start, history_end=CUT, observations=obs, availability_evidence=())
    asof = datetime(2016,4,24,23,59,59,tzinfo=ZoneInfo('Asia/Manila'))
    if profile == 'manuscript':
        from .stage6a_benchmark import check_sources, manuscript_models, model_settings, canonical
        check_sources()
        models = manuscript_models()
        pts = models[model].forecast(history, horizon_days=28)
        result = None
    else:
        result = service._forecast_executor.execute(DemandForecastExecutionInput(history=history, model=model, horizon_days=28, as_of=asof, source_data_as_of=asof, preliminary_horizon_days=28))
        pts = result.requested_forecasts
    require(len(pts) == HORIZON, 'Incomplete forecast')
    md = pts[0].metadata
    require(all(pt.forecast_date.isoformat() == d and pt.product_id == pid and pt.location_id == lid and pt.metadata.model_name == md.model_name and math.isfinite(float(pt.quantity)) and pt.quantity >= 0 for pt,d in zip(pts,HOLD_DATES)), 'Invalid forecast identity/date/value')
    forecast = [{'date': pt.forecast_date.isoformat(), 'quantity': str(pt.quantity)} for pt in pts]
    # Commit to canonical prediction bytes before opening holdout. In-memory evidence, not immutable storage.
    prediction_hash = hashlib.sha256(json.dumps(forecast, sort_keys=True, separators=(',', ':')).encode()).hexdigest()
    holdout = read_zip(checked_bytes(folder, 'm5_holdout_only.zip'), ['sales_holdout.csv'])['sales_holdout.csv']
    require(len(holdout) == 100 and {r['series_id'] for r in holdout} == set(train) and all(list(r) == ['series_id', *HOLD_DATES] and all(int(r[d]) >= 0 for d in HOLD_DATES) for r in holdout), 'Invalid holdout scope or values')
    labels = next(r for r in holdout if r['series_id'] == series_id)
    actual = [int(labels[d]) for d in HOLD_DATES]
    identity = forecast_model_identity(service, model) if profile == 'deployed' else None
    fallback = (result.experimental_fallback_reason if result else None) or md.fallback_reason
    # History shown in the product tab is from the training archive only.
    history_preview = [{'date': d, 'quantity': str(train[series_id][d])}
                       for d in TRAIN_DATES[-28:]]
    model_config = {
        'mean28': {'lookback_days': service._mean28.LOOKBACK_DAYS},
        'lightgbm': asdict(service._lightgbm.config),
        'blend': {'blend': asdict(service._blend.config), 'lightgbm': asdict(service._lightgbm.config), 'mean28_lookback_days': service._mean28.LOOKBACK_DAYS},
        'seasonal_experimental': {'seasonal': asdict(service._seasonal_experimental.config), 'lightgbm_fallback': asdict(service._lightgbm.config)},
    }[model]
    if profile == 'manuscript':
        model_config = model_settings(models)
    return {'dataset': 'm5', 'profile': profile, 'target': 'observed_sales', 'label': 'M5 Benchmark Simulation', 'persisted': False, 'product_id': series_id, 'unit': 'pcs', 'training_start': start.isoformat(), 'training_end': CUT.isoformat(), 'model': md.model_name, 'requested_model': model, 'model_version': md.model_version, 'fallback_reason': fallback, 'training_history': history_preview, 'forecast': forecast, 'actual_sales': [{'date':d, 'quantity': str(q)} for d,q in zip(HOLD_DATES, actual)], 'metrics': metrics([float(pt.quantity) for pt in pts], actual), 'evidence': {'dataset': 'Walmart M5 Forecasting Accuracy, balanced 100-series observed-sales sample', 'series_id': series_id, 'store_id': p['store_id'], 'category': p['category'], 'demand_stratum': p['demand_stratum'], 'selection_seed': selection['seed'], 'training_window_days': (CUT-start).days+1, 'training_cutoff': CUT.isoformat(), 'holdout_start': HOLD_DATES[0], 'holdout_end': HOLD_DATES[-1], 'input_sha256': EXPECTED_INPUT, 'source_sha256': source, 'prediction_sha256': prediction_hash, 'prediction_hash_format': 'UTF-8 JSON, sorted keys, compact separators, forecast array only', 'predictions_hashed_before_holdout_opened': True, 'model_config': model_config, 'model_config_digest': identity.config_digest if identity else hashlib.sha256(canonical(model_config)).hexdigest(), 'implementation_digest': identity.implementation_digest if identity else None, 'profile': profile, 'history_policy': 'fixed deployed standard history cap for both nonseasonal profiles', 'installed_versions': versions, 'expected_versions': EXPECTED_DEPS, 'dependency_versions_match': versions == EXPECTED_DEPS, 'source_archive_sha256_reported': '0349ba38a2efd30d0f5acc6394c1110e140e1a990c650d7b5ca44c5b25dd12f5'}, 'limitation': 'Observed sales, not unconstrained demand. No stockout evidence. Zero actual total makes WAPE and Bias undefined. Four fixed 7-day blocks; 28-day WAPE compares totals. Research simulation only; no inventory or restock writes. Prediction hash is in-memory evidence, not a signed or immutable record.'}
