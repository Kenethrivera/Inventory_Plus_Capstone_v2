import json
import re
from pathlib import Path

source = Path('database/import_client_sales_one_query.sql').read_text(encoding='utf-8')
match = re.search(r'\$ch_source\$(.*?)\$ch_source\$', source, re.S)
print('Found embedded source:', bool(match))
if match:
    rows = json.loads(match.group(1))
    print('Total rows:', len(rows))
    for row in rows:
        if row.get('date_text') == '2026-11-06' or '0589' in str(row.get('notes', '')):
            print(row)
