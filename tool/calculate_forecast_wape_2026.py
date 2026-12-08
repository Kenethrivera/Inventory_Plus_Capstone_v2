import collections
import datetime as dt
import json
import re
from decimal import Decimal
from pathlib import Path

from inspect_dataset_xlsx import sheets

ROOT = Path(__file__).resolve().parent
DATA = Path(r'C:\Users\USER\Downloads\DATASET')
pred = json.loads((ROOT / 'forecast_wape_2026_predictions.json').read_text(encoding='utf-8'))
mapping = json.loads((ROOT / 'forecast_wape_2026_mapping.json').read_text(encoding='utf-8'))
by_sku = {p['sku']: p for p in pred}

def norm(s):
    return re.sub(r'[^A-Z0-9]+', ' ', str(s or '').upper()).strip()

def unit(s):
    s = norm(s)
    return {'GALLON':'GAL','GALLONS':'GAL','GAL':'GAL','LITTER':'LTR','LITRE':'LTR','LITER':'LTR','LITERS':'LTR','LT':'LTR','L':'LTR','PC':'PCS','PCS':'PCS','PIECE':'PCS','PIECES':'PCS','BT':'BTL','BOTTLE':'BTL','BOTE':'BTL','KILO':'KG','KL':'KG'}.get(s,s)

lookups = collections.defaultdict(set)
for m in mapping:
    if m['sku'] in by_sku:
        lookups[(norm(m['source_article']),unit(m['unit']))].add(m['sku'])
name_lookup = collections.defaultdict(set)
for p in pred:
    name_lookup[norm(p['name'])].add(p['sku'])

actual = collections.defaultdict(Decimal)
amount = collections.defaultdict(Decimal)
coverage = collections.Counter()
unmatched = collections.Counter()
source_counts = collections.Counter()

def add(day, article, raw_unit, qty, money, source):
    try:
        d = dt.datetime(1899,12,30) + dt.timedelta(days=float(day))
        date = d.date().isoformat()
        if not ('2026-10-27' <= date <= '2026-11-09'):
            return
        quantity = Decimal(str(qty))
        sales = Decimal(str(money)) if money not in ('',None) else Decimal(0)
    except (ValueError, TypeError):
        return
    source_counts[(date,source)] += 1
    skus = lookups.get((norm(article),unit(raw_unit)),set())
    if len(skus) != 1:
        skus = name_lookup.get(norm(article),set())
    if len(skus) != 1:
        coverage[(date,'unmatched_lines')] += 1
        unmatched[(norm(article),unit(raw_unit))] += 1
        return
    sku = next(iter(skus))
    actual[(date,sku)] += quantity
    amount[(date,sku)] += sales
    coverage[(date,'matched_lines')] += 1

for name, rows in sheets(DATA / 'Paint_and_Hardware_Materials_Transcription-v7.xlsx'):
    if name == 'All Items':
        for _,v in rows[4:]:
            add(v.get('C'),v.get('F'),v.get('E'),v.get('D'),v.get('I'),name)
for name, rows in sheets(DATA / 'Sales_Categorized_Fixed_v3 (1) (1).xlsx'):
    if name == 'Nov 2-9':
        for _,v in rows[1:]:
            add(v.get('B'),v.get('E'),v.get('D'),v.get('C'),v.get('H'),name)

dates = [(dt.date(2026,10,27)+dt.timedelta(days=i)).isoformat() for i in range(14)]
totals = collections.Counter()
print('date,source_lines,matched_lines,actual_units,pred_units,abs_unit_error,unit_wape,actual_sales,estimated_pred_sales,abs_sales_error,sales_wape')
for date in dates:
    lines = sum(n for (d,_),n in source_counts.items() if d == date)
    matched = coverage[(date,'matched_lines')]
    if not lines:
        print(f'{date},MISSING')
        continue
    if not matched:
        print(f'{date},{lines},0,NO_MATCH')
        continue
    # Evaluate products present in the actual source; no zero-sales assumption for absent products.
    skus = {s for d,s in actual if d == date}
    au = sum(actual[(date,s)] for s in skus)
    pu = sum(Decimal(by_sku[s]['daily_forecast']) for s in skus)
    eu = sum(abs(actual[(date,s)]-Decimal(by_sku[s]['daily_forecast'])) for s in skus)
    av = sum(amount[(date,s)] for s in skus)
    pv = sum(Decimal(by_sku[s]['daily_forecast'])*Decimal(by_sku[s]['price']) for s in skus)
    ev = sum(abs(amount[(date,s)]-Decimal(by_sku[s]['daily_forecast'])*Decimal(by_sku[s]['price'])) for s in skus)
    for k,v in [('au',au),('pu',pu),('eu',eu),('av',av),('pv',pv),('ev',ev)]: totals[k]+=v
    print(f'{date},{lines},{matched},{au},{pu:.3f},{eu:.3f},{eu/au*100 if au else 0:.2f}%,{av},{pv:.2f},{ev:.2f},{ev/av*100 if av else 0:.2f}%')
print('TOTAL',dict(totals),'matched_lines',sum(v for (d,k),v in coverage.items() if k=='matched_lines'),'source_lines',sum(source_counts.values()))
print('TOTAL_WAPE',f"units={totals['eu']/totals['au']*100:.2f}%",f"sales={totals['ev']/totals['av']*100:.2f}%")
print('TOP_UNMATCHED',unmatched.most_common(25))
