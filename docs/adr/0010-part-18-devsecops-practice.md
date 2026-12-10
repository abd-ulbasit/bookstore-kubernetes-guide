# 0010: Part 18, DevSecOps in practice, with attack-and-fix labs and runner labs

* **Status:** Accepted
* **Date:** 2026-12-11
* **Deciders:** abd-ulbasit
* **Extends:** [0009](0009-security-first-guide-and-gates.md)

## Context

Part 05 teaches the controls: RBAC, Pod Security, the supply chain, secrets
at rest, kernel isolation, hardening, admission, audit and detection. Part
07 chapter 03 runs the scanners in a pipeline. A coverage check of the guide
against a roadmap of DevSecOps topics found that the controls are mostly
there and the layer around them is thin. The guide runs the tools, but says
little about how to rank their findings, how to run a security programme,
how to measure it, how to attack an application or a pipeline, or how to
write a detection from scratch.

Three constraints decide where that material can go.

* **The marker rule confines attacks to Part 05.** ADR 0009 allows an
  insecure-on-purpose block only in Part 05 labs and the capstone overlay,
  and the gates fail it anywhere else. A chapter that attacks a vulnerable
  service or a poisoned pipeline and then fixes it cannot live outside Part
  05 until the gate and the rule change.
* **Part 05 is closed and 07.03 is full.** Part 05 ends on its capstone, and
  07.03 already runs about 2,300 lines. Neither has room for a programme
  layer.
* **No clusters on a cloud account.** The no-cloud rule of ADR 0009 still
  holds for this work, and a GKE lab needs budgeted GCP credits that this
  work has not set aside, so there is no GKE lab either. A
  lab runs on kind, on the reader's machine or on a GitHub Actions runner,
  which costs nothing.

Chapter numbers are also a constraint. Existing chapters are linked from
across the guide and mkdocs has no redirect plugin, so no chapter can move.

## Decision

**We will add Part 18, "DevSecOps in practice", and allow the
insecure-on-purpose marker in its chapters under the Part 05 rules.** The
shape of the change:

1. **A new Part 18 in `full-guide/18-devsecops-practice/`.** Part 05 keeps
   the mechanism and the attack on the cluster. Part 18 owns the practice
   around it: method, programme, pipeline and application attacks. It links
   to Part 05 and to 07.03 and does not repeat them. Its README is the index
   and lists twelve planned chapters. Chapters arrive batch by batch, and
   each lab runs before its chapter is written, as section 5 of
   `docs/security-first-authoring.md` requires.

2. **The marker is allowed in Part 18 chapters, under exactly the Part 05
   rules.** The block opens with the `INSECURE ON PURPOSE` banner, sits
   under `<!-- gate: insecure-on-purpose -->`, and runs in a namespace the lab
   creates and labels, never `bookstore`, `default` or none. The check still
   runs both ways. `MARKER_CHAPTERS` in `static_gate.py` gains
   `18-devsecops-practice/`, and the admission gate inherits it because it
   applies the same marker policy.

3. **No existing chapter is renumbered.** New chapters planned for existing
   Parts take the next free numbers: 06.07, 10.07, 10.08, 11.11, 11.12,
   12.09 and 12.10. Every existing URL keeps working.

4. **Labs run on GitHub Actions runners by default.** `lab-on-runner.yml`
   gains one generic job, `lab-generic`, that runs any lab script under
   `full-guide/examples/security-lab/labs` by name, on a kind cluster built
   from `cluster-restricted-default.yaml` or on no cluster. It records the
   output, builds the transcript with `transcript.sh` and uploads it as the
   artifact `lab-<script>`. Its two free-text inputs are checked against
   strict patterns and every input reaches a step through `env:`. Nothing
   runs on a cloud account and no secret is read.

## Consequences

* **Good:** the practice and programme material has a home that does not
  stretch Part 05 or 07.03, and attack-and-fix chapters become legal there.
* **Good:** the Part 05 rule is unchanged for Part 05, and the gate change is
  one tuple entry with tests that mirror the Part 05 cases.
* **Good:** a new lab needs a script and one `gh workflow run`, not a new
  job. The transcript comes back in the evidence format.
* **Bad:** the guide has one more Part, and the table of contents, the
  mkdocs navigation and the enforced-gates list must learn about it. The
  skeleton lands first and the integration commit after each round does
  the shared files.
* **Bad:** the marker is now allowed in two places, so the line between the
  Part 05 attack and the Part 18 attack has to be held by review. The
  boundary rule in `docs/security-first-authoring.md` section 4 states it.
* **Bad:** the generic job records the same transcript header as the named
  jobs, which says "a kind cluster of N nodes". With `cluster: none` the
  header still names a cluster, so a chapter that runs without one says so in
  its own text.
* **Follow-ups:**
  * Add `18-devsecops-practice/` to `.github/security-gates-enforced.txt`
    once the Part holds a chapter whose lab has run.
  * Chapters that state the marker rule as "Part 05 only" change in the
    batch that owns them: 00.08 (lines 76, 245 and 532) and
    `examples/bookstore/THREAT-MODEL.md` (line 171).
  * Check the upstream facts each chapter relies on before it is written.
    The design lists them.

## Alternatives considered

* **Put the attack-and-fix chapters in Part 05 as 05.11 onward.** Part 05
  closes on its capstone, so chapters after it would break the arc.
* **Stretch 07.03 to absorb the pipeline material.** It already runs about
  2,300 lines.
* **Allow the marker in every Part.** That undoes the confinement ADR 0009
  made, and an insecure block in an early chapter is the habit the rewrite
  removed.
* **Renumber to make room.** Links into the old numbers would break, and
  mkdocs has no redirects.
* **Run the new labs on a cloud account.** Ruled out by the no-cloud rule.
  A runner gives 4 vCPU and 16 GiB of memory at no cost.

## References

* `docs/design/2026-12-11-devsecops-practice.md`: the design and the order of
  work.
* `docs/security-first-authoring.md`: sections 3, 4 and 5.
* `.github/scripts/gates/static_gate.py` and its tests in `test_gates.py`.
* `.github/workflows/lab-on-runner.yml` and
  `.github/scripts/lab-runner/transcript.sh`.
* [ADR 0009](0009-security-first-guide-and-gates.md), which this extends.
