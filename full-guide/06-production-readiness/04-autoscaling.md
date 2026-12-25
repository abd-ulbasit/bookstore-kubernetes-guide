# 04: Autoscaling

> **HPA v2** in depth (metric types Resource/ContainerResource/Pods/Object/
> External, the `ceil(current·curMetric/targetMetric)` algorithm,
> stabilization/behavior/tolerance), **VPA** (recommender/updater/admission;
> modes; the HPA-conflict), **Cluster Autoscaler vs Karpenter** (node scaling),
> and **KEDA** (event-driven, wraps an HPA, scale-to-zero): applied by adding
> the **payments-worker** Deployment, an HPA on catalog, and a KEDA
> ScaledObject scaling payments-worker on RabbitMQ queue depth.

**Estimated time:** ~45 min read · ~2 h hands-on

**Prerequisites:** [Part 01 ch.03](../01-core-workloads/03-resources-and-qos.md): requests/limits feed HPA & VPA · [Part 06 ch.01](01-observability-metrics.md): metrics-server and custom metrics are the HPA's input · [Part 04 ch.01](../04-scheduling/01-scheduler-and-nodes.md): node scaling is *which* nodes the scheduler can use

**You'll know after this:**

- derive HPA replica counts from `ceil(current·curMetric/targetMetric)` and tune
  behavior/stabilization
- choose between HPA, VPA, Cluster Autoscaler, Karpenter and KEDA for a workload
- avoid the HPA + VPA conflict and use VPA in recommender mode safely
- write a KEDA ScaledObject for RabbitMQ queue depth with scale-to-zero
- add payments-worker, an HPA on catalog and queue-driven scaling to the
  Bookstore
- serve a Prometheus query to an HPA through an adapter, and say which component
  owns which metrics API
- use HPA tolerance and scale to zero, resize a Pod in place, and let VPA apply
  a recommendation in place

<!-- tags: autoscaling, observability, finops, day-2 -->

## Why this exists

The Bookstore has fixed replica counts: catalog 3, orders 2, payments-worker
soon. A fixed count is wrong **both ways**. Under a traffic spike (a sale),
3 catalog Pods saturate and latency/errors climb: the
[ch.01](01-observability-metrics.md) RED signals go red. At 3am with no
traffic, those same Pods sit idle burning cluster capacity you pay for
([ch.06](06-capacity-and-cost.md)). And the queue consumer is worse: when no
orders flow, a running payments-worker does nothing but cost money; when a
flood of orders hits, one consumer cannot drain the queue and payments lag.

Autoscaling makes capacity **track demand**: more Pods when busy, fewer (or
**zero**) when idle, and more **nodes** when the Pods don't fit. This is the
[Elastic Scale](#further-reading) pattern. It has three independent layers
that must be understood separately: scale the **Pods** of a workload (HPA /
VPA / KEDA), and scale the **nodes** of the cluster (Cluster Autoscaler /
Karpenter). They compose; they do not substitute.

Scaling also has a security side. Whatever can drive the metric, or write the
autoscaler object, can drive your bill. A flood of requests or messages adds
Pods and nodes you pay for, and anyone who can edit an HPA can raise its
ceiling. The [threats and controls](#threats-and-controls) table names each
case and its control.

## Mental model

Four mechanisms, four jobs:

- **HorizontalPodAutoscaler (HPA)**: *more/fewer replicas* of a workload
  based on a metric. A control loop: observe a metric, compute a desired
  replica count, patch `.spec.replicas`. The default for stateless,
  request-serving services (catalog). GA at `autoscaling/v2`.
- **VerticalPodAutoscaler (VPA)**: *bigger/smaller requests* for a
  workload's containers based on observed usage. Right-sizes one Pod rather
  than adding Pods. An add-on (not built-in). Its **recommendation mode** is
  the sizing tool for [ch.06](06-capacity-and-cost.md).
- **KEDA**: *event-driven* horizontal scaling, including **to zero**, on
  external signals (queue length, stream lag, cron, …). KEDA does **not
  replace the HPA: it creates and drives one**, adding scale-from/to-zero
  and dozens of scalers. The right tool for the payments-worker (scale on
  RabbitMQ queue depth).
- **Cluster Autoscaler / Karpenter**: *more/fewer nodes*. When HPA/KEDA
  create Pods that don't fit, the cluster autoscaler adds nodes; when nodes
  are underused it removes them. **Cluster Autoscaler** grows fixed node
  groups; **Karpenter** provisions right-sized nodes just-in-time from
  instance-type flexibility.

The HPA algorithm (memorise it, it explains every behaviour):

```
desiredReplicas = ceil[ currentReplicas × (currentMetricValue / targetMetricValue) ]
```

evaluated **per metric**; with multiple metrics the HPA computes a desired
count for each and uses the **maximum** (never the sum: it scales for the
most-stressed dimension). A **tolerance** (default 10%) suppresses scaling
when the ratio is within ±10% of 1.0 (no thrashing around the target). The
tolerance has been a field per HPA since 1.33 behind a gate,
`behavior.scaleUp.tolerance` and `behavior.scaleDown.tolerance`. It is GA and
always on since 1.37
([step 7](#7-hpa-behaviour-on-137-tolerance-windows-scale-to-zero)). KEDA's
managed HPA runs this *same* formula on the queue-length metric.

## Threats and controls

Autoscaling makes the bill follow whoever can move the metric or the scaler
object. The threats below are the ones specific to scaling. The controls are
the bounds and access rules around the scaler, not the HPA algorithm.

| Threat | Control | Goes deeper in |
|---|---|---|
| A traffic spike or a message flood scales the workload past what you can pay for (a cost attack) | `maxReplicas` on the HPA and `maxReplicaCount` on the ScaledObject, both inside the namespace ResourceQuota | [01.03](../01-core-workloads/03-resources-and-qos.md), [06.06](06-capacity-and-cost.md) |
| A subject that can edit an HPA or ScaledObject raises its bounds or retargets it | No workload ServiceAccount holds rights on autoscaling objects; only the team that owns the scaling writes them | [05.01](../05-security/01-authn-authz-rbac.md) |
| The metric source is forged or drifts, so someone else's number sets the replica count | Scale on a backlog that only trusted producers can write, and give the scaler a broker user that can read queue length and nothing else | [05.01](../05-security/01-authn-authz-rbac.md) |
| metrics-server skips kubelet certificate checks (`--kubelet-insecure-tls`), so whatever answers at a node address sets the CPU the HPA sees | Keep verification on. Give each kubelet a serving certificate from the cluster CA (`serverTLSBootstrap`), and approve each request only after checking that the requestor is that node and the names are its own (step 0) | [06.01](01-observability-metrics.md) |
| The external metrics API serves a value nobody checks, or goes down | The APIService that serves `external.metrics.k8s.io` is KEDA's metrics server here. It is cluster-wide. Install it from a pinned chart, keep its RBAC narrow and monitor it. When it is down the HPA cannot read that metric and skips the scale-downs the others suggest | [06.01](01-observability-metrics.md) |
| The custom metrics API (`custom.metrics.k8s.io`) serves a value from a Prometheus query nobody reviews, or its surface is reached by a subject that should not have it | Pin the adapter chart and image by digest, keep the rules to the series the HPA reads, watch its APIService for `Available`, and limit ingress to the adapter with a NetworkPolicy | [step 5](#5-serve-a-prometheus-query-to-the-hpa) |
| The scaler's broker credential is readable by tenants | The credential sits in a Secret that a TriggerAuthentication names, never inline in the ScaledObject | [03.02](../03-config-and-storage/02-secrets.md) |
| Pending Pods grow the node pool without limit | The node autoscaler's own maximum, set by the platform, bounds the nodes that `maxReplicas` asks for | [10.06](../10-cloud-and-managed-kubernetes/06-node-autoscaling-cost-multicloud.md) |

## Diagrams

### The HPA control loop (Mermaid)

```mermaid
flowchart TD
    ms["metrics source<br/>metrics-server (Resource)<br/>/ custom / external adapter"]
    hpa["HPA controller<br/>(every ~15s)"]
    calc["desired = ceil(current x<br/>curMetric / targetMetric)<br/>per metric -> take MAX"]
    tol{"within tolerance<br/>(±10%)?"}
    beh["apply behavior:<br/>stabilization window<br/>+ scale policies"]
    scale["patch Deployment<br/>.spec.replicas"]
    rs["ReplicaSet adds/removes<br/>Pods -> scheduler places"]

    ms --> hpa --> calc --> tol
    tol -- yes --> hpa
    tol -- no --> beh --> scale --> rs
    rs -. "new metric reading" .-> ms
```

### KEDA: RabbitMQ queue depth → ScaledObject → managed HPA → payments-worker (Mermaid)

```mermaid
flowchart LR
    ord["orders Pods<br/>publish to queue"]
    mq["RabbitMQ<br/>'orders' queue (depth N)"]
    keda["KEDA operator<br/>+ metrics adapter"]
    so["ScaledObject<br/>(83-): trigger rabbitmq<br/>value=20, min=0 max=10"]
    hpa["managed HPA<br/>(KEDA creates it)"]
    pw["payments-worker<br/>Deployment (19-)"]

    ord --> mq
    so --> keda
    keda -->|reads queue depth N| mq
    keda -->|feeds external metric| hpa
    hpa -->|"ceil(replicas x N/20)"| pw
    keda -->|"N==0 for cooldown -> scale to 0;<br/>N>=1 -> scale 0->1"| pw
    pw -->|consume, drain| mq
    %% icon: pw deploy
```

### Which autoscaler for what (ASCII)

```
 LAYER         SCALES        TRIGGER                  BOOKSTORE USE
 ─────────────────────────────────────────────────────────────────────────────
 HPA           replicas      CPU / mem / custom /     catalog (CPU)
                             external metric          orders (CPU) — optional
 VPA           requests      observed usage history   sizing tool, ch.06
                             (recommend | auto)       (recommend mode on catalog)
 KEDA          replicas      events: queue len,       payments-worker
               (incl. 0)     stream lag, cron, ...    (RabbitMQ queue depth)
 Cluster       nodes         unschedulable Pods /     conceptual (cloud);
  Autoscaler                 underused nodes          kind has fixed nodes
 Karpenter     nodes         unschedulable Pods ->    conceptual (AWS); JIT,
                             just-in-time right-size  instance-type flexible

 RULE: HPA and VPA must NOT both act on the SAME resource metric (they fight).
       HPA scales out; VPA(recommend) sizes; CA/Karpenter add nodes for them.
```

## Hands-on with the Bookstore

**Assumed working directory: the guide repo root (`full-guide/`).**

We will: (0) give the cluster a resource metrics API that still verifies its
kubelets; (1) add the **payments-worker** Deployment (its first manifest); (2)
add an **HPA** on catalog; (3) install **KEDA** and add a **ScaledObject**
scaling payments-worker on RabbitMQ queue depth; (4) run the load Job and watch
the HPA scale out, hold at its ceiling and scale back in; (5) serve a
Prometheus query to the HPA through prometheus-adapter; (6) scale on a
Prometheus query with KEDA; (7) use the 1.37 HPA behaviours, tolerance and
scale to zero; (8) resize a Pod in place; (9) let VPA apply its
recommendation in place.

The output blocks come from four recordings, and the transcript's headers list
what each did. Two ran on lab clusters whose nodes have other names than yours:
step 1, step 3, the quota and access checks in step 2 and the orders log in
step 4 ran on a single-node cluster whose namespaces had other names, and the
metrics API in step 0 and the HPA readings in step 2 ran on a three-node
cluster with the chapter's own namespace names. The third ran the whole of step
0g and step 4 on a GitHub Actions runner, a three-node kind cluster named
`bookstore` with the chapter's own namespace names, because the load needs more
room than the lab host had. The commands use the chapter's names.

The fourth recording ran steps 5 to 9, from
`examples/security-lab/labs/06-04-metrics.sh`, on a GitHub Actions runner. The
runner used the harness that mirrors `lab-on-runner.yml` with `cluster=none`.
The script makes its own one-node kind cluster, `p06-04-metrics`, on
Kubernetes 1.37.0, with `p06-04-*` namespaces and a stand-in catalog, so the
chapter's names do not appear in those blocks. It sets `serverTLSBootstrap` in
the kind config, so it does not edit the kubelet files as step 0 does. The run
took 16 minutes and exited 0 with no failed checks. The transcript header's
line "a kind cluster of 0 nodes" reflects `cluster=none`, not the cluster the
script made. The run is
[48936709008](https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/48936709008).
Steps 5 to 9 are tier A: they need a machine with a local Docker engine
(the script refuses a remote one), because the script builds the catalog
image. With everything running, the recorded node
container used 1.101 GiB of memory. Run the script only against a machine you
own.

**Start here directly.** From the repository root, `make lab-start CH=06.04`
brings a local kind cluster to step 0, with the Bookstore and RabbitMQ
running ([how it works](../examples/labs/README.md)). It covers steps 0 to 4.

### 0. Prerequisites (self-bootstrapping)

Bring up the cluster and the Bookstore as in
[ch.01 step 0](01-observability-metrics.md). Also apply the async backends:

```sh
kubectl apply -f examples/bookstore/raw-manifests/13-rabbitmq.yaml
kubectl rollout status deployment/rabbitmq -n bookstore
```

**Catalog needs room for its replicas.** Catalog spreads its replicas over the
nodes with a hard rule: `topologySpreadConstraints` on `kubernetes.io/hostname`,
`maxSkew: 1`, `DoNotSchedule`. On a three-node kind cluster the control-plane
node carries a `NoSchedule` taint. With the default `nodeTaintsPolicy: Ignore`
the rule still counts that node as an empty domain.
[04.02](../04-scheduling/02-affinity-taints-topology.md) explains the policy.
Each worker may then hold one replica, and the third waits `Pending`. A
recording on a three-node lab cluster showed that, before the shipped
Deployment changed. It now sets `nodeTaintsPolicy: Honor`, which leaves out a
node the Pod's tolerations do not cover when it counts domains. A single-node
cluster does not need the field. This is the constraint as shipped, and the
placement it gave on a runner:

```sh
kubectl get deployment catalog -n bookstore -o jsonpath='{.spec.template.spec.topologySpreadConstraints}{"\n"}'
kubectl rollout status deployment/catalog -n bookstore
kubectl get pods -n bookstore -l app=catalog -o wide
kubectl get events -n bookstore --field-selector reason=FailedScheduling
```

<!-- gate: output -->
```
[{"labelSelector":{"matchLabels":{"app":"catalog"}},"maxSkew":1,"nodeTaintsPolicy":"Honor","topologyKey":"kubernetes.io/hostname","whenUnsatisfiable":"DoNotSchedule"}]
```

<!-- gate: output -->
```
deployment "catalog" successfully rolled out
```

<!-- gate: output -->
```
NAME                       READY   STATUS    RESTARTS   AGE   IP            NODE                NOMINATED NODE   READINESS GATES
catalog-74995c78bb-ftnkc   1/1     Running   0          6s    10.244.1.4    bookstore-worker2   <none>           <none>
catalog-74995c78bb-qnw2p   1/1     Running   0          6s    10.244.2.10   bookstore-worker    <none>           <none>
catalog-74995c78bb-smgrd   1/1     Running   0          6s    10.244.1.3    bookstore-worker2   <none>           <none>
```

<!-- gate: output -->
```
No resources found in bookstore namespace.
```

This matters here because `maxReplicas` only caps what the HPA asks for. The
scheduler decides what is placed, and on a cloud cluster a node autoscaler
answers a Pod left `Pending` by adding a node (see the
[threats](#threats-and-controls)).

**A resource metrics API that checks the kubelets.** The HPA's CPU metric
needs a resource metrics API, which metrics-server serves.
[ch.01 step 1](01-observability-metrics.md) installs it and shows that on a
kind node the kubelet's certificate is refused, so the API stays down. This
run took that install through to a working API with verification left on.
First the state before it:

```sh
kubectl get apiservice v1beta1.metrics.k8s.io
kubectl top nodes
```

<!-- gate: output -->
```
Error from server (NotFound): apiservices.apiregistration.k8s.io "v1beta1.metrics.k8s.io" not found
# ...
error: Metrics API not available
```

Install the chart as ch.01 step 1 does, at its pinned version 3.14.0 in a
namespace of its own labelled `restricted`. The Pod runs but never becomes
ready, and the APIService has no endpoint behind it:

```sh
kubectl -n metrics-server get pods
kubectl get apiservice v1beta1.metrics.k8s.io
```

<!-- gate: output -->
```
NAME                             READY   STATUS    RESTARTS   AGE
metrics-server-c4994bc54-qlnvr   0/1     Running   0          43s
# ...
NAME                     SERVICE                         AVAILABLE                  AGE
v1beta1.metrics.k8s.io   metrics-server/metrics-server   False (MissingEndpoints)   43s
```

The Pod's log says why. Each node's kubelet answered with a certificate that
lists no IP address, and metrics-server refused it:

```sh
kubectl -n metrics-server logs deploy/metrics-server | grep 'Failed to scrape' | head -3
```

<!-- gate: output -->
```
E1031 12:48:31.000213       1 scraper.go:149] "Failed to scrape node" err="Get \"https://172.18.0.4:10250/metrics/resource\": tls: failed to verify certificate: x509: cannot validate certificate for 172.18.0.4 because it doesn't contain any IP SANs" node="demo-lab-worker"
E1031 12:48:31.000755       1 scraper.go:149] "Failed to scrape node" err="Get \"https://172.18.0.5:10250/metrics/resource\": tls: failed to verify certificate: x509: cannot validate certificate for 172.18.0.5 because it doesn't contain any IP SANs" node="demo-lab-worker2"
E1031 12:48:31.007548       1 scraper.go:149] "Failed to scrape node" err="Get \"https://172.18.0.3:10250/metrics/resource\": tls: failed to verify certificate: x509: cannot validate certificate for 172.18.0.3 because it doesn't contain any IP SANs" node="demo-lab-control-plane"
```

The refusal is the control working, and the fix keeps it. Each kubelet asks
the cluster CA for a serving certificate that lists its own name and
addresses, instead of signing one for itself. The kubelet configuration field
is `serverTLSBootstrap: true`. On a new kind cluster, set it in the kind
config under `kubeadmConfigPatches` with `kind: KubeletConfiguration`. This
cluster was already running, so the loop below appends the line to each node's
kubelet file (a kind node is a container named like the node), keeps the
original as `config.yaml.orig` and restarts the kubelet. Every node then files
a request that waits for approval:

```sh
for n in $(kubectl get nodes -o name | sed 's|node/||'); do
  docker exec "$n" sh -c '[ -f /var/lib/kubelet/config.yaml.orig ] || cp /var/lib/kubelet/config.yaml /var/lib/kubelet/config.yaml.orig; grep -q "^serverTLSBootstrap: true" /var/lib/kubelet/config.yaml || echo "serverTLSBootstrap: true" >> /var/lib/kubelet/config.yaml; systemctl restart kubelet && grep serverTLSBootstrap /var/lib/kubelet/config.yaml'
done
until kubectl get csr --field-selector spec.signerName=kubernetes.io/kubelet-serving -o name | grep -q .; do sleep 2; done
sleep 10   # one request for each node
kubectl get csr --field-selector spec.signerName=kubernetes.io/kubelet-serving
```

<!-- gate: output -->
```
serverTLSBootstrap: true
serverTLSBootstrap: true
serverTLSBootstrap: true
# ...
NAME        AGE   SIGNERNAME                      REQUESTOR                            REQUESTEDDURATION   CONDITION
csr-5wktd   2s    kubernetes.io/kubelet-serving   system:node:demo-lab-worker          <none>              Pending
csr-bjx5p   1s    kubernetes.io/kubelet-serving   system:node:demo-lab-worker2         <none>              Pending
csr-jg8hl   3s    kubernetes.io/kubelet-serving   system:node:demo-lab-control-plane   <none>              Pending
```

The controller manager does not approve this signer's requests on its own
([CSR signers](https://kubernetes.io/docs/reference/access-authn-authz/certificate-signing-requests/#kubernetes-signers)),
and a blanket approval would hand a certificate for a node's address to
whoever could file a request. Check each one first: the requestor must be the
node it names, and the names and addresses inside the request must be that
node's own. The loop prints both for every request, and the approval follows:

```sh
for c in $(kubectl get csr --field-selector spec.signerName=kubernetes.io/kubelet-serving -o name); do
  u=$(kubectl get "$c" -o jsonpath='{.spec.username}')
  s=$(kubectl get "$c" -o jsonpath='{.spec.request}' | base64 -d | openssl req -noout -text | grep -A1 'Alternative Name' | tail -1 | sed 's/^ *//')
  echo "${c#*/} $u $s"
done
kubectl certificate approve $(kubectl get csr --field-selector spec.signerName=kubernetes.io/kubelet-serving -o name)
```

<!-- gate: output -->
```
csr-5wktd system:node:demo-lab-worker DNS:demo-lab-worker, IP Address:172.18.0.4
csr-bjx5p system:node:demo-lab-worker2 DNS:demo-lab-worker2, IP Address:172.18.0.5
csr-jg8hl system:node:demo-lab-control-plane DNS:demo-lab-control-plane, IP Address:172.18.0.3
# ...
certificatesigningrequest.certificates.k8s.io/csr-5wktd approved
certificatesigningrequest.certificates.k8s.io/csr-bjx5p approved
certificatesigningrequest.certificates.k8s.io/csr-jg8hl approved
```

Now the same metrics-server, unchanged, can verify the kubelets. It becomes
ready, the APIService turns available, and `kubectl top` answers:

```sh
kubectl -n metrics-server rollout status deployment/metrics-server --timeout=300s
# the API server notices a few seconds after the Pod is ready
kubectl wait --for=condition=Available apiservice/v1beta1.metrics.k8s.io --timeout=120s
kubectl get apiservice v1beta1.metrics.k8s.io
kubectl top nodes
```

<!-- gate: output -->
```
deployment "metrics-server" successfully rolled out
# ...
NAME                     SERVICE                         AVAILABLE   AGE
v1beta1.metrics.k8s.io   metrics-server/metrics-server   True        82s
# ...
NAME                     CPU(cores)   CPU(%)   MEMORY(bytes)   MEMORY(%)   
demo-lab-control-plane   139m         3%       1139Mi          15%         
demo-lab-worker          37m          0%       239Mi           3%          
demo-lab-worker2         23m          0%       272Mi           3%          
```

Last, confirm that the fix did not switch verification off. The container
arguments are the chart's defaults, and none of them is an insecure flag:

```sh
kubectl -n metrics-server get deploy metrics-server -o jsonpath='{.spec.template.spec.containers[0].args}{"\n"}'
kubectl -n metrics-server get deploy metrics-server -o jsonpath='{.spec.template.spec.containers[0].args}' | grep -c insecure
```

<!-- gate: output -->
```
["--secure-port=10250","--cert-dir=/tmp","--kubelet-preferred-address-types=InternalIP,ExternalIP,Hostname","--kubelet-use-node-status-port","--metric-resolution=15s"]
# ...
0
```

> **The shortcut this run did not take.** Many guides end the story at the
> refusal with `--kubelet-insecure-tls` on metrics-server. That flag is for a
> throwaway lab only. It turns off the check that the kubelet answering is the
> kubelet the cluster knows, so anything that can answer at a node's address
> can feed metrics-server numbers, and the numbers set the replica counts and
> so the bill. Production must not use it. The
> [metrics-server FAQ](https://github.com/kubernetes-sigs/metrics-server/blob/master/FAQ.md)
> names the flag and the secure setup. The count of `0` above is the check to
> run on any cluster you inherit.

The change stays on the cluster until you undo it. The lab put each original
kubelet file back, restarted the kubelets, deleted the three requests and
uninstalled metrics-server when it finished. Keep the change while you work
through this chapter; the commands that put the kubelets back are at the end
of step 4.

### 1. Add the payments-worker Deployment

The worker has had source (`app/payments-worker/main.go`) since Part 00 but no
manifest: KEDA needs a real Deployment to scale. New files:

- A dedicated **`payments-worker-sa`** added to
  [`examples/bookstore/raw-manifests/05-serviceaccounts-rbac.yaml`](../examples/bookstore/raw-manifests/05-serviceaccounts-rbac.yaml)
  (`automountServiceAccountToken: false`, **no** Role/RoleBinding: the worker
  never calls the API; same posture as `orders-sa`).
- [`examples/bookstore/raw-manifests/19-payments-worker-deploy.yaml`](../examples/bookstore/raw-manifests/19-payments-worker-deploy.yaml)
  Its Deployment is complete: restricted security context like catalog's,
  `AMQP_URL` read from the `db-credentials` Secret, and a scheduling layer that
  matches the other workloads. Its decisions are in its header.

> **Decisions (documented in the manifest header).** *No DB_DSN*: the worker
> never touches Postgres (contrast catalog/orders). *Only `/healthz`*: a
> queue consumer has no inbound traffic and no `/readyz`
> (`app/payments-worker/main.go`); both probes hit `/healthz`, which answers
> iff the process and its consume loop are alive. *`topologySpread`
> `ScheduleAnyway`* (not `DoNotSchedule` like catalog/storefront): a
> KEDA-scaled replica must never be left `Pending` for spread; draining the
> queue wins. *`replicas: 1`* is just the resting state; **KEDA owns the
> count**; do not also hand-write an HPA for it (two controllers fighting
> `.spec.replicas`). *A headless metrics-only Service* was added to
> [`40-services.yaml`](../examples/bookstore/raw-manifests/40-services.yaml)
> (`clusterIP: None`) so the [ch.01](01-observability-metrics.md)
> ServiceMonitor can scrape `payments_processed_total`; the worker takes no
> request traffic, so there is nothing to load-balance.

[`60-networkpolicy.yaml`](../examples/bookstore/raw-manifests/60-networkpolicy.yaml)
was extended (both-ends, additive): rule 6's rabbitmq **ingress** now also
admits `app: payments-worker`, and a new rule 9 grants payments-worker
**egress** to rabbitmq:5672 (DNS egress is the pre-existing rule 2, which
already selects every Pod). All 8 prior policies are otherwise unchanged.

```sh
kubectl apply -f examples/bookstore/raw-manifests/05-serviceaccounts-rbac.yaml
kubectl apply -f examples/bookstore/raw-manifests/19-payments-worker-deploy.yaml
kubectl apply -f examples/bookstore/raw-manifests/40-services.yaml
kubectl apply -f examples/bookstore/raw-manifests/60-networkpolicy.yaml   # if a policy CNI runs
kubectl rollout status deployment/payments-worker -n bookstore
```

The `bookstore` namespace enforces `restricted`. The apply above printed no
PodSecurity warnings, and the rollout returned:

<!-- gate: output -->
```
Waiting for deployment "payments-worker" rollout to finish: 0 out of 1 new replicas have been updated...
Waiting for deployment "payments-worker" rollout to finish: 0 of 1 updated replicas are available...
deployment "payments-worker" successfully rolled out
```

The worker then logs that it is consuming the queue. This capture comes from a
run that came before the broker login moved into the `db-credentials` Secret.
Its manifest still carried the stock `guest` login, and the log lines do not
show the login either way.
[03.02](../03-config-and-storage/02-secrets.md#the-broker-login) records the
worker consuming with the Secret's login. The lines captured then:

<!-- gate: output -->
```
{"time":"2026-10-31T01:16:50.927332267Z","level":"INFO","msg":"payments-worker health server listening","addr":":8080"}
{"time":"2026-10-31T01:16:51.837100283Z","level":"INFO","msg":"consuming queue","queue":"orders"}
```

### 2. An HPA on catalog (CPU)

New file
[`examples/bookstore/raw-manifests/82-hpa-catalog.yaml`](../examples/bookstore/raw-manifests/82-hpa-catalog.yaml)
is a **built-in** `autoscaling/v2` object, so it dry-runs cleanly with no CRD.
It scales catalog on CPU utilization, the one metric metrics-server serves:

```yaml
apiVersion: autoscaling/v2
kind: HorizontalPodAutoscaler
metadata: { name: catalog, namespace: bookstore }
spec:
  scaleTargetRef: { apiVersion: apps/v1, kind: Deployment, name: catalog }
  minReplicas: 2                    # user-facing: never below 2 (stay HA)
  maxReplicas: 6                    # bounded by the namespace ResourceQuota (00-)
  metrics:
    - type: Resource                # needs metrics-server (ch.01)
      resource:
        name: cpu
        target: { type: Utilization, averageUtilization: 70 }
  behavior:
    scaleUp:
      stabilizationWindowSeconds: 60
      policies:
        - { type: Percent, value: 100, periodSeconds: 60 }   # at most 2x
        - { type: Pods,    value: 2,   periodSeconds: 60 }    # or +2 Pods
      selectPolicy: Max
    scaleDown:
      stabilizationWindowSeconds: 300   # scale IN slowly (anti-thrash)
      policies: [{ type: Percent, value: 50, periodSeconds: 60 }]
```

> **Why the applied file has no req/s metric.** A Pods metric such as
> `http_requests_per_second` is served through `custom.metrics.k8s.io`, and
> only an adapter such as the Prometheus Adapter serves that API. Without one,
> the HPA reports `<unknown>` for that metric. The HPA also skips a scale-down
> when a metric cannot be fetched and the metrics it can fetch suggest one
> ([HPA algorithm details](https://kubernetes.io/docs/tasks/run-application/horizontal-pod-autoscale/#algorithm-details)).
> A dead custom metric therefore blocks scale-in, and after a flood catalog
> would stay at its peak. Step 5 installs the adapter and records the same HPA
> with `ScalingActive` False before and True after. The fragment below shows
> how the metric is added once an adapter serves it. It has no `kind:` and is
> not applied.

```yaml
# Fragment, not applied. Add under spec.metrics once the Prometheus Adapter
# serves custom.metrics.k8s.io for http_requests_per_second.
- type: Pods
  pods:
    metric:
      name: http_requests_per_second
    target:
      type: AverageValue
      averageValue: "50"
```

Apply the HPA to its target Deployment, then read it:

```sh
kubectl apply -f examples/bookstore/raw-manifests/10-catalog-deploy.yaml   # the target
kubectl apply -f examples/bookstore/raw-manifests/82-hpa-catalog.yaml
kubectl get hpa catalog -n bookstore
kubectl describe hpa catalog -n bookstore      # per-metric values + events
```

With the metrics API serving, TARGETS shows the live CPU against the 70%
target. Idle catalog Pods use about 1m each, which is 2% of the 50m request:

<!-- gate: output -->
```
NAME      REFERENCE            TARGETS       MINPODS   MAXPODS   REPLICAS   AGE
catalog   Deployment/catalog   cpu: 2%/70%   2         6         3          0s
```

The describe output says the metric is read and the count is inside the
bounds:

<!-- gate: output -->
```
Conditions:
  Type            Status  Reason               Message
  ----            ------  ------               -------
  AbleToScale     True    ScaleDownStabilized  recent recommendations were higher than current one, applying the highest recent recommendation
  ScalingActive   True    ValidMetricFound     the HPA was able to successfully calculate a replica count from cpu resource utilization (percentage of request)
  ScalingLimited  False   DesiredWithinRange   the desired count is within the acceptable range
```

`ScalingActive True` means the HPA can read the metric. `ScalingLimited` is
the condition to watch for the ceiling: it reads `False` while the desired
count sits inside `minReplicas` and `maxReplicas`, and it changes to `True`
when the bounds clip the answer.

Catalog starts at 3 replicas, because `10-catalog-deploy.yaml` says so, and
the floor is 2. The `scaleDown` window of 300 seconds makes the HPA wait
before it takes the third one away. This loop samples the HPA and the Pods'
CPU every 30 seconds for six minutes, with no load:

```sh
start=$(date +%s)
while [ $(( $(date +%s) - start )) -lt 360 ]; do
  echo "t=+$(( $(date +%s) - start ))s"
  kubectl get hpa catalog -n bookstore --no-headers
  kubectl top pods -n bookstore -l app=catalog --no-headers
  sleep 30
done
```

The last three samples show the window ending. The Pods stay at 1m (the
shipped target is far above that), and the HPA gives up the third replica
only after five minutes:

<!-- gate: output -->
```
t=+275s
catalog   Deployment/catalog   cpu: 2%/70%   2     6     3     4m36s
catalog-74995c78bb-9csnp   1m    3Mi   
catalog-74995c78bb-rnjch   1m    3Mi   
catalog-74995c78bb-zpbgk   1m    3Mi   
t=+306s
catalog   Deployment/catalog   cpu: 2%/70%   2     6     3     5m7s
catalog-74995c78bb-9csnp   1m    2Mi   
catalog-74995c78bb-rnjch   1m    3Mi   
t=+336s
catalog   Deployment/catalog   cpu: 2%/70%   2     6     2     5m37s
catalog-74995c78bb-9csnp   1m    3Mi   
catalog-74995c78bb-rnjch   1m    3Mi   
```

`MAXPODS` is the ceiling that the threats table protects. Step 4 drives the
HPA to it under load. The namespace ResourceQuota is the hard limit under
`maxReplicas`, and it does not need a metric to show. The
quota demonstration below was recorded earlier, with the HPA applied but
unable to read a metric. A working HPA owns the replica count, so delete it
(`kubectl delete hpa catalog -n bookstore`) before you scale by hand, and
apply it again afterwards. Scale catalog past what the quota allows, and the
ReplicaSet is refused:

```sh
kubectl scale deployment/catalog -n bookstore --replicas=40
kubectl get events -n bookstore --field-selector reason=FailedCreate --sort-by=.lastTimestamp | tail -3
kubectl scale deployment/catalog -n bookstore --replicas=3
```

<!-- gate: output -->
```
24s         Warning   FailedCreate   replicaset/catalog-d994db675   Error creating: pods "catalog-d994db675-v7zqs" is forbidden: exceeded quota: bookstore-quota, requested: limits.cpu=250m, used: limits.cpu=3950m, limited: limits.cpu=4
24s         Warning   FailedCreate   replicaset/catalog-d994db675   Error creating: pods "catalog-d994db675-jt8vk" is forbidden: exceeded quota: bookstore-quota, requested: limits.cpu=250m, used: limits.cpu=3950m, limited: limits.cpu=4
22s         Warning   FailedCreate   replicaset/catalog-d994db675   (combined from similar events): Error creating: pods "catalog-d994db675-sdx6z" is forbidden: exceeded quota: bookstore-quota, requested: limits.cpu=250m, used: limits.cpu=3950m, limited: limits.cpu=4
```

The refusal names `bookstore-quota` and `limits.cpu`. The namespace had 3950m
of its 4 CPU limit in use when the next catalog Pod asked for 250m, so the Pod
never starts. The quota is the limit a flood runs into when the HPA's
`maxReplicas` is set too high.

The HPA's own access is the other half of that control. Each `can-i` asks
whether a subject may act. The last check is the positive control: the admin
identity may patch an HPA, so the `no` answers mean something.

```sh
kubectl auth can-i patch horizontalpodautoscalers -n bookstore --as=system:serviceaccount:bookstore:catalog-sa
kubectl auth can-i patch horizontalpodautoscalers -n bookstore --as=system:serviceaccount:bookstore:payments-worker-sa
kubectl auth can-i update deployments/scale -n bookstore --as=system:serviceaccount:bookstore:orders-sa
kubectl auth can-i patch horizontalpodautoscalers -n bookstore
```

The four answers, in order (catalog-sa, payments-worker-sa, orders-sa, then
the admin control):

<!-- gate: output -->
```
no
# ...
no
# ...
no
# ...
yes
```

None of the workload ServiceAccounts can raise a ceiling, and `orders-sa`
cannot write a replica count either. The admin answer is the control.

### 3. KEDA: scale payments-worker on RabbitMQ queue depth

Install KEDA into its own `keda` namespace, labelled `restricted` before the
install. The chart's three images are pinned by digest in a values file, with
the version kept in the tag beside each digest, as the baseline asks of
third-party images. The rendered Deployments set every field that `restricted`
checks: non-root, the `RuntimeDefault` seccomp profile, no privilege
escalation, a read-only root filesystem and all capabilities dropped. Install
with Helm, not a raw `releases/latest/download` URL, because that URL names a
version-pinned file that stops matching when KEDA ships a new tag.

Save this as `keda-values.yaml`:

```yaml
image:
  keda:
    tag: "2.21.0@sha256:81fe6547ce8d1cc29273f887b76507e9b853e5bc1f875ec23fe60061a38ed809"
  metricsApiServer:
    tag: "2.21.0@sha256:255375037fe592732eeb554743aae360c2da88cf0b9b1258d0a987ef885f0881"
  webhooks:
    tag: "2.21.0@sha256:e1969628cca6123e32eea13c47c75817091af2657fa68d9d0d58a8620d1b75b1"
```

Check that the render uses those digests:

```sh
helm repo add kedacore https://kedacore.github.io/charts
helm repo update
helm template keda kedacore/keda --version 2.21.0 --namespace keda \
  -f keda-values.yaml --include-crds | grep -E 'image: .*ghcr.io/kedacore'
```

<!-- gate: output -->
```
          image: "ghcr.io/kedacore/keda:2.21.0@sha256:81fe6547ce8d1cc29273f887b76507e9b853e5bc1f875ec23fe60061a38ed809"
          image: "ghcr.io/kedacore/keda-metrics-apiserver:2.21.0@sha256:255375037fe592732eeb554743aae360c2da88cf0b9b1258d0a987ef885f0881"
          image: "ghcr.io/kedacore/keda-admission-webhooks:2.21.0@sha256:e1969628cca6123e32eea13c47c75817091af2657fa68d9d0d58a8620d1b75b1"
```

Before the install, dry-run the render in the labelled namespace. A server-side
dry run runs the PodSecurity admission check on each Deployment's pod template,
so the count of PodSecurity warnings should be zero:

```sh
kubectl create namespace keda
kubectl label namespace keda \
  pod-security.kubernetes.io/enforce=restricted \
  pod-security.kubernetes.io/audit=restricted \
  pod-security.kubernetes.io/warn=restricted
helm template keda kedacore/keda --version 2.21.0 --namespace keda \
  -f keda-values.yaml --include-crds > keda-render.yaml
kubectl apply --server-side --dry-run=server -f keda-render.yaml 2>&1 | grep -c "server dry run"
kubectl apply --server-side --dry-run=server -f keda-render.yaml 2>&1 | grep -ci podsecurity
```

The first count is the number of objects the server accepts, and the second is
the number of PodSecurity warnings:

<!-- gate: output -->
```
29
# ...
0
```

A zero count means something only if the check can fail. As a control, dry-run
a Deployment whose container sets `privileged: true` in the same namespace. It
draws the warning:

<!-- gate: output -->
```
Warning: would violate PodSecurity "restricted:latest": privileged (container "app" must not set securityContext.privileged=true), allowPrivilegeEscalation != false (container "app" must set securityContext.allowPrivilegeEscalation=false), unrestricted capabilities (container "app" must set securityContext.capabilities.drop=["ALL"]), runAsNonRoot != true (pod or container "app" must set securityContext.runAsNonRoot=true), seccompProfile (pod or container "app" must set securityContext.seccompProfile.type to "RuntimeDefault" or "Localhost")
```

Install the chart with the same values file:

```sh
helm install keda kedacore/keda --version 2.21.0 \
  --namespace keda -f keda-values.yaml --wait
kubectl -n keda rollout status deployment/keda-operator
```

The scaler's broker credential is a user of its own. The broker has no `guest`
user, and the login that the other Pods share comes from the `db-credentials`
Secret ([03.02](../03-config-and-storage/02-secrets.md#the-broker-login)); the
scaler does not use it. The new user may read the `orders` queue and nothing
else: its configure and write permissions match no resource. The password comes
from `openssl`, is never printed, and lives only in the Secret:

```sh
PW="$(openssl rand -hex 24)"
kubectl -n bookstore exec deploy/rabbitmq -- rabbitmqctl add_user keda-scaler "$PW"
kubectl -n bookstore exec deploy/rabbitmq -- rabbitmqctl set_permissions -p / keda-scaler '^$' '^$' '^orders$'
kubectl -n bookstore exec deploy/rabbitmq -- rabbitmqctl list_user_permissions keda-scaler --formatter json
kubectl -n bookstore create secret generic rabbitmq-conn \
  --from-literal=host="amqp://keda-scaler:$PW@rabbitmq.bookstore.svc.cluster.local:5672/"
unset PW
```

The broker's answer:

<!-- gate: output -->
```
[
{"vhost":"/","configure":"^$","write":"^$","read":"^orders$"}
]
```

Each permission is a regular expression, and `^orders$` matches exactly one
queue. Read on `orders` is the only grant. This lab run did not install KEDA
on the shared lab cluster, and the scaler itself was not run. The render, the
restricted dry run and the broker's grant above are the evidence in this
chapter. The install, the scale-out and the scale-to-zero are not run here.
Run them on a cluster you own, after the install above. Step 6 installs the
same chart and runs a Prometheus trigger through scale-out, scale-to-zero and
fallback, so the KEDA mechanics have a recording there.

The `bookstore` namespace is default-deny, and no rule of
`60-networkpolicy.yaml` admits the KEDA operator to RabbitMQ. Without one the
`ScaledObject` does not become ready. Save this as `keda-to-rabbitmq.yaml`:

```yaml
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-keda-to-rabbitmq
  namespace: bookstore
spec:
  podSelector:
    matchLabels:
      app: rabbitmq
  policyTypes: ["Ingress"]
  ingress:
    - from:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: keda
          podSelector:
            matchLabels:
              app.kubernetes.io/name: keda-operator
      ports:
        - { protocol: TCP, port: 5672 }
```

Apply it and the two KEDA objects. The queue is empty, so after the cooldown
KEDA takes payments-worker to no replicas:

```sh
kubectl apply -f keda-to-rabbitmq.yaml
kubectl apply -f examples/bookstore/raw-manifests/83-keda-scaledobject.yaml
kubectl wait --for=condition=Ready scaledobject/payments-worker -n bookstore --timeout=120s
kubectl wait --for=jsonpath='{.spec.replicas}'=0 deployment/payments-worker -n bookstore --timeout=300s
kubectl get scaledobject,hpa -n bookstore
```

[09.01](../09-end-to-end-bookstore/01-bookstore-end-to-end.md) installed the
same chart and applied `83-` on a runner, beside the rest of the platform.
There the `ScaledObject` stayed not ready until a NetworkPolicy admitted the
KEDA operator to RabbitMQ, because the Bookstore's default-deny policy has no
such rule. Read the object's `Ready` condition after the apply, and not only
the Pods.

New file
[`examples/bookstore/raw-manifests/83-keda-scaledobject.yaml`](../examples/bookstore/raw-manifests/83-keda-scaledobject.yaml)
(a `TriggerAuthentication` and a `ScaledObject`, which names the Secret that
step 3 creates above). Core object:

```yaml
apiVersion: keda.sh/v1alpha1
kind: ScaledObject
metadata: { name: payments-worker, namespace: bookstore }
spec:
  scaleTargetRef: { apiVersion: apps/v1, kind: Deployment, name: payments-worker }
  pollingInterval: 15               # check queue depth every 15s
  cooldownPeriod: 60                # 60s idle before scaling to 0
  minReplicaCount: 0                # SCALE TO ZERO when the queue is empty
  maxReplicaCount: 10               # bounded by the namespace ResourceQuota (00-)
  triggers:
    - type: rabbitmq
      metadata:
        protocol: amqp              # read queue length over AMQP (5672)
        queueName: orders           # the queue orders publishes / worker consumes
        mode: QueueLength
        value: "20"                 # target msgs/replica -> desired=ceil(len/20)
        activationValue: "1"        # 0 -> 1 as soon as ≥1 message waits
      authenticationRef: { name: rabbitmq-trigger-auth }
```

> **KEDA wraps an HPA.** `83-` does **not** contain an HPA. KEDA's operator
creates one for the ScaledObject, with the live queue length as its external
metric, and that HPA runs the same `ceil(replicas × len/value)` formula as the
catalog HPA. The one thing a plain HPA cannot do, moving between 0 and 1, KEDA
does itself: it scales the Deployment to `minReplicaCount` once the trigger has
been inactive for `cooldownPeriod`, and back up when a message arrives.

> **CRD-backed objects.** `ScaledObject` and `TriggerAuthentication` are KEDA
CRDs (`keda.sh/v1alpha1`). Before KEDA is installed, a server dry run of `83-`
fails with `no matches for kind "ScaledObject" in version "keda.sh/v1alpha1"`,
as it did in the lab run. That is expected, not a defect, the same as the
Gateway API and Kyverno objects in earlier chapters. The `19-` Deployment and
the `82-` HPA are built-ins and dry-run cleanly.


### 4. The load Job, the ceiling and the scale-in

The load comes from the Job and the two NetworkPolicies in [06.06 section
1](06-capacity-and-cost.md#1-measure-catalogs-real-usage), which use a curl
image pinned by digest and the restricted `securityContext`. Save its two YAML
blocks as `load-allow.yaml` and `load-catalog.yaml`. One change is needed. The
Job runs 180 seconds, and the HPA needs longer to reach its ceiling: the
`scaleUp` policy above takes the larger of two more Pods or a doubling every
60 seconds, after a 60 second stabilization window. From 2 replicas that is 4,
then 6, so edit `+ 180` to `+ 420` in the Job's loop and check the line:

```sh
sed 's/+ 180 ))/+ 420 ))/' load-catalog.yaml > load-catalog.tmp && mv load-catalog.tmp load-catalog.yaml
grep -n 'end=' load-catalog.yaml
kubectl apply -f load-allow.yaml
kubectl apply -f load-catalog.yaml
```

<!-- gate: output -->
```
29:              end=$(( $(date +%s) + 420 ))
# ...
serviceaccount/load-generator-sa created
networkpolicy.networking.k8s.io/allow-load-generator-egress created
networkpolicy.networking.k8s.io/allow-load-generator-to-catalog created
# ...
job.batch/load-catalog created
```

Before you trust a load test, check that the load reaches the service under
test. This request runs from the load Pod itself, through the two policies
above:

```sh
kubectl -n bookstore wait --for=condition=Ready pod -l job-name=load-catalog --timeout=120s
kubectl -n bookstore exec job/load-catalog -- \
  curl -sS -m 5 -o /dev/null -w '%{http_code}\n' http://catalog.bookstore.svc.cluster.local/books
```

<!-- gate: output -->
```
200
```

The check earned its place. The first runs on a runner sent no load at all: the
Job's curl could not resolve the Service name, because Docker copies the VM's
DNS search domain into the kind nodes and curl's resolver gives up on it. The
load Pod still used about 500m of CPU, since failing requests in a tight loop
cost CPU, while catalog stayed at 1m. A load Pod that burns CPU while the
service idles is the sign.

Watch the HPA and the Pods' CPU from the same shell, every 20 seconds, with the
loop from step 2 (change the pause to 20 and drop the `-l app=catalog` filter
so the load Pod shows). This is the first two minutes at the shipped 70%
target. Each catalog Pod requests 50m, so the target is 35m of CPU per Pod.
Here are the first and the last of the 6 samples:

<!-- gate: output -->
```
t=+0s
catalog   Deployment/catalog   cpu: 2%/70%   2     6     2     6m33s
catalog-74995c78bb-ftnkc   1m    3Mi    
catalog-74995c78bb-qnw2p   1m    3Mi    
postgres-0                 13m   29Mi   
redis-574bb544f-mzxtr      2m    3Mi    
```

<!-- gate: output -->
```
t=+101s
catalog   Deployment/catalog   cpu: 39%/70%   2     6     2     8m14s
catalog-74995c78bb-ftnkc   20m    7Mi    
catalog-74995c78bb-qnw2p   18m    7Mi    
load-catalog-6ljb2         499m   11Mi   
postgres-0                 18m    33Mi   
redis-574bb544f-mzxtr      8m     3Mi    

```

The two catalog Pods settled at 20m and 18m, which is 39% of the request
and under the 70% target, so the HPA correctly held at 2 replicas. The
generator cost far more than the service under test: the load Pod used
499m and Postgres 18m. At the shipped target this load does not add a
replica, and that is the right answer.

To see the ceiling, lower only the target. The bounds stay as shipped. At 5%
the formula asks for `ceil(2 x 39/5)`, which is 16 replicas,
and the ceiling of 6 is what stops it. That stop is the property that bounds
a cost attack. Patch the target, sample every 20 seconds, and read the HPA's
conditions once it has held at 6 for a minute:

```sh
kubectl patch hpa catalog -n bookstore --type json \
  -p '[{"op":"replace","path":"/spec/metrics/0/resource/target/averageUtilization","value":5}]'
```

Watch the count climb, and press Ctrl+C once it shows 6:

```sh
kubectl get hpa catalog -n bookstore -w
```

```sh
kubectl wait --for=jsonpath='{.status.currentReplicas}'=6 hpa/catalog -n bookstore --timeout=360s
kubectl describe hpa catalog -n bookstore | sed -n '/^Conditions:/,$p'
```

The samples below keep the time and the HPA line. The `scaleUp` policy takes
the larger of two more Pods or a doubling every 60 seconds, after a 60 second
stabilization window, so 2 became 4 and then 6, a minute or so apart. At 283
seconds it was still at 6 with the Job running:

<!-- gate: output -->
```
t=+61s
catalog   Deployment/catalog   cpu: 39%/5%   2     6     2     9m35s
# ...
t=+81s
catalog   Deployment/catalog   cpu: 39%/5%   2     6     4     9m55s
# ...
t=+141s
catalog   Deployment/catalog   cpu: 18%/5%   2     6     6     10m
# ...
t=+283s
catalog   Deployment/catalog   cpu: 15%/5%   2     6     6     13m
```

While the Job ran, CPU stayed above the target, so the desired count stayed
above the ceiling. The HPA's conditions say so. `ScalingLimited` is `True` with
the reason `TooManyReplicas`, and `ScalingActive` is `True`, so the metric was
read:

<!-- gate: output -->
```
Conditions:
  Type            Status  Reason             Message
  ----            ------  ------             -------
  AbleToScale     True    ScaleUpStabilized  recent recommendations were lower than current one, applying the lowest recent recommendation
  ScalingActive   True    ValidMetricFound   the HPA was able to successfully calculate a replica count from cpu resource utilization (percentage of request)
  ScalingLimited  True    TooManyReplicas    the desired replica count is more than the maximum replica count
  ScaledToZero    False   NotScaledToZero    the HPA controller did not scale the workload to zero
```

The Deployment and the Job, read after the loop:

<!-- gate: output -->
```
NAME      READY   UP-TO-DATE   AVAILABLE   AGE
catalog   6/6     6            6           13m
```

<!-- gate: output -->
```
NAME           STATUS     COMPLETIONS   DURATION   AGE
load-catalog   Complete   1/1           7m2s       7m5s
```

The Job ran its 420 seconds and completed. The `scaleDown` policy holds the
replicas for 300 seconds after the load stops, then releases at most half of
them every 60 seconds. This is the same loop for the 22 samples after the Job,
30 seconds apart. The count was still 6 at 301 seconds and had fallen
by the next sample:

<!-- gate: output -->
```
t=+0s
catalog   Deployment/catalog   cpu: 15%/5%   2     6     6     13m
# ...
t=+301s
catalog   Deployment/catalog   cpu: 2%/5%   2     6     6     18m
# ...
t=+332s
catalog   Deployment/catalog   cpu: 2%/5%   2     6     3     19m
# ...
t=+633s
catalog   Deployment/catalog   cpu: 2%/5%   2     6     2     24m
```

The count reached the floor of 2 by 633 seconds.

The HPA's events record each change with its reason:

<!-- gate: output -->
```
  Normal   SuccessfulRescale             15m                horizontal-pod-autoscaler  New size: 4; reason: cpu resource utilization (percentage of request) above target
  Normal   SuccessfulRescale             14m                horizontal-pod-autoscaler  New size: 6; reason: cpu resource utilization (percentage of request) above target
  Normal   SuccessfulRescale             5m54s              horizontal-pod-autoscaler  New size: 3; reason: All metrics below target
  Normal   SuccessfulRescale             54s (x2 over 19m)  horizontal-pod-autoscaler  New size: 2; reason: All metrics below target
```


Orders publishes to the queue when `AMQP_URL` is set, and `14-` reads it from
the `db-credentials` Secret, so the queue fills when orders arrive. Each
`POST /orders` adds one message, and the worker drains it. The lab run of this
chapter came before that change and its orders log showed `AMQP_URL` unset, so
it has no queue traffic to report.
[03.02](../03-config-and-storage/02-secrets.md#the-broker-login) posts two
orders and shows the worker consuming them. To drive the scaler in your load
test, post orders as well as reading the catalog.

**Check your work.** From the repository root, `make lab-check CH=06.04` tells
you which points of this lab are done and which are not yet.
It covers steps 0 to 4. Steps 5 to 9 are a script with a cluster of its own.

To put the kubelets back yourself, after `lab-check`, when you no longer need
the metrics API on this cluster:

```sh
for n in $(kubectl get nodes -o name | sed 's|node/||'); do
  docker exec "$n" sh -c 'if [ -f /var/lib/kubelet/config.yaml.orig ]; then mv /var/lib/kubelet/config.yaml.orig /var/lib/kubelet/config.yaml && rm -f /var/lib/kubelet/pki/kubelet-server-* && systemctl restart kubelet; fi'
done
```

### 5. Serve a Prometheus query to the HPA

**Run it with its script.** The blocks in steps 5 to 9 show what
[labs/06-04-metrics.sh](../examples/security-lab/labs/06-04-metrics.sh) runs,
so do not paste them as they stand.

Step 2 left the Pods metric `http_requests_per_second` out of the applied
HPA and showed it as a fragment. A Pods metric is answered by the custom
metrics API, `custom.metrics.k8s.io`. metrics-server serves only resource
metrics, so until something serves that group the HPA reports `<unknown>`
for it. Its `ScalingActive` condition is False when every metric is
unreadable, or when some are unreadable and the readable ones suggest a
scale-down. It stays True when they suggest a scale-up (the paragraph after
the first conditions block explains why). This step installs
prometheus-adapter as that something. The `<unknown>` in TARGETS then
becomes a number, and in this lab the condition goes from False to True.

Steps 5 to 9 ran from one script, `labs/06-04-metrics.sh`, on a one-node
kind cluster of its own. It labels five `p06-04-*` namespaces `restricted`
before anything is installed in them, and it runs a stand-in catalog (the
guide's catalog image with no database), a tiny queue exporter and one
Prometheus replica. [06.01](01-observability-metrics.md) builds the full
monitoring stack, so this section does not repeat it. Prometheus ran with no
operator. Its scrape configuration is a plain file, and its only right on the
API is one Role that lets it get, list and watch Pods in the app namespace.
Run the script yourself with `bash
full-guide/examples/security-lab/labs/06-04-metrics.sh`. It refuses to run
if a cluster of its name exists and deletes its cluster at the end.

Two helpers from the script appear below. `backlog N` writes the stand-in
queue's depth, the series `lab_backlog{queue="jobs"}`. `prom 'QUERY'` sends
a query to Prometheus through the API server's service proxy and prints the
result, or `empty result` when there is none:

```sh
backlog() { kubectl -n p06-04-app exec deploy/backlog -- sh -c "printf '# TYPE lab_backlog gauge\nlab_backlog{queue=\"jobs\"} $1\n' > /www/metrics.txt"; }
prom() { kubectl get --raw "/api/v1/namespaces/p06-04-monitoring/services/prometheus:9090/proxy/api/v1/query?query=$(jq -rn --arg q "$1" '$q|@uri')" | jq -r 'if (.data.result|length)==0 then "empty result" else (.data.result[] | (.metric|tojson) + " " + .value[1]) end'; }
```

Check the labels first. Every namespace in this lab carries the `restricted`
level that the adapter, KEDA and VPA run under:

```sh
kubectl get namespaces -l pod-security.kubernetes.io/enforce=restricted
```

<!-- gate: output -->
```
NAME                    STATUS   AGE
p06-04-app              Active   1s
p06-04-keda             Active   0s
p06-04-metrics-server   Active   0s
p06-04-monitoring       Active   0s
p06-04-vpa              Active   0s
```

Apply the HPA from step 2 with the Pods metric added. No adapter serves it
yet:

```sh
kubectl apply -f - <<'YAML'
apiVersion: autoscaling/v2
kind: HorizontalPodAutoscaler
metadata: { name: catalog, namespace: p06-04-app }
spec:
  scaleTargetRef: { apiVersion: apps/v1, kind: Deployment, name: catalog }
  minReplicas: 2
  maxReplicas: 4
  metrics:
    - type: Resource
      resource: { name: cpu, target: { type: Utilization, averageUtilization: 70 } }
    - type: Pods
      pods:
        metric: { name: http_requests_per_second }
        target: { type: AverageValue, averageValue: "10" }
  behavior:
    scaleDown: { stabilizationWindowSeconds: 30 }   # lab only: the chapter's HPA keeps 300
YAML
```

```sh
kubectl get apiservice v1beta1.custom.metrics.k8s.io
```

<!-- gate: output -->
```
Error from server (NotFound): apiservices.apiregistration.k8s.io "v1beta1.custom.metrics.k8s.io" not found
```

```sh
kubectl -n p06-04-app get hpa catalog
```

<!-- gate: output -->
```
NAME      REFERENCE            TARGETS                     MINPODS   MAXPODS   REPLICAS   AGE
catalog   Deployment/catalog   cpu: 2%/70%, <unknown>/10   2         4         2          31s
```

```sh
kubectl -n p06-04-app describe hpa catalog | sed -n '/^Conditions:/,/^Events:/p'
```

<!-- gate: output -->
```
Conditions:
  Type           Status  Reason               Message
  ----           ------  ------               -------
# ...
  ScalingActive  False   FailedGetPodsMetric  the HPA was unable to compute the replica count: unable to get metric http_requests_per_second: unable to fetch metrics from custom metrics API: no custom metrics API (custom.metrics.k8s.io) registered
Events:
```

The `FailedGetPodsMetric` reason names the missing API group. The fix is
an adapter that serves it, and the HPA itself needs no change.

`ScalingActive` is False here because CPU at 1% proposes fewer replicas
than the current 2, and the HPA refuses to scale down while one of its
metrics cannot be fetched. With CPU above its target the same HPA would
scale up and report `ScalingActive` True while the Pods metric stayed
`<unknown>`. So read the TARGETS column for `<unknown>`, not only the
condition. The controller source says the same: the condition is set False
when every metric is invalid, or when some are invalid and the replica
count from the valid ones is below the current count
(`computeReplicasForMetrics` in
`pkg/controller/podautoscaler/horizontal.go`).

The adapter's rules are the part to read. Each entry in `rules.custom` does
four things:

- `seriesQuery` selects the series the adapter discovers.
- `resources.overrides` maps the `namespace`, `pod` and `service` labels to
  Kubernetes objects, so the adapter knows which Pod or Service a value
  belongs to.
- `name` renames the series. Here `http_requests_total` is served as
  `http_requests_per_second`, the name the HPA asks for.
- `metricsQuery` computes the value. The adapter fills `<<.Series>>`,
  `<<.LabelMatchers>>` and `<<.GroupBy>>` for each request. The query takes a
  one-minute rate and groups it by pod.

A Pods metric accepts only the target type `AverageValue`, while Object and
External metrics also accept `Value`. The rule's query must therefore return
one value per Pod, as the per-pod grouping (`GroupBy`) does. The pinned adapter,
v0.12.0, is the latest release, from 2024-05-17. The lab ran it on
Kubernetes 1.37.0 without a problem, but a platform team choosing between
the adapter and KEDA should weigh that release cadence.

The adapter reads the series again every `metricsRelistInterval`. The lab set
15 seconds, and the chart default is one minute. A new series is served only
after the next relist, so allow up to one interval for a new metric to
appear. The second rule serves `lab_backlog` on Services, for step 7.

The API returns quantities in milli units. `199m` is 0.199 requests per
second for one Pod. The HPA prints the same units, so `15619m / 10` in the
Metrics block below is 15.619 against a target of 10.

Install the adapter from the pinned chart. The image is pinned by digest in
the values file, with the tag kept beside it:

```sh
cat > adapter-values.yaml <<'YAML'
image:
  # registry.k8s.io/prometheus-adapter/prometheus-adapter:v0.12.0
  tag: "v0.12.0@sha256:932eae60e2bcf9c4660d6442da066ef1a79b4ea7cc232c61c7303069216ca006"
prometheus: { url: http://prometheus.p06-04-monitoring.svc, port: 9090 }
metricsRelistInterval: 15s          # lab only: the default is 1m
resources:
  requests: { cpu: 20m, memory: 64Mi }
  limits: { memory: 192Mi }
rules:
  default: false
  custom:
    - seriesQuery: 'http_requests_total{namespace!="",pod!=""}'
      resources:
        overrides:
          namespace: { resource: namespace }
          pod: { resource: pod }
      name: { matches: "^(.*)_total$", as: "${1}_per_second" }
      metricsQuery: 'sum(rate(<<.Series>>{<<.LabelMatchers>>}[1m])) by (<<.GroupBy>>)'
    - seriesQuery: 'lab_backlog{namespace!="",service!=""}'
      resources:
        overrides:
          namespace: { resource: namespace }
          service: { resource: service }
      metricsQuery: 'sum(<<.Series>>{<<.LabelMatchers>>}) by (<<.GroupBy>>)'
YAML
helm repo add prometheus-community https://prometheus-community.github.io/helm-charts
helm install prometheus-adapter prometheus-community/prometheus-adapter --version 5.4.3 --namespace p06-04-monitoring -f adapter-values.yaml --wait --timeout 4m 2>&1 | grep -E '^(NAME|STATUS|CHART)'
```

<!-- gate: output -->
```
NAME: prometheus-adapter
NAMESPACE: p06-04-monitoring
STATUS: deployed
```

The adapter is cluster-wide API surface. Once its APIService is Available,
any client allowed to read `custom.metrics.k8s.io` gets whatever the rules
expose. Three controls keep it small:

- The chart and the image are pinned, so an upgrade is a reviewed change.
  The chart's own container settings are already non-root, read-only and
  all capabilities dropped (chart values, cited in Further reading).
- The rules list two series and nothing else. `rules.default: false` turns
  off the chart's default rules, so no other series is served.
- The monitoring namespace has a default-deny ingress NetworkPolicy with
  three allows in `labs/06-04-metrics.sh`: port 9090 from Pods in that
  namespace and from the KEDA namespace, and port 6443 so the API server can
  call the adapter. The 6443 rule has no source, because the API server's
  address is not a Pod's. A cluster that knows its control-plane range can
  narrow it with an `ipBlock`. This lab sent no denied request, so it shows
  the allows working (the scrape targets are up) and not the denial.

Only the app and monitoring namespaces have a NetworkPolicy in this lab.
The KEDA, VPA and metrics-server namespaces have none, so the API
servers and controllers there accept connections from any Pod. A
cluster you run should limit ingress to each API group's server the same
way (see Production notes).

Read the chart's ClusterRoles with `helm template` before the install, and
watch the APIService afterwards.

Check that the group is served and that the HPA reads it:

```sh
kubectl get apiservice v1beta1.custom.metrics.k8s.io
kubectl get --raw /apis/custom.metrics.k8s.io/v1beta1 | jq -r '.resources[].name'
kubectl get --raw "/apis/custom.metrics.k8s.io/v1beta1/namespaces/p06-04-app/pods/*/http_requests_per_second" | jq -r '.items[] | .describedObject.name + " " + .metricName + " " + .value'
kubectl -n p06-04-app get hpa catalog
kubectl -n p06-04-app describe hpa catalog | sed -n '/^Conditions:/,/^Events:/p'
```

<!-- gate: output -->
```
NAME                            SERVICE                                AVAILABLE   AGE
v1beta1.custom.metrics.k8s.io   p06-04-monitoring/prometheus-adapter   True        40s
```

<!-- gate: output -->
```
namespaces/http_requests_per_second
pods/http_requests_per_second
namespaces/lab_backlog
services/lab_backlog
```

<!-- gate: output -->
```
catalog-94c874478-fmw5n http_requests_per_second 199m
catalog-94c874478-lhnl2 http_requests_per_second 199m
```

<!-- gate: output -->
```
NAME      REFERENCE            TARGETS                MINPODS   MAXPODS   REPLICAS   AGE
catalog   Deployment/catalog   cpu: 1%/70%, 199m/10   2         4         2          106s
```

<!-- gate: output -->
```
Conditions:
  Type            Status  Reason            Message
  ----            ------  ------            -------
  AbleToScale     True    ReadyForNewScale  recommended size matches current size
  ScalingActive   True    ValidMetricFound  the HPA was able to successfully calculate a replica count from cpu resource utilization (percentage of request)
  ScalingLimited  True    TooFewReplicas    the desired replica count is less than the minimum replica count
Events:
```

The `ScalingActive` condition went from False with `FailedGetPodsMetric` to
True with `ValidMetricFound`. The message names the CPU metric in this
sample. The check that matters is the TARGETS column: `<unknown>` became
`199m`, so the Pods metric is now served. The TARGETS column lists both
metrics, and with several metrics the HPA takes the largest desired count
(the algorithm above).

Now load the catalog and watch the request rate drive the count. The script
read the HPA four times, 30 seconds apart, after it started one load Pod:

```sh
kubectl -n p06-04-app scale deploy/load --replicas=1
kubectl -n p06-04-app get hpa catalog --no-headers
kubectl -n p06-04-app describe hpa catalog | sed -n '/^Metrics:/,/^Min replicas/p'
```

<!-- gate: output -->
```
t=+0s
catalog   Deployment/catalog   cpu: 1%/70%, 199m/10   2     4     2     106s
t=+30s
catalog   Deployment/catalog   cpu: 7%/70%, 15307m/10   2     4     2     2m16s
t=+60s
catalog   Deployment/catalog   cpu: 5%/70%, 15498m/10   2     4     4     2m46s
t=+90s
catalog   Deployment/catalog   cpu: 6%/70%, 15619m/10   2     4     4     3m16s
```

<!-- gate: output -->
```
Metrics:                                               ( current / target )
  resource cpu on pods  (as a percentage of request):  6% (6m) / 70%
  "http_requests_per_second" on pods:                  15619m / 10
Min replicas:                                          2
```

The count went from 2 to 4 after the request rate passed the target. The CPU
figure stayed low the whole time (5% to 7% of the request, against a target
of 70%), so only the custom metric drove the scale. The fragment in step 2
is now real: the Pods entry above is that fragment with a target of 10 per
Pod, so that the lab's small request rate can move it.

### 6. KEDA's Prometheus scaler

Step 3 shows the KEDA install with pinned images under `restricted`, but its
lab run did not perform it. The lab for this step did: chart 2.21.0 and the
same `keda-values.yaml` as step 3, in the `p06-04-keda` namespace. Then check
which APIService KEDA owns:

```sh
kubectl get apiservice v1beta1.external.metrics.k8s.io -o jsonpath='{.spec.service.namespace}/{.spec.service.name}{"\n"}'
```

<!-- gate: output -->
```
p06-04-keda/keda-operator-metrics-apiserver
```

KEDA's metrics server is the backend of `external.metrics.k8s.io`. The
adapter in step 5 serves `custom.metrics.k8s.io` only, so the two do not
compete for a group. Step 7 uses an Object metric for the same reason: the
External group is KEDA's.

A Prometheus query can return nothing, and the answer decides what a scaler
does. The lab's `prom` helper sends a query to the Prometheus API and prints
the result, or `empty result` when there is none:

```sh
prom 'sum(lab_backlog{queue="gone"})'
prom 'sum(lab_backlog{queue="gone"}) or vector(0)'
prom 'sum(lab_backlog{queue="jobs"}) or vector(0)'
```

<!-- gate: output -->
```
empty result
# ...
{} 0
# ...
{} 0
```

KEDA's default is `ignoreNullValues: true`, so an empty result counts as
zero. `or vector(0)` gives the same answer in the query itself. Both make an
idle queue scale to zero without an error. The outage further down shows what
that costs.

Create the ScaledObject. The consumer is a stand-in Deployment that the
script makes with its `busybox_deploy` helper:

```sh
kubectl apply -f - <<'YAML'
apiVersion: keda.sh/v1alpha1
kind: ScaledObject
metadata: { name: consumer-keda, namespace: p06-04-app }
spec:
  scaleTargetRef: { name: consumer-keda }
  pollingInterval: 5               # lab only: the default is 30
  cooldownPeriod: 20               # lab only: the default is 300
  minReplicaCount: 0
  maxReplicaCount: 5
  fallback: { failureThreshold: 3, replicas: 4 }
  triggers:
    - type: prometheus
      metadata:
        serverAddress: http://prometheus.p06-04-monitoring.svc:9090
        query: sum(lab_backlog{queue="jobs"}) or vector(0)
        threshold: "10"            # one replica per 10 jobs
        activationThreshold: "5"   # at 5 or fewer jobs the workload stays at zero
YAML
kubectl -n p06-04-app get scaledobject consumer-keda
kubectl -n p06-04-app get hpa keda-hpa-consumer-keda
```

<!-- gate: output -->
```
scaledobject.keda.sh/consumer-keda created
# ...
NAME            SCALETARGETKIND      SCALETARGETNAME   MIN   MAX   READY   ACTIVE   FALLBACK   PAUSED   TRIGGERS     AUTHENTICATIONS   AGE
consumer-keda   apps/v1.Deployment   consumer-keda     0     5     True    False    False      False    prometheus                     2s
# ...
NAME                     REFERENCE                  TARGETS              MINPODS   MAXPODS   REPLICAS   AGE
keda-hpa-consumer-keda   Deployment/consumer-keda   <unknown>/10 (avg)   1         5         0          2s
```

`threshold` is the target: one replica per 10 jobs. The
`activationThreshold` keeps the Deployment at zero while the value is 5 or
less. `fallback` answers when the scaler errors: after three consecutive
failures KEDA holds 4 replicas. KEDA creates and drives the HPA, which is
the `keda-hpa-` object in the output.

Three jobs stay under the activation threshold, and twelve switch it on.
The lab's `backlog N` helper sets the queue depth on the stand-in exporter.

```sh
backlog 3
kubectl -n p06-04-app get scaledobject consumer-keda
kubectl -n p06-04-app get deploy consumer-keda
backlog 12
kubectl -n p06-04-app get scaledobject consumer-keda
kubectl -n p06-04-app get deploy consumer-keda
```

<!-- gate: output -->
```
NAME            SCALETARGETKIND      SCALETARGETNAME   MIN   MAX   READY   ACTIVE   FALLBACK   PAUSED   TRIGGERS     AUTHENTICATIONS   AGE
consumer-keda   apps/v1.Deployment   consumer-keda     0     5     True    False    False      False    prometheus                     27s
NAME            READY   UP-TO-DATE   AVAILABLE   AGE
consumer-keda   0/0     0            0           27s
# ...
NAME            SCALETARGETKIND      SCALETARGETNAME   MIN   MAX   READY   ACTIVE   FALLBACK   PAUSED   TRIGGERS     AUTHENTICATIONS   AGE
consumer-keda   apps/v1.Deployment   consumer-keda     0     5     True    True     False      False    prometheus                     50s
NAME            READY   UP-TO-DATE   AVAILABLE   AGE
consumer-keda   2/2     2            2           50s
```

At 12 jobs the trigger is 12 over a threshold of 10, so the HPA asks for two
replicas, and the Deployment shows `2/2` once both are ready. The `0/0`
before it is the idle state at three jobs.

Now the exporter dies. Its target is gone, so the query has no series:

```sh
kubectl -n p06-04-app scale deploy/backlog --replicas=0
prom 'sum(lab_backlog{queue="jobs"})'
prom 'sum(lab_backlog{queue="jobs"}) or vector(0)'
kubectl -n p06-04-app get scaledobject consumer-keda
kubectl -n p06-04-app get deploy consumer-keda
```

<!-- gate: output -->
```
empty result
# ...
{} 0
# ...
NAME            SCALETARGETKIND      SCALETARGETNAME   MIN   MAX   READY   ACTIVE   FALLBACK   PAUSED   TRIGGERS     AUTHENTICATIONS   AGE
consumer-keda   apps/v1.Deployment   consumer-keda     0     5     True    False    False      False    prometheus                     106s
NAME            READY   UP-TO-DATE   AVAILABLE   AGE
consumer-keda   0/0     0            0           106s
```

With `or vector(0)`, the dead exporter reads as an empty queue. The
Deployment went to zero, and nothing errored. The state looks the same as a
healthy empty queue.

Now remove `or vector(0)`, and set `ignoreNullValues` to false so the empty
result becomes an error:

```sh
kubectl -n p06-04-app patch scaledobject consumer-keda --type merge -p '{"spec":{"triggers":[{"type":"prometheus","metadata":{"serverAddress":"http://prometheus.p06-04-monitoring.svc:9090","query":"sum(lab_backlog{queue=\"jobs\"})","threshold":"10","activationThreshold":"5","ignoreNullValues":"false"}}]}}'
kubectl -n p06-04-app get scaledobject consumer-keda
kubectl -n p06-04-app get deploy consumer-keda
kubectl -n p06-04-app get scaledobject consumer-keda -o jsonpath='{range .status.conditions[*]}{.type}{" "}{.status}{" "}{.reason}{"\n"}{end}'
```

<!-- gate: output -->
```
scaledobject.keda.sh/consumer-keda patched
# ...
NAME            SCALETARGETKIND      SCALETARGETNAME   MIN   MAX   READY   ACTIVE   FALLBACK   PAUSED   TRIGGERS     AUTHENTICATIONS   AGE
consumer-keda   apps/v1.Deployment   consumer-keda     0     5     True    True     True       False    prometheus                     2m4s
# ...
NAME            READY   UP-TO-DATE   AVAILABLE   AGE
consumer-keda   1/4     4            1           2m4s
# ...
Ready True ScaledObjectReady
Active True ScalerActive
Fallback True FallbackExists
Paused False 
HPAActive True ScalingDisabled
```

The same outage is now an error, and the fallback holds 4 replicas. The
`Fallback` condition is True, and the Deployment shows `1/4`: it wants 4
replicas, and one was ready when the output was taken. The
`HPAActive` condition reads True with the reason `ScalingDisabled`.

That pair looks contradictory, so here is what the source says. KEDA's
`HPAActive` condition mirrors the `ScalingActive` condition of the HPA it
manages, and it counts the HPA reason `ScalingDisabled` as healthy, with a
comment that KEDA manages scale to zero and the HPA disables itself at zero
replicas (`checkHPAHealth` in `pkg/scaling/executor/scale_scaledobjects.go`,
KEDA 2.21). The Deployment had been at zero just before the fallback set it
to 4, so the HPA most likely still held that view. The lab did not confirm
this, and no upstream text describes this exact sequence. Treat
`Fallback True` and the replica count as the facts here, and `HPAActive` as
KEDA's reading of the HPA.

Choose the form per query:

- Use `or vector(0)` only where an absent series really means zero. A
  counter that exists only after its first event is one case.
- Otherwise remove it and set `ignoreNullValues: false`, so an empty result
  is an error, and set `fallback`. Then an outage holds a known count
  instead of a guessed one. With the default `ignoreNullValues: true` an
  empty result still reads as zero, with or without `or vector(0)`.
- Pair either choice with an alert on `up` for the exporter's target, so a
  dead exporter pages someone instead of relying on the scaler to show it.

Remove the ScaledObject, stop the consumer and bring the exporter back for
the next step:

```sh
kubectl -n p06-04-app delete scaledobject consumer-keda
kubectl -n p06-04-app scale deploy/consumer-keda --replicas=0
kubectl -n p06-04-app scale deploy/backlog --replicas=1
```

### 7. HPA behaviour on 1.37: tolerance, windows, scale to zero

Kubernetes 1.37 changed two HPA behaviours. Scale to zero, controlled by the
`HPAScaleToZero` gate, is Beta and on by default. It was Alpha from 1.16 to
1.36 and off by default. Tolerance is a field per HPA,
`behavior.scaleUp.tolerance` and `behavior.scaleDown.tolerance`. The field
has existed since 1.33 behind the `HPAConfigurableTolerance` gate (Alpha,
then Beta, off by default). What 1.37 changed is that it is GA, with its
gate locked on.

Scale to zero needs `minReplicas: 0` and at least one Object or External
metric. A Resource metric cannot be read with no Pods, so the API server
rejects `minReplicas: 0` on a Resource-only HPA. The lab used the queue depth
as an Object metric on the `backlog` Service. The target is an AverageValue
of 10 jobs per Pod. AverageValue divides the metric by the replica count
before it is compared with the target. The 1.37 blog writes "one worker per 30
outstanding tasks" with `type: Value`, and the walkthrough writes it with
`type: AverageValue`. The lab uses AverageValue, so the count follows the
queue per Pod, as the walkthrough does.

Create the HPA and add jobs:

```sh
kubectl apply -f - <<'YAML'
apiVersion: autoscaling/v2
kind: HorizontalPodAutoscaler
metadata: { name: consumer, namespace: p06-04-app }
spec:
  scaleTargetRef: { apiVersion: apps/v1, kind: Deployment, name: consumer }
  minReplicas: 0                   # needs an Object or External metric, beta in 1.37
  maxReplicas: 5
  metrics:
    - type: Object
      object:
        describedObject: { apiVersion: v1, kind: Service, name: backlog }
        metric: { name: lab_backlog }
        target: { type: AverageValue, averageValue: "10" }
  behavior:
    scaleUp: { tolerance: 0.3 }                  # default 0.1, GA in 1.37
    scaleDown: { stabilizationWindowSeconds: 30 }  # lab only: the default is 300
YAML
backlog 20
kubectl -n p06-04-app get hpa consumer
```

<!-- gate: output -->
```
horizontalpodautoscaler.autoscaling/consumer created
# ...
NAME       REFERENCE             TARGETS       MINPODS   MAXPODS   REPLICAS   AGE
consumer   Deployment/consumer   20/10 (avg)   0         5         1          17s
```

The scale-up tolerance is 0.3 here, so the HPA acts only when the ratio is
more than 30 percent above target. Below target the scale-down tolerance
applies, 0.1 here. The scale-up default is 0.1. The next readings show the
difference.

Twenty-four jobs over two Pods is 12 per Pod, a ratio of 1.2 against a target
of 10. The desired count is `ceil(2 x 1.2) = 3`. The ratio is 0.2 from 1.0,
which is inside the 0.3 tolerance, so the HPA holds at 2. With the default
0.1 the same ratio is outside the band, and the HPA scales to 3. The script
read the HPA every 20 seconds for a minute, then removed the tolerance to
show that:

```sh
backlog 24
kubectl -n p06-04-app get hpa consumer
kubectl -n p06-04-app patch hpa consumer --type merge -p '{"spec":{"behavior":{"scaleUp":{"tolerance":null}}}}'
kubectl -n p06-04-app get hpa consumer
```

<!-- gate: output -->
```
t=+0s
consumer   Deployment/consumer   20/10 (avg)   0     5     1     17s
t=+20s
consumer   Deployment/consumer   12/10 (avg)   0     5     2     37s
t=+40s
consumer   Deployment/consumer   12/10 (avg)   0     5     2     57s
t=+60s
consumer   Deployment/consumer   12/10 (avg)   0     5     2     77s
```

<!-- gate: output -->
```
horizontalpodautoscaler.autoscaling/consumer patched
# ...
NAME       REFERENCE             TARGETS      MINPODS   MAXPODS   REPLICAS   AGE
consumer   Deployment/consumer   8/10 (avg)   0         5         3          91s
```

Empty the queue and watch the window. The lab set the scale-down window to
30 seconds. The default is 300. The script read the HPA every 15 seconds, the
default sync period, for 90 seconds:

```sh
backlog 0
kubectl -n p06-04-app get hpa consumer --no-headers
kubectl -n p06-04-app get hpa consumer -o jsonpath='{range .status.conditions[*]}{.type}{" "}{.status}{" "}{.reason}{"\n"}{end}'
```

<!-- gate: output -->
```
t=+30s
consumer   Deployment/consumer   0/10 (avg)   0     5     3     2m2s
t=+45s
consumer   Deployment/consumer   -9223372036854775808m/10 (avg)   0     5     0     2m17s
# ...
AbleToScale True ReadyForNewScale
ScalingActive True ValidMetricFound
ScalingLimited False DesiredWithinRange
ScaledToZero True ScaledToZero
```

The metric read 0 from the second sample, and the count stayed at 3 while
the window ran. It went to 0 at the +45 second sample. While at zero the HPA
set `ScaledToZero` to True. The TARGETS column printed
`-9223372036854775808m/10 (avg)` while the Deployment was at zero. That is
the smallest 64-bit integer, in milli units. The controller divides the
metric by the current replica count (`GetObjectPerPodMetricReplicas` in
`pkg/controller/podautoscaler/replica_calculator.go`, Kubernetes 1.37.0). At
zero replicas that is 0/0, and converting NaN to an int64 gives the minimum
value on amd64, where the lab ran. It is a display artefact of the
zero-replica case and may differ on other architectures. While an HPA is at
zero, read the replica count and the conditions, not the TARGETS column.

Jobs arrive, and the HPA scales from zero:

```sh
backlog 25
kubectl -n p06-04-app get hpa consumer
kubectl -n p06-04-app get hpa consumer -o jsonpath='{range .status.conditions[*]}{.type}{" "}{.status}{" "}{.reason}{"\n"}{end}'
```

<!-- gate: output -->
```
NAME       REFERENCE             TARGETS          MINPODS   MAXPODS   REPLICAS   AGE
consumer   Deployment/consumer   8334m/10 (avg)   0         5         3          4m31s
# ...
AbleToScale True ReadyForNewScale
ScalingActive True ValidMetricFound
ScalingLimited False DesiredWithinRange
ScaledToZero False NotScaledToZero
```

The HPA went from zero to 3 replicas, and `ScaledToZero` is False with the
reason `NotScaledToZero`. The 8334m value is 25 jobs over 3 Pods, about
8.33 per Pod, shown in milli units.

Two rules decide when the HPA acts on a zero, and the recording shows only
the happy path of both. They come from the 1.37 blog and the HPA page,
section "Scaling to and from zero" (both in Further reading):

- **A workload you set to zero by hand stays paused.** The HPA wakes only a
  workload it scaled down itself, and `ScaledToZero` True is the mark of
  that. `kubectl scale --replicas=0` is not an HPA scale to zero, and the
  HPA will not bring that workload back when the queue fills. Start the
  Deployment with at least one replica.
- **A controller manager with the gate off reads zero as a manual pause.**
  During a version-skewed upgrade, wait until both the API server and the
  controller manager support the feature before you create an HPA with
  `minReplicas: 0`. Before you turn the gate off or downgrade, change each
  such HPA to `minReplicas: 1` or more, and scale any workload that sits at
  zero up to at least one replica. Otherwise it can stay at zero with
  nothing to wake it.

The metric has one more way to fail. With the replicas back at 3, the script
scaled Prometheus to zero. The adapter then had no answer for the HPA:

```sh
kubectl -n p06-04-monitoring scale deploy/prometheus --replicas=0
kubectl -n p06-04-app describe hpa consumer | sed -n '/^Conditions:/,/^Events:/p'
```

<!-- gate: output -->
```
deployment.apps/prometheus scaled
# ...
Conditions:
  Type            Status  Reason                 Message
  ----            ------  ------                 -------
  AbleToScale     True    SucceededGetScale      the HPA controller was able to get the target's current scale
  ScalingActive   False   FailedGetObjectMetric  the HPA was unable to compute the replica count: unable to get metric lab_backlog on Service p06-04-app/backlog: unable to fetch metrics from custom metrics API: Internal error occurred: unable to fetch metrics
```

`ScalingActive` went False with `FailedGetObjectMetric`, and the HPA made no
scaling decision until Prometheus came back. The script scaled Prometheus
back to one replica, and the HPA read 8334m again. An HPA at zero cannot
scale from zero while its metric is unavailable (1.37 blog, cited in Further
reading). A Service does not buffer requests while no Pods are ready, so
scale to zero suits durable queues, not request traffic.

```sh
kubectl -n p06-04-monitoring scale deploy/prometheus --replicas=1
kubectl -n p06-04-app delete hpa consumer
```

### 8. In-place Pod resize

In-place resize has been GA since Kubernetes 1.35, and no feature gate needs
to be set. A resize is requested through the Pod's `resize` subresource,
which needs kubectl 1.32 or later. The Pods in this step are the lab's own
and carry the baseline.

Each container sets a `resizePolicy` per resource. `NotRequired`, the
default, applies the new size to the running container. `RestartContainer`
restarts that container to apply it. With the Pod's `restartPolicy: Never`,
every policy must be `NotRequired`.

The Pod in this step is Guaranteed, so each patch sets request equal to
limit. A resize that would change the QoS class is refused.

```sh
kubectl apply -f - <<'YAML'
apiVersion: v1
kind: Pod
metadata: { name: resize-demo, namespace: p06-04-app }
spec:
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 65534
    runAsGroup: 65534
    seccompProfile: { type: RuntimeDefault }
  containers:
    - name: app
      image: busybox@sha256:a7dbc319b1438115a207e11930dc4bb3e643dcb3ec0bdd694bb36cd8fad289ec   # 1.37.0
      command: ["sleep", "100000"]
      resizePolicy:
        - { resourceName: cpu, restartPolicy: NotRequired }
        - { resourceName: memory, restartPolicy: RestartContainer }
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities: { drop: ["ALL"] }
      resources:
        requests: { cpu: 100m, memory: 32Mi }
        limits: { cpu: 100m, memory: 32Mi }
      volumeMounts: [{ name: tmp, mountPath: /tmp }]
  volumes: [{ name: tmp, emptyDir: {} }]
YAML
kubectl -n p06-04-app get pod resize-demo -o jsonpath='{.status.qosClass} restarts={.status.containerStatuses[0].restartCount}{"\n"}'
kubectl -n p06-04-app exec resize-demo -- sh -c 'echo "cpu.max: $(cat /sys/fs/cgroup/cpu.max)"; echo "memory.max: $(cat /sys/fs/cgroup/memory.max)"'
```

<!-- gate: output -->
```
pod/resize-demo created
# ...
Guaranteed restarts=0
cpu.max: 10000 100000
memory.max: 33554432
```

The cgroup files are the proof. The Pod's spec says 100m, and the kernel
enforces that as `cpu.max` 10000 of a 100000 period. Read the cgroup, not
only the API, to see what a resize did.

Raise the CPU. The policy is `NotRequired`, so the container keeps running:

```sh
kubectl -n p06-04-app patch pod resize-demo --subresource resize --patch '{"spec":{"containers":[{"name":"app","resources":{"requests":{"cpu":"200m"},"limits":{"cpu":"200m"}}}]}}'
kubectl -n p06-04-app get pod resize-demo -o jsonpath='restarts={.status.containerStatuses[0].restartCount} spec={.spec.containers[0].resources.limits.cpu} status={.status.containerStatuses[0].resources.limits.cpu}{"\n"}'
kubectl -n p06-04-app exec resize-demo -- sh -c 'echo "cpu.max: $(cat /sys/fs/cgroup/cpu.max)"'
```

<!-- gate: output -->
```
pod/resize-demo patched
# ...
restarts=0 spec=200m status=200m
cpu.max: 20000 100000
```

Raise the memory. Its policy is `RestartContainer`, so the container restarts
to apply it:

```sh
kubectl -n p06-04-app patch pod resize-demo --subresource resize --patch '{"spec":{"containers":[{"name":"app","resources":{"requests":{"memory":"48Mi"},"limits":{"memory":"48Mi"}}}]}}'
kubectl -n p06-04-app get pod resize-demo -o jsonpath='restarts={.status.containerStatuses[0].restartCount}{"\n"}'
kubectl -n p06-04-app exec resize-demo -- sh -c 'echo "memory.max: $(cat /sys/fs/cgroup/memory.max)"'
```

<!-- gate: output -->
```
pod/resize-demo patched
# ...
restarts=1
# ...
memory.max: 50331648
```

The CPU change left the restart count at 0. The memory change restarted the
container once, and `memory.max` went from 33554432 to 50331648, which is
48Mi.

A request the node cannot hold is refused by the API server. Here the request
was 64 CPUs on a 4 CPU node:

```sh
kubectl -n p06-04-app patch pod resize-demo --subresource resize --patch '{"spec":{"containers":[{"name":"app","resources":{"requests":{"cpu":"64"},"limits":{"cpu":"64"}}}]}}'
kubectl -n p06-04-app get pod resize-demo -o jsonpath='{.spec.containers[0].resources.limits.cpu}{" "}{.status.containerStatuses[0].resources.limits.cpu}{"\n"}'
```

<!-- gate: output -->
```
Error from server (Forbidden): pods "resize-demo" is forbidden: node didn't have enough allocatable resources: cpu, requested: 64000, allocatable: 4000
# ...
200m 200m
```

The API server refused the request on allocatable capacity, so it was not
accepted, and the Pod kept 200m. This is the `PodResizeValidator` admission
plugin (`plugin/pkg/admission/podresize` in Kubernetes 1.37.0). It compares
the new requests with the node's allocatable before the kubelet sees them.
On Kubernetes 1.37.0 the reason `Infeasible` is therefore not reached by
asking for more than the node has. `Deferred` is. A request that fits the
node but not beside the other Pods is accepted and waits. The lab computed
one such size from the node's allocatable CPU and the other Pods' requests,
asking for 100m more than was free:

```sh
alloc=$(kubectl get nodes -o jsonpath='{.items[0].status.allocatable.cpu}')
others=$(kubectl get pods -A -o json | jq '
  def m: if endswith("m") then (.[:-1] | tonumber) else (tonumber * 1000) end;
  [.items[] | select(.metadata.name != "resize-demo" and .spec.nodeName != null and (.status.phase == "Running" or .status.phase == "Pending"))
   | .spec.containers[] | (.resources.requests.cpu // "0") | m] | add')
case "$alloc" in *m) alloc_m=${alloc%m} ;; *) alloc_m=$((alloc * 1000)) ;; esac
want=$((alloc_m - others + 100))
echo "allocatable ${alloc_m}m, requested by the other Pods ${others}m, asking for ${want}m"
kubectl -n p06-04-app patch pod resize-demo --subresource resize --patch "{\"spec\":{\"containers\":[{\"name\":\"app\",\"resources\":{\"requests\":{\"cpu\":\"${want}m\"},\"limits\":{\"cpu\":\"${want}m\"}}}]}}"
kubectl -n p06-04-app get pod resize-demo -o jsonpath='{range .status.conditions[?(@.type=="PodResizePending")]}{.type}{" "}{.status}{" "}{.reason}{" "}{.message}{"\n"}{end}'
```

<!-- gate: output -->
```
allocatable 4000m, requested by the other Pods 1640m, asking for 2460m
pod/resize-demo patched
# ...
PodResizePending True Deferred Node didn't have enough resource: cpu, requested: 2460, used: 1640, capacity: 4000
```

`Deferred` means the kubelet will retry when room appears. The lab then set
the CPU back to 200m.

The other condition to know is `PodResizeInProgress`. It means the kubelet
accepted the resize and is applying it, which is usually brief. An error
while applying it appears in the condition's `message`, with the reason
`Error`. The lab never held a resize in that state, so no recording shows
it ("Pod resize status" in the
[resize task page](https://kubernetes.io/docs/tasks/configure-pod-container/resize-container-resources/)).
If a patch seems not to take effect, read the conditions before anything
else:

```sh
kubectl -n p06-04-app get pod resize-demo -o jsonpath='{.status.conditions}'
```

A `PodResizePending` entry says why the resize waits, and a
`PodResizeInProgress` entry that does not clear says it is stuck.

Pod-level resources are the Pod's whole budget, set in `spec.resources`.
On 1.37, which this lab runs, PodLevelResources is Beta (since 1.34) and so
is in-place Pod-level resize (since 1.36). Both are Stable in 1.38
([1.38 release post](https://kubernetes.io/blog/2026/12/16/kubernetes-v1-38-release/),
2026-12-16). One 1.38 change can surprise you. On Linux nodes with cgroup v2
and `swapBehavior: LimitedSwap`, a Pod whose Pod-level memory request equals
its Pod-level memory limit gets no swap, for any of its containers. This Pod
has no container-level resources, only the Pod-level block:

```sh
kubectl apply -f - <<'YAML'
apiVersion: v1
kind: Pod
metadata: { name: resize-pod-level, namespace: p06-04-app }
spec:
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 65534
    runAsGroup: 65534
    seccompProfile: { type: RuntimeDefault }
  resources:                               # the whole Pod's budget
    requests: { cpu: 200m, memory: 64Mi }
    limits: { cpu: 400m, memory: 64Mi }
  containers:
    - name: app
      image: busybox@sha256:a7dbc319b1438115a207e11930dc4bb3e643dcb3ec0bdd694bb36cd8fad289ec   # 1.37.0
      command: ["sleep", "100000"]
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities: { drop: ["ALL"] }
      volumeMounts: [{ name: tmp, mountPath: /tmp }]
  volumes: [{ name: tmp, emptyDir: {} }]
YAML
kubectl -n p06-04-app patch pod resize-pod-level --subresource resize --patch '{"spec":{"resources":{"requests":{"cpu":"300m"},"limits":{"cpu":"600m"}}}}'
kubectl -n p06-04-app get pod resize-pod-level -o jsonpath='spec={.spec.resources}{"\n"}status={.status.resources}{"\n"}restarts={.status.containerStatuses[0].restartCount}{"\n"}'
```

<!-- gate: output -->
```
pod/resize-pod-level created
# ...
pod/resize-pod-level patched
# ...
spec={"limits":{"cpu":"600m","memory":"64Mi"},"requests":{"cpu":"300m","memory":"64Mi"}}
status={"limits":{"cpu":"600m","memory":"64Mi"},"requests":{"cpu":"300m","memory":"64Mi"}}
restarts=0
```

The Pod-level resize changed the budget with no restart. Each container's
`resizePolicy` still decides that container's restarts.

### 9. VPA applying a recommendation in place

The classic VPA modes evict a Pod and recreate it to change its requests.
`InPlaceOrRecreate` tries an in-place resize first and falls back to
recreate. It was alpha in VPA 1.4.0, beta in 1.5.0 and GA in 1.6.0. Its
feature gate was removed in 1.7.0. It needs Kubernetes 1.33 or later with
in-place resize (step 8).

The mode falls back to recreate when the resize is infeasible, when it is
deferred for more than five minutes, when it has been in progress for more
than an hour, when it would change the QoS class, or when it needs a memory
limit decrease under `PreferNoRestart`. The updater tries an update when
requests are outside the recommended bounds, after a quick OOM, or for a
Pod older than 12 hours whose recommendation differs by more than 10 percent
(VPA `features.md`).

The updater needs the admission controller. Its loop reads the Lease
`vpa-admission-controller`, and it skips the whole loop while that Lease is
missing. The lab installed the recommender and updater first, with
`admissionController.enabled: false` and both images pinned by digest in
`vpa-values.yaml` (the same digests as the second values file below), to
show that:

```sh
helm repo add fairwinds-stable https://charts.fairwinds.com/stable
helm install vpa fairwinds-stable/vpa --version 5.2.1 --namespace p06-04-vpa -f vpa-values.yaml --wait --timeout 4m 2>&1 | grep -E '^(NAME|STATUS|Error)'
kubectl -n p06-04-vpa get pods
```

<!-- gate: output -->
```
NAME                               READY   STATUS    RESTARTS   AGE
vpa-recommender-75bbdff875-qk5zw   1/1     Running   0          3s
vpa-updater-5957c84699-rzxrv       1/1     Running   0          3s
```

Next, a VerticalPodAutoscaler in `InPlaceOrRecreate` mode. Its target,
`vpa-demo`, is a stand-in Deployment of two busybox Pods that spin in a loop,
with a 5m CPU request and a 100m limit. `RequestsOnly` leaves the limit alone,
and VPA keeps the request at or below it:

```sh
kubectl apply -f - <<'YAML'
apiVersion: autoscaling.k8s.io/v1
kind: VerticalPodAutoscaler
metadata: { name: vpa-demo, namespace: p06-04-app }
spec:
  targetRef: { apiVersion: apps/v1, kind: Deployment, name: vpa-demo }
  updatePolicy: { updateMode: InPlaceOrRecreate }
  resourcePolicy:
    containerPolicies:
      - containerName: app
        controlledResources: [cpu]
        controlledValues: RequestsOnly      # the limit stays at 100m
YAML
kubectl -n p06-04-app get pods -l app=vpa-demo -o custom-columns=NAME:.metadata.name,RESTARTS:.status.containerStatuses[0].restartCount,CPU_REQUEST:.spec.containers[0].resources.requests.cpu,CPU_LIMIT:.spec.containers[0].resources.limits.cpu
kubectl -n p06-04-app get vpa vpa-demo -o jsonpath='{range .status.recommendation.containerRecommendations[*]}{.containerName}{" lowerBound="}{.lowerBound}{" target="}{.target}{" uncappedTarget="}{.uncappedTarget}{"\n"}{end}'
kubectl -n p06-04-vpa logs deploy/vpa-updater | grep -v reflector | tail -2
```

<!-- gate: output -->
```
verticalpodautoscaler.autoscaling.k8s.io/vpa-demo created
# ...
NAME                        RESTARTS   CPU_REQUEST   CPU_LIMIT
vpa-demo-6b4d8cb549-j8r4d   0          5m            100m
vpa-demo-6b4d8cb549-phb4g   0          5m            100m
# ...
app lowerBound={"cpu":"15m"} target={"cpu":"126m"} uncappedTarget={"cpu":"126m"}
# ...
E1212 05:46:55.743290       1 updater.go:164] "Error getting Admission Controller status. Skipping update loop" err="leases.coordination.k8s.io \"vpa-admission-controller\" not found"
```

The recommendation is a 126m target. The updater logs the missing Lease and
skips its loop, so both Pods stay at 5m. This error is the point of this half
of the step. The install in [06.06](06-capacity-and-cost.md) keeps the
updater off, so it never meets it. That chapter pins the Fairwinds chart at
5.1.0, and this step pins 5.2.1, the newest chart when the lab ran. Both
carry VPA 1.7.1.

Now the admission controller joins. The values file enables it with the
digests the lab used. The recommender and updater images are pinned too:

```sh
cat > vpa-values2.yaml <<'YAML'
admissionController:
  enabled: true
  image:
    # registry.k8s.io/autoscaling/vpa-admission-controller:1.7.1
    tag: "1.7.1@sha256:be29624f7f12a0b6f7fe18e2e042195eb6e39ae37d4490000f2643a480873572"
  certGen:
    image:
      # registry.k8s.io/ingress-nginx/kube-webhook-certgen:v20230312-helm-chart-4.5.2-28-g66a760794
      tag: "v20230312-helm-chart-4.5.2-28-g66a760794@sha256:01d181618f270f2a96c04006f33b2699ad3ccb02da48d0f89b22abce084b292f"
  resources:
    requests: { cpu: 20m, memory: 100Mi }
    limits: { memory: 300Mi }
recommender:
  image:
    tag: "1.7.1@sha256:89cea705535f9d8df6e62d5084916ec447e85d64369cfff2f7c6ac9d1cc5cd1e"
  resources:
    requests: { cpu: 20m, memory: 100Mi }
    limits: { memory: 300Mi }
updater:
  image:
    tag: "1.7.1@sha256:feb42a5269708d065d5a43c5379d0e4700c3eca333231723d6a7c24f222ab446"
  resources:
    requests: { cpu: 20m, memory: 100Mi }
    limits: { memory: 300Mi }
YAML
helm upgrade vpa fairwinds-stable/vpa --version 5.2.1 --namespace p06-04-vpa -f vpa-values2.yaml --wait --timeout 4m 2>&1 | grep -E '^(NAME|STATUS|Error)'
kubectl -n p06-04-app get pods -l app=vpa-demo -o custom-columns=NAME:.metadata.name,RESTARTS:.status.containerStatuses[0].restartCount,CPU_REQUEST:.spec.containers[0].resources.requests.cpu,CPU_LIMIT:.spec.containers[0].resources.limits.cpu,APPLIED:.status.containerStatuses[0].resources.requests.cpu
kubectl -n p06-04-app get pods -l app=vpa-demo
kubectl -n p06-04-app get events --field-selector reason=InPlaceResizedByVPA -o custom-columns=REASON:.reason,OBJECT:.involvedObject.name,MESSAGE:.message
```

<!-- gate: output -->
```
NAME                        RESTARTS   CPU_REQUEST   CPU_LIMIT   APPLIED
vpa-demo-6b4d8cb549-j8r4d   0          100m          100m        100m
vpa-demo-6b4d8cb549-phb4g   0          100m          100m        100m
# ...
NAME                        READY   STATUS    RESTARTS   AGE
vpa-demo-6b4d8cb549-j8r4d   1/1     Running   0          3m
vpa-demo-6b4d8cb549-phb4g   1/1     Running   0          3m
# ...
REASON                OBJECT                      MESSAGE
InPlaceResizedByVPA   vpa-demo-6b4d8cb549-j8r4d   Pod was resized in place by VPA Updater.
InPlaceResizedByVPA   vpa-demo-6b4d8cb549-phb4g   Pod was resized in place by VPA Updater.
```

Both Pods went from 5m to 100m. Neither restarted, and both kept their age of
4m. The events name each Pod. The request is 100m, not the 126m target,
because `RequestsOnly` caps the request at the 100m limit. That is the
capping rule working as set. Use the recommender alone, in `Off` mode, for
sizing without changes to Pods. [06.06](06-capacity-and-cost.md) covers that
use, so it is not repeated here.

The lab's footprint on one kind node, with the whole stack from this step
running:

```sh
docker stats --no-stream --format '{{.Name}} {{.MemUsage}} cpu {{.CPUPerc}}' p06-04-metrics-control-plane
kubectl top pods -A --sort-by=memory | head -12
cat /proc/pressure/memory 2>/dev/null || echo 'no /proc/pressure/memory on this host'
```

<!-- gate: output -->
```
p06-04-metrics-control-plane 1.101GiB / 15.61GiB cpu 36.43%
# ...
kube-system             kube-apiserver-p06-04-metrics-control-plane            28m          329Mi
kube-system             kube-controller-manager-p06-04-metrics-control-plane   9m           65Mi
kube-system             etcd-p06-04-metrics-control-plane                      17m          55Mi
p06-04-monitoring       prometheus-6bd9f74f7f-pvflt                            3m           38Mi
p06-04-keda             keda-operator-metrics-apiserver-766874f759-d4qgf       3m           29Mi
# ...
some avg10=0.00 avg60=0.00 avg300=0.00 total=208
full avg10=0.00 avg60=0.00 avg300=0.00 total=92
# ...
check: the custom metrics API is served: ok
check: resize-demo restarted once, for the memory change only: ok
check: the VPA resized both Pods and neither restarted: ok
checks failed: 0
```

The node container used 1.101 GiB of 15.61 GiB on a runner with about 16 GiB.
Every Pod the lab installed in the `p06-04-*` namespaces used under 40 MiB,
and the largest consumer was the API server at 329 MiB. The runner's memory
pressure averaged zero over five minutes. The last lines are the script's
own checks, and the run took 16 minutes.

**Cited, not run.** The lab did not reach these. Each has the source that
states it:

- `PodResizePending` with reason `Infeasible`. The API server refused the
  oversize request first (the `Forbidden` in step 8), so the lab never
  reached this reason. See "Pod resize status" in the
  [resize task page](https://kubernetes.io/docs/tasks/configure-pod-container/resize-container-resources/).
- `PodResizeInProgress`, and the `Error` reason in its `message` when
  applying a resize fails. The lab never held a resize in that state (the
  same "Pod resize status" section). The page says a memory limit shrink
  stays "In Progress" while it is skipped (next item), which is the case to
  check this condition for.
- A memory limit shrink that stays `In Progress` and is skipped while usage
  is above the new limit, and Pods under the static CPU or Memory manager
  policies, which cannot be resized in place (the same page, Limitations).
- Scheduler preemption for deferred resizes, Alpha in 1.37 (gate
  `InPlacePodVerticalScalingSchedulerPreemption`):
  [1.37 blog](https://kubernetes.io/blog/2026/09/10/kubernetes-v1-37-scheduler-preemption-for-in-place-pod-resize-alpha/).
- VPA's eviction-free `InPlace` mode, Alpha in VPA 1.7.0:
  [features.md](https://github.com/kubernetes/autoscaler/blob/master/vertical-pod-autoscaler/docs/features.md).
- `controlledValues: RequestsAndLimits` scaling the limit in proportion to the
  request. A diagnostic run suggested it, but nothing was recorded, so this
  chapter does not claim it. The VPA docs say VPA maintains the limit to
  request ratio (the same `features.md`, Limits control).
- Native scale to zero on an External metric served by the adapter. KEDA owns
  `external.metrics.k8s.io` in this cluster, so step 7 used an Object metric.
  The adapter rule for an External metric is in the
  [1.37 scale-to-zero blog](https://kubernetes.io/blog/2026/09/02/kubernetes-v1-37-hpa-scale-to-zero-beta/).
- `behavior.scaleDown.tolerance`. Only `scaleUp.tolerance` ran. The
  [HPA page](https://kubernetes.io/docs/concepts/workloads/autoscaling/horizontal-pod-autoscale/#tolerance)
  gives both fields.
- KEDA's `ScaledJob` and real inference-engine metrics, such as waiting
  requests and KV cache use. [12.14][c12-14] applies this
  chapter's metric pipeline to inference. The
  [ScaledJob spec](https://keda.sh/docs/2.21/reference/scaledjob-spec/) is
  the reference.
- The composed 09.01 run was not repeated with an adapter installed. Its HPA
  still shows the unserved Pods metric, as 09.01 now says.

## How it works under the hood

- **The HPA loop.** The `horizontal-pod-autoscaler` controller (in
  kube-controller-manager) reconciles each HPA every
  `--horizontal-pod-autoscaler-sync-period` (~15s): it reads each metric
  (Resource/ContainerResource from `metrics.k8s.io`; Pods/Object from
  `custom.metrics.k8s.io`; External from `external.metrics.k8s.io`), computes
  `ceil(currentReplicas × curMetric/targetMetric)` **per metric**, takes the
  **max**, applies **tolerance** (skip if within ±10% of target) and
  **behavior** (stabilization window = the max desired over the trailing
  window for scale-down; scale policies bound the step), then patches
  `scale.spec.replicas`. The Deployment's ReplicaSet does the rest. It needs
  a metrics API server registered or the metric reads as `<UNKNOWN>`. Each
  HPA can set its own tolerance, `behavior.scaleUp.tolerance` and
  `scaleDown.tolerance`, a field since 1.33 behind a gate and GA, always on,
  since 1.37
  ([step 7](#7-hpa-behaviour-on-137-tolerance-windows-scale-to-zero)).
- **Metric types.** `Resource` = utilization vs the container **request** (so
  request size changes the effective target, interacts with VPA);
  `ContainerResource` (GA 1.30) targets a *named container's* resource
  (avoids a sidecar skewing the Pod average); `Pods` = a per-pod average of a
  custom metric; `Object` = a single metric off one object; `External` = a
  metric with no Kubernetes object (queue length): the type KEDA feeds.
- **VPA internals.** Three components: the **recommender** consumes history
  (from metrics-server/Prometheus) and computes target/lowerBound/upperBound
  requests; the **updater** evicts Pods whose requests are out of bounds; the
  **admission** webhook rewrites requests on (re)creation. Modes: `Off`
  (recommend only: *the sizing tool*, [ch.06](06-capacity-and-cost.md)),
  `Initial` (set on create only), `Auto`/`Recreate` (evict and recreate the
  Pod to resize; in-place Pod resize is a separate feature, and these
  classic modes do not use it), and `InPlaceOrRecreate`, GA in VPA 1.6.0,
  which tries an in-place resize and falls back to recreate
  ([step 9](#9-vpa-applying-a-recommendation-in-place)).
- **Why HPA + VPA on the same metric conflict.** HPA scales replicas on, say,
  CPU utilization; VPA in `Auto` rewrites the CPU **request**. But
  utilization *is* usage ÷ request: VPA changing the request moves the very
  denominator the HPA divides by, so they chase each other (oscillation).
  Supported combinations: HPA on CPU/mem **with** VPA in `Off` (recommend);
  or HPA on a *custom/external* metric (e.g. req/s, queue depth) **with** VPA
  on CPU/mem (different signals). The Multidimensional Pod Autoscaler (GKE)
  and in-place resize aim to make this safer; the conflict rule still holds
  by default, hence the explicit warning in `82-`'s header. With
  `InPlaceOrRecreate` the request still moves, and the HPA still divides by
  it, so the rule stands for that mode too.
- **KEDA = activation + a managed HPA.** The KEDA operator watches
  `ScaledObject`s. For each it (a) creates an HPA with an **External** metric
  served by KEDA's own metrics adapter (the live trigger value, e.g. queue
  length), so 1→N scaling is *ordinary HPA math*; and (b) handles
  **activation**: while the trigger is inactive (`≤ activationValue` for
  `cooldownPeriod`) KEDA scales the Deployment to `minReplicaCount` (which can
  be **0**) and removes the HPA's lower bound; the first event reactivates it.
  A stock HPA could not reach or leave 0 for a long time. The
  `HPAScaleToZero` gate now lets a native HPA on an Object or External metric
  set `minReplicas: 0`. It is Beta and on by default since 1.37, and Alpha from
  1.16. Resource metrics do not qualify, because they cannot be read with no
  Pods, and the HPA records `ScaledToZero` while it holds the workload at
  zero ([step 7](#7-hpa-behaviour-on-137-tolerance-windows-scale-to-zero)).
  Something must still serve the metric. KEDA ships that adapter for the
  External group and owns the 0↔1 activation, which is its added value, and
  why a queue consumer (idle most of the night) is its canonical use case.
- **Node autoscaling closes the loop.** HPA/KEDA create Pods; if no node has
  room they stay `Pending`. **Cluster Autoscaler** watches for
  unschedulable Pods and grows a node group (and scale down nodes whose Pods
  can be safely moved, respecting PDBs: [ch.05](05-reliability-and-disruptions.md)).
  **Karpenter** instead provisions a *right-sized* node per the pending Pods'
  exact requests/constraints from a broad instance-type set (faster, less
  waste, no pre-defined groups). Both react to the **scheduler's** verdict
  ([Part 04 ch.01](../04-scheduling/01-scheduler-and-nodes.md)); they are the
  node tier under the Pod tier.

## Production notes

> **In production:** HPA for stateless request services, **KEDA for
> event/queue consumers**. Sizing a queue worker by CPU is a lagging,
> wrong proxy: scale it by the **backlog** (queue length / lag). The
> Bookstore does exactly this: catalog→HPA(CPU), payments-worker→KEDA
> (RabbitMQ depth) with scale-to-zero so an idle consumer costs nothing
> ([ch.06](06-capacity-and-cost.md)).

> **In production:** **never run HPA and VPA on the same resource metric.**
> Use VPA in **recommendation** mode to *set* good requests
> ([ch.06](06-capacity-and-cost.md)) and HPA to *scale out* on
> CPU/custom/external: different jobs, different signals. Letting both
> rewrite/divide CPU produces replica + request oscillation.

> **In production:** tune **`behavior`** deliberately. The most common HPA
> failure is scaling **in** too aggressively (a brief dip drops replicas,
> the next spike has none, latency craters). Scale up fast, scale **down
> slow** (a long `scaleDown.stabilizationWindowSeconds`, as in `82-`).
> Always set `minReplicas ≥ 2` for anything user-facing: HA, not just load.

> **In production:** pick the node autoscaler for the platform. **EKS**:
> Cluster Autoscaler on managed node groups, or **Karpenter** (AWS-native,
> JIT right-sized nodes, spot-friendly: [ch.06](06-capacity-and-cost.md)).
> **GKE**: cluster autoscaler / node auto-provisioning (and the MPA for the
> HPA+VPA case). **AKS**: cluster autoscaler. Pod autoscaling (HPA/KEDA/VPA)
> is portable; the **node** layer is provider-specific. Size `maxReplicas`
> against the namespace **ResourceQuota** (Part 01 ch.03 / [ch.06](06-capacity-and-cost.md))
> so scaling can't exhaust the cluster or the bill.

> **In production:** a hard spread rule decides how many replicas the
> scheduler can place, whatever `maxReplicas` says. Catalog's `DoNotSchedule`
> rule left its third replica `Pending` on a three-node cluster whose
> control-plane node was tainted (step 0). Set `nodeTaintsPolicy: Honor` when
> tainted nodes should not count as domains. A Pod left `Pending` is also what
> a node autoscaler answers by adding a node, so check that the replicas you
> allow are replicas you can place and pay for.

> **In production:** know which component owns which metrics API group, and
> monitor it like any other dependency. `metrics.k8s.io` is metrics-server.
> `custom.metrics.k8s.io` is the adapter
> ([step 5](#5-serve-a-prometheus-query-to-the-hpa)).
> `external.metrics.k8s.io` is KEDA's metrics server
> ([step 6](#6-kedas-prometheus-scaler)). Each group has one APIService, so
> one component serves it. Each is cluster-wide API surface: pin its chart and
> image by digest, watch its APIService for `Available`, and limit ingress to
> it with a NetworkPolicy. If the group is down, an HPA cannot read that
> metric. It still scales up on the metrics it can read, but it skips a
> scale-down those metrics suggest, so the count can stay high.

> **In production:** in-place resize avoids recreating the Pod, but it does not
> reload what a process read at start. A memory change under
> `RestartContainer` restarts the container, which reloads such things as
> model weights ([12.14][c12-14]). Plan for that restart
> before you set the policy ([step 8](#8-in-place-pod-resize)).

## Quick Reference

```sh
kubectl get hpa -n <NS> -w                         # TARGETS = cur/target per metric
kubectl describe hpa <H> -n <NS>                   # events: why it (didn't) scale
kubectl get scaledobject -n <NS>                   # KEDA objects
kubectl get hpa -n <NS> | grep keda-hpa-           # the HPA KEDA created
kubectl top pods -n <NS>                            # the metric source (metrics-server)
kubectl get apiservice v1beta1.custom.metrics.k8s.io   # Available True when the adapter serves
kubectl get --raw /apis/custom.metrics.k8s.io/v1beta1 | jq -r '.resources[].name'   # series served
kubectl describe hpa <H> -n <NS> | sed -n '/^Conditions:/,/^Events:/p'   # ScalingActive, ScaledToZero
kubectl patch pod <P> -n <NS> --subresource resize --patch '<JSON>'   # in-place resize, kubectl 1.32+
kubectl get scaledobject <S> -n <NS> -o jsonpath='{range .status.conditions[*]}{.type}{" "}{.status}{" "}{.reason}{"\n"}{end}'
kubectl get csr                                     # kubelet-serving: check, then approve
kubectl get deploy <D> -n <NS> -o jsonpath='{.spec.replicas}'   # current count
```

Checklist:

- [ ] HPA `desired = ceil(cur × curMetric/target)`; multi-metric → **max**
- [ ] `minReplicas ≥ 2` for user-facing; `behavior` scales down **slowly**
- [ ] HPA and VPA never on the **same** resource metric
- [ ] Queue/event consumers scaled by **backlog** via KEDA (scale-to-zero)
- [ ] `maxReplicas` bounded by the namespace ResourceQuota
- [ ] metrics-server (Resource) / adapter / KEDA metrics API installed & monitored
- [ ] metrics-server verifies the kubelets: serving certificates approved
  after a check, never `--kubelet-insecure-tls`
- [ ] A node autoscaler (Cluster Autoscaler / Karpenter) for the Pod growth
- [ ] No workload ServiceAccount can write HPAs or ScaledObjects
- [ ] Prometheus adapter pinned by chart and digest, its APIService watched
  for `Available`, no `<unknown>` in TARGETS for any Pods metric, and
  `ScalingActive` True
- [ ] Scale to zero only from an HPA's own scale-down, never `kubectl
  scale --replicas=0`; before a downgrade or gate-off, `minReplicas` is 1
  or more and no workload sits at zero
- [ ] `or vector(0)` only where an absent series really means zero; an alert
  on `up` for each exporter that feeds a scaler
- [ ] KEDA `fallback` set for each ScaledObject; `ignoreNullValues: false`
  where an error should hold the count instead of reading as zero
- [ ] Resize policy chosen per resource: CPU `NotRequired`; memory
  `RestartContainer` only where the workload can take a restart
- [ ] VPA admission controller present (its Lease exists) before any
  `InPlaceOrRecreate` object is applied

## Test your understanding

> Try each before opening the answer drawer. The act of trying is the exercise; the answer is the check.

1. **Catalog is running 4 replicas, CPU utilization averages 80% across them. The HPA target is 70%. Without doing any math, will it scale up or down, and to what? Now do the math.**
    <details><summary>Show answer</summary>

    Scale **up**. `desired = ceil(4 × 80/70) = ceil(4.57) = 5`. The 10% tolerance check: is `|80/70 - 1| = 0.143` > 0.10? Yes; scaling proceeds. Memorising `ceil(currentReplicas × currentMetric / targetMetric)` lets you predict every HPA decision; HPA describe events that don't match this formula mean a different metric (multi-metric → max wins) or stabilization is suppressing the change.

    </details>

2. **An engineer adds VPA in `Auto` mode and HPA on CPU to the same Deployment. A week later replica counts oscillate wildly and pods are constantly evicted. What's happening?**
    <details><summary>Show answer</summary>

    The HPA-VPA conflict on the **same** resource metric (CPU): VPA right-sizes the requests, which moves the HPA's *target* utilization, which changes the HPA's desired replicas, which changes per-replica load, which changes VPA's recommendation. They fight. Solution: either run VPA in **`Off` (recommender)** mode and let humans approve resizes, *or* HPA on a *different* metric (RPS, queue depth) so VPA owns CPU sizing and HPA owns scale-out. See §Mental model / VPA-conflict.

    </details>

3. **Payments-worker reads from a RabbitMQ queue. At 3am the queue is empty. Why is HPA on CPU the wrong scaler, and what does KEDA do differently?**
    <details><summary>Show answer</summary>

    An idle consumer at 3am uses ~0 CPU regardless of queue depth: HPA on CPU sees "low utilization" and could scale all the way down to `minReplicas: 1`, but cannot scale **to zero**, because CPU is only measured on running Pods. (The `HPAScaleToZero` feature gate is Beta and on by default since 1.37, so an HPA on an Object or External metric may set `minReplicas: 0`, and step 7 runs the Object form. The metric must be readable with no Pods, so you would still need an adapter or KEDA's metrics server to feed it the queue depth: an adapter serves the custom metrics API for Object metrics, and KEDA's metrics server serves the External group.) KEDA exposes the queue depth as an external metric *and* manages the HPA, including the scale-from-zero / scale-to-zero transitions (which an HPA on CPU cannot do). KEDA is the right tool for queue/event-driven work; HPA on CPU is the wrong scaler for the wrong signal.

    </details>

4. **Hands-on extension: make KEDA scale to zero. Apply a `ScaledObject` with `minReplicaCount: 0` for payments-worker on RabbitMQ. Drain the queue. Watch `kubectl get deploy payments-worker -w`. Now publish one message. Time how long it takes for the first replica to be Ready.**
    <details><summary>What you should see (expected, not measured in the lab run)</summary>

    After ~30s of idle, replicas drop to 0: KEDA scales the Deployment to zero via the managed HPA. On the new message, KEDA detects the queue depth, scales to 1, and you watch a Pod transition Pending → ContainerCreating → Running → Ready, typically 10-30s. That delay is the **cold-start cost** of scale-to-zero; size your `pollingInterval` (default 30s) and `cooldownPeriod` against your SLO. For latency-sensitive paths, `minReplicaCount: 1` is the right trade.

    Step 6 measured the Prometheus trigger's scale to zero instead. The lab used
    a 20-second cooldown and a 5-second polling interval, and its fallback held
    4 replicas when the query failed. The RabbitMQ trigger above was not
    measured.

    </details>

5. **HPA at maxReplicas=50, but the cluster only has nodes for 30 catalog pods. What happens when traffic spikes, and what other component must be in play?**
    <details><summary>Show answer</summary>

    HPA scales the *replica count* up to 50, but the scheduler can only place 30; the other 20 stay `Pending` with `FailedScheduling: 0/X nodes available`. That's where the **node autoscaler** (Cluster Autoscaler or Karpenter) comes in: it watches Pending Pods and provisions more nodes. HPA scales Pods; Karpenter/CA scales nodes; you need both. Without a node autoscaler the HPA's `maxReplicas` is whatever the cluster's current capacity allows, and the cluster never grows on its own.

    </details>

6. **A compromised workload can update catalog's Deployment scale but cannot
   patch HorizontalPodAutoscalers. Why does that split matter for the bill?**
    <details><summary>Show answer</summary>

    The HPA holds `maxReplicas`, the ceiling. An attacker who can patch the HPA
    can raise that ceiling and let the bill follow the attack. Writing the scale
    subresource only sets the count until the HPA controller's next sync
    overwrites it, so the ceiling is the control that matters. The lab run
    checked the workload ServiceAccounts: each one got `no` for patching HPAs,
    and `orders-sa` got `no` for updating a Deployment's scale (see step 2).
    Keep both rights away from workloads, and let only the team that owns the
    scaling write autoscaling objects.

    </details>

7. **On a kind cluster `kubectl top` answers `Metrics API not available`, and
   the metrics-server log says a kubelet certificate "doesn't contain any IP
   SANs". A colleague adds `--kubelet-insecure-tls`. What does the flag
   change, and what do you do instead?**
    <details><summary>Show answer</summary>

    The flag stops metrics-server from verifying the certificate of any
    kubelet it scrapes. The CPU numbers the HPA divides by then come from
    whatever answers at a node's address, and those numbers set the replica
    count and the bill. It is a flag for a throwaway lab. Instead, set
    `serverTLSBootstrap: true` in the kubelet configuration, check each
    pending `kubernetes.io/kubelet-serving` request (requestor is the node,
    names and addresses are the node's own) and approve it, then confirm that
    the container arguments hold no insecure flag. Step 0 shows each command
    and the `0` from the final `grep -c insecure`.

    </details>

8. **An HPA shows `TARGETS` as `<unknown>/10` and its conditions read
   `ScalingActive False FailedGetPodsMetric`. What is missing, and how do you
   confirm the fix?**
    <details><summary>Show answer</summary>

    The Pods metric names `custom.metrics.k8s.io`, and nothing serves that
    group. The message says so: "no custom metrics API (custom.metrics.k8s.io)
    registered". Install an adapter that serves the series, with a rule and a
    relist interval (step 5). Confirm with `kubectl get apiservice
    v1beta1.custom.metrics.k8s.io` showing `Available True`, then check that
    TARGETS shows a number for the Pods metric and `ScalingActive` reads
    `True` with `ValidMetricFound`. Read TARGETS first: `ScalingActive` is
    False when every metric is unreadable, or when some are unreadable and
    the readable ones suggest a scale-down, so a busy HPA can report True
    while the Pods metric is still `<unknown>`. The
    HPA manifest did not need to change. A security question comes with it:
    the adapter is cluster-wide API surface, so pin its chart and image and
    limit ingress to it.

    </details>

9. **The queue exporter dies, and the consumer scales to zero with no error.
   Why, and what changes stop it?**
    <details><summary>Show answer</summary>

    `or vector(0)` turns an absent series into a value of 0. KEDA reads 0
    jobs, which is under the activation threshold of 5, so the Deployment goes
    to zero and nothing errors (step 6, the first outage). Remove `or
    vector(0)` and set `ignoreNullValues: false`, so that an empty result
    becomes an error. Keep `fallback` so that after three failures the count
    holds at 4 (step 6, the second outage). Add an alert on `up` for the
    exporter, so a dead exporter is seen directly.

    </details>

10. **The HPA has 2 replicas and 24 jobs, a target of 10 per Pod, and
    `scaleUp.tolerance` is 0.3. Does it scale? What if the tolerance is the
    default?**
    <details><summary>Show answer</summary>

    Per Pod: 24 / 2 = 12, a ratio of 12 / 10 = 1.2. The gap from 1.0 is 0.2.
    That is inside the 0.3 tolerance, so the HPA holds at 2 (step 7). With the
    default 0.1 the gap is outside the band, and the HPA computes
    `ceil(2 x 1.2) = 3` and scales to 3. The tolerance has been a per-HPA
    field since 1.33 behind a gate, and is GA and always on since 1.37, so
    each HPA can set its own band.

    </details>

11. **You resize both CPU and memory on one Pod whose policies are
    `NotRequired` for CPU and `RestartContainer` for memory. Predict the
    restart count after each change.**
    <details><summary>Show answer</summary>

    The CPU change is applied to the running container, so the restart count
    stays 0 (step 8: `cpu.max` went from 10000 to 20000). The memory change is
    applied by restarting the container, so the count goes to 1 (`memory.max`
    went from 33554432 to 50331648). A memory change always costs a restart
    under that policy, so put memory on `RestartContainer` only where a
    restart is acceptable.

    </details>

## Further reading

- **Ibryam & Huß, _Kubernetes Patterns_ 2e, *Elastic Scale* (ch.29)** (HPA/
  VPA/cluster autoscaling as one elasticity pattern; horizontal vs vertical
  trade-offs).
- **Rosso et al., _Production Kubernetes_, ch.13, Autoscaling** (HPA/VPA/
  cluster autoscaler in a production platform, metrics pipelines, pitfalls).
- Official:
  <https://kubernetes.io/docs/tasks/run-application/horizontal-pod-autoscale/>
  (and the HPA algorithm:
  <https://kubernetes.io/docs/tasks/run-application/horizontal-pod-autoscale/#algorithm-details>),
  and KEDA: <https://keda.sh/docs/latest/concepts/scaling-deployments/>.
- Pod Security Standards, for the `restricted` fields the KEDA step
  checks: <https://kubernetes.io/docs/concepts/security/pod-security-standards/>.
- Kubelet serving certificates and how requests are approved:
  <https://kubernetes.io/docs/reference/access-authn-authz/kubelet-tls-bootstrapping/>
  and the CSR signers,
  <https://kubernetes.io/docs/reference/access-authn-authz/certificate-signing-requests/#kubernetes-signers>.
  Setting a kubelet field from the kind config:
  <https://kind.sigs.k8s.io/docs/user/configuration/#kubeadm-config-patches>.
  metrics-server and the kubelet certificate check:
  <https://github.com/kubernetes-sigs/metrics-server/blob/master/FAQ.md>.
- Topology spread and the taints policy:
  [04.02](../04-scheduling/02-affinity-taints-topology.md).
- Kubernetes HPA page, with "Scaling to and from zero" and the tolerance field:
  <https://kubernetes.io/docs/concepts/workloads/autoscaling/horizontal-pod-autoscale/>
- Kubernetes 1.37 blog, HPA scale to zero (Beta):
  <https://kubernetes.io/blog/2026/09/02/kubernetes-v1-37-hpa-scale-to-zero-beta/>
- Resize a container's resources, and resize a Pod's resources (Pod-level
  resize, Beta in 1.37, Stable in 1.38):
  <https://kubernetes.io/docs/tasks/configure-pod-container/resize-container-resources/>
  and
  <https://kubernetes.io/docs/tasks/configure-pod-container/resize-pod-resources/>
- VPA `features.md` (`InPlaceOrRecreate`) and `flags.md` (the admission
  controller status Lease):
  <https://github.com/kubernetes/autoscaler/blob/master/vertical-pod-autoscaler/docs/features.md>
  and
  <https://github.com/kubernetes/autoscaler/blob/master/vertical-pod-autoscaler/docs/flags.md>
- prometheus-adapter `config.md` (rules), `externalmetrics.md` and the
  chart's `values.yaml`:
  <https://github.com/kubernetes-sigs/prometheus-adapter/blob/master/docs/config.md>,
  <https://github.com/kubernetes-sigs/prometheus-adapter/blob/master/docs/externalmetrics.md>
  and
  <https://github.com/prometheus-community/helm-charts/blob/main/charts/prometheus-adapter/values.yaml>
- KEDA Prometheus scaler and ScaledObject spec (fallback, activation):
  <https://keda.sh/docs/2.21/scalers/prometheus/> and
  <https://keda.sh/docs/2.21/reference/scaledobject-spec/>

[c12-14]: ../12-kubernetes-for-machine-learning/14-inference-autoscaling-and-cold-start.md
