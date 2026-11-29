"""Read the fixed receipt backtest; never execute a model or write data."""
from urllib.parse import urlparse
import httpx
from fastapi import HTTPException


def read_frozen_receipt_evaluation(settings, location_id: str) -> dict:
    if settings.mode != 'supabase' or urlparse(settings.supabase_url).hostname != 'pzotcznujkuzymndluwl.supabase.co':
        raise HTTPException(404, 'Frozen receipt evaluation is unavailable in this environment')
    secret = settings.supabase_secret_key
    if not secret or secret.startswith('sb_publishable_'):
        raise HTTPException(503, 'Server evaluation access unavailable')
    headers = {'apikey': secret, 'Content-Type': 'application/json', 'Accept-Profile': 'public', 'Content-Profile': 'public'}
    if not secret.startswith('sb_secret_'):
        headers['Authorization'] = f'Bearer {secret}'
    try:
        with httpx.Client(timeout=settings.request_timeout_seconds, follow_redirects=False) as client:
            response = client.post(settings.supabase_url.rstrip('/') + '/rest/v1/rpc/forecast_defense_read_frozen_v1',
                                   headers=headers, json={'p_location_id': location_id})
            response.raise_for_status()
            value = response.json()
    except (httpx.HTTPError, ValueError) as error:
        raise HTTPException(503, 'Frozen receipt evaluation unavailable; verify the read RPC') from error
    if value is None:
        raise HTTPException(404, 'No frozen evaluation for this location')
    if not isinstance(value, dict) or not isinstance(value.get('records'), list) or len(value['records']) != 416:
        raise HTTPException(503, 'Frozen evaluation response is invalid')
    return value
