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

## Consequences

* **Good:** readers load no diagram library. In exchange a page with a diagram
  is larger, by 9.7 KB in the median (2.1 KB compressed), and one stylesheet
  and one script (5.0 KB together, compressed) come with the site.
* **Good:** tests read the drawings. No two boxes overlap, no text leaves its
  box, no line runs through the title of a group, and every label and every
  arrow of the source is there, on all 239 diagrams in every pull request that
  touches the guide.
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
