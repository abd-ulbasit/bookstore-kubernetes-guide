// The built site, read as files: addresses, links and what a page carries.
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { test } from 'node:test';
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
