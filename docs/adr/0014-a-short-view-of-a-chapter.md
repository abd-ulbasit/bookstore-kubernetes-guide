# 0014: A short view of a chapter, made from the full one

* **Status:** Accepted
* **Date:** 2026-12-25
* **Deciders:** abd-ulbasit

## Context

Many chapters are very long. Measured in Chrome at 1440 by 900 on
2026-12-25, the median chapter page is about 33,600 px tall, which is 37
screens. A first reading does not need all of it: the internals, the reading
list, a second lab or the record of what was cited and not run can wait. But
that text is wanted later, and links from other chapters and from search lead
into it.

## Decision

**We will keep one text and give each chapter a switch, "Full | Essentials".
Essentials closes sections and shortens long blocks. Nothing is deleted.**

1. **What closes is data, not Markdown.** One file per Part in
   [`tools/essentials/data`](../../tools/essentials/data/) names the headings
   by their anchors, with a reason for each. A section closes up to the next
   heading of the same or a higher level.
2. **A checker holds the rules.** It fails on a chapter without an entry, an
   entry without a chapter, an unknown id, a fold inside a fold and a folded
   title. It renders the chapters with the settings of `mkdocs.yml`, so it
   needs no site, and the hook applies the same rules to the built pages.
3. **The hook adds, and takes nothing away.** Full is the default. Without
   JavaScript, and in Full, the page shows what it showed before. A closed
   section has `hidden="until-found"`, so that the browser's find-in-page can
   look into it where the browser supports that.
4. **The choice is kept in the browser**, in `localStorage`, for all chapters,
   and a small script beside the switch applies it before the text is painted.
   Nothing else is kept: no record of what was read or opened.
5. **What points into a closed part opens it:** a link, an address with a
   hash, a search result, the list of the page's headings. A link to a part
   that is closed here carries a small mark.
6. **Long blocks** show their first 14 lines if they are commands and their
   first 10 if not, unless that would hide four lines or fewer. The copy button
   copies the whole block. Drawings are never shortened.
7. **The switch appears only where it saves something:** at least a tenth of
   the page, by an estimate of its height made at build time.
8. **One figure for one thing.** "Full" shows the reading minutes of the
   chapter's "Estimated time" line. "Essentials" shows that figure times the
   share of words that stay, rounded to 5 minutes.
9. **A glossary term** marked in a closed section is marked again where it
   first stands in the text that stays, in Essentials only. These marks are
   not held to three under a heading
   ([ADR 0013](0013-search-menu-and-meanings.md)).
10. **A self-test names what it needs.** Above its questions, Essentials says
    which of them need a closed section. Where answers break the list into
    pieces that each start at 1, the questions are counted on, in Essentials
    only.
11. **Headings no longer end in "(Mermaid)" or "(ASCII)"** on the site, its
    list of headings and its search results. Readers see drawings, not Mermaid.
    The Markdown and every anchor stay as they were.

## Consequences

* **Good:** 196 of 199 chapters have the switch. In the median of those, the
  page at 1440 px goes from about 34,300 px to about 19,700 px.
* **Good:** one text to correct. Addresses, anchors and the search index's
  records stay, apart from the two endings in titles.
* **Good:** the other three chapters have no switch and nothing on them closes.
* **Bad:** every new chapter needs an entry, and a renamed heading needs its
  id changed in the data. The checker says which.
* **Bad:** someone has to judge what a first reading needs, and the checker
  cannot. A step that stays may depend on one that closed. Such a place needs a
  note, and only a reader of the lab will find it.
* **Bad:** a browser without `hidden="until-found"` does not find text in a
  closed section. Switching to Full does.
* **Bad:** the times are estimates from word counts. Nobody has timed readers.
  Where the short view closes little, both buttons can show the same minutes.
* **Bad:** a page with the switch is larger, by about 0.75 KB compressed in the
  median. A new stylesheet and script come with the site (about 4.7 KB
  compressed together; the script only on chapters with the switch).
* **Follow-ups:** the 10 percent rule rests on an estimate of heights, within 3
  points of what Chrome measured on 2026-12-25. A large change of the site's
  type would need the estimate checked again.

## Alternatives considered

* **A second, shorter text per chapter.** Two texts drift apart, and every fix
  is made twice.
* **A second page per chapter.** Twice the addresses, and search results and
  links would have to choose between them.
* **`<details>` around the sections in the Markdown.** The full chapter would
  change for every reader and on GitHub, and everything would be closed without
  JavaScript.
* **Cut the page in the reader's browser only.** The page would be painted
  whole and then jump, and the build could not tell which chapters have enough
  to close.
* **Markers in the Markdown instead of data files.** They would show up in
  diffs of the text and could not carry a reason.

## References

* [`tools/essentials`](../../tools/essentials/), its tests in `test/`, and the
  section on the short view in [`CONTRIBUTING.md`](../../CONTRIBUTING.md).
* [HTML: the `hidden` attribute](https://html.spec.whatwg.org/multipage/interaction.html#the-hidden-attribute).
