# Changelog

All notable changes to this project will be documented in this file. The
format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and
versions follow [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added
- `examples/security-lab/kind/cluster-restricted-default.yaml`, with
  `pod-security-admission.yaml`: a kind cluster whose API server makes Pod
  Security `restricted` the cluster-wide default for enforce, audit and warn,
  with `kube-system`, `kube-public`, `kube-node-lease` and `local-path-storage`
  exempt. Chapter 00.07 builds its cluster from it and shows an unlabelled
  namespace refusing a privileged Pod while CoreDNS and the storage provisioner
  keep working. The runtime gate builds its cluster from the same file.
- `security-gates.yml`: the security-first gates on real GitHub runners. The
  gate unit tests, G1+G2 over the whole guide, G1+G3 against a kind
  v0.33.0 cluster, the registry gate (G5), the lab-evidence gate (G7) and G4,
  the runtime gate, which deploys the Bookstore five ways (raw manifests, the
  Helm chart, each Kustomize overlay) into `restricted` namespaces and waits
  for every workload. A chapter that fails a gate fails the job. Only Parts 16
  and 17, outlines whose labs wait, are report only
  (`.github/security-gates-report-only.txt`), and
  `.github/security-gates-enforced.txt` lists what the gates must have read.
- `lab-on-runner.yml`: runs the three labs that did not fit the small lab host
  on a GitHub Actions runner, on a kind v0.33.0 cluster. 06.01 installs
  kube-prometheus-stack for real (Prometheus's targets, a Grafana login refused
  without credentials). 06.04 drives the catalog HPA with the 06.06 load Job to
  `maxReplicas` and back. 09.01 composes metrics-server, Traefik,
  kube-prometheus-stack, Argo CD, Argo Rollouts, KEDA, Kyverno and the Velero
  controller under the Bookstore prod overlay. The transcripts carry the run
  URL, and the chapters replace their not-run labels with the captured output.
  The runs found three things the lab host could not: a curl Pod on a GitHub runner
  cannot resolve cluster names until the VM's DNS search domain is dropped from
  the kind nodes, the KEDA operator is refused by the Bookstore's default-deny
  policy, and the Kustomize base and Helm HPA still list a Pods metric that
  nothing serves.
- `examples/security-lab/evidence/`: the captured runner output for 06.01, 06.04
  and 09.01. Still cited, not run: 09.01's GitOps form with a Git remote, the
  canary release, the backup and restore, and the node drain.
- `bookstore-release.yml`: dispatch one service through the reusable
  pipeline with publish on (signing, provenance, SBOM attestation) and open a
  promotion PR. Default branch only.
- ADR 0009: security-first, no unlearning, one exceptions registry (which
  extends ADR 0005), the gates, Kubernetes 1.37 and no clusters on AWS or GCP
  during the rewrite.
- Real working `app/catalog/` Go service (Postgres-backed, instrumented,
  tested, benchmarked) — promotion from the Phase 16 stub.
- `BENCHMARKS.md` with k6 latency results against `catalog/`.
- Part 18, DevSecOps in practice: the skeleton in
  `full-guide/18-devsecops-practice/` (an index page that plans twelve
  chapters, none written yet) and its entry in the guide's table of
  contents. Each chapter arrives after its lab has run. The design is
  `docs/design/2026-12-11-devsecops-practice.md`.
- ADR 0010: Part 18 owns the practice and programme layer around the controls
  Part 05 teaches, no existing chapter is renumbered, and labs run on GitHub
  Actions runners with nothing on a cloud account.
- The Part 18 marker rule: `static_gate.py` allows the insecure-on-purpose
  marker in `18-devsecops-practice/` chapters under exactly the Part 05 rules
  (a lab-owned namespace, never `bookstore`, `default` or none), the
  admission gate inherits it, `test_gates.py` mirrors the Part 05 cases, and
  `docs/security-first-authoring.md` sections 3 to 5 say so.
- `lab-on-runner.yml`: a generic job, `lab-generic`, that runs any script under
  `examples/security-lab/labs` on a runner when the `script` input is set,
  with `chapter` for the transcript header and `cluster` (`kind` or `none`).
  It validates both text inputs against strict patterns, passes every input
  through `env:`, and uploads the transcript as the artifact `lab-<script>`.
  The three named lab jobs behave as before when `script` is empty.

- Nineteen chapters, each written after its lab ran (PRs 45 to 51, 53 to 61,
  63, 65 and 66). Part 18 is complete at twelve chapters: threat modelling,
  the lifecycle and operating model, maturity and metrics, vulnerability
  management, dependency attacks, application security, API security and DAST,
  the pipeline as a target, runners and repository governance, secrets
  practice, posture and compliance as code, and detection engineering. The
  other seven sit in existing Parts: 06.07 SLOs and error budgets, 10.07 IaC
  scanning and cloud IAM guardrails, 10.08 self-managed and bare metal, 11.11
  secret delivery patterns, 11.12 PKI and workload identity, 12.09 securing LLM
  serving and the model supply chain, and 12.10 securing agents and MCP
  servers. The guide now has 142 chapters in 17 Parts that hold chapters, 130
  of them in Parts 00 to 15.
- Part 18 integration. The static and registry gates read Part 18 (see
  Changed), the Part 18 index links all twelve chapters, the guide's table of
  contents lists them and the four chapters in Parts 10 to 12 that it had
  missed, Appendix B has 29 Part 18 terms, and Appendix D has a Part 18
  section with each chapter's primary sources.

### Changed
- The static gate and the registry gate no longer skip Part 18. Both skips
  dated from the first gate commit, when the planned Part 18 was another
  subject. `extract_blocks.py` and `registry_gate.py` read the Part,
  `18-devsecops-practice/` is on `.github/security-gates-enforced.txt`, and the
  tests that asserted the skip now assert the Part is read. Run over the whole
  guide, the static gate judged 786 of 786 blocks in scope with 0 failures, and
  the registry gate passed.
- 00.08 and the Bookstore threat model said the insecure-on-purpose marker is
  for Part 05 only. They now say Part 05 and Part 18, as the gate does.
- Counts: the README and the about page say 17 Parts and 142 chapters, 15.12
  and the Part 17 outline say what is true of Parts 00 to 15 (130 chapters, and
  100,290 words in Part 12's ten).
- Part 10's GKE steps ran on a live GKE 1.37.1-gke.1552000 cluster on
  2026-11-04. What ran is labelled in each chapter, and the claims the run
  disproved are corrected: Secret reads leave no audit entry by default
  (10.01), the provisioning steps assume a regional cluster and a published
  image (10.02), the Workload Identity egress rule depends on the dataplane
  (10.03), the GKE default StorageClass and snapshot driver (10.05), and the
  Autopilot and Spot wording (10.06). Chapters 05.00, 06.01, 06.02, 07.05,
  11.10, 13.04 and the Part 16 and 17 READMEs get their GKE claims fixed too.
- The GKE lab is hardened and the hardening is verified live: Dataplane V2,
  Secure Boot, a public API endpoint limited to `authorized_cidrs`, refused
  bindings to `system:authenticated`, and `verify.sh` running non-root in
  `restricted` namespaces with a NetworkPolicy check (12 of 12 pass).
  Private nodes with Cloud NAT, Secrets encryption with a KMS key and Binary
  Authorization are opt-in variables, off by default.
- Chapters 05.07 and 13.02 label the namespaces that relied on the old
  default, since an unlabelled namespace now refuses a privileged Pod.
- The Bookstore broker has no `guest` account. RabbitMQ takes its login from
  the `db-credentials` Secret (`RABBITMQ_DEFAULT_USER`,
  `RABBITMQ_DEFAULT_PASS`), and orders and payments-worker read `AMQP_URL`
  from the same Secret by `secretKeyRef`. The keys sit in the existing Secret,
  so the ADR 0007 counts hold: Helm 49, Kustomize 45, 49 and 48. The raw
  manifests, the Kustomize base and the Helm chart carry the same keys, and
  `paymentsWorker.amqpUrl` is gone from the chart values. Postgres now lists
  its three keys one by one instead of `envFrom`, so the broker login stays
  out of its environment. A Secret supplied out of band (prod) needs six keys.
- Part 03 ch.02 has a new section, The broker login, that explains those keys and where the Bookstore reads them.
- orders and catalog log an error class (`error_class`) when the Postgres
  connect call fails, not the driver's text, as Part 06 ch.02 asks.
- Every `emptyDir` in the raw manifests, the Kustomize base and the Helm
  templates has a `sizeLimit`; the two teaching Pods (`01-`, `02-`) were the
  last without one. Chapter 01.01's baseline shows the cap, and its `fsGroup`
  text says the need depends on the storage driver.
- Whole-guide sweeps after the rewrite. Every `link-later` marker is a
  link, 10.04 and the glossary name Traefik where they named ingress-nginx,
  10.02 says why the platform tree pins EKS module v20, the README status
  and the chapter counts (123 in Parts 00 to 15) match the tree, the Part 00
  and Part 05 contents lists and the Appendix F tag index include the new
  chapters, and `.gitattributes` no longer union-merges
  `security/namespace-exceptions.yaml`.
- The Part 16 README names no private lab host.
- A second audit sweep made the chapters say what they run. 05.01 runs
  anonymous requests and a Pod certificate with a lab signer on kind. 05.08
  runs the audit policy on a throwaway kind cluster and reads the log, as a
  third recording beside its Falco and Trivy Operator runs. 05.03 runs a
  `not_affected` VEX statement that suppresses a finding. 05.04 teaches the
  KMS v2 wiring from the upstream page, cited and not run, and 05.05 shows the
  SELinux and Security Profiles Operator shapes, cited and not run. Pointers
  that named a chapter for something it does not teach now name the one that
  does, and `docs/design/2026-10-29-security-first-rewrite.md` section 5.8.1
  lists where the coverage maps still fall short of the tree.
- The Bookstore Kyverno policy uses the rule-level `failureAction` in the raw,
  Helm and Kustomize copies, checked with a server dry run against the chart
  3.9.2 CRD. The Grype ignore entry is scoped to its package and dated, and the
  expiry stage reads it.
- `examples/` joins `.github/security-gates-enforced.txt`, and the nine
  pod-template files the static gate could not judge (two ML manifests, six
  kind configs, the operator's `config/default`) are allowlisted with how they
  were checked. `.github/scripts/check_link_later.py` fails a `link-later`
  marker whose chapter now exists.
- `SECURITY-SCAN.md` is rewritten around the exceptions registry
  (`.trivyignore.yaml` and `security/namespace-exceptions.yaml`). It corrects
  the platform RBAC count, the Backstage entry and the "permissive examples"
  principle, and records what a real pipeline run has and has not proved.
- README says the guide is being rewritten security-first and which chapters
  are done.
- 06.01 installs node-exporter in a namespace of its own, `node-exporter`,
  through the chart's `prometheus-node-exporter.namespaceOverride`. That
  namespace is the registered exception, at `privileged`. `monitoring` stays
  at `restricted`, which fixes a privileged component sharing a namespace
  with Prometheus, Alertmanager and Grafana. The registry entry, the chapter,
  the lab transcript and the install hints in the Helm and Kustomize trees
  follow. The renders still hold: Helm 49, Kustomize 45, 49 and 48.
- The Bookstore NetworkPolicies let the app reach its own data tier. They
  admitted only catalog to postgres and nobody to redis, so orders, the
  migration Job and the catalog cache timed out on a cluster that enforces
  policy (kind v0.33.0's kindnet does). `allow-catalog-to-postgres` becomes
  `allow-data-tier-ingress`; the count stays at 10.
- The Bookstore Ingress moves from the retired ingress-nginx to Traefik, the
  controller Part 02 ch.04 installs. `50-ingress.yaml` (raw, Kustomize base,
  Helm template) is the portable form: class `traefik`, `Prefix` paths, no
  annotation. The services serve `/books` and `/orders` while the UI calls
  `/api/books` and `/api/orders`, so the prefix has to be stripped at the
  edge, and Traefik does that with a Middleware, which is a custom resource.
  It ships as `50-ingress-traefik.yaml`, the Helm value
  `ingress.traefikRewrite.enabled` and the Kustomize component
  `traefik-rewrite`, all off in the default renders. The ADR 0007 counts hold:
  Helm 49, Kustomize 45, 49 and 48. The NetworkPolicy header says kindnet
  enforces policy since kind v0.24.0, and the Helm value
  `networkPolicy.ingressControllerNamespace` defaults to `traefik`.
- The production overlay and `values-prod.yaml` size the namespace quota to
  their own replicas. The dev-shaped quota refused postgres and the
  migration Job.
- **Kubernetes 1.37 is now the target version** (was 1.35, which reaches
  end of life on 2027-02-28). Toolchain pins move with it: kubectl
  1.37.2, Helm 3.22.1, kind v0.33.0 (default node image
  `kindest/node:v1.37.0`, pinned by digest in the binary), k3d v5.9.0
  with `rancher/k3s:v1.37.1-k3s1`, and standalone kustomize v5.8.1.
- EKS Terraform defaults to 1.37 with Karpenter 1.15.1 (the only line
  its compatibility matrix allows on 1.37) and the extra controller IAM
  it needs. Not yet re-run on AWS; the 1.35 smoke test stands as
  history. GKE pins 1.37.1 on the Regular channel.
- The example operator moves to client-go v0.37.2, controller-runtime
  v0.25.2, controller-gen v0.22.0 and envtest 1.37.0.
- Chapter text updated for what 1.36 and 1.37 changed: etcd 3.6+
  (`etcdutl` for snapshot status and restore), IPVS deprecated in favour
  of nftables, native sidecars, SELinuxMount, HPAScaleToZero, removed
  metrics and feature gates, and support windows.

- The prod image pins move out of `overlays/prod/kustomization.yaml` into a
  Kustomize Component, `overlays/prod/images/`, that holds only the `images:`
  list. The first real run of `bookstore-release.yml` ran `kustomize edit set
  image` on the whole overlay and turned a one-line pin into 143 added and 145
  removed lines, which no reviewer could read, in a PR whose merge is the
  production deploy. The prod render is byte-identical (48 objects). The
  promotion job now edits only that file and fails if it changes any other or
  more than 8 lines.
- The promotion PR carries the real owner, repository and digest in its body,
  with a `cosign verify` that matches the signing identity exactly (branch
  included) and a `gh attestation verify`. A PR opened with `GITHUB_TOKEN`
  triggers no workflows, so a new `checks` job dispatches
  `example-trees-check.yml` and `security-gates.yml` on the PR's branch.
- The runtime gate (G4) deploys the prod overlay with its image pins pointed at
  the images it built, so a promoted digest does not break it.
- OpenSSF Scorecard runs on a dispatch from the default branch, not only on a
  push, so the release workflow gets a score.
- The `sast` job no longer tries to upload the CodeQL database. It has no
  `security-events` permission, so the first release run retried the upload
  for nearly two minutes and left an error annotation on a green job.
- Chapter 07.03 (steps 3, 8, 10, 12 and 13) and `evidence/07-03.txt` record
  the first real signing and promotion instead of reading them: the signature,
  SBOM attestation and provenance verified from outside, Scorecard's first
  score (6.7 / 10), what Harden-Runner and CodeQL showed, and the five defects
  the first release run found, including the promotion PR that rewrote 288
  lines. The end of step 12 lists what is still unproven. SECURITY-SCAN.md
  section 8 is updated to match.
- The promotion PR's `gh attestation verify` pins the identity with
  `--cert-identity`, because `--repo` alone accepts any workflow in the
  repository. The workflow header and the PR body now say what GitHub did with
  the bot-opened PR's `pull_request` runs: created them with no jobs and left
  them at `action_required`.
- The prod overlay pins `catalog` and `orders` to the signed digests that
  `bookstore-release.yml` pushed (promotion PRs 10 and 12). `payments-worker`
  and `storefront` still name the placeholder registry.
- The promotion PR body no longer says the dispatched checks "appear below".
  The third release run (`orders`) showed they run and pass on the PR's
  branch but stay out of the PR's own Checks tab. The body now links the
  branch's runs page and says so. The reworded text has not run in Actions.
  Chapter 07.03 and `evidence/07-03.txt` add that run, correct the step 13
  table and the Honesty note to match what each run found, and say what is
  still unproven, including that `main` requires no review or check.
- Part 01 Core workloads (01.02 to 01.08) is rewritten security-first on the
  01.01 baseline, with threats and controls in each chapter and lab evidence
  checked by the evidence gate. The admission gate judges a registered
  namespace at its registered level only for the chapter it names, and
  `01-core-workloads/` joins the enforced list.
- Part 03 Configuration and storage (03.01 to 03.05) is rewritten
  security-first, with the 03.02 lab run on a kind cluster and
  `03-config-and-storage/` joins the enforced list.
- Part 10 Cloud and managed Kubernetes (10.01 to 10.06) is rewritten
  security-first, and `10-cloud-and-managed-kubernetes/` joins the enforced
  list.
- Part 00 Foundations (00.01 to 00.08) is rewritten security-first, with 00.08
  Security foundations and the threat model in `examples/bookstore/THREAT-MODEL.md`;
  `00-foundations/` joins the enforced list.
- Part 02 Networking (02.01 to 02.06) is rewritten security-first, with the
  Ingress and Gateway API chapters on Traefik and `02-networking/` joins the
  enforced list.
- Part 15 Day-to-day production ops (15.01 to 15.12) is rewritten
  security-first, with 15.09 as the home for breakglass, and
  `15-day-to-day-production-ops/` joins the enforced list.
- Part 14 EKS in production (14.01 to 14.17) is rewritten security-first, with threats and controls in each chapter, the Terraform validated offline and nothing run on AWS, and `14-eks-in-production-a-to-z/` joins the enforced list.
- Appendix A to F is rewritten security-first (the kubectl cheat sheet loses
  its exam section). It holds no manifest for the manifest gates to judge, so
  it stays off the enforced list, and the lab-evidence gate checks its lab
  records.
- Part 06 Production readiness (06.01 to 06.06) is rewritten security-first,
  with the 06.05 PodDisruptionBudget drain run on a three-node kind cluster,
  and `06-production-readiness/` joins the enforced list.
- Part 13 Grand capstone (13.01 to 13.12) is rewritten security-first, with
  threats and controls in each chapter, scoped Crossplane provider RBAC,
  TLS-only Kafka, and `13-grand-capstone-bookstore-platform/` joins the
  enforced list. Heavy stacks were validated with `helm template` and server
  dry runs, and nothing ran on AWS or GCP.
- Part 04 Scheduling (04.01 to 04.03) is rewritten security-first, with real
  labs on a three-node kind cluster, and `04-scheduling/` joins the enforced
  list.
- Part 07 Delivery (07.01, 07.02, 07.04 and 07.05) is rewritten
  security-first, with the Helm, Argo CD and Argo Rollouts runs recorded on
  kind (07.03 landed earlier), and `07-delivery/` joins the enforced list.
- Part 11 Advanced production patterns (11.01 to 11.10) is rewritten
  security-first. The example operator's missing `/convert` route is
  registered and its manager ran on kind, and
  `11-advanced-production-patterns/` joins the enforced list.
- Part 08 Day-2 operations (08.01 to 08.05) is rewritten security-first, with
  the 08.01 drill and the 08.04 quota and tenant refusals run on a three-node
  kind cluster, and `08-day-2-operations/` joins the enforced list.
- Part 05 Security (05.00 to 05.10) is rewritten security-first, from four
  chapters to eleven, with each lab run as attack, harden, re-attack and
  evidence on kind, and `05-security/` joins the enforced list. The full
  Kyverno, Gatekeeper, Falco and Trivy Operator installs were marked not run
  then; the heavy labs entry below records their later runs.
- Part 09 end-to-end Bookstore (09.01) is rewritten security-first: the core
  Bookstore runs behind Traefik under `restricted` on a kind cluster, with the
  edge answer, a NetworkPolicy refusal and a restricted refusal captured, and
  `09-end-to-end-bookstore/` joins the enforced list.
- Part 12 Kubernetes for machine learning (12.01 to 12.08) is rewritten
  security-first, with the default-deny, Kueue and JobSet runs recorded on a
  kind cluster, GPU behaviour cited and not run, and
  `12-kubernetes-for-machine-learning/` joins the enforced list. The MLflow
  tracker image is built on `python:3.14-slim` (pinned by digest) with MLflow
  3.17.2 and 94 pinned packages, and its Python packages scan clean at
  CRITICAL and HIGH; the training image drops pip as the serving image does.
- Heavy labs in Parts 05 and 06 (05.05, 05.07, 05.08, 06.01, 06.04) run for real on a three-node kind cluster, with captured output in place of the not-run labels, and the catalog, storefront and payments-worker spreads honour node taints (`nodeTaintsPolicy: Honor`).

### Fixed
- CI (PR 52): Go 1.26.12, patched `golang.org/x/net` and compress modules, and
  gitleaks scoped to `HEAD`, so a false positive on another open branch no
  longer fails every pull request.
- The GKE lab budget counts spend before credits; it measured spend after
  credits, so on a promotional credit it never alerted. Its filter uses the
  project number, which removes a diff on every plan.
- The GKE cluster now waits for the node role grants and the budget, so a
  failed grant (the Cloud Resource Manager API was off on a fresh project)
  stops the apply before anything bills.
- Standalone EKS add-ons (kube-proxy, CoreDNS, EBS CSI) now follow
  cluster upgrades through an `aws_eks_addon_version` lookup; with
  `addon_version = null` they stayed on their create-time build.
- The vpc-cni `moved` block now targets `before_compute["vpc-cni"]`.
- The ML pipeline's kubectl image (`bitnami/kubectl:1.31.1`, no longer
  published) is replaced by Chainguard's kubectl image, pinned by digest.
- The Bookstore hostname spread sets `nodeTaintsPolicy: Honor` on catalog,
  storefront and payments-worker (raw manifests, Kustomize base, Helm
  helper). On a three-node kind cluster the tainted control-plane node
  counted as an empty domain, so catalog's third replica stayed `Pending`.
  A server dry run on Kubernetes 1.37 accepts the field and refuses other
  values, and with the field set all three replicas schedule on the two
  workers. The renders still hold: Helm 49, Kustomize 45, 49 and 48.

## [1.0.0] — 2026-05-23

First stable cut. The guide, the four example trees, and the build
discipline are all considered durable from this tag forward; subsequent
changes follow semver.

### Added
- **Parts 00–15 / 115 chapters** of the comprehensive zero-to-production
  Kubernetes guide, all anchored on one evolving Bookstore example.
- **Four example trees:**
  - `examples/bookstore/` — canonical, kind/k3d-local (Parts 02–08)
  - `examples/bookstore-platform/` — multi-tenant Platform v2 (Parts 12–13)
  - `examples/bookstore-platform/terraform/` — EKS infrastructure
    (live smoke-tested on EKS 1.35 in `ap-south-1`, ~$0.20 spend)
  - `examples/bookstore-platform/terraform-account-baseline/` —
    account-wide AWS guardrails
- **Phase 16 learning-experience improvements**: per-chapter learning
  metadata, self-assessment exercises with collapsible answers, Go
  service stubs, concept-map + tag-index appendix, MkDocs Material
  site, CI for example trees.
- **GitHub Pages deploy** at <https://abd-ulbasit.github.io/bookstore-kubernetes-guide/>
- **CI quality gates** on every push to `main`:
  - `mkdocs build --strict` (no broken internal links)
  - `mermaid.parse()` against every diagram (mermaid 10.9.1, same as
    production) — catches "Syntax error in text" before deploy
- **Nightly + PR-time CI** on the example trees:
  - `helm lint` and `helm template` count (49 manifests)
  - `kubectl kustomize` overlay counts (45/49/48 for dev/staging/prod)
  - `terraform fmt -check` + `terraform validate` on all three trees
  - `go vet` + `go build` on every Go service
  - Leak-scan for machine paths, real account IDs, real emails
- **Architecture Decision Records** (7) under `docs/adr/`
- **Smoke-test post-mortem** at `docs/lessons-from-smoke-test.md`
- **GitHub Codespaces** dev container at `.devcontainer/`

### Fixed (post-1.0 patch-style fixes that landed in the same week)
- 12 broken mermaid diagrams (`;` parsed as sequence-diagram statement
  terminator, parens in unquoted edge labels, `.` in dotted-edge labels,
  literal `\n` rendering as text).
- 8 misaligned ASCII diagrams (off-by-one box borders).
- Mobile rendering: thin scrollbar visible on overflowing code blocks
  at viewports < 768px (was invisible by default).
- CI `go-services` matrix: `fail-fast: false` + `go.mod` existence check
  so a placeholder service dir (`auth/`) doesn't cancel the other seven.

### Security
- No machine-specific paths, hardcoded account IDs, or real credentials
  in any guide content. Enforced by the `leak-scan` CI job.
- Restricted Pod Security by default everywhere; two documented
  privileged-namespace exceptions for Falco and the Cilium agent
  (see [ADR 0005](docs/adr/0005-restricted-psa-default-with-exceptions.md)).

[Unreleased]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/compare/v1.0.0...HEAD
[1.0.0]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/releases/tag/v1.0.0
