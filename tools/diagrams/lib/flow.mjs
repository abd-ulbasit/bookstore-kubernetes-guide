// Boxes and arrows: flowcharts and state diagrams. ELK decides the places.

import { createRequire } from "node:module";
import { COLUMN, FITS, SIZE, SMALLEST, balance, widest } from "./text.mjs";
import { LABEL_LINE, box, edge, measure, n, rect, svg, text } from "./svg.mjs";

const ELK = createRequire(import.meta.url)("elkjs/lib/elk.bundled.js");
const elk = new ELK();

const GROUP_PAD = 18;
const GROUP_LINE = SIZE.group * 1.35;
/** How far a line stays from the title of a group. */
const CLEAR = 6;
/** The longest line of a title that stands beside the boxes of its group. */
const SIDE = 120;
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
    return titled(node, narrow ? 240 : 320);
  });
  const edges = model.edges.map((e) => {
    const lines = e.lines.flatMap((l) => {
      const [short, max] = [balance(l, narrow ? 120 : 150, SIZE.label), 260];
      return short.length > 5 ? balance(l, max, SIZE.label) : short; // a whole sentence
    });
    return { ...e, lines, w: Math.ceil(widest(lines, SIZE.label)) + 12, h: lines.length * LABEL_LINE + 6 };
  });
  return { nodes, edges, order: model.order, beside: model.beside };
}

/** A group whose title is no wider than max, above its boxes or beside them. */
function titled(node, max, side = false) {
  const lines = balance((node.title ?? node.lines).join(" "), max, SIZE.group, 700);
  return { ...node, title: node.title ?? node.lines, lines, side, titleWidth: widest(lines, SIZE.group, 700) };
}

/**
 * The lines that ELK gets the other way round: those that close a loop, so
 * that a loop is drawn from the box that the source names first, and those
 * that run against an `%% order:` comment.
 */
function turnedRound(nodes, edges, order) {
  const parent = new Map(nodes.map((node) => [node.id, node.parent]));
  const isIn = (id, group) => id === group || (parent.get(id) != null && isIn(parent.get(id), group));
  const ordered = (from, to) => order.some(([first, then]) => isIn(from, first) && isIn(to, then));
  const against = new Set(edges.filter((e) => ordered(e.to, e.from)));
  const out = new Map(nodes.map((node) => [node.id, []]));
  const start = (e) => (against.has(e) ? e.to : e.from);
  const end = (e) => (against.has(e) ? e.from : e.to);
  const lines = edges.filter((e) => e.from !== e.to);
  const entered = new Set(lines.map(end));
  for (const e of lines) out.get(start(e)).push(e);
  const state = new Map();
  const loop = new Set();
  const visit = (id) => {
    state.set(id, "open");
    for (const e of out.get(id)) {
      if (state.get(end(e)) === "open") loop.add(e);
      else if (!state.has(end(e))) visit(end(e));
    }
    state.set(id, "done");
  };
  for (const node of [...nodes.filter((x) => !entered.has(x.id)), ...nodes]) if (!state.has(node.id)) visit(node.id);
  // What an author ordered comes first; a line that then closes a loop turns.
  const next = new Map(nodes.map((node) => [node.id, []]));
  const leads = (from, to, been = new Set()) => from === to ||
    next.get(from).some((id) => !been.has(id) && leads(id, to, been.add(id)));
  const rank = (e) => (ordered(start(e), end(e)) ? 0 : loop.has(e) ? 2 : 1);
  const turned = new Set();
  for (const e of [0, 1, 2].flatMap((r) => lines.filter((x) => rank(x) === r))) {
    const back = leads(end(e), start(e));
    if (back !== against.has(e)) turned.add(e);
    if (back) next.get(end(e)).push(start(e));
    else next.get(start(e)).push(end(e));
  }
  return turned;
}

/**
 * Three or more lines with the same words from one box, or to one box, say it
 * once: they meet at the label. The answers of a question each keep their own.
 */
function bundles(nodes, edges, turned) {
  const by = new Map(nodes.map((node) => [node.id, node]));
  const above = (id) => (id == null ? [null] : [id, ...above(by.get(id).parent)]);
  const sets = new Map();
  for (const e of edges) {
    if (!e.lines.length || e.from === e.to || by.get(e.from).shape === "diamond") continue;
    for (const [shared, other] of [["to", "from"], ["from", "to"]]) {
      const key = JSON.stringify([shared, e[shared], e.lines, e.dashed, e.thick, e.head, e.tail, turned.has(e)]);
      sets.set(key, { shared, other, edges: [...(sets.get(key)?.edges ?? []), e] });
    }
  }
  const used = new Set();
  const out = [];
  for (const { shared, other, edges: list } of [...sets.values()].sort((x, y) => y.edges.length - x.edges.length)) {
    if (list.length < 3 || list.some((e) => used.has(e)) || new Set(list.map((e) => e[other])).size < list.length) continue;
    list.forEach((e) => used.add(e));
    const ends = [list[0][shared], ...list.map((e) => e[other])];
    out.push({ id: `meet ${out.length}`, edges: list, shared, w: list[0].w, h: list[0].h,
               parent: above(by.get(ends[0]).parent).find((id) => ends.every((x) => above(by.get(x).parent).includes(id))) });
  }
  return out;
}

/**
 * The straight line between two boxes that a `%% beside:` comment puts side by
 * side. It is `apart` when they are not, or when a third box is between them.
 */
function sideBySide(e, nodes, down) {
  const [from, to] = [e.from, e.to].map((id) => nodes.find((node) => node.id === id));
  const [pos, size, other, depth] = down ? ["x", "w", "y", "h"] : ["y", "h", "x", "w"];
  const [a, b] = from[pos] < to[pos] ? [from, to] : [to, from];
  const [low, high] = [Math.max(a[other], b[other]), Math.min(a[other] + a[depth], b[other] + b[depth])];
  const [start, end] = [a[pos] + a[size], b[pos]];
  const middle = (low + high) / 2;
  const between = nodes.some((c) => !c.group && c !== a && c !== b && c[pos] < end && c[pos] + c[size] > start &&
    c[other] < middle + 8 && c[other] + c[depth] > middle - 8);
  const apart = high - low < 20 || end - start < 20 || between;
  const points = [{ [pos]: start, [other]: middle }, { [pos]: end, [other]: middle }];
  if (a === to) points.reverse();
  const centre = { [pos]: (start + end) / 2, [other]: middle };
  return { ...e, points, apart, label: e.lines.length ? { x: centre.x - e.w / 2, y: centre.y - e.h / 2, w: e.w, h: e.h } : undefined };
}

/** Ask ELK for the places. */
async function layout({ nodes, edges: all, order, beside }, direction, more = {}) {
  // ELK turns a drawing that runs down by a quarter while it works, and reads
  // the smallest size of a group in the turned picture.
  const turned = direction === "DOWN" || direction === "UP";
  // A line between two boxes that stand side by side is not for ELK, which
  // would put one after the other.
  const pairOf = (e) => beside.find(([a, b]) => (e.from === a && e.to === b) || (e.from === b && e.to === a));
  const edges = all.filter((e) => !pairOf(e));
  const room = (id) => Math.max(0, ...all.filter((e) => pairOf(e)?.includes(id)).map((e) => (e.lines.length ? (turned ? e.w : e.h) + 44 : 44)));
  // First in the drawing, so that both are, when no line leads to either.
  const starts = (id) => beside.some((pair) => pair.includes(id)) && !lines.some((line) => line.targets[0] === id);
  const back = turnedRound(nodes, edges, order);
  const meets = bundles(nodes, edges, back);
  const meetOf = new Map(meets.flatMap((meet) => meet.edges.map((e) => [e, meet])));
  // Where the lines of a bundle come in and where they go out.
  const doors = ({ id, w, h }) => {
    const [first, last] = turned ? [{ x: w / 2, y: 0 }, { x: w / 2, y: h }] : [{ x: 0, y: h / 2 }, { x: w, y: h / 2 }];
    const [enter, leave] = direction === "UP" || direction === "LEFT" ? [last, first] : [first, last];
    return [{ id: `${id} in`, width: 0, height: 0, ...enter }, { id: `${id} out`, width: 0, height: 0, ...leave }];
  };
  const children = (parent) => [...nodes.filter((node) => node.parent === parent).map((node) => {
    if (!node.group) return { id: node.id, width: node.w, height: node.h, layoutOptions: {
      ...(room(node.id) && { "elk.spacing.individual": `elk.spacing.nodeNode:${room(node.id)}` }),
      ...(starts(node.id) && { "elk.layered.layering.layerConstraint": "FIRST" }) } };
    const title = node.lines.length * GROUP_LINE + 28;
    const [top, left] = node.side ? [GROUP_PAD, node.titleWidth + 36] : [title, GROUP_PAD];
    const least = [node.titleWidth + 36, title];
    return {
      id: node.id,
      children: children(node.id),
      layoutOptions: {
        "elk.padding": `[top=${n(top)},left=${n(left)},bottom=${GROUP_PAD},right=${GROUP_PAD}]`,
        "elk.nodeSize.constraints": "[MINIMUM_SIZE]",
        "elk.nodeSize.minimum": `(${(turned ? least.reverse() : least).map(n).join(", ")})`,
      },
    };
  }), ...meets.filter((meet) => meet.parent === parent).map((meet) => ({
    id: meet.id, width: meet.w, height: meet.h, ports: doors(meet), layoutOptions: { "elk.portConstraints": "FIXED_POS" },
  }))];
  const lineOf = (id, from, to, label) => ({
    id, sources: [from], targets: [to],
    labels: label ? [{ id: `${id} label`, text: "x", width: label.w, height: label.h, layoutOptions: {
      "elk.edgeLabels.inline": true, "elk.edgeLabels.placement": "CENTER" } }] : [],
  });
  const lines = edges.map((e, i) => {
    const [from, to] = back.has(e) ? [e.to, e.from] : [e.from, e.to];
    const meet = meetOf.get(e);
    if (!meet) return lineOf(`e${i}`, from, to, e.lines.length && e);
    return (meet.shared === "to") !== back.has(e) ? lineOf(`e${i}`, from, `${meet.id} in`) : lineOf(`e${i}`, `${meet.id} out`, to);
  });
  for (const meet of meets) {
    const last = (meet.shared === "to") !== back.has(meet.edges[0]);
    lines.push({ ...(last ? lineOf(meet.id, `${meet.id} out`, meet.edges[0][meet.shared]) : lineOf(meet.id, meet.edges[0][meet.shared], `${meet.id} in`)),
      layoutOptions: { "elk.layered.priority.straightness": 10 } });
  }
  // Boxes that an author ordered and that no line joins.
  const isIn = (id, group) => id === group || nodes.some((node) => node.id === id && node.parent && isIn(node.parent, group));
  order.forEach(([first, then], i) => {
    const joined = edges.some((e) => (isIn(e.from, first) && isIn(e.to, then)) || (isIn(e.to, first) && isIn(e.from, then)));
    if (!joined) lines.push(lineOf(`order ${i}`, first, then));
  });
  const result = await elk.layout({
    id: "root",
    layoutOptions: { ...OPTIONS, "elk.direction": direction, ...more },
    children: children(null),
    edges: lines,
  });
  const place = new Map();
  (function walk(list, depth) {
    for (const child of list ?? []) {
      place.set(child.id, { x: child.x, y: child.y, w: child.width, h: child.height, depth });
      walk(child.children, depth + 1);
    }
  })(result.children, 0);
  const drawn = new Map((result.edges ?? []).map((e) => [e.id, e]));
  const pointsOf = (id) => (drawn.get(id)?.sections ?? []).flatMap((s) => [s.startPoint, ...(s.bendPoints ?? []), s.endPoint]);
  const placed = {
    direction, width: result.width, height: result.height,
    nodes: nodes.map((node) => ({ ...node, ...place.get(node.id) })),
    edges: edges.map((e, i) => {
      const meet = meetOf.get(e);
      let points = pointsOf(`e${i}`);
      let at = drawn.get(`e${i}`)?.labels?.[0];
      if (meet) {
        const shared = pointsOf(meet.id);
        points = (meet.shared === "to") !== back.has(e) ? [...points, ...shared] : [...shared, ...points];
        if (meet.edges[0] === e) at = place.get(meet.id);
      }
      if (back.has(e)) points.reverse();
      return { ...e, points, meets: meet?.shared, label: at && { x: at.x, y: at.y, w: e.w, h: e.h } };
    }),
  };
  inOrder(placed);
  placed.edges = all.map((e) => (pairOf(e) ? sideBySide(e, placed.nodes, turned) : placed.edges[edges.indexOf(e)]));
  return placed;
}

/**
 * What a drawing asks of a reader: scrolling sideways is worst, then scrolling
 * down more than a screen, then small text.
 */
function cost({ width, height, edges }) {
  if (edges.some((e) => e.apart)) return Infinity;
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

const touches = (a, b, r) => Math.max(a.x, b.x) >= r.x && Math.min(a.x, b.x) <= r.x + r.w &&
  Math.max(a.y, b.y) >= r.y && Math.min(a.y, b.y) <= r.y + r.h;

/** Where the title of a group is, on a patch: beside its boxes, at the top left, or at the top right. */
function titlePlaces(g) {
  const patch = (x) => ({ x, y: g.y + 7, w: g.titleWidth + 14, h: g.lines.length * GROUP_LINE + 8 });
  return g.side ? [patch(g.x + 9)] : [patch(g.x + 9), patch(g.x + g.w - g.titleWidth - 23)];
}
const runsThrough = (edges, { x, y, w, h }, clear = 0) => {
  const area = { x: x - clear, y, w: w + 2 * clear, h };
  return edges.some((e) => e.points.slice(1).some((b, i) => touches(e.points[i], b, area)));
};
export const titlePlace = (g, edges) => titlePlaces(g).find((area) => !runsThrough(edges, area, CLEAR)) ?? titlePlaces(g)[0];

/**
 * A layout in which no line runs through the title of a group. A title with a
 * line in its way is broken into shorter lines that fit beside that line. When
 * that is not enough it stands to the left of the boxes of its group.
 */
async function clearLayout(sizes, direction, more) {
  let { nodes } = sizes;
  for (let round = 0; ; round++) {
    const placed = await layout({ ...sizes, nodes }, direction, more);
    const blocked = new Map(placed.nodes.filter((g) => g.group && g.lines.length && !g.side &&
      titlePlaces(g).every((area) => runsThrough(placed.edges, area, CLEAR))).map((g) => [g.id, g]));
    if (!blocked.size || round > 8) return placed;
    nodes = nodes.map((node) => {
      const g = blocked.get(node.id);
      if (!g) return node;
      const across = placed.edges.flatMap((e) => e.points.slice(1).flatMap((b, i) => {
        const [low, high] = [Math.min(e.points[i].x, b.x), Math.max(e.points[i].x, b.x)];
        return touches(e.points[i], b, { x: g.x, y: g.y + 7, w: g.w, h: g.lines.length * GROUP_LINE + 8 }) ? [low - g.x, g.x + g.w - high] : [];
      }));
      const free = Math.max(Math.min(...across.filter((_, i) => i % 2 === 0)), Math.min(...across.filter((_, i) => i % 2))) - 23 - CLEAR - 1;
      const shorter = titled(node, free);
      const fits = !g.tried && shorter.titleWidth <= free && shorter.lines.length <= 3;
      return fits ? { ...shorter, tried: true } : titled(node, SIDE, true);
    });
  }
}

/** The author's direction, unless another way to draw it is much easier to read. */
export async function arrange(model) {
  const own = TURN[model.dir] ?? "DOWN";
  const wide = prepare(model, false);
  let best = await clearLayout(wide, own);
  let made = { sizes: wide, more: {} };
  const attempt = async (sizes, direction, more, margin) => {
    const other = await clearLayout(sizes, direction, more);
    if (cost(other) + margin < cost(best)) [best, made] = [other, { sizes, more }];
  };
  if (cost(best) > 0.4) await attempt(wide, OTHER[own], {}, 0.3);
  if (best.width > FITS) {
    const narrow = prepare(model, true);
    await attempt(narrow, own, TIGHT, 0.2);
    await attempt(narrow, OTHER[own], TIGHT, 0.2);
  }
  // Boxes in the order they were written, when that crosses no more lines.
  const ordered = await clearLayout(made.sizes, best.direction, { ...made.more, "elk.layered.crossingMinimization.forceNodeModelOrder": true });
  if (crossings(ordered) <= crossings(best) && cost(ordered) <= cost(best) + 0.05) best = ordered;
  return best;
}

/**
 * ELK often shuffles what nothing tells apart: replicas behind one Service,
 * three equal nodes with the same parts, or the parts of a group that has no
 * lines. Put each such set back in the order it was written. The places stay
 * the same, so nothing can start to overlap or cross.
 */
function inOrder({ nodes, edges, direction }) {
  const down = direction === "DOWN" || direction === "UP";
  // Along: the axis on which the boxes of one row or column follow each other.
  const [pos, size, other, depth] = down ? ["x", "w", "y", "h"] : ["y", "h", "x", "w"];
  const leaves = nodes.filter((node) => !node.group);
  const parts = new Map(); // a box alone, or a group with all that is in it
  const partsOf = (node) => [node, ...nodes.filter((x) => x.parent === node.id).flatMap(partsOf)];
  for (const node of nodes) parts.set(node.id, partsOf(node));
  const sets = new Map();
  for (const node of nodes) {
    const ids = parts.get(node.id).map((x) => x.id);
    const name = (id) => (ids.includes(id) ? ids.indexOf(id) : id);
    const links = edges.filter((e) => ids.includes(e.from) || ids.includes(e.to))
      .map((e) => `${name(e.from)} ${name(e.to)} ${e.lines} ${e.dashed}`).sort();
    // Lines end at the sides, so boxes with lines must also have one size.
    const sizes = links.length || node.group ? parts.get(node.id).map((x) => [Math.round(x.w), Math.round(x.h)]) : 0;
    const key = JSON.stringify([node.parent, links, sizes]);
    sets.set(key, [...(sets.get(key) ?? []), node]);
  }
  for (const set of sets.values()) {
    if (set.length < 2) continue;
    const slots = [...set].sort((a, b) => a[pos] - b[pos]);
    const first = slots[0];
    const end = slots.at(-1)[pos] + slots.at(-1)[size];
    const row = slots.every((b) => b[other] < first[other] + first[depth] && b[other] + b[depth] > first[other]);
    if (!row || slots.every((b, i) => b === set[i])) continue;
    if (first.group || edges.some((e) => e.from === first.id || e.to === first.id)) {
      // Each one takes the place and the lines of the one that is there now.
      const now = slots.flatMap((b) => parts.get(b.id));
      const next = set.flatMap((b) => parts.get(b.id));
      const places = now.map(({ x, y }) => ({ x, y }));
      const moved = new Map(now.map((b, i) => [b.id, next[i].id]));
      const lines = edges.map((e) => ({ from: moved.get(e.from) ?? e.from, to: moved.get(e.to) ?? e.to, text: `${e.lines}`, points: e.points, label: e.label }));
      for (const e of edges) {
        if (!moved.has(e.from) && !moved.has(e.to)) continue;
        const i = lines.findIndex((l) => l.from === e.from && l.to === e.to && l.text === `${e.lines}`);
        const [line] = lines.splice(i, 1);
        Object.assign(e, { points: line.points, label: line.label });
      }
      next.forEach((node, i) => Object.assign(node, places[i]));
      continue;
    }
    const alone = leaves.every((b) => set.includes(b) || b[pos] + b[size] <= first[pos] || b[pos] >= end ||
      b[other] + b[depth] <= Math.min(...set.map((x) => x[other])) || b[other] >= Math.max(...set.map((x) => x[other] + x[depth])));
    if (!alone) continue;
    const gaps = slots.slice(1).map((b, i) => b[pos] - slots[i][pos] - slots[i][size]);
    const middle = first[other] + first[depth] / 2;
    let at = first[pos];
    set.forEach((node, i) => {
      node[pos] = at;
      node[other] = middle - node[depth] / 2;
      at += node[size] + (gaps[i] ?? 0);
    });
  }
}

const inside = (a, b) => a.x >= b.x && a.y >= b.y && a.x + a.w <= b.x + b.w && a.y + a.h <= b.y + b.h;

export async function drawFlow(model, words) {
  const placed = await arrange(model);
  const apart = placed.edges.find((e) => e.apart);
  if (apart) throw new Error(`"%% beside:" cannot put ${apart.from} and ${apart.to} side by side: other lines pull them apart`);
  const groups = placed.nodes.filter((node) => node.group).sort((a, b) => a.depth - b.depth);
  let back = "";
  let top = "";
  for (const g of groups) {
    const level = Math.min(g.depth, 2);
    back += rect(`g g${level}`, g, 14);
    if (!g.lines.length) continue;
    const area = titlePlace(g, placed.edges);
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
