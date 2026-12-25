// Mermaid text in, plain data out. Mermaid is used only as the parser; nothing
// here draws. jsdom stands in for the browser that Mermaid expects.

import { JSDOM } from "jsdom";
import { rejoin } from "./text.mjs";

const dom = new JSDOM("<!doctype html><body></body>", { url: "http://localhost/" });
for (const key of ["window", "document", "Element", "HTMLElement", "SVGElement", "Node", "DOMParser", "navigator"]) {
  const value = key === "window" ? dom.window : dom.window[key];
  Object.defineProperty(globalThis, key, { value, writable: true, configurable: true });
}
const mermaid = (await import("mermaid")).default;
mermaid.initialize({ startOnLoad: false, securityLevel: "loose", htmlLabels: true });

const ENTITIES = { quot: '"', amp: "&", lt: "<", gt: ">", nbsp: " ", apos: "'" };

/** The tags that a label may have. They are taken out: the look is not the author's. */
const TAG = /<\/?(?:b|i|em|strong|code|small|sub|sup|u|span)(?:\s[^<>]*)?>/gi;

/** One label as clean lines of text: tags, Markdown marks and entities gone. */
export function labelLines(label) {
  return String(label ?? "")
    .split(/<br\s*\/?>|\n/i)
    .map((line) => line
      .replace(/ﬂ°°(\d+)¶ß/g, "#$1;").replace(/ﬂ°(\w+)¶ß/g, "#$1;") // Mermaid's own coding of #35; and #quot;
      .replace(TAG, "")
      .replace(/(?<![\w/*])\*\*([^\s*](?:[^*]*[^\s*])?)\*\*(?![\w/*])/g, "$1") // bold, not the glob app/**
      .replace(/`/g, "")
      .replace(/\[([^\][]+)\]\([^()\s]+\)/g, "$1") // a Markdown link keeps its words
      .replace(/#(\d+);|&#(\d+);/g, (_, a, b) => String.fromCodePoint(Number(a ?? b)))
      .replace(/[#&](quot|amp|lt|gt|nbsp|apos);/g, (_, name) => ENTITIES[name])
      .replace(/\s+/g, " ")
      .trim())
    .filter(Boolean);
}

/** `%% icon: node name` lines. */
export function iconOverrides(text) {
  const out = {};
  for (const [, id, name] of text.matchAll(/^[ \t]*%%[ \t]*icon:[ \t]*(\S+)[ \t]+(\S+)[ \t]*$/gm)) out[id] = name;
  return out;
}

/** `%% order: a b c` and `%% beside: a b c` lines, as pairs of neighbours. */
export function pairs(text, name) {
  return [...text.matchAll(new RegExp(`^[ \\t]*%%[ \\t]*${name}:[ \\t]*(\\S.*?)[ \\t]*$`, "gm"))].flatMap(([, ids]) => {
    const list = ids.split(/\s+/);
    return list.slice(1).map((id, i) => [list[i], id]);
  });
}

/** A title that was broken in mid-sentence to fit a box, made whole again. */
export function wholeTitle(lines, question) {
  const out = [...lines];
  while (out.length > 1) {
    const [title, next] = out;
    const open = title.split("(").length > title.split(")").length;
    const goesOn = /[/,+&]$|\w-$|\s(?:a|an|the|to|of|for|with|and|or|on|in|by|that|from|via)$/.test(title);
    const words = title.split(" ").length;
    const asks = question && !title.includes("?") && /^[a-z]/.test(next) &&
      (next.endsWith("?") ? words > 1 || title.includes("/") : words > 2 && out.some((l) => l.includes("?")));
    if (!open && !goesOn && !asks) break;
    out.splice(0, 2, /\S\/$/.test(title) || (/\w-$/.test(title) && /^\w/.test(next)) ? title + next : `${title} ${next}`);
  }
  return out;
}

const style = (n) => [...(n.cssStyles ?? []), ...(n.cssCompiledStyles ?? [])].join(";");

function flow(db, state) {
  const data = db.getData();
  const { edges } = data;
  // Mermaid lists the subgraphs of a flowchart from last to first; here an
  // outer one comes first, then what is in it, as in the source.
  // Around a note in a state diagram it puts a group of its own: left out.
  const groups = data.nodes.filter((n) => n.isGroup && n.shape !== "noteGroup");
  if (!state) groups.reverse();
  const within = (parent) => groups.filter((g) => (g.parentId ?? null) === parent).flatMap((g) => [g, ...within(g.id)]);
  const nodes = [...within(null), ...data.nodes.filter((n) => !n.isGroup)];
  const known = new Set(groups.map((g) => g.id));
  // A box that asks and has two or more answers is a question, whatever its shape.
  const answers = (id) => edges.filter((e) => e.start === id && e.label).map((e) => labelLines(e.label).join(" "));
  // So is a box that holds only a question and follows on another question.
  const isQuestion = (n) => n?.shape === "diamond" || n?.shape === "question";
  const follows = (n) => edges.some((e) => e.start === n.id) && edges.some((e) => e.end === n.id && isQuestion(data.nodes.find((m) => m.id === e.start)));
  const asks = (n) => isQuestion(n) || (answers(n.id).length > 1 &&
    (labelLines(n.label).some((l) => l.endsWith("?")) || ["yes", "no"].every((a) => answers(n.id).some((b) => b.toLowerCase().startsWith(a))))) ||
    (/^[^:.?]+\?$/.test(rejoin(labelLines(n.label)).join("|")) && follows(n));
  return {
    kind: "flow",
    state,
    dir: db.getDirection?.() ?? "TB",
    nodes: nodes.map((n) => ({
      id: n.id,
      // The start and the end of a state diagram have a name of Mermaid's, not a label.
      lines: /^state(Start|End)$/.test(n.shape) ? [] : wholeTitle(labelLines(Array.isArray(n.description) ? [n.label, ...n.description].join("\n") : n.label), asks(n)),
      shape: asks(n) ? "diamond" : n.shape,
      parent: known.has(n.parentId) ? n.parentId : null,
      group: Boolean(n.isGroup),
      dashed: /stroke-dasharray/.test(style(n)),
      heavy: /stroke-width:\s*[3-9]/.test(style(n)),
    })),
    edges: edges.map((e) => ({
      from: e.start,
      to: e.end,
      lines: labelLines(e.label),
      dashed: e.pattern === "dotted" || e.pattern === "dashed",
      thick: e.thickness === "thick",
      tail: end(e.arrowTypeStart),
      head: end(e.arrowTypeEnd),
    })),
  };
}
const end = (type) => (!type || type === "none" || type === "arrow_open" ? null : /cross/.test(type) ? "cross" : "arrow");

function sequence(db, text) {
  const actors = db.getActors();
  const T = db.LINETYPE;
  const OPEN = { [T.LOOP_START]: "loop", [T.ALT_START]: "alt", [T.OPT_START]: "opt", [T.PAR_START]: "par",
                 [T.CRITICAL_START]: "critical", [T.BREAK_START]: "break", [T.RECT_START]: "rect" };
  const NEXT = [T.ALT_ELSE, T.PAR_AND, T.CRITICAL_OPTION];
  const CLOSE = [T.LOOP_END, T.ALT_END, T.OPT_END, T.PAR_END, T.CRITICAL_END, T.BREAK_END, T.RECT_END];
  const DASHED = [T.DOTTED, T.DOTTED_CROSS, T.DOTTED_OPEN, T.DOTTED_POINT, T.BIDIRECTIONAL_DOTTED];
  const LINE = [T.SOLID, T.SOLID_CROSS, T.SOLID_OPEN, T.SOLID_POINT, T.BIDIRECTIONAL_SOLID, ...DASHED];
  const CROSS = [T.SOLID_CROSS, T.DOTTED_CROSS];
  const NONE = [T.SOLID_OPEN, T.DOTTED_OPEN];
  const BOTH = [T.BIDIRECTIONAL_SOLID, T.BIDIRECTIONAL_DOTTED];
  const events = [];
  for (const m of db.getMessages()) {
    const lines = labelLines(typeof m.message === "string" ? m.message : m.message?.text);
    if (m.type === T.NOTE) events.push({ type: "note", from: m.from, to: m.to ?? m.from, place: ["left", "right", "over"][m.placement] ?? "over", lines });
    // The words after `rect` are a colour, which is not the author's here.
    else if (m.type in OPEN) events.push({ type: "open", name: OPEN[m.type], lines: OPEN[m.type] === "rect" ? [] : lines });
    else if (NEXT.includes(m.type)) events.push({ type: "next", lines });
    else if (CLOSE.includes(m.type)) events.push({ type: "close" });
    else if (LINE.includes(m.type)) {
      events.push({ type: "message", from: m.from, to: m.to, lines, dashed: DASHED.includes(m.type),
                    head: CROSS.includes(m.type) ? "cross" : NONE.includes(m.type) ? null : "arrow",
                    tail: BOTH.includes(m.type) ? "arrow" : null });
    } else if (![T.AUTONUMBER, T.ACTIVE_START, T.ACTIVE_END].includes(m.type)) {
      throw new Error(`a sequence diagram line of type ${m.type} is not drawn yet: see tools/diagrams/lib/model.mjs`);
    }
  }
  if (/^\s*box\b/m.test(text)) throw new Error("`box` in a sequence diagram is not drawn yet");
  return {
    kind: "sequence",
    actors: [...db.getActorKeys()].map((id) => {
      const a = actors.get(id);
      return { id, lines: labelLines(a.description), person: a.type === "actor" };
    }),
    events,
  };
}

/** Parse one source. Throws Mermaid's own error when it does not parse. */
export async function parse(text) {
  if (text.includes("\\n")) throw new Error("a literal \\n in the text; use <br/> for a line break");
  const { type, db } = await mermaid.mermaidAPI.getDiagramFromText(text);
  // Here Mermaid reads <IMAGE> as an HTML tag and drops it without a word. In
  // the other kinds it is text.
  const lost = /^(?:flowchart|state)/.test(type) && /(?<!<)<\/?[A-Za-z][^<>\n]*>/.exec(text.replace(TAG, "").replace(/<br\s*\/?>/gi, " "));
  if (lost) throw new Error(`"${lost[0]}" is read as an HTML tag and gets lost; write #lt;${lost[0].slice(1, -1)}#gt;`);
  const common = { icons: iconOverrides(text), order: pairs(text, "order"), beside: pairs(text, "beside"), accTitle: db.getAccTitle?.() || "" };
  if (/^flowchart/.test(type)) return { ...flow(db, false), ...common };
  if (/^state/.test(type)) return { ...flow(db, true), ...common };
  if (type === "sequence") return { ...sequence(db, text), ...common };
  if (type === "pie") {
    return { kind: "pie", ...common, title: db.getDiagramTitle?.() || "",
             showData: Boolean(db.getShowData?.()),
             parts: [...db.getSections()].map(([name, value]) => ({ name: labelLines(name).join(" "), value })) };
  }
  throw new Error(`diagrams of type "${type}" are not drawn yet; use flowchart, sequenceDiagram, stateDiagram-v2 or pie`);
}
