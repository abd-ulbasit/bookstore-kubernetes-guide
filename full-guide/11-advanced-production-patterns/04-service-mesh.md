# 04: Service mesh

> The infrastructure layer that gives **every** service-to-service call
> mTLS-by-default cryptographic identity (SPIFFE/SPIRE, the workload-identity
> gap [Part 05 ch.01](../05-security/01-authn-authz-rbac.md) left open), L7
> traffic management (canary/mirror/retry/timeout/outlier-detection/circuit-
> breaking), and golden-signal observability **without changing application
> code**: the three data-plane models (**sidecar** vs **Istio ambient**
> ztunnel+waypoint vs **Linkerd** micro-proxy), the control plane, how mesh
> **east-west** routing differs from and complements **Gateway API**
> north-south ([Part 02 ch.05](../02-networking/05-gateway-api.md), GAMMA), the
> cost/complexity/**when-NOT**, and the **sidecar-injection-vs-PSA-restricted
> footgun**: applied by meshing the Bookstore with **Istio ambient**, turning
> on strict mTLS for `bookstore`, and running a mesh-layer `catalog` canary
> (contrasted with the Part 07 ch.05 Argo Rollouts replica-ratio canary).

**Estimated time:** ~60 min read · ~120 min hands-on

**Lab tier:** A (kind), on Kubernetes 1.37. Run it only against a cluster you
own. The first recording does not install Istio; the setup note in the
hands-on says which steps are cited instead of captured. A second, later
recording ([`labs/11-04-svid.sh`](../examples/security-lab/labs/11-04-svid.sh),
steps 9a to 9h of the transcript) ran on a kind cluster of its own, on a GitHub
Actions runner (the lab host was full). It installs Istio ambient 1.32.1 with
`istioctl`, reads one real SVID and shows the mTLS between two workloads
(section 2b). This is a heavy lab: the script asks for about 2 GiB of free
memory. STRICT mTLS, the waypoint, authorization and the canary stay
cited, not captured.

**Prerequisites:** [Part 02 ch.06](../02-networking/06-network-policies.md): L3/L4 segmentation the mesh complements at L7 · [Part 05 ch.01](../05-security/01-authn-authz-rbac.md): workload-identity gap mTLS fills · [Part 02 ch.05](../02-networking/05-gateway-api.md): Gateway API the mesh interoperates with

**You'll know after this:**

- compare sidecar / Istio ambient / Linkerd data-plane models
- turn on strict mTLS for a namespace and verify the cryptographic identity
- run a mesh-layer canary and contrast it with an Argo Rollouts replica-ratio
  canary
- avoid the sidecar-injection-vs-PSA-restricted footgun
- justify when NOT to adopt a mesh

<!-- tags: networking, security, istio, platform-engineering -->

## Why this exists

By [Part 02 ch.06](../02-networking/06-network-policies.md) the Bookstore had a
default-deny NetworkPolicy: L3/L4 segmentation, who-may-connect-to-whom by
label. By [Part 05 ch.01](../05-security/01-authn-authz-rbac.md) it had RBAC
and per-service ServiceAccounts, and that chapter shows the Kubernetes API
issuing a workload certificate to a Pod. What is still missing is a peer check:
**a NetworkPolicy proves a packet came from a Pod with label `app: catalog`;
it does not cryptographically prove the *workload identity* of the caller, and
nothing encrypts catalog→postgres on the wire.** A compromised Pod that
acquires the right label, or anyone who can sniff the pod network inside an
allowed edge, defeats L3/L4 alone. [Part 02 ch.06](../02-networking/06-network-policies.md)'s
own Production note said it: *"NetworkPolicy is L3/L4 only; identity-aware/L7
authz needs a mesh."* This chapter is that mesh.

A **service mesh** is an infrastructure layer that intercepts every
service-to-service connection and, **without any application code change**,
adds three things the app would otherwise each have to build itself, badly,
and inconsistently:

1. **Identity + encryption by default.** Every workload gets a cryptographic
   identity (a **SPIFFE** SVID: `spiffe://<TRUST-DOMAIN>/ns/bookstore/sa/<SA>`)
   and every call is **mutual TLS**, issued and rotated automatically. This is
   the **SPIFFE/SPIRE workload-identity** model [Part 05 ch.01](../05-security/01-authn-authz-rbac.md)
   pointed at: identity that is *proven*, not *asserted by a label*.
2. **L7 traffic management.** Weighted canaries, request mirroring, retries,
   timeouts, outlier detection (passive health), circuit breaking, as data,
   not as code in every service. This is the *traffic primitive* that
   [Part 07 ch.05](../07-delivery/05-progressive-delivery.md)'s progressive
   delivery actuates.
3. **Golden-signal observability for free.** Because the proxy is on the path
   of every request, it emits consistent rate/error/latency metrics and
   distributed-trace spans for traffic the app never instrumented: the
   data-plane half of [Part 06 ch.01](../06-production-readiness/01-observability-metrics.md)/[ch.03](../06-production-readiness/03-tracing.md).

The honest counterweight, and this chapter teaches it as hard as the
benefits: **a mesh is not free.** It adds a control plane, a data plane on the
hot path of every call (latency + a new failure domain), operational surface,
and, in the PSA-`restricted` `bookstore` namespace, a **specific, common
outage**: sidecar injection that produces a non-restricted-compliant Pod which
PSA then rejects. Many systems do not need a mesh; NetworkPolicy + Gateway API
+ app-level retries cover a lot. You adopt a mesh when **mTLS-everywhere,
identity-aware L7, and uniform observability across many services** are
requirements you would otherwise hand-roll. The reference is *Production
Kubernetes* ch.6 (Service Routing) and ch.10 (Identity), plus the SPIFFE
project.

## Mental model

**A mesh moves the network concerns out of your code and into a proxy you
don't write: identity, encryption, retries, routing, and telemetry become
properties of the *connection*, configured as data, applied to unmodified
workloads.**

- **Data plane vs control plane.** The **data plane** is the set of proxies
  that actually carry traffic (a per-Pod sidecar, a per-node ztunnel, or a
  micro-proxy). The **control plane** (istiod / Linkerd's controller) issues
  certificates, distributes config (routes, policies), and watches the API; 
  it is *not* on the request path. Mesh config is declarative CRDs; the
  control plane translates them into proxy config.
- **Three data-plane models, one job.**
  - **Sidecar** (classic Istio, the original model): an Envoy container
    **injected into every Pod**, all traffic redirected through it. Most
    powerful/per-workload, **most expensive** (a proxy per Pod), and the model
    that triggers the **PSA footgun** (the injected container must itself be
    restricted-compliant).
  - **Istio ambient** (sidecar-less, GA): a per-**node** **ztunnel**
    DaemonSet does L4 + mTLS for all Pods on that node; an optional
    per-namespace/service **waypoint** Envoy does L7. **No container is
    injected into app Pods**: the data path lives *outside* the workload, so
    a restricted namespace's Pods are unchanged. Lower overhead; L7 only where
    you deploy a waypoint.
  - **Linkerd**: a purpose-built **micro-proxy** (Rust `linkerd2-proxy`)
    injected as a sidecar, far smaller/faster than Envoy, deliberately fewer
    knobs. Same sidecar PSA consideration as Istio sidecar, but a tiny,
    security-focused proxy.
- **mTLS + SPIFFE identity.** The mesh runs its own CA. Each workload's
  ServiceAccount maps to a **SPIFFE ID**; the control plane issues a
  short-lived X.509 **SVID** for it and rotates it. A connection is
  mutually authenticated **by identity**, not by IP or label: the missing
  half of [Part 05 ch.01](../05-security/01-authn-authz-rbac.md). `STRICT`
  mTLS makes plaintext to a meshed workload simply refused.
- **East-west, not north-south.** [Part 02 ch.05](../02-networking/05-gateway-api.md)'s
  Gateway/HTTPRoute governs **north-south** traffic *entering* the cluster.
  The mesh governs **east-west** traffic *between* services *inside* it. They
  are complementary layers; **GAMMA** (Gateway API for Mesh) lets you express
  east-west routing with the *same* HTTPRoute kind, just attached to a Service
  instead of a Gateway. One model, two attachment points.
- **It complements, does not replace, NetworkPolicy.** NetworkPolicy is
  L3/L4 deny/allow enforced by the CNI ([Part 02 ch.06](../02-networking/06-network-policies.md)).
  mTLS is cryptographic identity + encryption. A mesh adds L7 authorization on
  top. Defense in depth keeps **all** of them: a NetworkPolicy still contains
  a popped Pod at L4 even if mesh policy is misconfigured.

The trap to keep in view: **the data plane is on the hot path of every call
and is a new failure domain, and in a PSA-`restricted` namespace a naive
sidecar install is a self-inflicted outage.** "Just add a mesh" is rarely
just. Pick the lowest-overhead model that meets the requirement (often
ambient), roll mTLS out `PERMISSIVE`→`STRICT`, and make absolutely sure
anything injected into `bookstore` is restricted-compliant.

## Threats and controls

This chapter adds two rows to the Bookstore threat model in
[`THREAT-MODEL.md`](../examples/bookstore/THREAT-MODEL.md). Most of a mesh's
job is traffic and operations, and the threat model does not track those.

| Threat | Control this chapter teaches | Goes deeper in |
|--------|------------------------------|----------------|
| S6: a Pod copies a label such as `app: storefront` and is trusted as that workload | SPIFFE identity from the ServiceAccount (read from a real certificate in [section 2b.3](#2b3-read-one-svid-with-openssl)), checked by an authorization policy that denies by default at the waypoint, and a Layer 4 policy that admits only the waypoint's identity to `catalog` Pods, so a direct Pod-IP call cannot skip the waypoint (step 3b) | [Part 05 ch.01](../05-security/01-authn-authz-rbac.md): workload X.509 identity, and who may run Pods as a ServiceAccount |
| I5: a Pod on the pod network reads the traffic of an edge that policy allows | Strict mTLS between meshed workloads, so no plaintext crosses the pod network (step 2) | [Part 02 ch.06](../02-networking/06-network-policies.md): the NetworkPolicy still applies underneath |

The identity control is only as strong as the rule on who may create Pods.
Kubernetes lets anyone who can create Pods in a namespace run them as any
ServiceAccount in that namespace
([RBAC good practices](https://kubernetes.io/docs/concepts/security/rbac-good-practices/)),
so the mesh's identity and the RBAC on Pod creation must be read together.

## Diagrams

### Diagram A: data path + control plane + mTLS (Istio ambient, the Bookstore's choice) (Mermaid)

```mermaid
flowchart TB
    subgraph cp["istio-system (control plane — NOT on the request path)"]
        istiod["istiod<br/>CA: issues+rotates SPIFFE SVIDs<br/>distributes routes/policies"]
    end

    subgraph nodeA["Node A"]
        zta["ztunnel (DaemonSet)<br/>L4 + mTLS for this node's Pods"]
        subgraph bsA["bookstore ns (PSA restricted) — Pods UNMODIFIED"]
            sf["storefront Pod<br/>(no injected container)"]
            cat["catalog Pod<br/>(no injected container)"]
        end
        wp["catalog waypoint<br/>(Envoy Deployment; restricted only with seccomp set)<br/>L7: canary / retries / timeout / authz"]
    end

    subgraph nodeB["Node B"]
        ztb["ztunnel (DaemonSet)"]
        subgraph bsB["bookstore ns"]
            pg[("postgres Pod")]
        end
    end

    istiod -->|"issue SVID + push config"| zta
    istiod --> ztb
    istiod --> wp
    sf -->|"plaintext leaves Pod"| zta
    zta -->|"L7 (weighted canary)"| wp
    wp -->|"mTLS (HBONE) SVID-authenticated"| zta
    zta -->|"plaintext into Pod"| cat
    cat -->|"intercepted by node-local ztunnel"| zta
    zta -->|"mTLS (HBONE) SVID-authenticated"| ztb
    ztb -->|"plaintext into Pod"| pg
    note["App code UNCHANGED. Identity/encryption/routing/telemetry are<br/>properties of the connection, enforced by ztunnel+waypoint OUTSIDE<br/>the Pod. NetworkPolicy (Part 02 ch.06) still enforces L4 underneath."]
    zta -.-> note
```

### Diagram B: sidecar vs ambient vs Linkerd, and mesh vs Gateway API (ASCII)

```
 DATA-PLANE MODEL — pick the lowest overhead that meets the requirement ─────

  SIDECAR (classic Istio)      AMBIENT (Istio, GA)        LINKERD
  ┌────────────────────┐       ┌────────────────────┐     ┌──────────────────┐
  │ Pod                │       │ Pod  (UNMODIFIED)  │     │ Pod              │
  │  app + envoy ◄─inj │       │  app               │     │  app + µproxy◄inj│
  └────────────────────┘       └────────────────────┘     └──────────────────┘
  proxy PER POD                per-NODE ztunnel (L4)       Rust µproxy PER POD
  most knobs, most cost        + per-svc waypoint (L7)     tiny/fast, fewer knobs
  ► PSA FOOTGUN (injected      no injected container ►      ► same sidecar PSA
    container must be            NO PSA footgun for           consideration as
    restricted-compliant)        app Pods  ◄═ Bookstore       Istio sidecar
                                 picks THIS

  NORTH-SOUTH vs EAST-WEST  (they COMPLEMENT — keep both)
  ───────────────────────────────────────────────────────────────────────────
   Gateway API (Part 02 ch.05)         Service mesh (this chapter)
   GatewayClass→Gateway→HTTPRoute      PeerAuthentication + HTTPRoute(GAMMA)/
   parentRef = a GATEWAY               VirtualService ; parentRef = a SERVICE
   traffic ENTERING the cluster        traffic BETWEEN services inside it
   TLS termination at the edge         mTLS on EVERY hop, by identity (SPIFFE)
   ── GAMMA unifies the spelling: SAME HTTPRoute kind, Gateway vs Service ──

  WHEN **NOT** to add a mesh: few services; NetworkPolicy + Gateway API +
  app-level retries already suffice; you can't run/operate the control plane;
  the latency and the extra failure domain outweigh uniform mTLS/L7/telemetry.
```

## Hands-on with the Bookstore

**Assumed working directory: the guide repo root (`full-guide/`).** This
chapter adds the **new** [`examples/bookstore/mesh/`](../examples/bookstore/mesh/)
tree and meshes the running Bookstore. It does **not** modify any canonical
manifest, Helm chart, Kustomize overlay, or other `examples/bookstore/**`
file: the namespace enrollment is a `kubectl label` *patch* on the existing
`00-namespace.yaml`, never a redefinition (same additive discipline as the
Gateway-vs-Ingress and operator precedents).

We will: (0) self-bootstrap the Bookstore; (1) install **Istio ambient** via
pinned Helm, with its namespace labelled privileged first; (2) enroll
`bookstore` and turn on **strict mTLS**; (2b) read one real SVID from ztunnel
and the mTLS between two workloads, in a separate recording at Istio 1.32.1;
(3) add a waypoint and a **mesh-layer canary** on `catalog`, contrasted with
the Part 07 ch.05 replica-ratio canary; (3b) apply **default-deny
authorization** at that waypoint; (4) confront the
**sidecar-injection-vs-PSA footgun** explicitly.

> **What was run and what was not (read first).** The captured output below,
> except section 2b, came from a kind cluster named `sf-pilot` (its node is
> `sf-pilot-control-plane`), not `bookstore`, and from the namespace
> `p11-04-mesh` where this chapter prints `bookstore`. The captured runs cover
> the chart renders, the `restricted` admission of the node agents, the
> waypoint and the init container, and the Pods that were refused. A second
> recording, steps 9a to 9h, ran later on a kind cluster of its own with Istio
> 1.32.1. It installed ambient, enrolled a restricted namespace, and read one
> SVID and the mTLS between two workloads (section 2b). **Not run:** the Istio
> install in the first recording (the second covers it at 1.32.1), the STRICT
> mTLS and authorization behaviour, and the canary split. Those steps are
> marked **cited, not captured**, and their behaviour is taken from Istio's
> documentation.

### 0. Prerequisites: the running Bookstore (self-bootstrapping)

Identical self-bootstrap to the prior chapters (the four `bookstore/*:dev`
images `kind load`ed; Istio installs into its **own** `istio-system`, never
`bookstore`):

```sh
kind delete cluster --name bookstore 2>/dev/null || true
kind create cluster --name bookstore
cd examples/bookstore/app
for s in catalog orders payments-worker storefront; do docker build -t bookstore/$s:dev ./$s; done
cd ../../..
for s in catalog orders payments-worker storefront; do kind load docker-image bookstore/$s:dev --name bookstore; done

kubectl apply -f examples/bookstore/raw-manifests/00-namespace.yaml
kubectl apply -f examples/bookstore/raw-manifests/05-serviceaccounts-rbac.yaml
kubectl apply -f examples/bookstore/raw-manifests/15-catalog-config.yaml
kubectl apply -f examples/bookstore/raw-manifests/16-db-credentials.yaml
kubectl apply -f examples/bookstore/raw-manifests/35-priorityclasses.yaml
kubectl apply -f examples/bookstore/raw-manifests/20-postgres-statefulset.yaml
kubectl rollout status statefulset/postgres -n bookstore
kubectl apply -f examples/bookstore/raw-manifests/10-catalog-deploy.yaml
kubectl apply -f examples/bookstore/raw-manifests/11-storefront-deploy.yaml
kubectl apply -f examples/bookstore/raw-manifests/14-orders-deploy.yaml
kubectl apply -f examples/bookstore/raw-manifests/40-services.yaml
kubectl apply -f examples/bookstore/raw-manifests/21-db-migrate-job.yaml
kubectl wait --for=condition=complete job/db-migrate -n bookstore --timeout=120s
kubectl rollout status deployment/catalog -n bookstore
```

### 1. Install Istio ambient (pinned Helm), and why ambient

**Why Istio ambient over sidecar Istio or Linkerd for *this* app:** the
`bookstore` namespace is `pod-security.kubernetes.io/enforce: restricted`
([Part 05 ch.02](../05-security/02-pod-security.md)). Sidecar meshes mutate
every Pod to add a proxy container, which **must** then be
restricted-compliant or PSA rejects the Pod (the footgun, step 4). **Ambient
injects nothing into app Pods**: a per-node `ztunnel` DaemonSet and an
optional per-service `waypoint` carry the data path *outside* the workload, in
`istio-system`/their own namespace, so enrolling a restricted namespace
leaves every Bookstore Pod byte-for-byte unchanged and PSA-clean. That is the
decisive reason here. (Linkerd is an excellent, smaller sidecar mesh; it has
the same restricted-namespace sidecar consideration as Istio sidecar, covered
in step 4. The decision is Diagram B.)

Install via the **pinned Helm charts**: per this guide's rule, **never**
`kubectl apply -f .../releases/latest/download/<PINNED-FILE>.yaml` (it 404s
when a new release ships; same precedent as the Kyverno/KEDA/Argo CD/cert-
manager installs):

Istio 1.30.7 is pinned because its charts were verified against the digests
in Istio's chart repository index, not because it is the newest 1.30 chart:
the repository also holds 1.30.8 (2026-11-06) and 1.30.9 (2026-12-02). Istio's
supported-releases page lists 1.30.9 as the first 1.30 patch with no known
CVEs, and it expects 1.30 to reach end of life on 16 December 2026. The same
page lists 1.31 and 1.32 as current minors that support Kubernetes 1.37, but
the repository holds only 1.31.0 prereleases and no 1.32 chart, so no stable
chart for either is published. This chapter keeps 1.30.7, whose listed
Kubernetes range is 1.32 to 1.36. Section 2b installs 1.32.1 with `istioctl`
for that reason. Before you install on a 1.37 cluster, check that page and
move the pin to a chart that supports your version.

```sh
ISTIO_CHART_VERSION=1.30.7          # pinned; see the note above
helm repo add istio https://istio-release.storage.googleapis.com/charts
helm repo update

# Label the namespace before anything runs in it. The node agents need hostPath
# volumes and added capabilities, which restricted and baseline both refuse, so
# the lowest level that works for this namespace is privileged (step 4).
kubectl create namespace istio-system
kubectl label namespace istio-system pod-security.kubernetes.io/enforce=privileged pod-security.kubernetes.io/audit=privileged pod-security.kubernetes.io/warn=privileged

# 1. base (CRDs + cluster roles), 2. istiod (control plane), 3. CNI
#    (sets up ambient redirection), 4. ztunnel (the per-node L4/mTLS proxy):
helm install istio-base istio/base -n istio-system \
  --version "$ISTIO_CHART_VERSION" --set defaultRevision=default --wait
# gateways.seccompProfile sets the seccomp profile on the waypoint Pods that
# istiod creates. The chart default is empty, and restricted refuses a Pod with
# no seccomp profile (step 4).
helm install istiod istio/istiod -n istio-system \
  --version "$ISTIO_CHART_VERSION" --set profile=ambient \
  --set gateways.seccompProfile.type=RuntimeDefault --wait
helm install istio-cni istio/cni -n istio-system \
  --version "$ISTIO_CHART_VERSION" --set profile=ambient --wait
helm install ztunnel istio/ztunnel -n istio-system \
  --version "$ISTIO_CHART_VERSION" --wait

kubectl -n istio-system get pods       # istiod + istio-cni-node + ztunnel
# Waypoints and GAMMA routes need the Gateway API CRDs (Part 02 ch.05). Install
# the version your Istio release documents. The check below does nothing if
# they are present:
kubectl get crd gateways.gateway.networking.k8s.io >/dev/null 2>&1 \
  || echo "install the Gateway API CRDs first"
```

Installing Istio created the `istio.io` CRDs (`PeerAuthentication`,
`VirtualService`, `DestinationRule`, …). **This is what makes the mesh
manifests dry-runnable.** Before it, a server dry-run of them is refused with
a CRD message. The lab captured that refusal for the strict mTLS file, before
Istio was installed:

<!-- gate: output -->
```
$ kubectl apply --dry-run=server -f mesh-copy/10-peerauthentication-strict-mtls.yaml
error: resource mapping not found for name: "bookstore-strict-mtls" namespace: "p11-04-mesh" from "mesh-copy/10-peerauthentication-strict-mtls.yaml": no matches for kind "PeerAuthentication" in version "security.istio.io/v1"
ensure CRDs are installed first
```

The `mesh-copy` path and the `p11-04-mesh` namespace are the lab's; the file
itself is `mesh/10-peerauthentication-strict-mtls.yaml` in the reader's
namespace `bookstore`.

### 2. Enroll `bookstore` and turn on strict mTLS

Enroll the namespace into the ambient data plane. This is a **label patch on
the existing canonical namespace**, *not* a re-apply of a Namespace object
([`mesh/00-ambient-enroll.yaml`](../examples/bookstore/mesh/00-ambient-enroll.yaml)
documents exactly why `kubectl apply -f` it would be wrong: it would strip
the canonical PSA/quota labels):

```sh
kubectl label namespace bookstore istio.io/dataplane-mode=ambient
# Pods are NOT restarted and NOT mutated — ambient enrollment is transparent.
kubectl get pods -n bookstore        # same Pods, same age, NO extra container
kubectl get pod -n bookstore -l app=catalog \
  -o jsonpath='{.items[0].spec.containers[*].name}'; echo
# expected, not captured in the lab: `catalog` alone. Ambient injects no
# istio-proxy container into the app Pod, so nothing is mutated for PSA to refuse.
```

Now enforce **strict mTLS** for the whole namespace with
[`mesh/10-peerauthentication-strict-mtls.yaml`](../examples/bookstore/mesh/10-peerauthentication-strict-mtls.yaml).
Go through a migration window first, because a namespace-wide `STRICT` refuses
every client that is not meshed yet. Copy the file, change `mode: STRICT` to
`mode: PERMISSIVE` in the copy, apply it, and confirm in Istio's telemetry that
every edge already uses mTLS. Then apply the strict file. Do not leave
PERMISSIVE in place after that window. This is the same staged rollout as the
Audit→Enforce lifecycle in [Part 05
ch.07](../05-security/07-admission-control-and-policy-as-code.md)
and the webhook Ignore→Fail in [ch.01](01-admission-webhooks.md).

```sh
kubectl apply -f examples/bookstore/mesh/10-peerauthentication-strict-mtls.yaml
kubectl get peerauthentication -n bookstore
```

Ambient keeps each workload's SVID in its node's ztunnel, not in the app Pod,
so the app Pod has no certificate to inspect. [Section 2b][sec-2b] reads one
of those SVIDs from a real run.

**What STRICT buys (cited, not captured).** Under `STRICT`, a meshed workload
accepts only mutual TLS, and the peer must present a SPIFFE identity. Istio
documents the modes in its
[PeerAuthentication reference](https://istio.io/latest/docs/reference/config/security/peer_authentication/).
A NetworkPolicy allows an edge by label and does not encrypt it, so anyone who
can observe the pod network reads the traffic on an allowed edge. With
`STRICT`, a Pod outside the mesh cannot send that traffic in plaintext, and
step 3b checks the caller's identity, not its label.

### 2b. Read one SVID that ztunnel holds (a separate recording, Istio 1.32.1)

**Run it with its script.** The blocks of section 2b between its `kind create
cluster` and `kind delete cluster` commands show what
[labs/11-04-svid.sh](../examples/security-lab/labs/11-04-svid.sh) runs, so do
not paste them as they stand. From the root of the repository:
`bash full-guide/examples/security-lab/labs/11-04-svid.sh`. Make that cluster
first. The script needs Linux on x86_64.

Step 2 says that ambient keeps each workload's SVID in the node's ztunnel,
not in the app Pod. This section reads one of those SVIDs from a real run.
It is a separate recording, because the first recording did not install
Istio. The second one ran later, on a kind cluster of its own that the lab
harness made on a GitHub Actions runner (its node is `bookstore-control-plane`
in 2b.4). The cluster you create below is named `lab-11-04-svid`. The steps are
9a to 9h in the transcript,
[`evidence/11-04.txt`](../examples/security-lab/evidence/11-04.txt), and the
script that ran them is
[`labs/11-04-svid.sh`](../examples/security-lab/labs/11-04-svid.sh). The
script needs a Linux x86_64 host, because it pins the linux-amd64 `istioctl`.
It refuses to run unless the kubectl context is a kind cluster, and it exits
before it creates anything if the namespace `istio-system` or `p11-04-svid`
already exists, because it deletes both at the end and must not remove an
Istio install it did not make.

To get a cluster for it, create one from a Kubernetes 1.37 node image. The
kind config
[`cluster-restricted-default.yaml`][kind-cfg]
pins that image by digest, and this recording used it. Run the command from
the `full-guide/` directory, because the config mounts a file by a relative
path:

```sh
kind create cluster --name lab-11-04-svid \
  --config examples/security-lab/kind/cluster-restricted-default.yaml
```

This recording uses Istio 1.32.1 through `istioctl`, not the 1.30.7 Helm
charts pinned in step 1. Istio's supported-releases page lists 1.32 for
Kubernetes 1.33 to 1.37. It lists 1.30 for Kubernetes 1.32 to 1.36 only, and
this lab runs Kubernetes 1.37.

The script downloads the Istio 1.32.1 `istioctl` tarball and checks it
against a SHA-256 value pinned in the script. The `.sha256` file that Istio
publishes beside the tarball has to match that pin too, and it does. The
published file only confirms the pin: a pin that lives in the script cannot
change because the download did. Istio's download page does not describe
checksum checks, so the release assets are the source here. The check gates
the install: these commands run with `set -e`, so a failed download or a
checksum that does not match stops the script with exit 1, before it unpacks
or runs `istioctl`. A trial with a wrong pin, run outside the recording,
stopped with exit 1 at the `FAILED` line. The transcript holds only the
passing run.

```sh
# REL, ISTIO_VERSION and ISTIOCTL_SHA256 are set by the lab script.
mkdir -p "$work/dl" "$work/bin"
curl -fsSL -o "$work/dl/istioctl.tar.gz" "$REL/istioctl-$ISTIO_VERSION-linux-amd64.tar.gz"
curl -fsSL -o "$work/dl/istioctl.tar.gz.sha256" "$REL/istioctl-$ISTIO_VERSION-linux-amd64.tar.gz.sha256"
echo "published: $(cut -d' ' -f1 "$work/dl/istioctl.tar.gz.sha256")"
echo "pinned:    $ISTIOCTL_SHA256"
echo "$ISTIOCTL_SHA256  $work/dl/istioctl.tar.gz" | sha256sum -c -
tar -xzf "$work/dl/istioctl.tar.gz" -C "$work/bin" istioctl
istioctl version --remote=false
```

<!-- gate: output -->
```
published: a658dc3b11cfcf765f4c7511a4be6783330825d19c16c2d518cdba6d7d9575ad
pinned:    a658dc3b11cfcf765f4c7511a4be6783330825d19c16c2d518cdba6d7d9575ad
/tmp/tmp.ghanCRL6WN/dl/istioctl.tar.gz: OK
```

<!-- gate: output -->
```
client version: 1.32.1
```

The namespace `istio-system` gets the `privileged` Pod Security label
before anything runs in it, as in step 1. It is the only privileged namespace
in this recording. `istio-cni-node` and `ztunnel` are node agents that need
`NET_ADMIN`, `SYS_ADMIN` and hostPath volumes, which `restricted` and
`baseline` both refuse (step 4 shows the refusal). The exception is
registered in `security/namespace-exceptions.yaml`, with its reason.

```sh
kubectl create namespace istio-system
# Node agents need NET_ADMIN, SYS_ADMIN and hostPath, so restricted and baseline
# both refuse them; the registry entry is security/namespace-exceptions.yaml.
kubectl label namespace istio-system \
  pod-security.kubernetes.io/enforce=privileged \
  pod-security.kubernetes.io/audit=privileged \
  pod-security.kubernetes.io/warn=privileged
kubectl get namespace istio-system -L pod-security.kubernetes.io/enforce
```

<!-- gate: output -->
```
namespace/istio-system created
namespace/istio-system labeled
NAME           STATUS   AGE   ENFORCE
istio-system   Active   0s    privileged
```

The install takes the three image references as values, so the images are
pinned by digest. This works because the chart templates for 1.32.1 use an
`image` value that contains a `/` as it is, and a digest reference does. The
[ztunnel chart template][ztunnel-tpl] shows the rule.
The install prints a banner and its progress and ends with `Installation
complete`. The banner is left out of the transcript excerpts here.

```sh
# $PILOT, $ZTUNNEL and $CNI are the digest references printed below.
istioctl install --skip-confirmation --set profile=ambient \
  --set values.pilot.image="$PILOT" \
  --set values.ztunnel.image="$ZTUNNEL" \
  --set values.cni.image="$CNI" \
  --set components.pilot.k8s.resources.requests.cpu=100m \
  --set components.pilot.k8s.resources.requests.memory=256Mi \
  --set components.pilot.k8s.resources.limits.memory=1Gi
kubectl -n istio-system rollout status daemonset/ztunnel --timeout=180s
kubectl -n istio-system rollout status daemonset/istio-cni-node --timeout=180s
kubectl -n istio-system rollout status deployment/istiod --timeout=180s
kubectl -n istio-system get pods
```

<!-- gate: output -->
```
daemon set "ztunnel" successfully rolled out
daemon set "istio-cni-node" successfully rolled out
deployment "istiod" successfully rolled out
NAME                      READY   STATUS    RESTARTS   AGE
istio-cni-node-fdsmx      1/1     Running   0          18s
istiod-75884c5797-hs5ph   1/1     Running   0          18s
ztunnel-tgbtk             1/1     Running   0          4s
```

```sh
kubectl -n istio-system get daemonset,deployment -o custom-columns=NAME:.metadata.name,IMAGE:.spec.template.spec.containers[0].image
```

<!-- gate: output -->
```
NAME             IMAGE
istio-cni-node   docker.io/istio/install-cni@sha256:b2f8f37f7ace812cd6848e03f63735e5da77e72456778fbb8dc6a427d7928d6f
ztunnel          docker.io/istio/ztunnel@sha256:3198862415adf48452464d5516b6ca47cf0a7f6cbe3ea384d4b9367635ebcab8
istiod           docker.io/istio/pilot@sha256:7ab71cdb23ece0dfb2af6a517e370f1d78499c28325248131e72dbd009cc636f
```

The three `components.pilot.k8s.resources` values in the install command are
the script's own resource settings for `istiod`. The script header asks for
about 2 GiB of free memory for the cluster, so treat this as a heavy lab and
run it on a host that has that to spare. This run did not measure peak
memory.

#### 2b.1 Enroll a restricted namespace with two ServiceAccounts

The namespace `p11-04-svid` carries the `restricted` Pod Security labels and
the `istio.io/dataplane-mode=ambient` label. It holds two Deployments, `web`
(nginx, uid 101) and `client` (curl, uid 100), each with its own
ServiceAccount. Both use the Pod baseline of
[Part 05 ch.02](../05-security/02-pod-security.md), so the namespace admits
them. The script writes the manifests to a temporary `app.yaml`, and the
complete text is in
[`labs/11-04-svid.sh`](../examples/security-lab/labs/11-04-svid.sh).

The script also applies a default-deny NetworkPolicy and two allows (see
[Part 02 ch.06](../02-networking/06-network-policies.md)). Ambient traffic
reaches an application Pod on TCP 15008, the HBONE port, so an allow that
selects that Pod must list 15008 as well as the app port. A policy that leaves
it out breaks ambient traffic (cited: Istio's ambient NetworkPolicy page). This
is the ingress allow for `web`:

```yaml
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: web-from-client
  namespace: p11-04-svid
spec:
  podSelector:
    matchLabels:
      app: web
  policyTypes: [Ingress]
  ingress:
    - from:
        - podSelector:
            matchLabels:
              app: client
      ports:
        - protocol: TCP
          port: 8080
        - protocol: TCP
          port: 15008
```

The egress allow for `client` lists the same two ports for `web`, plus DNS
to `kube-system`.

```sh
kubectl get namespace "$NS" -L pod-security.kubernetes.io/enforce -L istio.io/dataplane-mode
kubectl -n "$NS" get pods -o custom-columns=NAME:.metadata.name,SA:.spec.serviceAccountName,CONTAINERS:'.spec.containers[*].name'
kubectl -n "$NS" exec deploy/web -- id
kubectl -n "$NS" exec deploy/client -- id
sleep 6
kubectl -n "$NS" logs deploy/client --tail=3
```

<!-- gate: output -->
```
NAME          STATUS   AGE   ENFORCE      DATAPLANE-MODE
p11-04-svid   Active   3s    restricted   ambient
NAME                      SA       CONTAINERS
client-5b65484fb7-sz5h9   client   client
web-68988c95d-2jcf5       web      web
```

<!-- gate: output -->
```
uid=101(nginx) gid=101(nginx) groups=101(nginx)
uid=100(curl_user) gid=101(curl_group) groups=101(curl_group)
```

<!-- gate: output -->
```
200
200
200
```

Each Pod has one container. Ambient added no `istio-proxy` container, so
this run is the first captured check of the claim in step 2 that nothing is
injected into the app Pod. The `web` Pod runs as uid 101 and the `client` Pod
as uid 100, both non-root. The client logs show `200` from `web`, so the edge
works with the policies applied. That alone does not show that the policies
are enforced. Section 2b.5 tests it.

#### 2b.2 The SVIDs ztunnel holds

The ztunnel Pod on the node holds the certificates for the Pods on that node.
`$ZT` is that Pod. In this run it was `ztunnel-gxmf7`, the name in the Pod
list above. The script polls for up to 60 seconds until the node's ztunnel
holds a Leaf for both identities, and then prints the table.

```sh
ZT=$(kubectl -n istio-system get pod -l app=ztunnel -o jsonpath='{.items[0].metadata.name}')
istioctl ztunnel-config certificates "$ZT.istio-system"
```

`certificates` is an alias of `certificate`, which Istio documents in its
[`istioctl` reference][istioctl-cert].

<!-- gate: output -->
```
CERTIFICATE NAME                                    TYPE     STATUS        VALID CERT     SERIAL NUMBER                        NOT AFTER                NOT BEFORE
spiffe://cluster.local/ns/p11-04-svid/sa/client     Leaf     Available     true           19fe2c5872dea002c7300b4d35f24b95     2026-12-12T23:02:23Z     2026-12-11T23:00:23Z
spiffe://cluster.local/ns/p11-04-svid/sa/client     Root     Available     true           a1170b7f0f474d336ea8e7478440215b     2036-12-08T23:02:07Z     2026-12-11T23:02:07Z
spiffe://cluster.local/ns/p11-04-svid/sa/web        Leaf     Available     true           81691bd27309330ac55c48db9a7153f7     2026-12-12T23:02:25Z     2026-12-11T23:00:25Z
spiffe://cluster.local/ns/p11-04-svid/sa/web        Root     Available     true           a1170b7f0f474d336ea8e7478440215b     2036-12-08T23:02:07Z     2026-12-11T23:02:07Z
```

The table has one Leaf and one Root for each ServiceAccount, not one per Pod.
The app Pods hold no certificate. ztunnel keeps one certificate per unique
identity of the Pods on its node (cited: Istio's ambient data-plane page).
Every row reads `Available` and `VALID CERT true`. The two Root rows carry
the same serial number, so both identities chain to one root.

Each Leaf is valid from NOT BEFORE to NOT AFTER, a window of about 24 hours.
Section 2b.3 reads the exact window. Each Root runs ten years, from
2026-12-11 to 2036-12-08. The rows are wide, so the block scrolls on a narrow
terminal. The CA signs only for identities that run on the node (cited, the
same page). This run did not request a certificate for an identity that is
not on the node, so it does not show that refusal.

#### 2b.3 Read one SVID with openssl

The next command saves the whole list as JSON and prints the paths in it.

```sh
istioctl ztunnel-config certificates "$ZT.istio-system" -o json > "$work/certs.json"
jq -r '[paths | map(if type == "number" then "[]" else . end) | join(".")] | unique[]' "$work/certs.json" | head -40
```

<!-- gate: output -->
```
[]
[].certChain
[].certChain.[]
[].certChain.[].expirationTime
[].certChain.[].pem
[].certChain.[].serialNumber
[].certChain.[].validFrom
[].identity
[].rootCerts
[].rootCerts.[]
[].rootCerts.[].expirationTime
[].rootCerts.[].pem
[].rootCerts.[].serialNumber
[].rootCerts.[].validFrom
[].state
```

The JSON is a list of objects with `identity`, `state`, `certChain` and
`rootCerts`. The trap is in the `pem` field. It holds base64 of the PEM text,
not PEM itself, so decode it with `base64 -d` before openssl reads it. The
first two runs of the lab script fed the field to openssl as it was, and
openssl refused it with "No supported data to decode". After decoding, the
first line of the file is the PEM header.

```sh
# $ID is the SPIFFE ID to read, here the client identity.
ID="spiffe://cluster.local/ns/p11-04-svid/sa/client"
jq -r --arg id "$ID" '.[] | select(.identity == $id) | .certChain[0].pem' "$work/certs.json" | base64 -d > "$work/client.pem"
jq -r --arg id "$ID" '.[] | select(.identity == $id) | .rootCerts[0].pem' "$work/certs.json" | base64 -d > "$work/root.pem"
echo "identity asked for: $ID"
head -n 1 "$work/client.pem"
```

<!-- gate: output -->
```
identity asked for: spiffe://cluster.local/ns/p11-04-svid/sa/client
-----BEGIN CERTIFICATE-----
```

```sh
openssl x509 -in "$work/client.pem" -noout -subject -issuer -serial -dates
openssl x509 -in "$work/client.pem" -noout -ext subjectAltName,keyUsage,extendedKeyUsage
```

<!-- gate: output -->
```
subject=
issuer=O=cluster.local
serial=19FE2C5872DEA002C7300B4D35F24B95
notBefore=Dec 11 23:00:23 2026 GMT
notAfter=Dec 12 23:02:23 2026 GMT
X509v3 Key Usage: critical
    Digital Signature, Key Encipherment
X509v3 Extended Key Usage:
    TLS Web Server Authentication, TLS Web Client Authentication
X509v3 Subject Alternative Name: critical
    URI:spiffe://cluster.local/ns/p11-04-svid/sa/client
```

Three things in this output matter.

The identity is in the URI SAN, and the subject is empty. The SAN reads
`spiffe://cluster.local/ns/p11-04-svid/sa/client`, which is the form
`spiffe://<trust domain>/ns/<namespace>/sa/<service account>`. A verifier has
to read the SAN, because the subject says nothing. The SPIFFE X.509-SVID
specification does not require a subject, and it requires the URI SAN to be
marked critical when the subject is omitted, as it is here. It also says an
SVID carries exactly one URI SAN. An empty subject is the expected shape, not
a defect.

The issuer is `O=cluster.local`, the mesh CA that istiod runs. By default
Istio's CA makes a self-signed root and signs workload certificates with it.
An administrator can plug in a root, a signing certificate and a key of their
own. Istio's page on this is Plug in CA Certificates (cited, linked in
Further reading).

The validity window is the two dates. The next command measures it:

```sh
nb=$(date -d "$(openssl x509 -in "$work/client.pem" -noout -startdate | cut -d= -f2)" +%s)
na=$(date -d "$(openssl x509 -in "$work/client.pem" -noout -enddate | cut -d= -f2)" +%s)
echo "lifetime: $(( (na - nb) / 3600 )) hours $(( (na - nb) % 3600 / 60 )) minutes"
openssl verify -CAfile "$work/root.pem" "$work/client.pem"
```

<!-- gate: output -->
```
lifetime: 24 hours 2 minutes
/tmp/tmp.ghanCRL6WN/client.pem: OK
```

The window is 24 hours 2 minutes. istiod's default workload certificate TTL
is 24 hours (cited: the `pilot-discovery` reference). The extra 2 minutes
are a clock-skew allowance: Istio's CA backdates `NotBefore` by 2 minutes
(`ClockSkewGracePeriod` in `security/pkg/pki/util/generate_cert.go`, read from
the 1.32.1 source, not captured in the run), so the lifetime is the 24 hour
TTL plus 2 minutes. A certificate that lives a day limits how long a copied
key is useful. `openssl verify` checks the leaf against the root that ztunnel
reported. The key usage is digital signature and key encipherment, and the
extended key usage lists both server and client authentication, so one
certificate serves either role on a connection.

This run did not wait for a renewal, so it does not show rotation. Istio's
data-plane page says ztunnel rotates certificates as they approach expiry
(cited). This certificate is the identity that the S6 row of the threats
table relies on.

#### 2b.4 The traffic is mutual TLS

`istioctl ztunnel-config workloads` lists what the ztunnel knows about the
Pods. Its PROTOCOL column reads `HBONE` for a Pod that ztunnel reaches over
the mesh tunnel, which is mutual TLS on port 15008. The grep keeps the header
and this namespace.

```sh
istioctl ztunnel-config workloads "$ZT.istio-system" | grep -E "NAMESPACE|$NS"
```

<!-- gate: output -->
```
NAMESPACE          POD NAME                                        ADDRESS     NODE                    WAYPOINT PROTOCOL
p11-04-svid        client-5b65484fb7-sz5h9                         10.244.0.13 bookstore-control-plane None     HBONE
p11-04-svid        web-68988c95d-2jcf5                             10.244.0.12 bookstore-control-plane None     HBONE
```

HBONE alone does not make a workload refuse plaintext. A STRICT
PeerAuthentication does that (cited: Istio's verify-mTLS page), and this lab
applies no PeerAuthentication. So the next two checks look at the
connections themselves. The first reads the last connection record per
direction from the ztunnel log and keeps the fields that name the two ends:

```sh
for d in outbound inbound; do
  echo "-- $d"
  kubectl -n istio-system logs "$ZT" | grep "access.*connection complete" | grep "src.namespace=\"$NS\"" | grep "direction=\"$d\"" | tail -n 1 |
    grep -o -E 'src.workload="[^"]*"|src.identity="[^"]*"|dst.addr=[^ ]*|dst.hbone_addr=[^ ]*|dst.workload="[^"]*"|dst.identity="[^"]*"|direction="[^"]*"'
done
```

<!-- gate: output -->
```
-- outbound
src.workload="client-5b65484fb7-sz5h9"
src.identity="spiffe://cluster.local/ns/p11-04-svid/sa/client"
dst.addr=10.244.0.12:15008
dst.hbone_addr=10.244.0.12:8080
dst.workload="web-68988c95d-2jcf5"
dst.identity="spiffe://cluster.local/ns/p11-04-svid/sa/web"
direction="outbound"
-- inbound
src.workload="client-5b65484fb7-sz5h9"
src.identity="spiffe://cluster.local/ns/p11-04-svid/sa/client"
dst.addr=10.244.0.12:15008
dst.hbone_addr=10.244.0.12:8080
dst.workload="web-68988c95d-2jcf5"
dst.identity="spiffe://cluster.local/ns/p11-04-svid/sa/web"
direction="inbound"
```

Both Pods sit on one node, so one ztunnel logs both ends of each call, and
the outbound and inbound records name the same two identities: the client's
SPIFFE ID as source and the web's as destination. `dst.addr` is port 15008,
the HBONE port, and `dst.hbone_addr` is the application port, 8080. The log
line is `info access  connection complete`, with two spaces, in this version.

The second check reads the ztunnel metrics port, 15020, through a
port-forward to the Pod. The `sed` filter trims labels that this section does
not need.

```sh
kubectl -n istio-system port-forward "pod/$ZT" 25020:15020 > /dev/null 2>&1 &
curl -s http://127.0.0.1:25020/metrics | grep '^istio_tcp_connections_opened_total' | grep "$NS" |
  sed -E 's/,(destination_(app|canonical_revision|canonical_service|cluster|version|service_name|service_namespace|workload_namespace|region|zone)|source_(app|canonical_revision|canonical_service|cluster|version|workload_namespace|region|zone)|request_protocol|response_flags)="[^"]*"//g'
```

<!-- gate: output -->
```
istio_tcp_connections_opened_total{reporter="source",source_workload="client",source_principal="spiffe://cluster.local/ns/p11-04-svid/sa/client",destination_service="web.p11-04-svid.svc.cluster.local",destination_workload="web",destination_principal="spiffe://cluster.local/ns/p11-04-svid/sa/web",connection_security_policy="mutual_tls"} 6
istio_tcp_connections_opened_total{reporter="destination",source_workload="client",source_principal="spiffe://cluster.local/ns/p11-04-svid/sa/client",destination_service="web.p11-04-svid.svc.cluster.local",destination_workload="web",destination_principal="spiffe://cluster.local/ns/p11-04-svid/sa/web",connection_security_policy="mutual_tls"} 6
```

The counter has `connection_security_policy="mutual_tls"` on both reporters,
the destination and the source, with the client's and the web's SPIFFE IDs as
`source_principal` and `destination_principal`. Istio's metrics reference
says a report from the source usually shows `unknown` (cited). This run
reported `mutual_tls` from both sides, and the chapter reports what the run
showed.

So this run shows that these two Pods talk mutual TLS under the two SPIFFE
identities read in 2b.3. It does not show that a plaintext Pod is refused:
no plaintext client was tried, and no PeerAuthentication was applied. Step 2
cites that behaviour.

#### 2b.5 A Pod that is not the client is refused

The `200` responses in 2b.1 come from the one Pod that the policies allow.
They do not show that the policies are enforced. A refusal does. The script
adds a Pod named `stranger`, with the same restricted baseline as the other
two and the label `app: stranger`, which `web-from-client` does not allow. It
also adds an egress policy for that label, so that the Pod can resolve names
and send to `web`. The only thing standing between it and `web` is the
ingress allow.

```yaml
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: stranger-egress
  namespace: p11-04-svid
spec:
  podSelector:
    matchLabels:
      app: stranger
  policyTypes: [Egress]
  egress:
    - to:
        - podSelector:
            matchLabels:
              app: web
      ports:
        - {protocol: TCP, port: 8080}
        - {protocol: TCP, port: 15008}
    - to:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: kube-system
      ports:
        - {protocol: UDP, port: 53}
        - {protocol: TCP, port: 53}
```

```sh
kubectl -n "$NS" wait --for=condition=Ready pod/stranger --timeout=120s
```

<!-- gate: output -->
```
pod/stranger condition met
```

The first probe runs the same `curl` from the client and from the stranger,
each with an 8-second limit. The second relabels the stranger to
`app: client` and runs it again.

```sh
echo "-- the client, which web-from-client allows"
kubectl -n "$NS" exec deploy/client -- curl -sS -m 8 -o /dev/null -w "%{http_code}\n" http://web:8080/
echo "-- stranger, labelled app=stranger"
kubectl -n "$NS" exec stranger -- curl -sS -m 8 -o /dev/null -w "%{http_code}\n" http://web:8080/
echo "exit code: $?"
```

<!-- gate: output -->
```
-- the client, which web-from-client allows
200
-- stranger, labelled app=stranger
curl: (28) Operation timed out after 8001 milliseconds with 0 bytes received
000
command terminated with exit code 28
exit code: 28
```

```sh
kubectl -n "$NS" label pod stranger app=client --overwrite
sleep 5
echo "-- stranger, now labelled app=client"
kubectl -n "$NS" exec stranger -- curl -sS -m 8 -o /dev/null -w "%{http_code}\n" http://web:8080/
echo "exit code: $?"
```

<!-- gate: output -->
```
pod/stranger labeled
-- stranger, now labelled app=client
200
exit code: 0
```

The client gets `200`. The stranger gets no response: `curl` gives up after
its 8 seconds with exit code 28. When the same Pod carries the label
`app: client`, it gets `200`. Only the label changed between the two runs, so
the kind cluster's network plugin enforces the `web-from-client` allow, and
this is a refusal, not a broken route. The run does not show which hop drops
the packets, and it did not test a policy that leaves out port 15008, so the
claim that ambient needs 15008 stays cited. The label is also all that
`web-from-client` checks. A Pod that copies `app: client` is let in by the
network layer, and that gap is why the mesh identity of 2b.3 matters (the S6
row of the threats table).

#### 2b.6 Clean up

```sh
kubectl delete namespace "$NS" --wait=true
istioctl uninstall --purge -y 2>&1 | tail -n 2
kubectl delete namespace istio-system --wait=true
```

<!-- gate: output -->
```
namespace "p11-04-svid" deleted

✔ Uninstall completenamespace "istio-system" deleted
```

The last two lines run together in the capture because the `istioctl` line
does not end with a newline.

The script does not delete the kind cluster, because it did not create it. Run
that last step yourself when you are done with the lab:

```sh
kind delete cluster --name lab-11-04-svid
```

[sec-2b]: #2b-read-one-svid-that-ztunnel-holds-a-separate-recording-istio-1321
[kind-cfg]: ../examples/security-lab/kind/cluster-restricted-default.yaml
[istioctl-cert]: https://istio.io/latest/docs/reference/commands/istioctl/#istioctl-ztunnel-config-certificate
[ztunnel-tpl]: https://raw.githubusercontent.com/istio/istio/1.32.1/manifests/charts/ztunnel/templates/daemonset.yaml

### 3. A mesh-layer canary on `catalog`: contrast the Part 07 ch.05 canary

The Bookstore already learned a canary in [Part 07 ch.05](../07-delivery/05-progressive-delivery.md):
**Argo Rollouts shifts the *replica ratio*** (a second ReplicaSet, N% of
*Pods*). A **mesh canary shifts the *request ratio*** between two stable
Services regardless of replica counts: 10% means 10% of *requests*, not "1
Pod in 10". Deploy the **additive** v2 `catalog` Deployment + `catalog-canary`
Service ([`mesh/05-catalog-v2-deploy.yaml`](../examples/bookstore/mesh/05-catalog-v2-deploy.yaml)),
and the canonical `10-catalog-deploy.yaml`/`40-services.yaml` are untouched. Its
Pods carry `app: catalog-canary`, not `app: catalog`: the canonical `catalog`
Service selects `app: catalog`, and a v2 Pod with that label would take stable
traffic too. Then deploy a waypoint so `catalog` has an L7 enforcement point in
ambient, and apply the GAMMA route:

```sh
# Additive v2 backend for the demo. NOTE: `bookstore` enforces PSA
# `restricted`, so a bare `kubectl create deployment` (no securityContext)
# would have its Pods REJECTED — the chapter's own footgun, self-inflicted.
# 05- carries the SAME restricted securityContext as the canonical catalog
# (10-) so it admits; same kind-loaded bookstore/catalog:dev image (step 0):
kubectl apply -f examples/bookstore/mesh/05-catalog-v2-deploy.yaml
kubectl rollout status deployment/catalog-v2 -n bookstore

# L7 in ambient needs a waypoint for `catalog`. It runs restricted only with
# the seccomp setting from step 1, and step 4 shows the refusal without it.
# Ambient waypoint scoping
# is TWO parts: the waypoint Gateway carries `istio.io/waypoint-for: service`
# (set in 30-), and the target Service opts in with `istio.io/use-waypoint`
# (least blast radius: ONLY catalog is waypointed, not the whole namespace):
kubectl apply -f examples/bookstore/mesh/30-waypoint.yaml
kubectl wait --for=condition=Programmed gateway/catalog-waypoint -n bookstore --timeout=120s
kubectl label service catalog -n bookstore istio.io/use-waypoint=catalog-waypoint

# The 90/10 GAMMA split (HTTPRoute parentRef = the catalog SERVICE):
kubectl apply -f examples/bookstore/mesh/20-catalog-canary-httproute.yaml
kubectl get httproute catalog-mesh-canary -n bookstore \
  -o jsonpath='{.status.parents[*].conditions[*].type}{"\n"}'   # Accepted/ResolvedRefs
```

**Where the split shows (cited, not captured).** A weighted route is
request-proportional: 10% of requests go to `catalog-canary` whatever the
replica counts, while an Argo Rollouts canary changes how many Pods are v2.
Istio's standard metrics count requests per destination workload
([Istio metrics reference](https://istio.io/latest/docs/reference/config/metrics/)),
so watch those counts while you change the weights. The lab did not drive this
traffic, so the split is not measured here. In production, step the weights
gradually and gate each step on the catalog SLO
(`raw-manifests/81-prometheusrule.yaml`: `CatalogHighErrorRate` and the P95
alert).

Use the Istio-native form
([`mesh/21-catalog-canary-virtualservice.yaml`](../examples/bookstore/mesh/21-catalog-canary-virtualservice.yaml))
**instead of** `20-` (apply one, not both; same "alternative, not addition"
rule as `50-ingress`/`51-gateway`) when you also want mesh-native **retries,
timeouts, and outlier detection / circuit breaking** in one place; that file's
`DestinationRule` carries exactly those L7 resilience knobs.

### 3b. Default-deny authorization at the waypoint

Strict mTLS says who the caller is. Authorization says what it may do, and its
default must be deny. [`mesh/40-authz-default-deny.yaml`](../examples/bookstore/mesh/40-authz-default-deny.yaml)
holds two `AuthorizationPolicy` objects, both attached to the waypoint through
`targetRefs`. The first is an ALLOW policy with no rules, so it matches
nothing. Istio's reference says an ALLOW policy with no rules denies every
request to the workload, and that a workload with no ALLOW policy allows
everything that is not denied
([AuthorizationPolicy reference](https://istio.io/latest/docs/reference/config/security/authorization-policy/)).
The second policy adds one allow:

```yaml
  rules:
    - from:
        - source:
            principals: ["cluster.local/ns/bookstore/sa/storefront-sa"]
      to:
        - operation:
            methods: ["GET"]
            paths: ["/books"]
```

The principal is the caller's identity, written as its trust domain, namespace
and ServiceAccount. It is only available under mTLS, which is why step 2
comes first. A Pod labelled `app: storefront` that runs as another
ServiceAccount matches no principal and is denied.

```sh
kubectl apply -f examples/bookstore/mesh/40-authz-default-deny.yaml
kubectl get authorizationpolicy -n bookstore
```

**The bypass.** Both policies above are enforced at the waypoint, and only
traffic that goes through the waypoint reaches it. Istio's waypoint page says
that a request sent straight to a workload IP, when the waypoint handles only
service traffic (the default), skips the waypoint, and that any Layer 7 policy
the waypoint would have enforced then never takes effect. So a meshed Pod that
dials a `catalog` Pod IP directly gets no L7 check at all. The `app: storefront`
label is not the issue here: the bypass removes the check for every caller.

The third policy closes the bypass. It selects the `catalog` Pods and admits
only the waypoint's identity. A waypoint uses the ServiceAccount named after its
Gateway, so that identity is `catalog-waypoint`. Because the policy selects
workloads rather than the waypoint, ztunnel enforces it at Layer 4, and it holds
for a direct call as well:

```yaml
apiVersion: security.istio.io/v1
kind: AuthorizationPolicy
metadata:
  name: catalog-require-waypoint
  namespace: bookstore
spec:
  selector:
    matchLabels:
      app: catalog
  action: ALLOW
  rules:
    - from:
        - source:
            principals: ["cluster.local/ns/bookstore/sa/catalog-waypoint"]
```

It is a second ALLOW policy on the same Pods, so any meshed caller that is not
the waypoint is denied at Layer 4, and that includes a Pod that dials a
`catalog` Pod IP. Check the waypoint's ServiceAccount on your cluster before
you apply it:

```sh
kubectl get pod -n bookstore -l gateway.networking.k8s.io/gateway-name=catalog-waypoint -o jsonpath='{.items[0].spec.serviceAccountName}{"\n"}'
```

**Cited, not captured.** The behaviour above is documented by Istio and was not
run in the lab. Three things to check before you rely on the rules. First, the
storefront calls `/api/books`, but the proxy location in
`app/storefront/nginx.conf` is commented out, so enable it and confirm which
ServiceAccount actually calls `catalog`. Second, a principal is an allow for one
identity only: add one for each other caller and nothing else. Third, a direct
call to a `catalog` Pod IP should now be refused, and the waypoint's own call
admitted. Test both on your cluster; the lab did not.

### 4. The sidecar-injection-vs-PSA-restricted footgun (the core lesson)

This is the single most important operational point in the chapter, and the
reason the Bookstore uses ambient. [`mesh/10-sidecar-mode-podtemplate.yaml`](../examples/bookstore/mesh/10-sidecar-mode-podtemplate.yaml)
is a teaching artifact: a Pod showing the restricted-compliant shape an
**injected** istio-proxy sidecar *must* have:

The mesh file [`mesh/10-sidecar-mode-podtemplate.yaml`](../examples/bookstore/mesh/10-sidecar-mode-podtemplate.yaml)
shows the restricted shape of an injected proxy. Its `istio-proxy` container
sets every field restricted asks for, including `seccompProfile`, and the Pod
runs as a dedicated ServiceAccount with its token unmounted. The lab did not
apply this file after its fixes. The refusals below turn on the same fields,
and they are what a sidecar mesh does to a restricted namespace when one of
those fields is missing.

**Refusal 1: no seccomp profile.** The waypoint's container in the 1.30.7
chart has `runAsNonRoot`, a non-root UID and `drop: ["ALL"]`, but no seccomp
profile unless `gateways.seccompProfile` is set (step 1). This fragment is that
container without the profile. It is the deliberate failure:

```yaml
    - name: istio-proxy
      securityContext:
        privileged: false
        runAsNonRoot: true
        runAsUser: 1337
        runAsGroup: 1337
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
```

<!-- gate: output -->
```
$ kubectl apply -f pods/waypoint-no-seccomp.yaml
Error from server (Forbidden): error when creating "pods/waypoint-no-seccomp.yaml": pods "waypoint-shape-no-seccomp" is forbidden: violates PodSecurity "restricted:latest": seccompProfile (pod or container "istio-proxy" must set securityContext.seccompProfile.type to "RuntimeDefault" or "Localhost")
```

The same Pod with `seccompProfile: {type: RuntimeDefault}` at pod level is
admitted. Here it is in full, with the baseline, so you can apply it:

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: waypoint-shape-seccomp
  namespace: bookstore
  labels:
    app: mesh-proxy-shape              # not `catalog`: the catalog Service would select it
    app.kubernetes.io/part-of: bookstore
spec:
  serviceAccountName: catalog-sa
  automountServiceAccountToken: false
  securityContext:
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: istio-proxy
      image: bookstore/catalog:dev
      imagePullPolicy: IfNotPresent
      securityContext:
        privileged: false
        runAsNonRoot: true
        runAsUser: 1337
        runAsGroup: 1337
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
      resources:
        requests: { cpu: 10m, memory: 64Mi }
        limits: { memory: 128Mi }
      volumeMounts:
        - name: tmp
          mountPath: /tmp
  volumes:
    - name: tmp
      emptyDir: {}
```

The lab applied the same shape from its own file, `pods/waypoint-seccomp.yaml`.
That copy was labelled `app: catalog`, which the manifest above changes so the
catalog Service does not select it. The admission and the value read back were
captured:

<!-- gate: output -->
```
$ kubectl apply -f pods/waypoint-seccomp.yaml
pod/waypoint-shape-seccomp created

$ kubectl get pod waypoint-shape-seccomp -n p11-04-mesh -o jsonpath='{.spec.securityContext.seccompProfile.type}'; echo
RuntimeDefault
```

**Refusal 2: the classic `istio-init` container.** Sidecar injection without
the CNI plugin adds an init container that programs iptables. It needs
`NET_ADMIN` and `NET_RAW`, which restricted refuses. The fragment is that
container, and the refusal is the lab's output:

```yaml
  initContainers:
    - name: istio-init
      securityContext:
        runAsNonRoot: false
        runAsUser: 0
        capabilities:
          add: ["NET_ADMIN", "NET_RAW"]
```

<!-- gate: output -->
```
$ kubectl apply -f pods/istio-init-shape.yaml
Error from server (Forbidden): error when creating "pods/istio-init-shape.yaml": pods "istio-init-shape" is forbidden: violates PodSecurity "restricted:latest": allowPrivilegeEscalation != false (container "istio-init" must set securityContext.allowPrivilegeEscalation=false), unrestricted capabilities (container "istio-init" must set securityContext.capabilities.drop=["ALL"]; container "istio-init" must not include "NET_ADMIN", "NET_RAW" in securityContext.capabilities.add), runAsNonRoot != true (container "istio-init" must not set securityContext.runAsNonRoot=false), runAsUser=0 (container "istio-init" must not set runAsUser=0)
```

Either refusal rejects the **whole** Pod. The app container never starts. This
is the textbook incident: the mesh is enabled, and the hardened namespace stops
scheduling. The fixes differ by data plane.

**(1) Ambient, the Bookstore's choice.** The app Pods get no injected
container, so there is nothing to refuse. The node agents run in `istio-system`
instead. The lab's dry-run of them against a `restricted` namespace shows what
they need. The ztunnel warning, from a dry-run that created nothing:

<!-- gate: output -->
```
$ kubectl apply --dry-run=server -f pods/ztunnel-ds.yaml
Warning: would violate PodSecurity "restricted:latest": allowPrivilegeEscalation != false (container "istio-proxy" must set securityContext.allowPrivilegeEscalation=false), unrestricted capabilities (container "istio-proxy" must not include "NET_ADMIN", "NET_RAW", "SYS_ADMIN" in securityContext.capabilities.add), restricted volume types (volume "cni-ztunnel-sock-dir" uses restricted volume type "hostPath"), runAsNonRoot != true (container "istio-proxy" must not set securityContext.runAsNonRoot=false), runAsUser=0 (container "istio-proxy" must not set runAsUser=0), seccompProfile (pod or container "istio-proxy" must set securityContext.seccompProfile.type to "RuntimeDefault" or "Localhost")
daemonset.apps/ztunnel created (server dry run)
```

The CNI node agent gives the same kind of warning, with `hostPath` volumes and
`NET_ADMIN`, `NET_RAW`, `SYS_ADMIN`, `DAC_OVERRIDE` and `SYS_PTRACE` added. Both
agents run as root, so the namespace that holds them must be `privileged`.
That is the label step 1 sets on `istio-system`. Istio's
[Pod Security page](https://istio.io/latest/docs/setup/additional-setup/pod-security-admission/)
says the same: the CNI namespace must enforce `privileged`.

**(2) Sidecar mode with the Istio CNI plugin.** The CNI agent replaces the
`istio-init` container; Istio's
[CNI page](https://istio.io/latest/docs/setup/additional-setup/cni/) calls it
"effectively a replacement for the `istio-init` container". The injected proxy
then needs no `NET_ADMIN` or `NET_RAW`. The agent itself still needs elevated
privileges, so it stays in `istio-system`. The injected proxy also needs a
seccomp profile. The sidecar injection template emits one only when
`global.proxy.seccompProfile` is set, and its 1.30.7 default is empty. Set it
to `RuntimeDefault` for sidecar mode.

**(3) Verify the shape, do not assume it.** The waypoint is itself a
restricted-compliant container only with the step 1 setting. Confirm it after
apply, and keep a check in CI that meshed Pods still satisfy `restricted`
([Part 05 ch.02](../05-security/02-pod-security.md), [ch.01](01-admission-webhooks.md)).
The expected value is in the comment, and the lab did not capture it:

```sh
kubectl get pod -n bookstore \
  -l gateway.networking.k8s.io/gateway-name=catalog-waypoint \
  -o jsonpath='{.items[0].spec.containers[0].securityContext.seccompProfile.type}{"\n"}'
# expected, not captured in the lab: RuntimeDefault
```

Clean up:

```sh
kubectl delete -f examples/bookstore/mesh/20-catalog-canary-httproute.yaml --ignore-not-found
kubectl label service catalog -n bookstore istio.io/use-waypoint-   # un-enroll from waypoint
kubectl delete -f examples/bookstore/mesh/30-waypoint.yaml --ignore-not-found
kubectl delete -f examples/bookstore/mesh/10-peerauthentication-strict-mtls.yaml --ignore-not-found
kubectl delete -f examples/bookstore/mesh/05-catalog-v2-deploy.yaml --ignore-not-found
kubectl label namespace bookstore istio.io/dataplane-mode-      # un-enroll
helm uninstall ztunnel istio-cni istiod istio-base -n istio-system
kind delete cluster --name bookstore
```

## How it works under the hood

- **The data plane intercepts the connection; the control plane never sees the
  request.** In **sidecar** Istio an init container programs iptables so all
  Pod traffic is redirected through the in-Pod Envoy; in **ambient** the Istio
  CNI redirects the node's Pod traffic to the per-node **ztunnel** (L4 + mTLS
  over the HBONE tunnel protocol), and a **waypoint** Envoy is inserted only
  where L7 is needed. **Linkerd** injects its Rust micro-proxy as a sidecar.
  In every model the application socket is unchanged: the proxy terminates
  and re-originates the connection. `istiod`/the Linkerd controller only
  *configures* proxies and *issues certs*; it is off the request path, so a
  control-plane outage degrades config changes, not in-flight traffic
  (existing certs/config keep working until expiry).
- **mTLS and SPIFFE identity.** Each ServiceAccount maps to a **SPIFFE ID**
  (`spiffe://<TRUST-DOMAIN>/ns/<NS>/sa/<SA>`). The mesh CA (istiod, or an
  external SPIRE / cert-manager issuer) signs a short-lived X.509 **SVID** for
  the workload; the proxy presents it on every connection and validates the
  peer's. `PeerAuthentication: STRICT` makes a proxy **refuse** any non-mTLS
  connection; `PERMISSIVE` accepts both (the migration mode). This is the
  cryptographic workload identity that [Part 05 ch.01](../05-security/01-authn-authz-rbac.md)
  shows the Kubernetes API issuing with Pod certificates, proven by a rotating
  certificate chained to the mesh CA, not
  asserted by a Pod label a compromised neighbour could also carry. Section
  [2b.3](#2b3-read-one-svid-with-openssl) shows one such certificate from a
  real run: the SPIFFE ID is in the URI SAN, the issuer is the mesh CA, and
  the lifetime is about 24 hours. Authorization
  policies (Istio `AuthorizationPolicy`) then allow/deny **by SPIFFE identity**
  at L7: identity-aware authz NetworkPolicy's L3/L4 model cannot express.
- **L7 traffic management is proxy config compiled from CRDs.** A weighted
  route, a timeout, `retryOn: 5xx`, outlier detection (eject a Pod after N
  consecutive 5xx: passive health / circuit breaking), connection-pool caps
  (bound concurrency = the circuit-breaker input) are declared as
  `VirtualService`/`DestinationRule` or, portably, **Gateway API GAMMA**
  HTTPRoute. The control plane translates them to Envoy/ztunnel config and
  pushes them; the proxy enforces them per request. None of it is in the
  application, which is exactly why a mesh canary is *request-proportional*
  and independent of replica count, unlike the Argo Rollouts replica-ratio
  canary ([Part 07 ch.05](../07-delivery/05-progressive-delivery.md)); and
  why progressive delivery *drives* these weights rather than reimplementing
  them.
  [Part 02 ch.08](../02-networking/08-grpc-streaming-and-gateway-resilience.md)
  runs the retry, retry-budget and outlier-detection controls at a gateway and
  counts the requests that reach the backend.
- **East-west vs north-south, unified by GAMMA.** [Part 02 ch.05](../02-networking/05-gateway-api.md)'s
  HTTPRoute with `parentRefs` → a **Gateway** is north-south (ingress).
  **GAMMA** is the same `HTTPRoute` kind with `parentRefs` → a **Service**: 
  east-west, in-mesh. Same schema, same conditions (`Accepted`/`ResolvedRefs`),
  different attachment point: the mesh implements the Service-attached route,
  the ingress controller the Gateway-attached one. They stack: north-south
  TLS terminates at the edge Gateway, then every internal hop is mesh mTLS.
- **Observability comes from the proxy being on the path.** Because every
  request traverses a proxy, the mesh emits uniform RED metrics (request
  rate, error rate, duration histograms) and propagates/generates
  distributed-trace spans for traffic the app never instrumented: the
  data-plane complement to [Part 06 ch.01](../06-production-readiness/01-observability-metrics.md)/[ch.03](../06-production-readiness/03-tracing.md).
  (The app must still forward trace-context headers for end-to-end traces; the
  mesh gives you the hop spans and the golden signals for free.)
- **The PSA-restricted footgun, mechanically.** Sidecar injection is a
  **mutating admission webhook** ([ch.01](01-admission-webhooks.md)): it
  rewrites the Pod to add `istio-proxy` (and classically an `istio-init` that
  needs `NET_ADMIN`/`NET_RAW`). PSA validates the **final, mutated** Pod
  (mutate-before-validate, [ch.01](01-admission-webhooks.md)). In a
  `restricted` namespace, an injected container lacking `runAsNonRoot` /
  non-root UID / `drop: ["ALL"]` / `seccompProfile: RuntimeDefault`, or an
  init container needing `NET_ADMIN`, makes PSA **reject the whole Pod**: the
  app never runs. Ambient sidesteps this by not injecting anything into app
  Pods. Its node agents run in a privileged `istio-system`, and its waypoint
  runs restricted once the seccomp setting from step 1 is applied. The Istio
  CNI plugin sidesteps the `istio-init` part for sidecar mode. This is *the*
  reason data-plane model choice and PSA interact, and why this guide meshes
  the restricted Bookstore with ambient.
- **Workload X.509 identity from Kubernetes is a separate API.** Pod
  certificates (`PodCertificateRequest`) and ClusterTrustBundles are served as
  `certificates.k8s.io/v1`. The 1.37 documentation marks both stable. The
  PodCertificateRequests section says "Feature state: Stable since Kubernetes
  v1.37; enabled by default", and the cluster trust bundle sections use the
  same wording ([certificate signing requests](https://kubernetes.io/docs/reference/access-authn-authz/certificate-signing-requests/)).
  The feature gate table lists PodCertificateRequest as alpha in 1.34, beta in
  1.35 to 1.36, and stable in 1.37, and ClusterTrustBundle as alpha in 1.27,
  beta in 1.33 to 1.36, and stable in 1.37
  ([feature gates](https://kubernetes.io/docs/reference/command-line-tools-reference/feature-gates/)).
  This chapter does not use them: the mesh's own CA issues the SVIDs.
  [Part 05 ch.01](../05-security/01-authn-authz-rbac.md) runs the API on kind
  with a lab signer and shows a Pod receiving a certificate, and a second Pod
  refused. Whether a given mesh can consume Pod certificates is a question for
  that mesh's own documentation.

## Production notes

> **In production: a mesh is a commitment, not a feature toggle; adopt it
> only when mTLS-everywhere + identity-aware L7 + uniform telemetry are
> requirements you'd otherwise hand-roll.** It adds a control plane to
> operate, a data plane on every request's hot path (latency + a new failure
> domain), and version-skew/upgrade surface. For a handful of services,
> NetworkPolicy ([Part 02 ch.06](../02-networking/06-network-policies.md)) +
> Gateway API + app-level retries may be enough. When you do adopt one, prefer
> the **lowest-overhead model that meets the requirement**: ambient or
> Linkerd over classic per-Pod sidecars unless you need per-workload Envoy.

> **In production: run the control plane HA and treat data-plane upgrades like
> app rollouts.** istiod/Linkerd-controller with ≥2 replicas + a PDB
> ([Part 06 ch.05](../06-production-readiness/05-reliability-and-disruptions.md));
> a control-plane outage blocks config/cert issuance (and eventually traffic
> when SVIDs expire), so monitor cert age and control-plane health. Mesh
> upgrades have **data-plane/control-plane version skew** rules; use revisioned
> installs (Istio revisions / Linkerd's staged upgrade) and roll the data
> plane behind the control plane, canarying on the app SLOs.

> **In production (managed control planes):** several providers offer a
> managed mesh. The mesh **CRDs and policies in this chapter are the portable
> part**; the install, the upgrade path and the interaction with the cluster's
> CNI are provider-specific, so read the provider's documentation before you
> adopt one. Multi-cluster mesh (shared trust domain, cross-cluster service
> discovery) is the natural next step; [ch.06](06-multi-cluster-and-fleet.md)
> covers the fleet side.

> **In production: plug in a root you control, watch certificate expiry, and
> keep the ztunnel admin port off the network.** Istio's CA makes a
> self-signed root by default, which is fine for a lab (section 2b.3 reads a
> leaf issued by one). For production, plug in a root and key you control, as
> Istio's
> [Plug in CA Certificates](https://istio.io/latest/docs/tasks/security/cert-management/plugin-ca-cert/)
> page describes. Watch certificate expiry and the renewal path: Istio's
> data-plane page describes ztunnel renewing certificates as they approach
> expiry. The ztunnel admin port, 15000, listens on localhost only and is not
> meant to be exposed, so keep it off the network.

## Quick Reference

```sh
# Install Istio AMBIENT (pinned charts, verified at 1.30.7; check the support
# matrix for your Kubernetes version first). Never a releases/latest URL.
helm repo add istio https://istio-release.storage.googleapis.com/charts && helm repo update
kubectl create namespace istio-system
kubectl label namespace istio-system pod-security.kubernetes.io/enforce=privileged pod-security.kubernetes.io/audit=privileged pod-security.kubernetes.io/warn=privileged
helm install istio-base istio/base -n istio-system --version 1.30.7 --set defaultRevision=default --wait
helm install istiod istio/istiod -n istio-system --version 1.30.7 --set profile=ambient --set gateways.seccompProfile.type=RuntimeDefault --wait
helm install istio-cni istio/cni -n istio-system --version 1.30.7 --set profile=ambient --wait
helm install ztunnel istio/ztunnel -n istio-system --version 1.30.7 --wait

# Enroll a namespace (LABEL PATCH on the existing ns — never re-apply the ns object)
kubectl label namespace bookstore istio.io/dataplane-mode=ambient
kubectl get pod -n bookstore -l app=catalog -o jsonpath='{.items[0].spec.containers[*].name}'  # catalog only: no proxy injected

# Strict mTLS (after a PERMISSIVE window), the waypoint, default-deny authz, the canary
kubectl apply -f examples/bookstore/mesh/10-peerauthentication-strict-mtls.yaml
kubectl apply -f examples/bookstore/mesh/30-waypoint.yaml
kubectl apply -f examples/bookstore/mesh/40-authz-default-deny.yaml
kubectl apply -f examples/bookstore/mesh/20-catalog-canary-httproute.yaml
kubectl get peerauthentication,authorizationpolicy,httproute,gateway -n bookstore
```

```sh
# Verified at Istio 1.32.1 with istioctl (section 2b). The Helm lines above
# are at 1.30.7. REL, ISTIO_VERSION and ISTIOCTL_SHA256 come from the lab
# script, and $PILOT, $ZTUNNEL and $CNI are the digest references in 2b.
mkdir -p "$work/dl" "$work/bin"
curl -fsSL -o "$work/dl/istioctl.tar.gz" "$REL/istioctl-$ISTIO_VERSION-linux-amd64.tar.gz"
echo "$ISTIOCTL_SHA256  $work/dl/istioctl.tar.gz" | sha256sum -c -   # stop if this fails
tar -xzf "$work/dl/istioctl.tar.gz" -C "$work/bin" istioctl
istioctl install --skip-confirmation --set profile=ambient \
  --set values.pilot.image="$PILOT" \
  --set values.ztunnel.image="$ZTUNNEL" \
  --set values.cni.image="$CNI"
# $ZT is the ztunnel Pod on the node. $ID is the SPIFFE ID to read.
istioctl ztunnel-config certificates "$ZT.istio-system"
istioctl ztunnel-config certificates "$ZT.istio-system" -o json > "$work/certs.json"
jq -r --arg id "$ID" '.[] | select(.identity == $id) | .certChain[0].pem' "$work/certs.json" | base64 -d > "$work/client.pem"
openssl x509 -in "$work/client.pem" -noout -subject -issuer -dates -ext subjectAltName
istioctl ztunnel-config workloads "$ZT.istio-system"
kubectl -n istio-system logs "$ZT" | grep "access.*connection complete"
```

Minimal skeletons (full files in `examples/bookstore/mesh/`):

```yaml
# Strict mTLS, namespace-wide (PERMISSIVE only inside the migration window)
apiVersion: security.istio.io/v1
kind: PeerAuthentication
metadata: { name: strict, namespace: bookstore }      # CRD: needs Istio installed
spec: { mtls: { mode: STRICT } }
---
# Default deny at a waypoint: an ALLOW policy with no rules matches nothing
apiVersion: security.istio.io/v1
kind: AuthorizationPolicy
metadata: { name: catalog-allow-nothing, namespace: bookstore }  # CRD: needs Istio installed
spec:
  targetRefs: [ { kind: Gateway, group: gateway.networking.k8s.io, name: catalog-waypoint } ]
  action: ALLOW
---
# Mesh (east-west) canary — GAMMA: HTTPRoute parentRef = a SERVICE
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata: { name: canary, namespace: <NS> }      # CRD — needs Gateway API + GAMMA mesh
spec:
  parentRefs: [ { group: "", kind: Service, name: <SVC>, port: 80 } ]
  rules:
    - backendRefs:
        - { group: "", kind: Service, name: <SVC>,        port: 80, weight: 90 }
        - { group: "", kind: Service, name: <SVC>-canary, port: 80, weight: 10 }
```

Checklist:

- [ ] Mesh adopted because **mTLS-everywhere / identity-aware L7 / uniform
      telemetry** is a requirement, not by default; **when-NOT** considered
- [ ] **Data-plane model** chosen deliberately: ambient/Linkerd over classic
      sidecar unless per-Pod Envoy is needed; **ambient for PSA-restricted ns**
- [ ] System components in **`istio-system`**, labelled `privileged` and
      registered in `security/namespace-exceptions.yaml`; never `bookstore`.
      Anything injected or deployed into `bookstore` is
      **restricted-compliant**, with the waypoint's seccomp profile set
- [ ] mTLS rolled **`PERMISSIVE` → verify → `STRICT`** (no PERMISSIVE left
      behind); NetworkPolicy ([Part 02 ch.06](../02-networking/06-network-policies.md))
      kept underneath
- [ ] **Default-deny** `AuthorizationPolicy` at the waypoint, with principals
      that name ServiceAccounts; who may create Pods is restricted
      ([Part 05 ch.01](../05-security/01-authn-authz-rbac.md))
- [ ] Chart pinned to a verified version, and the support matrix checked for
      your Kubernetes version
- [ ] Mesh **east-west** routing understood vs **Gateway API north-south**
      ([Part 02 ch.05](../02-networking/05-gateway-api.md)); GAMMA where portable
- [ ] Mesh canary (request-ratio) vs Argo Rollouts canary (replica-ratio,
      [Part 07 ch.05](../07-delivery/05-progressive-delivery.md)) understood;
      weights gated on the catalog SLO ([Part 06 ch.05](../06-production-readiness/05-reliability-and-disruptions.md))
- [ ] Control plane **HA + PDB**; cert age & skew monitored; install via
      **pinned Helm**; every CRD manifest carries the **CRD-intrinsic** note

## Test your understanding

> Try each before opening the answer drawer. The act of trying is the exercise; the answer is the check.

1. **What does a service mesh give you that NetworkPolicy + JWT-in-app cannot?**
    <details><summary>Show answer</summary>

    Cryptographic workload identity (SPIFFE SVIDs) bound to the ServiceAccount, automatically rotated mTLS without app code changes, L7 traffic management (retries, timeouts, circuit breakers, outlier detection, request-ratio canary), golden-signal observability per service-to-service edge, and policy at the L7 level (HTTP path + method + header). NetworkPolicy is L3/L4 and can't see the JWT in the request; JWT-in-app is per-service work that doesn't compose with traffic management. The mesh adds these without per-service code.

    </details>

2. **You install Istio with automatic sidecar injection enabled on the `bookstore` namespace, but the namespace has PSA-restricted set. Pods fail to start with "init container istio-init not allowed." What's happening and what are your options?**
    <details><summary>Show answer</summary>

    The `istio-init` init container needs `NET_ADMIN` and `NET_RAW` capabilities to set up iptables for traffic redirection. PSA-restricted forbids these capabilities. Options: (a) switch to Istio CNI mode: the cluster-wide CNI plugin installs the iptables rules once per node so the init container is not needed; (b) switch to **Istio ambient mode**: no sidecar at all, ztunnel handles L4 mTLS at the node, optional waypoint Pods handle L7. Downgrading the tenant namespace to `baseline` does not help, because baseline refuses `NET_ADMIN` as well. The only namespace that may run the node agents is a privileged control-plane namespace such as `istio-system`, never a tenant namespace. Ambient is the cleanest answer because it removes the sidecar-vs-PSA tension for the app Pods entirely.

    </details>

3. **Compare mesh request-ratio canary against Argo Rollouts replica-ratio canary. When is each the right tool?**
    <details><summary>Show answer</summary>

    Mesh canary (VirtualService traffic weights, Istio `DestinationRule` subsets) splits *requests*; you can run 5% traffic to v2 with the same Pod count as v1. It is the right tool when traffic shaping is the variable (sticky session by header, geographic routing, header-based routing). Argo Rollouts replica-ratio splits by Pod count: 19 v1 Pods + 1 v2 Pod gives ~5% traffic on a round-robin Service. Replica-ratio is the right tool when you want concrete resource-level rollback (k8s native), simpler ops without a mesh, or when you want HPA to interact cleanly with the canary. In a mesh-using shop, the two compose: Rollouts uses VirtualService analytics templates to gate progression on SLO. See [Part 07 ch.05](../07-delivery/05-progressive-delivery.md).

    </details>

4. **`storefront → catalog` calls are intermittently returning 503 after meshing. `kubectl get peerauthentication` shows `STRICT` mTLS. What three failure modes do you check?**
    <details><summary>Show answer</summary>

    (1) Is `catalog` actually meshed? If a Pod is unmeshed (no sidecar, no ztunnel waypoint), STRICT mTLS in the destination namespace will reject plain-text traffic from it. (2) Are there pre-existing direct connections (long-lived gRPC streams) that pre-date the policy and aren't using mTLS? Cycle the Pods. (3) Is the destination's port not declared in the Service (mesh needs the Service port to route)? Run `istioctl analyze`. The most common cause is (1): a workload Pod in a different namespace without sidecar injection enabled.

    </details>

5. **A teammate adds `labels: {app: storefront}` to a Pod in another namespace and expects the catalog waypoint to let it read `/books`. Using the authorization policy in step 3b, why does the request still fail, and what would have to change for a Pod to be allowed?**
    <details><summary>Show answer</summary>

    The policy names principals, which are SPIFFE identities derived from a ServiceAccount (`cluster.local/ns/bookstore/sa/storefront-sa`), not labels. A Pod that copies the label has a different ServiceAccount and therefore a different identity, and it is outside the `bookstore` namespace besides. The ALLOW policy with no rules denies it by default, and the single allow matches only the storefront principal. To allow the Pod, its identity would have to be added as a principal, which is a deliberate review decision. The control also depends on who may create Pods: anyone who can create Pods in a namespace can run one as any ServiceAccount there, so restrict Pod creation as well. Istio's [AuthorizationPolicy reference](https://istio.io/latest/docs/reference/config/security/authorization-policy/) describes the principal format and the default.

    </details>

6. **Where is the SVID of a workload in ambient mode, and how do you read it?**
    <details><summary>Show answer</summary>

    In the ztunnel on the node where the Pod runs, not in the app Pod. There is
    one Leaf per ServiceAccount. List them with
    `istioctl ztunnel-config certificates <ztunnel-pod>.istio-system`, and add
    `-o json` to get the PEM. The `pem` field is base64 of the PEM text, so
    decode it with `base64 -d` before openssl reads it. The identity is in the
    URI SAN, in the form `spiffe://<trust domain>/ns/<ns>/sa/<sa>`.

    </details>

7. **A certificate shows an empty subject and a URI SAN. Is it broken? What
   does the 24 h window buy you?**
    <details><summary>Show answer</summary>

    No. The SPIFFE X.509-SVID specification does not require a subject and
    requires the URI SAN to be critical when the subject is omitted, so the
    identity belongs in the SAN. A short window limits how long a copied key is
    useful. ztunnel renews the certificate as it approaches expiry (cited:
    Istio's ambient data-plane page). The lab read a 24 h 2 min certificate and
    did not wait for a renewal.

    </details>

## Further reading

The istio.io links in this chapter point at `/latest/`. They were checked on
2026-12-12, when `/latest/` was release 1.32, the release the 2b recording
uses.

- **Rosso et al., _Production Kubernetes_, ch.6, "Service Routing"** (where a
  mesh sits relative to ingress/Service routing and the L7 traffic-management
  concerns) **and ch.10, "Identity"** (workload identity, the SPIFFE/SVID
  model and cloud-IAM bridging: the backbone of the mTLS-identity section).
- **Ibryam & Huß, _Kubernetes Patterns_ 2e, *Service Discovery* (ch.13)**
  for where mesh-mediated discovery/routing fits relative to Services and
  Gateway API as a pattern.
- Official: Istio ambient mesh
  <https://istio.io/latest/docs/ambient/>, Istio security / mTLS &
  PeerAuthentication
  <https://istio.io/latest/docs/concepts/security/>, Linkerd
  <https://linkerd.io/2/overview/>, the **SPIFFE** project
  <https://spiffe.io/docs/latest/spiffe-about/overview/>, and Gateway API for
  Mesh (GAMMA) <https://gateway-api.sigs.k8s.io/mesh/>.
- The sources this chapter cites for its security claims: Istio's supported
  releases <https://istio.io/latest/docs/releases/supported-releases/>, its
  Pod Security admission page
  <https://istio.io/latest/docs/setup/additional-setup/pod-security-admission/>,
  its CNI page <https://istio.io/latest/docs/setup/additional-setup/cni/>,
  the AuthorizationPolicy reference
  <https://istio.io/latest/docs/reference/config/security/authorization-policy/>,
  Kubernetes' Pod Security Standards
  <https://kubernetes.io/docs/concepts/security/pod-security-standards/>, its
  RBAC good practices
  <https://kubernetes.io/docs/concepts/security/rbac-good-practices/>, and the
  feature gates reference
  <https://kubernetes.io/docs/reference/command-line-tools-reference/feature-gates/>.
- Istio pages used by the section 2b lab (steps 9a to 9h):
  [ambient getting started](https://istio.io/latest/docs/ambient/getting-started/),
  [add workloads](https://istio.io/latest/docs/ambient/usage/add-workloads/),
  [troubleshoot ztunnel](https://istio.io/latest/docs/ambient/usage/troubleshoot-ztunnel/),
  [verify mTLS](https://istio.io/latest/docs/ambient/usage/verify-mtls-enabled/),
  [ambient data plane](https://istio.io/latest/docs/ambient/architecture/data-plane/),
  [NetworkPolicy with ambient](https://istio.io/latest/docs/ambient/usage/networkpolicy/),
  [`istioctl ztunnel-config certificate`][istioctl-cert],
  [Plug in CA Certificates](https://istio.io/latest/docs/tasks/security/cert-management/plugin-ca-cert/),
  [`pilot-discovery` reference](https://istio.io/latest/docs/reference/commands/pilot-discovery/),
  [metrics reference](https://istio.io/latest/docs/reference/config/metrics/),
  the [Istio 1.32.1 release](https://github.com/istio/istio/releases/tag/1.32.1),
  and the
  [SPIFFE X.509-SVID specification](https://spiffe.io/docs/latest/spiffe-specs/x509-svid/).
