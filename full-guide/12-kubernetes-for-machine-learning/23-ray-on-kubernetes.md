# Ray on Kubernetes: KubeRay, RayJob, RayService and Kueue

> Ray is one runtime for Python data work, training, tuning and serving. On
> Kubernetes, KubeRay turns it into three objects (RayCluster, RayJob and
> RayService) and Kueue decides whether their Pods may exist. This chapter
> runs the Ray autoscaler inside a Kueue quota, preempts a RayJob, resumes
> Ray Train after a killed worker, keeps a Serve application answering
> through a head kill, and closes the job API with a NetworkPolicy and a
> token. Every Ray Pod in the lab is CPU only.

The lab in this chapter is a CPU stand-in. Every Ray Pod is CPU only, and the
lab ran on a GitHub-hosted runner (4 vCPU, about 16 GiB, no GPU). Ray Serve on
GPUs, which the engine table of [12.19][c19] covers, and the Ray autoscaler
against a cloud node provider are cited from upstream and were not run. The
autoscaler the lab runs is the in-tree one that KubeRay builds in. The lab is
Tier A: run it only on a machine you own.

**Estimated time:** ~45 min read · ~25 min hands-on (the lab is scripted; the
runner job took 25 min 56 s)

**Prerequisites:**

- [12.03][c03], batch and gang scheduling: Kueue, `ClusterQueue` and
  `LocalQueue`
- [12.04][c04], distributed training: the `RayJob` of step 5 that this chapter
  runs, and the job API's CVE
- [12.16][c16], sharing a GPU fleet: Kueue preemption
- [05.02][c0502], Pod Security: the baseline's fields and the `restricted`
  level
- [02.06][c0206], network policies

**You'll know after this:**

- choose between a RayCluster, a RayJob and a RayService, and between Ray and
  a plain Job or JobSet
- read the operator's RBAC before installing it, and install it scoped to one
  namespace
- say what Kueue admits for an autoscaling RayCluster, and read what a Pod
  and a Workload show when the autoscaler asks for more than the quota holds
- preempt a RayJob with a higher-priority one and read the Workload
- resume Ray Train after a killed worker, and say what the run does not prove
- say what GCS fault tolerance keeps when the head is killed, and what it
  does not
- close the dashboard and job API with a NetworkPolicy and a token, and say
  what the token leaves open

<!-- tags: ray, kuberay, rayjob, rayservice, kueue, autoscaling,
gcs-fault-tolerance, ray-train, placement-groups, token-authentication,
ml-platform -->

## Why this exists

Ray appears in 7 of the 20 ML platform postings that this guide's role tally
covers. [12.04][c04] names KubeRay and Ray and then stops short of them: its
lab had neither the operator nor a Ray image, so its `RayJob` is a rendered
manifest and a dry run. This chapter runs it.

Ray gives a Python program tasks, actors, a shared object store and placement
groups, and one API for data processing, training, tuning and serving. A
JobSet gives you Pods that start together and nothing inside them. The price
is a head Pod for every cluster, and a scheduler and an autoscaler of Ray's
own working inside the ones Kubernetes already has. That is a second place
where a placement is decided.

The head Pod's cost is measurable, so the lab measured it. The `ray-head`
container of the elastic cluster held 720 MiB while idle (step 4). The head of
the Ray Train cluster held 1,819 MiB while it also ran the driver (step 9).
Both are cgroup readings from one runner, not upstream figures. A head sized
for a demo does not stay small once a driver and a dashboard attach to it.

## Mental model

Three schedulers sit on top of one another. Each decides something different
and guarantees something different.

- **Kubernetes and Kueue** decide whether Pods may exist. Kueue admits a
  Workload against a quota as one unit, and the Kubernetes scheduler then
  places the Pods. A RayCluster holds its quota for as long as it exists,
  whether or not it is running work.
- **The Ray autoscaler** asks for Pods. It decides how many worker Pods a
  RayCluster wants and changes the cluster's `replicas`. KubeRay treats it as
  v2 only when the RayCluster sets `autoscalerOptions.version: v2`, and with
  the field unset the sidecar is the v1 autoscaler.
- **The Ray scheduler** places tasks, actors and placement groups on the Ray
  nodes that exist. A placement group reserves all of its bundles at once, or
  reserves nothing if they do not fit. That is gang scheduling inside Ray, on
  top of the gang admission Kueue does.

The guarantees differ, and that is the point of the stack. Kueue answers
whether the work may run at all, given the quota. The autoscaler answers how
many workers the cluster wants now. The Ray scheduler answers where each task
or bundle goes among the nodes that exist. A decision made by one layer can
be wrong for the next, and most of the threats below come from those gaps.
The table in "Placement groups and gang admission" sets the three side by
side.

Each layer has its own object. A RayCluster is a running Ray cluster. A
RayJob runs one submitted job on a cluster of its own. A RayService keeps a
Serve application answering and can roll it onto a new cluster. The versions
in this chapter are [KubeRay v1.8.0][kuberay], [Ray 2.61.0][ray] and
[Kueue v0.21.1][kueue].

## Threats and controls

Ray makes a cluster into a network service that runs the code it is sent. The
table lists what is specific to Ray. Each control is either run in the lab,
and the step is named, or cited from upstream.

| Threat | Control | Goes deeper |
|---|---|---|
| Any Pod that reaches the head runs code through the job API, beside a head token that can patch Pods and delete the RayCluster | NetworkPolicy by group label, a token, no LoadBalancer Service | Steps 3, 6 and 9; [12.04][c04], [02.06][c0206] |
| The operator's default ClusterRole reads Secrets in every namespace | Read the RBAC before the install, then install scoped to one namespace | Step 2 |
| A Ray cluster left holding quota | `shutdownAfterJobFinishes`, `activeDeadlineSeconds`, idle termination | Step 9; [12.16][c16] |
| The autoscaler runs past the team's quota | Kueue holds the extra Pods gated; the ClusterQueue is the cap | Steps 4 and 5 |
| The GCS Redis password in a Pod spec | A Secret read with `secretKeyRef`, a NetworkPolicy around Redis | Steps 3 and 10 |
| An unpinned Ray image or a torch wheel nobody checked | Digest pin, `--require-hashes` | Step 1 |
| The token travels in clear text | It does not encrypt: a closed network or TLS | Cited, not run |
| A Serve code change rolls a new cluster and doubles the footprint | Size the node capacity for two clusters; under Kueue see the limit in the third diagram | Step 10 |

**The job API.** The job API accepts code and runs it. CVE-2023-48022 is
remote code execution through that API, rated 9.8 (CVSS v3.1) in [NVD][nvd],
and the vendor disputes it. [12.04][c04] already cites it and keeps the
NetworkPolicy, so this chapter links it and does not repeat it. What changed
since 12.04 is that Ray 2.61 has token authentication on by default for every
cluster, and KubeRay 1.8.0 turns it off unless the RayCluster asks for it.
Step 6 shows the open API, on purpose, and step 9 shows the closed one.

**No LoadBalancer.** Keep the Services that expose Ray inside the cluster. A
LoadBalancer Service puts the job API on an address outside it, and the
NetworkPolicy then has to hold alone. Nothing in this chapter needs one.

**The operator's RBAC.** The default chart's ClusterRole lets the operator
create, delete, get, list, update and watch Secrets in every namespace. That
is a broad grant for a controller. `singleNamespaceInstall` gives namespaced
Roles instead, and the operator then watches only its own namespace unless
`watchNamespace` names others. The CRDs stay cluster scoped either way.

**Quota held by idle clusters.** A RayCluster holds its quota while it
exists. A RayJob under Kueue must set `shutdownAfterJobFinishes: true`, so
the cluster goes away when the job ends. KubeRay 1.8.0 also adds
`spec.idleTerminationOptions`, which suspends or deletes a cluster that has
been idle for `timeoutSeconds`. It needs the v2 autoscaler and Ray 2.60.0 or
later, and the lab did not run it.

**The autoscaler past the quota.** The autoscaler can ask for workers that
the quota does not cover. The lab shows what Kueue does then: the Pod exists
but stays `SchedulingGated`, and its Workload says how much quota is missing.
KubeRay 1.8.0 adds a `scaleGate` on a worker group so that Kueue can tell the
autoscaler to try another group. The lab has one group, so that is cited.

**The Redis password.** GCS fault tolerance needs a Redis, and its password
is a secret. It sits in a Secret in the namespace that holds Redis, with a
copy in the Ray namespace because a `secretKeyRef` cannot cross namespaces,
and the RayCluster reads it with `valueFrom`. The Redis image is pinned by
digest like every other third-party image.

**The image and the torch wheel.** The Ray image is pinned by digest with the
tag kept beside it, as [the baseline][c0101] asks of third-party images. Torch
is installed from the hash-pinned requirements of [12.12][c1212] with
`--require-hashes`, so a wheel that changed upstream fails the build instead
of arriving unnoticed.

**The token and the wire.** Ray's token is a shared secret, and it does not
encrypt anything. A client without it gets a 401 and the message
"Authentication required". Run Ray on a network you control, or put TLS in
front of it.

## The three objects and when to use each

KubeRay's chart installs four CRDs in the `ray.io` group: `RayCluster`,
`RayJob`, `RayService` and `RayCronJob`, which is alpha and off.
`RayCluster`, `RayJob` and `RayService` serve `v1` and `v1alpha1`, with `v1`
stored; the alpha `RayCronJob` has `v1` only. Step 2 reads the `RayCluster`
CRD. Write new manifests against `ray.io/v1`.

| Object | Lives | Use it for | How it ends |
|---|---|---|---|
| `RayCluster` | Until you delete it | An interactive or shared cluster, and the autoscaling cluster of steps 4 and 5 | You delete it |
| `RayJob` | One job | A batch job that needs Ray (steps 8 and 9) | `shutdownAfterJobFinishes: true` deletes the cluster |
| `RayService` | As long as the application is served | A Ray Serve application that is designed to upgrade without downtime (step 10 saw no failed request in one of five runs) | You delete it |

A `RayJob` creates its own `RayCluster`, submits one job and removes the
cluster when the job ends. The default `submissionMode` is `K8sJobMode`: the
operator creates a submitter Job, and its container is named
`ray-job-submitter`. Kueue requires `shutdownAfterJobFinishes: true`. In a
`RayService`, a change to `spec.serveConfigV2` re-applies the Serve config in
place, and a change to `spec.rayClusterConfig` starts a new RayCluster,
switches traffic when it is ready and deletes the old one. The fields the
autoscaler owns do not start an upgrade.

KubeRay 1.8.0 has one breaking change for jobs submitted over HTTP. In
`HTTPMode`, a job that has disappeared from the head after a head restart is
now marked `Failed` instead of being submitted again, and `backoffLimit`
above zero brings the retry back. The lab uses the default `K8sJobMode`, so
that is cited ([release notes][kuberay]).

Ray is not the only way to run a distributed job. A plain Job or a JobSet
([12.03][c03], [12.04][c04]) fits a fixed set of Pods that need no Ray
library. A `TrainJob` is the Kubernetes-native route for training, and
chapter [12.21](21-training-that-survives-failure.md) compares it with Ray Train. The
difference is who restarts what: Ray Train restarts a worker group inside one
Ray cluster (step 9), while a JobSet restarts Jobs.

## The operator: RBAC, namespaces and Pod Security

Read what an operator can do before you install it. Step 2 renders the
`kuberay-operator` 1.8.0 chart with `helm template` and counts the RBAC
objects. The default install renders seven ClusterRoles, one
ClusterRoleBinding, one Role and one RoleBinding, and the operator's
ClusterRole grants `create`, `delete`, `get`, `list`, `update` and `watch` on
Secrets in every namespace ([chart][kr-chart]). With
`singleNamespaceInstall=true` and `watchNamespace={p12-23-ray}` the chart
renders two Roles and two RoleBindings and no ClusterRole.

That narrows where the operator can read Secrets, and it costs something: an
operator that watches one set of namespaces serves only those, so a platform
runs one per team namespace set, or accepts the cluster-wide role as a
reviewed exception with a reason and an expiry. The recording does not print
the Secret verbs of the scoped Role. In the scoped install the Roles come from
`templates/multiple_namespaces_role.yaml`, so read them with this before you
rely on the change:

```bash
helm template kuberay-operator kuberay-operator-1.8.0.tgz -n p12-23-kuberay \
  --set singleNamespaceInstall=true --set 'watchNamespace={p12-23-ray}' \
  -s templates/multiple_namespaces_role.yaml
```

A render of the 1.8.0 chart outside the recording shows the same six Secret
verbs in that Role, only in the watched namespace.

The operator's own container already meets the baseline: step 2 prints
`runAsNonRoot`, `readOnlyRootFilesystem`, `seccompProfile: RuntimeDefault`,
no privilege escalation and all capabilities dropped. The operator image is
pinned by digest in the values file, and the chart itself is checked against
its SHA-256 before the script installs it.

The feature gates that matter here are the ones the operator prints in step 2.
`RayClusterStatusConditions`, `RayJobDeletionPolicy`, `RayMultiHostIndexing`
and `RayServiceIncrementalUpgrade` are on. `RayCronJob`, `RayClusterMTLS`,
`RayClusterNetworkPolicy`, `RayClusterHistoryServer`,
`RayNodeEventForwarder` and `NodeLabelDelivery` are alpha and off. [12.04][c04]
already names the mTLS and NetworkPolicy gates, so this chapter does not
repeat what they do.

**Pod Security for Ray Pods.** The operator creates every Ray Pod from the
template in the object, so the baseline goes in the template. The head, the
worker, the autoscaler sidecar and the RayJob submitter each get these
fields. [01.01][c0101] explains each one against the threat it answers.

```yaml
spec:
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 1000
    runAsGroup: 100
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: ray-head
      env:
        - {name: HOME, value: /tmp}
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
      volumeMounts:
        - {name: tmp, mountPath: /tmp}
  volumes:
    - {name: tmp, emptyDir: {}}
```

The Ray image declares user 1000 and sets `HOME` to `/home/ray`, which a
read-only root filesystem makes useless. The lab sets `HOME=/tmp` and mounts
an `emptyDir` there, so Ray's temporary files have somewhere to go and the
root filesystem stays read-only. The one exception is the head of an
autoscaling cluster: it sets `automountServiceAccountToken: true`, because
the autoscaler sidecar calls the Kubernetes API. KubeRay's controller has
reconcilers for a dedicated ServiceAccount, Role and RoleBinding for the
autoscaler ([source][kr-controller]), and no other Ray Pod mounts a token.

That token is least privilege for the autoscaler and still wide for code: the
Role KubeRay v1.8.0 builds (`rbac.go`) lets the head patch any Pod in the
namespace, including its labels, and delete its own RayCluster. Ray runs a
submitted job's driver on the head by default, so anyone who can reach an
open job API runs code beside that token. The sidecar needs the API, so keep
the head token only on autoscaling clusters, and close the API with
`authOptions` (step 9).

## The dashboard and job API: reachability and tokens

The dashboard and the job API listen on the head's port 8265. The job API
takes code and runs it, so reachability is the first control. Step 3 writes
the policies: each namespace starts at default-deny, the Pods that carry the
group label `ml.bookstore/ray: "true"` reach each other, the operator reaches
only the dashboard port, and a client Pod reaches only the Serve port, 8000.
Step 6 then calls the job API from three places, and the third call is a
deliberate step: it shows what the group label grants when the cluster has no
token.

Reachability is not authentication. Ray 2.61 turns token authentication on
for every cluster ([Ray's token guide][r-token]). KubeRay 1.8.0 sets
`RAY_AUTH_MODE=disabled` on the Ray containers when `spec.authOptions.mode`
is unset, so that a cluster moved to Ray 2.61 behaves as it did before
([release notes][kuberay]). A RayCluster that says nothing about
`authOptions` therefore has an open job API, and step 6 runs one: a Pod with
the group label gets HTTP 200 and submits a job. The group label is then the
only thing between a Pod and code execution, and whoever may create a Pod
with that label in the Ray namespace, or edit a RayCluster there, holds it.
Treat Pod and RayCluster creation in that namespace as part of the control.
[12.04][c04] keeps the same group policy.

Turn the token on with `authOptions` in the RayCluster spec:

```yaml
spec:
  authOptions:
    mode: token
    secretName: ray-token
```

KubeRay then sets `RAY_AUTH_MODE` and `RAY_AUTH_TOKEN` on every Ray
container, and the RayJob controller sets them on the submitter too. With no
`secretName` the operator creates a Secret with a random token under the key
`auth_token`; naming a Secret gives you a token you control, and the lab does
that so it can read the token without printing it. Step 9 runs with the token
on: the same group member gets `401 Unauthorized` without it and a normal
answer with it.

The token is a shared secret that anyone holding it can use, and it does not
encrypt traffic: Ray's own guide says to run in a secure network or add TLS.
Delegating the check to Kubernetes RBAC (`authOptions.enableK8sTokenAuth`,
Ray 2.55 and later) is cited, not run
([guide][r-auth-rbac]).

## Ray inside a Kueue quota

Kueue v0.21.1 enables three Ray integrations by default, `ray.io/rayjob`,
`ray.io/raycluster` and `ray.io/rayservice` ([config][k-config]), and the lab
sets exactly those three in step 2. Listing `frameworks` replaces Kueue's
default list in the chart, which also holds `batch/job`, `pod`, `deployment`
and the JobSet, MPIJob and TrainJob entries among others, so this lab's Kueue
manages none of those. In a real cluster, keep your existing entries and add
the three Ray ones. Each object takes its queue from the
`kueue.x-k8s.io/queue-name` label. The lab has one ClusterQueue, `p12-23-ray`,
with a quota of 1700m CPU and 6Gi memory.

**Rules for a RayJob.** Kueue owns `spec.suspend` on a RayJob: its webhook
creates the object suspended, and Kueue unsuspends it when the Workload is
admitted. Step 8 shows the webhook with a server-side dry run. A RayJob under
Kueue must carry the queue label, must not point at an existing RayCluster
(Kueue creates the cluster), must set `spec.shutdownAfterJobFinishes: true`,
and may have at most 17 worker groups, because a Workload has at most 18
PodSets ([Kueue's RayJob guide][k-rayjob]).

**What Kueue counts.** Kueue adds up the requests of every container in a
Pod, so the autoscaler sidecar counts. In step 4 the elastic cluster has a
head, one worker and the sidecar:

| Container | CPU request | Memory request |
|---|---|---|
| `ray-head` | 500m | 1Gi |
| `autoscaler` | 100m | 192Mi |
| `ray-worker` | 500m | 768Mi |
| Kueue's total (the ClusterQueue after step 4) | 1100m | 1984Mi |

A plan made from the head and the worker alone gives 1000m and 1792Mi, and the
RayCluster's own status prints the same 1792Mi. A RayJob adds a third PodSet,
named `submitter`, for the Job that sends the job to the cluster, and step 8
prints the three names. The lab's first quota was 1500m, and it was short: the
elastic cluster with two workers asks for 500m + 100m + 2 x 500m = 1600m, and
the Ray Train job asks for 500m + 2 x 500m + 50m for the submitter = 1550m. On
the earlier runs the PACK placement group never became ready and the Ray Train
job was never admitted. The quota in the final run is 1700m.

**Elastic clusters.** A RayCluster holds its quota while it exists, so an
autoscaling cluster has to be elastic: Kueue then admits each scale-up on its
own. Three settings do it: the `ElasticJobsViaWorkloadSlices` feature gate
(beta, and on by default from Kueue v0.18), the annotation
`kueue.x-k8s.io/elastic-job: "true"` on the RayCluster, and
`enableInTreeAutoscaling: true`. A scale-up creates a new Workload slice with
the larger replica count, and once it is admitted it replaces the old slice
([Kueue's RayCluster guide][k-raycluster], [elastic workloads][k-elastic]).

The autoscaler is v1 unless the spec says `autoscalerOptions.version: v2`.
The cluster of step 4 sets v2 and follows what Kueue recommends under a
quota: Ray 2.60.0 or later, autoscaler v2, `AUTOSCALER_MAX_CONCURRENT_LAUNCHES`
at least as large as the biggest scale-up, and
`RAY_AUTOSCALER_PENDING_NODE_IDLE_TIMEOUT_S` (off by default, and it needs
Ray 2.60.0 and autoscaler v2). The last one is there so that a worker that
Kueue keeps gated does not wait for ever. The lab sets it to 60.

**What a reader sees over quota.** Step 5 asks for a placement group of three
bundles, which needs a third worker. The quota holds the head and two workers
(1600m of 1700m), so the 500m of the third worker is 400m more than the 100m
that is left. The reader sees a worker Pod in `SchedulingGated`, a Workload
with `Admitted=False` and a message that ends "insufficient unused quota for
cpu in flavor p12-23-default, 400m more needed", and a ClusterQueue at 1600m.
The gated worker is not a failure. It is Kueue refusing to let the cluster
exceed the quota. KubeRay 1.8.0's `scaleStrategy.scaleGate` goes one step
further: a controller such as Kueue sets a gate on a group that cannot scale,
and the autoscaler then tries another group instead of waiting out its
timeout. That needs more than one worker group, so it is cited ([release
notes][kuberay]).

**Preemption.** [12.16][c16] covers Kueue's preemption policies, and this
chapter uses one of them, `withinClusterQueue: LowerPriority`. Two
`WorkloadPriorityClass` objects give the RayJobs `low-a` (100) and `high-b`
(1000) their priorities, through the label `kueue.x-k8s.io/priority-class`.
When `high-b` needs the quota that `low-a` holds, Kueue evicts the lower one
and sets its Workload's `Evicted` condition to `Preempted`. The RayJob goes to
`suspend: true` and `Suspended`. KubeRay's controller then deletes the
RayCluster and the submitter Job of a suspended RayJob, and a RayJob that is
unsuspended starts as a new one ([source][kr-rayjob-ctl]), so a preempted
RayJob keeps nothing that lived in its Pods. A job that must not lose its
progress writes checkpoints to storage that survives the node, which chapter
[12.21](21-training-that-survives-failure.md) covers. Step 8 shows the Workload, the event
and the RayJob.

## Placement groups and gang admission

A Ray placement group reserves a set of bundles all at once, among the Ray
nodes that exist. Kueue decides which Pods exist at all. The two layers make
different promises, and the autoscaler sits between them.

| Layer | Guarantees | Does not guarantee |
|---|---|---|
| Kueue | All or nothing admission: the Pods of a Workload wait gated until the quota for the whole Workload is reserved | Where Ray places a bundle |
| Ray autoscaler | Asks for Pods, one slice at a time | That Kueue admits the slice, or that the whole group will fit |
| Ray placement group | Atomic reservation of all bundles among the Ray nodes it has | Any node that does not exist yet |

The strategies are `PACK` and `SPREAD`, which are soft, and `STRICT_PACK` and
`STRICT_SPREAD`, which are hard. If one bundle cannot fit, no resources are
reserved for the group ([Ray's placement group guide][r-pg]). Ray's guide
calls this gang scheduling, and Ray Train and Ray Tune use placement groups.

Step 5 runs three groups on nodes with one CPU each. `PACK` of two 1-CPU
bundles is a preference: the autoscaler adds a second worker (the quota
allows it) and the group is ready on two nodes after 19 s. `STRICT_PACK` of
the same two bundles needs both on one node, no node has two CPUs, and the
autoscaler says "No available node types can fulfill placement group
requests". The group stays `PENDING`. `STRICT_SPREAD` of three bundles needs
three workers, Kueue holds the third one gated, and the group stays
`PENDING` for 60 s. Neither layer sees the other's decision, so the quota has
to be sized for the largest placement group before it is asked for.

**Size the quota for the largest group.** By the requests in the manifest the
head Pod counts 600m (500m for `ray-head` and 100m for the sidecar), and
each worker counts 500m. Three workers need 600m + 3 x 500m = 2100m. The
lab's 1700m holds two workers (1600m), which is why `STRICT_SPREAD` of three
cannot place. Count the sidecar every time.

## Diagrams

The first diagram shows which layer owns which decision. Kueue admits,
KubeRay builds the Pods, and Ray decides placement inside the cluster.

```mermaid
flowchart TB
  subgraph kueue["Kueue: quota and admission"]
    cq["ClusterQueue p12-23-ray, cpu 1700m"]
    wl["Workload: admitted only if every PodSet fits"]
  end
  subgraph kuberay["KubeRay: Pods from the Ray spec"]
    rc["RayCluster, RayJob or RayService"]
    pods["head, worker and autoscaler Pods"]
  end
  subgraph ray["Ray: decisions inside the cluster"]
    as["autoscaler v2: one slice per step"]
    pg["placement group: atomic among Ray nodes"]
  end
  cq --> wl
  wl -->|lifts the gate| pods
  rc --> pods
  as -->|asks for a worker| rc
  pg -->|places bundles on| pods
```

The second diagram follows one scale-up, first when the quota fits and then
when it does not.

```mermaid
sequenceDiagram
  participant A as Ray autoscaler v2
  participant K as KubeRay
  participant Q as Kueue
  participant S as Scheduler
  A->>K: scale up one worker
  K->>Q: new Workload slice with one more replica
  Q->>Q: quota check for the slice
  alt quota fits
    Q->>K: slice admitted
    K->>S: worker Pod ungated
    S-->>A: node joins, bundles can place
  else quota short
    Q-->>K: Admitted=False, 400m more needed
    Note over A,K: worker Pod stays SchedulingGated
  end
```

The third diagram is a RayService upgrade. A change to `spec.rayClusterConfig`
uses the default `NewCluster` strategy: a second RayCluster is built beside
the first, and traffic moves when it is ready. The beta
`NewClusterWithIncrementalUpgrade` strategy needs a Gateway API controller and
is cited, not run. The lab's RayService carries no queue label, so Kueue did
not count either cluster. Kueue's guide warns about this combination for an
elastic RayService: its workload slices track one active cluster, so
`NewCluster` and `NewClusterWithIncrementalUpgrade` leave the new cluster's
Pods gated and it never starts ([Kueue's RayService guide][k-rayservice],
"Rolling upgrades limitation"). The guide says to use `upgradeStrategy.type:
None` or in-place updates there. How Kueue counts a non-elastic RayService
during a `NewCluster` upgrade is not documented, and this lab did not run it.

```text
RayService, change to spec.rayClusterConfig (NewCluster strategy)

time  RayCluster A (old)            RayCluster B (new)            traffic
----  ----------------------------  ----------------------------  -------
t0    serving                                                     A
t1    serving                       created, Pods pending         A
t2    serving                       ready, Serve apps deployed    A
t3    serving                       serving                       A -> B
t4    deleted                       serving                       B
```

## Hands-on: Ray on a kind cluster

**Run it with its script.** The blocks below show what
[labs/12-23.sh](../examples/security-lab/labs/12-23.sh) runs, so do not paste
them as they stand. From the root of the repository:
`bash full-guide/examples/security-lab/labs/12-23.sh`.

The lab runs on a kind cluster of its own, with one control plane and two
workers. It is CPU only, with no GPU, no NCCL and no real object storage, so it
says nothing about GPU Pods, collectives
([12.22](22-collectives-parallelism-and-the-gpu-fabric.md)) or how fast shared
storage is. The script is
[labs/12-23.sh](../examples/security-lab/labs/12-23.sh), the five Python
drivers it bakes into the image are in
[labs/12-23-app/](../examples/security-lab/labs/12-23-app/) and the recording
is [evidence/12-23.txt](../examples/security-lab/evidence/12-23.txt). Every
output block below is checked against the recording, in order, and a line that
reads `# ...` marks lines left out.

The recording numbers its steps 1 to 15. This chapter groups them into 11
steps, so the steps named in the earlier sections are these:

| Step | Recording | What it does |
|---|---|---|
| 1 | 1 to 3 | The tools, the cluster and the Ray image |
| 2 | 4 to 6 | KubeRay scoped to one namespace, then Kueue |
| 3 | 7 | Network policies and Redis |
| 4 | 8 | A RayCluster that autoscales inside a quota |
| 5 | 9 | Placement groups against the quota |
| 6 | 10 | Who can reach the dashboard and job API |
| 7 | 11 | The head killed with no GCS fault tolerance |
| 8 | 12 | A RayJob through Kueue, then preempted |
| 9 | 13 | Ray Train on two CPU workers, and a worker killed |
| 10 | 14 | A RayService on GCS fault tolerance, then an upgrade |
| 11 | 15 | The footprint |

A recorded exception applies, as in 06.06 and 12.16. The manifests of the
three probe Pods in step 6, of the request-loop Pod in step 10, and of the
two RayJobs `low-a` and `high-b` in step 8 stay in the script. The two
RayJobs have the shape of `train.yaml`, which step 9 prints in full, with one
worker, no token and no volume. Every other manifest the lab applies is shown
here, and so are `train.py` and `serve_app.py`.

### Lab header

**Tier:** A (kind), CPU only. Run it only on a machine you own. The script
builds its own kind cluster, `p12-23-ray`, and refuses a remote Docker engine
or a kubectl context that is not a kind cluster. **Recording:** a runner
recording, not the lab host: [run 50902039768][run-url].

- The recording header reads "0 nodes" because the generic runner job gave
  the script no cluster. The script builds its own, one control plane and two
  workers, from the node image `kindest/node:v1.37.0`, pinned by digest
  `sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5`.
- kind v0.33.0, kubectl v1.37.2 and helm v3.22.1, each checked against the
  project's published SHA-256 (step 1). The KubeRay chart 1.8.0 and the Kueue
  chart 0.21.1 are checked against pinned SHA-256 values before the install.
  On a mismatch the script removes the file and stops.
- Third-party images are pinned by digest:

  ```text
  rayproject/ray:2.61.0-py312-cpu@sha256:2d7576fad6cb1db61300f523ea0aed4c4027530e24d9ca5982cc3e78b18bbd4b
  redis:7.4.12-alpine@sha256:7f7d30b7fdd09467bac58198a1f166dd69789d348d4fe859cccb20e0cf287fbe
  quay.io/kuberay/operator:v1.8.0@sha256:3c3fa129852bdf8801e885189c0561d8848e73be5745f2204a49760216d42a58
  registry.k8s.io/kueue/kueue:v0.21.1@sha256:2e8b74146b0fc77b12135413f6e7f081cf525c02cf72966bdb74d8b712cb21cb
  ```

- The Ray Pods run an image built on the host: the Ray image above plus torch
  2.15.0+cpu from the hash-pinned requirements of [12.12][c1212]
  ([the file](../examples/security-lab/labs/12-12-requirements.txt)). It is
  tagged `p12-23-ray-torch:2.61.0`, loaded into the two workers and
  never pushed.
- Cost: nothing. No cloud account is used. The script needs a local Docker
  engine and refuses a remote one (`DOCKER_HOST` set, or a Docker context
  that points elsewhere).
- Time, on this one runner: the runner job took 25 min 56 s, of which the lab
  step took 25 min 40 s. Pulling the Ray image took 22 s, the build 67 s,
  `kind load` into the two workers 84 s, the cluster was ready after 40 s and
  the first RayCluster after 28 s. The script removes the base image only if
  it pulled it.
- Image size, amd64: 861 MiB of compressed layers for the base image (the
  registry manifest), 1,106 MiB for the built image as `docker` reports it,
  and 4,331 MiB unpacked in one worker's containerd store.
- Footprint: the three node containers together read 5.6 GiB during Ray
  Train (control plane 1.34 GiB, workers 3.65 and 0.60 GiB), 4.3 GiB at the
  RayService upgrade (1.60, 1.60 and 1.07 GiB), and 2.5 GiB at the end with
  the cluster idle. `/proc/pressure/memory` read `avg10=0.00` at all four
  snapshots. Per Pod, from the cgroup, and the sizing table, are in step 11.
  Memory of the host beyond the node containers was not measured, so this
  chapter cannot say that the lab fits a smaller machine than the 16 GiB
  runner. Allow about 7 GiB free for the whole script (an estimate from the
  5.6 GiB peak, not a measurement). Ray Train and the RayService upgrade are
  the heaviest steps, so a smaller machine would fail there first. That was
  not tried.
- Cleanup: the script deletes the cluster and the built image when it exits,
  and refuses to start if a cluster named `p12-23-ray` exists. Every lab
  namespace is labelled `restricted` first and every Pod carries the
  baseline.
- One lab-only setting: etcd runs with `unsafe-no-fsync`, because the cluster
  is disposable and a runner's disk is slow. A crash can lose the latest
  writes. Never copy it to a cluster that keeps state.

The recording is run 5 of 5, and all 8 checks in the script passed, with
`checks failed: 0`. What did not work on the way, all fixed:

- The quota was short. Kueue counts the autoscaler sidecar and a third
  PodSet named `submitter`, so the first quota of 1500m became 1700m.
  Ray Train was never admitted, and the `PACK` group never became ready.
- Both RayJobs failed because a builtin (`socket.gethostname`) cannot be a
  Ray remote function. `jobs.py` now wraps it in a function of its own.
- Ray's log deduplication hid the lines of rank 0, so the wait for epoch 3
  timed out. The Ray containers set `RAY_DEDUP_LOGS` to `"0"`.
- The drivers lived under `/home/ray`, which tripped the harness check for
  home paths in a transcript. They moved to `/opt/app`, which `PYTHONPATH`
  names.
- The head's first memory limit was 2 GiB, and the Ray Train head peaked at
  1,822 MiB, so the limit is now 3 GiB.

### 1. The tools, the cluster and the image

The script prints one line per download. Each line shows the first 16
characters of the digest it checked:

<!-- gate: output -->
```
kind v0.33.0: sha256 aee6151561422756... matches the pin and the published file
kubectl v1.37.2: sha256 c04487523e7aa7d1... matches the pin and the published file
helm v3.22.1: sha256 896cf63684a42a72... matches the pin and the published file
kueue chart 0.21.1: sha256 10041fa9d285d08f... matches the pin
kuberay-operator chart 1.8.0: sha256 5a52af6c4781fb2e... matches the pin
```

The script holds the full pins of the two charts:

```text
kuberay-operator-1.8.0.tgz  5a52af6c4781fb2e85404cda7c88c759a7dfd3697fa1246e59a46768f17da29f
kueue-0.21.1.tgz            10041fa9d285d08f36a4da1568a420919567d24a36907424d36ab8c97368108b
```

The first command of the recording prints the tool versions:

```bash
kind version; kubectl version --client | head -1; helm version --short
```

<!-- gate: output -->
```
kind v0.33.0 go1.26.7 linux/amd64
Client Version: v1.37.2
v3.22.1+gd6c1a0e
```

The cluster is `p12-23-ray`, with the kubectl context `kind-p12-23-ray`.
The script refuses to run if a cluster of that name already exists, and it
refuses any kubectl context that does not start with `kind-`. The config
mounts the Pod Security admission file of the guide's kind setup into the
control plane and turns on `unsafe-no-fsync` for etcd, as the lab header
says. `<repo>` stands for the checkout, which the script resolves:

```yaml
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
name: p12-23-ray
nodes:
  - role: control-plane
    image: kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5
    extraMounts:
      - {hostPath: <repo>/full-guide/examples/security-lab/kind/pod-security-admission.yaml, containerPath: /etc/kubernetes/policies/pod-security-admission.yaml, readOnly: true}
    kubeadmConfigPatches:
      - |
        apiVersion: kubeadm.k8s.io/v1beta4
        kind: ClusterConfiguration
        apiServer:
          extraArgs:
            - {name: admission-control-config-file, value: /etc/kubernetes/policies/pod-security-admission.yaml}
          extraVolumes:
            - {name: pod-security-config, hostPath: /etc/kubernetes/policies, mountPath: /etc/kubernetes/policies, readOnly: true, pathType: DirectoryOrCreate}
        etcd:
          local:
            extraArgs:
              # Lab cluster only: the disk is slow and the cluster is disposable.
              - {name: unsafe-no-fsync, value: "true"}
  - {role: worker, image: kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5}
  - {role: worker, image: kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5}
```

The cluster was ready after 40 seconds. The workers still read `NotReady` in
the first listing, which is copied as printed:

```bash
kubectl get nodes -o wide --no-headers | awk '{print $1, $2, $5}'
```

<!-- gate: output -->
```
p12-23-ray-control-plane Ready v1.37.0
p12-23-ray-worker NotReady v1.37.0
p12-23-ray-worker2 NotReady v1.37.0
```

The image is the Ray image plus torch. The Dockerfile installs from the
hash-pinned requirements with `--require-hashes`, so every wheel, from either
index, has to match a pinned hash, and the drivers go in as `/opt/app`:

```dockerfile
FROM rayproject/ray:2.61.0-py312-cpu@sha256:2d7576fad6cb1db61300f523ea0aed4c4027530e24d9ca5982cc3e78b18bbd4b
COPY --chown=1000:100 requirements.txt /tmp/requirements.txt
RUN pip install --no-cache-dir --require-hashes --no-deps --index-url https://download.pytorch.org/whl/cpu --extra-index-url https://pypi.org/simple -r /tmp/requirements.txt \
 && python -c "import torch, ray; print('torch', torch.__version__, 'ray', ray.__version__)" && (pip check | head -5; true)
COPY --chown=1000:100 app/ /opt/app/
```

The script prints the cost of the pull, the build and the load, and the size
of the image each way:

<!-- gate: output -->
```
docker pull of the Ray image took 22 seconds on this host (no registry mirror, cold cache)
torch 2.15.0+cpu ray 2.61.0
docker build took 67 seconds
as docker reports them: the base image 861 MiB, the built image 1106 MiB (the registry manifest of the base sums to 861 MiB of compressed layers for linux/amd64)
kind load into the two workers took 84 seconds; the image takes 4331 MiB unpacked in one worker's containerd store
```

The image is loaded into the workers. This is one worker's containerd store:

```bash
docker exec p12-23-ray-worker crictl images | grep -E 'IMAGE|p12-23-ray-torch'
```

<!-- gate: output -->
```
IMAGE                                           TAG                  IMAGE ID            SIZE
docker.io/library/p12-23-ray-torch              2.61.0               3930aefc574ec       1.16GB
```

```bash
docker system df | head -2
```

<!-- gate: output -->
```
TYPE            TOTAL     ACTIVE    SIZE      RECLAIMABLE
Images          8         1         10.62GB   8.309GB (78%)
```

The 1.16GB that `crictl` shows is the 1,106 MiB built image in decimal
units. Plan disk for the 4,331 MiB unpacked size, not the compressed size.
The image runs as UID 1000, the user the Ray image declares, and the
manifests below set `runAsUser: 1000`. The image exists only on this host and
in the nodes' stores, so the Pods use `imagePullPolicy: IfNotPresent`.

### 2. KubeRay scoped to one namespace, then Kueue

The script checks the namespace labels first:

```bash
kubectl get ns -l pod-security.kubernetes.io/enforce=restricted -o custom-columns=NAME:.metadata.name,ENFORCE:.metadata.labels.pod-security\\.kubernetes\\.io/enforce --no-headers | grep p12-23
```

<!-- gate: output -->
```
p12-23-kuberay   restricted
p12-23-kueue     restricted
p12-23-probe     restricted
p12-23-ray       restricted
p12-23-redis     restricted
```

The script creates the five namespaces (`p12-23-kuberay`, `p12-23-kueue`,
`p12-23-probe`, `p12-23-ray` and `p12-23-redis`) from one manifest each, all
labelled `restricted` for enforce, audit and warn. This is the one for
`p12-23-ray`:

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: p12-23-ray
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/enforce-version: latest
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/audit-version: latest
    pod-security.kubernetes.io/warn: restricted
    pod-security.kubernetes.io/warn-version: latest
```

Before the install, the script reads what the chart would grant. The
default install first:

```bash
helm template kuberay-operator kuberay-operator-1.8.0.tgz -n p12-23-kuberay | grep -E '^kind: (ClusterRole|ClusterRoleBinding|Role|RoleBinding)$' | sort | uniq -c
```

<!-- gate: output -->
```
      7 kind: ClusterRole
      1 kind: ClusterRoleBinding
      1 kind: Role
      1 kind: RoleBinding
```

```bash
helm template kuberay-operator kuberay-operator-1.8.0.tgz -n p12-23-kuberay -s templates/role.yaml | grep -B2 -A8 '^  - secrets$' | grep -E 'kind|secrets|- (get|list|create|update|delete|watch)$' | tr '\n' ' '; echo
```

<!-- gate: output -->
```
  - secrets   - create   - delete   - get   - list   - update   - watch 
```

In the chart's `templates/role.yaml` that rule belongs to the operator's
ClusterRole, so it reaches Secrets in every namespace ([chart][kr-chart]).
Next, the chart with `singleNamespaceInstall` and one watched
namespace:

```bash
helm template kuberay-operator kuberay-operator-1.8.0.tgz -n p12-23-kuberay --set singleNamespaceInstall=true --set 'watchNamespace={p12-23-ray}' | grep -E '^kind: (ClusterRole|ClusterRoleBinding|Role|RoleBinding)$' | sort | uniq -c
```

<!-- gate: output -->
```
      2 kind: Role
      2 kind: RoleBinding
```

The script installs the chart with helm and this values file, which sets the
operator image by digest, the scoped install and the operator's resources.
The [chart's values][kr-values] document the keys:

```yaml
image: {tag: "v1.8.0@sha256:3c3fa129852bdf8801e885189c0561d8848e73be5745f2204a49760216d42a58"}
singleNamespaceInstall: true
watchNamespace: [p12-23-ray]
resources: {requests: {cpu: 100m, memory: 128Mi}, limits: {memory: 512Mi}}
```

```bash
helm upgrade --install kuberay-operator kuberay-operator-1.8.0.tgz \
  -n p12-23-kuberay --wait --timeout 5m -f kuberay-values.yaml
```

The transcript does not echo the install command. Its output is:

<!-- gate: output -->
```
NAME: kuberay-operator
NAMESPACE: p12-23-kuberay
STATUS: deployed
REVISION: 1
```

```bash
kubectl get crd | grep ray.io | awk '{print $1}'
```

<!-- gate: output -->
```
rayclusters.ray.io
raycronjobs.ray.io
rayjobs.ray.io
rayservices.ray.io
```

```bash
kubectl get crd rayclusters.ray.io -o jsonpath='{range .spec.versions[*]}{.name}{" served="}{.served}{" storage="}{.storage}{"\n"}{end}'
```

<!-- gate: output -->
```
v1 served=true storage=true
v1alpha1 served=true storage=false
```

```bash
kubectl -n p12-23-kuberay get deploy kuberay-operator -o jsonpath='{.spec.template.spec.containers[0].image}{"\n"}{.spec.template.spec.containers[0].args}{"\n"}'
```

<!-- gate: output -->
```
quay.io/kuberay/operator:v1.8.0@sha256:3c3fa129852bdf8801e885189c0561d8848e73be5745f2204a49760216d42a58
["--watch-namespace","p12-23-ray","--log-stdout-encoder","json","--log-file-encoder","json","--enable-leader-election=true","--enable-metrics=true","--enable-node-event-forwarder=false","--reconcile-concurrency=1","--qps=100","--burst=200","--feature-gates=RayClusterStatusConditions=true,RayJobDeletionPolicy=true,RayMultiHostIndexing=true,RayServiceIncrementalUpgrade=true,RayCronJob=false,RayClusterMTLS=false,RayClusterNetworkPolicy=false,RayClusterHistoryServer=false,RayNodeEventForwarder=false,NodeLabelDelivery=false"]
```

```bash
kubectl -n p12-23-kuberay get pod -l app.kubernetes.io/name=kuberay-operator -o jsonpath='{.items[0].spec.containers[0].securityContext}{"\n"}'
```

<!-- gate: output -->
```
{"allowPrivilegeEscalation":false,"capabilities":{"drop":["ALL"]},"readOnlyRootFilesystem":true,"runAsNonRoot":true,"seccompProfile":{"type":"RuntimeDefault"}}
```

The operator watches only `p12-23-ray`. The CRDs stay cluster scoped. The
`v1alpha1` version is served but not stored. The
[KubeRay v1.8.0 release notes][kuberay]
list this release's changes.

Kueue is next. Its values file pins the manager image by digest and turns on
the three Ray integrations, and nothing else:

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
    integrations: {frameworks: ["ray.io/rayjob", "ray.io/raycluster", "ray.io/rayservice"]}
```

```bash
helm upgrade --install kueue kueue-0.21.1.tgz -n p12-23-kueue \
  --wait --timeout 5m -f kueue-values.yaml
```

<!-- gate: output -->
```
NAME: kueue
NAMESPACE: p12-23-kueue
STATUS: deployed
REVISION: 1
the Kueue webhooks answer
```

The queues are one file. The quota is 1700m CPU and 6Gi memory, in the
`p12-23-ray` namespace only. `withinClusterQueue: LowerPriority` lets a
higher-priority workload preempt a lower one in the same queue. Step 8
uses that. [Chapter 12.16](16-sharing-a-gpu-fleet.md) covers the policies.

```yaml
apiVersion: kueue.x-k8s.io/v1beta2
kind: ResourceFlavor
metadata: {name: p12-23-default}
---
apiVersion: kueue.x-k8s.io/v1beta2
kind: WorkloadPriorityClass
metadata: {name: p12-23-low}
value: 100
---
apiVersion: kueue.x-k8s.io/v1beta2
kind: WorkloadPriorityClass
metadata: {name: p12-23-high}
value: 1000
---
apiVersion: kueue.x-k8s.io/v1beta2
kind: ClusterQueue
metadata: {name: p12-23-ray}
spec:
  namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: p12-23-ray}}
  resourceGroups:
    - coveredResources: [cpu, memory]
      flavors:
        - name: p12-23-default
          resources: [{name: cpu, nominalQuota: 1700m}, {name: memory, nominalQuota: 6Gi}]
  preemption: {withinClusterQueue: LowerPriority}
---
apiVersion: kueue.x-k8s.io/v1beta2
kind: LocalQueue
metadata: {name: ray, namespace: p12-23-ray}
spec: {clusterQueue: p12-23-ray}
```

```bash
kubectl apply -f queues.yaml
```

<!-- gate: output -->
```
resourceflavor.kueue.x-k8s.io/p12-23-default created
workloadpriorityclass.kueue.x-k8s.io/p12-23-low created
workloadpriorityclass.kueue.x-k8s.io/p12-23-high created
clusterqueue.kueue.x-k8s.io/p12-23-ray created
localqueue.kueue.x-k8s.io/ray created
```

```bash
kubectl -n p12-23-kueue get deploy kueue-controller-manager -o jsonpath='{.spec.template.spec.containers[0].image}{"\n"}'
```

<!-- gate: output -->
```
registry.k8s.io/kueue/kueue:v0.21.1@sha256:2e8b74146b0fc77b12135413f6e7f081cf525c02cf72966bdb74d8b712cb21cb
```

```bash
kubectl get clusterqueue p12-23-ray -o jsonpath='{range .status.conditions[*]}{.type}={.status} {end}{"\n"}'
```

<!-- gate: output -->
```
Active=True 
```

### 3. Network policies and Redis

Each lab namespace starts with a default-deny policy, and the allows are
added one at a time. Pods labelled `ml.bookstore/ray: "true"` form the Ray
group. They reach each other on every port. The operator reaches only the
dashboard port, and a client Pod reaches only the Serve port.

The API server allow needs one address. The script reads it from the
`kubernetes` EndpointSlice of the default namespace and writes it into the
policy. `192.0.2.10` below is a documentation address that stands for it:
replace it with the one your cluster lists. This is the command:

```bash
kubectl get endpointslices -l kubernetes.io/service-name=kubernetes \
  -o jsonpath='{.items[0].endpoints[0].addresses[0]}'
```

```yaml
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny, namespace: p12-23-ray}
spec: {podSelector: {}, policyTypes: [Ingress, Egress]}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-dns, namespace: p12-23-ray}
spec:
  podSelector: {}
  policyTypes: [Egress]
  egress:
    - to: [{namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: kube-system}}, podSelector: {matchLabels: {k8s-app: kube-dns}}}]
      ports: [{port: 53, protocol: UDP}, {port: 53, protocol: TCP}]
---
# The group: Pods that carry ml.bookstore/ray. They reach each other on every port, the operator reaches the
# dashboard port only, a client reaches the Serve port only, and the head reaches Redis and the API server.
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: ray-group, namespace: p12-23-ray}
spec:
  podSelector: {matchLabels: {ml.bookstore/ray: "true"}}
  policyTypes: [Ingress, Egress]
  ingress:
    - from: [{podSelector: {matchLabels: {ml.bookstore/ray: "true"}}}]
    - from: [{namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: p12-23-kuberay}}, podSelector: {matchLabels: {app.kubernetes.io/name: kuberay-operator}}}]
      ports: [{port: 8265, protocol: TCP}]
    - from: [{podSelector: {matchLabels: {ml.bookstore/role: client}}}]
      ports: [{port: 8000, protocol: TCP}]
  egress:
    - to: [{podSelector: {matchLabels: {ml.bookstore/ray: "true"}}}]
    - to: [{namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: p12-23-redis}}, podSelector: {matchLabels: {app: redis}}}]
      ports: [{port: 6379, protocol: TCP}]
    - to: [{ipBlock: {cidr: 192.0.2.10/32}}] # the API server's address, read by the script
      ports: [{port: 6443, protocol: TCP}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: client, namespace: p12-23-ray}
spec:
  podSelector: {matchLabels: {ml.bookstore/role: client}}
  policyTypes: [Egress]
  egress:
    - to: [{podSelector: {matchLabels: {ml.bookstore/ray: "true"}}}]
      ports: [{port: 8000, protocol: TCP}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny, namespace: p12-23-redis}
spec: {podSelector: {}, policyTypes: [Ingress, Egress]}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: ray-to-redis, namespace: p12-23-redis}
spec:
  podSelector: {matchLabels: {app: redis}}
  policyTypes: [Ingress]
  ingress:
    - from: [{namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: p12-23-ray}}, podSelector: {matchLabels: {ml.bookstore/ray: "true"}}}]
      ports: [{port: 6379, protocol: TCP}]
```

The script makes a random Redis password and stores it in a Secret named
`redis-password` in both the Redis and the Ray namespace. It also makes a
`ray-token` Secret for step 9. The lab never prints them. The three commands
are these, with `$RPW` holding the random password:

```bash
kubectl -n p12-23-redis create secret generic redis-password \
  --from-literal=password="$RPW"
kubectl -n p12-23-ray create secret generic redis-password \
  --from-literal=password="$RPW"
kubectl -n p12-23-ray create secret generic ray-token \
  --from-literal=auth_token="$(head -c 32 /dev/urandom | base64)"
```

This Redis keeps nothing. The `--save ""` and `--appendonly no` arguments
turn off snapshots and the append-only file, and the data volume is an
`emptyDir`. Later steps use it for GCS fault tolerance, which the
[Ray GCS fault tolerance guide][r-gcs-ft]
says needs a high-availability Redis. Do not keep this manifest for data
you need.

```yaml
apiVersion: v1
kind: ServiceAccount
metadata: {name: redis, namespace: p12-23-redis}
automountServiceAccountToken: false
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: redis, namespace: p12-23-redis}
spec:
  replicas: 1
  selector: {matchLabels: {app: redis}}
  template:
    metadata:
      labels: {app: redis}
    spec:
      serviceAccountName: redis
      automountServiceAccountToken: false
      securityContext: {runAsNonRoot: true, runAsUser: 999, runAsGroup: 1000, fsGroup: 1000, seccompProfile: {type: RuntimeDefault}}
      containers:
        - name: redis
          image: redis:7.4.12-alpine@sha256:7f7d30b7fdd09467bac58198a1f166dd69789d348d4fe859cccb20e0cf287fbe
          args: [redis-server, --requirepass, "$(REDIS_PASSWORD)", --save, "", --appendonly, "no", --dir, /data]
          env: [{name: REDIS_PASSWORD, valueFrom: {secretKeyRef: {name: redis-password, key: password}}}]
          ports: [{containerPort: 6379, name: redis}]
          readinessProbe: {tcpSocket: {port: redis}, periodSeconds: 5}
          securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: [ALL]}}
          resources: {requests: {cpu: 20m, memory: 64Mi}, limits: {memory: 128Mi}}
          volumeMounts: [{name: data, mountPath: /data}]
      volumes: [{name: data, emptyDir: {}}]
---
apiVersion: v1
kind: Service
metadata: {name: redis, namespace: p12-23-redis}
spec:
  selector: {app: redis}
  ports: [{name: redis, port: 6379, targetPort: redis}]
```

```bash
kubectl apply -f policies.yaml -f redis.yaml
```

<!-- gate: output -->
```
networkpolicy.networking.k8s.io/default-deny created
networkpolicy.networking.k8s.io/allow-dns created
networkpolicy.networking.k8s.io/ray-group created
networkpolicy.networking.k8s.io/client created
networkpolicy.networking.k8s.io/default-deny created
networkpolicy.networking.k8s.io/ray-to-redis created
serviceaccount/redis created
deployment.apps/redis created
service/redis created
```

```bash
kubectl -n p12-23-redis rollout status deploy/redis --timeout=120s
```

<!-- gate: output -->
```
Waiting for deployment "redis" rollout to finish: 0 of 1 updated replicas are available...
deployment "redis" successfully rolled out
```

```bash
kubectl get networkpolicy -A --no-headers | grep p12-23 | awk '{print $1, $2}'
```

<!-- gate: output -->
```
p12-23-ray allow-dns
p12-23-ray client
p12-23-ray default-deny
p12-23-ray ray-group
p12-23-redis default-deny
p12-23-redis ray-to-redis
```

The Ray namespace has four policies and the Redis namespace has two. Redis
accepts traffic only from the Ray group on port 6379, and it allows no
egress.

### 4. A RayCluster that autoscales inside a quota

The elastic RayCluster runs the Ray autoscaler v2. KubeRay uses v2 only when
`autoscalerOptions.version` is `v2`. With the field unset it runs v1. The
[Ray autoscaling guide][r-autoscaling]
covers the options.

The annotation `kueue.x-k8s.io/elastic-job: "true"` lets Kueue admit each
scale-up as a new slice of one Workload. The
[Kueue RayCluster guide][k-raycluster]
lists the requirements. In Kueue v0.21.1 the `ElasticJobsViaWorkloadSlices`
gate is on by default, so the lab sets nothing for it.

The autoscaler `env` values are the ones Kueue's guide recommends with a quota.
The head has `num-cpus: "0"`, so no task is scheduled on it (a job driver still
runs there). The head is the one Pod that mounts a token, because the
autoscaler sidecar calls the API.

This manifest deliberately has no `authOptions`, so that step 6 can show its
job API open to the group label. Step 9 and the Quick Reference add the token.

```yaml
apiVersion: ray.io/v1
kind: RayCluster
metadata:
  name: elastic
  namespace: p12-23-ray
  labels: {kueue.x-k8s.io/queue-name: ray}
  annotations: {kueue.x-k8s.io/elastic-job: "true"} # an elastic workload: Kueue admits each scale-up as a slice
spec:
  rayVersion: "2.61.0"
  enableInTreeAutoscaling: true
  autoscalerOptions:
    version: v2
    upscalingMode: Default
    idleTimeoutSeconds: 30
    # The settings Kueue's RayCluster page recommends with a quota (Ray 2.60.0 or later, autoscaler v2).
    env: [{name: AUTOSCALER_MAX_CONCURRENT_LAUNCHES, value: "1024"}, {name: RAY_AUTOSCALER_PENDING_NODE_IDLE_TIMEOUT_S, value: "60"}, {name: HOME, value: /tmp}]
    securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, runAsNonRoot: true, runAsUser: 1000, runAsGroup: 100, capabilities: {drop: [ALL]}, seccompProfile: {type: RuntimeDefault}}
    resources: {requests: {cpu: 100m, memory: 192Mi}, limits: {memory: 384Mi}}
  headGroupSpec:
    rayStartParams: {num-cpus: "0", object-store-memory: "104857600"}
    template:
      metadata:
        labels: {ml.bookstore/ray: "true"}
      spec:
        automountServiceAccountToken: true # the autoscaler sidecar needs the API; KubeRay gives it a dedicated ServiceAccount
        securityContext: {runAsNonRoot: true, runAsUser: 1000, runAsGroup: 100, seccompProfile: {type: RuntimeDefault}}
        containers:
          - name: ray-head
            image: p12-23-ray-torch:2.61.0
            imagePullPolicy: IfNotPresent
            env: [{name: HOME, value: /tmp}, {name: RAY_USAGE_STATS_ENABLED, value: "0"}, {name: OMP_NUM_THREADS, value: "1"}, {name: RAY_DEDUP_LOGS, value: "0"}, {name: PYTHONPATH, value: /opt/app}, {name: APP_VERSION, value: "v1"}]
            ports: [{containerPort: 6379, name: gcs-server}, {containerPort: 8265, name: dashboard}, {containerPort: 10001, name: client}, {containerPort: 8000, name: serve}]
            securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: [ALL]}}
            resources: {requests: {cpu: 500m, memory: 1Gi}, limits: {memory: 3Gi}}
            volumeMounts: [{name: tmp, mountPath: /tmp}]
        volumes: [{name: tmp, emptyDir: {}}]
  workerGroupSpecs:
    - groupName: workers
      replicas: 1
      minReplicas: 1
      maxReplicas: 3
      rayStartParams: {num-cpus: "1", object-store-memory: "104857600"}
      template:
        metadata:
          labels: {ml.bookstore/ray: "true"}
        spec:
          automountServiceAccountToken: false
          securityContext: {runAsNonRoot: true, runAsUser: 1000, runAsGroup: 100, seccompProfile: {type: RuntimeDefault}}
          containers:
            - name: ray-worker
              image: p12-23-ray-torch:2.61.0
              imagePullPolicy: IfNotPresent
              env: [{name: HOME, value: /tmp}, {name: RAY_USAGE_STATS_ENABLED, value: "0"}, {name: OMP_NUM_THREADS, value: "1"}, {name: RAY_DEDUP_LOGS, value: "0"}, {name: PYTHONPATH, value: /opt/app}, {name: APP_VERSION, value: "v1"}]
              securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: [ALL]}}
              resources: {requests: {cpu: 500m, memory: 768Mi}, limits: {memory: 1536Mi}}
              volumeMounts: [{name: tmp, mountPath: /tmp}]
          volumes: [{name: tmp, emptyDir: {}}]
```

The script applies `elastic.yaml` and waits for the cluster. The transcript
does not echo the apply. The output is:

<!-- gate: output -->
```
raycluster.ray.io/elastic created
the RayCluster was ready after 28 seconds
```

The head asks for 500m CPU, the autoscaler sidecar 100m and one worker
500m. That is the 1100m that Kueue reserves below. The memory is 1Gi, 192Mi
and 768Mi, which makes the 1984Mi.

```bash
kubectl -n p12-23-ray get raycluster elastic
```

<!-- gate: output -->
```
NAME      DESIRED WORKERS   AVAILABLE WORKERS   CPUS   MEMORY   GPUS   STATUS   AGE
elastic   1                 1                   1      1792Mi   0      ready    27s
```

```bash
kubectl -n p12-23-ray get workload -o custom-columns=NAME:.metadata.name,QUEUE:.spec.queueName,ADMITTED:'.status.conditions[?(@.type=="Admitted")].status'
```

<!-- gate: output -->
```
NAME                       QUEUE   ADMITTED
raycluster-elastic-505ae   ray     True
```

```bash
kubectl -n p12-23-ray get pods -l ray.io/cluster=elastic -o custom-columns=NAME:.metadata.name,STATUS:.status.phase,NODE:.spec.nodeName
```

<!-- gate: output -->
```
NAME                           STATUS    NODE
elastic-head-kxr7f             Running   p12-23-ray-worker2
elastic-workers-worker-97bpc   Running   p12-23-ray-worker
```

```bash
kubectl get clusterqueue p12-23-ray -o jsonpath='{range .status.flavorsReservation[0].resources[*]}{.name}={.total} {end}{"\n"}'
```

<!-- gate: output -->
```
cpu=1100m memory=1984Mi 
```

The variable `H` in the next commands holds the head Pod's name,
`elastic-head-kxr7f` in this run. Read `ray status` from the head:

```bash
kubectl -n p12-23-ray exec $H -c ray-head -- ray status
```

<!-- gate: output -->
```
======== Autoscaler status: 2026-12-21 13:42:23.468822 ========
Node status
---------------------------------------------------------------
Active:
 (no active nodes)
Idle:
 1 workers
 1 headgroup
Pending:
 (no pending nodes)
Recent failures:
 (no failures)

Resources
---------------------------------------------------------------
Total Usage:
 0.0/1.0 CPU
 0B/4.50GiB memory
 0B/200.00MiB object_store_memory

From request_resources:
 (none)
Pending Demands:
 (no resource demands)
```

The script then reads each container's memory from its cgroup:

<!-- gate: output -->
```
check: the RayCluster is admitted: ok
-- memory of each Pod container, from its cgroup
elastic-head-kxr7f/ray-head                                    current   720 MiB  peak   836 MiB
elastic-head-kxr7f/autoscaler                                  current   134 MiB  peak   244 MiB
elastic-workers-worker-97bpc/ray-worker                        current   304 MiB  peak   308 MiB
```

### 5. Placement groups against the quota

A placement group reserves all its bundles together, which Ray calls gang
scheduling. `PACK` is a preference that spreads when it must. `STRICT_PACK`
needs every bundle on one node, and `STRICT_SPREAD` needs each bundle on a
different node. If a bundle cannot fit, Ray reserves nothing for the group.
The
[placement group guide][r-pg]
has the rules.

The demo is `/opt/app/pg_demo.py` on the head. Its arguments are the
strategy, the number of one-CPU bundles, the seconds to wait and the seconds
to hold the group. This `PACK` run asks for two bundles of one CPU. No
single worker has two CPUs, so the autoscaler adds a second worker, which the
quota allows:

```bash
kubectl -n p12-23-ray exec $H -c ray-head -- python /opt/app/pg_demo.py PACK 2 120 0
```

<!-- gate: output -->
```
(autoscaler +3s) Tip: use `ray status` to view detailed cluster status. To disable these messages, set RAY_SCHEDULER_EVENTS=0.
(autoscaler +3s) Adding 1 node(s) of type workers.
(autoscaler +3s) Resized to 2 CPUs.
placement group PACK: 2 bundles of 1 CPU, state=CREATED, bundles placed on 2 Ray node(s), after 19s
```

`STRICT_PACK` is a deliberate ask that cannot be met. No node has two CPUs,
so Ray never places the group. It stayed `PENDING` for the 20 seconds the
run waited:

```bash
kubectl -n p12-23-ray exec $H -c ray-head -- python /opt/app/pg_demo.py STRICT_PACK 2 20 0
```

<!-- gate: output -->
```
(autoscaler +3s) Tip: use `ray status` to view detailed cluster status. To disable these messages, set RAY_SCHEDULER_EVENTS=0.
(autoscaler +3s) No available node types can fulfill placement group requests (detail=22e5a4784971aa303c664fbf02ed02000000:STRICT_PACK|PENDING): {'CPU': 1.0}*2. Add suitable node types to this cluster to resolve this issue.
(autoscaler +8s) No available node types can fulfill placement group requests (detail=22e5a4784971aa303c664fbf02ed02000000:STRICT_PACK|PENDING): {'CPU': 1.0}*2. Add suitable node types to this cluster to resolve this issue.
(autoscaler +14s) No available node types can fulfill placement group requests (detail=22e5a4784971aa303c664fbf02ed02000000:STRICT_PACK|PENDING): {'CPU': 1.0}*2. Add suitable node types to this cluster to resolve this issue.
(autoscaler +19s) No available node types can fulfill placement group requests (detail=22e5a4784971aa303c664fbf02ed02000000:STRICT_PACK|PENDING): {'CPU': 1.0}*2. Add suitable node types to this cluster to resolve this issue.
placement group STRICT_PACK: 2 bundles of 1 CPU, state=PENDING, bundles placed on 0 Ray node(s), after 20s
```

`STRICT_SPREAD` takes three bundles, so three workers. The quota holds the
head and two workers. The third worker would take the cluster past 1700m,
so Kueue holds its Pod behind a scheduling gate:

```bash
kubectl -n p12-23-ray get pods -l ray.io/cluster=elastic,ray.io/node-type=worker --no-headers | awk '{print $1, $2, $3}'
```

<!-- gate: output -->
```
elastic-workers-worker-97bpc 1/1 Running
elastic-workers-worker-nfwc2 1/1 Running
elastic-workers-worker-xjkqp 0/1 SchedulingGated
```

```bash
kubectl -n p12-23-ray get workload -o jsonpath='{range .items[*]}{.metadata.name}{"  admitted="}{.status.conditions[?(@.type=="Admitted")].status}{"  "}{.status.conditions[?(@.type=="QuotaReserved")].message}{"\n"}{end}' | cut -c1-230
```

<!-- gate: output -->
```
raycluster-elastic-505ae  admitted=True  Quota reserved in ClusterQueue p12-23-ray
raycluster-elastic-7b6c0  admitted=True  Quota reserved in ClusterQueue p12-23-ray
raycluster-elastic-94328  admitted=False  couldn't assign flavors to pod set workers: insufficient unused quota for cpu in flavor p12-23-default, 400m more needed
```

```bash
kubectl get clusterqueue p12-23-ray -o jsonpath='{range .status.flavorsReservation[0].resources[*]}{.name}={.total} {end}{"\n"}'
```

<!-- gate: output -->
```
cpu=1600m memory=2752Mi 
```

The third worker adds 500m to the 1600m already reserved. That is 400m over
the 1700m quota, which is the shortfall in the message. The spread log shows
the group still `PENDING` after 60 seconds:

```bash
kubectl -n p12-23-ray exec $H -c ray-head -- cat /tmp/pg-spread.log
```

<!-- gate: output -->
```
(autoscaler +2s) Tip: use `ray status` to view detailed cluster status. To disable these messages, set RAY_SCHEDULER_EVENTS=0.
(autoscaler +2s) Adding 1 node(s) of type workers.
(autoscaler +2s) Resized to 3 CPUs.
placement group STRICT_SPREAD: 3 bundles of 1 CPU, state=PENDING, bundles placed on 0 Ray node(s), after 60s
```

<!-- gate: output -->
```
check: STRICT_SPREAD stayed pending under the quota: ok
```

The script's note for the next listing reads: the demand is gone, Ray removes
idle workers after 30 s (`idleTimeoutSeconds`), and a pending one after 60 s
(`RAY_AUTOSCALER_PENDING_NODE_IDLE_TIMEOUT_S`). The listing is the evidence,
and it is more modest than the note:

```bash
kubectl -n p12-23-ray get pods -l ray.io/cluster=elastic --no-headers | awk '{print $1, $2, $3}'
```

<!-- gate: output -->
```
elastic-head-kxr7f 2/2 Running
elastic-workers-worker-xjkqp 1/1 Running
```

The cluster is back at one worker. The two workers that had run
(`97bpc` and `nfwc2`) are gone, and the Pod that had been gated, `xjkqp`, is
the one left, now `1/1 Running`. The recording shows the end state, not the
order in which the quota was freed and the gate lifted, so it does not show
the pending-node timeout removing a gated Pod.

The footprint of the three kind nodes at that point. Two workers had run,
and the third was held back:

<!-- gate: output -->
```
-- footprint: elastic cluster: two workers have run, the third was held back
p12-23-ray-control-plane  1.248GiB / 15.61GiB  cpu 13.99%
p12-23-ray-worker  808.6MiB / 15.61GiB  cpu 7.31%
p12-23-ray-worker2  1.308GiB / 15.61GiB  cpu 6.74%
psi some avg10=0.00 avg60=0.00 avg300=0.00 total=596477
```

The quota counts requests, not what Ray would like to schedule. A placement
group can ask for more than the quota holds, and Kueue keeps the extra Pods
gated until there is room.

### 6. Who can reach the dashboard and job API

This is recording step 10, on the `elastic` cluster of step 4, which has no
`authOptions` and so no token. Three one-shot probe Pods, each in the Ray
image with the baseline and deleted after it prints, call the head's job API
on port 8265:

- the first has no label and runs in `p12-23-probe`, another namespace;
- the second runs in the Ray namespace with `ml.bookstore/role: client`,
  which the policies of step 3 let reach the Serve port, 8000, and nothing
  else;
- the third runs in the Ray namespace with `ml.bookstore/ray: "true"`, the
  group label. This one is a deliberate step: it shows what the label
  grants when the cluster has no token.

The first two send `GET /api/version` and print the status or the error. The
third also submits a job with `ray job submit --no-wait` and prints whether
the API accepted it. It sets `RAY_AUTH_MODE=disabled` for its own client,
because a Ray 2.61 client expects a token by default and the cluster does not
ask for one.

<!-- gate: output -->
```
# From another namespace: the default-deny policy drops it.
no answer: URLError
# From a client Pod in the Ray namespace: it may reach the Serve port only.
no answer: URLError
# From a Pod that carries the group label (deliberate: this is what the label grants). KubeRay 1.8.0 sets RAY_AUTH_MODE=disabled when authOptions is unset, so the job API answers and runs a job.
HTTP 200
job API: accepted a job
```

The first two get no answer: the policies drop the connection, so the probe
times out. The third gets HTTP 200 and the job API takes the job. A Pod that
the policy lets in can run code on this cluster with no credential at all.
That is the open API of the previous sections made visible: KubeRay 1.8.0
sets `RAY_AUTH_MODE=disabled` when `authOptions` is unset ([release
notes][kuberay]). The NetworkPolicy is the outer control, and the token of
step 9 is the inner one. CVE-2023-48022, the remote code execution through
this API, is in [NVD][nvd]. [12.04][c04rj] has the guide's note on it.

Whoever can create a Pod with the group label in `p12-23-ray`, or edit a
RayCluster there, can reach this API, so RBAC on Pods and RayClusters in the
Ray namespace belongs to the control.

### 7. The head killed with no GCS fault tolerance

This is recording step 11, again on `elastic`. The GCS, Ray's global control
store, lives in the head Pod. Without GCS fault tolerance the head and the
state it holds share a fate. Ray's guide recommends fault tolerance for Ray
Serve and says that for other workloads it "isn't recommended and the
compatibility isn't guaranteed" ([GCS fault tolerance][r-gcs-ft]).

The script runs `actor_demo.py create`, which makes a detached actor, a named
counter, and counts to 3. The head has `num-cpus: "0"`, so the actor runs on a
worker. `$H` is the head
Pod's name:

```bash
kubectl -n p12-23-ray exec $H -c ray-head -- python /opt/app/actor_demo.py create
```

<!-- gate: output -->
```
alive Ray nodes: 2
counter created, counts: [1, 2, 3]
```

The script then deletes the head Pod with `--wait=false`, which is a
deliberate action. The transcript does not echo the delete. KubeRay starts a
new head:

<!-- gate: output -->
```
a new head Pod was ready after 35 seconds
head before: elastic-head-kxr7f
head after:  elastic-head-vvcm6
workers before: elastic-workers-worker-xjkqp:Running
workers after:  elastic-workers-worker-xjkqp:Running
```

`$H2` is the new head's name. The `look` command asks the new head for the
actor:

```bash
kubectl -n p12-23-ray exec $H2 -c ray-head -- python /opt/app/actor_demo.py look
```

<!-- gate: output -->
```
alive Ray nodes: 2
counter is gone: Failed to look up actor with name 'counter'. This could because 1. You are trying to look up a named actor you didn't create. 2. The named actor died. 3. You did not use a namespace matching the namespace of the actor.

check: the actor was lost with the head (no GCS fault tolerance): ok
```

The new head was ready after 35 seconds. The worker Pod kept its name and
stayed `Running`, and Ray still counts two alive nodes. The named actor is
gone. A detached actor outlives its driver, but its registration lived in the
GCS of the old head, and nothing kept it. Ray's guide says a restarted head
without fault tolerance terminates the old workers as unknown. This run did
not show that: the same worker Pod was still `Running` and counted, and only
the actor was lost. Step 10 runs the same head kill with fault tolerance on.

### 8. A RayJob through Kueue, then preempted

This is recording step 12. Two RayJobs go through the queue `ray`. `low-a`
runs `jobs.py sleep 900` with the `p12-23-low` priority (100), and `high-b`
runs `jobs.py quick` with `p12-23-high` (1000). The script deletes the
`elastic` cluster first, so the queue is empty. Each has one worker, and each
needs the quota the other holds: head 500m, worker 500m and submitter 50m is
1050m, and two of them come to 2100m against 1700m. Both are rendered by the
same function as `train.yaml` of step 9 and carry the baseline.
[Kueue's RayJob guide][k-rayjob] requires `shutdownAfterJobFinishes: true`,
which both set.

A server-side dry run shows what Kueue's webhook does to `low-a` before
anything is stored:

```bash
kubectl apply --dry-run=server -f low-a.yaml -o jsonpath='the webhook sets suspend={.spec.suspend} on creation{"\n"}'
```

<!-- gate: output -->
```
the webhook sets suspend=true on creation
```

The script applies `low-a`, and the RayJob is `RUNNING` 32 seconds later:

```bash
kubectl apply -f low-a.yaml
```

<!-- gate: output -->
```
rayjob.ray.io/low-a created

low-a was RUNNING 32 seconds after the apply
```

```bash
kubectl -n p12-23-ray get rayjob,raycluster,pods -o wide --no-headers | awk '{print $1, $2, $3, $4}'
```

<!-- gate: output -->
```
rayjob.ray.io/low-a RUNNING Running low-a-5v97l
raycluster.ray.io/low-a-5v97l 1 1 1
pod/low-a-5v97l-head-rmkt5 1/1 Running 0
pod/low-a-5v97l-workers-worker-gxzwc 1/1 Running 0
pod/low-a-9q8kc 1/1 Running 0
```

The Workload has priority 100 and is admitted. Its PodSets are the head, the
workers and the submitter:

```bash
kubectl -n p12-23-ray get workload -o custom-columns=NAME:.metadata.name,PRIORITY:.spec.priority,ADMITTED:'.status.conditions[?(@.type=="Admitted")].status'
```

<!-- gate: output -->
```
NAME                 PRIORITY   ADMITTED
rayjob-low-a-b9a63   100        True
```

```bash
kubectl -n p12-23-ray get workload -o jsonpath='{range .items[*]}{.metadata.name}{" PodSets: "}{.spec.podSets[*].name}{"\n"}{end}'
```

<!-- gate: output -->
```
rayjob-low-a-b9a63 PodSets: head workers submitter
```

The submitter's log, read as soon as the RayJob showed `RUNNING`, ends with
the submitter's own hints and not with the job's output. Its last three
lines are these:

```bash
kubectl -n p12-23-ray logs job/low-a --tail=3
```

<!-- gate: output -->
```
2026-12-21 13:47:32,235 INFO cli.py:339 -- Request the job to be stopped:
2026-12-21 13:47:32,235 INFO cli.py:341 -- ray job stop low-a-vvhn7
2026-12-21 13:47:34,490 INFO cli.py:42 -- Job submission server address: http://low-a-5v97l-head-svc.p12-23-ray.svc.cluster.local:8265
```

The submitter reached the head's job API at the Service address, and the
RayJob is `RUNNING`. The recording does not show a line of the job itself.
An earlier recording of the script did (a task that ran on the worker and
a heartbeat), and this one read the log too early.

Now `high-b` is applied, and it needs the quota `low-a` holds. The script
reports that `low-a` was suspended in the same second:

```bash
kubectl apply -f high-b.yaml
```

<!-- gate: output -->
```
rayjob.ray.io/high-b created

low-a was suspended 0 seconds after high-b was applied
```

```bash
kubectl -n p12-23-ray get workload -o custom-columns=NAME:.metadata.name,PRIORITY:.spec.priority,ADMITTED:'.status.conditions[?(@.type=="Admitted")].status',EVICTED:'.status.conditions[?(@.type=="Evicted")].reason'
```

<!-- gate: output -->
```
NAME                  PRIORITY   ADMITTED   EVICTED
rayjob-high-b-a8e57   1000       False      <none>
rayjob-low-a-b9a63    100        True       Preempted
```

That listing is a snapshot from the second of the eviction. The Workload of
`low-a` carries `Evicted` with the reason `Preempted`, and the one of `high-b`
is not admitted yet. The event names the Workload that took the quota:

```bash
kubectl -n p12-23-ray get events --field-selector reason=Preempted -o custom-columns=REASON:.reason,MESSAGE:.message --no-headers | cut -c1-200
```

<!-- gate: output -->
```
Preempted   Preempted to accommodate a workload (UID: ba5e0fa9-1e09-45dd-ad71-ad68b1951cb6, JobUID: c0490ed2-a88d-4993-810d-51ee45620cd5) due to prioritization in the ClusterQueue; preemptor path: /p1
```

```bash
kubectl -n p12-23-ray get rayjob --no-headers -o custom-columns=NAME:.metadata.name,SUSPEND:.spec.suspend,DEPLOYMENT:.status.jobDeploymentStatus,JOB:.status.jobStatus
```

<!-- gate: output -->
```
high-b   <none>   <none>      <none>
low-a    true     Suspended   <none>
```

The RayJob `low-a` has `suspend: true` and the deployment status
`Suspended`. Preemption here is a scheduling decision, not a crash. The
script checks it, and reports when `high-b` finished:

<!-- gate: output -->
```
check: low-a was preempted: ok
high-b SUCCEEDED 43 seconds after it was applied
```

```bash
kubectl -n p12-23-ray get rayjob --no-headers -o custom-columns=NAME:.metadata.name,SUSPEND:.spec.suspend,DEPLOYMENT:.status.jobDeploymentStatus,JOB:.status.jobStatus
```

<!-- gate: output -->
```
high-b   <none>   Complete   SUCCEEDED
low-a    <none>   Running    RUNNING
```

```bash
kubectl -n p12-23-ray get workload -o custom-columns=NAME:.metadata.name,PRIORITY:.spec.priority,ADMITTED:'.status.conditions[?(@.type=="Admitted")].status'
```

<!-- gate: output -->
```
NAME                  PRIORITY   ADMITTED
rayjob-high-b-a8e57   1000       True
rayjob-low-a-b9a63    100        True
```

`high-b` is `Complete` and `SUCCEEDED` 43 seconds after its apply, and `low-a`
is admitted again and `RUNNING`. The recording does not show how far `low-a`
had got, so it does not show what the eviction cost it. KubeRay's controller
deletes the RayCluster and the submitter Job of a suspended RayJob and starts
a new cluster when it is unsuspended ([source][kr-rayjob-ctl]), so state that
lived in the Pods is gone. A job that must not lose its progress needs
checkpoints on storage that survives the node, which step 9's single
ReadWriteOnce volume is not: step 9 shows only the resume mechanism. Chapter
[12.21](21-training-that-survives-failure.md) covers it.

### 9. Ray Train on two CPU workers, and a worker killed

This is recording step 13. Ray Train spreads a training loop across Ray
workers, here two CPU workers with torch over gloo. The loop,
[`train.py`](../examples/security-lab/labs/12-23-app/train.py), is a small
model that writes a checkpoint every epoch to the volume at `/ckpt`, and the
trainer is allowed two restarts with `FailureConfig(max_failures=2)`. The
`time.sleep(5)` stands in for a longer step, so there is time to kill a
worker:

```python
# Ray Train on two CPU workers: a torch model over gloo, a checkpoint per epoch on the volume at /ckpt.
import os, tempfile, time
import torch, torch.nn as nn
import ray.train
from ray.train import Checkpoint, CheckpointConfig, FailureConfig, RunConfig, ScalingConfig
from ray.train.torch import TorchTrainer, prepare_model

EPOCHS = 12

def train_loop(cfg):
    ctx = ray.train.get_context()
    rank = ctx.get_world_rank()
    torch.manual_seed(0)
    model = prepare_model(nn.Sequential(nn.Linear(32, 64), nn.ReLU(), nn.Linear(64, 1)))  # DistributedDataParallel over gloo
    opt = torch.optim.SGD(model.parameters(), lr=0.05)
    start, ckpt = 0, ray.train.get_checkpoint()
    if ckpt:
        with ckpt.as_directory() as d:
            st = torch.load(os.path.join(d, "state.pt"), weights_only=True)
        model.module.load_state_dict(st["model"])
        opt.load_state_dict(st["opt"])
        start = st["epoch"] + 1
    print(f"TRAIN rank={rank} world={ctx.get_world_size()} start_epoch={start} resumed={ckpt is not None}", flush=True)
    g = torch.Generator().manual_seed(rank)
    for epoch in range(start, EPOCHS):
        for _ in range(20):
            x = torch.randn(128, 32, generator=g)
            loss = nn.functional.mse_loss(model(x), x.sum(1, keepdim=True))
            opt.zero_grad(); loss.backward(); opt.step()
        time.sleep(5)  # stands in for a longer step, so there is time to kill a worker
        with tempfile.TemporaryDirectory() as d:
            metrics = {"epoch": epoch, "loss": loss.item()}
            if rank == 0:
                torch.save({"model": model.module.state_dict(), "opt": opt.state_dict(), "epoch": epoch}, os.path.join(d, "state.pt"))
                ray.train.report(metrics, checkpoint=Checkpoint.from_directory(d))
            else:
                ray.train.report(metrics)
        print(f"TRAIN rank={rank} epoch={epoch} loss={loss.item():.4f}", flush=True)

trainer = TorchTrainer(
    train_loop,
    scaling_config=ScalingConfig(num_workers=2, use_gpu=False, resources_per_worker={"CPU": 1}),
    run_config=RunConfig(name="p12-23", storage_path="/ckpt", failure_config=FailureConfig(max_failures=2),
                         checkpoint_config=CheckpointConfig(num_to_keep=2)),
)
result = trainer.fit()
print("TRAIN finished:", result.metrics, flush=True)
```

The RayJob is `train.yaml`, which the script prints and the transcript
records. It turns token authentication on with a Secret the script made,
`ray-token`, and mounts one checkpoint claim, `ray-ckpt`, on the head and
both workers. The claim comes first:

```bash
kubectl apply -f pvc.yaml
```

<!-- gate: output -->
```
persistentvolumeclaim/ray-ckpt created
```

The claim is one ReadWriteOnce volume of 1Gi:

```yaml
apiVersion: v1
kind: PersistentVolumeClaim
metadata: {name: ray-ckpt, namespace: p12-23-ray}
spec:
  accessModes: [ReadWriteOnce]
  resources: {requests: {storage: 1Gi}}
```

On the lab's local-path class the volume is world-writable, which is why no
`fsGroup` is set. On a class that creates root-owned volumes, add
`fsGroup: 100` to the head and worker Pod `securityContext`; this was not
run.

`train.yaml` in full. The head's `num-cpus: "0"` keeps tasks off it, the
`submitterPodTemplate` gives the submitter the same baseline as the Ray Pods,
and `activeDeadlineSeconds: 1500` bounds the whole job:

```yaml
apiVersion: ray.io/v1
kind: RayJob
metadata:
  name: train
  namespace: p12-23-ray
  labels: {kueue.x-k8s.io/queue-name: ray, kueue.x-k8s.io/priority-class: p12-23-low}
spec:
  entrypoint: "python /opt/app/train.py"
  shutdownAfterJobFinishes: true # Kueue requires it: the quota is held for the cluster's life
  activeDeadlineSeconds: 1500
  submitterPodTemplate:
    metadata:
      labels: {ml.bookstore/ray: "true"}
    spec:
      restartPolicy: Never
      automountServiceAccountToken: false
      securityContext: {runAsNonRoot: true, runAsUser: 1000, runAsGroup: 100, seccompProfile: {type: RuntimeDefault}}
      containers:
        - name: ray-job-submitter # the name KubeRay expects
          image: p12-23-ray-torch:2.61.0
          imagePullPolicy: IfNotPresent
          env: [{name: HOME, value: /tmp}, {name: RAY_USAGE_STATS_ENABLED, value: "0"}]
          securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: [ALL]}}
          resources: {requests: {cpu: 50m, memory: 192Mi}, limits: {memory: 384Mi}}
          volumeMounts: [{name: tmp, mountPath: /tmp}]
      volumes: [{name: tmp, emptyDir: {}}]
  rayClusterSpec:
    rayVersion: "2.61.0"
    authOptions: {mode: token, secretName: ray-token}
    headGroupSpec:
      rayStartParams: {num-cpus: "0", object-store-memory: "104857600"}
      template:
        metadata:
          labels: {ml.bookstore/ray: "true"}
        spec:
          automountServiceAccountToken: false
          securityContext: {runAsNonRoot: true, runAsUser: 1000, runAsGroup: 100, seccompProfile: {type: RuntimeDefault}}
          containers:
            - name: ray-head
              image: p12-23-ray-torch:2.61.0
              imagePullPolicy: IfNotPresent
              env: [{name: HOME, value: /tmp}, {name: RAY_USAGE_STATS_ENABLED, value: "0"}, {name: OMP_NUM_THREADS, value: "1"}, {name: RAY_DEDUP_LOGS, value: "0"}, {name: PYTHONPATH, value: /opt/app}, {name: APP_VERSION, value: "v1"}]
              ports: [{containerPort: 6379, name: gcs-server}, {containerPort: 8265, name: dashboard}, {containerPort: 10001, name: client}, {containerPort: 8000, name: serve}]
              securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: [ALL]}}
              resources: {requests: {cpu: 500m, memory: 1Gi}, limits: {memory: 3Gi}}
              volumeMounts: [{name: tmp, mountPath: /tmp}, {name: ckpt, mountPath: /ckpt}]
          volumes: [{name: tmp, emptyDir: {}}, {name: ckpt, persistentVolumeClaim: {claimName: ray-ckpt}}]
    workerGroupSpecs:
      - groupName: workers
        replicas: 2
        minReplicas: 2
        maxReplicas: 2
        rayStartParams: {num-cpus: "1", object-store-memory: "104857600"}
        template:
          metadata:
            labels: {ml.bookstore/ray: "true"}
          spec:
            automountServiceAccountToken: false
            securityContext: {runAsNonRoot: true, runAsUser: 1000, runAsGroup: 100, seccompProfile: {type: RuntimeDefault}}
            containers:
              - name: ray-worker
                image: p12-23-ray-torch:2.61.0
                imagePullPolicy: IfNotPresent
                env: [{name: HOME, value: /tmp}, {name: RAY_USAGE_STATS_ENABLED, value: "0"}, {name: OMP_NUM_THREADS, value: "1"}, {name: RAY_DEDUP_LOGS, value: "0"}, {name: PYTHONPATH, value: /opt/app}, {name: APP_VERSION, value: "v1"}]
                securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: [ALL]}}
                resources: {requests: {cpu: 500m, memory: 768Mi}, limits: {memory: 1536Mi}}
                volumeMounts: [{name: tmp, mountPath: /tmp}, {name: ckpt, mountPath: /ckpt}]
            volumes: [{name: tmp, emptyDir: {}}, {name: ckpt, persistentVolumeClaim: {claimName: ray-ckpt}}]
```

The script applies `train.yaml`, which the transcript does not echo. Epoch 4
is reached 78 seconds after the apply. The script then calls the job API from
a Pod with the group label, first without the token and then with the token
it reads from the `ray-token` Secret. The token is never printed. The script
also reads the memory of each Pod from its cgroup:

<!-- gate: output -->
```
rayjob.ray.io/train created
epoch 4 was reached 78 seconds after the apply
-- the job API of this cluster, from a group member
HTTP 401 Unauthorized
with the token, exit 0 ["2026-12-21 13:53:48,493\tINFO cli.py:600 -- [JobDetails(type=<JobType.SUBMISSION: 'SUBMISSI"]
-- memory of each Pod container while training
train-58kmr-head-kvsvf/ray-head                                current  1819 MiB  peak  1822 MiB
train-58kmr-workers-worker-6sccv/ray-worker                    current   750 MiB  peak   754 MiB
train-58kmr-workers-worker-86x8d/ray-worker                    current   630 MiB  peak   634 MiB
-- footprint: Ray Train: head, two workers, a submitter
p12-23-ray-control-plane  1.335GiB / 15.61GiB  cpu 13.00%
p12-23-ray-worker  3.645GiB / 15.61GiB  cpu 20.45%
p12-23-ray-worker2  599.4MiB / 15.61GiB  cpu 5.13%
psi some avg10=0.00 avg60=0.02 avg300=0.00 total=735185
```

A group member, the kind of Pod that was let in at step 6, now gets `401
Unauthorized` without the token and `exit 0` with it. The NetworkPolicy
decides who can reach the port, and the token decides who can submit. The head
peaked at 1,822 MiB of its 3Gi limit and the two workers at 754 and 634 MiB,
and one worker node held 3.6 GiB.

Then the script deletes one worker with no grace period, a deliberate step:
the worker dies in the middle of the run.

`RC` is the RayJob's cluster name and `WK` is one of its workers:

```bash
RC=$(kubectl -n p12-23-ray get rayjob train -o jsonpath="{.status.rayClusterName}")
WK=$(kubectl -n p12-23-ray get pod -l ray.io/cluster=$RC,ray.io/node-type=worker -o jsonpath="{.items[0].metadata.name}")
kubectl -n p12-23-ray delete pod $WK --grace-period=0 --force
```

<!-- gate: output -->
```
Warning: Immediate deletion does not wait for confirmation that the running resource has been terminated. The resource may continue to run on the cluster indefinitely.
pod "train-58kmr-workers-worker-6sccv" force deleted from p12-23-ray namespace

the run ended 63 seconds after the kill: suspend= deployment=Running job=SUCCEEDED
```

The job log is filtered to the lines that matter. The `sed` in the command
was meant to drop the `ip=` field from each prefix and does not match these
lines, so the recording keeps it. Nothing else is changed:

```bash
kubectl -n p12-23-ray logs job/train | grep -E 'TRAIN rank=0 epoch=|start_epoch|TRAIN finished|FailurePolicy|Attempting|Started training|Graceful shutdown' | sed 's/^([A-Za-z]* pid=[0-9]*, ip=[0-9.]*) //' | uniq | cut -c1-200
```

<!-- gate: output -->
```
(TrainController pid=527) Attempting to start training worker group of size 2 with the following resources: [{'CPU': 1}] * 2
(TrainController pid=527) Started training worker group of size 2: 
(RayTrainWorker pid=121, ip=10.244.2.16) TRAIN rank=0 world=2 start_epoch=0 resumed=False
(RayTrainWorker pid=122, ip=10.244.2.18) TRAIN rank=1 world=2 start_epoch=0 resumed=False
(RayTrainWorker pid=121, ip=10.244.2.16) TRAIN rank=0 epoch=0 loss=0.2311
(RayTrainWorker pid=121, ip=10.244.2.16) TRAIN rank=0 epoch=1 loss=0.1743
(RayTrainWorker pid=121, ip=10.244.2.16) TRAIN rank=0 epoch=2 loss=0.1501
(RayTrainWorker pid=121, ip=10.244.2.16) TRAIN rank=0 epoch=3 loss=0.1168
(RayTrainWorker pid=121, ip=10.244.2.16) TRAIN rank=0 epoch=4 loss=0.1163
(RayTrainWorker pid=121, ip=10.244.2.16) TRAIN rank=0 epoch=5 loss=0.1179
(RayTrainWorker pid=121, ip=10.244.2.16) TRAIN rank=0 epoch=6 loss=0.0924
(RayTrainWorker pid=121, ip=10.244.2.16) TRAIN rank=0 epoch=7 loss=0.0790
(TrainController pid=527) [FailurePolicy] RETRY
(TrainController pid=527) Graceful shutdown of backend failed. This is expected if one of the workers has crashed.
(TrainController pid=527) Attempting to start training worker group of size 2 with the following resources: [{'CPU': 1}] * 2
(TrainController pid=527) Started training worker group of size 2: 
(RayTrainWorker pid=189, ip=10.244.2.16) TRAIN rank=0 world=2 start_epoch=8 resumed=True
(RayTrainWorker pid=119, ip=10.244.2.19) TRAIN rank=1 world=2 start_epoch=8 resumed=True
(RayTrainWorker pid=189, ip=10.244.2.16) TRAIN rank=0 epoch=8 loss=0.0676
(RayTrainWorker pid=189, ip=10.244.2.16) TRAIN rank=0 epoch=9 loss=0.0427
(RayTrainWorker pid=189, ip=10.244.2.16) TRAIN rank=0 epoch=10 loss=0.0370
(RayTrainWorker pid=189, ip=10.244.2.16) TRAIN rank=0 epoch=11 loss=0.0379
TRAIN finished: {'epoch': 11, 'loss': 0.03787781298160553}
```

The script's two checks for this step both pass:

<!-- gate: output -->
```
check: Ray Train finished after the kill: ok
check: the restarted workers resumed from a checkpoint: ok
```

- `[FailurePolicy] RETRY` is the retry. Ray Train shut the worker group down
  and started a group of two again. The log also says `Graceful shutdown of
  backend failed. This is expected if one of the workers has crashed.`
- The restarted group printed `start_epoch=8 resumed=True` on both ranks, so
  it restored the checkpoint of epoch 7. Rank 0 had printed epoch 7
  (`loss=0.0790`) before the kill, and Ray Train had registered that
  checkpoint, so no epoch ran twice in this recording. That depends on where
  the kill lands. An earlier recording of the same script (runner [run
  50859527412][run-prev]) resumed at `start_epoch=7` from the checkpoint of
  epoch 6, and epoch 7 ran twice. The work repeated is the work since the last
  checkpoint Ray Train had registered. The recording does not show why the
  checkpoint of epoch 7 was registered in one run and not in the other.
- The run used one of its two allowed restarts. `TRAIN finished` printed,
  the job reports `SUCCEEDED`, and the run ended 63 seconds after the kill.

Ray Train expects all workers to write to the same persistent storage. On
more than one node that means cloud storage or a shared filesystem, and
Ray raises an error for checkpoints on the head's local disk ([persistent
storage guide][r-train-storage]). This lab uses one ReadWriteOnce volume, so
every Ray Pod has to run on the node that holds it, and the footprint shows
one worker node at 3.6 GiB. That is enough to prove that a restarted worker
group resumes from its checkpoint. It proves nothing about the loss of a
node, and nothing about shared-storage speed. Use shared storage before you
call a Ray Train run safe from node loss. Chapter [12.21](21-training-that-survives-failure.md)
sets a TrainJob beside this one. The difference is
who restarts what: here Ray Train restarts a worker group inside one Ray
cluster, and a JobSet restarts Jobs.

### 10. A RayService on GCS fault tolerance

This is recording step 14. A RayService runs a Serve application on a Ray
cluster, and its `rayClusterConfig` here carries `gcsFaultToleranceOptions`:
the address of the Redis from step 3 and its password, read from the
`redis-password` Secret with a `secretKeyRef`. `externalStorageNamespace` is
left unset, so each RayCluster of the RayService gets its own, its UID
([Ray's guide][r-svc-ha] says to leave it unset with zero-downtime upgrades).
The Serve application is one deployment that returns the `APP_VERSION` of its
environment:

```python
import os
from ray import serve

@serve.deployment(num_replicas=1, ray_actor_options={"num_cpus": 0.1})
class Hello:
    def __call__(self, request):
        return os.environ.get("APP_VERSION", "v1")

app = Hello.bind()
```

The RayService has no queue label and no autoscaler, so Kueue did not count it.
It deliberately has no `authOptions`, to compare with step 9, so its job API is
open to the group label, as step 6 shows for `elastic`. Step 9 and the Quick
Reference add the token. Everything else follows the baseline. `hello-v1.yaml`
in full:

```yaml
apiVersion: ray.io/v1
kind: RayService
metadata: {name: hello, namespace: p12-23-ray}
spec:
  serveConfigV2: |
    applications:
      - name: hello
        import_path: serve_app:app
        route_prefix: /
  rayClusterConfig:
    rayVersion: "2.61.0"
    gcsFaultToleranceOptions:
      redisAddress: redis.p12-23-redis.svc:6379
      redisPassword: {valueFrom: {secretKeyRef: {name: redis-password, key: password}}}
    headGroupSpec:
      rayStartParams: {num-cpus: "0", object-store-memory: "104857600"}
      template:
        metadata:
          labels: {ml.bookstore/ray: "true"}
        spec:
          automountServiceAccountToken: false
          securityContext: {runAsNonRoot: true, runAsUser: 1000, runAsGroup: 100, seccompProfile: {type: RuntimeDefault}}
          containers:
            - name: ray-head
              image: p12-23-ray-torch:2.61.0
              imagePullPolicy: IfNotPresent
              env: [{name: HOME, value: /tmp}, {name: RAY_USAGE_STATS_ENABLED, value: "0"}, {name: OMP_NUM_THREADS, value: "1"}, {name: RAY_DEDUP_LOGS, value: "0"}, {name: PYTHONPATH, value: /opt/app}, {name: APP_VERSION, value: "v1"}]
              ports: [{containerPort: 6379, name: gcs-server}, {containerPort: 8265, name: dashboard}, {containerPort: 10001, name: client}, {containerPort: 8000, name: serve}]
              securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: [ALL]}}
              resources: {requests: {cpu: 500m, memory: 1Gi}, limits: {memory: 3Gi}}
              volumeMounts: [{name: tmp, mountPath: /tmp}]
          volumes: [{name: tmp, emptyDir: {}}]
    workerGroupSpecs:
      - groupName: workers
        replicas: 1
        minReplicas: 1
        maxReplicas: 1
        rayStartParams: {num-cpus: "1", object-store-memory: "104857600"}
        template:
          metadata:
            labels: {ml.bookstore/ray: "true"}
          spec:
            automountServiceAccountToken: false
            securityContext: {runAsNonRoot: true, runAsUser: 1000, runAsGroup: 100, seccompProfile: {type: RuntimeDefault}}
            containers:
              - name: ray-worker
                image: p12-23-ray-torch:2.61.0
                imagePullPolicy: IfNotPresent
                env: [{name: HOME, value: /tmp}, {name: RAY_USAGE_STATS_ENABLED, value: "0"}, {name: OMP_NUM_THREADS, value: "1"}, {name: RAY_DEDUP_LOGS, value: "0"}, {name: PYTHONPATH, value: /opt/app}, {name: APP_VERSION, value: "v1"}]
                securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: [ALL]}}
                resources: {requests: {cpu: 500m, memory: 768Mi}, limits: {memory: 1536Mi}}
                volumeMounts: [{name: tmp, mountPath: /tmp}]
            volumes: [{name: tmp, emptyDir: {}}]
```

`hello-v2.yaml` differs in one place: `APP_VERSION` is `"v2"` in the head and
in the worker. The script applies `hello-v1.yaml` and waits for the RayService
to be `Ready`:

```bash
kubectl apply -f hello-v1.yaml
```

<!-- gate: output -->
```
rayservice.ray.io/hello created

the RayService was Ready after 38 seconds
```

```bash
kubectl -n p12-23-ray get rayservice,raycluster,pods -o wide --no-headers | awk '{print $1, $2, $3, $4}'
```

<!-- gate: output -->
```
rayservice.ray.io/hello Running 1 
raycluster.ray.io/hello-g4qpn 1 1 1
pod/client 1/1 Running 0
pod/hello-g4qpn-head-pxn47 1/1 Running 0
pod/hello-g4qpn-workers-worker-csmm5 1/1 Running 0
```

The head writes its GCS state to Redis under the prefix `RAY<namespace>@`,
and KubeRay uses the RayCluster's UID as the namespace. The script's `sed`
replaces the UID with `<cluster uid>` so that the keys can be counted:

```bash
kubectl -n p12-23-redis exec deploy/redis -- sh -c 'REDISCLI_AUTH=$REDIS_PASSWORD redis-cli --scan | sed "s/^RAY[0-9a-f-]*@/RAY<cluster uid>@/" | sort | uniq -c'
```

<!-- gate: output -->
```
      1 RAY<cluster uid>@ACTOR
      1 RAY<cluster uid>@ACTOR_TASK_SPEC
      1 RAY<cluster uid>@JOB
      1 RAY<cluster uid>@JobCounter
      1 RAY<cluster uid>@KV
      1 RAY<cluster uid>@NODE
      1 RAY<cluster uid>@WORKERS
```

The script reads the memory of the head and the worker, then creates the
same detached actor as in step 7:

<!-- gate: output -->
```
-- memory of each Pod container, RayService with one worker
hello-g4qpn-head-pxn47/ray-head                                current  1079 MiB  peak  1280 MiB
hello-g4qpn-workers-worker-csmm5/ray-worker                    current   542 MiB  peak   547 MiB
```

`RC1` is the cluster the RayService serves from, and `H` is its head (the
`elastic` cluster is gone by this step):

```bash
RC1=$(kubectl -n p12-23-ray get rayservice hello -o jsonpath="{.status.activeServiceStatus.rayClusterName}")
H=$(kubectl -n p12-23-ray get pod -l ray.io/cluster=$RC1,ray.io/node-type=head -o jsonpath="{.items[0].metadata.name}")
kubectl -n p12-23-ray exec $H -c ray-head -- python /opt/app/actor_demo.py create
```

<!-- gate: output -->
```
alive Ray nodes: 2
counter created, counts: [1, 2, 3]
```

Then it deletes the head Pod, a deliberate step, while a request loop in the
`client` Pod keeps calling the Serve Service about nine times a second (733
requests in 80 s):

<!-- gate: output -->
```
-- deleting the head Pod hello-g4qpn-head-pxn47 (deliberate); the request loop keeps running
a new head Pod was ready after 44 seconds
```

```bash
kubectl -n p12-23-ray get pods -l ray.io/cluster=$RC1 --no-headers | awk '{print $1, $2, $3, $4}'
```

<!-- gate: output -->
```
hello-g4qpn-head-m4sd4 1/1 Running 0
hello-g4qpn-workers-worker-csmm5 1/1 Running 0
```

`H2` is the same head lookup, made after the delete:

```bash
H2=$(kubectl -n p12-23-ray get pod -l ray.io/cluster=$RC1,ray.io/node-type=head -o jsonpath="{.items[0].metadata.name}")
kubectl -n p12-23-ray exec $H2 -c ray-head -- python /opt/app/actor_demo.py look
```

<!-- gate: output -->
```
alive Ray nodes: 2
counter still there, next count: 4

check: the actor survived the head with GCS fault tolerance: ok
```

This is the opposite of step 7. The new head was ready after 44 seconds, the
named actor was found again, and its count continued at 4. What GCS fault
tolerance kept is the actor's registration: the actor's process stayed alive
on the worker, and its state with it ([Ray's guide][r-gcs-ft] says actor state
is not persisted). The request loop summary, which counts answers by kind,
lists v1 and no `ERR` line:

<!-- gate: output -->
```
answer v1     733 requests, first at +0s, last at +80s
# The request loop's log is cut here: a fresh loop for the upgrade.
```

Then the config change. The script changes `APP_VERSION` from `v1` to `v2` in
the Pod template, which is a change to `rayClusterConfig`, so KubeRay builds
a second RayCluster and does not edit the running one:

```bash
kubectl apply -f hello-v2.yaml
```

<!-- gate: output -->
```
rayservice.ray.io/hello configured
```

<!-- gate: output -->
```
a second RayCluster exists after 6 seconds
```

The status names the active and the pending cluster:

```bash
kubectl -n p12-23-ray get rayservice hello -o jsonpath='active={.status.activeServiceStatus.rayClusterName} pending={.status.pendingServiceStatus.rayClusterName}{"\n"}'
```

<!-- gate: output -->
```
active=hello-g4qpn pending=hello-wd8bq
```

At that point two RayClusters stand, each with a head and a worker, and the
three node containers read 4.3 GiB together. Only the Ray Train snapshot
of step 9, at 5.6 GiB, was higher:

<!-- gate: output -->
```
-- footprint: RayService during the upgrade: two RayClusters, each with a head and a worker
p12-23-ray-control-plane  1.597GiB / 15.61GiB  cpu 31.10%
p12-23-ray-worker  1.602GiB / 15.61GiB  cpu 25.03%
p12-23-ray-worker2  1.073GiB / 15.61GiB  cpu 21.81%
psi some avg10=0.00 avg60=0.00 avg300=0.00 total=735186
```

The switch is done and the old cluster is gone after 144 seconds. The loop
sends one request about every 0.1 s with a client timeout of 2 s, and counts
what comes back. In this recording 361 answers said `v1`, then 1,047 said
`v2`, with no failed request. The last `v1` and the first `v2` both came at
+40 s, so the recording shows no gap at the switch:

<!-- gate: output -->
```
the switch was done and the old cluster gone after 144 seconds
answer v1     361 requests, first at +0s, last at +40s
answer v2    1047 requests, first at +40s, last at +155s
```

That is the zero downtime upgrade that Ray documents for a RayService, and
this recording is the exception. Four of the five recordings of this script
saw one failed request at the switch, at about +33 s, with no answer for 2 to
3 s (runner [run 50859527412][run-prev] is the one committed earlier). This
recording, the fifth, saw none, and none of them shows why. Read the upgrade
as one that can cost a request, and set client timeouts and retries for it.

```bash
kubectl -n p12-23-ray get raycluster --no-headers | awk '{print $1, $2}'
```

<!-- gate: output -->
```
hello-wd8bq 1

check: traffic moved to v2: ok
```

The last part is Redis. The script deletes the RayService and waits 30
seconds. KubeRay deletes a RayCluster's keys with a cleanup Job, and since
v1.1.0 that cleanup is best effort ([GCS fault tolerance][r-gcs-ft]). No Job
is left in the namespace and the database holds no keys:

```bash
kubectl -n p12-23-ray get jobs --no-headers | awk '{print $1, $2}'
```

<!-- gate: output -->
```
No resources found in p12-23-ray namespace.
```

```bash
kubectl -n p12-23-redis exec deploy/redis -- sh -c 'REDISCLI_AUTH=$REDIS_PASSWORD redis-cli dbsize'
```

<!-- gate: output -->
```
0
```

### 11. The footprint

This is recording step 15. The table collects the cgroup readings of steps
4, 9 and 10, in MiB, beside what each container asks for.

| Container | CPU request | Memory request | Memory limit | Current | Peak |
|---|---|---|---|---|---|
| elastic head, `ray-head` | 500m | 1Gi | 3Gi | 720 | 836 |
| elastic head, `autoscaler` | 100m | 192Mi | 384Mi | 134 | 244 |
| elastic worker | 500m | 768Mi | 1536Mi | 304 | 308 |
| Ray Train head | 500m | 1Gi | 3Gi | 1,819 | 1,822 |
| Ray Train workers | 500m | 768Mi | 1536Mi | 750 and 630 | 754 and 634 |
| Ray Train submitter | 50m | 192Mi | 384Mi | not captured | not captured |
| RayService head | 500m | 1Gi | 3Gi | 1,079 | 1,280 |
| RayService worker | 500m | 768Mi | 1536Mi | 542 | 547 |

The three node containers read 2.5 GiB when the script ended, with the
cluster idle, and the script reported no failed check:

<!-- gate: output -->
```
-- footprint: end of the run
p12-23-ray-control-plane  1.552GiB / 15.61GiB  cpu 99.60%
p12-23-ray-worker  524.3MiB / 15.61GiB  cpu 2.58%
p12-23-ray-worker2  470.2MiB / 15.61GiB  cpu 2.82%
psi some avg10=0.00 avg60=0.00 avg300=0.00 total=762516

checks failed: 0
done
```

The head is the large Pod in every run: 720 MiB idle, 1,079 MiB in the
RayService, 1,819 MiB while Ray Train ran. The recording does not
break the head's memory down by process, so the figures show how big it
gets and not why. The three Pods of the Train step peaked at 3,210 MiB
together (1,822 + 754 + 634), and the two RayClusters of the upgrade held two
heads and two workers at once.

Size from the peak column and not from the request. The Train head asks for
1Gi, peaked at 1,822 MiB and is limited to 3Gi, so it is a Burstable Pod
([01.03][c0103]). The first limit of 2Gi left a margin of 226 MiB over that
peak, which is why the lab uses 3Gi. Set your own limits from your own
measurements, with a margin. The lab also sets `object-store-memory` to
104857600 bytes (100 MiB) on the head and on each worker, and these peaks were
measured with it. `object-store-memory` of 100 MiB is a lab setting to keep
Pods small; it caps what tasks can share through the object store. Size it for
your data and give `/dev/shm` an `emptyDir` with `medium: Memory` when you do
(not run here). On a small machine, lower the worker count first, and budget
for two clusters during a RayService upgrade, not for one.

## Cited, not run

The lab runs every Ray Pod on CPU, from `rayproject/ray:2.61.0-py312-cpu`,
on one runner and one kind cluster. The items below are claims this chapter
makes from upstream documentation or source. None of them ran, and each
names the page to check first.

- **Ray Serve on GPUs and Ray Serve LLM.** The engine table of [12.19][c19]
  cites them for Ray 2.61.0 ([Serve LLM][r-serve-llm]). Anything else that
  needs a GPU is outside this chapter too.
- **The Ray autoscaler against a cloud node provider.** The lab runs only the
  in-tree KubeRay autoscaler ([autoscaling guide][r-autoscaling]).
- **Token checks through Kubernetes RBAC.** `authOptions.enableK8sTokenAuth`,
  from Ray 2.55.0 ([guide][r-auth-rbac]).
- **TLS and mTLS between Ray components.** The `RayClusterMTLS` gate is alpha
  and off in v1.8.0, and so is KubeRay's own NetworkPolicy gate,
  `RayClusterNetworkPolicy` ([features][kr-features], [mTLS guide][r-mtls]).
- **Incremental RayService upgrades.** `NewClusterWithIncrementalUpgrade`
  needs a Gateway API controller, and the lab installed none
  ([guide][r-incremental]).
- **GCS fault tolerance with the embedded RocksDB backend (alpha) and with a
  persistent, replicated Redis.** The lab's Redis is one Pod with no
  persistence ([RocksDB][r-rocksdb-ft], [persistent Redis][r-persistent-ft]).
- **Ray Train on real shared storage, node loss and just-in-time checkpoints
  on preemption.** The lab killed a worker Pod, which is not the loss of a
  node, and used one volume on one node. Ray documents `get_preemption_info`
  and the drain deadline `RAY_GRACEFUL_SHUTDOWN_DRAIN_TIMEOUT_S` (30 s by
  default, with `terminationGracePeriodSeconds` set higher)
  ([persistent storage][r-train-storage], [fault tolerance][r-train-ft]).
- **`scaleStrategy.scaleGate` with more than one worker group.** The lab has
  one group ([release notes][kuberay]).
- **`spec.idleTerminationOptions`, and a RayService under Kueue.** The lab's
  clusters were deleted by the script, and its RayService carried no queue
  label ([release notes][kuberay], [Kueue's RayService guide][k-rayservice]).
  That includes the guide's limit that an elastic RayService under Kueue
  cannot use the `NewCluster` upgrade, and how Kueue counts a non-elastic
  RayService during one.
- **RayJob `HTTPMode` and sidecar submission, `RayCronJob` (alpha), and the
  Volcano and Workload-Aware Scheduling integrations.** The lab uses the
  default `K8sJobMode` ([release notes][kuberay]).
- **Ray History Server, node event forwarding and node label delivery.** The
  History Server is beta in the release notes, behind the alpha
  `RayClusterHistoryServer` gate, off by default. The other two sit behind
  gates that are off in the recording. All three are outside this chapter
  ([release notes][kuberay]).

## How it works under the hood

KubeRay is a set of controllers that turn three custom resources into Pods,
Services and Jobs.

**The RayCluster.** The operator creates one head Pod and the worker Pods of
each entry in `workerGroupSpecs`, and a Service in front of the head. The
lab script reaches the head through `elastic-head-svc` for the dashboard and
job API and Serve through `hello-serve-svc`. The recording does not list the
Services. The operator keeps the Pods matched to the spec.

**The autoscaler.** With `enableInTreeAutoscaling: true`, the head Pod gets
an autoscaler sidecar. The head container aggregates the workload's resource
requirements and passes them to the sidecar, which asks for a worker by
incrementing the `replicas` field of the RayCluster
([guide][r-autoscaling]). The sidecar calls the Kubernetes API, which is why
the head of an autoscaling cluster is the one Pod that mounts a token, and
KubeRay's controller has reconcilers for a ServiceAccount, Role and
RoleBinding of its own for it ([source][kr-controller]). On workers the
autoscaler needs `restartPolicy: Never`, which KubeRay sets itself when v2 is
on.

**The RayJob.** With the default `K8sJobMode` KubeRay creates a Kubernetes
Job for the submitter, whose container is `ray-job-submitter`, and the
RayCluster that runs the job. With `shutdownAfterJobFinishes: true` the
cluster is removed when the job ends. A suspended RayJob has its cluster and
submitter Job deleted, and an unsuspended one starts again
([source][kr-rayjob-ctl]).

**The RayService.** A RayService holds an active and a pending RayCluster.
Changing `spec.serveConfigV2` re-applies the Serve config in place. Changing
`spec.rayClusterConfig` creates the pending cluster, and when it is ready the
Serve Service moves to it and the old cluster is deleted. That is the
zero downtime upgrade of step 10. It is designed to avoid downtime, and the
lab saw no failed request in one of five runs. The fields the
autoscaler owns do not start one.

**Kueue.** Kueue wraps each Ray object in a Workload. The head and each
worker group are one PodSet each, and a RayJob adds `submitter`, up to 18 in
all. Kueue sets `spec.suspend` on the object, and the object starts when
quota is granted. A scale-up of an elastic RayCluster becomes a new Workload
slice that replaces the old one once admitted, and a scale-down is recorded
in the existing Workload ([elastic workloads][k-elastic]). Pods of an
unadmitted Workload carry a scheduling gate, which is what step 5 shows.

**GCS keys in Redis.** With fault tolerance on, Ray keeps its tables in Redis
under `RAY<namespace>@`, one hash per table. Step 10 lists `@ACTOR`, `@JOB`,
`@KV`, `@NODE` and the rest. The namespace defaults to the RayCluster UID, so
two clusters sharing a Redis do not overwrite each other. Deleting the
RayCluster starts a Job that removes its keys ([guide][r-gcs-ft]).

**The reconnect timeouts.** With fault tolerance on, KubeRay sets
`RAY_gcs_rpc_server_reconnect_timeout_s` to 600 on workers. The head keeps
the default of 60. A worker that loses the GCS keeps trying for ten minutes,
so it is still attached when a new head comes back ([guide][r-gcs-ft]).

**The token.** With `authOptions.mode: token` and no `secretName`, KubeRay
creates a Secret whose key is `auth_token` and sets `RAY_AUTH_MODE` and
`RAY_AUTH_TOKEN` on every Ray container and on the RayJob submitter
([guide][r-auth]). A client without the token gets a 401.

## Production notes

> **In production:** Scope the operator. The default install's ClusterRole
> can create, delete, get, list, update and watch Secrets in every namespace.
> Use `singleNamespaceInstall` and a `watchNamespace` list, one operator per
> set of team namespaces. If a cluster-wide role has to stay, record it as an
> exception with a reason and an expiry ([chart values][kr-values]).

> **In production:** Pin Ray and KubeRay together. KubeRay's own samples in
> the v1.8.0 tree still use Ray 2.52.0 and 2.53.0, and the lab pairs KubeRay
> 1.8.0 with Ray 2.61.0, which the release notes name. Ray 2.61 turns token
> authentication on and KubeRay 1.8.0 turns it off unless `authOptions` asks,
> so an upgrade changes nothing about the open API until you set it
> ([release notes][kuberay]).

> **In production:** Put the quota above the largest placement group. A
> placement group only places among nodes that exist. If you put an elastic
> RayService under a queue label, set `upgradeStrategy.type: None` or update
> it in place: Kueue's workload slices track one active cluster, so a
> `NewCluster` upgrade leaves the new cluster's Pods gated ([Kueue's
> RayService guide][k-rayservice]). Keep Ray's numbers and Kueue's equal: the
> lab tells Ray `num-cpus: "1"` for a worker whose Pod requests 500m, so Ray
> sees twice the CPU that Kueue counts. Make the two match in a cluster you
> keep.

> **In production:** Give Redis high availability and persistence. The lab's
> Redis is one Pod with no persistence, so if it restarts the GCS state is
> gone. Ray's guide says fault tolerance needs a high-availability Redis,
> either a single-shard Redis Cluster or Sentinel ([guide][r-gcs-ft]).

> **In production:** Put TLS or a closed network around the token. It does not
> encrypt traffic, and anyone on the path can read it from a request
> ([token guide][r-token]).

> **In production:** Set `shutdownAfterJobFinishes: true` and an
> `activeDeadlineSeconds` on every RayJob. Kueue requires the first, because
> it holds quota for the life of the cluster. When the deadline passes
> KubeRay marks the RayJob `Failed` with the reason `DeadlineExceeded`, and
> the cluster is deleted only if `shutdownAfterJobFinishes` is set
> ([source][kr-rayjob-ctl]). The lab never reached its deadline of 1500 s.

> **In production:** Plan for image size. The Ray image is 861 MiB of
> compressed layers for amd64, and the lab's built image took 4,331 MiB
> unpacked in one worker's store. A node that has not got the image pulls and
> unpacks it first, so pre-pull it on the nodes a scale-up or an upgrade will
> use.

> **In production:** Do not use Ray where a Job does the work. Ray adds a
> head, a GCS, a scheduler and an autoscaler to run. For workloads other than
> Serve, Ray's guide says GCS fault tolerance "isn't recommended and the
> compatibility isn't guaranteed" ([guide][r-gcs-ft]). A batch job with one
> container and no Ray library needs none of it.

The Pods Ray starts are still workloads. The baseline in [01.01][c0101], the
admission rules of [05.02][c0502] and the policies of [02.06][c0206] apply to
them.

## Quick Reference

Secure forms only. The commands run in a namespace labelled `restricted`, and
every manifest carries the baseline from [05.02][c0502]. `H` holds the head
Pod's name, and the namespace and queue names are the lab's.

### Commands

```bash
# The objects, and what Kueue made of them
kubectl -n p12-23-ray get rayjob,raycluster,rayservice,pods
kubectl -n p12-23-ray get workload -o custom-columns=NAME:.metadata.name,QUEUE:.spec.queueName,ADMITTED:'.status.conditions[?(@.type=="Admitted")].status'

# Why a Workload waits: the QuotaReserved message says what is short
kubectl -n p12-23-ray describe workload NAME | tail -20

# What the head sees: nodes, usage, pending demand
H=$(kubectl -n p12-23-ray get pod -l ray.io/cluster=CLUSTER,ray.io/node-type=head -o jsonpath='{.items[0].metadata.name}')
kubectl -n p12-23-ray exec $H -c ray-head -- ray status

# A worker held by the quota shows SchedulingGated
kubectl -n p12-23-ray get pods -l ray.io/cluster=CLUSTER,ray.io/node-type=worker --no-headers | awk '{print $1, $2, $3}'

# Who preempted a Workload
kubectl -n p12-23-ray get events --field-selector reason=Preempted -o custom-columns=REASON:.reason,MESSAGE:.message --no-headers
```

### Install the operator in one namespace

Read what the chart grants first, then install it scoped. With these values
the chart renders two Roles and two RoleBindings and no ClusterRole, and the
CRDs stay cluster scoped.

```bash
helm template kuberay-operator kuberay-operator-1.8.0.tgz -n p12-23-kuberay --set singleNamespaceInstall=true --set 'watchNamespace={p12-23-ray}' | grep -E '^kind: (ClusterRole|ClusterRoleBinding|Role|RoleBinding)$' | sort | uniq -c
helm upgrade --install kuberay-operator kuberay-operator-1.8.0.tgz -n p12-23-kuberay \
  --set singleNamespaceInstall=true --set 'watchNamespace={p12-23-ray}'
```

Check the chart against its SHA-256 before the install, as step 1 does, and
pin the operator image by digest in a values file, as step 2 does.

### RayJob skeleton

This is `train.yaml` of step 9 cut down to the fields that matter: the queue
label, `shutdownAfterJobFinishes`, a deadline, a token, the group label that
the NetworkPolicy of step 3 selects, and the baseline on the submitter, the
head and the worker. It was not applied as written, and the recorded manifest
was. The plain Ray image has none of the lab's drivers, so the entrypoint
only prints the cluster's resources: replace it with your own.

```yaml
apiVersion: ray.io/v1
kind: RayJob
metadata:
  name: demo
  namespace: p12-23-ray
  labels: {kueue.x-k8s.io/queue-name: ray}
spec:
  entrypoint: "python -c 'import ray; ray.init(); print(ray.cluster_resources())'"
  shutdownAfterJobFinishes: true # Kueue requires it
  activeDeadlineSeconds: 900
  submitterPodTemplate:
    metadata:
      labels: {ml.bookstore/ray: "true"}
    spec:
      restartPolicy: Never
      automountServiceAccountToken: false
      securityContext: {runAsNonRoot: true, runAsUser: 1000, runAsGroup: 100, seccompProfile: {type: RuntimeDefault}}
      containers:
        - name: ray-job-submitter # the name KubeRay expects
          image: rayproject/ray:2.61.0-py312-cpu@sha256:2d7576fad6cb1db61300f523ea0aed4c4027530e24d9ca5982cc3e78b18bbd4b
          env: [{name: HOME, value: /tmp}, {name: RAY_USAGE_STATS_ENABLED, value: "0"}]
          securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: [ALL]}}
          resources: {requests: {cpu: 50m, memory: 192Mi}, limits: {memory: 384Mi}}
          volumeMounts: [{name: tmp, mountPath: /tmp}]
      volumes: [{name: tmp, emptyDir: {}}]
  rayClusterSpec:
    rayVersion: "2.61.0"
    authOptions: {mode: token} # KubeRay creates the token Secret
    headGroupSpec:
      rayStartParams: {num-cpus: "0"}
      template:
        metadata:
          labels: {ml.bookstore/ray: "true"}
        spec:
          automountServiceAccountToken: false
          securityContext: {runAsNonRoot: true, runAsUser: 1000, runAsGroup: 100, seccompProfile: {type: RuntimeDefault}}
          containers:
            - name: ray-head
              image: rayproject/ray:2.61.0-py312-cpu@sha256:2d7576fad6cb1db61300f523ea0aed4c4027530e24d9ca5982cc3e78b18bbd4b
              env: [{name: HOME, value: /tmp}, {name: RAY_USAGE_STATS_ENABLED, value: "0"}]
              securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: [ALL]}}
              resources: {requests: {cpu: 500m, memory: 1Gi}, limits: {memory: 3Gi}}
              volumeMounts: [{name: tmp, mountPath: /tmp}]
          volumes: [{name: tmp, emptyDir: {}}]
    workerGroupSpecs:
      - groupName: workers
        replicas: 1
        minReplicas: 1
        maxReplicas: 1
        rayStartParams: {num-cpus: "1"}
        template:
          metadata:
            labels: {ml.bookstore/ray: "true"}
          spec:
            automountServiceAccountToken: false
            securityContext: {runAsNonRoot: true, runAsUser: 1000, runAsGroup: 100, seccompProfile: {type: RuntimeDefault}}
            containers:
              - name: ray-worker
                image: rayproject/ray:2.61.0-py312-cpu@sha256:2d7576fad6cb1db61300f523ea0aed4c4027530e24d9ca5982cc3e78b18bbd4b
                env: [{name: HOME, value: /tmp}, {name: RAY_USAGE_STATS_ENABLED, value: "0"}]
                securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: [ALL]}}
                resources: {requests: {cpu: 500m, memory: 768Mi}, limits: {memory: 1536Mi}}
                volumeMounts: [{name: tmp, mountPath: /tmp}]
            volumes: [{name: tmp, emptyDir: {}}]
```

### RayService: the fields that matter

`hello-v1.yaml` in step 10 is the complete RayService. These are the parts to
change, as fragments:

```yaml
spec:
  serveConfigV2: |            # a change here is applied in place
    applications:
      - name: hello
        import_path: serve_app:app
        route_prefix: /
  rayClusterConfig:           # a change here builds a new RayCluster
    rayVersion: "2.61.0"
    authOptions: {mode: token}
    gcsFaultToleranceOptions:
      redisAddress: redis.p12-23-redis.svc:6379
      redisPassword: {valueFrom: {secretKeyRef: {name: redis-password, key: password}}}
```

Leave `externalStorageNamespace` unset, so each RayCluster gets its UID. The
`authOptions` line in this fragment was not run on a RayService: the
recorded RayService of step 10 has none. Step 9 ran it on a RayJob's cluster.

### Checklist

- The namespace carries `pod-security.kubernetes.io/enforce: restricted`
  before anything is installed in it, and default-deny policies cover it.
- The chart is checked against its SHA-256, the operator and Ray images are
  pinned by digest, and the operator is installed with
  `singleNamespaceInstall` and `watchNamespace`.
- Every RayJob and RayCluster carries a queue label, and every RayJob sets
  `shutdownAfterJobFinishes: true` and a deadline. Give a RayService a queue
  label only after you have read Kueue's limit on its upgrade strategy.
- Every RayCluster sets `authOptions.mode: token`, no Pod sets
  `RAY_AUTH_MODE` to `disabled`, and no Service of type LoadBalancer fronts
  the head.
- The submitter, head, workers and sidecar carry the baseline. Only the head
  of an autoscaling cluster mounts a token.
- A NetworkPolicy lets in only the group, the operator on 8265 and clients on
  8000, and only the Ray group reaches Redis.
- The Redis password comes from a Secret through `valueFrom`.
- The quota covers the head, the workers, the sidecar and the submitter, and
  the largest placement group.
- Ray Train checkpoints go to storage that every worker can write, and that
  survives the node.

## Test your understanding

1. The ClusterQueue of the lab holds 1700m of CPU, and the Workload of a
   third worker reports "400m more needed". Add up what the cluster reserves,
   and say why the autoscaler sidecar and the submitter count against quota.

    <details><summary>Show answer</summary>

    One worker reserves 1100m: the head's 500m, the sidecar's 100m and the
    worker's 500m, and the lab's ClusterQueue read `cpu=1100m` for that
    state. Two workers reserve 1600m. A third adds 500m, which makes 2100m,
    and 400m of that is over 1700m, which is the message the Workload shows.
    Kueue adds up the requests of every container in a Pod, so the sidecar
    in the head Pod counts. A RayJob adds a `submitter` PodSet, and the
    lab's Workload listed the PodSets `head`, `workers` and `submitter`. The
    submitter asks for 50m. Count every PodSet before you size a queue.

    </details>

2. A worker Pod shows `0/1 SchedulingGated`. What is it waiting for, and what
   does the recording show happened to it once the demand had gone?

    <details><summary>Show answer</summary>

    It waits for Kueue: the Workload slice that holds the Pod is not admitted,
    and the scheduling gate that Kueue put on the Pod stays until it is.
    Nothing runs there. After the demand went, the recording shows the
    cluster back at one worker, with the two workers that had run gone and the
    Pod that had been gated now `Running`. `idleTimeoutSeconds` (30 s)
    removes idle workers, and `RAY_AUTOSCALER_PENDING_NODE_IDLE_TIMEOUT_S`
    (60 s, Ray 2.60.0 and autoscaler v2) is the setting meant to remove a
    pending one. The recording does not show that timeout acting.

    </details>

3. In the lab, two 1-CPU bundles went to `PACK` and to `STRICT_PACK`, and
   three went to `STRICT_SPREAD`, all on nodes of one CPU. Which placed, which
   stayed pending, and why did `STRICT_SPREAD` wait under the quota?

    <details><summary>Show answer</summary>

    `PACK` is a preference. The autoscaler added a worker and the two bundles
    were placed on two nodes, so `PACK` spread them. `STRICT_PACK` needs both
    bundles on one node, and no node has two CPUs, so the group stayed
    `PENDING` with no node placed. `STRICT_SPREAD` needs three nodes. The
    quota held the head and two workers, so the third worker stayed gated and
    the group stayed `PENDING` for the 60 s the lab waited.

    </details>

4. Kueue preempts `low-a` for a higher-priority RayJob. What does `low-a` keep
   from its first run, and why?

    <details><summary>Show answer</summary>

    Nothing that lived in its Pods. Kueue set `spec.suspend` to true and the
    RayJob reported `Suspended`. KubeRay's controller deletes the RayCluster
    and the submitter Job of a suspended RayJob and starts afresh when it is
    unsuspended. The recording shows `low-a` `RUNNING` again and does not show
    how far it had got. Anything it must keep has to live on storage that
    survives the node, such as object storage or a replicated volume. Step 9's
    single ReadWriteOnce claim is not that: it shows only the resume mechanism.

    </details>

5. A Ray Train run loses a worker after rank 0 printed epoch 7. One run
   restarts at `start_epoch=8` and another at `start_epoch=7`. Why do they
   differ, and what decides how much work is repeated?

    <details><summary>Show answer</summary>

    `start_epoch` is one past the last checkpoint Ray Train had registered
    when the worker died. The recording restarted at `start_epoch=8`, so the
    checkpoint after epoch 7 was registered and nothing was repeated. The
    earlier recording restarted at `start_epoch=7`: the checkpoint after
    epoch 6 was the last one registered, so epoch 7, which rank 0 had already
    printed, ran again. The work repeated is the work since the last
    registered checkpoint. Checkpoint more often to repeat less.
    `FailureConfig(max_failures=N)` only sets how many restarts are allowed.

    </details>

6. GCS fault tolerance is on, and the head Pod is killed while an actor holds
   a counter. What does the new head keep, and what does it not keep? Which
   part of this lives in Redis?

    <details><summary>Show answer</summary>

    It keeps the actor's registration, because the GCS tables are in Redis, so
    the named actor was found again. It does not keep the actor's state. The
    counter went on at 4 because the actor's process was still alive on a
    worker. If that worker had died, the count would have been lost. Whether
    Redis itself keeps the keys across a restart is a Redis setting, and the
    lab's Redis has none: a restart empties it.

    </details>

7. Security: KubeRay 1.8.0 with Ray 2.61.0 and no `authOptions` on the
   RayCluster. Is the job API protected, and by what? Can a Pod in another
   namespace submit a job? Can a Pod that carries the group label?

    <details><summary>Show answer</summary>

    It is not protected by a token: with `authOptions` unset, KubeRay 1.8.0
    sets `RAY_AUTH_MODE=disabled` on the Ray containers, so the job API takes
    requests with no credential. A Pod in another namespace got no answer,
    because the policies drop the connection. A Pod that carries the group
    label got HTTP 200 and submitted a job. So the NetworkPolicy by group label
    is the only control, and it is only as strong as who may create Pods with
    that label. Set `authOptions.mode: token`, which the lab showed returns
    `401 Unauthorized` without the token. The token does not encrypt traffic,
    so keep the NetworkPolicy too. The remote code execution through this API
    is [CVE-2023-48022][nvd], which the vendor disputes.

    </details>

8. Security: the default KubeRay install grants the operator a ClusterRole
   that reads Secrets in every namespace. What does the scoped install change,
   and what does it leave in place?

    <details><summary>Show answer</summary>

    The default chart renders seven ClusterRoles, a ClusterRoleBinding, a Role
    and a RoleBinding, and the Secret verbs (`create`, `delete`, `get`,
    `list`, `update`, `watch`) sit in a ClusterRole, so they apply in every
    namespace. The scoped install renders two Roles and two RoleBindings, and
    the operator starts with `--watch-namespace p12-23-ray`. The CRDs stay
    cluster scoped. The recording does not print the Secret verbs of the
    scoped Role, so render it from `templates/multiple_namespaces_role.yaml`
    (the command is in the section on the operator's RBAC) and read them before
    you rely on it. The same six verbs appear there, only in the watched
    namespace.

    </details>

### Answers

Each answer is in the fold-out under its question.

## Further reading

- Philipp Moritz, Robert Nishihara, Stephanie Wang, Alexey Tumanov, Richard
  Liaw, Eric Liang, Melih Elibol, Zongheng Yang, William Paul, Michael I.
  Jordan and Ion Stoica, "Ray: A Distributed Framework for Emerging AI
  Applications", OSDI 2018. It introduces the task and actor model, and the
  global control store that this chapter's head Pod holds. [USENIX][moritz]
  and [arXiv 1712.05889][arxiv].
- The [KubeRay v1.8.0 release notes][kuberay]: the Ray 2.61 token change,
  `scaleGate`, `idleTerminationOptions` and the HTTPMode change.
- [KubeRay getting started][kr-start] and the [KubeRay API reference][kr-api]
  on docs.ray.io.
- Kueue at v0.21.1: [running RayJobs][k-rayjob], [running
  RayClusters][k-raycluster] and [running RayServices][k-rayservice].
- [Ray token authentication][r-token], for the job API and the dashboard.
- [Ray Train fault tolerance][r-train-ft], for `FailureConfig` and checkpoint
  restore.
- [GCS fault tolerance on KubeRay][r-gcs-ft], for what the Redis keys hold and
  what they lose.

[c03]: 03-batch-and-gang-scheduling.md
[c04]: 04-distributed-training.md
[c04rj]: 04-distributed-training.md#5-the-same-training-as-a-rayjob-not-run
[c16]: 16-sharing-a-gpu-fleet.md
[c19]: 19-planning-an-llm-serving-fleet.md#engine-table
[c1212]: 12-gpu-fleet-operations.md
[c0101]: ../01-core-workloads/01-pods.md#baseline
[c0103]: ../01-core-workloads/03-resources-and-qos.md
[c0206]: ../02-networking/06-network-policies.md
[c0502]: ../05-security/02-pod-security.md
[kuberay]: https://github.com/ray-project/kuberay/releases/tag/v1.8.0
[ray]: https://github.com/ray-project/ray/releases/tag/ray-2.61.0
[kueue]: https://github.com/kubernetes-sigs/kueue/releases/tag/v0.21.1
[nvd]: https://nvd.nist.gov/vuln/detail/CVE-2023-48022
[kr-controller]: https://github.com/ray-project/kuberay/blob/v1.8.0/ray-operator/controllers/ray/raycluster_controller.go
[kr-rayjob-ctl]: https://github.com/ray-project/kuberay/blob/v1.8.0/ray-operator/controllers/ray/rayjob_controller.go
[kr-features]: https://github.com/ray-project/kuberay/blob/v1.8.0/ray-operator/pkg/features/features.go
[kr-values]: https://github.com/ray-project/kuberay/blob/v1.8.0/helm-chart/kuberay-operator/values.yaml
[kr-chart]: https://github.com/ray-project/kuberay-helm/releases/download/kuberay-operator-1.8.0/kuberay-operator-1.8.0.tgz
[r-token]: https://github.com/ray-project/ray/blob/ray-2.61.0/doc/source/ray-security/token-auth.md
[r-auth]: https://github.com/ray-project/ray/blob/ray-2.61.0/doc/source/kuberay/user-guides/auth.md
[r-auth-rbac]: https://github.com/ray-project/ray/blob/ray-2.61.0/doc/source/kuberay/user-guides/auth-rbac.md
[r-gcs-ft]: https://github.com/ray-project/ray/blob/ray-2.61.0/doc/source/kuberay/user-guides/gcs-ft.md
[r-svc-ha]: https://github.com/ray-project/ray/blob/ray-2.61.0/doc/source/kuberay/user-guides/rayservice-high-availability.md
[r-pg]: https://github.com/ray-project/ray/blob/ray-2.61.0/doc/source/core/scheduling/placement-group.md
[r-autoscaling]: https://github.com/ray-project/ray/blob/ray-2.61.0/doc/source/kuberay/user-guides/configuring-autoscaling.md
[r-serve-llm]: https://github.com/ray-project/ray/blob/ray-2.61.0/doc/source/serve/llm/index.md
[r-mtls]: https://github.com/ray-project/ray/blob/ray-2.61.0/doc/source/kuberay/user-guides/mtls.md
[r-incremental]: https://github.com/ray-project/ray/blob/ray-2.61.0/doc/source/kuberay/user-guides/rayservice-incremental-upgrade.md
[r-rocksdb-ft]: https://github.com/ray-project/ray/blob/ray-2.61.0/doc/source/kuberay/user-guides/gcs-rocksdb-ft.md
[r-persistent-ft]: https://github.com/ray-project/ray/blob/ray-2.61.0/doc/source/kuberay/user-guides/gcs-persistent-ft.md
[r-train-storage]: https://github.com/ray-project/ray/blob/ray-2.61.0/doc/source/train/user-guides/persistent-storage.md
[r-train-ft]: https://github.com/ray-project/ray/blob/ray-2.61.0/doc/source/train/user-guides/fault-tolerance.md
[k-config]: https://github.com/kubernetes-sigs/kueue/blob/v0.21.1/config/components/manager/controller_manager_config.yaml
[k-rayjob]: https://github.com/kubernetes-sigs/kueue/blob/v0.21.1/site/content/en/docs/tasks/run/rayjobs.md
[k-raycluster]: https://github.com/kubernetes-sigs/kueue/blob/v0.21.1/site/content/en/docs/tasks/run/rayclusters.md
[k-rayservice]: https://github.com/kubernetes-sigs/kueue/blob/v0.21.1/site/content/en/docs/tasks/run/rayservices.md
[k-elastic]: https://github.com/kubernetes-sigs/kueue/blob/v0.21.1/site/content/en/docs/concepts/elastic_workload.md
[run-url]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/50902039768
[run-prev]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/50859527412
[moritz]: https://www.usenix.org/conference/osdi18/presentation/moritz
[arxiv]: https://arxiv.org/abs/1712.05889
[kr-start]: https://docs.ray.io/en/latest/cluster/kubernetes/getting-started.html
[kr-api]: https://docs.ray.io/en/latest/cluster/kubernetes/references/api.html
