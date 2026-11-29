"""Read-only reproduction using the original Stage 6A generator/evaluator.
The original configuration is not applied to operational services.
"""
from collections import defaultdict
from dataclasses import asdict
from datetime import timedelta
from functools import lru_cache
from importlib import metadata
from pathlib import Path
import hashlib, json, math
from app.simulation.models import SimulationConfig
from app.simulation.generator import SyntheticHardwareStoreGenerator
from app.simulation.evaluation import ForecastEvaluator
from app.simulation.datasets import historical_dataset

SOURCE_HASHES = {'simulation/generator.py': '4d02129ee5aa7fdb96ab7f73e28ab24a0af33282d775b5c2ed5543bacf98078e', 'simulation/models.py': '87b5eaa50a4ac3e5c64b942caa558a6fed62093d655c7f458da5f4a0a3c239ba', 'simulation/datasets.py': 'd17b66b54f86143d3a2e80b03ef20708c0f54e4715280ec4325692497507e585', 'simulation/evaluation.py': 'aca5d7b73838d00ae1ed20245d0f21a045585fc29d387c198de7a97fd8ff2d6c', 'forecasting/mean28.py': 'ea59d5ed9cb1213919878b5fd337d62387ad7f20f4c2ee920533b5e3332aaf9c', 'forecasting/lightgbm_model.py': 'c8db1cc9749227e7abd64b84274ccacc957df8455c43961e3a422ee4632e5a4d', 'forecasting/blend.py': '5263e19f20e34ac8978f0b290ae0961d7131eacbd97e714e3822688870ec69a7', 'forecasting/backtesting.py': '98affe328d702fba277ae6bb36a1d7fdb7865f5d1d4e8cdc855161b480e348e4', 'forecasting/series.py': 'ae035ab511cb4989e08d00a80adfbe1fbd4b6d9c3146a48ad86b1afcf6fb23e2', 'forecasting/models.py': '5df34ffa6c21fd0228121f7580e18551068293486bcf3bb4a9b96203f59768d4'}
REFERENCE_DEPS = {'lightgbm': '4.6.0', 'numpy': '2.3.5', 'scikit-learn': '1.8.0', 'pandas': '2.2.3'}
REFERENCE_TARGETS = {'mean28': {'daily_wape_pct':49.994,'wape_28day_pct':14.074,'bias_pct':-1.253}, 'lightgbm': {'daily_wape_pct':46.792,'wape_28day_pct':13.128,'bias_pct':1.429}, 'blend': {'daily_wape_pct':48.528,'wape_28day_pct':12.927,'bias_pct':-0.105}}

def canonical(value):
    return json.dumps(value, sort_keys=True, separators=(',', ':'), default=str).encode('utf-8')

def check_sources():
    root = Path(__file__).resolve().parents[1]
    if any(hashlib.sha256((root / name).read_bytes()).hexdigest() != expected for name, expected in SOURCE_HASHES.items()):
        raise ValueError('Original Stage 6A source differs from the audited copy')

def manuscript_models():
    # Use the original evaluator rather than reconstructing its settings by hand.
    evaluator = ForecastEvaluator(SimulationConfig(seed=2606))
    return {('blend' if name == 'calibrated_blend' else name): model for name, model in evaluator._models}

def model_settings(models):
    return {'mean28_lookback_days': models['mean28'].LOOKBACK_DAYS,
            'lightgbm': asdict(models['lightgbm'].config), 'blend': asdict(models['blend'].config)}

@lru_cache(maxsize=1)
def scenario_data():
    check_sources()
    config = SimulationConfig(seed=2606)
    scenario = SyntheticHardwareStoreGenerator().generate(config)
    origins = ForecastEvaluator(config)._origins(scenario)
    if [d.isoformat() for d in origins] != ['2025-08-13','2025-10-08','2025-12-03'] or len(scenario.policies) != 200 or len(scenario.days) != 146200:
        raise ValueError('Unexpected original simulation scope')
    grouped = defaultdict(list)
    # Hash all generated data, including latent target and availability, independently of any predictions.
    digest = hashlib.sha256()
    digest.update(canonical(asdict(config)) + b'\n')
    for policy in scenario.policies:
        digest.update(canonical(asdict(policy)) + b'\n')
    for day in scenario.days:
        grouped[day.key].append(day)
        digest.update(canonical(asdict(day)) + b'\n')
    locations = {key: i+1 for i,key in enumerate(dict.fromkeys(p.location_id for p in scenario.policies))}
    cases = {}
    rows = []
    for policy in scenario.policies:
        series = tuple(grouped[policy.key])
        for origin in origins:
            key = f'{policy.location_id}:{policy.product_id}:{origin.isoformat()}'
            cases[key] = (policy, series, origin)
            rows.append({'series_id': key, 'item_id': policy.sku, 'store_id': f'Location {locations[policy.location_id]}', 'category': policy.category.value, 'demand_stratum': policy.category.value, 'origin': origin.isoformat(), 'forecast_start': (origin+timedelta(days=1)).isoformat(), 'forecast_end': (origin+timedelta(days=28)).isoformat()})
    return config, cases, rows, digest.hexdigest(), origins

def catalog_response():
    config, cases, rows, digest, origins = scenario_data()
    return {'products': rows, 'dataset': 'stage6a', 'origins': [o.isoformat() for o in origins], 'selection_seed': config.seed, 'dataset_sha256': digest, 'target': 'future_underlying_net_demand', 'history_days': config.days}

def simulate(service, series_id, model, profile):
    from .m5_benchmark import metrics
    check_sources()
    model = 'blend' if model == 'calibrated_blend' else model
    if model not in {'mean28','lightgbm','blend'} or profile not in {'manuscript','deployed'}:
        raise ValueError('Stage 6A supports the three reference models only')
    config, cases, rows, digest, origins = scenario_data()
    policy, series, origin = cases[series_id]
    models = manuscript_models() if profile == 'manuscript' else {'mean28': service._mean28, 'lightgbm': service._lightgbm, 'blend': service._blend}
    # Full historical data at each origin for BOTH profiles; same inputs, different settings.
    history = historical_dataset(None, policy, history_end=origin, observed_days=series)
    if history.history_end != origin or any(x.business_date > origin for x in history.observations) or any(x.business_date > origin for x in history.availability_evidence):
        raise ValueError('History crossed forecast cutoff')
    points = models[model].forecast(history, horizon_days=28)
    dates = [origin+timedelta(days=i) for i in range(1,29)]
    if len(points) != 28 or any(p.forecast_date != d or p.product_id != policy.product_id or p.location_id != policy.location_id or not math.isfinite(float(p.quantity)) or p.quantity < 0 for p,d in zip(points,dates)):
        raise ValueError('Incomplete or invalid Stage 6A forecast')
    forecast = [{'date': p.forecast_date.isoformat(), 'quantity': str(p.quantity)} for p in points]
    prediction_hash = hashlib.sha256(canonical(forecast)).hexdigest()
    # Forecaster received only bounded history. Future latent demand is scored after forecasting.
    by_date = {day.business_date: day for day in series}
    actual = [float(by_date[d].underlying_net_demand) for d in dates]
    training_preview = [{'date':d.isoformat(), 'quantity':str(by_date[d].fulfilled_sales)} for d in (origin-timedelta(days=i) for i in reversed(range(28)))]
    md = points[0].metadata
    versions = {name: metadata.version(name) for name in REFERENCE_DEPS}
    settings = model_settings(models)
    return {'label':'Stage 6A manuscript reproduction','dataset':'stage6a','profile':profile,'target':'future_underlying_net_demand','persisted':False,'product_id':series_id,'unit':'pcs','training_start':history.history_start.isoformat() if history.history_start else None,'training_end':origin.isoformat(),'model':md.model_name,'requested_model':model,'model_version':md.model_version,'fallback_reason':md.fallback_reason,'training_history':training_preview,'forecast':forecast,'actual_sales':[{'date':d.isoformat(),'quantity':str(q)} for d,q in zip(dates,actual)],'metrics':metrics([float(p.quantity) for p in points],actual),'evidence':{'dataset':'Stage 6A seeded synthetic hardware simulation (not client sales)','dataset_sha256':digest,'dataset_hash_format':'SHA256 of UTF-8 canonical JSON lines: config, policies, all daily records in generator order','seed':config.seed,'generator_configuration':asdict(config),'source_sha256':SOURCE_HASHES,'prediction_sha256':prediction_hash,'training_cutoff':origin.isoformat(),'holdout_start':dates[0].isoformat(),'holdout_end':dates[-1].isoformat(),'model_config':settings,'model_config_digest':hashlib.sha256(canonical(settings)).hexdigest(),'profile':profile,'target':'future_underlying_net_demand','model_history_policy':'full available history at each origin for both profiles','installed_versions':versions,'expected_versions':REFERENCE_DEPS,'dependency_versions_match':versions == REFERENCE_DEPS,'reference_dependency_note':'Recorded Round 10B environment; exact Round 10A dependency manifest not retrieved. A match is not proof of manuscript reproduction.'},'limitation':'Generated hardware scenario, not real store data. Training uses fulfilled sales and synthetic stockout availability; score uses held-out underlying net demand. No operational inventory/restock writes. Prediction hashes are not signed or immutable.'}
