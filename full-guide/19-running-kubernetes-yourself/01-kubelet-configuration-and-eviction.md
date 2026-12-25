# Kubelet configuration, eviction and node resource managers

> The kubelet decides how much of a node the scheduler may use, what it keeps
> back for itself, and which Pods it removes when memory, disk or PIDs run
> short. Those settings live in a file on every node, and most of them never
> reach the scheduler. This chapter reads that file, reserves room for the
> node, and makes each way a Pod can die leave its own evidence.

**Estimated time:** ~55 min read · ~30 min hands-on (the recorded run took
about 9 minutes)

**Tier:** A (kind on a machine you own; the lab creates its own cluster and
deletes it). Run it only against clusters and machines you own.

**Prerequisites:**

- [Part 00 ch.05](../00-foundations/05-node-components.md): the kubelet and
  its place on a node
- [Part 01 ch.03](../01-core-workloads/03-resources-and-qos.md): requests,
  limits and QoS classes
- [Part 04 ch.01](../04-scheduling/01-scheduler-and-nodes.md): how the
  scheduler reads a node's capacity
- [Part 04 ch.03](../04-scheduling/03-priority-and-preemption.md): priority,
  which also sets the order of eviction
- [Part 00 ch.07](../00-foundations/07-local-cluster-setup.md): a local cluster
  to run the lab on

**You'll know after this:**

- read the effective kubelet configuration of a node, including its drop-in
  files, and say which layer set each value
- tell an OOMKilled container, an Evicted Pod and a node-level OOM kill apart
  by the evidence each one leaves
- compute a node's Allocatable from its Capacity and the reserved values
- say why a memory limit does not change what the scheduler counts
- name the controls that keep a drop-in directory from becoming control of
  the node

<!-- tags: kubelet, kubeletconfiguration, node, eviction, oom, allocatable, pod-overhead, runtimeclass, ephemeral-storage, cpu-manager, hugepages, pod-resources -->

## Why this exists

Most node trouble starts with a Pod that stopped and a status that did not say
why. Three different events can end a Pod's memory use, and people mix them
up. An OOMKilled container hit its own memory limit. An Evicted Pod was removed
by the kubelet because the node ran short. A node OOM is the kernel's global
killer choosing a process, and that process can sit outside every Pod.

The second confusion is between Capacity and Allocatable. Capacity is what the
machine reports. Allocatable is what the scheduler may hand out. The gap is
what the node keeps for the kubelet, the system daemons and the eviction
threshold. A node that looks full to the scheduler may have little real memory
left, and a node that looks empty may have less than it seems.

The third is the limit. The scheduler places a Pod by its requests. A memory
limit is enforced later, by the kernel, when the container uses the memory.
A Pod with a large limit and a small request is placed by the small request.
When it grows toward the limit, the node may have no spare memory left.

Earlier chapters touch the kubelet file in small ways. Chapter
[06.04](../06-production-readiness/04-autoscaling.md) and the lab script
`labs/09-01.sh` each append `serverTLSBootstrap: true` to it and restart the
kubelet. Chapters
[00.05](../00-foundations/05-node-components.md) and
[05.06](../05-security/06-control-plane-and-node-hardening.md) only read it.
None of them explains the file as a whole. This chapter does.

The three deaths are diagnosed in [08.03, section 7][c0803-7].
There each death is diagnosed from a failure that already happened. Here each
one is induced on purpose. The requests and limits themselves are taught in
[01.03](../01-core-workloads/03-resources-and-qos.md). This chapter repeats its
OOM lab only as the first column of the side-by-side in step 7.

## Mental model

The kubelet's effective configuration is layered. Each layer overrides the one
below it:

1. Feature gates on the command line, the lowest layer.
2. The kubelet configuration file. On a kubeadm node that is
   `/var/lib/kubelet/config.yaml`.
3. Drop-in files in the `--config-dir` directory, applied in alphanumeric order
   of their file names. A name must end in `.conf`. Each file carries
   `apiVersion` and `kind`, and may be partial. Validation runs on the merged
   result.
4. Command-line arguments, except feature gates. These win over everything.

The merge is field by field for scalars and structs, whole for lists, and key
by key for maps. A list in a drop-in replaces the list in the file. The kubelet
reports the configuration it runs with at `/api/v1/nodes/<node>/proxy/configz`,
as a JSON object under the `kubeletconfig` key. Read that, not the file on
disk, to learn what a node is actually doing.

Memory is defended in three lines. A different actor runs each one, at a
different speed:

1. The kernel, at a container's cgroup memory limit. Only that container is
   killed. It restarts according to its `restartPolicy`.
2. The kubelet, at a node threshold such as `memory.available<100Mi`. The
   kubelet polls for this, unless `kernelMemcgNotification` makes it use the
   kernel's notification instead. It then ranks Pods and evicts some. An
   evicted Pod is not restarted. Its phase is set to Failed.
3. The kernel's global OOM killer, when the first two have not reclaimed memory
   in time. It chooses by `oom_score_adj`: -997 for Guaranteed Pods, 1000 for
   BestEffort, and for Burstable Pods this value:

   ```text
   min(max(2, 1000 - 1000 x memoryRequestBytes /
       machineMemoryCapacityBytes), 999)
   ```

The kubelet picks eviction victims by three things in turn: whether usage is
over the request, then priority, then how far over. BestEffort and Burstable
Pods over their requests go first, by priority and then by how far over.
Guaranteed Pods and Burstable Pods within their requests go last, by priority.
The kubelet does not order by QoS class.

The ledger for a node's memory is short:

```text
Allocatable = Capacity - kube-reserved - system-reserved - hard threshold
```

For memory, pre-allocated hugepages are subtracted as well. Capacity for memory
is `MemTotal` from `/proc/meminfo`, so a kernel update or a reboot can change
it. The scheduler reads Allocatable, and that is the number to check.

Two defaults catch people out. The Linux hard thresholds are
`memory.available<100Mi`, `nodefs.available<10%`, `imagefs.available<15%`,
`nodefs.inodesFree<5%` and `imagefs.inodesFree<5%`. In the main config file,
setting any one hard threshold zeroes the others, unless
`mergeDefaultEvictionSettings` is true there. A drop-in merges key by key
instead (see the drop-in section). Soft thresholds need
`evictionSoftGracePeriod`, or the kubelet fails at startup.

CPU and devices have their own managers, and the kubelet's pod-resources socket
reports what they gave to each Pod. Both are covered below where they bear on
a threat.

Throttling, cgroups v2 and pressure stall information are the subject of
chapter [19.02](02-cgroups-throttling-and-pressure.md). The Pod start path and
node debugging are in [19.03](03-pod-start-path-and-node-debugging.md). Node
maintenance and failure are in [19.04](04-node-maintenance-and-failure.md).

## Threats and controls

Each row is a way a node's resources stop being what the spec says.

| Threat | Control | Where it goes deeper |
|---|---|---|
| A Pod with no memory limit starves its neighbours | Request and limit every workload. The no-limit hogs in this lab are deliberate; they show what the kubelet does with an unbounded Pod | [01.03](../01-core-workloads/03-resources-and-qos.md) |
| Node daemons starve when Pods fill the node | `kubeReserved`, `systemReserved` and `reservedSystemCPUs` keep room for the kubelet, runtime and system daemons | [Reserve compute resources](https://kubernetes.io/docs/tasks/administer-cluster/reserve-compute-resources/) |
| Kubelet polling lets a fast allocator reach the kernel OOM killer | Use `kernelMemcgNotification`, and reserve room with `kubeReserved` and `systemReserved` | [Node-pressure eviction](https://kubernetes.io/docs/concepts/scheduling-eviction/node-pressure-eviction/) |
| A writable drop-in directory is control of the node | Keep the directory root-writable only. This is this chapter's recommendation, extending to the directory the file-permission checks that [05.06](../05-security/06-control-plane-and-node-hardening.md) shows for the config file (CIS 4.1.9). The lab does not show the directory's permissions. Only names ending in `.conf` are merged, so a stale copy that keeps that ending is live | [kubelet `server.go` at v1.37.0][srv], [05.06](../05-security/06-control-plane-and-node-hardening.md) |
| A sandboxed runtime uses memory the scheduler never counted | Declare `overhead` on the RuntimeClass. Its admission controller copies it to the Pod, and the scheduler adds it | [05.05](../05-security/05-kernel-isolation.md), [12.10](../12-kubernetes-for-machine-learning/10-securing-agents-and-mcp-servers.md) |
| An emptyDir, log or writable layer fills the disk | Set `ephemeral-storage` requests and limits, and `sizeLimit` on each emptyDir | [03.03, step 5](../03-config-and-storage/03-volumes.md#5-size-caps-eviction-on-disk-enospc-in-memory) |
| The pod-resources socket reveals CPU and device ownership | Mount the `pod-resources` directory into one component only, and review each mount the way 12.02 does for the DCGM exporter | [12.02](../12-kubernetes-for-machine-learning/02-gpus-and-accelerators.md) |
| Eviction ignores PDBs, and a soft eviction caps the Pod's grace period at `evictionMaxPodGracePeriod` | Set thresholds and reserves so eviction is rare. A hard eviction gives 0s | [Node-pressure eviction](https://kubernetes.io/docs/concepts/scheduling-eviction/node-pressure-eviction/) |

The socket row needs one more fact. The pod-resources `List` call returns the
CPU ids held exclusively, devices, memory and hugepages for each Pod, so anyone
who can read the socket can map the node's hardware to its tenants.

## Diagrams

### Where a Pod's memory is counted (Mermaid)

```mermaid
flowchart LR
  spec["Pod spec: requests, limits, overhead"] -->|"requests and overhead"| sched["Scheduler sums them against Allocatable"]
  spec -->|"memory limit"| cg["Container cgroup"]
  cg -->|"usage over the limit"| oomk["Container OOMKilled, restarted per restartPolicy"]
  pressure["Node memory falls below a threshold"] -->|"kubelet polls"| ev["Pod Evicted, phase Failed"]
  pressure -->|"kubelet too slow"| kern["Kernel global OOM killer, by oom_score_adj"]
```

The scheduler never reads the limit. It sums requests plus overhead against
Allocatable. The kubelet sizes the Pod's cgroup from the containers' limits plus
the RuntimeClass overhead, and the kernel enforces that cgroup on whatever the
containers use.

### Three ways to die (ASCII)

```text
  Death 1: OOMKilled       Death 2: Evicted          Death 3: node OOM
  -----------------------  ------------------------  -----------------------
  Trigger  container hits  node memory under a       kernel finds no memory
           its own limit    kubelet threshold         left in time
  Killer   kernel, cgroup  kubelet                   kernel, global
  Scope    one container   the whole Pod             any process
  Result   restarted per   not restarted, phase      depends on the victim
           restartPolicy    Failed
  Evidence container status Pod status reason and    kernel log line:
           reason OOMKilled node condition           oom_memcg or global_oom;
                                                     the Pod status can read
                                                     OOMKilled too
```

Read the rows top to bottom and each death leaves a different trail. The status
OOMKilled alone does not say which one you have, because a container at its
limit and a node-level OOM both leave it. Read the kernel's kill line. An
`oom_memcg` that names a Pod's slice means a container hit its own limit.
An `oom_memcg` that names an ancestor of the Pod slices, or `global_oom` in
its place, means the node ran out. If the status says Evicted, the kubelet
acted, and the node's conditions and events say why.

## Configuring the kubelet

The kubelet is the node's own controller. Its behaviour comes from one
effective configuration, built from a config file, optional drop-in files
and command-line flags. This section shows how those pieces combine, how to
read the merged result back from the API, and how the result sets the
Allocatable that the scheduler works from. Commands and captured output come
in the hands-on sections, so none appear here.

### The file, the flags and the drop-in directory

Four sources set the kubelet's values. Each one overrides the ones before
it. From lowest to highest precedence:

- feature gates on the command line
- the kubelet config file, `/var/lib/kubelet/config.yaml` on a kubeadm node
- drop-in files, read in the sort order of their file names
- other command-line arguments, except feature gates

So a flag beats a drop-in, and a drop-in beats the config file. Between two
drop-ins, the one that sorts later wins. The [kubelet config file page][x1] sets
out the full order.

The drop-in directory is off unless you ask for it. The kubelet reads it only
when `--config-dir` gives it a path. The page's example path is
`/etc/kubernetes/kubelet.conf.d`. Each file in that directory follows four
rules:

- The file name ends in `.conf`.
- The file carries `apiVersion` and `kind`. It is a KubeletConfiguration
  document, but it may set only some of the fields.
- Files are read in alphanumeric order of their file names.
- Validation runs on the final merged result, not on each file alone.

The fields of a drop-in that sets one eviction threshold to its Linux default
look like this. The file also starts with the two header lines every drop-in
needs: `apiVersion: kubelet.config.k8s.io/v1beta1` and
`kind: KubeletConfiguration`. The fragment leaves them out, because it is a
part of a file that the kubelet reads, not a manifest for `kubectl`:

```text
evictionHard:
  memory.available: "100Mi"
```

Saved as `/etc/kubernetes/kubelet.conf.d/20-eviction.conf` on a node that sets
no eviction values elsewhere, this file changes nothing, because `100Mi` is
already the default. It shows the shape: one eviction key, merged into the map
that the main file and its defaults hold. Do not put
`mergeDefaultEvictionSettings` in a drop-in, for the reason given below. Step 4
of the lab shows complete drop-in files, header lines included.

The drop-in directory went GA in Kubernetes v1.35. It was alpha in v1.28 and
beta in v1.30. The [GA blog post][x2] has the release notes, and [KEP-3983][x3]
has the design. The same post warns that backup or temporary files left in the
drop-in directory can still be read by the kubelet. The v1.37.0 source is
narrower. In `mergeKubeletConfigurations` ([`cmd/kubelet/app/server.go`][srv])
the kubelet walks the directory and its subdirectories, merges each file whose
name ends in `.conf`, and skips every other name with a log line at verbosity
4. An editor backup such as `.bak`, `.swp` or `~` is skipped. A stale copy
that still ends in `.conf`, such as `10-eviction-old.conf`, is merged, and it
sorts in among the live files. Keep copies out of the directory. This is a
reading of the source, and it was not run (see Cited, not run).

The lab cluster runs kind v0.33.0, and kind writes its own kubelet settings for
each node. The worker's config sets `cgroupRoot` to `/kubelet`, the systemd
cgroup driver, `failSwapOn: false` and `imageGCHighThresholdPercent: 100`. It
sets `evictionHard` to `0%` for `nodefs.available`, `nodefs.inodesFree` and
`imagefs.available`, and it sets no memory threshold. The source is the [kind
v0.33.0 kubeadm config][kindcfg].

Those are kind's values, and they differ from the kubelet's own defaults. The
reference default for `imageGCHighThresholdPercent` is 85. The Linux eviction
defaults are `memory.available<100Mi`, `nodefs.available<10%`,
`imagefs.available<15%`, `nodefs.inodesFree<5%` and `imagefs.inodesFree<5%`, as
listed on the [node pressure page][r1].

In the main kubelet config file, setting any one `evictionHard` key zeroes the
thresholds you did not set, unless `mergeDefaultEvictionSettings` is `true` in
that file, as the [node pressure page][r1] says. A drop-in works differently.
In the v1.37.0 source, `loadConfigFile` ([`server.go`][srv]) fills
`evictionHard` with the defaults, or merges them in when the flag is true, for
the main file only, and the drop-ins are merged afterwards. A drop-in's
`evictionHard` therefore merges key by key into whatever the file and its
defaults hold. On a node whose file sets no `evictionHard`, a drop-in with one
key keeps the other four defaults, and the merge flag inside a drop-in adds
nothing. Put the flag in the main file. The lab shows only the case where
kind's file sets three keys and a drop-in adds a fourth (step 4). The source
reading was not run (see Cited, not run).

The change in [06.04](../06-production-readiness/04-autoscaling.md) appended one
line to `config.yaml`. The [kubeadm reconfigure page][x4] says that
`kubeadm upgrade` overwrites `/var/lib/kubelet/config.yaml`. It does not mention
drop-in files. This chapter does not claim that a drop-in survives an upgrade.
After an upgrade, read `configz` to see what the node runs.

### configz: the merged result

The API server proxies a request to the kubelet on the node. The path is
`/api/v1/nodes/<node>/proxy/configz`. The response is a JSON object with a
`kubeletconfig` key, and that key holds the configuration the kubelet is
running. The [kubelet config file page][x1] documents the endpoint.

The files show what someone wrote. The configz output shows what the kubelet
uses after the merge and validation. When the two disagree, configz is the
answer. Read it after every change, and do not trust a file you have not
seen merged.

The merge follows fixed rules, set out on the [merge page][r17]:

- Scalars and structs are overridden field by field.
- Lists are replaced whole. A later list does not add to an earlier one.
- Maps merge key by key, except `map[string][]string`, which is replaced
  whole for each key.

Take a `clusterDNS` list of two addresses in the config file. A drop-in that
sets `clusterDNS` to a different list replaces the whole list. The result
holds the drop-in's list, and the two lists are not joined. This case is
cited from the merge page. It was not run in the lab.

### Capacity, Allocatable and reserved resources

Capacity is what the node reports it has. Allocatable is what the scheduler may
hand out to Pods. The [reserve compute resources page][r16] gives the formula:

```text
Allocatable = Capacity - kubeReserved - systemReserved - evictionHard
```

For memory, pre-allocated hugepages come off as well. Memory Capacity is
`MemTotal` from `/proc/meminfo`, so a kernel update or a reboot can change it.

The settings that feed the formula are these:

- `kubeReserved` covers the Kubernetes system daemons, such as the kubelet and
  the container runtime. `systemReserved` covers the operating system's
  daemons.
- `enforceNodeAllocatable` defaults to `["pods"]`. A node-level reservation is
  enforced only when its name is added to that list.
- `kubeReservedCgroup` and `systemReservedCgroup` must already exist. If they
  do not, the kubelet does not start.
- `reservedSystemCPUs` cannot be combined with those cgroups. Its CPU count
  replaces the CPU values of both `kubeReserved` and `systemReserved`.

The scheduler works from Allocatable, so a change to a reserved value shows up
in what the scheduler can place. Chapter
[04.01](../04-scheduling/01-scheduler-and-nodes.md) covers that use of
Allocatable. This chapter does not repeat its lab. Read the node's Allocatable
after each change, as the last step of the procedure below.

### Pod overhead and RuntimeClass

Pod overhead is resource use that a runtime adds to each Pod on top of what the
containers ask for. It is stable since Kubernetes v1.24, as the [pod overhead
page][x5] explains. RuntimeClass is stable since v1.20. Its `handler` field
names a CRI handler that is configured on the node. The [RuntimeClass page][x6]
has the details.

Overhead moves through four parts of the cluster:

- The RuntimeClass admission controller writes `spec.overhead` from the
  `overhead.podFixed` of the class. It rejects a Pod that sets `spec.overhead`
  itself.
- The scheduler adds the overhead to the Pod's summed requests when it places
  the Pod.
- The kubelet includes the overhead when it sizes the Pod cgroup, and when it
  ranks Pods for eviction.
- ResourceQuota counts the overhead against the namespace.

The reason for the field is that a sandboxed runtime uses memory that the
container limits do not show. gVisor is the usual example. The [05.05
kernel isolation chapter](../05-security/05-kernel-isolation.md) covers the
isolation models, and [12.10][c1210] covers gVisor for agent workloads.

### Rolling a change across nodes

Change one node at a time. Do not start the next node until the first one
passes these steps:

1. Edit the drop-in file or the config file on that node.
2. Restart the kubelet. The kubeadm reconfigure page says a restart is
   required.
3. Read the `configz` output for that node and confirm the value you set is
   there.
4. Read the node's Allocatable and confirm that it moved the way the formula
   says it should.

The CPU manager is different, and it needs a drain first. A change of policy
means draining the node, stopping the kubelet, deleting the
`/var/lib/kubelet/cpu_manager_state` file, editing the config, and starting
the kubelet again. The kubelet keeps the policy it last ran in a checkpoint.
If the configured policy differs from that checkpoint, the kubelet fails to
start, and it keeps restarting. The CPU manager section later in this chapter
covers the policy and its options.

Drain, graceful node shutdown and node replacement are node maintenance. That
topic is chapter [19.04](04-node-maintenance-and-failure.md), node maintenance
and failure, and this chapter does not cover it. The four steps
above are enough for any change that does not touch the CPU manager.

## Eviction, OOM and storage

The kubelet has two ways to protect a node that runs short. It evicts Pods
when a signal crosses a threshold you set. When memory runs out faster than
the kubelet can react, the kernel's OOM killer acts instead. Each one ends a
container in a different way and leaves different evidence. Steps 6 to 9
of the lab run each case on a kind worker. This
section gives the rules. The lab output shows what they look like.

### Signals and thresholds

The kubelet measures a set of signals and compares each one with a
threshold. A signal is a measurement. A threshold is the limit on it. The
signals are:

- `memory.available`, which is capacity minus the working set. The kubelet
  reads the working set from cgroupfs and leaves out inactive_file.
- `nodefs.available` and `nodefs.inodesFree`, for the node filesystem.
- `imagefs.available` and `imagefs.inodesFree`, for the image filesystem.
- `containerfs.available` and `containerfs.inodesFree`, the same pair for
  the container filesystem.
- `pid.available`, the number of process IDs the node can still allocate.

On Linux the hard thresholds default to these values:

- `memory.available<100Mi`
- `nodefs.available<10%`
- `imagefs.available<15%`
- `nodefs.inodesFree<5%`
- `imagefs.inodesFree<5%`

In the main config file, setting any one hard threshold yourself zeroes the
others, unless `mergeDefaultEvictionSettings` is true there. Check this before
you set a single value and find the rest have gone. A drop-in does not do
this: it merges key by key into what the file and its defaults hold, as the
drop-in section above explains. The full list is on the [node-pressure
eviction page][npe].

The kind worker in the lab does not run on these defaults. kind writes its
own `evictionHard` values for the worker, from its
[kubeadm config source][kindcfg], and the lab's drop-in files change them
again in the steps that test them.

[npe]: https://kubernetes.io/docs/concepts/scheduling-eviction/node-pressure-eviction/
[kindcfg]: https://github.com/kubernetes-sigs/kind/blob/v0.33.0/pkg/cluster/internal/kubeadm/config.go

### Soft, hard, grace periods and minimum reclaim

A hard threshold evicts as soon as the signal is past it. A soft threshold
gives the signal a grace period first. The kubelet evicts only if the
signal stays past the threshold for the whole of that period.

- A soft threshold needs `evictionSoftGracePeriod` next to `evictionSoft`.
  Without the grace period the kubelet fails at startup.
- A Pod evicted under a soft threshold gets the lesser of its own
  termination grace period and `evictionMaxPodGracePeriod`.
- A hard threshold uses a grace period of 0s, so the Pod is killed with no
  grace period.
- `evictionMinimumReclaim` is the least the kubelet tries to free each time
  it acts. Its default is 0.
- `evictionPressureTransitionPeriod` is how long the kubelet waits before it
  leaves a pressure condition once the signal recovers. Its default is 5m.
- The kubelet evaluates thresholds on each `housekeeping-interval`, which
  defaults to 10s.
- Eviction does not respect PodDisruptionBudgets. A PDB does not stop a
  node pressure eviction, so do not count on one for that.

The field reference for all of these is the
[KubeletConfiguration v1beta1 page][kcfgref].

[kcfgref]: https://kubernetes.io/docs/reference/config-api/kubelet-config.v1beta1/

### Conditions, taints and the victim order

The kubelet reports three node conditions. `MemoryPressure` follows
`memory.available`. `DiskPressure` follows the filesystem signals.
`PIDPressure` follows `pid.available`. Each condition puts a taint on the
node:

- `node.kubernetes.io/memory-pressure`
- `node.kubernetes.io/disk-pressure`
- `node.kubernetes.io/pid-pressure`

A condition reports a met threshold whether or not a grace period is still
running. A soft threshold therefore shows as a condition before any Pod is
evicted. The kubelet updates these conditions on `nodeStatusUpdateFrequency`,
which defaults to 10s. In the lab the memory-pressure and disk-pressure taints
both had the effect `NoSchedule`.

A Pod that tolerates one of these taints can still be placed on the node
while it is under pressure. Leave such a toleration out of a workload unless
you have a reason for it, and write the reason down.

The kubelet ranks Pods by whether their usage is above their requests, then
by priority, then by how far usage sits above the request, and it does not
use QoS class to rank them. For priority from the scheduler's side, see
[04.03][c0403]. For requests and QoS, see the "How it works" section of
[01.03][c0103].

Critical Pods are not evicted. In steps 8 and 9 the kubelet log records
`cannot evict a critical pod` for the kube-system Pods on the worker.

[c0403]: ../04-scheduling/03-priority-and-preemption.md
[c0103]: ../01-core-workloads/03-resources-and-qos.md

### Three ways to die

A container that dies of memory can look the same in `kubectl get pod`,
because two of the three cases report `OOMKilled`. Who acts, when, and
what it leaves behind tell them apart.

| Death | Who acts, and when | Evidence |
|---|---|---|
| OOMKilled at a limit | The kernel, at once | Exit 137, reason OOMKilled |
| Evicted | The kubelet, on its poll | Phase Failed, reason Evicted |
| Kernel OOM, no limit | The kernel, at once | OOMKilled 137 on the Pod, and `oom_memcg` names an ancestor of the Pod slices, or the line says `global_oom` |

**OOMKilled at a limit.** The container passed its own memory limit, and
the kernel killed it inside its own cgroup. The kubelet does not decide
this. The container restarts according to the Pod's `restartPolicy`. The
baseline asks for a memory limit on every container, so a leak ends in one
container at its own limit and not in a node-wide kill. The baseline is in
[01.01][c0101]. Step 7 reads the reason and exit code of this case.

**Evicted.** The kubelet ends the Pod. Its phase becomes `Failed` with reason
`Evicted`. The status carries a message, and the kubelet records an event. An
evicted Pod is not restarted. Steps 6 and 8 read the status and the event.

**Kernel OOM outside any container limit.** The node runs out of memory before
the kubelet reclaims any, and the kernel's OOM killer picks a victim. Nothing
in the Pod's spec set a limit for that kill. The Pod still shows `OOMKilled`
with exit code 137. The kubelet raises a `SystemOOM` event when the OOM is not
scoped to any cgroup. The kernel's `oom_memcg` field is then `/`, or the line
says `global_oom`. The parser stores `oom_memcg` in `VictimContainerName`, and
the kubelet checks that field against `/`. The source is the [OOM watcher at
v1.37.0][oomw]. In the lab's run of this case the victim was a BestEffort Pod
with no limits. The event search for `SystemOOM` returned nothing, which fits
the source: `oom_memcg` was the node container's scope, so the OOM was scoped
to a cgroup. A real global OOM would raise the event even when the victim was
a container process. The evidence was in dmesg, where `oom_memcg` names the node container's cgroup, an ancestor
of every Pod slice. The kernel prints `oom_memcg=` only for a cgroup-scoped
OOM. A true global OOM prints `global_oom` in its place, and `task_memcg=`
follows either one (`mem_cgroup_print_oom_context` in the [Linux
source][kmc]). This lab reaches only the ancestor-scope form, because it
limits the node container to 900 MiB. The node's `memory.events` counted the
kill but does not tell the cases apart. Its fields are hierarchical, as the
[cgroup v2 documentation][kcg] says, so a kill at a container's limit raises
the node's `oom_kill` too. The recording shows it at 2 before `oom-node` ran.
`memory.events.local` counts only a cgroup's own events, and the lab did not
read it.

The kernel also weighs each process by `oom_score_adj`. The kubelet sets it
from the Pod's QoS class. Guaranteed is -997, BestEffort is 1000, and
Burstable is `min(max(2, 1000 - 1000 x request / machine memory), 999)`,
with the request and the machine's memory capacity both in bytes. A
Burstable Pod's value falls as its memory request grows against the
machine's memory capacity. How QoS classes are set is in
[01.03][c0103]. For reading these deaths on a live cluster, see the
troubleshooting playbook in [08.03][c0803].

[c0101]: ../01-core-workloads/01-pods.md#baseline
[oomw]: https://github.com/kubernetes/kubernetes/blob/v1.37.0/pkg/kubelet/oom/oom_watcher_linux.go
[c0803]: ../08-day-2-operations/03-troubleshooting-playbook.md

### Ephemeral storage and image garbage collection

Files a container writes to the node's disk count as ephemeral storage. Set
`ephemeral-storage` in both `requests` and `limits` on each container. The
kubelet enforces these when `localStorageCapacityIsolation` is on, which is
the default. An `emptyDir` can carry its own cap with `sizeLimit`. This
fragment sets only the storage fields, and it shows both limits in one place.
The lab used one Pod for each, with the values shown here:

```yaml
spec:
  containers:
    - name: app
      resources:
        limits:
          ephemeral-storage: 40Mi
      volumeMounts:
        - name: tmp
          mountPath: /tmp
  volumes:
    - name: tmp
      emptyDir:
        sizeLimit: 30Mi
```

Requests sit in the same `resources` block as limits. A manifest you apply
is complete and carries the whole baseline from [01.01][c0101], not only the
storage fields.

When a Pod breaks one of the two limits, the kubelet evicts it and the
status message names the limit. The lab produced two forms. An `emptyDir`
past its `sizeLimit` reads `Usage of EmptyDir volume "tmp" exceeds the
limit "30Mi".` A container past its limit reads `Pod ephemeral local
storage usage exceeds the total limit of containers 40Mi.` A node-wide
eviction for ephemeral storage reads differently. Its message starts
`The node was low on resource: ephemeral-storage.`

Image garbage collection runs on a loop of its own. The image loop runs
every five minutes and the container loop every minute. Once disk usage
passes `imageGCHighThresholdPercent`, which defaults to 85, the kubelet
deletes unused images, oldest-last-used first, until usage falls to
`imageGCLowThresholdPercent`, which defaults to 80. `imageMinimumGCAge`
defaults to 2m. `imageMaximumGCAge` reached stable in v1.35 and is on by
default. The [garbage collection page][gc] has the details, and the
[feature gate page][imgmax] records the gate's history.

Reclaiming comes before eviction. With a dedicated `imagefs`, a met
`imagefs` threshold makes the kubelet delete all unused images. A met
`nodefs` or `containerfs` threshold makes it garbage collect dead Pods and
containers. Pods are evicted only if that does not clear the signal.

Step 9 of the lab shows the order. It sets `imageMinimumGCAge` to 10s and an
`imagefs.available` threshold. The worker went from 13 images to 6. The kubelet
then still found the threshold met. It tried to evict, logged
`cannot evict a critical pod` for the kube-system Pods, and then logged
`unable to evict any pods from the node`. In the four log lines the lab kept,
image deletion comes first and the eviction attempt after it.

Volumes and the `emptyDir` fields are covered in [03.03][c0303]. For the
scaling side of disk and memory on the same nodes, see
[11.09][c1109].

[gc]: https://kubernetes.io/docs/concepts/architecture/garbage-collection/
[imgmax]: https://github.com/kubernetes/website/blob/main/content/en/docs/reference/command-line-tools-reference/feature-gates/ImageMaximumGCAge.md
[c0303]: ../03-config-and-storage/03-volumes.md
[c1109]: ../11-advanced-production-patterns/09-performance-and-scalability.md

### When the kubelet is too slow

The kubelet may not observe memory pressure right away. By default it polls
cAdvisor for memory usage at a regular interval, and it evaluates thresholds
on its `housekeeping-interval`, which defaults to 10s. Memory that rises
faster than that can reach the OOM killer before any threshold has been
seen. The node-pressure page does not give the cAdvisor interval as a
number, so do not treat the 10s threshold evaluation as a promise of how fast
the kubelet reacts.

The documented answer is `kernelMemcgNotification`. It makes the kubelet use
the kernel's memcg notification for memory thresholds instead of polling.
Test it on one node before you roll it out, because it changes how the
kubelet learns of pressure.

The workaround is to reserve memory with `kubeReserved` and
`systemReserved`. The reserve leaves headroom for the node's own processes.
It does not stop a process that allocates fast, so treat it as a workaround
and not as a fix. The reserve rules, including the cgroups that must exist
first, are in the [reserve compute resources page][rcr] and in the
Allocatable section above.

[rcr]: https://kubernetes.io/docs/tasks/administer-cluster/reserve-compute-resources/

## Node resource managers

The kubelet can hand some resources to a Pod in a fixed way instead of
sharing them. The CPU manager pins whole CPUs to a container. The hugepages
pool is set aside on the host and handed out by request. The memory and
Topology managers line up memory, CPUs and devices on the same NUMA node.
This section explains what each one does, the version in which each option
reached its current stage, and what to check before you turn one on. The lab
runs the CPU manager and the pod-resources API in step 10. Hugepages get only
their negative case in step 11. The lab node has one NUMA node, so the
alignment managers are read about, not exercised.

### The static CPU manager

The CPU manager has two policies. `none` is the default and gives every
container the shared pool. `static` gives exclusive CPUs to one kind of
container only: a container in a Guaranteed Pod whose CPU request is a whole
number. Everything else, including BestEffort and Burstable Pods and
fractional Guaranteed containers, keeps running in the shared pool.

The static policy needs a CPU reservation above zero. The reservation can
come from `reservedSystemCPUs`, `kubeReserved` or `systemReserved`. The
reservation lowers the node's Allocatable CPU by the number of reserved CPUs.
Which CPUs stay clear of Pods depends on `strict-cpu-reservation`, described
below.

The CPU manager is stable. The feature gate `CPUManager` reached GA in
Kubernetes v1.26 and has since been removed, so do not pass
`--feature-gates=CPUManager=true`. The static policy takes options that refine
how CPUs are chosen. Each one has its own stage:

- `full-pcpus-only` reached GA in v1.33.
- `strict-cpu-reservation` reached GA in v1.35.
- `prefer-align-cpus-by-uncorecache` reached GA in v1.36.

Other static options are still beta or alpha. They are not covered here, so
check the upstream page before you rely on one.

`strict-cpu-reservation` decides who may use the reserved CPUs. By default
only Guaranteed Pods with whole-CPU requests are kept off them, and Burstable
and BestEffort Pods may run on them. With the option on, no Pod of any QoS
class runs on the reserved CPUs. The lab turns the option on. That is why CPU
0 is absent from `defaultCpuSet` and from the Burstable Pod's cpuset in step
10. Without the option, the shared pool would still include the reserved CPU.
Copy `reservedSystemCPUs` without the option and you get different placement
from the one the lab shows. The lab did not run without it (see Cited, not
run).

Source: the
[CPU management policies][ref1]
page, and the feature gate page for `CPUManager` in the
[kubernetes/website feature gate reference][ref2].

Changing the policy on a node that is already running needs care. The
kubelet stores the policy it last ran with in a checkpoint file,
`/var/lib/kubelet/cpu_manager_state`. The order is:

1. Drain the node, so no Pods are left on it.
2. Stop the kubelet.
3. Delete `/var/lib/kubelet/cpu_manager_state`.
4. Edit the kubelet configuration to the new policy.
5. Start the kubelet.

Skipping the delete step leaves a checkpoint from the old policy in place.
The kubelet then refuses to start, and restarts again and again. The error
reads `configured policy "static" differs from state checkpoint policy
"none"`. The fix is to stop the kubelet, delete the file and start it
again, on a node with nothing scheduled to it.

### Hugepages

Hugepages are large memory pages, such as 2 MiB, that the kernel hands out
as one block. A node does not create them on its own. An administrator
reserves them on the host, and the node then reports them as capacity under
a resource name that includes the page size, such as `hugepages-2Mi`.

A Pod asks for them by name, as `hugepages-<size>`, the same way it asks for
CPU or memory. The request must equal the limit. The rule matches the pool
itself: a hugepage is a fixed block, so the Pod is charged for the block it
is given.

A kind node is a container that shares the host kernel. It does not have
its own pool of hugepages. The pages it reports come from the host, so the
host must hold them before the node can advertise them. Reserve them on the
host first, then create the cluster.

Source: the
[scheduling hugepages][ref3]
task.

Dated note, checked 2026-12-12. The `HugepageAwareEviction` gate is beta
since Kubernetes v1.37, and it is on by default. With the gate on, the
kubelet subtracts the node's hugepage capacity from the `memory.available`
signal before it compares that signal with an eviction threshold. A node
with a large hugepage pool therefore reports less memory available than it
did before. Disabling the gate restores the old behaviour. Read the
[node pressure eviction][ref4]
page and the
[`HugepageAwareEviction` gate page][ref5]
before you change it on a node that serves hugepage Pods.

### The pod-resources API

The kubelet keeps a record of which CPUs, devices and memory each Pod holds.
The pod-resources API exposes that record over a local gRPC socket. The
service is `PodResourcesLister`, and it has three calls:

- `List` returns the Pods on the node, with the exclusive CPU IDs, the
  devices, and the memory and hugepages each container holds.
- `GetAllocatableResources` returns what the node can hand out. It reached
  stable in v1.28.
- `Get` reached stable in v1.36, behind the gate `KubeletPodResourcesGet`,
  according to the [gate page][ref13]. The device plugin page still labels it
  beta.

The socket is `/var/lib/kubelet/pod-resources/kubelet.sock`. It lives on the
node, so only software on the node can reach it. A monitoring agent that
needs the data, such as a GPU exporter or a CPU usage tool, runs as a
DaemonSet that mounts the `/var/lib/kubelet/pod-resources` directory. The
[DCGM exporter in 12.02][ch12-02] mounts the same directory and runs as a
privileged container, per that chapter's component table. A monitoring Pod
that mounts the directory is therefore a privileged workload to review, and
it should mount nothing else from the host.

Source: the
[device plugins][ref6]
page, section on monitoring device plugin resources.

### Memory manager and Topology Manager (reading)

The memory manager is stable in v1.32. It has two policies. `None` is the
default. `Static` places memory for Guaranteed Pods on a chosen NUMA node,
and it needs reserved memory configured for the node. The Linux-only
[memory manager page][ref7]
has the configuration steps.

The Topology Manager is stable in v1.27. It asks each hint provider, such as
the CPU manager and the device manager, where a Pod's resources can sit
together. It then picks a NUMA node that satisfies the chosen policy. The
policies are `none`, `best-effort`, `restricted` and `single-numa-node`. The
scope decides what must align. `container` aligns each container on its own,
and `pod` aligns the whole Pod. The
[Topology Manager page][ref8]
gives the full list, and it states the workloads the feature is built for:
latency-sensitive and high-throughput work.

For inference the likely cost is locality. A model whose weights sit in
memory on one NUMA node, while its CPU threads run on another, reads that
memory across the interconnect. A GPU or NIC on a third node adds another
hop. The Topology Manager asks the CPU and device managers for hints so that
the CPUs, the memory and the devices land close together. Without it, each
manager picks its own place and the results may not match. This lab does not
measure that cost.

Alignment has a precondition. Before pod-level resource managers existed, a
Pod got exclusive, NUMA-aligned resources only if every container in it was
Guaranteed, with CPU and memory requests equal to limits. One Burstable
sidecar was enough to take the whole Pod out of the managers. The
[pod-level resource managers page][ref9]
describes the change, and the next section covers it.

This lab does not run either manager. The node has a single NUMA node, so
there is no placement to choose. Read the policy names above, and run the
checks on a multi-socket node before you depend on them.

### Pod-level resource managers (beta in 1.37, off by default)

Dated note, checked 2026-12-12. The
[KEP-5526][ref10] feature lets the
CPU and memory managers read resources set at the Pod level, under
`.spec.resources`, and not only from each container. The gates and their
stages are:

- `PodLevelResources` is beta since v1.34, and on by default. It lets a Pod
  set `.spec.resources`.
- `PodLevelResourceManagers` was alpha in v1.36 and is beta in v1.37. It is
  off by default, with the gate default `false`. It depends on
  `PodLevelResources`.

With the managers on, the Topology Manager's `pod` scope can align the whole
Pod, and the managers can read the Pod-level request. The change removes the
rule that every container must be Guaranteed before the managers apply.

As of 2026-12-23: Kubernetes 1.38 makes Pod-level resources and in-place
Pod-level resize Stable
([1.38 release post](https://kubernetes.io/blog/2026/12/16/kubernetes-v1-38-release/),
2026-12-16). That statement covers `.spec.resources`, not the resource managers
above. 1.38 also changes swap for these Pods. On Linux nodes with cgroup v2
and `swapBehavior: LimitedSwap`, a Pod whose Pod-level memory request equals
its Pod-level memory limit gets no swap, even if a container in it sets a
memory request below its limit. Check any workload that relies on swap before
you upgrade.

Off by default in v1.37 means the behaviour is not on until an administrator
enables both gates. Check the
[release blog for v1.37][ref11]
and the
[gate page][ref12]
for the exact requirements before you turn it on. Treat it as a beta feature
in a cluster you can roll back.

[ref1]: https://kubernetes.io/docs/tasks/administer-cluster/cpu-management-policies/
[ref2]: https://github.com/kubernetes/website/blob/main/content/en/docs/reference/command-line-tools-reference/feature-gates/CPUManager.md
[ref3]: https://kubernetes.io/docs/tasks/manage-hugepages/scheduling-hugepages/
[ref4]: https://kubernetes.io/docs/concepts/scheduling-eviction/node-pressure-eviction/
[ref5]: https://github.com/kubernetes/website/blob/main/content/en/docs/reference/command-line-tools-reference/feature-gates/HugepageAwareEviction.md
[ref6]: https://kubernetes.io/docs/concepts/extend-kubernetes/compute-storage-net/device-plugins/
[ref7]: https://kubernetes.io/docs/tasks/administer-cluster/memory-manager/
[ref8]: https://kubernetes.io/docs/tasks/administer-cluster/topology-manager/
[ref9]: https://kubernetes.io/docs/concepts/resource-management/pod-level-resource-managers/
[ref10]: https://www.kubernetes.dev/resources/keps/5526/
[ref11]: https://kubernetes.io/blog/2026/09/15/kubernetes-v1-37-pod-level-resource-managers-beta/
[ref12]: https://github.com/kubernetes/website/blob/main/content/en/docs/reference/command-line-tools-reference/feature-gates/PodLevelResourceManagers.md
[ref13]: https://github.com/kubernetes/website/blob/main/content/en/docs/reference/command-line-tools-reference/feature-gates/KubeletPodResourcesGet.md
[ch12-02]: ../12-kubernetes-for-machine-learning/02-gpus-and-accelerators.md

## Hands-on: the kubelet on one kind worker

**Run it with its script.** The blocks below show what
[labs/19-01.sh](../examples/security-lab/labs/19-01.sh) runs, so do not paste
them as they stand.

This lab changes the kubelet on one worker and then watches what the node does
about it. You add a reservation through the kubelet's drop-in directory, add a
RuntimeClass that adds Pod overhead, and push the worker into memory pressure
with three Pods. The script makes its own cluster and deletes it at exit.

Each block marked as output is copied from the lab transcript, in order.
Where the transcript has lines that this chapter leaves out, a line `# ...`
marks the gap. Blocks in `bash` are commands from the transcript, without the
`$` prompt. They use variables and helpers that the script defines near its
top: `$W` and `$CP` for the worker and control-plane containers, `$NS` for
the namespace, `$DROPIN` for the drop-in directory, and the functions `cfg`,
`res`, `pcat`, `ccat`, `podtable`, `restart_kubelet` and `nodecond`. Read them
in the [script](../examples/security-lab/labs/19-01.sh).

### Run it yourself

This is a Tier A lab. Run it only on a machine you own. It creates a kind
cluster, runs Pods that take real memory from that machine, and limits the
node container's memory once. Do not point it at a host that has other work to
protect.

You need a Linux host with Docker on the same machine as your shell (the
recorded run used Ubuntu 26.04), and `jq`. The script refuses to run, with exit
code 2, if `DOCKER_HOST` is set or the Docker context points at a remote
engine, because the bind mounts, `docker update` and the memory hogs would then
act on that other machine. The script downloads kind, kubectl
and grpcurl at pinned releases and checks each against its published SHA-256.
Keep about 2 GiB of memory free: the recorded peak of the two node containers
was 1.4 to 1.7 GiB. From the `full-guide` directory, run:

```sh
bash examples/security-lab/labs/19-01.sh
```

The script uses its own kubeconfig file, refuses to run if a cluster named
`p19-01-kubelet` already exists, and deletes only the cluster it created when
it exits. To run it on a GitHub-hosted runner instead, use `gh workflow run
lab-on-runner.yml -f script=19-01 -f cluster=none` and pass the chapter path
with `-f chapter=`.

The step-by-step blocks below are the commands from the transcript. They use
`$W`, `$NS`, `cfg` and the other helpers that exist only inside the script, so
they are not a copy-paste sequence for your shell. Read them beside the
script, or run the script and compare its transcript with them.

### Lab header

- **Tier:** A.
- **Cluster:** a kind cluster named `p19-01-kubelet`, with one control plane
  and one worker.
- **Node image:** `kindest/node:v1.37.0` (Kubernetes v1.37.0), pinned by
  digest in the script's `NODE_IMAGE`.
- **Tools:** kubectl v1.37.2, kind v0.33.0 and grpcurl v1.9.4.
- **Recorded on:** a GitHub-hosted runner with 4 vCPU and about 15 GiB of
  memory, in [run 48890671287][run].
- **Script:** [labs/19-01.sh](../examples/security-lab/labs/19-01.sh).
- **Transcript:**
  [evidence/19-01.txt](../examples/security-lab/evidence/19-01.txt).

The transcript is a runner recording. Its first line says `Runner recording`,
and its fifth line says `a kind cluster of 0 nodes`. That count is a
placeholder in the header, because the script makes its own cluster. The
transcript shows both nodes Ready in step 2. The header is kept as recorded.

Measured on that runner, from step 12:

- The peak memory of the two node containers, sampled every few seconds, was
  1412 MiB. The script's header comment says about 1.7 GiB. Earlier runner
  runs read 1437, 1682 and 1698 MiB, so treat the peak as roughly 1.4 to
  1.7 GiB.
- A last sample showed the control plane at 579.8 MiB and the worker at
  166 MiB.
- `/proc/pressure/memory` was near zero.

Step 12 prints each of these lines. A kind node is a container that shares the
machine's kernel. The hogs in step 6 take real memory from the runner, not from
a VM with its own allocation. The numbers belong to the runner. They are a
measure of this lab, not a sizing rule for a server.

The lab took six runs, and not all of them worked:

- Run 1 stopped in step 1, when the kubectl download failed with `Failure
  writing output`. The download is retried now.
- Run 3, on the lab host, stopped at `kind create`. The cause was never found,
  and the script now logs that output. Later runs used a runner, and the
  recording is run 6.
- Run 5 ended with the worker still limited to 900 MiB, because
  `docker update --memory 0` and `-1` do not clear a limit. `--memory 64g
  --memory-swap -1` is refused, so the script now raises both memory and swap
  to `64g`. Run 6 ran after that fix. Its output never prints the `64g` value.
  The final `docker stats` in step 12 shows 15.33 GiB for the worker, the same
  as the control plane, so the 900 MiB limit is gone by then.
- The hugepages step took the no-hugepages branch, because the runner has no
  hugepages. The branch for a host that has them is in the script, and it has
  never run in a recording.

[run]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/48890671287

### Steps 1 to 3: the cluster, and what the worker runs today

Step 1 checks each tool against a published SHA-256 value. The script prints
one line per tool, and the pod-resources `api.proto` that the lab reads at
kubelet v0.37.0 is checked against a pinned SHA-256, since the kubelet
repository publishes none.

<!-- gate: output -->
```
kind v0.33.0: sha256 aee6151561422756... matches the pin and the published file
kubectl v1.37.2: sha256 c04487523e7aa7d1... matches the pin and the published file
grpcurl v1.9.4: sha256 97e13d58d2733a0e... matches the pin and the published file
pod-resources api.proto at kubelet v0.37.0: sha256 b261f07b951c6ae8... matches the pin
```

```bash
kind version; kubectl version --client | head -1; jq --version
```

<!-- gate: output -->
```
kind v0.33.0 go1.26.7 linux/amd64
Client Version: v1.37.2
jq-1.8.1
```

Step 2 creates the cluster and applies the lab's manifests.

```bash
kind create cluster --config kind.yaml --kubeconfig "$KUBECONFIG" >kind-create.log 2>&1; grep -E 'Creating cluster|Set kubectl context' kind-create.log || tail -25 kind-create.log
kubectl apply -f lab.yaml; kubectl get nodes
```

<!-- gate: output -->
```
Creating cluster "p19-01-kubelet" ...
Set kubectl context to "kind-p19-01-kubelet"
```

<!-- gate: output -->
```
kubectl context: kind-p19-01-kubelet
```

<!-- gate: output -->
```
namespace/p19-01-lab created
serviceaccount/lab created
priorityclass.scheduling.k8s.io/p19-01-low created
priorityclass.scheduling.k8s.io/p19-01-high created
NAME                           STATUS   ROLES           AGE   VERSION
p19-01-kubelet-control-plane   Ready    control-plane   27s   v1.37.0
p19-01-kubelet-worker          Ready    <none>          13s   v1.37.0
```

The apply in step 2 creates the namespace `p19-01-lab`, a ServiceAccount named
`lab` and the two PriorityClasses that the hogs use in step 6.

Step 3 looks at what the worker's kubelet runs with today. The worker is a
container, so `docker exec` into it stands in for SSH. On a real node, you would
reach the host through `kubectl debug node`. Node debugging, including that
command and its profiles, is the subject of
[19.03](03-pod-start-path-and-node-debugging.md);
the [08.03 playbook](../08-day-2-operations/03-troubleshooting-playbook.md)
uses it today.
The variable `$W` holds the worker's container name.

```bash
docker exec $W sh -c 'tr "\0" " " < /proc/$(pgrep -x kubelet)/cmdline' | grep -oE -- '--(config|runtime-cgroups)=[^ ]+'
```

<!-- gate: output -->
```
--config=/var/lib/kubelet/config.yaml
--runtime-cgroups=/system.slice/containerd.service
```

The two flags this grep selects are `--config` and `--runtime-cgroups`. The
grep does not list other flags, and kind's kubelet also reads flags from an
extra-arguments file (step 4 appends to it). The effective values of the
reserve and eviction settings are in the `configz` output two blocks below, so
the next command reads the config file first.

```bash
docker exec $W grep -E '^(cgroupDriver|cgroupRoot|failSwapOn|imageGCHighThresholdPercent|evictionHard):|^  [a-z]+\.[a-zA-Z]+: ' /var/lib/kubelet/config.yaml
```

<!-- gate: output -->
```
cgroupDriver: systemd
cgroupRoot: /kubelet
evictionHard:
  imagefs.available: 0%
  nodefs.available: 0%
  nodefs.inodesFree: 0%
failSwapOn: false
imageGCHighThresholdPercent: 100
```

The effective configuration, as the kubelet reports it, comes from the
`configz` endpoint. The lab reads it with a helper called `cfg`.

```bash
cfg -c '.kubeletconfig | {cpuManagerPolicy, evictionHard, imageGCHighThresholdPercent, kubeReserved, systemReserved, enforceNodeAllocatable, maxPods}'
```

<!-- gate: output -->
```
{"cpuManagerPolicy":"none","evictionHard":{"imagefs.available":"0%","nodefs.available":"0%","nodefs.inodesFree":"0%"},"imageGCHighThresholdPercent":100,"kubeReserved":null,"systemReserved":null,"enforceNodeAllocatable":["pods"],"maxPods":110}
```

The helper `res` prints the node's Capacity and Allocatable. Before any
reservation, they are the same.

```bash
res
```

<!-- gate: output -->
```
Capacity:
  cpu:                4
  hugepages-2Mi:      0
  memory:             16077516Ki
Allocatable:
  cpu:                4
  hugepages-2Mi:      0
  memory:             16077516Ki
```

That is the baseline. Nothing is reserved, and the hard eviction threshold is
set to `0%` by kind, so Allocatable equals Capacity.

### Step 4: the drop-in directory and Allocatable

The kubelet reads drop-in files only from a directory you name with
`--config-dir`. The directory reached GA in Kubernetes v1.35, and the kubelet
merges its files over the main config file, in file name order. The [kubelet
configuration page][x1] and the [merging page][r17] give the rules. Maps merge
key by key, so a drop-in can add one eviction key without removing the others.

Step 4 creates the directory and adds the flag to the kind image's extra
arguments file. On a package-installed kubeadm node put `--config-dir` in
`KUBELET_EXTRA_ARGS` in `/etc/default/kubelet` (DEB) or `/etc/sysconfig/kubelet`
(RPM), the same mechanism kind uses here. `kubeadm-flags.env` is written by
kubeadm, and the [kubeadm reconfigure page][x4] also names it.

```bash
docker exec $W mkdir -p $DROPIN
docker exec $W sh -c "printf ' --config-dir=$DROPIN' >> /etc/default/kubelet; cat /etc/default/kubelet"
```

<!-- gate: output -->
```
KUBELET_EXTRA_ARGS=--runtime-cgroups=/system.slice/containerd.service --config-dir=/etc/kubernetes/kubelet.conf.d
```

The file `10-reserve.conf` is the drop-in. It is a partial KubeletConfiguration,
with the `apiVersion` and `kind` it needs. It reserves CPU and memory for the
kubelet and the system, and it sets a hard eviction threshold for memory.

```bash
docker exec $W sh -c "tail -n +1 $DROPIN/*.conf"
```

<!-- gate: output -->
```
apiVersion: kubelet.config.k8s.io/v1beta1
kind: KubeletConfiguration
kubeReserved:
  cpu: 200m
  memory: 256Mi
systemReserved:
  memory: 128Mi
evictionHard:
  memory.available: 100Mi
```

The kubelet needs a restart to read the new flag and the drop-in. The helper
`restart_kubelet` restarts it and waits until `configz` answers again.

```bash
restart_kubelet
```

<!-- gate: output -->
```
kubelet restarted: configz answers and the node reported Ready again after about 15s
```

Now check that the flag is on the command line and that `configz` shows the
merged values.

```bash
docker exec $W sh -c 'tr "\0" " " < /proc/$(pgrep -x kubelet)/cmdline' | grep -oE -- '--config-dir=[^ ]+'
cfg -c '.kubeletconfig | {evictionHard, kubeReserved, systemReserved}'
```

<!-- gate: output -->
```
--config-dir=/etc/kubernetes/kubelet.conf.d
{"evictionHard":{"imagefs.available":"0%","memory.available":"100Mi","nodefs.available":"0%","nodefs.inodesFree":"0%"},"kubeReserved":{"cpu":"200m","memory":"256Mi"},"systemReserved":{"memory":"128Mi"}}
```

The `evictionHard` map has kind's three keys, which are all `0%`, and the
`memory.available` key from the drop-in. The map merged key by key, as the
merging page says it does. The reservations came through as written.

Allocatable changes now. Here is the node after the restart.

```bash
res
```

<!-- gate: output -->
```
Capacity:
  cpu:                4
  hugepages-2Mi:      0
  memory:             16077516Ki
Allocatable:
  cpu:                3800m
  hugepages-2Mi:      0
  memory:             15581900Ki
```

CPU Allocatable is 3800m because `kubeReserved` takes 200m from 4 CPUs. Memory
follows the rule in the [reserve compute resources page][r16]: Allocatable is
Capacity minus the reserved amounts and the hard eviction threshold, and minus
pre-allocated hugepages. The lab's arithmetic line checks that rule against the
numbers.

<!-- gate: output -->
```
memory: capacity 15700Mi - hugepages 0Mi - kubeReserved 256Mi - systemReserved 128Mi - evictionHard 100Mi = 15216Mi; Allocatable reports 15216Mi
```

The subtraction matches. The 100Mi from `evictionHard` is the threshold the
kubelet keeps free, so the scheduler does not count it as allocatable.

### Step 5: Pod overhead

Pod overhead is a fixed amount that the RuntimeClass adds to each Pod that uses
it. The scheduler counts it, the kubelet sizes the Pod's cgroup with it, and the
eviction ranking includes it. The RuntimeClass below uses the `runc` handler and
a fixed overhead of 100m CPU and 64Mi memory. The [Pod overhead page][x5] and
the [RuntimeClass page][x6] describe the fields.

```bash
cat runtimeclass.yaml; kubectl apply -f runtimeclass.yaml
```

<!-- gate: output -->
```
apiVersion: node.k8s.io/v1
kind: RuntimeClass
metadata:
  name: p19-01-overhead
handler: runc
overhead:
  podFixed:
    cpu: 100m
    memory: 64Mi
runtimeclass.node.k8s.io/p19-01-overhead created
```

The lab applies two Pods that differ only in the RuntimeClass. The diff
shows the whole difference.

```bash
diff without-overhead.yaml with-overhead.yaml
```

<!-- gate: output -->
```
4c4
<   name: without-overhead
---
>   name: with-overhead
15a16
>   runtimeClassName: p19-01-overhead
```

Both Pods start, and the lab waits for them to be Ready.

```bash
kubectl apply -f with-overhead.yaml -f without-overhead.yaml; kubectl -n $NS wait --for=condition=Ready pod --all --timeout=120s
```

<!-- gate: output -->
```
pod/with-overhead created
pod/without-overhead created
pod/with-overhead condition met
pod/without-overhead condition met
```

The admission controller writes `spec.overhead` from the RuntimeClass. Only the
Pod that names the class has it. The second command prints nothing, because the
field is empty on that Pod.

```bash
kubectl -n $NS get pod with-overhead -o jsonpath='{.spec.overhead}{"\n"}'; kubectl -n $NS get pod without-overhead -o jsonpath='{.spec.overhead}{"\n"}'
```

<!-- gate: output -->
```
{"cpu":"100m","memory":"64Mi"}
```

The node's table of Pod requests and limits shows the overhead in the sums.

```bash
kubectl describe node $W | grep -E 'Name +CPU Requests|^  p19-01-lab '
```

<!-- gate: output -->
```
  Namespace                   Name                CPU Requests  CPU Limits  Memory Requests  Memory Limits  Age
  p19-01-lab                  with-overhead       200m (5%)     0 (0%)      192Mi (1%)       256Mi (1%)     2s
  p19-01-lab                  without-overhead    100m (2%)     0 (0%)      128Mi (0%)       192Mi (1%)     2s
```

The overhead is in the Pod's cgroup too. The helper `pcat` reads a cgroup
file for a Pod.

```bash
for p in with-overhead without-overhead; do echo "$p: memory.max $(pcat $p memory.max), cpu.weight $(pcat $p cpu.weight)"; done
```

<!-- gate: output -->
```
with-overhead: memory.max 268435456, cpu.weight 8
without-overhead: memory.max 201326592, cpu.weight 4
```

The memory limit of `with-overhead` is 268435456 bytes, which is 256Mi. The
Pod without the class has 201326592 bytes, which is 192Mi. The difference is
the 64Mi overhead. The CPU request doubles from 100m to 200m, and the cgroup's
`cpu.weight` goes from 4 to 8.

Overhead also decides what fits. The lab deletes the two Pods, then sizes a Pod
so that it fits alone and fails once the RuntimeClass adds the overhead. It
reads the room left on the worker first. This failure is deliberate: it shows
the scheduler counting the overhead.

<!-- gate: output -->
```
worker: Allocatable 15216Mi, already requested 50Mi; a Pod asking for 15134Mi fits, and the RuntimeClass adds 64Mi to it
```

```bash
kubectl apply -f fits-plain.yaml; kubectl -n $NS wait --for=condition=Ready pod/fits-plain --timeout=90s; kubectl -n $NS delete pod fits-plain --wait=true
```

<!-- gate: output -->
```
pod/fits-plain created
pod/fits-plain condition met
pod "fits-plain" deleted from p19-01-lab namespace
```

The same request, with the RuntimeClass on it, stays Pending.

```bash
kubectl apply -f fits-no-more.yaml; sleep 8; kubectl -n $NS get events --field-selector reason=FailedScheduling,involvedObject.name=fits-no-more -o jsonpath='{.items[0].message}{"\n"}'; kubectl -n $NS delete pod fits-no-more --wait=true
```

<!-- gate: output -->
```
pod/fits-no-more created
0/2 nodes are available: 1 Insufficient memory, 1 node(s) had untolerated taint(s). preemption: 0/2 nodes are available: 1 No preemption victims found for incoming pod, 1 Preemption is not helpful for scheduling.
pod "fits-no-more" deleted from p19-01-lab namespace
```

The Pod is not running, and the scheduler's reason for the worker is
`Insufficient memory`. The other node is the control plane, and the Pod does not
tolerate its taint. The lab deletes the Pod once it has the event.

### Step 6: eviction, soft then hard

Step 6 sets a soft and a hard memory threshold and then runs three hogs and
two bystanders. The thresholds are chosen against the worker's measured
`memory.available`, which was 15565Mi on the idle worker. That puts them near
the top of the machine's memory on purpose: the hogs have to reach them in
seconds.

The lab removes the step 4 drop-in first, so that these thresholds are the only
setting that reserves memory.

```bash
docker exec $W rm $DROPIN/10-reserve.conf
```

The eviction file sets the thresholds. The soft threshold needs a grace period,
the hard one does not, and `evictionMaxPodGracePeriod` caps the time a Pod gets
to stop after a soft eviction starts. `evictionMinimumReclaim` makes the kubelet
free at least 50Mi each time it evicts. The [node pressure eviction page][r1]
gives the meaning of each field. The recording does not show the effect of
`evictionMinimumReclaim` or `evictionMaxPodGracePeriod`, so they are rules
here, not results.

```bash
cat 20-eviction.conf; restart_kubelet; res | grep -A4 Allocatable
```

<!-- gate: output -->
```
apiVersion: kubelet.config.k8s.io/v1beta1
kind: KubeletConfiguration
evictionSoft:
  memory.available: "15165Mi"
evictionSoftGracePeriod:
  memory.available: 30s
evictionMaxPodGracePeriod: 10
evictionHard:
  memory.available: "14865Mi"
evictionMinimumReclaim:
  memory.available: 50Mi
evictionPressureTransitionPeriod: 30s
kubelet restarted: configz answers and the node reported Ready again after about 15s
Allocatable:
  cpu:                4
  hugepages-2Mi:      0
  memory:             855756Ki
```

Allocatable has dropped to 855756Ki. The hard threshold is subtracted from
Capacity, so the node now reports very little memory to the scheduler. That is
the rule from step 4, applied with a larger threshold.

The hogs use the `python` image, which must be on the worker before they start.
Here is `hog-low`, written out in full. It is a Pod with the baseline, a memory
request of 16Mi, and no memory limit.

```bash
cat hog-low.yaml; diff hog-low.yaml hog-high.yaml
```

<!-- gate: output -->
```
apiVersion: v1
kind: Pod
metadata:
  name: hog-low
  namespace: p19-01-lab
spec:
  serviceAccountName: lab
  automountServiceAccountToken: false
  restartPolicy: Never
  securityContext:
    runAsNonRoot: true
    runAsUser: 65532
    runAsGroup: 65532
    seccompProfile:
      type: RuntimeDefault
  priorityClassName: p19-01-low
  containers:
    - name: app
      image: python@sha256:4f5e968fa5626f4e8cd05b669f930d985d25643c98017d71e4a013f42c5debe0
      command: ["python", "-c", "import time;time.sleep(20);b=bytes([1])*(250<<20);time.sleep(3600)"]
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
      resources: {requests: {memory: 16Mi}}
      volumeMounts:
        - name: tmp
          mountPath: /tmp
  volumes:
    - name: tmp
      emptyDir: {}
4c4
<   name: hog-low
---
>   name: hog-high
16c16
<   priorityClassName: p19-01-low
---
>   priorityClassName: p19-01-high
```

The hog is a deliberate failure. It keeps the baseline everywhere except the
memory limit. A real workload carries a memory limit, as
[01.03](../01-core-workloads/03-resources-and-qos.md) explains. The hog leaves
it out so that it can grow to about 250 MiB, and that growth is what drives the
node into pressure. The script runs it in `p19-01-lab`, not in the bookstore
namespace.

The lab applies the two bystanders and the two hogs together.

```bash
kubectl apply -f guaranteed-ok.yaml -f burstable-ok.yaml -f hog-low.yaml -f hog-high.yaml; kubectl -n $NS wait --for=condition=Ready pod --all --timeout=120s
```

<!-- gate: output -->
```
pod/guaranteed-ok created
pod/burstable-ok created
pod/hog-low created
pod/hog-high created
pod/burstable-ok condition met
pod/guaranteed-ok condition met
pod/hog-high condition met
pod/hog-low condition met
```

The bystanders are `guaranteed-ok` and `burstable-ok`. They run beside the hogs
so the output shows which Pods survive the eviction.
`burstable-ok` requests 128Mi and has no memory limit on purpose: it is a
Burstable Pod that stays under its request. The other Pods in the lab that
carry requests and no memory limit are deliberate too. `fits-plain` and
`fits-no-more` ask for nearly all of the worker's memory, and `disk-hog` fills
the disk, not memory.

The script's timers each start when a wait begins, so the times below are not
read from one clock. The hogs sleep 20 s before they allocate. About 26 s into
the wait that follows the Pods becoming Ready, the worker reported memory
pressure. The node's condition and taint show it.

```bash
kubectl get node $W -o json | jq -c '[.status.conditions[] | select(.type == "MemoryPressure") | {type, status, reason}], .spec.taints'
```

<!-- gate: output -->
```
[{"type":"MemoryPressure","status":"True","reason":"KubeletHasInsufficientMemory"}]
[{"effect":"NoSchedule","key":"node.kubernetes.io/memory-pressure","timeAdded":"2026-12-11T22:41:48Z"}]
```

The condition appeared about 26 s into the wait, and the hogs had begun to
allocate only some seconds before, so it came before the 30 s soft grace period
could have run out. The kubelet reports a met threshold in the condition whether
or not a grace period has run out, as the node-pressure page says, so the
condition does not show when eviction starts. The taint keeps new Pods off the
worker while the pressure lasts.

The next wait began right after that check, and it saw `hog-low` Failed after
about 42 s. That is in line with a 30 s grace period and a 10 s evaluation
interval, after the condition first appeared. The recording does not time the
grace period itself. The lab's helper `podtable` lists the phase and reason of
each Pod.

```bash
podtable
```

<!-- gate: output -->
```
POD              PHASE    REASON    CONTAINER
burstable-ok     Running  -         -
guaranteed-ok    Running  -         -
hog-high         Running  -         -
hog-low          Failed   Evicted   -
```

The Pod's status records the reason. The message names the threshold, the
available memory, and the container's consumption against its request.

```bash
kubectl -n $NS get pod hog-low -o json | jq '.status | {phase, reason, message}'
```

<!-- gate: output -->
```
{
  "phase": "Failed",
  "reason": "Evicted",
  "message": "The node was low on resource: memory. Threshold quantity: 15165Mi, available: 15387752Ki. Container app was using 261116Ki, request is 16Mi, has larger consumption of memory. "
}
```

The events show the same eviction and the start of the reclaim.

```bash
kubectl get events -A --field-selector reason=EvictionThresholdMet,involvedObject.kind=Node -o custom-columns=REASON:.reason,OBJECT:.involvedObject.name,MESSAGE:.message --no-headers
kubectl -n $NS get events --field-selector reason=Evicted -o custom-columns=REASON:.reason,OBJECT:.involvedObject.name,MESSAGE:.message --no-headers
```

<!-- gate: output -->
```
EvictionThresholdMet   p19-01-kubelet-worker   Attempting to reclaim memory
Evicted   hog-low   The node was low on resource: memory. Threshold quantity: 15165Mi, available: 15387752Ki. Container app was using 261116Ki, request is 16Mi, has larger consumption of memory. 
```

The kubelet also logs the order in which it ranked the Pods for eviction. The
lab reads the last such line from the kubelet's journal.

```bash
docker exec $W sh -c 'journalctl -u kubelet --no-pager | grep "pods ranked for eviction" | tail -1' | sed -E 's/^.*(Eviction manager: pods ranked.*)$/\1/'
```

<!-- gate: output -->
```
Eviction manager: pods ranked for eviction" pods=["p19-01-lab/hog-low","p19-01-lab/hog-high","kube-system/kube-proxy-tszwj","p19-01-lab/guaranteed-ok","p19-01-lab/burstable-ok","kube-system/kindnet-q5sq5"]
```

This list is a ranking, not a kill order. The kubelet ranks the Pods on the
node, and evicts from the top of the ranking until the signal clears. Here the
two hogs come first. The rest follow in the order shown: kube-proxy,
`guaranteed-ok`, `burstable-ok` and kindnet. The ranking uses usage above
requests, then priority, as the [node pressure eviction page][r1] describes.

Another wait, begun after the eviction was read, saw the condition clear after
about 24 s, and the taint went with it.

```bash
kubectl get node $W -o json | jq -c '[.status.conditions[] | select(.type == "MemoryPressure") | {type, status, reason}], .spec.taints'
```

<!-- gate: output -->
```
[{"type":"MemoryPressure","status":"False","reason":"KubeletHasSufficientMemory"}]
null
```

The last step adds a third hog, `hog-hard`. It is 700 MiB and has no
PriorityClass, so it runs at the default priority. This one is deliberate too.
It is large enough to reach the hard threshold, and the hard threshold has no
grace period.

```bash
kubectl apply -f hog-hard.yaml
```

<!-- gate: output -->
```
pod/hog-hard created
```

`hog-hard` was Failed about 18 s after the apply. The full status and the table
of Pods follow.

```bash
kubectl -n $NS get pod hog-hard -o json | jq '.status | {phase, reason, message}'; podtable
```

<!-- gate: output -->
```
{
  "phase": "Failed",
  "reason": "Evicted",
  "message": "The node was low on resource: memory. Threshold quantity: 14865Mi, available: 15196060Ki. Container app was using 722808Ki, request is 16Mi, has larger consumption of memory. "
}
POD              PHASE    REASON    CONTAINER
burstable-ok     Running  -         -
guaranteed-ok    Running  -         -
hog-hard         Failed   Evicted   Error 137
hog-high         Failed   Evicted   Error 137
hog-low          Failed   Evicted   ContainerStatusUnknown 137
```

The events, sorted by when they were created, show the order of the three
evictions.

```bash
kubectl -n $NS get events --field-selector reason=Evicted --sort-by=.metadata.creationTimestamp -o custom-columns=OBJECT:.involvedObject.name,MESSAGE:.message --no-headers
```

<!-- gate: output -->
```
hog-low    The node was low on resource: memory. Threshold quantity: 15165Mi, available: 15387752Ki. Container app was using 261116Ki, request is 16Mi, has larger consumption of memory. 
hog-high   The node was low on resource: memory. Threshold quantity: 14865Mi, available: 15068940Ki. Container app was using 261100Ki, request is 16Mi, has larger consumption of memory. 
hog-hard   The node was low on resource: memory. Threshold quantity: 14865Mi, available: 15196060Ki. Container app was using 722808Ki, request is 16Mi, has larger consumption of memory. 
```

In this run, `hog-high` was evicted before `hog-hard`, although `hog-high`
has the PriorityClass `p19-01-high` and `hog-hard` has none. The recording does
not isolate why. It is consistent with the kubelet's 10 s polling and stale
stats: the kubelet evaluates thresholds on its housekeeping interval, which
defaults to 10s, and ranks Pods by the stats it last collected. That is as far
as this run goes. Do not read the order as a rule, and do not read it as
evidence that priority does not decide. The lab does not test either.
`guaranteed-ok` and `burstable-ok` were still running after each eviction.

The lab then deletes every Pod in the namespace:

```bash
kubectl -n $NS delete pod --all --wait=true
```

<!-- gate: output -->
```
pod "burstable-ok" deleted from p19-01-lab namespace
pod "guaranteed-ok" deleted from p19-01-lab namespace
pod "hog-hard" deleted from p19-01-lab namespace
pod "hog-high" deleted from p19-01-lab namespace
pod "hog-low" deleted from p19-01-lab namespace
```

### Step 7: three ways to die

A Pod that uses too much memory can die in three ways, and each one leaves its
own evidence. This step makes each of them happen so you can compare the
records. The first is a container that passes its own memory limit. The kernel
kills the process inside the Pod's memory cgroup, and the kubelet takes no
part. The second is an eviction. The kubelet ends the Pod before the kernel
has to act, and step 6 covered it. The third is a kernel OOM on the node
itself. The node container has a memory limit, and the kernel picks a victim
inside that cgroup.

The first and third end with the same phase and exit code, OOMKilled 137, so
the status alone cannot tell those two apart. The kernel's record can.

**Way 1: a container passes its own limit.** This is deliberate. The Pod has a
64Mi memory limit, and its container writes 200 MiB.

```bash
kubectl apply -f oom-limit.yaml
```

<!-- gate: output -->
```
pod/oom-limit created

oom-limit: Failed after about 12s
```

Three commands read the evidence. The first reads the container's status. The
second and third read the kernel's log of the kill from inside the node
container:

```bash
kubectl -n $NS get pod oom-limit -o json | jq -c '.status.containerStatuses[0].state.terminated | {reason, exitCode}'
docker exec $W dmesg | grep 'oom-kill:constraint' | tail -1 | grep -oE 'oom_memcg=[^,]*,task_memcg=[^,]*' | sed -E 's/[0-9a-f]{64}/<id>/g'
docker exec $W dmesg | grep 'Memory cgroup out of memory' | tail -1 | grep -oE 'oom_score_adj:[0-9]+'
```

<!-- gate: output -->
```
{"reason":"OOMKilled","exitCode":137}
oom_memcg=/system.slice/docker-<id>.scope/kubelet.slice/kubelet-kubepods.slice/kubelet-kubepods-burstable.slice/kubelet-kubepods-burstable-poddaf9b474_068f_4857_9ec1_d25ad2af20e4.slice,task_memcg=/system.slice/docker-<id>.scope/kubelet.slice/kubelet-kubepods.slice/kubelet-kubepods-burstable.slice/kubelet-kubepods-burstable-poddaf9b474_068f_4857_9ec1_d25ad2af20e4.slice/cri-containerd-<id>.scope
oom_score_adj:998
```

The container is OOMKilled with exit code 137. `oom_memcg` is the cgroup that
hit its limit. Here it is the Pod's own cgroup, under `docker-<id>.scope`,
which is the node container. The victim, in `task_memcg`, is the container's
cgroup under `cri-containerd-<id>.scope`.

The score of 998 is the `oom_score_adj` the kubelet gave this Burstable Pod,
whose memory request is 32Mi. The formula for a Burstable Pod is on
[the node-pressure eviction page][r1]. It takes the memory request as a share
of the machine's memory capacity. Step 3 printed the node's memory capacity as
`16077516Ki`. With integer division, 1000 minus (1000 x 32768Ki / 16077516Ki)
is 1000 minus 2, which is 998. The value in the log matches that check.

**Way 2: the kubelet evicts the Pod.** Step 6 covered it. Its evidence is the
node conditions, the events and the Pod status. Nothing new runs here.

**Way 3: a kernel OOM in the node container.** This is deliberate too. It is
the case where the kubelet does not get to act. First the lab removes the
memory eviction thresholds, so they go back to kind's defaults, which have no
memory threshold. Then it gives the node container a 900 MiB limit with
`docker update`. The kubelet still reports the host's full memory as
capacity, so it does not know the node container is smaller. The lab reads the
node container's `memory.max` and `memory.events` before it applies the Pod.

```bash
docker exec $W rm $DROPIN/20-eviction.conf; restart_kubelet
docker update --memory 900m --memory-swap 900m $W
docker exec $W cat /sys/fs/cgroup/memory.max
docker exec $W cat /sys/fs/cgroup/memory.events
```

<!-- gate: output -->
```
kubelet restarted: configz answers and the node reported Ready again after about 16s
p19-01-kubelet-worker
943718400
low 0
high 0
max 38
oom 1
oom_kill 2
oom_group_kill 1
sock_throttled 0
```

The first line after the restart message is `docker update` echoing the
container name. 943718400 bytes is 900 MiB. Now the Pod, which has no resource
limits at all:

```bash
kubectl apply -f oom-node.yaml
```

<!-- gate: output -->
```
pod/oom-node created

oom-node: Failed after about 12s
```

```bash
podtable
```

<!-- gate: output -->
```
POD              PHASE    REASON    CONTAINER
oom-limit        Failed   -         OOMKilled 137
oom-node         Failed   -         OOMKilled 137
```

`podtable` puts the first and the third case side by side. Both show Failed
and OOMKilled 137. The status of a Pod killed by the kernel for a node-level
OOM is the same as the status of a Pod killed at its own limit. The second
case, the eviction, is the row you read in step 6.

Four commands then read the Pod and the node:

```bash
kubectl -n $NS get pod oom-node -o json | jq -c '{qos: .status.qosClass, limits: .spec.containers[0].resources.limits}'
docker exec $W dmesg | grep 'oom-kill:constraint' | tail -1 | grep -oE 'oom_memcg=[^,]*,task_memcg=[^,]*' | sed -E 's/[0-9a-f]{64}/<id>/g'
docker exec $W cat /sys/fs/cgroup/memory.events
kubectl get events -A --field-selector reason=SystemOOM
```

<!-- gate: output -->
```
{"qos":"BestEffort","limits":null}
oom_memcg=/system.slice/docker-<id>.scope,task_memcg=/system.slice/docker-<id>.scope/kubelet.slice/kubelet-kubepods.slice/kubelet-kubepods-besteffort.slice/kubelet-kubepods-besteffort-pod75462e71_7f9a_431c_a36c_f727c61cadd3.slice/cri-containerd-<id>.scope
low 0
high 0
max 1772
oom 2
oom_kill 4
oom_group_kill 2
sock_throttled 0
No resources found
```

The Pod's QoS class is BestEffort, and it has no limits. The `oom_memcg` in this
record is the node container, `docker-<id>.scope`, with no Pod cgroup under it.
The victim's `task_memcg` is still inside that scope, under the BestEffort
slice. The node's `memory.events` moved from `max 38`, `oom 1` and `oom_kill 2`
to `max 1772`, `oom 2` and `oom_kill 4`. Read those counters with care. They
are hierarchical, so the `oom 1` and `oom_kill 2` already there came from
`oom-limit`, which died at its own limit under this node scope. A rising
`oom_kill` on the node therefore does not tell the two cases apart. The kernel
line does. The jump in `max`, from 38 to 1772, shows the node scope pressing on
its 900 MiB limit. The last line is the search for a
`SystemOOM` event. It finds nothing. By the [OOM watcher source][r2], the
kubelet records `SystemOOM` when the OOM is not scoped to any cgroup, that is
`oom_memcg` is `/` or the kernel line is `global_oom`. Here `oom_memcg` was the
node container's scope, so no event appeared.

This is a cgroup OOM inside the node container. It is not a host-wide OOM. The
only limit reached was the node container's own 900 MiB, so the kernel line has
the `oom_memcg=` form. On a host-wide OOM it would read `global_oom` there. A
host-wide kernel OOM and its `SystemOOM` event are not part of this run (see
Cited, not run).

### Step 8: ephemeral storage

Local storage has two limits. An emptyDir can carry a `sizeLimit`, and a
container can carry an `ephemeral-storage` limit. The kubelet marks a Pod for
eviction when its local storage use goes past a container's limit or an
emptyDir's `sizeLimit`, according to the [ephemeral storage page][r3].

The first Pod has an emptyDir with a 30Mi `sizeLimit`, and it writes 60Mi. The
second has a container limit of 40Mi, and it writes 80Mi. Both breaches are
deliberate, and both Pods are applied together. The first repeats the
`sizeLimit` eviction of [03.03, step 5][r4]. The container limit and the
node-level threshold that follow are new here.

```bash
kubectl apply -f scratch-over.yaml -f limit-over.yaml
```

<!-- gate: output -->
```
pod/scratch-over created
pod/limit-over created

scratch-over: Failed after about 42s
limit-over: Failed after about 3s
```

```bash
for p in scratch-over limit-over; do kubectl -n $NS get pod $p -o json | jq -c '.status | {phase, reason, message}'; done
```

<!-- gate: output -->
```
{"phase":"Failed","reason":"Evicted","message":"Usage of EmptyDir volume \"tmp\" exceeds the limit \"30Mi\". "}
{"phase":"Failed","reason":"Evicted","message":"Pod ephemeral local storage usage exceeds the total limit of containers 40Mi. "}
```

Both Pods are Failed with reason Evicted. The message names the limit each one
broke. The lab waited for `scratch-over` first, and it was Failed after about
42 s. The wait for `limit-over` began after that, and it found the Pod Failed
3 s later. Both Pods were applied together, so the second figure says only that
`limit-over` was Failed by then. These are what this run measured, not
documented values.

The second half of the step is a node-level threshold. The lab reads the free
space the kubelet sees on the worker, and prints it:

<!-- gate: output -->
```
nodefs.available on the worker: 88555Mi
```

The lab sets `nodefs.available` to 88255Mi, which is 300Mi below that reading.
The drop-in file is applied with a kubelet restart:

```bash
cat 40-disk.conf; restart_kubelet
```

<!-- gate: output -->
```
apiVersion: kubelet.config.k8s.io/v1beta1
kind: KubeletConfiguration
evictionHard:
  nodefs.available: "88255Mi"
evictionPressureTransitionPeriod: 30s
kubelet restarted: configz answers and the node reported Ready again after about 16s
```

The threshold sits 300Mi below the free space, so a write of 500Mi brings the
free space under it. This is deliberate: a Pod writes 500Mi to its emptyDir.

```bash
kubectl apply -f disk-hog.yaml
```

<!-- gate: output -->
```
pod/disk-hog created

DiskPressure=True after about 8s
```

```bash
kubectl get node $W -o json | jq -c '[.status.conditions[] | select(.type == "DiskPressure") | {type, status, reason}], .spec.taints'
```

<!-- gate: output -->
```
[{"type":"DiskPressure","status":"True","reason":"KubeletHasDiskPressure"}]
[{"effect":"NoSchedule","key":"node.kubernetes.io/disk-pressure","timeAdded":"2026-12-11T22:45:11Z"}]
disk-hog: Failed after about 6s
```

The node has the `DiskPressure` condition and the
`node.kubernetes.io/disk-pressure` taint with effect NoSchedule. The Pod was
then evicted. The lab reads its status and the kubelet's journal:

```bash
kubectl -n $NS get pod disk-hog -o json | jq '.status | {phase, reason, message}'
docker exec $W sh -c 'journalctl -u kubelet --no-pager | grep -E "pods ranked for eviction|cannot evict a critical pod" | tail -3' | sed -E 's/^.*(Eviction manager: .*)$/\1/'
```

<!-- gate: output -->
```
{
  "phase": "Failed",
  "reason": "Evicted",
  "message": "The node was low on resource: ephemeral-storage. Threshold quantity: 88255Mi, available: 90311880Ki. "
}
Eviction manager: pods ranked for eviction" pods=["kube-system/kindnet-q5sq5","kube-system/kube-proxy-tszwj","p19-01-lab/disk-hog"]
Eviction manager: cannot evict a critical pod" pod="kube-system/kindnet-q5sq5"
Eviction manager: cannot evict a critical pod" pod="kube-system/kube-proxy-tszwj"
```

The message reports the threshold and what was available. The three log lines
come from the kubelet's journal. The kubelet ranked three Pods for eviction:
kindnet, kube-proxy and the lab's `disk-hog`. It could not evict the first two
because they are critical Pods, so it evicted `disk-hog`.

For the emptyDir fields used here, see step 5 of [chapter 03.03][r4].

The lab then removes the drop-in and the Pods, and the pressure clears:

```bash
docker exec $W rm $DROPIN/40-disk.conf; kubectl -n $NS delete pod --all --wait=true; restart_kubelet; nodecond DiskPressure False 120
```

<!-- gate: output -->
```
pod "disk-hog" deleted from p19-01-lab namespace
pod "limit-over" deleted from p19-01-lab namespace
pod "scratch-over" deleted from p19-01-lab namespace
kubelet restarted: configz answers and the node reported Ready again after about 15s
DiskPressure=False after about 2s
```

### Step 9: image garbage collection

Image garbage collection is separate from eviction. When the image filesystem
crosses a threshold, the kubelet deletes unused images first, and it evicts
Pods only if that does not clear the signal. The [garbage collection page][r5]
and the [node-pressure page][r1] describe the order.

Kind sets `imageGCHighThresholdPercent` to 100 on this worker (step 3 printed
it). Usage can never pass 100 percent, so the percent trigger cannot fire. The
lab uses a different path. It sets `imageMinimumGCAge` to 10s, where the
default is 2m according to the [KubeletConfiguration reference][r6], and it
sets a hard `imagefs.available` threshold above the free space. The percent
thresholds are not run here (see Cited, not run).

This is deliberate: the threshold sits above the free space, so the node
reports DiskPressure at once and the kubelet has to reclaim.

The lab first pulls an image that no Pod uses, so the collector has something
to delete. It counts the images, writes the drop-in and restarts the kubelet:

```bash
docker exec $W crictl pull $BUSYBOX_UNUSED | tail -1
echo "images on the worker before: $(docker exec $W crictl images -q | wc -l)"
cat 50-imagegc.conf; restart_kubelet
```

<!-- gate: output -->
```
Image is up to date for sha256:30ecbe1509090b38ef3260f3609d64d8261230464eaa4d235901db496e9647fb
images on the worker before: 13
apiVersion: kubelet.config.k8s.io/v1beta1
kind: KubeletConfiguration
imageMinimumGCAge: 10s
evictionHard:
  imagefs.available: "89719Mi"
evictionPressureTransitionPeriod: 30s
kubelet restarted: configz answers and the node reported Ready again after about 15s
```

The worker holds 13 images before the change. The lab then waits for
`DiskPressure` and reads the node, the image count and four log lines:

<!-- gate: output -->
```
DiskPressure=True after about 2s
```

```bash
kubectl get node $W -o json | jq -c '[.status.conditions[] | select(.type == "DiskPressure") | {type, status, reason}], .spec.taints'
echo "images on the worker after: $(docker exec $W crictl images -q | wc -l)"
docker exec $W sh -c 'journalctl -u kubelet --no-pager | grep -E "Attempting to delete unused images|unable to evict any pods|cannot evict a critical pod" | tail -4' | sed -E 's/^.*(image_gc_manager.go|eviction_manager.go)/\1/'
```

<!-- gate: output -->
```
[{"type":"DiskPressure","status":"True","reason":"KubeletHasDiskPressure"}]
[{"effect":"NoSchedule","key":"node.kubernetes.io/disk-pressure","timeAdded":"2026-12-11T22:45:32Z"}]
images on the worker after: 6
image_gc_manager.go:460] "Attempting to delete unused images"
eviction_manager.go:638] "Eviction manager: cannot evict a critical pod" pod="kube-system/kindnet-q5sq5"
eviction_manager.go:638] "Eviction manager: cannot evict a critical pod" pod="kube-system/kube-proxy-tszwj"
eviction_manager.go:452] "Eviction manager: unable to evict any pods from the node"
```

The count drops from 13 images to 6. The log shows the collector starting with
"Attempting to delete unused images". DiskPressure is still True after the
reclaim, so the kubelet goes on to eviction. It can evict no Pod, because only
the critical Pods, kindnet and kube-proxy, are left on the node. So it logs
"unable to evict any pods from the node". The reclaim did not clear the
signal.

The lab then removes the drop-in and checks that the condition clears:

```bash
docker exec $W rm $DROPIN/50-imagegc.conf; restart_kubelet; nodecond DiskPressure False 90
```

<!-- gate: output -->
```
kubelet restarted: configz answers and the node reported Ready again after about 15s
DiskPressure=False after about 2s
```

### Step 10: the static CPU manager and the pod-resources API

The static CPU policy gives a Guaranteed Pod with whole-CPU requests exclusive
CPUs. Everything else shares the rest. The policy needs a CPU reservation
above zero, and this lab uses `reservedSystemCPUs`. It also turns on
`strict-cpu-reservation`, which the static CPU manager section above explains.
The [CPU management page][r7] gives the policy rules. The drop-in
`30-cpu.conf` sets the policy and the reserved CPU. The node's state file
still holds the `none` policy from before the change.

The next restart is deliberate. The lab restarts the kubelet with the new
policy and the old state file still in place, to show the failure the
documentation warns about. One command prints the drop-in and the state file,
restarts the kubelet, reads its state and finds the log line:

```bash
cat 30-cpu.conf; docker exec $W cat /var/lib/kubelet/cpu_manager_state; echo
docker exec $W systemctl restart kubelet; sleep 15; docker exec $W systemctl is-active kubelet
docker exec $W sh -c 'journalctl -u kubelet --no-pager | grep "differs from state checkpoint" | tail -1' | sed -E 's/^.*(could not restore state.*)$/\1/' | cut -c1-260
```

<!-- gate: output -->
```
apiVersion: kubelet.config.k8s.io/v1beta1
kind: KubeletConfiguration
cpuManagerPolicy: static
cpuManagerPolicyOptions:
  strict-cpu-reservation: "true"
reservedSystemCPUs: "0"
{"policyName":"none","defaultCpuSet":"","checksum":1353318690,"data":"{\"policyName\":\"none\",\"defaultCpuSet\":\"\"}","dataChecksum":3028111495}
activating
could not restore state from checkpoint: configured policy \"static\" differs from state checkpoint policy \"none\", please drain this node and delete the CPU manager checkpoint file \"/var/lib/kubelet/cpu_manager_state\" before restarting Kubelet"
```

The kubelet stays in `activating` and does not come up. The log line names the
cause: the configured policy `static` differs from the checkpoint's `none`. The
message asks for a drain and for the checkpoint file to be deleted. This
recording shows the stop, delete and start steps and no drain, because the node
is a throwaway lab node. On a real node the drain comes first. The documented
fix is to stop the kubelet, delete the state file and start it again. The lab
runs the stop and the delete in one command, then restarts, and reads the
effective config, the new state file and the Allocatable block:

```bash
docker exec $W sh -c 'systemctl stop kubelet; rm /var/lib/kubelet/cpu_manager_state'
restart_kubelet
cfg -c '.kubeletconfig | {cpuManagerPolicy, cpuManagerPolicyOptions, reservedSystemCPUs}'
docker exec $W cat /var/lib/kubelet/cpu_manager_state; echo
res | grep -A3 Allocatable
```

<!-- gate: output -->
```
kubelet restarted: configz answers and the node reported Ready again after about 15s
{"cpuManagerPolicy":"static","cpuManagerPolicyOptions":{"strict-cpu-reservation":"true"},"reservedSystemCPUs":"0"}
{"policyName":"static","defaultCpuSet":"1-3","checksum":1277645473,"data":"{\"policyName\":\"static\",\"defaultCpuSet\":\"1-3\"}","dataChecksum":451628864}
Allocatable:
  cpu:                3
  hugepages-2Mi:      0
  memory:             16077516Ki
```

The default CPU set is now `1-3`, and Allocatable CPU is 3. CPU 0 is out of
the shared pool because the drop-in sets `strict-cpu-reservation`. Without that
option, Burstable and BestEffort Pods could still run on CPU 0, though the lab
did not run it that way. Step 3 showed
Capacity CPU 4 and `kubeReserved` and `systemReserved` both null. This run
sets `reservedSystemCPUs` to `"0"`, and the output shows exactly that: one CPU
out of four is held back. The output does not show a `kubeReserved` value to
compare against, so this run says nothing more about how `reservedSystemCPUs`
replaces `kubeReserved`. The documentation says the count replaces the CPU
values of both, and the lab had already removed `10-reserve.conf` by this step.

Next the lab applies two Pods that differ only in name and resources, and waits
for them to be Ready:

```bash
diff guaranteed-cpu.yaml burstable-cpu.yaml
kubectl apply -f guaranteed-cpu.yaml -f burstable-cpu.yaml; kubectl -n $NS wait --for=condition=Ready pod --all --timeout=120s
```

<!-- gate: output -->
```
4c4
<   name: guaranteed-cpu
---
>   name: burstable-cpu
25c25
<       resources: {requests: {cpu: "2", memory: 64Mi}, limits: {cpu: "2", memory: 64Mi}}
---
>       resources: {requests: {cpu: 100m, memory: 32Mi}, limits: {memory: 64Mi}}
pod/guaranteed-cpu created
pod/burstable-cpu created
pod/burstable-cpu condition met
pod/guaranteed-cpu condition met
```

The Guaranteed Pod asks for `cpu: "2"` with equal requests and limits. The
Burstable Pod asks for `100m`, with no CPU limit. Both Pods carry the baseline
like `hog-low` above.

```bash
for p in guaranteed-cpu burstable-cpu; do echo "$p: $(kubectl -n $NS get pod $p -o jsonpath='{.status.qosClass}') $(kubectl -n $NS exec $p -- grep Cpus_allowed_list /proc/self/status)"; done
docker exec $W cat /var/lib/kubelet/cpu_manager_state; echo
```

<!-- gate: output -->
```
guaranteed-cpu: Guaranteed Cpus_allowed_list:   1,3
burstable-cpu: Burstable Cpus_allowed_list: 2
{"policyName":"static","defaultCpuSet":"2","entries":{"9a3c4407-a9bb-4a0e-8689-d0b8e5cf62a6":{"app":"1,3"}},"checksum":1431724227,"data":"{\"policyName\":\"static\",\"defaultCpuSet\":\"2\",\"entries\":{\"9a3c4407-a9bb-4a0e-8689-d0b8e5cf62a6\":{\"app\":\"1,3\"}}}","dataChecksum":2604848270}
```

The Guaranteed Pod got CPUs 1 and 3, and the Burstable Pod got CPU 2, the
shared pool that is left. The state file records the same assignment:
`defaultCpuSet` is now `2`, and the one entry is the Guaranteed Pod's
container with CPUs `1,3`. The cgroup view agrees:

```bash
for p in guaranteed-cpu burstable-cpu; do echo "$p: cpuset.cpus.effective $(ccat $p cpuset.cpus.effective)"; done
```

<!-- gate: output -->
```
guaranteed-cpu: cpuset.cpus.effective 1,3
burstable-cpu: cpuset.cpus.effective 2
```

The kubelet's pod-resources API reports the same assignment. The lab reads it
over the kubelet's socket from inside the node container, with grpcurl v1.9.4
and an `api.proto` pinned to kubelet tag v0.37.0. The file's sha256 is
`b261f07b951c6ae807c90a3137475733a105c085d3fee62ac62199e0d986c823`, and the
[api.proto at that tag][r8] is the source. The grpcurl [v1.9.4 release][r9] is
the tool.

```bash
docker exec p19-01-kubelet-worker sh -c "grpcurl -plaintext -unix -import-path /usr/local/share -proto api.proto -d {} /var/lib/kubelet/pod-resources/kubelet.sock v1.PodResourcesLister/List" | jq -c '.podResources[] | select(.namespace == "p19-01-lab") | {name, cpuIds: (.containers[0].cpuIds // [] | sort)}'
```

<!-- gate: output -->
```
{"name":"guaranteed-cpu","cpuIds":["1","3"]}
{"name":"burstable-cpu","cpuIds":[]}
```

`List` returns the exclusively allocated CPU IDs for each Pod. The Guaranteed
Pod has `1` and `3`, and the Burstable Pod has none.

```bash
docker exec p19-01-kubelet-worker sh -c "grpcurl -plaintext -unix -import-path /usr/local/share -proto api.proto -d {} /var/lib/kubelet/pod-resources/kubelet.sock v1.PodResourcesLister/GetAllocatableResources" | jq -c '{cpuIds: (.cpuIds | sort), memory: (.memory // [] | length)}'
```

<!-- gate: output -->
```
{"cpuIds":["1","2","3"],"memory":0}
```

`GetAllocatableResources` lists CPUs 1 to 3. CPU 0 is the reserved CPU, so the
pool the kubelet can hand out does not include it. The lab removes the Pods:

```bash
kubectl -n $NS delete pod --all --wait=true
```

<!-- gate: output -->
```
pod "burstable-cpu" deleted from p19-01-lab namespace
pod "guaranteed-cpu" deleted from p19-01-lab namespace
```

### Step 11: hugepages

A Pod that asks for hugepages asks for a node resource of its own. The node
must have pre-allocated the pages before it reports any capacity, and a Pod
requests them as `hugepages-<size>`, according to the [hugepages scheduling
page][r10]. Step 3 showed the worker reporting `hugepages-2Mi: 0` in both
Capacity and Allocatable. A kind node shares the host's kernel, so the pages
would have to come from the host, and the runner has none. The lab prints the
line again:

<!-- gate: output -->
```
the worker reports hugepages-2Mi: 0 (kind nodes share the laptop's kernel; the pages come from the host)
```

The word "laptop" is in the script's text, and the recording ran on a runner.
The step then applies a Pod that asks for hugepages. This is deliberate: the
node has none, so the scheduler must refuse it.

```bash
kubectl apply -f hugepages.yaml; sleep 8; kubectl -n $NS get events --field-selector reason=FailedScheduling,involvedObject.name=hugepages -o jsonpath='{.items[0].message}{"\n"}'
```

<!-- gate: output -->
```
pod/hugepages created
0/2 nodes are available: 1 Insufficient hugepages-2Mi, 1 node(s) had untolerated taint(s). preemption: 0/2 nodes are available: 2 Preemption is not helpful for scheduling.
```

The scheduler counts one node as short of `hugepages-2Mi` and the other as
blocked by an untolerated taint. The Pod is not scheduled. The recording does
not show the other branch of this step, the one where a Pod runs and its
`hugetlb.2MB.max` is read. That branch is not in the recording, so this
section does not claim it ran.

### Step 12: the footprint and cleanup

The lab sampled the memory of the two node containers every few seconds during
the run. The peak for the pair was 1412 MiB:

<!-- gate: output -->
```
peak memory of the two node containers, sampled every few seconds: 1412MiB
```

The table below is one sample taken at the end, not the peak. Its limit column
reads 15.33GiB for both containers. That is the runner's memory, and it means
the 900 MiB limit from step 7 no longer applies to the worker. The recording
does not print the `64g` value the script sets.

```bash
docker stats --no-stream --format 'table {{.Name}}\t{{.MemUsage}}\t{{.CPUPerc}}' $CP $W
```

<!-- gate: output -->
```
NAME                           MEM USAGE / LIMIT     CPU %
p19-01-kubelet-control-plane   579.8MiB / 15.33GiB   7.14%
p19-01-kubelet-worker          166MiB / 15.33GiB     0.92%
```

The lab also read the memory pressure stall information, which shows whether
tasks waited for memory. At this read, the averages were all zero:

```bash
cat /proc/pressure/memory
```

<!-- gate: output -->
```
some avg10=0.00 avg60=0.00 avg300=0.00 total=43461
full avg10=0.00 avg60=0.00 avg300=0.00 total=43294
```

The drop-in directory is left with one file. Steps 7 to 9 each removed their
drop-in when they finished:

```bash
docker exec $W ls $DROPIN
```

<!-- gate: output -->
```
30-cpu.conf
```

Last, the lab removes the namespace, the RuntimeClass and the priority classes.
The script starts the cluster's etcd with `--unsafe-no-fsync`, because a lab
cluster is disposable and the lab host's disk is slow. Never use that flag on a
cluster whose data you keep.

```bash
kubectl delete -f lab.yaml -f runtimeclass.yaml --ignore-not-found --wait=false
```

<!-- gate: output -->
```
namespace "p19-01-lab" deleted
serviceaccount "lab" deleted from p19-01-lab namespace
priorityclass.scheduling.k8s.io "p19-01-low" deleted
priorityclass.scheduling.k8s.io "p19-01-high" deleted
runtimeclass.node.k8s.io "p19-01-overhead" deleted
```

The recording ends there. The script also deletes the kind cluster when it
exits, but the recording does not show that delete, so this section does not
show it running.

## Cited, not run

Each item below is cited from a source and was not run in this lab. The reason
is given for each.

- **Memory Manager Static.** Source: [memory manager page][r11]. Reason: step 10
  changed the CPU manager policy only. It did not configure the memory
  manager.
- **Topology Manager alignment.** Source: [topology manager page][r12].
  Reason: no topology policy was set, and no NUMA layout was checked.
- **Pod-level resource managers.** Source: [v1.37 blog][r13] and the
  [KEP][r14]. Reason: the gate `PodLevelResourceManagers` is off by default,
  and this run did not set it.
- **Real hugepages and HugepageAwareEviction.** Source: the [hugepages
  scheduling page][r10] and the [HugepageAwareEviction gate][r15]. Reason: the
  worker reports 0 hugepages, so no real pages were used.
- **The positive hugepages branch.** Source: the lab script. Reason: the
  recording shows only the Pending branch. A Pod that runs and a read of
  `hugetlb.2MB.max` are not in the recording. To run it, reserve 2 MiB pages on
  the host first (`sudo sysctl vm.nr_hugepages=64`, then check
  `/proc/meminfo`), create the cluster, and rerun `labs/19-01.sh`; the script
  then takes its hugepages branch.
- **kubeReservedCgroup and systemReservedCgroup enforcement.** Source:
  [reserve compute resources page][r16]. Reason: this run set
  `reservedSystemCPUs` only. No reserved cgroup was created or enforced.
- **PIDPressure.** Source: [node-pressure eviction page][r1]. Reason: no
  `pid.available` threshold was set, and no PID pressure was produced.
- **The percent-based image GC loop.** Source: [garbage collection page][r5].
  Reason: kind sets `imageGCHighThresholdPercent` to 100, and this lab used
  the `imagefs` threshold instead.
- **A host-wide kernel OOM and SystemOOM.** Source: [OOM watcher source][r2]
  and the [Linux source][kmc]. Reason: step 7 made a cgroup OOM inside the
  node container only. No host-wide OOM occurred, so the `global_oom` form of
  the kernel line was not seen, and no `SystemOOM` event was recorded.
- **`memory.events.local`.** Source: the [cgroup v2 documentation][kcg].
  Reason: the lab read `memory.events` only, which is hierarchical.
- **A drop-in with one `evictionHard` key, with and without
  `mergeDefaultEvictionSettings`.** Source: the v1.37.0 [`server.go`][srv].
  Reason: the drop-ins in this run merged into kind's three keys only. The
  claim that a drop-in keeps the defaults of a file that sets no `evictionHard`
  is read from the source.
- **Which drop-in file names the kubelet skips.** Source: the v1.37.0
  [`server.go`][srv]. Reason: no backup-named file and no stale `.conf` copy
  was placed in the directory.
- **The static policy without `strict-cpu-reservation`.** Source: [CPU
  management policies][r7]. Reason: step 10 ran with the option on only.
- **`evictionMinimumReclaim`, `evictionMaxPodGracePeriod` and the soft grace
  period's timing.** Source: [node-pressure eviction page][r1]. Reason: step 6
  sets them, but the recording shows none of their effects and does not time
  the grace period.
- **List-valued drop-in merging.** Source: [kubelet config directory
  merging][r17]. Reason: the drop-ins in this run set scalar, struct and map
  fields only. No list field was merged.
- **kernelMemcgNotification.** Source: [KubeletConfiguration v1beta1
  reference][r6]. Reason: this run did not set it, so this section does not
  say what it changes on this node.
- **GKE and AKS formulas.** Source: the [GKE node sizing page][r18] and the
  [AKS node resource reservations page][r19]. Reason: nothing in this chapter
  runs on a managed cloud.
- **Graceful node shutdown.** Source: chapter
  [19.04](04-node-maintenance-and-failure.md), which reads the shutdown
  settings from a kubelet. Reason: the lab did not shut the node down.
- **The cluster delete on exit.** Source: the lab script. Reason: the
  recording ends before the delete, so its output is not shown.

[r1]: https://kubernetes.io/docs/concepts/scheduling-eviction/node-pressure-eviction/
[r2]: https://github.com/kubernetes/kubernetes/blob/v1.37.0/pkg/kubelet/oom/oom_watcher_linux.go
[r3]: https://kubernetes.io/docs/concepts/storage/ephemeral-storage/
[r4]: ../03-config-and-storage/03-volumes.md
[r5]: https://kubernetes.io/docs/concepts/architecture/garbage-collection/
[r6]: https://kubernetes.io/docs/reference/config-api/kubelet-config.v1beta1/
[r7]: https://kubernetes.io/docs/tasks/administer-cluster/cpu-management-policies/
[r8]: https://github.com/kubernetes/kubelet/blob/v0.37.0/pkg/apis/podresources/v1/api.proto
[r9]: https://github.com/fullstorydev/grpcurl/releases/tag/v1.9.4
[r10]: https://kubernetes.io/docs/tasks/manage-hugepages/scheduling-hugepages/
[r11]: https://kubernetes.io/docs/tasks/administer-cluster/memory-manager/
[r12]: https://kubernetes.io/docs/tasks/administer-cluster/topology-manager/
[r13]: https://kubernetes.io/blog/2026/09/15/kubernetes-v1-37-pod-level-resource-managers-beta/
[r14]: https://www.kubernetes.dev/resources/keps/5526/
[r15]: https://github.com/kubernetes/website/blob/main/content/en/docs/reference/command-line-tools-reference/feature-gates/HugepageAwareEviction.md
[r16]: https://kubernetes.io/docs/tasks/administer-cluster/reserve-compute-resources/
[r17]: https://kubernetes.io/docs/reference/node/kubelet-config-directory-merging/
[r18]: https://docs.cloud.google.com/kubernetes-engine/docs/concepts/plan-node-sizes
[r19]: https://learn.microsoft.com/en-us/azure/aks/node-resource-reservations

## How it works under the hood

The kubelet does three things this chapter depends on. It evicts Pods when the
node runs short, it adds a Pod's declared overhead to the Pod's cgroup, and it
writes the CPU placement it chose to a checkpoint file. Each one leaves
evidence on the node. This section ties the mechanism to the step that showed
it, and does not print the output again.

**The eviction loop.** The kubelet evaluates its signals on the
housekeeping interval, 10 seconds by default. A signal such as
`memory.available` is the node's capacity minus its working set, read from
cgroupfs, with inactive file cache excluded. Each pass compares the signal
with its thresholds. A met threshold sets a node condition and an event.
Before it evicts anything, the kubelet tries to reclaim node-level
resources: unused images first, then dead Pods and containers. Only when that
does not clear the signal does it rank the Pods and evict from the top of the
list. Then it waits for fresh stats before it decides again. Each stage left
a line in the recording:

- Step 6: the `EvictionThresholdMet` event, "Attempting to reclaim memory",
  then the `pods ranked for eviction` line, then the eviction.
- Step 9: `Attempting to delete unused images`, then `unable to evict any pods
  from the node`. The reclaim ran, did not clear the signal, and the only
  Pods left were critical.
- Steps 8 and 9: `cannot evict a critical pod` for kindnet and kube-proxy.

**The ranking.** The kubelet does not use QoS class to order victims. In step 6
the ranking line listed `hog-low`, `hog-high`, kube-proxy, `guaranteed-ok`,
`burstable-ok` and kindnet. Both hogs were over their 16Mi request, so they came
first, and `hog-low` came before `hog-high` because its priority was lower.
`guaranteed-ok` and `burstable-ok` survived because they were never the
first candidates, and the kubelet stopped after one eviction. The list is a
ranking, not a kill order, and the hard phase showed a different order from the
priority rule (step 6).

**The overhead path.** Step 5 follows one Pod's overhead through three places.
The RuntimeClass admission controller copies `overhead.podFixed` into
`spec.overhead`. The scheduler adds it to the Pod's requests when it checks
whether the node fits: the worker had 15216Mi allocatable and 50Mi requested,
a request of 15134Mi fitted, and the same request with 64Mi of overhead was
refused with `Insufficient memory`. The kubelet adds it to the Pod's cgroup:
`memory.max` was 268435456 for the Pod with the class against 201326592 for the
one without, the same 64Mi apart.

**The nested cgroup paths.** On kind the kubelet runs with `cgroupRoot` set to
`/kubelet` and the systemd cgroup driver, and the whole tree sits under the
kind node container's own scope. The paths in step 7 read like this, with the
container ID shortened by the `sed` in the command:

```text
/system.slice/docker-<id>.scope                   the node container
  /kubelet.slice/kubelet-kubepods.slice           all Pods
    /kubelet-kubepods-<qos>.slice                 the QoS class
      /kubelet-kubepods-<qos>-pod<uid>.slice      one Pod
        /cri-containerd-<id>.scope                one container
```

**Why the kernel line tells the two OOMs apart.** For a cgroup-scoped OOM the
kernel records in `oom_memcg` the cgroup whose limit was hit. A container that
passes its own limit sets it to its Pod's slice, the cgroup that carries
`memory.max`. In step 7 the Pod without a limit made the kernel set it to the
node container's own scope, an ancestor of every Pod slice, while the victim
sat in a Pod's BestEffort slice. That is the only route to a node-level kill
this lab has, because it limits the node container to 900 MiB. A global OOM on
a real host prints `global_oom` where `oom_memcg` would be. The node's
`memory.events` does not decide the case. Its fields are hierarchical, so a
kill at a container's limit counts at the node too, and `oom_kill` was already
2 before `oom-node` ran. The `SystemOOM` event did not appear, which fits the
rule that the kubelet records it only for an OOM not scoped to a cgroup. A
global OOM would raise it even for a container victim. The full tree, with the
knobs at each level, is in chapter
[19.02](02-cgroups-throttling-and-pressure.md).

**The CPU manager checkpoint.** The static policy writes its state to
`/var/lib/kubelet/cpu_manager_state`. The file holds the policy name, the
shared pool and each container's exclusive CPUs. In step 10 the old file said
`none`, and the kubelet refused to start with the new policy. After the file was
deleted, the new one had `defaultCpuSet` `1-3`, with CPU 0 reserved and,
because of `strict-cpu-reservation`, kept out of the pool. With two
Pods running, `entries` held the Guaranteed container's `1,3` and
`defaultCpuSet` fell to `2`.

**How the drop-in merge yields configz.** The kubelet reads its main
configuration, then each `.conf` in the drop-in directory in file-name order.
Structs and scalars are overridden field by field, lists are replaced whole,
and maps merge key by key. Validation runs on the final result. In step 4 the
drop-in held `evictionHard.memory.available` only. `configz` showed it next to
the three keys kind wrote, because the map merged key by key. The file you
meant to write and the configuration the node reports are two different
things, and `configz` is the one to check after any change.

## Production notes

> **In production:** reserve by formula, not by guess. The managed clouds
> publish theirs. GKE sets tiered kube-reserved memory: 255 MiB under 1 GiB,
> then 25% of the first 4 GiB, 20% of the next 4 GiB, 10% of the next 8 GiB,
> 6% of the next 112 GiB, and 2% above 128 GiB. From 1.36.6-gke.1146000 and
> 1.37.2-gke.1325000, GKE takes the lower of that and 15 MiB times the maximum
> Pods per node plus a base of 500 MiB on COS or 700 MiB on Ubuntu. GKE adds
> 100 MiB for the eviction threshold. Its CPU reservation is 6% of the first
> core, 1% of the next, 0.5% of the next two and 0.25% above four. From those
> same versions the CPU reservation is capped at 1 vCPU on standard,
> non-fractional instances. Source: [GKE node sizing][r18]

> **In production:** AKS from version 1.29 sets a hard eviction rule of
> `memory.available<100Mi`. Before 1.29 it was 750Mi. Its kube-reserved
> memory is the lesser of 20 MB times the maximum Pods per node plus 50 MB,
> and 25% of node memory. Its kube-reserved CPU is 60, 100, 140, 180, 260,
> 420 and 740 millicores for 1, 2, 4, 8, 16, 32 and 64 cores. Source:
> <https://learn.microsoft.com/en-us/azure/aks/node-resource-reservations>

> **In production:** reserved resources and requests set the sizing of a node
> pool together. [06.06][c0606] shows how to derive right-sized requests from
> observed use, and an under-requested Pod is the first to be evicted.

> **In production:** never test an eviction threshold on a production node. The
> lab's own run shows how fast a threshold bites: `MemoryPressure` was `True`
> about 26 seconds into the wait after the two small hogs were Ready. Change one
> node at a time, restart its kubelet, and compare its `configz` with what you
> meant to set before you move on to the next node.

> **In production:** a CPU manager policy change needs a drain. The kubelet's
> own error asks for it: drain the node and delete the checkpoint file before
> restarting. Drain the node, stop the kubelet, delete the state file, start
> the kubelet, then uncordon the node.

> **In production:** keep the drop-in directory to the `.conf` files you mean
> to run. The kubelet merges every file whose name ends in `.conf`, in the
> directory and its subdirectories, and skips the other names (v1.37.0
> [source][srv]). The blog that announced GA warns that backup or temporary
> files left in the directory may be processed. The risk the source leaves is
> a stale copy that still ends in `.conf`, such as `10-eviction-old.conf`: it
> is merged. That the directory should be root-writable only is this chapter's
> recommendation, by analogy with the permission checks on the kubelet config
> file in [05.06](../05-security/06-control-plane-and-node-hardening.md)
> (CIS 4.1.9). The post does not say it, and the lab did not check the
> directory's permissions. Do not edit a drop-in in place with an editor that keeps a copy
> next to it. Write a new file and move it into place. Source: [the drop-in
> directory GA post][x2]

> **In production:** kubeadm overwrites `/var/lib/kubelet/config.yaml` on
> upgrade. The cluster-wide settings live in the `kubelet-config` ConfigMap in
> `kube-system`, and that is what the file is written from. The kubeadm
> reconfiguration page does not mention the drop-in directory, so after an
> upgrade check that your drop-ins still apply, using `configz`. Source: [the
> kubeadm reconfigure page][x4]

## Quick Reference

In these commands `$NODE` is the node's name, which is also the container name
on kind, `$POD` is a Pod and `$NS` its namespace.

Read a node's effective configuration. The endpoint is
`/api/v1/nodes/<node>/proxy/configz`, and the JSON has a `kubeletconfig` key
with the merged result:

```bash
kubectl get --raw /api/v1/nodes/$NODE/proxy/configz | jq '.kubeletconfig | {evictionHard, kubeReserved, systemReserved, cpuManagerPolicy}'
```

The lab reads the same endpoint through its own helper, `cfg`.

Describe a node for its capacity, allocatable and conditions, and for the
requests of the Pods on it:

```bash
kubectl describe node $NODE
```

Read a Pod's status. Evicted Pods show `Failed` and `Evicted`:

```bash
kubectl -n $NS get pod $POD -o json | jq '.status | {phase, reason, message}'
```

Find the last OOM kill that the kernel logged. Run it on the node. On kind
the node is a container, so reach it with `docker exec`:

```bash
docker exec $NODE dmesg | grep 'oom-kill:constraint' | tail -1 | grep -oE '(oom_memcg=[^,]*|global_oom),task_memcg=[^,]*' | sed -E 's/[0-9a-f]{64}/<id>/g'
```

A Pod slice in `oom_memcg` means a container hit its own limit. An ancestor
scope, or `global_oom`, means node-level. Read the node's memory event
counters too, but not as a verdict. The counters are hierarchical, so
`oom_kill` on the node rises for a kill at a container's limit as well. A jump
in `max` shows the node scope pressing on its limit (38 to 1772 in step 7).
`memory.events.local` counts only the cgroup's own events, and the lab did not
read it:

```bash
docker exec $NODE cat /sys/fs/cgroup/memory.events
```

Read the pod-resources API from inside the node. It lists exclusive CPU IDs
and devices for each Pod. It is a node-local socket that no workload Pod
should mount:

```bash
docker exec p19-01-kubelet-worker sh -c "grpcurl -plaintext -unix -import-path /usr/local/share -proto api.proto -d {} /var/lib/kubelet/pod-resources/kubelet.sock v1.PodResourcesLister/List" | jq -c '.podResources[] | select(.namespace == "p19-01-lab") | {name, cpuIds: (.containers[0].cpuIds // [] | sort)}'
```

Change the CPU manager policy. Drain the node first, then:

1. Drain the node with `kubectl drain`, and confirm no workload Pods remain.
2. Stop the kubelet.
3. Delete `/var/lib/kubelet/cpu_manager_state`.
4. Write the drop-in with `cpuManagerPolicy: static` and a CPU reservation
   above zero. Static needs a reservation, from `reservedSystemCPUs`,
   `kubeReserved` or `systemReserved`.
5. Start the kubelet, check `configz`, then uncordon the node.

The lab runs steps 2 and 3 as one command, on the kind worker:

```bash
docker exec $NODE sh -c 'systemctl stop kubelet; rm /var/lib/kubelet/cpu_manager_state'
```

A drop-in skeleton. Name the file for its order, such as `20-eviction.conf`,
and keep it to the fields it changes. It starts with `apiVersion:
kubelet.config.k8s.io/v1beta1` and `kind: KubeletConfiguration`, and the
fields follow. This is a KubeletConfiguration file, not a Pod, so it has no Pod
template and no baseline to carry. The kubelet reads it, and `kubectl` does
not apply it. The skeleton shows the fields after the header:

```text
evictionSoft:
  memory.available: "<value you measured>"
evictionSoftGracePeriod:
  memory.available: <duration>
evictionHard:
  memory.available: "<value you measured>"
evictionPressureTransitionPeriod: <duration>
```

The three deaths, in short form:

| Death | Who chose it | Pod status | Node evidence |
|---|---|---|---|
| A container passes its own memory limit | The kernel, inside the Pod's cgroup | `OOMKilled`, exit 137 | `oom_memcg` is the Pod's slice |
| The kubelet evicts the Pod | The kubelet, at a threshold | `Failed`, reason `Evicted` | `EvictionThresholdMet` event and the ranking log |
| The node container runs out | The kernel, at the node scope | `OOMKilled`, exit 137, no limit needed | `oom_memcg` is an ancestor scope, or the line says `global_oom` |

Checklist before a change reaches a production node:

- [ ] The threshold or reservation was computed from the node's own memory
      and CPU, not copied from a sample.
- [ ] The change was written as a new `.conf` file in the drop-in directory,
      with no stale copy that still ends in `.conf` beside it.
- [ ] The drop-in directory is writable by root only.
- [ ] `configz` on the node shows the value you intended.
- [ ] One node was changed first, and its evictions were watched for a full
      cycle before the next node.
- [ ] A CPU manager policy change was made on a drained node, with the state
      file removed first.
- [ ] After any kubeadm upgrade, `configz` was checked again.

## Test your understanding

1. The worker has 15216Mi allocatable and 50Mi already requested. A Pod asks
   for 15134Mi, and its RuntimeClass adds 64Mi of overhead. Does it fit?
   Which field does a Pod that asks for `hugepages-2Mi` count against?

    <details><summary>Show answer</summary>

    The room left is 15216Mi minus 50Mi, which is 15166Mi. The 15134Mi request
    fits by itself, but with the 64Mi overhead it needs 15198Mi, so the scheduler
    refuses it with `Insufficient memory`. Allocatable memory is capacity minus
    the reservations, the hard eviction thresholds and any pre-allocated
    hugepages. A Pod that asks for `hugepages-2Mi` counts against that hugepage
    line, which is its own field, not against memory.

    </details>

2. A Pod shows `OOMKilled` with exit code 137, and it has no memory limit.
   Which two pieces of evidence say the node killed it, not the Pod? Why is
   the node's `oom_kill` counter not one of them?

    <details><summary>Show answer</summary>

    First, the Pod has no memory limit, so it had no `memory.max` of its own to
    reach. Second, `oom_memcg` in the kernel's kill line names the node
    container's own scope, `/system.slice/docker-<id>.scope`, an ancestor of the
    Pod slices, and not a Pod slice. On a real host's global OOM the line says
    `global_oom` instead. The node's `memory.events` is not evidence, because its
    fields are hierarchical: `oom_kill` also rises for a kill at a container's
    limit, and the recording shows it at 2 before `oom-node` ran. No
    `SystemOOM` event here means the kill was cgroup-scoped. A `SystemOOM` event
    would point to a global OOM.

    </details>

3. In step 6, `hog-low` went first. Why did `guaranteed-ok` and
   `burstable-ok` survive? In the hard phase `hog-high` went before `hog-hard`,
   which has no PriorityClass. What can you conclude from that one order?

    <details><summary>Show answer</summary>

    Both hogs were over their request, and `hog-low` had the lower priority, so
    it ranked first. The kubelet stopped after that one eviction, and
    `MemoryPressure` cleared. `guaranteed-ok` and `burstable-ok` were not over
    their requests, so they ranked behind the hogs and the pressure cleared before
    the kubelet reached them. The hard-phase order proves little. It is consistent
    with the kubelet's 10 s polling and stale stats, because the figures in each
    message are the kubelet's last reading, not the live value. The recording does
    not isolate the cause, so do not state a rule from it.

    </details>

4. Security: who can write the drop-in directory, what can a `.conf` file
   there change, and how would you notice a change you did not make?

    <details><summary>Show answer</summary>

    Anyone who can write the directory changes the kubelet's configuration at its
    next restart, so it should be writable by root only. That last point is this
    chapter's recommendation, not an upstream rule, and the lab did not check the
    directory's permissions. A `.conf` file can set
    any KubeletConfiguration field. This chapter's examples are eviction
    thresholds, reservations and the CPU manager policy, and each one changes what
    the node admits or evicts. To notice a change, compare `configz` with the
    configuration you intended, not with the file you believe is there. Look for
    stale copies that still end in `.conf`, since the kubelet merges them. The
    blog also warns about backup and temporary files, but the v1.37.0 source skips
    names that do not end in `.conf`.

    </details>

5. Security: why does the pod-resources socket stay out of untrusted Pods?

    <details><summary>Show answer</summary>

    `List` on `/var/lib/kubelet/pod-resources/kubelet.sock` returns the exclusive
    CPU IDs, devices, memory and hugepages of each Pod. A Pod that can reach it sees
    where its neighbours run and which devices they hold. Reaching the socket takes
    a `hostPath` mount of the kubelet's directory, and the [Pod Security
    Standards][x7] forbid `hostPath` volumes at the baseline and restricted levels.
    Keep the socket out of any Pod that is not a trusted node agent.

    </details>

6. You restart the kubelet with `cpuManagerPolicy` changed to `static`, and
   the old state file is still in place. What happens, and what is the safe
   order?

    <details><summary>Show answer</summary>

    The kubelet refuses to start, because the checkpoint records the `none`
    policy. The safe order is to drain the node, stop the kubelet, delete
    `/var/lib/kubelet/cpu_manager_state`, start the kubelet with the new policy,
    check `configz`, and uncordon the node. Static also needs a CPU reservation
    above zero, such as `reservedSystemCPUs`.

    </details>

7. What does overhead change for the scheduler, for the Pod's cgroup, and
   for ResourceQuota? For which runtimes does it apply?

    <details><summary>Show answer</summary>

    The scheduler adds overhead to the Pod's summed requests when it checks fit,
    so a Pod can fail to schedule that would otherwise fit. The kubelet includes
    overhead in the Pod's cgroup, so `memory.max` and `cpu.weight` rise, as step 5
    showed. ResourceQuota counts it. Overhead is not taken from the containers.
    The RuntimeClass declares it for its `handler`, so it applies to whatever
    runtime that handler names. The lab's `runc` handler declares 100m and 64Mi.
    Measure the cost on your own runtime and nodes, and do not copy this number.

    </details>

## Further reading

- **Lukša, _Kubernetes in Action_ 2e, ch.20: resource management**: requests,
  limits, QoS and eviction.
  [01.03](../01-core-workloads/03-resources-and-qos.md) cites it for the same
  topic.
- **Ibryam & Huß, _Kubernetes Patterns_ 2e: *Predictable Demands* (ch.2)**:
  why declared resource needs are the base for reserving node resources.
  01.03 cites it too.
- Official: the KubeletConfiguration reference,
  <https://kubernetes.io/docs/reference/config-api/kubelet-config.v1beta1/>.
- Official: node-pressure eviction, [node-pressure eviction][r1].
- Official: reserving compute resources, [reserving compute resources][r16].
- Official: the kubelet's drop-in configuration,
  <https://kubernetes.io/docs/tasks/administer-cluster/kubelet-config-file/>.
- Official: CPU management policies, [CPU management policies][r7].
- Official: Pod overhead,
  <https://kubernetes.io/docs/concepts/scheduling-eviction/pod-overhead/>.

[srv]: https://github.com/kubernetes/kubernetes/blob/v1.37.0/cmd/kubelet/app/server.go
[kmc]: https://github.com/torvalds/linux/blob/master/mm/memcontrol.c
[kcg]: https://docs.kernel.org/admin-guide/cgroup-v2.html
[x1]: https://kubernetes.io/docs/tasks/administer-cluster/kubelet-config-file/
[x2]: https://kubernetes.io/blog/2025/12/22/kubernetes-v1-35-kubelet-config-drop-in-directory-ga/
[x3]: https://www.kubernetes.dev/resources/keps/3983/
[x4]: https://kubernetes.io/docs/tasks/administer-cluster/kubeadm/kubeadm-reconfigure/
[x5]: https://kubernetes.io/docs/concepts/scheduling-eviction/pod-overhead/
[x6]: https://kubernetes.io/docs/concepts/containers/runtime-class/
[x7]: https://kubernetes.io/docs/concepts/security/pod-security-standards/
[c0803-7]: ../08-day-2-operations/03-troubleshooting-playbook.md#7-oomkilled-diagnosed-not-induced
[c1210]: ../12-kubernetes-for-machine-learning/10-securing-agents-and-mcp-servers.md
[c0606]: ../06-production-readiness/06-capacity-and-cost.md
