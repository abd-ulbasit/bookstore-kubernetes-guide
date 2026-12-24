# About this guide

This is *The Bookstore Guide*, a hands-on Kubernetes learning resource that
takes a reader from container fundamentals to running multi-region
production platforms across 19 Parts and 199 chapters, anchored on one
evolving microservices application called *Bookstore*. Concepts compound
instead of resetting per topic: every chapter's hands-on section advances
the *same* app. Part 18 covers DevSecOps practice, Part 19 works on the
nodes and the control plane, and Part 20 writes, queries, speeds up and
reviews the Go services that run on the platform. Two more Parts, 16 and 17
on GKE, are outlines, parked until their labs have run.

## Author

Maintained by **[abd-ulbasit](https://github.com/abd-ulbasit)**. The guide
is the result of an unusually disciplined build pipeline: every Part went
through a spec → plan → implement → review cycle with separate reviewers
for spec compliance and code quality (see
[ADR 0002](https://github.com/abd-ulbasit/bookstore-kubernetes-guide/blob/main/docs/adr/0002-multi-agent-fix-loop.md)
for the methodology). The repo and the live site are both MIT-licensed and
open to contributions.

## What this guide is

- **Zero-to-production, and deep.** Assumes *no* prior Kubernetes knowledge.
  Internals are explained ("how it works under the hood"), not just "what
  to type." Containers are taught from first principles in Part 00.
- **One worked example throughout.** Every primitive is introduced because
  the Bookstore needs it next, then applied to it immediately. The example
  trees (`bookstore/`, `bookstore-platform/` with its `terraform/` and
  `terraform-account-baseline/` roots, plus `gke/` and `security-lab/`) are
  versions of the same application at different points along the arc, and
  the lab scripts and transcripts the chapters quote.
- **Security-first.** Every workload carries a hardened baseline (non-root,
  read-only root filesystem, no capabilities, a seccomp profile) from its
  first manifest ([01.01](01-core-workloads/01-pods.md) explains each field),
  in namespaces that enforce `restricted`. Each chapter has a Threats and
  controls table, and a control is shown working, for example a request that
  is denied, or labelled as cited and not run. CI gates enforce the baseline;
  see
  [`docs/security-first-authoring.md`](https://github.com/abd-ulbasit/bookstore-kubernetes-guide/blob/main/docs/security-first-authoring.md).
- **Locally reproducible, free.** Parts 00–13 run on a local **kind**
  cluster with only open-source tooling. Parts 14–15 add a
  Terraform tree that was [live-smoke-tested on AWS EKS](https://github.com/abd-ulbasit/bookstore-kubernetes-guide/blob/main/docs/lessons-from-smoke-test.md)
  for ~$0.20: every cost-bearing variable defaults to off. Each chapter has
  `In production:` notes on how a managed cloud (EKS, GKE, AKS) differs from
  the local cluster.
- **Diagrams everywhere.** Mermaid for architecture, flow and lifecycle, ASCII
  for quick inline structure.
- **Cited, never copied.** Each chapter ends with a specific citation into the
  reference library plus the official docs URL.

## Who it's for

Anyone comfortable with the command line and basic Linux/HTTP who wants a
single, coherent path from "what is a container?" to "I can run, deliver, and
operate a multi-service app in production".

> **This guide is standalone.** Everything you need is inside `full-guide/`. It
> is intentionally not linked to the other `.md` files in the repository, which
> are separate notes.

## What this guide isn't

- A cheat sheet. (Cheat-sheet content lives in
  [Appendix A](appendix/A-kubectl-cheatsheet.md); the guide as a whole is
  about durable mental models.)
- An opinion-free survey of every CNCF project. The guide opinionatedly
  picks **one** tool per concern and explains the trade-offs. The reader
  who wants a comparison shop should look elsewhere.
- A static snapshot. CI enforces hard invariants on every push: manifest
  counts, diagrams that draw, Terraform shape, leak-scan, link-check. The
  guide rots if it isn't actively maintained. The gates are how I notice.

## How to engage

- **Reading questions / clarifications:** [GitHub Discussions](https://github.com/abd-ulbasit/bookstore-kubernetes-guide/discussions)
- **Bug reports / corrections:** [GitHub Issues](https://github.com/abd-ulbasit/bookstore-kubernetes-guide/issues)
- **Security findings:** see [`SECURITY.md`](https://github.com/abd-ulbasit/bookstore-kubernetes-guide/blob/main/SECURITY.md)
- **Contributing:** see [`CONTRIBUTING.md`](https://github.com/abd-ulbasit/bookstore-kubernetes-guide/blob/main/CONTRIBUTING.md)

## Acknowledgements

Built on the shoulders of the Kubernetes / CNCF / HashiCorp / AWS / Mermaid
/ MkDocs Material communities, all of whom publish documentation that this
guide cites heavily and depends on. The methodology side draws on Michael
Nygard's *Documenting Architecture Decisions* (the ADR format used in
[`docs/adr/`](https://github.com/abd-ulbasit/bookstore-kubernetes-guide/tree/main/docs/adr)).
