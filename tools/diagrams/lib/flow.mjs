// Boxes and arrows: flowcharts and state diagrams. ELK decides the places.

import { createRequire } from "node:module";
import { COLUMN, FITS, SIZE, SMALLEST, balance, widest } from "./text.mjs";
import { LABEL_LINE, box, edge, measure, n, rect, svg, text } from "./svg.mjs";

const ELK = createRequire(import.meta.url)("elkjs/lib/elk.bundled.js");
const elk = new ELK();

const GROUP_PAD = 18;
const GROUP_LINE = SIZE.group * 1.35;
const TURN = { LR: "RIGHT", RL: "LEFT", TB: "DOWN", TD: "DOWN", BT: "UP" };
const OTHER = { RIGHT: "DOWN", DOWN: "RIGHT", LEFT: "DOWN", UP: "RIGHT" };

const OPTIONS = {
  "elk.algorithm": "layered",
  "elk.hierarchyHandling": "INCLUDE_CHILDREN",
  "elk.edgeRouting": "ORTHOGONAL",
  "elk.layered.spacing.nodeNodeBetweenLayers": 46,
  "elk.spacing.nodeNode": 30,
  "elk.spacing.edgeNode": 18,
  "elk.spacing.edgeEdge": 14,
  "elk.layered.spacing.edgeNodeBetweenLayers": 20,
  "elk.layered.spacing.edgeEdgeBetweenLayers": 14,
  "elk.spacing.edgeLabel": 4,
  "elk.layered.nodePlacement.strategy": "NETWORK_SIMPLEX",
  "elk.layered.nodePlacement.favorStraightEdges": true,
  "elk.layered.considerModelOrder.strategy": "NODES_AND_EDGES",
  "elk.json.shapeCoords": "ROOT",
  "elk.json.edgeCoords": "ROOT",
  "elk.padding": "[top=6,left=6,bottom=6,right=6]",
};

/** Less air between the boxes, for a drawing that would have to scroll. */
const TIGHT = {
  "elk.layered.spacing.nodeNodeBetweenLayers": 34,
  "elk.spacing.nodeNode": 22,
  "elk.layered.spacing.edgeNodeBetweenLayers": 14,
  "elk.layered.spacing.edgeEdgeBetweenLayers": 11,
};

function prepare(model, narrow) {
  const nodes = model.nodes.map((node) => {
    if (!node.group) return measure(node, { override: model.icons[node.id], narrow });
    const lines = balance(node.lines.join(" "), narrow ? 240 : 320, SIZE.group, 700);
    return { ...node, lines, titleWidth: widest(lines, SIZE.group, 700) };
  });
  const edges = model.edges.map((e) => {
    const lines = e.lines.flatMap((l) => balance(l, narrow ? 120 : 150, SIZE.label));
    return { ...e, lines, w: Math.ceil(widest(lines, SIZE.label)) + 12, h: lines.length * LABEL_LINE + 6 };
  });
  return { nodes, edges };
}

/**
 * The lines that close a loop. ELK gets them the other way round, so that a
 * loop is drawn from the box that the source names first.
 */
function loopEnds(nodes, edges) {
  const out = new Map(nodes.map((node) => [node.id, []]));
  const entered = new Set(edges.filter((e) => e.from !== e.to).map((e) => e.to));
  for (const e of edges) out.get(e.from).push(e);
  const state = new Map();
  const back = new Set();
  const visit = (id) => {
    state.set(id, "open");
    for (const e of out.get(id)) {
      if (e.to === id) continue;
      if (state.get(e.to) === "open") back.add(e);
      else if (!state.has(e.to)) visit(e.to);
    }
    state.set(id, "done");
  };
  for (const node of [...nodes.filter((x) => !entered.has(x.id)), ...nodes]) if (!state.has(node.id)) visit(node.id);
  return back;
}

async function layout({ nodes, edges }, direction, more = {}) {
  // ELK turns a drawing that runs down by a quarter while it works, and reads
  // the smallest size of a group in the turned picture.
  const turned = direction === "DOWN" || direction === "UP";
  const children = (parent) => nodes.filter((node) => node.parent === parent).map((node) => {
    if (!node.group) return { id: node.id, width: node.w, height: node.h };
    const top = 14 + node.lines.length * GROUP_LINE + 14;
    return {
      id: node.id,
      children: children(node.id),
      layoutOptions: {
        "elk.padding": `[top=${n(top)},left=${GROUP_PAD},bottom=${GROUP_PAD},right=${GROUP_PAD}]`,
        "elk.nodeSize.constraints": "[MINIMUM_SIZE]",
        "elk.nodeSize.minimum": `(${(turned ? [top, node.titleWidth + 36] : [node.titleWidth + 36, top]).map(n).join(", ")})`,
      },
    };
  });
  const back = loopEnds(nodes, edges);
  const result = await elk.layout({
    id: "root",
    layoutOptions: { ...OPTIONS, "elk.direction": direction, ...more },
    children: children(null),
    edges: edges.map((e, i) => ({
      id: `e${i}`, sources: [back.has(e) ? e.to : e.from], targets: [back.has(e) ? e.from : e.to],
      labels: e.lines.length ? [{ id: `l${i}`, text: "x", width: e.w, height: e.h, layoutOptions: {
        "elk.edgeLabels.inline": true, "elk.edgeLabels.placement": "CENTER" } }] : [],
    })),
  });
  const place = new Map();
  (function walk(list, depth) {
    for (const child of list ?? []) {
      place.set(child.id, { x: child.x, y: child.y, w: child.width, h: child.height, depth });
      walk(child.children, depth + 1);
    }
  })(result.children, 0);
  const lines = new Map((result.edges ?? []).map((e) => [e.id, e]));
  return {
    direction, width: result.width, height: result.height,
    nodes: nodes.map((node) => ({ ...node, ...place.get(node.id) })),
    edges: edges.map((e, i) => {
      const { sections = [], labels = [] } = lines.get(`e${i}`) ?? {};
      const points = sections.flatMap((s) => [s.startPoint, ...(s.bendPoints ?? []), s.endPoint]);
      if (back.has(e)) points.reverse();
      return { ...e, points, label: labels[0] && { x: labels[0].x, y: labels[0].y, w: e.w, h: e.h } };
    }),
  };
}

/**
 * What a drawing asks of a reader: scrolling sideways is worst, then scrolling
 * down more than a screen, then small text.
 */
function cost({ width, height }) {
  const scale = Math.max(SMALLEST, Math.min(1, COLUMN / width));
  return Math.max(0, width * scale / COLUMN - 1) * 3 + Math.max(0, height * scale / 800 - 1) + (1 - scale) * 1.5;
}

/** How many times two lines cross. */
function crossings({ edges }) {
  const across = [];
  const down = [];
  edges.forEach((e, i) => e.points.slice(1).forEach((b, k) => {
    const a = e.points[k];
    if (Math.abs(a.y - b.y) < 0.5) across.push({ i, y: a.y, from: Math.min(a.x, b.x), to: Math.max(a.x, b.x) });
    else down.push({ i, x: a.x, from: Math.min(a.y, b.y), to: Math.max(a.y, b.y) });
  }));
  return across.reduce((sum, h) => sum + down.filter((v) => v.i !== h.i &&
    v.x > h.from + 1 && v.x < h.to - 1 && h.y > v.from + 1 && h.y < v.to - 1).length, 0);
}

/** The author's direction, unless another way to draw it is much easier to read. */
export async function arrange(model) {
  const own = TURN[model.dir] ?? "DOWN";
  const wide = prepare(model, false);
  let best = await layout(wide, own);
  let made = { sizes: wide, more: {} };
  const attempt = async (sizes, direction, more, margin) => {
    const other = await layout(sizes, direction, more);
    if (cost(other) + margin < cost(best)) [best, made] = [other, { sizes, more }];
  };
  if (cost(best) > 0.4) await attempt(wide, OTHER[own], {}, 0.3);
  if (best.width > FITS) {
    const narrow = prepare(model, true);
    await attempt(narrow, own, TIGHT, 0.2);
    await attempt(narrow, OTHER[own], TIGHT, 0.2);
  }
  // Boxes in the order they were written, when that crosses no more lines.
  const ordered = await layout(made.sizes, best.direction, { ...made.more, "elk.layered.crossingMinimization.forceNodeModelOrder": true });
  if (crossings(ordered) <= crossings(best) && cost(ordered) <= cost(best) + 0.05) best = ordered;
  return inOrder(best);
}

/**
 * ELK often shuffles boxes that nothing tells apart: replicas behind one
 * Service, or the parts of a group that has no lines. Put each such set back
 * in the order it was written. The places stay the same, so nothing can start
 * to overlap or cross.
 */
function inOrder(placed) {
  const { nodes, edges, direction } = placed;
  const down = direction === "DOWN" || direction === "UP";
  // Along: the axis on which the boxes of one row or column follow each other.
  const [pos, size, other, depth] = down ? ["x", "w", "y", "h"] : ["y", "h", "x", "w"];
  const leaves = nodes.filter((node) => !node.group);
  const sets = new Map();
  for (const node of leaves) {
    const links = edges.flatMap((e) => (e.from === node.id && e.to === node.id ? [`self ${node.id}`]
      : e.from === node.id ? [`to ${e.to} ${e.lines} ${e.dashed}`] : e.to === node.id ? [`from ${e.from} ${e.lines} ${e.dashed}`] : [])).sort();
    // Lines end at the sides, so boxes with lines must also have one size.
    const key = JSON.stringify([node.parent, links, links.length ? [node.w, node.h] : 0]);
    sets.set(key, [...(sets.get(key) ?? []), node]);
  }
  for (const set of sets.values()) {
    if (set.length < 2) continue;
    const slots = [...set].sort((a, b) => a[pos] - b[pos]);
    const first = slots[0];
    const end = slots.at(-1)[pos] + slots.at(-1)[size];
    const row = slots.every((b) => b[other] < first[other] + first[depth] && b[other] + b[depth] > first[other]);
    const alone = leaves.every((b) => set.includes(b) || b[pos] + b[size] <= first[pos] || b[pos] >= end ||
      b[other] + b[depth] <= Math.min(...set.map((x) => x[other])) || b[other] >= Math.max(...set.map((x) => x[other] + x[depth])));
    if (!row || !alone || slots.every((b, i) => b === set[i])) continue;
    const gaps = slots.slice(1).map((b, i) => b[pos] - slots[i][pos] - slots[i][size]);
    const places = slots.map((b) => ({ x: b.x, y: b.y, id: b.id }));
    const linked = edges.some((e) => e.from === first.id || e.to === first.id);
    if (linked) {
      const moved = new Map(places.map((place, i) => [place.id, set[i].id]));
      const lines = edges.map((e) => ({ from: moved.get(e.from) ?? e.from, to: moved.get(e.to) ?? e.to, text: `${e.lines}`, points: e.points, label: e.label }));
      for (const e of edges) {
        if (!moved.has(e.from) && !moved.has(e.to)) continue;
        const i = lines.findIndex((l) => l.from === e.from && l.to === e.to && l.text === `${e.lines}`);
        const [line] = lines.splice(i, 1);
        Object.assign(e, { points: line.points, label: line.label });
      }
      set.forEach((node, i) => Object.assign(node, { x: places[i].x, y: places[i].y }));
    } else {
      const middle = first[other] + first[depth] / 2;
      let at = first[pos];
      set.forEach((node, i) => {
        node[pos] = at;
        node[other] = middle - node[depth] / 2;
        at += node[size] + (gaps[i] ?? 0);
      });
    }
  }
  return placed;
}

const touches = (a, b, r) => Math.max(a.x, b.x) >= r.x && Math.min(a.x, b.x) <= r.x + r.w &&
  Math.max(a.y, b.y) >= r.y && Math.min(a.y, b.y) <= r.y + r.h;
const inside = (a, b) => a.x >= b.x && a.y >= b.y && a.x + a.w <= b.x + b.w && a.y + a.h <= b.y + b.h;

export async function drawFlow(model, words) {
  const placed = await arrange(model);
  const groups = placed.nodes.filter((node) => node.group).sort((a, b) => a.depth - b.depth);
  let back = "";
  let top = "";
  for (const g of groups) {
    const level = Math.min(g.depth, 2);
    back += rect(`g g${level}`, g, 14);
    if (!g.lines.length) continue;
    // On the left, or on the right when only there no line runs through it.
    const patch = (x) => ({ x, y: g.y + 7, w: g.titleWidth + 14, h: g.lines.length * GROUP_LINE + 8 });
    const free = (area) => !placed.edges.some((e) => e.points.slice(1).some((b, i) => touches(e.points[i], b, area)));
    const [start, last] = [patch(g.x + 9), patch(g.x + g.w - g.titleWidth - 23)];
    const area = !free(start) && free(last) ? last : start;
    top += rect(`p${level}`, area, 6) + text(g.lines, area.x + 7, area.y + 4, { size: SIZE.group, weight: 700, cls: "gt" });
  }
  for (const e of placed.edges) {
    if (e.points.length < 2) throw new Error(`no line from ${e.from} to ${e.to}`);
    back += edge(e.points, e);
    if (!e.label) continue;
    // The patch has the colour of what is behind it.
    const under = groups.filter((g) => inside(e.label, g)).at(-1);
    top += rect(under ? `p${Math.min(under.depth, 2)}` : "p", e.label, 7) +
      text(e.lines, e.label.x + e.label.w / 2, e.label.y + 3, { size: SIZE.label, line: LABEL_LINE, anchor: "middle", cls: "l" });
  }
  const cards = placed.nodes.filter((node) => !node.group).map(box).join("");
  return svg(back + cards + top, placed.width, placed.height, words);
}
