// A pie chart becomes bars: lengths are easier to compare than angles, and
// every value is written next to its bar. The pale track is the whole pie.

import { SIZE, width, widest } from "./text.mjs";
import { rect, svg, text } from "./svg.mjs";

const BAR = 420;

export function drawPie(model, words) {
  const total = model.parts.reduce((sum, p) => sum + p.value, 0) || 1;
  const label = (p) => {
    const share = `${Math.round(p.value / total * 1000) / 10}%`;
    return model.showData ? `${p.value} (${share})` : share;
  };
  let y = 6;
  let s = "";
  if (model.title) {
    s += text([model.title], 6, y, { size: SIZE.title, weight: 700, cls: "t" });
    y += 34;
  }
  for (const part of model.parts) {
    s += text([part.name], 6, y, { size: SIZE.detail, cls: "t" });
    y += 22;
    const w = Math.max(2, part.value / total * BAR);
    s += rect("track", { x: 6, y, w: BAR, h: 18 }, 5) + rect("bars", { x: 6, y, w, h: 18 }, 5) +
      text([label(part)], BAR + 18, y, { size: SIZE.detail, line: 18, weight: 700, cls: "t" });
    y += 36;
  }
  const w = Math.max(BAR + 18 + widest(model.parts.map(label), SIZE.detail, 700), width(model.title, SIZE.title, 700),
    widest(model.parts.map((p) => p.name), SIZE.detail)) + 12;
  return svg(s, w, y - 8, words);
}
