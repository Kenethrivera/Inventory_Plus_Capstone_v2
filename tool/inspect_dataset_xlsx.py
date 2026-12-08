import glob
import os
import re
import sys
import zipfile
import xml.etree.ElementTree as ET

NS = {'m': 'http://schemas.openxmlformats.org/spreadsheetml/2006/main',
      'r': 'http://schemas.openxmlformats.org/officeDocument/2006/relationships',
      'p': 'http://schemas.openxmlformats.org/package/2006/relationships'}

def sheets(path):
    with zipfile.ZipFile(path) as z:
        shared = []
        if 'xl/sharedStrings.xml' in z.namelist():
            root = ET.fromstring(z.read('xl/sharedStrings.xml'))
            shared = [''.join(x.itertext()) for x in root.findall('m:si', NS)]
        book = ET.fromstring(z.read('xl/workbook.xml'))
        rels = ET.fromstring(z.read('xl/_rels/workbook.xml.rels'))
        targets = {x.attrib['Id']: x.attrib['Target'].lstrip('/') for x in rels}
        for sh in book.findall('m:sheets/m:sheet', NS):
            target = targets[sh.attrib['{%s}id' % NS['r']]]
            if not target.startswith('xl/'):
                target = 'xl/' + target
            root = ET.fromstring(z.read(target))
            rows = []
            for row in root.findall('m:sheetData/m:row', NS):
                values = {}
                for c in row.findall('m:c', NS):
                    col = re.match(r'[A-Z]+', c.attrib['r']).group()
                    v = c.find('m:v', NS)
                    inline = c.find('m:is', NS)
                    value = v.text if v is not None else ''.join(inline.itertext()) if inline is not None else ''
                    if c.attrib.get('t') == 's' and value:
                        value = shared[int(value)]
                    values[col] = value
                rows.append((row.attrib['r'], values))
            yield sh.attrib['name'], rows

if __name__ == '__main__':
    for path in glob.glob(r'C:\Users\USER\Downloads\DATASET\*.xlsx'):
        print('\nFILE', os.path.basename(path))
        for name, rows in sheets(path):
            print('SHEET', name, 'ROWS', len(rows))
            for row in rows[:8]:
                print(row)
