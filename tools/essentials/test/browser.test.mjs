// The short view as a reader meets it, in Chrome on the built site.
import assert from 'node:assert/strict';
import { after, test } from 'node:test';
import { open } from '../../reader/test/browser.mjs';
import { chapterWith, read, withSwitch } from './pages.mjs';

const FOLD = /class="es-fold"/, LONG = /class="highlight[^"]* es-long"/, LINK = /<a [^>]*class="es-to/;
const CHAPTER = chapterWith(FOLD, LONG, LINK);
const LAPTOP = { width: 1440, height: 900 }, PHONE = { width: 390, height: 844, touch: true };
const site = await open();
after(() => site.close());

const essentials = (page) => page.locator('.es-switch [data-es-view="essentials"]');
const full = (page) => page.locator('.es-switch [data-es-view="full"]');
const stored = (page) => page.evaluate(() => localStorage.getItem('guide-view'));
const visible = (page, selector) => page.locator(selector).evaluateAll((all) => all.filter((node) => node.checkVisibility()).length);
const sections = (page) => page.locator('.es-body').evaluateAll((all) => all.map((body) => body.getAttribute('hidden')));
const isOpen = (page, id) => page.locator(`.es-body[data-es="${id}"]`).evaluate((body) => !body.hidden);
const inView = async (page, selector) => {
  const box = await page.locator(selector).first().boundingBox();
  return box && box.y >= 0 && box.y < 900;
};
const settle = (page) => page.waitForTimeout(250);

/** A chapter with the short view chosen, as for a reader who chose it before. */
async function short(address = CHAPTER, options = LAPTOP) {
  const visit = await site.visit(CHAPTER, options);
  await essentials(visit.page).click();
  if (address !== CHAPTER) await visit.page.goto(site.base + address);
  await visit.page.locator('html.es-short.es-ready').waitFor();
  return visit;
}

test('by default the chapter is whole, with the switch under its title', async () => {
  const { page, errors, close } = await site.visit(CHAPTER);
  assert.equal(await page.locator('h1 + script + .es-switch').count(), 1);
  assert.equal(await full(page).getAttribute('aria-pressed'), 'true');
  assert.equal(await essentials(page).getAttribute('aria-pressed'), 'false');
  assert.ok((await sections(page)).every((hidden) => hidden === null));
  assert.equal(await visible(page, '.es-only, .es-mark, .es-more, .es-toggle, a.es-meaning.meaning'), 0);
  assert.equal(await stored(page), null);
  assert.deepEqual(errors, []);
  await close();
});

test('the choice closes the sections, is kept for every chapter and can be taken back', async () => {
  const { page, errors, close } = await site.visit(CHAPTER);
  await essentials(page).click();
  assert.equal(await stored(page), 'essentials');
  assert.equal(await essentials(page).getAttribute('aria-pressed'), 'true');
  const closed = await sections(page);
  assert.ok(closed.length && closed.every((hidden) => hidden === 'until-found'));
  const line = await page.locator('.es-line').innerText();
  assert.match(line, new RegExp(`^${closed.length} sections? (are|is) closed`));
  for (const toggle of await page.locator('.es-toggle').all()) {
    assert.equal(await toggle.getAttribute('aria-expanded'), 'false');
    assert.equal(await page.locator(`[id="${await toggle.getAttribute('aria-controls')}"].es-body`).count(), 1);
  }
  const other = chapterWith(FOLD, /id="test-your-understanding"/);
  await page.goto(site.base + other);
  assert.equal(await essentials(page).getAttribute('aria-pressed'), 'true');
  assert.ok((await sections(page)).every((hidden) => hidden === 'until-found'));
  await full(page).click();
  assert.equal(await stored(page), 'full');
  assert.ok((await sections(page)).every((hidden) => hidden === null));
  assert.equal(await page.locator('.es-toggle').count(), 0);
  assert.equal(await visible(page, '.es-only, .es-mark, .es-more, a.es-meaning.meaning'), 0);
  assert.equal(await page.evaluate(() => Object.keys(localStorage).filter((key) => !key.includes('.')).join()), 'guide-view',
    'nothing but the choice is kept');
  assert.deepEqual(errors, []);
  await close();
});

test('the choice holds before essentials.js has run, so nothing jumps', async () => {
  const { page, close } = await short();
  let release;
  await page.route('**/javascripts/essentials.js', async (route) => {
    await new Promise((resolve) => { release = resolve; });
    await route.continue();
  });
  await page.reload({ waitUntil: 'commit' });
  await page.locator('.md-footer').waitFor({ state: 'attached' });
  assert.equal(await page.locator('html.es-ready').count(), 0, 'the script has not run');
  assert.equal(await visible(page, '.es-body'), 0);
  assert.ok(await page.locator('.es-switch').isVisible());
  const top = () => page.locator('.md-content__inner h2').nth(2).evaluate((node) => node.getBoundingClientRect().top);
  const before = await top();
  release();
  await page.locator('html.es-ready').waitFor();
  await settle(page);
  assert.ok(Math.abs(await top() - before) < 2, `a heading moved from ${before} to ${await top()}`);
  await close();
});

test('if essentials.js does not load, the chapter is whole', async () => {
  const { page, close } = await short();
  await page.route('**/javascripts/essentials.js', (route) => route.abort());
  await page.reload();
  assert.ok(await visible(page, '.es-body') > 0);
  assert.equal(await page.locator('.es-switch').isVisible(), false);
  await close();
});

test('a title opens and closes its section, with the mouse and with the keyboard', async () => {
  const { page, errors, close } = await short();
  const head = page.locator('.es-fold').first();
  const id = await head.getAttribute('id');
  const toggle = head.locator('button.es-toggle');
  await toggle.click();
  assert.equal(await toggle.getAttribute('aria-expanded'), 'true');
  assert.ok(await isOpen(page, id));
  await head.click({ position: { x: 3, y: 3 } });
  assert.equal(await isOpen(page, id), false);
  await toggle.focus();
  await page.keyboard.press('Enter');
  assert.ok(await isOpen(page, id));
  await page.keyboard.press('Space');
  assert.equal(await isOpen(page, id), false);
  // Text selected elsewhere on the page does not stop the button.
  await page.locator('h1').first().selectText();
  await toggle.focus();
  await page.keyboard.press('Enter');
  assert.ok(await isOpen(page, id));
  await page.keyboard.press('Enter');
  assert.match(await page.locator('.es-line').innerText(), /closed/);
  assert.deepEqual(errors, []);
  await close();
});

test('an address, a link and the table of contents open what they point at', async () => {
  const { page, errors, close } = await short();
  const inner = await page.locator('.es-body :is(h2,h3,h4)[id]').count();
  const id = await page.locator('.es-fold').last().getAttribute('id');

  // The menu's list of this page shows which are closed.
  const entry = page.locator(`.md-sidebar--primary .md-nav--secondary a[href="#${id}"]`);
  assert.match(await entry.getAttribute('class'), /es-quiet/);
  await entry.click();
  await settle(page);
  assert.ok(await isOpen(page, id));
  assert.doesNotMatch(await entry.getAttribute('class'), /es-quiet/);
  assert.ok(await inView(page, `[id="${id}"]`));

  // Closed again, the same link opens it again, though the address is the same.
  await page.locator(`[id="${id}"] .es-toggle`).click();
  await entry.click();
  await settle(page);
  assert.ok(await isOpen(page, id));

  // An address with a hash, on arrival.
  await page.goto(`${site.base}${CHAPTER}?again#${id}`);
  await page.locator('html.es-ready').waitFor();
  await settle(page);
  assert.ok(await isOpen(page, id));
  assert.ok(await inView(page, `[id="${id}"]`));

  if (inner) {
    const deep = await page.locator('.es-body :is(h2,h3,h4)[id]').first()
      .evaluate((node) => ({ id: node.id, section: node.closest('.es-body').dataset.es }));
    await page.goto(`${site.base}${CHAPTER}?deep#${deep.id}`);
    await settle(page);
    assert.ok(await isOpen(page, deep.section));
    assert.ok(await inView(page, `[id="${deep.id}"]`));
  }
  assert.deepEqual(errors, []);
  await close();
});

test('the browser finds text in a closed section and opens it', async () => {
  const { page, close } = await short();
  // A text fragment is found the way find-in-page finds: a sentence that stands once on the page.
  const found = await page.evaluate(() => {
    const whole = document.body.textContent.replace(/\s+/g, ' ');
    for (const node of document.querySelectorAll('.es-body > p')) {
      const words = node.childNodes[0].nodeType === 3 ? node.childNodes[0].textContent.trim().split(/\s+/) : [];
      const phrase = words.slice(0, 5).join(' ');
      if (words.length > 6 && whole.split(phrase).length === 2) return { phrase, id: node.parentElement.dataset.es };
    }
    return null;
  });
  assert.ok(found, 'a closed paragraph to look for');
  assert.equal(await isOpen(page, found.id), false);
  const text = encodeURIComponent(found.phrase).replace(/-/g, '%2D');
  await page.goto(`${site.base}${CHAPTER}?find#:~:text=${text}`);
  await page.locator(`.es-body[data-es="${found.id}"]:not([hidden])`).waitFor({ state: 'attached' });
  assert.equal(await page.locator(`[id="${found.id}"] .es-toggle`).getAttribute('aria-expanded'), 'true');
  await close();
});

test('a search result in a closed section opens it', async () => {
  const address = chapterWith(FOLD, /id="further-reading" class="es-fold"/);
  const { page, close } = await short(address);
  const title = await page.locator('h1').first().evaluate((h) => h.firstChild.textContent);
  await page.keyboard.press('/');
  await page.keyboard.type(`further reading ${title.replace(/^[\d.:]+\s*/, '')}`);
  const link = page.locator(`.md-search-result__link[href*="${address}"][href*="#further-reading"]`).first();
  await link.waitFor({ state: 'attached' });
  await link.evaluate((a) => { const more = a.closest('details'); if (more) more.open = true; });
  await link.click();
  await page.locator('.es-body[data-es="further-reading"]:not([hidden])').waitFor({ state: 'attached' });
  await close();
});

test('a link into a closed section says so, and opens it', async () => {
  const { page, close } = await short();
  const link = page.locator('a.es-to').filter({ visible: true }).first();
  const id = decodeURIComponent((await link.getAttribute('href')).split('#')[1]);
  const mark = link.locator('.es-mark');
  assert.ok(await mark.isVisible());
  assert.match(await link.textContent(), /\(closed here\)/);
  await link.click();
  await settle(page);
  assert.equal(await mark.isVisible(), false);
  assert.ok(await inView(page, `[id="${id}"]`));
  await close();
});

test('a long block shows its first lines, the rest on a click, and copies whole', async () => {
  const { page, errors, close } = await short();
  await page.context().grantPermissions(['clipboard-read', 'clipboard-write']);
  const block = page.locator('.es-long').filter({ visible: true }).first();
  const code = block.locator('pre > code');
  const size = () => code.evaluate((node) => ({
    shown: node.clientHeight, whole: node.scrollHeight, line: parseFloat(getComputedStyle(node).lineHeight),
    lines: node.textContent.replace(/\n$/, '').split('\n').length,
    limit: Number(node.closest('.es-long').style.getPropertyValue('--es-lines')),
  }));
  const before = await size();
  assert.ok(before.shown < before.whole, `${before.shown} of ${before.whole}`);
  assert.ok(Math.abs(before.shown - before.limit * before.line) < before.line, `${before.shown} px for ${before.limit} lines`);
  assert.ok(before.lines > before.limit + 4);
  const more = block.locator('.es-more');
  assert.equal(await more.innerText(), `Show all ${before.lines} lines`);
  await block.hover();
  await block.locator('.md-code__button[data-clipboard-target]').first().click();
  const copied = await page.evaluate(() => navigator.clipboard.readText());
  assert.equal(copied.split('\n').length, before.lines, 'the copy button copies the whole block');
  await more.click();
  const all = await size();
  assert.ok(all.shown >= all.whole - 1, `${all.shown} of ${all.whole}`);
  assert.equal(await more.isVisible(), false);
  assert.deepEqual(errors, []);
  await close();
});

test('the self-test line and the notes stand only in the short view', async () => {
  const address = chapterWith(/class="es-selftest/);
  const { page, close } = await site.visit(address);
  assert.equal(await visible(page, '.es-selftest'), 0);
  await essentials(page).click();
  const line = page.locator('.es-selftest');
  assert.match(await line.innerText(), /^Closed here: questions? .+ needs? /);
  assert.ok(await line.evaluate((p) => p.previousElementSibling.matches('#test-your-understanding')));
  const link = line.locator('a').first();
  const id = decodeURIComponent((await link.getAttribute('href')).slice(1));
  await link.click();
  await settle(page);
  assert.ok(await inView(page, `[id="${id}"]`));
  const noted = chapterWith(/class="es-note /);
  await page.goto(site.base + noted);
  await page.locator('html.es-ready').waitFor();
  assert.ok(await visible(page, '.es-note') > 0, 'a note is read with its section closed');
  await full(page).click();
  assert.equal(await visible(page, '.es-note'), 0);
  await close();
});

// No self-test of the guide has a list that answers split, so the page gets the
// mark of one here, to try what the script does with it.
test('a self-test keeps its question numbers, only in the short view', async () => {
  const { page, close } = await site.visit(chapterWith(/id="test-your-understanding"[\s\S]*?<ol>/));
  const list = page.locator('#test-your-understanding ~ ol').first();
  await list.evaluate((node) => { node.dataset.esFrom = '5'; });
  assert.equal(await list.getAttribute('start'), null);
  await essentials(page).click();
  assert.equal(await list.getAttribute('start'), '5');
  await full(page).click();
  assert.equal(await list.getAttribute('start'), null);
  await close();
});

test('a term marked in a closed section is marked again further on, only here', async () => {
  const address = chapterWith(/class="es-meaning"/);
  const { page, close } = await site.visit(address);
  const extra = page.locator('a.es-meaning').filter({ visible: true }).first();
  const marks = await page.locator('a.meaning').count();
  assert.equal(await extra.getAttribute('href'), null);
  await essentials(page).click();
  assert.ok(await page.locator('a.meaning').count() > marks);
  await extra.scrollIntoViewIfNeeded();
  await extra.hover();
  await page.locator('a.meaning + .meaning-card').waitFor();
  await page.keyboard.press('Escape');
  await full(page).click();
  assert.equal(await page.locator('a.meaning').count(), marks);
  await close();
});

test('on paper the short view names what it left out, and the full one leaves nothing out', async () => {
  const { page, close } = await short();
  const after = () => page.locator('.es-fold').first().evaluate((head) => getComputedStyle(head, '::after').content);
  await page.emulateMedia({ media: 'print' });
  assert.match(await after(), /\(in the full chapter\)/);
  assert.equal(await visible(page, '.es-body'), 0);
  assert.equal(await visible(page, '.es-switch, .es-line, .es-more, .es-mark'), 0);
  const clipped = () => page.locator('pre > code').evaluateAll((all) => all.filter(
    (code) => code.checkVisibility() && code.scrollHeight > code.clientHeight + 2).length);
  assert.equal(await clipped(), 0);
  await page.emulateMedia({ media: 'screen' });
  await full(page).click();
  await page.emulateMedia({ media: 'print' });
  assert.equal(await visible(page, '.es-body'), await page.locator('.es-body').count());
  assert.equal(await after(), 'none');
  assert.equal(await clipped(), 0);
  await close();
});

test('without JavaScript the chapter is as it always was', async () => {
  const { page, close } = await site.visit(CHAPTER, { scripts: false });
  assert.equal(await visible(page, '.es-switch, .es-only, .es-mark, .es-more'), 0);
  assert.equal(await visible(page, '.es-body'), await page.locator('.es-body').count());
  await close();
});

test('a phone holds both views without scrolling sideways', async () => {
  const { page, close } = await site.visit(CHAPTER, PHONE);
  const fits = () => page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth);
  const [a, b] = [await full(page).boundingBox(), await essentials(page).boundingBox()];
  assert.equal(a.y, b.y, 'the two buttons stand side by side');
  assert.ok(b.x + b.width <= PHONE.width);
  assert.ok(await fits());
  await essentials(page).tap();
  assert.ok(await fits());
  // The longest closed titles of some chapters, where a permalink could stick out.
  for (const file of withSwitch.slice(0, 12)) {
    await page.goto(site.base + file.replace(/index\.html$/, ''));
    await page.locator('html.es-ready').waitFor({ state: 'attached' });
    const over = await page.locator('.es-fold .headerlink').evaluateAll((all) => all.filter(
      (link) => link.getBoundingClientRect().left + link.scrollWidth > window.innerWidth).map((link) => link.hash));
    assert.deepEqual(over, [], file);
  }
  // A marked link in a table that scrolls sideways must not widen the page.
  const tabled = withSwitch.filter((file) => /<td>(?:(?!<\/td>).)*class="es-to/s.test(read(file))).slice(0, 8);
  assert.ok(tabled.length, 'a marked link in a table');
  for (const file of tabled) {
    await page.goto(site.base + file.replace(/index\.html$/, ''));
    await page.locator('html.es-ready').waitFor({ state: 'attached' });
    assert.ok(await fits(), file);
  }
  await page.goto(site.base + CHAPTER);
  await page.locator('.es-toggle').first().tap();
  assert.ok(await fits());
  await close();
});

for (const dark of [false, true]) {
  test(`the added text has a contrast of at least 4.5 in ${dark ? 'dark' : 'light'}`, async () => {
    const contrast = (locator, pseudo) => locator.evaluate((node, part) => {
      const rgb = (text) => text.match(/[\d.]+/g).map(Number);
      const light = ([r, g, b]) => [r, g, b].map((v) => v / 255)
        .map((v) => (v <= 0.04045 ? v / 12.92 : ((v + 0.055) / 1.055) ** 2.4))
        .reduce((sum, v, i) => sum + v * [0.2126, 0.7152, 0.0722][i], 0);
      let back = node;
      while (back && (rgb(getComputedStyle(back).backgroundColor)[3] ?? 1) === 0) back = back.parentElement;
      const [a, b] = [getComputedStyle(node, part).color, getComputedStyle(back ?? document.body).backgroundColor]
        .map(rgb).map(light);
      return (Math.max(a, b) + 0.05) / (Math.min(a, b) + 0.05);
    }, pseudo);
    const { page, close } = await short(CHAPTER, { ...LAPTOP, dark });
    for (const selector of ['.es-switch [data-es-view="essentials"] .es-time', '.es-switch [data-es-view="full"] .es-time',
      '.es-switch [data-es-view="essentials"] .es-name', '.es-line', '.es-fold', '.es-more',
      '.md-sidebar--primary a.es-quiet']) {
      const ratio = await contrast(page.locator(selector).filter({ visible: true }).first());
      assert.ok(ratio >= 4.5, `${selector}: ${ratio.toFixed(2)}`);
    }
    const word = await contrast(page.locator('.es-fold').first(), '::after');
    assert.ok(word >= 4.5, `the word after a closed title: ${word.toFixed(2)}`);
    await close();
  });
}
