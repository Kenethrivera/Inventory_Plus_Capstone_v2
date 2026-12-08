"""Print compact original first-location holdout evidence for read-only reconciliation."""
import csv
import json
import sys
from datetime import date
from pathlib import Path
from uuid import NAMESPACE_URL, uuid5

ROOT = Path(__file__).resolve().parents[1]
SOURCE = ROOT / 'outputs/manuscript_stage6a_source/holdout_daily.csv'
ORIGINAL = 'f3a90b50-ac84-5967-99e2-8dec64ce802e'
rows = []
start = sys.argv[1] if len(sys.argv) > 1 else '2025-08-14'
end = sys.argv[2] if len(sys.argv) > 2 else '2025-09-10'
if not '2025-08-14' <= start <= end <= '2025-09-10':
    raise ValueError('Invalid first-location holdout bounds')
with SOURCE.open(newline='') as handle:
    for row in csv.DictReader(handle):
        if row['location_id'] != ORIGINAL or not start <= row['business_date'] <= end:
            continue
        product = str(uuid5(NAMESPACE_URL, ':'.join((
            'stage6a-original-2606', 'product', ORIGINAL, row['product_id']))))
        rows.append({'product_id': product, 'business_date': row['business_date'],
                     'sales': int(row['fulfilled_sales']),
                     'balance': int(row['reference_on_hand_end']),
                     'delivery': int(row['reference_delivery_units']),
                     'availability': ('unknown' if row['stockout'] == 'True' and int(row['fulfilled_sales']) > 0
                                      else 'stockout' if row['stockout'] == 'True'
                                      else 'in_stock' if int(row['reference_on_hand_end']) > 0
                                      else 'unknown')})
if len(rows) != 100 * ((date.fromisoformat(end) - date.fromisoformat(start)).days + 1) or len({r['product_id'] for r in rows}) != 100:
    raise ValueError('Original first-location holdout scope changed')
if '--compact' in sys.argv:
    print(json.dumps([[r['product_id'], r['business_date'], r['sales']] for r in rows], separators=(',', ':')))
else:
    print(json.dumps(rows, separators=(',', ':')))
