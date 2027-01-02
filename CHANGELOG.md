# Changelog

All notable changes to this project will be documented in this file. The
format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and
versions follow [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Security
- Chapter 13.02 once said the provider identity cannot read Secrets; on a
  real install with the RBAC manager on, it could read and change every one.
  The chapter now installs Crossplane with `rbacManager.deploy=false`, and the
  provider-kubernetes identity can no longer get, list or watch any Secret.
  `crossplane/crossplane-rbac.yaml` holds the rules that replace the manager's,
  and the Argo CD Application sets the same value. The scope policy now also
  refuses a RoleBinding for any subject but the tenant's admin group, because
  tenant-admin reads Secrets and the provider could bind it to itself, and
  refuses a change to a namespace's tenant label. The chart still gives
  Crossplane's own ServiceAccount every Secret, `impersonate` on any
  ServiceAccount and more: the chapter now says to treat it as cluster-admin.

### Added
- Chapter 12.28, a retrieval service with an evaluation gate, with
  `examples/ask-books` and `labs/12-28.sh`: PostgreSQL with pgvector, a gate on
  118 committed questions, row-level security between tenants, a planted and a
  deleted document. The lab ran on a GitHub runner with small models on CPU.
  The guide
  is 202 chapters, 174 of them in Parts 00 to 15.
- Chapter 07.10, "Shipping software into a cluster you do not run": a signed
  offline bundle, a read-only preflight, an installer with one namespaced
  Role, a support bundle without secrets and the upgrade that skips a
  version, with a recorded lab and the programs in
  `examples/ship-to-customer/`.
- Chapter 20.08, "A process that takes days: durable workflows with
  Temporal": one order process that survives killed workers, undoes its
  steps, changes its code while orders are open and keeps customer data out
  of the engine's database, with a recorded lab and the program in
  `examples/services/fulfilment/`.
- A lab that a script runs now says so, "Run it with its script.", before the
  blocks it quotes, and "How to use" explains the two kinds of lab. A unit test
  asks for the sentence where a chapter calls a function that only its lab
  script defines (Parts 16 and 17 are not covered).
- Typed labs say what a reader fills in: placeholders, variables and file
  names that were missing in Parts 05, 10 to 15 and appendix C.
- A weekly job asks the registries whether every digest written as a full
  image reference still answers. Pins split across chart values, `--set` flags
  or a `digest:` field are not asked.
- Appendix E has a fourth path, for Go services, controllers and an LLM
  platform: 21 chapters, about 35 hours.
- 05.07 "Removing an engine" shows the commands that remove Kyverno, in the
  order the lab recorded.
- 11.11 shows the command that applies the Pod again after step 31, which
  step 32 needs.
- "How to use this guide" and 00.07 give the zsh setting that lets a reader
  paste command blocks that hold comments.

### Changed
- Chapter 15.08, "Feature flags and dark launches", is rewritten around a
  recorded kind lab on OpenFeature and flagd: flag delivery time against a
  rollback, outages, bad values, a kill switch and removing a flag, with the
  service in `examples/services/flags/`. The 60-second kill switch and
  safe-default claims are corrected, and the Flagsmith steps moved to the
  example folder's README, marked as not run.
- Self-tests: the answers are in fold-outs under their questions. In 24
  chapters they were visible under the question or listed further down, 05.10
  had none, and in 05.02 and 08.02 one answer each showed below an empty
  fold-out. A site test checks this.
- The site serves Roboto and Roboto Mono itself instead of loading them from
  Google Fonts. A reader who blocks Google Fonts now gets the same type, and
  long diagram labels stay inside their cards. Every page of the guide (not
  `404.html`) preloads the two Latin files that it always shows.
- Most chapters have a switch under the title, "Full | Essentials". Full is
  the default and shows what the chapter showed before. Essentials closes the
  sections that a first reading can skip (their titles open them) and shows
  the first lines of long blocks. 196 of 199 chapters have it; in the median of
  those the page at 1440 px goes from about 34,300 px to about 19,700 px. The
  choice is kept in the browser. See ADR 0014.
- Headings on the site, its list of headings and its search results no longer
  end in "(Mermaid)" or "(ASCII)". The Markdown and every anchor are unchanged.
- The concept map in Appendix F was one picture too wide to read. It is now one
  map of how the Parts build on each other and 16 small maps of their concepts,
  with a dashed box where an arrow comes from another Part.
- A card of the start page shows one figure for its hours. The longer figure
  stands under the cards and in "How to use this guide".
- An enlarged drawing is no longer made bigger than the window holds, and
  "Whole drawing" shows one that is larger than the window.
- Printing leaves out the copy buttons of code blocks.
- The "not found" page links the start page and the table of contents.
- The site's name has a colon where it had a dash, like the start page.
- The capstone moves from Kueue 0.17.0 to 0.21.2 and from
  `kueue.x-k8s.io/v1beta1` to `v1beta2` (`cohort` is now `cohortName`).
  13.02 says what to change in `v1beta1` manifests. The `labs/13-02.sh`
  script is new and records the whole hands-on on a kind cluster, with
  Crossplane installed and the sample tenant brought up. Part 12 ch.03 keeps
  0.17.0 for its own steps.
- Chapter 20.03, step 4: the report runs exactly twice from its own pgbench
  client. As a weight in the mix it was missing from about one run in seven.
  The lab was recorded again and the chapter's figures follow.

### Fixed
- Typed steps that failed or could not be followed: 11.02 ran no envtest
  specs with a relative `--bin-dir`; 11.07 used the Chaos Mesh chart before
  adding its repository; 12.04 loaded an image into the wrong kind cluster;
  12.06 and 12.07 never built the serving image; 13.05 deleted a key file it
  read later; 13.06 wrote Secrets before their namespace and patched a
  Deployment before it existed; 13.07 sent a URL that curl rejects.
- Numbered citations in 10.05 and 11.12 keep their brackets on the site. In
  10.05 "unlimited [6]" read as "unlimited 6".
- 05.07 removes Gatekeeper with `xargs -r`, and the 05.06 lab script now
  deletes its node-proxy ClusterRole as well as the binding.
- Self-test answers render on the site. Code, bold, links and lists showed as
  Markdown source in more than half of the fold-outs, and placeholders such as
  `<pod>` were read as HTML and disappeared. Question numbers that started
  again at 1 count on. Answers no longer appear in search results or carry
  glossary marks, and the answers of Appendix G render on GitHub.
- Hands-on steps in 00.04, 05.04, 05.06, 05.07 and 05.10 can be followed by
  hand: helpers are defined, files named, variables set and missing commands
  shown. 05.06 section 6 and 11.11 say which blocks report a script.
- Manifests that were applied but never named are named in 02.04, 05.02,
  06.06, 10.06, 11.09, 14.09 and 14.12, and 10.04, 10.06 and 14.06 say which
  variables to set.
- 15.10's quick reference applies the file that the chapter saves, and 15.09
  says what `breakglass-binding.yaml` is.
- A trailing comment on a `sleep` in 05.07, and two apostrophes in comments in
  10.06, no longer break the pasted block in an interactive zsh.
- The lab of 13.05 and 13.06 runs Kafka's own Connect worker with the Debezium
  plugin from Maven Central, checked by its SHA-512. It used Debezium's image
  by digest, and quay.io lets the older digests of that rebuilt tag expire.
  13.05 and 13.06 were recorded again.
- The block in 05.07 that removes Kyverno was run as printed (step 17i).
- `labs/05-07.sh` can be started by the `lab-on-runner` workflow.
- 07.03's pre-commit step removed `/tmp/bookstore` before it wrote there. It
  now works in a folder that it makes itself.
- 02.08 showed self-test question 3 as two items, because a line began with
  "30.".
- The clean-up of 18.09 removed whatever `GNUPGHOME` named, which could be the
  reader's own keyring. It now removes only the folder the lab made. Clean-up
  commands in 00.02, 07.02, 11.08 and 13.05 are guarded against an empty
  variable or a folder of the reader's own.
- Part 17 gives the CPU counterpart as 12.11 to 12.27.
- The line and hour figures of Appendix G match the chapter files again, and
  the page says when they were counted.
- Chapters of Parts 00, 05 and 06, where a reader following the text did not
  get the result: files that were applied but never saved or created,
  variables and placeholders that nothing set, commands that were described
  but not shown, reads that came before the thing was ready, and a catalog
  rollout in 05.01 that could not finish without redis and its Service.
- Chapter 06.04 step 0: the approval loop failed on a client certificate
  request, and a second run overwrote the saved kubelet file.
- Chapter 00.07: the watch of the first Pod now has its own block, with the
  way to stop it.
- Two arrows of the concept map pointed the wrong way: CI/CD builds on supply
  chain (07.03 lists 05.03 as a prerequisite), and fleets build on Argo CD
  (11.06 lists 07.04).
- Appendix C said that beta APIs are on by default. A beta API that is new
  since Kubernetes 1.24 is off.
- Part 17 said that Part 12 has 25 chapters. It has 27.
- The start page and "How to use this guide" link the page on `make lab-start`
  and `make lab-check`.
- Chapter 13.02 said a deleted NetworkPolicy returns within about a minute.
  provider-kubernetes checks every 10 minutes by default, and the lab measured
  just under that.
- Chapter 11.10's quiz said an edited ResourceQuota is reverted within
  seconds. With provider-kubernetes it waits for the next poll, 10 minutes by
  default.

### Security
- `examples/gke/terraform`: the lab subnet now sends VPC Flow Logs (10 percent
  sampling, 10-minute aggregation, `enable_flow_logs`, billed per GiB) and
  states Private Google Access, and both node pools name `COS_CONTAINERD`.
  This clears Trivy's GCP-0029, GCP-0054, GCP-0075 and GCP-0076. Chapter 10.11
  adds a recording of the change after step 7, and `labs/10-11.sh` reads the
  root its steps 2 to 7 were recorded on from git history. Not applied to a
  real project.
- The platform catalog image moves to `distroless/static-debian13:nonroot`.
  distroless no longer builds the Debian 12 tags, and the old image carried
  four fixed Debian advisories (`tzdata`, `ca-certificates`). Chapter 07.08
  records the change as steps 23a to 23e from the new
  `labs/07-08-base-bump.sh`, and `labs/07-08.sh` pins `KO_BASE` to the same
  base.

### Fixed
- Commands that could not be run as the text had them, in Parts 01, 03 and 04:
  files that were never saved or applied (01.08, 03.04, 03.05, 04.01),
  placeholders in place of values (03.05, 04.02), images that no step built or
  loaded (01.04, 04.03), and reads that came before their object was ready.
- Chapter 01.02: a Pod that is not ready stays in its EndpointSlice with
  `ready: false`; the chapter said it was removed. Chapter 01.03: the quota
  stops counting a Pod once it has failed.
- Chapter 04.02: the hard spread of the shipped files schedules since they set
  `nodeTaintsPolicy: Honor`; the step that shows it failing now removes that
  line first. Chapter 04.03, section 2, no longer says that two Pods wait.
- `labs/03-06.sh` takes `LAB_KEEP=1`, which leaves its result in the cluster.
- Chapters of Parts 08 and 09, so that their own commands give the stated
  result. 08.01 creates a cluster with two workers for its drain. 08.02 gives
  the answers to the prompts without a bucket and puts your API server's
  address into the policy. 08.03 waits for each debug container and each stalled
  rollout, and its copy command names a container and a copy. 08.05 waits for
  the failover instead of watching without end. 09.01 lists metrics-server among
  the components, gives Kyverno's install and the two edits of the prod overlay
  as commands, names four files to save and waits for Prometheus, KEDA and the
  policy reports. It also says which blocks of 06.04 to run for KEDA.
- Chapters of Part 07, the same way. 07.02 no longer watches without end and
  runs its scans in a subshell, so that later steps still find the files. 07.04
  gives `argocd admin settings rbac can` its `--namespace`, shows the commands
  for the probe Application and removes Argo CD after the objects that need it.
  07.05 applies the database migration before the canary, waits for the first
  revision and for Prometheus, and no longer uses `kubectl get -w`.
- Chapter 09.01: the kind config publishes ports 80 and 443 on 127.0.0.1 only,
  not on every interface of your machine.
- `make lab-start CH=09.01` stops before it deletes a used cluster if another
  program has port 80 or 443. Before, the creation failed after the deletion.
- Chapter 11.01 creates its cluster before the first command that needs one, and
  not after cert-manager is installed. It ends the outage of its failure lab
  before the NetworkPolicy test, starts that test's two clients, puts your
  node's address into the policy, and says what the operator's own Pod answers.

### Added
- `make lab-start CH=02.03` brings a local kind cluster to the first step of a
  chapter's lab, `make lab-check CH=02.03` checks the result point by point, and
  `make lab-list` shows the chapters that have both: 00.07 and 00.08, all of
  Parts 01, 02 and 03, 04.01 to 04.03, 05.00 to 05.02, 05.05, 05.07, 05.08,
  05.10, 06.01 to 06.06, 07.01, 07.02, 07.04, 07.05, 08.01 to 08.05 and 09.01.
  Each has one small file in `examples/labs` that names the chapter's own
  commands and copies none. The Part 04 labs and 08.01 use a three-node
  cluster, and lab-start refuses a cluster with another number of nodes or
  other published ports. For 09.01 lab-start makes only the cluster and the
  images. The `lab-commands` workflow proves every file on a runner: start,
  check, the chapter's commands, check, one thing broken, check, start again.
- Chapter 12.10, step 11: a passage on the agent-sandbox API
  (kubernetes-sigs/agent-sandbox v1.0.15), what it offers in place of the
  hand-built Pod and which controls stay with you. Not run.
- Meanings in the text. The first use of a glossary term in a chapter has a
  dotted underline, and pointing at it, moving to it with Tab or tapping it
  shows its definition and the chapter that covers it. Appendix B stays the only
  source, and each of its rows now has an address of its own.
- A start page with one start and five goals, each with its number of chapters
  and its hours: the times that the chapters give, added up. The longer figure,
  at the pace of Appendix G, stands under the goals and in "How to use this
  guide". `make start-page` reads both from the chapters and from the paths in
  Appendices E and G, writes them there too, and CI checks them.
  Path 2 of Appendix E now lists 04.05. The full
  table of contents, the description of the Bookstore and the instructions
  that were on that page are now [contents](full-guide/contents.md),
  [the Bookstore](full-guide/the-bookstore.md) and
  [how to use this guide](full-guide/how-to-use.md). Old links into the page
  still work.
- `tools/reader`: 157 search questions with the chapter each should lead to, and
  tests of the search, the menu, the start page and the meanings, which CI runs
  on the built site (`make reader-test`, `make reader-test-site`). See
  [ADR 0013](docs/adr/0013-search-menu-and-meanings.md).
- Chapter 04.05, a scheduler plugin in Go and native gangs, with
  `examples/scheduler-plugin` and `labs/04-05.sh`: Filter and Score measured
  against configuration alone, a queueing hint, a second scheduler with its own
  role, two schedulers on one pool, and gang scheduling with PodGroups. The lab
  ran on a GitHub runner against KWOK fake nodes; no GPU is involved. The guide
  is 198 chapters, 171 of them in Parts 00 to 15.
- Chapter 12.27, a model release controller, with `examples/model-release` and
  `labs/12-27.sh`: a quality gate on a fixed question set and a traffic gate
  on the gateway's counters, in a controller that is killed after its writes.
  The lab ran on a GitHub runner with SmolLM2-135M on CPU. The guide is 199
  chapters, 172 of them in Parts 00 to 15.
- Chapter 12.26, an LLM gateway in Go, with `examples/llm-gateway` and
  `labs/12-26.sh`: streaming without buffering, cancellation, three clocks and
  write deadlines, queues per tenant by token cost, a reserved token budget and
  an EndpointSlice informer, each measured against its absence. The lab ran on
  a GitHub runner against model simulators; no GPU or model is involved. The
  guide is 197 chapters, 170 of them in Parts 00 to 15.
- Appendix G: shift mode for the gauntlet's app pack (`g-gauntlet.sh shift`).
  In a shift of up to 90 minutes the service is broken twice on a hidden
  schedule and one alert fires that needs no action. It ends with timings read
  from the alerts, the share of failed orders, and a report with a hand-over
  that a program checks for completeness, not for quality. CI now formats,
  vets and builds the pack's Go program. Recorded on GitHub-hosted runners.
  15.10 points to it.
- Chapter 11.19, a node repair controller, with `examples/node-repair` and
  `labs/11-19.sh`: from a node condition to a taint, a drain, a repair request,
  an acceptance Job and a return, with a hold time, a fleet limit and a
  breaker, on kind and KWOK. The lab ran on a GitHub runner; the repair service
  is a fake and no GPU is involved. The guide is 196 chapters, 169 of them in
  Parts 00 to 15.
- Chapter 10.13, an infrastructure repository run by a team, with
  `examples/infra-repo` and `labs/10-13.sh`: separate plan and apply
  identities for Terraform on kind, then a stale plan, two applies, a killed
  apply, a hand edit, lost state, a destroyed volume and a plan file that holds
  a password, each with its recovery. The lab ran on a GitHub runner; the
  GitHub side of the flow is cited, not run. The guide is 195 chapters, 168 of
  them in Parts 00 to 15.
- Appendix G: a sixth gauntlet pack, `app`, scenarios 41 to 46. A small
  service with PostgreSQL, Prometheus and Alertmanager is broken, and the
  exercise starts from the alert. The appendix adds the pack's notes, the six
  scenarios, their answers and a section on where a slow request spends its
  time, which 15.10 points to. Recorded on GitHub-hosted runners.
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
- Part 19, Running Kubernetes yourself: the layer under the API, worked on
  kind nodes, with six chapters each written after its lab ran (PR 82 for the
  Part, PRs 99 to 102, 104 and 113 for the chapters). 19.01 kubelet
  configuration, eviction and node resource managers. 19.02 cgroups v2, CPU
  throttling and pressure stall information. 19.03 the Pod start path, the
  container runtime and node debugging. 19.04 node maintenance, failure and
  replacement. 19.05 control-plane failure drills. 19.06 etcd and
  control-plane state: keyspace, backup, restore and rebuild. 19.07 follows in
  the round 3 entry below, and 19.08 is planned and stays a link-later marker.
  `19-running-kubernetes-yourself/` is on
  `.github/security-gates-enforced.txt` (PR 99).
- Three chapters in existing Parts, each written after its lab ran on a
  runner: 02.07 the Service data path: kube-proxy, nftables, conntrack and
  packets (PR 103), 03.06 CSI in practice: snapshots, clones, expansion and
  storage failures (PR 108), and 08.06 restore drills: Velero, data movement
  and cluster migration (PR 115). The guide now has 151 chapters in 18 Parts
  that hold chapters, 133 of them in Parts 00 to 15.
- Extensions to 23 existing chapters, each with a lab that ran and a
  transcript step range (PRs 70 to 77, 92, 94 to 97, 106, 107, 109 to 112 and
  116 to 119):
  - 00.02 image hygiene: `.dockerignore`, `COPY` against `ADD`, a deleted file
    recovered from a layer, a naive image against the hardened one, glibc
    against musl, and a base image policy with a digest drift check (steps 1a
    to 7a, PR 73).
  - 00.06 server-side apply in depth: a `managedFields` entry read field by
    field, client-side to server-side apply, a conflict between two managers,
    list types and merge keys, and who owns `spec.replicas` when an HPA scales
    (steps 1 to 8, PR 117).
  - 01.07 what a Job's failure rules do, read from the Job status:
    `podFailurePolicy`, `backoffLimit` counting, per-index limits, a success
    policy and `podReplacementPolicy` (steps 4a to 4k, PR 116).
  - 02.03 operating CoreDNS: a stub zone, cache counters, the loop plugin, the
    cluster-proportional autoscaler, NodeLocal DNSCache and the conntrack race
    (steps 6a to 6i, PR 97). The same PR corrects the IPVS and nftables text
    in 00.05 and 02.02.
  - 02.06 cluster-scoped policy above and below NetworkPolicy, with
    ClusterNetworkPolicy tiers on the `v1alpha2` API (steps 6a to 6h, PR 107).
  - 05.02 migrating a namespace to `restricted` in order, and a cluster-wide
    default with exemptions through the AdmissionConfiguration (steps 12a to
    12p, PR 75).
  - 05.06 human login to the API server through an identity provider: Dex, and
    a `jwt` authenticator in the AuthenticationConfiguration (steps 6a to 6i,
    PR 76).
  - 05.07 a Kyverno registry allow-list in two forms, mutate and generate
    rules, break-glass for a down engine, and a table for choosing between
    ValidatingAdmissionPolicy, Kyverno and Gatekeeper (steps 17a to 17h, PR
    72).
  - 06.03 continuous profiling as a fourth signal, from `pprof` to a stored
    profile in Pyroscope (steps 8a to 8g, PR 111).
  - 06.04 a Prometheus query served to the HPA, KEDA's Prometheus scaler, 1.37
    HPA behaviour, in-place Pod resize and VPA in place (steps 5 to 9, PR
    112). 09.01 now says the HPA's Pods metric was unserved and points at
    06.04.
  - 06.05 rollouts, drains and edge status codes measured through a Traefik
    ingress, and a roll with no spare accelerator (sections 6 to 11, PR 106).
  - 06.06 headroom for fast scale-up with a low-priority placeholder
    Deployment, the Cluster Autoscaler on fake nodes, and a CronJob that
    scales only the placeholder (steps 19a to 19o, PR 119).
  - 07.01 verifying a third-party chart by the route its publisher signs,
    reading its render, scanning, mirroring and pinning it (sections 1c to 1f,
    PR 70).
  - 07.04 refusing commits the project does not trust, by GnuPG signature
    verification in Argo CD 3.5.6 (section 6a, steps 10a to 10l, PR 74).
  - 08.03 node-problem-detector, a NotReady-node runbook and managed
    auto-repair (steps 11a to 11m, PR 77).
  - 08.05 deletion mechanics: three cascade modes, a stuck namespace taken
    down a ladder of five rungs, and an unavailable APIService that holds
    namespace deletion (steps 12a to 12n, PR 118).
  - 11.04 one real SVID read from Istio ambient, and the mTLS between two
    workloads (section 2b, steps 9a to 9h, PR 95).
  - 11.08 quorum, member and restore drills on three etcd containers (sections
    7 to 9, steps 7a to 9d, PR 92).
  - 11.10 the four DORA metrics from Git history and Argo CD history and
    health (steps 7a to 7l, PR 94).
  - 12.02 Dynamic Resource Allocation on kind with the example driver's fake
    GPUs, and DRA against the device plugin, time-slicing and MIG (steps 6a to
    6h, PR 109).
  - 12.06 routing to a pool of model servers with the Gateway API Inference
    Extension, and read-only diagnosis with K8sGPT (steps 12a to 12m, PR 110).
  - 13.09 highly available Prometheus without the operator, with a
    deduplicating receiver (steps 8a to 8i, PR 96).
  - 15.09 a break-glass grant inside Kubernetes that expires (steps 8a to 8k,
    PR 71).
- Round 3: five chapters, two extensions and what they corrected (PRs 120,
  121 and 123 to 127), each written after its lab ran. The guide now has 156
  chapters in 18 Parts that hold chapters, 137 of them in Parts 00 to 15.
  - 02.08 gRPC, streaming and a retry storm at the gateway (PR 125): a gRPC
    client pinned to one Pod by a ClusterIP Service and three fixes, server-sent
    event streams through Envoy Gateway v1.10.1 (the route timeout, idle
    timeouts and heartbeats, a buffering hop, a deleted backend Pod and a
    deleted gateway Pod), a retry storm counted at the backend (4.00 times the
    client load with three retries, 1.22 times with a retry budget), outlier
    detection, a circuit breaker limit, and ingress2gateway on 02.04's Ingress.
  - 04.04 configuring the scheduler and testing scale with fake nodes (PR
    124): a spread profile and a packing profile in one scheduler, reading a
    placement from the scheduler's log, 3000 fake Pods on 200 KWOK nodes,
    preemption, GPU capacity on fake nodes, the descheduler as a Job, and
    Karpenter's KWOK provider with a NodePool, a limit, consolidation and a
    disruption budget.
  - 06.08 platform alerting and Prometheus at scale (PR 126): the
    kubernetes-mixin and etcd mixin rendered without an operator (65
    Kubernetes alerts, 13 of them able to page), a Watchdog with a dead man's
    switch, platform SLOs for the control plane with promtool unit tests, a
    series explosion contained by a relabel drop and `sample_limit`, blackbox
    probes, and four firing drills: the scheduler stopped, a crash loop, a
    volume that fills and the dead man's switch.
  - 08.07 database recovery with CloudNativePG (PR 127): a checksum-verified
    install of cert-manager, CloudNativePG 1.31.0 and the Barman Cloud plugin
    0.16.0, a two-instance Cluster archiving WAL to an S3-compatible store,
    base and scheduled backups, a bad `DELETE` undone by a point-in-time
    restore into a new Cluster, a switchover and a failover with what a writer
    saw, a PgBouncer Pooler with a pause around a restart and around a
    switchover, backup alerts proved with promtool, archiving broken on
    purpose, and an offline major upgrade from PostgreSQL 16 to 18.
  - 19.07 upgrades you run: kubeadm, certificates, skew and removed APIs (PR
    121): a one-minor kubeadm upgrade of a two-node kind cluster from v1.36.4
    to v1.37.4, which certificates the upgrade renews and which it does not,
    the version skew policy as an upgrade order, removed-API detection with
    pluto, kubent and the apiserver metric, and a dated trap table for 1.33 to
    1.37.
  - Extensions, each with a transcript step range. 00.04 list and watch on the
    wire: bookmarks, streaming lists, continue tokens and the three kinds of
    410 Gone, and the relist an informer does (steps 6b to 6i, PR 120). 06.06
    load testing: open and closed k6 models, coordinated omission, the knee of
    a rate sweep, N+1 and zone-loss arithmetic, and a `predict_linear` alert
    on a filling volume (steps 19p to 19y, PR 123).
  - Corrections in other chapters. PR 120 changed 00.03 and 00.06, which said
    a resync recovers a missed event: a resync replays the local cache and
    sends no request, and a relist repairs a dropped or expired watch. PR 121
    changed 08.01, which said a kind node has no `kubeadm upgrade`, to say it
    runs one once its binaries are swapped and to link 19.07, and turned two
    link-later markers in 19.06 into links. PR 117 had corrected Appendices A,
    B and C to say an HPA's write to `spec.replicas` is recorded only once the
    HPA owns the field. PR 119 added section 5a to 10.06, headroom on managed
    clouds. PRs 123, 125, 126 and 127 add cross-references: 00.03, 01.08 and
    15.11 point to 06.06's load section (with a note in
    `docs/security-first-authoring.md` that its steps 19p to 19y keep their
    manifests in the lab script), 11.04 points to 02.08, and 03.06 and 10.05
    link 06.08 where they had markers, as do 08.05 and 08.06 for 08.07.
  - Lab reruns. 19.07 was recorded again after the second review added a `jq`
    check to the script, 04.04 after its first review, 08.07 after the second
    review changed the script (every changed number and block was updated), and
    00.04 after the second review and again after the admission gate refused
    `name: $NS` in a Namespace heredoc. 02.08 was recorded again after its
    stream reader was changed from `readline()`, which hid `IncompleteRead`, to
    reading one byte at a time, and the chapter was rewritten around the new
    run. 06.08's final recording followed the first review's script change.
    06.06's load lab was not run again after its second review, which changed
    the chapter text and the script's file mode only. 19.07 and 04.04 were
    recorded on a GitHub runner and the others on the lab host.
  - Gates and exceptions. The gitleaks configuration allows the two line
    shapes 19.07 prints (the tail of a certificate serial and a container image
    digest). 06.08 registers the namespace `p06-08-nodes` as `privileged` for
    the node-exporter DaemonSet's `hostNetwork`, with a matching Trivy ignore,
    both expiring 2027-11-30.
- Integration pass for the Part 19 chapters and the extensions. The guide
  contents lists 02.07 and says six Part 19 chapters are written. 00.05,
  01.03, 08.03 and 10.08 point down to Part 19, and Appendices A, D and E
  mention it. Appendix B has 33 more terms, in the section beside their
  neighbours and in a new Part 19 section, and its two IPVS lines now give the
  dates 02.02 and 00.05 give. Appendix F's tag index is rebuilt from the
  chapters' tags comments: 119 tags that span two or more chapters, against 85
  rows before. The counts in the README, the about page, Appendix B, Appendix
  F, 15.12 and the Part 17 outline are 151 chapters, 133 in Parts 00 to 15,
  and 118,235 words in Part 12's ten chapters, counted as 7cfc8abb counted
  them.
- Integration pass for round 3. The guide contents lists 02.08, 04.04 and
  06.08 and says seven of Part 19's eight chapters are written. The counts in
  the README, the about page, Appendix B, Appendix F and 15.12 are 156
  chapters, 137 of them in Parts 00 to 15. Appendix B has 22 more terms, each
  beside its neighbours, and its Version skew row gives the table 19.07 builds
  from the skew policy. Appendix F's tag index has 123 tags that span two or
  more chapters (119 before) and 317 single-chapter tags. Appendix D lists the
  14 chapters it lacked and gives Part 19 a table, and Appendix E places 02.07,
  02.08, 03.06, 04.04, 06.07, 06.08, 08.06, 08.07 and 19.01 to 19.07 in the
  Platform/SRE/ops track and 02.08, 04.04, 06.07 and 06.08 in the full arc.
  10.06 no longer says Karpenter runs only on AWS: the core project is
  multi-cloud, AKS node auto-provisioning runs its Azure provider, and the
  core repository holds the `kwok` provider that 04.04 runs. 13.10 says the
  `region` variable belongs to 13.09's dashboard and the cost dashboard has
  only `tenant`, and the cost dashboard's titles use parentheses where they had
  an escaped em dash. The Part 19 overview's three bullets are one bullet
  each again, and 08.01 points to 19.08.
- Round 4: six chapters and an extension to 12.08 (PRs 130 to 136), each
  written after its lab ran. The guide now has 162 chapters in 18 Parts that
  hold chapters, 143 of them in Parts 00 to 15.
  - 12.11 Dynamic Resource Allocation in depth and the device plugin API (PR
    134): a fake device plugin written in Go and the kubelet's side of
    Register, ListAndWatch and Allocate, integer-only extended resources, an
    Unhealthy device (allocatable falls, capacity does not), the plugin
    disappearing, and a Pod bound by name that fails admission with
    `UnexpectedAdmissionError`. Then the kubernetes-sigs dra-example-driver
    v0.5.0 operated: an install without a privileged plugin container, a
    claim's status through a Pod's life, the driver going away, admin access,
    device taints, partitionable devices, consumable capacity and the
    pod-resources API for a DRA Pod.
  - 12.12 GPU fleet operations: node health, multi-NIC Pods and all-reduce (PR
    133): the dcgm-exporter 4.9.0 metric names, with alert rules checked by
    `promtool check rules` and seven `promtool test rules` unit tests, a stub
    exporter on a kind node that claims two GPUs, a node-problem-detector
    condition that leads to a taint and a drain, `restartPolicyRules` on a
    retriable exit code, and a second network with Multus and a macvlan
    NetworkAttachmentDefinition, a gloo all-reduce over it, and a default-deny
    NetworkPolicy that does not cover `net1`. No GPU is used: the exporter is
    a stub and the kernel log is a file.
  - 12.13 Operating an inference engine: vLLM, its metrics and load tests (PR
    132): slots (`max-num-seqs`) and KV cache blocks, the memory arithmetic,
    the knobs and their v0.35.0 defaults, the metrics an operator reads, a
    time-to-first-token burn-rate alert, a closed-model sweep on a simulated
    engine that finds the knee and checks it with Little's law, a CI baseline
    gate, and a real vLLM on CPU.
  - 12.14 Autoscaling and cold start for inference (PR 136): an engine scaled
    on its queue with an HPA through the custom metrics API and with KEDA
    through the external one, a scale target sized from the knee, scale to
    zero and what the first user waits for, a ScaledJob for batch inference,
    and a cold start timed by phase with weights as an image volume, a
    pre-pull and a `startupProbe` sized from the measured start.
  - 12.15 Inference routing under load and multi-host serving (PR 131): who is
    refused when an inference pool is saturated, what a picker outage does
    under `FailOpen` and `FailClose`, cache counters with the endpoint
    picker's scorer, without it and through a plain Service, picker high
    availability with leader election, and a model replica that is a group of
    Pods under LeaderWorkerSet.
  - 12.16 Sharing a GPU fleet: Kueue fair sharing, preemption and MultiKueue
    (PR 130): cohorts and borrowing, `reclaimWithinCohort`, classic preemption
    against fair sharing with a weight, a ProvisioningRequest admission check,
    and MultiKueue on a manager and a worker cluster, including a worker lost
    on purpose. KWOK stands in for the GPU nodes.
  - Extension: 12.08 cost per million tokens, OpenCost on a made-up GPU and
    the spot retry rule (PR 135, steps 13a to 13j): a script that takes every
    input as an argument and computes the cost of a million output tokens from
    a dated price and a dated throughput, OpenCost 1.121.3 charging a kind
    node that advertises two `nvidia.com/gpu` with the 12.12 stub exporter,
    one bullet each for buying capacity (not run), and why a spot eviction
    counts against `backoffLimit` unless a `podFailurePolicy` rule ignores
    `DisruptionTarget` (cited, not run).
  - Corrections in other chapters. PR 133 changed 12.02 and 13.10 to the
    dcgm-exporter 4.9.0 metric names (`DCGM_FI_DEV_GPU_UTIL_RATIO` and the
    others), with the earlier names noted. PR 131 changed 02.08, which in one
    place gave the load with a retry budget as 1.21 times: it is 1.22 times,
    as its step 17 shows. PR 130 changed 04.04, which said the descheduler is
    a Job or a CronJob and not a controller: its README says it can run as a
    Job, a CronJob or a Deployment, and the lab ran it as a Job. The PRs also
    turned the link-later markers that pointed at these chapters into links,
    in 02.08, 03.06, 04.04, 06.04, 12.04, 12.12, 12.13 and 12.15.
  - Lab recordings. 12.11 and 12.12 were recorded on the lab host, and 12.14,
    12.15 and 12.16 on a GitHub runner (12.16 on two kind clusters). 12.13 was
    recorded in two parts, the simulated engine on the lab host and the vLLM
    on CPU on a runner. 12.08's steps 13a to 13j were recorded on the lab host
    after the second review changed the script, and every changed number was
    updated. 12.11 was recorded again after the fake plugin's dependencies
    were bumped and its image changed to run as a non-root user by default.
  - Gates and exceptions. 12.11 registers the namespaces `p12-11-plugin` and
    `p12-11-dra-driver`, and 12.12 registers `p12-12-npd` and `p12-12-multus`,
    each expiring 2027-11-30, with a matching Trivy ignore for the fake device
    plugin. The gitleaks configuration allows the one line in 12.15 that
    prints a stub LeaderWorkerSet group-key label, a hash and not a secret.
    The static gate's list of kinds it cannot evaluate gains the kind cluster
    configuration of 12.12, LeaderWorkerSet and the KEDA ScaledJob.
- Integration pass for round 4. The guide contents lists 12.11 to 12.16; Part
  12 has no overview page, so that listing is its Part contents, and the site
  navigation is generated. The counts in the README, the about page, Appendix
  B, Appendix F and 15.12 are 162 chapters, 143 of them in Parts 00 to 15, and
  the Part 17 outline says Part 12 is 16 chapters and 236,771 words, counted
  with `cat` and `wc -w`. That outline's note on what Part 12 covers now says
  what 12.03, 12.04, 12.06 and 12.13 ran and what they only explain, instead
  of saying the guide already covers the Training Operator, KServe and Ray.
  Appendix B has 21 more terms and four rows that link the new chapters.
  Appendix F's tag index has 128 tags that span two or more chapters (123
  before) and 336 single-chapter tags. Appendix D lists 12.11 to 12.16, using
  only the books and URLs each chapter cites, and Appendix E places them after
  Part 19 in the Platform/SRE/ops track, with the five Part 12 chapters they
  assume named. 12.04 said `c10d` is `torchrun`'s default rendezvous backend:
  the default is `static`, which also hosts a TCPStore, and `c10d` is the
  backend that lets membership change. PyTorch's elastic documentation for
  2.15 recommends `c10d` for elastic jobs, calls the `etcd` backend legacy and
  still supports `etcd-v2`, and 12.04 now says so. 12.04 also listed
  `torch.cuda.empty_cache()` as a way to prevent an `OOMKilled` container. It
  releases cached GPU memory, not the host memory the container's limit
  counts, so the answer now names the container limit, data loader workers and
  pinned memory.
- Round 5: four chapters and four extensions (PRs 138 to 149), each written
  after its lab ran. The guide now has 166 chapters in 18 Parts that hold
  chapters, 147 of them in Parts 00 to 15.
  - 12.17 Serving a model on several GPUs: memory, parallelism and
    out-of-memory triage (PR 141): the weights and the KV cache each GPU holds
    at a tensor-parallel degree, the rule that the degree must divide the
    attention heads and then divide the KV heads or be a multiple of them,
    what tensor and pipeline parallelism put on a link in one decode step (a
    floor, payload over link speed), a decode ceiling from memory bandwidth,
    and three failures that all say out of memory: an `OOMKilled` container,
    a CUDA out-of-memory error (cited, not run) and a KV cache the engine
    cannot allocate. It adds a stdlib serving calculator
    (`examples/serving-calc`, 25 tests, each checked against a published
    worked example) and two labs: the calculators and a loader killed by its
    memory limit, and vLLM v0.35.0 on CPU refusing a `max-model-len` its KV
    cache cannot hold, then starting with each fix.
  - 12.18 Releasing and metering an LLM service: gated rollouts, adapters and
    token budgets (PR 149): Part A releases a simulated model behind one
    Gateway API route with a gate on TTFT p95, 5xx and the presence of the
    series it reads: a canary that fails, a mirror, a golden-prompt gate, an
    engine image with a renamed metric, LoRA adapters pinned by SHA-256, a
    client that leaves and a Pod deleted under a stream. Part B meters tokens
    per tenant on a second cluster with Envoy Gateway and Envoy AI Gateway:
    usage-based limits, a `max_tokens` cap, a tenant taken from a checked
    token and not a header, fallback to a second pool, and a stream charged
    when it ends. It ends with a comparison of LiteLLM, Kong AI Gateway and
    Envoy AI Gateway.
  - 12.19 Planning an LLM serving fleet: capacity, cost, start-up, engines
    and disaggregation (PR 140): a fleet planned from a measured knee, an
    SLO and a forecast to replicas, GPUs per replica, nodes, regions and a
    bill. It covers capacity from a token-length mix, cost per million tokens
    against an API price, start-up time and the loaders and caches that
    shorten it, a comparison of vLLM, SGLang, TensorRT-LLM with Triton,
    Dynamo and Ray Serve, and when prefill/decode disaggregation pays. It
    adds `examples/inference-fleet/fleet.py` with tests and a lab on a
    simulated fleet on kind.
  - 12.20 Bringing a GPU node into service: drivers, toolkit, acceptance and
    sharing (PR 142): the NVIDIA Container Toolkit CVEs, a driver, toolkit
    and CUDA version matrix, an unvalidated taint with an all-reduce rank gate
    built on the 12.11 fake device plugin, and shared GPUs (time-slicing,
    MPS, MIG) under Kueue with a cost per tenant. The lab runs on a CPU
    stand-in; driver behaviour, exploits and real acceptance numbers are
    cited, not run.
  - Extension: Appendix A, kubectl 1.37 ergonomics (PR 138): `kubectl explain
    --recursive` capped with `--max-depth` (and `-R`), custom columns and
    JSONPath edge cases, KYAML (`-o kyaml`, stable in 1.37) with a round trip
    through a server dry run, and a new section 9, "Your own kubectl": kuberc
    aliases and defaults, the hazard of kuberc in scripts and CI, the
    credential plugin policy, plugins on `PATH`, and a krew table that is
    cited, not run. The lab ran kubectl v1.37.2 on kind.
  - Extension: 11.06 Cilium ClusterMesh on two kind clusters (PR 139): two
    clusters with non-overlapping CIDRs, the mesh enabled and connected (the
    CA mismatch refusal shown first), a global Service, affinity `local`, a
    measured failover with the backends scaled to zero, a policy that names
    the cluster of the client, and the Multi-Cluster Services API as concepts
    only. It also gives the tunnel-mode firewall ports and the link check for
    a mesh with KVStoreMesh.
  - Extension: 02.02 address planning, dual-stack Services, ServiceCIDR and
    `trafficDistribution` (PR 144): a new step 6 (sub-steps 6a to 6l) with the
    node-range arithmetic and an overlap check, `ipFamilyPolicy` and
    `ipFamilies`, two deliberate failures (the primary family cannot change,
    and a full range returns `range is full`), a ServiceCIDR that extends the
    range and one kept by its finalizer, and `PreferSameZone`,
    `PreferSameNode` and the deprecated `PreferClose` with the EndpointSlice
    hints and where requests land.
  - Extension: 10.08 BGP, kube-vip and k3s (PR 148): MetalLB in BGP mode
    against an FRR router on kind (ECMP for `externalTrafficPolicy: Cluster`
    against one next hop for `Local`, a wrong AS number that leaves the
    address assigned and not routed, a paused node against a stopped one), a
    kube-vip control-plane address in ARP mode as a static Pod, and k3s set
    against kubeadm in a one-node k3d cluster, with a comparison of kubeadm,
    k3s, RKE2, k0s and Talos. Cilium's BGP control plane and egress gateway
    are cited, not run.
  - Repairs after merge. 12.17, 12.19 and 12.20 merged within six minutes of
    each other, so each one's checks ran before its siblings were on main (PR
    143 turned the six link-later markers that pointed at them into five links
    and dropped one sentence that named the wrong chapter). The second review
    of 12.17, 12.19 and 12.20 was skipped before they merged, because an API
    outage failed the reviewer and the landing step read that as no findings;
    PRs 145, 146 and 147 are those reviews, run on main. PR 145 (12.17): the
    calculator commands say to run from `full-guide/` with `CALCDIR` set, the
    worked example is in GiB, the preemption entry says no lab shows one, and
    the null-block subtraction is cited at its vLLM line. PR 146 (12.20): the
    operator range for CVE-2025-23266 now follows NVIDIA's bulletin (operator
    25.3.1 and earlier, fixed in 25.3.2, with the device plugin and MIG
    Manager rows added), CVE-2025-23267 and CVE-2026-24260 are in the table,
    the control is toolkit 1.19.1 or later, and the lab was run again on a
    runner with two more matrix rules and a seventh unit test. PR 147 (12.19):
    a tensor-parallel degree of 16 is not valid for Qwen2.5-32B (40 attention
    heads), so the answer to question 3 names 40; `fleet.py gpus` now imports
    the rule from 12.17's `serving_calc`; the lab was run again on the lab
    host and every quoted figure updated.
  - Corrections in other chapters. 02.01, 02.07 and 10.04 point to 02.02's
    address plan and step 6i, which now runs the `trafficDistribution` that
    02.07 only described. 05.06 says krew plugins are not audited and that
    kuberc's policy limits which credential plugins run. 14.15's Cluster Mesh
    sketch points to the 11.06 run, and its internal load balancer
    annotations are given as a working pair. 12.13 and 12.15 link 12.17 and
    12.19, and `labs/12-13-vllm.sh` stops when the model checksum check
    fails. A comment in the multicluster example that said cross-cluster
    discovery was not shown on kind now points to the 11.06 lab.
  - Lab recordings. Appendix A (steps 11a to 11i), 11.06 (steps 7a to 7q),
    12.17 (Parts A and B, re-recorded after a review, and Part C) and 12.20
    were recorded on a GitHub runner. 02.02 (steps 6a to 6l), 10.08
    (steps 27a to 27w), 12.18 and 12.19 were recorded on the lab host.
  - Gates and exceptions. 12.20 registers the namespace `p12-20-plugin`
    (expires 2027-11-30) and 10.08 registers `p10-08-bgp-metallb` (expires
    2027-10-31), both as `privileged` for one DaemonSet that needs a host
    directory or the host network. The static gate's list of blocks it cannot
    evaluate gains the short kind configuration of 11.06.
- Integration pass for round 5. The guide contents lists 12.17 to 12.20, and
  its lines for 10.08 and 11.06 now say what their extensions added; Part 12
  has no overview page, and the site navigation is generated. The counts in
  the README, the about page, Appendix B, Appendix F and 15.12 are 166
  chapters, 147 of them in Parts 00 to 15, and the Part 17 outline says Part
  12 is 20 chapters and 304,048 words, counted with `cat` and `wc -w`.
  Appendix B has 21 more terms (kuberc, KYAML, dual-stack, ServiceCIDR,
  `trafficDistribution`, BGP, kube-vip, ClusterMesh, global Service, the
  Container Toolkit, CDI, disaggregation, tensor and pipeline parallelism, KV
  heads, NVLink, traffic mirroring, golden prompts, LoRA adapter, AI gateway
  and token budget), and its MIG, MPS and time-slicing rows link 12.20.
  Appendix F's tag index has 137 tags that span two or more chapters (128
  before) and 350 single-chapter tags (336 before). Appendix D lists 12.17 to
  12.20, using only the books and URLs each chapter cites, and adds the
  official pages that the 02.02, 10.08 and 11.06 extensions cite to their
  Parts. Appendix E places 12.17 to 12.20 after 12.16 in the Platform/SRE/ops
  track and names 12.08 as a sixth chapter that the last ten assume.
- Round 6: six chapters and ten extensions, each written after its lab ran
  except the 13.09 extension, which is text only (PRs 152 to 167), and a
  first pass that made lab downloads fail closed (PR 151). The guide now has
  172 chapters in 18 Parts that hold chapters, 152 of them in Parts 00 to 15.
  - 11.13 A CRD API that lasts (PR 159): CEL rules and their cost budget,
    ratcheting a tighter schema under a live object, a second version with
    conversion `None`, `status.storedVersions`, and a StorageVersionMigration
    (stable in 1.37) before the old version is removed. It records that a
    failed migration trimmed `status.storedVersions` on 1.37.x
    (kubernetes/kubernetes#143102, fixed in v1.38.0). A conversion webhook,
    OLM and `optionalOldSelf` are cited, not run.
  - 11.14 Controller engineering and testing (PR 164): the reconcile
    contract, stale caches and the 1.36 staleness mitigation, leader handover
    with Leases (1 s with release-on-cancel, 16 s without), informer and
    client limits, four test layers (envtest, kubeconform, Chainsaw and an
    upgrade test), and a client-go and a Python tool that use server-side
    apply. It adds `examples/controller-engineering`, and 00.06's two
    link-later markers for it became links.
  - 11.15 The platform API: compositions, kro and self-service inference (PR
    167): one `InferenceEndpoint` expands to seven objects (Deployment,
    ServiceAccount, Service, PodDisruptionBudget, ServiceMonitor, HTTPRoute
    and LocalQueue). The chapter builds it as a Crossplane v2 composition (two
    XRD versions, composition revisions, an offline render check, a Usage and
    a trace) and as a kro ResourceGraphDefinition, then shows what Score
    leaves out and a patch template that fixes it. Every endpoint gets its
    own ServiceAccount with the token off.
  - 19.08 Clusters as objects: Cluster API and ClusterClass (PR 166), the last
    chapter of Part 19: a management cluster on kind, a workload cluster built
    from a ClusterClass with the Docker provider, a version bump by one edit,
    a stopped worker replaced by a MachineHealthCheck, the clusterapi cluster
    autoscaler under a ServiceAccount token of its own, and `clusterctl move`
    to a directory. Metal3, Tinkerbell and Sidero are cited, not run. The
    19.08 link-later markers in 04.04, 08.01, 10.08, 19.04, 19.07 and the
    Part 19 README became links, and 10.08 names Cluster API v1.15.1.
  - 07.06 Flux in practice (PR 162): Flux 2.10.2 on kind, manifests pushed as
    OCI artifacts and signed with cosign (an unsigned version refused), a
    HelmRelease that fails an upgrade and rolls back, SOPS with age, image
    automation that writes a tag and digest to Gitea, notifications, and a
    tenant lockdown (`--no-cross-namespace-refs`, a default ServiceAccount, a
    tenant Kustomization refused outside its namespace), with a comparison
    with Argo CD.
  - 07.07 Preview environments and fleet upgrade waves (PR 165): one Argo CD
    ApplicationSet used two ways. Each open pull request gets a fenced
    preview (quota, LimitRange, NetworkPolicy, an SCM allow-list and a reaper
    CronJob), and a second kind cluster takes a change through two
    RollingSync waves, with a canary that holds wave 2 and a failure inside
    wave 2. The link-later markers between 07.06 and 07.07 became links.
  - Extension: 07.01 Helm 4 beside Helm 3 (PR 158, steps 7 to 7e): a library
    chart, chart tests, helm-unittest, `ct`, and what changes on Helm 4 (a
    shell post-renderer fails, `--atomic` and `--force` are renamed, server-side
    apply is the default, Helm 3 can still upgrade and roll back a release
    Helm 4 wrote). The lab pins Helm v3.22.2 and v4.3.3, the security releases
    of 2026-12-06.
  - Extension: 07.02 Kustomize depth (PR 153, steps 9a to 9i): generators,
    replacements, components, transformer configurations, failing builds, a
    schema check with kubeconform and an exec KRM function (alpha, off by
    default, and `kubectl kustomize` has no `--enable-exec`). CUE, KCL, cdk8s,
    Timoni and Jsonnet are cited, not run.
  - Extension: 07.03 the inner loop (PR 155, steps 0a to 0i): a kind cluster
    with a local registry and Skaffold, timed with and without file sync (a
    rebuild took 5.9 to 6.2 s and a sync 1.4 to 1.5 s), a sync rule that
    cannot land on a read-only root filesystem, and a pinned `kubeContext`
    against a decoy context.
  - Extension: 11.02 the Go a controller is written in (PR 156, steps 0a to
    0f), with no cluster: modules, errors, interfaces, contexts and
    goroutines, table tests and the race detector, and reading client-go and
    controller-runtime with `go doc`.
  - Extension: 10.02 Terraform at scale (PR 157, lab steps 2a to 2h), with no
    cloud: 90 services as one root and as four roots with their own state (a
    no-change plan reads 271 objects in one and 92 in an environment root),
    module `?ref=` pins and promotion, a floating ref, and
    `terraform_remote_state` as a trust boundary. Terraform Stacks,
    Terragrunt and OpenTofu are compared from their docs and not run.
  - Extension: 11.10 adoption (PR 154, steps 7m to 7s): an adoption ratio
    read from two Kyverno policy reports in Audit mode over nine Deployments,
    set beside a label count and the DORA numbers, the CNCF platform maturity
    model applied to the Bookstore platform, and platform as a product.
  - Extension: 06.03 the Collector in two tiers (PR 160, steps 9a to 9h):
    routing by service name splits a trace (3 kept whole, 4 kept with one
    span), routing by trace ID does not, `tail_sampling` runs on the gateways,
    spanmetrics and servicegraph derive RED metrics, and a gateway outage
    makes the agents retry and then drop 28 spans, which only the resolver
    counter showed.
  - Extension: 13.09 (PR 152) moves `tail_sampling` from the per-node
    DaemonSet to a gateway tier behind the `load_balancing` exporter, with
    gateway sizing, the exporter's no-retry default, and a new question. It
    ran no lab; the manifest in its step 5 still has one tier and the chapter
    says so. 06.03 runs the two tiers.
  - Extension: 15.11 alert-driven remediation (PR 161, steps 6a to 6o): an
    Alertmanager webhook starts a Job through a receiver with a dry-run mode,
    a rate limit, a kill switch, an approval that is good for one run and an
    audit record, and toil is counted from the alert history. 13.12 and 15.12
    link it.
  - Extension: 08.04 a vCluster per team (PR 163, steps 5 to 7): vCluster
    0.38.0 and what `restricted` refuses in its defaults, Capsule 0.15.2
    tenants, and per-team alert routing with the Prometheus Operator, where a
    spoofed `namespace` label is stopped by `enforcedNamespaceLabel`.
  - Labs fail closed (PR 151): 13 of the 114 lab scripts (02-06, 05-02,
    05-05, 05-06, 06-03, 07-01, 08-07, 11-12, 12-09, 18-03, 18-09, 18-10 and
    18-11) went on to use a download after its checksum or digest check had
    failed. Each now stops and removes the file. Four more (11-04, the 11-12
    tools, 18-04 and 19-06) already failed closed and were hardened so that
    the lab stops too. 18.09 and 18.11 say so. Where the first use of a file
    sits in the same echoed block as its check, that use still runs before the
    guard stops the lab; closing that needs a re-recorded transcript.
  - Labs fail closed, P3 scripts (PR 168): `19-08.sh` fetched clusterctl, the
    provider files and cert-manager.yaml under `set +e` and went on to use a
    file whose checksum had failed. `fetch` now deletes such a file and a
    silent gate after step 1 stops the lab. `11-10-adoption.sh` stops if the
    Kyverno chart tarball is gone. 19.08 and 11.10 each say so, and no
    recorded transcript changed.
  - 11.14 confused-deputy fix (PR 169): the example Shelf controller copied
    a Secret named in a Shelf without checking the author's right to read
    it, and applied a ConfigMap with force, which could take over one that
    another owner held. It now reads only a Secret labelled
    `lab.bookstore.example/shelf-input="true"`, writes a ConfigMap through a
    read, then `Create` or a server-side apply with the resourceVersion, and
    leaves any other ConfigMap alone (`SecretNotAllowed` and
    `ConfigMapConflict`). New tests cover each refusal, and the lab was
    recorded again.
  - Corrections in other chapters. The `AlertmanagerConfig` CRD of
    kube-prometheus-stack 92.16.1 serves `v1alpha1` only, so 15.10 and two
    bookstore-platform examples (`alertmanager-routes.yaml` and
    `pagerduty-integration.yaml`) now say `v1alpha1` (PR 163). 13.11's
    adoption answer says a count of scaffolded services is a claim and points
    to 11.10 (PR 154). 04.04 points to 06.06's fake-node autoscaler run and to
    19.08's run with the `clusterapi` provider (PR 166). 18.12 says Helm 4
    needs a post-renderer as a plugin and links 07.01 (PR 158).
  - Gates and exceptions. 19.08 registers `capd-system` (expires 2027-11-30)
    as `privileged`, because the Docker provider's manager is privileged and
    mounts the Docker socket. 08.04 registers `p08-04-solar-dev` (expires
    2027-11-30), whose owner relabels it to `privileged` on purpose and has
    the label put back. 11.15 adds a KSV-0056 exception (expires 2027-06-30)
    for the ClusterRoles that write Services, and a gitleaks allowance for
    one commit-id line of its transcript. The static gate's list of blocks it
    cannot evaluate gains the Flux image kinds of 07.06, the Prometheus
    Operator objects of 08.04, the kind configuration of 11.14, and three
    Crossplane and kro kinds of 11.15.
- Integration pass for round 6. The guide contents lists 07.07 (07.06, 11.13
  to 11.15 and 19.08 were listed with their chapters), its lines for 10.02,
  11.02, 11.10, 13.09 and 15.11 say what their extensions added, and a note
  under Parts 00 and 08 points to Part 19; those Parts have no README of
  their own, and the site navigation is generated. The counts in the README,
  the about page, Appendix B, Appendix F and 15.12 are 172 chapters, 152 of
  them in Parts 00 to 15. Appendix B has 39 more rows (head and tail
  sampling, the collector tiers, Helm chart tests, helm-unittest, `ct`,
  post-renderers, Kustomize `replacements` and KRM functions, kubeconform,
  Flux, `Kustomization`, `HelmRelease`, `OCIRepository`, previews and
  upgrade waves, the inner loop, vCluster, Capsule, per-team alert routes,
  CEL rules, ratcheting, `storedVersions`, StorageVersionMigration, the
  Terraform state split, module pins and Stacks, Chainsaw, the adoption
  ratio, the CNCF maturity model, composition revisions, Usage, kro,
  guarded auto-remediation, toil, and the Cluster API objects), and the
  leader election row links 11.14. Appendix F's tag index has 145 tags that
  span two or more chapters (137 before) and 374 single-chapter tags (350
  before), with a new U group, and its GitOps path gains 07.06 and 07.07 and
  its platform engineering path 11.13 to 11.15. Appendix D lists the six new
  chapters, using only the sources each cites. Appendix E places 07.06 and
  07.07 after 07.05 and 19.08 after 19.07 in the Platform/SRE/ops track, and
  says 07.07 assumes 11.06 and 19.08 assumes 10.02 and 10.08. 14.01 points
  to 10.02, 14.16 to the 07.03 inner loop, and 00.07 to Part 19. The Part 17
  overview gives Part 12's current word count, 304,110.
- Round 7: fifteen chapters and twenty-eight extensions (PRs 172 to 220).
  Each chapter has a scripted lab and a recorded transcript, and so does each
  extension except that five of the extension PRs (174, 175, 176, 192 and 194)
  are text only and add no new lab or transcript. 10.11 and 10.12 are taught
  from the providers' documentation and their labs run offline. The guide now
  has 187 chapters in 18 Parts that hold chapters, 167 of them in Parts 00 to
  15.
  - 07.08 Image builds and registry operations inside the cluster (PR 193):
    rootless BuildKit, rootless buildah and the maintained Kaniko fork run as
    Jobs that build the catalog service, with what `restricted`, `baseline`
    and `privileged` admit for each and the fields that decide it (a field by
    field ablation for BuildKit; for buildah only the Job as run was shown to
    build). Then the registry as a build cache read cold against warm, ko with
    its SBOM, skopeo and crane, and a mirror for an offline install. 13.05 and
    14.16 now link it for the Kaniko fork.
  - 07.09 CI engines on Kubernetes: Jenkins and GitLab CI (PRs 201, 211 and
    213): Jenkins on kind with a separate agent namespace and a rootless
    BuildKit build whose digest is compared with the registry,
    gitlab-ci-local against the guide's own pipeline, GitLab CE with a
    Kubernetes-executor runner, and a six-engine comparison of where state
    lives, scaling, secrets, tenancy and what a compromised job can reach. The
    builds namespace is `privileged` for the one pinned builder, so a
    ValidatingAdmissionPolicy holds every other container to baseline and
    refuses `enforce=privileged` on any other namespace (103 of 103 probes
    matched). The probe namespace `p07-09-old` is registered after the lab
    had hidden it from the registry gate behind a helper.
  - 08.08 Automation scripts that are safe to run (PR 185): strict-mode bash
    checked with shellcheck and bats-core (both pinned), Python that pages,
    retries 429 and 409 and applies with a field manager, an offline
    boto3 and moto S3 sweep that tags first and deletes second, and a Job
    cleaner CronJob whose Role allows two verbs in labelled namespaces.
  - 10.09 Terraform modules, the alternatives and node images, offline (PR
    188): a module versioned by git tag and tested with `terraform test` on a
    mock provider and under OpenTofu, an apply against an emulator, the same
    bucket and role in AWS CDK and Pulumi, and a node image with its user-data
    validated and its playbook run twice. 10.02 points to it.
  - 10.10 Cloud foundations under the cluster (PR 181): account boundaries
    (organisations, SCPs and RCPs, projects and subscriptions), cross-account
    access and where to look in an access-denied message, address plans where
    they run out at 10, 100 and 1000 nodes on EKS, GKE and AKS, and private
    cluster endpoints and their DNS. The lab runs an AWS organisation and a
    Pod Identity chain against moto, with no cloud account.
  - 10.11 GKE operations for engineers who know EKS (PR 186): Autopilot
    against Standard, release channels and maintenance windows, Dataplane V2
    and Hubble, Gateway API policy objects against Envoy Gateway, and Cloud
    Logging cost, taught from Google's documentation. A table maps each of
    Part 16's 17 rows to the chapter that covers it and says what ran, what is
    cited and what waits. The lab is a `terraform test` suite on a mock
    provider and a scanner, with an Autopilot-style admission policy on kind.
    10.01, 10.07 and 10.12 turned their link-later markers into links.
  - 10.12 AKS for engineers who know EKS (PR 177): a half-size chapter that
    maps each EKS piece to its AKS piece and covers identity and access,
    networking (Azure CNI Overlay, Cilium, outbound types), upgrades and
    policy and edge, from Microsoft's documentation with each source dated.
    It adds an AKS Terraform root (`examples/aks/terraform`) that is tested
    offline, and corrects 10.04's "VPC-native" wording for the AKS default.
  - 11.16 Partitions, pauses and fencing: testing a distributed system on
    kind (PR 195): one member of a three-member etcd cut off with Chaos Mesh
    and a recorded history checked with Porcupine (linearizable reads fail on
    the cut member, serializable reads go stale), then a client-go leader
    elector paused with `kill -STOP` past its lease, a stale write, and a
    fencing token that the store refuses it with. It records that a
    NetworkPolicy did not cut established flows on kindnet.
  - 11.17 Controllers for external systems (PR 187): a CloudBucket controller
    against a fake cloud API that writes the external ID first, sends an
    idempotency key on create, adopts by owner tag, honours a deletion policy
    in its finalizer and backs off per item, with envtest tests and 18
    numbered steps, most of them fault steps, on kind. It corrects 11.14:
    controller-runtime v0.25.3 applies client-go's overall token bucket only
    with the priority queue off.
  - 11.18 A stateful operator: membership, quorum and upgrades (PR 189): an
    etcd operator that adds members as learners and promotes them, refuses a
    scale-down that would break quorum, never reuses a removed member's name,
    sizes a PodDisruptionBudget by quorum, runs a snapshot Job and upgrades one
    minor at a time (3.6 to 3.7) with the leader last. The lab kills the
    operator mid scale-up and a new one finishes from what it observes.
  - 12.21 Training that survives failure (PR 203): restarts and what a
    failure policy restarts, the Young and Daly interval and training goodput
    as one definition, `podFailurePolicy` on `DisruptionTarget`, `RestartJob`
    and elastic torchrun, synchronous against asynchronous checkpoint saves, a
    hung rank, and Kueue preempting a TrainJob, on CPU with Kubeflow Trainer
    2.4.0. The legacy PyTorchJob is mapped field by field and not run.
  - 12.22 Collectives, parallelism and the GPU fabric (PR 180): ring
    all-reduce bytes and why nccl-tests `busbw` uses 2(n-1)/n, ZeRO and FSDP
    traffic, MFU against a dated H100 peak, the parallelism map against NVLink
    and network links, and the Pod Security price of `IPC_LOCK` and
    `hostNetwork`. The lab has no GPU: it runs the calculators, a gloo sweep
    at 2 and 4 ranks on CPU and Pod admission against a patched node resource.
  - 12.23 Ray on Kubernetes (PR 204): KubeRay v1.8.0 scoped to one namespace,
    an autoscaling RayCluster under Kueue v0.21.1, a RayJob preempted by a
    higher-priority one, Ray Train resumed after a killed worker, a
    RayService kept answering through a head kill, and the job API
    (CVE-2023-48022) closed with a NetworkPolicy and a token. Every Ray Pod is
    CPU only.
  - 12.24 Observing training and GPU efficiency (PR 220): step time as data,
    compute and communicate per rank, how a slow node, a slow network, a
    starved loader and a hang differ, alert rules with `promtool` unit tests,
    and the allocated-but-idle rule over a stub DCGM exporter.
  - 12.25 Placing and feeding large training jobs (PR 219): Kueue topology
    aware scheduling on eight KWOK nodes (required and preferred levels, a
    gang that waits, hot swap), a ValidatingAdmissionPolicy that refuses a
    required topology from an unlabelled namespace, and a DataLoader fed from
    Garage with a pinned manifest digest and a SHA-256 check on every shard,
    with the GPU idle share measured and a node-local cache cold then warm.
  - Extension: 10.03 CI federation (PRs 172, 173 and 199, steps 2e to 2h):
    GitHub Actions to GCP and to Azure (cited, not run), a trust condition on
    names against numeric repository IDs tried on four token payloads, the
    claims of a CI token beside a cluster token's, and the immutable-subject
    change. PRs 172 and 173 add the dispatch-only workflow
    `lab-10-03-runner-side.yml` that prints a decoded token payload, and send
    its mask to the step's stdout.
  - Extension: 11.14 lease timing (PR 174): `LeaseDuration`, `RenewDeadline`
    and `RetryPeriod`, what each trades, and why a Lease is not a fence. The
    worst-case exit arithmetic is read from the source and labelled not run.
  - Extension: 00.04 what a read promises (PR 175): which store answers each
    read level, the failures (504, 429, 410), and what a controller may rely
    on. It corrects the old claim that the `ConsistentListFromCache` gate
    still exists (removed in 1.37).
  - Extension: 06.06 queueing and tail latency (PR 176): why latency climbs
    before 100 percent utilisation, the lab's open sweep laid against M/M/1
    and Kingman's form, and what a fan-out and a hedged request do to the
    tail.
  - Extension: 19.02 the Go runtime under a CPU limit and a memory limit (PR
    178, steps 5c, 5d and 7e): `GOMAXPROCS` from the cgroup limit in Go 1.25
    against 1.24, and `GOMEMLIMIT` against the memory limit.
  - Extension: 02.08 retries, measured (PR 179, steps 20a to 20h): full
    jitter, a deadline passed through two hops, retry amplification across
    three layers (27 and 64 backend requests per client request) and a retry
    budget that brings 27.00 down to 1.50.
  - Extension: 19.03 exhaustion inside the Pod boundary (PR 182): the Pod
    PID limit, open files and ephemeral ports.
  - Extension: 06.05 a budget sized by quorum (PR 183, step 12): a
    PodDisruptionBudget on a three-member etcd, a `minAvailable: 1` that loses
    quorum, and `unhealthyPodEvictionPolicy`.
  - Extension: 06.03 one request timed hop by hop (PR 184, step 10): curl's
    phases against span self time, joined in one ledger.
  - Extension: 19.06 the disk under etcd (PR 190, steps 6b to 6f): fio's
    `fdatasync` test on a disk-backed and a memory-backed `emptyDir`, read
    against etcd's 10 ms.
  - Extension: 10.01 managed compute modes (PR 192): EKS, GKE and AKS modes
    compared on who patches nodes, GPUs, billing unit, DaemonSets and
    privileged Pods, and how to leave a mode.
  - Extension: 10.07 provider security services (PR 194): the audit-log,
    runtime sensor, posture and admission services of EKS, GKE and AKS side by
    side, with their cost units and overlap with Falco.
  - Extension: 10.05 connecting to a managed database (PR 196, sections 7 to
    11): what the client is handed, the connection budget as arithmetic, a
    pooler, password rotation, a killed primary and `verify-full` TLS.
  - Extension: 08.07 synchronous against asynchronous replication (PR 197,
    steps 13b to 13k): asynchronous lost 44 of 116 acknowledged inserts when
    the primary was deleted with both standbys cut off, and `required` lost
    none.
  - Extension: 11.08 etcd's Raft metrics under delay (PR 198, step 10): `tc
    netem` on one member of three etcd containers, 150 ms and 1500 ms.
  - Extension: 03.05 Valkey with Sentinel (PR 202, section 7): a failover,
    the writes it loses, a Service that points at one ordinal, and
    `min-replicas-to-write`, which limits the loss to a window.
  - Extension: 10.06 a FOCUS 1.0 bill in DuckDB (PR 205, sections 5b to 5d):
    cost by service and tag, tagging coverage and a day-over-day spike, then
    quotas told apart from throttling (cited, not run).
  - Extension: 10.04 a LoadBalancer on kind (PR 206, step 4a): what
    cloud-provider-kind v0.12.0 adds, then cross-zone load balancing and its
    cost, and Azure probe behaviour (cited, not run).
  - Extension: 08.02 DR tiers and a zone evacuation (PR 207, steps 9a to 9k):
    the tier ladder as a table, and a drain on a three-node kind cluster under
    a PodDisruptionBudget.
  - Extension: 11.06 cells (PR 208, section 10): two kind clusters as cells
    behind an Envoy router, an unknown tenant refused, a stopped cell and a
    moved tenant, and shuffle sharding as arithmetic.
  - Extension: 06.01 remote write (PR 209, sections 7 to 11): Basic-auth
    `remote_write` to a stand-in backend, series and bytes measured before and
    after a `user_id` label, and the same numbers priced in four billing units.
  - Extension: 15.02 (PR 210): a composite action for the shared Go steps,
    concurrency groups and debug logging, and release notes and a version tag
    tied to the image digests. It adds the dispatch-only workflow
    `lab-15-02-runner-side.yml`.
  - Extension: 15.07 online schema migrations (PR 212, steps 5a to 5l): index
    builds, `lock_timeout`, defaults and a batched backfill on a live Postgres
    16 table with a writer running.
  - Extension: 07.05 moving a service that is not on Kubernetes yet (PR 214):
    the strangler pattern with a selectorless Service and an EndpointSlice
    behind a Gateway, then rolling back by weight.
  - Extension: 13.07 local against global rate limiting (PR 215, step 8): run
    on Envoy Gateway v1.10.1 with Redis, including three Redis-down results.
  - Extension: 18.11 a cardholder-data environment on kind (PR 216, part 3a):
    scope as labels with a Kyverno policy, and a segmentation matrix of 11
    flows that fails 8 on a flat network and passes all 11 after default-deny.
  - Extension: 13.06 delivery semantics on Kafka (PR 217, steps 8a to 8l):
    `acks=1` against `acks=all`, `min.insync.replicas` and a replayed consumer
    group on three Strimzi brokers (Kafka 4.3.2). Strimzi 0.40.0 does not
    start on Kubernetes 1.37.
  - Extension: 12.03 a submission path for researchers (PR 218, section 5):
    `submit` and `why`, a tested Python package over the Kueue queues.
  - Labs and CI. `lab-on-runner.yml` accepts an appendix path such as
    `appendix/G-mastery-path.md` as the chapter input (PR 191). Five lab
    scripts (`02-06-admin.sh`, `05-02-migrate.sh`, `06-03-profiling.sh`,
    `18-09.sh` and `18-10.sh`) no longer run a pinned download before its
    check has passed (PR 200); PR 151 had left the first use in the same
    block as the check.
  - Gates and exceptions. 07.08 registers `p07-08-baseline` and
    `p07-08-privileged` (expire 2027-06-30), 07.09 registers `p07-09-builds`
    and `p07-09-old` as `privileged`, 11.16 registers `p11-16-chaos` as
    `privileged` (expires 2027-06-30), and 12.22 registers `p12-22-base` as
    `baseline` and `p12-22-fabric` as `privileged` (both expire 2027-11-30).
    07.08, 11.18 and 12.22 add Trivy statements to `.trivyignore.yaml` (07.08:
    the builder Jobs as run; 11.18: KSV-0056 for the operator's Role that
    creates two Services; 12.22: KSV-0009 for the hostNetwork Pod), and
    `.gitleaks.toml` gains allowances for 06.01, 07.09, 10.11 and 12.03.
- Integration pass for round 7, navigation and counts. The guide contents
  lists 07.08, 07.09, 08.08, 10.09, 10.10, 11.16, 11.18 and 12.21 to 12.25
  (10.11, 10.12 and 11.17 were listed with their chapters), and its lines for
  10.01, 10.03 to 10.06, 11.08, 11.14, 13.06, 13.07, 15.02 and 18.11 and the
  Part 18 and Part 19 overviews say what their extensions added. The counts in
  the README, the about page, Appendix B, Appendix F and 15.12 are 187
  chapters, 167 of them in Parts 00 to 15; the Part 17 outline says Part 12 is
  25 chapters and 397,615 words, counted with `cat` and `wc -w`. The Part 16
  and 17 outlines and the contents say plainly that both Parts are parked
  under their own rule, point to 10.11 and 10.12 and to Part 12 (12.11 to
  12.25) as the counterparts that run offline, and the Part 17 lab table says,
  for G1, G2, G4, G5, G6 and G8, what is now shown on CPU and what a GPU run
  would add.
- Corrections in the integration pass for round 7. 13.05 pins Strimzi 1.4.0,
  applies the Kafka example through `sed` as the 13.06 lab does (`v1beta2` to
  `v1`, Kafka 3.7.0 to 4.3.2), says the 1.4.0 Connect build uses Buildah and
  that the lab ran no Connect build on it, and calls the combined Kafka nodes
  a lab shape (13.06 step 8j). The `cluster.yaml` and `nodepool.yaml` edits
  are comments only. The example's `kafka/README.md` and the comments in
  `strimzi-values.yaml` now say 1.4.0 too, and 13.05 and 13.06 no longer
  describe the pin or the nodepool comment as they stood before.
- 02.05 links the Traefik v3.7 documentation, which names Gateway API v1.6.3,
  says the lab ran v1.7.0 with Traefik v3.7.16, and says the v3.8
  documentation names v1.7.0; no output block changed.
- Pointers from the older ML chapters to the new ones: 12.01 to 12.23, 12.02
  to 12.24 (`#allocated-but-idle`), 12.04 to 12.17, 12.08 to 12.21, and three
  "cited, not run" bullets in 12.17 to 12.22.
- Appendices B, D, E and F cover the 15 new chapters and the larger
  extensions: 57 glossary rows, rows and sources in D for 15 new and 14
  extended chapters, and 07.08, 07.09 and 08.08 in learning Paths 2 and 3
  (Path 3 is now 59 items). In F, the tags section is regenerated (166 tags in
  two or more chapters, 458 in one) and Paths 2 and 5 to 8 place the new
  chapters by their prerequisites, with hour totals raised by their estimated
  times. Path 7 now points to 10.09 for OpenTofu and the AWS CDK.
- 15.12 and the Part 17 outline now say 167 chapters in Parts 00 to 15 and
  397,615 words in Part 12, counted again after these edits.
- Appendix G, the mastery path (PR 223), in
  `full-guide/appendix/G-mastery-path.md`. It places all 187 chapters in
  stages S0 to S10: S0 to S9 are the main route (110 chapters) and S10 the
  electives (77). Each of S0 to S9 has a checkpoint and drills, and three role
  routes (Kubernetes DevOps, Kubernetes cloud, and distributed systems on
  Kubernetes) take the same chapters with a different selection. Hours come
  from one formula, `hours = lines / 350 + labs`, with its assumptions
  printed: 792.8 for the main route, 413.0 for the electives and 1,205.9 for
  the whole guide, and about 13.9 more for the gauntlet's time boxes. The
  troubleshooting gauntlet is 40 scenarios in five packs (core, gpu, data,
  delivery and training). Its harness is `labs/g-gauntlet.sh` with
  `labs/g-gauntlet/`, and each answer names the chapter and section that
  teaches the fix. Ten recording scripts ran on GitHub-hosted runners and
  their output is joined, in pack order, in `evidence/ap-G.txt`. The
  appendix also holds ten public postmortems with what the guide teaches
  against each, eight design reviews with a rubric, and a reading map for
  the distributed-systems material beyond the guide.
- Integration pass for appendix G. The guide contents lists G in the appendix
  list and points to it from "How to use this guide", and the root README
  says the appendix is A to G. Appendix E points to G for the long route, and
  its Path 3 now ends with 12.21 to 12.25 before the end-to-end Bookstore
  (Path 3 is now 64 items), in an order those chapters' Prerequisites lines
  allow. Appendix F and the about page list no appendices, so they are
  unchanged.
- Seven chapters gain fault sections, each recorded on a GitHub-hosted runner:
  03.06 (a snapshot with no class, and
  moving a claim to another StorageClass), 07.01 (a Helm release stuck in
  `pending-upgrade`), 07.04 (an Argo CD sync that fails, and when a `git revert`
  syncs by itself), 08.07 (a wrong key in the backup Secret), 11.12 (a failing
  ACME HTTP-01 challenge), 12.02 (a corrected DRA claim template and a recreated
  Pod) and 19.03 (an `exec format error` fixed by digest, and a `hosts.toml`
  that names a dead mirror). The answers to scenarios 6, 16, 26, 32, 33, 36 and
  37 in appendix G link to them, and five descriptions of what `check` tests now match the code.
- Part 20, Services behind the platform: the Go services that run on the
  cluster, written, queried, sped up and reviewed. Its seven chapters (PRs 248,
  250, 245, 253, 254, 249 and 255): 20.01 a Go service that survives
  production (deadlines, pools, load limits, shutdown and its own traces),
  20.02 writes that stay correct (API contracts, idempotency keys, isolation
  and lost updates), 20.03 PostgreSQL for the person who writes the queries
  (plans, indexes, statistics and vacuum), 20.04 a streaming service with gRPC
  and client certificates, 20.05 make it faster and prove it, 20.06 changing
  and reviewing code you did not write, and 20.07 running a message pipeline
  from the consumer side. Its Go modules are under
  `full-guide/examples/services/`.

### Changed
- The site shows its diagrams as finished drawings instead of drawing them in
  the reader's browser (ADR 0012). `tools/diagrams` turns every Mermaid block
  into an SVG when the site is built, in one look with icons, for light, dark
  and print, and readers no longer load Mermaid (3.6 MB). Each drawing can be
  enlarged, has its content as text, and scrolls inside its own box on a phone.
  Sequence diagrams can be read step by step. The Markdown keeps its Mermaid
  blocks, and GitHub draws them as before. `make diagrams` draws, and
  `make serve` and `make build` run it first; `make site-mermaid`,
  `make validate-mermaid` and `validate-mermaid.mjs` are gone.
- Search. Opening a page no longer loads the search index, which had grown to
  6.0 MB compressed. The index is now made with Pagefind in small pieces that
  are loaded when somebody types. Chapters come before example files and
  runbooks, a result names its Part, chapter and section, and misspelt words
  are corrected. Of the first 62 test questions the old search had the right
  chapter in the first three results for 41; this one has it for all 62, and
  for 59 of the 66 held back from tuning. A full build of the site now needs
  Node for this, too.
- The menu has seven tabs instead of one per Part, with the Parts' names instead
  of their folders' names, and the left column shows the Parts of the open tab.
  No address changed.
- The guide's address is <https://k8s-guide.basit.engineer/>. The old GitHub
  Pages address redirects there. `site_url` and the documents that name the
  address follow, which mends the sitemap and the styling of the "not found"
  page on the new domain. `make serve` is now the documented local preview.
- The site has a warm, low-glare look in light and dark, in
  `full-guide/stylesheets/paper-theme.css`: cream and charcoal pages instead of
  white and blue-black, a quiet header, heavier headings, quotes drawn as
  panels. Every colour is set once per scheme at the top of that file. On ten
  pages, in the search box, in the phone menu and in print, all HTML text
  measures at least 4.5:1 (3:1 for large text) in both schemes; the old palette
  missed that for the tabs, the search highlights, some code in dark mode and
  the phone menu titles. Diagram text is not part of that measurement.
- Each chapter now opens with its time, tier, prerequisites and outcomes on
  separate lines, with the outcomes as a list. They used to run together in 152
  chapters. No word of them changed.
- Three diagrams (10.12, 14.12, 18.06) no longer set pale fills of their own,
  which left light text on a light box in dark mode.
- Twelve diagrams say what their chapters mean. 14.05 and 14.12 had lost the
  placeholders in their labels. 08.05 and 11.02 showed the namespace of the
  workload inside that of the operator. The arrows were wrong in 11.04 (the way
  from the waypoint to a Pod on the same node), 13.08 (who reads the reference
  data) and 14.12 (the transparency log calls nobody). 08.03 advised higher
  limits for a Pod that no node has room for; it needs lower requests. 00.04,
  02.03, 09.01, 11.08 and 12.07 had small slips.
- CI runs fewer jobs for the same checks (PRs 246 and 251). A draft pull
  request runs only the checks its changed files affect, a newer push cancels
  the older run, and caches are saved on main only. govulncheck and the image
  scan run in shards, and a push to main does not repeat the security-gates
  jobs that a full run on the same tree already passed. On the same examples,
  counting jobs that ran: the pull request runs of #249 took 94 jobs and 81.5
  job minutes before, and the same workflows on the final head of #251 took 35
  jobs and 59.0 job minutes (bookstore-pipeline-check, which #249 did not run,
  is left out).
- Part 20 integration (PR 256). The root README and the about page count 194
  chapters in 19 Parts, the guide's Part 20 blurb and the Part 20 overview
  describe the Part as finished, and the backend developer route in the root
  README now includes 20.01 to 20.03.
  - The Part 20 images that had HIGH findings with a fix available move to
    distroless `cc-debian13` and Go on `trixie`, the Python image drops pip,
    and every Go builder now carries a tag (15 code scanning alerts).
  - govulncheck scans the modules on the newer Go release in one shard, and
    one script checks every builder against its release.
  - Appendix B gains the Part 20 terms, and appendix F adds Part 20 to the
    concept map and the tag index.
  - Appendix G places Part 20, recomputes its counts and hours, adds a fourth
    role route (Go services on the platform), a ninth design review and a
    section on writing a one-page design.
- The ML tracking service moves from MLflow 3.17.2 to 3.18.2, which fixes
  CVE-2026-53995 and CVE-2026-150441, with all 96 packages resolved again.
  Chapter 12.08 records its tracker steps again on a runner and measures the
  Host check, `--gunicorn-opts`, the job runner and a shared database on the
  new version. Chapter 18.04 adds a recorded audit of the file before and
  after, and `labs/18-04.sh` now reads the old file from git history. Where the
  entries below name 3.17.2 as current, or count the six `mlflow` alerts as
  open, this one replaces them.
- Seven claims the role-fit review found unsupported are corrected (PR 98): a
  Lease makes two active leaders unlikely and does not fence a paused one
  (11.08, 11.02, 00.04, Appendix B), CloudNativePG does not avoid split-brain
  by construction (13.03), the RPO target is a measured replication lag and
  not a synchronous guarantee (13.12), the chaos game-day runbook says
  Expected where it said Observed, an index is not an always-safe change,
  because plain `CREATE INDEX` blocks writes (15.07), the concept map's 10.02
  cell lists what 10.02 teaches, and upstream Kaniko is archived (13.05,
  14.16, Appendix B). This pass finishes two loose ends: 01.06 says normally
  only one leader acts, and 13.12 no longer claims a 3 minute RTO gain from
  multi-master Postgres, which nothing in the guide measures.
- Lab follow-ups and reruns, each recorded in its chapter's transcript (PRs 83
  to 91, 93, 105 and 114): 18.02, 18.07, 18.04 and 18.03 rerun after script
  edits, with 18.04 now reading stored dates from a full history and 18.03's
  step 8b range query waiting until it ends at zero; 05.02, 05.06, 07.01 and
  07.04 gain guards (a cluster context check, a kind version check, a port
  check, a chart digest check before install); 11.11 rerun on a runner with
  its recording kept and 12.10 rerun with its transcript replaced; 00.02 and
  08.03 lab headers corrected and 18.05's runtime header confirmed; and the
  six open items of 18.12 are done (a rerun with the preflight, the audit
  replay, a mining-pool macro fix, negative tests, a standalone quarantine
  test and a `kubectl debug` capture). PR 79 rescores SSDF PO.2 and RV.3 in
  18.03, and PR 69 holds small review fixes to 18.09, 18.02, 07.03 and 15.10.
- Style: the em dashes in the guide's prose are gone. 5,651 outside code
  before, 0 after, 4,808 lines changed in 176 files (PR 80), then 208 sites of
  damaged punctuation repaired across 90 files (PR 81). Em dashes inside code
  and output blocks stay, because outputs must match their transcripts.
- The cost dashboard's per-tenant panel is titled "Cost per tenant (last 30
  days)" in the dashboard JSON and the tenant budget runbook, which had an em
  dash and an en dash. 13.10 listed panels the dashboard does not have; its
  list now follows the JSON. 13.05 says a newer Strimzi release exists (1.3.1
  was the latest on 2026-12-12) and keeps the 0.40.0 pin.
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
- Appendix B: four definitions. An EndpointSlice lists the endpoints that are not
  ready, too (02.07), so a failing readiness probe marks an endpoint instead of
  removing it (06.05). OIDC identifies workloads to a cloud and not only people
  to the API server (10.03). A beta API that is new since Kubernetes 1.24 is off
  by default (19.07).
- Chapters 00.04, 11.08, 11.09 and the glossary: from 1.38 the API server
  answers consistent single reads from its watch cache by default
  (`ConsistentGetFromCache`, Beta), except for resources encrypted at rest. The
  1.37 lab and its table are unchanged.
- Chapter 13.02 now says that it pins Kueue 0.17.0 with `v1beta1` manifests,
  which current Kueue no longer serves. The pin itself is unchanged.
- Dated notes in 12.04 (KubeRay 1.8.0 is out; the chapter pins 1.7.1) and in
  12.19 (SGLang 1.0.1 moved its CPU images, and there are Arm CPU tags for
  1.0.0 and 1.0.1).
- Envoy AI Gateway is now called Agent Router. Chapter 12.18, the guide README
  and Appendix B and D say so. The API group, charts and images are unchanged.
- Chapters 12.12 and 12.20 name NVIDIA's NVSentinel as an open GPU fault
  remediation controller. It was not run.
- Chapter 19.07 has a short box on what to check before an upgrade to 1.38.
- Chapters 06.04 and 19.01: Pod-level resources and in-place Pod-level resize
  are Stable in 1.38, and both chapters now describe the LimitedSwap change.
- Chapter 12.11: partitionable devices, consumable capacity and device binding
  conditions are Stable in 1.38. A dated note says so, and the 1.37 lab and its
  table are unchanged.
- Chapters 12.03 and 12.16 said the `GenericWorkload` gate was enough for
  built-in gang scheduling on 1.37. The `scheduling.k8s.io/v1beta1` API group
  must be enabled too. Both chapters now also say what moved to beta in 1.38.
- Appendix A and D said stable kuberc was only targeted for 1.38, and Appendix B
  listed it as Beta. It shipped in 1.38 with `kubectl.config.k8s.io/v1`, and
  the older versions are deprecated.
- Chapter 12.08 section 4 no longer says the Part 12 pieces ran as one
  platform. No run of that sequence is recorded, so the section is now labelled
  not run.
- `labs/07-08.sh` runs to the end again. The buildah and skopeo digests it
  pinned are gone from quay.io, because the publisher rebuilds those version
  tags daily. It now pins the publisher's `-immutable` tags by digest, and
  chapter 07.08 gains a section on why a pinned image can still disappear.
- `secret-scan.yml` parses again (PR 78). An unquoted `: ` in a step name made
  the workflow invalid from PR 52 on, so pull requests had no gitleaks check;
  with it back, two narrow allowlist entries cover the 16 flagged lines, all
  false positives in chapters merged while it was down.
- The gate unit tests no longer fail when a run crosses 00:00 UTC.
  `test_scanner_registry.py` pins the date the static gate sees to the test's
  own date, and `test_registry.py` passes `--today`. With the test's date one
  day behind the gate's, the old test failed and the new one passes.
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
- Code-scanning triage of the 2,160 alerts open on 2026-12-22. Vulnerable Go,
  npm and `mkdocs-material` versions are bumped, the Python bases move to
  current digests, the job cleaner drops pip, and the platform `orders` and
  `payments-worker` images move to `distroless/static-debian13`. Some platform
  roles are narrower, the Karpenter smoke test has its own restricted
  namespace, and the single-region and multi-region EKS trees have no default
  public range (you give your own; `0.0.0.0/0` needs an explicit opt-in that
  production refuses) and turn VPC flow logs on for production. Accepted
  findings are in `.trivyignore.yaml`. Everything else, the unfixed image
  findings and the GKE subnet and node-image findings included, is not
  accepted; the run artifacts list it all. The Security tab now gets CRITICAL
  and HIGH only, without the accepted findings and without unfixed image
  findings. Local scans predict 10 open alerts after the next run on `main`:
  six for `mlflow` 3.17.2, which waits for new recordings of the 18.04 and
  12.08 labs, and four from the retired tfsec job. `SECURITY-SCAN.md` has the
  numbers and what is still open.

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
