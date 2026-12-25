// The contrast that full-guide/stylesheets/diagrams.css promises, in light
// and in dark (WCAG 2: 4.5:1 for text, 3:1 for lines and icons).

import assert from "node:assert/strict";
import fs from "node:fs";
import { test } from "node:test";
import { ROLES } from "../lib/icons.mjs";

const css = fs.readFileSync(new URL("../../../full-guide/stylesheets/diagrams.css", import.meta.url), "utf8");
const colours = (part) => Object.fromEntries([...part.matchAll(/--dg-([\w-]+): (#[0-9a-f]{6});/g)].map((m) => [m[1], m[2]]));
const [first, second] = css.split("@media screen {");
const light = colours(first);
const dark = { ...light, ...colours(second.split("/* 2.")[0]) };

const rgb = (hex) => [1, 3, 5].map((i) => parseInt(hex.slice(i, i + 2), 16));
const luminance = (colour) => {
  const [r, g, b] = colour.map((c) => (c / 255 <= 0.04045 ? c / 255 / 12.92 : ((c / 255 + 0.055) / 1.055) ** 2.4));
  return 0.2126 * r + 0.7152 * g + 0.0722 * b;
};
const contrast = (a, b) => {
  const [high, low] = [luminance(a), luminance(b)].sort((x, y) => y - x);
  return (high + 0.05) / (low + 0.05);
};
const mix = (over, under, share) => over.map((c, i) => c * share + under[i] * (1 - share));
const tint = Number(/\.tint \{[^}]*fill-opacity: (\.\d+)/.exec(css)[1]);
const passed = Number(/\.dg-walk \.s\.on \{ opacity: (\.\d+)/.exec(css)[1]);

const PLACES = ["bg", "group-0", "group-1", "group-2"];
const TEXT = { text: ["card", "note", ...PLACES], detail: ["card", ...PLACES], label: PLACES, "group-text": PLACES,
               accent: PLACES, "on-accent": ["accent"] };
const LINES = { edge: [...PLACES, "card"], "group-line": PLACES, control: ["group-0"] };

for (const [scheme, c] of Object.entries({ light, dark })) {
  test(`contrast in ${scheme}`, () => {
    const low = [];
    const check = (name, under, ratio, least) => {
      assert.ok(ratio, `${name} on ${under}`);
      if (ratio < least) low.push(`${name} on ${under}: ${ratio.toFixed(2)}, needs ${least}`);
    };
    const on = (table, least) => {
      for (const [name, places] of Object.entries(table)) {
        for (const place of places) check(name, place, contrast(rgb(c[name]), rgb(c[place])), least);
      }
    };
    on(TEXT, 4.5);
    on(LINES, 3);
    // A step that a walk through a sequence has passed is see-through.
    for (const place of PLACES) {
      const under = rgb(c[place]);
      const seen = (name) => mix(rgb(c[name]), under, passed);
      for (const name of ["text", "detail", "accent"]) check(`passed ${name}`, place, contrast(seen(name), under), 4.5);
      check("passed number", place, contrast(seen("on-accent"), seen("accent")), 4.5);
      check("passed note", place, contrast(seen("text"), seen("note")), 4.5);
      check("passed edge", place, contrast(seen("edge"), under), 3);
    }
    for (const role of [...ROLES, "ask"]) {
      const colour = rgb(c[role]);
      check(role, "card", contrast(colour, rgb(c.card)), 3);
      check(role, "its tint", contrast(colour, mix(colour, rgb(c.card), tint)), 3);
    }
    assert.deepEqual(low, []);
  });
}

test("both schemes set the same colours", () => {
  assert.deepEqual(Object.keys(colours(second.split("/* 2.")[0])), Object.keys(light));
});
