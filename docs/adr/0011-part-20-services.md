# 0011: Part 20, services behind the platform

* **Status:** Accepted
* **Date:** 2026-12-23
* **Deciders:** abd-ulbasit
* **Extends:** [0009](0009-security-first-guide-and-gates.md)

## Context

Parts 00 to 19 teach how to run services. They say little about how to write
the service that runs: its deadlines and connection pools, whether its writes
stay correct, why its queries are slow, how to make it faster, and how to
review a change to it. A platform or backend engineer who owns Go code on the
cluster needs both.

Parts 02, 06, 08, 11, 13, 15 and 18 each touch a piece of this from the side
of the platform. Their chapters are long already, and each is about something
else. The original Bookstore services are quoted across the guide, so
rewriting them to show these faults would change those chapters too.

## Decision

**We will add Part 20, "Services behind the platform", in
`full-guide/20-services-behind-the-platform/`.**

1. **It owns the service code and its queries**: a Go service under load,
   correct writes, PostgreSQL from the query side, a streaming service,
   performance work, review of code you did not write, and the consumer side
   of a message pipeline. Its README lists its seven chapters.

2. **It leaves the rest to the chapters that have it**, and links to them: Go
   basics for controllers (11.02), retries and deadlines between services
   (02.08), the outbox (13.06), locks and online schema change (15.07),
   Postgres operation (08.07), API attacks (18.07), secure code review gates
   (18.06), profile collection (06.03) and load tests (06.06).

3. **Its code is separate.** Each chapter has one small Go module under
   `full-guide/examples/services/<name>/`, unless it extends an earlier one.
   The original Bookstore services stay as they are.

4. **Each lab runs before its chapter is written**, as section 5 of
   `docs/security-first-authoring.md` requires. No existing chapter is
   renumbered.

## Consequences

* **Good:** the code and query material has one home, and no existing chapter
  grows to hold it.
* **Good:** broken starting code lives in its own modules, so the Bookstore
  that other chapters quote does not move.
* **Bad:** the guide has one more Part and more Go modules to build, test and
  scan.
* **Follow-ups:**
  * Done: `20-services-behind-the-platform/` is in
    `.github/security-gates-enforced.txt`, added by the pull request that
    landed 20.01, the first chapter with a manifest.

## Alternatives considered

* **Longer chapters in the existing Parts.** It would split one subject
  across seven Parts and stretch chapters that are long already.
* **Grow the original Bookstore services.** Other chapters quote them.
* **Renumber so the Part sits earlier.** Links into the old numbers would
  break, and mkdocs has no redirects.

## References

* `full-guide/20-services-behind-the-platform/README.md`
* `docs/security-first-authoring.md`: sections 5 and 7.
