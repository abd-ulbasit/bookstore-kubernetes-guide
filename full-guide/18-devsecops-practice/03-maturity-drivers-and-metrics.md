# Maturity, drivers and metrics

> A scorecard that cites its evidence, the rules that ask for security work
> now, and six measures a machine computes from the registry and the
> admission audit results. A maturity claim is only as good as the check
> behind it. The lab runs the scorecard check, tests the alert rules, and
> builds a PrometheusRule and a Grafana dashboard on kind.

**Estimated time:** ~40 min read · ~25 min hands-on (the lab is scripted and
takes about 17 min on a 4-core laptop)

**Lab tier:** A, on a kind cluster you own. Part 1 of the lab needs no
cluster, and nothing in it reaches a cloud account.

**Prerequisites:**
[05.09](../05-security/09-running-security-on-a-platform-team.md): the
registry and its expiry ·
[05.07](../05-security/07-admission-control-and-policy-as-code.md): Kyverno
audit and PolicyReports ·
[06.01](../06-production-readiness/01-observability-metrics.md): Prometheus,
ServiceMonitor, PrometheusRule ·
[05.02](../05-security/02-pod-security.md): the `restricted` level ·
[07.03](../07-delivery/03-cicd-pipeline.md): the pipeline the SSDF table
points at

**You'll know after this:**

- read a DSOMM scorecard row and say which evidence string backs it, and what
  that string does not prove
- explain why a registry entry with no clock is a promise, not a control
- name the three loops of the programme and the lab steps that check each one
- read a posture ratio with and without the exempt namespaces, and say what
  the difference shows
- say what a rule test can check on its own, and what it cannot

<!-- tags: devsecops, maturity, dsomm, samm, asvs, ssdf, metrics, prometheus, grafana, kyverno, exceptions, compliance -->

## Why this exists

Part 05 builds the controls, and [07.03](../07-delivery/03-cicd-pipeline.md)
runs them in a pipeline. Chapters [18.01](01-threat-modelling-as-a-method.md) and
[18.02](02-devsecops-lifecycle-and-operating-model.md) give the method for modelling threats and
the operating model around the controls. None of that tells a programme
where it stands, why it has to move, or whether it is moving. This section
answers those three questions with records a reviewer can read and checks a
machine can run.

A score without evidence is an opinion, and a registry entry without a clock
is a promise. At commit `4d50ccc`, the one the lab recorded, the guide's own
registry held 64 entries: 40 namespace exceptions and 24 scanner ignores.
The registries grow as exceptions are added, so the counts in this chapter
are those of that commit, not of the current branch. The soonest
expiry is 2027-04-30, and the lab read it as 138 days away on its run date,
2026-12-12. The run was at 05:53 UTC, so the soonest expiry was 138.8 days
away, and 138 is that figure rounded down. Each of those entries stops
counting on its date, and the lab shows what that looks like in Prometheus.

Several published models measure this work. The [DSOMM data][dsomm] used
here is version 5.0.2, read from the v5.1.0 tag's generated model file.
[OWASP SAMM 2.0](https://owaspsamm.org/model/) and
[OWASP ASVS 5.0.0](https://asvs.owasp.org/) describe the same kind of work
from other angles. ASVS states that each of its requirements can be
verified as pass or fail, which is the standard a score row should meet too.
[NIST SP 800-218](https://csrc.nist.gov/pubs/sp/800/218/final), the Secure
Software Development Framework (SSDF), is at Version 1.1 in its final form.

Some rules ask for this work now, with dates attached. The EU Cyber
Resilience Act starts manufacturer reporting of actively exploited
vulnerabilities on 2026-09-11 (the [Commission's reporting page][cra]), and
its main obligations apply from 2027-12-11 (the [Commission news
item][cra-news]). A programme that cannot show its own dates will have to
reconstruct them under pressure.

## Mental model

Three loops, and each one writes a record a reviewer can read.

- **Score.** The DSOMM scorecard. Each row is an activity from the model,
  marked met, targeted or a gap. A met row carries an evidence string, and a
  lookup checks every row against the pinned model file. A row with a
  misspelt activity or an absent evidence string is refused. The lab steps
  are 2, 2a and 2b, in the evidence at
  [18-03.txt](../examples/security-lab/evidence/18-03.txt), from the line that starts
  `## step 2:` to the line before `## step 3:`.

- **Drive.** The SSDF practices and the dated rules. SSDF Version 1.1 groups
  its practices into Prepare the Organization, Protect the Software, Produce
  Well-Secured Software and Respond to Vulnerabilities. Every rule that asks
  for work carries a date. Every exception carries an expiry. The exception
  registry is owned by
  [05.09](../05-security/09-running-security-on-a-platform-team.md), which
  also teaches the admission rule for namespace exceptions. The Kyverno audit
  policies and the PolicyReports they write are in
  [05.07](../05-security/07-admission-control-and-policy-as-code.md).

- **Measure.** The registry, the policy reports and the ledgers feed
  Prometheus, and one Grafana dashboard shows them. Prometheus, rules and
  dashboards are taught in
  [06.01](../06-production-readiness/01-observability-metrics.md). The lab
  steps that build this are 5 to 10.

Score says where the programme is. Drive says why it has to move. Measure says
whether it is moving.

## Threats and controls

Each row is a way the maturity work quietly stops being true. Only threats
that this practice creates are listed here. The lab evidence is cited by step
and by line range in the transcript, so you can open the output that backs
each claim.

| Threat | Control this section teaches | Deeper reading |
|---|---|---|
| The maturity score cannot be verified | An evidence string on each met row, and a lookup against the pinned model. Steps 2a and 2b, in the transcript from `## step 2a` to the line before `## step 3` | [05.09](../05-security/09-running-security-on-a-platform-team.md) |
| An exception outlives its date | A pushed expiry gauge and the `SecurityExceptionExpired` alert, so a lapsed entry shows. Step 7, in the transcript from `## step 7` to the line before `## step 8` | [05.09](../05-security/09-running-security-on-a-platform-team.md), [05.07](../05-security/07-admission-control-and-policy-as-code.md) |
| A metric or rule is stale or wrong | Pushgateway never forgets a series, so a pushed value stays until it is deleted. Rules are checked with `promtool` and unit tests, including deliberate breaks. Steps 4, 4b and 4c | [06.01](../06-production-readiness/01-observability-metrics.md) |
| Posture drift is hidden by an aggregate | Two ratios, one with and one without the exempt namespaces, so the gap shows. Step 8, in the transcript from `## step 8` to the line before `## step 8b` | [06.01](../06-production-readiness/01-observability-metrics.md) |
| The measuring tools are a supply chain | Pinned releases, a published SHA-256 check, chart index digests, and a tampered copy that is refused. Steps 1, 1b and 5c | [07.03](../07-delivery/03-cicd-pipeline.md) |
| The dashboard discloses data | Grafana answers HTTP 401 to the dashboard without credentials. Step 10, in the transcript from `## step 10` to the line before `## step 11` | [06.01](../06-production-readiness/01-observability-metrics.md) |

The pushed-metric row follows the [Pushgateway guidance][pushing]: the
gateway never forgets series pushed to it, and it removes the automatic `up`
signal. The rule-testing row follows the [promtool unit test format][promtool].

Ranking the findings the metrics surface, so that the time goes to the right
one first, is covered in [18.04](04-vulnerability-management-at-scale.md).

## Diagrams

A scorecard is only as good as the path its numbers take. The flowchart shows
how a fact travels from a file or a report to an alert or a dashboard panel.
Each hop can fail without a sound, so each one is a place to check.

```mermaid
flowchart LR
    reg["Registry files<br/>namespace-exceptions.yaml<br/>.trivyignore.yaml"]
    led["Ledgers<br/>findings, incidents, blocks"]
    pr["PolicyReports<br/>written by Kyverno"]
    exp["The lab's push step<br/>text samples over HTTP"]
    push["Pushgateway"]
    ksm["kube-state-metrics"]
    prom["Prometheus"]
    rules["Recording rules"]
    out["Alerts and Grafana"]
    reg --> exp
    led --> exp
    exp --> push
    pr --> ksm
    push -- "scraped" --> prom
    ksm -- "scraped" --> prom
    prom --> rules
    rules --> out
```

The Pushgateway is meant for the outcome of a service-level batch job. The
[Prometheus documentation][pushing] says it never forgets a series pushed to
it, and that it removes the automatic `up` signal. A missing push therefore
raises no alert unless you write a rule for it.

Recording rules take names of the form `level:metric:operations`. When a
ratio is needed, aggregate the numerator and the denominator separately and
divide afterwards (the [Prometheus rules guidance][prules]).

## Maturity models

Three published models answer three different questions. This chapter uses
each for one job and does not score one against another.

| Model | Version used | Job in this chapter |
|---|---|---|
| DSOMM | Data 5.0.2, released 2026-09-17 | Pipeline activities by level, scored here |
| OWASP SAMM | 2.0 | The programme frame; this chapter works in one practice |
| OWASP ASVS | 5.0.0, published 30 May 2025 | Application requirements, not scored here |

### DSOMM

The DevSecOps Maturity Model lists activities for a delivery pipeline. The
data file pinned in the scorecard below is model data 5.0.2. It has six
dimensions:

- Agentic AI
- Build and Deployment
- Culture and Organization
- Implementation
- Information Gathering
- Test and Verification

The model has 251 activities across five levels. Levels 1 to 5 hold 29, 75,
80, 43 and 24 activities. This chapter scores levels 1 to 3 only.

The data file is `generated/model.yaml` in tag v5.1.0 of the [data
repository][dsomm-model]. Its meta block reads version 5.0.2, released
2026-09-17. The project publishes no checksum for the file, so the lab pins
the SHA-256 it measured.

### SAMM

OWASP SAMM 2.0 describes a software security programme. It has five business
functions, 15 practices, two streams per practice and three maturity levels.
The practices, by function, are:

- Governance: Strategy & Metrics, Policy & Compliance, Education & Guidance
- Design: Threat Assessment, Security Requirements, Secure Architecture
- Implementation: Secure Build, Secure Deployment, Defect Management
- Verification: Architecture Assessment, Requirements-driven Testing,
  Security Testing
- Operations: Incident Management, Environment Management, Operational
  Management

Strategy & Metrics has two streams, Create and Promote, and Measure and
Improve. This chapter works in that practice. The practice list is from the
[SAMM model page](https://owaspsamm.org/model/) and the [SAMM
overview](https://owaspsamm.org/about/).

**Judgement of this guide.** The table maps DSOMM dimensions to SAMM
functions. The mapping is this guide's own judgement. Neither OWASP nor the
DSOMM project publishes it.

| DSOMM dimension | Closest SAMM function |
|---|---|
| Build and Deployment | Implementation |
| Implementation | Implementation |
| Test and Verification | Verification |
| Information Gathering | Operations |
| Culture and Organization | Governance |
| Agentic AI | No close match |

The Test KPI metrics are the exception. DSOMM files them under Information
Gathering, but they measure the programme itself, so this guide places them
with Strategy & Metrics in Governance. DSOMM names these metric activities
under its Information Gathering dimension, in the Test KPI sub-dimension:

- Level 2: Number of vulnerabilities/severity; Number of
  vulnerabilities/severity/layer; Patching mean time to resolution via PR
- Level 3: Fix rate per repo/product; Generation of response statistics;
  SLA per criticality
- Level 4: Patching mean time to resolution via production

### ASVS

OWASP ASVS 5.0.0 was published on 30 May 2025. It is a list of requirements
for an application, not for the platform around it. It has 345 requirements
in 17 chapters. Counted by the first of its three levels at which each
requirement appears, 70 are L1, 183 are L2 and 92 are L3.

ASVS states its requirements as "must" statements, and each one can be
verified as pass or fail. The standard does not prescribe a development
lifecycle or a CI/CD pipeline. That is why the scorecard below leaves ASVS
out.

In this guide's judgement, four ASVS chapters meet the platform directly: V12
Secure Communication, V13 Configuration, V15 Secure Coding and Architecture,
and V16 Security Logging and Error Handling. The application side of ASVS is
covered in [18.06](06-application-security-for-platform-engineers.md).

No ASVS verification is run in this chapter. The counts and chapter names come
from the release's [flat JSON file][asvs-json]. The standard is at
[asvs.owasp.org](https://asvs.owasp.org/).

### The Bookstore scorecard

The scorecard covers the Bookstore platform of this guide against DSOMM
levels 1 to 3. It is a subset. Each row is an activity where the guide has
evidence or a plan. It is not an assessment of all 251 activities.

The lab checks each row twice. The activity name must exist in the pinned
DSOMM file. A row marked met must name an evidence file, and that file must
contain the evidence string. A met row therefore proves that the evidence
exists. It does not prove that the control works. Read the scorecard as a
record of what is in place, not as a measure of how well it works.

The scorecard is built and checked by steps 2 to 2b of the lab, whose header
is in the hands-on section. The commands and output below come from its
transcript.

**Step 2: the model file.** The lab fetches the DSOMM data file for tag
v5.1.0 and compares its SHA-256 with the pinned value
`319f86d788484f03ac70e39ad1dfb31c09b54a90c38c73abeb6dc945beb68e55`. `verify`
is a helper in the lab script. It prints `sha256 ok` and exits 0 on a match,
and prints a mismatch and exits 1 otherwise.

```bash
curl -fsSL -o dsomm-model.yaml https://raw.githubusercontent.com/devsecopsmaturitymodel/DevSecOps-MaturityModel-data/v5.1.0/generated/model.yaml
verify dsomm-model.yaml 319f86d788484f03ac70e39ad1dfb31c09b54a90c38c73abeb6dc945beb68e55
```

<!-- gate: output -->
```
sha256 ok: dsomm-model.yaml  319f86d788484f03ac70e39ad1dfb31c09b54a90c38c73abeb6dc945beb68e55
```

The file holds two YAML documents, the meta block and then the model. The lab
splits them with yq into `meta.json` and `model.json`, and flattens the model
into `levels.tsv`, one line per activity. Reading the file as one document
was one of the two failures before the first runner run, listed in the lab
header. The next commands read the model's version, its dimensions and the
count of activities per level.

```bash
jq -r '"model data \(.version), released \(.released)"' meta.json
jq -r 'keys | join(", ")' model.json
wc -l < levels.tsv
cut -f2 levels.tsv | sort | uniq -c
```

<!-- gate: output -->
```
model data 5.0.2, released 2026-09-17
Agentic AI, Build and Deployment, Culture and Organization, Implementation, Information Gathering, Test and Verification
251
     29 1
     75 2
     80 3
     43 4
     24 5
```

**Step 2a: every row looked up.** The scorecard is a text file with one row
per activity, in the form `activity|now|target|evidence file|string`. The lab
helper `score` looks each activity up in `levels.tsv`. For a row marked
`met`, it also opens the evidence file and looks for the string. It prints
one line per row and exits 0 only if every row passed. The lines below are
sorted by level.

```bash
score scorecard.txt | sort -t'|' -k1,1 -s
echo "exit=${PIPESTATUS[0]}"
```

<!-- gate: output -->
```
L1 | Build and Deployment/Build | Defined build process | met -> met | ok
L1 | Build and Deployment/Deployment | Defined deployment process | met -> met | ok
L1 | Build and Deployment/Deployment | Automated deployment process | met -> met | ok
L1 | Build and Deployment/Patch Management | A patch policy is defined | partial -> met | ok
L1 | Build and Deployment/Patch Management | Automated PRs for patches | partial -> met | ok
L1 | Culture and Organization/Design | Conduction of simple threat modeling on technical level | met -> met | ok
L1 | Test and Verification/Static depth for infrastructure | Test for stored secrets in code | met -> met | ok
L1 | Test and Verification/Consolidation | Simple false positive treatment | met -> met | ok
L1 | Test and Verification/Consolidation | Treatment of defects with high or critical severity | partial -> met | ok
L1 | Information Gathering/Logging | Centralized system logging | met -> met | ok
L1 | Information Gathering/Monitoring | Simple system metrics | met -> met | ok
L2 | Build and Deployment/Build | Pinning of artifacts | met -> met | ok
L2 | Build and Deployment/Build | SBOM of components | met -> met | ok
L2 | Implementation/Application Hardening | Containers are running as non-root | met -> met | ok
L2 | Test and Verification/Static depth for applications | Software Composition Analysis (server side) | met -> met | ok
L2 | Information Gathering/Logging | Logging of security events | met -> met | ok
L2 | Implementation/Infrastructure Hardening | Baseline Hardening of the environment | met -> met | ok
L2 | Test and Verification/Static depth for infrastructure | Test cluster deployment resources | met -> met | ok
L2 | Information Gathering/Monitoring | Visualized metrics | met -> met | ok
L2 | Information Gathering/Monitoring | Alerting | partial -> met | ok
L2 | Culture and Organization/Education and Guidance | Each team has a security champion | none -> met | ok
L2 | Information Gathering/Test KPI | Number of vulnerabilities/severity | none -> met | ok
L2 | Information Gathering/Test KPI | Patching mean time to resolution via PR | none -> met | ok
L2 | Test and Verification/Static depth for applications | Exploit likelihood estimation | none -> met | ok
L3 | Build and Deployment/Build | Signing of code | met -> met | ok
L3 | Build and Deployment/Deployment | Drift detection for deployed configuration | met -> met | ok
L3 | Implementation/Infrastructure Hardening | Infrastructure as Code | met -> met | ok
L3 | Implementation/Infrastructure Hardening | Usage of security by default for components | met -> met | ok
L3 | Test and Verification/Static depth for applications | Static analysis for important server side components | met -> met | ok
L3 | Implementation/Development and Source Control | Block pushes containing secrets | none -> met | ok
L3 | Information Gathering/Test KPI | SLA per criticality | none -> met | ok
L3 | Test and Verification/Consolidation | Usage of a vulnerability management system | partial -> met | ok
L3 | Culture and Organization/Design | Creation of threat modeling processes and standards | partial -> met | ok
L3 | Information Gathering/Test KPI | Fix rate per repo/product | none -> - | ok
L3 | Information Gathering/Test KPI | Generation of response statistics | none -> - | ok
exit=0
```

Read `ok` carefully. It means the activity name exists in the model. For a
`met` row it also means the evidence file held the string. For a `partial` or
`none` row nothing more was looked up, so `ok` says nothing about the
evidence of those rows.

The `tally` helper then counts the rows per level. A row is targeted when its
target is `met`. A row is a gap when it is targeted and not met now.

```bash
score scorecard.txt >/dev/null; tally
```

<!-- gate: output -->
```
level 1: 11 rows, 8 met now, 11 targeted, 3 gaps to close
level 2: 13 rows, 8 met now, 13 targeted, 5 gaps to close
level 3: 11 rows, 5 met now, 9 targeted, 4 gaps to close
```

The three tables below reproduce the 35 rows. A target of `-` means the
scorecard sets no target for that row. The last column is the evidence file
and the string the lab looks for. It is checked only for rows marked `met`.

**Level 1, 11 rows: 8 met now, 11 targeted, 3 gaps**

| Activity | Now | Target | Evidence file and string |
|---|---|---|---|
| Defined build process | met | met | `.github/workflows/bookstore-pipeline.yml`: `jobs:` |
| Defined deployment process | met | met | `full-guide/07-delivery/04-gitops-argocd.md`: `selfHeal` |
| Automated deployment process | met | met | `full-guide/07-delivery/04-gitops-argocd.md`: `automated:` |
| A patch policy is defined | partial | met | `full-guide/05-security/09-running-security-on-a-platform-team.md`: `Windows` (not checked) |
| Automated PRs for patches | partial | met | `full-guide/examples/bookstore/ci/dependabot.yml`: `package-ecosystem` (not checked) |
| Conduction of simple threat modeling on technical level | met | met | `full-guide/examples/bookstore/THREAT-MODEL.md`: `STRIDE` |
| Test for stored secrets in code | met | met | `.github/workflows/secret-scan.yml`: `gitleaks` |
| Simple false positive treatment | met | met | `.trivyignore.yaml`: `statement:` |
| Treatment of defects with high or critical severity | partial | met | `full-guide/05-security/09-running-security-on-a-platform-team.md`: `Triage` (not checked) |
| Centralized system logging | met | met | `full-guide/06-production-readiness/02-logging.md`: `Loki` |
| Simple system metrics | met | met | `full-guide/06-production-readiness/01-observability-metrics.md`: `kube-state-metrics` |

**Level 2, 13 rows: 8 met now, 13 targeted, 5 gaps**

| Activity | Now | Target | Evidence file and string |
|---|---|---|---|
| Pinning of artifacts | met | met | `docs/security-first-authoring.md`: `pinned by digest` |
| SBOM of components | met | met | `.github/workflows/bookstore-pipeline.yml`: `sbom` |
| Containers are running as non-root | met | met | `full-guide/examples/bookstore/kustomize/base/20-postgres-statefulset.yaml`: `runAsNonRoot: true` |
| Software Composition Analysis (server side) | met | met | `.github/workflows/bookstore-pipeline.yml`: `grype` |
| Logging of security events | met | met | `full-guide/05-security/08-audit-detection-and-incident-response.md`: `audit` |
| Baseline Hardening of the environment | met | met | `full-guide/05-security/06-control-plane-and-node-hardening.md`: `kube-bench` |
| Test cluster deployment resources | met | met | `full-guide/examples/bookstore/ci/kube-linter.yaml`: `checks` |
| Visualized metrics | met | met | `full-guide/06-production-readiness/01-observability-metrics.md`: `Grafana` |
| Alerting | partial | met | `full-guide/06-production-readiness/01-observability-metrics.md`: `PrometheusRule` (not checked) |
| Each team has a security champion | none | met | none yet |
| Number of vulnerabilities/severity | none | met | none yet |
| Patching mean time to resolution via PR | none | met | none yet |
| Exploit likelihood estimation | none | met | none yet |

**Level 3, 11 rows: 5 met now, 9 targeted, 4 gaps**

| Activity | Now | Target | Evidence file and string |
|---|---|---|---|
| Signing of code | met | met | `.github/workflows/bookstore-release.yml`: `cosign` |
| Drift detection for deployed configuration | met | met | `full-guide/07-delivery/04-gitops-argocd.md`: `selfHeal` |
| Infrastructure as Code | met | met | `full-guide/14-eks-in-production-a-to-z/01-terraform-state-in-production.md`: `terraform` |
| Usage of security by default for components | met | met | `docs/security-first-authoring.md`: `restricted` |
| Static analysis for important server side components | met | met | `.github/workflows/bookstore-pipeline.yml`: `semgrep` |
| Block pushes containing secrets | none | met | none yet |
| SLA per criticality | none | met | none yet |
| Usage of a vulnerability management system | partial | met | `full-guide/05-security/09-running-security-on-a-platform-team.md`: `Dependency-Track` (not checked) |
| Creation of threat modeling processes and standards | partial | met | `full-guide/05-security/09-running-security-on-a-platform-team.md`: `Threat modelling as a habit` (not checked) |
| Fix rate per repo/product | none | - | none yet |
| Generation of response statistics | none | - | none yet |

A met row proves that the evidence exists, and nothing more. Several strings
are short, such as `jobs:` or `terraform`, so they show that a file talks
about the subject. They do not show that the control runs, is enforced or
still works. Read the scorecard as a record of what is in place, not as a
measure of how well it works.

**Step 2b: two broken rows (deliberate failure).** The lab runs the same
check on a file of two broken rows. The first names an activity that is not
in the DSOMM file. The second is a `met` row whose evidence file does not
exist. The check must refuse both.

```bash
score scorecard-broken.txt; echo "exit=$?"
```

<!-- gate: output -->
```
NOT A DSOMM ACTIVITY: Defined build proces
L3 | Build and Deployment/Build | Signing of code | met -> met | EVIDENCE MISSING: .github/workflows/bookstore-release.yml
exit=1
```

The exit code is 1, so a CI job that runs this check fails. A scorecard with
a misspelt activity, or a met row with no evidence behind it, does not pass.

**Partial rows.** Six rows are scored partial. The scoring is this guide's
own judgement.

- Automated PRs for patches (level 1). The repository carries a Dependabot
  configuration at `examples/bookstore/ci/dependabot.yml`, and
  [07.03](../07-delivery/03-cicd-pipeline.md) says Dependabot is not run in
  the guide.
- A patch policy is defined (level 1) and Treatment of defects with high or
  critical severity (level 1). The evidence is the windows and the triage
  sections of
  [05.09](../05-security/09-running-security-on-a-platform-team.md). They
  teach a decision per finding and a window per class of service, but 05.09
  sets no table of day counts, because a window depends on how exposed the
  service is. The guide has the method, not a policy for your platform.
  [18.04](04-vulnerability-management-at-scale.md) plans windows enforced in a pipeline.
- Alerting (level 2). The lab runs Prometheus rules and reads their states,
  but Alertmanager is off, so no alert is routed to a person. Alertmanager
  handles grouping, silencing and routing to receivers.
- Usage of a vulnerability management system (level 3). The evidence cites
  Dependency-Track, which 05.09 describes and does not run.
- Creation of threat modeling processes and standards (level 3). 05.09 makes
  threat modelling a habit. The method is in [18.01](01-threat-modelling-as-a-method.md).

**None rows.** Eight rows have no evidence in this guide yet. Where a later
chapter plans the work, it is named in the plain-text plan of Part 18:

- Each team has a security champion: [18.02](02-devsecops-lifecycle-and-operating-model.md).
- Exploit likelihood estimation and SLA per criticality:
  [18.04](04-vulnerability-management-at-scale.md), which ranks findings and
  enforces windows.
- Block pushes containing secrets:
  [18.10](10-secrets-practice-and-leak-response.md), which covers push
  protection.
- Number of vulnerabilities/severity and Patching mean time to resolution via
  PR: this chapter computes time to fix by severity, but from a made-up
  ledger, so these rows stay none until the numbers come from a real findings
  system.
- Fix rate per repo/product and Generation of response statistics: the
  scorecard sets no target for them in the next year.

The lab's time to fix, MTTD and MTTR figures show that the rules work. They
do not turn a none row into a met row.

## Drivers

A security programme usually has three kinds of push behind it: a published
framework that names the practices, rules that ask for evidence that they
run, and metrics that show whether they hold. This section names the
framework and the rules, then maps the framework onto the pipeline this guide
builds. The metrics come in the next section.

These are drivers for the programme. They are not legal advice. Read the
texts themselves, and ask counsel, before you rely on a date or a duty
written here.

### SSDF practices mapped to the pipeline

The Secure Software Development Framework (SSDF) is NIST Special
Publication 800-218. Version 1.1 is the final version, published in
February 2022. It groups its practices into four groups:

- **PO, Prepare the Organization.** Requirements, roles, toolchains, checks
  and secure environments.
- **PS, Protect the Software.** Code storage, release integrity and archive.
- **PW, Produce Well-Secured Software.** Design, reuse, code, build, review,
  testing and default settings.
- **RV, Respond to Vulnerabilities.** Finding them, fixing them and learning
  from them.

Version 1.1 has 19 active practices: PO.1 to PO.5, PS.1 to PS.3, PW.1, PW.2,
PW.4 to PW.9 and RV.1 to RV.3. PW.3 has moved into PO.1.3. The practice names
below are copied from the published [PDF][sp800-218-pdf], and the framework
page is [SP 800-218][sp800-218]. Cite version 1.1 by its number and its date,
February 2022, and call anything from the revision described below a draft
until NIST marks it final.

The table maps each practice to the control in this guide that covers it,
and the chapter where that control is taught. Where the guide does not cover
a practice, the row says so. "Partial" means the guide covers part of the
practice. "Gap" means it covers none. A chapter named in plain text is
planned and not yet written.

| Practice | NIST name | Bookstore control | Chapter |
|---|---|---|---|
| PO.1 | Define Security Requirements for Software Development | The baseline every workload carries, field by field | [01.01](../01-core-workloads/01-pods.md#baseline), [05.02](../05-security/02-pod-security.md) |
| PO.2 | Implement Roles and Responsibilities | Partial. Roles exist for an owner per service, a security champion, a platform approver and a full or light review tier. The guide has no role-based training plan, no upper-management commitment and no periodic review of the roles | [05.09](../05-security/09-running-security-on-a-platform-team.md#who-approves-an-exception), [18.02](02-devsecops-lifecycle-and-operating-model.md#security-champions), [18.02](02-devsecops-lifecycle-and-operating-model.md#a-risk-tiering-rule-full-review-or-light-review) |
| PO.3 | Implement Supporting Toolchains | TruffleHog, Gitleaks, Semgrep, gosec, CodeQL, Trivy, Syft, Grype and ZAP, run in CI | [07.03](../07-delivery/03-cicd-pipeline.md) |
| PO.4 | Define and Use Criteria for Software Security Checks | The ten pipeline stages, each with a pass or fail rule for the build. Windows for findings | [07.03](../07-delivery/03-cicd-pipeline.md), [05.09](../05-security/09-running-security-on-a-platform-team.md) |
| PO.5 | Implement and Maintain Secure Environments for Software Development | A local cluster whose default Pod Security level is `restricted` | [00.07](../00-foundations/07-local-cluster-setup.md) |
| PS.1 | Protect All Forms of Code from Unauthorized Access and Tampering | The repository's CODEOWNERS file names a reviewer for each path (a file this guide ships and does not teach). Gitleaks and TruffleHog scan for secrets in the `secrets` stage | [07.03](../07-delivery/03-cicd-pipeline.md) |
| PS.2 | Provide a Mechanism for Verifying Software Release Integrity | Images signed with Cosign against the digest, and verified | [05.03](../05-security/03-supply-chain.md) |
| PS.3 | Archive and Protect Each Software Release | A CycloneDX SBOM from Syft, attested to the image digest with Cosign | [05.03](../05-security/03-supply-chain.md) |
| PW.1 | Design Software to Meet Security Requirements and Mitigate Security Risks | A threat model per system, reread when the system changes. The Bookstore example model | [05.09](../05-security/09-running-security-on-a-platform-team.md), [THREAT-MODEL.md](../examples/bookstore/THREAT-MODEL.md), [18.01](01-threat-modelling-as-a-method.md) |
| PW.2 | Review the Software Design to Verify Compliance with Security Requirements and Risk Information | Partial. A review checklist for new services, with one reference workload that passes it | [05.09](../05-security/09-running-security-on-a-platform-team.md) |
| PW.4 | Reuse Existing, Well-Secured Software When Feasible Instead of Duplicating Functionality | Images pinned by digest, and a dependency scan in the `sca` stage. Update automation is in 18.05 | [01.01](../01-core-workloads/01-pods.md#baseline-image-digest), [07.03](../07-delivery/03-cicd-pipeline.md), [18.05](05-dependency-attacks-and-update-automation.md) |
| PW.5 | Create Source Code by Adhering to Secure Coding Practices | Semgrep and gosec in the `sast` stage. A gate that blocks only new findings is in 18.06 | [07.03](../07-delivery/03-cicd-pipeline.md), [18.06](06-application-security-for-platform-engineers.md) |
| PW.6 | Configure the Compilation, Interpreter, and Build Processes to Improve Executable Security | Gap. No compiler or build flag is set in Parts 05 or 07.03 | None |
| PW.7 | Review and/or Analyze Human-Readable Code to Identify Vulnerabilities and Verify Compliance with Security Requirements | Tool analysis with Semgrep, gosec and CodeQL in the `sast` stage. No stage checks that a person reviewed the code | [07.03](../07-delivery/03-cicd-pipeline.md) |
| PW.8 | Test Executable Code to Identify Vulnerabilities and Verify Compliance with Security Requirements | ZAP baseline against the running service, on a throwaway cluster, in the `dast` stage | [07.03](../07-delivery/03-cicd-pipeline.md) |
| PW.9 | Configure Software to Have Secure Settings by Default | The `restricted` Pod Security label on each namespace, and the baseline's secure defaults | [01.01](../01-core-workloads/01-pods.md#baseline-namespace), [05.02](../05-security/02-pod-security.md) |
| RV.1 | Identify and Confirm Vulnerabilities on an Ongoing Basis | Trivy and Grype scan the image and its SBOM in the pipeline | [05.03](../05-security/03-supply-chain.md), [07.03](../07-delivery/03-cicd-pipeline.md) |
| RV.2 | Assess, Prioritize, and Remediate Vulnerabilities | A triage decision per finding, windows per class of service, and VEX where it applies. Pipeline-enforced windows are planned in 18.04 | [05.09](../05-security/09-running-security-on-a-platform-team.md), [18.04](04-vulnerability-management-at-scale.md) |
| RV.3 | Analyze Vulnerabilities to Identify Their Root Causes | Partial. A postmortem records the contributing causes of a security incident and ends in action items: a control change, a registry entry or a test. Nothing analyses root causes over time, and no step reviews the software for similar flaws after a scanner finding | [18.02](02-devsecops-lifecycle-and-operating-model.md#a-blameless-security-postmortem) |

Four rows are not fully covered: PO.2, PW.2 and RV.3 are partial, and PW.6
is a gap. The others have a control that a reader can run. The open rows are
listed here so that nobody reads them as covered.

A tool can support more than one practice. Trivy, for example, appears under
RV.1 for images and SBOMs, and in the `sca` stage under PW.4 for dependencies.
The table lists each control under the practice it answers, not under every
tool it touches.

#### The four open rows

- **PO.2, roles.** Partial. The review checklist asks for an owner per
  service. [18.02](02-devsecops-lifecycle-and-operating-model.md#security-champions)
  sets the security champion, who completes the checklist for the team, and
  [05.09](../05-security/09-running-security-on-a-platform-team.md#who-approves-an-exception)
  sets the platform approver, the only role that can grant an exception. The
  [review tiers](02-devsecops-lifecycle-and-operating-model.md#a-risk-tiering-rule-full-review-or-light-review)
  say which changes the platform team reads. What is missing is role-based
  training for each role (PO.2.2), upper management commitment (PO.2.3) and a
  periodic review of the roles themselves (PO.2.1). The guide cites a
  training programme for champions as useful and does not teach one.
- **PW.2, design review.** Partial. The checklist asks for a threat model
  entry, the baseline, a registry entry for each exception and an owner before
  a namespace is granted. It does not describe a review of the design itself.
  The threat-modelling method is in [18.01](01-threat-modelling-as-a-method.md).
- **PW.6, build configuration.** Gap. No compiler or build setting is covered
  in Part 05 or 07.03, and no chapter in the Part 18 plan names one.
- **RV.3, root causes.** Partial. The security postmortem in
  [18.02](02-devsecops-lifecycle-and-operating-model.md#a-blameless-security-postmortem)
  has a "Contributing causes" field that names the control and its
  configuration, and its action items become a control change, a registry
  entry or a test. That covers recording a cause and changing the process
  (RV.3.1 and RV.3.4) for an incident. The lab entry is a drill, not a real
  incident. The guide has no step that analyses causes over time (RV.3.2),
  and none that reviews the software for similar flaws (RV.3.3). A finding
  from a scanner, once fixed, still has no root-cause step.

#### How to check a row

Each row names a stage or a section you can open. The check is a read. Find
the stage in the pipeline chapter, or the section in the named chapter, and
confirm that the control is there. If it is not, the row is wrong and should
change before it is cited. A mapping like this goes stale when a scanner, a
stage or a control is renamed, so reread it in the same review that rereads
the threat models.

A row shows where a control exists. It does not show that the control works.
The proof sits in the chapters the row links to, which run the control and
record what it caught. A row with a link and no recorded run is a claim to
check, not evidence to cite.

#### Draft version 1.2

A revision, SP 800-218 Rev. 1, is in progress as SSDF version 1.2. Its
initial public draft was published on 2025-12-17, and comments closed on
2026-01-30. No final version was published as of 2026-12-11. The CSRC SSDF
[project page][ssdf-project] was updated on 2026-10-06 and still names
version 1.1. The draft is the [initial public draft][ssdf-r1-ipd].

NIST's slides say the draft adds two practices: PO.6, Continuous Process
Improvement, and PW.10, Robust and Reliable Updates. The slides were found
through search and not read in full, so check the [NIST slides,
2026][ssdf-slides] before you cite them.

Neither new practice has a row in the table yet. A row needs a control in
this guide that answers the practice, and this chapter does not claim one.
When the revision is final, check the names against the final text, add the
rows and update any row whose number has moved.

### Why now

The table below lists the dates and rules that push teams toward this work.
Each row says what the source asks. The OMB memo was not read in full, and its
row says so.

| Driver | Date | What it asks |
|---|---|---|
| [US Executive Order 14028][eo14028], section 4, Enhancing Software Supply Chain Security | Signed 2021-05-12 | NIST guidance on software supply chain security practices, including secure development environments (section 4(e)) |
| [Executive Order 14306][eo14306] | Dated 2025-06-06 | Amends EO 13694 and EO 14144. Directs NIST to publish an SSDF update by 2025-12-01, and a final one within 120 days. It does not name EO 14028 |
| OMB M-26-05 | Reported 2026-01-23 | Reported as rescinding M-22-18 and M-23-16. A [law-firm summary][mayer-brown] reports the rescission and the date. The [CISA form page][cisa-form] names M-26-05 and says agencies may choose to use the resources created under M-22-18. The memo itself was not read |
| [EU Cyber Resilience Act][cra-reporting], Regulation (EU) 2024/2847 | In force 2024-12-10. Reporting from 2026-09-11. Main obligations from 2027-12-11 | Manufacturers report actively exploited vulnerabilities from 2026-09-11. The main obligations apply from 2027-12-11. See the [Commission news item][cra-commission] and the [Irish NCSC page][cra-ncsc] |
| [NIS2 Directive][nis2], (EU) 2022/2555 | In force January 2023. Transposition by 2024-10-17 | Medium and large entities in covered sectors take risk-management measures and notify significant incidents. Top management is accountable. The notification time limits are not stated here, so check the directive text |

Only the CRA main obligations, from 2027-12-11, are still ahead on
2026-12-11. The executive orders, the OMB memo, the CRA's entry into force,
the NIS2 transposition deadline of 2024-10-17 and CRA reporting from
2026-09-11 are all past. The EUR-Lex text
of the Regulation could not be fetched for this chapter, so the CRA dates come
from the Commission and Irish NCSC pages. Plan against the dates in the
sources, not against a summary of them.

A table of rules is not a compliance plan. Each rule has its own scope, and
this guide does not decide which of them reaches your organisation. The
controls in this chapter produce records of what went into a release, who
checked it and what was decided, and those records are useful whichever rule
applies.

#### A word on DORA

DORA in this chapter means DevOps Research and Assessment, which defines the
delivery metrics in the next section. It does not mean the EU Digital
Operational Resilience Act. That is Regulation (EU) 2022/2554, which applies
to financial-sector entities from 2025-01-17. For that law, see [ESMA on
DORA][esma-dora].

## Security metrics

A security metric earns its place in two ways. A machine computes it from
records the platform already keeps, and a person knows what to do when it
moves. This section sets out six measures for the lab's registry and admission
results. Each one has a recording rule in Prometheus, an alert where a
threshold asks for action, and a DSOMM Test KPI activity it supports where one
fits.

None of the numbers here is a target. The lab computes the measures from
made-up ledgers, so the results in the hands-on section show that the rules
work. They do not show how any real cluster performs.

Together the measures ask whether findings are fixed in time, whether
namespaces carry the level they declare, whether exceptions are still
justified, whether policy violations are rising, whether controls block the
wrong things, and how quickly incidents are noticed and closed.

### The six measures

The rule names below are the ones in the PrometheusRule of the hands-on
section, step 4.

| Measure | Recording rule | Alert | DSOMM Test KPI |
|---|---|---|---|
| 1. Time to fix, by severity | `security:time_to_fix_days:p50`, `security:time_to_fix_days:max` | none | Patching mean time to resolution via PR (level 2); SLA per criticality (level 3) |
| 2. Share of pods in restricted namespaces | `security:workloads_restricted:ratio`, `security:workloads_restricted_all:ratio` | `WorkloadsBelowRestricted` | none directly |
| 3. Open versus expired exceptions | `security:exceptions_open:count`, `security:exceptions_expired:count`, `security:exceptions_days_to_expiry:min` | `SecurityExceptionExpired`, `SecurityExceptionExpiresSoon` | none directly |
| 4. Policy-violation trend | `security:policy_violations:count` | `PolicyViolationsRising` | none directly |
| 5. False-block rate | `security:false_block:ratio` | none | none directly |
| 6. Security MTTD and MTTR | `security:mttd_hours:avg`, `security:mttr_hours:avg` | none | none directly for MTTD; MTTR is nearest to Patching mean time to resolution via production (level 4) |

The DSOMM activity names come from the [pinned model data][dsomm-model] of the
project's v5.1.0 tag. The model has five implementation levels. The scorecard
in this chapter scores levels 1 to 3, so the level 4 entry is listed for
reference only. Which activity a measure supports is this guide's judgement.

Each measure has a definition, a data source and an owner. The owner is the
role that acts when the measure moves, not a named person.

1. **Time to fix, by severity.** The number of days from a finding's opened
   date to its fixed date, read from a findings ledger. The rules keep the
   median (`p50`) and the maximum (`max`), with one series for each severity.
   Owner: the platform team, which keeps the ledger.

2. **Share of pods in restricted namespaces.** The numerator is the pods in
   namespaces whose Pod Security enforce label is `restricted`. The
   denominator is all pods outside the four exempt namespaces. Both come from
   `kube_pod_info` and `kube_namespace_labels`, and each is aggregated before
   the division. The rule without the `_all` suffix is the one described
   here. The `_all` rule counts every namespace in both the numerator and the
   denominator. `WorkloadsBelowRestricted` fires when the first ratio falls
   below 1. Owner: the team that owns each namespace's label.

3. **Open versus expired exceptions.** Counts from the exceptions registry.
   `security:exceptions_open:count` counts entries still within their expiry.
   `security:exceptions_expired:count` counts entries past it.
   `security:exceptions_days_to_expiry:min` is the smallest number of days
   left on any entry. The registry files are turned into samples and pushed
   to a Pushgateway, which Prometheus scrapes. `SecurityExceptionExpired`
   fires when an entry is past its expiry, and `SecurityExceptionExpiresSoon`
   fires for an entry due within 30 days. Owner: the reviewer who granted the
   entry.

4. **Policy-violation trend.** The count of `fail` results in the summaries of
   the PolicyReport objects that Kyverno writes, read through kube-state-metrics
   custom resource state. A report holds only the present, so the trend is
   the history Prometheus keeps of this count. `PolicyViolationsRising` fires
   when the count is higher than it was ten minutes ago, for a minute.
   Owner: the platform team.

5. **False-block rate.** The share of admission blocks that were false
   positives, from a ledger of blocks by outcome. It is recorded as
   `security:false_block:ratio`. The lab sets no alert on it, because a person
   has to read the reviews behind the number before anything changes. Owner:
   the platform team.

6. **Security MTTD and MTTR.** The mean time to detect and the mean time to
   resolve, in hours, from an incident ledger. The definitions are in the next
   subsection. Owner: the platform team.

Four design choices shape the numbers. Read them before comparing one run
with another.

- **The denominator leaves out four namespaces.** `kube-system`,
  `kube-public`, `kube-node-lease` and `local-path-storage` are exempt from
  the cluster's restricted default. The lab cluster sets that up in
  `examples/security-lab/kind/cluster-restricted-default.yaml`, built in
  [00.07](../00-foundations/07-local-cluster-setup.md). Their pods belong to
  the platform, not to the workloads the guide labels, so the first ratio
  leaves them out. The `_all` series keeps the full count, so nothing is
  hidden.

- **The label is declared state.** The restricted share reads what a namespace
  says about itself. The cluster default still enforces `restricted` for a
  namespace nobody labelled. So a low share points at a label gap, and the
  default is the backstop, not the record. An exception is still a label with
  a registry entry, and the measure reads it that way.

- **A PolicyReport is current state, not history.** Kyverno's documentation
  says that reports represent the current state of resources in the cluster,
  "not a historical audit log" ([policy reports][kyverno-reports]). A report
  shows what fails now. The trend exists only if something records the counts
  over time, so it lives in Prometheus.

- **Recording rule names follow a convention.** The Prometheus guidance names
  rules as `level:metric:operations` ([recording rules][prules]). That is why
  `security` is the level, the measure is the metric, and `ratio`, `count`,
  `p50` or `avg` is the operation. The guidance also says to aggregate the
  numerator and the denominator separately before dividing, which the
  restricted share does.

Every measure can be gamed, and a number that looks better can hide a worse
state. Two cases matter most here.

- **A count falls because scanning stopped.** If the policy engine stops
  reporting, `security:policy_violations:count` falls to zero, and the trend
  looks healthy. The rule even ends in `or vector(0)`, so an empty result
  reads as 0. Pair every count with a coverage figure, such as the number of
  namespaces the engine reported on in the same window. A count with no
  coverage beside it proves nothing.

- **A false-block rate falls because denials were removed.** If a rule is
  deleted, or its scope is narrowed, the number of denials falls, and the
  false-block ratio can fall with it even though no review got better. Report
  the number of blocks next to the ratio. A ratio that falls while its
  denominator collapses is a warning, not a result.

The same logic applies to time to fix. A median can fall because hard findings
are closed as accepted risk, which the exceptions measure should show. Read
the measures together.

### MTTD and MTTR next to the DORA metrics

Security MTTD and MTTR look like measures the DORA metrics already cover, so
they need a note here. DORA defines five software delivery metrics: change
lead time, deployment frequency, failed deployment recovery time, change fail
rate and deployment rework rate. The first three are throughput measures and
the last two are instability measures. The definitions are in the [DORA
metrics guide][dora].

The lab computes the two security measures from the times in an incident
ledger, and only those.

- MTTD is detection minus start: the time from when the problem began to when
  the team detected it.
- MTTR is resolution minus detection: the time from detection to resolution.

Both are then averaged. The recording rules are `security:mttd_hours:avg` and
`security:mttr_hours:avg`. MTTR here starts at detection, not at the start of
the problem, which is what the dashboard panel says. Because MTTD starts at
the start of the problem, a slow detection makes MTTD large even when the
response is quick.

Failed deployment recovery time is the nearest neighbour of MTTR. Both measure
how long it takes to get back to a working state, so they are easy to mix up.
They differ in what they measure. Failed deployment recovery time is a
delivery measure. It belongs to a release that failed. MTTR here is a security
measure. It belongs to an incident that someone detected. A release can be
rolled back in minutes while the incident behind it stays open for days, and
the two numbers would then disagree for good reasons.

Keep the two apart in reports. Do not add the security measures to the DORA
list, and do not average them with delivery figures. A single figure that
combines both hides which part of the platform is slow.

The incident ledger that feeds MTTD and MTTR is the same kind of record as the
findings ledger. Each row has a start, a detection and a resolution. Without
all three the intervals cannot be computed, so the ledger must refuse a row
that lacks one. Incident handling is in
[05.08](../05-security/08-audit-detection-and-incident-response.md).

### Expected loss, FAIR style

The six measures count what the platform does. Risk analysis asks a different
question, which is how much loss a given weakness could cause and how often.
Open FAIR is a standard for answering that question. It comes from the Open
Group, and it is a pair of documents: O-RT, the Risk Taxonomy, and O-RA, the
Risk Analysis. The Open Group's 2020 update notes name O-RT version 3.0 and
O-RA version 2.0 ([the Open Group blog][open-fair]). Later revisions were not
checked for this chapter. The [FAIR Institute][fair-institute] describes FAIR
as a standard taxonomy and ontology for information and operational risk.

In FAIR, risk is derived from two inputs. The first is loss event frequency,
how often a loss event happens. The second is loss magnitude, how much loss
the events cause. The primary loss is the direct consequence of a loss event.
Secondary loss follows from the reactions of other parties, and the update
notes give it its own event frequency and magnitude. Earlier versions of the
taxonomy counted primary and secondary loss together as the parts of loss
magnitude.

Expected loss, in the sense used here, is the loss a platform should plan for
from one scenario. It is built from an estimate of how often the scenario
occurs and an estimate of what it costs when it does. Each input should be a
range, with a low value and a high value, and the range should be kept. A
single point estimate hides how little the team knows, and it invites false
precision in the final figure.

The chapter gives no dollar figures and no ranges for a real system, and the
lab runs no FAIR calculation at all. What the lab does is produce evidence
that such an estimate could draw on. The link between the two is a judgement,
not a computation:

- MTTR bounds how long an incident stays open, which bears on loss magnitude.
- The exception and restricted-share measures show how often a control is
  absent, which bears on loss event frequency.

Treat the six measures as evidence for the ranges, not as the ranges
themselves. An estimate that cites a measure should say which one, what its
value was on the date it was taken, and what the range would look like if the
measure moved.

## Hands-on: the scorecard check and a metrics stack

**Run it with its script.** The blocks below show what
[labs/18-03.sh](../examples/security-lab/labs/18-03.sh) runs, so do not paste
them as they stand.
From the root of the repository:
`bash full-guide/examples/security-lab/labs/18-03.sh`.
Part 2 needs a `kind-` context on a fresh cluster.

This lab checks the chapter's records on your own machine, then builds a
small metrics stack on a kind cluster. The script is
`examples/security-lab/labs/18-03.sh`. Its transcript, which every output
block below is copied from, is `examples/security-lab/evidence/18-03.txt`.

Part 1 needs no cluster. It downloads three pinned tools, reads the
exceptions registry as data, and checks the rules with promtool. Part 2
needs a kind cluster you own. The script refuses to run Part 2 unless the
current kubectl context starts with `kind-`. It also refuses if the cluster
already has Kyverno or Prometheus Operator CRDs, webhook configurations or
ClusterRoles, because the lab deletes both charts' CRDs when it ends. Use a
fresh kind cluster. The recorded run passed this check on a fresh cluster. The
refusal itself was not triggered. Nothing in the lab reaches a
cloud account. The script pins Linux amd64 and macOS arm64 builds of the
three tools and stops on any other platform.

The findings, incidents and blocks ledgers in the lab's later steps are made
up. Their numbers show how the arithmetic works. They are not measurements
of any team.

### Lab header

- **Tier A, kind.** A Kubernetes v1.37.0 node in kind v0.33.0. Run it only
  against a cluster you own.
- **Tools.** kubectl v1.37.2, Helm v3.22.1, yq v4.54.3, and promtool from
  Prometheus 3.16.0.
- **Charts.** kube-prometheus-stack 92.16.1, with Prometheus Operator
  v0.94.2 and kube-state-metrics 2.20.0. Kyverno chart 3.9.2, with the
  Kyverno app v1.19.2.
- **Pushgateway.** v1.11.4, pinned by digest:
  `sha256:91a56b89b97dd8a5e1e4fa8b5bbbd86dd57a87a2a3cee3a3ce3368b40ef158ef`.
- **Run.** Recorded on 2026-12-12 on a 4-core laptop with 7 GiB of memory,
  not on a CI runner. All 26 checks passed, and the lab took about 17
  minutes, from the start of the harness to the end of the script,
  274 seconds of it for the kube-prometheus-stack install. On a
  busier laptop an earlier attempt took 809 seconds for that install and the
  Kyverno install also timed out, so two checks failed and the 50-minute
  limit stopped the run. That attempt is not the recording.
- **Cleanup.** The script creates four namespaces, `p18-03-kyverno`,
  `p18-03-monitoring`, `p18-03-catalog` and `p18-03-orders`, all labelled
  `restricted`, and one ClusterPolicy. It removes them, and the two charts'
  CRDs, webhook configurations and ClusterRoles, at the end and from its exit
  trap if it stops early.
- **What did not work the first time.** Two things failed before the first
  run on a CI runner, which was the earlier recording of this lab. The first
  promtool test failed because the expected series labels must name the
  metric, as in `security:exceptions_expired:count{registry="namespace"}`.
  Reading the DSOMM model file as one YAML document also failed, because the
  file holds two: a meta block, then the model. Run 1 on the runner passed
  every check. Run 2 failed one of the lab's own checks: it expected four rule
  groups after a fifth had been added, and it waited five minutes before it
  reported the failure. Run 3 fixed that and passed. The recording here was
  made later, on the laptop, so the numbers in this chapter are from that run.
- **Made-up inputs.** The findings, incidents and blocks ledgers are
  fixtures. No real finding or incident is in them.

### Part 1: tools, registry and rules, no cluster

**Step 1: three pinned downloads.** The lab downloads Helm, yq and the
Prometheus tarball. Each file's SHA-256 is compared with a value the project
publishes, and the lab also compares that published value with its own pin.
Helm's value comes from the `.sha256sum` file beside its archive. yq's comes
from the release's `checksums` file, where the SHA-256 is one of many hashes
on each line and `checksums_hashes_order` says which. promtool's comes from
the Prometheus `sha256sums.txt`. promtool is the binary inside that tarball.
`verify FILE SHA` is the helper that prints `sha256 ok` or a mismatch.

- Helm: the [`.sha256sum` file][helm-sum]
- yq: the release's [`checksums` file][yq-sum]
- Prometheus: the release's [`sha256sums.txt`][prom-sum]

```bash
curl -fsSL -o helm.tgz https://get.helm.sh/helm-v3.22.1-linux-amd64.tar.gz
echo "published: 896cf63684a42a723d61c980369d6e588330927deb13676ca0d85006dd6da0ea"
echo "pinned:    896cf63684a42a723d61c980369d6e588330927deb13676ca0d85006dd6da0ea"
verify helm.tgz 896cf63684a42a723d61c980369d6e588330927deb13676ca0d85006dd6da0ea
```

<!-- gate: output -->
```
published: 896cf63684a42a723d61c980369d6e588330927deb13676ca0d85006dd6da0ea
pinned:    896cf63684a42a723d61c980369d6e588330927deb13676ca0d85006dd6da0ea
sha256 ok: helm.tgz  896cf63684a42a723d61c980369d6e588330927deb13676ca0d85006dd6da0ea
```

```bash
curl -fsSL -o yq https://github.com/mikefarah/yq/releases/download/v4.54.3/yq_linux_amd64
echo "published: 129534601871538efe0ba4c5e62a34fb1d5f469bcb975c4fddeb467d82974973"
echo "pinned:    129534601871538efe0ba4c5e62a34fb1d5f469bcb975c4fddeb467d82974973"
verify yq 129534601871538efe0ba4c5e62a34fb1d5f469bcb975c4fddeb467d82974973
```

<!-- gate: output -->
```
published: 129534601871538efe0ba4c5e62a34fb1d5f469bcb975c4fddeb467d82974973
pinned:    129534601871538efe0ba4c5e62a34fb1d5f469bcb975c4fddeb467d82974973
sha256 ok: yq  129534601871538efe0ba4c5e62a34fb1d5f469bcb975c4fddeb467d82974973
```

```bash
curl -fsSL -o prometheus.tgz https://github.com/prometheus/prometheus/releases/download/v3.16.0/prometheus-3.16.0.linux-amd64.tar.gz
echo "published: 68727009472a2c02e1ff7f062fd5b3e637285bffc8fc2d340c76fb449d6e0f34"
echo "pinned:    68727009472a2c02e1ff7f062fd5b3e637285bffc8fc2d340c76fb449d6e0f34"
verify prometheus.tgz 68727009472a2c02e1ff7f062fd5b3e637285bffc8fc2d340c76fb449d6e0f34
```

<!-- gate: output -->
```
published: 68727009472a2c02e1ff7f062fd5b3e637285bffc8fc2d340c76fb449d6e0f34
pinned:    68727009472a2c02e1ff7f062fd5b3e637285bffc8fc2d340c76fb449d6e0f34
sha256 ok: prometheus.tgz  68727009472a2c02e1ff7f062fd5b3e637285bffc8fc2d340c76fb449d6e0f34
```

Check the versions of the three tools:

```bash
helm version --short
yq --version
promtool --version | head -1
```

<!-- gate: output -->
```
v3.22.1+gd6c1a0e
yq (https://github.com/mikefarah/yq/) version v4.54.3
promtool, version 3.16.0 (branch: HEAD, revision: e2e28adeee2c5883d000fc82aca6008cfbf7e96d)
```

**Step 1b: a tampered copy (deliberate failure).** The lab copies the Helm
archive and appends one byte. The check must refuse the copy. This step
shows a failure on purpose, so a passing check would be the bug.

```bash
cp helm.tgz helm-tampered.tgz && printf 'x' >> helm-tampered.tgz
verify helm-tampered.tgz 896cf63684a42a723d61c980369d6e588330927deb13676ca0d85006dd6da0ea; echo "exit=$?"
```

<!-- gate: output -->
```
sha256 MISMATCH: helm-tampered.tgz  expected 896cf63684a42a723d61c980369d6e588330927deb13676ca0d85006dd6da0ea  got 4e3f096c0e6f34bc966bc2a106ef3e04d378500526d8faec03c950906d347d89  (refusing to use it)
exit=1
```

The exit code is 1, and the copy is never used.

Step 2, the scorecard, is in the maturity models section above.

**Step 3: the exceptions registry as data.** The guide keeps two registries
of exceptions. The namespace registry,
`security/namespace-exceptions.yaml`, records each namespace that is allowed
below `restricted`. The scanner registry, `.trivyignore.yaml`, records each
finding the scanner is told to ignore. Both carry an expiry date. The lab
counts the entries with yq. In the scanner registry it counts the
misconfiguration entries only; the vulnerability entries came after the
recorded run.

```bash
cd "$REPO"
yq '.exceptions | length' security/namespace-exceptions.yaml
yq '.exceptions[].level' security/namespace-exceptions.yaml | sort | uniq -c
yq '.misconfigurations | length' .trivyignore.yaml
yq '[.misconfigurations[].id] | unique | length' .trivyignore.yaml
cd "$work"
```

<!-- gate: output -->
```
40
     13 baseline
     27 privileged
24
15
```

The namespace registry holds 40 entries: 13 at `baseline` and 27 at
`privileged`. The scanner registry holds 24 entries over 15 distinct check
IDs. That makes 64 entries in all. The soonest expiry is 2027-04-30.

**Step 3b: one sample per entry.** The lab turns each entry into one
Prometheus sample. The value is the expiry date as Unix time, and every
sample carries the same four labels: `registry`, `id`, `entry` and `level`.
The samples are written to `registry.prom`, which the later steps load into
Prometheus.

```bash
grep -c '^registry_exception' registry.prom
grep '^registry_exception' registry.prom | awk '/registry="namespace"/ && !a++ {print} /registry="scanner"/ && !b++ {print}'
echo "soonest expiry in the registry: $(fmt_date "$(awk '/^registry_exception/ {print $NF}' registry.prom | sort -n | head -1)")"
```

<!-- gate: output -->
```
64
registry_exception_expires_timestamp_seconds{registry="namespace",id="falco",entry="0",level="privileged"} 1814313600
registry_exception_expires_timestamp_seconds{registry="scanner",id="KSV-0041",entry="0",level=""} 1814313600
soonest expiry in the registry: 2027-04-30
```

The `awk` command shows the first namespace entry and the first scanner
entry, whatever the size of the two registries. The 64 samples match the 40
and 24 entries counted in step 3.

**Step 4: the rules, checked and unit tested before they run.** The rules
live in one PrometheusRule resource. The lab takes its `spec` into a
`rules.yaml` file, checks that file, and runs the unit tests against it. The
same resource is applied to the cluster in step 5g, so the rules you test are
the rules that run. The resource is shown here once in full, with one
difference explained below the block.

The file has five rule groups. `p18-03.exceptions` counts open and expired
entries per registry, and fires `SecurityExceptionExpired` once an entry is
past its date. `SecurityExceptionExpiresSoon` fires for an entry due within
30 days. `p18-03.workloads` holds the share of Pods in namespaces labelled
`restricted`. The `kube_namespace_labels` metric it reads is explained in
step 5e. `p18-03.policy` counts failing Kyverno policy results. The last two
groups, `p18-03.findings` and `p18-03.response`, hold the time-to-fix and
response figures from the ledgers. The expiry rules push the registry's dates
as timestamps and compare them with `time()` in Prometheus, so a stale push
still lapses on the right day.

```yaml
apiVersion: monitoring.coreos.com/v1
kind: PrometheusRule
metadata:
  name: security-metrics
  namespace: p18-03-monitoring
  labels:
    app.kubernetes.io/part-of: p18-03
spec:
  groups:
    - name: p18-03.exceptions
      rules:
        - record: security:exceptions_open:count
          expr: sum by (registry) (registry_exception_expires_timestamp_seconds > bool time())
        - record: security:exceptions_expired:count
          expr: sum by (registry) (registry_exception_expires_timestamp_seconds <= bool time())
        - record: security:exceptions_days_to_expiry:min
          expr: (min by (registry) (registry_exception_expires_timestamp_seconds) - time()) / 86400
        - alert: SecurityExceptionExpired
          expr: sum by (registry) (registry_exception_expires_timestamp_seconds <= bool time()) > 0
          for: 1m
          labels:
            severity: warning
        - alert: SecurityExceptionExpiresSoon
          expr: |
            count by (registry) (
              (registry_exception_expires_timestamp_seconds - time()) < 30 * 86400
              and registry_exception_expires_timestamp_seconds > time()
            ) > 0
          for: 1m
          labels:
            severity: info
    - name: p18-03.workloads
      rules:
        - record: security:workloads_restricted:ratio
          expr: |
            count(
              kube_pod_info{namespace!~"kube-system|kube-public|kube-node-lease|local-path-storage"}
              * on (namespace) group_left ()
              kube_namespace_labels{label_pod_security_kubernetes_io_enforce="restricted"}
            )
            /
            count(kube_pod_info{namespace!~"kube-system|kube-public|kube-node-lease|local-path-storage"})
        - record: security:workloads_restricted_all:ratio
          expr: |
            count(
              kube_pod_info
              * on (namespace) group_left ()
              kube_namespace_labels{label_pod_security_kubernetes_io_enforce="restricted"}
            )
            / count(kube_pod_info)
        - alert: WorkloadsBelowRestricted
          expr: security:workloads_restricted:ratio < 1
          for: 1m
          labels:
            severity: warning
    - name: p18-03.policy
      rules:
        - record: security:policy_violations:count
          expr: sum(kyverno_policyreport_summary{result="fail"}) or vector(0)
        - alert: PolicyViolationsRising
          expr: delta(security:policy_violations:count[10m]) > 0
          for: 1m
          labels:
            severity: warning
    - name: p18-03.findings
      rules:
        - record: security:time_to_fix_days:p50
          expr: quantile by (severity) (0.5, finding_time_to_fix_seconds) / 86400
        - record: security:time_to_fix_days:max
          expr: max by (severity) (finding_time_to_fix_seconds) / 86400
    - name: p18-03.response
      rules:
        - record: security:mttd_hours:avg
          expr: avg(security_incident_time_to_detect_seconds) / 3600
        - record: security:mttr_hours:avg
          expr: avg(security_incident_time_to_resolve_seconds) / 3600
        - record: security:false_block:ratio
          expr: sum(security_admission_blocks{outcome="false_positive"}) / sum(security_admission_blocks)
```

**One difference from the lab's file.** Each of the four alerts also carries
a `summary` annotation in the lab's `rules-cr.yaml`. Two of them are
templates that print the alert's `registry` label inside the text, and the
guide's manifest checker refuses a template in a chapter block, so the
annotations are left out of the block above. Nothing else differs. The unit
test below shows what one of them renders to.

The lab checks the rules with promtool. The check reports the number of
rules it found, which is 15: five in the exceptions group, three in the
workloads group, two in policy, two in findings and three in response.

```bash
promtool check rules rules.yaml
```

<!-- gate: output -->
```
Checking rules.yaml
  SUCCESS: 15 rules found
```

The unit tests come next. A test file gives promtool input series, the
values those series take over time, and the alerts or query results it
expects at given times. The file starts like this. It has six tests in all,
and the full file is in the script's `rules-test.yaml` heredoc. The rest of
the tests cover the other rule groups in the same way. The fragment carries
an `exp_annotations` entry, which only the lab's `rules-cr.yaml` satisfies,
because the rules block above leaves the annotations out. Delete that entry
if you assemble the test from the blocks in this chapter.

```yaml
rule_files:
  - rules.yaml
evaluation_interval: 1m
tests:
  - name: an expired entry fires after its for-duration, a distant one does not
    interval: 1m
    input_series:
      - series: 'registry_exception_expires_timestamp_seconds{registry="namespace",id="falco",entry="1",level="privileged"}'
        values: '60+0x10'
      - series: 'registry_exception_expires_timestamp_seconds{registry="scanner",id="KSV-0041",entry="1",level=""}'
        values: '100000000+0x10'
    alert_rule_test:
      - eval_time: 90s
        alertname: SecurityExceptionExpired
        exp_alerts: []
      - eval_time: 5m
        alertname: SecurityExceptionExpired
        exp_alerts:
          - exp_labels:
              severity: warning
              registry: namespace
            exp_annotations:
              summary: "namespace registry holds an exception past its expiry date"
    promql_expr_test:
      - expr: security:exceptions_expired:count
        eval_time: 5m
        exp_samples:
          - labels: 'security:exceptions_expired:count{registry="namespace"}'
            value: 1
          - labels: 'security:exceptions_expired:count{registry="scanner"}'
            value: 0
```

Each `labels` value in `exp_samples` names the metric, which is the mistake
the first promtool run made. The namespace entry's expiry is 60 seconds into
the test clock, so the alert fires once its one-minute `for` period has
passed. The scanner entry's expiry is far ahead of the test clock, so it is
not counted as expired.

```bash
promtool test rules rules-test.yaml
```

<!-- gate: output -->
```
Processing test file: rules-test.yaml
  SUCCESS
```

**Step 4b: a rule with a broken expression (deliberate failure).** The lab
writes `rules-broken.yaml` from `rules.yaml` by removing one closing
parenthesis from each of the two counting rules at the top of the exceptions
group. The check must fail on that file.

```bash
promtool check rules rules-broken.yaml; echo "exit=$?"
```

<!-- gate: output -->
```
Checking rules-broken.yaml
  FAILED:
rules-broken.yaml: 5:15: group "p18-03.exceptions", rule 1, "security:exceptions_open:count": could not parse expression: 1:78: parse error: unclosed left parenthesis
rules-broken.yaml: 7:15: group "p18-03.exceptions", rule 2, "security:exceptions_expired:count": could not parse expression: 1:79: parse error: unclosed left parenthesis
exit=1
```

A rule that does not parse never loads, so this failure would otherwise
show up only on the cluster.

**Step 4c: a test that expects an alert the data does not support (deliberate
failure).** The next file has one input series, an entry whose expiry is far
in the future, and a test that expects `SecurityExceptionExpired` to fire.
The test run must fail, because the alert never fires.

```yaml
rule_files:
  - rules.yaml
evaluation_interval: 1m
tests:
  - interval: 1m
    input_series:
      - series: 'registry_exception_expires_timestamp_seconds{registry="namespace",id="falco",entry="1",level="privileged"}'
        values: '100000000+0x10'
    alert_rule_test:
      - eval_time: 5m
        alertname: SecurityExceptionExpired
        exp_alerts:
          - exp_labels:
              severity: warning
              registry: namespace
```

The expiry is far ahead of the test clock, so no alert should fire. The
expectation is wrong, and promtool reports the mismatch. The `got:[]` at the
end of the output means the rule produced no alert.

```bash
promtool test rules rules-test-wrong.yaml 2>&1 | head -12; echo "exit=${PIPESTATUS[0]}"
```

<!-- gate: output -->
```
Processing test file: rules-test-wrong.yaml
  FAILED:
    alertname: SecurityExceptionExpired, time: 5m, 
        exp:[
            0:
              Labels:{alertname="SecurityExceptionExpired", registry="namespace", severity="warning"}
              Annotations:{}
            ], 
        got:[]


exit=1
```

Both failures are the point. A rule that does not parse and a test that
expects the wrong alert each stop the run, so the rules are not published
until both checks pass.

### Part 2: the stack on kind

The rest of the lab builds a metrics stack in a kind cluster you own. It
creates four namespaces, installs Kyverno and kube-prometheus-stack from
charts it has checked, adds a Pushgateway, and loads the rules and a
dashboard. Each namespace is labelled `restricted` before anything runs in
it.

**Step 5b: the namespaces.** The four namespaces are `p18-03-kyverno`,
`p18-03-monitoring`, `p18-03-catalog` and `p18-03-orders`. Each carries the
three Pod Security labels at `restricted`. `enforce` rejects a Pod that breaks
the standard. `audit` records a violation in the audit log, and `warn` shows
a warning to the client that applied the Pod. The levels and modes are
described in the [Pod Security admission
page](https://kubernetes.io/docs/concepts/security/pod-security-admission/).
The labels go on before any workload is created, so the first Pod in each
namespace is already held to the level.

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: p18-03-kyverno
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
---
apiVersion: v1
kind: Namespace
metadata:
  name: p18-03-monitoring
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
---
apiVersion: v1
kind: Namespace
metadata:
  name: p18-03-catalog
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
---
apiVersion: v1
kind: Namespace
metadata:
  name: p18-03-orders
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
```

The baseline asks for a default-deny NetworkPolicy and explicit allows in
every namespace. This lab does not meet that in the two namespaces that run
third-party charts. `p18-03-kyverno` and `p18-03-monitoring` carry the Pod
Security labels but no default-deny. The only NetworkPolicy in
`p18-03-monitoring` is the one on the Pushgateway Pod, so Grafana,
Prometheus, the operator and kube-state-metrics accept traffic from any Pod.
The reason is scope. Each chart needs its own set of allows for the API
server, the webhooks and the scrape paths, and the lab never tested those
allows, so writing them would have been a guess. The two workload namespaces,
`p18-03-catalog` and `p18-03-orders`, do get a default-deny, in Part 3. Treat
the lab's chart namespaces as an exception to the baseline, on a throwaway
cluster only. The gap is listed under "Cited, not run".

```bash
kubectl apply -f namespaces.yaml
```

<!-- gate: output -->
```
namespace/p18-03-kyverno created
namespace/p18-03-monitoring created
namespace/p18-03-catalog created
namespace/p18-03-orders created
```

```bash
kubectl get ns -l pod-security.kubernetes.io/enforce=restricted -o name | grep p18-03 | sort
```

<!-- gate: output -->
```
namespace/p18-03-catalog
namespace/p18-03-kyverno
namespace/p18-03-monitoring
namespace/p18-03-orders
```

**Step 5c: the charts, checked against their index.** The lab fetches each
chart archive from its repository index, and compares the archive's SHA-256
with the `digest` that the index gives for that chart version. A mismatch
fails the lab's check. The indexes are
https://kyverno.github.io/kyverno/index.yaml and
https://prometheus-community.github.io/helm-charts/index.yaml.

```bash
fetch_chart https://kyverno.github.io/kyverno/index.yaml kyverno 3.9.2 kyverno.tgz
fetch_chart https://prometheus-community.github.io/helm-charts/index.yaml kube-prometheus-stack 92.16.1 kps.tgz
```

<!-- gate: output -->
```
index digest: f6fe7184544d5e2ee33a77808c09e67aa603ce6560cc197038fde31d727c861e
sha256 ok: kyverno.tgz  f6fe7184544d5e2ee33a77808c09e67aa603ce6560cc197038fde31d727c861e
index digest: d2af1fccbd11fedad9e39ac7fd05d9b87613c801eb86cf3dfa33c4097a7fad97
sha256 ok: kps.tgz  d2af1fccbd11fedad9e39ac7fd05d9b87613c801eb86cf3dfa33c4097a7fad97
```

Then the lab reads the name, version and app version from each chart.

```bash
helm show chart kyverno.tgz | grep -E '^(name|version|appVersion):'
helm show chart kps.tgz | grep -E '^(name|version|appVersion):'
```

<!-- gate: output -->
```
appVersion: v1.19.2
name: kyverno
version: 3.9.2
appVersion: v0.94.2
name: kube-prometheus-stack
version: 92.16.1
```

**Step 5d: Kyverno, with the two controllers the lab needs.** Kyverno runs
as an admission controller and a reports controller. The install turns the
background and cleanup controllers off, and it turns off two
ValidatingAdmissionPolicy features. The lab needs admission and the policy
reports, so the install sets only those. Both running controllers get one
replica.

```bash
helm install kyverno kyverno.tgz --namespace p18-03-kyverno \
  --set admissionController.replicas=1 --set reportsController.replicas=1 \
  --set backgroundController.enabled=false --set cleanupController.enabled=false \
  --set features.generateValidatingAdmissionPolicy.enabled=false \
  --set features.validatingAdmissionPolicyReports.enabled=false \
  --wait --timeout 8m 2>&1 | grep -E '^(NAME|STATUS|REVISION|NAMESPACE)'
kubectl -n p18-03-kyverno get deploy --no-headers | awk '{print $1, $2}'
```

<!-- gate: output -->
```
NAME: kyverno
NAMESPACE: p18-03-kyverno
STATUS: deployed
REVISION: 1
kyverno-admission-controller 1/1
kyverno-reports-controller 1/1
```

**Step 5e: kube-prometheus-stack, with kube-state-metrics reading namespace
labels and PolicyReports.** The values file below sets the chart up for this
lab. Most of it turns off what the lab does not need. Three parts matter for
the metrics.

- `defaultRules.create: false` stops the chart from loading its own rules,
  so the only rules are the five groups from step 4. `alertmanager.enabled:
  false` turns Alertmanager off, so the alerts show up as Prometheus rule
  states only.
- `metricLabelsAllowlist` is a kube-state-metrics setting. It names the
  labels kube-state-metrics copies from a Namespace object into its
  `kube_namespace_labels` series, as `label_<name>`. Here the one label is
  `pod-security.kubernetes.io/enforce`, which appears as
  `label_pod_security_kubernetes_io_enforce`. The workloads rules in step 4
  match on that name. The `rbac.extraRules` entry lets kube-state-metrics
  list and watch `policyreports` in the `wgpolicyk8s.io` group.
- `customResourceState` tells kube-state-metrics to turn custom resources into
  metrics. The `resources` entry points at the `PolicyReport` kind,
  `wgpolicyk8s.io/v1alpha2`. The metric name is `metricNamePrefix` joined
  with the metric `name`, so `kyverno_policyreport` and `summary` make
  `kyverno_policyreport_summary`. Its `Gauge` reads `summary`, and
  `labelFromKey: result` makes one series per result, such as `fail` or
  `pass`. `labelsFromPath` sets the `namespace` and `report` labels from the
  report's metadata. The field reference is in the [custom resource state
  documentation][ksm-crs].

The `grafana.admin.existingSecret` line reads the Grafana password from a
Secret that the lab creates first, so the password is not written in the
values file. The password is generated at run time and never printed.

```bash
kubectl -n p18-03-monitoring create secret generic grafana-admin \
  --from-literal=admin-user=admin \
  --from-literal=admin-password="$(openssl rand -base64 24)"
```

The script discards this command's output, so the transcript has no block
for it.

```yaml
fullnameOverride: kps
defaultRules:
  create: false
alertmanager:
  enabled: false
nodeExporter:
  enabled: false
prometheus-node-exporter:
  enabled: false
kubeApiServer:
  enabled: false
kubelet:
  enabled: false
kubeControllerManager:
  enabled: false
kubeScheduler:
  enabled: false
kubeProxy:
  enabled: false
kubeEtcd:
  enabled: false
coreDns:
  enabled: false
grafana:
  admin:
    existingSecret: grafana-admin
  defaultDashboardsEnabled: false
prometheus:
  prometheusSpec:
    retention: 2h
    scrapeInterval: 15s
    evaluationInterval: 15s
    serviceMonitorSelectorNilUsesHelmValues: false
    ruleSelectorNilUsesHelmValues: false
    podMonitorSelectorNilUsesHelmValues: false
kube-state-metrics:
  metricLabelsAllowlist:
    - "namespaces=[pod-security.kubernetes.io/enforce]"
  rbac:
    extraRules:
      - apiGroups: ["wgpolicyk8s.io"]
        resources: ["policyreports"]
        verbs: ["list", "watch"]
  customResourceState:
    enabled: true
    config:
      kind: CustomResourceStateMetrics
      spec:
        resources:
          - groupVersionKind:
              group: wgpolicyk8s.io
              version: v1alpha2
              kind: PolicyReport
            metricNamePrefix: kyverno_policyreport
            labelsFromPath:
              namespace: [metadata, namespace]
              report: [metadata, name]
            metrics:
              - name: summary
                help: "Results in a Kyverno PolicyReport, by result"
                each:
                  type: Gauge
                  gauge:
                    path: [summary]
                    labelFromKey: result
```

```bash
helm install kps kps.tgz --namespace p18-03-monitoring --values kps-values.yaml \
  --wait --timeout 8m 2>&1 | grep -E '^(NAME|STATUS|REVISION|NAMESPACE)'
```

<!-- gate: output -->
```
NAME: kps
NAMESPACE: p18-03-monitoring
STATUS: deployed
REVISION: 1
# ...
```

```bash
kubectl -n p18-03-monitoring get pods -o json | jq -r '.items[] | .metadata.ownerReferences[0] as $o | "\(if $o.kind == "ReplicaSet" then ($o.name | sub("-[0-9a-z]{9,10}$"; "")) else $o.name end) \(.status.phase)"' | sort
kubectl get events -A --field-selector reason=FailedCreate --no-headers | wc -l | tr -d ' '
```

<!-- gate: output -->
```
kps-grafana Running
kps-kube-state-metrics Running
kps-operator Running
prometheus-kps-prometheus Running
No resources found
0
```

The lab counts `FailedCreate` events across all namespaces. The count is 0.

**Step 5f: the Pushgateway, with the baseline, its own ServiceAccount and a
NetworkPolicy.** Prometheus scrapes most things itself. A Pushgateway is for
the outcome of a service-level batch job, which runs, finishes and exits.
The job pushes its result to the gateway, and Prometheus scrapes the gateway.
The
[Prometheus pushing guide](https://prometheus.io/docs/practices/pushing/)
says that a Pushgateway never forgets the series pushed to it, and that it
removes the automatic `up` signal for the job. The lab checks the gateway's
own target in step 5i for that reason.

The manifest below carries the baseline from
[01.01](../01-core-workloads/01-pods.md#baseline) on the Pod. Each hardening
field appears here for the first time in this chapter, so each is explained
after the manifest.

```yaml
apiVersion: v1
kind: ServiceAccount
metadata:
  name: pushgateway
  namespace: p18-03-monitoring
automountServiceAccountToken: false
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: pushgateway
  namespace: p18-03-monitoring
  labels:
    app: pushgateway
spec:
  replicas: 1
  selector:
    matchLabels:
      app: pushgateway
  template:
    metadata:
      labels:
        app: pushgateway
    spec:
      serviceAccountName: pushgateway
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65534
        runAsGroup: 65534
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: pushgateway
          image: quay.io/prometheus/pushgateway@sha256:91a56b89b97dd8a5e1e4fa8b5bbbd86dd57a87a2a3cee3a3ce3368b40ef158ef # v1.11.4
          ports:
            - name: http
              containerPort: 9091
          readinessProbe:
            httpGet:
              path: /-/ready
              port: http
          livenessProbe:
            httpGet:
              path: /-/healthy
              port: http
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          resources:
            requests:
              cpu: 10m
              memory: 32Mi
            limits:
              memory: 64Mi
          volumeMounts:
            - name: tmp
              mountPath: /tmp
      volumes:
        - name: tmp
          emptyDir: {}
---
apiVersion: v1
kind: Service
metadata:
  name: pushgateway
  namespace: p18-03-monitoring
  labels:
    app: pushgateway
spec:
  selector:
    app: pushgateway
  ports:
    - name: http
      port: 9091
      targetPort: http
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: pushgateway
  namespace: p18-03-monitoring
spec:
  podSelector:
    matchLabels:
      app: pushgateway
  policyTypes: ["Ingress", "Egress"]
  ingress:
    - from:
        - podSelector:
            matchLabels:
              app.kubernetes.io/name: prometheus
      ports:
        - port: 9091
```

The same file ends with the ServiceMonitor that tells Prometheus to scrape the
gateway. It is shown as its own block because it is a custom resource and
holds no Pod.

```yaml
apiVersion: monitoring.coreos.com/v1
kind: ServiceMonitor
metadata:
  name: pushgateway
  namespace: p18-03-monitoring
spec:
  selector:
    matchLabels:
      app: pushgateway
  endpoints:
    - port: http
      interval: 15s
      honorLabels: true
```

The hardening fields, in the order they appear:

- `automountServiceAccountToken: false`, on the ServiceAccount and again on
  the Pod. The Pod gets no API token in its filesystem. The gateway does not
  call the API, so it has no need for one. If a stolen token is the threat,
  the answer is not to mount one.
- `serviceAccountName: pushgateway` gives the Pod its own ServiceAccount,
  and nothing uses `default`.
- `runAsNonRoot: true`, with `runAsUser` and `runAsGroup` set to 65534. The
  image's own configuration declares user 65534. `runAsNonRoot` makes the
  kubelet refuse to start a container that would run as UID 0.
- `seccompProfile.type: RuntimeDefault` applies the container runtime's
  default syscall filter.
- The image is pinned by digest. The tag `v1.11.4` sits in a comment after
  the digest, so the reader can see which release the digest belongs to.
- `allowPrivilegeEscalation: false` stops a process from gaining more
  privilege than its parent. `readOnlyRootFilesystem: true` makes the image
  filesystem read-only, and `/tmp` is the one writable path, from an
  `emptyDir`.
- `capabilities.drop: ["ALL"]` removes every Linux capability from the
  container.
- The `requests` and the memory `limits` give the scheduler a size and cap
  memory use.
- The readiness and liveness probes use the gateway's own `/-/ready` and
  `/-/healthy` paths, so the rollout waits for a gateway that answers.

The NetworkPolicy has two parts. Its `ingress` rule admits traffic on port
9091 only from Pods labelled `app.kubernetes.io/name: prometheus` in the same
namespace. Its `policyTypes` lists `Egress`, and it has no egress rules, so
the gateway makes no outbound connections. The lab does not test a refusal,
so this block is a statement of intent and not a demonstrated control. It
shows only that Prometheus scrapes the gateway through this policy, in step
5i. The lab's own pushes reach the gateway through `kubectl port-forward` and
succeed with the policy in place, so do not read the policy as something that
stops a push.

The ServiceMonitor sets `honorLabels: true`, so the labels a job pushes stay
as it sent them.

```bash
kubectl apply -f pushgateway.yaml
kubectl -n p18-03-monitoring rollout status deploy/pushgateway --timeout=180s
```

<!-- gate: output -->
```
serviceaccount/pushgateway created
deployment.apps/pushgateway created
service/pushgateway created
networkpolicy.networking.k8s.io/pushgateway created
servicemonitor.monitoring.coreos.com/pushgateway created
# ...
deployment "pushgateway" successfully rolled out
```

**Step 5g: the PrometheusRule.** The lab applies the rules from step 4.

```bash
kubectl apply -f rules-cr.yaml
```

<!-- gate: output -->
```
prometheusrule.monitoring.coreos.com/security-metrics created
```

**Step 5h: the dashboard, as a ConfigMap that the Grafana sidecar loads.**
The dashboard is a JSON file with nine panels. The lab checks the panel count
with jq, then packages the file in a ConfigMap. The label
`grafana_dashboard=1` is what the Grafana sidecar looks for. The
kube-prometheus-stack chart is set to load ConfigMaps with that label from
all namespaces.

```bash
jq -e '.panels | length' dashboard.json
kubectl -n p18-03-monitoring create configmap p18-03-security-dashboard --from-file=p18-03-security.json=dashboard.json
kubectl -n p18-03-monitoring label configmap p18-03-security-dashboard grafana_dashboard=1
```

<!-- gate: output -->
```
9
configmap/p18-03-security-dashboard created
configmap/p18-03-security-dashboard labeled
```

The dashboard JSON is in the script's `dashboard.json` heredoc. Each of its
nine panels holds one PromQL expression, and step 10 runs them all.

The next commands open port-forwards to Prometheus, the Pushgateway and
Grafana, which the later steps use as `$PROM`, `$PGW` and `$GRAF`. They bind
to localhost on the machine that runs the lab and stay open until the script
exits.

```bash
kubectl -n p18-03-monitoring port-forward svc/kps-prometheus 19090:9090 &
kubectl -n p18-03-monitoring port-forward svc/pushgateway 19091:9091 &
kubectl -n p18-03-monitoring port-forward svc/kps-grafana 13000:80 &
```

The script then defines the helpers the later steps call. `pq EXPR` runs an
instant query against Prometheus and prints one line per series, with the
labels first. `rule_states` prints the state of each alerting rule of the lab.
`push FILE JOB` replaces every metric in a Pushgateway group with the file,
and prints the HTTP status.

**Step 5i: Prometheus has loaded the rules and scrapes the Pushgateway and
kube-state-metrics.** The first query lists the five rule groups and how
many rules each holds. The second lists the health of the two targets.

```bash
curl -fsS "$PROM/api/v1/rules" | jq -r '.data.groups[] | select(.name | startswith("p18-03")) | "\(.name) \(.rules | length) rules"' | sort
curl -fsS "$PROM/api/v1/targets" | jq -r '.data.activeTargets[] | select(.labels.job=="pushgateway" or .labels.job=="kube-state-metrics") | "\(.labels.job) \(.health)"' | sort
```

<!-- gate: output -->
```
p18-03.exceptions 5 rules
p18-03.findings 2 rules
p18-03.policy 2 rules
p18-03.response 3 rules
p18-03.workloads 3 rules
kube-state-metrics up
pushgateway up
```

The five groups hold 15 rules, the same count promtool reported in step 4.
Both targets are `up`. The Pushgateway target shows that Prometheus scrapes
the gateway through the NetworkPolicy above.

Cleanup removes the four namespaces, one ClusterPolicy, and the charts' CRDs,
webhooks and ClusterRoles.

### Part 3: an audit policy and its PolicyReport (steps 6 to 6c)

Part 3 turns a policy into a report. The policy is a ClusterPolicy named
`p18-03-require-owner`. It runs in `Audit` mode, so it records a result for
each Pod in the two workload namespaces and admits the Pod anyway. The
annotation `pod-policies.kyverno.io/autogen-controllers: none` turns
autogeneration off, so the rule applies only to Pods and not to the
Deployments that make them. The rule checks one thing, that the Pod carries a
non-empty `owner` label.

```yaml
apiVersion: kyverno.io/v1
kind: ClusterPolicy
metadata:
  name: p18-03-require-owner
  annotations:
    pod-policies.kyverno.io/autogen-controllers: none
spec:
  background: true
  rules:
    - name: owner-label
      match:
        any:
          - resources:
              kinds: [Pod]
              namespaces: [p18-03-catalog, p18-03-orders]
      validate:
        failureAction: Audit
        message: "every Pod needs an owner label"
        pattern:
          metadata:
            labels:
              owner: "?*"
```

Two Deployments run under the policy. `catalog` runs in `p18-03-catalog` and
`orders` runs in `p18-03-orders`. Each has its own ServiceAccount with no
token mounted, carries the baseline from
[01.01](../01-core-workloads/01-pods.md#baseline), and sits behind a
default-deny NetworkPolicy. Only `catalog` carries the `owner` label. The
container just sleeps, so no payload runs. The image is pinned by digest, with
its tag in a comment.

```yaml
apiVersion: v1
kind: ServiceAccount
metadata:
  name: catalog
  namespace: p18-03-catalog
automountServiceAccountToken: false
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny
  namespace: p18-03-catalog
spec:
  podSelector: {}
  policyTypes: ["Ingress", "Egress"]
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: catalog
  namespace: p18-03-catalog
spec:
  replicas: 1
  selector:
    matchLabels:
      app: catalog
  template:
    metadata:
      labels:
        app: catalog
        owner: team-catalog
    spec:
      serviceAccountName: catalog
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65534
        runAsGroup: 65534
        fsGroup: 65534
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: app
          image: busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662 # busybox:1.36
          command: ["sleep", "3600"]
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          resources:
            requests:
              cpu: 10m
              memory: 16Mi
            limits:
              memory: 32Mi
          volumeMounts:
            - name: tmp
              mountPath: /tmp
      volumes:
        - name: tmp
          emptyDir: {}
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: orders
  namespace: p18-03-orders
automountServiceAccountToken: false
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny
  namespace: p18-03-orders
spec:
  podSelector: {}
  policyTypes: ["Ingress", "Egress"]
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: orders
  namespace: p18-03-orders
spec:
  replicas: 1
  selector:
    matchLabels:
      app: orders
  template:
    metadata:
      labels:
        app: orders
    spec:
      serviceAccountName: orders
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65534
        runAsGroup: 65534
        fsGroup: 65534
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: app
          image: busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662 # busybox:1.36
          command: ["sleep", "3600"]
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          resources:
            requests:
              cpu: 10m
              memory: 16Mi
            limits:
              memory: 32Mi
          volumeMounts:
            - name: tmp
              mountPath: /tmp
      volumes:
        - name: tmp
          emptyDir: {}
```

Apply the policy and wait for it to be ready:

```bash
kubectl apply -f policy.yaml
kubectl wait --for=condition=Ready clusterpolicy/p18-03-require-owner --timeout=120s
```

<!-- gate: output -->
```
Warning: kyverno.io/v1 ClusterPolicy is deprecated and will be removed in a future release; migrate to ValidatingPolicy, MutatingPolicy, GeneratingPolicy or ImageValidatingPolicy (policies.kyverno.io), see https://kyverno.io/docs/guides/migration-to-cel/
clusterpolicy.kyverno.io/p18-03-require-owner created
Warning: kyverno.io/v1 ClusterPolicy is deprecated and will be removed in a future release; migrate to ValidatingPolicy, MutatingPolicy, GeneratingPolicy or ImageValidatingPolicy (policies.kyverno.io), see https://kyverno.io/docs/guides/migration-to-cel/
clusterpolicy.kyverno.io/p18-03-require-owner condition met
```

The warning is not an error. The API server says the `kyverno.io/v1`
ClusterPolicy is deprecated and names the replacements: ValidatingPolicy,
MutatingPolicy, GeneratingPolicy and ImageValidatingPolicy. The lab keeps the
ClusterPolicy to match
[05.07](../05-security/07-admission-control-and-policy-as-code.md), and the
replacement was not run. The [ValidatingPolicy page][vpol] describes it,
`policies.kyverno.io/v1`.

Apply the two workloads and wait for both rollouts. The `catalog` Pod gets the
owner label and passes. The `orders` Pod does not, and the audit policy
records that without blocking it:

```bash
kubectl apply -f workloads.yaml
kubectl -n p18-03-catalog rollout status deploy/catalog --timeout=180s
kubectl -n p18-03-orders rollout status deploy/orders --timeout=180s
```

<!-- gate: output -->
```
serviceaccount/catalog created
networkpolicy.networking.k8s.io/default-deny created
deployment.apps/catalog created
serviceaccount/orders created
networkpolicy.networking.k8s.io/default-deny created
deployment.apps/orders created
Waiting for deployment "catalog" rollout to finish: 0 of 1 updated replicas are available...
deployment "catalog" successfully rolled out
deployment "orders" successfully rolled out
```

Kyverno's reports controller writes a PolicyReport for the resources it
evaluates. A PolicyReport describes one namespaced resource, in its namespace.
Its `results` list each rule's outcome as pass, fail, warn, error or skip, and
its `summary` counts them. Read the reports from the API and add up the
summaries per namespace:

```bash
kubectl get policyreports -A -o json | jq -r '[.items[] | {ns: .metadata.namespace, kind: .scope.kind, pass: (.summary.pass // 0), fail: (.summary.fail // 0)}] | group_by(.ns)[] | "\(.[0].ns) \(.[0].kind) pass=\(map(.pass) | add) fail=\(map(.fail) | add)"'
```

<!-- gate: output -->
```
p18-03-catalog Pod pass=1 fail=0
p18-03-orders Pod pass=0 fail=1
```

The catalog Pod passes its rule. The orders Pod fails it, because it has no
`owner` label. The reports show the current state. They are not a history.
The [Kyverno policy reports page][kyverno-reports] says so in terms: reports
represent the current state, "not a historical audit log". Keep the history
in Prometheus and in the ledgers of Part 6.

The same numbers reach Prometheus as series, through kube-state-metrics. `pq`
is the lab's query helper, defined in step 5h:

```bash
pq 'sum by (namespace, result) (kyverno_policyreport_summary{namespace=~"p18-03-.*", result=~"pass|fail"})'
```

<!-- gate: output -->
```
namespace=p18-03-catalog,result=fail 0
namespace=p18-03-catalog,result=pass 1
namespace=p18-03-orders,result=fail 1
namespace=p18-03-orders,result=pass 0
```

### Part 4: the registry and its alert (step 7)

The exceptions registry is data, not a document. Two files hold it:
`security/namespace-exceptions.yaml`, with 40 entries, and
`.trivyignore.yaml`, with 24 scanner entries. Together they make 64 entries.
These are the counts at commit `4d50ccc`, the one the lab recorded.
The soonest expiry is 2027-04-30. The run was on 2026-12-12, a date read from
the epoch times in the transcript's range query, and it measured 138 days to
the soonest expiry, rounded down. The run was at 05:53 UTC on 2026-12-12, so
the soonest expiry was 138.8 days away.

The lab pushes the registry to a Pushgateway, and Prometheus reads it from
there. A Pushgateway never forgets a series pushed to it. The [Prometheus
guide to pushing][pushing] says it suits the outcome of a service-level batch
job.

Two rules read the registry: `SecurityExceptionExpired` and
`SecurityExceptionExpiresSoon`. The lab runs with Alertmanager off, so the
alerts appear only as Prometheus rule states.

Push the real registry first. Step 3b's `registry.prom` is the file, and
`push` sends it to the gateway's `registry_exceptions` group:

```bash
push registry.prom registry_exceptions
```

<!-- gate: output -->
```
200
```

Then read the counts and the alert states:

```bash
pq 'security:exceptions_open:count'
pq 'security:exceptions_expired:count'
pq 'floor(security:exceptions_days_to_expiry:min)'
rule_states | grep -E 'SecurityException'
```

<!-- gate: output -->
```
registry=namespace 40
registry=scanner 24
registry=namespace 0
registry=scanner 0
registry=namespace 138
registry=scanner 138
SecurityExceptionExpired inactive
SecurityExceptionExpiresSoon inactive
```

Nothing has expired, and the soonest expiry is 138 days away (138.8, rounded
down). Both alerts are inactive.

**Step 7b: a lapsed entry (deliberate).** This step breaks the registry on
purpose so you can see the alert fire. It copies the namespace registry,
sets the first entry, `falco`, to expire ten days before the run, 2026-12-02,
and pushes the copy. That date had already passed. The copy is a temporary
file. The repository's registry is not touched.

```bash
yq '.exceptions[0] | .namespace + " expires " + .expires' ns-lapsed.yaml
push registry-lapsed.prom registry_exceptions
```

<!-- gate: output -->
```
falco expires 2026-12-02
200
```

Read the counts and the alert states again:

```bash
pq 'security:exceptions_expired:count'
rule_states | grep -E 'SecurityException'
```

<!-- gate: output -->
```
registry=namespace 1
registry=scanner 0
SecurityExceptionExpired firing
SecurityExceptionExpiresSoon inactive
```

The namespace count is 1 and `SecurityExceptionExpired` is firing. The
scanner count stays at 0, because the copy changes only the namespace
registry. The decision to accept `falco` has stopped counting, so its
exception is lapsed.

**Step 7c: the real registry again.** Push the real registry again. The alert
should clear:

```bash
push registry.prom registry_exceptions
rule_states | grep -E 'SecurityException'
```

<!-- gate: output -->
```
200
```

<!-- gate: output -->
```
SecurityExceptionExpired inactive
SecurityExceptionExpiresSoon inactive
```

### Part 5: restricted share and the violation trend (steps 8 and 8b)

The Pod Security labels say what a namespace should enforce. This part
measures how many pods actually run in namespaces labelled `restricted`.
There are two ratios. `security:workloads_restricted:ratio` leaves out the
exempt namespaces, which are `kube-system`, `kube-public`, `kube-node-lease`
and `local-path-storage`. `security:workloads_restricted_all:ratio` counts
every namespace:

```bash
pq 'security:workloads_restricted:ratio'
pq 'security:workloads_restricted_all:ratio'
pq 'count by (namespace) (kube_pod_info) * on (namespace) group_left (label_pod_security_kubernetes_io_enforce) kube_namespace_labels'
```

<!-- gate: output -->
```
- 1
- 0.5
label_pod_security_kubernetes_io_enforce=restricted,namespace=p18-03-catalog 1
label_pod_security_kubernetes_io_enforce=restricted,namespace=p18-03-kyverno 2
label_pod_security_kubernetes_io_enforce=restricted,namespace=p18-03-monitoring 5
label_pod_security_kubernetes_io_enforce=restricted,namespace=p18-03-orders 1
namespace=kube-system 8
namespace=local-path-storage 1
```

The ratio outside the exempt namespaces is 1. Every pod outside the exempt
four runs in a namespace labelled `restricted`. Over all namespaces the ratio
is 0.5. The restricted namespaces hold 9 pods (1 in catalog, 2 in kyverno, 5
in monitoring and 1 in orders). The exempt namespaces hold 9 more (8 in
kube-system and 1 in local-path-storage), so 9 of the 18 pods are in
restricted namespaces. The gap between 1 and 0.5 is the platform's own
namespaces. Both numbers are true, and the first one is the one an owner can
act on.

The alert for this ratio is quiet:

```bash
rule_states | grep WorkloadsBelowRestricted
```

<!-- gate: output -->
```
WorkloadsBelowRestricted inactive
```

**Step 8b: fix the failing result.** Add the `owner` label to the Pod
template of `orders`. A change to the template starts a rollout, so wait for
it to finish:

```bash
kubectl -n p18-03-orders patch deployment orders --type merge -p '{"spec":{"template":{"metadata":{"labels":{"owner":"team-orders"}}}}}'
kubectl -n p18-03-orders rollout status deploy/orders --timeout=180s
```

<!-- gate: output -->
```
deployment.apps/orders patched
Waiting for deployment "orders" rollout to finish: 1 old replicas are pending termination...
Waiting for deployment "orders" rollout to finish: 1 old replicas are pending termination...
deployment "orders" successfully rolled out
```

Read the reports again, then the violation count:

```bash
kubectl get policyreports -A -o json | jq -r '[.items[] | {ns: .metadata.namespace, pass: (.summary.pass // 0), fail: (.summary.fail // 0)}] | group_by(.ns)[] | "\(.[0].ns) pass=\(map(.pass) | add) fail=\(map(.fail) | add)"'
pq 'security:policy_violations:count'
curl -fsS -G "http://127.0.0.1:19090/api/v1/query_range" --data-urlencode 'query=security:policy_violations:count' --data-urlencode "start=1797053024" --data-urlencode "end=1797054824" --data-urlencode 'step=15' | jq -r '[.data.result[0].values[][1]] | map(tonumber) | reduce .[] as $v ([]; if length > 0 and .[-1] == $v then . else . + [$v] end) | map(tostring) | join(" then ")'
```

<!-- gate: output -->
```
p18-03-catalog pass=1 fail=0
p18-03-orders pass=1 fail=0
```

<!-- gate: output -->
```
- 0
0 then 1 then 0
```

Both namespaces now pass, and the instant query reads 0. The last command is
a range query over the 30 minutes up to the moment `now`, with one sample
every 15 seconds. It collapses runs of equal values. The script takes `now`
only once a range query that ends at `now` itself ends at 0, and it retries
for up to about 200 seconds, so the trend cannot stop short of the fix unless
that time runs out. The check "the trend ends at zero, at the time the
command shows" reports that case. The two
timestamps in the command differ by exactly 1800 seconds, which is 120 steps
of 15 seconds.

The result is `0 then 1 then 0`. The count was 0 before the `orders` Pod was
reported, rose to 1 when it was, and fell back to 0 after the fix. The rules
run once a minute, so each change in the trend is one rule evaluation and not
the moment the Pod changed.

The shape of this trend has not been the same on every run. An earlier
recording of this lab, made before the retry above, ended at `0 then 1` while
the instant read was 0. A repeat run of the script with the retry printed
`0 then 1 then 0 then 1 then 0`, so the count went back to 1 at some point
before the trend ended at 0. The cause of either was not established, and the
transcript here shows neither. This chapter claims only that the trend ends
at 0 after the fix, which the script now checks.

### Part 6: time to fix, MTTD, MTTR and false blocks (steps 9 and 9b)

This part computes four numbers from three ledgers. The ledgers are made up,
so the numbers are not real findings or incidents. The claim is the
computation, not the values.

The three fixtures are a findings ledger (`ledger.csv`), an incidents ledger
(`incidents.csv`) and an admission block count (`blocks.prom`). The findings
ledger has 11 lines, and the first three are shown here:

```bash
head -3 ledger.csv
wc -l < ledger.csv
push ledger.prom findings_ledger
```

<!-- gate: output -->
```
id,severity,opened,fixed
F-01,critical,2026-08-03,2026-08-04
F-02,critical,2026-09-14,2026-09-16
11
200
```

Time to fix is the number of days from `opened` to `fixed`, taken per
severity. The lab reports the median and the maximum:

```bash
pq 'security:time_to_fix_days:p50'
pq 'security:time_to_fix_days:max'
```

<!-- gate: output -->
```
severity=critical 1.5
severity=high 7
severity=low 60
severity=medium 32
severity=critical 2
severity=high 9
severity=low 60
severity=medium 35
```

The first four lines are the medians: critical 1.5 days, high 7, medium 32
and low 60. The last four are the maximums: critical 2 days, high 9, medium
35 and low 60.

The incidents and the admission blocks come next. Each incident row has
three times: when it started, when it was detected, and when it was resolved.
Each admission block is counted by outcome, as a true positive or a false
positive. The lab pushes each as its own group:

```bash
cat incidents.csv
push incidents.prom incidents_ledger
cat blocks.prom
push blocks.prom blocks_ledger
```

<!-- gate: output -->
```
id,started,detected,resolved
I-01,2026-09-02T08:00:00Z,2026-09-02T14:00:00Z,2026-09-03T10:00:00Z
I-02,2026-10-11T22:00:00Z,2026-10-12T01:00:00Z,2026-10-12T09:00:00Z
I-03,2026-11-05T09:30:00Z,2026-11-05T09:50:00Z,2026-11-05T12:30:00Z
200
# TYPE security_admission_blocks gauge
security_admission_blocks{outcome="false_positive"} 3
security_admission_blocks{outcome="true_positive"} 9
200
```

Now read the three numbers:

```bash
pq 'security:mttd_hours:avg'
pq 'security:mttr_hours:avg'
pq 'security:false_block:ratio'
```

<!-- gate: output -->
```
- 3.111111111111111
- 10.222222222222221
- 0.25
```

MTTD is the mean of detected minus started. MTTR is the mean of resolved minus
detected, which is what the dashboard panel says: "from detection". You can
check the three values by hand from the fixtures:

- MTTD: the three incidents take 6 hours, 3 hours and 20 minutes to detect.
  Their mean is 3.11 hours.
- MTTR: from detection, the three incidents take 20 hours, 8 hours and 2 hours
  40 minutes. Their mean is 10.22 hours.
- False-block rate: 3 of the 12 admission blocks were false positives, so the
  rate is 0.25.

### Part 7: the dashboard (step 10)

Grafana finds its dashboards by sidecar. The kube-prometheus-stack chart
loads any ConfigMap labelled `grafana_dashboard: "1"`, from any namespace.
The chart's values set this at `searchNamespace: ALL` ([chart values at
92.16.1][chart]). The lab created the dashboard as one such ConfigMap in step
5h.

The dashboard is titled "Security metrics (18.03)". It has 9 panels. Ask
Grafana's API for the title and the count. Without credentials, the API
refuses the request:

```bash
curl -fsS -u "admin:$GPW" "$GRAF/api/dashboards/uid/p18-03-security" | jq -r '"\(.dashboard.title): \(.dashboard.panels | length) panels"'
curl -s -o /dev/null -w 'without credentials: HTTP %{http_code}\n' "$GRAF/api/dashboards/uid/p18-03-security"
```

<!-- gate: output -->
```
Security metrics (18.03): 9 panels
without credentials: HTTP 401
```

`GRAF` is the Grafana address and `GPW` is the admin password the lab
generated, read back from the `grafana-admin` Secret. The commands use `GPW`
and never print it, so keep it out of your shell history and your notes. The
401 is the control: an anonymous request gets no dashboard.

Next, run each panel's query through Grafana's query API. `gq` is a helper
from the lab script. It sends one expression and prints the series it returns,
so a wrong query shows here before anyone looks at the graph:

```bash
jq -r '.panels[] | [.title, .targets[0].expr] | @tsv' dashboard.json | while IFS=$'\t' read -r title expr; do
  echo "$title"
  echo "  $(gq "$expr")"
done
```

<!-- gate: output -->
```
Open exceptions
  [[{},64]]
Expired exceptions
  [[{},0]]
Pods in namespaces labelled restricted
  [[{"__name__":"security:workloads_restricted:ratio"},1]]
Days to the soonest expiry
  [[{},138]]
Failing policy results
  [[{"__name__":"security:policy_violations:count"},0]]
Median days to fix, by severity
  [[{"__name__":"security:time_to_fix_days:p50","severity":"critical"},1.5],[{"__name__":"security:time_to_fix_days:p50","severity":"high"},7],[{"__name__":"security:time_to_fix_days:p50","severity":"medium"},32],[{"__name__":"security:time_to_fix_days:p50","severity":"low"},60]]
Mean hours to detect
  [[{"__name__":"security:mttd_hours:avg"},3.111111111111111]]
Mean hours to resolve, from detection
  [[{"__name__":"security:mttr_hours:avg"},10.222222222222221]]
False-block rate
  [[{"__name__":"security:false_block:ratio"},0.25]]
```

The open count is 64: the 40 namespace and 24 scanner entries from Part 4.
Every panel returned a value, so none of the nine queries is broken.

### Cleanup (step 11)

Tear the lab down, then check that no namespace and no CRD from this part
is left. The lab script defines `teardown`:

```bash
teardown
kubectl get ns --no-headers | awk '{print $1}' | grep -c '^p18-03-'
kubectl get crd --no-headers | awk '{print $1}' | grep -cE 'kyverno\.io|wgpolicyk8s\.io|monitoring\.coreos\.com'
kubectl get clusterpolicy 2>&1 | head -2
```

<!-- gate: output -->
```
0
No resources found
0
error: the server doesn't have a resource type "clusterpolicy"
```

Both counts are 0. No `p18-03-` namespace and no CRD from Kyverno, the policy
reports API or Prometheus Operator is left. The `No resources found` line is
kubectl's own message from the CRD listing, which printed on stderr ahead of
its count. The last line shows that the ClusterPolicy resource type itself is
gone, so the policy cannot be left behind.

## Cited, not run

The lab checks the registry, the rules and three made-up ledgers. The items
below are real subjects for this chapter that the run did not test. They are
named here so you know where the evidence stops.

- **A full DSOMM, SAMM or ASVS assessment.** The scorecard scores 35 DSOMM
  activities at levels 1 to 3 against the pinned model, and nothing in the run
  verifies SAMM or ASVS. See the [DSOMM
  project](https://github.com/devsecopsmaturitymodel/DevSecOps-MaturityModel),
  [OWASP SAMM](https://owaspsamm.org/model/) and [OWASP
  ASVS](https://asvs.owasp.org/).
- **Real MTTD, MTTR and false-block figures.** The numbers in steps 9 and 9b
  come from made-up ledgers, because a fresh kind cluster has no incident or
  block history. They show that the rules compute an average and a ratio, and
  they say nothing about how any cluster performs. See the [DORA metrics
  guide][dora] for the delivery metrics, and the [Kyverno policy reports
  page][kyverno-reports], which says that reports are current state and not
  history.
- **Alertmanager delivery.** The lab runs with Alertmanager off. An alert is
  shown as a Prometheus rule state and is never routed to a person. See the
  [Alertmanager documentation][alertmanager].
- **Kyverno ValidatingPolicy in place of ClusterPolicy.** The lab uses the
  `kyverno.io/v1` ClusterPolicy kind to match 05.07, and the API server warns
  that it is deprecated. The replacement is `policies.kyverno.io/v1`. See the
  [ValidatingPolicy page][vpol].
- **A negative control for the Pushgateway NetworkPolicy.** The run applies a
  NetworkPolicy to the Pushgateway and shows Prometheus scraping through it.
  It does not send a request from a source the policy should refuse, so it
  does not show a refusal. See the Kubernetes [network policies
  page][netpol], which was named for this chapter and not read.
- **Network policy in the chart namespaces.** `p18-03-kyverno` and
  `p18-03-monitoring` carry the Pod Security labels but no default-deny
  NetworkPolicy, except the Pod-scoped policy on the Pushgateway. The lab never
  tested the allows each chart would need, so none were written. See step 5b.
- **The macOS arm64 path.** The script pins darwin-arm64 builds and uses BSD
  `date`, `shasum` and `base64` as a fallback. The run was on Linux amd64
  only, so none of that was executed.
- **Three of the four alerts firing.** Only `SecurityExceptionExpired` was seen
  firing on the cluster. `SecurityExceptionExpiresSoon` and
  `WorkloadsBelowRestricted` were shown inactive, and `PolicyViolationsRising`
  was not shown. The promtool tests are the only evidence for those three.
- **The existing-cluster refusal.** The check that stops the lab on a cluster
  that already has Kyverno or Prometheus Operator objects let the recorded run
  through on a fresh cluster. No run started on a cluster that already had
  those objects, so the refusal itself was not triggered.
- **FAIR quantification.** The run puts no money or loss magnitude against any
  risk, and the half page above builds no calculation. See the [Open Group
  blog][open-fair].
- **SSDF 1.2.** NIST published SP 800-218 Rev. 1 as an initial public draft
  on 2025-12-17, and it was not final on 2026-12-11, so the mapping uses
  version 1.1. See the [draft](https://csrc.nist.gov/pubs/sp/800/218/r1/ipd).

## How it works under the hood

Five mechanisms sit behind the numbers in this chapter. Each one changes what
a number means, so it is worth knowing before you read a dashboard.

**kube-state-metrics turns a PolicyReport summary into series.** A Kyverno
PolicyReport carries a `summary` map with one count per result. The lab
configures kube-state-metrics with a custom resource state. A Gauge whose
`path` points at the summary map makes one series per key, and `labelFromKey`
turns each key into the label value. The query in step 6c sums
`kyverno_policyreport_summary` by `result`, which is the label that carries
those keys. Each series holds a count, not a list of findings, and a
PolicyReport shows the current state of a resource, not its history. See the
[custom resource metrics page][ksm-crs] and the [Kyverno policy reports
page][kyverno-reports].

**A Pushgateway group is replaced by a push and kept until deleted.** The lab
does not expose a scrape target for the registry. It pushes a text file to
the Pushgateway under a job name, as step 7a does with `registry_exceptions`.
A `PUT` to a group replaces what that group held. The lab relies on this:
step 7c pushes the real registry over the lapsed copy, and the alert clears.
The Pushgateway keeps the last push for as long as the group exists, and it
never forgets a series on its own, so a value pushed last month looks as
fresh as one pushed a minute ago. Only deleting the group removes it. See
the [pushing page][pushing].

**The expiry is pushed as a timestamp, so a stale push still lapses.** The
registry samples hold the expiry date as Unix time, and the rules compare it
with `time()` in Prometheus. A push that nobody repeats keeps its value, but
the comparison moves on with the clock, so the entry still becomes expired on
its date. What a stale push cannot show is a change to the registry since the
push, which is why the production notes ask for a scheduled push.

**Recording rule names say what a series is.** A recording rule is named
`level:metric:operations`, for example `security:exceptions_open:count` or
`security:workloads_restricted:ratio`. The level is the aggregation scope, the
metric names the thing measured, and the operations name the transformation
applied. A ratio is built by aggregating its numerator and its denominator
separately, then dividing, so that each side stays a sum you can read on its
own. The naming convention is in the [recording rules practice
page][prules].

**promtool starts `time()` at 0.** A unit test in `promtool test rules` does
not use the wall clock. It sets the time that `time()` returns, and the
default start is 0. So an expiry written as a real Unix timestamp in a test
file would sit far in the test's future. The lab's test input uses small
numbers, such as 60 for an expired entry and 100000000 for a distant one, so
that the arithmetic is easy to read. See the [unit testing page][promtool].

**Why the lapsed alert is not instant.** Three delays stack up. A pushed value
waits up to one scrape interval to reach Prometheus, which is 15 s in this
lab. It waits up to one evaluation interval for a rule to read it, also 15 s.
Then the alert rule has `for: 1m`, so the condition must hold for a full
minute before the alert moves from pending to firing. Added up, that is about
90 s at worst, from the settings and not from a measurement. The lab polled
for the state every 5 s and did not time it. A lapse is therefore caught a
minute or two after the push, not the instant the date passes.

## Production notes

> **In production:** a `for:` of 1m is a lab value, chosen so a test finishes
> in a few minutes. A real rule that pages someone needs a longer `for:` so
> that a brief scrape gap does not page, and a route in Alertmanager that
> sends it to a named owner. Without that route the alert is a dashboard
> colour and nothing more.

> **In production:** run the registry exporter as a CI job on the same schedule
> as the pipeline gates, not from a laptop. A laptop push depends on whoever
> ran it, leaves no record of the run, and can push a stale file. The job
> should fail loudly when the file it reads is missing.

> **In production:** keep the ledgers in a system of record, such as the
> ticket tracker or the incident store, and export from there. The CSV in this
> lab is made up. A hand-edited file cannot answer an audit question about
> when a finding was opened or fixed.

> **In production:** the lab keeps 2 h of Prometheus data (`retention: 2h` in
> the values file). A trend across a quarter needs longer retention, either
> in Prometheus with remote storage or in a separate store.

> **In production:** a Pushgateway keeps stale groups. When a job ends, delete
> its group, or a dead job keeps its last value and its alert stays in a
> state that looks current. Put the delete in the same job that pushes, so a
> failed run leaves a visible gap instead of an old number.

> **In production:** every measure in this chapter can be gamed once a team
> is told it is being measured. Goodhart's law applies: when a measure
> becomes a target, it stops being a good measure. A team that is judged on
> time to fix will close tickets early or split them. Read each number next to
> the decision it informs, and change the measure when people learn to move
> it.

> **In production:** the restricted share looks at pods in namespaces labelled
> `restricted`. A namespace that nobody labelled counts in the denominator and
> not in the numerator when it is not one of the exempt four. The cluster-wide
> default covers such a namespace only as a last line of defence, so label
> every namespace on purpose and check the share in each review.

> **In production:** do not let the dashboard become a target. The lab's
> Grafana is reached through a localhost port-forward with a generated
> password. A real dashboard that shows the exception registry and the
> policy results tells an attacker where the gaps are, so put it behind
> single sign-on and keep it off the public internet.

## Quick Reference

Secure forms only. Each block below is the form to copy.

### The expiry rule and its alert

A fragment of the `spec` of a PrometheusRule, with the lab's own expressions.
It has no `kind:` line, because the complete object adds `apiVersion`,
`kind` and `metadata`, as in the hands-on section.

```yaml
spec:
  groups:
    - name: p18-03.exceptions
      rules:
        - record: security:exceptions_expired:count
          expr: sum by (registry) (registry_exception_expires_timestamp_seconds <= bool time())
        - alert: SecurityExceptionExpired
          expr: sum by (registry) (registry_exception_expires_timestamp_seconds <= bool time()) > 0
          for: 1m
          labels:
            severity: warning
```

### Checking the rules before they run

Run both checks before the rules are applied. The first checks the syntax, and
the second runs the unit tests in the test file.

```bash
promtool check rules rules.yaml
```

<!-- gate: output -->
```
Checking rules.yaml
  SUCCESS: 15 rules found
```

```bash
promtool test rules rules-test.yaml
```

<!-- gate: output -->
```
Processing test file: rules-test.yaml
  SUCCESS
```

### The scorecard line

Each row of the scorecard has five fields, separated by `|`. The `evidence`
field is a file in the repository and the `string` field is text that must
appear in it. A row with `met` in the now field needs both.

```text
activity|now|target|evidence|string
```

### The six measures

The lab's `pq` helper sends each expression to Prometheus. Against a plain
Prometheus the same expression goes into the expression browser or the HTTP
API (`/api/v1/query`). The first three read the registry, the next two read
the cluster's pods and namespace labels, and the last reads the PolicyReports.

```bash
pq 'security:exceptions_open:count'
pq 'security:exceptions_expired:count'
pq 'floor(security:exceptions_days_to_expiry:min)'
pq 'security:workloads_restricted:ratio'
pq 'security:workloads_restricted_all:ratio'
pq 'security:policy_violations:count'
```

The ledger measures read the time-to-fix, MTTD, MTTR and false-block rules.

```bash
pq 'security:time_to_fix_days:p50'
pq 'security:mttd_hours:avg'
pq 'security:mttr_hours:avg'
pq 'security:false_block:ratio'
```

### Checklist

- [ ] Every met row names a file and a string that the scorecard can find, and
  a person has read what the string stands for.
- [ ] Every recording rule uses the `level:metric:operations` form.
- [ ] `promtool check rules` and `promtool test rules` pass before apply, and
  one deliberately wrong rule and one wrong test are shown to fail.
- [ ] Every alert that pages has an owner and a route in Alertmanager.
- [ ] Every registry entry has a reason and an expiry date within 12 months.
- [ ] Every Pushgateway group has a delete in the job that pushes it.
- [ ] The ledgers come from a system of record, and the CSV is not the source.

## Test your understanding

1. **A scorecard row is marked `met` with a file and a string. What does that
   prove, and what does it not prove?**

    <details><summary>Show answer</summary>

    It proves that the named file contained the named string when the scorecard
    ran. The check opens the file and looks for the text. It does not prove that
    the control runs, that it is enforced on the cluster, or that it still works
    after the file changes. A string in a workflow file can sit in a comment.
    Treat `met` as a pointer to evidence that someone must still read.

    </details>

2. **In the two share ratios, what does 0.5 against 1 mean?**

    <details><summary>Show answer</summary>

    The ratio over the namespaces outside the four exempt ones is 1. Every pod
    there sits in a namespace labelled `restricted`. The ratio over all
    namespaces is 0.5: 9 of the 18 pods are in restricted namespaces, because
    the exempt namespaces hold the other 9. kube-system held 8 pods and
    local-path-storage held 1 in the run, and neither carries the `restricted`
    label. The gap is the exempt system namespaces, not a failure in the
    workloads. A number that hides the gap and a number that shows it are both
    true, so publish both.

    </details>

3. **Why does the expiry alert need a pushed gauge, when admission could
   check a date on an object?**

    <details><summary>Show answer</summary>

    Admission acts when an object is created or updated, and in this
    Kubernetes version the CEL of a ValidatingAdmissionPolicy has no clock: an
    expression that names `now` is refused. The rule in
    [05.09](../05-security/09-running-security-on-a-platform-team.md) therefore
    measures a window from the namespace's creation time, and an expiry that
    has passed is not removed by admission, because admission cannot see the
    date. A registry entry also lives in a file outside the cluster. An
    exporter reads the file and pushes the expiry dates as a gauge, and
    Prometheus compares them with `time()` on every evaluation, so the alert
    fires after the date even if nobody touches the object. The gap between a
    date passing and the alert firing is the scrape and evaluation delay plus
    `for:`, and the gap between a registry change and the alert is how often
    the exporter runs, so run it on a schedule.

    </details>

4. **Why do EO 14028, the EU Cyber Resilience Act and NIS2 sit in a why-now
   table and not in the scorecard?**

    <details><summary>Show answer</summary>

    The scorecard scores DSOMM activities that a platform team does or does not
    do, and each row can be checked against a file. The three instruments are
    drivers. They explain why an organisation starts or pays for the work, and
    a file in the repository cannot show that a regulation is met. Putting them
    in the scorecard would mark a regulatory duty as a row the team can tick,
    which says more than the evidence supports.

    </details>

5. **The false-block rate falls over three months. Name two ways that can
   mislead.**

    <details><summary>Show answer</summary>

    First, the policy may have got weaker. A namespace may have been lowered or
    exempted, or a rule relaxed, so fewer requests are refused at all. The
    number falls because the control stopped looking, which is the opposite of
    a gain. Second, the denominator may have changed. More blocks, mostly true
    ones, lower the rate even when the count of false blocks is the same. The
    rate also depends on a person reviewing each block, so teams that stop
    reporting a bad block make the rate look cleaner than the work was.
    Report the number of blocks beside the rate.

    </details>

## Further reading

- [DSOMM](https://github.com/devsecopsmaturitymodel/DevSecOps-MaturityModel),
  the maturity model and its data repository.
- [OWASP SAMM 2.0](https://owaspsamm.org/model/), the model and its practices.
- [OWASP ASVS 5.0](https://asvs.owasp.org/), the verification standard.
- [NIST SP 800-218](https://csrc.nist.gov/pubs/sp/800/218/final), SSDF
  version 1.1, and the
  [1.2 initial public draft](https://csrc.nist.gov/pubs/sp/800/218/r1/ipd).
- [DORA metrics guide][dora], the delivery measures and how they are defined.
- [Prometheus unit testing][promtool], for `promtool test rules`.
- [Pushing to the Pushgateway][pushing], and when a push is the right tool,
  and the [Pushgateway README][pgw-readme] for `PUT`, `POST` and `DELETE`.
- [Prometheus recording rules practice][prules], for the naming convention.
- [kube-state-metrics custom resource metrics][ksm-crs].
- [Kyverno policy reports][kyverno-reports].
- [Open FAIR, the Open Group update notes][open-fair] and the [FAIR
  Institute][fair-institute], for the risk model behind FAIR quantification.
- [EU Cyber Resilience Act reporting][cra] and the [Commission news
  item][cra-news] for the dates.

[dsomm]: https://github.com/devsecopsmaturitymodel/DevSecOps-MaturityModel-data
[dsomm-model]: https://github.com/devsecopsmaturitymodel/DevSecOps-MaturityModel-data/blob/v5.1.0/generated/model.yaml
[asvs-json]: https://github.com/OWASP/ASVS/blob/v5.0.0_release/5.0/docs_en/OWASP_Application_Security_Verification_Standard_5.0.0_en.flat.json
[cra]: https://digital-strategy.ec.europa.eu/en/policies/cra-reporting
[cra-news]: https://commission.europa.eu/news-and-media/news/safer-and-more-secure-digital-products-2026-09-11_en
[cra-reporting]: https://digital-strategy.ec.europa.eu/en/policies/cra-reporting
[cra-commission]: https://commission.europa.eu/news-and-media/news/safer-and-more-secure-digital-products-2026-09-11_en
[cra-ncsc]: https://ncsc.gov.ie/cra/
[promtool]: https://prometheus.io/docs/prometheus/latest/configuration/unit_testing_rules/
[pushing]: https://prometheus.io/docs/practices/pushing/
[prules]: https://prometheus.io/docs/practices/rules/
[helm-sum]: https://get.helm.sh/helm-v3.22.1-linux-amd64.tar.gz.sha256sum
[yq-sum]: https://github.com/mikefarah/yq/releases/download/v4.54.3/checksums
[prom-sum]: https://github.com/prometheus/prometheus/releases/download/v3.16.0/sha256sums.txt
[ksm-crs]: https://github.com/kubernetes/kube-state-metrics/blob/main/docs/metrics/extend/customresourcestate-metrics.md
[alertmanager]: https://prometheus.io/docs/alerting/latest/alertmanager/
[netpol]: https://kubernetes.io/docs/concepts/services-networking/network-policies/
[pgw-readme]: https://github.com/prometheus/pushgateway/blob/master/README.md
[kyverno-reports]: https://kyverno.io/docs/policy-reports/
[dora]: https://dora.dev/guides/dora-metrics/
[open-fair]: https://blog.opengroup.org/2020/12/02/updates-to-the-open-fair-body-of-knowledge-part-2
[fair-institute]: https://www.fairinstitute.org/what-is-fair
[sp800-218]: https://csrc.nist.gov/pubs/sp/800/218/final
[sp800-218-pdf]: https://nvlpubs.nist.gov/nistpubs/SpecialPublications/NIST.SP.800-218.pdf
[ssdf-r1-ipd]: https://csrc.nist.gov/pubs/sp/800/218/r1/ipd
[ssdf-project]: https://csrc.nist.gov/projects/ssdf
[ssdf-slides]: https://csrc.nist.gov/csrc/media/presentations/2026/ssdf-update-and-devsecops-project/20260520-ogata-ssdf-devsecops.pdf
[eo14028]: https://bidenwhitehouse.archives.gov/briefing-room/presidential-actions/2021/05/12/executive-order-on-improving-the-nations-cybersecurity/
[eo14306]: https://www.whitehouse.gov/presidential-actions/2025/06/sustaining-select-efforts-to-strengthen-the-nations-cybersecurity-and-amending-executive-order-13694-and-executive-order-14144/
[cisa-form]: https://www.cisa.gov/resources-tools/resources/secure-software-development-attestation-form
[mayer-brown]: https://www.mayerbrown.com/en/insights/publications/2026/02/omb-rescinds-biden-era-software-security-memoranda
[nis2]: https://digital-strategy.ec.europa.eu/en/policies/nis2-directive
[esma-dora]: https://www.esma.europa.eu/digital-operational-resilience-act-dora
[vpol]: https://kyverno.io/docs/policy-types/validating-policy/
[chart]: https://github.com/prometheus-community/helm-charts/blob/kube-prometheus-stack-92.16.1/charts/kube-prometheus-stack/values.yaml
