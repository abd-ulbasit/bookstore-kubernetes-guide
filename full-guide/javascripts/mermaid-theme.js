/* Material draws diagrams inside a closed shadow root, so a stylesheet of the
 * site cannot reach them; it can only pass CSS through mermaid.initialize().
 * Material's CSS misses three parts of a sequence diagram, which then keep
 * Mermaid's own colours: the title of a second branch (`else`, `and`) is black,
 * also on a dark page, the lifelines are purple, and the arrowheads and the
 * cross of a lost message are dark grey.
 * This adds the missing rules to whatever Material passes. */
(() => {
  if (typeof mermaid === "undefined") return; // no vendored copy: see overrides/main.html
  const extra = `
    .sectionTitle, .sectionTitle > tspan { fill: var(--md-mermaid-sequence-loop-fg-color); }
    .actor-line { stroke: var(--md-mermaid-sequence-actor-line-color); }
    [id$="arrowhead"] path { fill: var(--md-mermaid-sequence-message-line-color); stroke: none; }
    [id$="crosshead"] path { stroke: var(--md-mermaid-sequence-message-line-color); }
  `;
  const initialize = mermaid.initialize;
  mermaid.initialize = (config = {}) =>
    initialize.call(mermaid, { ...config, themeCSS: (config.themeCSS || "") + extra });
})();
