// The chapters of the built site, for both tests. No chapter is named: the
// tests pick the first ones that have what they look for, so a change of the
// data does not break them.
import fs from 'node:fs';
import path from 'node:path';
import { ROOT, SITE } from '../../reader/test/worker.mjs';

export { ROOT, SITE };
export const read = (file) => fs.readFileSync(path.join(SITE, file), 'utf8');
export const pages = fs.readdirSync(SITE, { recursive: true }).map(String).filter((file) => file.endsWith('.html'));
export const chapters = pages.filter((file) => /^\d\d-[^/]+\/\d\d-[^/]+\/index\.html$/.test(file)).sort();
export const withSwitch = chapters.filter((file) => read(file).includes('class="es-switch'));

/** The address of the first chapter whose page matches every pattern. */
export function chapterWith(...patterns) {
  const found = withSwitch.find((file) => {
    const html = read(file);
    return patterns.every((pattern) => pattern.test(html));
  });
  if (!found) throw new Error(`no chapter with ${patterns}`);
  return path.dirname(found) + '/';
}
