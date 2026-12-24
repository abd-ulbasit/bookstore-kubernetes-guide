# 0003 — Real `mermaid.parse()` in CI over regex heuristics

* **Status:** Accepted
* **Date:** 2026-05-21
* **Deciders:** abd-ulbasit
* **Changed by:** [0012](0012-diagrams-drawn-when-the-site-is-built.md), which
  replaces the script and the Mermaid that readers loaded

## Context

`mkdocs build --strict` does **not** validate Mermaid diagrams.
Mermaid runs in the reader's browser at view-time, so a syntactically
broken `\`\`\`mermaid` block compiles, ships, deploys to Pages, and only
surfaces as the "Syntax error in text" red overlay to the *reader*.

Our CI originally tried to catch this with a Python regex job that
checked: (a) the first word of each block is a valid header
(`flowchart`, `sequenceDiagram`, …), (b) `timeline` doesn't appear,
(c) no literal `\n` in node text. This heuristic missed 11 real syntax
errors that the user later reported via a screenshot — including `;`
parsed as a sequence-diagram statement terminator, `(` inside an
unquoted edge label, and `.` inside a dotted-edge label.

## Decision

We will validate every `\`\`\`mermaid` block in `full-guide/` by feeding
it to **Mermaid's own parser** (`mermaid.parse()` from the
`mermaid` npm package at the same version production renders
with; 10.9.1 when this was written, 10.9.8 since 2026-10-24), inside a jsdom shim so it runs headless in CI in seconds. The
script lives at `.github/scripts/validate-mermaid.mjs` and runs as a
required step in `.github/workflows/docs.yml` **before** `mkdocs
build`. A literal `\n` in a Mermaid block also hard-fails (it renders
as the text "\n", not a line break — well-known foot-gun).

## Consequences

* **Good:** Every push to `main` and every PR catches every syntax
  error the production renderer would catch, before deploy. Zero
  false-positives observed in the 139 blocks the guide currently has.
* **Good:** Adds ~10 s to the build (npm install of `mermaid` + `jsdom`,
  then a few hundred parses). Negligible.
* **Good:** Pinning to the exact production version means the
  CI-vs-production parser cannot diverge silently.
* **Bad:** Adds a Node.js dependency to a Python-tooled site. The
  `node_modules/` is gitignored and only ever installed in CI.
* **Bad:** Requires bumping the pinned mermaid version when MkDocs
  Material upgrades its bundled version. Manageable: one number in two
  places.
* **Follow-up:** Consider extending the same pattern to an ASCII-art
  alignment validator (the `│`-column-drift detector that surfaced 8
  misaligned diagrams in May 2026).

## Alternatives considered

* **Regex heuristics.** Tried first; missed 11 real bugs. Rejected.
* **Headless Chromium via puppeteer.** Heavier (~150 MB Chromium
  download), slower (~30 s startup), no benefit over the parse-only
  approach. Rejected.
* **Leave validation to MkDocs Material when it lands** *(future)*.
  Material may add a build-time Mermaid check eventually. Until it
  does, this is the cleanest local fix.

## References

* `.github/scripts/validate-mermaid.mjs` — the validator.
* `.github/workflows/docs.yml` — the CI wiring.
* Mermaid 10.9.x release notes for syntax quirks.

## Updates

* **2026-10-24.** Production and the validator moved together from
  10.9.1 to 10.9.8, a security patch release on the same line. 10.9.1
  was affected by GHSA-m4gq-x24j-jpmf (high, prototype pollution in the
  bundled DOMPurify, fixed in 10.9.3) and by eight more advisories
  (seven medium, one low) fixed in 10.9.4 to 10.9.8: GHSA-7rqq-prvp-x9jh,
  GHSA-87f9-hvmw-gh4p, GHSA-6m6c-36f7-fhxh, GHSA-ghcm-xqfw-q4vr,
  GHSA-xcj9-5m2h-648r, GHSA-2v8p-3f2j-5mp7, GHSA-6x64-9x62-f2gx and
  GHSA-c4c3-pg64-4m4v (GitHub advisory database, 2026-10-24). The validator's
  versions now come from `.github/scripts/package-lock.json`, so the two
  cannot drift silently.
* **2026-12-25.** The claim above was wrong: the site did not render
  with the version `mkdocs.yml` named. The mermaid2 plugin loaded 10.9.8, but
  Material did not use it, fetched `mermaid@11` from unpkg (11.17.2
  that day) and drew every diagram with that. So CI validated one version and
  readers got another, unpinned one. The mermaid2 plugin is gone. The site now
  serves the `mermaid.min.js` of the package the validator has locked, copied
  by `make site-mermaid`, and `docs.yml` fails if a page with a diagram does
  not load it. The locked version is 11.17.2, the one readers already had. All
  237 blocks parse with it. The same change stops labels from losing their
  `<br/>` line breaks, because the block is now escaped in the HTML.
* **2026-12-25, later.** [ADR 0012](0012-diagrams-drawn-when-the-site-is-built.md)
  goes further: every block is now parsed by Mermaid and drawn when the site is
  built, and readers load no Mermaid at all. `validate-mermaid.mjs` and
  `make site-mermaid` are gone. The rule of this record stands. A block is
  checked by Mermaid's own parser, a literal `\n` still fails, and CI checks
  with the version that makes what readers see.
