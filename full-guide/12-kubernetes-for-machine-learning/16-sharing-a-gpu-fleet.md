# Sharing a GPU fleet: Kueue fair sharing, preemption and MultiKueue

> One GPU pool, several teams. This chapter shows how Kueue lends idle quota,
> takes it back when the owner returns, ranks teams by a fair share, waits for
> capacity that does not exist yet and sends a Job to a second cluster. For
> each of those it names the threat that comes with it and the control that
> keeps the pool fair and the credentials small. The lab runs all of it on
> fake GPUs.

**Estimated time:** ~40 min read · ~12 min hands-on (the lab is scripted; the
runner job took about 11 minutes)

**Prerequisites:**

- [12.03][c12-03]: Kueue, `ClusterQueue`, `LocalQueue`, `waitForPodsReady`
  and the hard quota cap. It leaves preemption to this chapter.
- [04.03][c04-03]: pod priority and preemption
- [04.04][c04-04]: the KWOK block that stands in for GPU nodes
- [12.02][c12-02]: a GPU as a schedulable resource

**You'll know after this:**

- explain why a fixed GPU quota per team leaves cards idle, and why a quota
  is not capacity
- say what `borrowingLimit`, `lendingLimit` and `reclaimWithinCohort` decide
  for a queue in a cohort, and show one field turning a wait into a
  preemption
- read the `Evicted` and `Preempted` conditions on a Workload, and find the
  Workload that preempted it
- say what fair sharing changes against strict priority, and read a queue's
  weighted share
- put a `ProvisioningRequest` admission check on a queue, and say what Kueue
  does when the request fails
- set up MultiKueue with a worker credential limited to the verbs it needs,
  and say what the manager reports when the worker is lost
- choose between reserved, on-demand, spot and queued GPU capacity

<!-- tags: gpu, kueue, scheduling, preemption, fair-sharing, multikueue,
multi-cluster, security, platform -->

## Why this exists

A fixed quota per team is the simplest way to share GPUs. Give team A four
cards and team B four cards, and each team can count on its four. The cost
shows up when a team is idle: its four cards sit empty while the other team's
Jobs wait in a queue. Remove the split and the reverse problem appears. One
team submits a large batch, takes the whole pool, and the others wait until it
finishes. A static split wastes cards. A shared pool with no rules starves
teams.

A quota is a number that Kueue admits work against. It is not a card. A Job
admitted on quota still needs a node with a free GPU before its Pods can run,
and the quota does not add nodes. Kueue v0.21 adds a CapacityBuffer admission
check that asks an autoscaler to keep capacity ready. It is alpha, its feature
gate is off by default, and Karpenter is the autoscaler it supports, so the
lab does not run it. Part 3 of the lab uses a `ProvisioningRequest` check
instead, which has been GA since Kueue v0.14. The Kubernetes blog post of
2026-12-08 covers the CapacityBuffer check: [Kueue and Karpenter][capbuf].

[12.03][c12-03] shows a hard quota cap and does not teach preemption.
[11.06][c11-06] shows how to fan one workload out to several clusters, and it
stops before placement and quota. This chapter covers both, on one manager
cluster and one worker cluster. The lab runs two kind clusters, and KWOK
stands in for the GPU nodes on both.

## Mental model

Three questions, asked in order, decide whether a Job gets cards.

- **Does it fit my queue's nominal quota?** Each ClusterQueue owns a nominal
  quota of GPUs. A Workload that fits it is admitted. Cohort reclaim takes
  Workloads only from queues that use more than their nominal quota, and only
  enough to bring those queues back to it. Which Job in such a queue goes is
  decided by the candidate order, so a Job that fits the nominal quota by
  itself can be the one evicted (step 7 evicted `a1`).
- **May it borrow idle quota?** ClusterQueues in one cohort lend each other
  the quota they do not use. `borrowingLimit` caps the borrowing for each
  resource. When it is empty, a queue may borrow up to the sum of the cohort's
  nominal quotas. `lendingLimit` caps what a queue lends out, and a queue that
  leaves it out lends everything.
- **Who is evicted when the owner returns?** `reclaimWithinCohort` decides
  whether a pending Workload may preempt Workloads that borrow. The values are
  `Never` (the default, so the owner waits), `LowerPriority` and `Any`.
  Classic preemption then picks victims in a fixed order. Fair sharing
  replaces that order with a share number for each queue. The
  [fair sharing page][kq-fair] calls the number a Dominant Resource Share,
  and the [metrics reference][kq-metrics] defines it.

Two more parts sit around those three questions.

- **An admission check is a gate after quota.** Quota reserves the cards. A
  Workload is admitted only when every check on its queue reads Ready. A
  `ProvisioningRequest` check is Ready when the request's `Provisioned`
  condition is true.
- **MultiKueue is an admission check that a worker cluster answers.** The
  manager holds the Workload. The worker has its own queue, runs the Job, and
  its status comes back to the manager.

## Threats and controls

The threats here come from sharing one GPU pool between teams and between
clusters. Each one is a way the quota stops doing what it was set up to do, or
a credential reaches further than it should.

| Threat | Control this chapter teaches | Where it goes deeper |
|---|---|---|
| A tenant floods the cohort and borrows every card | A reclaim policy the owner can use, which the lab runs, and `borrowingLimit` on each queue, which is cited and not run | Lab steps 5 to 7, 10 and 12; [preemption][kq-pre] |
| A team sets a high priority to push others out | Fair sharing compares shares, not priority, with `reclaimWithinCohort: Any` as in the lab. With `LowerPriority` a victim must also have lower priority. Only the platform team writes `ClusterQueue` and `WorkloadPriorityClass`, both cluster-scoped | Lab steps 8 and 12; [04.03][c04-03], [05.01][c05-01] |
| The manager's credential opens every worker | A worker ServiceAccount with only the verbs MultiKueue needs, tested with `kubectl auth can-i`. The lab binds it cluster-wide, so the worker's own admission policy and Pod Security default are the limit on what its Pods may do | Lab step 18; [RBAC][k8s-rbac] |
| A check reports capacity that is not there | A `ProvisioningRequest` check that admits only on `Provisioned=true`, and `waitForPodsReady` | Lab steps 14 to 17; [ProvisioningRequest][kq-pr] |
| A preempted Job loses its work | A Job that checkpoints and resumes | [12.04][c12-04] |
| A lost worker keeps a Workload's check Ready, and its quota may stay reserved | `workerLostTimeout` bounds how long the check stays Ready. The lab did not see the quota released within 91 seconds, so verify that on your install | Lab step 22; [MultiKueue][kq-mk], [v0.21.1 notes][kq-rel] |
| A Pod runs in a namespace without the baseline | `restricted` Pod Security labels on every namespace and the baseline on every Pod | [01.01][c01-01]; [05.02][c05-02] |

The credential row is the one to test first. Lab step 18 asks the worker what
the manager's ServiceAccount may do, before the manager gets a kubeconfig.
Part 4 shows the answers: yes for Jobs and Workloads, and no for Secrets,
ClusterRoles and Nodes. The lab binds the role with a ClusterRoleBinding, so
the account has create on Jobs and Workloads in every namespace, and read on
the queues. The checks name the team namespace and cannot show a namespace
limit, because the binding gives none. Run the same five checks against your
own worker, and treat a yes where the answer should be no as a finding.

The priority row has a limit. A Job names its priority class in a label, so a
team that can create Jobs can name any class, and step 8 shows a priority 1000
Job evicting a priority 100 Job in one queue. The controls the lab exercises
are the policies on the ClusterQueue, which teams cannot write, and fair
sharing between queues. An admission policy that restricts the label
([05.07][c05-07]) is a further control this chapter does not run.

## Quotas that move: cohorts, borrowing and preemption

A team's quota is a guarantee, not a wall. When a team is idle, its unused
quota can go to a neighbour. When the owner wants it back, Kueue has to take
it from whoever borrowed it. Preemption decides which running Job gives its
GPUs back, and the fields in this section decide how far each team can go.

The GPUs in the lab are fake. Kueue decides from the quota and queue objects,
not from what the nodes are, so the numbers below come from the same
admission logic a real fleet runs.

Treat the ClusterQueue spec as a privileged object. Its quota decides how many
GPUs a team can hold, and its preemption fields decide whether that team can
take GPUs from another team or from its own queue. Anyone who can patch a
ClusterQueue can change both. Give write access on `clusterqueues` to the
platform team only, using the habits from [05.01][c05-01]. Team members need
Jobs and LocalQueue use in their own namespace and nothing more.

### Cohorts, nominal quota, borrowingLimit and lendingLimit

ClusterQueues that name the same cohort share unused quota. Each queue has a
nominal quota for each resource in each flavor, which is what it owns, and its
own Jobs are admitted against it first. In the lab two teams sit in one cohort
with a nominal quota of 4 GPUs each, so the cohort holds 8.

`borrowingLimit` is how far above its nominal quota a queue may go by taking
unused quota from the cohort. Empty means up to the sum of the cohort's
nominal quotas. `lendingLimit` is how much of its own nominal quota a queue
offers to the cohort, and left out the queue lends all of it. It is stable
since Kueue v0.17. Both are set per resource in `flavors[*].resources[*]`, not
at the top of the spec. The lab sets neither, so they are cited from the
[ClusterQueue page][kq-cq] and not run.

The lab shows borrowing first. team-a sends three 2-GPU Jobs against a quota
of 4. The first two fit. The third borrows 2 GPUs from team-b, which uses
none, so team-a holds 6 with 2 borrowed and nothing is preempted yet. The
fields below decide what the owner of the lent quota can do about it.

### The three preemption policies

Preemption is set on each ClusterQueue under `spec.preemption`. Its three
fields answer different questions.

**`reclaimWithinCohort`** asks whether a pending Workload may take back quota
that another queue in the cohort is using above its nominal quota. The values
are `Never` (the default), `LowerPriority` and `Any`. In the lab, team-b asks
for its own 4 GPUs while team-a holds 6. With `Never` its Job waits, and one
patch to `Any` turns the wait into a preemption (steps 6 and 7).

**`withinClusterQueue`** asks whether a pending Workload may take the GPUs of a
lower-priority Job in its own queue. The values are `Never` (the default),
`LowerPriority` and `LowerOrNewerEqualPriority`. In the lab, a priority 1000
Job evicts the priority 100 Job running in the same queue (step 8).

**`borrowWithinCohort`** asks a narrower question. It takes a `policy`, which
is `Never` (the default) or `LowerPriority`, and a `maxPriorityThreshold`. It
needs `reclaimWithinCohort` set to something other than `Never`, and it works
with classic preemption only. Step 10 shows the `Never` behaviour: team-b
already holds its nominal 2 when `cb2` to `cb4` arrive, so each of them has to
borrow, and Kueue does not preempt for a Workload that has to borrow. They
wait. The `LowerPriority` value with `maxPriorityThreshold` is not run, so it
is cited. See [preemption][kq-pre].

Classic preemption sorts the Workloads it could evict in a fixed order:
Workloads in queues that are borrowing first, then the lowest priority, then
the most recently admitted. The next section covers the alternative.

Recency is the `QuotaReserved` timestamp, in whole seconds, so Jobs admitted
in the same second tie and Kueue falls back to the Workload UID. That is why
the lab evicts `a1`, `ca3` and `fa2` rather than the newest Job. The lab did
not record admission times.

## Fair sharing against strict priority

Classic preemption picks victims by that fixed order. The lab shows what it
does to a flood. team-a submits four 2-GPU Jobs into a cohort and team-b then
submits four of its own. Each team has a nominal quota of 2, and a third queue
holds 4 that nobody asks for. Under classic preemption team-a ends with 6 GPUs
and team-b with 2.

Fair sharing compares how much of the cohort each queue holds against the
others and chooses victims by that share. It is one stanza of the Kueue
configuration, `fairSharing.preemptionStrategies`. The valid lists are
`[LessThanOrEqualToFinalShare]`, `[LessThanInitialShare]`, or both in that
order. It works with `withinClusterQueue` and `reclaimWithinCohort`, and not
with `borrowWithinCohort`. Each ClusterQueue's share is weighted by
`spec.fairSharing.weight`, and you read it in
`status.fairSharing.weightedShare`. The same values are exported as the
metrics `kueue_cluster_queue_weighted_share` for a queue and
`kueue_cohort_weighted_share` for a cohort. See [fair sharing][kq-fair].

The concept page speaks of Dominant Resource Shares and points to the design
proposal. The [metrics reference][kq-metrics] gives the definition: the
maximum of the ratios of usage above nominal quota to the lendable resources
in the cohort, among the resources the queue provides, divided by the weight.
Zero means the queue is at or under its nominal quota. The lab numbers fit
it with a ratio scaled by 1000, so the share is a per mille of the cohort's
lendable GPUs. Steps 12 and 13 show the arithmetic. The lab does not rely on
the formula: it reads the number Kueue reports and compares it between
queues.

Do not confuse this with Admission Fair Sharing. That feature orders pending
Workloads by each LocalQueue's past usage. It has been beta since v0.15 and on
by default, and it is a different thing from the preemption strategies here.
See [admission fair sharing][kq-afs].

The lab runs the same flood three ways. The counts are the reserved GPUs in
the status tables of steps 10, 12 and 13.

| Run | team-a | team-b |
|---|---|---|
| Classic preemption | 6 | 2 |
| Fair sharing, equal weights | 4 | 4 |
| Fair sharing, weight 3 on team-b | 2 | 6 |

Under classic preemption, reclaim fires only when the incoming Workload fits
its own nominal quota. Whoever took quota first keeps what it borrowed, and a
late team that is back at its nominal quota has to borrow for the rest, which
`borrowWithinCohort: Never` does not let it do. Fair sharing compares shares
instead, so a queue below its fair share can take quota above its nominal
quota. A team that arrives late still gets a claim on the cohort, and the
weight is the dial for a team that should hold more than its peer without
touching anyone's nominal quota. For a fleet of teams of equal standing, that
is the easier policy to explain. For a fleet where some Jobs must always win,
strict priority with `withinClusterQueue` is the simpler tool.

Fair sharing does not make priority irrelevant. The lab used
`reclaimWithinCohort: Any`, which ignores priority when it picks a victim.
With `LowerPriority` a victim must also have lower priority than the
incoming Workload, on top of passing the strategy test. Priority also still
orders Workloads inside one queue.

Changing a weight moves GPUs: in the lab the allocation moved within 10
seconds, with evictions on the Workload conditions.

### What a team sees when its Job is preempted

A preempted Job is not a failed Job. Its code did nothing wrong. Kueue evicts
the Workload, and the Job goes back to suspended with no active Pods. The
signal is in the Workload's conditions, and the platform team should make
sure it reaches the owner.

- The Workload has an `Evicted` condition with the reason `Preempted`.
- It also has a `Preempted` condition. The lab saw three reasons for it,
  `InCohortReclamation`, `InClusterQueue` and `InCohortFairSharing`. A
  fourth, `InCohortReclaimWhileBorrowing`, comes from `borrowWithinCohort`,
  which the lab did not run. The [Kueue API types][kq-wtypes] list all
  four, so an alert on this reason should not match only the three.
- The `Preempted` message names the preemptor. It carries the preemptor
  Workload's UID and its JobUID, and the queue paths of both sides.

The cause text at the end of the message says which policy fired. The lab's
reclaim message contains `due to reclamation within the cohort`, which came
from `reclaimWithinCohort`. The in-queue message contains
`due to prioritization in the ClusterQueue`, which came from
`withinClusterQueue`. Steps 7 and 8 print both in full.

The JobUID in the message belongs to the preemptor's Job. A selector on it
finds the preemptor's Workload, so you can see who took the GPUs:

```bash
kubectl get workloads.kueue.x-k8s.io \
  --selector=kueue.x-k8s.io/job-uid=JOBUID --all-namespaces
```

The message is the record of the decision, and alerting on the `Preempted`
reason is a useful signal, since a team can lose capacity with no failure in
its own code. A Job that keeps being preempted is a sizing question: the queue
is smaller than the demand on it. The owning team should ask for more quota, a
larger weight or a different priority, not resubmit the same Job.

## Diagrams

The admission flow below is simplified. It leaves out the candidate order and
the fair-sharing comparison.

```mermaid
flowchart TD
    J["Job created, suspended"] --> W["Kueue creates a Workload"]
    W --> F{"Fits quota, with borrowing?"}
    F -- yes --> C{"Admission checks Ready?"}
    C -- yes --> A["Admitted, Job unsuspended"]
    C -- no --> K["Quota held, waiting on a check"]
    F -- no --> R{"A preemption field is on?"}
    R -- no --> P["Pending until quota frees"]
    R -- yes --> V{"Victims the policy allows?"}
    V -- "no victims" --> P
    V -- "victims found" --> E["Victims evicted, reason Preempted"]
    E --> F
```

`reclaimWithinCohort` looks at other queues in the cohort, and
`withinClusterQueue` looks at the queue's own Jobs. Under fair sharing the
victims are chosen by share instead of by priority. The table of three runs
above holds the GPU counts and says nothing about placement, because the
lab's nodes are fake.

## Admission checks: quota is not capacity

A ClusterQueue quota is a promise about how many GPUs a team may hold. It is
not a promise that those GPUs exist yet. When a Job is queued, Kueue reserves
quota for its Workload first. If the ClusterQueue lists an admission check,
Kueue then waits for the check to report Ready before it admits the Workload.
Admission is what unsuspends the Job, and only then are its Pods created.

On a fleet that scales, a team can hold quota for eight GPUs while the
cluster has no free GPU node. Without a check, the Job is admitted, its Pods
sit Pending, and the quota is spent on a Job that cannot run. An admission
check holds the Workload at the door until something confirms that capacity is
on its way.

An `AdmissionCheck` names the controller that owns it in
`spec.controllerName`, and the ClusterQueue lists the check by name. Kueue
does not provision anything itself. Two checks matter here. The
ProvisioningRequest check asks a provisioner for the nodes a Workload needs,
and it is GA. The CapacityBuffer check asks Karpenter to keep capacity in
reserve, and it is alpha. The lab runs the first.

### ProvisioningRequest

The check has been GA since Kueue v0.14, with the controller name
`kueue.x-k8s.io/provisioning-request`. When a Workload reserves quota, Kueue
creates a `ProvisioningRequest` for it in the Workload's namespace. A cluster
autoscaler, or here the lab, sets the request's conditions, and Kueue reads
them back.

A `ProvisioningRequestConfig` configures the check. In the current docs it is
`kueue.x-k8s.io/v1beta2`. Its fields are `provisioningClassName`,
`managedResources`, `retryStrategy`, `podSetMergePolicy` (since v0.12) and
`podSetUpdates`. The retry strategy has three numbers: `backoffLimitCount`
defaults to 3, `backoffBaseSeconds` to 60 and `backoffMaxSeconds` to 1800. The
wait before attempt `n` is `min(backoffBaseSeconds^n, backoffMaxSeconds)`. The
lab sets 1, 5 and 60 so that a retry fits inside one step. It uses the class
`check-capacity.autoscaling.x-k8s.io`, the one the docs show.

The `ProvisioningRequest` type is not part of Kueue. It belongs to the
`autoscaling.x-k8s.io` group, and the lab installs its CRD from the
Kubernetes autoscaler repository at the commit of the
`cluster-autoscaler-1.37.0` tag, checked against a pinned SHA-256 (see the
[CRD directory][as-crd]).

The request's conditions drive the check, per the [Kueue page][kq-pr]:

- `Provisioned=true` makes Kueue mark the check Ready. The Workload is then
  admitted and the Job is unsuspended.
- `Failed=true` makes Kueue release the quota the Workload reserved and start
  the admission cycle again, after the backoff above.
- Both conditions affect only Workloads that are not yet admitted. Once a
  Workload is admitted they are ignored.

Part 3 of the lab walks through the first two cases, with a hand-written
status patch in place of the autoscaler. The third rests on the Kueue page
alone, and no step patches a condition onto an admitted Workload.

### CapacityBuffer, for Karpenter (reading)

The CapacityBuffer check is alpha since Kueue v0.21 and sits behind the
`CapacityBufferACC` feature gate, which is off by default. It uses the
`CapacityBufferConfig` CRD, which is installed only from `alpha-crds.yaml` in
the release or by installing the Helm chart with `enableAlphaAPIs=true`.
Karpenter is the supported autoscaler, and Karpenter documents capacity
buffers as `autoscaling.x-k8s.io/v1alpha1`, also alpha. The Cluster
Autoscaler's condition does not yet make the check Ready. The check does not
support MultiKueue, ConcurrentAdmission, Elastic Jobs, Dynamic Resource
Allocation or PersistentVolumeClaims. GKE documents
`autoscaling.x-k8s.io/v1beta1` for capacity buffers, so the version you write
depends on your provider.

This is reading only. The lab does not run the check and needs Karpenter and a
cloud for it. Treat it as a feature to watch, not a control to build on, until
it leaves alpha. The sources are the [Kueue page][kq-capbuf], the
[Kubernetes post][capbuf], [Karpenter][karp-cb] and the
[GKE how-to][gke-cb].

### waitForPodsReady, which 12.03 already runs

`waitForPodsReady` is not an admission check. [12.03][c12-03] turns it on and
explains it. It acts once a Workload is admitted, so it does not decide
whether a Workload may start. It belongs here because it is the other gate a
Workload meets, and the one that catches admitted Workloads whose nodes never
come.

### Native PodGroup gang scheduling, a dated box

> **As of 2026-12-23.** Kubernetes 1.37 ships the PodGroup API at beta, and it
> is disabled by default. To use it, enable both the `GenericWorkload` feature
> gate and the `scheduling.k8s.io/v1beta1` API group. A gang is declared with
> `spec.schedulingPolicy.gang.minCount`. The 1.37 post of 2026-09-08 lists the
> Workload and PodGroup APIs among the features that graduate to beta.
>
> In 1.38, topology-aware scheduling, the CompositePodGroup API and the Job
> integration move to beta. The gates and the API group stay off by default.
> General Availability for the Workload and PodGroup APIs and gang scheduling
> is now aimed at 1.39, with topology-aware scheduling and CompositePodGroup to
> follow later
> ([1.38 post](https://kubernetes.io/blog/2026/12/17/kubernetes-v1-38-workload-aware-scheduling/),
> 2026-12-17).
>
> Sources: the [1.37 PodGroup docs](https://v1-37.docs.kubernetes.io/docs/concepts/workloads/podgroup-api/),
> [PodGroup API][pg-api] and the
> [1.37 post on workload-aware scheduling][pg-post].
>
> The lab clusters run Kubernetes 1.37.0 with the gate off, so this chapter
> does not run PodGroup. The pages checked for this box do not say how Kueue
> and PodGroup relate, so the box does not say either. Read the Kueue docs
> before you rely on both at once.

## MultiKueue: one queue, several clusters

A Job you submit to one cluster can run on the GPUs of another. The manager
cluster keeps the queue, the admission decision and the Job's record. The
worker cluster runs the Pods. MultiKueue has been beta since Kueue v0.9 and is
on by default, so v0.21.1 needs no feature gate. The lab enabled nothing.

The manager needs four kinds of object:

- A `MultiKueueCluster` for each worker. Its `clusterSource.kubeConfig` uses
  `locationType: Secret`, so the worker's kubeconfig is read from a Secret on
  the manager. The Secret holds the key `kubeconfig` in the Kueue namespace.
- A `MultiKueueConfig` that lists the clusters the check may dispatch to.
- An `AdmissionCheck` for the controller `kueue.x-k8s.io/multikueue`, listed
  by the ClusterQueue the Jobs use.
- A LocalQueue for the Jobs to name.

In the lab the worker has the same team namespace and a LocalQueue `mk` that
matches the manager's, so the copy of a Job finds its queue. Kueue sets the
Job's `spec.managedBy` to `kueue.x-k8s.io/multikueue`. Kubernetes lets a Job
name another controller there, which switches the built-in Job controller off
for that Job ([Job docs][job-managedby]). The manager's Job status then comes
from Kueue, which copies it from the worker's Job. Step 20 shows the field and
the result.

### What the manager holds, and the credential it needs

The manager does not hold the worker's Pods, Nodes or GPUs. It holds one
credential for each worker, and that credential is what lets it act there.
Build the kubeconfig from a ServiceAccount on the worker, not from an admin
kubeconfig, and give the account only the rights MultiKueue needs: Jobs and
Workloads in the team namespaces, and read access to the queues. Lab step 18
builds it that way, with a token that lasts one hour, and asks the worker what
the account may do before the manager uses it.

The manager is the weak point of the design. One cluster that holds a
credential for every worker is one target, and a read of the manager's Secrets
reaches every worker it can dispatch to. [11.06][c11-06] covers the fleet side
of that trade-off. Keep token lifetimes short so that a copied kubeconfig stops
working soon, put the Kueue namespace under `restricted` like every other, and
limit who can read its Secrets.

### Dispatchers and what is supported

The kubeconfig can come from a `ClusterProfile`, a `Secret` or a `Path`. Use a
Secret or a ClusterProfile in production. The docs mark `Path` as development
only. A dispatcher decides which workers get the Job:

- `AllAtOnce` is the default.
- `Incremental` adds workers in steps. The documented `stepSize` is 3, with 5
  minutes per round.
- `External` leaves the choice of workers to a controller you run.

The docs list `batch/Job`, JobSet, Kubeflow Jobs, KubeRay, MPIJob, Pod,
Deployment, StatefulSet and LeaderWorkerSet among the supported kinds, and
the [MultiKueue guide][kq-mk] has the current list. The lab uses the default
dispatcher and plain Jobs.

### When the worker is lost

Kueue keeps a Workload's MultiKueue check Ready for a while after it loses
the connection to the worker that reserved it. The time is
`multiKueue.workerLostTimeout` in the Kueue configuration. The v0.21.1 type
documents 15 minutes as the default ([source][wlt]), so a production cluster
waits far longer than the lab, which sets 30 seconds. Step 22 deletes the
worker and samples the manager every 10 seconds. What it showed:

- The `MultiKueueCluster` went `Active=False` at once, with the reason
  `ClientConnectionFailed`.
- The Workload for the running Job stayed Ready until the 20 second sample and
  read Pending from the 30 second sample, with the message `Reset to Pending
  after eviction. Previously: Retry`. The manager's Job was suspended again.
- A Workload for a Job that had already finished did not change.

The recording also shows what it does not explain. At the 91 second sample the
ClusterQueue still showed 2 GPUs reserved, and the manager's Job still
reported `status.active` of 1. The lab does not say when the quota is
released or whether the status settles, and this chapter does not explain
either number. The v0.21.1 release notes list several MultiKueue
fixes that touch quota and `managedBy` (a worker preempting and re-admitting
quickly, an evicted Job keeping its quota, `managedBy` unset when a
LocalQueue's `stopPolicy` is `Hold`). Read the [release notes][kq-rel] before
you rely on any of this.

## Where the GPUs come from

MultiKueue places a Job. It does not add GPUs. The worker's nodes come from
one of the sources below, cited from the providers' documentation. Nothing
here was run, no cloud account was used, and the table carries no prices.

| Source | What you get | What happens at the end | Where Kueue fits |
|---|---|---|---|
| Reserved | AWS Capacity Blocks for ML reserve GPU instances for a future date: start up to 8 weeks ahead, up to 64 instances per block and 256 across blocks. Instances must target the reservation ID ([EC2 guide][ec2-cb]) | A block cannot be cancelled. Termination begins at 11:00 UTC on the final day and the block ends at 11:30 UTC | Size the ClusterQueue's nominal quota to the reservation |
| On demand | Capacity requested when the Job needs it. Nothing is promised, so a Job can wait for nodes (general behaviour, no source cited for this row) | The provider's own terms | A ProvisioningRequest check, with a provisioner that answers it |
| Spot | Capacity the provider can take back. AWS sends a two-minute interruption notice before it stops or terminates a Spot instance, and the notice is best effort ([AWS][aws-spot]) | The Job must survive a sudden stop | None in this chapter. Checkpoint the Job ([12.04][c12-04]) |
| Queued | GKE flex-start in queued provisioning mode allocates all the requested nodes at once, in one zone. GPUs need GKE 1.32.2-gke.1652000 or later ([concept][gke-dws]) | Check the provider's page | The GKE [how-to][gke-pr] pairs it with Kueue and a ProvisioningRequest |

Pick the source by what the Job can survive. Spot suits a Job that restarts
cleanly after a stop. Reserved and queued capacity suit a run that has to
start on a known date or with all its nodes at once, at the cost of a fixed
commitment or a wait.

### Karmada, Open Cluster Management and Volcano

Karmada runs applications across several Kubernetes clusters, clouds and
regions, and the CNCF announced its graduation on 2026-09-08. [11.06][c11-06]
shows a Karmada `PropagationPolicy` by dry run only. Open Cluster Management
is a CNCF Incubating project since 2026-11-04, a multi-cluster standard built
on a hub and spoke design. Volcano is a CNCF Incubating project with its own
scheduler and queues, and [12.03][c12-03] already compares it with Kueue. None
of the three runs in this chapter's lab. Their pages are [Karmada][karmada],
[Open Cluster Management][ocm] and [Volcano][volcano].

## Hands-on: a shared GPU fleet on fake GPUs

Kueue decides which Jobs may run when several teams ask for the same GPUs.
This lab tests that decision without GPU hardware. Two kind clusters run
KWOK nodes that advertise `nvidia.com/gpu` in their allocatable resources.
The fake nodes run no process, so a Pod that shows `Running` on one reports a
status the fake node gave it. It is not a container holding a card. The lab
tests the queueing, quota, borrowing, preemption and dispatch rules, and says
nothing about the speed or the drivers of a real GPU.

The script is [labs/12-16.sh][lab-script] and its recording is
[evidence/12-16.txt][lab-evidence]. Every output block below is checked
against the recording, and a line that reads `# ...` marks lines left out.
A recorded exception applies, as in 06.06: the kind cluster configs, the KWOK
block (the one in [04.04][c04-04]) and the fake `Node` manifests stay in the
script. Every queue, check, Job and RBAC manifest the lab applies is shown
here.

### Lab header

**Lab tier:** A (kind). **Recording:** a runner recording, not the lab host:
[run 49011729524][run-url].

- The recording header reads "0 nodes" because the runner job gave the script
  no cluster. The script builds its own two kind clusters.
- kind v0.33.0, kubectl v1.37.2 and helm v3.22.1, each checked against the
  project's published SHA-256 (step 1 of the recording).
- Node image `kindest/node:v1.37.0`, pinned by digest
  `sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5`.
- Kueue v0.21.1. The Helm chart is checked against its pinned SHA-256, and
  the controller image is pinned by its index digest (in the values below).
- KWOK v0.8.0 and the `ProvisioningRequest` CRD (from the autoscaler
  repository at the commit of the `cluster-autoscaler-1.37.0` tag), each
  checked against a pinned SHA-256. Fake Pods run `registry.k8s.io/pause`,
  pinned by digest (tag 3.10).
- Cost: nothing. No cloud account is used. The script refuses a Docker engine
  that is not local, because the manager reaches the worker by the worker's
  container name on the kind network.
- Footprint, measured at step 21 with both clusters up and Kueue on both: the
  manager's node container used 855 MiB and the worker's 836 MiB, and the
  memory pressure line read `some avg10=0.00`. The runner has 16 GiB. That
  shows the footprint of the two clusters. It does not show that the lab fits a
  host that is already loaded, for example a 7 GiB one.
- Cleanup: the script deletes both clusters when it exits. Every lab namespace
  (`p12-16-*`) is labelled `restricted`, and every Pod carries the baseline.
- One lab-only setting: etcd on both kind clusters runs with
  `unsafe-no-fsync`, because the clusters are disposable. A crash can lose its
  latest writes. Never copy that setting to a cluster that keeps state.

The recording is run 6 of 6, and it passed all nine checks, one of them weaker
than the check planned (the last bullet). What did not work on the way:

- Run 1 created the worker beside the manager. Its Kueue install ended with
  `Error: context deadline exceeded`, and the Job applies that followed were
  refused by the webhook `mjob.kb.io`. The script now creates the worker at
  step 18 and waits until the webhooks answer a server-side dry run.
- Run 1 also passed `custom-columns` expressions with `[?(@...)]` unquoted
  to `eval`, and the shell stopped on the parenthesis. The commands below
  quote them. A network outage then cut run 1 at the worker download.
- Run 2: Jobs stayed pending with `resource memory unavailable in
  ClusterQueue`. The queues meter only GPUs, but the baseline wants CPU and
  memory requests. `resources.excludeResourcePrefixes: [cpu, memory]` in the
  Kueue configuration fixed it.
- Run 4, on the lab host, failed at the KWOK rollout (`timed out waiting for
  the condition`). The later runs went to a runner.
- The first watch of the lost worker read the Workload of a Job that had
  finished, so the check seemed never to leave Ready. The watch now reads the
  right Workload.
- The check that changed. Run 5 asked whether the worker's quota is released
  once the worker has been gone for longer than `workerLostTimeout`. It
  failed: the queue still showed 2 reserved at 91 seconds. Run 6 replaced it
  with a check that the Workload leaves Ready, because the lab did not observe
  the quota being released. The nine checks in the recording include that
  weaker one, which is not the check the lab planned. Step 22 gives the
  numbers.

### Setup, steps 1 to 3

The team and Kueue namespaces enforce `restricted` before anything runs in
them. This is `p12-16-kueue`. The script applies the same labels to
`p12-16-kwok`, `p12-16-team-a` and `p12-16-team-b`, and to the team namespace
on the worker.

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: p12-16-kueue
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/enforce-version: latest
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/audit-version: latest
    pod-security.kubernetes.io/warn: restricted
    pod-security.kubernetes.io/warn-version: latest
```

The chart's own defaults for the controller carry the baseline
(`controllerManager.manager.podSecurityContext` and
`containerSecurityContext` in its `values.yaml`: `runAsNonRoot`,
`RuntimeDefault`, a read-only root filesystem, no privilege escalation and all
capabilities dropped), so the values below change neither.

The Kueue chart is installed with these values. The Job integration is the
only one on, `excludeResourcePrefixes` is the fix from run 2, and
`workerLostTimeout` is 30 seconds only so that step 22 is short. The default
is 15 minutes.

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
    integrations: {frameworks: ["batch/job"]}
    resources: {excludeResourcePrefixes: ["cpu", "memory"]}
    multiKueue: {workerLostTimeout: 30s}
```

The recording shows the two fake nodes, 4 GPUs each, and the Kueue
controller running with its image by digest. The Pod list also holds the
control plane of the kind cluster:

<!-- gate: output -->
```
NAME         GPUS
kwok-gpu-1   4
kwok-gpu-2   4
# ...
p12-16-kueue         kueue-controller-manager-d4f9cc899-66dmh           true
p12-16-kwok          kwok-controller-5b97cbbb87-v9vlz                   true
registry.k8s.io/kueue/kueue:v0.21.1@sha256:2e8b74146b0fc77b12135413f6e7f081cf525c02cf72966bdb74d8b712cb21cb
```

### Part 1: cohorts, borrowing and the preemption policies

One flavor selects the fake nodes by label and tolerates their taint. Two
ClusterQueues, `p12-16-team-a` and `p12-16-team-b`, share the cohort
`p12-16-fleet` with 4 GPUs each. Both start with `reclaimWithinCohort: Never`
and `withinClusterQueue: Never`. The two `WorkloadPriorityClass` objects are
for step 8.

**Step 4.** The queues, applied with `kubectl apply -f classic.yaml`:

```yaml
apiVersion: kueue.x-k8s.io/v1beta2
kind: ResourceFlavor
metadata: {name: p12-16-gpu}
spec:
  nodeLabels: {type: kwok, group: gpu}
  tolerations: [{key: kwok.x-k8s.io/node, operator: Exists, effect: NoSchedule}]
---
apiVersion: kueue.x-k8s.io/v1beta2
kind: WorkloadPriorityClass
metadata: {name: p12-16-low}
value: 100
---
apiVersion: kueue.x-k8s.io/v1beta2
kind: WorkloadPriorityClass
metadata: {name: p12-16-high}
value: 1000
---
apiVersion: kueue.x-k8s.io/v1beta2
kind: ClusterQueue
metadata: {name: p12-16-team-a}
spec:
  cohortName: p12-16-fleet
  namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: p12-16-team-a}}
  resourceGroups:
    - coveredResources: [nvidia.com/gpu]
      flavors: [{name: p12-16-gpu, resources: [{name: nvidia.com/gpu, nominalQuota: 4}]}]
  preemption: {reclaimWithinCohort: Never, withinClusterQueue: Never}
---
apiVersion: kueue.x-k8s.io/v1beta2
kind: ClusterQueue
metadata: {name: p12-16-team-b}
spec:
  cohortName: p12-16-fleet
  namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: p12-16-team-b}}
  resourceGroups:
    - coveredResources: [nvidia.com/gpu]
      flavors: [{name: p12-16-gpu, resources: [{name: nvidia.com/gpu, nominalQuota: 4}]}]
  preemption: {reclaimWithinCohort: Never, withinClusterQueue: Never}
---
apiVersion: kueue.x-k8s.io/v1beta2
kind: LocalQueue
metadata: {name: gpu, namespace: p12-16-team-a}
spec: {clusterQueue: p12-16-team-a}
---
apiVersion: kueue.x-k8s.io/v1beta2
kind: LocalQueue
metadata: {name: gpu, namespace: p12-16-team-b}
spec: {clusterQueue: p12-16-team-b}
```

`namespaceSelector` is what lets only a team's namespace use its queue. The
listings use two `custom-columns-file` files that the script writes, `cq.cols`
and `wl.cols`: a header line and a JSONPath line each, for the queue status
fields and the Workload conditions. Copy them from the script.

```bash
kubectl get clusterqueue -o custom-columns-file=cq.cols
```

<!-- gate: output -->
```
NAME            COHORT         NOMINAL   RESERVED   BORROWED   ADMITTED   PENDING
p12-16-team-a   p12-16-fleet   4         0          0          0          0
p12-16-team-b   p12-16-fleet   4         0          0          0          0
```

Every Job in the lab comes from one template, shown here as `a1`. It carries
the whole baseline, starts suspended because Kueue unsuspends it on admission,
and asks for GPUs in `limits`, where a device plugin resource goes. Between
Jobs only the name, queue, optional priority class and GPU count change.

```yaml
apiVersion: batch/v1
kind: Job
metadata:
  name: a1
  namespace: p12-16-team-a
  labels: {kueue.x-k8s.io/queue-name: gpu}
spec:
  suspend: true
  backoffLimit: 0
  template:
    spec:
      restartPolicy: Never
      automountServiceAccountToken: false
      securityContext: {runAsNonRoot: true, runAsUser: 65532, runAsGroup: 65532, seccompProfile: {type: RuntimeDefault}}
      containers:
        - name: app
          image: registry.k8s.io/pause@sha256:ee6521f290b2168b6e0935a181d4cff9be1ac3f505666ef0e3c98fae8199917a # 3.10
          securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: [ALL]}}
          resources: {requests: {cpu: 10m, memory: 16Mi}, limits: {memory: 16Mi, nvidia.com/gpu: 2}}
          volumeMounts: [{name: tmp, mountPath: /tmp}]
      volumes: [{name: tmp, emptyDir: {}}]
```

**Step 5.** team-a submits `a1`, `a2` and `a3`, 2 GPUs each. Two fit its
quota of 4. The third borrows 2 GPUs from team-b, which has nothing reserved.

```bash
kubectl apply -f job-a1.yaml   # then job-a2.yaml and job-a3.yaml
kubectl get clusterqueue -o custom-columns-file=cq.cols
kubectl get workloads -A -o custom-columns-file=wl.cols
kubectl get pods -n p12-16-team-a -o custom-columns=NAME:.metadata.name,NODE:.spec.nodeName,PHASE:.status.phase
```

<!-- gate: output -->
```
NAME            COHORT         NOMINAL   RESERVED   BORROWED   ADMITTED   PENDING
p12-16-team-a   p12-16-fleet   4         6          2          3          0
p12-16-team-b   p12-16-fleet   4         0          0          0          0
NS              JOB   QUEUE   PRIORITY   ADMITTED   EVICTED_BECAUSE   PREEMPTED_BECAUSE
p12-16-team-a   a1    gpu     0          True       <none>            <none>
p12-16-team-a   a2    gpu     0          True       <none>            <none>
p12-16-team-a   a3    gpu     0          True       <none>            <none>
NAME       NODE         PHASE
a1-5np4d   kwok-gpu-2   Running
a2-dwrrc   kwok-gpu-2   Running
a3-5qnr7   kwok-gpu-1   Running
check: team-a holds 6 GPUs against a quota of 4: ok
```

`RESERVED` reads 6 and `BORROWED` reads 2: team-a uses more than its nominal
quota, which is the state the next steps test. The Pods sit on the fake nodes
`kwok-gpu-1` and `kwok-gpu-2`, and none of them uses a real card.

**Step 6 (deliberate).** team-b asks for its own 4 GPUs in `b1`, with the
priority class `p12-16-low` (label `kueue.x-k8s.io/priority-class`). Its
`reclaimWithinCohort` is still `Never`, so the Job waits. The wait is the
behaviour on show.

```bash
kubectl apply -f job-b1.yaml
kubectl get workloads -A -o custom-columns-file=wl.cols
kubectl get workloads -n p12-16-team-b -o jsonpath='{.items[0].status.conditions[?(@.type=="QuotaReserved")].message}{"\n"}'
```

<!-- gate: output -->
```
NS              JOB   QUEUE   PRIORITY   ADMITTED   EVICTED_BECAUSE   PREEMPTED_BECAUSE
p12-16-team-a   a1    gpu     0          True       <none>            <none>
p12-16-team-a   a2    gpu     0          True       <none>            <none>
p12-16-team-a   a3    gpu     0          True       <none>            <none>
p12-16-team-b   b1    gpu     100        False      <none>            <none>
couldn't assign flavors to pod set main: insufficient unused quota for nvidia.com/gpu in flavor p12-16-gpu, 2 more needed
```

The message names the gap: 2 more GPUs are needed. Kueue evicts nothing to
make room, and `b1` waits in its queue.

**Step 7.** One field changes. The patch sets `reclaimWithinCohort` to `Any`
on team-b, so it may take back what team-a borrowed.

```bash
kubectl patch clusterqueue p12-16-team-b --type=merge -p '{"spec":{"preemption":{"reclaimWithinCohort":"Any"}}}'
kubectl get clusterqueue -o custom-columns-file=cq.cols
kubectl get workloads -A -o custom-columns-file=wl.cols
kubectl -n p12-16-team-a get workloads -o jsonpath='{range .items[*]}{.metadata.ownerReferences[0].name}{": "}{.status.conditions[?(@.type=="Preempted")].message}{"\n"}{end}'
kubectl -n p12-16-team-a get jobs -o custom-columns=NAME:.metadata.name,SUSPENDED:.spec.suspend,ACTIVE:.status.active
```

<!-- gate: output -->
```
clusterqueue.kueue.x-k8s.io/p12-16-team-b patched
# ...
NAME            COHORT         NOMINAL   RESERVED   BORROWED   ADMITTED   PENDING
p12-16-team-a   p12-16-fleet   4         4          0          2          1
p12-16-team-b   p12-16-fleet   4         4          0          1          0
NS              JOB   QUEUE   PRIORITY   ADMITTED   EVICTED_BECAUSE   PREEMPTED_BECAUSE
p12-16-team-a   a1    gpu     0          False      Preempted         InCohortReclamation
p12-16-team-a   a2    gpu     0          True       <none>            <none>
p12-16-team-a   a3    gpu     0          True       <none>            <none>
p12-16-team-b   b1    gpu     100        True       <none>            <none>
a1: Preempted to accommodate a workload (UID: 0850e50d-144a-492b-8b24-5a1e3e8dfa06, JobUID: aa8698bd-aaa4-45ae-b910-61b79a0dde6d) due to reclamation within the cohort; preemptor path: /p12-16-fleet/p12-16-team-b; preemptee path: /p12-16-fleet/p12-16-team-a
a2:
a3:
NAME   SUSPENDED   ACTIVE
a1     true        <none>
a2     false       1
a3     false       1
check: team-b reclaimed its 4 GPUs: ok
check: team-a is back at its quota of 4: ok
```

Kueue evicted `a1`, one of team-a's three equal Jobs, with the reason
`InCohortReclamation`. team-a is back at its quota of 4 and team-b runs `b1`.
The message at the end of the `a1:` line is the record of the decision: it
names the preemptor's Workload UID and JobUID, and the two queue paths. `a1`
is suspended with no active Pods, and it is not deleted. a2 and a3 keep
running.

**Step 8.** Preemption inside one queue. The patch sets `withinClusterQueue`
to `LowerPriority` on team-b, then team-b submits `b2` with the priority class
`p12-16-high` (1000), which needs all 4 of its GPUs.

The script deletes team-a's `a3` first and does not print the deletion. It
frees 2 of team-a's GPUs, so what happens to team-a's evicted `a1` later
matches the recording only if you delete `a3` as well.

```bash
kubectl patch clusterqueue p12-16-team-b --type=merge -p '{"spec":{"preemption":{"withinClusterQueue":"LowerPriority"}}}'
kubectl delete job a3 -n p12-16-team-a
kubectl apply -f job-b2.yaml
kubectl get workloads -n p12-16-team-b -o custom-columns-file=wl.cols
kubectl -n p12-16-team-b get workloads -o jsonpath='{range .items[*]}{.metadata.ownerReferences[0].name}{": "}{.status.conditions[?(@.type=="Preempted")].message}{"\n"}{end}'
```

<!-- gate: output -->
```
clusterqueue.kueue.x-k8s.io/p12-16-team-b patched
# ...
job.batch/b2 created
# ...
NS              JOB   QUEUE   PRIORITY   ADMITTED   EVICTED_BECAUSE   PREEMPTED_BECAUSE
p12-16-team-b   b1    gpu     100        False      Preempted         InClusterQueue
p12-16-team-b   b2    gpu     1000       True       <none>            <none>
b1: Preempted to accommodate a workload (UID: 8fcd7996-3409-451f-bde9-3634305d0eb9, JobUID: 6976bb7c-bb5d-4d01-8512-e9e9845b81c1) due to prioritization in the ClusterQueue; preemptor path: /p12-16-fleet/p12-16-team-b; preemptee path: /p12-16-fleet/p12-16-team-b
b2:
check: the high-priority Job runs and the low-priority one waits: ok
```

`b2` took the GPUs of `b1`. The reason is `InClusterQueue`, not
`InCohortReclamation`, and both the preemptor and preemptee paths read team-b:
the eviction came from inside one queue.

### Part 2: the same flood under classic preemption and under fair sharing

Part 2 uses a second cohort, `p12-16-fair`. The script deletes the Part 1
queues and applies three ClusterQueues. `p12-16-fair-a` and `p12-16-fair-b`
have a nominal quota of 2 each and `reclaimWithinCohort: Any`.
`p12-16-fair-pool` holds 4 GPUs for a namespace that does not exist, so
nobody asks for them and they are free to borrow. Each team gets a LocalQueue
named `fair`.

**Step 9.** Setup, applied with `kubectl apply -f fair.yaml`. It prints
nothing.

```yaml
apiVersion: kueue.x-k8s.io/v1beta2
kind: ClusterQueue
metadata: {name: p12-16-fair-a}
spec:
  cohortName: p12-16-fair
  namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: p12-16-team-a}}
  resourceGroups:
    - coveredResources: [nvidia.com/gpu]
      flavors: [{name: p12-16-gpu, resources: [{name: nvidia.com/gpu, nominalQuota: 2}]}]
  preemption: {reclaimWithinCohort: Any, withinClusterQueue: Never}
---
apiVersion: kueue.x-k8s.io/v1beta2
kind: ClusterQueue
metadata: {name: p12-16-fair-b}
spec:
  cohortName: p12-16-fair
  namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: p12-16-team-b}}
  resourceGroups:
    - coveredResources: [nvidia.com/gpu]
      flavors: [{name: p12-16-gpu, resources: [{name: nvidia.com/gpu, nominalQuota: 2}]}]
  preemption: {reclaimWithinCohort: Any, withinClusterQueue: Never}
---
apiVersion: kueue.x-k8s.io/v1beta2
kind: ClusterQueue
metadata: {name: p12-16-fair-pool}
spec:
  cohortName: p12-16-fair
  namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: p12-16-nobody}}
  resourceGroups:
    - coveredResources: [nvidia.com/gpu]
      flavors: [{name: p12-16-gpu, resources: [{name: nvidia.com/gpu, nominalQuota: 4}]}]
---
apiVersion: kueue.x-k8s.io/v1beta2
kind: LocalQueue
metadata: {name: fair, namespace: p12-16-team-a}
spec: {clusterQueue: p12-16-fair-a}
---
apiVersion: kueue.x-k8s.io/v1beta2
kind: LocalQueue
metadata: {name: fair, namespace: p12-16-team-b}
spec: {clusterQueue: p12-16-fair-b}
```

**Step 10.** Classic preemption. team-a submits `ca1` to `ca4`, 2 GPUs each,
and waits until it holds all 8. team-b then submits `cb1` to `cb4`, also 2
GPUs each, and the script waits for the cohort to settle.

```bash
kubectl apply -f job-ca1.yaml   # then ca2 to ca4 for team-a, cb1 to cb4 for team-b
kubectl get clusterqueue -o custom-columns-file=cq.cols
kubectl get workloads -A -o custom-columns-file=wl.cols
```

<!-- gate: output -->
```
NAME               COHORT        NOMINAL   RESERVED   BORROWED   ADMITTED   PENDING
p12-16-fair-a      p12-16-fair   2         6          4          3          1
p12-16-fair-b      p12-16-fair   2         2          0          1          3
p12-16-fair-pool   p12-16-fair   4         0          0          0          0
NS              JOB   QUEUE   PRIORITY   ADMITTED   EVICTED_BECAUSE   PREEMPTED_BECAUSE
p12-16-team-a   ca1   fair    0          True       <none>            <none>
p12-16-team-a   ca2   fair    0          True       <none>            <none>
p12-16-team-a   ca3   fair    0          False      Preempted         InCohortReclamation
p12-16-team-a   ca4   fair    0          True       <none>            <none>
p12-16-team-b   cb1   fair    0          True       <none>            <none>
p12-16-team-b   cb2   fair    0          <none>     <none>            <none>
p12-16-team-b   cb3   fair    0          False      <none>            <none>
p12-16-team-b   cb4   fair    0          <none>     <none>            <none>
classic result: team-a 6 GPUs, team-b 2 GPUs
```

team-b got back its nominal 2 and no more. `ca3` was evicted with
`InCohortReclamation`, and team-a keeps 6 GPUs, 4 of them borrowed, while
three of team-b's Jobs wait. team-b was at 2 after one reclaim. `cb2` to `cb4`
would each need to borrow, and `borrowWithinCohort` is `Never`, so they wait.
The victim order is not why team-b stopped at 2.

**Step 11.** Fair sharing is one stanza of the Kueue configuration. The script
turns it on by adding one line to the chart values and upgrading the release,
which moves it to revision 2: `fairSharing: {preemptionStrategies:
[LessThanOrEqualToFinalShare, LessThanInitialShare]}` under the
`Configuration`. Then it greps the rendered ConfigMap.

```bash
kubectl -n p12-16-kueue get configmap kueue-manager-config -o jsonpath='{.data.controller_manager_config\.yaml}' | grep -A2 fairSharing
```

<!-- gate: output -->
```
# ...
REVISION: 2
the Kueue webhooks answer on kind-p12-16-mgr
# ...
fairSharing:
  preemptionStrategies:
  - LessThanOrEqualToFinalShare
```

The `-A2` stops after two lines, so only the first of the two strategies the
script sets is on screen.

**Step 12.** The same flood under fair sharing, with fresh Jobs `fa1` to `fa4`
and `fb1` to `fb4`. The script samples both shares while the cohort settles.
`t0` is the start of the sampling loop.

```bash
t0=$SECONDS
for i in 1 2 3 4 5 6; do printf 't+%ss ' $((SECONDS-t0)); kubectl get clusterqueue p12-16-fair-a p12-16-fair-b -o jsonpath='{range .items[*]}{.metadata.name}{" reserved="}{.status.flavorsReservation[0].resources[0].total}{" share="}{.status.fairSharing.weightedShare}{"  "}{end}{"\n"}'; sleep 8; done
kubectl get clusterqueue -o custom-columns-file=cq.cols
kubectl get workloads -A -o custom-columns-file=wl.cols
```

<!-- gate: output -->
```
t+0s p12-16-fair-a reserved=8 share=750  p12-16-fair-b reserved=0 share=
t+9s p12-16-fair-a reserved=4 share=250  p12-16-fair-b reserved=4 share=250
t+17s p12-16-fair-a reserved=4 share=250  p12-16-fair-b reserved=4 share=250
# ...
t+41s p12-16-fair-a reserved=4 share=250  p12-16-fair-b reserved=4 share=250
# ...
NAME               COHORT        NOMINAL   RESERVED   BORROWED   ADMITTED   PENDING
p12-16-fair-a      p12-16-fair   2         4          2          2          2
p12-16-fair-b      p12-16-fair   2         4          2          2          2
p12-16-fair-pool   p12-16-fair   4         0          0          0          0
NS              JOB   QUEUE   PRIORITY   ADMITTED   EVICTED_BECAUSE   PREEMPTED_BECAUSE
p12-16-team-a   fa1   fair    0          True       <none>            <none>
p12-16-team-a   fa2   fair    0          False      Preempted         InCohortFairSharing
p12-16-team-a   fa3   fair    0          False      Preempted         InCohortReclamation
p12-16-team-a   fa4   fair    0          True       <none>            <none>
p12-16-team-b   fb1   fair    0          True       <none>            <none>
p12-16-team-b   fb2   fair    0          False      <none>            <none>
p12-16-team-b   fb3   fair    0          <none>     <none>            <none>
p12-16-team-b   fb4   fair    0          True       <none>            <none>
fair sharing result: team-a 4 GPUs, team-b 4 GPUs (classic: 6 and 2)
check: fair sharing leaves team-b more GPUs than classic preemption did: ok
```

The first sample reads 750 for team-a, which holds all 8 GPUs, and no share
for team-b, which holds none. By the 9 second sample both read 250 and each
holds 4 GPUs, and the number holds to the end of the window. Under fair
sharing each team ends with 4 where classic preemption left team-b with 2.
Two of team-a's Jobs were evicted: `fa2` with `InCohortFairSharing` and `fa3`
with `InCohortReclamation`. The share is a bare integer in the
output, and it fits the definition. The two fair queues have a nominal 2 each,
and a pool queue with no Jobs adds 4, so the cohort lends 8 GPUs. At the
first sample team-a holds 8, which is 6 above nominal, and 6 of 8 is 750. At
4 GPUs it is 2 above nominal, and 2 of 8 is 250. Team-b held none and reads
no share. The definition is from the
[metrics reference][kq-metrics], and the arithmetic is the lab's reading of it.

**Step 13.** A weight of 3 on team-b, set while team-b still has Jobs waiting.

```bash
kubectl patch clusterqueue p12-16-fair-b --type=merge -p '{"spec":{"fairSharing":{"weight":"3"}}}'
t0=$SECONDS
for i in 1 2 3 4 5; do printf 't+%ss ' $((SECONDS-t0)); kubectl get clusterqueue p12-16-fair-a p12-16-fair-b -o jsonpath='{range .items[*]}{.metadata.name}{" reserved="}{.status.flavorsReservation[0].resources[0].total}{" share="}{.status.fairSharing.weightedShare}{"  "}{end}{"\n"}'; sleep 10; done
kubectl get workloads -A -o custom-columns-file=wl.cols
```

<!-- gate: output -->
```
clusterqueue.kueue.x-k8s.io/p12-16-fair-b patched
# ...
t+0s p12-16-fair-a reserved=4 share=250  p12-16-fair-b reserved=4 share=84
t+10s p12-16-fair-a reserved=2 share=0  p12-16-fair-b reserved=6 share=167
# ...
t+40s p12-16-fair-a reserved=2 share=0  p12-16-fair-b reserved=6 share=167
# ...
NS              JOB   QUEUE   PRIORITY   ADMITTED   EVICTED_BECAUSE   PREEMPTED_BECAUSE
p12-16-team-a   fa1   fair    0          False      Preempted         InCohortFairSharing
p12-16-team-a   fa2   fair    0          False      Preempted         InCohortFairSharing
p12-16-team-a   fa3   fair    0          False      Preempted         InCohortReclamation
p12-16-team-a   fa4   fair    0          True       <none>            <none>
p12-16-team-b   fb1   fair    0          True       <none>            <none>
p12-16-team-b   fb2   fair    0          True       <none>            <none>
p12-16-team-b   fb3   fair    0          False      <none>            <none>
p12-16-team-b   fb4   fair    0          True       <none>            <none>
```

At the first sample, with the weight just set, team-b reads 84 while holding
the same 4 GPUs that read 250 a moment before, and team-a still reads 250.
Within 10 seconds the allocation moves. team-a holds 2 GPUs and reads 0,
team-b holds 6 and reads 167, and both stay put to the last sample at 40
seconds. `fa1` and `fa2` were evicted with `InCohortFairSharing`, and team-b
now runs `fb1`, `fb2` and `fb4`. The weight moved GPUs without touching either
team's nominal quota.

The numbers fit the definition again. Team-b's weight is 3, so at 4 GPUs its
250 becomes 250 / 3, which reads 84. At 6 GPUs it is 4 above nominal, 4 of 8
is 500, and 500 / 3 reads 167. Kueue rounds the share up, so 83.33 reads 84
and 166.67 reads 167. Team-a at 2 GPUs is at its nominal quota and
reads 0.

### Part 3: an admission check that waits for capacity

A Workload can hold its quota and still not run, because an admission check
holds it back. Here the check is a `ProvisioningRequest`. In a real cluster an
autoscaler answers the request. This lab has none, so you play its part by
writing the answer into the request's status yourself.

**Step 14.** The config, the check and a ClusterQueue that lists the check,
applied with `kubectl apply -f prov.yaml`. The retry numbers are 1, 5 and 60 so
that a retry fits in a step. The queue has no cohort, because the point here
is the check.

```yaml
apiVersion: kueue.x-k8s.io/v1beta2
kind: ProvisioningRequestConfig
metadata: {name: p12-16-prov}
spec:
  provisioningClassName: check-capacity.autoscaling.x-k8s.io
  managedResources: [nvidia.com/gpu]
  retryStrategy: {backoffLimitCount: 1, backoffBaseSeconds: 5, backoffMaxSeconds: 60}
---
apiVersion: kueue.x-k8s.io/v1beta2
kind: AdmissionCheck
metadata: {name: p12-16-capacity}
spec:
  controllerName: kueue.x-k8s.io/provisioning-request
  parameters: {apiGroup: kueue.x-k8s.io, kind: ProvisioningRequestConfig, name: p12-16-prov}
---
apiVersion: kueue.x-k8s.io/v1beta2
kind: ClusterQueue
metadata: {name: p12-16-prov}
spec:
  namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: p12-16-team-a}}
  resourceGroups:
    - coveredResources: [nvidia.com/gpu]
      flavors: [{name: p12-16-gpu, resources: [{name: nvidia.com/gpu, nominalQuota: 4}]}]
  admissionChecksStrategy:
    admissionChecks: [{name: p12-16-capacity}]
---
apiVersion: kueue.x-k8s.io/v1beta2
kind: LocalQueue
metadata: {name: prov, namespace: p12-16-team-a}
spec: {clusterQueue: p12-16-prov}
```

```bash
kubectl get admissionchecks.kueue.x-k8s.io -o 'custom-columns=NAME:.metadata.name,CONTROLLER:.spec.controllerName,ACTIVE:.status.conditions[?(@.type=="Active")].status'
```

<!-- gate: output -->
```
NAME              CONTROLLER                            ACTIVE
p12-16-capacity   kueue.x-k8s.io/provisioning-request   True
```

**Step 15.** Job `g1` asks for 2 GPUs through the `prov` queue. It gets its
quota, and it does not run.

```bash
kubectl apply -f job-g1.yaml
kubectl get workloads -n p12-16-team-a -o 'custom-columns=JOB:.metadata.ownerReferences[0].name,QUOTA:.status.conditions[?(@.type=="QuotaReserved")].status,ADMITTED:.status.conditions[?(@.type=="Admitted")].status,CHECK:.status.admissionChecks[0].name,STATE:.status.admissionChecks[0].state'
kubectl get clusterqueue p12-16-prov -o custom-columns=NAME:.metadata.name,RESERVED:.status.flavorsReservation[0].resources[0].total,ADMITTED:.status.admittedWorkloads
kubectl -n p12-16-team-a get provisioningrequests.autoscaling.x-k8s.io
kubectl -n p12-16-team-a get job g1 -o custom-columns=NAME:.metadata.name,SUSPENDED:.spec.suspend
kubectl -n p12-16-team-a get pods
```

<!-- gate: output -->
```
JOB   QUOTA   ADMITTED   CHECK             STATE
g1    True    False      p12-16-capacity   Pending
NAME          RESERVED   ADMITTED
p12-16-prov   2          0
NAME                             AGE
job-g1-a8581-p12-16-capacity-1   2s
NAME   SUSPENDED
g1     true
No resources found in p12-16-team-a namespace.
```

The quota is reserved (`RESERVED 2`) and nothing is admitted, because the check
is Pending. Kueue created the request `job-g1-a8581-p12-16-capacity-1`, the
Job is still suspended and no Pod exists.

**Step 16.** The status patch plays the autoscaler. It writes a `Provisioned`
condition into the request's status subresource, which is why the flag
`--subresource=status` is there. A real autoscaler writes the same condition
once it has the nodes. The request names in the `patch_pr` calls
(`job-g1-a8581-...` here and `job-g2-c2c73-...` in step 17) are generated for
each run. Use the request name your own listing shows, because the suffix
differs.

```bash
patch_pr() { # NAME TYPE REASON
  kubectl -n p12-16-team-a patch provisioningrequests.autoscaling.x-k8s.io "$1" --subresource=status --type=merge \
    -p "{\"status\":{\"conditions\":[{\"type\":\"$2\",\"status\":\"True\",\"reason\":\"$3\",\"message\":\"set by hand in the lab\",\"lastTransitionTime\":\"$(date -u +%FT%TZ)\"}]}}"
}
patch_pr job-g1-a8581-p12-16-capacity-1 Provisioned CapacityAvailable
kubectl get workloads -n p12-16-team-a -o 'custom-columns=JOB:.metadata.ownerReferences[0].name,ADMITTED:.status.conditions[?(@.type=="Admitted")].status,STATE:.status.admissionChecks[0].state'
kubectl -n p12-16-team-a get job g1 -o custom-columns=NAME:.metadata.name,SUSPENDED:.spec.suspend,ACTIVE:.status.active
kubectl -n p12-16-team-a get pods -o custom-columns=NAME:.metadata.name,NODE:.spec.nodeName,PHASE:.status.phase
```

<!-- gate: output -->
```
provisioningrequest.autoscaling.x-k8s.io/job-g1-a8581-p12-16-capacity-1 patched
# ...
JOB   ADMITTED   STATE
g1    True       Ready
NAME   SUSPENDED   ACTIVE
g1     false       1
NAME       NODE         PHASE
g1-d7btd   kwok-gpu-2   Running
check: the Job runs once the check is Ready: ok
```

The check is Ready, the Workload is admitted, and the Job is unsuspended with
its Pod `Running` on the fake node `kwok-gpu-2`. The Job waited on the check
and started only when it was Ready.

**Step 17 (deliberate).** The other answer. A second Job `g2` asks for 2 GPUs,
and the script fails its request on purpose with the same function and
`Failed` in place of `Provisioned`.

```bash
kubectl apply -f job-g2.yaml
patch_pr job-g2-c2c73-p12-16-capacity-1 Failed CapacityNotFound
kubectl get clusterqueue p12-16-prov -o custom-columns=NAME:.metadata.name,RESERVED:.status.flavorsReservation[0].resources[0].total,ADMITTED:.status.admittedWorkloads
kubectl get workloads -n p12-16-team-a -o 'custom-columns=JOB:.metadata.ownerReferences[0].name,ADMITTED:.status.conditions[?(@.type=="Admitted")].status,STATE:.status.admissionChecks[0].state'
kubectl -n p12-16-team-a get provisioningrequests.autoscaling.x-k8s.io
```

<!-- gate: output -->
```
provisioningrequest.autoscaling.x-k8s.io/job-g2-c2c73-p12-16-capacity-1 patched
# ...
NAME          RESERVED   ADMITTED
p12-16-prov   2          1
JOB   ADMITTED   STATE
g1    True       Ready
g2    False      Pending
# ...
NAME                             AGE
job-g1-a8581-p12-16-capacity-1   18s
job-g2-c2c73-p12-16-capacity-2   10s
```

Failing the request gave the quota back. The queue reserves 2 GPUs, for `g1`
only, and `g2` is Pending again. Kueue then created a second request for `g2`,
named `...-capacity-2`, and the failed `...-capacity-1` is gone. The lab shows
the mechanism, not a real autoscaler: a request is only as honest as whatever
writes its conditions.

### Part 4: MultiKueue, and the worker lost

Part 4 adds a second kind cluster, the worker, and dispatches Jobs to it from
the manager. The script creates the worker after the manager, installs KWOK
and Kueue on it with the same restricted namespaces, and reports:

<!-- gate: output -->
```
the worker was ready after 29 seconds
# ...
the Kueue webhooks answer on kind-p12-16-wrk
```

**Step 18.** The worker gets a flavor, a ClusterQueue and a LocalQueue `mk`
that match the names the manager will use, plus one ServiceAccount for the
manager. It sets `automountServiceAccountToken: false`, so the account's
token is minted on demand for the kubeconfig and is not mounted into any Pod.
The ClusterRole holds what the lab needed and no more: Jobs and Workloads, and
read access to the queue objects.

```yaml
apiVersion: kueue.x-k8s.io/v1beta2
kind: ResourceFlavor
metadata: {name: p12-16-gpu}
spec:
  nodeLabels: {type: kwok, group: gpu}
  tolerations: [{key: kwok.x-k8s.io/node, operator: Exists, effect: NoSchedule}]
---
apiVersion: kueue.x-k8s.io/v1beta2
kind: ClusterQueue
metadata: {name: p12-16-worker}
spec:
  namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: p12-16-team-a}}
  resourceGroups:
    - coveredResources: [nvidia.com/gpu]
      flavors: [{name: p12-16-gpu, resources: [{name: nvidia.com/gpu, nominalQuota: 4}]}]
---
apiVersion: kueue.x-k8s.io/v1beta2
kind: LocalQueue
metadata: {name: mk, namespace: p12-16-team-a}
spec: {clusterQueue: p12-16-worker}
---
apiVersion: v1
kind: ServiceAccount
metadata: {name: multikueue-sa, namespace: p12-16-kueue}
automountServiceAccountToken: false
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata: {name: p12-16-multikueue}
rules:
  - {apiGroups: [batch], resources: [jobs], verbs: [create, delete, get, list, watch]}
  - {apiGroups: [batch], resources: [jobs/status], verbs: [get]}
  - {apiGroups: [kueue.x-k8s.io], resources: [workloads], verbs: [create, delete, get, list, watch, update, patch]}
  - {apiGroups: [kueue.x-k8s.io], resources: [workloads/status], verbs: [get, update, patch]}
  - {apiGroups: [kueue.x-k8s.io], resources: [clusterqueues, localqueues, resourceflavors], verbs: [get, list, watch]}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata: {name: p12-16-multikueue}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: p12-16-multikueue}
subjects: [{kind: ServiceAccount, name: multikueue-sa, namespace: p12-16-kueue}]
```

The kubeconfig for the manager uses the worker's address on the kind network
(its container name), the worker's CA and a one-hour token. The file is
written with mode 600:

```bash
kubectl --context kind-p12-16-wrk config view --raw --minify -o jsonpath='{.clusters[0].cluster.certificate-authority-data}' | base64 -d >worker-ca.crt
tok=$(kubectl --context kind-p12-16-wrk -n p12-16-kueue create token multikueue-sa --duration 1h)
kubectl config --kubeconfig=worker.kubeconfig set-cluster worker --server="https://p12-16-wrk-control-plane:6443" --certificate-authority=worker-ca.crt --embed-certs=true
kubectl config --kubeconfig=worker.kubeconfig set-credentials multikueue-sa --token="$tok"
kubectl config --kubeconfig=worker.kubeconfig set-context worker --cluster=worker --user=multikueue-sa
kubectl config --kubeconfig=worker.kubeconfig use-context worker
chmod 600 worker.kubeconfig
```

Before the manager gets the file, the script asks the worker what the account
may do. These are the five checks the Threats table calls for:

```bash
kubectl --context kind-p12-16-wrk auth can-i create jobs.batch -n p12-16-team-a --as system:serviceaccount:p12-16-kueue:multikueue-sa
kubectl --context kind-p12-16-wrk auth can-i create workloads.kueue.x-k8s.io -n p12-16-team-a --as system:serviceaccount:p12-16-kueue:multikueue-sa
kubectl --context kind-p12-16-wrk auth can-i get secrets -n p12-16-team-a --as system:serviceaccount:p12-16-kueue:multikueue-sa
kubectl --context kind-p12-16-wrk auth can-i create clusterroles.rbac.authorization.k8s.io --as system:serviceaccount:p12-16-kueue:multikueue-sa
kubectl --context kind-p12-16-wrk auth can-i delete nodes --as system:serviceaccount:p12-16-kueue:multikueue-sa
```

<!-- gate: output -->
```
yes
yes
no
Warning: resource 'clusterroles' is not namespace scoped in group 'rbac.authorization.k8s.io'
no
Warning: resource 'nodes' is not namespace scoped
no
check: the worker credential cannot read Secrets: ok
```

The credential can create Jobs and Workloads. The role is bound with a
ClusterRoleBinding, which applies in every namespace
([RBAC][k8s-rbac]), so this is cluster-wide create on Jobs and Workloads and
read on the queues. The five checks use the team namespace or cluster-scoped
kinds, so none of them tests another namespace. The lab did not run
`kubectl auth can-i create jobs.batch -n kube-system` with the same account.
A binding that is cluster-wide answers yes there, and you can run it against
your own worker. A Job create is code execution on the worker: whoever holds
the kubeconfig can run arbitrary Pods in any namespace that the Pod Security
default does not cover. The upstream MultiKueue setup page also uses a
ClusterRoleBinding. The credential cannot read Secrets, create ClusterRoles or
delete Nodes. The Secrets answer
matters most: a credential that can read Secrets on the worker can read
whatever other credentials the worker holds. kubectl warns for ClusterRoles
and Nodes because they are cluster-scoped. Those two answers show that the
account has no cluster-wide write on those kinds. They do not list its full
rights, and `kubectl auth can-i --list` would do that.

In production, to narrow the credential, bind `jobs` and `workloads` with a
RoleBinding in each team namespace, and keep the ClusterRoleBinding for
reading the queues only. The lab did not test that split. MultiKueue watches
Jobs and Workloads, and a namespaced grant may not be enough for those
watches, so try it on a test worker before you rely on it.

**Step 19.** On the manager: the Secret, the `MultiKueueCluster`, the
`MultiKueueConfig`, the check and a queue that lists it. The `p12-16-remote`
flavor has no node labels, because the Pods run on the worker.

```bash
kubectl -n p12-16-kueue create secret generic worker-kubeconfig --from-file=kubeconfig=worker.kubeconfig
kubectl apply -f mk.yaml
```

```yaml
apiVersion: kueue.x-k8s.io/v1beta2
kind: MultiKueueCluster
metadata: {name: p12-16-worker}
spec:
  clusterSource:
    kubeConfig: {locationType: Secret, location: worker-kubeconfig}
---
apiVersion: kueue.x-k8s.io/v1beta2
kind: MultiKueueConfig
metadata: {name: p12-16-workers}
spec: {clusters: [p12-16-worker]}
---
apiVersion: kueue.x-k8s.io/v1beta2
kind: AdmissionCheck
metadata: {name: p12-16-multikueue}
spec:
  controllerName: kueue.x-k8s.io/multikueue
  parameters: {apiGroup: kueue.x-k8s.io, kind: MultiKueueConfig, name: p12-16-workers}
---
apiVersion: kueue.x-k8s.io/v1beta2
kind: ResourceFlavor
metadata: {name: p12-16-remote}
---
apiVersion: kueue.x-k8s.io/v1beta2
kind: ClusterQueue
metadata: {name: p12-16-mk}
spec:
  namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: p12-16-team-a}}
  resourceGroups:
    - coveredResources: [nvidia.com/gpu]
      flavors: [{name: p12-16-remote, resources: [{name: nvidia.com/gpu, nominalQuota: 4}]}]
  admissionChecksStrategy:
    admissionChecks: [{name: p12-16-multikueue}]
---
apiVersion: kueue.x-k8s.io/v1beta2
kind: LocalQueue
metadata: {name: mk, namespace: p12-16-team-a}
spec: {clusterQueue: p12-16-mk}
```

```bash
kubectl get multikueuecluster p12-16-worker -o 'custom-columns=NAME:.metadata.name,ACTIVE:.status.conditions[?(@.type=="Active")].status,REASON:.status.conditions[?(@.type=="Active")].reason'
kubectl get admissionchecks.kueue.x-k8s.io p12-16-multikueue -o 'custom-columns=NAME:.metadata.name,ACTIVE:.status.conditions[?(@.type=="Active")].status'
```

<!-- gate: output -->
```
secret/worker-kubeconfig created
# ...
NAME            ACTIVE   REASON
p12-16-worker   True     Active
NAME                ACTIVE
p12-16-multikueue   True
check: the manager reaches the worker: ok
```

**Step 20.** Job `m1` goes to the manager's `mk` queue and asks for 2 GPUs.

```bash
kubectl apply -f job-m1.yaml
kubectl -n p12-16-team-a get job m1 -o jsonpath='managedBy={.spec.managedBy}{"\n"}'
kubectl -n p12-16-team-a get job m1 -o 'custom-columns=NAME:.metadata.name,SUSPENDED:.spec.suspend,SUCCEEDED:.status.succeeded,COMPLETE:.status.conditions[?(@.type=="Complete")].status'
kubectl -n p12-16-team-a get workloads -o 'custom-columns=JOB:.metadata.ownerReferences[0].name,ADMITTED:.status.conditions[?(@.type=="Admitted")].status,CHECK:.status.admissionChecks[0].state,MESSAGE:.status.admissionChecks[0].message'
kubectl -n p12-16-team-a get pods
```

<!-- gate: output -->
```
managedBy=kueue.x-k8s.io/multikueue
NAME   SUSPENDED   SUCCEEDED   COMPLETE
m1     false       1           True
JOB   ADMITTED   CHECK   MESSAGE
m1    True       Ready   The workload was admitted on "p12-16-worker"
No resources found in p12-16-team-a namespace.
```

The manager shows `m1` finished, with one succeeded Pod and `Complete` true,
and the Job is not suspended. The manager has no Pod for it, since the Pod ran
on the worker, and the Workload's check message names the cluster that took
the Job. A look at the worker afterwards finds no Job and no Workload, because
Kueue deletes the remote objects when the Job finishes:

```bash
kubectl --context kind-p12-16-wrk -n p12-16-team-a get jobs,workloads
```

<!-- gate: output -->
```
No resources found in p12-16-team-a namespace.
```

KWOK completes a Job's Pods at once, so a second Job would finish before it
could be watched. The script deletes the KWOK Stage `pod-complete` on the
worker, then submits `m2`, which keeps running:

```bash
kubectl --context kind-p12-16-wrk delete stage.kwok.x-k8s.io pod-complete
kubectl apply -f job-m2.yaml
kubectl -n p12-16-team-a get job m2 -o custom-columns=NAME:.metadata.name,SUSPENDED:.spec.suspend,ACTIVE:.status.active,READY:.status.ready
kubectl -n p12-16-team-a get pods
kubectl --context kind-p12-16-wrk -n p12-16-team-a get job,pods -o wide
kubectl get clusterqueue p12-16-mk -o custom-columns=NAME:.metadata.name,RESERVED:.status.flavorsReservation[0].resources[0].total,ADMITTED:.status.admittedWorkloads
```

<!-- gate: output -->
```
stage.kwok.x-k8s.io "pod-complete" deleted
# ...
NAME   SUSPENDED   ACTIVE   READY
m2     false       1        1
No resources found in p12-16-team-a namespace.
# ...
NAME           READY   STATUS    RESTARTS   AGE   IP           NODE          NOMINATED NODE   READINESS GATES
pod/m2-j5v8v   1/1     Running   0          6s    10.244.1.1   kwok-gpu-w1   <none>           <none>
NAME        RESERVED   ADMITTED
p12-16-mk   2          1
```

The manager's `m2` is active with one ready Pod and no Pod of its own. Its
one Pod is on the worker, on the node `kwok-gpu-w1`. The wide Job line, which
holds the Job's controller UID, is left out above.

**Step 21.** The footprint of the two clusters, before the worker is lost:

```bash
docker stats --no-stream --format '{{.Name}}: {{.MemUsage}}' p12-16-mgr-control-plane p12-16-wrk-control-plane
head -1 /proc/pressure/memory 2>/dev/null || echo 'PSI memory: not available on this host'
```

<!-- gate: output -->
```
p12-16-mgr-control-plane: 854.6MiB / 15.61GiB
p12-16-wrk-control-plane: 835.6MiB / 15.61GiB
some avg10=0.00 avg60=0.00 avg300=0.00 total=10
```

These are the numbers from this run on a 16 GiB runner. They are not a sizing
guide.

**Step 22 (deliberate).** The script deletes the worker cluster while `m2`
runs on it, then samples the manager every 10 seconds, with
`workerLostTimeout` at 30 seconds.

```bash
kind delete cluster --name p12-16-wrk
t0=$SECONDS
for i in 1 2 3 4 5 6 7 8 9 10; do printf 't+%ss ' $((SECONDS-t0)); kubectl get multikueuecluster p12-16-worker -o jsonpath='active={.status.conditions[?(@.type=="Active")].status}'; kubectl -n p12-16-team-a get workloads -o jsonpath='{range .items[*]}{"  "}{.metadata.ownerReferences[0].name}{": admitted="}{.status.conditions[?(@.type=="Admitted")].status}{" check="}{.status.admissionChecks[0].state}{end}'; kubectl get clusterqueue p12-16-mk -o jsonpath='  reserved={.status.flavorsReservation[0].resources[0].total}{"\n"}'; sleep 10; done
```

<!-- gate: output -->
```
Deleting cluster "p12-16-wrk" ...
Deleted nodes: ["p12-16-wrk-control-plane"]
# ...
t+0s active=False  m1: admitted=True check=Ready  m2: admitted=True check=Ready  reserved=2
t+10s active=False  m1: admitted=True check=Ready  m2: admitted=True check=Ready  reserved=2
t+20s active=False  m1: admitted=True check=Ready  m2: admitted=True check=Ready  reserved=2
t+30s active=False  m1: admitted=True check=Ready  m2: admitted=True check=Pending  reserved=2
t+40s active=False  m1: admitted=True check=Ready  m2: admitted=True check=Pending  reserved=2
# ...
t+91s active=False  m1: admitted=True check=Ready  m2: admitted=True check=Pending  reserved=2
```

Then it reads the reason of the Active condition, the Workloads, the Job and
the queue:

```bash
kubectl get multikueuecluster p12-16-worker -o jsonpath='{.status.conditions[?(@.type=="Active")].reason}: {.status.conditions[?(@.type=="Active")].message}{"\n"}'
kubectl -n p12-16-team-a get workloads -o 'custom-columns=JOB:.metadata.ownerReferences[0].name,ADMITTED:.status.conditions[?(@.type=="Admitted")].status,CHECK:.status.admissionChecks[0].state,MESSAGE:.status.admissionChecks[0].message'
kubectl -n p12-16-team-a get job m2 -o custom-columns=NAME:.metadata.name,SUSPENDED:.spec.suspend,ACTIVE:.status.active
kubectl get clusterqueue p12-16-mk -o custom-columns=NAME:.metadata.name,RESERVED:.status.flavorsReservation[0].resources[0].total,ADMITTED:.status.admittedWorkloads,PENDING:.status.pendingWorkloads
```

<!-- gate: output -->
```
# ...
JOB   ADMITTED   CHECK     MESSAGE
m1    True       Ready     The workload was admitted on "p12-16-worker"
m2    True       Pending   Reset to Pending after eviction. Previously: Retry
NAME   SUSPENDED   ACTIVE
m2     true        1
NAME        RESERVED   ADMITTED   PENDING
p12-16-mk   2          1          0
check: the Workload leaves Ready once the worker has been gone for longer than workerLostTimeout: ok
```

The first line of that output is the reason and message of the Active
condition. It is left out above because the message holds the worker's address
and a DNS error. The reason is `ClientConnectionFailed`.

Read the samples as they are. The check for `m2` stayed Ready until the 20
second sample and read Pending from the 30 second sample, when the worker had
been gone for longer than the 30 second timeout. `m1` finished before the loss
and did not change. The check passed.

The recording also holds two numbers it does not explain. At 91 seconds the
ClusterQueue still reserved 2 GPUs, and the manager's `m2` was suspended with
`status.active` still 1. The lab stopped watching there, so it does not show
when the quota is released or whether the status settles. Measure that on your
own installation before you depend on a lost worker giving its quota back.

### Cleanup

The worker was deleted in step 22. The script deletes the manager cluster when
it exits, and its last line reports the checks that failed:

<!-- gate: output -->
```
the script deletes the manager cluster on exit; checks failed: 0
```

## Cited, not run

The lab did not run the items below. Each has its source, so you can read the
details there.

- **`borrowWithinCohort: LowerPriority` with `maxPriorityThreshold`.** Step 10
  ran the default `Never`, where Workloads that have to borrow wait. The
  `LowerPriority` value was not run. Source: the [ClusterQueue page][kq-cq].
  It works with classic preemption only and needs `reclaimWithinCohort` other
  than `Never`.
- **`Provisioned` and `Failed` conditions on an admitted Workload.** The
  Kueue page says Kueue ignores them once the Workload is admitted. No step
  patches a condition onto an admitted Workload's request. Source: the
  [Kueue page][kq-pr].
- **`borrowingLimit` and `lendingLimit`.** The lab sets neither. Flood
  containment in steps 10 to 13 came from nominal quotas and reclaim. Source:
  the [ClusterQueue page][kq-cq]. `lendingLimit` has been stable since
  v0.17.
- **A NetworkPolicy on the Kueue namespace.** The lab applied none. See
  Production notes. Source: [02.06][c02-06].
- **The CapacityBuffer admission check.** Alpha since Kueue v0.21, behind the
  `CapacityBufferACC` gate, and it needs Karpenter and a cloud. Sources: the
  [Kueue page][kq-capbuf] and the [Kubernetes post][capbuf].
- **A real autoscaler answering a ProvisioningRequest.** A status patch stood
  in for it. Sources: the [Kueue page][kq-pr], and for GKE flex-start with
  queued provisioning the [concept page][gke-dws] and the [how-to][gke-pr].
- **Native PodGroup gang scheduling.** Beta since Kubernetes 1.37, with the
  `GenericWorkload` gate and the `scheduling.k8s.io/v1beta1` API group off by
  default. Sources: the [PodGroup page][pg-api]
  and the [1.37 post][pg-post].
- **Karmada and Open Cluster Management against real member clusters.**
  [11.06][c11-06] shows a `PropagationPolicy` by dry run only. Sources:
  [Karmada's graduation][karmada] (2026-09-08) and the [OCM page][ocm]
  (Incubating since 2026-11-04).
- **A Volcano fairness comparison.** Volcano is [CNCF Incubating][volcano],
  and [12.03][c12-03] already compares it with Kueue in prose.
- **The Incremental and External MultiKueue dispatchers, and ClusterProfile
  credentials.** The lab used `AllAtOnce` and a Secret. Source: the
  [MultiKueue page][kq-mk].
- **Reserved, spot and queued GPU purchases.** The lab used no cloud account.
  Sources: [Capacity Blocks for ML][ec2-cb], [Spot interruption
  notices][aws-spot] and [GKE flex-start][gke-dws].

## How it works under the hood

Kueue does not place Pods. It decides when a Job may start, and the scheduler
still binds each Pod to a node. The decision is a loop, and each step writes a
condition you can read.

1. **A Workload appears.** The Job integration creates a Workload for each Job
   that names a LocalQueue. The Workload carries the Pods' requests, and it is
   the object Kueue queues, reserves, preempts and evicts.
2. **The LocalQueue points at a ClusterQueue.** Teams submit to a namespaced
   LocalQueue and never name the ClusterQueue, so the platform team can move
   a team without changing its Jobs.
3. **Flavors against nominal quota, then the cohort.** Kueue walks the
   ClusterQueue's flavors in order. A request that fits the nominal quota is
   admitted against it. When the quota is full, Kueue checks whether the
   cohort has unused quota the queue may borrow, within `borrowingLimit`.
4. **Preemption targets.** When the request still does not fit, the
   `preemption` block says which Workloads may be evicted, and classic
   preemption or fair sharing orders them.
5. **Quota reserved, then admission checks.** The Workload counts as reserved.
   Every check on the queue must reach Ready.
6. **Unsuspend.** Kueue admits the Workload and sets the Job's `suspend` to
   false. Only then does the scheduler see the Pods.

A Workload that stops at step 5 still holds its quota. That is why `RESERVED`
and `ADMITTED` differ in step 15.

**Why the fake nodes count.** The fake nodes are tainted and the lab's Jobs
carry no toleration, yet their Pods land there. The `ResourceFlavor`'s
`nodeLabels` and `tolerations` are what Kueue adds to the Pods it admits. A
flavor that matches no node is a silent failure: the Workload is admitted and
its Pods stay Pending.

**`excludeResourcePrefixes`.** A resource whose name starts with a listed
prefix is left out of quota accounting for every queue in the installation.
The lab excludes `cpu` and `memory`, so the queues meter only GPUs.

**An install that is not ready refuses every apply.** Run 1 shows what that
costs: Helm timed out, the controller Pod was not ready, and the webhook
refused every apply. The script now waits until a server-side dry run of a
`ResourceFlavor` succeeds before it applies anything. It is a guard, and no
recording shows it triggering after a Ready rollout. Use the same probe in
your own installs.

**MultiKueue.** The manager copies the Workload to the workers in the
`MultiKueueConfig`, all of them with `AllAtOnce`. A worker that reserves quota
for its copy runs the Job, the manager marks the check Ready, and when the Job
finishes Kueue deletes the remote objects. `managedBy` keeps the built-in Job
controller away from the manager's copy, so its status is what Kueue wrote.

## Production notes

**Keep the manager and workers on one Kueue version.** The lab ran v0.21.1 on
both. This is a recommendation and not a documented rule. The v0.21.1 notes
list MultiKueue fixes for worker preemption and re-admission, for an evicted
Job keeping its quota and for `managedBy` with a held LocalQueue, so test an
upgrade of the pair in a lab first.

**Rotate the worker credential.** Use a `ClusterProfile`, or a Secret that you
rotate on a schedule, and keep the token lifetime short. `Path` is for
development only. A credential that never changes is one somebody copied long
ago.

**One hub holds every worker credential.** A read of the manager's Kueue
namespace is a read of every worker's kubeconfig. Keep that namespace
`restricted`, limit who can read its Secrets, and give each worker's account
the smallest RBAC that runs the queues it serves. The manager must also reach
each worker's API server, and a worker it cannot reach looks like a lost one.

**Add a NetworkPolicy to the Kueue namespace.** The lab applied none, and the
namespace holds the worker kubeconfig Secret. In production give
the Kueue namespace a default-deny policy with an explicit egress
allow to each worker's API server and an ingress allow for the webhook
([02.06][c02-06]). The path from the manager to the workers is the weak point
of MultiKueue, so it should be the one path the policy opens.

**Fair sharing is a setting of the whole installation.** The strategies live in
the Kueue configuration, so they apply to every cohort. The docs say they work
with `withinClusterQueue` and `reclaimWithinCohort` and not with
`borrowWithinCohort`, so decide that before a team builds on
`borrowWithinCohort`.

**Checkpoint long Jobs.** A preempted Job, or a Job on a lost worker, loses
the work since its last checkpoint. [12.04][c12-04] covers checkpointing.

**Set `workerLostTimeout` against the outage you accept.** The timeout sets
how long a Workload's check stays Ready after the worker is lost. The 15
minute default keeps the check Ready on a dead worker for a long time, and a
very short value makes the check flip when a link drops for seconds. The lab
did not observe the quota being released: at 91 seconds, with the timeout at
30 seconds, the queue still reserved 2 GPUs. Pick the value from the longest
outage you accept, and measure what happens to the quota after it on your own
setup (step 22).

**Watch the shares.** `kueue_cluster_queue_weighted_share` and
`kueue_cohort_weighted_share` show whether fair sharing is doing what you set.
The queue metric is optional: Kueue exports it only when the configuration
sets `metrics.enableClusterQueueResources: true`, while the cohort metric does
not need that setting ([metrics reference][kq-metrics]). A queue that sits far
from its weight for a long time has Jobs waiting for a reason other than
fairness.

**Limit who creates cluster-scoped queues.** Whoever can create a
`ClusterQueue` can claim quota in its cohort, and whoever can create a
`WorkloadPriorityClass` can create a class above every Job's. Keep both with
the platform team and give teams Jobs in their own namespace only
([05.01][c05-01]).

## Quick Reference

### Commands

```bash
# Queue state, one line per ClusterQueue
kubectl get clusterqueue -o custom-columns-file=cq.cols
# Why a Job waits, and who preempted a Workload
kubectl -n TEAM get workloads -o jsonpath='{range .items[*]}{.metadata.ownerReferences[0].name}{": "}{.status.conditions[?(@.type=="QuotaReserved")].message}{"\n"}{end}'
kubectl get workloads.kueue.x-k8s.io --selector=kueue.x-k8s.io/job-uid=JOBUID -A
# A MultiKueue worker and its check
kubectl get multikueuecluster NAME -o 'custom-columns=NAME:.metadata.name,ACTIVE:.status.conditions[?(@.type=="Active")].status,REASON:.status.conditions[?(@.type=="Active")].reason'
# What the worker's credential may do
kubectl --context WORKER auth can-i get secrets -n TEAM --as system:serviceaccount:KUEUE_NS:multikueue-sa
```

### The fields that matter on a ClusterQueue

These come from the lab's `p12-16-team-b` after steps 7 and 8. The full
manifest is in step 4. The weight is the field step 13 patched, here set to 1
by hand, so this fragment was not applied as written.

```yaml
# Fragment of a ClusterQueue spec.
spec:
  cohortName: p12-16-fleet
  preemption: {reclaimWithinCohort: Any, withinClusterQueue: LowerPriority}
  fairSharing: {weight: "1"}
```

### Checklist

- Every Job names a LocalQueue, and every LocalQueue names a ClusterQueue
  that exists.
- The flavor's `nodeLabels` and `tolerations` match the nodes you think they
  do.
- Only the platform team writes `ClusterQueue` and `WorkloadPriorityClass`.
- The reclaim policy is chosen on purpose, since the default `Never` makes the
  owner wait, and nobody counts on `borrowWithinCohort` under fair sharing.
- Teams can read the `Preempted` reason of their own Workloads, and alerts
  fire on it.
- Long Jobs checkpoint and resume.
- The worker credential is a ServiceAccount with only the verbs MultiKueue
  needs, short-lived and rotated, and `auth can-i get secrets` answers no.
  Remember that a cluster-wide Job create runs Pods in any namespace, so the
  worker's admission policy is part of the control.
- `workerLostTimeout` is set against the longest outage you accept.
- Every namespace is `restricted` and every Pod carries the baseline.

## Test your understanding

1. In step 6, team-b's `b1` waited although team-b had unused quota of its
   own. Why, and what single field changed it in step 7?

<details>
<summary>Answer</summary>

team-a held 6 GPUs, 2 of them borrowed from team-b's quota, so only 2 were
free and `b1` needed 4. `reclaimWithinCohort` was `Never`, so Kueue evicted
nothing. Patching it to `Any` evicted `a1` with `InCohortReclamation`, team-a
fell back to 4 and `b1` was admitted.

</details>

2. Classic preemption left team-a with 6 GPUs and team-b with 2, and fair
   sharing gave 4 and 4. Why, and what did a weight of 3 on team-b change?

<details>
<summary>Answer</summary>

Under classic preemption, reclaim fires only when the incoming Workload fits
its own nominal quota. team-b was at 2 after one reclaim, the rest would need
to borrow, and `borrowWithinCohort` is `Never`, so they waited. Fair sharing
compares the queues' weighted shares, and the recording shows it settling at
250 each, so team-b got a claim on the cohort although it arrived late. A
weight of 3 on team-b moved the allocation to 2 and 6 without touching either
nominal quota.

</details>

3. What does Kueue do when a `ProvisioningRequest` is marked `Failed=true`,
   and what does `Provisioned=true` do after the Workload is admitted?

<details>
<summary>Answer</summary>

On `Failed=true` Kueue releases the quota the Workload reserved and starts the
admission cycle again, after the retry backoff. The lab saw the Workload go
back to Pending and a second request, `-capacity-2`, appear. Both conditions
affect only Workloads that are not yet admitted, so after admission a change to
them does nothing.

</details>

4. Security: what may the manager's worker credential do, how did the lab
   check it, and what is the blast radius if the Secret leaks?

<details>
<summary>Answer</summary>

The ServiceAccount may create and delete Jobs and Workloads and read the queue
objects, cluster-wide, because the lab binds the role with a
ClusterRoleBinding. `kubectl auth can-i` answered yes for Jobs and Workloads in
the team namespace and no for Secrets, ClusterRoles and Nodes. A leaked
kubeconfig lets its holder run Pods on that worker, in any namespace that its
admission policy and Pod Security default do not cover, until the one hour
token expires. The worker's admission policy and Pod Security default are the
limit, and the credential reaches no other cluster. The manager's Secret
namespace holds one such credential for every worker, so it needs the same
care.

</details>

5. After the worker disappears, how long does the Workload stay Ready, and why
   might the queue still show quota reserved?

<details>
<summary>Answer</summary>

It stays Ready for `workerLostTimeout`, 30 seconds in the lab and 15 minutes
by default. In the recording the check read Pending from the 30 second
sample. At 91 seconds the queue still showed 2 reserved and the Job still
showed `status.active` 1. The recording does not explain either number, so
measure the behaviour on your own installation.

</details>

## Further reading

- Kueue: [ClusterQueue][kq-cq], [preemption][kq-pre],
  [fair sharing][kq-fair], [admission fair sharing][kq-afs],
  [ProvisioningRequest][kq-pr], [CapacityBuffer][kq-capbuf] and
  [MultiKueue][kq-mk], and the [v0.21.1 release notes][kq-rel].
- Kubernetes: the [PodGroup API][pg-api] and the
  [1.37 post on workload-aware scheduling][pg-post].
- CNCF: [Karmada's graduation][karmada].
- **Ibryam & Huß, _Kubernetes Patterns_ 2e: *Predictable Demands* (ch.2)**:
  why declared requests are what quota and queues count.

[as-crd]: https://github.com/kubernetes/autoscaler/tree/cluster-autoscaler-1.37.0/cluster-autoscaler/apis/config/crd
[aws-spot]: https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/spot-instance-termination-notices.html
[c01-01]: ../01-core-workloads/01-pods.md#baseline
[c04-03]: ../04-scheduling/03-priority-and-preemption.md
[c04-04]: ../04-scheduling/04-scheduler-configuration-and-scale-testing.md
[c05-01]: ../05-security/01-authn-authz-rbac.md
[c05-02]: ../05-security/02-pod-security.md
[c05-07]: ../05-security/07-admission-control-and-policy-as-code.md
[c11-06]: ../11-advanced-production-patterns/06-multi-cluster-and-fleet.md
[c12-02]: 02-gpus-and-accelerators.md
[c12-03]: 03-batch-and-gang-scheduling.md
[c12-04]: 04-distributed-training.md
[capbuf]: https://kubernetes.io/blog/2026/12/08/kueue-karpenter-capacitybuffers/
[ec2-cb]: https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/ec2-capacity-blocks.html
[gke-cb]: https://docs.cloud.google.com/kubernetes-engine/docs/how-to/configure-capacity-buffer
[gke-dws]: https://docs.cloud.google.com/kubernetes-engine/docs/concepts/dws
[gke-pr]: https://docs.cloud.google.com/kubernetes-engine/docs/how-to/provisioningrequest
[k8s-rbac]: https://kubernetes.io/docs/reference/access-authn-authz/rbac/#rolebinding-and-clusterrolebinding
[job-managedby]: https://kubernetes.io/docs/concepts/workloads/controllers/job/#delegation-of-managing-a-job-object-to-external-controller
[karmada]: https://www.cncf.io/announcements/2026/09/07/cloud-native-computing-foundation-announces-karmada-graduation/
[karp-cb]: https://karpenter.sh/docs/concepts/capacitybuffers/
[kq-afs]: https://kueue.sigs.k8s.io/docs/concepts/admission_fair_sharing/
[kq-capbuf]: https://kueue.sigs.k8s.io/docs/concepts/admission_check/capacity_buffer/
[kq-cq]: https://kueue.sigs.k8s.io/docs/concepts/cluster_queue/
[kq-fair]: https://kueue.sigs.k8s.io/docs/concepts/fair_sharing/
[kq-mk]: https://kueue.sigs.k8s.io/docs/concepts/multikueue/
[kq-pr]: https://kueue.sigs.k8s.io/docs/concepts/admission_check/provisioning_request/
[kq-pre]: https://kueue.sigs.k8s.io/docs/concepts/preemption/
[kq-rel]: https://github.com/kubernetes-sigs/kueue/releases/tag/v0.21.1
[kq-metrics]: https://kueue.sigs.k8s.io/docs/reference/metrics/
[kq-wtypes]: https://github.com/kubernetes-sigs/kueue/blob/v0.21.1/apis/kueue/v1beta2/workload_types.go
[c02-06]: ../02-networking/06-network-policies.md
[lab-evidence]: ../examples/security-lab/evidence/12-16.txt
[lab-script]: ../examples/security-lab/labs/12-16.sh
[ocm]: https://www.cncf.io/projects/open-cluster-management/
[pg-api]: https://kubernetes.io/docs/concepts/workloads/podgroup-api/
[pg-post]: https://kubernetes.io/blog/2026/09/08/kubernetes-v1-37-advancing-workload-aware-scheduling/
[run-url]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/49011729524
[volcano]: https://www.cncf.io/projects/volcano/
[wlt]: https://github.com/kubernetes-sigs/kueue/blob/v0.21.1/apis/config/v1beta2/configuration_types.go
