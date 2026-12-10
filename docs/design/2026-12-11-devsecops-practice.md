# DevSecOps in practice: extending the guide, design

* **Status:** Draft, awaiting the owner's approval
* **Date:** 2026-12-11
* **Decision record:** [ADR 0010](../adr/0010-part-18-devsecops-practice.md)
* **Builds on:**
  [the security-first rewrite](2026-10-29-security-first-rewrite.md)

Chapter references use the guide's own form: `05.02` is Part 05, chapter 02.
A reference such as `05.09:200` is a chapter and a line number. The line
numbers come from a first-pass coverage check and are re-read by the batch
that touches the chapter.

## 1. Verdict

The guide covers the controls well and the layer around them thinly.

* **Part 05 is strong and is not the problem.** It has 11 chapters and about
  13.8k lines (00 to 10): RBAC, Pod Security, supply chain, secrets at rest,
  kernel isolation, hardening, admission, audit and Falco, a platform-team
  chapter and a capstone. `07.03` (2,301 lines) runs Gitleaks, TruffleHog,
  Semgrep, CodeQL, Trivy, Grype, ZAP, Scorecard and zizmor with
  deliberate-failure controls. Parts 11, 14 and 15 carry signing, Vault and
  External Secrets, the Terraform pipeline and incident response.
* **The coverage counts are first-pass.** Twelve cluster files hold 423
  roadmap topics, rated section 148, chapter 39, mention 113, none 123. A
  verification pass moved more ratings up than down, but the verified ratings
  were not recounted, so 123 is a ceiling for "none".
* **The gaps are mostly the layer around the controls.** The guide runs the
  tools but has little on how to rank findings, run a programme or measure
  it.
  * **Ranking and measuring.** No EPSS or KEV, no SLA table, no security
    metrics, no maturity model (DSOMM or SAMM), no champions model.
  * **Threat-model method.** One good worked model, but no DFD vocabulary and
    no risk scoring.
  * **Pipeline and application security.** No CI/CD threat model (CICD-SEC),
    no poisoned pipeline execution, no teaching of vulnerability classes
    (SQLi, XSS, SSRF and the like), no API authorisation (BOLA) material.
  * **Secrets and identity, hands-on.** SOPS and Sealed Secrets are described
    only, and 11.05:96-100 says nothing was run. No SPIRE, no Secrets Store
    CSI driver, no push protection or leak runbook, no kubectl login through
    a real identity provider.
  * **Posture, detection and AI.** No kube-bench CI gate or kubescape. Falco
    rules are tuned and never written from scratch. Tetragon and automated
    response are cited and not run. No agent or LLM-application security.
  * **Non-security platform.** No DRA, no SLO engineering, no bare-metal
    chapter, no node-health or capacity-headroom material.
* **Parts 16 and 17 are README outlines** and stay a separate track.

Terms the first-pass check searched for and did not find in the guide: EPSS,
KEV, DSOMM, SAMM, Threat Dragon, Threagile, CICD-SEC, PushSecret, kubeseal,
SecretProviderClass, ResourceClaim, Pyrra, Sloth, gitsign,
actions-runner-controller, kubescape and BOLA. Team Topologies appears in 4
files and burn-rate wording in 7.

## 2. Constraints

* **The marker rule.** The authoring spec (section 3) allowed the
  `insecure-on-purpose` marker only in `05-security/` chapters, and the gates
  fail anything else. A new attack-then-fix chapter outside Part 05 needs a
  gate and ADR change first. That is batch B0.
* **The chapter contract.** Every chapter meets section 2 of the authoring
  spec, and the lab runs before the chapter is written (section 5).
* **No AWS or GCP clusters.** ADR 0009's no-cloud rule holds. A GKE lab would
  need budgeted GCP credits, which this plan does not set aside, so no GKE
  work is in this plan.
* **Labs run on GitHub runners by default.** A runner has 4 vCPU and 16 GiB
  of memory and costs nothing on a cloud account. The generic job in
  `lab-on-runner.yml` runs any lab script on a kind cluster and uploads the
  transcript.
* **Nothing is framed around any exam or certification.**
* **No existing chapter is renumbered**, so no URL breaks. New chapters in
  existing Parts take the next free numbers.

## 3. New chapters

The new directory is `18-devsecops-practice/`. Part 05 is closed by its
capstone and is already large, and 07.03 is too long to absorb pipeline
material, so the practice and programme layer gets its own Part. The other
new chapters go in the Parts where they naturally sit.

### Part 18: DevSecOps in practice

**18.01 Threat modelling as a method**
* Scope:
  * DFD element vocabulary. The diagram at 00.08:53 is a DFD but is never
    named one.
  * The Manifesto's four questions mapped onto 00.08:41's four, including the
    missing "did we do a good job" step.
  * STRIDE per element versus per interaction, and attack trees (AND/OR) for
    "read the payment credentials".
  * Likelihood x impact rating, CVSS v4 base versus environmental, and why
    DREAD is not used. A CIA tag on each asset A1..A8.
  * A step-by-step procedure for modelling a new service from a blank page.
  * Model-as-code: Threagile or pytm, diffed against `THREAT-MODEL.md` in CI,
    with a stale-model check fired by the reread triggers in 05.09:85.
* Anchor: `examples/bookstore/THREAT-MODEL.md`, plus a new model for a
  "reviews" service written from scratch.
* Lab: GitHub Actions runner (Threagile or pytm). Threat Dragon is cited only.

**18.02 The DevSecOps lifecycle and operating model**
* Scope:
  * A Plan-to-Operate table showing which Bookstore control sits at each
    stage, with the shift-right loop (Falco, audit and drift findings feeding
    back into the pipeline).
  * Defence in depth as one worked page: one threat against the admission,
    PSA, NetworkPolicy, mTLS and runtime layers, plus the failure where one
    layer is assumed to cover another.
  * Zero trust mapped to NIST SP 800-207 using controls the guide teaches.
  * Guardrail versus gate: what warns, what blocks, who can override.
  * Champions, the Team Topologies interaction modes for security, and a
    risk-tiering rule for full versus light review.
  * Exception approval and escalation (the human half of the registry in
    05.09:200), plus a blameless security postmortem.
* Anchor: the 05.09 registry and checklist.
* Lab: kind, using Kyverno audit-to-enforce as a "guardrail then gate"
  rollout.

**18.03 Maturity, drivers and metrics**
* Scope:
  * A DSOMM scorecard of the Bookstore platform (current versus target, three
    levels), with a SAMM comparison and ASVS as the application requirements
    list.
  * SSDF practice mapping. EO 14028, CRA and NIS2 appear in a "why now" table
    only.
  * Security metrics: time-to-fix by severity, share of workloads at
    `restricted`, open versus expired exceptions, policy-violation trend,
    false-block rate, and security MTTD and MTTR versus DORA.
  * A half-page on FAIR-style expected loss.
* Anchor: data from `security/namespace-exceptions.yaml`,
  `.trivyignore.yaml` and admission audit results.
* Lab: kind. A script plus a PrometheusRule and a dashboard built from the
  registry and PolicyReports.

**18.04 Vulnerability management at scale**
* Scope:
  * EPSS and CISA KEV as ranking inputs, CVSS explained, and a written
    ordering rule, with a worked example where a lower-CVSS finding outranks
    a higher one.
  * A severity-by-exposure SLA table, with a pipeline check that fails when a
    finding is past its window.
  * Scheduled rescan of published digests and stored SBOMs (05.09:196 admits
    this is missing).
  * Dependency-Track actually run (it is "cited, not run" at 05.09:177), and
    DefectDojo for dedup and ownership.
  * Transitive dependencies you cannot bump (override, replace, compensate),
    and Python and Node SCA (pip-audit, npm audit) for the ML images.
* Anchor: the Bookstore SBOMs from 07.03 and the VEX lab
  (`examples/security-lab/labs/05-03-vex.sh`).
* Lab: runner (scheduled workflow, API fetches of EPSS and KEV) and kind
  (Dependency-Track, DefectDojo).

**18.05 Dependency attacks and update automation**
* Scope:
  * Typosquatting. 14.12:41 points to 05.03 for this, but 05.03 has no such
    text.
  * Dependency confusion, and the Go module proxy and checksum database.
  * Install-script malware, with the xz-utils and Shai-Hulud cases and why a
    CVE scanner misses them.
  * Slopsquatting and hallucinated dependencies, with a package-existence and
    age check on agent-authored PRs.
  * Renovate for Helm, Kustomize, Argo CD Applications and Terraform pins, and
    base-image digest bumps with a cooldown and an auto-merge policy.
  * Hash pinning (`go mod verify`, `pip --require-hashes`, `npm ci`) and
    vetting third-party charts and images before adoption (Scorecard on the
    upstream).
* Anchor: `examples/bookstore/ci/dependabot.yml`. Dependabot is configured
  but never run.
* Lab: runner.

**18.06 Application security for platform engineers**
* Scope:
  * A table mapping OWASP Top 10:2025 categories and CWE IDs to Kubernetes
    controls and scanners (G202 to CWE-89 and so on).
  * Vulnerability classes (SQLi, XSS, path traversal, command injection, XXE)
    and secure-coding primitives (parameterised queries, allow-lists, output
    encoding, `html/template`).
  * SSRF as the metadata-to-kube-API attack chain, which 02.06:507-532
    mitigates without naming it. Reproduce, fix and rescan on the vulnerable
    fixture.
  * SAST: engine trade-offs, taint source-to-sink, writing a Semgrep rule with
    `semgrep --test`, a baseline and new-findings-only gate, suppression
    policy, and SARIF with `upload-sarif`.
  * A secure code-review checklist, a build-versus-buy paragraph (Sonar,
    Snyk), and Bandit on the ML Python.
* Anchor: `examples/bookstore/ci/fixtures/vulnerable/main.go` and
  `ci/semgrep/bookstore.yml`.
* Lab: runner.

**18.07 API security and DAST beyond baseline**
* Scope:
  * BOLA, BFLA, mass assignment and resource consumption, with a deliberately
    weak endpoint on a lab-only Bookstore service. The attack and the fix (a
    per-object check the mesh cannot make).
  * JWT flaws: `alg:none`, RS256 to HS256 confusion, weak HMAC secrets, a
    naive verifier forged then fixed, and a code-level verifier checklist.
  * ZAP active and authenticated scans and the Automation Framework plan,
    only against a disposable deploy.
  * Nuclei, and Schemathesis fuzzing from OpenAPI in CI (the Scorecard
    "Fuzzing 0" at 07.03 is the gap it closes).
  * Where a WAF stops helping (13.07).
* Anchor: ZAP step 11 in 07.03 and the Keycloak and JWT setup in 13.04.
* Lab: kind in a lab-labelled namespace, and runner.

**18.08 The pipeline as a target**
* Scope:
  * The OWASP CI/CD Top 10 (CICD-SEC-1 to 10) mapped to the existing
    controls, and a STRIDE pass over the Git, CI, registry and GitOps path.
  * Poisoned pipeline execution (direct, indirect and public), a
    template-injection exploit then the `env:` fix, and zizmor clearing.
  * `pull_request_target` shown with an exploit run and the safe
    `workflow_run` split.
  * Per-job `GITHUB_TOKEN` limits (the setting audit is also in 18.09).
  * Harden-Runner block mode actually run (07.03:1892 says it never was).
  * CI secrets hygiene and a long-lived credential inventory.
  * A versioned reusable-workflow release with a pinned caller, and a list of
    what a team may not override.
* Anchor: `bookstore-pipeline.yml` and
  `ci/fixtures/vulnerable/bad-workflow.yml`.
* Lab: runner. CI/CD Goat is cited only.

**18.09 Runners and repository governance on Kubernetes**
* Scope:
  * actions-runner-controller with ephemeral one-job runners on kind.
  * Why DinD and `docker.sock` break isolation (05.02:469 teaches this for
    Pods only).
  * NetworkPolicy and workload identity for runner Pods, and separating
    runners by trust level.
  * Org Actions policy as code (pinning required, read-only default token,
    fork-PR approval) and rulesets as code with required checks, bypass
    actors and tag protection.
  * Signed commits with gitsign, `required_signatures`, and Argo CD
    commit-signature verification before sync.
* Anchor: the Argo CD chapter 07.04 and the live ruleset query at 07.03:1888.
* Lab: kind (ARC) and runner (`gh api` or the Terraform GitHub provider).

**18.10 Secrets practice: the developer side and leak response**
* Scope:
  * GitHub push protection, secret scanning alerts and the bypass flow,
    backing up the skippable pre-commit hook.
  * A detect-secrets or gitleaks baseline for legacy repos, and a scheduled
    full-history sweep.
  * A leak runbook: revoke at the provider first, blast-radius inventory,
    checking key usage in audit logs, and a history-rewrite decision
    (filter-repo and BFG, forks and caches, rotation always).
  * BuildKit `--mount=type=secret` and proof with `docker history`.
  * A secret inventory table (type, where it lives, how it rotates, who reads
    it), leak points in logs, traces and `kubectl describe`, and reload on
    rotation (Reloader versus restart).
* Anchor: the 07.03 secrets stage and `make-history.sh`.
* Lab: runner.

**18.11 Posture and compliance as code**
* Scope:
  * A kube-bench CI gate (exit code policy, scheduled run, stored results).
  * kubescape, `trivy k8s` and Trivy Operator ClusterComplianceReport
    (switched off at 05.08:1233) read control by control, compared with
    kube-bench.
  * Policy reports as retained evidence, with control IDs tagged on each
    policy, and a recurring evidence bundle: attestations, scan state and
    retention by digest.
  * SOC 2 and SSDF columns on the 05.09 control map.
  * OpenSCAP and node OS profiles as a short note (immutable-OS caveat), with
    Prowler's Kubernetes provider on kind.
* Anchor: 05.06 kube-bench pinned to `cis-1.12`, and the 05.10 evidence
  table.
* Lab: kind, and runner (CI gate).

**18.12 Detection engineering and response drills**
* Scope:
  * A Falco rule written from scratch with macros, lists and a unit test (the
    guide only overrides one macro, 14.13:471-486).
  * ATT&CK technique IDs on rules with a detection-coverage matrix, and Falco
    k8saudit rules for exec, secret reads and RBAC changes.
  * Tetragon TracingPolicy with Sigkill enforcement versus Falco, and Falco
    Talon auto-isolation with the false-positive risk analysis.
  * A security alert map: what pages, what is logged, what is dropped.
  * Attack emulation to prove each detection, then a security game day with a
    timeline giving MTTD and MTTR.
  * NIST SP 800-61r3 vocabulary and container evidence capture.
* Anchor: the 05.08 Falco lab and quarantine runbook, and the 15.10 severity
  matrix.
* Lab: kind. eBPF needs a Linux kernel, so it runs on a runner if the lab
  host cannot.
* Check first: whether Stratus Red Team has usable Kubernetes techniques. If
  not, hand-written atomic Pod actions replace it.

### New chapters in existing Parts

**10.07 IaC scanning and cloud IAM guardrails**
* Scope: Checkov versus Trivy config on a deliberately weak Terraform fixture
  (which free IaC scanners are alive: tfsec folded into Trivy, Terrascan
  archived); tflint, `terraform test` with `command = plan` and mock
  providers, `terraform show -json`, import and moved blocks; permission
  boundaries, SCP design, an IAM evaluation-order walkthrough (scattered
  across 14.05, 10.03 and 14.07), `iam:PassRole` escalation as a
  Kubernetes-to-cloud pivot, secrets kept out of state with ephemeral and
  write-only values; GitHub OIDC to GCP Workload Identity Federation (14.07
  covers AWS only); CSPM, CNAPP and CIEM vocabulary.
* Anchor: `examples/bookstore-platform/terraform` and 10.02.
* Lab: runner, no cloud account. The GCP federation is cited and not run.

**11.11 Secret delivery patterns: SOPS, Sealed Secrets, CSI, Transit**
* Scope: the same Bookstore secret delivered by SOPS with age keys and KSOPS,
  by Sealed Secrets (controller key backup and DR loss), by External Secrets
  including PushSecret and generators, and by the Secrets Store CSI driver
  (`SecretProviderClass`, sync as Secret); which of them leaves material in
  etcd; Vault Transit (encrypt, rotate, rewrap), Vault JWT auth from GitHub
  Actions, and OpenBao and the BSL change; a decision matrix with a written
  result; a DEK/KEK diagram.
* Anchor: 11.05 (which says these were "described for comparison" at :96-100)
  and 15.05.
* Lab: kind.

**11.12 PKI and workload identity: cert-manager, SPIFFE and SPIRE**
* Scope: a CA hierarchy (offline root, online intermediate, Vault PKI) and
  revocation versus short lifetimes (05.01:1095 gives one line on no CRL);
  cert-manager properly (ACME and DNS-01 versus HTTP-01, renewal and expiry
  alerts, `CertificateRequest` debugging, trust-manager); SPIRE deployed
  (server, agent, attestors, registration entries, JWT-SVIDs) and istio-csr;
  a real SVID inspected inside the mesh, which 11.04:385 says is only cited;
  a production signer for `PodCertificateRequest`; a non-human identity
  inventory (every ServiceAccount, cloud role and CI identity); a
  post-quantum paragraph.
* Anchor: the 05.01 Pod certificates lab, 11.04, and the 13.07 edge CA.
* Lab: kind. ACME issuance is cited or uses a local ACME server such as
  pebble.

**12.09 Securing LLM serving and the model supply chain**
* Scope: a per-risk OWASP LLM Top 10 table applied to a real LLM service
  (12.01:148 declares most items "not present" for the recommender); a model
  digest check or signature at load, which 12.06:232 and 12.07:177 say is not
  built; ModelScan or picklescan, safetensors conversion, an admission rule
  on model sources and pinned revisions, and AI-BOM; vLLM runtime hardening
  and the endpoint auth proxy; egress allow-listing for LLM APIs, with token
  and loop limits.
* Anchor: the 12.06 pickle lab and KServe.
* Lab: kind on CPU with a small model.
* Check first: tool behaviour for ModelScan, model-signing and the ML-BOM
  claim.

**12.10 Securing agents and MCP servers**
* Scope: a threat model with OWASP LLM and MITRE ATLAS; agent identity (a
  per-agent ServiceAccount, and a broker that holds credentials so they never
  enter prompts) and per-tool least privilege; FQDN egress policy (Cilium)
  for an agent; ephemeral gVisor sandbox Pods per task via RuntimeClass;
  deploying an MCP server (transport, authn/z, tool-description injection);
  a prompt-injection test in CI (promptfoo or garak) and human approval for
  destructive actions; audit logging of prompts and tool calls.
* Anchor: the 12.07 per-step ServiceAccount pattern and the 05.05 gVisor lab.
* Lab: kind. The MCP authorisation spec needs a primary source first.

**06.07 SLOs and error budgets**
* Scope: SLI choice for the Bookstore (availability, latency histogram,
  freshness), request-based versus window-based SLOs, and budget arithmetic;
  an error-budget policy document, and multi-window multi-burn-rate PromQL
  with exact windows; SLO-as-code with Sloth or Pyrra and OpenSLO, tied to the
  Argo Rollouts gate in 15.06.
* Anchor: the ASCII SLO sketch in 06.05 and the 13.09 burn-rate sidebar at
  :783-790.
* Lab: kind.

**10.08 Self-managed and bare metal**
* Scope: LoadBalancer without a cloud (MetalLB, Cilium L2 or BGP, kube-vip);
  replicated storage (Longhorn or Rook-Ceph) with failure drills; an
  immutable node OS (Talos or Flatcar) and the node-image rotation workflow;
  Cluster API with kubeadm or Talos, and a managed-versus-self-managed table
  extending 10.01.
* Anchor: 10.01 Diagram B and 02.02:656 (the only MetalLB mention).
* Lab: MetalLB and Talos-in-Docker on kind or a runner. Longhorn and Rook
  are cited unless a heavier run is done on the lab host, where the second
  disk is slow, so keep it to one lab-heavy job.

## 4. Extensions to existing chapters

Sizes are rough line counts.

* `00-foundations/08-security-foundations.md` (about 60): name the diagram a
  DFD, the Manifesto mapping, CIA tags, reading links, a pointer to 18.01.
* `05-security/09-running-security-on-a-platform-team.md` (about 80): an SSDF
  column, a regulatory pointer, the review-tiering rule, the exception
  approver, a Team Topologies link.
* `05-security/03-supply-chain.md` (about 70): typosquatting text, which also
  fixes the dangling reference at
  `14-eks-in-production-a-to-z/12-supply-chain-security.md:41`, plus an
  AI-authored-dependency note.
* `05-security/07-admission-control-and-policy-as-code.md` (about 250): a
  Kyverno registry allow-list, Kyverno mutate and generate, a break-glass
  path for a wedged policy engine, and a VAP versus Kyverno versus Gatekeeper
  decision table.
* `05-security/02-pod-security.md` (about 100): a PSA migration playbook and
  a worked AdmissionConfiguration exemption.
* `05-security/06-control-plane-and-node-hardening.md` (about 120): kubectl
  login through a real IdP (Dex or the 13.04 Keycloak).
* `05-security/08-audit-detection-and-incident-response.md` (about 50): an
  ATT&CK column and links to 18.12.
* `05-security/04-secrets-and-cluster-hardening.md` (about 50): DEK/KEK
  drawn, a KMS v1 deprecation note.
* `00-foundations/02-containers-and-images.md` (about 200): `.dockerignore`,
  COPY versus ADD, musl versus glibc, a deleted-file layer recovered with
  `docker save`, a before and after hardening measurement, a base-image
  policy.
* `07-delivery/03-cicd-pipeline.md` (about 120): a SAST gate and baseline
  stage, SARIF upload, a SAST, DAST and IAST table.
* `07-delivery/04-gitops-argocd.md` (about 80): commit-signature
  verification before sync.
* `07-delivery/01-packaging-helm.md` (about 80): verifying third-party
  charts: signature, render, scan, mirror, pin.
* `02-networking/06-network-policies.md` (about 80): admin and baseline
  policies, an FQDN egress pointer.
* `11-advanced-production-patterns/04-service-mesh.md` (about 40): capture
  one ztunnel SVID.
* `11-advanced-production-patterns/10-platform-engineering.md` (about 100):
  DORA instrumentation from Git and Argo CD, a security metrics link.
* `12-kubernetes-for-machine-learning/02-gpus-and-accelerators.md` (about
  250): DRA with ResourceSlice, ResourceClaimTemplate and a DeviceClass with
  CEL, versus the device plugin and time-slicing.
* `12-kubernetes-for-machine-learning/06-model-serving-and-inference.md`
  (about 120): Gateway API Inference Extension (InferencePool), K8sGPT-style
  tools with read-only RBAC.
* `14-eks-in-production-a-to-z/07-infrastructure-cicd-and-drift.md` (about
  80): wire an IaC scanner and plan policy into the PR workflow (14.07:213-215
  says none runs).
* `15-day-to-day-production-ops/10-incident-response-and-on-call.md` (about
  80): security incident types, 800-61r3, a leaked-credential runbook link.
* `15-day-to-day-production-ops/09-hotfix-workflow-and-breakglass.md` (about
  50): a time-boxed cluster-side break-glass binding.
* Chapter 13.09, the observability chapter of the grand capstone (about
  120): HA Prometheus, remote_write, and a Thanos, Mimir and
  VictoriaMetrics comparison.
* `06-production-readiness/03-tracing.md` (about 100): a fourth signal, pprof
  with Pyroscope or Parca.
* `06-production-readiness/06-capacity-and-cost.md` and
  `10-cloud-and-managed-kubernetes/06-node-autoscaling-cost-multicloud.md`
  (about 100): pause-pod overprovisioning, scale-up latency, scheduled
  scaling.
* `08-day-2-operations/03-troubleshooting-playbook.md` (about 100): node
  health with NPD, auto-repair, a NotReady runbook.
* `appendix/B-glossary.md` and `appendix/D-further-reading.md` (small): new
  terms and sources for every chapter above.

## 5. Deliberately left out

* **Roadmap items with little Kubernetes relevance.** OSCAL and InSpec or
  CINC, CIS Controls (one paragraph in 18.11), FAIR (half a page in 18.03),
  ISO 27001, PCI, HIPAA and FedRAMP beyond a drivers table. 15.12:824-832 and
  14.17:841-848 already put SOC 2, HIPAA and PCI programmes out of scope.
* **Tools given one line or one table row.** Docker Scout, Docker Bench and
  the CIS Docker Benchmark, Notation, Tracee and KubeArmor, Sonar and Snyk (a
  build-versus-buy paragraph in 18.06), OCSF and Sigma.
* **Belongs to another book.** Running a SIEM, a general interview-prep
  format (the interview themes become "Test your understanding" questions),
  certificate-exam material and cert ROI. The Terraform Associate item is
  dropped under the no-certification rule.
* **Cited, not built.** Juice Shop, WebGoat, PortSwigger, crAPI, CloudGoat,
  TerraGoat and AI Goat go in Further reading. CI/CD Goat needs Jenkins,
  GitLab and Gitea.
* **GKE work and AKS.** GKE chapters (Parts 16 and 17) would need budgeted
  GCP credits, which this plan does not set aside, so they stay a separate
  track and are not in this plan. If a single GCP run ever happens, the
  candidates are Workload Identity, GitHub-to-GCP federation and Binary
  Authorization. An AKS chapter needs an Azure account. If wanted later, add
  an AKS column to the Part 10 tables.
* **Low-priority platform gaps, deferred.** Image-pull caching, egress
  gateways and dual-stack, edge and Windows nodes, testing platform code
  (Chainsaw, `helm unittest`), and CloudNativePG day-2 with PgBouncer. They
  are candidates for a final optional batch.
* **Already covered, so not rewritten.** Gateway API, cert-manager basics,
  upgrades, multi-tenancy, Crossplane and Backstage, the ZAP baseline,
  Scorecard, Sigstore keyless signing, OIDC federation to AWS, and
  break-glass (15.09 is a full chapter).

## 6. Order of work

**B0: foundations (first, sequential, small).**
* ADR 0010 and the gate edit that allows the marker in
  `18-devsecops-practice/`. The fallback, if the gate change were refused, is
  to put the attack-and-fix chapters in Part 05 as 05.11 onward, after the
  capstone.
* The `18-devsecops-practice/` skeleton and README, and the Part entry in the
  guide's table of contents.
* The generic runner job in `lab-on-runner.yml`.
* The shared-file rule: batches never edit the guide README, the mkdocs nav,
  `.github/security-gates-enforced.txt`, `security/namespace-exceptions.yaml`,
  `.trivyignore.yaml` or the appendices. One integration commit after each
  round does all of those.
* The pre-publication `check_link_later.py` run is the final check for B0 and
  for each integration pass.

**Batches.** Each batch owns the files it lists.

| Batch | Contents |
|---|---|
| B1 | 18.01, 18.02, 18.03; extend 00.08, 05.09 |
| B2 | 18.04, 18.05; extend 05.03, 14.12:41, 07.01; a scheduled workflow |
| B3 | 18.06, 18.07; extend 07.03; `examples/bookstore/ci` |
| B4 | 18.08, 18.09; extend 07.04, 15.02 pointer; starts after B3 |
| B5 | 18.10, 11.11; extend 05.04 |
| B6 | Containers and admission: extend 00.02, 05.07, 05.02, 02.06 |
| B7 | 18.11, 11.12; extend 05.06, 11.04 |
| B8 | 10.07; extend 14.07, 10.03 |
| B9 | 18.12; extend 05.08, 15.10, 15.09, 14.13 |
| B10 | 12.09, 12.10; extend 12.06, 12.01 |
| B11a | 06.07, 13.09, 06.03 |
| B11b | 10.08, 08.03, 06.06, 10.06 |
| B11c | 12.02 DRA, 11.10 |

**Parallelism.**
* The batches touch disjoint files and can run in parallel, except that B4
  waits for B3, because both edit 07.03 and `ci/scan.sh`.
* B11c edits 11.10 after B1's 18.03 exists, so it can link to it.
* Labs on a GitHub runner (B2, B3, B4, B5 and parts of B1 and B7) use no lab
  host capacity. The kind labs (B1, B6, B7, B9, B10 and B11) should run at
  most about two heavy ones at once on the lab host, because its RAM and
  fsync are the limit.

**Suggested priority.** B0, then B1, B2 and B3 together, then B4. Then B5,
B6, B7 and B9. Then B8, B11b, B11a and B11c, and last B10. After each round,
one integration commit does the README, nav, enforced-gates list, registry
entries, glossary and Further reading, replaces `link-later` markers, and
commits the evidence transcripts.

## 7. Facts to source before writing

Nothing here was run, and no upstream fact was checked, when this plan was
made. Each item needs a primary source or a run before it goes into a
chapter:

* DRA stable status in Kubernetes 1.37.
* Stratus Red Team's Kubernetes techniques.
* Threagile and pytm CI usage.
* CVSS v4 specifics.
* BOD 22-01 timings.
* ASVS 5.0.
* GitHub org-level setting names for Actions policy and rulesets.
* ModelScan, model-signing and ML-BOM behaviour.
* The MCP authorisation spec.

The coverage counts in section 1 are first-pass. The line citations are those
of the coverage check, apart from the chapters read while writing the plan:
the authoring spec, ADR 0009, and the headings of 05.00 and 05.09. The batch
that touches a chapter re-reads the lines it cites.
