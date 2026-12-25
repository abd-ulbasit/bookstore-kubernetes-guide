# 0012: Diagrams drawn when the site is built

* **Status:** Accepted
* **Date:** 2026-12-25
* **Deciders:** abd-ulbasit
* **Changes:** [0003](0003-mermaid-parse-validation-in-ci.md)

## Context

The guide has 239 Mermaid diagrams on 187 pages. Until now the reader's
browser drew them. That had costs:

* Each page with a diagram loaded `mermaid.min.js`: 3.6 MB, 989 KB compressed.
* Mermaid's own look is hard to change. Material draws the diagrams inside a
  closed shadow root, so the site's stylesheet could not reach them, and a
  script had to patch the colours of sequence diagrams.
* A wide diagram was shrunk until it fitted, and on a phone its text was too
  small to read.
* No diagram had a description for a screen reader, and a reader without
  JavaScript got the Mermaid source.
* CI could check that a block parses, but not how the drawing looks.

The source has to stay Mermaid. The repository is meant to be read on GitHub
too, and GitHub draws these blocks.

## Decision

**We will draw every diagram when the site is built, with our own small
program, and put the drawings into the pages.**

1. **The Markdown stays Mermaid.** GitHub draws the fences as before. What only
   our program needs, such as an icon or the order of two boxes, goes into a
   Mermaid comment, which GitHub ignores.
2. **[`tools/diagrams`](../../tools/diagrams/) draws them.** Mermaid 11.17.2 is
   used only as the parser. elkjs finds the places of boxes and lines. The
   program writes the SVG itself, in one look, "Cards": a colour for the role
   of a box, an icon, a bold title and quieter detail. Text is measured with
   the Roboto that the site loads, so that a box fits its words.
3. **The drawings are inline SVG, and one stylesheet colours them.** The same
   drawing serves light, dark and paper. The colours are in
   `full-guide/stylesheets/diagrams.css`.
4. **An MkDocs hook puts them in.** A drawing is named by the SHA-256 of its
   source. The hook looks it up, and a missing one fails the build. Drawings
   are not committed.
5. **A block that cannot be drawn is an error**, with its file and line, and so
   is a placeholder like `<IMAGE>` in a flowchart, which Mermaid drops without
   a word. This replaces the parse check of ADR 0003. Flowcharts, sequence
   diagrams, state diagrams and pies are drawn, which is all that the guide
   uses.
6. **Every drawing has its text.** A title and a description for screen
   readers, and the same facts under "Read this diagram as text". Both are
   made from the parsed diagram, so they cannot drift from it.
7. **JavaScript only adds.** One small file without dependencies adds the
   buttons to enlarge a drawing, to walk through a sequence, and to let dots
   run along the lines. Without it the drawing and its text are complete.
8. **Icons are files of the site.** The Kubernetes icons are vendored from
   kubernetes/community with their commit, the logos come from npm packages,
   and [`NOTICE.md`](../../tools/diagrams/NOTICE.md) names sources and
   licences. A box that no rule knows gets no icon, and an author can set one
   with a comment in the block.

The npm manifest moves from `.github/scripts` to `tools/diagrams`. Dependabot
could not update it in its old place: from 2026-11-09 on, every npm run ended
with "The request contains invalid or unauthorized changes". Others report the
same for manifests under `.github/`
([dependabot-core issue 15721](https://github.com/dependabot/dependabot-core/issues/15721)).
GitHub does not document it, so this is what we observed, not a known rule.

### The fonts come from the site (added 2026-12-25)

A drawing is as wide as its words are in Roboto. The site used to take Roboto
and Roboto Mono from Google Fonts, and where a browser blocked that host, the
wider system font put long labels about 2 px over the edge of their cards
(measured on 11.15).

**The site serves both fonts itself.** `theme.font` is `false`, and the hook
copies the woff2 files of `@fontsource/roboto` and `@fontsource/roboto-mono`
from the locked install into `assets/fonts/`, with one `@font-face` per style,
weight and character set, so that a browser downloads only what a page shows.
The styles are the ones Google served: Roboto 300, 400 and 700 and Roboto Mono
400 and 700, each upright and italic, with `font-display: fallback`. No font
file is committed.

Every page of the guide (not `404.html`) preloads Roboto 400 and 700 (Latin),
which every page shows. Measured in headless Chrome, median of five loads at
10 Mbit/s and 40 ms, on the start page, 01.01, 11.15 and 12.09 at 1440 and 390
px: without the preload a page shifts by up to about 0.022 when these fonts
arrive (layout shift, 11.15 at 1440 px); with it, the shift is 0.0000 in all
eight cases, and the first paint is up to about 90 ms later.

Before and after, the eight cases of the same pages, light and dark, have the
same page heights. No heading, paragraph, list item, table cell, code block,
menu link or diagram label moves or grows by more than 0.16 px, and at most
0.14% of the pixels of the first screen differ. Google sends Chrome one
variable file per style, and the packages hold one file per weight. A first
visit moves 6 KB more of fonts and their stylesheet on the start page at 1440
px and 16 to 54 KB less on the other pages and widths. GitHub Pages lets a
file be cached for ten minutes, after which the browser asks for each font
again and is answered "not modified" (about 215 bytes each); Google's font
files were cached for a year.

Tests: no page or stylesheet of the built site names a Google font host, and
with every other host refused the fonts load and the labels on 11.15 stay
inside their cards.

## Consequences

* **Good:** readers load no diagram library. In exchange a page with a diagram
  is larger, by 9.7 KB in the median (2.1 KB compressed), and one stylesheet
  and one script (5.0 KB together, compressed) come with the site.
* **Good:** tests read the drawings. No two boxes overlap, no text leaves its
  box, no line runs through the title of a group, and every label and every
  arrow of the source is there, on all 239 diagrams in every pull request that
  touches the guide.
* **Good:** a reader's browser asks Google nothing for the fonts, and a
  blocked host no longer changes how a drawing fits.
* **Good:** text never falls under 10 px. A drawing that is too wide scrolls
  inside its own box.
* **Bad:** we own a drawing program, with rules for layout, icons and
  descriptions. A kind of diagram that it does not know needs code first.
* **Bad:** the layout program does not know what a diagram means. In 14
  diagrams an author's comment had to say what comes first, or what stands side
  by side.
* **Bad:** the site and GitHub show the same diagram in two looks. An author
  has to check the one on the site too.
* **Bad:** the parser is read through functions of Mermaid that are not a
  public API. A new major version may need changes, so Dependabot does not
  offer it.
* **Bad:** building the site needs Node 24. Drawing all diagrams took
  16 seconds on an Apple M1 Pro; later runs draw only what changed.
* **Follow-ups:** 22 drawings are wider than the text column on a laptop and
  scroll there. The concept map in appendix F is by far the widest
  and would read better as several diagrams. It was split into 17 later the
  same day.

## Alternatives considered

* **Keep Mermaid in the browser.** The costs above, on every page view.
* **Mermaid's own command line tool.** It needs a headless browser in every
  build and gives Mermaid's look.
* **Another diagram language, or drawings by hand.** GitHub would show source
  code or a picture that no one can edit in the Markdown.
* **Commit the drawings.** Every change of a label or of the look would put
  hundreds of generated files into the diff.

## References

* [`tools/diagrams`](../../tools/diagrams/), its tests in `test/`, and the
  section on diagrams in [`CONTRIBUTING.md`](../../CONTRIBUTING.md).
* `.github/workflows/docs.yml`: draw, test, build, and count the drawings.
* [Eclipse Layout Kernel, layered algorithm](https://eclipse.dev/elk/reference/algorithms/org-eclipse-elk-layered.html).
