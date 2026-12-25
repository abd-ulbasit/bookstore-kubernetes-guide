# Contributing

Thanks for considering a contribution. This repo is a learning artifact, but
the same disciplines that keep production codebases healthy keep a teaching
codebase from rotting: small focused changes, runnable examples, CI as the
arbiter of truth.

## Quick orientation

- **Where to read first:** [`README.md`](README.md) for the lay of the land,
  then the [live site](https://k8s-guide.basit.engineer/)
  for the actual reading experience.
- **Where the design rationale lives:** [`docs/adr/`](docs/adr/) for the
  load-bearing decisions.
- **Where the CI is wired:** [`.github/workflows/`](.github/workflows/).
- **The rules every chapter and manifest follows:**
  [`docs/security-first-authoring.md`](docs/security-first-authoring.md). The
  guide is security-first. Every workload carries the hardened baseline from
  its first manifest, in a namespace that enforces `restricted`, and the
  security gates in that file's section 8 enforce it. Read it before you add
  a manifest or a chapter.

## Open in Codespaces

The fastest path to a working dev environment is the *Open in Codespaces*
badge in the README. Locally, a `python3 -m venv && pip install -r
requirements.txt` plus a `kubectl`/`helm`/`terraform`/`kind` install matching
the versions in `.devcontainer/devcontainer.json` is the manual equivalent.

## Workflow

1. **Open an issue first** for anything beyond a typo or a small wording
   tweak. Issues are how this project tracks intent.
2. **Branch off `main`.** Branch naming: `fix/short-name`,
   `feat/short-name`, `docs/short-name`.
3. **Write the change small.** One concern per PR. If you've touched more
   than three Parts, that's almost certainly two PRs.
4. **Run CI locally before pushing** to keep the feedback loop short:
   ```bash
   make build                 # draws the diagrams, indexes search, builds --strict
   make diagrams-test         # when you touched a diagram or tools/diagrams
   make reader-test           # start page numbers, search records, glossary marks
   make reader-test-site      # search, menu and meanings on ./site; needs Chrome
   make essentials-check      # when you added a chapter or changed a heading
   make essentials-test       # when you touched tools/essentials
   make essentials-test-site  # the short view on ./site; needs Chrome
   helm lint full-guide/examples/bookstore/helm/bookstore
   make gates-registry
   make gates-static SCOPE=05-security/02-pod-security.md   # your chapter
   ```
   `make build` needs Node 24, `make gates-static` needs Trivy, and
   `make gates-admission` needs a kind cluster. Every chapter and example tree
   fails CI on a violation, except Parts 16 and 17, which are outlines whose
   labs wait (`.github/security-gates-report-only.txt`).
5. **Open the PR**, fill in the template, link the issue.

## A lab a reader can start and check

`make lab-start CH=02.03` and `make lab-check CH=02.03` let a reader begin with
any chapter that has a file in
[`full-guide/examples/labs/`](full-guide/examples/labs/README.md). That page
describes the format under "Add a chapter". When you write or change a lab:

* **Write the chapter so that its own blocks are enough.** Name every file the
  reader must save, and show the command that applies it. The lab file points at
  the blocks and never repeats one.
* **Check behaviour before existence:** a request that is answered, and one
  that is not. A hint names what to look at, not the solution.
* **Say how to remove what the lab makes,** under `clean` and `undo`,
  cluster-wide objects and volumes included: another lab's start runs them on
  the same cluster.
* **One cluster per shape:** lab-start takes a cluster that has the lab's
  name, number of nodes and published ports. Two kind configs that agree in
  these must give the same node labels and taints.
* **Name one thing that breaks the result,** under `[proof]`, and the check that
  must then fail.
* **Prove it on a cluster:** `python3 .github/scripts/lab_proof.py 02.03`, or
  the `lab-commands` workflow of a draft pull request. Without a pull request,
  run it on a branch: `gh workflow run lab-commands.yml --ref BRANCH
  -f chapters="02.03 02.07"`. An empty input means every chapter.
* **Add the two short lines to the chapter:** near the top of the lab how to
  start here directly, and at its end how to check the work.

## Diagrams

Write a diagram as a ```` ```mermaid ```` block. GitHub shows it with Mermaid.
The site shows a drawing of it that [`tools/diagrams`](tools/diagrams/) makes
when the site is built. `make serve` draws an edited block again and reloads
the page. To draw without a site, run `make diagrams`.

* **Four kinds are drawn:** `flowchart`, `sequenceDiagram`,
  `stateDiagram-v2` and `pie`. Any other kind, and a block that does not
  parse, fails the build with its file and line.
* **The first line of a label is the title** and is bold. What follows a
  `<br/>` is detail. Keep the title short, and name the thing: `catalog Pod`.
  A label of one line with more than 46 characters is plain text.
* **Write a placeholder as `#lt;IMAGE#gt;`** in a flowchart or a state diagram.
  Mermaid takes `<IMAGE>` for an HTML tag and drops it, on GitHub too, so the
  build fails on it.
* **A question gets a frame of its own** when it is a `{diamond}`, or when it
  has two or more labelled answers and either ends with a question mark or
  offers yes and no.
* **Three or more arrows with the same words** that start or end at one box
  meet at the words, which are written once.
* **Colours and icons come from the title.** `StatefulSet`, `Redis` or
  `kubectl` get their icon, and a box that no rule knows gets none. Colours in
  `classDef` or `style` count only on GitHub. A dashed outline
  (`stroke-dasharray`) and a heavy one (`stroke-width` of 3 or more) are kept.
* **To set an icon yourself**, add a comment to the block. GitHub ignores it.

  ```text
  flowchart LR
      cache["session cache"] --> db["orders"]
      %% icon: cache redis
      %% icon: db none
  ```

  The first word is the id of the box, the second the name of the icon. The
  names are in `ICONS` in
  [`tools/diagrams/lib/icons.mjs`](tools/diagrams/lib/icons.mjs). `none` takes
  the icon away and the colour with it, and `note` draws the box as a remark.
* **To correct the order**, add a comment too. Without one, a drawing runs the
  way the arrows point.

  ```text
  %% order: apiserver nodes
  %% beside: statefulset service
  ```

  `order` puts the first box or subgraph before the next, also when the arrow
  between them points the other way. `beside` puts boxes that a line joins side
  by side in one row, or in one column when the drawing runs from left to
  right. Use them when a picture misleads, not for taste.
* **A box that holds a sentence is drawn as a note:** more than twelve words
  that end with a full stop, or a box whose id is `note`.
* **Check the text version.** Under each drawing, "Read this diagram as text"
  says the same in words. If it reads badly there, the labels are unclear.
* **Mind the width.** On a phone, and when a drawing is wider than the page, it
  scrolls sideways. Three or four boxes in a row fit.

An icon that is not there yet needs a line in `ICONS` and, if titles should
find it, one in the rules below it. A new source of icons also needs its
licence in [`tools/diagrams/NOTICE.md`](tools/diagrams/NOTICE.md).

## Search, start page, menu and meanings

These four live in [`tools/reader/`](tools/reader/). Why they work this way is
in [ADR 0013](docs/adr/0013-search-menu-and-meanings.md).

* **A new chapter** needs no entry in a menu file. Its number, its title and its
  folder place it. A new Part needs a `.pages` file with its title, a place in
  `full-guide/.pages`, a line on the start page and a section in
  `full-guide/contents.md`.
* **Hours are never typed.** The start page and Appendix E give one figure for
  a goal or a path, the "Estimated time" lines of its chapters added up. The
  longer figure, at the pace of Appendix G, stands under the goals and in
  `full-guide/how-to-use.md`. If you change a chapter's estimate, its length by
  a lot, or a path in Appendix E or G, run `make start-page`. CI fails while a
  page shows other numbers.
* **Search questions** are in
  [`tools/reader/search-questions.json`](tools/reader/search-questions.json).
  For a new chapter, add what a reader would type to find it. If a question
  fails, mend the ranking or the chapter. Do not change the question to fit.
  When readers use words that the right section has no reason to say, such as
  the full text of an error, add them for that section to
  [`tools/reader/search-terms.json`](tools/reader/search-terms.json).
* **A glossary term** is defined in Appendix B and nowhere else. The build marks
  its first use in every chapter except the ones that its last column names. If
  the term is also an ordinary word, or has a second meaning, give it a rule in
  `EVERYDAY`, `SENSE` or `NEVER` in
  [`tools/reader/meanings.py`](tools/reader/meanings.py).
* `make build` without Chrome is fine. Only `make reader-test-site` opens it.

## The short view of a chapter

A chapter has a switch, "Full | Essentials". Essentials closes the sections
that a first reading can skip and shortens long blocks. What closes is in
[`tools/essentials/data`](tools/essentials/data/), one file per Part, keyed by
the chapter's path under `full-guide`. Why it works this way is in
[ADR 0014](docs/adr/0014-a-short-view-of-a-chapter.md).

```json
{
  "02-networking/02-services.md": {
    "fold": [{"id": "further-reading", "why": "reading list"}],
    "self_test": [{"questions": "5 and 6", "needs": ["HEADING-ID"]}],
    "notes": [{"at": "HEADING-ID", "text": "One sentence, shown there."}],
    "note": "For authors. It is never shown."
  }
}
```

An id is the anchor of a heading, the part of its address after `#`.
`make essentials-check CH=02.02` lists a chapter's headings with their ids,
their words and which are closed. `self_test`, `notes` and `note` are optional.
`make essentials-check` checks the data without building the site, and the
build and CI fail on the same faults.

* **A new chapter** needs an entry in the file of its Part, at least
  `{"fold": []}`. A renamed chapter needs its key renamed.
* **A changed heading** has a new anchor, so change the id wherever the entry
  names it. The checker suggests the new one when it is close to the old.
* **Close** what a first reading can do without: the reading list, internals
  that the mental model already covers, a second lab, a comparison, a record of
  what was cited and not run.
* **Keep open** what the rest depends on: the threats and controls, a warning,
  and every step that saves a file, or makes or removes an object, that a later
  step in the open text uses. A chain of steps that need each other stays open
  or closes as a whole.
* **Close a section, not its parts.** A fold inside a fold is an error.
* **Read the short view once** (`make serve`, then the Essentials button). If a
  kept step shows the trace of a closed one, say so in a note at its heading.
* **If a self-test question needs a closed section,** name both in `self_test`.
  The short view then says so above the questions. A
  `needs` id is a section that closes or a heading inside one, and a note
  stands at a heading that stays in view.
* A chapter whose short view saves less than a tenth of the page has no switch.
  Its entry is still needed.

## How checks run

* **Open a pull request as a draft while the change is in progress.** A draft
  runs the checks that its changed files affect. The run summary lists what was
  skipped. Secret scanning, the docs build with its search and menu tests, the
  link checks and the gates' own tests run on every draft that starts their
  workflow.
* **Mark it ready once, when it is finished.** That runs the full set on the
  head to be merged. GitHub will not merge a draft. The draft's results stay
  on the pull request until the new runs start, so check that runs started after
  you marked it ready have appeared and finished before you merge.
* **A newer push cancels the older run** of the same pull request in the same
  state, draft or ready.
* **Group small changes** into one pull request where they share a concern.
* **A merge does not test the same tree twice.** On a push to main,
  security-gates skips its gates (not its own tests) if the merged pull
  request's head has the identical tree, already contained main, and passed a
  full run; the run summary links it. Any doubt runs everything, and every
  Monday everything runs.

The rules are in [`.github/scripts/ci_scope.py`](.github/scripts/ci_scope.py).
A path it does not know runs everything.

## What gets accepted

* **Bug fixes:** broken diagrams, dead links, wrong commands, version drift
  in cited tools.
* **Content corrections:** technical inaccuracies (always welcome — open
  with a citation when possible).
* **Chapter additions:** new chapters within the existing Part structure,
  if they fill a documented gap. **Don't** add chapters that duplicate
  existing content with a different framing — the guide's discipline is
  "deepen, don't duplicate."
* **Tooling improvements:** CI checks, validation scripts, the build
  pipeline.

## What gets pushed back

* **Restructuring of the Part skeleton** (Parts 00 to 20) without a
  discussion-issue first. The Part ordering is itself a load-bearing decision; restructuring
  it ripples through every cross-reference.
* **Single-PR rewrites of multiple chapters.** Even if the rewrite is
  better, the review surface is too large. The exception is a Part-wide
  change that the security-first design calls for, such as a baseline fix
  applied to every manifest, which a maintainer has asked for.
* **Tool-version bumps without a corresponding chapter update.** The text
  cites specific versions; CI enforces the count invariants. They have to
  move together.

## Reporting bugs / suggesting content

Open an issue using the templates in [`.github/ISSUE_TEMPLATE/`](.github/ISSUE_TEMPLATE/).
For sensitive matters (e.g., a real-secret leak you spotted), see
[`SECURITY.md`](SECURITY.md) instead — please don't open a public issue.

## Code of conduct

This project follows the [Contributor Covenant 2.1](https://www.contributor-covenant.org/version/2/1/code_of_conduct/)
informally. Be kind. Disagree on substance, not on people.
