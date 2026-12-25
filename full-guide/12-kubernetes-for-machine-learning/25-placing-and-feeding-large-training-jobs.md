# Placing and feeding large training jobs: topology-aware gangs and data

> A gang can be admitted by quota and still run on a slow link, or not run at
> all. This chapter places a training job by topology, feeds it from an object
> store with a check on every shard, and measures how long the GPU waits for
> data.

**Estimated time:** ~55 min read · ~20 min hands-on (the lab is scripted;
the runner job took 10 min 10 s)

**Prerequisites:**

- [12.03](03-batch-and-gang-scheduling.md): batch and gang scheduling
- [12.04](04-distributed-training.md): distributed training
- [12.12](12-gpu-fleet-operations.md): the torch CPU image, digest-pinned
- [12.16](16-sharing-a-gpu-fleet.md): Kueue cohorts and KWOK nodes
- [12.21](21-training-that-survives-failure.md): the image and checkpoint
  sizes that the data path has to keep up with
- [12.22][r22]: what each parallelism strategy shards and sends, and where MFU
  is defined
- [03.04](../03-config-and-storage/04-persistent-storage.md): persistent
  volumes, used here for the node-local cache
- [05.02](../05-security/02-pod-security.md): the baseline's fields and the
  `restricted` level

**You'll know after this:**

- explain why a gang needs a required or a preferred topology, and what each
  one asks of the scheduler
- write a Topology, a ResourceFlavor and a ClusterQueue that place a gang by
  rack or by block
- show a ValidatingAdmissionPolicy that refuses a required topology from a
  namespace nobody labelled
- say which node labels a tenant can and cannot write, and why
- say what a required topology costs, and what a preferred one gives up
- read a Workload's topology assignment and the reason a gang is left waiting
- say what Kueue's hot swap does when one node is lost, and what happens when
  no replacement fits
- read the time a GPU spends waiting for data, and say what a loader with no
  worker processes does to that number
- explain why a first epoch with a cache can be slower than one without, and
  how a hash on every shard catches a changed or torn cache file
- size a data path from the GPUs, the samples and the bytes per sample, and
  say which of the inputs have to be measured

<!-- tags: ml, training, topology, kueue, data-loading, object-storage -->

The lab is a stand-in, and every number in it has to be read that way. KWOK
nodes stand for GPU nodes, and their labels stand for the fabric: a block or
rack label says which GPUs share a fabric, and nothing else is measured. No
GPU runs and no step time is measured. Garage on kind stands for an object
store. The throughput figures show the method, which is to time each stage of
the data path and to compare them. They do not transfer to NVMe, to Lustre or
to WEKA, and you should not copy them into a sizing sheet for those systems.
The lab ran on a GitHub Actions runner and touched no cloud account. It pins
Kueue v0.21.1, the same release as 12.16 and 12.21. v0.21.2 was published on
2026-12-17 and was not run here ([Kueue releases][kueue-rel]).

## Why this exists

A training job asks for a set of GPUs, and the queue checks that the quota is
there. That check answers one question: is there budget for these GPUs? It
does not answer where they land. A job of four ranks, 16 GPUs, can be admitted
by quota and then placed across two blocks, so that its collectives cross the
slower links of the fleet on every step. [12.22][r22] says which parallelism
strategy sends which traffic over which link, and defines MFU, the model
FLOPs utilization. The same job can also wait with quota
in hand, because the free GPUs are spread across domains that cannot hold it.
Both failures are real, and neither one shows up as an error. The job is
either slow or pending.

The data side has the same shape. A GPU that waits for the next batch costs as
much as a GPU that computes, because the hour is billed either way. When the
loader cannot keep up, the GPUs sit idle and the job looks busy in every
dashboard that counts Pods. The symptom has a name and a set of causes of its
own. Guide [12.24](24-observing-training-and-gpu-efficiency.md) covers it in depth, and this
chapter gives you the placement and the integrity controls that the data path
needs first.

Security enters on both sides. A tenant who can ask for any placement can
fragment a shared fleet. A loader that trusts whatever bytes it finds in a
cache can train on poisoned or torn shards. A store that any namespace can
reach is a store that any namespace can read.

## Mental model

Two paths, and each one has a control point.

- **Placement.** Kueue reads a `Topology` object, which lists the node labels
  that describe the fleet from the highest level down. Each level is a label
  such as a block, then a rack, and the lowest level is the hostname. A
  ResourceFlavor points at the Topology, and a ClusterQueue uses the flavor. A
  PodSet then asks for a level with an annotation on the Pod template, either
  `kueue.x-k8s.io/podset-required-topology` or
  `kueue.x-k8s.io/podset-preferred-topology`.
- **Required and preferred.** A required level means every Pod of the PodSet
  must sit in one domain at that level, or the PodSet waits. A preferred level
  climbs one level at a time, and when the PodSet does not fit at the highest
  level it is admitted across more than one domain. Kueue reports the result in
  the Workload's topology assignment, so you can read where the gang landed.
- **Label values are not unique.** The same rack label can appear in two
  blocks, so a rack is only identified by its whole path of labels. The node
  labels are therefore placement input, and whoever can write them can move
  work.
- **The data path.** The object store holds shards. A cache volume on the node
  holds a copy of them. DataLoader workers read the cache and make batches. The
  GPU step consumes a batch. Each arrow can stall, so the time the GPU spends
  waiting for the next batch is the number to watch.
- **Integrity.** A manifest lists the SHA-256 of every shard, and the Job pins
  the digest of the manifest. A changed or torn shard is caught by its hash,
  and a Job pinned to the wrong manifest digest does not train at all.

## Threats and controls

The threats below belong to this path: placement, the labels that feed it, the
store and the cache. The cluster baseline is in
[05.02](../05-security/02-pod-security.md) and is not repeated here.

| Threat | Control this chapter teaches | Where it goes deeper |
|---|---|---|
| A tenant asks for a required topology and fragments the fleet | A ValidatingAdmissionPolicy that lets only a namespace labelled `ml.bookstore/topology-gangs=allowed` ask for a required topology (steps 6 and 11). Quota does not decide where a gang lands: in step 9 the queue had quota for the gang, and a required topology still left it waiting because no block held 16 free GPUs | [Kueue topology aware scheduling](https://kueue.sigs.k8s.io/docs/concepts/topology_aware_scheduling/) and [ValidatingAdmissionPolicy](https://kubernetes.io/docs/reference/access-authn-authz/validating-admission-policy/) |
| Node labels are placement input, and a node or tenant writes them | NodeRestriction stops a kubelet from setting `node-restriction.kubernetes.io/` and `node-role.kubernetes.io/` labels, so a compromised node cannot relabel itself into another group. The plugin governs labels under the `kubernetes.io/` and `k8s.io/` prefixes only, and it lets a kubelet set `topology.kubernetes.io/region` and `/zone`. A fabric label with another prefix, like the lab's `topology.example.com/block`, is outside it, so NodeRestriction does not fence the labels that drive placement by itself. Keep patch rights on Node objects out of tenant roles. For labels you manage yourself, such as a hand-written rack label, use a key under `node-restriction.kubernetes.io/`, which only administrators may set on a Node, so a compromised kubelet cannot rewrite it (not run here). Provider-written labels (EKS, GKE) come from the provider and not from a tenant | [NodeRestriction](https://kubernetes.io/docs/reference/access-authn-authz/admission-controllers/#noderestriction) and [05.01](../05-security/01-authn-authz-rbac.md) |
| The object store is reachable from other namespaces | A default-deny NetworkPolicy in the store's namespace, with one allow rule for the loaders (steps 15 and 16). Step 16 is a deliberate request from another namespace, and it is refused | [NetworkPolicy](https://kubernetes.io/docs/concepts/services-networking/network-policies/) |
| Shards or the cache are poisoned or torn | The Job pins the manifest digest, and every shard carries a SHA-256 that the loader checks. A flipped byte in a cached shard is caught on the next run (step 21). A Job pinned to the wrong digest refuses to train (step 22) | [Mountpoint for Amazon S3 semantics](https://github.com/awslabs/mountpoint-s3/blob/main/doc/SEMANTICS.md): no in-place edits, and caching relaxes read-after-write consistency |
| Credentials sit in a Pod | Credentials come from a Secret, and the loader Pod sets `automountServiceAccountToken: false`, so no API token is mounted into a process that only reads shards | [Secrets, 03.02](../03-config-and-storage/02-secrets.md) and the [baseline](../01-core-workloads/01-pods.md#baseline-service-account) |

## Diagrams

### Placement: required and preferred reach

The lab fleet is eight hosts with four GPUs each, in two blocks of two racks.
A solid edge is a required reach: the gang must fit in the domain it points
at. A dotted edge is a preferred reach, which may span more than one domain.

```mermaid
flowchart TD
  fleet["Fleet: 8 hosts, 4 GPUs each"]
  fleet --> blkA["Block A"]
  fleet --> blkB["Block B"]
  blkA --> rkA1["Rack A1"]
  blkA --> rkA2["Rack A2"]
  blkB --> rkB1["Rack B1"]
  blkB --> rkB2["Rack B2"]
  rkA1 --> hA11["host A1-1"]
  rkA1 --> hA12["host A1-2"]
  rkA2 --> hA21["host A2-1"]
  rkA2 --> hA22["host A2-2"]
  rkB1 --> hB11["host B1-1"]
  rkB1 --> hB12["host B1-2"]
  rkB2 --> hB21["host B2-1"]
  rkB2 --> hB22["host B2-2"]
  gang2["gang of 2 ranks"] -->|required: rack| rkA1
  gang4["gang of 4 ranks"] -->|required: block| blkA
  gang4p["gang of 4 ranks"] -.->|preferred: block, may span blocks| blkA
  gang4p -.-> blkB
  %% order: gang2 fleet
  %% order: gang4 fleet
  %% order: gang4p fleet
```

### The data path, with the wait measured

Each arrow is a stage that can stall. The GPU step reports the time it spends
waiting for the next batch, and that wait is the figure the lab compares across
runs.

```mermaid
flowchart LR
  os["Object store<br/>Garage, a stand-in"] -->|"8 MiB shards, SHA-256 each"| cache["Cache volume<br/>node-local PVC"]
  cache --> dl["DataLoader workers<br/>num_workers, prefetch"]
  dl -->|"batch of 64"| gpu["GPU step<br/>5 ms sleep in the lab"]
  gpu -.->|"wait for next batch: measured"| dl
```

## What the scheduler must know about the fabric

A gang of training ranks is only as fast as the links between its ranks. Two
ranks on one NVLink domain exchange gradients over a link that two ranks in
different blocks do not have. The scheduler cannot see that difference unless
the nodes say where they sit. Topology-aware placement therefore starts with
node labels. The scheduler reads them, arranges the nodes into a tree of
domains, and only then decides which nodes a gang may use.

**Levels are node labels, coarse to fine.** A topology is an ordered list of
levels, and each level names one node label. The coarsest level comes first
and the finest comes last. The lab in this chapter uses three:

- `topology.example.com/block`, one value per block;
- `topology.example.com/rack`, one value per rack;
- `kubernetes.io/hostname`, one value per node, always the last level.

The fake fleet has two blocks, `b1` and `b2`. Each block has two racks, and
both blocks use the rack values `r1` and `r2`. So the value `r1` appears in
two blocks. That is valid, because label values need not be globally unique.
A rack is identified by its block and its rack label together, which is the
path from the top of the tree. Kueue's documentation asks for exactly this:
every node carries labels that give its place in the hierarchy
([Kueue, Topology Aware Scheduling][tas-docs]).

**Hardware mapping (cited, not run).** The levels above are an abstraction.
The lab's fleet has no NVLink and no InfiniBand, so nothing here measures link
speed. On real hardware the labels should follow the physical domains. Two
numbers set the size of the bottom domain:

- Before GB200 NVL72, an NVLink domain was one baseboard: on an HGX H200
  baseboard, eight GPUs at 900 GB/s per GPU ([NVIDIA multi-node NVLink
  tuning guide][nvl-guide]).
- GB200 NVL72 puts 72 GPUs in one NVLink domain ([NVIDIA GB200 NVL72][nvl72]).

In the DGX H200 SuperPOD reference architecture, each group of 32 nodes (a
scalable unit) is rail-aligned. Traffic on one rail stays one hop from the
other 31 nodes of the unit, and traffic between nodes or between rails crosses
the spine layer ([DGX SuperPOD network fabrics][superpod]). Read the reference
architecture for your own hardware before you write a rack value on a node. A
wrong rack value gives a placement that looks local and is not.

**Label sources.** Each platform writes its own labels. The table lists the
ones this chapter cites. None of them says how much bandwidth a link has.

| Source | Label key | Notes |
|---|---|---|
| EKS | `topology.k8s.aws/network-node-layer-1` to `-4` | Written once, when the node registers |
| GKE | `cloud.google.com/gce-topology-block`, `-subblock`, `-host` | Kueue uses them as its levels on GKE |
| NVIDIA GPU Operator | `nvidia.com/gpu.clique` | Set by GPU Feature Discovery |
| NVIDIA Topograph | `fabric.topograph.run/tier-N` | Tier 0 is closest to the node |

EKS writes its layer labels only on supported accelerated and HPC instance
types. There are three layers on p5 and p4d, and four on p6-b200 and p6-b300.
The values are opaque and hashed per account. AWS calls placement best effort
([EKS topology labels][eks-topo]). Treat that as a placement hint, not a
guarantee.

GKE exposes the block, subblock and host labels, and Kueue uses them as its
levels there ([GKE topology-aware scheduling][gke-topo]). The
`nvidia.com/gpu.clique` label comes from the GPU Operator, not from Topograph.
Nodes that share a clique value can reach each other over multi-node NVLink.
Topograph writes the `fabric.topograph.run/tier-N` labels for the InfiniBand
switch levels, and `accelerator.topograph.run/domain` for NVLink domains
([Topograph labels][topograph]). The DRA driver's ComputeDomain, which manages
IMEX per clique, has its pointer in [12.12](12-gpu-fleet-operations.md) and is
not run here.

A label tells the scheduler that two nodes share a rack. It does not tell the
scheduler how fast the link between them is. A placement that is correct by
the labels can still cross a slow uplink. Measure the gang's step time before
you assume a placement is fast.

## Kueue Topology Aware Scheduling

Kueue's Topology Aware Scheduling (TAS) reads the levels above and places each
gang inside one domain at the level the job asks for. The feature gate
`TopologyAwareScheduling` was alpha in v0.9. It became beta, and on by
default, in v0.14 ([feature gate table][tas-gates]). The lab uses Kueue
v0.21.1 with chart 0.21.1, the release that 12.16 and 12.21 pin.

**The Topology object.** The API is `kueue.x-k8s.io/v1beta2`. A Topology is
cluster-scoped. It lists between 1 and 16 levels in `spec.levels[]`, each with
a `nodeLabel`. The highest level comes first. `kubernetes.io/hostname` may
appear only as the lowest level ([Topology API][topology-api]). Step 4 of the
lab reads the served versions of the CRD from the cluster and gets
`v1beta2`.

**Flavors and queues.** A ResourceFlavor points at its Topology with
`spec.topologyName`, and the ClusterQueue uses that flavor. Create the
Topology before the flavor that names it. If a flavor names a Topology that
does not exist, the ClusterQueue is inactive with reason `TopologyNotFound`
([setup guide][tas-setup]). If every flavor of a ClusterQueue has a
`topologyName`, PodSets with no annotation still use TAS, with unconstrained
placement. One flavor without it turns that off
([TAS concepts][tas-docs]).

The lab's Kueue configuration lists `batch/job` and `jobset.x-k8s.io/jobset`
as the integration frameworks, and sets `excludeResourcePrefixes` to `cpu` and
`memory`, so the queue meters only GPUs. The JobSet framework is the one the
gangs use ([Kueue, JobSet][tas-jobset]).

Step 5 creates a Topology of three levels, a flavor that points at it, and one
ClusterQueue with 64 GPUs of quota. The fleet has 32 fake GPUs: eight nodes at
four GPUs each. The queue has more quota than the hardware on purpose. So when
a gang waits, the cause is the topology and not the quota.

**Asking for a placement.** A PodSet asks for a placement with an annotation on
its Pod template. For a JobSet, the path is
`spec.replicatedJobs[].template.spec.template.metadata.annotations`
([Kueue, JobSet][tas-jobset]). The v0.21.1 constants carry the
`kueue.x-k8s.io/` prefix ([API types][topo-types]):

- `podset-required-topology`: every Pod of the PodSet sits in one domain at
  the level the value names.
- `podset-preferred-topology`: the levels are evaluated one by one, going up
  from the level the value names. If the PodSet cannot fit in a domain, the
  next level up is tried. At the top it may be admitted across several
  domains.
- `podset-unconstrained-topology`: TAS places the PodSet with no level.
- `podset-slice-required-topology`, `podset-slice-size` and
  `podset-slice-required-topology-constraints`: slice constraints.
- `podset-group-name`: grouping of PodSets.

The lab runs the first two. Slices, unconstrained placement, balanced
placement and topology spreading are not run.

Pod affinity and topology spread constraints ([04.02](../04-scheduling/02-affinity-taints-topology.md))
place one Pod at a time and have no all-or-nothing admission for a gang. TAS
decides for the whole PodSet at admission, which is what a gang needs.

The required form is the strict one. Use it when a split would hurt the
gang. The preferred form is the fallback. JobSet has its own annotation for
one-to-one placement of Jobs, `alpha.jobset.sigs.k8s.io/exclusive-topology`.
The key carries an `alpha.` prefix, and the JobSet concepts page does not
mention Kueue TAS ([JobSet concepts][jobset-concepts]).

**Reading the result.** Kueue records the placement on the Workload, at
`.status.admission.podSetAssignments[0].topologyAssignment`, which lists
`levels`, `slices` and `podCounts` ([setup guide][tas-setup]). When the lowest
level is the node, TAS finds a fixed assignment of Pods to nodes and injects a
`nodeSelector` so the Pods land on them ([TAS concepts][tas-docs]). In v0.21.1
the assignment is compressed: the gate `TASAssignmentsEncodingByHostnamePrefix`,
beta and on by default since v0.19, groups the assignments by reusable hostname
prefixes ([gate table][tas-gates]). Its `levels` holds only
`kubernetes.io/hostname`, and each domain gives a `prefix` and a list of
`roots`, the suffixes that follow the prefix. The lab's `placement` helper
prints each Pod with its node, block and rack, and `assignment` prints the
compressed form beside it, so you can check both at once.

**What the lab shows.** Step 7 places a gang of four ranks that requires one
block. Step 8 places a required rack gang and then a gang that prefers a rack
and cannot have one, so Kueue goes up a level and admits it in the other
block. A preferred level is a request. The required form would have left the
same gang waiting.

12.04 already names TAS in its table of Slurm terms and Kueue objects. This
chapter is where it runs. The Slurm row there is the one to read next to
[Other schedulers](#other-schedulers) below.

## A gang that waits

A topology-aware gang needs one domain with room for every rank. Before Kueue
places anything, it totals the free capacity of each domain. The calculation
counts the allocatable resources of nodes that are `Ready=True` and
schedulable, so a cordoned or NotReady node adds nothing, even if its GPUs are
idle. It then subtracts other admitted TAS workloads and non-TAS Pods, such as
those of DaemonSets ([capacity calculation][tas-docs]).

Step 9 is deliberate. The lab cordons one node in each block, which leaves 24
of the 32 fake GPUs free against a nominal quota of 64. Each block has 12 free
GPUs and the gang needs 16 in one block, so it waits. Its Workload shows
`quotaReserved: False/TopologyPlacementFailed`, and the message says the
topology "allows to fit only 3 out of 4 pod(s)". Nothing is wrong with the
queue or the gang. The fleet is fragmented.

That is the price of a required topology. It promises that every Pod shares
one domain, which is what keeps the ranks on one fabric, and it fragments the
free capacity. Step 10 asks for the same four ranks with a preferred block.
The gang is admitted at once, two ranks in each block, on the GPUs the required
gang could not use. Choose the constraint on purpose:

- A required topology buys locality. It costs queueing time when the free GPUs
  are split.
- A preferred topology buys admission. It costs locality, because the ranks
  may cross the block boundary.

Whether a waiting gang can borrow quota from another queue is a separate
question. [12.16](16-sharing-a-gpu-fleet.md) covers sharing a GPU fleet
between queues.

A required topology is also a request that the cluster should control. A
tenant who can ask for any placement can fragment a shared fleet, and quota
alone does not stop that, as step 9 shows. Step 6 installs a
ValidatingAdmissionPolicy that allows the required annotation only in a
namespace labelled `ml.bookstore/topology-gangs=allowed`. It checks that one
annotation key, and step 6 names the slice annotations as a gap it leaves
open. The label is the platform team's to grant. Step 11 is deliberate: a
probe JobSet from a namespace without the label asks for a required rack and
is refused, and the message names the label. By its CEL, a team that asks for a
preferred level is not refused by this policy. The lab did not run that case.

## A lost node: hot swap and eviction

A long gang will sooner or later lose a node. When the lowest level is the
node, TAS fixes each Pod to a node, so a failed node would strand the gang.
Kueue's hot swap tries to find a replacement for the failed node without
changing the rest of the assignment ([TAS concepts][tas-docs]). These gates
control the behaviour in v0.21.1 ([gate table][tas-gates]):

- `TASFailedNodeReplacement`: alpha in v0.12 (off), beta and on since v0.14.
- `TASFailedNodeReplacementFailFast` and `TASReplaceNodeOnPodTermination`:
  alpha in v0.13, beta and on since v0.14.
- `TASNodeReplacementDeferFailFastWhenUsefulInflightEvictions`: beta and on by
  default, new in v0.21. It can defer the fail-fast eviction, as set out below.
- `TASReplaceMultipleFailedNodes`: alpha since v0.20 and off. It allows up to
  eight unhealthy nodes per Workload, and a ninth distinct failure evicts.

A node counts as failed if it is missing from the cluster, or if its `Ready`
condition is not True and the workload's Pods on it are terminated or
terminating. A node with Pods still running is not failed, however long it has
been NotReady ([TAS concepts][tas-docs]). The docs state the limit plainly:
"Currently this works only for a single node failure at the time and in case
of multiple failures, the workload gets evicted." They add that a replacement
may be impossible when a workload covers a whole rack or block, and they
recommend the fail-fast mode or `waitForPodsReady.recoveryTimeout` so that a
workload does not wait for a replacement indefinitely. Fail-fast is on by
default in v0.21.1, so it was active in steps 12 and 13. With it on, a failed
replacement attempt evicts and requeues the workload, unless the deferral
below applies. With it off, Kueue keeps trying to find a replacement until one
fits or the workload is evicted ([TAS concepts][tas-docs]).

In v0.21 the eviction after a failed replacement can be deferred while
in-flight evictions might free a fit, but only when `waitForPodsReady` has a
positive `recoveryTimeout` (omitted, it defaults to `waitForPodsReady.timeout`)
and the gate above is on. The lab set no `waitForPodsReady`, so deferral did
not apply in steps 12 and 13. If you set `recoveryTimeout` as the docs
recommend, expect a different eviction timing from the one shown there.

Step 12 deletes one node under a gang of three ranks in a block of four. That
is the case hot swap is built for: one failure and one spare in the same
domain. Rank 0 moves to the spare, the other two ranks keep their Pods, and
the Workload stays admitted with an empty `evictions` list.

Step 13 deletes two more nodes, one of them the spare. That leaves one live
node in a block whose gang needs three, so no replacement fits, and with
fail-fast on the Workload is evicted and admitted again in the other block.
The step cannot separate its two causes: the block had no spare left, so the
eviction would happen with or without support for several failed nodes at once.
The limit of one failure at a time rests on the docs quoted above. The two
ranks on healthy nodes were stopped as well. On a real run the job restarts
from its last checkpoint and the steps since then are lost, and
[12.21](21-training-that-survives-failure.md) covers the restart path.

The `evictions` field is the record to read. A count of one with the reason
`NodeFailures` says the gang was moved as a whole, not that one rank failed.

## Other schedulers

The same placement problem has other schedulers with their own models. None
of them is run in this chapter, and each line below cites its own docs.

- Slurm: `topology/tree` places a job under the lowest switch that can hold
  it, and `topology/block` packs jobs into base blocks with a strict
  hierarchy. The switch hierarchy is described in `topology.conf`
  ([Slurm topology guide][slurm-topo]). Slurm's own row is in
  [12.04](04-distributed-training.md).
- Volcano: a `HyperNode` in `topology.volcano.sh/v1alpha1` describes the
  tiers, and a job sets `networkTopology` to `hard` or `soft`. The page gives
  no maturity level ([Volcano network topology][volcano-topo]).
- NVIDIA KAI Scheduler: a `Topology` in `kai.scheduler/v1alpha1`, with the
  `kai.scheduler/topology-required-placement` and
  `kai.scheduler/topology-preferred-placement` annotations on the workload
  ([KAI topology README][kai-topo]).

The trade-off in steps 9 and 10 is the same choice in each of these
schedulers: locality against admission.

## The starved loader

A GPU that waits for data is still paid for while it waits. The symptom is
GPUs sitting idle while the loader fetches the next batch. The lab reports it
as `gpu_idle_share`, the share of an epoch the training step spends waiting
for the next batch. It is `data_wait_s` divided by `wall_s` minus
`first_batch_s`: worker start-up and the first shard are left out, because
they are paid once and would hide the steady state. The metric names, and how
to read a whole run, belong to chapter [12.24](24-observing-training-and-gpu-efficiency.md).

The GPU step in this lab is a 5 ms sleep per batch of 64. It does no math. That
is deliberate. With compute taken out of the picture, every idle second is the
loader's, so the numbers are easy to read. Nothing here is a model, and each
figure is one recording on a shared GitHub Actions runner with one Garage
object store.

The baseline is a loader with no worker processes. The PyTorch 2.15 docs say
that `num_workers=0` is the default, that loading then runs in the main
process, and that "data loading may block computing". With `num_workers`
above 0, each worker process gets its own copy of the dataset object, so an
`IterableDataset` has to split its shards across the workers with
`torch.utils.data.get_worker_info()`, or the workers repeat each other's
batches ([PyTorch data loading, 2.15][pt-data]). Step 18 runs the baseline and
gets an idle share of 0.50: half of the epoch is spent waiting.

## Shards, workers and a cache

The dataset is 48 shards of 8 MiB, 384 MiB in all. Each shard holds 512
samples, and a sample is 4,096 `float32` values, which is 16 KiB. Step 17
writes the shards to the bucket together with a manifest that lists a SHA-256
for every shard, and prints the digest of the manifest. The Job pins that
digest, and the loader checks the manifest against the pin before it trains.
Pinning one digest keeps a single value in the Job. The per-shard hashes stay
in the manifest, which the pin protects.

Each loader worker takes every n-th shard. A shard is read from the cache
directory when it is there and its hash matches the manifest, and from the
bucket otherwise. Every shard is hashed on every read, from the cache as well.
The `Shards` class that does this is shown in step 14.

Four runs follow, all on the same 384 MiB. Each is one recording on one
runner:

| Step | Workers | Cache | Idle share | Read rate | From the bucket | From the cache |
|---|---|---|---|---|---|---|
| 18 | 0 | none | 0.50 | 97 MiB/s | 384 MiB | 0 |
| 19 | 2, prefetch 4 | none | 0.17 | 156 MiB/s | 384 MiB | 0 |
| 20, epoch 1 | 2, prefetch 4 | cold | 0.51 | 93 MiB/s | 384 MiB | 0 |
| 20, epoch 2 | 2, prefetch 4 | warm | 0.10 | 175 MiB/s | 0 | 384 MiB |

Two workers cut the idle share from 0.50 to 0.17. The loader still reads the
same 384 MiB from the bucket. Only the overlap changed: the prefetch is per
worker, so two workers with a prefetch of 4 keep up to 8 batches in flight
([PyTorch data loading, 2.15][pt-data]).

The cache is a PersistentVolumeClaim on the node, not an `emptyDir`. An
`emptyDir` survives a container restart but not a replaced Pod, and a Job whose
Pod is replaced would fetch every shard again. A PVC on the node outlives the
Pod, as long as the replacement lands on the same node. That caveat matters
for placement, and question 6 below returns to it.

The warm epoch reads nothing from the bucket and its idle share falls to 0.10.
Its 175 MiB/s is not the rate the cache can serve. The simulated GPU step paces
the epoch: 384 batches of 5 ms are 1.92 s of the 2.2 s wall time, so the
loader had little left to give. The 175 MiB/s shows that the cache keeps up
with that step. It is a floor on the cache's read rate, capped near 200 MiB/s
by the sleep. Only the cold epoch, with an idle share of 0.51, and the
checkpoint write rates are limited by the store.
The cold epoch is the surprise. It is slower than the same two-worker run with
no cache: 0.51 against 0.17 here. This is not a fluke of one recording. In the
three recordings that reached Part B, the cold epoch with the cache was slower
than the same epoch without it every time, and the idle shares were 0.29
against 0.20, 0.61 against 0.40 and 0.51 against 0.17. The likely cause is the
cost of writing each shard into the cache while reading it, but the lab did not
isolate it. Plan for the first epoch to be slower, and measure it on your own
storage before you decide a cache is worth it. The numbers vary from run to
run, so read the order, not the figures.

### Integrity of the cache

A cache is a second copy of the data, and a second copy can be changed. Step 21
flips one byte of one cached shard from another Pod. The next run hashes that
shard, finds that it does not match the manifest, logs the failure, fetches the
shard from the bucket again and counts it: `cache_hash_failures=1`. Only 8 MiB
come from the bucket, and the other 376 MiB come from the cache, which passed
its hashes. A bad copy is caught at read time, not after a run has trained on
it. The control sits in the loader, so it works for any cache volume the loader
mounts.

Step 22 is the other half of the pin. A Job pinned to a manifest digest of all
zeros reads the manifest, finds that its SHA-256 does not match the pin, and
refuses to train. The pin protects the manifest, and the manifest protects each
shard. Neither one proves that the digest you pinned is the right one. That
depends on how you copied it from the step 17 output.

The same hash check catches a torn shard, such as a half-written file. The
loader writes a new cache file under a temporary name and renames it into
place, so a reader sees a whole shard or none. Mountpoint for Amazon S3 is a
related case: it writes only new files, sequentially, with no in-place edits,
and its caching relaxes read-after-write consistency
([Mountpoint semantics][mp-sem]). A loader that checks its own hashes does not
depend on a mount's guarantees.

## Sizing the data path

Start with the arithmetic, not with a product. Demand on the data path is the
number of GPUs, times the samples each GPU reads per second, times the size of
one sample. The path must serve that demand, at the rate you measured on your
own data, with room to spare. The number of readers you need is the demand
divided by what one reader delivers.

Step 24 runs the sizing with the rates the lab measured. The inputs are
examples that the lab picks: 64 GPUs, 2,000 samples per second per GPU and
16 KiB per sample. Replace them with your own before you use the result. The
64 GPUs read 1.95 GiB/s. At the cold rate of 93 MiB/s, a rate the store
limits, one reader covers 2 GPUs and 22 readers cover all 64. The warm figure
of 175 MiB/s is a lower bound on what the cache can serve, because the 5 ms
step paces that epoch, so the 12 readers it gives are an upper bound and not a
measurement. Each reader is one client, so the reader count is the number of
clients the tier must serve.

### The checkpoint burst

Training writes checkpoints as well as reading shards. Step 23 writes a 128 MiB
object, reads it back, and checks the restored hash, first with one part in
flight and then with four. Reads rose from 313 to 437 MiB/s with four parts.
The write direction did not hold: in the recordings that reached this step,
going from one part to four changed writes from 203 to 176, from 133 to 212
and from 172 to 93 MiB/s, down in two and up in one. Only the read gain held,
in all three. The store is one small Garage, so this is one machine's
behaviour and not a rule for any other store. Garage itself is
covered in [08.06][c0806].

The write rate is the one that sets how long a checkpoint blocks training.
[12.21](21-training-that-survives-failure.md) owns the checkpoint sizes and
the calculator, and the Young and Daly interval for how often to write. Step
24 feeds 93 MiB/s into that calculator for a 980 GB training state. That is
the four-part write rate of the last recording, and the lowest of the three,
so the times below are a pessimistic case. One writer takes 10,049 s, which is
167.5 minutes. Sixty-four writers take 157 s, which is 2.6 minutes. The 980 GB
state is the lab's example size, and the 64-writer figure assumes that each
writer gets the whole 93 MiB/s, which one small Garage would not give. It
shows what parallel writers buy when the tier can serve them, and it does not
show that this one can.

## Choosing a tier

Pick the tier from the rate equation. For each candidate, write down its
per-client rate, the number of clients it needs, and whether the rate is one
you measured or one a document states. The table says what each option is. The
source column is where its facts come from. None of these options was run in
this lab, so every row is from the documentation linked. No FUSE driver was
installed. Mounting a FUSE file system needs `CAP_SYS_ADMIN`
([meta-fuse-csi-plugin README][fuse-cap]), and the Pod Security Standards do
not allow that capability even at the Baseline level, which the `restricted`
level of every namespace here includes ([Pod Security Standards][pss]). A CSI
driver can do the privileged mount on the node instead, but that driver would
have to be installed on the node, so the lab uses a PersistentVolumeClaim as
its node-local cache.

| Tier | What the documentation says | Source |
|---|---|---|
| Shared read-write file system | A volume that many Pods mount read-write at once (ReadWriteMany) | [12.04][c1204-data] |
| FSx for Lustre | 100 Gbps per client without EFA, 700 Gbps with EFA, 1,200 Gbps with EFA and GPUDirect Storage; one client to one object storage server is limited to 5 Gbps | [FSx for Lustre performance][fsx] |
| WEKA CSI plugin | Static and dynamic provisioning, ReadWriteMany; the plugin connects worker nodes to WEKA clients. An NFS transport (plugin 2.5.0 and later) is for cases where the client cannot be installed. Standalone Helm install is deprecated in favour of the WEKA Operator | [WEKA CSI plugin][weka] |
| Mountpoint for S3 | Read-optimised; writes only new files, sequentially, with no in-place edits | [Mountpoint semantics][mp-sem] |
| Mountpoint for S3 CSI driver | Static provisioning only: an existing bucket in a PV | [EKS S3 CSI driver][s3-csi] |
| GCS FUSE CSI driver | A sidecar in the Pod; file cache on Local SSD, Persistent Disk or RAM; semantics differ from POSIX | [GKE Cloud Storage FUSE CSI][gcsfuse] |
| JuiceFS CSI driver | Object storage plus a metadata engine; the client runs in a Mount Pod; the cache can be a host directory (`--cache-dir`), a PVC or a generic ephemeral volume (`cacheDirs`) | [JuiceFS cache guide][juicefs] |
| Alluxio | Operator-managed; FUSE through the CSI driver by default; a caching layer in front of object stores | [Alluxio FUSE API][alluxio] |
| Fluid | CNCF incubating; orchestrates caching engines such as Alluxio, JuiceFS and Vineyard | [CNCF, Fluid incubating][fluid] |
| Kubeflow Trainer data cache | Needs LeaderWorkerSet and Iceberg tables in S3 as the source; the page states no maturity | [Trainer data cache][kft-cache] |

Read each rate against the demand you worked out above. The FSx row shows why
the per-client number is not the whole story. A client can reach 100 Gbps or
more, yet the page also says that one client to one object storage server is
limited to 5 Gbps. That is about 596 MiB/s, so the headline per-client figure
does not hold when the data sits behind one server. If a tier needs a
component on every node, such as a node-level client (the WEKA client in its
default mode) or a FUSE sidecar, count it as part of the cost: you have to install it and keep it patched.

**A rule for choosing by job size.** This is judgement derived from the
step 24 arithmetic, not a measurement. Compare the demand, D / T, with three
things:

1. What one client of the tier delivers. If a bucket read or an object mount
   from one node already covers the demand per reader, add nothing to it.
2. How many clients read the same shards. Many readers on one dataset repeat
   every request on the store. A cache layer shared by the nodes, or a
   parallel file system, serves a shard that one client fetched to the
   others. When each rank reads its own slice, sharing buys little.
3. Whether the node-local cache can hold a node's share of the dataset. If it
   can, an object store with a node-local cache pays the cold epoch once per
   node. If it cannot, the cache keeps evicting what the next epoch needs, and
   the choice moves to a shared cache layer or a parallel file system.

The lab measured only the first and the third in their smallest form: one
reader against one small Garage, and a node-local volume that held the whole
dataset (steps 18 to 20). It did not measure how many clients on one dataset
change the answer, a dataset larger than the cache, or any tier in the table.
It gives no size threshold, and none of the cited pages gives one.

For the benchmark to read, use MLPerf Storage. It counts samples per second
only while the accelerators keep a required utilisation (AU), and the pages
give "Required AU" as 90 percent for UNet3D. It measures only the storage path
([NVIDIA's MLPerf Storage write-up][nvidia-mlperf] and [Azure's results
page][azure-mlperf]). That rule is the test: a tier that starves the GPUs
below the bar fails, however high its headline number is. The results on those
pages are vendor submissions to the Closed division, so read the rule and the
configuration, not just the figure.

Two other paths are separate choices. Serving weights are read on a different
schedule and have their own storage question, covered under
[model-weight storage in 03.06][c0306]. The object store in this lab is Garage,
which [08.06][c0806] covers. Pick the training data path by the rate it must
sustain, then check it against the MLPerf rule on your own hardware before you
commit to it.

## Hands-on: placing gangs on a fake fleet and feeding them

**Run it with its script.** The blocks below show what
[labs/12-25.sh](../examples/security-lab/labs/12-25.sh) runs, so do not paste
them one by one. From the root of the repository:
`bash full-guide/examples/security-lab/labs/12-25.sh`.

The lab runs the placement rules on eight fake nodes, and then the data path
on the same cluster. The nodes are KWOK objects, so no real GPU runs and no
container starts on them. Each fake node reports four GPUs and a place in the
fleet, a block and a rack. Kueue reads those labels and decides where a gang
may land. You will see a gang placed, a gang left waiting, a request refused
and a gang that survives a lost node. Part B then streams shards from an object
store through a DataLoader and times the wait.

The lab is scripted in [`12-25.sh`](../examples/security-lab/labs/12-25.sh),
and its transcript is
[`12-25.txt`](../examples/security-lab/evidence/12-25.txt). Every block of
captured output below is a line-for-line copy from that transcript, with gaps
marked `# ...`. Where a command is shown, it is the command the script ran. Run
it only against clusters you own: the script makes a kind cluster of its own
and deletes it on exit.

### Lab header

- **Tier:** A. Nothing reaches a cloud account, and nothing runs on a GPU.
- **Cluster:** a kind cluster of its own, `p12-25-tas`, with one control-plane
  node. The lab's cluster setting is `none`: the script makes the cluster
  itself. etcd runs with `unsafe-no-fsync` set, which makes etcd faster and
  gives up the durability a real control plane needs. The cluster is
  disposable. Never set that flag on a cluster whose data you need.
- **Script:** [`12-25.sh`](../examples/security-lab/labs/12-25.sh), 920 lines.
  Most of its length is the KWOK block copied from an earlier lab, the loader
  and Garage's manifests. It refuses to run against a remote Docker engine,
  when the cluster already exists, or when the kubectl context does not start
  with `kind-`.
- **Versions:**
  - kind v0.33.0, with the node image at Kubernetes v1.37.0
  - kubectl v1.37.2
  - Helm v3.22.1
  - KWOK v0.8.0
  - JobSet 0.13.1
  - Kueue 0.21.1. Kueue 0.21.2 was published on 2026-12-17 and was not run.
    The lab pins 0.21.1, the version 12.16 and 12.21 pin.
  - Garage v2.6.0
  - torch 2.15.0+cpu, 12.12's pin, with numpy 2.5.5 and boto3 1.45.6. torch
    2.16.0 appeared on 2026-12-17 and was not run.
- **Pins and checks:**
  - Every tool is downloaded at a pinned release and checked against its
    SHA-256, and a file that does not match stops the run.
  - The two Helm charts and the two KWOK files are checked against a pinned
    SHA-256 the same way.
  - Every third-party image is pinned by digest, and every Python wheel
    installs with `--require-hashes`.
  - Every namespace is labelled `restricted`, with no exception.
  - Every workload carries the baseline from
    [01.01](../01-core-workloads/01-pods.md#baseline).
- **Recorded on:** a GitHub Actions runner (Ubuntu 26.04.1, 4 vCPU, about
  16 GiB of memory). The run is
  [51075166761][run],
  the fourth recording. The cluster was ready in 42 seconds, the image was
  built and loaded in 68 seconds, and the runner job took 10 min 10 s. All 25
  steps ran, and the last line of the transcript reads `checks failed: 0`. The
  transcript header names a temporary commit of the lab branch.
- **Measured on that run:** the node container's memory peaked at 1,336 MiB,
  the loader's peak resident memory was 250 to 278 MiB, and the training image
  is 342,745,541 bytes ([step 25](#step-25-the-footprint-of-the-lab)).
- **Deliberate steps:** 9, 11, 16, 21 and 22. A step that shows a failure on
  purpose says so in its heading.
- **What did not work the first time:** this is the fourth recording.
  - Recording 1 failed at step 4. The namespace manifests had no `---` between
    them, so only the last namespace was created.
  - Recording 3 counted 376 of 384 MiB. Two workers updated a shared counter
    without a lock. The loader's counter now takes a lock.
  - A row-by-row Python loader was CPU-bound at about 160 MiB/s on a local
    engine, before any recording. It is not in the transcript. The loader in the
    transcript reads each shard whole.
  - Worker start-up had to be left out of the idle share. The first batch
    waits for worker start-up and the first shard, so the share starts after it.
  - In the three recordings that reached Part B, the numbers varied from run to
    run, but the cold epoch with the cache was slower than the same epoch
    without it every time. Read the order of the figures, not the figures.

The chapter shows in full every manifest the lab applies that teaches a
control or a placement: the kind cluster, the KWOK overlay, one namespace and
one node, the queues, the admission policy, the gang, Garage with its
NetworkPolicies, the loader Job, and the two probe Pods. A few pieces are
script-only, and the chapter says where each one comes up: the KWOK
configuration patch and the two pinned KWOK files, the namespace manifests of
the other five namespaces (the same object without the last label), the seven
other fake nodes, and the fetch and checksum helper. Each of those carries the
baseline the way the script writes it.

### Part A: placement

Part A is steps 1 to 13. Steps 1 to 6 set up the lab, and steps 7 to 13 place
gangs and then break the fleet.

#### Step 1: check the tools

The script downloads each tool at a pinned release and checks its SHA-256. The
transcript shows the first 16 hex digits of each digest. The two charts are
checked against their pin only, because their projects publish no checksum
file.

<!-- gate: output -->

```text
kind v0.33.0: sha256 aee6151561422756... matches the pin and the published file
kubectl v1.37.2: sha256 c04487523e7aa7d1... matches the pin and the published file
helm v3.22.1: sha256 896cf63684a42a72... matches the pin and the published file
Kueue chart 0.21.1: sha256 10041fa9d285d08f... matches the pin only
JobSet chart 0.13.1: sha256 976eeb2963e32f99... matches the pin only
```

Then the script prints the versions of the client tools:

```bash
kind version; kubectl version --client | head -1; helm version --short
```

<!-- gate: output -->

```text
kind v0.33.0 go1.26.7 linux/amd64
Client Version: v1.37.2
v3.22.1+gd6c1a0e
```

#### Step 2: create the cluster

The script writes a kind configuration with one control-plane node, the Pod
Security admission configuration of the guide's kind lab as the API server's
default, and the etcd flag from the header, and runs `kind create cluster`
with it. Pod Security `restricted` is therefore the default for a namespace
that carries no label, as in
[00.07](../00-foundations/07-local-cluster-setup.md). The script then checks
that the context starts with `kind-` before it writes anything. This is the
configuration, which the script writes to `kind.yaml` in its work directory.
`<work>` stands for that directory, where the script has copied the guide's
[Pod Security admission file](../examples/security-lab/kind/pod-security-admission.yaml).
The `unsafe-no-fsync` line is the one the lab header warns about:

```yaml
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
name: p12-25-tas
nodes:
  - role: control-plane
    image: kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5
    extraMounts:
      - hostPath: <work>/pod-security-admission.yaml
        containerPath: /etc/kubernetes/policies/pod-security-admission.yaml
        readOnly: true
    kubeadmConfigPatches:
      - |
        apiVersion: kubeadm.k8s.io/v1beta4
        kind: ClusterConfiguration
        etcd:
          local:
            extraArgs:
              # Lab cluster only: the disk may be slow and the cluster is disposable.
              - name: unsafe-no-fsync
                value: "true"
      - |
        apiVersion: kubeadm.k8s.io/v1beta4
        kind: ClusterConfiguration
        apiServer:
          extraArgs:
            - name: admission-control-config-file
              value: /etc/kubernetes/policies/pod-security-admission.yaml
          extraVolumes:
            - name: pod-security-config
              hostPath: /etc/kubernetes/policies
              mountPath: /etc/kubernetes/policies
              readOnly: true
              pathType: DirectoryOrCreate
```

<!-- gate: output -->

```text
kubectl context: kind-p12-25-tas
the cluster was ready after 42 seconds
```

#### Step 3: KWOK and eight fake nodes

KWOK (Kubernetes WithOut Kubelet) plays the kubelet for the fake nodes. The
script creates six namespaces, all `restricted`, and labels one of them as
allowed to ask for a required topology. The namespace of the team that submits
gangs looks like this. `p12-25-kueue`, `p12-25-jobset`, `p12-25-kwok`,
`p12-25-tenant` and `p12-25-data` are the same object without the last label:

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: p12-25-team
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/enforce-version: latest
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/audit-version: latest
    pod-security.kubernetes.io/warn: restricted
    pod-security.kubernetes.io/warn-version: latest
    ml.bookstore/topology-gangs: allowed # not a Pod Security label
```

The script applies the first six labels to every namespace and adds the last
one with `kubectl label ns p12-25-team ml.bookstore/topology-gangs=allowed`.
The KWOK controller runs in `p12-25-kwok`, under `restricted`: a Kustomize
overlay in the script gives it a non-root user, a config path outside `/root`,
a read-only root filesystem, no capabilities and its image by digest. This is
the overlay, which the script writes to `kustomization.yaml` and applies with
`kubectl apply -k`. Its `config-patch.yaml`, a KWOK configuration that manages
only nodes annotated `kwok.x-k8s.io/node=fake`, and the two pinned KWOK files
are in the script:

```yaml
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
namespace: p12-25-kwok
resources: [kwok.yaml]
images:
  - name: registry.k8s.io/kwok/kwok
    digest: sha256:6d25aa8fbdfe78845423160bf125b5513f9522e2770981f0945c2a250c2b26f0
patches:
  - path: config-patch.yaml
  - target: {kind: FlowSchema, name: kwok-controller}
    patch: |-
      - {op: replace, path: /spec/rules/0/subjects/0/serviceAccount/namespace, value: p12-25-kwok}
  - target: {kind: Deployment, name: kwok-controller}
    patch: |-
      - op: replace
        path: /spec/template/spec/containers/0/args
        value: ["--config=/etc/kwok/kwok.yaml", "--node-ip=$(POD_IP)"]
      - op: replace
        path: /spec/template/spec/containers/0/volumeMounts
        value: [{name: kwok-config, mountPath: /etc/kwok, readOnly: true}, {name: tmp, mountPath: /tmp}]
      - op: add
        path: /spec/template/spec/volumes/-
        value: {name: tmp, emptyDir: {}}
      - op: add
        path: /spec/template/spec/automountServiceAccountToken
        value: true
      - op: add
        path: /spec/template/spec/securityContext
        value: {runAsNonRoot: true, runAsUser: 65532, runAsGroup: 65532, seccompProfile: {type: RuntimeDefault}}
      - op: add
        path: /spec/template/spec/containers/0/securityContext
        value: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: [ALL]}}
      - op: add
        path: /spec/template/spec/containers/0/resources
        value: {requests: {cpu: 100m, memory: 256Mi}, limits: {memory: 768Mi}}
```

KWOK's
`stage-fast.yaml` marks every Pod that a Job owns as complete at once, so the
script deletes that one Stage, `pod-complete`, and the gangs keep running.

<!-- gate: output -->

```text
kwok.yaml v0.8.0: sha256 a4c16e6431e382dc... matches the pin only
stage-fast.yaml v0.8.0: sha256 2f28d95564ec4305... matches the pin only
deployment "kwok-controller" successfully rolled out
stage.kwok.x-k8s.io "pod-complete" deleted
```

Each fake node is one Node object. This is `kwok-b1-r1-n1`. The other seven
differ in the name, the hostname label, and the block and rack values: the
names run `kwok-b1-r1-n1`, `-b1-r1-n2`, `-b1-r2-n1`, `-b1-r2-n2`, and the same
four for block `b2`:

```yaml
apiVersion: v1
kind: Node
metadata:
  name: kwok-b1-r1-n1
  annotations:
    node.alpha.kubernetes.io/ttl: "0"
    kwok.x-k8s.io/node: fake
  labels:
    type: kwok
    group: gpu
    kubernetes.io/hostname: kwok-b1-r1-n1
    kubernetes.io/os: linux
    kubernetes.io/arch: amd64
    topology.example.com/block: b1
    topology.example.com/rack: r1
spec:
  taints:
    - key: kwok.x-k8s.io/node
      value: fake
      effect: NoSchedule
status:
  capacity:
    cpu: "32"
    memory: 128Gi
    pods: "110"
    nvidia.com/gpu: "4"
  allocatable:
    cpu: "32"
    memory: 128Gi
    pods: "110"
    nvidia.com/gpu: "4"
  nodeInfo:
    architecture: amd64
    operatingSystem: linux
    kubeletVersion: fake-v1.37.0
```

The taint keeps ordinary Pods off the fake nodes. The ResourceFlavor in step 5
carries the matching toleration. The script lists the nodes with their block
and rack, and then the GPUs each reports as allocatable:

```bash
kubectl get nodes -l type=kwok -L topology.example.com/block,topology.example.com/rack
kubectl get nodes -l type=kwok -o custom-columns=NAME:.metadata.name,GPUS:.status.allocatable.nvidia\\.com/gpu
```

<!-- gate: output -->

```text
NAME            STATUS   ROLES    AGE   VERSION        BLOCK   RACK
kwok-b1-r1-n1   Ready    <none>   0s    fake-v1.37.0   b1      r1
kwok-b1-r1-n2   Ready    <none>   0s    fake-v1.37.0   b1      r1
kwok-b1-r2-n1   Ready    <none>   0s    fake-v1.37.0   b1      r2
kwok-b1-r2-n2   Ready    <none>   0s    fake-v1.37.0   b1      r2
kwok-b2-r1-n1   Ready    <none>   0s    fake-v1.37.0   b2      r1
kwok-b2-r1-n2   Ready    <none>   0s    fake-v1.37.0   b2      r1
kwok-b2-r2-n1   Ready    <none>   0s    fake-v1.37.0   b2      r2
kwok-b2-r2-n2   Ready    <none>   0s    fake-v1.37.0   b2      r2
```

<!-- gate: output -->

```text
NAME            GPUS
kwok-b1-r1-n1   4
kwok-b1-r1-n2   4
kwok-b1-r2-n1   4
kwok-b1-r2-n2   4
kwok-b2-r1-n1   4
kwok-b2-r1-n2   4
kwok-b2-r2-n1   4
kwok-b2-r2-n2   4
```

Eight nodes with four GPUs each give 32 GPUs in the fleet. The queue in step 5
has a nominal quota of 64, more than the fleet holds. That is on purpose: the
queue has quota, and the fleet may still not fit a gang.

#### Step 4: JobSet and Kueue

The script installs JobSet and Kueue with Helm, each into its own `restricted`
namespace, from the charts it checked in step 1. The values files pin the
images by digest. Kueue's also replaces the manager configuration to name the
two integration frameworks and to leave `cpu` and `memory` out of the quota
accounting, because the fake Pods carry requests for them to satisfy the
baseline and the queue meters only GPUs:

```yaml
image:
  tag: "v0.13.1@sha256:f4cb85f3261bb141b94535e42a070f370459c6cd8ec07924705708bf7ca552aa"
```

```yaml
controllerManager:
  manager:
    image:
      tag: v0.21.1@sha256:2e8b74146b0fc77b12135413f6e7f081cf525c02cf72966bdb74d8b712cb21cb
managerConfig:
  controllerManagerConfigYaml: |-
    apiVersion: config.kueue.x-k8s.io/v1beta2
    kind: Configuration
    health: {healthProbeBindAddress: ":8081"}
    metrics: {bindAddress: ":8443"}
    webhook: {port: 9443}
    leaderElection: {leaderElect: true, resourceName: c1f6bfd2.kueue.x-k8s.io}
    integrations: {frameworks: ["batch/job", "jobset.x-k8s.io/jobset"]}
    resources: {excludeResourcePrefixes: ["cpu", "memory"]}
```

```bash
helm install jobset jobset-0.13.1.tgz -n p12-25-jobset --wait --timeout 5m -f jobset-values.yaml
helm install kueue kueue-0.21.1.tgz -n p12-25-kueue --wait --timeout 5m -f kueue-values.yaml
```

The charts' default security contexts passed `restricted` without an
exception: both controllers were admitted and are ready. The script then reads
the running image of each, and the served versions of the Topology CRD:

```bash
kubectl -n p12-25-jobset get pods -o custom-columns=NAME:.metadata.name,READY:.status.containerStatuses[0].ready,IMAGE:.spec.containers[0].image
kubectl -n p12-25-kueue get pods -o custom-columns=NAME:.metadata.name,READY:.status.containerStatuses[0].ready,IMAGE:.spec.containers[0].image
kubectl get crd topologies.kueue.x-k8s.io -o jsonpath='{.spec.versions[*].name}{"\n"}'
```

<!-- gate: output -->

```text
NAME                                 READY   IMAGE
jobset-controller-5d884d8cbb-5p2rq   true    registry.k8s.io/jobset/jobset:v0.13.1@sha256:f4cb85f3261bb141b94535e42a070f370459c6cd8ec07924705708bf7ca552aa
NAME                                        READY   IMAGE
kueue-controller-manager-699665775c-r66k2   true    registry.k8s.io/kueue/kueue:v0.21.1@sha256:2e8b74146b0fc77b12135413f6e7f081cf525c02cf72966bdb74d8b712cb21cb
v1beta2
```

#### Step 5: a Topology, a flavor and two queues

The fabric is a `Topology` with three levels: the block, the rack and the
node. A `ResourceFlavor` points at it, and carries the toleration for the fake
nodes' taint. One `ClusterQueue` holds 64 GPUs of quota, and a `LocalQueue`
named `gpu` in each of two namespaces gives a team a way in. The Topology comes
first in the file and in the cluster, so that the flavor can name it:

```yaml
apiVersion: kueue.x-k8s.io/v1beta2
kind: Topology
metadata:
  name: p12-25-fabric
spec:
  levels:
    - nodeLabel: topology.example.com/block
    - nodeLabel: topology.example.com/rack
    - nodeLabel: kubernetes.io/hostname
---
apiVersion: kueue.x-k8s.io/v1beta2
kind: ResourceFlavor
metadata:
  name: p12-25-gpu
spec:
  nodeLabels:
    type: kwok
    group: gpu
  tolerations:
    - key: kwok.x-k8s.io/node
      operator: Exists
      effect: NoSchedule
  topologyName: p12-25-fabric
---
apiVersion: kueue.x-k8s.io/v1beta2
kind: ClusterQueue
metadata:
  name: p12-25-fleet
spec:
  namespaceSelector: {}
  resourceGroups:
    - coveredResources: [nvidia.com/gpu]
      flavors:
        - name: p12-25-gpu
          resources:
            - name: nvidia.com/gpu
              nominalQuota: 64
---
apiVersion: kueue.x-k8s.io/v1beta2
kind: LocalQueue
metadata:
  name: gpu
  namespace: p12-25-team
spec:
  clusterQueue: p12-25-fleet
---
apiVersion: kueue.x-k8s.io/v1beta2
kind: LocalQueue
metadata:
  name: gpu
  namespace: p12-25-tenant
spec:
  clusterQueue: p12-25-fleet
```

The `namespaceSelector: {}` lets every namespace use the queue. The access
control in this lab is not the queue but the policy of step 6.

```bash
kubectl apply -f queues.yaml
```

<!-- gate: output -->

```text
topology.kueue.x-k8s.io/p12-25-fabric created
resourceflavor.kueue.x-k8s.io/p12-25-gpu created
clusterqueue.kueue.x-k8s.io/p12-25-fleet created
localqueue.kueue.x-k8s.io/gpu created
localqueue.kueue.x-k8s.io/gpu created
```

The two `LocalQueue` lines are the same name in two namespaces. Next, check
that the ClusterQueue is active:

```bash
kubectl get clusterqueue p12-25-fleet -o jsonpath='{range .status.conditions[*]}{.type}={.status} {.reason}{"\n"}{end}'
```

<!-- gate: output -->

```text
Active=True Ready
```

<!-- gate: output -->

```text
check: the ClusterQueue is active: ok
```

#### Step 6: a ValidatingAdmissionPolicy

The policy is the first control in this part. It admits the required-topology
annotation only in a namespace labelled `ml.bookstore/topology-gangs=allowed`.
A required topology fixes where a gang may run and fragments the fleet, so the
platform team decides which namespaces may ask for one. The CEL expression
looks the label up on the namespace object. By the CEL, a JobSet with no
annotation, or with only a preferred one, passes in an unlabelled namespace.
Step 11 does not show that case. The binding denies a request that fails:

```yaml
apiVersion: admissionregistration.k8s.io/v1
kind: ValidatingAdmissionPolicy
metadata:
  name: p12-25-required-topology
spec:
  failurePolicy: Fail
  matchConstraints:
    resourceRules:
      - apiGroups: ["jobset.x-k8s.io"]
        apiVersions: ["v1alpha2"]
        operations: ["CREATE", "UPDATE"]
        resources: ["jobsets"]
  variables:
    - name: allowed
      expression: >-
        has(namespaceObject.metadata.labels) && 'ml.bookstore/topology-gangs' in namespaceObject.metadata.labels &&
        namespaceObject.metadata.labels['ml.bookstore/topology-gangs'] == 'allowed'
  validations:
    - expression: >-
        variables.allowed || object.spec.replicatedJobs.all(r,
        !has(r.template.spec.template.metadata) || !has(r.template.spec.template.metadata.annotations) ||
        !('kueue.x-k8s.io/podset-required-topology' in r.template.spec.template.metadata.annotations))
      message: "a required topology fixes where a gang may run; ask the platform team to label the namespace ml.bookstore/topology-gangs=allowed"
      reason: Forbidden
---
apiVersion: admissionregistration.k8s.io/v1
kind: ValidatingAdmissionPolicyBinding
metadata:
  name: p12-25-required-topology
spec:
  policyName: p12-25-required-topology
  validationActions: ["Deny"]
```

`failurePolicy: Fail` means that a request is refused when the policy cannot be
evaluated, not let through. The policy covers JobSets only. A plain Job that
carries the annotation would not be checked by it, and the lab's Kueue
integrates `batch/job` as well, so a real fleet adds a rule for each framework
it enables.

The policy checks one annotation key, `podset-required-topology`, and
that leaves a known gap. Kueue v0.21.1 has slice annotations as well
(`kueue.x-k8s.io/podset-slice-required-topology` with
`kueue.x-k8s.io/podset-slice-size`), and its validation accepts them without
a required or preferred annotation
([Kueue validation code at v0.21.1][tas-validation]). A slice size equal to
the Pod count would then ask for a required placement in one domain, and the
policy above would not refuse it. That bypass was not run here. It is read
from the Kueue source and the TAS concepts page ([TAS concepts][tas-docs]).
To close it, add a check to the unlabelled-namespace branch that rejects every
annotation key that starts with `kueue.x-k8s.io/podset-slice-`.

```bash
kubectl apply -f policy.yaml
```

<!-- gate: output -->

```text
validatingadmissionpolicy.admissionregistration.k8s.io/p12-25-required-topology created
validatingadmissionpolicybinding.admissionregistration.k8s.io/p12-25-required-topology created
```

#### Step 7: a gang of four ranks in one block

A gang is a JobSet with one replicated Job, `ranks`, of four Pods. Each Pod
asks for four GPUs, so the gang asks for 16. The annotation on the Pod template
requires one block. The namespace `p12-25-team` carries the label of step 6,
so the policy lets the gang in. The Pods run the `pause` image, which never
starts under KWOK. They are a stand-in for ranks, not a training process.

```yaml
apiVersion: jobset.x-k8s.io/v1alpha2
kind: JobSet
metadata:
  name: g-block
  namespace: p12-25-team
  labels:
    kueue.x-k8s.io/queue-name: gpu
spec:
  replicatedJobs:
    - name: ranks
      replicas: 1
      template:
        spec:
          parallelism: 4
          completions: 4
          backoffLimit: 6
          template:
            metadata:
              annotations:
                kueue.x-k8s.io/podset-required-topology: topology.example.com/block
            spec:
              restartPolicy: Never
              automountServiceAccountToken: false
              securityContext:
                runAsNonRoot: true
                runAsUser: 65532
                runAsGroup: 65532
                seccompProfile:
                  type: RuntimeDefault
              containers:
                - name: rank
                  image: registry.k8s.io/pause@sha256:ee6521f290b2168b6e0935a181d4cff9be1ac3f505666ef0e3c98fae8199917a # 3.10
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
                      memory: 16Mi
                      nvidia.com/gpu: 4
                  volumeMounts:
                    - name: tmp
                      mountPath: /tmp
              volumes:
                - name: tmp
                  emptyDir: {}
```

Every gang in the lab is this manifest with other values. The script
generates all six from one function:

| JobSet | Namespace | Pods | Annotation | Level |
|---|---|---|---|---|
| `g-block` | `p12-25-team` | 4 | required | block |
| `g-rack` | `p12-25-team` | 2 | required | rack |
| `g-pref` | `p12-25-team` | 4 | preferred | rack |
| `g-spread` | `p12-25-team` | 4 | preferred | block |
| `g-swap` | `p12-25-team` | 3 | required | block |
| `probe-vap` | `p12-25-tenant` | 1 | required | rack |

```bash
kubectl apply -f g-block.yaml
```

<!-- gate: output -->

```text
jobset.jobset.x-k8s.io/g-block created
```

Five small helpers of the script read the result, and two variables hold the
node labels they use. `placement` lists each Pod with its node, block and
rack. `assignment` prints the topology assignment that Kueue wrote to the
Workload, and `wl_state` prints the Workload's state in one line of JSON:
whether it is admitted, the quota reservation and its reason, the eviction
reason, the unhealthy nodes and the eviction counts. `wl_msg` prints the
message of a `QuotaReserved` condition that is False, which step 9 reads.
`wl_of` finds the Workload that a JobSet owns. They are shown here because the
later steps call them:

```bash
BLK=topology.example.com/block RACK=topology.example.com/rack
wl_of() { kubectl -n "$1" get workload -o json | jq -r --arg n "$2" '[.items[] | select(any(.metadata.ownerReferences[]?; .name == $n))] | .[0].metadata.name // empty'; }
placement() {
  kubectl get nodes -o json >nodes.json
  kubectl -n "$1" get pods -l "jobset.sigs.k8s.io/jobset-name=$2" -o json | jq -r --slurpfile n nodes.json --arg b "$BLK" --arg r "$RACK" \
    '($n[0].items | map({(.metadata.name): .metadata.labels}) | add) as $L | .items[] | select(.metadata.deletionTimestamp == null) | [.metadata.name, (.spec.nodeName // "-"), ($L[.spec.nodeName][$b] // "-"), ($L[.spec.nodeName][$r] // "-"), .status.phase] | @tsv' | sort | column -t
}
assignment() { kubectl -n "$1" get workload "$(wl_of "$1" "$2")" -o jsonpath='{.status.admission.podSetAssignments[0].topologyAssignment}'; echo; }
wl_state() { kubectl -n "$1" get workload "$(wl_of "$1" "$2")" -o json | jq -c '{admitted: ([.status.conditions[]? | select(.type == "Admitted") | .status] | first), quotaReserved: ([.status.conditions[]? | select(.type == "QuotaReserved") | .status + "/" + .reason] | first), evicted: ([.status.conditions[]? | select(.type == "Evicted" and .status == "True") | .reason] | first), unhealthyNodes: [.status.unhealthyNodes[]?.name], evictions: [.status.schedulingStats.evictions[]? | {reason, count}]}'; }
wl_msg() { kubectl -n "$1" get workload "$(wl_of "$1" "$2")" -o json | jq -r '.status.conditions[]? | select(.type == "QuotaReserved" and .status == "False") | .message' | cut -c1-260; }
```

The script's step 7 runs the three helpers and one more query, which prints
each Pod's `nodeSelector`:

```bash
placement p12-25-team g-block
assignment p12-25-team g-block
wl_state p12-25-team g-block
kubectl -n p12-25-team get pods -l jobset.sigs.k8s.io/jobset-name=g-block -o jsonpath='{range .items[*]}{.metadata.name}{" nodeSelector="}{.spec.nodeSelector}{"\n"}{end}'
```

<!-- gate: output -->

```text
g-block-ranks-0-0-zgpht  kwok-b1-r1-n1  b1  r1  Running
g-block-ranks-0-1-8xlwt  kwok-b1-r1-n2  b1  r1  Running
g-block-ranks-0-2-cntpm  kwok-b1-r2-n1  b1  r2  Running
g-block-ranks-0-3-dbwhk  kwok-b1-r2-n2  b1  r2  Running
{"levels":["kubernetes.io/hostname"],"slices":[{"domainCount":4,"podCounts":{"universal":1},"valuesPerLevel":[{"individual":{"prefix":"kwok-b1-r","roots":["1-n1","1-n2","2-n1","2-n2"]}}]}]}
{"admitted":"True","quotaReserved":"True/QuotaReserved","evicted":null,"unhealthyNodes":[],"evictions":[]}
g-block-ranks-0-0-zgpht nodeSelector={"group":"gpu","kubernetes.io/hostname":"kwok-b1-r1-n1","type":"kwok"}
g-block-ranks-0-1-8xlwt nodeSelector={"group":"gpu","kubernetes.io/hostname":"kwok-b1-r1-n2","type":"kwok"}
g-block-ranks-0-2-cntpm nodeSelector={"group":"gpu","kubernetes.io/hostname":"kwok-b1-r2-n1","type":"kwok"}
g-block-ranks-0-3-dbwhk nodeSelector={"group":"gpu","kubernetes.io/hostname":"kwok-b1-r2-n2","type":"kwok"}
```

The topology assignment has one slice with four domains. Its `levels` list has
only `kubernetes.io/hostname`, the lowest level, so the assignment is written
down to the node: the `prefix` `kwok-b1-r` followed by each of the four
`roots` gives the four hostnames. The `nodeSelector` rows show the same
hostnames, which Kueue injected. All four Pods sit in block `b1`, ranks 0 and 1
on rack `r1` and ranks 2 and 3 on rack `r2`. The Workload is admitted with its
quota reserved.

<!-- gate: output -->

```text
check: four ranks in one block: ok
```

The script then deletes `g-block` and waits until its Pods and its Workload are
gone (`kubectl -n p12-25-team delete jobset g-block`, then check that no Pod
or Workload is left), so the nodes are free again. Step 8 relies on that.
Rack `r1` of `b1` is taken by `g-rack` only because `g-block` no longer holds
it, and step 9 applies `g-block.yaml` a second time. If you leave `g-block` in
place, the placements below will differ.

For the rules behind these fields, read the [Kueue topology page][tas-docs].
[12.03](03-batch-and-gang-scheduling.md) covers why a gang is admitted all at
once.

#### Step 8: a rack gang and a preferred rack

This step places two smaller gangs, `g-rack` and `g-pref`, from the manifest of
step 7 with the values in the table. The first is a gang of two ranks that must
sit in one rack. A rack holds two of these nodes, so two ranks fit.

```bash
kubectl apply -f g-rack.yaml
placement p12-25-team g-rack
```

<!-- gate: output -->

```text
jobset.jobset.x-k8s.io/g-rack created
```

<!-- gate: output -->

```text
g-rack-ranks-0-0-h86ws  kwok-b1-r1-n1  b1  r1  Running
g-rack-ranks-0-1-fdgk6  kwok-b1-r1-n2  b1  r1  Running
```

<!-- gate: output -->

```text
check: two ranks in one rack: ok
```

The second gang has four ranks and prefers one rack. A rack holds two nodes, so
four ranks cannot fit in one. Rack `r1` of block `b1` is also held by `g-rack`,
which is still running. Kueue evaluates the levels one by one, going up from
the rack, finds no rack that holds four, and admits the gang in the block that
has room:

```bash
kubectl apply -f g-pref.yaml
placement p12-25-team g-pref
```

<!-- gate: output -->

```text
jobset.jobset.x-k8s.io/g-pref created
```

<!-- gate: output -->

```text
g-pref-ranks-0-0-8zsj7  kwok-b2-r1-n1  b2  r1  Running
g-pref-ranks-0-1-vcdbw  kwok-b2-r1-n2  b2  r1  Running
g-pref-ranks-0-2-svsrt  kwok-b2-r2-n1  b2  r2  Running
g-pref-ranks-0-3-4f8z7  kwok-b2-r2-n2  b2  r2  Running
```

The gang is admitted in block `b2`, across its two racks. A preferred level is
a request, not a promise. Required and preferred differ in what happens when
the level cannot be met: a required gang waits, and a preferred gang moves up a
level. Step 9 shows the first case. The script deletes both gangs before it
goes on.

#### Step 9 (deliberate): a required gang waits

This step is deliberate. It cordons one node in each block:

```bash
kubectl cordon kwok-b1-r2-n2 kwok-b2-r2-n2
```

The fleet then has 24 free GPUs, which is more than the 16 the gang needs. But
no block has four free nodes, so the required gang cannot fit in one block. The
queue has quota, and the gang still waits. The script lists the cordoned nodes
and applies `g-block.yaml` again:

```bash
kubectl get nodes -l type=kwok --no-headers -o custom-columns=NAME:.metadata.name,UNSCHEDULABLE:.spec.unschedulable | grep true
kubectl apply -f g-block.yaml
```

<!-- gate: output -->

```text
kwok-b1-r2-n2   true
kwok-b2-r2-n2   true
jobset.jobset.x-k8s.io/g-block created
```

The Workload's state shows the refusal. Quota is not reserved, and the reason
is a placement failure. `wl_msg` prints the message of the `QuotaReserved`
condition, and the last query reads the ClusterQueue's reservation:

```bash
wl_state p12-25-team g-block
wl_msg p12-25-team g-block
kubectl get clusterqueue p12-25-fleet -o jsonpath='{.status.flavorsReservation[0].resources[0].total}{" GPUs reserved of "}{.spec.resourceGroups[0].flavors[0].resources[0].nominalQuota}{"\n"}'
```

<!-- gate: output -->

```text
{"admitted":"False","quotaReserved":"False/TopologyPlacementFailed","evicted":null,"unhealthyNodes":[],"evictions":[]}
couldn't assign flavors to pod set ranks: topology "p12-25-fabric" allows to fit only 3 out of 4 pod(s); all pods must fit in a single "topology.example.com/block" topology domain
0 GPUs reserved of 64
```

<!-- gate: output -->

```text
check: the required gang is not admitted: ok
```

Each block now has three schedulable nodes, so the message counts three of the
four Pods as fitting in one block. The ClusterQueue reserves none of its 64
GPUs. The required gang waits with quota available, and that is the rule
working. A required topology says the gang must fit in one block, and it does
not run in two.

#### Step 10: the same gang with a preferred block

The same four ranks now ask for a preferred block instead of a required one,
as `g-spread`. The preferred level cannot be met, so Kueue goes up a level and
admits the gang across both blocks. The script deletes `g-block` first, so the
two gangs do not compete.

```bash
kubectl apply -f g-spread.yaml
placement p12-25-team g-spread
```

<!-- gate: output -->

```text
jobset.jobset.x-k8s.io/g-spread created
```

<!-- gate: output -->

```text
g-spread-ranks-0-0-djr9c  kwok-b1-r1-n1  b1  r1  Running
g-spread-ranks-0-1-wc8g5  kwok-b1-r1-n2  b1  r1  Running
g-spread-ranks-0-2-mtpx6  kwok-b2-r1-n1  b2  r1  Running
g-spread-ranks-0-3-xpsxq  kwok-b2-r1-n2  b2  r1  Running
```

<!-- gate: output -->

```text
check: the preferred gang spans two blocks: ok
```

Compare this with step 7. Both gangs ask for four ranks. What changed is the
word of the annotation, required or preferred, and the free capacity: the
required gang waits, and the preferred gang is admitted across blocks. The
script then deletes `g-spread` and uncordons the two nodes.

#### Step 11 (deliberate): a namespace without the label is refused

This step is deliberate. It applies `probe-vap.yaml`, a JobSet of one Pod that
requires a rack, in `p12-25-tenant`. That namespace does not carry the label
`ml.bookstore/topology-gangs=allowed`, so the policy from step 6 refuses it.
Before this step the script waits until a server-side dry run of the same file
returns the policy's message, so the policy is in force.

```bash
kubectl apply -f probe-vap.yaml
```

<!-- gate: output -->

```text
Error from server (Forbidden): error when creating "probe-vap.yaml": jobsets.jobset.x-k8s.io "probe-vap" is forbidden: ValidatingAdmissionPolicy 'p12-25-required-topology' with binding 'p12-25-required-topology' denied request: a required topology fixes where a gang may run; ask the platform team to label the namespace ml.bookstore/topology-gangs=allowed
```

The refusal is the control working. The message names the label and the team
that grants it. A team cannot pin its gang to one block by writing an
annotation alone. This proves the policy refuses a required topology from an
unlabelled namespace. The lab did not apply a preferred-only gang from an
unlabelled namespace, so the permit side is read from the CEL, not shown.

#### Step 12: a lost node, and the gang keeps its place

This step loses one node under a running gang. `g-swap` is three ranks in a
block of four nodes, so one node is spare. It is the manifest of step 7 with
three Pods and a required block. The first call shows the gang before the
loss:

```bash
kubectl apply -f g-swap.yaml
placement p12-25-team g-swap
```

<!-- gate: output -->

```text
g-swap-ranks-0-0-zhtwc  kwok-b1-r1-n1  b1  r1  Running
g-swap-ranks-0-1-fqnl2  kwok-b1-r1-n2  b1  r1  Running
g-swap-ranks-0-2-cs6hv  kwok-b1-r2-n1  b1  r2  Running
```

Now the node under rank 0 is lost. The script deletes the Node object, which
is how Kueue sees a lost node: it is missing from the cluster, so it counts as
failed.

```bash
kubectl delete node kwok-b1-r1-n1   # a lost node, as Kueue sees it: the Node object is gone
```

<!-- gate: output -->

```text
node "kwok-b1-r1-n1" deleted
```

The script waits for three Pods on live nodes, and then reads the placement,
the Workload's state and the new assignment:

```bash
placement p12-25-team g-swap
wl_state p12-25-team g-swap
assignment p12-25-team g-swap
```

<!-- gate: output -->

```text
g-swap-ranks-0-0-lzx6p  kwok-b1-r2-n2  b1  r2  Running
g-swap-ranks-0-1-fqnl2  kwok-b1-r1-n2  b1  r1  Running
g-swap-ranks-0-2-cs6hv  kwok-b1-r2-n1  b1  r2  Running
{"admitted":"True","quotaReserved":"True/QuotaReserved","evicted":null,"unhealthyNodes":[],"evictions":[]}
{"levels":["kubernetes.io/hostname"],"slices":[{"domainCount":3,"podCounts":{"universal":1},"valuesPerLevel":[{"individual":{"prefix":"kwok-b1-r","roots":["1-n2","2-n1","2-n2"]}}]}]}
```

<!-- gate: output -->

```text
check: the gang runs on three live nodes of one block: ok
```

Rank 0 moved to the spare node, `kwok-b1-r2-n2`, under a new Pod name. Ranks 1
and 2 kept their Pods and their nodes, and the gang stayed in block `b1`. The
Workload stayed admitted, its `evictions` list is empty, and the assignment
now names three nodes without `kwok-b1-r1-n1`. Step 13 shows what happens when
the block has no node left to give.

#### Step 13: two more nodes are lost

This step loses two more nodes at once: the spare that now holds rank 0, and the
node under rank 1. That leaves one live node in block `b1`, which holds rank 2,
and the gang needs three, so `b1` has no replacement capacity. The gang is
evicted, and Kueue admits the whole gang again in the other block.

```bash
kubectl delete node kwok-b1-r2-n2 kwok-b1-r1-n2
```

<!-- gate: output -->

```text
node "kwok-b1-r2-n2" deleted
node "kwok-b1-r1-n2" deleted
```

```bash
placement p12-25-team g-swap
wl_state p12-25-team g-swap
```

<!-- gate: output -->

```text
g-swap-ranks-0-0-kcfk8  kwok-b2-r1-n1  b2  r1  Running
g-swap-ranks-0-1-zr9mg  kwok-b2-r1-n2  b2  r1  Running
g-swap-ranks-0-2-866ch  kwok-b2-r2-n1  b2  r2  Running
{"admitted":"True","quotaReserved":"True/QuotaReserved","evicted":null,"unhealthyNodes":[],"evictions":[{"reason":"NodeFailures","count":1}]}
```

The gang moved from block `b1` to block `b2` in one piece, under new Pod
names, and the Workload records one eviction with the reason `NodeFailures`.
This proves the eviction when no replacement fits, and the fresh admission in
the other block. It does not test the docs' limit of one failed node at a time,
because block `b1` had no spare left and the gang would have been evicted
either way (see [A lost node](#a-lost-node-hot-swap-and-eviction)). Fail-fast
ran at its default, and no `waitForPodsReady` was set, so deferral did not
apply.

### Part B: the data path

Part B is steps 14 to 25. The steps above place the gang, and these feed it.
Every number below comes from one small setup: one training image, one Garage
instance, one reader and one shared runner. The GPU step is a `sleep`, so the
idle share measures how long the loader keeps that step waiting, and nothing
more. The figures show the method, and they do not transfer to NVMe, Lustre or
WEKA.

#### Step 14: build the training image

The image starts from the digest-pinned Python base that
[12.12](12-gpu-fleet-operations.md) uses. Its packages come from three
requirement files, concatenated, and the build installs them with
`--require-hashes`, so pip refuses any wheel whose hash is not in the file. The
hash-pinned torch wheels come from
[`12-12-requirements.txt`][req12], numpy from [`12-21-requirements.txt`][req21],
and boto3 and its dependencies from [`12-25-requirements.txt`][req25]. That
last file pins boto3 1.45.6, botocore 1.45.6, s3transfer 0.19.5, jmespath
1.1.0, python-dateutil 4.0.0, urllib3 2.8.1 and tzdata 2026.6. The image runs as
user 65532, the same as the Pods that use it:

```dockerfile
# the index digest of python:3.12-slim
FROM python@sha256:5b5fe805d367f8f5a359ded6ab2652b7f9a206453ee6ee789c0045ba6ec15016
COPY requirements.txt /tmp/requirements.txt
RUN pip install --no-cache-dir --require-hashes --no-deps --index-url https://download.pytorch.org/whl/cpu --extra-index-url https://pypi.org/simple -r /tmp/requirements.txt \
 && python -c "import torch, numpy, boto3; print('torch', torch.__version__, 'numpy', numpy.__version__, 'boto3', boto3.__version__)"
COPY data.py /app/data.py
USER 65532:65532
```

The loader, `data.py`, has three commands: `gen` writes the shards, `bench`
streams them and times the wait, and `ckpt` writes and reads a checkpoint-sized
object. Its core is this dataset class, which is the whole integrity story of
the cache. Each worker takes every n-th shard through `get_worker_info()`. A
shard comes from the cache directory when it is there and its SHA-256 matches
the manifest, and from the bucket otherwise. A shard from the bucket is checked
too. A new cache file is written under a temporary name and renamed into place,
so no reader sees half a shard:

```python
class Shards(IterableDataset):
    """Each worker takes every n-th shard. A shard comes from the cache directory when it is there and its hash matches, else from S3."""
    def __init__(self, man, cache, cnt, batch):
        self.man, self.cache, self.cnt, self.batch = man, cache, cnt, batch
    def add(self, i, n):  # the counters are shared by the worker processes
        with self.cnt.get_lock(): self.cnt[i] += n
    def shard(self, c, key):
        want, path = self.man[key], self.cache and os.path.join(self.cache, key.replace("/", "_"))
        if path and os.path.exists(path):
            buf = open(path, "rb").read()
            if hashlib.sha256(buf).hexdigest() == want:
                self.add(1, len(buf)); return buf
            print(f"cache shard {os.path.basename(path)} FAILED its hash: fetching it again", flush=True)
            self.add(2, 1)
        buf = c.get_object(Bucket=BUCKET, Key=key)["Body"].read()
        if hashlib.sha256(buf).hexdigest() != want:
            raise SystemExit(f"{key}: the object store returned bytes that do not match the manifest")
        self.add(0, len(buf))
        if path:
            tmp = f"{path}.{os.getpid()}.tmp"
            open(tmp, "wb").write(buf); os.replace(tmp, path)
        return buf
    def __iter__(self):
        w = get_worker_info(); wid, n = (w.id, w.num_workers) if w else (0, 1)
        c = s3()
        for key in sorted(self.man)[wid::n]:
            arr = np.frombuffer(self.shard(c, key), dtype=np.float32).reshape(PER, DIM)
            for i in range(0, PER, self.batch):
                yield torch.from_numpy(arr[i:i + self.batch].copy())
```

The timing loop of `bench` measures the wait. It times each `next()` on the
loader, counts the first one separately, and sleeps for the step time, which
stands in for the GPU step:

```python
        wait = n = 0; first = None; t0 = time.time(); it = iter(dl)
        while True:
            t = time.time()
            try: x = next(it)
            except StopIteration: break
            dt = time.time() - t; n += len(x)
            if first is None: first = dt  # worker start-up and the first shard: not counted as waiting
            else: wait += dt
            time.sleep(a.step_ms / 1000)  # stands in for the GPU step
        wall = time.time() - t0
```

The idle share the lab prints is `wait / (wall - first)`. The rest of the file
is argument parsing and the `gen` and `ckpt` commands, and it lives in the
script. The build prints the torch line and the image size, and `kind load`
copies the image into the node, so the Jobs run it without a registry:

```bash
docker build --progress=plain -t "$IMG" img 2>&1 | grep -E 'torch 2\.|ERROR' | sed 's/^#[0-9]* [0-9.]* //'
docker image inspect "$IMG" --format '{{.Size}} bytes'
kind load docker-image "$IMG" --name "$CLUSTER" >/dev/null 2>&1; echo "kind load exit=$?"
```

<!-- gate: output -->

```text
torch 2.15.0+cpu numpy 2.5.5 boto3 1.45.6
342745541 bytes
kind load exit=0
```

The image was built and loaded in 68 seconds. This proves the pins resolve and
the image reaches the node. It does not prove that a rebuild on another machine
produces the same bytes.

#### Step 15: Garage as the object store

Garage v2.6.0 is the S3-compatible store. [08.06][c0806] owns Garage and pins
its image, and this step uses the same digest and flags, with the tag in a
comment. It runs as a Deployment of one replica in its own namespace,
`p12-25-data`. The S3 key pair and the RPC secret are generated at run time and
kept in Secrets, not in the manifest:

```bash
GKEY=GK$(openssl rand -hex 16); GSECRET=$(openssl rand -hex 32)
kubectl -n p12-25-data create secret generic s3-creds --from-literal=access="$GKEY" --from-literal=secret="$GSECRET"
kubectl -n p12-25-data create secret generic garage-rpc --from-literal=secret="$(openssl rand -hex 32)"
```

The manifest holds Garage's configuration, the Deployment, a Service, the 1 Gi
claim that the loaders use as their cache, and three NetworkPolicies. The first
denies all ingress and egress for every Pod of the namespace. The second lets
the loaders reach Garage on port 3900, and reach DNS. The third lets Garage
accept connections on 3900 only from the loaders. A loader is a Pod that
carries the label `ml.bookstore/role: loader`:

```yaml
apiVersion: v1
kind: ConfigMap
metadata:
  name: garage-config
  namespace: p12-25-data
data:
  garage.toml: |
    metadata_dir = "/tmp/meta"
    data_dir = "/tmp/data"
    db_engine = "sqlite"
    replication_factor = 1
    rpc_bind_addr = "0.0.0.0:3901"
    rpc_public_addr = "127.0.0.1:3901"
    [s3_api]
    s3_region = "garage"
    api_bind_addr = "0.0.0.0:3900"
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: garage
  namespace: p12-25-data
spec:
  replicas: 1
  strategy:
    type: Recreate
  selector:
    matchLabels:
      app: garage
  template:
    metadata:
      labels:
        app: garage
    spec:
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65532
        runAsGroup: 65532
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: garage
          image: dxflrs/garage:v2.6.0@sha256:4b5a318fc9fe2fbec5d3af590eeafe05d83492e6411266fa0b9e215c20264013 # v2.6.0
          command: ["/garage", "-c", "/etc/garage/garage.toml", "server", "--single-node", "--default-bucket"]
          env:
            - name: GARAGE_DEFAULT_BUCKET
              value: shards
            - name: GARAGE_DEFAULT_ACCESS_KEY
              valueFrom:
                secretKeyRef: {name: s3-creds, key: access}
            - name: GARAGE_DEFAULT_SECRET_KEY
              valueFrom:
                secretKeyRef: {name: s3-creds, key: secret}
            - name: GARAGE_RPC_SECRET
              valueFrom:
                secretKeyRef: {name: garage-rpc, key: secret}
          ports:
            - containerPort: 3900
              name: s3
          readinessProbe:
            tcpSocket:
              port: 3900
            periodSeconds: 3
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          resources:
            requests:
              cpu: 100m
              memory: 128Mi
            limits:
              memory: 256Mi
          volumeMounts:
            - name: tmp
              mountPath: /tmp
            - name: config
              mountPath: /etc/garage
              readOnly: true
      volumes:
        - name: tmp
          emptyDir:
            sizeLimit: 2Gi
        - name: config
          configMap:
            name: garage-config
---
apiVersion: v1
kind: Service
metadata:
  name: garage
  namespace: p12-25-data
spec:
  selector:
    app: garage
  ports:
    - name: s3
      port: 3900
      targetPort: s3
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny
  namespace: p12-25-data
spec:
  podSelector: {}
  policyTypes: [Ingress, Egress]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: loaders-to-garage
  namespace: p12-25-data
spec:
  podSelector:
    matchLabels:
      ml.bookstore/role: loader
  policyTypes: [Egress]
  egress:
    - to:
        - podSelector:
            matchLabels:
              app: garage
      ports:
        - protocol: TCP
          port: 3900
    - to:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: kube-system
          podSelector:
            matchLabels:
              k8s-app: kube-dns
      ports:
        - protocol: UDP
          port: 53
        - protocol: TCP
          port: 53
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: garage-from-loaders
  namespace: p12-25-data
spec:
  podSelector:
    matchLabels:
      app: garage
  policyTypes: [Ingress]
  ingress:
    - from:
        - podSelector:
            matchLabels:
              ml.bookstore/role: loader
      ports:
        - protocol: TCP
          port: 3900
---
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: p12-25-cache
  namespace: p12-25-data
spec:
  accessModes: [ReadWriteOnce]
  resources:
    requests:
      storage: 1Gi
```

Garage's data and metadata live in an `emptyDir` under `/tmp`, so the store is
as disposable as the cluster. The `Recreate` strategy keeps two Garage Pods
from sharing one volume during a rollout. The claim `p12-25-cache` has no
`storageClassName`, so it takes the cluster's default class, which on kind is
the local-path provisioner: a directory on the node.

```bash
kubectl apply -f garage.yaml
```

<!-- gate: output -->

```text
configmap/garage-config created
deployment.apps/garage created
service/garage created
networkpolicy.networking.k8s.io/default-deny created
networkpolicy.networking.k8s.io/loaders-to-garage created
networkpolicy.networking.k8s.io/garage-from-loaders created
persistentvolumeclaim/p12-25-cache created
```

The script waits for the rollout, and then reads the Pod, its image and the end
of its log:

```bash
kubectl -n p12-25-data get pods -o custom-columns=NAME:.metadata.name,READY:.status.containerStatuses[0].ready,IMAGE:.spec.containers[0].image
kubectl -n p12-25-data logs deploy/garage 2>&1 | tail -4 | cut -c1-160
```

<!-- gate: output -->

```text
NAME                      READY   IMAGE
garage-84786f8d75-95nn7   true    dxflrs/garage:v2.6.0@sha256:4b5a318fc9fe2fbec5d3af590eeafe05d83492e6411266fa0b9e215c20264013
2026-12-22T14:03:55.580823Z  INFO garage::server: Initializing S3 API server...
2026-12-22T14:03:55.580894Z  INFO garage_net::netapp: Listening on 0.0.0.0:3901
2026-12-22T14:03:55.581052Z  INFO garage_api_common::generic_server: S3 API server listening on http://0.0.0.0:3900
2026-12-22T14:03:55.582831Z  INFO garage_model::s3::lifecycle_worker: Lifecycle worker finished for 2026-12-22, objects expired
```

<!-- gate: output -->

```text
check: Garage is ready: ok
```

This proves the Pod is ready and the S3 port is open inside the namespace. It
does not prove that the data survives a restart, since Garage runs one replica
on one node with its data in an `emptyDir`.

#### Step 16 (deliberate): a Pod from another namespace is refused

This step is deliberate. A probe Pod in `p12-25-tenant` tries to reach Garage,
and the policies should refuse it. The probe logs the exit code of `nc`:

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: probe
  namespace: p12-25-tenant
spec:
  restartPolicy: Never
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 65532
    runAsGroup: 65532
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: probe
      image: busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662 # 1.36
      command: ["sh", "-c", "nc -z -w 3 garage.p12-25-data.svc 3900; echo nc-exit=$?"]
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
          memory: 32Mi
```

```bash
kubectl apply -f probe-net.yaml
kubectl -n p12-25-tenant logs probe
```

<!-- gate: output -->

```text
nc-exit=1

check: the other namespace cannot reach Garage: ok
```

`nc` exited 1, which is a failed connection. Exit 1 alone does not say why it
failed, because the same code would come from a name error as well as from a
dropped connection, and the lab ran no labelled positive-control Pod. Two
things point at the policy. The probe's namespace has no NetworkPolicy, so
nothing there blocks its DNS lookup or its egress. And the loader Jobs of step
17 reach Garage by the same name and port from the labelled namespace, so the
name resolves and the store is up. Network policies only allow, so
nothing here holds a deny rule. Garage's ingress is isolated by `default-deny`,
and the only allow rule, `garage-from-loaders`, matches loader Pods of the same
namespace, so a Pod from another namespace is allowed by no policy. This proves a Pod
in another namespace cannot reach Garage. It does not test a Pod in
`p12-25-data` that lacks the loader label, which the lab does not run.

#### Step 17: write 48 shards and pin the manifest

The first Job writes the shards. Every Job in this part has the shape of the
one below, and only its name and `args` differ, so it is shown in full once.
The Job runs the image from step 14 as a loader with the baseline. It carries
the loader label that the NetworkPolicies select, reads the key pair from the
Secret, and writes its scratch files to an `emptyDir` at `/tmp`, so the root
filesystem stays read-only. `fsGroup` is set because the cache steps mount a
volume that the Pod's group has to write:

```yaml
apiVersion: batch/v1
kind: Job
metadata:
  name: gen
  namespace: p12-25-data
spec:
  backoffLimit: 0
  template:
    metadata:
      labels:
        ml.bookstore/role: loader
    spec:
      restartPolicy: Never
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65532
        runAsGroup: 65532
        fsGroup: 65532
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: loader
          image: p12-25/data:dev
          command: ["python", "/app/data.py", "gen", "--shards", "48"]
          env:
            - name: HOME
              value: /tmp
            - name: PYTHONDONTWRITEBYTECODE
              value: "1"
            - name: OMP_NUM_THREADS
              value: "1"
            - name: S3_ENDPOINT
              value: http://garage.p12-25-data.svc:3900
            - name: BUCKET
              value: shards
            - name: AWS_ACCESS_KEY_ID
              valueFrom:
                secretKeyRef: {name: s3-creds, key: access}
            - name: AWS_SECRET_ACCESS_KEY
              valueFrom:
                secretKeyRef: {name: s3-creds, key: secret}
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          resources:
            requests:
              cpu: 500m
              memory: 512Mi
            limits:
              memory: 1Gi
          volumeMounts:
            - name: tmp
              mountPath: /tmp
      volumes:
        - name: tmp
          emptyDir: {}
```

The image is the one step 14 built, which the guide's own builds tag. Third
parties' images stay pinned by digest. The `gen` run writes 48 shards of 8 MiB
to the bucket and prints the SHA-256 of the manifest. Every later Job is pinned
to that digest:

```bash
kubectl apply -f job-gen.yaml   # python /app/data.py gen --shards 48
```

<!-- gate: output -->

```text
job.batch/gen created
wrote 48 shards of 8 MiB
manifest sha256 8b82173b4d073332e3c616d887c0e8de03c664a9d77648a89ee8ee6230b7b7aa
```

This proves the shards and their manifest exist in the bucket. It does not
prove that the manifest was checked against anything before it was pinned.

#### Step 18: the loader with no workers

Steps 18 to 23 use the Job above and change only its name and its command.
`MAN` stands for the digest that step 17 printed:

| Step | Job | Command arguments |
|---|---|---|
| 18 | `starved` | `bench --manifest-sha256 MAN --workers 0 --step-ms 5` |
| 19 | `workers` | `bench --manifest-sha256 MAN --workers 2 --prefetch 4 --step-ms 5` |
| 20 | `cache` | `bench --manifest-sha256 MAN --workers 2 --prefetch 4 --step-ms 5 --epochs 2 --cache /cache` |
| 21 | `verify` | `bench --manifest-sha256 MAN --workers 2 --prefetch 4 --step-ms 5 --epochs 1 --cache /cache` |
| 22 | `wrongmanifest` | `bench --manifest-sha256 0000000000000000000000000000000000000000000000000000000000000000 --step-ms 5` |
| 23 | `ckpt` | `ckpt --mib 128 --concurrency 1 4` |

The first run has no worker processes, so every shard is fetched and then
trained on, one after the other. The GPU step is a 5 ms sleep per batch of 64.

```bash
kubectl apply -f job-starved.yaml   # python /app/data.py bench --manifest-sha256 8b82173b4d073332e3c616d887c0e8de03c664a9d77648a89ee8ee6230b7b7aa --workers 0 --step-ms 5
```

<!-- gate: output -->

```text
job.batch/starved created
epoch=1 workers=0 cache=no wall_s=4.0 samples_per_s=6184 read_mib_s=97 from_s3_mib=384 from_cache_mib=0 first_batch_s=0.0 data_wait_s=2.0 gpu_idle_share=0.50 cache_hash_failures=0 peak_rss_mib=278
```

Half of the epoch is spent waiting. This proves a serial loader leaves the
simulated GPU idle for half the epoch. It does not measure a real GPU step,
because the step here is a sleep.

#### Step 19: two workers and a prefetch of 4

The same epoch with two worker processes and a prefetch of 4 batches each:

```bash
kubectl apply -f job-workers.yaml   # python /app/data.py bench --manifest-sha256 8b82173b4d073332e3c616d887c0e8de03c664a9d77648a89ee8ee6230b7b7aa --workers 2 --prefetch 4 --step-ms 5
```

<!-- gate: output -->

```text
job.batch/workers created
epoch=1 workers=2 cache=no wall_s=2.5 samples_per_s=9979 read_mib_s=156 from_s3_mib=384 from_cache_mib=0 first_batch_s=0.1 data_wait_s=0.4 gpu_idle_share=0.17 cache_hash_failures=0 peak_rss_mib=250
```

The idle share falls from 0.50 to 0.17, and the data wait from 2.0 s to 0.4 s.
This proves the workers hide most of the read time in this run. It does not
show how the result changes with more readers, since there is one runner and
one Garage.

#### Step 20: a node-local cache, cold then warm

Two epochs run against the PersistentVolumeClaim of step 15, mounted at
`/cache`. The first epoch is cold and reads from Garage. The second reads from
the cache. The Job is the manifest of step 17 with a different command, and two
additions, a mount and a volume. This fragment has no `kind:` and is not
applied by itself:

```yaml
          volumeMounts:
            - name: tmp
              mountPath: /tmp
            - name: cache
              mountPath: /cache
      volumes:
        - name: tmp
          emptyDir: {}
        - name: cache
          persistentVolumeClaim:
            claimName: p12-25-cache
```

```bash
kubectl apply -f job-cache.yaml   # python /app/data.py bench --manifest-sha256 8b82173b4d073332e3c616d887c0e8de03c664a9d77648a89ee8ee6230b7b7aa --workers 2 --prefetch 4 --step-ms 5 --epochs 2 --cache /cache
```

<!-- gate: output -->

```text
job.batch/cache created
epoch=1 workers=2 cache=yes wall_s=4.1 samples_per_s=5972 read_mib_s=93 from_s3_mib=384 from_cache_mib=0 first_batch_s=0.1 data_wait_s=2.1 gpu_idle_share=0.51 cache_hash_failures=0 peak_rss_mib=251
epoch=2 workers=2 cache=yes wall_s=2.2 samples_per_s=11183 read_mib_s=175 from_s3_mib=0 from_cache_mib=384 first_batch_s=0.0 data_wait_s=0.2 gpu_idle_share=0.10 cache_hash_failures=0 peak_rss_mib=251
```

The cold epoch ran at 93 MiB/s with an idle share of 0.51, against 156 MiB/s
and 0.17 for the same two-worker run with no cache in step 19. The first epoch
pays for the fill. The warm epoch read 0 MiB from the bucket and 384 MiB from
the cache, at 175 MiB/s, with an idle share of 0.10. This proves the cache
keeps up with the simulated step in the second epoch. It does not measure the
cache's own rate, because the 5 ms step bounds the epoch, and it does not show
a real node disk, because this is one kind node on one machine. Across the
loader runs of steps 18 to 21, the loader's peak resident memory was 250 to
278 MiB.

#### Step 21 (deliberate): a flipped byte in the cache

This step is deliberate. A Pod in the same namespace flips one byte of one
cached shard, and the next run reads the shard, checks its hash and fetches it
again from Garage. The tamper Pod mounts the same claim, and writes `X` over
the byte at offset 100 of one shard. It has no loader label, so the network
policies would block it from Garage, and it needs no network:

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: tamper
  namespace: p12-25-data
spec:
  restartPolicy: Never
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 65532
    runAsGroup: 65532
    fsGroup: 65532
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: tamper
      image: busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662 # 1.36
      command: ["sh", "-c", "printf X | dd of=/cache/train_shard-0003.bin bs=1 seek=100 conv=notrunc 2>&1; ls /cache | wc -l"]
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
          memory: 32Mi
      volumeMounts:
        - name: cache
          mountPath: /cache
  volumes:
    - name: cache
      persistentVolumeClaim:
        claimName: p12-25-cache
```

```bash
kubectl apply -f tamper.yaml
kubectl -n p12-25-data logs tamper | tail -2
```

<!-- gate: output -->

```text
1 bytes (1B) copied, 0.000029 seconds, 33.7KB/s
48
```

The 48 is the number of files in the cache. The script then runs the one-epoch
loader against the same cache:

```bash
kubectl apply -f job-verify.yaml   # python /app/data.py bench --manifest-sha256 8b82173b4d073332e3c616d887c0e8de03c664a9d77648a89ee8ee6230b7b7aa --workers 2 --prefetch 4 --step-ms 5 --epochs 1 --cache /cache
```

<!-- gate: output -->

```text
job.batch/verify created
cache shard train_shard-0003.bin FAILED its hash: fetching it again
epoch=1 workers=2 cache=yes wall_s=2.2 samples_per_s=11040 read_mib_s=172 from_s3_mib=8 from_cache_mib=376 first_batch_s=0.0 data_wait_s=0.2 gpu_idle_share=0.10 cache_hash_failures=1 peak_rss_mib=250
```

<!-- gate: output -->

```text
check: the bad cache shard was caught: ok
```

The loader logs the failure, fetches the one shard from the bucket again, and
counts it in `cache_hash_failures=1`. Only 8 MiB came from the bucket
(`from_s3_mib=8`), and the other 376 MiB came from the cache, which passed its
hashes. This proves one flipped byte is caught by its hash on the next read.
It does not prove that every flip elsewhere in the cache would be caught,
since the run flipped one byte in one shard.

#### Step 22 (deliberate): the wrong manifest digest

This step is deliberate. A Job pinned to a digest that does not match the
manifest refuses to train:

```bash
kubectl apply -f job-wrongmanifest.yaml   # python /app/data.py bench --manifest-sha256 0000000000000000000000000000000000000000000000000000000000000000 --step-ms 5
```

<!-- gate: output -->

```text
job.batch/wrongmanifest created
the manifest does not match the digest in the Job: refusing to train
```

This proves a loader will not train on a manifest that differs from the digest
it was pinned to. It does not prove that the pinned digest is the right one.
That depends on how the digest was copied from the step 17 output.

#### Step 23: a checkpoint-sized write and read

A 128 MiB object is written and read back, first with one part in flight and
then with four. The loader hashes the file before the upload and after the
download:

```bash
kubectl apply -f job-ckpt.yaml   # python /app/data.py ckpt --mib 128 --concurrency 1 4
```

<!-- gate: output -->

```text
job.batch/ckpt created
checkpoint 128 MiB parts_in_flight=1 write_mib_s=172 read_mib_s=313 restored_hash_matches=True
checkpoint 128 MiB parts_in_flight=4 write_mib_s=93 read_mib_s=437 restored_hash_matches=True
```

Four parts in flight raised reads from 313 to 437 MiB/s and lowered writes from
172 to 93 MiB/s in this recording. The write direction is not stable: in the
three recordings that reached this step, one part against four gave writes of
203 and 176, 133 and 212, and 172 and 93 MiB/s, so only the read gain held.
This proves the restored object matches its hash in both runs. It does not
measure a real checkpoint tier, since one reader and one small machine
produced these rates.

#### Step 24: sizing from the measured rates

The script reads the cold and warm read rates out of the step 20 log and the
four-part write rate out of the step 23 log, prints them, and feeds them to a
small sizing script and to the checkpoint calculator of
[12.21](21-training-that-survives-failure.md), which lives in
[`examples/checkpoint-calc`](../examples/checkpoint-calc/checkpoint_calc.py).
The sizing script is the rate equation, written out:

```python
import argparse
p = argparse.ArgumentParser()
p.add_argument("--gpus", type=int, required=True); p.add_argument("--samples-per-s-per-gpu", type=float, required=True)
p.add_argument("--sample-kib", type=float, required=True); p.add_argument("--tier-mib-s", type=float, required=True)
a = p.parse_args()
per_gpu = a.samples_per_s_per_gpu * a.sample_kib / 1024
print(f"one GPU consumes {a.samples_per_s_per_gpu:g} samples/s x {a.sample_kib:g} KiB = {per_gpu:.1f} MiB/s")
print(f"{a.gpus} GPUs consume {per_gpu * a.gpus:.0f} MiB/s ({per_gpu * a.gpus / 1024:.2f} GiB/s)")
print(f"a tier that serves {a.tier_mib_s:g} MiB/s feeds {int(a.tier_mib_s // per_gpu)} such GPUs; {-(-per_gpu * a.gpus // a.tier_mib_s):.0f} such readers are needed for {a.gpus}")
```

The inputs are the lab's examples, 64 GPUs at 2,000 samples per second and
16 KiB per sample, and the state size of 980 GB is its example too. Replace
them with your own. The line below is the script's own wording, which calls all
three figures measured. The cold rate is a store limit, the warm rate is a
lower bound because the 5 ms step paces that epoch, and the write rate is the
lowest of three recordings:

<!-- gate: output -->

```text
measured here: cold epoch 93 MiB/s, warm epoch 175 MiB/s, checkpoint write with four parts in flight 93 MiB/s (one reader, one small machine)
```

The script runs the calculator by its path in the repository. Here is the
command with that path left out:

```bash
python3 -I sizing.py --gpus 64 --samples-per-s-per-gpu 2000 --sample-kib 16 --tier-mib-s 93
python3 -I sizing.py --gpus 64 --samples-per-s-per-gpu 2000 --sample-kib 16 --tier-mib-s 175
python3 -I checkpoint_calc.py write --size-gb 980 --mibs 93 --writers 1
python3 -I checkpoint_calc.py write --size-gb 980 --mibs 93 --writers 64
```

<!-- gate: output -->

```text
one GPU consumes 2000 samples/s x 16 KiB = 31.2 MiB/s
64 GPUs consume 2000 MiB/s (1.95 GiB/s)
a tier that serves 93 MiB/s feeds 2 such GPUs; 22 such readers are needed for 64
one GPU consumes 2000 samples/s x 16 KiB = 31.2 MiB/s
64 GPUs consume 2000 MiB/s (1.95 GiB/s)
a tier that serves 175 MiB/s feeds 5 such GPUs; 12 such readers are needed for 64
980 GB at 93 MiB/s x 1 writer(s): 10,049 s (167.5 min)
980 GB at 93 MiB/s x 64 writer(s): 157 s (2.6 min)
```

This proves the arithmetic: a 93 MiB/s tier feeds two of these GPUs and needs
22 readers for 64. The 175 MiB/s line is a lower bound on the cache rate, since
the 5 ms step paces the warm epoch, so its 12 readers are an upper bound. The
93 MiB/s write rate is the lowest of three recordings. This does not prove that
a real fleet behaves this way, because the GPUs in the sizing are numbers, not
running steps.

#### Step 25: the footprint of the lab

The last step measures what the lab used: the node container's memory, the
kernel's memory pressure, and the containers inside the node. The script's
sampler had taken a reading of the node container every 4 seconds since the
cluster was ready.

```bash
docker stats --no-stream --format '{{.Name}} {{.MemUsage}}' p12-25-tas-control-plane
cat /proc/pressure/memory
docker exec p12-25-tas-control-plane crictl stats 2>/dev/null | sort -k4 -h | tail -8
```

<!-- gate: output -->

```text
p12-25-tas-control-plane 1.041GiB / 15.61GiB
some avg10=0.00 avg60=0.00 avg300=0.00 total=24241
full avg10=0.00 avg60=0.00 avg300=0.00 total=23580
96d599bdfd839       garage                    0.15                14.99MB             36.86kB             12                  0B
a579e5215c547       kwok-controller           0.03                19.55MB             36.86kB             10                  0B
6cb35a25fe0bd       controller                0.09                23.25MB             53.25kB             16                  0B
fe258df23f818       kube-scheduler            0.34                24.89MB             20.48kB             9                   0B
ae08f3b05cd96       manager                   0.40                58.09MB             61.44kB             18                  0B
faaa24ce55ed4       etcd                      0.97                65.83MB             28.67kB             10                  0B
a56c80df3e5f1       kube-controller-manager   0.57                67.37MB             77.82kB             22                  0B
99fc623540924       kube-apiserver            2.06                430.1MB             61.44kB             17                  0B
```

<!-- gate: output -->

```text
the node container's memory peaked at 1336 MiB across 108 samples taken every 4 seconds

checks failed: 0
```

The kube-apiserver is the largest process, at 430 MB, and Kueue's `manager`
and Garage use 58 MB and 15 MB. The kernel's pressure stall counters read 0.00
on every average. This proves the whole lab ran with no failed checks and
peaked at 1,336 MiB in the node container. It does not prove the footprint of a
production cluster, which carries far more objects.

### Cleanup

The script removes the kind cluster, the training image and its work directory
when it exits, whether it passed or not. If you run the steps by hand, delete
the cluster (`kind delete cluster --name p12-25-tas`), the image
`p12-25/data:dev` and your work directory when you finish. Nothing in the lab
touched a cloud account, so nothing there needs cleaning up.

## Cited, not run

The lab ran all 25 steps. Five of them are deliberate failures (steps 9, 11,
16, 21 and 22), and each heading says so. Everything below was not run here.
Where the body gives an item's facts and its source, the item points to that
section and does not repeat it.

- **More than one failed node.** The alpha gate `TASReplaceMultipleFailedNodes`
  stayed off. See [A lost node](#a-lost-node-hot-swap-and-eviction).
- **Waiting for a replacement.** The docs recommend fail-fast mode or
  `waitForPodsReady.recoveryTimeout` so that a workload does not wait for a
  replacement forever ([TAS concepts][tas-docs]). Fail-fast ran at its default,
  which is on. The lab set no `waitForPodsReady`, so the deferral of the
  fail-fast eviction (gate
  `TASNodeReplacementDeferFailFastWhenUsefulInflightEvictions`, beta, on by
  default in v0.21) did not apply in steps 12 and 13: it applies only when
  `waitForPodsReady` has a positive `recoveryTimeout`. With fail-fast off, Kueue
  retries the replacement until one fits or the workload is evicted, and that
  mode was not run.
- **Other Kueue placement features.** Slice placement, unconstrained
  topology, balanced placement (alpha) and topology spreading (alpha).
  Sources: [TAS concepts][tas-docs] and the [v0.21.1 feature gates][tas-gates].
  The slice annotations as a way around the lab's policy are in step 6.
- **Real fabric labels and link speeds.** No NVLink or InfiniBand label was
  written to a node, and no link speed was measured. See Hardware mapping and
  Label sources under [What the scheduler must know about the
  fabric](#what-the-scheduler-must-know-about-the-fabric).
- **Other schedulers.** See [Other schedulers](#other-schedulers). The lab used
  Kueue only.
- **JobSet exclusive topology.** See [Kueue Topology Aware
  Scheduling](#kueue-topology-aware-scheduling).
- **Storage tiers and selection by job size.** See [Choosing a tier](#choosing-a-tier).
  No FUSE driver, file system or cache layer ran, and none of their throughput
  was measured. The by-size rule there is judgement, and the lab measured only
  the single-reader and node-local-cache cases. Vendor and MLPerf Storage
  figures were not reproduced.
- **Hand-written placement labels under `node-restriction.kubernetes.io/`.**
  See [Threats and controls](#threats-and-controls). The fix was not run.
- **A preferred-only gang from an unlabelled namespace.** Step 11 shows the
  refusal only. The permit side is read from the CEL.

## How it works under the hood

**Where the placement lives.** Kueue works out where a PodSet fits when the
Workload is admitted and stores the result at
`.status.admission.podSetAssignments[0].topologyAssignment`. The Pods carry
the `kueue.x-k8s.io/admission` scheduling gate until then, and when the lowest
level is the node, TAS injects a `nodeSelector` with the chosen hostname
([TAS concepts][tas-docs]). Step 7 shows that selector on each Pod.

**Kueue tracks more, so it costs more.** The docs list as limitations that Kueue
tracks all Pods and nodes, which takes more memory, and that scheduling is
slower ([TAS concepts][tas-docs]).

**Multipart reads and writes.** boto3 splits large objects into parts through
its `TransferConfig`, and the parts can run in parallel. Step 23 writes and
reads back a 128 MiB object with one part in flight, then with four. The
library is [boto3][boto3-pypi].

## Production notes

> **In production:** label the fabric from the provider, not by hand. A label
> written by hand is only as right as the person who wrote it, and a wrong
> label puts a gang on the wrong switch. EKS writes its labels once, at
> registration, and does not refresh them. Compare EKS values only within one
> account, because they are hashed per account.

> **In production:** require a topology only where the collectives need it.
> A required level makes the gang wait for one domain, as step 9 shows.
> Preferred placement climbs one level at a time and admits across domains if
> it has to. Use `preferred` for work that does not need fast links between
> ranks.

> **In production:** gate the required annotation, as step 6 does, and gate
> every framework that Kueue integrates. The policy of the lab covers JobSets
> and not plain Jobs, and one annotation key: it does not cover the slice
> annotations, so extend it to every `kueue.x-k8s.io/podset-slice-` key. Keep
> patch rights on Node objects out of tenant roles, because the fabric labels
> are placement input, and put hand-written placement labels under the
> `node-restriction.kubernetes.io/` prefix (not run here).

> **In production:** a gang needs checkpoints. Eviction restarts the whole
> gang, as step 13 shows, so anything not saved is lost. Take the checkpoint
> cadence from [12.21](21-training-that-survives-failure.md), which also has
> the checkpoint calculator this lab reuses.

> **In production:** size the readers with the rate equation, then test the
> storage tier under your own access pattern. The rate needed per reader is
>
> ```text
> r = D / (T * N)
> ```
>
> where D is the bytes read in one epoch, T is the time the epoch may take, and
> N is the number of readers running at once. Vendor throughput figures and
> MLPerf Storage numbers come from their own access patterns. Your loader
> reads shards in its own order, with its own worker count, so measure it.

> **In production:** verify the shards. Step 21 flips one byte of one cached
> shard from another Pod, and the next run catches it by its hash. Pin the
> loaders to a manifest digest as well, which step 22 shows refusing to train
> on the wrong one. A cache that is never checked is a silent data risk.

> **In production:** keep keys out of images, and use cloud identity where the
> platform has it. The lab's Secret holds a key pair that the script generated
> for one run. Where the platform offers workload identity, use the identity
> and skip static keys.

> **In production:** the first epoch pays for the cache fill. Step 20 runs two
> epochs against a node-local volume, cold and then warm, and the cold epoch
> was slower than the same epoch with no cache in every recording that reached
> Part B. Plan the first epoch's time and cost for that, and do not compare it
> with a warm epoch when you size the cluster.

> **In production:** budget for memory. Kueue tracks every Pod and node, so
> the controller's memory grows with the fleet. The lab's whole kind node
> container peaked at 1,336 MiB, of which the kube-apiserver held 430 MB and
> Kueue's manager 58 MB at the end (step 25). That is a lab with eight fake
> nodes, not a sizing figure.

## Quick Reference

Topology levels, highest first. The label keys are placeholders. Use the keys
your nodes carry, and keep `kubernetes.io/hostname` at the lowest level only:

```yaml
spec:
  levels:
    - nodeLabel: example.com/block
    - nodeLabel: example.com/rack
    - nodeLabel: kubernetes.io/hostname
```

A ResourceFlavor that points at the Topology. Create the Topology first.
Otherwise the ClusterQueue is inactive with reason `TopologyNotFound`:

```yaml
spec:
  topologyName: gpu-topology
```

A required level on a PodSet. Only a namespace labelled
`ml.bookstore/topology-gangs=allowed` may ask for it, and a
ValidatingAdmissionPolicy enforces that:

```yaml
metadata:
  annotations:
    kueue.x-k8s.io/podset-required-topology: example.com/rack
```

The preferred form, for work that can cross domains:

```yaml
metadata:
  annotations:
    kueue.x-k8s.io/podset-preferred-topology: example.com/block
```

The namespace label that the required annotation needs:

```yaml
metadata:
  labels:
    ml.bookstore/topology-gangs: allowed
```

To read the admitted placement of a Workload, query its status with
`kubectl get workload` and the jsonpath
`{.status.admission.podSetAssignments[0].topologyAssignment}`. The lab's
`assignment` helper of step 7 does that.

Checklist:

- The Topology exists before the ResourceFlavor that names it.
- Every node carries the labels for each level. Check them before you admit a
  gang.
- Required topology only where the collectives need it, and only in a
  namespace with the label.
- A checkpoint is written at a cadence the rate and the eviction window allow.
- The loader's manifest digest is pinned, and each shard is checked by hash.
- The store admits only the loaders, through a default-deny NetworkPolicy and
  one allow rule.
- The bucket keys come from a Secret or cloud identity, not from the image.
- The first epoch is planned as a cache fill.

## Test your understanding

1. **The queue has quota for 64 GPUs, and the fleet has 32. Why is that
   allowed?**

    <details><summary>Show answer</summary>

    The quota is an admission budget for the queue, not a promise that the
    hardware exists. Kueue admits against quota, but a TAS workload also needs free
    capacity in one domain. In step 9 quota is available and the required gang
    still waits, because no block has room for it.

    </details>

2. **Why does cordoning one node change where a gang can be placed?**

    <details><summary>Show answer</summary>

    A cordoned node has `.spec.unschedulable` set to true, so Kueue leaves its
    GPUs out of the domain count. In step 9, each block loses a node, 24 GPUs stay
    free, and no single block has the 16 that a required four-rank gang needs.

    </details>

3. **What is the difference between required and preferred?**

    <details><summary>Show answer</summary>

    Required means every Pod of the PodSet must sit in one domain at the named
    level, or the PodSet waits. Preferred tries the named level and then the levels
    above it, and if the PodSet does not fit at the highest level it is admitted
    across several domains. Step 8 has a gang that prefers one rack and cannot have
    it, and step 10 admits the four-rank gang across both blocks.

    </details>

4. **What can hot swap not do?**

    <details><summary>Show answer</summary>

    By the docs it cannot replace more than one failed node unless the alpha gate
    is on, and it may find no replacement for a gang that covers a whole rack or
    block. Step 13 shows the second case: block `b1` has one live node for a gang
    of three, so the gang is evicted and admitted again in the other block. The
    step cannot separate the two causes, and the one-failure limit rests on the
    docs.

    </details>

5. **Why is the cold cache epoch slower than the warm one, and why can it be
   slower than no cache at all?**

    <details><summary>Show answer</summary>

    The cold epoch fetches every shard from the bucket and also writes each one
    into the node-local cache. The warm epoch reads from the local volume. In
    step 20 the cold epoch was also slower than the same run with no cache in
    step 19, in every recording that reached Part B. The lab did not isolate the
    cause.

    </details>

6. **Is an `emptyDir` or a PVC better for a training cache?**

    <details><summary>Show answer</summary>

    An `emptyDir` is removed with its Pod, so a Pod that is evicted and started
    again starts with an empty cache. A PVC outlives the Pod, but a node-local
    volume ties the replacement Pod to the node that holds it, which can work
    against placement. Choose the volume with placement in mind.

    </details>

7. **A loader must read D = 10 GiB in T = 120 seconds with N = 4 readers. What
   rate does each reader need?**

    <details><summary>Show answer</summary>

    These numbers are hypothetical. D is 10,240 MiB, so r = D / (T * N) =
    10,240 / (120 * 4) = 21.33 MiB/s per reader. If each reader measures 15 MiB/s
    under your access pattern, the epoch takes about 171 seconds, and the storage
    tier is the bottleneck.

    </details>

8. **Who may set the required topology annotation, and which control enforces
   it?**

    <details><summary>Show answer</summary>

    Only a JobSet in a namespace labelled `ml.bookstore/topology-gangs=allowed`
    may carry `podset-required-topology`. A ValidatingAdmissionPolicy (step 6)
    enforces it, and step 11 shows an unlabelled namespace refused. The policy
    covers one annotation key and JobSets only. Plain Jobs need a rule of their
    own, and so do Kueue's `kueue.x-k8s.io/podset-slice-` keys, a gap read from
    Kueue's validation code and not run.

    </details>

9. **What does the pinned manifest digest protect against?**

    <details><summary>Show answer</summary>

    It protects against training on a shard set other than the one the team
    verified. Step 22 runs a Job pinned to the wrong digest, and that Job refuses
    to train. The pin does not say that the digest was the right one to pin. The
    per-shard hashes in the manifest are what catch a changed cache file (step 21).

    </details>

10. **Which policy would have to allow the probe of step 16, and what would a
    Pod of `p12-25-data` without the loader label meet?**

    <details><summary>Show answer</summary>

    Garage's ingress is isolated by `default-deny`, and the only allow rule,
    `garage-from-loaders`, matches loader Pods of the same namespace. The probe
    from `p12-25-tenant` matches no allow rule, so it is dropped. The evidence is an
    `nc` exit of 1 plus the loader Jobs of step 17 reaching the same name and port.
    A Pod of `p12-25-data` without the loader label would match no allow rule
    either, and the lab does not run that case.

    </details>

## Further reading

- [Kueue: Topology Aware Scheduling][tas-docs]
- [KEP 2724: Topology Aware Scheduling][kep2724]
- [Amazon EKS: ML workload topology][eks-topo]
- [GKE: schedule workloads with TAS][gke-topo]
- [NVIDIA Topograph][topograph]
- [PyTorch DataLoader][pt-data]
- [MLPerf Storage, on NVIDIA's AIStore blog][nvidia-mlperf]

[r22]: 22-collectives-parallelism-and-the-gpu-fabric.md#parallelism-for-training-what-each-one-shards-and-sends
[kueue-rel]: https://github.com/kubernetes-sigs/kueue/releases
[tas-docs]: https://kueue.sigs.k8s.io/docs/concepts/topology_aware_scheduling/
[tas-setup]: https://kueue.sigs.k8s.io/docs/tasks/manage/setup_topology_aware_scheduling/
[tas-jobset]: https://kueue.sigs.k8s.io/docs/tasks/run/jobsets/
[tas-gates]: https://github.com/kubernetes-sigs/kueue/blob/v0.21.1/pkg/features/kube_features.go
[tas-validation]: https://github.com/kubernetes-sigs/kueue/blob/v0.21.1/pkg/controller/jobframework/tas/tas_validation.go
[topology-api]: https://github.com/kubernetes-sigs/kueue/blob/v0.21.1/site/content/en/docs/concepts/topology.md
[topo-types]: https://github.com/kubernetes-sigs/kueue/blob/v0.21.1/apis/kueue/v1beta2/topology_types.go
[kep2724]: https://github.com/kubernetes-sigs/kueue/tree/v0.21.1/keps/2724-topology-aware-scheduling
[jobset-concepts]: https://jobset.sigs.k8s.io/docs/concepts/
[fuse-cap]: https://github.com/pfnet-research/meta-fuse-csi-plugin
[pss]: https://kubernetes.io/docs/concepts/security/pod-security-standards/
[slurm-topo]: https://slurm.schedmd.com/topology.html
[volcano-topo]: https://volcano.sh/en/docs/network_topology_aware_scheduling/
[kai-topo]: https://github.com/NVIDIA/KAI-Scheduler/blob/main/docs/topology/README.md
[eks-topo]: https://docs.aws.amazon.com/eks/latest/userguide/ml-workload-topology.html
[gke-topo]: https://docs.cloud.google.com/ai-hypercomputer/docs/workloads/schedule-gke-workloads-tas
[topograph]: https://docs.nvidia.com/topograph/reference/node-labels-and-annotations
[eks-ultra]: https://docs.aws.amazon.com/eks/latest/userguide/ml-eks-nvidia-ultraserver.html
[compute-domains]: https://dra-driver-nvidia-gpu.sigs.k8s.io/docs/concepts/compute-domains/
[nvl72]: https://www.nvidia.com/en-us/data-center/gb200-nvl72/
[nvl-guide]: https://docs.nvidia.com/multi-node-nvlink-systems/multi-node-tuning-guide/overview.html
[superpod]: https://docs.nvidia.com/dgx-superpod/reference-architecture/scalable-infrastructure-h200/latest/network-fabrics.html
[mp-sem]: https://github.com/awslabs/mountpoint-s3/blob/main/doc/SEMANTICS.md
[s3-csi]: https://docs.aws.amazon.com/eks/latest/userguide/s3-csi.html
[gcsfuse]: https://docs.cloud.google.com/kubernetes-engine/docs/concepts/cloud-storage-fuse-csi-driver
[fsx]: https://docs.aws.amazon.com/fsx/latest/LustreGuide/performance.html
[weka]: https://docs.weka.io/appendices/weka-csi-plugin
[juicefs]: https://juicefs.com/docs/csi/guide/cache
[alluxio]: https://documentation.alluxio.io/ee-ai-en/data-access/fuse-based-posix-api
[fluid]: https://www.cncf.io/blog/2026/03/24/fluid-becomes-a-cncf-incubating-project/
[kft-cache]: https://trainer.kubeflow.org/en/latest/user-guides/data-cache.html
[nvidia-mlperf]: https://docs.nvidia.com/aistore/blog/mlperf-storage-v3.md
[azure-mlperf]: https://docs.azure.cn/en-us/azure-managed-lustre/mlperf-storage-v3-results
[pt-data]: https://docs.pytorch.org/docs/2.15/data.html
[boto3-pypi]: https://pypi.org/project/boto3/
[c0806]: ../08-day-2-operations/06-restore-drills-and-cluster-migration.md
[c0306]: ../03-config-and-storage/06-csi-snapshots-and-storage-failures.md#model-weight-storage
[c1204-data]: 04-distributed-training.md#6-checkpointing-elastic-and-data-access-not-run
[req12]: ../examples/security-lab/labs/12-12-requirements.txt
[req21]: ../examples/security-lab/labs/12-21-requirements.txt
[req25]: ../examples/security-lab/labs/12-25-requirements.txt
[run]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/51075166761
