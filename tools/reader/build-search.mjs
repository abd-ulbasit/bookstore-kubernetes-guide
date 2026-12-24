// Write the search index: node build-search.mjs <records.json> <output directory>
//
// The records come from records.py. Pagefind runs here, at build time, and in the
// reader's browser. Nothing is sent to a server.
import fs from 'node:fs';
import * as pagefind from 'pagefind';

const [input, outputPath] = process.argv.slice(2);
const { records, words } = JSON.parse(fs.readFileSync(input, 'utf8'));

const escape = (text) => text.replace(/[&<>"]/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;' })[c]);
// In attributes, so that the text of a record is only what the page says there.
const meta = (name, text) => (text ? `<i data-pagefind-meta="${name}[data-v]" data-v="${escape(text)}"></i>` : '');
// A filter is stored with a record and is not searched: for what is only shown.
const shown = (name, text) => (text ? `<i data-pagefind-filter="${name}[data-v]" data-v="${escape(text)}"></i>` : '');

const { index, errors } = await pagefind.createIndex({ forceLanguage: 'en', maxFragments: 800 });
if (errors.length) throw new Error(errors.join('\n'));

for (const r of records) {
  const [heading, prose, code] = r.weights;
  const content = `<html lang="en"><body>${meta('title', r.name)}${meta('chapter', r.chapter)}${meta('terms', r.terms)}`
    + shown('title', r.title) + shown('page', r.page) + shown('part', r.part)
    + `<h2 data-pagefind-weight="${heading}">${escape(r.title)}</h2>`
    + `<p data-pagefind-weight="${prose}">${escape(r.prose)}</p>`
    + (r.code ? `<pre data-pagefind-weight="${code}">${escape(r.code)}</pre>` : '')
    + '</body></html>';
  const added = await index.addHTMLFile({ url: `/${r.url}`, content });
  if (added.errors.length) throw new Error(`${r.url}: ${added.errors.join('; ')}`);
}

const written = await index.writeFiles({ outputPath });
if (written.errors.length) throw new Error(written.errors.join('\n'));
fs.writeFileSync(`${outputPath}/words.txt`, words);
// Only the parts the site uses: not Pagefind's own search box.
for (const file of fs.readdirSync(outputPath)) {
  if (/^pagefind-(ui|modular-ui|component-ui|highlight|worker|playground)/.test(file)) fs.rmSync(`${outputPath}/${file}`, { recursive: true });
}
// The wasm and the script are Pagefind's, and its licence goes with them.
fs.copyFileSync(new URL('node_modules/pagefind/LICENSE/LICENSE', import.meta.url), `${outputPath}/LICENSE.txt`);
await pagefind.close();
console.log(`${records.length} search records`);
