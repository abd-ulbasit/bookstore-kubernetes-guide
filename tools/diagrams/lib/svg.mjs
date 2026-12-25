// The parts every drawing is made of: cards, notes, lines, labels, patches.
//
// Sizes and places are attributes; colours come from classes, which
// full-guide/stylesheets/diagrams.css fills for the light and the dark scheme.

import { drawing, pick } from "./icons.mjs";
import { SIZE, balance, rejoin, wrap, widest } from "./text.mjs";

/** The hook puts the page's way to the icon folder here. */
export const ICON_BASE = "@icons@/";

const PAD = 14;
const PADY = 12;
const TITLE_LINE = SIZE.title * 1.35;
const DETAIL_LINE = SIZE.detail * 1.4;
export const LABEL_LINE = SIZE.label * 1.35;
const BADGE = 10;

export const n = (value) => String(Math.round(value * 10) / 10);
export const escape = (s) => s.replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;");

/** Lines of text. y is the top of the block. */
export function text(lines, x, y, { size, line = size * 1.35, weight = 400, anchor = "start", cls }) {
  if (!lines.length) return "";
  const attrs = `class="${cls}" font-size="${size}"${weight === 400 ? "" : ` font-weight="${weight}"`}` +
    `${anchor === "start" ? "" : ` text-anchor="${anchor}"`}`;
  return `<g ${attrs}>${lines.map((l, i) =>
    `<text x="${n(x)}" y="${n(y + line * (i + 0.5) + size * 0.35)}">${escape(l)}</text>`).join("")}</g>`;
}

export const rect = (cls, { x, y, w, h }, r, more = "") =>
  `<rect class="${cls}" x="${n(x)}" y="${n(y)}" width="${n(w)}" height="${n(h)}" rx="${n(r)}"${more}/>`;

/** A box is a note, a remark about the drawing, when it is called note or reads as a sentence. */
export const isNote = (node, override) => override === "note" || (override === undefined && (
  node.shape === "note" || /^note\d*$/i.test(node.id) ||
  (node.lines.join(" ").split(" ").length > 12 && /\w\)?\.$/.test(node.lines.at(-1)))));

/**
 * Everything about a box but its place: text lines, icon, role, size.
 * `narrow` breaks text earlier, for a drawing that would get too wide.
 */
export function measure(node, { override, narrow = false, icon = 34, maxTitle = 190, maxDetail = 214 } = {}) {
  const lines = node.lines.length ? node.lines : [node.id];
  if (node.shape === "stateStart" || node.shape === "stateEnd") return { ...node, look: "dot", w: 18, h: 18 };
  if (isNote(node, override)) {
    const body = rejoin(lines).flatMap((l) => balance(l, narrow ? 220 : 290, SIZE.detail));
    return { ...node, look: "note", detail: body,
             w: Math.ceil(widest(body, SIZE.detail) + 2 * PAD), h: Math.ceil(body.length * DETAIL_LINE + 2 * PADY - 4) };
  }
  const factor = narrow ? 0.72 : 1;
  const chosen = pick(lines, node.shape, override);
  // One long sentence is not a name: it gets plain text.
  const long = lines.length === 1 && lines[0].length > 46;
  // The items of a list start under each other and keep to one line each.
  const list = lines.slice(1).some((l) => /^[-•*] /.test(l));
  const title = long ? [] : balance(lines[0], maxTitle * factor, SIZE.title, 700);
  const detail = (long ? lines : lines.slice(1)).flatMap((l) =>
    (long ? balance : wrap)(l, list ? 340 : (maxDetail + (long ? 20 : 0)) * factor, SIZE.detail));
  const content = Math.max(widest(title, SIZE.title, 700), widest(detail, SIZE.detail));
  const textHeight = title.length * TITLE_LINE + (title.length && detail.length ? 3 : 0) + detail.length * DETAIL_LINE;
  return {
    ...node, ...chosen, look: "card", long, list, title, detail, textHeight, chip: icon,
    w: Math.ceil(content + 2 * PAD + (chosen.icon ? icon + 11 : 0)),
    h: Math.ceil(Math.max(textHeight, chosen.icon ? icon : 0) + 2 * PADY),
  };
}

function chip(name, x, y, size) {
  const d = drawing(name);
  if (d.kind === "kubernetes") {
    return `<image href="${ICON_BASE}${d.file}" x="${n(x)}" y="${n(y)}" width="${size}" height="${size}"/>`;
  }
  const inner = size - 14;
  const patch = `<rect class="${d.kind === "glyph" ? "tint" : "tile"}" x="${n(x)}" y="${n(y)}" width="${size}" height="${size}" rx="8"/>`;
  if (d.kind === "logo") {
    return `${patch}<image href="${ICON_BASE}${d.file}" x="${n(x + 7)}" y="${n(y + 7)}" width="${inner}" height="${inner}"/>`;
  }
  return `${patch}<g class="glyph" transform="translate(${n(x + 7)} ${n(y + 7)}) scale(${n(inner / 24 * 100) / 100})">${d.body}</g>`;
}

/** One placed box. */
export function box(b) {
  const { x, y, w, h } = b;
  if (b.look === "dot") {
    const at = `cx="${n(x + w / 2)}" cy="${n(y + h / 2)}"`;
    return b.shape === "stateStart" ? `<g class="n"><circle class="dot" ${at} r="7"/></g>`
      : `<g class="n"><circle class="ring" ${at} r="8"/><circle class="dot" ${at} r="4.5"/></g>`;
  }
  if (b.look === "note") {
    return `<g class="n note">${rect("c", b, 8)}` +
      `${text(b.detail, x + PAD, y + PADY - 2, { size: SIZE.detail, line: DETAIL_LINE, cls: "t" })}</g>`;
  }
  const pill = b.shape === "stadium";
  const radius = pill ? Math.min(h / 2, 29) : 10;
  let s = rect(`c${b.dashed ? " dashed" : ""}${b.heavy ? " heavy" : ""}`, b, radius);
  if (!pill && !b.dashed && b.role !== "plain") {
    s += `<path class="bar" d="M${n(x + 1)},${n(y + radius + 2)}V${n(y + h - radius - 2)}"/>`;
  }
  if (b.icon) s += chip(b.icon, x + PAD, y + (h - b.chip) / 2, b.chip);
  const anchor = b.icon || b.list ? "start" : "middle";
  const tx = b.icon ? x + PAD + b.chip + 11 : b.list ? x + PAD : x + w / 2;
  const ty = y + (h - b.textHeight) / 2;
  s += text(b.title, tx, ty, { size: SIZE.title, line: TITLE_LINE, weight: 700, anchor, cls: "t" });
  s += text(b.detail, tx, ty + (b.title.length ? b.title.length * TITLE_LINE + 3 : 0),
    { size: SIZE.detail, line: DETAIL_LINE, anchor, cls: b.long ? "t" : "d" });
  return `<g class="n r-${b.role}">${s}</g>`;
}

/** A line through the points with round corners, and how long it is. */
function route(points, radius = 12) {
  let d = `M${n(points[0].x)},${n(points[0].y)}`;
  let length = points.slice(1).reduce((sum, p, i) => sum + Math.hypot(p.x - points[i].x, p.y - points[i].y), 0);
  for (let i = 1; i < points.length - 1; i++) {
    const [a, b, c] = [points[i - 1], points[i], points[i + 1]];
    const before = Math.hypot(b.x - a.x, b.y - a.y);
    const after = Math.hypot(c.x - b.x, c.y - b.y);
    const q = Math.min(radius, i === 1 ? before * 0.95 : before / 2, i === points.length - 2 ? after * 0.6 : after / 2);
    if (q < 0.5) { d += `L${n(b.x)},${n(b.y)}`; continue; }
    length -= (2 - QUARTER) * q;
    d += `L${n(b.x - (b.x - a.x) / before * q)},${n(b.y - (b.y - a.y) / before * q)}` +
      `Q${n(b.x)},${n(b.y)} ${n(b.x + (c.x - b.x) / after * q)},${n(b.y + (c.y - b.y) / after * q)}`;
  }
  return { d: `${d}L${n(points.at(-1).x)},${n(points.at(-1).y)}`, length };
}
/** How long a corner drawn with Q is, when it cuts 1 px from each of its two sides. */
const QUARTER = 1.6232;
/** One dash and one gap of .dash in diagrams.css. */
const DASH = 4 + 5;

/** The end of a line that comes from a and stops at b. */
export function head(a, b, kind) {
  const angle = Math.atan2(b.y - a.y, b.x - a.x);
  if (kind === "cross") {
    const c = { x: b.x - 7 * Math.cos(angle), y: b.y - 7 * Math.sin(angle) };
    return `<path class="x" d="M${n(c.x - 5)},${n(c.y - 5)}l10,10m0,-10l-10,10"/>`;
  }
  const side = (turn) => `${n(b.x - 8.5 * Math.cos(angle + turn))},${n(b.y - 8.5 * Math.sin(angle + turn))}`;
  return `<path class="h" d="M${side(0.42)}L${n(b.x)},${n(b.y)}L${side(-0.42)}z"/>`;
}

const towards = (from, to, by) => {
  const length = Math.hypot(to.x - from.x, to.y - from.y) || 1;
  return { x: from.x + (to.x - from.x) / length * by, y: from.y + (to.y - from.y) / length * by };
};

/** Without the bends of less than a pixel that ELK leaves in long lines. */
function straight(points) {
  const out = [{ ...points[0] }];
  for (const p of points.slice(1)) {
    const last = out.at(-1);
    const next = { x: Math.abs(p.x - last.x) < 1 ? last.x : p.x, y: Math.abs(p.y - last.y) < 1 ? last.y : p.y };
    if (next.x === last.x && next.y === last.y) continue;
    const before = out.at(-2);
    if (before && ((before.x === last.x && last.x === next.x) || (before.y === last.y && last.y === next.y))) out.pop();
    out.push(next);
  }
  return out;
}

/** A connection: the line, stopped short of its arrow heads, then the heads. */
export function edge(points, { head: end, tail, dashed, thick, meets }) {
  const p = straight(points);
  const [first, second, beforeLast, last] = [p[0], p[1], p.at(-2), p.at(-1)];
  if (end) p[p.length - 1] = towards(last, beforeLast, 7);
  if (tail) p[0] = towards(first, second, 7);
  const cls = `e${dashed ? " dash" : ""}${thick ? " thick" : ""}${end || tail ? "" : " still"}`;
  const { d, length } = route(p);
  // Dashes count from the start of a line. Lines that end as one count from there.
  const shift = dashed && meets === "to" ? ` stroke-dashoffset="${n(-length % DASH)}"` : "";
  return `<path class="${cls}" d="${d}"${shift}/>${end ? head(beforeLast, last, end) : ""}${tail ? head(second, first, tail) : ""}`;
}

export const badge = (x, y, number) =>
  `<circle class="badge" cx="${n(x)}" cy="${n(y)}" r="${BADGE}"/>` +
  `<text class="count" x="${n(x)}" y="${n(y + 4.2)}" font-size="12" font-weight="700" text-anchor="middle">${number}</text>`;

/** The whole picture. A screen reader says the title, then the description. */
export function svg(body, width, height, { title, text: sentences }) {
  const [w, h] = [Math.ceil(width), Math.ceil(height)];
  return `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 ${w} ${h}" width="${w}" height="${h}" ` +
    `font-family="Roboto, system-ui, sans-serif" role="img" aria-labelledby="@id@-t" aria-describedby="@id@-d">` +
    `<title id="@id@-t">${escape(title)}</title><desc id="@id@-d">${escape(sentences.join(" "))}</desc>${body}</svg>\n`;
}
