"""Exploratory daily, weekly, and 28-day metrics for the labeled mock scenario."""
import csv
import datetime as dt
import json
from collections import defaultdict, Counter
from decimal import Decimal
from pathlib import Path

BASE=Path(__file__).resolve().parent
OUT=BASE.parent/'outputs'/'forecast_sales_cleanup_2026_11_30_v3'
pred=json.loads((BASE/'forecast_wape_2026_predictions.json').read_text(encoding='utf-8'))
products={p['sku']:p for p in pred}

def load(name):
    with (OUT/name).open(encoding='utf-8-sig',newline='') as f:
        return list(csv.DictReader(f))

rows=load('scenario_sales_lines.csv')
actual=defaultdict(Decimal)
for r in rows:
    if r['mapping_status'] in ('mapped_forecast','provisional_forecast') and r['sku'] in products:
        actual[(r['date'],r['sku'])]+=Decimal(r['quantity'])

start=dt.date(2026,10,27)
dates=[(start+dt.timedelta(days=i)).isoformat() for i in range(28)]
assert set(dates)=={r['date'] for r in load('daily_coverage.csv')}
units=sorted({p['unit'] for p in pred})

def score(date_group,unit):
    group=[p for p in pred if p['unit']==unit]
    forecast=actual_total=abs_error=signed=Decimal(0)
    for p in group:
        f=Decimal(p['daily_forecast'])*len(date_group)
        a=sum((actual[(d,p['sku'])] for d in date_group),Decimal(0))
        forecast+=f;actual_total+=a;abs_error+=abs(f-a);signed+=f-a
    return {'forecast_units':str(forecast),'actual_units':str(actual_total),
            'absolute_error_units':str(abs_error),'signed_error_units':str(signed),
            'wape_pct':str(abs_error/actual_total*100) if actual_total else '',
            'bias_pct':str(signed/actual_total*100) if actual_total else '',
            'product_count':len(group)}

def save(name,records):
    with (OUT/name).open('w',encoding='utf-8-sig',newline='') as f:
        w=csv.DictWriter(f,fieldnames=list(records[0]));w.writeheader();w.writerows(records)

# Daily pooled product-day errors, matching the UI's bucket=1 method.
daily=[]
for date in dates:
    for unit in units:
        daily.append({'date':date,'unit':unit,**score([date],unit)})
save('scenario_daily_by_date_unit.csv',daily)

# Nonoverlapping seven-day product totals, matching the UI's bucket=7 method.
weekly=[]
for i in range(0,28,7):
    ds=dates[i:i+7]
    for unit in units:
        weekly.append({'week_start':ds[0],'week_end':ds[-1],'unit':unit,**score(ds,unit)})
save('scenario_weekly_by_unit.csv',weekly)

summary=[]
for unit in units:
    group=[p for p in pred if p['unit']==unit]
    day_forecast=day_actual=day_error=day_signed=Decimal(0)
    week_error=Decimal(0)
    for date in dates:
        for p in group:
            f=Decimal(p['daily_forecast']);a=actual[(date,p['sku'])]
            day_forecast+=f;day_actual+=a;day_error+=abs(f-a);day_signed+=f-a
    for i in range(0,28,7):
        week_error+=Decimal(score(dates[i:i+7],unit)['absolute_error_units'])
    period=score(dates,unit)
    summary.append({'unit':unit,'product_count':len(group),'forecast_units':str(day_forecast),
                    'actual_units':str(day_actual),
                    'daily_wape_pct':str(day_error/day_actual*100) if day_actual else '',
                    'weekly_wape_pct':str(week_error/day_actual*100) if day_actual else '',
                    '28day_wape_pct':period['wape_pct'],
                    'bias_pct':str(day_signed/day_actual*100) if day_actual else '',
                    'daily_abs_error_units':str(day_error),'weekly_abs_error_units':str(week_error),
                    '28day_abs_error_units':period['absolute_error_units']})
save('scenario_28day_metrics_by_unit.csv',summary)

statuses=Counter(r['mapping_status'] for r in rows)
provenance=Counter(r['provenance'] for r in rows)
print('Rows by provenance:',dict(provenance))
print('Rows by match status:',dict(statuses))
print('Units:',summary)
