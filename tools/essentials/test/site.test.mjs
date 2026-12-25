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

// A reader tries a question before seeing its answer. A question is a numbered
// item, a paragraph that starts with a bold number, or a heading under "Test
// your understanding". Its answer is a fold-out inside the item or right after
// it. A chapter whose answers must show goes here, with the reason.
const SHOWN = {};

/** The questions of a self-test that no fold-out follows, and the fold-outs. */
function selfTest(html) {
  const head = /<h([23]) id="test-your-understanding"/.exec(html);
  if (!head) return null;
  const rest = html.slice(head.index + head[0].length, html.indexOf('</article>'));
  const end = rest.search(new RegExp(`<h[1-${head[1]}][ >]`));
  const tags = /<(\/?)(details|ol|ul|li|p|h3|h4)\b[^>]*>(<strong>\d+\.)?/g;
  const lists = [];
  const questions = [];
  let closed = 0;
  let folds = 0;
  for (const [, slash, name, numbered] of rest.slice(0, end < 0 ? rest.length : end).matchAll(tags)) {
    if (name === 'details') {
      if (slash) closed -= 1;
      else {
        if (!closed && questions.length) questions.at(-1).folded = true;
        closed += 1;
        folds += 1;
      }
    } else if (closed) continue;
    else if (name === 'ol' || name === 'ul') {
      if (slash) lists.pop();
      else lists.push(name);
    } else if (slash) continue;
    else if ((name === 'li' && lists.join() === 'ol') || (name === 'p' && numbered && !lists.length)
      || name === 'h3' || name === 'h4') {
      questions.push({ folded: false });
    }
  }
  return { folds, shown: questions.flatMap((question, i) => (question.folded ? [] : [i + 1])) };
}

test('every question of a self-test has its answer in a fold-out', () => {
  const wrong = [];
  for (const file of chapters) {
    const found = selfTest(read(file));
    if (!found || file in SHOWN) continue;
    if (!found.folds) wrong.push(`${file}: no fold-out`);
    else if (found.shown.length) wrong.push(`${file}: question ${found.shown.join(', ')}`);
  }
  assert.deepEqual(wrong, []);
});
