// Sequence diagrams: who says what to whom, in order from top to bottom.

import { pick } from "./icons.mjs";
import { FITS, SIZE, balance, width, widest } from "./text.mjs";
import { badge, box, edge, head, measure, n, rect, svg, text } from "./svg.mjs";

const LINE = SIZE.detail * 1.35;
const NOTE_LINE = SIZE.detail * 1.4;
const MARGIN = 14;

/** Wide columns when they fit the page, narrow ones when they do not. */
export function arrangeSequence(model) {
  const wide = place(model, { name: 130, least: 120, message: [150, 260], self: 180 });
  if (wide.right - wide.left <= FITS) return wide;
  return place(model, { name: 100, least: 96, message: [110, 220], self: 130 });
}

function place(model, size) {
  const actors = model.actors.map((a) => {
    const actor = measure({ id: a.id, lines: a.lines, shape: a.person ? "stadium" : "squareRect" },
      { override: model.icons[a.id] === "note" ? undefined : model.icons[a.id] ?? (a.person && pick(a.lines).role !== "client" ? "user" : undefined),
        icon: 28, maxTitle: size.name, maxDetail: size.name });
    return actor;
  });
  const index = new Map(actors.map((a, i) => [a.id, i]));

  // Far enough apart for the boxes and for every message between them.
  const gap = actors.map((a, i) => (i ? Math.max((actors[i - 1].w + a.w) / 2 + 16, size.least) : 0));
  const events = model.events.map((event) => {
    if (event.type !== "message") return event;
    const [i, j] = [index.get(event.from), index.get(event.to)];
    const self = i === j;
    const [least, most] = size.message;
    const max = self ? size.self : Math.min(most, least + 20 * Math.abs(i - j));
    const lines = event.lines.flatMap((l) => balance(l, max, SIZE.detail));
    const need = widest(lines, SIZE.detail) + (self ? 76 : 62);
    if (self) {
      if (i + 1 < actors.length) gap[i + 1] = Math.max(gap[i + 1], need + 14);
    } else {
      const [low, high] = [Math.min(i, j), Math.max(i, j)];
      let have = 0;
      for (let k = low + 1; k <= high; k++) have += gap[k];
      if (have < need) for (let k = low + 1; k <= high; k++) gap[k] += (need - have) / (high - low);
    }
    return { ...event, lines, i, j, self };
  });
  const headHeight = Math.max(...actors.map((a) => a.h));
  let x = actors[0].w / 2 + MARGIN;
  actors.forEach((a, i) => {
    x += gap[i];
    Object.assign(a, { cx: x, x: x - a.w / 2, y: 6 + headHeight - a.h });
  });

  let y = headHeight + 34;
  let [left, right] = [0, actors.at(-1).cx + actors.at(-1).w / 2 + MARGIN];
  let number = 0;
  let step = 0;
  const steps = [];
  const frames = [];
  const open = [];
  const cover = (from, to) => {
    for (const f of open) { f.from = Math.min(f.from, from); f.to = Math.max(f.to, to); }
    left = Math.min(left, from - 4);
    right = Math.max(right, to + 8);
  };
  const close = () => {
    const f = open.pop();
    if (f.from > f.to) { f.from = actors[0].cx; f.to = actors.at(-1).cx; }
    // Wide enough for its own words.
    const word = f.parts.map((part) => (part.name ? width(part.name, SIZE.detail, 700) + 8 : 0) + widest(part.lines, SIZE.detail));
    const w = Math.max(f.to - f.from + 52, Math.max(...word) + 34);
    Object.assign(f, { x: f.from - 26, w, h: y - f.y + 4, depth: open.length });
    frames.push(f);
    cover(f.x + 8, f.x + f.w - 8);
    right = Math.max(right, f.x + f.w + 4);
    left = Math.min(left, f.x - 4);
    y += 22;
  };

  for (const event of events) {
    const words = (lines) => lines.flatMap((l) => balance(l, 420, SIZE.detail));
    if (event.type === "open") {
      const lines = words(event.lines);
      open.push({ y, from: 1e9, to: -1e9, parts: [{ y: y + 7, name: event.name === "rect" ? "" : event.name, lines }] });
      y += 20 + Math.max(1, lines.length) * LINE + 6;
    } else if (event.type === "next") {
      const lines = words(event.lines);
      open.at(-1).parts.push({ y: y + 9, line: y + 3, lines });
      y += 22 + Math.max(1, lines.length) * LINE + 6;
    } else if (event.type === "close") {
      close();
    } else if (event.type === "note") {
      const [a, b] = [actors[index.get(event.from)].cx, actors[index.get(event.to)].cx];
      const [from, to] = [Math.min(a, b), Math.max(a, b)];
      const lines = event.lines.flatMap((l) => balance(l, Math.max(230, to - from), SIZE.detail));
      const w = Math.max(widest(lines, SIZE.detail) + 28, a === b ? 0 : to - from + 40);
      const h = lines.length * NOTE_LINE + 14;
      const cx = event.place === "left" ? from - w / 2 - 14 : event.place === "right" ? from + w / 2 + 14 : (from + to) / 2;
      const nx = Math.max(cx - w / 2, 4 + 26 * open.length);
      steps.push({ kind: "note", step: ++step, x: nx, y, w, h, lines });
      cover(nx, nx + w);
      y += h + 20;
    } else {
      const { i, j, self, lines } = event;
      const [x0, x1] = [actors[i].cx, actors[j].cx];
      const tall = lines.length * LINE;
      const item = { kind: "message", step: ++step, number: ++number, ...event, x0, x1 };
      if (self) {
        const h = Math.max(30, tall + 6);
        Object.assign(item, { y, h, label: { x: x0 + 46, y: y + (h - tall) / 2, w: widest(lines, SIZE.detail), h: tall } });
        cover(x0 - 14, x0 + 54 + item.label.w);
        y += h + 26;
      } else {
        y += tall - 6;
        const w = widest(lines, SIZE.detail);
        const mid = (x0 + x1) / 2 + (x1 > x0 ? 6 : -6);
        Object.assign(item, { y, label: { x: mid - w / 2 - 5, y: y - tall - 7, w: w + 10, h: tall + 2 } });
        cover(Math.min(x0, x1) - 14, Math.max(x0, x1) + 14);
        y += 30;
      }
      steps.push(item);
    }
  }
  return { actors, steps, frames, left, right, bottom: y + 8, headHeight };
}

export function drawSequence(model, words) {
  const s = arrangeSequence(model);
  const { bottom, headHeight } = s;
  let back = "";
  for (const f of s.frames.sort((a, b) => a.depth - b.depth)) {
    const level = Math.min(f.depth, 2);
    back += `<g class="f">${rect(`g g${level}`, f, 12)}`;
    for (const part of f.parts) {
      if (part.line) back += `<path class="part" d="M${n(f.x)},${n(part.line)}h${n(f.w)}"/>`;
      let tx = f.x + 14;
      if (part.name) {
        back += text([part.name], tx, part.y, { size: SIZE.detail, line: LINE, weight: 700, cls: "k" });
        tx += width(part.name, SIZE.detail, 700) + 8;
      }
      back += text(part.lines, tx, part.y, { size: SIZE.detail, line: LINE, cls: "gt" });
    }
    back += "</g>";
  }
  const lifelines = s.actors.map((a) => `<path class="life" d="M${n(a.cx)},${n(headHeight + 10)}V${n(bottom)}"/>`).join("");
  const labelPatch = (label) => {
    const under = s.frames.filter((f) => label.x >= f.x && label.y >= f.y && label.x + label.w <= f.x + f.w && label.y + label.h <= f.y + f.h);
    return under.length ? `p${Math.min(under.at(-1).depth, 2)}` : "p";
  };
  const body = s.steps.map((item) => {
    let g;
    if (item.kind === "note") {
      g = `<g class="note">${rect("c", item, 8)}` +
        `${text(item.lines, item.x + item.w / 2, item.y + 7, { size: SIZE.detail, line: NOTE_LINE, anchor: "middle", cls: "t" })}</g>`;
    } else if (item.self) {
      const { x0: x, y, h, label } = item;
      g = `<path class="e${item.dashed ? " dash" : ""}${item.head ? "" : " still"}" d="M${n(x)},${n(y)}h26q8,0 8,8v${n(h - 16)}q0,8 -8,8h-17"/>` +
        (item.head ? head({ x: x + 20, y: y + h }, { x: x + 2, y: y + h }, item.head) : "") +
        rect(labelPatch(label), { x: label.x - 3, y: label.y, w: label.w + 6, h: label.h }, 5) +
        text(item.lines, label.x, label.y, { size: SIZE.detail, line: LINE, cls: item.dashed ? "d" : "t" }) + badge(x, y, item.number);
    } else {
      const { x0, x1, y, label } = item;
      const way = Math.sign(x1 - x0);
      g = edge([{ x: x0 + (item.tail ? way * 11 : 0), y }, { x: x1 - way * 2, y }], item) +
        rect(labelPatch(label), label, 5) +
        text(item.lines, label.x + label.w / 2, label.y + 1, { size: SIZE.detail, line: LINE, anchor: "middle", cls: item.dashed ? "d" : "t" }) +
        badge(x0, y, item.number);
    }
    return `<g class="s">${g}</g>`;
  }).join("");
  const width0 = s.right - s.left;
  const picture = back + lifelines + body + s.actors.map(box).join("");
  return svg(s.left < 0 ? `<g transform="translate(${n(-s.left)} 0)">${picture}</g>` : picture, width0, bottom + 8, words);
}
