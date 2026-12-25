// One Mermaid source in, one drawing out.

import { describe } from "./describe.mjs";
import { drawFlow } from "./flow.mjs";
import { ICONS } from "./icons.mjs";
import { parse } from "./model.mjs";
import { SMALLEST } from "./text.mjs";
import { drawPie } from "./pie.mjs";
import { drawSequence } from "./sequence.mjs";

/**
 * One source as { svg, title, text, icons, width, height, min }. Shown narrower than
 * min, its text would fall under 10 px. Throws when it cannot be drawn.
 */
export async function draw(source) {
  const model = await parse(source);
  const ids = new Set((model.nodes ?? model.actors ?? []).map((node) => node.id));
  for (const [id, name] of Object.entries(model.icons)) {
    if (!ids.has(id)) throw new Error(`"%% icon: ${id} ${name}" names a box that the diagram does not have`);
    if (name !== "note" && name !== "none" && !ICONS[name]) throw new Error(`no icon is called "${name}"; CONTRIBUTING.md says where the names are`);
  }
  for (const name of ["order", "beside"]) {
    const unknown = model[name].flat().find((id) => !ids.has(id));
    if (unknown !== undefined) throw new Error(`"%% ${name}:" names the box "${unknown}", which the diagram does not have`);
    if (model[name].length && model.kind !== "flow") throw new Error(`"%% ${name}:" is for flowcharts and state diagrams`);
  }
  const alone = model.beside.find(([a, b]) => !model.edges.some((e) => (e.from === a && e.to === b) || (e.from === b && e.to === a)));
  if (alone) throw new Error(`"%% beside:" needs a line between ${alone.join(" and ")}`);
  const words = describe(model);
  const svg = await { flow: drawFlow, sequence: drawSequence, pie: drawPie }[model.kind](model, words);
  const icons = [...new Set([...svg.matchAll(/href="@icons@\/([\w-]+)\.svg"/g)].map((m) => m[1]))].sort();
  const [width, height] = svg.match(/ width="(\d+)" height="(\d+)"/).slice(1).map(Number);
  return { svg, ...words, icons, width, height, min: Math.ceil(width * SMALLEST) };
}
