// The built site in Chrome: a small file server and a page. SITE names the site
// (default: site/). Chrome is the one installed on the machine; nothing is
// downloaded, and a request to any other host is refused. Text is sent
// compressed, as GitHub Pages does.
import fs from 'node:fs';
import http from 'node:http';
import path from 'node:path';
import zlib from 'node:zlib';
import { chromium } from 'playwright-core';
import { SITE } from './worker.mjs';

const TYPES = {
  '.html': 'text/html; charset=utf-8', '.js': 'text/javascript', '.css': 'text/css', '.svg': 'image/svg+xml',
  '.json': 'application/json', '.txt': 'text/plain; charset=utf-8', '.png': 'image/png', '.woff2': 'font/woff2',
};

/** `line` slows the server down to a connection: { delay: ms, rate: bytes per ms }. */
export async function open({ site = SITE, line } = {}) {
  if (!fs.existsSync(path.join(site, 'index.html'))) throw new Error(`no site in ${site}. Run \`make build\` first.`);
  let free = 0;                            // when the slow connection is free again
  const server = http.createServer((request, response) => {
    let file = path.join(site, decodeURIComponent(new URL(request.url, 'http://x').pathname));
    if (file.endsWith('/')) file += 'index.html';
    fs.readFile(file, (error, body) => {
      const type = TYPES[path.extname(file)] ?? 'application/octet-stream';
      const text = !error && /text|json|svg/.test(type);
      const sent = error ? 'not found' : text ? zlib.gzipSync(body) : body;
      response.writeHead(error ? 404 : 200, {
        'content-type': type, 'content-length': sent.length, ...(text && { 'content-encoding': 'gzip' }),
      });
      if (!line) return response.end(sent);
      free = Math.max(free, performance.now()) + sent.length / line.rate;
      setTimeout(() => response.end(sent), free + line.delay - performance.now());
    });
  });
  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
  const base = `http://127.0.0.1:${server.address().port}/`;
  const chrome = await chromium.launch({ channel: 'chrome' });

  /** A fresh page. `requests` fills with the paths it asks for, `refused` with other sites. */
  async function visit(address, { width = 1440, height = 900, dark = false, touch = false, scripts = true } = {}) {
    const context = await chrome.newContext({
      viewport: { width, height }, colorScheme: dark ? 'dark' : 'light', hasTouch: touch, javaScriptEnabled: scripts,
      reducedMotion: 'reduce',
    });
    const requests = [], refused = [], errors = [], sizes = {};
    await context.route((url) => !url.href.startsWith(base), (route) => {
      refused.push(route.request().url());
      return route.abort();
    });
    const page = await context.newPage();
    page.on('request', (request) => {
      if (request.url().startsWith(base)) requests.push(request.url().slice(base.length));
    });
    context.on('response', async (response) => {
      sizes[response.url().slice(base.length)] = Number(await response.headerValue('content-length').catch(() => 0));
    });
    page.on('pageerror', (error) => errors.push(String(error)));
    await page.goto(base + address, { waitUntil: 'load' });
    return { page, requests, refused, errors, sizes, close: () => context.close() };
  }
  return {
    base,
    visit,
    chrome,
    close: async () => {
      await chrome.close();
      server.close();
      server.closeAllConnections();
    },
  };
}
