# 05: Progressive delivery

> Why a RollingUpdate is **not** a safe release (it shifts 100% of users onto
> unverified code, just gradually); **blue-green vs canary vs experiment**;
> **Argo Rollouts** architecture (the `Rollout` CRD replacing a Deployment,
> ReplicaSet management, traffic routing options, the controller); **analysis**
> (`AnalysisTemplate`/`AnalysisRun`, metric providers: **Prometheus** using
> the Part 06 catalog metrics: success-rate = 1−rate(5xx)/rate(total), p95 from
> the duration histogram), automated promotion and **automated rollback on
> failed analysis**; **Flagger** as the mesh-operator alternative; the
> **Argo CD + Rollouts** story (a `Rollout` is a CRD, so Argo CD can sync it once a project allows its kind); manual
> gates; metric honesty: applied by converting the **catalog** Deployment
> (reconciled by [ch.04](04-gitops-argocd.md)) into a metric-gated canary `Rollout`
> with automatic rollback. A last part moves a service that runs outside the
> cluster behind a weighted Gateway API route and rolls it back by weight.

**Estimated time:** ~30 min read · ~90 min hands-on
**Prerequisites:** [Part 07 ch.04](04-gitops-argocd.md) (Argo CD syncs a `Rollout` once its project allows the kind) · [Part 01 ch.08](../01-core-workloads/08-deployment-strategies.md): RollingUpdate gradually shifts 100% of users · [Part 06 ch.01](../06-production-readiness/01-observability-metrics.md): Prometheus is the analysis-metric source · [Part 05 ch.03](../05-security/03-supply-chain.md): a canary does not verify signatures; admission does
**You'll know after this:** • distinguish blue-green, canary and experiment release strategies · • convert a Deployment into an Argo Rollouts `Rollout` with traffic steps · • write `AnalysisTemplate`/`AnalysisRun` against Prometheus (success-rate and p95) · • set up automated promotion and automated rollback on failed analysis · • run the catalog as a metric-gated canary, and watch a silent canary fail closed · • move a service that runs outside the cluster behind a weighted route, and roll it back by editing the weights

<!-- tags: argo-rollouts, gitops, observability, ci-cd -->

## Why this exists

[ch.04](04-gitops-argocd.md) made the Bookstore deploy itself from Git: Argo
CD reconciles the Kustomize overlays, CI ([ch.03](03-cicd-pipeline.md)) commits
signed digests, drift self-heals. But *how* a new catalog image reaches 100% of
users is still the Part 01 ch.08 **RollingUpdate**: `maxSurge: 1,
maxUnavailable: 0` replaces old Pods with new ones, a few at a time, until
**every** request hits the new version. That is a safe *availability*
mechanism (no downtime). It is **not** a safe *release* mechanism. If the new
catalog image has a latency regression or a 5xx bug, RollingUpdate cheerfully
moves **all** of production onto it; the only feedback is users complaining and
a human racing to `kubectl rollout undo`. "Gradual" is not "verified".

A real release wants the opposite default: send the new version a **small
slice** of traffic, **measure it against the old one** with the very signals
Part 06 ch.01 built (error rate, p95 latency), and **only proceed if the
metrics say it's healthy**; otherwise **roll back automatically, before most
users ever saw it**. That is **progressive delivery**: limit the blast radius,
gate progression on evidence, automate the rollback. Part 01 ch.08 taught the
*manual* form (`30-catalog-canary.yaml`: two Deployments, traffic ≈ replica
ratio, ramp/abort by `kubectl scale`). This chapter automates it and adds the
metric gate, the *Application Considerations* concern; Argo Rollouts is the
tool, with Flagger as the alternative.

## Mental model

**Progressive delivery = a release is a controlled experiment with an
automatic abort, not a state transition.**

- **RollingUpdate vs progressive.** RollingUpdate's goal is *stay available
  while replacing Pods*; progress is unconditional. A **canary** /
  **blue-green** rollout's goal is *prove the new version on a slice before
  committing*; progress is **conditional on metrics**.
- **Three shapes.** **Canary**: run vN+1 alongside vN, send it a growing
  fraction (10→25→50→100%), measure each step, promote or abort.
  **Blue-green**: stand up vN+1 fully (green) beside vN (blue), cut 100% over
  at once after a check, instant rollback by cutting back. **Experiment**:
  run vN+1 (and variants) for a fixed window purely to *measure*, not to
  release (A/B). The Bookstore uses **canary**, the natural successor to Part
  01 ch.08's manual canary.
- **The `Rollout` replaces the Deployment.** Argo Rollouts is a controller +
  the **`Rollout`** CRD. A `Rollout` *is* a Deployment-shaped object (same
  `spec.template` Pod template) plus a `strategy.canary` of **steps**
  (`setWeight`, `pause`, `analysis`). The controller manages the stable and
  canary **ReplicaSets**, scaling them to match the step weights.
- **Analysis is the gate.** An **`AnalysisTemplate`** is a reusable query
  against a **metric provider** (Prometheus here) with a `successCondition`
  and a `failureLimit`. A canary `analysis` step spawns an **`AnalysisRun`**;
  while it passes, the rollout proceeds; once its failed measurements exceed
  `failureLimit`, the rollout **aborts and the controller automatically scales the canary to
  zero and the stable back to 100%**: automated rollback, no human.
- **It composes with everything prior.** A `Rollout` is a CRD, so Argo CD
  ([ch.04](04-gitops-argocd.md)) can sync it from Git like any object, once its
  project allows the kind. The lab's `bookstore` project does not, so this
  chapter applies the Rollout by hand (step 3). The metric queries are the *same PromQL*
  Part 06 ch.01 wrote, restricted to the canary's Pods. The Pod template is
  catalog's *exact restricted* template.

The trap to keep in view: the gate is only as honest as the metrics. A canary
with no traffic emits no errors and no latency, so a naive analysis would
"pass" on silence. The discipline (and the *metric honesty* this chapter is
explicit about): **fail closed** when there is no evidence, **measure the
canary's own Pods** rather than the blend, and **drive real traffic during
analysis**. The demo catalog binary emits `http_requests_total` and a duration
histogram for real. It does not emit **5xx on demand**, so this chapter shows
the silent-canary failure and the passing canary, and leaves the 5xx path to
the query.

## Threats and controls

A canary is a control over how far a build spreads. It limits what a bad build
can do and how long it runs, and it is only as good as the metrics it reads.
Each row names a threat that gets past the canary alone.

| Threat | Control taught here | Goes deeper |
|---|---|---|
| A bad or malicious image reaches every user at once | A staged canary: 10% of the replicas first, then a metric gate. A failed gate scales the canary to 0 | [01.08](../01-core-workloads/08-deployment-strategies.md) for the manual form, [15.06](../15-day-to-day-production-ops/06-progressive-delivery-in-production.md) for production |
| The canary runs a digest nobody verified | Not this chapter. The Rollout runs whatever digest it names, and a canary does not check it. Admission must refuse unsigned digests | [05.03](../05-security/03-supply-chain.md) for signing and the admission policy, [07.03](03-cicd-pipeline.md) for the signed digest, policy as code in [05.07](../05-security/07-admission-control-and-policy-as-code.md) |
| Analysis passes because nothing was measured | Fail closed: the canary must serve at least one request per second, and no data is a failure | this chapter |
| Stable traffic hides a failing canary | The queries filter on the canary's pod-template hash, so only the canary's Pods are judged | this chapter |
| The gate is weakened by an edit to an AnalysisTemplate or a Rollout | Who may edit either is an RBAC question, and every change goes through the GitOps review | [05.01](../05-security/01-authn-authz-rbac.md), [07.04](04-gitops-argocd.md) |
| The canary is looser than the stable build | The canary's Pod template is the stable template, and the restricted namespace refuses any Pod that lacks the baseline | [01.08](../01-core-workloads/08-deployment-strategies.md), [05.02](../05-security/02-pod-security.md) |
| A hand-written EndpointSlice points at an address nothing health-checks | The slice carries the manual `managed-by` value, the old side keeps running while the weights move, and the rollback is a weight edit | section 5 of this chapter |
| The moved workload can reach more than its state | Default-deny egress on its Pods and one `ipBlock` allow for the state's address and port. Readiness keeps a Pod that cannot reach its state out of the Service | [02.06](../02-networking/06-network-policies.md) |

Two limits remain. A canary limits which users get a bad build and for how
long. It does not undo what the build did to them, so a rollback restores code
and not state, which [01.08](../01-core-workloads/08-deployment-strategies.md)
covers for credentials. And a build that stays under the thresholds is
promoted, so the thresholds are part of the security decision.

## Diagrams

### Canary step + analysis-gate progression, with the auto-rollback branch (Mermaid)

The catalog Rollout's actual flow
([`examples/bookstore/argocd/rollouts/catalog-rollout.yaml`](../examples/bookstore/argocd/rollouts/catalog-rollout.yaml)).

```mermaid
flowchart TD
    new["new image set<br/>(kubectl patch the image<br/>or CI pushes a new digest)"]
    w10["setWeight 10%<br/>canary RS scaled to 10%"]
    p1["pause 60s<br/>(soak; manual hold possible)"]
    w25["setWeight 25%"]
    p2["pause 60s"]
    an{"analysis GATE<br/>Prometheus: success-rate ≥ 0.95<br/>AND p95 ≤ 0.5s<br/>(AnalysisRun, failureLimit 3)<br/>no traffic counts as a failure"}
    w50["setWeight 50%"]
    p3["pause 60s"]
    w100["setWeight 100%<br/>promote: canary → stable"]
    abort["ABORT (automatic)<br/>scale canary → 0,<br/>stable → 100%<br/>(rollback, no human)"]

    new --> w10 --> p1 --> w25 --> p2 --> an
    an -- "pass (metrics healthy)" --> w50 --> p3 --> w100
    an -- "fails 4 times, above failureLimit 3 (5xx ↑ or p95 ↑)" --> abort
```

### Blue-green vs canary (ASCII)

```
 BLUE-GREEN ─────────────────────────────────────────────────────────────────
   vN (blue)  ████████████  100% traffic
   vN+1(green) ░░░░░░░░░░░░  0%  (fully deployed, idle, smoke-tested)
        │ cutover (flip the Service/route)        rollback = flip back (instant)
   vN (blue)  ░░░░░░░░░░░░  0%
   vN+1(green) ████████████  100%
   + instant switch & rollback   − 2x resources during; blast radius = ALL at cut

 CANARY (the Bookstore) ─────────────────────────────────────────────────────
   vN  ██████████ 90 │ ███████▌ 75 │ █████ 50 │ ░ 0
   vN+1 █ 10         │ ██▌ 25      │ █████ 50 │ ██████████ 100
        └ measure ──┘ └ ANALYSIS ─┘ └ measure┘   promote
   each step gated by metrics; FAIL → auto scale canary→0, stable→100
   + tiny blast radius, evidence-gated   − slower; needs good metrics + traffic

 EXPERIMENT — run variants for a fixed window to MEASURE only (A/B), not release.
```

## Hands-on with the Bookstore

**Tier A (kind).** Run this only against a cluster you own.

**Assumed working directory: the guide repo root (`full-guide/`).** This
chapter adds
[`examples/bookstore/argocd/rollouts/`](../examples/bookstore/argocd/rollouts/)
(the catalog `Rollout` + two `AnalysisTemplate`s). The `Rollout` **replaces**
the catalog Deployment; its Pod template is `10-catalog-deploy.yaml`'s
template **verbatim** (same restricted SC, scheduling layer, probes,
ConfigMap/Secret env, byte-identical `DB_DSN`).

We will: (0) fresh cluster + images; (1) install Argo Rollouts; (2) catalog
prereqs and a trimmed Prometheus; (3) a canary with real traffic that
promotes; (4) a canary with no traffic that fails closed and rolls back; (5) a
VM-hosted service moved behind a weighted Gateway. The captured outputs of
steps 0 to 4 came from a lab kind cluster named `sf-pilot`, not the
`bookstore` cluster these commands create. The render and scan steps need no
namespace, and they were run from a client. In a second session, once the lab
cluster accepted the run's credentials again, the lab installed the pinned
Argo Rollouts chart, ran the shipped manifests through a server dry run
against its CRDs, ran the shipped catalog Rollout, and captured a real abort
from a failing analysis. Prometheus was not installed in that session, so the
analysis read a stand-in metric (section 4b). The Prometheus install, the load
test and a promoted canary were not run. The gate's PromQL is tested offline
in step 2b, and what a promoted canary does is cited to the Argo Rollouts
analysis documentation rather than captured. The lab used the namespace
`p07-finish-rollouts` for the controller and for everything else, where this
chapter writes `argo-rollouts` and `bookstore`, so that name appears in the
captured output.

Section 5 is a second lab, `07-05-migrate.sh`, with a kind cluster of its
own, `p07-05-mig`. It was recorded later, as steps 10a to 10o, on a
GitHub-hosted runner and not on the lab host, and it exited 0 with every
check ok. It is Tier A. Besides the cluster it creates four containers (two
of them short-lived) and one image on the Docker host, and removes them at
the end. How to run it is in section 5.

### 0. Prerequisites: fresh cluster + the four images (self-bootstrapping)

```sh
kind delete cluster --name bookstore 2>/dev/null || true
kind create cluster --name bookstore
kubectl cluster-info

cd examples/bookstore/app
for s in catalog orders payments-worker storefront; do docker build -t bookstore/$s:dev ./$s; done
cd ../../..
for s in catalog orders payments-worker storefront; do kind load docker-image bookstore/$s:dev --name bookstore; done
```

> **Self-bootstrapping note.** After any `kind delete && kind create` you must
> re-`kind load` the four images and re-run the install + apply chain below
> (install Argo Rollouts → apply prereqs + Postgres + Prometheus → apply the
> AnalysisTemplates → apply the Rollout). A fresh cluster has none of it.

### 1. Install Argo Rollouts

Install it with Helm and a pinned chart, as [ch.01](01-packaging-helm.md) explains.
The release-asset URL is not an install path, because it 404s after a new release.
Argo Rollouts publishes its chart as an OCI artifact beside Argo CD's
([ch.04](04-gitops-argocd.md)). The install names the 2.43.8 chart (controller
v1.10.1) by digest, as [ch.01](01-packaging-helm.md) asks for a chart you did
not write. Its namespace enforces `restricted`: the chart's own security values
already set `runAsNonRoot`, `allowPrivilegeEscalation: false`, all capabilities
dropped, a read-only root filesystem and the `RuntimeDefault` seccomp profile,
so the controller needs no exception:

```sh
kubectl create namespace argo-rollouts
kubectl label namespace argo-rollouts pod-security.kubernetes.io/enforce=restricted
helm install argo-rollouts oci://ghcr.io/argoproj/argo-helm/argo-rollouts@sha256:09afe23380ec7f804221fb31471e0225cd6328586df2cff4da6093da62aab1ed \
  -n argo-rollouts --wait
kubectl -n argo-rollouts rollout status deploy/argo-rollouts
```

The `kubectl argo rollouts` plugin is optional. It adds a friendlier `get
--watch` view, but every command in this chapter uses plain `kubectl`. To
install it on macOS, run `brew install argoproj/tap/kubectl-argo-rollouts`.
On Linux, download the binary from the project's releases page, which is
listed in the Argo Rollouts installation docs.

Before installing, render the chart, list the objects it creates and scan the
render. The captured output below came from Helm v4.1.4, the client the lab had,
as [ch.04](04-gitops-argocd.md) notes. The listing shows the CRDs, the controller's
cluster RBAC (`clusterInstall: true` is the chart default) and the Deployment. The
Trivy scan reads the same render. Its Pod and container checks cover
`runAsNonRoot`, privilege escalation, dropped capabilities, seccomp and host
namespaces, and they pass for the controller:

```sh
mkdir -p review/argo-rollouts
helm template argo-rollouts oci://ghcr.io/argoproj/argo-helm/argo-rollouts@sha256:09afe23380ec7f804221fb31471e0225cd6328586df2cff4da6093da62aab1ed \
  -n argo-rollouts > review/argo-rollouts/rollouts.yaml
awk '/^kind:/{kind=$2} /^  name:/{print kind, $2}' review/argo-rollouts/rollouts.yaml | sort | uniq
trivy config --quiet --severity HIGH,CRITICAL review/argo-rollouts | grep -E '^(Total|Failures)|Tests:'
```

<!-- gate: output -->
```text
ClusterRole argo-rollouts
ClusterRole argo-rollouts-aggregate-to-admin
ClusterRole argo-rollouts-aggregate-to-edit
ClusterRole argo-rollouts-aggregate-to-view
ClusterRoleBinding argo-rollouts
ConfigMap argo-rollouts-config
ConfigMap argo-rollouts-notification-configmap
CustomResourceDefinition analysisruns.argoproj.io
CustomResourceDefinition analysistemplates.argoproj.io
CustomResourceDefinition clusteranalysistemplates.argoproj.io
CustomResourceDefinition experiments.argoproj.io
CustomResourceDefinition rollouts.argoproj.io
Deployment argo-rollouts
ServiceAccount argo-rollouts
```

<!-- gate: output -->
```text
Tests: 36 (SUCCESSES: 33, FAILURES: 3)
Failures: 3 (HIGH: 2, CRITICAL: 1)
```

The three failures are RBAC checks on the controller's ClusterRole: KSV-0041
(manage secrets, CRITICAL) and KSV-0056 (manage networking, HIGH, twice). None of
them is a Pod setting. Section 2 explains why the controller's role is wide, and
the chart can narrow it. A scan is a review queue, not a verdict.

Installing the controller created the `argoproj.io` Rollout CRDs. **That is
what makes the manifests dry-runnable**: before this, a client dry-run prints
`no matches for kind "Rollout"` (the documented CRD-intrinsic behaviour; see
the section after the lab). The lab ran the install above and then listed what
it left behind:

```sh
kubectl get crd | grep argoproj | cut -d' ' -f1
kubectl get pods -n argo-rollouts
```

<!-- gate: output -->
```text
analysisruns.argoproj.io
analysistemplates.argoproj.io
clusteranalysistemplates.argoproj.io
experiments.argoproj.io
rollouts.argoproj.io
```

<!-- gate: output -->
```text
NAME                             READY   STATUS    RESTARTS   AGE
argo-rollouts-6695f965fc-q24wc   1/1     Running   0          89s
argo-rollouts-6695f965fc-qrwjs   1/1     Running   0          89s
```

The chart's default is two controller replicas, and both are `Running` in a
namespace that enforces `restricted`, so the controller needed no exception, as
the render check predicted.

The admission test is the namespace label itself: the Pods in step 3 are what it
admits or refuses. The render scan above is a check on the chart, not an admission test.

### 2. Catalog prereqs + Postgres + Prometheus (the analysis needs real metrics)

The analysis queries Prometheus for catalog metrics, so the metrics pipeline
must exist **before** the rollout demo (per the rule: enable what a demo
depends on *first*, not as a trailing caveat). Apply catalog's dependencies,
install a trimmed Prometheus (Part 06 ch.01), and point its ServiceMonitor at
catalog:

```sh
# catalog prereqs (NOT 10-catalog-deploy.yaml — the Rollout REPLACES it; and
# NOT 82-hpa-catalog.yaml — the Rollout owns replicas, see the §4 HPA note):
kubectl apply -f examples/bookstore/raw-manifests/00-namespace.yaml
kubectl apply -f examples/bookstore/raw-manifests/05-serviceaccounts-rbac.yaml
kubectl apply -f examples/bookstore/raw-manifests/15-catalog-config.yaml
kubectl apply -f examples/bookstore/raw-manifests/16-db-credentials.yaml
kubectl apply -f examples/bookstore/raw-manifests/35-priorityclasses.yaml
kubectl apply -f examples/bookstore/raw-manifests/40-services.yaml      # the shared `catalog` Service
kubectl apply -f examples/bookstore/raw-manifests/20-postgres-statefulset.yaml
kubectl -n bookstore rollout status statefulset/postgres
kubectl apply -f examples/bookstore/raw-manifests/12-redis.yaml
kubectl -n bookstore rollout status deploy/redis
# catalog's /readyz pings Postgres when DB_DSN is set and Redis at REDIS_ADDR,
# so without these two steps no catalog Pod, canary or stable, becomes Ready.

# Prometheus (Part 06 ch.01's chart, pinned, with only the parts the gate reads):
kubectl create namespace monitoring
kubectl label namespace monitoring pod-security.kubernetes.io/enforce=restricted
helm install kube-prometheus-stack oci://ghcr.io/prometheus-community/charts/kube-prometheus-stack@sha256:737e6f32fa29f7a0a48ef51be34b58686b1c8588e35692814528874d9e7c87de \
  -n monitoring --wait \
  --set alertmanager.enabled=false \
  --set grafana.enabled=false \
  --set kubeStateMetrics.enabled=false \
  --set nodeExporter.enabled=false
# Scrape catalog (the ServiceMonitor's `release: kube-prometheus-stack` label
# MUST match Prometheus's selector — Part 06 ch.01's load-bearing note):
kubectl apply -f examples/bookstore/raw-manifests/80-servicemonitor.yaml
```

The trimmed install keeps the Prometheus server and the Operator that reads
ServiceMonitors, which is all the gate needs. The node exporter needs host
networking and host paths, which `restricted` refuses. It feeds node
dashboards, not the catalog gate, so it is off rather than granted.
Alertmanager, Grafana and kube-state-metrics are off for the same reason: the
gate reads catalog's own series. A privilege that only an optional feature needs is turned
off, not granted.

Scan the same render the same way. The listing counts the kinds, and the Trivy
scan reports the failing checks. The render has no DaemonSet and no host-level
workload:

```sh
mkdir -p review/kps
helm template kube-prometheus-stack oci://ghcr.io/prometheus-community/charts/kube-prometheus-stack@sha256:737e6f32fa29f7a0a48ef51be34b58686b1c8588e35692814528874d9e7c87de \
  -n monitoring --set alertmanager.enabled=false --set grafana.enabled=false \
  --set kubeStateMetrics.enabled=false --set nodeExporter.enabled=false > review/kps/kps.yaml
grep -E '^kind:' review/kps/kps.yaml | sort | uniq -c
trivy config --quiet --severity HIGH,CRITICAL review/kps | grep -E '^(Total|Failures)|Tests:'
```

<!-- gate: output -->
```text
   3 kind: ClusterRole
   3 kind: ClusterRoleBinding
   1 kind: Deployment
   2 kind: Job
   1 kind: MutatingWebhookConfiguration
   1 kind: Prometheus
  35 kind: PrometheusRule
   1 kind: Role
   1 kind: RoleBinding
   1 kind: Secret
   7 kind: Service
   3 kind: ServiceAccount
   9 kind: ServiceMonitor
   1 kind: ValidatingWebhookConfiguration
```

<!-- gate: output -->
```text
Tests: 38 (SUCCESSES: 34, FAILURES: 4)
Failures: 4 (HIGH: 2, CRITICAL: 2)
```

The four failures are RBAC and webhook checks: KSV-0041 (secrets) and KSV-0114
(webhook configurations) at CRITICAL, and KSV-0056 (networking) at HIGH, twice.
The operator's and the admission Jobs' Pod checks pass. The Prometheus server Pod
is generated from its custom resource and is not in this render, so the
`restricted` label on `monitoring` is still a claim the live install has to pass.

This lab applies the catalog's objects by hand and leaves out
`60-networkpolicy.yaml`, so `bookstore` has no default-deny NetworkPolicy here.
The guide's baseline calls for a default-deny policy with explicit allows from
Part 02 ch.06 on. Applying 60 would also cut off the `loadgen` Pod in step 3,
because that Pod carries `app: loadgen` and no policy allows it. A production
namespace needs the default-deny and the allows, and the lab runs without them.

### 2b. Prove the gate's PromQL offline (no cluster)

The gate's queries can be tested without a cluster. `promtool test rules` loads
a rules file with synthetic series and checks the value a query returns at a
given time. Two checks matter. The silent canary must read as a failure, and the
`and on()` floor must do what the chapter says. The lab used promtool 3.15.1 from
the Prometheus release, and it checked the tarball against the release's
`sha256sums.txt` first:

```sh
curl -sSLO https://github.com/prometheus/prometheus/releases/download/v3.15.1/prometheus-3.15.1.darwin-arm64.tar.gz
shasum -a 256 prometheus-3.15.1.darwin-arm64.tar.gz
tar -xzf prometheus-3.15.1.darwin-arm64.tar.gz
./prometheus-3.15.1.darwin-arm64/promtool --version
```

<!-- gate: output -->
```text
0d4d3d9837d27e4fcd0bd16d115b1b8d6732a4bf3e69107f1190d9ef653ae471  prometheus-3.15.1.darwin-arm64.tar.gz
```

<!-- gate: output -->
```text
promtool, version 3.15.1 (branch: HEAD, revision: bae3eced0a5369e050e83ea73bc381d7c4b1a719)
```

The rules file holds the success-rate and p95 queries from the two
AnalysisTemplates, with `namespace` set to `bookstore` and `canary-hash` set to
`5d4b7c9f6d`. The Rollout supplies the real hash at run time, and this stand-in
lets the test read one canary's series.

```yaml
groups:
  - name: catalog-canary-gate
    rules:
      - record: catalog:canary_success_rate
        expr: |
          (
            (
              1 - (
                (sum(rate(http_requests_total{handler!="metrics",code=~"5..",namespace="bookstore",rollouts_pod_template_hash="5d4b7c9f6d"}[2m])) or vector(0))
                /
                sum(rate(http_requests_total{handler!="metrics",namespace="bookstore",rollouts_pod_template_hash="5d4b7c9f6d"}[2m]))
              )
            )
            and on()
            (sum(rate(http_requests_total{handler!="metrics",namespace="bookstore",rollouts_pod_template_hash="5d4b7c9f6d"}[2m])) >= 1)
          )
          or on() vector(0)
      - record: catalog:canary_p95_seconds
        expr: |
          (
            histogram_quantile(0.95,
              sum by (le) (
                rate(http_request_duration_seconds_bucket{handler="books",namespace="bookstore",rollouts_pod_template_hash="5d4b7c9f6d"}[2m])
              )
            )
            and on()
            (sum(rate(http_request_duration_seconds_count{handler="books",namespace="bookstore",rollouts_pod_template_hash="5d4b7c9f6d"}[2m])) >= 1)
          )
          or on() vector(1000)
```

The test file gives each series and the value the query must return:

```yaml
rule_files:
  - catalog-gate.rules.yaml
evaluation_interval: 1m
tests:
  - name: silent canary, no series at all, fails closed
    interval: 1m
    input_series: []
    promql_expr_test:
      - expr: catalog:canary_success_rate
        eval_time: 10m
        exp_samples:
          - labels: 'catalog:canary_success_rate'
            value: 0
      - expr: catalog:canary_p95_seconds
        eval_time: 10m
        exp_samples:
          - labels: 'catalog:canary_p95_seconds'
            value: 1000

  - name: canary under 1 request per second fails closed
    interval: 1m
    input_series:
      - series: 'http_requests_total{handler="books",code="200",namespace="bookstore",rollouts_pod_template_hash="5d4b7c9f6d"}'
        values: '0+30x20'
    promql_expr_test:
      - expr: catalog:canary_success_rate
        eval_time: 10m
        exp_samples:
          - labels: 'catalog:canary_success_rate'
            value: 0

  - name: healthy canary at 2 requests per second passes
    interval: 1m
    input_series:
      - series: 'http_requests_total{handler="books",code="200",namespace="bookstore",rollouts_pod_template_hash="5d4b7c9f6d"}'
        values: '0+120x20'
    promql_expr_test:
      - expr: catalog:canary_success_rate
        eval_time: 10m
        exp_samples:
          - labels: 'catalog:canary_success_rate'
            value: 1

  - name: canary with 10 percent 5xx is below the 0.95 threshold
    interval: 1m
    input_series:
      - series: 'http_requests_total{handler="books",code="200",namespace="bookstore",rollouts_pod_template_hash="5d4b7c9f6d"}'
        values: '0+108x20'
      - series: 'http_requests_total{handler="books",code="500",namespace="bookstore",rollouts_pod_template_hash="5d4b7c9f6d"}'
        values: '0+12x20'
    promql_expr_test:
      - expr: catalog:canary_success_rate
        eval_time: 10m
        exp_samples:
          - labels: 'catalog:canary_success_rate'
            value: 0.9

  - name: stable 5xx does not dilute a failing canary
    interval: 1m
    input_series:
      - series: 'http_requests_total{handler="books",code="200",namespace="bookstore",rollouts_pod_template_hash="5d4b7c9f6d"}'
        values: '0+60x20'
      - series: 'http_requests_total{handler="books",code="500",namespace="bookstore",rollouts_pod_template_hash="5d4b7c9f6d"}'
        values: '0+60x20'
      - series: 'http_requests_total{handler="books",code="200",namespace="bookstore",rollouts_pod_template_hash="7b9f6c4d8e"}'
        values: '0+1800x20'
    promql_expr_test:
      - expr: catalog:canary_success_rate
        eval_time: 10m
        exp_samples:
          - labels: 'catalog:canary_success_rate'
            value: 0.5

  - name: healthy canary latency passes the 0.5 s threshold
    interval: 1m
    input_series:
      - series: 'http_request_duration_seconds_bucket{handler="books",le="0.1",namespace="bookstore",rollouts_pod_template_hash="5d4b7c9f6d"}'
        values: '0+120x20'
      - series: 'http_request_duration_seconds_bucket{handler="books",le="0.5",namespace="bookstore",rollouts_pod_template_hash="5d4b7c9f6d"}'
        values: '0+120x20'
      - series: 'http_request_duration_seconds_bucket{handler="books",le="+Inf",namespace="bookstore",rollouts_pod_template_hash="5d4b7c9f6d"}'
        values: '0+120x20'
      - series: 'http_request_duration_seconds_count{handler="books",namespace="bookstore",rollouts_pod_template_hash="5d4b7c9f6d"}'
        values: '0+120x20'
    promql_expr_test:
      - expr: catalog:canary_p95_seconds
        eval_time: 10m
        exp_samples:
          - labels: 'catalog:canary_p95_seconds'
            value: 0.095
```

```sh
promtool test rules catalog-gate.test.yaml
```

<!-- gate: output -->
```text
  SUCCESS
```

All seven expectations hold. Silence reads 0 for the success rate and 1000 for the
latency, so both gates fail it. A canary under one request per second reads 0. Healthy
traffic reads 1, and a canary that fails a tenth of its requests reads 0.9, under the
0.95 threshold. A canary that fails half its requests reads 0.5 even beside healthy
stable traffic, so the stable Pods do not dilute it.

The floor is the part a reader is most likely to drop. This control keeps the
success-rate query and removes the `and on()` clause, then runs the same
under-one-request series:

```yaml
groups:
  - name: catalog-canary-gate-without-floor
    rules:
      - record: catalog:canary_success_rate_no_floor
        expr: |
          1 - (
            (sum(rate(http_requests_total{handler!="metrics",code=~"5..",namespace="bookstore",rollouts_pod_template_hash="5d4b7c9f6d"}[2m])) or vector(0))
            /
            sum(rate(http_requests_total{handler!="metrics",namespace="bookstore",rollouts_pod_template_hash="5d4b7c9f6d"}[2m]))
          )
```

```yaml
rule_files:
  - no-floor.rules.yaml
evaluation_interval: 1m
tests:
  - name: without the floor, a canary at 0.5 requests per second passes
    interval: 1m
    input_series:
      - series: 'http_requests_total{handler="books",code="200",namespace="bookstore",rollouts_pod_template_hash="5d4b7c9f6d"}'
        values: '0+30x20'
    promql_expr_test:
      - expr: catalog:canary_success_rate_no_floor
        eval_time: 10m
        exp_samples:
          - labels: 'catalog:canary_success_rate_no_floor'
            value: 1
```

```sh
promtool test rules no-floor.test.yaml
```

<!-- gate: output -->
```text
  SUCCESS
```

Without the floor, a canary that serves half a request per second with no errors
reads 1 and passes. The floor is what fails it.

### 3. Apply the Rollout: watch a canary with traffic promote

The lab did not run this step. The comments below give the expected results, and
none of them is captured output.

```sh
kubectl apply -f examples/bookstore/argocd/rollouts/analysistemplate-success-rate.yaml
kubectl apply -f examples/bookstore/argocd/rollouts/analysistemplate-latency.yaml
kubectl apply -f examples/bookstore/argocd/rollouts/catalog-rollout.yaml

# First apply = the initial revision (canary steps are SKIPPED on the very
# first rollout — there is no "stable" to canary against yet). It comes up at
# `replicas: 4`, all restricted-admitted:
kubectl get rollout catalog -n bookstore
kubectl get pods -n bookstore -l app=catalog --show-labels   # 4/4 Running (PSA restricted OK)
```

A canary needs traffic during analysis, or the gate fails closed (see the
next section). The load generator is a complete Pod with the baseline, so it
can run in the restricted namespace. Its image is pinned by digest, with the
tag in a comment:

```sh
kubectl apply -f - <<'EOF'
apiVersion: v1
kind: ServiceAccount
metadata:
  name: loadgen
  namespace: bookstore
automountServiceAccountToken: false
---
apiVersion: v1
kind: Pod
metadata:
  name: loadgen
  namespace: bookstore
  labels:
    app: loadgen
spec:
  serviceAccountName: loadgen
  automountServiceAccountToken: false
  restartPolicy: Never
  securityContext:
    runAsNonRoot: true
    runAsUser: 65534
    runAsGroup: 65534
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: loadgen
      image: curlimages/curl@sha256:d9b4541e214bcd85196d6e92e2753ac6d0ea699f0af5741f8c6cccbfcf00ef4b  # curlimages/curl:8.10.1
      command: ["sh", "-c", "while true; do curl -s -o /dev/null http://catalog.bookstore.svc.cluster.local/books; done"]
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
      resources:
        requests:
          cpu: 50m
          memory: 32Mi
        limits:
          cpu: 200m
          memory: 64Mi
      volumeMounts:
        - name: tmp
          mountPath: /tmp
  volumes:
    - name: tmp
      emptyDir: {}
EOF
```

Now trigger a **real canary** with a new image reference. A new tag is a new
Pod template, so the Rollout starts the canary steps. The bytes are the same as
the stable image, so healthy metrics should promote it. In production CI pushes
a new **digest** instead ([ch.03](03-cicd-pipeline.md)), and the change reaches the
cluster through Git ([ch.04](04-gitops-argocd.md)), once the project allows the kind:

```sh
docker tag bookstore/catalog:dev bookstore/catalog:canary
kind load docker-image bookstore/catalog:canary --name bookstore

kubectl patch rollout catalog -n bookstore --type=json \
  -p='[{"op":"replace","path":"/spec/template/spec/containers/0/image","value":"bookstore/catalog:canary"}]'

#  10% → pause 60s → 25% → pause 60s → ANALYSIS (success-rate ≥0.95 &&
#  p95 ≤0.5s, sampled 5x/20s, canary Pods only) → 50% → pause → 100% promote.
timeout 300 kubectl get rollout catalog -n bookstore -w
kubectl get analysisrun -n bookstore                 # Successful
kubectl delete pod loadgen -n bookstore              # stop the load
```

### 4. A canary with no traffic fails closed, and rolls back

This is the security property the gate exists for. Start a canary and send it
nothing. A naive gate passes on silence. This one fails.

The lab did not run this step with Prometheus, so the results below are
expected rather than captured. The offline test in step 2b checks the query's
value on silence: 0 for the success rate, which fails, and 1000 for the
latency, which fails too. Section 4b runs the same sequence with a stand-in
metric and shows a real abort.

```sh
kubectl patch rollout catalog -n bookstore --type=json \
  -p='[{"op":"add","path":"/spec/template/metadata/annotations","value":{"example.bookstore/trial":"silent"}}]'
# A new annotation is a new pod template, so the Rollout starts a canary with
# the same image. The loadgen Pod is gone, so the Service sees no traffic.

timeout 400 kubectl get rollout catalog -n bookstore -w
kubectl get analysisrun -n bookstore                 # Failed
kubectl get replicaset -n bookstore -l app=catalog   # canary scaled to 0
```

The sequence: the canary takes 10% and pauses, then 25% and pauses. At
analysis, every measurement reads 0 because the canary served no requests. The
success check is false, each measurement counts as a failure, and once failures
exceed `failureLimit` the AnalysisRun fails. The Rollout aborts, the canary
ReplicaSet goes to zero, and the stable ReplicaSet keeps 100% of its replicas.
Nobody ran `kubectl rollout undo`.

To see the latency gate fail the same way, saturate the catalog with a load
tool running about 200 concurrent clients. The canary's p95 then breaks the
0.5 s threshold, and the AnalysisRun fails. This lab does not capture that run.
It is the same mechanism with a different query.

### 4b. The abort, captured with a stand-in metric

Prometheus was not installed in the lab, so this section replaces the metric and
keeps everything else: the shipped Rollout, its steps and its failure limit. A
busybox web server serves the two numbers the real queries return for a canary
that served no traffic, a success rate of 0 and a p95 of 1000 seconds (step 2b).
Its Pod carries the baseline, and its image is pinned by digest with the tag in
a comment:

```sh
kubectl apply -f - <<'EOF'
apiVersion: v1
kind: ServiceAccount
metadata:
  name: stand-in-metrics
  namespace: bookstore
automountServiceAccountToken: false
---
apiVersion: v1
kind: ConfigMap
metadata:
  name: stand-in-metrics
  namespace: bookstore
data:
  success-rate.json: '{"value": 0}'
  latency-p95.json: '{"value": 1000}'
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: stand-in-metrics
  namespace: bookstore
spec:
  replicas: 1
  selector:
    matchLabels:
      app: stand-in-metrics
  template:
    metadata:
      labels:
        app: stand-in-metrics
    spec:
      serviceAccountName: stand-in-metrics
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65534
        runAsGroup: 65534
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: httpd
          image: busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662  # busybox:1.36
          command: ["httpd", "-f", "-p", "8080", "-h", "/www"]
          ports:
            - containerPort: 8080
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
              cpu: 50m
              memory: 32Mi
          volumeMounts:
            - name: data
              mountPath: /www
              readOnly: true
            - name: tmp
              mountPath: /tmp
      volumes:
        - name: data
          configMap:
            name: stand-in-metrics
        - name: tmp
          emptyDir: {}
---
apiVersion: v1
kind: Service
metadata:
  name: stand-in-metrics
  namespace: bookstore
spec:
  selector:
    app: stand-in-metrics
  ports:
    - port: 8080
      targetPort: 8080
EOF
```

Then two AnalysisTemplates with the shipped names, which the Rollout's analysis
step already references. They read those numbers with the web provider. Apply
them in place of the two shipped templates:

```sh
kubectl apply -f - <<'EOF'
apiVersion: argoproj.io/v1alpha1
kind: AnalysisTemplate
metadata:
  name: catalog-success-rate
  namespace: bookstore
spec:
  args:
    - name: service-name
    - name: namespace
    - name: canary-hash
  metrics:
    - name: catalog-success-rate
      interval: 20s
      count: 5
      successCondition: result >= 0.95
      failureLimit: 3
      provider:
        web:
          url: http://stand-in-metrics.bookstore.svc.cluster.local:8080/success-rate.json
          jsonPath: "{$.value}"
---
apiVersion: argoproj.io/v1alpha1
kind: AnalysisTemplate
metadata:
  name: catalog-latency-p95
  namespace: bookstore
spec:
  args:
    - name: service-name
    - name: namespace
    - name: canary-hash
  metrics:
    - name: catalog-latency-p95
      interval: 20s
      count: 5
      successCondition: result <= 0.5
      failureLimit: 3
      provider:
        web:
          url: http://stand-in-metrics.bookstore.svc.cluster.local:8080/latency-p95.json
          jsonPath: "{$.value}"
EOF
```

The stand-in proves the rollout mechanics, not the PromQL. Apply the Rollout
and wait for the first revision, which skips the canary steps because there is
no stable revision to compare with. If you did not apply Redis in step 2, the
wait times out. The Pods stay `Running` and never become Ready, because
catalog's `/readyz` logs `redis not ready`. The lab hit this on its first try:

```sh
kubectl apply -f examples/bookstore/argocd/rollouts/catalog-rollout.yaml
kubectl wait --for=jsonpath='{.status.phase}'=Healthy rollout/catalog -n bookstore --timeout=420s
```

<!-- gate: output -->
```text
error: timed out waiting for the condition on rollouts/catalog
```

With Redis applied, the same wait succeeds, and all four Pods were admitted
under `enforce: restricted`:

<!-- gate: output -->
```text
rollout.argoproj.io/catalog condition met
# ...
NAME                       READY   STATUS    RESTARTS   AGE
catalog-77b54754cc-64959   1/1     Running   0          7m47s
catalog-77b54754cc-g4wjg   1/1     Running   0          7m47s
catalog-77b54754cc-mt7v9   1/1     Running   0          7m47s
catalog-77b54754cc-q9k2c   1/1     Running   0          7m47s
```

Now start a canary that gets no traffic. A new annotation is a new pod
template. At analysis the stand-in answers 0, the success check is false, and
the AnalysisRun fails:

```sh
kubectl patch rollout catalog -n bookstore --type=json \
  -p='[{"op":"add","path":"/spec/template/metadata/annotations","value":{"example.bookstore/trial":"silent"}}]'
kubectl wait --for=jsonpath='{.status.phase}'=Degraded rollout/catalog -n bookstore --timeout=480s
kubectl get rollout catalog -n bookstore -o jsonpath='{.status.phase}{"\n"}{.status.message}{"\n"}'
kubectl get analysisrun -n bookstore
```

<!-- gate: output -->
```text
rollout.argoproj.io/catalog patched
```

<!-- gate: output -->
```text
rollout.argoproj.io/catalog condition met
```

<!-- gate: output -->
```text
Degraded
RolloutAborted: Rollout aborted update to revision 2: Step-based analysis phase error/failed: Metric "catalog-success-rate" assessed Failed due to failed (4) > failureLimit (3)
```

<!-- gate: output -->
```text
NAME                     STATUS   AGE
catalog-7c6df5d49c-2-4   Failed   62s
```

The Rollout is `Degraded` with the reason in its status: the metric assessed
`Failed` four times, past the `failureLimit` of three, so the update was
aborted. Nobody ran `kubectl rollout undo`. Look at the ReplicaSets:

```sh
kubectl get replicaset -n bookstore -l app=catalog
```

<!-- gate: output -->
```text
NAME                 DESIRED   CURRENT   READY   AGE
catalog-77b54754cc   4         4         3       11m
catalog-7c6df5d49c   1         1         1       3m20s
```

That listing was taken while the canary ReplicaSet was still scaling down. The
same listing a minute later shows it at zero, and the stable ReplicaSet
holding all four ready replicas:

<!-- gate: output -->
```text
NAME                 DESIRED   CURRENT   READY   AGE
catalog-77b54754cc   4         4         4       12m
catalog-7c6df5d49c   0         0         0       4m33s
```

A Rollout left `Degraded` has not promoted the new template. To try again, fix
the cause and change the pod template once more.

### CRD-intrinsic dry-run (documented, like every prior CRD object)

On a cluster **without** the Argo Rollouts controller, the client dry run
prints an error. The lab captured it after it had removed the CRDs again:

```sh
kubectl apply --dry-run=client -f examples/bookstore/argocd/rollouts/catalog-rollout.yaml 2>&1 | head -n 2
kubectl apply --dry-run=client -f examples/bookstore/argocd/rollouts/analysistemplate-success-rate.yaml 2>&1 | head -n 2
```

<!-- gate: output -->
```text
error: resource mapping not found for name: "catalog" namespace: "bookstore" from "examples/bookstore/argocd/rollouts/catalog-rollout.yaml": no matches for kind "Rollout" in version "argoproj.io/v1alpha1"
ensure CRDs are installed first
```

<!-- gate: output -->
```text
error: resource mapping not found for name: "catalog-success-rate" namespace: "bookstore" from "examples/bookstore/argocd/rollouts/analysistemplate-success-rate.yaml": no matches for kind "AnalysisTemplate" in version "argoproj.io/v1alpha1"
ensure CRDs are installed first
```

**Expected and correct**, as [ch.01](01-packaging-helm.md) explains for every
CRD-backed object: the manifests are schema-correct, and the CRDs must exist
first (step 1). With the CRDs installed, a server dry run validates the
shipped files against their schemas. The lab ran it on the two templates and
the Rollout, with the namespace swapped for its own:

```sh
kubectl apply --dry-run=server -f examples/bookstore/argocd/rollouts/analysistemplate-success-rate.yaml
kubectl apply --dry-run=server -f examples/bookstore/argocd/rollouts/analysistemplate-latency.yaml
kubectl apply --dry-run=server -f examples/bookstore/argocd/rollouts/catalog-rollout.yaml
```

<!-- gate: output -->
```text
analysistemplate.argoproj.io/catalog-success-rate created (server dry run)
analysistemplate.argoproj.io/catalog-latency-p95 created (server dry run)
rollout.argoproj.io/catalog created (server dry run)
```

Clean up:

```sh
kubectl delete -f examples/bookstore/argocd/rollouts/
helm uninstall argo-rollouts -n argo-rollouts
helm uninstall kube-prometheus-stack -n monitoring
kind delete cluster --name bookstore
```

On a cluster you keep, `helm uninstall` leaves the five Rollouts CRDs behind,
because the chart marks them to be kept. The lab deleted them by name after it
removed the namespace, and checked that nothing was left:

```sh
kubectl delete crd analysisruns.argoproj.io analysistemplates.argoproj.io \
  clusteranalysistemplates.argoproj.io experiments.argoproj.io rollouts.argoproj.io
kubectl get crd | grep -c argoproj
kubectl get clusterrole,clusterrolebinding | grep -c argo-rollouts
```

<!-- gate: output -->
```text
0
# ...
0
```

### 5. Moving a service that is not on Kubernetes yet

**Tier A (kind).** Run this only against a cluster and a Docker host you own.

Most services do not start in a cluster. The strangler pattern moves one out
of an old system a piece at a time: a facade sends most requests to the old
side at first, then shifts a growing share to the new one until the old side
takes none and can be switched off. Fowler wrote it up on 22 August 2024 as
the [strangler fig application](https://martinfowler.com/bliki/StranglerFigApplication.html),
and the [Azure Architecture Center](https://learn.microsoft.com/en-us/azure/architecture/patterns/strangler-fig)
describes the same facade and shift. Here the facade is a weighted route.

This part runs the pattern with stand-ins. The VM is a plain container on the
kind Docker network, running the catalog image with its settings in one env
file. The state that stays behind is a Valkey container beside it. The facade
is Traefik with the Gateway API, the controller set up in
[02.05](../02-networking/05-gateway-api.md) at chart 42.2.0 with the v1.7.0
standard CRDs. [02.04](../02-networking/04-ingress.md) covers the Ingress API
that Gateway API succeeds. Draining the old side is the subject of
[06.05](../06-production-readiness/05-reliability-and-disruptions.md), and the
NetworkPolicy rules come from [02.06](../02-networking/06-network-policies.md).
The Traefik documentation now names Gateway API v1.7.0 as its standard
version (checked 2026-12-21), so this part uses that release.

The lab is [`07-05-migrate.sh`](../examples/security-lab/labs/07-05-migrate.sh).
Its recording is steps 10a to 10o, and the sections below say which step each
output came from. The script made its own kind cluster, `p07-05-mig`: one
control plane, kind v0.33.0, Kubernetes v1.37.0, with two restricted
namespaces, `p07-05-edge` for Traefik and `p07-05-app` for everything else
(`$NS` below). A GitHub-hosted runner ran it, and it exited 0 with
`checks failed: 0`. To run it yourself, work from `full-guide/` and run
`bash examples/security-lab/labs/07-05-migrate.sh`. It refuses to run if a
cluster of that name exists, and it refuses a remote Docker engine. On macOS
with Colima or Docker Desktop, set `TMPDIR` to a directory under your home
first, because the kind node mounts a file from it. The script holds the
manifests this part does not print, which are the namespaces, the other
NetworkPolicies, the client Pod and the Traefik values. What did not run is
listed at the end of this part, under "Cited, not run".

Step 10a checks each tool against its published SHA-256 before the cluster is
made. The first two checks read:

<!-- gate: output -->
```text
kind v0.33.0: sha256 aee6151561422756... matches the pin and the published value
kubectl v1.37.2: sha256 c04487523e7aa7d1... matches the pin and the published value
```

Step 10b makes the cluster and reports what it serves:

```bash
kubectl get nodes
kubectl version -o json | jq -r '.serverVersion.gitVersion'
```

<!-- gate: output -->
```text
NAME                       STATUS   ROLES           AGE   VERSION
p07-05-mig-control-plane   Ready    control-plane   21s   v1.37.0
# ...
v1.37.0
```

#### What the service has to do before it moves

A service can move only if it already behaves the way a Pod expects. Four
properties matter here, and each has a source in the twelve-factor app:

- Config comes from the environment
  ([III, config](https://12factor.net/config)).
- Logs go to stdout as an event stream
  ([XI, logs](https://12factor.net/logs)).
- The process exits cleanly on SIGTERM
  ([IX, disposability](https://12factor.net/disposability)).
- It answers health endpoints, as
  [01.02](../01-core-workloads/02-health-and-lifecycle.md) explains for Pods.

Step 10c starts the stand-ins on the kind network. The state is Valkey 9.2.2
with protected mode off, because the catalog's Redis client sets no password.
That is acceptable here only because the container is on the kind network and
publishes no port. Valkey's
[security page](https://valkey.io/topics/security/) says that with the default
configuration and no password it answers only on loopback. The VM stand-in is
the catalog image with its settings in one env file (`PORT`, `LOG_LEVEL` and
`REDIS_ADDR`, set to the state's address). The lab prints the names without
their values:

```bash
docker run -d --name p07-05-state --network kind --user 999:1000 \
  --read-only --tmpfs /data --cap-drop ALL --security-opt no-new-privileges \
  "$VALKEY" --save '' --appendonly no --protected-mode no | cut -c1-12
cut -d= -f1 vm.env
docker run -d --name p07-05-vm --network kind --env-file vm.env \
  --user 65532:65532 --read-only --cap-drop ALL \
  --security-opt no-new-privileges --memory 64m "$IMG" | cut -c1-12
```

<!-- gate: output -->
```text
a71d269fecf0
# ...
PORT
LOG_LEVEL
REDIS_ADDR
# ...
4c516af9b143
```

A client on the kind network asks the VM for its health and readiness, as the
Pods will later. `vmcurl` is the lab's helper for a curl container on that
network, and `$VMIP` is the VM's address there:

```bash
vmcurl -s http://$VMIP:8080/healthz
vmcurl -s http://$VMIP:8080/readyz
docker logs p07-05-vm | jq -r '.msg'
```

<!-- gate: output -->
```text
{"status":"ok"}
# ...
{"status":"ready"}
# ...
DB_DSN unset; serving in-memory sample books
redis cache configured
catalog listening
```

The VM logs one JSON object per line to stdout, and the last command reads
the message field.

Step 10d tests the stop path on purpose. This is a deliberate negative
control. A shell loop as PID 1 has no SIGTERM handler, so the kernel does not
deliver the signal to it, as
[pid_namespaces(7)](https://man7.org/linux/man-pages/man7/pid_namespaces.7.html)
explains. The
[Docker stop reference](https://docs.docker.com/reference/cli/docker/container/stop/)
sends SIGTERM first and SIGKILL after the timeout, and the
[Pod lifecycle page](https://kubernetes.io/docs/concepts/workloads/pods/pod-lifecycle/)
does the same for a Pod, with a default grace period of 30 seconds. So
`docker stop` waits out its timeout and then kills the loop:

```bash
docker run -d --name p07-05-legacy --user 65534:65534 --read-only \
  --cap-drop ALL --security-opt no-new-privileges "$BUSYBOX" \
  sh -c 'while true; do sleep 1; done' | cut -c1-12
t=$SECONDS; docker stop -t 3 p07-05-legacy; echo "docker stop took at least $((SECONDS-t)) s"
docker inspect -f 'exit code {{.State.ExitCode}}' p07-05-legacy
```

<!-- gate: output -->
```text
b020bb92f2d5
# ...
p07-05-legacy
docker stop took at least 3 s
# ...
exit code 137
```

The catalog handles the same signal. It stops within the second and exits 0:

```bash
docker run -d --name p07-05-probe --user 65532:65532 --read-only \
  --cap-drop ALL --security-opt no-new-privileges "$IMG" | cut -c1-12
sleep 1
t=$SECONDS; docker stop -t 3 p07-05-probe; echo "docker stop took at least $((SECONDS-t)) s"
docker inspect -f 'exit code {{.State.ExitCode}}' p07-05-probe
docker logs p07-05-probe | jq -r '.msg'
```

<!-- gate: output -->
```text
f33d34fdff69
# ...
p07-05-probe
docker stop took at least 0 s
# ...
exit code 0
# ...
DB_DSN unset; serving in-memory sample books
catalog listening
shutdown signal received
shutdown complete
```

What else changes on a real VM. None of these was run here. Each line names
the property it touches:

- Files on local disk: the new side cannot see them. Anything the service
  keeps there needs a home both sides reach, as the cache has below.
- A scheduled job on the host: it stays on the VM unless something else runs
  it, so moving the service does not move it.
- Host names or addresses in the config: config is what varies between
  deploys (III), so the new side needs its own values.
- A session in process memory: it stays on the side that holds it (see "The
  cutover, sessions and the database").
- A log file instead of stdout: the app now owns the log path, which XI says
  it should not.
- A start script that does not `exec` the process: the shell is PID 1 and
  ignores SIGTERM, as the 137 above showed (IX).

#### The VM behind the Gateway: a Service without a selector

A Service with no selector gets no EndpointSlice from the control plane. You
write the slice yourself, and the Service sends traffic to the addresses in
it. The
[Services page](https://kubernetes.io/docs/concepts/services-networking/service/#services-without-selectors)
lists "migrating a workload to Kubernetes" as a use of this, and the
[EndpointSlice page](https://kubernetes.io/docs/concepts/services-networking/endpoint-slices/)
sets the rules. The label `kubernetes.io/service-name` ties the slice to its
Service. Endpoint IPs cannot be loopback or link-local. A hand-written slice
should set `endpointslice.kubernetes.io/managed-by` to a value that names the
manual management, such as `cluster-admins`, and not `controller`. The
Endpoints API is deprecated since v1.33, so write the slice and not the
Endpoints object
([the deprecation post](https://kubernetes.io/blog/2025/04/24/endpoints-deprecation/)).

The Service and the slice, as step 10f applies them. The lab writes the VM's
address on the kind network. This page shows `192.0.2.10`, an address from the
documentation range, in its place:

```yaml
apiVersion: v1
kind: Service
metadata:
  name: catalog-vm
  namespace: p07-05-app
spec:
  # No selector: Kubernetes creates no EndpointSlice for this Service.
  ports:
    - name: http
      port: 8080
      targetPort: 8080
---
apiVersion: discovery.k8s.io/v1
kind: EndpointSlice
metadata:
  name: catalog-vm-1
  namespace: p07-05-app
  labels:
    kubernetes.io/service-name: catalog-vm
    endpointslice.kubernetes.io/managed-by: cluster-admins
addressType: IPv4
ports:
  - name: http
    appProtocol: http
    protocol: TCP
    port: 8080
endpoints:
  - addresses:
      - 192.0.2.10
    conditions:
      ready: true
```

The Gateway sits in the app namespace, and its listener takes routes from
that namespace only. Traefik, in the edge namespace, serves it. The route
sends `books.example.test` to the Service and has one backend, so all traffic
goes to the VM:

```yaml
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata:
  name: bookstore
  namespace: p07-05-app
spec:
  gatewayClassName: traefik
  listeners:
    - name: http
      port: 8000
      protocol: HTTP
      hostname: "*.example.test"
      allowedRoutes:
        namespaces:
          from: Same
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: catalog
  namespace: p07-05-app
spec:
  parentRefs:
    - name: bookstore
  hostnames:
    - books.example.test
  rules:
    - backendRefs:
        - name: catalog-vm
          port: 8080
          weight: 100
```

Step 10e had installed the Gateway API CRDs from the standard channel, the
two namespaces, Traefik and the default-deny policies. Two of its outputs
matter here, the CRD channel and the accepted GatewayClass:

```bash
kubectl get crd httproutes.gateway.networking.k8s.io \
  -o jsonpath='{.metadata.annotations.gateway\.networking\.k8s\.io/channel}{"\n"}'
kubectl get gatewayclass
```

<!-- gate: output -->
```text
standard
# ...
NAME      CONTROLLER                      ACCEPTED   AGE
traefik   traefik.io/gateway-controller   True       14s
```

The lab applies the three files, then lists the slice and the route's
conditions:

```bash
kubectl apply -f vm-service.yaml -f gw.yaml -f route.yaml
kubectl -n "$NS" get endpointslices -o custom-columns=\
'NAME:.metadata.name,'\
'SERVICE:.metadata.labels.kubernetes\.io/service-name,'\
'MANAGED-BY:.metadata.labels.endpointslice\.kubernetes\.io/managed-by,'\
'READY:.endpoints[*].conditions.ready'
kubectl -n "$NS" get httproute catalog -o jsonpath=\
'{range .status.parents[*].conditions[*]}'\
'{.type}={.status} ({.reason}){"\n"}{end}'
```

<!-- gate: output -->
```text
service/catalog-vm created
endpointslice.discovery.k8s.io/catalog-vm-1 created
gateway.gateway.networking.k8s.io/bookstore created
httproute.gateway.networking.k8s.io/catalog created
# ...
NAME           SERVICE      MANAGED-BY       READY
catalog-vm-1   catalog-vm   cluster-admins   true
# ...
Accepted=True (Accepted)
ResolvedRefs=True (ResolvedRefs)
```

Two lab helpers do the counting from here on. `load N PATH` sends N requests
from a client Pod through the Gateway and prints the status codes, counted.
`who` counts which side answered, from Traefik's JSON access log, whose
`ServiceAddr` field is the address the controller sent to. Twenty requests:

```bash
load 20 /books
who
```

<!-- gate: output -->
```text
     20 200
# ...
     20 VM
```

One access-log line shows what `who` reads. The lab shows the VM's address as
`<the VM address>`, because it belongs to the Docker network:

```bash
alog | tail -n 1 | jq -c '{RequestHost, RequestPath, DownstreamStatus,
  ServiceAddr: (.ServiceAddr | sub("^[0-9.]+"; "<the VM address>")),
  ServiceName: (.ServiceName | sub(".*-svc-"; "svc-"))}'
```

<!-- gate: output -->
```text
{"RequestHost":"books.example.test","RequestPath":"/books","DownstreamStatus":200,"ServiceAddr":"<the VM address>:8080","ServiceName":"svc-p07-05-app-catalog-vm-0@kubernetesgateway"}
# ...
check: the route resolved its references: ok
check: all 20 requests were answered by the VM: ok
```

The residual risk is that nothing in the cluster checks the VM. The slice
says `ready: true` because its author wrote it, and no probe stands behind
it. The lab did not stop the VM while it served traffic, so what a dead VM
looks like at the Gateway was not observed. The VM's firewall must also allow
the node network, and the slice is yours to update whenever the VM's address
changes.

#### The same service in the cluster, and its way back to the old state

The cluster copy is a Deployment of the same image, `bookstore/catalog:p07-05`,
built on the runner and loaded into the kind node with `kind load`. It uses
the same env names as the VM, and `REDIS_ADDR` points at the Valkey container
on the VM side. The state's address on the kind network is shown as
`192.0.2.11`. The Deployment carries the baseline, and its namespace is
`restricted`:

```yaml
apiVersion: v1
kind: ServiceAccount
metadata:
  name: catalog
  namespace: p07-05-app
automountServiceAccountToken: false
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: catalog
  namespace: p07-05-app
  labels:
    app: catalog
spec:
  replicas: 2
  selector:
    matchLabels:
      app: catalog
  template:
    metadata:
      labels:
        app: catalog
    spec:
      serviceAccountName: catalog
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65532
        runAsGroup: 65532
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: catalog
          image: bookstore/catalog:p07-05
          imagePullPolicy: Never # loaded into the node with kind load
          env:
            - name: PORT
              value: "8080"
            - name: LOG_LEVEL
              value: info
            - name: REDIS_ADDR
              value: "192.0.2.11:6379"
          ports:
            - containerPort: 8080
          readinessProbe:
            httpGet:
              path: /readyz
              port: 8080
            initialDelaySeconds: 30
            periodSeconds: 2
            failureThreshold: 2
          livenessProbe:
            httpGet:
              path: /healthz
              port: 8080
            periodSeconds: 10
          resources:
            requests:
              cpu: 20m
              memory: 16Mi
            limits:
              memory: 64Mi
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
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
  name: catalog
  namespace: p07-05-app
spec:
  selector:
    app: catalog
  ports:
    - name: http
      port: 8080
      targetPort: 8080
```

Step 10g denies egress on purpose. This is a deliberate failure. Step 10e had
already applied a default-deny egress policy to the catalog Pods, long before
the Pods exist. Applying it first matters. In an earlier local trial, the
Pods became Ready when the policy went in with the Deployment, because a
connection opened before the policy was programmed stayed allowed:

```yaml
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny-egress
  namespace: p07-05-app
spec:
  podSelector:
    matchLabels:
      app: catalog
  policyTypes:
    - Egress
```

With no egress rule, the catalog cannot reach the state:

```bash
kubectl -n "$NS" get networkpolicy
kubectl -n "$NS" get pods -l app=catalog
kubectl -n "$NS" get endpointslices -l kubernetes.io/service-name=catalog \
  -o jsonpath='ready endpoints: {.items[0].endpoints[*].conditions.ready}{"\n"}'
kubectl -n "$NS" logs -l app=catalog --tail=3 \
  | jq -r 'select(.level == "WARN") | .msg + ": " + .err' | sort -u
```

<!-- gate: output -->
```text
NAME                    POD-SELECTOR   AGE
allow-edge-to-catalog   app=catalog    63s
default-deny-egress     app=catalog    63s
default-deny-ingress    <none>         63s
# ...
NAME                       READY   STATUS    RESTARTS   AGE
catalog-6fc8dd5454-hnlbt   0/1     Running   0          45s
catalog-6fc8dd5454-hvf9f   0/1     Running   0          45s
# ...
ready endpoints: false false
# ...
readyz: redis not ready: context canceled
# ...
check: no catalog Pod is ready while its egress is denied: ok
```

Readiness is the guard here. A Pod that fails its probe is left out of the
Service's endpoint list, so the denied Pods never receive traffic.

The readiness probe waits 30 seconds before its first check, and that delay
is part of the test. On kindnet, a new Pod's first seconds are not filtered
by policy, and the catalog keeps the connection that its first check opens. A
probe that ran at once would pass and hide the denial. The 08.06 lab saw the
same thing: a probe connected through a policy that should have dropped it
(the `probe` comment in
[`labs/08-06.sh`](../examples/security-lab/labs/08-06.sh)). A reader on
another CNI may not need the delay.

Step 10h fixes the policy. One `ipBlock` for the state's address, on port
6379, opens egress to the Valkey container and nothing else:

```yaml
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-state-on-the-vm-side
  namespace: p07-05-app
spec:
  podSelector:
    matchLabels:
      app: catalog
  policyTypes:
    - Egress
  egress:
    - to:
        - ipBlock:
            cidr: 192.0.2.11/32
      ports:
        - port: 6379
```

The [NetworkPolicy page](https://kubernetes.io/docs/concepts/services-networking/network-policies/)
says `ipBlock` should name cluster-external addresses, and that whether a
Service IP is rewritten before or after policy is undefined. That is why the
lab reaches the Valkey container by its address, with no Service in between.

```bash
kubectl apply -f allow-state.yaml
kubectl -n "$NS" rollout status deploy/catalog --timeout=120s
```

<!-- gate: output -->
```text
networkpolicy.networking.k8s.io/allow-state-on-the-vm-side created
# ...
Waiting for deployment "catalog" rollout to finish: 0 of 2 updated replicas are available...
Waiting for deployment "catalog" rollout to finish: 1 of 2 updated replicas are available...
deployment "catalog" successfully rolled out
# ...
check: both catalog Pods are ready: ok
```

#### Moving the traffic: weights, a shared cache, a failure and the rollback

In a `backendRefs` list, a weight is not a percentage. A backend receives its
weight divided by the sum of all weights in the list. A weight of 0 means no
traffic, and an omitted weight counts as 1. The
[traffic-splitting guide](https://gateway-api.sigs.k8s.io/guides/traffic-splitting/)
and the [BackendRef source](https://github.com/kubernetes-sigs/gateway-api/blob/v1.7.0/apis/v1/shared_types.go)
say the same. Only the `rules` of the route change. At 90 and 10 they read:

```yaml
rules:
  - backendRefs:
      - name: catalog-vm
        port: 8080
        weight: 90
      - name: catalog
        port: 8080
        weight: 10
```

The lab applies the same route with other weights. The four states are:

| State | `catalog-vm` weight | `catalog` weight | Step |
|-------|---------------------|------------------|------|
| 90/10 | 90 | 10 | 10i |
| 50/50 | 50 | 50 | 10j |
| 0/100 | 0 | 100 | 10k |
| 100/0 | 100 | 0 | 10l (rollback) |

At 90/10, the lab sent 100 requests and counted the sides:

```bash
kubectl apply -f route.yaml
load 100 /books
who
```

<!-- gate: output -->
```text
httproute.gateway.networking.k8s.io/catalog configured
# ...
    100 200
# ...
     90 VM
     10 cluster
# ...
check: about 10 of 100 requests reached the cluster: ok
```

At 50/50 the counts were 50 and 50, and at 0/100 all 100 requests went to the
cluster:

<!-- gate: output -->
```text
     50 VM
     50 cluster
# ...
check: about 50 of 100 requests reached the cluster: ok
```

<!-- gate: output -->
```text
    100 cluster
# ...
check: all 100 requests reached the cluster: ok
check: none reached the VM: ok
```

These are counts of 100 requests under Traefik's weighted round robin. They
say what this controller did in this run. They are not a promise about other
controllers or other sample sizes.

At 50/50, one client sent ten requests in a row. It did not stick to one side:

```bash
load 10 /books
side | tr '\n' ' '; echo
```

<!-- gate: output -->
```text
VM cluster VM cluster VM cluster VM cluster VM cluster 
# ...
check: one client reached both sides: ok
```

So anything the old side kept in memory is invisible to the new side. The
last part of this section comes back to that.

The two sides also share state. The lab deleted the cache entry, then sent
four requests. The first side to answer wrote the entry (MISS), and the other
side read it (HIT):

```bash
docker exec p07-05-state valkey-cli del catalog:books
xcache 4
side | tr '\n' ' '; echo
docker exec p07-05-state valkey-cli ttl catalog:books \
  | awk '{print ($1 > 0 && $1 <= 30) ? "one entry in the shared Valkey, with a TTL of 30 seconds or less" : "unexpected TTL " $1}'
```

<!-- gate: output -->
```text
1
# ...
MISS HIT HIT HIT 
# ...
VM cluster VM cluster 
# ...
one entry in the shared Valkey, with a TTL of 30 seconds or less
```

This is the state-stays-put pattern. The compute moves between the two sides,
and the state does not. While both sides run, both read and write the same
store.

Step 10l is a deliberate failure. The lab sets the route back to 50/50 and
scales the cluster side to zero, so the route still sends it half the
traffic. The lab runs those two commands with their output discarded, so
only the requests are shown:

```bash
kubectl -n "$NS" scale deploy/catalog --replicas=0
load 40 /books
who
```

<!-- gate: output -->
```text
     20 200
     20 503
# ...
     20 VM
     20 no backend
# ...
check: with no ready Pod, half of the requests found no backend: ok
```

The 503s mean the controller had no ready endpoint to send half the traffic
to. The rollback is one route edit, to weights 100 and 0. The VM was still
there, so it answered all 40 requests, and no redeploy was needed:

```bash
kubectl apply -f route.yaml
load 40 /books
who
```

<!-- gate: output -->
```text
httproute.gateway.networking.k8s.io/catalog configured
# ...
     40 200
# ...
     40 VM
# ...
check: after the rollback all 40 requests were answered by the VM: ok
```

The `trafficRouting` bullet under
[How it works under the hood](#how-it-works-under-the-hood) names the Gateway
API as one place where Argo Rollouts can drive weights from steps and
analysis. This part is the manual version. Nothing here ran Argo Rollouts'
Gateway API support.

The lab then scaled the Deployment back to two and measured what the whole
arrangement costs, in step 10m: the VM, its state, Traefik and two catalog
Pods:

```bash
docker stats --no-stream --format \
  'table {{.Name}}\t{{.MemUsage}}\t{{.CPUPerc}}' "$CP" p07-05-state p07-05-vm
docker exec "$CP" crictl stats -o json | jq -r \
  '"working set of every container in the node: \([.stats[].memory.workingSetBytes.value | tonumber] | add / 1048576 | floor) MiB"'
docker exec "$CP" crictl stats -o json | jq -r '.stats[]
  | select(.attributes.labels["io.kubernetes.pod.namespace"] | startswith("p07-05"))
  | "\(.attributes.labels["io.kubernetes.pod.namespace"]) \(.attributes.metadata.name) \(.memory.workingSetBytes.value | tonumber / 1048576 | floor) MiB"' | sort
cat /proc/pressure/memory 2>/dev/null || echo 'no /proc/pressure/memory on this host'
```

<!-- gate: output -->
```text
NAME                       MEM USAGE / LIMIT     CPU %
p07-05-mig-control-plane   901.4MiB / 15.61GiB   17.47%
p07-05-state               8.051MiB / 15.61GiB   0.17%
p07-05-vm                  3.328MiB / 64MiB      0.00%
# ...
working set of every container in the node: 683 MiB
# ...
p07-05-app catalog 2 MiB
p07-05-app catalog 2 MiB
p07-05-app curl 0 MiB
p07-05-edge traefik 26 MiB
# ...
some avg10=0.00 avg60=0.00 avg300=0.00 total=9
full avg10=0.00 avg60=0.00 avg300=0.00 total=6
```

The footprint is small. The three containers held about 0.9 GiB, Traefik's
working set was 26 MiB, and each catalog Pod's was 2 MiB. The memory pressure
averages on the runner read 0.00.

#### The cutover, sessions and the database

The cutover is step 10n. The lab sets the route to 0 and 100, then to one
backend, and deletes the VM's Service:

```yaml
rules:
  - backendRefs:
      - name: catalog
        port: 8080
```

```bash
kubectl apply -f route-final.yaml
kubectl -n "$NS" delete service catalog-vm
kubectl -n "$NS" get endpointslices -o custom-columns=\
'NAME:.metadata.name,SERVICE:.metadata.labels.kubernetes\.io/service-name'
```

<!-- gate: output -->
```text
httproute.gateway.networking.k8s.io/catalog configured
# ...
service "catalog-vm" deleted from p07-05-app namespace
# ...
NAME            SERVICE
catalog-pdqzh   catalog
catalog-vm-1    catalog-vm
```

Deleting the Service did not delete the hand-written slice. The
`catalog-vm-1` slice was still listed, so the lab deleted it by name. Then it
stopped the VM and checked its exit code and log:

```bash
kubectl -n "$NS" delete endpointslice catalog-vm-1
docker stop -t 10 p07-05-vm
docker inspect -f 'exit code {{.State.ExitCode}}' p07-05-vm
docker logs p07-05-vm | jq -r '.msg' | tail -n 2
load 20 /books
```

<!-- gate: output -->
```text
endpointslice.discovery.k8s.io "catalog-vm-1" deleted from p07-05-app namespace
# ...
p07-05-vm
# ...
exit code 0
# ...
shutdown signal received
shutdown complete
# ...
     20 200
# ...
check: every request after the cutover was answered: ok
```

Step 10o checks the API and removes the containers, the cluster and the
image:

<!-- gate: output -->
```text
check: the API answers: ok
checks failed: 0
the lab ran for 3 minutes
```

```bash
docker rm -f p07-05-vm p07-05-state
kind delete cluster --name "$CLUSTER"
docker rmi "$IMG"
```

The sessions and the database below are text only, and were not run.

Sessions. A session held in one process's memory is lost when the next request
lands on the other side. The lab showed the alternation, not a session.
Options, cheapest first: move the session into the shared store before
traffic moves (Valkey, here); make the session a signed cookie; or use
stickiness. Do not plan on HTTPRoute `sessionPersistence`. It is in the
experimental channel only, and in v1.7.0 its comment reads "Deprecated: use
the Backend resource for session persistence (GEP-4894)"
([httproute_types.go](https://github.com/kubernetes-sigs/gateway-api/blob/v1.7.0/apis/v1/httproute_types.go)).
Traefik's behaviour for it was not tested.

The database. The state stays where it is while the compute moves, as the
cache did. Two writers are the risk, so one side writes at a time. The schema
change the new version needs goes first and must be backward compatible.
The [rollback playbook, 15.07](../15-day-to-day-production-ops/07-rollback-playbook.md),
explains that expand-contract shape. Moving the database itself is a separate
cutover with its own rollback. No database was moved here. Only the shared
cache was shared.

#### Cited, not run

The lab did not run these. Each is stated and cited, not shown:

- **A real VM or a systemd unit.** A container stands in for the VM. Its
  PID 1 is the catalog, so what a start script or an init system does with
  SIGTERM was not tested. The
  [pid_namespaces(7) page](https://man7.org/linux/man-pages/man7/pid_namespaces.7.html)
  is the source for the PID 1 rule shown above.
- **Moving a database.** Only the Valkey cache was shared. See the database
  paragraph above.
- **Session stickiness and `sessionPersistence`.** Traefik's weighted round
  robin alternated one client between the sides, which the lab showed. The
  HTTPRoute field is cited to the
  [v1.7.0 source](https://github.com/kubernetes-sigs/gateway-api/blob/v1.7.0/apis/v1/httproute_types.go)
  and was not applied.
- **A second Gateway implementation.** [02.08](../02-networking/08-grpc-streaming-and-gateway-resilience.md)
  runs Envoy Gateway. This lab used Traefik only, so the counts above say
  nothing about how another controller splits traffic.
- **TLS to the VM.** The listener is plain HTTP on port 8000, and the
  Gateway reaches the VM over plain HTTP on port 8080.
- **A health check on the hand-written endpoint.** The slice's `ready: true`
  is a statement by its author, and the
  [EndpointSlice page](https://kubernetes.io/docs/concepts/services-networking/endpoint-slices/)
  defines `ready` as serving and not terminating. Nothing in the lab probed
  the VM's address from the Gateway's side.
- **A cloud load balancer in front.** Traefik's Service was a ClusterIP, and
  the requests came from a client Pod inside the cluster.

## How it works under the hood

- **The `Rollout` replaces the Deployment; the controller owns the
  ReplicaSets.** A `Rollout` is reconciled by the argo-rollouts controller
  exactly as a Deployment is by the Deployment controller, but instead of one
  RollingUpdate it executes `strategy.canary.steps`. It maintains a **stable
  ReplicaSet** and a **canary ReplicaSet** of the new pod-template hash, and
  at each `setWeight: N` scales the canary toward `N%` of `spec.replicas`
  (`maxSurge`/`maxUnavailable` bound the churn, like a Deployment). `pause`
  halts until a duration elapses (or, with no duration, until a human
  `promote`s).
- **Replica-based vs traffic-routed canary.** Without `trafficRouting`, the
  *traffic* split is the *endpoint* split: the shared `catalog` Service (40-)
  selects `app: catalog`, so it load-balances over stable+canary Pods and
  ~`N%` of Pods ⇒ ~`N%` of requests (kube-proxy is per-connection, so it's
  approximate: exactly Part 01 ch.08's manual-canary math, now automated).
  With a mesh/Ingress (`trafficRouting:` + a canary/stable Service pair) the
  controller programs **exact** percentage weights independent of replica
  counts. The Bookstore stays mesh-free for a self-contained lab; the
  `trafficRouting` knob is where Istio, the Gateway API, SMI or an
  Ingress controller would plug in.
- **AnalysisTemplate → AnalysisRun.** A canary `analysis` step instantiates
  the referenced `AnalysisTemplate`s into a live **`AnalysisRun`**. Each
  `metric` runs its provider query every `interval`, `count` times; the
  measurement is `result` (`result[0]` = the first/only scalar). It is
  **Successful** while `successCondition` holds; a measurement that violates
  it counts toward `failureLimit`; once failures exceed `failureLimit` the
  AnalysisRun is **Failed**.
- **Automated rollback is the controller's reaction to a Failed run.** When
  the AnalysisRun fails, the Rollout enters **Aborted**: the controller scales
  the **canary ReplicaSet to 0** and the **stable ReplicaSet back to 100%**.
  The new version is removed *before* it ever reached full traffic, with **no
  `kubectl rollout undo`** and no human. (`abortScaleDownDelaySeconds` can keep
  the canary briefly for forensics.) This is the property RollingUpdate
  structurally cannot provide: its progress is unconditional.
- **The Prometheus queries are the Part 06 ch.01 RED queries, fail-closed and
  filtered to the canary.** success-rate = `1 − rate(5xx)/rate(all)` over
  `http_requests_total{handler,code}` (`handler!="metrics"` excludes the
  deliberately-uninstrumented `/metrics` endpoint in `app/catalog/main.go`); p95
  = `histogram_quantile(0.95, sum by (le) (rate(..._bucket[2m])))` over the
  duration histogram. Two changes make them safe to gate on. First, each query
  is restricted to `rollouts_pod_template_hash="{{args.canary-hash}}"`, the
  canary's own Pods. The hash is a Rollout argument, `valueFrom:
  podTemplateHashValue: Latest`, and the catalog ServiceMonitor copies the Pod
  label onto each series with `podTargetLabels`. Without that filter, stable
  traffic dilutes a failing canary: at 10% weight, a canary whose requests all
  fail still reads about 90% success overall, below the threshold, but a canary
  that fails half its requests reads about 95%, and that passes. Second, the
  query fails closed. The `and on()` clause demands at least one request per
  second, and `or on() vector(0)` (`vector(1000)` for latency) turns an empty
  result into a value that breaks the threshold. A query that returns nothing
  would otherwise leave the gate with nothing to judge.
- **The controller is a privileged system.** The chart's default,
  `clusterInstall: true`, creates a cluster controller role, which its own
  values comment says requires cluster RBAC. Set `clusterInstall: false` to run
  it in namespaced mode, which needs no cluster RBAC. The controller also makes
  outbound calls on the analysis's behalf. The Prometheus provider calls the
  address in the template, and the web provider calls the URL in the template.
  Whoever can write an AnalysisTemplate therefore chooses where the controller
  connects, and the template is as sensitive as the Rollout it gates.
- **GitOps + progressive delivery compose, once the project allows the kind.**
  Argo CD ([ch.04](04-gitops-argocd.md)) can sync `Rollout` and `AnalysisTemplate`
  objects from Git like any manifest, and it ships a health check for `Rollout`
  (Progressing during a canary, Healthy when promoted, Degraded when aborted).
  The `bookstore` project in ch.04 lists no Argo kinds, so Argo CD refuses to
  sync these objects. Adding `argoproj.io` `Rollout` and `AnalysisTemplate` to
  the project's `namespaceResourceWhitelist` would let it, and it would widen the
  tenant's fence, because an analysis template chooses where the controller
  connects. That change needs the review ch.04 gives the AppProject. This guide
  makes neither change, and it does not build the overlay that replaces the
  catalog Deployment with the Rollout, so the Rollout is applied by hand here. A
  production setup needs both before the Git-to-cluster loop covers the canary.
- **Flagger: the alternative, and the contrast.** **Flagger** is a separate
  operator that drives a canary by **mutating a standard Deployment + a
  service mesh** (Istio/Linkerd/App Mesh/Gateway API or an Ingress
  controller), and it does **not**
  introduce a new workload CRD; it reads the mesh's metrics and shifts mesh
  weights, promoting/rolling-back on Prometheus checks just like Rollouts.
  Trade-off: Flagger **requires a mesh/ingress** (its traffic primitive) but
  keeps your Deployment; Argo Rollouts **replaces the Deployment with a
  `Rollout`** but needs **no mesh** for a basic canary (replica-based, as
  here) and integrates natively with Argo CD. The Bookstore uses Rollouts
  precisely because it stays mesh-free and can be managed from Git; Flagger is the right
  call when a mesh already exists and you don't want a workload-type change.
  (Service mesh itself is out of scope per the guide, introduced
  conceptually only, here and in Part 02 ch.02.)

## Production notes

> **In production: a RollingUpdate is not a release strategy.** Default
> user-facing services to a **metric-gated canary** (or blue-green for
> stateless cutover). RollingUpdate has no notion of "is the new version
> actually good." It always finishes. The catalog Rollout's
> success-rate + p95 gate with automatic rollback is the minimum bar for a
> service users depend on.

> **In production: the gate is only as good as the metrics and the traffic.**
> An analysis over a canary with no traffic, unbounded-cardinality labels, or
> a query that can return nothing is theater. The queries in this chapter fail
> closed and filter to the canary's Pods; keep both properties when you adapt
> them. Drive representative load during analysis (or rely on real production
> traffic at a small weight), query **bounded RED signals** (the Part 06 ch.01
> discipline), and set `failureLimit`/`count`/`interval` so a transient blip
> doesn't abort but a real regression does. Add a `pause: {}` (indefinite) step
> for a human gate before 100% on the riskiest services.

> **In production: an AnalysisTemplate is code with network reach.** The
> controller calls the metric endpoint a template names, and a web provider
> calls its URL, so whoever can write a template chooses where the controller
> connects. Keep templates in Git behind review ([ch.04](04-gitops-argocd.md)),
> restrict who can create or edit them with RBAC
> ([Part 05 ch.01](../05-security/01-authn-authz-rbac.md)), and keep the
> Rollout's image a signed digest from CI ([ch.03](03-cicd-pipeline.md)) that
> admission verifies ([Part 05 ch.03](../05-security/03-supply-chain.md)). A
> canary that skips signature verification is a hole, however well it measures.

> **In production: decide who owns `.spec.replicas`: Rollout, HPA, or KEDA;
> never two.** A `Rollout` manages its ReplicaSets' replicas. An HPA/KEDA must
> therefore target the **Rollout** (`scaleTargetRef`/`workloadRef`
> `{apiVersion: argoproj.io/v1alpha1, kind: Rollout}`), **not** a Deployment;
> Argo Rollouts is HPA-aware and reconciles the two. Pointing the old
> `82-` HPA at a `Deployment/catalog` that the Rollout replaced **orphans the
> autoscaler** (the exact KEDA-owns-replicas / canary-orphans-HPA failure from
> Part 06 ch.04 & [ch.02](02-packaging-kustomize.md), and the `ignoreDifferences`
> rule in [ch.04](04-gitops-argocd.md)). This chapter's Rollout **owns
> replicas** (the HPA is out); to keep autoscaling, retarget the HPA at the
> Rollout: one owner, always.

> **In production: pair progressive delivery with GitOps, and keep rollback
> declarative.** The `Rollout` lives in Git; Argo CD syncs it once the project allows the kind; promotion is
> the canary completing (or a human `promote`); rollback is the analysis
> failing **or** `git revert` of the image bump ([ch.04](04-gitops-argocd.md)).
> Don't drive prod rollouts with imperative `kubectl patch` or
> `kubectl argo rollouts` as the source of truth, which re-introduces the
> un-auditable state ch.04 eliminated.

> **In production (managed: EKS/GKE/AKS):** Argo Rollouts and Flagger run
> identically on managed clusters; the only variable is the **traffic
> provider**: a cloud load balancer / mesh (AWS ALB, Cloud Service Mesh on
> GKE, AGIC) for exact-weight routing, vs. the replica-based approximation used
> here. GKE clusters on the Istio add-on can follow Google's migration guide
> (v1.19 docs) at
> <https://docs.cloud.google.com/service-mesh/v1.19/docs/migrate-service-mesh>.
> The metric provider is portable (managed Prometheus speaks the same PromQL;
> Part 06 ch.01); your AnalysisTemplates move unchanged.

> **In production: keep the old side idle for a window after 100%.** The
> rollback in section 5 is a weight edit, and it works only while the old side
> still runs. Stop it after a window chosen in advance, not the moment the
> route reaches 100.

## Quick Reference

```sh
# Install (Helm, pinned: never releases/latest/download/<PINNED>.yaml)
kubectl create namespace argo-rollouts
kubectl label namespace argo-rollouts pod-security.kubernetes.io/enforce=restricted
helm install argo-rollouts oci://ghcr.io/argoproj/argo-helm/argo-rollouts@sha256:09afe23380ec7f804221fb31471e0225cd6328586df2cff4da6093da62aab1ed -n argo-rollouts --wait

# Drive a rollout (plain kubectl; the kubectl-argo-rollouts plugin is optional)
kubectl apply -f examples/bookstore/argocd/rollouts/        # AnalysisTemplates + Rollout
kubectl get rollout catalog -n bookstore -w
kubectl patch rollout catalog -n bookstore --type=json \
  -p='[{"op":"replace","path":"/spec/template/spec/containers/0/image","value":"bookstore/catalog:canary"}]'
kubectl get analysisrun -n bookstore                       # Successful / Failed
```

The canary steps and the gate, as a fragment. The complete Rollout is
[`catalog-rollout.yaml`](../examples/bookstore/argocd/rollouts/catalog-rollout.yaml),
and the complete AnalysisTemplates sit beside it:

```yaml
strategy:
  canary:
    steps:
      - setWeight: 10
      - pause: { duration: 60s }
      - setWeight: 25
      - pause: { duration: 60s }
      - analysis:                       # the GATE: no traffic fails it
          templates:
            - templateName: catalog-success-rate
            - templateName: catalog-latency-p95
          args:
            - name: canary-hash
              valueFrom:
                podTemplateHashValue: Latest
      - setWeight: 50
      - pause: { duration: 60s }
      - setWeight: 100
```

A service that still runs outside the cluster (section 5), with the lab's own
commands:

```sh
# A Service with no selector, and an EndpointSlice you write (managed-by names
# the manual management), a Gateway and a route
kubectl apply -f vm-service.yaml -f gw.yaml -f route.yaml
# Weights are a ratio, weight / sum of weights, and 0 means no traffic
kubectl apply -f route.yaml
# The slice behind a Service, and the route status
kubectl -n "$NS" get endpointslices -l kubernetes.io/service-name=catalog \
  -o jsonpath='ready endpoints: {.items[0].endpoints[*].conditions.ready}{"\n"}'
kubectl -n "$NS" get httproute catalog -o jsonpath=\
'{range .status.parents[*].conditions[*]}{.type}={.status} ({.reason}){"\n"}{end}'
# The Docker network that the kind node, the old side and its state share
docker network ls --filter name=^kind$ --format '{{.Name}} {{.Driver}}'
# Stop the old side; exit code 0 means it handled SIGTERM
docker stop -t 10 p07-05-vm
docker inspect -f 'exit code {{.State.ExitCode}}' p07-05-vm
```

Checklist:

- [ ] User-facing rollout is a **metric-gated canary**, not a bare
      RollingUpdate; `analysis` step gates progression
- [ ] `AnalysisTemplate` queries the **canary's own Pods** (`rollouts_pod_template_hash`)
      and **fails closed**: a minimum request rate, and no data is a failure
- [ ] Failed analysis ⇒ **automatic rollback** (canary→0, stable→100); no
      `kubectl rollout undo`
- [ ] `Rollout` Pod template = catalog's **exact restricted** template (SC,
      scheduling, probes, byte-identical `DB_DSN`); PSA `restricted` clean
- [ ] **One** owner of `.spec.replicas`: the Rollout (HPA/KEDA, if any,
      target the **Rollout**, never the replaced Deployment)
- [ ] Real traffic driven during analysis (a silent canary fails the gate);
      riskiest services get a human `pause: {}` gate
- [ ] AnalysisTemplates and Rollouts are reviewed in Git and edit access is
      restricted by RBAC; the image is a signed digest that admission verifies
- [ ] `Rollout` is in Git and reviewed; Argo CD syncs it only once the project allows the kind (not done in this guide); rollback also
      `git revert`-able; CRDs installed (else documented `no matches for kind`)
- [ ] A service that moves into the cluster answers `/healthz` and `/readyz`,
      logs to stdout, and reads its settings from the environment
- [ ] It exits 0 on SIGTERM (a shell loop as PID 1 does not, and exits 137)
- [ ] Its state is reachable from both sides before any traffic moves, and the
      moved Pods have default-deny egress with one allow for that state
- [ ] Each side is a route `backendRefs` weight, and a rollback is one route
      edit while the old side still runs

## Test your understanding

> Try each before opening the answer drawer. The act of trying is the exercise; the answer is the check.

1. **The chapter argues that a Deployment's RollingUpdate is "not a safe release". Why not? It does avoid downtime, doesn't it?**
   <details><summary>Show answer</summary>

   RollingUpdate is a safe **availability** mechanism (no downtime during the swap), but it shifts **100% of traffic** onto the new version, just gradually; there's no test gate, no "10% then check metrics", no automatic rollback. If the new image has a regression, every user hits it eventually, and the only feedback is users complaining + a human running `kubectl rollout undo`. Progressive delivery (canary + analysis) adds the metric gate and the automatic abort RollingUpdate lacks. See §Why this exists.

   </details>

2. **A teammate says: "The analysis passed, so the canary is healthy." The canary took no traffic during the analysis window. What happens, and why?**
   <details><summary>Show answer</summary>

   The gate fails, and the rollout aborts. The success-rate query has an `and on()` clause that requires at least one request per second on the canary's Pods. Below that the clause is empty, and the outer `or on() vector(0)` turns the result into 0. Then `result[0] >= 0.95` is false, each measurement counts as a failure, and once failures exceed `failureLimit` the AnalysisRun fails. The Rollout aborts and scales the canary to zero. Silence is not evidence, so the gate treats it as a failure. A quiet canary will abort, and that is the right trade for a gate: drive representative load, or the gate has nothing to judge.

   </details>

3. **The team wants to remove Argo CD and "just use Argo Rollouts to deploy". What's wrong with that mental model?**
   <details><summary>Show answer</summary>

   Argo Rollouts is **not a deploy mechanism**; it's a *strategy CRD that replaces a Deployment*. Something still has to apply the `Rollout` object to the cluster, and that something is Argo CD (or Flux, or `kubectl apply`). The complete picture is: **GitOps** (Argo CD) syncs the `Rollout` from Git; **Argo Rollouts** controller turns the strategy steps into ReplicaSet weights; **Analysis** gates progression on Prometheus. They compose: Argo CD owns "what the cluster runs", Argo Rollouts owns "how a release advances".

   </details>

4. **Hands-on extension: see automated rollback. With a canary on catalog and a Prometheus analysis at `successCondition: result[0] >= 0.95`, ship an image that returns 500 on every 10th request (success ~90%). Apply, then watch `kubectl get rollout catalog -n bookstore -w`. What do you observe?**
   <details><summary>What you should see</summary>

   The canary advances through `setWeight: 10` and pauses. The `AnalysisRun` queries Prometheus, computes ~0.90 success, fails `>= 0.95`, accrues failures until they exceed `failureLimit`, then transitions to `Failed`. Argo Rollouts **automatically aborts**: it scales the canary ReplicaSet to 0 and the stable to its full replica count. No human pressed `rollout undo`. `kubectl get analysisrun -n bookstore` shows the failed run with the exact query result that triggered the abort. This is the load-bearing claim of the chapter, demonstrable in ~5 minutes.

   </details>

5. **Why does the chapter say HPA/KEDA must target the `Rollout`, not the `Deployment` it replaces?**
   <details><summary>Show answer</summary>

   When you convert a Deployment to a Rollout, the `Rollout` becomes the owner of the ReplicaSets and `.spec.replicas`; if the HPA still targets the old `Deployment` (which may not even exist anymore or is unmanaged), it has no effect on the running canary. The HPA's `scaleTargetRef` must point at `kind: Rollout, name: catalog` so it scales the active version. Same rule for KEDA's `scaleTargetRef`. Argo Rollouts documents this explicitly: one owner of `spec.replicas` per workload.

   </details>

6. **A canary at 50 percent of the traffic returns 503s. Why is the rollback an edit to the route's weights, and what do the 20-and-20 counts prove?**
   <details><summary>Show answer</summary>

   The 503s mean the controller had no ready endpoint for the new side's half
   of the traffic. The rollback is a weight edit because the old side still
   runs: after the edit to weights 100 and 0, it answered all 40 requests, and
   nothing had to be redeployed. The counts prove the split that one
   controller made over a few dozen requests in one run. They do not prove
   latency, the same split under another controller, or correct behaviour
   under real load. Check those separately.

   </details>

7. **After the move, the catalog Pods stay NotReady and the log says the cache is not ready. Where do you look first?**
   <details><summary>Show answer</summary>

   First the egress policy on the Pods. A default-deny egress rule with no
   allow for the state's address and port keeps a Pod from reaching its cache,
   its readiness probe fails, and the Service leaves it out of its endpoints.
   Then the EndpointSlice, to see whether the Pods are listed and ready.
   Caveat: on kindnet a new Pod's first seconds are not filtered, so a probe
   that runs at once can pass while the policy is still wrong. Judge the Pod
   after the readiness delay, not during it.

   </details>

## Further reading

- **Rosso et al., _Production Kubernetes_, ch.14: Application Considerations**
  (rollout strategies, progressive delivery, health-gated promotion and
  automated rollback as production application concerns, the framing this
  chapter operationalises).
- **_Argo CD Up & Running_, ch.5: Synchronizing Applications** (how Argo CD
  drives and observes syncs, the substrate a `Rollout` plugs into as just
  another synced CRD: the GitOps + progressive-delivery seam).
- Official / project docs: Argo Rollouts,
  <https://argoproj.github.io/argo-rollouts/> (canary:
  <https://argoproj.github.io/argo-rollouts/features/canary/>; analysis:
  <https://argoproj.github.io/argo-rollouts/features/analysis/>), Flagger,
  <https://docs.flagger.app/>, and the Kubernetes Deployment strategy
  reference <https://kubernetes.io/docs/concepts/workloads/controllers/deployment/#strategy>.
- **Martin Fowler, "StranglerFigApplication" (22 August 2024)**,
  <https://martinfowler.com/bliki/StranglerFigApplication.html>, and the
  Azure Architecture Center's "Strangler Fig pattern",
  <https://learn.microsoft.com/en-us/azure/architecture/patterns/strangler-fig>.
- **Kubernetes, "Services without selectors"**,
  <https://kubernetes.io/docs/concepts/services-networking/service/#services-without-selectors>,
  and "EndpointSlices",
  <https://kubernetes.io/docs/concepts/services-networking/endpoint-slices/>.
- **Gateway API, "Traffic splitting" guide**,
  <https://gateway-api.sigs.k8s.io/guides/traffic-splitting/>.
- **The Twelve-Factor App, factors III (config), IX (disposability) and XI
  (logs)**, <https://12factor.net/config>,
  <https://12factor.net/disposability> and <https://12factor.net/logs>.
