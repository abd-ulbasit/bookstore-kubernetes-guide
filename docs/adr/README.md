# Architecture Decision Records

This directory captures the **load-bearing** technical decisions that shaped
the guide and the four example trees. Each ADR follows Michael Nygard's
classic format — **Status / Context / Decision / Consequences** — so the
*why* survives well after the conversation that produced it.

**When to write a new one?** When a decision will outlast the conversation it
came from, when reversing it would be expensive, or when a future reader
will inevitably ask *"why isn't this X?"* and we want a short answer to
point at.

## Index

| #    | Title | Status |
|------|-------|--------|
| [0001](0001-one-evolving-example-app.md) | One evolving Bookstore example across all chapters | Accepted |
| [0002](0002-multi-agent-fix-loop.md) | Multi-agent spec → plan → implement → review pipeline | Accepted |
| [0003](0003-mermaid-parse-validation-in-ci.md) | Real `mermaid.parse()` in CI over regex heuristics | Accepted, script replaced by 0012 |
| [0004](0004-s3-native-state-locking.md) | Native S3 state locking, not DynamoDB | Accepted |
| [0005](0005-restricted-psa-default-with-exceptions.md) | Restricted PSA everywhere, two documented privileged exceptions | Accepted |
| [0006](0006-uppercase-placeholder-convention.md) | `<UPPERCASE>` for every configurable value | Accepted |
| [0007](0007-helm-kustomize-render-counts-as-invariants.md) | Helm 49 / Kustomize 45-49-48 as hard CI invariants | Accepted |
| [0008](0008-state-per-environment-and-region.md) | One Terraform state per environment and per region | Proposed |
| [0009](0009-security-first-guide-and-gates.md) | Security-first guide, no unlearning, one exceptions registry, gates in CI | Accepted |
| [0010](0010-part-18-devsecops-practice.md) | Part 18, DevSecOps in practice, with attack-and-fix labs and runner labs | Accepted |
| [0011](0011-part-20-services.md) | Part 20, services behind the platform | Accepted |
| [0012](0012-diagrams-drawn-when-the-site-is-built.md) | Diagrams drawn when the site is built | Accepted |
| [0013](0013-search-menu-and-meanings.md) | Search in small pieces, seven tabs, and the glossary in the text | Accepted |
| [0014](0014-a-short-view-of-a-chapter.md) | A short view of a chapter, made from the full one | Accepted |

## Format

Each ADR is short on purpose — long enough to ground a future decision,
short enough that a senior engineer reads all of them in 15 minutes. See
[`_template.md`](_template.md) for the boilerplate. ADRs are the
authoritative record of design rationale in this repo — where more detail
is needed, it belongs in the ADR itself.

## Cross-reference

The build methodology that produced this guide (multi-agent
spec→plan→implement→review dispatch) is documented in [ADR 0002](0002-multi-agent-fix-loop.md);
the **live AWS smoke-test that surfaced the real bugs underlying several
of the decisions below** is documented in
[`../lessons-from-smoke-test.md`](../lessons-from-smoke-test.md).
