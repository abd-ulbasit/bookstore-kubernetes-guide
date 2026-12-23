# 03: Batch and gang scheduling

> Why the default Job scheduler is *wrong* for distributed ML (partial
> placement deadlocks a multi-worker training job → **gang / all-or-nothing**);
> **JobSet** (coordinated groups of Jobs: replicated jobs, success policy,
> startup ordering, the multi-node-training primitive) installed via pinned
> Helm; **Kueue** (Kubernetes-native job queueing: `ResourceFlavor`,
> `ClusterQueue`, `LocalQueue`, `Workload`, cohorts, quotas, fair-sharing,
> preemption, and **`suspend`-based admission**: how it wraps Job/JobSet/
> training-operator jobs) installed via pinned Helm with a queue/flavor for the
> Bookstore ML namespace; **Volcano** (PodGroup gang scheduling + queues) and a
> Kueue-vs-Volcano "when which"; multi-tenant **GPU quota** (ResourceQuota on
> `nvidia.com/gpu` + a Kueue `ClusterQueue`) so ML teams share fairly; ties
> [Part 04 ch.03](../04-scheduling/03-priority-and-preemption.md) priority/
> preemption (deepened, not re-taught); applied by installing Kueue + JobSet
> (pinned, own namespaces) and running a 2-worker recommendations "training"
> **CPU-only on kind** through a Kueue queue, with a small `submit` and `why`
> pair for researchers on top, in
> [`examples/bookstore/ml/batch/`](../examples/bookstore/ml/batch/) and
> [`examples/ml-submit/`](../examples/ml-submit/).

**Estimated time:** ~45 min read · ~145 min hands-on
**Lab tier:** A (kind). The GPU path is cited upstream and not run.
**Prerequisites:** [Part 01 ch.07](../01-core-workloads/07-jobs-and-cronjobs.md): Job primitive this chapter wraps for gang scheduling · [Part 04 ch.03](../04-scheduling/03-priority-and-preemption.md): priority/preemption Kueue extends · [Part 12 ch.02](02-gpus-and-accelerators.md): GPU quota Kueue partitions
**You'll know after this:** • explain why the default scheduler deadlocks multi-worker training · • install JobSet + Kueue (pinned Helm) into their own namespaces · • author a Kueue ResourceFlavor / ClusterQueue / LocalQueue with GPU quota · • run a 2-worker training Job admitted through Kueue's `suspend`-based gate · • choose between Kueue and Volcano for a given multi-tenant scheduler profile · • read why a queued job waits with a tested `why` command, and submit through a path that stamps the queue, priority and baseline

<!-- tags: ml, batch, scheduling, kueue, jobset, multi-tenancy -->

## Why this exists

[Part 01 ch.07](../01-core-workloads/07-jobs-and-cronjobs.md) gave us the
`Job`: run Pods to completion, retry on failure, clean up. That is *exactly*
right for the Bookstore's single-shot DB migration. It is **dangerously wrong**
for distributed ML training, for one structural reason: a multi-worker training
job is N Pods that must **all run together** (they rendezvous: all-reduce or a
parameter server; and a job with 4 of 8 workers is not "half trained", it is
**hung**). The default scheduler places Pods *independently and greedily*. Put
two 8-worker training jobs on a cluster with 8 free GPUs and it will happily
schedule 4 workers of each; and now **both jobs are stuck forever**, each
holding half the cluster's GPUs, each waiting for peers that can never be
placed. That is a textbook **resource deadlock**, and it is the default
behaviour, not an edge case.

[Part 04 ch.03](../04-scheduling/03-priority-and-preemption.md) gave us
priority/preemption, *who wins under contention*, but priority does not solve
this: a high-priority job can still be partially placed and deadlocked. The
missing concept is **gang (all-or-nothing) scheduling**: admit the *entire*
group of Pods or *none* of them. This chapter adds the three pieces that make
ML batch correct and shareable on Kubernetes: **JobSet** (model a multi-node
training job as a coordinated group of Jobs), **Kueue** (the modern
Kubernetes-native *queue/quota/admission* layer that gates whole jobs in via
**`suspend`**, with cohorts and fair-sharing), and **Volcano** (the
gang-scheduler alternative), plus multi-tenant **GPU quota** so ML teams share
scarce accelerators fairly. The recommendations model is tiny and CPU-only, so
the *mechanics* (gang admission, queue, quota) run on kind with no GPU: the
[Batch Job](#further-reading) pattern at multi-tenant scale.

## Mental model

**Gang scheduling = admit the whole job or none; a queue + quota decides
*which* whole jobs run *when*; `suspend` is the lever both pull.**

- **The deadlock you are preventing.** Default scheduling is per-Pod and
  greedy. Distributed training needs **all** workers or it makes no progress.
  Partial placement of two jobs → both wedged holding scarce GPUs. Gang
  scheduling makes the *unit of scheduling the group*, not the Pod.
- **`suspend` is the admission gate.** A `Job` (and `JobSet`) has
  `spec.suspend`. Suspended → the controller creates **no Pods**. A queueing
  manager (Kueue) creates the job *suspended*, decides if the whole thing fits
  within quota *now*, and only then flips `suspend: false`; so Pods appear
  **only** when the gang can run. This is the clean, Kubernetes-native
  mechanism: while a job waits there are no Pods, so none is left half-placed.
  The gate counts quota, not nodes. Once a gang is admitted, the scheduler
  still places its Pods one by one, so a gang can be placed in part. The
  [under the hood](#how-it-works-under-the-hood) section and step 1's
  `waitForPodsReady` setting cover that gap.
- **Kueue's object model (the part to memorise).** A **`ResourceFlavor`**
  describes a *kind* of capacity (e.g. "on-demand CPU nodes", "GPU nodes" via
  node labels). A **`ClusterQueue`** owns **quota** (`nominalQuota` per
  resource per flavor, including `nvidia.com/gpu`) and admission policy
  (borrowing within a **cohort**, fair-sharing, preemption). A **`LocalQueue`**
  is the namespaced handle a team submits to (it points at a ClusterQueue). A
  **`Workload`** is the internal object Kueue creates per job to track
  admission. You label a Job/JobSet with `kueue.x-k8s.io/queue-name: <LOCALQ>`
  and Kueue does the rest (suspend → fit-check against quota/cohort → admit).
- **JobSet vs Kueue vs Volcano: different jobs.** **JobSet** *models* a
  multi-node training run (replicated Jobs, startup order, success policy); it
  is the *workload shape*. **Kueue** *queues and quota-gates* jobs (incl.
  JobSets); it is the *admission/fair-share manager* (the modern
  Kubernetes-native default). **Volcano** is a *batch scheduler* providing
  gang/`PodGroup` scheduling + its own queues: pick it when you need a
  gang-aware *scheduler* (or Spark/MPI ecosystems standardised on it). Kueue +
  the default scheduler covers most ML batch; Volcano when you specifically
  need scheduler-level gang/co-scheduling. They are not mutually exclusive but
  for the Bookstore we lead with **Kueue** (Kubernetes-native, the current
  community default for batch/quota) and contrast Volcano.

This **builds on** [Part 04 ch.03](../04-scheduling/03-priority-and-preemption.md)
(priority/preemption) and [Part 01 ch.07](../01-core-workloads/07-jobs-and-cronjobs.md)
(Job/Indexed Job); it does not re-teach them; it adds the *group* and *queue*
layer ML needs on top.

## Threats and controls

Only threats specific to queued batch appear here. The Pod baseline comes from
[the baseline](../01-core-workloads/01-pods.md#baseline) and the namespace
labels from [Part 05 ch.02](../05-security/02-pod-security.md).

| Threat | Control taught here | Deeper |
|---|---|---|
| A Job or JobSet without the queue label runs at once, outside the queue | `manageJobsWithoutQueueName: true`, scoped by `managedJobsNamespaceSelector` to the `bookstore-ml` label (`kueue-values.yaml`) | [Part 05 ch.02](../05-security/02-pod-security.md) for the namespace label |
| One team takes every GPU | Kueue `nominalQuota`, `borrowingLimit` and `lendingLimit` for fair share, a `namespaceSelector` on the ClusterQueue that names `bookstore-ml` by `kubernetes.io/metadata.name`, and a hard `ResourceQuota` on `requests.nvidia.com/gpu` as the ceiling | [Part 01 ch.03](../01-core-workloads/03-resources-and-qos.md), [Part 08 ch.04](../08-day-2-operations/04-multi-tenancy-and-namespaces.md) |
| A high PriorityClass lets one gang preempt another team's Pods | Not taught here. Kueue preemption is set on the ClusterQueue, and PriorityClass belongs to Part 04. Section 5 shows the gap: a researcher names `research-high` in a label, `submit` does not gate it, and RBAC cannot limit which WorkloadPriorityClass a label names | [Part 04 ch.03](../04-scheduling/03-priority-and-preemption.md), [12.16, threats and controls](16-sharing-a-gpu-fleet.md#threats-and-controls) for the limit |
| A researcher marks their own admission check Ready | The researcher's Role has no write on `workloads/status`, and step 8e checks it with `can-i` | [section 5](#5-a-submission-path-for-researchers-submit-and-why) |
| A moved image tag changes what a job runs | The spec must pin a digest, and `submit` refuses a tag | [section 5](#5-a-submission-path-for-researchers-submit-and-why) |
| A changed dependency reaches the tool | `uv.lock` holds hashes and `uv sync --locked` fails when the lock is out of date | [section 5](#5-a-submission-path-for-researchers-submit-and-why) |
| The Kueue and JobSet controllers hold cluster-wide RBAC | Pinned charts, restricted namespaces, and the charts' own securityContext | [Part 08 ch.05](../08-day-2-operations/05-operators-and-crds.md) |

## Diagrams

### Job/JobSet → Kueue admission (quota / cohort / suspend) → gang-scheduled Pods (Mermaid)

```mermaid
flowchart TB
    submit["Submit Job/JobSet<br/>label kueue.x-k8s.io/queue-name<br/>(created SUSPENDED)"]
    wl["Kueue creates a Workload<br/>(tracks the whole job)"]
    lq["LocalQueue (bookstore-ml)<br/>-> points at a ClusterQueue"]
    cq{"ClusterQueue: does the WHOLE job<br/>fit nominalQuota for the<br/>ResourceFlavor (cpu/mem/gpu)?<br/>(borrow within cohort? fair-share?)"}
    wait["Stay SUSPENDED, queued<br/>(NO Pods created — nothing<br/>to deadlock or clean up)"]
    admit["Admit: flip spec.suspend=false"]
    gang["ALL Pods of the gang created<br/>together; scheduler binds them<br/>(JobSet = the coordinated group)"]
    run["Training runs; on finish the<br/>Workload frees the quota for<br/>the next queued job"]

    submit --> wl --> lq --> cq
    cq -- no / over quota --> wait
    wait -. capacity freed by a finishing job .-> cq
    cq -- yes --> admit --> gang --> run
    run -. quota returned .-> cq
```

### JobSet vs Kueue vs Volcano + multi-tenant GPU quota (ASCII)

```
 WHO DOES WHAT
 ────────────────────────────────────────────────────────────────────────────
 JobSet      WORKLOAD SHAPE: a coordinated group of Jobs (replicatedJobs),
               dependsOn (ordered bring-up; startupPolicy is deprecated),
               successPolicy, shared headless Service for worker discovery.
               = "model one distributed training run". (CRD + controller;
               pinned-Helm install.)

 Kueue       ADMISSION / QUOTA / FAIR-SHARE: ResourceFlavor (capacity kinds) +
               ClusterQueue (quota incl. nvidia.com/gpu, cohort borrowing,
               fair-share, preemption) + LocalQueue (team handle) + Workload.
               Gates WHOLE jobs in via spec.suspend. Wraps Job/JobSet/training-
               operator jobs. = the modern K8s-native batch manager (LEAD).

 Volcano     BATCH SCHEDULER: PodGroup gang scheduling, its own Queues, co-
               scheduling/bin-pack plugins. Use when you need scheduler-level
               gang (or Spark/MPI standardised on it). Alternative to "Kueue +
               default scheduler", not a layer on top.

 MULTI-TENANT GPU QUOTA (two complementary fences)
   ResourceQuota (ns bookstore-ml): requests.nvidia.com/gpu = 4
       └─ hard per-NAMESPACE ceiling (Part 08 ch.04) — admission rejects over
   Kueue ClusterQueue nominalQuota nvidia.com/gpu = 4 (+ cohort)
       └─ QUEUES rather than rejects; enables fair-share/borrow between teams
   Together: teams share scarce GPUs FAIRLY (queue) within a hard CAP (quota).
```

## Hands-on with the Bookstore

**Assumed working directory: the guide repo root (`full-guide/`).** Requires
the PSA-`restricted` `bookstore-ml` namespace from
[ch.01](01-why-ml-on-kubernetes.md). This chapter installs **Kueue** and the
**JobSet** controller (pinned Helm, own namespaces) and uses the four files
already under [`examples/bookstore/ml/batch/`](../examples/bookstore/ml/batch/),
with four more added here: `kueue-values.yaml`, `recommender-batch-serviceaccount.yaml`,
`gpu-quota-probe.yaml` and `unlabelled-probe.yaml`. It changes nothing in the
existing Bookstore.

**What was run.** This path runs on kind (tier A). The lab installed the
pinned JobSet and Kueue charts, held a Job with no queue label suspended, ran
the two-worker gang to completion, and then removed both charts, their
namespaces and their CRDs. The transcript is
[`evidence/12-03.txt`](../examples/security-lab/evidence/12-03.txt), recorded by
[`labs/12-03-kueue.sh`](../examples/security-lab/labs/12-03-kueue.sh), and the
captured blocks below come from it. The lab used namespaces of its own in place
of `jobset-system`, `kueue-system` and `bookstore-ml`, and applied the chapter's
files with only the name `bookstore-ml` replaced, so captured lines carry the
lab's names where yours carry those. The node name differs from yours too. The
quota probe in step 4 was captured in an earlier run. No GPU was involved.

Section 5 was recorded later, on a GitHub-hosted runner, by
[`labs/12-03-submit.sh`](../examples/security-lab/labs/12-03-submit.sh). It
ran as steps 8a to 8m of the same transcript, with JobSet 0.13.1 and Kueue
0.21.1 (the versions 12.21 pins; 12.16, 12.20 and 12.23 pin the same Kueue) and
in its own namespaces,
`p12-03-*`. The unit tests in section 5 read objects recorded earlier, from a
run of the same script on a kind cluster on a laptop, with the same node image
and chart versions; the runner's steps show the same conditions live.

> **CPU-only, runs on kind: no GPU.** The recommendations "training" here is a
> deliberately tiny 2-worker JobSet that just sleeps/echoes (it stands in for
> the real CPU training in [ch.04](04-distributed-training.md)). The point is to
> show **gang admission, the queue, and quota** on kind. The GPU path is
> [ch.02](02-gpus-and-accelerators.md)'s
> [`gpu/recommender-train-gpu.yaml`](../examples/bookstore/ml/gpu/recommender-train-gpu.yaml).

### 1. Install JobSet and Kueue (pinned Helm, own namespaces)

Both are SIG-Kubernetes projects with pinned charts. **Never** install from a
`releases/latest/download/<FILE>.yaml` URL (it 404s when a new release ships:
the same rule as every operator in this guide). Pin to a release you have
tested and bump deliberately:

```sh
# Pin the chart versions. Each chart's version matches the app version it
# installs. Chart versions have no leading v: helm reports "not found" for
# v0.11.1 on the OCI registry, so the bare semver is the pin.
JOBSET_VERSION="0.11.1"   # chart 0.11.1 installs JobSet v0.11.1
KUEUE_VERSION="0.17.0"    # chart 0.17.0 installs Kueue v0.17.0

# Each namespace is labelled restricted before its controller is installed.
for ns in jobset-system kueue-system; do
  kubectl create namespace "$ns"
  kubectl label namespace "$ns" \
    pod-security.kubernetes.io/enforce=restricted \
    pod-security.kubernetes.io/enforce-version=latest \
    pod-security.kubernetes.io/audit=restricted \
    pod-security.kubernetes.io/audit-version=latest \
    pod-security.kubernetes.io/warn=restricted \
    pod-security.kubernetes.io/warn-version=latest
done

# JobSet controller, pinned chart. The image is pinned by digest, and the tag
# stays in front of the digest.
helm install jobset oci://registry.k8s.io/jobset/charts/jobset \
  --version "$JOBSET_VERSION" \
  -n jobset-system --wait \
  --set image.tag='v0.11.1@sha256:88154814bfd507042c5e7d3ea551c0a214a6d9b319e1fb2c7110532055c0b5c5'

# Kueue controller, pinned chart. The values file sets the queue-label control.
helm install kueue oci://registry.k8s.io/kueue/charts/kueue \
  --version "$KUEUE_VERSION" \
  -n kueue-system --wait \
  -f examples/bookstore/ml/batch/kueue-values.yaml

kubectl get pods -n jobset-system
kubectl get pods -n kueue-system
kubectl api-resources | grep -E 'jobset|kueue'   # JobSet + Kueue CRDs now exist
```

The lab ran those installs in namespaces labelled `restricted` first, and kept
only the lines of `helm install` that name the release and its status. Both
controllers started under the restricted label:

<!-- gate: output -->
```text
$ helm install jobset oci://registry.k8s.io/jobset/charts/jobset --version 0.11.1 -n p12-finish-jobset --wait (image pinned by digest)
NAME: jobset
NAMESPACE: p12-finish-jobset
STATUS: deployed
$ helm install kueue oci://registry.k8s.io/kueue/charts/kueue --version 0.17.0 -n p12-finish-kueue --wait -f examples/bookstore/ml/batch/kueue-values.yaml
NAME: kueue
NAMESPACE: p12-finish-kueue
STATUS: deployed
$ kubectl get pods -n p12-finish-jobset
NAME                                READY   PHASE
jobset-controller-86d78b955-ztk68   true    Running
$ kubectl get pods -n p12-finish-kueue
NAME                                        READY   PHASE
kueue-controller-manager-577dfc8464-t8sx7   true    Running
```

The JobSet CRD, `jobsets.jobset.x-k8s.io`, was still on the cluster after
`helm uninstall`, and the lab deleted it by hand. The Kueue CRDs were gone with
the release. Removing the install is therefore four steps: uninstall both
releases, delete the namespaces, list the CRDs of both groups, and delete what
is left. The end of step 3 shows the removal's captured output.

The values file is the chart's own default configuration with three changes.
The first is `manageJobsWithoutQueueName: true`. Kueue's
[configuration reference](https://kueue.sigs.k8s.io/docs/reference/kueue-config.v1beta2/)
describes a Job without the queue label, under this flag, as suspended and
never started until it is assigned a queue. With the chart default, `false`,
such a Job is unmanaged. It starts at once if it is created unsuspended, and it
runs outside the ClusterQueue's quota. `managedJobsNamespaceSelector` limits the
flag to namespaces labelled `app.kubernetes.io/part-of: bookstore-ml`, the label
the ch.01 namespace carries. The rendered chart copies that selector into the
admission webhook of each Job integration, so Kueue's webhooks see only those
namespaces.

The flag covers every integration in the `frameworks` list, not only Jobs. The
chart default lists `pod`, `deployment` and `statefulset` as well. With the flag
on, a bare Pod, Deployment or StatefulSet in `bookstore-ml` with no queue label
is suspended and never starts. The probes in this chapter, the rendezvous check
in [ch.04](04-distributed-training.md) and the serving Pods in later chapters
would wait for a queue they are never given. The values file removes those three
integrations. Jobs, JobSets and the training operators' jobs stay managed. The
chart still renders their webhooks with `failurePolicy: Ignore`, and Kueue
installs a no-op handler for an integration that is not listed, so they gate
nothing. Render the chart and read the webhook list to check this.

The second change turns on `waitForPodsReady`. An admitted workload must reach
`PodsReady` within 5 minutes, and `blockAdmission: true` holds the queue until
it does. This does not make placement atomic. It only stops Kueue from
admitting more work on top of a gang that cannot start.

The third change pins the controller image by digest.

Render the chart with these values and read the parts that changed. The
rendering needs no cluster. The webhooks for `pod`, `deployment` and
`statefulset` remain, with `failurePolicy: Ignore`, and the `job`, `jobset` and
`pytorchjob` webhooks keep `failurePolicy: Fail`:

```sh
helm template kueue oci://registry.k8s.io/kueue/charts/kueue --version 0.17.0 \
  -n kueue-system -f examples/bookstore/ml/batch/kueue-values.yaml \
  | grep -A3 -E "name: m(pod|deployment|statefulset|job)\.kb\.io"
helm template kueue oci://registry.k8s.io/kueue/charts/kueue --version 0.17.0 \
  -n kueue-system -f examples/bookstore/ml/batch/kueue-values.yaml \
  | grep -A4 "waitForPodsReady:"
```

<!-- gate: output -->

```text
    name: mdeployment.kb.io
    failurePolicy: Ignore
    namespaceSelector:
      matchLabels:
--
    name: mjob.kb.io
    namespaceSelector:
      matchLabels:
        app.kubernetes.io/part-of: bookstore-ml
--
    name: mpod.kb.io
    failurePolicy: Ignore
    namespaceSelector:
      matchLabels:
--
    name: mstatefulset.kb.io
    failurePolicy: Ignore
    namespaceSelector:
      matchLabels:
```

<!-- gate: output -->

```text
    waitForPodsReady:
      blockAdmission: true
      recoveryTimeout: 3m
      timeout: 5m
    webhook:
```

The `mjob` webhook shows no `failurePolicy` line within those lines, because
the chart writes `failurePolicy: Fail` above its name. `mjob` is still
`Fail`, so the Job gate is in force.

Both charts set the restricted-compatible fields in their values:
`runAsNonRoot`, a `RuntimeDefault` seccomp profile, no privilege escalation, a
read-only root filesystem, and every capability dropped. If a controller Pod is
still refused under `restricted`, its events say so. That refusal is the label
working.

### 2. The Kueue capacity & queue objects for `bookstore-ml`

Three committed manifests wire a quota'd queue for the ML namespace. Each is
**CRD-backed**, so each file's header carries the documented **CRD-intrinsic**
note (precedent: `raw-manifests/51-`/`70-`/`83-`, `argocd/`, `operators/`,
`chaos/`): before Kueue is installed a client dry-run prints
`no matches for kind "ResourceFlavor"` etc.: the **schema is correct**, the
CRDs just must exist first (step 1).

- [`batch/kueue-resourceflavor.yaml`](../examples/bookstore/ml/batch/kueue-resourceflavor.yaml):
  a `ResourceFlavor` (a *kind* of capacity; CPU here, with the optional GPU
  node-label form documented in the file).
- [`batch/kueue-clusterqueue.yaml`](../examples/bookstore/ml/batch/kueue-clusterqueue.yaml):
  a `ClusterQueue` owning **quota**: `cpu`/`memory` (so the demo runs on
  kind) **plus an `nvidia.com/gpu` `nominalQuota`** (the multi-tenant GPU fence;
  it simply queues GPU jobs when the cluster has no GPUs). Its
  `namespaceSelector` matches `kubernetes.io/metadata.name: bookstore-ml`, so a
  `LocalQueue` in another namespace cannot draw on this quota. An empty
  selector would have let every namespace do that.
- [`batch/kueue-localqueue.yaml`](../examples/bookstore/ml/batch/kueue-localqueue.yaml):
  the namespaced `LocalQueue` in `bookstore-ml` teams submit to.

```sh
# from the repo root (full-guide/). After step 1 (CRDs exist) these apply
# cleanly; BEFORE step 1 a client dry-run shows the documented
# `no matches for kind` (schema-correct — see each file's header).
kubectl apply -f examples/bookstore/ml/batch/kueue-resourceflavor.yaml
kubectl apply -f examples/bookstore/ml/batch/kueue-clusterqueue.yaml
kubectl apply -f examples/bookstore/ml/batch/kueue-localqueue.yaml
# The ServiceAccount the three ch.03 workloads run as (see step 3 and step 4).
# Apply it before any of them, including a dry run: without it a Pod's dry run
# is refused with `serviceaccount ... not found`.
kubectl apply -f examples/bookstore/ml/batch/recommender-batch-serviceaccount.yaml

kubectl get clusterqueue bookstore-ml-cq -o wide
kubectl get localqueue  -n bookstore-ml
# ClusterQueue shows PENDING/ADMITTED workloads; LocalQueue is the team handle.
```

Captured from the lab, with the lab's names in place of `bookstore-ml`:

<!-- gate: output -->
```text
$ kubectl apply -f kueue-resourceflavor.yaml (namespace p12-finish-ml)
resourceflavor.kueue.x-k8s.io/p12-finish-ml-flavor created
$ kubectl apply -f kueue-clusterqueue.yaml (namespace p12-finish-ml)
clusterqueue.kueue.x-k8s.io/p12-finish-ml-cq created
$ kubectl apply -f kueue-localqueue.yaml (namespace p12-finish-ml)
localqueue.kueue.x-k8s.io/p12-finish-ml-lq created
$ kubectl apply -f recommender-batch-serviceaccount.yaml (namespace p12-finish-ml)
serviceaccount/recommender-batch created
$ kubectl get clusterqueue p12-finish-ml-cq
NAME               COHORT   PENDING WORKLOADS
p12-finish-ml-cq            0
```

### 3. The gang-scheduled 2-worker "training" JobSet (CPU, on kind)

[`batch/recommender-jobset.yaml`](../examples/bookstore/ml/batch/recommender-jobset.yaml)
is a **`JobSet`** (CRD: header carries the CRD-intrinsic note) modelling the
recommendations training as a coordinated group: 2 worker Pods, a shared
headless Service for discovery, restricted-compliant, labelled
`kueue.x-k8s.io/queue-name: bookstore-ml-lq` so **Kueue gates the whole gang in
via `suspend`**. The container just echoes/sleeps (stand-in for the real CPU
training) so the *mechanics* run on kind without a GPU:

```sh
kubectl apply -f examples/bookstore/ml/batch/recommender-jobset.yaml

# Kueue created it SUSPENDED, checked the whole gang fits the ClusterQueue
# quota, then flipped suspend=false and ALL workers started together:
kubectl get jobset -n bookstore-ml
kubectl get workloads.kueue.x-k8s.io -n bookstore-ml  # Kueue Workload: Admitted
kubectl get pods -n bookstore-ml -l app.kubernetes.io/component=recommender-train -o wide
#   2 worker pods, created together once Kueue admits the gang (the quota
#   for both was reserved first)

kubectl get jobset recommender-train -n bookstore-ml \
  -o jsonpath='{.status.conditions}'           # Completed when the gang finishes
```

Captured from the lab: the Workload shows `ADMITTED` and `FINISHED`, and the two
worker Pods report the same start time, because Kueue released the whole gang
at once:

<!-- gate: output -->
```text
$ kubectl apply -f recommender-jobset.yaml (namespace p12-finish-ml)
jobset.jobset.x-k8s.io/recommender-train created
$ kubectl wait --for=condition=Completed jobset/recommender-train -n p12-finish-ml --timeout=240s
jobset.jobset.x-k8s.io/recommender-train condition met
$ kubectl get workloads.kueue.x-k8s.io -n p12-finish-ml
NAME                             QUEUE              RESERVED IN        ADMITTED   FINISHED   AGE
jobset-recommender-train-63e35   p12-finish-ml-lq   p12-finish-ml-cq   True       True       27s
$ kubectl get pods -n p12-finish-ml -l app.kubernetes.io/component=recommender-train -o custom-columns=NAME:.metadata.name,PHASE:.status.phase,STARTED:.status.startTime
NAME                                 PHASE       STARTED
recommender-train-worker-0-0-x4zgh   Succeeded   2026-10-31T08:05:11Z
recommender-train-worker-0-1-cnscw   Succeeded   2026-10-31T08:05:11Z
$ kubectl get jobset recommender-train -n p12-finish-ml
NAME                TERMINALSTATE   RESTARTS   COMPLETED   SUSPENDED   AGE
recommender-train   Completed       0          True        false       27s
```

The busybox image declares no user, and its default UID is 0. Captured on the
lab cluster's container host, the same digest reports:

```sh
docker run --rm busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662 id -u
```

<!-- gate: output -->
```
0
```

So the JobSet sets `runAsUser: 65532` as a chosen non-root UID, which
`restricted` accepts, instead of copying one from the image. Running the shell
as that UID is not captured in this revision.

A Job that names no queue is the bypass this chapter closes. The file below is
complete and restricted-compliant, and it has no `kueue.x-k8s.io/queue-name`
label:

```sh
kubectl apply -f examples/bookstore/ml/batch/unlabelled-probe.yaml
kubectl get job unlabelled-probe -n bookstore-ml -o jsonpath='{.spec.suspend}{"\n"}'
kubectl get pods -n bookstore-ml -l job-name=unlabelled-probe
```

Captured from the lab. The Job was created with `suspend` set to `true`, and
no Pod exists for it, so it never ran:

<!-- gate: output -->
```text
$ kubectl apply -f unlabelled-probe.yaml (namespace p12-finish-ml)
job.batch/unlabelled-probe created
$ kubectl get job unlabelled-probe -n p12-finish-ml -o jsonpath='{.spec.suspend}'
true
$ kubectl get pods -n p12-finish-ml -l job-name=unlabelled-probe
No resources found in p12-finish-ml namespace.
$ kubectl delete job unlabelled-probe -n p12-finish-ml
job.batch "unlabelled-probe" deleted from p12-finish-ml namespace
```

With the chart default for `manageJobsWithoutQueueName`, which is `false`, the
configuration reference cited above says the same Job would start at once. The
lab did not run that case.

Watch the queue mechanic directly: lower the ClusterQueue's CPU
`nominalQuota` below what the gang needs and resubmit; the JobSet stays
**suspended and queued** (zero Pods), proving admission, *not* partial
placement:

```sh
kubectl delete jobset recommender-train -n bookstore-ml
kubectl patch clusterqueue bookstore-ml-cq --type=json \
  -p '[{"op":"replace","path":"/spec/resourceGroups/0/flavors/0/resources/0/nominalQuota","value":"0"}]'
kubectl apply -f examples/bookstore/ml/batch/recommender-jobset.yaml
kubectl get workloads.kueue.x-k8s.io -n bookstore-ml  # QuotaReserved=false
kubectl get pods -n bookstore-ml -l app.kubernetes.io/component=recommender-train
#   No Pods — the WHOLE job waits for quota (gang/all-or-nothing). Restore:
kubectl patch clusterqueue bookstore-ml-cq --type=json \
  -p '[{"op":"replace","path":"/spec/resourceGroups/0/flavors/0/resources/0/nominalQuota","value":"4"}]'
#   The queued JobSet is now admitted and its gang starts together.
```

Captured from the lab. With the CPU quota at zero the Workload exists but holds
no quota and shows no `ADMITTED`, and no Pod exists. After the quota was
restored, the JobSet ran to `Completed`:

<!-- gate: output -->
```text
$ kubectl delete jobset recommender-train -n p12-finish-ml
jobset.jobset.x-k8s.io "recommender-train" deleted from p12-finish-ml namespace
$ kubectl patch clusterqueue p12-finish-ml-cq (cpu nominalQuota to 0)
clusterqueue.kueue.x-k8s.io/p12-finish-ml-cq patched
$ kubectl apply -f recommender-jobset.yaml (namespace p12-finish-ml)
jobset.jobset.x-k8s.io/recommender-train created
$ kubectl get workloads.kueue.x-k8s.io -n p12-finish-ml
NAME                             QUEUE              RESERVED IN   ADMITTED   FINISHED   AGE
jobset-recommender-train-02aa0   p12-finish-ml-lq                                       15s
$ kubectl get pods -n p12-finish-ml -l app.kubernetes.io/component=recommender-train
No resources found in p12-finish-ml namespace.
$ kubectl patch clusterqueue p12-finish-ml-cq (cpu nominalQuota back to 4)
clusterqueue.kueue.x-k8s.io/p12-finish-ml-cq patched
$ kubectl wait --for=condition=Completed jobset/recommender-train -n p12-finish-ml --timeout=240s
jobset.jobset.x-k8s.io/recommender-train condition met
```

Last, removal. The lab took the install out in this order, and finished with
a count of what was left: no CRD, no webhook configuration and no cluster role
of either project.

<!-- gate: output -->
```text
$ kubectl delete jobset,localqueue --all -n p12-finish-ml; kubectl delete clusterqueue,resourceflavor (the lab's two)
jobset.jobset.x-k8s.io "recommender-train" deleted from p12-finish-ml namespace
localqueue.kueue.x-k8s.io "p12-finish-ml-lq" deleted from p12-finish-ml namespace
clusterqueue.kueue.x-k8s.io "p12-finish-ml-cq" deleted
resourceflavor.kueue.x-k8s.io "p12-finish-ml-flavor" deleted
$ helm uninstall kueue -n p12-finish-kueue; helm uninstall jobset -n p12-finish-jobset
release "kueue" uninstalled
release "jobset" uninstalled
$ kubectl delete namespace p12-finish-ml p12-finish-kueue p12-finish-jobset --wait=true
namespace "p12-finish-ml" deleted
namespace "p12-finish-kueue" deleted
namespace "p12-finish-jobset" deleted
$ kubectl get crd -o name | grep -E 'kueue|jobset' (what the uninstalls left behind)
customresourcedefinition.apiextensions.k8s.io/jobsets.jobset.x-k8s.io
$ kubectl delete (each CRD listed above)
customresourcedefinition.apiextensions.k8s.io "jobsets.jobset.x-k8s.io" deleted
$ kubectl get crd -o name | grep -c -E 'kueue|jobset'
0
$ kubectl get validatingwebhookconfiguration,mutatingwebhookconfiguration -o name | grep -c -E 'kueue|jobset'
0
$ kubectl get clusterrole -o name | grep -c -E 'kueue|jobset'
0
```

### 4. Multi-tenant GPU quota (the fair-share fence)

Two complementary fences keep ML teams sharing scarce GPUs fairly. The Kueue
`ClusterQueue` already carries an `nvidia.com/gpu` `nominalQuota` (it *queues*
GPU jobs: fair-share/borrow within a cohort). Add a hard per-namespace ceiling
with a plain **`ResourceQuota`** ([Part 08 ch.04](../08-day-2-operations/04-multi-tenancy-and-namespaces.md)):

```sh
# Hard cap: bookstore-ml may never hold more than 4 GPUs total (admission
# REJECTS over-cap). Kueue's ClusterQueue QUEUES fairly within that cap.
kubectl create -n bookstore-ml quota gpu-quota \
  --hard=requests.nvidia.com/gpu=4 --dry-run=client -o yaml \
  | kubectl apply -f -
kubectl get resourcequota -n bookstore-ml
```

The cap refuses a request over it, at admission and before any scheduling. The
probe in `batch/gpu-quota-probe.yaml` asks for five GPUs, and the denial below
is deliberate. From `examples/bookstore/ml/batch/`, apply it with a server dry
run, so nothing is stored:

```sh
kubectl apply --dry-run=server -f gpu-quota-probe.yaml
```

<!-- gate: output -->
```
Error from server (Forbidden): error when creating "gpu-quota-probe.yaml": pods "gpu-quota-probe" is forbidden: exceeded quota: gpu-quota, requested: requests.nvidia.com/gpu=5, used: requests.nvidia.com/gpu=0, limited: requests.nvidia.com/gpu=4
```

Changing both `"5"` values in the probe to `"4"` makes the same dry run succeed:

<!-- gate: output -->
```
pod/gpu-quota-probe created (server dry run)
```

A dry run stores nothing, so the quota still reads zero:

<!-- gate: output -->
```
NAME        REQUEST                        LIMIT   AGE
gpu-quota   requests.nvidia.com/gpu: 0/4           1s
```

Together: the **ResourceQuota** is the hard wall (one tenant cannot grab
everything); the **Kueue ClusterQueue + cohort** is the fair scheduler within
it (teams queue, borrow idle quota, and are preempted back to their share):
the multi-tenant GPU story, built on the [Part 04 ch.03](../04-scheduling/03-priority-and-preemption.md)
priority/preemption model rather than re-implementing it.

### 5. A submission path for researchers: `submit` and `why`

Without a submission path, a researcher writes the JobSet by hand. The JobSet
needs the queue label, the priority label, a ServiceAccount, the baseline, a
request that fits the queue's quota and a checkpoint claim. To learn why the
job waits, the researcher reads `status.conditions` on a Workload. This section
adds two commands. `submit` stamps the JobSet and applies it, and `why` says in
words what Kueue is doing with it.

The lab runs on CPU only, on kind. Kueue and JobSet are the real controllers,
installed from their pinned charts. The "training" is a shell loop that writes
a step counter to a checkpoint volume. Nothing here trains a model, and no GPU
is involved. The commands after this point need queues like those of step 8d,
which only the lab script creates, and the script removes them at the end. To
follow along, run the unit tests from `examples/ml-submit`, which need no
cluster, and then the lab script, which does both parts. The Quick Reference
has the command. The script needs a `kind-` kubectl context, kubectl 1.37, Helm
3.22, Docker, curl, jq and tar. It refuses a cluster that already has Kueue or
JobSet CRDs, and it downloads uv 0.14.0 itself and checks its SHA-256 before
using it. A recorded exception applies, as in 12.20: the ResourceFlavor, the
LocalQueue `research` of each tenant, the two WorkloadPriorityClasses
(`research-low` is 100 and `research-high` is 1000) and the tenant objects of
step 8e stay in the script. The chapter shows the team-a ClusterQueue and
describes the rest.

Four decisions shape this section.

- **Versions.** Steps 1 to 4 use Kueue 0.17.0 and JobSet 0.11.1. This section
  uses Kueue 0.21.1, the version 12.16, 12.20, 12.21 and 12.23 pin, and
  JobSet 0.13.1, the version 12.21 pins. The finer `QuotaReserved` reasons that `why` prints (`WaitingForQuota`,
  `ExceedsMaxQuota`) come from the feature gate
  `UnadmittedWorkloadsObservability`. It was alpha in Kueue 0.19 and on by
  default from 0.20. On 0.17.0 the reason is only `Pending`, and `why` prints
  Kueue's message for that case. That case is unit tested on a constructed
  object and was not run. Kueue v0.21.2 exists; the guide keeps 0.21.1 in those
  chapters.
- **Namespaces.** The lab uses `p12-03-team-a` and `p12-03-team-b`, with queue
  names of its own, and does not touch `bookstore-ml`. The Composition in 13.02
  stamps one LocalQueue per tenant
  ([13.02](../13-grand-capstone-bookstore-platform/02-tenancy-and-crossplane-onboarding.md)).
  `submit` uses the LocalQueue the spec names, or the namespace's only one, so
  the two meet there.
- **Serving.** `submit` is not for model servers. A server is not queued. It is
  requested from the platform as an `InferenceEndpoint`
  ([11.15](../11-advanced-production-patterns/15-platform-api-compositions-and-kro.md)).
- **Topology.** Topology-aware placement of a gang belongs to
  [12.25](25-placing-and-feeding-large-training-jobs.md), whose step 9 leaves a
  gang waiting with `TopologyPlacementFailed`. `why` prints
  `TopologyPlacementFailed` from the reason alone, and no placement failure was
  run in this chapter's lab.

What ran: transcript steps 8a to 8m, on one GitHub-hosted runner, as
[`labs/12-03-submit.sh`](../examples/security-lab/labs/12-03-submit.sh). The
script exited 0 and printed `checks failed: 0`. The runner job took a little
over 3 minutes, setup included. The footprint, from step 8l, is below. The
full transcript is in the
[evidence file](../examples/security-lab/evidence/12-03.txt).

<!-- gate: output -->
```
$ docker stats --no-stream --format '{{.Name}} {{.MemUsage}}' "$NODE"
bookstore-control-plane 933.6MiB / 15.61GiB
# ...
$ docker exec "$NODE" crictl stats -o json 2>/dev/null | jq -r '.stats[] | select(.attributes.labels["io.kubernetes.pod.namespace"] | startswith("p12-03")) | "\(.attributes.labels["io.kubernetes.pod.namespace"]) \(.attributes.metadata.name) \(((.memory.workingSetBytes.value // "0") | tonumber) / 1048576 | floor) MiB"' | awk '{t += $3; if ($2 ~ /controller|manager/) print} END {print "working set of all p12-03 Pods, in total: " t " MiB"}'
p12-03-kueue manager 55 MiB
p12-03-jobset controller 21 MiB
working set of all p12-03 Pods, in total: 76 MiB
```

The node container used 933.6 MiB of the runner's 15.61 GiB, so the lab needs
about 1 GiB free. The two controllers used 55 MiB (Kueue) and 21 MiB (JobSet),
and the working set of all p12-03 Pods came to 76 MiB.

#### The package, and what its tests do and do not prove

The tool is in [`examples/ml-submit`](../examples/ml-submit/). Its layout is:

```
ml-submit/
  pyproject.toml
  uv.lock
  src/bksubmit/    __main__.py, cli.py, kueue.py, quota.py, spec.py,
                   stamp.py, why.py
  tests/           test files, conftest.py, fixtures/ (7 recorded objects)
  ci/              the CI template (not run)
```

The project is not built or installed as a package. `pyproject.toml` sets
`package = false` under `[tool.uv]`, so `uv sync --locked` installs only the
locked dependencies: the Kubernetes client 37.0.3 and PyYAML 6.0.5, and pytest
and ruff from the dev group. No build backend is fetched, and `uv.lock` covers
every wheel the commands load. The commands run as `python -m bksubmit`.
Pinning packages by hash is 08.08's idea
([Step 3: the Python packages, from hashes](../08-day-2-operations/08-automation-scripts-that-are-safe-to-run.md#step-3-the-python-packages-from-hashes)),
done here with uv's lock. The client is 37.0.3 because the 37.x releases are
the client line that matches Kubernetes 1.37.

Two pieces of code are worth reading. The first makes Kueue's dictionary lists
look like the typed lists that `paginate` expects. `CustomObjectsApi` returns
dictionaries, and `paginate` reads attributes, so this adapter rebuilds the
shape (`kueue.py`):

```python
def listed(list_fn):
    """Make a custom-object list call look like a typed list, for kube_ops.paginate."""
    def call(*args, **kwargs):
        page = list_fn(*args, **kwargs)
        items = [SimpleNamespace(metadata=SimpleNamespace(uid=i["metadata"]["uid"]), raw=i)
                 for i in page.get("items", [])]
        token = (page.get("metadata") or {}).get("continue")
        return SimpleNamespace(items=items, metadata=SimpleNamespace(_continue=token))
    return call
```

The second is the read-back in `cli.py`, which follows the create path:

```python
    # A create answers 201, and client 37.0.3 deserializes only the 200 of a custom-object
    # patch, so the call returns None. Read the object back for its resourceVersion.
    result = result or kueue.jobset(namespace, spec.name)
```

The rest of the client code is 08.08's. Its helpers (`paginate`, `apply`,
`FieldConflict` and the others) live in `kube_ops.py`, which this tool imports
rather than copies. See
[the helpers](../08-day-2-operations/08-automation-scripts-that-are-safe-to-run.md#the-helpers-kube_opspy)
and
[where they live](../08-day-2-operations/08-automation-scripts-that-are-safe-to-run.md#where-the-helpers-live-and-how-to-reuse-them)
in 08.08.

Step 8b ran the locked install, the linter and the tests without touching the
cluster. Its transcript, with the prompts kept:

<!-- gate: output -->
```
$ (cd "$PKG" && uv sync --locked --managed-python --python 3.12 2>&1 | grep -E '^(Installed|Audited)')
Installed 33 packages in 53ms
$ (cd "$PKG" && uv run --frozen --no-sync python --version)
Python 3.12.16
$ (cd "$PKG" && uv run --frozen --no-sync python -c 'import kubernetes; print("kubernetes client", kubernetes.__version__)')
kubernetes client 37.0.3
$ (cd "$PKG" && uv run --frozen --no-sync ruff check --no-cache)
All checks passed!
$ (cd "$PKG" && uv run --frozen --no-sync pytest -q -p no:cacheprovider 2>&1 | tail -n 1)
91 passed in 0.09s
```

The install was 33 packages, the interpreter was CPython 3.12.16 managed by
uv, the Kubernetes client was 37.0.3, ruff found nothing, and all 91 tests
passed.

The same step also changed one hash on purpose. In a copy of `uv.lock`, one
wheel's hash was set to zeros. uv refused that file and installed nothing from
it:

<!-- gate: output -->
```
--- (deliberate) one wheel hash in a copy of uv.lock is changed to zeros: uv refuses the file and installs nothing from it
$ (cd tamper && UV_CACHE_DIR="$work/tamper-cache" UV_PROJECT_ENVIRONMENT="$work/tamper-venv" uv sync --locked --python 3.12 2>&1 | grep -E 'Failed to download|Hash mismatch|sha256:')
error: Failed to download `certifi==2026.11.20`
  cause: Hash mismatch for `certifi==2026.11.20`
           sha256:0000000000000000000000000000000000000000000000000000000000000000
           sha256:7422df25243767b9877031a2248cb14d09ddac9beee846f4cef3d5c9191d488f

check: uv stopped on the wrong hash: ok
check: ruff is clean: ok
check: the unit tests pass: ok
```

The run shows that a changed lock fails closed, before anything is installed.
It does not show that the lock is right. A hash binds a file to the lock, and
says nothing about whether the locked versions are the ones you want. The
uv docs state it only for proxied artifacts
([`concepts/indexes`](https://github.com/astral-sh/uv/blob/0.14.0/docs/concepts/indexes.md)),
so this claim rests on this run.

The 91 tests use a fake `CustomObjectsApi` with the real method names. Most
run against recorded Workloads: a running job that borrows, a job waiting for
quota, a gang over nominal plus borrowing, an evicted job, a finished job and a
job waiting on an admission check. The cases marked `test_constructed_` edit a
recorded object into a state the lab did not reach. They are an admitted job
whose Pods are not ready, a deactivated Workload, each other pending reason, an
unknown reason, and quota held for a reason other than a check. A queue with a
GPU group of two flavors is constructed too, for both the quota check and the
queue lines, and so is a JobSet with no Workload yet. The
`evicting` state, where Kueue has set `Evicted` and the Pods are still stopping,
has a recorded fixture, but the transcript never reaches it. The topology reason
is tested from the reason alone.

What no unit test can show is what the API server accepts. That is the live
half, and the transcript is it.

The CI workflow is a template in `ci/`. It installs uv at a pinned release and
checks it against that release's SHA-256. Then it runs `uv sync --locked`,
`ruff check` and `pytest`. It is the guide's first Python lint step, since no
earlier workflow runs a linter. The template was not run, and actionlint was not
run on it.

#### The platform side and the researcher's identity

The platform team builds a cohort of two ClusterQueues. Each team's queue can
borrow idle quota from the cohort and preempt lower priority work in its own
queue. This is the team-a queue from step 8d:

```yaml
apiVersion: kueue.x-k8s.io/v1beta2
kind: ClusterQueue
metadata: {name: p12-03-team-a-cq}
spec:
  cohortName: p12-03-research
  namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: p12-03-team-a}}
  preemption: {withinClusterQueue: LowerPriority}
  resourceGroups:
    - coveredResources: [cpu, memory]
      flavors:
        - name: p12-03-default
          resources:
            - {name: cpu, nominalQuota: "1", borrowingLimit: 500m}
            - {name: memory, nominalQuota: 1Gi, borrowingLimit: 512Mi}
```

`cohortName` is the v1beta2 field that puts two queues in one cohort. The
prose of Kueue's concepts page still says `.spec.cohort` while its examples
use `cohortName`, so check the API type when in doubt. `borrowingLimit: 500m`
caps how far team-a may borrow above its nominal CPU. Team-b sets no limit, so
it can borrow whatever the cohort has unused. `withinClusterQueue:
LowerPriority` lets a higher priority job preempt a lower one in the same
queue. Step 8j uses it.

Each tenant namespace gets a ServiceAccount named `trainer` for the Pods, with
no token mounted, and a `ckpt` claim for checkpoints. It also gets a
default-deny NetworkPolicy, and a ServiceAccount named `researcher` for the
person.

The lab's claim is ReadWriteOnce, which works because kind has one node. A gang
on several nodes needs a ReadWriteMany volume or object storage for the
checkpoint, as [12.21](21-training-that-survives-failure.md) says; `submit`
mounts whatever claim the spec names.

The transcript lists the objects:

<!-- gate: output -->
```
$ kubectl -n "$TA" get serviceaccount,persistentvolumeclaim,networkpolicy,role,rolebinding -o name
serviceaccount/default
serviceaccount/researcher
serviceaccount/trainer
persistentvolumeclaim/ckpt
networkpolicy.networking.k8s.io/default-deny
role.rbac.authorization.k8s.io/researcher
rolebinding.rbac.authorization.k8s.io/researcher
```

The researcher's Role lets them get, list, create, patch and delete JobSets,
get and list Workloads and LocalQueues, get and list Pods and Events, and read
Pod logs. A ClusterRole, limited by `resourceNames` to that tenant's own
ClusterQueue, lets them get that ClusterQueue and read the
WorkloadPriorityClasses. Nothing in either grants `create` on Pods, any access
to Secrets, or any write to `workloads/status`.

Step 8e asks the API server seven questions as the researcher. The answers are
in the transcript. The researcher's kubeconfig is built from a one-hour
ServiceAccount token, which the transcript does not print.

<!-- gate: output -->
```
$ ra auth can-i create jobsets.jobset.x-k8s.io -n p12-03-team-a
yes
$ ra auth can-i create jobsets.jobset.x-k8s.io -n p12-03-team-b
no
[exit 1]
$ ra auth can-i create pods -n p12-03-team-a
no
[exit 1]
$ ra auth can-i get secrets -n p12-03-team-a
no
[exit 1]
$ ra auth can-i get clusterqueues.kueue.x-k8s.io/p12-03-team-a-cq 2>/dev/null
yes
$ ra auth can-i get clusterqueues.kueue.x-k8s.io/p12-03-team-b-cq 2>/dev/null
no
[exit 1]
$ ra auth can-i patch workloads.kueue.x-k8s.io --subresource=status -n p12-03-team-a
no
[exit 1]
```

The researcher can create JobSets in their own namespace, and not in the
neighbour's. They cannot create Pods or read Secrets. They can read their own
ClusterQueue and not the other one. The last answer matters most. The
`workloads/status` subresource is where an admission check controller writes a
check's state. A researcher who could patch it could mark their own check as
Ready. Step 8k sets that state by hand, as the platform side would. 12.16 Part 3
builds an admission check that waits for capacity
([12.16, Part 3](16-sharing-a-gpu-fleet.md#part-3-an-admission-check-that-waits-for-capacity)).

The `no` for Pods is not a fence by itself. Creating a JobSet still creates
Pods, through the JobSet controller, so the `restricted` label on the
namespace is what limits those Pods, not this Role. In the same way `submit`
is a convenience and not a gate. A researcher can `kubectl apply` a bare JobSet
with no queue label, and the lab's Kueue values (step 8c) leave out
`manageJobsWithoutQueueName`, so that JobSet would run outside the queue. To
make the queue mandatory, keep `manageJobsWithoutQueueName: true`, as steps 1
to 4 do, and keep Pod Security at `restricted`.

#### `submit`

The researcher writes a short spec. This is the first job's spec, from step
8f. The `image` is pinned by digest. `command` is the shell loop. `workers` is
the number of Pods in the gang. `cpu` and `memory` are per worker. `priority`
names a WorkloadPriorityClass, and `checkpoint` names the claim that mounts at
`/ckpt`. Two more fields are optional. `queue` names a LocalQueue, for a
namespace that has more than one, and `maxRestarts` (default 2, from 0 to 10)
says how many times a failed gang restarts.

```yaml
name: tune-1
image: busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662
command:
  - sh
  - -c
  - |
    d=$CKPT_DIR/$RANK; mkdir -p "$d"; s=$(cat "$d/step" 2>/dev/null || echo 0)
    trap 'echo "rank $RANK: SIGTERM at step $s"; exit 143' TERM
    echo "rank $RANK of $WORLD_SIZE resumed from step $s"
    while [ "$s" -lt 150 ]; do s=$((s+1)); echo "$s" > "$d/step.tmp"; mv "$d/step.tmp" "$d/step"; sleep 1; done
    echo "rank $RANK finished at step $s"
workers: 2
cpu: 250m
memory: 64Mi
priority: research-low
checkpoint: ckpt
```

`submit` turns that spec into a JobSet with the following stamped on it:

| Stamped | Purpose |
| --- | --- |
| `kueue.x-k8s.io/queue-name` | the named LocalQueue, or the only one |
| `kueue.x-k8s.io/priority-class` | the WorkloadPriorityClass |
| `serviceAccountName: trainer` | its own ServiceAccount, no token |
| the baseline | [01.01](../01-core-workloads/01-pods.md#baseline) |
| per-Pod requests and memory limit | the limit equals the memory request |
| `CKPT_DIR` and `RANK` | `/ckpt/<name>`; RANK from the completion index |
| one Job of N Indexed workers | Kueue admits the whole gang, or none |
| `failurePolicy.maxRestarts` (default 2), Pod `restartPolicy: Never`, Job `backoffLimit: 0` | a failed rank restarts the whole gang, up to `maxRestarts` times ([12.21](21-training-that-survives-failure.md) teaches restarts) |

The first run is a server-side dry run. The API server validates the object
and stores nothing:

<!-- gate: output -->
```
$ submit tune-1.yaml --dry-run
queue research -> p12-03-team-a-cq; priority research-low (100); 2 workers; the gang asks cpu 500m, memory 128Mi
quota check: fits flavor p12-03-default
dry run: the API server accepted jobset/tune-1 and stored nothing
apiVersion: jobset.x-k8s.io/v1alpha2
kind: JobSet
metadata:
  name: tune-1
  namespace: p12-03-team-a
  labels:
    app.kubernetes.io/name: tune-1
    app.kubernetes.io/managed-by: bksubmit
    kueue.x-k8s.io/queue-name: research
    kueue.x-k8s.io/priority-class: research-low
spec:
```

The real run comes next, and then the same command again:

<!-- gate: output -->
```
$ submit tune-1.yaml
queue research -> p12-03-team-a-cq; priority research-low (100); 2 workers; the gang asks cpu 500m, memory 128Mi
quota check: fits flavor p12-03-default
jobset/tune-1 created in p12-03-team-a (field manager bksubmit)
checkpoint claim ckpt at /ckpt; CKPT_DIR=/ckpt/tune-1
next: why tune-1
$ submit tune-1.yaml
queue research -> p12-03-team-a-cq; priority research-low (100); 2 workers; the gang asks cpu 500m, memory 128Mi
quota check: fits flavor p12-03-default
jobset/tune-1 unchanged in p12-03-team-a (field manager bksubmit)
checkpoint claim ckpt at /ckpt; CKPT_DIR=/ckpt/tune-1
next: why tune-1
```

The second run changes nothing, and the tool says so. `submit` applies the
JobSet with server-side apply under the field manager `bksubmit`, which is
safe to run twice
([08.08](../08-day-2-operations/08-automation-scripts-that-are-safe-to-run.md#the-helpers-kube_opspy)).
Apply can also create the object. With client 37.0.3, a create returns HTTP
201, and the client returns `None` for it, because its response map holds only
200 and 401 for custom-object patches. So the code reads the object back for
its `resourceVersion`, as the excerpt above shows.

`submit` refuses two things on purpose, before it sends the JobSet, and the
API server refuses a third. Step 8i shows each one.

<!-- gate: output -->
```
--- (deliberate) the gang asks for more than nominal plus borrowing: submit refuses before anything is sent
$ submit xl.yaml
queue research -> p12-03-team-a-cq; priority research-low (100); 8 workers; the gang asks cpu 2, memory 512Mi
quota check: cpu: asks 2, the most this queue can hold is 1500m (nominal 1 + borrowingLimit 500m)
refused: the gang can never fit this queue (--allow-over-quota sends it anyway; Kueue then holds it pending)
[exit 2]
```

This gang asks for 2 CPU. The most this queue can hold is 1500m, its nominal
quota plus its borrowing limit, so the gang can never fit. The check is
advisory. The lab also sent the gang with `--allow-over-quota`, and `why xl`
then reported Kueue's own reason for it, `ExceedsMaxQuota`, with Kueue's
message beside it:

<!-- gate: output -->
```
$ why xl
jobset      xl (workload jobset-xl-c4352, queue research, priority research-low = 100)
state       PENDING: can never be admitted as written: the gang asks for more than the queue's nominal quota plus its borrowing limit
asks        cpu 2, memory 512Mi
queue       cpu: 1500m reserved of 1 nominal, 500m borrowed from the cohort (limit 500m)
            memory: 384Mi reserved of 1Gi nominal
            2 admitted, 1 pending in p12-03-team-a-cq
kueue says  couldn't assign flavors to pod set worker: insufficient quota for cpu in flavor p12-03-default, previously considered podsets requests (0) + current podset request (2) > maximum capacity (1500m)
next        submit fewer workers or smaller requests, or ask the platform team for more quota
```

<!-- gate: output -->
```
--- (deliberate) a tag instead of a digest
$ submit tagged.yaml
refused: image: pin it by digest (name@sha256:<64 hex>); a tag can move
[exit 2]
```

A tag can move to another image, so the spec must pin a digest.

<!-- gate: output -->
```
--- (deliberate) team-a's researcher asks for team-b's namespace
$ submit tune-1.yaml -n p12-03-team-b
API error 403: localqueues.kueue.x-k8s.io is forbidden: User "system:serviceaccount:p12-03-team-a:researcher" cannot list resource "localqueues" in API group "kueue.x-k8s.io" in the namespace "p12-03-team-b"
[exit 1]
```

Team-a's researcher cannot submit into team-b's namespace. The API refuses the
request, because that researcher may not list LocalQueues there, and the tool
exits with status 1.

`submit` refuses only what can never fit. Whether a gang fits now is Kueue's
decision. A queue with a cohort and no `borrowingLimit` is never refused, since
the cohort decides how much it can borrow. A queue with no `cohortName` cannot
borrow, so a missing limit counts as zero there. If the identity cannot read
the ClusterQueue (a 403), or the LocalQueue points at one that does not exist
(a 404), `submit` says that it skipped the check and sends the JobSet; `why`
leaves the queue lines out in the same cases. The check judges each resource against the flavors of the resource
group that covers it, so a queue with CPU and memory in one group and
`nvidia.com/gpu` in another is not refused for the wrong reason. That layout
is covered by unit tests on a constructed queue only. The spec has `cpu` and
`memory` and no GPU field, so no live step asked for a GPU.

#### `why`

The verdict of `why` comes from the Workload's conditions alone. It checks them
in a fixed order, and the first match gives the verdict:

1. `Finished` is true: finished.
2. `spec.active` is false: deactivated. `why` prints Kueue's `Evicted` reason
   and message when there is one, which says whether a person, a `PodsReady`
   timeout or a rejected check deactivated it, and tells the researcher to ask
   the platform team, since the researcher's Role cannot write a Workload.
3. `Evicted` is true while quota is still held: evicting.
4. `Admitted` is true: running.
5. `QuotaReserved` is true and an admission check is not Ready: waiting on the
   check.
6. `QuotaReserved` is false: pending, with the reason.

A job that was evicted and has lost its quota is reported as evicted, with the
reason. The third case is the short window after Kueue sets `Evicted` while
the Pods are still stopping and quota is still held. No transcript step caught
that window. It is tested from a recorded object only.

`why` words the ten reasons below itself. They come from Kueue 0.21.1's
`workload_types.go`, and Kueue's own message is printed beside them on a
`kueue says` line. Any other reason, and that file has several more, prints
Kueue's reason and message unchanged.

| Reason | `why` says | Next step |
| --- | --- | --- |
| `WaitingForQuota` | too little unused quota | wait, or ask for less |
| `ExceedsMaxQuota` | can never be admitted | fewer workers, or more quota |
| `NoMatchingFlavor` | no flavor matches | remove the selector, or ask |
| `Misconfigured` | a queue is missing | ask the platform team |
| `Suspended` | the queue is stopped | ask when it resumes |
| `WaitingForPreemptedWorkloads` | victims still stopping | nothing to do |
| `TopologyPlacementFailed` | topology cannot be placed | relax it (12.25) |
| `WaitingForPodsReady` | an earlier gang not ready | nothing to do |
| `PendingEvaluation` | Kueue has not looked yet | wait, then run `why` |
| `Pending` | an older Kueue, no finer reason | read the message |

The four live cases follow. Each is copied from the transcript.

First, a job that runs and borrows, from step 8g:

<!-- gate: output -->
```
$ why tune-1
jobset      tune-1 (workload jobset-tune-1-74095, queue research, priority research-low = 100)
state       RUNNING: admitted: it holds quota
queue       cpu: 1500m reserved of 1 nominal, 500m borrowed from the cohort (limit 500m)
            memory: 384Mi reserved of 1Gi nominal
            2 admitted, 0 pending in p12-03-team-a-cq
next        nothing to do
```

`tune-1` holds its quota and borrows 500m from the cohort, which is its limit.

Second, a job that waits for quota, from step 8h. The list at the end is
`--page-size 2`, so `why` follows the continue token to read all three jobs:

<!-- gate: output -->
```
$ why tune-3
jobset      tune-3 (workload jobset-tune-3-817e5, queue research, priority research-low = 100)
state       PENDING: waiting for quota: the queue and its cohort have too little unused quota right now
asks        cpu 500m, memory 128Mi
queue       cpu: 1500m reserved of 1 nominal, 500m borrowed from the cohort (limit 500m)
            memory: 384Mi reserved of 1Gi nominal
            2 admitted, 0 pending in p12-03-team-a-cq
kueue says  couldn't assign flavors to pod set worker: insufficient unused quota for cpu in flavor p12-03-default, 500m more needed
next        wait for a running job of this queue or cohort to finish, or ask for less
$ why --page-size 2
JOBSET                      STATE       REASON
tune-1                      running     Admitted
tune-2                      running     Admitted
tune-3                      pending     WaitingForQuota
3 workloads, read in 2 list call(s) of at most 2
```

The counts on the queue line come from the ClusterQueue's status, not from the
Workload, and they are approximate. This block reads `0 pending` for a job that
is pending, and an earlier recording of the same step read `1 pending`. Trust
the state, the `asks` line and Kueue's own message over those counts.

Third, a job that is preempted, from step 8j. `hi-1` took quota from `tune-2`.
`why` names the preemptor and the mechanism, and the next line says what
happens next. When `hi-1` finished, `tune-2` was admitted again and resumed
from its checkpoint:

<!-- gate: output -->
```
$ why "$VICTIM"
jobset      tune-2 (workload jobset-tune-2-6ac2e, queue research, priority research-low = 100)
state       EVICTED: preempted by hi-1 (priority 1000): prioritization in the ClusterQueue (InClusterQueue)
now         back in the queue, waiting for quota: the queue and its cohort have too little unused quota right now
asks        cpu 1, memory 256Mi
queue       cpu: 1 reserved of 1 nominal
            memory: 256Mi reserved of 1Gi nominal
            2 admitted, 1 pending in p12-03-team-a-cq
kueue says  couldn't assign flavors to pod set worker: insufficient unused quota for cpu in flavor p12-03-default, 500m more needed
next        wait for a running job of this queue or cohort to finish, or ask for less
```

<!-- gate: output -->
```
$ why "$VICTIM"
jobset      tune-2 (workload jobset-tune-2-6ac2e, queue research, priority research-low = 100)
state       RUNNING: admitted: it holds quota
queue       cpu: 1500m reserved of 1 nominal, 500m borrowed from the cohort (limit 500m)
            memory: 384Mi reserved of 1Gi nominal
            2 admitted, 0 pending in p12-03-team-a-cq
next        nothing to do
$ kubectl -n "$TA" logs -l "jobset.sigs.k8s.io/jobset-name=$VICTIM" --max-log-requests 8 | grep resumed | sort | head -n 2
rank 0 of 4 resumed from step 13
rank 1 of 4 resumed from step 12
```

[12.16](16-sharing-a-gpu-fleet.md#what-a-team-sees-when-its-job-is-preempted)
lists the other preemption reasons.
[12.21, Drill 7](21-training-that-survives-failure.md#drill-7-kueue-preempts-a-trainjob)
shows what a preemption does to a run, and the checkpoint volume in that
chapter is what saves the work.

Fourth, a job that waits on an admission check, from step 8k. `sweep-1` has
quota, but its check, `p12-03-manual-check`, is still `Pending`. The check is
outside the job, so `why` says to ask who runs the check controller. The queue
line reads `0 admitted, 0 pending` and does not mean the job is missing. By the
API type's own comment, Kueue counts a workload that holds quota and is not yet
admitted under `reservingWorkloads`, which `why` does not print. The lab sets
the check's state by hand, and then the job runs:

<!-- gate: output -->
```
$ why sweep-1
jobset      sweep-1 (workload jobset-sweep-1-d3e42, queue research, priority research-low = 100)
state       WAITING: quota is reserved, but admission check(s) p12-03-manual-check have not passed
queue       cpu: 500m reserved of 1 nominal
            memory: 128Mi reserved of 1Gi nominal
            0 admitted, 0 pending in p12-03-team-b-cq
check       p12-03-manual-check: Pending
next        an admission check is outside your job: ask who runs the check controller (p12-03-manual-check)
```

<!-- gate: output -->
```
$ why sweep-1
jobset      sweep-1 (workload jobset-sweep-1-d3e42, queue research, priority research-low = 100)
state       RUNNING: admitted: it holds quota
queue       cpu: 500m reserved of 1 nominal
            memory: 128Mi reserved of 1Gi nominal
            1 admitted, 0 pending in p12-03-team-b-cq
next        nothing to do
```

`why` does not show queue position. That is the visibility API, which lists
pending workloads with a position in the queue. It is beta since Kueue 0.9 and
on by default, and it is served from its own API group,
`visibility.kueue.x-k8s.io`, which the researcher's Role above does not cover.
Neither command calls it, and this section does not run it. `why` also
changes nothing. It reads the
Workload, the ClusterQueue, the LocalQueue and the JobSet, and prints a
verdict. Any fix is for the researcher or the platform team to make.

#### Cleanup

Step 8m removed both charts, the queue objects and the CRDs. Its checks found
zero Kueue or JobSet CRDs and zero p12-03 namespaces left.

<!-- gate: output -->
```
$ echo "Kueue and JobSet CRDs left: $(kubectl get crd -o name | grep -c -E 'kueue|jobset')"
Kueue and JobSet CRDs left: 0
$ echo "p12-03 namespaces left: $(kubectl get namespace -o name | grep -c p12-03)"
p12-03 namespaces left: 0

checks failed: 0
```

#### When this becomes a controller

`submit` and `why` are scripts, and each command runs once. A team that wants
the stamping and the verdict in a loop, or on every new JobSet, writes a
controller. In Python the route is Kopf, the Kubernetes Operators Framework,
version 1.45.2 on PyPI, which needs Python 3.11 or later. The Go route, the
one that suits a tool that must reconcile at scale, is in 11.14's
[client tooling](../11-advanced-production-patterns/14-controller-engineering-and-testing.md#client-tooling).

**Cited, not run.** Each item has the source the section relies on.

- **Topology placement failure.** `TopologyPlacementFailed` is in the table
  from the reason constant
  `WorkloadQuotaReservedReasonTopologyPlacementFailed` in Kueue's
  [`workload_types.go`](https://github.com/kubernetes-sigs/kueue/blob/v0.21.1/apis/kueue/v1beta2/workload_types.go)
  (line 1067), and a constructed unit test covers its wording. Chapter
  [12.25](25-placing-and-feeding-large-training-jobs.md) owns the live case.
- **The other pending reasons.** `NoMatchingFlavor`, `Misconfigured`,
  `Suspended`, `WaitingForPreemptedWorkloads`, `WaitingForPodsReady` and
  `PendingEvaluation` come from the same file (lines 1040 to 1100). Constructed
  unit tests cover them. No step reached them.
- **A queue with more than one resource group.** The usual layout puts CPU
  and memory in one group and GPUs in another. The quota check and the queue
  lines of `why` handle it, and constructed unit tests cover it. The lab's
  queues have one group with one flavor, and the spec has no GPU field.
- **The transient `evicting` state.** `Evicted` true while quota is still held
  is in a recorded fixture and a unit test, not in the runner transcript.
- **Queue position.** The visibility API is cited from
  [Kueue's page on pending workloads](https://kueue.sigs.k8s.io/docs/tasks/manage/monitor_pending_workloads/pending_workloads_on_demand/).
  Neither command calls it.
- **A real admission check controller.** The lab set the check's state by
  hand. The real `ProvisioningRequest` run is
  [12.16, Part 3](16-sharing-a-gpu-fleet.md#part-3-an-admission-check-that-waits-for-capacity),
  and the check semantics are on
  [Kueue's admission check page](https://kueue.sigs.k8s.io/docs/concepts/admission_check/).
- **Kueue 0.17.0 with `why`.** The chapter's own install would report the
  older `Pending`, because `UnadmittedWorkloadsObservability` is alpha in 0.19
  and beta, on by default, from 0.20
  ([`kube_features.go`](https://github.com/kubernetes-sigs/kueue/blob/v0.21.1/pkg/features/kube_features.go),
  lines 1461 to 1464). A constructed unit test covers it.
- **`submit` as a controller.** Kopf ([docs](https://docs.kopf.dev/en/stable/),
  1.45.2 on PyPI) and client-go (11.14) are cited only.
- **The CI template.** `ci/.github-workflows-submit.yml` was never executed
  and not linted with actionlint.
- **GPUs and real training.** The job is a shell loop that writes a step
  counter to the checkpoint volume.

## How it works under the hood

- **`suspend` is the whole trick.** `Job.spec.suspend`/`JobSet.spec.suspend`,
  when true, makes the controller create **zero** Pods (and delete existing
  ones). Kueue's admission loop: intercept the job, ensure it is created
  **suspended**, create a **`Workload`** object describing its total resource
  ask, and only when that ask fits the target `ClusterQueue`'s available quota
  (its own `nominalQuota` ± what it may *borrow* from its **cohort**, subject to
  fair-sharing/preemption) does Kueue patch `suspend: false`. Because Pods
  *never exist* until the whole job is admitted, there is **no partial
  placement to deadlock and nothing to garbage-collect** if it waits: that is
  why the suspend-gate is the clean, Kubernetes-native gang mechanism (vs. a
  scheduler that has to place-then-evict). The parallel to
  [Part 11 ch.03](../11-advanced-production-patterns/03-api-priority-and-fairness.md)
  is exact: APF bounds inflight apiserver requests per PriorityLevel; Kueue
  bounds admitted Jobs per ClusterQueue; both decouple *what is submitted*
  from *what is allowed to run now*, preventing one client from monopolising
  shared capacity.
- **Kueue's objects, precisely.** `ResourceFlavor` = a named capacity class
  (optionally pinned to nodes via `nodeLabels`, e.g. GPU vs CPU pools).
  `ClusterQueue` = cluster-scoped quota + policy: `resourceGroups` map covered
  resources (`cpu`, `memory`, `nvidia.com/gpu`, …) to flavors with a
  `nominalQuota`; a **cohort** lets ClusterQueues lend/borrow unused quota;
  `preemption`/`fairSharing` decide reclamation. Two per-resource knobs, set on
  each entry under a flavor's `resources`, tune fairness without unlimited
  borrowing: **`borrowingLimit`** caps how far *above* `nominalQuota` the queue
  may borrow from its cohort, so one team cannot take all idle quota, and
  **`lendingLimit`** caps how much of its *own* `nominalQuota` it lends to
  peers, so a floor is never lent away. Both must be unset when the
  ClusterQueue has no `cohortName`.
  `LocalQueue` = a namespaced pointer to a ClusterQueue (the team's submission
  handle, so RBAC and quota are per-namespace). `Workload` = the per-job
  bookkeeping object Kueue reconciles (you watch it to see *why* a job is
  pending: `QuotaReserved`/`Admitted` conditions, or ask `why`, section 5). A
  job opts in purely with the label `kueue.x-k8s.io/queue-name`. Kueue ships
  integrations for plain `Job`, `JobSet`, and the Kubeflow training operators;
  it *wraps* them, it is not a new workload type.
- **Quota is not capacity.** Kueue checks a gang against the ClusterQueue's
  quota, which is a logical count. It does not look at free nodes. So a gang
  can be admitted and then placed only in part, when fragmentation or a slow
  autoscaler leaves some Pods Pending. The admitted Pods then hold their
  share of the quota while they wait. `waitForPodsReady` with
  `blockAdmission: true` is the guard: Kueue evicts a workload whose Pods are
  not ready within the timeout, and it admits nothing else until the admitted
  workload is ready. The Kueue documentation warns that this can still
  deadlock when the physical availability of resources does not match the
  configured quotas, and this guard does not change that. Keep the quota no
  larger than the nodes that can run it.
- **JobSet, precisely.** A `JobSet` is `replicatedJobs` (each a Job template
  with a replica count), an optional `dependsOn` (bring groups up in order:
  e.g. a parameter server before workers; `startupPolicy` is deprecated), a
  `successPolicy` (when the whole set counts as succeeded), and a managed
  **headless Service** so workers get stable DNS to rendezvous. It is the
  modern, general replacement for
  hand-rolled "N Jobs + a Service" and for per-framework operators when you
  just need coordinated Jobs; combined with Kueue, the *whole* JobSet is the
  admission unit, so its quota is reserved as one block. Where the Pods land
  is still the scheduler's call, as the quota note above describes.
- **Volcano, and the contrast.** Volcano is an *alternative batch scheduler*:
  you submit a `Volcano Job` or annotate Pods into a **`PodGroup`** with a
  `minMember`; Volcano's scheduler admits the group **only** when `minMember`
  Pods can be placed (gang at the *scheduler* level), and adds queues,
  fair-share, and co-scheduling/bin-pack plugins. Kueue (with the default
  kube-scheduler) gates at *admission* via suspend; Volcano gates at
  *scheduling* via PodGroup. **When which:** Kueue when you want the
  Kubernetes-native queue/quota/fair-share layer over standard Jobs/JobSets/
  Kubeflow (the common, recommended path, and what the Bookstore uses); Volcano
  when you need scheduler-level gang/co-scheduling or your stack (Spark, MPI
  operator, some HPC) standardised on it. They can coexist but you generally
  lead with one; this guide leads with Kueue and treats Volcano as the
  scheduler-level alternative.
- **How this layers on Part 04 ch.03.** Priority/preemption
  ([Part 04 ch.03](../04-scheduling/03-priority-and-preemption.md)) still
  applies *within* this: Kueue can **preempt** lower-priority admitted
  Workloads to admit a higher-priority one (reclaiming borrowed quota), and
  PriorityClass still orders Pods once admitted. The new layer is **the group
  and the queue**: Part 04 ch.03 answered "who wins a node"; Kueue/JobSet answer
  "does this *whole multi-Pod job* get to start *at all, now*, within my team's
  fair share". Gang scheduling is the missing primitive between "a Job"
  (ch.07) and "preemption" (ch.03), specifically for distributed ML.
- **GPU quota = two fences.** A `ResourceQuota` with
  `requests.nvidia.com/gpu` is **admission-time and hard**; over-cap Pods are
  *rejected* ([Part 08 ch.04](../08-day-2-operations/04-multi-tenancy-and-namespaces.md)).
  A Kueue `ClusterQueue` `nominalQuota` for `nvidia.com/gpu` is **queueing and
  fair**; over-quota jobs *wait* (and can borrow idle cohort quota, or be
  preempted back). You want both: the ResourceQuota stops any tenant
  monopolising GPUs even by mistake; Kueue makes the *sharing within* that cap
  fair and high-utilisation (which closes the
  [Part 06 ch.06](../06-production-readiness/06-capacity-and-cost.md) /
  [ch.02](02-gpus-and-accelerators.md) "keep the expensive GPU busy" loop).

**Core workload-aware scheduling.** Kubernetes is building its own gang
primitive. The
[feature gates page](https://kubernetes.io/docs/reference/command-line-tools-reference/feature-gates/)
lists `GenericWorkload` as beta in 1.37, with a default of `false`. The core
`Workload` and `PodGroup` types have `scheduling.k8s.io/v1beta1` reference
pages. On a 1.37 lab cluster, that API group lists only PriorityClass:

<!-- gate: output -->
```
NAME              SHORTNAMES   APIVERSION             NAMESPACED   KIND
priorityclasses   pc           scheduling.k8s.io/v1   false        PriorityClass
```

Built-in gang scheduling on 1.37 needs two things, and both are off by
default: the `GenericWorkload` feature gate and the `scheduling.k8s.io/v1beta1`
API group
([1.37 PodGroup docs](https://v1-37.docs.kubernetes.io/docs/concepts/workloads/podgroup-api/),
checked 2026-12-23). Unless an administrator enables both, the default
scheduler still places Pods independently, and this chapter's Kueue path does
not change.

As of 2026-12-23: in 1.38, topology-aware scheduling, the CompositePodGroup
API and the Job integration are Beta. The gates and the `v1beta1` API group
are still off by default. General Availability for the Workload and PodGroup
APIs and gang scheduling is now aimed at 1.39, with topology-aware scheduling
and CompositePodGroup to follow later
([1.38 workload-aware scheduling post](https://kubernetes.io/blog/2026/12/17/kubernetes-v1-38-workload-aware-scheduling/),
2026-12-17). The labs here run 1.37, because no 1.38 kind node image exists
yet. The core
`Workload` shares its name with Kueue's, which is why this chapter's commands
spell Kueue's as `workloads.kueue.x-k8s.io`.

## Production notes

> **In production:** never run distributed training through a bare `Job`. Model
> it as a **JobSet** (or a training operator) and put **Kueue** in front so the
> *whole* gang is admitted via `suspend`. Without that, the scheduler places
> Pods one at a time, and two gangs can each hold part of the GPUs while
> waiting for the rest. Kueue narrows that risk but does not remove it, so
> keep `waitForPodsReady` on. Make the queue/quota objects part of the
> platform, not per-team afterthoughts.

> **In production:** size **`ClusterQueue` quota + cohorts** so ML teams share
> GPUs fairly: each team a `LocalQueue` → its `ClusterQueue`; group them in a
> **cohort** so idle GPUs are *borrowable* but reclaimable (preemption) back to
> a team's fair share when it submits. Pair with a hard per-namespace
> `ResourceQuota` on `requests.nvidia.com/gpu` as the inviolable ceiling. This
> is the [Part 08 ch.04](../08-day-2-operations/04-multi-tenancy-and-namespaces.md)
> multi-tenancy story with accelerators as the scarce resource.

> **In production:** install JobSet/Kueue/Volcano via **pinned charts** in
> their own namespaces and treat upgrades like any control-plane component
> (test on a canary cluster; the CRD schemas evolve:
> `kueue.x-k8s.io/v1beta2` here). The CRD-intrinsic dry-run rule applies: the
> manifests are schema-correct but need the CRDs installed first (their headers
> document this, like every CRD object in this guide).

> **In production:** choose **Kueue vs Volcano deliberately**, do not run both
> as competing schedulers by accident. Default to **Kueue + kube-scheduler**
> (Kubernetes-native queue/quota/fair-share over Jobs/JobSets/Kubeflow). Adopt
> **Volcano** when you need scheduler-level gang/co-scheduling or your batch
> stack (Spark/MPI/HPC) standardised on it. Document which one is the cluster's
> batch system.

> **In production:** give each tenant its own `LocalQueue`, and grant the
> researcher a `ClusterRole` by `resourceNames` for that tenant's ClusterQueue
> only. Never grant `workloads/status`: an admission check controller writes
> there, and a researcher who can write it can clear their own check. The
> researcher's Role still lets them create JobSets, and so Pods, so the
> `restricted` label on the namespace is what bounds those Pods. `submit` is a
> convenience, not a gate: keep `manageJobsWithoutQueueName: true` so a JobSet
> applied without the queue label stays suspended. Lock the
> submit tool's dependencies with hashes, and run `uv sync --locked` in CI so a
> changed lock fails the build. A Workload's conditions are Kueue's API, so pin
> the Kueue version the tool's reason table was written for, here 0.21.1.

> **In production:** keep training **checkpointing** so a preempted/evicted
> gang resumes instead of restarting from zero; fair-sharing/preemption (and
> spot GPU nodes) *will* interrupt long jobs, and an un-checkpointed 6-hour
> training that gets preempted at hour 5 is a pure-loss incident. (Checkpoint
> storage = a PVC; the training-operator chapter ([ch.04](04-distributed-training.md)) builds this. Note that
> gang preemption makes checkpointing mandatory, not optional.)

## Quick Reference

```sh
# Install JobSet + Kueue (pinned charts; label each namespace restricted first,
# as Hands-on step 1 shows)
JOBSET_VERSION="0.11.1" ; KUEUE_VERSION="0.17.0"
helm install jobset oci://registry.k8s.io/jobset/charts/jobset \
  --version "$JOBSET_VERSION" -n jobset-system --wait \
  --set image.tag='v0.11.1@sha256:88154814bfd507042c5e7d3ea551c0a214a6d9b319e1fb2c7110532055c0b5c5'
helm install kueue oci://registry.k8s.io/kueue/charts/kueue \
  --version "$KUEUE_VERSION" -n kueue-system --wait \
  -f examples/bookstore/ml/batch/kueue-values.yaml

# Capacity / queue / submit (CRD-backed — needs the CRDs from above first)
kubectl apply -f examples/bookstore/ml/batch/kueue-resourceflavor.yaml
kubectl apply -f examples/bookstore/ml/batch/kueue-clusterqueue.yaml
kubectl apply -f examples/bookstore/ml/batch/kueue-localqueue.yaml
kubectl apply -f examples/bookstore/ml/batch/recommender-jobset.yaml

# Observe gang admission via suspend
kubectl get jobset,workloads.kueue.x-k8s.io -n bookstore-ml
kubectl get clusterqueue bookstore-ml-cq -o wide
# On Kueue 0.21 the reason reads WaitingForQuota; on 0.17.0 it reads Pending.
kubectl get workloads.kueue.x-k8s.io -n bookstore-ml -o yaml \
  | grep -A3 'conditions:'                               # why pending
kubectl create -n bookstore-ml quota gpu-quota --hard=requests.nvidia.com/gpu=4

# The lab: Part A runs the unit tests, Part B runs both commands on kind. It
# needs a kind- kubectl context with no Kueue or JobSet CRDs, and it removes
# everything it creates. It downloads its own pinned uv.
bash full-guide/examples/security-lab/labs/12-03-submit.sh

# Submit and why (examples/ml-submit; uv 0.14.0; run from that directory).
# These need queues like those of step 8d, which the lab creates and removes.
uv sync --locked --managed-python --python 3.12
PYTHONPATH=src:../ops-scripts/python uv run --frozen --no-sync python -m bksubmit -n TEAM-NS submit JOB.yaml --dry-run
PYTHONPATH=src:../ops-scripts/python uv run --frozen --no-sync python -m bksubmit -n TEAM-NS why [JOBSET]
uv run --frozen --no-sync pytest -q
```

The objects behind these commands are the files in `examples/bookstore/ml/batch/`.
They are not repeated here, so that no partial manifest gets applied by mistake.

Checklist:

- [ ] Distributed training is a **JobSet** (or training operator), never a bare Job
- [ ] **Kueue** fronts it: created suspended, admitted as a *whole gang*
- [ ] `ResourceFlavor` + `ClusterQueue` (+ `cohortName`) + `LocalQueue` define quota/fair-share
- [ ] Hard `ResourceQuota` on `requests.nvidia.com/gpu` as the per-ns ceiling, and a denied over-cap request seen
- [ ] `manageJobsWithoutQueueName: true`, scoped by namespace label, so an unqueued Job stays suspended
- [ ] Kueue vs Volcano chosen deliberately and documented (not both by accident)
- [ ] CRD-backed manifests carry the CRD-intrinsic note; installs are pinned-Helm
- [ ] Long training checkpoints (gang preemption/spot *will* interrupt it)
- [ ] A researcher submits through a path that stamps the queue label, the
  priority class, the baseline and the checkpoint claim, and refuses a tag
- [ ] "Why is it pending" is a read-only command the researcher can run, not a
  request to the platform team

## Test your understanding

> Try each before opening the answer drawer. The act of trying is the exercise; the answer is the check.

1. **Why does a bare `Job` with `parallelism: 4` deadlock a distributed training run when the cluster has only 3 GPUs available?**
   <details><summary>Show answer</summary>

   The default scheduler is per-Pod. It schedules workers 1, 2, 3; three GPUs are now bound. Worker 4 can't schedule because no GPU is free. Workers 1-3 are blocking on rendezvous waiting for worker 4 (PyTorch's `init_process_group` blocks until world-size workers connect). The three GPUs sit idle, the job never makes progress, and the deadlock holds resources from other jobs that could have used them. Gang scheduling (JobSet + Kueue or Volcano) says "admit all 4 or none": if 4 GPUs aren't free, the workload stays suspended and other jobs proceed.

   </details>

2. **You have 8 GPUs and three teams (research, prod-train, demo). Research wants 60% on average, prod-train wants 30% guaranteed, demo wants 10%. How do you express this in Kueue?**
   <details><summary>Show answer</summary>

   Create one `ClusterQueue` per team, each with `cohortName: ml-shared` (the
   v1beta2 field name). GPUs are whole units, so nominal quotas must be
   integers: 5 for research, 2 for prod-train and 1 for demo. They sum to the 8
   installed and round the 60/30/10 split. On prod-train's `nvidia.com/gpu`
   entry, set `lendingLimit: 0` so its 2 GPUs are never lent. Set
   `borrowingLimit: 3` on research and `borrowingLimit: 1` on demo, so each can
   use idle capacity but not all of it. A per-namespace ResourceQuota still caps
   each namespace, as step 4 shows.

   Do not also set `preemption.reclaimWithinCohort: Any` on prod-train. With
   `lendingLimit: 0`, none of prod-train's quota is ever lent, so none of its
   share is borrowed, and there is nothing to reclaim. The setting would do
   nothing. The other design is to drop `lendingLimit: 0` on prod-train and set
   `reclaimWithinCohort: Any` there instead, so a pending prod-train Workload
   can preempt borrowed GPUs. Pick one design, not both.

   </details>

3. **Your training job has been "Suspended" by Kueue for 2 hours; the cluster has plenty of capacity. What do you check?**
   <details><summary>Show answer</summary>

   `kubectl get workloads.kueue.x-k8s.io -n <ns> -o yaml` shows the Workload
   Kueue creates for each Job or JobSet. Read `status.conditions`: `QuotaReserved`,
   `Admitted`, `Finished`. If `QuotaReserved` is `False`, the ClusterQueue or its
   cohort has no free quota for the whole job, even if the nodes have room,
   because Kueue counts quota logically. If `QuotaReserved` is `True` but
   `Admitted` is `False`, read `status.admissionChecks` first. A check that is
   still `Pending` (the reason is `UnsatisfiedAdmissionChecks`) is the usual
   cause. Then check the ClusterQueue's status and the Kueue controller logs,
   or run `why`
   ([section 5](#5-a-submission-path-for-researchers-submit-and-why)). If the
   Job has no queue label, it has no Workload at all, because it is not
   queued. Check the label first.

   </details>

4. **Hands-on: install Kueue + JobSet. Create a `ClusterQueue` with `nvidia.com/gpu: 2` quota. Submit a `JobSet` requesting 4 GPUs. What does the lifecycle look like?**
   <details><summary>Expected result (not captured in this revision)</summary>

   The JobSet is created `suspended: true` by the Kueue webhook. Kueue creates a `Workload` object that requests 4 GPUs. Because the ClusterQueue only allows 2 GPUs, the Workload's `QuotaReserved` condition stays `False`. Reduce the JobSet's GPU request to 2 (or bump the quota) and Kueue unsuspends the JobSet, and Pods start together, gang-scheduled. If you submit two 2-GPU JobSets, the first runs, and the second waits in queue until the first completes. This is the queueing + gang admission interaction in action.

   </details>

5. **A teammate applies a plain `Job` with no queue label to `bookstore-ml`, and it starts at once with two GPUs. Which setting was missing, what does Kueue do with that Job once the setting is in place, and what still caps the GPUs?**
   <details><summary>Show answer</summary>

   The missing setting was `manageJobsWithoutQueueName: true`, scoped to the namespace label with `managedJobsNamespaceSelector`. Its default is `false`, so the unlabelled Job was unmanaged and ran outside the ClusterQueue quota. With the flag on, Kueue keeps the Job suspended and creates no Pods, and the Job runs only once it is assigned a queue and admitted. The namespace's ResourceQuota caps GPU requests in either case, so the hard cap holds even when the queue is bypassed. What the bypass costs is the queue's fair share.

   </details>

6. **Quota is reserved, the job is not admitted, and it has been 10 minutes.
   Which field says why, and who can clear it?**
   <details><summary>Show answer</summary>

   Read `status.admissionChecks` on the Workload. A check that is still
   `Pending` holds the job, and `Admitted` gives the reason
   `UnsatisfiedAdmissionChecks`. An admission check controller clears it, not
   the researcher. `why` prints the check's name and state, and says who to ask.

   </details>

7. **Your job was evicted with reason `Preempted`. Is it failed, what does the
   researcher read, and what saves the work?**
   <details><summary>Show answer</summary>

   It is not failed. It is back in the queue. The `Preempted` condition names
   the preemptor and the reason, and `why` prints both. Only a checkpoint on
   the volume saves the work, because the job resumes from it when it is
   admitted again. [12.21, Drill 7](21-training-that-survives-failure.md#drill-7-kueue-preempts-a-trainjob)
   shows this on a TrainJob.

   </details>

8. **Why does `submit` refuse an image with a tag, but not a gang that is over
   the nominal quota alone?**
   <details><summary>Show answer</summary>

   A tag can move to a different image, and the digest is a fact in the spec
   that `submit` can check by itself. Whether a gang fits is different.
   `submit` knows the queue's nominal quota and borrowing limit, but not what
   the cohort will lend at a given moment. So it refuses only a gang that can
   never fit, and leaves the rest to Kueue. The transcript shows
   `--allow-over-quota` sending such a gang anyway.

   </details>

## Further reading

- **Ibryam & Huß, _Kubernetes Patterns_ 2e: *Batch Job* (ch.7)**: the
  run-to-completion model and what reliable batch needs; gang scheduling is the
  multi-Pod extension this chapter adds for distributed training.
- **Rosso et al., _Production Kubernetes_, ch.12: "Multitenancy"** and
  **ch.13: "Autoscaling"**: fair multi-tenant resource sharing and scaling
  scarce capacity, the production context for Kueue queues + GPU quota.
- Official: Kueue docs <https://kueue.sigs.k8s.io/docs/> (concepts:
  ResourceFlavor/ClusterQueue/LocalQueue/Workload; run/jobs &
  run/jobsets), JobSet <https://jobset.sigs.k8s.io/>, and Volcano
  <https://volcano.sh/en/docs/> (PodGroup gang scheduling).
- Kueue concepts: [admission checks](https://kueue.sigs.k8s.io/docs/concepts/admission_check/),
  [WorkloadPriorityClass](https://kueue.sigs.k8s.io/docs/concepts/workload_priority_class/),
  and [pending workloads on demand](https://kueue.sigs.k8s.io/docs/tasks/manage/monitor_pending_workloads/pending_workloads_on_demand/),
  the visibility API that `why` does not call.
- Kubernetes [server-side apply](https://kubernetes.io/docs/reference/using-api/server-side-apply/).
- uv [projects and `uv sync`](https://docs.astral.sh/uv/concepts/projects/sync/).
- The [Kubernetes Python client](https://github.com/kubernetes-client/python).
- [Kopf](https://docs.kopf.dev/en/stable/), for the controller route.
- In this guide: [08.08](../08-day-2-operations/08-automation-scripts-that-are-safe-to-run.md)
  for the helpers, [12.16](16-sharing-a-gpu-fleet.md) for preemption and
  admission checks, [12.21](21-training-that-survives-failure.md) for
  checkpoints,
  [11.14](../11-advanced-production-patterns/14-controller-engineering-and-testing.md),
  [11.15](../11-advanced-production-patterns/15-platform-api-compositions-and-kro.md)
  and [13.02](../13-grand-capstone-bookstore-platform/02-tenancy-and-crossplane-onboarding.md).
