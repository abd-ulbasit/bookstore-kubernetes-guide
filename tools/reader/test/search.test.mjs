// Does search find what readers ask for? The questions, and the chapter each one
// should lead to, are in search-questions.json, which says when they were written.
// If one fails, mend the search or the chapter, not the list.
import assert from 'node:assert/strict';
import fs from 'node:fs';
import { test } from 'node:test';
import { ROOT, SITE, code, pages, start } from './worker.mjs';

const { questions, held_out } = JSON.parse(fs.readFileSync(`${ROOT}tools/reader/search-questions.json`, 'utf8'));
// Nothing is tuned on the held-out questions, so more of them may fail. A few sit
// between the third and the fourth place, and cross with any change to a chapter.
const TARGET = { questions: 0.9, held_out: 0.85 };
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
    assert.ok(share >= TARGET[name], `${(100 * share).toFixed(1)} % is under ${100 * TARGET[name]} %`);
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

test('example files, runbooks and the drills of Appendix G come after the chapters', async () => {
  for (const { ask: question } of [...questions, { ask: 'my app is slow' }]) {
    const { items } = await ask(question);
    const best = items[0]?.[0].location ?? '';
    assert.doesNotMatch(best, /^examples\/|#scenario-\d/, question);
  }
});

test('a message with names that only the reader has is still answered, and says what it left out', async () => {
  for (const [question, unknown] of [
    ['ImagePullBackOff ghcr.io/acme/app:1.2', 'ghcr.io/acme/app'],
    ['Failed to pull image "zzshop:v1": rpc error: code = NotFound', 'zzshop'],
    ['Readiness probe failed: Get "http://10.244.1.7:8080/zzhealth": connection refused', 'zzhealth'],
    ['Error: couldn\'t find key ZZ_TOKEN in Secret zzshop/zzkeys', 'zz_token'],
  ]) {
    const { items } = await ask(question);
    assert.ok(items.length >= 3, `${question}: ${items.length} pages`);
    const [{ location, terms }] = items[0];
    assert.match(location, /^\d\d-/, question);
    const missing = Object.keys(terms).filter((word) => !terms[word]);
    assert.ok(missing.some((word) => word.includes(unknown)), `${question}: missing are ${missing}`);
  }
});

test('an address, a digest or a Pod name in a message does not steer it', async () => {
  const same = async (a, b) => assert.deepEqual(pages(await ask(a)).slice(0, 5), pages(await ask(b)).slice(0, 5), a);
  await same('dial tcp 10.96.0.1:443: i/o timeout', 'dial tcp: i/o timeout');
  await same('0/7 nodes are available', 'nodes are available');
  await same('catalog-7d9f8b6c5d-x2x4z exec format error', 'exec format error');
  assert.ok((await ask('169.254.169.254')).items.length > 0, 'an address alone is a question');
});

test('what the scheduler says about preemption does not steer a Pending message', async () => {
  const short = '0/3 nodes are available: 3 Insufficient cpu.';
  const whole = `${short} preemption: 0/3 nodes are available: 3 No preemption victims found for incoming pod.`;
  assert.deepEqual(pages(await ask(whole)).slice(0, 5), pages(await ask(short)).slice(0, 5));
});

test('the chapter that Appendix B names for a term is first when just that term is asked for', async () => {
  for (const [question, chapter] of [['what is a pod', '01.01'], ['node', '00.05'], ['jobs', '01.07'], ['What are taints?', '04.02']]) {
    assert.equal(pages(await ask(question))[0], chapter, question);
  }
});

test('a misspelt word is corrected, and the result says so', async () => {
  const { items: [entries] } = await ask('crashlopbackoff');
  const page = entries.find(({ location }) => !location.includes('#'));
  assert.match(page.title, /Results for “crashloopbackoff”/);
});

test('the word being typed is completed, but not in a question wider than the field on a phone', async () => {
  assert.deepEqual((await ask('kubectl namesp')).suggest, ['kubectl', 'namespace']);
  assert.deepEqual((await ask('0/3 nodes are available: insufficient mem')).suggest, []);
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
