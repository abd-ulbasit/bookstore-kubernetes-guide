# 0013: Search in small pieces, seven tabs, and the glossary in the text

* **Status:** Accepted
* **Date:** 2026-12-25
* **Deciders:** abd-ulbasit

## Context

The guide has 199 chapters, and a reader had three ways to find one. None
worked well. Measured on 2026-12-25:

* **Search** loaded one file with the full text of every page:
  `search_index.json`, 20.7 MB, 6.0 MB compressed. The browser fetched it on
  every first visit, before anybody searched. At 10 Mbit/s and 40 ms, the first
  results came 9.3 seconds after typing. "pod stuck pending" gave 251 results
  with a database replication runbook first. Of 62 questions with a known right
  chapter, 41 had it in the first three results.
* **The start page** was 25 screens long at 1440 by 900. The learning paths
  were only in an appendix.
* **The menu** had a tab per folder, named "00 foundations" and so on, cut off
  after Part 04.
* **The glossary** defines 798 terms, and no chapter used it.

## Decision

**We will make the search index in small pieces with Pagefind, group the Parts
under seven tabs, take the start page's numbers from the chapters, and show
glossary meanings in the text, all with one MkDocs hook in `tools/reader/`.**

1. **Search.** `records.py` cuts each page into one record per heading.
   Pagefind 1.6 makes the index from them when the site is built. Material
   still draws the box and the results. Only its worker is replaced, by
   `javascripts/search-worker.js`, which speaks the same messages. A title
   counts more than a heading, a heading more than text, text more than code,
   and a chapter more than an example file or a runbook. A term counts for the
   section that Appendix B names for it, by each of its names, and
   `search-terms.json` adds what readers type and the guide does not say. When
   few sections have every word, as with a pasted message, the ones with most
   of the words come too, and a result says which words it misses. The question
   of a self-test is in the index and its answer is not. The planted faults of the
   review exercise (`examples/services/unfamiliar`) are not either.
2. **Questions decide.** `search-questions.json` holds the questions, each with
   the chapter it should lead to. 62 for tuning and 30 held back were written
   before any tuning. A review of the first version added 18 of its own, of
   which 11 had the right chapter in the first three results, and 42 more were
   written after that. Six held-out questions moved to the tuning list when
   terms were added for them, and a later review added five to it, so it is now
   91 for tuning and 66 held back. CI
   asks them of every new index. It fails when fewer than 90 percent of the
   first or 85 percent of the second have the right chapter in the first three
   results.
3. **Menu.** `full-guide/.pages` lists the tabs. No address depends on it: an
   address is the folder and file of a page, and a test compares them.
   "Next" follows the numbers of the chapters, across tabs.
4. **Start page.** `full-guide/README.md` has two sentences, one start, five
   goals and a line per Part. The chapters of a goal are the ones that its path
   in Appendix E or G lists. The guide counted hours in two ways that lie far
   apart. A goal shows one of them, the sum of the chapters' "Estimated time"
   lines: a range such as "about 100 to 460 hours" does not help anybody plan.
   The other, the pace of Appendix G by length and labs, stands under the goals
   and, goal by goal, in `how-to-use.md`. `make start-page` writes the numbers,
   there and in both appendices, and CI checks them. What the page held before
   is in `how-to-use.md`, `contents.md`, `the-bookstore.md` and `about.md`, and
   the old anchors still lead there.
5. **Meanings.** Appendix B stays the only source. The build marks the first
   use of a term in a chapter, at most three under a heading and the rarer
   ones first. A mark is a link to the row in Appendix B, so it works without
   JavaScript, and the page carries only the definitions it uses. Words such as
   "service" or "drain" count only where `meanings.py` can tell that the
   Kubernetes meaning is meant. When it cannot, it marks nothing.

## Consequences

* **Good:** opening a page loads 5 KB for search instead of 6.0 MB. The first
  results come after about 0.9 seconds at 10 Mbit/s and 40 ms, with 0.4 MB
  loaded. All 91 questions of the tuning list and 59 of the 66 held back have
  the right chapter in the first three results. The second figure is the one to
  expect for a new question.
* **Good:** a reader who meets "PodDisruptionBudget" in Part 12 gets its
  meaning without leaving the page.
* **Bad:** a full build needs Node, for the index as well as for the diagrams
  ([ADR 0012](0012-diagrams-drawn-when-the-site-is-built.md)). Without the
  search indexer alone, `mkdocs build` works and search shows a link to the
  table of contents.
* **Bad:** the worker relies on Material's messages between page and worker,
  which are not a public interface. The hook fails the build if the worker's
  file name changes, and the browser tests fail if the messages do.
* **Bad:** marks are chosen by rules, so a wrong one can appear when a new text
  uses a term in another sense. The cure is a rule in `meanings.py`. In a random
  sample of 130 marks of the less common terms, two were wrong, and both have a
  rule now.
* **Bad:** a few held-out questions sit between the third and the fourth place.
  They cross with the order of the questions and with small changes to a
  chapter, which is why that list has the lower limit.
* **Follow-ups:** on a slow phone connection (1.6 Mbit/s, 150 ms) the first
  results take about 3 seconds. Browsers without `import()` in workers, such as
  Firefox before 114, get the link to the table of contents.

## Beside the diagram hook

`mkdocs.yml` loads two hooks, `tools/diagrams/hook.py` and then
`tools/reader/hook.py`. A drawing and its text version sit in one `<figure>`
with `data-search-exclude`. The search records leave such an element out, and
no term is marked inside a `figure` or an `svg`. Both rules have tests, on the
unit level and on the built site.

## Alternatives considered

* **Material's own search, made smaller.** Titles only: 160 KB compressed and
  74 percent of the 62 questions. With 300 characters per section: 819 KB and
  74 percent. The full text without code and examples: 3.7 MB and 63 percent.
  Each of them loads as a whole.
* **Pagefind with one record per page**, its usual form. 82 percent, and a
  result cannot name the section that answers.
* **Pagefind's own box.** It would replace the look, the shortcuts and the
  phone view that readers have now.
* **A hosted search service.** What readers type would leave the site.
* **Definitions as `abbr` titles**, which Material offers. They open only with a
  mouse, cannot hold a link, and mark every use of a word.

## References

* [`tools/reader/`](../../tools/reader/), with its tests in `test/`.
* [Pagefind: indexing with Node](https://pagefind.app/docs/node-api/),
  [ranking](https://pagefind.app/docs/ranking/) and
  [weighting](https://pagefind.app/docs/weighting/).
* [Material for MkDocs: site search](https://squidfunk.github.io/mkdocs-material/setup/setting-up-site-search/).
* [WCAG 2.2, content on hover or focus](https://www.w3.org/WAI/WCAG22/Understanding/content-on-hover-or-focus.html).
