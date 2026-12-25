# 06: Multi-cluster and fleet

> When **one big cluster** stops being enough (blast radius, region/latency,
> hard tenancy, regulatory) and the fleet topologies that answer it
> (per-env / per-region / per-tenant / hub-spoke); **Argo CD ApplicationSet**
> (cluster / git / matrix generators) delivering the Bookstore to N clusters
> from one object, building on [Part 07 ch.04](../07-delivery/04-gitops-argocd.md)'s
> App-of-Apps, not re-teaching it; **Karmada / Cluster API** fleet management
> as the alternative model; cross-cluster **service discovery & networking**
> (multi-cluster mesh / Submariner / the MCS API, the [ch.04](04-service-mesh.md)
> mesh, federated); **failover/DR & data gravity** (Postgres can't trivially
> span clusters: [Part 08 ch.02](../08-day-2-operations/02-backup-and-dr.md));
> fleet observability/policy: applied with **two kind clusters**, Argo CD on
> a hub, and an `ApplicationSet` that syncs the Bookstore to both with a
> per-cluster overlay. Sections 6 to 9 then join two kind clusters with a
> Cilium ClusterMesh: a global Service with a measured failover, and a policy
> that names the cluster. Section 10 then runs two cells behind an Envoy
> router: one cell is stopped, and a tenant moves from one cell to the other.

**Estimated time:** ~75 min read · ~150 min hands-on

**Prerequisites:** [Part 07 ch.04](../07-delivery/04-gitops-argocd.md): App-of-Apps this chapter scales to ApplicationSet · [Part 08 ch.04](../08-day-2-operations/04-multi-tenancy-and-namespaces.md): single-cluster tenancy this chapter contrasts with · [Part 11 ch.04](04-service-mesh.md): mesh federated for cross-cluster

**You'll know after this:**

- choose between single-cluster + namespaces and a fleet for a given driver
  (blast / region / tenancy / regulatory)
- author an Argo CD ApplicationSet with a cluster generator to roll one config
  across N clusters
- compare Karmada / Cluster API / Argo CD as fleet-management models
- design cross-cluster service discovery via mesh federation or MCS API
- plan a failover where data-gravity (Postgres) gates the fleet topology
- scope the credential a hub holds for each member, and keep the hub from
  becoming the fleet's weakest point
- connect two clusters with ClusterMesh, fail a global Service over, and write a
  policy that names the cluster
- run two cells behind a router, stop one, and move a tenant between them

**Lab tier:** A (kind). Run it only against clusters you own. Sections 0 to
5 ran against one kind cluster on the lab host. Sections 6 to 8 are a second
recording, steps 7a to 7q of the transcript, made by the script
[`11-06-clustermesh.sh`](../examples/security-lab/labs/11-06-clustermesh.sh).
They ran on a GitHub-hosted runner (4 vCPU, about 16 GiB), not on the lab
host, so the memory figures are the runner's. They use two single-node kind
clusters with Cilium. They need a Linux host with a local Docker engine and
about 3 to 4 GiB of memory (an estimate, not measured on a laptop), and they
should run alone. Section 9 is concepts only. Section 10 is a third recording,
steps 10a to 10q, made by
[`11-06-cells.sh`](../examples/security-lab/labs/11-06-cells.sh) on a
GitHub-hosted runner. It uses two single-node kind clusters without Cilium and
one Envoy container. It needs a Linux host (the script exits on any other
system) with a local Docker engine, curl 7.84 or later, python3 and sha256sum.
The two nodes used about 1 GiB of memory on the runner (a laptop was not
tried), and the lab should run alone, not next to the ClusterMesh lab. [Cited,
not run](#cited-not-run) lists what the labs left out.

<!-- tags: multi-cluster, gitops, argo-cd, platform-engineering, dr -->

## Why this exists

Every prior part ran the Bookstore on **one cluster**. [Part 08 ch.04](../08-day-2-operations/04-multi-tenancy-and-namespaces.md)
showed how far one cluster goes with namespaces + RBAC + quotas, and that is
*correct and simpler* for most teams. But [Part 07 ch.04](../07-delivery/04-gitops-argocd.md)'s
Production notes ended on a forward reference: *"One Argo CD can manage many
clusters … an ApplicationSet with a cluster generator rolls a change
cluster-by-cluster."* And [Part 06 ch.05](../06-production-readiness/05-reliability-and-disruptions.md)/[Part
08 ch.02](../08-day-2-operations/02-backup-and-dr.md) kept circling the same
limit: **a single cluster is a single blast radius**, a single region, a
single regulatory boundary, a single control-plane upgrade that can take
*everything* down at once. This chapter is where one cluster becomes a
**fleet**.

You go multi-cluster when one of these forcing functions applies, not
before:

1. **Blast radius / availability.** A bad cluster upgrade, a corrupted etcd,
   an apiserver outage, a runaway controller; on one cluster, that is *total*
   outage. Splitting the workload across clusters bounds the damage.
2. **Region / latency / data residency.** Users (or laws) in multiple regions:
   you want a cluster close to each, and data that stays in-region.
3. **Hard tenancy / isolation.** Namespaces + RBAC are a *soft* boundary
   ([Part 08 ch.04](../08-day-2-operations/04-multi-tenancy-and-namespaces.md));
   some tenants/compliance regimes require a *hard* one: a separate cluster.
4. **Environment separation.** prod on entirely separate infrastructure from
   dev/staging, so a non-prod mistake cannot touch prod.

The honest counterweight, taught as hard as the motivation: **multi-cluster
multiplies operational cost**: N control planes to upgrade and observe,
cross-cluster service discovery and networking to solve, **data gravity**
(stateful systems like the Bookstore's Postgres *cannot* trivially span
clusters), fleet-wide policy/identity, and a delivery system that must reach
all of them safely. *One big cluster with good multi-tenancy is the right
default until a forcing function above makes it untenable.* The reference is
*Production Kubernetes* ch.2 (Deployment Models), ch.11 (Building Platform
Services), and ch.12 (Multitenancy); Argo CD Up & Running ch.10 for
ApplicationSet at scale.

## Mental model

**A fleet has two orthogonal problems: (1) the clusters' *lifecycle* (create,
upgrade, delete them) and (2) the *workloads' delivery* across them. Different
tools own each; don't conflate them.**

- **Lifecycle ≠ delivery.** **Cluster API / clusterctl** (and managed
  equivalents: EKS/GKE/AKS provisioners, [Part 10 ch.02](../10-cloud-and-managed-kubernetes/02-provisioning-and-iac.md))
  *create and upgrade the clusters themselves*. **Argo CD ApplicationSet** or
  **Karmada** *run workloads on clusters that already exist*. This chapter is
  mostly the second; it names the first.
- **ApplicationSet = a generator + a template → N Applications.** This is the
  fleet-scale evolution of [Part 07 ch.04](../07-delivery/04-gitops-argocd.md)'s
  App-of-Apps (one root → hand-written Applications). A **generator** is a
  data source: the **clusters** generator (one params set per registered
  cluster), the **git** generator (one per directory/file in the repo), the
  **list**, and the **matrix** (the product of two generators). One
  `ApplicationSet` + one template = one auto-generated `Application` per
  generated element. Add a cluster → an Application appears; no hand-editing.
- **Two fleet delivery philosophies.** **GitOps-fans-out** (ApplicationSet):
  Argo CD reconciles the *same Git* into each member cluster; each cluster
  pulls its own copy; differences via overlays. **Fleet control plane**
  (**Karmada**): you apply a workload + a `PropagationPolicy` to a *fleet
  apiserver* and it *schedules/spreads* the workload across members (replica
  division, cluster affinity, weighting, failover): "a scheduler for
  clusters". Pick one model per workload, not both.
- **Topologies.** *Per-environment* (prod cluster ≠ staging cluster),
  *per-region* (latency/residency), *per-tenant* (hard isolation),
  *hub-spoke* (one management/hub cluster runs Argo CD/Karmada; spokes run
  workloads). They compose (per-region × per-env is a matrix).
- **What is portable, and what is not.** The *declarative manifests* (the
  Bookstore's Kustomize overlays) port to any cluster. **Stateful data does
  not**. Postgres has *data gravity*; you don't span one Postgres across
  clusters, you replicate/failover it deliberately ([Part 08 ch.02](../08-day-2-operations/02-backup-and-dr.md)).
  **Cross-cluster service discovery is not free**: a Service in cluster A is
  *not* reachable from B without a multi-cluster mesh / Submariner / the MCS
  API. [Section 6](#6-two-clusters-one-mesh-cilium-clustermesh-on-kind) runs
  the Cilium mesh path on two kind clusters.
- **The hub holds a key to every member.** In a hub-spoke fleet the hub's
  controller stores a credential for each member. That makes the hub the most
  valuable target in the fleet. The hands-on scopes each member's credential
  before the hub holds it.
- **A cell is a unit of failure and of data.** A cluster can be a cell. A
  namespace usually is not, because it shares its cluster's control plane and
  nodes. ClusterMesh does the opposite of a cell: it joins clusters into one
  trust domain. [Section 10][sec10] runs two cells behind a router.

The trap to keep in view: **multi-cluster does not make the stateful problem
disappear; it sharpens it, and it adds cross-cluster networking and
fleet-wide policy as new problems.** "Just add clusters" trades one blast
radius for N control planes plus data-gravity and discovery problems you must
now solve explicitly. Adopt it for a forcing function, with the stateful tier
and the network designed first.

## Threats and controls

A fleet adds one threat that a single cluster does not have: a credential on
the hub that reaches every member. Joining two clusters in a mesh adds a
second, the row for S3 below. Putting cells behind a router adds a third, the
row for S10.

| ID | Threat | Control taught here | Deeper |
|----|--------|---------------------|--------|
| S8 | The hub's token reaches every member, so one stolen Secret opens the whole fleet | A ServiceAccount per member, a Role in the `bookstore` namespace only, and a token that lasts 24 hours ([Fleet credentials](#fleet-credentials-the-hub-is-the-target)) | [Part 05 ch.01](../05-security/01-authn-authz-rbac.md) for RBAC |
| TB10 | A token crosses from the hub into a member's API server | The member identity holds nothing cluster-scoped, so the crossing buys one namespace, not the cluster (step 2) | [Part 05 ch.01](../05-security/01-authn-authz-rbac.md) |
| S3 | Once two clusters share a mesh, a Pod in the other cluster passes as a local client | `clustermesh.policyDefaultLocalCluster` stays true, and a CiliumNetworkPolicy in each cluster names the cluster of the client it admits ([section 8](#8-policy-across-the-mesh), steps 7m and 7n) | [Part 02 ch.06](../02-networking/06-network-policies.md), [14.15](../14-eks-in-production-a-to-z/15-cilium-ebpf-on-eks.md), [11.04](04-service-mesh.md) |
| S10 | The router picks a tenant's cell from a header the caller sends, so a caller who forges `x-tenant` reaches another tenant's cell | Take the key from a verified token or an issued host name, and keep no default cell (step 10h). The lab does the second part only: it trusts the header as sent and says so ([section 10](#10-cells-a-router-a-stopped-cell-and-a-moved-tenant), steps 10e and 10h) | [Part 05 ch.01](../05-security/01-authn-authz-rbac.md) |

The `clustermesh-apiserver` of each cluster is a new network endpoint that
holds the mesh state, and no existing row names it. Section 6 shows the connect
step exchanging the clusters' certificates and refusing a CA mismatch until
you accept the other CA with a flag (steps 7h and 7i). It also says that a
NodePort is the lab's form and an internal load balancer is production's. The
setup page is in [Further reading](#further-reading).

Two existing rows apply as well. I2 applies because the hub's cluster Secrets
are readable by anyone who can read Secrets in the `argocd` namespace. E4
applies because the fleet deploys into a `restricted` namespace, so a
member's Deployment cannot ask for host access.

## Diagrams

### Diagram A: hub Argo CD → ApplicationSet → fleet reconcile (Mermaid)

```mermaid
flowchart TB
    git[("Git repo<br/>kustomize/overlays/{dev,staging,prod}<br/>(desired state — Part 07 ch.04)")]

    subgraph hub["HUB cluster — argocd namespace"]
      asc["ApplicationSet controller<br/>clusters generator:<br/>1 params set per registered cluster"]
      appHub["Application bookstore-hub<br/>→ fleet-overlays/dev"]
      appEast["Application bookstore-east<br/>→ fleet-overlays/staging"]
      appWest["Application bookstore-west<br/>→ a prod overlay (not shipped here)"]
      proj["AppProject bookstore-fleet<br/>(guardrail: this chapter)"]
    end

    subgraph hubc["HUB cluster — bookstore ns (PSA restricted)"]
      lh["Bookstore (dev overlay)"]
    end
    subgraph east["EAST cluster — bookstore ns"]
      le["Bookstore (staging overlay)"]
    end
    subgraph west["WEST cluster — bookstore ns"]
      lw["Bookstore (prod overlay)"]
    end

    git -->|"git fetch + kustomize build"| asc
    asc -->|"template per cluster<br/>(env label → overlay)"| appHub
    asc --> appEast
    asc --> appWest
    proj -. "scopes every generated App" .-> appHub
    appHub -->|"reconcile (pull)"| lh
    appEast -->|"reconcile cross-cluster"| le
    appWest -->|"reconcile cross-cluster"| lw
    note["ONE ApplicationSet → N Applications, one per cluster, each its own<br/>overlay by a cluster label. Stateful data (Postgres) does NOT span<br/>clusters — each cluster's DB is its own (data gravity; Part 08 ch.02)."]
    asc -.-> note
```

### Diagram B: topologies + what's portable (ASCII)

```
 MULTI-CLUSTER TOPOLOGIES — pick for the forcing function ───────────────────

  PER-ENV            PER-REGION         PER-TENANT         HUB-SPOKE
  ┌────┐ ┌────┐      ┌────┐ ┌────┐      ┌────┐ ┌────┐      ┌─────HUB─────┐
  │dev │ │prod│      │ us │ │ eu │      │ t1 │ │ t2 │      │ Argo/Karmada│
  └────┘ └────┘      └────┘ └────┘      └────┘ └────┘      └──┬───┬───┬──┘
  prod blast-        latency &          HARD isolation     spoke spoke spoke
  isolated from      data residency     / compliance       (workloads only)
  non-prod           per region         per tenant         one mgmt plane
   (compose: per-region × per-env = a MATRIX generator — 20-)

  PORTABLE vs NOT (design the NOT first)
  ───────────────────────────────────────────────────────────────────────────
   PORTABLE  ► declarative manifests (Kustomize overlays) → any cluster
              ► Argo CD ApplicationSet / Karmada policy (the delivery layer)
   NOT       ► STATEFUL DATA — Postgres has DATA GRAVITY; replicate/failover
              ► deliberately, do NOT span one DB across clusters (Part 08 ch.02)
   NOT FREE  ► cross-cluster Service discovery → multi-cluster MESH (ch.04) /
              ► Submariner / MCS API (needs non-overlapping CIDRs + a tunnel)

  FLEET MODELS:  ApplicationSet = GitOps reconciles same repo into N clusters
                 Karmada        = fleet apiserver SCHEDULES/spreads workloads
                 Cluster API    = creates/UPGRADES the clusters (orthogonal)
```

## Hands-on with the Bookstore

**Assumed working directory: the guide repo root (`full-guide/`).** This
chapter adds the **new** [`examples/bookstore/multicluster/`](../examples/bookstore/multicluster/)
tree and operates it. It does **not** modify the Kustomize tree, the
`examples/bookstore/argocd/` tree ([Part 07 ch.04](../07-delivery/04-gitops-argocd.md)),
or any canonical file. The fleet overlays reuse the Part 07 overlays and add
one component that drops the cluster-scoped objects. The fleet AppProject is
new, and the Part 07 `bookstore` project stays as it was.

We will: (0) the two-cluster requirement; (1) Argo CD on the hub, in a
`restricted` namespace; (2) scope each member's identity before the hub holds
one; (3) register the members with Secrets written by hand; (4) one
**ApplicationSet** that delivers the Bookstore to both, with a per-cluster
overlay; (5) the cross-cluster networking and data gravity reality, honestly;
(6) two clusters joined by a Cilium ClusterMesh; (7) a global Service, affinity
and a measured failover; (8) a policy across the mesh; (9) the MCS API as
concepts; (10) cells, a router, a stopped cell and a moved tenant.

> **The honest setup story (read first).** Multi-cluster needs at least two
> clusters. The lab for this chapter had one kind cluster, so the captured run
> used that cluster for both roles. Step 1 was checked with a chart render and
> a server dry run; its install was not run. Steps 2 and 3 ran against the
> cluster: the member identity was created in its own namespace, its rights
> were checked with impersonation and with its own token, and the hub's
> Secrets were applied as server dry runs. Steps 0, 1 (the install), 4 and 5
> were not run in that recording. The Argo CD controllers were not started,
> because the lab schedules heavy installs one at a time and the lock was
> taken. The
> ApplicationSet and AppProject were checked against the CRD schema that the
> pinned chart renders, not against a live controller. The captured output
> came from a lab cluster with a different name from the one this chapter
> prints, and the lab used its own namespace names. The transcript is
> `full-guide/examples/security-lab/evidence/11-06.txt`. Section 5's
> cross-cluster networking is explained, not reproduced. A later review pass
> added read-only checks: the chart render with digest pins, the controller's
> ClusterRole, and the internal kind address. Sections 6 to 8 were run later
> still, on two kind clusters (steps 7a to 7q, recorded on a GitHub-hosted
> runner). Section 9 covers the MCS API as concepts only, and Submariner is not
> run. Section 10 is a later recording on a runner too (steps 10a to 10q), and
> it closes the transcript.

### 0. The two-cluster requirement (honest, reproducible)

[`multicluster/00-two-cluster-topology.yaml`](../examples/bookstore/multicluster/00-two-cluster-topology.yaml)
is a **not-applied doc carrier** (same honesty pattern as the apiserver-level
`cluster/` files). Its header lists the commands the chapter runs, in the
chapter's order. The real artifacts are the `kind` commands here and the
`register_member` function in section 3, not `argocd cluster add`, which the
chapter forbids. Two clusters: a **hub** (runs Argo CD) and a member:

```sh
kind delete cluster --name bookstore-hub  2>/dev/null || true
kind delete cluster --name bookstore-east 2>/dev/null || true
kind create cluster --name bookstore-hub
kind create cluster --name bookstore-east
kubectl config get-contexts | grep bookstore   # kind-bookstore-hub / -east
```

### 1. Argo CD on the hub (pinned Helm, restricted namespace)

This repeats [Part 07 ch.04](../07-delivery/04-gitops-argocd.md) step 1 with
two changes. The chart is pinned to 10.11.6, which renders Argo CD v3.5.6
(checked with `helm show chart`). The namespace is labelled `restricted`
before the install. Part 07 ch.04 leaves it unlabelled. The chart's rendered
objects pass a restricted server dry run with their default values, so no
registry entry is needed. The lab checked that before any install:

```sh
ARGOCD_CHART_VERSION=10.11.6        # argo-cd chart; renders Argo CD v3.5.6
kubectl config use-context kind-bookstore-hub
helm repo add argo https://argoproj.github.io/argo-helm
helm repo update
kubectl create namespace argocd
kubectl label namespace argocd \
  pod-security.kubernetes.io/enforce=restricted \
  pod-security.kubernetes.io/audit=restricted \
  pod-security.kubernetes.io/warn=restricted
helm install argocd argo/argo-cd -n argocd \
  --version "$ARGOCD_CHART_VERSION" --wait \
  --set global.image.tag="v3.5.6@sha256:8e5cc5bb008df8a09dba439462e58c94c55b7735888d3ebde0c25fc05e4e5335" \
  --set dex.image.tag="v2.46.1@sha256:65b72ca0f4b0bf6d4ada84ec21da8851782563404ac7b8f926923d27ceced9ab" \
  --set redis.image.tag="8.6.4-alpine@sha256:2cc044fc5a07c9b701f8f1255a309ae9ad7856e694ac03513bf3648c01e40763"
kubectl -n argocd rollout status deploy/argocd-server
```

The chart's defaults name each image by tag alone. The three `--set` lines pin
the images by digest, the same way the guide pins the Vault and ESO images.
The digests are the registry's manifest digests for those tags. The check
below prints each image the render uses, with its count:

```sh
helm template argocd argo/argo-cd --version 10.11.6 --namespace argocd \
  --set global.image.tag="v3.5.6@sha256:8e5cc5bb008df8a09dba439462e58c94c55b7735888d3ebde0c25fc05e4e5335" \
  --set dex.image.tag="v2.46.1@sha256:65b72ca0f4b0bf6d4ada84ec21da8851782563404ac7b8f926923d27ceced9ab" \
  --set redis.image.tag="8.6.4-alpine@sha256:2cc044fc5a07c9b701f8f1255a309ae9ad7856e694ac03513bf3648c01e40763" \
  | grep -o 'image: [^ ]*' | sort | uniq -c
```

<!-- gate: output -->
```text
   1 image: ecr-public.aws.com/docker/library/redis:8.6.4-alpine@sha256:2cc044fc5a07c9b701f8f1255a309ae9ad7856e694ac03513bf3648c01e40763
   1 image: ghcr.io/dexidp/dex:v2.46.1@sha256:65b72ca0f4b0bf6d4ada84ec21da8851782563404ac7b8f926923d27ceced9ab
   8 image: quay.io/argoproj/argocd:v3.5.6@sha256:8e5cc5bb008df8a09dba439462e58c94c55b7735888d3ebde0c25fc05e4e5335
```

The chart's default install also gives the hub's application controller a
ClusterRole that matches every API group, resource and verb, and every
non-resource URL. The chart sets `createClusterRoles: true` by default, and
the render shows the rule:

```sh
helm template argocd argo/argo-cd --version 10.11.6 --namespace argocd \
  | python3 -c 'import sys,yaml; [print(d["metadata"]["name"], d["rules"]) for d in yaml.safe_load_all(sys.stdin) if d and d.get("kind")=="ClusterRole" and "application-controller" in d["metadata"]["name"]]'
```

<!-- gate: output -->
```text
argocd-application-controller [{'apiGroups': ['*'], 'resources': ['*'], 'verbs': ['*']}, {'nonResourceURLs': ['*'], 'verbs': ['*']}]
```

That is cluster-admin on the hub, and it is the residual of this design. The
hub's own controller already holds it, so scoping the member identities does
not shrink the hub's power. Setting `createClusterRoles=false` removes the
chart's ClusterRole, and the controller then needs RBAC that this chapter does
not write. The chapter keeps the default and names the residual. The hub
therefore needs the strictest controls in the fleet: the Secret rules in the
section below, and API access limited to the platform team.

The lab rendered the chart, then ran a server-side dry run of the 59 rendered
objects into the labelled namespace. The dry run accepted all of them, with
no Pod Security warning:

<!-- gate: output -->
```text
exit=0
59
0
```

The dry run was:

```sh
helm template argocd argo/argo-cd --version 10.11.6 --namespace argocd > argo-render.yaml
kubectl apply --server-side --field-manager=dryrun -n argocd --dry-run=server -f argo-render.yaml > dryrun.txt 2>&1; echo exit=$?
grep -c 'server dry run' dryrun.txt; grep -c 'would violate' dryrun.txt
```

A clean result means something only if the check can fail. The lab dry-ran
a Pod that `restricted` must refuse, and a Deployment that it only warns
about. The Pod was refused:

```text
Error from server (Forbidden): error when creating "STDIN": pods "psa-control" is forbidden: violates PodSecurity "restricted:latest": allowPrivilegeEscalation != false (container "app" must set securityContext.allowPrivilegeEscalation=false), unrestricted capabilities (container "app" must set securityContext.capabilities.drop=["ALL"]), runAsNonRoot != true (pod or container "app" must set securityContext.runAsNonRoot=true), seccompProfile (pod or container "app" must set securityContext.seccompProfile.type to "RuntimeDefault" or "Localhost")
```

The Deployment was accepted with this warning, which the chart's objects
did not produce:

<!-- gate: output -->
```text
Warning: would violate PodSecurity "restricted:latest": allowPrivilegeEscalation != false (container "app" must set securityContext.allowPrivilegeEscalation=false), unrestricted capabilities (container "app" must set securityContext.capabilities.drop=["ALL"]), runAsNonRoot != true (pod or container "app" must set securityContext.runAsNonRoot=true), seccompProfile (pod or container "app" must set securityContext.seccompProfile.type to "RuntimeDefault" or "Localhost")
```

The Pod's denial and the Deployment's warning are copies with the reader's
names. The lab's transcript holds the originals.

Installing Argo CD created the `argoproj.io` CRDs **including the
ApplicationSet controller** (bundled with the `argo-cd` Helm chart). **This is what
makes the ApplicationSet manifests dry-runnable**; before this, a client
dry-run prints `no matches for kind "ApplicationSet"` (the documented
CRD-intrinsic behaviour; each file header: the exact precedent of
`examples/bookstore/argocd/*.yaml` and `raw-manifests/70-`/`83-`).

To use the UI, port-forward `argocd-server` and read the first admin password
from the `argocd-initial-admin-secret` Secret. Change the password and delete
that Secret. This chapter uses `kubectl` only, so it does not log in with the
`argocd` CLI over a certificate it has not checked.

### 2. Scope each member's identity before the hub holds it

Do this on every member, the hub included, before the hub has a credential
for it. Each member gets a namespace for the identity, a ServiceAccount that
does not mount its token, and a Role that works only inside `bookstore`.

The Bookstore base also carries one `Namespace` and three `PriorityClass`
objects. Both kinds are cluster-scoped. The identity must not hold rights to
cluster-scoped objects, and RBAC cannot narrow a `create` to one object name.
So the platform team applies those two base files with its own identity, and
the fleet overlays drop them:

```sh
kubectl apply -f examples/bookstore/kustomize/base/00-namespace.yaml
kubectl apply -f examples/bookstore/kustomize/base/35-priorityclasses.yaml
```

The identity itself is four objects. The namespace carries the Pod Security
labels, the ServiceAccount has `automountServiceAccountToken: false`, and the
Role lists the namespaced kinds the fleet overlays render. It gives no access
to `Namespace`, `PriorityClass` or anything in another namespace.

Run the steps below on each member, the hub included. Point `kubectl` at the
member first:

```sh
kubectl config use-context kind-bookstore-east
```

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: fleet-system
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: fleet-argocd
  namespace: fleet-system
automountServiceAccountToken: false
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: fleet-deployer
  namespace: bookstore
rules:
  - apiGroups: [""]
    resources: [configmaps, limitranges, resourcequotas, secrets, serviceaccounts, services]
    verbs: [get, list, watch, create, update, patch, delete]
  - apiGroups: [apps]
    resources: [deployments, statefulsets]
    verbs: [get, list, watch, create, update, patch, delete]
  - apiGroups: [batch]
    resources: [cronjobs, jobs]
    verbs: [get, list, watch, create, update, patch, delete]
  - apiGroups: [autoscaling]
    resources: [horizontalpodautoscalers]
    verbs: [get, list, watch, create, update, patch, delete]
  - apiGroups: [policy]
    resources: [poddisruptionbudgets]
    verbs: [get, list, watch, create, update, patch, delete]
  - apiGroups: [networking.k8s.io]
    resources: [ingresses, networkpolicies]
    verbs: [get, list, watch, create, update, patch, delete]
  - apiGroups: [rbac.authorization.k8s.io]
    resources: [roles, rolebindings]
    verbs: [get, list, watch, create, update, patch, delete]
  - apiGroups: [""]
    resources: [pods]
    verbs: [get, list, watch]
  - apiGroups: [apps]
    resources: [replicasets]
    verbs: [get, list, watch]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: fleet-deployer
  namespace: bookstore
subjects:
  - kind: ServiceAccount
    name: fleet-argocd
    namespace: fleet-system
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: Role
  name: fleet-deployer
```

Save the block as `fleet-identity.yaml` and apply it to the member:

```sh
kubectl apply -f fleet-identity.yaml
```

Read the identity's rights with impersonation. The Role has to allow what the
fleet deploys and refuse what it must not:

```sh
kubectl get sa fleet-argocd -n fleet-system -o jsonpath='{.automountServiceAccountToken}'; echo
kubectl get secrets -n fleet-system --field-selector type=kubernetes.io/service-account-token -o name | wc -l
kubectl auth can-i create deployments.apps -n bookstore --as=system:serviceaccount:fleet-system:fleet-argocd
kubectl auth can-i get pods -n bookstore --as=system:serviceaccount:fleet-system:fleet-argocd
kubectl auth can-i get secrets -n bookstore --as=system:serviceaccount:fleet-system:fleet-argocd
kubectl auth can-i get secrets -n kube-system --as=system:serviceaccount:fleet-system:fleet-argocd
kubectl auth can-i list namespaces --as=system:serviceaccount:fleet-system:fleet-argocd
kubectl auth can-i create priorityclasses.scheduling.k8s.io --as=system:serviceaccount:fleet-system:fleet-argocd
```

<!-- gate: output -->
```text
false
# ...
       0
# ...
yes
# ...
yes
# ...
yes
# ...
no
# ...
Warning: resource 'namespaces' is not namespace scoped
# ...
no
# ...
Warning: resource 'priorityclasses' is not namespace scoped in group 'scheduling.k8s.io'
# ...
no
```

The identity cannot read `kube-system`, cannot list Namespaces, and cannot
create PriorityClasses, which can preempt other workloads. It can read every
Secret in `bookstore`, because a Deployment needs them. That is the one place
where the fleet identity holds data, and the next section explains what to
keep out of it. The ServiceAccount has no token Secret. Since Kubernetes 1.24
the control plane no longer creates one automatically, and the Kubernetes
documentation calls a long-lived token a risk, to be created only when the
TokenRequest API will not do.

The token is what the hub holds, so test the token itself. The first attempt
in the lab passed `--token` to the kubeconfig the lab already used. The request
still authenticated with that kubeconfig's client certificate, so the test said
nothing about the token. The test below builds a kubeconfig that holds only
the token:

```sh
kubectl config use-context kind-bookstore-east
TOKEN=$(kubectl create token fleet-argocd -n fleet-system --duration=24h)
kubectl config view --raw --minify -o jsonpath='{.clusters[0].cluster.certificate-authority-data}' | base64 -d > member-ca.crt
kubectl config set-cluster member --server="$(kubectl config view --minify -o jsonpath='{.clusters[0].cluster.server}')" --certificate-authority=member-ca.crt --embed-certs=true --kubeconfig=fleet.kubeconfig
kubectl config set-credentials fleet-argocd --token="$TOKEN" --kubeconfig=fleet.kubeconfig
kubectl config set-context fleet --cluster=member --user=fleet-argocd --kubeconfig=fleet.kubeconfig
kubectl --kubeconfig=fleet.kubeconfig --context=fleet auth can-i delete deployments.apps -n bookstore
kubectl --kubeconfig=fleet.kubeconfig --context=fleet get configmaps -n kube-system 2>&1 | head -1
kubectl --kubeconfig=fleet.kubeconfig --context=fleet get namespaces 2>&1 | head -1
rm -f fleet.kubeconfig member-ca.crt
```

The token can act in its own namespace. The first two denials below are the
deliberate ones, shown with the reader's names:

<!-- gate: output -->
```text
yes
```

```text
Error from server (Forbidden): configmaps is forbidden: User "system:serviceaccount:fleet-system:fleet-argocd" cannot list resource "configmaps" in API group "" in the namespace "kube-system"
Error from server (Forbidden): namespaces is forbidden: User "system:serviceaccount:fleet-system:fleet-argocd" cannot list resource "namespaces" in API group "" at the cluster scope
```

The token's lifetime is the second limit. `kubectl create token` asks for a
TokenRequest, and the Kubernetes documentation says that without a duration it
lasts one hour. The lab requested a 24-hour token and then a one-year token.
A short decoder (not shipped with this chapter) read each token's `exp` and
`iat` claims. The lab cluster did not cap the request at a short default:

<!-- gate: output -->
```text
lifetime_seconds: 86400
```

<!-- gate: output -->
```text
lifetime_seconds: 31536000
```

So set `--duration` explicitly. The hub is given 24 hours in this chapter, and
the rotation section below explains what that costs.

The fleet overlays must render inside this identity's Role. Dry-run each one
as the identity. A server dry run creates nothing, so the lab first created
the Role `catalog-config-reader` for real, because the RoleBinding in the
same overlay refers to it:

```sh
kubectl kustomize examples/bookstore/multicluster/fleet-overlays/dev | kubectl --as=system:serviceaccount:fleet-system:fleet-argocd apply --dry-run=server -n bookstore -f -
kubectl kustomize examples/bookstore/multicluster/fleet-overlays/staging | kubectl --as=system:serviceaccount:fleet-system:fleet-argocd apply --dry-run=server -n bookstore -f -
kubectl kustomize examples/bookstore/multicluster/fleet-overlays/dev | grep -cE '^kind: (Namespace|PriorityClass)$' || true
```

<!-- gate: output -->
```text
exit=0
41
# ...
exit=0
45
# ...
0
```

Each overlay has the same number of objects as its Part 07 overlay minus the
cluster-scoped kinds. The unfiltered Part 07 overlay, dry-run as the same
identity, is refused for the Namespace:

```text
Error from server (Forbidden): error when retrieving current configuration of:
from server for: "STDIN": namespaces "bookstore" is forbidden: User "system:serviceaccount:fleet-system:fleet-argocd" cannot get resource "namespaces" in API group "" in the namespace "bookstore"
```

### 3. Register the members with Secrets written by hand

Do not register members with `argocd cluster add`. Its source in the Argo CD
repository (the `util/clusterauth` package) installs the `argocd-manager`
ServiceAccount in `kube-system`, binds it to a ClusterRole named
`argocd-manager-role` with `*` on every API group, resource, verb and
non-resource URL, and stores a token Secret that does not expire. This
chapter's identity does the same job with one namespace's rights and a
24-hour token.

Each member is a Secret in the hub's `argocd` namespace. Argo CD reads the
label, the API address, the CA and the bearer token from it. The two templates
below hold variables only in the value fields, so each file is a complete,
valid Secret. The name and label are fixed per member:

```yaml
apiVersion: v1
kind: Secret
metadata:
  name: bookstore-east
  namespace: argocd
  labels:
    argocd.argoproj.io/secret-type: cluster
    bookstore.example.com/fleet: "true"
    env: staging
type: Opaque
stringData:
  name: east
  server: ${MEMBER_SERVER}
  config: |
    {"bearerToken": "${MEMBER_TOKEN}", "tlsClientConfig": {"caData": "${MEMBER_CA_B64}"}}
```

```yaml
apiVersion: v1
kind: Secret
metadata:
  name: bookstore-hub
  namespace: argocd
  labels:
    argocd.argoproj.io/secret-type: cluster
    bookstore.example.com/fleet: "true"
    env: dev
type: Opaque
stringData:
  name: hub
  server: ${MEMBER_SERVER}
  config: |
    {"bearerToken": "${MEMBER_TOKEN}", "tlsClientConfig": {"caData": "${MEMBER_CA_B64}"}}
```

This function fills the variables and applies the file. The token is held in
a shell variable and piped straight into `kubectl`. It is never printed and
never written to disk:

```sh
register_member() {  # FILE CONTEXT CLUSTER: write one member's cluster Secret to the hub
  export MEMBER_SERVER MEMBER_CA_B64 MEMBER_TOKEN
  # The Argo CD pods run inside the kind network. The kubeconfig holds the
  # host-loopback address, which they cannot reach, so take the internal one.
  MEMBER_SERVER=$(kind get kubeconfig --internal --name "$3" | awk '/server:/ {print $2; exit}')
  MEMBER_CA_B64=$(kubectl --context "$2" config view --raw --minify -o jsonpath='{.clusters[0].cluster.certificate-authority-data}')
  MEMBER_TOKEN=$(kubectl --context "$2" create token fleet-argocd -n fleet-system --duration=24h)
  envsubst < "$1" | kubectl --context kind-bookstore-hub apply -n argocd -f -
}
register_member member-secret-east.yaml kind-bookstore-east bookstore-east
register_member member-secret-hub.yaml kind-bookstore-hub bookstore-hub
kubectl -n argocd get secret -l argocd.argoproj.io/secret-type=cluster -o name | wc -l
```

The lab ran the first form of the function, with the same templates in its own
namespace. It applied both Secrets as server dry runs, so none was stored. The
count at the end is zero. After a real apply it reads 2.

<!-- gate: output -->
```text
secret/bookstore-east created (server dry run)
secret/bookstore-hub created (server dry run)
# ...
       0
```

The function above takes the internal address. The lab ran an earlier form,
which read the server from the kubeconfig context. For a kind cluster that
address is host-loopback (`https://127.0.0.1:<port>`), and a pod cannot reach
it, so that form would have registered members the controllers could not
contact. The earlier form was applied only as a server dry run, so nothing was
stored. The lab then read the internal address, and the names on the API
server certificate, with read-only commands on the lab's kind cluster. It did
not register a member with the new form:

```sh
kind get kubeconfig --internal --name sf-pilot | grep 'server:'
docker exec sf-pilot-control-plane openssl x509 -in /etc/kubernetes/pki/apiserver.crt -noout -ext subjectAltName
```

<!-- gate: output -->
```text
    server: https://sf-pilot-control-plane:6443
```

<!-- gate: output -->
```text
X509v3 Subject Alternative Name:
    DNS:kubernetes, DNS:kubernetes.default, DNS:kubernetes.default.svc, DNS:kubernetes.default.svc.cluster.local, DNS:localhost, DNS:sf-pilot-control-plane, IP Address:10.96.0.1, IP Address:172.18.0.2, IP Address:127.0.0.1
```

The internal address names the control-plane container, and the certificate
lists that name. The same check is the reason the function reads the server
from `kind get kubeconfig --internal`. The lab cluster is `sf-pilot`; the
chapter's clusters are `bookstore-hub` and `bookstore-east`, and their names
follow the same pattern.

The hub is a member too. Its own Argo CD uses the same identity to reach its
own API, so the hub holds a token to itself. Scope that one the same way.

Rotation is the open problem, and this chapter does not solve it. A 24-hour
token means re-running this function every day, from a machine that can reach
every member. That machine is itself a credential holder. The stored token is
the weakest form of this design. Two forms avoid storing it. An external
secret store can render the Secret from a source that rotates, which is how
[Secrets at scale](05-secrets-at-scale.md) keeps a credential out of Git. A
cloud workload identity can let the hub mint its own token from an IAM role
instead of holding one ([Part 10 ch.03](../10-cloud-and-managed-kubernetes/03-cloud-identity.md)).
This chapter builds neither: kind has no IAM, and the rotating source for
member tokens is outside its scope. It stores a token and names the cost.

### 4. One ApplicationSet → the Bookstore on both clusters

Apply the fleet AppProject and the ApplicationSet. The Part 07 `bookstore`
project allows one destination, the in-cluster API, so an Application for a
member would be refused. The fleet project allows the two members by their
Argo CD names, and the `bookstore` namespace on each. It allows no
cluster-scoped kind:

```sh
kubectl apply -n argocd -f examples/bookstore/multicluster/05-appproject-fleet.yaml
kubectl apply -n argocd -f examples/bookstore/multicluster/10-applicationset-cluster-generator.yaml
kubectl get applicationset -n argocd
kubectl get applications -n argocd
#   bookstore-hub   → fleet-overlays/dev      (on hub)
#   bookstore-east  → fleet-overlays/staging  (on east)
#   ONE object generated BOTH. Adding a third labelled member → a third
#   Application appears automatically (no edit). That is the fleet primitive.
```

The lab could not apply these objects, because the Argo CD CRDs are not
installed in it. It checked both files against the `applicationsets` and
`appprojects` schemas that the pinned chart renders, with unknown fields
rejected. A misspelt field fails that check:

```sh
kubectl apply -n argocd --dry-run=server -f examples/bookstore/multicluster/10-applicationset-cluster-generator.yaml
kubectl apply -n argocd --dry-run=server -f examples/bookstore/multicluster/05-appproject-fleet.yaml
```

<!-- gate: output -->
```text
error: resource mapping not found for name: "bookstore-fleet" namespace: "argocd" from "examples/bookstore/multicluster/10-applicationset-cluster-generator.yaml": no matches for kind "ApplicationSet" in version "argoproj.io/v1alpha1"
ensure CRDs are installed first
```

<!-- gate: output -->
```text
ApplicationSet/bookstore-fleet: valid against applicationsets.argoproj.io (v1alpha1, unknown fields rejected)
ApplicationSet/bookstore-fleet-matrix: valid against applicationsets.argoproj.io (v1alpha1, unknown fields rejected)
# ...
AppProject/bookstore-fleet: valid against appprojects.argoproj.io (v1alpha1, unknown fields rejected)
```

The **per-cluster overlay value** is the lesson: the *same* ApplicationSet
gives the hub the dev fleet overlay and the east member the staging fleet
overlay, purely from a cluster label, with no hand-written Application per
cluster. The two overlays are the Part 07 dev and staging overlays with the
cluster-scoped objects dropped.

The **matrix generator** variant
([`multicluster/20-applicationset-matrix-generator.yaml`](../examples/bookstore/multicluster/20-applicationset-matrix-generator.yaml))
is the (clusters × overlay-directories) product for "every environment on every
cluster". Apply **either** `10-` **or** `20-`, not both (they would both
generate Applications targeting the same clusters: the same "alternative, not
addition" rule as the Part 02 `50-`/`51-` pairing). The matrix variant also
needs a namespace per overlay before dev and staging can share a cluster. Both
overlays target `bookstore` today, and the example does not add that.

> **The honest local-vs-real-Git note (from Part 07 ch.04, still in force).**
> `repoURL` is the generic placeholder `https://github.com/your-org/bookstore`.
> With a real fork the generation + reconcile is fully real; with the
> placeholder Argo reports the repo unreachable, *expected*, the same GitOps
> honesty as [Part 07 ch.04](../07-delivery/04-gitops-argocd.md). The fleet
> *mechanics* (generator → N Applications → per-cluster overlay) are not
> faked; only the repo location is substituted.

### 5. Cross-cluster networking & data gravity: the honest reality

The Bookstore now runs on **two clusters**, but each cluster's `catalog`
**cannot** reach the *other* cluster's `postgres`: Services are
cluster-local; cross-cluster discovery needs a **multi-cluster mesh**
([ch.04](04-service-mesh.md), with a shared trust domain) or **Submariner** /
the **MCS API** (`ServiceExport`/`ServiceImport`), all of which require
**non-overlapping pod CIDRs + a tunnel** between clusters (the overlap check
is in [02.02 step 6c](../02-networking/02-services.md#step-6c-the-address-plan)).
The Cilium path is
reproduced in [section 6](#6-two-clusters-one-mesh-cilium-clustermesh-on-kind),
and Submariner and the MCS API are not (the `00-` topology file documents the
distinct-CIDR kind config you would need). For the Bookstore itself, nothing
crosses a cluster yet:

```sh
# Each cluster's Bookstore is self-contained: hub's catalog → hub's postgres,
# east's catalog → east's postgres. They are NOT one system across clusters.
kubectl --context kind-bookstore-east get pods -n bookstore   # east's OWN DB
# Postgres has DATA GRAVITY: you do NOT span one Postgres across clusters.
# The fleet pattern is per-cluster data + deliberate replication/failover
# and a tested DR runbook (Part 08 ch.02). The DECLARATIVE state is portable
# (Argo rebuilds it anywhere); the DATA is not — design that first.
```

The **Karmada alternative** ([`multicluster/30-karmada-propagationpolicy.yaml`](../examples/bookstore/multicluster/30-karmada-propagationpolicy.yaml))
is shown as the *fleet-control-plane* model (apply a workload + a
`PropagationPolicy` to a Karmada apiserver; it spreads replicas across
members); heavier to install than ApplicationSet (its header documents the
CRD-intrinsic dry-run and that it targets the *Karmada* apiserver, not a
member cluster). Clean up:

```sh
kubectl delete -n argocd -f examples/bookstore/multicluster/10-applicationset-cluster-generator.yaml --ignore-not-found
kubectl delete -n argocd -f examples/bookstore/multicluster/05-appproject-fleet.yaml --ignore-not-found
kubectl -n argocd delete secret -l argocd.argoproj.io/secret-type=cluster
kubectl --context kind-bookstore-east delete namespace fleet-system bookstore
helm uninstall argocd -n argocd
kubectl delete namespace argocd
kind delete cluster --name bookstore-hub
kind delete cluster --name bookstore-east
```

### 6. Two clusters, one mesh: Cilium ClusterMesh on kind

**Run it with its script.** The blocks of sections 6 to 8 show what
[labs/11-06-clustermesh.sh](../examples/security-lab/labs/11-06-clustermesh.sh)
runs, so do not paste them one by one. From the root of the repository:
`bash full-guide/examples/security-lab/labs/11-06-clustermesh.sh`. It needs a
Linux host with a local Docker engine, and it makes and deletes its own
clusters.

Section 5 said that a Service in one cluster is not reachable from another
cluster on its own. Cilium's answer is ClusterMesh. Sections 6 to 8 run it on
two kind clusters, and section 9 covers the MCS API as concepts only. The
recording of these sections (steps 7a to 7q of the transcript) was made on a
GitHub Actions runner, not on the lab host: the
[header of steps 7a to 7q](../examples/security-lab/evidence/11-06.txt) gives
the runner (Ubuntu 26.04.1 LTS, 4 vCPU, about 16 GiB) and its run number,
49841194322.

Among other things, Cilium's setup page requires this of the clusters of a
mesh:

- each cluster has a unique name (lowercase letters and digits at both ends,
  dashes inside, 32 characters at most) and a unique numeric id from 1 to
  255;
- the Pod CIDRs do not overlap across clusters or nodes;
- the nodes of all clusters reach each other on their InternalIP;
- with a native-routed datapath only, the network between the clusters allows
  Pod-to-Pod traffic on any port the Pods use, and the native routing CIDR
  covers the Pod CIDRs of every cluster.

The last item is the one to check first on EKS, where
[14.15](../14-eks-in-production-a-to-z/15-cilium-ebpf-on-eks.md) recommends
native routing and security groups sit between the nodes. The lab set no
routing mode, so it ran the chart's default, which `values.yaml` of chart
1.20.5 gives as `tunnel` (VXLAN). That is read from the chart, not from the
cluster: the transcript does not read the datapath back, and the lab did not
test native routing or a firewall between the nodes.

In tunnel mode the rule that matters between the clusters' nodes is not
Pod-to-Pod traffic but the tunnel itself. Cilium's
[system requirements](https://docs.cilium.io/en/v1.20/operations/system_requirements/)
list UDP 8472 for VXLAN (UDP 6081 for Geneve), TCP 4240 or ICMP for
`cilium-health`, and UDP 51871 if WireGuard is on. The other cluster must also
reach the `clustermesh-apiserver`: port 2379 behind a LoadBalancer, or 32379
for the NodePort the lab uses.

The Service CIDRs are not on that list. The lab keeps them apart as well, so a
ClusterIP never names two things. That part is the lab's own choice. The two
kind nodes are containers on one Docker network, which gives the node-to-node
reachability.

The commands below use `A` and `B` for the two kube contexts, `CA` and `CB`
for the two cluster names and `NS` for the namespace. The script sets them, and
you set them to follow along:

```bash
CA=p11-06-a CB=p11-06-b A=kind-$CA B=kind-$CB NS=p11-06-app
```

Each cluster is the Cilium cluster of
[02.07](../02-networking/07-service-data-path.md): no default CNI, no
kube-proxy, the restricted Pod Security default mounted into the node, and a
throwaway etcd without fsync. Its `nodes:` part is written out by the
`mkconfig` function of the script, in the same shape as that chapter's file,
with the node image pinned by digest. What this lab adds is a cluster name and
two address ranges of its own. Cluster A's file starts like this, and `<repo>`
below stands for your checkout of the guide:

```yaml
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
name: p11-06-a
networking:
  kubeProxyMode: "none"
  disableDefaultCNI: true
  podSubnet: "10.10.0.0/16"
  serviceSubnet: "10.11.0.0/16"
# nodes: one control-plane node as in 02.07, with the kubeadm patch
# (unsafe-no-fsync on etcd, the admission config file mounted from <repo>)
```

`unsafe-no-fsync` is safe only for a cluster you throw away, and these are
deleted at the end of the section. Cluster B's file is the same with the name
`p11-06-b`, `podSubnet: "10.20.0.0/16"` and `serviceSubnet: "10.21.0.0/16"`.
Step 7c prints the four ranges:

```bash
grep -A6 '^networking' kind-$CA.yaml kind-$CB.yaml | grep -E 'Subnet'
```

<!-- gate: output -->
```text
kind-p11-06-a.yaml-  podSubnet: "10.10.0.0/16"
kind-p11-06-a.yaml-  serviceSubnet: "10.11.0.0/16"
kind-p11-06-b.yaml-  podSubnet: "10.20.0.0/16"
kind-p11-06-b.yaml-  serviceSubnet: "10.21.0.0/16"
```

Create both clusters with `kind create cluster --config kind-$CA.yaml` and the
same for `$CB`. Both nodes sit on the Docker network `kind`:

```bash
docker network inspect kind -f '{{range .Containers}}{{.Name}} {{end}}' | tr ' ' '\n' | grep '^p11-06-' | sort
```

<!-- gate: output -->
```text
p11-06-a-control-plane
p11-06-b-control-plane
```

Cilium is installed from the chart as in 02.07: version 1.20.5, kube-proxy
replacement on, Hubble off. The script downloads the chart as `cilium.tgz`
and checks it against the digest in Cilium's repository index. The two new
values are the cluster name and id, shown here for cluster A (step 7d). Cluster
B takes `cluster.name=p11-06-b`, `cluster.id=2` and its own control-plane
name:

```bash
helm --kube-context kind-p11-06-a install cilium cilium.tgz --namespace kube-system --set image.pullPolicy=IfNotPresent --set ipam.mode=kubernetes --set kubeProxyReplacement=true --set k8sServiceHost=p11-06-a-control-plane --set k8sServicePort=6443 --set hubble.enabled=false --set envoy.enabled=false --set operator.replicas=1 --set cluster.name=p11-06-a --set cluster.id=1
```

Wait for the DaemonSet, the operator and CoreDNS to roll out in each cluster.
Then read the name and id back from the `cilium-config` ConfigMap:

```bash
for c in $A $B; do echo "$c: $(kubectl --context $c -n kube-system get cm cilium-config -o jsonpath='cluster-name={.data.cluster-name} cluster-id={.data.cluster-id}')"; done
```

<!-- gate: output -->
```text
kind-p11-06-a: cluster-name=p11-06-a cluster-id=1
kind-p11-06-b: cluster-name=p11-06-b cluster-id=2
```

Each node takes its Pod CIDR from its own cluster's range, so the two ranges
do not overlap, and the API Service of each cluster sits in its own Service
range:

```bash
for c in $A $B; do echo "$c: node podCIDR $(kubectl --context $c get nodes -o jsonpath='{.items[0].spec.podCIDR}'), API Service IP $(kubectl --context $c get svc kubernetes -o jsonpath='{.spec.clusterIP}')"; done
```

<!-- gate: output -->
```text
kind-p11-06-a: node podCIDR 10.10.0.0/24, API Service IP 10.11.0.1
kind-p11-06-b: node podCIDR 10.20.0.0/24, API Service IP 10.21.0.1
```

Each cluster now runs a `clustermesh-apiserver`, and the other cluster has to
reach it. In a cloud, a LoadBalancer Service gives it an address. kind has no
load-balancer controller, so the lab uses a NodePort. The chart default is
also NodePort, on port 32379. A NodePort ties the mesh to node addresses, and
the CLI warns about it as it enables the mesh (step 7g):

```bash
cilium clustermesh enable --context $A --service-type NodePort 2>&1 | sed 's/^[^A-Za-z0-9]* *//' | grep -v 'deprecated name'
cilium clustermesh enable --context $B --service-type NodePort 2>&1 | sed 's/^[^A-Za-z0-9]* *//' | grep -v 'deprecated name'
```

<!-- gate: output -->
```text
Using service type NodePort may fail when nodes are removed from the cluster!
Using service type NodePort may fail when nodes are removed from the cluster!
```

The Service exposes 2379 on node port 32379, and its Pod holds three
containers, `etcd`, `apiserver` and `kvstoremesh`:

```bash
kubectl --context $A -n kube-system get svc clustermesh-apiserver
kubectl --context $A -n kube-system get pods -l k8s-app=clustermesh-apiserver -o jsonpath='{range .items[*].spec.containers[*]}{.name}{"\n"}{end}'
```

<!-- gate: output -->
```text
NAME                    TYPE       CLUSTER-IP      EXTERNAL-IP   PORT(S)          AGE
clustermesh-apiserver   NodePort   10.11.162.249   <none>        2379:32379/TCP   26s
etcd
apiserver
kvstoremesh
```

A production mesh gives this Service an internal load balancer instead of a
node port. The lab does not test that. The clustermesh-apiserver holds the
state of its cluster (Services, endpoints, identities) for the other cluster
to read, so treat it as a network endpoint that needs a boundary of its own:
reachable from the other cluster's nodes only, and over TLS with the
certificates that the connect step exchanges.

The third container, `kvstoremesh`, reads the state of the remote clusters and
caches it in the local cluster's own etcd, so the agents read a local copy
instead of reaching into the other cluster (Cilium's Helm reference, value
`clustermesh.apiserver.kvstoremesh.enabled`). That is why the status below
counts KVStoreMesh replicas as well as nodes. The Cluster Mesh internals
paragraph of [14.15](../14-eks-in-production-a-to-z/15-cilium-ebpf-on-eks.md)
describes the same mesh from the EKS side.

Connecting the clusters exchanges their CA certificates. Each cluster here
has its own CA, so the first connect is refused (step 7h, a deliberate
step):

```bash
cilium clustermesh connect --context $A --destination-context $B 2>&1 | sed 's/^[^A-Za-z0-9]* *//' | grep -v 'deprecated name'
```

<!-- gate: output -->
```text
Extracting access information of cluster p11-06-a...
Extracting secrets from cluster p11-06-a...
Service type NodePort detected! Service may fail when nodes are removed from the cluster!
# ...
Extracting access information of cluster p11-06-b...
Extracting secrets from cluster p11-06-b...
Service type NodePort detected! Service may fail when nodes are removed from the cluster!
# ...
Error: Unable to connect cluster: Cilium CA certificates do not match between clusters p11-06-a and p11-06-b. Use --allow-mismatching-ca to allow this by adding remote CAs to the CA bundle
```

The refusal is the default, and `--allow-mismatching-ca` is the explicit
choice to accept it. It adds each remote CA to the CA bundle of the other
cluster (step 7i):

```bash
cilium clustermesh connect --context $A --destination-context $B --allow-mismatching-ca 2>&1 | sed 's/^[^A-Za-z0-9]* *//' | grep -v 'deprecated name'
```

<!-- gate: output -->
```text
Extracting access information of cluster p11-06-a...
Extracting secrets from cluster p11-06-a...
Service type NodePort detected! Service may fail when nodes are removed from the cluster!
# ...
Extracting access information of cluster p11-06-b...
Extracting secrets from cluster p11-06-b...
Service type NodePort detected! Service may fail when nodes are removed from the cluster!
# ...
Cilium CA certificates do not match between clusters p11-06-a and p11-06-b. Remote cluster CA will be trusted in the CA bundle
Configuring Cilium in cluster kind-p11-06-a to connect to cluster kind-p11-06-b
# ...
Configuring Cilium in cluster kind-p11-06-b to connect to cluster kind-p11-06-a
# ...
Connected cluster kind-p11-06-a <=> kind-p11-06-b!
```

Each cluster keeps its own CA and now also trusts the other one's. The two
CAs stay different, which is a smaller change than copying one CA into both
clusters. It is still a decision to trust, and the mesh is one trust domain
afterwards: section 8 shows what that means for policy. Ask for the status:

```bash
cilium clustermesh status --context $A --wait 2>&1 | sed 's/^[^A-Za-z0-9]* *//' | grep -v 'deprecated name'
```

<!-- gate: output -->
```text
All 1 nodes are connected to all clusters [min:1 / avg:1.0 / max:1]
All 1 KVStoreMesh replicas are connected to all clusters [min:1 / avg:1.0 / max:1]
# ...
Cluster Connections:
p11-06-b: 1/1 configured, 1/1 connected - KVStoreMesh: 1/1 configured, 1/1 connected
```

If a mesh stays at 0 of 1 connected, test the link to the other cluster.
With KVStoreMesh enabled, which is the default and is running here (the
`kvstoremesh` container of the first `get pods` above), Cilium's
[troubleshooting page](https://docs.cilium.io/en/v1.20/operations/troubleshooting/#troubleshooting-clustermesh-automatic-verification)
says that `cilium-dbg troubleshoot clustermesh` in a Cilium agent checks only
the connections from the agents to the local cache, and that its output is
expected to be the same for all the clusters. It is not the check of the link
to the remote cluster, and a healthy result from it does not show that the
link works. Step 7i ran it in cluster A's agent, and the address it printed is
the ClusterIP of A's own `clustermesh-apiserver`, the one in the `get svc`
output of section 6:

```bash
kubectl --context $A -n kube-system exec ds/cilium -c cilium-agent -- cilium-dbg troubleshoot clustermesh 2>&1 | sed -E 's/[^ -~]+ ?//g' | head -8
```

<!-- gate: output -->
```text
Found 1 cluster configurations

Cluster "p11-06-b":
Configuration path: /var/lib/cilium/clustermesh/p11-06-b

Endpoints:
   - https://clustermesh-apiserver.kube-system.svc:2379
     Hostname resolved to: 10.11.162.249
# ...
```

The check of the link to the other cluster runs in the `kvstoremesh`
container of the local `clustermesh-apiserver`, and the troubleshooting page
gives that command. The same step 7i ran it. Here the endpoint is cluster B's
(`p11-06-b.mesh.cilium.io` on node port 32379, resolved to a node address on
the kind network) and the check reports the TCP connection, the TLS handshake
and the certificate B presented. `head` keeps fourteen lines, so the output
is cut off in the middle of the certificate details:

```bash
kubectl --context $A -n kube-system exec deploy/clustermesh-apiserver -c kvstoremesh -- clustermesh-apiserver kvstoremesh-dbg troubleshoot 2>&1 | sed -E 's/[^ -~]+ ?//g' | head -14
```

<!-- gate: output -->
```text
Found 1 cluster configurations

Cluster "p11-06-b":
Configuration path: /var/lib/cilium/clustermesh/p11-06-b

Endpoints:
   - https://p11-06-b.mesh.cilium.io:32379
     Hostname resolved to: 172.18.0.3
     TCP connection successfully established to 172.18.0.3:32379
     TLS connection successfully established to 172.18.0.3:32379
      Negotiated TLS version: TLS 1.3, ciphersuite TLS_AES_128_GCM_SHA256
      TLS certificates presented by the server:
        - Serial number:       1a:83:d9:86:d6:cf:0e:ad:50:f2:70:7a:bf:e5:5f:88:4b:a7:90:a6
          Subject:             CN=clustermesh-apiserver.kube-system.svc
```

The lab's mesh needed no repair, so both outputs are the healthy case. The
lab did not break the link on purpose, so what either command prints for a
broken one is not shown here.

The footprint was measured in the same run (step 7p). The two node containers
used 1.095 GiB and 1.082 GiB, and the host's memory pressure stayed at zero
(`some avg10=0.00`). The limit column is the runner's memory, not what the lab
needs:

```bash
docker stats --no-stream --format 'table {{.Name}}\t{{.MemUsage}}' $(docker ps --format '{{.Names}}' | grep '^p11-06-')
```

<!-- gate: output -->
```text
NAME                     MEM USAGE / LIMIT
p11-06-b-control-plane   1.095GiB / 15.61GiB
p11-06-a-control-plane   1.082GiB / 15.61GiB
```

The lab needs about 3 to 4 GiB on a laptop. That figure is an estimate, not a
measurement: it adds the two node containers, the Docker daemon and the page
cache. Nobody has run the lab on a laptop, so run it alone, with nothing
else large open.

### 7. A global Service, affinity and a measured failover

The workloads follow the baseline of [01.01](../01-core-workloads/01-pods.md):
a namespace at `restricted`, an agnhost 2.56 image pinned by digest, a
ServiceAccount for each workload with no token mounted, a non-root user, a
read-only root filesystem, no capabilities, a memory limit and an `emptyDir`
at `/tmp` capped by a `sizeLimit`. The script
writes one file for each cluster. This is cluster A's: the namespace, the two
ServiceAccounts, the Service `web`, the backend `web-a` and a `client` that
the section uses to send requests. agnhost's `netexec` answers `/hostname`
with the Pod name, and the client image has `curl`.

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: p11-06-app
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
---
apiVersion: v1
kind: ServiceAccount
metadata: {name: web, namespace: p11-06-app}
automountServiceAccountToken: false
---
apiVersion: v1
kind: ServiceAccount
metadata: {name: client, namespace: p11-06-app}
automountServiceAccountToken: false
---
apiVersion: v1
kind: Service
metadata: {name: web, namespace: p11-06-app}
spec:
  selector: {app: web}
  ports:
    - {name: http, port: 80, targetPort: 8080}
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: web-a, namespace: p11-06-app}
spec:
  replicas: 1
  selector:
    matchLabels: {app: web, name: web-a}
  template:
    metadata:
      labels: {app: web, name: web-a}
    spec:
      serviceAccountName: web
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65534
        runAsGroup: 65534
        seccompProfile: {type: RuntimeDefault}
      containers:
        - name: app
          # registry.k8s.io/e2e-test-images/agnhost:2.56
          image: registry.k8s.io/e2e-test-images/agnhost@sha256:352a050380078cb2a1c246357a0dfa2fcf243ee416b92ff28b44a01d1b4b0294
          args: ["netexec", "--http-port=8080", "--udp-port=8081"]
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: ["ALL"]}
          resources:
            requests: {cpu: 10m, memory: 16Mi}
            limits: {memory: 64Mi}
          volumeMounts:
            - {name: tmp, mountPath: /tmp}
      volumes:
        - {name: tmp, emptyDir: {sizeLimit: 16Mi}}
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: client, namespace: p11-06-app}
spec:
  replicas: 1
  selector:
    matchLabels: {app: client, name: client}
  template:
    metadata:
      labels: {app: client, name: client}
    spec:
      serviceAccountName: client
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65534
        runAsGroup: 65534
        seccompProfile: {type: RuntimeDefault}
      containers:
        - name: app
          # registry.k8s.io/e2e-test-images/agnhost:2.56
          image: registry.k8s.io/e2e-test-images/agnhost@sha256:352a050380078cb2a1c246357a0dfa2fcf243ee416b92ff28b44a01d1b4b0294
          args: ["pause"]
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: ["ALL"]}
          resources:
            requests: {cpu: 10m, memory: 16Mi}
            limits: {memory: 64Mi}
          volumeMounts:
            - {name: tmp, mountPath: /tmp}
      volumes:
        - {name: tmp, emptyDir: {sizeLimit: 16Mi}}
```

Save it as `app-a.yaml`. Cluster B gets the same file with the backend named
`web-b`. The labels `app: web` and `app: client` are what the Service and, in
section 8, the policy select on. The namespace has no default-deny
NetworkPolicy of its own, as [02.06](../02-networking/06-network-policies.md)
adds to a real one: this lab needs only the one policy of section 8.

```bash
sed 's/web-a/web-b/g' app-a.yaml > app-b.yaml
kubectl --context $A apply -f app-a.yaml
kubectl --context $B apply -f app-b.yaml
```

<!-- gate: output -->
```text
namespace/p11-06-app created
serviceaccount/web created
serviceaccount/client created
service/web created
deployment.apps/web-a created
deployment.apps/client created
namespace/p11-06-app created
serviceaccount/web created
serviceaccount/client created
service/web created
deployment.apps/web-b created
deployment.apps/client created
```

Wait for the rollouts in both clusters:

```bash
for c in $A $B; do kubectl --context $c -n $NS rollout status deployment --timeout=300s 2>&1 | tail -2; done
```

<!-- gate: output -->
```text
deployment "client" successfully rolled out
deployment "web-a" successfully rolled out
Waiting for deployment "web-b" rollout to finish: 0 of 1 updated replicas are available...
deployment "web-b" successfully rolled out
```

The helper `hits` sends the given number of requests from the client Pod of a
cluster and counts the backend names that answer, with the Pod's hash suffix
removed (step 7e):

```bash
hits() { kubectl --context "$1" -n $NS exec deploy/client -- sh -c 'for i in $(seq 1 '"$2"'); do curl -s -m 2 http://web/hostname || echo fail; echo; done' | sed -E 's/-[a-z0-9]+-[a-z0-9]+$//' | grep . | sort | uniq -c; }
echo "20 requests from the client in A:"; hits $A 20
echo "20 requests from the client in B:"; hits $B 20
```

<!-- gate: output -->
```text
20 requests from the client in A:
     20 web-a
20 requests from the client in B:
     20 web-b
```

The Service is cluster-local. A reaches only `web-a` and B only `web-b`, and no
request crossed over. All forty requests were answered. An
earlier run of the same script had nine failed requests from B's client in
this first batch. This chapter does not explain them and does not guess at a
cause, so do not expect the batch to be clean every time.
Scaling A's backend to zero shows what a cluster-local Service does without
a backend (step 7f, a deliberate step). The command also scales it back:

```bash
kubectl --context $A -n $NS scale deployment web-a --replicas=0 && kubectl --context $A -n $NS wait --for=delete pod -l name=web-a --timeout=60s
hits $A 5
kubectl --context $A -n $NS scale deployment web-a --replicas=1 && kubectl --context $A -n $NS rollout status deployment/web-a --timeout=120s
```

<!-- gate: output -->
```text
# ...
      5 fail
deployment.apps/web-a scaled
Waiting for deployment "web-a" rollout to finish: 0 of 1 updated replicas are available...
deployment "web-a" successfully rolled out
```

All five requests failed, although B has a healthy backend. That is the gap a
global Service closes. A global Service is the Service of the same name and
namespace in each cluster, with the annotation `service.cilium.io/global` set
to `"true"` on each copy. Cilium then load-balances across the backends of
every cluster that carries it, and a global Service shares its own backends by
default. Step 7j annotates both copies and asks again:

```bash
for c in $A $B; do kubectl --context $c -n $NS annotate service web service.cilium.io/global=true; done
sleep 5
echo "20 requests from the client in A:"; hits $A 20
echo "20 requests from the client in B:"; hits $B 20
```

<!-- gate: output -->
```text
service/web annotated
service/web annotated
20 requests from the client in A:
      8 web-a
     12 web-b
20 requests from the client in B:
     10 web-a
     10 web-b
```

Both clients now get answers from both clusters. The split is not fixed: the
run gave A eight answers from `web-a` and twelve from `web-b`, and a second
run would give other numbers. Cilium's service list shows one backend from
each cluster's Pod CIDR under the same ClusterIP, which is the point of a
global Service (same step):

```bash
CIP=$(kubectl --context $A -n $NS get svc web -o jsonpath='{.spec.clusterIP}')
kubectl --context $A -n kube-system exec ds/cilium -c cilium-agent -- cilium-dbg service list | awk -v k=" $CIP:80/TCP" 'index($0,k){p=1; print; next} p && $2=="=>"{print; next} {p=0}'
```

<!-- gate: output -->
```text
5    10.11.237.119:80/TCP     ClusterIP      1 => 10.10.0.181:8080/TCP (active)
                                             2 => 10.20.0.141:8080/TCP (active)
```

Often you want the local backends first and the remote ones only as a spare.
That is what `service.cilium.io/affinity: local` says. By the affinity page,
remote endpoints are used if and only if all of the local backends are not
available or unhealthy (step 7k):

```bash
for c in $A $B; do kubectl --context $c -n $NS annotate service web service.cilium.io/affinity=local; done
sleep 5
echo "20 requests from the client in A:"; hits $A 20
echo "20 requests from the client in B:"; hits $B 20
CIP=$(kubectl --context $A -n $NS get svc web -o jsonpath='{.spec.clusterIP}')
kubectl --context $A -n kube-system exec ds/cilium -c cilium-agent -- cilium-dbg service list --clustermesh-affinity | awk -v k=" $CIP:80/TCP" 'index($0,k){p=1; print; next} p && $2=="=>"{print; next} {p=0}'
```

<!-- gate: output -->
```text
service/web annotated
service/web annotated
20 requests from the client in A:
     20 web-a
20 requests from the client in B:
     20 web-b
# ...
5    10.11.237.119:80/TCP     ClusterIP      1 => 10.10.0.181:8080/TCP (active) (preferred)
```

Each client stays in its own cluster. The `(preferred)` marker of
`--clustermesh-affinity` shows which backend the cluster uses first: here, the
backend in A.

Now the failover (step 7l). The client in A makes 80 requests, 0.25 seconds
apart. Six seconds in, the backends in A are scaled to zero. The run-length
counts of the answers are the result:

```bash
kubectl --context $A -n $NS exec deploy/client -- sh -c 'for i in $(seq 1 80); do echo "$(curl -s -m 1 http://web/hostname || echo fail)"; sleep 0.25; done' > loop.txt &
sleep 6
kubectl --context $A -n $NS scale deployment web-a --replicas=0
wait
sed -E 's/-[a-z0-9]+-[a-z0-9]+$//' loop.txt | grep . | uniq -c
```

<!-- gate: output -->
```text
deployment.apps/web-a scaled
     24 web-a
      1 fail
     55 web-b
```

Afterwards the service list shows only the backend in B, marked preferred,
and the client in A reaches `web-b` every time (same step):

```bash
CIP=$(kubectl --context $A -n $NS get svc web -o jsonpath='{.spec.clusterIP}')
kubectl --context $A -n kube-system exec ds/cilium -c cilium-agent -- cilium-dbg service list --clustermesh-affinity | awk -v k=" $CIP:80/TCP" 'index($0,k){p=1; print; next} p && $2=="=>"{print; next} {p=0}'
echo "20 requests from the client in A:"; hits $A 20
```

<!-- gate: output -->
```text
5    10.11.237.119:80/TCP     ClusterIP      1 => 10.20.0.141:8080/TCP (active) (preferred)
20 requests from the client in A:
     20 web-b
```

Read the result for what it is. In 80 requests, 24 were answered by `web-a`,
one failed and 55 were answered by `web-b`. It is one run, and the failed
request is what this run saw, not a rate. The run did not time the switch:
the recovery is read from the counts, not from a clock. Scaling to zero also
removes the endpoints in an orderly way. A cluster that disappears is a
different failure, and the lab did not test one (see
[Cited, not run](#cited-not-run)). Leave `web-a` at zero: section 8 needs a
client whose only backend is in B, and it scales `web-a` back at the end.

The annotation used throughout is `service.cilium.io/global`, the name in the
1.20 docs. The older name `io.cilium/global-service` is still defined as an
alias in the 1.20.5 source, and this chapter uses the documented name. A
second annotation,
`service.cilium.io/global-sync-endpoint-slices`, also synchronises the
remote endpoints as EndpointSlices. The 1.20 docs mark it Beta, and the lab
did not run it.

### 8. Policy across the mesh

A mesh is one trust domain. Once two clusters are connected, a client in one
can reach a backend in the other, and the only thing that says whether it may
is policy. Three rules from the Cilium 1.20 docs and chart shape that
decision:

- A policy selects the endpoints of its own cluster only, unless it names a
  cluster. In Cilium 1.18 and lower a policy selected the endpoints of all
  clusters. The chart value is `clustermesh.policyDefaultLocalCluster`, and it
  defaults to true.
- Policies are not distributed. A policy in B does nothing for A, so apply
  the policy in every cluster that needs it.
- Cross-cluster traffic needs both namespaces to be global, and a global
  Service has to live in a global namespace. The chart value is
  `clustermesh.defaultGlobalNamespace`, and it defaults to true.

Step 7m applies a policy in B that admits only clients labelled `app: client`,
on port 8080. A policy that selects `web` admits only what its rules list, so
the Pods of `web` in B now refuse everything else. The client in A is a
client in another cluster, and with the default above the policy does not see
it as one of its own. A has no backend at this point (section 7 left `web-a` at
zero), so its requests go to B. This is a deliberate step: A is refused and
B's own client is allowed.

```bash
kubectl --context $B apply -f - <<'YAML'
apiVersion: cilium.io/v2
kind: CiliumNetworkPolicy
metadata: {name: web-from-local-clients, namespace: p11-06-app}
spec:
  endpointSelector:
    matchLabels: {app: web}
  ingress:
    - fromEndpoints:
        - matchLabels: {app: client}
      toPorts:
        - ports: [{port: "8080", protocol: TCP}]
YAML
sleep 5
echo "10 requests from the client in A, whose only backend is now in B:"; hits $A 10
echo "10 requests from the client in B:"; hits $B 10
```

<!-- gate: output -->
```text
ciliumnetworkpolicy.cilium.io/web-from-local-clients created
10 requests from the client in A, whose only backend is now in B:
     10 fail
10 requests from the client in B:
     10 web-b
```

Step 7n names the cluster of the client that should be allowed. The label is
`io.cilium.k8s.policy.cluster`, and its value is the cluster name of the
client:

```bash
kubectl --context $B apply -f - <<'YAML'
apiVersion: cilium.io/v2
kind: CiliumNetworkPolicy
metadata: {name: web-from-cluster-a, namespace: p11-06-app}
spec:
  endpointSelector:
    matchLabels: {app: web}
  ingress:
    - fromEndpoints:
        - matchLabels:
            app: client
            io.cilium.k8s.policy.cluster: p11-06-a
      toPorts:
        - ports: [{port: "8080", protocol: TCP}]
YAML
sleep 5
echo "10 requests from the client in A:"; hits $A 10
```

<!-- gate: output -->
```text
ciliumnetworkpolicy.cilium.io/web-from-cluster-a created
10 requests from the client in A:
     10 web-b
```

Both policies stay in B, and their allow rules add up: the first still admits
the local client, and the second admits the client from A. The policy is the
trust boundary of the mesh now, so write it in every cluster that holds
something worth protecting.

Namespaces are the other limit. A namespace annotated
`clustermesh.cilium.io/global=false` stays out of the mesh, and the chart's
comments say that cross-cluster policy does not work for the Pods of such a
namespace. The lab left both settings at their defaults, so it did not test
that case (see [Cited, not run](#cited-not-run)).

For the policy rules themselves, read
[02.06](../02-networking/06-network-policies.md). For the identity that a
service mesh adds on top, read [11.04](04-service-mesh.md); this section adds
no second explanation of either.

Scale `web-a` back and the traffic returns to A, because the affinity is
still `local` (step 7o):

```bash
kubectl --context $A -n $NS scale deployment web-a --replicas=1 && kubectl --context $A -n $NS rollout status deployment/web-a --timeout=120s
sleep 5
echo "20 requests from the client in A:"; hits $A 20
```

<!-- gate: output -->
```text
deployment.apps/web-a scaled
Waiting for deployment "web-a" rollout to finish: 0 of 1 updated replicas are available...
deployment "web-a" successfully rolled out
20 requests from the client in A:
     20 web-a
```

Now delete the two clusters and check the host. The check is the one from
[02.07](../02-networking/07-service-data-path.md): Cilium attaches socket
programs to the node's cgroup, and a `kind delete` should leave none behind.
With both clusters up, step 7p counted 22 Cilium socket programs on the host.
Step 7q deletes the clusters and counts again. `HAVE_BPF` is 1 when `sudo` and
`bpftool` work on the host, and `CIDA` and `CIDB` are the container ids of the
two nodes, taken before the delete:

```bash
kind delete cluster --name $CA 2>&1 | grep -E 'Deleted|Deleting'
kind delete cluster --name $CB 2>&1 | grep -E 'Deleted|Deleting'
echo "programs under the old nodes' cgroups:                $(if [ "$HAVE_BPF" = 1 ]; then sudo -n bpftool cgroup tree 2>/dev/null | grep -cE "docker-($CIDA|$CIDB)"; else echo 'not checked, no bpftool'; fi)"
echo "Cilium socket programs attached on the host:          $(if [ "$HAVE_BPF" = 1 ]; then sudo -n bpftool cgroup tree 2>/dev/null | grep -c 'cil_'; else echo 'not checked, no bpftool'; fi)"
echo "Cilium network devices on the host:                   $(ip -br link | grep -cE 'cilium|lxc')"
echo "node containers left:                                 $(docker ps -a --format '{{.Names}}' | grep -c '^p11-06-')"
echo "clusters of this lab left:                            $(kind get clusters 2>/dev/null | grep -c '^p11-06-')"
```

<!-- gate: output -->
```text
Deleting cluster "p11-06-a" ...
Deleted nodes: ["p11-06-a-control-plane"]
Deleting cluster "p11-06-b" ...
Deleted nodes: ["p11-06-b-control-plane"]
# ...
programs under the old nodes' cgroups:                0
Cilium socket programs attached on the host:          0
Cilium network devices on the host:                   0
node containers left:                                 0
clusters of this lab left:                            0
```

All five lines read zero. Without `bpftool` the first two checks print "not
checked, no bpftool", and the other three still run.

### 9. The Multi-Cluster Services API, as concepts

Nothing in this section was run. It says what the sources say, so that you can
read it against section 7.

The Multi-Cluster Services API (MCS API, KEP-1645) lets a Service in one
cluster be used by the others. It has two objects:

- `ServiceExport` marks a Service in its own cluster for export.
- `ServiceImport` appears in every cluster of the ClusterSet that has the
  same namespace. This rests on namespace sameness: the namespace has the same
  name everywhere.

A consumer reaches an imported Service at `<svc>.<ns>.svc.clusterset.local`.

The two sources do not agree on the API group and version. The KEP's README on
its main branch describes `multicluster.k8s.io/v1alpha1`. Cilium's 1.20 page
uses `multicluster.x-k8s.io/v1beta1`. This chapter does not decide which is
current and claims nothing about the API's maturity. Read the CRDs that your
implementation installs, and check them against the version you run.

Cilium implements the API on top of its global-service machinery. It is
switched on with `clustermesh.mcsapi.enabled`, and the chart installs its CRDs
by default (`installCRDs`). The optional `corednsAutoConfigure.enabled` needs
CoreDNS 1.12.2 or later, and the docs say CoreDNS at that version is installed
by default from Kubernetes 1.35. For a Service, Cilium's name has no
per-cluster part: there is no `<cluster>.<svc>.<ns>.svc.clusterset.local`.
A Pod with a hostname (a StatefulSet's) does carry the cluster name, as
`<hostname>.<clustername>.<svc>.<ns>.svc.clusterset.local`, which Cilium's
[MCS API page](https://docs.cilium.io/en/v1.20/network/clustermesh/mcsapi/)
describes.

| Option | How a Service is named across clusters | What decides trust and policy | In this chapter |
|--------|----------------------------------------|-------------------------------|-----------------|
| Global Service annotation | Same name and namespace in each cluster | The Cilium mesh and CiliumNetworkPolicy | Run, sections 6 to 8 |
| MCS API | `<svc>.<ns>.svc.clusterset.local` | The implementation that is installed | Concepts, this section |
| Mesh multi-cluster | The mesh's own identities and routing | The mesh's trust domain, with L7 as well | Named in section 5, not run; see [11.04](04-service-mesh.md) |

Submariner is the other option that section 5 names: an L3 tunnel with its
own DNS across clusters ([submariner.io](https://submariner.io/)). It is not
run here.

### 10. Cells: a router, a stopped cell and a moved tenant

Sections 6 to 8 put two clusters in one trust domain. A cell is the opposite:
it shares nothing with the other cell, and a router in front of the cells
sends each tenant to one of them. The terms come from the AWS guidance on
cell-based architecture ([AWS cell-based architecture][aws-cells]). It calls a
cell "a complete workload, with everything needed to operate independently".
The router is "the thinnest possible layer". The control plane provisions and
removes cells, and it handles "migrating cell customers". The partition key,
such as a customer ID, is what the router reads to pick a cell.
[14.17](../14-eks-in-production-a-to-z/17-cross-region-dr-account-baseline-90-day-runbook.md)
names cells too and points at the pattern without building it. This section
builds a small one.

The guidance's own example is 10 cells serving 100 requests, where one failed
cell leaves 90% of the requests unaffected. That is its example, and the lab
does not measure it.

**Run it with its script.** The blocks of section 10 show what
[labs/11-06-cells.sh](../examples/security-lab/labs/11-06-cells.sh) runs, so
do not paste them one by one. From the root of the repository:
`bash full-guide/examples/security-lab/labs/11-06-cells.sh`. It needs a Linux
host with a local Docker engine, and it makes and deletes its own clusters.

**What this lab uses for a cell.** Each cell is a single-node kind cluster
with the default CNI, so the two cells reuse the same Pod and Service ranges
and nothing links them. Each cell runs one small stack: a web tier (busybox
httpd, pinned by digest) over a PersistentVolume that holds the tenants'
files, behind a NodePort ([Service docs][k8s-nodeport]). That stack stands in
for a whole cell. The Bookstore is not run here. The manifests are in
[`labs/11-06-cells.sh`](../examples/security-lab/labs/11-06-cells.sh), not in
this chapter. The output below is from that run. The script sets `$A` and `$B`
to the two contexts (`kind-p11-06-cell-a` and `kind-p11-06-cell-b`), `$NS` to
the namespace `p11-06-cell`, `$CB` to the cluster name `p11-06-cell-b`,
`$ROUTER` to the container name `p11-06-router`, and `$work` to a temporary
directory. The commands are printed as the script ran them, so these names
appear unexpanded.

```bash
kind create cluster --config kind-p11-06-cell-a.yaml
kind create cluster --config kind-p11-06-cell-b.yaml
```

<!-- gate: output -->
```text
kind-p11-06-cell-a
kind-p11-06-cell-b
node/p11-06-cell-a-control-plane condition met
node/p11-06-cell-b-control-plane condition met
cell a: p11-06-cell-a-control-plane Ready v1.37.0
cell b: p11-06-cell-b-control-plane Ready v1.37.0
```

The stack goes into each cell, in a namespace labelled
`pod-security.kubernetes.io/enforce=restricted`. The Deployment and the
ServiceAccount of the store carry the baseline of
[Part 01 ch.01](../01-core-workloads/01-pods.md#baseline), which that chapter
teaches field by field, including `automountServiceAccountToken: false`. The
manifests are in the script.

The output shows the namespace enforcing `restricted`, a bound
PersistentVolumeClaim, a NodePort service and the two NetworkPolicies of cell b.

```bash
for c in $A $B; do
  kubectl --context $c apply -f cellstack.yaml 2>&1 | grep -E 'namespace|deployment|service/' | sed "s/^/$c: /"
done
```

<!-- gate: output -->
```text
cell a namespace p11-06-cell: enforce=restricted
cell b: persistentvolumeclaim/data Bound
cell b: service/store NodePort
cell b: networkpolicy.networking.k8s.io/allow-router app=store
cell b: networkpolicy.networking.k8s.io/default-deny <none>
```

Tenants t1 and t2 live in cell a, and t3 and t4 live in cell b. Neither cell
holds the other's tenants.

```bash
echo "cell a holds: $(kubectl --context $A -n $NS exec deploy/store -- ls /data | tr '\n' ' ')"
echo "cell b holds: $(kubectl --context $B -n $NS exec deploy/store -- ls /data | tr '\n' ' ')"
```

<!-- gate: output -->
```text
cell a holds: t1 t2 
cell b holds: t3 t4 
```

**The cell's NetworkPolicy, shown working.** Step 10g is deliberate. A Pod in
another namespace asks cell a for t1's balance, and the cell's policies refuse
it. The script then deletes both policies, and the same request is answered.
It applies them again, and the request is refused again. The run shows that
this CNI enforced the policy. It does not test the allow rule against other
sources. The rule admits the Docker network named `kind`, where the router and
both nodes sit, so on a cloud it would name the router's addresses instead. The
policy model is in [Part 02 ch.06](../02-networking/06-network-policies.md).

The first group creates the probe Pod and waits until it is Ready. The probe
asks for t1's balance, and the policies refuse it: the request times out and
`exit code` is 1.

```bash
kubectl --context $A apply -f probe.yaml | grep pod/
kubectl --context $A -n p11-06-probe wait --for=condition=Ready pod/probe --timeout=180s
kubectl --context $A -n p11-06-probe exec probe -- wget -q -T 5 -O- http://store.$NS.svc.cluster.local:8080/t1/balance; echo "exit code: $?"
```

<!-- gate: output -->
```text
pod/probe created
pod/probe condition met
wget: download timed out
command terminated with exit code 1
exit code: 1
```

The second group runs in this order. It deletes the two policies, and the probe
asks again (the request is answered). It applies the policies again, and the
probe asks a third time (the request is refused again).

```bash
kubectl --context $A -n $NS delete networkpolicy default-deny allow-router
kubectl --context $A -n p11-06-probe exec probe -- wget -q -T 5 -O- http://store.$NS.svc.cluster.local:8080/t1/balance; echo "exit code: $?"
kubectl --context $A apply -f cellstack.yaml | grep networkpolicy
kubectl --context $A -n p11-06-probe exec probe -- wget -q -T 5 -O- http://store.$NS.svc.cluster.local:8080/t1/balance; echo "exit code: $?"
```

<!-- gate: output -->
```text
networkpolicy.networking.k8s.io "default-deny" deleted from p11-06-cell namespace
networkpolicy.networking.k8s.io "allow-router" deleted from p11-06-cell namespace
t1 balance 100
exit code: 0
networkpolicy.networking.k8s.io/default-deny created
networkpolicy.networking.k8s.io/allow-router created
wget: download timed out
command terminated with exit code 1
exit code: 1
```

**The router.** The router is an Envoy 1.40.2 container on the kind network.
It runs the distroless image that
[Part 02 ch.08](../02-networking/08-grpc-streaming-and-gateway-resilience.md)
pins. Its bootstrap sets a `path_config_source` on the route file with
`poll_interval: 1s`. Envoy rereads the file once a second and applies it when
the parsed contents change. Envoy's docs say that only a move replaces the file
atomically, so the lab moves a new file into place
([PathConfigSource][envoy-cs]).

The commands in this section call small shell functions that the script
defines. They are not tools to install. In the transcript they appear as
written, unexpanded.

- `req TENANT [PATH]` sends one request through the router on the loopback
  address, with the header `x-tenant: TENANT`, and prints one line:
  `tenant path -> status cell=<x-cell> | body`. The cell is the value of the
  `x-cell` response header, empty when the response has none. The body is cut
  to 60 characters.
- `newlog` prints the router's access-log lines written since its last call.
- `mkroutes "t1=a t2=a ..."` writes the route table to a new file and moves it
  into place, and keeps its argument in `$MAP`. `route_of TENANT` prints that
  tenant's entry from the file.
- `tree_sha CONTEXT` prints the first 16 hex digits of a SHA-256 over the
  SHA-256 sums of tenant t2's files, in sorted order, in one cell.
- `code_is TENANT STATUS` succeeds when a request answers that status.
  `until_ok` polls such a check silently, once a second, and stops the script
  if it never succeeds. Those polls are the waits that the commands below show
  as comments.

Each tenant is a route with a match on the `x-tenant` header. Step 10m shows the
entry for t2 once cell b serves it. The entry carries a cluster, a prefix
rewrite and a response header that names the cell.

```bash
mkroutes "t1=a t2=b t3=b t4=b"
route_of t2
```

<!-- gate: output -->
```text
- match: {prefix: "/", headers: [{name: x-tenant, string_match: {exact: t2}}]}
route: {cluster: cell_b, prefix_rewrite: "/t2/"}
response_headers_to_add: [{header: {key: x-cell, value: "b"}}]
```

Step 10l shows the entry for a tenant that is being moved. The router answers
it with a 503 of its own, and the request never reaches a cell. The lab's 503
has a body and no `Retry-After` header, so a client has no machine-readable
hint. A real drain would add one, for example with `response_headers_to_add` on
the drain route.

```bash
mkroutes "t1=a t2=drain t3=b t4=b"
route_of t2
```

<!-- gate: output -->
```text
- match: {prefix: "/", headers: [{name: x-tenant, string_match: {exact: t2}}]}
direct_response: {status: 503, body: {inline_string: "tenant t2 is being moved, retry shortly\n"}}
```

Step 10e checks the router's configuration with `--mode validate` first, then
starts the router with hardening flags.

```bash
docker run --rm --user "$(id -u):$(id -g)" -v "$work/envoy:/etc/envoy:ro" "$ENVOY" --mode validate -c /etc/envoy/envoy.yaml --log-level error
docker run -d --name $ROUTER --network kind --user "$(id -u):$(id -g)" --read-only --tmpfs /tmp --cap-drop ALL --security-opt no-new-privileges --memory 256m --pids-limit 256 -p "$LOOP:$PORT:8080" -v "$work/envoy:/etc/envoy:ro" "$ENVOY" -c /etc/envoy/envoy.yaml --log-level warning --disable-hot-restart --file-flush-interval-msec 100 >/dev/null
docker inspect $ROUTER --format 'router: user={{.Config.User}} readonly-rootfs={{.HostConfig.ReadonlyRootfs}} cap-drop={{.HostConfig.CapDrop}} memory={{.HostConfig.Memory}} network={{range $k, $v := .NetworkSettings.Networks}}{{$k}}{{end}}'
echo "routes: $MAP"
```

<!-- gate: output -->
```text
configuration '/etc/envoy/envoy.yaml' OK
router: user=1001:1001 readonly-rootfs=true cap-drop=[ALL] memory=268435456 network=kind
routes: t1=a t2=a t3=b t4=b
```

The flags apply the baseline of [Part 01
ch.01](../01-core-workloads/01-pods.md#baseline) to a plain container: a
non-root user (UID 1001 on the runner), a read-only root filesystem, no
capabilities and `no-new-privileges`. The router runs as the caller's own user,
so the script refuses to start as root, which would give a root router. Three things are specific to the router.
The port is published on the loopback address (`$LOOP`) only. Memory is capped
at 256 MiB with `--memory`, and processes at 256 with `--pids-limit`. The
`docker inspect` line reads the settings back from the running container.

Step 10f sends each tenant through the one endpoint, then asks for t2's
orders. Each request lands in its own cell, and the access log names the
upstream.

```bash
for t in t1 t2 t3 t4; do req $t; done
req t2 /orders
newlog
```

<!-- gate: output -->
```text
t1 /balance -> 200 cell=a | t1 balance 100 
t2 /balance -> 200 cell=a | t2 balance 200 
t3 /balance -> 200 cell=b | t3 balance 300 
t4 /balance -> 200 cell=b | t4 balance 400 
t2 /orders -> 200 cell=a | t2 order 1001 
tenant=t1 upstream=cell_a code=200 flags=- detail=via_upstream
tenant=t2 upstream=cell_a code=200 flags=- detail=via_upstream
tenant=t3 upstream=cell_b code=200 flags=- detail=via_upstream
tenant=t4 upstream=cell_b code=200 flags=- detail=via_upstream
tenant=t2 upstream=cell_a code=200 flags=- detail=via_upstream
```

**The threat is the header.** The router picks the cell from `x-tenant`, and
the lab trusts that header as sent. A caller who sends another tenant's name
reaches that tenant's cell. A real router must take the key from something it
verifies, such as a token it checks or a host name it has issued. The lab has
no TLS, so nothing here stops a forged header or a read of it on the wire.

The prefix rewrite is not a boundary between tenants either. It sends a
tenant's requests to that tenant's directory, and the router does not reject
`..` segments or encoded dots, so a caller can ask for a path that leaves its
tenant's directory. Inside one cell, keeping tenants apart is the application's
job. The cell is the isolation boundary this lab demonstrates. The lab did not
run a request with a dot segment, so no recording here shows what the router or
the web tier does with one.

Step 10h, deliberate, shows the default the lab does refuse. A tenant the
router does not know, and a request with no tenant, both get no cell. There is
no default cell to fall back to.

```bash
req t9
curl -4 -s -m 5 -o /dev/null -w 'no x-tenant header -> %{http_code}\n' "http://localhost:$PORT/balance"
newlog
```

<!-- gate: output -->
```text
t9 /balance -> 404 cell= | no cell for this tenant 
no x-tenant header -> 404
tenant=t9 upstream=- code=404 flags=- detail=direct_response
tenant=- upstream=- code=404 flags=- detail=direct_response
```

**One cell stops.** Step 10i is deliberate. The script stops the node container
of cell b. Tenants t1 and t2, in cell a, still get 200. Tenants t3 and t4 get
503 with "no healthy upstream". Envoy's access log flags those requests UH,
which means no healthy upstream hosts in the cluster ([substitution
formatter][envoy-fmt]). Two of four tenants are answered. After step 10j, t3
reads its balance from the same volume, so the data survived.

```bash
docker stop $CB-control-plane
# until_ok: poll until t3 answers "no healthy upstream" (at most 60 s)
for t in t1 t2 t3 t4; do req $t; done
newlog
echo "tenants answered: $(for t in t1 t2 t3 t4; do code_is $t 200 && echo $t; done | grep -c .) of 4"
```

<!-- gate: output -->
```text
t1 /balance -> 200 cell=a | t1 balance 100 
t2 /balance -> 200 cell=a | t2 balance 200 
t3 /balance -> 503 cell=b | no healthy upstream
t4 /balance -> 503 cell=b | no healthy upstream
tenant=t1 upstream=cell_a code=200 flags=- detail=via_upstream
tenant=t2 upstream=cell_a code=200 flags=- detail=via_upstream
tenant=t3 upstream=cell_b code=503 flags=UH detail=no_healthy_upstream
tenant=t4 upstream=cell_b code=503 flags=UH detail=no_healthy_upstream
tenants answered: 2 of 4
```

Step 10j starts the node again and waits until the router answers t3 and the
API server of cell b answers.

```bash
docker start $CB-control-plane
# until_ok: poll until t3 answers 200 (at most 240 s), then until kubectl get nodes works (at most 120 s)
kubectl --context $B wait --for=condition=Ready node --all --timeout=120s
for t in t1 t2 t3 t4; do req $t; done
```

<!-- gate: output -->
```text
node/p11-06-cell-b-control-plane condition met
t1 /balance -> 200 cell=a | t1 balance 100 
t2 /balance -> 200 cell=a | t2 balance 200 
t3 /balance -> 200 cell=b | t3 balance 300 
t4 /balance -> 200 cell=b | t4 balance 400 
```

This is an orderly stop of one node container. It is not a regional outage, a
lost disk or a network partition. One run gives no recovery time, and four
tenants give a count, not a rate. The same stop with all four tenants in one
cluster would fail all four, because that cluster's only node is the one
stopped. Cells exist to avoid that case.

The lab does not show how a router finds out that a cell is dead. The router
has no active health check and no outlier detection. UH appears here because
the cluster is `STRICT_DNS` on the node's container name, and Docker's DNS
stops answering for a stopped container, which leaves Envoy no hosts. That is
the likely cause, and the lab did not read Envoy's DNS state to confirm it. The
script also waits for the "no healthy upstream" answer, so the time between the
stop and that state is not shown. In that window requests could fail slowly,
with a connect timeout (1 s here), and not with UH. On a cloud load balancer or
a fixed address the cell would not read as UH by itself. A real router needs
active health checks or outlier detection, and a decision on what it returns
for a dead cell.

**Shuffle sharding as arithmetic.** Step 10k is an enumeration. It is not a
test on the cluster, and it runs with `python3 -I`. With eight workers and
shards of two, there are 28 possible shuffle shards, and each tenant gets one.
One bad tenant takes down the two workers of its shard. Of the 28 shards, 1
shares both workers with it, 12 share one and 15 share none. Two tenants given
shards at random hold the same one in 28 of 784 pairs, which is 1 in 28. The AWS
article uses the same eight-worker example and the same 28 and "1/28th" figures
([shuffle sharding article][aws-shuffle]). The API server uses the same idea
for its request queues: a flow hashes onto `handSize` of the queues
([11.03](03-api-priority-and-fairness.md)). The arithmetic here is the counting
behind it.

Plain sharding puts the eight workers in four shards of two. One bad tenant
takes down one shard, which is 25.0% of tenants. With shuffle sharding, 3.6%
of tenants lose both workers. Tenants whose shard shares no worker (15 of 28)
are untouched. Tenants whose shard shares one (12 of 28) keep a worker only if
their clients retry against it, which is the article's caveat. The 100-worker
figure below is the script's own, computed with `math.comb`. The article gives
no figure for it.

<!-- gate: output -->
```text
8 workers, shards of 2: 28 shuffle shards, C(8,2)
one shard per tenant; a bad tenant takes down its two workers; every other shard shares:
  2 of its workers with the bad tenant's shard: 1 of 28 shards
  1 of its workers with the bad tenant's shard: 12 of 28 shards
  0 of its workers with the bad tenant's shard: 15 of 28 shards
two tenants given a shard at random hold the same one: 28 of 784 pairs, 1 in 28
plain sharding, 4 shards of 2 workers: the bad tenant takes down 1 of 4 shards, 25.0% of tenants
shuffle sharding: 3.6% of tenants lose both workers; the rest keep at least one
100 workers, shards of 5: 75,287,520 shuffle shards
```

Cells and shuffle sharding do different jobs. A cell isolates state: a tenant's
data lives in one cell. Shuffle sharding spreads the stateless capacity inside
a cell. A real system needs a stable hash from tenant to shard, and clients that
retry another worker. Neither number here comes from load on a live system.

**Moving one tenant between cells.** Steps 10l to 10o move t2 from cell a to
cell b. The order matters, so the lab also shows a wrong order. The steps are
drain, copy, check, flip and remove.

Step 10l writes an order to cell a, then drains t2. Only t2's requests are
refused, and the other three tenants still get 200.

```bash
kubectl --context $A -n $NS exec deploy/store -- sh -c "echo 't2 order 1002' >> /data/t2/orders"
req t2 /orders
mkroutes "t1=a t2=drain t3=b t4=b"
route_of t2
```

<!-- gate: output -->
```text
t2 /orders -> 200 cell=a | t2 order 1001 t2 order 1002 
- match: {prefix: "/", headers: [{name: x-tenant, string_match: {exact: t2}}]}
direct_response: {status: 503, body: {inline_string: "tenant t2 is being moved, retry shortly\n"}}
```

The script then polls until t2 answers 503 (at most 30 s) and sends one request
per tenant.

```bash
for t in t1 t2 t3 t4; do req $t; done
newlog
```

<!-- gate: output -->
```text
t1 /balance -> 200 cell=a | t1 balance 100 
t2 /balance -> 503 cell= | tenant t2 is being moved, retry shortly 
t3 /balance -> 200 cell=b | t3 balance 300 
t4 /balance -> 200 cell=b | t4 balance 400 
tenant=t1 upstream=cell_a code=200 flags=- detail=via_upstream
tenant=t2 upstream=- code=503 flags=- detail=direct_response
tenant=t3 upstream=cell_b code=200 flags=- detail=via_upstream
tenant=t4 upstream=cell_b code=200 flags=- detail=via_upstream
```

Step 10m is deliberate. It flips the route to cell b before the copy. Cell b has
no data for t2, so cell b answers 404. The script then drains t2 again.

```bash
mkroutes "t1=a t2=b t3=b t4=b"
route_of t2
```

<!-- gate: output -->
```text
- match: {prefix: "/", headers: [{name: x-tenant, string_match: {exact: t2}}]}
route: {cluster: cell_b, prefix_rewrite: "/t2/"}
response_headers_to_add: [{header: {key: x-cell, value: "b"}}]
```

The script polls until t2 answers 404 (at most 30 s), then asks for t2's orders
and drains t2 again.

```bash
req t2 /orders
mkroutes "t1=a t2=drain t3=b t4=b"
route_of t2
```

<!-- gate: output -->
```text
t2 /orders -> 404 cell=b | <HTML><HEAD><TITLE>404 Not Found</TITLE></HEAD> <BODY><H1>40
- match: {prefix: "/", headers: [{name: x-tenant, string_match: {exact: t2}}]}
direct_response: {status: 503, body: {inline_string: "tenant t2 is being moved, retry shortly\n"}}
```

Step 10n copies the tenant's files through two `kubectl exec` sessions, then
prints a checksum of the tree on each side. The two sums must match before the
route flips.

```bash
kubectl --context $A -n $NS exec deploy/store -- tar -C /data -cf - t2 | kubectl --context $B -n $NS exec -i deploy/store -- tar -C /data -xf -
echo "tree of t2 in cell a: $(tree_sha $A)"
echo "tree of t2 in cell b: $(tree_sha $B)"
```

<!-- gate: output -->
```text
tree of t2 in cell a: 851b9b4f5810be2d
tree of t2 in cell b: 851b9b4f5810be2d
```

Step 10o flips the route to cell b, then removes the old copy. The route entry
is the one from step 10m, now live. The removal is the last step, and it runs
only after the flip answers.

```bash
mkroutes "t1=a t2=b t3=b t4=b"
route_of t2
# until_ok: poll until t2 answers with x-cell: b (at most 30 s)
for t in t1 t2 t3 t4; do req $t; done
req t2 /orders
kubectl --context $A -n $NS exec deploy/store -- rm -r /data/t2
echo "cell a holds: $(kubectl --context $A -n $NS exec deploy/store -- ls /data | tr '\n' ' ')"
echo "cell b holds: $(kubectl --context $B -n $NS exec deploy/store -- ls /data | tr '\n' ' ')"
newlog
```

<!-- gate: output -->
```text
- match: {prefix: "/", headers: [{name: x-tenant, string_match: {exact: t2}}]}
route: {cluster: cell_b, prefix_rewrite: "/t2/"}
response_headers_to_add: [{header: {key: x-cell, value: "b"}}]
# ...
t1 /balance -> 200 cell=a | t1 balance 100 
t2 /balance -> 200 cell=b | t2 balance 200 
t3 /balance -> 200 cell=b | t3 balance 300 
t4 /balance -> 200 cell=b | t4 balance 400 
t2 /orders -> 200 cell=b | t2 order 1001 t2 order 1002 
cell a holds: t1 
cell b holds: t2 t3 t4 
tenant=t1 upstream=cell_a code=200 flags=- detail=via_upstream
tenant=t2 upstream=cell_b code=200 flags=- detail=via_upstream
tenant=t3 upstream=cell_b code=200 flags=- detail=via_upstream
tenant=t4 upstream=cell_b code=200 flags=- detail=via_upstream
tenant=t2 upstream=cell_b code=200 flags=- detail=via_upstream
```

The drain is the router refusing t2. It does not fence cell a. A writer that
goes around the router can still write to cell a, and the lab does not stop
one. Fencing ([11.16](16-partitions-pauses-and-fencing.md)) is the step that does that. The copy
is a tar of files, not a replicated database. The script has no handling for a
failure halfway, so a copy that stops in the middle, or a write that lands
during the copy, is not recovered by these steps. The lab has one router, so
it does not show convergence: it waits for that one router to answer 503
before the copy. With several routers, a replica that has not yet seen the
drain would still send writes to cell a. The last step removes the old copy
straight after the flip, so the flip cannot be undone. In the AWS design, the
control plane owns this procedure.

**Footprint and cleanup.** Step 10p measures the two nodes and the router. The
router used 15.88 MiB. The nodes used 488.6 MiB and 568.5 MiB, about 1.0 GiB
together. The runner recorded these figures. No laptop run was made, so a small
machine is not measured here. Step 10q deletes the router and both clusters,
then checks the host for what they left behind.

```bash
docker stats --no-stream --format 'table {{.Name}}\t{{.MemUsage}}' $(docker ps --format '{{.Names}}' | grep -E '^p11-06-(cell-|router$)')
cat /proc/pressure/memory
```

<!-- gate: output -->
```text
NAME                          MEM USAGE / LIMIT
p11-06-router                 15.88MiB / 256MiB
p11-06-cell-b-control-plane   488.6MiB / 15.61GiB
p11-06-cell-a-control-plane   568.5MiB / 15.61GiB
```

The second block is the runner's memory pressure (PSI), read from
`/proc/pressure/memory`. It belongs to the host, not to a cell. `avg10`,
`avg60` and `avg300` are the share of time tasks stalled on memory over the last
10, 60 and 300 seconds, and `total` is the stall time in microseconds since the
runner booted. The averages are zero, and the totals are about 2 ms in all, so
memory was not a constraint on this runner.

<!-- gate: output -->
```text
some avg10=0.00 avg60=0.00 avg300=0.00 total=2049
full avg10=0.00 avg60=0.00 avg300=0.00 total=1861
```

Step 10q deletes the router and both clusters, then counts what is left. Its
`grep` matches the lab's own names (`p11-06-cell-` and `p11-06-router`), so
that the ClusterMesh lab's `p11-06-a` and `p11-06-b` are not counted if both
labs are present.

```bash
docker rm -f $ROUTER
kind delete cluster --name $CA 2>&1 | grep -E 'Deleted|Deleting'
kind delete cluster --name $CB 2>&1 | grep -E 'Deleted|Deleting'
echo "containers left: $(docker ps -a --format '{{.Names}}' | grep -cE '^p11-06-(cell-|router$)')"
echo "clusters of this lab left: $(kind get clusters 2>/dev/null | grep -c '^p11-06-cell-')"
```

<!-- gate: output -->
```text
p11-06-router
Deleting cluster "p11-06-cell-a" ...
Deleted nodes: ["p11-06-cell-a-control-plane"]
Deleting cluster "p11-06-cell-b" ...
Deleted nodes: ["p11-06-cell-b-control-plane"]
containers left: 0
clusters of this lab left: 0
```

## How it works under the hood

- **ApplicationSet is a controller that generates Applications.** It watches
  `ApplicationSet` objects; for each it runs the **generators** to produce a
  list of parameter sets, renders the **template** once per set, and
  creates/updates the resulting `Application`s (Argo CD then reconciles each
  exactly as in [Part 07 ch.04](../07-delivery/04-gitops-argocd.md): nothing
  about the per-Application sync changes). It is purely *additive* over Part 07
  ch.04: same `Application`, a fleet `AppProject` guardrail, same Kustomize
  overlays with the cluster-scoped objects dropped; what changes is *machine-generated*
  instead of hand-written, which is the only thing that scales to a fleet.
- **The generators.** **clusters**: one params set per cluster `Secret`
  Argo CD stores, selectable by the Secret's labels, exposing `{{.name}}`,
  `{{.server}}`, and the Secret's labels (the Bookstore uses an `env` label
  to pick the overlay). **git**: one params set per directory or file matched
  in the repo (so adding `fleet-overlays/<X>/` adds Applications with no
  edit). **list**: a static inline list. **matrix**: the Cartesian product
  of two child generators (clusters × git = "every env on every cluster"). The
  generator is *data*; the template is *one* Application shape. That
  separation is why a fleet change is a one-line generator/label edit, not N
  file edits.
- **Cluster registration and the hub model.** Each member is a Secret in the
  hub's `argocd` namespace, labelled `argocd.argoproj.io/secret-type=cluster`,
  holding the member's API address, its CA and a bearer token. The application
  controller uses that token to reconcile into the member. The hub runs the
  control plane and the members run workloads only. That concentration of
  credentials is the subject of the next section.
- **Argo CD ApplicationSet vs Karmada: the real difference.** ApplicationSet
  is **GitOps fan-out**: the same Git, reconciled independently into each
  member; each member has its own copy; per-cluster differences are *overlays*
  or generator params. Karmada is a **fleet scheduler**: you submit a workload
  + `PropagationPolicy`/`OverridePolicy` to the Karmada apiserver and it
  *places and spreads* it (replica division, cluster affinity, weighting,
  failover) across members: the cluster set is a scheduling domain. Cluster
  API/clusterctl is **orthogonal**: it provisions/upgrades the *clusters
  themselves* (the lifecycle), then ApplicationSet/Karmada run workloads on
  them. Don't conflate lifecycle, fleet-scheduling, and GitOps-delivery:
  they're three layers.
- **Cross-cluster service discovery is a separate, non-trivial layer.** A
  Kubernetes `Service` is cluster-scoped; nothing makes `catalog` in cluster A
  resolvable/reachable from B by default. The options: a **multi-cluster
  mesh** ([ch.04](04-service-mesh.md)) with a *shared trust domain* (SPIFFE
  identities valid across clusters, east-west gateways bridging them),
  **Submariner** (an L3 tunnel + Lighthouse DNS across clusters), or the
  **Multi-Cluster Services (MCS) API** (`ServiceExport`/`ServiceImport`,
  `clusterset.local`). All require **non-overlapping pod/Service CIDRs** and a
  network path between clusters, which is why the Cilium path needs the
  two-cluster setup of
  [section 6](#6-two-clusters-one-mesh-cilium-clustermesh-on-kind) and why the
  MCS API is covered as concepts in
  [section 9](#9-the-multi-cluster-services-api-as-concepts). The mesh's mTLS
  identity from [ch.04](04-service-mesh.md) is what makes cross-cluster calls
  *trustable*, not just *reachable*. Plan the CIDRs before the second
  cluster, since retrofitting them is painful
  ([02.02 step 6c](../02-networking/02-services.md#step-6c-the-address-plan)
  checks two plans for overlap). Treat the link between
  clusters as a security boundary: encrypt it and police it with policy
  ([Part 02 ch.06](../02-networking/06-network-policies.md)).
- **Data gravity is the hard limit.** Stateless tiers (catalog/orders/
  storefront) are *portable*; Argo rebuilds them on any cluster from the
  same overlay. The Bookstore's **Postgres is not**: you cannot transparently
  span one Postgres StatefulSet across clusters (latency, consensus, the PVC
  is cluster-local: [Part 03 ch.05](../03-config-and-storage/05-stateful-data-patterns.md)/[Part
  08 ch.02](../08-day-2-operations/02-backup-and-dr.md)). Real multi-cluster
  designs make the data tier an explicit decision: a primary cluster + async
  replicas, a cloud regional/global database, or per-cluster independent data
  with app-level reconciliation, and a **tested failover/DR runbook** ([Part
  08 ch.02](../08-day-2-operations/02-backup-and-dr.md)). The control plane
  recovers the *declarative* state; nothing but your replication strategy
  recovers the *data*.
- **Fleet observability & policy.** N clusters need *aggregated* signals
  (federated Prometheus / Thanos / a managed metrics backend: [Part 06
  ch.01](../06-production-readiness/01-observability-metrics.md)) and
  *consistent* policy (the [ch.01](01-admission-webhooks.md) admission/Kyverno
  layer, the [ch.04](04-service-mesh.md) mTLS posture, the [Part 05](../05-security/01-authn-authz-rbac.md)
  RBAC) applied to *every* member; itself GitOps-delivered by the same
  ApplicationSet. A fleet you can't observe or police uniformly is N
  inconsistent clusters, not one fleet.

### Fleet credentials: the hub is the target

A hub that holds a token for every member is the most valuable target in the
fleet. Anyone who reads the cluster Secrets in the hub's `argocd` namespace
holds every member's token, and the Argo CD controllers read those Secrets
constantly. Four rules keep one leak from becoming a fleet-wide compromise.

- **Scope each member's token.** The member identity from step 2 acts in one
  namespace and holds nothing cluster-scoped. A stolen token gives one
  namespace on one member. It cannot list other namespaces, read another
  namespace's Secrets, or create PriorityClasses. The lab checked each of
  these with `kubectl auth can-i` and with the token itself. The identity can
  still read every Secret in `bookstore`, because a Deployment needs them. A
  credential that the namespace holds is therefore readable by the fleet
  identity. The fleet overlays also render the lab's demo
  `16-db-credentials.yaml` from Git into every member, so the demo password
  sits in Git. Before a member holds a real credential, replace that file with
  an ExternalSecret, as [Secrets at scale](05-secrets-at-scale.md) shows.
- **Limit the lifetime, and revoke by ServiceAccount.** A TokenRequest token
  expires. Ask for a duration every time (`--duration=24h` here), because the
  default is one hour and a long request is honoured. Never create a long-lived
  token Secret for a member. The Kubernetes documentation calls that a risk and
  reserves it for cases where the TokenRequest API will not do. Revoking a
  member means deleting its `fleet-argocd` ServiceAccount, because a
  TokenRequest token is bound to that ServiceAccount. Deleting the RoleBinding
  is not enough. The Role lets the token create RoleBindings and Secrets, so a
  thief could bind another subject to `fleet-deployer`, or create a token
  Secret for another ServiceAccount in `bookstore`. After you delete the
  ServiceAccount, list the RoleBindings and Secrets in `bookstore` and remove
  any the fleet did not create.
- **Prefer pull.** In the model above the hub reaches out to each member, so
  the hub holds a credential for each one. In a pull model each member runs its
  own reconciler that reads from Git, and the member needs read access to Git
  only. A compromised hub then cannot push changes into members, and a
  compromised member holds nothing that reaches the hub. This chapter teaches
  the hub model because the ApplicationSet is Argo CD's fleet generator. Where
  the members can reconcile themselves, prefer pull.
- **Lock down the hub's own Secrets.** Restrict `get`, `list` and `watch` on
  Secrets in the `argocd` namespace to the Argo CD service accounts and the
  platform team. Every member token sits in those Secrets.

## Production notes

> **In production: stay single-cluster until a forcing function demands
> otherwise, then design the data tier and the network *first*.**
> Multi-cluster multiplies operational cost (N control planes, fleet
> observability, cross-cluster networking, data gravity). One cluster with
> rigorous multi-tenancy ([Part 08 ch.04](../08-day-2-operations/04-multi-tenancy-and-namespaces.md))
> is the right default. When blast radius / region / hard tenancy / regulatory
> forces the split, decide the **stateful** strategy (primary+replicas /
> regional managed DB / per-cluster data + DR runbook: [Part 08 ch.02](../08-day-2-operations/02-backup-and-dr.md))
> and the **cross-cluster network** before the first extra cluster.

> **In production: deliver the fleet with one ApplicationSet, gated and
> progressive.** A cluster generator + the per-cluster overlay (this chapter)
> means a new cluster is one labelled registration, not N files. Use an
> ApplicationSet **progressive sync strategy** (canary clusters first, then
> waves) so a bad change rolls cluster-by-cluster, not fleet-wide at once:
> the infrastructure analog of [Part 07 ch.05](../07-delivery/05-progressive-delivery.md)'s
> per-Pod canary; gate promotion on each cluster's app SLOs ([Part 06 ch.05](../06-production-readiness/05-reliability-and-disruptions.md)).
> Keep the fleet AppProject tight on every generated Application.

> **In production: pick ONE fleet model per workload, and keep lifecycle
> separate.** ApplicationSet (GitOps fan-out) *or* Karmada (fleet scheduler):
> running both for the same workloads fights for ownership. Provision/upgrade
> the clusters with **Cluster API / a managed provisioner** ([Part 10 ch.02](../10-cloud-and-managed-kubernetes/02-provisioning-and-iac.md)):
> that lifecycle layer is orthogonal to whichever delivery model you choose
> and must not be conflated with it.

> **In production (managed Kubernetes):** each provider has its own fleet
> membership, multi-cluster service and managed database tier. Use the
> provider's fleet identity and observability rather than rebuilding them. The
> Bookstore's overlays are portable across providers. The provisioning, the
> membership and the managed data tier are provider-specific.

> **In production: a mesh joins trust domains, so design it before you connect
> it.** Every cluster in a ClusterMesh needs a unique name and a numeric id
> (1 to 255 by default), Pod CIDRs that do not overlap, and the same datapath
> mode, and the Cilium versions may differ by at most one minor release. The
> limit of 255 connected clusters can be raised to 511 with
> `clustermesh.maxConnectedClusters`, which lowers the cluster-local identities
> from 65535 to 32767; it must match across the mesh and is set at install
> time. Give the `clustermesh-apiserver` an internal load balancer, not a node
> port, and apply the policy that names the cluster in every cluster
> ([section 8](#8-policy-across-the-mesh)). Write the firewall rules between
> the clusters' nodes for the datapath you chose. For tunnel mode, which is
> the chart default, that is UDP 8472 (VXLAN) or UDP 6081 (Geneve), TCP 4240
> or ICMP for health checks, and UDP 51871 with WireGuard. Add the port of the
> `clustermesh-apiserver` the other cluster reaches: 2379 behind the load
> balancer, 32379 for a NodePort. With native routing, allow Pod-to-Pod
> traffic on any port the Pods use and give every cluster's Pod CIDRs a
> route. Certificates that Helm generates are not renewed
> automatically, so give them a renewal owner and a date before they expire.
> These limits and duties are from Cilium's setup page, and the lab ran none of
> them.

> **In production: make the cell the unit of failure, and decide its key before
> the second cell.** Keep the router the thinnest layer. It routes on the
> partition key, holds no tenant data, and takes that key from something it
> verifies. Make the cell the unit of deployment and of capacity, so that a bad
> release or a poison request stops in one cell ([AWS guidance][aws-cells]).
> Decide the partition key and the control plane that provisions and moves
> cells before the second cell exists. Move a tenant in order: drain, copy,
> verify, flip, fence ([11.16](16-partitions-pauses-and-fencing.md)), remove. Provider-level
> routers and regional cells were not run here.
>
> The router also holds the tenant-to-cell map, and the router and the map
> are the one thing every cell shares. That makes them the shared blast
> radius. Run the router in several replicas, keep it small, and give it and
> the map the strictest change control in the system. Decide where the map
> lives, who writes it and how every replica converges on it. A drain is
> complete only when every replica is confirmed to serve the drain route, and
> only then does the copy start. Keep the old copy until the new cell has
> served the tenant for an agreed period, so the flip can be undone. The lab
> ran one router and removed the old copy at once.

## Cited, not run

The labs did not run the following. Each item names what is missing and where
the evidence is.

- **The Multi-Cluster Services API.** `ServiceExport`, `ServiceImport` and the
  `clusterset.local` name are concepts only, from the
  [Cilium MCS-API page][cilium-mcs] and [KEP-1645][kep-1645]. The two sources
  disagree on the API group and version (`multicluster.k8s.io` `v1alpha1` in
  the KEP README, `multicluster.x-k8s.io` `v1beta1` on Cilium's page), so
  section 9 states both and claims no maturity.
- **Submariner.** It is named as an alternative and not run
  ([submariner.io](https://submariner.io/)).
- **A provider-scale cell router and a regional cell.** Section 10 runs one
  router and two cells on one runner. Cross-region latency is not shown, and
  the only failure is an orderly `docker stop` of one node. A lost cluster, a
  lost disk and a network partition were not tried.
- **Detection time of a dead cell.** The router has no health check and no
  outlier detection, and the script waits for the "no healthy upstream" state.
  How long a router takes to notice a stopped cell was not measured.
- **Several router replicas and map propagation.** The lab runs one router and
  one route file. How several replicas converge on the map, and how a drain
  is confirmed on all of them, was not run.
- **Online migration under writes, and fencing.** The move stops no writer and
  fences nothing; the drain is the router's refusal. Fencing
  ([11.16](16-partitions-pauses-and-fencing.md)) and replication under live writes were not run.
  A failure halfway through the copy was not run either.
- **Shuffle sharding on a live system.** The 28 and 75,287,520 figures are
  computed in step 10k, and 1/28th is the article's figure. No traffic was
  spread across shuffle shards.
  The 10 workers and shards of 3 case in the questions is computed by hand,
  not enumerated.
- **The `poll_interval` reload.** The router's route file is read with
  `poll_interval: 1s`, not with `watched_directory`. In a local try on macOS
  under Colima, a move into a watched directory did not reload the
  configuration. That try is not recorded, and no step in this chapter shows
  it. Envoy's own docs describe `watched_directory` for moves
  ([PathConfigSource][envoy-cs]).
- **Cells next to ClusterMesh.** The two labs are each heavy, and the cells
  script says to run them apart. Running them together was not tried.
- **The loss of a whole cluster.** Section 7 scales a Deployment to zero, which
  removes the endpoints in an orderly way. A step that stopped B's
  `clustermesh-apiserver` to show that A keeps its cached remote endpoints was
  tried in a second run and dropped: Cilium's status still reported 1/1
  connected ten seconds after the stop, so it proved nothing. The documented
  behaviour is `clustermesh.cacheTTL`. At the default `0s` the cache of an
  unreachable cluster is never revoked, and above 0 it is revoked once the
  cluster stays unreachable past the TTL ([global services page][cilium-gs]).
  Neither case was timed.
- **EndpointSlice synchronisation and a namespace opt-out.** The annotation
  `service.cilium.io/global-sync-endpoint-slices` is Beta in the 1.20 docs
  ([global services page][cilium-gs]). The annotation
  `clustermesh.cilium.io/global=false` on a namespace, and the chart value
  `clustermesh.defaultGlobalNamespace`, are described in the chart values of
  cilium-1.20.5. The lab ran neither.
- **A laptop run.** The ClusterMesh recording is from a GitHub-hosted runner
  (4 vCPU, about 16 GiB). The 3 to 4 GiB figure for a laptop is an estimate.
  The cells recording is from a runner too. Its figures (about 1.0 GiB for the
  two nodes, 15.88 MiB for the router) are not measured on a laptop or on macOS.

[cilium-mcs]: https://docs.cilium.io/en/v1.20/network/clustermesh/mcsapi/
[kep-1645]: https://github.com/kubernetes/enhancements/blob/master/keps/sig-multicluster/1645-multi-cluster-services-api/README.md
[cilium-gs]: https://docs.cilium.io/en/v1.20/network/clustermesh/global-services/

## Quick Reference

```sh
# Argo CD on the HUB: pinned chart, restricted namespace
ARGOCD_CHART_VERSION=10.11.6
kubectl create namespace argocd
kubectl label namespace argocd pod-security.kubernetes.io/enforce=restricted pod-security.kubernetes.io/audit=restricted pod-security.kubernetes.io/warn=restricted
helm install argocd argo/argo-cd -n argocd --version "$ARGOCD_CHART_VERSION" --wait \
  --set global.image.tag="v3.5.6@sha256:8e5cc5bb008df8a09dba439462e58c94c55b7735888d3ebde0c25fc05e4e5335" \
  --set dex.image.tag="v2.46.1@sha256:65b72ca0f4b0bf6d4ada84ec21da8851782563404ac7b8f926923d27ceced9ab" \
  --set redis.image.tag="8.6.4-alpine@sha256:2cc044fc5a07c9b701f8f1255a309ae9ad7856e694ac03513bf3648c01e40763"

# Each member: a namespace for the identity, a scoped Role, no automatic token
kubectl apply -f fleet-identity.yaml
kubectl auth can-i --list --as=system:serviceaccount:fleet-system:fleet-argocd -n bookstore

# A token for the hub, with an explicit lifetime (never printed, never in Git)
kubectl create token fleet-argocd -n fleet-system --duration=24h

# Register a member on the hub (writes its cluster Secret; define register_member first)
register_member member-secret-east.yaml kind-bookstore-east bookstore-east

# One ApplicationSet -> N Applications
kubectl apply -n argocd -f examples/bookstore/multicluster/05-appproject-fleet.yaml
kubectl apply -n argocd -f examples/bookstore/multicluster/10-applicationset-cluster-generator.yaml
kubectl get applicationset,applications -n argocd
```

```sh
# ClusterMesh on two kind clusters (sections 6 to 8)
# kind: one pair of ranges per cluster, and a name and id for Cilium
#   kind-p11-06-a: podSubnet 10.10.0.0/16, serviceSubnet 10.11.0.0/16
#   kind-p11-06-b: podSubnet 10.20.0.0/16, serviceSubnet 10.21.0.0/16
#   helm install cilium ... --set cluster.name=p11-06-a --set cluster.id=1
cilium clustermesh enable --context $A --service-type NodePort
# --allow-mismatching-ca trusts the other cluster's CA: use it on purpose
cilium clustermesh connect --context $A --destination-context $B --allow-mismatching-ca
cilium clustermesh status --context $A --wait
# a global Service: annotate the Service of that name in each cluster
kubectl --context $A -n $NS annotate service web service.cilium.io/global=true
kubectl --context $A -n $NS annotate service web service.cilium.io/affinity=local
# policy in every cluster, naming the cluster of the allowed client
#   matchLabels: {app: client, io.cilium.k8s.policy.cluster: p11-06-a}
```

```sh
# Two cells and a router (section 10): the router, then the move of one tenant
docker run -d --name $ROUTER --network kind --user "$(id -u):$(id -g)" --read-only --tmpfs /tmp --cap-drop ALL --security-opt no-new-privileges --memory 256m --pids-limit 256 -p "$LOOP:$PORT:8080" -v "$work/envoy:/etc/envoy:ro" "$ENVOY" -c /etc/envoy/envoy.yaml --log-level warning --disable-hot-restart --file-flush-interval-msec 100 >/dev/null
# copy the tenant, then compare the two checksums before the flip
kubectl --context $A -n $NS exec deploy/store -- tar -C /data -cf - t2 | kubectl --context $B -n $NS exec -i deploy/store -- tar -C /data -xf -
echo "tree of t2 in cell a: $(tree_sha $A)"
echo "tree of t2 in cell b: $(tree_sha $B)"
```

Checklist:

- [ ] Multi-cluster adopted for a **forcing function** (blast radius / region
      / hard tenancy / regulatory), **not** by default ([Part 08 ch.04](../08-day-2-operations/04-multi-tenancy-and-namespaces.md)
      first)
- [ ] **Data tier + cross-cluster network designed before** the second
      cluster (data gravity; [Part 08 ch.02](../08-day-2-operations/02-backup-and-dr.md))
- [ ] Fleet delivered by **one ApplicationSet** (cluster/matrix generator),
      per-cluster overlay by label; **progressive** cluster rollout, SLO-gated
- [ ] **One fleet model** per workload (ApplicationSet *or* Karmada);
      lifecycle (Cluster API) kept **separate** ([Part 10 ch.02](../10-cloud-and-managed-kubernetes/02-provisioning-and-iac.md))
- [ ] Argo CD on a **hub** in a `restricted` namespace; the fleet AppProject
      guardrail on every generated Application
- [ ] Every member's identity: its own namespace, a Role in the workload
      namespace only, no cluster-scoped rights, `automountServiceAccountToken:
      false`, and a token lifetime set explicitly
- [ ] No `argocd cluster add` (it binds a cluster-admin-equivalent ClusterRole
      and stores a token that never expires)
- [ ] Hub Secrets readable only by Argo CD and the platform team; a rotation
      owner for every member token
- [ ] **Pull** where members can reconcile themselves; the hub holds no member
      credential it does not need
- [ ] Cross-cluster traffic = **mesh (shared trust domain) / MCS / Submariner**
      with non-overlapping CIDRs ([ch.04](04-service-mesh.md),
      [Part 02 ch.06](../02-networking/06-network-policies.md)).
      Sections 6 to 9 run the Cilium path on two kind clusters and cover the
      MCS API as concepts
- [ ] A mesh has **a policy in every cluster that names the client's
      cluster**, and a connect step that accepted another cluster's CA on
      purpose ([section 8](#8-policy-across-the-mesh))
- [ ] Fleet **observability + policy** aggregated/uniform across members;
      every CRD manifest carries the **CRD-intrinsic** dry-run note
- [ ] A **router** that takes the tenant key from something it verifies, with
      **no default cell**: a request it cannot place gets a 404, not a guess
- [ ] A **drain** before the copy and a **checksum match** before the flip;
      the old copy is removed only after the new cell has served the tenant
      for an agreed period (the lab removed it at once)
- [ ] A **cell stopped as a game day** before production, with the answered
      count and the time to detect written down (one node stopped is not a
      regional outage)

## Test your understanding

> Try each before opening the answer drawer. The act of trying is the exercise; the answer is the check.

1. **Name three failure modes that one-big-cluster cannot avoid no matter how you scale it.**
    <details><summary>Show answer</summary>

    (1) **Blast radius**: a control-plane outage (etcd corruption, bad CRD upgrade, a misconfigured webhook with `Fail`) takes every workload down at once. (2) **Region-pinned latency / regulatory**: serving EU customers from us-east-1 violates GDPR data residency and adds 100ms+ baseline latency. No scaling solves geography. (3) **Hard tenancy**: PSA + namespaces + NetworkPolicy isolate at the *soft* level, but a malicious tenant with a kernel exploit or a noisy neighbor saturating the kubelet can affect siblings; the only hard isolation is a separate cluster (or kernel: see [Part 05](../05-security/01-authn-authz-rbac.md)).

    </details>

2. **An `ApplicationSet` with a cluster generator is supposed to deploy to 5 clusters, but only 3 received the workload. What's the diagnostic order?**
    <details><summary>Show answer</summary>

    (1) `kubectl get applicationset -n argocd <name> -o yaml` and read `status.resources`: the generated Applications and their status. A member missing from the list means the generator did not see it. (2) `kubectl get secrets -n argocd -l argocd.argoproj.io/secret-type=cluster`. Is the missing member's Secret there, and labelled `bookstore.example.com/fleet=true`? (3) Check the Secret's `env` label against the overlay path it selects. (4) Check the member's token. A token issued for 24 hours and not re-minted leaves the member unreachable; read the Application's connection status. (5) If the Applications exist but do not sync, check the AppProject's `destinations` (the Argo CD cluster names) and the member identity's Role.

    </details>

3. **You have two clusters that both run a `catalog` Service in namespace `bookstore`. How do you make `storefront` in cluster A call `catalog` in cluster B?**
    <details><summary>Show answer</summary>

    Three layers: (a) **Reachability**: non-overlapping Pod/Service CIDRs and a cross-cluster L3 path (Submariner with IPsec/VXLAN, cloud-native VPC peering, or a mesh gateway). (b) **Identity**: the two clusters need a shared trust domain so mTLS works; either both mesh into the same Istio multi-cluster mesh (primary-remote or multi-primary), or you stitch via external CA. (c) **Discovery**: the Kubernetes MCS API gives you `ServiceImport`/`ServiceExport`, or the mesh provides remote-Service auto-discovery. Pick a stack: simple is "Istio multi-primary with shared root CA": Service `catalog.bookstore.svc.cluster.local` resolves transparently across clusters. Sections 6 to 8 of this chapter run the Cilium path on two kind clusters, and section 9 covers the MCS API as concepts.

    </details>

4. **You're failing over Postgres from cluster A to cluster B. The CloudNativePG `Cluster` had 3 replicas in cluster A; cluster B was empty. Why is data-gravity the gating constraint?**
    <details><summary>Show answer</summary>

    Postgres replicas don't span clusters trivially because the WAL stream needs a stable network identity and storage in the standby cluster. Options: (a) **WAL archiving to object storage**: A streams WAL to S3, B replicas restore-from-archive; adds RPO seconds to minutes. (b) **Synchronous cross-cluster replication**: high WAN latency hurts every write. (c) **Async streaming replication via a public service**: works but exposes Postgres or needs careful network policy. Active-active multi-master is harder still (conflict resolution). The bookstore answer is usually "active-passive with WAL archiving + a tested failover runbook". See [Part 13 ch.03](../13-grand-capstone-bookstore-platform/03-multi-region-active-active.md).

    </details>

5. **Hands-on: spin up two kind clusters, register both with one Argo CD on a hub cluster, and apply an `ApplicationSet` that targets both. Now delete the cluster-B Secret from the hub. What happens to the Bookstore already deployed to cluster B?**
    <details><summary>What you should see</summary>

    The generator no longer produces an Application for cluster B, so the ApplicationSet controller acts on the Application it generated before. What happens next is set by the ApplicationSet's own sync policy, not by the Secret: read `spec.syncPolicy` in the `applicationsets` CRD (the `applicationsSync` and `preserveResourcesOnDeletion` fields) and the generated Application's finalizers. Those decide whether the workload on cluster B is removed or left behind as an orphan. Test it on a throwaway member before you rely on either outcome.

    </details>

6. **A member's token leaks. What can the holder do, what can it not do, and how long does it work?**
    <details><summary>Show answer</summary>

    (1) Inside `bookstore` on that member only: create, change and delete the objects the Role lists, and read every Secret in that namespace. It cannot read other namespaces (the lab's `kube-system` read was refused), list Namespaces, or create PriorityClasses, which are cluster-scoped. (2) It works until its expiry, 24 hours here, because the duration was set explicitly. (3) Containment: delete the `fleet-argocd` ServiceAccount. A TokenRequest token is bound to it, so the token stops working. Deleting only the RoleBinding `fleet-deployer` is not enough, because the token can create RoleBindings and Secrets. After you delete the ServiceAccount, list the RoleBindings and Secrets in `bookstore`, remove any the fleet did not create, and rebuild the identity before you mint a new token. The Secrets the namespace holds are the real exposure, which is why the credentials that matter stay out of Git.

    </details>

7. **Security: in a ClusterMesh, a client in cluster A is refused by B's
   policy while B's own client is allowed. Name the default that caused it,
   the label that fixes it, and what a mesh does to the trust boundary.**
    <details><summary>Show answer</summary>

    The default is `clustermesh.policyDefaultLocalCluster`, true in the chart:
    in 1.20 a policy selects the endpoints of its own cluster only, unless it
    names a cluster (in 1.18 and lower it selected all clusters). The label is
    `io.cilium.k8s.policy.cluster`, set to the cluster name of the client
    (`p11-06-a` in step 7n). Step 7m refused the client in A and admitted B's
    own, and step 7n admitted the client from A. A mesh makes the connected
    clusters one trust domain, so a Pod in one cluster is a Pod on the network of
    the other, and policy is the boundary. Policies are not distributed, so each
    cluster needs its own copy.

    </details>

8. **Hands-on: with `service.cilium.io/affinity: local` on a global Service,
   scale the local backend to zero while a client keeps sending requests, and
   read the counts. What should you see, and what does the result not tell
   you?**
    <details><summary>What you should see</summary>

    The requests move to the backend in the other cluster while the local
    endpoint leaves the table. The recorded run (step 7l) had 24 answers from
    `web-a`, one failure and 55 from `web-b` in 80 requests. The counts give no
    switch time, one run gives no failure rate, and scaling to zero is an orderly
    removal, not a lost cluster. Do not take a timing, a rate or a guarantee from
    it.

    </details>

9. **Security: the router sends each request to the cell named in
   `x-tenant`. What can a caller do with that header, what is the control,
   and what does the 404 in step 10h show?**
    <details><summary>Show answer</summary>

    (1) A caller who sends another tenant's name reaches that tenant's cell,
    because the lab trusts the header as sent. (2) The control is a key the
    router takes from something it verifies, such as a token it checks or a
    host name it has issued. The router refuses a key it cannot verify. The lab
    has no TLS and does not do this, so it shows the gap, not the fix. (3) The
    404 shows the default the lab does refuse: an unknown tenant and a request
    with no header both get no cell, and there is no default cell to fall back
    to. A known tenant's header can still be forged, so the 404 closes one gap
    and not the other.

    </details>

10. **Hands-on: with 10 workers and shards of 3, how many shuffle shards are
    there, what share of tenants lose all three workers to one bad tenant,
    and what does that share assume?**
    <details><summary>What you should see</summary>

    `python3 -c 'from math import comb; print(comb(10,3))'` gives 120 shuffle
    shards. Only the bad tenant's own shard holds all three of its workers, so
    1 tenant in 120, about 0.8%, loses all three if each tenant holds one shard
    at random. That share
    assumes random assignment of shards, clients that retry another worker, and
    a stable hash from tenant to shard. The lab's enumeration (step 10k) ran for
    8 workers and shards of 2, so the 10 and 3 case was not run.

    </details>

## Further reading

- **Rosso et al., _Production Kubernetes_, ch.2: "Deployment Models"** (single
  vs multi-cluster trade-offs, topologies), **ch.11: "Building Platform
  Services"** (the fleet as a platform), and **ch.12: "Multitenancy"** (when
  a cluster boundary beats a namespace boundary): the backbone of this
  chapter.
- **_Argo CD Up & Running_, ch.10: "Applications at Scale" (App-of-Apps &
  ApplicationSet)**: the generator model and fleet delivery in depth, and
  **Ibryam & Huß, _Kubernetes Patterns_ 2e, ch.12: _Stateful Service_** for
  why data does not fan out the way stateless workloads do.
- Official: Argo CD ApplicationSet
  <https://argo-cd.readthedocs.io/en/stable/operator-manual/applicationset/>,
  Argo CD declarative cluster Secrets
  <https://argo-cd.readthedocs.io/en/stable/operator-manual/declarative-setup/>,
  the `argocd cluster add` source in the Argo CD repository
  <https://github.com/argoproj/argo-cd/blob/master/util/clusterauth/clusterauth.go>,
  Kubernetes ServiceAccount administration (TokenRequest, long-lived tokens)
  <https://kubernetes.io/docs/reference/access-authn-authz/service-accounts-admin/>,
  Karmada <https://karmada.io/docs/>, Cluster API
  <https://cluster-api.sigs.k8s.io/>, and the Multi-Cluster Services API
  <https://multicluster.sigs.k8s.io/concepts/multicluster-services-api/> (with
  Submariner <https://submariner.io/>).
- Cilium ClusterMesh, v1.20 pages: [setup][cilium-setup],
  [global services][cilium-gs], [affinity][cilium-aff],
  [policy][cilium-pol] and [MCS API][cilium-mcs]; the
  [cilium-cli v0.20.3 release][cilium-cli]; and
  [KEP-1645, Multi-Cluster Services API][kep-1645].
- **AWS, cell-based architecture** (the cell, the router and the control plane
  as defined in section 10): [what is a cell-based architecture][aws-cells],
  AWS Well-Architected, "Reducing the scope of impact with cell-based
  architecture".
- **AWS Builders' Library, "Workload isolation using shuffle sharding"**: the
  eight-worker example and the 1/28th figure, at
  [the article][aws-shuffle].
- **Envoy v1.40.2, `config_source.proto`**: the `PathConfigSource` fields
  `path` and `poll_interval`, and why only a move is atomic:
  [PathConfigSource][envoy-cs]. The UH response flag is in the
  [substitution formatter docs][envoy-fmt].
- **Kubernetes, Service**: the NodePort type and its port range:
  [Services][k8s-nodeport].
- **kindnet, network policies**: kindnet implements Kubernetes NetworkPolicy
  with kube-network-policies: [kindnet network policies][kindnet-np].
- **kind, default CNI**: kind ships kindnetd as its default CNI, and the page
  has a section on disabling it: [kind configuration][kind-cfg].

[cilium-setup]: https://docs.cilium.io/en/v1.20/network/clustermesh/setup/index.html
[cilium-aff]: https://docs.cilium.io/en/v1.20/network/clustermesh/affinity/
[cilium-pol]: https://docs.cilium.io/en/v1.20/network/clustermesh/policy/
[cilium-cli]: https://github.com/cilium/cilium-cli/releases/tag/v0.20.3
[sec10]: #10-cells-a-router-a-stopped-cell-and-a-moved-tenant
[aws-cells]: https://docs.aws.amazon.com/wellarchitected/latest/reducing-scope-of-impact-with-cell-based-architecture/what-is-a-cell-based-architecture.html
[aws-shuffle]: https://builder.aws.com/content/3F06NpJ8YeoIGP8VHTw4n81pFn8/workload-isolation-using-shuffle-sharding
[envoy-cs]: https://www.envoyproxy.io/docs/envoy/v1.40.2/api-v3/config/core/v3/config_source.proto
[envoy-fmt]: https://www.envoyproxy.io/docs/envoy/v1.40.2/configuration/advanced/substitution_formatter
[k8s-nodeport]: https://kubernetes.io/docs/concepts/services-networking/service/
[kindnet-np]: https://kindnet.sigs.k8s.io/docs/user/network-policies/
[kind-cfg]: https://kind.sigs.k8s.io/docs/user/configuration/
