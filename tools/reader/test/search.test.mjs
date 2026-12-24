// Does search find what readers ask for? The questions, and the chapter each one
// should lead to, are in search-questions.json. They were written before the
// search was tuned. If one fails, mend the search or the chapter, not the list.
import assert from 'node:assert/strict';
import fs from 'node:fs';
import { test } from 'node:test';
import { ROOT, SITE, code, pages, start } from './worker.mjs';

const { questions, held_out } = JSON.parse(fs.readFileSync(`${ROOT}tools/reader/search-questions.json`, 'utf8'));
const TARGET = 0.9;
const ask = await start();

for (const [name, list] of Object.entries({ questions, held_out })) {
  test(`${name}: the right chapter is in the first three results`, async (t) => {
    let found = 0, first = 0;
    for (const { ask: question, want } of list) {
      const got = pages(await ask(question));
      const place = got.findIndex((page) => want.includes(page)) + 1;
      if (place === 1) first += 1;
      if (place && place <= 3) found += 1;
      else t.diagnostic(`${question}: wants ${want.join(' or ')}, place ${place || 'none'}; first are ${got.slice(0, 3).join(', ')}`);
    }
    const share = found / list.length;
    t.diagnostic(`${found} of ${list.length} in the first three (${(100 * share).toFixed(1)} %), ${first} in first place`);
    assert.ok(share >= TARGET, `${(100 * share).toFixed(1)} % is under ${100 * TARGET} %`);
  });
}

test('a result names its part, chapter and section, and jumps to the section', async () => {
  const { items: [entries] } = await ask('pod stuck pending');
  const section = entries[0], page = entries.at(-1);
  assert.match(section.location, /^\d\d-[^/]+\/\d\d-[^/]+\/#[a-z0-9-]+$/);
  assert.equal(page.location, section.location.replace(/#.*/, ''));
  assert.match(page.title, /class="md-search-result__part">Part \d\d/);
  assert.match(page.title.replace(/<[^>]*>/g, ''), new RegExp(`${code(page.location).replace('.', '\\.')} [A-Z]`));
  assert.ok(section.title.length > 3 && section.text.length > 20);
  assert.ok(section.score > page.score, 'Enter opens the highest score: the section');
});

test('a chapter is found by its own title', async (t) => {
  const chapters = fs.readdirSync(SITE, { recursive: true }).map(String)
    .filter((file) => /^\d\d-[^/]+\/\d\d-[^/]+\/index\.html$/.test(file)).sort();
  const later = [];
  for (const file of chapters) {
    const title = fs.readFileSync(`${SITE}/${file}`, 'utf8').match(/<title>\d\d\.\d\d (.*?) - /)[1];
    const got = pages(await ask(title.replace(/&\w+;/g, ' ')));
    if (got[0] !== code(file)) later.push(`${code(file)} ${title}: first are ${got.slice(0, 3).join(', ')}`);
  }
  for (const line of later) t.diagnostic(line);
  t.diagnostic(`${chapters.length - later.length} of ${chapters.length} in first place`);
  assert.ok(later.length <= chapters.length * 0.05, `${later.length} chapters are not first for their own title`);
});

test('example files and runbooks come after the chapters', async () => {
  for (const { ask: question } of questions) {
    const [best] = pages(await ask(question));
    assert.ok(!best?.startsWith('examples/'), `${question}: ${best} is first`);
  }
});

test('a misspelt word is corrected, and the result says so', async () => {
  const { items: [entries] } = await ask('crashlopbackoff');
  const page = entries.find(({ location }) => !location.includes('#'));
  assert.match(page.title, /Results for “crashloopbackoff”/);
});

test('a word that is not in the answer is shown as missing', async () => {
  const { items } = await ask('kubelet zzzzqqqq');
  assert.ok(items.length > 0);
  assert.ok(items.every(([{ terms }]) => terms.zzzzqqqq === false && terms.kubelet === true));
});

test('titles and text are escaped', async () => {
  const { items } = await ask('kubectl describe pod name');
  const html = items.flat().map(({ title, text }) => title + text).join('');
  assert.deepEqual([...new Set(html.match(/<\/?[a-z]+/g))].sort(), ['</mark', '</span', '<mark', '<span']);
});

test('nothing typed, nothing loaded', async () => {
  const loaded = [];
  const quiet = await start({ log: (file) => loaded.push(file) });
  assert.deepEqual((await quiet('')).items, []);
  assert.deepEqual(loaded, []);
});

test('what readers must find for themselves is not in the index', async () => {
  for (const question of ['unfamiliar service exercise', 'orders service review findings', 'rebuild answer patch']) {
    const all = (await ask(question)).items.flat();
    assert.ok(all.every(({ location }) => !location.startsWith('examples/services/unfamiliar')), question);
  }
});
