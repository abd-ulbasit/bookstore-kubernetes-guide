// Text sizes and line breaks, measured with the Roboto the site loads.
//
// The site serves the woff2 files of the same @fontsource package
// (../hook.py), so widths here are the widths a browser gets. This reads the
// package's woff files, which hold the same glyphs.

import fs from "node:fs";
import { createRequire } from "node:module";
import opentype from "opentype.js";

const require = createRequire(import.meta.url);

/** Font sizes, in px. */
export const SIZE = { title: 14, detail: 12.5, label: 12, group: 13 };
/** A drawing is never shown so small that its smallest text is under 10 px. */
export const SMALLEST = 10 / Math.min(...Object.values(SIZE));
/** The text column of the site from a 1220 px window on, in px (measured). */
export const COLUMN = 938;
/** A drawing up to this width needs no sideways scrolling there. */
export const FITS = COLUMN / SMALLEST;

const SETS = ["latin", "latin-ext", "math", "symbols", "greek", "cyrillic", "vietnamese"];
const ranges = JSON.parse(fs.readFileSync(require.resolve("@fontsource/roboto/unicode.json"), "utf8"));
const inSet = Object.fromEntries(SETS.map((set) => [set, ranges[set].split(",").map((r) => {
  const [from, to = from] = r.slice(2).split("-").map((x) => parseInt(x, 16));
  return [from, to];
})]));

const fonts = new Map();
function font(set, weight) {
  const key = `${set}-${weight}`;
  if (!fonts.has(key)) {
    const file = require.resolve(`@fontsource/roboto/files/roboto-${key}-normal.woff`);
    const bytes = fs.readFileSync(file);
    fonts.set(key, opentype.parse(bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength)));
  }
  return fonts.get(key);
}

const glyphs = new Map();
/** The font and glyph of one character, or null when Roboto has none. */
function glyph(char, weight) {
  const key = `${weight}${char}`;
  if (!glyphs.has(key)) {
    const code = char.codePointAt(0);
    let found = null;
    for (const set of SETS) {
      if (!inSet[set].some(([a, b]) => code >= a && code <= b)) continue;
      const g = font(set, weight).charToGlyph(char);
      if (g.index) { found = { font: font(set, weight), glyph: g }; break; }
    }
    glyphs.set(key, found);
  }
  return glyphs.get(key);
}

/** Characters that Roboto lacks; a browser takes them from another font. */
export const missing = (text) => [...text].filter((c) => !glyph(c, 400));

const widths = new Map();
/** The width of one line of text in pixels. */
export function width(text, size, weight = 400) {
  const key = `${weight}${text}`;
  if (!widths.has(key)) {
    let units = 0;
    let last = null;
    for (const char of text) {
      const g = glyph(char, weight);
      if (g) {
        units += g.glyph.advanceWidth / g.font.unitsPerEm;
        if (last?.font === g.font) units += g.font.getKerningValue(last.glyph, g.glyph) / g.font.unitsPerEm;
      } else {
        units += 1.1; // unknown font: take a wide guess
      }
      last = g;
    }
    widths.set(key, units);
  }
  return widths.get(key) * size;
}

/** Break at spaces so that no line is wider than max, if the words allow it. A bullet or an arrow stays with the word after it. */
export function wrap(text, max, size, weight = 400) {
  const out = [];
  let line = "";
  for (const word of text.match(/(?:(?:[-•*→⇒]|->|=>)\s+)?\S+/g) ?? []) {
    const next = line ? `${line} ${word}` : word;
    if (line && width(next, size, weight) > max) {
      out.push(line);
      line = word;
    } else {
      line = next;
    }
  }
  if (line) out.push(line);
  return out;
}

/** wrap(), then as narrow as the same number of lines allows: no lone last word. */
export function balance(text, max, size, weight = 400) {
  const lines = wrap(text, max, size, weight);
  if (lines.length < 2) return lines;
  let low = max / 2;
  let high = max;
  while (high - low > 2) {
    const mid = (low + high) / 2;
    if (wrap(text, mid, size, weight).length > lines.length) low = mid;
    else high = mid;
  }
  return wrap(text, high, size, weight);
}

const COMMAND = /^(?:curl|docker|kubectl)\s/;
/**
 * Lines an author broke by hand inside a sentence, joined again. A line goes
 * on when the one before has no end mark and it starts in lower case, but not
 * with the name of a command.
 */
export function rejoin(lines) {
  const out = [];
  for (const line of lines) {
    if (out.length && !/[.:;!?]$/.test(out.at(-1)) && /^[a-z(]/.test(line) && !COMMAND.test(line)) out.push(`${out.pop()} ${line}`);
    else out.push(line);
  }
  return out;
}

export const widest = (lines, size, weight = 400) => Math.max(0, ...lines.map((l) => width(l, size, weight)));
