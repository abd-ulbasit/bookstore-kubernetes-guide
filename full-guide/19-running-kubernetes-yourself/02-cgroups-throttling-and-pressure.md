# cgroups v2, CPU throttling and pressure stall information

> Where a Pod sits in the cgroup tree on a node, how its request becomes
> cpu.weight and its limit becomes cpu.max, why a limit can throttle a server
> well below its average CPU use, what pressure stall information adds, and
> what Memory QoS and swap change on Kubernetes 1.37.

**Estimated time:** ~50 min read · ~25 min hands-on (the lab is scripted; the
first recorded runner job took about 4 minutes and the Go steps' job about
2 and a half)

**Prerequisites:** [01.03, resources and QoS][ch0103] ·
[06.06, capacity and cost][ch0606] ·
[19.01](01-kubelet-configuration-and-eviction.md)

**You'll know after this:**

- find a Pod's cgroup directory on a node, and the files the kubelet wrote
  into it
- say what cpu.weight does and what cpu.max does, and when each one applies
- read nr_periods and nr_throttled, and show a limit throttling a server
  that averages 86m of CPU
- decide, with the trade-off, whether a workload gets a CPU limit
- read a pressure file and the kubelet's pressure metrics, and tell
  throttling from contention with them
- give a monitoring account the kubelet's metrics and stats paths, and no
  more, and say why `nodes/proxy` is not one of them (with
  [05.06][ch0506] for the full path mapping)
- say what Memory QoS sets on 1.37 by default and once it is configured, and
  why a cgroup v1 node cannot use PSI or Memory QoS
- say how a Go program picks GOMAXPROCS under a CPU limit and what GOMEMLIMIT
  changes under a memory limit, with the lab's numbers for both

<!-- tags: cgroups, cpu, throttling, psi, memory-qos, swap, kubelet, rbac -->

## Why this exists

[01.03](../01-core-workloads/03-resources-and-qos.md) explains requests and
limits, and [06.06](../06-production-readiness/06-capacity-and-cost.md) builds
the throttle-ratio query for a dashboard. Both explain the idea with
illustrative numbers. Neither one reads the files the kernel uses on a node,
so the mechanism stays a rule you are asked to trust. This chapter reads
those files. It starts a one-node kind cluster pinned to kindest/node v1.37.0,
reads the cgroup files that the kubelet writes for three Pods of different QoS
classes, measures a throttled HTTP server, runs a small Go program under a CPU
limit and a memory limit, and then adds pressure stall information (PSI),
which says how long work waited for a resource. The lab
uses no cloud and one node, so it shows nothing about scheduling across nodes
or about a real kernel's differences from the one it ran on.

A limit is a security control as well as a performance setting. It bounds
what a compromised Pod can take from its neighbours. It also fails in the
other direction. A throttled service looks slow, not broken, and the counter
that shows the throttling is one most teams never plot. A limit set too tight
is a denial of service that you configured yourself.

## Mental model

Each idea below lives in one file. Read each file as a separate question.

- **A Pod is a directory.** The kubelet gives each Pod its own cgroup
  directory and each container its own scope below that. Guaranteed Pods sit
  directly under the kubepods slice. Burstable and BestEffort Pods each get a
  slice of their own (transcript step 3). The directory is the unit that the
  kernel schedules and limits. Everything else is a file in it.

- **A request is a weight.** The kubelet writes the CPU request to
  `cpu.weight`, a number from 1 to 10000 with a default of 100. The weight is
  relative. It only decides who gets the CPU when the node is contended. On an
  idle node, a request does not make a Pod faster or slower. For the
  container cgroup, the conversion from request to weight happens in the
  runtime, not in Kubernetes; the Pod cgroup seems to be written on the
  kubelet side (step 3b). The lab saw two different weights for one Pod: 29
  on the container cgroup and 8 on the Pod cgroup (steps 3 and 3b).

- **A limit is a ceiling.** The kubelet writes `cpu.max` as `$MAX $PERIOD`.
  A 200m limit is `20000 100000`: at most 20 ms of run time in each 100 ms
  period. The ceiling applies on an idle node too, where nothing else wants
  the CPU. When a period's quota is spent, the threads in the container wait
  for the next period. Those waits are the throttling, and the kernel counts
  them in `cpu.stat`. The kubelet turns a CPU limit into a quota only while
  CPU quota enforcement is on, which it is by default (`cpuCFSQuota`, default
  true).

- **Memory has three jobs.** `memory.max` is the hard limit. Going over it
  invokes the OOM killer. `memory.high` is a throttle. Going over it slows the
  processes and puts them under heavy reclaim, and it never invokes the OOM
  killer. `memory.min` and `memory.low` are protection, not limits. The
  kubelet sets `memory.high` only when Memory QoS is on and
  `memoryThrottlingFactor` is set. It sets `memory.min` and `memory.low` only
  under the TieredReservation policy. Both settings default to off.

- **PSI measures waiting.** A usage metric says how busy a Pod is. A pressure
  file says how long its tasks waited. `some` is the share of time that at
  least one task was stalled. `full` is the share of time that every non-idle
  task was stalled at once. Each file has averages over 10, 60 and 300
  seconds, and a running `total` in microseconds. The kernel writes
  `cpu.pressure`, `memory.pressure` and `io.pressure` for each cgroup. At the
  system level, `cpu full` is reported as zero.

On 1.37, Memory QoS is beta and on by default, but it still sets `memory.high`
only when `memoryThrottlingFactor` is set. Swap is stable from 1.34. A node
with swap will not start the kubelet unless `failSwapOn` is false, and even
then Pods cannot use swap unless `swapBehavior` is `LimitedSwap`.

## Threats and controls

Each threat is a way a cgroup setting turns against the service it protects,
or against the node that runs it. These five are specific to this chapter.

| Threat | Control this chapter teaches | Where it goes deeper |
|---|---|---|
| A noisy neighbour, or a compromised Pod that mines, takes the CPU of the other Pods on the node | Requests become weights, so a Pod's share under contention follows its request. Limits become ceilings, so a Pod stops at its limit even on an idle node. The QoS slices keep BestEffort at weight 1 (step 3) | [01.03](../01-core-workloads/03-resources-and-qos.md) |
| A limit set too tight takes a service down with no attacker involved. The lab's web server under a 200m limit had a median of 142 ms, against 41 ms with no limit, at an 86m average (step 5) | Read `nr_throttled` against `nr_periods` before you change a limit. Size the limit to the burst the work needs, not to the average | [06.06](../06-production-readiness/06-capacity-and-cost.md) |
| A monitoring account with `nodes/proxy` can run commands in any container. The kubelet maps most other paths, such as exec, to `nodes/proxy`, and `get` on it is not read-only | Grant `nodes/metrics` and `nodes/stats` only. In the lab, a token with those two got 200 on `/metrics/cadvisor` and `/stats/summary`, and 403 on `/configz` and `/pods` (step 6d) | [05.01](../05-security/01-authn-authz-rbac.md), [05.06](../05-security/06-control-plane-and-node-hardening.md#4-fine-grained-kubelet-authorization) |
| A Pod with host access could read or change the node's cgroup files, and with them the limits of other Pods. The lab does not attempt this | Pod Security `restricted` refuses privileged containers and host namespaces ([Pod Security Standards](https://kubernetes.io/docs/concepts/security/pod-security-standards/)). The lab reads the files from the node, never from a Pod | [05.02](../05-security/02-pod-security.md) |
| A cgroup v1 node has no PSI and no Memory QoS, so the pressure signal this chapter relies on is missing | Run cgroup v2. From 1.35 the kubelet field `failCgroupV1` defaults to true, so the kubelet does not start on a cgroup v1 node unless it is set to false | [Kubernetes cgroups docs](https://kubernetes.io/docs/concepts/architecture/cgroups/) |

## Diagrams

### From a Pod to a cgroup file (Mermaid)

Read the chart from the Pod spec to the dashboard. The runtime writes the
files, and the kernel enforces them. The kubelet reads the counters back out
through cAdvisor. The lab read the files in steps 3 and 3b and the
endpoints in steps 5b and 6c.

```mermaid
flowchart LR
  spec["Pod spec: requests and limits"] --> kubelet["kubelet"]
  kubelet --> runtime["containerd and runc"]
  runtime --> files["cpu.weight, cpu.max, memory.*"]
  files --> cfs["CFS bandwidth: 100 ms periods"]
  cfs --> stats["cpu.stat and *.pressure"]
  stats --> api["kubelet Summary API and /metrics/cadvisor"]
  api --> prom["Prometheus"]
```

### One 100 ms period under a 200m limit (ASCII)

The picture below is the model, not a capture. The quota is 20 ms per period,
and the request needs 40 ms of CPU. The model finishes the request in two
periods. The lab did not capture this trace. It measured a median of 142 ms
against 41 ms (step 5), and this picture shows how a gap of that kind opens.

```
  Model, not a capture. Quota 20 ms per 100 ms period (200m).
  The request needs 40 ms of CPU.

  period 1   0 ms         20 ms                                100 ms
             +-----------+---------------------------------------+
             | run 20 ms | throttled 80 ms: the threads wait     |
             +-----------+---------------------------------------+

  period 2   100 ms      120 ms
             +-----------+
             | run 20 ms |  request done at 120 ms
             +-----------+
```

In the model, the request takes 120 ms of wall-clock time for 40 ms of CPU
work. Each period gives the container 20 ms and then holds it back until the
period ends. The node is idle the whole time, and the limit still applies.

## Hands-on: reading a kind node's cgroups

**Run it with its script.** The blocks below show what
[labs/19-02.sh](../examples/security-lab/labs/19-02.sh) runs, so do not paste
them as they stand.
From the root of the repository:
`bash full-guide/examples/security-lab/labs/19-02.sh`.
The Go steps come from
[labs/19-02-goruntime.sh](../examples/security-lab/labs/19-02-goruntime.sh),
as the list below says. That script makes no cluster: with a kind cluster of
your own as the current context, run
`bash full-guide/examples/security-lab/labs/19-02-goruntime.sh`.

This lab reads the cgroup files that the kubelet and the container runtime
write on a one-node kind cluster. It starts with three Pods, one for each QoS
class, and reads where each one sits in the tree and which files hold its CPU
and memory settings. It then loads the node on purpose, with busy loops, a
small HTTP server, a memory fill and a small Go program, and reads what the
kernel and the kubelet report back.

The lab is one script. It makes the cluster, prints each command before it
runs it, and deletes the cluster at the end. The output blocks below are
copied from its recorded transcript, and the headings give the transcript's
step numbers (for example, "step 3b"). The commands call variables and helper
functions that the script defines, so read them as the script's steps and not
as lines to paste into a shell.

- `NODE` is `p19-02-cgroups-control-plane`, the node container. `NS` is
  `p19-02-lab`, the namespace. `CG` is `/sys/fs/cgroup`, the root of the
  cgroup v2 tree on the node.
- `cgdir POD` prints the cgroup directory of a Pod's container, `cpu_delta`
  reads `cpu.stat` twice and prints the change, `bench` times requests to a
  web Pod, and `fill` writes 54 MiB into a memory-backed volume and reads the
  memory files.
- The Go steps (5c to 5d, 7e, 9b and 10b) come from a second script and
  recording. There `NS` is `p19-02-goruntime`, `IMG` is `p19-02-gorun`,
  `GOIMG` is the pinned `golang` image, `SRC` is the Go program's directory,
  and `NODE` is `bookstore-control-plane`.

### Lab header

- **Tier:** A. One kind cluster with one node, named `p19-02-cgroups`. The
  script makes the cluster and deletes it when it finishes. Run it only
  against clusters you own, and only on a machine where kind may create one.
  Steps 5c and 5d, 7e, 9b and 10b are a second recording, from
  [their own script][script2], against a kind cluster that the harness made
  first. That script makes no cluster, and it refuses a context whose name
  does not start with `kind-`.
- **Versions:** Kubernetes v1.37.0 (the node image, pinned by digest), kind
  v0.33.0, kubectl v1.37.2, containerd 2.3.4, runc 1.4.3. The second
  recording adds Go 1.27.5, in a `golang` image pinned by digest.
- **Namespace:** `p19-02-lab`, labelled `restricted` for enforce, audit and
  warn. Every Pod carries the baseline from
  [01.01](../01-core-workloads/01-pods.md). The Go steps use
  `p19-02-goruntime`, with the same labels and the same baseline.
- **Image:** `busybox:1.36`, pinned by digest. It is the same pin used in
  [05.02](../05-security/02-pod-security.md) and
  [05.04](../05-security/04-secrets-and-cluster-hardening.md). The first
  recording adds no other image. The Go steps build two, `p19-02-gorun:go124`
  and `p19-02-gorun:go125`, at 2.49MB each. Each is `FROM scratch` and holds
  one static Go program. The build starts from the `golang` image, pinned by
  digest, and `kind load` puts both images into the node.
- **Script:** [labs/19-02.sh][script] (454 lines). The Go steps are in
  [labs/19-02-goruntime.sh][script2] (204 lines), with the program in
  `labs/19-02-goruntime/main.go` (148 lines) and its `Dockerfile` (13
  lines).
- **Evidence:** [evidence/19-02.txt][transcript] (632 lines) is the captured
  transcript. Lines 1 to 436 are the first recording and lines 439 to 632 are
  the second.
- **Needs, if you run it yourself:** a Linux host with Docker, kind, kubectl
  and `jq`. The node container peaked at 758 MiB over 41 samples taken with a
  4 second pause between samples on the recording (step 9). The Go steps also
  need Docker build access, a pull of the `golang` image (about 75 MB
  compressed for amd64, per Docker Hub) and `kind load`. Their node container
  peaked at 634 MiB over 13 samples (step 9b). The lab was recorded on Linux
  only. It has not been run on macOS, where the node's cgroup tree sits inside
  Docker's virtual machine.
- **Touches:** the kind cluster and the node container's CPU set, which the
  script changes in step 6 and restores. The kubelet's configuration is edited
  once, inside the node, in step 7c. The Go steps build two local images and
  load them into the node. A successful run removes them from the Docker host
  and from the node at the end. If the script stops early, the Docker host's
  copies are removed but the node's are not. The pulled `golang` image and the
  Docker build cache stay on the host; remove them with `docker rmi` and
  `docker builder prune`. Nothing reaches a cloud.

The first recording runs etcd with `unsafe-no-fsync`. That setting trades
durability for speed, so it is for a throwaway lab only. The cluster of the Go
steps came from `cluster-restricted-default.yaml`, which does not turn etcd
fsync off, so etcd ran with fsync on there.

The `p19-02-lab` namespace has Pod Security labels but no NetworkPolicy. The
security-first rule asks for a default-deny policy plus explicit allows. This
lab leaves it out: the cluster is a single throwaway node, the web Pods
listen on port 8080, and only `curl` run from the node container reaches them.
A shared or long-lived namespace should carry the policy. The
`p19-02-goruntime` namespace has the same labels and no NetworkPolicy either.
Its Pods open no port.

The run was recorded on a GitHub Actions runner, not on the lab host. The
lab host was full, and the harness's overflow setting sent the run to a
runner. The runner was Ubuntu 26.04.1 with kernel 7.0.0-1020-azure, 4 vCPU and
about 16 GiB of memory. The run is [GitHub Actions run 48895420469][run].
The first 14 lines of the transcript are its header, copied here:

<!-- gate: output -->
```
# Runner recording for 19-running-kubernetes-yourself/02-cgroups-throttling-and-pressure.md.
# It ran on a GitHub Actions runner, not on the lab host. Run URL:
# https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/48895420469 (attempt 1)
# Commit: 2543bab849a9f44134a16e4c7c06b9fa1ee79abb
# Tier A: a kind cluster of 0 nodes, Kubernetes  (kind v0.33.0,
# node image pinned by digest in examples/security-lab/kind), kubectl
# v1.37.2, Helm v3.22.1. Node runtime: .
# Host: Ubuntu 26.04.1 LTS, kernel 7.0.0-1020-azure, 4 vCPU, about 16 GiB of
# memory, Docker 29.4.2. Recorded by running
# examples/security-lab/labs/19-02.sh from the workflow lab-on-runner.yml.
# Paths of the runner's checkout and temporary directory are written as
# <repo> and <tmp>. Terminal colour codes are removed, and tabs become spaces
# (tab stops every 4 columns, as the evidence gate reads a chapter's code
# blocks). Nothing else is edited.
```

One thing in that header needs a word. It says "a kind cluster of 0 nodes"
and leaves the Kubernetes version blank, because the harness wrote that line
for a script that makes its own cluster (the generic runner job's `cluster`
input was `none`). The script made the one-node cluster above.

The Go steps have a header of their own (transcript lines 439 to 458). It
names [GitHub Actions run 50838684017][run2], on a GitHub-hosted runner with
4 vCPU and about 16 GiB, a cluster named `bookstore`, and the `golang` image
pulled during the run.

#### What did not work the first time

The lab took eight runs of the harness. Run 3 hung and was cancelled, run 5
was cancelled to drop a CPU column that misled, run 6 was clean, run 7 added
the kubelet authorization check in step 6d, and run 8 is the recording: the
same script rerun after the transcript header's file name was corrected.
These problems came up on the way, and each one changed the script.

1. The first latency table showed no difference between the limited and the
   free server, because it was empty. The CGI script called `/usr/bin/awk`,
   which the busybox image does not have, so each request returned HTTP 200 in
   2 ms with an empty body. The script now calls `/bin/awk`, calibrates the
   work per request, and prints the response body in step 5a, so an empty
   one would show.
2. An awk `%d` format overflowed at 2^31 and printed -2147483648 for a large
   sum. The script prints it with `%.0f`.
3. The cAdvisor counters lagged `cpu.stat`: one run read 46 periods from the
   kubelet while the cgroup file said 105. cAdvisor samples on its own
   interval, so the script now waits 25 seconds before it reads both, and the
   two agree (step 5b).
4. A bare `wait` in the script also waited for the background memory sampler.
   It never returned, the runner job hung for 30 minutes, and the run was
   cancelled. The script now waits only for the process ids it started.
5. `throttled_usec` varied between runs for the same 15 second busy loop: 576,
   620, 2127, 6109, 7180 and 7590 ms, far below what the model predicts. The
   cause was not investigated. The chapter reads the counts, `nr_periods` and
   `nr_throttled`, and does not use `throttled_usec` as a measure of time lost.
6. The first form of the `kubectl auth can-i` check, `get nodes/metrics`,
   answered no for all three subresources, including the two the role grants.
   kubectl reads the second argument as TYPE/NAME, so `nodes/metrics` asked
   about a node named `metrics`. A subresource goes in `--subresource`, and
   the script now uses that form (step 6d).
7. A 58 MiB memory fill took 62 seconds under `memory.high`, so the script
   writes 54 MiB, which took 29 seconds (step 7d).

The Go steps took two runs, and both exited 0. Run 1
([50837960348][run1]) was clean. Run 2 is the recording. Its script adds a
quiet, digest-checked pull before the build and prints the namespace in the
`logs` commands, and the numbers differ a little from run 1's.

### The node: cgroup version and kubelet settings (step 1)

Start by checking which cgroup version the node runs, which controllers it
has, and how the kubelet is set up. Every later step depends on these
answers.

```bash
docker exec "$NODE" stat -fc %T /sys/fs/cgroup
```

<!-- gate: output -->
```
cgroup2fs
```

```bash
docker exec "$NODE" cat /sys/fs/cgroup/cgroup.controllers
```

<!-- gate: output -->
```
cpuset cpu io memory hugetlb pids rdma misc dmem
```

`cgroup2fs` means the node uses cgroup v2. The kubelet has treated cgroup v2
as stable since v1.25. From v1.35, its `failCgroupV1` field defaults to
true, so a kubelet does not start on a cgroup v1 node unless someone sets
that field to false. See
[the cgroups page](https://kubernetes.io/docs/concepts/architecture/cgroups/).

The kubelet's settings come from its `configz` endpoint, read through the
API server's node proxy.

```bash
kubectl get --raw "/api/v1/nodes/$NODE/proxy/configz" | jq -c '.kubeletconfig | {cgroupDriver, cgroupRoot, cpuCFSQuota, failCgroupV1, memoryThrottlingFactor, memoryReservationPolicy, memorySwap, failSwapOn, featureGates}'
```

<!-- gate: output -->
```
{"cgroupDriver":"systemd","cgroupRoot":"/kubelet","cpuCFSQuota":true,"failCgroupV1":true,"memoryThrottlingFactor":null,"memoryReservationPolicy":"None","memorySwap":{},"failSwapOn":false,"featureGates":null}
```

Read the fields this way.

- `cgroupDriver: systemd` means the kubelet asks systemd to create the
  slices, and the names in the tree below are systemd names.
- `cgroupRoot: /kubelet` is kind's choice. The Pod cgroups sit under
  `kubelet.slice`, not directly under the root.
- `cpuCFSQuota: true` means a CPU limit becomes a `cpu.max` quota.
- `memoryThrottlingFactor: null` and `memoryReservationPolicy: None` mean
  the MemoryQoS settings are off. With these values the kubelet does not
  write `memory.high`, `memory.min` or `memory.low` for the Pods. Step 3
  shows that on the files.
- `failSwapOn: false` lets the node start with swap enabled. `memorySwap`
  is empty, so the default `NoSwap` behaviour applies.
- `featureGates: null` means the kubelet runs with its defaults.

Reading `/configz` through the node proxy needs the `nodes/proxy`
permission, which is broad. Since v1.36, `/configz` can be checked against
`nodes/configz` on its own, with `nodes/proxy` as the fallback. See
[kubelet authentication and authorization][kubelet-authz].

Last, the kubelet and runtime versions.

```bash
kubectl get node "$NODE" -o jsonpath='{.status.nodeInfo.kubeletVersion} {.status.nodeInfo.containerRuntimeVersion}{"\n"}'; docker exec "$NODE" runc --version | head -1
```

<!-- gate: output -->
```
v1.37.0 containerd://2.3.4
runc version 1.4.3
```

The runtime is runc 1.4.3 under containerd 2.3.4. Step 3b depends on the
runtime version, because the runtime writes the CPU weight.

### One Pod for each QoS class (step 2)

Create the namespace at `restricted` first, so every Pod has to pass the
`restricted` profile of the
[Pod Security Standards][pss] when it is admitted.

```bash
kubectl create namespace "$NS" && kubectl label namespace "$NS" pod-security.kubernetes.io/enforce=restricted pod-security.kubernetes.io/audit=restricted pod-security.kubernetes.io/warn=restricted
```

<!-- gate: output -->
```
namespace/p19-02-lab created
namespace/p19-02-lab labeled
```

The Guaranteed Pod is shown in full below, as the script printed it. It
carries the baseline from [01.01](../01-core-workloads/01-pods.md), which
explains each field. The `resources` block is the part that sets the QoS
class. The image line here has the tag in a comment, as the baseline asks. The
script's copy leaves the comment out.

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: qos-guaranteed
  namespace: p19-02-lab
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
      image: busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662  # busybox:1.36
      command: ["sleep", "3600"]
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
      resources: {requests: {cpu: 200m, memory: 32Mi}, limits: {cpu: 200m, memory: 32Mi}}
      volumeMounts:
        - {name: tmp, mountPath: /tmp}
  volumes:
    - {name: tmp, emptyDir: {}}
```

Requests equal limits for both CPU and memory, which makes this Pod
Guaranteed. See [Pod quality of service classes][qos].

The script also writes `qos-burstable.yaml` and `qos-besteffort.yaml` with
the same function, so they are the same manifest with a different name and a
different `resources` line. Only that line differs, so it is shown as a
fragment.

```yaml
# qos-burstable: a CPU request, a memory request and limit, no CPU limit
resources: {requests: {cpu: 250m, memory: 32Mi}, limits: {memory: 64Mi}}
# qos-besteffort: no resources line at all
```

The BestEffort Pod sets no `resources` at all. That is deliberate, and it is
the only Pod in the lab that breaks the "requests and a memory limit" part of
the baseline. It is the class with no guarantee, and step 3 shows what the
kernel sees for it. Apply all three files together:

```bash
kubectl apply -f qos-guaranteed.yaml -f qos-burstable.yaml -f qos-besteffort.yaml && kubectl -n $NS wait --for=condition=Ready pod --all --timeout=120s
```

<!-- gate: output -->
```
pod/qos-guaranteed created
pod/qos-burstable created
pod/qos-besteffort created
pod/qos-besteffort condition met
pod/qos-burstable condition met
pod/qos-guaranteed condition met
```

Check the class the API server gave each Pod.

```bash
kubectl -n $NS get pods -o custom-columns=NAME:.metadata.name,QOS:.status.qosClass,CPU_REQ:.spec.containers[0].resources.requests.cpu,CPU_LIM:.spec.containers[0].resources.limits.cpu
```

<!-- gate: output -->
```
NAME             QOS          CPU_REQ   CPU_LIM
qos-besteffort   BestEffort   <none>    <none>
qos-burstable    Burstable    250m      <none>
qos-guaranteed   Guaranteed   200m      200m
```

The class follows from the requests and limits alone. The three Pods now
have three different cgroup shapes, and the next steps read them.

### From the Pod UID to the container cgroup (step 3)

The kubelet puts each Pod in its own cgroup, named from the Pod's UID. Find
the kubepods slices first.

```bash
docker exec "$NODE" find $CG -maxdepth 3 -type d -name '*kubepods*'
```

<!-- gate: output -->
```
/sys/fs/cgroup/kubelet.slice/kubelet-kubepods.slice
/sys/fs/cgroup/kubelet.slice/kubelet-kubepods.slice/kubelet-kubepods-poddbfa7e9b_d36d_4950_80d5_c97748941e8a.slice
/sys/fs/cgroup/kubelet.slice/kubelet-kubepods.slice/kubelet-kubepods-besteffort.slice
/sys/fs/cgroup/kubelet.slice/kubelet-kubepods.slice/kubelet-kubepods-burstable.slice
```

Next, take each Pod's UID and find its container cgroup. `cgdir` is the
lab's helper. It prints the container cgroup path shown in the output.

```bash
for p in qos-guaranteed qos-burstable qos-besteffort; do echo "$p uid=$(kubectl -n $NS get pod $p -o jsonpath='{.metadata.uid}')"; cgdir $p; done
```

<!-- gate: output -->
```
qos-guaranteed uid=dbfa7e9b-d36d-4950-80d5-c97748941e8a
/sys/fs/cgroup/kubelet.slice/kubelet-kubepods.slice/kubelet-kubepods-poddbfa7e9b_d36d_4950_80d5_c97748941e8a.slice/cri-containerd-d80c97cf4aba728ab473e5212da9b58785a8b56348c34ba2c684969703d69018.scope
qos-burstable uid=95d831c7-a01d-43d0-a6db-a71f9100c790
/sys/fs/cgroup/kubelet.slice/kubelet-kubepods.slice/kubelet-kubepods-burstable.slice/kubelet-kubepods-burstable-pod95d831c7_a01d_43d0_a6db_a71f9100c790.slice/cri-containerd-808bdfff79fc2bd12f0bed93250f53462159801e5fcc55a035f8d0d65394d824.scope
qos-besteffort uid=4e63b219-6c9e-4c77-92e0-842b29256f13
/sys/fs/cgroup/kubelet.slice/kubelet-kubepods.slice/kubelet-kubepods-besteffort.slice/kubelet-kubepods-besteffort-pod4e63b219_6c9e_4c77_92e0_842b29256f13.slice/cri-containerd-e5aa000eedafb5777419e8c5e33ffea09e2a13342e011a5931c524c4b5b104db.scope
```

The path has the same shape for each class. Read it from the top.

- `kubelet.slice/kubelet-kubepods.slice` is the kubepods root. Under kind,
  it sits below `kubelet.slice` because `cgroupRoot` is `/kubelet`.
- The Guaranteed Pod's cgroup is a direct child of `kubelet-kubepods.slice`,
  named `kubelet-kubepods-pod<UID>.slice`. The UID's dashes become
  underscores.
- The Burstable and BestEffort Pods sit one level lower, under
  `kubelet-kubepods-burstable.slice` and `kubelet-kubepods-besteffort.slice`.
- The container is a scope under its Pod's cgroup, named
  `cri-containerd-<container ID>.scope`. The container ID is the one
  containerd assigned.

So a Pod's class decides its slice. A tool that goes looking for a Pod's
cgroup has to know this shape, and it has to know the UID format.

### Weight, quota and memory files (step 3)

Now read the files in each container cgroup.

```bash
for p in qos-guaranteed qos-burstable qos-besteffort; do echo "== $p"; docker exec "$NODE" sh -c "cd $(cgdir $p) && grep -H . cpu.weight cpu.max memory.min memory.low memory.high memory.max memory.swap.max"; done
```

<!-- gate: output -->
```
== qos-guaranteed
cpu.weight:29
cpu.max:20000 100000
memory.min:0
memory.low:0
memory.high:max
memory.max:33554432
memory.swap.max:0
== qos-burstable
cpu.weight:35
cpu.max:max 100000
memory.min:0
memory.low:0
memory.high:max
memory.max:67108864
memory.swap.max:0
== qos-besteffort
cpu.weight:1
cpu.max:max 100000
memory.min:0
memory.low:0
memory.high:max
memory.max:max
memory.swap.max:0
```

The same values, side by side:

| File | Guaranteed | Burstable | BestEffort | What it means |
|---|---|---|---|---|
| `cpu.weight` | 29 | 35 | 1 | Share of CPU under contention |
| `cpu.max` | `20000 100000` | `max 100000` | `max 100000` | Quota and period |
| `memory.max` | 33554432 | 67108864 | max | Hard memory ceiling, in bytes |
| `memory.high` | max | max | max | Throttle line, not set here |
| `memory.swap.max` | 0 | 0 | 0 | No swap for any of the three |

Some of these numbers are easy to check by hand.

- `cpu.max` is `quota period`. `20000 100000` allows 20 ms of CPU in every
  100 ms period, which is the 200m limit. The Burstable and BestEffort
  Pods have no CPU limit, so the quota is `max`.
- `memory.max` is in bytes. 33554432 is 32 MiB, the Guaranteed limit, and
  67108864 is 64 MiB, the Burstable limit. BestEffort has no limit, so the
  value is `max`.
- `cpu.weight` only matters when CPUs are contended. A weight of 29 is not
  a number of CPUs. It is a share against the other Pods that compete for
  the same CPU. The Burstable Pod asked for more CPU than the Guaranteed one
  (250m against 200m), and its weight is higher.
- `memory.min` and `memory.low` are 0 because TieredReservation is off. See
  the `memoryReservationPolicy` value in the configz output above.
- `memory.high` is `max` because `memoryThrottlingFactor` is null. Without
  it, the only memory ceiling is `memory.max`. Going over that ceiling
  means reclaim, then an OOM kill inside the container. A `memory.high` line
  would slow the process down first. Steps 7 to 7d come back to this.

This is the reason the files matter. The `resources` block in a manifest
is not the setting the kernel reads. The kubelet and the runtime turn it
into these files, and the files are what the kernel enforces.

### The Pod level and the kernel OOM score (step 3b)

The Pod cgroup sits one level above each container cgroup. Read the same
weight and limit files there, and read the OOM score of the container's
first process.

```bash
for p in qos-guaranteed qos-burstable qos-besteffort; do echo "== $p"; docker exec "$NODE" sh -c "d=\$(dirname $(cgdir $p)); cd \$d && grep -H . cpu.weight cpu.max memory.max; echo oom_score_adj:\$(cat /proc/\$(head -1 $(cgdir $p)/cgroup.procs)/oom_score_adj)"; done
```

<!-- gate: output -->
```
== qos-guaranteed
cpu.weight:8
cpu.max:20000 100000
memory.max:33554432
oom_score_adj:-997
== qos-burstable
cpu.weight:10
cpu.max:max 100000
memory.max:67108864
oom_score_adj:998
== qos-besteffort
cpu.weight:1
cpu.max:max 100000
memory.max:max
oom_score_adj:1000
```

The Pod cgroup shows the same limits as its container. The weights differ.
The Guaranteed Pod has a weight of 8 at the Pod level and 29 at the
container level, for the same 200m request. The Burstable Pod has 10 at the
Pod level and 35 at the container level.

The two levels do not follow the same formula in this run. The kubelet turns
a CPU request into CPU shares, 1024 per CPU, so 200m is 204 shares and 250m is
256 (the conversion is in
[the conversion post][conversion]).
Two formulas then turn shares into a weight, and the post gives both.

- The older linear formula is `1 + ((shares - 2) * 9999) / 262142`. For 204
  shares it gives 8, and for 256 shares it gives 10.
- The newer formula is `ceil(10^(L^2/612 + 125L/612 - 7/34))`, where `L` is
  the log2 of the shares. For 204 shares it gives 29, and for 256 shares it
  gives 35. Runtimes from runc 1.3.2 and crun 1.23 use it.

I worked those four numbers by hand from the formulas. The files match them:
the container weights, 29 and 35, match the newer formula, which runc 1.4.3
applies. The Pod weights, 8 and 10, match the older linear one. That match is
the lab's finding for this run and is not upstream text. The cause was not
investigated. A possible reading is that the kubelet writes the Pod cgroup
itself through systemd, with the linear formula, while the runtime writes the
container's. The lab did not check that.

A tool that predicts `cpu.weight` from a request has to read the value that
was written, at the level it cares about. A single formula applied to both
levels gives the wrong answer for one of them. Read the file; do not compute
it.

The OOM score is the second part of the ranking. The kernel reads
`oom_score_adj` for each process and uses it to choose which process to
kill first under memory pressure. The kubelet sets the values by QoS class.

- Guaranteed: -997
- Burstable: 998
- BestEffort: 1000

The highest score is killed first, so BestEffort goes first and Guaranteed
goes last. The ranking, and why each class lands where it does, is in
[01.03](../01-core-workloads/03-resources-and-qos.md). Whether a killed
container shows as `OOMKilled` or the Pod shows as `Evicted` is a separate
question, covered in chapter [19.01](01-kubelet-configuration-and-eviction.md).

On a real node you would read the same files over SSH, or with
`kubectl debug node/NODE`. That Pod needs access to the node, so it follows
the rules in the [Part 19 README](README.md): a lab namespace labelled for
it, never `bookstore` or `default`. This chapter does not run it.

### A busy loop under a 200m limit (steps 4 and 4b)

**Step 4.** This step runs two Pods that do nothing but spin on the CPU. Both
ask for 100m. `spin-limited` sets a limit of 200m. `spin-free` sets no limit.
The loop never sleeps, so each container wants as much CPU as it can get.

Both Pods are the manifest from step 2 with a different name, command and
`resources` line, so the differences are shown as fragments. Both run
`sh -c "while :; do :; done"`.

```yaml
# spin-limited
resources: {requests: {cpu: 100m, memory: 8Mi}, limits: {cpu: 200m, memory: 16Mi}}
# spin-free
resources: {requests: {cpu: 100m, memory: 8Mi}, limits: {memory: 16Mi}}
```

Apply both Pods and wait until they are ready.

```bash
kubectl apply -f spin-limited.yaml -f spin-free.yaml && kubectl -n $NS wait --for=condition=Ready pod/spin-limited pod/spin-free --timeout=120s
```

<!-- gate: output -->
```
pod/spin-limited created
pod/spin-free created
pod/spin-limited condition met
pod/spin-free condition met
```

Read the two container cgroups on the node. `cgdir` is a lab helper that
returns the cgroup directory of a Pod's container. The node is a kind
container, so `docker exec` reaches it.

```bash
docker exec "$NODE" sh -c "cd $(cgdir spin-limited) && grep -H . cpu.max cpu.weight"; docker exec "$NODE" sh -c "cd $(cgdir spin-free) && grep -H . cpu.max cpu.weight"
```

<!-- gate: output -->
```
cpu.max:20000 100000
cpu.weight:17
cpu.max:max 100000
cpu.weight:17
```

`cpu.max` is written as `$MAX $PERIOD`, in microseconds. `20000 100000` means
the group may run for 20 ms in every 100 ms period. That is 200m, the limit.
`max 100000` means there is no quota.

`cpu.weight` is 17 in both cases, because both containers request 100m. The
request becomes a weight, not a ceiling. The weight only decides who gets CPU
when the node is short of it. The limit is a ceiling that applies even when
the node has CPU to spare. The
[resource management page][resources]
describes the same split.

Next, measure the CPU each container uses over 15 seconds, and the periods
the kernel counts in that window.

```bash
cpu_delta spin-limited 15 & p=$!; cpu_delta spin-free 15; wait $p
```

<!-- gate: output -->
```
spin-limited: 200m of CPU used; 150 periods, 150 throttled (100%); 620 ms throttled
spin-free: 999m of CPU used; 0 periods, 0 throttled; 0 ms throttled
```

`cpu_delta` is a lab helper. It reports the change over the 15 second window.

In those 15 seconds `spin-limited` used 200m, which is its quota: 20 ms in
each 100 ms period. The window holds 150 periods, and the kernel throttled
all 150. `spin-free` used 999m, close to one full CPU, and its counters read
zero. With no quota set, the lab saw no periods counted for the group.

The counters come from `cpu.stat`. The
[cgroup v2 admin guide](https://docs.kernel.org/admin-guide/cgroup-v2.html)
documents the fields:

- `usage_usec`, `user_usec`, `system_usec`, `nice_usec`: CPU time in
  microseconds, in total and split by mode.
- `core_sched.force_idle_usec`: time forced idle by core scheduling.
- `nr_periods`, `nr_throttled`, `throttled_usec`, `nr_bursts`, `burst_usec`:
  the five bandwidth statistics. They are non-hierarchical, so a parent group
  does not add up its children's values.

The kernel documents the bandwidth statistics as present when the cpu
controller is enabled. `spin-free` has no quota, and its `nr_periods` stayed
at zero.

The `throttled_usec` figure differed from one recording to the next. For the
same 15 second loop the lab's runs read 576, 620, 2127, 6109, 7180 and 7590 ms
(620 ms is in this transcript). The cause was not investigated. The model in
the diagram says a single-thread loop waits about 80 ms in each throttled
period, which would be about 12 s for 150 throttled periods. The capture shows
0.62 s. On this kernel `throttled_usec` was therefore not a usable measure of
time lost, and a reader who multiplies the period count by 80 ms will not
reproduce it. Use the period counts, `usage_usec` and the request latency.

**Step 4b: PSI of the two containers.** The throttled one waits, and the free
one does not. The counters say what the kernel did. Pressure stall
information (PSI) says how long tasks waited for the CPU.

```bash
for p in spin-limited spin-free; do echo "== $p"; docker exec "$NODE" cat $(cgdir $p)/cpu.pressure; done
```

<!-- gate: output -->
```
== spin-limited
some avg10=67.56 avg60=21.72 avg300=5.07 total=16073972
full avg10=67.56 avg60=21.72 avg300=5.07 total=16073493
== spin-free
some avg10=0.00 avg60=0.00 avg300=0.00 total=17508
full avg10=0.00 avg60=0.00 avg300=0.00 total=16417
```

`some` is the share of time at least one task waited. `full` is the share of
time every non-idle task waited at once. Both are averaged over 10, 60 and 300
seconds, and `total` is in microseconds. The
[PSI documentation](https://docs.kernel.org/accounting/psi.html) gives the
format.

`spin-limited` spent 67.56% of the last 10 seconds waiting. The free Pod
waited for nothing. The node had CPU to spare, because it has four CPUs and
the two Pods use about 1.2 of them. A throttled container waits even on a node
that is not short of CPU. The
[Kubernetes PSI post][psi-post]
describes the same pattern as its run C, where a 500m limit produced 75%
node-level pressure on a worker that was three quarters idle.

Read the `cpu.stat` of both containers again, to see the counts behind that
pressure.

```bash
for p in spin-limited spin-free; do echo "== $p"; docker exec "$NODE" sh -c "cd $(cgdir $p) && grep -H . cpu.stat"; done
```

<!-- gate: output -->
```
== spin-limited
cpu.stat:usage_usec 4267242
cpu.stat:user_usec 4245637
cpu.stat:system_usec 21604
cpu.stat:nice_usec 0
cpu.stat:core_sched.force_idle_usec 0
cpu.stat:nr_periods 213
cpu.stat:nr_throttled 211
cpu.stat:throttled_usec 821337
cpu.stat:nr_bursts 0
cpu.stat:burst_usec 0
== spin-free
cpu.stat:usage_usec 21400757
cpu.stat:user_usec 21374786
cpu.stat:system_usec 25971
cpu.stat:nice_usec 0
cpu.stat:core_sched.force_idle_usec 0
cpu.stat:nr_periods 0
cpu.stat:nr_throttled 0
cpu.stat:throttled_usec 0
cpu.stat:nr_bursts 0
cpu.stat:burst_usec 0
```

These are totals since the container started, so 213 periods is more than the
150 in the 15 second window. Of the 213 periods, 211 were throttled, and
every period in the 15 second window was.

### The same limit on a small HTTP server (steps 5 and 5a)

**Step 5.** A busy loop is the easiest case. A server is closer to what you
run. This step uses a small `busybox` `httpd` server. Its work is a CGI script
that burns about 40 ms of CPU for each request. Three Pods run the same server
with three limits: `web-limited` at 200m, `web-wide` at 500m and `web-free`
with no limit.

The CGI script is a ConfigMap that the lab creates from a literal. It runs
a loop in `awk`, with the iteration count taken from the query string, and
prints the sum. It calls `/bin/awk`, because busybox has no `/usr/bin/awk`
(problem 1 in the lab header).

```bash
kubectl -n $NS create configmap cgi --from-literal=work='#!/bin/sh
echo "Content-Type: text/plain"
echo
/bin/awk -v n="${QUERY_STRING#n=}" "BEGIN { for (i = 0; i < n; i++) s += i; printf \"%.0f\\n\", s }"'
```

The ConfigMap is mounted at `/www/cgi-bin` with `defaultMode: 365`. That is
0555 in octal: read and execute for everyone, and write for no one, so the
script can run. Here is the complete `web-limited` manifest. The script builds
it with the same function as the Pods above, and `httpd` runs non-root on
port 8080 with a read-only root filesystem.

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: web-limited
  namespace: p19-02-lab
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
      image: busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662  # busybox:1.36
      command: ["httpd", "-f", "-p", "8080", "-h", "/www"]
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
      resources: {requests: {cpu: 100m, memory: 16Mi}, limits: {cpu: 200m, memory: 32Mi}}
      volumeMounts:
        - {name: tmp, mountPath: /tmp}
        - {name: cgi, mountPath: /www/cgi-bin}
  volumes:
    - {name: tmp, emptyDir: {}}
    - {name: cgi, configMap: {name: cgi, defaultMode: 365}}
```

`web-wide` and `web-free` are the same manifest with another name and
`resources` line:

```yaml
# web-wide: a limit far above the average
resources: {requests: {cpu: 100m, memory: 16Mi}, limits: {cpu: 500m, memory: 32Mi}}
# web-free: no CPU limit
resources: {requests: {cpu: 100m, memory: 16Mi}, limits: {memory: 32Mi}}
```

Apply the three Pods and wait until they are ready.

```bash
kubectl apply -f web-limited.yaml -f web-wide.yaml -f web-free.yaml && kubectl -n $NS wait --for=condition=Ready pod/web-limited pod/web-wide pod/web-free --timeout=120s
```

<!-- gate: output -->
```
pod/web-limited created
pod/web-wide created
pod/web-free created
pod/web-limited condition met
pod/web-wide condition met
pod/web-free condition met
```

**Step 5a: calibrate the work per request.** A fixed amount of CPU work takes
a different time on each machine. The lab times a loop of 2,000,000
iterations on the unlimited server three times, takes the last time, and
scales the count so that one request costs about 40 ms. The script prints the
result itself, which is why this block has no command above it.

<!-- gate: output -->
```
2000000 loop iterations took 497 ms, so a request does 160965 iterations
```

So one request runs 160965 iterations, which is about 40 ms of CPU here. One
request to the free server, sent from inside the node, returns in 46 ms:

```bash
docker exec "$NODE" curl -s -m 20 -w 'HTTP %{http_code} in %{time_total}s\n' "http://$WEBIP:8080/cgi-bin/work?n=$WORK_N"
```

<!-- gate: output -->
```
12954785130
HTTP 200 in 0.046343s
```

The first line is the CGI's output, which proves the script ran. The second
is the status code and the time the request took.

Now send 25 requests to each server, from inside the node, 0.3 seconds apart.
The lab's `bench` helper prints the latency of each request, sorted, and then
the CPU the Pod used, averaged over the whole run, idle gaps included. The
period and throttle counts are the change in the container's `cpu.stat` over
the same run.

```bash
bench web-free 25
```

<!-- gate: output -->
```
web-free: 25 requests, min 39 ms, median 41 ms, max 59 ms
    average CPU 106m; 0 periods, 0 throttled
```

```bash
bench web-wide 25
```

<!-- gate: output -->
```
web-wide: 25 requests, min 39 ms, median 47 ms, max 106 ms
    average CPU 111m; 63 periods, 2 throttled
```

```bash
bench web-limited 25
```

<!-- gate: output -->
```
web-limited: 25 requests, min 87 ms, median 142 ms, max 204 ms
    average CPU 86m; 89 periods, 38 throttled
```

`web-free` and `web-wide` take about the same time per request. Their medians
are 41 ms and 47 ms. The 500m limit throttled `web-wide` in 2 of its 63
periods, and one request took 106 ms, against 59 ms for the slowest free
request. The cause was not investigated, so treat those 2 periods as noise on
a shared runner. Its CPU use averaged 111m, well under 500m.

`web-limited` averaged 86m against a limit of 200m. The limit is more than
twice the average CPU, yet the median request took 142 ms, about 3.5 times the
41 ms of `web-free`. The fastest request took 87 ms, where the free server's
fastest took 39 ms. The throttled count is 38 of 89 periods, against 2 of 63
for `web-wide` and none for `web-free`. Throttling caused the slowdown, not a
lack of CPU on average. The average itself is what the work adds up to: 25
requests of about 40 ms is about 1 second of CPU, spread over the 89 periods,
which is about 8.9 seconds.

The reason is in how the quota is spent. The quota is 20 ms in each 100 ms
period. Each request needs 40 ms of CPU, which is twice the quota. Once the
group has used its 20 ms, the kernel throttles it until the next period. A
request that needs the second 20 ms has to wait for that boundary. The
[CFS bandwidth documentation](https://docs.kernel.org/scheduler/sched-bwc.html)
states the rule: quota is allowed per period, and a group that uses it up is
throttled until the next period. The kernel hands quota to CPUs in slices, 5
ms by default (`sched_cfs_bandwidth_slice_us`).

An average does not protect against this. The server sat idle between
requests, so its average stayed low. The limit is enforced in each 100 ms
window, and a 40 ms request does not fit in a 20 ms window. The model in the
diagram predicts 120 ms for a request that arrives at the start of a period.
The lab measured a median of 142 ms, so the model gives the cause and the
direction, and not the number.

### Reading the throttling counters the way 06.06 does (step 5b)

**Step 5b: the kubelet reports the same counters.** The
[capacity and cost chapter](../06-production-readiness/06-capacity-and-cost.md)
(06.06, in its "Measure catalog's real usage" step) builds the throttling
query from these metrics, and this section does not repeat it. Here the
check is only that the kubelet reports the same numbers as the cgroup file.
The metrics are
`container_cpu_cfs_periods_total`,
`container_cpu_cfs_throttled_periods_total` and
`container_cpu_cfs_throttled_seconds_total`.

cAdvisor samples on its own interval. The Pod sat idle for 25 seconds before
the read, so the counters were up to date.

```bash
docker exec "$NODE" cat $(cgdir web-limited)/cpu.stat
```

<!-- gate: output -->
```
usage_usec 1125510
user_usec 1036603
system_usec 88907
nice_usec 0
core_sched.force_idle_usec 0
nr_periods 92
nr_throttled 38
throttled_usec 1595049
nr_bursts 0
burst_usec 0
```

Now ask the kubelet for the same container through the node proxy.

```bash
kubectl get --raw "/api/v1/nodes/$NODE/proxy/metrics/cadvisor" | grep -E '^container_cpu_cfs_(periods|throttled_periods|throttled_seconds)_total\{.*container="app".*pod="web-limited"' | sed -E 's/\{.*\} / /' | awk '{print $1, $2}'
```

<!-- gate: output -->
```
container_cpu_cfs_periods_total 92
container_cpu_cfs_throttled_periods_total 38
container_cpu_cfs_throttled_seconds_total 1.595049
```

The two sources agree. `nr_periods` 92 matches
`container_cpu_cfs_periods_total`. `nr_throttled` 38 matches
`container_cpu_cfs_throttled_periods_total`. `throttled_usec` 1595049 is
1.595049 seconds in `container_cpu_cfs_throttled_seconds_total`.

The ratio behind the throttling alert is throttled periods over all periods.
Here it is 38 over 92, which is 41.3%. The bench run printed 38 throttled out
of 89 periods, or 43%. The two differ because `bench` prints the change over
its own window, and `cpu.stat` and cAdvisor show totals since the container
started. The throttled count is 38 in both.

The `CPUThrottlingHigh` rule in the
[kubernetes-mixin resource alerts][mixin]
fires when that ratio, taken as an increase over 5 minutes, is greater than
25% for 15 minutes. The threshold is set in the
[mixin config][mixcfg].
The alert has severity `info`. This Pod's ratio is above 25%. The lab ran no
Prometheus, so it did not run the alert (see "Cited, not run").

The
[runbook for the alert][runbook]
calls it informative. It advises against raising the limit unless the
application behaves erratically. Here the behaviour is the expected one. The
server is slow because each request needs more CPU than one period allows, and
the limit did what it was set to do.

No step in this run fails. The slow latency of `web-limited` is the expected
result. The lesson is what a limit does to a request that spans a period
boundary, and why an average does not show it.

### The Go runtime under a CPU limit (steps 5c and 5d)

The paragraph after "A default I would use" below says that a runtime which
sizes its threads from the node's CPU count spends its quota fast. These two
steps run that case with a Go program.

Before Go 1.25, a Go program set GOMAXPROCS, the number of threads that run
Go code at once, from the CPUs it could see. In a Pod that was the node's CPU
count, so a 1 CPU limit still ran with GOMAXPROCS 4 on a 4 CPU node. Go 1.25
reads the cgroup CPU limit instead, and it never reads the request
([Go 1.25 release notes][go125]). The default rounds the limit up and has a
floor of 2, so a 1 CPU limit gives GOMAXPROCS 2, not 1
([runtime package][goruntime]). The Go 1.26 and 1.27 notes say nothing that
changes this.

The lab builds one program twice from the `golang:1.27.5-alpine3.25` image,
pinned by digest. The two builds differ only in the `go` line of `go.mod`,
which the build sets through the `GOLINE` build argument: 1.24 and 1.25.0.
Both builds use the Go 1.27.5 toolchain. No Go 1.24 toolchain was used. The
`go` line selects the GODEBUG defaults ([GODEBUG][godebug]), so the 1.24 build
has `containermaxprocs=0` and `updatemaxprocs=0`, which turn off the two Go
1.25 settings.

Step 5c checks the toolchain in the pinned image.

```bash
docker run --rm --entrypoint go "$GOIMG" version
```

<!-- gate: output -->
```
go version go1.27.5 linux/amd64
```

Then it builds the two images and prints their sizes. Both are 2.49MB.

```bash
docker build -q --build-arg GOLINE=1.24 -t "$IMG:go124" "$SRC" >/dev/null && docker build -q --build-arg GOLINE=1.25.0 -t "$IMG:go125" "$SRC" >/dev/null && docker images --format '{{.Repository}}:{{.Tag}} {{.Size}}' "$IMG" | sort
```

<!-- gate: output -->
```
p19-02-gorun:go124 2.49MB
p19-02-gorun:go125 2.49MB
```

The same step runs each image with no CPU limit. The recording also holds a
`broken pipe` message from `head`, which the block leaves out.

```bash
for t in go124 go125; do docker run --rm "$IMG:$t" info | head -1; done
```

<!-- gate: output -->
```
go1.27.5 NumCPU=4 GOMAXPROCS=4 GODEBUG defaults: containermaxprocs=0 updatemaxprocs=0
# ...
go1.27.5 NumCPU=4 GOMAXPROCS=4 GODEBUG defaults: (none: the Go 1.25 defaults)
```

Both report GOMAXPROCS 4, the host's CPU count, because nothing limits them.

Step 5d runs three Pods on that 4 CPU node.

```bash
kubectl get node -o jsonpath='{.items[0].metadata.name} {.items[0].status.capacity.cpu} CPUs{"\n"}'
```

<!-- gate: output -->
```
bookstore-control-plane 4 CPUs
```

Each Pod has a CPU limit of 1 and a memory limit of 64Mi, and runs `spin 8`.
The program keeps four goroutines busy for 8 seconds, and a heartbeat sleeps
for 1 ms in a loop and records how late it wakes. That lateness has two
parts. While the cgroup is throttled no thread of the program runs. And a
woken heartbeat also waits for a thread behind the busy goroutines, because
the Go scheduler preempts a goroutine only after it has run for about 10 ms
([runtime source][goproc]). The lateness is not the throttle stall alone. The
first Pod, as the script printed it, is below. It carries the baseline from
[01.01](../01-core-workloads/01-pods.md). The image is one the script built
and loaded into the node, so it has a tag and `imagePullPolicy: Never`. Its
requests equal its limits, which makes it Guaranteed.

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: spin-go124
  namespace: p19-02-goruntime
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
    - name: app
      image: p19-02-gorun:go124
      imagePullPolicy: Never
      args: ["spin", "8"]
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
      resources:
        requests: {cpu: "1", memory: 64Mi}
        limits: {cpu: "1", memory: 64Mi}
      env:
        []
```

The other two Pods differ only in the lines that `diff` prints. The second
runs the Go 1.25 image. The third runs the Go 1.24 image and takes GOMAXPROCS
from its own CPU limit.

```bash
diff spin-go124.yaml spin-go125.yaml; diff spin-go124.yaml spin-go124-env.yaml
```

<!-- gate: output -->
```
4c4
<   name: spin-go124
---
>   name: spin-go125
17c17
<       image: p19-02-gorun:go124
---
>       image: p19-02-gorun:go125
4c4
<   name: spin-go124
---
>   name: spin-go124-env
29c29,32
<         []
---
>         - name: GOMAXPROCS
>           valueFrom:
>             resourceFieldRef:
>               resource: limits.cpu
```

The script runs the Pods one at a time, so they do not compete for the
node's CPUs. Each log has the Go version and GOMAXPROCS, the `cpu.max` and
`memory.max` the Pod saw, the heartbeat lateness, and the `cpu.stat` change
over the 8 seconds. The results are below, in the order of the Pods.

```bash
kubectl -n p19-02-goruntime logs spin-go124
kubectl -n p19-02-goruntime logs spin-go125
kubectl -n p19-02-goruntime logs spin-go124-env
```

<!-- gate: output -->
```
go1.27.5 NumCPU=4 GOMAXPROCS=4 GODEBUG defaults: containermaxprocs=0 updatemaxprocs=0
cpu.max="100000 100000" memory.max="67108864" GOMEMLIMIT: none
heartbeat lateness: p50 83.9 ms, p99 104.7 ms, max 109.1 ms
cpu.stat over 8 s: nr_periods 81, nr_throttled 81
# ...
go1.27.5 NumCPU=4 GOMAXPROCS=2 GODEBUG defaults: (none: the Go 1.25 defaults)
cpu.max="100000 100000" memory.max="67108864" GOMEMLIMIT: none
heartbeat lateness: p50 19.2 ms, p99 61.5 ms, max 62.8 ms
cpu.stat over 8 s: nr_periods 80, nr_throttled 80
# ...
go1.27.5 NumCPU=4 GOMAXPROCS=1 GODEBUG defaults: containermaxprocs=0 updatemaxprocs=0
cpu.max="100000 100000" memory.max="67108864" GOMEMLIMIT: none
heartbeat lateness: p50 19.1 ms, p99 39.3 ms, max 39.3 ms
cpu.stat over 8 s: nr_periods 80, nr_throttled 14
```

The Pods are Guaranteed, as the QoS class of the first one shows.

```bash
kubectl -n "$NS" get pod spin-go124 -o jsonpath='{.status.qosClass}{"\n"}'
```

<!-- gate: output -->
```
Guaranteed
```

The limit caps the CPU a Pod can use, and GOMAXPROCS decides how fast the
program spends it. All three Pods had the same 1 CPU quota. Two measures
compare them, and they answer different questions.

`nr_throttled` counts the periods in which the kernel stopped the cgroup. It
was 81 of 81 with GOMAXPROCS 4, the Go 1.24 default. It was 80 of 80 with the
Go 1.25 default of 2, because four busy goroutines on two threads still ask
for 2 CPUs of quota against a budget of 1. It was 14 of 80 with GOMAXPROCS 1,
set from the downward API, so that setting nearly removes the throttling. The
lab did not print `throttled_usec`, as the list of problems above explains.

The heartbeat p99 is the better latency comparison: 104.7, 61.5 and 39.3 ms
for GOMAXPROCS 4, 2 and 1. The program does not print its sample count. The
Pod with GOMAXPROCS 4 woke 84 ms late at the median, so over 8 seconds it
made roughly 95 heartbeats, and its p99 is close to its max. The p50 is not. It was 83.9 ms with 4 threads,
where the stall is long enough to move the median, but 19.2 ms with 2 threads
and 19.1 ms with 1 thread, though the 1 thread Pod was throttled in only 14
periods. So the 19 ms is mostly not the throttle stall. It fits the heartbeat
waiting behind four busy goroutines on one or two threads, which the
scheduler preempts after about 10 ms. The recording does not isolate that
cause. What it does show is that the p50 does not tell 2 threads from 1.

The heartbeat is a timer inside the program. It is not request latency, and
the lab timed no request in these steps. The numbers also vary between runs.
Run 1 of the same script gave a p50 of 74.0 ms for GOMAXPROCS 4 and 7 of 81
periods throttled for GOMAXPROCS 1. Read the pattern, not the digits.

For a Go program older than 1.25, or when you want an exact setting, take
GOMAXPROCS from the limit with a `resourceFieldRef` on `limits.cpu`, as the
third Pod does. The downward API rounds the limit up to a whole number with
the default divisor of 1, so a 200m or 500m limit gives GOMAXPROCS 1 and 1500m
gives 2. With no CPU limit the variable holds the node's allocatable CPUs
([downward API][downward]). The lab ran only a limit of 1, so the fractional
cases are cited, not run. The variable is set when the container starts, and the
downward API page says a resize in place does not change it until the
container restarts ([downward API][downward]). A Go 1.25 program that sets
GOMAXPROCS by hand also turns off the automatic value
([Go 1.25 release notes][go125]).

This is the case that
[A default I would use](#a-default-i-would-use-and-when-it-flips) warns
about: threads that run in parallel spend quota faster than the clock. Size
the limit to the burst, or set GOMAXPROCS to what the limit can pay for.

### CPU weight under contention (step 6)

A CPU request does not cap a container. It becomes the container's
`cpu.weight`, and the weight decides anything only when two busy containers
want the same CPU. This step makes that contention happen on purpose, so the
weight can be seen working.

The two Pods have no CPU limit. `spin-big` requests 1 CPU and `spin-small`
requests 100m, and each runs a busy loop. They are the step 2 manifest again,
with these `resources` lines. Each Pod first waits for the file `/tmp/go`,
so that both start spinning together once the script creates it, and the API
server is not starved while the Pods come up. The command is
`sh -c "while [ ! -e /tmp/go ]; do sleep 1; done; while :; do :; done"`.

```yaml
# spin-big
resources: {requests: {cpu: "1", memory: 8Mi}, limits: {memory: 16Mi}}
# spin-small
resources: {requests: {cpu: 100m, memory: 8Mi}, limits: {memory: 16Mi}}
```

Apply both Pods. The script applies the manifests, and the next block shows
the lines it prints.

```bash
kubectl apply -f spin-big.yaml -f spin-small.yaml && kubectl -n $NS wait --for=condition=Ready pod/spin-big pod/spin-small --timeout=120s
```

<!-- gate: output -->
```text
pod/spin-big created
pod/spin-small created
pod/spin-big condition met
pod/spin-small condition met
```

First, the weights and quotas the runtime wrote for the two containers:

```bash
for p in spin-big spin-small; do docker exec "$NODE" sh -c "cd $(cgdir $p) && grep -H . cpu.weight cpu.max"; done
```

<!-- gate: output -->
```text
cpu.weight:100
cpu.max:max 100000
cpu.weight:17
cpu.max:max 100000
```

The 1 CPU request became weight 100, and the 100m request became weight 17.
The kubelet turns a request into CPU shares, and the container runtime
turns shares into `cpu.weight`. The lab's runc is 1.4.3. The
[cgroup v1 to v2 conversion post][conversion]
explains the formula.

Both files read `max 100000` for `cpu.max`, which means no quota. Neither
Pod can be throttled, so any slowdown in this step is contention and not a
limit.

Next, the node container is pinned to one CPU. The script read the node's
CPUs first and printed `0-3` as a comment. The node is a kind node container
with four CPUs, and its control plane runs inside it. Pinning it to CPU 0
forces both Pods, and the control plane, onto the same CPU. The comment marks
the pin as a **deliberate action** for this lab. It is not a setting to copy
to a real node.

```bash
# deliberate: pin the node container to host CPU 0 so the Pods must share one CPU
docker update --cpuset-cpus=0 "$NODE"; docker exec "$NODE" cat $CG/cpuset.cpus.effective
```

<!-- gate: output -->
```text
p19-02-cgroups-control-plane
0
```

Now both busy loops run at once, for 20 seconds each:

```bash
cpu_delta spin-big 20 & p=$!; cpu_delta spin-small 20; wait $p
```

<!-- gate: output -->
```text
spin-small: 73m of CPU used; 0 periods, 0 throttled; 0 ms throttled
spin-big: 711m of CPU used; 0 periods, 0 throttled; 0 ms throttled
```

Over the 20 seconds, `spin-big` used 711m and `spin-small` used 73m. That is
about 91:9. The two container weights above, 100 and 17, are not what decided
that split. Each container is the only child of its Pod cgroup, and the two
Pod cgroups are siblings under the Burstable slice, so the Pod cgroups'
`cpu.weight` files decide how the CPU divides between them. The lab did not
read those two files. By the linear formula that step 3b found at the Pod
level, a 1 CPU request (1024 shares) gives 39 and a 100m request (102 shares)
gives 4. That is arithmetic, not a capture. It gives 39 of 43, or 90.7:9.3,
and the observed 711 of 784 is also 90.7:9.3. Both counters read zero periods and zero
throttled time, which confirms that the Pods were not held back by a limit.

A request matters only under contention. Without the pin, the two loops sit on
different CPUs and both run at full speed. The weight decides the split only
when the CPU is short. The script restores the node's CPUs after step 6c, and
reads them back. This ran after step 6c, so the PSI reads in the next section
were taken while the node was still pinned:

```bash
docker exec "$NODE" cat $CG/cpuset.cpus.effective
```

<!-- gate: output -->
```text
0-3
```

### Pressure stall information: files, node and kubelet (steps 6b, 6c and 8)

The weights say who gets CPU. Pressure stall information (PSI) says who had to
wait for it. The kernel publishes `cpu.pressure` for each cgroup. The file has
two lines:

- `some`: the share of time that at least one task in the cgroup was stalled,
  waiting for CPU.
- `full`: the share of time that every non-idle task in the cgroup was stalled
  at once.

Each line reports averages over 10, 60 and 300 seconds (`avg10`, `avg60`,
`avg300`) and a running `total` in microseconds. The
[kernel PSI documentation](https://docs.kernel.org/accounting/psi.html)
defines both lines. For CPU at the system level the kernel reports `full` as
zero, so a CPU `full` value only appears in a cgroup.

The kubelet exposes PSI as a stable feature. The
[feature gates reference][gates]
lists KubeletPSI as stable from 1.36, on by default and locked. The lab runs
Kubernetes 1.37. PSI needs cgroup v2, Linux 4.20 or later, `CONFIG_PSI=y`, and
a kernel that was not booted with `psi=0`. The
[cgroup v2 shift post][shift]
states the same requirements.

Read the two Pods' CPU pressure first:

```bash
for p in spin-big spin-small; do echo "== $p"; docker exec "$NODE" cat $(cgdir $p)/cpu.pressure; done
```

<!-- gate: output -->
```text
== spin-big
some avg10=25.47 avg60=9.07 avg300=2.17 total=6894493
full avg10=25.47 avg60=9.07 avg300=2.17 total=6888432
== spin-small
some avg10=82.75 avg60=29.28 avg300=6.99 total=21999621
full avg10=82.73 avg60=29.25 avg300=6.98 total=21991748
```

The Pod with weight 17 waited longer: `spin-small` shows an `avg10` of
82.75, against 25.47 for `spin-big`. Less weight means more waiting. Each Pod
runs one busy task, so its `some` and `full` lines track each other. This is
contention, and not a limit: neither Pod has a quota, and `cpu_delta` counted
no throttled periods for either.

Next, the node container's own cgroup, and the host's pressure file from
inside the node:

```bash
echo "== node container cgroup"; docker exec "$NODE" cat $CG/cpu.pressure; echo "== /proc/pressure/cpu inside the node (the host's, not the node's)"; docker exec "$NODE" cat /proc/pressure/cpu
```

<!-- gate: output -->
```text
== node container cgroup
some avg10=91.93 avg60=47.04 avg300=15.00 total=52593135
full avg10=2.90 avg60=14.11 avg300=6.39 total=23922512
== /proc/pressure/cpu inside the node (the host's, not the node's)
some avg10=89.14 avg60=47.34 avg300=15.91 total=57355654
full avg10=0.00 avg60=0.00 avg300=0.00 total=0
```

The node container's `some` reads 91.93: at almost every moment, at least one
task in the node was waiting for CPU. Its `full` reads 2.90, so all of the
node's non-idle tasks were stalled together for only a small share of the
time. The second file is the host's. Reading `/proc/pressure/cpu` from inside
the node gives the host kernel's numbers, not the node's, which is why the
`full` line is zero there. Use the node container's cgroup file when you want
the node's own pressure.

Read utilisation, pressure and `cpu.stat` together to decide what the
pressure means:

| What you see | What it means | What to do |
|---|---|---|
| Busy CPU, low pressure | The work fits. Nothing waits for long | Nothing |
| High pressure, busy node | Contention: Pods wait for CPU others use | Add CPU, or fix the requests |
| High pressure, node CPU spare, `nr_throttled` rising | The Pod's own limit throttles it | Raise or drop that limit |

The last row is the case the
[Kubernetes PSI post][psi-post] shows in its run C. Its throttling counter
"points to the pod's limit rather than competition with other workloads", so
adding node capacity would not reduce the pressure. The node has room, but the
Pod still waits. Step 4b showed the same on `spin-limited`.

Step 6c checks what the kubelet reports. The Summary API returns node and
per-container PSI. The kubelet's `/metrics/cadvisor` endpoint returns the same
signals as Prometheus counters. The lab reads both through the API server's
node proxy:

```bash
kubectl get --raw "/api/v1/nodes/$NODE/proxy/stats/summary" | jq -c '.node.cpu.psi, (.pods[] | select(.podRef.name == "spin-big") | .containers[0].cpu.psi)'
```

<!-- gate: output -->
```text
{"full":{"total":23921544,"avg10":3.55,"avg60":14.59,"avg300":6.43},"some":{"total":49518770,"avg10":90.37,"avg60":45.28,"avg300":14.43}}
{"full":{"total":3913966,"avg10":20.97,"avg60":5.64,"avg300":1.26},"some":{"total":3920027,"avg10":20.97,"avg60":5.64,"avg300":1.26}}
```

The first line is the node's `.node.cpu.psi`. The second is the container
`.cpu.psi` of `spin-big`, read from the Pod's first container. The `total`
values are in microseconds: the `spin-big` totals here match the seconds in
the cAdvisor counters below.

These numbers are older than the ones in step 6b. The `spin-big` `some` total
was 6894493 in the file a moment before and 3920027 here, and the node's
`some` `avg10` is 90.37 here against 91.93 for the cgroup file. The kubelet
most likely samples the files on its own interval, as the cAdvisor counters did in step
5b, so read the kernel's files when you need the current value and the
kubelet's numbers when you need what Prometheus will see.

The cAdvisor endpoint publishes six PSI counter names. Each resource has a
`waiting` and a `stalled` counter:

```bash
kubectl get --raw "/api/v1/nodes/$NODE/proxy/metrics/cadvisor" | grep -o '^container_pressure_[a-z_]*' | sort -u
```

<!-- gate: output -->
```text
container_pressure_cpu_stalled_seconds_total
container_pressure_cpu_waiting_seconds_total
container_pressure_io_stalled_seconds_total
container_pressure_io_waiting_seconds_total
container_pressure_memory_stalled_seconds_total
container_pressure_memory_waiting_seconds_total
```

In this lab's numbers, the `waiting` counter matched the `some` total, and the
`stalled` counter matched the `full` total. That is what the lab read, and not
a quote from upstream. The cAdvisor counters are in seconds, while the Summary
API totals are in microseconds. For `spin-big`, the `stalled` counter reads
3.913966 seconds, which is the `full` total of 3913966 microseconds. Its
`waiting` counter reads 3.920027 seconds, which is the `some` total of 3920027
microseconds. Filter the counters for the two Pods:

```bash
kubectl get --raw "/api/v1/nodes/$NODE/proxy/metrics/cadvisor" | grep -E '^container_pressure_cpu_(waiting|stalled)_seconds_total\{.*container="app".*pod="spin-(big|small)"' | sed -E 's/\{.*pod="([^"]*)".*\} / \1 /' | awk '{print $1, $2, $3}'
```

<!-- gate: output -->
```text
container_pressure_cpu_stalled_seconds_total spin-big 3.913966
container_pressure_cpu_stalled_seconds_total spin-small 8.58181
container_pressure_cpu_waiting_seconds_total spin-big 3.920027
container_pressure_cpu_waiting_seconds_total spin-small 8.589683
```

`spin-small` waited 8.59 seconds, against 3.92 seconds for `spin-big`. The
counters show the same contention as the `cpu.pressure` files, now in a form a
Prometheus query can read. The kubelet also reports `waiting` and `stalled`
for memory and for I/O, and step 7d reads the memory ones.

Step 8 reads the I/O pressure file. It exists in the same format. The lab
reads it on an idle node and does not stress the disk, to spare the lab host.

```bash
docker exec "$NODE" cat $CG/io.pressure
```

<!-- gate: output -->
```text
some avg10=0.00 avg60=0.00 avg300=0.00 total=203809
full avg10=0.00 avg60=0.00 avg300=0.00 total=120391
```

The zero readings show that the file exists and that nothing waited for I/O
during the lab. They do not show how I/O pressure looks under load. This lab
did not produce that load, so do not read these zeros as a baseline.

### Who may read the kubelet's endpoints (step 6d)

Step 6d asks who is allowed to read these numbers. The kubelet has its own
HTTPS API, and it authorizes each request by the path it targets: `/stats/*`
needs `nodes/stats`, `/metrics/*` needs `nodes/metrics`, and the paths it does
not name need `nodes/proxy`, which reaches command execution. A `get` on
`nodes/proxy` is therefore not a read-only grant. The path-to-subresource
table, the WebSocket-over-GET point and the `KubeletFineGrainedAuthz` gate are
taught in [05.06, section 4][ch0506] and the
[kubelet authentication and authorization reference][kubelet-authz]. This step
adds a measurement of the monitoring account that 05.06 describes.

Step 6d creates a ServiceAccount named `psi-reader` in the lab namespace. It
is bound through a ClusterRole and ClusterRoleBinding, both named
`p19-02-psi-reader`, that grant `get` on `nodes/metrics` and `nodes/stats`
only. The role grants no `nodes/proxy`. The ServiceAccount does not mount a
token into any Pod (`automountServiceAccountToken: false`), because nothing
runs as it. The lab uses it only to mint a short-lived token by hand. This is
the complete file:

```yaml
apiVersion: v1
kind: ServiceAccount
metadata:
  name: psi-reader
  namespace: p19-02-lab
automountServiceAccountToken: false
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: p19-02-psi-reader
rules:
  - apiGroups: [""]
    resources: ["nodes/metrics", "nodes/stats"]
    verbs: ["get"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: p19-02-psi-reader
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: p19-02-psi-reader
subjects:
  - kind: ServiceAccount
    name: psi-reader
    namespace: p19-02-lab
```

```bash
kubectl apply -f psi-reader.yaml
```

<!-- gate: output -->
```text
serviceaccount/psi-reader created
clusterrole.rbac.authorization.k8s.io/p19-02-psi-reader created
clusterrolebinding.rbac.authorization.k8s.io/p19-02-psi-reader created
```

First, `kubectl auth can-i` checks the same resources for that account.
A subresource is not part of the resource argument: kubectl splits that
argument at `/` into a type and a name, so `nodes/metrics` would ask about a
node named `metrics`. Name the resource `nodes` and pass the subresource with
`--subresource`:

```bash
for r in metrics stats proxy; do echo "nodes/$r: $(kubectl auth can-i get nodes --subresource=$r --as=system:serviceaccount:$NS:psi-reader)"; done
```

<!-- gate: output -->
```text
Warning: resource 'nodes' is not namespace scoped

nodes/metrics: yes
Warning: resource 'nodes' is not namespace scoped

nodes/stats: yes
Warning: resource 'nodes' is not namespace scoped

nodes/proxy: no
```

The account may read `nodes/metrics` and `nodes/stats`, which the role
grants, and may not read `nodes/proxy`, which it does not. The warning before
each answer says that `nodes` is not namespace scoped, and the answer follows
it. This check asks the API server's authorizer about the account. It
does not show what the kubelet does, which is the next check.

Next, the same account's token is sent straight to the kubelet, from inside
the node container:

```bash
TOKEN=$(kubectl -n $NS create token psi-reader --duration=10m); for path in /metrics/cadvisor /stats/summary /configz /pods; do echo "$path: HTTP $(docker exec "$NODE" curl -sk -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $TOKEN" https://127.0.0.1:10250$path)"; done
```

<!-- gate: output -->
```text
/metrics/cadvisor: HTTP 200
/stats/summary: HTTP 200
/configz: HTTP 403
/pods: HTTP 403
```

The token opened the two paths its role covers, `/metrics/cadvisor` and
`/stats/summary`, and was refused the two it does not. The `-k` flag skips
verification of the kubelet's serving certificate. That is acceptable for a
throwaway lab node and not for a real check, which should verify the
certificate.

The lab's own reads in steps 6b and 6c go through the API server's node proxy,
using the lab's kubeconfig user and not `psi-reader`. The grant that matters
for a monitoring agent is therefore the one the kubelet enforced above.

Read access to metrics is not harmless. The cAdvisor output in step 6c names
Pods and containers. Grant `nodes/metrics` and `nodes/stats` only to the
component that needs them, and keep `nodes/proxy` out of any metrics account.


### Memory QoS on 1.37: the gate is on, nothing is written (steps 7 and 7b)

As of 2026-12-12, the MemoryQoS feature gate is Beta and on by default
from Kubernetes 1.37. It was Alpha from 1.22 to 1.36, off by default
([feature gates][fg]). Turning the gate on does not, by itself, write
any memory cgroup file. Two kubelet fields decide what gets written.
`memoryThrottlingFactor` controls `memory.high`, and it is unset (nil)
by default. `memoryReservationPolicy` controls `memory.min` and
`memory.low`, and it defaults to `None` ([Pod QoS][qos], [kubelet
config reference][kcfg]).

This section checks that on a one-node lab cluster. Step 7 starts with
the kubelet defaults and reads the memory files of a new Pod. Step 7c
changes the kubelet, in the lab only. Steps 7b and 7d put memory
pressure on a Pod before and after that change.

Step 7 applies `memfill-default` and reads its container cgroup. It is the
step 2 manifest with a CPU request, a memory request and limit, and a
memory-backed `emptyDir` at `/fill`. Writing into that volume uses node
memory, and the kernel charges it to the container's cgroup, which step 7b
shows in `memory.current`. `memfill-qos` in step 7c has the same `resources`.

```yaml
# memfill-default and memfill-qos: resources, one more mount, one more volume
resources: {requests: {cpu: 50m, memory: 32Mi}, limits: {memory: 64Mi}}
volumeMounts:
  - {name: tmp, mountPath: /tmp}
  - {name: fill, mountPath: /fill}
volumes:
  - {name: tmp, emptyDir: {}}
  - {name: fill, emptyDir: {medium: Memory, sizeLimit: 64Mi}}
```

```bash
kubectl apply -f memfill-default.yaml && kubectl -n $NS wait --for=condition=Ready pod/memfill-default --timeout=120s
```

<!-- gate: output -->
```
pod/memfill-default created
pod/memfill-default condition met
```

The first command reads the container cgroup. The second reads the swap lines
of `/proc/meminfo` inside the node container. The container shares the host's
`/proc/meminfo`, so these are the lab host's swap lines.

```bash
docker exec "$NODE" sh -c "cd $(cgdir memfill-default) && grep -H . memory.high memory.low memory.min memory.max memory.swap.max"; docker exec "$NODE" grep -i '^swap' /proc/meminfo
```

<!-- gate: output -->
```
memory.high:max
memory.low:0
memory.min:0
memory.max:67108864
memory.swap.max:0
SwapCached:            0 kB
SwapTotal:       3145724 kB
SwapFree:        3145724 kB
```

With the defaults, `memory.high` is `max`, so no throttle is set.
`memory.low` and `memory.min` are 0, so no protection is set.
`memory.max` is 67108864 bytes, which is 64 MiB, the limit this Pod
sets. `memory.swap.max` is 0. The host reports swap (`SwapTotal`), yet
this Pod's swap limit is 0. The swap section below explains why that
matters.

Step 7b writes 54 MiB into a memory-backed volume (tmpfs) in the same
Pod. With no `memory.high`, the kernel does not throttle the write, and
the pressure files stay at zero.

```bash
fill memfill-default
```

<!-- gate: output -->
```
56623104 bytes (54.0MB) copied, 0.025244 seconds, 2.1GB/s
memory.current:57139200
memory.events:low 0
memory.events:high 0
memory.events:max 0
memory.events:oom 0
memory.events:oom_kill 0
memory.events:oom_group_kill 0
memory.events:sock_throttled 0
memory.pressure:some avg10=0.00 avg60=0.00 avg300=0.00 total=0
memory.pressure:full avg10=0.00 avg60=0.00 avg300=0.00 total=0
```

The `high` event count is 0, and both pressure lines are zero. The
write took 0.025 seconds. Keep that number, because step 7d takes much
longer for the same amount of data. The `fill` helper runs `dd` in the Pod,
waits 12 seconds, reads the cgroup files, and prints the `dd` summary line
when `dd` ends. Here the summary line came first because `dd` had already
finished.

### Opting in: throttling factor and tiered reservation (step 7c)

Step 7c is a **lab-only change**. It appends two lines to the kubelet
configuration file on the node and restarts the kubelet. It is the one
kubelet edit in the lab. A real node should take such a change through a
configuration drop-in, a canary and a planned restart, which chapter [19.01](01-kubelet-configuration-and-eviction.md) covers.

```bash
docker exec "$NODE" sh -c "printf 'memoryThrottlingFactor: 0.5\nmemoryReservationPolicy: TieredReservation\n' >> /var/lib/kubelet/config.yaml && systemctl restart kubelet"; sleep 15; kubectl wait --for=condition=Ready "node/$NODE" --timeout=120s
```

<!-- gate: output -->
```
node/p19-02-cgroups-control-plane condition met
```

The kubelet's `configz` endpoint confirms that it read both values.

```bash
kubectl get --raw "/api/v1/nodes/$NODE/proxy/configz" | jq -c '.kubeletconfig | {memoryThrottlingFactor, memoryReservationPolicy, featureGates}'
```

<!-- gate: output -->
```
{"memoryThrottlingFactor":0.5,"memoryReservationPolicy":"TieredReservation","featureGates":null}
```

The kubelet reads the setting at start, so Pods created before the
restart keep their old files. Step 7c then creates two new Pods. The
first is `memfill-qos`, with a request of 32Mi and a limit of 64Mi. The
second is `qos-guaranteed-2`, a Guaranteed Pod.

```bash
kubectl apply -f memfill-qos.yaml -f qos-guaranteed-2.yaml && kubectl -n $NS wait --for=condition=Ready pod/memfill-qos pod/qos-guaranteed-2 --timeout=120s
```

<!-- gate: output -->
```
pod/memfill-qos created
pod/qos-guaranteed-2 created
pod/memfill-qos condition met
pod/qos-guaranteed-2 condition met
```

The next command reads the memory files of both new Pods.

```bash
for p in memfill-qos qos-guaranteed-2; do echo "== $p"; docker exec "$NODE" sh -c "cd $(cgdir $p) && grep -H . memory.high memory.low memory.min memory.max"; done
```

<!-- gate: output -->
```
== memfill-qos
memory.high:50331648
memory.low:33554432
memory.min:0
memory.max:67108864
== qos-guaranteed-2
memory.high:max
memory.low:0
memory.min:33554432
memory.max:33554432
```

For a Burstable container, the Pod QoS page gives the `memory.high`
formula as `requests + memoryThrottlingFactor * (limits - requests)`.
For `memfill-qos` that is 32 MiB + 0.5 x (64 MiB - 32 MiB), which is
48 MiB. The output shows 50331648 bytes, which is 48 MiB. Under
`TieredReservation`, a Burstable container's `memory.low` is its
request, 33554432 bytes (32 MiB).

`qos-guaranteed-2` is Guaranteed. Its `memory.min` is its request, 32
MiB. Its `memory.high` stays `max`, because a Guaranteed container gets no
`memory.high`. Its `memory.max` is 33554432, the same value as its
`memory.min`, because its request and limit are equal. The Pod QoS page warns
about exactly this case: with `TieredReservation`, a Guaranteed Pod's
`memory.min` equals its `memory.max`. For a workload with a large page cache,
the kernel might be unable to reclaim enough of it before the cgroup reaches
`memory.max`, which can end in an OOM kill. The page's advice is to size the
memory limit with headroom for the page cache. The lab did not run that case.

The Pod that was already running keeps the files it had before the
restart.

```bash
echo "== the Pod that was already running keeps what it had"; docker exec "$NODE" sh -c "cd $(cgdir memfill-default) && grep -H . memory.high memory.low memory.min"
```

<!-- gate: output -->
```
== the Pod that was already running keeps what it had
memory.high:max
memory.low:0
memory.min:0
```

The kubelet also sets `memory.min` and `memory.low` on its own cgroups,
the `kubepods` cgroup and the Burstable slice under it. The next command
reads those ancestors.

```bash
echo "== the ancestors: the kubepods cgroup and the Burstable slice"; docker exec "$NODE" sh -c "for d in \$(find $CG -maxdepth 3 -type d \( -name '*kubepods.slice' -o -name '*kubepods-burstable.slice' \)); do grep -H . \$d/memory.min \$d/memory.low | sed 's#$CG/##'; done"
```

<!-- gate: output -->
```
== the ancestors: the kubepods cgroup and the Burstable slice
kubelet.slice/kubelet-kubepods.slice/memory.min:555745280
kubelet.slice/kubelet-kubepods.slice/memory.low:488636416
kubelet.slice/kubelet-kubepods.slice/kubelet-kubepods-burstable.slice/memory.min:0
kubelet.slice/kubelet-kubepods.slice/kubelet-kubepods-burstable.slice/memory.low:488636416
```

The `kubepods` cgroup has `memory.min` of 555745280 bytes and
`memory.low` of 488636416 bytes. The Burstable slice has `memory.low` of
488636416 bytes. Per the Pod QoS page, the kubelet sets `memory.min` on the
`kubepods` cgroup to the sum of the Guaranteed and Burstable requests, and
`memory.low` there and on the Burstable slice to the sum of the Burstable
requests. The numbers fit: the difference between the two `kubepods` values
is 67108864 bytes, which is 64 MiB, the two Guaranteed Pods' requests of 32
MiB each. The lab read these files only after the restart, so it did not show
the values from before.

### Memory pressure from memory.high (step 7d)

Step 7d writes the same 54 MiB into `memfill-qos`. This time the data
is above its `memory.high` of 48 MiB and below its `memory.max` of 64
MiB.

```bash
fill memfill-qos
```

<!-- gate: output -->
```
memory.current:56045568
memory.events:low 0
memory.events:high 325
memory.events:max 0
memory.events:oom 0
memory.events:oom_kill 0
memory.events:oom_group_kill 0
memory.events:sock_throttled 0
memory.pressure:some avg10=60.72 avg60=14.63 avg300=3.21 total=10969421
memory.pressure:full avg10=60.72 avg60=14.63 avg300=3.21 total=10969421
56623104 bytes (54.0MB) copied, 27.867362 seconds, 1.9MB/s
```

The `high` event count is 325, and `max` and `oom_kill` are both 0.
Memory pressure is high: `some` and `full` both read `avg10=60.72`. The
write took 27.9 seconds, against 0.025 seconds in step 7b.

The kernel's cgroup v2 documentation says `memory.high` throttles
processes and puts them under heavy reclaim, and it never invokes the
OOM killer ([cgroup v2][kcg]). The kill comes from `memory.max`, which
is 64 MiB here. Chapter [01.03](../01-core-workloads/03-resources-and-qos.md)
covers how requests and limits set those values. Chapter [19.01](01-kubelet-configuration-and-eviction.md) covers the kubelet side.

The cAdvisor endpoint reports the same wait as a counter. The command
below filters the memory pressure counters for the `app` container of
each Pod.

```bash
kubectl get --raw "/api/v1/nodes/$NODE/proxy/metrics/cadvisor" | grep -E '^container_pressure_memory_(waiting|stalled)_seconds_total\{.*container="app".*pod="memfill-(default|qos)"' | sed -E 's/\{.*pod="([^"]*)".*\} / \1 /' | awk '{print $1, $2, $3}'
```

<!-- gate: output -->
```
container_pressure_memory_stalled_seconds_total memfill-default 0
container_pressure_memory_stalled_seconds_total memfill-qos 29.792261
container_pressure_memory_waiting_seconds_total memfill-default 0
container_pressure_memory_waiting_seconds_total memfill-qos 29.792261
```

The `memfill-qos` Pod waited 29.79 seconds on memory. The default Pod
waited 0 seconds. Neither Pod restarted, as the next command shows.

```bash
kubectl -n $NS get pod memfill-default memfill-qos -o custom-columns=NAME:.metadata.name,RESTARTS:.status.containerStatuses[0].restartCount,PHASE:.status.phase
```

<!-- gate: output -->
```
NAME              RESTARTS   PHASE
memfill-default   0          Running
memfill-qos       0          Running
```

The throttle made `memfill-qos` slow, not dead. The kill would come only
if the write had gone past `memory.max`. A non-zero `high` count with a
zero `oom_kill` count means the Pod was slowed and kept running.

### GOMEMLIMIT against the memory limit (step 7e)

Go does not read `memory.max`. Step 7e prints `GOMEMLIMIT: none` next to
`memory.max="67108864"` for a Pod with no GOMEMLIMIT, so the runtime does not
act on the 64 MiB ceiling. GOMEMLIMIT is the Go runtime's own memory limit,
added in Go 1.19. It is soft: as the memory the runtime manages nears the
limit, the garbage collector works harder, and the program may still go over
it ([GC guide][gcguide]). It does not count everything the cgroup counts, so
the guide advises leaving headroom.

Step 7e runs three Pods, one at a time, with the same program. Each keeps 40
MiB of live data and makes about 200 MiB of garbage a second for 6 seconds.
They are the Pod of step 5d with another image tag, a CPU request of 100m and
no CPU limit, and the arguments `mem 40 6`. The `diff` shows what differs
between them.

```bash
diff mem-nolimit.yaml mem-gomemlimit.yaml; diff mem-nolimit.yaml mem-roomy.yaml
```

<!-- gate: output -->
```
4c4
<   name: mem-nolimit
---
>   name: mem-gomemlimit
29c29
<         []
---
>         - {name: GOMEMLIMIT, value: 52MiB}
4c4
<   name: mem-nolimit
---
>   name: mem-roomy
26,27c26,27
<         requests: {cpu: 100m, memory: 64Mi}
<         limits: {memory: 64Mi}
---
>         requests: {cpu: 100m, memory: 128Mi}
>         limits: {memory: 128Mi}
```

`mem-nolimit` has no GOMEMLIMIT and a 64Mi limit. `mem-gomemlimit` has the
same limit and GOMEMLIMIT set to 52MiB, which is 81 percent of the limit.
`mem-roomy` has no GOMEMLIMIT and a limit of 128Mi. The script marks the first
Pod's kill as deliberate, and its log stops after the live data is reported.

```bash
# deliberate: 40 MiB of live data and 200 MiB of garbage a second, no GOMEMLIMIT, 64 MiB limit
kubectl -n p19-02-goruntime logs mem-nolimit
kubectl -n "$NS" get pod mem-nolimit -o jsonpath='{.status.containerStatuses[0].state.terminated.reason} exit code {.status.containerStatuses[0].state.terminated.exitCode}{"\n"}'
```

<!-- gate: output -->
```
go1.27.5 NumCPU=4 GOMAXPROCS=4 GODEBUG defaults: (none: the Go 1.25 defaults)
cpu.max="max 100000" memory.max="67108864" GOMEMLIMIT: none
live data 40 MiB, memory.current 42 MiB
# ...
OOMKilled exit code 137
```

The default GOGC of 100 lets the heap grow to about twice the live data
before the next cycle ([GC guide][gcguide]). With 40 MiB live, that is about
80 MiB, which is over the 64 MiB limit. The kernel's OOM killer sends
SIGKILL, and the container ends `OOMKilled`. `mem-roomy` shows the
same growth: its peak `memory.current` was 86 MiB, and it survived because
its limit is 128 MiB. [01.03](../01-core-workloads/03-resources-and-qos.md)
covers the OOM kill and its exit code.

`mem-gomemlimit` survives, because the runtime collects more often as it
nears 52 MiB. Its log and the log of `mem-roomy` are below.

```bash
kubectl -n p19-02-goruntime logs mem-gomemlimit
kubectl -n p19-02-goruntime logs mem-roomy
```

<!-- gate: output -->
```
go1.27.5 NumCPU=4 GOMAXPROCS=4 GODEBUG defaults: (none: the Go 1.25 defaults)
cpu.max="max 100000" memory.max="67108864" GOMEMLIMIT: 52 MiB
live data 40 MiB, memory.current 42 MiB
survived 6 s: GC cycles 293, peak memory.current 48 MiB, memory.events: low 0 high 0 max 0 oom 0 oom_kill 0 oom_group_kill 0 sock_throttled 0
# ...
go1.27.5 NumCPU=4 GOMAXPROCS=4 GODEBUG defaults: (none: the Go 1.25 defaults)
cpu.max="max 100000" memory.max="134217728" GOMEMLIMIT: none
live data 40 MiB, memory.current 42 MiB
survived 6 s: GC cycles 32, peak memory.current 86 MiB, memory.events: low 0 high 0 max 0 oom 0 oom_kill 0 oom_group_kill 0 sock_throttled 0
```

With 52 MiB the runtime collects earlier and more often. The `mem-gomemlimit`
Pod ran 293 GC cycles in 6 seconds, against 32 for `mem-roomy`, and its peak
was 48 MiB with no OOM event. Run 1 gave 287 cycles. GOMEMLIMIT trades CPU for
memory: here, about nine times the collections. The limit is soft, so it does
not make a leak fit. The GC guide caps the collector's CPU at about 50
percent, so a limit set too low slows the program, by at most about two
times, rather than stopping it ([GC guide][gcguide]). That cap, and a limit
set too low, were cited here and not run.

The three Pods end in different phases.

```bash
kubectl -n "$NS" get pod mem-nolimit mem-gomemlimit mem-roomy -o custom-columns=POD:.metadata.name,PHASE:.status.phase,REASON:.status.containerStatuses[0].state.terminated.reason
```

<!-- gate: output -->
```
POD              PHASE       REASON
mem-nolimit      Failed      OOMKilled
mem-gomemlimit   Succeeded   Completed
mem-roomy        Succeeded   Completed
```

Only `mem-nolimit` failed. The downward API can give `limits.memory` as an
environment variable, but it is the whole limit, with no headroom
([downward API][downward]). Setting a value 5 to 10 percent below it, as the
GC guide advises, would need a startup wrapper that does the arithmetic, or a call from the app to
`debug.SetMemoryLimit`. This lab sets 52MiB by hand, and it ran neither the
wrapper nor the call. The kill of the whole container by `memory.oom.group`
was not observed either, and "Cited, not run" says so.

### Swap on this node

NodeSwap has been stable since Kubernetes 1.34 ([swap][swap]). Two
kubelet settings decide whether a node can use swap.

- `failSwapOn` defaults to `true`. With that default, the kubelet does
  not start on a node that has swap. Set it to `false` to allow swap
  ([kubelet config reference][kcfg]).
- `memorySwap.swapBehavior` defaults to `NoSwap`, so Pods cannot use
  swap. `LimitedSwap` lets Burstable Pods use it.

Under `LimitedSwap`, the swap limit of a Burstable container is its
memory request divided by the node's total memory, times the swap
available to Pods. BestEffort, Guaranteed and high-priority Pods get no
swap. A Burstable Pod whose request equals its limit gets none either
([swap][swap]).

The node's `/proc/meminfo`, which is the host's, reports swap. The
`SwapTotal` line in step 7 is 3145724 kB,
but the swap limit of `memfill-default` is 0 (`memory.swap.max:0`). The
lab does not change the swap settings, so the `NoSwap` default applies:
the configz output in step 1 shows an empty `memorySwap`, and `failSwapOn` is
false because kind sets it. The page says that with `NoSwap` and
`failSwapOn: false`, workloads do not use swap, although processes outside
Kubernetes-managed containers, even the kubelet, can. The lab does not test
`LimitedSwap`, so this section does not show a Pod using swap.

The runtime writes `memory.swap.max` for each container under cgroup
v2 ([swap][swap]). The lab read it for all three QoS Pods in step 3 and for
`memfill-default` here, and it was 0 each time. The Kubernetes project
recommends running control plane nodes without swap, because they mostly host
Guaranteed Pods ([swap][swap]), which `LimitedSwap` would exclude anyway.

### Cleanup and footprint (steps 9 and 10)

Step 9 measures the lab host while the cluster ran. The first command
reads the memory use of the node container.

```bash
docker stats --no-stream --format '{{.Name}} memory {{.MemUsage}}' "$NODE"
```

<!-- gate: output -->
```
p19-02-cgroups-control-plane memory 753.7MiB / 15.61GiB
```

The second command reads the peak from the sample log the lab wrote
during the run.

```bash
sort -n "$work/mem.log" | awk '{v[NR]=$1} END{printf "node container memory: peak %.0f MiB over %d samples\n", v[NR], NR}'
```

<!-- gate: output -->
```
node container memory: peak 758 MiB over 41 samples
```

The peak was 758 MiB over 41 samples. The third command reads the
memory pressure file of the host itself. This is a different view from
the node container's `memory.pressure` in step 7b.

```bash
cat /proc/pressure/memory
```

<!-- gate: output -->
```
some avg10=22.70 avg60=10.54 avg300=2.70 total=8466888
full avg10=1.68 avg60=0.73 avg300=0.18 total=760645
```

Step 10 deletes the cluster.

```bash
kind delete cluster --name "$CLUSTER"
```

<!-- gate: output -->
```
Deleting cluster "p19-02-cgroups" ...
Deleted nodes: ["p19-02-cgroups-control-plane"]
```

Steps 9b and 10b measure and remove the Go steps the same way. At the end of
that run the node container read 542.9MiB, with a peak of 634 MiB over 13
samples, and the three averages of `/proc/pressure/memory` read 0.00 for both
`some` and `full` (total 593 microseconds). Run 1 read 538.6MiB and a peak of
627 MiB. The Pods ran one at a time, with memory limits of 64Mi or 128Mi, so
the Pods add little to a node. This cluster ran etcd with fsync on, unlike the
first recording's, so the two peaks are not a like-for-like comparison. Step
10b deletes the namespace, removes both Go images with `docker rmi`, and
removes them from the node with `crictl rmi`.

## Decision: do you set a CPU limit?

Every Pod should carry an honest CPU request. Whether it also carries a CPU
limit is a decision with a trade-off, and the right answer depends on who
else runs on the node and how far you trust the workload. This section sets
out the options, shows what the lab measured for four of them and for a Go
runtime under a limit (steps 5c and 5d), and then gives a default you can
change.

A request and a limit do different jobs. The request is a weight: when the
CPU is contended, it decides how the time is shared. The limit is a ceiling:
the kernel stops the Pod at that amount of CPU, even when the node is idle.
Both help, and both cost something.

### The options and what each costs

The table names who each choice protects and what it costs. "Neighbours"
means the other Pods on the same node.

| Option | Neighbours | The Pod | Costs |
|---|---|---|---|
| No request, no limit (BestEffort) | Not protected | Not protected | Weight 1, first in line for the OOM killer |
| Request only | Protected by weight | Free to use idle CPU | No ceiling on a runaway process |
| Request and a limit sized to the burst | Protected by the ceiling | Barely throttled in the lab (2 of 63 periods) | Still a ceiling, so it must be sized |
| Request and a tight limit | Protected by the ceiling | Throttled: median 142 ms | Latency, and idle CPU is not lent |
| Guaranteed, whole CPUs, static CPU manager | Protected, cores not shared | Exclusive cores | The static policy, which the lab did not run (see "Cited, not run") |

Two details behind the table. Without a limit, a Pod with a higher weight
gets more of a contended CPU, and nothing stops a runaway loop from taking
idle CPU. With a limit, the ceiling holds even on an idle node.

A limit buys a ceiling against a runaway process, or a compromised Pod that
starts mining. It gives load tests the same ceiling on every run. A Pod is in
the Guaranteed class only when every container has a CPU and a memory limit
equal to its request, so a CPU limit is also the price of that class. See the
[QoS page][qos].

The last row is the static CPU manager policy: only a container in a
Guaranteed Pod with an integer CPU request gets exclusive CPUs, and every
other container runs on the shared pool ([CPU management policies][cpupol]).
Chapter [19.01](01-kubelet-configuration-and-eviction.md) covers it.

A limit costs throttling latency, because a throttled Pod waits for the next
period. It also costs idle CPU: a Pod with a limit cannot use spare CPU above
that limit, even when no one else wants it.

### What the lab measured

The steps above measured four of these options. Steps 5c and 5d add a Go
runtime under a 1 CPU limit, which the table shows as one more row. The table
repeats their numbers in one place, with the step that printed each.

| Option | Lab Pods | Measured | Step |
|---|---|---|---|
| No request, no limit | `qos-besteffort` | `cpu.weight` 1, `oom_score_adj` 1000 | 3, 3b |
| Request only | `spin-big` and `spin-small`, one shared CPU | 711m against 73m of CPU; `spin-small` waited more (`some avg10` 82.75 against 25.47) | 6, 6b |
| Request and a limit sized to the burst | `web-wide`, 500m | median 47 ms against 41 ms with no limit, 2 of 63 periods throttled | 5 |
| Request and a tight limit | `web-limited`, 200m | median 142 ms against 41 ms, at 86m average CPU, 38 of 89 periods throttled | 5 |
| A busy loop under a limit | `spin-limited`, 200m | 200m used, 150 of 150 periods throttled, against 999m and no counted periods with no limit | 4 |
| Request and a limit, Go threads sized to the node | `spin-go124`, 1 CPU limit, GOMAXPROCS 4 | 81 of 81 periods throttled, heartbeat p99 104.7 ms. GOMAXPROCS 2 gave 80 of 80 periods and p99 61.5 ms. GOMAXPROCS 1 gave 14 of 80 periods and p99 39.3 ms. The p50 (83.9, 19.2 and 19.1 ms) does not separate the last two | 5d |

Two readings follow. The limit that was more than twice the average still
tripled the latency, because a limit is checked in each period and not against
the average. The wide limit cost little here (a 6 ms higher median, and 2
throttled periods in 63), and it still bounds a runaway loop. The lab did not
measure the static CPU manager option.

### A default I would use, and when it flips

This is judgement, not a rule. Treat it as the starting point for your own
cluster, and measure it there.

1. Always set an honest CPU request. It is the only input the scheduler and
   the weight have. A request that is far too high wastes capacity, and one
   that is far too low makes a busy Pod lose every contest on the node.
2. Set a CPU limit for untrusted workloads, for multi-tenant namespaces, and
   for Pods that must be predictable. Size the limit to the burst, not the
   average. A 40 ms burst every 100 ms period needs about 400m, because 40 ms
   of CPU inside a 100 ms period is 0.4 of a CPU. The limited Pod in step 5
   averaged 86m and was still throttled at 200m. Threads that run in
   parallel spend quota faster than the clock runs, so count them too: see
   the paragraph after this list.
3. Leave the limit off for trusted, latency-sensitive services. Watch their
   pressure and their throttled ratio instead. Pressure is the PSI metric
   from steps 6b and 6c, and the throttled ratio is the share of periods
   that were throttled. The kubernetes-mixin alert CPUThrottlingHigh
   fires when more than 25% of periods are throttled, over a 5 minute window,
   and it waits 15 minutes before it fires. It is an info alert.

The default flips in three cases:

- Node pressure stays high. If PSI shows the node is short of CPU for long
  stretches and there is no spare CPU, a limit on the noisy Pods is the next
  step.
- A neighbour misbehaves. Limit that neighbour. Do not raise the limits of the
  Pods around it.
- A quota requires it. A namespace that quotas CPU limits will refuse a Pod
  without one. Set the limit, and size it with the process below.

Single-threaded work is not the only way to hit a limit at a low average.
A runtime that sizes its thread pools from the node's CPU count, and not from
the Pod's limit, runs many threads at once. Four threads that each run for
5 ms use 20 ms of quota in 5 ms of wall time. Under a 200m limit, which is
20 ms of quota per 100 ms period, the Pod is then stopped for the other 95 ms,
and its average CPU stays low. The lab's HTTP server was single-threaded and
did not show this, so steps 5c and 5d run the case with a Go program, in [the
Go section](#the-go-runtime-under-a-cpu-limit-steps-5c-and-5d). That run used
a 1 CPU limit, not 200m. Go 1.25 sets GOMAXPROCS from the limit but never
below 2, so even a 200m limit gets two threads ([runtime package][goruntime]).
The runbook lists making the application aware of its cgroup as a
mitigation, which means setting the runtime's CPU count from the limit
([runbook for CPUThrottlingHigh][runbook]).

When the throttled alert fires, the runbook says the alert is informative. It
says not to raise limits unless the application behaves erratically. The
[runbook for CPUThrottlingHigh][runbook] lists the other mitigations. To size
a limit from real usage, use the right-size recipe in
[06.06, capacity and cost](../06-production-readiness/06-capacity-and-cost.md).

## How it works under the hood

The kubelet translates each request and limit into a cgroup setting. The
runtime writes the final files.

**Request to weight.** A request of 200m becomes 204 shares (milliCPU x 1024 /
1000, truncated), a value the kubelet hands to the runtime. The runtime then
converts the shares into `cpu.weight`, and there are two conversions in use.
The old linear formula turns 204 shares into a weight of 8. The newer
quadratic formula, used by crun 1.23 and runc 1.3.2 and later, turns them
into 29. The conversion lives in the runtime, not in Kubernetes. The
[conversion post][cgconv] gives the formulas and examples, and step 3b worked
them for this lab.

In the lab, the container cgroup used the new formula, and the Pod cgroup
matched the old one: 8 at the Pod and 29 at the container. The lab runtime
was runc 1.4.3. That split is a lab finding, not upstream text, and its cause
was not investigated, so check it on your own nodes.

**Limit to quota.** A CPU limit becomes the `cpu.max` file, which has the form
`$MAX $PERIOD`. The default period is 100000 microseconds, which is 100 ms.
The kubelet setting `cpuCFSQuotaPeriod` defaults to 100ms, and changing it
needs the `CustomCPUCFSQuotaPeriod` feature gate. That gate was alpha from
1.12 and is off by default. In step 3b, the Guaranteed Pod shows
`cpu.max:20000 100000`. A quota of 20000 out of a period of 100000 is 0.2 of
a CPU, which is a 200m limit. The kernel hands out that quota in slices. The
default CFS bandwidth slice is 5 ms, from `sched_cfs_bandwidth_slice_us`.
When the quota is spent, the threads wait until the next period.

**Memory limit to `memory.max`.** The Guaranteed Pod in step 3b has
`memory.max:33554432`, which is 32 MiB. The Burstable Pod has
`memory.max:67108864`, which is 64 MiB. The BestEffort Pod has `max`, which
means no limit. Under cgroup v2, `singleProcessOOMKill` defaults to false, so
the kubelet sets `memory.oom.group` and an OOM kill takes every process in
the container, not just one of them.

**QoS slices and the OOM score.** Each Pod sits under the kubepods tree, and the
Burstable Pods sit under their own slice. The kernel's OOM score is set per
class. In step 3b the scores were -997 for Guaranteed, 998 for Burstable and
1000 for BestEffort. The lower the score, the less likely the OOM killer picks
that process.

**Parent quotas throttle children.** The kernel's bandwidth documentation says a
group can be throttled for two reasons: it used its own quota in the period,
or its parent used the parent's. A child can be blocked while it still has
runtime of its own. The five bandwidth counters in `cpu.stat` are
non-hierarchical, so a child's counters do not show a parent's throttling.
Check them on each cgroup that has a quota, not only on the leaf that you are
watching. The lab's Pod cgroups carried the same quota as their containers
(step 3b), so it did not show a parent throttling a child that had quota of
its own left ([sched-bwc][bwc]).

**Pressure.** The kernel reports PSI per cgroup in `cpu.pressure`,
`memory.pressure` and `io.pressure`. Each file has a `some` line, for time
when at least one task is stalled, and a `full` line, for time when every
non-idle task is stalled. The averages cover 10, 60 and 300 seconds. PSI
also supports triggers. A trigger wakes a process when stall time crosses a
threshold inside a window. The lab did not run triggers. The format and the
trigger rules are in the [kernel PSI documentation][psi].

## Production notes

> **In production:** alert on PSI with a threshold taken from the workload's
> own history. A number copied from a blog or a benchmark will fire on your
> nodes at the wrong time.

> **In production:** keep `nodes/proxy` out of monitoring roles and give the
> monitor `nodes/metrics` and `nodes/stats` only (step 6d;
> [05.06][ch0506]).

> **In production:** check the runtime version before you compare
> `cpu.weight` values. crun 1.23 and runc 1.3.2 use the newer formula. Two
> nodes on different runtimes give different weights for the same request,
> and the difference is not a scheduling fault.

> **In production:** put `failCgroupV1` into your upgrade checks. From v1.35
> it defaults to true, so the kubelet will not start on a cgroup v1 node unless
> you set it to false. Check the cgroup version with
> `stat -fc %T /sys/fs/cgroup/`, where `cgroup2fs` means v2.

> **In production:** enable the Memory QoS throttling factor on a canary node
> pool first, and watch the high counter in `memory.events` before you widen
> it. The factor is unset by default, so the kubelet sets no `memory.high`
> until you set it. Memory QoS is beta and on by default from 1.37.

> **In production:** keep swap off on control-plane nodes. The Kubernetes
> project recommends it, because those nodes mostly host Guaranteed Pods and
> swapping critical services could hurt performance. The kubelet's
> `failSwapOn` defaults to true, so a node with swap does not start until you
> change it ([swap documentation][swap]).

> **In production:** the numbers in this chapter come from kind on one host.
> The kernel is the host's kernel, not the node image's. This run used Ubuntu
> 26.04.1 with kernel 7.0.0-1020-azure, on a 4 vCPU CI runner. Your nodes will
> differ, so measure on them. A laptop's numbers differ from a production
> node's for the same reason.

> **In production:** check the `go` line in go.mod, not only the toolchain
> image. A new toolchain with an old `go` line keeps the old GODEBUG defaults,
> so the GOMAXPROCS default stays the old one (steps 5c and 5d). To get the
> new default without raising the `go` line, add `godebug containermaxprocs=1`
> to go.mod or `//go:debug containermaxprocs=1` to the main package
> ([GODEBUG][godebug]). Neither was run. Before Go 1.25, teams used the
> [automaxprocs][automaxprocs] and [automemlimit][automemlimit] libraries,
> which set GOMAXPROCS and GOMEMLIMIT from the cgroup limits. Both are cited,
> not run.

> **In production:** for a Go service, set GOMEMLIMIT below the memory limit,
> with headroom, and watch the GC cycles and CPU after the change (step 7e).


## Cited, not run

The lab steps run the items they show. The items below were not run in the
lab. Each names its source, and each claim rests on that source and not on the
transcript.

- **`io.pressure` under real I/O load.** Step 8 reads the file at idle only,
  to spare the lab host's slow disk. The file format is in the
  [kernel PSI documentation][psi].
- **`cpu.max.burst`.** The lab did not set it, and `nr_bursts` and `burst_usec`
  read 0 in `cpu.stat`. The file exists, its default is 0 and its range is 0
  to `$MAX`, per the [cgroup v2 documentation][kcg].
- **`LimitedSwap` with real swap use.** kind runs the default `NoSwap`, and
  `memory.swap.max` is 0 for every container the lab read. The formula and the
  exclusions are in the [swap documentation][swap].
- **A Guaranteed Pod's `memory.min` protecting it under real reclaim
  contention.** The lab shows the values only (step 7c). The behaviour, and the
  page-cache caution, are in the [Pod QoS documentation][qos].
- **The `CPUThrottlingHigh` alert firing.** It needs Prometheus, which
  [06.01](../06-production-readiness/01-observability-metrics.md) sets up. The
  rule is in the [kubernetes-mixin alerts][mixin], and its advice is in the
  [runbook][runbook].
- **A cgroup v1 node refusing the kubelet.** No cgroup v1 host was available.
  `failCgroupV1` defaults to true from 1.35, per the
  [cgroups architecture page][arch] and the [kubelet configuration
  reference][kcfg]. The first page says the removal of cgroup v1 support
  follows the deprecation policy.
- **`cpuCFSQuota: false` and `cpuCFSQuotaPeriod`.** The lab left both at their
  defaults. `cpuCFSQuotaPeriod` defaults to 100 ms, accepts 1 ms to 1 s and
  needs the alpha `CustomCPUCFSQuotaPeriod` feature gate ([kubelet
  configuration reference][kcfg], [feature gates][fg]).
- **The static CPU manager policy.** The lab did not enable it. Only a
  container in a Guaranteed Pod with an integer CPU request gets exclusive
  CPUs, per the [CPU management policies][cpupol] page.
- **PSI trigger monitors.** A process can ask the kernel to wake it with
  `poll()` when stall time crosses a threshold in a window, on `/proc/pressure`
  files or cgroup pressure files. The lab did not use them. The rules are in
  the [kernel PSI documentation][psi].
- **Multi-threaded runtimes spending quota faster than the clock.** Two
  parts are cited and not run. For JVM and .NET thread pools, the claim and
  its mitigation come from the [runbook for CPUThrottlingHigh][runbook]. For
  Go, the periodic GOMAXPROCS update after the cgroup CPU limit changes (which
  an in-place resize does) is in the [Go 1.25 release notes][go125], and the
  downward API page says an environment variable is not updated by a resize
  ([downward API][downward]). Go's start-up default is run in steps 5c and 5d.
- **A parent quota throttling a child that has quota left.** The lab's Pod
  cgroups carried the same quota as their containers. The rule is in the
  [CFS bandwidth documentation][bwc].
- **`memory.max` causing an OOM kill.** Step 7d writes 54 MiB, under
  the 64 MiB limit, so `max` and `oom_kill` stayed 0. The kill comes from
  `memory.max`, per the [cgroup v2 documentation][kcg] and
  [01.03](../01-core-workloads/03-resources-and-qos.md). Step 7e does show
  that kill, for a Go program with no GOMEMLIMIT: `OOMKilled`, exit code 137.
  The whole-container kill by `memory.oom.group` is still not observed, as
  the first item below says. `oom_group_kill` reads 0 in the two Pods of step
  7e that survived, and the Pod that was killed has no `memory.events` line
  in its log.
- **GOMEMLIMIT thrashing, and a GOMEMLIMIT above the cgroup limit.** The lab
  did not push a program into its limit until it thrashed, and it did not set
  GOMEMLIMIT above `memory.max`. The cap of about 50 percent of CPU for the
  collector, and the slowdown it allows, are in the [GC guide][gcguide].
- **Go details the lab did not run.** There was no Go 1.24 toolchain: the
  lab used the Go 1.27.5 toolchain with `go 1.24` in `go.mod`, which by the
  [GODEBUG documentation][godebug] gives the Go 1.24 defaults, and the Pods
  print `containermaxprocs=0 updatemaxprocs=0`. No HTTP request was timed in
  steps 5c and 5d, only the 1 ms heartbeat (the context is in the
  [runbook][runbook]). The Green Tea collector, on by default since Go 1.26
  ([Go 1.26 release notes][go126]), was not compared with the old one.

Three more statements in this chapter are cited and were not observed:

- `singleProcessOOMKill` defaults to false on cgroup v2, so the kubelet sets
  `memory.oom.group` and an OOM kill takes every process in the container
  ([cgroups v2 blog][blog], [kubelet configuration reference][kcfg]).
- For a BestEffort container, `memory.high` is computed with a request of zero
  and node allocatable memory in place of the limit ([Pod QoS][qos]).
- Memory QoS needs cgroup v2, and the docs recommend kernel 5.9 or later,
  because older kernels can hit a `memory.high` reclaim livelock ([Pod
  QoS][qos]).


## Quick Reference

Secure forms only. The commands run against a kind node, with `NODE` set to
the node container's name and `CG` set to `/sys/fs/cgroup`. On a real node,
drop `docker exec "$NODE"` and run them over SSH. The lab printed the output
of each one, in the step named beside it.

```bash
# Is the node on cgroup v2? cgroup2fs means yes (step 1)
docker exec "$NODE" stat -fc %T /sys/fs/cgroup

# Find the container's cgroup from its container ID (step 3). The class
# slices and Guaranteed Pod slices are at depth 3; Burstable and BestEffort
# Pod slices are one level deeper
docker exec "$NODE" find $CG -maxdepth 3 -type d -name '*kubepods*'
docker exec "$NODE" find $CG -type d -name 'cri-containerd-<container-id>.scope'

# On the node from here (the lab runs each through docker exec, in the
# container's cgroup directory): the CPU and memory files (step 3)
cd <that directory> && grep -H . cpu.weight cpu.max memory.min memory.low memory.high memory.max memory.swap.max

# Throttling counters and pressure (steps 4 and 4b)
cat cpu.stat
cat cpu.pressure memory.pressure io.pressure

# What the kubelet reports (steps 5b and 6c), through the API server's proxy
kubectl get --raw "/api/v1/nodes/$NODE/proxy/stats/summary"
kubectl get --raw "/api/v1/nodes/$NODE/proxy/metrics/cadvisor"
```

`cpu.weight` comes from the CPU request, and only matters under contention.
`cpu.max` is the quota and the period in microseconds, and `max` means no
quota. `memory.max` kills, and `memory.high` throttles. A rising
`nr_throttled` against `nr_periods` in `cpu.stat` means the container's own
limit is holding it back.

Secure forms for a Go service. The reason an OOM kill leaves behind is read
as in [01.03](../01-core-workloads/03-resources-and-qos.md).

To make GOMAXPROCS follow the limit on a Go program older than 1.25, add an
`env` entry named `GOMAXPROCS` that reads `limits.cpu` through a
`resourceFieldRef`, as the third Pod of step 5d does:

```yaml
env:
  - name: GOMAXPROCS
    valueFrom:
      resourceFieldRef:
        resource: limits.cpu
```

Set `GOMEMLIMIT` below `limits.memory`, with headroom. The GC guide advises
leaving 5 to 10 percent. The lab used `52MiB` against 64Mi, which is 81
percent, and did not try a thinner margin (step 7e).

**A restricted Pod with requests, a memory limit and a CPU limit.** The
baseline is the one from [01.01](../01-core-workloads/01-pods.md). The CPU
limit is the decision of the section above, so drop that one line if you
decide against it:

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: limit-skeleton
  namespace: p19-02-lab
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
      image: busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662  # busybox:1.36
      command: ["sleep", "3600"]
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
      resources:
        requests:
          cpu: 200m
          memory: 32Mi
        limits:
          cpu: 400m  # sized to the burst, not the average
          memory: 32Mi
      volumeMounts:
        - name: tmp
          mountPath: /tmp
  volumes:
    - name: tmp
      emptyDir: {}
```

**A ClusterRole for a metrics scraper.** It gets `nodes/metrics` and
`nodes/stats`, and nothing else. It does not get `nodes/proxy`, which reaches
every other kubelet endpoint, command execution included. Bind it to the
scraper's ServiceAccount, as step 6d does:

```yaml
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: kubelet-metrics-reader
rules:
  - apiGroups: [""]
    resources: ["nodes/metrics", "nodes/stats"]
    verbs: ["get"]
```

**One query.** The throttled ratio is built in [06.06][ch0606] (step "Measure
catalog's real usage"), so it is not repeated here. The pressure query is the
share of time a container waited for CPU:

```promql
rate(container_pressure_cpu_waiting_seconds_total[5m])
```

**Checklist before you change a CPU limit.**

- [ ] Confirm the node is on cgroup v2 with `stat -fc %T /sys/fs/cgroup`.
- [ ] Set a CPU request on every container. Under contention it sets the
      share, through `cpu.weight`.
- [ ] Set a memory limit on every container, so `memory.max` is written.
- [ ] Read `nr_throttled` against `nr_periods` in `cpu.stat` before you touch
      a CPU limit.
- [ ] Read the container's CPU pressure, and the node's spare CPU, to tell
      throttling from contention.
- [ ] Grant metrics readers `nodes/metrics` and `nodes/stats`, never
      `nodes/proxy`.
- [ ] After you set `memoryThrottlingFactor`, read `memory.high` and the
      `high` count in `memory.events` on a canary node first.

## Test your understanding

1. **A server with a 200m CPU limit averages 86m, and its requests still
   take three to four times as long as the same server with no limit. Why?**
    <details><summary>Show answer</summary>

    The limit is a quota per period. A 200m limit is `cpu.max` of `20000
    100000` (step 4), so the container gets 20 ms of CPU in each 100 ms
    period. Step 5a calibrates one request to about 40 ms of CPU. A request
    uses the 20 ms quota and then waits for the next period. Step 5 shows
    `web-limited` with a median of 142 ms against 41 ms for `web-free`, and 38
    of 89 periods throttled. The average of 86m is below 200m because the
    server idles between requests, and an average hides the bursts. The wait
    happens inside each request.

    </details>

2. **A Burstable Pod with no CPU limit reads `max 100000` in `cpu.max`. Why
   is there no quota, and what does `nr_periods` read?**
    <details><summary>Show answer</summary>

    The quota comes from the CPU limit, and `qos-burstable` has a CPU request
    of 250m and no limit, so step 3 reads `cpu.max:max 100000`. `max` means no
    quota. The lab's unlimited container, `spin-free`, used 999m of CPU and
    its `cpu.stat` read `nr_periods 0` and `nr_throttled 0` (steps 4 and 4b).
    With no quota, the counters stayed at zero, so a zero `nr_throttled` on
    such a container says nothing about how long it waited.

    </details>

3. **Two busy Pods share one CPU. One requests 1 CPU and one requests 100m.
   How does the CPU split, and which Pod waits more?**
    <details><summary>Show answer</summary>

    The weights were 100 for `spin-big` and 17 for `spin-small`. Over 20
    seconds `spin-big` used 711m and `spin-small` used 73m, about 91:9. The
    two Pods are siblings under the Burstable slice, so their Pod cgroups'
    weights decide the split. The lab did not read those files; the linear
    formula from step 3b gives 39 and 4 for these requests, which is 90.7:9.3
    (arithmetic, not a capture). The container weights of 100 and 17 are not
    what split the CPU. The smaller Pod waits more. Step 6b shows
    `spin-small` with a `some avg10` of 82.75, against 25.47 for `spin-big`,
    and step 6c shows the waiting counter at 8.59 seconds against 3.92.

    </details>

4. **CPU pressure is high on a container, but the node is mostly idle. Is it
   throttling or contention, and which file tells you?**
    <details><summary>Show answer</summary>

    Pressure alone does not tell you. In step 4b, `spin-limited` read `some
    avg10=67.56` on a node with spare CPU, because its quota ran out in each
    period. `cpu.stat` tells you: a rising `nr_throttled` (211 of 213
    `nr_periods` in step 4b) means the Pod's own limit is the cause, and the
    fix is that limit. `spin-small` in step 6 had high pressure and counted no
    throttled periods, so its cause was contention with `spin-big`.

    </details>

5. **What does 1.37 write to `memory.high` by default? And with
   `memoryThrottlingFactor: 0.5` for a container with a 32Mi request and a
   64Mi limit?**
    <details><summary>Show answer</summary>

    By default it writes no `memory.high`. Step 7 shows `memory.high:max`. The
    MemoryQoS gate is on by default in 1.37, but `memoryThrottlingFactor` is
    unset (`"memoryThrottlingFactor":null` in step 1), so the kubelet sets
    nothing. With the factor at 0.5, a Burstable container gets
    `request + factor * (limit - request)`. That is `32Mi + 0.5 * 32Mi`,
    which is 48Mi, or 50331648 bytes. Step 7c shows `memory.high:50331648` for
    `memfill-qos`, and `memory.low:33554432` because
    `memoryReservationPolicy` is `TieredReservation`.

    </details>

6. **Security: which kubelet subresources should a metrics scraper get, and
   why not `nodes/proxy`?**
    <details><summary>Show answer</summary>

    The scraper gets `nodes/metrics` and `nodes/stats`. In step 6d a token
    with only those two read `/metrics/cadvisor` and `/stats/summary` with
    HTTP 200, and `/configz` and `/pods` were refused with HTTP 403. Most
    other paths, such as exec, map to `nodes/proxy`, and a `get` on it is not
    read-only, so a scraper holding it could run commands in any container on
    the node. The path table is in [05.06][ch0506] ([kubelet authentication and
    authorization][kubelet-authz]).

    </details>

7. **When would you leave the CPU limit off, and what do you watch
   instead?**
    <details><summary>Show answer</summary>

    For a trusted, latency-sensitive service whose request is honest, on a
    node with headroom. Step 5 shows what a tight limit costs: `web-limited`
    at 142 ms against 41 ms. Step 6 shows the request deciding who waits once
    the node is full. Without a limit the throttled ratio reads zero and
    cannot warn you, so watch the container's CPU pressure
    (`container_pressure_cpu_waiting_seconds_total`) and the node's spare
    CPU. Keep the `CPUThrottlingHigh` alert for Pods that carry a limit. Its
    runbook says not to raise a limit unless the application behaves
    erratically ([runbook][runbook]).

    </details>

8. **A Go 1.25 service has a 1 CPU limit on a 16 CPU node, and it reports
   GOMAXPROCS 2. Why not 1, and what still throttles it?**
    <details><summary>Show answer</summary>

    The default rounds the limit up, and it has a floor of 2 unless the machine
    has fewer than 2 CPUs ([runtime package][goruntime]). A 1 CPU limit gives 2,
    as the Go 1.25 Pod in step 5d shows. Two threads that stay busy can use 2
    CPUs of quota against a budget of 1: that Pod was throttled in 80 of 80
    periods, with a heartbeat p99 of 61.5 ms. Set GOMAXPROCS to 1 from the
    downward API, which the third Pod in step 5d did (14 of 80 periods
    throttled, p99 39.3 ms), or raise the limit to the burst. Do not compare
    the medians: they were 19.2 and 19.1 ms, because the heartbeat also waits
    behind busy goroutines in the Go scheduler, and that wait is not throttling.

    </details>

9. **A Go service has 40 MiB of live data and a 64 MiB limit. With no
   GOMEMLIMIT it is OOMKilled. With GOMEMLIMIT at 52MiB it survives. What does
   the 52MiB cost, and why not 64MiB?**
    <details><summary>Show answer</summary>

    The cost is CPU for garbage collection. The step 7e Pod ran 293 GC cycles
    in 6 seconds, against 32 for the roomy Pod with a 128 MiB limit and no
    GOMEMLIMIT. GOMEMLIMIT is soft, and it counts only the memory that the Go
    runtime manages, while the cgroup limit applies to everything the cgroup
    holds. A GOMEMLIMIT equal to the cgroup limit would leave no room for the
    difference, which is why the GC guide advises headroom ([GC
    guide][gcguide]). The lab tried only 52MiB, so it does not show where the
    safe line is.

    </details>

## Further reading

- The kernel's cgroup v2 guide, for `cpu.max`, `cpu.weight`, `memory.high` and
  the pressure files: [cgroup v2][kcg].
- The kernel's CFS bandwidth control, for the period, the quota and the
  slice: [sched-bwc][bwc].
- The kernel's pressure stall information, for `some` and `full`: [PSI][psi].
- Kubernetes on cgroups, for the cgroup v2 requirements: [cgroups][arch].
- Pod Quality of Service classes, for Memory QoS and the `memory.high`
  formula: [Pod QoS][qos].
- Swap memory management, for `memory.swap.max` and the swap behaviours:
  [swap][swap].
- The kubelet configuration reference, for `cpuCFSQuota`, `failSwapOn`,
  `memoryThrottlingFactor` and `memoryReservationPolicy`: [kubelet
  configuration][kcfg].
- Kubelet authentication and authorization, for the mapping from kubelet
  paths to `nodes/*` subresources: [kubelet authn and authz][kubelet-authz].
- Feature gates, for `KubeletPSI`, `MemoryQoS` and
  `KubeletFineGrainedAuthz`: [feature gates][fg].
- Blog, "Beyond CPU Utilization: Using PSI to Diagnose Kubernetes Resource
  Contention" (2026-12-01): [PSI post][psi-post].
- Blog, the cgroups v2 shift (2026-10-06): [cgroups v2 shift][shift].
- Blog, the cgroup v1 to v2 CPU conversion formula (2026-01-30):
  [conversion][conversion].
- kubernetes-mixin, the `CPUThrottlingHigh` alert and its thresholds:
  [alerts][mixin] and [config][mixcfg].
- The `CPUThrottlingHigh` runbook: [runbook][runbook].
- The Go 1.25 release notes, for the container-aware GOMAXPROCS and its
  periodic update: [Go 1.25 release notes][go125].
- The `runtime` package, for the GOMAXPROCS default, its floor of 2 and
  `runtime.SetDefaultGOMAXPROCS`: [runtime][goruntime].
- The GODEBUG history, for the defaults that a `go` line selects:
  [GODEBUG][godebug].
- The Go GC guide, for the memory limit, its headroom and the GC CPU cap:
  [GC guide][gcguide].
- The Kubernetes downward API, for `resourceFieldRef` on `limits.cpu` and
  `limits.memory`: [downward API][downward].

[fg]: https://kubernetes.io/docs/reference/command-line-tools-reference/feature-gates/
[qos]: https://kubernetes.io/docs/concepts/workloads/pods/pod-qos/
[kcfg]: https://kubernetes.io/docs/reference/config-api/kubelet-config.v1beta1/
[swap]: https://kubernetes.io/docs/concepts/cluster-administration/swap-memory-management/
[kcg]: https://docs.kernel.org/admin-guide/cgroup-v2.html
[bwc]: https://docs.kernel.org/scheduler/sched-bwc.html
[psi]: https://docs.kernel.org/accounting/psi.html
[arch]: https://kubernetes.io/docs/concepts/architecture/cgroups/
[blog]: https://kubernetes.io/blog/2026/10/06/kubernetes-cgroups-v2-shift/
[shift]: https://kubernetes.io/blog/2026/10/06/kubernetes-cgroups-v2-shift/
[conversion]: https://kubernetes.io/blog/2026/01/30/new-cgroup-v1-to-v2-cpu-conversion-formula/
[cgconv]: https://kubernetes.io/blog/2026/01/30/new-cgroup-v1-to-v2-cpu-conversion-formula/
[gates]: https://kubernetes.io/docs/reference/command-line-tools-reference/feature-gates/
[psi-post]: https://kubernetes.io/blog/2026/12/01/using-psi-to-diagnose-kubernetes-resource-contention/
[kubelet-authz]: https://kubernetes.io/docs/reference/access-authn-authz/kubelet-authn-authz/
[mixin]: https://github.com/kubernetes-monitoring/kubernetes-mixin/blob/master/alerts/resource_alerts.libsonnet
[mixcfg]: https://github.com/kubernetes-monitoring/kubernetes-mixin/blob/master/config.libsonnet
[runbook]: https://runbooks.prometheus-operator.dev/runbooks/kubernetes/cputhrottlinghigh/
[ch0103]: ../01-core-workloads/03-resources-and-qos.md
[ch0606]: ../06-production-readiness/06-capacity-and-cost.md
[ch0506]: ../05-security/06-control-plane-and-node-hardening.md#4-fine-grained-kubelet-authorization
[script]: ../examples/security-lab/labs/19-02.sh
[transcript]: ../examples/security-lab/evidence/19-02.txt
[run]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/48895420469
[pss]: https://kubernetes.io/docs/concepts/security/pod-security-standards/
[resources]: https://kubernetes.io/docs/concepts/configuration/manage-resources-containers/
[cpupol]: https://kubernetes.io/docs/tasks/administer-cluster/cpu-management-policies/
[go125]: https://go.dev/doc/go1.25
[go126]: https://go.dev/doc/go1.26
[goruntime]: https://pkg.go.dev/runtime
[goproc]: https://github.com/golang/go/blob/go1.27.5/src/runtime/proc.go
[automaxprocs]: https://github.com/uber-go/automaxprocs
[automemlimit]: https://github.com/KimMachineGun/automemlimit
[godebug]: https://go.dev/doc/godebug
[gcguide]: https://go.dev/doc/gc-guide
[downward]: https://kubernetes.io/docs/concepts/workloads/pods/downward-api/
[script2]: ../examples/security-lab/labs/19-02-goruntime.sh
[run1]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/50837960348
[run2]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/50838684017
