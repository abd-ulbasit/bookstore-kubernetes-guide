# 04: Configuring the scheduler and testing scale with fake nodes

> Write a second scheduler profile and read why it placed each Pod where it
> did. Then test scheduler and autoscaler changes on fake nodes that have no
> machine behind them, and learn where that kind of test stops being true.

**Estimated time:** ~40 min read · ~20 min hands-on (the lab script types
the commands; the recorded job took about 13 minutes)

**Prerequisites:**

- [Part 04 ch.01](01-scheduler-and-nodes.md): the scheduling cycle and its
  queue
- [Part 04 ch.02](02-affinity-taints-topology.md): taints, tolerations and
  topology spread
- [Part 04 ch.03](03-priority-and-preemption.md): priority and preemption
- [Part 05 ch.02](../05-security/02-pod-security.md): the Pod Security levels

**You'll know after this:**

- write a two-profile KubeSchedulerConfiguration and send one Pod to each
  profile with `spec.schedulerName`
- read a placement from the scheduler log, and the score each plugin gave
- triage a Pending Pod from its event and the scheduler's metrics
- run KWOK fake nodes at scale, and say what they cannot prove
- run the descheduler as a Job with an eviction policy you can defend
- run Karpenter's KWOK provider, and watch it make nodes for Pending
  Pods, stop at a NodePool limit, consolidate, and wait on a budget

<!-- tags: scheduler, kwok, descheduler, karpenter, scale-testing, security -->

## Why this exists

A scheduler change is only safe once you have seen it place Pods. An
autoscaler change is only safe once you have seen it add and remove nodes.
Both need many nodes before the result means anything, and real nodes cost
machines. Each one runs a kubelet and a container runtime that a scheduler
test does not need. A team cannot afford hundreds of real nodes for a change
it will test for an afternoon.

[KWOK][kwok-home] solves the cost. It creates Node objects that the API
server stores and the scheduler sees, with no kubelet behind them. KWOK
v0.8.0 was released on 2026-06-23. A fake node costs memory in the control
plane only: the API server, etcd, the scheduler and the controllers hold its
objects, and nothing runs on the node itself.

In the lab run on Kubernetes 1.37, 200 fake nodes were Ready 7 seconds
after they were applied, and 3000 Pods of 100m reached Running. While those
Pods were held, the API server used about 1.0 GB of resident memory and
etcd about 207 MB. Section 9 has the output.

Fake nodes can also advertise capacity the machine does not have. The lab
gave four fake nodes `nvidia.com/gpu: 8`, so the scheduler placed Pods that
asked for GPUs on hardware that does not exist. The GPU chapters [12.11][p-1211]
and [12.16][p-1216] reuse the
method to test GPU placement without a GPU.

A fake Pod proves the scheduler's decision and nothing about the node's
behaviour. There is no kubelet and no runtime, so a fake Pod never starts a
container. Treat a result on fake nodes as a control-plane result, and
confirm anything that depends on a real node on a real node.

The same idea covers autoscalers. Karpenter has a KWOK provider in its
repository at the v1.15.2 tag, and the Cluster Autoscaler has one on its
release branches. [10.06][p-1006] runs its NodePool only on EKS, because it
needs the AWS provider; the KWOK provider is how you watch the provisioning
loop without a cloud account. Sections 12 and 13 run it: a NodePool turns
Pending Pods into fake nodes, a limit stops it, and consolidation and a budget
take nodes away. For load generation beyond a Deployment scale, see
[11.09][p-1109].

## Mental model

**A profile is a named pipeline.** The scheduler reads its profiles from a
KubeSchedulerConfiguration file, `kubescheduler.config.k8s.io/v1`, passed with
`kube-scheduler --config`. Each profile has a `schedulerName`, and a Pod picks
its profile with `spec.schedulerName`. `v1beta3` was deprecated in 1.26 and
removed in 1.29, so write `v1`. If you declare any profile, a profile with
that name should exist, because the API server gives that name to a Pod that
names none, and Pods that name no scheduler stay Pending without it. All
profiles must use the same `queueSort` plugin with the same configuration,
because the scheduler keeps one pending queue ([configuration
reference][sched-config]).

**A profile is filter, then score, then bind.** The extension points are
`preEnqueue`, `queueSort`, `preFilter`, `filter`, `postFilter`, `preScore`,
`score`, `reserve`, `permit`, `preBind`, `bind` and `postBind`, plus
PodGroup points that apply only to workload scheduling, and `multiPoint` is
a config-only field that enables a plugin at several of them. `preEnqueue`
runs before a Pod enters the active queue and can hold it back. Filter plugins
drop the nodes that cannot run the Pod. Each score plugin gives every
remaining node a value, the scheduler multiplies it by the plugin's weight,
and the node with the highest sum wins. In a profile's `plugins` block,
`enabled` takes a name and a weight, and `disabled` takes a name or `*`.

The default score weights at Kubernetes v1.37.0 are TaintToleration 3;
NodeAffinity, PodTopologySpread and InterPodAffinity 2; NodeResourcesFit,
NodeResourcesBalancedAllocation and ImageLocality 1
([`default_plugins.go`][default-plugins]).

**The strategy decides spread against pack, and other plugins can overrule
it.** NodeResourcesFit scores with `LeastAllocated` (the default, which
spreads), `MostAllocated` (which packs) or `RequestedToCapacityRatio`. In the
lab, a profile with only `MostAllocated` still put two Pods on every node. The
likely cause is PodTopologySpread, whose built-in default constraints apply to
Pods that belong to a ReplicaSet; the run switched it off together with
NodeResourcesBalancedAllocation, so it cannot attribute the spread to either.
Read a strategy as one vote among several. A placement that surprises you
usually comes from a plugin you did not look at.

**The log and the metrics show the decision.** At v1.37.0 the scheduler
logs "Attempting to schedule pod" at verbosity 3, and "Successfully bound
pod to node" and "Unable to schedule pod; no fit; waiting" at verbosity 2.
Each plugin's score for each node, and each node's final score, are logged
at verbosity 10 ([`schedule_one.go`][sched-source]). Raise the level for one
test Pod only, because the output grows with every node.

**The scheduler does not move a Pod once it is bound.** A later change can
make the node a poor choice and nothing revisits it. The descheduler evicts
Pods that break one of its policies, and the scheduler places the
replacement. The descheduler is best effort: it evicts, and it never
reschedules anything itself ([README][desched-readme]).

**A Pending Pod has a reason and a queue.** A Pod that fits no node stays
Pending, with the reason in its event. The scheduler requeues it only when a
cluster event could change the answer, and QueueingHint is the callback that
decides ([scheduling framework][framework]). Scale changes the work as well:
`percentageOfNodesToScore` defaults to a linear formula, 50% of nodes at 100
nodes and 10% at 5000, with a 5% floor and at least 100 nodes evaluated
([tuning][perf-tuning]). A small test does not predict the placements of a
large cluster.

## Threats and controls

The threats here belong to a scale setup, not to one Pod. A fake-node
controller or a second scheduler profile holds cluster-wide power.

| Threat | Control | Deeper |
|---|---|---|
| KWOK controller writes nodes | Own restricted namespace | [05.02][p-0502] |
| Descheduler evicts too much | Narrow role, eviction API | [05.01][p-0501] |
| Real Pods land on fake nodes | Taint plus label | [04.02][p-0402] |
| Metrics token reads too much | `get` on `/metrics` only | [05.01][p-0501] |
| Docker socket in a build | Throwaway local engine | [05.02][p-0502] |
| KWOK Karpenter beside a real one | Fresh cluster, none installed | here |
| Relaxed control outlives its use | Registry entry, expiry | [05.09][p-0509] |

**The KWOK controller.** The upstream release manifest runs the image as
root, because the image has no `USER`, and mounts its config at
`/root/.kwok/kwok.yaml`, a path only root can read. It also ships a
FlowSchema that puts the `kwok-controller` ServiceAccount at the `exempt`
priority level, so its requests are never queued behind other API traffic,
and a ClusterRole that patches `nodes/status` and `pods/status`
([release manifest][kwok-yaml]). Treat the exempt level and the status
patches as privileges. Running the controller as UID 65532 under
`restricted` is this guide's choice, not an upstream default. Section 2
shows how: the config moves to `/etc/kwok`, the root filesystem is
read-only, and the image is pinned by digest.

**Fake nodes are not a sandbox.** They are real API objects. A taint alone
keeps Pods without the toleration off them. If someone removes the taint,
real workloads can land on a node that cannot run them, and nothing else
stops that. Check the taint in the same review that checks the node count.

**The descheduler's defaults protect more than most readers expect.** By
default it never evicts critical Pods, bare Pods, DaemonSet Pods or Pods
with local storage. It evicts through the eviction subresource, so a
PodDisruptionBudget is honoured ([README][desched-evict]). Turning off a
protection for a test is an exception. Section 10 turns one off, scopes it
to one namespace, and says what it costs.

**The metrics endpoint.** The scheduler serves `/metrics` on its secure
port, 10259, and authorizes the non-resource URL `/metrics`
([`server.go`][server-src]). Give a scraper a ClusterRole with only
`nonResourceURLs: ["/metrics"]` and the verb `get`. The same port serves
other endpoints, so a token that reads metrics should read nothing else.

**The Docker socket.** A Karpenter build that mounts the Docker socket gives
its process root on the host, because the socket is the engine's API and the
engine runs as root. Section 12 uses it on a throwaway local engine only.
Never mount it on a shared host or on a runner that serves other jobs.

**No NetworkPolicy.** The baseline asks for a default-deny NetworkPolicy
and explicit allows. This lab applies none. The fake Pods run no process,
and the two real controllers it adds to the cluster, the KWOK controller
and the descheduler, reach only the API server. Both clusters are thrown
away. On a cluster you keep, add a default deny to `p04-04-kwok` and
`p04-04-desched`, with an egress allow to the API server.

## Diagram

The diagram follows one Pod from its `schedulerName` to a bind. The fake
nodes enter at the filter stage, and the descheduler acts on a Pod after it
is bound.

```mermaid
flowchart TD
  pod["Pod with spec.schedulerName"] --> prof["profile with that name"]
  prof --> filt["filter: drop nodes that cannot run the Pod"]
  filt --> score["score: plugin values times weights"]
  score --> bind["bind: highest total wins"]
  kwok["KWOK fake nodes, NoSchedule taint"] -. "unless tolerated" .-> filt
  desc["descheduler Job"] -. "evicts a bound Pod" .-> pod
```

The taint removes a fake node at the filter stage for any Pod without the
toleration. A Pod that carries the toleration and selects the fake-node
label can reach the score stage, and its placement is then a scheduler
result only.

## Hands-on: scheduler configuration and fake nodes

**Run it with its script.** The blocks below show what
[labs/04-04.sh](../examples/security-lab/labs/04-04.sh) runs, so do not paste
them as they stand.

The lab is `labs/04-04.sh`. It makes two kind clusters of its own,
`p04-04-sched` for Part A (sections 1 to 11) and `p04-04-karp` for Part B
(sections 12 to 14), so it touches no cluster of yours. Run it only on a
machine you own.

### Lab header

- **What ran.** Tier A, kind. The chapter's evidence is the transcript
  `evidence/04-04.txt`, recorded by the workflow `lab-on-runner.yml` on a
  GitHub Actions runner: Ubuntu 26.04.1, 4 vCPU, about 16 GiB of memory,
  Docker 29.4.2. The transcript header reads like a kind recording with no
  Kubernetes version because the script makes its own clusters. The run is
  [attempt 1 of run 48957428305][run-url].
- **Versions.** Kubernetes 1.37.0 (`kindest/node:v1.37.0`, pinned by
  digest), kind v0.33.0, kubectl v1.37.2, KWOK v0.8.0, descheduler v0.37.0,
  Karpenter v1.15.2, ko v0.19.1, Helm v3.22.1.
- **Run it.** The script needs a local Docker engine and
  `/var/run/docker.sock`, and it refuses a remote engine, for both parts,
  even with `LAB_PART=A`. In the recording Part A's node container peaked
  at 2858 MiB (section 11) and Part B's build container peaked at 3146 MiB.
  The runner had 16 GiB, so the recording does not show whether a smaller
  host fits both. Part B was recorded on Linux with a native engine. It uses
  host networking, so Docker Desktop is untried. `LAB_PART=A` or
  `LAB_PART=B` runs one part.

  ```bash
  bash full-guide/examples/security-lab/labs/04-04.sh
  ```

- **What did not work.** This is the ninth harness run. Run 4 left no log,
  and the others failed in turn. The first run patched KWOK's ConfigMap with
  a kustomize patch that matched nothing (`no resource matches strategic
  merge patch`). Later runs failed a packing check and a descheduler check
  in Part A. A Part B check counted a Karpenter Pod in
  `CrashLoopBackOff` as Available and passed, so the NodePool steps stayed
  untested for several runs. The seventh run captured the real fault, a
  controller that panicked at start because the lab's `HELM_OPTS` dropped
  two feature gates (section 12 has the cause). The eighth run ran every
  Karpenter step and failed one new check of mine, which asked about
  `pods/eviction` in a form `kubectl auth can-i` reads as a Pod name. This
  recording is the ninth, and every check in it passed.
- **etcd.** A kubeadm patch starts etcd with `unsafe-no-fsync`, so etcd does
  not fsync its writes and a host crash can lose recent writes. That suits a
  throwaway lab cluster and no cluster you keep.
- **Downloads.** kind and kubectl are checked against pinned SHA-256 values
  and the published checksum files. The two KWOK files of Part A are checked
  against the pinned values only. The images the script applies are pinned
  by digest. Part B is the exception: its KWOK comes from upstream's own
  `make install-kwok`, which fetches manifests by tag with no checksum and
  runs the image by tag, as root, in `kube-system`. That is accepted only
  for a throwaway cluster; section 12 says what to use instead.
- **Namespaces.** Every namespace the lab creates is named `p04-04-*` and
  carries the `restricted` Pod Security labels, from this manifest:

  ```yaml
  apiVersion: v1
  kind: Namespace
  metadata:
    name: p04-04-pack
    labels:
      pod-security.kubernetes.io/enforce: restricted
      pod-security.kubernetes.io/enforce-version: latest
      pod-security.kubernetes.io/audit: restricted
      pod-security.kubernetes.io/audit-version: latest
      pod-security.kubernetes.io/warn: restricted
      pod-security.kubernetes.io/warn-version: latest
  ```

  The one exception is upstream's own `make install-kwok` in Part B, which
  installs KWOK in `kube-system`. The cluster's Pod Security configuration
  exempts that namespace ([Pod Security Standards][pss]).
- **Cleanup.** A trap deletes both clusters and the build containers when the
  script exits.

The lab's shell helpers appear in the commands below. They are defined at the
top of the script. These are the ones you need to read the output:

```bash
# Pods per node, optionally filtered by label
by_node() { kubectl -n "$1" get pods ${2:+-l "$2"} \
  -o jsonpath='{range .items[*]}{.spec.nodeName}{"\n"}{end}' \
  | sort | uniq -c | sed 's/^ *//'; }
# the scheduler's /metrics, read from the control-plane node with a token
smetrics() { docker exec "$CP" curl -sk \
  -H "Authorization: Bearer $(cat "$work/token")" \
  https://127.0.0.1:10259/metrics; }
# mean scheduling attempt: duration sum divided by count
mean_attempt() { smetrics | awk '/^scheduler_scheduling_attempt_duration_seconds_(sum|count)\{profile="default-scheduler",result="scheduled"/{a[$1~/sum/]=$2} END{printf "mean scheduling attempt: %.2f s over %d Pods\n", a[1]/a[0], a[0]}'; }
```

`$CP` is the kind control-plane container. The transcript prints
`$ kubectl -n p04-04-pack get pods   # profile ...` above the per-node counts
of sections 3 and 7. That line is a label the script echoes; the counts come
from `by_node`.

### 1. Pinned tools and a cluster whose scheduler reads two profiles

The script downloads kind and kubectl at pinned releases and compares each
file with its pinned SHA-256 and with the checksum the project publishes,
before it creates anything:

<!-- gate: output -->
```text
kind v0.33.0: sha256 aee6151561422756... matches the pin and the published file
kubectl v1.37.2: sha256 c04487523e7aa7d1... matches the pin and the published file
```

```bash
kind version; kubectl version --client | head -1
```

<!-- gate: output -->
```text
kind v0.33.0 go1.26.7 linux/amd64
Client Version: v1.37.2
```

Then it writes the scheduler's configuration and creates `p04-04-sched`
with a kubeadm patch that points kube-scheduler at the file. This is the
file, as the run printed it:

<!-- gate: output -->
```yaml
apiVersion: kubescheduler.config.k8s.io/v1
kind: KubeSchedulerConfiguration
clientConnection:
  kubeconfig: /etc/kubernetes/scheduler.conf
leaderElection:
  leaderElect: true
profiles:
  - schedulerName: default-scheduler
  - schedulerName: binpack-scheduler
    pluginConfig:
      - name: NodeResourcesFit
        args:
          scoringStrategy:
            type: MostAllocated
            resources:
              - {name: cpu, weight: 1}
              - {name: memory, weight: 1}
              - {name: nvidia.com/gpu, weight: 3}
```

Two profiles run in one scheduler process. `default-scheduler` is declared
with no changes, so it keeps every default. `binpack-scheduler` changes one
thing: NodeResourcesFit scores with `MostAllocated` instead of
`LeastAllocated`, and weights `nvidia.com/gpu` at 3 against 1 for CPU and
memory. Section 7 uses that weight.

The file replaces the scheduler's flags. With `--config` set, the scheduler
reads `clientConnection` and `leaderElection` from the file, and
`clientConnection.kubeconfig` must be in it, because the file replaces the
`--kubeconfig` flag. kubeadm sets the flag through `scheduler.extraArgs`, a
list of name and value pairs, and mounts the file with
`scheduler.extraVolumes`, in the `kubeadm.k8s.io/v1beta4` configuration
([control plane flags][kubeadm-flags]). The cluster's kubeadm patch carries
this, a higher client rate for the controller manager (section 9 comes back to
it), and the `unsafe-no-fsync` argument for etcd that the header warned about:

```yaml
# Fragment of the kind cluster's kubeadm patch, not a manifest.
scheduler:
  extraArgs:
    - {name: config, value: /etc/kubernetes/scheduler-config.yaml}
    - {name: v, value: "2"}
  extraVolumes:
    - {name: scheduler-config, hostPath: /etc/kubernetes/scheduler-config.yaml, mountPath: /etc/kubernetes/scheduler-config.yaml, readOnly: true, pathType: File}
controllerManager:
  extraArgs:
    - {name: kube-api-qps, value: "100"}
    - {name: kube-api-burst, value: "200"}
etcd:
  local:
    extraArgs:
      # Lab cluster only: the disk is slow and the cluster is disposable.
      - {name: unsafe-no-fsync, value: "true"}
```

Check what the running scheduler Pod received:

```bash
kubectl -n kube-system get pod -l component=kube-scheduler -o jsonpath='{.items[0].spec.containers[0].command}{"\n"}' | tr ',' '\n' | grep -E 'config|--v='
```

<!-- gate: output -->
```text
"--authentication-kubeconfig=/etc/kubernetes/scheduler.conf"
"--authorization-kubeconfig=/etc/kubernetes/scheduler.conf"
"--kubeconfig=/etc/kubernetes/scheduler.conf"
"--config=/etc/kubernetes/scheduler-config.yaml"
"--v=2"]
```

The `--config` flag is there, and the level is `--v=2`: bindings are logged
and scores are not. Section 4 raises it.

### 2. KWOK in its own restricted namespace

The script installs KWOK from a pinned block, the function `install_kwok` in
the script. The block is self-contained so that [12.16][p-1216]
can copy it. It takes the release's own
`kwok.yaml` and `stage-fast.yaml` and lays a kustomize overlay over the
first. The overlay moves the controller into `p04-04-kwok`, which carries
the six `restricted` labels shown in the header, and patches the
Deployment. This is the Deployment patch:

```yaml
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
namespace: p04-04-kwok
resources: [kwok.yaml]
images:
  - name: registry.k8s.io/kwok/kwok
    # index digest of v0.8.0
    digest: sha256:6d25aa8fbdfe78845423160bf125b5513f9522e2770981f0945c2a250c2b26f0
patches:
  - path: config-patch.yaml
  - target: {kind: FlowSchema, name: kwok-controller}
    patch: |-
      - {op: replace, path: /spec/rules/0/subjects/0/serviceAccount/namespace, value: p04-04-kwok}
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

`config-patch.yaml` replaces the release's ConfigMap with the same
`KwokConfiguration`, which manages only nodes that carry the annotation
`kwok.x-k8s.io/node=fake` ([v0.8.0 defaults][kwok-yaml-src]). Each field
answers a threat from the table:

- `runAsNonRoot: true` with UID and GID 65532 keeps the controller off root.
  The image has no `USER` line, so the Pod has to set the user itself.
- The config is mounted at `/etc/kwok`, not at `/root/.kwok/kwok.yaml`,
  which only root can read.
- `readOnlyRootFilesystem: true` makes the image's files read-only. KWOK
  writes only under `/tmp`, so `/tmp` is an `emptyDir`.
- `allowPrivilegeEscalation: false` and `drop: ["ALL"]` remove capabilities
  and the setuid route to more.
- `automountServiceAccountToken: true` is set here because the controller
  calls the API with its own ServiceAccount. The baseline sets it `false`
  for workloads that do not.
- The image is pinned by its index digest, `registry.k8s.io/kwok/kwok:v0.8.0`.
- The FlowSchema patch only changes the namespace of the subject. The
  `exempt` level stays. It is the upstream design, and the table lists it as
  a privilege.

Both KWOK files are checked first, then applied. The script prints:

<!-- gate: output -->
```text
kwok.yaml v0.8.0: sha256 a4c16e6431e382dc... matches the pin only
stage-fast.yaml v0.8.0: sha256 2f28d95564ec4305... matches the pin only
namespace/p04-04-kwok created
deployment.apps/kwok-controller created
Waiting for deployment "kwok-controller" rollout to finish: 0 of 1 updated replicas are available...
deployment "kwok-controller" successfully rolled out
```

Check the Pod, then the security context of its container:

```bash
kubectl -n p04-04-kwok get deploy,pod -o wide | cut -c1-110
```

<!-- gate: output -->
```text
NAME                              READY   UP-TO-DATE   AVAILABLE   AGE   CONTAINERS        IMAGES             
deployment.apps/kwok-controller   1/1     1            1           11s   kwok-controller   registry.k8s.io/kwo

NAME                                   READY   STATUS    RESTARTS   AGE   IP           NODE                   
pod/kwok-controller-5b97cbbb87-spsrv   1/1     Running   0          11s   10.244.0.5   p04-04-sched-control-pl
```

```bash
kubectl -n p04-04-kwok get pod -o jsonpath='{.items[0].spec.containers[0].securityContext}{"\n"}'
```

<!-- gate: output -->
```text
{"allowPrivilegeEscalation":false,"capabilities":{"drop":["ALL"]},"readOnlyRootFilesystem":true}
```

The container field shows no capabilities, no privilege escalation and a
read-only root filesystem. The user and the non-root setting sit at the Pod
level in the same block. KWOK then loads its stages, which describe how a
fake object moves through its life:

```bash
kubectl get stages.kwok.x-k8s.io
```

<!-- gate: output -->
```text
NAME                        AGE
node-heartbeat-with-lease   9s
node-initialize             9s
pod-complete                9s
pod-delete                  9s
pod-ready                   9s
```

`node-initialize` gives a fake node its status and `node-heartbeat-with-lease`
keeps its lease renewed, which is why a fake node is Ready within seconds.
`pod-ready` moves a Pod to Running, and `pod-complete` and `pod-delete` end
one. `stage-fast.yaml` sets these defaults, "suitable for scenarios such as
scheduling and autoscaling" ([KWOK in cluster][kwok-cluster]).

### 3. The same 12 Pods through each profile

The lab applies six fake nodes with 4 CPU each and the label `group=pack`.
This is one of them, as `fake_nodes` writes it. The annotation is what KWOK
selects on. The taint keeps ordinary Pods away, and the labels are what the
Pods below select:

```yaml
apiVersion: v1
kind: Node
metadata:
  name: kwok-a-1
  annotations: {node.alpha.kubernetes.io/ttl: "0", kwok.x-k8s.io/node: fake}
  labels:
    type: kwok
    group: "pack"
    kubernetes.io/hostname: kwok-a-1
    topology.kubernetes.io/zone: zone-1
    kubernetes.io/os: linux
    kubernetes.io/arch: amd64
spec:
  taints: [{key: kwok.x-k8s.io/node, value: fake, effect: NoSchedule}]
status:
  capacity: {cpu: "4", memory: 8Gi, pods: "110"}
  allocatable: {cpu: "4", memory: 8Gi, pods: "110"}
  nodeInfo: {architecture: amd64, operatingSystem: linux, kubeletVersion: fake-v1.37.0}
```

```bash
kubectl get nodes -l group=pack
```

<!-- gate: output -->
```text
NAME       STATUS   ROLES    AGE   VERSION
kwok-a-1   Ready    <none>   1s    fake-v1.37.0
kwok-a-2   Ready    <none>   1s    fake-v1.37.0
kwok-a-3   Ready    <none>   1s    fake-v1.37.0
kwok-a-4   Ready    <none>   1s    fake-v1.37.0
kwok-a-5   Ready    <none>   1s    fake-v1.37.0
kwok-a-6   Ready    <none>   1s    fake-v1.37.0
```

The Pods are a Deployment of 12 replicas, each asking for 500m CPU, in
`p04-04-pack`. This is the manifest, with the baseline. The Pod tolerates the
fake-node taint and selects the fake-node label, and `schedulerName` is the
only line the lab changes between runs. The image is the `pause` image,
pinned by digest, because a fake Pod never starts it:

```yaml
apiVersion: apps/v1
kind: Deployment
metadata: {name: web-default, namespace: p04-04-pack}
spec:
  replicas: 12
  selector: {matchLabels: {app: web-default}}
  template:
    metadata: {labels: {app: web-default}}
    spec:
      schedulerName: default-scheduler # binpack-scheduler in the second run
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65532
        runAsGroup: 65532
        seccompProfile: {type: RuntimeDefault}
      nodeSelector: {group: "pack"}
      tolerations:
        - {key: kwok.x-k8s.io/node, operator: Exists, effect: NoSchedule}
      containers:
        - name: app
          # registry.k8s.io/pause:3.10
          image: registry.k8s.io/pause@sha256:ee6521f290b2168b6e0935a181d4cff9be1ac3f505666ef0e3c98fae8199917a
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: [ALL]}
          resources:
            requests: {cpu: 500m, memory: 32Mi}
            limits: {memory: 32Mi}
          volumeMounts: [{name: tmp, mountPath: /tmp}]
      volumes: [{name: tmp, emptyDir: {}}]
```

**3a: `default-scheduler` spreads them.** With `LeastAllocated` and the
default score plugins, each of the six nodes gets two Pods:

<!-- gate: output -->
```text
2 kwok-a-1
2 kwok-a-2
2 kwok-a-3
2 kwok-a-4
2 kwok-a-5
2 kwok-a-6
```

<!-- gate: output -->
```text
check: the default profile spreads 12 Pods 2 to a node: ok
```

**3b: `binpack-scheduler` with only `MostAllocated` set.** The same Deployment
with `schedulerName: binpack-scheduler` still gives two Pods per node:

<!-- gate: output -->
```text
2 kwok-a-1
2 kwok-a-2
2 kwok-a-3
2 kwok-a-4
2 kwok-a-5
2 kwok-a-6
```

Changing the strategy did not pack anything. The profile still has every
default score plugin enabled. The likely cause is PodTopologySpread, which
applies built-in default constraints to Pods that belong to a ReplicaSet, a
`maxSkew` of 3 across hostnames that is only a preference
([internal default constraints][tsc-defaults]); the Deployment's Pods belong
to a ReplicaSet. That is the documented behaviour, not a measurement.
NodeResourcesBalancedAllocation favours nodes where CPU and memory use stay
level, but its effect is unmeasured: the section 4 log shows it tied for a
bare Pod. The run switched both plugins off together, so it shows what
turning both off does, and not how much each contributes.

**3c: turn off the two score plugins.** Add a `plugins` block to
the `binpack-scheduler` profile, beside `pluginConfig`:

```yaml
    plugins:
      score:
        disabled:
          - name: PodTopologySpread
          - name: NodeResourcesBalancedAllocation
```

The scheduler reads the file only at start, so the script writes the new
file into the node container and stops the scheduler container with
`crictl stop`. The kubelet starts a new one from the static Pod manifest. The
script then waits until the `kube-scheduler` Lease names a different holder.
That tells you the new instance has taken over; read nothing from the log
before it has. With the same 12 Pods through `binpack-scheduler`, the count
per node is:

<!-- gate: output -->
```text
7 kwok-a-5
5 kwok-a-6
```

The command lists only nodes that hold Pods, so the other four fake nodes are
empty. The script's own check agrees:

<!-- gate: output -->
```text
check: the packing profile fills one node first (the most any node holds is 7: 3.5 CPU, with kindnet's 100m, of 4): ok
```

The check's 3.5 CPU is the seven Pods alone; with kindnet's 100m the node
is at 3.6.

The most any node holds is 7, not 8. Each node also runs a kindnet
DaemonSet Pod that requests 100m CPU. Seven Pods of 500m plus that 100m is
3.6 CPU on a 4 CPU node, and an eighth would need 4.1.

This is the main point of the section. A profile's score weights are half of
its behaviour. The other half is which score plugins are enabled. When a
profile does not do what you expect, read its enabled plugins before you
change any weight. And the trade is real: the packing profile leaves four
nodes empty, which is what you want if idle nodes can be removed, and what
you do not want if a single node failure may take seven replicas of one
service with it.

### 4. Explain a placement from the scheduler log

At `--v=2` the log shows the binding and not the reasons. At `--v=10` it
logs one line per plugin per node and one per node with its final score. The
script edits `--v=2` to `--v=10` in the scheduler's static Pod manifest on the
control-plane node, which kubeadm writes under `/etc/kubernetes/manifests`,
and waits for the Lease holder to change.

It then creates one probe Pod per profile, `probe-default` and
`probe-binpack`, each asking for 500m. The probe Pods use the same baseline
as the Deployment above. The placements, with the probes counted:

```bash
by_node p04-04-pack
```

<!-- gate: output -->
```text
1 kwok-a-1
7 kwok-a-5
6 kwok-a-6
```

The count of 14 is the 12 Pods of 3c and the two probes. One probe landed on
`kwok-a-1`, an empty node, and one on `kwok-a-6`, as the custom columns show:

```bash
kubectl -n p04-04-pack get pods probe-default probe-binpack -o custom-columns=POD:.metadata.name,SCHEDULER:.spec.schedulerName,NODE:.spec.nodeName
```

<!-- gate: output -->
```text
POD             SCHEDULER           NODE
probe-default   default-scheduler   kwok-a-1
probe-binpack   binpack-scheduler   kwok-a-6
```

Now read the log. Each `Plugin scored node` line is one score plugin's value
for one node, and each `Calculated node's final score` line is the weighted
sum over all score plugins. The raw log has these lines for every plugin
and every node, in klog's format, so the pipeline below does four things:
the first `grep` keeps the probe's lines, the second keeps the final scores
and NodeResourcesFit's scores, `sed` rewrites each line to its fields, and
`sort | uniq` drops repeats. The scheduler Pod is named
`kube-scheduler-<cluster>-control-plane`; here the cluster is
`p04-04-sched`. The default profile first:

```bash
kubectl -n kube-system logs kube-scheduler-p04-04-sched-control-plane \
  --since=300s | grep "p04-04-pack/probe-default" \
  | grep -E 'final score|plugin="NodeResourcesFit"' \
  | sed -E 's/^.*"(Calculated node.s final score|Plugin scored node) for pod" pod="[^"]*" (plugin="[^"]*" )?node="([^"]*)" score=([0-9]+).*/\1 \2\3 score=\4/' \
  | sort | uniq
```

<!-- gate: output -->
```text
Calculated node's final score kwok-a-1 score=461
Calculated node's final score kwok-a-2 score=461
Calculated node's final score kwok-a-3 score=461
Calculated node's final score kwok-a-4 score=461
Calculated node's final score kwok-a-6 score=429
Plugin scored node plugin="NodeResourcesFit" kwok-a-1 score=89
Plugin scored node plugin="NodeResourcesFit" kwok-a-2 score=89
Plugin scored node plugin="NodeResourcesFit" kwok-a-3 score=89
Plugin scored node plugin="NodeResourcesFit" kwok-a-4 score=89
Plugin scored node plugin="NodeResourcesFit" kwok-a-6 score=57
```

`kwok-a-5` is missing because it is full: it holds seven Pods and has no
room for another 500m. The busy node, `kwok-a-6`, scores 57 for
NodeResourcesFit under `LeastAllocated` and each empty node scores 89. The
final scores are 429 against 461. Four empty nodes tie at 461, and the
scheduler picked `kwok-a-1`. The placement follows from the log. The gap
between the final scores, 461 minus 429, is 32, the same as the gap between
the two NodeResourcesFit scores, 89 minus 57. For this bare probe Pod every
other score plugin tied, so the log does not show BalancedAllocation or the
spread plugin pulling it anywhere. The Deployment of section 3 behaved
differently because its Pods belong to a ReplicaSet, which gives them the
default spread constraints of PodTopologySpread; those constraints, more
than BalancedAllocation, explain its spread. The chapter has not measured
how much each plugin contributes.

The same probe through the packing profile, the same pipeline with
`probe-binpack` in the first `grep`:

```bash
kubectl -n kube-system logs kube-scheduler-p04-04-sched-control-plane \
  --since=300s | grep "p04-04-pack/probe-binpack" \
  | grep -E 'final score|plugin="NodeResourcesFit"' \
  | sed -E 's/^.*"(Calculated node.s final score|Plugin scored node) for pod" pod="[^"]*" (plugin="[^"]*" )?node="([^"]*)" score=([0-9]+).*/\1 \2\3 score=\4/' \
  | sort | uniq
```

<!-- gate: output -->
```text
Calculated node's final score kwok-a-1 score=316
Calculated node's final score kwok-a-2 score=310
Calculated node's final score kwok-a-3 score=310
Calculated node's final score kwok-a-4 score=310
Calculated node's final score kwok-a-6 score=342
Plugin scored node plugin="NodeResourcesFit" kwok-a-1 score=16
Plugin scored node plugin="NodeResourcesFit" kwok-a-2 score=10
Plugin scored node plugin="NodeResourcesFit" kwok-a-3 score=10
Plugin scored node plugin="NodeResourcesFit" kwok-a-4 score=10
Plugin scored node plugin="NodeResourcesFit" kwok-a-6 score=42
```

Under `MostAllocated`, NodeResourcesFit reverses the order: the busy node
scores 42 and the empty ones 10 or 16. The busy node has the highest final
score, 342 against 316 and 310, and the probe lands there. The per-plugin
lines here are all NodeResourcesFit, because that is the plugin the script
filtered for. The final score includes every other enabled score plugin,
weighted. When a placement surprises you, the log shows which term decided
it, and the profile's enabled plugins show where the other terms come from.
The script then sets the level back to `--v=2`.

### 5. A Pod that fits nowhere (deliberate)

This step is a deliberate failure. The Pod `too-big` asks for 6 CPU, every
fake node has 4, and it selects `group=pack`, so none can take it. It uses a
PriorityClass `p04-04-low`, value 100, which the lab created for this step.
The Pod should stay `Pending`, and the scheduler's event and metrics say why.
The lab creates the two PriorityClasses it uses, this one and `p04-04-high`
(section 6), with:

```bash
kubectl create priorityclass p04-04-low --value=100 --description='lab: evictable'
kubectl create priorityclass p04-04-high --value=1000 --description='lab: preempts'
```

```bash
kubectl -n p04-04-pack get pod too-big
```

<!-- gate: output -->
```text
NAME      READY   STATUS    RESTARTS   AGE
too-big   0/1     Pending   0          0s
```

When the scheduler cannot place a Pod it writes an event with the reason
`FailedScheduling`. Read the message of the first one:

```bash
kubectl -n p04-04-pack get events --field-selector reason=FailedScheduling -o jsonpath='{.items[0].message}{"\n"}'
```

<!-- gate: output -->
```text
0/7 nodes are available: 1 node(s) didn't match Pod's node affinity/selector, 6 Insufficient cpu. preemption: 0/7 nodes are available: 7 Preemption is not helpful for scheduling.
```

Read it one piece at a time:

- `0/7 nodes are available` counts every node the scheduler looked at: six
  fake nodes and the one real control-plane node.
- `1 node(s) didn't match Pod's node affinity/selector` is the control
  plane, which lacks the `group=pack` label the Pod selects.
- `6 Insufficient cpu` is the six fake nodes. Each has 4 CPU and the Pod
  asks for 6.
- `preemption: 0/7 nodes are available: 7 Preemption is not helpful for
  scheduling.` is the second half. After filtering failed, the scheduler
  asked whether removing lower-priority Pods would make room. On all seven
  nodes the answer was no, because even an empty node has 4 CPU.

The event is written for a person. The metrics give the same answer in a
form that a dashboard or an alert can count. The lab reads them through
`smetrics`. The scheduler serves `/metrics` on its secure port, 10259, and
requires authorization for the non-resource URL `/metrics`, so the lab
creates a ServiceAccount, a ClusterRole that can only `get` that URL, and a
binding, then takes a three-hour token with `kubectl create token`. This is
the whole grant:

```yaml
apiVersion: v1
kind: ServiceAccount
metadata: {name: p04-04-metrics, namespace: p04-04-ops}
automountServiceAccountToken: false
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata: {name: p04-04-metrics}
rules: [{nonResourceURLs: [/metrics], verbs: [get]}]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata: {name: p04-04-metrics}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: p04-04-metrics}
subjects: [{kind: ServiceAccount, name: p04-04-metrics, namespace: p04-04-ops}]
```

The helper runs `curl -k` from inside the node container, so the request
skips certificate verification, which is acceptable on a throwaway cluster
and not otherwise. A control that limits a token should be shown limiting
it, so the script asks the API server what the ServiceAccount may do, with
`kubectl auth can-i` and `--as`. The grant allows `/metrics`:

```bash
kubectl auth can-i get /metrics --as=system:serviceaccount:p04-04-ops:p04-04-metrics
```

<!-- gate: output -->
```text
yes
```

and refuses `/configz`, another path the same secure port serves:

```bash
kubectl auth can-i get /configz --as=system:serviceaccount:p04-04-ops:p04-04-metrics
```

<!-- gate: output -->
```text
no
```

This asks the authorizer. It does not send the token to `/configz`, but the
answer is the one the API server would give for that request. Now the
metrics, read with that token:

```bash
smetrics | grep -E '^scheduler_(pending_pods|unschedulable_pods)\{'
```

<!-- gate: output -->
```text
scheduler_pending_pods{queue="active"} 0
scheduler_pending_pods{queue="backoff"} 0
scheduler_pending_pods{queue="gated"} 0
scheduler_pending_pods{queue="incomplete"} 0
scheduler_pending_pods{queue="pending"} 0
scheduler_pending_pods{queue="unschedulable"} 1
scheduler_unschedulable_pods{plugin="NodeAffinity",profile="default-scheduler"} 1
scheduler_unschedulable_pods{plugin="NodeResourcesFit",profile="default-scheduler"} 1
```

One Pod sits in the `unschedulable` queue. The two
`scheduler_unschedulable_pods` lines carry a `plugin` label naming the plugin
that rejected the Pod. `NodeAffinity` is the control plane's rejection and
`NodeResourcesFit` is the CPU shortage, the one to read for a Pod that asks
for more than any node has. `scheduler_pending_pods` is stable at v1.37.0.
`scheduler_unschedulable_pods` is beta, so check its stability label before a
dashboard depends on it ([`metrics.go`][metrics-src]).

#### What wakes a Pending Pod

The scheduler does not poll for new capacity. It reacts to cluster events.
When one arrives, each plugin's queueing hint decides whether the Pod might
now fit, and if so the Pod goes back to the active queue. QueueingHint was
first available in 1.28 and has been stable since 1.34. The feature gate
`SchedulerQueueingHints` was beta and on in 1.28, off from 1.29 to 1.31, on
in 1.32 and 1.33, and stable and on from 1.34
([feature gate][fg-hints], [framework][framework]). A periodic flush of Pods
that have waited more than 5 minutes
(`DefaultPodMaxInUnschedulablePodsDuration` in the v1.37.0 scheduling queue)
is a safety net, not the normal path.

The lab adds a fake node of 8 CPU, `kwok-big-1`, and times the Pod:

<!-- gate: output -->
```text
the Pod was Running 2 second(s) after the node was applied
```

```bash
kubectl -n p04-04-pack get pod too-big -o custom-columns=POD:.metadata.name,NODE:.spec.nodeName,PHASE:.status.phase
```

<!-- gate: output -->
```text
POD       NODE         PHASE
too-big   kwok-big-1   Running
```

The Pod landed on the new node two seconds after it was applied. This run
shows a requeue and does not isolate QueueingHint. Before hints existed the
scheduler also moved unschedulable Pods back to the queue when a Node was
added. The feature-gate page says hints "reduce the useless requeuing", so
a hint's job is to skip the events that cannot help a Pod, and this run
sent an event that can. A fast wake-up shows that the scheduler
reacts to a new node. It does not show a hint skipping anything, and the run
does not time a Pod without hints.

The scheduler's own counter shows that the callback ran. The lab asks for
the hint metric of NodeResourcesFit:

```bash
smetrics | grep -E '^scheduler_queueing_hint_execution_duration_seconds_count\{.*NodeResourcesFit' | head -3
```

<!-- gate: output -->
```text
scheduler_queueing_hint_execution_duration_seconds_count{event="NodeAdd",hint="Queue",plugin="NodeResourcesFit"} 1
```

The plugin's hint for a `NodeAdd` event ran once and answered `Queue`. The
metric is alpha at v1.37.0, so its name and labels may still change. The
events in section 6 hold a detail that this section does not explain
fully: `too-big` has a second `FailedScheduling` event, at 8 nodes, which
says `1 node(s) had untolerated taint(s)`. The new node was probably not
Ready yet and carried a not-ready taint, so the add event woke the Pod, the
retry failed, and a later update of the same node woke it again. The run
does not print the node's taints, so that reading is an inference from the
event text.

### 6. Preemption and its metrics

The lab adds a 3 CPU fake node, `kwok-pre-1`, with the label `group=pre`. A
Pod `low` (priority 100, 2 CPU) runs on it first. Then `high` (priority 1000,
the PriorityClass `p04-04-high` created in section 5, 2 CPU) arrives, and only
one of them fits. Check which Pods are left:

```bash
kubectl -n p04-04-pack get pods low high
```

<!-- gate: output -->
```text
NAME   READY   STATUS    RESTARTS   AGE
high   1/1     Running   0          0s
Error from server (NotFound): pods "low" not found
```

`high` runs and `low` is gone, because the scheduler preempted it. Read the
events in time order; the `grep` keeps the lines about these two Pods and the
earlier `too-big`, and `cut` trims each to 200 characters:

```bash
kubectl -n p04-04-pack get events --sort-by=.lastTimestamp -o custom-columns=REASON:.reason,OBJECT:.involvedObject.name,MESSAGE:.message | grep -E 'Preempt|low|high' | cut -c1-200
```

<!-- gate: output -->
```text
Scheduled           high                           Successfully assigned p04-04-pack/high to kwok-pre-1
Scheduled           low                            Successfully assigned p04-04-pack/low to kwok-pre-1
Preempted           low                            Preempted by pod 3a4ebf3d-45ab-484a-8465-87d44da426f7 on node kwok-pre-1
FailedScheduling    too-big                        0/7 nodes are available: 1 node(s) didn't match Pod's node affinity/selector, 6 Insufficient cpu. preemption: 0/7 nodes are available: 7 Preemption i
FailedScheduling    too-big                        0/8 nodes are available: 1 node(s) didn't match Pod's node affinity/selector, 1 node(s) had untolerated taint(s), 6 Insufficient cpu. preemption: 0/8
FailedScheduling    high                           0/9 nodes are available: 1 Insufficient cpu, 8 node(s) didn't match Pod's node affinity/selector. preemption: found a potential placement for pod on 
```

The `Preempted` line names the victim, `low`, the UID of the Pod that
preempted it, and the node. The `FailedScheduling` line for `high` is its
first attempt. It failed on `Insufficient cpu`, and its preemption check
then found a potential placement. The two `too-big` lines belong to section
5. The second one counts eight nodes and one untolerated taint. That is
most likely the new node while it was still coming up, but the message does
not say which taint.

The metrics record the same step:

```bash
smetrics | grep -E '^scheduler_(preemption_attempts_total|preemption_victims_(sum|count)|preemption_goroutines_execution_total)'
```

<!-- gate: output -->
```text
scheduler_preemption_attempts_total 3
scheduler_preemption_goroutines_execution_total{result="success"} 1
scheduler_preemption_victims_sum 1
scheduler_preemption_victims_count 1
```

- `scheduler_preemption_attempts_total 3` counts attempts, and only one of
  them chose a victim. The run does not say which attempts the other two
  were. The two `too-big` messages above, which each include a preemption
  check that found nothing, are the likely ones, but the run does not
  confirm it.
- `scheduler_preemption_victims_sum 1` and `_count 1` say one preemption
  chose one victim.
- `scheduler_preemption_goroutines_execution_total{result="success"} 1`
  counts preemption work that ran in a goroutine and finished.

The goroutine counter exists because preemption is asynchronous. The gate
`SchedulerAsyncPreemption` was alpha in 1.32, beta and on by default from
1.33, and as of 2026-12-12 it is still beta. With it on, the expensive part
of preemption, deleting the victims, runs in a goroutine, and the scheduler
does not wait for the deletes before it moves on
([feature gate][fg-async]). That metric is alpha at v1.37.0. The stable
ones are `scheduler_preemption_attempts_total` and
`scheduler_preemption_victims`. How a priority value picks the victim is
chapter [04.03](03-priority-and-preemption.md).

### 7. GPU capacity on fake nodes

The lab applies four fake nodes with 16 CPU, 128 GiB and
`nvidia.com/gpu: 8`, using the same Node manifest as section 3 with the
extra capacity entry. Read what the scheduler sees:

```bash
kubectl get nodes -l group=gpu -o custom-columns=NAME:.metadata.name,GPU:.status.allocatable.nvidia\\.com/gpu,CPU:.status.allocatable.cpu
```

<!-- gate: output -->
```text
NAME       GPU   CPU
kwok-g-1   8     16
kwok-g-2   8     16
kwok-g-3   8     16
kwok-g-4   8     16
```

Ten Pods of 2 GPUs use 20 of the 32. The question is where they land,
because an 8-GPU Pod needs one node with all eight free. The Pods are the
section 3 Deployment with 100m CPU, `group=gpu` and
`limits: {memory: 32Mi, nvidia.com/gpu: 2}`. The 8-GPU Pod `big` is a bare
Pod with the same baseline, 1 CPU, `nvidia.com/gpu: 8` and the profile's
`schedulerName`.

**Spread, the default profile (deliberate: the 8-GPU Pod stays Pending):**

<!-- gate: output -->
```text
2 kwok-g-1
3 kwok-g-2
3 kwok-g-3
2 kwok-g-4
```

Every node keeps some GPUs in use, so none is free. The 8-GPU Pod stays
Pending, and its event names the four GPU nodes:

<!-- gate: output -->
```text
big   0/1   Pending   0     10s
0/13 nodes are available: 4 Insufficient nvidia.com/gpu, 9 node(s) didn't match Pod's node affinity/selector. preemption: 0/13 nodes are available: 4 No preemption victims found for incoming pod, 9 Pr

check: spread over the GPU nodes, the 8-GPU Pod stays Pending: ok
```

`4 Insufficient nvidia.com/gpu` is the four GPU nodes. The other nine fail
the Pod's selector. The `check:` line is the script's own test.

**Packing, the packing profile.** The profile scores `nvidia.com/gpu` with
weight 3 on top of `MostAllocated` ([reference][sched-config]). This run
uses the section 3c profile, with PodTopologySpread and
NodeResourcesBalancedAllocation off, and does not
isolate the GPU weight. The same ten Pods go through it:

<!-- gate: output -->
```text
4 kwok-g-2
2 kwok-g-3
4 kwok-g-4
```

`kwok-g-1` has no line, so its count is 0, and the counts are 4, 2, 4 and 0.
The same 8-GPU Pod through the packing profile:

<!-- gate: output -->
```text
big   1/1   Running   0     10s
0/13 nodes are available: 4 Insufficient nvidia.com/gpu, 9 node(s) didn't match Pod's node affinity/selector. preemption: 0/13 nodes are available: 4 No preemption victims found for incoming pod, 9 Pr

check: packed, a node is free and the 8-GPU Pod runs: ok
```

One node was left free, so the 8-GPU Pod runs. The second line under `big`
is not from this run. The script prints the first event of the Pod named
`big`, and that event belongs to the earlier Pod of the same name, the one
the default profile left Pending. The `Running` status is this run's result.

**What this test does not show.** KWOK does not model the device plugin. A
fake node advertises the GPU count it is given and the scheduler counts it.
Nothing allocates a device, runs a driver or checks that a container could
use one. This section tests scheduling arithmetic: how many Pods of a size
fit, and which profile leaves a whole node free. For GPU behaviour, read
[12.11][p-1211] and [12.16][p-1216], and
the background in [GPUs and accelerators][p-1202].

### 8. 3000 Pods on 200 fake nodes

Now ask the control plane for far more objects. The lab applies 200 fake
nodes of 32 CPU and 128 GiB, with the label `group=scale`, in one go:

<!-- gate: output -->
```text
200 fake nodes were applied and Ready after 7 seconds
```

Then a Deployment `load` in `p04-04-scale`, written like the one in
section 3: 100m CPU, `group=scale`, the baseline, the toleration, and
`replicas: 0` to start. The fake Pods tolerate the fake-node taint. Every
node also runs a kindnet Pod from a DaemonSet, the 100m that section 3c
found, so the per-node counts below cover only the Pods of `p04-04-scale`.

Read the scheduler's counters before the scale. `sched_summary` filters
`smetrics` to the pending queues, the attempt counts and the attempt
duration, all stable metrics at v1.37.0 ([`metrics.go`][metrics-src]):

```bash
sched_summary
```

<!-- gate: output -->
```text
scheduler_pending_pods{queue="active"} 0
scheduler_pending_pods{queue="backoff"} 0
scheduler_pending_pods{queue="gated"} 0
scheduler_pending_pods{queue="incomplete"} 0
scheduler_pending_pods{queue="pending"} 0
scheduler_pending_pods{queue="unschedulable"} 0
scheduler_schedule_attempts_total{profile="default-scheduler",result="scheduled"} 425
scheduler_schedule_attempts_total{profile="default-scheduler",result="unschedulable"} 4
scheduler_scheduling_attempt_duration_seconds_sum{profile="default-scheduler",result="scheduled"} 21.698071507
scheduler_scheduling_attempt_duration_seconds_count{profile="default-scheduler",result="scheduled"} 425
```

The 425 scheduled attempts come from the earlier sections, and so do the 4
unschedulable ones, which the run does not break down. They stay at 4, so
the scale adds none. Now scale the
Deployment to 3000 and time it. `scale_to` runs `kubectl scale`, waits for
the Deployment's ready count, and prints how long that took:

```bash
scale_to "$PODS"
```

<!-- gate: output -->
```text
3000 Pods Running after 61 seconds
```

```bash
sched_summary
```

<!-- gate: output -->
```text
scheduler_pending_pods{queue="active"} 0
scheduler_pending_pods{queue="backoff"} 0
scheduler_pending_pods{queue="gated"} 0
scheduler_pending_pods{queue="incomplete"} 0
scheduler_pending_pods{queue="pending"} 0
scheduler_pending_pods{queue="unschedulable"} 0
scheduler_schedule_attempts_total{profile="default-scheduler",result="scheduled"} 3425
scheduler_schedule_attempts_total{profile="default-scheduler",result="unschedulable"} 4
scheduler_scheduling_attempt_duration_seconds_sum{profile="default-scheduler",result="scheduled"} 49491.50309284688
scheduler_scheduling_attempt_duration_seconds_count{profile="default-scheduler",result="scheduled"} 3425
```

The scheduled count went from 425 to 3425 and every queue is empty. The mean
attempt time is the duration sum divided by the count:

```bash
mean_attempt
```

<!-- gate: output -->
```text
mean scheduling attempt: 14.45 s over 3425 Pods
```

That mean is high, and section 9 says why. Two cautions about it. It is
cumulative over every scheduled attempt since the scheduler started, so it
includes the 425 early attempts, which averaged 0.05 s (21.70 s over 425).
Taking those out, the 3000 attempts of the scale run averaged 16.5 s.
Second, `scheduler_scheduling_attempt_duration_seconds` is defined as the
scheduling attempt latency including the binding ([`metrics.go`][metrics-src]).
The mean therefore measures how long attempts took to finish, not how long
filtering and scoring took.

The last check is how the 3000 Pods spread:

```bash
by_node p04-04-scale | awk '{n++; s+=$1; if(!min||$1<min)min=$1; if($1>max)max=$1} END{print n " nodes hold Pods; per node: min " min ", max " max ", mean " s/n}'
```

<!-- gate: output -->
```text
200 nodes hold Pods; per node: min 14, max 16, mean 15

check: all 3000 fake Pods are Running: ok
```

The Pods sit on 200 nodes, 14 to 16 on each. The mean is 15 because 3000
divided by 200 is 15.

### 9. The scheduler's client rate limit

The scheduler talks to the API server through a rate-limited client. At
v1.37.0 the defaults are `clientConnection.qps` 50 and `burst` 100
([`defaults.go`][defaults-go]). Each bind, the call that writes a Pod's node
name, goes through that limiter. Three thousand binds at 50 per second is
60 seconds, and the run took 61. An attempt that waits for the limiter
reports a long duration even though its scoring was quick, which is why the
mean reads 14.45 s.

The test is to raise the limit and run again. The lab scales the Deployment
to 0, rewrites the scheduler's file with two more lines, and restarts the
scheduler the way section 3c did (the counters reset with it, so the second
mean covers only the second run):

```bash
sched_config v2 | sed 's/^  kubeconfig: \(.*\)$/  kubeconfig: \1\n  qps: 300\n  burst: 600/'
```

The file gets `qps: 300` and `burst: 600`. The transcript's `grep -A2` shows
the first two lines after `clientConnection` only, so it shows `qps` and not
`burst`:

```bash
docker exec "$CP" grep -A2 clientConnection /etc/kubernetes/scheduler-config.yaml
```

<!-- gate: output -->
```text
clientConnection:
  kubeconfig: /etc/kubernetes/scheduler.conf
  qps: 300
```

The scale-down to 0 prints one line first, and it reads
`0 Pods Running after 29 seconds`. The helper's wait is "no ready replicas",
so this is the scale-down of 3000 Pods taking 29 seconds, not a result about
scheduling:

<!-- gate: output -->
```text
0 Pods Running after 29 seconds
```

Then the scale again, and the mean:

```bash
scale_to "$PODS"
```

<!-- gate: output -->
```text
3000 Pods Running after 29 seconds
```

```bash
mean_attempt
```

<!-- gate: output -->
```text
mean scheduling attempt: 0.01 s over 3000 Pods
```

The same 3000 Pods ran in 29 seconds instead of 61, and the mean attempt
fell from 14.45 s to 0.01 s. This is one run, so it is a measured result and
not a rule. It supports the hypothesis that the default client limit held
back the binds. Because the lab raised `qps` and `burst` together, the run
cannot say which of the two mattered.

It also leaves a question. At 300 binds per second the scheduler's limit
alone would allow 10 seconds, and the run took 29. Something else was the
next bottleneck. The lab's kubeadm patch sets the controller manager to
`kube-api-qps: 100` and `kube-api-burst: 200`, and 3000 Pod creations at 100
per second is 30 seconds. That is close, and the run did not test it.

While the second 3000 Pods were still held, the script measured the control
plane. It reads each process's resident set size from `/proc` inside the node
container, and the whole container's memory with `docker stats`:

```bash
docker exec "$CP" sh -c 'for d in /proc/[0-9]*; do c=$(cat $d/comm 2>/dev/null); case $c in kube-apiserver|etcd|kube-scheduler|kube-controller|kubelet) echo "$c $(grep VmRSS $d/status | tr -s " " | cut -d" " -f2) kB";; esac; done'
```

<!-- gate: output -->
```text
kube-scheduler 126036 kB
kube-apiserver 1046224 kB
kube-controller 190052 kB
etcd 207044 kB
kubelet 94516 kB
```

`VmRSS` is in kB. Rounded, the API server holds about 1.0 GB, etcd about 207
MB, the scheduler about 126 MB and the controller manager about 190 MB.

```bash
footprint "$CP"
```

<!-- gate: output -->
```text
p04-04-sched-control-plane: 1.522GiB / 15.61GiB
PSI memory: some avg10=0.00 avg60=0.00 avg300=0.00 total=2
```

The container used 1.52 GiB of the runner's 15.61 GiB. The memory pressure
stall information (PSI) averages for `some` are all zero, which means no
process stalled waiting for memory in the windows they measure. This is a
control-plane cost. The fake nodes ran no workload, and a real node's
kubelet and runtime would add theirs.

### 10. The descheduler as a Job

The scheduler places a Pod when it is created and never comes back to it.
Duplicates can therefore stay together. The [descheduler][desched-readme]
looks at running Pods, picks some by its policy, and evicts them, and the
scheduler places the replacements. It is best effort. The README says it can
run as a Job, a CronJob or a Deployment, and the lab ran it as a Job.
Its policy API is `descheduler/v1alpha2`, kind `DeschedulerPolicy`, with
plugins of two kinds, `deschedule` and `balance`.
The plugins are RemoveDuplicates, LowNodeUtilization, HighNodeUtilization,
RemovePodsViolatingTopologySpreadConstraint,
RemovePodsViolatingInterPodAntiAffinity, RemovePodsViolatingNodeAffinity,
RemovePodsViolatingNodeTaints, RemovePodsHavingTooManyRestarts, PodLifeTime
and RemoveFailedPods. The lab
runs RemoveDuplicates only. LowNodeUtilization, which evicts from busy
nodes in the hope that the replacements land on under-utilized ones, and the
topology spread plugin, which evicts the fewest Pods needed to bring each
domain within its `maxSkew`, are described in the README and not run here.

The lab makes four fake nodes `kwok-d-1` to `kwok-d-4`, a Deployment `dup`
of 8 replicas in `p04-04-dup` with 100m each and the baseline, and puts all
eight on `kwok-d-1` with a cordon trick: it cordons the other three, waits
for the eight to run, and uncordons them. It then waits 20 seconds:

<!-- gate: output -->
```text
8 kwok-d-1
```

Nothing moved. These are the manifests of the descheduler's own namespace.
The namespace carries the `restricted` labels from the header, under the
name `p04-04-desched`. The ClusterRole covers the resources the upstream
Job's role lists, and nothing else ([`kubernetes/`][desched-k8s]):

```yaml
apiVersion: v1
kind: ServiceAccount
metadata: {name: descheduler, namespace: p04-04-desched}
automountServiceAccountToken: true
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata: {name: p04-04-descheduler}
rules:
  - {apiGroups: [events.k8s.io], resources: [events], verbs: [create, update]}
  - {apiGroups: [""], resources: [nodes, namespaces, pods, persistentvolumeclaims], verbs: [get, watch, list]}
  - {apiGroups: [""], resources: [pods/eviction], verbs: [create]}
  - {apiGroups: [scheduling.k8s.io], resources: [priorityclasses], verbs: [get, watch, list]}
  - {apiGroups: [policy], resources: [poddisruptionbudgets], verbs: [get, watch, list]}
  - {apiGroups: [coordination.k8s.io], resources: [leases], verbs: [create, update]}
  - {apiGroups: [coordination.k8s.io], resources: [leases], resourceNames: [descheduler], verbs: [get, patch, delete]}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata: {name: p04-04-descheduler}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: p04-04-descheduler}
subjects: [{kind: ServiceAccount, name: descheduler, namespace: p04-04-desched}]
```

The policy and the Job for the first run, named `default`. The policy keeps
the default evictor (`args: {}`) and runs RemoveDuplicates in `p04-04-dup`
only. The image is pinned by its index digest:

```yaml
apiVersion: v1
kind: ConfigMap
metadata: {name: default, namespace: p04-04-desched}
data:
  policy.yaml: |
    apiVersion: descheduler/v1alpha2
    kind: DeschedulerPolicy
    profiles:
      - name: duplicates
        pluginConfig:
          - name: DefaultEvictor
            args: {}
          - name: RemoveDuplicates
            args:
              namespaces: {include: [p04-04-dup]}
        plugins:
          balance: {enabled: [RemoveDuplicates]}
---
apiVersion: batch/v1
kind: Job
metadata: {name: default, namespace: p04-04-desched}
spec:
  backoffLimit: 0
  template:
    spec:
      serviceAccountName: descheduler
      restartPolicy: Never
      automountServiceAccountToken: true
      securityContext:
        runAsNonRoot: true
        runAsUser: 1000
        runAsGroup: 1000
        seccompProfile: {type: RuntimeDefault}
      containers:
        - name: descheduler
          # registry.k8s.io/descheduler/descheduler:v0.37.0
          image: registry.k8s.io/descheduler/descheduler@sha256:88deef34ff5c85cb69676d7073dd641bd5c35b156bc1ef4a35ca8fbf9644da98
          command: [/bin/descheduler]
          args: [--policy-config-file, /policy/policy.yaml, --cert-dir, /tmp, --v, "4"]
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: [ALL]}
          resources:
            requests: {cpu: 100m, memory: 128Mi}
            limits: {memory: 256Mi}
          volumeMounts:
            - {name: policy, mountPath: /policy, readOnly: true}
            - {name: tmp, mountPath: /tmp}
      volumes:
        - {name: policy, configMap: {name: default}}
        - {name: tmp, emptyDir: {}}
```

The baseline fields are the ones [Part 01 ch.01][p-0101] explains, and the Job
adds three points of its own:

- `runAsUser: 1000` is the user the image declares. The image's own group is
  not read from a source in this chapter, so `runAsGroup: 1000` is the
  lab's choice and the Job ran with it.
- `readOnlyRootFilesystem: true` needs a writable `/tmp` for the
  certificate directory, `--cert-dir /tmp`, which is an `emptyDir`.
- `automountServiceAccountToken: true` is on this Job and its ServiceAccount
  because the Job calls the API. The KWOK controller and the descheduler set
  it `true`; the rest of the lab sets it `false`.

The role grants reading nodes, namespaces, Pods and PVCs, creating evictions
and events, and the leader Lease. It grants no `delete` on Pods: evictions go
through `pods/eviction`, so a PodDisruptionBudget is honoured. The script
checks both sides of that, as the metrics grant was checked. The role may
create an eviction, which is the subresource `eviction` of Pods:

```bash
kubectl auth can-i create pods --subresource=eviction -n p04-04-dup --as=system:serviceaccount:p04-04-desched:descheduler
```

<!-- gate: output -->
```text
yes
```

and it may not delete a Pod:

```bash
kubectl auth can-i delete pods -n p04-04-dup --as=system:serviceaccount:p04-04-desched:descheduler
```

<!-- gate: output -->
```text
no
```

The first run evicted nothing. The helper `dlog` shows the last lines of the
Job's log, and `by_node` the Pods:

```bash
dlog default 5
```

<!-- gate: output -->
```text
reflector.go:434] "Stopping reflector" type="*v1.Pod" resyncPeriod="0s" reflector="k8s.io/client-go/informers/factory.go:178"
reflector.go:434] "Stopping reflector" type="*v1.Node" resyncPeriod="0s" reflector="k8s.io/client-go/informers/factory.go:178"
reflector.go:434] "Stopping reflector" type="*v1.PersistentVolumeClaim" resyncPeriod="0s" reflector="k8s.io/client-go/informers/factory.go:178"
tlsconfig.go:258] "Shutting down DynamicServingCertificateController"
secure_serving.go:262] Stopped listening on [::]:10258
```

```bash
by_node p04-04-dup
```

<!-- gate: output -->
```text
8 kwok-d-1
```

All eight Pods are still on `kwok-d-1`. The log tail shows only shutdown
lines, so the transcript does not print the reason. The Job ran at `--v 4`,
which the README says logs why a Pod is not evictable
([pod evictions][desched-evict]), but `dlog` drops some lines and keeps the
last five, and the shutdown fills them. The cause therefore comes from the
source and not from the recording. In v0.37.0, `IsPodWithLocalStorage`
returns true for a Pod with a `hostPath` or an `emptyDir` volume
([`defaultevictor.go`][defaultevictor] applies the protection). Every Pod
that carries this guide's baseline has an `emptyDir` at `/tmp`, so the
default evictor protects it. That is the likely reason, and it matters for any
team that adopts the baseline and then wonders why the descheduler does
nothing.

The second run uses the same policy with one change, in a ConfigMap and Job
both named `evict-emptydir`. The `DefaultEvictor` args become:

```yaml
          - name: DefaultEvictor
            args: {podProtections: {defaultDisabled: [PodsWithLocalStorage]}}
```

`defaultDisabled` switches off one default protection, here the local
storage one. The rest of the policy is unchanged, including
`namespaces.include`, which scopes the exception to `p04-04-dup`.

```bash
dlog evict-emptydir 8
```

<!-- gate: output -->
```text
profile.go:417] "Total number of evictions/requests" extension point="Balance" evictedPods=6 evictionRequests=0
descheduler.go:252] "Number of evictions/requests" totalEvicted=6 evictionRequests=0
# ...
tlsconfig.go:258] "Shutting down DynamicServingCertificateController"
reflector.go:434] "Stopping reflector" type="*v1.Pod" resyncPeriod="0s" reflector="k8s.io/client-go/informers/factory.go:178"
reflector.go:434] "Stopping reflector" type="*v1.Node" resyncPeriod="0s" reflector="k8s.io/client-go/informers/factory.go:178"
reflector.go:434] "Stopping reflector" type="*v1.PersistentVolumeClaim" resyncPeriod="0s" reflector="k8s.io/client-go/informers/factory.go:178"
```

The log reports six evictions, `evictedPods=6`. The README's one-line
description, one Pod of an owner per node, is not what the plugin does: it
spreads Pods up to the ceiling of the average. The source explains the six
([`removeduplicates.go`][removedup] at v0.37.0, the loop around lines 207 to
216). Eight Pods over four target nodes gives `upperAvg = ceil(8/4) = 2`.
The plugin builds, for each node, a list of the duplicates, and the first
Pod it meets on a node is the original and is left out of that list, so the
crowded node's list holds seven. It evicts from `pods[upperAvg-1:]`, which
is index 1 onward, so six Pods go and two stay on that node. Each of the
other three nodes then receives two replacements from the scheduler.

```bash
by_node p04-04-dup
```

<!-- gate: output -->
```text
2 kwok-d-1
2 kwok-d-2
2 kwok-d-3
2 kwok-d-4
```

<!-- gate: output -->
```text
check: no node holds more than 2 of the 8 duplicates after the run: ok
```

Two Pods per node on four nodes. The scheduler placed the replacements, as
the descheduler's design expects. This is one run on fake nodes: it shows a
policy's effect on placement, not what a real node does with the Pods.

Turning off `PodsWithLocalStorage` lets the descheduler evict a Pod whose
`emptyDir` data lives only on its node and is lost with the Pod. Use it only
where the data is disposable, as the `/tmp` of a stateless replica is, and
scope it as the lab does. A relaxed protection that stays after the reason
is gone is how an exception outlives its purpose. If you keep one, give it
an owner and an end date.

### 11. What Part A cost

At the end of Part A the script reads the footprint once more, after the
scale namespace was deleted and the descheduler had run, and the peak of the
node container since it started:

```bash
footprint "$CP"
```

<!-- gate: output -->
```text
p04-04-sched-control-plane: 1.616GiB / 15.61GiB
PSI memory: some avg10=0.00 avg60=0.00 avg300=0.00 total=2
```

```bash
echo "peak of the node container since it started: $(( $(docker exec "$CP" cat /sys/fs/cgroup/memory.peak 2>/dev/null || echo 0) / 1048576 )) MiB"
```

<!-- gate: output -->
```text
peak of the node container since it started: 2858 MiB
```

The container was at 1.62 GiB at the end, up from the 1.52 GiB of section 9,
and it peaked at 2858 MiB. The PSI memory averages stayed at zero. Part A
ended with every check passing.

## Hands-on: Karpenter's KWOK provider

Part A used the scheduler's own profiles. Part B uses Karpenter, the node
autoscaler, with its KWOK provider, which creates and removes fake nodes the
way Karpenter handles real ones. Every step of Part B ran in the final
recording, and the script ended with `result: every check passed`. Section
12 builds and installs it, and section 13 shows NodeClaims, a NodePool
limit, consolidation and a disruption budget.

### 12. Build and install

The provider's CRDs and controller are the fake-node variant. The README
says to make sure no Karpenter is installed in the cluster
([README][karp-kwok]). The reason below is this chapter's inference: a real
Karpenter in the same cluster would own the same kinds as the build, and
the two would act on each other's nodes. So Part B uses a second cluster,
`p04-04-karp`, created fresh, and checks that no Karpenter exists in it
before anything is installed:

<!-- gate: output -->
```text
Creating cluster "p04-04-karp" ...
Set kubectl context to "kind-p04-04-karp"
kubectl context: kind-p04-04-karp
the cluster was ready after 29 seconds
```

```bash
kubectl api-resources --api-group=karpenter.sh --no-headers | wc -l
```

<!-- gate: output -->
```text
0
```

```bash
kubectl get deploy -A --no-headers | grep -ci karpenter
```

<!-- gate: output -->
```text
0
```

Both are `0`. The README also says to taint existing nodes with
`CriticalAddonsOnly:NoSchedule`, and the script does:

```bash
kubectl taint nodes "$CP" CriticalAddonsOnly:NoSchedule
```

<!-- gate: output -->
```text
node/p04-04-karp-control-plane tainted
```

**The pinned clone.** The script clones Karpenter at the tag `v1.15.2`, which
resolves to commit `8987374bebec3ebe5812b4f7e7c5081f244eeb4d`
([release][karp-release]), and the tag's `go.mod` asks for `go 1.26.11`. The
build uses a golang image of exactly that version, pinned by digest.

```bash
git -C karpenter-src rev-parse HEAD
```

<!-- gate: output -->
```text
8987374bebec3ebe5812b4f7e7c5081f244eeb4d
```

```bash
grep -E '^go ' karpenter-src/go.mod
```

<!-- gate: output -->
```text
go 1.26.11
```

```bash
ls karpenter-src/kwok
```

<!-- gate: output -->
```text
README.md
apis
charts
cloudprovider
examples
main.go
options
tools
utils
```

The script then checks the clone against the pinned commit, the golang
image against `go.mod`, and kubectl, ko and Helm against their SHA-256
values. The ko and Helm values also come from the projects' published
checksum files:

<!-- gate: output -->
```text
check: the clone is the pinned commit: ok
check: the golang image is the version go.mod asks for: ok
kubectl v1.37.2 (linux): sha256 c04487523e7aa7d1... matches the pin and the published file
ko v0.19.1: sha256 635ac6ea3fd376c9... matches the pin and the published file
helm v3.22.1: sha256 896cf63684a42a72... matches the pin and the published file
```

The script stops here if the clone or the golang image fails its check,
before anything is built, and it deletes a download that fails its
checksum.

**The build container, and the Docker socket.** Karpenter's Makefile builds
with `ko`, which loads the image into the kind node. The script runs `make`
inside the pinned golang container. This block is an excerpt of the script's
`mk` function, not a command to paste: the `make ...` stands for the command
the script passes, and the script also sets git's `safe.directory` so git
accepts the mounted clone. Read the second line of the `docker run`
carefully:

```bash
docker run --rm --name p04-04-ko-build --network host \
  -v /var/run/docker.sock:/var/run/docker.sock \
  -v "$work/karpenter-src:/src" -v "$work/ctools:/ctools:ro" \
  -v "$KUBECONFIG:/kubeconfig:ro" -w /src \
  -e KUBECONFIG=/kubeconfig -e KWOK_REPO=kind.local \
  -e KIND_CLUSTER_NAME="$B" -e HELM_OPTS -e KO_DEFAULTBASEIMAGE="$KO_BASE" \
  -e GOMAXPROCS=3 -e GOMEMLIMIT=1800MiB \
  "$GOLANG_IMG" sh -c "make ..."
```

The container mounts the Docker socket. A process with the socket can start
any container with any mount, so the build is root-equivalent on the host. The
lab accepts that only on a throwaway local engine, and the script refuses to
run if `DOCKER_HOST` or the Docker context points at a remote engine. Do the
same: never mount the socket on a shared host or a runner that serves other
jobs. `KWOK_REPO=kind.local` and `KIND_CLUSTER_NAME` are the two variables
the README names for kind, and `GOMAXPROCS` and `GOMEMLIMIT` cap the Go
build for the runner.

**KWOK, as upstream installs it.** `make install-kwok` runs
[`hack/install-kwok.sh`][karp-install], which installs KWOK v0.8.0 into
`kube-system` with one partition and then Karpenter's own stages. It runs
as root there, with the release manifest's own settings, and `kube-system`
is exempt from Pod Security on the lab cluster, so it is admitted. That
exemption belongs to the cluster's configuration; it is not a label this
guide sets, and it is the opposite of the restricted block of section 2.
It is also not pinned the way section 2's KWOK is. The script fetches
KWOK's `deployment.yaml`, `service.yaml` and `kwok.yaml` with `curl` from
`raw.githubusercontent.com` at the tag, with no checksum, builds them with
remote kustomize bases at `?ref=v0.8.0`, and sets the image by tag
(`newTag: v0.8.0`), not by digest. This guide accepts that only because the
cluster is thrown away. If you want it pinned, use the recipe of section 2
instead.

```bash
make install-kwok
```

<!-- gate: output -->
```text
exit=0
stage.kwok.x-k8s.io/pod-delete configured
stage.kwok.x-k8s.io/pod-unhealthy created
container memory peak: 58 MiB
```

**The build and the install.** `make apply` depends on `verify` (`go mod
tidy`, `go generate` and the linters) and on `build` (`ko build -B
sigs.k8s.io/karpenter/kwok`), then applies the CRDs and runs `helm upgrade
--install` ([Makefile][karp-makefile]). Two options matter:

- `-o verify` skips the code generation and the linters, so the step builds
  and installs and nothing more.
- `IMG_DIGEST=` is empty on purpose. With `KWOK_REPO=kind.local`, `ko` prints
  no digest, so the Makefile would pass the whole image string as
  `controller.image.digest`. An earlier run of this lab showed the Pod in
  `InvalidImageName` for that reason; this recording shows only the fixed
  command.

The Makefile also has `build-with-kind` and `apply-with-kind` targets, which
upload the image straight onto the kind control plane. This lab keeps `make
apply` as the README says, because `apply-with-kind` turns on
`serviceMonitor.enabled`, which needs the Prometheus Operator's ServiceMonitor
CRD.

```bash
make -o verify KARPENTER_NAMESPACE=p04-04-karpenter IMG_DIGEST= apply
```

<!-- gate: output -->
```text
exit=0
2026/12/12 09:33:12 Loading kind.local/kwok:693c6c76fd470473551466205139a67590ad20351cda69ccd2fcae87329712e5
2026/12/12 09:33:16 Loaded kind.local/kwok:693c6c76fd470473551466205139a67590ad20351cda69ccd2fcae87329712e5
    --set controller.image.repository=kind.local/kwok \
Release "karpenter" does not exist. Installing it now.
STATUS: deployed
make apply took 131 seconds
container memory peak: 3146 MiB
```

`apply` took 131 seconds, and the build container's cgroup memory peak was
3146 MiB. The chart goes to `p04-04-karpenter`, a namespace labelled
`restricted`. The script's rollout waits report the Karpenter Deployment
and the KWOK controller `kwok-controller-a` in `kube-system`:

<!-- gate: output -->
```text
deployment "karpenter" successfully rolled out
deployment "kwok-controller-a" successfully rolled out
```

```bash
kubectl -n p04-04-karpenter get deploy,pod -o wide | cut -c1-120
```

<!-- gate: output -->
```text
NAME                        READY   UP-TO-DATE   AVAILABLE   AGE   CONTAINERS   IMAGES                                  
deployment.apps/karpenter   1/1     1            1           12s   controller   kind.local/kwok:693c6c76fd47047355146620

NAME                             READY   STATUS    RESTARTS   AGE   IP           NODE                        NOMINATED N
pod/karpenter-6c5f98d775-v8qm6   1/1     Running   0          12s   10.244.0.6   p04-04-karp-control-plane   <none>     
```

The Karpenter Pod was admitted under `restricted` and is Running. The KWOK
controller and the four CRDs are there too:

```bash
kubectl -n kube-system get deploy | grep -E 'kwok|NAME'
```

<!-- gate: output -->
```text
NAME                READY   UP-TO-DATE   AVAILABLE   AGE
kwok-controller-a   1/1     1            1           2m23s
```

```bash
kubectl get crd | grep -E 'karpenter|NAME' | cut -c1-80
```

<!-- gate: output -->
```text
NAME                                   SCOPE        VERSIONS            CREATED 
kwoknodeclasses.karpenter.kwok.sh      Cluster      v1alpha1(storage)   2026-12-
nodeclaims.karpenter.sh                Cluster      v1(storage)         2026-12-
nodeoverlays.karpenter.sh              Cluster      v1alpha1(storage)   2026-12-
nodepools.karpenter.sh                 Cluster      v1(storage)         2026-12-
```

The script's readiness checks passed:

<!-- gate: output -->
```text
check: the Karpenter controller is Ready: ok
check: the KWOK controller of the recipe is Ready: ok
```

**The chart values.** The script sets `HELM_OPTS` to lab-sized values: 250m
of CPU and 512Mi of memory requested, and a 1Gi memory limit. Setting
`HELM_OPTS` replaces the Makefile's default, which asks for more and also
sets three feature gates to `true`: `nodeRepair`, `capacityBuffer` and
`staticCapacity` ([Makefile][karp-makefile]). The chart's `values.yaml`
gives a default to only `spotToSpotConsolidation`, `nodeRepair` and
`podDeletionCostManagement`, and its Deployment template renders
`StaticCapacity={{ .Values.settings.featureGates.staticCapacity }}`
([`values.yaml`][karp-values], [Deployment template][karp-deploy]). With no
value the template renders an empty string, and the controller panics at
start with `invalid value of StaticCapacity` because it cannot parse
the empty string as a boolean. An earlier version of this lab left both
gates out and its controller crashed at start. The script now adds
`settings.featureGates.staticCapacity=false` and
`settings.featureGates.capacityBuffer=false`. If you pass your own
`HELM_OPTS`, keep the gates that the chart does not default.

### 13. What the controller does with Pending Pods

This section ran. Check each field against the
[NodePool CRD at v1.15.2][karp-crd] and the [disruption docs][karp-disruption]
before you rely on it.

When the scheduler cannot place a Pod, Karpenter reads the Pod, picks a
NodePool whose requirements fit it, and creates a NodeClaim for a new node.
The NodeClaim is the request; the Node is what results. The KWOK provider's
Node carries the annotation `kwok.x-k8s.io/node: fake` like any fake node.
Its instance types are generated, not read from a price list: families `c`,
`s` and `m` with 2, 4 and 8 GiB per CPU, sizes from 1 to 256 CPU, amd64 and
arm64, linux and windows, zones `test-zone-a` to `test-zone-d`, spot and
on-demand, priced linearly by CPU and memory
([`gen_instance_types.go`][karp-gen]). The provider adds the labels
`karpenter.kwok.sh/instance-type`, `instance-size`, `instance-family` and
`instance-cpu`. A real Karpenter has none of them, so a NodePool that selects
on them does not move to a cloud unchanged.

This is the NodePool and `KWOKNodeClass` the script applies:

```yaml
apiVersion: karpenter.sh/v1
kind: NodePool
metadata: {name: default}
spec:
  template:
    spec:
      requirements:
        - {key: kubernetes.io/arch, operator: In, values: [amd64]}
        - {key: kubernetes.io/os, operator: In, values: [linux]}
        - {key: karpenter.sh/capacity-type, operator: In, values: [on-demand]}
        - {key: karpenter.kwok.sh/instance-family, operator: In, values: [s]}
        - {key: karpenter.kwok.sh/instance-cpu, operator: In, values: ["4"]}
      nodeClassRef: {group: karpenter.kwok.sh, kind: KWOKNodeClass, name: default}
      expireAfter: 720h
  limits: {cpu: "16"}
  disruption:
    consolidationPolicy: WhenEmptyOrUnderutilized
    consolidateAfter: 10s
    budgets: [{nodes: "100%"}]
---
apiVersion: karpenter.kwok.sh/v1alpha1
kind: KWOKNodeClass
metadata: {name: default}
```

Read the fields this way:

- `requirements` narrows the instance types and zones the NodePool may use.
- `limits.cpu` caps the total CPU the NodePool may create. When Pods stay
  Pending, compare the NodePool's `status.resources` with it.
- `consolidationPolicy` is `WhenEmpty` or `WhenEmptyOrUnderutilized` (the
  default). The v1.15.2 CRD also lists `Balanced` without saying what it
  does, and the lab does not use it. `WhenEmpty` removes only nodes with no
  workload Pods. `WhenEmptyOrUnderutilized` also moves Pods off underused
  nodes.
- `consolidateAfter` is how long a node must be stable before consolidation.
  `Never` turns consolidation off.
- `budgets` limit how many nodes may be disrupted at once, and default to one
  budget of `nodes: 10%`. `nodes: "0"` allows none. A budget can name
  reasons, such as `Underutilized`, `Empty`, `Drifted` or `Unhealthy`, and
  take a `schedule` with a `duration`.

**NodeClaims for Pending Pods.** The script applies the NodePool, then a
Deployment of 5 Pods that ask for 1 CPU each, in the namespace `p04-04-app`
(created with the `restricted` labels). This is the manifest, with the
baseline. It has no `nodeSelector` and no toleration. The control-plane node
is tainted and has no room, so the Pods sit Pending, and that is what makes
Karpenter act. The image is the `pause` image, pinned by digest:

```yaml
apiVersion: apps/v1
kind: Deployment
metadata: {name: inflate, namespace: p04-04-app}
spec:
  replicas: 5
  selector: {matchLabels: {app: inflate}}
  template:
    metadata: {labels: {app: inflate}}
    spec:
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65532
        runAsGroup: 65532
        seccompProfile: {type: RuntimeDefault}
      containers:
        - name: app
          # registry.k8s.io/pause:3.10
          image: registry.k8s.io/pause@sha256:ee6521f290b2168b6e0935a181d4cff9be1ac3f505666ef0e3c98fae8199917a
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: [ALL]}
          resources:
            requests: {cpu: "1", memory: 64Mi}
            limits: {memory: 64Mi}
          volumeMounts: [{name: tmp, mountPath: /tmp}]
      volumes: [{name: tmp, emptyDir: {}}]
```

The result:

<!-- gate: output -->
```text
5 Pods Running on 2 Karpenter nodes 5 seconds after the Deployment was applied
```

Five seconds after the Deployment, the Pods were Running on two fake nodes
that two NodeClaims made. Each node has 3900m of allocatable CPU, so three
Pods of 1 CPU fit on it and the fourth and fifth need a second node:

```bash
kubectl get nodeclaims -o custom-columns='NAME:.metadata.name,TYPE:.metadata.labels.node\.kubernetes\.io/instance-type,CAPACITY:.metadata.labels.karpenter\.sh/capacity-type,READY:.status.conditions[?(@.type=="Ready")].status'
```

<!-- gate: output -->
```text
NAME            TYPE               CAPACITY    READY
default-p8tlg   s-4x-amd64-linux   on-demand   True
default-rk7mt   s-4x-amd64-linux   on-demand   True
```

```bash
kubectl get nodes -l karpenter.sh/nodepool=default -o custom-columns='NAME:.metadata.name,CPU:.status.allocatable.cpu,PODS:.status.allocatable.pods,ZONE:.metadata.labels.topology\.kubernetes\.io/zone'
```

<!-- gate: output -->
```text
NAME                                                      CPU     PODS   ZONE
kwok-default-p8tlg-guardiannight-2-rgeqewfbrx-533820713   3900m   64     test-zone-a
kwok-default-rk7mt-armstone-1-hfstlkinqm-2863775343       3900m   64     test-zone-b
```

The NodePool asked for the `s` family at 4 CPU, and the NodeClaims are of
type `s-4x-amd64-linux`, on-demand, in two of the provider's zones. The
script's check agrees:

<!-- gate: output -->
```text
check: 5 Pods run on fake nodes Karpenter made: ok
```

**A NodePool limit (deliberate).** The script scales the Deployment to 20
Pods, against `limits.cpu: "16"`, and waits 45 seconds. The Pods split into
Running and Pending:

```bash
kubectl -n p04-04-app get pods --no-headers | awk '{c[$3]++} END{for(k in c) print c[k], k}'
```

<!-- gate: output -->
```text
15 Running
5 Pending
```

The NodePool's status shows what Karpenter counts, and the last
`FailedScheduling` event of the namespace says why the other five wait:

```bash
kubectl get nodepool default -o jsonpath='{.status.resources}{"\n"}'
```

<!-- gate: output -->
```text
{"cpu":"14500m","ephemeral-storage":"0","memory":"1146Mi","nodes":"5","pods":"24"}
```

```bash
kubectl -n p04-04-app get events --field-selector reason=FailedScheduling -o jsonpath='{.items[-1:].message}{"\n"}' | cut -c1-230
```

<!-- gate: output -->
```text
Failed to schedule pod, all available instance types exceed limits for nodepool (NodePool=default)
```

Karpenter stopped at five nodes and made no more, and the event names the
limit. Do not read the limit as an exact sum of node sizes: five nodes
of 3900m allocatable would be 19500m, not the 14500m the status shows, and
this run does not say how Karpenter counts. Five nodes of 4 CPU is 20 CPU
against a limit of 16, so the limit did not hold as a hard cap in this run.
Treat `limits` as a brake that can be overrun, as [10.06][p-1006] says, and
size it with headroom. What the run shows is that a NodePool limit leaves
Pods Pending, with an event on the Pod that names the NodePool.

**Consolidation.** The script scales the Deployment to 1 Pod and prints the
node count every 10 seconds. The empty nodes go after `consolidateAfter`,
which is 10 seconds:

<!-- gate: output -->
```text
after   0 s: 5 Karpenter nodes, 5 NodeClaims
after  11 s: 5 Karpenter nodes, 5 NodeClaims
after  21 s: 4 Karpenter nodes, 4 NodeClaims
after  31 s: 4 Karpenter nodes, 4 NodeClaims
after  41 s: 1 Karpenter nodes, 1 NodeClaims
after  51 s: 1 Karpenter nodes, 1 NodeClaims
```

Four of the five nodes were removed within about 41 seconds, and one is
left, holding the one Pod. The reason is in the events:

```bash
kubectl get events -A --field-selector reason=DisruptionTerminating -o custom-columns=REASON:.reason,OBJECT:.involvedObject.name,MESSAGE:.message | head -5 | cut -c1-200
```

<!-- gate: output -->
```text
REASON                  OBJECT                                                    MESSAGE
DisruptionTerminating   default-p8tlg                                             Disrupting NodeClaim: Empty
DisruptionTerminating   default-pmt6d                                             Disrupting NodeClaim: Empty
DisruptionTerminating   default-qwsh6                                             Disrupting NodeClaim: Empty
DisruptionTerminating   default-rj6qp                                             Disrupting NodeClaim: Empty
```

Each says `Disrupting NodeClaim: Empty`: these nodes held no workload Pods.
The surviving NodeClaim shows the condition Karpenter checks before it
consolidates a node:

```bash
kubectl get nodeclaims -o custom-columns='NAME:.metadata.name,CONSOLIDATABLE:.status.conditions[?(@.type=="Consolidatable")].status'
```

<!-- gate: output -->
```text
NAME            CONSOLIDATABLE
default-rk7mt   True
```

<!-- gate: output -->
```text
check: consolidation left fewer nodes than the limit allowed: ok
```

**A disruption budget.** The script patches the budget to `nodes: "0"`,
scales the Deployment to 0 and waits 60 seconds. The node that held the last
Pod is now empty, and `consolidateAfter` passed long ago, so without a budget
it would be removed:

```bash
kubectl get nodes -l karpenter.sh/nodepool=default --no-headers | wc -l
```

<!-- gate: output -->
```text
1
```

The node is still there after a minute, and its NodeClaim is
`Consolidatable`. The events say why:

```bash
kubectl get events -A --field-selector reason=DisruptionBlocked -o custom-columns=REASON:.reason,OBJECT:.involvedObject.name,MESSAGE:.message | head -3 | cut -c1-200
```

<!-- gate: output -->
```text
REASON              OBJECT                                                MESSAGE
DisruptionBlocked   default-rj6qp                                         Node is nominated for a pending pod
DisruptionBlocked   default                                               No allowed disruptions for disruption reason Underutilized due to blocking budget
```

The second line is the budget: `No allowed disruptions for disruption reason
Underutilized due to blocking budget`. The first line is an earlier block
of another kind, a node nominated for a Pod that was still pending, and is
not the budget. The script's check passes: the budget kept an empty node
for a minute.

<!-- gate: output -->
```text
check: the budget kept an empty node for a minute: ok
```

Then the script patches the budget back to `100%`:

<!-- gate: output -->
```text
the budget was set to 100% and the last node was gone 31 seconds later
check: the empty node went once the budget allowed it: ok
```

The empty node stayed for a minute under a budget of 0 and went 31 seconds
after the budget allowed it. The event names the reason `Underutilized`
for a node that held no Pod by then. The run does not settle which reason
Karpenter gives such a node, and budgets can target reasons, so read the
event's reason before you tune a budget.

A Pod can keep its node out of consolidation with the annotation
`karpenter.sh/do-not-disrupt: "true"`, and a PodDisruptionBudget that blocks a
voluntary disruption can stop a node being removed
([disruption docs][karp-disruption]). The run did not use either. The
chart's controller container already sets `runAsNonRoot`, UID 65536, the
`RuntimeDefault` seccomp profile, no privilege escalation, `drop: ALL` and a
read-only root filesystem ([Deployment template][karp-deploy]), which is why
it was admitted under `restricted`. Part B's footprint is below. Remember
that KWOK shows control-plane load only: a Pod on a fake node proves nothing
about a real one.

```bash
footprint "$CP"
```

<!-- gate: output -->
```text
p04-04-karp-control-plane: 788.5MiB / 15.61GiB
PSI memory: some avg10=0.00 avg60=0.00 avg300=0.00 total=14
```

```bash
echo "peak of the node container since it started: $(( $(docker exec "$CP" cat /sys/fs/cgroup/memory.peak 2>/dev/null || echo 0) / 1048576 )) MiB"
```

<!-- gate: output -->
```text
peak of the node container since it started: 1621 MiB
```

The second cluster held 788.5 MiB at the end and peaked at 1621 MiB. The
build container peaked at 3146 MiB on top of that, as section 12 showed, so
Part B needs the larger of the two at build time. The PSI averages stayed at
zero.

### 14. Autoscaling triage

Use the table when a Pod stays Pending, or when a node stays up that you
expected to go. Each cell names a place to look, not a certain cause.

| Question | Karpenter | cluster-autoscaler |
|---|---|---|
| Pod event | `FailedScheduling` | `NotTriggerScaleUp` |
| What decides growth | NodePool `limits`, `requirements` | node group size |
| More detail | NodeClaim conditions | `cluster-autoscaler-status` |
| Why a node stays | budgets, `consolidateAfter` | unneeded time, threshold |
| Pod that blocks it | `do-not-disrupt` | `safe-to-evict: "false"` |
| Shared blocker | PodDisruptionBudget | PodDisruptionBudget |
| Cloud quota or throttling | provider error text | provider error text |

A Pod that stays Pending, or a node that never arrives, can also come from a
cloud quota or a throttled cloud API call. The provider's error text tells
those apart from a scheduling problem. [10.06 section 5d][c-10-06] lists the
texts and shows how to tell a quota from throttling.

The scheduler's own view helps with both. Read `FailedScheduling` and the
`plugin` label of `scheduler_unschedulable_pods` first (section 5), because a
Pod that no autoscaler can help, such as one with an unsatisfiable selector,
looks the same from outside. The recording's line,
`scheduler_unschedulable_pods{plugin="NodeResourcesFit",...} 1`, means one Pod
was rejected by the fit filter.

For the Cluster Autoscaler, the defaults are `--scale-down-unneeded-time`
10m, `--scale-down-delay-after-add` 10m, `--scale-down-utilization-threshold`
0.5 and `--scan-interval` 10s. Scale-down is blocked by Pods with
`cluster-autoscaler.kubernetes.io/safe-to-evict: "false"`, restrictive
PodDisruptionBudgets, local storage, Pods without a controller, and
`kube-system` Pods without a PDB. A node annotation
`cluster-autoscaler.kubernetes.io/scale-down-disabled: "true"` excludes the
node on purpose, so check for it first ([FAQ][ca-faq-params],
[FAQ][ca-faq-block]). Its events are `NotTriggerScaleUp` ("CA couldn't find
node group that can be scaled up to make this pod schedulable"),
`TriggeredScaleUp`, `ScaleDown` and `ScaleDownFailed` ([FAQ][ca-faq-events]).

**The Cluster Autoscaler has a KWOK provider too.** It lives in
`cloudprovider/kwok` on the release branches of `kubernetes/autoscaler`
and has moved to the `kwok` directory of `kubernetes-sigs/cluster-autoscaler`.
You install it with the chart option `cloudProvider=kwok`, or with
`--cloud-provider=kwok` ([provider source][ca-kwok-src], [new home][ca-kwok]).
This chapter cites it and did not run it. [06.06][c-06-06] runs it with fake
nodes. One Cluster Autoscaler run on real nodes, with the `clusterapi`
provider, is in [19.08][c-19-08] (steps 14 to 18). Fake nodes and an
autoscaler that manages real nodes never share a cluster: the autoscaler
cannot tell a fake node from a real one, and its scale-down rules apply to
whatever it finds.

## How it works under the hood

### One scheduling attempt

The scheduler keeps a queue of Pods that need a node and takes one at a time.
The scheduling cycle chooses a node: filter plugins remove every node that
cannot run the Pod, score plugins rank the rest, and the weighted sums
decide. The binding cycle then runs Reserve, Permit, PreBind, Bind and
PostBind ([framework][framework]). Bind is an API call, and it is the step
that waits on the client's rate limit. Section 9 is the lab's proof that a
slow bind shows up as a slow attempt even when filter and score are fast.

### Queues and QueueingHint

A Pod that no node can run is parked, and is requeued only when something
changes that might make it schedulable. Each plugin registers the cluster
events it cares about, and its QueueingHint callback answers whether the Pod
goes to the active queue or the backoff queue. A Pod that NodeResourcesFit
rejected is therefore woken by the events that plugin registers, not by every
change in the cluster. Section 5 saw a requeue after a Node add, and the
hint's counter for it. The related gates are `SchedulerAsyncPreemption`
(section 6); `SchedulerAsyncAPICalls`, beta, which moves API calls out of
the scheduling cycle (it was on by default in 1.34 and 1.35 and is off by
default again at v1.37.0 because of API client throttling, per
[`kube_features.go`][kube-features] at v1.37.0 and Kubernetes changelog PR
135903, so check your cluster's flags before you rely on it); and
`OpportunisticBatching`, beta and on from 1.35, which reuses scheduling
results for equivalent Pods. The lab did not isolate the effect of either.

### What makes a node fake

KWOK manages a Node only when it matches the controller's selector, which in
v0.8.0 is the annotation `kwok.x-k8s.io/node=fake`
([manage nodes and Pods][kwok-nodes]). The usual contract adds the label
`type: kwok` and the taint `kwok.x-k8s.io/node=fake:NoSchedule`, and Pods
tolerate the taint and select the label. The lease duration is 40 seconds
([v0.8.0 defaults][kwok-yaml-src]). The lab put its own label, `group`, on
each set of nodes so each step could select one.

## Production notes

**In production:** do not tune score weights on a live cluster without a
canary profile. Add a second profile with the new weights, point one
non-critical workload at it with `schedulerName`, and compare where the Pods
land. A change to `default-scheduler` moves every Pod that uses it.

**In production:** a bad scheduler configuration can stop scheduling. Keep
the previous file next to the new one so you can put it back. After every
change, check that the scheduler restarted and runs with the flags you
expect, with the flag check in the Quick Reference. A file on disk does not
prove what the scheduler loaded.

**In production:** many managed control planes do not expose the scheduler's
configuration, so check yours. For a second profile there, run a second
scheduler as its own Deployment with its own configuration, ServiceAccount
and RBAC, under the [baseline][p-0101]. A Pod that names a scheduler nobody
runs stays Pending.

**In production:** never run KWOK, or a Karpenter build with its KWOK
provider, in a production cluster, and never beside a real autoscaler. The
Karpenter build here came from a pinned clone and is for the lab. A build
that mounts the Docker socket stays on a throwaway engine. Its KWOK came from
upstream's install script by tag, unverified, which a lab cluster tolerates
and a cluster you keep should not.

**In production:** run the descheduler as a CronJob, not a one-off Job, with
a policy that respects PodDisruptionBudgets and sets `nodeFit: true`, which
is off by default, so a Pod is evicted only if it would fit on another node
([README][desched-evict]). Keep the `PodsWithLocalStorage` protection on
unless you have checked that losing `emptyDir` data is acceptable. Section
10 showed why that protection matters under the baseline.

**In production:** a scale test of 3000 Pods measures the control plane and
not the kubelet. The lab held 3000 fake Pods with the API server at about
1.0 GB and etcd at about 207 MB, and those are the control plane's costs, not
a real node's. A node that lists thousands of Pods has its own costs.

**In production:** etcd without fsync is lab only. A crash can lose writes the
API server already acknowledged. The [platform team chapter][p-0509] covers
how a team records and reviews exceptions.

## Cited, not run

The recording ran Part A and Part B in full. These parts of the plan rest
on sources you can read, and the recording did not run them:

- **The Cluster Autoscaler KWOK provider.** Cited, not run. Source:
  [`cloudprovider/kwok`][ca-kwok-src] on the release branches.
- **LowNodeUtilization and topology spread violations in the descheduler.**
  The lab ran RemoveDuplicates only. Source: the [README][desched-readme]
  entries for `LowNodeUtilization` and
  `RemovePodsViolatingTopologySpreadConstraint`.
- **The descheduler's refusal reason.** The run shows eight Pods still on one
  node, and not the log line saying why: the script's filter and tail dropped
  it. The local-storage cause comes from [`defaultevictor.go`][defaultevictor]
  at v0.37.0, not from the recording.
- **The API server's object counts.** The script grepped `/metrics` for
  `apiserver_storage_objects` and `etcd_db_total_size_in_bytes`, and it
  printed nothing, so the chapter reports no object counts or database size.
  Control-plane memory comes from `/proc` and `docker stats` instead.
- **QueueingHint skipping an event.** The run shows one `NodeAdd` hint that
  answered `Queue`. It has no event that a hint would skip, and no run
  without hints, so it does not show what the hints save.
- **Karpenter disruption reasons.** The run shows a budget of 0 holding an
  empty node and a `DisruptionBlocked` event that names `Underutilized`.
  It does not try per-reason budgets, `schedule` with `duration`,
  `do-not-disrupt` or a blocking PodDisruptionBudget.
- **How Karpenter counts a limit.** The NodePool status shows 14500m of CPU
  for five nodes, and the chapter does not derive it.
- **A second run of the client-rate result.** One run, so section 9 reports
  a measured result and not a rule, and the `qps` and `burst` values moved
  together.
- **A smaller host.** The recording ran on a 16 GiB runner and does not show
  whether Part B's build fits a smaller one.

## Quick Reference

### Commands

The flags the scheduler container runs with, after a change:

```bash
kubectl -n kube-system get pod -l component=kube-scheduler -o jsonpath='{.items[0].spec.containers[0].command}{"\n"}' | tr ',' '\n' | grep -E 'config|--v='
```

Why a Pod did not schedule, from its event:

```bash
kubectl -n NAMESPACE get events --field-selector reason=FailedScheduling -o jsonpath='{.items[0].message}{"\n"}'
```

Pods per node, from `by_node` in the helper block at the top of the
hands-on part:

```bash
kubectl -n NAMESPACE get pods -o jsonpath='{range .items[*]}{.spec.nodeName}{"\n"}{end}' | sort | uniq -c
```

The scheduler's `/metrics` needs authorization for the non-resource URL
`/metrics`, so give the scraper only that grant (section 5). The KWOK
container's security context, and the descheduler's log tail:

```bash
kubectl -n p04-04-kwok get pod -o jsonpath='{.items[0].spec.containers[0].securityContext}{"\n"}'
kubectl -n p04-04-desched logs job/default | tail -20
```

### The configuration, with a second profile that packs

```yaml
apiVersion: kubescheduler.config.k8s.io/v1
kind: KubeSchedulerConfiguration
clientConnection:
  kubeconfig: /etc/kubernetes/scheduler.conf
leaderElection:
  leaderElect: true
profiles:
  - schedulerName: default-scheduler
  - schedulerName: binpack-scheduler
    plugins:
      score:
        disabled:
          - name: PodTopologySpread
          - name: NodeResourcesBalancedAllocation
    pluginConfig:
      - name: NodeResourcesFit
        args:
          scoringStrategy:
            type: MostAllocated
            resources:
              - {name: cpu, weight: 1}
              - {name: memory, weight: 1}
              - {name: nvidia.com/gpu, weight: 3}
```

### Checklist

- [ ] The previous scheduler configuration is kept next to the new one.
- [ ] The profile's name is the one Pods set in `schedulerName`.
- [ ] A canary workload runs on the new profile before the default moves.
- [ ] The scheduler restarted and the flag check shows the `--config` path.
- [ ] Every fake node has the annotation, the taint and a label to select.
- [ ] KWOK runs in its own `restricted` namespace, non-root, by digest.
- [ ] No fake node, KWOK or Karpenter KWOK build is in production.
- [ ] The descheduler runs as a CronJob with `nodeFit` and a narrow role.
- [ ] No build mounts the Docker socket except on a throwaway engine.

## Test your understanding

> Try each before opening the answer. The attempt is the exercise.

1. **A CI job asks for create and patch rights on Nodes, so its pipeline can
   build the fake fleet. What do you tell it?**
    <details><summary>Show answer</summary>

    Creating a Node lets its creator attract Pods to it, and the taint is the
    only barrier for ordinary Pods. Patching `nodes/status` can make a fake
    Node look Ready. Give node writes to the KWOK controller's ServiceAccount
    in its own namespace, and let an administrator create nodes by hand. CI
    gets no node rights. Eviction is the same kind of power: the
    descheduler's role includes `pods/eviction`, so grant that verb only to
    the descheduler's ServiceAccount.

    </details>

2. **Upstream's `make install-kwok` puts KWOK in `kube-system`, as root.
   Section 2 puts it in its own namespace. Why is the first a poor default
   and what do you change?**
    <details><summary>Show answer</summary>

    The image declares no `USER`, so it runs as root unless the Pod says
    otherwise, and the release manifest mounts its config at
    `/root/.kwok/kwok.yaml`, a path only root can read. In `kube-system`, which
    the lab cluster exempts from Pod Security, a root controller with the
    `exempt` FlowSchema and rights to patch Pod status is a valuable target
    ([release manifest][kwok-yaml]). Run KWOK in its own `restricted`
    namespace, set `runAsNonRoot` and a numeric user on the Pod, and move
    the config to a path that user can read, as section 2's overlay does.

    </details>

3. **A build job mounts the host's Docker socket so it can build images. What
   does that cost?**
    <details><summary>Show answer</summary>

    Access to the socket is root on the host that runs the daemon, because a
    client can start a container with the host filesystem mounted. Section 12
    used it so the build could load its image into the kind node through the
    local engine, which was a throwaway one, and the script refuses a remote
    engine. Elsewhere, prefer a build that
    needs no daemon, and run one that does on a disposable runner that holds
    no other secrets.

    </details>

4. **Section 3 gave 2 per node with the default profile, and a profile that
   only set `MostAllocated` gave the same. Why, and why is 7 the most one node
   holds when the plugins are off?**
    <details><summary>Show answer</summary>

    The likely cause is PodTopologySpread: its built-in default constraints
    apply to Pods that belong to a ReplicaSet, and they pull each Pod toward
    the emptier nodes. NodeResourcesBalancedAllocation is unmeasured; the
    section 4 log shows it tied for a bare Pod. The run turned both off
    together, so it cannot attribute the spread to either, and turning them off
    in score removed the pull. The cap of 7 is arithmetic: each node also runs
    a kindnet Pod of 100m, so seven Pods of 500m make 3.6 of 4 CPU, and an
    eighth would need 4.1.

    </details>

5. **The attempt histogram ended with a sum of 49491.50 seconds over 3425
   attempts. Why is the mean 14.45 s, and why does that not mean the
   scheduler takes 14.45 s to decide a Pod?**
    <details><summary>Show answer</summary>

    49491.50 divided by 3425 is 14.45, cumulative since the scheduler
    started and including 425 early attempts that added 21.70 s. Each
    attempt's duration includes the bind, and the bind waited on the client's
    rate limit, 50 per second by default. The mean measures the wait at the
    bind, not filter and score. In one run, raising `qps` to 300 with `burst`
    600 brought the mean to 0.01 s and 3000 Pods to 29 s. That is one run, so
    treat it as a strong hypothesis.

    </details>

6. **The descheduler run with the default evictor left all eight duplicates
   in place. Why, and what did the fix cost?**
    <details><summary>Show answer</summary>

    Each Pod mounts an `emptyDir` at `/tmp`, which the guide's baseline
    requires. The default evictor counts an `emptyDir` as local storage and
    protects the Pod, so nothing was evictable. The transcript does not print
    that reason, so it comes from the evictor's source. Switching off
    `PodsWithLocalStorage` for the evictor evicted six Pods and left two on
    each of four nodes: the plugin spreads to the ceiling of the average,
    `ceil(8/4) = 2`, and evicts the Pods beyond the second on a node. The
    cost is that a Pod's `emptyDir` data is lost when it is evicted, which is
    acceptable only for scratch space you have checked, so scope the
    exception to the namespace as the lab does.

    </details>

7. **Why does a fake Pod prove nothing about a node, and what does the
   3000-Pod run still tell you?**
    <details><summary>Show answer</summary>

    KWOK has no kubelet and no container runtime, so a fake Pod shows how the
    scheduler and API server handled it and nothing about image pulls,
    probes or memory pressure on a real node ([KWOK][kwok-home]). The 3000-Pod
    run is a control-plane result: how the scheduler, the API server and etcd
    behaved under that many objects.

    </details>

## Further reading

- Ibryam and Huß, *Kubernetes Patterns*, 2nd edition (O'Reilly), chapter 6,
  "Automated Placement".
- [Scheduler configuration][sched-config]: profiles, plugins, weights and
  the `v1` API.
- [KWOK in cluster][kwok-cluster] and [KWOK][kwok-home]: the stages, the
  node contract and the limits of a fake cluster.
- [The descheduler README at v0.37.0][desched-readme]: the policy format, the
  plugins and the evictor's protections.
- [Karpenter documentation][karp-docs] and the [KWOK README at
  v1.15.2][karp-kwok]: NodePools, disruption and the lab build.
- [The cluster-autoscaler FAQ][ca-faq]: the parameters, the events and the
  Pods that block scale-down.
- [Scheduler performance tuning][perf-tuning]: `percentageOfNodesToScore`.
- Related chapters: [04.01](01-scheduler-and-nodes.md),
  [04.02](02-affinity-taints-topology.md),
  [04.03](03-priority-and-preemption.md), [10.06][p-1006] and
  [11.09][p-1109].

[p-0101]: ../01-core-workloads/01-pods.md
[p-0402]: 02-affinity-taints-topology.md
[p-0501]: ../05-security/01-authn-authz-rbac.md
[p-0502]: ../05-security/02-pod-security.md
[p-0509]: ../05-security/09-running-security-on-a-platform-team.md
[p-1006]: ../10-cloud-and-managed-kubernetes/06-node-autoscaling-cost-multicloud.md
[p-1109]: ../11-advanced-production-patterns/09-performance-and-scalability.md
[p-1202]: ../12-kubernetes-for-machine-learning/02-gpus-and-accelerators.md
[p-1211]: ../12-kubernetes-for-machine-learning/11-dynamic-resource-allocation.md
[p-1216]: ../12-kubernetes-for-machine-learning/16-sharing-a-gpu-fleet.md
[run-url]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/48957428305
[pss]: https://kubernetes.io/docs/concepts/security/pod-security-standards/
[sched-config]: https://kubernetes.io/docs/reference/scheduling/config/
[kubeadm-flags]: https://kubernetes.io/docs/setup/production-environment/tools/kubeadm/control-plane-flags/
[perf-tuning]: https://kubernetes.io/docs/concepts/scheduling-eviction/scheduler-perf-tuning/
[framework]: https://kubernetes.io/docs/concepts/scheduling-eviction/scheduling-framework/
[tsc-defaults]: https://kubernetes.io/docs/concepts/scheduling-eviction/topology-spread-constraints/#internal-default-constraints
[default-plugins]: https://github.com/kubernetes/kubernetes/blob/v1.37.0/pkg/scheduler/apis/config/v1/default_plugins.go
[sched-source]: https://github.com/kubernetes/kubernetes/blob/v1.37.0/pkg/scheduler/schedule_one.go
[metrics-src]: https://github.com/kubernetes/kubernetes/blob/v1.37.0/pkg/scheduler/metrics/metrics.go
[server-src]: https://github.com/kubernetes/kubernetes/blob/v1.37.0/cmd/kube-scheduler/app/server.go
[defaults-go]: https://github.com/kubernetes/kubernetes/blob/v1.37.0/pkg/scheduler/apis/config/v1/defaults.go
[fg-hints]: https://github.com/kubernetes/website/blob/main/content/en/docs/reference/command-line-tools-reference/feature-gates/SchedulerQueueingHints.md
[kube-features]: https://github.com/kubernetes/kubernetes/blob/v1.37.0/pkg/features/kube_features.go
[fg-async]: https://github.com/kubernetes/website/blob/main/content/en/docs/reference/command-line-tools-reference/feature-gates/SchedulerAsyncPreemption.md
[kwok-home]: https://kwok.sigs.k8s.io/
[kwok-cluster]: https://kwok.sigs.k8s.io/docs/user/kwok-in-cluster/
[kwok-nodes]: https://kwok.sigs.k8s.io/docs/user/kwok-manage-nodes-and-pods/
[kwok-yaml]: https://github.com/kubernetes-sigs/kwok/releases/download/v0.8.0/kwok.yaml
[kwok-yaml-src]: https://github.com/kubernetes-sigs/kwok/blob/v0.8.0/kustomize/kwok/kwok.yaml
[desched-readme]: https://github.com/kubernetes-sigs/descheduler/blob/v0.37.0/README.md
[removedup]: https://github.com/kubernetes-sigs/descheduler/blob/v0.37.0/pkg/framework/plugins/removeduplicates/removeduplicates.go
[desched-evict]: https://github.com/kubernetes-sigs/descheduler/blob/v0.37.0/README.md#pod-evictions
[desched-k8s]: https://github.com/kubernetes-sigs/descheduler/tree/v0.37.0/kubernetes
[defaultevictor]: https://github.com/kubernetes-sigs/descheduler/blob/v0.37.0/pkg/framework/plugins/defaultevictor/defaultevictor.go
[karp-release]: https://github.com/kubernetes-sigs/karpenter/releases/tag/v1.15.2
[karp-kwok]: https://github.com/kubernetes-sigs/karpenter/blob/v1.15.2/kwok/README.md
[karp-kwok-dir]: https://github.com/kubernetes-sigs/karpenter/tree/v1.15.2/kwok
[karp-install]: https://github.com/kubernetes-sigs/karpenter/blob/v1.15.2/hack/install-kwok.sh
[karp-makefile]: https://github.com/kubernetes-sigs/karpenter/blob/v1.15.2/Makefile
[karp-gen]: https://github.com/kubernetes-sigs/karpenter/blob/v1.15.2/kwok/tools/gen_instance_types.go
[karp-crd]: https://github.com/kubernetes-sigs/karpenter/blob/v1.15.2/kwok/charts/crds/karpenter.sh_nodepools.yaml
[karp-values]: https://github.com/kubernetes-sigs/karpenter/blob/v1.15.2/kwok/charts/values.yaml
[karp-deploy]: https://github.com/kubernetes-sigs/karpenter/blob/v1.15.2/kwok/charts/templates/deployment.yaml
[karp-disruption]: https://karpenter.sh/docs/concepts/disruption/
[karp-nodepools]: https://karpenter.sh/docs/concepts/nodepools/
[karp-docs]: https://karpenter.sh/docs/
[ca-faq]: https://github.com/kubernetes/autoscaler/blob/master/cluster-autoscaler/FAQ.md
[ca-faq-events]: https://github.com/kubernetes/autoscaler/blob/master/cluster-autoscaler/FAQ.md#what-events-are-emitted-by-ca
[ca-faq-params]: https://github.com/kubernetes/autoscaler/blob/master/cluster-autoscaler/FAQ.md#what-are-the-parameters-to-ca
[ca-faq-block]: https://github.com/kubernetes/autoscaler/blob/master/cluster-autoscaler/FAQ.md#what-types-of-pods-can-prevent-ca-from-removing-a-node
[ca-kwok-src]: https://github.com/kubernetes/autoscaler/tree/cluster-autoscaler-release-1.36/cluster-autoscaler/cloudprovider/kwok
[ca-kwok]: https://github.com/kubernetes-sigs/cluster-autoscaler/tree/main/kwok
[c-19-08]: ../19-running-kubernetes-yourself/08-cluster-api-and-clusterclass.md
[c-10-06]: ../10-cloud-and-managed-kubernetes/06-node-autoscaling-cost-multicloud.md#5d-quotas-and-api-throttling-cited-not-run
[c-06-06]: ../06-production-readiness/06-capacity-and-cost.md#the-full-loop-with-the-cluster-autoscaler
