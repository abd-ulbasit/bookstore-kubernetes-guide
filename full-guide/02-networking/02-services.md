# 02: Services

> A Service is a **stable name + virtual IP** in front of a churning set of Pod
> IPs. The four types (ClusterIP/NodePort/LoadBalancer/ExternalName),
> Endpoints vs. EndpointSlices, how kube-proxy turns a ClusterIP into a real
> DNAT (iptables vs. nftables vs. eBPF), headless Services, session affinity,
> and `externalTrafficPolicy`, applied by wiring every Bookstore tier with
> ClusterIP Services. Then the address plan for Pods and Services, dual-stack,
> ServiceCIDR, and `trafficDistribution`, on a cluster of its own.

**Estimated time:** ~15 min read · ~50 min hands-on

**Prerequisites:** [Part 02 ch.01](01-networking-model.md): the IP-per-Pod fabric · [Part 01 ch.04](../01-core-workloads/04-replicasets-and-deployments.md): the Pods Services front

**You'll know after this:**

- choose between ClusterIP, NodePort, LoadBalancer, and ExternalName
- read EndpointSlices and explain how kube-proxy programs DNAT (iptables /
  nftables / eBPF)
- configure a headless Service for direct Pod IPs
- use `sessionAffinity` and `externalTrafficPolicy` correctly
- wire every Bookstore tier behind a stable ClusterIP
- size Pod and Service ranges and check two clusters for overlap
- give a Service both IP families, and extend its range with a ServiceCIDR
- choose between `internalTrafficPolicy` and `trafficDistribution`, and read the
  EndpointSlice hints

<!-- tags: networking, services, clusterip, endpointslices, kube-proxy, dual-stack, servicecidr, trafficdistribution -->

## Why this exists

[ch.01](01-networking-model.md) gave every Pod a routable IP on a flat
network. But Pod IPs are **ephemeral**: a rollout
([Part 01 ch.04](../01-core-workloads/04-replicasets-and-deployments.md))
replaces every `catalog` Pod with new ones on new IPs; the HPA
([Part 06 ch.04](../06-production-readiness/04-autoscaling.md)) adds and removes
them; a crash reschedules one elsewhere. If `storefront` hardcoded a `catalog`
Pod IP it would break on the next deploy, and there are *several* catalog
Pods; which one?

A **Service** is the answer to both problems at once: a **stable virtual IP and
DNS name** that **load-balances** across the *current set of Ready Pods*
selected by label. The set changes constantly; the Service's identity does not.
This is the [Service Discovery](#further-reading) pattern, and it is the layer
that finally makes the Bookstore a connected system: `storefront → catalog`,
`storefront → orders`, `catalog → postgres`, `orders → rabbitmq` all become
*stable names*, not moving targets.

## Mental model

A Service is **a stable front door with an always-current address book**.

- The **front door** is a `ClusterIP`: a virtual IP that never changes for the
  Service's lifetime, plus a DNS name ([ch.03](03-dns-and-discovery.md)).
  Clients only ever know the door.
- The **address book** is the set of **endpoints**: the IP:port of every Pod
  that (a) matches the Service's label `selector` and (b) is **Ready** (passes
  its readiness probe, [Part 01 ch.02](../01-core-workloads/02-health-and-lifecycle.md)).
  A controller keeps it continuously in sync as Pods come and go.
- **kube-proxy** ([Part 00 ch.05](../00-foundations/05-node-components.md)) is
  the doorman on every node: it programs the kernel so a packet *to the front
  door* is rewritten (**DNAT**) to *one of the current address-book entries*.
  It is **not** a proxy process in the data path for ClusterIP; it configures
  iptables/nftables/eBPF and the kernel does the forwarding.

So: you talk to a name that never moves; Kubernetes keeps the name pointing at
exactly the healthy Pods, and rewrites your packets to land on one. The Service
**is the decoupling** between "who I call" and "which Pod answers".

## Threats and controls

A Service is a route, so its threats are about where a route leads and who
may add to one. A Service is not an access control: it does not decide who
may connect. [ch.06](06-network-policies.md) does that, and the flat network
that lets any Pod reach any Service is named in
[ch.01](01-networking-model.md). The table covers what this chapter teaches
against the Service itself.

| Threat | Control taught here | Goes deeper |
|---|---|---|
| The Service is reachable from outside the cluster because its type was changed without a decision | `ClusterIP` by default. A `NodePort` or `LoadBalancer` is an exposure decision, taken at the edge ([ch.04](04-ingress.md), [ch.05](05-gateway-api.md)) | [10.04](../10-cloud-and-managed-kubernetes/04-cloud-networking-and-load-balancing.md) |
| Whoever can create a Service with `spec.externalIPs` intercepts traffic to that IP (CVE-2020-8554, unfixed upstream) | No `externalIPs` field. [Upstream deprecated it in v1.36](https://kubernetes.io/blog/2026/05/14/kubernetes-v1-36-deprecation-and-removal-of-service-externalips/) | [05.07](../05-security/07-admission-control-and-policy-as-code.md) |
| A Pod that carries a selector's labels becomes an endpoint, whoever created it. A selector wider than one tier sends one tier's traffic to another tier's Pods | Narrow selectors that name the tier's own `app` label. RBAC decides who may create a Pod with those labels | [05.01](../05-security/01-authn-authz-rbac.md) |
| Write access to Endpoints or EndpointSlices lets a user send a Service's traffic to locations it could not reach otherwise (CVE-2021-25740, unfixed upstream) | No write access to Endpoints or EndpointSlices outside the controllers. [Upstream says](https://kubernetes.io/docs/concepts/services-networking/service/#services-without-selectors) endpoint IPs must not be loopback or link-local, and cannot be another Service's ClusterIP. Other addresses are allowed, so the write is the control point | [05.01](../05-security/01-authn-authz-rbac.md) |

The last two rows are RBAC questions. Who may create a Pod with a label, and
who may write an endpoint, decide whether a selector can be trusted. Both are
answered in [05.01](../05-security/01-authn-authz-rbac.md).

## Diagrams

### client → Service → kube-proxy DNAT → Pod (Mermaid)

```mermaid
flowchart LR
    cli["storefront Pod<br/>opens conn to<br/>catalog ClusterIP:80"]
    subgraph node["client's node (Linux kernel dataplane)"]
        kp["kube-proxy-programmed rules<br/>(iptables / nftables / eBPF)<br/>match dst = catalog ClusterIP:80"]
        ct["conntrack<br/>(remembers the chosen<br/>backend for this flow)"]
    end
    es["EndpointSlice: catalog<br/>Ready Pod IPs:<br/>10.244.2.9:8080<br/>10.244.1.4:8080<br/>10.244.3.6:8080"]
    p1["catalog Pod A<br/><I>(not chosen this flow)</i>"]
    p2["catalog Pod B"]
    p3["catalog Pod C<br/><I>(not chosen this flow)</i>"]

    cli -->|"dst: ClusterIP:80"| kp
    es -.->|"controller keeps rules in sync<br/>with READY endpoints"| kp
    kp -->|"DNAT: pick one endpoint<br/>(≈ even), rewrite dst"| ct
    ct -->|"rewritten: dst 10.244.1.4:8080"| p2
    p1 -.-|"endpoint, idle for this flow"| es
    p3 -.-|"endpoint, idle for this flow"| es
    note["No NAT box, no proxy hop: the NODE's kernel rewrites the packet.<br/>targetPort 8080 = the Pod's port; port 80 = the Service's port."]
    ct -.-> note
    %% order: es p1
    %% order: es p3
    %% order: ct p1
    %% order: ct p3
```

### Service types ladder (ASCII)

```
 reachability ladder — each type ADDS exposure on top of the previous
 ───────────────────────────────────────────────────────────────────────
 ExternalName  : DNS CNAME → external host   (NO proxy, NO selector)
                 e.g. db.bookstore.svc → my-rds.amazonaws.com

 ClusterIP     : stable virtual IP, IN-CLUSTER only            ◄ default
   └─ catalog / storefront / orders / redis / rabbitmq (Bookstore)

 NodePort      : ClusterIP  +  <NodeIP>:3xxxx on EVERY node
   └─ external reachable via any node IP (basic/manual exposure)

 LoadBalancer  : NodePort   +  a real external LB (cloud provisions it)
   └─ ClusterIP ⊂ NodePort ⊂ LoadBalancer  (superset adds, never replaces)

 headless (clusterIP: None): NO VIP at all → DNS returns the Pod IPs
   └─ used by the postgres StatefulSet (per-Pod stable DNS, ch.01 ch.03)
```

## Hands-on with the Bookstore

**Assumed working directory: the guide repo root (`full-guide/`).** Requires
the `bookstore` namespace and the catalog + storefront Deployments
([Part 01 ch.04](../01-core-workloads/04-replicasets-and-deployments.md)). This
chapter also adds the **orders** Deployment and minimal **redis** / **rabbitmq**
so every addressable tier has a real backend to put a Service in front of.

**Start here directly.** From the repository root, `make lab-start CH=02.02`
brings a local kind cluster to step 1
([how it works](../examples/labs/README.md)).

> **Scaffolding decision: redis & rabbitmq.** They are referenced in the
> Bookstore narrative but were not yet manifested. Part 02 needs them as
> concrete **Service/DNS/policy targets**, so this chapter adds deliberately
> minimal Deployments: `12-redis.yaml` (official `redis:7`) and
> `13-rabbitmq.yaml` (`rabbitmq:3.13-management`), no persistence. Redis has no
> auth. The broker has no `guest` account: its one login comes from the
> `db-credentials` Secret ([Part 03 ch.02](../03-config-and-storage/02-secrets.md#the-broker-login)).
> They are **networking scaffolding only**; durable storage/config is
> [Part 03](../03-config-and-storage/01-configmaps.md), HA is
> [Part 03 ch.05](../03-config-and-storage/05-stateful-data-patterns.md). The
> Go services degrade gracefully with `REDIS_ADDR`/`AMQP_URL` unset (see
> [`app/catalog/main.go`](../examples/bookstore/app/catalog/main.go)), but the
> orders manifest sets `AMQP_URL` from that Secret, so orders publishes to this
> broker.

### 1. The backends these Services will select

New files (minimal, official images: pulled from the registry, **no
`kind load`**):
[`12-redis.yaml`](../examples/bookstore/raw-manifests/12-redis.yaml),
[`13-rabbitmq.yaml`](../examples/bookstore/raw-manifests/13-rabbitmq.yaml),
and the orders API
[`14-orders-deploy.yaml`](../examples/bookstore/raw-manifests/14-orders-deploy.yaml)
(same shape as `10-catalog-deploy.yaml`: probes from
[ch.02](../01-core-workloads/02-health-and-lifecycle.md), resources from
[ch.03](../01-core-workloads/03-resources-and-qos.md), native `preStop` sleep
because the image is distroless: no shell).

```sh
# from the repo root (full-guide/)
kubectl apply -f examples/bookstore/raw-manifests/12-redis.yaml
# The broker takes its login from db-credentials, so the Secret goes first.
kubectl apply -f examples/bookstore/raw-manifests/16-db-credentials.yaml
kubectl apply -f examples/bookstore/raw-manifests/13-rabbitmq.yaml
# orders (like catalog) carries DB_DSN, so it needs Postgres + the schema Job.
# These come from the earlier chapters' prerequisite chain; re-applying is harmless
# (idempotent) and keeps this chapter runnable on its own. orders' /readyz only
# goes Ready once the schema exists — gate on the migrate Job completing.
kubectl apply -f examples/bookstore/raw-manifests/20-postgres-statefulset.yaml
kubectl rollout status statefulset/postgres -n bookstore
kubectl apply -f examples/bookstore/raw-manifests/21-db-migrate-job.yaml   # schema
kubectl wait --for=condition=complete job/db-migrate -n bookstore --timeout=120s
kubectl apply -f examples/bookstore/raw-manifests/14-orders-deploy.yaml   # needs bookstore/orders:dev loaded
kubectl get deploy -n bookstore
```

### 2. A ClusterIP Service per tier

New file
[`40-services.yaml`](../examples/bookstore/raw-manifests/40-services.yaml):
five ClusterIP Services, one per app tier, and a headless Service for
`payments-worker`. The headless one has no endpoints in this chapter, because
that Deployment is not applied. Each `selector` is a **subset of the target
Deployment's pod-template labels** (`app: catalog` matches the
`10-catalog-deploy.yaml` pods, etc.). The inline catalog Service:

```yaml
apiVersion: v1
kind: Service
metadata:
  name: catalog
  namespace: bookstore
  labels: { app: catalog, app.kubernetes.io/part-of: bookstore }
spec:
  type: ClusterIP            # default; in-cluster virtual IP only
  selector:
    app: catalog             # subset of 10-catalog-deploy pod labels
  ports:
    - name: http
      port: 80               # the STABLE Service port (catalog.bookstore:80)
      targetPort: http       # → the container's NAMED port (8080)
```

(`storefront`, `orders`, `redis`, `rabbitmq` follow the same pattern in the
file; `rabbitmq` additionally exposes `15672` for its management UI.)

> **Coexistence with the canary Service.** [Part 01
> ch.08](../01-core-workloads/08-deployment-strategies.md)'s
> `30-catalog-canary.yaml` *also* defines a Service named `catalog` in
> `bookstore` (the manual-canary teaching variant). This `40-services.yaml`
> defines the **canonical** `catalog` Service for the canonical
> `10-catalog-deploy.yaml`. They share the same name+namespace and **both
> select `app: catalog`**, so they are *compatible* (a whole-directory apply is
> last-write-wins on an identical object; the selector is the same either way).
> They pair with **mutually exclusive backends**: run *either* the canonical
> catalog (`10-` + `40-`) *or* the canary stack (`30-`), never both: exactly
> the lineage rule from ch.08. A whole-dir dry-run is valid in both cases.

```sh
# from the repo root (full-guide/)
kubectl apply -f examples/bookstore/raw-manifests/40-services.yaml
kubectl get svc -n bookstore
```

<!-- gate: output -->
```text
service/catalog created
service/storefront created
service/orders created
service/redis created
service/rabbitmq created
service/payments-worker created
```

<!-- gate: output -->
```text
NAME              TYPE        CLUSTER-IP      EXTERNAL-IP   PORT(S)              AGE
catalog           ClusterIP   10.96.82.50     <none>        80/TCP               1s
orders            ClusterIP   10.96.43.23     <none>        80/TCP               0s
payments-worker   ClusterIP   None            <none>        8080/TCP             0s
postgres          ClusterIP   None            <none>        5432/TCP             68s
rabbitmq          ClusterIP   10.96.60.96     <none>        5672/TCP,15672/TCP   0s
redis             ClusterIP   10.96.243.123   <none>        6379/TCP             0s
storefront        ClusterIP   10.96.16.125    <none>        80/TCP               0s
```

`payments-worker` and `postgres` show `None`: both are headless, and
`payments-worker` has no endpoints in this chapter. The other five have a
virtual IP. The lab ran without `orders` and `rabbitmq`, which no step here
calls, so those two Services have no endpoints either.

Wait for catalog before you read its endpoints. With `15-catalog-config.yaml`
applied, catalog reads `REDIS_ADDR`, and its readiness check opens a
connection to `redis.bookstore.svc.cluster.local`, a name this file has just
created. The Pods therefore turn Ready only once the Services exist. In the
lab run they took about a minute after the Services appeared, and a wait placed
before this step timed out at 300 seconds with 0 of 3 Pods available.

```sh
kubectl rollout status deploy/catalog -n bookstore --timeout=300s
# The "address book": endpoints are the READY Pods the selector matched.
kubectl get endpointslices -n bookstore -l kubernetes.io/service-name=catalog -o wide
```

<!-- gate: output -->
```text
Waiting for deployment "catalog" rollout to finish: 0 of 3 updated replicas are available...
# ...
deployment "catalog" successfully rolled out
```

<!-- gate: output -->
```text
NAME            ADDRESSTYPE   PORTS   ENDPOINTS                             AGE
catalog-7864s   IPv4          8080    10.244.0.64,10.244.0.66,10.244.0.65   73s
```

One EndpointSlice holds the three Pod IPs, on the container port 8080 that the
Service's named `targetPort` resolves to. The `-o wide` view prints at most
three addresses and then `+ N more...`, so the scale steps below read the
slice with a `jsonpath` that prints every address and its `ready` flag.

Scale catalog up and watch the address book follow the Ready Pods:

```sh
kubectl scale deploy/catalog -n bookstore --replicas=4
kubectl rollout status deploy/catalog -n bookstore
kubectl get endpointslices -n bookstore -l kubernetes.io/service-name=catalog \
  -o jsonpath='{range .items[*].endpoints[*]}{.addresses[0]}{" ready="}{.conditions.ready}{"\n"}{end}'
```

<!-- gate: output -->
```text
10.244.0.64 ready=true
10.244.0.66 ready=true
10.244.0.65 ready=true
10.244.0.75 ready=true
```

Four Ready Pods, four addresses. Scale back down. The slice is read twice,
right away and after 35 seconds:

```sh
kubectl scale deploy/catalog -n bookstore --replicas=3
kubectl rollout status deploy/catalog -n bookstore
kubectl get endpointslices -n bookstore -l kubernetes.io/service-name=catalog \
  -o jsonpath='{range .items[*].endpoints[*]}{.addresses[0]}{" ready="}{.conditions.ready}{"\n"}{end}'
sleep 35
kubectl get endpointslices -n bookstore -l kubernetes.io/service-name=catalog \
  -o jsonpath='{range .items[*].endpoints[*]}{.addresses[0]}{" ready="}{.conditions.ready}{"\n"}{end}'
```

<!-- gate: output -->
```text
10.244.0.64 ready=true
10.244.0.66 ready=true
10.244.0.65 ready=true
10.244.0.75 ready=false
```

<!-- gate: output -->
```text
10.244.0.64 ready=true
10.244.0.66 ready=true
10.244.0.65 ready=true
```

Right after the scale-down the fourth address is still in the slice, marked
`ready=false`. That Pod is terminating: the catalog Deployment gives it a 5 s
`preStop` sleep and a 30 s grace period. An endpoint that is not Ready gets no
new connections from kube-proxy, and the slice drops it once the Pod is gone
([EndpointSlice conditions](https://kubernetes.io/docs/concepts/services-networking/endpoint-slices/#conditions)).
So the address book follows readiness, and a removed Pod stops receiving
traffic before it disappears.

### 3. The Service is a stable front door (prove the decoupling)

`catalog` is distroless, with no shell, so `kubectl exec` into it is not an
option. Call it from a client Pod instead. The client carries the baseline,
and its image is pinned by digest with the tag in a comment, as
[the baseline](../01-core-workloads/01-pods.md#baseline-image-digest) asks.
Its process is a `sleep`, and `kubectl exec` runs `curl` inside it. Save this
block as `client.yaml`. The ServiceAccount is the client's own, so the Pod
does not run as `default`. It mounts no token, because it makes no API calls.

```yaml
apiVersion: v1
kind: ServiceAccount
metadata:
  name: client
  namespace: bookstore
  labels:
    app.kubernetes.io/part-of: bookstore
automountServiceAccountToken: false
---
apiVersion: v1
kind: Pod
metadata:
  name: client
  namespace: bookstore
  labels:
    app: client                       # no Service selects this label
    app.kubernetes.io/part-of: bookstore
spec:
  serviceAccountName: client
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 100                    # curl_user, the UID the image declares
    runAsGroup: 101
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: curl
      image: curlimages/curl@sha256:8addc281f0ea517409209f76832b6ddc2cabc3264feb1ebbec2a2521ffad24e4  # curlimages/curl:8.9.1
      command: ["sleep", "3600"]      # idle; kubectl exec runs curl in it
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
          memory: 64Mi
      volumeMounts:
        - name: tmp
          mountPath: /tmp
  volumes:
    - name: tmp
      emptyDir: {}
```

```sh
kubectl apply -f client.yaml
kubectl wait --for=condition=Ready pod/client -n bookstore --timeout=120s
kubectl get svc catalog -n bookstore -o jsonpath='{.spec.clusterIP}{"\n"}'
kubectl get pods -n bookstore -l app=catalog -o custom-columns=NAME:.metadata.name,IP:.status.podIP
kubectl exec -n bookstore client -- sh -c 'for i in 1 2 3 4 5 6; do curl -s http://catalog.bookstore/books | head -c 60; echo; done'
kubectl exec -n bookstore client -- curl -s http://catalog.bookstore/healthz
```

<!-- gate: output -->
```text
serviceaccount/client created
pod/client created
```

<!-- gate: output -->
```text
pod/client condition met
```

<!-- gate: output -->
```text
10.96.82.50
```

<!-- gate: output -->
```text
NAME                       IP
catalog-7c8b656664-crv7n   10.244.0.64
catalog-7c8b656664-l85wm   10.244.0.65
catalog-7c8b656664-rg88p   10.244.0.66
```

<!-- gate: output -->
```text
[]
[]
[]
[]
[]
[]
```

<!-- gate: output -->
```text
{"status":"ok"}
```

Each call answers from one of the Ready catalog Pods. kube-proxy picks the
Pod for each new connection, so the caller never names a Pod. The list is
empty because the migration creates the tables and adds no books. The six
identical lines do not show which Pod answered. The point is that the caller
used one name and one Service IP, `10.96.82.50`, while three Pods sat behind it.

Now roll catalog. Its Pod IPs change, and the Service IP does not. The loop
runs for a minute while the rollout replaces every catalog Pod, and it counts
the HTTP status of each call:

```sh
kubectl exec -n bookstore client -- sh -c 'for i in $(seq 1 60); do curl -s -o /dev/null -w "%{http_code}\n" http://catalog.bookstore/healthz; sleep 1; done | sort | uniq -c' &
kubectl rollout restart deploy/catalog -n bookstore
kubectl rollout status deploy/catalog -n bookstore --timeout=240s
wait
kubectl get svc catalog -n bookstore -o jsonpath='{.spec.clusterIP}{"\n"}'
kubectl get pods -n bookstore -l app=catalog -o custom-columns=NAME:.metadata.name,IP:.status.podIP
kubectl get endpointslices -n bookstore -l kubernetes.io/service-name=catalog -o wide
kubectl exec -n bookstore client -- curl -s http://catalog.bookstore/healthz
```

<!-- gate: output -->
```text
     60 200
```

All 60 calls answered `200` while every catalog Pod was replaced. The
Deployment's `maxUnavailable: 0` keeps the old Pods until the new ones are
Ready, and the `preStop` sleep gives the endpoint controller time to drop a
terminating Pod before it stops answering. The same roll through an ingress,
with failed-request counts for each fix, is in section 7 of
[Part 06 ch.05](../06-production-readiness/05-reliability-and-disruptions.md).

<!-- gate: output -->
```text
10.96.82.50
```

<!-- gate: output -->
```text
NAME                       IP
catalog-7cb8c65f6b-2kqj4   10.244.0.85
catalog-7cb8c65f6b-bv4ss   10.244.0.83
catalog-7cb8c65f6b-r6xhb   10.244.0.82
```

<!-- gate: output -->
```text
NAME            ADDRESSTYPE   PORTS   ENDPOINTS                             AGE
catalog-7864s   IPv4          8080    10.244.0.82,10.244.0.83,10.244.0.85   3m35s
```

<!-- gate: output -->
```text
{"status":"ok"}
```

Compare the two Pod lists. All three names and all three IPs changed, from
`10.244.0.64` to `.66` before the restart and `.82` to `.85` after. The Service
IP stayed `10.96.82.50`, the EndpointSlice kept its name and now lists the new
Pods, and the client's call by name never failed. The client is the proof that
a Service name is the stable thing to depend on, and a Pod IP is not.

The lab names differ from the commands above in one place: the namespace was
`p02-finish-svc`, and the commands called the Service by its full name there,
`catalog.p02-finish-svc.svc.cluster.local`. The commands above use
`catalog.bookstore`, because the full name without a dot at its end fails on
some hosts. [02.03](03-dns-and-discovery.md#1-every-service-already-has-a-record)
shows why.

### 4. Headless is different: recall postgres

The postgres StatefulSet's Service
([`20-postgres-statefulset.yaml`](../examples/bookstore/raw-manifests/20-postgres-statefulset.yaml))
is `clusterIP: None` (**headless**): no VIP, DNS returns the Pod IP(s) directly,
giving the per-ordinal names `postgres-0.postgres.bookstore.svc.cluster.local`
([Part 01 ch.05](../01-core-workloads/05-statefulsets.md)). catalog/storefront
want **one VIP that load-balances** (ClusterIP); postgres wants **stable
per-Pod identity** (headless). Same API object, opposite goals.

```sh
kubectl get svc postgres -n bookstore
kubectl get svc -n bookstore
```

<!-- gate: output -->
```text
NAME       TYPE        CLUSTER-IP   EXTERNAL-IP   PORT(S)    AGE
postgres   ClusterIP   None         <none>        5432/TCP   8m34s
```

`TYPE` still reads `ClusterIP`, but `CLUSTER-IP` is `None`. That pair is what
a headless Service looks like.

> **Lineage note.** `40-services.yaml` is the canonical Services layer for the
> Bookstore from here on. [ch.03](03-dns-and-discovery.md) shows how these
> names *resolve*; [ch.04](04-ingress.md) (`50-ingress.yaml`) /
> [ch.05](05-gateway-api.md) (`51-gateway.yaml`) put an **external** entrypoint
> in front of the `storefront`/`catalog`/`orders` Services;
> [ch.06](06-network-policies.md) (`60-networkpolicy.yaml`) restricts which Pod
> may reach which Service. The `postgres` headless Service stays in
> [`20-postgres-statefulset.yaml`](../examples/bookstore/raw-manifests/20-postgres-statefulset.yaml),
> from [Part 01 ch.05](../01-core-workloads/05-statefulsets.md), and is not
> duplicated here.

### 5. What the proxy runs, and what the field says

Check two things on the cluster you use. The kube-proxy config names its
mode, and the API describes `externalIPs`:

```sh
kubectl -n kube-system get configmap kube-proxy -o jsonpath='{.data.config\.conf}' | grep -n 'mode:'
kubectl explain service.spec.externalIPs
```

<!-- gate: output -->
```text
52:mode: iptables
```

This lab cluster sets `iptables` explicitly. Set the mode yourself on your own
clusters, as the [kube-proxy modes](#kube-proxy-modes-iptables-vs-nftables-vs-ebpf)
section below explains, so an upgrade cannot change it. The API's description
of the field follows. It says the IPs are "not managed by Kubernetes", which
is why the [threats table](#threats-and-controls) treats the field as a choice
you make by hand. It does not mention the deprecation. The
[upstream post of 2026-05-14](https://kubernetes.io/blog/2026/05/14/kubernetes-v1-36-deprecation-and-removal-of-service-externalips/)
records that.

<!-- gate: output -->
```text
KIND:       Service
VERSION:    v1

FIELD: externalIPs <[]string>

DESCRIPTION:
    externalIPs is a list of IP addresses for which nodes in the cluster will
    also accept traffic for this service.  These IPs are not managed by
    Kubernetes.  The user is responsible for ensuring that traffic arrives at a
    node with this IP.  A common example is external load-balancers that are not
    part of the Kubernetes system.
```

**Check your work.** From the repository root, `make lab-check CH=02.02` tells
you which points of steps 1 to 5 are done and which are not yet.

### 6. Address plan, dual-stack and traffic distribution

**Run it with its script.** The blocks in steps 6a to 6l show what
[labs/02-02-dualstack.sh](../examples/security-lab/labs/02-02-dualstack.sh)
runs, so do not paste them as they stand.

Sections 1 to 5 ran on the Bookstore cluster. This section does not. It
needs a dual-stack cluster with a small Service range and two zones, which
the other sections do not have, so its script builds a cluster of its own and
touches no other one. Nothing from sections 1 to 5 is needed first.

#### Lab header

- **Tier A, a lab-host recording.** The script builds the kind cluster
  `p02-02-ds`: one control plane and two workers. The workers carry the zone
  labels `zone-a` and `zone-b`, set by hand because kind has no zones. The
  cluster is dual-stack (`ipFamily: dual`) and runs Kubernetes v1.37.0. The
  recording ran on the lab host, a 4-core, 7 GiB Linux laptop with Ubuntu
  26.04.1 LTS and Docker 29.8.2, through the local lab harness. It did not
  run on a GitHub Actions runner. The first try to create the cluster failed
  on kubeadm's deadline, while the host was busy with other labs, and the
  script's retry loop made it at the second. The recording's harness header
  says that no cluster was created for it, because the script builds its own
  cluster and the harness started none. The cluster described here is the real
  one.
- **Script and transcript.**
  [`labs/02-02-dualstack.sh`](../examples/security-lab/labs/02-02-dualstack.sh)
  runs every step below, from the repository root as
  `bash full-guide/examples/security-lab/labs/02-02-dualstack.sh`. Its
  recorded output is
  [`evidence/02-02.txt`](../examples/security-lab/evidence/02-02.txt), from
  the line "Step 6a to 6l" on. The step letters in the headings are the ones
  in the script and in the transcript. The script needs `docker`, `curl`,
  `jq` and `python3`. It refuses to run if a cluster named `p02-02-ds`
  exists or if the Docker engine is remote, and it deletes its cluster at the
  end. Run it only on a machine where you may create a kind cluster.
- **Versions.** kind v0.33.0; node image `kindest/node:v1.37.0`, pinned by
  digest; kubectl v1.37.2; agnhost 2.68.0, pinned by digest
  (`sha256:bca09077...`). The script downloads kind and kubectl at a pinned
  release and checks each against its published SHA-256 (step 6a).
- **Manifests.** The server Deployments, the two client Pods and the Services
  are in the script (`web_yaml`, `client_yaml` and `svc_yaml`), not printed
  here. Every Pod carries the baseline of the Bookstore manifests in section
  1: a non-root user, `RuntimeDefault` seccomp, no privilege escalation, a
  read-only root filesystem, all capabilities dropped, no ServiceAccount
  token, and requests and limits. The namespace `p02-02-ds` enforces the
  `restricted` Pod Security level. The lab adds no NetworkPolicy, because
  [02.06](06-network-policies.md) comes after this chapter.
- **Host and footprint.** kind puts IPv6 inside the node containers, so the
  Docker host needs IPv6 on: `sysctl net.ipv6.conf.all.disable_ipv6` must
  read 0. etcd runs without fsync (`unsafe-no-fsync`), which suits a
  disposable cluster and nothing else. The three node containers used about
  0.95 GiB on the lab host (step 6l). The kind setup itself is in
  [00.07](../00-foundations/07-local-cluster-setup.md) and is not repeated.

#### Step 6a and 6b: the tools and the cluster

The script checks each tool against a pinned release and its published
SHA-256 before it runs the tool:

```bash
kind version; kubectl version --client | head -1
```

<!-- gate: output -->
```text
kind v0.33.0 go1.26.7 linux/amd64
Client Version: v1.37.2
```

The two address families and both ranges come from the `networking` stanza
of the kind config. The Service range is a `/28` on purpose: it has 16
addresses, 14 of them usable (step 6c), so step 6f can fill it. The kubeadm
default is a `/12`. This is the part of `kind.yaml` that matters here, not
the whole file:

```yaml
networking:
  ipFamily: dual
  podSubnet: "10.244.0.0/16,fd00:10:244::/56"
  serviceSubnet: "10.96.0.0/28,fd00:10:96::/112"
nodes:
  - role: worker
    labels: {topology.kubernetes.io/zone: zone-a}
  - role: worker
    labels: {topology.kubernetes.io/zone: zone-b}
```

The cluster is created in a retry loop, up to three tries, and the cluster is
deleted between tries. The first try failed here, on kubeadm's deadline (the
host was busy), and the second succeeded:

```bash
for try in 1 2 3; do
  kind create cluster --config kind.yaml --kubeconfig "$KUBECONFIG" --wait 240s >kind.log 2>&1 && break
  echo "attempt $try failed: $(grep -m1 -E '^(ERROR|error)' kind.log | cut -c1-200)"
  kind delete cluster --name p02-02-ds >/dev/null 2>&1
done
grep -E 'Creating cluster|Set kubectl context' kind.log
```

<!-- gate: output -->
```text
attempt 1 failed: ERROR: failed to create cluster: failed to init node with kubeadm: command "docker exec --privileged p02-02-ds-control-plane kubeadm init --config=/kind/kubeadm.conf --skip-token-print --v=6" failed w
Creating cluster "p02-02-ds" ...
Set kubectl context to "kind-p02-02-ds"
```

The cluster was ready after 280 seconds, both tries included. The workers
carry the zone labels that the EndpointSlice hints use in step 6i. The control
plane has no zone label:

```bash
kubectl get nodes -L topology.kubernetes.io/zone
```

<!-- gate: output -->
```text
NAME                      STATUS   ROLES           AGE   VERSION   ZONE
p02-02-ds-control-plane   Ready    control-plane   56s   v1.37.0
p02-02-ds-worker          Ready    <none>          41s   v1.37.0   zone-a
p02-02-ds-worker2         Ready    <none>          41s   v1.37.0   zone-b
```

#### Step 6c: the address plan

The script reads the address plan back from the cluster before it creates any
Service. Each node has one IPv4 `/24` and one IPv6 `/64`, cut from the
cluster Pod ranges `10.244.0.0/16` and `fd00:10:244::/56`. Each node has room
for 110 Pods, so a `/24` has addresses to spare. The node IPs are
Docker bridge addresses on the lab host:

```bash
kubectl get nodes -o custom-columns='NODE:.metadata.name,POD RANGES:.spec.podCIDRs[*],NODE IPS:.status.addresses[?(@.type=="InternalIP")].address,MAX PODS:.status.capacity.pods'
```

<!-- gate: output -->
```text
NODE                      POD RANGES                         NODE IPS                           MAX PODS
p02-02-ds-control-plane   10.244.0.0/24,fd00:10:244::/64     172.18.0.8,fc00:f853:ccd:e793::8   110
p02-02-ds-worker          10.244.1.0/24,fd00:10:244:1::/64   172.18.0.3,fc00:f853:ccd:e793::3   110
p02-02-ds-worker2         10.244.3.0/24,fd00:10:244:3::/64   172.18.0.7,fc00:f853:ccd:e793::7   110
```

A node gets its ranges when it joins, so which worker gets which `/24`
depends on the order the nodes join. Here the first worker has
`10.244.3.0/24` and the second `10.244.1.0/24`. A rerun can give another
order.

The controller manager carries the cluster range and the Service range as
flags, and the API server carries the Service range too:

```bash
kubectl -n kube-system get pod -l component=kube-controller-manager -o json | jq -r '.items[0].spec.containers[0].command[]' | grep -E 'cidr|service-cluster'
kubectl -n kube-system get pod -l component=kube-apiserver -o json | jq -r '.items[0].spec.containers[0].command[]' | grep -E 'service-cluster'
```

<!-- gate: output -->
```text
--allocate-node-cidrs=true
--cluster-cidr=10.244.0.0/16,fd00:10:244::/56
--service-cluster-ip-range=10.96.0.0/28,fd00:10:96::/112
--service-cluster-ip-range=10.96.0.0/28,fd00:10:96::/112
```

The arithmetic is the check. A plan has to pass five tests:

- The number of node ranges is 2 to the power of (node mask minus cluster
  mask). A `/16` Pod range cut into `/24` node ranges gives 256 of them, so at
  these masks the cluster cannot grow past 256 nodes. An IPv6 `/56` cut into
  `/64` ranges also gives 256. For IPv6 only, kube-controller-manager refuses
  a node mask more than 16 bits longer than the cluster mask, so an IPv6
  cluster range must be `/48` or longer when nodes get a `/64`. IPv4 has no
  such cap. Source: `NewCIDRSet` in
  [`cidr_set.go`][cidr-set] at v1.37.0.
- The Service range needs a mask of `/12` or longer for IPv4, and `/108` or
  longer for IPv6. The API server refuses a bigger one.
- The Pod ranges and the Service ranges must not overlap each other.
- Neither may overlap the node network (the host or VPC subnets), nor any
  range reachable over a VPN or peering. The `--service-cluster-ip-range`
  help says the range must not overlap any range assigned to nodes or Pods.
- None of them may overlap the ranges of a cluster you will join to this one.

A real cluster sets these numbers with flags, and kind sets them for you from
its `networking` stanza. The node masks are flags of kube-controller-manager:
`--node-cidr-mask-size-ipv4` (default 24) and `--node-cidr-mask-size-ipv6`
(default 64). The default of 110 Pods per node fits a `/24`, which has 256
addresses. A smaller node range caps the Pods before the kubelet limit does,
so size it with headroom. Dual-stack needs the two-family form of each range
flag: `--cluster-cidr=v4,v6` on kube-controller-manager and kube-proxy,
`--service-cluster-ip-range=v4,v6` on kube-apiserver and
kube-controller-manager, and `--node-ip=v4,v6` on the kubelet, which bare
metal nodes must set. The CNI plugin has to support both families too.
Sources: the [dual-stack page][dual-stack] and the
[kube-controller-manager reference][kcm-flags].

A short Python check prints the counts. It also compares three plans, each a
Pod range, a Service range and a node network: two clusters that both keep the
kind defaults, and one that moves all three ranges up by one:

```bash
python3 -I - <<'PY'
import ipaddress as ip
for label, pods, node_mask in (("IPv4", "10.244.0.0/16", 24), ("IPv6", "fd00:10:244::/56", 64)):
    p = ip.ip_network(pods)
    print(f"{label} pods {pods}: {2**(node_mask-p.prefixlen)} node ranges of /{node_mask}, {2**(p.max_prefixlen-node_mask)} addresses each")
for svc in ("10.96.0.0/28", "fd00:10:96::/112"):
    print(f"services {svc}: {ip.ip_network(svc).num_addresses} addresses")
# Each plan is (Pod range, Service range, node network). The node network is
# the Docker network of kind here, a VPC or host subnet elsewhere.
plan = {"a": ("10.244.0.0/16", "10.96.0.0/16", "172.18.0.0/16"), "b": ("10.244.0.0/16", "10.96.0.0/16", "172.18.0.0/16"), "c": ("10.245.0.0/16", "10.97.0.0/16", "172.19.0.0/16")}
own = [ip.ip_network(r) for r in plan["a"]]
print("cluster a, its own three ranges:", "overlap" if any(p.overlaps(q) for i, p in enumerate(own) for q in own[i+1:]) else "no overlap")
# Two clusters that both keep the defaults cannot be joined; a plan with room can.
for x, y in (("a", "b"), ("a", "c")):
    clash = [ip.ip_network(p).overlaps(ip.ip_network(q)) for p in plan[x] for q in plan[y]]
    print(f"clusters {x} and {y}: {'overlap' if any(clash) else 'no overlap'}")
PY
```

<!-- gate: output -->
```text
IPv4 pods 10.244.0.0/16: 256 node ranges of /24, 256 addresses each
IPv6 pods fd00:10:244::/56: 256 node ranges of /64, 18446744073709551616 addresses each
services 10.96.0.0/28: 16 addresses
services fd00:10:96::/112: 65536 addresses
cluster a, its own three ranges: no overlap
```

<!-- gate: output -->
```text
clusters a and b: overlap
clusters a and c: no overlap
```

Clusters `a` and `b` both keep the kind defaults, so they overlap, and a mesh
cannot join them. Cluster `c` has room.

The 16 and the 65536 are the sizes of the Service ranges. The allocator does
not hand out all of them. It skips the network address (`.0`), and for IPv4
it also skips the broadcast address (`.15` here). The `/28` therefore has 14
usable addresses, and the `/112` has 65535. Step 6f fills the `/28` at 14.

The Service range is one object, `kubernetes`, and it holds both families. An
`IPAddress` object exists for each address in use. Two exist at the start:
`10.96.0.1` belongs to the `kubernetes` Service in `default`, and
`10.96.0.10` to the `kube-dns` Service in `kube-system`:

```bash
kubectl get servicecidr
kubectl get ipaddress
```

<!-- gate: output -->
```text
NAME         CIDRS                           AGE
kubernetes   10.96.0.0/28,fd00:10:96::/112   57s
NAME         PARENTREF
10.96.0.1    services/default/kubernetes
10.96.0.10   services/kube-system/kube-dns
```

The per-node ranges are drawn in [02.01](01-networking-model.md), with a Pod
at `10.244.2.9/24`. Cloud networks add their own limits on addresses per
node and on subnet size, and
[10.04](../10-cloud-and-managed-kubernetes/04-cloud-networking-and-load-balancing.md)
covers them. Two clusters joined by a mesh need ranges that do not overlap,
as [11.06](../11-advanced-production-patterns/06-multi-cluster-and-fleet.md)
explains.

#### Step 6d: Services with one or both families

The script creates a restricted namespace and two Deployments, `web-a` with
two Pods on the zone-a worker and `web-b` with one Pod on the zone-b worker.
It creates two client Pods, `client-a` on the zone-a worker and `client-b` on
the zone-b worker. The Pods get an address of each family:

```bash
kubectl -n p02-02-ds get pods -o custom-columns='POD:.metadata.name,NODE:.spec.nodeName,POD IPS:.status.podIPs[*].ip'
```

<!-- gate: output -->
```text
POD                      NODE                POD IPS
client-a                 p02-02-ds-worker    10.244.1.4,fd00:10:244:1::4
client-b                 p02-02-ds-worker2   10.244.3.3,fd00:10:244:3::3
web-a-64fb95d665-ksns2   p02-02-ds-worker    10.244.1.2,fd00:10:244:1::2
web-a-64fb95d665-v5d8p   p02-02-ds-worker    10.244.1.3,fd00:10:244:1::3
web-b-8dd7cfdcc-l8krp    p02-02-ds-worker2   10.244.3.2,fd00:10:244:3::2
```

Three Services select the same Pods and differ in their family settings:

```bash
kubectl -n p02-02-ds get svc -o custom-columns='SERVICE:.metadata.name,POLICY:.spec.ipFamilyPolicy,FAMILIES:.spec.ipFamilies[*],CLUSTER IPS:.spec.clusterIPs[*]'
```

<!-- gate: output -->
```text
SERVICE       POLICY            FAMILIES    CLUSTER IPS
web           PreferDualStack   IPv4,IPv6   10.96.0.12,fd00:10:96::668f
web-default   SingleStack       IPv4        10.96.0.13
web-v6first   PreferDualStack   IPv6,IPv4   fd00:10:96::b56,10.96.0.14
```

`web` sets `ipFamilyPolicy: PreferDualStack` and gets one address per family.
`web-default` sets nothing, so it keeps `SingleStack` on IPv4, the family of
the first Service range. `web-v6first` also sets `ipFamilies: [IPv6, IPv4]`,
so its IPv6 address comes first in `clusterIPs`. A dual-stack Service has one
EndpointSlice per address type:

```bash
kubectl -n p02-02-ds get endpointslice -l kubernetes.io/service-name=web -o custom-columns='SLICE TYPE:.addressType,ENDPOINTS:.endpoints[*].addresses[*]'
```

<!-- gate: output -->
```text
SLICE TYPE   ENDPOINTS
IPv6         fd00:10:244:3::2,fd00:10:244:1::2,fd00:10:244:1::3
IPv4         10.244.3.2,10.244.1.2,10.244.1.3
```

A lookup from a client Pod returns one A record and one AAAA record for the
Service name. How CoreDNS builds them is in
[02.03, operating CoreDNS](03-dns-and-discovery.md#operating-coredns-run).

```bash
kubectl -n p02-02-ds exec client-a -- dig +short A web.p02-02-ds.svc.cluster.local
kubectl -n p02-02-ds exec client-a -- dig +short AAAA web.p02-02-ds.svc.cluster.local
```

<!-- gate: output -->
```text
10.96.0.12
fd00:10:96::668f
```

A request to the IPv6 address reaches a web Pod. The script reads that
address, the second ClusterIP of `web`, into the variable `V6` first.
`/clientip` answers with the caller's address, which is the IPv6 address of
`client-a` in the Pod table above:

```bash
kubectl -n p02-02-ds exec client-a -- curl -s -m 5 -g -6 "http://[$V6]:80/clientip"; echo
```

<!-- gate: output -->
```text
[fd00:10:244:1::4]:51392
```

#### Step 6e (deliberate): the primary family cannot change

The primary family of an existing Service is fixed. The script tries to make
IPv6 the only family of `web-default`, which has an IPv4 address. The API
server refuses it:

```bash
kubectl -n p02-02-ds patch svc web-default --type merge -p '{"spec":{"ipFamilies":["IPv6"]}}'
```

<!-- gate: output -->
```text
The Service "web-default" is invalid: spec.clusterIPs[0]: Invalid value: "10.96.0.13": expected an IPv6 value as indicated by `ipFamilies[0]`
```

A second family can be added. The script sets `PreferDualStack` on
`web-default`, and the Service gets an IPv6 address behind its IPv4 one:

```bash
kubectl -n p02-02-ds patch svc web-default --type merge -p '{"spec":{"ipFamilyPolicy":"PreferDualStack"}}'
kubectl -n p02-02-ds get svc web-default -o custom-columns='SERVICE:.metadata.name,POLICY:.spec.ipFamilyPolicy,FAMILIES:.spec.ipFamilies[*],CLUSTER IPS:.spec.clusterIPs[*]'
```

<!-- gate: output -->
```text
service/web-default patched
SERVICE       POLICY            FAMILIES    CLUSTER IPS
web-default   PreferDualStack   IPv4,IPv6   10.96.0.13,fd00:10:96::5b9d
```

#### Step 6f (deliberate): the Service range runs full

The loop creates ClusterIP Services until one fails:

```bash
n=0
for i in $(seq 1 30); do
  out=$(kubectl -n p02-02-ds create service clusterip fill-$i --tcp=80 -o jsonpath='{.spec.clusterIP}' 2>&1)
  case "$out" in [0-9]*) n=$((n+1)) ;; *) echo "$n Services created, then: $out"; break ;; esac
done
```

<!-- gate: output -->
```text
9 Services created, then: error: failed to create ClusterIP service: Internal error occurred: failed to allocate a serviceIP for Service "fill-10": range is full
```

The IPv4 range `10.96.0.0/28` holds 16 addresses, but an IPv4 range never
hands out its network address (`.0`) or its broadcast address (`.15`), so a
`/28` has 14 usable addresses. Two were in use at the start, the `kubernetes`
and `kube-dns` Services (the two IPAddress objects of step 6c), and the three
`web` Services took three more. Nine more fit, so 14 were in use when the
tenth create failed with `range is full`. The script deletes the `fill`
Services afterwards.

#### Step 6g: a ServiceCIDR extends the range

The fix needs no restart of the API server and no change to its flags. A
`ServiceCIDR` adds a range, and the script creates one for `10.97.0.0/24`. A
ServiceCIDR is not a workload, so it has no security baseline to carry. Use
`networking.k8s.io/v1`: `v1beta1` is not served in 1.37, see
[19.07](../19-running-kubernetes-yourself/07-upgrades-certificates-and-version-skew.md).

```bash
cat servicecidr.yaml
kubectl apply -f servicecidr.yaml
kubectl wait --for=condition=Ready servicecidr/p02-02-extra --timeout=60s
kubectl get servicecidr
```

<!-- gate: output -->
```yaml
apiVersion: networking.k8s.io/v1
kind: ServiceCIDR
metadata: {name: p02-02-extra}
spec:
  cidrs: ["10.97.0.0/24"]
```

<!-- gate: output -->
```text
servicecidr.networking.k8s.io/p02-02-extra created
servicecidr.networking.k8s.io/p02-02-extra condition met
NAME           CIDRS                           AGE
kubernetes     10.96.0.0/28,fd00:10:96::/112   3m58s
p02-02-extra   10.97.0.0/24                    1s
```

The new Service `web-ext` takes its address from the new range, and its
IPAddress object names `web-ext` as the parent. The script reads the address
into the variable `EXT`. `client-b` runs on the other worker, and its request
is answered by a web Pod. kube-proxy takes a few seconds to
program a new Service, and a request sent at once can time out. So the script
polls until one request is answered before it records this step:

```bash
kubectl -n p02-02-ds get svc web-ext -o custom-columns='SERVICE:.metadata.name,CLUSTER IP:.spec.clusterIP'
kubectl get ipaddress "$EXT" -o custom-columns='IPADDRESS:.metadata.name,PARENT:.spec.parentRef.name'
kubectl -n p02-02-ds exec client-b -- curl -s -m 5 "http://$EXT/hostname"; echo
```

<!-- gate: output -->
```text
SERVICE   CLUSTER IP
web-ext   10.97.0.46
IPADDRESS    PARENT
10.97.0.46   web-ext
web-b-8dd7cfdcc-l8krp
```

#### Step 6h (deliberate): a ServiceCIDR that a Service uses is kept

The script deletes the ServiceCIDR while `web-ext` still has an address from
it. The object stays, with a finalizer and a `Ready=False` condition, and the
Service keeps answering:

```bash
kubectl delete servicecidr p02-02-extra --wait=false
kubectl get servicecidr p02-02-extra -o json | jq -r '.metadata.finalizers[], (.status.conditions[] | "\(.type)=\(.status) \(.reason): \(.message)")'
kubectl -n p02-02-ds exec client-b -- curl -s -m 5 "http://$EXT/hostname"; echo
```

<!-- gate: output -->
```text
servicecidr.networking.k8s.io "p02-02-extra" deleted
networking.k8s.io/service-cidr-finalizer
Ready=False Terminating: There are still IPAddresses referencing the ServiceCIDR, please remove them or create a new ServiceCIDR
web-a-64fb95d665-ksns2
```

Deleting the Service lets the ServiceCIDR go:

```bash
kubectl -n p02-02-ds delete svc web-ext
kubectl wait --for=delete servicecidr/p02-02-extra --timeout=60s
kubectl get servicecidr
```

<!-- gate: output -->
```text
service "web-ext" deleted from p02-02-ds namespace
servicecidr.networking.k8s.io/p02-02-extra condition met
NAME         CIDRS                           AGE
kubernetes   10.96.0.0/28,fd00:10:96::/112   4m14s
```

Changing the default range itself, the `kubernetes` object, is a different
job. It is cited under [Cited, not run](#cited-not-run-step-6).

#### Step 6i: trafficDistribution, the hints and where requests land

Step 6i compares where requests land. Three servers sit behind `web`: two on
the zone-a worker and one on the zone-b worker. `client-a` runs on the zone-a
worker and `client-b` on the zone-b worker. Two helpers in the script do the
counting. `tally CLIENT SERVICE` sends 60 requests to `/hostname` from the
client Pod, and counts which Pod answered and on which node. `hints SERVICE`
prints each IPv4 endpoint of the Service with its node, its zone and its
`hints` field, which is the part of the EndpointSlice that kube-proxy reads:

```bash
kubectl -n p02-02-ds get endpointslice -l kubernetes.io/service-name=web -o json |
  jq -r '.items[] | select(.addressType=="IPv4") | .endpoints[] | "\(.nodeName|sub("^p02-02-ds-";"")) zone=\(.zone) hints=\(.hints // "none" | tojson)"' | sort
```

With no value set, the requests spread over all three Pods, whichever zone
the client is in:

```bash
kubectl -n p02-02-ds get svc web -o jsonpath='trafficDistribution={.spec.trafficDistribution}{"\n"}'
tally client-a web
tally client-b web
```

<!-- gate: output -->
```text
trafficDistribution=
60 requests from client-a to web:
     23 web-a-64fb95d665-ksns2 on worker
     19 web-a-64fb95d665-v5d8p on worker
     18 web-b-8dd7cfdcc-l8krp on worker2
60 requests from client-b to web:
     18 web-a-64fb95d665-ksns2 on worker
     19 web-a-64fb95d665-v5d8p on worker
     23 web-b-8dd7cfdcc-l8krp on worker2
```

The script then patches `web` with `{"spec":{"trafficDistribution":
"PreferSameZone"}}`, waits until the slices carry the hints, and gives
kube-proxy 6 seconds to program them. Each endpoint gets a `forZones` hint:

```bash
kubectl -n p02-02-ds get svc web -o jsonpath='trafficDistribution={.spec.trafficDistribution}{"\n"}'
hints web
tally client-a web
tally client-b web
```

<!-- gate: output -->
```text
trafficDistribution=PreferSameZone
worker2 zone=zone-b hints={"forZones":[{"name":"zone-b"}]}
worker zone=zone-a hints={"forZones":[{"name":"zone-a"}]}
worker zone=zone-a hints={"forZones":[{"name":"zone-a"}]}
60 requests from client-a to web:
     35 web-a-64fb95d665-ksns2 on worker
     25 web-a-64fb95d665-v5d8p on worker
60 requests from client-b to web:
     60 web-b-8dd7cfdcc-l8krp on worker2
```

`client-a` splits its 60 requests 35 and 25 over its two local Pods.
`client-b` sends all 60 to the one Pod in its zone. That Pod serves 60,
while the zone-a Pods serve 35 and 25. This is the hot spot. The hint keeps
traffic in its zone and does not count the Pods there. Upstream names two
mitigations: topology spread constraints
([Part 04 ch.02](../04-scheduling/02-affinity-taints-topology.md)), so that
every zone has enough Pods, or one Deployment per zone.

`PreferSameNode` adds `forNodes` to the hints. Each zone here has one worker,
so this lab cannot separate the node from the zone, and the result has the
same shape as before: `client-a` splits 38 and 22 over its two local Pods,
and `client-b` sends all 60 to the Pod on its own node. The hints are the
new part. How the proxy steps from the node to the zone when the node has no
endpoint is upstream's description, cited and not run
([Cited, not run](#cited-not-run-step-6)):

```bash
kubectl -n p02-02-ds get svc web -o jsonpath='trafficDistribution={.spec.trafficDistribution}{"\n"}'
hints web
tally client-a web
tally client-b web
```

<!-- gate: output -->
```text
trafficDistribution=PreferSameNode
worker2 zone=zone-b hints={"forNodes":[{"name":"p02-02-ds-worker2"}],"forZones":[{"name":"zone-b"}]}
worker zone=zone-a hints={"forNodes":[{"name":"p02-02-ds-worker"}],"forZones":[{"name":"zone-a"}]}
worker zone=zone-a hints={"forNodes":[{"name":"p02-02-ds-worker"}],"forZones":[{"name":"zone-a"}]}
60 requests from client-a to web:
     38 web-a-64fb95d665-ksns2 on worker
     22 web-a-64fb95d665-v5d8p on worker
60 requests from client-b to web:
     60 web-b-8dd7cfdcc-l8krp on worker2
```

#### Step 6j: the fallback, and the deprecated alias

The script sets `PreferSameZone` again and scales `web-b` to zero, so no Pod
is left in zone-b. The zone-b client has no local Pod to prefer, and the
proxy falls back to the whole cluster. The Pods left are the two zone-a Pods:

```bash
kubectl -n p02-02-ds get pods -l app=web -o custom-columns='POD:.metadata.name,NODE:.spec.nodeName'
hints web
tally client-b web
```

<!-- gate: output -->
```text
POD                      NODE
web-a-64fb95d665-ksns2   p02-02-ds-worker
web-a-64fb95d665-v5d8p   p02-02-ds-worker
```

<!-- gate: output -->
```text
worker zone=zone-a hints={"forZones":[{"name":"zone-a"}]}
worker zone=zone-a hints={"forZones":[{"name":"zone-a"}]}
60 requests from client-b to web:
     25 web-a-64fb95d665-ksns2 on worker
     35 web-a-64fb95d665-v5d8p on worker
```

`client-b` sends its 60 requests to the two zone-a Pods, 25 and 35. The hints
name only zone-a, and the request is still served, because a zone with no
endpoint falls back to every endpoint.

The script scales `web-b` back to one Pod and clears the field, so that the
hints go away. `PreferClose` is still accepted. The API keeps the value as
written and returns a warning:

```bash
kubectl -n p02-02-ds patch svc web --type merge -p '{"spec":{"trafficDistribution":"PreferClose"}}'
kubectl -n p02-02-ds get svc web -o jsonpath='trafficDistribution={.spec.trafficDistribution}{"\n"}'
```

<!-- gate: output -->
```text
Warning: spec.trafficDistribution: "PreferClose" is deprecated; use "PreferSameZone"
service/web patched
trafficDistribution=PreferClose
```

Its hints match those of `PreferSameZone`:

```bash
hints web
```

<!-- gate: output -->
```text
worker2 zone=zone-b hints={"forZones":[{"name":"zone-b"}]}
worker zone=zone-a hints={"forZones":[{"name":"zone-a"}]}
worker zone=zone-a hints={"forZones":[{"name":"zone-a"}]}
```

`PreferClose` is the older name of `PreferSameZone`. New manifests should use
`PreferSameZone`.

#### Step 6k: a rule against a preference

`internalTrafficPolicy: Local` is a rule, not a preference. The Service
`web-a-only` selects the two Pods on the zone-a worker, and it has
`internalTrafficPolicy: Local`. `client-a` is on that worker and is answered:

```bash
kubectl -n p02-02-ds get svc web-a-only -o jsonpath='internalTrafficPolicy={.spec.internalTrafficPolicy}{"\n"}'
tally client-a web-a-only
```

<!-- gate: output -->
```text
internalTrafficPolicy=Local
60 requests from client-a to web-a-only:
     27 web-a-64fb95d665-ksns2 on worker
     33 web-a-64fb95d665-v5d8p on worker
```

`client-a` gets 27 and 33 from its own node. `client-b` runs on a node with no
endpoint of this Service, and under `Local` its request gets no answer. That
timeout is the deliberate failure of
[02.07 step 7c](07-service-data-path.md#step-7c-deliberate-a-pod-on-a-node-with-no-endpoint),
which records it, so this lab does not repeat it.

The script then sets `internalTrafficPolicy: Cluster` and
`trafficDistribution: PreferSameNode` on the same Service. `client-b` has no
endpoint on its node or in its zone, because both Pods are in zone-a. The
recording shows only the last step of the fallback, to the whole cluster, so
`client-b` is answered by both Pods:

```bash
kubectl -n p02-02-ds get svc web-a-only -o jsonpath='internalTrafficPolicy={.spec.internalTrafficPolicy} trafficDistribution={.spec.trafficDistribution}{"\n"}'
tally client-a web-a-only
tally client-b web-a-only
```

<!-- gate: output -->
```text
internalTrafficPolicy=Cluster trafficDistribution=PreferSameNode
60 requests from client-a to web-a-only:
     33 web-a-64fb95d665-ksns2 on worker
     27 web-a-64fb95d665-v5d8p on worker
60 requests from client-b to web-a-only:
     34 web-a-64fb95d665-ksns2 on worker
     26 web-a-64fb95d665-v5d8p on worker
```

A rule gives no answer when the node has no endpoint. A preference falls
back. The data path of `Local` is in
[02.07 step 7b](07-service-data-path.md#step-7b-internaltrafficpolicy-local).

#### Step 6l: footprint and cleanup

The three node containers used about 0.87 GiB together: the control plane
574.9 MiB, and the workers 169.5 and 151 MiB. The pressure lines read
`/proc/pressure/memory`, which is host-wide, and an average such as `avg300`
covers only the five minutes before the read. The five-minute average read
0.00 for both `some` and `full` when the lab ended:

```bash
docker stats --no-stream --format 'table {{.Name}}\t{{.MemUsage}}\t{{.CPUPerc}}' p02-02-ds-control-plane p02-02-ds-worker p02-02-ds-worker2
cat /proc/pressure/memory
```

<!-- gate: output -->
```text
NAME                      MEM USAGE / LIMIT     CPU %
p02-02-ds-control-plane   574.9MiB / 7.134GiB   12.30%
p02-02-ds-worker          169.5MiB / 7.134GiB   2.81%
p02-02-ds-worker2         151MiB / 7.134GiB     2.14%
some avg10=0.00 avg60=0.00 avg300=0.00 total=1577529597
full avg10=0.00 avg60=0.00 avg300=0.00 total=1111178921
```

The script then deletes the cluster:

```bash
kind delete cluster --name p02-02-ds
```

#### Cited, not run (step 6)

These points are in the upstream documentation. The lab does not run them,
because each one needs a live change to a cluster you would keep, a cloud
resource, or a layout the lab does not have:

- **Changing the primary ServiceCIDR, or converting a single-stack cluster to
  dual-stack, on a live cluster.** The upstream task edits the kube-apiserver
  flags, and every API server must get the same values. Source:
  [Kubernetes Default ServiceCIDR Reconfiguration][reconfigure-cidr].
  Extending a range (step 6g) is the easy case.
- **The `topology-mode: Auto` heuristic.** It sizes zone hints by the
  allocatable CPU of each zone, and it has safeguards, such as no hints when a
  Service has fewer endpoints than zones. Source: the
  [Topology Aware Routing page][topology-routing].
- **IPv6-only clusters.** kind can build one with `ipFamily: ipv6`. This lab
  runs `dual`. Source: the [kind configuration page][kind-ip-family] for kind,
  and the [dual-stack page][dual-stack] for the Service behaviour.
- **Dual-stack LoadBalancer Services.** A bare kind cluster has no cloud load
  balancer.
- **The step from the node to the zone under `PreferSameNode`.** Each zone
  here has one worker, so the lab cannot tell the node from the zone. Upstream
  says the proxy falls back from the node to the zone and then to the whole
  cluster. Step 6k shows only the last step. Source: the
  [Virtual IPs page][virtual-ips-td].
- **A kube-proxy replacement that has to read the hints.** The hints help only
  if the data plane reads them. The lab ran kube-proxy, the kind default, and
  it tested no other data plane. If your CNI replaces kube-proxy, check that
  it supports `trafficDistribution`.
- **Cloud IP limits and the cost per cross-zone byte.** The ENI limits and the
  cross-zone defaults per provider are in
  [10.04](../10-cloud-and-managed-kubernetes/04-cloud-networking-and-load-balancing.md).
  The dollars are in
  [14.08](../14-eks-in-production-a-to-z/08-vpc-endpoints-and-egress.md).

## How it works under the hood

### Endpoints vs. EndpointSlices (why slices)

When you create a Service with a `selector`, the **EndpointSlice controller**
([Part 00 ch.04](../00-foundations/04-control-plane-deep-dive.md)) watches Pods
matching it and maintains the backing address list. Historically this was a
single **Endpoints** object per Service: one object listing *every* endpoint.
At scale that object is huge and **every Pod change rewrites and re-pushes the
whole thing to every node's kube-proxy**: an O(N) churn storm.

**EndpointSlices** are the mechanism every current client should read. The
v1 `Endpoints` API has been deprecated since v1.33. The EndpointSlice
controller shards the list into slices of at most 100 endpoints by default.
A Pod change rewrites only its *slice*, dramatically less churn and watch
traffic. Slices also carry richer per-endpoint info (topology zone,
per-endpoint conditions `ready`/`serving`/`terminating`) that enables
**topology-aware routing**. The endpoint `hints` hold `forZones` and
`forNodes`, at most 8 entries each, and
[step 6i](#step-6i-trafficdistribution-the-hints-and-where-requests-land)
shows them at work. The truth about where a Service sends traffic is
`kubectl get endpointslices -n <NS> -l kubernetes.io/service-name=<SVC>`.

### kube-proxy modes: iptables vs. nftables vs. eBPF

kube-proxy ([Part 00 ch.05](../00-foundations/05-node-components.md)) watches
Services + EndpointSlices and programs the node so the ClusterIP works. It is
**not in the data path** for ClusterIP; it writes kernel rules; the kernel
forwards:

- **iptables (default).** Per Service, a chain that **DNATs** the ClusterIP:port
  to a randomly chosen endpoint, with a probability rule per endpoint for
  rough even spread. **conntrack** then pins that flow to the chosen backend
  (so every packet of one connection goes to the same Pod). Simple, ubiquitous;
  rule evaluation is ~linear, so very large Services (tens of thousands of
  endpoints) get slower to *program* and match.
- **nftables.** The same DNAT-plus-conntrack model, written through nftables,
  the kernel's successor to the iptables API. It needs Linux kernel 5.13 or
  later. It processes endpoint changes faster than iptables and matches
  packets more efficiently at very large scale. `iptables` is still the
  default, and upstream plans to change it to `nftables`, so set `mode`
  explicitly in kube-proxy's config. An upgrade then cannot change the proxy
  under you.
- **IPVS (deprecated since v1.35).** Uses the kernel's L4 load balancer (hash
  tables) and was once *the* answer to iptables scaling, but it never covered
  every Service edge case. Upstream's plan ([KEP-5495][keps-5495], and the
  [Virtual IPs page][virtual-ips]): kube-proxy warns in ipvs mode from v1.35,
  ipvs is disabled by default from v1.40 (the `KubeProxyIPVS` feature gate
  turns it back on) and is removed in v1.43. The
  [Kubernetes blog post of 2026-11-16][ipvs-blog] recommends nftables for
  clusters on v1.36 or later with kernel 5.13 or later (nftables has been GA
  since v1.33). The same post says removal in v1.40. The docs page and the
  KEP, which agree with each other, put removal at v1.43 and the default-off
  change at v1.40, and this guide follows them.
  [02.07](07-service-data-path.md#the-ipvs-timeline-reconciled) reconciles the
  two dates.
- **eBPF (CNI replacement).** Cilium (or Calico eBPF) **replaces kube-proxy
  entirely**: an eBPF program does the Service load-balancing/DNAT in the
  kernel fast path: best performance and integrates with policy/observability.

The data path in all cases: client → dst=ClusterIP:port → kernel matches the
kube-proxy-programmed rule → **DNAT** to `endpointIP:targetPort` → conntrack
records the choice → reply is un-DNATed transparently. No extra hop.
[02.07](07-service-data-path.md) reads these rules, the conntrack entries and
a packet capture on a node.

### port vs. targetPort vs. nodePort

- **`port`**: the port the **Service** listens on (what clients use:
  `catalog.bookstore:80`).
- **`targetPort`**: the **Pod/container** port traffic is DNAT'd *to*. Best
  practice (used throughout the Bookstore): a **named** port (`targetPort: http`)
  so the container can change its number without editing the Service.
- **`nodePort`**: only for `type: NodePort`/`LoadBalancer`: a port in
  `30000–32767` opened on **every node** that forwards into the Service.

### Service types: what each adds

- **ClusterIP** (default): virtual IP reachable **only inside** the cluster.
  All five Bookstore app Services. External access is the job of
  [ch.04](04-ingress.md)/[ch.05](05-gateway-api.md), *not* by switching type.
- **NodePort**: ClusterIP **plus** `<NodeIP>:<nodePort>` on every node.
  External, but raw (you manage node IPs/ports). The substrate Ingress sits on.
- **LoadBalancer**: NodePort **plus** the cloud provisions a **real external
  LB** (via the cloud-controller-manager,
  [Part 00 ch.03](../00-foundations/03-architecture-overview.md)) targeting the
  NodePort. On bare `kind` there is no cloud LB so it stays `<pending>` (use
  `port-forward`/NodePort, or MetalLB): a key local-vs-cloud difference.
- **ExternalName** (**no selector, no proxy, no VIP**): DNS returns a **CNAME**
  to an external host. Used to give an out-of-cluster dependency (e.g. a
  managed RDS) a stable in-cluster name.
- **`spec.externalIPs`**: not a type. Any type can carry a list of IPs that
  the cluster may not own. Traffic that arrives for one of those IPs on the
  Service port is routed to the Service's endpoints. Upstream
  [deprecated the field in v1.36](https://kubernetes.io/blog/2026/05/14/kubernetes-v1-36-deprecation-and-removal-of-service-externalips/)
  and tells users to migrate away from it, toward an external load balancer
  controller or a Gateway API implementation. The reason is
  CVE-2020-8554: whoever can create a Service with the field can intercept
  traffic to the IP it names.

### Headless, sessionAffinity, externalTrafficPolicy

- **Headless (`clusterIP: None`)**: no VIP allocated; DNS for the Service
  returns the **Pod IPs** directly (and, with a StatefulSet, per-Pod names).
  For client-side LB / discovery / StatefulSets
  ([Part 01 ch.05](../01-core-workloads/05-statefulsets.md)).
- **`sessionAffinity: ClientIP`**: sticky by source IP (a `timeoutSeconds`
  bounds it) instead of per-connection spread. Coarse stickiness (clients
  behind one NAT pin together); real session affinity is usually L7
  ([ch.04](04-ingress.md)).
- **`externalTrafficPolicy`** (NodePort/LoadBalancer): `Cluster` (default):
  external traffic may be **SNAT'd and hop** node→node to any endpoint
  (even spread, but **client source IP lost**). `Local`: only deliver to
  endpoints **on the receiving node** (no extra hop, **preserves client IP**,
  enables real LB health-checking), but skews load if Pods aren't evenly
  spread. `internalTrafficPolicy` is the in-cluster analogue. With `Local`, a
  node that has no endpoint gets no answer and the call times out
  ([02.07 step 7c](07-service-data-path.md#step-7c-deliberate-a-pod-on-a-node-with-no-endpoint)).

### Address families, ServiceCIDR and where traffic goes

`ipFamilyPolicy` sets how many families a Service gets. `SingleStack` takes
the first family of the cluster's Service range. `PreferDualStack` takes both
when the cluster has both, and one otherwise. `RequireDualStack` fails when
the cluster is not dual-stack. `ipFamilies` lists the families in order, and
the first one is the primary family. The primary family of an existing
Service cannot change, and a second family can be added or removed. The
legacy `spec.clusterIP` field holds the first address. A Service that sets no
policy gets `SingleStack`.
[Step 6d](#step-6d-services-with-one-or-both-families) and
[step 6e](#step-6e-deliberate-the-primary-family-cannot-change) show each case.

The Service ranges are objects, `ServiceCIDR`. The first API server to start
creates one named `kubernetes` from `--service-cluster-ip-range`, and every
API server must get the same value. Each ServiceCIDR holds at most two
CIDRs, one per family, and `spec.cidrs` cannot be changed, so a bigger range
is a new object. Adding a ServiceCIDR extends the range with no restart
([step 6g](#step-6g-a-servicecidr-extends-the-range)). Each ClusterIP has an
`IPAddress` object that names its parent Service. A ServiceCIDR carries a
finalizer, and it stays until no IPAddress in it is in use or another
ServiceCIDR contains them
([step 6h](#step-6h-deliberate-a-servicecidr-that-a-service-uses-is-kept)).

`trafficDistribution` is a hint in the EndpointSlices, not a rule. kube-proxy
reads the hints when it programs the node. The hints work only if the data
plane reads them. The lab used kube-proxy, so check your CNI's support if it
replaces kube-proxy. Two settings override it. A
`Local` traffic policy on the same Service wins for that traffic type. The
`service.kubernetes.io/topology-mode: Auto` annotation wins over
`trafficDistribution` when both are set.

| Item | GA | Note |
| --- | --- | --- |
| Dual-stack Services | 1.23 | on by default since 1.21 |
| `internalTrafficPolicy` | 1.26 | |
| ServiceCIDR and IPAddress | 1.33 | gate `MultiCIDRServiceAllocator` |
| `trafficDistribution` field, `PreferClose` | 1.33 | |
| `PreferSameZone` | 1.35 | gate `PreferSameTrafficDistribution` |
| `PreferSameNode` | 1.35 | gate `PreferSameTrafficDistribution` |
| `PreferClose` | deprecated | alias of `PreferSameZone` |

### What a Service is *not*

A Service is **not a service mesh**: no retries, mTLS, circuit-breaking,
per-request weighting, or L7 routing. It is L3/L4 stable-VIP load-balancing.
L7 concerns are Ingress/Gateway ([ch.04](04-ingress.md)/[ch.05](05-gateway-api.md))
or a mesh (explicitly out of scope for this guide, introduced conceptually
only here and in [Part 07 ch.05](../07-delivery/05-progressive-delivery.md)).

## Production notes

> **In production:** prefer **named `targetPort`s** (the Bookstore convention)
> so containers can change ports without editing every Service. Keep `port`
> stable: clients depend on it.

> **In production:** trustworthy **readiness probes are load-balancing
> correctness**, not just rollout safety
> ([Part 01 ch.02](../01-core-workloads/02-health-and-lifecycle.md)). An
> endpoint is in the Service set **iff Ready**. A lying readiness probe sends
> traffic to a Pod that can't serve; a missing one routes to Pods during
> startup. The probe *is* the in/out switch.

> **In production:** choose the kube-proxy mode for scale, and set it
> explicitly. **iptables** is fine for most clusters; at **thousands of
> Services/endpoints** move to **nftables** (kernel 5.13 or later) or an **eBPF**
> dataplane (Cilium): iptables rule programming/matching becomes a
> measurable latency and control-plane cost. Don't choose **IPVS** for a new
> cluster: it has been deprecated since v1.35
> ([Part 00 ch.05](../00-foundations/05-node-components.md)).

> **In production:** `externalTrafficPolicy: Local` when you **need the real
> client IP** (audit, geo, rate-limit, WAF) or want the cloud LB to health-check
> only nodes with endpoints, but pair it with **even Pod spread**
> ([Part 04 ch.02](../04-scheduling/02-affinity-taints-topology.md)) or some
> nodes get all the traffic. `Cluster` spreads evenly but **SNATs away the
> client IP**.

> **In production (EKS/GKE/AKS):** `type: LoadBalancer` provisions (and
> **bills for**) one cloud LB **per Service**: don't expose many that way.
> Put one LB in front of an **Ingress/Gateway** controller and route many
> Services through it at L7 ([ch.04](04-ingress.md)/[ch.05](05-gateway-api.md)).
> Annotations select NLB vs ALB / internal vs internet-facing / health checks:
> provider-specific. Bare `kind` has **no** cloud LB (stays `<pending>`).

> **In production:** for in-cluster traffic, **topology-aware routing**
> (`spec.trafficDistribution` with `PreferSameZone` or `PreferSameNode`, both
> GA in 1.35, or the older `service.kubernetes.io/topology-mode: Auto`
> annotation) keeps traffic in-zone or on-node as a preference, to cut
> cross-AZ latency and **cross-AZ data-transfer cost**.
> `internalTrafficPolicy: Local` keeps it on the node as a rule, so a node
> with no endpoint gets no answer
> ([step 6k](#step-6k-a-rule-against-a-preference)). Treat
> `trafficDistribution` as a preference, not a rule. It can overload a zone
> with few Pods:
> [step 6i](#step-6i-trafficdistribution-the-hints-and-where-requests-land)
> sent 60 requests to one Pod while two others served about 30 each. Pair it
> with topology spread constraints or one Deployment per zone. `PreferClose`
> is a deprecated alias of `PreferSameZone`, and the `Auto` annotation wins
> when both are set.

> **In production:** plan the Pod and Service ranges once, before a cluster
> joins anything. The primary range is the hard part to change, since it is a
> manual renumbering. Size the ranges with the arithmetic of
> [step 6c](#step-6c-the-address-plan), and keep an unused block in the plan to
> add as a ServiceCIDR when the range fills
> ([step 6g](#step-6g-a-servicecidr-extends-the-range)). The new range must
> come from the plan and must not overlap the Pod or node ranges. A
> ServiceCIDR created ahead of need is used by the allocator at once and cannot
> be deleted while an address in it is in use
> ([step 6h](#step-6h-deliberate-a-servicecidr-that-a-service-uses-is-kept)),
> so it is not a reserve. Restrict which ranges a ServiceCIDR may use with a
> `ValidatingAdmissionPolicy`, as the upstream extension guide shows, and who
> may create one with RBAC. Leave the `kubernetes` object out of that policy.
> The admission side is in
> [05.07](../05-security/07-admission-control-and-policy-as-code.md).

## Quick Reference

```sh
kubectl get svc -n <NS>                                  # types + ClusterIPs
kubectl get endpointslices -n <NS> \
  -l kubernetes.io/service-name=<SVC> -o wide            # the real backends
kubectl describe svc <SVC> -n <NS>                       # selector, ports, endpoints
kubectl get svc <SVC> -n <NS> \
  -o jsonpath='{.spec.clusterIP}{"\n"}'                  # the stable VIP
# expose for a quick local test WITHOUT changing Service type (ch.04 alt):
kubectl port-forward -n <NS> svc/<SVC> 8080:80
# call a Service from the baseline client Pod of step 3 (never exec into a
# distroless app Pod):
kubectl exec -n <NS> client -- \
  curl -s http://<SVC>.<NS>.svc.cluster.local:<PORT>/<PATH>
kubectl -n kube-system get ds kube-proxy                 # kube-proxy (mode in its cm)
```

Minimal ClusterIP Service, for the catalog tier (change the name, namespace
and `app` label for another tier):

```yaml
apiVersion: v1
kind: Service
metadata: { name: catalog, namespace: bookstore, labels: { app: catalog } }
spec:
  type: ClusterIP                  # default; omittable
  selector: { app: catalog }       # subset of the target Pods' labels
  ports:
    - name: http
      port: 80                     # stable Service port (clients use this)
      targetPort: http             # container's named port (e.g. 8080)
```

For a headless Service, set `spec.clusterIP: None`. DNS then returns the Pod
IPs, which is what StatefulSets use.

Address and traffic checks, from step 6:

```sh
kubectl get servicecidr
kubectl get ipaddress -o name
kubectl -n <NS> get svc -o custom-columns='SERVICE:.metadata.name,POLICY:.spec.ipFamilyPolicy,FAMILIES:.spec.ipFamilies[*],CLUSTER IPS:.spec.clusterIPs[*]'
kubectl -n <NS> get endpointslice -l kubernetes.io/service-name=<SVC> \
  -o custom-columns='SLICE TYPE:.addressType,ENDPOINTS:.endpoints[*].addresses[*]'
```

A minimal ServiceCIDR, as in step 6g. It is not a workload, so it has no
security baseline:

```yaml
apiVersion: networking.k8s.io/v1
kind: ServiceCIDR
metadata: {name: p02-02-extra}
spec:
  cidrs: ["10.97.0.0/24"]
```

Checklist:

- [ ] `selector` is a subset of the target workload's **pod-template** labels
- [ ] `targetPort` uses the container's **named** port (number can change)
- [ ] Readiness probe trustworthy (it gates endpoint membership)
- [ ] Type chosen deliberately (ClusterIP default; LB only via Ingress at edge)
- [ ] No `spec.externalIPs`
- [ ] Headless **iff** you need per-Pod DNS / client-side LB (StatefulSets)
- [ ] `externalTrafficPolicy: Local` only with even Pod spread; know the IP/SNAT trade-off
- [ ] kube-proxy mode (iptables/nftables/eBPF) fits the cluster's Service scale
- [ ] kube-proxy mode set explicitly, and not the deprecated IPVS
- [ ] Address plan checked for overlap with every peer cluster (step 6c)
- [ ] `ipFamilyPolicy` set on purpose, not left to the default (step 6d)
- [ ] `trafficDistribution` paired with topology spread constraints (step 6i)

## Test your understanding

> Try each before opening the answer drawer. The act of trying is the exercise; the answer is the check.

1. **A teammate believes kube-proxy is "the load balancer" in the data path for ClusterIP traffic. Why is this wrong, and what's actually doing the forwarding?**
    <details><summary>Show answer</summary>

    kube-proxy is a *controller* that programs iptables/nftables/eBPF rules on each node based on Services and EndpointSlices; the **kernel** does the per-packet DNAT and forwarding. For a ClusterIP, no userspace proxy sits in the data path: a packet to `ClusterIP:port` hits the kernel rule, gets DNAT'd to a chosen endpoint IP:port, and conntrack pins the flow. This is why ClusterIP has near-zero per-hop overhead (see §Mental model and §kube-proxy modes).

    </details>

2. **You scale `catalog` from 3 to 10 replicas. Within ~1 second, traffic spreads across all 10. Walk through which controllers and components made this happen.**
    <details><summary>Show answer</summary>

    (1) Deployment controller creates 7 new Pods. (2) kubelet starts them; readiness probe passes (they're Ready). (3) EndpointSlice controller, watching Pods matching the Service's selector, adds the 7 new Pod IPs to the EndpointSlice(s). (4) Every node's kube-proxy is watching EndpointSlices, sees the updated set, and rewrites the iptables/nftables/eBPF rules. (5) The kernel's DNAT now includes the new endpoints, so load balances across all 10. The Service VIP never changed; the address book did (see §Mental model and §How it works under the hood, EndpointSlices).

    </details>

3. **A Service of type `LoadBalancer` stays `<pending>` on a kind cluster. On EKS, the same manifest provisions an LB but you find your team has 30 of them and a surprise cloud bill. Explain both observations.**
    <details><summary>Show answer</summary>

    `kind` has no cloud-controller-manager, so nothing watches Service type=LoadBalancer to allocate an LB, so it stays `<pending>` forever, unless you run cloud-provider-kind ([10.04 step 4a](../10-cloud-and-managed-kubernetes/04-cloud-networking-and-load-balancing.md#4a-a-load-balancer-on-kind-what-cloud-provider-kind-adds-run)). On EKS, the cloud-controller-manager provisions a real cloud LB (NLB/ALB) per Service of type LoadBalancer. Each one is a separate billed resource, so 30 Services means 30 LBs. The pattern is one cloud LB for the cluster, fronting an Ingress/Gateway controller that L7-routes to many Services (see §Service types and §Production notes, EKS/GKE/AKS).

    </details>

4. **You set `externalTrafficPolicy: Local` on a NodePort Service to preserve client IPs, but your monitoring shows uneven traffic: some nodes get 5x more requests than others. What's happening and what's the fix?**
    <details><summary>Show answer</summary>

    `Local` only delivers traffic to endpoints *on the receiving node*, with no SNAT/hop. If Pods are unevenly spread across nodes (e.g., one node has 3 catalog Pods, another has 1), the cloud LB still distributes evenly across nodes, but the node with more Pods absorbs proportionally more traffic. Fix: pair `Local` with `topologySpreadConstraints` to spread Pods evenly across nodes (see §Headless, sessionAffinity, externalTrafficPolicy and §Production notes).

    </details>

5. **Hands-on extension: apply `40-services.yaml`, then `kubectl rollout restart deploy/catalog -n bookstore`. From an ephemeral debug Pod, `curl http://catalog.bookstore.svc.cluster.local/healthz` repeatedly during the rollout. What do you observe, and what does it prove?**
    <details><summary>What you should see</summary>

    Every call succeeds, even though every catalog Pod IP changes during the rollout. The Service VIP and DNS name are stable; the EndpointSlice controller continuously removes terminating Pods (failing readiness) and adds new Ready ones. kube-proxy keeps node rules in sync. This proves the decoupling: clients never need to know Pod IPs, and rollouts cause zero observable interruption *iff* readiness probes are honest about when a Pod can serve (see §3. The Service is a stable front door).

    </details>

6. **A teammate adds `externalIPs: [203.0.113.10]` to the `catalog` Service so
   the office network can reach it. What does the field do, what is the
   threat, and what should they use instead?**
    <details><summary>Show answer</summary>

    `spec.externalIPs` makes the cluster route traffic for that IP and port to
    the Service's endpoints, whether or not the cluster owns the address. Anyone
    who can create a Service with the field can intercept traffic to the IP it
    names (CVE-2020-8554, unfixed upstream). Upstream
    [deprecated the field in v1.36](https://kubernetes.io/blog/2026/05/14/kubernetes-v1-36-deprecation-and-removal-of-service-externalips/)
    and recommends an external load balancer controller or a Gateway API
    implementation. In this guide that is [ch.05](05-gateway-api.md), and the
    admission rule that refuses the field is
    [05.07](../05-security/07-admission-control-and-policy-as-code.md).

    </details>

7. **A Service create fails with `range is full`. How can the team fix it
   live, and what stops them removing the new range later?**
    <details><summary>Show answer</summary>

    A `ServiceCIDR` adds a range to the cluster's Service ranges, with no
    restart of the API server and no change to its flags. Step 6g adds one for
    `10.97.0.0/24`, and the next Service, `web-ext`, takes its address from it
    (`10.97.0.233`). Services that already exist keep their addresses. The
    new range carries a finalizer. While a Service still has an address from
    it, deleting it leaves the object in `Terminating` with `Ready=False`
    (step 6h), so the Service goes first.

    </details>

8. **Under `PreferSameZone`, one zone has one Pod and its neighbour has two.
   Why does the single Pod take twice the load of each of the others, and
   what are two fixes?**
    <details><summary>Show answer</summary>

    The hint keeps each client in its own zone, and the Pods in a zone share
    that zone's traffic however many there are. In step 6i, `client-b` sent
    all 60 requests to the one zone-b Pod, while `client-a` split its 60 over
    the two zone-a Pods, 27 and 33. Two fixes: topology spread constraints, so
    that every zone has enough Pods, or one Deployment per zone, sized for that
    zone's traffic. Step 6k shows that `PreferSameNode` answers a client
    whose node has no endpoint, which `Local` does not (02.07 step 7c).

    </details>

## Further reading

- **Lukša, _Kubernetes in Action_ 2e, ch.11: "Exposing Pods with Services"**
  (Service types, endpoints, kube-proxy, headless, sessionAffinity).
- **Rosso et al., _Production Kubernetes_, ch.6: "Service Routing"**:
  kube-proxy dataplanes and routing at production scale; **Ibryam & Huß,
  _Kubernetes Patterns_ 2e, ch.13: _Service Discovery_**: the pattern.
- Official: <https://kubernetes.io/docs/concepts/services-networking/service/>
  ("Service") and
  <https://kubernetes.io/docs/concepts/services-networking/endpoint-slices/>
  ("EndpointSlices").
- CVE-2020-8554: <https://nvd.nist.gov/vuln/detail/CVE-2020-8554> and the
  upstream issue <https://github.com/kubernetes/kubernetes/issues/97076>.
- The Kubernetes project blog post of 2026-05-26 on unfixed CVEs, for the
  status of CVE-2020-8554 and CVE-2021-25740 and the RBAC mitigation:
  <https://kubernetes.io/blog/2026/05/26/reconciling-unfixed-kubernetes-cves/>.
- The Kubernetes project blog post of 2026-05-14 on the deprecation of
  `spec.externalIPs` in v1.36:
  <https://kubernetes.io/blog/2026/05/14/kubernetes-v1-36-deprecation-and-removal-of-service-externalips/>.
- **Dual-stack** (Service families, the configuration flags):
  <https://kubernetes.io/docs/concepts/services-networking/dual-stack/>.
- **Extend Service IP ranges** (ServiceCIDR, IPAddress, the finalizer):
  <https://kubernetes.io/docs/tasks/network/extend-service-ip-ranges/>.
- **Reconfigure the default Service IP ranges** (changes to the primary
  range):
  <https://kubernetes.io/docs/tasks/network/reconfigure-default-service-ip-ranges/>.
- **Virtual IPs, traffic distribution:**
  <https://kubernetes.io/docs/reference/networking/virtual-ips/#traffic-distribution>.
- **Topology Aware Routing:**
  <https://kubernetes.io/docs/concepts/services-networking/topology-aware-routing/>.
- **KEP-1880, Multiple Service CIDRs:**
  <https://github.com/kubernetes/enhancements/blob/master/keps/sig-network/1880-multiple-service-cidrs/kep.yaml>.
- **KEP-3015, prefer-same-node traffic:**
  <https://github.com/kubernetes/enhancements/blob/master/keps/sig-network/3015-prefer-same-node/kep.yaml>.
- **kind configuration** (IP family, subnets):
  <https://kind.sigs.k8s.io/docs/user/configuration/>.
- **kube-apiserver flags** (`--service-cluster-ip-range`):
  <https://kubernetes.io/docs/reference/command-line-tools-reference/kube-apiserver/>.
- **kube-controller-manager flags** (`--cluster-cidr`,
  `--node-cidr-mask-size-ipv4` and `-ipv6`):
  <https://kubernetes.io/docs/reference/command-line-tools-reference/kube-controller-manager/>.

[keps-5495]: https://github.com/kubernetes/enhancements/blob/master/keps/sig-network/5495-deprecate-ipvs-mode-in-kube-proxy/README.md
[virtual-ips]: https://kubernetes.io/docs/reference/networking/virtual-ips/
[virtual-ips-td]: https://kubernetes.io/docs/reference/networking/virtual-ips/#traffic-distribution
[kcm-flags]: https://kubernetes.io/docs/reference/command-line-tools-reference/kube-controller-manager/
[ipvs-blog]: https://kubernetes.io/blog/2026/11/16/ipvs-removal/
[reconfigure-cidr]: https://kubernetes.io/docs/tasks/network/reconfigure-default-service-ip-ranges/
[topology-routing]: https://kubernetes.io/docs/concepts/services-networking/topology-aware-routing/
[dual-stack]: https://kubernetes.io/docs/concepts/services-networking/dual-stack/
[kind-ip-family]: https://kind.sigs.k8s.io/docs/user/configuration/#ip-family
[cidr-set]: https://github.com/kubernetes/kubernetes/blob/v1.37.0/pkg/controller/nodeipam/ipam/cidrset/cidr_set.go
