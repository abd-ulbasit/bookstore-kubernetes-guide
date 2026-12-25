# 03: Tracing

> Distributed tracing concepts (trace/span/context propagation, **W3C
> traceparent**, head vs tail sampling), **OpenTelemetry** (SDK, auto vs
> manual instrumentation, the **OTel Collector**: receivers/processors/
> exporters), backends (Jaeger/Tempo/Grafana), trace↔log↔metric correlation
> via exemplars, **continuous profiling** (CPU and heap profiles with pprof,
> Pyroscope and Alloy), and sampling/overhead: applied by tracing a Bookstore
> checkout across storefront → orders → rabbitmq → payments-worker. A trace
> carries whatever the requests carried, so the chapter also covers the
> controls that keep span data from leaking. Profiling is the fourth signal:
> it says which function spends the CPU and the memory. Its steps use their
> own namespaces, separate from the Bookstore. The last steps run the
> Collector in two tiers, so that tail sampling sees whole traces.

**Estimated time:** ~30 min read · ~100 min hands-on

**Prerequisites:** [Part 06 ch.01](01-observability-metrics.md), metrics give p95, traces say *where* time went · [Part 06 ch.02](02-logging.md), trace IDs are the join key to logs · [Part 02 ch.02](../02-networking/02-services.md), the cross-service calls being traced · [Part 02 ch.06](../02-networking/06-network-policies.md), the policies in step 3

**You'll know after this:**

- explain traces, spans and W3C `traceparent` context propagation
- choose head sampling vs tail sampling for a given traffic shape
- deploy the OpenTelemetry Collector with receivers, processors and exporters
- keep personal data and tokens out of span attributes, and name the control
  that drops them
- correlate trace → log → metric via exemplars in Grafana / Tempo
- follow one Bookstore checkout across four services in a flamegraph
- take a CPU and heap profile of a Go service, read it with `go tool pprof`, and
  say what pull-mode profiling adds
- run the Collector in two tiers, and say why tail sampling needs trace-ID
  routing (step 9a)
- say where each millisecond of one request went, from curl and from its spans
  (step 10)

<!-- tags: observability, opentelemetry, day-2, security, profiling, collector, latency -->



## Why this exists

[Metrics](01-observability-metrics.md) say catalog's p95 is 800ms.
[Logs](02-logging.md) show one request erroring. Neither answers the question
that actually matters in a microservice system: **for this one slow checkout,
where did the time go: orders' Postgres write, the RabbitMQ publish, or the
payments-worker?** A latency histogram is an aggregate across all requests; a
log line is one event in one service. Only a **distributed trace** stitches
the *causal path of a single request across every service it touched* into one
timeline.

The Bookstore is now genuinely distributed: a checkout is
storefront → orders → (Postgres + RabbitMQ) → payments-worker. When it is
slow, "which hop?" is unanswerable from metrics/logs alone. Tracing is the
third observability pillar; with metrics and logs it completes the
[Observability](#further-reading) concern from *Production Kubernetes*.
Profiles are a fourth signal, and [steps 8a to 8g](#profiling-service) add
them.

## Mental model

- A **span** = one timed operation (an HTTP handler, a DB query, a queue
  publish) with a start/end, a name, attributes, and a status.
- A **trace** = a tree of spans sharing one `trace_id`; each span records its
  `parent_span_id`, so the spans reconstruct the call graph and timeline.
- **Context propagation** is the whole trick. Service A, handling a request,
  injects its trace context into the **outbound** call's headers; service B
  extracts it and makes its spans children of A's. The standard wire format
  is the **W3C `traceparent`** HTTP header
  (`traceparent: 00-<TRACE_ID>-<SPAN_ID>-<FLAGS>`). Without propagation you
  get disconnected single-service spans, not a trace. For async hops
  (orders → RabbitMQ → payments-worker) the context rides in the **message
  headers** instead of HTTP headers; same idea, different carrier.
- **Sampling** controls cost. **Head sampling**: decide at the trace's first
  span whether to record it (e.g. keep 10%), cheap, but you may discard the
  rare slow/errored trace. **Tail sampling**: buffer all spans and decide
  *after* the trace completes (e.g. keep 100% of errors and slow traces, 1%
  of the rest): far more useful, done in the **Collector**, costs memory.

**OpenTelemetry (OTel)** is the vendor-neutral standard tying this together:

- An **SDK** in each service creates/propagates spans. **Auto-instrumentation**
  wraps common libraries (HTTP server/client, DB driver, AMQP) so you get
  spans without touching business code; **manual** spans annotate
  domain-specific work.
- The **OTel Collector** is a separate Deployment/DaemonSet that **receives**
  telemetry (OTLP), **processes** it (batch, tail-sampling, attribute
  scrubbing; tail sampling needs every span of a trace in one replica, see
  [the two tiers](#collector-tiers)), and **exports** it to one or more
  backends. The app talks OTLP to the Collector and stays ignorant of the
  backend.
- **Backends** store and visualise traces: **Jaeger**, **Grafana Tempo**
  (label-indexed, Loki-like, pairs with Grafana), or a cloud APM.

> **Honesty up front (as [ch.01](01-observability-metrics.md) was about
> illustrative ConfigMap keys).** The Bookstore demo binaries
> (`app/*/main.go`) are intentionally tiny: they export Prometheus metrics and
> JSON logs but are **not** wired with the OTel SDK, so they do not emit spans
> today. This chapter is therefore honest about what is *runnable* vs
> *illustrative*: you will run a real Collector + Tempo and see them healthy,
> and the **instrumentation approach + collector config + how the trace would
> look** are shown faithfully and accurately, but a fully populated checkout
> trace requires adding the OTel SDK to the services (sketched in step 3),
> which is beyond these deliberately minimal teaching binaries. Everything
> claimed to be runnable is; everything illustrative is labelled as such.

## Threats and controls

A trace records what each request carried, so it is only as safe as its
contents. These threats belong to tracing. Log lines belong to
[06.02](02-logging.md).

| Threat | Control taught here | Goes deeper |
|---|---|---|
| A span attribute holds personal data or a token, and the trace store keeps it for everyone who can query traces | The app puts IDs in attributes, not values. The Collector deletes known keys and redacts matching values before export: [the pipeline](#collector-pipeline) | [03.02](../03-config-and-storage/02-secrets.md) for secret handling, [06.02](02-logging.md) for logs |
| Any Pod in the cluster can send spans. The OTLP receiver accepts any sender that can reach it, so a neighbour can flood the Collector or plant fake spans | [A NetworkPolicy that admits only Pods labelled as the services that emit spans](#netpol) | [02.06](../02-networking/06-network-policies.md) |
| Spans cross the pod network in cleartext, so anything that can observe that traffic reads them | [TLS on the OTLP receivers and on the Collector-to-Tempo hop](#tracing-namespace) | [11.04](../11-advanced-production-patterns/04-service-mesh.md) for workload mTLS |
| A caller outside the cluster sends its own `traceparent` or `baggage`, and that context reaches every service the request touches | [Start a new trace at the public edge, and propagate only the trace context](#propagation) | This chapter. [13.07](../13-grand-capstone-bookstore-platform/07-edge-gateway-waf-rate-limiting.md) covers the edge itself |
| A profile endpoint (`/debug/pprof`) is reachable from neighbours or published, and it shows code paths and allocation sites | [A NetworkPolicy that admits only the scraper](#profiling-exposure), and `kubectl port-forward` for people | This chapter. The Go docs carry no exposure warning, so the rule is the guide's own |
| The Collector's debug exporter prints every span it receives, with peer addresses and URLs, to its log, and anyone who can read that log reads them | [Use it in a lab only, and read the note on the debug exporter in step 10b](#timing-rig) | This chapter. The debug exporter README |
| Tail sampling runs on more than one Collector replica, so a gateway decides on part of a trace and drops the span that explains an error | [Route by trace ID in an agent tier](#collector-tiers), and [fence the tiers with NetworkPolicies](#collector-manifests) | This chapter. The loadbalancing exporter and tail sampling READMEs |

The Collector is a backstop, not the first line. A service should not write
a value into an attribute at all. The Collector's rules catch only the keys
and patterns they name, so a new field needs a rule before it can be
trusted.

The NetworkPolicy trusts the `app` label, which any Pod that can set its own
labels can change. It stops neighbours from sending spans, but a workload in
the namespace that lies about its label gets through. Step 4 flips the label
to show both directions.

## Diagrams

### A Bookstore checkout as a span tree (Mermaid, sequence)

```mermaid
sequenceDiagram
    autonumber
    participant U as User
    participant SF as storefront
    participant OR as orders
    participant PG as postgres
    participant MQ as rabbitmq
    participant PW as payments-worker
    U->>SF: POST /checkout (new trace_id T)
    Note over SF: span A "storefront /checkout"<br/>traceparent: T-A
    SF->>OR: POST /orders (header traceparent: T-A)
    Note over OR: span B "orders /orders"<br/>parent=A
    OR->>PG: INSERT orders
    Note over PG: span C "db.insert"<br/>parent=B
    OR->>MQ: publish "orders" (traceparent in msg headers)
    Note over MQ: span D "amqp.publish"<br/>parent=B
    OR-->>SF: 201 Created
    SF-->>U: 200 OK
    MQ-->>PW: deliver msg (extract traceparent)
    Note over PW: span E "payments-worker process"<br/>parent=D (linked across async hop)
```

### The span tree + the OTel pipeline (ASCII)

```
 TRACE  trace_id = T  (one checkout)
   span A  storefront /checkout                 [###############]  120ms
     span B  orders /orders                       [#########]       70ms
       span C  postgres INSERT orders               [##]            12ms
       span D  rabbitmq publish "orders"             [#]             4ms
     (async, same trace via msg-header propagation)
   span E  payments-worker process payment          [####]         25ms  parent=D

 OTEL PIPELINE          (one Collector, as in step 2; TLS on both arrows)
   [app + OTel SDK] --OTLP--> [OTel Collector] --OTLP--> [Tempo]
                               receivers: otlp (4317, 4318)
                               processors: memory_limiter, tail_sampling,
                                           redaction, attributes, batch
                               exporters : otlp (to Tempo, CA-verified)
   App knows ONLY the Collector endpoint (OTEL_EXPORTER_OTLP_ENDPOINT);
   swapping the backend is a Collector change, not an app change.
```

The picture shows one Collector replica. Tail sampling needs every span of a
trace in one instance. For two tiers, see [step 9a](#collector-tiers).

## Hands-on with the Bookstore

**Assumed working directory: the guide repo root (`full-guide/`).**

We will: (1) create the `tracing` namespace and the TLS material its workloads
mount; (2) deploy **Tempo** and the **OpenTelemetry Collector** with pinned
charts; (3) lock the namespace down with NetworkPolicies; (4) send spans from a
service that emits them, and from one that must be refused; (5) check what
Tempo stores; (6) read the instrumentation the Go services would need, being
explicit about what is runnable and what is illustrative; (7) correlate traces
with logs and metrics, which is prose only; (8) take CPU and heap profiles of
a Go service, scrape them with Alloy into Pyroscope, and read a stored profile
(steps 8a to 8g); (9) run the Collector in two tiers, so that tail
sampling sees whole traces (steps 9a to 9h); and (10) time one request
from outside with curl and from inside with its spans (steps 10a to 10g).

**Tier A.** Run these steps on a kind cluster you own. They create namespaces
and Secrets, so no shared cluster is safe for them. The output blocks below
were captured on a lab cluster whose node has a different name, in namespaces
named with a prefix. The commands here use the names in the text.

Steps 8a to 8g are the exception to that last sentence, and they do not need
steps 1 to 6. They use their own namespaces, `p06-03-profiling` and
`p06-03-prof-probe`, and their commands carry those names, so each output
line can be read against the text. They were recorded in a separate run, later
than steps 1 to 6, by the script
`examples/security-lab/labs/06-03-profiling.sh` on a GitHub-hosted runner,
through the generic job of `lab-on-runner.yml`, in
[run 50907891953](https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/50907891953).
The transcript is `examples/security-lab/evidence/06-03.txt`, and the second
header in it lists the cluster and the image versions: Pyroscope 2.5.1, Alloy
v1.22.1, golang 1.27.5 for `go tool pprof`, profilecli 2.5.1 and the curl
8.10.1 image from step 4. It also lists the problems that six earlier runs of
the script found. The recording is the eighth run, the first on a runner, and
it exited 0. The steps need
`kubectl`, `docker`, `curl`, `jq` and `sha256sum` (or `shasum`) on your
machine. The script refuses to run unless that machine is Linux on amd64, and
unless the Docker engine is local, because the `go` helper in step 8c mounts a
local directory into a container.

Steps 9a to 9h are the other kind. They were recorded on a GitHub-hosted
runner, through the generic job of `lab-on-runner.yml`, by running
`examples/security-lab/labs/06-03-collector.sh`. The script makes its own
two-node kind cluster, so these steps need none of steps 1 to 8. They need
`docker`, because kind runs its nodes as containers, and `curl` and
`sha256sum` (or `shasum`). The run is
[run 50331599261](https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/50331599261),
attempt 1, and it exited 0. The third header in the transcript lists the
runner: Ubuntu 26.04.1 LTS, a machine with 4 vCPU and about 15 GiB of memory,
and Docker 29.4.2. It also lists the problems that five earlier runs found.

Steps 10a to 10g are a third kind. They were recorded on a GitHub-hosted
runner by running `examples/security-lab/labs/06-03-timing.sh`. The script
makes its own one-node kind cluster, so these steps need none of steps 1 to
9. They need `docker`, because kind runs its node as a container, and
`curl`, `openssl` and `sha256sum` (or `shasum`). The run is
[run 50851978913](https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/50851978913),
attempt 1, and it exited 0 with six checks passing. The fourth header in the
transcript lists the runner: Ubuntu 26.04.1 LTS, a machine with 4 vCPU, and
Docker 29.4.2. It also lists OpenSSL 3.5.5, Envoy v1.40.2, Collector 0.167.0
and curl 8.10.1, and what four earlier runs found. The first run lost the line
ends of the curl format file, so its helpers found no spans, and one of its
checks passed on empty numbers. The second run was the same script without
the line that prints how long the spans took to arrive, and the third added
that line. The fourth got curl exit code 7 in step 10b. After a review the
label of the check of each hop's own time changed, and this recording
replaced the third run's.

**Start here directly.** From the repository root, `make lab-start CH=06.03`
brings a local kind cluster to step 1, with step 0 done
([how it works](../examples/labs/README.md)). It covers steps 1 to 5.

### 0. Prerequisites (self-bootstrapping)

Bring up the cluster + Bookstore as in
[ch.01 step 0](01-observability-metrics.md) (namespace → SAs → config/secret →
priorityclasses → workloads → Services; images built and `kind load`ed). For
the async path also apply rabbitmq, the worker, and the network policy:

```sh
kubectl apply -f examples/bookstore/raw-manifests/13-rabbitmq.yaml
kubectl apply -f examples/bookstore/raw-manifests/19-payments-worker-deploy.yaml
kubectl apply -f examples/bookstore/raw-manifests/60-networkpolicy.yaml   # if a policy CNI runs
kubectl rollout status deployment/payments-worker -n bookstore
```

### 1. The namespace and the TLS material {#tracing-namespace}

Telemetry infrastructure runs in its own `tracing` namespace, as the metrics
and logging stacks do. The namespace enforces `restricted` like every other
workload namespace, as the
[baseline](../01-core-workloads/01-pods.md#baseline-namespace) asks.

```sh
kubectl apply -f - <<'EOF'
apiVersion: v1
kind: Namespace
metadata:
  name: tracing
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/warn: restricted
EOF
```

Span data crosses two hops, so both use TLS. This lab signs its own
certificates with a CA it creates. A platform should use the CA it already
trusts; [11.04](../11-advanced-production-patterns/04-service-mesh.md) covers
workload identity. Keep `ca.key` on your machine, since no cluster object
needs it. The Collector gets `ca.crt` to check Tempo's certificate, and the
services that send spans get it in step 4.

```sh
mkdir -p tls && cd tls
openssl req -x509 -newkey rsa:2048 -nodes -days 30 -subj "/CN=tracing-lab-ca" \
  -keyout ca.key -out ca.crt
printf 'subjectAltName=DNS:tempo.tracing.svc.cluster.local,DNS:tempo.tracing.svc,DNS:tempo\n' > san-tempo.cnf
printf 'subjectAltName=DNS:otel-collector-opentelemetry-collector.tracing.svc.cluster.local,DNS:otel-collector-opentelemetry-collector.tracing.svc,DNS:localhost\n' > san-otel.cnf
for name in tempo otel; do
  openssl req -newkey rsa:2048 -nodes -subj "/CN=$name" \
    -keyout $name.key -out $name.csr
  openssl x509 -req -in $name.csr -CA ca.crt -CAkey ca.key -CAcreateserial \
    -days 30 -extfile san-$name.cnf -out $name.crt
done

kubectl -n tracing create secret generic tempo-tls \
  --from-file=tls.crt=tempo.crt --from-file=tls.key=tempo.key
kubectl -n tracing create secret generic otel-collector-tls \
  --from-file=tls.crt=otel.crt --from-file=tls.key=otel.key \
  --from-file=ca.crt=ca.crt
cd ..   # back to full-guide/, where the next steps save their files
```

The Collector's certificate also lists `localhost`, for a manual test over
`kubectl port-forward`. Tempo's certificate names only the in-cluster Service.

### 2. Tempo and the Collector from pinned charts {#pinned-charts}

Two pinned charts are used here: `grafana/tempo` 1.24.4 (Tempo 2.9.0) and
`open-telemetry/opentelemetry-collector` 0.178.1 (collector 0.163.2, the
contrib image). Each image is pinned by digest, with the tag kept beside it.
The Tempo chart has no digest field, so its `tag` carries `tag@digest`.

```sh
helm repo add grafana https://grafana.github.io/helm-charts
helm repo add open-telemetry https://open-telemetry.github.io/opentelemetry-helm-charts
helm repo update

```

Tempo reads its settings from the values file below. Save it as
`tempo-values.yaml`:

```yaml
tempo:
  tag: "2.9.0@sha256:65a5789759435f1ef696f1953258b9bbdb18eb571d5ce711ff812d2e128288a4"
  securityContext:
    allowPrivilegeEscalation: false
    readOnlyRootFilesystem: true
    capabilities:
      drop: ["ALL"]
  resources:
    requests: { cpu: 100m, memory: 256Mi }
    limits: { memory: 512Mi }
  extraVolumeMounts:
    - name: data
      mountPath: /var/tempo
    - name: tls
      mountPath: /etc/tempo/tls
      readOnly: true
    - name: tmp
      mountPath: /tmp
  receivers:
    otlp:
      protocols:
        grpc:
          endpoint: 0.0.0.0:4317
          tls:
            cert_file: /etc/tempo/tls/tls.crt
            key_file: /etc/tempo/tls/tls.key
        http: null
securityContext:
  seccompProfile:
    type: RuntimeDefault
serviceAccount:
  automountServiceAccountToken: false
extraVolumes:
  - name: data
    emptyDir: {}
  - name: tls
    secret:
      secretName: tempo-tls
      defaultMode: 0440
  - name: tmp
    emptyDir: {}
```

The root filesystem is read-only, so Tempo writes its trace blocks and WAL to
an `emptyDir` at `/var/tempo`, and `/tmp` is one too. The chart keeps its
Jaeger receivers enabled, because its Service template reads their settings
and a `null` there breaks the render. Step 3 closes their
ports. The TLS key is mode `0440`, and the pod's `fsGroup` lets the Tempo
group read it.

```sh
helm install tempo grafana/tempo --version 1.24.4 \
  --namespace tracing -f tempo-values.yaml --wait
```

Helm prints `level=WARN msg="this chart is deprecated"` for this chart. It
still installs and renders, which is why this chapter pins it. Check the
chart's repository for a replacement before you keep it on a cluster you run.

The Collector takes the values file below. Save it as `otel-values.yaml`:

```yaml
mode: deployment
image:
  repository: otel/opentelemetry-collector-contrib
  tag: "0.163.2"
  digest: "sha256:7f22d2a6748110ffb6a59bc0df448bccbf501cdb667d610ede4c61d3863d5849"
podSecurityContext:
  runAsNonRoot: true
  runAsUser: 10001
  runAsGroup: 10001
  fsGroup: 10001
  seccompProfile:
    type: RuntimeDefault
securityContext:
  allowPrivilegeEscalation: false
  readOnlyRootFilesystem: true
  capabilities:
    drop: ["ALL"]
serviceAccount:
  automountServiceAccountToken: false
resources:
  requests: { cpu: 100m, memory: 128Mi }
  limits: { memory: 256Mi }
extraVolumes:
  - name: tls
    secret:
      secretName: otel-collector-tls
      defaultMode: 0440
  - name: tmp
    emptyDir: {}
extraVolumeMounts:
  - name: tls
    mountPath: /etc/otel/tls
    readOnly: true
  - name: tmp
    mountPath: /tmp
ports:
  jaeger-compact:
    enabled: false
  jaeger-thrift:
    enabled: false
  jaeger-grpc:
    enabled: false
  zipkin:
    enabled: false
config:
  receivers:
    jaeger: null
    zipkin: null
    prometheus: null
    otlp:
      protocols:
        grpc:
          tls:
            cert_file: /etc/otel/tls/tls.crt
            key_file: /etc/otel/tls/tls.key
        http:
          tls:
            cert_file: /etc/otel/tls/tls.crt
            key_file: /etc/otel/tls/tls.key
  processors:
    tail_sampling:
      decision_wait: 10s
      policies:
        - name: errors
          type: status_code
          status_code: { status_codes: [ERROR] }
        - name: slow
          type: latency
          latency: { threshold_ms: 500 }
        - name: sample-rest
          type: probabilistic
          probabilistic: { sampling_percentage: 5 }
    redaction:
      allow_all_keys: false         # drop every key the list does not name
      allowed_keys:
        - service.name
        - http.route
        - http.method
        - order.id
        - note
      blocked_values:
        - '\b4[0-9]{3}[ -]?[0-9]{4}[ -]?[0-9]{4}[ -]?[0-9]{4}\b'
        - 'Bearer [A-Za-z0-9._~+/=-]+'
    attributes:
      actions:
        - { key: user.name, action: delete }
        - { key: db.statement, action: delete }
        - { key: http.request.header.authorization, action: delete }
        - { key: http.request.header.cookie, action: delete }
  exporters:
    debug: null
    otlp_grpc:
      endpoint: tempo.tracing.svc.cluster.local:4317
      tls:
        ca_file: /etc/otel/tls/ca.crt
  service:
    pipelines:
      logs: null
      metrics: null
      traces:
        receivers: [otlp]
        processors: [memory_limiter, tail_sampling, redaction, attributes, batch]
        exporters: [otlp_grpc]
```

The values replace the chart's default pipelines, so only traces remain and
only OTLP enters them. The exporter checks Tempo's certificate against
`ca.crt`, and nothing in the file turns that check off. The Service exposes
only 4317 and 4318.

```sh
helm install otel-collector open-telemetry/opentelemetry-collector --version 0.178.1 \
  --namespace tracing -f otel-values.yaml --wait
kubectl get pods -n tracing
```

<!-- gate: output -->
```
NAME                                                      READY   STATUS    RESTARTS   AGE
otel-collector-opentelemetry-collector-786d98f47b-2qmcm   1/1     Running   0          85s
tempo-0                                                   1/1     Running   0          37m
```

Both Pods should reach `1/1 Running`. The Collector now listens for OTLP on
`:4317` (gRPC) and `:4318` (HTTP, the port the services use) and forwards
spans to Tempo. A Running Pod only shows that the process started. Add Tempo
as a datasource in Grafana from [06.01](01-observability-metrics.md) at
`http://tempo.tracing.svc.cluster.local:3200` and query a trace to see the
pipeline work end to end. That query API stays plaintext inside the
namespace in this chapter. Step 3 admits only Grafana to it, and encrypting
it belongs with the workload TLS in
[11.04](../11-advanced-production-patterns/04-service-mesh.md).

### The Collector pipeline {#collector-pipeline}

The Collector's value is its processors. The app emits OTLP, and the
Collector samples, scrubs and batches centrally. The traces pipeline in the
values file runs these processors, in this order:

- `memory_limiter` refuses data before the Collector runs out of memory.
- `tail_sampling` holds each trace for `decision_wait` and then keeps every
  trace with an error, every trace over 500 ms, and 5% of the rest. It needs
  every span of a trace in one instance. One replica has that, and several
  replicas do not (see [step 9c](#collector-split)).
- `redaction` removes every attribute whose key is not in `allowed_keys`.
  Then it replaces any remaining value that matches a `blocked_values`
  pattern with `****`, the processor's default masking string. The allow-list
  runs first, so an unlisted key never reaches the value patterns. The two
  patterns here match a card-number shape and a bearer token wherever they
  appear inside a kept key.
- `attributes` deletes the keys it lists. The allow-list already drops them,
  so this is a second guard: a span has no use for a customer name, a SQL
  statement or an Authorization header, and a later edit to the allow-list
  must not bring them back.
- `batch` amortises the export.

Scrubbing runs after sampling, so the sampling policies see the unscrubbed
trace. They read only status and duration, which hold no personal data. Only
the Collector sees every span of a trace, which is why sampling and scrubbing
live here and not in each service.

### 3. Close the namespace with NetworkPolicies {#netpol}

The default-deny policy stops every Pod in `tracing` from talking in either
direction. The rules after it open only the edges that spans need, and each
edge gets a rule on both ends, as
[02.06](../02-networking/06-network-policies.md) explains. The rules below
admit three things:

- Spans from the Bookstore services that emit them, on the Collector's HTTP
  port 4318. The services send OTLP over HTTP, so the Collector's gRPC port
  4317 stays closed to them. The namespace selector and the `app` selector sit
  in one `from` entry, so both must match.
- The Collector's traffic to Tempo on 4317, admitted at both ends.
- Grafana's queries to Tempo on 3200, from the `monitoring` namespace.

```yaml
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny-all
  namespace: tracing
spec:
  podSelector: {}
  policyTypes: ["Ingress", "Egress"]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-dns-egress
  namespace: tracing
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
        - { protocol: UDP, port: 53 }
        - { protocol: TCP, port: 53 }
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-spans-into-collector
  namespace: tracing
spec:
  podSelector:
    matchLabels:
      app.kubernetes.io/name: opentelemetry-collector
  policyTypes: ["Ingress"]
  ingress:
    - from:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: bookstore
          podSelector:
            matchExpressions:
              - key: app
                operator: In
                values: ["storefront", "orders", "payments-worker"]
      ports:
        - { protocol: TCP, port: 4318 }
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-collector-egress-to-tempo
  namespace: tracing
spec:
  podSelector:
    matchLabels:
      app.kubernetes.io/name: opentelemetry-collector
  policyTypes: ["Egress"]
  egress:
    - to:
        - podSelector:
            matchLabels:
              app.kubernetes.io/name: tempo
      ports:
        - { protocol: TCP, port: 4317 }
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-collector-and-grafana-into-tempo
  namespace: tracing
spec:
  podSelector:
    matchLabels:
      app.kubernetes.io/name: tempo
  policyTypes: ["Ingress"]
  ingress:
    - from:
        - podSelector:
            matchLabels:
              app.kubernetes.io/name: opentelemetry-collector
      ports:
        - { protocol: TCP, port: 4317 }
    - from:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: monitoring
          podSelector:
            matchLabels:
              app.kubernetes.io/name: grafana
      ports:
        - { protocol: TCP, port: 3200 }
```

Save the file as `netpol.yaml` and apply it:

```sh
kubectl apply -f netpol.yaml
kubectl get networkpolicy -n tracing
```

<!-- gate: output -->
```
NAME                                     POD-SELECTOR                                     AGE
allow-collector-and-grafana-into-tempo   app.kubernetes.io/name=tempo                     0s
allow-collector-egress-to-tempo          app.kubernetes.io/name=opentelemetry-collector   0s
allow-dns-egress                         <none>                                           0s
allow-spans-into-collector               app.kubernetes.io/name=opentelemetry-collector   0s
default-deny-all                         <none>                                           0s
```

Tempo's Service still lists the Jaeger and OpenCensus ports, and Tempo still
listens on the Jaeger ones. None of them is admitted, so the policy is what
keeps them closed. The lab's kind cluster enforces these rules, as step 4
shows. A cluster whose CNI ignores NetworkPolicy accepts the same objects and
enforces nothing, so check enforcement before you rely on the rules.

### 4. Send spans from a service that emits them {#send-spans}

Each service that exports spans needs the CA, so copy `ca.crt` into the
`bookstore` namespace:

```sh
kubectl -n bookstore create secret generic otel-ca --from-file=ca.crt=tls/ca.crt
```

A stand-in Pod labelled `app: orders` plays the orders service. It has its own
ServiceAccount, runs as the curl image's `curl_user` (UID 100), and mounts the
CA:

```yaml
apiVersion: v1
kind: ServiceAccount
metadata:
  name: span-sender
  namespace: bookstore
automountServiceAccountToken: false
---
apiVersion: v1
kind: Pod
metadata:
  name: span-sender
  namespace: bookstore
  labels:
    app: orders
spec:
  serviceAccountName: span-sender
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 100
    runAsGroup: 101
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: sender
      image: curlimages/curl@sha256:d9b4541e214bcd85196d6e92e2753ac6d0ea699f0af5741f8c6cccbfcf00ef4b # curlimages/curl:8.10.1
      command: ["sleep", "3600"]
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
      resources:
        requests: { cpu: 10m, memory: 16Mi }
        limits: { memory: 64Mi }
      volumeMounts:
        - name: tmp
          mountPath: /tmp
        - name: otel-ca
          mountPath: /etc/otel/ca
          readOnly: true
  volumes:
    - name: tmp
      emptyDir: {}
    - name: otel-ca
      secret:
        secretName: otel-ca
        defaultMode: 0444
```

Save the file as `span-sender.yaml`, apply it, and send one span. The payload
is a slow `POST /orders` span, 800 ms long, that carries three things a span
should never hold: a customer name, a bearer token and a card number in free
text:

```json
{
  "resourceSpans": [
    {
      "resource": {
        "attributes": [
          { "key": "service.name", "value": { "stringValue": "orders" } }
        ]
      },
      "scopeSpans": [
        {
          "spans": [
            {
              "traceId": "4bf92f3577b34da6a3ce929d0e0e4736",
              "spanId": "00f067aa0ba902b7",
              "name": "POST /orders",
              "kind": 2,
              "startTimeUnixNano": "1793443200000000000",
              "endTimeUnixNano": "1793443200800000000",
              "attributes": [
                { "key": "http.route", "value": { "stringValue": "/orders" } },
                { "key": "order.id", "value": { "stringValue": "ord_1042" } },
                { "key": "user.name", "value": { "stringValue": "Jane Doe" } },
                { "key": "http.request.header.authorization", "value": { "stringValue": "Bearer lab-token-not-real" } },
                { "key": "note", "value": { "stringValue": "refund for card 4111 1111 1111 1111" } }
              ]
            }
          ]
        }
      ]
    }
  ]
}
```

Save the JSON block above as `span.json`.

```sh
kubectl apply -f span-sender.yaml
kubectl wait --for=condition=Ready pod/span-sender -n bookstore --timeout=120s
kubectl cp span.json bookstore/span-sender:/tmp/span.json
kubectl exec -n bookstore span-sender -- curl -sS --max-time 10 \
  --cacert /etc/otel/ca/ca.crt -H 'Content-Type: application/json' \
  --data @/tmp/span.json \
  https://otel-collector-opentelemetry-collector.tracing.svc.cluster.local:4318/v1/traces
```

<!-- gate: output -->
```
{"partialSuccess":{}}
```

The Collector accepted the span. Now make the same Pod look like the catalog
service. This step is a deliberate failure: the policy admits only the three
emitting services. The Bookstore's egress rule for spans, in
`60-networkpolicy.yaml`, selects only those three too, so this request is
stopped before it leaves.

```sh
kubectl label pod span-sender -n bookstore app=catalog --overwrite
kubectl exec -n bookstore span-sender -- sleep 20
kubectl exec -n bookstore span-sender -- curl -sS --max-time 10 \
  --cacert /etc/otel/ca/ca.crt -H 'Content-Type: application/json' \
  --data @/tmp/span.json \
  https://otel-collector-opentelemetry-collector.tracing.svc.cluster.local:4318/v1/traces
```

<!-- gate: output -->
```
curl: (28) Connection timed out after 10001 milliseconds
```

The refusal is silent. curl gets no reply and waits out its timeout. The
`sleep` matters. In the lab, a request sent straight after the label change
still got through, and the same request sent after the 20-second wait timed
out. Restore the label, and the same request succeeds again:

```sh
kubectl label pod span-sender -n bookstore app=orders --overwrite
```

### 5. Check what Tempo stores {#what-tempo-stores}

Query the trace through a port-forward, and print only the attribute keys and
values:

```sh
kubectl -n tracing port-forward svc/tempo 3200:3200 &
sleep 3   # the port-forward needs a moment before it listens
curl -s http://localhost:3200/api/traces/4bf92f3577b34da6a3ce929d0e0e4736 \
  | grep -o '"key":"[^"]*"\|"stringValue":"[^"]*"'
kill %1
```

<!-- gate: output -->
```
"key":"service.name"
"stringValue":"orders"
"key":"http.route"
"stringValue":"/orders"
"key":"order.id"
"stringValue":"ord_1042"
"key":"note"
"stringValue":"refund for card ****"
```

The customer name and the Authorization header are gone. The `note` value keeps
its text, with the card number masked. The Collector did all of this, before
Tempo stored anything. This lab resent the span on purpose while testing, so the trace
holds several identical copies. A real service sends each span once.

Tempo still listens on Jaeger ingest ports. The probe below runs from a Pod
in a `probe` namespace of its own. That namespace has no NetworkPolicy, so the
Pod's egress is open, and only Tempo's ingress rules decide whether the
connection gets in. Port 14250 is not in them.

```sh
kubectl apply -f - <<'EOF'
apiVersion: v1
kind: Namespace
metadata:
  name: probe
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/warn: restricted
EOF
```

Save this Pod as `probe.yaml`:

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: probe
  namespace: probe
spec:
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 100
    runAsGroup: 101
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: probe
      image: curlimages/curl@sha256:d9b4541e214bcd85196d6e92e2753ac6d0ea699f0af5741f8c6cccbfcf00ef4b # curlimages/curl:8.10.1
      command: ["sleep", "3600"]
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
      resources:
        requests: { cpu: 10m, memory: 16Mi }
        limits: { memory: 64Mi }
      volumeMounts:
        - name: tmp
          mountPath: /tmp
  volumes:
    - name: tmp
      emptyDir: {}
```

```sh
kubectl apply -f probe.yaml
kubectl wait --for=condition=Ready pod/probe -n probe --timeout=120s
kubectl exec -n probe probe -- sh -c 'nc -z -w 5 tempo.tracing.svc.cluster.local 14250; echo "nc exit $?"'
```

<!-- gate: output -->
```
nc exit 1
```

Tempo's log names the listeners it started. The Jaeger ones are among them:

```sh
kubectl logs -n tracing tempo-0 | grep "Starting .*server"
```

<!-- gate: output -->
```
ts=2026-10-31T03:02:29Z level=info msg="Starting GRPC server" component=tempo endpoint=0.0.0.0:4317
ts=2026-10-31T03:02:29Z level=info msg="Starting UDP server for Binary Thrift" component=tempo endpoint=0.0.0.0:6832
ts=2026-10-31T03:02:29Z level=info msg="Starting UDP server for Compact Thrift" component=tempo endpoint=0.0.0.0:6831
ts=2026-10-31T03:02:29Z level=info msg="Starting HTTP server for Jaeger Thrift" component=tempo endpoint=0.0.0.0:14268
ts=2026-10-31T03:02:29Z level=info msg="Starting gRPC server for Jaeger Protobuf" component=tempo endpoint=0.0.0.0:14250
```

**Check your work.** From the repository root, `make lab-check CH=06.03` tells
you which points of this lab are done and which are not yet.
It covers steps 1 to 5.

### 6. How the Go services would emit spans (illustrative) {#propagation}

The original demo binaries still emit no spans (stated above). The repaired
orders service of
[chapter 20.01](../20-services-behind-the-platform/01-a-go-service-that-survives-production.md)
does, and carries the trace context through RabbitMQ to a consumer. The
minimal way to add spans keeps the backend out of the code: OTel is configured
through the environment.

1. **Add the SDK and auto-instrumentation** to each service: the
   `go.opentelemetry.io/otel` SDK, `otelhttp` (wraps the `net/http` server and
   client, which covers storefront→orders and the HTTP handlers), and `otelsql`
   plus the AMQP propagation helpers for the Postgres and RabbitMQ hops.
2. **Configure the exporter through the environment.** The endpoint is HTTPS,
   and the CA comes from the `otel-ca` Secret of step 4, mounted read-only at
   `/etc/otel/ca` the way the sender mounts it. The container env, as a
   fragment:

   ```yaml
   env:
     - name: OTEL_EXPORTER_OTLP_ENDPOINT
       value: "https://otel-collector-opentelemetry-collector.tracing.svc.cluster.local:4318"
     - name: OTEL_EXPORTER_OTLP_CERTIFICATE
       value: "/etc/otel/ca/ca.crt"
     - name: OTEL_SERVICE_NAME
       value: "orders"                       # per service
     - name: OTEL_PROPAGATORS
       value: "tracecontext"                 # no baggage, see below
     - name: OTEL_TRACES_SAMPLER
       value: "parentbased_always_on"        # the Collector samples
   ```

   `OTEL_PROPAGATORS` defaults to `tracecontext,baggage`. Baggage carries
   arbitrary key and value pairs to every service the request reaches, so the
   Bookstore leaves it out. Turn it on only for a value a downstream service
   must read, and never for personal data.

3. **Start a new trace at the public edge.** The storefront is the first
   service an outside caller reaches. Its inbound handler must not adopt a
   `traceparent` from outside. Otherwise the caller chooses the trace ID, or
   joins its request to a trace that belongs to someone else.
   `otelhttp.WithPublicEndpointFn` links the incoming context to the new span
   instead of making it the parent. The predicate lets the storefront return
   true for requests from outside the cluster and keep the parent relationship
   for calls from inside. The
   [otelhttp package docs](https://pkg.go.dev/go.opentelemetry.io/contrib/instrumentation/net/http/otelhttp)
   describe the option.
4. **Propagation is automatic inside the cluster.** Each service's outbound
   client injects `traceparent`, and its server extracts it. For the async hop,
   orders writes the trace context into the AMQP message headers on publish,
   and payments-worker reads it on consume. That turns span D and span E into
   one trace across the queue, the dashed link in the diagram. Once a service
   emits spans, its egress rule in `60-networkpolicy.yaml` also needs port 4318
   toward the `tracing` namespace. The example has that rule: `allow-span-egress` admits storefront, orders and
payments-worker to the Collector on 4318 and nothing else.

With that, a checkout produces the span tree shown above; in Grafana →
Explore → Tempo you would search by trace ID (or by service/duration) and see
storefront→orders→postgres→rabbitmq→payments-worker on one timeline, each hop's
latency explicit. This subsection is the *approach*, faithfully accurate to how
OTel-Go works; wiring it into these deliberately tiny binaries is left as the
illustrative step (the guide keeps the demo apps minimal on purpose).

### 7. Correlating traces with logs and metrics

The payoff of one shared `trace_id`:

- **Trace → logs:** include `trace_id`/`span_id` as fields in the
  [structured logs](02-logging.md) (`slog` already emits JSON; add the IDs
  from the span context). In Grafana, "View logs for this span" pivots
  straight to the matching Loki lines.
- **Metrics → trace (exemplars):** Prometheus histograms can carry
  **exemplars**: a sampled `trace_id` attached to a bucket observation. On
  the [ch.01](01-observability-metrics.md) latency panel you click the dot at
  p99 and jump to *an actual slow trace*, not just the number. This is the
  metric↔trace bridge.

### 8a. Profiles, the fourth signal {#profiling-service}

**Run it with its script.** The blocks in steps 8a to 8g show what
[labs/06-03-profiling.sh](../examples/security-lab/labs/06-03-profiling.sh)
runs, so do not paste them as they stand.
From the root of the repository:
`bash full-guide/examples/security-lab/labs/06-03-profiling.sh`.
It needs Linux on amd64 and a `kind-` context on a cluster you own.

Metrics say that a service is slow. Logs say what one request did. A trace
says where that request spent its time across services. None of the three
says which function burns the CPU or which allocation holds the memory. A
profile does. It is a sample of the call stacks of a running program, so you
can see where the time and the memory went.

A profile is collected by sampling, not by recording every call. Go's CPU
profiler stops the program about 100 times a second and records the stacks it
finds ([go.dev/blog/pprof](https://go.dev/blog/pprof)).

Profiling is safe in production, but the Go diagnostics guide says that some
profiles, the CPU profile among them, add cost. It also says to collect only
one profile at a time
([go.dev/doc/diagnostics](https://go.dev/doc/diagnostics)). The production
notes at the end of this chapter come back to both points.

This step runs Pyroscope 2.5.1 in single-binary mode. Pyroscope is a Go
program that serves `net/http/pprof`, so it stands in for a Go service that
exposes pprof. It is also the store: in step 8d, Alloy scrapes the service
and Pyroscope keeps the profiles. Here the service and the store are one
program, which is a lab shortcut. With your own service, only the scrape
target changes.

Steps 8a to 8g run on a kind cluster you own, like the rest of this chapter's
hands-on. The lab script refuses any other kubectl context. Its namespaces
are `p06-03-profiling` and `p06-03-prof-probe`. The output below was recorded
with those names, and the commands use them too, so each line can be checked
against the text.

This step applies three manifests. The two workload manifests, here and in
8d and 8f, carry the [baseline](../01-core-workloads/01-pods.md#baseline) in
full.

`namespaces.yaml` labels both namespaces `restricted`:

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: p06-03-profiling
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/warn: restricted
---
apiVersion: v1
kind: Namespace
metadata:
  name: p06-03-prof-probe
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/warn: restricted
```

`policies.yaml` sets default deny in both namespaces. The profiling namespace
then admits only what it needs: Pyroscope accepts port 4040 only from Alloy,
and Alloy sends only to Pyroscope and to DNS. The probe namespace may send
only to the profiling port and to DNS. The two policies named
`default-deny-all` have the same name in different namespaces, which is
allowed.

```yaml
# The profiling namespace: nothing in, nothing out, then three explicit allows.
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny-all
  namespace: p06-03-profiling
spec:
  podSelector: {}
  policyTypes: ["Ingress", "Egress"]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: pyroscope-from-alloy
  namespace: p06-03-profiling
spec:
  podSelector:
    matchLabels: {app: pyroscope}
  policyTypes: ["Ingress"]
  ingress:
    - from:
        - podSelector:
            matchLabels: {app: alloy}
      ports:
        - {protocol: TCP, port: 4040}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: alloy-to-pyroscope-and-dns
  namespace: p06-03-profiling
spec:
  podSelector:
    matchLabels: {app: alloy}
  policyTypes: ["Egress"]
  egress:
    - to:
        - podSelector:
            matchLabels: {app: pyroscope}
      ports:
        - {protocol: TCP, port: 4040}
    - to:
        - namespaceSelector:
            matchLabels: {kubernetes.io/metadata.name: kube-system}
          podSelector:
            matchLabels: {k8s-app: kube-dns}
      ports:
        - {protocol: UDP, port: 53}
        - {protocol: TCP, port: 53}
---
# The probe namespace may send to the profiling namespace and to DNS, so a
# refusal can only come from the profiling side.
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny-all
  namespace: p06-03-prof-probe
spec:
  podSelector: {}
  policyTypes: ["Ingress", "Egress"]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: probe-egress
  namespace: p06-03-prof-probe
spec:
  podSelector:
    matchLabels: {app: probe}
  policyTypes: ["Egress"]
  egress:
    - to:
        - namespaceSelector:
            matchLabels: {kubernetes.io/metadata.name: p06-03-profiling}
      ports:
        - {protocol: TCP, port: 4040}
    - to:
        - namespaceSelector:
            matchLabels: {kubernetes.io/metadata.name: kube-system}
          podSelector:
            matchLabels: {k8s-app: kube-dns}
      ports:
        - {protocol: UDP, port: 53}
        - {protocol: TCP, port: 53}
```

`pyroscope.yaml` is the service. It runs as UID 10001, the user the image
declares, with the two `emptyDir` volumes the image needs to write to. The
image is pinned by digest, with the tag in a comment. The flag
`-config.file` points at the example file the image ships, in which every
value is commented out, so Pyroscope runs on its defaults. The flag
`-self-profiling.disable-push=true` stops Pyroscope from pushing its own Go
profiles into itself, so the store holds only what the scraper sends.

```yaml
apiVersion: v1
kind: ServiceAccount
metadata:
  name: pyroscope
  namespace: p06-03-profiling
automountServiceAccountToken: false
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: pyroscope
  namespace: p06-03-profiling
spec:
  replicas: 1
  strategy:
    type: Recreate        # one instance, local filesystem storage
  selector:
    matchLabels: {app: pyroscope}
  template:
    metadata:
      labels: {app: pyroscope}
    spec:
      serviceAccountName: pyroscope
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 10001
        runAsGroup: 10001
        fsGroup: 10001
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: pyroscope
          image: grafana/pyroscope@sha256:ffa320ec820b7d0b3c4f043d50c322172a7efad3c66a2eb3e2b3d18b9f58ecbd # grafana/pyroscope:2.5.1
          args:
            - -config.file=/etc/pyroscope/config.yaml
            - -self-profiling.disable-push=true   # only scraped profiles get stored
          ports:
            - {name: http, containerPort: 4040}
          readinessProbe:
            httpGet: {path: /ready, port: http}
            periodSeconds: 5
            failureThreshold: 24
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          resources:
            requests: {cpu: 100m, memory: 256Mi}
            limits: {memory: 768Mi}
          volumeMounts:
            - {name: tmp, mountPath: /tmp}
            - {name: data, mountPath: /data}
      volumes:
        - name: tmp
          emptyDir: {}
        - name: data
          emptyDir: {}
---
apiVersion: v1
kind: Service
metadata:
  name: pyroscope
  namespace: p06-03-profiling
spec:
  selector: {app: pyroscope}
  ports:
    - {name: http, port: 4040, targetPort: http}
```

Apply the namespaces, then the policies and the service. The namespaces must
show `restricted` in the `ENFORCE` column.

```bash
kubectl apply -f namespaces.yaml
kubectl get ns p06-03-profiling p06-03-prof-probe -L pod-security.kubernetes.io/enforce
```

<!-- gate: output -->
```
namespace/p06-03-profiling created
namespace/p06-03-prof-probe created
NAME                STATUS   AGE   ENFORCE
p06-03-profiling    Active   0s    restricted
p06-03-prof-probe   Active   0s    restricted
```

```bash
kubectl apply -f policies.yaml
```

<!-- gate: output -->
```
networkpolicy.networking.k8s.io/default-deny-all created
networkpolicy.networking.k8s.io/pyroscope-from-alloy created
networkpolicy.networking.k8s.io/alloy-to-pyroscope-and-dns created
networkpolicy.networking.k8s.io/default-deny-all created
networkpolicy.networking.k8s.io/probe-egress created
```

```bash
kubectl apply -f pyroscope.yaml
kubectl -n p06-03-profiling rollout status deployment/pyroscope --timeout=300s
```

<!-- gate: output -->
```
serviceaccount/pyroscope created
deployment.apps/pyroscope created
service/pyroscope created
Waiting for deployment "pyroscope" rollout to finish: 0 of 1 updated replicas are available...
deployment "pyroscope" successfully rolled out
```

The Deployment's image is the digest from the manifest. The `jsonpath` query
reads it back to confirm it.

```bash
kubectl -n p06-03-profiling get pods -l app=pyroscope
kubectl -n p06-03-profiling get deployment pyroscope -o jsonpath='{.spec.template.spec.containers[0].image}{"\n"}'
```

<!-- gate: output -->
```
NAME                        READY   STATUS    RESTARTS   AGE
pyroscope-869757d89-xvzr9   1/1     Running   0          78s
grafana/pyroscope@sha256:ffa320ec820b7d0b3c4f043d50c322172a7efad3c66a2eb3e2b3d18b9f58ecbd
```

Next, open a port-forward to the service and list the paths of its pprof
index. The `200` is the index page itself. Its links are the profile types
Go serves: `allocs`, `block`, `cmdline`, `goroutine`, `heap`, `mutex`,
`profile`, `symbol`, `threadcreate` and `trace`.

```bash
kubectl -n p06-03-profiling port-forward svc/pyroscope 4040:4040 >/dev/null 2>&1 &
PF=$!
for i in $(seq 1 30); do curl -sf "localhost:4040/ready" >/dev/null && break; sleep 2; done
curl -s -o /dev/null -w '%{http_code}\n' localhost:4040/debug/pprof/
curl -s localhost:4040/debug/pprof/ | grep -oE "href='[a-z]+\?debug=1'" | sed "s/href='//; s/?debug=1'//" | sort
```

<!-- gate: output -->
```
200
allocs
block
cmdline
goroutine
heap
mutex
profile
symbol
threadcreate
trace
```

> **The guide's advice, not an upstream claim.** `net/http/pprof` registers
> its handlers on the default mux, so they are served on whatever port that
> mux is served on. Serve pprof on an internal port or a separate mux, and
> never publish it. The Go pages cited in this step carry no warning about
> exposure. Step 8f tests the policy that keeps the endpoint internal.


### 8b. A CPU profile and a heap profile on demand {#profiling-on-demand}

With the port-forward from 8a running, take one CPU profile and one heap
profile by hand. A CPU profile of an idle process shows almost nothing, so
four loops request `/metrics` with gzip for 14 seconds while the 10 second
CPU profile runs.

`profile?seconds=10` asks for a CPU profile of 10 seconds. `heap` asks for
the in-use memory. The `seconds=N` parameter means different things by
endpoint. On `profile` it is the duration of the CPU sample. On the heap
endpoints, such as `heap` and `allocs`, it turns the profile into a delta over
N seconds ([pkg.go.dev/net/http/pprof](https://pkg.go.dev/net/http/pprof)).
This step omits it for the heap, so the heap profile is not a delta.

```bash
work=$(mktemp -d) && mkdir "$work/gocache" && cd "$work"
pids=""
for i in 1 2 3 4; do
  ( end=$((SECONDS + 14)); while [ $SECONDS -lt $end ]; do curl -s -H 'Accept-Encoding: gzip' -o /dev/null "localhost:4040/metrics"; done ) &
  pids="$pids $!"
done
curl -s -o cpu.pb.gz "localhost:4040/debug/pprof/profile?seconds=10"
wait $pids
curl -s -o heap.pb.gz "localhost:4040/debug/pprof/heap"
ls cpu.pb.gz heap.pb.gz
gzip -t cpu.pb.gz heap.pb.gz && echo "both files are gzip: a pprof profile is a gzipped protobuf"
```

<!-- gate: output -->
```
cpu.pb.gz
heap.pb.gz
both files are gzip: a pprof profile is a gzipped protobuf
```

The gzip test is the only check here. A pprof profile is a gzipped protobuf,
so `go tool pprof` reads both files in step 8c.


### 8c. Reading them with go tool pprof {#profiling-pprof}

`go tool pprof` reads both files. Your machine may not have a Go toolchain,
and the lab does not need one: a shell function named `go` runs the command
in the Go image, pinned by digest. The container has no network, a read-only
root filesystem, no Linux capabilities and `no-new-privileges`. It runs as
your user ID, and the profile directory is mounted read-only. Only `/tmp` and
a build cache are writable. `/tmp` allows exec, because the `go` command
builds the pprof tool there and runs it from there. An earlier run of this
lab failed with "permission denied" until `/tmp` allowed exec. With Go
installed on your machine, skip the function and run the bare commands.

`$work` is the scratch directory that holds `cpu.pb.gz` and `heap.pb.gz`. The
first command in step 8b creates it and changes into it. Run the commands from
that directory.

```bash
GO_IMG=golang@sha256:116c17d8c68fa18fe4d06e6701246279c4640780f2b45d91282fa33b3bc8e3b1 # golang:1.27.5-alpine
go() {
  docker run --rm --network none --read-only --tmpfs /tmp:exec --cap-drop ALL \
    --security-opt no-new-privileges -u "$(id -u):$(id -g)" -e HOME=/tmp -e GOCACHE=/gocache \
    -v "$work/gocache:/gocache" -v "$PWD:/w:ro" -w /w "$GO_IMG" go "$@"
}
docker pull -q "$GO_IMG"
go version
```

<!-- gate: output -->
```
docker.io/library/golang@sha256:116c17d8c68fa18fe4d06e6701246279c4640780f2b45d91282fa33b3bc8e3b1
go version go1.27.5 linux/amd64
```

Next, the CPU profile, sorted by flat time. The header reports the profile's
duration and its total samples.

```bash
go tool pprof -top -nodecount=10 cpu.pb.gz
```

<!-- gate: output -->
```
File: pyroscope
Build ID: 30e11ebfcaf433357fe37bdc42a4f8848e978080
Type: cpu
Time: 2026-12-21 22:05:12 UTC
Duration: 10s, Total samples = 11860ms (118.57%)
Showing nodes accounting for 5760ms, 48.57% of 11860ms total
Dropped 478 nodes (cum <= 59.30ms)
Showing top 10 nodes out of 218
      flat  flat%   sum%        cum   cum%
    1990ms 16.78% 16.78%     2540ms 21.42%  compress/flate.(*compressor).findMatch
    1480ms 12.48% 29.26%     4690ms 39.54%  compress/flate.(*compressor).deflate
     500ms  4.22% 33.47%      510ms  4.30%  compress/flate.matchLen (inline)
     500ms  4.22% 37.69%      500ms  4.22%  internal/runtime/syscall/linux.Syscall6
     380ms  3.20% 40.89%      580ms  4.89%  github.com/prometheus/common/model.ValidationScheme.IsValidMetricName
     190ms  1.60% 42.50%      190ms  1.60%  runtime.memmove
     190ms  1.60% 44.10%      450ms  3.79%  strings.(*byteStringReplacer).WriteString
     180ms  1.52% 45.62%     6640ms 55.99%  github.com/prometheus/common/expfmt.MetricFamilyToText
     180ms  1.52% 47.13%      280ms  2.36%  runtime.tryDeferToSpanScan
     170ms  1.43% 48.57%      970ms  8.18%  bufio.(*Writer).WriteString
```

The top of the table is compression. That is the load's doing: asking
`/metrics` for gzip makes the handler compress its response. The flat column
is where the time is spent in the function itself. The cum column adds the
time of the functions it calls. `findMatch` is the hottest leaf. `deflate` is
on the stack for 39.54% of the samples, but its own flat share is 12.48%, so
most of that time is in the functions it calls.

Now the same profile sorted by cum. The `-cum` flag sorts by the cumulative
column. The output is shown in part, with the rows that matter.

```bash
go tool pprof -top -cum -nodecount=10 cpu.pb.gz
```

<!-- gate: output -->
```
File: pyroscope
Build ID: 30e11ebfcaf433357fe37bdc42a4f8848e978080
Type: cpu
Time: 2026-12-21 22:05:12 UTC
Duration: 10s, Total samples = 11.86s (118.57%)
Showing nodes accounting for 0, 0% of 11.86s total
Dropped 478 nodes (cum <= 0.06s)
Showing top 10 nodes out of 218
      flat  flat%   sum%        cum   cum%
         0     0%     0%      9.54s 80.44%  github.com/grafana/pyroscope/v2/pkg/pyroscope.(*Pyroscope).initServer.HTTPMiddleware.func4.1
         0     0%     0%      9.54s 80.44%  github.com/grafana/pyroscope/v2/pkg/util.init.func1.1
# ...
         0     0%     0%      9.50s 80.10%  github.com/grafana/pyroscope/v2/pkg/util/http.(*Log).Wrap.func1
         0     0%     0%      9.49s 80.02%  net/http.(*conn).serve
```

`net/http.(*conn).serve` has a flat value of 0 and a cum of 80.02%. It runs
no code of its own in these samples. It is on the stack of most of them,
because it calls the handler chain below it. The flat column names the leaf
that spends the time. The cum column says which path the time went through.

The heap profile is a different kind of sample. It is the memory in use when
the profile was taken, sorted here by `inuse_space`, the bytes still held.

```bash
go tool pprof -top -nodecount=8 -sample_index=inuse_space heap.pb.gz
```

<!-- gate: output -->
```
File: pyroscope
Build ID: 30e11ebfcaf433357fe37bdc42a4f8848e978080
Type: inuse_space
Time: 2026-12-21 22:05:26 UTC
Showing nodes accounting for 8583.19kB, 52.72% of 16279.75kB total
Showing top 8 nodes out of 146
      flat  flat%   sum%        cum   cum%
 2707.76kB 16.63% 16.63%  3256.60kB 20.00%  compress/flate.NewWriter
 1184.27kB  7.27% 23.91%  1184.27kB  7.27%  github.com/grafana/dskit/signals.(*Handler).Loop
 1033.06kB  6.35% 30.25%  1033.06kB  6.35%  github.com/prometheus/client_golang/prometheus.checkMetricConsistency
 1033.04kB  6.35% 36.60%  1033.04kB  6.35%  runtime.mallocgc
    1028kB  6.31% 42.91%     1028kB  6.31%  bufio.NewWriterSize
  548.84kB  3.37% 46.28%   548.84kB  3.37%  compress/flate.(*compressor).initDeflate (inline)
  528.17kB  3.24% 49.53%   528.17kB  3.24%  regexp.(*bitState).reset
  520.04kB  3.19% 52.72%  2577.12kB 15.83%  github.com/prometheus/client_golang/prometheus.(*Registry).Gather
```

The heap table lists `compress/flate.NewWriter` near the top, so the
compression code holds memory too. The `Total samples` line in the CPU header
is 118.57% of the 10 second window. The process runs on more than one thread
at a time, and the total adds up the samples from all of them, so it can
exceed the wall-clock window.

The columns, taken from [go.dev/blog/pprof](https://go.dev/blog/pprof):

- **flat** and **flat%**: samples in which the function itself was running.
- **sum%**: the running total of flat% down the list.
- **cum** and **cum%**: samples in which the function appeared on the stack,
  either running or waiting for a function it called.


### 8d. Pull mode: Alloy scrapes, Pyroscope stores {#profiling-pull}

Step 8b took profiles by hand. Pull mode does the same on a schedule. The
service exposes pprof and knows nothing about the store. A scraper collects
the profiles and sends them to Pyroscope. Pyroscope's pull-mode page sets up
the scraper in [Grafana
Alloy](https://grafana.com/docs/pyroscope/latest/configure-client/grafana-alloy/go_pull/),
so the lab runs Alloy v1.22.1 as the scraper. Its image is distroless and
pinned by digest.

`alloy.yaml` holds the scraper's configuration in a ConfigMap. The
`pyroscope.write` block names the store. The `pyroscope.scrape` block names
the target and the profiles to take. The Deployment runs as UID 65534, with
the writable `emptyDir` volumes that Alloy needs. The egress policy from 8a is
what lets it reach Pyroscope and DNS.

```yaml
apiVersion: v1
kind: ServiceAccount
metadata:
  name: alloy
  namespace: p06-03-profiling
automountServiceAccountToken: false
---
apiVersion: v1
kind: ConfigMap
metadata:
  name: alloy-config
  namespace: p06-03-profiling
data:
  config.alloy: |
    pyroscope.write "store" {
      endpoint {
        url = "http://pyroscope:4040"
      }
    }

    pyroscope.scrape "service" {
      targets         = [{"__address__" = "pyroscope:4040", "service_name" = "pyroscope"}]
      forward_to      = [pyroscope.write.store.receiver]
      scrape_interval = "15s"

      profiling_config {
        profile.process_cpu { enabled = true }
        profile.memory      { enabled = true }
        profile.goroutine   { enabled = true }
        profile.block       { enabled = false }
        profile.mutex       { enabled = false }
      }
    }
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: alloy
  namespace: p06-03-profiling
spec:
  replicas: 1
  selector:
    matchLabels: {app: alloy}
  template:
    metadata:
      labels: {app: alloy}
    spec:
      serviceAccountName: alloy
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65534
        runAsGroup: 65534
        fsGroup: 65534
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: alloy
          image: grafana/alloy@sha256:4c3615f23c8dd0de91ba7bac5498f1303cd1c118d6105a7b68ea6038d8df1a90 # grafana/alloy:v1.22.1-distroless
          args:
            - run
            - --server.http.listen-addr=0.0.0.0:12345
            - --storage.path=/var/lib/alloy/data
            - --disable-reporting
            - /etc/alloy/config.alloy
          ports:
            - {name: http, containerPort: 12345}
          readinessProbe:
            httpGet: {path: /-/ready, port: http}
            periodSeconds: 5
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          resources:
            requests: {cpu: 50m, memory: 192Mi}
            limits: {memory: 512Mi}
          volumeMounts:
            - {name: config, mountPath: /etc/alloy, readOnly: true}
            - {name: data, mountPath: /var/lib/alloy}
            - {name: tmp, mountPath: /tmp}
      volumes:
        - name: config
          configMap:
            name: alloy-config
        - name: data
          emptyDir: {}
        - name: tmp
          emptyDir: {}
```

The `pyroscope.scrape` block takes its profiles from a list of Go endpoints.
The defaults are in the component reference
([pyroscope.scrape](https://grafana.com/docs/grafana-cloud/send-data/alloy/reference/components/pyroscope/pyroscope.scrape/)).
The last column is what this lab's `alloy.yaml` turns on.

| Profile   | Path                     | Default in `pyroscope.scrape` | In this lab |
|-----------|--------------------------|-------------------------------|-------------|
| CPU       | `/debug/pprof/profile`   | enabled (delta)               | enabled     |
| Goroutine | `/debug/pprof/goroutine` | enabled                       | enabled     |
| Memory    | `/debug/pprof/allocs`    | enabled                       | enabled     |
| Mutex     | `/debug/pprof/mutex`     | enabled                       | disabled    |
| Block     | `/debug/pprof/block`     | enabled                       | disabled    |

The `godeltaprof` variants of memory, mutex and block are disabled by
default. The Alloy page recommends them for Go apps, and it tells the app to
import `godeltaprof`. This lab used the plain endpoints, which the defaults
cover. The lab sets `scrape_interval` to `15s`, which is also the default.
The CPU profile is a 14 second delta, the default `delta_profiling_duration`.
So the first stored CPU profile cannot exist sooner than about 15 seconds
after Alloy starts.

Apply the scraper, then poll the store for the first stored CPU profile.
The poll builds the query again on every pass, with the end time set to now.
That detail matters. The first runs of this lab reused one query body, whose
end time never moved, so profiles scraped later never matched. The run looked
like a delay of 10 to 15 minutes in the storage. There was no such delay. The
query window has to move with each poll, and `profilecli` does that for you.

```bash
kubectl apply -f alloy.yaml
kubectl -n p06-03-profiling rollout status deployment/alloy --timeout=600s
```

<!-- gate: output -->
```
serviceaccount/alloy created
configmap/alloy-config created
deployment.apps/alloy created
Waiting for deployment "alloy" rollout to finish: 0 of 1 updated replicas are available...
deployment "alloy" successfully rolled out
```

```bash
SECONDS=0; total=0
for i in $(seq 1 60); do
  now=$(date +%s)
  jq -n --argjson s $(( (now - 3600) * 1000 )) --argjson e $(( now * 1000 )) \
    '{start: $s, end: $e, labelSelector: "{service_name=\"pyroscope\"}", profileTypeID: "process_cpu:cpu:nanoseconds:cpu:nanoseconds"}' > merge.json
  total=$(curl -s -H 'Content-Type: application/json' -d @merge.json "localhost:4040/querier.v1.QuerierService/SelectMergeStacktraces" | jq -r '.flamegraph.total // 0' 2>/dev/null)
  [ "${total:-0}" -gt 0 ] && break
  sleep 5
done
echo "seconds from the first poll to a stored profile: $SECONDS"
[ "${total:-0}" -gt 0 ] || { echo "nothing stored after 5 minutes; the logs follow"; kubectl -n p06-03-profiling logs deploy/alloy --tail=40 | grep -v 'finished node evaluation\|finished complete graph' | cut -c1-220; kubectl -n p06-03-profiling logs deploy/pyroscope --tail=30 | grep -v 'polling compaction' | cut -c1-220; }
curl -s -H 'Content-Type: application/json' -d @merge.json "localhost:4040/querier.v1.QuerierService/SelectMergeStacktraces" |
  jq -r '"names in the flame graph: \(.flamegraph.names | length)", "total: \(.flamegraph.total) ns of CPU"'
```

<!-- gate: output -->
```
seconds from the first poll to a stored profile: 155
names in the flame graph: 368
total: 480000000 ns of CPU
```

In the recorded run the first stored profile answered 155 seconds after the
first poll, about two and a half minutes. The scrape interval explains about
15 seconds of that, and the run did not trace where the rest went. It could
come from Alloy, from how Pyroscope v2 flushes segments, or from the machine
that ran the lab, so measure the lag on your own deployment before you rely on
it. The loop waits up to five minutes. The merged query then found 368 names
in the flame graph and 480000000 ns of CPU, which is 0.48 seconds of CPU
across the stored scrapes. The poll loop needs `jq`, and so does the check
that follows it.


### 8e. A stored profile, read back {#profiling-query}

Read the stored profile with `profilecli`, the Pyroscope command-line client.
The lab downloads the release it was pinned to, 2.5.1, and checks the archive
against a SHA-256 value written into the script. It then checks the same
value against the release's `checksums.txt`. Both files come from the same
release origin, so this confirms the download was not damaged in transit. It
does not prove who published the release. That would need a signature, which
this step does not check. The digest is the one for the `linux_amd64`
archive, and the script stops on any other OS or architecture. To run the
steps elsewhere, take the archive and its line in `checksums.txt` for your own
OS and architecture, named `profilecli_<version>_<os>_<arch>.tar.gz`
([profilecli](https://grafana.com/docs/pyroscope/latest/view-and-analyze-profile-data/profile-cli/)).
Where `sha256sum` is missing, `shasum -a 256` does the same check. The `&&`
at the end of each line makes the archive unpack, and `profilecli` run for the
first time, only if both checks before them pass.

```bash
curl -fsSL -o profilecli.tar.gz "https://github.com/grafana/pyroscope/releases/download/v2.5.1/profilecli_2.5.1_linux_amd64.tar.gz"
curl -fsSL -o checksums.txt "https://github.com/grafana/pyroscope/releases/download/v2.5.1/checksums.txt"
echo "7855959655601f0f564949252b1e249dce4a99c2864c613302be96f1b63e48a1  profilecli.tar.gz" | sha256sum -c - &&
grep " profilecli_2.5.1_linux_amd64.tar.gz\$" checksums.txt | cut -d' ' -f1 | grep -qx 7855959655601f0f564949252b1e249dce4a99c2864c613302be96f1b63e48a1 && echo "the release's checksums.txt lists the same digest" &&
tar -xzf profilecli.tar.gz profilecli &&
./profilecli --version | head -1
```

<!-- gate: output -->
```
profilecli.tar.gz: OK
the release's checksums.txt lists the same digest
profilecli, version 2.5.1 (branch: HEAD, revision: 57fd58b40)
```

Next, list the series the store holds. The `jq` line reduces the answer to
the profile types.

```bash
./profilecli query series --url http://localhost:4040 --output=json > series.json 2> series.err
jq -r '.series[].__profile_type__' series.json | sort -u
```

<!-- gate: output -->
```
goroutine:goroutine:count:goroutine:count
memory:alloc_objects:count:space:bytes
memory:alloc_space:bytes:space:bytes
memory:inuse_objects:count:space:bytes
memory:inuse_space:bytes:space:bytes
process_cpu:cpu:nanoseconds:cpu:nanoseconds
process_cpu:samples:count:cpu:nanoseconds
```

Seven types are stored. The profile-types table says that in-use and mutex
profiles are push only for Go, and that pull mode covers CPU, allocation,
goroutine and block profiles. This run stored `memory:inuse_space` and
`memory:inuse_objects` anyway, from the allocs endpoint that the scraper
pulled. The table is the upstream claim, and the series list is what this run
observed. Check your own version against the table before you depend on in-use
data from pull mode ([profile
types](https://grafana.com/docs/pyroscope/latest/configure-client/profile-types/)).

Now merge the stored CPU profile over the last hour and read it with
`go tool pprof`, the same tool as in 8c. The `sed` only removes the time
range from the log line, so that the output is the same on each run.

```bash
./profilecli query profile --url http://localhost:4040 --query '{service_name="pyroscope"}' \
  --profile-type=process_cpu:cpu:nanoseconds:cpu:nanoseconds --from=now-1h --to=now \
  --output=pprof=stored-cpu.pprof 2>&1 | sed -E 's/ (from|to)=[^ ]+//g'
go tool pprof -top -nodecount=8 stored-cpu.pprof
```

<!-- gate: output -->
```
level=info msg="query aggregated profile from profile store" url=http://localhost:4040 query="{service_name=\"pyroscope\"}" type=process_cpu:cpu:nanoseconds:cpu:nanoseconds
File: pyroscope
Build ID: 30e11ebfcaf433357fe37bdc42a4f8848e978080
Type: cpu
Time: 2026-12-21 22:08:29 UTC
Showing nodes accounting for 180ms, 37.50% of 480ms total
Showing top 8 nodes out of 367
      flat  flat%   sum%        cum   cum%
      70ms 14.58% 14.58%       70ms 14.58%  internal/runtime/syscall/linux.Syscall6
      20ms  4.17% 18.75%       20ms  4.17%  runtime.findfunc
      20ms  4.17% 22.92%       20ms  4.17%  runtime.futex
      20ms  4.17% 27.08%       50ms 10.42%  runtime.selectgo
      20ms  4.17% 31.25%       20ms  4.17%  runtime.tryDeferToSpanScan
      10ms  2.08% 33.33%       10ms  2.08%  compress/flate.(*deflateFast).encode
      10ms  2.08% 35.42%       10ms  2.08%  github.com/felixge/httpsnoop.(*rwState).doWrite
      10ms  2.08% 37.50%       10ms  2.08%  github.com/gorilla/mux.(*routeRegexp).Match
```

The merged profile holds 480 ms of samples, the sum of the scrapes in the
window. That is the same total as in 8d, so the store held the same scrapes
when this query ran. Its top entries differ from the 10 second profile taken
by hand in 8c, which covered a different window and a heavier load.

The HTTP API is the same one the poll in 8d used, through the Connect
endpoint `/querier.v1.QuerierService/SelectMergeStacktraces`. The reference
also documents `/pyroscope/render`, which this step does not run. The lab
does not use the `ProfileTypes` call, which returned an empty result in
earlier runs with a stale time range. That result was never retested, so do
not depend on it
([server API](https://grafana.com/docs/pyroscope/latest/reference-server-api/)).

A caution from an earlier run of this lab, noted in the transcript header. A
heap profile read back from the store showed 1099.54MB in use, for a process
that held about 18MB when it was profiled on demand. The likely cause is that
a merged in-use profile adds up the scrapes, which was not tested further, so
do not read the number as the size of the heap. The final run reads only the
CPU profile back.


### 8f. Who may reach the pprof endpoint {#profiling-exposure}

The probe is a Pod in its own namespace, `p06-03-prof-probe`, that tries to
reach the pprof port. It is the same curl image pinned in step 4. Its policy
is in `policies.yaml` from 8a. The Pod's manifest comes first, then the
temporary policy the step adds.

```yaml
apiVersion: v1
kind: ServiceAccount
metadata:
  name: probe
  namespace: p06-03-prof-probe
automountServiceAccountToken: false
---
apiVersion: v1
kind: Pod
metadata:
  name: probe
  namespace: p06-03-prof-probe
  labels: {app: probe}
spec:
  serviceAccountName: probe
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 100
    runAsGroup: 101
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: probe
      image: curlimages/curl@sha256:d9b4541e214bcd85196d6e92e2753ac6d0ea699f0af5741f8c6cccbfcf00ef4b # curlimages/curl:8.10.1
      command: ["sleep", "3600"]
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
      resources:
        requests: {cpu: 10m, memory: 16Mi}
        limits: {memory: 64Mi}
      volumeMounts:
        - {name: tmp, mountPath: /tmp}
  volumes:
    - name: tmp
      emptyDir: {}
```

The temporary policy lets the probe namespace reach the pprof port on
Pyroscope. The step applies it, runs the probe, then removes it. It is
written to the file `allow-probe.yaml`.

```yaml
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: pyroscope-from-probe
  namespace: p06-03-profiling
spec:
  podSelector:
    matchLabels: {app: pyroscope}
  policyTypes: ["Ingress"]
  ingress:
    - from:
        - namespaceSelector:
            matchLabels: {kubernetes.io/metadata.name: p06-03-prof-probe}
      ports:
        - {protocol: TCP, port: 4040}
```

Start with no allow. The request times out, the same silent refusal that
step 4 shows. Then apply the policy and wait 10 seconds for it to take
effect. The request returns 200. Then delete the policy, wait 20 seconds, and
ask again. The request times out again.

```bash
kubectl apply -f probe.yaml
kubectl -n p06-03-prof-probe wait --for=condition=Ready pod/probe --timeout=300s
```

<!-- gate: output -->
```
serviceaccount/probe created
pod/probe created
pod/probe condition met
```

```bash
kubectl -n p06-03-prof-probe exec probe -- curl -sS --stderr - -m 8 -o /dev/null -w '%{http_code}\n' http://pyroscope.p06-03-profiling.svc.cluster.local:4040/debug/pprof/
```

<!-- gate: output -->
```
curl: (28) Connection timed out after 8002 milliseconds
000
command terminated with exit code 28
```

```bash
kubectl apply -f allow-probe.yaml
sleep 10
kubectl -n p06-03-prof-probe exec probe -- curl -sS --stderr - -m 8 -o /dev/null -w '%{http_code}\n' http://pyroscope.p06-03-profiling.svc.cluster.local:4040/debug/pprof/
```

<!-- gate: output -->
```
networkpolicy.networking.k8s.io/pyroscope-from-probe created
200
```

```bash
kubectl delete -f allow-probe.yaml
sleep 20
kubectl -n p06-03-prof-probe exec probe -- curl -sS --stderr - -m 8 -o /dev/null -w '%{http_code}\n' http://pyroscope.p06-03-profiling.svc.cluster.local:4040/debug/pprof/
```

<!-- gate: output -->
```
networkpolicy.networking.k8s.io "pyroscope-from-probe" deleted from p06-03-profiling namespace
curl: (28) Connection timed out after 8002 milliseconds
000
command terminated with exit code 28
```

The reasoning here is the guide's, not an upstream claim. pprof is an admin
interface. It shows the code paths of the program, and a heap profile shows
where allocations happen. Only the scraper should reach it over the network. A
human reaches it through `kubectl port-forward`, which Kubernetes RBAC
controls through the `pods/portforward` permission. The port-forward stream
runs through the API server and the kubelet, not from another Pod, so the
NetworkPolicy does not block it, and RBAC is the control for people. So the
policy admits the scraper, and the rest of the cluster is refused. The probe was refused,
admitted by the one policy, and refused again after that policy was removed.


### 8g. Clean up {#profiling-cleanup}

Stop the port-forward, then delete both namespaces. Deleting a namespace
removes its policies, Pods and volumes with it.

```bash
kill "$PF"; PF=""
kubectl delete ns p06-03-profiling p06-03-prof-probe --wait=true --timeout=300s
kubectl get ns --no-headers | grep -c '^p06-03-prof' | sed 's/^/namespaces left: /'
```

<!-- gate: output -->
```
namespace "p06-03-profiling" deleted
namespace "p06-03-prof-probe" deleted
namespaces left: 0
```


### Cited, not run {#profiling-not-run}

The lab did not run the items below, and this section has no captured output
for them. Each item names the source the chapter relies on instead.

- **Span profiles.** A span profile tags each profiler sample with the trace
  and span that were running when it was taken. Each sample carries `span_id`
  and `trace_id`. Spans that can have a profile carry the attribute
  `pyroscope.profile.id`, and by default only the local root span is labelled.
  For Go, the library is `github.com/grafana/otel-profiling-go`, and the
  tracer provider is wrapped with `otelpyroscope.NewTracerProvider`. The app
  needs the Pyroscope Go SDK. Only CPU profiling is supported. The Go CPU
  profiler samples 100 times a second, so a span shorter than about 10 ms may
  not be captured at all. The Tempo data source has a "Traces to profiles"
  setting that links a span to its profile. See [span
  profiles](https://grafana.com/docs/pyroscope/latest/configure-client/trace-span-profiles/),
  [Go span
  profiles](https://grafana.com/docs/pyroscope/latest/configure-client/trace-span-profiles/go-span-profiles/)
  and the [Tempo data
  source](https://grafana.com/docs/grafana/latest/datasources/tempo/configure-tempo-data-source/configure-trace-to-profiles/).
  This was not run because it needs a service built with the Pyroscope Go
  SDK, and a Grafana with Tempo and Pyroscope data sources. The stack in this
  chapter has neither: the Bookstore binaries do not emit spans, and the lab
  installs no Grafana. Span profiles would close the loop that step 7
  (correlating traces) starts.
  A latency exemplar leads to a slow trace, and a span profile ties CPU
  samples to that span.
- **eBPF profiling of a whole node.** An eBPF profiler samples every process
  on a node without changing the apps. Alloy's `pyroscope.ebpf` component
  collects CPU profiles this way. The sample values file for its Kubernetes
  setup sets `privileged: true`, `runAsUser: 0` and `hostPID: true`, and it
  needs Linux kernel 4.9 or later. Parca Agent is another eBPF profiler. It
  samples user and kernel stacks 19 times a second per logical CPU and needs
  kernel 4.18 or later. Its page does not state its privilege needs. No
  page cited here says whether span profiles work with eBPF collection. This
  guide's own inference is that they do not: the Tempo page asks for the
  OpenTelemetry span profiling bridge in the app, which sets
  `pyroscope.profile.id` on each span, and an eBPF agent does not run in the
  app. Check the docs for your version. See the [Alloy eBPF
  page](https://grafana.com/docs/pyroscope/latest/configure-client/grafana-alloy/ebpf/),
  the [Kubernetes
  setup](https://grafana.com/docs/pyroscope/latest/configure-client/grafana-alloy/ebpf/setup-kubernetes/)
  and [Parca Agent](https://www.parca.dev/docs/parca-agent). This was not run
  because it needs a privileged DaemonSet, which the `restricted` namespaces
  of this lab refuse.
- **`/pyroscope/render` and the `ProfileTypes` call.** The [server
  API](https://grafana.com/docs/pyroscope/latest/reference-server-api/)
  documents both. Step 8e does not use them. `ProfileTypes` returned an empty
  body in earlier runs that polled with a stale time range, and was not
  retested.
- **The `godeltaprof` endpoints.** The [pull-mode
  page](https://grafana.com/docs/pyroscope/latest/configure-client/grafana-alloy/go_pull/)
  recommends them for memory, mutex and block profiles. The lab used the plain
  endpoints, and the mutex and block profiles stayed off.

Part 05 sets the rule that applies to the eBPF profiler. A profiler that
reads every process on the node is a privilege, so its namespace is labelled
`privileged`, not `restricted`. The exception goes in the registry with its
reason, as the [Pod Security
exceptions](../05-security/02-pod-security.md#pod-security-levels-modes-and-exceptions)
section describes.

### 9. The Collector in two tiers {#collector-steps}

**Run it with its script.** The blocks in steps 9a to 9h show what
[labs/06-03-collector.sh](../examples/security-lab/labs/06-03-collector.sh)
runs, so do not paste them as they stand.
From the root of the repository:
`bash full-guide/examples/security-lab/labs/06-03-collector.sh`.

Steps 9a to 9h run the Collector in two tiers, in a kind cluster of their
own. Steps 9c and 9g are deliberate failures, and step 9b ends with a
deliberate refused connection. Step 9c routes by service name
to show a split trace. Step 9g stops the gateways to show what a lost tier
looks like. The steps use the script
[`06-03-collector.sh`](../examples/security-lab/labs/06-03-collector.sh), and
the commands below use its names. `$NS` and `$CLUSTER` are both
`p06-03-collector`. The `$TAG` variables are the trace-ID prefixes of each
batch of traces. The helpers sit near the top of the script:

- `send TAG N` posts N traces of two spans each, the client span from
  `sender-a` and the server span from `sender-b`. The server span of every
  even-numbered trace carries an ERROR status.
- `kept TAG` counts what the gateways' debug exporters printed for that
  batch, by how many spans of a trace were kept and on how many gateway Pods.
- `scrape APP PORT` reads the metrics of every Pod of an app, through a
  sender Pod that the policies allow.
- `sumby METRIC LABELS` sums a metric over those Pods, grouped by labels.
- `gw_ip` prints the address of one gateway Pod, `agents_accepted` prints
  the spans each agent has accepted, and `agent_log` prints the log of both
  agents.

The Deployments, the DaemonSet and the NetworkPolicies are long, so this part
shows their output and does not repeat them. They are in the script, as the
`workloads.yaml` and `policies.yaml` heredocs. Step 9b lists what each one
sets, and the two Collector configs are shown in full.

### 9a. Why one Collector is not enough, and the two tiers {#collector-tiers}

Tail sampling holds every span of a trace in memory until `decision_wait`,
then decides for the whole trace. The servicegraph connector does a related
thing: it holds the client span and the server span of a call until both
arrive, so it can draw an edge between two services. Both need every span of
a trace in one instance. The tail sampling README says: "All spans for a
given trace MUST be received by the same collector instance for effective
sampling decisions." The servicegraph README says that when spans of a trace
are spread over several instances, "spans are not paired up reliably."

One replica meets that rule. Two replicas behind a plain Service do not,
because the Service picks a Pod for each connection, so the spans of one
trace can land on both. This lab did not run a plain Service. That claim
follows from the tail sampling README and is in the list at the end of the
section. Steps 9c and 9g show two related failures: a split trace, and a
gateway that is gone.

The fix is two tiers, drawn below. The agent tier is a DaemonSet with one
Collector per node. Each sender posts to the agent on its own node through a
Service with `internalTrafficPolicy: Local`, a setting that has been stable
since Kubernetes 1.26 and that [step 7b of chapter
02.07](../02-networking/07-service-data-path.md#step-7b-internaltrafficpolicy-local)
shows at work. A Pod on a node with no agent sees no endpoints, and its
request fails, as [step
7c](../02-networking/07-service-data-path.md#step-7c-deliberate-a-pod-on-a-node-with-no-endpoint)
shows, so its spans never arrive. The DaemonSet must tolerate every taint of
the nodes that run senders, and the lab's tolerates the control-plane taint.
The agents do no sampling. They run the `loadbalancing` exporter (step 9b says
why that name), which is beta for traces, and it sends each trace to one
gateway by a consistent hash of its routing key. The gateway tier is a
Deployment of two replicas behind a headless Service, so the agents can read
the gateway Pod addresses. Each gateway runs tail sampling on the traces it
receives.

```
  sender-a               sender-b
     | OTLP/HTTP             | OTLP/HTTP
     v                       v
  agent, node 1          agent, node 2       DaemonSet, Service Local
     | loadbalancing exporter, routing_key: traceID
     +-----------+-----------+
                 v           v
           gateway-0       gateway-1        Deployment, 2 replicas
       memory_limiter   memory_limiter
       tail_sampling    tail_sampling       keeps traces with an ERROR
       batch            batch
           |                |
         debug            debug            stand-in for Tempo (step 2)
```

Each gateway also has a second pipeline, `traces/derive`, that reads the same
receiver with no sampler. It feeds spanmetrics and service_graph, so they see
every span before sampling. Step 9e shows the output.

These steps did not use the Tempo or the chart of steps 1 to 6. A debug
exporter, which prints every span it keeps, stands in for the exporter to
Tempo, and the derived metrics are read from the gateways' port 8889, not
from Prometheus or Grafana. The Collector is the contrib image 0.167.0, pinned
by digest. The chart in step 2 still runs Collector 0.163.2.

Where it ran: a GitHub-hosted runner, in [run
50331599261](https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/50331599261),
attempt 1, in a cluster named `p06-03-collector` with two nodes, a control
plane and a worker. The harness used `cluster=none`, so its own header says
"a kind cluster of 0 nodes"; the script made its own cluster. The lab has
two nodes by design, a sender and an agent on each, and the two node
containers used 0.9 GiB after the lab (step 9h).

The lab's kind config gives etcd `unsafe-no-fsync`, which skips fsync and is
for throwaway clusters only. Do not copy it into a cluster you keep. The
script header and the transcript header say so too.

The script checks each download against the SHA-256 published beside it, and
it prints the result for both before it makes the cluster:

<!-- gate: output -->
```
kind v0.33.0: sha256 aee6151561422756... matches the pin and the published file
kubectl v1.37.2: sha256 c04487523e7aa7d1... matches the pin and the published file
```

Once the cluster is up, the nodes read:

```bash
kubectl get nodes
```

<!-- gate: output -->
```
NAME                             STATUS   ROLES           AGE   VERSION
p06-03-collector-control-plane   Ready    control-plane   26s   v1.37.0
p06-03-collector-worker          Ready    <none>          12s   v1.37.0
```

### 9b. The tiers, their configs, and the fence {#collector-manifests}

The script stores each Collector config in a ConfigMap, `agent-config` or
`gateway-config`. The agent file is a template. Its `__ROUTE__` placeholder
takes the routing key that the step sets: `service` in step 9c and `traceID`
in step 9d. Here is the agent config, copied from the script:

```yaml
extensions:
  health_check: {endpoint: "0.0.0.0:13133"}
receivers:
  otlp:
    protocols:
      http: {endpoint: "0.0.0.0:4318"}
processors:
  memory_limiter: {check_interval: 1s, limit_mib: 150, spike_limit_mib: 30}
  batch: {timeout: 200ms}
exporters:
  loadbalancing:
    routing_key: __ROUTE__
    protocol:
      otlp:
        tls: {insecure: true}
        timeout: 5s
    resolver:
      dns: {hostname: gateway-headless.p06-03-collector.svc.cluster.local, port: "4317", interval: 5s}
service:
  extensions: [health_check]
  telemetry:
    metrics:
      level: normal
      readers:
        - pull: {exporter: {prometheus: {host: "0.0.0.0", port: 8888}}}
  pipelines:
    traces: {receivers: [otlp], processors: [memory_limiter, batch], exporters: [loadbalancing]}
```

The gateway config follows. Its tail sampler keeps any trace with a span
whose status is ERROR, after 3 seconds.

```yaml
extensions:
  health_check: {endpoint: "0.0.0.0:13133"}
receivers:
  otlp:
    protocols:
      grpc: {endpoint: "0.0.0.0:4317"}
connectors:
  spanmetrics: {metrics_flush_interval: 5s}
  service_graph: {store: {ttl: 2s}, metrics_flush_interval: 5s}
processors:
  memory_limiter: {check_interval: 1s, limit_mib: 200, spike_limit_mib: 40}
  tail_sampling:
    decision_wait: 3s
    num_traces: 5000
    policies:
      - {name: errors, type: status_code, status_code: {status_codes: [ERROR]}}
  batch: {timeout: 200ms}
exporters:
  debug: {verbosity: detailed, sampling_initial: 1000, sampling_thereafter: 1}
  prometheus: {endpoint: "0.0.0.0:8889"}
service:
  extensions: [health_check]
  telemetry:
    metrics:
      level: normal
      readers:
        - pull: {exporter: {prometheus: {host: "0.0.0.0", port: 8888}}}
  pipelines:
    traces/derive: {receivers: [otlp], processors: [memory_limiter], exporters: [spanmetrics, service_graph]}
    traces/sample: {receivers: [otlp], processors: [memory_limiter, tail_sampling, batch], exporters: [debug]}
    metrics: {receivers: [spanmetrics, service_graph], exporters: [prometheus]}
```

The `port` of the dns resolver is a quoted string. An integer failed
`otelcol-contrib validate` on 0.167.0, before any run. The `memory_limiter`
comes first in every pipeline, as its README advises, so the Collector
refuses data before it runs out of memory. The `tls: {insecure: true}` line
is for this lab only. The tiers talk plain OTLP inside the namespace, and the
NetworkPolicies are the fence. Steps 1 to 5 show the TLS version, and a
production gateway should use it, as the [pinned charts of step
2](#pinned-charts) do. TLS between the tiers was not run here.

Every workload carries the [baseline](../01-core-workloads/01-pods.md#baseline-read-only-root),
and the `/tmp` `emptyDir` of each has a `sizeLimit` of 64Mi. The namespace is
labelled `restricted` for enforce and warn. What differs from the Bookstore
workloads: the Collectors run as UID 10001 and the senders as 100, each
workload has its own ServiceAccount with the token off, and the agent
DaemonSet tolerates the control-plane taint, so the control-plane node gets
an agent too.

The namespace starts with a default-deny policy, `default-deny-all`, that
selects every Pod and denies ingress and egress. This is the pattern of
[chapter 02.06](../02-networking/06-network-policies.md), default deny with
DNS allowed, and the policies below add to it. Four policies open the paths
the lab uses, so there are five policies in all:

| Policy | Selects | Opens |
|---|---|---|
| `allow-dns` | every Pod | egress to kube-dns on UDP and TCP 53 |
| `sender-egress` | senders | agents on 4318 and 8888, gateways on 8888 and 8889 |
| `agent-in-out` | agents | in from senders on 4318 and 8888, out to gateways on 4317 |
| `gateway-in` | gateways | in from agents on 4317, in from senders on 8888 and 8889 |

The senders are placed on different nodes, one on each, and each reaches the
agent on its own node. The Service that does this has
`internalTrafficPolicy: Local`:

```bash
kubectl -n "$NS" get pods -o custom-columns=NAME:.metadata.name,NODE:.spec.nodeName,READY:.status.containerStatuses[0].ready
kubectl -n "$NS" get svc agent -o jsonpath='{.spec.internalTrafficPolicy}{"\n"}'
```

<!-- gate: output -->
```
NAME                       NODE                             READY
agent-97brh                p06-03-collector-control-plane   true
agent-fgmv8                p06-03-collector-worker          true
gateway-689df86dff-cq7v5   p06-03-collector-worker          true
gateway-689df86dff-rt2qq   p06-03-collector-worker          true
sender-a                   p06-03-collector-control-plane   true
sender-b                   p06-03-collector-worker          true
```

<!-- gate: output -->
```
Local
```

The exporter was renamed `load_balancing`. The README of the pinned release
says that the old name `loadbalancing` is kept as a deprecated alias, and
0.167.0 logs a warning for it at start. The lab kept the old name, so the
config above uses it and the metrics of step 9f carry
`exporter="loadbalancing"`. The warning is in each agent's log, so it shows
twice:

```bash
kubectl -n "$NS" logs -l app.kubernetes.io/name=agent -c collector --tail=-1 | grep -o '"loadbalancing" alias is deprecated; use "load_balancing" instead' | sort | uniq -c
```

<!-- gate: output -->
```
      2 "loadbalancing" alias is deprecated; use "load_balancing" instead
```

Use `load_balancing` in a new config. The
[README of 0.167.0](https://github.com/open-telemetry/opentelemetry-collector-contrib/blob/v0.167.0/exporter/loadbalancingexporter/README.md)
has the rename note.

The `spanmetrics` connector of the gateway config was renamed too. Its
[README at 0.167.0](https://github.com/open-telemetry/opentelemetry-collector-contrib/blob/v0.167.0/connector/spanmetricsconnector/README.md)
renames `spanmetrics` to `span_metrics`, keeps the old name as a deprecated
alias, and asks you to update your configuration. The lab kept the old name so
that its output matches the recording, and a new config should use
`span_metrics`. The same README announces a change of the default duration
unit from `ms` to `s` behind the feature gate
`connector.spanmetrics.useSecondAsDefaultMetricsUnit`, so pin the unit before
you build dashboards on these histograms.

The `batch` processor in these configs, and in the config of step 2, is
deprecated for traces, metrics and logs, with a deprecation date of 2026-11-24
in its [README at 0.167.0](https://github.com/open-telemetry/opentelemetry-collector/blob/v0.167.0/processor/batchprocessor/README.md).
The lab keeps it so that the output matches the recording. In a new config,
use `sending_queue.batch` on the exporter, or the `queue_batch` processor,
as the README and its [migration post](https://opentelemetry.io/blog/2026/collector-batching-migration/)
describe. The lab did not run either.

Deliberate: the fence is tested from a sender. The sender reads the
gateway's metrics port, which the policies allow, and then tries its OTLP
port, which they refuse:

```bash
kubectl -n "$NS" exec sender-a -- curl -s -m 4 -o /dev/null -w 'metrics port 8888: HTTP %{http_code}\n' "http://$(gw_ip):8888/metrics"
kubectl -n "$NS" exec sender-a -- curl -sS -m 4 -o /dev/null "http://$(gw_ip):4317/"
```

<!-- gate: output -->
```
metrics port 8888: HTTP 200
# ...
curl: (28) Connection timed out after 4002 milliseconds
command terminated with exit code 28
```

A refused connection shows as a silent timeout, not an HTTP error. Exit
code 28 is curl's timeout, and the 4-second limit (`-m 4`) ended the attempt.
The kind cluster's default CNI enforced the policies here, which is why the
refusal showed.

### 9c. Deliberate: route by service name, and a trace splits {#collector-split}

`routing_key: service` sends every span of one service name to the same
gateway. The loadbalancing README describes that mode for collecting metrics
per service, and it suits that job. A trace crosses services, so its spans
reach several gateways, and tail sampling needs them on one. This step sets
the key to `service`, sends 14 traces (7 with an ERROR on the server span),
and reads what the gateways kept.

```bash
kubectl -n "$NS" get cm agent-config -o jsonpath='{.data.config\.yaml}' | grep -n 'routing_key'
send "$TAG1" 14
sleep 9
kept "$TAG1"
scrape gateway 8888 | sumby otelcol_processor_tail_sampling_count_traces_sampled decision,policy
scrape gateway 8889 | sumby traces_service_graph_request_total client,server
```

<!-- gate: output -->
```
12:    routing_key: service
# ...
client: 14 posts returned HTTP 200
server: 14 posts returned HTTP 200
# ...
3 trace(s) with 2 span(s) kept, on 1 gateway Pod(s)
4 trace(s) with 1 span(s) kept, on 1 gateway Pod(s)
# ...
not_sampled errors 15
sampled errors 7
# ...
catalog unknown 4
orders unknown 4
web catalog 2
web orders 2
web search 2
```

Read the counts. Seven traces had an error, and seven were kept. Three were
kept whole, with both spans on one gateway. Four were kept with one span. The
client span of every trace is OK, so each one-span trace kept is a server
span, the one with the error. Its client span reached the other gateway,
which saw no error and dropped it. The kept server span names a parent that
was dropped on the other gateway, so the kept trace has no root. The
decision counters agree: 7 error decisions sampled and 15 not sampled. A
decision is made per gateway, so one trace can get one on each gateway.

The `unknown` rows are the service graph's view of the same split. The
servicegraph README documents virtual nodes: `virtual_node_peer_attributes`,
which has a default list and is on by default. When a client span expires
without its server span, the connector names the missing server from those
peer attributes, or `unknown` if the span has none of them (`onExpire` and
`getPeerHost` in `connector.go` at v0.167.0). Here the spans carry no peer
attribute, so a split edge shows as the client to `unknown`. The same row
appears for any dependency with no instrumented server side, or a server span
that arrives later than the connector's `store.ttl` of 2 seconds, so
`unknown` is not proof of a split. The server-only half of a split edge is not
counted at all. Runs 2 to 6 of the lab show the same thing.

The split is random. Which services share a gateway depends on the
consistent-hash ring of the gateway Pod addresses. The number of error traces
kept as half a trace was 3, 3, 4, 5, 4 and 4 across the six recorded runs, so
do not expect 4. The transcript header records that a run with no split would
fail this step's check, and none did.

### 9d. Route by trace ID {#collector-traceid}

The fix is one line in the agent config: `routing_key: traceID`, which is the
default for traces. The script re-renders the agent config and rolls the
agents. The same traces are then sent again under a new tag and checked.

```bash
configure traceID
kubectl -n "$NS" get cm agent-config -o jsonpath='{.data.config\.yaml}' | grep -n 'routing_key'
sleep 8
send "$TAG2" 14
sleep 9
kept "$TAG2"
agents_accepted
```

<!-- gate: output -->
```
Waiting for daemon set "agent" rollout to finish: 0 out of 2 new pods have been updated...
Waiting for daemon set "agent" rollout to finish: 1 out of 2 new pods have been updated...
Waiting for daemon set "agent" rollout to finish: 1 out of 2 new pods have been updated...
Waiting for daemon set "agent" rollout to finish: 1 of 2 updated pods are available...
daemon set "agent" successfully rolled out
# ...
12:    routing_key: traceID
# ...
7 trace(s) with 2 span(s) kept, on 1 gateway Pod(s)
# ...
agent-d62dz on p06-03-collector-worker: 14 spans accepted since it started
agent-rrvtg on p06-03-collector-control-plane: 14 spans accepted since it started
```

All seven error traces came back whole, and each was kept on one gateway
Pod. Each agent accepted 14 spans, one per trace, because each sender reached
only the agent on its own node. The agents are new Pods after the roll, so
their counters count only this batch.

This step does not show what a gateway change does to the routing. The hash
runs over the endpoints that the dns resolver returns, so a change in that
list can move a trace to another gateway while it is in flight. The lab ran
no scale event with traffic, and step 9g removes every gateway. The `k8s`
resolver is the other option. It reads EndpointSlices from the API server
rather than DNS. This lab did not run it. Its README says it needs get, list
and watch on EndpointSlice (`discovery.k8s.io/v1`) in the target namespace,
or its cache stays empty. The
[loadbalancing exporter README](https://github.com/open-telemetry/opentelemetry-collector-contrib/blob/main/exporter/loadbalancingexporter/README.md)
has the resolver options.

### 9e. RED metrics and a service graph from spans {#collector-derived}

In 0.167.0 the spanmetrics and service_graph connectors are alpha (traces to
metrics) and the `tail_sampling` processor is beta for traces, so expect
config and metric changes between releases. See the READMEs of the
[spanmetrics](https://github.com/open-telemetry/opentelemetry-collector-contrib/blob/v0.167.0/connector/spanmetricsconnector/README.md)
and [service graph](https://github.com/open-telemetry/opentelemetry-collector-contrib/blob/v0.167.0/connector/servicegraphconnector/README.md)
connectors and of the
[tail sampling processor](https://github.com/open-telemetry/opentelemetry-collector-contrib/blob/v0.167.0/processor/tailsamplingprocessor/README.md).

The `traces/derive` pipeline has no sampler, so spanmetrics and service_graph
read every span before sampling. Their output is Prometheus metrics on port
8889. spanmetrics writes `traces_span_metrics_calls_total`, by service, span
kind and status. service_graph writes `traces_service_graph_request_total` for
each edge, with failed and unpaired counters beside it. Both connectors flush
every 60 seconds by default. The first run of this lab read no service graph
metrics at that default, so the lab sets `metrics_flush_interval: 5s`.

```bash
scrape gateway 8889 | sumby traces_span_metrics_calls_total service_name,span_kind,status_code
scrape gateway 8889 | sumby traces_service_graph_request_total client,server
scrape gateway 8889 | sumby traces_service_graph_unpaired_spans_total client,server
```

<!-- gate: output -->
```
catalog SPAN_KIND_CLIENT STATUS_CODE_OK 8
catalog SPAN_KIND_SERVER STATUS_CODE_ERROR 2
catalog SPAN_KIND_SERVER STATUS_CODE_OK 2
inventory SPAN_KIND_SERVER STATUS_CODE_ERROR 2
inventory SPAN_KIND_SERVER STATUS_CODE_OK 2
orders SPAN_KIND_CLIENT STATUS_CODE_OK 8
orders SPAN_KIND_SERVER STATUS_CODE_ERROR 2
orders SPAN_KIND_SERVER STATUS_CODE_OK 2
payments SPAN_KIND_SERVER STATUS_CODE_ERROR 2
payments SPAN_KIND_SERVER STATUS_CODE_OK 2
reviews SPAN_KIND_SERVER STATUS_CODE_ERROR 2
reviews SPAN_KIND_SERVER STATUS_CODE_OK 2
search SPAN_KIND_SERVER STATUS_CODE_ERROR 2
search SPAN_KIND_SERVER STATUS_CODE_OK 2
shipping SPAN_KIND_SERVER STATUS_CODE_ERROR 2
shipping SPAN_KIND_SERVER STATUS_CODE_OK 2
web SPAN_KIND_CLIENT STATUS_CODE_OK 12
# ...
catalog inventory 2
catalog reviews 2
catalog unknown 4
orders payments 2
orders shipping 2
orders unknown 4
web catalog 4
web orders 4
web search 4
# ...
(no series)
```

The calls table counts every span, the client and the server of every call,
from both batches (steps 9c and 9d). The service graph has seven named edges:
catalog to inventory, catalog to reviews, orders to payments, orders to
shipping, web to catalog, web to orders and web to search. Its `unknown`
rows, for catalog and orders (read as step 9c says), stay at their step 9c
values. Step 9d produced no split, so it added no `unknown` rows, while the
named edges grew. The unpaired counter has no series.

The Grafana Tempo data source in
[`grafana-datasources.yaml`](../examples/bookstore-platform/observability/grafana-datasources.yaml)
has `tracesToMetrics` and `serviceMap` settings that point at Prometheus.
These are the kind of series those settings read. This lab did not scrape
them into Prometheus or open Grafana, so the link is not tested here.

In production, watch for collisions between the gateways. With trace-ID
routing, every gateway sees spans of every service, so each one writes
spanmetrics series for the same service, span name and status. The
loadbalancing README warns that this can collide on Prometheus. The
spanmetrics README adds a `collector.instance.id` dimension, with a unique
UUID, so that several gateways do not write the same series, and the lab left
it on:

```bash
scrape gateway 8889 | grep '^traces_span_metrics_calls_total' | grep -o 'collector_instance_id="[^"]*"' | sort -u | wc -l
```

<!-- gate: output -->
```
2
```

The two gateways wrote two distinct values. Keep that dimension, or rely on
the `instance` label that your Prometheus adds to each scrape, and sum over
it only on purpose, as the lab's `sumby` does.

### 9f. The Collector monitors itself {#collector-self}

Each Collector serves its own metrics on port 8888. The default scrape address
is 127.0.0.1:8888, so the lab's `pull` reader sets `host: 0.0.0.0` to listen
on all interfaces. From v0.123.0, the old `address` setting is ignored. The
bookstore's own Collector config uses the same reader, in the `telemetry`
block of
[`otel-collector.yaml`](../examples/bookstore-platform/observability/otel-collector.yaml).
For the exporter failure metrics, the internal telemetry page says they "do
not inherently imply data loss since there could be retries."

| Metric | What it answers |
|---|---|
| `otelcol_receiver_accepted_spans` | spans the receiver took in |
| `otelcol_receiver_refused_spans` | spans the receiver turned away |
| `otelcol_exporter_sent_spans` | spans handed to the exporter (a hand-off for `loadbalancing`) |
| `otelcol_exporter_send_failed_spans` | spans the exporter failed to send |
| `otelcol_exporter_queue_size` | batches waiting in the exporter queue |
| `otelcol_exporter_queue_capacity` | the capacity of that queue, in batches |
| `otelcol_processor_tail_sampling_count_traces_sampled` | tail sampling decisions, by `decision` and `policy` |

```bash
scrape agent 8888 | sumby otelcol_receiver_accepted_spans none
scrape agent 8888 | sumby otelcol_exporter_sent_spans exporter
scrape agent 8888 | sumby otelcol_exporter_queue_size exporter
scrape agent 8888 | sumby otelcol_exporter_queue_capacity exporter
scrape agent 8888 | grep '^otelcol_exporter_queue_capacity' | awk '{print $NF}'
scrape agent 8888 | sumby otelcol_exporter_send_failed_spans exporter
scrape gateway 8888 | sumby otelcol_receiver_accepted_spans none
scrape gateway 8888 | sumby otelcol_receiver_refused_spans none
scrape gateway 8888 | sumby otelcol_processor_tail_sampling_count_traces_sampled decision,policy
```

<!-- gate: output -->
```
28
# ...
loadbalancing 28
# ...
loadbalancing 0
# ...
loadbalancing 2000
# ...
1000
1000
# ...
(no series)
# ...
56
# ...
0
# ...
not_sampled errors 22
sampled errors 14
```

Read the agents first: 28 spans accepted and 28 sent, and no `send_failed`
series. The sub-exporters of `loadbalancing` have no series of their own, so
their queues and retries do not show in these metrics. The queue is counted in
batches, not spans. It held 0 of a capacity of 1000 batches on each agent,
which the per-Pod lines show, and the 2000 is the sum over the two agents. The
agents count 28 because they were rolled in step 9d, and they have seen only
that batch. The gateways accepted 56, the batches of steps 9c and 9d
together, and refused none. The decisions add up the same way: 14 sampled, the
7 of step 9c and the 7 of 9d, and 22 not sampled.

The scaling page says that tail sampling "cannot be easily scaled," and it
advises a load-balancing tier in front, scaling up at 60 to 70 percent of the
queue, and watching `send_failed` and the refused counts. This guide turns
that advice, and the lesson of step 9g, into five alert rules. None of them
was written into a Prometheus or evaluated here:

- an agent's `otelcol_exporter_queue_size` above 60 percent of its
  `otelcol_exporter_queue_capacity`, for each agent, not for the sum;
- any increase in an agent's `otelcol_exporter_send_failed_spans`, which did
  not move in the outage of step 9g, so it is not a loss detector on its own;
- a sustained rise in a gateway's `otelcol_receiver_refused_spans`;
- the increase of the agents' `otelcol_receiver_accepted_spans` against the
  increase of the gateways' over the same window, which in step 9g was 28
  against 0;
- an increase in an agent's `otelcol_loadbalancer_num_resolutions` with
  `success="false"`, which counts the failed lookups of the resolver. Step 9g
  scrapes it after the outage and finds 6 failed lookups across the two
  agents. The lab did not scrape it before the outage, so it does not show
  how much the counter moved. A lookup failure is the failure that step 9g
  causes, so this rule is a cheaper detector than the cross-tier comparison,
  and it works for each agent on its own. It is not evaluated here.

The refused rule uses the receiver's metric, which the internal telemetry page
defines and this lab scraped, at 0. The scaling page names the memory
limiter's `otelcol_processor_refused_spans` instead. The lab scraped neither
under load, so check which series your Collector exposes before you write the
rule.

In production, size the sampler too. The tail sampling README says that
`num_traces` is a circular buffer: when it is full, the oldest trace is
removed, and a trace removed before `decision_wait` is dropped unsampled. To
reduce that, raise `num_traces` or lower `decision_wait`. The README names
`otelcol_processor_tail_sampling_sampling_trace_dropped_too_early` as the
alarm, and it suggests comparing the age of removed traces,
`otelcol_processor_tail_sampling_sampling_trace_removal_age`, with
`decision_wait`. Spans that arrive after `decision_wait` are late. They get a
new decision unless the `decision_cache` remembers the old one, so size that
cache much larger than `num_traces`, and watch
`otelcol_processor_tail_sampling_sampling_late_span_age`. The README's
"Late-Arriving Spans" section describes the cases, and it also documents
`block_on_overflow`, which makes the processor wait for space when
`num_traces` is reached instead of evicting the oldest trace. The lab's 5000
traces and 3 seconds fit 14 traces and say nothing about a real load. The
scaling page advises a minimum number of replicas, for example three, and the
loadbalancing README says that a change of the backend list reroutes about
R/N of the routes, so a rolling update of the gateways moves traces that are
still in flight. The scaling page also names
`otelcol_loadbalancer_backend_latency`. The loadbalancing exporter's
[metrics list](https://github.com/open-telemetry/opentelemetry-collector-contrib/blob/v0.167.0/exporter/loadbalancingexporter/documentation.md)
also has `otelcol_loadbalancer_backend_outcome` and
`otelcol_loadbalancer_num_backend_updates`, and this lab did not scrape
either. None of this ran here.

The tail sampling README at
[v0.167.0](https://github.com/open-telemetry/opentelemetry-collector-contrib/blob/v0.167.0/processor/tailsamplingprocessor/README.md)
documents four settings that the lab left at their defaults and that matter
here: `sampling_strategy` (`trace-complete` by default, or `span-ingest`),
`decision_wait_after_root_received`, `num_shards`, and
`drop_pending_traces_on_shutdown`, which matters when the gateways roll. The
[two-tier explanation in 13.09](../13-grand-capstone-bookstore-platform/09-observability-otel-tempo-loki-prometheus-grafana.md)
cross-references this chapter for the same split.

### 9g. Deliberate: the gateway is gone {#collector-outage}

The gateways are scaled to zero, 14 traces are sent, and the gateways come
back. The agents and their logs are checked before and after.

```bash
kubectl -n "$NS" scale deploy/gateway --replicas=0
kubectl -n "$NS" wait --for=delete pod -l app.kubernetes.io/name=gateway --timeout=90s
sleep 8
scrape agent 8888 | sumby otelcol_exporter_sent_spans exporter
send "$TAG3" 14
sleep 6
scrape agent 8888 | sumby otelcol_receiver_accepted_spans none
scrape agent 8888 | sumby otelcol_exporter_sent_spans exporter
scrape agent 8888 | sumby otelcol_exporter_send_failed_spans exporter
scrape agent 8888 | sumby otelcol_exporter_queue_size exporter
scrape agent 8888 | sumby otelcol_loadbalancer_num_resolutions resolver,success
scrape agent 8888 | sumby otelcol_loadbalancer_num_backends none
agent_log | grep -c 'Will retry the request after interval'
agent_log | grep -m1 -o 'Exporting failed. Will retry the request after interval.'
agent_log | grep -m1 'Will retry the request after interval' | grep -o '"error": ".*", "interval"' | sed -E 's/[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/<ip>/g'
agent_log | grep -m1 'failed to resolve' | grep -o '"error": "[^"]*"' | sed -E 's/[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/<ip>/g'
agent_log | grep -c 'Exporting failed. Dropping data'
kubectl -n "$NS" scale deploy/gateway --replicas=2
kubectl -n "$NS" rollout status deploy/gateway --timeout=240s
sleep 25
agent_log | grep 'Exporting failed. Dropping data' | grep -o '"dropped_items": [0-9]*' | awk '{n += $2} END {print n + 0, "spans dropped"}'
agent_log | grep -m1 -o 'Exporting failed. Dropping data.'
agent_log | grep -m1 'Exporting failed. Dropping data' | grep -o 'interrupted due to shutdown'
scrape gateway 8888 | sumby otelcol_receiver_accepted_spans none
kept "$TAG3"
```

<!-- gate: output -->
```
loadbalancing 28
# ...
56
# ...
loadbalancing 56
# ...
(no series)
# ...
loadbalancing 0
# ...
dns false 6
dns true 10
# ...
4
# ...
12
# ...
Exporting failed. Will retry the request after interval.
# ...
"error": "rpc error: code = Unavailable desc = connection error: desc = \"transport: Error while dialing: dial tcp <ip>:4317: connect: connection refused\"", "interval"
# ...
"error": "lookup gateway-headless.p06-03-collector.svc.cluster.local on <ip>:53: no such host"
# ...
0
# ...
28 spans dropped
# ...
Exporting failed. Dropping data.
# ...
interrupted due to shutdown
# ...
0
# ...
no trace kept
```

Before the new batch, the agents' sent counter stood at 28. After it, the
agents had accepted 56 spans and sent 56, with no `send_failed` series and an
empty queue. The new batch of 14 traces is the 28 spans between the two
readings, and the other 28 are the batch of step 9d. The gateways were not
up, so none of the 28 could have been delivered, and the counters did not
say so.

The logs say what happened. The sent counter counts the hand-off to the
sub-exporters, one for each gateway address that the resolver returned. The
README says that each sub-exporter has its own queue, timeout and retry, and
that they are on by default (its "Resiliency options 2"). The items wait
there, not in the exporter queue that the metrics show, so the queue stays at
0 and nothing counts as failed. The 12 `Will retry the request after
interval` lines are those retries. They are aimed at the last addresses the
agent resolved, and the error is `connection refused` at a Pod address that no
longer answers. The `no such host` line is another thing: it is the dns
resolver's own refresh failing, because the headless Service has no Pod to
return. The resolver keeps its previous endpoints when a lookup fails, so
the retries go on against the old addresses.

A replacement Pod has a new address, so when the gateways came back the list
of endpoints changed, the sub-exporters of the old addresses shut down, and
the data they still held was dropped: the log has `Exporting failed.
Dropping data.` with `interrupted due to shutdown`, and the `dropped_items`
fields add up to 28 spans, the whole batch. The script redacts addresses, so
the transcript does not show that the new Pods had new addresses. A
replacement Pod normally has one, and this is how the run is read from its log
lines, not a measured address change. After the step waited 25 seconds,
the gateways had accepted 0 spans. Zero means none of the 28 spans arrived,
and `kept` found no trace of this batch. The gateway Pods are new processes,
so their counters start at zero.

Of the series this lab scraped, the one that registered the outage is the
resolver's.
`otelcol_loadbalancer_num_resolutions` shows 6 failed lookups next to 10
successful ones, so the lookups were failing, which matches the `no such host`
line of the log. The
`otelcol_loadbalancer_num_backends` gauge reads 4, two for each agent, not 0:
the resolver keeps its previous endpoints when a lookup fails, so the backend
count does not fall, and it cannot be an alert for this failure. The metrics are
defined in the
[loadbalancing exporter README](https://github.com/open-telemetry/opentelemetry-collector-contrib/blob/v0.167.0/exporter/loadbalancingexporter/README.md).

The lesson is that none of the agents' counters for the hand-off is a delivery
check here. The sent counter counts a hand-off, the queue was empty and
`send_failed` did not move. Compare the increase in the agents' accepted count
with the increase in the gateways' accepted count over the same window, and
run a check such as `kept` on a batch you know. Here the agents took in 28 new
spans, and the gateways took in none. That comparison is the fourth alert
rule of step 9f, and the first three would not have fired. The script has a
check for this step: it passes only if the gateways accepted 0 spans and the
agents have no `send_failed` series, so a Collector that behaved differently
would fail the script.

The README names a fix, and this lab did not run it. The exporter's own
`sending_queue`, `retry_on_failure` and `timeout` settings (its "Resiliency
options 1") are the ones that, in the README's words, "re-route data into new
set of healthy backends" when the resolved list changes for good. The README
says they are off by default. In 0.167.0 the exporter's own `sending_queue` is
on by default: `createDefaultConfig` in `factory.go` at that tag sets a default
queue, and step 9f shows a capacity of 1000 for it. The `retry_on_failure` and
`timeout` settings are off. The queue helps only if the exporter's own call
fails, and without `retry_on_failure` at that level, a failed request is not
retried. The lab did not enable `retry_on_failure`, so it is not known whether
it would have saved the 28 spans of this step. The README also says that a
persistent queue is not supported for the sub-exporters.

### 9h. Footprint and cleanup {#collector-cleanup}

The script measures the two kind node containers with `docker stats` before
it deletes them, and it reads the memory pressure file as well, if the host
has one (Linux only).

```bash
docker stats --no-stream --format 'table {{.Name}}\t{{.MemUsage}}\t{{.CPUPerc}}' $(docker ps --filter "name=$CLUSTER" --format '{{.Names}}')
[ -r /proc/pressure/memory ] && cat /proc/pressure/memory
```

<!-- gate: output -->
```
NAME                             MEM USAGE / LIMIT     CPU %
p06-03-collector-control-plane   641.1MiB / 15.33GiB   5.72%
p06-03-collector-worker          283.6MiB / 15.33GiB   1.21%
some avg10=0.00 avg60=0.00 avg300=0.00 total=49
full avg10=0.00 avg60=0.00 avg300=0.00 total=46
```

The two nodes used 641.1 MiB and 283.6 MiB after the lab, about 0.9 GiB
together. That is what this run measured, not a sizing rule. Cleanup deletes
the kind cluster:

```bash
kind delete cluster --name "$CLUSTER"
```

<!-- gate: output -->
```
Deleting cluster "p06-03-collector" ...
Deleted nodes: ["p06-03-collector-control-plane" "p06-03-collector-worker"]
```

### Cited, not run {#collector-not-run}

The lab did not run the items below, and this section has no captured output
for them. Each item names its source, or says that the chapter has none.

- **The k8s resolver.** The lab used the dns resolver on a headless Service,
  which needs no API access. The k8s resolver needs get, list and watch on
  EndpointSlices in the target namespace. See the
  [loadbalancing exporter README](https://github.com/open-telemetry/opentelemetry-collector-contrib/blob/main/exporter/loadbalancingexporter/README.md).
- **Exporter-level retry.** The `loadbalancing` exporter's own
  `sending_queue`, `retry_on_failure` and `timeout` (the README's "Resiliency
  options 1") are the settings that re-route data to a healthy endpoint when
  the resolved list changes. The README says they are off by default. In
  0.167.0 the queue is on by default (`factory.go` at
  [v0.167.0](https://github.com/open-telemetry/opentelemetry-collector-contrib/blob/v0.167.0/exporter/loadbalancingexporter/factory.go),
  and a capacity of 1000 in step 9f), while `retry_on_failure` and `timeout`
  are off. The lab did not enable `retry_on_failure`, so it did not show that
  it saves the spans of step 9g. The sub-exporters' own
  queue and retry (its "Resiliency options 2") are on by default, and the lab
  saw their retries and their drop in the agent log. The same README says a
  persistent queue is not supported for the sub-exporters.
- **Two replicas behind a plain Service.** Step 9a says that a Service picks
  a Pod for each connection, so the spans of a trace can land on both
  replicas. That follows from the tail sampling README's rule, and no step
  here ran a plain Service.
- **TLS between the agents and the gateways.** The lab used plain OTLP
  inside a policy-fenced namespace. Steps 1 to 5 show TLS on the OTLP
  receivers and the Tempo hop.
- **Exemplars, end to end.** The lab made no exemplar. A working chain needs
  Prometheus exemplar storage, an OpenMetrics scrape and a Prometheus data
  source setting, `exemplarTraceIdDestinations`, that points at Tempo. The
  existing
  [`grafana-datasources.yaml`](../examples/bookstore-platform/observability/grafana-datasources.yaml)
  does not set it. Step 7 describes the idea. The
  [Prometheus feature flags page](https://prometheus.io/docs/prometheus/latest/feature_flags/#exemplars-storage)
  covers the storage and the OpenMetrics scrape, and the
  [Grafana Prometheus data source page](https://grafana.com/docs/grafana/latest/datasources/prometheus/configure/)
  shows `exemplarTraceIdDestinations` in its provisioning example.
- **Other tail sampling policies.** Only `status_code` ran. The
  `probabilistic` policy takes `sampling_percentage`. The
  [tail sampling README](https://github.com/open-telemetry/opentelemetry-collector-contrib/blob/main/processor/tailsamplingprocessor/README.md)
  describes the latency, composite and other policy types.
- **Tempo and Grafana.** Neither ran in this lab. A debug exporter stood in
  for Tempo, and the derived metrics were read from the gateways, not from
  Prometheus or Grafana.
- **The alert rules of step 9f.** None was evaluated, and the failed-resolution
  rule is read from one scrape after the outage. They follow the
  [scaling page](https://opentelemetry.io/docs/collector/scaling/) and the
  [internal telemetry page](https://opentelemetry.io/docs/collector/internal-telemetry/),
  and no Prometheus evaluated them.
- **OBI.** Beyla is now OpenTelemetry eBPF Instrumentation (OBI), donated by
  Grafana Labs in 2025. The first release was an alpha
  ([release post](https://opentelemetry.io/blog/2025/obi-announcing-first-release/)),
  and 1.0.0 shipped on 2026-10-30 (1.0.1 followed on 2026-12-11)
  ([releases](https://github.com/open-telemetry/opentelemetry-ebpf-instrumentation/releases)).
  A DaemonSet needs `hostPID` and either privileged mode or added
  capabilities ([Kubernetes setup page](https://opentelemetry.io/docs/zero-code/obi/setup/kubernetes/)),
  which `restricted` refuses, so it was not run.

### 10. One request, timed hop by hop {#timing}

**Run it with its script.** The blocks in steps 10a to 10g show what
[labs/06-03-timing.sh](../examples/security-lab/labs/06-03-timing.sh) runs,
so do not paste them as they stand.
From the root of the repository:
`bash full-guide/examples/security-lab/labs/06-03-timing.sh`.

Step 9 timed the Collector tiers. This step times one request twice: from
outside with curl, and from inside with the spans of each hop. curl reports
222.1 ms, and the first span, the storefront's server span, reports 215.7 ms.
Where did the other 6.4 ms go, and which tool can say? The method needs three
things: a response header that names the request, a trace backend that keeps
the spans, and arithmetic on times from one clock.

Steps 10a to 10g run in a kind cluster of their own, with the script
[`06-03-timing.sh`](../examples/security-lab/labs/06-03-timing.sh). `$NS` and
`$CLUSTER` are both `p06-03-timing`. Step 10a makes the cluster, step 10b the
rig, step 10c times one request with curl, step 10d reads the same request as
spans, step 10e puts both in one ledger, step 10f adds two more requests, and
step 10g measures the footprint and cleans up. Step 10b ends with a deliberate
refused connection. The script's awk helpers, `spans` and `ledger`, read the
debug exporter's text. They are in the script, and you do not run them.

### 10a. The tools and the cluster {#timing-cluster}

The script downloads kind and kubectl at pinned releases and compares each
download with the SHA-256 that its project publishes beside it. Then it makes
a one-node cluster from the `restricted` default of
`examples/security-lab/kind/`. etcd runs without fsync, because the cluster is
disposable. Never set that on a cluster whose data you need.

<!-- gate: output -->
```
kind v0.33.0: sha256 aee6151561422756... matches the pin and the published file
kubectl v1.37.2: sha256 c04487523e7aa7d1... matches the pin and the published file
```

```bash
kubectl get nodes
```

<!-- gate: output -->
```
NAME                          STATUS   ROLES           AGE   VERSION
p06-03-timing-control-plane   Ready    control-plane   22s   v1.37.0
```

### 10b. The rig and the front door {#timing-rig}

The rig is a stand-in. The Bookstore's binaries emit no spans (step 6 says
so), so three Envoy proxies play storefront, orders and payments. Each has a
fixed delay from the fault filter: 30, 60 and 120 ms. A hop's own time then
has a known answer. The Collector's debug exporter prints the spans. Tempo is
not used here. The Deployments, the NetworkPolicies and the Envoy configs are
long, so this part does not repeat them. They are heredocs in the script, as
`workloads.yaml`, `policies.yaml` and one `envoy-*.yaml` per proxy.

Security follows the baseline. The namespace is `restricted`, default-deny
policies apply, and every Pod carries the baseline of
[01.01](../01-core-workloads/01-pods.md): non-root, a `RuntimeDefault`
seccomp profile, no privilege escalation, a read-only root filesystem, all
capabilities dropped, no service account token, and resource requests and
limits. The images are pinned by digest. The front door's self-signed key sits
in one Secret, which goes away with the cluster. The Envoy OpenTelemetry
tracer is marked "work-in-progress ... not intended for production use", so
the chapter uses it to show the method only. The services would use the SDKs
of [step 6](#propagation). The debug exporter prints what it receives, peer
addresses and URLs included, so it is a lab tool. The edge starts a new trace,
because the client sends no `traceparent`. That is the rule of
[step 6](#propagation), point 3.

The three delays are in the configs:

```bash
grep -H -o 'fixed_delay: [0-9.]*s' envoy-storefront.yaml envoy-orders.yaml envoy-payments.yaml
```

<!-- gate: output -->
```
envoy-storefront.yaml:fixed_delay: 0.030s
envoy-orders.yaml:fixed_delay: 0.060s
envoy-payments.yaml:fixed_delay: 0.120s
```

The policies let the client reach the front door only, so a request from the
client to the second hop is refused on purpose. curl gives up after its
4-second limit:

```bash
kubectl -n "$NS" exec client -- curl -sS -m 4 -o /dev/null "http://orders:8080/"; echo "curl exit code: $?"
```

<!-- gate: output -->
```
curl: (28) Connection timed out after 4002 milliseconds
command terminated with exit code 28
curl exit code: 28
```

Exit code 28 is curl's timeout, so the policy dropped the packets. One earlier
run of this rig failed at once instead, with exit code 7 (connection refused
after 1 ms), so a refused connection can look either way. Both mean that the
second hop is closed to the client.

### 10c. What curl reports {#timing-curl}

curl can time the phases of a request with `-w`. The format file below lists
the seven fields. Each line ends with `\n`, because curl reads a format file
with its line ends removed. The manual page does not say that. The first run
of the lab showed it: without `\n`, the labelled lines ran together.

```bash
cat timing.fmt
```

<!-- gate: output -->
```
request     %header{x-request-id}\n
namelookup  %{time_namelookup}\n
connect     %{time_connect}\n
appconnect  %{time_appconnect}\n
pretransfer %{time_pretransfer}\n
firstbyte   %{time_starttransfer}\n
total       %{time_total}\n
```

`%header{name}` was added in curl 7.84.0, and the lab image has 8.10.1. On an
older curl the request line would not work, so check `curl --version` first.

Then the curl run, which writes the file's fields for one request:

```bash
kubectl -n "$NS" exec client -- curl -s -o /dev/null --cacert /files/tls.crt -w @/files/timing.fmt https://storefront/ | tee curl-1.txt
```

<!-- gate: output -->
```
request     81e540e7-9356-97c3-a6fb-9f84fb5f5e8f
namelookup  0.001132
connect     0.001517
appconnect  0.005750
pretransfer 0.005828
firstbyte   0.222085
total       0.222143
```

The manual measures each time from the start of the request, in seconds, so
each phase is a difference of two fields:

- DNS lookup: `namelookup`.
- TCP connect: `connect` minus `namelookup`.
- TLS handshake: `appconnect` minus `connect`.
- Request sent: `pretransfer` minus `appconnect`. The manual does not name
  this interval, so calling it "request sent" is the lab's reading.
- Wait for the first byte: `firstbyte` minus `pretransfer`.

The manual does not say what the times are on a reused connection. Step 10f
shows `connect` and `appconnect` at 0.000 there. That is observed in the lab,
not documented.

### 10d. The same request as spans {#timing-spans}

The response's `x-request-id` finds the trace. Envoy can set that header on
every response (`always_set_request_id_in_response`). Each proxy also puts the
same ID on its server span, as the tag `guid:x-request-id`. The tag and the
span names (`ingress` and `router orders egress`) are observed in the lab. The
table below prefixes each name with the service and the span kind. The tracing
overview does not name them.

Three terms, all read from the span table below. Start is the span's offset
from the first span. Duration is its length. Self time is its duration minus
the durations of its children. A server span's self time is its own work: the
injected delay plus a little. A client span's self time is the connect, send
and receive between two proxies. Every figure is rounded to 0.1 ms, so
subtracting two printed durations can differ from a printed self time by 0.1.

The self-time formula assumes the children run one after another inside the
parent's window, as the three hops of this rig do. With parallel children the
intervals overlap, so subtract the length of their union, not the sum of their
durations. A child that outlives its parent, or runs detached, breaks the
formula too. This lab has none of these, so it did not test them. That caveat
is the author's reasoning, not a cited source.

The helpers read the debug exporter's text output. Its README warns that the
output format is not guaranteed and may change at any time, so the helpers
are tied to Collector 0.167.0. For real use, read spans from the trace
backend's API.

The spans reach the Collector in batches, not at once. The script polled once
a second, and all five spans had arrived 5 seconds after the response. The
tracer's page lists no flush interval, so this chapter does not state one.

<!-- gate: output -->
```
# the five spans had reached the Collector 5 seconds after the response (the tracer sends spans in batches; polled once a second)
```

The table below is the `spans` helper's output for the request of step 10c.
The comment lines above it name the ID of the response, the trace ID of the
spans that carry it, and the span count:

<!-- gate: output -->
```
# The response carries x-request-id. Every proxy puts it on its server span as the tag guid:x-request-id, so it finds the trace.
# x-request-id of the response: 81e540e7-9356-97c3-a6fb-9f84fb5f5e8f
# trace ID of the spans that carry it: 1dd218e192acb527f657c523b1b2f6d6
# spans in that trace: 5, from 3 services
# ...
   start duration     self  span
     0.0    215.7     31.4  storefront server ingress
    31.4    184.3      1.1    storefront client router orders egress
    32.2    183.2     61.4      orders server ingress
    93.5    121.8      1.2        orders client router payments egress
    94.3    120.6    120.6          payments server ingress
```

The script then checks that the trace has five spans from three services, and
that each hop's own time is between 90 percent of its injected delay and the
delay plus 40 ms. The bound is loose on the low side on purpose: payments'
own time can read a little under its 120 ms delay (an earlier recording
read 119.6 ms and 119.5 ms in two of its requests, and another read 119.4):

<!-- gate: output -->
```
check: the request's trace has five spans from three services: ok
check: each hop's own time is between 90 percent of its injected delay and the delay plus 40 ms: ok
```

### 10e. One ledger {#timing-ledger}

The script joins the curl times and the spans into one ledger. The rows under
"wait for the first byte" add up to it, and nothing before it is in any span:
the proxies started their spans when the request arrived. The ledger for the
first request:

<!-- gate: output -->
```
milliseconds                                    first request
dns lookup                                                1.1
tcp connect                                               0.4
tls handshake                                             4.2
request sent                                              0.1
wait for the first byte                                 216.3
  outside every span                                      0.5
  storefront, own time                                   31.4
  storefront to orders, connect and transfer              1.1
  orders, own time                                       61.4
  orders to payments, connect and transfer                1.2
  payments, own time                                    120.6
download of the body                                      0.1
total (curl time_total)                                 222.1
```

<!-- gate: output -->
```
check: the spans fit inside curl's wait for the first byte: ok
```

Read the ledger in three rules:

1. DNS, TCP and TLS come before every span. In this request they took
   1.1 + 0.4 + 4.2 = 5.7 ms of the 222.1 ms, and no span covers them.
2. The wait for the first byte is the first span plus a share outside every
   span: 215.7 + 0.5 = 216.2, and the ledger shows 216.3 because each figure
   is rounded. That 0.5 ms is probably the request's way in and the
   response's way out. The lab did not separate the two.
3. The rows add up, and each server span's own time is close to its injected
   delay: 31.4, 61.4 and 120.6 ms against 30, 60 and 120.

This rig is one node, with small DNS, TCP and TLS times (1.1, 0.4 and 4.2 ms).
The ledger shows the method, not a typical production split. Gaps across
nodes were not measured. Spans from two machines come from two clocks, and the
OpenTelemetry specification page fetched says nothing about skew, so compare
durations across nodes, not start offsets. When curl is slow and the first
span is not, the time is outside the trace: DNS, the connection, TLS, or a
load balancer or queue in front. For a slow lookup, step 3 of
[02.03](../02-networking/03-dns-and-discovery.md) shows how to see and avoid
the `ndots:5` cost. When the first span is slow, read the self
times down the tree. A large self time on a client span points at the network
or a connection pool between the two proxies.

### 10f. A reused connection {#timing-reuse}

One curl run sends two more requests on one connection. The first is on a new
connection, and the second reuses it:

```bash
kubectl -n "$NS" exec client -- curl -s -o /dev/null -o /dev/null --cacert /files/tls.crt -w @/files/timing.fmt https://storefront/ https://storefront/ | tee curl-2.txt
```

<!-- gate: output -->
```
request     aa7645f6-cd86-9d54-aaac-4ab0f4e7c868
# ...
total       0.222130
request     8479d3a5-590e-9e0f-9b93-a8926366d06d
namelookup  0.000042
connect     0.000000
appconnect  0.000000
pretransfer 0.000145
firstbyte   0.213181
total       0.213231
```

The ledger for all three requests:

<!-- gate: output -->
```
milliseconds                                    first request   new connection           reused
dns lookup                                                1.1              1.2              0.0
tcp connect                                               0.4              0.4              0.0
tls handshake                                             4.2              4.4              0.0
request sent                                              0.1              0.1              0.1
wait for the first byte                                 216.3            216.1            213.0
  outside every span                                      0.5              0.5              0.3
  storefront, own time                                   31.4             31.4             30.2
  storefront to orders, connect and transfer              1.1              0.9              0.3
  orders, own time                                       61.4             61.4             61.3
  orders to payments, connect and transfer                1.2              0.5              0.4
  payments, own time                                    120.6            121.4            120.5
download of the body                                      0.1              0.0              0.0
total (curl time_total)                                 222.1            222.1            213.2
```

<!-- gate: output -->
```
check: all three requests have five spans from three services and hop times near the injected delays: ok
check: the reused connection spent under 1 ms on DNS, TCP and TLS together: ok
check: the new connection paid for a TLS handshake: ok
```

Three things to read in it:

- The reused connection takes DNS, TCP and TLS to 0.0 ms together, where
  the new connection paid 6.0 ms. A reused connection reports 0 for
  `connect` and `appconnect`, so the ledger raises each time to the one
  before it. The reused request's "request sent" is then `pretransfer` minus
  `namelookup`: 0.145 - 0.042 = 0.1 ms.
- The own times of orders and payments barely move: 61.4, 61.4 and 61.3 ms
  for orders, and 120.6, 121.4 and 120.5 for payments. The storefront's
  falls by 1.2 ms, from 31.4 and 31.4 to 30.2. Earlier recordings of this lab
  showed no such fall (30.4 against 30.3 in one, 30.4 against 30.2 in
  another), which points to noise.
- The wait for the first byte falls by 3.3 ms, from 216.3 to 213.0. The two
  gaps between proxies account for about 1.6 ms of it: they fall from 1.1
  and 1.2 ms in the first request to 0.3 and 0.4 ms in the reused one. The
  middle request has 0.9 and 0.5. The storefront's own time accounts for
  1.2 ms. Each column is one request, so a difference under a millisecond may
  be noise. The lab did not look inside Envoy, so it does not show why the
  gaps fall. A pooled connection between the proxies would fit, but the lab
  did not look at it, so it does not show that either.

### 10g. Footprint and cleanup {#timing-cleanup}

The script measured the node container with `docker stats` before it deleted
the cluster, and read the memory pressure file (Linux only):

```bash
docker stats --no-stream --format 'table {{.Name}}\t{{.MemUsage}}\t{{.CPUPerc}}' $(docker ps --filter "name=$CLUSTER" --format '{{.Names}}')
[ -r /proc/pressure/memory ] && cat /proc/pressure/memory
```

<!-- gate: output -->
```
NAME                          MEM USAGE / LIMIT     CPU %
p06-03-timing-control-plane   678.4MiB / 15.61GiB   15.32%
some avg10=0.00 avg60=0.00 avg300=0.00 total=1295
full avg10=0.00 avg60=0.00 avg300=0.00 total=4
```

The node container used 678.4 MiB. The pressure counters read `total=1295`
for `some` and `total=4` for `full`, in microseconds of stall since boot, for
the whole host, so they include whatever else ran on the runner. That is one
run, not a sizing rule. The Pods' own use was not measured,
because `docker stats` reads the node container only. By their manifests the
three proxies request 64 MiB each, the Collector 96 MiB and the client 16 MiB.
The script ends with its summary line, then deletes the kind cluster:

<!-- gate: output -->
```
all checks passed
```

```bash
kind delete cluster --name "$CLUSTER"
```

<!-- gate: output -->
```
Deleting cluster "p06-03-timing" ...
Deleted nodes: ["p06-03-timing-control-plane"]
```

### Cited, not run for step 10 {#timing-not-run}

The lab did not run the items below, and this part has no captured output for
them. Each item names its source, or says that the chapter has none.

- **Tempo and Grafana.** The same trace as a waterfall was not drawn. The
  debug exporter's printed spans were read instead
  ([debug exporter README](https://github.com/open-telemetry/opentelemetry-collector/blob/main/exporter/debugexporter/README.md)).
  [Step 5](#what-tempo-stores) shows what Tempo stores.
- **DNS slowness from the search list.** The `ndots:5` search-list cost is
  taught and measured in
  [02.03 step 3](../02-networking/03-dns-and-discovery.md). This lab did not
  inject a slow lookup. The wording about the search list follows the
  [Kubernetes DNS page](https://kubernetes.io/docs/concepts/services-networking/dns-pod-service/).
- **A trace across nodes or zones.** No gap between nodes was timed, and all
  the spans of this lab share one node's clock. The
  [OpenTelemetry specification page](https://opentelemetry.io/docs/specs/otel/trace/api/#span)
  says nothing about clock skew, so the chapter has no source for it.
- **TLS session resumption.** The handshake was timed (4.2 ms), but no resumed
  session was. The chapter has no source for resumption.
- **Envoy as a production tracer.** The OpenTelemetry tracer is marked
  work-in-progress and not intended for production use. It was not run as one.
  Source: the
  [tracer's API page](https://www.envoyproxy.io/docs/envoy/v1.40.2/api-v3/config/trace/v3/opentelemetry.proto).

## How it works under the hood

- **IDs and the span model.** A trace gets a 16-byte `trace_id` at the first
  span; every span gets an 8-byte `span_id` and records its parent's. Spans
  are emitted **independently** as each operation ends (not as one document);
  the backend groups by `trace_id` and rebuilds the tree from parent links,
  which is why a dropped span shows as a gap, not a corrupt trace.
- **Propagation is just header inject/extract.** The SDK's *propagator*
  serialises `{trace_id, span_id, flags}` into `traceparent` (and optional
  `tracestate`) on egress and parses it on ingress. HTTP carries it in
  headers; messaging carries it in message metadata. Cross-process causality
  is *entirely* this header: no shared clock, no central coordinator.
- **Sampling is a flag in the context.** The `traceparent` `flags` "sampled"
  bit propagates, so a head-sampling decision is consistent across the whole
  trace (all-or-nothing). Tail sampling overrides this in the Collector: it
  buffers spans per `trace_id` until `decision_wait`, applies policies
  (keep-if-error/slow/probabilistic), then exports or drops the whole trace.
  That is why tail sampling *must* be central; one service cannot know if a
  later service errored. Central means one instance per trace. With several
  replicas, a routing tier sends each trace to one of them
  ([step 9d](#collector-traceid)).
- **The Collector is a pipeline.** `receivers` accept OTLP (and other
  formats), `processors` run in order on batches (batch, tail_sampling,
  attribute scrub/PII redaction, resource detection), `exporters` fan out to
  one or more backends. Decoupling here means: change sampling/redaction or
  swap Jaeger↔Tempo by editing Collector config, never redeploying apps.
- **OTLP and backend storage.** Apps speak **OTLP** (gRPC `:4317` / HTTP
  `:4318`) to the Collector. Tempo, like Loki for logs, indexes only trace
  IDs + a little metadata and stores span blocks in object storage (cheap;
  you find traces by ID/exemplar or a TraceQL search, not full-text). Jaeger
  can use Elasticsearch/Cassandra with richer search at higher cost.
- **Overhead is real but bounded.** Span creation is cheap (in-memory) but
  not free; the network/storage cost is dominated by *how many traces you
  keep*. This is why production runs always-on per-request spans with
  **tail-sampling in the Collector** (keep all errors/slow, sample the rest)
  rather than head-sampling away the interesting traces at the source.
- **Profiles are samples, not events.** A CPU profile is a set of stacks taken
  at about 100 stops a second. It is a statistical picture of where the time
  went, not a record of each call. The file is a gzipped protobuf, which is
  why `gzip -t` checks it in 8b. A **delta** profile covers only the change
  over a window, such as the 14 second window of the CPU scrape. A
  **cumulative** profile covers the whole life of the process so far. Pull
  mode scrapes profiles from the service, so the service only has to expose
  the endpoint. Push mode has the app send profiles to the store. The
  [profile types](https://grafana.com/docs/pyroscope/latest/configure-client/profile-types/)
  table lists which types each mode provides.

## Production notes

> **In production:** standardise on **OpenTelemetry** and keep the backend
> behind the **Collector**. Apps emit OTLP to a Collector Service; the
> Collector owns sampling, PII scrubbing and export. You can change vendors,
> add a second backend, or tighten sampling with **zero app redeploys**: the
> same decoupling logging gets from the node agent ([ch.02](02-logging.md)).

> **In production:** use **tail-based sampling** (keep 100% of error/slow
> traces, a few % of the rest). Head sampling at, say, 1% throws away 99% of
> traces *including the one that explains the incident*. Tail sampling costs
> Collector memory, because it buffers each trace. Size it deliberately. One
> Collector sees whole traces. Several replicas split a trace's spans across
> instances, so tail sampling then needs a routing tier in front: all spans of a
> trace must reach the same instance. See [the two tiers](#collector-tiers),
> and the [tail sampling README](https://github.com/open-telemetry/opentelemetry-collector-contrib/blob/main/processor/tailsamplingprocessor/README.md).

> **In production:** **propagate context across async boundaries.** The
> orders → RabbitMQ → payments-worker hop only stays one trace if the trace
> context is injected into the message headers and extracted on consume. A
> missing async propagator is a common cause of "the trace stops at the
> queue", and it sits on the Bookstore's checkout path.

> **In production:** wire the **three pillars together**: `trace_id` on
> every log line ([ch.02](02-logging.md)) and **exemplars** on latency
> histograms ([ch.01](01-observability-metrics.md)). The operational win is
> "alert fires → click the exemplar → see the slow trace → jump to that
> request's logs" in seconds. Tracing without correlation is a curiosity;
> with it, it is the fastest path from symptom to root cause.

> **In production:** managed tracing changes the backend, not the model.
> **EKS**: ADOT (the AWS OTel distro) Collector → X-Ray or AMP-adjacent
> tooling; **GKE**: Cloud Trace via the OTel Collector; **AKS**: Azure
> Monitor / Application Insights via OTLP. All ingest OTLP; instrument once
> with OTel, point the Collector at the cloud exporter.

> **In production:** profiling has a cost, and it is bounded by how you use
> it. The Go diagnostics guide says the CPU profile adds overhead, and that
> one profile should run at a time
> ([go.dev/doc/diagnostics](https://go.dev/doc/diagnostics)). The lab's Alloy
> config scrapes the CPU, memory and goroutine profiles on the same 15 second
> interval. The lab does not test whether those scrapes interfere with each
> other, so treat it as a demonstration and not as a setting to copy. Pull
> mode's scrape interval defaults to 15 seconds, and each CPU scrape is a 14
> second delta. Measure the effect on your service before you raise the rate,
> and take ad hoc profiles with `kubectl port-forward` while you investigate.

> **In production:** a single-binary Pyroscope with local filesystem storage
> is a single node with no high availability. The v2 deployment-modes page
> says local filesystem storage is only supported for single-node
> deployments, and that you should use microservices mode for production
> workloads ([deployment
> modes](https://grafana.com/docs/pyroscope/latest/reference-pyroscope-v2-architecture/deployment-modes/)).
> The 2.0 release notes add the `-architecture.storage` flag. Its default is
> `v1-v2-dual`, which this lab used ([2.0 release
> notes](https://grafana.com/docs/pyroscope/latest/release-notes/v2-0/)). The
> release notes call `v1-v2-dual` the value to leave in place during the
> transition from v1 storage to v2 and do not define it further, so the lab
> does not say which store served its reads. The lab is for learning, not for
> production.

> **In production:** keep pprof off public paths. Serve it on an internal
> port, admit only the scraper through a NetworkPolicy, and never put a
> profile endpoint behind a public Ingress. The Go diagnostics guide has an
> example that registers a `net/http/pprof` handler on its own mux and port
> ([go.dev/doc/diagnostics](https://go.dev/doc/diagnostics)). Step 8f shows the policy and the
> test that proves it.

## Quick Reference

```sh
kubectl get pods -n tracing                                   # Collector + Tempo
kubectl logs -n tracing deploy/otel-collector-opentelemetry-collector  # pipeline health
kubectl get networkpolicy -n tracing                          # the edges that are open
kubectl -n tracing port-forward svc/tempo 3200:3200           # Tempo API (or via Grafana)
# Grafana -> Explore -> Tempo: search by trace_id / service / duration
kubectl -n p06-03-profiling port-forward svc/pyroscope 4040:4040   # pprof and the store
go tool pprof -top -nodecount=10 cpu.pb.gz                         # read a CPU profile
./profilecli query series --url http://localhost:4040 --output=json  # what the store holds
./profilecli query profile --url http://localhost:4040 --query '{service_name="pyroscope"}' \
  --profile-type=process_cpu:cpu:nanoseconds:cpu:nanoseconds --from=now-1h --to=now \
  --output=pprof=stored-cpu.pprof                                  # a stored profile as pprof
# Collector tiers (steps 9a to 9h): read a Collector's own metrics through an allowed Pod
kubectl -n p06-03-collector exec sender-a -- curl -s --max-time 5 \
  http://<COLLECTOR_POD_IP>:8888/metrics | grep '^otelcol_receiver_accepted_spans'
# routing_key: traceID for tail sampling and servicegraph; service only for per-service metrics
# Alerts (the scaling page's advice, not run here):
#   agent otelcol_exporter_queue_size above 60% of otelcol_exporter_queue_capacity
#   any increase in agent otelcol_exporter_send_failed_spans (did not move in step 9g)
#   sustained rise in gateway otelcol_receiver_refused_spans
#   increase of agents' otelcol_receiver_accepted_spans not matched at the gateways
#   any increase in agent otelcol_loadbalancer_num_resolutions{success="false"}
# One request, timed (steps 10c to 10e): curl -w with timing.fmt, the seven fields
kubectl -n "$NS" exec client -- curl -s -o /dev/null --cacert /files/tls.crt -w @/files/timing.fmt https://storefront/
# the response's x-request-id finds the trace: search the tag guid:x-request-id (step 10d; read from debug text, not run in Tempo)
# self time = duration - the durations of the span's children (step 10d)
# wait for the first byte = first span + outside every span (step 10e)
# DNS, TCP and TLS come before every span, so no span covers them (step 10e)
```

W3C traceparent (the wire format that makes it all work):

```
traceparent: 00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01
             ^ver ^ trace-id (16 bytes)             ^ span-id (8B)  ^flags(sampled)
```

Minimal instrumentation contract (per service):

```yaml
env:
  - { name: OTEL_EXPORTER_OTLP_ENDPOINT, value: "https://<COLLECTOR>.tracing.svc.cluster.local:4318" }
  - { name: OTEL_EXPORTER_OTLP_CERTIFICATE, value: "/etc/otel/ca/ca.crt" }
  - { name: OTEL_SERVICE_NAME,           value: "<SERVICE>" }
  - { name: OTEL_PROPAGATORS,            value: "tracecontext" }
  - { name: OTEL_TRACES_SAMPLER,         value: "parentbased_always_on" }  # tail-sample in Collector
# + the OTel SDK + otelhttp (HTTP) + AMQP propagator (async) in the app
```

Checklist:

- [ ] OTel SDK + auto-instrumentation in each service (HTTP **and** AMQP)
- [ ] Context propagated over HTTP **and** message headers (async hop)
- [ ] The public edge starts a new trace (`WithPublicEndpointFn`), and `OTEL_PROPAGATORS` is `tracecontext`
- [ ] Backend endpoint via `OTEL_EXPORTER_OTLP_ENDPOINT` only (no coupling), over `https://` with the CA mounted
- [ ] Tail sampling in the Collector (keep errors/slow), not 1% head sampling
- [ ] More than one Collector replica doing tail sampling: a trace-ID routing tier in front
- [ ] Alert on agent queue over 60 percent, send_failed, gateway refused, failed resolutions, and gateway accepted lagging agent accepted
- [ ] `trace_id` on log lines + exemplars on latency histograms
- [ ] `tracing` is `restricted`; NetworkPolicy admits only Pods labelled as the services that emit spans
- [ ] No personal data or tokens in attributes; a new field gets a redaction rule before it ships
- [ ] pprof on an internal port only, admitted by NetworkPolicy to the scraper
- [ ] Profile endpoints never behind a public Ingress
- [ ] The request ID is in the response header and on the span, so a slow request found by curl can be found in the traces

## Test your understanding

> Try each before opening the answer drawer. The act of trying is the exercise; the answer is the check.

1. **Metrics show catalog's p95 latency tripled to 800ms. Logs show the affected requests but no obvious cause. What does a trace tell you that those two cannot?**
    <details><summary>Show answer</summary>

    A trace shows the **single causal call graph for one slow request** (which span took the time: the orders Postgres write, the RabbitMQ publish, the payments-worker, the DNS lookup, the TLS handshake). Metrics are aggregates (every request mixed together), logs are one-event-at-a-time (no causal join across services). Tracing is the only pillar that answers "for *this* slow request, where did the time actually go?" See §Why this exists.

    </details>

2. **Service A calls Service B, but the trace in Jaeger shows two **disconnected** single-service traces instead of one. What's the most likely cause?**
    <details><summary>Show answer</summary>

    Context propagation is missing: A's HTTP client isn't injecting the `traceparent` header on the outbound call, so B sees no parent context and starts a fresh trace. The fix is to use OTel auto-instrumented HTTP clients (e.g. `otelhttp.NewTransport` in Go) on both sides; auto-instrumentation handles the inject/extract automatically. For async hops (RabbitMQ) the same rule applies but the context rides in **message headers**.

    </details>

3. **The team wants to keep tracing costs low and proposes head-sampling 1% of all traces. What's the operational problem and what's the better default?**
    <details><summary>Show answer</summary>

    Head sampling decides at the trace's **first** span, *before* it knows whether the trace will error or be slow. With 1% head sampling, you sample 99% of errored/slow traces *out*, exactly the ones you need for debugging. **Tail sampling** in the Collector buffers all spans, sees the final trace, and keeps 100% of errors + slow + 1% of the rest: the same ~1% volume but the *useful* 1%. Operationally pricier (Collector RAM), debuggingly invaluable.

    </details>

4. **Hands-on extension: break propagation visibly. With the OTel SDK installed in two services, deliberately remove `otelhttp.NewTransport` from the client. Make a request. What does the Tempo/Jaeger UI show, and what does each service's logs `trace_id` field show?**
    <details><summary>What you should see</summary>

    The UI shows **two separate single-span traces** with different `trace_id`s instead of one trace with two spans. The logs from service A and service B will carry different `trace_id` values, so you cannot join them in Grafana. Re-add the transport, redo the request: one trace, both services' logs share the `trace_id`. This is the visible test of "tracing without propagation is broken tracing."

    </details>

5. **You're considering writing your own custom HTTP header for trace propagation. Why is the W3C `traceparent` standard better?**
    <details><summary>Show answer</summary>

    `traceparent` is a vendor-neutral cross-language standard (W3C Trace Context recommendation), so a Go service, a Python service, a Java service, and any cloud-managed gateway/mesh on the path all inject and extract it correctly without custom code or vendor lock-in. A custom header works only inside your codebase; every external hop (CDN, API gateway, third-party SaaS) strips it. Trace propagation is exactly the place to lean on a standard, not invent.

    </details>

6. **A developer adds the customer's email address to a new span attribute named `contact`. The Collector rules in this chapter are unchanged. Does the address reach Tempo, and what should change?**
    <details><summary>Show answer</summary>

    No. The `contact` key is not in the `allowed_keys` list, so the `redaction` processor removes the attribute before it checks any value, and the address never leaves the Collector. The list is written to fail closed: a key nobody names is dropped. The cost is keeping the list current, so a service that needs a new attribute adds its key on purpose. The list does not inspect values under the keys it keeps. A developer who writes the address into `note` would still pass it through, because `note` is kept and the email pattern is not in `blocked_values`. So the service should not write the address into a span at all; an order ID serves the same purpose.

    </details>

7. **Why is `flat` high for `compress/flate` but `cum` highest for the HTTP
   handler?**
    <details><summary>Show answer</summary>

    Answer from the two tables in step 8c. `flat` is the time spent inside the
    function itself. `compress/flate.(*compressor).findMatch` has the largest
    flat share in the table, 16.78%. `cum` counts the time a function is on
    the stack, including the functions it calls. `net/http.(*conn).serve` has a
    flat value of 0 and a cum of 80.02%, because it runs no code of its own in
    those samples and calls the handler chain below it. Read `flat` to find
    the function that spends the time, and `cum` to find the path it went
    through.

    </details>

8. **A teammate wants `/debug/pprof` on the service's public Ingress, so that
   profiles are easy to fetch. What do you say, and what do you use instead?**
    <details><summary>Show answer</summary>

    Say no. pprof is an admin interface: it shows the program's code paths, and
    a heap profile shows where it allocates. The Go pages carry no warning
    about this, so the rule is the guide's own, not an upstream claim. Admit
    only the scraper to the pprof port with a NetworkPolicy, and let people
    use `kubectl port-forward`, which RBAC controls through the
    `pods/portforward` permission. Step 8f shows it working. A Pod in another
    namespace timed out against the port. After one extra policy admitted it,
    the same request returned 200. After that policy was deleted, the request
    timed out again. A NetworkPolicy refusal is a silent timeout, not an HTTP
    error, so a timeout is what to look for.

    </details>

9. **With `routing_key: service`, why does a tail sampler keep only half
   of some error traces? (Step 9c.)**
    <details><summary>Show answer</summary>

    `service` sends every span of one service name to the same gateway, so the
    spans of one trace are spread over the gateways by service. Each gateway's
    tail sampler decides on the spans it holds. The gateway that holds only the
    OK client span sees no error and drops it. The gateway that holds the
    server span with the error keeps that one span, so the kept trace is half a
    trace. Step 9c counted 3 traces kept whole and 4 kept with one span. Route
    by trace ID, so that each trace is decided in one place.

    </details>

10. **During a gateway outage the agents' sent counter rose from 28 to 56,
    with no failures and an empty queue. After the gateways came back they
    had accepted 0 spans. Where did the 28 new spans go, and what do you
    compare? (Step 9g.)**
    <details><summary>Show answer</summary>

    They did not reach a gateway. The loadbalancing exporter's sent counter
    counts the hand-off to its sub-exporters, and its queue stayed at 0
    because the sub-exporters hold the items in their own queue and retry, so
    neither says anything about delivery. The `Exporting failed. Will retry
    the request after interval.` lines are those retries, against the last
    addresses the dns resolver returned, which it keeps when a lookup fails.
    When the gateways came back and the list of endpoints changed, the log
    shows `Exporting failed. Dropping data.`, 28 spans in all. Compare the
    increase in the agents' `otelcol_receiver_accepted_spans` with the
    increase in the gateways' over the same window. Zero at the gateways means
    none of the 28 arrived. The README names the exporter-level `sending_queue`
    and `retry_on_failure` for re-routing to a healthy endpoint. In 0.167.0
    the queue is on by default (capacity 1000 in step 9f) and
    `retry_on_failure` is off. The lab did not enable `retry_on_failure`, so it
    is not known whether it would have saved the spans.

    </details>

11. **curl reports 222.1 ms in total and the first span lasts 215.7 ms. Where
    are the other 6.4 ms, and why is none of it in a trace? (Step 10e.)**
    <details><summary>Show answer</summary>

    DNS (1.1 ms), TCP connect (0.4 ms) and TLS handshake (4.2 ms), 5.7 ms
    together, come before the first span. Request sent (0.1 ms), outside every
    span (0.5 ms) and the body (0.1 ms) make up the rest: 1.1 + 0.4 + 4.2 +
    0.1 + 0.5 + 0.1 = 6.4. None is in a trace, because the proxies started
    their spans when the request arrived.

    </details>

12. **In step 10f the wait for the first byte falls from 216.3 to 213.0 ms on
    the reused connection, and the gaps between proxies fall from 1.1 and
    1.2 ms to 0.3 and 0.4 ms. What does the ledger show, and what does it not
    show? (Step 10f.)**
    <details><summary>Show answer</summary>

    The wait fell 3.3 ms. About 1.6 ms of it is in the two gaps, the connect
    and transfer between two proxies, and 1.2 ms is in the storefront's own
    time, so the saving is not only in the client spans. It does not show why.
    Each column is one request, so a difference under a millisecond may be
    noise. The middle request had 0.9 and 0.5 ms, and earlier recordings
    showed no fall in the storefront's own time. The lab did not look inside
    Envoy's pool, so a pool would fit the gaps, and that is all that can be
    said.

    </details>

## Further reading

- **Rosso et al., _Production Kubernetes_, ch.9, Observability** (tracing as
  the third pillar; correlating traces with metrics and logs as a platform
  capability).
- Official: <https://opentelemetry.io/docs/> (SDK, the Collector,
  receivers/processors/exporters), the W3C Trace Context spec
  <https://www.w3.org/TR/trace-context/>, and the Kubernetes tracing/
  instrumentation note
  <https://kubernetes.io/docs/concepts/cluster-administration/system-traces/>.
- The SDK environment variables, including `OTEL_PROPAGATORS` and its
  default: <https://opentelemetry.io/docs/specs/otel/configuration/sdk-environment-variables/>.
- The Collector's redaction processor, with its `allow_all_keys`,
  `allowed_keys` and `blocked_values` settings:
  <https://github.com/open-telemetry/opentelemetry-collector-contrib/tree/main/processor/redactionprocessor>.
- `otelhttp`, with the public-endpoint option:
  <https://pkg.go.dev/go.opentelemetry.io/contrib/instrumentation/net/http/otelhttp>.
- Profiling: [go.dev/doc/diagnostics](https://go.dev/doc/diagnostics), how to
  serve pprof on another mux and port, and the cost of each profile;
  [go.dev/blog/pprof](https://go.dev/blog/pprof), how to read the flat, cum
  and sum columns; and [pkg.go.dev/net/http/pprof](https://pkg.go.dev/net/http/pprof),
  the handlers and their `seconds` parameter.
- Pyroscope: [pull mode with Grafana Alloy for
  Go](https://grafana.com/docs/pyroscope/latest/configure-client/grafana-alloy/go_pull/)
  and [profilecli](https://grafana.com/docs/pyroscope/latest/view-and-analyze-profile-data/profile-cli/),
  the command-line client for the store.
- Not run here: [span
  profiles](https://grafana.com/docs/pyroscope/latest/configure-client/trace-span-profiles/),
  [Go span
  profiles](https://grafana.com/docs/pyroscope/latest/configure-client/trace-span-profiles/go-span-profiles/),
  [Alloy eBPF on
  Kubernetes](https://grafana.com/docs/pyroscope/latest/configure-client/grafana-alloy/ebpf/setup-kubernetes/)
  and [Parca Agent](https://www.parca.dev/docs/parca-agent).
- The Collector in two tiers: the
  [loadbalancing exporter README](https://github.com/open-telemetry/opentelemetry-collector-contrib/blob/main/exporter/loadbalancingexporter/README.md)
  for the routing keys and resolvers, the
  [tail sampling README](https://github.com/open-telemetry/opentelemetry-collector-contrib/blob/main/processor/tailsamplingprocessor/README.md)
  for the same-instance rule, and the
  [servicegraph](https://github.com/open-telemetry/opentelemetry-collector-contrib/blob/main/connector/servicegraphconnector/README.md)
  and [spanmetrics](https://github.com/open-telemetry/opentelemetry-collector-contrib/blob/main/connector/spanmetricsconnector/README.md)
  READMEs.
- Source read for the claims of step 9: the loadbalancing exporter's
  [`factory.go`](https://github.com/open-telemetry/opentelemetry-collector-contrib/blob/v0.167.0/exporter/loadbalancingexporter/factory.go)
  (the default queue), the servicegraph connector's
  [`connector.go`](https://github.com/open-telemetry/opentelemetry-collector-contrib/blob/v0.167.0/connector/servicegraphconnector/connector.go)
  (`onExpire` and `getPeerHost`, for `unknown`) and the
  [batch processor README](https://github.com/open-telemetry/opentelemetry-collector/blob/v0.167.0/processor/batchprocessor/README.md)
  (its deprecation).
- Running and watching the tiers: the
  [Collector scaling page](https://opentelemetry.io/docs/collector/scaling/),
  the [internal telemetry page](https://opentelemetry.io/docs/collector/internal-telemetry/)
  and the Kubernetes
  [Service traffic policy page](https://kubernetes.io/docs/concepts/services-networking/service-traffic-policy/),
  for `internalTrafficPolicy`.
- Not run here: OBI, in its [first release
  post](https://opentelemetry.io/blog/2025/obi-announcing-first-release/),
  [releases](https://github.com/open-telemetry/opentelemetry-ebpf-instrumentation/releases)
  and [Kubernetes setup page](https://opentelemetry.io/docs/zero-code/obi/setup/kubernetes/);
  and exemplars, in the [Prometheus feature flags
  page](https://prometheus.io/docs/prometheus/latest/feature_flags/#exemplars-storage)
  and the [Grafana Prometheus data source
  page](https://grafana.com/docs/grafana/latest/datasources/prometheus/configure/).
- Timing one request (step 10): curl's manual, the `--write-out` section,
  <https://curl.se/docs/manpage.html>; Envoy's
  [tracing overview](https://www.envoyproxy.io/docs/envoy/v1.40.2/intro/arch_overview/observability/tracing),
  the OpenTelemetry tracer's
  [API page](https://www.envoyproxy.io/docs/envoy/v1.40.2/api-v3/config/trace/v3/opentelemetry.proto),
  with its work-in-progress notice, and the
  [fault filter](https://www.envoyproxy.io/docs/envoy/v1.40.2/configuration/http/http_filters/fault_filter);
  the Collector's
  [debug exporter README](https://github.com/open-telemetry/opentelemetry-collector/blob/main/exporter/debugexporter/README.md);
  and the Kubernetes
  [DNS page](https://kubernetes.io/docs/concepts/services-networking/dns-pod-service/).
