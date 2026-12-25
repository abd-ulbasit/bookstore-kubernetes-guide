// Every diagram of the guide, checked in the drawn SVG.

import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { after, before, describe, test } from "node:test";
import { fileURLToPath } from "node:url";
import { promisify } from "node:util";
import { JSDOM } from "jsdom";
import { allFences } from "../lib/fences.mjs";
import { parse } from "../lib/model.mjs";
import { width } from "../lib/text.mjs";

const HERE = path.dirname(fileURLToPath(import.meta.url));
const GUIDE = path.join(HERE, "../../../full-guide");
const tmp = fs.mkdtempSync(path.join(os.tmpdir(), "diagrams-"));
const runs = [path.join(tmp, "one"), path.join(tmp, "two")];
const xml = new (new JSDOM("").window.DOMParser)();
let drawings;

before(async () => {
  for (const out of runs) await promisify(execFile)(process.execPath, [path.join(HERE, "../draw.mjs"), GUIDE, out]);
  drawings = [];
  for (const fence of allFences(GUIDE)) {
    const svg = fs.readFileSync(path.join(runs[0], `${fence.id}.svg`), "utf8");
    const root = xml.parseFromString(svg, "image/svg+xml").documentElement;
    drawings.push({ ...fence, at: `${path.relative(GUIDE, fence.file)}:${fence.line}`, model: await parse(fence.text), root });
  }
});
after(() => fs.rmSync(tmp, { recursive: true, force: true }));

const num = (element, ...names) => names.map((name) => Number(element.getAttribute(name)));
const area = (rect) => {
  const [x, y, w, h, r] = num(rect, "x", "y", "width", "height", "rx");
  return { x, y, w, h, r };
};
/** The box around one <text>, from its own attributes. */
function extent(text) {
  const g = text.parentNode;
  const attr = (name) => text.getAttribute(name) ?? g.getAttribute(name);
  const [size, weight] = [Number(attr("font-size")), Number(attr("font-weight") ?? 400)];
  const w = width(text.textContent, size, weight);
  const [x, base] = num(text, "x", "y");
  const left = attr("text-anchor") === "middle" ? x - w / 2 : x;
  return { x: left, y: base - size * 0.75, w, h: size * 0.95, words: text.textContent };
}
const overlap = (a, b, slack = 0.5) => a.x + a.w > b.x + slack && b.x + b.w > a.x + slack &&
  a.y + a.h > b.y + slack && b.y + b.h > a.y + slack;
const inside = (a, b, slack = 0.6) => a.x >= b.x - slack && a.y >= b.y - slack &&
  a.x + a.w <= b.x + b.w + slack && a.y + a.h <= b.y + b.h + slack;
/** Also clear of round corners. */
function insideRound(a, b) {
  if (!inside(a, b)) return false;
  const [cx1, cx2, cy1, cy2] = [b.x + b.r, b.x + b.w - b.r, b.y + b.r, b.y + b.h - b.r];
  return [[a.x, a.y], [a.x + a.w, a.y], [a.x, a.y + a.h], [a.x + a.w, a.y + a.h]].every(([x, y]) => {
    const dx = Math.max(cx1 - x, x - cx2, 0);
    const dy = Math.max(cy1 - y, y - cy2, 0);
    return !(dx && dy) || Math.hypot(dx, dy) <= b.r + 0.6;
  });
}
/** Boxes, notes and state dots, in the order of the source. */
const boxesOf = (root) => [...root.querySelectorAll("g.n, g.s > g.note")].map((g) => {
  const c = g.querySelector(".c, .ring, .dot");
  if (c.localName === "rect") return { g, ...area(c) };
  const [cx, cy, r] = num(c, "cx", "cy", "r");
  return { g, x: cx - r, y: cy - r, w: 2 * r, h: 2 * r, r };
});
const words = (s) => s.match(/[\p{L}\p{N}]+/gu) ?? [];
/** The points of a line. Its corners are the control points of the curves. */
const pointsOf = (line) => line.getAttribute("d").match(/-?[\d.]+,-?[\d.]+/g).map((s) => s.split(",").map(Number));
/** A label of the source as it should be drawn: without tags and Markdown marks. */
const asDrawn = (label) => label.replace(/<\/?(?:b|i|u|em|strong|code|small|sub|sup)>/gi, "")
  .replace(/(?<![\w/*])\*\*([^*]+)\*\*(?![\w/*])/g, "$1").replace(/`/g, "").replace(/\[([^\][]+)\]\([^()\s]+\)/g, "$1")
  .replace(/#(\d+);/g, (_, code) => String.fromCodePoint(code)).replace(/&nbsp;|#nbsp;/g, " ")
  .replace(/[#&]lt;/g, "<").replace(/[#&]gt;/g, ">").replace(/[#&]quot;/g, '"').replace(/&rarr;/g, "→").replace(/[#&]amp;/g, "&");
const dense = (s) => s.replace(/\s+/g, "");
const all = (check) => {
  const wrong = drawings.flatMap((d) => check(d).map((message) => `${d.at}: ${message}`));
  assert.deepEqual(wrong, []);
};

describe("the diagrams of the guide", () => {
  test("every Mermaid block is found and drawn", () => {
    const plain = fs.readdirSync(GUIDE, { recursive: true }).filter((f) => f.endsWith(".md"))
      .map((f) => fs.readFileSync(path.join(GUIDE, f), "utf8").match(/^[ \t>]*```+[ \t]*mermaid[ \t]*$/gm)?.length ?? 0)
      .reduce((a, b) => a + b, 0);
    assert.ok(plain > 200, `only ${plain} blocks: is this the guide?`);
    assert.equal(drawings.length, plain);
  });

  test("two runs give the same bytes", () => {
    const files = (dir) => fs.readdirSync(dir, { recursive: true }).filter((f) => fs.statSync(path.join(dir, f)).isFile()).sort();
    assert.deepEqual(files(runs[0]), files(runs[1]));
    const differ = files(runs[0]).filter((f) => !fs.readFileSync(path.join(runs[0], f)).equals(fs.readFileSync(path.join(runs[1], f))));
    assert.deepEqual(differ, []);
  });

  test("no two boxes overlap", () => all(({ root }) => {
    const boxes = boxesOf(root);
    return boxes.flatMap((a, i) => boxes.slice(i + 1).filter((b) => overlap(a, b))
      .map((b) => `"${a.g.textContent}" and "${b.g.textContent}"`));
  }));

  test("no text leaves its box", () => all(({ root }) => {
    const wrong = [];
    for (const box of boxesOf(root)) {
      for (const text of box.g.querySelectorAll("text")) {
        if (!insideRound(extent(text), box)) wrong.push(`"${text.textContent}" leaves its box`);
      }
    }
    // Labels and group titles sit on a patch, and the patch is just before them.
    for (const g of root.querySelectorAll("g.l, g.gt")) {
      const patch = g.previousElementSibling;
      if (g.closest(".f") || !patch?.matches(".p, .p0, .p1, .p2")) continue;
      for (const text of g.children) if (!inside(extent(text), area(patch))) wrong.push(`"${text.textContent}" leaves its patch`);
    }
    return wrong;
  }));

  test("no text overlaps other text, a foreign box, or the edge of the picture", () => all(({ root, model }) => {
    if (model.kind === "pie") return [];
    const [, , W, H] = root.getAttribute("viewBox").split(" ").map(Number);
    const shift = Number(root.innerHTML.match(/<g transform="translate\((\d[\d.]*) 0\)"/)?.[1] ?? 0);
    const boxes = boxesOf(root);
    const texts = [...root.querySelectorAll("text:not(.count)")].map((t) => ({ t, ...extent(t) }));
    const wrong = [];
    texts.forEach((a, i) => {
      if (!inside({ ...a, x: a.x + shift }, { x: 0, y: 0, w: W, h: H })) wrong.push(`"${a.words}" is cut off`);
      for (const b of texts.slice(i + 1)) if (overlap(a, b, 1)) wrong.push(`"${a.words}" is on "${b.words}"`);
      const own = a.t.closest(".n, .note");
      for (const b of boxes) if (b.g !== own && overlap(a, b, 1)) wrong.push(`"${a.words}" is on the box "${b.g.textContent}"`);
    });
    return wrong;
  }));

  test("group titles are whole and inside their group", () => all(({ root, model }) => {
    const groups = [...root.querySelectorAll("rect.g")].map(area);
    const wrong = [];
    for (const title of root.querySelectorAll("g.gt")) {
      for (const text of title.children) {
        if (!groups.some((g) => inside(extent(text), g))) wrong.push(`"${text.textContent}" is outside its group`);
      }
    }
    const drawn = [...root.querySelectorAll("g.gt")].map((g) => [...g.children].map((t) => t.textContent).join(" "));
    for (const node of model.nodes ?? []) {
      if (node.group && node.lines.length && !drawn.includes(node.lines.join(" "))) wrong.push(`the title "${node.lines.join(" ")}" is missing`);
    }
    return wrong;
  }));

  test("no line runs through the title of a group", () => all(({ root }) => {
    const lines = [...root.querySelectorAll("path.e")].map(pointsOf);
    return [...root.querySelectorAll("g.gt")].filter((g) => !g.closest(".f")).flatMap((g) => [...g.children]).filter((text) => {
      const t = extent(text);
      return lines.some((p) => p.slice(1).some(([x, y], i) => overlap(t, { x: Math.min(x, p[i][0]), y: Math.min(y, p[i][1]),
        w: Math.abs(x - p[i][0]), h: Math.abs(y - p[i][1]) }, 0)));
    }).map((text) => `a line runs through "${text.textContent}"`);
  }));

  test("every label is in the picture, to the last sign", () => all(({ root, model, text }) => {
    const there = dense([...root.querySelectorAll("text")].map((t) => t.textContent).join(""));
    const parts = [...(model.nodes ?? []), ...(model.edges ?? []), ...(model.actors ?? []), ...(model.events ?? []),
                   ...(model.parts ?? []).map((p) => ({ lines: [p.name] }))];
    // Once from the parsed diagram, once straight from the quoted text of the source.
    const quoted = text.split("\n").filter((l) => !l.trim().startsWith("%%"))
      .flatMap((l) => [...l.matchAll(/"([^"]+)"/g)].flatMap((m) => m[1].split(/<br\s*\/?>/i).map(asDrawn)));
    return [...parts.flatMap((p) => p.lines ?? []), ...quoted]
      .filter((line) => !there.includes(dense(line))).map((line) => `"${line}" is missing`);
  }));

  test("every arrow has a line that starts and ends at its boxes", () => all(({ root, model }) => {
    const lines = [...root.querySelectorAll("path.e")];
    if (model.kind === "sequence") {
      const messages = model.events.filter((e) => e.type === "message");
      return lines.length === messages.length ? [] : [`${messages.length} messages, ${lines.length} lines`];
    }
    if (model.kind !== "flow") return [];
    if (lines.length !== model.edges.length) return [`${model.edges.length} arrows, ${lines.length} lines`];
    const nodes = model.nodes.filter((node) => !node.group);
    const at = new Map(boxesOf(root).map((box, i) => [nodes[i].id, box]));
    const near = (id, [x, y]) => {
      const b = at.get(id);
      if (!b) return true; // a group: its lines end at its outline
      return x > b.x - 9 && x < b.x + b.w + 9 && y > b.y - 9 && y < b.y + b.h + 9;
    };
    return model.edges.flatMap((e, i) => {
      const p = pointsOf(lines[i]);
      const tip = e.head === "arrow" ? pointsOf(lines[i].nextElementSibling)[1] : p.at(-1);
      return near(e.from, p[0]) && near(e.to, p.at(-1)) && near(e.to, tip) ? [] : [`the line from ${e.from} to ${e.to} misses a box`];
    });
  }));

  test("every arrow head and every dashed line is drawn", () => all(({ root, model }) => {
    const edges = model.edges ?? model.events?.filter((e) => e.type === "message") ?? [];
    const count = (selector) => root.querySelectorAll(selector).length;
    const heads = edges.flatMap((e) => [e.head, e.tail]).filter(Boolean);
    const want = [heads.filter((h) => h === "arrow").length, heads.filter((h) => h === "cross").length, edges.filter((e) => e.dashed).length];
    const got = [count("path.h"), count("path.x"), count("path.e.dash")];
    return want.join() === got.join() ? [] : [`arrows, crosses, dashed: ${want} wanted, ${got} drawn`];
  }));

  test("every picture has a role, a title and a description", () => all(({ root, model }) => {
    const wrong = [];
    if (root.getAttribute("role") !== "img") wrong.push("no role=img");
    const [title, desc] = ["title", "desc"].map((name) => root.querySelector(`:scope > ${name}`));
    if (title?.id !== root.getAttribute("aria-labelledby") || !title.textContent) wrong.push("no title");
    if (desc?.id !== root.getAttribute("aria-describedby") || !desc.textContent) wrong.push("no description");
    const told = new Set(words(desc?.textContent ?? ""));
    for (const e of [...(model.edges ?? []), ...(model.events ?? [])]) {
      for (const word of (e.lines ?? []).flatMap(words)) if (!told.has(word)) wrong.push(`"${word}" is not in the description`);
    }
    return wrong;
  }));
});
