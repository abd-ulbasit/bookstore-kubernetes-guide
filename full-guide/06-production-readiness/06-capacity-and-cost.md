# 06: Capacity and cost

> Turning observed usage into right-sized requests and limits (over-request
> wastes spend, under-request evicts and OOMs; the CPU-limit throttling debate
> revisited), the **VPA recommender** as a sizing tool, **ResourceQuota** and
> **LimitRange** as spend ceilings against denial of wallet, cluster cost
> visibility with OpenCost and its billing credential, **headroom** that lets a
> burst schedule in seconds instead of waiting for a node, and the **FinOps
> loop**, applied by deriving right-sized catalog requests from the metrics
> gathered in [ch.01](01-observability-metrics.md). It also covers load models
> and the knee of the latency curve, headroom arithmetic for node and zone
> loss, and an alert before a volume fills.

**Estimated time:** ~15 min read · ~60 min hands-on, plus ~20 min for the
headroom lab in section 6, and about the same again for the load lab in
sections 7 and 8 (not timed in the transcript)

**Prerequisites:** [Part
01 ch.03](../01-core-workloads/03-resources-and-qos.md): requests reserve,
limits cap, QoS decides eviction · [Part 06
ch.01](01-observability-metrics.md): usage data drives right-sizing · [Part 06
ch.04](04-autoscaling.md): autoscalers act on requests, not usage

**You'll know after this:**

- turn observed usage into right-sized requests/limits without over- or
  under-provisioning
- use the VPA recommender as a sizing tool without enabling auto-updates
- configure ResourceQuota and LimitRange as namespace guardrails and as
  denial-of-wallet controls
- read cluster cost with OpenCost and keep its billing credential out of values
  files
- run the FinOps loop on the Bookstore: measure → right-size → save → re-measure
- reserve headroom with a negative-priority placeholder Deployment, and raise it
  before a known peak with a narrowly scoped CronJob
- find the knee of a service with an open-model k6 run, and say why a closed run
  cannot find it
- size nodes for N+1 and for a zone loss from the planning rate
- write a `predict_linear` alert on a gauge, and say when it beats a static one
- say why latency climbs before 100 percent utilisation, and what a fan-out and
  a hedged request do to the tail (arithmetic and cited, not run)

<!-- tags: cost, finops, autoscaling, quotas, headroom, day-2, load-testing, capacity-planning, queueing, tail-latency -->

## Why this exists

Every chapter so far set requests/limits by **reasoned guess**: catalog `cpu:
50m / memory: 64Mi` requests because "a tiny Go API is light" ([Part 01
ch.03](../01-core-workloads/03-resources-and-qos.md)). Guesses are where the
money leaks. The scheduler reserves **requests**, not usage ([Part 01
ch.03](../01-core-workloads/03-resources-and-qos.md)), and on EKS/GKE/AKS the
cluster autoscaler provisions **nodes to satisfy requests**
([ch.04](04-autoscaling.md)). So:

- **Over-request** → the scheduler reserves capacity nothing uses → low real
  utilization → you pay for nodes running mostly air. This is the dominant
  Kubernetes cost failure in practice.
- **Under-request** → Pods packed too tight → CPU **throttling** and memory
  **OOMKills** under load → evictions, latency, incidents ([Part 01
  ch.03](../01-core-workloads/03-resources-and-qos.md)).

Now that the Bookstore is **observed**, you can replace guesses with
*evidence*: measure actual usage in Prometheus
([ch.01](01-observability-metrics.md)), set requests just above the real peak
plus headroom, and re-measure. That loop, **observe → right-size → enforce →
re-measure**, is FinOps for Kubernetes: the cost lens on *Production
Kubernetes*'s [Autoscaling](#further-reading) and
[Multitenancy](#further-reading) chapters.

Cost has a security side too. A workload that can ask for more than the budget
allows spends money nobody approved, and it needs no stolen credential to do
it. The quotas in this chapter are the controls for that.

## Mental model

Three numbers per container, often wildly misaligned:

- **request**: what the scheduler reserves and the bill is (indirectly) based
  on.
- **usage**: what the container actually consumes (from metrics-server /
  Prometheus, [ch.01](01-observability-metrics.md)).
- **limit**: the ceiling (CPU → throttle, memory → OOMKill;
  [Part 01 ch.03](../01-core-workloads/03-resources-and-qos.md)).

The **requests-vs-usage gap** is the waste (or the risk). Right-sizing closes
it deliberately:

- **Memory**: set `request` ≈ steady RSS + safety margin. Memory is
  incompressible, so a container over its limit is OOMKilled. Setting
  `limit == request` stops the container from drawing memory the scheduler did
  not reserve for it, which keeps node-level memory overcommit out of its
  account. It does not stop an OOMKill at the limit. Too low → OOMKill; too
  high → reserved RAM nobody uses.
- **CPU**: set `request` ≈ a realistic busy-time average (the scheduling
  guarantee). The **CPU-limit debate** (revisited from
  [Part 01 ch.03](../01-core-workloads/03-resources-and-qos.md)): a tight CPU
  *limit* causes CFS throttling that shows up as mysterious p99 latency even
  at low average CPU. Common production stance: accurate CPU **requests**,
  memory `request==limit`, and a CPU **limit** you chose on purpose. Measure
  throttling before you tighten it. An omitted CPU limit is not "no limit"
  either, once a namespace's LimitRange sets a default.

QoS class follows from the block. A Pod is Guaranteed only when every
container sets CPU and memory request equal to limit, and even then it is the
last Pod to be evicted under node pressure, not one that is exempt
([Pod QoS classes][pod-qos]). The recommended block in section 2 is Burstable,
because its CPU request and limit differ.

The data is already in Prometheus. **VPA in recommendation mode** automates
the same arithmetic (a percentile of historical usage → suggested requests).
**ResourceQuota/LimitRange** ([Part 01
ch.03](../01-core-workloads/03-resources-and-qos.md), already on the
`bookstore` namespace) stop a bad value from being deployed at all.

A cluster-economics framing on top:

- **Bin-packing / overcommit**: the scheduler packs Pods by request; setting
  *limits > requests* deliberately oversubscribes nodes (Burstable: efficient
  if usage is spiky and uncorrelated, risky if everyone peaks together).
  Utilization = Σ usage ÷ node allocatable; the goal is "high utilization
  without saturation". Where saturation starts is measured in
  [section 7](#7-load-the-knee-and-the-headroom-arithmetic), as the knee of
  the latency curve.
- **Cost visibility**: **OpenCost** (a CNCF project; Kubecost is the
  commercial product in the same space) joins node and cloud prices to
  per-namespace and per-workload *requests and usage*, so "what does the
  orders tier cost, and how much of that is waste?" has an answer.
- **Node/spot strategy**: right requests + a node autoscaler + **spot/
  preemptible** nodes for fault-tolerant tiers is where the largest savings
  are, and it sits downstream of getting requests right.

## Threats and controls

Cost becomes a security problem when a workload can spend money nobody
approved. Four threats are specific to this chapter:

| Threat | Control | Goes deeper |
|---|---|---|
| Denial of wallet: a runaway or hostile workload asks for more CPU, memory, storage or public load balancers than the budget allows, and the autoscaler buys the nodes to serve it. | A namespace ResourceQuota on requests and on the cloud-billed objects, and a LimitRange per container. A cloud budget alert is a late, detective backstop. | Per-container limits: [01.03](../01-core-workloads/03-resources-and-qos.md). Tenant quotas: [08.04](../08-day-2-operations/04-multi-tenancy-and-namespaces.md). |
| The OpenCost billing credential is read by anything that can read its Secret or its values file. | The key sits in a read-only Secret mount, from a file that never enters Git, under a billing-read role. Where the cloud offers workload identity, there is no key at all. | Secret handling: [03.02](../03-config-and-storage/02-secrets.md). Workload identity: [10.03](../10-cloud-and-managed-kubernetes/03-cloud-identity.md). |
| Cost data reaches people who should not see per-team spend, and the cost tool can read most of the cluster. | A ClusterIP Service, the MCP server and the UI off, a port-forward for the API, and a default-deny NetworkPolicy with explicit allows. Its cluster-wide read is kept in view. | Edge access and rate limiting: [13.07](../13-grand-capstone-bookstore-platform/07-edge-gateway-waf-rate-limiting.md). Network policy: [02.06](../02-networking/06-network-policies.md). |
| A job that changes the headroom before a peak holds a token that can scale workloads, and a broad role would let it scale or delete any of them. | A ServiceAccount of its own, a Role that names one object (`deployments/scale` of the overprovisioner, `get` and `patch` only), and a token mounted only in the CronJob's Pod. Section 6 shows the refusals. | RBAC: [05.01](../05-security/01-authn-authz-rbac.md). |

Scaling driven by someone else's load is also a cost attack.
[ch.04](04-autoscaling.md) owns that row. The quota below is the ceiling the
autoscaler runs into.

## Diagrams

### The right-size feedback loop (Mermaid)

```mermaid
flowchart LR
    obs["OBSERVE<br/>Prometheus: actual CPU/mem<br/>usage + throttling (ch.01)"]
    rec["RIGHT-SIZE<br/>request ≈ peak + headroom<br/>(or VPA recommender)"]
    enf["ENFORCE<br/>apply to manifest;<br/>LimitRange/Quota gate it (P01 c3)"]
    rem["RE-MEASURE<br/>utilization up? OOM/throttle? cost?<br/>(ch.01 + OpenCost)"]
    obs --> rec --> enf --> rem
    rem -->|gap remains / load changed| obs
```

### Utilization vs cost / requests-vs-usage (ASCII)

```
 ONE CONTAINER (catalog), CPU
   0 ─ usage(p95 busy) ─── request ──────────────── limit ─────►
        e.g. 35m            e.g. 50m  <-- 15m reserved-but-idle = waste
        (good: request just above p95 busy; small headroom; generous limit)

 NODE-LEVEL
   Allocatable │■ used ■│░ requested-not-used ░│   free   │
               └────────┴──────────────────────┴──────────┘
     waste = the ░ band  (you pay for the node; the scheduler reserved ░;
                           nothing runs there because requests > usage)
   too-low requests = ■ overflows the node -> throttle / OOM / eviction
   GOAL: shrink ░ without letting ■ hit the ceiling (utilization, not saturation)

 FinOps loop:  observe ──► right-size ──► enforce (Quota/LimitRange) ──► re-measure ─┐
                 ▲                                                                    │
                 └────────────────────────────────────────────────────────────────┘
```

## Hands-on with the Bookstore

**Assumed working directory: the guide repo root (`full-guide/`).**

Save each YAML block under the file name its commands use, for example
`load-allow.yaml`.

We will: (1) measure catalog's usage under load; (2) derive a right-sized
block and check that the namespace accepts it; (3) put a spend quota on the
namespace and watch it refuse a public load balancer; (4) dry-run the VPA
recommender; (5) install OpenCost with its billing key in a Secret; (6) hold
back headroom for fast scale-up; (7) find a service's knee under closed and
open load, say why it sits there, and turn it into node counts; (8) alert on a
filling volume before it is full.

The output blocks come from a lab cluster run. That cluster's node names
differ from yours, and the run used scratch namespaces named after this
chapter in place of `bookstore`, `vpa`, `opencost` and `monitoring`. An output
line that printed one of those names is elided with `# ...`. The lab created
for real the namespaces, their ServiceAccounts and RBAC, the reader's
`bookstore-quota` and `bookstore-limits`, the spend quota, a filler Pod that
reserved CPU, and OpenCost with a stand-in Prometheus. The OpenCost exporter
started and exited at its Prometheus check (section 5). The VPA recommender
and the load Job were checked with server-side dry runs only, so neither ran.

> **About section 6.** The headroom lab was recorded later than the rest of
> this chapter. The script
> `full-guide/examples/security-lab/labs/06-06-overprov.sh` ran its steps 19a
> to 19o on the lab host, a four-core laptop, and not on a GitHub Actions
> runner. It used a local harness that mirrors `lab-on-runner.yml`. The
> transcript is committed at
> `full-guide/examples/security-lab/evidence/06-06.txt`. The lab is tier A
> (kind). Run it only against a cluster you own. It builds a three-node kind
> cluster of its own, `p06-06-headroom`, and creates three namespaces with a
> default-deny NetworkPolicy each, a PriorityClass, an overprovisioner
> Deployment, the Cluster Autoscaler with the kwok provider (fake nodes, no
> cloud) and a CronJob with a scoped ServiceAccount. The final run took about
> 13 minutes and passed with `checks failed: 0`. It used kind v0.33.0, kubectl
> v1.37.2, Kubernetes v1.37.0, Cluster Autoscaler v1.36.2 and kwok v0.8.0,
> each checked against a published SHA-256 or pinned by digest. The kwok
> controller's `enablePodsOnNodeSyncStreamWatch` is `true`, the value in the
> release's `kwok.yaml`.
>
> Two reviews changed the lab after its first passing run. The script now
> waits for the image pulls before it scales checkout, prints the `Preempted`
> events and checks that the burst preempted the placeholders, checks that the
> Pods on the fake node become Ready, and applies the NetworkPolicies. The
> run-by-run history, with the failures, is in the header of the transcript.

> **About sections 7 and 8.** The load lab was recorded after the rest of this
> chapter, in the same transcript, as steps 19p to 19y. The script
> `full-guide/examples/security-lab/labs/06-06-load.sh` ran them on the lab
> host, a four-core laptop, and not on a GitHub Actions runner, with a local
> harness that mirrors `lab-on-runner.yml`. The transcript is
> `full-guide/examples/security-lab/evidence/06-06.txt`, from the comment
> "Step 19p to 19y" on. The lab is tier A (kind), on a one-node kind cluster
> that the harness provided. Run it only against a cluster you own. The script
> refuses to start unless the kubectl context is a kind cluster and a local
> Docker engine answers. Run it with a one-node kind cluster as the current
> context: `bash full-guide/examples/security-lab/labs/06-06-load.sh`. It
> needs kubectl, jq, envsubst and a local Docker engine. Only steps 19t and
> 19x use Docker, for a memory sample. The script creates the namespace
> `p06-06-load`, labelled `restricted` for enforce, audit and warn, with six
> NetworkPolicies: a default-deny, an allow for DNS, and an egress and an
> ingress allow for each of the two paths (k6 to the service, Prometheus to
> the exporter). It runs four workloads, each with the baseline and a memory
> limit: the service under test, k6 (a Job for each run), Prometheus and a
> volume exporter. It deletes the namespace at the end. The script holds the
> manifests (`namespace.yaml`, `sut.yaml`, `k6-job.yaml` and `mon.yaml`), and
> sections 7 and 8 show output and excerpts, not the files. k6 v2.4.0,
> Prometheus v3.17.0 and Python 3.13-slim are pinned by digest, and the script
> downloads no tool. The run exited 0 with `checks failed: 0`. Step 19s is a
> deliberate failure: k6 exits with code 99 when a threshold fails. The rates
> are whole numbers taken from the capacity that step 19r measures, so another
> host prints other numbers.
>
> Two things failed first. k6 gave no result for
> two runs that used decimal arrival rates; the log was not kept, so the cause
> is not confirmed. The executor page lists `rate` as an integer, which fits;
> use a larger rate with a shorter `timeUnit` for fractional rates. Prometheus
> 3 did not scrape the volume exporter until it sent a Content-Type header. The footprint is lower than the estimate made
> before the run, about 1.3 GiB. The node container used 691.2 MiB 100 s into
> the sweep, and 1011 MiB at the end with every workload still running. Pod
> requests were 128Mi for k6, 128Mi for Prometheus, 64Mi for the service and
> 64Mi for the exporter.
>
> The two subsections "Utilisation and waiting time" and "Tail amplification
> and hedged requests" in section 7 were not run anywhere. They are arithmetic
> on the transcript's numbers and on cited sources. No new recording was made,
> `06-06-load.sh` did not change, and the lab did not run a fan-out or a hedge.

**Start here directly.** From the repository root, `make lab-start CH=06.06`
brings a local kind cluster to step 1, with step 0 done
([how it works](../examples/labs/README.md)). It covers steps 1 to 5.

### 0. Prerequisites (self-bootstrapping)

Bring up the cluster and the Bookstore with metrics-server and
kube-prometheus-stack exactly as in [ch.01](01-observability-metrics.md)
(steps 0-3, including the catalog `ServiceMonitor` so the series exist).
Right-sizing requires the [ch.01](01-observability-metrics.md) metrics plane,
and it is the input to everything below. The VPA recommender of section 4 reads
the resource metrics API, which on kind stays down until the kubelets have
serving certificates: also do
[ch.04 step 0](04-autoscaling.md#0-prerequisites-self-bootstrapping)'s
certificate commands. Skip them if you have done them on this cluster.
kube-prometheus-stack is large, so
give it a cluster with room for it. The lab run for this chapter did not
install it. It used a one-Deployment Prometheus stand-in in section 5, and
OpenCost needs the real stack's scrape jobs before it starts.

### 1. Measure catalog's real usage

The load runs inside the namespace, from a Job that uses the curl image pinned
by digest (`curlimages/curl:8.10.1`). It sends about ten parallel requests for
three minutes. `backoffLimit: 0` stops retries, so a broken load test cannot
multiply, and `ttlSecondsAfterFinished` removes the finished Job after ten
minutes. The Job produces usage for right-sizing. It is not a capacity test: a
fixed number of parallel requests waits for each answer before it sends the
next, so its latency is set by the number of requests in flight and does not
show where the service starts to saturate. See [section
7](#7-load-the-knee-and-the-headroom-arithmetic).

The catalog's network policy from
[02.06](../02-networking/06-network-policies.md) admits traffic only from named
clients. The load Pod therefore carries the label `role: load-generator`, and
the two policies below open that one path. Delete them after the run. They are
a temporary hole in the default-deny.

```yaml
apiVersion: v1
kind: ServiceAccount
metadata:
  name: load-generator-sa
  namespace: bookstore
automountServiceAccountToken: false
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-load-generator-egress
  namespace: bookstore
spec:
  podSelector:
    matchLabels:
      role: load-generator
  policyTypes: ["Egress"]
  egress:
    - to:
        - podSelector:
            matchLabels:
              app: catalog
      ports:
        - { protocol: TCP, port: 8080 }
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-load-generator-to-catalog
  namespace: bookstore
spec:
  podSelector:
    matchLabels:
      app: catalog
  policyTypes: ["Ingress"]
  ingress:
    - from:
        - podSelector:
            matchLabels:
              role: load-generator
      ports:
        - { protocol: TCP, port: 8080 }
```

```yaml
apiVersion: batch/v1
kind: Job
metadata:
  name: load-catalog
  namespace: bookstore
spec:
  backoffLimit: 0
  ttlSecondsAfterFinished: 600
  template:
    metadata:
      labels:
        role: load-generator      # the one client the catalog policy admits
    spec:
      restartPolicy: Never
      serviceAccountName: load-generator-sa
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 100              # curl_user in the image
        runAsGroup: 101
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: load
          image: curlimages/curl@sha256:d9b4541e214bcd85196d6e92e2753ac6d0ea699f0af5741f8c6cccbfcf00ef4b  # curlimages/curl:8.10.1
          command: ["sh", "-c"]
          args:
            - |
              end=$(( $(date +%s) + 180 ))
              while [ "$(date +%s)" -lt "$end" ]; do
                for i in $(seq 10); do
                  curl -s -o /dev/null http://catalog.bookstore.svc.cluster.local/books &
                done
                wait
              done
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          resources:
            requests:
              cpu: 100m
              memory: 32Mi
            limits:
              memory: 64Mi
          volumeMounts:
            - name: tmp
              mountPath: /tmp
      volumes:
        - name: tmp
          emptyDir: {}
```

Save it as `load-catalog.yaml`.

```sh
kubectl apply -f load-allow.yaml
kubectl apply -f load-catalog.yaml
```

Then query the **actual** usage (Prometheus UI / Grafana; the series come from
the [ch.01](01-observability-metrics.md) stack):

```promql
# Actual CPU per catalog pod (cores), p95 over the load window:
quantile_over_time(0.95,
  sum by (pod) (rate(container_cpu_usage_seconds_total{namespace="bookstore",pod=~"catalog-.*",container="catalog"}[2m]))[10m:])

# Actual working-set memory per catalog pod (bytes), max over the window:
max_over_time(
  sum by (pod) (container_memory_working_set_bytes{namespace="bookstore",pod=~"catalog-.*",container="catalog"})[10m:])

# CPU throttling: is the CURRENT cpu LIMIT (250m) already throttling it?
sum(rate(container_cpu_cfs_throttled_periods_total{namespace="bookstore",container="catalog"}[5m]))
  / sum(rate(container_cpu_cfs_periods_total{namespace="bookstore",container="catalog"}[5m]))

# Requests-vs-usage gap (the waste), CPU:
sum(kube_pod_container_resource_requests{namespace="bookstore",container="catalog",resource="cpu"})
  - sum(rate(container_cpu_usage_seconds_total{namespace="bookstore",container="catalog"}[5m]))
```

When the run is over, remove the temporary path and the Job. The Job's
`ttlSecondsAfterFinished` also removes it after ten minutes, but the policies
stay until you delete them:

```sh
kubectl delete job load-catalog -n bookstore
kubectl delete -f load-allow.yaml
```

The numbers in the rest of this section are **illustrative**. They show the
arithmetic and are not a measured run. Suppose the load window shows catalog
p95 CPU of about 35m per Pod, peak working-set memory of about 40Mi, and a
throttle ratio above zero. The current `cpu: 250m` limit would then be
clipping catalog under load. The current block is `requests {cpu: 50m, memory:
64Mi} / limits {cpu: 250m, memory: 128Mi}`
([`10-catalog-deploy.yaml`][catalog-deploy]). Its CPU request is about 1.4
times the p95 (a mild over-reservation across three replicas), and its CPU
limit is the throttling cause, which is the
[Part 01 ch.03](../01-core-workloads/03-resources-and-qos.md) debate with data
behind it.

### 2. The right-sized block (before → after)

Derived from the illustrative numbers:

```yaml
# CURRENT (10-catalog-deploy.yaml, a reasoned guess from Part 01 ch.03)
resources:
  requests: { cpu: 50m,  memory: 64Mi }
  limits:   { cpu: 250m, memory: 128Mi }

# RECOMMENDED (illustrative numbers from section 1)
resources:
  requests: { cpu: 40m,  memory: 96Mi }
  limits:   { cpu: 500m, memory: 96Mi }
```

Two choices in that block. The memory limit equals the request, because memory
cannot be squeezed back. The CPU limit is explicit at 500m, because the
namespace's LimitRange would otherwise set 500m for a container that leaves it
out (shown below). A limit reserves nothing; the request does. Whether 500m
throttles is a question for the throttle metric.

Requests and limits are checked per Pod, not per Deployment, so check the
block with a Pod. The Pod below is the catalog container with the recommended
block, carrying the baseline. It is a dry-run target. Its `app: catalog` label
would route the catalog Service to it if it were applied for real.

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: catalog-rightsize-check
  namespace: bookstore
  labels:
    app: catalog
spec:
  serviceAccountName: catalog-sa
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 65532
    runAsGroup: 65532
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: catalog
      image: bookstore/catalog:dev
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
      resources:
        requests:
          cpu: 40m
          memory: 96Mi
        limits:
          cpu: 500m                 # explicit: else the LimitRange injects 500m
          memory: 96Mi
      volumeMounts:
        - name: tmp
          mountPath: /tmp
  volumes:
    - name: tmp
      emptyDir: {}
```

Save it as `catalog-rightsize-check.yaml`.

```sh
kubectl apply --dry-run=server -f catalog-rightsize-check.yaml
```

<!-- gate: output -->
```text
pod/catalog-rightsize-check created (server dry run)
```

Leave out the CPU limit and the LimitRange puts one back. Remove the line from
a copy and print what the API server would store:

```sh
grep -v 'cpu: 500m' catalog-rightsize-check.yaml | \
  kubectl apply --dry-run=server -o jsonpath='{.spec.containers[0].resources}' -f -
```

<!-- gate: output -->
```text
{"limits":{"cpu":"500m","memory":"96Mi"},"requests":{"cpu":"40m","memory":"96Mi"}}
```

Now ask for more than the LimitRange allows. This refusal is deliberate: the
CPU request is 3 and the limit is 4, and the namespace maximum is 2 CPU
([`00-namespace.yaml`](../examples/bookstore/raw-manifests/00-namespace.yaml)).

```sh
sed -e 's/cpu: 40m/cpu: 3/' -e 's/cpu: 500m/cpu: 4/' catalog-rightsize-check.yaml | \
  kubectl apply --dry-run=server -f -
```

<!-- gate: output -->
```text
Error from server (Forbidden): error when creating "STDIN": pods "catalog-rightsize-check" is forbidden: maximum cpu usage per Container is 2, but limit is 4
```

The LimitRange checks one container. The namespace's ResourceQuota
(`bookstore-quota`, from [00-namespace.yaml](../examples/bookstore/raw-manifests/00-namespace.yaml))
caps the sum of requests across every Pod. Start a Pod that reserves 1500m of
CPU, then ask for 1 more. The lab namespace had no other Pods, so the numbers
in the message are this run's; yours depend on what else runs there. The
filler is a stand-in that only sleeps:

> **With the Bookstore running,** the quota has less room than the lab's empty
> namespace had. The filler itself can then be refused, with a message that
> names `limits.cpu` as well as `requests.cpu`. That is the same control, one
> Pod earlier: the `wait` and `delete` commands then find no `quota-filler`.

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: quota-filler
  namespace: bookstore
spec:
  serviceAccountName: catalog-sa
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 65534
    runAsGroup: 65534
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: filler
      image: busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662  # busybox:1.36
      command: ["sleep", "3600"]
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
      resources:
        requests: { cpu: 1500m, memory: 64Mi }
        limits: { cpu: 2, memory: 64Mi }
```

Save it as `quota-filler.yaml`.

```sh
kubectl apply -f quota-filler.yaml
kubectl wait --for=condition=Ready pod/quota-filler -n bookstore --timeout=120s
sed -e 's/name: quota-filler/name: catalog-quota-check/' \
    -e 's/cpu: 1500m/cpu: 1/' quota-filler.yaml > catalog-quota-check.yaml
kubectl apply -f catalog-quota-check.yaml
kubectl describe resourcequota bookstore-quota -n bookstore | tail -6
```

<!-- gate: output -->
```text
pod/quota-filler created
```

<!-- gate: output -->
```text
pod/quota-filler condition met
```

<!-- gate: output -->
```text
Error from server (Forbidden): error when creating "catalog-quota-check.yaml": pods "catalog-quota-check" is forbidden: exceeded quota: bookstore-quota, requested: requests.cpu=1, used: requests.cpu=1500m, limited: requests.cpu=2
```

<!-- gate: output -->
```text
--------         ----   ----
limits.cpu       2      4
limits.memory    64Mi   4Gi
pods             1      30
requests.cpu     1500m  2
requests.memory  64Mi   2Gi
```

The refusal names the quota and the totals it would exceed. The filler stays
in the namespace and counts against the quota until you remove it:

```sh
kubectl delete pod quota-filler -n bookstore
```

The load objects from section 1 passed the same check in the lab run. The
ServiceAccount and both policies first:

<!-- gate: output -->
```text
serviceaccount/load-generator-sa created (server dry run)
networkpolicy.networking.k8s.io/allow-load-generator-egress created (server dry run)
networkpolicy.networking.k8s.io/allow-load-generator-to-catalog created (server dry run)
```

Then the Job:

<!-- gate: output -->
```text
job.batch/load-catalog created (server dry run)
```

These lines show that the API server accepts the objects. They do not show
that the load ran.

### 3. The spend guardrail

The namespace's ResourceQuota caps requests and limits. It does not know what
a load balancer costs, and a `LoadBalancer` Service becomes a cloud load
balancer. Add a second quota on the objects that bill you directly:

```yaml
apiVersion: v1
kind: ResourceQuota
metadata:
  name: spend-ceiling
  namespace: bookstore
spec:
  hard:
    services.loadbalancers: "0"     # no cloud load balancers here
    services.nodeports: "0"         # no node ports, which open on every node
    persistentvolumeclaims: "4"     # each claim is a billed volume
    requests.storage: 10Gi          # total storage requested across all claims
```

Save it as `spend-quota.yaml`.

`services.loadbalancers` refuses a cloud load balancer. A `LoadBalancer`
Service also takes a node port unless you turn that off, so
`services.nodeports` refuses it too; the refusal below names both.
`persistentvolumeclaims` and `requests.storage` cap the volumes, which bill
per GiB and per claim.

```sh
kubectl apply -f spend-quota.yaml
```

<!-- gate: output -->
```text
resourcequota/spend-ceiling created
```

Now try a public Service. This refusal is deliberate:

```yaml
apiVersion: v1
kind: Service
metadata:
  name: catalog-public
  namespace: bookstore
spec:
  type: LoadBalancer
  selector:
    app: catalog
  ports:
    - name: http
      port: 80
      targetPort: 8080
```

Save it as `catalog-public.yaml`.

```sh
cat catalog-public.yaml | kubectl apply -f -
```

<!-- gate: output -->
```text
Error from server (Forbidden): error when creating "STDIN": services "catalog-public" is forbidden: exceeded quota: spend-ceiling, requested: services.loadbalancers=1,services.nodeports=1, used: services.loadbalancers=0,services.nodeports=0, limited: services.loadbalancers=0,services.nodeports=0
```

The namespace reports the quota's state:

```sh
kubectl describe resourcequota spend-ceiling -n bookstore
```

<!-- gate: output -->
```text
Name:                   spend-ceiling
# ...
Resource                Used  Hard
--------                ----  ----
persistentvolumeclaims  0     4
requests.storage        0     10Gi
services.loadbalancers  0     0
services.nodeports      0     0
```

The refusal happens at admission, before a load balancer exists, so the charge
never starts. A budget alert from your cloud (AWS Budgets and Google Cloud
budgets both offer one) is the detective backstop. It fires after the money is
spent. Keep it, but do not rely on it to stop a runaway.

#### Raise the ceiling on purpose

A real load balancer needs the ceiling raised first, and the raise should carry
a reason. Patch the ceiling to one load balancer and one node port, then
dry-run the Service against it. The `reason` annotation is a record of who
approved the change and why. The quota does not enforce it:

```sh
kubectl patch resourcequota spend-ceiling -n bookstore --type merge -p \
  '{"metadata":{"annotations":{"reason":"one cloud load balancer for storefront-lb, approved by the owner"}},"spec":{"hard":{"services.loadbalancers":"1","services.nodeports":"1"}}}'
kubectl apply --dry-run=server -f catalog-public.yaml
```

<!-- gate: output -->
```text
resourcequota/spend-ceiling patched
```

<!-- gate: output -->
```text
service/catalog-public created (server dry run)
```

Restore the ceiling to zero when the Service is gone. The restore writes its
own reason, so the annotation always names the last change:

```sh
kubectl patch resourcequota spend-ceiling -n bookstore --type merge -p \
  '{"metadata":{"annotations":{"reason":"restored to zero after the check"}},"spec":{"hard":{"services.loadbalancers":"0","services.nodeports":"0"}}}'
```

<!-- gate: output -->
```text
resourcequota/spend-ceiling patched
```

[Part 10 ch.04](../10-cloud-and-managed-kubernetes/04-cloud-networking-and-load-balancing.md)
shows an illustrative `storefront-lb` Service in `bookstore`. Raise the ceiling
first, as above, before you apply any `LoadBalancer` Service in this namespace.

### 4. The VPA recommender, as a sizing tool

Install the recommender in its own namespace, labelled `restricted` before the
chart goes in. The values below pin the recommender image by digest and give
its container a memory limit, as the baseline requires. They also turn the
updater and the admission controller off, so the install can recommend but
cannot evict or mutate a Pod.

```sh
helm repo add fairwinds-stable https://charts.fairwinds.com/stable
kubectl create namespace vpa
kubectl label namespace vpa \
  pod-security.kubernetes.io/enforce=restricted \
  pod-security.kubernetes.io/audit=restricted \
  pod-security.kubernetes.io/warn=restricted
```

Save this as `vpa-values.yaml`. The chart builds the image reference from the
repository, a colon and the tag, so the digest follows the tag. The digest is
the index digest of `registry.k8s.io/autoscaling/vpa-recommender:1.7.1`, read
from the registry. The memory limit is the value the chart's own comments
show as an example.

```yaml
updater:
  enabled: false
admissionController:
  enabled: false
recommender:
  image:
    # The chart appends this to the repository. The tag is 1.7.1.
    tag: "1.7.1@sha256:89cea705535f9d8df6e62d5084916ec447e85d64369cfff2f7c6ac9d1cc5cd1e"
  resources:
    limits:
      memory: 1000Mi
```

Check the image and the limit in the render:

```sh
helm template vpa fairwinds-stable/vpa --version 5.1.0 --namespace vpa \
  -f vpa-values.yaml --skip-tests | grep -n 'image: \|imagePullPolicy\|memory: 1000Mi'
```

<!-- gate: output -->
```text
327:          image: registry.k8s.io/autoscaling/vpa-recommender:1.7.1@sha256:89cea705535f9d8df6e62d5084916ec447e85d64369cfff2f7c6ac9d1cc5cd1e
328:          imagePullPolicy: Always
357:              memory: 1000Mi
```

The `VerticalPodAutoscaler` object needs its CRD. Before the chart is
installed, the server refuses it, the same way it refuses the Gateway API and
KEDA objects elsewhere in the guide. This refusal is expected. The file
is the object shown after the install:

```sh
kubectl apply --dry-run=server -f vpa.yaml
```

<!-- gate: output -->
```text
error: resource mapping not found for name: "catalog" namespace: "bookstore" from "vpa.yaml": no matches for kind "VerticalPodAutoscaler" in version "autoscaling.k8s.io/v1"
ensure CRDs are installed first
```

The install creates cluster-scoped objects: the VPA CRDs and ClusterRoles. On
a shared cluster, check with its owner first. Before you install, a server dry
run of the rendered chart shows the admission result. The lab run rendered it
with `--skip-tests`, which leaves out the chart's test hooks, and checked it
against a restricted namespace:

```sh
helm template vpa fairwinds-stable/vpa --version 5.1.0 --namespace vpa \
  -f vpa-values.yaml --include-crds --skip-tests | kubectl apply --dry-run=server -n vpa -f -
```

<!-- gate: output -->
```text
customresourcedefinition.apiextensions.k8s.io/verticalpodautoscalercheckpoints.autoscaling.k8s.io created (server dry run)
customresourcedefinition.apiextensions.k8s.io/verticalpodautoscalers.autoscaling.k8s.io created (server dry run)
serviceaccount/vpa-recommender created (server dry run)
clusterrole.rbac.authorization.k8s.io/vpa-metrics-reader created (server dry run)
clusterrole.rbac.authorization.k8s.io/vpa-actor created (server dry run)
clusterrole.rbac.authorization.k8s.io/vpa-status-actor created (server dry run)
clusterrole.rbac.authorization.k8s.io/vpa-checkpoint-actor created (server dry run)
clusterrole.rbac.authorization.k8s.io/vpa-evictioner created (server dry run)
clusterrole.rbac.authorization.k8s.io/vpa-target-reader created (server dry run)
clusterrole.rbac.authorization.k8s.io/vpa-status-reader created (server dry run)
clusterrole.rbac.authorization.k8s.io/vpa-updater-in-place created (server dry run)
clusterrolebinding.rbac.authorization.k8s.io/vpa-metrics-reader created (server dry run)
clusterrolebinding.rbac.authorization.k8s.io/vpa-checkpoint-actor created (server dry run)
clusterrolebinding.rbac.authorization.k8s.io/vpa-status-actor created (server dry run)
clusterrolebinding.rbac.authorization.k8s.io/vpa-actor created (server dry run)
clusterrolebinding.rbac.authorization.k8s.io/vpa-target-reader-binding created (server dry run)
deployment.apps/vpa-recommender created (server dry run)
```

The chart still creates the updater's ClusterRoles, `vpa-evictioner` and
`vpa-updater-in-place`. The values turn the updater off, so this install does
not evict. Install the chart with the same values:

```sh
helm install vpa fairwinds-stable/vpa --version 5.1.0 --namespace vpa \
  -f vpa-values.yaml --wait
```

The lab run stopped at the dry run and did not install the recommender, so
this install is not captured output.

After the install, apply the recommender for the catalog Deployment:

```yaml
apiVersion: autoscaling.k8s.io/v1
kind: VerticalPodAutoscaler
metadata: { name: catalog, namespace: bookstore }
spec:
  targetRef: { apiVersion: apps/v1, kind: Deployment, name: catalog }
  updatePolicy: { updateMode: "Off" }     # recommend only: never evicts
```

Save it as `vpa.yaml`.

```sh
kubectl apply -f vpa.yaml
# the first recommendation takes a minute or so
kubectl wait --for=condition=RecommendationProvided vpa/catalog -n bookstore --timeout=300s
kubectl describe vpa catalog -n bookstore
# Recommendation -> Target: cpu/memory it suggests from observed history.
# Compare it to the section 2 values; they should be in the same ballpark.
```

`updateMode: "Off"` makes VPA a report, not an actuator. In `Off` mode VPA
never changes a Pod's requests, so it cannot fight the HPA from
[ch.04](04-autoscaling.md). Auto mode on the same CPU or memory metric is the
combination that does. Read the recommendation, decide, and patch the manifest
yourself.

### 5. Cluster cost visibility and the billing credential

OpenCost joins node and cloud prices to the requests and usage of each
namespace. Its billing credential is the sensitive part, and three rules
apply:

- **The credential is a file.** Create the Secret from it. Do not pass the
  JSON through `opencost.cloudIntegrationJSON`, because a value given to Helm
  is stored in the release record. The file's format is in OpenCost's
  [cloud-cost configuration docs][opencost-cloud-costs].
- **The Secret is mounted read-only,** with only the one key the chart reads.
- **Use workload identity where your cloud offers it,** so there is no key to
  leak. Otherwise scope the key to billing reads and rotate it.

`cloudCost.enabled: true` is what makes the exporter use the key. The chart
sets `CLOUD_COST_ENABLED` to `"true"` and mounts the Secret into the exporter.
With the flag at its default, `false`, the chart does not ingest cloud costs,
and the mounted key is not used. The provider blocks in the file name the
billing export that OpenCost queries. Their fields are in the
[cloud-cost docs][opencost-cloud-costs].

With no cloud account, make a file with an empty configuration. It names no
billing export and holds no key, so OpenCost ingests no cloud cost, and the
Secret and its mount work the same way:

```sh
[ -f cloud-integration.json ] || printf '{}\n' > cloud-integration.json
```

```sh
kubectl create namespace opencost
kubectl label namespace opencost \
  pod-security.kubernetes.io/enforce=restricted \
  pod-security.kubernetes.io/audit=restricted \
  pod-security.kubernetes.io/warn=restricted
kubectl create secret generic opencost-cloud-integration \
  --from-file=cloud-integration.json --namespace opencost
```

Save this as `opencost-values.yaml`. Each choice answers a check from the lab
run:

- The MCP server is off. The chart enables it by default, on port 8081 of the
  same Service.
- The UI is off. Its entrypoint runs `sed -i` over the JavaScript under
  `/var/www` at every start, and a read-only root filesystem refuses that
  write. This chapter reaches the API on port 9003 instead.
- The exporter and the Pod run as UID 1001. Both OpenCost images declare that
  user, and the baseline requires the UID the image declares.
- Cloud cost ingestion is on, so the mounted key has a reader.
- Prometheus is the ch.01 Service. The chart's default points at
  `prometheus-server` in `prometheus-system`, which this guide does not create.
- The chart's own NetworkPolicy is on. It allows the Prometheus path, and the
  DNS and API server egress are added below it.

The chart's own defaults do not meet `restricted`.

```yaml
opencost:
  cloudIntegrationSecret: opencost-cloud-integration
  cloudCost:
    enabled: true
  mcp:
    enabled: false
  ui:
    enabled: false
  prometheus:
    internal:
      serviceName: kube-prometheus-stack-prometheus
      namespaceName: monitoring
      port: 9090
  exporter:
    securityContext:
      allowPrivilegeEscalation: false
      capabilities:
        drop: ["ALL"]
      readOnlyRootFilesystem: true
      runAsNonRoot: true
      runAsUser: 1001
      runAsGroup: 1001
      seccompProfile:
        type: RuntimeDefault
podSecurityContext:
  runAsNonRoot: true
  runAsUser: 1001
  runAsGroup: 1001
  seccompProfile:
    type: RuntimeDefault
networkPolicies:
  enabled: true
  prometheus:
    namespace: monitoring
    port: 9090
    labels:
      app.kubernetes.io/name: prometheus
      operator.prometheus.io/name: kube-prometheus-stack-prometheus
  extraEgress:
    # DNS, so the exporter can resolve the Service names above.
    - to:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: kube-system
          podSelector:
            matchLabels:
              k8s-app: kube-dns
      ports:
        - { protocol: UDP, port: 53 }
        - { protocol: TCP, port: 53 }
    # The API server and the cloud price APIs. Narrow both to their
    # addresses in production.
    - to:
        - ipBlock:
            cidr: 0.0.0.0/0
      ports:
        - { protocol: TCP, port: 443 }
        - { protocol: TCP, port: 6443 }
```

Check the render against the restricted namespace before you install it:

```sh
helm repo add opencost https://opencost.github.io/opencost-helm-chart
helm template opencost opencost/opencost --version 2.5.33 --namespace opencost \
  -f opencost-values.yaml --skip-tests | kubectl apply --dry-run=server -n opencost -f -
```

<!-- gate: output -->
```text
networkpolicy.networking.k8s.io/opencost-opencost created (server dry run)
serviceaccount/opencost created (server dry run)
clusterrole.rbac.authorization.k8s.io/opencost created (server dry run)
clusterrolebinding.rbac.authorization.k8s.io/opencost created (server dry run)
service/opencost created (server dry run)
deployment.apps/opencost created (server dry run)
```

The same check on the chart's defaults shows what `restricted` refuses. This
warning is deliberate:

```sh
helm template opencost opencost/opencost --version 2.5.33 --namespace opencost \
  --skip-tests | kubectl apply --dry-run=server -n opencost -f -
```

<!-- gate: output -->
```text
serviceaccount/opencost created (server dry run)
configmap/opencost-ui-nginx-config created (server dry run)
clusterrole.rbac.authorization.k8s.io/opencost created (server dry run)
clusterrolebinding.rbac.authorization.k8s.io/opencost created (server dry run)
service/opencost created (server dry run)
Warning: would violate PodSecurity "restricted:latest": allowPrivilegeEscalation != false (containers "opencost", "opencost-ui" must set securityContext.allowPrivilegeEscalation=false), unrestricted capabilities (containers "opencost", "opencost-ui" must set securityContext.capabilities.drop=["ALL"]), runAsNonRoot != true (pod or containers "opencost", "opencost-ui" must set securityContext.runAsNonRoot=true), seccompProfile (pod or containers "opencost", "opencost-ui" must set securityContext.seccompProfile.type to "RuntimeDefault" or "Localhost")
deployment.apps/opencost created (server dry run)
```

The namespace also gets the baseline's default-deny. The chart's policy
above lists the exporter's allowed paths, and this one denies everything else
in the namespace:

```yaml
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny
  namespace: opencost
spec:
  podSelector: {}
  policyTypes: ["Ingress", "Egress"]
```

Save it as `opencost-default-deny.yaml`.

```sh
kubectl apply -f opencost-default-deny.yaml
```

<!-- gate: output -->
```text
networkpolicy.networking.k8s.io/default-deny created
```

Install it with the same values:

```sh
helm install opencost opencost/opencost --version 2.5.33 --namespace opencost \
  -f opencost-values.yaml
kubectl get pods -n opencost
```

OpenCost reads usage from Prometheus, and the exporter checks that Prometheus
when it starts. The values above point it at the ch.01 Service. Run the ch.01
stack first, so that Prometheus has the scrape jobs OpenCost reads. The lab run
did not have them, and the exporter did not reach Ready:

<!-- gate: output -->
```text
NAME                        READY   STATUS             RESTARTS     AGE
opencost-7c6fd4bf7d-s4zn4   0/1     CrashLoopBackOff   3 (6s ago)   100s
```

The exporter's log shows why. The lab's stand-in Prometheus answered its
queries but had only a self-scrape job, and OpenCost exits when Prometheus has
no running jobs:

<!-- gate: output -->
```text
# ...
Troubleshooting help available at: https://www.opencost.io/docs/integrations/prometheus
```

The lab did not show the state that follows a working scrape. It stopped at
the exit, so the pod's Ready state is not captured here.

Check how the render uses the credential. The Secret is a volume with one
item, and the mount that reads it is read-only. The render holds only the
reference, never the key:

```sh
helm template opencost opencost/opencost --version 2.5.33 --namespace opencost \
  -f opencost-values.yaml --skip-tests | grep -n -A4 'secretName: opencost-cloud-integration'
```

<!-- gate: output -->
```text
341:            secretName: opencost-cloud-integration
342-            items:
343-              - key: cloud-integration.json
344-                path: cloud-integration.json
```

The `readOnly` flag sits on the container's volume mount, a few lines above the
volume:

```sh
helm template opencost opencost/opencost --version 2.5.33 --namespace opencost \
  -f opencost-values.yaml --skip-tests | grep -n 'readOnly: true\|secretName: opencost-cloud-integration'
```

<!-- gate: output -->
```text
335:              readOnly: true
341:            secretName: opencost-cloud-integration
```

The exporter gets the flag as an environment variable. The chart's own
comment says cloud cost ingestion depends on valid integration credentials,
and this value is what switches it on:

```sh
helm template opencost opencost/opencost --version 2.5.33 --namespace opencost -f opencost-values.yaml --skip-tests | grep -n -A1 'CLOUD_COST_ENABLED'
```

<!-- gate: output -->
```text
316:            - name: CLOUD_COST_ENABLED
317-              value: "true"
```

The default render enables the MCP server. `grep -c 'name: mcp-server'` counts
two matches in it, and the same count on the values file is zero. The two
matches are the Service port and the container port:

```sh
helm template opencost opencost/opencost --version 2.5.33 --namespace opencost --skip-tests | grep -c 'name: mcp-server'
helm template opencost opencost/opencost --version 2.5.33 --namespace opencost -f opencost-values.yaml --skip-tests | grep -c 'name: mcp-server'
```

<!-- gate: output -->
```text
2
```

<!-- gate: output -->
```text
0
```

The chart's ClusterRole reads ConfigMaps, Pods, Nodes and more in every
namespace. It has no rule for Secrets, so OpenCost's own identity cannot read
the billing key through the API. Only the pod that mounts the key can read it.
ConfigMaps are readable cluster-wide, so keep secrets out of them
([03.02](../03-config-and-storage/02-secrets.md)).

```sh
helm template opencost opencost/opencost --version 2.5.33 --namespace opencost \
  -f opencost-values.yaml --skip-tests | awk '/^kind: ClusterRole$/{f=1} /^---/{f=0} f' | head -40
```

<!-- gate: output -->
```text
kind: ClusterRole
metadata:
  name: opencost
  labels:
    helm.sh/chart: opencost-2.5.33
    app.kubernetes.io/name: opencost
    app.kubernetes.io/instance: opencost
    app.kubernetes.io/version: "1.121.3"
    app.kubernetes.io/part-of: opencost
    app.kubernetes.io/managed-by: Helm
rules:
  - apiGroups: [""]
    resources:
      - configmaps
      - deployments
      - nodes
      - pods
      - services
      - resourcequotas
      - replicationcontrollers
      - limitranges
      - persistentvolumeclaims
      - persistentvolumes
      - namespaces
      - endpoints
    verbs:
      - get
      - list
      - watch
  - apiGroups:
      - extensions
    resources:
      - daemonsets
      - deployments
      - replicasets
    verbs:
      - get
      - list
      - watch
  - apiGroups:
# ...
```

Keep the Service `ClusterIP`, which is the chart's default. The UI is off, so
the Service exposes only the API, on port 9003:

```sh
kubectl get svc -n opencost
```

<!-- gate: output -->
```text
NAME       TYPE        CLUSTER-IP      EXTERNAL-IP   PORT(S)    AGE
opencost   ClusterIP   10.96.167.208   <none>        9003/TCP   11m
```

Reach the API with a port-forward, not an Ingress:

```sh
kubectl port-forward -n opencost svc/opencost 9003:9003
```

The namespace now holds both policies. This run checked that the API server
accepts them. It did not check that traffic is denied, because the lab
cluster's CNI was not confirmed to enforce NetworkPolicy. A CNI that does
enforce it is what makes the default-deny bite:

```sh
kubectl get networkpolicy -n opencost
```

<!-- gate: output -->
```text
NAME                POD-SELECTOR                      AGE
default-deny        <none>                            11m
opencost-opencost   app.kubernetes.io/name=opencost   11m
```

**Check your work.** From the repository root, `make lab-check CH=06.06` tells
you which points of this lab are done and which are not yet.
It covers steps 1 to 5. The later steps are scripts.

### 6. Headroom for fast scale-up

#### Why

A new node takes minutes to become ready on a cloud. The Cluster Autoscaler
FAQ gives the GCE figure: "In our experience, on GCE it usually takes 3 to 4
minutes from CA request to when pods can be scheduled on newly created
nodes". That is the FAQ authors' experience, not a measurement. The EKS best
practices say that nodes "can take multiple minutes to become available,
which can increase pod scheduling latency by an order of magnitude". The
autoscaler acts only once a Pod is Pending, so a burst that lands on a full
cluster waits for the whole node boot.

Headroom is idle capacity bought in advance. A placeholder Pod at low
priority holds CPU on a worker. When real work needs that CPU, the scheduler
preempts the placeholder, and the real Pod is scheduled in seconds, without
waiting for a node. The placeholder then waits as Pending, and that is the
signal that adds the next node.
[ch.04](04-autoscaling.md) covers the HPA side of the same burst.

#### Reserve it

The recorded steps ran in `labs/06-06-overprov.sh`, which builds a
three-node kind cluster of its own, with Pod Security `restricted` as the
cluster default. To follow by hand, use a cluster of that shape that you own.
The commands use these names:

```sh
CLUSTER=p06-06-headroom
NS=p06-06-headroom
AS=p06-06-autoscaler
KW=p06-06-kwok
SA=system:serviceaccount:p06-06-headroom:headroom-scaler
BURST=8
NODE_IMAGE=kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5
export KUBECONFIG="$PWD/kubeconfig"
```

This section saves each manifest it applies and shows it in full: `kind.yaml`,
`namespaces.yaml`, `networkpolicies.yaml`, `workloads.yaml`, `orders.yaml`,
`checkout.yaml`, `scaler.yaml` and `crons.yaml`. Every workload carries the
baseline, every image is pinned by digest, and each of the three namespaces
has a default-deny NetworkPolicy with one allow for DNS and the API server.
The exception is the part titled "The full loop with the Cluster Autoscaler"
(steps 19h to 19k). Its four manifests (`kwok-cluster.yaml`,
`kwok-controller.yaml`, `autoscaler.yaml` and `packed.yaml`) are long, and the
script holds them. That part is marked as script-only, and shows output.

Step 19b built the cluster. Its etcd runs with fsync off. That is safe only
for a disposable lab cluster, and this one is disposable. Run these from the
repository root. The cluster has one control-plane node and two workers. A
kubeadm patch on the API server loads the repository's Pod Security admission
configuration, which makes `restricted` the cluster default, and a second
patch turns etcd's fsync off:

```sh
cp full-guide/examples/security-lab/kind/pod-security-admission.yaml .
cat >kind.yaml <<YAML
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
name: $CLUSTER
nodes:
  - role: control-plane
    image: $NODE_IMAGE
    extraMounts:
      - hostPath: $PWD/pod-security-admission.yaml
        containerPath: /etc/kubernetes/policies/pod-security-admission.yaml
        readOnly: true
    kubeadmConfigPatches:
      - |
        apiVersion: kubeadm.k8s.io/v1beta4
        kind: ClusterConfiguration
        apiServer:
          extraArgs:
            - name: admission-control-config-file
              value: /etc/kubernetes/policies/pod-security-admission.yaml
          extraVolumes:
            - name: pod-security-config
              hostPath: /etc/kubernetes/policies
              mountPath: /etc/kubernetes/policies
              readOnly: true
              pathType: DirectoryOrCreate
      - |
        apiVersion: kubeadm.k8s.io/v1beta4
        kind: ClusterConfiguration
        etcd:
          local:
            extraArgs:
              - name: unsafe-no-fsync
                value: "true"
  - role: worker
    image: $NODE_IMAGE
  - role: worker
    image: $NODE_IMAGE
YAML
```

```sh
kind create cluster --config kind.yaml --kubeconfig "$KUBECONFIG" --wait 240s 2>&1 | grep -E 'Creating cluster|Set kubectl context'
kubectl get nodes
kubectl -n kube-system get pod -l component=etcd -o jsonpath='{.items[0].spec.containers[0].command}' | tr ',' '\n' | grep fsync
```

<!-- gate: output -->
```text
Creating cluster "p06-06-headroom" ...
Set kubectl context to "kind-p06-06-headroom"
# ...
NAME                            STATUS   ROLES           AGE   VERSION
p06-06-headroom-control-plane   Ready    control-plane   69s   v1.37.0
p06-06-headroom-worker          Ready    <none>          51s   v1.37.0
p06-06-headroom-worker2         Ready    <none>          50s   v1.37.0
# ...
"--unsafe-no-fsync=true"]
```

Step 19c created three namespaces, each labelled `restricted` for enforce,
audit and warn, and then measured the free CPU of each worker. The lab wrote
the same three documents with a loop. Save them as `namespaces.yaml`:

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: p06-06-headroom
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/enforce-version: latest
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/audit-version: latest
    pod-security.kubernetes.io/warn: restricted
    pod-security.kubernetes.io/warn-version: latest
---
apiVersion: v1
kind: Namespace
metadata:
  name: p06-06-autoscaler
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/enforce-version: latest
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/audit-version: latest
    pod-security.kubernetes.io/warn: restricted
    pod-security.kubernetes.io/warn-version: latest
---
apiVersion: v1
kind: Namespace
metadata:
  name: p06-06-kwok
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/enforce-version: latest
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/audit-version: latest
    pod-security.kubernetes.io/warn: restricted
    pod-security.kubernetes.io/warn-version: latest
```

```sh
kubectl apply -f namespaces.yaml
kubectl get ns "$NS" "$AS" "$KW" -L pod-security.kubernetes.io/enforce
```

<!-- gate: output -->
```text
namespace/p06-06-headroom created
namespace/p06-06-autoscaler created
namespace/p06-06-kwok created
NAME                STATUS   AGE   ENFORCE
p06-06-headroom     Active   0s    restricted
p06-06-autoscaler   Active   0s    restricted
p06-06-kwok         Active   0s    restricted
```

Each namespace then got a default-deny NetworkPolicy for ingress and egress,
and one allow for egress to DNS and to the API server. The API server's
address differs on every cluster, so the script reads it from the cluster. A
Pod reaches the API server through the `kubernetes` Service, and the network
plugin may see either that Service address or the endpoint behind it, so the
policy allows both. Nothing in the lab serves traffic, so there is no ingress
rule. The script first read the two addresses and their ports:

```sh
API_IP=$(kubectl get endpointslice -l kubernetes.io/service-name=kubernetes -o jsonpath='{.items[0].endpoints[0].addresses[0]}')
API_PORT=$(kubectl get endpointslice -l kubernetes.io/service-name=kubernetes -o jsonpath='{.items[0].ports[0].port}')
SVC_IP=$(kubectl get svc kubernetes -o jsonpath='{.spec.clusterIP}')
SVC_PORT=$(kubectl get svc kubernetes -o jsonpath='{.spec.ports[0].port}')
echo "API server endpoint port $API_PORT, Service port $SVC_PORT"
```

<!-- gate: output -->
```text
API server endpoint port 6443, Service port 443
```

Save the policies as `networkpolicies.yaml`. The file holds two addresses from
the documentation range, `203.0.113.10` in place of the `kubernetes` Service
address and `203.0.113.20` in place of the API server's own address. The
`sed` command in the next block puts the cluster's addresses into the copy it
applies. The ports are the ones the cluster printed above, 443 and 6443. On a
cluster that prints other ports, edit them in the file.

```yaml
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny
  namespace: p06-06-headroom
spec:
  podSelector: {}
  policyTypes: ["Ingress", "Egress"]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-dns-and-api-server
  namespace: p06-06-headroom
spec:
  podSelector: {}
  policyTypes: ["Egress"]
  egress:
    - to:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: kube-system
          podSelector:
            matchLabels:
              k8s-app: kube-dns
      ports:
        - {protocol: UDP, port: 53}
        - {protocol: TCP, port: 53}
    - to:
        - ipBlock: {cidr: 203.0.113.10/32}
      ports:
        - {protocol: TCP, port: 443}
    - to:
        - ipBlock: {cidr: 203.0.113.20/32}
      ports:
        - {protocol: TCP, port: 6443}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny
  namespace: p06-06-autoscaler
spec:
  podSelector: {}
  policyTypes: ["Ingress", "Egress"]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-dns-and-api-server
  namespace: p06-06-autoscaler
spec:
  podSelector: {}
  policyTypes: ["Egress"]
  egress:
    - to:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: kube-system
          podSelector:
            matchLabels:
              k8s-app: kube-dns
      ports:
        - {protocol: UDP, port: 53}
        - {protocol: TCP, port: 53}
    - to:
        - ipBlock: {cidr: 203.0.113.10/32}
      ports:
        - {protocol: TCP, port: 443}
    - to:
        - ipBlock: {cidr: 203.0.113.20/32}
      ports:
        - {protocol: TCP, port: 6443}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny
  namespace: p06-06-kwok
spec:
  podSelector: {}
  policyTypes: ["Ingress", "Egress"]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-dns-and-api-server
  namespace: p06-06-kwok
spec:
  podSelector: {}
  policyTypes: ["Egress"]
  egress:
    - to:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: kube-system
          podSelector:
            matchLabels:
              k8s-app: kube-dns
      ports:
        - {protocol: UDP, port: 53}
        - {protocol: TCP, port: 53}
    - to:
        - ipBlock: {cidr: 203.0.113.10/32}
      ports:
        - {protocol: TCP, port: 443}
    - to:
        - ipBlock: {cidr: 203.0.113.20/32}
      ports:
        - {protocol: TCP, port: 6443}
```

```sh
sed -e "s|203.0.113.10/32|$SVC_IP/32|" -e "s|203.0.113.20/32|$API_IP/32|" networkpolicies.yaml | kubectl apply -f -
kubectl get networkpolicy -A
```

<!-- gate: output -->
```text
networkpolicy.networking.k8s.io/default-deny created
networkpolicy.networking.k8s.io/allow-dns-and-api-server created
networkpolicy.networking.k8s.io/default-deny created
networkpolicy.networking.k8s.io/allow-dns-and-api-server created
networkpolicy.networking.k8s.io/default-deny created
networkpolicy.networking.k8s.io/allow-dns-and-api-server created
NAMESPACE           NAME                       POD-SELECTOR   AGE
p06-06-autoscaler   allow-dns-and-api-server   <none>         0s
p06-06-autoscaler   default-deny               <none>         0s
p06-06-headroom     allow-dns-and-api-server   <none>         0s
p06-06-headroom     default-deny               <none>         0s
p06-06-kwok         allow-dns-and-api-server   <none>         0s
p06-06-kwok         default-deny               <none>         0s
```

The orders, checkout and packed Deployments below are pause Pods like the
placeholders, at the default priority 0, and they carry the same baseline.
The filter that measures the free CPU is saved as `free.jq`:

```jq
def m: if endswith("m") then rtrimstr("m")|tonumber else (tonumber*1000) end;
.items[] | .metadata.name as $n | (.status.allocatable.cpu|m) as $a |
([$p[0].items[] | select(.spec.nodeName==$n and (.status.phase=="Running" or .status.phase=="Pending"))
  | .spec.containers[] | (.resources.requests.cpu // "0m") | m] | add // 0) as $r |
"\($n) allocatable=\($a)m requested=\($r)m free=\($a-$r)m"
```

```sh
kubectl get nodes -l '!node-role.kubernetes.io/control-plane' -o json >nodes.json
kubectl get pods -A -o json >pods.json
jq -r --slurpfile p pods.json -f free.jq nodes.json
```

<!-- gate: output -->
```text
p06-06-headroom-worker allocatable=4000m requested=100m free=3900m
p06-06-headroom-worker2 allocatable=4000m requested=100m free=3900m
```

Each worker has 3900m free. The lab used a unit of 195m, one twentieth of
that. An orders Pod asks for 11 units (2145m), a placeholder for 7 units
(1365m) and a checkout Pod for 2 units (390m). A worker ends up
holding one orders Pod, one placeholder and one checkout Pod, which is all 20
units, so its CPU requests read 100%. Two orders Pods never fit on one worker
(22 units), so a checkout burst fits only by preempting a placeholder. The
sizes do not force the two placeholders onto different workers. The
scheduler's default spreading does that, and step 19e checks it did.

Step 19d added the PriorityClass, a ServiceAccount and the overprovisioner
Deployment. The file is `workloads.yaml`, and the pause image is pinned by
digest:

```yaml
apiVersion: scheduling.k8s.io/v1
kind: PriorityClass
metadata:
  name: headroom-placeholder
value: -10
globalDefault: false
preemptionPolicy: Never
description: "Placeholder Pods that reserve headroom. Any Pod at priority 0 or higher preempts them."
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: headroom-workload
  namespace: p06-06-headroom
automountServiceAccountToken: false
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: overprovisioner
  namespace: p06-06-headroom
spec:
  replicas: 2
  selector:
    matchLabels:
      app: overprovisioner
  template:
    metadata:
      labels:
        app: overprovisioner
    spec:
      priorityClassName: headroom-placeholder
      serviceAccountName: headroom-workload
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65535
        runAsGroup: 65535
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: pause
          image: registry.k8s.io/pause:3.10.1@sha256:278fb9dbcca9518083ad1e11276933a2e96f23de604a3a08cc3c80002767d24c
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          resources:
            requests:
              cpu: 1365m
              memory: 16Mi
            limits:
              memory: 16Mi
```

The pause container writes no files, so the Pod mounts no emptyDir for `/tmp`.
The manifest is the one the lab applied.

```sh
kubectl apply -f workloads.yaml
```

<!-- gate: output -->
```text
priorityclass.scheduling.k8s.io/headroom-placeholder created
serviceaccount/headroom-workload created
deployment.apps/overprovisioner created
```

The ordinary load is two more Deployments, with the same ServiceAccount, the
same baseline and the same image. `orders.yaml` asks for 2145m per Pod:

```yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: orders
  namespace: p06-06-headroom
spec:
  replicas: 2
  selector:
    matchLabels:
      app: orders
  template:
    metadata:
      labels:
        app: orders
    spec:
      serviceAccountName: headroom-workload
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65535
        runAsGroup: 65535
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: pause
          image: registry.k8s.io/pause:3.10.1@sha256:278fb9dbcca9518083ad1e11276933a2e96f23de604a3a08cc3c80002767d24c
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          resources:
            requests:
              cpu: 2145m
              memory: 16Mi
            limits:
              memory: 16Mi
```

`checkout.yaml` is the Deployment that scales. Its Pods ask for 390m:

```yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: checkout
  namespace: p06-06-headroom
spec:
  replicas: 2
  selector:
    matchLabels:
      app: checkout
  template:
    metadata:
      labels:
        app: checkout
    spec:
      serviceAccountName: headroom-workload
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65535
        runAsGroup: 65535
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: pause
          image: registry.k8s.io/pause:3.10.1@sha256:278fb9dbcca9518083ad1e11276933a2e96f23de604a3a08cc3c80002767d24c
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          resources:
            requests:
              cpu: 390m
              memory: 16Mi
            limits:
              memory: 16Mi
```

```sh
kubectl apply -f orders.yaml -f checkout.yaml
kubectl -n "$NS" rollout status deploy/overprovisioner deploy/orders deploy/checkout --timeout=180s 2>&1 | tail -3
```

<!-- gate: output -->
```text
deployment.apps/orders created
deployment.apps/checkout created
Waiting for deployment "checkout" rollout to finish: 0 of 2 updated replicas are available...
Waiting for deployment "checkout" rollout to finish: 1 of 2 updated replicas are available...
deployment "checkout" successfully rolled out
```

Step 19e checked the reservation. There is one placeholder per worker, and
the CPU requests on the first worker are at 100%.

```sh
kubectl get priorityclass headroom-placeholder -o custom-columns=NAME:.metadata.name,VALUE:.value,PREEMPTION:.preemptionPolicy
kubectl -n "$NS" get pods -o custom-columns=NAME:.metadata.name,PRIORITY:.spec.priority,NODE:.spec.nodeName,PHASE:.status.phase --sort-by=.metadata.name
kubectl describe node "$CLUSTER-worker" | grep -A5 'Allocated resources' | grep -E 'Resource|cpu'
```

<!-- gate: output -->
```text
NAME                   VALUE   PREEMPTION
headroom-placeholder   -10     Never
# ...
NAME                              PRIORITY   NODE                      PHASE
checkout-5fcb645f67-2lpb7         0          p06-06-headroom-worker    Running
checkout-5fcb645f67-fq7kp         0          p06-06-headroom-worker2   Running
orders-75cc8c67c6-bc4lr           0          p06-06-headroom-worker    Running
orders-75cc8c67c6-zcslr           0          p06-06-headroom-worker2   Running
overprovisioner-b5fbbbf9b-5f5mw   -10        p06-06-headroom-worker2   Running
overprovisioner-b5fbbbf9b-jjtfl   -10        p06-06-headroom-worker    Running
# ...
$ kubectl describe node "$CLUSTER-worker" | grep -A5 'Allocated resources' | grep -E 'Resource|cpu'
  Resource           Requests   Limits
# ...
check: the two placeholders sit on different workers: ok
check: orders and checkout are Ready: ok
```

The value is -10, not the -1000 that the Kubernetes task page uses for its
placeholders. The Cluster Autoscaler FAQ explains the choice: "Priority -10
will be reserved for overprovisioning pods as it is the lowest priority that
triggers scaling clusters." The autoscaler's
`--expendable-pods-priority-cutoff` flag defaults to -10. Pods below that
cutoff are expendable, and the flag's help says they "don't cause scale up".
So a placeholder at -1000 would not trigger a scale-up at the default
setting. That is an inference from those two sources. The lab did not test
-1000.

The placeholders also set `preemptionPolicy: Never`, which [Part 04
covers](../04-scheduling/03-priority-and-preemption.md). Here it keeps a
placeholder from evicting anything: when the workers are full it waits as
Pending, and the autoscaler sees it.

**How much to reserve.** The lab sized its placeholders to fit its two
workers, which is a lab choice and no rule. The [EKS best practices][eks-cas]
call the amount "a careful business decision" and a trade of performance
against cost. One way they give to decide is to take the average scale-up
frequency and divide it by the time a new node takes. Their example: if a new
node is needed every 30 seconds and a node takes 30 seconds to provision, one
node of overprovisioning keeps an extra node always available. To help the
scheduler pick the best zone, they advise overprovisioning as many nodes as
the group has availability zones. The Cluster Autoscaler FAQ gives two ways to
set the size ([overprovisioning entry][ca-faq-overprov]). A static size comes from the size of
the pause Pods and the number of replicas, for example 2 additional cores. A size
proportional to the cluster, such as 20% of its resources, needs the
cluster-proportional-autoscaler, which changes the number of pause Pods as the
cluster grows and shrinks. The lab ran neither. Keep the placeholder's
`terminationGracePeriodSeconds` short as well. The Kubernetes
[priority and preemption page][pod-priority] says preemption victims get their
graceful termination period, which puts a gap between the preemption and the
scheduling of the burst, and suggests a small period for lower-priority Pods to
close it. The lab's placeholders left it at the default.

#### Spend it

Step 19f first waits for the three image pulls that step 19b started in the
background. A first recording of this lab scaled checkout while those pulls
were still running. Its Pods were scheduled after 75 seconds, not within
seconds. Pulls that share the host's slow disk and network are the likely
cause. This recording waits for them first. That wait is script-only: the
script starts the three pulls as background jobs in step 19b and waits for
them, so a reader following by hand has no such jobs. By hand, wait until
`kubectl -n "$NS" get pods` shows every Pod Running before you scale.

```sh
# script-only: waits for the background pulls that the script started in step 19b
wait; cat pull-*.log | cut -c1-120
```

<!-- gate: output -->
```text
Image is up to date for sha256:2ea1d0cf7765025c19515eea6e39f2e7579590ac152afee7e0f0ba02deede53d
Image is up to date for sha256:8b980198bbeeb7351c22f0a8ea4d4acd615911d101793c10355b8aafeaa29a13
Image is up to date for sha256:7551dbeefe0d9a88a7134dd903f97727315e9fd150b4aefa6da5dcf3a4757f2a
```

Then step 19f scaled checkout to `$BURST` replicas, which was 8 in this run.
The lab's poll saw 8 Ready checkout Pods 28 seconds after the scale command.

```sh
kubectl -n "$NS" scale deploy/checkout --replicas=$BURST
```

<!-- gate: output -->
```text
deployment.apps/checkout scaled
```

Eight checkout Pods are Running, and the two placeholders are Pending. The
checkout Pods have priority 0 and the placeholders -10.

```sh
kubectl -n "$NS" get pods -l 'app in (checkout,overprovisioner)' -o custom-columns=NAME:.metadata.name,PRIORITY:.spec.priority,NODE:.spec.nodeName,PHASE:.status.phase --sort-by=.spec.priority
```

<!-- gate: output -->
```text
NAME                              PRIORITY   NODE                      PHASE
overprovisioner-b5fbbbf9b-dbbhk   -10        <none>                    Pending
overprovisioner-b5fbbbf9b-hjxbh   -10        <none>                    Pending
checkout-5fcb645f67-2lpb7         0          p06-06-headroom-worker    Running
checkout-5fcb645f67-5vdhx         0          p06-06-headroom-worker    Running
checkout-5fcb645f67-dkvsg         0          p06-06-headroom-worker    Running
checkout-5fcb645f67-fp4vs         0          p06-06-headroom-worker2   Running
checkout-5fcb645f67-fq7kp         0          p06-06-headroom-worker2   Running
checkout-5fcb645f67-hbxkb         0          p06-06-headroom-worker2   Running
checkout-5fcb645f67-slgvz         0          p06-06-headroom-worker    Running
checkout-5fcb645f67-v4tpb         0          p06-06-headroom-worker2   Running
```

The Pods were scheduled by preemption. The events show four `Preempted`
events: two for the first placeholder and three for the second. They name the
two placeholders from step 19e (`5f5mw` and `jjtfl`). The ReplicaSet made the
two Pending placeholders above to replace them.

```sh
kubectl -n "$NS" get events --field-selector reason=Preempted -o custom-columns=REASON:.reason,POD:.involvedObject.name,MESSAGE:.message
```

<!-- gate: output -->
```text
REASON      POD                               MESSAGE
Preempted   overprovisioner-b5fbbbf9b-5f5mw   Preempted by pod 659bbe67-3311-4bbf-b36d-b9dba5aeb94e on node p06-06-headroom-worker2
Preempted   overprovisioner-b5fbbbf9b-5f5mw   Preempted by pod 9f14d79e-86cf-4943-a4a0-33186c7fe5be on node p06-06-headroom-worker2
Preempted   overprovisioner-b5fbbbf9b-jjtfl   Preempted by pod 9ae46a90-4ac6-406a-9eaf-a4ce888ad5c4 on node p06-06-headroom-worker
Preempted   overprovisioner-b5fbbbf9b-jjtfl   Preempted by pod aeffcd7b-91d3-463f-bfcc-eff8b20eab77 on node p06-06-headroom-worker
Preempted   overprovisioner-b5fbbbf9b-jjtfl   Preempted by pod 1d5b18e2-cc77-4031-a51b-ed94591d1b80 on node p06-06-headroom-worker
```

The two placeholders are now Pending, and the scheduler records why:

```sh
kubectl -n "$NS" get pods -l app=overprovisioner -o json | jq -r '.items[] | .metadata.name + " " + (.status.conditions[] | select(.type=="PodScheduled") | .status + " " + .reason + ": " + (.message | .[0:140]))'
```

<!-- gate: output -->
```text
overprovisioner-b5fbbbf9b-dbbhk False Unschedulable: 0/3 nodes are available: 1 node(s) had untolerated taint(s), 2 Insufficient cpu. preemption: not eligible due to preemptionPolicy=Never.
overprovisioner-b5fbbbf9b-hjxbh False Unschedulable: 0/3 nodes are available: 1 node(s) had untolerated taint(s), 2 Insufficient cpu. preemption: not eligible due to preemptionPolicy=Never.
```

Step 19g ended the burst. Checkout went to 0, and the placeholders came back
by themselves onto the workers. Checkout then went back to 2.

```sh
kubectl -n "$NS" scale deploy/checkout --replicas=0
kubectl -n "$NS" rollout status deploy/overprovisioner --timeout=180s
kubectl -n "$NS" get pods -l app=overprovisioner -o custom-columns=NAME:.metadata.name,NODE:.spec.nodeName,PHASE:.status.phase
kubectl -n "$NS" scale deploy/checkout --replicas=2
kubectl -n "$NS" rollout status deploy/checkout --timeout=180s
```

<!-- gate: output -->
```text
deployment.apps/checkout scaled
Waiting for deployment "overprovisioner" rollout to finish: 0 of 2 updated replicas are available...
Waiting for deployment "overprovisioner" rollout to finish: 1 of 2 updated replicas are available...
deployment "overprovisioner" successfully rolled out
NAME                              NODE                      PHASE
overprovisioner-b5fbbbf9b-dbbhk   p06-06-headroom-worker2   Running
overprovisioner-b5fbbbf9b-hjxbh   p06-06-headroom-worker    Running
# ...
deployment.apps/checkout scaled
Waiting for deployment "checkout" rollout to finish: 0 of 2 updated replicas are available...
Waiting for deployment "checkout" rollout to finish: 1 of 2 updated replicas are available...
deployment "checkout" successfully rolled out
# ...
check: both placeholders are Running again: ok
```

#### Measure it

The `lat` function reads each Pod's `creationTimestamp` and the
`lastTransitionTime` of its PodScheduled and Ready conditions, and prints the
difference in seconds. It takes a label selector and a UTC time from before
the scale command. The lab script sets it with
`T0=$(date -u +%Y-%m-%dT%H:%M:%SZ)` just before the scale command. The
function compares it as text with `creationTimestamp`, so it must use the same
format. Pod timestamps are whole seconds, so every latency here is rounded to
the second.

```sh
lat() { # lat SELECTOR SINCE: seconds from creationTimestamp to PodScheduled and to Ready
  kubectl -n "$NS" get pods -l "$1" -o json | jq -r --arg since "$2" '
    def t: fromdateiso8601;
    def secs: if . == null then "never" else "\(.)s" end;
    [.items[] | select(.metadata.creationTimestamp >= $since)
      | (.metadata.creationTimestamp|t) as $c
      | ([.status.conditions[]? | select(.type=="PodScheduled" and .status=="True") | .lastTransitionTime|t][0]) as $s
      | ([.status.conditions[]? | select(.type=="Ready" and .status=="True") | .lastTransitionTime|t][0]) as $r
      | {n: .metadata.name, node: (.spec.nodeName // "-"), s: (if $s then $s-$c else null end), r: (if $r then $r-$c else null end)}] as $p
    | ($p | sort_by(.n)[] | "\(.n)  scheduled after \(.s|secs)  Ready after \(.r|secs)  on \(.node)"),
      "\($p|length) Pods; slowest scheduled after \([$p[].s]|max|secs), slowest Ready after \([$p[].r]|max|secs); \($p|map(select(.r==null))|length) not Ready"'
}
```

```sh
lat app=checkout "$T0"
```

<!-- gate: output -->
```text
checkout-5fcb645f67-5vdhx  scheduled after 6s  Ready after 28s  on p06-06-headroom-worker
checkout-5fcb645f67-dkvsg  scheduled after 6s  Ready after 28s  on p06-06-headroom-worker
checkout-5fcb645f67-fp4vs  scheduled after 6s  Ready after 28s  on p06-06-headroom-worker2
checkout-5fcb645f67-hbxkb  scheduled after 6s  Ready after 27s  on p06-06-headroom-worker2
checkout-5fcb645f67-slgvz  scheduled after 6s  Ready after 27s  on p06-06-headroom-worker
checkout-5fcb645f67-v4tpb  scheduled after 6s  Ready after 28s  on p06-06-headroom-worker2
6 Pods; slowest scheduled after 6s, slowest Ready after 28s; 0 not Ready
```

The function counts only Pods created after the scale command. The two
checkout Pods from step 19e were already running, so they are not in this
output. That is why the output lists 6 Pods while the lab's poll counted 8
Ready Pods.

The three cases side by side, from the transcript's `lat` output:

| Step | Case | Pods | Scheduled after | Ready after |
|---|---|---|---|---|
| 19f | Headroom, burst preempts placeholders | 6 | 6 s | 27 to 28 s |
| 19k | Same burst again, autoscaler running | 6 | 2 s | 10 to 11 s |
| 19i | No headroom, autoscaler adds a fake node | 6 | 10 s | 10 s |

Preemption scheduled the burst in 2 to 6 seconds in this recording, and the
no-headroom case took 10. That gap is small, and the reason is the fake node.
It boots at once
and starts no containers, so 10 seconds is the autoscaler's decision time and
the scheduling, with no machine start-up in it. On a cloud, the same
no-headroom case also waits for the node to boot, which the CA FAQ puts at 3 to
4 minutes on GCE, and the lab did not measure that. The Ready column does not
compare across the rows either. The Pods on the fake node are Ready the moment
they are scheduled, while the Pods on the workers had to start a real
container on a slow host, so the Ready times are not a benchmark. Scheduled
latency is the number to read, and only for the preemption path.

Rows 19f and 19k are the same path, headroom and then preemption, but 19f was
scheduled after 6 seconds and 19k after 2. Across four recordings of this
lab, 19f was scheduled after 5 to 6, 11, 4 and 6 seconds, and 19k after 1, 1,
2 and 2. The lab did not find out why. 19f is the first preemption of its run, and
the lab host was slow, but this is an observation of order and not a measured
cause. The 11 seconds is longer than the 10 of the no-headroom case, so a fake
node is no floor to compare against, and the gap above is not a stable one.

The first recording of step 19f, which ran while the image pulls were still
going, was scheduled after 75 seconds. The pulls are the likely cause, and the
lab did not rerun that case to prove it. The step now waits for the pulls and
checks that the slowest Pod was scheduled within 30 seconds. The bound is 30
because one run took 11 seconds and failed a 10 second bound, and a cloud node
boot takes minutes.

#### The full loop with the Cluster Autoscaler

Step 19a checked the kind, kubectl and kwok downloads against their published
SHA-256 values before the lab used them.

The Cluster Autoscaler runs with the kwok provider. The provider makes fake
Node objects, so the lab needs no cloud account. Two parts are kwok-only: the
fake nodes, and the taint that the kwok README says the provider puts on its
template nodes by default (`kwok-provider=true:NoSchedule`). The lab sets
`nodes.skipTaint: true`, so the fake nodes take ordinary Pods. The provider
does not drain a node it deletes.

The provider is in the 1.36.2 tree of the autoscaler and gone from the
1.37.0 tree. The removal commit (6de93b94b4) says the clusterapi,
externalgrpc and kwok providers moved to the kubernetes-sigs/cluster-autoscaler
repository. The lab runs the v1.36.2 image, pinned by digest, against
Kubernetes 1.37.0, and the image's `--help` lists `kwok` among the values of
`--cloud-provider`. The kwok controller is v0.8.0.

This part is script-only. The kwok controller, the autoscaler and the packed
Deployment come from long manifests that live in the lab script, and are not
reproduced here, so a reader cannot apply them from this page. Run the script
to repeat it; the page shows the output.

Step 19h installed the kwok controller and the autoscaler. Their manifests
are in the lab script, so only the output is shown here.

```sh
docker exec "$CLUSTER-control-plane" crictl images 2>&1 | grep -E 'cluster-autoscaler|kwok|curl' | awk '{print $1, $3}'
kubectl apply --server-side -f kwok-cluster.yaml 2>&1 | grep -c -E 'serverside-applied' | sed 's/^/objects applied: /'
kubectl apply -f autoscaler.yaml
kubectl -n "$AS" rollout status deploy/cluster-autoscaler --timeout=300s
kubectl -n "$AS" logs deploy/cluster-autoscaler | grep -i -E 'kwok|node ?group|cloud provider' | cut -c1-200 | head -8
kubectl -n "$AS" get pods -o custom-columns=NAME:.metadata.name,PHASE:.status.phase,NODE:.spec.nodeName
kubectl -n "$KW" get pods -o custom-columns=NAME:.metadata.name,PHASE:.status.phase,NODE:.spec.nodeName
```

<!-- gate: output -->
```text
docker.io/curlimages/curl 7551dbeefe0d9
registry.k8s.io/autoscaling/cluster-autoscaler 2ea1d0cf77650
registry.k8s.io/kwok/kwok 8b980198bbeeb
# ...
objects applied: 14
# ...
deployment.apps/kwok-controller created
Waiting for deployment "kwok-controller" rollout to finish: 0 of 1 updated replicas are available...
deployment "kwok-controller" successfully rolled out
# ...
serviceaccount/cluster-autoscaler created
clusterrole.rbac.authorization.k8s.io/p06-06-cluster-autoscaler created
clusterrolebinding.rbac.authorization.k8s.io/p06-06-cluster-autoscaler created
role.rbac.authorization.k8s.io/cluster-autoscaler created
rolebinding.rbac.authorization.k8s.io/cluster-autoscaler created
configmap/kwok-provider-config created
configmap/kwok-provider-templates created
deployment.apps/cluster-autoscaler created
Waiting for deployment "cluster-autoscaler" rollout to finish: 0 of 1 updated replicas are available...
deployment "cluster-autoscaler" successfully rolled out
# ...
I1212 07:46:13.580434       1 cloud_provider_builder.go:30] Building kwok cloud provider.
I1212 07:46:13.580801       1 kwok_config.go:64] env variable 'KWOK_PROVIDER_CONFIGMAP' is empty (defaulting to 'kwok-provider-config')
I1212 07:46:13.580812       1 kwok_config.go:56] got current pod namespace 'p06-06-autoscaler'
W1212 07:46:13.583380       1 kwok_config.go:135] nodes.gpuConfig is empty or undefined
I1212 07:46:13.583397       1 kwok_config.go:56] got current pod namespace 'p06-06-autoscaler'
I1212 07:46:13.664922       1 node_instances_cache.go:156] Start refreshing cloud provider node instances cache
I1212 07:46:13.664953       1 node_instances_cache.go:168] Refresh cloud provider node instances cache finished, refresh took 15.839µs
I1212 07:46:23.665879       1 kwok_provider.go:68] ignoring node 'p06-06-headroom-control-plane' because it is not managed by kwok
# ...
NAME                                  PHASE     NODE
cluster-autoscaler-69cdc65bb4-g98r9   Running   p06-06-headroom-control-plane
NAME                               PHASE     NODE
kwok-controller-5fcc9b4678-lcdmt   Running   p06-06-headroom-control-plane
```

The autoscaler log shows the kwok provider loaded, and both pods run. The lab
applied 14 objects from kwok's release file, its CRDs, ClusterRole and
ClusterRoleBinding, with the binding pointed at the lab's own namespace. It
ran the controller in that restricted namespace, without the upstream
FlowSchema.

Step 19i removed the headroom and filled the workers with ordinary Pods,
named `packed`, each asking for the same CPU as a placeholder. The manifest is
in the lab script. Then checkout scaled up with nowhere to go.

```sh
kubectl -n "$NS" scale deploy/overprovisioner --replicas=0
kubectl apply -f packed.yaml
kubectl -n "$NS" rollout status deploy/packed --timeout=180s
kubectl -n "$NS" get pods -o custom-columns=NAME:.metadata.name,PRIORITY:.spec.priority,NODE:.spec.nodeName,PHASE:.status.phase --sort-by=.metadata.name | grep -v overprovisioner
kubectl -n "$NS" scale deploy/checkout --replicas=$BURST
kubectl -n "$NS" get pods -l app=checkout -o custom-columns=NAME:.metadata.name,NODE:.spec.nodeName,PHASE:.status.phase --sort-by=.metadata.creationTimestamp | tail -6
kubectl -n "$NS" get pods -l app=checkout --field-selector status.phase=Pending -o json | jq -r '.items[0] | .status.conditions[] | select(.type=="PodScheduled") | .reason + ": " + (.message | .[0:150])'
kubectl get nodes
lat app=checkout "$T1"
kubectl -n "$AS" logs deploy/cluster-autoscaler | grep -E 'Scale-up|scale-up|Expanding Node Group|Final scale-up plan' | cut -c1-220 | head -6
```

<!-- gate: output -->
```text
deployment.apps/overprovisioner scaled
deployment.apps/packed created
Waiting for deployment "packed" rollout to finish: 0 of 2 updated replicas are available...
Waiting for deployment "packed" rollout to finish: 1 of 2 updated replicas are available...
deployment "packed" successfully rolled out
# ...
NAME                        PRIORITY   NODE                      PHASE
checkout-5fcb645f67-7dtrb   0          p06-06-headroom-worker    Running
checkout-5fcb645f67-v7x28   0          p06-06-headroom-worker2   Running
orders-75cc8c67c6-bc4lr     0          p06-06-headroom-worker    Running
orders-75cc8c67c6-zcslr     0          p06-06-headroom-worker2   Running
packed-86898fd8d7-dfk2x     0          p06-06-headroom-worker2   Running
packed-86898fd8d7-dhpz5     0          p06-06-headroom-worker    Running
# ...
deployment.apps/checkout scaled
# ...
checkout-5fcb645f67-7hq4v   <none>                    Pending
checkout-5fcb645f67-8f54b   <none>                    Pending
checkout-5fcb645f67-kbqts   <none>                    Pending
checkout-5fcb645f67-mznnb   <none>                    Pending
checkout-5fcb645f67-xvnpn   <none>                    Pending
checkout-5fcb645f67-z44nr   <none>                    Pending
Unschedulable: 0/3 nodes are available: 1 node(s) had untolerated taint(s), 2 Insufficient cpu. preemption: 0/3 nodes are available: 1 Preemption is not helpful for
# ...
NAME                            STATUS   ROLES           AGE     VERSION
headroom-f8rgg                  Ready    <none>          1s      fake
p06-06-headroom-control-plane   Ready    control-plane   5m56s   v1.37.0
p06-06-headroom-worker          Ready    <none>          5m38s   v1.37.0
p06-06-headroom-worker2         Ready    <none>          5m37s   v1.37.0
# ...
checkout-5fcb645f67-7hq4v  scheduled after 10s  Ready after 10s  on headroom-f8rgg
checkout-5fcb645f67-8f54b  scheduled after 10s  Ready after 10s  on headroom-f8rgg
checkout-5fcb645f67-kbqts  scheduled after 10s  Ready after 10s  on headroom-f8rgg
checkout-5fcb645f67-mznnb  scheduled after 10s  Ready after 10s  on headroom-f8rgg
checkout-5fcb645f67-xvnpn  scheduled after 10s  Ready after 10s  on headroom-f8rgg
checkout-5fcb645f67-z44nr  scheduled after 10s  Ready after 10s  on headroom-f8rgg
6 Pods; slowest scheduled after 10s, slowest Ready after 10s; 0 not Ready
# ...
I1212 07:47:07.345173       1 waste.go:56] Expanding Node Group headroom would waste 41.50% CPU, 97.66% Memory, 69.58% Blended
I1212 07:47:07.345218       1 orchestrator.go:177] Final scale-up plan: [{headroom 0->1 (max: 2)}]
I1212 07:47:07.345245       1 executor.go:166] Scale-up: setting group headroom size to 1
```

The autoscaler's plan is `headroom 0->1 (max: 2)`, and the new node is named
`headroom-f8rgg` and reports the version `fake`. By the lab's poll, checkout
was Ready 10 seconds after the scale command. Its Pods ran on the fake node,
which starts no container, so they are Ready the moment they are scheduled.

Step 19j deleted the burst and watched the node go. The lab's autoscaler
runs with a 30 second unneeded time. The default is 10 minutes.

```sh
kubectl -n "$NS" delete deploy/checkout deploy/packed --wait=true
kubectl get nodes
kubectl -n "$AS" logs deploy/cluster-autoscaler | grep -i -E 'scale-down|removing node|Scale down' | cut -c1-200 | tail -4
```

<!-- gate: output -->
```text
deployment.apps "checkout" deleted from p06-06-headroom namespace
deployment.apps "packed" deleted from p06-06-headroom namespace
# ...
NAME                            STATUS   ROLES           AGE     VERSION
p06-06-headroom-control-plane   Ready    control-plane   6m43s   v1.37.0
p06-06-headroom-worker          Ready    <none>          6m25s   v1.37.0
p06-06-headroom-worker2         Ready    <none>          6m24s   v1.37.0
# ...
I1212 07:47:47.985431       1 actuator.go:176] Scale-down: removing empty node "headroom-f8rgg"
I1212 07:47:47.985593       1 actuator.go:296] Scale-down: waiting 5s before trying to delete nodes
I1212 07:47:47.994844       1 trigger.go:142] Autoscaler loop triggered immediately after a scale down
I1212 07:47:48.002557       1 trigger.go:142] Autoscaler loop triggered immediately after a scale down
```

The fake node was gone 46 seconds after the Deployments were deleted.

Step 19k ran the full loop. The workers were full again: step 19j had left no
fake node, and the placeholders came back first. The step printed where every
Pod sat and the CPU requests on the first worker, which are at 100%, so the
burst could only fit by preempting the placeholders. Then checkout scaled up
again, and the autoscaler added a node for the placeholders that the burst
displaced.

```sh
kubectl -n "$NS" scale deploy/overprovisioner --replicas=2
kubectl apply -f checkout.yaml
kubectl -n "$NS" rollout status deploy/overprovisioner deploy/checkout --timeout=180s
kubectl -n "$NS" get pods -o custom-columns=NAME:.metadata.name,PRIORITY:.spec.priority,NODE:.spec.nodeName,PHASE:.status.phase --sort-by=.metadata.name
kubectl describe node "$CLUSTER-worker" | grep -A5 'Allocated resources' | grep -E 'Resource|cpu'
kubectl -n "$NS" scale deploy/checkout --replicas=$BURST
lat app=checkout "$T3"
kubectl -n "$NS" get events --field-selector reason=Preempted -o json | jq -r --arg since "$T3" '.items[] | select(.metadata.creationTimestamp >= $since) | "\(.reason)  \(.involvedObject.name)  \(.message)"'
kubectl -n "$NS" get pods -l app=overprovisioner -o custom-columns=NAME:.metadata.name,NODE:.spec.nodeName,PHASE:.status.phase
kubectl get nodes --no-headers | wc -l | sed 's/^/nodes: /'
lat app=overprovisioner "$T3"
kubectl -n "$AS" logs deploy/cluster-autoscaler | grep -E 'Scale-up|scale-up|Expanding Node Group|Final scale-up plan' | cut -c1-220 | tail -4
```

<!-- gate: output -->
```text
deployment.apps/overprovisioner scaled
deployment.apps/checkout created
Waiting for deployment "overprovisioner" rollout to finish: 0 of 2 updated replicas are available...
Waiting for deployment "overprovisioner" rollout to finish: 1 of 2 updated replicas are available...
deployment "overprovisioner" successfully rolled out
deployment "checkout" successfully rolled out
# ...
NAME                              PRIORITY   NODE                      PHASE
checkout-5fcb645f67-6shvx         0          p06-06-headroom-worker2   Running
checkout-5fcb645f67-d6mh9         0          p06-06-headroom-worker    Running
orders-75cc8c67c6-bc4lr           0          p06-06-headroom-worker    Running
orders-75cc8c67c6-zcslr           0          p06-06-headroom-worker2   Running
overprovisioner-b5fbbbf9b-585gt   -10        p06-06-headroom-worker2   Running
overprovisioner-b5fbbbf9b-lkshw   -10        p06-06-headroom-worker    Running
  Resource           Requests   Limits
  cpu                4 (100%)   0 (0%)
# ...
deployment.apps/checkout scaled
# ...
checkout-5fcb645f67-488vs  scheduled after 2s  Ready after 10s  on p06-06-headroom-worker
checkout-5fcb645f67-hcs8r  scheduled after 2s  Ready after 11s  on p06-06-headroom-worker
checkout-5fcb645f67-nr5pt  scheduled after 2s  Ready after 10s  on p06-06-headroom-worker2
checkout-5fcb645f67-t56xt  scheduled after 2s  Ready after 11s  on p06-06-headroom-worker
checkout-5fcb645f67-w6j9b  scheduled after 2s  Ready after 10s  on p06-06-headroom-worker2
checkout-5fcb645f67-xsdl2  scheduled after 2s  Ready after 10s  on p06-06-headroom-worker2
6 Pods; slowest scheduled after 2s, slowest Ready after 11s; 0 not Ready
# ...
Preempted  overprovisioner-b5fbbbf9b-585gt  Preempted by pod b8c2c5f9-54bf-4a13-9685-72bc1ae351d7 on node p06-06-headroom-worker2
Preempted  overprovisioner-b5fbbbf9b-lkshw  Preempted by pod e8ce09ba-3a81-4c59-9e40-ff1ae30cc595 on node p06-06-headroom-worker
Preempted  overprovisioner-b5fbbbf9b-lkshw  Preempted by pod bb9a3b6d-5c0d-4cf0-8016-bfe4bfaf26b8 on node p06-06-headroom-worker
# ...
NAME                              NODE             PHASE
overprovisioner-b5fbbbf9b-c8tcb   headroom-qkpsl   Running
overprovisioner-b5fbbbf9b-f2bwh   headroom-qkpsl   Running
nodes: 4
# ...
overprovisioner-b5fbbbf9b-c8tcb  scheduled after 2s  Ready after 2s  on headroom-qkpsl
overprovisioner-b5fbbbf9b-f2bwh  scheduled after 2s  Ready after 2s  on headroom-qkpsl
2 Pods; slowest scheduled after 2s, slowest Ready after 2s; 0 not Ready
# ...
I1212 07:47:07.345245       1 executor.go:166] Scale-up: setting group headroom size to 1
I1212 07:48:04.359099       1 waste.go:56] Expanding Node Group headroom would waste 31.75% CPU, 99.22% Memory, 65.48% Blended
I1212 07:48:04.359161       1 orchestrator.go:177] Final scale-up plan: [{headroom 0->1 (max: 2)}]
I1212 07:48:04.359186       1 executor.go:166] Scale-up: setting group headroom size to 1
```

The six new checkout Pods were scheduled 2 seconds after they were created and
were Ready after 10 to 11 seconds. Three `Preempted` events, one for the first
placeholder and two for the second, were recorded after the scale command.
They show that the burst took the placeholders' room. The lab listed the
placeholders 12 seconds after the scale command. By then the autoscaler had
added the fake node `headroom-qkpsl`, the cluster had four nodes, and both
replacement placeholders were Running on the new node. They were scheduled 2
seconds after they were created. Step 19k shows the loop closing: the headroom that
the burst used is rebuilt on a new node, and the burst did not wait for it.

#### Raise it before the peak

Step 19l gave the scaling job its own ServiceAccount, in `scaler.yaml`. The
ServiceAccount does not mount its token by default. Its Role names one object,
the overprovisioner's `scale` subresource, and grants only `get` and
`patch`.

```yaml
apiVersion: v1
kind: ServiceAccount
metadata:
  name: headroom-scaler
  namespace: p06-06-headroom
automountServiceAccountToken: false
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: headroom-scaler
  namespace: p06-06-headroom
rules:
  - apiGroups: ["apps"]
    resources: ["deployments/scale"]
    resourceNames: ["overprovisioner"]
    verbs: ["get", "patch"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: headroom-scaler
  namespace: p06-06-headroom
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: Role
  name: headroom-scaler
subjects:
  - kind: ServiceAccount
    name: headroom-scaler
    namespace: p06-06-headroom
```

`crons.yaml` holds two CronJobs. Here is the first. Its Pod is the
one place that mounts the ServiceAccount token, because it must call the API
server, and the ServiceAccount is its own. The Pod sends that token to the API
server and patches the scale subresource, using the curl image pinned by
digest (curl 8.11.1). It runs on the control-plane node, because the workers
are full by design.

```yaml
apiVersion: batch/v1
kind: CronJob
metadata:
  name: headroom-before-peak
  namespace: p06-06-headroom
spec:
  schedule: "*/1 * * * *"
  timeZone: Etc/UTC
  concurrencyPolicy: Forbid
  startingDeadlineSeconds: 120
  successfulJobsHistoryLimit: 1
  failedJobsHistoryLimit: 1
  jobTemplate:
    spec:
      backoffLimit: 1
      activeDeadlineSeconds: 120
      ttlSecondsAfterFinished: 600
      template:
        spec:
          restartPolicy: Never
          serviceAccountName: headroom-scaler
          automountServiceAccountToken: true
          nodeSelector:
            node-role.kubernetes.io/control-plane: ""
          tolerations:
            - key: node-role.kubernetes.io/control-plane
              operator: Exists
              effect: NoSchedule
          securityContext:
            runAsNonRoot: true
            runAsUser: 100
            runAsGroup: 101
            seccompProfile:
              type: RuntimeDefault
          containers:
            - name: scale
              image: curlimages/curl:8.11.1@sha256:c1fe1679c34d9784c1b0d1e5f62ac0a79fca01fb6377cdd33e90473c6f9f9a69
              command: ["sh", "-c"]
              args:
                - |
                  sa=/var/run/secrets/kubernetes.io/serviceaccount
                  curl --silent --show-error --cacert $sa/ca.crt \
                    --header "Authorization: Bearer $(cat $sa/token)" \
                    --header "Content-Type: application/merge-patch+json" \
                    --request PATCH --data '{"spec":{"replicas":3}}' \
                    --output /dev/null --write-out "scale to 3: HTTP %{http_code}\n" \
                    https://kubernetes.default.svc/apis/apps/v1/namespaces/p06-06-headroom/deployments/overprovisioner/scale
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
```

`crons.yaml` also holds the second CronJob, `headroom-after-peak`. It is the
same manifest with three differences: its name, the schedule `30 18 * * 1-5`
and a target of 2 replicas in the `--data` value and in the message:

```yaml
apiVersion: batch/v1
kind: CronJob
metadata:
  name: headroom-after-peak
  namespace: p06-06-headroom
spec:
  schedule: "30 18 * * 1-5"
  timeZone: Etc/UTC
  concurrencyPolicy: Forbid
  startingDeadlineSeconds: 120
  successfulJobsHistoryLimit: 1
  failedJobsHistoryLimit: 1
  jobTemplate:
    spec:
      backoffLimit: 1
      activeDeadlineSeconds: 120
      ttlSecondsAfterFinished: 600
      template:
        spec:
          restartPolicy: Never
          serviceAccountName: headroom-scaler
          automountServiceAccountToken: true
          nodeSelector:
            node-role.kubernetes.io/control-plane: ""
          tolerations:
            - key: node-role.kubernetes.io/control-plane
              operator: Exists
              effect: NoSchedule
          securityContext:
            runAsNonRoot: true
            runAsUser: 100
            runAsGroup: 101
            seccompProfile:
              type: RuntimeDefault
          containers:
            - name: scale
              image: curlimages/curl:8.11.1@sha256:c1fe1679c34d9784c1b0d1e5f62ac0a79fca01fb6377cdd33e90473c6f9f9a69
              command: ["sh", "-c"]
              args:
                - |
                  sa=/var/run/secrets/kubernetes.io/serviceaccount
                  curl --silent --show-error --cacert $sa/ca.crt \
                    --header "Authorization: Bearer $(cat $sa/token)" \
                    --header "Content-Type: application/merge-patch+json" \
                    --request PATCH --data '{"spec":{"replicas":2}}' \
                    --output /dev/null --write-out "scale to 2: HTTP %{http_code}\n" \
                    https://kubernetes.default.svc/apis/apps/v1/namespaces/p06-06-headroom/deployments/overprovisioner/scale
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
```

Both set `timeZone` to `Etc/UTC`. Without it, the controller manager's local
time zone is used. `concurrencyPolicy: Forbid` stops two runs from
overlapping, and `startingDeadlineSeconds` drops a run that missed its time by
more than two minutes. The cluster reports the two CronJobs like this:

```sh
kubectl apply -f scaler.yaml -f crons.yaml
kubectl -n "$NS" get cronjob -o custom-columns=NAME:.metadata.name,SCHEDULE:.spec.schedule,TIMEZONE:.spec.timeZone,SUSPEND:.spec.suspend
```

<!-- gate: output -->
```text
serviceaccount/headroom-scaler created
role.rbac.authorization.k8s.io/headroom-scaler created
rolebinding.rbac.authorization.k8s.io/headroom-scaler created
cronjob.batch/headroom-before-peak created
cronjob.batch/headroom-after-peak created
NAME                   SCHEDULE        TIMEZONE   SUSPEND
headroom-after-peak    30 18 * * 1-5   Etc/UTC    false
headroom-before-peak   */1 * * * *     Etc/UTC    false
```

The before-peak schedule runs every minute here, so the test finishes quickly.
The script's comment suggests a real peak at 09:00 on weekdays. It would raise
the headroom at `50 8 * * 1-5` and lower it again at `30 18 * * 1-5`. Set the
raise early enough for the extra node to be ready, which on a cloud means the
minutes of node boot time from the start of this section.

Step 19m checked what the ServiceAccount can do. The first four answers are
the grants. The last command is a refusal the lab expects.

```sh
kubectl auth can-i patch deployments/overprovisioner --subresource=scale -n "$NS" --as="$SA"
kubectl auth can-i patch deployments/checkout --subresource=scale -n "$NS" --as="$SA"
kubectl auth can-i delete pods -n "$NS" --as="$SA"
kubectl auth can-i get secrets -n "$NS" --as="$SA"
```

<!-- gate: output -->
```text
yes
no
no
no
```

The deliberate refusal: the same ServiceAccount cannot scale checkout.

```sh
kubectl -n "$NS" scale deploy/checkout --replicas=0 --as="$SA"
```

<!-- gate: output -->
```text
Error from server (Forbidden): deployments.apps "checkout" is forbidden: User "system:serviceaccount:p06-06-headroom:headroom-scaler" cannot get resource "deployments" in API group "apps" in the namespace "p06-06-headroom"
```

The message names the first call that failed. `kubectl scale` reads the
Deployment before it patches the scale subresource, and the Role gives no
access to the Deployment itself, so it stops at the read.

Step 19n let the CronJob fire. A Job completed 98 seconds after the wait
began. The time depends on where in the minute the wait began, because the
schedule is every minute, and on the Pod's start; it was 9, 26, 69 and 98
seconds in four recordings. The overprovisioner went to 3. Then the lab
suspended the before-peak CronJob, so it would not fire again, and ran the
after-peak one by hand.

In the second command, set `JOB` first: it is the name of a Job that the first
command lists with `1` under `SUCCEEDED`.

```sh
kubectl -n "$NS" get jobs -o custom-columns=NAME:.metadata.name,SUCCEEDED:.status.succeeded,OWNER:.metadata.ownerReferences[0].name
kubectl -n "$NS" logs job/"$JOB"
kubectl -n "$NS" get deploy overprovisioner -o custom-columns=NAME:.metadata.name,REPLICAS:.spec.replicas
```

<!-- gate: output -->
```text
NAME                            SUCCEEDED   OWNER
headroom-before-peak-29951029   1           headroom-before-peak
scale to 3: HTTP 200
NAME              REPLICAS
overprovisioner   3
```

```sh
kubectl -n "$NS" patch cronjob headroom-before-peak -p '{"spec":{"suspend":true}}'
kubectl -n "$NS" create job lower-headroom-now --from=cronjob/headroom-after-peak
kubectl -n "$NS" wait --for=condition=Complete job/lower-headroom-now --timeout=240s
kubectl -n "$NS" get deploy overprovisioner -o custom-columns=NAME:.metadata.name,REPLICAS:.spec.replicas
```

<!-- gate: output -->
```text
cronjob.batch/headroom-before-peak patched
job.batch/lower-headroom-now created
job.batch/lower-headroom-now condition met
NAME              REPLICAS
overprovisioner   2
```

A CronJob runs a Job on a fixed schedule. KEDA's cron scaler is a
sourced alternative that was not run here. Its trigger takes an IANA time
zone, a `start` and an `end` cron expression, and a `desiredReplicas` value,
and it holds the target at that count between the two. Scale-down after the
window waits for `cooldownPeriod`. Its page warns that the scaler "is not
designed to trigger periodic or recurring execution of tasks", so it fits a
replica count held over a window better than a one-off scale call. For
off-hours scale-to-zero, the page says to set `minReplicaCount: 0`, and not to
set `desiredReplicas` to 0.

#### Traps

- Karpenter may treat preferred affinities as required. The Kubernetes task
  page warns that a placeholder Deployment with preferred anti-affinity then
  sets a minimum node count. The Karpenter scheduling docs say it starts by
  treating preferences as required and relaxes them one at a time when
  they cannot be met, so test your own placeholders. The lab's have no
  affinity.
- Spread constraints and PodDisruptionBudgets on the real workload change
  where its Pods land, and so where the headroom is needed.
- Headroom costs its full size all day. A flat placeholder bought for the
  peak is paid for every hour of the week.
- Right-size the requests first
  ([section 2](#2-the-right-sized-block-before-after)). A placeholder
  reserves whatever the requests say, and oversized requests reserve air.

#### Tear down

Step 19o deleted the lab cluster with `kind delete cluster --name "$CLUSTER"`,
and the lab's checks ended with `checks failed: 0`.

```sh
kind delete cluster --name "$CLUSTER"
kind get clusters 2>&1 | grep -c "^$CLUSTER$" | sed 's/^/clusters named like this one: /'
```

<!-- gate: output -->
```text
Deleting cluster "p06-06-headroom" ...
Deleted nodes: ["p06-06-headroom-worker" "p06-06-headroom-control-plane" "p06-06-headroom-worker2"]
clusters named like this one: 0
```

The final run of this section took about 13 minutes on the lab host, a
four-core laptop. Pod timestamps are whole seconds, so the latencies above
are too.

#### Cited, not run

The lab did not run the items below. Each one names the source the section
relies on instead.

- **The KEDA cron scaler.** The CronJob above does the same job in the lab.
  The trigger fields and the cooldown behaviour come from the
  [KEDA cron scaler page][keda-cron].
- **Karpenter.** The lab ran the Cluster Autoscaler only. The warning that
  Karpenter treats preferred affinities as required is from the Kubernetes
  [overprovisioning task][k8s-overprov]. The [Karpenter scheduling
  docs][karpenter-sched] add that it relaxes preferences one at a time when
  it cannot meet them. Neither was tested here.
- **A real cloud node.** The lab used no cloud account. The node boot times in
  the first part of this section come from the Cluster Autoscaler FAQ and the
  EKS best practices, and the lab did not measure them. See the
  [FAQ][ca-faq-speed] and the [EKS best practices][eks-cas].
- **The autoscaler's capacity buffer flags.** Version 1.36.2 lists
  `capacity-buffer-controller-enabled` and
  `capacity-buffer-pod-injection-enabled` in its [flag table][ca-faq-flags].
  They are a newer, native way to reserve headroom, and the lab used the
  pause-Pod method instead.
- **A -1000 placeholder.** The lab did not test it. The claim that it never
  triggers a scale-up is an inference from the FAQ's -10 and from the
  `--expendable-pods-priority-cutoff` default.

### 7. Load, the knee and the headroom arithmetic

**Run it with its script.** The blocks in this section show what
[labs/06-06-load.sh](../examples/security-lab/labs/06-06-load.sh) runs, so do
not paste them as they stand.

Section 1 measured what catalog uses under a curl loop. This section asks
the other question: how much one Pod can carry before its latency climbs, and
what that means for node counts. Section 6 covers the placeholders that hold
headroom. Scheduled scaling, which raises headroom before a known peak, is in
[Raise it before the peak](#raise-it-before-the-peak) (steps 19l to 19n).

Unlike section 6, these sections do not show their manifests. The script
holds `namespace.yaml`, `sut.yaml`, `k6-job.yaml` and `mon.yaml`, and the
parts below show output and excerpts. The note at the start of this part says
what the manifests contain.

#### The service under test

The service is a Python standard-library server that handles one request at a
time. Each request sleeps for an exponentially distributed time with a mean of
20 ms, capped at ten times the mean. The handler sleeps rather than computes,
so the capacity comes from the sleep and not from the host CPU. A real service
has a CPU-bound capacity, and the method below is the same for it.

One worker with a 20 ms mean gives at most 50 requests per second. The closed
run in step 19r measures 47.5, a little under that.

Step 19q applied the script as a ConfigMap. Its handler and its server
settings are these lines of `svc.py`:

<!-- gate: output -->
```text
MEAN = float(os.environ.get("MEAN_MS", "20")) / 1000
rnd = random.Random(1)
# ...
        else:
            time.sleep(min(rnd.expovariate(1 / MEAN), 10 * MEAN))
# ...
class Server(http.server.HTTPServer):
    request_queue_size = 1024                       # the default of 5 would hide the queue
```

The baseline and the six NetworkPolicies are in step 19p. Section 6
explains the pattern under [Reserve it](#reserve-it), and the lab applies the
same shape here.

#### Closed and open models

A closed model keeps a fixed number of virtual users (VUs). Each one starts
its next iteration only when its last one finishes. The k6 page on the two
models says that the "execution time of each iteration dictates the number of
iterations executed". An open model starts iterations at a fixed rate, and
the page says that "VUs arrive independently of iteration completion". In k6,
`constant-vus` is the page's example of a closed-model executor. The page
says the open model is implemented by two arrival-rate executors,
[`constant-arrival-rate`][k6-car] and `ramping-arrival-rate`. The
[executors page][k6-executors] defines `shared-iterations`,
`per-vu-iterations`, `constant-vus` and `ramping-vus` in terms of a number of
VUs, which is the closed shape, and the lab's stall request uses
`per-vu-iterations`. The [open and closed
models][k6-models] page names the closed model's problem coordinated omission.

Step 19q prints `load.js`. Its closed scenario and its open helper are these
lines:

<!-- gate: output -->
```text
const URL = 'http://sut:8080/';
const mode = __ENV.MODE;
const rates = (__ENV.RATES || '').split(',').filter(Boolean).map(Number);
# ...
const open = (rate, duration, startTime) => ({
  executor: 'constant-arrival-rate', rate, timeUnit: '1s', duration, startTime,
  preAllocatedVUs: 20, maxVUs: 100, exec: 'hit',
});
const scenarios = {};
const seconds = {};
if (mode === 'sat') {            // closed model: 20 VUs, each waits for its last answer
  scenarios.sat = { executor: 'constant-vus', vus: 20, duration: '20s', exec: 'hit' };
  seconds.sat = 20;
}
if (mode === 'over') {           // open model above the capacity
  scenarios.over = open(rates[0], '15s', '0s');
  seconds.over = 15;
}
```

The script's `handleSummary` function prints one `LOAD` line for each
scenario. It gives the offered rate, the completed requests per second, the
request count, the p50, p95, p99 and maximum in milliseconds, and the
dropped iterations. `done_per_s` is the request count divided by the scenario
length. Requests still queued when the scenario ends finish afterwards, so in
overload it can exceed the capacity (54.9 against 47.5 in step 19s). Read it
as a count, not a service rate. The same effect makes the capacity from the
closed run a little high, good to about 2 percent: the 20 requests still
queued at the end need about 0.4 s more, so 951 requests took about 20.4 s,
which is 46.6 per second. The script also defines `k6run RUN MODE RATES GATE`, a
shell function. It fills in `k6-job.yaml`, applies the Job, waits for it and
saves its log. A reader following by hand needs the same Job, and cannot run
`k6run` without the script.

Step 19r ran the closed model with 20 VUs and no pause:

```sh
# script-only: k6run is a function in labs/06-06-load.sh
k6run sat sat "" ""
kubectl -n "$NS" get job k6-sat
grep '^LOAD' sat.log
```

<!-- gate: output -->
```text
NAME     STATUS     COMPLETIONS   DURATION   AGE
k6-sat   Complete   1/1           28s        30s
LOAD sat offered_per_s=n/a done_per_s=47.5 requests=951 p50_ms=424 p95_ms=591 p99_ms=684 max_ms=763 dropped=0
```

The capacity is 47.5 requests per second. With 20 users, 20 requests are
always in the system, so each one waits behind the 19 ahead of it. Its time
is 20 / C. The shell variable `CAP` holds the 47.5 that the script read from
the `LOAD` line:

```sh
echo "capacity C = $CAP requests per second; the 20 users keep 20 requests in the queue, so every request waits for the 19 ahead of it: 20 / C = $(awk -v c="$CAP" 'BEGIN{printf "%.0f", 20/c*1000}') ms"
```

<!-- gate: output -->
```text
capacity C = 47.5 requests per second; the 20 users keep 20 requests in the queue, so every request waits for the 19 ahead of it: 20 / C = 421 ms
```

This is Little's law, N = X x R: N requests in the system, at a throughput X,
each spend R in it. With N = 20 and X = C, R is 20 / C. So the closed run's
throughput gives the capacity, and the other scenarios use it. Its latency is
set by the user count (20 / C, about 0.4 s here) and says nothing about
latency at a given arrival rate, so it cannot find the knee or size node
counts. The number is not wrong. It answers "how long does a user wait with 20
users".

Step 19s offers an open load at 1.3 times the capacity, 62 requests per second
for 15 s. The gate is `p(95)<250`. The step is labelled deliberate, because it
shows a threshold stopping the run:

```sh
echo "arrival rate: 1.3 x $CAP = $OVER requests per second, for 15 s, with p(95)<250 ms as the gate"
k6run over over "$OVER" 'p(95)<250'
grep '^LOAD' over.log
echo "k6 exit code: $(kubectl -n "$NS" get pod -l job-name=k6-over -o jsonpath='{.items[0].status.containerStatuses[0].state.terminated.exitCode}')"
kubectl -n "$NS" get job k6-over
```

<!-- gate: output -->
```text
arrival rate: 1.3 x 47.5 = 62 requests per second, for 15 s, with p(95)<250 ms as the gate
LOAD over offered_per_s=62.0 done_per_s=54.9 requests=823 p50_ms=1067 p95_ms=1967 p99_ms=2017 max_ms=2057 dropped=108
k6 exit code: 99
NAME      STATUS   COMPLETIONS   DURATION   AGE
k6-over   Failed   0/1           24s        24s
```

Same service, two runs back to back: 0.6 s at p95 in the closed run and 2.0 s
in the open run. The open run keeps the arrival schedule, so it shows
the queue. The [thresholds][k6-thr] page explains the gate, and k6 exits with
code 99 when a threshold fails.

A note on `dropped_iterations`: in k6 it counts iterations that were not
started because no VU was free (the arrival-rate executors). Here it is 108.
So k6 could not keep the schedule it was asked for, and the load the service
got was not the load the script named. Read that count before the percentiles.

The limit that matters at the knee is `preAllocatedVUs`, not `maxVUs`. The
[arrival-rate VU allocation][k6-alloc] page says that the number of
pre-allocated VUs determines how many iterations k6 can start. The lab sets
`preAllocatedVUs: 20` and `maxVUs: 100`. At 48 per second the largest latency
is 791 ms, so at most about 48 x 0.79 = 38 requests were in flight, well under
100, yet 16 iterations were dropped. By Little's law the mean number in flight
is the rate times the mean latency. Taking the median of 463 ms for the mean
gives 48 x 0.46 s = 22, above the 20 that were ready. The same holds in the
open stall run below, where 3 s of stall at 14 per second puts 42 requests in
flight. Size `preAllocatedVUs` to at least the rate times the worst latency
you expect (here 52 x 1 s, about 52) and keep `maxVUs` above it. The sweep
rows from 43 to 52 per second and the 12 drops in the stall run carry this
caveat: the generator's own limit shaped them. This is an inference from the
arithmetic. The lab was not re-run with a larger `preAllocatedVUs`.

#### The knee

Step 19t runs seven open-model rates, 20 s each, 25 s apart, so each queue
drains before the next. The rates are 0.2, 0.4, 0.6, 0.8, 0.9, 1.0 and 1.1
times the measured capacity: `10,19,28,38,43,48,52` per second. The script
runs them as one Job, `k6run sweep sweep "$RATES" ""`, and also starts a
background `docker stats` sample for the footprint note. The table copies the
seven `LOAD` lines of the step:

| Offered per second | p50 ms | p95 ms | p99 ms | Dropped |
|---|---|---|---|---|
| 10.0 | 15 | 63 | 96 | 0 |
| 19.0 | 16 | 72 | 124 | 0 |
| 28.0 | 22 | 83 | 110 | 0 |
| 38.0 | 35 | 127 | 170 | 0 |
| 43.0 | 78 | 373 | 470 | 2 |
| 48.0 | 463 | 681 | 745 | 16 |
| 52.0 | 407 | 843 | 945 | 26 |

The lab's rule for the knee is its own choice, not a standard. A production
alternative is the highest rate whose p95 stays under the SLO. The knee is the
first rate whose p95 is above three times the p95 at the lowest rate. Three
times 63 ms is 189 ms, and the first rate above that is 43 per second, where
p95 is 373 ms. The planning rate is the last rate before the knee, 38 per
second. That is 80 percent of the measured 47.5 (38 / 47.5 = 0.80).

```sh
# script-only: p95.txt holds the rate and the p95 of each LOAD line
read -r R0 P0 <p95.txt
KNEE=$(awk -v p0="$P0" '$2 > 3*p0 {print $1; exit}' p95.txt)
PLAN=$(awk -v p0="$P0" '$2 > 3*p0 {exit} {r=$1} END{print r}' p95.txt)
echo "p95 at the lowest rate ($R0 per second): $P0 ms; the knee is the first rate above 3 x $P0 = $((3*P0)) ms: ${KNEE:-none} per second"
echo "planning rate, the last rate below the knee: $PLAN requests per second per Pod"
```

<!-- gate: output -->
```text
p95 at the lowest rate (10.0 per second): 63 ms; the knee is the first rate above 3 x 63 = 189 ms: 43.0 per second
planning rate, the last rate below the knee: 38.0 requests per second per Pod
```

The planning rate is below the knee for a reason. At 38 per second p95 is
127 ms. At 43 it is 373 ms, and at 48 it is 681 ms with dropped iterations.
A plan at the knee leaves no room for a burst. The per-Pod number from this
section is the input for an autoscaling target.
[Autoscaling](04-autoscaling.md) sets the HPA target, and a measured planning
rate like this one is what that choice should rest on.

This sweep has a caveat. Each step ran 20 s, with one run per rate, against a
lab service with a known distribution. The script derives every rate from the
capacity it measures, so another host prints other numbers. A real service
needs longer steps and repeated runs.

#### Utilisation and waiting time

Utilisation is the share of a worker's capacity that the offered load uses:
rho = rate / C. The lab measured C = 47.5 requests per second in the closed
run (step 19r: "capacity C = 47.5 requests per second"). So the planning rate
of 38 per second is rho = 0.80, and the knee at 43 per second is rho = 0.905.

The open sweep of step 19t, above, gives the table below. Rho is shown to
three places. The other columns use the unrounded value.

| Rate per s | rho   | 1/(1 - rho) | p95 ms | p95 / 63 ms |
|-----------:|------:|------------:|-------:|------------:|
| 10.0       | 0.211 | 1.27        | 63     | 1.0         |
| 19.0       | 0.400 | 1.67        | 72     | 1.1         |
| 28.0       | 0.589 | 2.44        | 83     | 1.3         |
| 38.0       | 0.800 | 5.00        | 127    | 2.0         |
| 43.0       | 0.905 | 10.6        | 373    | 5.9         |
| 48.0       | 1.011 | none        | 681    | 10.8        |
| 52.0       | 1.095 | none        | 843    | 13.4        |

The 1/(1 - rho) value at 43 per second is about 10, not an exact figure,
because C is good to about 2 percent. Rates 48 and 52 are above the capacity,
so no steady state exists there. The queue grows for as long as the load
lasts. The 681 and 843 ms values belong to a 20 s step, and a longer step
would show larger values.

For the simplest queue the waiting time has a known form. With Poisson
arrivals, exponential service and one server (M/M/1), the time a request
spends in the system is exponential, with mean (1/mu) / (1 - rho) [Bristol,
eq. (7)][bristol-q]. The lab's service time, 1/mu, is 21 ms (1000 / 47.5, from
the capacity). The multiplier 1/(1 - rho) is the mean time in the system
divided by the service time. It is 5 at 80 percent, 10 at 90 percent and 20 at
95 percent. Each step from 80 to 90 percent, and from 90 to 95 percent,
doubles it. Latency climbs well before 100 percent because the wait is the
multiplier, not the capacity.

The fit to the lab is weaker. M/M/1 assumes Poisson arrivals. k6's
constant-arrival-rate executor spaces its iteration starts fractionally, about every 1/rate ([k6
executor][k6-car]), which I read as regular arrivals. The arrival term in
Kingman's approximation, ca, is then near 0, and the figures below take ca =
0. Kingman's heavy-traffic formula for the mean wait is (rho / (1 - rho)) x
((ca^2 + cs^2) / 2) x E[S] ([Zukerman, eq. (502)][zukerman]; [Kingman
1961][kingman61]). The lab's service time is exponential, capped at ten times
its mean, so cs is near 1. The cap cuts only e^-10, about 0.005 percent of
draws. With ca = 0 the wait is half the M/M/1 value. The mean time in the
system is then 21 ms x (1 + 0.5 rho / (1 - rho)): 24, 28, 36, 63 and 122 ms at
10, 19, 28, 38 and 43 per second. The M/M/1 mean is 21 ms / (1 - rho): 27,
35, 51, 105 and 222 ms. Its p95 is ln 20 (3.0) times that mean: 80, 105, 154,
315 and 666 ms at the same rates. The observed p95 is 63, 72, 83, 127 and 373
ms, below the M/M/1 p95 at every rate. Regular arrivals predict that. One
other thing pushes the observed values down: each step is 20 s from an empty
queue, which is short of steady state at rho 0.9. The uncertainty in C works
the other way. C is good to about 2 percent, and a lower C raises the
predicted wait (at rho 0.9, 1/(1 - rho) moves from 10.6 to about 13), so it
widens the gap and cannot explain it. Read the comparison as shape, not as a
test of regular against Poisson arrivals.
Bursty arrivals sit nearer M/M/1, so an even-arrival lab flatters the
service.

Kingman's formula is a heavy-traffic approximation. It is a guide to shape
near rho = 1, not an exact value at rho = 0.2. Step 19t prints percentiles and
no means. The Kingman values are means and the observed values are p95s, so
the two are not a fit, and this text does not claim one. What the lab does
show is the shape. From 10 to 43 per second the observed p95 grows 5.9 times,
and the M/M/1 p95 grows 8.3 times.

Little's law, L = lambda W ([Little 1961][little61]), is already in use for
the VU count above. Applied to these means, at 38 per second the Kingman mean
of 63 ms gives 2.4 requests in the system, and at 43 per second the mean of
122 ms gives 5.2. M/M/1 gives 4.0 and 9.6. The in-flight bound above extends
to the other rates: the rate times the largest latency of the step is 38 x
0.206 = 7.8 at 38 per second, with 0 drops, and 43 x 0.499 = 21.5 at 43 per
second, with 2 drops. The run had 20 preAllocatedVUs. The bound agrees with
the drop counts. It does not prove them, because each maximum is one sample.

For planning, the 80 percent rate is the 5 times point. The zone-loss plan
leaves 37.5 requests per second on each Pod after a zone loss (step 19v), so
rho = 0.79 and the multiplier is 4.75. That is still on the steep part of the
curve. The N+1 and zone-loss arithmetic below scales out from the knee
measured per Pod, and the HPA target is set in
[Autoscaling](04-autoscaling.md). The curve here is for one worker in one Pod.
A Pod with several workers, or several Pods behind one balancer, is another
curve.

#### Coordinated omission

Step 19u runs a 3 s stall under two generators at the same time. The stall is
one request that blocks the service's only worker, and it starts at t = 8 s.
The closed generator has 2 users with a 100 ms pause. The open generator
sends 14 requests per second, the scheduled rate less any dropped iterations.

```sh
echo "the service stalls for 3 s at t=8 s; the open arrivals are $STALLRATE per second and the closed model has 2 users with a 100 ms pause"
k6run stall stall "$STALLRATE" ""
grep '^LOAD' stall.log
```

<!-- gate: output -->
```text
the service stalls for 3 s at t=8 s; the open arrivals are 14 per second and the closed model has 2 users with a 100 ms pause
LOAD closed offered_per_s=n/a done_per_s=11.8 requests=237 p50_ms=28 p95_ms=126 p99_ms=564 max_ms=3067 dropped=0
LOAD open offered_per_s=14.0 done_per_s=13.4 requests=268 p50_ms=34 p95_ms=2397 p99_ms=3039 max_ms=3096 dropped=12
```

```sh
awk -v r="$STALLRATE" 'BEGIN{printf "requests that arrive during a 3 s stall at %s per second: %.0f of %.0f in the run\n", r, r*3, r*20}'
```

<!-- gate: output -->
```text
requests that arrive during a 3 s stall at 14 per second: 42 of 280 in the run
```

The stall lasts 3 s and 14 requests arrive each second, so 14 x 3 = 42
requests should have arrived during it. The closed generator sent only two,
one per user, and each user waited. So the closed run records one slow answer
per user and no more. Its p95 and p99 do not show the stall. Its maximum of
3.1 s does. The open run puts the stall at p95 (2.4 s) and p99 (3.0 s). The
open run dropped 12 of its 280 iterations (the VU limit described under
`dropped_iterations`), so only 268 were sent, and its p95 and p99 are still a
lower bound.

This is coordinated omission. The client waits for each answer before it sends
the next request, so the requests that should have gone out during a stall
are never sent and never counted. The [open and closed models][k6-models]
page names the problem. The term is Gil Tene's. In a [mechanical-sympathy
thread][tene-thread] he describes a tester thread that skips the requests it
would have sent while it waits on a slow response, and he suggests two
remedies: a load generator that does not block on each answer, which an open
model does, or a correction in the histogram for the expected interval. His
talk, [How NOT to Measure Latency][tene], is the longer treatment, and it was
not watched for this section. The closed p99 here, 564 ms, is not small: the
requests just after the stall also wait behind it. The point is the 2.4 to
3.0 s that the closed run does not record at p95 and p99.

#### Tail amplification and hedged requests

A request that calls several backends is slow when any one of its calls is
slow. If each call is slow with chance q, a request with n calls is slow with
chance 1 - (1 - q)^n. With q = 1 in 100:

| Backends per request | Share of requests slow |
|---------------------:|-----------------------:|
| 1                    | 1.0 percent            |
| 10                   | 9.6 percent            |
| 100                  | 63.4 percent           |

Dean and Barroso give the 100-server case in words. Their server has a 99th
percentile of one second, and "if a user request must collect responses from
100 such servers in parallel, then 63% of user requests will take more than
one second" ([Tail at Scale][tail-scale]). Their next example, 2,000 servers
with a 1 in 10,000 slow call, gives "almost one in five", which is the same
arithmetic.

Read the arithmetic backwards to find the percentile each call must meet. A
request percentile p over n calls needs each call at p^(1/n). For 10 calls,
a request p50, p95 and p99 need the call's p93.3, p99.49 and p99.9. So a
request p99 across 10 calls is a p99.9 problem for each call. With 100 calls
it is a p99.99 problem.

The lab's numbers come from one Pod (step 19t). At 38 per second the sweep
gives p50 35 ms, p95 127 ms, p99 170 ms and a max of 206 ms over 761 requests.
The max is the largest of 761 samples, so it sits near the 99.87th percentile,
the closest the run has to p99.9. Now assume 10 backends, each as measured and
independent. The next paragraphs say what that assumes. Then 9.6 percent of
requests take more than 170 ms (1 - 0.99^10), and 40.1 percent take more than
127 ms (1 - 0.95^10). The request median falls between the call's p50 and p95,
35 and 127 ms. The sweep has no percentile between those two, so no value
is given. At the knee, 43 per second, the call's p99 is 470 ms. Ten such calls
make about 1 request in 10 slower than 470 ms, against 1 call in 100. The knee
and the fan-out compound, so each backend of a fan-out should sit below its
own knee.

The paper's Table 1 is a measurement of the effect in a real service: one
random leaf finishes at 10 ms at the 99th percentile, all leaf requests at 140
ms, 14 times as slow ([Tail at Scale][tail-scale]). The paper lists queueing
among the causes: "Multiple layers of queueing in intermediate servers and
network switches amplify this variability."

The formula assumes independent slow calls. When the slowness has one shared
cause, such as one saturated dependency, they are not independent. The formula
then does not hold, and hedging cannot help. The paper says the technique "is
effective only when the phenomena that causes variability does not tend
to simultaneously affect multiple request replicas."

A hedged request sends a second copy to another replica when the first has
not answered after a delay, and uses whichever answers first. Dean and
Barroso defer the second copy until the first has been outstanding past the
95th-percentile latency, which "limits the additional load to approximately
5%". The client then "cancels remaining outstanding requests once the first
result is received" ([Tail at Scale][tail-scale]). Naive versions
"typically add unacceptable additional load", so the delay and the cap
matter.

gRPC has the same idea as client policy. `hedgingPolicy` takes `maxAttempts`
(values above 5 are capped at 5) and `hedgingDelay`. With `retryThrottling`,
hedges are sent only while the server's token count is above half of
`max_tokens` ([gRPC request hedging][grpc-hedge]). The page lists Java only.
It says C++ is "not yet available" and Go "not yet supported".

Envoy sets hedging per route or per virtual host (the route overrides the
virtual host). `hedge_on_per_try_timeout` sends the hedged
request when a try times out. It needs a RetryPolicy that retries at least one
error code and sets a maximum number of retries ([Envoy hedging][envoy-hedge];
[route proto][envoy-hedge-proto]). Envoy does not cancel the original request.
The first good response wins.

A hedge is a second execution of the call. This is reasoning, not a cited
fact: hedge only calls that are safe to run twice, which is the same test as
for a retry. The retry arithmetic (64 attempts from three layers of three
retries each) and the budget that caps concurrent retries are in
[02.08](../02-networking/08-grpc-streaming-and-gateway-resilience.md). [Step
17][retry-budget] shows that budget at work.

The cost, with the lab's numbers (arithmetic, not run):

- A hedge at the call's p95 adds about 5 percent load, spread evenly over the
  replicas. With 10 calls, each hedged at p95, a request adds 0.5 calls on
  average (10 x 5 percent). At 38 per second the extra load is 39.9 per
  second, rho = 0.84, still below the knee.
- At the knee, 43 per second becomes 45.2 per second, rho = 0.95, past the
  knee. The hedge then moves the Pod between the 43 per second row (p95 373
  ms) and the 48 per second row (p95 681 ms, 16 dropped iterations).
- A hedge delay frozen at a quiet-hour p95 is worse. The p95 at 10 per second
  was 63 ms. At 43 per second the p50 is 78 ms, so more than half the calls
  pass 63 ms and hedge. The load is then at least 43 x 1.5 = 64.5 per second,
  or 1.36 C. The over run at 62 per second (step 19s) had p95 1967 ms and 108
  dropped iterations. So take the delay from a live percentile, and cap the
  hedged share, as gRPC's token count does.
- The paper reports a larger effect. Reading 1,000 keys from 100 servers, a
  hedge after a 10 ms delay cut the 99.9th percentile from 1,800 ms to 74 ms
  "while sending just 2% more requests" ([Tail at Scale][tail-scale]). That is
  their result and it was not reproduced here. Their client cancels the losing
  copy. The lab's handler is a sleep (step 19q) that runs to the end even when
  the client has left, so the losing copy is paid for in full too.

What to do:

1. Set the request's SLO, then derive the per-call percentile from it.
2. Plan every backend below its own knee, not at it.
3. Hedge only idempotent reads, with a live delay and a cap.
4. Measure the result with an open model, never a closed one (see coordinated
   omission above).

#### N+1 and zone loss, as arithmetic

Step 19v turns the planning rate from step 19t into node counts. The peak of
600 requests per second is a number chosen for the lab, not measured. So are
4 Pods per node and 3 zones.

```sh
PEAK=600 PODS_PER_NODE=4 ZONES=3
awk -v plan="$PLAN" -v peak="$PEAK" -v ppn="$PODS_PER_NODE" -v z="$ZONES" '
function ceil(x) { return (x == int(x)) ? x : int(x) + 1 }
BEGIN {
  pods = ceil(peak / plan); nodes = ceil(pods / ppn)
  printf "peak %d requests per second at %.1f per Pod (the planning rate): %d Pods\n", peak, plan, pods
  printf "at %d Pods per node: %d nodes with no headroom\n", ppn, nodes
  printf "N+1, one node may fail: %d nodes, and %d Pods still fit on the %d that are left\n", nodes + 1, pods, nodes
  zpods = ceil(pods / (z - 1)); total = zpods * z; znodes = ceil(zpods / ppn)
  printf "one of %d zones may fail: the other %d must hold %d Pods, so each zone runs %d Pods, %d in all\n", z, z - 1, pods, zpods, total
  printf "  %d Pods fit on %d nodes, so %d nodes in all (%.0f%% more than %d)\n", zpods, znodes, znodes * z, 100 * (znodes * z - nodes) / nodes, nodes
  printf "  load per Pod: %.1f with every zone up, %.1f after the loss (planning rate %.1f)\n", peak / total, peak / (zpods * (z - 1)), plan
}'
```

<!-- gate: output -->
```text
peak 600 requests per second at 38.0 per Pod (the planning rate): 16 Pods
at 4 Pods per node: 4 nodes with no headroom
N+1, one node may fail: 5 nodes, and 16 Pods still fit on the 4 that are left
one of 3 zones may fail: the other 2 must hold 16 Pods, so each zone runs 8 Pods, 24 in all
  8 Pods fit on 2 nodes, so 6 nodes in all (50% more than 4)
  load per Pod: 25.0 with every zone up, 37.5 after the loss (planning rate 38.0)
```

The arithmetic has two formulas. Pods are `ceil(peak / planning rate)`, and
nodes are `ceil(pods / pods per node)`. N+1 adds one node, so that one node
may fail. For a zone loss, the surviving zones carry all the Pods. With three
zones, each zone runs `ceil(pods / 2)` Pods, which is 8 here, so the cluster
runs 24 Pods on 6 nodes. N+1 costs 25 percent more than the 4 nodes. The zone
rule costs 50 percent more. Before rounding up, the total grows by
zones / (zones - 1), which is 1.5 for three zones.

The 25 and 50 percent figures are not like for like. The N+1 line says that 16
Pods "still fit" on the 4 nodes that are left. That is a statement about room,
not about Pods that are running. When a node dies, up to 4 of its Pods die
with it, and the service runs 12 Pods, which is 456 requests per second at
the planning rate of 38, against a peak of 600. The gap lasts until the
controller has recreated the Pods and the scheduler has placed them. The
default toleration for the `node.kubernetes.io/not-ready` taint lasts 300 s
([04.02](../04-scheduling/02-affinity-taints-topology.md)), so the
wait is minutes, not seconds. This is the usual N+1 mistake. The zone rule
differs in kind: it keeps 24 Pods running, so after a zone loss 16 are still
serving and the load shifts as fast as endpoints and health checks update.

To survive a node loss at peak with no rescheduling gap, run
ceil(16 x 5/4) = 20 Pods, 4 on each of the 5 nodes. A node loss then leaves
16 Pods at 37.5 requests per second each, and the node count does not change.
Otherwise the plan relies on rescheduling and on that toleration.

The load per Pod is 25.0 with every zone up, since 600 / 24 = 25. After a
zone is lost it is 37.5, since 600 / 16 = 37.5. That is below the 38 per
second planning rate, so the plan holds.

That margin is about 1 percent, and it exists only after the shift is done,
which takes as long as endpoint removal and load balancer health checks. The
formulas also assume that capacity grows in step with the Pod count. The 38
per second was measured with one Pod alone and no shared dependency. A shared
database, noisy neighbours when 4 Pods share a node, or a per-node limit would
break that. Re-measure with the intended Pods per node and the real
dependencies before sizing nodes from it.

The arithmetic assumes that the Pods spread evenly over the zones.
`topologySpreadConstraints` on `topology.kubernetes.io/zone` with `maxSkew: 1`
and `whenUnsatisfiable: DoNotSchedule` enforces it. See
[04.02](../04-scheduling/02-affinity-taints-topology.md). A
PodDisruptionBudget ([05](05-reliability-and-disruptions.md)) does not: it
limits voluntary evictions and does not place Pods. The lab has one node, so
it shows the arithmetic and not a zone failing. Holding the spare capacity is
the placeholder pattern in [section 6](#6-headroom-for-fast-scale-up), and
raising it before a known peak is under [Raise it before the
peak](#raise-it-before-the-peak).

### 8. Alert before a volume fills

#### Why a rule on the slope

A static alert fires when little is left, and by then the volume may be
minutes from full. `predict_linear(v[range], t)` fits a straight line through
the samples in the range and returns the value that line reaches `t` seconds
ahead. Prometheus says it "should only be used with gauges" (the
[`predict_linear`][prom-fn] entry).

The production rule is `KubePersistentVolumeFillingUp` in the
[kubernetes-mixin][mixin-storage]. [03.06 step
16](../03-config-and-storage/06-csi-snapshots-and-storage-failures.md) already
runs the real kubelet metric and gives its values. This section adds only the
comparison of a predictive rule and a static one on a slope.

A percentage threshold has no notion of fill rate. It fires days early on a
large volume that grows slowly, and too late on a small volume that fills
fast. The slope rule handles both. In this lab the static rule was set to
lose: 10 percent of 100 MiB at 1 MiB per second is about 10 s of warning, and
the rule's 10 s `for:` uses it up. Read the 44 s gap as a demonstration of the
mechanism, not as a measured advantage.

#### The stand-in volume

The kubelet exposes `kubelet_volume_stats_available_bytes` for volumes with a
PersistentVolumeClaim, and the metric is at ALPHA stability. This lab used no
PVC. The default kind StorageClass shares the node's disk, so the lab exports
a stand-in. A tmpfs-backed local PV can be filled on kind, and the real
kubelet metric read, as in [03.06 step
16](../03-config-and-storage/06-csi-snapshots-and-storage-failures.md).

The exporter fills a 100 MiB memory-backed `emptyDir` at about 1 MiB per
second. It exposes two gauges, `lab_volume_available_bytes` and
`lab_volume_size_bytes`, labelled `volume`. Those series names are the lab's
own, not the kubelet's. The rule has the same shape as the production one. A
second, steady volume holds 10 MiB and reports 90.0 MiB available at every
sample. A memory-backed `emptyDir` is a tmpfs, and its files count against the
writing container's memory limit, as the [volume types][k8s-emptydir]
reference says. That is why the exporter has a 256Mi limit.

#### The two rules

Step 19w prints the rules file. It is complete:

```sh
cat rules.yml
```

<!-- gate: output -->
```text
groups:
  - name: lab-volume
    rules:
      # Fires when the straight line through the last 30 s reaches zero within 40 s.
      - alert: VolumeFillsSoon
        expr: predict_linear(lab_volume_available_bytes[30s], 40) < 0
        for: 10s
      # The static alert: fires only when under 10% is left.
      - alert: VolumeBelowTenPercent
        expr: lab_volume_available_bytes / lab_volume_size_bytes < 0.10
        for: 10s
```

The window and the horizon are seconds here. In production they are hours and
days: the mixin's warning rule fits the last 6 h and looks 4 days ahead, and
only when under 15 percent is free, for 1 h. The ratio is the point of the static
rule: it divides the available bytes by the size, so the same test works at
any size.

#### What fired when

Step 19w samples the volume every 10 s through the Prometheus API. Each row
gives the available space, `predict_linear(avail[30s], 40)`, the steady
volume, and whether each alert is firing. Six of the 11 rows, and the summary,
are below. The `t` values count from the start of the sampling loop, not from
the start of the fill: the first row, at t=10, already had 12 MiB written.

<!-- gate: output -->
```text
t= 44s avail= 53.0 MiB predicted_in_40s=   11.4 MiB steady_avail= 90.0 MiB predictive_alert=no static_alert=no
t= 55s avail= 43.0 MiB predicted_in_40s=    0.1 MiB steady_avail= 90.0 MiB predictive_alert=no static_alert=no
t= 66s avail= 33.0 MiB predicted_in_40s=  -11.0 MiB steady_avail= 90.0 MiB predictive_alert=firing static_alert=no
# ...
t= 88s avail=  8.0 MiB predicted_in_40s=  -33.2 MiB steady_avail= 90.0 MiB predictive_alert=firing static_alert=no
t= 99s avail=  0.0 MiB predicted_in_40s=  -40.7 MiB steady_avail= 90.0 MiB predictive_alert=firing static_alert=no
t=110s avail=  0.0 MiB predicted_in_40s=  -25.2 MiB steady_avail= 90.0 MiB predictive_alert=firing static_alert=firing
# ...
predictive alert firing at t=66s, static alert at t=110s, volume nearly full at t=99s
```

At t=55 the line still ended above zero (0.1 MiB). By t=66 the volume had 33
MiB left, the line predicted -11.0 MiB 40 s ahead, and the alert, which waits
10 s, was firing. The volume had under 1 MiB left at t=99. The static rule was
firing at t=110, 11 s after that and 44 s after the predictive one. The 33 s
between the predictive alert and a full volume is the margin here. It depends
on the fill rate and on the horizon, and a 40 s horizon is short. The samples
are 11 to 12 s apart, so each time is good to about that.

The steady volume held at 90.0 MiB in every row. The query below returns no
alert for it, which shows that it was not firing at the end of the run:

```sh
kubectl -n "$NS" exec deploy/prom -- wget -qO- --post-data 'query=count(ALERTS{alertname="VolumeFillsSoon",alertstate="firing",volume="steady"})' http://localhost:9090/api/v1/query | jq -c '.data.result'
```

<!-- gate: output -->
```text
[]
```

Prometheus decides that an alert is firing. Sending it to a person is
Alertmanager's job, and this step did not check Alertmanager. Chapter 01
describes the split in [its notes on rules and Alertmanager][obs-route].

#### Trap

Prometheus 3 does not scrape a target that sends no usable Content-Type unless
`fallback_scrape_protocol` is set. The lab's first run hit this. The targets
page said "non-compliant scrape target sending blank Content-Type and no
fallback_scrape_protocol", and no samples came in. The exporter now sends
`Content-Type: text/plain; version=0.0.4`.

A flat or noisy series is a second trap, and the lab did not test it. A line
through noise can have a negative slope by chance, and a short window turns
that into a false alarm. Add a ratio guard in production, as the mixin's
warning rule does with its under-15-percent condition.

#### Cited, not run

The lab did not run the items below. Each one names the source it relies on.

- **A real zone failure.** The lab has one node, so N+1 and zone loss are
  arithmetic only (step 19v), not a node or a zone failing.
- **A real service.** The lab service sleeps for a known time on purpose. A
  service with CPU-bound capacity needs the same method and longer runs.
- **The k6 operator.** It runs k6 as a Kubernetes resource, the `TestRun`,
  and it is the usual way to spread load over several Pods. The lab ran k6 as
  a plain Job. See the [k6 operator][k6-operator] repository.
- **Distributed load generation.** Each scenario ran in one k6 Pod. More than
  one generator at a time was not tested.
- **The `predict_linear` rule on the real kubelet metric.** The kubelet
  metric `kubelet_volume_stats_available_bytes` carries the labels `namespace`
  and `persistentvolumeclaim` ([metrics reference][k8s-metrics]). The real
  claim and the real metric are run in [03.06 step
  16](../03-config-and-storage/06-csi-snapshots-and-storage-failures.md), on a
  tmpfs-backed local PV. This lab ran the predictive rule only on a stand-in
  exporter on a memory-backed `emptyDir`. The `KubePersistentVolumeFillingUp`
  rule in the [mixin][mixin-storage] is the production shape.
- **Alertmanager routing and paging.** Prometheus evaluated the alert and the
  lab shows it firing. Nothing routed it.
- **Placeholders, preemption, scale-up latency and scheduled scaling.**
  Steps 19a to 19o already ran them, with the Cluster Autoscaler on kwok fake
  nodes. See [Spend it](#spend-it), [Measure it](#measure-it) and [Raise it
  before the peak](#raise-it-before-the-peak). This part does not repeat them.
- **A fan-out or a hedge.** The lab has one single-worker Pod and no caller
  that fans out or cancels. The fan-out and hedge figures in [tail
  amplification](#tail-amplification-and-hedged-requests) are arithmetic on
  the step 19t sweep and on the [Dean and Barroso paper][tail-scale]. A real
  test needs two or more replicas, a client that can cancel, and a caller that
  fans out.
- **Several workers, several Pods, or bursty arrivals.** The lab ran one
  worker, with k6's evenly spaced arrivals. The M/M/1 and Kingman figures in
  [utilisation and waiting time](#utilisation-and-waiting-time) are formulas
  ([Bristol][bristol-q], [Zukerman][zukerman]), not runs. A multi-worker Pod,
  several replicas behind one balancer and Poisson arrivals are other curves,
  to be measured with the method of the knee.
- **Little's and Kingman's original papers.** [Little 1961][little61] and
  [Kingman 1961][kingman61] were not opened. The text relies on their
  bibliographic records and on the statements of the laws in Bristol and
  Zukerman. The [Dean and Barroso paper][tail-scale] is quoted from the
  [author's copy][tail-scale-pdf], because the publisher's pages refuse
  automated fetches.
- **Hedging in Envoy's retry budget, Istio and Envoy Gateway.** Whether
  Envoy's retry budget counts hedged requests was not checked. Nor was
  whether Istio or Envoy Gateway expose hedging, or what the `HedgePolicy`
  fields `initial_requests` and `additional_request_chance` do. The text
  makes no claim about them.

## How it works under the hood

- **Requests are the cost lever, not usage.** The scheduler's
  `NodeResourcesFit` admits a Pod only if `Σ requests ≤ node Allocatable`
  ([Part 01 ch.03](../01-core-workloads/03-resources-and-qos.md)); it *never*
  looks at live usage. So a cluster's node count (hence cloud bill, via the
  autoscaler [ch.04](04-autoscaling.md)) is driven by the **sum of requests**.
  Over-requesting inflates the bill even at 0% CPU; this is why right-sizing
  requests is the single highest-leverage cost action.
- **The VPA recommender's model.** It ingests usage history (metrics-server +,
  optionally, a Prometheus backfill), maintains a decaying histogram per
  container, and emits `target` (≈ a high percentile of CPU/memory),
  `lowerBound`, `upperBound`. In `Off` it only writes these to the VPA status;
  in `Auto`/`Recreate` the updater evicts out-of-bounds Pods and the admission
  webhook rewrites requests on recreation (the classic VPA restart-to-resize).
- **Why throttling appears at low average CPU.** A CPU *limit* is a CFS quota
  per ~100ms period; a bursty handler can exhaust the quota *within* a period
  and be descheduled until the next one. p99 latency spikes while the
  *average* over a minute looks idle ([Part 01
  ch.03](../01-core-workloads/03-resources-and-qos.md)).
  `container_cpu_cfs_throttled_periods_total / ..._periods_total` is the
  ground truth; a non-zero ratio at low utilization is the canonical "remove/
  raise the CPU limit" signal. Section 1's illustrative numbers show that
  ratio for catalog. They are not a measured run, so a real cluster has to
  produce the ratio before the limit changes.
- **Quota & LimitRange are the enforcement points.** `LimitRange` is a
  *mutating + validating* admission step (injects defaults, rejects out of
  `min/max`); `ResourceQuota` is a *validating* step (rejects if namespace
  request/limit totals exceed `hard`); both come from [Part 01
  ch.03](../01-core-workloads/03-resources-and-qos.md). They are why a
  right-sizing change is *safe to roll out*: a fat-fingered request is refused
  at the API server, not discovered when the node OOMs.
- **Bin-packing & overcommit economics.** Utilization = Σ usage ÷ Σ
  allocatable. Setting `limits > requests` (Burstable) overcommits a node on
  purpose: cheap when workloads' peaks are uncorrelated, dangerous when they
  align (correlated spikes → node saturation → eviction by QoS order, [Part 01
  ch.03](../01-core-workloads/03-resources-and-qos.md)). The FinOps goal is
  the highest utilization that still leaves headroom for the *correlated*
  peak, then absorbing the rest with the HPA/KEDA + node autoscaler
  ([ch.04](04-autoscaling.md)).
- **OpenCost's allocation math.** It periodically reads each Pod's
  requests/usage (from the metrics pipeline) and node prices (cloud billing
  API, or a static price sheet), and allocates cost to namespace/workload/
  label by the resource it reserved, turning the abstract requests-vs-usage
  gap into a currency number a team owns. The model is provider-neutral; only
  the price source differs by cloud.
- **Preemption and the queue.** Part 04 covers how the scheduler picks
  victims and orders the queue, in [Priority and
  preemption](../04-scheduling/03-priority-and-preemption.md). This section
  adds only a negative value, -10, which the autoscaler counts as a reason to
  add a node.

## Production notes

> **In production:** right-size from **measured data on every workload**, not
> guesses or copy-paste. Memory: `request` ≈ steady RSS + margin, and
> `limit == request` where a container must never draw memory the node did not
> reserve for it. That does not prevent an OOMKill at the limit. CPU: `request` ≈
> realistic busy average; treat CPU **limits** with suspicion, and measure
> throttling first ([Part 01
> ch.03](../01-core-workloads/03-resources-and-qos.md)).
> The catalog recommendation above is this method applied to the illustrative
> numbers. Replace them with your own measurements before you apply it.

> **In production:** use **VPA recommendation mode** (or an equivalent
> right-sizing tool) as the steady input, and **never** run VPA in `Auto` on
> the same CPU/memory metric an HPA scales on, because they oscillate
> ([ch.04](04-autoscaling.md)). VPA *recommends*, HPA *scales out*, you
> *decide*: that division is the stable one by default.

> **In production:** give every tenant namespace a ResourceQuota and a
> LimitRange, and review them with the tenancy model in
> [Part 08 ch.04](../08-day-2-operations/04-multi-tenancy-and-namespaces.md).
> The spend quota above is the start, not the whole list.

> **In production:** make cost **visible and owned**. **OpenCost**/Kubecost
> (or **EKS** split-cost allocation with Cost Explorer, **GKE** cost
> allocation, **AKS** Cost Analysis) attributes spend per namespace or team
> and
> surfaces the efficiency (usage ÷ request) gap. Cost you can't attribute is
> cost nobody reduces.

> **In production:** after requests are right, the big wins are **node
> strategy**: a node autoscaler (Cluster Autoscaler / Karpenter,
> [ch.04](04-autoscaling.md)) sized to real requests, and **spot/preemptible**
> nodes for fault-tolerant tiers, protected by PDBs and spread
> ([ch.05](05-reliability-and-disruptions.md)). Sequence matters: fix requests
> first, then nodes. Cheap nodes running over-requested Pods are still waste.

> **In production:** run the **FinOps loop continuously**, not once. Usage
> drifts with releases and traffic, so a right-size is valid until the next
> deploy. Wire the [ch.01](01-observability-metrics.md) efficiency queries or
> the VPA recommendations into a recurring review.

## Quick Reference

```sh
kubectl top pods -n <NS>                                   # quick usage vs intuition
kubectl describe resourcequota -n <NS>                     # Used vs Hard (Part 01 ch.03)
kubectl describe limitrange   -n <NS>                      # min/max/defaults guardrails
kubectl describe vpa <W> -n <NS>                           # Recommendation -> Target
kubectl apply --dry-run=server -f <FILE>                   # admission check, no Pod starts
kubectl -n <NS> logs job/<K6JOB> | grep '^LOAD'  # LOAD lines are the lab's own
kubectl -n <NS> patch deployment <D> --type=json \
  -p='[{"op":"replace","path":"/spec/template/spec/containers/0/resources","value":{...}}]'
```

```promql
# usage vs request (the priced waste, per workload):
sum(rate(container_cpu_usage_seconds_total{namespace="ns",container="c"}[5m]))
  / sum(kube_pod_container_resource_requests{namespace="ns",container="c",resource="cpu"})
# is a CPU LIMIT throttling it? (>0 at low util = remove/raise the limit)
sum(rate(container_cpu_cfs_throttled_periods_total{container="c"}[5m]))
  / sum(rate(container_cpu_cfs_periods_total{container="c"}[5m]))
# will this gauge reach zero within <SECONDS>? (section 8)
predict_linear(<GAUGE>[<WINDOW>], <SECONDS>) < 0
```

Headroom (section 6). It uses the shell variables `$NS` and `$SA` as in the
lab, and its `lat` function is in section 6 under "Measure it":

```sh
kubectl get priorityclass headroom-placeholder -o custom-columns=NAME:.metadata.name,VALUE:.value,PREEMPTION:.preemptionPolicy
kubectl auth can-i patch deployments/overprovisioner --subresource=scale -n "$NS" --as="$SA"
kubectl -n "$NS" get events --field-selector reason=Preempted -o custom-columns=REASON:.reason,POD:.involvedObject.name,MESSAGE:.message
```

Right-size recipe (per container):

```
1. OBSERVE   p95 busy CPU + peak working-set memory + CFS throttle ratio (ch.01)
2. SET       cpu.request ≈ p95 busy + headroom ; mem.request ≈ peak + margin
             mem.limit == mem.request ; cpu.limit explicit, chosen after measuring
3. ENFORCE   LimitRange/ResourceQuota admit it (Part 01 ch.03) -> apply
4. RE-MEASURE utilization up? OOM/throttle gone? cost down? -> loop
```

Load arithmetic (section 7), from a planning rate below the knee:

```
pods          = ceil(peak / planning_rate)
nodes         = ceil(pods / pods_per_node)        # N+1: one more node
pods per zone = ceil(pods / (zones - 1))          # survive the loss of a zone
```

Queueing and tail arithmetic (section 7):

```
wait multiplier = 1 / (1 - rho)     # M/M/1, random arrivals
request slow    = 1 - (1 - q)^n     # n calls, each slow with chance q
hedge at p95    = about 5 percent extra load
```

With independent replicas a hedged call is slower than t only if both copies
are, so a 1 in 100 slow call falls well below 1 in 100 for 5 percent extra
load.

Checklist:

- [ ] Requests derived from **measured** p95/peak usage, not guessed
- [ ] Memory `request==limit` where node overcommit must be avoided; CPU limit
  throttling measured
- [ ] VPA in **recommendation** mode used as input; never `Auto` with HPA on
  same metric
- [ ] Namespace has ResourceQuota + LimitRange (guardrails enforce the change)
- [ ] Namespace has a spend quota on load balancers, node ports and storage
- [ ] Cost tools run in namespaces labelled `restricted`, with the billing key
  in a Secret
- [ ] Cost attributed per namespace/workload (OpenCost/Kubecost/cloud)
- [ ] Node strategy (autoscaler + spot for stateless) applied **after**
  requests fixed
- [ ] Right-sizing run as a recurring loop, re-validated after releases
- [ ] Headroom placeholders at -10 with `preemptionPolicy: Never`, sized after
  requests are right, and scaled by a job that can patch only their scale
- [ ] Capacity measured with an open-model run, and the planning rate set
  below the knee
- [ ] Node count checked for N+1 and for the loss of a zone
- [ ] Volume exhaustion alerts use `predict_linear` on a gauge, with a static
  alert beside them
- [ ] Utilisation per backend below the measured knee, not near 100 percent
- [ ] Hedges only for idempotent calls, with a live delay and a cap

## Test your understanding

> Try each before opening the answer drawer. The act of trying is the
> exercise; the answer is the check.

1. **A team reports the bill is too high. They want to lower CPU `limits` to
   cut cost. Why won't that help, and what actually drives the bill?**
    <details><summary>Show answer</summary>

    The cluster autoscaler / Karpenter provisions nodes to satisfy
    **requests**, not limits. Lowering limits changes only the *ceiling*
    (throttling threshold). It doesn't free a single CPU on a single node. The
    bill is driven by **requests** (or by usage × reserved capacity if you're
    on spot/right-sized fleets). Right-size **requests** to observed usage;
    that shrinks the bin-packing footprint and lets the autoscaler delete
    underused nodes. See [Mental model](#mental-model).

    </details>

2. **Catalog is right-sized to `cpu: 100m` request based on p95 usage. But at
   14:00 every Tuesday, traffic doubles and p99 latency spikes. CFS throttle
   ratio shows 30%. What's wrong with the right-sizing and what would you
   change?**
    <details><summary>Show answer</summary>

    You sized for the **average busy period**, not the **peak**. CFS throttling
    at 30% means the container is hitting its CPU `limit` (or, less commonly,
    getting starved at request). Either raise the **limit** generously (CPU is
    compressible, so throttling hurts latency more than over-allocation hurts
    cost), or, better, let HPA add replicas for the spike (`maxReplicas`
    headroom) so per-Pod CPU stays in its sized band. Sizing without measuring
    spike behaviour and CFS throttle is half-done.

    </details>

3. **Why does the chapter recommend `memory: request == limit` but is more
   relaxed about CPU?**
    <details><summary>Show answer</summary>

    Memory is **incompressible**. Exceeding the limit triggers an OOMKill (the
    process dies, and Burstable or BestEffort Pods are evicted under pressure).
    Memory you need *must* be reserved. CPU is **compressible**. Exceeding the
    limit throttles (slows the process), and the process still runs. So equal
    memory request and limit keeps the container inside its reservation, which
    limits node-level memory overcommit. It does not make the Pod Guaranteed:
    that also needs equal CPU request and limit on every container, and even a
    Guaranteed Pod is evicted last, not never. CPU can have a higher limit than
    request (Burstable) to absorb spikes without paying for unused capacity. See
    [Mental model](#mental-model).

    </details>

4. **Hands-on extension: see the gap. With `kubectl top pods -n bookstore` and
   the PromQL from the Quick Reference, compute `usage / request` for catalog
   over an hour. What does a value of 0.15 (15% utilization of requested CPU)
   mean operationally?**
    <details><summary>What you should see</summary>

    You're paying for 85% reserved-but-unused CPU on every catalog replica, on
    every node, every hour. Multiplied by every workload in the cluster, that's
    the typical "Kubernetes is expensive" report. Kubernetes isn't the
    expensive part; the requests were guesses. The right-size move: drop
    catalog's `cpu.request` to about p95 busy + 20% headroom (probably 50-100m
    for the tiny Go service) and re-measure. Often this halves the node
    footprint without touching anything else.

    </details>

5. **A team adds VPA in `Auto` mode to every workload "to right-size
   automatically". A week later, an HPA on the same Deployments is broken.
   What's the rule, and what's the correct workflow?**
    <details><summary>Show answer</summary>

    Don't run VPA `Auto` and HPA on the **same** resource metric (the conflict
    from [ch.04](04-autoscaling.md)). Use VPA in **recommender mode** as a
    *sizing tool*. It emits `Recommendation.target` values into the status, and
    humans review and apply them as PR-reviewed manifest changes. HPA continues
    to manage replicas on its chosen metric. The right-sizing loop is `observe
    → right-size (VPA recommend / manual) → enforce → re-measure`. VPA helps
    with step 2, never step 3, in production.

    </details>

6. **A pull request adds a `LoadBalancer` Service to the Bookstore. No
   autoscaler setting changed, and the monthly bill still jumps. Which control
   should have refused it at create time, which field does it use, and what
   does a cloud budget alert add?**
    <details><summary>Show answer</summary>

    A namespace ResourceQuota on `services.loadbalancers`, with
    `services.nodeports` for the node port a LoadBalancer also takes by
    default. The API server refuses the Service at admission, and the message
    names the quota (see [section 3](#3-the-spend-guardrail)). A budget alert
    is detective: it tells you after the spend has happened. Use both, and
    check the first with `kubectl describe resourcequota`.

    </details>

7. **A placeholder PriorityClass at `-1000` never makes the Cluster
   Autoscaler add a node. Why?**
    <details><summary>Show answer</summary>

    The autoscaler treats Pods below `--expendable-pods-priority-cutoff` as
    expendable, and that flag defaults to -10. Pods below the cutoff "don't
    cause scale up". The Cluster Autoscaler FAQ calls -10 "the lowest priority
    that triggers scaling clusters". So a -1000 placeholder reserves capacity
    but never makes the autoscaler add a node. This is an inference from those
    two sources, and the lab did not test -1000. Use -10, as the FAQ does for
    overprovisioning. See [section 6](#6-headroom-for-fast-scale-up).

    </details>

8. **The no-headroom scale-up in this lab took 10 seconds. A cloud node takes
   minutes. Why is the lab number so small?**
    <details><summary>Show answer</summary>

    The nodes were kwok fake nodes. kwok creates each one as a Node object, and
    no machine boots. The 10 seconds covers the autoscaler's decision and the
    scheduling. On a cloud, the same Pods wait for a real node to boot, which
    the CA FAQ puts at 3 to 4 minutes on GCE.

    </details>

9. **A 3 s stall shows a p99 of 0.56 s in a closed k6 run and 3.0 s in an open
   run of the same service. Which run is closer to what arriving users see,
   and why does the other miss it?**
    <details><summary>Show answer</summary>

    The open run. At 14 requests per second, 42 requests should have arrived
    during the 3 s stall. The closed run had two users, each stuck on one
    request, so it sent two and recorded one slow answer per user. The requests
    that should have arrived were never sent and never counted. That is
    coordinated omission. A closed run also cannot find the knee. Its
    throughput gives the capacity, but its latency at 20 users is about 20 / C,
    421 ms at 47.5 per second, set by the user count. It says nothing about
    latency at a given arrival rate. See
    [coordinated omission](#coordinated-omission) and [the knee](#the-knee).

    </details>

10. **Why does a `predict_linear` alert fire before a static "under 10
    percent" alert on a filling volume, and what can make it wrong?**
    <details><summary>Show answer</summary>

    It uses the slope. At t=66 s in the lab the volume had 33 MiB left and the
    fitted line reached zero within 40 s, so the alert was firing. The static
    rule waits for under 10 percent. The lab checked that a steady volume did
    not fire it. It did not test two other failures. A noisy series with a
    short window can have a negative slope by chance and give a false alarm.
    A horizon shorter than the time someone needs to act gives too little
    warning. See [section 8](#8-alert-before-a-volume-fills).

    </details>

11. **At about 90 percent utilisation the lab's p95 was 373 ms, against 127 ms
    at 80 percent. Why does ten more points cost so much, and what does M/M/1
    say against what the lab saw?**
    <details><summary>Show answer</summary>

    The wait is a multiplier, 1/(1 - rho): 5 times the service time at 80
    percent and 10 times at 90 percent. M/M/1 with random arrivals puts the p95
    at 315 ms for 80 percent and 666 ms for 90 percent. The lab saw 127 and 373
    ms. Its arrivals were regular, not Poisson. With ca = 0, Kingman's form
    halves the wait, and the means it gives are 63 and 122 ms. One more thing
    pushes the observed values down: each step is 20 s from an empty queue. The
    uncertainty in C works the other way. C is good to about 2 percent, and a
    lower C raises the predicted wait (at 90 percent, 1/(1 - rho) moves from
    10.6 to about 13), so it widens the gap and cannot explain it. Read the
    comparison as shape, not as a test. The lab's knee
    rule, the first rate whose p95 is above three times the lowest, puts the
    knee at 43 per second. See
    [utilisation and waiting time](#utilisation-and-waiting-time).

    </details>

12. **A request calls 10 backends, each slow 1 time in 100. What share of
    requests is slow, which call percentile must meet a request p99, and what
    does a hedge at p95 cost at the knee?**
    <details><summary>Show answer</summary>

    9.6 percent of requests are slow, from 1 - 0.99^10. A request p99 over 10
    calls needs each call at about its p99.9. A hedge at p95 adds about 5
    percent, so 43 per second becomes 45.2 per second, rho 0.95. That is past
    the knee, the region the hedge was meant to cure. See
    [tail amplification](#tail-amplification-and-hedged-requests).

    </details>

## Further reading

- **Rosso et al., _Production Kubernetes_, ch.13: Autoscaling** (right-sizing,
  the requests-vs-usage gap, VPA as a platform capability) **and ch.12:
  Multitenancy** (quota and limits as the cost and isolation guardrail).
- **Ibryam & Huß, _Kubernetes Patterns_ 2e, *Predictable Demands* (ch.2)**:
  declaring accurate resource needs as the foundation of density, cost, and
  reliability (the through-line from [Part 01
  ch.03](../01-core-workloads/03-resources-and-qos.md)).
- Official:
  <https://kubernetes.io/docs/concepts/configuration/manage-resources-containers/>,
  <https://kubernetes.io/docs/concepts/policy/resource-quotas/>,
  <https://kubernetes.io/docs/concepts/policy/limit-range/>,
  the VPA project
  <https://github.com/kubernetes/autoscaler/tree/master/vertical-pod-autoscaler>,
  and OpenCost <https://www.opencost.io/docs/>.
- Headroom (section 6): Kubernetes, [*Overprovision Node Capacity For A
  Cluster*][k8s-overprov]; Kubernetes, [*Pod Priority and
  Preemption*][pod-priority]; the Cluster Autoscaler [FAQ][ca-faq], its
  overprovisioning entry and "How fast is Cluster Autoscaler?"; the [kwok
  provider README][kwok-readme]; and the [KEDA cron scaler][keda-cron].
- Load and capacity (sections 7 and 8): the k6 [open and closed
  models][k6-models] page, the [constant-arrival-rate executor][k6-car], the
  [thresholds][k6-thr] page, Gil Tene's [How NOT to Measure
  Latency][tene] and his [mechanical-sympathy thread][tene-thread], the
  Prometheus [`predict_linear`][prom-fn] entry, and the kubernetes-mixin
  [storage alerts][mixin-storage]. For queueing and the tail: [Little
  1961][little61], [Bristol, Simple queueing models][bristol-q], [Zukerman,
  ch. 17 on Kingman's formula][zukerman], [Kingman 1961][kingman61], [Dean and
  Barroso, The Tail at Scale][tail-scale] ([author's PDF][tail-scale-pdf]),
  [gRPC request hedging][grpc-hedge], and [Envoy request
  hedging][envoy-hedge].

[opencost-cloud-costs]: https://www.opencost.io/docs/configuration/#cloud-costs
[pod-priority]: https://kubernetes.io/docs/concepts/scheduling-eviction/pod-priority-preemption/
[k8s-overprov]: https://kubernetes.io/docs/tasks/administer-cluster/node-overprovisioning/
[ca-faq]: https://github.com/kubernetes/autoscaler/blob/cluster-autoscaler-1.36.2/cluster-autoscaler/FAQ.md
[ca-faq-overprov]: https://github.com/kubernetes/autoscaler/blob/cluster-autoscaler-1.36.2/cluster-autoscaler/FAQ.md#how-can-i-configure-overprovisioning-with-cluster-autoscaler
[ca-faq-speed]: https://github.com/kubernetes/autoscaler/blob/cluster-autoscaler-1.36.2/cluster-autoscaler/FAQ.md#how-fast-is-hpa-when-combined-with-ca
[ca-faq-flags]: https://github.com/kubernetes/autoscaler/blob/cluster-autoscaler-1.36.2/cluster-autoscaler/FAQ.md#what-are-the-parameters-to-ca
[kwok-readme]: https://github.com/kubernetes/autoscaler/blob/cluster-autoscaler-1.36.2/cluster-autoscaler/cloudprovider/kwok/README.md
[keda-cron]: https://keda.sh/docs/latest/scalers/cron/
[karpenter-sched]: https://karpenter.sh/docs/concepts/scheduling/
[eks-cas]: https://docs.aws.amazon.com/eks/latest/best-practices/cas.html
[pod-qos]: https://kubernetes.io/docs/concepts/workloads/pods/pod-qos/
[catalog-deploy]: ../examples/bookstore/raw-manifests/10-catalog-deploy.yaml
[k6-models]: https://grafana.com/docs/k6/latest/using-k6/scenarios/concepts/open-vs-closed/
[k6-car]: https://grafana.com/docs/k6/latest/using-k6/scenarios/executors/constant-arrival-rate/
[k6-executors]: https://grafana.com/docs/k6/latest/using-k6/scenarios/executors/
[k6-alloc]: https://grafana.com/docs/k6/latest/using-k6/scenarios/concepts/arrival-rate-vu-allocation/
[k6-thr]: https://grafana.com/docs/k6/latest/using-k6/thresholds/
[k6-operator]: https://github.com/grafana/k6-operator
[tene]: https://www.infoq.com/presentations/latency-pitfalls/
[tene-thread]: https://groups.google.com/g/mechanical-sympathy/c/icNZJejUHfE
[prom-fn]: https://prometheus.io/docs/prometheus/latest/querying/functions/
[mixin-storage]: https://github.com/kubernetes-sigs/kubernetes-mixin/blob/a819073e9cfae0ca5ddfec0c0dfd8058d9efefb6/alerts/storage_alerts.libsonnet
[k8s-emptydir]: https://kubernetes.io/docs/reference/storage/volume-types/#emptydir
[k8s-metrics]: https://kubernetes.io/docs/reference/instrumentation/metrics/
[obs-route]: 01-observability-metrics.md#how-it-works-under-the-hood
[little61]: https://doi.org/10.1287/opre.9.3.383
[bristol-q]: https://people.maths.bris.ac.uk/~maajg/teaching/iqn/queues.pdf
[zukerman]: https://arxiv.org/abs/1307.2968v27
[kingman61]: https://doi.org/10.1017/S0305004100036094
[tail-scale]: https://research.google/pubs/pub40801/
[tail-scale-pdf]: https://www.barroso.org/publications/TheTailAtScale.pdf
[grpc-hedge]: https://grpc.io/docs/guides/request-hedging/
[envoy-hedge]: https://www.envoyproxy.io/docs/envoy/v1.40.0/intro/arch_overview/http/http_routing
[envoy-hedge-proto]: https://www.envoyproxy.io/docs/envoy/latest/api-v3/config/route/v3/route_components.proto
[retry-budget]: ../02-networking/08-grpc-streaming-and-gateway-resilience.md#step-17-a-retry-budget
