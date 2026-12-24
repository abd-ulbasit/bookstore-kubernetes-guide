// The rules of the tool, on small diagrams.

import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { describe, test } from "node:test";
import { fileURLToPath } from "node:url";
import { JSDOM } from "jsdom";
import { draw } from "../lib/draw.mjs";
import { findFences } from "../lib/fences.mjs";
import { ICONS, KUBERNETES, ROLES, RULES, drawing, iconFile, pick } from "../lib/icons.mjs";
import { missing } from "../lib/text.mjs";

const HERE = path.dirname(fileURLToPath(import.meta.url));
const xml = new (new JSDOM("").window.DOMParser)();
const flow = (...lines) => ["flowchart LR", ...lines].join("\n");
const see = async (source) => {
  const result = await draw(source);
  return { ...result, root: xml.parseFromString(result.svg, "image/svg+xml").documentElement };
};
const box = (root, title) => [...root.querySelectorAll("g.n")].find((g) => g.textContent.startsWith(title));
const icon = (g) => g.querySelector("image")?.getAttribute("href") ?? (g.querySelector(".glyph") ? "glyph" : null);

describe("fences", () => {
  const texts = (markdown) => findFences(markdown).map((f) => [f.line, f.text]);

  test("in the page, in a list, in a quote, in an admonition", () => {
    assert.deepEqual(texts("```mermaid\npie\n```"), [[1, "pie"]]);
    assert.deepEqual(texts("- a\n\n    ```mermaid\n    pie\n      \"a\" : 1\n    ```\n"), [[3, "pie\n  \"a\" : 1"]]);
    assert.deepEqual(texts("> ```mermaid\n> pie\n> ```\n"), [[1, "pie"]]);
    assert.deepEqual(texts('!!! note "x"\n    ```mermaid\n    pie\n    ```\n'), [[2, "pie"]]);
  });

  test("not in other code, and not when it is never closed", () => {
    assert.deepEqual(texts("````text\n```mermaid\npie\n```\n````\n"), []);
    assert.deepEqual(texts("text\n\n    ```mermaid\n    pie\n    ```\n"), []);
    assert.deepEqual(texts("```mermaid\npie\n"), []);
    assert.deepEqual(texts("```bash\n```\n```mermaid\npie\n```\n"), [[3, "pie"]]);
  });
});

describe("icons", () => {
  test("every icon that a rule names exists, and every icon can be drawn", () => {
    for (const { icon: name, role } of RULES) {
      assert.ok(ICONS[name], `a rule names "${name}", which is not in ICONS`);
      assert.ok(ROLES.includes(role), `a rule names the role "${role}"`);
    }
    for (const name of Object.keys(ICONS)) {
      const { kind, body } = drawing(name); // throws when the package does not have it
      const svg = kind === "glyph" ? `<svg xmlns="http://www.w3.org/2000/svg">${body}</svg>` : iconFile(name);
      const root = xml.parseFromString(svg, "image/svg+xml").documentElement;
      assert.equal(root.localName, "svg", name);
      assert.ok(root.children.length, `"${name}" is empty`);
      assert.ok(!root.querySelector("script, foreignObject") && !/\bon\w+=|href="(?!#)/.test(svg), `"${name}" is not a plain drawing`);
    }
    const vendored = fs.readdirSync(KUBERNETES).filter((f) => f.endsWith(".svg")).map((f) => `k8s:${f.slice(0, -4)}`);
    assert.deepEqual(vendored.filter((source) => !Object.values(ICONS).includes(source)), []);
  });

  test("whole words, the title first, and none rather than a wrong one", () => {
    const of = (...lines) => pick(lines, "rect").icon;
    assert.equal(of("kube-apiserver"), "api");
    assert.equal(of("catalog Pods :8080"), "pod");
    assert.equal(of("StatefulSet postgres"), "sts");
    assert.equal(of("Postgres", "in a StatefulSet"), "postgres");
    assert.equal(of("podcast player"), null);
    assert.equal(of("Secretary"), null);
    assert.equal(of("tripod"), null);
    assert.equal(of("restart the Pod"), null, "an action is not a Pod");
    assert.equal(of("something else", "with a Pod and a Secret in it"), null);
  });

  test("the author can set an icon, take it away, or ask for a note", async () => {
    const source = flow('a["kube-apiserver"] --> b["something"]');
    const before = (await see(source)).root;
    assert.equal(icon(box(before, "kube-apiserver")), "@icons@/api.svg");
    assert.equal(icon(box(before, "something")), null);
    const after = await see(`${source}\n%% icon: a none\n  %% icon: b redis`);
    assert.equal(icon(box(after.root, "kube-apiserver")), null);
    assert.equal(icon(box(after.root, "something")), "@icons@/redis.svg");
    assert.deepEqual(after.icons, ["redis"]);
    const note = (await see(`${source}\n%% icon: b note`)).root;
    assert.ok(box(note, "something").classList.contains("note"));
  });

  test("an unknown box or icon in such a comment is an error", async () => {
    await assert.rejects(draw(flow("a --> b", "%% icon: c redis")), /names a box that the diagram does not have/);
    await assert.rejects(draw(flow("a --> b", "%% icon: a rediss")), /no icon is called "rediss"/);
  });
});

describe("drawings", () => {
  test("a long group title is wrapped, not cut", async () => {
    const title = "A group with a title that is very much longer than the one small box that is inside it";
    const { root } = await see(flow(`subgraph g["${title}"]`, "a", "end"));
    const lines = [...root.querySelectorAll(".gt text")].map((t) => t.textContent);
    assert.ok(lines.length > 1);
    assert.equal(lines.join(" "), title);
  });

  test("a sentence is drawn as a note, without an icon", async () => {
    const { root } = await see(flow('a["Pod"] --- n["Every Pod gets its own address, and no two Pods of a cluster ever share one."]'));
    assert.ok(box(root, "Every Pod").classList.contains("note"));
    assert.equal(icon(box(root, "Every Pod")), null);
  });

  test("a pie is bars with their values", async () => {
    const { root, text } = await see('pie title Memory\n  "used" : 3\n  "free" : 1');
    const words = [...root.querySelectorAll("text")].map((t) => t.textContent).join(" ");
    for (const word of ["Memory", "used", "free", "75%", "25%"]) assert.ok(words.includes(word), `${word} in: ${words}`);
    const [used, free] = [...root.querySelectorAll(".bars")].map((r) => Number(r.getAttribute("width")));
    const whole = Number(root.querySelector(".track").getAttribute("width"));
    assert.deepEqual([used / whole, free / whole], [0.75, 0.25]);
    assert.deepEqual(text, ["used: 75%.", "free: 25%."]);
  });

  test("a state diagram has cards, a start, an end and a note", async () => {
    const { root, text } = await see("stateDiagram-v2\n [*] --> Pending: accepted\n Pending --> [*]\n note right of Pending\n  Not yet on a node.\n end note");
    assert.ok(box(root, "Pending").querySelector("rect.c"));
    assert.equal(root.querySelectorAll(".dot").length >= 1 && root.querySelectorAll(".ring").length, 1);
    assert.ok(box(root, "Not yet on a node.").classList.contains("note"));
    assert.ok(text.includes("Start to Pending: accepted."));
  });

  test("the steps of a sequence are groups of their own, in order", async () => {
    const { root } = await see("sequenceDiagram\n A->>B: one\n Note over A: two\n B-->>A: three");
    assert.deepEqual([...root.querySelectorAll(".s")].map((s) => [...s.querySelectorAll("text:not(.count)")].map((t) => t.textContent).join(" ")),
      ["one", "two", "three"]);
  });

  test("text from a source cannot become markup", async () => {
    const { svg } = await see(flow('a["x < y & z #lt;script#gt;alert(1)#lt;/script#gt;"]'));
    assert.ok(!/<script/.test(svg));
    assert.ok(svg.includes("&lt;script&gt;"));
  });

  test("every character has a width of its own, or is known to be missing from Roboto", () => {
    assert.deepEqual(missing("Aa 0 ≥ — … é"), []);
    assert.deepEqual(missing("→"), ["→"]);
  });
});

describe("draw.mjs", () => {
  const run = (pages) => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), "draw-"));
    try {
      fs.mkdirSync(path.join(dir, "docs"));
      for (const [name, text] of Object.entries(pages)) fs.writeFileSync(path.join(dir, "docs", name), text);
      const { status, stdout, stderr } = spawnSync(process.execPath,
        [path.join(HERE, "../draw.mjs"), "docs", "out"], { cwd: dir, encoding: "utf8" });
      return { status, stdout, stderr, files: fs.readdirSync(path.join(dir, "out")) };
    } finally {
      fs.rmSync(dir, { recursive: true, force: true });
    }
  };

  test("draws what it can and fails with file and line for the rest", () => {
    const { status, stderr, files } = run({
      "good.md": "```mermaid\nflowchart LR\n  a --> b\n```\n",
      "bad.md": "# Title\n\n```mermaid\nflowchart LR\n  a --> \n```\n",
      "gantt.md": "text\n\n```mermaid\ngantt\n  title x\n```\n",
    });
    assert.equal(status, 1);
    assert.match(stderr, /^docs\/bad\.md:3: Parse error/m);
    assert.match(stderr, /^docs\/gantt\.md:3: diagrams of type "gantt" are not drawn yet/m);
    assert.equal(files.filter((f) => /^[0-9a-f]{64}\.svg$/.test(f)).length, 1);
  });

  test("ends well when everything is drawn", () => {
    const { status, stderr } = run({ "good.md": "```mermaid\nflowchart LR\n  a --> b\n```\n" });
    assert.equal(stderr, "");
    assert.equal(status, 0);
  });
});
