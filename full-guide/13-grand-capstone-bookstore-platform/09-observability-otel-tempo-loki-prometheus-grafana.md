# 13.09, Observability: OpenTelemetry traces + Loki logs + Prometheus metrics + Grafana dashboards

> End-to-end OTel through the v2 app + per-tenant Grafana dashboards +
> Alertmanager routed by tenant / region / severity. The full three-pillar
> story applied to the platform.

**Estimated time:** ~60 min read · half-day hands-on

**Prerequisites:** [Part 06 ch.01](../06-production-readiness/01-observability-metrics.md): Prometheus pillar this chapter extends · [Part 06 ch.02](../06-production-readiness/02-logging.md) + [ch.03](../06-production-readiness/03-tracing.md): logs/traces baseline · [Part 13 ch.02](02-tenancy-and-crossplane-onboarding.md): tenant boundary dashboards/alerts route on

**You'll know after this:**

- instrument the v2 services with OpenTelemetry SDKs and export traces
- install Loki + Tempo + Prometheus + Grafana as the three-pillar stack
- build per-tenant Grafana dashboards keyed on tenant labels
- route Alertmanager by tenant / region / severity to the right on-call
- correlate metrics → traces → logs at incident time
- run two plain Prometheus replicas into one deduplicating receiver and alert on
  remote write lag

<!-- tags: bookstore-v2, observability, opentelemetry, prometheus, slo, multi-tenancy -->

## Why this exists

The v1 Bookstore had **one pillar**: Prometheus metrics
([Part 06 ch.01](../06-production-readiness/01-observability-metrics.md)).
The four Go services exposed `/metrics`; a `ServiceMonitor` told the
Prometheus Operator to scrape them; a few `PrometheusRule` alerts fired on
catalog 5xx and on p95 latency. That is the metrics floor, and it is
**not enough** for the platform v2.

Three pillars are not a luxury; each answers a question the other two
cannot:

1. **Metrics answer "is the system healthy?"** Aggregate counters, gauges,
   histograms. Cheap to store, easy to alert. **They do not tell you why
   a single request failed.**
2. **Logs answer "what did this service do?"** Per-event records. Rich,
   high-cardinality, expensive. **They do not connect to upstream or
   downstream services.**
3. **Traces answer "where did time go in this request, end-to-end?"**
   A `traceId` stitches the spans across all services. Without traces,
   debugging a "checkout took 4 seconds" report means logging into nine
   services and grep-correlating timestamps. With traces, you click one
   id and see the full path.

v2 ships **all three** through a single pipeline: applications
instrument with the [OpenTelemetry](https://opentelemetry.io/) SDK;
metrics + logs + traces flow into an [OpenTelemetry
Collector](https://opentelemetry.io/docs/collector/); the Collector
fans them out to Prometheus (metrics), Loki (logs), and Tempo (traces);
Grafana queries all three and renders per-tenant dashboards; Alertmanager
routes by tenant + region + severity.

The v1 vs v2 contrast: Part 06 ch.01 stood up `kube-prometheus-stack`
against `catalog`'s existing `/metrics`. v2 keeps that stack (deepened,
operator-managed via Argo CD) and **adds** the trace + log pillars,
**all flowing through one Collector pipeline** (an agent tier plus a
gateway tier for traces), with the cardinality + retention
+ routing story production needs. The chapter does not re-teach
Prometheus fundamentals; it deepens them.

> **In production:** The biggest mistake teams make adopting the three
> pillars is **deploying three independent stacks** (jaeger + ELK +
> Prometheus). Each stack has its own collectors, its own
> authentication, its own retention story. **OpenTelemetry is the
> convergence point**: one collector, one wire protocol, three
> backends. The Collector is the lever; the backends are interchangeable.

## Mental model

**Three pillars + one collector pipeline. Apps emit OTLP; the Collector
receives, processes, and fans out to Tempo + Loki + Prometheus. Grafana
queries all three; every dashboard has a `tenant` variable; every alert is
routed by tenant + region + severity.**

- **Signal sources.** Every v2 service (catalog, orders, payments-gateway,
  search, events, recommendations) uses the OpenTelemetry SDK. The SDK
  emits OTLP (`gRPC`) to a node-local Collector agent, which runs as a
  DaemonSet. Istio also emits traces (sidecar `tracing` config); the
  storefront edge emits access logs as OTLP. Kafka brokers expose JMX
  metrics scraped by the Collector's `prometheus` receiver. **Three
  pipelines into one agent tier.**
- **The Collector tiers.** The agent runs receivers (`otlp`, `prometheus`,
  `filelog`) into processors (`memory_limiter`, `resource` to add tenant
  and region attributes, `attributes/redact`, `batch`). Logs and metrics
  leave the agent for Loki and Prometheus. Traces go to a gateway tier
  through the `load_balancing` exporter (named `loadbalancing` before
  0.153.0; that name still works as a deprecated alias; `routing_key:
  traceID`, `k8s` resolver, which needs a service account that can get, list and watch
  EndpointSlice objects in the gateway's namespace). Only the gateway runs
  `tail_sampling`, and it exports traces to Tempo. One pipeline per signal
  type; one receiver can feed multiple pipelines. The reason for the split
  is in
  [the tracing chapter](../06-production-readiness/03-tracing.md).
- **Backends.**
  - **Tempo** (traces). Stores spans by `traceId`. Query language is
    **TraceQL** ("show me traces where catalog took > 1s and downstream
    orders returned 500").
  - **Loki** (logs). Stores log lines by label set + content. Query
    language is **LogQL** ("show me logs for tenant=acme-books where
    `level=error`").
  - **Prometheus** (metrics). The familiar TSDB. PromQL.
- **Grafana.** Three datasources, one per backend. Every dashboard has
  a `tenant` template variable that filters the queries. Drill-down: a
  Tempo span has a "view logs" button that hands the `traceId` and
  service to Loki, and a Loki line with a `traceID` links back to Tempo.
- **Per-tenant reads.** A dashboard variable filters; it does not
  authorize. Anyone who edits the variable reads whatever the datasource
  returns. Put a per-tenant proxy in front of the datasources that
  enforces the tenant from the JWT, or use Grafana Enterprise
  data-source permissions. This chapter's Grafana is internal to the
  platform team. No chapter in this Part builds a tenant-facing portal for
  telemetry, so tenants have no read path to it here.
- **Alertmanager.** Inside `kube-prometheus-stack`. The routing tree
  groups by `{tenant, region, severity}`. `severity=page` routes to
  PagerDuty; `severity=warn` to Slack; `severity=info` to a digest.
  Silences are scoped: silence acme-books in eu-west without silencing
  acme-books in us-east.
- **The request path the chapter traces.** A real checkout: browser →
  Istio Gateway (ch.13.07) → storefront → catalog → orders →
  outbox-publisher → Kafka → payments-gateway → Stripe → webhook →
  recommendations. Each hop is a span; the full trace is **one click in
  Grafana**.

The trap to keep in view: **cardinality kills observability stacks**.
A label like `user_id` on a Prometheus counter (one million users → one
million series) destroys the TSDB. Loki the same. Tempo the same. The
platform's `tenant` label is OK (~50 tenants); `region` is OK (3
regions); `user_id` is NOT OK in any of the three. Logs may carry
`user_id` in the body (high-cardinality field); never in a label.

## Threats and controls

| Threat | Control in this chapter | Deeper |
|---|---|---|
| A credential lands in a span attribute | The collector's `attributes/redact` processor deletes authorization, cookie, API-key and Set-Cookie headers before export | [Part 06 ch.02](../06-production-readiness/02-logging.md) for personal data in log bodies |
| Default Grafana admin password (`prom-operator` in the chart) | Grafana reads its admin login from a Secret that External Secrets fills; the install never sets a password | [13.06](06-payments-and-event-sourcing.md) for External Secrets |
| Node agent with host access (node-exporter renders `hostNetwork` and `hostPID`) | Node-exporter is off. ch.13.10 consumes two of its series and says what is missing | [Part 05 ch.02](../05-security/02-pod-security.md) for the Pod Security levels |
| The Grafana sidecar reads Secrets across the cluster | The sidecar's Role lists ConfigMaps in `prometheus-system` and names no Secrets; a `can-i` check shows it | [Part 05 ch.01](../05-security/01-authn-authz-rbac.md) |
| Cross-tenant reads through a shared dashboard | Dashboard variables filter. Nothing here restricts reads: Loki runs with `auth_enabled=false`, and Tempo and Prometheus have no auth. The backends are platform-only by convention until a NetworkPolicy is written (see What this chapter does not build) | [Part 02 ch.06](../02-networking/06-network-policies.md) |

## Diagrams

### Diagram A: the three-pillar pipeline (Mermaid)

```mermaid
flowchart LR
    subgraph apps["Application namespaces"]
      cat["catalog<br/>(OTel SDK)"]
      ord["orders<br/>(OTel SDK)"]
      pay["payments-gateway<br/>(OTel SDK)"]
      sea["search<br/>(OTel SDK)"]
      ev["events<br/>(OTel SDK)"]
      rec["recommendations<br/>(OTel SDK)"]
      ist["Istio sidecars<br/>(envoy access logs<br/>+ traces)"]
    end

    subgraph collector["opentelemetry-system"]
      agent["Collector agent<br/>DaemonSet<br/>receivers: otlp + prometheus + filelog<br/>processors: memory_limiter + resource + attributes/redact + batch<br/>exporters: load_balancing (traces) + loki + prometheusremotewrite"]
      gateway["Collector gateway<br/>Deployment, 3 replicas<br/>processors: tail_sampling<br/>exporter: tempo"]
    end

    subgraph backends["Backends (one ns each)"]
      tempo[("Tempo<br/>tempo-system<br/>traces by traceId")]
      loki[("Loki<br/>loki-system<br/>logs by label + body")]
      prom[("Prometheus<br/>prometheus-system<br/>metrics TSDB")]
    end

    subgraph ui["Grafana + Alertmanager"]
      gr["Grafana<br/>tenant variable<br/>3 datasources<br/>drill-down trace ↔ log ↔ metric"]
      am["Alertmanager<br/>routes by tenant + region + severity<br/>PagerDuty / Slack / digest"]
    end

    cat -->|"OTLP gRPC"| agent
    ord -->|"OTLP gRPC"| agent
    pay -->|"OTLP gRPC"| agent
    sea -->|"OTLP gRPC"| agent
    ev  -->|"OTLP gRPC"| agent
    rec -->|"OTLP gRPC"| agent
    ist -->|"OTLP + filelog"| agent

    agent -->|"traces"| gateway
    gateway -->|"traces"| tempo
    agent -->|"logs"| loki
    agent -->|"metrics"| prom

    tempo --> gr
    loki  --> gr
    prom  --> gr
    prom  -->|"alerting rules"| am
    am -->|"page/warn/info"| oncall["on-call / Slack / digest"]
```

### Diagram B: a single checkout request, end-to-end spans (Mermaid)

```mermaid
sequenceDiagram
    participant B as Browser
    participant G as Istio Gateway
    participant S as storefront
    participant C as catalog
    participant O as orders
    participant OB as outbox-publisher
    participant K as Kafka events
    participant P as payments-gateway
    participant ST as Stripe
    participant W as webhook-receiver
    participant R as recommendations

    B->>G: GET /checkout traceparent=abc-123-...
    G->>S: HTTP traceparent=abc-123-...
    S->>C: GET /catalog/items traceparent=abc-123-...
    C-->>S: 200 items
    S->>O: POST /orders traceparent=abc-123-...
    O->>OB: insert outbox row (same tx)
    OB->>K: publish order.created traceparent=abc-123-...
    K->>P: consume traceparent=abc-123-...
    P->>ST: POST /charges traceparent=abc-123-...
    ST-->>W: POST /webhook traceparent=abc-123-...
    W->>O: PATCH order paid
    W->>R: POST /score traceparent=abc-123-...
    Note over R: 12 spans, one traceId, one click in Grafana.
```

### Diagram C: the signal-vs-pillar matrix (ASCII)

```text
QUESTION                        PILLAR        METHOD           EXAMPLE QUERY
──────────────────────────────  ────────────  ───────────────  ───────────────────────────────────────
Is the system up?               metrics       USE (saturation) up{job="catalog"} == 1
Is latency healthy?             metrics       RED (duration)   histogram_quantile(0.95, ...)
Is the error rate spiking?      metrics+log   RED (errors)     rate(http_5xx_total[5m]) + LogQL filter
Why did THIS request fail?      logs+traces   per-request      traceId=abc-... in Loki + Tempo
Where did time go in request?   traces        per-request      Tempo TraceQL { duration > 1s }
What changed at 3:02 am?        all three     correlate        align time on dashboard
What is THIS tenant costing?    metrics       cardinality      sum by (tenant) (rate(...))
                                                               (see ch.13.10)
```

## Hands-on with the Bookstore Platform

### 0. Prerequisites

- Phase 13a + 13b chapters ran. The v2 platform tree exists at
  `examples/bookstore-platform/`.
- Argo CD installed (ch.13.03).
- Three kind clusters (us-east, eu-west, ap-southeast): the chapter
  walks one region; the manifests are region-agnostic.

### 1. Install kube-prometheus-stack (pinned-Helm)

Already established in
[Part 06 ch.01](../06-production-readiness/01-observability-metrics.md);
v2 promotes it to its own namespace + GitOps-managed.

Label the four namespaces before any install. The stacks in this chapter
run at `restricted`, the level whose fields are explained in the
[security baseline](../01-core-workloads/01-pods.md#baseline):

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: prometheus-system
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/warn: restricted
    pod-security.kubernetes.io/audit: restricted
---
apiVersion: v1
kind: Namespace
metadata:
  name: tempo-system
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/warn: restricted
    pod-security.kubernetes.io/audit: restricted
---
apiVersion: v1
kind: Namespace
metadata:
  name: loki-system
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/warn: restricted
    pod-security.kubernetes.io/audit: restricted
---
apiVersion: v1
kind: Namespace
metadata:
  name: opentelemetry-system
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/warn: restricted
    pod-security.kubernetes.io/audit: restricted
```

Save the block as `namespaces.yaml` and apply it:

```sh
kubectl apply -f namespaces.yaml
```

Grafana's admin login comes from a Secret that External Secrets fills from
the vault ([13.06](06-payments-and-event-sourcing.md)). The chart's default
admin password is `prom-operator`, so the install points Grafana at this
Secret and never sets a password:

```yaml
# grafana-admin-externalsecret.yaml
apiVersion: external-secrets.io/v1beta1
kind: ExternalSecret
metadata:
  name: grafana-admin
  namespace: prometheus-system
spec:
  refreshInterval: 1h
  secretStoreRef:
    name: vault-bookstore-platform
    kind: ClusterSecretStore
  target:
    name: grafana-admin
    creationPolicy: Owner
  data:
    - secretKey: admin-user
      remoteRef:
        key: bookstore-platform/grafana-admin
        property: user
    - secretKey: admin-password
      remoteRef:
        key: bookstore-platform/grafana-admin
        property: password
```

The store reads the `secret` KV v2 mount (ch.13.06), so the key is relative to
that mount. Seed the Vault path before the ExternalSecret syncs. The password
is generated and never printed. Replace `<admin token>` with a Vault token of
your own that may write that path:

```sh
kubectl -n vault exec -i vault-0 -- sh -c '
  export VAULT_TOKEN=<admin token>
  vault kv put -mount=secret bookstore-platform/grafana-admin \
    user=admin password="$(head -c 24 /dev/urandom | base64)"
'
```

Save the ExternalSecret as `grafana-admin-externalsecret.yaml` and apply it:

```sh
kubectl apply -f grafana-admin-externalsecret.yaml
```

Install with the hardening values. Node-exporter is off because the chart
renders it with `hostNetwork` and `hostPID`, which `restricted` forbids. OpenCost
in ch.13.10 reads two of its series, so that chapter reports the gap. Grafana
and its sidecars run with the RuntimeDefault seccomp profile, and their root
filesystem is read-only. The sidecars read ConfigMaps in this namespace only,
through the Role below, which names no Secrets:

```yaml
# grafana-sidecar-role.yaml: the only read the Grafana sidecars need
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: grafana-sidecar
  namespace: prometheus-system
rules:
  - apiGroups: [""]
    resources: ["configmaps"]
    verbs: ["get", "watch", "list"]
```

```sh
kubectl apply -f grafana-sidecar-role.yaml
```


```sh
KUBE_PROMETHEUS_STACK_VERSION="62.7.0"

helm repo add prometheus-community https://prometheus-community.github.io/helm-charts
helm repo update

helm install kube-prometheus-stack prometheus-community/kube-prometheus-stack \
  --version "$KUBE_PROMETHEUS_STACK_VERSION" \
  -n prometheus-system --wait \
  --set 'prometheus.prometheusSpec.serviceMonitorSelectorNilUsesHelmValues=false' \
  --set 'prometheus.prometheusSpec.podMonitorSelectorNilUsesHelmValues=false' \
  --set 'prometheus.prometheusSpec.enableRemoteWriteReceiver=true' \
  --set 'nodeExporter.enabled=false' \
  --set 'grafana.admin.existingSecret=grafana-admin' \
  --set 'grafana.admin.userKey=admin-user' \
  --set 'grafana.admin.passwordKey=admin-password' \
  --set 'grafana.testFramework.enabled=false' \
  --set 'grafana.securityContext.seccompProfile.type=RuntimeDefault' \
  --set 'grafana.containerSecurityContext.readOnlyRootFilesystem=true' \
  --set 'grafana.sidecar.securityContext.allowPrivilegeEscalation=false' \
  --set 'grafana.sidecar.securityContext.readOnlyRootFilesystem=true' \
  --set 'grafana.sidecar.securityContext.capabilities.drop[0]=ALL' \
  --set 'grafana.sidecar.dashboards.enabled=true' \
  --set 'grafana.sidecar.datasources.enabled=true' \
  --set 'grafana.rbac.namespaced=true' \
  --set 'grafana.rbac.useExistingRole=grafana-sidecar' \
  --set 'grafana.sidecar.dashboards.resource=configmap' \
  --set 'grafana.sidecar.datasources.resource=configmap' \
  --set 'grafana.sidecar.dashboards.searchNamespace=prometheus-system' \
  --set 'grafana.sidecar.datasources.searchNamespace=prometheus-system' \
  --set 'alertmanager.serviceAccount.automountServiceAccountToken=false' \
  --set 'alertmanager.alertmanagerSpec.automountServiceAccountToken=false' \
  --set 'kube-state-metrics.metricLabelsAllowlist[0]=namespaces=[bookstore-platform.example.com/tenant]' \
  --set 'kube-state-metrics.metricLabelsAllowlist[1]=pods=[bookstore-platform.example.com/class]'
```

`enableRemoteWriteReceiver` lets the collector push metrics with
remote_write (step 5). Token mounts, by ServiceAccount:

- Grafana keeps its token for the sidecars, which list ConfigMaps in
  `prometheus-system` only. Without `rbac.namespaced` and the two `searchNamespace`
  values, the chart's ClusterRole would list ConfigMaps and Secrets in every
  namespace.
- Prometheus keeps its token, because Kubernetes service discovery needs it.
  Its ClusterRole names no Secrets.
- kube-state-metrics and the operator keep theirs. Their ClusterRoles read
  Secrets, which their charts grant. This chapter keeps those grants and checks
  them below.
- Alertmanager's token is off, because it makes no API calls.

The check below shows what the Grafana sidecar can read. The Prometheus
ClusterRole names no Secrets, and the chart's `helm template` output in the
transcript shows the Alertmanager token off.

```sh
kubectl auth can-i list configmaps -n prometheus-system \
  --as=system:serviceaccount:prometheus-system:kube-prometheus-stack-grafana
kubectl auth can-i list secrets -n prometheus-system \
  --as=system:serviceaccount:prometheus-system:kube-prometheus-stack-grafana
kubectl auth can-i list configmaps -A \
  --as=system:serviceaccount:prometheus-system:kube-prometheus-stack-grafana
```

What landed: Prometheus, Alertmanager, Grafana and kube-state-metrics, all
wired by the Prometheus Operator. Grafana's sidecar watches for ConfigMaps
labelled `grafana_dashboard: "1"` and `grafana_datasource: "1"`.

The captured output in this chapter comes from a lab cluster with a
different name. The transcript records the substitutions.

Before the install, the lab dry-ran the chart's workloads into a
`restricted` namespace. A privileged control Deployment, dry-run the same
way, is refused with a warning:

<!-- gate: output -->
```text
Warning: would violate PodSecurity "restricted:latest": host namespaces (hostNetwork=true), privileged (container "app" must not set securityContext.privileged=true), allowPrivilegeEscalation != false (container "app" must set securityContext.allowPrivilegeEscalation=false), unrestricted capabilities (container "app" must set securityContext.capabilities.drop=["ALL"]), runAsNonRoot != true (pod or container "app" must set securityContext.runAsNonRoot=true), seccompProfile (pod or container "app" must set securityContext.seccompProfile.type to "RuntimeDefault" or "Localhost")
deployment.apps/psa-control-privileged created (server dry run)
```

The chart's own Deployments and Jobs come back with no warning:

<!-- gate: output -->
```text
deployment.apps/kube-prometheus-stack-grafana created (server dry run)
deployment.apps/kube-prometheus-stack-kube-state-metrics created (server dry run)
deployment.apps/kube-prometheus-stack-operator created (server dry run)
# ...
job.batch/kube-prometheus-stack-admission-create created (server dry run)
job.batch/kube-prometheus-stack-admission-patch created (server dry run)
```

### 2. Install Tempo (traces backend)

```sh
TEMPO_CHART_VERSION="1.16.0"

helm repo add grafana https://grafana.github.io/helm-charts
helm repo update

helm install tempo grafana/tempo-distributed \
  --version "$TEMPO_CHART_VERSION" \
  -n tempo-system --wait \
  --set 'traces.otlp.grpc.enabled=true' \
  --set 'traces.otlp.http.enabled=true' \
  --set 'tempo.podSecurityContext.runAsNonRoot=true' \
  --set 'tempo.podSecurityContext.seccompProfile.type=RuntimeDefault' \
  --set 'storage.trace.backend=s3' \
  --set 'storage.trace.s3.bucket=bookstore-platform-tempo-us-east' \
  --set 'storage.trace.s3.endpoint=s3.us-east-1.amazonaws.com'
```

The chart picks `tempo-distributed` (the production shape) over `tempo`
(single-binary). The trade is the same as Loki: distributed scales,
single-binary is a kind-only shortcut. v2 picks distributed; document
the version so the audit can re-derive it. The services are
`tempo-distributor` (OTLP on 4318, where the collector exports) and
`tempo-query-frontend` (queries on 3100, where Grafana reads).

### 3. Install Loki (logs backend)

```sh
LOKI_CHART_VERSION="6.16.0"

helm install loki grafana/loki \
  --version "$LOKI_CHART_VERSION" \
  -n loki-system --wait \
  --set 'deploymentMode=Distributed' \
  --set 'loki.auth_enabled=false' \
  --set 'rbac.namespaced=true' \
  --set 'serviceAccount.automountServiceAccountToken=false' \
  --set 'loki.podSecurityContext.seccompProfile.type=RuntimeDefault' \
  --set 'gateway.podSecurityContext.seccompProfile.type=RuntimeDefault' \
  --set 'memcached.podSecurityContext.seccompProfile.type=RuntimeDefault' \
  --set 'lokiCanary.enabled=false' \
  --set 'test.enabled=false' \
  --set 'loki.storage.bucketNames.chunks=bookstore-platform-loki-us-east' \
  --set 'loki.storage.type=s3' \
  --set 'loki.schemaConfig.configs[0].from=2025-01-01' \
  --set 'loki.schemaConfig.configs[0].store=tsdb' \
  --set 'loki.schemaConfig.configs[0].object_store=s3'
```

Loki v3+ requires a `schemaConfig` even on a fresh cluster; the chart
errors loudly without it. Production wires real S3 creds via ESO.
Loki's components do not call the API, so they get no token. `rbac.namespaced=true`
removes the chart's ClusterRole and ClusterRoleBinding, which would otherwise
read ConfigMaps and Secrets across the cluster. The canary
is a DaemonSet that writes test lines from every node. It is optional, so
it is off here, and the test pod runs only on `helm test`.

### 4. Install the OpenTelemetry Operator (the Collector CRD)

```sh
OTEL_OPERATOR_VERSION="0.115.0"

helm repo add open-telemetry https://open-telemetry.github.io/opentelemetry-helm-charts
helm repo update

helm install opentelemetry-operator open-telemetry/opentelemetry-operator \
  --version "$OTEL_OPERATOR_VERSION" \
  -n opentelemetry-system --wait \
  --set 'securityContext.seccompProfile.type=RuntimeDefault' \
  --set 'manager.securityContext.readOnlyRootFilesystem=true' \
  --set 'admissionWebhooks.certManager.enabled=true'
```

The operator brings the `OpenTelemetryCollector` CRD. The collector is
a normal workload (DaemonSet here); the operator just templates the
config + watches the CR. The collector sets its own image in the CR
(step 5), so the chart's default image does not apply.

### 5. Apply the platform observability manifests

```sh
# Collector + Grafana data sources + dashboards + alert rules
kubectl apply -f examples/bookstore-platform/observability/otel-collector.yaml
kubectl apply -f examples/bookstore-platform/observability/grafana-datasources.yaml
kubectl apply -f examples/bookstore-platform/observability/grafana-dashboards.yaml
kubectl apply -f examples/bookstore-platform/observability/prometheus-rules.yaml
kubectl apply -f examples/bookstore-platform/observability/alertmanager-routes.yaml
```

The manifest applied here runs one DaemonSet tier with `tail_sampling` in
its traces pipeline, so it does not create the gateway that
[How it works](#how-it-works-under-the-hood) describes. It keeps the lab
small. For the two-tier shape, see
[the tracing chapter](../06-production-readiness/03-tracing.md).

The collector image is the contrib build 0.153.0, pinned by digest on
GHCR. The tag sits in the file as a comment. Its `attributes/redact`
processor deletes the authorization, cookie and API-key request headers and
the Set-Cookie response header from spans before export. This chapter's lab
did not send a span through the processor, so the claim rests on the
processor's configuration and on `otelcol-contrib validate`, which the config
passes in that image. Send a span with those headers through the collector
before you rely on it.

Illustrative output, not captured:

```sh
kubectl -n opentelemetry-system get opentelemetrycollector
# NAME                       MODE        VERSION   AGE
# bookstore-platform-otel    daemonset   0.153.0   30s

kubectl get prometheusrule -A -l app.kubernetes.io/part-of=bookstore-platform
# NAMESPACE             NAME                          AGE
# prometheus-system     bookstore-platform-red-slo    30s

kubectl -n prometheus-system get configmap -l grafana_dashboard=1
# NAME                                       DATA   AGE
# bookstore-platform-overview                1      30s
```

### 6. Drive a request through the request path

The chapter assumes ch.13.06 (payments) + ch.13.07 (edge) ran. Get an
access token for a tenant=acme-books user with the sign-in flow from
[13.04](04-real-auth-keycloak-irsa-istio-jwt.md), and export it as `JWT`.
Then drive a checkout through the edge port-forward from 13.07, trusting
the edge CA exported there:

```sh
curl -s --cacert edge-ca.crt \
  -H "Authorization: Bearer $JWT" \
  -H "Content-Type: application/json" \
  -X POST \
  -d '{"items":[{"isbn":"978-0-13-468599-1","qty":1}],"payment_method":"pm_card_visa"}' \
  https://localhost:8443/api/v2/checkout
```

Illustrative output, not captured:

```json
{"order_id":"ord-abc","status":"paid","trace_id":"7f3a..."}
```

### 7. Find the request in all three pillars

```sh
# Port-forward Grafana
kubectl -n prometheus-system port-forward svc/kube-prometheus-stack-grafana 3000:80 &

# Open http://localhost:3000 and sign in with the admin user and password
# that External Secrets wrote into the grafana-admin Secret.
# Explore -> Tempo -> Search by traceId 7f3a... (12 spans across 9 services).
# Explore -> Loki  -> {service="payments-gateway"} | json | traceId="7f3a..."
# Explore -> Prometheus -> histogram_quantile(0.95, sum by(le) (rate(http_request_duration_seconds_bucket{service="catalog"}[5m])))
```

The "Bookstore Platform Overview" dashboard has a `tenant` variable.
Pick `acme-books` and every panel re-queries with `tenant=acme-books`.

### 8. Drive an alert

```sh
# Trigger a 5xx burst on catalog (one minute of failing requests)
for i in $(seq 1 200); do
  curl -s --cacert edge-ca.crt -H "Authorization: Bearer $JWT" \
    https://localhost:8443/api/v2/catalog/items/__forced_500__ >/dev/null
done

# Watch Alertmanager
kubectl -n prometheus-system port-forward svc/kube-prometheus-stack-alertmanager 9093:9093 &
# Open http://localhost:9093 — the BookstoreCatalogHighErrorRate alert fires.
# Routed via the `severity=page` branch to PagerDuty (mock receiver in kind).
```

### 8a. Why two replicas, and what this lab runs

Steps 8a to 8h are a second, separate lab. Step 1 ran Prometheus through
the operator. This part runs two plain Prometheus replicas without the
operator, because the full stack is too heavy for a small lab host.

The captured output in 8a to 8h comes from a second recording, appended to
the same transcript. The script `examples/security-lab/labs/13-09-ha-prom.sh`
ran it on tier A, a one-node kind cluster of its own with Kubernetes
v1.37.0, in namespace `p13-09-ha`. A GitHub Actions runner ran it through
`lab-on-runner.yml`, and the run URL is in the transcript header. That
cluster did not carry the chapter's stack. The fourth run is the one
recorded, with Prometheus v2.54.1 and VictoriaMetrics v1.158.0, both pinned
by digest (the pins are in 8b and 8c). The script ends with `## done`
whatever the lab did, and exits 2 only when the kubectl context is not a kind
cluster, so its exit status proves nothing. The transcript is the evidence.
The earlier runs went wrong in four
ways, and the transcript header lists them: the first outage changed a
Service selector and did nothing, the receiver had no PVC, the first sample
counts came too early, and a `kubectl apply` of a regenerated ConfigMap
warned. The fourth run added the denied request in 8b. The transcript calls
the teardown step 8i, and 8h shows it in one line. The counters in 8g and 8h
change on every run.

To run it yourself you need `kubectl` pointed at a kind cluster you own, `jq`
on the client (most commands below pipe into it), and network access to
quay.io for the two images.

A single Prometheus replica has no second copy of its data. The Prometheus
FAQ describes the pattern this section tests: run identical Prometheus
servers on two or more machines, and use a system that can deduplicate the
copies. The Prometheus storage docs say local storage is "not clustered or
replicated", so the second copy has to reach a store that outlives the Pod.

The lab runs that pattern at small scale:

```text
prometheus-0 --\
                >-- remote_write --> victoriametrics:8428  (one PVC)
prometheus-1 --/                              ^
                                              |
                          queries (exec into a Prometheus Pod)
```

Everything sits in namespace `p13-09-ha`, labelled `restricted` in its
manifest. The lab has three parts:

- Two Prometheus replicas in a StatefulSet, scraping the same static
  targets.
- One VictoriaMetrics single-node receiver with a PVC for its data.
- A default-deny NetworkPolicy with explicit allows.

This is not the chapter's stack, and it leaves most of it out:

- No operator and no ServiceMonitor. The scrape targets are static.
- Prometheus data is on `emptyDir`. A deleted replica starts with an empty
  TSDB, and 8f shows that.
- One receiver, not a replicated pair.
- The recorded run used its own kind cluster, not the cluster from the
  steps above.

Both images are pinned by index digest, with the tag in a comment above
each line. Prometheus v2.54.1 is the version that kube-prometheus-stack
62.7.0 runs. VictoriaMetrics v1.158.0 was the latest release when the lab
was recorded.

```text
# Prometheus v2.54.1
quay.io/prometheus/prometheus@sha256:f6639335d34a77d9d9db382b92eeb7fc00934be8eae81dbc03b31cfe90411a94
# VictoriaMetrics v1.158.0
quay.io/victoriametrics/victoria-metrics@sha256:ba4d76cc1259e3cd11333778b303a9ba3e0929c7d6331888596abb056b31e4af
```

The namespace carries the
[Pod Security labels](../01-core-workloads/01-pods.md#baseline-namespace)
from the [security baseline](../01-core-workloads/01-pods.md#baseline).
Every workload below carries the rest of the baseline too.

```yaml
# namespace.yaml
apiVersion: v1
kind: Namespace
metadata:
  name: p13-09-ha
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/warn: restricted
    pod-security.kubernetes.io/audit: restricted
```

The first command checks that the namespace does not exist yet. The second
applies the manifest.

```bash
kubectl get ns p13-09-ha 2>&1 | tail -1
kubectl apply -f namespace.yaml
```

<!-- gate: output -->
```text
Error from server (NotFound): namespaces "p13-09-ha" not found
```

<!-- gate: output -->
```text
namespace/p13-09-ha created
```

### 8b. The receiver, started with deduplication

The receiver is a VictoriaMetrics single-node Deployment. It starts with
`-dedup.minScrapeInterval=15s`. Deduplication is off by default. With the
flag set, the receiver keeps only the last sample in each 15 s interval for
each series. Every sample is still stored until a background merge or a
query applies the rule (VictoriaMetrics docs, "Deduplication"). The docs
recommend that the flag equal the Prometheus `scrape_interval`, so the
replicas' scrape interval has to be 15s as well.

The other arguments are small. `-retentionPeriod=1d` is the minimum the
flag accepts. The default is 1M. `-storageDataPath=/data` points at the
PVC. The Deployment uses the `Recreate` strategy, so one Pod at a time
owns the data directory.

The NetworkPolicies are `default-deny`, `allow-dns`, `prometheus` and
`victoriametrics`. After the default deny, the allows are DNS to kube-dns,
Prometheus Pods to each other on 9090, and Prometheus Pods to the receiver
on 8428. This lab writes them for its own namespace only. The chapter's
telemetry namespaces still need the same treatment, as "What this chapter
does not build" says. The end of this step shows a denied request.

```yaml
# netpol.yaml
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny
  namespace: p13-09-ha
spec:
  podSelector: {}
  policyTypes: ["Ingress", "Egress"]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-dns
  namespace: p13-09-ha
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
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: prometheus
  namespace: p13-09-ha
spec:
  podSelector:
    matchLabels:
      app.kubernetes.io/name: prometheus
  policyTypes: ["Ingress", "Egress"]
  ingress:
    - from:
        - podSelector:
            matchLabels:
              app.kubernetes.io/name: prometheus
      ports:
        - {protocol: TCP, port: 9090}
  egress:
    - to:
        - podSelector:
            matchLabels:
              app.kubernetes.io/name: prometheus
      ports:
        - {protocol: TCP, port: 9090}
    - to:
        - podSelector:
            matchLabels:
              app.kubernetes.io/name: victoriametrics
      ports:
        - {protocol: TCP, port: 8428}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: victoriametrics
  namespace: p13-09-ha
spec:
  podSelector:
    matchLabels:
      app.kubernetes.io/name: victoriametrics
  policyTypes: ["Ingress"]
  ingress:
    - from:
        - podSelector:
            matchLabels:
              app.kubernetes.io/name: prometheus
      ports:
        - {protocol: TCP, port: 8428}
```

The receiver is a ServiceAccount, a PVC, a Deployment and a Service. The
Deployment carries the baseline, and it sets the dedup flag above.

```yaml
# victoriametrics.yaml
apiVersion: v1
kind: ServiceAccount
metadata:
  name: victoriametrics
  namespace: p13-09-ha
automountServiceAccountToken: false
---
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: victoriametrics-data
  namespace: p13-09-ha
spec:
  accessModes: ["ReadWriteOnce"]
  resources:
    requests:
      storage: 1Gi
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: victoriametrics
  namespace: p13-09-ha
spec:
  replicas: 1
  strategy:
    type: Recreate
  selector:
    matchLabels:
      app.kubernetes.io/name: victoriametrics
  template:
    metadata:
      labels:
        app.kubernetes.io/name: victoriametrics
    spec:
      serviceAccountName: victoriametrics
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65534
        runAsGroup: 65534
        fsGroup: 65534
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: victoriametrics
          # v1.158.0
          image: quay.io/victoriametrics/victoria-metrics@sha256:ba4d76cc1259e3cd11333778b303a9ba3e0929c7d6331888596abb056b31e4af
          args:
            - -storageDataPath=/data
            - -retentionPeriod=1d
            - -dedup.minScrapeInterval=15s
            - -httpListenAddr=:8428
          ports:
            - name: http
              containerPort: 8428
          readinessProbe:
            httpGet: {path: /health, port: http}
          livenessProbe:
            httpGet: {path: /health, port: http}
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          resources:
            requests: {cpu: 50m, memory: 128Mi}
            limits: {memory: 384Mi}
          volumeMounts:
            - {name: data, mountPath: /data}
            - {name: tmp, mountPath: /tmp}
      volumes:
        - name: data
          persistentVolumeClaim:
            claimName: victoriametrics-data
        - name: tmp
          emptyDir: {}
---
apiVersion: v1
kind: Service
metadata:
  name: victoriametrics
  namespace: p13-09-ha
spec:
  selector:
    app.kubernetes.io/name: victoriametrics
  ports:
    - {name: http, port: 8428, targetPort: http}
```

The image declares no user, so the manifest sets `runAsUser: 65534`. That
is the UID the Prometheus image declares as `nobody` (step 8c), and the
baseline needs a numeric UID with `runAsNonRoot`. The `fsGroup` lets that
user write to the PVC.

```bash
kubectl apply -f netpol.yaml -f victoriametrics.yaml
kubectl rollout status deploy/victoriametrics -n p13-09-ha --timeout=180s
kubectl exec -n p13-09-ha deploy/victoriametrics -- /victoria-metrics-prod -version
kubectl get deploy victoriametrics -n p13-09-ha -o jsonpath='{.spec.template.spec.containers[0].args}{"\n"}'
```

<!-- gate: output -->
```text
networkpolicy.networking.k8s.io/default-deny created
networkpolicy.networking.k8s.io/allow-dns created
networkpolicy.networking.k8s.io/prometheus created
networkpolicy.networking.k8s.io/victoriametrics created
serviceaccount/victoriametrics created
persistentvolumeclaim/victoriametrics-data created
deployment.apps/victoriametrics created
service/victoriametrics created
```

<!-- gate: output -->
```text
Waiting for deployment "victoriametrics" rollout to finish: 0 of 1 updated replicas are available...
deployment "victoriametrics" successfully rolled out
```

<!-- gate: output -->
```text
victoria-metrics-20261204-140607-tags-v1.158.0-0-g6d5ff24883
```

<!-- gate: output -->
```text
["-storageDataPath=/data","-retentionPeriod=1d","-dedup.minScrapeInterval=15s","-httpListenAddr=:8428"]
```

The policies so far only show what is allowed. To see a denial, the lab
starts a Pod labelled `intruder`, which no policy names, and has it call the
receiver. It uses the Prometheus image for its busybox `wget`, and it
carries the same baseline as the other Pods. The 5 second timeout keeps the
check short.

```yaml
# intruder.yaml
apiVersion: v1
kind: Pod
metadata:
  name: intruder
  namespace: p13-09-ha
  labels:
    app.kubernetes.io/name: intruder
spec:
  restartPolicy: Never
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 65534
    runAsGroup: 65534
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: intruder
      image: quay.io/prometheus/prometheus@sha256:f6639335d34a77d9d9db382b92eeb7fc00934be8eae81dbc03b31cfe90411a94
      command: ["/bin/wget", "-T", "5", "-qO-", "http://victoriametrics:8428/health"]
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
      resources:
        requests: {cpu: 10m, memory: 16Mi}
        limits: {memory: 64Mi}
```

```bash
kubectl apply -f intruder.yaml
kubectl wait pod/intruder -n p13-09-ha --for=jsonpath='{.status.phase}'=Failed --timeout=90s
kubectl logs intruder -n p13-09-ha
kubectl delete pod intruder -n p13-09-ha --wait=true
```

<!-- gate: output -->
```text
pod/intruder created
```

<!-- gate: output -->
```text
pod/intruder condition met
```

<!-- gate: output -->
```text
wget: download timed out
```

<!-- gate: output -->
```text
pod "intruder" deleted from p13-09-ha namespace
```

The Pod failed. The `allow-dns` policy selects every Pod, so the name
`victoriametrics` resolved, and the connection to port 8428 got no answer
until `wget` gave up. The default plugin of this kind cluster enforced the
policy. Later steps show Prometheus Pods reaching the same Service and port,
so the timeout comes from the missing allow rule and not from a receiver
that is down.

### 8c. Two plain Prometheus replicas

The two replicas run one config file. The only per-Pod difference is the
`replica` external label, which the config sets to `${REPLICA}`. Save the
first file below as `prometheus.yml`. It is the version before the fix in
8e, so the remote write block has no relabeling yet.

```yaml
# prometheus.yml
global:
  scrape_interval: 15s
  evaluation_interval: 15s
  external_labels:
    cluster: bookstore-lab
    replica: ${REPLICA}
rule_files:
  - /etc/prometheus-rules/remote-write.yml
scrape_configs:
  - job_name: victoriametrics
    static_configs:
      - targets: ["victoriametrics:8428"]
  - job_name: prometheus
    static_configs:
      - targets: ["prometheus-0.prometheus:9090", "prometheus-1.prometheus:9090"]
remote_write:
  - url: http://victoriametrics:8428/api/v1/write
    name: victoriametrics
    queue_config:
      capacity: 2500
      max_samples_per_send: 500
      max_shards: 4
      min_shards: 1
      batch_send_deadline: 5s
      min_backoff: 30ms
      max_backoff: 5s
```

The config loads one rules file, `remote-write.yml`. Section 8g explains the
three alert rules in it. Save it now, because the next commands put it in a
ConfigMap.

```yaml
# remote-write.yml
groups:
  - name: prometheus-remote-write
    rules:
      - alert: PrometheusRemoteStorageFailures
        expr: |
          (
            rate(prometheus_remote_storage_samples_failed_total[5m])
          /
            (
              rate(prometheus_remote_storage_samples_failed_total[5m])
            +
              rate(prometheus_remote_storage_samples_total[5m])
            )
          )
          * 100
          > 1
        for: 15m
        labels:
          severity: critical
        annotations:
          summary: Prometheus fails to send samples to remote storage.
      - alert: PrometheusRemoteWriteBehind
        expr: |
          (
            max_over_time(prometheus_remote_storage_highest_timestamp_in_seconds[5m])
          - ignoring(remote_name, url) group_right
            max_over_time(prometheus_remote_storage_queue_highest_sent_timestamp_seconds[5m])
          )
          > 120
        for: 15m
        labels:
          severity: critical
        annotations:
          summary: Prometheus remote write is behind.
      - alert: PrometheusRemoteWriteDesiredShards
        expr: |
          (
            max_over_time(prometheus_remote_storage_shards_desired[5m])
          >
            max_over_time(prometheus_remote_storage_shards_max[5m])
          )
        for: 15m
        labels:
          severity: warning
        annotations:
          summary: Remote write wants more shards than max_shards allows.
```

The StatefulSet comes with its ServiceAccount, a headless Service for the
Pod DNS names, and the PodDisruptionBudget.

```yaml
# prometheus.yaml
apiVersion: v1
kind: ServiceAccount
metadata:
  name: prometheus
  namespace: p13-09-ha
automountServiceAccountToken: false
---
apiVersion: v1
kind: Service
metadata:
  name: prometheus
  namespace: p13-09-ha
spec:
  clusterIP: None
  selector:
    app.kubernetes.io/name: prometheus
  ports:
    - {name: http, port: 9090, targetPort: http}
---
apiVersion: policy/v1
kind: PodDisruptionBudget
metadata:
  name: prometheus
  namespace: p13-09-ha
spec:
  maxUnavailable: 1
  selector:
    matchLabels:
      app.kubernetes.io/name: prometheus
---
apiVersion: apps/v1
kind: StatefulSet
metadata:
  name: prometheus
  namespace: p13-09-ha
spec:
  serviceName: prometheus
  replicas: 2
  podManagementPolicy: Parallel
  selector:
    matchLabels:
      app.kubernetes.io/name: prometheus
  template:
    metadata:
      labels:
        app.kubernetes.io/name: prometheus
    spec:
      serviceAccountName: prometheus
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65534
        runAsGroup: 65534
        fsGroup: 65534
        seccompProfile:
          type: RuntimeDefault
      topologySpreadConstraints:
        - maxSkew: 1
          topologyKey: kubernetes.io/hostname
          whenUnsatisfiable: ScheduleAnyway
          labelSelector:
            matchLabels:
              app.kubernetes.io/name: prometheus
      containers:
        - name: prometheus
          # v2.54.1
          image: quay.io/prometheus/prometheus@sha256:f6639335d34a77d9d9db382b92eeb7fc00934be8eae81dbc03b31cfe90411a94
          args:
            - --config.file=/etc/prometheus/prometheus.yml
            - --storage.tsdb.path=/prometheus
            - --storage.tsdb.retention.time=2h
            - --enable-feature=expand-external-labels
          env:
            - name: REPLICA
              valueFrom:
                fieldRef:
                  fieldPath: metadata.labels['apps.kubernetes.io/pod-index']
          ports:
            - name: http
              containerPort: 9090
          readinessProbe:
            httpGet: {path: /-/ready, port: http}
          livenessProbe:
            httpGet: {path: /-/healthy, port: http}
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          resources:
            requests: {cpu: 50m, memory: 128Mi}
            limits: {memory: 256Mi}
          volumeMounts:
            - {name: config, mountPath: /etc/prometheus, readOnly: true}
            - {name: rules, mountPath: /etc/prometheus-rules, readOnly: true}
            - {name: data, mountPath: /prometheus}
            - {name: tmp, mountPath: /tmp}
      volumes:
        - name: config
          configMap: {name: prometheus-config}
        - name: rules
          configMap: {name: prometheus-rules}
        - name: data
          emptyDir: {sizeLimit: 512Mi}
        - name: tmp
          emptyDir: {}
```

The `${REPLICA}` reference is expanded only when Prometheus runs with
`--enable-feature=expand-external-labels` (feature flags page). The
StatefulSet sets `REPLICA` from the Pod's `apps.kubernetes.io/pod-index`
label, which reaches the container through the downward API. So
`prometheus-0` gets `"0"` and `prometheus-1` gets `"1"`.

External labels apply to remote write, federation and alerts. They are not
added to a replica's own queries (configuration page). The `replica` label
therefore shows up only in the receiver, which 8d shows.

Each replica requests 50m CPU and 128Mi of memory, with a 256Mi memory
limit, and the receiver has a 384Mi limit, so the memory limits add up to
896Mi. Prometheus keeps two hours of data (`--storage.tsdb.retention.time`)
on a capped `emptyDir`, because the receiver keeps a copy that outlives the
Pod (retention is 1d in the lab). The
PodDisruptionBudget allows one Pod down at a time, and the topology spread
is soft, since the lab cluster has one node. The ConfigMaps must exist
before the StatefulSet, so the commands run in this order.

```bash
kubectl create configmap prometheus-config -n p13-09-ha --from-file=prometheus.yml
kubectl create configmap prometheus-rules -n p13-09-ha --from-file=remote-write.yml
kubectl apply -f prometheus.yaml
kubectl rollout status statefulset/prometheus -n p13-09-ha --timeout=240s
kubectl get pods -n p13-09-ha --no-headers | awk '{print $1, $2, $3}'
```

<!-- gate: output -->
```text
configmap/prometheus-config created
configmap/prometheus-rules created
```

<!-- gate: output -->
```text
serviceaccount/prometheus created
service/prometheus created
poddisruptionbudget.policy/prometheus created
statefulset.apps/prometheus created
```

<!-- gate: output -->
```text
Waiting for 2 pods to be ready...
Waiting for 1 pods to be ready...
partitioned roll out complete: 2 new pods have been updated...
```

<!-- gate: output -->
```text
prometheus-0 1/1 Running
prometheus-1 1/1 Running
victoriametrics-559bc86c58-pw9q6 1/1 Running
```

The next command prints the Pod-level and container-level settings from
the StatefulSet. They match the baseline: no mounted ServiceAccount token,
a non-root UID, a read-only root filesystem, all capabilities dropped, and
the requests and limit above.

```bash
kubectl get statefulset prometheus -n p13-09-ha -o json | jq -c '.spec.template.spec | {automountServiceAccountToken, pod: .securityContext, container: .containers[0].securityContext, resources: .containers[0].resources}'
```

<!-- gate: output -->
```text
{"automountServiceAccountToken":false,"pod":{"fsGroup":65534,"runAsGroup":65534,"runAsNonRoot":true,"runAsUser":65534,"seccompProfile":{"type":"RuntimeDefault"}},"container":{"allowPrivilegeEscalation":false,"capabilities":{"drop":["ALL"]},"readOnlyRootFilesystem":true},"resources":{"limits":{"memory":"256Mi"},"requests":{"cpu":"50m","memory":"128Mi"}}}
```

The version check and the user check run on `prometheus-0`. The first
line of output is the version. The `id` output sits on its own line.

```bash
kubectl exec -n p13-09-ha prometheus-0 -c prometheus -- /bin/prometheus --version 2>&1 | head -1
kubectl exec -n p13-09-ha prometheus-0 -c prometheus -- id
```

<!-- gate: output -->
```text
prometheus, version 2.54.1 (branch: HEAD, revision: e6cfa720fbe6280153fab13090a483dbd40bece3)
uid=65534(nobody) gid=65534(nobody) groups=65534(nobody)
```

The config check runs `promtool` inside the replica. It validates the
Prometheus config and the rules file in one pass.

```bash
kubectl exec -n p13-09-ha prometheus-0 -c prometheus -- /bin/promtool check config /etc/prometheus/prometheus.yml
```

<!-- gate: output -->
```text
Checking /etc/prometheus/prometheus.yml
  SUCCESS: 1 rule files found
 SUCCESS: /etc/prometheus/prometheus.yml is valid prometheus config file syntax

Checking /etc/prometheus-rules/remote-write.yml
  SUCCESS: 3 rules found
```

The next sections use two shell helpers. `vm` queries the receiver through
`prometheus-1`, and `pq` queries `prometheus-1`'s own API on port 9090.
Define both before you run the commands in 8d and later.

```bash
vm() { kubectl exec -n p13-09-ha prometheus-1 -c prometheus -- wget -qO- "http://victoriametrics:8428$1"; }
pq() { kubectl exec -n p13-09-ha prometheus-1 -c prometheus -- wget -qO- "http://localhost:9090$1"; }
```

### 8d. The trap: different external labels are not deduplicated

This is the point of the section. Each replica has its own `replica` label,
and the receiver stores two series. Both replicas need a few scrapes and a
remote write before the receiver has data, so the lab waits two minutes after
the rollout. Without the wait, the first query returns no series or fewer
than 4 samples.

```bash
sleep 120
vm '/api/v1/series?match[]=up{job="victoriametrics"}' | jq -c '.data[]'
vm '/api/v1/query?query=count(up{job="victoriametrics"})' | jq -c '.data.result[0].value[1]'
vm '/api/v1/query?query=count_over_time(up{job="victoriametrics"}[1m])' | jq -c '.data.result[] | {replica: .metric.replica, samples_in_1m: .value[1]}'
```

<!-- gate: output -->
```text
{"__name__":"up","cluster":"bookstore-lab","job":"victoriametrics","instance":"victoriametrics:8428","replica":"0"}
{"__name__":"up","cluster":"bookstore-lab","job":"victoriametrics","instance":"victoriametrics:8428","replica":"1"}
```

<!-- gate: output -->
```text
"2"
```

<!-- gate: output -->
```text
{"replica":"0","samples_in_1m":"4"}
{"replica":"1","samples_in_1m":"4"}
```

The receiver counts the pair twice. Each series holds four samples in the
minute, one per scrape, and the two series are never merged.
VictoriaMetrics deduplicates only series whose labels are identical. Its
Prometheus integration page suggests that the `external_labels` value
differ per instance, and its deduplication docs say that a differing label
breaks deduplication. Both statements hold, so the label has to reach the
receiver identical on both replicas. Here the Prometheus convention (one
`replica` value per Pod) and the receiver's rule collide. The next section
removes the label on the way out.

### 8e. Drop the replica label on remote write

The fix is one `write_relabel_configs` rule. Copy the config from 8c to
`prometheus-a.yml`, then change the `remote_write` block of `prometheus.yml`
to this. Only the three lines under `write_relabel_configs` are new.

```yaml
remote_write:
  - url: http://victoriametrics:8428/api/v1/write
    name: victoriametrics
    write_relabel_configs:
      - action: labeldrop
        regex: replica
    queue_config:
      capacity: 2500
      max_samples_per_send: 500
      max_shards: 4
      min_shards: 1
      batch_send_deadline: 5s
      min_backoff: 30ms
      max_backoff: 5s
```

The diff compares the config without the fix with the config that has it.

```bash
diff prometheus-a.yml prometheus.yml
```

<!-- gate: output -->
```text
18a19,21
>     write_relabel_configs:
>       - action: labeldrop
>         regex: replica
```

The rule drops every label named `replica` before the sample leaves the
replica. The config is reloaded by replacing the ConfigMap and restarting
the StatefulSet.

```bash
kubectl create configmap prometheus-config -n p13-09-ha --from-file=prometheus.yml --dry-run=client -o yaml | kubectl replace -f -
kubectl rollout restart statefulset/prometheus -n p13-09-ha
kubectl rollout status statefulset/prometheus -n p13-09-ha --timeout=240s
```

<!-- gate: output -->
```text
configmap/prometheus-config replaced
statefulset.apps/prometheus restarted
```

<!-- gate: output -->
```text
Waiting for partitioned roll out to finish: 0 out of 2 new pods have been updated...
# ...
Waiting for 1 pods to be ready...
partitioned roll out complete: 2 new pods have been updated...
```

The old series still carry the label, and they stay in the store until
they are deleted or retention removes them. The lab deletes them through
the admin API, then waits two minutes so the replicas write with the new
configuration before the queries. `delete_series` accepts POST only. The
single-node docs describe `-deleteAuthKey` to protect it, which the lab did
not set.

```bash
kubectl exec -n p13-09-ha prometheus-1 -c prometheus -- wget -qO- --post-data='' 'http://victoriametrics:8428/api/v1/admin/tsdb/delete_series?match[]={replica!=""}'; echo "exit: $?"
sleep 120
vm '/api/v1/series?match[]=up{job="victoriametrics"}' | jq -c '.data[]'
vm '/api/v1/query?query=count(up{job="victoriametrics"})' | jq -c '.data.result[0].value[1]'
vm '/api/v1/query?query=count_over_time(up{job="victoriametrics"}[1m])' | jq -c '.data.result[] | {samples_in_1m: .value[1]}'
```

<!-- gate: output -->
```text
exit: 0
```

<!-- gate: output -->
```text
{"__name__":"up","cluster":"bookstore-lab","job":"victoriametrics","instance":"victoriametrics:8428"}
```

<!-- gate: output -->
```text
"1"
```

<!-- gate: output -->
```text
{"samples_in_1m":"4"}
```

The numbers show one series for the pair, with four samples in the
minute. Before the fix each replica wrote four samples a minute as its own
series, and the receiver now holds four for the pair, not eight. The lab
claims no dedup ratio beyond that. Deduplication happens during merges and
at query time, so these numbers are what the queries returned at the time of
the check.

The alternative is the receiver's `-relabelConfig` flag, which applies
relabeling rules to every ingested metric, so the same `labeldrop` can run
there instead of on each replica. The lab did not run that form. Here the
fix sits on the sender, so the receiver never sees the label. Thanos and
Mimir take the opposite approach: they use the replica label on purpose, as
the key that tells replicas apart (see
[which long-term store](#which-long-term-store)).

Alerts need the same care. External labels are added to alerts too, so the
two replicas would send the same alert with different `replica` values, and
Alertmanager, which identifies an alert by its labels, would see two alerts.
The configuration page says alert relabeling runs after external labels and
is one way to make an HA pair send identical alerts. A `labeldrop` of
`replica` under `alerting.alert_relabel_configs` does that. The lab has no
Alertmanager and no `alerting` block, so it did not test this.

### 8f. Delete one Prometheus Pod

Delete one replica and watch the receiver. The first check after the
delete can catch the replacement before it is Ready. An earlier run on the
slower lab host read `0/1 Pending` there. In this recording the first check
already read `1/1 Running` for `prometheus-0`, so it did not catch the
replacement starting. The receiver still answers, and the count stays at 1.
The lab then waits for the replacement to be Ready and for one more minute
before the second check, so the replica has scraped again.

```bash
kubectl delete pod prometheus-0 -n p13-09-ha --wait=false
sleep 2
kubectl get pods -n p13-09-ha -l app.kubernetes.io/name=prometheus --no-headers | awk '{print $1, $2, $3}'
vm '/api/v1/query?query=count(up{job="victoriametrics"})' | jq -c '.data.result[0].value[1]'
kubectl wait --for=condition=Ready pod/prometheus-0 -n p13-09-ha --timeout=180s >/dev/null
sleep 60
kubectl get pods -n p13-09-ha -l app.kubernetes.io/name=prometheus --no-headers | awk '{print $1, $2, $3}'
```

<!-- gate: output -->
```text
pod "prometheus-0" deleted from p13-09-ha namespace
```

<!-- gate: output -->
```text
prometheus-0 1/1 Running
prometheus-1 1/1 Running
```

<!-- gate: output -->
```text
"1"
```

<!-- gate: output -->
```text
prometheus-0 1/1 Running
prometheus-1 1/1 Running
```

Both replicas are Ready again. Each one reports the samples it holds in the
last two minutes. The restarted replica holds fewer, because its
`emptyDir` was lost with the Pod.

```bash
for p in prometheus-0 prometheus-1; do
  echo "$p holds $(kubectl exec -n p13-09-ha $p -c prometheus -- wget -qO- 'http://localhost:9090/api/v1/query?query=count_over_time(up{job="victoriametrics"}[2m])' | jq -r '.data.result[0].value[1]') samples of its own in the last 2 minutes"
done
```

<!-- gate: output -->
```text
prometheus-0 holds 4 samples of its own in the last 2 minutes
prometheus-1 holds 8 samples of its own in the last 2 minutes
```

The gap check reads the receiver's series over two minutes. It counts how
many 15 s buckets have no sample.

```bash
vm '/api/v1/query?query=up{job="victoriametrics"}[2m]' | jq -c '.data.result as $r | ($r[0].values | map(.[0] / 15 | floor) | unique) as $b | {series: ($r | length), samples: ($r[0].values | length), missing_15s_intervals: (($b[-1] - $b[0] + 1) - ($b | length))}'
```

<!-- gate: output -->
```text
{"series":1,"samples":8,"missing_15s_intervals":0}
```

Over this two-minute window, the receiver has one series, eight samples,
and no empty 15 s bucket. That is one run, not a general claim. Both
replicas down at the same time would leave a gap. The PodDisruptionBudget
guards voluntary evictions only. The newest 30 seconds do not appear in
queries, because `-search.latencyOffset` defaults to 30s.

### 8g. The queue settings that matter, and what to alert on

The `status/config` endpoint shows the `remote_write` block in force on
`prometheus-1`. It includes the `labeldrop` rule from 8e.

```bash
pq /api/v1/status/config | jq -r .data.yaml | sed -n '/^remote_write:/,/^  metadata_config:/p'
```

<!-- gate: output -->
```text
remote_write:
- url: http://victoriametrics:8428/api/v1/write
  remote_timeout: 30s
  write_relabel_configs:
  - separator: ;
    regex: replica
    replacement: $1
    action: labeldrop
  name: victoriametrics
  protobuf_message: prometheus.WriteRequest
  follow_redirects: true
  enable_http2: true
  queue_config:
    capacity: 2500
    max_shards: 4
    min_shards: 1
    max_samples_per_send: 500
    batch_send_deadline: 5s
    min_backoff: 30ms
    max_backoff: 5s
  metadata_config:
```

The lab lowers several queue values from the v2.54.1 defaults, which were read
at the v2.54.1 tag of [`configuration.md`][p-cfg-tag] (the later links in this
chapter point to the `latest` docs and can drift). The
defaults are capacity 10000, max_shards 50, min_shards 1,
max_samples_per_send 2000, batch_send_deadline 5s, min_backoff 30ms and
max_backoff 5s. The lab sets capacity 2500, max_shards 4 and
max_samples_per_send 500. Capacity is 5 times max_samples_per_send, inside
the 3 to 10 times range the remote write tuning page recommends. The page
also says shard memory scales with shards times (capacity plus
max_samples_per_send), and that remote write uses about 25% more memory.
Smaller queues and fewer shards cut that memory. The page advises against
raising max_shards above the default unless the endpoint is very slow. Two
more fields at that tag bear on data loss: `sample_age_limit` (default 0s,
so old samples are kept) drops samples older than the limit when set, and
`retry_on_http_429` (default false) decides whether a 429 response is
retried.

The metric list below comes from the query in the next block. Prometheus
defines each metric in `queue_manager.go`, and the help strings there give
the meanings:

- `samples_pending`: samples queued in the shards, waiting to be sent.
- `samples_total`: samples sent to remote storage.
- `samples_failed_total`: sends that failed with non-recoverable errors.
- `samples_retried_total`: sends that failed with recoverable errors and
  were retried.
- `samples_dropped_total`: samples dropped after the WAL read them, through
  relabeling, age, or an unknown series reference. The query below returns
  no line for it in this run. The metric has a `reason` label, so no series
  exists until the first drop. An alert on it needs `or vector(0)` or an
  absent-aware expression, or it never sees a zero.
- `enqueue_retries_total`: times an enqueue failed because a shard queue
  was full.
- `shards`, `shards_min`, `shards_max`, `shards_desired`: the shard count
  and the count Prometheus wants.

The lag is the highest timestamp that came into remote storage, minus the
highest timestamp that the queue sent. The expression below computes it.

```bash
pq '/api/v1/query?query={__name__=~"prometheus_remote_storage_(samples_pending|samples_total|samples_failed_total|samples_retried_total|samples_dropped_total|enqueue_retries_total|shards|shards_min|shards_max|shards_desired)",instance="prometheus-1.prometheus:9090"}' | jq -r '.data.result[] | "\(.metric.__name__) \(.value[1] | tonumber | . * 1000 | round / 1000)"' | sort
pq '/api/v1/query?query=prometheus_remote_storage_highest_timestamp_in_seconds{instance="prometheus-1.prometheus:9090"}-ignoring(remote_name,url)group_right()prometheus_remote_storage_queue_highest_sent_timestamp_seconds{instance="prometheus-1.prometheus:9090"}' | jq -c '.data.result[] | {behind_seconds: (.value[1] | tonumber | floor)}'
```

<!-- gate: output -->
```text
prometheus_remote_storage_enqueue_retries_total 0
prometheus_remote_storage_samples_failed_total 0
prometheus_remote_storage_samples_pending 0
prometheus_remote_storage_samples_retried_total 0
prometheus_remote_storage_samples_total 28598
prometheus_remote_storage_shards 1
prometheus_remote_storage_shards_desired 0
prometheus_remote_storage_shards_max 4
prometheus_remote_storage_shards_min 1
```

<!-- gate: output -->
```text
{"behind_seconds":0}
```

The rules file from 8c holds three remote write rules from the v2.54.1
prometheus-mixin, with the selector and the long descriptions removed. The
thresholds are the mixin's, not values tuned for this lab. The failures rule
fires when failed samples are above 1 percent of all sends for 15 minutes.
The lag rule fires when the lag is above 120 s for 15 minutes. The shards
rule fires when desired shards stay above the maximum for 15 minutes. The
mixin labels the failures and lag rules critical, and the shards rule a
warning.

The rules file passes the check, and the loaded rules show as inactive.

```bash
kubectl exec -n p13-09-ha prometheus-1 -c prometheus -- /bin/promtool check rules /etc/prometheus-rules/remote-write.yml
pq /api/v1/rules | jq -r '.data.groups[].rules[] | "\(.name) \(.state) \(.health)"'
```

<!-- gate: output -->
```text
Checking /etc/prometheus-rules/remote-write.yml
  SUCCESS: 3 rules found
```

<!-- gate: output -->
```text
PrometheusRemoteStorageFailures inactive ok
PrometheusRemoteWriteBehind inactive ok
PrometheusRemoteWriteDesiredShards inactive ok
```

None of the three rules fired in this run. Each one needs its condition to
hold for 15 minutes, and the run never held a condition that long. Do not
read these outputs as a test of the alerts. Section 8h reads the lag
metric during an outage.

### 8h. The receiver goes away for 90 seconds, and the WAL covers it

The lab stops the receiver for about 90 seconds, then starts it again. It
reads the remote write metrics during the outage and after it. The waits
matter. Without the first `sleep 90` there is no outage to read, and without
the rollout wait and the second `sleep 90` the queue has not drained.

```bash
kubectl scale deployment/victoriametrics -n p13-09-ha --replicas=0
sleep 90
pq '/api/v1/query?query={__name__=~"prometheus_remote_storage_(samples_pending|samples_failed_total|samples_retried_total|enqueue_retries_total|shards_desired)",instance="prometheus-1.prometheus:9090"}' | jq -r '.data.result[] | "\(.metric.__name__) \(.value[1] | tonumber | . * 1000 | round / 1000)"' | sort
pq '/api/v1/query?query=prometheus_remote_storage_highest_timestamp_in_seconds{instance="prometheus-1.prometheus:9090"}-ignoring(remote_name,url)group_right()prometheus_remote_storage_queue_highest_sent_timestamp_seconds{instance="prometheus-1.prometheus:9090"}' | jq -c '.data.result[] | {behind_seconds: (.value[1] | tonumber | floor)}'
kubectl scale deployment/victoriametrics -n p13-09-ha --replicas=1
kubectl rollout status deploy/victoriametrics -n p13-09-ha --timeout=180s >/dev/null
sleep 90
pq '/api/v1/query?query={__name__=~"prometheus_remote_storage_(samples_pending|samples_failed_total|samples_retried_total|shards_desired)",instance="prometheus-1.prometheus:9090"}' | jq -r '.data.result[] | "\(.metric.__name__) \(.value[1] | tonumber | . * 1000 | round / 1000)"' | sort
pq '/api/v1/query?query=prometheus_remote_storage_highest_timestamp_in_seconds{instance="prometheus-1.prometheus:9090"}-ignoring(remote_name,url)group_right()prometheus_remote_storage_queue_highest_sent_timestamp_seconds{instance="prometheus-1.prometheus:9090"}' | jq -c '.data.result[] | {behind_seconds: (.value[1] | tonumber | floor)}'
```

<!-- gate: output -->
```text
deployment.apps/victoriametrics scaled
```

<!-- gate: output -->
```text
prometheus_remote_storage_enqueue_retries_total 22
prometheus_remote_storage_samples_failed_total 0
prometheus_remote_storage_samples_pending 3169
prometheus_remote_storage_samples_retried_total 340
prometheus_remote_storage_shards_desired 0.002
```

<!-- gate: output -->
```text
{"behind_seconds":85}
```

<!-- gate: output -->
```text
deployment.apps/victoriametrics scaled
```

<!-- gate: output -->
```text
prometheus_remote_storage_samples_failed_total 0
prometheus_remote_storage_samples_pending 0
prometheus_remote_storage_samples_retried_total 510
prometheus_remote_storage_shards_desired 0.335
```

<!-- gate: output -->
```text
{"behind_seconds":0}
```

During the outage, the queue retried and grew. The retried counter read
340 samples, enqueue retries 22, and pending samples 3169. The lag read
85 s. Failed samples stayed at 0, because the errors were recoverable. After
the receiver came back, pending dropped to 0, and the lag returned to 0. The
numbers change from run to run, and the transcript header says so too.

The lesson is that an outage shows up as retries and lag, not as failed
samples. An alert on `samples_failed_total` alone stays silent through this
outage. The lag rule, `PrometheusRemoteWriteBehind`, is the one that sees
it. It needs the lag above 120 s for 15 minutes, and the lag read 85 s during
this outage, so this run did not reach that threshold.

The gap check then covers four minutes, the whole outage and the recovery.
It reads the `up` series for the `prometheus-1` target, which both replicas
scrape and the receiver counts once. The series has 15 samples and no empty
15 s bucket, so the samples scraped during the outage reached the receiver
afterwards. The lowest value of `up` for the receiver itself over the same
four minutes is 0, so the Prometheus scrape recorded the outage. The last
command prints two receiver counters. They change on every run, and the lab
draws no dedup ratio from them.

```bash
vm '/api/v1/query?query=up{job="prometheus",instance="prometheus-1.prometheus:9090"}[4m]' | jq -c '.data.result as $r | ($r[0].values | map(.[0] / 15 | floor) | unique) as $b | {series: ($r | length), samples: ($r[0].values | length), missing_15s_intervals: (($b[-1] - $b[0] + 1) - ($b | length))}'
vm '/api/v1/query?query=min_over_time(up{job="victoriametrics"}[4m])' | jq -c '.data.result[] | {lowest_up_in_4m: .value[1]}'
vm /metrics | grep -E '^(vm_deduplicated_samples_total\{type="merge"\}|vm_rows_inserted_total\{type="promremotewrite"\})'
```

<!-- gate: output -->
```text
{"series":1,"samples":15,"missing_15s_intervals":0}
```

<!-- gate: output -->
```text
{"lowest_up_in_4m":"0"}
```

<!-- gate: output -->
```text
vm_rows_inserted_total{type="promremotewrite"} 48739
vm_deduplicated_samples_total{type="merge"} 18377
```

The Prometheus practices page says failed sends are retried with no loss
unless the endpoint stays down longer than 2 hours. After that the WAL is
compacted, and unsent data is lost. That 2-hour limit is the source's
claim. This lab ran a 90 second outage, so it did not test the 2-hour
limit.

The first run of this step tried to cut the receiver off by changing the
Service selector. Prometheus kept sending over its open connection, so the
queue never filled. Scaling the Deployment to zero, as above, does stop the
sends. The transcript header records this first-run finding. If you rehearse
an outage, do not use a selector change.

Teardown removes the namespace and everything in it.

```bash
kubectl delete ns p13-09-ha --wait=true
kubectl get ns p13-09-ha 2>&1 | tail -1
```

<!-- gate: output -->
```text
namespace "p13-09-ha" deleted
```

<!-- gate: output -->
```text
Error from server (NotFound): namespaces "p13-09-ha" not found
```

## How it works under the hood

**OTLP: the OpenTelemetry wire protocol.** OTLP has gRPC + HTTP
flavours; the SDK exports to either. The Collector receives both. The
schema is a Protobuf message: one for traces (`ResourceSpans`), one
for metrics (`ResourceMetrics`), one for logs (`ResourceLogs`). Each
carries a `Resource` (key/value pairs identifying the producer:
`service.name`, `service.version`, `k8s.namespace.name`,
`k8s.pod.name`, and v2's custom `tenant` + `region`). The Collector's
`resource` processor injects the Kubernetes-derived attributes; the
SDK injects the app-level ones.

**The Collector pipeline: receivers → processors → exporters.** Three
concepts:

- **Receivers** accept signals. `otlp` (the standard inbound), `prometheus`
  (scrapes `/metrics`, converts to OTLP), `filelog` (tails container
  log files, converts to OTLP logs), `kafkareceiver`, `jaeger`, etc.
- **Processors** transform signals. `batch` buffers up; `memory_limiter`
  protects the Collector itself; `resource` adds/removes attributes;
  `attributes` mutates spans/logs; `tail_sampling` keeps a fraction of
  traces, biased toward the interesting ones (slow, error-status,
  rare). It belongs on the gateway tier, not on the node agents.
- **Exporters** send signals onward. `otlphttp/tempo`, `otlphttp/loki`,
  `prometheusremotewrite/prometheus`, `kafka`, `file`. One signal can
  fan out to multiple exporters (e.g. `prometheusremotewrite` to two
  Prometheus instances for HA).

The Collector pipeline is **wired by name**: a `pipelines:` block lists
which receivers feed which processors feed which exporters. The CR's
`config` field is the YAML the Collector reads on startup.

**Tail-based sampling: why and how.** Head-based sampling decides at
trace creation ("keep 1 % of all traces"). Tail-based sampling decides
at trace end ("keep 100 % of error traces, 100 % of slow traces, 1 %
of fast healthy traces"). Tail requires the Collector to buffer the
trace until all spans arrive (~30s); the budget is RAM. Worth it: the
production-shape sampling decision needs the trace's full picture
("did this trace include a 500? then keep it"). Tail sampling needs every
span of a trace on one Collector. On a DaemonSet, each node's Collector
sees only its own spans, so it judges partial traces and can decide
wrongly. The fix is two layers: a node agent that routes spans by trace ID
with the `load_balancing` exporter, and a gateway that runs `tail_sampling`
with its policies. v2 runs tail sampling with policies on the gateway
tier. [Part 06 ch.03](../06-production-readiness/03-tracing.md) covers the
same split.

**Tempo TraceQL.** Query language. Examples:

```
{ duration > 1s }                         # any slow trace
{ service.name = "payments-gateway" && status = error }
{ resource.tenant = "acme-books" && trace:duration > 500ms }
```

The pipeline-rendered tag set is what TraceQL queries against.
`status` is a span attribute; `tenant` is a resource attribute injected
by the Collector.

**Loki LogQL.** Two-stage query:

```
{service="payments-gateway", tenant="acme-books"} |= "ERROR" | json | level = "error"
```

The selector (`{service="..."}`) picks streams; the pipeline filters
+ parses + transforms. Labels are bounded (low cardinality);
high-cardinality fields stay in the log body and are parsed at query
time.

**Prometheus + the `remote_write` story.** The OTel Collector's
`prometheusremotewrite` exporter pushes metrics into Prometheus
(the inverse of pull). Prometheus's own scrape targets remain for
metrics that are easier to expose: kube-state-metrics,
Kafka JMX. The app metrics flow via OTLP → Collector → remote_write
because OTLP carries the resource attributes (tenant, region) for
free; the Prometheus scrape would have to re-label them in.

**Grafana variables: the per-tenant template.** A dashboard variable
`$tenant` is sourced from a Prometheus query
`label_values(http_requests_total, tenant)`. Every panel's query
references `tenant="$tenant"`. The user picks a tenant from a
dropdown; the dashboard re-queries. Same pattern for `region`.

**Alertmanager: the routing tree.** Inside
`kube-prometheus-stack`'s `AlertmanagerConfig` CRD (or the older
`alertmanager.yaml` style):

```yaml
route:
  group_by: ["tenant", "region", "alertname"]
  receiver: default
  routes:
    - matchers: [severity = page]
      receiver: pagerduty
      continue: true
    - matchers: [severity = warn]
      receiver: slack-warnings
    - matchers: [tenant = acme-books, region = eu-west]
      receiver: slack-eu-customer-support
```

`continue: true` means after matching `severity=page`, evaluation
continues to subsequent routes, so a page can also fire a slack
notification. Silences via the AM API mute a route for a window.

Cluster-level alerts like `BookstoreCNPGReplicationLag` carry no
`tenant` label by design (replication lag is a cluster property,
not a tenant one); they route to the platform-team default receiver
and skip the tenant-routed branches above.

**End-to-end trace propagation: the W3C `traceparent` header.** The
W3C spec
([Trace Context](https://www.w3.org/TR/trace-context/)) defines a
`traceparent` header carrying the traceId + spanId + flags.
Every HTTP call between v2 services **must propagate** this header
(or the trace breaks at the hop). Istio's Envoy injects + propagates
`traceparent` automatically for HTTP traffic. For Kafka, the OTel
SDK propagates traceparent in message headers; the consumer SDK
reads it and starts a new span with the same traceId. For Stripe
(an external API), the trace ends at the boundary and resumes when
the Stripe webhook returns (the webhook receiver re-injects the
traceparent if Stripe echoes a correlation id).

## Production notes

> **In production:** **Cardinality is the silent killer.** The
> single biggest reason an observability stack falls over is a
> high-cardinality label snuck onto a metric. `user_id`, `order_id`,
> `request_id`: each turns a metric into millions of series.
> Prometheus's `prometheus_tsdb_head_series` will climb; queries
> slow; the TSDB OOMs. Two mitigations: (1) **bound the label set
> at the SDK**: the SDK should not emit a metric with `user_id`
> as a label; (2) **drop labels in the Collector**: a
> `transform` processor strips known high-cardinality attributes
> before remote_write. Audit `topk(20, count by (__name__)
> ({__name__=~".+"}))` weekly.

> **In production:** **Retention is a cost lever, set it per
> pillar.** Tempo retention: 7 days (traces are huge; the
> debugging window is short). Loki retention: 30 days (logs are
> the audit trail; legal may demand longer). Prometheus retention:
> 15 days local + remote_write to a long-term store (Mimir /
> Thanos / VictoriaMetrics, see
> [which long-term store](#which-long-term-store)). Two replicas that write
> to the same store need a dedup-aware receiver, and the replica label has
> to be dropped before it arrives
> ([8e](#8e-drop-the-replica-label-on-remote-write)). The v1 single-pillar
> story did not face this question at scale; v2 does. The OpenCost
> integration (ch.13.10) puts a dollar figure on each retention number.

> **In production:** **Sample, do not buy more storage.**
> Head-based 1 % sampling on traces drops 99 % of signal but
> keeps 100 % cost-per-stored-trace. Tail-based sampling drops
> the 99 % of *uninteresting* traces and keeps the 1 % of
> interesting ones: a 100x cardinality reduction with no
> debugging loss. Worth the Collector RAM. v2 runs `tail_sampling` on the
> gateway tier, not the DaemonSet, with `errors_first` + `latency_first` +
> a 1 % background sample. The gateway holds `num_traces` (default 50000)
> traces for `decision_wait` (default 30s) in memory, so size its memory
> for that. [OpenTelemetry's own advice][otel-a2g] is one well-resourced
> gateway, unless you have a robust sticky-routing strategy for several
> gateway replicas. v2 runs three gateway replicas, and the `load_balancing`
> exporter with `routing_key: traceID` is that sticky routing. With a single
> gateway replica the agent would export OTLP straight to it and would not
> need the exporter. By default the exporter does not retry or re-route on a
> failed send; enable `retry_on_failure` and `sending_queue` on the
> `load_balancing` exporter itself (README, Resilience and scaling) so a
> rolling gateway does not drop spans, and pair them with a
> PodDisruptionBudget. A restarted gateway also loses the traces it was
> holding in memory.

> **In production:** **The "trace propagation hole" footgun.**
> One service that does not propagate `traceparent` becomes a
> trace-amnesia point: every downstream span starts a new
> traceId. Symptoms: the trace ends abruptly; the downstream
> spans are unparented. Mitigations: (1) **a linter in CI**
> that asserts every Go service imports `otelhttp.NewTransport`
> + every gRPC server uses `otelgrpc.UnaryServerInterceptor`;
> (2) **a Grafana panel for orphan spans**: count spans with
> no parent, alarm on > N per minute.

> **In production:** **Alert on the leading indicator, not the
> lagging.** The 3am page should fire on **error budget burn
> rate** (5 % of budget in 1 hour), not on **a single SLO
> breach** (one minute of high latency). Burn-rate alerts
> ([Google SRE Workbook ch.5](https://sre.google/workbook/alerting-on-slos/))
> page proportionally: faster burn = bigger problem = louder
> page. v2's PrometheusRules implement multi-window burn-rate
> alerts; the legacy "threshold for 5 min" alert is the
> lagging-indicator anti-pattern named here.

### Which long-term store

Step 8b of the HA lab used VictoriaMetrics as the receiver. Three systems
could play that role for Prometheus data, in four setups, and they differ in
how they keep data and how they deduplicate replicas. Thanos has two setups,
the sidecar and receive, and only receive takes remote write. The sidecar
reads the local TSDB and uploads blocks, so it is the path that does not use
remote write. The other two systems are Grafana Mimir and the VictoriaMetrics
cluster.

The docs for each were read on 2026-12-11 and 2026-12-12. The versions are
Thanos v0.42.5 (the latest release, 2026-10-27, with docs at tip), Mimir
3.2.7 (released 2026-11-30, with 3.3.0-rc.0 on 2026-12-08, docs at latest)
and VictoriaMetrics v1.158.0. No comparison cluster was run for this
section, so the table and the notes under it are documentation only, and each
claim ends in a link to its page. Nothing in it was benchmarked.

| System | Object storage | Dedup of a Prometheus pair |
|---|---|---|
| Thanos sidecar | Required | Query, on `--query.replica-label` |
| Thanos receive | Required | Query, on `--query.replica-label` |
| Grafana Mimir | Required | HA tracker on the distributor |
| VictoriaMetrics cluster | None for live data | `-dedup.minScrapeInterval` |

**Thanos sidecar.** A sidecar beside each Prometheus serves the Store API
over its remote read API. Query, Store, the Compactor (a singleton) and Ruler
complete it ([docs][t-design]). Blocks upload every 2 h. GCS, S3 and Azure
are stable for production, Swift, Tencent COS, AliYun OSS and OCI are beta,
and the filesystem is for testing only ([docs][t-storage]). Query dedups at
read time on the labels named in `--query.replica-label`, and the penalty
algorithm is the default ([docs][t-query]). The sidecar page requires the
`external_labels` to be unique across the whole Thanos system
([docs][t-sidecar]). The cost is one sidecar per Prometheus and one
compactor. Local compaction goes off by setting the min and max block
duration equal ([docs][t-sidecar]).

**Thanos receive.** A remote write receiver with a hashring file. Tenants are
created on demand ([docs][t-receive]). Blocks upload every 2 h by default
([docs][t-receive]). `--receive.replication-factor` defaults to 1
([docs][t-receive]). The receive page does not describe HA-pair dedup. The
Query page does: Query merges series that differ only in the replica label,
and the default `penalty` algorithm is the one that does it for a Prometheus
pair ([docs][t-query]). The `chain` algorithm is for the copies that receive
replication makes, where each replica holds the same data, and the page says
that dedup of HA groups is not supported by `chain` ([docs][t-query]). The
cost is a hashring file to maintain across the receive nodes.

**Grafana Mimir.** Distributor, ingester, querier, query-frontend,
query-scheduler, store-gateway and compactor, plus an optional ruler and
Alertmanager. Kafka ingest storage is preferred since 3.0
([docs][m-components]). Object storage is required: S3, GCS, Azure or Swift,
and the filesystem works for a single node only ([docs][m-arch]). An HA
tracker on the distributor reads the `cluster` and `__replica__` labels,
keeps one replica's samples and drops `__replica__` on ingest
([docs][m-ha]). The cost is many components plus memcached. The capacity
guide sizes an ingester at 1 core, 2.5 GB of memory and 5 GB of disk per
300,000 in-memory series, which is active series times the replication factor
(default 3) ([docs][m-capacity]).

**VictoriaMetrics cluster.** vminsert, vmselect and vmstorage. The vmstorage
nodes do not talk to each other ([docs][vm-cluster]). Live data sits on the
vmstorage local disks, with no object storage, and vmbackup writes backups to
object storage ([docs][vm-backup]). `-dedup.minScrapeInterval` goes on
vmselect and, with the same value, on vmstorage. The docs name 1ms for the
copies that `-replicationFactor` makes, and the `scrape_interval` (15s here)
for an HA pair of Prometheus or vmagent, and they say a higher value on
vmselect is fine. When both a replication factor and an HA pair are present,
one value has to serve, and that is the `scrape_interval`. Identical series
labels hash both copies to the same vmstorage, and dedup is not guaranteed
when copies land on different nodes ([docs][vm-cluster]). vmstorage is
stateful, so scaling down moves data. Automatic vmstorage discovery is
Enterprise only ([docs][vm-cluster]).

The receiver in this lab is VictoriaMetrics single node: one process, one
PVC, and the dedup flag from 8b. The VictoriaMetrics docs recommend single
node for ingestion below a million data points per second. Their single-node
HA pattern runs several replicas that each take the same writes. The lab ran
one receiver, so it has no such copy.

The choice for this chapter follows from that. Single-node VictoriaMetrics
suits the lab and small fleets. Mimir or Thanos fit once the long-term store
has to live in object storage. Whichever
store you pick, two replicas need a dedup-aware receiver, and the replica
label has to be dropped before it arrives (8e), unless the store dedups on
that label as Thanos and Mimir do.

### Cited, not run

The HA lab ran 8a to 8h on one kind cluster. These items rest on a source,
not on a run of this chapter:

- **Thanos, Mimir and the VictoriaMetrics cluster.** None ran. The table
  quotes their docs only, at the versions named above.
- **HA-pair dedup in Thanos receive.** The receive page does not describe
  it. The Query page does: series that differ only in the replica label are
  merged, with the default `penalty` algorithm. The `chain` algorithm is for
  the copies receive replication makes, and the page says it does not dedup
  HA groups ([Thanos Query][t-query]). None of it ran.
- **Mimir's HA tracker**, with its 30 second leader switch. See
  [Mimir HA deduplication][m-ha].
- **The 2 hour WAL limit.** The remote write tuning page says unsent data is
  lost if the endpoint is down longer than that ([Prometheus remote write
  tuning][p-rw]). The lab outage lasted about 90 seconds.
- **The three remote write alerts firing.** Each needs its condition for 15
  minutes. The lab loaded them and read the metrics, but no condition held
  that long.
- **The receiver's `-relabelConfig` and `-deleteAuthKey` flags.** They come
  from the single-node docs and the flag help of the pinned image
  ([VictoriaMetrics single node][vm-single]). The lab set neither.
- **A replicated receiver, and both Prometheus replicas down at once.** The
  lab had one receiver and deleted one replica at a time.
- **The two-tier trace sampling shape.** No gateway tier ran. The manifest
  applied in step 5 is a single DaemonSet tier, and no span passed through
  `tail_sampling` or the `load_balancing` exporter in this chapter. The
  same-Collector rule, the defaults and the sticky-routing caution come
  from the OpenTelemetry gateway and agent-to-gateway pages, the processor
  README and the exporter README.

[otel-a2g]: https://opentelemetry.io/docs/collector/deploy/other/agent-to-gateway/
[t-design]: https://thanos.io/tip/thanos/design.md/
[t-storage]: https://thanos.io/tip/thanos/storage.md/
[t-query]: https://thanos.io/tip/components/query.md/
[t-sidecar]: https://thanos.io/tip/components/sidecar.md/
[t-receive]: https://thanos.io/tip/components/receive.md/
[m-components]: https://grafana.com/docs/mimir/latest/references/architecture/components/
[m-arch]: https://grafana.com/docs/mimir/latest/get-started/about-grafana-mimir-architecture/
[m-ha]: https://grafana.com/docs/mimir/latest/configure/configure-high-availability-deduplication/
[m-capacity]: https://grafana.com/docs/mimir/latest/manage/run-production-environment/planning-capacity/
[vm-cluster]: https://docs.victoriametrics.com/victoriametrics/cluster-victoriametrics/
[vm-backup]: https://docs.victoriametrics.com/victoriametrics/vmbackup/
[p-rw]: https://prometheus.io/docs/practices/remote_write/
[p-cfg-tag]: https://github.com/prometheus/prometheus/blob/v2.54.1/docs/configuration/configuration.md
[vm-single]: https://docs.victoriametrics.com/victoriametrics/single-server-victoriametrics/

### What this chapter does not build

- **NetworkPolicy for the telemetry namespaces.** Loki runs with
  `auth_enabled=false`, Tempo and Prometheus have no auth, and the collector's
  OTLP receivers listen on `0.0.0.0`. Nothing here restricts which pods can
  reach them, so a tenant pod could read or write another tenant's logs,
  traces or metrics. The platform team owns the default-deny policies and the
  allows for these namespaces. Write them before any tenant gets a pod on
  this cluster, and prove a denied request, the way
  [ch.13.10](10-cost-opencost-per-tenant-finops.md) does for its namespace.
- **A highly available pair, in the lab.** The HA lab in 8a to 8h keeps
  Prometheus data on `emptyDir`, runs one receiver with no Alertmanager, and
  gives both replicas one shared scrape config with static targets.
  Production adds persistent volumes, node or zone spread, a replicated
  receiver, and alert routing with `replica` dropped from alerts (8e).
- **Tenant-scoped telemetry reads.** Grafana's dashboard variables filter a
  view; they do not restrict who can open it.

## Quick Reference

```sh
# Pinned install (the chapter's exact versions)
KUBE_PROMETHEUS_STACK_VERSION="62.7.0"
TEMPO_CHART_VERSION="1.16.0"
LOKI_CHART_VERSION="6.16.0"
OTEL_OPERATOR_VERSION="0.115.0"

helm repo add prometheus-community https://prometheus-community.github.io/helm-charts
helm repo add grafana https://grafana.github.io/helm-charts
helm repo add open-telemetry https://open-telemetry.github.io/opentelemetry-helm-charts
helm repo update

# Namespaces first (restricted), then one install per stack with the
# hardening flags from steps 1 to 4.
kubectl apply -f namespaces.yaml
kubectl apply -f grafana-sidecar-role.yaml
kubectl apply -f grafana-admin-externalsecret.yaml

# Apply the platform pieces
kubectl apply -f examples/bookstore-platform/observability/otel-collector.yaml
kubectl apply -f examples/bookstore-platform/observability/grafana-datasources.yaml
kubectl apply -f examples/bookstore-platform/observability/grafana-dashboards.yaml
kubectl apply -f examples/bookstore-platform/observability/prometheus-rules.yaml
kubectl apply -f examples/bookstore-platform/observability/alertmanager-routes.yaml
```

```sh
# HA pair, no operator (lab 13-09-ha-prom, steps 8a to 8h)
kubectl apply -f namespace.yaml
kubectl apply -f netpol.yaml -f victoriametrics.yaml
kubectl create configmap prometheus-config -n p13-09-ha --from-file=prometheus.yml
kubectl create configmap prometheus-rules -n p13-09-ha --from-file=remote-write.yml
kubectl apply -f prometheus.yaml

# Pins, tag in a comment
# Prometheus v2.54.1
quay.io/prometheus/prometheus@sha256:f6639335d34a77d9d9db382b92eeb7fc00934be8eae81dbc03b31cfe90411a94
# VictoriaMetrics v1.158.0
quay.io/victoriametrics/victoria-metrics@sha256:ba4d76cc1259e3cd11333778b303a9ba3e0929c7d6331888596abb056b31e4af
```

The full manifests are in `examples/bookstore-platform/observability/`.

Checklist (the observability story closed when all nine are yes):

- [ ] All v2 services emit OTLP from the SDK; CI lints for `otelhttp` +
      `otelgrpc` middleware presence.
- [ ] The agent DaemonSet is Running, and in production the gateway too;
      the collector logs show "pipelines started" on each tier.
- [ ] Tempo + Loki + Prometheus all have data for a known traceId;
      Grafana renders all three for the same request.
- [ ] Per-tenant variable on the Bookstore Overview dashboard filters
      every panel.
- [ ] Burn-rate `PrometheusRule` evaluates non-`null`; a forced 5xx
      burst pages the receiver.
- [ ] Alertmanager silences are scoped (tenant+region): not silenced
      everywhere by accident.
- [ ] Tail sampling runs on the gateway tier, not the DaemonSet (the lab's
      single tier is the exception), and keeps 100 % of errors + 100 % of
      slow; the trace volume is bounded.
- [ ] Both replicas remote_write to a dedup-aware receiver; the replica
      label is dropped before it arrives.
- [ ] An alert on remote write lag exists, not only on failed samples.

## Test your understanding

> Try each before opening the answer drawer. The act of trying is the exercise; the answer is the check.

1. **Why are traces / logs / metrics "three pillars," and why does correlating them at incident time matter?**
    <details><summary>Show answer</summary>

    Each pillar answers a different question: **metrics** = "is something wrong?" (aggregate trends, SLOs, alerts); **traces** = "where is something wrong?" (per-request path through services, latency breakdown); **logs** = "what exactly went wrong?" (the error message, the stack trace, the variable values). One alone is incomplete. A 5xx spike alert (metric) tells you something broke; the trace shows you it's the catalog→postgres call adding 5s; the logs show `pq: too many connections`. Correlation requires shared identifiers: `trace_id` on every log line, `tenant_id` on every metric series, `request_id` propagated as an HTTP header. Without correlation IDs, you debug by guessing.

    </details>

2. **Your Alertmanager is paging the wrong on-call (us-east on-call gets EU alerts at 3am). What's the routing fix?**
    <details><summary>Show answer</summary>

    Routing tree in `alertmanager.yml`: top-level `route.routes` matches on labels and forwards to receivers. Add `match: {region: us-east-1}` → receiver `pd-us-east`; `match: {region: eu-west-1}` → receiver `pd-eu`. The alert's `region` label comes from the originating Prometheus instance (scrape config sets `external_labels.region`). Without these labels, all alerts merge into one route. Test the routing with `amtool config routes test` against a sample alert payload. The pattern: every alert carries the dimensions that map to the right human (region, tenant, severity, team).

    </details>

3. **You enable tail sampling on the OTel collector at 1% rate. Then a customer reports "checkout was slow at 14:32", but no trace exists. What went wrong, and what's the right tail-sampling policy?**
    <details><summary>Show answer</summary>

    1% probabilistic sampling means 99% of traces are dropped at the collector, including the slow checkout. The right tail-sampling policy is *not* probabilistic: keep 100% of traces with errors (`status_code=Error`), 100% of slow traces (duration > 1s), and a small sample (~1%) of normal traces for baseline analysis. Configure this in the OTel collector's `tail_sampling` processor with multiple `policies`. The trace volume stays bounded because errors and slows are rare; the diagnostic value stays full because the *interesting* traces are kept. Probabilistic sampling discards exactly the traces you want.
    Run the policy on the gateway tier (see Q9), because a per-node agent
    sees only part of each trace.

    </details>

4. **An on-call engineer wants to know "what is tenant acme-books p99 latency right now?" What panel design and label model gives them that in one click?**
    <details><summary>Show answer</summary>

    Grafana dashboard with a `tenant` variable (dropdown sourced from `label_values(http_requests_total, tenant)`). Every panel's PromQL has `{tenant="$tenant"}` interpolation. Backing metrics must include `tenant` as a label: the OTel collector adds it via attribute → label mapping, sourced from the JWT subject or X-Tenant header. The on-call picks `acme-books`, every panel filters, p99 latency, error rate, RPS all show for that tenant. Without per-tenant labels, you can't answer per-tenant questions; and label-cardinality discipline matters (1000 tenants × 100 metrics × 10 other dimensions = unbounded series; use recording rules + tenant-scoped Prometheus tenants like Mimir for the highest scale).

    </details>

5. **Hands-on: instrument the `catalog` service with OTel, send a request, and trace it through to Postgres. What context propagation must work for the trace to be connected end-to-end?**
    <details><summary>What you should see</summary>

    The OTel SDK injects `traceparent: 00-<trace-id>-<span-id>-01` into outbound HTTP headers and into the SQL session as a comment (`/* traceparent='...' */`). The downstream service's middleware extracts the header and starts its span as a child of the incoming context. Postgres logs the comment via `log_statement = 'all'` so query traces tie back. If propagation breaks at any hop (a middleware that strips headers, a `database/sql` driver that doesn't forward context), the trace fragments into orphans. Walk the chain with a single test request and verify each service produces a span with the same trace ID. The propagation is the foundation; the visualization is the payoff.

    </details>

6. **Why is node-exporter off in this stack, and where does the Grafana
   admin password come from?**
    <details><summary>Show answer</summary>

    Chart 62.7.0 renders node-exporter with `hostNetwork` and `hostPID`.
    Pod Security `restricted` forbids both, so the feature is off rather
    than given a privileged namespace. ch.13.10 reads two of its series,
    and that chapter says what is missing while it is off. The chart's default Grafana password is
    `prom-operator`. The install sets `grafana.admin.existingSecret`, so
    the password comes from the `grafana-admin` Secret that External Secrets
    fills from the vault. The chart values carry no password.

    </details>

7. **Two Prometheus replicas write to VictoriaMetrics with
   `-dedup.minScrapeInterval=15s` and `replica` as an external label. Why
   does the receiver count the pair twice, and what fixes it?**
    <details><summary>Show answer</summary>

    The receiver deduplicates only series with identical labels. A `replica`
    label that differs per Pod makes two series, and each one keeps its own
    four samples a minute. The fix is a `labeldrop` rule for `replica` in
    `write_relabel_configs` on each replica, so both send the same labels.
    The lab did this in 8e, then deleted the old series. The alternative is
    `-relabelConfig` on the receiver, which the lab did not run. Thanos and
    Mimir take the opposite approach: they use the replica label as the key
    that picks one sample.

    </details>

8. **The receiver is down for two minutes. Which remote write metrics rise,
   which one stays at zero, and which alert fires?**
    <details><summary>Show answer</summary>

    `samples_retried_total`, `enqueue_retries_total` and `samples_pending`
    rise, and so does the lag between the highest timestamp that came in and
    the highest one sent. `samples_failed_total` stays at zero, because the
    errors are recoverable. No alert fires within two minutes.
    `PrometheusRemoteWriteBehind` fires only after the lag stays above 120 s
    for 15 minutes, and `PrometheusRemoteStorageFailures` would stay silent
    throughout. The WAL keeps the data for the outage, up to the 2 hour limit
    the Prometheus docs describe. The lab ran 90 seconds, not 2 hours.

    </details>

9. **Why does `tail_sampling` on a DaemonSet keep or drop traces wrongly?**
    <details><summary>Show answer</summary>

    `tail_sampling` decides a trace `decision_wait` (default 30s) after its
    first span arrives, and it is accurate only if every span of a trace
    reaches the same Collector. A DaemonSet runs one Collector per node, so a
    trace that crosses nodes is judged in pieces. The fix is two tiers, a node
    agent that routes by trace ID and a gateway that runs `tail_sampling`;
    How it works above gives the details.

    </details>

## Further reading

- **OpenTelemetry Collector docs**
  <https://opentelemetry.io/docs/collector/>; the receivers /
  processors / exporters reference.
- **OpenTelemetry SDK (Go) docs**
  <https://opentelemetry.io/docs/languages/go/>; the SDK the v2
  services use.
- **Tempo TraceQL**
  <https://grafana.com/docs/tempo/latest/traceql/>; the trace query
  language.
- **Loki LogQL**
  <https://grafana.com/docs/loki/latest/query/>; the log query
  language.
- **Grafana variable templating**
  <https://grafana.com/docs/grafana/latest/dashboards/variables/>;
  the dashboard variable + interpolation model.
- **Prometheus Operator + AlertmanagerConfig CRD**
  <https://prometheus-operator.dev/docs/user-guides/alerting/>;
  the routing-tree-as-Kubernetes-resource model.
- **Google SRE Workbook ch.5, Alerting on SLOs**
  <https://sre.google/workbook/alerting-on-slos/>; the burn-rate
  alert pattern this chapter implements.
- **Rosso et al., *Production Kubernetes* ch.13, Observability**;
  the three-pillar architecture this chapter builds.
- **Google SRE Book ch.6, Monitoring Distributed Systems**
  <https://sre.google/sre-book/monitoring-distributed-systems/>;
  the four-golden-signals + RED + USE methods.
- **Prometheus remote write tuning**
  <https://prometheus.io/docs/practices/remote_write/>; the queue sizing
  and memory guidance used in 8g.
- **Prometheus configuration, the remote_write section**
  <https://prometheus.io/docs/prometheus/latest/configuration/configuration/>;
  every field the lab sets.
- **Prometheus storage**
  <https://prometheus.io/docs/prometheus/latest/storage/>; local storage is
  not clustered or replicated.
- **Prometheus FAQ, high availability**
  <https://prometheus.io/docs/introduction/faq/>; the identical-servers
  pattern and where deduplication happens.
- **VictoriaMetrics deduplication**
  <https://docs.victoriametrics.com/victoriametrics/single-server-victoriametrics/#deduplication>;
  the flag, the identical-label rule and the merge behaviour.
- **VictoriaMetrics with Prometheus**
  <https://docs.victoriametrics.com/victoriametrics/integrations/prometheus/>;
  the remote_write URL and the external label note.
- **VictoriaMetrics cluster**
  <https://docs.victoriametrics.com/victoriametrics/cluster-victoriametrics/>;
  vminsert, vmselect, vmstorage and replication.
- **Thanos Query deduplication**
  <https://thanos.io/tip/components/query.md/>; the replica label that
  Thanos dedups on.
- **Grafana Mimir HA deduplication**
  <https://grafana.com/docs/mimir/latest/configure/configure-high-availability-deduplication/>;
  the HA tracker and the `__replica__` label.
- **Grafana Mimir architecture**
  <https://grafana.com/docs/mimir/latest/get-started/about-grafana-mimir-architecture/>;
  the components and the object storage requirement.
- **OpenTelemetry Collector gateway deployment**
  <https://opentelemetry.io/docs/collector/deploy/gateway/>; the two-tier
  pattern: a load-balancing tier in front of a tail-sampling tier.
- **OpenTelemetry agent-to-gateway guide**
  <https://opentelemetry.io/docs/collector/deploy/other/agent-to-gateway/>;
  tail sampling on gateways only, and the single-gateway advice.
- **Tail sampling processor README**
  <https://github.com/open-telemetry/opentelemetry-collector-contrib/blob/main/processor/tailsamplingprocessor/README.md>;
  the same-Collector rule, `decision_wait` and `num_traces`.
- **Load-balancing exporter README**
  <https://github.com/open-telemetry/opentelemetry-collector-contrib/blob/main/exporter/loadbalancingexporter/README.md>;
  the `routing_key` values and the resolvers.
