import fs from 'node:fs/promises';
import { getDocument } from '../outputs/add_product_units_2026_11_27/node_modules/pdfjs-dist/legacy/build/pdf.mjs';

const file = 'C:/Users/USER/Downloads/INVENTORY-PLUS-Final-Manuscript_Updated.pdf';
const bytes = new Uint8Array(await fs.readFile(file));
const pdf = await getDocument({data:bytes,useSystemFonts:true}).promise;
const out=[];
for(let n=1;n<=pdf.numPages;n++){
  const page=await pdf.getPage(n);
  const content=await page.getTextContent();
  out.push(`\n===== PDF PAGE ${n} =====\n`+content.items.map(x=>x.str).join(' '));
}
await fs.writeFile('outputs/manuscript_updated_extracted.txt',out.join('\n'),'utf8');
process.stdout.write(`Extracted ${pdf.numPages} pages\n`);
