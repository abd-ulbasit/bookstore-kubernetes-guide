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
const place = (root, title) => {
  const c = box(root, title).querySelector(".c");
  return Object.fromEntries(["x", "y", "width", "height"].map((name) => [name, Number(c.getAttribute(name))]));
};
const lines = (element) => [...element.querySelectorAll("text")].map((t) => t.textContent);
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

  test("the kind of thing, not a word in its name", () => {
    const of = (title, shape = "rect") => pick(title.split("|"), shape).icon;
    assert.equal(of("ctrl-mgr (standby)"), "c-m");
    assert.equal(of("Container runtime (containerd)"), "containerd");
    assert.equal(of("ExternalSecret db-credentials"), "crd", "not a Secret");
    assert.equal(of("Job Pod"), "pod", "not a Job");
    assert.equal(of("node agent"), "ds", "not a Node");
    assert.equal(of("VolumeSnapshot"), "archive");
    assert.equal(of("NodeRepair", "cylinder"), "crd", "not a database");
    assert.equal(of("sessions", "cylinder"), "database");
    assert.equal(of("no queue: send under the lock"), null);
  });

  test("a person only for people", () => {
    const of = (title) => pick([title], "rect").icon;
    for (const person of ["User", "you", "platform-team operator", "Browser"]) assert.equal(of(person), "user", person);
    for (const program of ["gRPC client", "Client request", "writers", "Client"]) assert.equal(of(program), "app-window", program);
  });

  test("a list of different things gets no icon of one of them", () => {
    const of = (title) => pick([title], "rect").icon;
    assert.equal(of("storefront, catalog, orders, payments-worker"), "boxes");
    assert.equal(of("AWS LB Controller / GKE / AGIC"), "refresh-cw", "three clouds, no logo of one");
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

describe("text", () => {
  const drawn = async (label) => lines((await see(flow(`a["${label}"]`))).root).join(" ");

  test("signs that Markdown and Mermaid know are kept when they are only signs", async () => {
    assert.equal(await drawn("paths: app/catalog/**"), "paths: app/catalog/**");
    assert.equal(await drawn("kubectl exec pod -- sh"), "kubectl exec pod -- sh");
    assert.equal(await drawn("a **bold** word"), "a bold word");
    assert.equal(await drawn("syft #lt;IMAGE#gt;"), "syft <IMAGE>");
    assert.equal(await drawn("Gateway 51-<br/>(data)"), "Gateway 51- (data)");
  });

  test("a word in < > that Mermaid would drop is an error", async () => {
    await assert.rejects(draw(flow('a["syft <IMAGE> -o json"]')), /"<IMAGE>" is read as an HTML tag and gets lost; write #lt;IMAGE#gt;/);
    await assert.rejects(draw(flow("a -->|to <HOST>| b")), /"<HOST>"/);
    const { root } = await see("sequenceDiagram\n A->>B: GET /v2/<name>/manifests");
    assert.ok(lines(root).join("").includes("/v2/<name>/manifests"), "a sequence keeps it");
  });

  test("a command keeps its own line, an arrow stays with the word after it", async () => {
    const { root } = await see(flow('a["x"] --> note["no shell in it, so not exec sh<br/>kubectl debug --profile=restricted"]', 'a --> b["RoleBinding<br/>-> bookstore-platform-tenant-administrators"]'));
    assert.ok(lines(box(root, "no shell")).includes("kubectl debug --profile=restricted"));
    assert.ok(!lines(box(root, "RoleBinding")).includes("->"));
  });

  test("the items of a list start under each other", async () => {
    const { root } = await see(flow('a["It makes:<br/>- one policy<br/>- auth/kubernetes/role/with-a-very-long-name"]'));
    assert.deepEqual(lines(root), ["It makes:", "- one policy", "- auth/kubernetes/role/with-a-very-long-name"]);
    assert.equal(root.querySelectorAll("[text-anchor=middle]").length, 0);
    assert.equal(new Set([...root.querySelectorAll("text")].map((t) => t.getAttribute("x"))).size, 1);
  });
});

describe("drawings", () => {
  test("three lines with the same words say them once, two keep their own", async () => {
    const said = async (...links) => lines((await see(flow(...links))).root).filter((t) => t === "all pass").length;
    assert.equal(await said("a & b & c -->|all pass| d"), 1);
    assert.equal(await said("d -->|all pass| a & b & c"), 1);
    assert.equal(await said("a & b -->|all pass| d"), 2);
    assert.equal(await said("q{ok?} -->|all pass| a & b & c"), 3);
    const { root } = await see(flow("a & b & c -.->|all pass| d"));
    assert.equal(root.querySelectorAll("path.dash[stroke-dashoffset]").length, 3, "the dashes of the shared part are in step");
  });

  test("%% order: puts one box before another, also against an arrow", async () => {
    const source = flow('a["First"] --> b["Second"]');
    const plain = (await see(source)).root;
    assert.ok(place(plain, "First").x < place(plain, "Second").x);
    const turned = (await see(`${source}\n%% order: b a`)).root;
    assert.ok(place(turned, "First").x > place(turned, "Second").x);
    const [start, end] = turned.querySelector("path.e").getAttribute("d").match(/-?[\d.]+(?=,)/g).map(Number);
    assert.ok(start > end, "the arrow still runs from the first to the second");
    const free = (await see(flow('a["First"]', 'b["Second"]', "%% order: b a"))).root;
    assert.ok(place(free, "First").x > place(free, "Second").x);
    assert.equal(free.querySelectorAll("path.e").length, 0, "and it draws no line of its own");
  });

  test("%% beside: puts two boxes side by side", async () => {
    const source = flow('a["First"] --> b["Second"]', "b --> c");
    const { root } = await see(`${source}\n%% beside: a b`);
    const [a, b] = [place(root, "First"), place(root, "Second")];
    assert.ok(a.x < b.x + b.width && b.x < a.x + a.width, "in one column");
    assert.equal(root.querySelectorAll("path.e").length, 2);
  });

  test("such a comment about nothing is an error", async () => {
    await assert.rejects(draw(flow("a --> b", "%% order: a c")), /"%% order:" names the box "c"/);
    await assert.rejects(draw(flow("a --> b", "%% beside: a c")), /"%% beside:" names the box "c"/);
    await assert.rejects(draw(flow("a --> b --> c", "%% beside: a c")), /needs a line between a and c/);
    await assert.rejects(draw("sequenceDiagram\n A->>B: x\n %% order: A B"), /is for flowcharts and state diagrams/);
  });

  test("a box that asks is a question, whatever its shape", async () => {
    const { root } = await see(flow('a{{"Day-30 gate<br/>Could I do it?"}} -->|yes| b["go on"]', "a -->|no| c", 'd{"What changed?"} --> e["Only the tag?"] --> f["Step 1: Check<br/>is it real?"]'));
    const asks = (title) => box(root, title).classList.contains("r-ask");
    assert.deepEqual(["Day-30 gate", "go on", "What changed?", "Only the tag?", "Step 1"].map(asks), [true, false, true, true, false]);
  });

  test("the title of a group makes way for the lines", async () => {
    const { root } = await see(["flowchart TB", 'a --> b & c', 'subgraph g["The namespace of the team"]', "b", "c", "end"].join("\n"));
    const patch = root.querySelector(".gt").previousElementSibling;
    const [x, w] = ["x", "width"].map((name) => Number(patch.getAttribute(name)));
    for (const line of root.querySelectorAll("path.e")) {
      const [lx, ly] = line.getAttribute("d").match(/-?[\d.]+,-?[\d.]+/g).at(-1).split(",").map(Number);
      assert.ok(lx < x || lx > x + w || ly < Number(patch.getAttribute("y")), `the line at ${lx}`);
    }
  });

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

  test("a coloured part of a sequence is a frame without its colour", async () => {
    const { root, text } = await see("sequenceDiagram\n rect rgb(191, 223, 255)\n A->>B: one\n end");
    assert.equal(root.querySelectorAll(".f").length, 1);
    assert.ok(![...lines(root), ...text].some((t) => /rgb|rect/.test(t)));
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
