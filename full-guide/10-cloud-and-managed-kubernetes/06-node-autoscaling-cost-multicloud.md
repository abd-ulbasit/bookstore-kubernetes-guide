# 06: Node autoscaling, cost & multi-cloud

> The node tier under the Pod tier, on a real cloud, plus what it costs and
> what is portable: **Cluster Autoscaler** (ASG/MIG-bound, scale-from-
> unschedulable, scale-down on utilisation) vs **Karpenter** (NodePool/
> EC2NodeClass, just-in-time *right-sized* nodes, consolidation, spot,
> disruption budgets) vs **GKE node auto-provisioning / Autopilot** vs **AKS**;
> **spot/preemptible** strategy and interruption handling (taints, the [Part 06
> ch.05](../06-production-readiness/05-reliability-and-disruptions.md) PDBs,
> checkpointing); **cloud cost & FinOps** (cost-allocation tags, dashboards,
> Reserved/Savings/committed-use, requests-rightsizing tied to [Part 06
> ch.06](../06-production-readiness/06-capacity-and-cost.md), scale-to-zero);
> **multi-cloud / hybrid portability** (what is portable: the K8s API/Helm/
> Kustomize/GitOps; what is not: LB/IAM/CSI/CNI); and a **cloud
> production-readiness checklist** mapping each cloud concern to its Part-10
> chapter, applied with a Bookstore Karpenter `NodePool`/`EC2NodeClass` and
> the spot+PDB story for the stateless tiers.

**Estimated time:** ~90 min read · ~150 min hands-on

**Prerequisites:** [Part 06 ch.04](../06-production-readiness/04-autoscaling.md): Pod-tier autoscaling the node tier serves · [Part 06 ch.05](../06-production-readiness/05-reliability-and-disruptions.md): PDBs that gate spot interruption handling · [Part 06 ch.06](../06-production-readiness/06-capacity-and-cost.md): cost/requests-rightsizing framing

**You'll know after this:**

- compare Cluster Autoscaler vs Karpenter vs GKE auto-provisioning vs AKS for a
  workload
- author a Karpenter NodePool/EC2NodeClass for right-sized, just-in-time nodes
- design a spot/preemptible strategy with PDBs + checkpointing + interruption
  handlers
- identify what is portable (K8s API, Helm, Kustomize, GitOps) and what is not
  (LB/IAM/CSI/CNI)
- run a cloud production-readiness check across the Part 10 concerns
- read a FOCUS 1.0 billing export in DuckDB and size a commitment as arithmetic
- tell a cloud quota from API throttling from a capacity shortage

<!-- tags: cloud, autoscaling, karpenter, cost, finops, day-2 -->

## Why this exists

[Part 06 ch.04](../06-production-readiness/04-autoscaling.md) introduced the
node tier as a callout: HPA/KEDA create Pods, and *"if no node has room they
stay `Pending`"*: Cluster Autoscaler or Karpenter then add nodes;
[Part 06 ch.06](../06-production-readiness/06-capacity-and-cost.md) added the
FinOps loop and named spot/preemptible as the largest saving *after* requests
are right. Both deferred the depth to "the cloud chapter". This is that
chapter; and on a real cloud the node tier is no longer a callout, it is
**the cost centre** ([ch.01](01-managed-kubernetes-model.md): the
control-plane fee is small; nodes are the bill).

The failure modes that make this its own chapter:

1. **The Pending Pod with nowhere to go.** The Bookstore catalog HPA
   ([Part 06 ch.04](../06-production-readiness/04-autoscaling.md)) scales out
   under a sale; on kind there were "fixed nodes" so this was conceptual. On a
   cloud, with no node autoscaler, the new Pods sit `Pending` forever and the
   sale fails: the HPA scaled, nothing caught the overflow.
2. **The fleet of air.** [Part 06 ch.06](../06-production-readiness/06-capacity-and-cost.md)'s
   "fleet of air": over-provisioned nodes running over-requested Pods, billed
   24/7. A node autoscaler sized to *wrong* requests is still wasteful; and
   the wrong autoscaler (fixed groups vs right-sized JIT) leaves money on the
   table even with right requests.
3. **The accidental lock-in (and the accidental rewrite).** Believing
   everything is portable, then discovering the LB annotations, IAM mapping,
   CSI driver, and CNI are all cloud-specific ([ch.03](03-cloud-identity.md)–
   [ch.05](05-cloud-storage-and-data.md)), *or* the opposite: rewriting the
   portable layer (the Bookstore manifests/Helm/Kustomize/GitOps) "for the
   cloud" when it never needed to change.

This chapter closes Part 10: the node-scaling depth Parts 06 deferred, the
cloud cost levers, the honest portability boundary, and a checklist that maps
every cloud concern back to its Part-10 chapter. The reference is *Production
Kubernetes* (Autoscaling / Multitenancy) and the Karpenter docs.

> **Only the marked GKE step ran on a cloud.** Node autoscaling and spot act
> on cloud VM APIs. The AWS and Azure behaviour is cited with its check date
> (2026-10-31) and not run. The GKE behaviour outside the marked step is
> cited from Google's docs (checked 2026-11-04) and not run. The marked step
> ran on GKE 1.37.1-gke.1552000 (2026-11-04). The other checks ran on the lab
> cluster, a kind cluster named `sf-pilot`. Its captured output
> keeps that name, and `examples/security-lab/evidence/10-06.txt` records the
> namespace substitution. The Karpenter objects were checked against the CRD
> schema of the pinned chart. The controller was checked by a server dry-run
> of its rendered manifests. The CRDs were not installed, because the lab's
> heavy-install lock was held by another run (section 6).
>
> Sections 5b and 5c ran on a GitHub-hosted runner with no cluster. The script
> is `examples/security-lab/labs/10-06-focus.sh`, and its output is steps 4a
> to 4i of `examples/security-lab/evidence/10-06.txt`, recorded after the
> other steps in that file. They read one sample of a cloud bill in DuckDB and
> did not reach a cloud account. Section 5d is cited, not run, and was checked
> on 2026-12-21 and 2026-12-22.

## Mental model

**The node tier reacts to the scheduler's verdict: Pods don't fit → add
nodes; nodes underused → remove them. Cluster Autoscaler does this by
resizing *fixed groups*; Karpenter does it by provisioning *right-sized nodes
just-in-time* and consolidating. Cost = which nodes × how many × how long ×
the pricing model; portability = the K8s API is, the cloud plumbing isn't.**

- **Cluster Autoscaler (CA)**: scales **pre-defined node groups** (ASG/MIG/
  VMSS, [ch.02](02-provisioning-and-iac.md)). When Pods are `Pending` for
  *insufficient resources*, CA increases a group's desired count within
  min/max; when a node sits below the **scale-down utilisation threshold
  (default 0.5, that is 50% of allocatable requested, set by
  `--scale-down-utilization-threshold`)** and its Pods can move (honoring
  **PDBs**: [Part 06 ch.05](../06-production-readiness/05-reliability-and-disruptions.md)),
  it removes the node. Simple, mature, but **node *shape* is fixed by the
  group**: you pick instance types up front; CA only changes *count*.
- **Karpenter**: scales by **provisioning individual right-sized
  nodes** from a broad instance-type set, JIT, to fit the *exact* pending
  Pods' requests/constraints; then **consolidates** (replaces/removes
  under-used nodes, repacking Pods) and handles **spot** + **disruption
  budgets**. No pre-defined groups; node *shape* is chosen per need, so less
  waste and faster scale. Configured by a `NodePool` plus a node class that
  belongs to the cloud's provider: `EC2NodeClass` on AWS. Karpenter is not
  AWS-only. The core, [kubernetes-sigs/karpenter][karp-core], is a
  multi-cloud project and each cloud supplies a provider. This chapter
  installs the AWS provider on EKS. The Azure provider is what AKS node
  auto-provisioning runs (the AKS bullet below), and the core repository also
  holds a `kwok` provider that creates fake nodes, which
  [04.04](../04-scheduling/04-scheduler-configuration-and-scale-testing.md)
  runs.
- **GKE node auto-provisioning / Autopilot; AKS**: GKE NAP creates/sizes node
  pools automatically (CA-plus-shape); **GKE Autopilot** removes node
  management entirely (you declare Pods; Google sizes the nodes and bills
  general-purpose Pods per requested resource; the
  [ch.01](01-managed-kubernetes-model.md) boundary shifts further to the
  provider). AKS offers the cluster autoscaler and Node Autoprovision (NAP),
  which installs Karpenter on the cluster through the AKS Karpenter provider.
  Same idea, provider-shaped.
- **Spot/preemptible is the big lever, for the *right* tier.** On AWS, Spot
  capacity is up to 90% cheaper than On-Demand, and it can be **reclaimed at
  short notice**: 2 minutes on AWS, 30 seconds on Azure (Scheduled Events,
  best effort), and on GCP a Compute Engine Spot VM gets a preemption notice
  of 0 seconds (the default) or 120 seconds, then up to 30 seconds of
  best-effort shutdown. On GKE the node gives Pods a 30-second graceful
  period by default (15 seconds for your Pods, then 15 for system Pods), and
  a Standard node pool can extend it to 120 seconds in its kubelet settings.
  A Pod's `terminationGracePeriodSeconds` cannot go past that node period, so
  handle SIGTERM inside it. Correct for the **fault-tolerant stateless**
  Bookstore tiers
  (storefront/catalog/orders/payments-worker), protected by **replicas and
  spread** ([Part 04 ch.02](../04-scheduling/02-affinity-taints-topology.md))
  and graceful shutdown ([Part 01
  ch.02](../01-core-workloads/02-health-and-lifecycle.md)). A
  PodDisruptionBudget does not hold a reclaim (section 4 below). **Wrong** for
  the data tier ([Part 03
  ch.05](../03-config-and-storage/05-stateful-data-patterns.md)): a reclaimed
  Postgres node is an outage. Keep it on a pool that is on-demand only, and
  make Postgres require that pool (section 4).
- **Cost = requests × node price × time, and the FinOps loop still rules.**
  [Part 06 ch.06](../06-production-readiness/06-capacity-and-cost.md): the
  scheduler reserves *requests*, the autoscaler buys *nodes for requests*:
  so **right-sizing requests first** is the highest-leverage action; *then*
  node strategy (autoscaler + spot + committed-use discounts) multiplies it.
  Cost-allocation tags + OpenCost/cloud tooling make the Bookstore's spend
  owned, not discovered. Scale-to-zero (KEDA, [Part 06
  ch.04](../06-production-readiness/04-autoscaling.md)) + node consolidation
  removes idle cost entirely.
- **Portability is a real, knowable line.** **Portable** (zero change between
  clouds): the Kubernetes API, the Bookstore manifests, Helm, Kustomize
  overlays, GitOps ([Part 07](../07-delivery/01-packaging-helm.md)). **Not
  portable** (deliberate per-cloud config): LB annotations
  ([ch.04](04-cloud-networking-and-load-balancing.md)), IAM mapping
  ([ch.03](03-cloud-identity.md)), CSI driver/StorageClass
  ([ch.05](05-cloud-storage-and-data.md)), CNI specifics, and the node
  autoscaler (`EC2NodeClass` and the rest of Karpenter's AWS provider are
  AWS-only, AKS node auto-provisioning runs the Azure provider with an
  `AKSNodeClass`, and GKE ships its own). Multi-cloud = keep the portable
  layer pristine and isolate the non-portable layer in overlays/values.

The trap to hold onto: **a node autoscaler does not fix bad requests, and
spot does not fix the data tier.** Sequence: right-size requests ([Part 06
ch.06](../06-production-readiness/06-capacity-and-cost.md)) → pick the right
node autoscaler → spot the stateless tiers (PDB-protected) → apply
committed-use discounts. Out of order, you optimise air.

## Threats and controls

| Threat | Control taught here | Goes deeper in |
|---|---|---|
| A node provisioner that can pass any role launches nodes under a role it should not hold | Scope `iam:PassRole` to the one node role ARN, with `iam:PassedToService` (the statement below) | The node role itself: [ch.03](03-cloud-identity.md) |
| A scale-up as a cost attack: a flood of requests, or a runaway HPA, buys nodes | Bound the pool (`limits`, which Karpenter checks eventually, so it can overrun) and the Pods (namespace ResourceQuota) | [Part 06 ch.04](../06-production-readiness/04-autoscaling.md) |
| `alias: al2023@latest` moves every node to a new image with no review | Pin a reviewed AMI alias release, and roll it on purpose | [Part 08 ch.01](../08-day-2-operations/01-cluster-lifecycle.md) |
| Spot capacity under the data tier | An on-demand pool, tainted, and a required node-affinity term in the Postgres overlay (section 4) | [ch.05](05-cloud-storage-and-data.md) |

The controller is the most privileged piece in this chapter, and its scope is
set in two places. Its IAM role must pass the node role and nothing else. AWS
describes `iam:PassRole` as the permission that lets a principal hand a role to
a service, and it advises limiting that permission with the `Resource` element,
not a tag condition, because tag conditions on PassRole do not give reliable
results ([AWS IAM, checked 2026-10-31](https://docs.aws.amazon.com/IAM/latest/UserGuide/id_roles_use_passrole.html)).

The scoped statement goes on the Karpenter controller's role. It names the one
node role, and it passes that role only to EC2, using the `iam:PassedToService`
condition key that the same AWS page documents. This is a fragment of the
controller's policy, cited and not run. The node role name is the placeholder
from `karpenter-nodepool.yaml`.

```json
{
  "Effect": "Allow",
  "Action": "iam:PassRole",
  "Resource": "arn:aws:iam::123456789012:role/KarpenterNodeRole-bookstore",
  "Condition": {
    "StringEquals": { "iam:PassedToService": "ec2.amazonaws.com" }
  }
}
```

Its in-cluster RBAC is wide as well. The chart's `karpenter-core` ClusterRole
can create `pods/eviction`, delete Pods in every namespace, and patch or delete
Nodes. Its only namespaced grant in `kube-system` is `get` on the `kube-dns` Service. Keep the
chart's ClusterRoles as they are, and do not widen them to make a NodePool work.

## Diagrams

### Diagram A, the Karpenter loop: pending Pod → right-sized node → consolidate (Mermaid)

Karpenter's reconcile loop. It reacts to the scheduler's `Pending` verdict
with a *right-sized* node, then continuously consolidates to shrink the bill.

```mermaid
flowchart TD
    hpa["HPA/KEDA scales Bookstore Pods<br/>(Part 06 ch.04) -> new Pods"]
    sched["kube-scheduler<br/>(Part 04 ch.01)"]
    pend{"Pods Pending<br/>(insufficient resources)?"}
    kp["Karpenter controller<br/>reads pending Pods' EXACT<br/>requests + constraints"]
    pick["pick an instance type from a BROAD set<br/>that fits (spot allowed for stateless)"]
    node["provision a RIGHT-SIZED node JIT<br/>(NodePool/EC2NodeClass —<br/>examples/bookstore/cloud/)"]
    place["scheduler places the Pods"]
    cons{"nodes under-utilised /<br/>Pods repackable?"}
    consolidate["CONSOLIDATE: cordon+drain<br/>(honors PDBs — Part 06 ch.05),<br/>repack, remove/replace node<br/>(disruption budget bounds it)"]
    spot{"spot interruption<br/>notice (2 min on AWS)?"}
    drain["taint + drain the node<br/>(PDBs do not hold a reclaim;<br/>preStop + grace, Part 01 ch.02)<br/>-> Pods reschedule"]

    hpa --> sched --> pend
    pend -- no --> sched
    pend -- yes --> kp --> pick --> node --> place --> cons
    cons -- yes --> consolidate --> sched
    cons -- no --> spot
    spot -- yes --> drain --> sched
    spot -- no --> sched
```

### Diagram B: Cluster Autoscaler vs Karpenter + cost-lever table (ASCII)

```
 NODE AUTOSCALERS + THE COST LEVERS ────────────────────────────────────────

  aspect            Cluster Autoscaler    Karpenter (AWS)    GKE NAP/Autopilot
  ─────────────────────────────────────────────────────────────────────────
  scales            fixed node GROUPS     individual nodes,  node pools auto
                     (ASG/MIG/VMSS)        JIT right-sized     (NAP); Autopilot
                                                                = Google runs
                                                                and sizes the
                                                                nodes; you
                                                                manage none
  node SHAPE        fixed by the group    chosen per pending  auto-chosen
                     (you pick up front)   Pod (broad set)
  trigger           Pending Pods ->        Pending Pods ->    Pending Pods ->
                     resize group           new right-sized    new/sized pool
                                            node
  scale-DOWN        underused node ->      consolidation      underused ->
                     remove (PDB-honored)   (repack+replace,    remove (PDB)
                                            PDB+budget-honored)
  spot              via spot node groups   first-class        via spot pools /
                                            (capacity-type)     Autopilot Spot
  portability       all clouds (the CA     AWS provider;      GCP ONLY
                     project; per-cloud     AKS NAP on Azure)
                     provider)
  best for          fixed, predictable     variable/spiky,    GCP-native;
                     fleets; multi-cloud    spot-heavy, cost-   hands-off (Auto-
                     consistency           sensitive (Book-    pilot)
                                            store stateless)

 COST LEVERS (apply IN THIS ORDER — Part 06 ch.06):
  1. RIGHT-SIZE requests (Part 06 ch.06) ........ biggest single win
  2. NODE AUTOSCALER sized to real requests ..... no fleet of air
  3. SPOT for stateless (spread + grace) ........ up to 90% off (AWS)
  4. CONSOLIDATION / scale-to-zero (KEDA) ....... remove idle cost
  5. COMMITTED-USE discounts (Reserved/Savings/   AWS Compute Savings
     CUD) for the steady baseline ..............   Plans: up to 66%
  6. COST-ALLOCATE per ns/workload (OpenCost/     spend owned, not
     cloud tooling) ............................   discovered
  WRONG ORDER = optimising air (cheap nodes running over-requested Pods).
```

## Hands-on with the Bookstore

**Assumed working directory: the guide repo root (`full-guide/`).** This
chapter adds **one new file**:
[`examples/bookstore/cloud/karpenter-nodepool.yaml`](../examples/bookstore/cloud/karpenter-nodepool.yaml),
and edits **nothing** canonical. The file runs only on an EKS cluster with
Karpenter installed. Its client dry-run runs on kind and shows the CRD gap
(section 6). The FOCUS lab script of section 5b is in
`examples/security-lab/labs/`, not in the Bookstore tree.

### 1. The problem made concrete: the catalog HPA needs somewhere to scale

[Part 06 ch.04](../06-production-readiness/04-autoscaling.md) added the
catalog HPA ([`82-hpa-catalog.yaml`](../examples/bookstore/raw-manifests/82-hpa-catalog.yaml),
`maxReplicas: 6`) and the KEDA-scaled `payments-worker`
([`83-keda-scaledobject.yaml`](../examples/bookstore/raw-manifests/83-keda-scaledobject.yaml),
`maxReplicaCount: 10`). On a cloud cluster with no node autoscaler, a sale
drives the HPA to 6 catalog Pods (an illustrative sale, not a measurement),
the cluster has room for 3, and **3 Pods sit
`Pending`**; the HPA worked, nothing caught the overflow. The node tier is
what makes the [Part 06 ch.04](../06-production-readiness/04-autoscaling.md)
Pod autoscaling actually deliver capacity.

You can reproduce the overflow on the lab cluster. This step is deliberate: the
manifest below is a complete workload with the baseline, and its one container
asks for 64 CPUs. Check the lab node's allocatable CPU first:

```sh
kubectl get nodes -o jsonpath='{.items[*].status.allocatable.cpu}{"\n"}'
```

<!-- gate: output -->
```
4
```

So the scheduler cannot place a 64-CPU Pod. Run the demo in a throwaway
namespace, not `bookstore`. The Bookstore namespace carries a ResourceQuota
(`requests.cpu: "2"`) and a LimitRange (container maximum of 2 CPUs), so the
ReplicaSet cannot create a 64-CPU Pod at all, and no `Pending` Pod appears.
Create a quota-free namespace with restricted labels:

```sh
kubectl create namespace overflow-lab
kubectl label namespace overflow-lab pod-security.kubernetes.io/enforce=restricted \
  pod-security.kubernetes.io/audit=restricted pod-security.kubernetes.io/warn=restricted
```

Delete the demo as soon as you have seen the result. On a cloud cluster the same
`Pending` Pod makes Karpenter buy a node.

```yaml
apiVersion: v1
kind: ServiceAccount
metadata:
  name: overflow-demo
  namespace: overflow-lab
automountServiceAccountToken: false
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: overflow-demo
  namespace: overflow-lab
spec:
  replicas: 1
  selector:
    matchLabels:
      app: overflow-demo
  template:
    metadata:
      labels:
        app: overflow-demo
    spec:
      serviceAccountName: overflow-demo
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65532
        runAsGroup: 65532
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: app
          image: bookstore/catalog:dev
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          resources:
            requests:
              cpu: "64"          # more than the lab node has: stays Pending
              memory: 96Mi
            limits:
              memory: 128Mi
          volumeMounts:
            - name: tmp
              mountPath: /tmp
      volumes:
        - name: tmp
          emptyDir: {}
```

Save it as `overflow-demo.yaml`.

```sh
kubectl apply -f overflow-demo.yaml
kubectl -n overflow-lab describe pod -l app=overflow-demo | sed -n '/^Events:/,$p'
kubectl -n overflow-lab get pods
```

<!-- gate: output -->
```
Events:
  Type     Reason            Age   From               Message
  ----     ------            ----  ----               -------
  Warning  FailedScheduling  1s    default-scheduler  0/1 nodes are available: 1 Insufficient cpu. preemption: 0/1 nodes are available: 1 Preemption is not helpful for scheduling.
```

<!-- gate: output -->
```
NAME                             READY   STATUS    RESTARTS   AGE
overflow-demo-5cc95fb7fc-v7crw   0/1     Pending   0          11s
```

The Pod stays `Pending` because the scheduler found no node with 64 free CPUs.
The lab has no node autoscaler, so nothing else happens. On EKS with the
Bookstore NodePool (illustrative, not captured), Karpenter reads the same
`Pending` Pod and launches a node that fits it, if the requirements and
`limits` allow an instance that large. One request buys one large node. That
is the cost attack in miniature. The `limits` block caps the pool's total, so a
runaway scale-up stops at the cap, not at the price. Karpenter checks `limits`
eventually, so a rapid scale-out can overrun the cap, and its docs say so
([Karpenter NodePools](https://karpenter.sh/docs/concepts/nodepools/), checked
2026-10-31, cited not run). Remove the demo with
`kubectl delete namespace overflow-lab`.

### 2. Install Karpenter (pinned Helm): the lead path on EKS

Per the guide's hard rule: **pinned Helm, never
`releases/latest/download/<PINNED-FILE>.yaml`** (the same rule Parts 06/07/08
used for KEDA/kube-prometheus-stack/Velero):

```sh
# Karpenter's chart is pinned to 1.15.1. Karpenter's compatibility matrix
# lists 1.15.x for Kubernetes 1.37 (checked 2026-10-31; cited, not run). The
# controller calls EC2 through IRSA or Pod Identity (ch.03), so no static key
# is needed. The node IAM role, the karpenter.sh/discovery tags and the SQS
# interruption queue must already exist (ch.02).
# Set CLUSTER_NAME to the name of your cluster first.
helm registry logout public.ecr.aws    # anonymous pull, as the Karpenter docs do

# Namespace first, labelled restricted. The chart template already sets the
# restricted fields (runAsNonRoot, no privilege escalation, all capabilities
# dropped, seccomp RuntimeDefault), so no chart values change. Karpenter must
# not run on nodes it manages: give the namespace a managed node group or
# Fargate, as the getting-started guide of Karpenter advises.
kubectl create namespace karpenter
kubectl label namespace karpenter pod-security.kubernetes.io/enforce=restricted pod-security.kubernetes.io/audit=restricted pod-security.kubernetes.io/warn=restricted

# The CRDs come from their own chart. The controller chart does not ship them.
helm upgrade --install karpenter-crd oci://public.ecr.aws/karpenter/karpenter-crd \
  --version 1.15.1 -n karpenter
helm upgrade --install karpenter oci://public.ecr.aws/karpenter/karpenter \
  --version 1.15.1 -n karpenter \
  --set "settings.clusterName=$CLUSTER_NAME" \
  --set "settings.interruptionQueue=$CLUSTER_NAME" \
  --set "serviceAccount.annotations.eks\.amazonaws\.com/role-arn=arn:aws:iam::123456789012:role/KarpenterController" \
  --wait
kubectl -n karpenter rollout status deploy/karpenter
kubectl get crd | grep karpenter        # nodepools, ec2nodeclasses now registered
```

The controller's ServiceAccount keeps its API token, because the controller
calls the Kubernetes API. That is the one place this chapter sets
`automountServiceAccountToken: true`, and it is allowed only because the
ServiceAccount is dedicated to the controller ([baseline](../01-core-workloads/01-pods.md#baseline)).

### 3. Apply the Bookstore NodePool/EC2NodeClass (the new file)

[`examples/bookstore/cloud/karpenter-nodepool.yaml`](../examples/bookstore/cloud/karpenter-nodepool.yaml)
has two pools and one node template. The stateless pool takes a **broad
instance set** (c/m/r families, no nano/micro), **spot and on-demand** capacity
(the `capacity-type` requirement), a **consolidation** policy and **disruption
budget** that works *with* the Bookstore's `84-pdb.yaml` ([Part 06
ch.05](../06-production-readiness/05-reliability-and-disruptions.md)), and
**`limits`** that cap what the pool may provision. The limits cap the total,
not the price of each node. The data pool is on-demand only, tainted
`dedicated=database:NoSchedule` and labelled `dedicated=database`, which the
Postgres manifest must require (section 4). The `EC2NodeClass` has a **minimal
node role** and **IMDSv2 with hop limit 1**: a container on the pod network
cannot reach the node's metadata and take its role
([ch.03](03-cloud-identity.md)).
Its AMI alias is one you pin. The fragment below shows the stateless pool's
core fields. The file holds the complete objects, and this fragment has no
`kind:`, so it is not a manifest.

```yaml
spec:
  template:
    spec:
      requirements:
        - { key: karpenter.sh/capacity-type, operator: In, values: ["spot","on-demand"] }
        - { key: karpenter.k8s.aws/instance-category, operator: In, values: ["c","m","r"] }
      nodeClassRef: { group: karpenter.k8s.aws, kind: EC2NodeClass, name: bookstore-default }
  disruption:
    consolidationPolicy: WhenEmptyOrUnderutilized
    budgets: [ { nodes: "10%" } ]          # voluntary disruption only; honours PDBs
  limits: { cpu: "200", memory: 200Gi }    # caps what the pool may provision
```

```sh
# Set <RELEASE> in the file to the AL2023 release you reviewed first; the file
# header explains why.
kubectl apply -f examples/bookstore/cloud/karpenter-nodepool.yaml   # AWS provider (EC2NodeClass)
kubectl get nodepool,ec2nodeclass
# Now drive the catalog HPA (the Part 06 ch.04 load test) so Pods go Pending;
# watch Karpenter provision a RIGHT-SIZED node JIT, place them, then
# consolidate when load drops:
kubectl get nodeclaims -w        # Karpenter creating/removing nodes
kubectl get nodes -L karpenter.sh/capacity-type -L topology.kubernetes.io/zone
#   stateless Pods land on SPOT nodes, AZ-spread. Postgres stays on the data
#   pool only with the section 4 overlay; without it, it can land on any node
#   its tolerations allow, spot included.
```

**Run on GKE 1.37.1-gke.1552000 (2026-11-04).** On GKE the equivalent bound
is a node-pool setting, not a NodePool object. The test used a two-node pool
of `e2-standard-2` machines in a zonal cluster. `CLUSTER` and `POOL` stand for
your names:

```sh
# Bound the cluster autoscaler on one pool, between 1 and 3 nodes
gcloud container clusters update CLUSTER --enable-autoscaling \
  --node-pool POOL --min-nodes 1 --max-nodes 3
# Turn the autoscaler off again
gcloud container clusters update CLUSTER --no-enable-autoscaling \
  --node-pool POOL
# Put the pool back to 2 nodes
gcloud container clusters resize CLUSTER --node-pool POOL \
  --num-nodes 2 --quiet
```

A 210-replica Deployment whose containers request `10m` CPU and `32Mi`
memory left 20 Pods `Pending`, and the autoscaler added a third node. The
scheduler event was `0/2 nodes are available: 2 Too many pods.` Each
`e2-standard-2` node had 110 allocatable Pods, so tiny requests hit the
per-node Pod limit before CPU. For your own exercise, use enough replicas or
larger requests to force `Pending`. The pool peaked at 3 nodes, never above
the bound, and all 210 Pods were Ready about two minutes after the Deployment
was created.

`--max-nodes` counts nodes per zone, and the GKE test cluster was zonal, so
3 was the pool total. On a regional cluster, the `gcloud` help names
`--total-max-nodes` for the whole pool (not run here).

NAP was not run here. The `gcloud` help for `--enable-autoprovisioning` says
it requires `--max-cpu` and `--max-memory`.

### 4. The spot + PDB story for the stateless tiers (no app change)

The Bookstore is **already built for spot**; no manifest change needed:

- `storefront`/`catalog`/`orders`/`payments-worker` are **stateless** and
  fault-tolerant; a reclaimed node reschedules them.
- [`84-pdb.yaml`](../examples/bookstore/raw-manifests/84-pdb.yaml) ([Part 06
  ch.05](../06-production-readiness/05-reliability-and-disruptions.md)) bounds
  how many go down at once during **voluntary** disruption: consolidation and
  drains, which use the eviction API ([Part 08
  ch.01](../08-day-2-operations/01-cluster-lifecycle.md)). A PDB does not hold
  back a node that Karpenter is terminating. A NodePool's
  `terminationGracePeriod` bypasses blocked PDBs, and Karpenter deletes the
  Pods before it ends ([Karpenter disruption docs](https://karpenter.sh/docs/concepts/disruption/),
  checked 2026-10-31, cited not run). A reclaim gets the same limited window.
- `topologySpreadConstraints`/`podAntiAffinity` ([Part 04
  ch.02](../04-scheduling/02-affinity-taints-topology.md)) keep replicas off
  one node/AZ so a single spot reclamation can't take the tier.
- Native `preStop` sleep + `terminationGracePeriodSeconds`
  ([Part 01 ch.02](../01-core-workloads/02-health-and-lifecycle.md)) make the
  ~2-min spot drain graceful: in-flight requests finish, the worker drains
  its RabbitMQ message ([Part 06 ch.04](../06-production-readiness/04-autoscaling.md)).
  The stateless pool's `terminationGracePeriod` (1m in the file) must be at
  least the longest `preStop` plus grace period these tiers rely on, or the
  drain cuts them short.

The **data tier stays off spot**, and the cloud overlay below is part of that
control. The `bookstore-data` pool is on-demand only and tainted
`dedicated=database:NoSchedule`, so only Pods that tolerate that taint can land
on it. The canonical Postgres manifest tolerates the taint, but it only
*prefers* the `dedicated=database` label, and a preference alone lets Postgres
land on a spot node in the stateless pool.
[`20-postgres-statefulset.yaml`](../examples/bookstore/raw-manifests/20-postgres-statefulset.yaml)
is canonical, so this chapter does not edit it. The cloud overlay adds a
required term beside the preferred one:

```yaml
# illustrative overlay fragment: a Kustomize patch on the Postgres StatefulSet
# (20-postgres-statefulset.yaml). It has no kind of its own.
spec:
  template:
    spec:
      affinity:
        nodeAffinity:
          requiredDuringSchedulingIgnoredDuringExecution:
            nodeSelectorTerms:
              - matchExpressions:
                  - key: dedicated
                    operator: In
                    values: ["database"]
```

With the overlay applied, Postgres can land only on the data pool, which is
on-demand only. The lab's single-node kind cluster has no node with that label,
so the overlay is cited and not applied there: the Pod would stay `Pending`.
The data pool's zonal disk still pins Postgres to one zone
([ch.05](05-cloud-storage-and-data.md)).

### 5. Cost & FinOps on the Bookstore (the loop, cloud-priced)

[Part 06 ch.06](../06-production-readiness/06-capacity-and-cost.md)'s loop is
*observe → right-size → enforce → re-measure*; on cloud it gains real dollars:

```sh
# 1. RIGHT-SIZE requests FIRST (Part 06 ch.06) — the catalog recommendation
#    there (cpu 40m, mem 96Mi==limit) shrinks what the autoscaler must buy.
# 2. NODE autoscaler sized to real requests (steps 2-3) — no fleet of air.
# 3. SPOT the stateless tiers (step 4): up to 90% off those nodes (AWS).
# 4. SCALE-TO-ZERO: payments-worker via KEDA (Part 06 ch.04) + Karpenter
#    consolidation removes the idle node entirely at 3am.
# 5. COMMITTED-USE: cover the steady baseline (postgres + min HPA replicas)
#    with Savings Plans / Reserved / CUD (AWS Compute Savings Plans: up to 66%
#    off On-Demand; other providers' terms differ)
#    (sized from a billing export in section 5b).
# 6. COST-ALLOCATE: tag nodes/resources by owner; OpenCost (Part 06 ch.06) or
#    the cloud's split-cost/cost-allocation tooling attributes $ per
#    namespace/workload -> the Bookstore's spend is OWNED, not discovered.
kubectl get nodes -L karpenter.sh/capacity-type    # spot vs on-demand mix (priced)
```

On kind the dollars are synthetic ([Part 06
ch.06](../06-production-readiness/06-capacity-and-cost.md) said this); the
*efficiency ratio* (usage ÷ request) and the spot/consolidation behaviour are
real on the managed cluster.

### 5a. Headroom on managed clouds

Karpenter and the Cluster Autoscaler both start a node only after a Pod is
Pending, and a managed node takes minutes to become available. The EKS best
practices say that nodes "can take multiple minutes to become available". The
Cluster Autoscaler FAQ gives the GCE figure, from its authors' experience:
"on GCE it usually takes 3 to 4 minutes from CA request to when pods can be
scheduled on newly created nodes". This guide gives no Karpenter figure,
because the Karpenter pages it read (scheduling and capacity buffers) publish
none.

The pause-pod overprovisioner from
[Part 06 ch.06 section 6][headroom-lab]
applies to both, and only the Cluster Autoscaler case was run. There, its
placeholders use priority -10, which is the Cluster Autoscaler's rule: its
FAQ calls that the lowest priority that triggers a scale-up. The Kubernetes
task page warns that Karpenter treats preferred affinities as required. If
the placeholder Deployment uses preferred anti-affinity, its replica count
can then act as a minimum node count. The Karpenter docs say it relaxes
preferences one at a time when it must, so test it before you rely on it.
The lab's placeholders have no affinity, so it did not meet this. The
Karpenter side of this section rests on that task-page note and on the
Karpenter docs, and none of it was run. Karpenter's docs also describe a
CapacityBuffer resource for reserving spare capacity, marked alpha
(`v1alpha1`) at the time of checking.

That lab used kwok fake nodes, so it measured the scheduling path and not a
cloud's node boot time. Its numbers are not a cloud benchmark. Karpenter, KEDA
and real cloud nodes were not run there.

Headroom is idle capacity, and you pay for it all day. Raise it before a
known peak with a CronJob or a KEDA cron scaler, and lower it after the peak,
rather than leaving a flat overprovisioner sized for the peak.

### 5b. Reading a FOCUS 1.0 bill with DuckDB (run on a runner, no cluster)

Section 5 described the cost loop. This section reads the bill, which is what
the provider charges. It ran on a GitHub-hosted runner, not on a cluster, and
it never reached a cloud account. The script is
[`10-06-focus.sh`](../examples/security-lab/labs/10-06-focus.sh). No cluster
is involved; the recording's header says so.

**Run it with its script.** The blocks of section 5b show what
[labs/10-06-focus.sh](../examples/security-lab/labs/10-06-focus.sh) runs, so
do not paste them as they stand. From the root of the repository:
`bash full-guide/examples/security-lab/labs/10-06-focus.sh`.

**The data.** The sample is the FinOps Foundation's
[FOCUS-Sample-Data][focus-sample] repository, directory `FOCUS-1.0`, licensed
CC BY 4.0. Attribution: FOCUS-Sample-Data by the FinOps Foundation, CC BY 4.0
([license file][focus-license]; GitHub's API reports the license as
`NOASSERTION`, so cite the file). The README calls the dataset "anonymized real
world FOCUS data" with rows from AWS (a full month), Google Cloud (a partial
month), Microsoft and Oracle. For Microsoft it says the rows are a "sample
dataset downloaded from" the Microsoft FinOps Toolkit, so those rows are the
toolkit's sample, not an anonymized customer export. The lab pins commit `adbdd17a`, last pushed on
2024-12-10, and reads `focus_sample_100000.csv.gz`, a file of 100,000 lines.
This file holds only 2 Google Cloud rows (step 4b).

The README does not say how the rows were chosen. Read the shapes of this file
(its columns, its tags, how its costs relate), not its totals. Its AWS Usage
sums to $2,027.75 (step 4e). That is this file's sum, not a month to plan on.

**The format.** This is FOCUS 1.0. The [specification][focus-releases] is at
1.5, released 2026-12-03. `ProviderName` was deprecated in 1.3 and removed in
1.4, where `ServiceProviderName` replaces it. So the lab's first query is a
1.0 query. The other columns the queries use still exist in 1.5. The
repository holds only FOCUS-1.0.

**The tool.** The lab uses DuckDB v2.0.1, which is MIT licensed. It checks the
release's SHA-256 digest, taken from the [installation page][duckdb-install],
and stops on a mismatch. The script handles Linux (amd64 and arm64) and macOS,
so a reader can run the same file on a Mac. The checks and the version (step
4a):

<!-- gate: output -->
```text
duckdb-cli-linux-amd64.tar.gz: OK
# ...
v2.0.1 (Cyanoptera) 8d78114e90
# ...
focus.csv.gz: OK
```

**The load fails on purpose.** Step 4b is labelled "deliberate". DuckDB types
each column from a sample of 20,480 lines. Line 93,345 holds the text `NULL` in
`ContractedCost`, so the guessed type is wrong and the read stops:

```bash
duckdb -c "SELECT sum(ContractedCost) FROM read_csv('focus.csv.gz', header=true)" 2>&1 | grep -E '^(Conversion Error|Error when converting)'
```

<!-- gate: output -->
```text
Conversion Error: CSV Error on Line: 93345
Error when converting column "ContractedCost". Could not convert string "NULL" to 'DOUBLE'
```

The fix reads every column as text (`all_varchar=true`), reads `NULL` and
empty strings as NULL (`nullstr`), and casts only the columns used. The load
gives four providers, all in USD (step 4b):

<!-- gate: output -->
```text
| ProviderName | rows_ | first_day  |  last_day  | currency |
|--------------|------:|------------|------------|----------|
| AWS          | 94351 | 2024-09-01 | 2024-09-30 | USD      |
| Microsoft    | 4964  | 2024-09-01 | 2024-09-19 | USD      |
| Oracle       | 683   | 2024-09-01 | 2024-09-30 | USD      |
| Google Cloud | 2     | 2024-03-21 | 2024-03-21 | USD      |
```

The queries use these columns: `ProviderName`, `ServiceName`,
`SubAccountName`, `ChargeCategory`, `ChargeDescription`, `ChargePeriodStart`,
`BilledCost`, `EffectiveCost`, `ListCost`, `ListUnitPrice`, `PricingUnit`,
`ResourceType`, `BillingCurrency` and `Tags`. After the load the script counts
them and stops if one is missing. The SQL of steps 4e, 4f and 4h is shown
below exactly as the script runs it. Inside the double quotes, `\$` is a shell
escape for `$`.

**Which cost column to trust (step 4c).** [BilledCost][focus-billed] is the
invoice basis. [EffectiveCost][focus-effective] is amortized, and the spec says
its total for a period "may not match the charge received on the invoice". In
this file, `EffectiveCost` is a whole number on
94,053 of the 94,060 AWS Usage rows. It is 0 on 61,446 rows that have a
positive `ListCost`. So the lab uses `BilledCost` for breakdowns and
`ListCost` for the commitment arithmetic. Check a column before building on
it.

<!-- gate: output -->
```text
| ChargeCategory |   n   | list_cost | billed_cost | effective_cost |
|----------------|------:|----------:|------------:|---------------:|
| Credit         | 282   | -1194.37  | -1196.45    | -1189.0        |
| Purchase       | 3     | 2.32      | 2.32        | 0.0            |
| Tax            | 6     | 0.0       | 0.0         | 0.0            |
| Usage          | 94060 | 2066.31   | 2027.75     | 1493.32        |
```

<!-- gate: output -->
```text
| usage_rows | whole_number_effective | zero_effective_with_list_cost |
|-----------:|-----------------------:|------------------------------:|
| 94060      | 94053                  | 61446                         |
```

**Cost by service and tag (step 4d).** EC2 carries $1,757.01 of the $2,027.75.
By `environment` tag, dev carries $1,640.54, prod $240.38, and $146.82 has no
environment key. Tags are the join key for allocation: cost with no tag cannot
be grouped.

<!-- gate: output -->
```text
|            ServiceName             |   n   | billed_cost |
|------------------------------------|------:|------------:|
| Amazon Elastic Compute Cloud       | 52889 | 1757.01     |
| Amazon Relational Database Service | 1562  | 73.72       |
| Datadog                            | 7     | 40.98       |
| AmazonCloudWatch                   | 7036  | 34.62       |
| Amazon Virtual Private Cloud       | 5953  | 26.27       |
| Elastic Load Balancing             | 9688  | 18.19       |
```

<!-- gate: output -->
```text
|     environment      |   n   | billed_cost |
|----------------------|------:|------------:|
| dev                  | 40467 | 1640.54     |
| prod                 | 22614 | 240.38      |
| (no environment tag) | 30979 | 146.82      |
```

**Tagging coverage (step 4e).** The query reports two shares of billed
Usage per provider: the share with no tags at all, and the share with neither
an `env` key nor an `environment` key.

```bash
duckdb focus.duckdb -markdown -c "
SELECT ProviderName, round(sum(BilledCost),2) AS billed_cost,
  round(100 * coalesce(sum(BilledCost) FILTER (WHERE Tags IS NULL), 0) / sum(BilledCost), 1) AS pct_untagged,
  round(100 * coalesce(sum(BilledCost) FILTER (WHERE
    coalesce(json_extract_string(Tags, '\$.env'), json_extract_string(Tags, '\$.environment')) IS NULL), 0)
    / sum(BilledCost), 1) AS pct_no_env_key
FROM focus WHERE ChargeCategory='Usage' GROUP BY 1 ORDER BY 2 DESC"
```

The first share is 7.2% for AWS, 2.9% for Microsoft and 0.0% for Oracle. For
AWS the two shares are the same, and the first is the same $146.82 as above
(7.2% of $2,027.75), because every AWS row that has tags has an `environment`
key. That is derived here, not printed: a count of AWS Usage rows that have
tags but no `environment` key gives 0, and the 30,979 untagged rows are the
30,979 "no environment tag" rows of step 4d. Microsoft shows the difference between "no tags" and "no useful key": 2.9%
of its Usage has no tags, but 57.6% has neither key. The keys also drift.
Microsoft rows carry `org`, `env`, ` org` (with a leading space), `CostCenter`
and `Project`, so one idea has several keys. The 1.0 [Tags page][focus-tags]
says a provider MUST NOT alter user-defined keys. The [FOCUS changelog][focus-changelog]
says 1.1 kept that rule, 1.2 removed it and 1.5 restored it, so it holds for 1.0,
1.1 and 1.5 and not for 1.2 to 1.4. Read for 1.0, the drift comes from how each
tag was written, and a tag policy has to be enforced where tags are written.
These Microsoft rows are the FinOps Toolkit's sample, so the drift shows what
the problem looks like. It does not measure how Azure customers tag. The
[cost guardrails chapter][c-14-06] covers
tag activation on AWS.

<!-- gate: output -->
```text
| ProviderName | billed_cost | pct_untagged | pct_no_env_key |
|--------------|------------:|-------------:|---------------:|
| AWS          | 2027.75     | 7.2          | 7.2            |
| Microsoft    | 567.21      | 2.9          | 57.6           |
| Oracle       | 19.42       | 0.0          | 0.0            |
```

<!-- gate: output -->
```text
|      tag_key       | rows_with_key |
|--------------------|--------------:|
| org                | 3871          |
| env                | 3796          |
| CostAllocationTest | 3764          |
| CostCenter         | 3518          |
| Project            | 2489          |
|  org               | 1294          |
| ComputeType        | 855           |
| Cost department    | 777           |
```

**A spike (step 4f).** The largest day-over-day rise is 2024-09-24: AWS billed
cost rose $75.36, to $169.00. The first query below finds the day. The second
drills into it. Its top five rows are all in one sub-account, Atlas Orion:
`c5.12xlarge` (+$24.01), `g5.4xlarge` (+$20.16) and three smaller types
(`m4.10xlarge`, `c5.2xlarge` and `g5.12xlarge`).
Together the five sum to $63.65, which is 84.5% of the rise. That sum is
derived here and is not printed. A group (sub-account and instance type) with
no row on the previous day has no value to subtract from, so the query turns
each missing sum into 0 with `coalesce`, and the group counts as a full-cost
rise. A resource that first appears on the spike day is one way a spike
happens. Without the `coalesce`, its rise is NULL and `NULLS LAST` hides it:
an earlier recording of this lab did that, and it showed `g3.4xlarge` at +$5.61
in fifth place and no `g5.12xlarge`. In this file 120 of 520 groups have no row on the previous day,
holding $14.85 of that day's cost. The next step is the owner of the sub-account, not a
guess about the cause.

```bash
duckdb focus.duckdb -markdown -c "
WITH d AS (SELECT ChargePeriodStart::DATE AS day, sum(BilledCost) AS cost
           FROM focus WHERE ProviderName='AWS' AND ChargeCategory='Usage' GROUP BY 1)
SELECT day, round(cost, 2) AS cost, round(cost - lag(cost) OVER (ORDER BY day), 2) AS rise
FROM d ORDER BY rise DESC NULLS LAST LIMIT 3"
```

<!-- gate: output -->
```text
|    day     |  cost  | rise  |
|------------|-------:|------:|
| 2024-09-24 | 169.0  | 75.36 |
| 2024-09-30 | 134.27 | 55.27 |
| 2024-09-23 | 93.64  | 53.11 |
```

```bash
spike=$(duckdb focus.duckdb -noheader -csv -c "
WITH d AS (SELECT ChargePeriodStart::DATE AS day, sum(BilledCost) AS cost
           FROM focus WHERE ProviderName='AWS' AND ChargeCategory='Usage' GROUP BY 1)
SELECT day FROM d ORDER BY cost - lag(cost) OVER (ORDER BY day) DESC NULLS LAST LIMIT 1")
echo "largest rise: $spike"
duckdb focus.duckdb -markdown -c "
SELECT ServiceName, SubAccountName,
  regexp_extract(ChargeDescription, '([a-z0-9]+\.[a-z0-9]+) Instance Hour', 1) AS instance_type,
  round(coalesce(sum(BilledCost) FILTER (WHERE ChargePeriodStart::DATE = DATE '$spike'), 0)
      - coalesce(sum(BilledCost) FILTER (WHERE ChargePeriodStart::DATE = DATE '$spike' - 1), 0), 2) AS rise
FROM focus WHERE ProviderName='AWS' AND ChargeCategory='Usage'
  AND ChargePeriodStart::DATE IN (DATE '$spike', DATE '$spike' - 1)
GROUP BY ALL ORDER BY rise DESC NULLS LAST LIMIT 5"
```

<!-- gate: output -->
```text
largest rise: 2024-09-24
|         ServiceName          | SubAccountName | instance_type | rise  |
|------------------------------|----------------|---------------|------:|
| Amazon Elastic Compute Cloud | Atlas Orion    | c5.12xlarge   | 24.01 |
| Amazon Elastic Compute Cloud | Atlas Orion    | g5.4xlarge    | 20.16 |
| Amazon Elastic Compute Cloud | Atlas Orion    | m4.10xlarge   | 7.64  |
| Amazon Elastic Compute Cloud | Atlas Orion    | c5.2xlarge    | 6.17  |
| Amazon Elastic Compute Cloud | Atlas Orion    | g5.12xlarge   | 5.67  |
```

**Commitment sizing (step 4h).** The on-demand EC2 list cost is one value per
hour, over 720 hours. Its median is 1.013 and its mean is 2.272. A commitment
of L list-price dollars per hour costs L x (1 - d) every hour, used or not. In
an hour it saves min(usage, L) - L x (1 - d). So it pays only when the covered
hours fill more than 1 - d of it. The lab sets d = 0.30 as its own assumption
(`DISCOUNT`). AWS's "up to 66%" for Compute Savings Plans is a ceiling, not
this number. The first query builds one row per hour, with zero for an hour
that has no usage. The second applies the `least()` rule at seven percentiles
of the hourly series (`quantile_cont`). The shell fills `$DISCOUNT` in as
0.30. The `per_hour` column is the level in list-price dollars. The AWS
purchase form takes the discounted amount instead, `per_hour` x (1 - d), here
0.327 x 0.70 = 0.229 for p30. The [Savings Plans page][sp-applying] shows a
commitment of $50.00 per hour covering usage worth $47.13 at the plan rate.
Typing the table's `per_hour` into the form would commit about 1 / (1 - d)
too much.

```bash
duckdb focus.duckdb -markdown -c "
CREATE OR REPLACE TABLE hourly AS
WITH span AS (SELECT min(ChargePeriodStart) AS a, max(ChargePeriodStart) AS b
              FROM focus WHERE ProviderName='AWS'),
h AS (SELECT unnest(generate_series(a, b, INTERVAL 1 HOUR)) AS t FROM span),
u AS (SELECT ChargePeriodStart AS t, sum(ListCost) AS usage
      FROM focus WHERE ProviderName='AWS' AND ServiceName='Amazon Elastic Compute Cloud'
        AND ChargeCategory='Usage' AND ChargeDescription LIKE '%On Demand%Instance Hour%'
      GROUP BY 1)
SELECT h.t, coalesce(u.usage, 0) AS usage FROM h LEFT JOIN u USING (t);
SELECT count(*) AS hours_, round(sum(usage),2) AS on_demand_total,
  round(min(usage),3) AS lowest, round(quantile_cont(usage,0.10),3) AS p10,
  round(quantile_cont(usage,0.25),3) AS p25, round(quantile_cont(usage,0.50),3) AS median,
  round(avg(usage),3) AS mean, round(max(usage),3) AS highest
FROM hourly"
```

```bash
duckdb focus.duckdb -markdown -c "
WITH q AS (SELECT unnest([0.10, 0.20, 0.25, 0.30, 0.40, 0.50, 0.75]) AS p,
                  unnest(quantile_cont(usage, [0.10, 0.20, 0.25, 0.30, 0.40, 0.50, 0.75])) AS level
           FROM hourly)
SELECT 'p' || cast(round(p*100) AS INT) AS commitment_at, round(level,3) AS per_hour,
  round(100 * sum(least(usage, level)) / (count(*) * level), 1) AS pct_used,
  round(sum(least(usage, level)) - count(*) * level * (1 - $DISCOUNT), 2) AS saving,
  round(100 * (sum(least(usage, level)) - count(*) * level * (1 - $DISCOUNT)) / (SELECT sum(usage) FROM hourly), 1) AS pct_of_total
FROM hourly, q GROUP BY p, level ORDER BY p"
```

<!-- gate: output -->
```text
| commitment_at | per_hour | pct_used | saving  | pct_of_total |
|---------------|---------:|---------:|--------:|-------------:|
| p10           | 0.027    | 91.0     | 4.07    | 0.2          |
| p20           | 0.148    | 85.4     | 16.38   | 1.0          |
| p25           | 0.201    | 83.5     | 19.56   | 1.2          |
| p30           | 0.327    | 79.1     | 21.35   | 1.3          |
| p40           | 0.543    | 73.2     | 12.62   | 0.8          |
| p50           | 1.013    | 64.4     | -41.04  | -2.5         |
| p75           | 3.444    | 44.3     | -636.17 | -38.9        |
```

The best level in the table is p30, which saves $21.35, or 1.3% of on-demand
spend. p40 saves $12.62. p50 loses $41.04, and p75 loses $636.17. So commit to
the low part of a spiky series, not to its mean. The model has limits. It uses
one flat discount, although AWS applies a plan to the highest-savings usage
first. An hour's commitment cannot carry over, as the [Savings Plans
page][sp-applying] says. It covers only On Demand EC2 instance-hours, of every
operating system (the filter also matches Windows and RHEL lines), from a
sampled file. It is arithmetic, not a quote.

**Footprint (step 4i).** The client took 74.5 MiB, the file 8.8 MiB and the
database 8.5 MiB. A full read of the file peaked at 253 MiB resident in this
recording (an earlier recording on the same kind of runner gave 217 MiB, so
read it as a range). These are the runner's Linux numbers. Runs on a Mac, not recorded, gave a 128.7 MiB
client (the universal binary) and a peak of 247 MiB in one run and 242 MiB in
another. The script skips the memory
pressure read there, because only Linux has it.

### 5c. From the cluster to the bill

The bill records instances and fees. The cluster records Pods and namespaces.
Neither one gives the other.

**What the bill sees (step 4g).** The bill has two EKS lines: cluster usage at
0.10 per hour (72 rows), and extended support at 0.50 per hour (4 rows). The
[EKS pricing page][eks-pricing] gives $0.10 per cluster-hour, and $0.60 with
extended support, which is the standard fee plus $0.50.

<!-- gate: output -->
```text
|               line                | list_unit_price | unit  | n  | billed_cost |
|-----------------------------------|----------------:|-------|---:|------------:|
| Amazon EKS cluster usage          | 0.1             | Hours | 72 | 7.1         |
| Amazon EKS extended support usage | 0.5             | Hours | 4  | 2.0         |
```

None of the 53,025 EC2 rows has a tag that matches `eks`, `karpenter` or
`kubernetes.io`:

<!-- gate: output -->
```text
| rows_ | instance_rows | rows_naming_a_cluster |
|------:|--------------:|----------------------:|
| 53025 | 2716          | 0                     |
```

So the bill has instances and fees, and no Pod or namespace. Savings Plans do
not cover the EKS fee. They do cover the instances under it, as the [plan
types page][sp-types] says.

**What OpenCost sees (cited, not run).** The [OpenCost
specification][opencost-spec] gives the workload cost as max(request, usage)
of CPU, RAM and GPU. The idle cost is the asset cost minus the workload cost.
OpenCost's Cloud Costs read the AWS CUR through Athena ([OpenCost AWS
page][opencost-aws]). With CUR 2.0, `resource_tags` must be in the export.
Without it, OpenCost attributes no spend to Kubernetes beyond the AmazonEKS
lines. Neither page gives a procedure for reconciling OpenCost with the
invoice, and this chapter does not supply one.

**Where allocation and the bill disagree.**

1. Idle and shared cost. OpenCost spreads it by a rule you choose. The bill
   has one line per instance and no split.
2. Request against usage. OpenCost charges the larger of the two. The bill
   charges the instance, whatever its Pods request.
3. Amortized against billed cost. FOCUS defines `EffectiveCost` as amortized
   and says its total may not match the invoice. In this sample the gap
   (1,493.32 against 2,027.75) is not usable as an example, because
   `EffectiveCost` in this file looks rounded (step 4c). Check the column in
   your own export before reconciling.
4. Credits. AWS Credit rows sum to -1,196.45 billed (step 4c). An allocation
   that drops them will not match the invoice. The charge types are covered in
   the [cost guardrails chapter][c-14-06].
5. Untagged spend. 7.2% of AWS billed Usage has no tags (step 4e), so no tag
   rule can assign it. Tag activation is in the same chapter.
6. The control-plane fee. It has no Pod or namespace (step 4g), so a
   per-workload split has to assign it by rule.

FOCUS 1.3 added `Allocated*` columns for split cost allocation, and FOCUS 1.5
added `AllocatedServiceName`. A bill can then carry a provider's own split.
None of those columns is in the 1.0 sample. Per-tenant allocation with
OpenCost is in
[chapter 13.10](../13-grand-capstone-bookstore-platform/10-cost-opencost-per-tenant-finops.md).
This chapter does not repeat it.

### 5d. Quotas and API throttling (cited, not run)

No cloud account was used here. Each value is cited from the provider's page,
checked on 2026-12-21 and 2026-12-22, and none was seen in a cluster.

Three failures look alike from a Pod's side, and each has its own fix:

- A **quota** is a ceiling that stays until it is raised. EC2 reports
  `VcpuLimitExceeded`, `InstanceLimitExceeded` and, for Spot,
  `MaxSpotInstanceCountExceeded` ([EC2 errors][ec2-errors]). The EC2 errors
  page also lists `InsufficientFreeAddressesInSubnet`, which is not a quota
  but a subnet that has too few free private IP addresses. AKS reports `ManagedClusterCountExceedsQuotaLimit` when a subscription has
  too many clusters ([AKS limits][aks-quotas]). Compute Engine fails a request
  that passes a project's limit with a quota error "such as a `QUOTA_EXCEEDED`
  error" ([resource usage][gce-resource]).
- **Throttling** is a rate limit that clears with time, so the fix is backoff.
  EC2 reports `RequestLimitExceeded`, Route 53 reports `Throttling`, Azure
  Resource Manager returns HTTP 429 with `Retry-After`, and Compute Engine
  returns HTTP 403 with `rateLimitExceeded` ([Compute Engine rate
  quotas][gce-api-quota]).
- **Capacity** is neither. EC2 reports `InsufficientInstanceCapacity` when the
  request cannot be filled in that place now ([EC2 errors][ec2-errors];
  [Karpenter troubleshooting][karp-trouble]).

**Quotas.** "Not checked" marks a cell where no source was read. A cell that
says the page gives no value means the page was read and publishes none.

| Provider | Limit | Cited value |
|---|---|---|
| AWS | On-Demand vCPUs per Region, per family group | Standard default 5; Capacity Reservations count |
| AWS | Spot vCPUs per Region, per family group | Standard (A, C, D, H, I, M, R, T, Z) default 5; G and VT, P, F, Inf, DL, Trn and X default 0; all adjustable |
| AWS | ENIs and private IPv4 addresses per instance | Per type: c8i.large 3 x 20; c8i.16xlarge 16 x 64 (density is taught in [chapter 10.04](04-cloud-networking-and-load-balancing.md)) |
| AWS | EBS gp3 storage per Region | 50 TiB in most Regions, 300 TiB in some |
| AWS | EBS snapshots per Region | 100,000 |
| AWS | EKS clusters per Region | 100, adjustable |
| AWS | EKS managed node groups per cluster | 30, adjustable |
| AWS | EKS nodes per managed node group | 450, adjustable |
| GCP | CPUs, in-use IP addresses, SSD persistent disk | Per project and region; the page gives no default values |
| GKE | Nodes per Standard cluster | 65,000 |
| GKE | Zonal and regional clusters | 100 per zone; 100 per region |
| Azure | AKS nodes per cluster; per node pool | 5,000; 1,000 |
| Azure | AKS clusters per subscription per region | 100, 10 or 3, see below |
| Azure | vCPU quota and IP addresses, used by an upgrade | Values not checked |

The [EC2 quotas page][ec2-quotas] says instances that are pending, stopping,
stopped or hibernated do not count toward vCPU quotas, and that EC2 raises
quotas with use. The [Spot quotas page][spot-quotas] says Spot quotas are
counted in vCPUs, per AWS account per Region, for running Spot Instances and
pending Spot requests. It says EC2 adjusts them with usage. The Bookstore
stateless NodePool allows Spot, so its Spot nodes draw on that row, not on the
On-Demand one. The
[EKS service quotas page][eks-sq] gives no numbers and
sends the reader to the [General Reference][eks-gr], which gives the three EKS
rows. The AKS row is the default for new subscriptions: 100 for Enterprise
Agreement, 10 for pay-as-you-go and the other paid types the page lists, and 3
for Free Trial and Azure for Students, which cannot raise it. The other rows
come from the [ENI and IP page][eni-ip], the [EBS quotas
page][ebs-quotas], the [GKE quotas page][gke-quotas], the [Compute Engine
resource usage page][gce-resource] and the [AKS limits page][aks-quotas]. The
AKS page also says an upgrade temporarily uses extra IP addresses and vCPU
quota, and fails if there are too few.

**API throttling.** The AWS and Azure APIs below use token buckets. A call
takes a token, and an empty bucket returns the error until it refills.

| API | Scope (as the source words it) | Bucket | Refill | Error |
|---|---|---|---|---|
| EC2, non-mutating calls | per AWS account, per Region | 100 | 20 per second | RequestLimitExceeded |
| EC2, mutating calls | per AWS account, per Region | 50 | 5 per second | RequestLimitExceeded |
| EC2 CreateFleet, requests (derived) | per AWS account, per Region | 50 | 5 per second | RequestLimitExceeded |
| EC2 RunInstances, requests | per AWS account, per Region | 5 | 2 per second | RequestLimitExceeded |
| EC2 RunInstances, instances | per AWS account, per Region | 1,000 | 2 per second | RequestLimitExceeded |
| Route 53, requests | per account; one bucket for all actions, and a bucket for each action | 50 | 10 per second | Throttling, "Rate exceeded" |
| Route 53, changes | per AWS account, not per action | 1,500 (UPSERT counts 2) | 100 per second | Throttling |
| Azure Resource Manager, reads | per subscription, per service principal, per operation type, per region; tenant buckets too | 250 | 25 per second | HTTP 429, Retry-After |
| Azure Resource Manager, writes | same as reads | 200 | 10 per second | HTTP 429, Retry-After |
| AKS, PUT ManagedCluster | managed cluster, in each region | 20 | 1 per minute | HTTP 429, Throttled, Retry-After |

Scope decides who shares a bucket, and two controllers share one only if the
scope matches. Two controllers in one AWS account share the Route 53 buckets, and
two in one account and Region share the EC2 buckets. On Azure, the Resource Manager page
says a subscription also has global limits equal to 15 times the
per-service-principal limit, that tenant limits apply as well, and that the
limits "might be smaller for free or trial customers". The AKS page gives each
call its own scope: subscription, resource group, agent pool or managed
cluster, and says `ManagedClusters` and `AgentPools` are counted separately
for one cluster.

The `CreateFleet` row is not listed on the EC2 page. The page puts every
mutating action that is not in its resource-intensive or uncategorized lists
into the mutating bucket, 50 and 5, and `CreateFleet` is in neither list. Two
Google Cloud limits are per-minute quotas, not buckets: GKE API writes, 600 per
minute per project ([GKE quotas][gke-quotas]), and the Compute Engine rate
quotas, enforced per minute per project. Exceeding a Compute Engine rate quota
returns HTTP 403 with `rateLimitExceeded`. Its values were not checked.

The numbers come from the [EC2 throttling page][ec2-throttle], the [Route 53
page][r53-throttle], the [Azure Resource Manager page][arm-throttle], the [AKS
limits page][aks-quotas], the [GKE quotas page][gke-quotas] and the [Compute
Engine rate quota page][gce-api-quota].

Under dynamic throttling, the [EC2 throttling page][ec2-throttle] says the
`RunInstances` and `StartInstances` limits can rise when the Availability Zone
has spare launch capacity. The request bucket's refill rate can rise to 10
times its value, up to 20 requests per second. The instance bucket's can rise
to 10 times its value, up to 150 instances per second. It applies only when
every instance in the request is from the M, C or R families, and, for the
instance bucket, only to a request for 150 instances or fewer. The increase is
not guaranteed.
The [Route 53 page][r53-throttle] says the service "updated its API throttling
behavior" and raised the request limit. The [ExternalDNS AWS
tutorial][externaldns-aws] still says "5 API requests per second per account".
The two numbers disagree. This chapter cites the AWS page and notes the older
number.

**What a throttled controller shows.** The cloud's own error text is quoted
first. EC2 says "The maximum request rate permitted by the Amazon EC2 APIs has
been exceeded for your account". Route 53 returns HTTP 400 with the code
`Throttling` and the message "Rate exceeded". The [AKS limits page][aks-quotas]
says a throttled AKS call returns HTTP 429 and the `Throttled` code, with a
`Retry-After` header. The [`SubscriptionRequestsThrottled` page][aks-throttled]
shows a message ending "Please try again after '6' seconds."

For Karpenter, the source is the repository's
[`pkg/errors/errors.go`][karp-errors], read at tag v1.15.1 (the chart this
chapter pins) and again at v1.15.5, the latest release on 2026-12-22. The two
differ only in launch-template constants. Karpenter's `ToReasonMessage` turns a
launch error into a reason and a message, and `instance.go` puts that reason on
the error it returns for the NodeClaim. The pairs that matter here are:

| Error text contains | Reason | Message |
|---|---|---|
| `RequestLimitExceeded` | `RequestLimitExceeded` | Request limit exceeded |
| `VcpuLimitExceeded` | `VCPULimitExceeded` | An instance was requested that would exceed your VCPU quota |
| `MaxSpotInstanceCountExceeded` | `SpotQuotaExceeded` | A spot instance launch was requested but this would exceed your spot instance quota |
| `MaxFleetCountExceeded` | `FleetQuotaExceeded` | A fleet launch was requested but this would exceed your fleet request quota |
| `InsufficientFreeAddressesInSubnet` | `InsufficientFreeAddressesInSubnet` | There are not enough free IP addresses to launch an instance in this subnet |

The same file lists `InsufficientInstanceCapacity`, `MaxSpotInstanceCountExceeded`,
`VcpuLimitExceeded`, `InsufficientFreeAddressesInSubnet`, `MaxFleetCountExceeded`
and others in `unfulfillableCapacityErrorCodes`, commented "capacity is
temporarily unable to be launched". For an error in that set, `instance.go`
marks the instance type, zone and capacity type unavailable in Karpenter's
cache, so a later launch tries other offerings. `RequestLimitExceeded` is not
in the set. So Karpenter treats a quota error like a capacity shortage, and a
NodeClaim that fails over between instance types and zones can still be a quota
problem. Where `IsRateLimitedError` is used in v1.15.1, in the NodeClass
validation controller, a rate-limited EC2 call is requeued, and the dry-run
`CreateFleet` there runs with `NopRetryer` "to avoid aggressive retry when rate
limited". That is the code path read. What the controller writes to its log, or
how the launch path retries, was not read. For ExternalDNS no primary source
for its log line was read, so none is quoted.

**What triggers it in a cluster.**

- Node provisioning. Karpenter launches nodes with `CreateFleet`, and its
  controller batches those calls ([Karpenter troubleshooting][karp-trouble]
  names `CreateFleet`; the [batcher source][karp-createfleet] is in the
  repository). By the category rule above, a burst of nodes draws on the
  mutating bucket, 50 and 5 per second, per account per Region. Cluster
  Autoscaler resizes Auto Scaling groups, which launch the instances. The
  pages checked do not say which EC2 limits that path counts against, so the
  `RunInstances` rows are the limits of that call and are not claimed for it.
- ExternalDNS. Each sync calls Route 53. These flags control how often it syncs
  and how it batches and caches its work. The defaults are from the tutorial:
  `--interval` (1m), `--events` with `--min-event-sync-interval` (5s),
  `--aws-zones-cache-duration` (0), `--provider-cache-time` (0m),
  `--aws-batch-change-size` (1000) and `--aws-batch-change-interval` (1s).
- VPC CNI. [Chapter 10.04](04-cloud-networking-and-load-balancing.md) teaches
  IP density, Pod-IP exhaustion and prefix delegation. Here only the
  throttling side: the [EKS best practices][eks-ip-opt] say a `WARM_IP_TARGET`
  set too low "will cause additional calls to the EC2 API, and that might cause
  throttling". On large clusters they suggest `MINIMUM_IP_TARGET` with it.

The pages checked do not say how Cluster Autoscaler or ExternalDNS retries a
throttled call. For Karpenter, see the code path above.

**Triage.** Start from the Pod event in
[04.04 section 14](../04-scheduling/04-scheduler-configuration-and-scale-testing.md#14-autoscaling-triage).

1. Find the provider's error text, and sort it into quota, throttling or
   capacity. Each place below comes from a page cited in this section.
   - AWS quotas: the Service Quotas console, and
     `aws service-quotas list-aws-default-service-quotas --service-code eks`
     for the EKS defaults ([EKS service quotas][eks-sq]). For On-Demand vCPU
     use, the console, Trusted Advisor and CloudWatch alarms
     ([EC2 quotas][ec2-quotas]).
   - AWS throttling: the CloudWatch metrics for EC2 API requests, and the
     Service Quotas console for the API limits ([EC2 throttling][ec2-throttle],
     sections "Monitor API throttling" and "View your current API limits").
   - Azure: the Quotas page in the portal ([AKS limits][aks-quotas]). For
     throttling, the cluster's Diagnose and solve problems page, searching
     for Azure Resource Request Throttling ([AKS throttling
     page][aks-throttled]).
   - Google Cloud: the Quotas page in the console ([resource
     usage][gce-resource]).
2. A quota error (`VcpuLimitExceeded`, `InstanceLimitExceeded`,
   `MaxSpotInstanceCountExceeded`, `ManagedClusterCountExceedsQuotaLimit` or
   `QUOTA_EXCEEDED`) needs a quota increase. Backoff does not clear it. An
   `InsufficientFreeAddressesInSubnet` error is not a quota: the subnet has too
   few free addresses, and the fix is in the network (chapter 10.04). For
   Karpenter, the NodeClaim reasons `VCPULimitExceeded`, `SpotQuotaExceeded`,
   `FleetQuotaExceeded` and `InsufficientFreeAddressesInSubnet` name these
   errors.
3. A throttling error (`RequestLimitExceeded`, Route 53 `Throttling`, HTTP 429,
   `rateLimitExceeded`) clears with time. Reduce the calls: the ExternalDNS
   flags above, and `WARM_IP_TARGET`.
4. `InsufficientInstanceCapacity` means the instance types and zones the
   NodePool allows have no capacity now. Check the requirements in 04.04
   section 14. Karpenter files `VcpuLimitExceeded` and the Spot and fleet quota
   errors under unfulfillable capacity too, so a NodeClaim that fails over
   between instance types and zones can still be a quota problem: read the
   reason on the NodeClaim before widening the requirements.
5. After a quota raise or a change to the flags above, check the Pod event in
   04.04 section 14 again. If it stays, the cause was another one: go back to
   step 1.

[Chapter 10.10](10-cloud-foundations-accounts-access-and-addresses.md) covers
accounts, addresses and private paths.
[Chapter 10.11](11-gke-for-eks-engineers.md) covers GKE operations.
[Chapter 10.12](12-aks-for-eks-engineers.md) covers AKS.

**Cited, not run.** This section did not check:

- Real quota values of any account. They differ per account and rise with use.
- Throttling observed in a real controller, or the log line it writes.
- Azure and GCP disk or volume quotas, Azure and GCP network-interface and
  public-IP quotas, and the Cloud DNS and Azure DNS API limits that an
  ExternalDNS install would meet. Only Route 53 is covered for DNS updates.
- The Compute Engine rate quota values, and the GCP default quota values.
- The Azure error code for a vCPU quota, and Compute Engine's error text
  beyond `QUOTA_EXCEEDED`.
- How Karpenter's launch path retries `RequestLimitExceeded`, and what it logs.
  Only the error classification and the NodeClass validation requeue were read.
- OpenCost run against a real CUR.
- FOCUS 1.1 to 1.5 exports. No sample exists in the repository.
- How commitments are bought, and what a purchase does to the bill.

### 6. Checking the objects before the CRDs exist

```sh
# from the repo root (full-guide/), on a cluster without Karpenter installed:
kubectl apply --dry-run=client -f examples/bookstore/cloud/karpenter-nodepool.yaml
```

<!-- gate: output -->
```
resource mapping not found for name: "bookstore-stateless" namespace: "" from "examples/bookstore/cloud/karpenter-nodepool.yaml": no matches for kind "NodePool" in version "karpenter.sh/v1"
ensure CRDs are installed first
resource mapping not found for name: "bookstore-data" namespace: "" from "examples/bookstore/cloud/karpenter-nodepool.yaml": no matches for kind "NodePool" in version "karpenter.sh/v1"
ensure CRDs are installed first
resource mapping not found for name: "bookstore-default" namespace: "" from "examples/bookstore/cloud/karpenter-nodepool.yaml": no matches for kind "EC2NodeClass" in version "karpenter.k8s.aws/v1"
ensure CRDs are installed first
```

That output is from the lab cluster, which had no Karpenter CRDs. It is the
expected result, not a defect in the file. It is the same precedent as
[`51-gateway.yaml`](../examples/bookstore/raw-manifests/51-gateway.yaml),
[`83-keda-scaledobject.yaml`](../examples/bookstore/raw-manifests/83-keda-scaledobject.yaml),
[`70-kyverno-policy.yaml`](../examples/bookstore/raw-manifests/70-kyverno-policy.yaml),
[`18-postgres-snapshot.yaml`](../examples/bookstore/raw-manifests/18-postgres-snapshot.yaml),
the `argocd/` tree, and
[`operators/velero-backup.yaml`](../examples/bookstore/operators/velero-backup.yaml).
The file's header explains it.

The schema check needs the CRDs, and the lab could not install them: the
cluster's heavy-install lock was held by another run, and Karpenter is a heavy
install in this guide. So the objects were checked two other ways.

- **Offline, against the pinned chart.** `helm template` of
  `oci://public.ecr.aws/karpenter/karpenter-crd` at 1.15.1 yields the CRDs. The
  three objects were checked against their schemas for unknown fields, types,
  required fields and enums. The CEL rules were read by hand. The
  restricted-label rule exempts `karpenter.sh/capacity-type` by name, and every
  requirement has the values its operator needs.
- **Once the CRDs exist.** `kubectl apply --dry-run=server -f` on the file runs
  the same schema and the CEL rules inside the API server. Run it before the
  first real apply.

The controller needs no CRDs to render. Its rendered manifests passed a server
dry-run in a namespace labelled `restricted`, with no PodSecurity warning:

```sh
helm template karpenter oci://public.ecr.aws/karpenter/karpenter --version 1.15.1 \
  --namespace karpenter --set settings.clusterName=$CLUSTER_NAME \
  --set settings.interruptionQueue=$CLUSTER_NAME \
  --set "serviceAccount.annotations.eks\.amazonaws\.com/role-arn=arn:aws:iam::123456789012:role/KarpenterController" > rendered.yaml
kubectl apply --dry-run=server -n karpenter -f rendered.yaml
```

<!-- gate: output -->
```
poddisruptionbudget.policy/karpenter created (server dry run)
serviceaccount/karpenter created (server dry run)
clusterrole.rbac.authorization.k8s.io/karpenter-admin created (server dry run)
clusterrole.rbac.authorization.k8s.io/karpenter-core created (server dry run)
clusterrole.rbac.authorization.k8s.io/karpenter created (server dry run)
clusterrolebinding.rbac.authorization.k8s.io/karpenter-core created (server dry run)
clusterrolebinding.rbac.authorization.k8s.io/karpenter created (server dry run)
role.rbac.authorization.k8s.io/karpenter created (server dry run)
rolebinding.rbac.authorization.k8s.io/karpenter created (server dry run)
service/karpenter created (server dry run)
deployment.apps/karpenter created (server dry run)
# ...
```

The chart also has two objects in `kube-system`: a Role and a RoleBinding that
let Karpenter `get` the `kube-dns` Service, and nothing else there.
`kubectl` refuses them under a different `-n`, so read them in `rendered.yaml`
rather than dry-running them. The two refusals are omitted above.

> **Lineage note.** This is the node tier the [Part 06
> ch.04](../06-production-readiness/04-autoscaling.md) HPA/KEDA callouts and
> the [Part 06 ch.06](../06-production-readiness/06-capacity-and-cost.md)
> FinOps loop pointed at: a node autoscaler for the Pod growth, and spot for the
> fault-tolerant tiers. It deepens those callouts. Where it narrows one, the
> narrower statement wins: a PDB bounds voluntary disruption and does not hold
> a spot reclaim (section 4). The Bookstore
> manifests, `84-pdb.yaml`, and the scheduling layer are **unchanged**; spot
> is a Karpenter-config decision, not an app edit.

## How it works under the hood

- **Cluster Autoscaler: count, not shape.** CA watches for Pods unschedulable
  due to insufficient resources and, per node group, **increases the cloud
  ASG/MIG/VMSS desired count** within min/max ([ch.02](02-provisioning-and-iac.md));
  when a node's requested utilisation stays below
  `--scale-down-utilization-threshold` (**default 0.5**, that is 50% of allocatable) for
  `--scale-down-unneeded-time` (default 10 minutes) and its Pods can be evicted (eviction API →
  **PDBs honored**, [Part 06
  ch.05](../06-production-readiness/05-reliability-and-disruptions.md)), it
  scales the group down. It reacts to the **scheduler's** verdict ([Part 04
  ch.01](../04-scheduling/01-scheduler-and-nodes.md)); it never re-shapes
  nodes, only counts, so node *type* is a pre-commitment ([Part 06
  ch.04](../06-production-readiness/04-autoscaling.md)'s description, deepened).
- **Karpenter: shape *and* count, from the pending Pods backward.** Karpenter
  watches **`Pending` Pods directly**, computes a node that satisfies their
  *exact* aggregate requests + affinities/taints/topology, and **launches that
  instance** from a broad type set (the `NodePool.requirements` /
  `EC2NodeClass`), choosing a type from the ones the requirements allow.
  It then runs **consolidation**: if Pods can be repacked onto fewer/cheaper
  nodes, it cordons+drains the loser (eviction API → **PDBs + disruption
  budgets** honored) and removes/replaces it. The result is closer-to-optimal
  bin-packing with far less pre-planning than fixed groups; the [Part 06
  ch.04](../06-production-readiness/04-autoscaling.md) Karpenter callout,
  mechanised. `consolidationPolicy`/`budgets`/`expireAfter` (in the Bookstore
  file) bound how aggressive and how disruptive it is.
- **Why spot needs spread and graceful shutdown, and the data tier doesn't get
  spot.** Spot reclamation is an involuntary disruption, with a 2-minute
  notice on AWS. The Bookstore survives it on the stateless tiers because
  **spread** ([Part 04 ch.02](../04-scheduling/02-affinity-taints-topology.md))
  means no single node or AZ hosts a whole tier, and **`preStop` + grace**
  ([Part 01 ch.02](../01-core-workloads/02-health-and-lifecycle.md)) lets
  in-flight work finish in the notice window. **`84-pdb.yaml`**
  ([Part 06 ch.05](../06-production-readiness/05-reliability-and-disruptions.md))
  bounds voluntary disruption, and does not hold a reclaim. The data tier has
  **none of these guarantees against node loss**. Postgres is a singleton on a
  zonal disk ([ch.05](05-cloud-storage-and-data.md)), and a reclaimed Postgres
  node is an outage and a restore ([Part 08
  ch.02](../08-day-2-operations/02-backup-and-dr.md)). So it must run on the
  on-demand data pool, which Postgres requires (section 4). This is exactly
  the [Part 06 ch.06](../06-production-readiness/06-capacity-and-cost.md)
  "spot-ize the stateless, not the data" rule, made mechanical.
- **The cost equation, and why request-rightsizing comes first.** The cloud
  bill for compute ≈ Σ(node price × time), and the **node count is driven by
  Σ requests** ([Part 06 ch.06](../06-production-readiness/06-capacity-and-cost.md):
  the scheduler reserves requests; the autoscaler buys nodes for requests).
  So over-requested Pods inflate the node count *regardless* of the
  autoscaler, which is why the [Part 06
  ch.06](../06-production-readiness/06-capacity-and-cost.md) sequence is
  immutable: **right-size requests, then** add a node autoscaler, then spot,
  then consolidation/scale-to-zero, then committed-use discounts on the steady
  baseline. Cost-allocation tags + OpenCost/cloud tooling ([Part 06
  ch.06](../06-production-readiness/06-capacity-and-cost.md)) turn the
  Bookstore's requests-vs-usage gap into a per-workload dollar number an owner
  reduces. Committed-use (Reserved Instances / Savings Plans / CUDs) discounts
  the *predictable baseline* (Postgres + the HPA `minReplicas`); spot
  discounts the *elastic, fault-tolerant* part; they are complementary, not
  alternatives.
- **GKE Autopilot / NAP and AKS: the boundary shifts, the SLO doesn't.** GKE
  **NAP** is CA that also *creates and sizes* node pools (shape + count);
  **Autopilot** removes node management and bills general-purpose Pods per
  requested resource. Pods that request specific hardware (e.g. GPUs) are
  billed per node plus a node-management premium. The
  [ch.01](01-managed-kubernetes-model.md) responsibility boundary moves
  further to Google, but **the app SLO, PDBs, requests, and the FinOps loop
  stay yours**. AKS offers the cluster autoscaler and NAP, which installs
  Karpenter through the AKS Karpenter provider. The Pod-tier autoscaling (HPA/KEDA/VPA, [Part 06
  ch.04](../06-production-readiness/04-autoscaling.md)) is fully portable; the
  **node tier is provider-specific**, which is the headline of the
  portability section.
- **Portability: the precise line.** What is **byte-identical across
  EKS/GKE/AKS and kind**: the Kubernetes API objects (the Bookstore
  `raw-manifests/`), Helm charts, Kustomize overlays, GitOps repos ([Part
  07](../07-delivery/01-packaging-helm.md)), proven by the [Part 08
  ch.01](../08-day-2-operations/01-cluster-lifecycle.md) deprecated-API audit
  (only GA APIs). What is **deliberately per-cloud**: the LB controller +
  annotations ([ch.04](04-cloud-networking-and-load-balancing.md)), the
  identity mapping ([ch.03](03-cloud-identity.md)), the CSI driver +
  StorageClass `parameters` ([ch.05](05-cloud-storage-and-data.md)), the CNI
  specifics ([ch.04](04-cloud-networking-and-load-balancing.md)), and the node
  autoscaler (`EC2NodeClass` and the rest of Karpenter's AWS provider are
  AWS-only, AKS node auto-provisioning runs the Azure provider with an
  `AKSNodeClass`, and GKE has its own provisioner). Multi-cloud/hybrid
  strategy = keep the portable layer untouched and confine the non-portable
  layer to overlays/values/per-cluster add-ons: exactly the Kustomize/Helm
  structure Part 07 already gave the Bookstore. "Portable Kubernetes" is
  true *for the workload* and false *for the cloud plumbing*; conflating the
  two causes both the accidental-lock-in and the accidental-rewrite failures.

## Production notes

> **In production: every cluster needs a node autoscaler; HPA/KEDA without
> one strands Pods.** The Bookstore catalog HPA / payments-worker KEDA ([Part
> 06 ch.04](../06-production-readiness/04-autoscaling.md)) only deliver
> capacity if `Pending` Pods trigger nodes. Use **Karpenter** on EKS
> (right-sized JIT + consolidation + spot: the Bookstore file), **NAP/
> Autopilot** on GKE, **NAP** (or the **cluster autoscaler**) on AKS. Bound it
> (`limits` on Karpenter, ASG max, `--max-nodes` on GKE,
> `--max-cpu --max-memory` for NAP, namespace ResourceQuota; see [Part 06
> ch.04](../06-production-readiness/04-autoscaling.md)) so scaling can't
> exhaust the bill. The GKE commands are in section 3.

> **In production: spot the fault-tolerant tiers (spread + graceful),
> never the data tier.** Spot is up to 90% off on AWS, and it is safe for the
> Bookstore stateless tiers *because* of topology spread, replicas, and
> `preStop` grace ([Part 04 ch.02](../04-scheduling/02-affinity-taints-topology.md)
> / [Part 01 ch.02](../01-core-workloads/02-health-and-lifecycle.md)).
> `84-pdb.yaml` bounds voluntary disruption, and it does not hold a reclaim
> ([Part 06 ch.05](../06-production-readiness/05-reliability-and-disruptions.md)).
> Keep Postgres on the on-demand data pool, which its manifest must require
> (section 4). A reclaimed DB node on a zonal disk
> ([ch.05](05-cloud-storage-and-data.md)) is an outage + restore ([Part 08
> ch.02](../08-day-2-operations/02-backup-and-dr.md)). Handle interruption
> with a node-termination handler / Karpenter's native draining.

> **In production: requests first, then nodes, then spot, then commitments,
> in that order.** Cheap nodes running over-requested Pods are still wasted
> ([Part 06 ch.06](../06-production-readiness/06-capacity-and-cost.md)).
> Right-size from measured usage ([Part 06
> ch.06](../06-production-readiness/06-capacity-and-cost.md)), size the
> autoscaler to that, spot the stateless, consolidate + scale-to-zero (KEDA,
> [Part 06 ch.04](../06-production-readiness/04-autoscaling.md)), then cover
> the steady baseline with Reserved/Savings/CUD. Reversing the order optimises
> air.

> **In production: make cloud cost visible and owned per workload.** Tag
> nodes/resources by owner/team; use OpenCost ([Part 06
> ch.06](../06-production-readiness/06-capacity-and-cost.md)) or the cloud's
> split-cost/cost-allocation tooling so the Bookstore's spend (and its
> efficiency = usage ÷ request) is a number a team reduces, not a surprise on
> the invoice. Run the FinOps loop continuously; usage drifts every release.

> **In production: know exactly what is portable and isolate what is not.**
> The Bookstore manifests/Helm/Kustomize/GitOps are byte-identical across
> clouds ([Part 08 ch.01](../08-day-2-operations/01-cluster-lifecycle.md));
> never rewrite them "for the cloud". The LB/IAM/CSI/CNI/node-autoscaler layer
> *is* per-cloud ([ch.03](03-cloud-identity.md)–[ch.05](05-cloud-storage-and-data.md));
> confine it to overlays/values/per-cluster add-ons (the Part 07 structure).
> Multi-cloud is "one portable app, N thin cloud adapters", not "N forks".

> **In production: Autopilot/serverless-nodes trade control for less toil:
> the SLO stays yours.** GKE Autopilot / EKS Fargate remove node management
> and shift the [ch.01](01-managed-kubernetes-model.md) boundary further to
> the provider, but PDBs, requests, the app SLO, and the FinOps discipline are
> still yours. Choose it deliberately for hands-off operation; do not assume
> it makes reliability or cost someone else's problem.

## Quick Reference

```sh
# Install Karpenter (pinned Helm; never releases/latest/download/<PINNED>.yaml)
kubectl create namespace karpenter
kubectl label namespace karpenter pod-security.kubernetes.io/enforce=restricted pod-security.kubernetes.io/audit=restricted pod-security.kubernetes.io/warn=restricted
helm upgrade --install karpenter-crd oci://public.ecr.aws/karpenter/karpenter-crd \
  --version 1.15.1 -n karpenter
helm upgrade --install karpenter oci://public.ecr.aws/karpenter/karpenter \
  --version 1.15.1 -n karpenter \
  --set settings.clusterName=$CLUSTER_NAME ...           # IRSA SA (ch.03), no key
kubectl apply -f examples/bookstore/cloud/karpenter-nodepool.yaml   # AWS provider; set <RELEASE> first

# Watch the node tier react to the Part 06 ch.04 HPA/KEDA Pod growth
kubectl get nodeclaims -w                                  # Karpenter add/remove
kubectl get nodes -L karpenter.sh/capacity-type -L topology.kubernetes.io/zone
kubectl get pdb -n bookstore                               # 84-pdb.yaml bounds drains

# Cost levers (Part 06 ch.06 order): right-size -> autoscaler -> spot ->
#   consolidate/scale-to-zero -> committed-use -> allocate (OpenCost/cloud)

# Before the CRDs exist, a client dry-run reports no matches for the kinds
# (section 6). Once they exist, validate on the server:
kubectl apply --dry-run=server -f examples/bookstore/cloud/karpenter-nodepool.yaml
```

The FOCUS lab (section 5b) needs no cluster:

```sh
# Section 5b (steps 4a and 4b): a runner, no cluster. The variables are
# set at the top of examples/security-lab/labs/10-06-focus.sh.
curl -fsSL --proto '=https' --proto-redir '=https' -o "$ASSET" "https://github.com/duckdb/duckdb/releases/download/$DUCKDB_TAG/$ASSET"
echo "$ASSET_SHA  $ASSET" | $SHA256 -c -
curl -fsSL --proto '=https' --proto-redir '=https' -o focus.csv.gz "https://raw.githubusercontent.com/FinOps-Open-Cost-and-Usage-Spec/FOCUS-Sample-Data/$SAMPLE_COMMIT/FOCUS-1.0/$SAMPLE_FILE"
echo "$SAMPLE_SHA  focus.csv.gz" | $SHA256 -c -
# Load every column as text and read NULL as NULL, then cast only the
# columns used: read_csv(..., all_varchar=true, nullstr=['NULL', ''])
# Untagged share (step 4e): the share of BilledCost where Tags IS NULL.
# Break-even (step 4h): a commitment of L list-price dollars per hour pays
# only if the covered hours fill more than 1 - d of it (d = DISCOUNT).
```

Fragments of the two Karpenter objects, secure fields only (no `kind:`, so
these are not manifests; the complete objects are in
[`examples/bookstore/cloud/karpenter-nodepool.yaml`](../examples/bookstore/cloud/karpenter-nodepool.yaml)):

```yaml
spec:                                      # EC2NodeClass: the node template
  amiFamily: AL2023
  amiSelectorTerms:
    - alias: al2023@v<RELEASE>             # a reviewed release, never @latest
  role: "KarpenterNodeRole-<CLUSTER>"      # MINIMAL node role (ch.03)
  metadataOptions: { httpTokens: required, httpPutResponseHopLimit: 1 }  # ch.03
```

```yaml
spec:                                      # NodePool: the policy
  template:
    spec:
      nodeClassRef: { group: karpenter.k8s.aws, kind: EC2NodeClass, name: bookstore-default }
  disruption: { consolidationPolicy: WhenEmptyOrUnderutilized, budgets: [ { nodes: "10%" } ] }
  limits: { cpu: "200", memory: 200Gi }    # caps what the pool may provision
```

Cloud production-readiness checklist (each concern → its Part-10 chapter):

- [ ] Provider SLA vs your responsibility understood; control plane
      regional/multi-AZ ([ch.01](01-managed-kubernetes-model.md))
- [ ] Cluster from **versioned IaC**; teardown + orphan sweep; OIDC at create
      ([ch.02](02-provisioning-and-iac.md))
- [ ] **No static cloud key**: workload identity, scoped per-SA, metadata
      endpoint blocked ([ch.03](03-cloud-identity.md))
- [ ] Shared Ingress/Gateway (not N LBs); CNI **enforces** NetworkPolicy; VPC
      CIDRs planned ([ch.04](04-cloud-networking-and-load-balancing.md))
- [ ] Block SC `WaitForFirstConsumer`+`Retain`+encrypted; zonal-disk AZ-pin
      designed for; snapshot+Velero ([ch.05](05-cloud-storage-and-data.md) /
      [Part 08 ch.02](../08-day-2-operations/02-backup-and-dr.md))
- [ ] **Node autoscaler** (Karpenter/NAP/CA) bounded; **spot** the stateless
      (spread + grace); **right-size first**, then commitments; cost allocated
      ([ch.06](06-node-autoscaling-cost-multicloud.md) / [Part 06
      ch.06](../06-production-readiness/06-capacity-and-cost.md))
- [ ] Portable layer (manifests/Helm/Kustomize/GitOps) **unchanged**;
      non-portable layer isolated in overlays/values ([ch.06](06-node-autoscaling-cost-multicloud.md))

## Test your understanding

> Try each before opening the answer drawer. The act of trying is the exercise; the answer is the check.

1. **In one sentence each, distinguish Cluster Autoscaler from Karpenter.**
    <details><summary>Show answer</summary>

    Cluster Autoscaler scales pre-defined ASGs up or down based on unschedulable Pods and node utilization; it picks from the node shapes you declared. Karpenter dynamically provisions just-in-time, right-sized nodes by reading the requirements of unschedulable Pods (CPU, memory, GPU, arch, capacity-type) and choosing an instance type that fits from the ones its requirements allow, then consolidates underutilized nodes. CA is "bounded by your ASG choices"; Karpenter is "bounded by your NodePool requirements."

    </details>

2. **AWS reclaims a spot node that holds one of the three `catalog` Pods, and the catalog PDB is `minAvailable: 2` (from `84-pdb.yaml`). Does the PDB stop the reclaim? What keeps the catalog up, and what would a 2-second SIGTERM handler change?**
    <details><summary>Show answer</summary>

    No. A PDB bounds voluntary disruption, and it does not stop a node that is being terminated. A NodePool's `terminationGracePeriod` bypasses blocked PDBs, and Karpenter deletes the Pods before that period ends, even Pods a PDB would block. What keeps the catalog up is spread across nodes (one reclaim should take at most one of the three replicas), the `preStop` and graceful shutdown that let in-flight requests finish inside AWS's 2-minute notice, and clients that retry. With a 2-second handler that ignores the grace period, in-flight requests are cut off mid-flight. The fix is a handler that uses the window, not a stricter PDB.

    </details>

3. **You're spending $14,000/month on GPU nodes that show ~12% utilization. Walk through the cost-attack order before touching commitments (RIs/SP).**
    <details><summary>Show answer</summary>

    First, right-size requests: VPA-recommend the actual GPU memory and CPU each workload uses, drop oversized requests. Second, enable MIG or time-slicing where workloads are GPU-fractional. Third, move dev/notebook GPU work to spot with checkpointing. Fourth, scale-to-zero serving when idle (KServe Knative, see [Part 12 ch.06](../12-kubernetes-for-machine-learning/06-model-serving-and-inference.md)). Fifth, consolidation: a NodePool with `consolidationPolicy: WhenEmptyOrUnderutilized` repacks Pods onto fewer nodes. Only *then*, with the utilization curve in hand, commit to Savings Plans for the steady baseline, sized to the part of the curve that never drops. Committing before right-sizing locks in waste.

    </details>

4. **What is portable across EKS/GKE/AKS, and what is not?**
    <details><summary>Show answer</summary>

    Portable: the Kubernetes API itself (Deployments, Services, StatefulSets,
    PVCs by abstract StorageClass), Helm/Kustomize/GitOps tooling, RBAC,
    NetworkPolicy resources, Prometheus metrics names, Istio/Linkerd manifests,
    application code. Not portable: load-balancer Service annotations
    (ALB/NLB/GCLB/AGIC), CSI driver names (`ebs.csi.aws.com` vs
    `pd.csi.storage.gke.io`), CNI specifics (VPC CNI vs Calico vs Cilium), cloud
    IAM bindings (IRSA vs Workload Identity vs Federated Credential), node
    autoscaler (the Karpenter AWS provider is AWS-only; AKS runs Karpenter's
    Azure provider, and GKE has its own). The discipline: keep the portable layer
    in `base/`, isolate non-portable in `overlays/aws/` and `overlays/gcp/`.

    </details>

5. **Hands-on, on an EKS cluster with Karpenter installed: write a NodePool that allows `amd64` nodes of 4 to 16 vCPU, on spot or on-demand, with consolidation. Apply it and scale a 10-replica Deployment. Which instance types did Karpenter pick?**
    <details><summary>What you should see (illustrative, not captured)</summary>

    Bound the vCPU range with the `karpenter.k8s.aws/instance-cpu` label, using the `Gt` and `Lt` operators: a requirement with `Gt` and `values: ["3"]`, and another with `Lt` and `values: ["17"]`. Karpenter then chooses among the types the requirements allow. Which types appear depends on region, price and capacity at the time, so the answer is what `kubectl get nodeclaims` shows on your cluster, not a fixed list. After load drops, consolidation removes nodes that are underused or empty.

    </details>

6. **Security: the node provisioner's IAM role allows `iam:PassRole` on `Resource: "*"`, and a Pod in the Bookstore is compromised. What can the attacker reach, and which settings stop the escalation?**
    <details><summary>Show answer</summary>

    The compromised Pod cannot call AWS on its own. The Bookstore uses IRSA or Pod Identity with no static key, and the hop limit of 1 keeps a pod-network container off the node's metadata endpoint. The dangerous route is the controller's identity. If that identity can pass any role, an attacker who obtains the controller's credentials can launch an instance under a role with more power than the node role, then read that role's credentials from the new instance. Scope `iam:PassRole` to the one node role ARN, and keep the node role minimal. AWS advises against tag conditions on PassRole, because they are not reliable. The two settings in this chapter are that scoped `Resource`, and `httpPutResponseHopLimit: 1` with `httpTokens: required` on the EC2NodeClass.

    </details>

7. **Hands-on: the lab's commitment step (section 5b, step 4h) uses
   `DISCOUNT=0.30`, set at the top of `10-06-focus.sh`. Set it to 0.10 and
   rerun. Which commitment levels still save money?**
    <details><summary>Show answer (reasoned, not captured)</summary>

    A level saves money when its covered hours fill more than 1 - d of the
    commitment. With d = 0.10 that threshold is 90%. The `pct_used` column of
    step 4h does not depend on the discount, because it is only the share of
    the commitment that the usage fills. Its values are 91.0 at p10, 85.4 at
    p20, 83.5 at p25, 79.1 at p30, 73.2 at p40, 64.4 at p50 and 44.3 at p75.
    Only p10 clears 90%, so only p10 still saves money, and only a little. The
    others lose money. The dollar figures were not captured for DISCOUNT=0.10,
    so this answer is reasoned and was not run.

    </details>

8. **A log shows `RequestLimitExceeded` on EC2 calls. Another shows
   `VcpuLimitExceeded`. A third shows an HTTP 429 with `Retry-After`. Which
   one waits, which one needs a quota request, and which one needs backoff?**
    <details><summary>Show answer</summary>

    `VcpuLimitExceeded` needs a quota request. The account has reached its vCPU
    limit, and waiting does not clear it. The HTTP 429 with `Retry-After` is
    throttling, and it is the one that waits: the header says how long, so wait
    that long and retry. `RequestLimitExceeded` is throttling too. The EC2
    bucket is empty and the call succeeds once it refills, so retry with
    exponential backoff and jitter. The two throttling errors clear with time.
    The quota error does not.

    </details>

## Further reading

- **Rosso et al., _Production Kubernetes_, ch.13: Autoscaling** (the node
  tier in a production platform, autoscaler trade-offs, the requests-vs-usage
  cost gap) and **ch.12: Multitenancy** (quota/limits as the cost +
  isolation guardrail, the basis for the spend ceiling).
- **Ibryam & Huß, _Kubernetes Patterns_ 2e, ch.29: Elastic Scale** (Pod and
  cluster autoscaling as one elasticity pattern: the node tier under the Pod
  tier).
- Official: Karpenter <https://karpenter.sh/docs/>, the Kubernetes Cluster
  Autoscaler
  <https://github.com/kubernetes/autoscaler/tree/master/cluster-autoscaler>,
  GKE node auto-provisioning
  <https://docs.cloud.google.com/kubernetes-engine/docs/how-to/node-auto-provisioning>,
  AKS cluster autoscaler
  <https://learn.microsoft.com/en-us/azure/aks/cluster-autoscaler>, AKS Node
  Autoprovision
  <https://learn.microsoft.com/en-us/azure/aks/node-auto-provisioning>, and AWS
  cost-optimisation for Kubernetes (a 2019 post)
  <https://aws.amazon.com/blogs/containers/cost-optimization-for-kubernetes-on-aws/>.
- Cited, not run (checked 2026-10-31): Karpenter disruption
  <https://karpenter.sh/docs/concepts/disruption/>, Karpenter NodeClasses
  <https://karpenter.sh/docs/concepts/nodeclasses/>, Karpenter compatibility
  <https://karpenter.sh/docs/upgrading/compatibility/>, Karpenter instance
  labels <https://karpenter.sh/docs/reference/instance-types/>, Cluster
  Autoscaler FAQ
  <https://github.com/kubernetes/autoscaler/blob/master/cluster-autoscaler/FAQ.md>,
  EC2 Spot interruption notices
  <https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/spot-instance-termination-notices.html>,
  EC2 Spot pricing <https://aws.amazon.com/ec2/spot/pricing/>, Compute Savings
  Plans <https://aws.amazon.com/savingsplans/compute-pricing/>, IAM PassRole
  <https://docs.aws.amazon.com/IAM/latest/UserGuide/id_roles_use_passrole.html>,
  EC2 instance metadata options
  <https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/configuring-instance-metadata-options.html>,
  and Azure Spot VMs <https://learn.microsoft.com/en-us/azure/virtual-machines/spot-vms>.
- Cited, not run (checked 2026-12-12), for section 5a: the EKS best practices
  for the Cluster Autoscaler
  <https://docs.aws.amazon.com/eks/latest/best-practices/cas.html>, the
  Cluster Autoscaler 1.36.2 FAQ
  <https://github.com/kubernetes/autoscaler/blob/cluster-autoscaler-1.36.2/cluster-autoscaler/FAQ.md>,
  Karpenter scheduling <https://karpenter.sh/docs/concepts/scheduling/>, and
  Karpenter capacity buffers
  <https://karpenter.sh/docs/concepts/capacitybuffers/>.
- Checked 2026-12-12, for the providers: the Karpenter core repository and
  its list of provider implementations
  <https://github.com/kubernetes-sigs/karpenter>, its `kwok` provider
  <https://github.com/kubernetes-sigs/karpenter/tree/main/kwok>, the Azure
  provider <https://github.com/Azure/karpenter-provider-azure>, and the AKS
  page that says NAP deploys and manages Karpenter
  <https://learn.microsoft.com/en-us/azure/aks/node-auto-provisioning>.
- Cited, not run (checked 2026-11-04): Google Cloud Spot VMs
  <https://docs.cloud.google.com/compute/docs/instances/spot>, GKE Spot VMs
  <https://docs.cloud.google.com/kubernetes-engine/docs/concepts/spot-vms>,
  GKE pricing <https://docs.cloud.google.com/kubernetes-engine/pricing>, and
  the GKE cluster autoscaler
  <https://docs.cloud.google.com/kubernetes-engine/docs/how-to/cluster-autoscaler>.
- Run, checked 2026-12-21 and 2026-12-22 (section 5b): the [FOCUS-Sample-Data
  repository][focus-sample], its [license file][focus-license], the
  [FOCUS specification releases][focus-releases] and
  [changelog][focus-changelog], the [DuckDB installation page][duckdb-install]
  and the [DuckDB CSV page][duckdb-csv].
- Cited, not run, checked 2026-12-21 and 2026-12-22 (sections 5c and 5d): the
  [OpenCost specification][opencost-spec] and [OpenCost AWS page][opencost-aws];
  the AWS [Savings Plans applying][sp-applying] and [plan types][sp-types]
  pages; the [EKS pricing page][eks-pricing]; the AWS [EC2 On-Demand
  quotas][ec2-quotas], [Spot quotas][spot-quotas], [EC2 errors][ec2-errors], [EC2 API
  throttling][ec2-throttle], [ENIs and IP addresses][eni-ip], [EKS IP
  optimization][eks-ip-opt], [EBS service quotas][ebs-quotas], [Route 53
  throttling][r53-throttle] and [EKS service quotas][eks-sq] pages; the
  [ExternalDNS AWS tutorial][externaldns-aws], the [Karpenter
  troubleshooting page][karp-trouble] and Karpenter's [error
  classification][karp-errors] (v1.15.1 and v1.15.5); the Azure [Resource Manager
  limits][arm-throttle], [AKS quotas][aks-quotas] and
  [SubscriptionRequestsThrottled][aks-throttled] pages; and the GKE
  [quotas][gke-quotas], [Compute Engine API quotas][gce-api-quota] and
  [resource usage][gce-resource] pages.

[headroom-lab]: ../06-production-readiness/06-capacity-and-cost.md#6-headroom-for-fast-scale-up
[karp-core]: https://github.com/kubernetes-sigs/karpenter
[focus-sample]: https://github.com/FinOps-Open-Cost-and-Usage-Spec/FOCUS-Sample-Data
[focus-license]: https://github.com/FinOps-Open-Cost-and-Usage-Spec/FOCUS-Sample-Data/blob/main/license.md
[focus-releases]: https://github.com/FinOps-Open-Cost-and-Usage-Spec/FOCUS_Spec/releases
[focus-changelog]: https://github.com/FinOps-Open-Cost-and-Usage-Spec/FOCUS_Spec/blob/main/CHANGELOG.md
[focus-billed]: https://focus.finops.org/docs/specification/v1-0/columns/cost-and-usage/billed-cost/
[focus-effective]: https://focus.finops.org/docs/specification/v1-0/columns/cost-and-usage/effective-cost/
[focus-tags]: https://focus.finops.org/docs/specification/v1-0/columns/cost-and-usage/tags/
[duckdb-install]: https://duckdb.org/docs/2.0/installation.html
[duckdb-csv]: https://duckdb.org/docs/2.0/data/csv/overview.html
[opencost-spec]: https://opencost.io/docs/specification/
[opencost-aws]: https://opencost.io/docs/configuration/aws
[sp-applying]: https://docs.aws.amazon.com/savingsplans/latest/userguide/sp-applying.html
[sp-types]: https://docs.aws.amazon.com/savingsplans/latest/userguide/plan-types.html
[eks-pricing]: https://aws.amazon.com/eks/pricing/
[ec2-quotas]: https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/ec2-on-demand-instances.html
[ec2-errors]: https://docs.aws.amazon.com/ec2/latest/devguide/errors-overview.html
[ec2-throttle]: https://docs.aws.amazon.com/ec2/latest/devguide/ec2-api-throttling.html
[eni-ip]: https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/AvailableIpPerENI.html
[eks-ip-opt]: https://docs.aws.amazon.com/eks/latest/best-practices/ip-opt.html
[ebs-quotas]: https://docs.aws.amazon.com/general/latest/gr/ebs-service.html
[eks-sq]: https://docs.aws.amazon.com/eks/latest/userguide/service-quotas.html
[eks-gr]: https://docs.aws.amazon.com/general/latest/gr/eks.html
[karp-createfleet]: https://github.com/aws/karpenter-provider-aws/blob/main/pkg/batcher/createfleet.go
[karp-errors]: https://github.com/aws/karpenter-provider-aws/blob/v1.15.1/pkg/errors/errors.go
[spot-quotas]: https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/using-spot-limits.html
[c-14-06]: ../14-eks-in-production-a-to-z/06-cost-guardrails.md
[r53-throttle]: https://docs.aws.amazon.com/Route53/latest/DeveloperGuide/throttling-api-requests.html
[externaldns-aws]: https://kubernetes-sigs.github.io/external-dns/latest/docs/tutorials/aws/
[karp-trouble]: https://karpenter.sh/docs/troubleshooting/
[arm-throttle]: https://learn.microsoft.com/en-us/azure/azure-resource-manager/management/request-limits-and-throttling
[aks-quotas]: https://learn.microsoft.com/en-us/azure/aks/quotas-skus-regions
[aks-throttled]: https://learn.microsoft.com/en-us/troubleshoot/azure/azure-kubernetes/error-code-subscriptionrequeststhrottled
[gke-quotas]: https://docs.cloud.google.com/kubernetes-engine/quotas
[gce-api-quota]: https://docs.cloud.google.com/compute/api-quota
[gce-resource]: https://docs.cloud.google.com/compute/resource-usage
