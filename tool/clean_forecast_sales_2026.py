"""Create auditable Oct 27-Nov 23 sales lines and a separate mock scenario."""
import csv
import datetime as dt
import json
import re
from collections import Counter, defaultdict
from decimal import Decimal, InvalidOperation
from difflib import SequenceMatcher
from pathlib import Path

from inspect_dataset_xlsx import sheets

BASE = Path(__file__).resolve().parent
DATA = Path(r'C:\Users\USER\Downloads\DATASET')
OUT = BASE.parent / 'outputs' / 'forecast_sales_cleanup_2026_11_30_v3'
OUT.mkdir(parents=True, exist_ok=True)
catalog = json.loads((BASE / 'forecast_wape_2026_catalog.json').read_text(encoding='utf-8'))
pred = json.loads((BASE / 'forecast_wape_2026_predictions.json').read_text(encoding='utf-8'))
mapping = json.loads((BASE / 'forecast_wape_2026_mapping.json').read_text(encoding='utf-8'))
products = {p['sku']: p for p in catalog}
forecast_skus = {p['sku'] for p in pred}

def norm(value):
    return re.sub(r'[^A-Z0-9]+', ' ', str(value or '').upper()).strip()

def norm_unit(value):
    s = norm(value)
    return {'GALLON':'gal','GALLONS':'gal','GAL':'gal','LITTER':'ltr','LITRE':'ltr',
            'LITER':'ltr','LITERS':'ltr','LT':'ltr','LTR':'ltr','L':'ltr','PC':'pcs',
            'PCS':'pcs','PIECE':'pcs','PIECES':'pcs','BT':'btl','BOTTLE':'btl',
            'BTL':'btl','BOTE':'btl','KILO':'kg','KG':'kg','KL':'kg',
            'BAG':'bag','TIN':'tin','MTR':'mtr'}.get(s,s.lower())

def dec(value):
    try:
        x = Decimal(str(value))
        return x if x.is_finite() else None
    except (InvalidOperation, TypeError):
        return None

def date_of(value):
    try:
        return (dt.date(1899,12,30)+dt.timedelta(days=int(Decimal(str(value))))).isoformat()
    except (ValueError, TypeError, InvalidOperation):
        return None

historic = defaultdict(set)
for row in mapping:
    historic[(norm(row['source_article']),norm_unit(row['unit']))].add(row['sku'])
names = defaultdict(set)
for p in catalog:
    names[(norm(p['name']),norm_unit(p['unit']))].add(p['sku'])

# Reviewable source-name aliases. Each is a unique catalog identity at this unit.
# Broad labels (e.g. Roller, Gloss Latex, Paint Thinner) are deliberately absent.
ALIASES = {
    ('R/S IVORY','gal'):'SKU-JFSLAFRR',
    ('EPOXY REDUCER','gal'):'SKU-ZJFBPJLM',
    ('QDE FLAT BLACK','gal'):'SKU-YYUD961L',
    ('AUTOMOTIVE LACQUER WHITE','gal'):'SKU-XDKGR6Q4',
    ('R/G SPANISH RED','tin'):'SKU-EMFMQYD6',
    ('R/G CHOCOLATE BROWN','ltr'):'SKU-OFJSGKP6',
    ('R/G SAMAR BEIGE','gal'):'SKU-AILHMM9Y',
    ('QDE CHOCOLATE BROWN','ltr'):'SKU-EPFF0REY',
    ('QDE MEDIUM GRAY','gal'):'SKU-LHI6SYSI',
    ('QDE MEDIUM GREY','ltr'):'SKU-GV2XRWCP',
    ('QDE CARAMEL BROWN','gal'):'SKU-6LX3B353',
    ('ACRYTEX PRIMER','gal'):'SKU-GUSYTGZ4',
    ('ACRYTER PRIMER','gal'):'SKU-GUSYTGZ4',
    ('QDE BLACK','ltr'):'SKU-Q4EOF9HD',
    ('EXPOY PRIMER','ltr'):'SKU-0YCNL7HS',
    ('EPOXY PRIMER','ltr'):'SKU-0YCNL7HS',
    ('R|S PACIFIC BLUE','tin'):'SKU-MI43K8NV',
    ('BIG ROLLER','pcs'):'SKU-PFR52K6O',
    ('ACRYTEX COLOR BLACK','gal'):'SKU-077K04E1',
    ('SPAR VARNISH','ltr'):'SKU-HXLSGHDT',
    ('WALL PUTTY','gal'):'SKU-MTQ4I1L8',
    ('SINCLAIR CASCARA','ltr'):'SKU-WINRH4GZ',
    ('BUILD RITE','ltr'):'SKU-8309P52E',
    ('BUILDRITE','ltr'):'SKU-8309P52E',
    ('DYARYO','kg'):'SKU-XNRDWKSX',
    ('PUTTY MASTER','gal'):'SKU-J05VC0JW',
    ('LACQUER PUTTY','gal'):'SKU-1Q77ZRYJ',
    ('LACQUER PRIMER SURFACER','gal'):'SKU-V2679HIR',
    ('VULCASEAL','ltr'):'SKU-44GKOQJD',
    ('BRUSH 1/2','pcs'):'SKU-2FPDXCTB',
    ('SAND PAPER 150','pcs'):'SKU-TXIDLSJ9',
    ('BALA ROLLER','pcs'):'SKU-54B1889E',
    ('BABY ROLLER','pcs'):'SKU-54B1889E',
    ('NIXON PAINT','gal'):'SKU-6FS12KS0',
    ('ROOFGUARD PACIFIC BLUE','tin'):'SKU-XDFFCO1D',
    ('ROOFGARD PACIFIC BLUE','tin'):'SKU-XDFFCO1D',
    ('S/R WHITE','gal'):'SKU-PHS3VNKH',
    ('S|R WHITE','gal'):'SKU-PHS3VNKH',
    ('EPOXY NON-SAG','ltr'):'SKU-XCOOGKOT',
    ('EXP0Y NON-SAG','ltr'):'SKU-XCOOGKOT',
    ('PAINT BRUSH 2','pcs'):'SKU-2PHVP5DB',
    ('PAINT BRUSH 1','pcs'):'SKU-2BC5JT9X',
    ('SKIM COAT','bag'):'SKU-966EC2EC',
    ('SKIMCOAT','bag'):'SKU-966EC2EC',
    ('HARDENER BIG','pcs'):'SKU-B66U6A83',
    ('SACHET','pcs'):'SKU-3SSHN3WR',
}
for key,sku in ALIASES.items():
    assert sku in products and norm_unit(products[sku]['unit']) == key[1], (key,sku)
ALIASES = {(norm(article),u):sku for (article,u),sku in ALIASES.items()}

# Best supported identity where the source omits a brand/variant. These remain
# explicitly provisional, so downstream evaluation can include or exclude them.
GUESSES = {
    ('FLAT LATEX WHITE','gal'):'SKU-BEKCWC8V',
    ('ROLLER','pcs'):'SKU-PFR52K6O',
    ('LIHA #120','pcs'):'SKU-M1GFWMM2',
    ('GLOSS LATEX YELLOW','ltr'):'SKU-E1Z451ZO',
    ('DREAM COAT FLAT LATEX WHITE','gal'):'SKU-ZQW0N6JY',
    ('TITAN SUPERFLEX ELASTOMERIC PAINT MOCHA BLANCH','gal'):'SKU-F7H4SX9I',
    ('EPOXY REDUCER','ltr'):'SKU-81ACD000',
    ('FLEXIBOND BOYSEN','ltr'):'SKU-X52CKSMN',
    ('ACRYLIC EMULSIUON','ltr'):'SKU-N4SWXTB3',
    ('NATION MAPLE','ltr'):'SKU-WVA979U2',
    ('CATALYST EXPOXY','ltr'):'SKU-Y9LJNW9I',
    ('CHOCOLATE BROWN QDE','tin'):'SKU-N4KX5SCS',
    ('ROLLER 4 COTTON','pcs'):'SKU-5YIU1Z6V',
    ('FLAT WALL ENAMEL','gal'):'SKU-RU4ELWP2',
    ('SAND PAPER','pcs'):'SKU-M1GFWMM2',
    ('MASKING TAPE','pcs'):'SKU-T95VH7HQ',
    ('SPRAY PAINT','pcs'):'SKU-5ARF2Y3G',
    ('BASAHAN','pcs'):'SKU-S978RVMK',
    ('GLOSS LATEX','tin'):'SKU-VSBS9NYO',
    ('GLOSS LATEX','gal'):'SKU-FL99WNE0',
    ('QDE BLACK','ltr'):'SKU-Q4EOF9HD',
}
GUESSES = {(norm(article),u):sku for (article,u),sku in GUESSES.items()}
for key,sku in GUESSES.items():
    assert sku in products, (key,sku)

def suggestions(article, unit, price):
    if not article:
        return []
    options = []
    for p in catalog:
        if unit and norm_unit(p['unit']) != unit:
            continue
        score = SequenceMatcher(None,norm(article),norm(p['name'])).ratio()
        if price is not None and dec(p['price']) == price:
            score += 0.05
        options.append((float(score),p['sku'],p['name']))
    return [f'{sku}: {name}' for _,sku,name in sorted(options,reverse=True)[:3]]

lines = []
excluded = []
files = [
    ('Paint_and_Hardware_Materials_Transcription-v8_NOV-10-14.xlsx','All Items',
     {'date':'C','quantity':'D','unit':'E','article':'F','price':'G','amount':'I','note':'K'}),
    ('Sales_Categorized_Fixed_v3 (1) (1).xlsx','Nov 2-9',
     {'date':'B','quantity':'C','unit':'D','article':'E','price':'G','amount':'H','note':'I'}),
    ('Sales_Categorized_Fixed_v3 (1) (1).xlsx','Nov 18-23',
     {'date':'B','quantity':'C','unit':'D','article':'E','price':'G','amount':'H','note':'I'}),
    ('Sales_Categorized_Fixed_v3 (1) (1).xlsx','Sheet2',
     {'date':'B','quantity':'C','unit':'D','article':'E','price':'G','amount':'H','note':'I'}),
]
for filename,wanted,columns in files:
    for sheet,rows in sheets(DATA / filename):
        if sheet != wanted:
            continue
        for row_number,cell in rows:
            date = date_of(cell.get(columns['date']))
            if date is None or not ('2026-10-27' <= date <= '2026-11-23'):
                continue
            qty = dec(cell.get(columns['quantity']))
            if qty is None or qty <= 0:
                continue
            article = str(cell.get(columns['article']) or '').strip()
            raw_unit = str(cell.get(columns['unit']) or '').strip()
            unit = norm_unit(raw_unit)
            price = dec(cell.get(columns['price']))
            amount = dec(cell.get(columns['amount']))
            flags = []
            if not article:
                flags.append('blank_article')
            if not raw_unit:
                flags.append('blank_unit')
            if amount is None:
                flags.append('missing_amount')
            if price is not None and amount is not None and abs(qty*price-amount)>Decimal('0.01'):
                flags.append('quantity_price_amount_disagree_review_source')
            candidates = historic.get((norm(article),unit),set())
            method = 'historical_exact_article_unit'
            if not candidates:
                candidates = names.get((norm(article),unit),set())
                method = 'catalog_exact_name_unit'
            if not candidates and (norm(article),unit) in ALIASES:
                candidates = {ALIASES[(norm(article),unit)]}
                method = 'curated_unique_alias_unit'
            if len(candidates)>1 and price is not None:
                price_matches={s for s in candidates if s in products and dec(products[s]['price'])==price}
                if len(price_matches)==1:
                    candidates=price_matches
                    method='historical_article_unit_unique_catalog_price'
                    flags.append('price_based_identity_review')
            if len(candidates)!=1 and (norm(article),unit) in GUESSES:
                candidates={GUESSES[(norm(article),unit)]}
                method='provisional_best_guess'
                flags.append('provisional_identity_review')
            if len(candidates) != 1:
                status = 'ambiguous' if len(candidates)>1 else 'unresolved'
                sku = ''
                method = ''
            else:
                sku = next(iter(candidates))
                if method=='provisional_best_guess':
                    status = 'provisional_forecast' if sku in forecast_skus else 'provisional_other'
                else:
                    status = 'mapped_forecast' if sku in forecast_skus else 'mapped_outside_forecast'
            product = products.get(sku,{})
            cleaned={
                'source_file':filename,'source_sheet':sheet,'source_row':row_number,
                'provenance':'observed_source','mock_basis_date':'',
                'date':date,'source_article':article,'source_unit':raw_unit,
                'unit_normalized':unit,'quantity':str(qty),'source_unit_price':str(price or ''),
                'source_amount':str(amount or ''),'sku':sku,'catalog_name':product.get('name',''),
                'mapping_status':status,'mapping_method':method,
                'review_flags':'|'.join(flags),'source_note':str(cell.get(columns['note']) or ''),
                'candidate_skus':' | '.join(suggestions(article,unit,price)) if not sku else '',
            }
            if date=='2026-11-06' or not article:
                cleaned['review_flags'] += ('|excluded_user_identified_error' if date=='2026-11-06' else '|excluded_blank_article')
                excluded.append(cleaned)
            else:
                lines.append(cleaned)

fields = list(lines[0])
with (OUT/'cleaned_sales_lines.csv').open('w',encoding='utf-8-sig',newline='') as f:
    w=csv.DictWriter(f,fieldnames=fields);w.writeheader();w.writerows(lines)
with (OUT/'excluded_sales_lines.csv').open('w',encoding='utf-8-sig',newline='') as f:
    w=csv.DictWriter(f,fieldnames=fields);w.writeheader();w.writerows(excluded)

mock=[]
for target,basis in [('2026-11-15','2026-11-08'),('2026-11-16','2026-11-09'),('2026-11-17','2026-11-10')]:
    for row in lines:
        if row['date']==basis:
            copy=dict(row)
            copy['date']=target
            copy['provenance']='synthetic_weekday_replay'
            copy['mock_basis_date']=basis
            copy['review_flags']=(copy['review_flags']+'|synthetic_not_observed').strip('|')
            mock.append(copy)
with (OUT/'mock_sales_lines_nov15_17.csv').open('w',encoding='utf-8-sig',newline='') as f:
    w=csv.DictWriter(f,fieldnames=fields);w.writeheader();w.writerows(mock)
with (OUT/'scenario_sales_lines.csv').open('w',encoding='utf-8-sig',newline='') as f:
    w=csv.DictWriter(f,fieldnames=fields);w.writeheader();w.writerows(lines+mock)
with (OUT/'mapping_review.csv').open('w',encoding='utf-8-sig',newline='') as f:
    w=csv.DictWriter(f,fieldnames=fields);w.writeheader();w.writerows(r for r in lines if r['mapping_status'] in ('ambiguous','unresolved') or r['review_flags'])

daily=defaultdict(list)
for row in lines+mock: daily[row['date']].append(row)
with (OUT/'daily_coverage.csv').open('w',encoding='utf-8-sig',newline='') as f:
    w=csv.writer(f);w.writerow(['date','store_status','source_lines','mapped_forecast_lines','mapped_other_lines','unresolved_lines','source_amount','mapped_forecast_amount','evaluation_ready'])
    for i in range(28):
        d=(dt.date(2026,10,27)+dt.timedelta(days=i)).isoformat()
        rows=daily[d]
        status=('synthetic_weekday_replay' if d in ('2026-11-15','2026-11-16','2026-11-17') else
                'closed_verified_by_store_owner' if d=='2026-11-01' else
                'excluded_user_identified_error' if d=='2026-11-06' else
                'source_present' if rows else 'missing_source')
        total=sum((dec(r['source_amount']) or Decimal(0) for r in rows),Decimal(0))
        covered=sum((dec(r['source_amount']) or Decimal(0) for r in rows if r['mapping_status']=='mapped_forecast'),Decimal(0))
        w.writerow([d,status,len(rows),sum(r['mapping_status']=='mapped_forecast' for r in rows),
                    sum(r['mapping_status']=='mapped_outside_forecast' for r in rows),
                    sum(r['mapping_status'] in ('ambiguous','unresolved','provisional_forecast','provisional_other') for r in rows),
                    total,covered,'no' if d=='2026-11-06' or (rows and any(r['mapping_status'] in ('ambiguous','unresolved','provisional_forecast','provisional_other') for r in rows)) else 'pending_full_panel_check'])

with (OUT/'forecast_product_day_panel.csv').open('w',encoding='utf-8-sig',newline='') as f:
    w=csv.writer(f)
    w.writerow(['date','sku','product_name','unit','frozen_forecast_units','known_actual_units',
                'known_actual_sales','actual_status','source_line_count'])
    for i in range(28):
        d=(dt.date(2026,10,27)+dt.timedelta(days=i)).isoformat()
        for p in pred:
            matched=[r for r in daily[d] if r['sku']==p['sku'] and r['mapping_status']=='mapped_forecast']
            if d=='2026-11-01':
                actual_units='0';sales='0';status='verified_store_closed_zero'
            elif d=='2026-11-06':
                actual_units='0';sales='0';status='assumed_zero_after_invalid_receipt_exclusion'
            elif d in ('2026-11-15','2026-11-16','2026-11-17'):
                actual_units='';sales='';status='synthetic_scenario_only'
            elif matched:
                actual_units=str(sum((dec(r['quantity']) for r in matched),Decimal(0)))
                sales=str(sum((dec(r['source_amount']) or Decimal(0) for r in matched),Decimal(0)))
                status='partial_known_sales_pending_source_resolution'
            else:
                actual_units='';sales='';status='unknown_no_matched_line'
            w.writerow([d,p['sku'],p['name'],p['unit'],p['daily_forecast'],
                        actual_units,sales,status,len(matched)])

summary=Counter(r['mapping_status'] for r in lines)
print('Output:',OUT)
print('Line statuses:',dict(summary),'total',len(lines))
print('Flag counts:',dict(Counter(flag for row in lines for flag in row['review_flags'].split('|') if flag)))
print('Dates:',dict(Counter(r['date'] for r in lines)))
