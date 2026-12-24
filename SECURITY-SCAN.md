# Security Scan Baseline

**Last hand-verified:** 2026-12-23 (sections 1 and 2) and 2026-10-31
(sections 0, 7 and 8). Older entries carry their own dates.
**Scanned by:** [`security-scan.yml`](.github/workflows/security-scan.yml)
(weekly, and on pushes to `main` and pull requests that touch the examples,
`.trivyignore.yaml`, the workflow or its counts script);
[`security-gates.yml`](.github/workflows/security-gates.yml) (every pull
request that touches `full-guide/` or the gates);
[`bookstore-pipeline-check.yml`](.github/workflows/bookstore-pipeline-check.yml)
(the services' pipeline, plus one control per scanner);
[`secret-scan.yml`](.github/workflows/secret-scan.yml) (the full git history).
**Local-equivalent commands:** `make scan-trivy scan-terraform scan-go scan-secrets` for the scanners, `make gates-test gates-static gates-registry gates-admission` for the gates.
**Scanner versions in CI:** Trivy v0.76.1 (trivy-action's `version:` input; Dependabot bumps the action's SHA but not this input, so it is bumped by hand, and `security-gates.yml` carries its own copy with a SHA-256), govulncheck v1.9.0, gitleaks v8.30.1. The pipeline's scanners are pinned by digest in [`ci/scan.sh`](full-guide/examples/bookstore/ci/scan.sh). For Trivy, use v0.76.1 or later locally (v0.70.0, the action's own default, is affected by GHSA-mcj4-mphf-j9ff and GHSA-q3fv-x8vg-qqm4).

This document is the **hand-written triage** of what the security scanners
say about the repo: which findings are real, which are accepted, and why. It
is not generated and it carries no live counts. The
[Security tab](https://github.com/abd-ulbasit/bookstore-kubernetes-guide/security/code-scanning)
is the live list of what needs action, and each run of `security-scan.yml`
keeps the complete Trivy results as artifacts (section 1, "What is shown
where"). Every number below is a point-in-time measurement with its date. Read
it for shape, not as a tally.

**The list of what is accepted lives in two files, not here.** Section 0 says
which, and what CI checks about them. This page keeps the reasoning.

A core honesty principle: **finding count is not security**. Each finding is
either *real and tracked*, *accepted with a written reason and an expiry
date*, or *a false positive against something the guide shows on purpose*.

> **2026-10-31. This page was rewritten around the registry.** The
> security-first rewrite (ADR [0009](docs/adr/0009-security-first-guide-and-gates.md))
> moved every acceptance into a machine-checked registry, so this page stopped
> being the list. Things it said that were no longer true, now corrected:
>
> * **Platform RBAC: "~70" findings.** The Security tab showed 12 open alerts
>   for `platform-base/01-rbac.yaml` on `main` that day.
> * **Backstage ConfigMap.** It named the wrong chapter and said the file holds
>   "an inline OIDC client secret". The file is
>   `bookstore-platform/backstage/app-config.yaml`, the chapter is 13.11, and
>   every secret key in it is an `${ENV_VAR}` reference.
> * **"Permissive examples are flagged as teaching artifacts."** Principle 1
>   in section 4 let any chapter show a root Pod or a wildcard role. The guide
>   no longer does: an insecure example is allowed only in a Part 05 lab,
>   behind a marker, in a namespace the lab creates (section 4).
> * **"A clean scan on a project this size would be a red flag."** Removed
>   from section 5. A clean report means the scanner was pointed at the
>   right place, and section 6 says where each one is blind.
>
> The `runAsNonRoot` result and its count of 49 Pod specs were checked on
> 2026-10-31 (section 1.3 has the current check).
>
> **2026-07-27. The earlier version of this page was materially wrong, and so
> was the scanner.** Three claims were false: that the workflow regenerated
> this file (it never had such a step), that there were 4 Go-module
> vulnerabilities (there were 91 open Go/CVE alerts), and that a `runAsNonRoot`
> item had been "filed as an action item" (no such issue existed). The root
> cause of the undercount was a **scanner blind spot**: the govulncheck job
> built its path as `full-guide/examples/bookstore-platform/app/<service>`, so
> it only ever scanned the Platform v2 tree. `examples/bookstore/`, the
> canonical tree Parts 02 to 08 tell readers to run, was never scanned, and
> had drifted onto `pgx v5.7.5`, carrying
> [GO-2026-5004](https://pkg.go.dev/vuln/GO-2026-5004) (SQL injection via
> placeholder confusion), reachable from `loadBooks`. `make scan-go` had the
> same hardcoded path, so local runs agreed with CI, and both were wrong. Both
> now **discover** modules instead of listing them. The affected modules were
> bumped; see section 1.1.

---

## 0) The registry: where every accepted exception lives

Two files hold every exception the guide makes. Nothing is accepted in prose
alone, and an exception that is not in a file is not an exception.

| File | Holds | Each entry has |
|---|---|---|
| [`security/namespace-exceptions.yaml`](security/namespace-exceptions.yaml) | a namespace labelled above `restricted` (Pod Security `baseline` or `privileged`) | `namespace`, `level`, `reason`, `upstream`, `chapter`, `expires` |
| [`.trivyignore.yaml`](.trivyignore.yaml) | a scanner finding the guide accepts | `id`, `paths`, `statement`, `expired_at` |

**What CI checks, in both directions** (gate G5, `make gates-registry`, the
`registry` job of `security-gates.yml`):

* every `pod-security.kubernetes.io/{enforce,audit,warn}` label set to
  `baseline` or `privileged`, in a chapter or an example tree, has an entry at
  that level, and every entry is still in use;
* every scanner entry still matches a finding when Trivy runs without the
  ignore file, so a fixed finding leaves a stale entry that fails the build (a
  `GO-` entry is govulncheck's, and its job makes this check: section 3);
* every entry has a reason and a date that is still ahead and no more than 12
  months out;
* an inline `trivy:ignore` comment, or any other Trivy ignore file, is a
  failure. The registry is the only place to accept a finding.

Trivy v0.76.1 does not load `.trivyignore.yaml` on its own and marks the
feature experimental. So `make gates-static` reads the file itself, drops a
finding only for a sound and unexpired entry, and an unsound entry grants
nothing. The `trivy` job in `security-scan.yml` hands the file to Trivy, so an
accepted finding leaves the Security tab (section 1, "What is shown where").
Trivy applies the dates and the globs but does not judge whether an entry is
sound; the registry gate does that.

**To accept a finding or a namespace:** add the entry with its reason and
citation, put the explanation in the chapter that owns it, and give it a date
no more than 12 months out. When the date comes, either fix it or renew it
with a fresh reason.

### 0.1) Namespaces above `restricted`

The list is [`security/namespace-exceptions.yaml`](security/namespace-exceptions.yaml).
Each entry names the namespace, the Pod Security level it needs, the reason,
the chapter that explains it, the upstream source and an expiry within 12
months. This page does not copy the entries, because a copy drifts: the
registry gate (`make gates-registry`) is what fails when a namespace above
`restricted` has no entry, when an entry has expired, and when an entry no
longer matches a namespace in the guide.

This extends [ADR 0005](docs/adr/0005-restricted-psa-default-with-exceptions.md),
which limited the privileged exceptions to the Terraform tree. The rule now
covers every namespace the guide creates.

### 0.2) Scanner findings

The list is [`.trivyignore.yaml`](.trivyignore.yaml). Each entry names the
check, the files it covers, the reason and an expiry. The reason also sits in
the chapter that owns the file. The same gate reads it, and it drops a finding
only for a sound, unexpired entry. Section 1.3 gives the reasoning behind the
misconfiguration entries.

---

## 1) Filesystem scan: Trivy

Scanner: `trivy fs --scanners vuln,secret,misconfig`, run by the `trivy` job
of `security-scan.yml`. It never fails the build. The pull request check named
`Trivy` (GitHub's code scanning, not this job) does fail on a new HIGH alert
in code the pull request changes.

Two paths are skipped: `full-guide/examples/bookstore/ci/fixtures`, the
pipeline's deliberately vulnerable fixture, and `.github/scripts/gates/fixtures`,
the gates' control fixtures. Both exist to break on purpose. Each is proven
elsewhere: the pipeline check runs every scanner against the first and
requires it to flag the planted issue, and `static_gate.py` scans the second
before it trusts any result and exits 2 unless Trivy flags each violating
fixture and passes the hardened one. Before the second path was skipped, PR 7's
Trivy check failed on three new HIGH alerts (KSV-0014, KSV-0118 twice) that were
the whole point of those files. The workflow also skips the capstone's
vulnerable overlay, `examples/bookstore/security-lab/vulnerable` (05.10), and
the `node_modules`, `site` and `.terraform` directories.

### What is shown where

| Where | Filesystem scan | Image scans |
|---|---|---|
| Security tab (SARIF) | CRITICAL and HIGH, minus what `.trivyignore.yaml` accepts | CRITICAL and HIGH with a fixed version |
| Run artifact (JSON, 30 days) and job summary (counts) | every severity, nothing ignored: `trivy-full-filesystem` | every severity, unfixed included: one `trivy-full-image-*` per image |

* **Why the tab is filtered.** It is the list of things to act on. Hundreds of
  LOW findings, and vulnerabilities that no release fixes yet, hide the ones a
  reader or maintainer can do something about. For an image, the action is a
  rebuild, which needs a fixed version to exist.
* **What that costs.** A MEDIUM, LOW or UNKNOWN finding (Debian DLA advisories
  are often UNKNOWN), or an unfixed one in an image, raises no alert and does
  not fail the code-scanning check. Read the artifacts to see them. An
  artifact expires after 30 days, and the weekly run makes a new one. The
  directories listed above are skipped in both.
* **Severity is Trivy's.** The filter uses the severity Trivy assigns. GitHub
  labels a vulnerability alert from its score, so the two can differ by a level.
* **How an accepted finding closes.** Add the entry to `.trivyignore.yaml`. On
  the next run on `main` the finding is missing from the SARIF, and GitHub
  closes the alert as fixed, not dismissed. When the entry expires, or is
  removed, the finding is no longer filtered: a CRITICAL or HIGH one raises an
  alert again. The registry gate also fails on an expired entry. A `paths`
  glob must match the file Trivy reports: the gates let a directory name cover
  the files below it, and Trivy does not (checked with v0.76.1).
* **Images do not read the registry.** Its paths name files in the repository,
  and `make gates-registry` checks each vulnerability, secret and license entry
  against the filesystem scan only, so it cannot keep an image entry honest.
* **What keeps the file honest** is the registry gate (section 0): an entry
  that is unsound, expired, more than 12 months out or matching nothing fails
  the pull request.
* **This changes reporting, not a gate.** `security-gates.yml`, govulncheck,
  gitleaks and the pipeline's own scans run as before.

### 1.0) Measured, 2026-12-23

Trivy v0.76.1, vulnerability database of 2026-12-22, on this tree. `SKIP` is
the `SKIP_DIRS` list in `security-scan.yml`. The fresh `TMPDIR` matters: with
a half-deleted module cache under the old one, Trivy drops the AWS module
findings and reports no error.

```sh
export TMPDIR="$(mktemp -d)"
# complete result: every severity, nothing ignored
trivy fs --scanners vuln,secret,misconfig --skip-dirs "$SKIP" \
  --ignorefile /dev/null --format json --output full.json .
# what the Security tab gets
trivy fs --scanners vuln,secret,misconfig --skip-dirs "$SKIP" \
  --ignorefile .trivyignore.yaml --severity CRITICAL,HIGH \
  --format sarif --output tab.sarif .
# registry applied, all severities
trivy fs --scanners vuln,secret,misconfig --skip-dirs "$SKIP" \
  --ignorefile .trivyignore.yaml --format json --output reg.json .
# each image: DIR holds its Dockerfile, IMG is any local tag
docker build --pull -t IMG DIR
trivy image --scanners vuln --ignorefile /dev/null --format json IMG
```

| Filesystem scan | Critical | High | Medium | Low | Total |
|---|---:|---:|---:|---:|---:|
| Complete result | 22 | 9 | 81 | 871 | 983 |
| Registry applied | 0 | 3 | 47 | 868 | 918 |
| Security tab | 0 | 3 | | | 3 |

The complete result is 978 misconfigurations and 5 vulnerabilities, with no
secrets. The three results in the tab are the `mlflow` advisories (section
1.1).

The images were built for arm64 on 2026-12-23; CI builds amd64. "With a fix"
means that a fixed version exists.

| Image | HIGH and CRITICAL with a fix, before and after | All severities with a fix, before and after | HIGH and CRITICAL with no fix |
|---|---|---|---:|
| `ml/train` | 14, 0 | 92, 0 | 53 |
| `ml/serve` | 0, 0 | 0, 0 | 53 |
| `ml/tracking` | 17, 3 (`mlflow`) | 95, 3 | 53 |
| `ops-scripts/python` | 11, 0 | 66, 0 | 53 |
| Platform `catalog` | 2, 0 | 7, 0 | 0 |
| Platform `orders`, `payments-worker` | 0, 0 | 4, 0 each | 0 |
| Platform `events` | 0, 0 | 0, 0 | 0 |
| Bookstore `catalog` | 0, 0 | 1, 1 (`x/sys`, LOW) | 0 |
| Bookstore `orders`, `payments-worker` | 0, 0 | 1, 0 each | 0 |

The other images under `full-guide/examples` had no alert before this triage
and were not rebuilt for it.

Before the triage, `main` had 2,160 open alerts (2026-12-22). From the local
scans, 10 should remain after the next run on `main`: the three filesystem
and three image `mlflow` alerts, and four from the retired `tfsec` job (on
`eks.tf` and `vpc.tf`), which nothing reports any more, so they stay until
someone dismisses them. An alert that leaves the tab is not always a fixed
finding: much of the drop is the filter described above.

### 1.1) Vulnerabilities fixed in the Go modules

Fixed on 2026-07-27. Earlier this page logged them as "accepted (pinned-stub
status)". That framing was wrong: two of the three affected modules are not
stubs, they are the canonical `examples/bookstore/` services a reader is told
to build and run. They were bumped, not accepted.

| Advisory | Package | Where | Status |
|---|---|---|---|
| [GO-2026-5004](https://pkg.go.dev/vuln/GO-2026-5004) (SQL injection) | `github.com/jackc/pgx/v5` | `examples/bookstore/app/catalog`, `examples/bookstore/app/orders` | **Fixed**, `v5.7.5` to `v5.9.2`. govulncheck confirmed the vulnerable symbol was actually reachable (`loadBooks`, then `pgxpool.Pool.Query`, then `sanitize.SanitizeSQL`), not merely present. |
| [GO-2026-5970](https://pkg.go.dev/vuln/GO-2026-5970) (infinite loop) | `golang.org/x/text` | `examples/bookstore/app/catalog`, `examples/bookstore/app/orders`, `examples/bookstore/operator` | **Fixed**, `v0.25.0`/`v0.17.0` to `v0.39.0`. |
| [GO-2026-5026](https://pkg.go.dev/vuln/GO-2026-5026), [GO-2026-4918](https://pkg.go.dev/vuln/GO-2026-4918) | `golang.org/x/net` | `examples/bookstore/operator` | **Fixed**, `v0.28.0` to `v0.56.0`. |
| CVE-2025-22868 | `golang.org/x/oauth2` | `examples/bookstore/operator` | **Fixed**, `v0.21.0` to `v0.33.0`. |

On 2026-10-29 the operator's `controller-runtime` and `k8s.io/*` pins moved
with the Kubernetes 1.37 upgrade, to `controller-runtime v0.25.2` and
`k8s.io/* v0.37.2`, with envtest on Kubernetes 1.37.0. Before that they had
been left alone on purpose, and only the vulnerable `golang.org/x/*`
transitives moved; its `go` directive rose `1.23.0` to `1.25.0` because the
patched `x/net` requires it.

**Fixed on 2026-10-24.** The weekly scan had been red since at least
2026-10-19: new advisories against modules bumped above, plus standard-library
fixes in Go 1.26.6 to 1.26.9. Each module moved to the minimum fixed version,
not to latest:

| Advisory | Package | Where | Status |
|---|---|---|---|
| GO-2026-6372, -6491, -6492, -6494, -6496, -6498, -6500, -6502, -6503, -6700 | `github.com/rabbitmq/amqp091-go` | `examples/bookstore/app/orders`, `examples/bookstore/app/payments-worker` | **Fixed**, `v1.10.0` to `v1.14.0`. GO-2026-6700 appeared while the pass was in progress, which is why the target is v1.14.0 and not v1.13.0. |
| GO-2026-6603, -6610, -6611, -6612, -6617 | `golang.org/x/net` | `examples/bookstore/operator` | **Fixed**, `v0.56.0` to `v0.60.0`. The operator's `go` directive rose `1.25.0` to `1.26.0`, required by that `x/net`. |
| GO-2026-6629 | `golang.org/x/text` | `examples/bookstore/app/catalog`, `examples/bookstore/app/orders`, `examples/bookstore-platform/app/events` | **Fixed**, `v0.39.0` to `v0.41.0` (the operator gets `v0.42.0` through `x/net`). |
| GO-2026-6865 | `github.com/klauspost/compress` | `examples/bookstore-platform/app/catalog`, `events`, `payments-gateway`, `recommendations` | **Fixed**, `v1.15.9` (`v1.18.5` in catalog) to `v1.20.2`. |
| GO-2026-7051, -7052 | `golang.org/x/net` | `examples/bookstore/operator` | **Fixed**, `v0.60.0` to `v0.64.0`. |
| Standard library (net/http, crypto/tls, encoding/asn1, net/url, ...) | Go toolchain | every module | **Fixed**, CI and every Dockerfile builder `1.26.5` to `1.26.10`, then to `1.26.12` on 2026-12-11 (GO-2026-6859 fixed in 1.26.11, then GO-2026-7049, -7051, -7052 and -7039, fixed in 1.26.12). |

`govulncheck ./...` (v1.9.0, Go 1.26.10) reported no reachable
vulnerabilities in any of the 11 Go modules on 2026-10-24. Any remaining
govulncheck output on a laptop is standard-library findings against whatever
local toolchain is installed.

**What the standard-library verdict actually describes.** govulncheck's
stdlib result is a statement about the toolchain it ran with, because the Go
standard library is compiled into each binary. It describes the images
readers build only if their builder stage uses the same patch release. Until
2026-10-24 it did not: CI scanned with Go 1.26.5 while the platform `orders`
and `payments-worker` images built on `golang:1.22-alpine` (end of life) and
`catalog` on `golang:1.25-alpine`. The old sentence here ("CI pins Go 1.26.5,
which is at or above every current stdlib fix version") was wrong on both
counts: 1.26.5 was already behind the fixes in 1.26.6 to 1.26.9, and it was
not the toolchain that built the shipped binaries. Now CI (`GO_VERSION` in
`security-scan.yml`) and every Dockerfile builder are `1.26.12`, except the
Part 20 services listed below and the 19.02 lab image, and the
`go-toolchain-matches-scan` check fails if they drift apart. Trivy's `fs`
scan cannot catch this class: it reads `go.mod`, not the toolchain inside a
builder image. Only a `trivy image` scan of the built image, which reads the
Go version embedded in the binary, would have seen it (section 6).

Some of Part 20's modules are on a newer release: `orders`, `stock`,
`stockwatch`, `faster` and `unfamiliar` (with its tools). Chapter 20.01's
orders service needs Go 1.27.5 for the goroutine leak profile, and 20.02,
20.04, 20.05 and 20.06 ran on the same release. `postgres-plans` (20.03) and
`consumer` (20.07) stay on `1.26.12`. CI scans the newer modules in one shard
with `SERVICES_GO_VERSION`; `SERVICES_TOOLCHAIN` in
[`ci_shard.py`](.github/scripts/ci_shard.py) lists them. The same list drives
the builder check: a listed directory on another release fails, so does an
unlisted one on this release, and so does a Go builder with no tag, because a
digest alone names no release to compare.

#### Base image triage, 2026-12-24

Fifteen HIGH image alerts with a fix available were open on the Part 20
services. After the changes, each rebuilt image (linux/arm64) had no HIGH or
CRITICAL finding with a fixed version under Trivy v0.76.1.

| Alerts | Package | Where | Status |
|---|---|---|---|
| 4 | `libc6`, `libssl3` | `services/stock`, `services/postgres-plans` | **Fixed**, distroless `cc-debian12` to `cc-debian13`. |
| 10 | `libexpat1` | `services/faster`, `services/unfamiliar/tools` | **Fixed**, `golang:1.27.5-bookworm` to `-trixie`. |
| 1 | `setuptools` 70.3.0 | `services/faster/py` | **Fixed**, pip, which carries that copy, is removed after the tests. |

#### Dependency and base image triage, 2026-12-23

Each Go module moved to the lowest release that fixes its alerts, or to the
version that release requires. Go stays at 1.26.12, the newest 1.26 patch on
go.dev on that date.

| Advisory | Package | Where | Status |
|---|---|---|---|
| 23 advisories, CVE-2023-45288 the oldest | `golang.org/x/net` | `bookstore-platform/app/events` | **Fixed**, `v0.21.0` to `v0.64.0`. The package is in the module graph, not in the build. |
| CVE-2026-39827 and related, GO-2026-5932 | `golang.org/x/crypto` | `bookstore-platform/app/catalog` | **Fixed**, `v0.48.0` to `v0.59.0`. Not in the build. |
| CVE-2026-56851, -56852 | `golang.org/x/text` | `bookstore-platform/app/catalog` | **Fixed**, `v0.34.0` to `v0.44.0`, which `x/crypto` requires. In the build. |
| CVE-2026-17106, -61801, -128085 | `moby/go-archive`, `moby/sys/user`, `otel/trace` | `bookstore-platform/app/catalog` | **Fixed**, `v0.3.0`, `v0.4.1`, `v1.47.0`. Not in the service binary. |
| CVE-2026-39824 | `golang.org/x/sys` | `bookstore-platform/app/catalog`, `bookstore/app/orders`, `bookstore/app/payments-worker` | **Fixed**, `v0.50.0` in the first, `v0.44.0` in the others. |
| CVE-2026-39824 | `golang.org/x/sys` | `bookstore/app/catalog` | **Accepted** until 2027-06-30: chapters 00.02, 05.03 and 18.04 teach this finding. The flaw is in the Windows package, which the Linux build leaves out. |
| CVE-2026-133245, -140391, -144292, -103923 | `parse5`, `DOMPurify`, `katex` | `.github/scripts`, now `tools/diagrams` | **Fixed**, `8.1.1`, `3.5.2`, `0.18.2` (an override). |
| CVE-2026-73295 | `mkdocs-material` | `requirements.txt` | **Fixed**, `9.7.6` to `9.7.7`. |
| CVE-2026-137940 | `pillow` | ML tracking service | **Accepted** until 2027-03-31: no fixed release on 2026-12-23. |
| CVE-2026-53995, -150441 | `mlflow` | ML tracking service | **Fixed**, `3.17.2` to `3.18.2`, on 2026-12-23. Chapter 12.08 records the tracker again, and 18.04 records the audit before and after. |

On the same day `govulncheck` v1.9.0 (Go 1.26.12, `GOOS=linux`) found no
reachable vulnerability in any of the 17 Go modules.

**Image bases.** The four Python images moved to the current index digests of
`python:3.12-slim` and `python:3.14-slim`, the job cleaner no longer ships
pip, and the platform orders service and payments worker moved to
`distroless/static-debian13`. The 53 findings with no fix in each Python
image (section 1.0) are in Debian packages. A digest pin does not update
itself, so these images need a scheduled bump.

**Fixed: the platform catalog image.** It moved from
`distroless/static-debian12` to `distroless/static-debian13`. distroless
removed its Debian 12 builds on 2026-09-10, so the old tag no longer gets
fixes. A scan on 2026-12-23 of the image on the old base reported four Debian
advisories of UNKNOWN severity with a fix (DLA-4792-1, DLA-4854-1 and
DLA-4867-1 in `tzdata`, DLA-4845-1 in `ca-certificates`), and the image on the
new base reported none (both built for amd64 on a runner). Chapter 07.08
records this as steps 23a to 23e; its earlier steps were recorded on the old
base.

**Fixed: `mlflow`.** `CVE-2026-150441` lets an authenticated user read traces
of experiments they have no access to, which applies to the basic-auth
tracking server the guide deploys. `CVE-2026-53995` is a path traversal in the
FileStore backend. Both are fixed in `3.18.0`, and the tracker is pinned to
`3.18.2`, with the whole set of 96 packages resolved again. On 2026-12-23
`trivy fs` v0.76.1 reported one finding on its `requirements.txt`, `pillow`'s
accepted `CVE-2026-137940` at MEDIUM, and `trivy image` reported no HIGH or
CRITICAL finding with a fix on the rebuilt image
([run](https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/51220151993)).
The counts for `ml/tracking` in section 1.0, and the six `mlflow` alerts in the
number predicted there, are from before this change. The six close when `main`
is next scanned.

### 1.2) Secrets: 0

No real credentials or private keys were found in the working tree by Trivy's
secret scanner.

The second, independent scanner is **gitleaks**
([`secret-scan.yml`](.github/workflows/secret-scan.yml)). It runs on every pull
request and nightly over the **full git history**, not just the tip. On
2026-10-24 it scanned the 25 pre-audit commits on `main` and found two hits,
both false positives (a third, in prose added during the audit, was
reworded). Each is allowlisted in [`.gitleaks.toml`](.gitleaks.toml) and pinned
to one rule, one file and one line shape. The DEMO-ONLY demo passwords and the
Stripe-shaped `REPLACE` placeholders produce no finding with the default
rules, so they are not allowlisted. The pipeline's `secrets` job also runs
gitleaks and TruffleHog over every commit (section 8). Local equivalent:
`make scan-secrets`. The Trivy scan of section 1.0 found no secret either.

> **Correction (2026-10-24).** This section used to say a CI `leak-scan` job
> was a second secret scanner. It was a grep for five fixed strings in
> `full-guide/` (one of them the author's own email domain) and recognised no
> credential format. It is now `host-path-scan`, an authoring-hygiene check,
> and makes no secret-scanning claim.

### 1.3) Misconfigurations: what the registry accepts, and why

The reasons are in the registry (section 0.2), one entry per finding and file
set. This is the summary, with the counts of section 1.0. An accepted finding
leaves the Security tab, whatever its severity.

| Accepted | Findings | Why |
|---|---|---|
| **Platform roles** in `platform-base/01-rbac.yaml` | `KSV-0041` x1, `-0044` x1, `-0046` x4, `-0048` x3, `-0049` x2, `-0056` x2 | `bookstore-platform-admin` is the break-glass role, as strong as `cluster-admin`; the binding and the process in [13.12](full-guide/13-grand-capstone-bookstore-platform/12-capstone-day-2-the-run.md) set its reach. `bookstore-platform-operator` reads everything, Secrets included, and writes no Secret. `bookstore-platform-tenant-admin` lists its verbs, without `impersonate`, and reads the Secrets of its own namespace. |
| **Controller, pipeline and tenant roles** in other files | `KSV-0048`, `-0049`, `-0056`, `-0113` | Controllers and pipeline steps write what they reconcile or read the Secrets they need, mostly in one namespace (the Bookstore operator's manager role is a ClusterRole). The tenant role `acme-tenant-admin` manages its own workloads, Secrets included, in `tenant-acme` (08.04). |
| **ConfigMaps that look like they hold secrets** | `KSV-0109` x1, `KSV-01010` x5 | False positives, read one by one: `${ENV_VAR}` references, MkDocs and Grafana data source settings, and test data. No credential. |
| **Training workflow token** | `KSV-0036` x1 | The Argo executor writes a WorkflowTaskResult with it. |
| **Terraform** | `AWS-*`, `GCP-0059`, `AZU-0067` | Section 2. |

Every Pod spec that
[`check-runasnonroot.py`](.github/scripts/check-runasnonroot.py) reads
declares `runAsNonRoot`, with an empty allowlist (49 Pod specs across 34
sources on 2026-12-23).

The rules below are low or medium and have no registry entry. They are not
accepted: they are in the run artifact and not in the tab. The gate G2 does
not use them: it checks five (section 7).

**`KSV-0039` and `KSV-0040`** (389 each; LimitRange, ResourceQuota). In Trivy
0.76.1 these two checks test the document in front of them for LimitRange or
ResourceQuota fields, so they fire on a Service, and on a file that does hold
a LimitRange and a ResourceQuota. They say nothing about whether a namespace
has either. The guide teaches both in Part 01 chapter 03.

**`KSV-0125`** (46; untrusted registry). The check's built-in list is Azure
Container Registry, Amazon ECR in a fixed set of regions and Google Container
Registry. Every other image with a `/` in its name is flagged, which includes
Docker Hub, `registry.k8s.io`, Quay and the guide's own `bookstore/*` and
`bookstore-platform/*` images, which you build yourself. Which registries to
trust is a decision for your platform; enforce it at admission. The
third-party images in these findings are pinned by digest.

**`DS-0026`** (23; no HEALTHCHECK). Kubernetes decides a container's health
from the probes in the Pod spec, not from a `HEALTHCHECK` in the image. Adding
one would change nothing in a cluster.

**`KSV-0011`** (19; no CPU limit). Each flagged container has a CPU request
and a memory limit and leaves the CPU limit out. A CPU limit throttles a
container even when the node has spare CPU (Part 06 chapter 06), so choose it
from measurements. A namespace that needs one can set a default with a
LimitRange.

**`KSV-0020` and `KSV-0021`** (20 and 21; UID or GID of 10000 or less). The
check wants a high ID so that a container's user cannot match a user on the
node. The flagged containers run as the user their image was built for
(Postgres, Redis, RabbitMQ, nginx, curl, Jupyter), or, in the mesh example, as
1337, Istio's proxy UID. The notebook and the two mesh containers set no group
ID. All set `runAsNonRoot`, so none runs as root. The overlap with host users
stays open. A user namespace (`hostUsers: false`) is the control for it, and
these examples do not set one.

**`KSV-0110`** (4; default namespace). Four manifests name no namespace, so
that you choose one with `-n` or, for the kube-burner template, in the job
file. The scanner reads that as `default`.

---

## 2) Terraform

The `trivy` job's `misconfig` scanner reads every Terraform root; CI no longer
runs tfsec. `make scan-terraform` shows the HIGH and CRITICAL ones for the
roots in the Makefile's `TF_ROOTS`, one at a time; the table is from the
section 1.0 scan. On 2026-12-23 the complete result held these Terraform
findings.

| Severity | Findings | Status |
|---|---|---|
| CRITICAL (16) | `AWS-0040` x5, `AWS-0041` x5, `AWS-0104` x6 | Accepted (2.1) |
| MEDIUM (9) | `AWS-0178` x6, `AWS-0342`, `GCP-0059`, `GCP-0076` | Accepted; `GCP-0076` fixed since (2.2) |
| LOW (5) | `AWS-0089`, `AZU-0067`, `GCP-0029`, `GCP-0054`, `GCP-0075` | The first two accepted, the three GCP fixed since (2.2) |

The `terraform-account-baseline` tree has none.

The AWS findings on the EKS, VPC and Karpenter resources are raised inside the
downloaded `terraform-aws-modules` source, not in this repository's `.tf`
files. What the repository controls is the inputs it passes.

### 2.1) Critical findings, accepted

| Rule | Why it stays |
|---|---|
| `AWS-0040` public endpoint | DEV keeps a public API endpoint so you can run `kubectl` and `terraform` without a VPN. Production turns it off. |
| `AWS-0041` public CIDR | The single-region and multi-region trees have no default range. You give your own, and a prefix shorter than `/8` (`0.0.0.0/0`, `::/0`) is refused unless `allow_public_endpoint_from_any_address` is set, which a stack tagged `prod` or `production` cannot use. The 10.09 module refuses `0.0.0.0/0` only. Trivy flags any public range, and reads an empty default as `0.0.0.0/0`. |
| `AWS-0104` node egress | Nodes pull images and call AWS APIs through NAT. Narrowing egress needs VPC endpoints, which the single-region tree builds only with `enable_vpc_endpoints` set (14.08), and mirrored registries, which no tree builds. |

### 2.2) Medium and low findings

Accepted:

- `AWS-0178`: in the single-region and multi-region trees, VPC Flow Logs are
  on for a stack tagged `prod` or `production` and off for DEV, because they
  cost money per gigabyte.
- `AWS-0342`: Karpenter's `iam:PassRole` names the node role and requires
  `iam:PassedToService` to be EC2.
- `AWS-0089` (the emulator tree only), `GCP-0059` (private nodes are off by
  default because of the NAT cost) and `AZU-0067`: see their registry entries.

Still open, not fixed and not accepted:

- The 10.09 authoring module has no flow log input, so `AWS-0178` on it has
  no production path. Adding one changes the module the 10.09 lab records.
  The `AWS-0178` registry entry covers the path and says this.

Fixed on 2026-12-23:

- `GCP-0029` and `GCP-0076` in `examples/gke`: the subnetwork has a
  `log_config` block (10 percent sampling, 10-minute aggregation) behind
  `enable_flow_logs`, on by default and billed per GiB.
- `GCP-0075`: the subnetwork states `private_ip_google_access = true`.
- `GCP-0054`: both node pools state `image_type = "COS_CONTAINERD"`.

10.11 keeps the earlier scan as recorded and adds one after step 7, on both
versions of the root. Nothing was applied to a project.

None of the Terraform is applied: no cluster is created on AWS or GCP (ADR
0009). The trees are validated (`terraform validate`, `fmt`) and scanned, and
a chapter that depends on a live cloud cluster cites its source and says it
was not run.

---

## 3) Go vulnerabilities: govulncheck, and the two images

Scanner: `govulncheck ./...` per module, run in CI from
[`security-scan.yml`](.github/workflows/security-scan.yml) by
[`ci_run.py`](.github/scripts/ci_run.py).

The module list is **discovered** (`find full-guide/examples -name go.mod`,
minus the pipeline's vulnerable fixture), not hardcoded, and the
`scope` job of `security-scan.yml` fails outright if it finds zero modules. A green scan
over an empty matrix is the failure mode that hid GO-2026-5004. On 2026-12-23
it discovers **17 modules**.

Findings surface as a failed `govulncheck` shard, whose log and run summary
list the failing modules. They do not produce a SARIF upload: govulncheck's SARIF output is not wired up, and an earlier version of this
page wrongly claimed it was. Trivy is what populates the Security tab for Go
modules. Local equivalent: `make scan-go`, which runs the same function over
the same discovery, plus the pipeline's vulnerable fixture, which fails there.

The overlap with section 1.1 is the same set of vulnerabilities seen two ways.
Trivy reports any vulnerable dependency, govulncheck reports the ones whose
vulnerable symbols are reachable from the service's own code. That
distinction is what made GO-2026-5004 urgent rather than theoretical.

**Accepting a govulncheck finding (2026-12-24).** A `GO-` entry under
`vulnerabilities` in the registry names the module directories it covers. For
such a module the verdict comes from govulncheck's JSON, by the rule its text
mode uses: a finding fails when its trace reaches a symbol. The plain run has
to list the same findings. Every called finding needs an entry for that module,
an entry whose finding is gone fails, and an unsound or expired entry grants
nothing. Each accepted finding is printed with its reason and date.

The two entries today are for
[`examples/scheduler-plugin`](full-guide/examples/scheduler-plugin), which has
to import `k8s.io/kubernetes`.
[GO-2025-3547](https://pkg.go.dev/vuln/GO-2025-3547) and
[GO-2025-3521](https://pkg.go.dev/vuln/GO-2025-3521) are listed for that module
with no fixed version (the first from 1.3.0, the second from the first release)
and with no package or symbol, so importing any of it counts as a call. The
reviewed GitHub advisories
([GHSA-r56h-j38w-hrqq](https://github.com/advisories/GHSA-r56h-j38w-hrqq),
[GHSA-3wgm-2gw2-vh5m](https://github.com/advisories/GHSA-3wgm-2gw2-vh5m))
list no version above 1.32.3. That alone would not be enough, because the
Kubernetes announcements give no upper version. What decides it is
`go list -deps ./cmd/gpu-scheduler`: the program holds no kube-apiserver, no
kubelet and no volume plugin. Check that again if the program's imports change.
The entries end on 2027-06-30.

**Images.** The `image-scan` jobs build every Dockerfile under
`full-guide/examples` on the runner, scan each with `trivy image` and keep a
CycloneDX SBOM. It is report-only, and the Security tab gets only its CRITICAL
and HIGH findings that have a fixed version. Section 1.0 has the current
numbers. The pipeline's own `image-scan` stage, which gates, applies
`ignore-unfixed` too, because a rebuild cannot fix a CVE nobody has patched.

---

## 4) Standing acceptance principles

Some findings recur on every scan because they are intentional teaching
content. They are documented once here rather than triaged on each scan:

1. **Insecure examples exist only on purpose, marked and confined.** The
   guide no longer shows a root Pod or a wildcard role as a general teaching
   device. A deliberately insecure example appears only in a Part 05 lab or
   the capstone overlay. It opens with `# INSECURE ON PURPOSE: <what it
   shows>. Lab cluster only.`, is preceded by `<!-- gate: insecure-on-purpose
   -->`, and runs in a namespace the lab creates and labels, never `bookstore`
   or `default`. The gates check the marker in both directions. A scanner
   flagging a marked block is the expected result. *This principle used to
   read "permissive examples are flagged as security teaching artifacts" and
   let any chapter keep them.*
2. **DEV defaults are not production defaults.** Several Terraform variables
   default to the demo-friendly value (a public cluster endpoint limited to
   your own range, broad node egress) so a reader can apply the tree to a sandbox account and reach the
   cluster. The chapter for each one teaches the production override. A
   scanner flagging the DEV default is correct. What is accepted is that the
   demo and the production path differ on purpose.
3. **"It's only a stub" is not an acceptance reason.** This principle used to
   read "stub services have older pins, they aren't exercised." That reasoning
   is retired. It was used to defer a reachable SQL-injection advisory in
   `examples/bookstore/`, which is not a stub: it is the tree Parts 02 to 08
   tell readers to build and run. Vulnerable pins in any example a reader is
   invited to copy get fixed, not filed. A deliberately old pin that teaches
   something (a chapter demonstrating an upgrade) must say so in the chapter
   and be listed explicitly here.
4. **Acceptances are executable.** An acceptance is an entry in the registry
   (section 0), and the gates fail when an entry is unsound, expired, more than
   12 months out, or no longer matches anything. An acceptance list that can
   only silently grow is not a control.

---

## 5) Who this page is for

* **Readers and reviewers.** It shows that scanning runs on a schedule and on
  every pull request, and that findings are triaged with reasons instead of
  ignored. It also shows where the scanners were wrong or blind, because that
  is where the repo has been wrong before.
* **Contributors.** It lists what is accepted, so a pull request does not
  "fix" an intentional teaching artifact, and what is not, so a new finding is
  not waved through.
* **Maintainers.** When a new scanner version surfaces a new finding, this
  page is where it is triaged: a real fix, or an entry in the registry.

---

## 6) What each scanner does not see

A green scan covers only what the scanner can see. Each control has a blind
spot, and the blind spots are where this repo has actually been wrong.

| Control | Gates? | Does not see |
|---|---|---|
| **Trivy `fs`** (vuln + secret + misconfig) | No (`exit-code: 0`, report-only) | Anything inside a built image: base-image OS packages, and the Go toolchain compiled into a binary. It reads `go.mod`, not the builder image, so it could not have caught the `golang:1.22` builders (section 1.1). It also omits npm/yarn/pnpm devDependencies unless run with `--include-dev-deps`. It reports any vulnerable module, reachable or not, which is why it does not gate. The Security tab shows only its CRITICAL and HIGH findings that the registry does not accept. |
| **Trivy `image`** + CycloneDX SBOM (`security-scan.yml`) | No (report-only) | The Security tab omits anything below HIGH or without a fixed version; the run artifacts keep it. The scan covers only what the example Dockerfiles build. Images readers pull from elsewhere (Helm chart dependencies, operators, the `kubectl` image the ML pipeline's register and promote steps run) are not scanned. On 2026-10-29 those steps moved from `bitnami/kubectl:1.31.1`, which Docker Hub no longer serves, to a digest-pinned `cgr.dev/chainguard/kubectl:latest-dev`; the new image is not scanned either. |
| **Trivy misconfig on Terraform** | No | Your `*.tfvars` (never committed), so it judges the defaults. That is why the findings of section 2.1 fire. The EKS and VPC findings are raised against upstream `terraform-aws-modules` source, not this repo's files. It cannot tell whether a control is correctly scoped: it does not know whether an IAM statement is too broad for its purpose. |
| **govulncheck** | **Yes** (the only vulnerability gate for dependencies) | Non-Go code (Python ML images, nginx, npm). Its standard-library verdict is about `GO_VERSION` (`SERVICES_GO_VERSION` for the modules in `SERVICES_TOOLCHAIN`) only; `go-toolchain-matches-scan` ties that to the shipped images. |
| **gitleaks** (`secret-scan.yml`) | **Yes** | Credentials that match no rule (a plain-word demo password is invisible to it), and anything outside git: issues, PR comments, Actions logs, artifacts. It reads history but cannot unpublish it. A file deleted in a later commit, such as the generation specs removed in `d21571d`, is still in history and still public ([ADR 0002](docs/adr/0002-multi-agent-fix-loop.md)). |
| **host-path-scan** | Yes | Not a secret scanner. It catches workstation traces in prose and nothing else. |
| **`runAsNonRoot` acceptance** (`check-runasnonroot.py`) | Yes | Only `runAsNonRoot`, and only in the example trees. The gates below check the rest of the baseline. It still runs. The design (`docs/design/2026-10-29-security-first-rewrite.md`) has G5 replace it. |
| **G2, static gate** | Yes, except Parts 16 and 17 (report only) | Whatever Trivy has no check for (a Rollout, a custom resource, a `List`), which it lists as `not-evaluated`. It fails the run when such a block holds a pod template, unless the block is on the allowlist with a reason. It does not run anything. |
| **G3, admission gate** | Yes, except Parts 16 and 17 (report only) | Custom resources whose CRDs the cluster lacks (`missing-crd`), and whatever only behaves wrongly at runtime. |
| **G4, runtime gate** | Yes | Only the Bookstore, in five forms. It deploys on a plain kind cluster, so it skips any resource whose CRD is missing (a ServiceMonitor, a KEDA ScaledObject) unless that resource runs a container, in which case it fails. It tests that the workloads start, not that they are correct. |
| **`terraform validate`** + lock files | Yes | Whether a plan would succeed against a real account. Validation runs with `-backend=false` and no credentials. |

---

## 7) The gates

The security-first gates ([`security-gates.yml`](.github/workflows/security-gates.yml),
rules in [`docs/security-first-authoring.md`](docs/security-first-authoring.md))
run on real GitHub runners for every pull request that touches `full-guide/`
or the gates themselves.

| Gate | What it checks | Mode |
|---|---|---|
| unit tests | the gate scripts, with Trivy, Helm and kubectl present so no test may skip | always fails the job |
| G1 + G2 | every manifest in the guide and the example trees against Trivy's five core checks (`KSV-0012`, `-0014`, `-0001`, `-0003`, `-0030`), plus a parsed-YAML cross-check | fails the job (Parts 16, 17 report only) |
| G1 + G3 | a server-side dry run of every manifest into a `restricted` namespace on a kind v0.33.0 cluster; a Pod Security warning fails | fails the job (Parts 16, 17 report only) |
| G5 | the registry, both ways (section 0) | always fails the job |
| G7 | every output block in a chapter appears, in order, in its lab transcript, and no transcript leaks an address, a home directory or a cloud identifier | always fails the job |
| G4 | the Bookstore deployed five ways (raw manifests, the Helm chart, each Kustomize overlay) into `restricted` namespaces on kind; every workload must reach Ready or Complete | always fails the job |

**Scope.** A chapter or example tree that fails G2 or G3 fails the job, except
under Parts 16 and 17. Those are outlines whose labs wait;
`.github/security-gates-report-only.txt`
names them, and their failures are only listed. A path in
[`.github/security-gates-enforced.txt`](.github/security-gates-enforced.txt)
that no report mentions fails the job, and so does a gate that cannot trust
itself (exit 2).

---

## 8) The pipeline's controls: what a real run has proved

The Bookstore pipeline ([`bookstore-pipeline.yml`](.github/workflows/bookstore-pipeline.yml),
chapter 07.03) runs for each service on every pull request that touches the
services (`bookstore-pipeline-check.yml`). It also runs every scanner against
a deliberately vulnerable fixture, and a scanner that stays quiet there fails
the build.

This section records what GitHub's runners have actually run, as of
2026-10-31, and what is still only read. The pull request runs and three
dispatches of [`bookstore-release.yml`](.github/workflows/bookstore-release.yml)
are the evidence; chapter 07.03 quotes them in blocks its evidence check reads.
The checks on the signed image run from a laptop with public tools, against the
public image.

| Control | Ran on GitHub's runners? | What the run showed |
|---|---|---|
| **CodeQL** (Go, once per Go service) | Yes | The CodeQL CLI (2.27.3) built each service, finalised its database, ran the Go queries and wrote SARIF with upload off. The job counts the results itself and found **0** for every service. Zero results on four small services is a verdict on that code, not a proof that CodeQL sees every class of bug. In the release run's `catalog` leg all 36 queries ran and the count was 0. That job's first run also tried to upload the database, which it has no permission for, retried for nearly two minutes and left an error annotation; the upload is now off. |
| **ZAP baseline (DAST)** | Yes, for `catalog`, `orders` and `storefront` | Each image ran in a Pod on a throwaway kind cluster, in a `restricted` namespace with default-deny networking, and ZAP's passive baseline reported nothing against the service. `payments-worker` has no web surface and is switched off by design. |
| **Harden-Runner** (audit mode) | Yes, as the first step of every job | The agent started and recorded each job's outbound calls. In the DAST job it recorded ZAP's Java process resolving `news.zaproxy.org`, `cfu.zaproxy.org` and `tel.zaproxy.org`. Audit mode blocks none of that, and a move to block mode needs those hosts on the allowlist or ZAP's options set to stop the calls. In the release run it ran in all 13 jobs. The `sign` job's log shows cosign calling Fulcio, Rekor, the timestamp authority, the TUF mirror, GitHub's OIDC endpoint and ghcr.io; the `workflow-hardening` job's shows Scorecard calling OSV, deps.dev, the OpenSSF badge site and others. |
| **zizmor, actionlint, expiry** | Yes | Clean on the pipeline, the pipeline check, and, since 2026-10-31, the gates and release workflows. |
| **Permission ceiling** | Yes, by experiment | A throwaway workflow called the pipeline with `publish: false` and a ceiling of `contents: read` and `actions: read`. GitHub refused to start the run (`startup_failure`), because `sign` is in the called workflow and asks for `packages`, `id-token` and `attestations` write, though it would have been skipped. The same call with those three granted started normally. The ceiling is checked at parse time, skipped jobs included. |
| **OpenSSF Scorecard** | **Yes**, on the second release run | **6.7 / 10** (Scorecard v5.6.0 through action v2.5.0, JSON output, nothing published). Code-Review 0, Branch-Protection 3, Vulnerabilities 0 (49 existing vulnerabilities in the repository's dependencies, not investigated), Fuzzing 0, CII-Best-Practices 0, Contributors 0, Pinned-Dependencies 6, Signed-Releases -1 (no releases), the other ten checks 10. The first release run skipped the step, because its condition said `push` and a release is a dispatch; it now accepts a dispatch from the default branch. One reading, not a trend. |
| **`sign`**: push, cosign signature, SBOM attestation, provenance | **Yes**, for `catalog` | All three dispatches (`catalog` twice, `orders` once) pushed and signed. For the second digest, `cosign verify` with the exact workflow identity passes with an empty credential store and the same command with another branch is refused. The CycloneDX attestation verifies and holds 972 components, `gh attestation verify` passes with the identity pinned, and the package is anonymously pullable. For the `orders` digest, the SBOM holds 971 components and the two verify commands in its promotion PR exit 0 when pasted. Not run: a publishing run in which a gate fails, which leaves nothing pushed by the `if:` of `sign`, and the other two services. |
| **Promotion PR** | **Yes**, three times | The first PR rewrote the whole prod overlay for one pin (143 lines added, 145 removed), had an unfilled body and showed no checks. The pins now live in `overlays/prod/images/`, and the second and third PRs each changed 3 lines in that one file, with a filled body. The second body's `gh attestation verify` pinned only the repository; the third, for `orders`, is the first with the identity pinned. Both were merged by a person pushing the PR's head, with no review, and `main` renders 48 objects with the two promoted digests. |
| **Checks on the promotion PR** | **Yes**, by dispatch, but not on the PR | A PR opened with `GITHUB_TOKEN` gets no checks: GitHub created its five `pull_request` runs with no jobs and left them at `action_required`. A `checks` job with `actions: write` dispatches `example-trees-check.yml` and `security-gates.yml` on the PR's branch, and both passed there on the second and third PRs, the runtime gate for `kustomize-prod` included. Those runs are attached to the commit and the branch's run list, not to the PR: the third PR's Checks tab stayed empty and `gh pr checks` reported none. Closing and reopening the PR as a person, or pushing to its branch as one, ran all five `pull_request` workflows, and they passed. |

G4 (section 7) is the other thing a real run showed. Its first run failed in all
five forms, the next in two, and every failure was a real defect in the
examples, not in the gate:

* **The NetworkPolicies blocked the app's own traffic.** They admitted only
  catalog to postgres and nobody to redis. The runs ended with `orders` and the
  `db-migrate` Job timing out on postgres and `catalog` timing out on redis.
  kind v0.33.0's default CNI enforces NetworkPolicy, which the chapter and the
  manifests had said it did not, so the gap was invisible until now. Fixed in
  all three forms (`allow-data-tier-ingress`); chapter 02.06 still teaches the
  old set.
* **The canary variant cannot run beside the app.** The raw form deployed
  `30-catalog-canary.yaml` next to `10-catalog-deploy.yaml`, which its own header
  forbids, and then next to everything, where only 6 of its 9 stable replicas
  fit the 4 CPU namespace quota. Its header asks for the namespace and the
  ServiceAccounts and nothing else, so the gate now runs it alone, after the
  rest has passed. It is exercised, not skipped.
* **The production overlay's namespace quota was smaller than its own
  replicas.** Its Deployments come to 5.0 CPU of limits against a quota of 4,
  so postgres and the migration Job were refused (`exceeded quota`).
  `overlays/prod` and `values-prod.yaml` now size the quota to about twice
  their steady state.
* **The production overlay pins a registry that does not exist.**
  `registry.example.com/bookstore/<service>:1.0.0` gave `ImagePullBackOff`. The
  CI job now tags the images it built with those names and loads them, so the
  overlay deploys as written.

After those fixes the third run passed all five forms on GitHub's runners.
`raw` reached 13 workloads Ready or Complete in 94 seconds (both snapshot
Pods, every workload, the CronJob run by hand, then the canary alone), and
`helm`, `kustomize-dev`, `kustomize-staging` and `kustomize-prod` reached 9
each in 42 to 48 seconds. The gate also lists, per run, the custom resources it
skipped because a plain kind cluster has no CRD for them (a ServiceMonitor, a
KEDA ScaledObject, a Gateway). None of them runs a container.
