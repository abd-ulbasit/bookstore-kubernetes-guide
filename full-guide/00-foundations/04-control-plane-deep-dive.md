# 04: Control plane deep dive

> Inside the brain: how the API server processes a request, why etcd is the
> single source of truth, what the scheduler and controllers actually decide,
> and how the control plane is made highly available.

**Estimated time:** ~30 min read · ~25 min hands-on (after ch.07; the watch lab is about 10 of those, 100 seconds of it deliberate waits)
**Prerequisites:** [Part 00 ch.03](03-architecture-overview.md): what the control plane is at a glance. For the hands-on, a kind cluster from [ch.07](07-local-cluster-setup.md), plus `curl` and `jq` for the watch section.
**You'll know after this:** • describe the API server request pipeline (auth, admission, validation, storage) · • explain why etcd is the single source of truth and what its quorum requires · • read a Secret's value back out of etcd and say why that matters · • articulate what the scheduler and controllers actually decide · • understand how the control plane is made highly available (replicated API servers, etcd quorum, leader election) · • predict failure modes when a control-plane component goes down · • read a list, a watch and a continue token on the wire and say what 410 Gone means for a client · • say which reads can be stale and what a controller may rely on

<!-- tags: foundations, control-plane, api-server, etcd, scheduler, ha -->

## Why this exists

[Chapter 03](03-architecture-overview.md) gave you the map. But "the API server
handles requests" and "controllers reconcile" are black boxes until you see
*inside* them. You need this depth because the control plane is where the
cluster's correctness, security, and availability are decided:

- Every security control (RBAC, admission, validation) is a **stage in the API
  server's request pipeline**: you can't reason about
  [Part 05](../05-security/01-authn-authz-rbac.md) without knowing that
  pipeline.
- Every "it didn't do what I declared" bug is a **controller's reconcile loop**
  doing exactly what it was told; debugging needs the loop's model.
- Every production cluster's resilience is its **control-plane HA topology** and
  **etcd quorum**: you can't operate one safely without this.

This chapter opens each control-plane component. Node-side internals are
[chapter 05](05-node-components.md).

## Mental model

The control plane is **one guarded doorway in front of one consistent
notebook, watched by a room of single-minded clerks.**

- The **doorway** (kube-apiserver) inspects every visitor (authenticate),
  checks they're allowed to do this (authorize), may amend or reject their
  request (admission), checks the form is well-formed (validation), and only
  then writes to the notebook.
- The **notebook** (etcd) is the *only* place state lives, kept perfectly
  consistent by a majority vote among its pages-keepers (Raft).
- The **clerks** (scheduler, controllers) never talk to each other or to the
  notebook directly. Each watches the doorway for the kind of entry it cares
  about and, when reality and the notebook disagree, takes one corrective
  action through the doorway.

Make those concrete and the control plane is no longer mysterious.

## Threats and controls

Only threats specific to the control plane are listed. Node and Pod threats
belong to [ch.05](05-node-components.md) and
[Part 01](../01-core-workloads/01-pods.md).

| Threat | Control taught here | Deeper |
|---|---|---|
| A caller with no trusted identity reaches the API server | Authentication: a rejected credential gets `401`; a request with no credential is anonymous, and RBAC still decides | [Part 05 ch.01](../05-security/01-authn-authz-rbac.md) |
| An identity does more than its job needs | Authorization: RBAC denies by default and grants are the only allows; a denied request is shown below | [Part 05 ch.01](../05-security/01-authn-authz-rbac.md) |
| An allowed request creates an unsafe object | Admission: mutating webhooks, then validating checks such as Pod Security `restricted` | [Part 05 ch.02](../05-security/02-pod-security.md) |
| Someone reads Secrets straight from etcd, skipping RBAC | Encryption at rest, and etcd that accepts only client certificates | [Part 03 ch.02](../03-config-and-storage/02-secrets.md) and [Part 05 ch.04](../05-security/04-secrets-and-cluster-hardening.md) for encryption at rest; [Part 05 ch.06](../05-security/06-control-plane-and-node-hardening.md) for the client certificates |

## kube-apiserver: the front door

The API server is a (horizontally scalable, otherwise **stateless**) REST
server. Each one keeps its own watch cache, a copy of the objects, so two of
them can answer the same read differently. On this cluster the API server is
the only control-plane component configured with
etcd client flags, so the policies that guard a write run in its pipeline.
Every `kubectl`, controller, kubelet, and custom client request runs the same
gauntlet:

```mermaid
flowchart LR
    req["Request<br/>(kubectl / controller / kubelet)"]
    subgraph apiserver["kube-apiserver request pipeline"]
        tls["TLS termination"]
        authn["AuthN<br/>who are you?<br/>(cert / token / OIDC)"]
        authz["AuthZ<br/>are you allowed?<br/>(RBAC)"]
        mut["Mutating admission<br/>webhooks / defaulting<br/>(may change object)"]
        sch["Schema validation<br/>+ object validation"]
        val["Validating admission<br/>webhooks / policy<br/>(may reject)"]
        ver["Versioning / conversion<br/>to storage version"]
    end
    etcd[("etcd")]
    resp["Response"]

    req --> tls --> authn --> authz --> mut --> sch --> val --> ver --> etcd
    ver --> resp
    authn -. 401 .-> resp
    authz -. 403 .-> resp
    mut -. webhook deny .-> resp
    val -. policy deny .-> resp
```

Stage by stage:

1. **TLS termination.** All API traffic is TLS. Clients present credentials over
   an encrypted channel.
2. **Authentication (authN): *who are you?*** The request is identified via
   one of several authenticators: client certificates, bearer/service-account
   tokens, or OIDC. Output: a username and groups. A credential that an
   authenticator rejects gets `401`. A request with no credential is anonymous,
   as `system:anonymous` in the group `system:unauthenticated`, when anonymous
   access is on. It is on by default unless the authorization mode is
   `AlwaysAllow`, and authorization then decides what the request may do
   ([anonymous requests](https://kubernetes.io/docs/reference/access-authn-authz/authentication/#anonymous-requests)).
   Kubernetes has no user database. Identity is *asserted by a trusted
   authenticator*.
3. **Authorization (authZ): *are you allowed to do this?*** Given the
   identity and the verb+resource (e.g. `create pods in namespace bookstore`),
   authorizers (primarily **RBAC**) say allow/deny (`403` on deny). Detailed in
   [Part 05 ch.01](../05-security/01-authn-authz-rbac.md).
4. **Mutating admission.** Pluggable controllers and **mutating webhooks** may
   *modify* the object before it's stored: inject defaults, add a sidecar, set
   a default storage class, stamp labels.
5. **Schema & object validation.** The object is decoded and validated against
   the resource's schema and built-in validation (required fields, value
   constraints). Malformed objects are rejected here. A server-side dry run
   (`kubectl apply --dry-run=server`) runs every stage up to validating
   admission and stores nothing, so it also runs Pod Security admission. A
   client-side dry run checks only the file on your machine, which is why it
   can pass a Pod the cluster refuses. [ch.06](06-declarative-api-model.md)
   shows both outcomes.
6. **Validating admission.** **Validating webhooks** and policy engines
   (e.g. ValidatingAdmissionPolicy/CEL, Kyverno, Gatekeeper) get a final
   allow/deny: *no* further mutation, just enforcement (e.g. "deny privileged
   Pods", "image must come from our registry"). Backbone of
   [Pod security](../05-security/02-pod-security.md) and
   [supply chain](../05-security/03-supply-chain.md). Treat this stage as a
   primary security surface: it runs before anything reaches etcd or a node,
   so it is the cheapest, earliest place to say no.
7. **Versioning/conversion & persist.** The object is converted to the
   canonical *storage version* and written to etcd. The response returns.

Two facts to carry. First, **the API server is the component configured with
the etcd client flags**, so writes pass through its pipeline. The Hands-on
shows that the scheduler and controller-manager carry no etcd flags, and that
the controller-manager still mounts the certificates directory that holds the
etcd client key. Second, **mutate-before-validate** is the fixed order. The
[admission docs](https://kubernetes.io/docs/reference/access-authn-authz/extensible-admission-controllers/)
say mutating webhooks run first. A mutating webhook can't sneak past
validation, and a validating webhook sees the final object. The API server
also serves **watches**: long-lived streams that push object changes to
controllers/kubelets; this is the transport that makes the whole
reconciliation architecture work without polling. A watch starts from a
`resourceVersion` and can end with `410 Gone` (see [List and watch on the
wire](#list-and-watch-on-the-wire)).

## etcd: the single source of truth

etcd is a distributed key-value store providing **strong consistency** via the
**Raft** consensus algorithm. It holds *every* Kubernetes object: both the
`spec` (desired) and `status` (observed), under hierarchical keys. If the API
server is the door, etcd is the room everything is kept in.

**Why Raft / why an odd number of members.** etcd runs as a small cluster (3 or
5 members). One member is the elected **leader**; all writes go through it and
are committed only once a **majority (quorum)** has durably persisted them.
This gives all writes one total order, and default reads see that order
(no split-brain). Serializable reads and watches are not linearizable; see
[What a read promises](#what-a-read-promises). The cluster survives minority
failures:

| etcd members | Quorum (majority) | Failures tolerated |
|---|---|---|
| 1 | 1 | 0 (no HA: any loss = outage) |
| 3 | 2 | 1 |
| 5 | 3 | 2 |
| 4 | 3 | 1 (no better than 3: *worse* odds, more cost) |

Even numbers gain nothing (quorum still needs a majority) while increasing the
chance that *some* member is down → **always use an odd number**, almost always
3 (5 for very large clusters). Beyond ~5, write latency from cross-member
replication outweighs the marginal availability.

Consequences you must operate around:

- **etcd is the cluster.** Lose every etcd member without a backup and the
  cluster's entire desired state is gone; Pods may keep running, but you can
  never reconstruct or change anything. **Back up etcd** (snapshots) and
  **test restore**, [Part 08 ch.02](../08-day-2-operations/02-backup-and-dr.md).
  A snapshot holds the same plain-text Secrets, so store it with the same care
  as etcd itself.
- **Secrets are plain text in etcd by default.** The API server writes a
  `Secret` to etcd with no at-rest encryption. The base64 in
  `kubectl get secret -o yaml` is an encoding for JSON transport, not
  protection. The Hands-on reads a Secret's value straight out of etcd. Anyone
  who can read etcd reads every Secret, and that path skips RBAC entirely.
  Encryption at rest is set with an `EncryptionConfiguration` passed to the
  API server. Its first provider encrypts what is written, and the default
  `identity` provider does not encrypt
  ([upstream guide](https://kubernetes.io/docs/tasks/administer-cluster/encrypt-data/)).
  The setup is in
  [secrets at rest](../05-security/04-secrets-and-cluster-hardening.md).
- **Guard etcd access.** On the kind cluster, etcd runs with
  `--client-cert-auth=true` and `--peer-client-cert-auth=true`, so a client
  without a certificate its CA signed is refused. Raw access to etcd is raw
  access to *everything*. Checking those flags is part of
  [control plane and node hardening](../05-security/06-control-plane-and-node-hardening.md).
- **etcd is latency-sensitive.** It wants fast, low-jitter disks (SSD) and a
  low-latency network between members. Slow etcd disks are a classic cause of a
  sluggish or flapping control plane.

## kube-scheduler: what it decides

The scheduler has exactly one job: for each Pod that has no node assigned
(`spec.nodeName` empty), choose the best node, and **only write that choice**.
It does **not** start containers (that's the kubelet); it makes a *placement
decision* and records it as a Binding.

Each Pod is scheduled in two phases:

1. **Filtering (feasibility).** Eliminate nodes that *cannot* run the Pod:
   insufficient allocatable CPU/memory for the Pod's **requests**, unsatisfied
   `nodeSelector`/affinity, `taints` not tolerated, unmet topology constraints,
   no matching volume zone, etc. Result: the set of feasible nodes.
2. **Scoring (preference).** Rank the feasible nodes with weighted plugins
   (spread across nodes/zones, pack vs. balance, image already present,
   affinity preferences, etc.). Highest score wins (ties broken randomly).

Then it issues a **Binding** (sets `pod.spec.nodeName`) via the API server. The
kubelet on that node, watching for its Pods, takes it from there. Note this
crucial design choice: scheduling decisions use the Pod's resource **requests**,
not actual usage, so requests are a *scheduling contract*, which is why
[resources & QoS](../01-core-workloads/03-resources-and-qos.md) matters so much.
The scheduler is also pluggable (the scheduling framework / multiple profiles);
the full mechanics, affinity, taints, priority and preemption are
[Part 04](../04-scheduling/01-scheduler-and-nodes.md).

## kube-controller-manager: the control loops

A single binary that runs **many independent controllers**, each an autonomous
[reconciliation loop](06-declarative-api-model.md) over one slice of state.
They never call each other; each watches the API server and acts through it.

```mermaid
flowchart TB
    api["kube-apiserver (watch + update)"]
    subgraph kcm["kube-controller-manager (many loops, one process)"]
        rs["ReplicaSet controller<br/>actual Pods → desired count"]
        dep["Deployment controller<br/>drive rollout via ReplicaSets"]
        node["Node controller<br/>node NotReady → evict/reschedule"]
        job["Job / CronJob controller<br/>run-to-completion / schedule"]
        ep["EndpointSlice controller<br/>Service → healthy Pod IPs"]
        sa["ServiceAccount / token, PV, namespace, … controllers"]
    end
    api <--> rs
    api <--> dep
    api <--> node
    api <--> job
    api <--> ep
    api <--> sa
```

Representative loops (each is "observe desired vs. actual → act → repeat"):

- **ReplicaSet controller**: sees a ReplicaSet wants N Pods, counts how many
  exist, creates/deletes to converge. (This is *literally* the self-healing of
  [ch.01](01-why-kubernetes.md).)
- **Deployment controller**: manages ReplicaSets to perform rolling updates
  and rollbacks ([Deployments](../01-core-workloads/04-replicasets-and-deployments.md)).
- **Node controller**: watches node heartbeats; on a node going `NotReady`,
  marks it and triggers eviction/rescheduling of its Pods after grace periods.
- **Job/CronJob controllers**: drive run-to-completion and scheduled workloads
  ([Jobs](../01-core-workloads/07-jobs-and-cronjobs.md)).
- **EndpointSlice controller**: keeps a Service's backend Pod-IP set current
  so kube-proxy can route ([Services](../02-networking/02-services.md)).
- Plus ServiceAccount/token, PersistentVolume binder, namespace, and others.

Two operational facts: controllers acquire a **leader lease** so that with
multiple controller-manager replicas, normally one is active (others stand by);
this is how the controller layer is HA. The Lease does not fence a paused
holder, so reconciles must be idempotent and writes conditional on
`resourceVersion` ([Part 11
ch.08](../11-advanced-production-patterns/08-ha-control-plane-and-etcd.md),
section 6). And because
loops are level-triggered with periodic resync, a controller that crashes loses
nothing: on restart it re-observes current state and resumes converging.

## cloud-controller-manager: the cloud glue

Cloud-specific controllers were split out so core Kubernetes stays
provider-agnostic. On a managed/cloud cluster the **cloud-controller-manager**
runs the loops that touch the provider's API:

- **Service controller**: provisions a real cloud load balancer for a
  `Service` of type `LoadBalancer` and keeps its targets in sync.
- **Node controller (cloud)**: labels nodes with region/zone/instance-type and
  removes Node objects when the underlying instance is deleted.
- **Route controller**: programs the VPC/network routes for Pod traffic where
  the network model needs it.
- Volume/attach integration via CSI for cloud disks.

On a **local kind/k3d cluster there is no cloud-controller-manager** (or it's a
stub), which is exactly why `Service` type `LoadBalancer` stays `<pending>`
locally and you use port-forward/NodePort instead
([ch.07](07-local-cluster-setup.md),
[Part 02](../02-networking/02-services.md)).

## Control-plane HA topology

A single control-plane node is a single point of failure for *changes*. HA runs
the components redundantly. The decisive choice is **where etcd lives**:

```mermaid
flowchart TB
    subgraph stacked["Stacked etcd (kubeadm default)"]
        direction TB
        lb1["LB / VIP : :6443"]
        subgraph cpA["control-plane node 1"]
            a1["apiserver"]; c1["ctrl-mgr*"]; s1["scheduler*"]; e1[("etcd")]
        end
        subgraph cpB["control-plane node 2"]
            a2["apiserver"]; c2["ctrl-mgr*"]; s2["scheduler*"]; e2[("etcd")]
        end
        subgraph cpC["control-plane node 3"]
            a3["apiserver"]; c3["ctrl-mgr*"]; s3["scheduler*"]; e3[("etcd")]
        end
        lb1 --> a1 & a2 & a3
        e1 --- e2 --- e3
    end

    subgraph external["External etcd (isolated)"]
        direction TB
        lb2["LB / VIP : :6443"]
        subgraph cpX["control-plane nodes (apiserver/ctrl-mgr*/scheduler*)"]
            x1["node 1"]; x2["node 2"]; x3["node 3"]
        end
        subgraph etcdC["dedicated etcd cluster"]
            ee1[("etcd")]; ee2[("etcd")]; ee3[("etcd")]
        end
        lb2 --> x1 & x2 & x3
        cpX --> etcdC
        ee1 --- ee2 --- ee3
    end
```

`*` = controller-manager and scheduler run on every node but only the
**leader-elected** instance is active; the API server is **active/active**
behind a load balancer or virtual IP (it's stateless, so all replicas serve).

- **Stacked etcd**: etcd runs *on* the same nodes as the API server (kubeadm
  default). Fewer machines, simpler. Downside: a node loss removes *both* an
  API server *and* an etcd member; the failure domains are coupled. Good for
  most clusters; 3 control-plane nodes tolerate 1 loss.
- **External etcd**: etcd is its own dedicated cluster, separate from the API
  server nodes. More machines and operational surface, but etcd and the API
  server fail independently and etcd can be sized/tuned in isolation. Preferred
  for large or high-stakes clusters.

Sizing rule of thumb: **3 control-plane nodes** (tolerate 1 failure), **5** for
very large/critical clusters; etcd member count **odd** (3 or 5) for quorum;
API servers behind an LB/VIP; controller-manager & scheduler rely on leader
election so redundancy is safe.

## Hands-on with the Bookstore

This chapter is internals, and the first Bookstore manifest arrives in
[ch.06](06-declarative-api-model.md). But you can *watch the control plane
think*. The steps need a cluster, so run them after
[ch.07](07-local-cluster-setup.md) builds one. They show a denied request, and
a Secret read back out of etcd.

The workload is a stand-in: the pause image that holds a Pod's network
namespace. It is pinned by digest, with the tag in a comment, and it runs under
the baseline. Save this as `demo.yaml`:

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: control-plane-lab
  labels:
    pod-security.kubernetes.io/enforce: restricted
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: demo-sa
  namespace: control-plane-lab
automountServiceAccountToken: false
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: demo
  namespace: control-plane-lab
spec:
  replicas: 3
  selector:
    matchLabels:
      app: demo
  template:
    metadata:
      labels:
        app: demo
    spec:
      serviceAccountName: demo-sa
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65535
        runAsGroup: 65535
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: pause
          # registry.k8s.io/pause:3.9
          image: registry.k8s.io/pause@sha256:7031c1b283388d2c2e09b57badb803c05ebed362dc88d84b480cc47f72a21097
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          resources:
            requests: { cpu: 10m, memory: 16Mi }
            limits: { memory: 32Mi }
          volumeMounts:
            - name: tmp
              mountPath: /tmp
      volumes:
        - name: tmp
          emptyDir: {}
```

The namespace label asks Pod Security Admission to reject any Pod that breaks
the `restricted` profile. The baseline fields stop the Pod from running as root
or with extra privileges, keep its filesystem read-only except `/tmp`, give it
its own ServiceAccount with no token mounted, cap its memory, and pin the image
so its bytes cannot change under a tag. [01.01](../01-core-workloads/01-pods.md#baseline)
explains each field against its threat.

Apply it and watch the ReplicaSet controller converge actual Pods to desired:

```sh
kubectl apply -f demo.yaml
kubectl -n control-plane-lab rollout status deployment/demo --timeout=120s
kubectl -n control-plane-lab get pods -l app=demo
```

<!-- gate: output -->
```text
# ...
deployment.apps/demo created
```

<!-- gate: output -->
```text
# ...
deployment "demo" successfully rolled out
```

<!-- gate: output -->
```text
NAME                    READY   STATUS    RESTARTS   AGE
demo-769bc68ff8-4q8vb   1/1     Running   0          26s
demo-769bc68ff8-htlf6   1/1     Running   0          26s
demo-769bc68ff8-jw7rq   1/1     Running   0          26s
```

Delete one Pod. The ReplicaSet controller sees the count is short and creates a
replacement, so the deleted name is gone and a new one has taken its place.

```sh
POD=$(kubectl -n control-plane-lab get pods -l app=demo -o jsonpath='{.items[0].metadata.name}')
kubectl -n control-plane-lab delete pod "$POD" --wait=true
kubectl -n control-plane-lab rollout status deployment/demo --timeout=120s
kubectl -n control-plane-lab get pods -l app=demo
```

<!-- gate: output -->
```text
NAME                    READY   STATUS    RESTARTS   AGE
demo-769bc68ff8-htlf6   1/1     Running   0          38s
demo-769bc68ff8-jw7rq   1/1     Running   0          38s
demo-769bc68ff8-wnqxj   1/1     Running   0          11s
```

Now the control plane itself: its health gates, its components, and the
leases that name the active controller-manager and scheduler.

```sh
# The API server's own health gates (the pipeline's readiness)
kubectl get --raw='/readyz?verbose' | tail -1

# Control-plane components (on kind they run as Pods in kube-system)
kubectl -n kube-system get pods -l tier=control-plane

# Who is the active (leader-elected) controller-manager / scheduler?
kubectl -n kube-system get lease
```

<!-- gate: output -->
```text
readyz check passed
```

<!-- gate: output -->
```text
NAME                                             READY   STATUS    RESTARTS        AGE
etcd-lab-control-plane                      1/1     Running   0               9h
kube-apiserver-lab-control-plane            1/1     Running   1 (7h14m ago)   9h
kube-controller-manager-lab-control-plane   1/1     Running   22 (8m5s ago)   9h
kube-scheduler-lab-control-plane            1/1     Running   22 (8m1s ago)   9h
```

<!-- gate: output -->
```text
NAME                                   HOLDER                                                                      AGE
# ...
kube-controller-manager                lab-control-plane_5f0bc5a0-01c7-4117-99a7-7a3e289f064a                 9h
kube-scheduler                         lab-control-plane_5fbd5113-9d98-4a9d-8008-7c03a039277e                 9h
```

Next, authorization, with one request that should pass and one that is denied
on purpose.

```sh
# Allowed: the admin identity can create Pods here
kubectl auth can-i create pods --namespace control-plane-lab

# Deliberate denial: the reader ServiceAccount has no RoleBinding, so the API
# server refuses its read
kubectl -n control-plane-lab get secrets --as=system:serviceaccount:control-plane-lab:reader
```

<!-- gate: output -->
```text
yes
```

<!-- gate: output -->
```text
Error from server (Forbidden): secrets is forbidden: User "system:serviceaccount:control-plane-lab:reader" cannot list resource "secrets" in API group "" in the namespace "control-plane-lab"
```

The second request is a real read, sent as the reader ServiceAccount. The API
server finds no RoleBinding that grants it and returns `403 Forbidden`. The
read is refused in the authorization stage, so it never reaches etcd.

Which control-plane components carry etcd client flags? Only the API server
does on this cluster. The flags are only part of the answer. The certificates
directory on the node holds the API server's etcd client key, and the
controller-manager Pod mounts that directory too. The next blocks show the
mounts and the directory.

```sh
for c in kube-apiserver kube-controller-manager kube-scheduler; do echo "$c: $(kubectl -n kube-system get pod -l component=$c -o jsonpath='{.items[0].spec.containers[0].command}' | grep -o -- '--etcd-[a-z]*' | sort -u | tr '\n' ' ')"; done
```

<!-- gate: output -->
```text
kube-apiserver: --etcd-cafile --etcd-certfile --etcd-keyfile --etcd-servers 
kube-controller-manager: 
kube-scheduler: 
```

Which host paths does each control-plane Pod mount? The scheduler mounts only its
own kubeconfig. The controller-manager mounts the certificates directory.

```sh
for c in kube-apiserver kube-controller-manager kube-scheduler; do echo "$c: $(kubectl -n kube-system get pod -l component=$c -o jsonpath='{.items[0].spec.volumes[*].hostPath.path}')"; done
```

<!-- gate: output -->
```text
kube-apiserver: /etc/ssl/certs /etc/ca-certificates /etc/kubernetes/pki /usr/local/share/ca-certificates /usr/share/ca-certificates
kube-controller-manager: /etc/ssl/certs /etc/ca-certificates /etc/kubernetes/pki /etc/kubernetes/controller-manager.conf /usr/local/share/ca-certificates /usr/share/ca-certificates
kube-scheduler: /etc/kubernetes/scheduler.conf
```

The certificates directory lives on the control-plane node, not inside the Pod.
List its file names from the node's container (names only, no key material is
printed):

```sh
docker exec <kind node container> ls /etc/kubernetes/pki
```

<!-- gate: output -->
```text
apiserver-etcd-client.crt
apiserver-etcd-client.key
apiserver-kubelet-client.crt
apiserver-kubelet-client.key
apiserver.crt
apiserver.key
ca.crt
ca.key
etcd
front-proxy-ca.crt
front-proxy-ca.key
front-proxy-client.crt
front-proxy-client.key
sa.key
sa.pub
```

`apiserver-etcd-client.key` is the API server's etcd client key. The
controller-manager Pod mounts the same directory, so that key is on its
filesystem as well. Only the flags name the key, but the mount is what decides
who can reach it, so the flag check is not a proof of which Pods hold it.

A zero below means the API server has no `--encryption-provider-config` flag,
so no encryption at rest is configured on this cluster.

```sh
kubectl -n kube-system get pod -l component=kube-apiserver -o jsonpath='{.items[0].spec.containers[0].command}' | grep -c encryption-provider-config
```

<!-- gate: output -->
```text
0
```

etcd itself is set to refuse clients without a certificate it trusts:

```sh
kubectl -n kube-system get pod -l component=etcd -o jsonpath='{.items[0].spec.containers[0].command}' | grep -o -- '[a-z-]*client-cert-auth=[a-z]*'
```

<!-- gate: output -->
```text
--client-cert-auth=true
--peer-client-cert-auth=true
```

Now a Secret. Create it, read it back through the API, then read the same
object from etcd. The etcd read goes around the API server, so run it only on a
cluster you own.

```sh
kubectl -n control-plane-lab create secret generic demo-token --from-literal=token=demo-not-a-credential-7731
kubectl -n control-plane-lab get secret demo-token -o jsonpath='{.data.token}' | base64 -d; echo
```

<!-- gate: output -->
```text
secret/demo-token created
```

<!-- gate: output -->
```text
demo-not-a-credential-7731
```

The API returned the value base64-encoded, and `base64 -d` undid that. base64
is a transport encoding, not protection. The etcd pod has a certificate signed
by etcd's CA, which etcd accepts from clients, so the next read runs there:

```sh
ETCD=$(kubectl -n kube-system get pod -l component=etcd -o name)
kubectl -n kube-system exec "$ETCD" -- etcdctl --endpoints=https://127.0.0.1:2379 --cacert=/etc/kubernetes/pki/etcd/ca.crt --cert=/etc/kubernetes/pki/etcd/server.crt --key=/etc/kubernetes/pki/etcd/server.key get /registry/secrets/control-plane-lab/demo-token --print-value-only | grep -a -o 'demo-not-a-credential-[0-9]*'
```

<!-- gate: output -->
```text
demo-not-a-credential-7731
```

The value is in plain text in etcd. The grep prints only the match from the raw
bytes. Anyone with this access reads every Secret in the cluster, and RBAC never
gets a say. Encryption at rest makes the same read return ciphertext instead;
setting it up is in [Part 05 ch.04](../05-security/04-secrets-and-cluster-hardening.md).

Clean up. Deleting the namespace removes the Deployment, its Pods and the Secret.

```sh
kubectl delete namespace control-plane-lab --wait=true
```

Mapping back to the Bookstore: when you later `kubectl apply` the `catalog`
Pod, it traverses **exactly the API request pipeline above** (authN→authZ→
admission→validation→etcd), the **scheduler** filters/scores your kind nodes to
place it, and a **controller** (once it's a Deployment) keeps it at the desired
replica count. The deep model here is what makes those later chapters
"obvious".

## List and watch on the wire

The Secret step read one object. This section reads the traffic behind the
two things a controller and kubectl do all the time: list a collection, and
watch it for changes. It runs in its own namespace, `p00-04-watch`, and
starts no Pod, so it does not need the `demo.yaml` of the first lab.

### Run it

> **Lab, tier A.** One kind node, no Pods. Run it only against a cluster you
> own. From the repository root, run
> [`labs/00-04-watch.sh`](../examples/security-lab/labs/00-04-watch.sh):

```sh
bash full-guide/examples/security-lab/labs/00-04-watch.sh
```

The script refuses to run unless the current context is named `kind-*`, the
Docker engine is local and the namespace `p00-04-watch` does not exist yet.
It creates that namespace, compacts etcd once, and removes the namespace on
exit, but only a namespace it made itself. Its output is the second
recording in `examples/security-lab/evidence/00-04.txt`, steps 6b to 6i, and
every output block below is quoted from it, with `# ...` where lines are cut.

The section [What a read promises](#what-a-read-promises) adds no recording
and no script. Its claims are cited to the upstream docs and source, and it
reads steps 6c and 6h of this same transcript.

What ran: a fresh one-node kind cluster from
`examples/security-lab/kind/cluster-restricted-default.yaml`, on a lab
host with 4 vCPU and about 7 GiB of memory. The versions were kind v0.33.0 and node Kubernetes v1.37.0. The
script prints the client versions first.

```sh
kubectl version --client | head -1; curl --version | head -1 | cut -d' ' -f1,2; jq --version
```

<!-- gate: output -->
```text
Client Version: v1.37.2
curl 8.18.0
jq-1.8.1
```

etcd ran with `--unsafe-no-fsync`, so treat the cluster as disposable.
The script ends with `set +e` and an `echo`, so its exit status says nothing
about whether a step worked. Read the output.

What did not work the first time. Earlier runs fixed the script:

- The first run grepped `kubectl -v=8` output with the old log format. In
  1.37 the lines read `"Request" verb=... url=...`.
- The first two runs counted lists with the wrong metric labels. The series
  `apiserver_storage_list_total` has a `storage` label, `watchcache` or
  `etcd`, and the script now prints by label.
- The first run assumed that `etcdctl compact` alone would produce a
  `410 Gone`. It did not, because the watch cache kept answering. The
  script now waits 80 seconds and writes 120 times, and the section says why.
- The script now prints the tool versions, makes a plain `kubectl get
  --raw` request, asks again 20 seconds after the compaction, and refuses to
  run if its namespace already exists.

The script waits on purpose: 20 seconds after the compaction, and 80 seconds
in the 410 step. The curl examples use `kubectl proxy`, so they need no
token. A ServiceAccount token, and the
429 with `Retry-After` that an overloaded API server returns, are in
[11.03](../11-advanced-production-patterns/03-api-priority-and-fairness.md).
The watch cache and `--chunk-size` are in
[11.09](../11-advanced-production-patterns/09-performance-and-scalability.md).

The lab starts from a namespace at the `restricted` level and twelve
ConfigMaps. Three of them carry the label `watched=yes`.

```sh
kubectl apply -f - <<EOF
apiVersion: v1
kind: Namespace
metadata:
  name: p00-04-watch
  labels:
    pod-security.kubernetes.io/enforce: restricted
EOF
for i in 01 02 03 04 05 06 07 08 09 10 11 12; do kubectl -n "$NS" create configmap "cm-$i" --from-literal=n="$i"; done
kubectl -n "$NS" label configmap cm-01 cm-02 cm-03 watched=yes
```

<!-- gate: output -->
```text
namespace/p00-04-watch created
configmap/cm-01 created
# ...
configmap/cm-12 created
configmap/cm-01 labeled
configmap/cm-02 labeled
configmap/cm-03 labeled
```

The script sets `NS=p00-04-watch`. A namespace also holds the
`kube-root-ca.crt` ConfigMap, so a list returns 13 items.

The footprint comes last. The node container used 573.5 MiB when the run
ended, with no Pod of the lab's own. The script also prints the host's
memory pressure, which exists only on Linux: on a Mac with Docker Desktop
the file is missing and the script prints nothing for it. Its totals depend
on the host, so only the first line is quoted.

```sh
NODE=$(kubectl get nodes -o jsonpath='{.items[0].metadata.name}')
docker stats --no-stream --format 'node container: {{.MemUsage}} memory, {{.CPUPerc}} cpu' "$NODE"
cat /proc/pressure/memory 2>/dev/null || true
```

<!-- gate: output -->
```text
node container: 573.5MiB / 7.134GiB memory, 13.46% cpu
# ...
```

### The requests behind kubectl

Start with what kubectl sends. At `-v=6` kubectl prints the resources it
requests. `-v=7` adds the request headers, `-v=8` adds the request
contents, and `-v=9` stops truncating them (kubectl quick reference).

```sh
kubectl -n "$NS" get configmaps -v=8 2>&1 | grep -E 'verb=|Accept:' | sed -E 's#^I[0-9]+ [0-9:.]+ +[0-9]+ round_trippers.go:[0-9]+\] ##; s#https://[^/]+#https://<apiserver>#; s# milliseconds=[0-9]+##'
```

<!-- gate: output -->
```text
"Request" verb="GET" url="https://<apiserver>/api/v1/namespaces/p00-04-watch/configmaps?limit=500" headers=<
    Accept: application/json;as=Table;v=v1;g=meta.k8s.io,application/json;as=Table;v=v1beta1;g=meta.k8s.io,application/json
```

The request asks for `limit=500`, which is the `--chunk-size` default for
kubectl. Its `Accept` header asks for a `Table`, so the server builds the
columns itself.

`kubectl get --raw` sends one request and prints the body. It uses
kubectl's own credentials, so it needs no proxy and no token. This one asks
for a page of five ConfigMaps.

```sh
kubectl get --raw "/api/v1/namespaces/$NS/configmaps?limit=5" | jq -c '{rv: .metadata.resourceVersion, items: (.items|length), remaining: .metadata.remainingItemCount, has_continue: (.metadata.continue != null)}'
```

<!-- gate: output -->
```text
{"rv":"601","items":5,"remaining":8,"has_continue":true}
```

The server returned 5 of the 13 items, the version the list was read at, an
estimate of 8 left, and a `continue` token. The section on pages reads the
same query with curl.

Next, a proxy, so the rest of the section can use curl. `--port=0` picks a
free port, and the script reads it from the log. The proxy listens on
`127.0.0.1` only and uses kubectl's own credentials, which here are the
cluster admin's. Any local process can use that port while the lab runs, so
run the lab on a machine you do not share.

```sh
kubectl proxy --port=0 > "$work/proxy.log" 2>&1 &
PROXY_PID=$!
sleep 3
cat "$work/proxy.log"
P="http://127.0.0.1:$(sed -n 's#.*127\.0\.0\.1:\([0-9]*\).*#\1#p' "$work/proxy.log")"
curl -sS "$P/api" | jq -c '{kind, versions}'
curl -sS "$P/apis" | jq -r '.groups | length | "API groups served: \(.)"'
```

<!-- gate: output -->
```text
Starting to serve on 127.0.0.1:38853
{"kind":"APIVersions","versions":["v1"]}
API groups served: 21
```

`/api` lists the core group, which is `v1` only. `/apis` lists the named
groups, 21 of them on this cluster. The script sets `$work` to a scratch
directory that it removes on exit.

### Reading a list

A list takes a `resourceVersion` and a `resourceVersionMatch`. Together
they say how fresh the answer must be. The API docs define these meanings
for a list:

| `resourceVersion` | `resourceVersionMatch` | What the server returns |
|-------------------|------------------------|-------------------------|
| unset | unset | Most Recent: the current state |
| `"0"` | unset | Any: a version from the cache, possibly stale |
| an exact value | `NotOlderThan` | Not older than that version; may be newer |
| an exact value | `Exact` | Exactly that version, or 410 Gone if not kept |
| unset | `Exact` or `NotOlderThan` | 422 Invalid: a match needs a version |
| `"0"` | `Exact` | Invalid |
| `"0"` | `NotOlderThan` | Any |
| an exact value, with `limit` and no `continue` | unset | Exact, not Not older than |

Most Recent is a quorum read in principle. With etcd 3.4.31 or later, or
3.5.13 or later, Kubernetes 1.37 serves it from the watch cache instead,
using etcd progress notifications. That is the `ConsistentListFromCache`
gate. It was alpha in 1.28, beta in 1.31 and stable in 1.34, and 1.37 removed
the gate (CHANGELOG-1.37), so the behaviour has no switch. This describes 1.37
as of 2026-12-12. A first
page with `limit` is served the same way, as the counts below show.

The last row is easy to trip over. With no `resourceVersionMatch`, an
exact `resourceVersion` means Not older than, but adding `limit` turns it
into Exact (api-concepts, "resourceVersionMatch and paging parameters for
list"; `ShouldDelegateList` in `cacher/delegator/interface.go` labels it
"Legacy exact match"). So a request of `resourceVersion=N&limit=500` is an
Exact read, which can answer 410 when version N has gone. Always set `resourceVersionMatch` when you set
`resourceVersion`.

```sh
counts() { printf 'ConfigMap lists served by: %s\n' "$(kubectl get --raw /metrics | grep -E '^apiserver_storage_list_total\{.*resource="configmaps"' | sed -E 's/.*storage="([^"]*)".* ([0-9]+)$/\1=\2/' | tr '\n' ' ' | sed 's/ *$//')"; }
BASE="$P/api/v1/namespaces/$NS/configmaps"
counts
echo "-- resourceVersion unset"; curl -sS "$BASE" | jq -c '{rv: .metadata.resourceVersion, items: (.items|length)}'
counts
echo "-- resourceVersion=0"; curl -sS "$BASE?resourceVersion=0" | jq -c '{rv: .metadata.resourceVersion, items: (.items|length)}'
counts
echo "-- limit=5, resourceVersion unset"; curl -sS "$BASE?limit=5" | jq -c '{rv: .metadata.resourceVersion, items: (.items|length)}'
counts
```

<!-- gate: output -->
```text
ConfigMap lists served by: watchcache=2
-- resourceVersion unset
{"rv":"605","items":13}
ConfigMap lists served by: watchcache=3
-- resourceVersion=0
{"rv":"605","items":13}
ConfigMap lists served by: watchcache=4
-- limit=5, resourceVersion unset
{"rv":"608","items":5}
ConfigMap lists served by: watchcache=5
```

Each count line prints the total so far. The first count, 2, covers the two
lists made so far: the one kubectl made and the `--raw` page above. Each
curl list adds one, and all of them went to the watch cache. None went to
etcd. The last version is 608, not 605, because another write landed in
between.

Next the lab patches one ConfigMap and asks for the old version again. The
last request is a deliberate mistake, a match with no version.

```sh
R0=$(curl -sS "$BASE" | jq -r .metadata.resourceVersion)
kubectl -n "$NS" patch configmap cm-04 --type merge -p '{"data":{"n":"04b"}}'
R1=$(curl -sS "$BASE" | jq -r .metadata.resourceVersion)
echo "before the patch the list was at $R0, after it at $R1"
echo "-- NotOlderThan the old version"; curl -sS "$BASE?resourceVersion=$R0&resourceVersionMatch=NotOlderThan" | jq -c '{rv: .metadata.resourceVersion, items: (.items|length)}'
echo "-- Exact at the old version"; curl -sS "$BASE?resourceVersion=$R0&resourceVersionMatch=Exact" | jq -c '{rv: .metadata.resourceVersion, n04: (.items[] | select(.metadata.name == "cm-04") | .data.n)}'
echo "-- Exact without a resourceVersion"; curl -sS "$BASE?resourceVersionMatch=Exact" | jq -c '{code, reason, message}'
export R0 R1
```

<!-- gate: output -->
```text
configmap/cm-04 patched
before the patch the list was at 608, after it at 609
-- NotOlderThan the old version
{"rv":"609","items":13}
-- Exact at the old version
{"rv":"608","n04":"04"}
-- Exact without a resourceVersion
{"code":422,"reason":"Invalid","message":"ListOptions.meta.k8s.io \"\" is invalid: resourceVersionMatch: Forbidden: resourceVersionMatch is forbidden unless resourceVersion is provided"}
```

`NotOlderThan` at 608 returned the list at 609, which is the current state.
`Exact` at 608 returned the old value of `cm-04`, even though the cluster
had moved on. The 422 is the server's answer to a match with no version.

Since 1.35, orderable resource versions are a conformance requirement for
built-in and custom resources, so versions of one resource type compare as
integers. Pass them back unmodified. An extension API server may use values
that only compare for equality. The
`apiserver_storage_list_total` metric behind the counts is alpha, and
[11.09](../11-advanced-production-patterns/09-performance-and-scalability.md)
already reads it.

### What a read promises

The tables above say which version comes back. They do not say which store
answered, or what the client may rely on. The docs name three levels: Most
Recent (version unset), Any (`0`) and Not older than (any other version). They
are defined in the API concepts section
[Semantics for get and list](https://kubernetes.io/docs/reference/using-api/api-concepts/#semantics-for-get-and-list).

The table below is the 1.37 answer, checked on 2026-12-21 from the source and
the docs. Step 6c counted the list rows. The get rows, the 504 and the 429 were
not run.

| Request | Answered by | If it cannot answer |
|---|---|---|
| list, version unset | watch cache | etcd after 3 s |
| get, version unset | etcd | no cache read at all |
| get or list at `"0"` | watch cache | any version it holds |
| get at N, list NotOlderThan N | watch cache | 504 after 3 s (docs) |
| list Exact N, continue token | cache snapshot | etcd, else 410 |

A list with the version unset reads the current revision from etcd with a
quorum range request that returns no data. It then waits for the watch cache to
reach that revision and serves the list from the cache. If the cache does not
get there in 3 s, the list falls back to etcd. The alpha gate
`ConsistentListFromCacheSkipTimeoutFallback` (1.37, off by default) answers 429
with a 1 s retry instead. KEP-2340 describes the algorithm, and
[11.09](../11-advanced-production-patterns/09-performance-and-scalability.md)
covers its cost. A get with the version unset is served by etcd, because a
consistent GET is not served from the cache. Step 6c's three cache reads, with
no version, with `"0"` and with `limit=5`, all went to the cache.

A get or NotOlderThan list at a version the cache has not reached waits up to
3 s, in `blockTimeout` in `cacher/watch_cache.go`. Then it fails with "Too large
resource version". The docs give 504 for that error. This guide did not check
the status code in the source, and the lab never sent such a request. Exact and
continue tokens go to a cache snapshot when one exists, else to etcd. A version
that has been compacted gives 410 Gone, which step 6h shows for an Exact list.
Step 6c ran NotOlderThan and Exact at 608: the first returned 609, the current
state, and the second returned the old value of `cm-04`.

The closing count in step 6h reads `etcd=2 watchcache=23`. It is the only etcd
entry in the transcript's counts, and the transcript does not say which of the
step's requests went there. One rule sits under all of this: a consistent LIST
needs etcd's quorum for the revision read, while a `"0"` read from a ready cache
does not. The 11.08 run in step 9a, which has no quorum, is linked here and not
repeated.
[11.08](../11-advanced-production-patterns/08-ha-control-plane-and-etcd.md)
words the cause of its timeouts, and this section does not restate it.

**What a controller can rely on.** The docs and the source give these three.

- Versions compare only within one resource type. A Pod and a Deployment cannot
  be compared
  ([Resource versions](https://kubernetes.io/docs/reference/using-api/api-concepts/#resource-versions)).
- A conditional write with a stale version is refused with 409 Conflict. A
  decision made from an old read and committed with that version cannot
  overwrite a newer write. See
  [11.14](../11-advanced-production-patterns/14-controller-engineering-and-testing.md)
  "Conflicts", and question 3 of Test your understanding below.
- A list's version is where its watch starts; the relist in step 6h does this by
  hand. An item's version says when that item last changed, not how fresh the
  read was. Not older than guarantees the collection's version, not the items'
  versions.

**What it cannot rely on.** Each of these needs a precondition, a floor or a
second read.

- A `"0"` read is not monotonic. Behind a load balancer, two reads can reach two
  API servers with two caches, and the second can be older. The client-go
  reflector guards against this (`reflector.go`, v0.37.0): it relists at the
  last version it saw, it asks for `"0"` only on the first list, it turns paging
  off so the list is served from the cache, and it relists at the empty version
  after a 410 or a too-large error. The lab cannot show a rewind, because kind
  has one API server.
- Your own write is visible to the next cached read. This is an inference, not
  a quoted rule: the write's response carries the object at its new version, and
  Not older than returns data at least that new. So pass that version as the
  floor of the next list, or ask for a Most Recent read. The controller-runtime
  version of this is in
  [11.14](../11-advanced-production-patterns/14-controller-engineering-and-testing.md)
  "Read-your-writes in controller-runtime".
- There is no single point in time across kinds. Versions of two kinds do not
  compare, each informer is its own stream, and etcd "does not ensure
  linearizability for watch operations". Clients are expected to check the
  revision of each event.
- A read-then-act with no precondition is not protected by any read level. Count
  the Pods, then create one, and a second writer can do the same. Use a write
  that carries the version it read, which the server refuses with 409 if the
  object has moved on.

**etcd's own levels.** etcd reads are linearizable by default. A serializable
read "may access stale data with respect to quorum", and it is opt-in. In
[11.08](../11-advanced-production-patterns/08-ha-control-plane-and-etcd.md) a
member cut off from the quorum refuses the default read and still answers a
read with `--consistency=s`. Defining these terms by what a client can observe,
and checking a recorded history for them under a partition, is the work of
11.16 <!-- link-later: 11.16 -->.

### Watching by hand

A watch is the same URL with `watch=true`. The server keeps the response
open and writes one JSON event per change.

```sh
curl -sSN -D "$work/w.hdr" "$BASE?watch=true&resourceVersion=$R1&timeoutSeconds=6" > "$work/w.out" &
W=$!
sleep 1
kubectl -n "$NS" create configmap cm-13 --from-literal=n=13
kubectl -n "$NS" patch configmap cm-13 --type merge -p '{"data":{"n":"13b"}}'
kubectl -n "$NS" delete configmap cm-13
wait $W
grep -i -E '^HTTP|transfer-encoding|content-type' "$work/w.hdr"
jq -c '{type, name: .object.metadata.name, rv: .object.metadata.resourceVersion}' "$work/w.out"
```

<!-- gate: output -->
```text
HTTP/1.1 200 OK
Content-Type: application/json
Transfer-Encoding: chunked
{"type":"ADDED","name":"cm-13","rv":"612"}
{"type":"MODIFIED","name":"cm-13","rv":"613"}
{"type":"DELETED","name":"cm-13","rv":"614"}
```

The answer is `HTTP/1.1 200 OK` with `Transfer-Encoding: chunked`. Each
change is one event. ADDED, MODIFIED and DELETED each carry the object's
own `resourceVersion`, and the next watch can start from that version.

The three start modes differ.

```sh
for q in "" "&resourceVersion=0" "&resourceVersion=$R1"; do
  echo "-- watch$q"
  curl -sSN "$BASE?watch=true$q&timeoutSeconds=2" | jq -r .type | sort | uniq -c | tr '\n' ' ' | sed 's/ *$//'; echo
done
```

<!-- gate: output -->
```text
-- watch
     13 ADDED
-- watch&resourceVersion=0
     13 ADDED
-- watch&resourceVersion=609
      1 ADDED       1 DELETED       1 MODIFIED
```

With no version, the watch starts at the current state and sends the 12
lab ConfigMaps and `kube-root-ca.crt` as ADDED. A version of `0` also
sends 13 ADDED. The API docs call that "Get State and Start at Any", and
the state it starts from may be stale. An exact version sends only the
changes after it: here, the three writes that the watch above made.
A current informer does not start with a list. The next section shows its
first request.

### Bookmarks and streaming lists

A watch can ask for bookmarks with `allowWatchBookmarks=true`. A BOOKMARK
event carries only a `resourceVersion`, so the client can move its resume
point without a real change. The API docs say clients must not assume a
bookmark interval, or that one is sent at all. In v1.37.0 the watch cache
sends one about every minute, and 2 seconds before the watch's deadline
(`cacher/cache_watcher.go`). That predicts one bookmark for a 25 second
watch. Do not count on a fixed number: the lab below sent one, and earlier
runs sent two.

```sh
RS=$(curl -sS "$BASE" | jq -r .metadata.resourceVersion)
curl -sSN "$BASE?watch=true&labelSelector=watched%3Dyes&allowWatchBookmarks=true&resourceVersion=$RS&timeoutSeconds=25" > "$work/b.out" &
W=$!
sleep 1
for i in 05 06 07 08 09 10 11 12; do kubectl -n "$NS" patch configmap "cm-$i" --type merge -p '{"data":{"n":"x"}}' >/dev/null; done
RN=$(curl -sS "$BASE" | jq -r .metadata.resourceVersion)
echo "the watch started at $RS and matches only watched=yes; eight other ConfigMaps changed; the list is now at $RN"
wait $W
jq -c '{type, rv: .object.metadata.resourceVersion, name: .object.metadata.name, keys: (.object | keys)}' "$work/b.out"
```

<!-- gate: output -->
```text
the watch started at 629 and matches only watched=yes; eight other ConfigMaps changed; the list is now at 639
{"type":"BOOKMARK","rv":"665","name":null,"keys":["apiVersion","kind","metadata"]}
```

The watch matched only the three labelled ConfigMaps, so none of the eight
writes matched it. It still got one BOOKMARK event, at 665. That is the one
the timer predicts, 2 seconds before the 25 second deadline. Earlier runs of
the same script sent two, so the count is not fixed. The list had reached 639
when it was read, and the version kept moving because the cluster wrote
leases and events in the meantime. The bookmark is the client's new resume
point. A later watch from 665 is more likely to stay
inside the history window than one from 629.

`sendInitialEvents=true` turns the start of a watch into a list. The server
sends the current objects as ADDED events, then a BOOKMARK marked as the
end of that initial state. It needs `resourceVersionMatch=NotOlderThan`.

```sh
curl -sSN "$BASE?watch=true&sendInitialEvents=true&allowWatchBookmarks=true&resourceVersionMatch=NotOlderThan&timeoutSeconds=3" > "$work/s.out"
jq -r .type "$work/s.out" | sort | uniq -c
jq -c 'select(.type == "BOOKMARK") | {type, rv: .object.metadata.resourceVersion, annotations: .object.metadata.annotations}' "$work/s.out"
```

<!-- gate: output -->
```text
     13 ADDED
      1 BOOKMARK
{"type":"BOOKMARK","rv":"671","annotations":{"k8s.io/initial-events-end":"true"}}
```

The annotation `k8s.io/initial-events-end` marks the end of the initial
state. The comment on `SendInitialEvents` in the `apimachinery` types says
so. The transcript holds one bookmark, so it does not show whether a later
one lacks the annotation. The streaming list path sits behind the
`WatchList` feature gate on the API server. It was beta and on by default
in 1.32, off in 1.33, and on again from 1.34, and it is still beta in 1.37.
`ShardedListAndWatch` (alpha since 1.36, off by default) adds a hash-based
`shardSelector` to list options. It is named here and not run.

An informer sends this request first. client-go has its own gate,
`WatchListClient`, which is beta and on by default since client-go 1.35
(`features/known_features.go`, v0.37.0). With it on,
`Reflector.ListAndWatchWithContext` in `tools/cache/reflector.go` calls
`watchList` before anything else. That sends a watch with
`sendInitialEvents=true`, `resourceVersionMatch=NotOlderThan` and
`allowWatchBookmarks=true`, reads the ADDED events until the bookmark with
`k8s.io/initial-events-end`, and keeps the same stream for later events. It
calls a plain `list` only when that fails, for example against a server
without WatchList. The plain list starts at `resourceVersion=0`, which the
watch cache can serve. Later relists use the last synced version, and after
a 410 on a paginated list the next one uses `""`, a consistent read
(`relistResourceVersion`). The reason is the legacy exact match in [Reading
a list](#reading-a-list): a paginated relist at the last synced version has
no `resourceVersionMatch`, so the server reads it as Exact and may answer
410. The streaming path also starts again at `""`
after a 410. So the first request of a controller on 1.37 is usually a
watch. It may show no list at all. This is read from the source and not run,
because the lab starts no Go program.

### Pages and continue tokens

A `limit` returns one page and a `continue` token for the next. The
`resourceVersion` stays the same on every page, so the pages form one
snapshot. `remainingItemCount` is an estimate, and the API docs say not to
rely on it. A token expires after a short time, by default 5 minutes.
That 5 minutes is the API server's etcd compaction interval. On a real
cluster etcd keeps at least about that much history, so a token or an
`Exact` list is safe until a compaction passes it, and it can die sooner
if someone compacts by hand, as the lab does below. The watch cache has its
own window, which the 410 section describes: it is counted in events, not
in minutes.

```sh
curl -sSG "$BASE" --data-urlencode limit=5 > "$work/p1.json"
jq -c '{rv: .metadata.resourceVersion, items: (.items|length), remaining: .metadata.remainingItemCount, has_continue: (.metadata.continue != null)}' "$work/p1.json"
TOKEN=$(jq -r .metadata.continue "$work/p1.json")
echo "the token decodes to: $(printf '%s' "$TOKEN" | tr '_-' '/+' | base64 -d 2>/dev/null | tr -d '\000-\037')"
kubectl -n "$NS" patch configmap cm-02 --type merge -p '{"data":{"n":"02b"}}'
echo "-- page 2, after a write"
curl -sSG "$BASE" --data-urlencode limit=5 --data-urlencode "continue=$TOKEN" | jq -c '{rv: .metadata.resourceVersion, items: (.items|length), remaining: .metadata.remainingItemCount, has_continue: (.metadata.continue != null)}'
```

<!-- gate: output -->
```text
{"rv":"675","items":5,"remaining":8,"has_continue":true}
the token decodes to: {"v":"meta.k8s.io/v1","rv":675,"start":"/cm-05\u0000"}
configmap/cm-02 patched
-- page 2, after a write
{"rv":"675","items":5,"remaining":3,"has_continue":true}
```

On this release the token decodes to a version and a start key. Do not
parse it. Page 2 came back at the same version as page 1, with 3 items
left, even though a write happened in between.

`kubectl get` pages the same way.

```sh
kubectl -n "$NS" get configmaps --chunk-size=5 -v=6 2>&1 | grep '"Response"' | sed -E 's#^I[0-9]+ [0-9:.]+ +[0-9]+ round_trippers.go:[0-9]+\] ##; s#https://[^/]+#https://<apiserver>#; s#continue=[^&" ]*#continue=<token>#; s# milliseconds=[0-9]+##'
```

<!-- gate: output -->
```text
"Response" verb="GET" url="https://<apiserver>/api/v1/namespaces/p00-04-watch/configmaps?limit=5" status="200 OK"
"Response" verb="GET" url="https://<apiserver>/api/v1/namespaces/p00-04-watch/configmaps?continue=<token>&limit=5" status="200 OK"
"Response" verb="GET" url="https://<apiserver>/api/v1/namespaces/p00-04-watch/configmaps?continue=<token>&limit=5" status="200 OK"
```

Thirteen items at `--chunk-size=5` make three requests: the first page,
then two `continue` requests.

Next the lab compacts etcd by hand at its current revision, through
`kubectl exec` into the etcd Pod, with the same flags as the Secret step. A
compaction makes the older revisions unreadable in etcd. The API server
compacts etcd on its own, by default every 5 minutes
(`--etcd-compaction-interval`), to the revision it saw one round earlier.
This compacts at the current revision, so it discards more and does it
sooner. It is irreversible, so run it only on a cluster you own.

```sh
ETCD=$(kubectl -n kube-system get pod -l component=etcd -o name)
ETCD_FLAGS="--endpoints=https://127.0.0.1:2379 --cacert=/etc/kubernetes/pki/etcd/ca.crt --cert=/etc/kubernetes/pki/etcd/server.crt --key=/etc/kubernetes/pki/etcd/server.key"
curl -sSG "$BASE" --data-urlencode limit=5 > "$work/p1.json"
TOKEN=$(jq -r .metadata.continue "$work/p1.json")
kubectl -n "$NS" patch configmap cm-03 --type merge -p '{"data":{"n":"03b"}}' >/dev/null
REV=$(kubectl -n kube-system exec "$ETCD" -- etcdctl $ETCD_FLAGS endpoint status --write-out=json | jq '.[0].Status.header.revision')
echo "etcd is at revision $REV"
kubectl -n kube-system exec "$ETCD" -- etcdctl $ETCD_FLAGS compact "$REV"
export ETCD ETCD_FLAGS TOKEN REV
```

<!-- gate: output -->
```text
etcd is at revision 680
compacted revision 680
```

Then the same requests as before, now that etcd has been compacted.

```sh
echo "-- right after the compaction: the old continue token"
curl -sSG -o "$work/gone.json" -w 'HTTP %{http_code}\n' "$BASE" --data-urlencode limit=5 --data-urlencode "continue=$TOKEN"
jq -c '{kind, items: (.items | length), code, reason}' "$work/gone.json"
echo "-- right after the compaction: Exact at the first list's version"
curl -sSG -o "$work/e.json" -w 'HTTP %{http_code}\n' "$BASE" --data-urlencode "resourceVersion=$R0" --data-urlencode resourceVersionMatch=Exact
jq -c '{kind, rv: .metadata.resourceVersion, items: (.items | length)}' "$work/e.json"
echo "-- right after the compaction: a watch from that version, and from version 1"
for v in "$R0" 1; do curl -sSN "$BASE?watch=true&resourceVersion=$v&timeoutSeconds=2" | jq -r .type | sort | uniq -c | tr '\n' ' ' | sed 's/ *$//'; echo; done
counts
```

<!-- gate: output -->
```text
-- right after the compaction: the old continue token
HTTP 200
{"kind":"ConfigMapList","items":5,"code":null,"reason":null}
-- right after the compaction: Exact at the first list's version
HTTP 200
{"kind":"ConfigMapList","rv":"608","items":13}
-- right after the compaction: a watch from that version, and from version 1
      1 ADDED       1 DELETED      12 MODIFIED
     14 ADDED       1 DELETED      15 MODIFIED
ConfigMap lists served by: watchcache=19
```

Nothing visible changed. The old token, the `Exact` list and both watches
got `200`, and the counter still reads `watchcache`. The API docs say the
API server keeps snapshots of recent state, and serves `Exact` and
continued lists from them when it can. It keeps a snapshot until it detects
an etcd compaction, or until the history buffer has moved past it
(`ListFromCacheSnapshot`, beta and on by default since 1.34). The cache
looks for compactions every 15 seconds (`cacher/compactor.go`), so a
compaction is not seen at once. Here the snapshots were still there, so the
two lists never reached etcd. The watches were answered from the cache's
own history. The watch from version 1 was served as well, with the events
the cache still held. The lab did not find out why the cache accepts
version 1, so the section states the observation and no cause. This happened
on a cluster minutes old. Do not rely on a low version being accepted.

The lab asks again after 20 seconds, which is longer than one poll.

```sh
echo "-- 20 seconds after the compaction (the cache polls for compactions every 15 seconds)"
sleep 20
echo "-- the old continue token"
curl -sSG -o "$work/gone.json" -w 'HTTP %{http_code}\n' "$BASE" --data-urlencode limit=5 --data-urlencode "continue=$TOKEN"
echo "-- Exact at the first list's version"
curl -sSG -o "$work/e.json" -w 'HTTP %{http_code}\n' "$BASE" --data-urlencode "resourceVersion=$R0" --data-urlencode resourceVersionMatch=Exact
counts
```

<!-- gate: output -->
```text
-- 20 seconds after the compaction (the cache polls for compactions every 15 seconds)
-- the old continue token
HTTP 200
-- Exact at the first list's version
HTTP 200
ConfigMap lists served by: watchcache=21
```

Still `200`, from the cache. The poll reads the API server's own compaction
record, a key that only the API server's compaction loop writes
(`etcd3/compact.go`, v1.37.0). An `etcdctl compact` run by hand does not
write it, so the cache does not learn of this compaction. On a real
cluster, the API server's own compaction is the one the cache sees.

### 410 Gone and the relist

The lab waits 80 seconds, longer than the 75-second window, and then writes
120 times. The first writes are now older than the window, so the cache
overwrites them instead of growing its history. That pushes the history
past the versions the lab still holds.

```sh
echo "-- wait until the events recorded so far are older than 75 seconds, then write 120 times"
sleep 80
for i in $(seq 1 120); do curl -sS -o /dev/null -X PATCH -H 'Content-Type: application/merge-patch+json' -d "{\"data\":{\"n\":\"w$i\"}}" "$BASE/cm-12"; done
counts
```

<!-- gate: output -->
```text
-- wait until the events recorded so far are older than 75 seconds, then write 120 times
ConfigMap lists served by: watchcache=21
```

Now the same requests fail. They fail on purpose: each one asks for a
version the server no longer holds.

```sh
echo "-- the old continue token"
curl -sSG -o "$work/gone.json" -w 'HTTP %{http_code}\n' "$BASE" --data-urlencode limit=5 --data-urlencode "continue=$TOKEN"
jq -c '{kind, code, reason, has_continue: (.metadata.continue != null)}' "$work/gone.json"
jq -r .message "$work/gone.json" | fold -s -w 90 | sed 's/ *$//'
echo "-- the token inside that 410 answer"
curl -sSG "$BASE" --data-urlencode limit=5 --data-urlencode "continue=$(jq -r .metadata.continue "$work/gone.json")" | jq -c '{rv: .metadata.resourceVersion, items: (.items | length), remaining: .metadata.remainingItemCount}'
echo "-- list at the version from before the compaction, Exact"
curl -sSG -w 'HTTP %{http_code}\n' -o "$work/e.json" "$BASE" --data-urlencode "resourceVersion=$R0" --data-urlencode resourceVersionMatch=Exact
jq -c '{code, reason, message}' "$work/e.json"
echo "-- watch from that version"
curl -sSN -o "$work/o.json" -w 'HTTP %{http_code}\n' "$BASE?watch=true&resourceVersion=$R0&timeoutSeconds=2"
jq -c 'if .kind == "Status" then {code, reason, message} elif .type == "ERROR" then {type, code: .object.code, reason: .object.reason, message: .object.message} else {type, name: .object.metadata.name} end' "$work/o.json"
echo "-- watch from version 1"
curl -sSN -o "$work/o.json" -w 'HTTP %{http_code}\n' "$BASE?watch=true&resourceVersion=1&timeoutSeconds=2"
jq -c 'if .kind == "Status" then {code, reason, message} elif .type == "ERROR" then {type, code: .object.code, reason: .object.reason, message: .object.message} else {type, name: .object.metadata.name} end' "$work/o.json" | head -3
```

<!-- gate: output -->
```text
-- the old continue token
HTTP 410
{"kind":"Status","code":410,"reason":"Expired","has_continue":true}
The provided continue parameter is too old to display a consistent list result. You can
start a new list without the continue parameter, or use the continue token in this
response to retrieve the remainder of the results. Continuing with the provided token
results in an inconsistent list - objects that were created, modified, or deleted between
the time the first chunk was returned and now may show up in the list.
-- the token inside that 410 answer
{"rv":"948","items":5,"remaining":3}
-- list at the version from before the compaction, Exact
HTTP 410
{"code":410,"reason":"Expired","message":"The resourceVersion for the provided list is too old."}
-- watch from that version
HTTP 200
{"type":"ERROR","code":410,"reason":"Expired","message":"too old resource version: 608 (826)"}
-- watch from version 1
HTTP 200
{"type":"ERROR","code":410,"reason":"Expired","message":"too old resource version: 1 (826)"}
```

The continue token and the `Exact` list answer HTTP 410. The watch is
different: its status is 200, and the stream holds one ERROR event with
code 410. A client has to read the stream, not only the status line.

The continue token inside the first 410 is a new token. It continued the
list at version 948, with 3 items left, and the message warns that the
result may be inconsistent. The `Exact` list and the watch both point at
version 608, which is no longer in the history. The message's second
number, 826, is the lowest version a watch can still start from.

The cache keeps one history per resource (`watch_cache_history.go`,
v1.37.0). It starts at 100 events. While the buffer is full and its oldest
event is younger than 75 seconds, it doubles, up to 100 * 1024 events. When
even the newest quarter of the events is older than 75 seconds, it halves,
down to 100. Otherwise the oldest event is overwritten. A burst of writes
grows the history, and quiet time shrinks it.

This is not the 5 minutes of the API docs. Those 5 minutes are etcd's side,
the API server's compaction interval. The watch cache's window is a count
of events, with 75 seconds as the test for growing it, so a high write rate
shortens how far back a watch can resume. The gauge
`apiserver_watch_cache_capacity` shows the size. The lab did not read it,
so that name is from the source (`cacher/metrics/metrics.go`) and not run.

The three 410s have two causes. A watch gets its 410 from the history
alone: the version is older than the oldest event the buffer can still
deliver, and a compaction alone did not do this in the lab. A continue
token or an `Exact` list is served from a snapshot while the cache has one.
The cache drops a snapshot when the history buffer has moved past it, or
when it learns of an API server compaction. With no snapshot, the request
goes to etcd, and etcd answers 410 only if it has compacted past that
version. By the source, the 120 writes wrapped the history and the cache
dropped its snapshots, so the two lists went to etcd, and the compaction
made by hand made etcd refuse them. That is why the counter below shows two
etcd lists. Without the manual compaction, the source says etcd would have
served them. The lab does not run the wrap on
its own, so it does not show that. It also cannot say which of the two
causes a real cluster meets first, because it compacts before it waits.

An informer that gets a 410 relists. On the streaming path it sends a new
`sendInitialEvents` watch, at `""`. On the fallback path it lists, takes the
list's version, and watches from it. The lab does the second by hand.

```sh
echo "-- relist, as an informer does after a 410"
RL=$(curl -sS "$BASE" | jq -r .metadata.resourceVersion)
echo "list: resourceVersion $RL"
curl -sSN "$BASE?watch=true&resourceVersion=$RL&timeoutSeconds=4" > "$work/r.out" &
W=$!
sleep 1
kubectl -n "$NS" patch configmap cm-01 --type merge -p '{"data":{"n":"01b"}}' >/dev/null
wait $W
jq -c '{type, name: .object.metadata.name, rv: .object.metadata.resourceVersion}' "$work/r.out"
counts
```

<!-- gate: output -->
```text
-- relist, as an informer does after a 410
list: resourceVersion 948
{"type":"MODIFIED","name":"cm-01","rv":"951"}
ConfigMap lists served by: etcd=2 watchcache=23
```

The counter now reads `etcd=2`. Two lists went to etcd, which had been
compacted at revision 680. The counter does not say which two requests
they were.

### Cited, not run

The lab does not show these. Each is cited from an upstream source, and
none was run:

- 429 with `Retry-After` and APF: left to
  [11.03](../11-advanced-production-patterns/03-api-priority-and-fairness.md),
  which owns them. Source: the API concepts section *Watch cache
  initialization*.
- The API server's own compaction, every 5 minutes by default
  (`--etcd-compaction-interval`, default `5m0s`), and the cache's
  15-second poll that follows it. The lab compacts by hand to keep the run
  short. Sources: the kube-apiserver reference, and `cacher/compactor.go`
  and `etcd3/compact.go` at v1.37.0.
- The 429 a watch cache returns while it initialises, the `/readyz` check
  that waits for every cache, and `ShardedListAndWatch` (alpha since 1.36,
  off by default). There is nothing to trigger on a healthy node in a few
  minutes. Sources: the API concepts sections *Watch cache initialization*
  and *Sharded list and watch*.
- A client-go Reflector or informer program. The lab runs no Go program, so
  the relist above is done by hand with curl. With the `WatchListClient`
  gate (beta, on by default since client-go 1.35) the Reflector sends the
  streaming list first and falls back to a plain list on error. The plain
  list starts at `resourceVersion=0`, later relists use the last synced
  version, and a 410 on a paginated list sends the next one at `""`. It asks
  for bookmarks either way. A resync replays the informer's own store and
  sends no request. Sources: `features/known_features.go` and
  `tools/cache/reflector.go` at client-go v0.37.0, and `shared_informer.go`
  and `delta_fifo.go` on the client-go master branch.
- Rewinding across API servers. A `resourceVersion=0` read can return an older
  list when a load balancer sends it to an API server whose cache is behind
  another's. The docs describe this under Any. Kind has one API server, so the
  lab cannot show it. Sources: the API concepts section *Semantics for get and
  list*, and `cacher/delegator.go` at v1.37.0.
- The 3 s wait and the 504. A get or a NotOlderThan list at a version the cache
  has not reached waits up to 3 s (`blockTimeout`, `cacher/watch_cache.go` at
  v1.37.0), then fails with "Too large resource version". The docs give 504.
  The lab never asked for a version the cache had not reached, and the HTTP
  status that error maps to was not read in the source.
- Reading your own write with Not older than. The recipe in What a read
  promises is an inference from two documented rules, and no recording shows
  it. A lagging API server answering Not older than with the 504 is not
  tested either, because kind has one API server.
- The 429 variant. With the alpha gate
  `ConsistentListFromCacheSkipTimeoutFallback` (off by default, new in 1.37),
  the server answers 429 with a 1 s retry instead of falling back to etcd.
  Sources: `cacher/delegator/interface.go` at v1.37.0 and CHANGELOG-1.37.
- The alpha metric `apiserver_watch_cache_consistent_read_total`, with labels
  group, resource, success and fallback, is in `cacher/metrics/metrics.go` at
  v1.37.0. The lab did not read it.
- The stages of the cache features, as of 2026-12-12, from the feature-gate
  pages for 1.37. `ConsistentListFromCache` was alpha in 1.28 to 1.30, beta
  and on in 1.31 to 1.33, and stable in 1.34. The gate was removed in 1.37
  (CHANGELOG-1.37). The feature-gate page still lists it as stable with no end
  version, so the changelog is the source for the removal.
  `ListFromCacheSnapshot` was alpha in 1.33 and beta and on from 1.34.
  `WatchList` was alpha in 1.27 to 1.31, beta and on in 1.32, beta but off in
  1.33, and beta and on from 1.34 to 1.37. It is not stable. The lab shows the
  1.37 behaviour only. The pages are listed under Further reading.
- A watch that gets 410 from an etcd compaction alone. It did not happen
  here: the watch cache answered every watch until its own history moved
  past the version. Lists are different, as the 410 section says.

### Debugging a client that misses events or relists

No transcript here. When a controller misses changes or relists too often,
check these in order:

1. Read the verbs and URLs the client sends. For kubectl, `-v=6` shows
   them. A client's own logs at a matching level show the same for its
   requests.
2. Check the first request. A current informer starts with a watch that has
   `sendInitialEvents=true` (see [Bookmarks and streaming
   lists](#bookmarks-and-streaming-lists)), so a controller may show that
   watch and no list at all. A watch should pass a `resourceVersion` and
   `allowWatchBookmarks=true`. A watch with no version starts from the
   current state and sends every object as ADDED.
3. Search the logs for `410` and `too old resource version`. A 410 on a
   watch (`too old resource version`) means the history moved past the
   client. A 410 on a paged or `Exact` list means the continue token or the
   version expired. Either way the client must relist.
4. Compare `apiserver_storage_list_total` by its `storage` label.
   `watchcache` means the cache answered, and `etcd` means the list went to
   etcd. The metric is alpha, and
   [11.09](../11-advanced-production-patterns/09-performance-and-scalability.md)
   reads it.
   For the consistent-read path, compare
   `apiserver_watch_cache_consistent_read_total` by its `fallback` label
   (labels: group, resource, success, fallback). The metric is alpha, is in
   `cacher/metrics/metrics.go` at v1.37.0, and the lab did not run it.
5. A resync is not a refetch. It replays the local store to the handlers.
   Only a relist asks the server again.

For 429 responses, see
[11.03](../11-advanced-production-patterns/03-api-priority-and-fairness.md).
For paging and cache load, see
[11.09](../11-advanced-production-patterns/09-performance-and-scalability.md).

## How it works under the hood

- **The API server is the policy enforcement point because it is the component
  configured with the etcd client flags.** The controller-manager mounts the
  node's certificates directory too, so the flags are not the whole boundary.
  There is no "back door" to state; bypassing the pipeline
  means having raw etcd access, which is why etcd access ≈ cluster admin and is
  guarded as tightly as the API server itself.
- **`resourceVersion` + optimistic concurrency.** Every object carries a
  `resourceVersion` (sourced from etcd's revision). Updates are
  compare-and-swap on it: stale writes are rejected with a conflict, so
  concurrent controllers can't silently clobber each other. This is the
  mechanism behind safe concurrent reconciliation
  ([ch.06](06-declarative-api-model.md)). Since 1.35, orderable versions
  are a conformance requirement for built-in and custom resources, and
  clients pass them back unmodified.
- **Watches.** Controllers don't poll. Since client-go 1.35 an informer's
  first sync is a streaming list, a watch that sends the current objects
  and then a bookmark. It falls back to a list and a watch from the version
  the list returned. The API server answers these from its watch cache when
  it can, not straight from etcd. A watch that falls outside that cache's
  history ends with `410 Gone`, and only a relist recovers the missed
  changes. A periodic resync only replays the
  informer's local store and sends no request to the server ([List and
  watch on the wire](#list-and-watch-on-the-wire)).
- **Leader election is itself just objects.** Controller-manager/scheduler HA
  uses a `Lease` object renewed via the API server: the same declarative
  model, applied to the control plane's own coordination.

## Production notes

> **In production:** run **3 (or 5) control-plane nodes** with etcd quorum
> sized odd, API servers behind an LB/VIP, and leader election for
> controller-manager/scheduler. A single control-plane node is acceptable only
> for learning (kind is exactly that).

> **In production:** **etcd is the crown jewel.** Automate periodic
> `etcdctl snapshot`, store snapshots off-cluster, and *rehearse restore*,
> [Part 08 ch.02](../08-day-2-operations/02-backup-and-dr.md). Put etcd on
> fast, low-latency SSDs; slow etcd disks degrade the entire cluster.

> **In production (managed, EKS/GKE/AKS):** the provider runs and scales the
> API server + etcd, handles control-plane HA, upgrades, and etcd backups;
> you usually only get an endpoint and an SLA. You still own worker nodes,
> RBAC, admission policy, and your workloads. Know the boundary so you don't
> assume the provider covers what it doesn't.

## Quick Reference

```sh
kubectl get --raw='/readyz?verbose'                 # API server health gates
kubectl get --raw='/livez?verbose'                  # API server liveness
kubectl -n kube-system get pods -l tier=control-plane   # CP components (kind)
kubectl -n kube-system get lease                    # leader election holders
kubectl get apiservices                             # served API groups / aggregation
kubectl auth can-i <VERB> <RESOURCE> [-n ns]        # exercise the authZ stage
kubectl api-versions                                # GroupVersions the apiserver serves
# lists and watches on the wire (see the List and watch section).
# BASE is the configmaps list URL, P is the kubectl proxy address
kubectl get --raw "/api/v1/namespaces/$NS/configmaps?limit=5"  # one request, no proxy
kubectl proxy --port=0                              # random port, no token
curl -sSG "$BASE" --data-urlencode limit=5          # one page + continue token
curl -sSN "$BASE?watch=true&allowWatchBookmarks=true&resourceVersion=$RV"
# a list at least as new as R0, a version read earlier (R0 is set in step 6c)
curl -sS "$BASE?resourceVersion=$R0&resourceVersionMatch=NotOlderThan" | jq -c '{rv: .metadata.resourceVersion, items: (.items|length)}'
kubectl -n "$NS" get configmaps --chunk-size=5 -v=6 # the requests kubectl sends
# etcd, on a control-plane node. kubeadm certificate paths, as the kind lab
# uses them. etcd refuses clients without a certificate it trusts.
ETCDCTL_API=3 etcdctl --endpoints=https://127.0.0.1:2379 \
  --cacert=/etc/kubernetes/pki/etcd/ca.crt \
  --cert=/etc/kubernetes/pki/etcd/server.crt \
  --key=/etc/kubernetes/pki/etcd/server.key \
  snapshot save snap.db                             # back up etcd (plain-text Secrets)
ETCDCTL_API=3 etcdctl --endpoints=https://127.0.0.1:2379 \
  --cacert=/etc/kubernetes/pki/etcd/ca.crt \
  --cert=/etc/kubernetes/pki/etcd/server.crt \
  --key=/etc/kubernetes/pki/etcd/server.key \
  endpoint status --write-out=table                 # member/leader health
# Discard history before REV. The API server asks for this itself every 5
# minutes by default, and it cannot be undone: lab clusters only. $ETCD and
# $ETCD_FLAGS are set in the compaction step of the watch section.
kubectl -n kube-system exec "$ETCD" -- etcdctl $ETCD_FLAGS compact "$REV"
```

Minimal HA control-plane shape (the thing to provision):

```
LB / VIP  ->  apiserver (active/active, 3x)        # stateless, all serve
              controller-manager (3x, 1 leader)    # leader-elected
              scheduler          (3x, 1 leader)    # leader-elected
              etcd (3 or 5 members, odd, Raft)     # stacked OR external
```

Control-plane checklist:

- [ ] 3+ control-plane nodes; API behind LB/VIP; ctrl-mgr & scheduler leader-elected
- [ ] etcd member count odd (3/5); on fast low-latency disks
- [ ] etcd snapshots automated, off-cluster, and restore-tested
- [ ] Secret encryption-at-rest enabled; etcd TLS + access locked down
- [ ] AuthN configured (certs/OIDC), RBAC least-privilege, admission policy enforced
- [ ] Control-plane ↔ kubelet version skew within support
- [ ] Clients handle 410 by relisting, and ask for bookmarks
- [ ] Clients that need to see their own write pass its version as Not older
  than, or ask for a Most Recent read

## Test your understanding

> Try each before opening the answer drawer. The act of trying is the exercise; the answer is the check.

1. **The API server's admission pipeline runs *mutating* webhooks before *validating* webhooks. Why does this order matter, and what would go wrong if it were reversed?**
   <details><summary>Show answer</summary>

   Mutating webhooks can inject sidecars, set defaults, or stamp labels; they change the object. Validators must inspect the *final* object before it's persisted, so any mutation must happen first. If reversed, a mutating webhook could add a non-compliant field (e.g., a privileged sidecar) after validation already approved the object, defeating the policy (see §kube-apiserver: the front door, stages 4-6).

   </details>

2. **Your team proposes a 4-member etcd cluster "because more replicas means more availability". Why is this strictly worse than 3 members?**
   <details><summary>Show answer</summary>

   Raft quorum needs a majority, so 4 still needs 3 to commit a write: the *same* failure tolerance as 3 (tolerates 1 loss) but with one more machine that can fail. You've increased the probability of a member being down without buying any extra failure tolerance. Always use odd member counts; 3 for most clusters, 5 for very large/critical (see §etcd: single source of truth, quorum table).

   </details>

3. **You observe `kubectl edit deployment catalog` rejecting your write with "the object has been modified; please apply your changes to the latest version". What's happening at the API/storage layer and what's the right response?**
   <details><summary>Show answer</summary>

   Optimistic concurrency: the object's `resourceVersion` advanced between your read and write (some other client/controller wrote first), so the compare-and-swap failed with 409 Conflict. The right response is to re-read the current object and re-apply. This is the mechanism working, not a bug. Server-Side Apply with explicit field ownership avoids most of these (see §How it works under the hood, `resourceVersion`).

   </details>

4. **A Pod sits in `Pending` for ten minutes with no events about node binding. Walk through which control-plane component is most likely at fault and how you'd confirm.**
   <details><summary>Show answer</summary>

   The scheduler couldn't find a feasible node, likely because no node satisfies the Pod's resource requests, nodeSelector, or tolerated taints. Confirm with `kubectl describe pod` (events will show `FailedScheduling` with the per-node reason from the filtering phase). The scheduler logs the rejection per filter plugin (see §kube-scheduler: what it decides, filtering phase).

   </details>

5. **Hands-on extension: on any cluster, run `kubectl -n kube-system get lease` and identify the leader controller-manager/scheduler. Kill that Pod (`kubectl delete pod`). What should you observe in the lease?**
   <details><summary>What you should see</summary>

   The lease's `holderIdentity` flips to a standby replica within a few seconds (the lease duration / renewal window), and that replica resumes reconciliation. If you have only one controller-manager replica (single control-plane node like kind), the lease stays held by the new Pod the same Deployment recreates: no failover, just restart. This is leader election as plain Kubernetes objects (see §How it works under the hood, leader election).

   </details>

6. **A teammate runs `etcdctl get` against the etcd pod and reads a Secret's value. RBAC never ran. Why is that possible, and which two controls limit it?**
   <details><summary>Show answer</summary>

   RBAC is enforced in the API server's authorization stage. A read straight from etcd never enters the request pipeline, so anyone holding etcd client credentials sees every object. Two controls limit this. Encryption at rest, set with `--encryption-provider-config`, makes the stored bytes ciphertext, so the read returns nothing useful without the key. Etcd requires client certificates (`--client-cert-auth=true`), so the read needs a certificate etcd trusts. That certificate sits in the node's certificates directory, so the control is only as strong as access to the node. The Hands-on shows the gap: on a cluster with no encryption provider, the value is readable in plain text.

   </details>

7. **A controller logs `too old resource version: 608 (826)`. What happened, what must it do, and why does a periodic resync not help?**
   <details><summary>Show answer</summary>

   The controller's watch asked to start at version 608, but the API
   server's watch cache could no longer replay events from there. The
   lowest version a watch could still start from was 826, so the watch
   ended with `410 Gone`. The server sends that as an ERROR event on a 200
   stream, not as an HTTP status. The controller must relist: a streaming
   list, or a list and then a watch from the version that list returned. A
   periodic resync does not help. It replays objects from the informer's own
   store to its handlers and sends no request to the API server, so the
   changes the controller missed never arrive (see §List and watch on the
   wire, 410 Gone and the relist).

   </details>

8. **You page a list with `limit=500`, and page 5 returns `410 Gone` because a slow batch job held the token past its life. What can you do, and what does each option give up?**
   <details><summary>Show answer</summary>

   Three options. Start a new list with no `continue`: you get a fresh
   consistent snapshot, but you throw away the pages already read, and a
   slow job can expire the next token as well. Drop `limit`: there is no
   token to expire, but the server and the client then hold the whole
   collection in memory at once. Or continue with the token in the 410
   body: you get the rest of the list, but the server says the result is
   inconsistent, because objects created, modified or deleted since the
   first page may show up in it. A watch-based informer is a fourth way,
   which keeps a current view at the cost of holding the objects in memory
   (see §List and watch on the wire, Pages and continue tokens).

   </details>

9. **Your controller reads through a load balancer with `resourceVersion=0`
   and sees a Pod list older than the one it saw a second ago. Is the API
   server broken, and what do you change?**
   <details><summary>Show answer</summary>

   No. `0` is Any: the docs allow data older than the client has already
   seen, particularly in high availability setups, because each API server
   answers from its own watch cache. Pass the last version the controller saw
   with Not older than, which is what the client-go reflector does when it
   relists, or leave the version unset for a Most Recent read. The unset read
   costs an etcd revision read each time. Either way a conditional write with
   a stale version is still refused with 409, so the write is safe even when
   the read was not (see §What a read promises).

   </details>

## Further reading

- **Lukša, _Kubernetes in Action_ 2e, ch.3**, the control-plane components and
  request flow; pair with the book's API-server / securing-the-API-server
  material for the authN/authZ/admission depth.
- **Rosso et al., _Production Kubernetes_, ch.1**, "A Path to Production":
  control-plane architecture and HA from an operability standpoint.
- Official: <https://kubernetes.io/docs/concepts/overview/components/#control-plane-components>,
  the API request flow
  <https://kubernetes.io/docs/reference/access-authn-authz/controlling-access/>,
  and etcd guidance
  <https://kubernetes.io/docs/tasks/administer-cluster/configure-upgrade-etcd/>.
- **Kubernetes API concepts**, sections *Efficient detection of changes*,
  *Streaming lists* and *Retrieving large results sets in chunks*:
  <https://kubernetes.io/docs/reference/using-api/api-concepts/>.
- **client-go `tools/cache` and `features`**, files `reflector.go` and
  `known_features.go` at v0.37.0, the streaming list, its gate and the list
  fallback:
  <https://raw.githubusercontent.com/kubernetes/client-go/v0.37.0/tools/cache/reflector.go>
  and
  <https://raw.githubusercontent.com/kubernetes/client-go/v0.37.0/features/known_features.go>.
- **Feature-gate pages** (website, branch `dev-1.37`), stages of
  `ConsistentListFromCache`, `ListFromCacheSnapshot` and `WatchList`, and the
  1.37 changelog for the gate removal (CHANGELOG-1.37, listed below):
  <https://raw.githubusercontent.com/kubernetes/website/dev-1.37/content/en/docs/reference/command-line-tools-reference/feature-gates/ConsistentListFromCache.md>,
  <https://raw.githubusercontent.com/kubernetes/website/dev-1.37/content/en/docs/reference/command-line-tools-reference/feature-gates/ListFromCacheSnapshot.md>
  and
  <https://raw.githubusercontent.com/kubernetes/website/dev-1.37/content/en/docs/reference/command-line-tools-reference/feature-gates/WatchList.md>.
- **API server watch cache source**, v1.37.0, `cacher/compactor.go`,
  `cacher/watch_cache_history.go` and `etcd3/compact.go`:
  <https://github.com/kubernetes/kubernetes/tree/v1.37.0/staging/src/k8s.io/apiserver/pkg/storage>.
- **etcd maintenance guide**, the history compaction section:
  <https://etcd.io/docs/v3.6/op-guide/maintenance/>.
- **Kubernetes API concepts**, sections *Resource versions* and *Semantics for
  get and list*: what a version compares with, and what each read level
  promises: <https://kubernetes.io/docs/reference/using-api/api-concepts/#resource-versions>
  and <https://kubernetes.io/docs/reference/using-api/api-concepts/#semantics-for-get-and-list>.
- **KEP-2340, Consistent reads from cache**: the revision read, the wait for the
  cache and the fallback to etcd:
  <https://github.com/kubernetes/enhancements/blob/master/keps/sig-api-machinery/2340-Consistent-reads-from-cache/README.md>.
- **etcd API guarantees** (v3.6): linearizable by default, serializable reads
  and watches that are not linearizable:
  <https://etcd.io/docs/v3.6/learning/api_guarantees/>.
- **API server watch cache, v1.37.0**: `cacher/delegator.go` and
  `cacher/delegator/interface.go`, the read and list paths:
  <https://github.com/kubernetes/kubernetes/blob/v1.37.0/staging/src/k8s.io/apiserver/pkg/storage/cacher/delegator.go>
  and <https://github.com/kubernetes/kubernetes/blob/v1.37.0/staging/src/k8s.io/apiserver/pkg/storage/cacher/delegator/interface.go>.
- **CHANGELOG-1.37**: the removal of the `ConsistentListFromCache` gate, and the
  alpha `ConsistentListFromCacheSkipTimeoutFallback` gate:
  <https://github.com/kubernetes/kubernetes/blob/v1.37.0/CHANGELOG/CHANGELOG-1.37.md>.
- **11.16** <!-- link-later: 11.16 --> (a planned chapter, named here in plain
  text for now): what a client observes for each read level, and how a recorded
  history is checked under a partition.
