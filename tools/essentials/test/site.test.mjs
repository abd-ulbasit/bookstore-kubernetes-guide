// The built site, read as files: the short view of every chapter.
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';
import { test } from 'node:test';
import zlib from 'node:zlib';
import { chapters, pages, read, ROOT, SITE, withSwitch } from './pages.mjs';

const ids = (html) => [...html.matchAll(/<h[1-6] id="([^"]+)"/g)].map((match) => match[1]);
const data = new Map(fs.readdirSync(path.join(ROOT, 'tools/essentials/data')).filter((file) => file.endsWith('.json'))
  .flatMap((file) => Object.entries(JSON.parse(fs.readFileSync(path.join(ROOT, 'tools/essentials/data', file), 'utf8')))));

test('the checker knows the anchors that the site has', () => {
  const known = JSON.parse(execFileSync(process.env.PY || 'python3', [path.join(ROOT, 'tools/essentials/check.py'), '--ids'],
    { encoding: 'utf8', maxBuffer: 1 << 24 }));
  assert.equal(Object.keys(known).length, chapters.length);
  for (const [chapter, expected] of Object.entries(known)) {
    assert.deepEqual(ids(read(chapter.replace(/\.md$/, '/index.html'))), expected, chapter);
  }
});

test('most chapters have the switch, and no other page does', (t) => {
  t.diagnostic(`${withSwitch.length} of ${chapters.length} chapters have the switch`);
  assert.ok(withSwitch.length > chapters.length / 2, `${withSwitch.length} of ${chapters.length}`);
  const others = pages.filter((file) => !chapters.includes(file) && /class="es-(switch|body|fold)/.test(read(file)));
  assert.deepEqual(others, []);
});

test('a chapter with the switch closes what its entry says, and one without closes nothing', () => {
  for (const file of chapters) {
    const html = read(file), entry = data.get(file.replace(/\/index\.html$/, '.md'));
    const closed = [...html.matchAll(/<div class="es-body" data-es="([^"]+)"/g)].map((match) => match[1]);
    const expected = withSwitch.includes(file) ? entry.fold.map((fold) => fold.id).sort() : [];
    assert.deepEqual([...closed].sort(), expected, file);
    assert.equal(html.split('</div><!--es-->').length - 1, closed.length, file);
  }
});

test('a link is marked only if what it points at closes', () => {
  let marked = 0;
  for (const file of withSwitch) {
    const html = read(file);
    for (const [, tag] of html.matchAll(/(<a\s[^>]*class="es-to[^>]*>)/g)) {
      const id = decodeURIComponent(/href="[^"]*#([^"]+)"/.exec(tag)[1]);
      assert.ok(html.includes(`id="${id}"`), `${file}: ${id}`);
      marked += 1;
    }
  }
  assert.ok(marked > 0);
});

test('no heading, table of contents or search title names how a drawing was written', () => {
  const ending = /\((Mermaid|ASCII)(,? sequence)?\)\s*</;
  for (const file of pages) {
    const html = read(file);
    const shown = [...html.matchAll(/<h[1-6] id="[^"]*"[^>]*>(.*?<a class="headerlink")/g)].map((match) => match[1]);
    const toc = [...html.matchAll(/<nav class="md-nav md-nav--secondary"[\s\S]*?<\/nav>/g)].map((match) => match[0]);
    assert.deepEqual([...shown, ...toc].filter((text) => ending.test(text)), [], file);
  }
});

test('the words of the switch are not in the search index', () => {
  const fragments = path.join(SITE, 'pagefind/fragment');
  for (const file of fs.readdirSync(fragments)) {
    const text = zlib.gunzipSync(fs.readFileSync(path.join(fragments, file))).toString();
    assert.doesNotMatch(text, /sections? (are|is) closed|Show all \d+ lines|Closed here:|about \d+ min to read/);
  }
});
