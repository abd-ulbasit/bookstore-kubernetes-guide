# 01, Observability: metrics

> The two metrics planes: **metrics-server** (the resource-metrics API behind
> `kubectl top`/HPA) vs **Prometheus** (the monitoring TSDB), Prometheus
> architecture (pull/scrape, service discovery, TSDB, PromQL, Alertmanager),
> kube-state-metrics vs node-exporter vs app metrics, the **Prometheus
> Operator** + ServiceMonitor/PrometheusRule, the exposition format and
> RED/USE/four-golden-signals: applied by scraping the Bookstore's existing
> `/metrics` and alerting on catalog's error rate.

**Estimated time:** ~30 min read · ~90 min hands-on

**Prerequisites:** [Part 04 ch.01](../04-scheduling/01-scheduler-and-nodes.md): workloads are scheduled and running · [Part 05 ch.02](../05-security/02-pod-security.md): hardened and running, but is it *healthy*? · [Part 01 ch.02](../01-core-workloads/02-health-and-lifecycle.md): probes vs metrics: liveness ≠ p95 latency

**You'll know after this:**

- distinguish metrics-server (resource metrics for HPA) from Prometheus
  (monitoring TSDB)
- read PromQL for RED, USE and the four golden signals
- deploy the Prometheus Operator and write ServiceMonitor + PrometheusRule
  resources
- interpret kube-state-metrics, node-exporter and application `/metrics`
  together
- alert on the Bookstore catalog's error rate via Alertmanager
- lock `/metrics` to Prometheus and say what the endpoint reveals
- send Prometheus samples to a backend that wants a password, then measure and
  price what you send

<!-- tags: observability, prometheus, slo, day-2 -->

## Why this exists

The Bookstore now runs, is scheduled deliberately ([Part 04](../04-scheduling/01-scheduler-and-nodes.md))
and is hardened ([Part 05](../05-security/02-pod-security.md)). The next
question every operator asks is the one Kubernetes itself **cannot answer**:
*is it actually healthy, and how do I know before a user tells me?*
`kubectl get pods` shows `Running`; it does **not** show that catalog's p95
latency tripled, that the 5xx rate is climbing, or that a node is saturated.
A `Running` Pod serving 100% errors is still `Running`.

Kubernetes ships **no built-in monitoring database**. It exposes raw signals
(the kubelet's `/metrics/resource`, the API server's own `/metrics`, container
cgroup stats) but it does not store history, has no query language, and raises
no alerts. Observability is something you **add**. This chapter is the metrics
pillar of it (logs are [ch.02](02-logging.md), traces [ch.03](03-tracing.md));
together they are how you operate the system instead of guessing. This is the
[Observability](#further-reading) concern from *Production Kubernetes*.

## Mental model

There are **two distinct metrics planes**, and conflating them is the most
common beginner mistake:

- **The resource-metrics plane: `metrics-server`.** A single lightweight
  add-on that scrapes the kubelet Summary API on every node and serves
  *only* current CPU/memory per Pod/node through the aggregated
  **`metrics.k8s.io`** API. No history (the last data point only), no
  disk, no query language. It exists for exactly two consumers:
  `kubectl top` and the **HorizontalPodAutoscaler**
  ([ch.04](04-autoscaling.md)). It is *not* a monitoring system.
- **The monitoring plane: Prometheus.** A time-series database that
  **pulls** (`scrape`s) HTTP `/metrics` endpoints on an interval, stores the
  samples with their labels in a local TSDB, and lets you ask questions of
  the *history* with **PromQL**. It evaluates alerting rules and hands firing
  alerts to **Alertmanager** for routing. This is the system you graph,
  alert, and debug with.

You need both: metrics-server because the HPA's `Resource` metric is fed by
`metrics.k8s.io`, and Prometheus because that is where SLOs, dashboards and
alerts live. They scrape different things for different consumers and do not
replace each other.

Prometheus's data model: every sample is a `metric_name{label=value,...}` →
`float64` at a timestamp. The Bookstore's Go services already speak it; they
expose `http_requests_total{handler,code}` (a **counter**) and
`http_request_duration_seconds` (a **histogram**) on `/metrics`
(`app/catalog/main.go`). You instrument once in the app; Prometheus does the
rest by scraping.

Three metric *sources* you will always run, answering different questions:

| Source | What it knows | Example |
|---|---|---|
| **Application metrics** | what the app is doing | `http_requests_total`, `orders_placed_total` |
| **kube-state-metrics** | the desired/observed state of K8s *objects* | `kube_deployment_status_replicas_available` |
| **node-exporter** | the *machine* underneath | `node_cpu_seconds_total`, `node_filesystem_avail_bytes` |

## Threats and controls

| Threat | Control in this chapter | Deeper |
|---|---|---|
| Anyone who can reach the metrics port reads route names, traffic and the Go version | A NetworkPolicy admits only the Prometheus pods to `:8080` (section 4) | [02.06](../02-networking/06-network-policies.md) |
| A public route forwards `/metrics` to the app | No Ingress or Gateway rule may deliver it to catalog (section 4 checks the Bookstore's rules and the paths they produce) | [02.04](../02-networking/04-ingress.md), [02.05](../02-networking/05-gateway-api.md) |
| node-exporter needs host networking and host paths, which the baseline forbids | node-exporter gets a namespace of its own, `node-exporter`, labelled `privileged` and registered as an exception, with host PID off. `monitoring` stays `restricted` (section 2) | [05.02](../05-security/02-pod-security.md) |
| A Grafana admin password written into a values file or manifest | `grafana.admin.existingSecret`: the password lives in a Secret you create | [03.02](../03-config-and-storage/02-secrets.md) |
| Personal data or secrets reaching the TSDB through labels | Labels stay bounded (`handler`, `code`); log redaction is in [06.02](02-logging.md) | [06.02](02-logging.md) |
| A remote write password in a ConfigMap, or a rotated password that silently drops samples | The password is a mounted Secret read through `password_file`; alerts watch `samples_failed_total` and the remote write lag (sections 7 and 11) | [03.02](../03-config-and-storage/02-secrets.md) |
| metrics-server trusting a kubelet it cannot verify | Verification stays on; the insecure flag is never taught | [metrics-server FAQ](https://github.com/kubernetes-sigs/metrics-server/blob/master/FAQ.md) |

## Diagrams

### Prometheus architecture: scrape → store → query → alert (Mermaid)

```mermaid
flowchart LR
    subgraph cluster["Kubernetes cluster"]
      cat["catalog Pods<br/>/metrics :8080"]
      ord["orders Pods<br/>/metrics :8080"]
      ksm["kube-state-metrics<br/>(object state)"]
      subgraph nexns["node-exporter namespace (privileged)"]
        nex["node-exporter<br/>DaemonSet (machines)"]
      end
      subgraph mon["monitoring namespace (restricted)"]
        op["Prometheus Operator<br/>(watches CRDs)"]
        sm["ServiceMonitor /<br/>PrometheusRule (CRDs)"]
        prom["Prometheus<br/>scrape + TSDB + rules"]
        am["Alertmanager<br/>(dedupe, route)"]
        graf["Grafana<br/>(dashboards)"]
      end
    end
    pager["Pager / Slack / email"]

    op -->|"watches CRDs -><br/>generates scrape + rule config"| sm
    op -->|reload| prom
    prom -->|pull /metrics| cat
    prom -->|pull /metrics| ord
    prom -->|pull| ksm
    prom -->|pull| nex
    prom -->|fires alerts| am
    am --> pager
    graf -->|PromQL queries| prom
```

### metrics-server vs Prometheus, and RED/USE (ASCII)

```
 TWO METRICS PLANES ─────────────────────────────────────────────────────────
   metrics-server  : kubelet summary -> metrics.k8s.io : NOW only, no history
                      consumers: `kubectl top`, HPA Resource metric
   Prometheus       : scrape /metrics -> TSDB (history) -> PromQL/alerts
                      consumers: Grafana, Alertmanager, you (debugging)
   (they do NOT overlap; you run both)

 RED — for every REQUEST-serving service (catalog, orders, storefront)
   Rate      requests/sec        sum(rate(http_requests_total[5m]))
   Errors    failed/sec or ratio rate(...{code=~"5.."}) / rate(...)
   Duration  latency distribution histogram_quantile(0.95, ...bucket)

 USE — for every RESOURCE (node CPU, memory, disk, a queue)
   Utilization  % time busy / used      node_cpu busy ratio
   Saturation   queued / waiting work   runqueue, RabbitMQ queue depth
   Errors       error events            disk errors, OOM kills

 The four golden signals (SRE book) = Latency + Traffic + Errors + Saturation
   ≈ RED (latency/traffic/errors) + the S of USE (saturation).
```

## Hands-on with the Bookstore

**Assumed working directory: the guide repo root (`full-guide/`).**

We will: (1) install **metrics-server** and see what its refusal looks like on
kind; (2) install **kube-prometheus-stack** (Prometheus Operator + Prometheus +
Alertmanager + Grafana + node-exporter + kube-state-metrics) into its own
`monitoring` namespace, with node-exporter alone in a namespace of its own,
`node-exporter`; (3) point a **ServiceMonitor** at catalog's existing
`/metrics`; (4) lock `/metrics` down to Prometheus; (5) query it with PromQL;
(6) add a **PrometheusRule**; (7) send the samples to a backend that needs a
password, then measure and price what you send. Section 7 is a separate lab
with a stand-in catalog in its own namespace, not the Bookstore. Its steps are
17a to 17j of [the lab transcript][rw-evidence].

**Start here directly.** From the repository root, `make lab-start CH=06.01`
brings a local kind cluster to step 1, with step 0 done
([how it works](../examples/labs/README.md)).

### 0. Prerequisites (self-bootstrapping, re-run after any kind recreate)

```sh
# A cluster (single-node kind is fine for this chapter).
kind create cluster --name bookstore
#   or: k3d cluster create bookstore --image rancher/k3s:v1.37.1-k3s1

# Build + load the Bookstore images (full instructions in
# examples/bookstore/app/README.md):
cd examples/bookstore/app
docker build -t bookstore/catalog:dev         ./catalog
docker build -t bookstore/orders:dev          ./orders
docker build -t bookstore/payments-worker:dev ./payments-worker
docker build -t bookstore/storefront:dev      ./storefront
cd ../../..                                   # back to the guide repo root
for i in catalog orders payments-worker storefront; do
  kind load docker-image bookstore/$i:dev --name bookstore
done
```

```sh
# The cumulative Bookstore chain, in dependency order (PSA-restricted ns first,
# then SAs, config/secret, cluster-scoped, then workloads + Services):
kubectl apply -f examples/bookstore/raw-manifests/00-namespace.yaml
kubectl apply -f examples/bookstore/raw-manifests/05-serviceaccounts-rbac.yaml
kubectl apply -f examples/bookstore/raw-manifests/15-catalog-config.yaml
kubectl apply -f examples/bookstore/raw-manifests/16-db-credentials.yaml
kubectl apply -f examples/bookstore/raw-manifests/35-priorityclasses.yaml
kubectl apply -f examples/bookstore/raw-manifests/12-redis.yaml
kubectl apply -f examples/bookstore/raw-manifests/13-rabbitmq.yaml
kubectl apply -f examples/bookstore/raw-manifests/20-postgres-statefulset.yaml
kubectl rollout status statefulset/postgres -n bookstore
kubectl apply -f examples/bookstore/raw-manifests/10-catalog-deploy.yaml
kubectl apply -f examples/bookstore/raw-manifests/11-storefront-deploy.yaml
kubectl apply -f examples/bookstore/raw-manifests/14-orders-deploy.yaml
kubectl apply -f examples/bookstore/raw-manifests/40-services.yaml
kubectl apply -f examples/bookstore/raw-manifests/21-db-migrate-job.yaml   # schema
# catalog/orders carry DB_DSN; their /readyz pings Postgres connectivity (not
# table existence), so gate on the schema Job BEFORE asserting readiness —
# else they CrashLoop/500 on /books and the rollout wait times out.
kubectl wait --for=condition=complete job/db-migrate -n bookstore --timeout=120s
kubectl rollout status deployment/catalog -n bookstore
```

### 1. metrics-server (the resource-metrics plane)

Install it with Helm into a namespace of its own, labelled `restricted`. The
chart's `securityContext` values already set what `restricted` asks for
(non-root, a read-only root filesystem, every capability dropped, the
`RuntimeDefault` seccomp profile), and the install keeps them. The workload does
not go into `kube-system`, which this chapter does not relabel. The chart still
writes one RoleBinding there, `metrics-server-auth-reader`, which binds the
`extension-apiserver-authentication-reader` Role to metrics-server's
ServiceAccount so that it can read the API server's authentication ConfigMap:

```sh
kubectl create namespace metrics-server
kubectl label namespace metrics-server \
  pod-security.kubernetes.io/enforce=restricted \
  pod-security.kubernetes.io/audit=restricted \
  pod-security.kubernetes.io/warn=restricted
helm repo add metrics-server https://kubernetes-sigs.github.io/metrics-server/
helm repo update
helm install metrics-server metrics-server/metrics-server \
  --version 3.14.0 \
  --namespace metrics-server
```

Then look at the Pod, and ask for the nodes' usage:

```sh
kubectl -n metrics-server get pods
kubectl top nodes
```

<!-- gate: output -->
```
NAME                             READY   STATUS    RESTARTS   AGE
metrics-server-c4994bc54-b2jpz   0/1     Running   0          53s
```

<!-- gate: output -->
```
error: Metrics API not available
```

The output in this section came from a lab cluster whose node has a different
name from yours. The pod runs, but it does not become ready on this cluster.
Read its log to see why:

```sh
kubectl -n metrics-server logs deploy/metrics-server --tail=3
```

<!-- gate: output -->
```
E1031 01:17:58.628753       1 scraper.go:149] "Failed to scrape node" err="Get \"https://172.18.0.2:10250/metrics/resource\": tls: failed to verify certificate: x509: cannot validate certificate for 172.18.0.2 because it doesn't contain any IP SANs" node="sf-pilot-control-plane"
```

The log line is the control working. The kubelet's serving certificate on a
kind node does not list the node's IP address, so metrics-server's
verification refuses it. The tempting fix is `--kubelet-insecure-tls`, which
turns verification off for every kubelet in the cluster, so this chapter does
not teach it. The [metrics-server
FAQ](https://github.com/kubernetes-sigs/metrics-server/blob/master/FAQ.md)
names the secure setup: validate the kubelet certificate with
`--kubelet-certificate-authority`, and keep the insecure flags off. Serving
certificates that the cluster CA signs come from the CSR flow. The kubelet
config file turns that flow on with `serverTLSBootstrap: true`. The
`--rotate-server-certificates` flag that older guides use is marked deprecated
in favour of that setting ([kubelet
reference](https://kubernetes.io/docs/reference/command-line-tools-reference/kubelet/)).
Each serving certificate request then waits for approval, with
`kubectl certificate approve`, before the kubelet serves its certificate.
A kind configuration would have to set that up, and this lab cluster does not
have one. A second pass meant to build such a cluster and did not start,
because the lab host's container engine did not answer an image listing within
three minutes. So the route is cited here and was not run, and on kind this
chapter stops at the refusal. [Chapter 04 step 0](04-autoscaling.md) runs the
route on a three-node kind cluster. Until metrics-server
serves, `kubectl get apiservice v1beta1.metrics.k8s.io` reports `False
(MissingEndpoints)`, and the HPA in [ch.04](04-autoscaling.md) has no resource
metrics on this cluster.

While an API service that is registered does not answer, the API server
cannot list everything in a namespace, so **no namespace in the cluster
finishes deleting**. When you are done, uninstall metrics-server before you
delete a namespace.

`kubectl top` returns **current** usage only; there is no `--since`, no
history. That is the entire point of metrics-server: it is the live feed the
HPA samples ([ch.04](04-autoscaling.md)), not a monitoring store.

### 2. kube-prometheus-stack (the monitoring plane)

Install the chart into two namespaces, and neither is `bookstore`. A
component that needs privilege gets a namespace of its own
([05.02](../05-security/02-pod-security.md)), so that the privilege does not
reach what runs beside it. One component in this stack needs it. node-exporter
is a host-level DaemonSet, and it needs host networking and `hostPath`
volumes, which `restricted` and `baseline` both forbid. Prometheus,
Alertmanager, Grafana, the operator and kube-state-metrics need neither. The
stack therefore splits in two:

| Namespace | Holds | Pod Security labels |
|---|---|---|
| `monitoring` | Prometheus, Alertmanager, Grafana, the operator, kube-state-metrics | enforce, audit and warn at `restricted` |
| `node-exporter` | the node-exporter DaemonSet | enforce at `privileged`, audit and warn at `restricted` |

`node-exporter` is an exception. It is registered in
`security/namespace-exceptions.yaml` at the repository root, with its reason
and an expiry date. Its warn and audit labels stay at `restricted`, so the
install prints a warning that names the DaemonSet, and nothing else in the
chart should warn. The chart makes the split a values setting. node-exporter
is a subchart, it takes a `namespaceOverride`, and the stack passes the values
under `prometheus-node-exporter` to it. The release goes into `monitoring` and
Helm creates no other namespace, so create and label both before the install:

```sh
helm repo add prometheus-community https://prometheus-community.github.io/helm-charts
helm repo update
kubectl create namespace monitoring
kubectl label namespace monitoring \
  pod-security.kubernetes.io/enforce=restricted \
  pod-security.kubernetes.io/audit=restricted \
  pod-security.kubernetes.io/warn=restricted
kubectl create namespace node-exporter
kubectl label namespace node-exporter \
  pod-security.kubernetes.io/enforce=privileged \
  pod-security.kubernetes.io/audit=restricted \
  pod-security.kubernetes.io/warn=restricted
kubectl -n monitoring create secret generic grafana-admin \
  --from-literal=admin-user=admin \
  --from-literal=admin-password="$(openssl rand -base64 24)"
```

<!-- gate: output -->
```
secret/grafana-admin created
```

The password is generated and never written to a file. Without an
`existingSecret`, the chart's Grafana subchart writes a random admin password
into a Secret it chooses. Naming your own Secret keeps the password out of the
values file.

The values file moves node-exporter into its namespace. It keeps
node-exporter's host networking and its read-only root mount, which the
network and filesystem collectors read. It turns off the shared host PID
namespace, because the chart's collectors read host data through the `/host`
mounts instead. Check after install that `node_` series still appear. The file
also sets the seccomp and capability fields that the chart exposes:

```sh
cat > monitoring-values.yaml <<'EOF'
grafana:
  admin:
    existingSecret: grafana-admin
prometheus-node-exporter:
  namespaceOverride: node-exporter
  hostPID: false
  securityContext:
    seccompProfile:
      type: RuntimeDefault
  containerSecurityContext:
    allowPrivilegeEscalation: false
    capabilities:
      drop: ["ALL"]
EOF
```

Before installing, render the chart at the pinned version and look at where
each object lands. The first command counts the objects by namespace. The
second lists the chart templates whose output goes to `node-exporter`:

```sh
helm template kube-prometheus-stack prometheus-community/kube-prometheus-stack \
  --version 92.16.1 --namespace monitoring --values monitoring-values.yaml \
  --skip-tests > kps.yaml
grep -E '^  namespace: ' kps.yaml | sort | uniq -c
awk '/^# Source:/ {src=$3} /^  namespace: node-exporter$/ {print src}' kps.yaml
```

<!-- gate: output -->
```
   5   namespace: kube-system
 103   namespace: monitoring
   4   namespace: node-exporter
```

<!-- gate: output -->
```
kube-prometheus-stack/charts/prometheus-node-exporter/templates/serviceaccount.yaml
kube-prometheus-stack/charts/prometheus-node-exporter/templates/service.yaml
kube-prometheus-stack/charts/prometheus-node-exporter/templates/daemonset.yaml
kube-prometheus-stack/charts/prometheus-node-exporter/templates/servicemonitor.yaml
```

Four objects moved: node-exporter's ServiceAccount, Service, DaemonSet and
ServiceMonitor. Prometheus still finds the ServiceMonitor, because the
chart's Prometheus selects ServiceMonitors in every namespace
(`serviceMonitorNamespaceSelector: {}` in the render) by the label
`release: kube-prometheus-stack`. The five objects in `kube-system` are the
Services the chart writes for the cluster's own components.

The same render settles the password. The chart writes an `admin-password:`
line into a Secret only when it makes the Secret itself. With the values file
it makes none. Without `existingSecret`, the render holds one:

```sh
grep -c '^  admin-password:' kps.yaml
helm template kube-prometheus-stack prometheus-community/kube-prometheus-stack \
  --version 92.16.1 --namespace monitoring --skip-tests \
  | grep -c '^  admin-password:'
```

With the values file:

<!-- gate: output -->
```
0
```

Without it:

<!-- gate: output -->
```
1
```

The dry run below needs the chart's CRDs in place, because the `Prometheus`
and `ServiceMonitor` kinds are theirs. `helm install` applies the same CRDs
from the chart's `crds/` directory. Apply them first, then dry-run the render
against the server. Nothing is created, and the warning reports what
`restricted` would refuse:

```sh
helm show crds prometheus-community/kube-prometheus-stack --version 92.16.1 \
  | kubectl apply --server-side --force-conflicts -f -
helm template kube-prometheus-stack prometheus-community/kube-prometheus-stack \
  --version 92.16.1 --namespace monitoring --values monitoring-values.yaml \
  --skip-tests | kubectl apply --dry-run=server -f -
```

<!-- gate: output -->
```
# ...
Warning: would violate PodSecurity "restricted:latest": host namespaces (hostNetwork=true), restricted volume types (volumes "proc", "sys", "root" use restricted volume type "hostPath")
daemonset.apps/kube-prometheus-stack-prometheus-node-exporter created (server dry run)
# ...
```

That one warning is the registered exception: host networking and host paths,
reported for the DaemonSet. Every Deployment and Job in `monitoring` passed
the `restricted` check that the namespace's warn label runs, and none warned.
`--skip-tests` leaves out the chart's test hook, which `helm test` runs and
`helm install` does not. The dry run cannot judge the Prometheus and
Alertmanager Pods, which the operator creates from their custom resources
after the install, so the install is what tests those. `helm show chart`
reports the chart as version 92.16.1, which is the version pinned below.

Install the pinned version:

```sh
# The release name must be kube-prometheus-stack: the `release:` label on 80-
# and 81- has to match Prometheus's selector (see below).
helm install kube-prometheus-stack \
  prometheus-community/kube-prometheus-stack \
  --version 92.16.1 \
  --namespace monitoring \
  --values monitoring-values.yaml \
  --wait --timeout 8m
kubectl get pods -n monitoring
kubectl get pods -n node-exporter
```

The install finished. It ran on a GitHub Actions runner, a machine with 4 vCPU
and about 16 GiB of memory, and `--wait` returned in under a minute. An earlier
attempt on a lab host with about 3 GiB of memory to spare did not finish: Helm
gave up on Grafana after eight minutes and the control plane restarted while it
ran. The host was too small. Nothing below depends on that attempt. Helm
printed the one warning the dry run predicted, and nothing else warned:

<!-- gate: output -->
```
I1031 17:13:47.863359   14211 warnings.go:107] "Warning: would violate PodSecurity \"restricted:latest\": host namespaces (hostNetwork=true), restricted volume types (volumes \"proc\", \"sys\", \"root\" use restricted volume type \"hostPath\")"
NAME: kube-prometheus-stack
LAST DEPLOYED: Sat Oct 31 17:13:42 2026
NAMESPACE: monitoring
STATUS: deployed
REVISION: 1
```

The two namespaces hold what the table above says. The five Pods in
`monitoring` are the operator, Prometheus, Alertmanager, Grafana and
kube-state-metrics. Every one was ready when `--wait` returned. The three
node-exporter Pods, one per node, are in `node-exporter`:

<!-- gate: output -->
```
NAME                                                        READY   STATUS    RESTARTS   AGE
alertmanager-kube-prometheus-stack-alertmanager-0           2/2     Running   0          34s
kube-prometheus-stack-grafana-57d9867647-6r2qr              3/3     Running   0          39s
kube-prometheus-stack-kube-state-metrics-78dc75b868-rp4rd   1/1     Running   0          39s
kube-prometheus-stack-operator-dbf7f9444-jrbnf              1/1     Running   0          39s
prometheus-kube-prometheus-stack-prometheus-0               2/2     Running   0          34s
```

<!-- gate: output -->
```
NAME                                                   READY   STATUS    RESTARTS   AGE
kube-prometheus-stack-prometheus-node-exporter-686nj   1/1     Running   0          39s
kube-prometheus-stack-prometheus-node-exporter-98tb4   1/1     Running   0          39s
kube-prometheus-stack-prometheus-node-exporter-wbbgq   1/1     Running   0          39s
```

Read it for the security claim, not only for the ready count. A Pod that a
namespace refuses shows up as a `FailedCreate` event on its controller, and the
cluster held none:

```sh
kubectl get events -A --field-selector reason=FailedCreate
```

<!-- gate: output -->
```
No resources found
```

So every Pod the install created, among them Prometheus and Alertmanager,
which the dry run could not judge, was admitted by a namespace that enforces
`restricted`. The DaemonSet in `node-exporter` keeps host networking, which
its network collectors need, and with `hostPID: false` it shares no PID
namespace with the node. The empty `hostPID` below is the unset field, which
means false:

```sh
kubectl -n node-exporter get daemonset \
  -o jsonpath='{.items[0].metadata.name} hostNetwork={.items[0].spec.template.spec.hostNetwork} hostPID={.items[0].spec.template.spec.hostPID}{"\n"}'
```

<!-- gate: output -->
```
kube-prometheus-stack-prometheus-node-exporter hostNetwork=true hostPID=
```

Open both UIs through a port-forward, which stays local, and read what
Prometheus scrapes. Its UI is at `http://localhost:9090` (Status, then
Targets), and Grafana's is at `http://localhost:3000` (user `admin`; the
password is in `grafana-admin`):

```sh
kubectl -n monitoring port-forward svc/kube-prometheus-stack-prometheus 9090:9090 &
kubectl -n monitoring port-forward svc/kube-prometheus-stack-grafana 3000:80 &
sleep 3   # the port-forward needs a moment before it listens
curl -s 'localhost:9090/api/v1/targets?state=active' \
  | jq -r '.data.activeTargets[] | [.labels.job, .labels.namespace, .health] | @tsv' | sort
```

The runner listed 28 active targets, 22 up and 6 down. The
`kubelet` rows are each node's three paths (metrics, cAdvisor and probes), and
the `node-exporter` rows are the three DaemonSet Pods in their own namespace:

<!-- gate: output -->
```
apiserver   default up
coredns kube-system up
coredns kube-system up
kube-controller-manager kube-system down
kube-etcd   kube-system down
kube-prometheus-stack-alertmanager  monitoring  up
kube-prometheus-stack-alertmanager  monitoring  up
kube-prometheus-stack-grafana   monitoring  up
kube-prometheus-stack-operator  monitoring  up
kube-prometheus-stack-prometheus    monitoring  up
kube-prometheus-stack-prometheus    monitoring  up
kube-proxy  kube-system down
kube-proxy  kube-system down
kube-proxy  kube-system down
kube-scheduler  kube-system down
kube-state-metrics  monitoring  up
kubelet kube-system up
kubelet kube-system up
kubelet kube-system up
kubelet kube-system up
kubelet kube-system up
kubelet kube-system up
kubelet kube-system up
kubelet kube-system up
kubelet kube-system up
node-exporter   node-exporter   up
node-exporter   node-exporter   up
node-exporter   node-exporter   up
```

The 6 that are down are the control-plane components and kube-proxy. Their
scrape error is `connection refused` on the node's address, which is what a
metrics port bound to the loopback address answers. kubeadm, which kind uses,
binds those ports to the loopback address by default. So these 6 fail to
scrape on kind however the chart is installed, and the rows to trust on kind
are the other 22:

```sh
curl -s 'localhost:9090/api/v1/targets?state=active' \
  | jq -r '.data.activeTargets[] | select(.health!="up") | [.labels.job, .scrapeUrl, .lastError] | @tsv' | sort
```

<!-- gate: output -->
```
kube-controller-manager https://172.18.0.3:10257/metrics    Get "https://172.18.0.3:10257/metrics": dial tcp 172.18.0.3:10257: connect: connection refused
kube-etcd   http://172.18.0.3:2381/metrics  Get "http://172.18.0.3:2381/metrics": dial tcp 172.18.0.3:2381: connect: connection refused
kube-proxy  http://172.18.0.2:10249/metrics Get "http://172.18.0.2:10249/metrics": dial tcp 172.18.0.2:10249: connect: connection refused
kube-proxy  http://172.18.0.3:10249/metrics Get "http://172.18.0.3:10249/metrics": dial tcp 172.18.0.3:10249: connect: connection refused
kube-proxy  http://172.18.0.4:10249/metrics Get "http://172.18.0.4:10249/metrics": dial tcp 172.18.0.4:10249: connect: connection refused
kube-scheduler  https://172.18.0.3:10259/metrics    Get "https://172.18.0.3:10259/metrics": dial tcp 172.18.0.3:10259: connect: connection refused
```

Moving node-exporter into its own namespace and turning off the shared PID
namespace must not cost the node metrics. The first query counts the
`node_cpu_seconds_total` series by the namespace they came from. The second
counts the node-exporter targets that are up:

```sh
curl -s 'localhost:9090/api/v1/query' --data-urlencode 'query=count(node_cpu_seconds_total) by (namespace)' \
  | jq -r '.data.result[] | [.metric.namespace, .value[1]] | @tsv'
curl -s 'localhost:9090/api/v1/query' --data-urlencode 'query=count(up{job="node-exporter"} == 1)' \
  | jq -r '.data.result[0].value[1]'
```

<!-- gate: output -->
```
node-exporter   96
```

<!-- gate: output -->
```
3
```

Grafana's login is the second claim. The first request below carries no
credentials, and a `401` means the login is enforced. A refusal proves
something only if a request with the right credentials is accepted, so the
second request reads the generated password from the Secret into a shell
variable and sends it. The status line is all that prints, and the password is
never shown:

```sh
curl -s -o /dev/null -w '%{http_code}\n' localhost:3000/api/org
GPW=$(kubectl -n monitoring get secret grafana-admin -o jsonpath='{.data.admin-password}' | base64 -d)
curl -s -o /dev/null -w '%{http_code}\n' -u "admin:$GPW" localhost:3000/api/org
unset GPW
```

<!-- gate: output -->
```
401
```

<!-- gate: output -->
```
200
```


### 3. Scrape the Bookstore: a ServiceMonitor

Prometheus does not scrape catalog at this point in the chapter. We do **not** edit
`prometheus.yml`: the Operator turns a `ServiceMonitor` custom resource into
scrape config. New file
[`examples/bookstore/raw-manifests/80-servicemonitor.yaml`](../examples/bookstore/raw-manifests/80-servicemonitor.yaml)
(catalog shown; the file also includes payments-worker):

```yaml
apiVersion: monitoring.coreos.com/v1
kind: ServiceMonitor
metadata:
  name: catalog
  namespace: bookstore
  labels:
    app: catalog
    release: kube-prometheus-stack   # MUST match Prometheus's serviceMonitorSelector
spec:
  selector:
    matchLabels: { app: catalog }    # selects the `catalog` Service (40-)
  namespaceSelector:
    matchNames: ["bookstore"]
  endpoints:
    - port: http                     # the catalog Service's named port (-> 8080)
      path: /metrics                 # promhttp.Handler() (app/catalog/main.go)
      interval: 15s
```

> **The `release:` label is load-bearing.** kube-prometheus-stack's Prometheus
> defaults to `serviceMonitorSelector: matchLabels: {release: kube-prometheus-stack}`.
> A ServiceMonitor *without* that label is a valid object that is **silently
> never scraped**: the single most common "my ServiceMonitor does nothing"
> cause. The file's header documents this.

> **CRD-backed object: expected dry-run note.** `ServiceMonitor` is a
> Prometheus Operator CRD, not a built-in kind. On a cluster *without* the
> Operator, `kubectl apply --dry-run=client -f 80-servicemonitor.yaml` prints
> `no matches for kind "ServiceMonitor" in version "monitoring.coreos.com/v1"`.
> **Expected and not a defect**, exactly like the Gateway API
> ([Part 02 ch.05](../02-networking/05-gateway-api.md)), VolumeSnapshot
> ([Part 03 ch.05](../03-config-and-storage/05-stateful-data-patterns.md)) and
> Kyverno ([Part 05 ch.07](../05-security/07-admission-control-and-policy-as-code.md)) objects. After
> installing the stack the schema is valid and it applies. The same applies to
> `81-prometheusrule.yaml`.

```sh
kubectl apply -f examples/bookstore/raw-manifests/80-servicemonitor.yaml
# Prometheus UI -> Status -> Targets: bookstore/catalog should be UP within ~30s.
```

On the runner the stack was running, and `60-networkpolicy.yaml` from section 4
was already applied. The apply created both objects:

<!-- gate: output -->
```
servicemonitor.monitoring.coreos.com/catalog created
servicemonitor.monitoring.coreos.com/payments-worker created
```

Within a minute Prometheus listed catalog's Pods as targets, and every one was
up. They are up behind the default-deny policy because rule 10 admits the real
Prometheus Pod, the one the label `app.kubernetes.io/name=prometheus` selects:

```sh
kubectl -n monitoring get pods -l app.kubernetes.io/name=prometheus
sleep 60   # a new scrape job takes about a minute to appear
curl -s 'localhost:9090/api/v1/targets?state=active' \
  | jq -r '.data.activeTargets[] | select(.labels.namespace=="bookstore") | [.labels.job, .labels.namespace, .health] | @tsv' | sort
```

<!-- gate: output -->
```
NAME                                            READY   STATUS    RESTARTS   AGE
prometheus-kube-prometheus-stack-prometheus-0   2/2     Running   0          3m11s
```

<!-- gate: output -->
```
catalog bookstore   up
catalog bookstore   up
catalog bookstore   up
```


> **NetworkPolicy interaction.** Once a policy-enforcing CNI is in play (Part 02
> ch.06), default-deny ingress in `bookstore` blocks Prometheus's scrape and
> every target shows "context deadline exceeded". Rule 10 of
> `60-networkpolicy.yaml` (`allow-monitoring-scrape`) admits only the Prometheus
> pods in `monitoring` to catalog, orders and payments-worker on `:8080`.
> Section 4 applies it.
> Note this rule is **deliberately one-sided**, unlike the intra-`bookstore`
> backend edges (Part 02 ch.06), which need *both* a destination Ingress
> *and* a source Egress rule because *both* endpoints sit in the default-deny
> `bookstore` namespace. This scrape edge is **cross-namespace**: the source
> (Prometheus) lives in `monitoring`, which kube-prometheus-stack does **not**
> put under a default-deny policy, so Prometheus already has unrestricted
> egress and needs no egress rule. NetworkPolicy is per-namespace; only the
> locked-down side (`bookstore`) has a half to add, so the missing "other
> half" is correct by design, not an omission.

### 4. Lock `/metrics` to Prometheus

catalog serves `/metrics` on the port its API uses, `:8080`, and nothing
authenticates the request. Before a NetworkPolicy exists, a pod in any namespace
can read it. The probe below stands in for such a pod. It runs as UID 100 and
GID 101, which the curl image declares, with the restricted settings from the
[baseline](../01-core-workloads/01-pods.md#baseline):

```sh
kubectl create namespace probe
kubectl label namespace probe \
  pod-security.kubernetes.io/enforce=restricted \
  pod-security.kubernetes.io/audit=restricted \
  pod-security.kubernetes.io/warn=restricted
kubectl -n probe create serviceaccount probe
# curlimages/curl:8.10.1, pinned by digest
kubectl run probe -n probe --rm -i --restart=Never \
  --image=curlimages/curl@sha256:d9b4541e214bcd85196d6e92e2753ac6d0ea699f0af5741f8c6cccbfcf00ef4b \
  --overrides='{"spec":{"serviceAccountName":"probe","automountServiceAccountToken":false,"securityContext":{"runAsNonRoot":true,"runAsUser":100,"runAsGroup":101,"seccompProfile":{"type":"RuntimeDefault"}},"containers":[{"name":"probe","image":"curlimages/curl@sha256:d9b4541e214bcd85196d6e92e2753ac6d0ea699f0af5741f8c6cccbfcf00ef4b","command":["curl","-sS","-m","5","http://catalog.bookstore.svc.cluster.local/metrics"],"resources":{"requests":{"cpu":"10m","memory":"16Mi"},"limits":{"memory":"32Mi"}},"securityContext":{"allowPrivilegeEscalation":false,"readOnlyRootFilesystem":true,"capabilities":{"drop":["ALL"]}}}]}}'
```

<!-- gate: output -->
```
# HELP go_info Information about the Go environment.
# TYPE go_info gauge
go_info{version="go1.26.10"} 1
```

Most of the body is runtime detail. `go_info` gives the Go version, which is
enough to match a runtime advisory. The `handler` and `code` labels name each
route and status the app serves, and the counters show the traffic per route.
The health endpoints already show traffic before any load, because the
kubelet's probes call `healthz` and `readyz`:

<!-- gate: output -->
```
http_requests_total{code="200",handler="healthz"} 4
http_requests_total{code="200",handler="readyz"} 8
```

The labels hold no customer data, but the counters still show how busy the
service is. The other services add business volume to the same kind of
endpoint, as `orders_placed_total` and `payments_processed_total`. Any pod that
reaches the port reads all of it.

Apply the lock. Rule 10 admits the Prometheus pods and nothing else in
`monitoring`:

```sh
kubectl apply -f examples/bookstore/raw-manifests/60-networkpolicy.yaml
```

<!-- gate: output -->
```
networkpolicy.networking.k8s.io/default-deny-all created
# ...
networkpolicy.networking.k8s.io/allow-monitoring-scrape created
```

Rule 10 is the only edge into `monitoring`, and its `from` entry needs both
selectors. Two stand-in pods in that namespace show it. The first carries
`app.kubernetes.io/name: prometheus`, the label to check on the chart's real
Prometheus pods with `kubectl -n monitoring get pods --show-labels` once the
stack runs. The second carries a Grafana label. The stand-ins need no stack,
so they test the rule's selectors on their own, and section 3 showed the same
rule admitting the real Prometheus Pod. node-exporter is not part of it: the
DaemonSet lives in its own namespace and is not a source this rule admits.

```sh
kubectl -n monitoring create serviceaccount standin
kubectl run prometheus-standin -n monitoring --labels=app.kubernetes.io/name=prometheus \
  --rm -i --restart=Never --image=curlimages/curl@sha256:d9b4541e214bcd85196d6e92e2753ac6d0ea699f0af5741f8c6cccbfcf00ef4b \
  --overrides='{"spec":{"serviceAccountName":"standin","automountServiceAccountToken":false,"securityContext":{"runAsNonRoot":true,"runAsUser":100,"runAsGroup":101,"seccompProfile":{"type":"RuntimeDefault"}},"containers":[{"name":"prometheus-standin","image":"curlimages/curl@sha256:d9b4541e214bcd85196d6e92e2753ac6d0ea699f0af5741f8c6cccbfcf00ef4b","command":["curl","-sS","-m","5","-o","/dev/null","-w","%{http_code}\n","http://catalog.bookstore.svc.cluster.local/metrics"],"resources":{"requests":{"cpu":"10m","memory":"16Mi"},"limits":{"memory":"32Mi"}},"securityContext":{"allowPrivilegeEscalation":false,"readOnlyRootFilesystem":true,"capabilities":{"drop":["ALL"]}}}]}}'
kubectl run grafana-standin -n monitoring --labels=app.kubernetes.io/name=grafana \
  --rm -i --restart=Never --image=curlimages/curl@sha256:d9b4541e214bcd85196d6e92e2753ac6d0ea699f0af5741f8c6cccbfcf00ef4b \
  --overrides='{"spec":{"serviceAccountName":"standin","automountServiceAccountToken":false,"securityContext":{"runAsNonRoot":true,"runAsUser":100,"runAsGroup":101,"seccompProfile":{"type":"RuntimeDefault"}},"containers":[{"name":"grafana-standin","image":"curlimages/curl@sha256:d9b4541e214bcd85196d6e92e2753ac6d0ea699f0af5741f8c6cccbfcf00ef4b","command":["curl","-sS","-m","5","-o","/dev/null","-w","%{http_code}\n","http://catalog.bookstore.svc.cluster.local/metrics"],"resources":{"requests":{"cpu":"10m","memory":"16Mi"},"limits":{"memory":"32Mi"}},"securityContext":{"allowPrivilegeEscalation":false,"readOnlyRootFilesystem":true,"capabilities":{"drop":["ALL"]}}}]}}'
```

<!-- gate: output -->
```
200
```

The labelled stand-in gets `200`. The other is refused although it sits in the
same namespace. That is what the single `from` entry does. Two list items
would have admitted both pods.

<!-- gate: output -->
```
000
curl: (28) Connection timed out after 5002 milliseconds
```

Run the same probe again:

<!-- gate: output -->
```
curl: (28) Connection timed out after 5001 milliseconds
```

Exit code 28 is curl's timeout, and it is the result the policy should give. The
Bookstore's default-deny ingress has no rule that admits pods in `probe`, so the
connection is dropped and never answered.

Rule 4 still admits storefront to the same port, for the API. A NetworkPolicy
matches pods and ports, never URL paths, so storefront reads the same endpoint:

```sh
kubectl -n bookstore exec deploy/storefront -- wget -q -O - http://catalog/metrics
```

<!-- gate: output -->
```
# HELP go_info Information about the Go environment.
# TYPE go_info gauge
go_info{version="go1.26.10"} 1
```

That is the residual exposure, and the lock does not close it. The fix is a
metrics port that only Prometheus can reach, or a layer-7 policy that matches
the path. This chapter builds neither: catalog serves its metrics on the same
port as its API, so the lock above is the only control on that port.

**The public route.** No Ingress or Gateway rule may send `/metrics` to the
app, and the edge the guide builds keeps that rule. Check it against the
manifests, not against memory. The Ingress in
[02.04](../02-networking/04-ingress.md) has three `Prefix` paths: `/api/books`
to catalog, `/api/orders` to orders and `/` to storefront. Its optional
Traefik Middleware rewrites `^/api/(books|orders)(.*)` to `/$1$2`, so the
output always starts with `/books` or `/orders` and no input can produce
`/metrics`. Without the Middleware the path reaches catalog unchanged, as
`/api/books/metrics`. The Gateway in [02.05](../02-networking/05-gateway-api.md)
rewrites the prefix `/api/books` to `/books`, which gives the same result. A
request for `/metrics` on the public host matches only the `/` path, so it
reaches storefront, which serves its page. Neither rewrite lands on a route
catalog has: it answers `GET /metrics` at the root and `GET /books` as an exact
path ([Go `ServeMux` patterns](https://pkg.go.dev/net/http#hdr-Patterns-ServeMux)),
so `/books/metrics` and `/api/books/metrics` are both not found.

No Traefik ran on the lab cluster for this chapter, so no request went through
the edge. The edge half above is read from the manifests. The catalog half
ran: the lab sent the three paths below to a build of `app/catalog` on a
workstation, which serves the same routes as the Pod. On your cluster, send
the same paths to the Service through a port-forward:

```sh
kubectl -n bookstore port-forward svc/catalog 18080:80 &
sleep 3   # the port-forward needs a moment before it listens
for p in /metrics /books/metrics /api/books/metrics; do
  curl -s -o /dev/null -w "%{http_code} $p\n" "http://localhost:18080$p"
done
kill $!   # this port-forward only; the two from step 2 keep running
```

<!-- gate: output -->
```
200 /metrics
404 /books/metrics
404 /api/books/metrics
```

Only the first path is the real endpoint, and the edge has no way to produce
it. The change that would break that is a rewrite that drops `/books`, such as
a `stripPrefix` of `/api/books`, which turns `/api/books/metrics` into
`/metrics`. Repeat the loop after any change to a route or a Middleware, and
request `/metrics` through the public host as well, to confirm that the edge
answers with storefront's page and not with the metrics body.

[09.01](../09-end-to-end-bookstore/01-bookstore-end-to-end.md) measured the
edge half. With Traefik and the rewrite running on a runner, `/metrics` on the
public host returned storefront's page with no `go_info` line, and
`/api/books/metrics` and `/api/orders/metrics` both returned 404.

### 5. Query the Bookstore with PromQL

Generate traffic from storefront, the one caller the policy admits. catalog is
distroless (no shell), so the load cannot run inside it. Storefront's image has
a shell and BusyBox `wget`:

```sh
kubectl -n bookstore exec deploy/storefront -- \
  sh -c 'for i in $(seq 1 200); do wget -q -O /dev/null http://catalog/books; done; echo done'
sleep 30   # two scrapes, so that Prometheus has read the counters
```

<!-- gate: output -->
```
done
```

`-q` hides failed requests, so check the counters rather than the loop's count.
Then query (Prometheus UI → Graph, or `/api/v1/query`). A throwaway pod would be
refused by the same policy, which is the point of the lock.

The RED queries (these work against the metrics catalog already exports):

```promql
# Rate — requests/sec to the books handler, per pod, last 5m
sum(rate(http_requests_total{handler="books"}[5m])) by (pod)

# Errors — 5xx ratio across catalog (the SLO-style symptom signal)
sum(rate(http_requests_total{handler!="metrics",code=~"5.."}[5m]))
  / sum(rate(http_requests_total{handler!="metrics"}[5m]))

# Duration — p95 latency from the histogram (the standard quantile pattern)
histogram_quantile(0.95,
  sum by (le) (rate(http_request_duration_seconds_bucket{handler="books"}[5m])))
```

In Grafana, the bundled "Kubernetes / Compute Resources" dashboards already
work (kube-state-metrics + node-exporter feed them); build a Bookstore RED
dashboard from the three queries above (one panel each).

### 6. Alert on catalog's error rate: a PrometheusRule

New file
[`examples/bookstore/raw-manifests/81-prometheusrule.yaml`](../examples/bookstore/raw-manifests/81-prometheusrule.yaml)
(one rule shown; the file has three: high error rate, high p95, absent):

```yaml
apiVersion: monitoring.coreos.com/v1
kind: PrometheusRule
metadata:
  name: bookstore-catalog-rules
  namespace: bookstore
  labels:
    app: catalog
    release: kube-prometheus-stack   # MUST match Prometheus's ruleSelector
spec:
  groups:
    - name: bookstore-catalog.rules
      rules:
        - alert: CatalogHighErrorRate
          expr: |
            (sum(rate(http_requests_total{handler!="metrics",code=~"5.."}[5m]))
             / sum(rate(http_requests_total{handler!="metrics"}[5m]))) > 0.05
          for: 10m
          labels: { severity: warning, service: catalog }
          annotations:
            summary: "catalog 5xx error ratio above 5%"
```

```sh
kubectl apply -f examples/bookstore/raw-manifests/81-prometheusrule.yaml
# Prometheus UI -> Alerts: the 3 rules appear (Inactive until the expr trips,
# then Pending for `for:` 10m, then Firing -> Alertmanager).
```

On the runner Prometheus loaded all three rules from the PrometheusRule. The
API reports each one healthy and not firing, as it should while catalog serves
no errors:

The Operator needs about a minute to hand a new rule to Prometheus:

```sh
sleep 90
curl -s 'localhost:9090/api/v1/rules' \
  | jq -r '.data.groups[] | select(.name=="bookstore-catalog.rules") | .rules[] | [.name, .state, .health] | @tsv'
```

<!-- gate: output -->
```
CatalogHighErrorRate    inactive    ok
CatalogHighLatencyP95   inactive    ok
CatalogAbsent   inactive    ok
```

`for: 10m` means the condition must hold continuously for 10 minutes before
firing: this is what stops a momentary blip from paging anyone. The
thresholds here are illustrative; [ch.05](05-reliability-and-disruptions.md)
derives them from an actual SLO and error budget.

**Check your work.** From the repository root, `make lab-check CH=06.01` tells
you which points of this lab are done and which are not yet.
It covers steps 1 to 6. Step 7 and after are a separate lab.

### 7. Send the samples to a backend that wants a password

**Run it with its script.** The blocks in sections 7 to 11 show what
[labs/06-01-remote-write.sh](../examples/security-lab/labs/06-01-remote-write.sh)
runs, so do not paste them as they stand.
From the root of the repository:
`bash full-guide/examples/security-lab/labs/06-01-remote-write.sh`.
It needs a `kind-` context on a cluster you can throw away.

This section is a separate lab, not the Bookstore, and it is marked
script-only: the chapter shows commands and output, and the manifests are in
the lab script, [labs/06-01-remote-write.sh][rw-script]. The steps are 17a to
17j of the lab transcript, [evidence/06-01.txt][rw-evidence], whose header
names the run and the versions. Run it only against a kind cluster you can
throw away. It refuses any other kubectl context and any remote Docker
engine, and it needs kubectl, jq, openssl, awk and docker.

- **What it creates.** One namespace, `p06-01-rw`, labelled `restricted` for
  enforce, warn and audit, with a default-deny NetworkPolicy and explicit
  allows for DNS and for each connection the lab needs. It runs plain
  Prometheus v3.16.0, not the chapter's stack, a stand-in catalog (a short
  Python program that serves `/metrics` with 20 routes, 3 status codes and a
  histogram) and a curl client Pod. Every image is pinned by digest in the
  script.
- **The receiver.** VictoriaMetrics v1.158.0, the version 13.09 pins. It
  stands in for a managed endpoint: HTTPS with a self-signed certificate and
  Basic auth. It is one process, not a managed service, so its limits and
  status codes are its own. No request reached a cloud account.
- **Footprint.** The four Pods used 119 MiB together, and the node
  container used 747.1 MiB (step 17i).
- **Lab-only settings.** The certificate is self-signed and lasts one day. The
  passwords are random, made at run time and never printed. Do not reuse
  either outside a lab.

Step 17a creates the namespace, then the certificate and the Secrets. The
password is generated at run time, and the lab prints only its length:

```bash
kubectl apply -f namespace.yaml -f netpol.yaml
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 1 \
  -subj "/CN=victoriametrics" -addext "subjectAltName=DNS:victoriametrics,DNS:victoriametrics.p06-01-rw.svc" \
  -keyout tls.key -out tls.crt 2>/dev/null
PW=$(openssl rand -hex 16)
echo "password length: ${#PW} characters, generated at run time, not printed"
```

<!-- gate: output -->
```
namespace/p06-01-rw created
networkpolicy.networking.k8s.io/default-deny created
```

<!-- gate: output -->
```
password length: 32 characters, generated at run time, not printed
```

Prometheus reads its password and the CA certificate from `rw-credentials`,
and the receiver reads its password and certificate from
`receiver-credentials` and `receiver-tls`:

```bash
kubectl -n p06-01-rw create secret tls receiver-tls --cert=tls.crt --key=tls.key
kubectl -n p06-01-rw create secret generic receiver-credentials --from-literal=password="$PW"
kubectl -n p06-01-rw create secret generic rw-credentials --from-literal=password="$PW" --from-file=ca.crt=tls.crt
```

<!-- gate: output -->
```
secret/receiver-tls created
secret/receiver-credentials created
secret/rw-credentials created
```

Step 17b starts the receiver with HTTPS and Basic auth. The password comes from
a file, `file:///auth/password`, not from the flag's value. The flag help says
the value can come from a file. The source, [lib/flagutil/password.go][vm-password]
at v1.158.0, re-reads the file at most every two seconds and keeps the previous
value if a re-read fails; the flag help does not say that. Section 11 depends on
it:

```bash
kubectl exec -n p06-01-rw deploy/victoriametrics -- /victoria-metrics-prod -version
kubectl get deploy victoriametrics -n p06-01-rw -o jsonpath='{range .spec.template.spec.containers[0].args[*]}{@}{"\n"}{end}'
kubectl exec -n p06-01-rw deploy/victoriametrics -- /victoria-metrics-prod -help 2>&1 | grep -A2 -- '-httpAuth.password '
```

<!-- gate: output -->
```
victoria-metrics-20261204-140607-tags-v1.158.0-0-g6d5ff24883
# ...
-tls
-tlsCertFile=/tls/tls.crt
-tlsKeyFile=/tls/tls.key
-httpAuth.username=lab
-httpAuth.password=file:///auth/password
  -httpAuth.password value
        Password for HTTP server's Basic Auth. The authentication is disabled if -httpAuth.username is empty
        Flag value can be read from the given file when using -httpAuth.password=file:///abs/path/to/file or -httpAuth.password=file://./relative/path/to/file.
```

The receiver refuses a query with no credentials or a wrong password. It
answers `/health` with no credentials, and it refuses a write with none. The
`vq` helper runs curl in the `client` Pod with the right password:

```bash
vq() { kubectl exec -n p06-01-rw client -- sh -c 'curl -sSG --cacert /creds/ca.crt -u "lab:$(cat /creds/password)" "https://victoriametrics:8428$0" --data-urlencode "query=$1" ${2:+--data-urlencode "time=$2"}' "$1" "$2" "$3"; }
for t in "no credentials:" "wrong password:-u lab:wrong" "right password:-u lab:\$(cat /creds/password)"; do
  label=${t%%:*}; opt=${t#*:}
  code=$(kubectl exec -n p06-01-rw client -- sh -c "curl -s -o /dev/null -w '%{http_code}' --cacert /creds/ca.crt $opt https://victoriametrics:8428/api/v1/query?query=1")
  echo "/api/v1/query, $label HTTP $code"
done
kubectl exec -n p06-01-rw client -- curl -s -o /dev/null -w '/health, no credentials: HTTP %{http_code}\n' --cacert /creds/ca.crt https://victoriametrics:8428/health
kubectl exec -n p06-01-rw client -- curl -s -o /dev/null -w '/api/v1/write, no credentials: HTTP %{http_code}\n' --cacert /creds/ca.crt -X POST https://victoriametrics:8428/api/v1/write
```

<!-- gate: output -->
```
/api/v1/query, no credentials HTTP 401
/api/v1/query, wrong password HTTP 401
/api/v1/query, right password HTTP 200
/health, no credentials: HTTP 200
/api/v1/write, no credentials: HTTP 401
```

The positive control is the third line: the same request with the right
password gets 200, so the two 401s mean something. Step 17c points Prometheus
at the receiver. This is a fragment of `prometheus.yml`, so it has no `kind:`.
`basic_auth.password_file` reads the password from a mounted file, and
`tls_config.ca_file` pins the lab's certificate:

```yaml
remote_write:
  - url: https://victoriametrics:8428/api/v1/write
    name: standin
    basic_auth:
      username: lab
      password_file: /creds/password
    tls_config:
      ca_file: /creds/ca.crt
    queue_config:
      capacity: 5000
      max_samples_per_send: 1000
      max_shards: 10
      min_shards: 1
      batch_send_deadline: 5s
```

The `queue_config` values are the lab's own. [13.09 section 8g][c-1309-8g]
explains them and lists the defaults.

The three Deployments run as UID 65534, with their
ServiceAccount token unmounted and a read-only root filesystem. That is the
baseline in [Pods](../01-core-workloads/01-pods.md#baseline). The last field
is the start of each image's digest:

```bash
kubectl get deploy -n p06-01-rw -o json | jq -c '.items[] | .spec.template.spec | {sa: .serviceAccountName, automount: .automountServiceAccountToken, user: .securityContext.runAsUser, ro: .containers[0].securityContext.readOnlyRootFilesystem, image: (.containers[0].image | split("@")[1][:19])}'
```

<!-- gate: output -->
```
{"sa":"catalog","automount":false,"user":65534,"ro":true,"image":"sha256:fc403c2c50f4"}
{"sa":"prometheus","automount":false,"user":65534,"ro":true,"image":"sha256:933205452322"}
{"sa":"victoriametrics","automount":false,"user":65534,"ro":true,"image":"sha256:ba4d76cc1259"}
```

Step 17c then reads `up` back through the receiver. `pq` asks Prometheus
and `pqn` formats the number. `wait_for SECONDS 'COMMAND'` is the script's
polling helper: it runs the command every 3 seconds until it succeeds:

```bash
wait_for() { local limit=$1 t0=$SECONDS; until eval "$2" >/dev/null 2>&1; do [ $((SECONDS-t0)) -ge "$limit" ] && return 1; sleep 3; done; }
pq() { kubectl exec -n p06-01-rw deploy/prometheus -c prometheus -- wget -qO- "http://localhost:9090/api/v1/query?query=$(jq -rn --arg q "$1" '$q|@uri')${2:+&time=$2}" | jq -r '.data.result[0].value[1] // "0"'; }
pqn() { pq "$1" | awk -v f="${2:-%.1f}" '{printf f, $1}'; }
wait_for 180 'vq /api/v1/query "up{job=\"catalog\"}" | jq -e ".data.result | length > 0"' && echo "the receiver answers an authenticated query for up{job=\"catalog\"}"
vq /api/v1/query 'up{job="catalog"}' | jq -c '.data.result[] | {job: .metric.job, cluster: .metric.cluster, up: .value[1]}'
```

<!-- gate: output -->
```
the receiver answers an authenticated query for up{job="catalog"}
{"job":"catalog","cluster":"p06-01-lab","up":"1"}
```

A managed endpoint takes the same shape, an HTTPS URL plus a credential, but
the credential differs by vendor, and this lab tests none of them. The
Prometheus remote write specification calls authentication a transport-layer
concern and expects senders and receivers to support the usual choices, Basic
auth among them ([spec][rw-spec]). Keep the password in a mounted Secret,
never in the config. A password in the config would sit in a ConfigMap, and
anyone with read access to it can open it. A mounted Secret volume file is
replaced after the Secret changes ([03.02][c-0302] covers the kubelet sync, and
that a `subPath` mount does not update), and section 11 tests that.

### 8. Measure what you send: series, samples per second, bytes, WAL

Step 17d defines a shell function, `snap`, that reads each number from
Prometheus's own metrics, then waits 100 seconds so the rates settle and
calls it:

```bash
snap() {
  printf 'series in the Prometheus head          %s\n' "$(pqn prometheus_tsdb_head_series '%.0f')"
  printf 'series of the catalog job              %s\n' "$(pqn 'count({job="catalog"})' '%.0f')"
  printf 'samples appended per second            %s\n' "$(pqn 'rate(prometheus_tsdb_head_samples_appended_total[1m])')"
  printf 'samples sent per second (attempts)     %s\n' "$(pqn 'sum(rate(prometheus_remote_storage_samples_total[1m]))')"
  printf 'samples failed per second              %s\n' "$(pqn 'sum(rate(prometheus_remote_storage_samples_failed_total[1m]))')"
  printf 'bytes sent per second (compressed)     %s\n' "$(pqn 'sum(rate(prometheus_remote_storage_bytes_total[1m]))' '%.0f')"
  printf 'bytes per sample sent                  %s\n' "$(pqn 'sum(rate(prometheus_remote_storage_bytes_total[1m]))/sum(rate(prometheus_remote_storage_samples_total[1m]))' '%.2f')"
  printf 'requests per second                    %s\n' "$(pqn 'sum(rate(prometheus_remote_storage_sent_batch_duration_seconds_count[1m]))' '%.2f')"
  printf 'average request duration, ms           %s\n' "$(pqn '1000*sum(rate(prometheus_remote_storage_sent_batch_duration_seconds_sum[1m]))/sum(rate(prometheus_remote_storage_sent_batch_duration_seconds_count[1m]))')"
  printf 'shards in use (max 10)                 %s\n' "$(pqn 'sum(prometheus_remote_storage_shards)' '%.0f')"
  printf 'seconds behind the WAL                 %s\n' "$(pqn 'max(prometheus_remote_storage_highest_timestamp_in_seconds)-max(prometheus_remote_storage_queue_highest_sent_timestamp_seconds)' '%.0f')"
  printf 'WAL size on disk, bytes                %s\n' "$(pqn prometheus_tsdb_wal_storage_size_bytes '%.0f')"
  printf 'WAL growth, bytes per second           %s\n' "$(pqn 'deriv(prometheus_tsdb_wal_storage_size_bytes[1m])' '%.0f')"
  printf 'series in the receiver                 %s\n' "$(vq /api/v1/series/count | jq -r '.data[0]')"
}
sleep 100
snap
kubectl exec -n p06-01-rw deploy/prometheus -c prometheus -- du -sk /prometheus/wal
```

<!-- gate: output -->
```
series in the Prometheus head          1122
series of the catalog job              305
samples appended per second            74.8
samples sent per second (attempts)     74.8
samples failed per second              0.0
bytes sent per second (compressed)     1422
bytes per sample sent                  19.01
requests per second                    0.16
average request duration, ms           1.4
shards in use (max 10)                 1
seconds behind the WAL                 0
WAL size on disk, bytes                67604
WAL growth, bytes per second           367
series in the receiver                 1087
76  /prometheus/wal
```

The `du` line is in KiB, so 76 KiB on disk against the 67,604 bytes the gauge
reports. The check divides the series count by the 15 second scrape interval:

```bash
awk -v s="$HEAD1" -v a="$APP1" -v sent="$SENT1" 'BEGIN {printf "%d series / 15 s scrape interval = %.1f samples per second expected; appended %.1f, sent %.1f\n", s, s/15, a, sent}'
```

<!-- gate: output -->
```
1122 series / 15 s scrape interval = 74.8 samples per second expected; appended 74.8, sent 74.8
```

`HEAD1`, `APP1` and `SENT1` hold the three numbers from the table.

The request rate is low, 0.16 per second, about one request every 6 seconds.
At 75 samples per second a batch of 1000 never fills, so a batch is sent when
the `batch_send_deadline` of 5 seconds expires rather than when it fills. 5
seconds is also the default ([defaults][rw-cfg]). The receiver's series count
comes from its `/api/v1/series/count` and runs a little under the head's in
all three snapshots (1087 against 1122, 7119 against 7145, 7120 against
7146). The lab did not look into why.

Across the three snapshots (steps 17d, 17e and 17g) the wire form was 15.00 to
19.76 bytes per sample. The storage docs give 1 to 2 bytes per sample on disk
in blocks, so the two numbers measure different things: one is a compressed
request body with its labels, the other is the TSDB's block format
([storage][rw-storage]). The spread between snapshots is the series
mix, which changes how well a batch compresses; the lab did not test that.
Separately, the ratio reads low while sends are retried (see the note on
`samples_total` below). Memory use of the queues is in
[13.09 section 8g][c-1309-8g].

Step 17e adds a `user_id` label with 100 values to the request counter, as a
release would, then takes the same snapshot:

```bash
kubectl set env deploy/catalog -n p06-01-rw USERS=100
```

<!-- gate: output -->
```
series in the head             1122 ->   7145  x6.4
samples appended per second    74.8 ->  472.3  x6.3
bytes sent per second          1422 ->   7087  x5.0
WAL growth, bytes per second     367 ->   2720  x7.4
```

Every number grows with the series count, and the WAL grows the most. At 2720
bytes per second, two hours of WAL is about 19.6 MB (2720 x 7200 is
19,584,000 bytes). That is arithmetic from one snapshot, not a measurement,
and it is about 15% of one 128 MB WAL segment ([storage][rw-storage]).

`samples_total` counts attempts, not successes. In the v3.16.0 [queue
manager][rw-qm] it is incremented on every send attempt, retries included
(`recordBatchAttempt` runs inside each try), before the outcome is known.
Samples that were sent and accepted are `samples_total` minus
`samples_failed_total` minus `samples_retried_total`. The byte counter is
added once per batch, after the retries, so bytes per sample reads low while
retries are happening. Section 11 shows `samples_total` still rising while
every send fails.

Finding and containing such a label are in
[06.08][c-0608-find] and [06.08][c-0608-contain].
The queue defaults and the metric list are in [13.09 section 8g][c-1309-8g],
and the 90 second outage is in [13.09 section 8h][c-1309-8h]. Section 8g there
lists `samples_total` as "samples sent to remote storage", which paraphrases
the help string; as shown above, it counts attempts, retries included.

### 9. Price the same numbers in four billing units

Each vendor counts something different, so the same series can cost a
different amount in each place.

| Vendor | Billed unit | What the unit counts |
|---|---|---|
| AMP (Amazon Managed Service for Prometheus) | samples ingested per month | every sample, in volume tiers; the price list file lists the first 40 million at $0, and the pricing page calls it a Free Tier without giving a term |
| GMP (Google Cloud Managed Service for Prometheus) | samples ingested per month | every sample, in volume tiers; no free allotment |
| Grafana Cloud | active series, 95th percentile of the month | series with a data point in the last 20 minutes; billable series is the larger of active series and total DPM (data points per minute) divided by the 1 DPM included per series |
| Datadog | custom metrics, hourly count averaged over the month | each distinct metric name with its tag values |

A 15 second scrape is 4 data points per minute, so on Grafana Cloud each
series counts as 4 billable series at that interval.

Step 17f prices 100 replicas of the 305-series catalog job over a 30 day
month, at a 15 second scrape. The function is the arithmetic, with the dated
list prices inside it. Its arguments are the series per replica, the replica
count, the scrape interval, a label and the bytes per sample. `PER1` and
`BPS1_PER` are the catalog job's series count (305) and the bytes per sample
(19.01), read from Prometheus before the release. `PER2` (6,245) and
`BPS2_PER` (15.00) are the same two numbers after it:

```bash
price() {
  awk -v s="$1" -v n="$2" -v i="$3" -v label="$4" -v bps="$5" 'function tier(x, lo, hi, p) { return (x > lo ? ((x > hi ? hi : x) - lo) * p : 0) }
  BEGIN {
    series = s * n; sps = series / i; m = sps * 2592000
    amp = tier(m, 40e6, 2e9, 0.90/1e7) + tier(m, 2e9, 252e9, 0.35/1e7) + tier(m, 252e9, 1e15, 0.16/1e7)
    gcp = tier(m, 0, 50e9, 0.06/1e6) + tier(m, 50e9, 250e9, 0.048/1e6) + tier(m, 250e9, 500e9, 0.036/1e6) + tier(m, 500e9, 1e15, 0.024/1e6)
    dpm = series * (60 / i); bill = (dpm > series ? dpm : series)
    graf = bill / 1000 * 6.50
    dd = series / 100 * 5
    printf "%s: %d series, %.0f samples/s, %.2f billion samples per 30 days\n", label, series, sps, m/1e9
    printf "  %-40s $%9.0f\n", "Amazon Managed Prometheus, ingestion", amp
    printf "  %-40s $%9.0f\n", "Google Cloud Managed Prometheus", gcp
    printf "  %-40s $%9.0f\n", "Grafana Cloud Pro (" bill " billable series)", graf
    printf "  %-40s $%9.0f\n", "Datadog custom metrics", dd
    printf "  %-40s %10.0f GB\n", "sent over the network, compressed", m * bps / 1e9
  }'
}
price "$PER1" 100 15 "before the release, 100 replicas, 15 s scrape" "$BPS1_PER"
```

Before the release the replicas hold 30,500 series:

<!-- gate: output -->
```
before the release, 100 replicas, 15 s scrape: 30500 series, 2033 samples/s, 5.27 billion samples per 30 days
  Amazon Managed Prometheus, ingestion     $      291
  Google Cloud Managed Prometheus          $      316
  Grafana Cloud Pro (122000 billable series) $      793
  Datadog custom metrics                   $     1525
  sent over the network, compressed               100 GB
```

The same call with `$PER2` and `$BPS2_PER` prices the 15 second case after
the release. The replicas then hold 624,500 series, about 20 times as many:

<!-- gate: output -->
```
after the release, 100 replicas, 15 s scrape: 624500 series, 41633 samples/s, 107.91 billion samples per 30 days
  Amazon Managed Prometheus, ingestion     $     3883
  Google Cloud Managed Prometheus          $     5780
  Grafana Cloud Pro (2498000 billable series) $    16237
  Datadog custom metrics                   $    31225
  sent over the network, compressed              1619 GB
```

A third call prices a 60 second scrape before the release, with `$PER1`
and `$BPS1_PER` again:

<!-- gate: output -->
```
before the release, 100 replicas, 60 s scrape: 30500 series, 508 samples/s, 1.32 billion samples per 30 days
  Amazon Managed Prometheus, ingestion     $      115
  Google Cloud Managed Prometheus          $       79
  Grafana Cloud Pro (30500 billable series) $      198
  Datadog custom metrics                   $     1525
  sent over the network, compressed                25 GB
```

A 60 second scrape lowers the sample-priced bills and Grafana's billable
series. It leaves Datadog's bill alone. A label with many values is the larger
lever.

The arithmetic leaves out storage, queries, collectors and data transfer. The
lab sends 1619 GB after the release, and no transfer is priced. It also leaves
out Grafana's $19 monthly platform fee, which includes 10,000 series, and
Datadog's included allotments. Grafana Cloud applies volume discounts at
higher usage, which the flat $6.50 per 1,000 series does not model, so the
Grafana figures are upper bounds. Datadog also lists $0.10 per 100 ingested
custom metrics, which is not added. The lab assumes one series is one Datadog
custom metric: no source read says how Datadog counts a series from an
OpenMetrics check, so that line is an assumption. The AMP and GMP lines do
include their volume tiers.

Two more drivers matter to a platform engineer on a sample-billed backend. An
HA Prometheus pair sends every sample twice, so the sample-priced lines
multiply by the replica count unless the backend deduplicates (the dedup
labels are in [13.09 section 8e][c-1309-8e]). And the series count to price
includes the platform's own exporters: kube-state-metrics, node-exporter and
the kubelet add series per node before any application does. The lab prices
an application job only.

These are list prices read on 2026-12-21: AMP (US East, N. Virginia) from the
AWS price list file published 2026-10-14, GMP as listed with an effective date
of 2023-08-08, and Grafana Cloud and Datadog from their pricing pages that
day. Prices change, so treat these figures as the arithmetic of step 17f, not
a quote. The sources are in Further reading.

The scrape interval moves the sample-priced bills and Grafana's DPM term, but
not Datadog's. A label with many values moves all four. For cost, see
[06.06](06-capacity-and-cost.md). For node autoscaling and compute cost across
clouds, see [10.06][c-1006]. For the label rule, see [06.08][c-0608].

### 10. Send less: write_relabel_configs

Step 17g adds a `write_relabel_configs` rule to the `remote_write` block.
[13.09 section 8e][c-1309-8e] drops the `replica` label this way; here a
whole series is dropped. The rule drops every series with a non-empty
`user_id`, and it is applied to samples before they are sent:

```yaml
    write_relabel_configs:
      - source_labels: [user_id]
        regex: .+
        action: drop
```

The lab replaces the ConfigMap, waits for the new file to reach the Pod, and
reloads Prometheus with SIGHUP:

```bash
kubectl -n p06-01-rw create configmap prometheus-config --from-file=prometheus.yml --dry-run=client -o yaml | kubectl replace -f -
wait_for 240 'kubectl exec -n p06-01-rw deploy/prometheus -c prometheus -- grep -q user_id /etc/prometheus/prometheus.yml' && echo "the new file reached the Pod"
kubectl exec -n p06-01-rw deploy/prometheus -c prometheus -- kill -HUP 1
sleep 5
echo "config reload succeeded: $(pqn prometheus_config_last_reload_successful '%.0f')"
sleep 100
snap
```

<!-- gate: output -->
```
the new file reached the Pod
config reload succeeded: 1
series in the Prometheus head          7146
# ...
samples appended per second            472.4
samples sent per second (attempts)     72.4
# ...
WAL growth, bytes per second           2766
series in the receiver                 7120
```

<!-- gate: output -->
```
appended 472.4 samples/s locally, sent 72.4 samples/s to the receiver
```

Local appends stay at 472.4 samples per second, and the sent rate falls to
72.4. The WAL still grows at 2766 bytes per second, because the rule changes
what is sent, not what is stored. The series already sent stay in the
receiver, which still holds 7120. On Grafana Cloud a series stops counting
when it has had no data point for 20 minutes, so a bill falls only after that
window passes. Relabelling at scrape time is different: a
`metric_relabel_configs` rule drops the series before storage, so the local
copy goes too ([06.08][c-0608-contain]).
Dropping at the application is cheaper still, because nothing is stored or
sent.

### 11. Deliberate: the receiver's password changes under you

This failure is on purpose. Step 17h generates a second password, `NEW`,
replaces the receiver's Secret with it, and leaves Prometheus with the old
one. It records the counters first, then waits for the first failed send:

```bash
NEW=$(openssl rand -hex 16)
T0=$SECONDS
echo "samples failed so far: $(pqn 'sum(prometheus_remote_storage_samples_failed_total)' '%.0f'), retried: $(pqn 'sum(prometheus_remote_storage_samples_retried_total)' '%.0f')"
kubectl -n p06-01-rw create secret generic receiver-credentials --from-literal=password="$NEW" --dry-run=client -o yaml | kubectl replace -f -
wait_for 240 '[ "$(pqn "sum(prometheus_remote_storage_samples_failed_total)" "%.0f")" -gt 0 ]' && echo "sends started failing after $((SECONDS-T0)) s"
sleep 60
echo "samples failed: $(pqn 'sum(prometheus_remote_storage_samples_failed_total)' '%.0f'), retried: $(pqn 'sum(prometheus_remote_storage_samples_retried_total)' '%.0f')"
echo "samples sent per second: $(pqn 'sum(rate(prometheus_remote_storage_samples_total[1m]))' '%.1f'), of which failed: $(pqn 'sum(rate(prometheus_remote_storage_samples_failed_total[1m]))' '%.1f')"
echo "samples appended locally in the last minute: $(pqn 'rate(prometheus_tsdb_head_samples_appended_total[1m])' '%.1f') per second"
kubectl logs -n p06-01-rw deploy/prometheus -c prometheus | grep 'non-recoverable error' | tail -1 | sed -E 's/^time=[^ ]+ //; s/url=[^ ]+ //'
```

<!-- gate: output -->
```
samples failed so far: 0, retried: 0
secret/receiver-credentials replaced
sends started failing after 35 s
samples failed: 5430, retried: 0
samples sent per second: 72.4, of which failed: 72.4
samples appended locally in the last minute: 472.4 per second
level=ERROR source=queue_manager.go:2042 msg="non-recoverable error" component=remote remote_name=standin failedSampleCount=841 failedHistogramCount=0 failedExemplarCount=0 err="server returned HTTP status 401 Unauthorized: \n"
```

Sends began to fail 35 s after the replace command started. A mounted Secret
changes only after the kubelet passes the update on, which can take the
kubelet sync period plus a cache delay
([Secrets][k8s-secret]; [03.02][c-0302] covers the sync), so expect the time
to vary. Prometheus kept
appending locally at 472.4 samples per second throughout, and sent 72.4 per
second, all of them failing.

The failed samples were not retried: `retried: 0`. Spec 1.0 says a sender must
not retry a 4xx other than a 429, which it may retry ([spec][rw-spec]). A 401
is a 4xx, so the WAL does not cover it. A 5xx or a network error is
different: it is recoverable, so it is retried while the samples are still in
the WAL. [13.09 section 8h][c-1309-8h] runs a connection failure for 90
seconds (the receiver scaled to zero), not a 5xx.

Two alerts are needed, because the two failures look different. A rejected
credential such as this 401 raises `samples_failed_total` and leaves the lag at
0: in the v3.16.0 [queue manager][rw-qm] the highest-sent timestamp is set
after the retry loop whether or not the send failed. An outage raises
`samples_retried_total` and the lag, and leaves `samples_failed_total` at 0.
So alert on the failed rate for non-retryable errors, not on `samples_total`,
which counts attempts (section 8). And alert on the lag,
`prometheus_remote_storage_highest_timestamp_in_seconds` minus
`prometheus_remote_storage_queue_highest_sent_timestamp_seconds`, and on
`samples_retried_total`, for outages. The mixin rules in [13.09 section
8g][c-1309-8g] show the failed-share alert, and [13.09 section
8h][c-1309-8h] reads the `PrometheusRemoteWriteBehind` lag rule, which is the
one that sees an outage. The lab ran only the 401 case, so the lag rule is
cited here and not run.

Step 17h then replaces the second Secret, `rw-credentials`, which Prometheus
reads, with the new password. Run it in the directory that holds `tls.crt`.
The failed counter stops rising once the file reaches the Pod:

```bash
kubectl -n p06-01-rw create secret generic rw-credentials --from-literal=password="$NEW" --from-file=ca.crt=tls.crt --dry-run=client -o yaml | kubectl replace -f -
wait_for 240 'a=$(pqn "sum(prometheus_remote_storage_samples_failed_total)" "%.0f"); sleep 20; b=$(pqn "sum(prometheus_remote_storage_samples_failed_total)" "%.0f"); [ "$a" = "$b" ]' && echo "the failed counter stopped rising, after the Secret reached the Pod"
sleep 45
echo "samples sent per second: $(pqn 'sum(rate(prometheus_remote_storage_samples_total[1m]))' '%.1f'), of which failed: $(pqn 'sum(rate(prometheus_remote_storage_samples_failed_total[1m]))' '%.1f')"
```

<!-- gate: output -->
```
secret/rw-credentials replaced
the failed counter stopped rising, after the Secret reached the Pod
samples sent per second: 72.4, of which failed: 0.0
```

The data that failed in between is gone from the receiver. The lab counts the
`up{job="catalog"}` samples in both places over the same 237 second window.
Prometheus holds 16 and the receiver holds 8, so 8 samples never arrived,
about 120 seconds at a 15 second scrape:

<!-- gate: output -->
```
up{job="catalog"} samples over the last 237 s: Prometheus holds 16, the receiver holds 8
missing from the receiver: 8 samples, about 120 s of data at a 15 s scrape interval
```

The four Pods used 119 MiB together, and the node container 747.1 MiB (step
17i). Step 17j removes the namespace:

<!-- gate: output -->
```
the four Pods together: 119 MiB
node container: 747.1MiB / 15.61GiB memory, 9.84% cpu
```

```bash
kubectl delete ns p06-01-rw --wait=true --timeout=180s
```

<!-- gate: output -->
```
namespace "p06-01-rw" deleted
Error from server (NotFound): namespaces "p06-01-rw" not found
```

## Cited, not run

The lab did not run these. Each claim here is cited and not shown.

- **A managed endpoint of any vendor.** No account was used, so no request
  reached Amazon Managed Service for Prometheus, Google Cloud Managed Service
  for Prometheus, Grafana Cloud or Datadog. The pricing in section 9 is
  list-price arithmetic, not a bill. The sources are the AWS
  [price list file][p-amp-json], the Google [pricing page][p-gcp], the
  Grafana [metrics invoice page][p-graf] and the Datadog
  [list prices][p-dd] and [custom metrics page][p-ddcm].
- **Each vendor's authentication.** None of these was run. For AMP, Prometheus
  v3.16.0 has a `sigv4` block in `remote_write` (the [configuration
  reference][rw-cfg]), and the AWS guide to
  [ingestion from an existing Prometheus server][p-amp-ingest] sets up
  `sigv4` and an IAM role for it. Google's [managed collection][p-gmp-setup]
  scrapes with `PodMonitoring` resources and takes its credentials from the
  node's service account on GKE. The Datadog Agent collects Prometheus
  metrics with its [OpenMetrics check][p-dd-om], and Datadog treats those
  metrics as custom metrics. How Datadog maps one Prometheus series to billed
  custom metrics is not sourced, and section 9 labels it as an assumption.
  The [remote write specification][rw-spec] treats authentication as a
  transport-layer concern.
- **A 5xx or 429 response with retries.** The lab runs the 401 case only. A
  5xx or 429 response is not run. [13.09 section 8h][c-1309-8h] runs a
  connection failure (the receiver scaled to zero), which Prometheus also
  treats as recoverable; the 5xx and 429 rules are cited from the
  [spec][rw-spec] and `client.go` in v3.16.0. The 429 path and
  `retry_on_http_429` are in the [v3.16.0 configuration
  reference][rw-cfg] (the `queue_config` section).
- **Remote write 2.0 and native histograms.** `protobuf_message` is in the
  [configuration reference][rw-cfg]. AMP counts a populated native histogram
  bucket as 0.25 sample ([AMP pricing page][p-amp]).
- **The full kube-prometheus-stack as the sender.** The lab uses plain
  Prometheus so it fits a small machine. The stack's own install is in steps 1
  to 16 of the transcript, and sections 1 to 6 of this chapter use it.
- **The receiver's own rejection counter.** Step 17h reads Prometheus's side
  only: `samples_failed_total`, `retried: 0` and the 401 log line. The
  receiver's `/metrics` counter for rejected requests was not read.

## How it works under the hood

- **Pull, not push.** Prometheus *scrapes*: it issues an HTTP `GET /metrics`
  to each target every `scrape_interval` and parses the text exposition
  format (`name{labels} value [timestamp]`, `# HELP`, `# TYPE`). Pull means
  Prometheus controls the load and target discovery, and a target being
  unreachable is itself a signal (`up == 0`). The Bookstore's
  `promhttp.Handler()` is the exposition endpoint; the client library tracks
  counters/histograms in memory and renders them on each scrape.
- **Service discovery, not a static list.** In Kubernetes, Prometheus uses
  the `kubernetes_sd` discovery role to enumerate Pods/Services/Endpoints
  from the API server and relabels them into targets. The **Prometheus
  Operator** sits on top: it watches `ServiceMonitor`/`PodMonitor`/
  `PrometheusRule` objects and **generates** the scrape and rule config, then
  triggers a Prometheus config reload. You manage Kubernetes objects; the
  Operator manages `prometheus.yml`. That is why adding a target is `kubectl
  apply` of a ServiceMonitor, never editing a config file.
- **The TSDB.** Samples append to a per-series in-memory head block, flushed
  to immutable on-disk blocks (default 2h) with a WAL for crash recovery;
  old blocks are compacted and expire at the retention horizon (default 15d).
  Prometheus is **not** long-term storage; that is Thanos/Cortex/Mimir.
  Each unique label-set is its own series.
- **Remote write reads the WAL.** Each remote write destination runs a queue
  that reads from the write-ahead log and feeds one in-memory queue per shard.
  When one shard's queue fills, reading the WAL stops for every shard. A send
  that fails with a 5xx or a network error is retried while the samples are
  still in the WAL ([13.09 section 8h][c-1309-8h] runs a connection
  failure). A 4xx is not retried (section 11).
- **PromQL evaluates over the series.** `rate()` needs a **counter** (the
  client library guarantees monotonicity; `rate` corrects for counter
  resets/restarts). A **histogram** is exposed as cumulative `_bucket{le=...}`
  series plus `_sum`/`_count`; `histogram_quantile(0.95, sum by (le) (rate(
  ..._bucket[5m])))` interpolates the p95 from the bucket rates. This is why
  the app exports a histogram, not a single latency gauge; quantiles must be
  computed from the distribution, and cannot be averaged across pods.
- **Rules and Alertmanager.** Prometheus evaluates each rule group on an
  interval. A *recording rule* precomputes an expensive expression into a new
  series; an *alerting rule* whose `expr` is non-empty for its `for:`
  duration becomes a firing alert sent to **Alertmanager**, which
  deduplicates, groups, silences, and routes (pager/Slack/email).
  Alertmanager does the routing; Prometheus only decides *what* is firing.
- **Cardinality is the failure mode.** Series count = product of every
  label's distinct values. A label with unbounded values (user ID, full
  URL, request UUID) multiplies series without limit and OOMs Prometheus.
  The Bookstore deliberately labels by **bounded** dimensions (`handler`,
  `code`): never the book ID or a raw path. High cardinality is the number
  one way people take Prometheus down. Managed backends bill the same count:
  [section 9](#9-price-the-same-numbers-in-four-billing-units).

## Production notes

> **In production:** keep the two planes separate and do not skip either.
> `metrics-server` (or a cloud equivalent) is mandatory for `kubectl top` and
> any **HPA** Resource metric ([ch.04](04-autoscaling.md)); Prometheus (or a
> managed equivalent) is mandatory for SLOs and alerting. Removing
> metrics-server silently breaks autoscaling; relying on it for monitoring
> gives you no history at all.

> **In production:** instrument with **RED** for every request service and
> **USE** for every resource, and alert on **symptoms** (error ratio,
> latency, SLO burn) not **causes** (CPU high). A CPU alert pages you when
> nothing is wrong and stays silent when the app is broken but cheap. The
> Bookstore's `81-prometheusrule.yaml` alerts on error ratio and p95: the
> things a user feels.

> **In production:** managed offerings change the *operator/scaler* you run,
> not the model. **EKS**: Amazon Managed Service for Prometheus + the
> CloudWatch agent / ADOT collector; **GKE**: Google Cloud Managed Service
> for Prometheus (PromQL is unchanged, but managed collection scrapes with
> PodMonitoring, so ServiceMonitors must be converted unless you
> self-deploy collection);
> **AKS**: Azure Monitor managed Prometheus + Managed Grafana. They all
> ingest the same exposition format; your app instrumentation and PromQL are
> portable; the install and long-term storage differ, and GKE managed
> collection also needs its scrape config converted.

> **In production:** choose a backend by the unit it bills, and price it before
> the first deploy. Amazon and Google managed Prometheus bill samples, Grafana
> Cloud bills active series on a 95th percentile, and Datadog bills custom
> metrics. Work out series per replica, times replicas, at your scrape
> interval, then price that in each unit.
> [Section 9](#9-price-the-same-numbers-in-four-billing-units) does it for one
> example.

> **In production:** put **retention and long-term storage** in the design
> from day one. Local Prometheus retention is days; for months/years and HA,
> send the samples to Thanos/Cortex/Mimir (or the managed equivalents) with
> `remote_write`. Size Prometheus by **active series** and watch
> `prometheus_tsdb_head_series`; guard cardinality with
> `metric_relabel_configs` that drop dangerous labels.

> **In production:** scrape kube-state-metrics and node-exporter, not just
> apps. Most "why did the Pod restart / why was it evicted / is the node
> saturated" questions are answered by `kube_*` and `node_*` series, not
> application metrics; they are the USE half of the picture.

## Quick Reference

```sh
kubectl top nodes ; kubectl top pods -n bookstore        # metrics-server plane
kubectl get servicemonitor,prometheusrule -n bookstore   # Operator CRDs
kubectl -n monitoring port-forward svc/kube-prometheus-stack-prometheus 9090:9090
kubectl -n monitoring port-forward svc/kube-prometheus-stack-grafana   3000:80
# Prometheus UI: Status->Targets (is catalog UP?), Alerts (rule state)
```

```promql
sum(rate(http_requests_total{handler="books"}[5m]))                     # Rate
sum(rate(http_requests_total{code=~"5.."}[5m])) / sum(rate(http_requests_total[5m]))  # Errors
histogram_quantile(0.95, sum by (le) (rate(http_request_duration_seconds_bucket[5m]))) # Duration
up{job="catalog"}                                                       # is it scraped?
# Samples written to the local TSDB per second
rate(prometheus_tsdb_head_samples_appended_total[1m])
# Failed sends per second: catches a rejected credential; an outage shows as lag and retries
sum(rate(prometheus_remote_storage_samples_failed_total[1m]))
# Bytes per sample on the wire (drifts while sends are being retried)
sum(rate(prometheus_remote_storage_bytes_total[1m]))/sum(rate(prometheus_remote_storage_samples_total[1m]))
```

The last send error, with the URL and timestamp removed:

```sh
kubectl logs -n p06-01-rw deploy/prometheus -c prometheus | grep 'non-recoverable error' | tail -1 | sed -E 's/^time=[^ ]+ //; s/url=[^ ]+ //'
```

Minimal ServiceMonitor + alerting rule skeleton:

```yaml
apiVersion: monitoring.coreos.com/v1
kind: ServiceMonitor
metadata: { name: x, namespace: ns, labels: { release: kube-prometheus-stack } }
spec:
  selector: { matchLabels: { app: x } }
  endpoints: [{ port: http, path: /metrics, interval: 15s }]
---
apiVersion: monitoring.coreos.com/v1
kind: PrometheusRule
metadata: { name: x, namespace: ns, labels: { release: kube-prometheus-stack } }
spec:
  groups:
    - name: x.rules
      rules:
        - alert: XHighErrors
          expr: rate(http_requests_total{code=~"5.."}[5m]) > 0
          for: 10m
          labels: { severity: warning }
```

Checklist:

- [ ] metrics-server installed (`kubectl top` works): HPA prerequisite
- [ ] Prometheus stack in its own `monitoring` namespace, labelled `restricted`
- [ ] App exposes `/metrics`; labels are **bounded** (no IDs/paths)
- [ ] ServiceMonitor carries the `release:` label Prometheus selects on
- [ ] Alerts are symptom-based (errors/latency/SLO), not CPU
- [ ] NetworkPolicy admits only the Prometheus pods to app `:8080`
- [ ] No Ingress or Gateway rule matches `/metrics`
- [ ] node-exporter alone is in the privileged `node-exporter` namespace, a
  registered exception; Grafana's login is a Secret
- [ ] Retention/long-term storage and cardinality budget decided
- [ ] Remote write credential is a mounted Secret, and two alerts watch it:
  `samples_failed_total` for a rejected credential, and the remote write lag
  for an outage ([13.09 section 8h][c-1309-8h])
- [ ] Series per replica times replicas priced in the vendor's unit before the
  first deploy

## Test your understanding

> Try each before opening the answer drawer. The act of trying is the exercise; the answer is the check.

1. **`kubectl top pods` works and shows live CPU/memory. Does that mean Prometheus is also installed? Explain in one sentence.**
    <details><summary>Show answer</summary>

    No. `kubectl top` is served by **metrics-server** via the `metrics.k8s.io` aggregated API, which is a separate lightweight add-on for *current* CPU/memory only (no history, no alerts, no PromQL). Prometheus is a separate monitoring TSDB; you can have either, both, or (in production) both, because they answer different questions. See the table in §Mental model.

    </details>

2. **You write `up{job="catalog"} == 0` as an alerting rule and it never fires, even though you can `kubectl get pods` and see catalog pods crashing. Where would you look first?**
    <details><summary>Show answer</summary>

    `up` is the scrape result: if the *ServiceMonitor* doesn't select the pod's Service (label mismatch on `release:` or `app:`), Prometheus never tries to scrape it, so there's no `up{job="catalog"}` series at all (vs being 0). Check Prometheus UI → Status → Targets: if catalog isn't listed, it's a ServiceMonitor selector or `prometheus.spec.serviceMonitorSelector` mismatch. The trap is "no data" looks identical to "everything's healthy". Alert on **absence** with `absent(up{job="catalog"})`, not just `== 0`.

    </details>

3. **Your `http_requests_total` series has labels `{handler, code, customer_id}`. After a week Prometheus is OOMing and queries are slow. What's the root cause and the fix?**
    <details><summary>Show answer</summary>

    `customer_id` is unbounded. Every customer creates a new time series, and Prometheus's memory cost is proportional to *active series count*, not request volume. This is **label cardinality explosion**, the #1 way to break a Prometheus. Fix: drop `customer_id` from the metric (it belongs in *logs* or *traces*, not metrics), keep labels to a small, fixed set of values (`handler`, `code`, `method`).

    </details>

4. **Hands-on extension: break a histogram. Define an HPA that uses `http_request_duration_seconds` (a histogram) as a custom metric without first exposing `_bucket`, `_sum`, `_count`. Apply it. What does `kubectl describe hpa` show?**
    <details><summary>What you should see</summary>

    The HPA stays at `Unknown` for the metric value; `kubectl describe hpa` shows `FailedGetExternalMetric` / `unable to fetch metrics`. Histograms are aggregated via `histogram_quantile(0.95, sum by (le) (rate(..._bucket[5m])))`; you cannot point HPA at a raw histogram. Either expose a derived `_p95` gauge via a recording rule, or use the Prometheus Adapter to register the quantile as an external metric.

    </details>

5. **Why does the chapter insist that alerts be symptom-based (errors/latency/SLO) rather than CPU-based?**
    <details><summary>Show answer</summary>

    High CPU is not a symptom of user pain: a pod can run at 90% CPU and serve perfect p95 latency; a pod at 10% CPU can be erroring every request. CPU alerts produce paging noise (false positives) *and* miss real failures (false negatives). Alert on **what users feel** (error rate, latency, throughput drop), the four golden signals / RED, and use CPU as a *diagnostic* once you're already paged on a symptom.

    </details>

6. **A teammate wants an Ingress rule for `/api/books/metrics`, so the dashboard team can read catalog's metrics from outside the cluster. What do you tell them, and what do you check before approving it?**
    <details><summary>Show answer</summary>

    Say no. `/metrics` has no authentication, and it reveals the Go version,
    the route names and the traffic per route. The Bookstore's Ingress already
    matches `/api/books/metrics`, because `/api/books` is a `Prefix` path, but
    catalog answers 404 to it, both with the Middleware (`/books/metrics`) and
    without it (`/api/books/metrics`). The teammate's request is therefore a
    request to add a rewrite whose output is `/metrics`, and that is the change
    to refuse. Give the dashboard team
    Grafana, which has its own login, and keep the scrape inside the cluster.
    Before approving any route or Middleware, work out what path catalog would
    receive for `/api/books/metrics`, including `stripPrefix` Middlewares and
    regex captures such as `(.*)`, and send that request to catalog to see the
    status.

    </details>

7. **node-exporter needs host networking and host paths. A teammate suggests
   labelling `monitoring` as `privileged` so the whole stack installs in one
   namespace. What is wrong with that, and what does the chart give you
   instead?**
    <details><summary>Show answer</summary>

    Pod Security labels work per namespace, and they select a level with
    nothing in between ([05.02](../05-security/02-pod-security.md)). A
    `privileged` `monitoring` would stop checking Prometheus, Alertmanager,
    Grafana, the operator and kube-state-metrics, and any Pod created there
    later, to give one DaemonSet what it needs. The chart's
    `prometheus-node-exporter.namespaceOverride` puts that DaemonSet in a
    namespace of its own, `node-exporter`. That namespace is labelled
    `privileged`, registered with a reason and an expiry, and keeps audit and
    warn at `restricted`, so the DaemonSet's warning stays visible. `monitoring`
    stays `restricted`.

    </details>

8. **The scrape interval goes from 15 s to 60 s. Which of the four bills
   change, and which does not?**
    <details><summary>Show answer</summary>

    AMP and GMP both fall, because a 60 s scrape sends a quarter of the
    samples. Grafana Cloud falls through its DPM term: step 17f's billable
    series goes from 122,000 to 30,500. Datadog does not move, because it
    counts distinct custom metrics, and the scrape interval does not change how
    many there are. The lab's figures are AMP $291 to $115, GMP $316 to $79,
    Grafana $793 to $198, and Datadog $1525 at both intervals. They are list
    prices read on 2026-12-21, not a quote, and the Grafana figures are upper
    bounds because the flat $6.50 ignores its volume discounts.

    </details>

9. **A dashboard plots `samples_total`, and the line looks steady and
   healthy. Then the receiver rotates its password and Prometheus starts
   getting 401s. What is wrong with the dashboard, and what should you alert
   on?**
    <details><summary>Show answer</summary>

    The total counts send attempts. It keeps rising while every attempt fails
    (step 17h: 72.4 sent per second, of which 72.4 failed). A steady line shows
    only that Prometheus is still trying. Alert on `samples_failed_total`. A 401
    is not retried, and the WAL does not cover it, so the failure shows up only
    in the failed counter (an outage is different: it shows as lag and
    `samples_retried_total`, so alert on the lag too) and in the gap in the receiver's data: 8 of 16
    `up{job="catalog"}` samples never arrived. The password sits in a mounted
    Secret, so a rotation reaches Prometheus only after the Secret is updated
    there as well, and the kubelet then takes some time to pass it on.

    </details>

## Further reading

- **Rosso et al., _Production Kubernetes_, ch.9, Observability** (metrics
  pipeline, Prometheus, alerting, the RED/USE framing for a platform).
- **Ibryam & Huß, _Kubernetes Patterns_ 2e, *Predictable Demands* (ch.2)**
  for why measured resource behaviour (not guesses) underpins scaling and
  capacity ([ch.04](04-autoscaling.md), [ch.06](06-capacity-and-cost.md)).
- Official: <https://kubernetes.io/docs/tasks/debug/debug-cluster/resource-metrics-pipeline/>
  (metrics-server / `metrics.k8s.io`),
  <https://prometheus.io/docs/introduction/overview/> and the Prometheus
  Operator design: <https://prometheus-operator.dev/docs/getting-started/introduction/>.
- metrics-server's secure setup, <https://github.com/kubernetes-sigs/metrics-server/blob/master/FAQ.md>, and kubelet serving certificates, <https://kubernetes.io/docs/reference/command-line-tools-reference/kubelet/>.
- Prometheus, [Remote write tuning][rw-tuning] (read 2026-12-21): queue
  sizing, shards and memory.
- Prometheus, [Remote write specification 1.0][rw-spec] (published April
  2023): what a sender retries and what it must not.
- VictoriaMetrics v1.158.0, [README][vm-readme] (released 2026-12-07; read
  2026-12-21): the `-httpAuth` and `-tls` flags, and [lib/flagutil/password.go][vm-password]
  (the password file re-read).
- Pricing, read 2026-12-21: [AWS Prometheus pricing][p-amp] and the
  [AMP price list file][p-amp-json] (published 2026-10-14).
- Pricing: [Google Cloud Managed Service for Prometheus][p-gcp] (effective
  2023-08-08, as listed; read 2026-12-21).
- Pricing, read 2026-12-21: [Grafana Cloud pricing][p-graf-pricing] and its
  [metrics invoice][p-graf].
- Pricing, read 2026-12-21: [Datadog pricing][p-dd] and its
  [custom metrics billing][p-ddcm].

[rw-script]: ../examples/security-lab/labs/06-01-remote-write.sh
[rw-evidence]: ../examples/security-lab/evidence/06-01.txt
[rw-spec]: https://prometheus.io/docs/specs/prw/remote_write_spec/
[rw-tuning]: https://prometheus.io/docs/practices/remote_write/
[rw-cfg]: https://github.com/prometheus/prometheus/blob/v3.16.0/docs/configuration/configuration.md
[rw-storage]: https://github.com/prometheus/prometheus/blob/v3.16.0/docs/storage.md
[rw-qm]: https://github.com/prometheus/prometheus/blob/v3.16.0/storage/remote/queue_manager.go
[k8s-secret]: https://kubernetes.io/docs/concepts/configuration/secret/
[c-1309-8g]: ../13-grand-capstone-bookstore-platform/09-observability-otel-tempo-loki-prometheus-grafana.md#8g-the-queue-settings-that-matter-and-what-to-alert-on
[c-1309-8e]: ../13-grand-capstone-bookstore-platform/09-observability-otel-tempo-loki-prometheus-grafana.md#8e-drop-the-replica-label-on-remote-write
[c-0302]: ../03-config-and-storage/02-secrets.md
[vm-password]: https://github.com/VictoriaMetrics/VictoriaMetrics/blob/v1.158.0/lib/flagutil/password.go
[c-1309-8h]: ../13-grand-capstone-bookstore-platform/09-observability-otel-tempo-loki-prometheus-grafana.md#8h-the-receiver-goes-away-for-90-seconds-and-the-wal-covers-it
[p-amp]: https://aws.amazon.com/prometheus/pricing/
[p-amp-ingest]: https://docs.aws.amazon.com/prometheus/latest/userguide/AMP-onboard-ingest-metrics-existing-Prometheus.html
[p-gmp-setup]: https://docs.cloud.google.com/stackdriver/docs/managed-prometheus/setup-managed
[p-dd-om]: https://docs.datadoghq.com/containers/kubernetes/prometheus/
[p-amp-json]: https://pricing.us-east-1.amazonaws.com/offers/v1.0/aws/AmazonPrometheus/current/index.json
[p-gcp]: https://cloud.google.com/stackdriver/pricing
[p-graf]: https://grafana.com/docs/grafana-cloud/cost-management-and-billing/understand-your-invoice/metrics-invoice/
[p-dd]: https://www.datadoghq.com/pricing/list/
[p-ddcm]: https://docs.datadoghq.com/account_management/billing/custom_metrics/
[vm-readme]: https://github.com/VictoriaMetrics/VictoriaMetrics/blob/v1.158.0/docs/victoriametrics/README.md
[p-graf-pricing]: https://grafana.com/pricing/
[c-0608]: 08-platform-alerting-and-prometheus-at-scale.md
[c-0608-find]: 08-platform-alerting-and-prometheus-at-scale.md#finding-an-explosion
[c-0608-contain]: 08-platform-alerting-and-prometheus-at-scale.md#containing-it-relabel-then-sample_limit
[c-1006]: ../10-cloud-and-managed-kubernetes/06-node-autoscaling-cost-multicloud.md
