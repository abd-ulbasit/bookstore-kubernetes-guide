// The built site, read as files: addresses, links and what a page carries.
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { test } from 'node:test';
import zlib from 'node:zlib';
import { ROOT, SITE } from './worker.mjs';

const read = (file) => fs.readFileSync(path.join(SITE, file), 'utf8');
const walk = (folder, keep) => fs.readdirSync(folder, { recursive: true }).map(String).filter(keep);
const chapters = walk(SITE, (file) => /^\d\d-[^/]+\/\d\d-[^/]+\/index\.html$/.test(file));

test('every Markdown file has the address of its path, whatever the menu says', () => {
  const sources = walk(path.join(ROOT, 'full-guide'), (file) => file.endsWith('.md') && !file.includes('node_modules'));
  assert.ok(sources.length > 200);
  const lost = sources.filter((source) => {
    const address = source.replace(/(^|\/)README\.md$/, '$1').replace(/\.md$/, '/');
    return !fs.existsSync(path.join(SITE, address, 'index.html'));
  });
  assert.deepEqual(lost, []);
});

test('no page brings the search index along', () => {
  const index = fs.statSync(path.join(SITE, 'search/search_index.json')).size;
  assert.ok(index < 10_000, `search_index.json has ${index} bytes: a page is back in Material's own index`);
  const config = JSON.parse(read(chapters[0]).match(/<script id="__config"[^>]*>(.*?)<\/script>/s)[1]);
  assert.match(config.search, /javascripts\/search-worker\.js\?[0-9a-f]{10}$/);
  assert.ok(fs.existsSync(path.join(SITE, 'pagefind/pagefind.js')), 'no search index: run `make site-search` and build again');
});

test('every meaning leads to its row in the glossary and to a chapter that exists', () => {
  const ids = new Map();
  const has = (page, id) => {
    if (!ids.has(page)) {
      const file = path.join(SITE, page, 'index.html');
      ids.set(page, fs.existsSync(file) ? new Set([...fs.readFileSync(file, 'utf8').matchAll(/\bid="([^"]+)"/g)].map((m) => m[1])) : null);
    }
    return ids.get(page) && (!id || ids.get(page).has(id));
  };
  const broken = [];
  let marks = 0;
  for (const file of chapters) {
    const page = path.dirname(file), html = read(file);
    const links = [...html.matchAll(/<a class="meaning" href="([^"]+)" aria-describedby="([^"]+)"/g)];
    const [, cards = ''] = html.split('<div id="meanings" hidden>');
    const body = cards.split('\n</div>')[0];
    const used = links.map((link) => link[2]).sort();
    marks += used.length;
    assert.deepEqual([...body.matchAll(/<p id="([^"]+)"/g)].map((m) => m[1]).sort(), used, `${page}: one definition for each mark`);
    for (const [, href] of [...links, ...body.matchAll(/<a href="([^"]+)"/g)]) {
      if (href.includes('://')) continue;
      const [to, id] = href.split('#');
      if (!has(path.join(page, to), id && decodeURIComponent(id))) broken.push(`${page}: ${href}`);
    }
  }
  assert.ok(marks > 1000, `only ${marks} marks in ${chapters.length} chapters`);
  assert.deepEqual(broken, []);
});

test('the words of a drawing and of its text version are not in the search index', (t) => {
  const plain = (html) => html.replace(/<[^>]*>/g, ' ').replace(/&lt;/g, '<').replace(/&gt;/g, '>')
    .replace(/&quot;/g, '"').replace(/&#x27;|&#39;/g, "'").replace(/&amp;/g, '&').replace(/\s+/g, ' ').trim();
  const indexed = new Map();                       // page address -> the text of its records
  const fragments = path.join(SITE, 'pagefind/fragment');
  for (const file of fs.readdirSync(fragments)) {
    const unpacked = zlib.gunzipSync(fs.readFileSync(path.join(fragments, file))).toString();
    // A fragment holds several records, each under its id.
    for (const record of Object.values(JSON.parse(unpacked.slice(unpacked.indexOf('{'))))) {
      const page = record.url.replace(/^\//, '').replace(/#.*/, '');
      indexed.set(page, `${indexed.get(page) ?? ''} ${record.content.replace(/\s+/g, ' ')}`);
    }
  }
  const drawing = /<figure class="dg[\s\S]*?<\/figure>/g;
  const found = [];
  let lines = 0, control = 0;
  for (const file of walk(SITE, (name) => name.endsWith('index.html'))) {
    const html = read(file), figures = html.match(drawing);
    if (!figures) continue;
    const page = file.replace(/index\.html$/, ''), records = indexed.get(page) ?? '';
    const rest = plain(html.replace(drawing, ' '));
    // The control: the text of the page itself is found in its records, so the search below can find things.
    control += [...html.replace(drawing, ' ').matchAll(/<p>([^<]{40,})<\/p>/g)].filter((m) => records.includes(plain(m[1]))).length;
    for (const figure of figures) {
      for (const [, item] of figure.matchAll(/<li>([\s\S]*?)<\/li>/g)) {
        const line = plain(item);
        if (line.length < 30 || rest.includes(line)) continue;           // the page says it in its text too
        lines += 1;
        if (records.includes(line)) found.push(`${page}: ${line}`);
      }
    }
  }
  t.diagnostic(`${lines} lines of text versions, none in the index; ${control} paragraphs of those pages found in it`);
  assert.ok(lines > 500 && control > 500, `${lines} lines, ${control} paragraphs`);
  assert.deepEqual(found, []);
});

// The two fonts come from the site itself (tools/diagrams/hook.py, ADR 0012).
const GOOGLE_FONTS = /fonts\.(googleapis|gstatic)\.com/;

test('no page and no stylesheet of the site asks Google for a font', () => {
  // What a browser fetches by itself: the address in a tag or in a stylesheet.
  // A chapter may name the hosts in its text.
  const asked = /<(?:link|script|img|iframe|source)\b[^>]*>|url\([^)]*\)|@import[^;]*;/gi;
  const files = walk(SITE, (file) => /\.(html|css)$/.test(file));
  assert.ok(files.length > 200);
  const bad = files.filter((file) => (read(file).match(asked) ?? []).some((part) => GOOGLE_FONTS.test(part)));
  assert.deepEqual(bad, []);
});

test('every page loads the fonts of the site, and every file they name is there', () => {
  const css = read('assets/fonts/fonts.css');
  const files = [...css.matchAll(/url\(([^)]+)\)/g)].map((match) => match[1]);
  assert.ok(files.length > 70, `${files.length} font files`);
  for (const file of files) assert.ok(fs.existsSync(path.join(SITE, 'assets/fonts', file)), file);
  assert.equal(css.match(/font-display:fallback/g).length, files.length);
  for (const name of ['roboto', 'roboto-mono']) {
    assert.match(read(`assets/fonts/LICENSE-${name}.txt`), /SIL OPEN FONT LICENSE Version 1\.1/);
  }
  for (const page of walk(SITE, (file) => file.endsWith('index.html'))) {
    const html = read(page);
    // A redirect page has no styles.
    if (!html.includes('rel="stylesheet"')) continue;
    assert.match(html, /<link rel="stylesheet" href="[^"]*assets\/fonts\/fonts\.css">/, page);
    const preloads = [...html.matchAll(/<link rel="preload" href="([^"]+)" as="font"[^>]*crossorigin>/g)];
    assert.equal(preloads.length, 2, page);
    for (const [, href] of preloads) assert.ok(fs.existsSync(path.join(SITE, path.dirname(page), href)), `${page}: ${href}`);
  }
});
