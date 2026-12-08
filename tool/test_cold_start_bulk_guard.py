"""Offline sensitivity test for short-history bulk/intermittent demand."""
import csv
import json
from collections import Counter, defaultdict
from decimal import Decimal
from pathlib import Path

BASE=Path(__file__).resolve().parent
OUT=BASE.parent/'outputs'/'forecast_sales_cleanup_2026_11_30_v3'
pred=json.loads((BASE/'forecast_wape_2026_predictions.json').read_text(encoding='utf-8'))
train=json.loads((BASE/'forecast_training_sales_2026_v2.json').read_text(encoding='utf-8'))
with (OUT/'scenario_sales_lines.csv').open(encoding='utf-8-sig',newline='') as f:
    sales=list(csv.DictReader(f))

active=Counter()
training_total=defaultdict(Decimal)
for row in train:
    active[row['sku']]+=1
    training_total[row['sku']]+=Decimal(row['qty'])
actual=defaultdict(Decimal)
for row in sales:
    if row['mapping_status'] in ('mapped_forecast','provisional_forecast'):
        actual[row['sku']]+=Decimal(row['quantity'])

def multiplier(sku,rule):
    days=active[sku]
    total=training_total[sku]
    if rule=='frozen_mean': return Decimal(1)
    if rule=='one_day_bulk_25pct' and days==1 and total>=20: return Decimal('0.25')
    if rule=='one_day_bulk_zero' and days==1 and total>=20: return Decimal(0)
    if rule=='sparse_half' and days<=2: return Decimal('0.5')
    return Decimal(1)

rules=['frozen_mean','one_day_bulk_25pct','one_day_bulk_zero','sparse_half']
summary=[]
for rule in rules:
    for unit in sorted({p['unit'] for p in pred}):
        group=[p for p in pred if p['unit']==unit]
        a=sum((actual[p['sku']] for p in group),Decimal(0))
        f=sum((Decimal(p['daily_forecast'])*28*multiplier(p['sku'],rule) for p in group),Decimal(0))
        err=sum((abs(Decimal(p['daily_forecast'])*28*multiplier(p['sku'],rule)-actual[p['sku']]) for p in group),Decimal(0))
        summary.append({'rule':rule,'unit':unit,'product_count':len(group),
                        'affected_products':sum(multiplier(p['sku'],rule)!=1 for p in group),
                        'actual_units':str(a),'forecast_units':str(f),
                        '28day_wape_pct':str(err/a*100) if a else '',
                        'bias_pct':str((f-a)/a*100) if a else ''})
with (OUT/'cold_start_sensitivity.csv').open('w',encoding='utf-8-sig',newline='') as f:
    w=csv.DictWriter(f,fieldnames=list(summary[0]));w.writeheader();w.writerows(summary)
for row in summary:
    if row['unit'] in ('pcs','gal','ltr'):
        print(row)
print('Blind rivet training:',active['SKU-YWG3KMJK'],training_total['SKU-YWG3KMJK'])
