// The same facts in words: for a screen reader, and for "Read this diagram as
// text". Built from the parsed diagram, so it cannot drift from the picture.

import { isNote } from "./svg.mjs";

/** "a, b and c"; with semicolons when a name has a comma of its own. */
const comma = (names) => names.join(names.some((name) => name.includes(",")) ? "; " : ", ");
const list = (names) => (names.length < 2 ? names.join("") : `${comma(names.slice(0, -1))} and ${names.at(-1)}`);
const stop = (s) => (/[.!?:]$/.test(s) ? s : `${s}.`);
const flat = (lines) => lines.join(" ").replace(/\s+/g, " ").trim();
/** A heading becomes a name: no colon or comma at its end. */
const plain = (s) => s.replace(/[\s:,;]+$/, "");

/** { title, text: [sentence] } */
export function describe(model) {
  const d = model.kind === "flow" ? flow(model) : model.kind === "sequence" ? sequence(model) : pie(model);
  return { title: model.accTitle || d.title, text: d.text };
}

function flow(model) {
  const things = model.nodes;
  const by = new Map(things.map((node) => [node.id, node]));
  const boxes = things.filter((node) => !node.group && !isNote(node, model.icons[node.id]));
  const short = (node) => (node.shape === "stateStart" ? "Start" : node.shape === "stateEnd" ? "End"
    : plain(node.group ? flat(node.lines) : node.lines[0] ?? node.id));
  const names = new Map();
  for (const node of things) names.set(short(node), (names.get(short(node)) ?? 0) + 1);
  // Two boxes with one name are told apart by their group, else by their detail.
  const name = (node) => {
    const own = short(node);
    if (names.get(own) === 1 || node.group || /^state/.test(node.shape)) return own;
    const same = things.filter((other) => short(other) === own);
    const group = by.get(node.parent);
    if (group && new Set(same.map((other) => other.parent)).size === same.length) return `${own} (in ${short(group)})`;
    return node.lines[1] ? `${own} (${plain(node.lines[1].replace(/^\(|\)$/g, ""))})` : own;
  };
  const out = [];
  for (const group of things.filter((node) => node.group)) {
    const inside = things.filter((node) => node.parent === group.id && !isNote(node, model.icons[node.id]));
    if (inside.length) out.push(stop(`${short(group) || "A group"} holds ${list(inside.map(name))}`));
  }
  for (const node of boxes) {
    const detail = flat(node.lines.slice(1));
    if (detail) out.push(stop(`${name(node)}: ${detail}`));
    else if (!node.parent && !model.edges.some((e) => e.from === node.id || e.to === node.id)) out.push(stop(name(node)));
  }
  const end = (id) => (isNote(by.get(id), model.icons[id]) ? "a note" : name(by.get(id)));
  for (const e of model.edges) {
    if (isNote(by.get(e.to), model.icons[e.to]) || isNote(by.get(e.from), model.icons[e.from])) {
      if (!e.lines.length) continue;
    }
    const label = flat(e.lines);
    const way = e.head === "cross" ? `${end(e.from)} does not reach ${end(e.to)}`
      : e.head && e.tail ? `${end(e.from)} to ${end(e.to)} and back`
        : e.head ? `${end(e.from)} to ${end(e.to)}`
          : `${end(e.from)} with ${end(e.to)}`;
    out.push(stop(label ? `${way}: ${label}` : way));
  }
  for (const node of things) if (!node.group && isNote(node, model.icons[node.id])) out.push(stop(`Note: ${flat(node.lines)}`));
  const heads = [...new Set(boxes.filter((node) => !/^state/.test(node.shape)).map(short))];
  const shown = heads.slice(0, 3);
  const rest = heads.length - shown.length;
  return { title: `Diagram: ${rest > 0 ? `${comma(shown)} and ${rest} more` : list(shown)}`, text: out };
}

function sequence(model) {
  const name = new Map(model.actors.map((a) => [a.id, plain(a.lines[0] ?? a.id)]));
  const KIND = { loop: "Loop", alt: "Either", opt: "Optional", par: "At the same time", critical: "Must happen", break: "Stop when", rect: "Part" };
  const out = [];
  for (const a of model.actors) if (a.lines.length > 1) out.push(stop(`${name.get(a.id)}: ${flat(a.lines.slice(1))}`));
  let number = 0;
  const open = [];
  for (const e of model.events) {
    if (e.type === "message") {
      const to = e.from === e.to ? "itself" : name.get(e.to);
      out.push(stop(`${++number}. ${name.get(e.from)} to ${to}${e.tail ? " and back" : ""}: ${flat(e.lines)}`));
    } else if (e.type === "note") {
      out.push(stop(`Note: ${flat(e.lines)}`));
    } else if (e.type === "open") {
      open.push(e.name);
      out.push(stop(e.lines.length ? `${KIND[e.name]}: ${flat(e.lines)}` : KIND[e.name]));
    } else if (e.type === "next") {
      out.push(stop(`${open.at(-1) === "par" ? "And" : "Or"}: ${flat(e.lines)}`));
    } else {
      out.push(`End of "${KIND[open.pop()].toLowerCase()}".`);
    }
  }
  return { title: `Sequence: ${list([...name.values()])}`, text: out };
}

function pie(model) {
  const total = model.parts.reduce((sum, p) => sum + p.value, 0) || 1;
  return {
    title: `Shares: ${model.title || list(model.parts.map((p) => p.name))}`,
    text: model.parts.map((p) => `${p.name}: ${Math.round(p.value / total * 1000) / 10}%.`),
  };
}
