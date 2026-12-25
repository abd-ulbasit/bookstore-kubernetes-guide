// What a reader meets, in Chrome on the built site: search, the menu, the start
// page and the meanings in the text.
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { after, test } from 'node:test';
import { open } from './browser.mjs';
import { SITE } from './worker.mjs';

const CHAPTER = '02-networking/07-service-data-path/';
const LAPTOP = { width: 1440, height: 900 }, PHONE = { width: 390, height: 844, touch: true };
const site = await open();
after(() => site.close());

const search = (request) => /pagefind|search|\.wasm/.test(request);
const results = (page) => page.locator('.md-search-result__item');
const card = (page) => page.locator('a.meaning + .meaning-card');

// ---- Search ----

test('opening a page loads nothing for search, typing does, and no other site is asked', async () => {
  const { page, requests, refused, sizes, close } = await site.visit(CHAPTER);
  await page.waitForTimeout(1500);
  const early = requests.filter(search);
  const bytes = early.reduce((sum, request) => sum + (sizes[request] || 0), 0);
  assert.ok(bytes < 100_000, `${bytes} bytes before anybody searches: ${early}`);
  assert.ok(!early.some((request) => request.startsWith('pagefind/')), String(early));
  const others = refused.length;
  await page.keyboard.press('/');
  await page.keyboard.type('taint');
  await results(page).first().waitFor();
  assert.ok(requests.some((request) => request.startsWith('pagefind/')));
  assert.deepEqual(refused.slice(others), []);
  await close();
});

test('the first results are there within a second of typing', async (t) => {
  // 10 Mbit/s and 40 ms to the server. The best of four, because the rest is noise of the machine.
  // A shared runner is slower than a reader's machine and never the same twice, so it gets two seconds.
  const limit = process.env.CI ? 2000 : 1000;
  const slow = await open({ line: { delay: 40, rate: 1250 } });
  const times = [];
  try {
    for (let i = 0; i < 4; i += 1) {
      const { page, close } = await slow.visit(CHAPTER);
      await page.keyboard.press('/');
      await page.waitForTimeout(300);
      const start = performance.now();
      await page.keyboard.type('pod');
      await results(page).first().waitFor();
      times.push(Math.round(performance.now() - start));
      await close();
    }
  } finally {
    await slow.close();
  }
  t.diagnostic(`first results after ${times.join(', ')} ms`);
  assert.ok(Math.min(...times) < limit, `${times} ms`);
});

test('keys: f, s and / open search, arrows and Enter open a result, Escape closes it', async () => {
  const { page, errors, close } = await site.visit(CHAPTER);
  const field = page.locator('.md-search__input');
  const focused = () => field.evaluate((input) => input === document.activeElement);
  for (const key of ['f', 's', '/']) {
    await page.keyboard.press(key);
    await page.waitForTimeout(200);
    assert.ok(await focused(), `${key} opens search`);
    await page.keyboard.press('Escape');
    await page.waitForTimeout(200);
    assert.ok(!await focused(), 'Escape closes it');
  }
  await page.keyboard.press('/');
  await page.keyboard.type('pod stuck pending');
  await results(page).first().waitFor();
  await page.waitForTimeout(500);
  await page.keyboard.press('ArrowDown');
  const href = await page.evaluate(() => document.activeElement.href);
  assert.match(href, /\/\d\d-[^/]+\/\d\d-[^/]+\//, 'the arrow moves to a chapter');
  await page.keyboard.press('ArrowUp');
  await page.keyboard.press('Enter');
  await page.waitForURL(/#/);
  assert.match(page.url(), /\/\d\d-[^/]+\/\d\d-[^/]+\/.*#[a-z0-9-]+$/, 'Enter opens the section');
  assert.deepEqual(errors, []);
  await close();
});

test('search on a phone fills the screen and fits it', async () => {
  const { page, close } = await site.visit(CHAPTER, PHONE);
  await page.tap('label.md-header__button[for="__search"]');
  await page.waitForTimeout(400);
  await page.keyboard.type('crashloop');
  await results(page).first().waitFor();
  const box = await page.locator('.md-search__inner').boundingBox();
  assert.deepEqual([box.x, box.width], [0, PHONE.width]);
  assert.ok(await page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth));
  await close();
});

test('without its index, search says so and leads to the table of contents', async () => {
  const { page, close } = await site.visit(CHAPTER);
  await page.context().route('**/pagefind/**', (route) => route.abort());
  await page.keyboard.press('/');
  await page.keyboard.type('taint');
  await results(page).first().waitFor();
  assert.match(await results(page).first().innerText(), /Search did not load/);
  assert.match(await results(page).first().locator('a').first().getAttribute('href'), /\/contents\//);
  await close();
});

// ---- Menu and start page ----

test('seven tabs at most, uncut at 1280 px, with plain names', async () => {
  const { page, close } = await site.visit(CHAPTER, { width: 1280, height: 800 });
  const tabs = await page.locator('.md-tabs__link').evaluateAll((links) => links.map((link) => {
    const { left, right, height } = link.getBoundingClientRect();
    return { name: link.textContent.trim(), left, right, height };
  }));
  assert.ok(tabs.length > 1 && tabs.length <= 7, `${tabs.length} tabs`);
  assert.ok(tabs.at(-1).right <= 1280, `the last tab ends at ${tabs.at(-1).right}`);
  assert.equal(new Set(tabs.map(({ height }) => height)).size, 1, 'on one line');
  for (const { name } of tabs) assert.match(name, /^[A-Z][A-Za-z ]{3,14}$/);
  assert.ok(tabs[0].name.length < 10, tabs[0].name);
  await close();
});

test('the left column shows the group of the page, with the other Parts closed', async () => {
  const { page, close } = await site.visit(CHAPTER);
  const shown = await page.locator('.md-sidebar--primary').evaluate((column) => {
    const open = (node) => {
      for (let nav = node.closest('.md-nav'); nav; nav = nav.parentElement.closest('.md-nav')) {
        if (nav.getAttribute('aria-expanded') === 'false') return false;
      }
      return node.checkVisibility() && node.getBoundingClientRect().height > 0;
    };
    return [...column.querySelectorAll('.md-nav__link')].filter(open).map((link) => link.textContent.trim().replace(/\s+/g, ' '));
  });
  const parts = shown.filter((name) => name.startsWith('Part '));
  assert.deepEqual(parts.map((name) => name.slice(0, 7)), ['Part 00', 'Part 01', 'Part 02', 'Part 03', 'Part 04']);
  const numbered = shown.filter((name) => /^\d\d\.\d\d /.test(name));
  assert.ok(numbered.length >= 8 && numbered.every((name) => name.startsWith('02.')), String(numbered));
  await close();
});

test('the text column is as wide as it was', async () => {
  const { page, close } = await site.visit(CHAPTER, { width: 1500, height: 900 });
  const { width } = await page.locator('.md-content__inner').boundingBox();
  assert.ok(width >= 938, `${width} px`);
  await close();
});

test('the start page is short, and its first screen has the start and all five goals', async (t) => {
  const { page, close } = await site.visit('', LAPTOP);
  const screens = await page.evaluate(() => document.documentElement.scrollHeight / window.innerHeight);
  t.diagnostic(`${screens.toFixed(1)} screens at 1440x900`);
  assert.ok(screens <= 4, `${screens} screens`);
  const goals = page.locator('.goals > ul > li');
  assert.equal(await goals.count(), 5);
  for (const goal of await goals.all()) {
    const text = await goal.innerText();
    assert.match(text, /\d+ chapters, about \d+ hours/);
    assert.doesNotMatch(text, /\d+ to \d+ hours/, 'one figure for each goal, not a range');
  }
  for (const part of [page.locator('.start-here a'), ...await goals.all()]) {
    const { y, height } = await part.boundingBox();
    assert.ok(y + height <= LAPTOP.height, `ends at ${y + height}: ${await part.innerText()}`);
  }
  await close();
});

test('every link of the start page and of the pages it moved text to leads somewhere', async () => {
  const { page, close } = await site.visit('');
  for (const address of ['', 'contents/', 'how-to-use/', 'the-bookstore/', 'about/']) {
    const broken = await page.evaluate(async (from) => {
      const parse = async (url) => {
        const answer = await fetch(url);
        return answer.ok ? new DOMParser().parseFromString(await answer.text(), 'text/html') : null;
      };
      const base = new URL(from, location.origin + '/'), pages = new Map(), out = [];
      const links = (await parse(base)).querySelectorAll('.md-content a[href]');
      for (const link of links) {
        const url = new URL(link.getAttribute('href'), base);
        if (url.origin !== base.origin) continue;
        if (!pages.has(url.pathname)) pages.set(url.pathname, /\/$/.test(url.pathname) ? await parse(url.pathname) : (await fetch(url.pathname)).ok);
        const target = pages.get(url.pathname);
        if (!target || (url.hash && !target.getElementById?.(decodeURIComponent(url.hash.slice(1))))) out.push(link.getAttribute('href'));
      }
      return out;
    }, address);
    assert.deepEqual(broken, [], address || 'start page');
  }
  await close();
});

// ---- Meanings ----

test('marks stand only in running text, on every chapter', async (t) => {
  const { page, close } = await site.visit('');
  const chapters = fs.readdirSync(SITE, { recursive: true }).map(String)
    .filter((file) => /^\d\d-[^/]+\/\d\d-[^/]+\/index\.html$/.test(file)).map((file) => path.dirname(file) + '/');
  const { wrong, counts } = await page.evaluate(async (addresses) => {
    const inside = 'h1,h2,h3,h4,h5,h6,a,code,pre,th,td:first-child,details,summary,figure,svg,.mermaid,.admonition-title';
    const wrong = [], counts = [];
    for (const address of addresses) {
      const text = await (await fetch('/' + address)).text();
      const page = new DOMParser().parseFromString(text, 'text/html');
      const marks = [...page.querySelectorAll('.md-content a.meaning')];
      const perSection = new Map(), names = new Set();
      let section = 0;
      for (const node of page.querySelectorAll('.md-content :is(h1,h2,h3,h4,h5,h6,a.meaning)')) {
        if (!node.matches('a')) section += 1;
        else perSection.set(section, (perSection.get(section) ?? 0) + 1);
      }
      for (const mark of marks) {
        if (mark.parentElement.closest(inside)) wrong.push(`${address}: ${mark.outerHTML}`);
        if (names.has(mark.hash)) wrong.push(`${address}: ${mark.textContent} twice`);
        names.add(mark.hash);
      }
      if (Math.max(0, ...perSection.values()) > 3) wrong.push(`${address}: more than 3 under a heading`);
      counts.push(marks.length);
    }
    return { wrong, counts: counts.sort((a, b) => a - b) };
  }, chapters);
  t.diagnostic(`${counts.reduce((a, b) => a + b)} marks in ${counts.length} chapters, median ${counts[counts.length >> 1]}, most ${counts.at(-1)}`);
  assert.deepEqual(wrong, []);
  await close();
});

test('mouse: a term opens its meaning, which stays while the mouse is on it', async () => {
  const { page, errors, close } = await site.visit(CHAPTER);
  const term = page.locator('a.meaning').nth(1);
  await term.scrollIntoViewIfNeeded();
  await term.hover();
  await card(page).waitFor();
  assert.ok((await card(page).innerText()).includes('Covered in'));
  await card(page).locator('a').first().hover();
  await page.waitForTimeout(600);
  assert.ok(await card(page).isVisible(), 'the mouse can go to the links');
  await page.mouse.move(5, 5);
  await card(page).waitFor({ state: 'detached' });
  assert.deepEqual(errors, []);
  await close();
});

test('keyboard: Tab opens it and goes on into its links, Escape closes it and stays', async () => {
  const { page, close } = await site.visit(CHAPTER);
  const term = page.locator('a.meaning').first();
  await term.evaluate((link) => {
    const links = [...document.querySelectorAll('.md-content a[href]')].filter((a) => a.checkVisibility());
    links[links.indexOf(link) - 1].focus();
  });
  await page.keyboard.press('Tab');
  await card(page).waitFor();
  assert.ok(await term.evaluate((link) => link === document.activeElement));
  await page.keyboard.press('Tab');
  assert.ok(await page.evaluate(() => Boolean(document.activeElement.closest('.meaning-card'))), 'Tab reaches the chapter link');
  await page.keyboard.press('Escape');
  assert.equal(await card(page).count(), 0);
  assert.ok(await term.evaluate((link) => link === document.activeElement), 'the focus is back on the term');
  await page.keyboard.press('Tab');
  assert.ok(await page.evaluate(() => !document.activeElement.closest('.meaning-card')));
  await close();
});

test('a screen reader gets the definition with the term', async () => {
  const { page, close } = await site.visit(CHAPTER);
  const wanted = await page.locator('a.meaning').first()
    .evaluate((link) => document.getElementById(link.getAttribute('aria-describedby')).textContent);
  const session = await page.context().newCDPSession(page);
  const { root } = await session.send('DOM.getDocument');
  const { nodeId } = await session.send('DOM.querySelector', { nodeId: root.nodeId, selector: 'a.meaning' });
  const { nodes: [node] } = await session.send('Accessibility.getPartialAXTree', { nodeId, fetchRelatives: false });
  assert.equal(node.role.value, 'link');
  assert.equal(node.description.value.replace(/\s+/g, ' '), wanted.replace(/\s+/g, ' '));
  await close();
});

test('phone: a tap opens it, it never leaves the screen, a tap elsewhere closes it', async () => {
  const { page, close } = await site.visit(CHAPTER, PHONE);
  const terms = page.locator('a.meaning');
  const url = page.url();
  for (let i = 0; i < await terms.count(); i += 1) {
    const where = ['start', 'center', 'end'][i % 3];
    await terms.nth(i).evaluate((link, block) => {
      link.scrollIntoView({ block });
      if (block === 'start') window.scrollBy(0, -70);          // out from under the header
      if (block === 'end') window.scrollBy(0, 10);
    }, where);
    await page.waitForTimeout(50);
    await terms.nth(i).tap();
    await card(page).waitFor();
    const { x, y, width, height } = await card(page).boundingBox();
    const at = `${await terms.nth(i).textContent()} (${where}): ${[x, y, width, height]}`;
    assert.ok(x >= 0 && x + width <= PHONE.width && y >= 0 && y + height <= PHONE.height && height > 60, at);
    await page.touchscreen.tap(2, 400);
    assert.equal(await card(page).count(), 0);
  }
  assert.equal(page.url(), url, 'a tap does not leave the page');
  await close();
});

test('without JavaScript a term is a link to its row in the glossary', async () => {
  const { page, close } = await site.visit(CHAPTER, { scripts: false });
  const term = page.locator('a.meaning').first();
  const row = new URL(await term.getAttribute('href'), page.url()).hash.slice(1);
  await term.click();
  await page.waitForURL(/appendix\/B-glossary\//);
  const box = await page.locator(`[id="${row}"]`).boundingBox();
  assert.ok(box.y > 0 && box.y < 900, `the row is at ${box.y}`);
  assert.ok(!await page.locator('#meanings').isVisible());
  await close();
});

// ---- Drawings ----

test('without JavaScript a drawing and its text version are there to read', async () => {
  const { page, close } = await site.visit(CHAPTER, { scripts: false });
  const figure = page.locator('figure.dg').first();
  assert.ok(await figure.locator('.dg-view svg').first().isVisible());
  await figure.locator('.dg-text summary').click();
  assert.ok(await figure.locator('.dg-text li').first().isVisible());
  assert.equal(await page.locator('.dg-button').count(), 0);
  assert.equal(await page.locator('figure.dg a.meaning').count(), 0);
  await close();
});

test('an enlarged tall drawing is not made bigger than the window holds, and can be seen whole', async () => {
  const { page, errors, close } = await site.visit('appendix/F-concept-map/', { width: 1440, height: 900 });
  const figure = page.locator('figure.dg').first();
  await figure.locator('.dg-button', { hasText: 'Enlarge' }).click();
  const dialog = page.locator('dialog.dg-dialog');
  const size = () => dialog.locator('.dg-view').evaluate((view) => {
    const svg = view.querySelector('svg');
    return {
      drawn: parseFloat(getComputedStyle(view.closest('dialog')).getPropertyValue('--dg-max')),
      width: svg.getBoundingClientRect().width, height: svg.getBoundingClientRect().height,
      room: view.clientHeight,
    };
  });
  const read = await size();
  assert.ok(read.height > read.room, 'the overview of the concept map is taller than the window');
  assert.ok(Math.abs(read.width - read.drawn) < 1, `${read.width} px, drawn at ${read.drawn}`);
  const whole = dialog.getByRole('button', { name: 'Whole drawing' });
  await whole.click();
  assert.equal(await whole.getAttribute('aria-pressed'), 'true');
  const all = await size();
  assert.ok(all.height <= all.room + 1 && all.height < read.height, `${all.height} px in ${all.room}`);
  await dialog.getByRole('button', { name: 'Close' }).click();
  assert.equal(await figure.locator('.dg-button', { hasText: 'Whole drawing' }).count(), 0);
  assert.deepEqual(errors, []);
  await close();
});

test('a page that is not there links the start page and the table of contents', async () => {
  const { page, close } = await site.visit('404.html');
  const links = await page.locator('article a').evaluateAll((all) => all.map((a) => a.getAttribute('href')));
  assert.deepEqual(links, ['/', '/contents/']);
  await close();
});

test('every map of the concept map fits the text column at 1440 px', async (t) => {
  const { page, close } = await site.visit('appendix/F-concept-map/', LAPTOP);
  const maps = await page.locator('figure.dg .dg-view').evaluateAll((views) => views.map((view) => {
    const svg = view.querySelector('svg');
    return { over: view.scrollWidth - view.clientWidth, shown: svg.getBoundingClientRect().width / svg.viewBox.baseVal.width };
  }));
  t.diagnostic(`${maps.length} maps, the smallest shown at ${Math.min(...maps.map((map) => map.shown)).toFixed(2)} of its size`);
  assert.ok(maps.length > 10, `${maps.length} maps`);
  for (const [i, { over, shown }] of maps.entries()) assert.ok(over <= 1 && shown >= 0.95, `map ${i + 1}: ${over} px over, shown at ${shown}`);
  await close();
});

// ---- Colours ----

for (const dark of [false, true]) {
  test(`text has a contrast of at least 4.5 in ${dark ? 'dark' : 'light'}`, async () => {
    const contrast = (selector) => (page) => page.locator(selector).first().evaluate((node) => {
      const rgb = (text) => text.match(/[\d.]+/g).map(Number);
      const light = ([r, g, b]) => [r, g, b].map((v) => v / 255)
        .map((v) => (v <= 0.04045 ? v / 12.92 : ((v + 0.055) / 1.055) ** 2.4))
        .reduce((sum, v, i) => sum + v * [0.2126, 0.7152, 0.0722][i], 0);
      let back = node;
      while (back && (rgb(getComputedStyle(back).backgroundColor)[3] ?? 1) === 0) back = back.parentElement;
      const [a, b] = [getComputedStyle(node).color, getComputedStyle(back ?? document.body).backgroundColor].map(rgb).map(light);
      return (Math.max(a, b) + 0.05) / (Math.min(a, b) + 0.05);
    });
    const check = async (page, selectors) => {
      for (const selector of selectors) {
        const ratio = await contrast(selector)(page);
        assert.ok(ratio >= 4.5, `${selector}: ${ratio.toFixed(2)}`);
      }
    };
    const start = await site.visit('', { ...LAPTOP, dark });
    await check(start.page, ['.start-here a', '.goals p:first-child a', '.goals p:nth-child(2)', '.goals p:last-child', '.md-tabs__link']);
    await start.close();
    const { page, close } = await site.visit(CHAPTER, { ...LAPTOP, dark });
    await page.locator('a.meaning').nth(1).hover();
    await card(page).waitFor();
    await check(page, ['a.meaning', '.meaning-card .meaning-term', '.meaning-card p:nth-child(2)', '.meaning-card a', '.meaning-more']);
    await page.keyboard.press('Escape');
    await page.keyboard.press('/');
    await page.keyboard.type('crashlopbackoff');
    await results(page).first().waitFor();
    await check(page, ['.md-search-result__part', '.md-search-result__spelled', '.md-search-result__article h1', '.md-search-result__article', '.md-search-result mark']);
    await close();
  });
}

// ---- Fonts ----

// A diagram is drawn with text widths measured for Roboto, so a wider font
// puts a long label over the edge of its card. Every other host is refused
// here, as for a reader whose browser blocks Google Fonts.
const PLATFORM = '11-advanced-production-patterns/15-platform-api-compositions-and-kro/';

test('with every other host blocked, the fonts load and a long label stays inside its card', async () => {
  for (const view of [LAPTOP, PHONE]) {
    const { page, requests, refused, errors, close } = await site.visit(PLATFORM, view);
    await page.evaluate(() => document.fonts.ready);
    const loaded = await page.evaluate(() => [...document.fonts].filter((font) => font.status === 'loaded')
      .map((font) => `${font.family.replaceAll('"', '')} ${font.weight}`));
    for (const font of ['Roboto 400', 'Roboto 700', 'Roboto Mono 400']) assert.ok(loaded.includes(font), `${font}: ${loaded}`);
    // The room between the end of each line of text and the edge of its card.
    const lines = await page.$$eval('.dg g.n', (boxes) => boxes.flatMap((box) => {
      const card = box.querySelector('rect.c')?.getBoundingClientRect();
      return card ? [...box.querySelectorAll('text')].map((text) => {
        const line = text.getBoundingClientRect();
        return { text: text.textContent, room: Math.min(card.right - line.right, line.left - card.left) };
      }) : [];
    }));
    assert.ok(lines.length > 20, `${lines.length} lines of text in cards`);
    assert.deepEqual(lines.filter((line) => line.room < 0), []);
    // The preload and the stylesheet name the same file, so it comes once.
    const fonts = requests.filter((request) => request.endsWith('.woff2'));
    assert.equal(new Set(fonts).size, fonts.length, String(fonts));
    assert.deepEqual(refused.filter((url) => /fonts\.(googleapis|gstatic)\.com/.test(url)), []);
    assert.deepEqual(errors, []);
    await close();
  }
});
