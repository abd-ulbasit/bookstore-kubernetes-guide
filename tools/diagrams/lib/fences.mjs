// Finds the ```mermaid fences of a page, the way pymdownx.superfences does.
//
// The site is built by MkDocs, so the only source text that matters is the one
// superfences hands to the hook. This file follows its rules: fences of three
// or more ` or ~, nested in lists (4 spaces) and quotes (>), dedented, tabs
// expanded to 4. test_hook.py compares the two on every page of the guide.

import { createHash } from "node:crypto";
import fs from "node:fs";
import path from "node:path";

const START =
  /^(?<fence>~{3,}|`{3,})(?:[ ]*\.?(?<lang>[\w#.+-]+)(?=[ ]|$))?(?:[ ]*\{(?<attrs>.*)\}|(?<options>(?:[ ]*[a-zA-Z]\w*(?:=(?:"[^"]*"|'[^']*'))?(?=[ ]|$))+)|(?<other>(?:[ ]*\S+(?=[ ]|$))+))?[ ]*$/u;
const OPTION = /([a-zA-Z]\w*)(?:=(["'])(.*?)\2)?/g;
const HIGHLIGHT = {
  hl_lines: /^\d+(?:-\d+)?(?:[ ]+\d+(?:-\d+)?)*$/,
  linenums: /^\d+(?:[ ]+\d+)?(?:[ ]+\d+)?/,
  title: /^/,
  title_mode: /^/,
};
// What can hold an indented block: a list item, an admonition or a tab, a
// footnote. Anything else indented by four spaces is a code block.
const CONTAINER = /^ {0,3}(?:[*+-]|\d+\.)[ ]|^(?:!!!|\?\?\?\+?|===[!+]*)[ ]|^\[\^[^\]]+\]:/;

export const sha256 = (text) => createHash("sha256").update(text, "utf8").digest("hex");

/** Python's str.expandtabs(4) for one line. */
function expandTabs(line) {
  if (!line.includes("\t")) return line;
  let out = "";
  let column = 0;
  for (const c of line) {
    const width = c === "\t" ? 4 - (column % 4) : 1;
    out += c === "\t" ? " ".repeat(width) : c;
    column += width;
  }
  return out;
}

/** The kind of a fence header: "mermaid", "code", or null when it opens none. */
function kind(m) {
  const { lang, attrs, options, other } = m.groups;
  if (other !== undefined) return null;
  if (attrs !== undefined) {
    const first = /(?:^|[ ])\.([^ =}]+)/.exec(attrs)?.[1];
    return (lang ?? first) === "mermaid" ? "mermaid" : "code";
  }
  if (options === undefined) return lang === "mermaid" ? "mermaid" : "code";
  // A title or line numbers make it a code block; an unknown option, no fence.
  for (const [, key, , value] of options.matchAll(OPTION)) {
    if (!HIGHLIGHT[key]?.test(value ?? key)) return null;
  }
  return "code";
}

/** Is a fence behind this many spaces in a list, or just indented code? */
function inContainer(lines, index, prefix) {
  let indent = prefix.length - (prefix.lastIndexOf(">") + 1);
  const quote = prefix.lastIndexOf(">") + 1;
  if (quote) indent -= 1; // "> " belongs to the quote
  if (indent < 4) return true;
  for (let i = index - 1; i >= 0; i--) {
    const line = lines[i].slice(quote ? quote + 1 : 0);
    if (!line.trim()) continue;
    const own = line.length - line.trimStart().length;
    if (own >= indent) continue;
    if (CONTAINER.test(line.slice(Math.floor(own / 4) * 4))) {
      indent = Math.floor(own / 4) * 4;
      if (indent < 4) return true;
    } else if (own < 4) {
      return false;
    }
  }
  return false;
}

/** Every mermaid fence of one Markdown text: { line, text }, line from 1. */
export function findFences(markdown) {
  const front = /^---[ \t]*\n[\s\S]*?\n(?:\.{3}|-{3})[ \t]*\n/.exec(markdown);
  let text = markdown.replace(/^\uFEFF/, "").replace(/\r\n?/g, "\n");
  if (front) text = "\n".repeat(front[0].split("\n").length - 1) + text.slice(front[0].length);
  const lines = text.split("\n").map((l) => expandTabs(l).replace(/^ +$/, ""));

  const found = [];
  let open = null;
  for (const [i, line] of lines.entries()) {
    if (!open) {
      const prefix = /^[> ]*/.exec(line)[0];
      const m = START.exec(line.slice(prefix.length));
      const type = m && kind(m);
      if (type) {
        open = { type, line: i + 1, prefix, quotes: prefix.split(">").length - 1, code: [], blank: false,
                 end: new RegExp(`^${m.groups.fence}[ ]*$`) };
      }
      continue;
    }
    let n = 0;
    while (n < open.prefix.length && (line[n] === ">" || line[n] === " ")) n++;
    const ws = line.slice(0, n);
    const content = line.slice(n);
    const quotes = ws.split(">").length - 1;
    if (quotes > open.quotes) {
      open = null; // a deeper quote ends it
    } else if (open.quotes ? content === "" : (ws + content).trim() === "") {
      open.code.push(line);
      open.blank = true;
    } else if (n < open.prefix.length || (open.blank && quotes < open.quotes)) {
      open = null; // not indented enough, or the quote has ended
    } else if (open.end.test(content)) {
      if (open.type === "mermaid" && inContainer(lines, open.line - 1, open.prefix)) {
        found.push({ line: open.line, text: open.code.map((l) => l.slice(open.prefix.length)).join("\n") });
      }
      open = null;
    } else {
      open.code.push(line);
      open.blank = false;
    }
  }
  return found;
}

/** Every Markdown file below a directory, in a fixed order. */
export function markdownFiles(root) {
  const out = [];
  for (const entry of fs.readdirSync(root, { withFileTypes: true })) {
    const full = path.join(root, entry.name);
    if (entry.isDirectory()) out.push(...markdownFiles(full));
    else if (entry.name.endsWith(".md")) out.push(full);
  }
  return out.sort((a, b) => (a < b ? -1 : 1));
}

/** Every fence below a directory: { file, line, text, id }. */
export function allFences(root) {
  return markdownFiles(root).flatMap((file) =>
    findFences(fs.readFileSync(file, "utf8")).map((f) => ({ file, ...f, id: sha256(f.text) })));
}
