# Part 18: DevSecOps in practice

[Part 05](../05-security/) teaches the controls: RBAC, Pod Security, the
supply chain, secrets at rest, kernel isolation, hardening, admission, audit
and detection. [Chapter 07.03](../07-delivery/03-cicd-pipeline.md) assembles
them into a delivery pipeline. Both run the tools. Neither says much about
the work around the tools: how to rank what they find, how to run a security
programme and show it is working, how an attacker goes after an application
or a pipeline, and how to write a detection when no rule exists yet.

Part 18 is that layer. It is for people working in Kubernetes, DevSecOps and
platform engineering roles, who have a cluster with the controls on and now
have to run it: decide which finding to fix first, keep a threat model from
going stale, measure whether the programme is improving, and prove that a
fix closes the hole it was written for.

## How it relates to Part 05 and 07.03

Part 05 owns the mechanism and the attack on the cluster. Part 18 owns the
practice around it: the method, the programme, and the attacks on a pipeline
or an application. A Part 18 chapter links to the Part 05 chapter or to
07.03 for the control itself and does not teach it again. If you want to know
how admission control works, read 05.07. If you want to know how to roll a
policy out from a warning to a block without breaking a team, read 18.02.

Part 18 chapters may carry the insecure-on-purpose marker, under exactly the
rules of Part 05. The insecure block runs in a namespace its own lab creates
and labels, never in `bookstore` or `default`, and the gates check it both
ways. The reasoning is in ADR 0010
(`docs/adr/0010-part-18-devsecops-practice.md` in the repository).

## The rule for this Part

Part 18 follows the rule of Parts 16 and 17: **no chapter is written before
its lab has run, and every command in it is pasted from a terminal that
executed it.** Chapters arrive batch by batch, so the list below is a plan
and not yet a set of files. Until a chapter exists it is named in plain text
and not linked.

The labs run on kind, on your machine or on a GitHub Actions runner, and
nothing in this Part needs a cloud account. The runner path is the default.
The workflow `lab-on-runner.yml` has a generic job that runs a lab script on
a kind cluster and uploads the transcript, and a chapter's header gives the
run URL. Run labs only against clusters and repositories you own.

## Chapter plan

Each line gives the number, the title and what the chapter is for. A chapter
is linked once its file exists, and named in plain text until then.

- **18.01 Threat modelling as a method.** Data flow diagrams, STRIDE, attack
  trees and risk scoring, then a model of a new service built from a blank
  page and kept current as code.
- **18.02 The DevSecOps lifecycle and operating model.** Which control sits at
  each stage, defence in depth on one threat, guardrail versus gate,
  champions, and exceptions with an approver.
- **18.03 Maturity, drivers and metrics.** A maturity scorecard of the
  Bookstore platform, why regulation is asking now, and the few metrics worth
  tracking.
- **18.04 Vulnerability management at scale.** Ranking findings by exploit
  likelihood and exposure, remediation windows enforced in a pipeline, and a
  rescan of what is already published.
- **18.05 Dependency attacks and update automation.** Typosquatting,
  dependency confusion and install-script malware, then automated updates with
  a policy for what merges unattended.
- **18.06 Application security for platform engineers.** Vulnerability
  classes reproduced, fixed and rescanned, SSRF as a path to the kube-API, and
  a static analysis gate that blocks only new findings.
- **18.07 API security and DAST beyond baseline.** Broken object-level
  authorisation and token flaws attacked and fixed on a lab-only service,
  plus authenticated scans and fuzzing in CI.
- **18.08 The pipeline as a target.** The CI/CD risk list mapped to the
  controls already in place, poisoned pipeline execution exploited and fixed,
  and runner egress blocked.
- **18.09 Runners and repository governance on Kubernetes.** Ephemeral
  runners on a cluster, why a Docker socket breaks isolation, and
  organisation and repository policy kept as code.
- **[18.10 Secrets practice: the developer side and leak
  response](10-secrets-practice-and-leak-response.md).** Push protection and
  history sweeps, a leak runbook that revokes first, and
  build-time secrets that stay out of image layers.
- **18.11 Posture and compliance as code.** Benchmark scans as a CI gate,
  policy reports kept as evidence, and a recurring evidence bundle mapped to
  a control framework.
- **18.12 Detection engineering and response drills.** A runtime rule written
  from scratch and unit tested, detections mapped to attacker techniques, and
  a timed game day that measures detection and response.

## Prerequisites

A working kind cluster from
[chapter 00.07](../00-foundations/07-local-cluster-setup.md) helps for the
chapters that use one, and Docker for the ones that build images. The runner
labs need only a GitHub account and a fork of this repository. Chapters name
the tools and versions they ran, taken from the terminal that ran them, so
this page names none.
