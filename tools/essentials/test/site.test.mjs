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
// it. Some chapters make the question the summary of its fold-out: there are no
// questions to count then, so the check is that no paragraph stands outside a
// fold-out once the first one has started (before it is the introduction, which
// is not checked). A chapter whose answers must show, or that has no self-test,
// goes here, with the reason.
const SHOWN = {};

/** What is wrong with the self-test of a chapter's page. */
function selfTest(html) {
  const head = /<h([23]) id="test-your-understanding"/.exec(html);
  if (!head) return ['no self-test'];
  const rest = html.slice(head.index + head[0].length, html.indexOf('</article>'));
  const end = rest.search(new RegExp(`<h[1-${head[1]}][ >]`));
  const test = rest.slice(0, end < 0 ? rest.length : end);
  const wrong = [];
  const open = []; // the lists, items and fold-outs that are not closed yet
  const questions = [];
  let folds = 0;
  let loose = 0; // paragraphs outside a fold-out, after the first one
  let start = 0;
  for (const match of test.matchAll(/<(\/?)(details|ol|ul|li|p|h3|h4)\b[^>]*>(<strong>\d+\.)?/g)) {
    const [, slash, name, numbered] = match;
    const inside = open.includes('details');
    if (slash && ['details', 'ol', 'ul', 'li'].includes(name)) {
      // A </li> or </ol> inside a fold-out means the fold-out closed empty and
      // its answer is on the page.
      if (open.pop() !== name) return [`a fold-out is not closed where </${name}> comes`];
      if (name === 'details') {
        const body = test.slice(start, match.index).replace(/^[\s\S]*?<\/summary>/, '');
        if (!body.replace(/<[^>]*>/g, '').trim() && !/<(img|svg)\b/.test(body)) wrong.push(`fold-out ${folds} is empty`);
      }
    } else if (slash) continue;
    else if (name === 'details') {
      if (!inside) {
        if (questions.length) questions.at(-1).folded = true;
        start = match.index;
      }
      open.push(name);
      folds += 1;
    } else {
      const lists = open.filter((tag) => tag === 'ol' || tag === 'ul');
      // The "Answers" heading of five chapters keeps its address; it is not a
      // question, and the line under it is not an answer left outside.
      if (match[0].includes('id="answers"')) continue;
      if (!inside && ((name === 'li' && lists.join() === 'ol') || (name === 'p' && numbered && !lists.length)
        || name === 'h3' || name === 'h4')) {
        questions.push({ folded: false });
      }
      if (!inside && name === 'p' && folds) loose += 1;
      if (name === 'ol' || name === 'ul' || name === 'li') open.push(name);
    }
  }
  if (!folds) return ['no fold-out'];
  const shown = questions.flatMap((question, i) => (question.folded ? [] : [i + 1]));
  if (shown.length) wrong.push(`question ${shown.join(', ')} has no fold-out`);
  if (!questions.length && loose) wrong.push(`${loose} paragraph(s) outside the fold-outs`);
  return wrong;
}

/** The numbers that the lists of a page's self-test show, fold-outs apart. */
function shownNumbers(html) {
  const from = html.indexOf('id="test-your-understanding"');
  const rest = html.slice(from, html.indexOf('</article>'));
  const test = rest.slice(0, /<h[12][ >]|$/.exec(rest).index);
  const numbers = [];
  const open = [];
  let next = 1;
  for (const [tag, slash, name] of test.matchAll(/<(\/?)(details|ol|ul|li)\b[^>]*>/g)) {
    if (slash) open.pop();
    else {
      if (name === 'ol' && !open.length) next = Number(/ start="(\d+)"/.exec(tag)?.[1] ?? 1);
      if (name === 'li' && open.join() === 'ol') numbers.push(next++);
      open.push(name);
    }
  }
  return numbers;
}

test('a self-test shows the question numbers that its Markdown has', () => {
  let numbered = 0;
  for (const file of chapters) {
    const source = fs.readFileSync(path.join(ROOT, 'full-guide', file.replace(/\/index\.html$/, '.md')), 'utf8');
    const section = /^## test your understanding.*$([\s\S]*?)(?=^##? |(?![\s\S]))/im.exec(source)?.[1] ?? '';
    // A list in an answer or in code is not a list of questions.
    const asked = section.replace(/^ *<details[\s\S]*?<\/details>/gm, '').replace(/^(```|~~~)[\s\S]*?^\1/gm, '');
    const written = [...asked.matchAll(/^(\d+)\. /gm)].map((match) => Number(match[1]));
    if (!written.length) continue;
    numbered += 1;
    assert.deepEqual(shownNumbers(read(file)), written, file);
  }
  assert.ok(numbered > chapters.length / 2, `${numbered} chapters`);
});

test('every question of a self-test has its answer in a fold-out', () => {
  const wrong = chapters.filter((file) => !(file in SHOWN))
    .flatMap((file) => selfTest(read(file)).map((what) => `${file}: ${what}`));
  assert.deepEqual(wrong, []);
});

// An answer is Markdown inside <details>. Python-Markdown reads it only if the
// whole fold-out is indented four spaces in a list item, or, outside a list, if
// its tag has markdown="1". Otherwise the reader sees the source.

/** The HTML of every fold-out of a page. */
function foldOuts(html) {
  const found = [];
  const open = [];
  for (const match of html.replace(/<(script|style)\b[\s\S]*?<\/\1>/g, '').matchAll(/<(\/?)details\b[^>]*>/g)) {
    if (!match[1]) open.push(match.index);
    else if (open.length) found.push(match.input.slice(open.pop(), match.index + match[0].length));
  }
  return found;
}

/** The text of a fold-out, with an x for each piece of code and each drawing.
 * No spaces around it: bold that begins with code must still read as bold. */
const prose = (fold) => fold.replace(/<(pre|code|svg)\b[\s\S]*?<\/\1>/g, 'x').replace(/<[^>]*>/g, '');
const RAW = {
  'a backtick pair': /`[^`]+`/,
  'bold': /\*\*[^*\s][^*]*\*\*/,
  'a link': /\[[^\]]*\]\([^)\s]+\)|\[[^\]]+\]\[[^\]]*\]/,
};

test('no fold-out shows raw Markdown', () => {
  let seen = 0;
  const wrong = pages.flatMap((file) => foldOuts(read(file)).flatMap((fold, i) => {
    seen += 1;
    const text = prose(fold);
    const what = Object.keys(RAW).filter((name) => RAW[name].test(text));
    return what.length ? [`${file}: fold-out ${i + 1} shows ${what.join(', ')}`] : [];
  }));
  assert.ok(seen > chapters.length, `${seen} fold-outs`);
  assert.equal(wrong.length, 0, `${wrong.length} of ${seen} fold-outs:\n${wrong.join('\n')}`);
});

test('every fold-out is HTML around its answer, not the source of one', () => {
  const wrong = pages.flatMap((file) => {
    const html = read(file);
    // Indented too far, a fold-out is a code block that shows its own tags.
    const asCode = [...html.matchAll(/<pre\b[\s\S]*?<\/pre>/g)].filter(([block]) => /&lt;summary\b/.test(block))
      .map(() => `${file}: a fold-out is shown as code`);
    // Text straight after the summary was never read as Markdown.
    const bare = foldOuts(html).flatMap((fold, i) => (/<\/summary>(\s|<\/p>)*[^<\s]/.test(fold)
      ? [`${file}: fold-out ${i + 1} has text that is in no element`] : []));
    return [...asCode, ...bare];
  });
  assert.equal(wrong.length, 0, `${wrong.length}:\n${wrong.join('\n')}`);
});
