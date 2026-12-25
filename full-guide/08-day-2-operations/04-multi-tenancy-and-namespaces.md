# 04: Multi-tenancy and namespaces

> The namespace as the **primary tenancy boundary**, and the precise list of
> what it does **not** isolate: nodes, the kernel, cluster-scoped objects, and
> the API server itself. **Soft multi-tenancy** (trusted teams: namespace +
> RBAC + ResourceQuota + LimitRange + NetworkPolicy + PSA; the Bookstore
> namespace *already* demonstrates every one of these, and this chapter ties
> them together and extends to a *second* tenant) versus **hard
> multi-tenancy** (hostile tenants: + node isolation, separate control planes,
> vCluster/Capsule/HNC, or just separate clusters). The **namespace-as-env
> versus namespace-as-tenant** distinction (this guide uses Kustomize overlays
> for *envs* in one `bookstore` ns, and envs are not tenants), and how you'd
> extend to per-team namespaces under an AppProject-per-team; fairness
> (Quota/LimitRange/PriorityClass/preemption, [Part 04](../04-scheduling/03-priority-and-preemption.md)),
> noisy-neighbour, cost attribution ([Part 06
> ch.06](../06-production-readiness/06-capacity-and-cost.md)); and the
> HNC/vCluster/Capsule landscape at the right depth, applied with a worked
> `tenant-acme` namespace carrying its own full guardrail stack.

**Estimated time:** ~45 min read · ~90 min hands-on

**Lab tier:** A (kind). Run the hands-on only against a kind cluster you own.

**Extra recording:** steps 5 to 7 run
`examples/security-lab/labs/08-04-vcluster.sh`, a second script on a kind
cluster built as in [00.07](../00-foundations/07-local-cluster-setup.md). Its
transcript is the second part of
`examples/security-lab/evidence/08-04.txt` (the steps there are 6a to 6g). It
was recorded on a GitHub-hosted runner (4 vCPU, about 16 GiB), and the whole
workflow run, kind set-up included, took about 9 minutes. Everything it
installed came to a 1.60 GiB node container and a 1312 MiB Pod working
set. Three earlier runs failed their checks, for four reasons: Capsule's
chart asked for cert-manager, the first Alertmanager routes matched nothing,
stale alerts lingered until a resend delay was set, and Capsule admitted a
third namespace that was created straight after the first two. Separately,
the virtual cluster's CoreDNS did not start in any earlier run that got that
far; step 5 gives the cause and the one-line fix. Steps 5 to 7 say where
each showed up.

**Prerequisites:** [Part 05 ch.01](../05-security/01-authn-authz-rbac.md) (RBAC at the namespace boundary) · [Part 06 ch.06](../06-production-readiness/06-capacity-and-cost.md) (ResourceQuota and cost attribution per tenant) · [Part 02 ch.06](../02-networking/06-network-policies.md) (NetworkPolicy is the only network tenancy primitive) · [Part 15 ch.10](../15-day-to-day-production-ops/10-incident-response-and-on-call.md) (AlertmanagerConfig, for step 7)

**You'll know after this:**

- articulate exactly what a namespace does and does *not* isolate
- build a soft-multi-tenant stack with namespace + RBAC + Quota + LimitRange +
  NetworkPolicy + PSA
- choose between soft tenancy, hard tenancy and separate clusters by trust model
- distinguish namespace-as-env from namespace-as-tenant cleanly
- add a second tenant to the cluster with full guardrails alongside the
  Bookstore
- say what a vCluster and a Capsule Tenant each isolate, and what each leaks
- route a team's alerts to that team only

<!-- tags: multi-tenancy, security, platform-engineering, day-2 -->

## Why this exists

The Bookstore has, since Part 01, lived in **one namespace** with a
**ResourceQuota + LimitRange** ([Part 01
ch.03](../01-core-workloads/03-resources-and-qos.md)), **RBAC + ServiceAccounts**
([Part 05 ch.01](../05-security/01-authn-authz-rbac.md)), **NetworkPolicies**
([Part 02 ch.06](../02-networking/06-network-policies.md)), and **PSA
`restricted`** ([Part 05 ch.02](../05-security/02-pod-security.md)). Each was
introduced for its own reason. **Together they are exactly the soft-multi-tenancy
control set.** The guide built a tenant-isolation stack without ever calling
it that. This chapter names it, and answers the question every multi-team
cluster eventually forces: *can two teams safely share this cluster, and how
hard is "safely"?*

Two misconceptions make this a required chapter, not an optional one:

1. **"A namespace isolates tenants."** A namespace scopes *names*, *RBAC*,
   *quota*, and (with NetworkPolicy/PSA) *network and pod-security*. It does
   **not** isolate the **kernel** (a container escape on a shared node crosses
   namespaces), the **nodes** (two tenants' Pods can co-tenant a node),
   **cluster-scoped objects** (CRDs, PriorityClasses, the API server, etcd), or
   **the control plane's QPS**. Soft multi-tenancy is "trusted teams, strong
   guardrails"; hostile tenants need *more* than a namespace.
2. **"Environments are tenants."** This guide deploys dev/staging/prod as
   **Kustomize overlays into one `bookstore` namespace** ([Part 07
   ch.02](../07-delivery/02-packaging-kustomize.md)). That is **environment**
   separation of **one** app, not **tenant** separation of **many**.
   Conflating them produces either over-isolated envs or dangerously
   under-isolated tenants. The distinction is structural and this chapter
   draws it.

The reference is *Production Kubernetes* (Multitenancy); the access-control
lens is *Kubernetes Patterns* ch.26.

## Mental model

**A namespace is a soft boundary made real only by the guardrail stack you
attach to it; "how hostile are the tenants?" decides whether soft is enough.**

- **The namespace isolates *names and policy attachment points*, nothing
  physical.** It gives you a scope for RBAC, a target for ResourceQuota/
  LimitRange, a selector for NetworkPolicy, and a label set for PSA. It does
  **not** give you a kernel boundary, a node boundary, or a control-plane
  boundary. Isolation is the *sum of the policies you attach*, not a property
  of the namespace itself.
- **Soft multi-tenancy = trusted teams + the full guardrail stack.** Per-tenant
  **namespace** (the scope) + **RBAC** (who can do what, *here*) +
  **ResourceQuota** (the tenant's total) + **LimitRange** (per-container
  bounds) + **NetworkPolicy** (default-deny + only-intended flows) + **PSA**
  (no privileged pods). The Bookstore namespace already runs **all six**. It
  is a *one-tenant* instance of exactly this pattern.
- **Hard multi-tenancy = you don't trust the tenants, so the namespace isn't
  enough.** Add **node isolation** (taints/affinity or separate node pools so
  tenants don't share a kernel), and/or a **virtual control plane per
  tenant** (vCluster), and/or the bluntest, strongest answer:
  **separate clusters**. A tenant operator (Capsule) automates the namespace
  model on the one shared control plane, so it stays soft. The stronger the
  distrust, the further from "just a namespace" you go, up to "not even the
  same cluster".
- **Env is not tenant.** *Environments* (dev/staging/prod of the **same** app)
  are the **same owner**, isolated for lifecycle and blast radius. Kustomize
  overlays ([Part 07 ch.02](../07-delivery/02-packaging-kustomize.md)) into one
  ns are fine. *Tenants* (different **owners**) are isolated for *security and
  fairness*. They need **separate namespaces**, each with its **own** full
  guardrail stack, scoped by **an AppProject per team** ([Part 07
  ch.04](../07-delivery/04-gitops-argocd.md)).
- **Fairness is multi-layer.** Inside a namespace: **ResourceQuota** caps the
  total, **LimitRange** bounds each container, **PriorityClass/preemption**
  ([Part 04 ch.03](../04-scheduling/03-priority-and-preemption.md)) decide who
  wins under contention. *Above* the namespace: **API Priority & Fairness**
  ([11.03](../11-advanced-production-patterns/03-api-priority-and-fairness.md))
  protects the **apiserver/etcd** from one tenant's request flood. It is a
  noisy neighbour at the *control-plane* layer that quotas don't touch.

The trap to hold: **the namespace is a *trust* boundary, not a *security*
boundary in the kernel sense.** It is strong enough for teams in the same org
(soft); it is *not* a sandbox for code you don't trust. Knowing which regime
you're in is the entire decision, and it dictates everything from node pools
to whether you should be running one cluster at all.

## Threats and controls

Only threats specific to tenancy are listed. Each row names the control this
chapter teaches and where the topic goes deeper.

| Threat | Control taught here | Goes deeper in |
|---|---|---|
| A container escape on a shared node reaches another tenant | None inside a namespace. The chapter names the gap; node isolation and sandboxed runtimes close it | [04.02](../04-scheduling/02-affinity-taints-topology.md) for node isolation; sandboxed runtimes in chapter [05.05](../05-security/05-kernel-isolation.md) |
| A tenant raises its own quota, or takes cluster-wide power | A namespaced Role and RoleBinding, with no verbs on `resourcequotas` or `limitranges` | [05.01](../05-security/01-authn-authz-rbac.md) |
| A noisy tenant starves the others of CPU and memory | ResourceQuota caps the namespace total; LimitRange bounds each container. Step 3 shows a Pod refused over each | [01.03](../01-core-workloads/03-resources-and-qos.md); [04.03](../04-scheduling/03-priority-and-preemption.md) |
| A noisy tenant floods the API server | Not closed here: quota does not count API requests | [11.03](../11-advanced-production-patterns/03-api-priority-and-fairness.md) |
| A tenant reaches another tenant's Pods over the network | Default-deny NetworkPolicy, plus a same-namespace allow. Step 3 shows a request from another namespace dropped | [02.06](../02-networking/06-network-policies.md) |
| A tenant runs a privileged Pod, or uses exec to read a workload's mounts | PSA `restricted`; no `pods/exec` in the tenant Role | [05.02](../05-security/02-pod-security.md); debugging in [08.03](03-troubleshooting-playbook.md) |

## Diagrams

### Diagram A: soft vs hard tenancy, what each layer isolates (Mermaid)

```mermaid
flowchart TB
    subgraph soft["SOFT multi-tenancy (trusted teams): what a namespace + stack DOES isolate"]
      ns["Namespace<br/>(name scope)"]
      rbac["RBAC<br/>(who can act, HERE)"]
      qta["ResourceQuota + LimitRange<br/>(tenant total + per-container)"]
      np["NetworkPolicy<br/>(default-deny + intended flows)"]
      psa["PSA restricted<br/>(no privileged pods)"]
      ns --> rbac --> qta --> np --> psa
      psa -->|"= the Bookstore ns ALREADY"| ok["isolated: names, API actions,<br/>fair share, network, pod-security"]
    end

    subgraph notiso["What a namespace does NOT isolate (the soft limit)"]
      k["Kernel / node<br/>(container escape crosses ns;<br/>tenants co-tenant a node)"]
      cs["Cluster-scoped objects<br/>(CRDs, PriorityClass, API server, etcd)"]
      qps["Control-plane QPS<br/>(one tenant can flood the apiserver)"]
    end

    subgraph hard["HARD multi-tenancy (untrusted): ADD on top"]
      node["Node isolation<br/>(taints/affinity, separate pools)"]
      vc["Virtual/own control plane<br/>(vCluster)"]
      apf["API Priority & Fairness<br/>(per-tenant apiserver fairness)"]
      sep["...or separate CLUSTERS<br/>(the strongest, bluntest boundary)"]
      node --> vc --> apf --> sep
    end

    notiso -->|"these gaps are WHY you need"| hard
```

### Diagram B: namespace-per-team layout with the guardrail stack (ASCII)

```
 ENV vs TENANT, and the per-tenant guardrail stack ─────────────────────────

  THIS GUIDE (env separation of ONE app, same owner):
    cluster
      └── ns: bookstore   ◄── dev/staging/prod = KUSTOMIZE OVERLAYS (P07 ch.02)
            stack: [Quota][LimitRange][RBAC][NetworkPolicy][PSA restricted]
          (envs are NOT tenants: same team, isolated for lifecycle only)

  REAL MULTI-TENANT (tenant separation of MANY owners, extend to this):
    cluster
      ├── ns: tenant-acme     team=acme    AppProject: acme   (P07 ch.04)
      │     [Quota acme][LimitRange][RBAC→acme-team][NetPol deny+dns][PSA]
      ├── ns: tenant-globex   team=globex  AppProject: globex
      │     [Quota globex][LimitRange][RBAC→globex-team][NetPol deny+dns][PSA]
      └── ns: tenant-…        …            …
            ▲ EACH tenant: its OWN full guardrail set + its OWN AppProject
            ▲ cross-tenant traffic: default-DENY (NetworkPolicy)
            ▲ cross-tenant API: scoped by per-team RBAC + AppProject
            ▲ STILL shared (the soft limit): nodes/kernel, etcd, the apiserver
              → if tenants are HOSTILE: + node pools / vCluster / SEPARATE
                clusters (the further right, the stronger the distrust)
```

## Hands-on with the Bookstore

**Assumed working directory: the guide repo root (`full-guide/`).** This
chapter adds [`examples/bookstore/operators/second-tenant.yaml`](../examples/bookstore/operators/second-tenant.yaml)
(a pod-free `tenant-acme` namespace + its full guardrail stack). It does
**not** modify the `bookstore` namespace or any canonical manifest. The
existing stack is *demonstrated*, and the second tenant is purely additive.

The output blocks in this section were captured on a lab cluster with a
different name, and its namespaces carried a lab prefix. So no block shows a
namespace name. The commands print the names you will use.

**Start here directly.** From the repository root, `make lab-start CH=08.04`
brings a local kind cluster to step 1, with step 0 done
([how it works](../examples/labs/README.md)). It covers steps 1 to 3.

### 0. Prerequisites: fresh cluster + images + the Bookstore (self-bootstrapping)

```sh
kind delete cluster --name bookstore 2>/dev/null || true
kind create cluster --name bookstore
cd examples/bookstore/app
for s in catalog orders payments-worker storefront; do docker build -t bookstore/$s:dev ./$s; done
cd ../../..
for s in catalog orders payments-worker storefront; do kind load docker-image bookstore/$s:dev --name bookstore; done
```

```sh
kubectl apply -f examples/bookstore/raw-manifests/00-namespace.yaml
kubectl apply -f examples/bookstore/raw-manifests/05-serviceaccounts-rbac.yaml
kubectl apply -f examples/bookstore/raw-manifests/15-catalog-config.yaml
kubectl apply -f examples/bookstore/raw-manifests/16-db-credentials.yaml
kubectl apply -f examples/bookstore/raw-manifests/35-priorityclasses.yaml
kubectl apply -f examples/bookstore/raw-manifests/12-redis.yaml
kubectl apply -f examples/bookstore/raw-manifests/13-rabbitmq.yaml
kubectl apply -f examples/bookstore/raw-manifests/20-postgres-statefulset.yaml
kubectl apply -f examples/bookstore/raw-manifests/40-services.yaml
kubectl apply -f examples/bookstore/raw-manifests/10-catalog-deploy.yaml
kubectl apply -f examples/bookstore/raw-manifests/11-storefront-deploy.yaml
kubectl apply -f examples/bookstore/raw-manifests/14-orders-deploy.yaml
kubectl apply -f examples/bookstore/raw-manifests/19-payments-worker-deploy.yaml
kubectl apply -f examples/bookstore/raw-manifests/21-db-migrate-job.yaml
kubectl apply -f examples/bookstore/raw-manifests/60-networkpolicy.yaml
# the migration Job must COMPLETE (creates the `books` schema) before catalog/
# orders become Ready; otherwise they CrashLoop and the wait below times out:
kubectl wait --for=condition=complete job/db-migrate -n bookstore --timeout=120s
kubectl wait --for=condition=available deploy --all -n bookstore --timeout=180s
```

> **Self-bootstrapping note.** After any `kind delete && kind create`
> re-`kind load` the four images and re-run this chain.

### 1. The Bookstore namespace IS a soft-multi-tenancy instance: see the stack

Every guardrail is already there. Multi-tenancy is just *recognising the
pattern* and *replicating it per tenant*:

```sh
# Fairness: the tenant's total and the per-container bounds (Part 01 ch.03).
kubectl get resourcequota,limitrange -n bookstore
#   bookstore-quota: requests.cpu 2 / memory 2Gi / pods 30 (the ns CAP)
#   bookstore-limits: per-Container default/min/max (per-workload)
```

The lab captured the output below right after it applied the guardrail
objects, without the Bookstore workloads, so usage reads zero:

<!-- gate: output -->
```
NAME                            REQUEST                                                 LIMIT                                   AGE
resourcequota/bookstore-quota   pods: 0/30, requests.cpu: 0/2, requests.memory: 0/2Gi   limits.cpu: 0/4, limits.memory: 0/4Gi   1s

NAME                          CREATED AT
limitrange/bookstore-limits   2026-10-31T07:29:57Z
```

```sh
# Identity: eight dedicated ServiceAccounts. Nothing runs as `default`.
kubectl get serviceaccounts -n bookstore
```

<!-- gate: output -->
```
NAME                 AGE
catalog-sa           1s
# ...
default              1s
```

The `default` row is the ServiceAccount every namespace gets. Every Bookstore
workload sets its own `serviceAccountName`, so none runs as `default`.

```sh
# Network: default-deny plus only the intended flows (Part 02 ch.06).
kubectl get networkpolicy -n bookstore
kubectl get networkpolicy default-deny-all -n bookstore -o jsonpath='{.spec.policyTypes}'; echo

# Pod security: the hard gate (Part 05 ch.02).
kubectl get ns bookstore -o jsonpath='{.metadata.labels.pod-security\.kubernetes\.io/enforce}'; echo
```

<!-- gate: output -->
```
NAME                           POD-SELECTOR                                 AGE
# ...
allow-dns-egress               <none>                                       1s
# ...
default-deny-all               <none>                                       1s
# ...
["Ingress","Egress"]
# ...
restricted
```

`restricted` is the label the Bookstore namespace carries as
`pod-security.kubernetes.io/enforce`. Admission refuses any privileged Pod in
that namespace.

That is the **complete soft-multi-tenancy control set**, already running for
one tenant. Multi-tenancy is making it *per tenant*.

### 2. Add a second tenant (the worked example, with its own full stack)

`second-tenant.yaml` is `tenant-acme` with **its own** Quota, LimitRange,
RBAC, NetworkPolicies, and PSA labels, independent of `bookstore`:

```sh
# It is pod-free: no Pod for PSA to judge, and no CRD to install first.
kubectl apply --dry-run=client -f examples/bookstore/operators/second-tenant.yaml

kubectl apply -f examples/bookstore/operators/second-tenant.yaml
kubectl get ns tenant-acme -o jsonpath='{.metadata.labels.tenant}'; echo
kubectl describe resourcequota,limitrange -n tenant-acme    # acme's OWN caps
```

<!-- gate: output -->
```
acme
```

### 3. Prove the isolation the stack actually gives (and its limits)

Each check prints `yes` or `no`. The answers came back in the order the
commands are listed here:

```sh
# (a) RBAC: acme's identity can deploy in its own namespace, not in bookstore.
#     The Role is NAMESPACED, so it does not cross.
kubectl auth can-i create deployments \
  --as=system:serviceaccount:tenant-acme:acme-deployer -n tenant-acme    # yes
kubectl auth can-i create deployments \
  --as=system:serviceaccount:tenant-acme:acme-deployer -n bookstore      # no

# (b) Tenants cannot mint their own quota: capacity is platform-managed (the
#     same stance as the Bookstore AppProject's blacklist, Part 07 ch.04).
kubectl auth can-i create resourcequota \
  --as=system:serviceaccount:tenant-acme:acme-deployer -n tenant-acme    # no

# (c) Tenants cannot rewrite their own network rules, and they cannot exec into
#     a Pod. Logs stay readable. The Role grants `get` on pods/log only.
kubectl auth can-i create networkpolicies \
  --as=system:serviceaccount:tenant-acme:acme-deployer -n tenant-acme    # no
kubectl auth can-i create pods --subresource=exec \
  --as=system:serviceaccount:tenant-acme:acme-deployer -n tenant-acme    # no
kubectl auth can-i get pods --subresource=log \
  --as=system:serviceaccount:tenant-acme:acme-deployer -n tenant-acme    # yes

# (d) Secrets in another namespace stay out of reach.
kubectl auth can-i get secrets \
  --as=system:serviceaccount:tenant-acme:acme-deployer -n bookstore      # no
```

<!-- gate: output -->
```
yes
# ...
no
# ...
no
# ...
no
# ...
no
# ...
yes
# ...
no
```

Quota isolation follows from the same rule: ResourceQuota is counted per
namespace, so tenant-acme exhausting its own total does not change
bookstore's. The [Kubernetes resource quota
page](https://kubernetes.io/docs/concepts/policy/resource-quotas/) states
this. The next three checks show the quota, the LimitRange and the network
refusing a request.

**A tenant at its quota.** Save this Pod as `acme-hog.yaml`. It runs in
tenant-acme under the tenant's ServiceAccount, carries the full baseline, and
requests the whole 1Gi of memory that the tenant's quota allows:

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: acme-hog
  namespace: tenant-acme
spec:
  serviceAccountName: acme-deployer
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 65532
    runAsGroup: 65532
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: app
      image: busybox:1.36@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662
      command: ["sh", "-c", "echo ok > /tmp/index.html && exec httpd -f -p 8080 -h /tmp"]
      ports:
        - containerPort: 8080
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
      resources:
        requests: {cpu: 50m, memory: 1Gi}
        limits: {cpu: 250m, memory: 1Gi}
      volumeMounts:
        - name: tmp
          mountPath: /tmp
  volumes:
    - name: tmp
      emptyDir: {}
```

```sh
kubectl apply -f acme-hog.yaml
kubectl wait --for=condition=Ready pod/acme-hog -n tenant-acme --timeout=180s
kubectl get resourcequota tenant-acme-quota -n tenant-acme
```

The quota now reads `requests.memory: 1Gi/1Gi`:

<!-- gate: output -->
```
pod/acme-hog created
# ...
pod/acme-hog condition met
# ...
NAME                REQUEST                                                                                                                                   LIMIT                                        AGE
tenant-acme-quota   configmaps: 1/20, persistentvolumeclaims: 0/5, pods: 1/15, requests.cpu: 50m/1, requests.memory: 1Gi/1Gi, secrets: 0/20, services: 0/10   limits.cpu: 250m/2, limits.memory: 1Gi/2Gi   5s
```

**Deliberate failures.** Two more Pods, each a copy of `acme-hog.yaml` with one
change, ask for more than the tenant may have. The first requests 512Mi on top
of the 1Gi already used. The second keeps a small request but sets a 2Gi
limit, above the LimitRange's 1Gi maximum for one container:

```sh
sed -e 's/acme-hog/acme-second/' -e 's/memory: 1Gi/memory: 512Mi/g' \
  acme-hog.yaml > acme-second.yaml
sed -e 's/acme-hog/acme-big/' \
  -e 's/requests: {cpu: 50m, memory: 1Gi}/requests: {cpu: 50m, memory: 64Mi}/' \
  -e 's/limits: {cpu: 250m, memory: 1Gi}/limits: {cpu: 250m, memory: 2Gi}/' \
  acme-hog.yaml > acme-big.yaml
kubectl apply -f acme-second.yaml
kubectl apply -f acme-big.yaml
```

<!-- gate: output -->
```
Error from server (Forbidden): error when creating "acme-second.yaml": pods "acme-second" is forbidden: exceeded quota: tenant-acme-quota, requested: requests.memory=512Mi, used: requests.memory=1Gi, limited: requests.memory=1Gi
# ...
Error from server (Forbidden): error when creating "acme-big.yaml": pods "acme-big" is forbidden: maximum memory usage per Container is 1Gi, but limit is 2Gi
```

Admission refused both at the API server, and neither Pod exists. The first
error comes from the ResourceQuota (the namespace total) and the second from
the LimitRange (the per-container bound). That is the control for a noisy
tenant: it can fill its own quota and no more, and `bookstore`'s quota is a
separate object.

**A request from another namespace.** tenant-acme's NetworkPolicies are
default-deny plus `allow-same-namespace-only`. To test them, send a request
from outside the tenant. Save this file as `probe.yaml`. It holds a plain
namespace with no NetworkPolicy of its own, a `probe` Pod that makes the
request, and a `peer` Pod in the same namespace that answers it, as a control:

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: probe
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
---
apiVersion: v1
kind: Pod
metadata:
  name: probe
  namespace: probe
spec:
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 65532
    runAsGroup: 65532
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: app
      image: busybox:1.36@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662
      command: ["sleep", "600"]
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
      resources:
        requests: {cpu: 10m, memory: 16Mi}
        limits: {memory: 64Mi}
---
apiVersion: v1
kind: Pod
metadata:
  name: peer
  namespace: probe
spec:
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 65532
    runAsGroup: 65532
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: app
      image: busybox:1.36@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662
      command: ["sh", "-c", "echo ok > /tmp/index.html && exec httpd -f -p 8080 -h /tmp"]
      ports:
        - containerPort: 8080
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
      resources:
        requests: {cpu: 10m, memory: 16Mi}
        limits: {memory: 64Mi}
      volumeMounts:
        - name: tmp
          mountPath: /tmp
  volumes:
    - name: tmp
      emptyDir: {}
```

```sh
kubectl apply -f probe.yaml
kubectl wait --for=condition=Ready pod/probe pod/peer -n probe --timeout=180s
PEER_IP=$(kubectl get pod peer -n probe -o jsonpath='{.status.podIP}')
ACME_IP=$(kubectl get pod acme-hog -n tenant-acme -o jsonpath='{.status.podIP}')

# Control: a Pod in the probe's own namespace answers.
kubectl exec -n probe probe -- wget -T 5 -qO- http://$PEER_IP:8080/; echo "exit status: $?"
```

<!-- gate: output -->
```
ok
exit status: 0
```

Now the **deliberate action**: the same request, sent to `acme-hog` in
tenant-acme. That Pod runs the same image and command as `peer`:

```sh
kubectl exec -n probe probe -- wget -T 5 -qO- http://$ACME_IP:8080/; echo "exit status: $?"
```

<!-- gate: output -->
```
wget: download timed out
command terminated with exit code 1
exit status: 1
```

The request times out. A server that was not listening would refuse the
connection at once, so the silence points at the NetworkPolicy dropping the
packets. The control shows that the probe can reach a server in its own
namespace. The run did not query `acme-hog` from inside tenant-acme, so it
did not show that Pod answering an allowed client. The lab ran this on the
[00.07](../00-foundations/07-local-cluster-setup.md) cluster, whose CNI
enforces NetworkPolicy. A cluster whose CNI ignores policy would answer
`ok`, so run this check on yours before you rely on the policy ([Part 02
ch.06](../02-networking/06-network-policies.md)).

**Deliberate failure.** The next request asks for a privileged container. It
is refused, and the error names each rule the Pod breaks. The image is never
pulled, because admission refuses the request first:

```sh
kubectl run escape-probe -n tenant-acme --image=bookstore/catalog:dev \
  --restart=Never --privileged --dry-run=server
```

<!-- gate: output -->
```
Error from server (Forbidden): pods "escape-probe" is forbidden: violates PodSecurity "restricted:latest": privileged (container "escape-probe" must not set securityContext.privileged=true), allowPrivilegeEscalation != false (container "escape-probe" must set securityContext.allowPrivilegeEscalation=false), unrestricted capabilities (container "escape-probe" must set securityContext.capabilities.drop=["ALL"]), runAsNonRoot != true (pod or container "escape-probe" must set securityContext.runAsNonRoot=true), seccompProfile (pod or container "escape-probe" must set securityContext.seccompProfile.type to "RuntimeDefault" or "Localhost")
```

**The soft limit.** The checks above cannot show these:

```sh
# (e) THE SOFT LIMIT: what the namespace does NOT isolate.
kubectl get nodes
#   Both bookstore and tenant-acme Pods can schedule onto the SAME node, so
#   they SHARE a kernel and node resources. CRDs, PriorityClasses and the
#   apiserver are cluster-scoped and SHARED. For HOSTILE tenants this is
#   insufficient: add node isolation (taints/pools, Part 04 ch.02), a virtual
#   control plane (vCluster), or SEPARATE CLUSTERS. See How it works.
```

**Check your work.** From the repository root, `make lab-check CH=08.04` tells
you which points of this lab are done and which are not yet. It covers steps 1
to 3, as far as they leave something in the cluster: the tenant, the Pod that
fills its quota, and who can reach that Pod. It does not repeat the `auth
can-i` questions. Run it before the clean-up, which follows step 7.

### 4. How envs differ from tenants (the structural point, made concrete)

```sh
# This guide's dev/staging/prod are OVERLAYS of ONE app into ONE ns: SAME
# owner, isolated only for lifecycle (Part 07 ch.02).
kubectl kustomize examples/bookstore/kustomize/overlays/dev  | grep -m1 'namespace:'
kubectl kustomize examples/bookstore/kustomize/overlays/prod | grep -m1 'namespace:'
```

<!-- gate: output -->
```
  namespace: bookstore
# ...
  namespace: bookstore
```

Both overlays render into `bookstore`. Envs are not separate tenants.

A real TENANT (tenant-acme) is a SEPARATE namespace with its OWN guardrail
stack and (in production) its OWN AppProject scoping its repo and destinations
([Part 07 ch.04](../07-delivery/04-gitops-argocd.md)). Extending the Bookstore
to multi-tenant means repeating `second-tenant.yaml` per team and adding one
AppProject per team, not adding more overlays.

Steps 5 to 7 are not Bookstore steps. They run their own script,
`examples/security-lab/labs/08-04-vcluster.sh`, and they need no Bookstore.
The script refuses to run on a context that is not kind, and where the
Capsule or Prometheus Operator CRDs already exist. The namespaces are named
`p08-04-*`, and the commands below keep those names. Every Pod the lab starts
itself carries the baseline from [01.01](../01-core-workloads/01-pods.md);
the Pods of the three projects run in namespaces that enforce `restricted`,
with the chart's security values set where the chart has them. The script
removes what it made when it exits. It pins every chart, bundle and image,
and checks each chart and the bundle against the digest its project
publishes:

```sh
VC_CHART=0.38.0
VC_CHART_SHA256=01bb304b1aa201971a53c117d78ba709811e7388d2dca2b87a2d24f131045bc7
CAP_CHART=0.15.2
CAP_CHART_SHA256=df9c4b2eb90909851d38c861520384f236bbe240195b9f478785398809ae7a22
PO_VER=v0.95.2
PO_SHA256=4bc269572c7b0a6849a6933eef2843bf2a0eaa6e55eb5d7b185efe1d2dc44335
ALICE='--as=alice --as-group=projectcapsule.dev'
BOB='--as=bob --as-group=projectcapsule.dev'
# The pause image (3.10.1), which the lab's own Pods run.
PAUSE=registry.k8s.io/pause@sha256:278fb9dbcca9518083ad1e11276933a2e96f23de604a3a08cc3c80002767d24c
```

### 5. A virtual cluster per team

Transcript steps 6a and 6b.

A virtual cluster is a Kubernetes control plane that runs as a Pod in a
namespace of the host. The team gets its own API server, its own CRDs and
cluster-admin inside it, and the host still runs the team's Pods. Check what
the chart asks for before a team gets one. The lab pulls the chart, checks
it, makes a namespace that enforces `restricted`, and asks the server to
check the chart's default Pods. A server dry run stores nothing. This step is
a deliberate failure:

```sh
helm pull vcluster --repo https://charts.loft.sh --version "$VC_CHART" --destination .
echo "$VC_CHART_SHA256  vcluster-$VC_CHART.tgz" | sha256sum -c -
kubectl create namespace p08-04-vc-a
kubectl label namespace p08-04-vc-a pod-security.kubernetes.io/enforce=restricted pod-security.kubernetes.io/audit=restricted pod-security.kubernetes.io/warn=restricted
helm template team-a vcluster-$VC_CHART.tgz --namespace p08-04-vc-a | kubectl apply --dry-run=server -n p08-04-vc-a -f - 2>&1 | grep -E 'Warning|Error' | fold -s -w 150
```

<!-- gate: output -->
```
vcluster-0.38.0.tgz: OK
# ...
namespace/p08-04-vc-a created
namespace/p08-04-vc-a labeled
# ...
Warning: would violate PodSecurity "restricted:latest": allowPrivilegeEscalation != false (container "kubernetes" must set 
securityContext.allowPrivilegeEscalation=false), unrestricted capabilities (containers "kubernetes", "syncer" must set 
securityContext.capabilities.drop=["ALL"]), runAsNonRoot != true (pod or containers "kubernetes", "syncer" must set 
securityContext.runAsNonRoot=true), runAsUser=0 (container "syncer" must not set runAsUser=0), seccompProfile (pod or containers "kubernetes", 
"syncer" must set securityContext.seccompProfile.type to "RuntimeDefault" or "Localhost")
```

The warning names what the default control plane lacks. Neither container
drops capabilities, sets `runAsNonRoot` or sets a seccomp profile, the
`kubernetes` container (the API server) does not set
`allowPrivilegeEscalation: false`, and the `syncer` runs as UID 0, which is
the chart's default. Pod Security warns on a Deployment's template and
enforces on the Pods it creates, so the defaults would stop at admission in
this namespace ([05.02](../05-security/02-pod-security.md)). The lab installs
these values instead:

```yaml
# vc-values.yaml
controlPlane:
  distro:
    k8s:
      enabled: true
      image:
        tag: "v1.36.6@sha256:967b956bd407adcacc5e6323bb20346c58e190d8a292cc63dea7cef60b5e9cbc"
      securityContext: &container
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        runAsNonRoot: true
        runAsUser: 12345
        runAsGroup: 12345
        capabilities: {drop: ["ALL"]}
  statefulSet:
    image:
      repository: loft-sh/vcluster-oss
      tag: "0.38.0@sha256:d8214360f7c1c62eabce0f15ca39d5a701b95bfb82b4a4bc0e9233f591e7f3d4"
    resources:
      requests: {cpu: 100m, memory: 256Mi, ephemeral-storage: 256Mi}
      limits: {memory: 1Gi, ephemeral-storage: 2Gi}
    security:
      podSecurityContext: &pod
        runAsNonRoot: true
        runAsUser: 12345
        runAsGroup: 12345
        fsGroup: 12345
        seccompProfile: {type: RuntimeDefault}
      containerSecurityContext: *container
    persistence:
      volumeClaim: {enabled: false}
  coredns:
    deployment:
      image: "registry.k8s.io/coredns/coredns:v1.14.2@sha256:e7e6440cfd1e919280958f5b5a6ab2b184d385bba774c12ad2a9e1e4183f90d9"
    security:
      podSecurityContext: *pod
      containerSecurityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        runAsNonRoot: true
        runAsUser: 12345
        runAsGroup: 12345
        capabilities: {drop: ["ALL"], add: ["NET_BIND_SERVICE"]}
policies:
  podSecurityStandard: restricted
  resourceQuota:
    enabled: true
    quota: {count/pods: 5}
  limitRange: {enabled: true}
telemetry: {enabled: false}
```

- **The images.** The chart defaults to the `vcluster-pro` image. The lab
  uses the OSS image, and pins it and the Kubernetes image of the virtual
  control plane by digest.
- **The security contexts.** UID 12345, a read-only root file system, no
  capabilities and the `RuntimeDefault` seccomp profile, the baseline of
  [01.01](../01-core-workloads/01-pods.md). The same two contexts go on
  CoreDNS, with one difference: CoreDNS adds `NET_BIND_SERVICE` back, as
  explained after the install.
- **`podSecurityStandard: restricted`.** vCluster enforces no Pod Security
  Standard unless this is set. With it set, the virtual cluster's own API
  server refuses a privileged Pod, as the lab shows below.
- **`resourceQuota` and `limitRange`.** They create a ResourceQuota and a
  LimitRange in the host namespace. Setting one enables the other. The quota
  caps the namespace at 5 Pods, which the lab uses on purpose below.
- **`telemetry: {enabled: false}`.** The chart sends telemetry by default.
- **No volume claim.** The lab turns persistence off, which makes the control
  plane a Deployment. It is a lab choice, and the lab did not test a restart.

The install, then the virtual cluster's kubeconfig. The lab reads it from the
host Secret and points it at a port-forward. Then it lists the Pods of the
host namespace and the Deployment and Service in the virtual `kube-system`:

```sh
helm install team-a vcluster-$VC_CHART.tgz --namespace p08-04-vc-a -f vc-values.yaml --wait --timeout 5m
kubectl -n p08-04-vc-a port-forward svc/team-a 18443:443 &
kubectl -n p08-04-vc-a get secret vc-team-a -o jsonpath='{.data.config}' | base64 -d > vc-a.kubeconfig
kubectl --kubeconfig vc-a.kubeconfig config set-cluster "$(kubectl --kubeconfig vc-a.kubeconfig config view -o jsonpath='{.clusters[0].name}')" --server=https://localhost:18443
export VC=vc-a.kubeconfig
kubectl -n p08-04-vc-a get pods
kubectl --kubeconfig "$VC" -n kube-system get deployment,service
```

<!-- gate: output -->
```
NAME: team-a
# ...
STATUS: deployed
# ...
NAME                                              READY   STATUS    RESTARTS   AGE
coredns-7686445d6f-b976z-x-kube-system-x-team-a   1/1     Running   0          5s
team-a-5cc9c765ff-r5ff5                           1/1     Running   0          29s
NAME                      READY   UP-TO-DATE   AVAILABLE   AGE
deployment.apps/coredns   1/1     1            1           8s
# ...
service/kube-dns   ClusterIP   10.96.37.82   <none>        53/UDP,53/TCP,9153/TCP   5s
```

The second Pod is the virtual cluster's CoreDNS, as the host sees it: the
name carries the virtual namespace and the virtual cluster
(`-x-kube-system-x-team-a`). It runs, and it did not at first. In the earlier
runs it had the same container context as the control plane, with every
capability dropped, and it exited with `exec /coredns: operation not
permitted`. The cause is a file capability on the `/coredns` binary, which
needs `NET_BIND_SERVICE` to listen on port 53. `drop: ["ALL"]` removes that
capability from the process's bounding set, and the kernel refuses to
execute the file. The restricted profile is not the cause.

A `docker run` of the pinned image, outside the recording, shows the cause in
one line. With `--cap-drop ALL --security-opt no-new-privileges --user
12345:12345 --read-only` it printed `exec /coredns: operation not
permitted`, the same text as the Pod. The same flags plus `--cap-add
NET_BIND_SERVICE` printed `CoreDNS-1.14.2`. The `restricted` profile allows
exactly this: containers must drop `ALL` and may add back only
`NET_BIND_SERVICE` ([Pod Security Standards][pss]). So the CoreDNS container
needs one capability added. It does not need `allowPrivilegeEscalation`, and
the host namespace and the virtual cluster both stay at `restricted`. That is
the `add` line in the values above.

What is virtual comes first. Inside, the team holds cluster-admin, and it
can add a CRD and a namespace that the host never sees. The lab creates both
in the virtual cluster, then looks for them on the host:

```yaml
# widgets-crd.yaml
apiVersion: apiextensions.k8s.io/v1
kind: CustomResourceDefinition
metadata:
  name: widgets.example.com
spec:
  group: example.com
  scope: Namespaced
  names: {plural: widgets, singular: widget, kind: Widget}
  versions:
    - name: v1
      served: true
      storage: true
      schema:
        openAPIV3Schema: {type: object, x-kubernetes-preserve-unknown-fields: true}
```

```sh
kubectl --kubeconfig "$VC" auth can-i '*' '*'
kubectl --kubeconfig "$VC" apply -f widgets-crd.yaml
kubectl --kubeconfig "$VC" create namespace team-a-prod
kubectl --kubeconfig "$VC" get crd widgets.example.com -o name
kubectl get crd widgets.example.com -o name
kubectl get namespace team-a-prod -o name
```

<!-- gate: output -->
```
yes
# ...
customresourcedefinition.apiextensions.k8s.io/widgets.example.com
Error from server (NotFound): customresourcedefinitions.apiextensions.k8s.io "widgets.example.com" not found
Error from server (NotFound): namespaces "team-a-prod" not found
```

The NotFound pair is the point. The host has neither object.

What leaks is the rest of the picture. The lab runs a Deployment of two
Pods, `web`, in the virtual namespace `demo`. The Pods carry the baseline.
They call no API, so they mount no token and need no ServiceAccount of their
own.

```yaml
# web.yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: web
spec:
  replicas: 2
  selector:
    matchLabels: {app: web}
  template:
    metadata:
      labels: {app: web}
    spec:
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65535
        runAsGroup: 65535
        seccompProfile: {type: RuntimeDefault}
      containers:
        - name: app
          image: registry.k8s.io/pause@sha256:278fb9dbcca9518083ad1e11276933a2e96f23de604a3a08cc3c80002767d24c # pause:3.10.1
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: ["ALL"]}
          resources:
            requests: {cpu: 10m, memory: 32Mi}
            limits: {memory: 64Mi}
```

```sh
kubectl --kubeconfig "$VC" create namespace demo
kubectl --kubeconfig "$VC" apply -n demo -f web.yaml
kubectl --kubeconfig "$VC" -n demo rollout status deploy/web --timeout=180s
kubectl -n p08-04-vc-a get pods -o custom-columns=POD:.metadata.name,NODE:.spec.nodeName
kubectl --kubeconfig "$VC" get nodes -o name
```

<!-- gate: output -->
```
POD                                               NODE
coredns-7686445d6f-b976z-x-kube-system-x-team-a   bookstore-control-plane
team-a-5cc9c765ff-r5ff5                           bookstore-control-plane
web-85594f6cc6-b986c-x-demo-x-team-a              bookstore-control-plane
web-85594f6cc6-j6dtq-x-demo-x-team-a              bookstore-control-plane
# ...
node/bookstore-control-plane
```

- The virtual Pods are Pods of the host namespace, under translated names
  such as `web-85594f6cc6-b986c-x-demo-x-team-a`.
- They run on the host's node, and the virtual cluster reports that node
  under its host name.
- The host's ResourceQuota counts them, and the control plane and the virtual
  CoreDNS are two of the Pods it counts. The lab scales `web` to five
  replicas against the quota of five Pods, and two replicas stay Pending:

```sh
kubectl --kubeconfig "$VC" -n demo scale deploy/web --replicas=5
sleep 40
kubectl --kubeconfig "$VC" -n demo get pods --no-headers | awk '{print $3}' | sort | uniq -c
kubectl -n p08-04-vc-a get resourcequota vc-team-a -o json | jq -r '"host quota, Pods used/hard: \(.status.used["count/pods"])/\(.status.hard["count/pods"])"'
```

<!-- gate: output -->
```
deployment.apps/web scaled
      2 Pending
      3 Running
host quota, Pods used/hard: 5/5
```

- The virtual API server refuses a privileged Pod, under the `restricted`
  standard that the values set. This step is a deliberate failure:

```sh
kubectl --kubeconfig "$VC" -n demo run escape-probe --image="$PAUSE" --privileged --restart=Never
```

<!-- gate: output -->
```
Error from server (Forbidden): pods "escape-probe" is forbidden: violates PodSecurity "restricted:latest": privileged (container "escape-probe" must not set securityContext.privileged=true), allowPrivilegeEscalation != false (container "escape-probe" must set securityContext.allowPrivilegeEscalation=false), unrestricted capabilities (container "escape-probe" must set securityContext.capabilities.drop=["ALL"]), runAsNonRoot != true (pod or container "escape-probe" must set securityContext.runAsNonRoot=true), seccompProfile (pod or container "escape-probe" must set securityContext.seccompProfile.type to "RuntimeDefault" or "Localhost")
```

DNS works inside the virtual cluster, from the virtual CoreDNS. The lab makes
a Service in the virtual cluster and looks it up from a Pod made there. The
Pod runs busybox 1.37.0 by digest, only for its `nslookup`, under the same
restricted context as the others:

```yaml
# dns-probe.yaml
apiVersion: v1
kind: Pod
metadata:
  name: dns-probe
spec:
  restartPolicy: Never
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 65535
    runAsGroup: 65535
    seccompProfile: {type: RuntimeDefault}
  containers:
    - name: probe
      image: docker.io/library/busybox@sha256:5b0da975d434fb4475a57a353c505122dffbe8b066b7414a3a4391e20bc41028 # busybox:1.37.0
      command: ["sh", "-c", "nslookup web.demo.svc.cluster.local; nslookup kubernetes.default.svc.cluster.local"]
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities: {drop: ["ALL"]}
      resources:
        requests: {cpu: 10m, memory: 16Mi}
        limits: {memory: 32Mi}
```

```sh
kubectl --kubeconfig "$VC" -n demo create service clusterip web --tcp=80:8080
kubectl --kubeconfig "$VC" -n demo apply -f dns-probe.yaml
kubectl --kubeconfig "$VC" -n demo wait --for=jsonpath='{.status.phase}'=Succeeded pod/dns-probe --timeout=180s
kubectl --kubeconfig "$VC" -n demo logs dns-probe
kubectl --kubeconfig "$VC" -n demo get service web -o jsonpath='virtual Service web, ClusterIP {.spec.clusterIP}{"\n"}'
```

<!-- gate: output -->
```
service/web created
pod/dns-probe created
pod/dns-probe condition met
Server:     10.96.37.82
Address:    10.96.37.82:53


Name:   web.demo.svc.cluster.local
Address: 10.96.242.144

Server:     10.96.37.82
Address:    10.96.37.82:53


Name:   kubernetes.default.svc.cluster.local
Address: 10.96.138.177

virtual Service web, ClusterIP 10.96.242.144
```

The resolver the Pod used, `10.96.37.82`, is the ClusterIP of the virtual
`kube-dns` Service shown above. It answered for `web.demo.svc.cluster.local`,
a Service that exists only in the virtual cluster, with that Service's
virtual ClusterIP, and for `kubernetes.default.svc.cluster.local`. The lab
did not query the host's DNS for these names.

The host namespace of the virtual cluster, the control plane and CoreDNS
together, held 354 MiB of working set at this point, 357 MiB with Capsule
installed, and 340 MiB at the end of the run (step 7). They are Pods on the
shared node like any other.

The Pod network is the host's too. In the 0.38.0 chart,
`policies.networkPolicy.enabled` is `false` by default, so the Pods of two
virtual clusters can reach each other unless a host NetworkPolicy or that
option stops it. The lab did not test this.

A virtual control plane separates the API and the CRDs. It does not separate
the kernel, the node or the Pod network. The vCluster page on shared-nodes
hardening says that tenants share the kernel, the kubelet, the node file
system and the scheduler, and it recommends private nodes for untrusted
tenants ([shared-nodes hardening][vc-shared]). The lab used one kind node, so
it could not show a private node.

### 6. Capsule, the namespace model run by an operator

Transcript steps 6c and 6d.

Capsule is an operator on the one shared control plane. It turns a `Tenant`
into namespaces, quota and policy for an owner. Install notes:

- The chart is checked with `sha256sum` against its published digest, and
  the manager image and the hook Job image are pinned by digest.
- The chart's default asks for cert-manager, and without cert-manager the
  install fails (the first run). The lab sets
  `certManager.generateCertificates: false`, `tls.create: true` and
  `tls.enableController: true`, so Capsule makes its own certificates.
- `manager.securityContext` is empty by default, so the lab sets the
  container context to the baseline. The controller used 47 MiB at the end.

```sh
kubectl create namespace p08-04-capsule-system
kubectl label namespace p08-04-capsule-system pod-security.kubernetes.io/enforce=restricted pod-security.kubernetes.io/audit=restricted pod-security.kubernetes.io/warn=restricted
helm pull capsule --repo https://projectcapsule.github.io/charts --version "$CAP_CHART" --destination .
echo "$CAP_CHART_SHA256  capsule-$CAP_CHART.tgz" | sha256sum -c -
```

<!-- gate: output -->
```
capsule-0.15.2.tgz: OK
```

```yaml
# cap-values.yaml
manager:
  image:
    tag: "v0.15.2@sha256:dea92877d23f56e48190f8cb078586cabdbdbe6c4886d14f1593d0035ef5ef44"
  resources:
    requests: {cpu: 50m, memory: 64Mi}
    limits: {memory: 256Mi}
  securityContext:
    allowPrivilegeEscalation: false
    readOnlyRootFilesystem: true
    runAsNonRoot: true
    capabilities: {drop: ["ALL"]}
certManager: {generateCertificates: false}
tls: {create: true, enableController: true}
global:
  jobs:
    kubectl:
      image:
        tag: "v1.35@sha256:eba976b9c2e9208c7e72a19e89fb8f84519e3b749235efbc0ea0fee6cdfc2ff2"
```

```sh
helm install capsule capsule-$CAP_CHART.tgz --namespace p08-04-capsule-system -f cap-values.yaml --wait --timeout 5m
kubectl get capsuleconfiguration default -o jsonpath='{.spec.users}{"\n"}'
kubectl get crd tenants.capsule.clastix.io -o jsonpath='{range .spec.versions[*]}{.name} served={.served} storage={.storage}{"\n"}{end}'
```

<!-- gate: output -->
```
[{"kind":"Group","name":"projectcapsule.dev"}]
v1beta1 served=true storage=false
v1beta2 served=true storage=true
```

The first line is the group whose members Capsule treats as tenant users.
The lab plays a user with `--as=alice --as-group=projectcapsule.dev`, which
`$ALICE` holds. Capsule needs only that the user is in that group, so any
authentication method works ([Capsule, authentication][cap-auth]).

Two Tenants follow. Alice owns `solar`, and Bob owns `wind`:

```yaml
# tenants.yaml
apiVersion: capsule.clastix.io/v1beta2
kind: Tenant
metadata:
  name: p08-04-solar
  labels:
    lab: p08-04
spec:
  owners:
    - {kind: User, name: alice}
  namespaceOptions:
    quota: 2
  rules:
    - quota:
        - name: compute
          hard:
            pods: "3"
            requests.memory: 256Mi
    - enforce:
        action: allow
        metadata:
          - apiGroups: ["v1"]
            kinds: [Namespace]
            labels:
              pod-security.kubernetes.io/enforce: {managed: restricted}
              pod-security.kubernetes.io/audit: {managed: restricted}
              pod-security.kubernetes.io/warn: {managed: restricted}
---
apiVersion: capsule.clastix.io/v1beta2
kind: Tenant
metadata:
  name: p08-04-wind
  labels:
    lab: p08-04
spec:
  owners:
    - {kind: User, name: bob}
  rules:
    - enforce:
        action: allow
        metadata:
          - apiGroups: ["v1"]
            kinds: [Namespace]
            labels:
              pod-security.kubernetes.io/enforce: {managed: restricted}
              pod-security.kubernetes.io/audit: {managed: restricted}
              pod-security.kubernetes.io/warn: {managed: restricted}
---
apiVersion: capsule.clastix.io/v1beta2
kind: GlobalTenantResource
metadata:
  name: p08-04-default-deny
spec:
  tenantSelector:
    matchLabels: {lab: p08-04}
  resyncPeriod: 20s
  resources:
    - rawItems:
        - apiVersion: networking.k8s.io/v1
          kind: NetworkPolicy
          metadata: {name: default-deny}
          spec:
            podSelector: {}
            policyTypes: [Ingress, Egress]
```

```sh
kubectl apply -f tenants.yaml
kubectl get tenants
```

<!-- gate: output -->
```
tenant.capsule.clastix.io/p08-04-solar created
tenant.capsule.clastix.io/p08-04-wind created
globaltenantresource.capsule.clastix.io/p08-04-default-deny created
# ...
NAME           STATE    NAMESPACE QUOTA   NAMESPACE COUNT   NODE SELECTOR   READY   STATUS       AGE
p08-04-solar   Active   2                 0                                 True    reconciled   5s
p08-04-wind    Active                     0                                 True    reconciled   5s
```

Read the file in four parts:

- `namespaceOptions.quota: 2` lets the owner create two namespaces.
- The `quota` rule is one budget for every namespace of the Tenant. Capsule
  turns it into a `GlobalResourceQuota` that selects only the Tenant's own
  namespaces.
- The `enforce` rule manages the three Pod Security labels on every
  namespace of the Tenant, new or existing.
- The `GlobalTenantResource` copies a default-deny NetworkPolicy into every
  namespace of every Tenant that carries the label `lab: p08-04`.

The chart's CRD marks the older fields of the Tenant (`resourceQuotas`,
`networkPolicies` and `namespaceOptions.additionalMetadata`) as deprecated in
favour of rules and replications, so this is the form to write now.

What Capsule enforces comes next. Each owner creates her own namespaces, and
the lab lists them with the Tenant and the Pod Security label:

```sh
kubectl $ALICE create namespace p08-04-solar-dev
kubectl $ALICE create namespace p08-04-solar-prod
kubectl $BOB create namespace p08-04-wind-dev
kubectl get namespaces -l capsule.clastix.io/tenant -L capsule.clastix.io/tenant -L pod-security.kubernetes.io/enforce
kubectl -n p08-04-solar-dev get networkpolicy
```

<!-- gate: output -->
```
namespace/p08-04-solar-dev created
namespace/p08-04-solar-prod created
namespace/p08-04-wind-dev created
NAME                STATUS   AGE   TENANT         ENFORCE
p08-04-solar-dev    Active   1s    p08-04-solar   restricted
p08-04-solar-prod   Active   0s    p08-04-solar   restricted
p08-04-wind-dev     Active   0s    p08-04-wind    restricted
# ...
NAME           POD-SELECTOR   AGE
default-deny   <none>         4s
```

Every new namespace gets the Tenant label and the managed `restricted`
label, and the default-deny policy arrives with it. An owner gets the `admin`
ClusterRole in each of her namespaces, plus `capsule-namespace-deleter` (the
chart default; the recording lists both RoleBindings). Alice can create Pods in
her own namespace and not in Bob's or in `kube-system`:

```sh
kubectl $ALICE auth can-i create pods -n p08-04-solar-dev
kubectl $ALICE auth can-i create pods -n p08-04-wind-dev
kubectl $ALICE auth can-i create pods -n kube-system
```

<!-- gate: output -->
```
yes
no
no
```

The quota is one budget for both of Alice's namespaces. The lab applies Pods
from a template that the script writes, with `sed` replacing the word `NAME`
on the `name:` line. The block below shows that line as `a1`, because the
word `NAME` is not a valid Pod name and the chapter's manifest gates apply
every block. The template carries the baseline:

```yaml
# pod.tmpl (the lab writes NAME where this shows a1)
apiVersion: v1
kind: Pod
metadata:
  name: a1
spec:
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 65535
    runAsGroup: 65535
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: app
      image: registry.k8s.io/pause@sha256:278fb9dbcca9518083ad1e11276933a2e96f23de604a3a08cc3c80002767d24c # pause:3.10.1
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
      resources:
        requests: {cpu: 10m, memory: 32Mi}
        limits: {memory: 64Mi}
```

Three Pods fit across the two namespaces, and the fourth is refused. This
step is a deliberate failure:

```sh
for n in a1 a2; do sed "s/^  name: NAME$/  name: $n/" pod.tmpl | kubectl $ALICE apply -n p08-04-solar-dev -f -; done
for n in a3 a4; do sed "s/^  name: NAME$/  name: $n/" pod.tmpl | kubectl $ALICE apply -n p08-04-solar-prod -f -; done
```

<!-- gate: output -->
```
pod/a1 created
pod/a2 created
pod/a3 created
Error from server (Forbidden): error when creating "STDIN": admission webhook "calculation.global-resource-quotas.validating.projectcapsule.dev" denied the request: resource exceeds GlobalResourceQuota "p08-04-solar-compute": pods (requested=1, current=3, projected=4, hard=3, exceededBy=1)
```

Alice, who is trusted with her namespaces and no more, then relabels one of
them to `privileged`, deletes the default-deny policy and reads Bob's
namespace. Each is a deliberate attempt:

```sh
kubectl $ALICE label namespace p08-04-solar-dev pod-security.kubernetes.io/enforce=privileged --overwrite
sleep 10
kubectl get namespace p08-04-solar-dev -L pod-security.kubernetes.io/enforce
kubectl $ALICE -n p08-04-solar-dev delete networkpolicy default-deny
kubectl $ALICE -n p08-04-wind-dev get pods
```

<!-- gate: output -->
```
namespace/p08-04-solar-dev labeled
NAME               STATUS   AGE   ENFORCE
p08-04-solar-dev   Active   18s   restricted
Error from server (Forbidden): admission webhook "replications.validating.projectcapsule.dev" denied the request: resource default-deny is managed by a global capsule replication p08-04-default-deny
Error from server (Forbidden): pods is forbidden: User "alice" cannot list resource "pods" in API group "" in the namespace "p08-04-wind-dev"
```

The relabel succeeds, and within ten seconds the label reads `restricted`
again: Capsule put back the managed value. The delete is refused, because a
global replication owns that NetworkPolicy. Alice has no role in Bob's
namespace, so plain RBAC refuses the read.

Read the relabel result as "restored", not as "prevented". `kubectl` printed
`labeled`, so the change was accepted, and the lab read the label back once,
after ten seconds. It did not show whether Capsule overwrote the value at
admission or put it back afterwards, so it does not rule out a short window
in which the namespace carries a weaker label. For a hard guarantee, add a
ValidatingAdmissionPolicy or a Kyverno rule that denies changes to the
`pod-security.kubernetes.io` labels by anyone but the platform team
([05.07](../05-security/07-admission-control-and-policy-as-code.md)).

Three more refusals, all at namespace creation. A third namespace is over
the quota of two. A user in the group with no Tenant is told so. A user
outside the group gets plain RBAC:

```sh
kubectl $ALICE create namespace p08-04-solar-extra
kubectl --as=carol --as-group=projectcapsule.dev create namespace p08-04-carol-ns
kubectl --as=dave create namespace p08-04-dave-ns
```

<!-- gate: output -->
```
Error from server (Forbidden): admission webhook "namespaces.validating.projectcapsule.dev" denied the request: Cannot exceed Namespace quota: please, reach out to the system administrators
Error from server (Forbidden): admission webhook "namespaces.mutating.projectcapsule.dev" denied the request: You do not have any Tenant assigned: please, reach out to the system administrators
Error from server (Forbidden): namespaces is forbidden: User "dave" cannot create resource "namespaces" in API group "" at the cluster scope
```

The script waits until the Tenant's status counts two namespaces before it
tries the third. In an earlier run it created the third straight after the
first two, and Capsule admitted it.

What stays shared is the node, the kernel and the one API server. Alice's
and Bob's Pods land on the same node:

```sh
kubectl -n p08-04-solar-dev get pod a1 -o jsonpath='alice a1 node: {.spec.nodeName}{"\n"}'
sed "s/^  name: NAME$/  name: b1/" pod.tmpl | kubectl $BOB apply -n p08-04-wind-dev -f -
kubectl -n p08-04-wind-dev get pod b1 -o jsonpath='bob b1 node:   {.spec.nodeName}{"\n"}'
kubectl get node -o jsonpath='kernel of that node: {.items[0].status.nodeInfo.kernelVersion}{"\n"}'
```

<!-- gate: output -->
```
alice a1 node: bookstore-control-plane
pod/b1 created
bob b1 node:   bookstore-control-plane
kernel of that node: 7.0.0-1024-azure
```

The API server is covered in
[11.03](../11-advanced-production-patterns/03-api-priority-and-fairness.md),
and the kernel and the nodes in [05.05](../05-security/05-kernel-isolation.md)
and [04.02](../04-scheduling/02-affinity-taints-topology.md).

Choose by trust, not by tenant count. Namespaces with Capsule suit teams of
one organisation, where the platform owns the policy and the owner is
trusted with her namespaces. A virtual cluster suits a team that needs its
own CRDs and cluster-admin, and the kernel and the nodes stay shared.
Separate clusters or private nodes suit tenants you do not trust. The two
costs differ. In this lab's recording the host namespace of a virtual cluster (control
plane and CoreDNS) took 340 to 357 MiB, and the one Capsule controller that
serves every Tenant took 45 to 47 MiB.

### 7. Per-team alerts, and the label that makes them hold

Transcript steps 6e and 6f.

Install notes for the Prometheus Operator:

- The release's `bundle.yaml` is checked against the digest published with
  the release before it is applied.
- The bundle names the `default` namespace in four lines. The lab renames
  them with `sed`, and the same `sed` pins the Operator and its config
  reloader by digest, so six lines change.
- The Operator Pod already carries the baseline, and the Prometheus and
  Alertmanager below set `runAsNonRoot`, a user and the `RuntimeDefault`
  seccomp profile.

```sh
curl -fsSL -o bundle.yaml "https://github.com/prometheus-operator/prometheus-operator/releases/download/$PO_VER/bundle.yaml"
echo "$PO_SHA256  bundle.yaml" | sha256sum -c -
```

<!-- gate: output -->
```
bundle.yaml: OK
```

```sh
PO_IMG=sha256:7986c2afa118c9dea07d01c5e1a29555824582e92f6ee8607591d1a7178acf29
PO_RELOAD_IMG=sha256:cc74ddedad4ab1c49446971f6d51302ad4303d8660a2018af925c7f62c114304
sed -e 's/^\( *\)namespace: default$/\1namespace: p08-04-monitoring/' \
    -e "s|quay.io/prometheus-operator/prometheus-operator:$PO_VER|quay.io/prometheus-operator/prometheus-operator:$PO_VER@$PO_IMG|" \
    -e "s|--prometheus-config-reloader=quay.io/prometheus-operator/prometheus-config-reloader:$PO_VER|--prometheus-config-reloader=quay.io/prometheus-operator/prometheus-config-reloader:$PO_VER@$PO_RELOAD_IMG|" \
    bundle.yaml > po-bundle.yaml
diff bundle.yaml po-bundle.yaml | grep -c '^>'
kubectl create namespace p08-04-monitoring
kubectl label namespace p08-04-monitoring pod-security.kubernetes.io/enforce=restricted pod-security.kubernetes.io/audit=restricted pod-security.kubernetes.io/warn=restricted
kubectl apply --server-side -f po-bundle.yaml | grep -v '^customresourcedefinition'
kubectl -n p08-04-monitoring rollout status deploy/prometheus-operator --timeout=180s
kubectl get crd alertmanagerconfigs.monitoring.coreos.com -o jsonpath='{range .spec.versions[*]}AlertmanagerConfig {.name} served={.served} storage={.storage}{"\n"}{end}'
```

<!-- gate: output -->
```
6
namespace/p08-04-monitoring created
# ...
deployment "prometheus-operator" successfully rolled out
# ...
AlertmanagerConfig v1alpha1 served=true storage=true
```

This Operator serves one version of the AlertmanagerConfig CRD, `v1alpha1`,
so that is the `apiVersion` below. The lab checks it after the install and
before it writes any config.

Then one Alertmanager and one Prometheus, and a ServiceAccount for the
Prometheus that reads endpoints in its own namespace only. Both read
AlertmanagerConfigs and rules from the namespaces that carry a `team` label.
Alertmanager keeps the default `OnNamespace` matcher strategy. The Prometheus
resends firing alerts every 15 seconds (`rules.alert.resend-delay`, default
one minute), so that the alerts it sent before the fix expire in Alertmanager
within about a minute. In an earlier run they lingered until Alertmanager
expired them.

```yaml
# monitoring.yaml, applied in p08-04-monitoring
apiVersion: v1
kind: ServiceAccount
metadata: {name: prometheus}
automountServiceAccountToken: true
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata: {name: prometheus-discovery}
rules:
  - apiGroups: [""]
    resources: [endpoints, services, pods]
    verbs: [get, list, watch]
  - apiGroups: [discovery.k8s.io]
    resources: [endpointslices]
    verbs: [get, list, watch]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata: {name: prometheus-discovery}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: Role, name: prometheus-discovery}
subjects:
  - {kind: ServiceAccount, name: prometheus, namespace: p08-04-monitoring}
---
apiVersion: monitoring.coreos.com/v1
kind: Alertmanager
metadata: {name: alertmanager}
spec:
  image: quay.io/prometheus/alertmanager:v0.35.1@sha256:03d4e362b9948eee910802ddac55f9175b320862a2de1fdef5206c3213875a09
  replicas: 1
  automountServiceAccountToken: false
  alertmanagerConfigSelector: {}
  alertmanagerConfigNamespaceSelector:
    matchExpressions:
      - {key: team, operator: Exists}
  alertmanagerConfigMatcherStrategy: {type: OnNamespace}
  resources:
    requests: {cpu: 10m, memory: 48Mi}
    limits: {memory: 128Mi}
  securityContext:
    runAsNonRoot: true
    runAsUser: 1000
    runAsGroup: 2000
    fsGroup: 2000
    seccompProfile: {type: RuntimeDefault}
---
apiVersion: monitoring.coreos.com/v1
kind: Prometheus
metadata: {name: prometheus}
spec:
  image: quay.io/prometheus/prometheus:v3.16.0@sha256:9332054523223e2ddc18d8101799d54a4a8d823b030c53216f063a6c117773cd
  replicas: 1
  serviceAccountName: prometheus
  evaluationInterval: 15s
  additionalArgs:
    - {name: rules.alert.resend-delay, value: 15s}
  retention: 1h
  ruleSelector: {}
  ruleNamespaceSelector:
    matchExpressions:
      - {key: team, operator: Exists}
  alerting:
    alertmanagers:
      - {namespace: p08-04-monitoring, name: alertmanager-operated, port: web, apiVersion: v2}
  resources:
    requests: {cpu: 50m, memory: 128Mi}
    limits: {memory: 384Mi}
  securityContext:
    runAsNonRoot: true
    runAsUser: 1000
    runAsGroup: 2000
    fsGroup: 2000
    seccompProfile: {type: RuntimeDefault}
```

This is the one ServiceAccount the lab writes itself that mounts its token,
because Prometheus calls the API to discover targets. The operators of the
three projects mount theirs too. The three Pods came to 78 MiB
at the end.

```sh
kubectl apply -n p08-04-monitoring -f monitoring.yaml
```

<!-- gate: output -->
```
serviceaccount/prometheus created
role.rbac.authorization.k8s.io/prometheus-discovery created
rolebinding.rbac.authorization.k8s.io/prometheus-discovery created
alertmanager.monitoring.coreos.com/alertmanager created
prometheus.monitoring.coreos.com/prometheus created
```

Three team namespaces follow, each labelled `team` and restricted:

```sh
for t in a b c; do
  kubectl create namespace p08-04-team-$t
  kubectl label namespace p08-04-team-$t team=$t pod-security.kubernetes.io/enforce=restricted pod-security.kubernetes.io/audit=restricted pod-security.kubernetes.io/warn=restricted
done
```

<!-- gate: output -->
```
namespace/p08-04-team-a created
namespace/p08-04-team-a labeled
# ...
namespace/p08-04-team-c labeled
```

Teams a and b each get one AlertmanagerConfig with one route, no matcher and
one receiver. Each of the three teams has a rule with an alert, `TeamADown`,
`TeamBDown` and `TeamCDown`. Team c has an alert and no route. Team a also
has a rule that writes team b's namespace into its alert. The files for team
a are below. The lab applies the same AlertmanagerConfig and rule for team b,
and the rule for team c, with the letter changed. None of these files holds a
workload, so the baseline does not apply to them.

```yaml
# team-a.yaml, applied in p08-04-team-a
apiVersion: monitoring.coreos.com/v1alpha1
kind: AlertmanagerConfig
metadata: {name: team-a}
spec:
  route: {receiver: pager-a, groupBy: [alertname], groupWait: 5s}
  receivers:
    - name: pager-a
      webhookConfigs:
        - url: http://pager.p08-04-team-a.svc.cluster.local:8080/alerts
---
apiVersion: monitoring.coreos.com/v1
kind: PrometheusRule
metadata: {name: team-a}
spec:
  groups:
    - name: team-a
      interval: 15s
      rules:
        - {alert: TeamADown, expr: vector(1), labels: {severity: page}}
---
# The rule that writes team b's namespace into team a's alert
apiVersion: monitoring.coreos.com/v1
kind: PrometheusRule
metadata: {name: team-a-spoof}
spec:
  groups:
    - name: spoof
      interval: 15s
      rules:
        - {alert: SpoofFromA, expr: vector(1), labels: {severity: page, namespace: p08-04-team-b}}
```

The Operator adds a namespace matcher to each team's route. The route tree
that Alertmanager runs shows it. The lab reads the tree and the alerts
through the API server's service proxy to Alertmanager, and picks the fields
with `jq`:

```sh
AMAPI='/api/v1/namespaces/p08-04-monitoring/services/alertmanager-operated:web/proxy/api/v2/alerts'
AMSTATUS='/api/v1/namespaces/p08-04-monitoring/services/alertmanager-operated:web/proxy/api/v2/status'
ROUTES='.[] | select(.status.state == "active") | [.labels.alertname, (.labels.namespace // "(no namespace label)"), ([.receivers[].name] | join(","))] | @tsv'
kubectl apply -n p08-04-team-a -f team-a.yaml
kubectl get --raw "$AMSTATUS" | jq -r '.config.original' | sed -n '/^route:/,/^receivers:/p'
```

<!-- gate: output -->
```
route:
  receiver: "null"
  continue: false
  routes:
  - receiver: p08-04-team-a/team-a/pager-a
    group_by:
    - alertname
    matchers:
    - namespace="p08-04-team-a"
```

Now the finding. The lab lists each active alert with the namespace label it
carries and the receivers Alertmanager routed it to:

```sh
kubectl get --raw "$AMAPI" | jq -r "$ROUTES" | sort
```

<!-- gate: output -->
```
SpoofFromA  p08-04-team-b   p08-04-team-b/team-b/pager-b
TeamADown   (no namespace label)    null
TeamBDown   (no namespace label)    null
TeamCDown   (no namespace label)    null
```

Two things went wrong. An alert from a PrometheusRule carries no `namespace`
label unless the rule sets one. The `OnNamespace` matcher then matches
nothing, so every such alert falls to the default receiver, `null`. And a
rule can set any `namespace` label it likes. `SpoofFromA` was written by team
a and carries team b's namespace, so it reached team b's receiver.

The fix belongs to the Prometheus, not to the teams. Setting
`enforcedNamespaceLabel: namespace` makes the Operator add that label to
every alert from a PrometheusRule, with the rule's own namespace as the
value. [15.10][c1510] already says the label is required. This section
shows who has to write it.
The setting also adds the namespace to the vector selectors in a rule's
expression. The lab's rules use `vector(1)`, so it did not exercise that. The
API reference says the label is also added to every metric scraped through a
ServiceMonitor, PodMonitor or Probe and to recording-rule output, with the
object's namespace as the value ([Prometheus Operator, API reference][po-api]).
A team's dashboard that relies on a `namespace` label set by its own target
can therefore change meaning. No scrape ran here, so check it before turning
the setting on.

```sh
kubectl -n p08-04-monitoring patch prometheus prometheus --type=merge -p '{"spec":{"enforcedNamespaceLabel":"namespace"}}'
kubectl get --raw "$AMAPI" | jq -r "$ROUTES" | sort
```

<!-- gate: output -->
```
prometheus.monitoring.coreos.com/prometheus patched
# ...
SpoofFromA  p08-04-team-a   p08-04-team-a/team-a/pager-a
TeamADown   p08-04-team-a   p08-04-team-a/team-a/pager-a
TeamBDown   p08-04-team-b   p08-04-team-b/team-b/pager-b
TeamCDown   p08-04-team-c   null
```

Each team's alert now reaches that team only. The spoofed alert belongs to
team a, because the label now comes from the namespace of the rule. Team c
has no route, so its alert falls to `null`. The platform owns that default
receiver, so an alert with no team lands with the platform and not with a
neighbour. For routing an alert to the service owner and not to the platform
team, see [13.11][c1311].
Routing is proven here by the receivers that Alertmanager's v2 API lists for
each alert. No webhook receiver ran, so no notification was delivered. The
namespace matcher decides which team's route an alert takes. It does not
constrain where a team's receiver sends it: a team can point a webhook URL
anywhere, so the platform owns the allow-list of receiver destinations (an
admission rule on `AlertmanagerConfig`, for one way).

Footprint, with everything installed at once:

<!-- gate: output -->
```
-- footprint, with the virtual cluster, Capsule, Prometheus Operator, Prometheus and Alertmanager
node container bookstore-control-plane: 1.602GiB / 15.61GiB (10.27%), 21.73% cpu
all Pods, working set: 1312 MiB in 21 Pods
  kube-system: 836 MiB
  p08-04-vc-a: 340 MiB
  p08-04-monitoring: 78 MiB
  p08-04-capsule-system: 47 MiB
  p08-04-solar-dev: 0 MiB
  p08-04-solar-prod: 0 MiB
  p08-04-wind-dev: 0 MiB
```

The node container came to 1.602 GiB and the Pods to 1312 MiB of working
set, of which 836 MiB is `kube-system`. The three pieces the lab added are
340 MiB for the virtual cluster, 78 MiB for the monitoring stack and 47 MiB
for Capsule. The figures come from `docker stats` for the node container and
the kubelet's stats summary for the Pods. The runner's cluster has no etcd
fsync patch. Memory pressure stayed at zero:

```sh
cat /proc/pressure/memory
```

<!-- gate: output -->
```
some avg10=0.00 avg60=0.00 avg300=0.00 total=5838
full avg10=0.00 avg60=0.00 avg300=0.00 total=5787
```

The script then removes everything it made, and counts what is left. All
three counts were zero:

```sh
kubectl get ns -o name | grep -c 'p08-04-'
kubectl get crd -o name | grep -cE 'capsule.clastix.io|monitoring.coreos.com'
helm list -A --short | grep -c -E 'team-a|capsule'
```

<!-- gate: output -->
```
0
0
0
```

#### Cited, not run

The lab ran none of these. Each claim is cited to the upstream page and is
not shown.

- **Loki as a second layer.** With `auth_enabled` on (the default), every
  request carries an `X-Scope-OrgID` header that names the tenant. With it
  off, the one tenant is `fake`. The page points to reverse proxies that add
  the header ([Loki, multi-tenancy][loki]).
- **prom-label-proxy and Grafana organisations and folders.** The proxy
  rewrites PromQL to enforce one label. It does no authentication or
  authorization, and it does not isolate writes
  ([prom-label-proxy][plp]).
  The Grafana side of a per-team view was not run either.
- **The golden-path ServiceMonitor and a per-team dashboard.** No scrape ran.
  The existing material is in [13.09][c1309] and [13.11][c1311]. The
  Operator's API reference says `enforcedNamespaceLabel` also applies to a
  ServiceMonitor ([Prometheus Operator, API reference][po-api]).
- **The Pod network between virtual clusters.** The chart's
  `policies.networkPolicy` is off by default (`values.yaml` of chart 0.38.0,
  checked in the chart, not run). The shared-nodes page lists the host network
  and CNI as shared ([shared-nodes hardening][vc-shared]).
- **vCluster private or dedicated nodes, and the kernel boundary.** kind has
  one kernel, so the lab could not show a node boundary. The same page
  describes the node options.
- **The Capsule proxy, ResourcePools and custom quotas.** See [Capsule,
  resource management][cap-res] and [Capsule proxy installation][cap-proxy].
- **A delivered notification.** No webhook receiver ran, so a message never
  arrived. Routing is shown by the receivers Alertmanager's v2 API lists for
  each alert ([Alertmanager v2 API][am-api]).
- **The vCluster CLI (`vcluster create` and `connect`).** The lab used the
  chart, which is the same install, and the CLI's `connect` uses a
  background proxy. The CLI release carries a `checksums.txt` ([vCluster
  v0.38.0][vc-rel]).

[vc-shared]:
    https://www.vcluster.com/docs/vcluster/security/shared-nodes-hardening
[vc-rel]: https://github.com/loft-sh/vcluster/releases/tag/v0.38.0
[pss]:
    https://kubernetes.io/docs/concepts/security/pod-security-standards/
[cap-auth]:
    https://projectcapsule.dev/docs/operating/setup/authentication/
[cap-res]: https://projectcapsule.dev/docs/resource-management/
[cap-proxy]:
    https://projectcapsule.dev/docs/proxy/setup/installation/
[loki]:
    https://grafana.com/docs/loki/latest/operations/multi-tenancy/
[plp]: https://github.com/prometheus-community/prom-label-proxy
[po-api]: https://prometheus-operator.dev/docs/api-reference/api/
[am-api]:
    https://github.com/prometheus/alertmanager/blob/v0.35.1/api/v2/openapi.yaml
[c1510]:
    ../15-day-to-day-production-ops/10-incident-response-and-on-call.md
[c1311]:
    ../13-grand-capstone-bookstore-platform/11-backstage-developer-portal-idp.md
[c1309]:
    ../13-grand-capstone-bookstore-platform/09-observability-otel-tempo-loki-prometheus-grafana.md

Clean up:

```sh
kubectl delete namespace probe --ignore-not-found
kubectl delete -f examples/bookstore/operators/second-tenant.yaml --ignore-not-found
kind delete cluster --name bookstore
```

## How it works under the hood

- **What a namespace actually is.** A namespace is a cluster-scoped object that
  creates a *scope* for **namespaced** resource names and a *target* for
  policy. The API server enforces that namespaced objects live in exactly one
  namespace. RBAC `Role`/`RoleBinding`, `ResourceQuota`, `LimitRange`, and
  `NetworkPolicy` are themselves namespaced and apply *only within* it. PSA
  reads the namespace's **labels** at admission. It is an *organisational and
  policy* construct. There is **no namespace boundary in the Linux kernel, the
  scheduler, or etcd**. That single fact is the whole soft/hard distinction.
- **The six guardrails and the layer each closes.** **RBAC** decides *who* may
  act, scoped here: a namespaced Role cannot grant cross-namespace power, as
  step 3 showed. **ResourceQuota**: admission rejects an object that would push
  the namespace's *aggregate* requests, limits or object counts over the cap,
  so one tenant can't consume the cluster. **LimitRange**: admission injects
  defaults and rejects per-container values outside [min, max], so one Pod
  can't request the whole quota ([upstream limit range
  page](https://kubernetes.io/docs/concepts/policy/limit-range/)).
  **NetworkPolicy**: the CNI drops traffic not explicitly allowed once a policy
  selects a Pod. Default-deny leads to only the intended flows, and *both ends*
  are needed under default-deny egress ([Part 02
  ch.06](../02-networking/06-network-policies.md)). **PSA** rejects Pods (and
  ephemeral containers) that violate the namespace's Pod Security Standard, so
  there is no privileged escape surface ([Part 05
  ch.02](../05-security/02-pod-security.md)). Together: name, authz, fairness,
  network and pod-security, all enforced at admission or by the CNI.
- **What the namespace does *not* isolate (the hard-tenancy gap, precisely).**
  (1) **Kernel and node.** Pods of different namespaces can be scheduled onto
  the same node and share one kernel, so a container escape is not bound to a
  namespace. The mitigations are sandboxed runtimes (gVisor, Kata) and node
  pools per tenant. (2) **Cluster-scoped objects.** CRDs, `PriorityClass` (the
  Bookstore's `35-`), `ClusterRole`, `StorageClass`, the API server, and etcd
  are all shared. A tenant with cluster-scoped RBAC affects everyone. (3)
  **Control-plane QPS.** One tenant hammering the API server degrades it for
  all. That is the job of **API Priority & Fairness** (`FlowSchema` and
  `PriorityLevelConfiguration`, [11.03](../11-advanced-production-patterns/03-api-priority-and-fairness.md)),
  not ResourceQuota. Soft tenancy accepts these shared surfaces because
  tenants are *trusted*. Hard tenancy must close them.
- **Choosing the regime by threat model.** The escalation ladder runs from
  node isolation (taints/affinity or dedicated node pools, so tenants don't
  share a kernel; [Part 04 ch.02](../04-scheduling/02-affinity-taints-topology.md))
  to sandboxed runtimes (gVisor, Kata; chapter
  [05.05](../05-security/05-kernel-isolation.md)), then to a virtual control
  plane per tenant (vCluster, with its own API server and CRDs), and finally
  to separate clusters, the only complete boundary. Each step costs more to
  run. Choose by threat model, not by Pod count.
- **vCluster, Capsule and HNC: what they actually do.** **vCluster** runs a
  *virtual* Kubernetes API server (its own API server and controller manager,
  backed by an embedded database or etcd) for the tenant inside a host
  namespace. The tenant gets what looks like a whole cluster, with its own
  CRDs, cluster-scoped objects and even namespaces, while the host schedules
  the real Pods. That is far stronger control-plane isolation than a
  namespace, short of a real cluster (step 5 shows what it leaks).
  **Capsule** is an operator that turns a `Tenant` CR into the enforced
  guardrail set (quota, RBAC, network, PSA) across a group of namespaces. It
  automates what `second-tenant.yaml` does by hand, at fleet scale. In the
  0.15.2 release the quota and the namespace labels are `rules` of the
  Tenant, and the network defaults are replications (step 6 runs both). It
  runs on the one shared control plane, so it is the namespace model
  automated and not a harder boundary. **HNC** (Hierarchical Namespace
  Controller) offered parent and child namespaces with policy inheritance,
  but its repository is archived and read-only upstream, so this guide does
  not recommend it for new work. None of these give a kernel boundary. For
  that you still need node isolation or separate clusters.
- **Env vs tenant is an ownership fact, not a size fact.** dev/staging/prod are
  the **same** owner's lifecycle stages. They are Kustomize overlays
  ([Part 07 ch.02](../07-delivery/02-packaging-kustomize.md)) into one ns,
  isolated for *blast radius*. Tenants are **different** owners: separate
  namespaces, separate guardrail stacks, and separate **AppProjects** ([Part 07
  ch.04](../07-delivery/04-gitops-argocd.md)) scoping each team's repos and
  destinations. The Bookstore is *single-tenant, multi-env*. The multi-tenant
  extension is *more tenants*, not *more overlays*. That structural difference
  drives RBAC, NetworkPolicy and GitOps layout.

## Production notes

> **In production: soft multi-tenancy is the default for trusted teams, and
> it's the stack you already run.** Per-team **namespace + RBAC +
> ResourceQuota + LimitRange + NetworkPolicy (default-deny) + PSA** is
> sufficient when tenants are teams in one org. Make it self-service and
> *consistent*. Use a **Capsule `Tenant`** (step 6; or a templated
> `second-tenant.yaml` applied by GitOps) so every tenant gets the *identical*
> guardrail set with no per-tenant drift. Add **one AppProject per team**
> ([Part 07 ch.04](../07-delivery/04-gitops-argocd.md)) so a tenant can only
> deploy its own repo into its own namespace.

> **In production: protect the control plane, and watch it per tenant.**
> ResourceQuota, LimitRange and PriorityClass bound *compute*. They do nothing
> for a tenant flooding the **API server**, which is why API Priority &
> Fairness is in the body above. Pair it with per-tenant apiserver and etcd
> request-rate dashboards ([Part 06
> ch.01](../06-production-readiness/01-observability-metrics.md)).

> **In production: attribute cost per tenant, or the model fails financially.**
> Multi-tenancy without **cost attribution** is a subsidy and an argument
> waiting to happen. Label every namespace with the tenant
> (`second-tenant.yaml` sets `tenant: acme`) and run **OpenCost/Kubecost**
> ([Part 06 ch.06](../06-production-readiness/06-capacity-and-cost.md)) to
> split shared-cluster cost by namespace or label. Quotas then map to
> **budgets**, and the chargeback conversation runs on data, not opinion.

## Quick Reference

```sh
# Inspect a namespace's tenancy guardrail stack (the soft-tenancy control set)
kubectl describe resourcequota,limitrange -n <NS>             # fairness
kubectl get serviceaccounts,role,rolebinding -n <NS>          # authz scope
kubectl auth can-i --list --as=system:serviceaccount:<NS>:<SA> -n <NS>
kubectl get networkpolicy -n <NS>                             # default-deny?
kubectl get ns <NS> -o jsonpath='{.metadata.labels}'          # PSA labels

# Add a tenant: its OWN full stack, from the one file every tenant copies
kubectl apply --dry-run=client -f examples/bookstore/operators/second-tenant.yaml
kubectl apply -f examples/bookstore/operators/second-tenant.yaml

# Prove isolation (and its limit)
kubectl auth can-i create deployments \
  --as=system:serviceaccount:tenant-acme:acme-deployer -n bookstore   # no
kubectl get nodes      # SHARED kernel/nodes: the soft limit (hostile needs more)
```

The per-tenant shape is the one in `second-tenant.yaml`: a namespace with its
PSA labels, then a ResourceQuota, a LimitRange, a ServiceAccount, a namespaced
Role with its RoleBinding, and the default-deny NetworkPolicies. Copy the file
and rename the namespace. Do not hand-write a fresh stack per tenant.

For steps 5 to 7 (`VC_CHART`, `CAP_CHART`, `AMAPI` and `ROUTES` are set in
those steps):

```sh
# Pull both charts and check them against the digests their projects publish
helm pull loft/vcluster --version "$VC_CHART" --destination .
echo "$VC_CHART_SHA256  vcluster-$VC_CHART.tgz" | sha256sum -c -
helm pull projectcapsule/capsule --version "$CAP_CHART" --destination .
echo "$CAP_CHART_SHA256  capsule-$CAP_CHART.tgz" | sha256sum -c -

# Play a tenant owner, then list what Capsule holds
kubectl --as=alice --as-group=projectcapsule.dev create namespace p08-04-solar-dev
kubectl get tenants,globalresourcequota

# Which receivers did Alertmanager route each alert to? (v2 API, through the
# API server's service proxy)
kubectl get --raw "$AMAPI" | jq -r "$ROUTES" | sort
```

Checklist:

- [ ] Recognise the namespace as a **soft** boundary: it isolates names, RBAC,
      quota, network and pod-security, **not** the kernel, the nodes,
      cluster-scoped objects or the apiserver
- [ ] Every tenant gets the **full stack** (ns + RBAC + ResourceQuota +
      LimitRange + NetworkPolicy default-deny + PSA), *consistently*
      (Capsule/GitOps templated, not hand-rolled per tenant)
- [ ] **Envs are not tenants**: dev/staging/prod are overlays of one app (same
      owner); tenants are separate namespaces with **one AppProject per team**
- [ ] Tenants **cannot mint their own quota or LimitRange** (capacity is
      platform-managed); RBAC is **namespaced**, not ClusterRole
- [ ] Hostile tenants need **node isolation, a sandboxed runtime, vCluster or
      separate clusters**; protect the apiserver with **API Priority & Fairness**
- [ ] **Cost attributed per tenant** (namespace label + OpenCost/Kubecost) so
      quota maps to budget ([Part 06 ch.06](../06-production-readiness/06-capacity-and-cost.md))
- [ ] `second-tenant.yaml` (pod-free) **dry-runs clean** with no CRD caveat and
      is **purely additive** (the `bookstore` ns is untouched)
- [ ] A virtual control plane separates the **API and CRDs**, not the kernel
      or the node
- [ ] Per-team alert routing needs the namespace label **enforced by the
      Prometheus** (`enforcedNamespaceLabel`), not written by the team

## Test your understanding

> Try each before opening the answer drawer. The act of trying is the exercise; the answer is the check.

1. **The slogan "a namespace isolates tenants" is wrong in important ways. List four things a namespace does NOT isolate.**
    <details><summary>Show answer</summary>

    (1) The **kernel**: a container escape on a shared node crosses namespace boundaries. (2) The **nodes**: two tenants' Pods can co-tenant a node and compete for CPU and I/O. (3) **Cluster-scoped objects**: CRDs, PriorityClasses, ClusterRoles, the API server itself. (4) **API server QPS and control-plane resources**: a noisy tenant can saturate the apiserver. A namespace isolates *names*, *RBAC*, *quota*, and *policy attachment points*, and nothing physical. Soft tenancy is "trusted teams plus guardrails"; for hostile tenants you need more. See Mental model.

    </details>

2. **A team says "we're already multi-tenant: we have dev, staging, and prod namespaces." Explain why that's confusing two different things.**
    <details><summary>Show answer</summary>

    dev/staging/prod are **environments of one app** (same owner, same code, different config). They belong to **one tenant** and are correctly handled by Kustomize overlays of one base, or by Helm `values-<env>.yaml`. **Tenants** are *different owners*, such as team A's payments and team B's catalog. They need separate RBAC, quotas, NetworkPolicies, AppProjects and cost attribution. Conflating them produces either over-isolated envs (slow promotion) or dangerously under-isolated tenants (one team's bug evicts another's pods). The structural difference is "who owns this", not "what stage is this in".

    </details>

3. **You're told "make team Acme a tenant in our shared cluster." Walk through the six-element guardrail stack you'd apply.**
    <details><summary>Show answer</summary>

    (1) **Namespace** `tenant-acme` (the scope). (2) **RBAC**: a namespaced `Role` and `RoleBinding` for Acme's group, with no ClusterRoles. (3) **ResourceQuota**: Acme's *total* CPU, memory and pod budget. (4) **LimitRange**: per-container default, min and max, so a bad Pod can't claim the whole quota. (5) **NetworkPolicy default-deny**, plus only the intended Ingress and Egress rules. (6) **PSA `enforce: restricted`** on the namespace. In production, add one Argo AppProject per tenant and a cost label (`tenant: acme`) so OpenCost can charge back. The Bookstore namespace runs all six already. It is a one-tenant instance of this pattern.

    </details>

4. **Hands-on extension: verify cross-tenant isolation. Apply `second-tenant.yaml`. Then try `kubectl auth can-i create deployments --as=system:serviceaccount:tenant-acme:acme-deployer -n bookstore`. What does it return, and what command verifies the limit?**
    <details><summary>What you should see</summary>

    `no`. `acme-deployer` is bound only to a `Role` in `tenant-acme`, and Roles are namespaced, so no permissions leak to `bookstore`. Now verify the *limit* of namespace tenancy: `kubectl get nodes --as=system:serviceaccount:tenant-acme:acme-deployer` fails with Forbidden. The API refuses it, which is the namespace doing its job. But Acme's Pods still run on the **same nodes** as Bookstore's. The namespace stops API access. Only **node isolation** (taints and affinity, or separate pools) stops co-tenancy. That is the soft-to-hard tenancy line.

    </details>

5. **A tenant escalates: "we don't trust the other teams; they could break out of containers and access our data." When do you move from soft to hard multi-tenancy, and what does that actually look like?**
    <details><summary>Show answer</summary>

    When you can't trust tenants not to attempt a container escape, the soft stack isn't enough. Hard tenancy adds **node isolation** (per-tenant node pools via taints and tolerations, or labels), and/or a **sandboxed runtime** (gVisor or Kata Containers, which put a user-space or VM kernel between the container and the host), and/or a **virtual control plane per tenant** (vCluster, where each tenant gets its own API server), and/or, the bluntest and safest option, **separate clusters per tenant**. The trade is operational cost against blast radius. Each step up the ladder costs more to run and to operate.

    </details>

6. **A team asks for its own CRDs and cluster-admin. Which tool gives them that, and which host resources still count against them?**
    <details><summary>Show answer</summary>

    **vCluster.** Step 5 shows `auth can-i '*' '*'` answering `yes` inside the
    virtual cluster, and a CRD and a namespace that the host never sees. The Pods
    still run on the host. They appear there under translated names, on the
    host's node, and the host's ResourceQuota counts them, control plane
    included. In the lab the quota was five Pods: the control plane, CoreDNS and
    three `web` Pods, with the other two `web` Pods Pending. A Capsule Tenant
    gives no cluster-admin and no CRDs of its own, because it runs on the one
    shared control plane.

    </details>

7. **Team a's alert reached team b's receiver. Why, and what closes it?**
    <details><summary>Show answer</summary>

    A rule can write any `namespace` label it likes. The `SpoofFromA` rule set
    `namespace: p08-04-team-b`, and the `OnNamespace` matcher trusted that label,
    so the alert went to team b's route. The fix is on the Prometheus, not with
    the teams: `enforcedNamespaceLabel: namespace` makes the Operator write the
    label from the rule's own namespace. After the patch, the same alert reached
    team a's receiver. Without the label, every alert fell to the default
    receiver `null`.

    </details>

## Further reading

- **Rosso et al., _Production Kubernetes_, ch.12, Multitenancy** (the
  primary reference: soft vs hard tenancy, the guardrail stack, where
  namespaces stop and node/control-plane isolation begins, and the operational
  trade-offs of shared clusters).
- **Ibryam & Huß, _Kubernetes Patterns_ 2e, *Access Control* (ch.26)** for the
  RBAC and identity lens underpinning per-tenant authorization (the "who can
  do what, where" half of tenant isolation).
- Official: namespaces
  <https://kubernetes.io/docs/concepts/overview/working-with-objects/namespaces/>,
  the multi-tenancy concept
  <https://kubernetes.io/docs/concepts/security/multi-tenancy/>, resource
  quotas <https://kubernetes.io/docs/concepts/policy/resource-quotas/>, limit
  ranges <https://kubernetes.io/docs/concepts/policy/limit-range/>, and RBAC
  <https://kubernetes.io/docs/reference/access-authn-authz/rbac/>.
- **vCluster, shared-nodes hardening**: what tenants of a shared-node virtual
  cluster share, and what to set for untrusted workloads
  <https://www.vcluster.com/docs/vcluster/security/shared-nodes-hardening>.
- **Capsule, Tenant rules and replications**: the form of quota, metadata and
  network defaults that replaces the deprecated Tenant fields
  <https://projectcapsule.dev/docs/tenants/rules/> and
  <https://projectcapsule.dev/docs/replications/global/>.
- **Prometheus Operator, AlertmanagerConfig**: the CRD in the v0.95.2 release,
  which defines the matcher strategy
  <https://github.com/prometheus-operator/prometheus-operator/blob/v0.95.2/example/prometheus-operator-crd/monitoring.coreos.com_alertmanagerconfigs.yaml>,
  and the API reference for `enforcedNamespaceLabel`
  <https://prometheus-operator.dev/docs/api-reference/api/>.
- **Loki, multi-tenancy**: `auth_enabled`, the `X-Scope-OrgID` header and the
  reverse-proxy examples that add it
  <https://grafana.com/docs/loki/latest/operations/multi-tenancy/>.
