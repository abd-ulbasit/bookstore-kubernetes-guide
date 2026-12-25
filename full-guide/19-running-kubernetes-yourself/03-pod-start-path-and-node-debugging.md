# The Pod start path, the container runtime and node debugging

> Every step a Pod takes from "scheduled" to "ready", the component that owns
> each, and what each one's failure looks like in the status, the events and
> `crictl` on the node. Then the OCI spec a container really got, static and
> mirror Pods, the tools a node needs that its image does not ship, and how
> containerd finds a registry mirror.

**Estimated time:** ~45 min read · ~25 min hands-on (the lab is scripted, and
the recording took about 19 minutes on the lab host)

**Prerequisites:** [00.05, node components][p00-05] (the start sequence this
chapter runs) · [08.03, the troubleshooting playbook][p08-03] (the API-side
triage and the `node-debug` namespace) · [19.01, the kubelet][p19-01] (the
drop-in directory used in step 24b) · [01.01, Pods][p01-01] (the baseline)

**You'll know after this:**

- name the component that owns each step of a Pod start, and read the step
  off a status and an event
- reproduce seven start failures and a broken CNI file on a node, and say
  which `crictl` command shows each
- tell `CreateContainerConfigError` (no container exists) from `StartError`
  (runc failed) and from an exit code (the app failed)
- read the OCI runtime spec of a container and compare its user,
  capabilities, seccomp profile and mounts with the Pod spec
- run a static Pod, read its mirror Pod, and say why deleting the mirror does
  nothing
- enter a container's network and PID namespaces from a debug Pod and capture
  packets and system calls that the container's image cannot
- configure a containerd registry mirror with `hosts.toml`, read the mirror's
  log, and say what the kubelet's `serializeImagePulls` and
  `maxParallelImagePulls` change
- read the three limits a Pod meets without an OOM kill (process IDs, open
  files, ephemeral ports) from the kernel's counters and the errno

<!-- tags: pod-start, containerd, crictl, cni, static-pods, mirror-pods,
nsenter, tcpdump, strace, registry-mirror, hosts-toml, kubectl-debug,
pids-limit, nofile, sysctls -->

## Why this exists

[08.03](../08-day-2-operations/03-troubleshooting-playbook.md) finds the
failing Pod with `describe` and the event text. That covers most triage, but
the events stop at the kubelet's summary. The reason `FailedCreatePodSandBox`
says that a sandbox could not be made, and the text sometimes names the plugin
(step 15 shows one that does). It does not say which CNI file containerd
chose, what is in `/etc/cni/net.d` and `/opt/cni/bin`, or whether containerd
failed before it called a plugin at all. A `FailedMount` or a pull error says
nothing about the runtime's own state either. Answering that takes the node.

This chapter opens the node. The lab runs on a kind worker, which is a
container you can enter. Its image is `kindest/node` v1.37.0, with crictl
1.36.0, containerd 2.3.4 and runc 1.4.3, created by kind v0.33.0. The lab
reads the runtime's state with crictl, looks into a Pod's namespaces with
nsenter and reads the containerd and kubelet logs with journalctl. The node
image has `ctr`, `nsenter`, `ip`, `ss`, `journalctl` and `dmesg`. It has no
`tcpdump`, `strace`, `perf` or `bpftrace`, so the lab runs `tcpdump` and
`strace` from a debug Pod, and only cites `perf` and `bpftrace`.

The node-level section of [08.03][p08-03-nl] is the runbook for a node that is
not Ready. Its failures A, B and C (`ImagePullBackOff`, `CrashLoopBackOff` and
a failing readiness probe) are triaged there and are not repeated here. This
chapter goes one layer lower, to the handoffs that run before a container's
process exists. [00.05](../00-foundations/05-node-components.md) has the full
sequence diagram of a Pod starting on a node, and this chapter does not copy
it. The `exec format error` callout in [00.02][p00-02] is induced here, on
purpose, so you can read its event. Signal handling and PID 1 are in
[01.02](../01-core-workloads/02-health-and-lifecycle.md), and are linked, not
repeated.

Every step of the lab runs in a cluster that you own. Nothing here changes a
production node, and the debug Pod is created only in a namespace that the
lab labels as privileged.

## Mental model

Five owners do the work:

- **The kubelet decides.** It watches the Pods bound to its node, mounts their
  volumes, builds each container's config from the spec and from the
  ConfigMaps and Secrets it reads, and asks the runtime for each step. It
  reports the result as Pod conditions and as events.
- **containerd acts.** It is the CRI runtime. When the kubelet calls it through
  CRI, it makes the Pod sandbox, pulls images and creates containers.
- **The CNI plugin wires the network.** containerd calls the plugin with the
  sandbox's network namespace. The plugin adds the interface and the address
  to it, using the CNI operations (ADD, DEL, CHECK and the rest) defined in the
  [CNI specification][cni-spec].
- **runc starts the process.** It takes the container's config and creates the
  process with the namespaces, cgroups and mounts that the
  [OCI runtime spec][oci-spec] describes.
- **The kernel runs it.** The kernel enforces the namespaces, the cgroup
  limits and seccomp, and it runs the binary. When the kernel refuses the
  binary, runc reports the refusal.

Four orderings matter when you read a failure. The volumes come before the
sandbox. In `SyncPod` in [`pkg/kubelet/kubelet.go`][kl-syncpod] the kubelet
calls `volumeManager.WaitForAttachAndMount` first and only then calls the
runtime's `SyncPod`, which creates the sandbox, so a Pod stuck on
`FailedMount` has no sandbox yet. [00.05][p00-05] draws the same order. The
sandbox comes before the containers: the network is wired into the sandbox
and the containers join it afterwards. The image comes before the container. The
config is built before `CreateContainer` is called, which is why
`CreateContainerConfigError` can show up while the runtime has not created
anything yet: the kubelet failed to build the config, so the runtime was never
asked. Probes come last, and [08.03][p08-03] owns them.

Each failure belongs to exactly one owner, and the event reason names the
step. The kubelet's reason strings include `FailedCreatePodSandBox`,
`FailedMount`, `Pulling`, `Pulled`, `Failed`, `BackOff` and
`ErrImageNeverPull`, and the event text carries the rest ([kubelet events
source][ev-src]). A status such as `ContainerCreating` says that the start is
not finished. It does not say which step is stuck. The event does.

The conditions give the order of progress. `PodScheduled` is set when a node
is bound. For a Pod with no init containers, the kubelet also sets
`Initialized` at that point, before it creates the sandbox (step 5 shows both
at the same second). `PodReadyToStartContainers` follows once the volumes are
mounted, the sandbox exists and the network is configured. `ContainersReady`
and `Ready` come last. A Pod with init containers sets `Initialized` only
when they finish. The [Pod lifecycle page][pod-lifecycle] lists the
conditions, and marks `PodReadyToStartContainers` stable for v1.37.

## Threats and controls

The threats here sit on the node, in the handoffs between the owners above.
Each row is a path that skips the Pod-level controls of Part 05 or the
cluster's admission. The control column names what this chapter teaches.

| Threat | Control this chapter teaches | Where it goes deeper |
|---|---|---|
| A node shell is root-equivalent | A debug Pod only in a namespace that is registered as privileged in the exceptions registry, and refused in `restricted` (shown in step 18) | [08.03](../08-day-2-operations/03-troubleshooting-playbook.md#node-level-debugging), [00.08](../00-foundations/08-security-foundations.md) |
| A runtime socket or a hostPath mount reaches every container on the node | No hostPath volume and no runtime socket in a workload. The Baseline Pod Security level forbids hostPath | [05.02](../05-security/02-pod-security.md) |
| An image comes from an unexpected registry | Pin by digest, and route pulls through a mirror that lists the upstream as `server`, so the mirror is never the only source. A digest names the content, and the OCI distribution spec says clients should verify a fetched manifest or blob against the digest they asked for. Whether containerd does so with a mirror serving a wrong blob was reasoned, not run (see Cited, not run) | [OCI distribution spec][oci-dist], [containerd hosts.md][cd-hosts] |
| An image already on the node is used without the credentials that pulled it | Cited, not run: `KubeletEnsureSecretPulledImages` (beta since v1.35, on by default) and the kubelet's `imagePullCredentialsVerificationPolicy`, whose default is `NeverVerifyPreloadedImages` | [Kubernetes images page][images] |
| A static Pod manifest dropped on a node runs without the API's admission | Limit who can write to the static Pod directory. The API server only sees the mirror Pod the kubelet creates afterwards (step 17) | [05.06](../05-security/06-control-plane-and-node-hardening.md), [19.05](05-control-plane-failure-drills.md) |
| One Pod forks without bound and starves the other Pods on its node | Set `podPidsLimit` on the kubelet, so one Pod hits a cap first. The open-file and port limits stay inside one process or one Pod | steps 20d to 20g, [01.03](../01-core-workloads/03-resources-and-qos.md#threats-and-controls), [19.01](01-kubelet-configuration-and-eviction.md) |

Two notes on the table. The static Pod row is the one a reviewer most often
misses, because the file on disk is the whole interface: the kubelet reads it
and nothing submits it for admission. In step 17 the mirror Pod was created in
a `restricted` namespace and the manifest met `restricted`; the lab did not
try a manifest that violates it, and does not claim more than that. The image rows are about trust in the bytes. A
digest answers whether the content is the content you pinned, and a mirror's
TLS and credentials answer who may read it. Step 22 and the production notes
take the mirror side.

## Diagrams

### The start path and who owns each step (Mermaid)

Each numbered box is one step, with its owner and the condition it sets. The
dotted edge from a box is the failure that step can produce. Every failure
edge names the event reason or the status a reader will see.

```mermaid
flowchart TD
    s1["1. Bind the Pod to a node<br/>owner: kube-scheduler<br/>condition: PodScheduled"]
    s2["2. Mount the volumes<br/>owner: kubelet"]
    s3["3. Create the Pod sandbox<br/>owner: containerd, through CRI"]
    s4["4. Wire the sandbox network<br/>owner: CNI plugin<br/>condition: PodReadyToStartContainers"]
    s5["5. Init containers finish (only if the Pod has any)<br/>owner: kubelet<br/>condition: Initialized"]
    s6["6. Pull each image<br/>owner: containerd, through CRI"]
    s7["7. Build the container config<br/>owner: kubelet"]
    s8["8. Create and start the process<br/>owner: runc"]
    s9["9. The process runs<br/>owner: kernel"]
    s10["10. Readiness passes<br/>owner: kubelet<br/>conditions: ContainersReady, Ready"]

    s1 --> s2 --> s3 --> s4 --> s5 --> s6 --> s7 --> s8 --> s9 --> s10

    s1 -.-> f1["no node fits: PodScheduled False"]
    s2 -.-> f2["FailedMount: ConfigMap or Secret missing, no sandbox yet"]
    s3 -.-> f3["FailedCreatePodSandBox: runtime error"]
    s4 -.-> f4["FailedCreatePodSandBox: CNI plugin missing or refused"]
    s6 -.-> f6["ErrImagePull, ImagePullBackOff"]
    s7 -.-> f7["CreateContainerConfigError: key missing"]
    s8 -.-> f8["container exits 255; the log says exec format error"]
    s9 -.-> f9["process exits: BackOff, CrashLoopBackOff"]
    s10 -.-> f10["readiness probe fails: Ready False"]
```

Read the diagram from the top. A Pod that reaches box 10 with no failure edge
has passed every owner. A Pod that stops at any box has a failure owned by
that box, and the owner is the only place to look first. The sandbox and CNI
steps are separate boxes on purpose: both produce `FailedCreatePodSandBox`,
and the event text is what tells the runtime's failure from the plugin's.
The volumes come first because the kubelet mounts them before it asks for a
sandbox. Box 5 is a no-op for a Pod without init containers.

### Which step a status points at (ASCII)

The map from a status or event to the box that owns it. The full taxonomy,
with the next command for each row, is in [the taxonomy
table](#the-taxonomy-from-status-and-event-to-step-and-next-command) after
the failures.

```text
Status or event                     Box   Owner            Where to read
----------------------------------  ----  ---------------  ----------------
Pending, PodScheduled False         1     kube-scheduler   steps 8 and 9
ContainerCreating, FailedMount      2     kubelet          steps 10, 14b
event FailedCreatePodSandBox        3, 4  containerd, CNI  steps 15, 15b
ErrImagePull, ImagePullBackOff      6     containerd       08.03 failure A
CreateContainerConfigError          7     kubelet          steps 12, 12b
exit 255, log: exec format error    8     runc, kernel     step 13, 00.02
BackOff, CrashLoopBackOff           9     the process      08.03 failure B
Running, Ready False                10    kubelet          08.03 failure C
```

A status is a summary, and the owner is the step where the summary was
made. Read the event for the step, then read the owner's own log for the
cause. For a node-side cause, that log is the kubelet's journal or
containerd's, and the next sections show how to read each one.

## Hands-on: starting Pods on a kind node and reading what the node did

**Run it with its script.** The blocks below show what
[labs/19-03.sh](../examples/security-lab/labs/19-03.sh) runs, so do not paste
them as they stand.
From the root of the repository:
`bash full-guide/examples/security-lab/labs/19-03.sh`.
Some steps come from a second and a third script, which the text below
names; each makes its own cluster:
`bash full-guide/examples/security-lab/labs/19-03-exhaustion.sh` and
`bash full-guide/examples/security-lab/labs/19-03-teach.sh`.

This lab starts Pods on a kind cluster of its own and reads each start from
two ends. The API shows what the kubelet reported, as events and conditions.
The node shows what containerd did: the sandbox, the image pull and the
container. The script runs 25 numbered steps, and the headings below give its
step numbers. It makes the cluster, prints each command before it runs it,
and deletes the cluster at the end. The output blocks are copied from its
recorded transcript. The commands call variables and helper functions that the
script defines, so read them as the script's steps and not as lines to paste
into a shell:

- `W` and `CP` are the worker and control-plane node containers, `NS` is
  `p19-03-start` and `DBG` is `p19-03-debug`.
- `st POD` prints a Pod's phase, node, container state, last exit, restart
  count and the conditions that are not True, as one JSON line. `ev POD`
  prints its events as type, reason, writer and message.
- `cid POD` prints the id of a Pod's first container from `crictl ps -a`, and
  `dx` runs its arguments inside the debug Pod of step 18.

A second script, `labs/19-03-exhaustion.sh`, adds steps 20b to 20g and 25b on
a cluster of its own. They are in the section after step 20, and they define
their own helpers there. A third script, `labs/19-03-teach.sh`, adds steps
13b to 13d and 23b to 23g on another cluster of its own. They sit under
steps 13 and 23, and in them `NS` and `W` name that cluster's namespace and
worker.

### Lab header

- **Tier:** A. One kind cluster, `p19-03-startpath`, with one control plane and
  one worker. The script makes the cluster and deletes it when it finishes.
  Run it only against clusters you own, on a machine where kind may create
  one. The script refuses to run when the Docker engine is remote (it checks
  `DOCKER_HOST` and the Docker context) or when a cluster of that name
  exists.
- **Versions:** Kubernetes v1.37.0 (the node image, pinned by digest), kind
  v0.33.0, kubectl v1.37.2, containerd 2.3.4, runc 1.4.3, crictl 1.36.0
  (step 2).
- **Namespaces:** `p19-03-start` enforces, audits and warns at `restricted`,
  with a default-deny NetworkPolicy and two allows. Every Pod carries the
  baseline from [01.01](../01-core-workloads/01-pods.md#baseline).
  `p19-03-debug` enforces `privileged` and keeps audit and warn at
  `restricted`. It holds one debug Pod, and it is registered in
  `security/namespace-exceptions.yaml` with its reason and an expiry of
  2027-06-30.
- **Script:** [labs/19-03.sh][script] (649 lines).
- **Evidence:** [evidence/19-03.txt][transcript] (1026 lines) is the captured
  transcript. Lines 1 to 594 record this script, lines 596 to 836 record the
  second script, below, and lines 839 to 1026 record the third script, below.
- **Touches:** the kind cluster, one Docker container, `p19-03-mirror`, on
  the `kind` network, and node files that the script removes again (a CNI
  file, a static Pod manifest, a kubelet drop-in). Nothing reaches a cloud
  account. Images come from Docker Hub.
- **Needs, if you run it yourself:** a host with a local Docker engine, `curl`,
  `jq` and `timeout` (GNU coreutils). The script downloads kind and kubectl at pinned releases and checks
  each against the published checksum (step 1). The lab was recorded on Linux
  only, and the kernel-log steps read the host's kernel. macOS has no
  `timeout` by default, and the script does not check for it, so run the
  lab on Linux.
- **Second script:** [labs/19-03-exhaustion.sh][script2] (403 lines), tier A,
  with its own kind cluster `p19-03-exhaustion` (one control plane, one
  worker). Its namespace is `p19-03-limits`, at `restricted`, with a
  default-deny NetworkPolicy, and there is no privileged namespace. It refuses
  a remote engine, and it edits the worker's kubelet with a drop-in file that
  the cluster's deletion removes. Its versions are the ones above: Kubernetes
  v1.37.0, containerd 2.3.4, kind v0.33.0 and kubectl v1.37.2. It ran on a
  GitHub-hosted runner, not on the lab host ([run][run-exh]), and its job took
  about 2.5 minutes. The two node containers peaked at 703.6 MiB. At the end
  the script deleted its cluster, and `kind get clusters` printed `No kind
  clusters found.`
- **Third script:** [labs/19-03-teach.sh][script3] (351 lines), tier A, with
  its own kind cluster, `p19-03-teach` (one control plane, one worker). Its
  namespace is also `p19-03-teach`, at `restricted`, with a default-deny
  NetworkPolicy, and there is no privileged namespace. It needs `docker
  buildx`, and it refuses a remote engine. It writes
  `/etc/containerd/certs.d/registry.k8s.io` on its worker and removes it
  again. It ran on a GitHub-hosted runner, not on the lab host
  ([run][run-teach]), and its job took about 2.5 minutes. The two node
  containers read 527.8 MiB and 138.7 MiB in one stats sample taken before the
  cleanup. That is not a peak, and the memory pressure averages read 0.00.

The lab runs etcd with `unsafe-no-fsync`, because the lab disk may be slow and
the cluster is disposable. That setting trades durability for speed,
so it is for a throwaway lab only.

The node image is `kindest/node` at
`sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5`.
Every other image is pinned by digest too, with the tag in the table:

| Image | Digest |
|---|---|
| `busybox:1.36` | `sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662` |
| `nicolaka/netshoot:v0.17` | `sha256:7c6d613e96cbd29bc74f2d1d35035eeb2ec5e7b1cfbbc3277bd697bc3db7b40a` |
| `registry:2` (reports 2.8.3) | `sha256:a3d8aaa63ed8681a604f1dea0aa03f100d5895b6a58ace528858a7b332415373` |
| `python:3.13.18-alpine` | `sha256:b47659d21a60135f52f162f9a9234784dcef99bdbaf6cd57c8486bfd0eddb29d` |
| `python:3.13.18-slim-trixie` | `sha256:168d3a5d10f2152f8e8d77b6843ac82c22a846cfefeef7afdf9aa630404e82a7` |
| `redis:8.6.10-alpine` | `sha256:5624857f9a20b7d187dcf8d14b2aa7a5e4bf853ffb8658ceb83b6dfa74d6ab22` |
| `nginxinc/nginx-unprivileged:1.31.7-alpine` | `sha256:b5047b9b76845eac124358373c6852377c52e4b05834a47647e955dd91cb8f1e` |
| `registry.k8s.io/pause:3.9` | `sha256:7031c1b283388d2c2e09b57badb803c05ebed362dc88d84b480cc47f72a21097` |

The digests were read on the recording host. A tag can move, and a digest
cannot, so check them again before you rely on them. The digest is the pin,
and some tags have moved since: on 2026-12-21 `python:3.13.18-alpine` and
`python:3.13.18-slim-trixie` pointed at newer builds than the digests in the
table, so a pull by tag returns different content than the table shows. The
`pause` digest is the third script's, and it was checked against
registry.k8s.io on 2026-12-23.

Memory and time. Over the run, the two node containers peaked at 1010.7 MiB,
sampled with a 4 second pause between samples. At the end, the control plane
used 710 MiB, the worker 276.3 MiB, and the mirror 91.66 MiB of its 256 MiB
limit (step 25). The host's `/proc/pressure/memory` counts every process on
the machine, other labs included, so the container figures are the ones to
read. The two runner recordings of the same script ([run 2][run2] and
[run 3][run3]) peaked at 852 and 848 MiB.
The recording took about 19 minutes on the lab host. A runner recording took
10.5 to 13 minutes.

The recording was made with a local harness on the lab host, a 4-core laptop
with about 7 GiB of memory, not on a CI runner. The first 14 lines of its
transcript header are below. Line 5 says no cluster was created for the
recording. That is the harness's line for a script that makes its own cluster,
and the script creates the cluster in step 2. Lines 6 to 9 describe the
harness's caches: every kind node on that host pulls docker.io,
registry.k8s.io, quay.io and ghcr.io images through local pull-through caches.
That is why the first pull times in steps 5, 13 and 24 differ between hosts.
It is a property of the recording host, not of kind.

<!-- gate: output -->
```
# Local recording for 19-running-kubernetes-yourself/03-pod-start-path-and-node-debugging.md.
# It ran on the lab host, a 4-core laptop, not on a GitHub Actions runner,
# with a local harness that mirrors the generic job of lab-on-runner.yml.
# Commit: c11aaffb4a3613a46cbec1db794a1792e7f23600 (the worktree had uncommitted changes)
# No cluster was created for this run.
# Every kind cluster on the lab host (this one and any the script makes)
# keeps node images on an SSD and pulls docker.io, registry.k8s.io, quay.io
# and ghcr.io images through local pull-through caches; digests are
# checked as usual.
# Host: Ubuntu 26.04.1 LTS, kernel 7.0.0-38-generic, 4 vCPU, about
# 7 GiB of memory, Docker 29.8.2.
# Recorded by running examples/security-lab/labs/19-03.sh from the
# repository root. Paths of the checkout and temporary directory are written
# as <repo> and <tmp>. Terminal colour codes are removed, and tabs become
```

#### What did not work the first time

The lab ran four times, and the reasons are on the record because each one
changed the script.

- **Run 1 (lab host)** hit the harness's 50-minute limit. Docker Hub timed out
  from that host (the mirror answered HTTP 500 on a blob with "TLS handshake
  timeout", step 22), and the debug image, about 165 MB, took longer than the
  300-second wait of step 18. The script now pulls the debug image in the
  background from step 3, gives every pull a timeout and up to three tries,
  and polls for each wait.
- **Run 2 (a runner)** was the first complete run. **Run 3 (a runner)**
  reworked the tool check and the `dmesg` filter. Run 2 took about
  10.5 minutes and run 3 about 13, and both exited 0.
- **Run 4 (the lab host, the recording)** added `tcpdump -l` and the
  restart-count wait, and exited 0.

The other problems the runs showed:

1. A volume that no container mounts did not block the Pod. The `f-mount` Pod
   ran, because the kubelet waits only for volumes that a container mounts.
   So step 10 mounts the missing ConfigMap in a container, which keeps the
   Pod in `ContainerCreating`.
2. `jq` failed on a Pod that had no container status yet (a null object key),
   so `st` substitutes an empty state. That is why `f-sched` prints
   `"state":{"none":""}` in step 9.
3. `command -v a b c` in the debug image's shell printed only the first name,
   so the script loops over the names (step 3 and step 18).
4. `tcpdump` piped to `grep` printed "packets captured" first until the lab
   passed `-l`, which makes its output line-buffered (step 19).
5. A crash-looping Pod alternates between `Error` and `CrashLoopBackOff`, so
   waiting for one state timed out. The script waits for three restarts.
6. A removed static Pod manifest was still running 15 seconds later, so the
   script polls (step 17c). The lab did not time the removal, so it does not
   show why. The likely cause is that the Pod was still terminating: its PID 1
   is `sleep`, which ignores `SIGTERM`, and the default
   `terminationGracePeriodSeconds` is 30 seconds ([01.02][p01-02]).
7. The first `dmesg` filter cut each line before the Pod's UID (step 20).

### The cluster and what the node image ships (steps 1 to 4)

Step 1 downloads kind and kubectl and checks each against its pinned SHA-256
value and against the checksum file the project publishes, before anything
starts:

<!-- gate: output -->
```
kind v0.33.0: sha256 aee6151561422756... matches the pin and the published file
kubectl v1.37.2: sha256 c04487523e7aa7d1... matches the pin and the published file
```

```bash
kind version
```

<!-- gate: output -->
```
kind v0.33.0 go1.26.7 linux/amd64
```

```bash
kubectl version --client | head -1
```

<!-- gate: output -->
```
Client Version: v1.37.2
```

Step 2 creates the cluster from `kind.yaml`, one control plane and one
worker. The control plane carries the PodSecurity configuration of
`examples/security-lab/kind/cluster-restricted-default.yaml` and the etcd flag
noted above. `--wait 240s` sets how long kind waits. The output is filtered to
the lines that matter:

```bash
kind create cluster --config kind.yaml --kubeconfig "$KUBECONFIG" --wait 240s 2>&1 | grep -E 'Creating cluster|Set kubectl context'
```

<!-- gate: output -->
```
Creating cluster "p19-03-startpath" ...
Set kubectl context to "kind-p19-03-startpath"

kubectl context: kind-p19-03-startpath

the cluster was ready after 146 seconds
```

The API reports the kubelet and runtime version of each node:

```bash
kubectl get nodes -o custom-columns=NAME:.metadata.name,KUBELET:.status.nodeInfo.kubeletVersion,RUNTIME:.status.nodeInfo.containerRuntimeVersion
```

<!-- gate: output -->
```
NAME                             KUBELET   RUNTIME
p19-03-startpath-control-plane   v1.37.0   containerd://2.3.4
p19-03-startpath-worker          v1.37.0   containerd://2.3.4
```

The commands below use `$W` for the worker node's container. They run inside
it with `docker exec`, so they report what the node itself has:

```bash
docker exec $W runc --version | head -1
```

<!-- gate: output -->
```
runc version 1.4.3
```

```bash
docker exec $W crictl --version
```

<!-- gate: output -->
```
crictl version 1.36.0
```

Step 3 asks which tools the node image ships. It runs `command -v` once per
name, so each tool gets its own line:

```bash
docker exec $W sh -c 'for t in crictl ctr nsenter ip ss journalctl dmesg tcpdump strace perf bpftrace; do printf "%-10s " $t; command -v $t || echo "not in the image"; done'
```

<!-- gate: output -->
```
crictl     /usr/local/bin/crictl
ctr        /usr/local/bin/ctr
nsenter    /usr/bin/nsenter
ip         /usr/sbin/ip
ss         /usr/bin/ss
journalctl /usr/bin/journalctl
dmesg      /usr/bin/dmesg
tcpdump    not in the image
strace     not in the image
perf       not in the image
bpftrace   not in the image
```

The node has `crictl`, `ctr` and the usual network and log tools. It has no
`tcpdump`, `strace`, `perf` or `bpftrace`. That is why step 18 starts a debug
Pod with an image that has the first two, and why the last two are only cited.

Step 4 applies the namespaces, a ServiceAccount and three NetworkPolicies from
one file, `ns.yaml`. The file is shown in full. `p19-03-start` carries
`restricted` for enforce, audit and warn, so every Pod in it is held to the
baseline. `p19-03-debug` enforces `privileged` on purpose, for the one node
debug Pod of step 18, and keeps audit and warn at `restricted` so that the
API prints what it would have refused. The three NetworkPolicies drop all
traffic in `p19-03-start` except the one path of step 19: a `client` Pod may
reach a `web` Pod on TCP 8080.

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: p19-03-start
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/enforce-version: latest
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/audit-version: latest
    pod-security.kubernetes.io/warn: restricted
    pod-security.kubernetes.io/warn-version: latest
---
# Privileged on purpose, for the one node debug Pod of step 18. Registered in
# security/namespace-exceptions.yaml. Lab cluster only.
apiVersion: v1
kind: Namespace
metadata:
  name: p19-03-debug
  labels:
    pod-security.kubernetes.io/enforce: privileged
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: p19-03-app
  namespace: p19-03-start
automountServiceAccountToken: false
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny
  namespace: p19-03-start
spec:
  podSelector: {}
  policyTypes: [Ingress, Egress]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: client-to-web
  namespace: p19-03-start
spec:
  podSelector: {matchLabels: {app: web}}
  policyTypes: [Ingress]
  ingress:
    - from: [{podSelector: {matchLabels: {app: client}}}]
      ports: [{protocol: TCP, port: 8080}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: client-egress
  namespace: p19-03-start
spec:
  podSelector: {matchLabels: {app: client}}
  policyTypes: [Egress]
  egress:
    - to: [{podSelector: {matchLabels: {app: web}}}]
      ports: [{protocol: TCP, port: 8080}]
```
Apply it, then read the Pod Security level of each namespace:

```bash
kubectl apply -f ns.yaml
```

<!-- gate: output -->
```
namespace/p19-03-start created
namespace/p19-03-debug created
serviceaccount/p19-03-app created
networkpolicy.networking.k8s.io/default-deny created
networkpolicy.networking.k8s.io/client-to-web created
networkpolicy.networking.k8s.io/client-egress created
```

```bash
kubectl get ns $NS $DBG -L pod-security.kubernetes.io/enforce
```

<!-- gate: output -->
```
NAME           STATUS   AGE   ENFORCE
p19-03-start   Active   0s    restricted
p19-03-debug   Active   0s    privileged
```

The Pods run in `p19-03-start`, which enforces `restricted`. Only the debug
Pod runs in `p19-03-debug`, which enforces `privileged` and has an entry in
the exceptions registry. Traffic that no allow names is dropped.

### A healthy start, from the API and from the runtime (steps 5 and 6)

Step 5 starts the baseline Pod, the form every Pod in the guide takes (see
[01.01](../01-core-workloads/01-pods.md#baseline)). The script builds every Pod
of the lab from one shell function, `pod()`, which prints this manifest with a
different name, image and command and a few extra fields. `ok` is the template
and is shown once, in full. The later Pods are described by the fields that
differ, as fragments with no `kind:`:

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: ok
  namespace: p19-03-start
  labels: {app: ok}
spec:
  serviceAccountName: p19-03-app
  automountServiceAccountToken: false # no API token in the container
  securityContext:
    runAsNonRoot: true # the kubelet refuses to start a root container
    runAsUser: 65534 # a numeric non-root UID, so runAsNonRoot can be checked
    runAsGroup: 65534
    seccompProfile:
      type: RuntimeDefault # the runtime's default syscall filter
  containers:
    - name: app
      image: busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662 # busybox:1.36
      command: ["sleep", "3600"]
      securityContext:
        allowPrivilegeEscalation: false # sets noNewPrivileges on the process
        readOnlyRootFilesystem: true # the root filesystem is read-only
        capabilities:
          drop: ["ALL"] # no Linux capabilities left in the container
      resources:
        requests:
          cpu: 10m # becomes CPU shares, checked in step 7
          memory: 8Mi
        limits:
          memory: 64Mi # the cgroup limit, checked in step 7
      volumeMounts:
        - name: tmp
          mountPath: /tmp # the only writable path, from an emptyDir
  volumes:
    - name: tmp
      emptyDir: {}
```

```bash
kubectl apply -f ok.yaml
```

<!-- gate: output -->
```
pod/ok created
```

The script defines a helper, `ev`, that prints a Pod's events as type,
reason, source and message:

```bash
ev ok
```

<!-- gate: output -->
```
Normal | Scheduled | default-scheduler | Successfully assigned p19-03-start/ok to p19-03-startpath-worker
Normal | Pulling | kubelet | Pulling image "busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662"
Normal | Pulled | kubelet | Successfully pulled image "busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662" in 55.761s (55.762s including waiting). Image size: 2217006 bytes.
Normal | Created | kubelet | Container created
Normal | Started | kubelet | Container started
```

The scheduler placed the Pod, and the kubelet did the rest. Most of the time
went to the 55.761-second pull, which depends on the host's network and
caches. The conditions show when each stage finished. The
condition types are described in the [Pod lifecycle page][pod-lifecycle]:

```bash
kubectl -n $NS get pod ok -o json | jq -r '.status.conditions[] | [.lastTransitionTime, .type, .status] | join(" ")' | sort
```

<!-- gate: output -->
```
2026-12-12T04:41:20Z Initialized True
2026-12-12T04:41:20Z PodScheduled True
2026-12-12T04:41:25Z PodReadyToStartContainers True
2026-12-12T04:42:23Z ContainersReady True
2026-12-12T04:42:23Z Ready True
```

`Initialized` is True at the same second as `PodScheduled`, because this Pod
has no init containers. `PodReadyToStartContainers` became true at 04:41:25,
five seconds later. By then the volumes were mounted, the sandbox existed and
networking was set up. `Ready` came at 04:42:23, after the pull and the
start.

Step 6 reads the same start from the runtime. The journal filter keeps the
four CRI calls that matter. The `sed` and `cut` trim the log prefix and the
long lines:

```bash
docker exec $W journalctl -u containerd --no-pager -o cat | grep -E "$SB|$CID|PullImage.*busybox" | grep -E 'RunPodSandbox for|PullImage|CreateContainer within|StartContainer for' | sed -E 's/^time="[^"]*" level=info msg=//' | cut -c1-230
```

<!-- gate: output -->
```
"RunPodSandbox for name:\"ok\"  uid:\"3cae5e31-7921-478f-8f4b-362c24b085f9\"  namespace:\"p19-03-start\" returns sandbox id \"a059cc7ae191a46b282246c7a873af3ff9877d2e50c9cf72f48e8627a9c962af\""
"PullImage \"busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662\""
"PullImage \"busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662\" returns image reference \"sha256:b116e155074440ffd9e449559433feb4cd2341eb3554b1da1c638c976e56451d\""
"CreateContainer within sandbox \"a059cc7ae191a46b282246c7a873af3ff9877d2e50c9cf72f48e8627a9c962af\" for container name:\"app\""
"CreateContainer within sandbox \"a059cc7ae191a46b282246c7a873af3ff9877d2e50c9cf72f48e8627a9c962af\" for name:\"app\" returns container id \"8bdce37984f14ba40e0914c395919726de2a05ff37759e4ae1a5c629cbe6339e\""
"StartContainer for \"8bdce37984f14ba40e0914c395919726de2a05ff37759e4ae1a5c629cbe6339e\""
"StartContainer for \"8bdce37984f14ba40e0914c395919726de2a05ff37759e4ae1a5c629cbe6339e\" returns successfully"
```

The sandbox comes first, then the pull, then the container is created inside
the sandbox and started. The order matches the kubelet events above and the
arrows of the diagram: `RunPodSandbox` is box 3, and the CNI plugin of box 4
runs inside it. `PullImage` is box 6. `CreateContainer` and `StartContainer`
are box 8, and box 7 is the kubelet's own work before it calls
`CreateContainer`. Now ask crictl, which talks to containerd directly. First
the sandbox:

```bash
docker exec $W crictl pods --name '^ok$'
```

<!-- gate: output -->
```
POD ID              CREATED              STATE               NAME                NAMESPACE           ATTEMPT             RUNTIME
a059cc7ae191a       About a minute ago   Ready               ok                  p19-03-start        0                   (default)
```

Then the container. `-a` includes stopped containers:

```bash
docker exec $W crictl ps -a --label io.kubernetes.pod.name=ok
```

<!-- gate: output -->
```
CONTAINER           IMAGE               CREATED             STATE               NAME                ATTEMPT             POD ID              POD                 NAMESPACE
8bdce37984f14       b116e15507444       1 second ago        Running             app                 0                   a059cc7ae191a       ok                  p19-03-start
```

The last command inspects the sandbox. The IP line is left out:

```bash
docker exec $W crictl inspectp "$SB" | jq '{state: .status.state, ip: .status.network.ip, runtimeHandler: .status.runtimeHandler, pid: .info.pid, netns: [.info.runtimeSpec.linux.namespaces[] | select(.type == "network")]}'
```

<!-- gate: output -->
```
{
# ...
  "runtimeHandler": "",
  "pid": 741,
  "netns": [
    {
      "path": "/var/run/netns/cni-90754cab-796d-39e4-d71b-367a8ba076f4",
      "type": "network"
    }
  ]
}
```

The `pid` is the sandbox's process on the node, and the network namespace is
a file under `/var/run/netns` that the CNI plugin was given. Step 7 uses the
PID to show the namespaces the container joined.

### The OCI spec the container got (step 7)

The Pod spec is what you asked for. The OCI runtime spec is what containerd
handed to runc, and it is what the kernel enforces. Step 7 prints the Pod
spec first:

```bash
kubectl -n $NS get pod ok -o json | jq -c '{podUser: .spec.securityContext | {runAsUser, runAsGroup, seccompProfile}, container: .spec.containers[0].securityContext, memory: .spec.containers[0].resources.limits.memory, volumeMounts: [.spec.containers[0].volumeMounts[].mountPath]}'
```

<!-- gate: output -->
```
{"podUser":{"runAsUser":65534,"runAsGroup":65534,"seccompProfile":{"type":"RuntimeDefault"}},"container":{"allowPrivilegeEscalation":false,"capabilities":{"drop":["ALL"]},"readOnlyRootFilesystem":true},"memory":"64Mi","volumeMounts":["/tmp"]}
```

Then the same container as the runtime built it. The command prints
`.info.runtimeSpec`, the OCI spec, filtered to the hardening fields. The
field names are defined in the
[OCI runtime spec][oci-spec]:

```bash
docker exec $W crictl inspect "$CID" | jq -c '.info.runtimeSpec | {user: .process.user, noNewPrivileges: .process.noNewPrivileges, oomScoreAdj: .process.oomScoreAdj, capabilities: .process.capabilities, rootReadonly: .root.readonly, seccomp: (.linux.seccomp | {defaultAction, rules: (.syscalls | length)}), memoryLimit: .linux.resources.memory.limit, cpuShares: .linux.resources.cpu.shares, maskedPaths: (.linux.maskedPaths | length), readonlyPaths: (.linux.readonlyPaths | length), args: .process.args}'
```

<!-- gate: output -->
```
{"user":{"additionalGids":[65534],"gid":65534,"uid":65534},"noNewPrivileges":true,"oomScoreAdj":999,"capabilities":{},"rootReadonly":true,"seccomp":{"defaultAction":"SCMP_ACT_ERRNO","rules":13},"memoryLimit":67108864,"cpuShares":10,"maskedPaths":16,"readonlyPaths":5,"args":["sleep","3600"]}
```

Read the two outputs side by side:

- `runAsUser` and `runAsGroup` of 65534 become `process.user` with the same
  `uid` and `gid`. Its `additionalGids` also holds 65534.
- `allowPrivilegeEscalation: false` becomes `noNewPrivileges: true`. A setuid
  binary in the container cannot gain privileges.
- `drop: ["ALL"]` leaves `capabilities` as an empty object.
- `readOnlyRootFilesystem: true` becomes `root.readonly: true`.
- `RuntimeDefault` became a seccomp profile whose default action is
  `SCMP_ACT_ERRNO`, which fails any system call that no rule allows. It has
  13 rules.
- `64Mi` became a cgroup memory limit of 67108864 bytes, and a CPU request of
  `10m` became `cpuShares` 10.
- `oomScoreAdj` is 999. When the node runs out of memory, the kernel picks
  high-score processes first, so this container goes early. This Pod is
  Burstable, because its requests are below its limits.
- The runtime hides 16 paths (`maskedPaths`) and makes 5 read-only
  (`readonlyPaths`). Those counts are one host's: the runner recordings of the
  same script ([run 2][run2] and [run 3][run3]) printed 12 masked paths.

The mounts show what the container sees. `/tmp` is the emptyDir from the
Pod spec. The rest come from the runtime. There is no mount under
`/var/run/secrets`, because the Pod sets `automountServiceAccountToken:
false`:

```bash
docker exec $W crictl inspect "$CID" | jq -r '.info.runtimeSpec.mounts[] | [.destination, .type, (.options | join(","))] | @tsv'
```

<!-- gate: output -->
```
/proc   proc    nosuid,noexec,nodev
/dev    tmpfs   nosuid,strictatime,mode=755,size=65536k
/dev/pts    devpts  nosuid,noexec,newinstance,ptmxmode=0666,mode=0620,gid=5
/dev/mqueue mqueue  nosuid,noexec,nodev
/sys    sysfs   nosuid,noexec,nodev,ro
/sys/fs/cgroup  cgroup  nosuid,noexec,nodev,relatime,ro
/tmp    bind    rbind,rprivate,rw
/etc/hosts  bind    rbind,rprivate,rw
/dev/termination-log    bind    rbind,rprivate,rw
/etc/hostname   bind    rbind,rprivate,ro
/etc/resolv.conf    bind    rbind,rprivate,ro
/dev/shm    bind    rbind,rprivate,rw
```

`/sys` and `/sys/fs/cgroup` are read-only. Among the writable mounts, `/tmp`
is the one the Pod asked for. The others are runtime mounts.

Last, the namespaces. A `null` path means containerd made a new namespace.
A path under `/proc/741/ns/` means the container joined the sandbox process,
PID 741 from step 6:

```bash
docker exec $W crictl inspect "$CID" | jq -c '.info.runtimeSpec.linux.namespaces[] | [.type, .path]'
```

<!-- gate: output -->
```
["pid",null]
["ipc","/proc/741/ns/ipc"]
["uts","/proc/741/ns/uts"]
["mount",null]
["network","/proc/741/ns/net"]
["cgroup",null]
```

The container has its own PID, mount and cgroup namespaces. It shares the
IPC, UTS and network namespaces with the sandbox, which is why it sees the
sandbox's hostname and network interfaces.

The spec is what runc enforces. So a field that the Pod spec sets and the OCI
spec does not show was dropped on the way, and that comparison is the check
worth making when a hardening field seems not to apply. Here every field
arrived.

### Seven start failures at once (step 8)

A Pod that does not start fails at one step of a fixed sequence. The scheduler
picks a node. The kubelet sets up volumes, pulls the image, builds the
container config, and asks the runtime for a sandbox and a container. Each
step has a writer, and each writes its own event and status word. This part of
the lab creates seven Pods that fail at seven different steps. They are
created at once, because they proceed in parallel and the lab then waits once
and not seven times. The sections after this one take them one at a time.
Every one of them is a deliberate action on a lab cluster, and each one has a
revert.

`st` and `ev`, defined at the top of the lab, wrap kubectl. `st` prints the
Pod's status as one JSON line, and `ev` prints its events as type, reason, the
component that wrote the event, and the message. `kubectl get pod` and
`kubectl get events` show the same fields.

```bash
kubectl create configmap p19-03-cfg -n $NS --from-literal=other=1
```

<!-- gate: output -->
```
configmap/p19-03-cfg created
```

```bash
kubectl apply -f failures.yaml
```

<!-- gate: output -->
```
pod/f-sched created
pod/f-mount created
pod/f-pull created
pod/f-cfg created
pod/f-arch created
pod/f-cmd created
pod/f-crash created
```

The file holds seven Pods. Each is the `ok` Pod of step 5, with its own name
and `app` label, and it carries the same baseline. Only the fields that differ
are shown, in the section of each failure. The seven failures are: `f-sched`
asks for more CPU than the worker has (Pending), `f-mount` names a missing
ConfigMap (ContainerCreating), `f-pull` names a missing image tag
(ImagePullBackOff), `f-cfg` reads a missing key (CreateContainerConfigError),
`f-arch` runs an arm64 image on amd64 (exit 255), `f-cmd` names a missing
binary (RunContainerError), and `f-crash` exits with 3 (Error, then
back-off).

### FailedScheduling: the scheduler owns it (step 9)

`f-sched` requests more CPU than the worker can allocate. The other node has
a taint that `f-sched` does not tolerate (the event says "1 node(s) had
untolerated taint(s)"). Both nodes refuse the Pod, so the scheduler writes the
reason as an event and leaves the Pod Pending. The change is the CPU request.
64 CPUs is more than the worker can fit.
[19.01](01-kubelet-configuration-and-eviction.md) explains how to read a
node's Allocatable, which the scheduler compares the request against.

```yaml
      resources:
        requests:
          cpu: "64" # deliberate: more than the worker has
          memory: 8Mi
        limits:
          memory: 64Mi
```

```bash
st f-sched
```

<!-- gate: output -->
```
{"phase":"Pending","node":null,"state":{"none":""},"last_exit":{"reason":null,"exitCode":null},"restarts":null,"not_true":["PodScheduled"]}
```

```bash
ev f-sched
```

<!-- gate: output -->
```
Warning | FailedScheduling | default-scheduler | 0/2 nodes are available: 1 Insufficient cpu, 1 node(s) had untolerated taint(s). preemption: 0/2 nodes are available: 2 Preemption is not helpful for scheduling.
```

`node` is null, so no kubelet has seen the Pod, and there is nothing on a node
to look at: `crictl` has no sandbox and no container to show. The writer is
`default-scheduler`, and the message gives both reasons. The next commands are
`kubectl describe pod f-sched` and `kubectl get nodes` for the allocatable
CPU. To fix the Pod, lower the request below the worker's Allocatable. To
revert, put the request back to 64.

### FailedMount: the volume step (steps 10 and 14b)

The kubelet sets up each volume before it starts a container. If a ConfigMap
that a volume names is missing, the container is never created, and the Pod
stays in ContainerCreating. The change is a `cfgvol` volume that names a
ConfigMap which does not exist yet, and a mount of it in the container:

```yaml
      volumeMounts:
        - {name: tmp, mountPath: /tmp}
        - {name: cfgvol, mountPath: /etc/cfg}
  volumes:
    - {name: tmp, emptyDir: {}}
    # deliberate: the ConfigMap does not exist yet
    - {name: cfgvol, configMap: {name: p19-03-missing}}
```

The mount matters. In the first run the script declared the volume and mounted
it nowhere, and the Pod started anyway: the kubelet waits only for volumes
that a container mounts. That is what the lab saw, and no upstream page says
it, so treat it as an observation. With the mount in place the Pod waits.

```bash
st f-mount
```

<!-- gate: output -->
```
{"phase":"Pending","node":"p19-03-startpath-worker","state":{"waiting":"ContainerCreating"},"last_exit":{"reason":null,"exitCode":null},"restarts":0,"not_true":["PodReadyToStartContainers","Ready","ContainersReady"]}
```

```bash
ev f-mount
```

<!-- gate: output -->
```
Normal | Scheduled | default-scheduler | Successfully assigned p19-03-start/f-mount to p19-03-startpath-worker
Warning | FailedMount | kubelet | MountVolume.SetUp failed for volume "cfgvol" : configmap "p19-03-missing" not found
```

The writer is `kubelet`. The condition `PodReadyToStartContainers` is not True
yet, because the volume step has not finished. `Initialized` is already True
in the status above, because the Pod has no init containers. This is box 2, the
volumes: the kubelet mounts them before it asks containerd for a sandbox
(`SyncPod` in `kubelet.go`, and [00.05][p00-05]), so this Pod has no sandbox
yet. The lab does not run `crictl pods` for `f-mount`, so that last point
comes from the source and not from a recording here. Create the ConfigMap the
volume names:

```bash
kubectl -n $NS create configmap p19-03-missing --from-literal=a=1
```

<!-- gate: output -->
```
configmap/p19-03-missing created
```

```bash
st f-mount
```

<!-- gate: output -->
```
{"phase":"Running","node":"p19-03-startpath-worker","state":{"running":""},"last_exit":{"reason":null,"exitCode":null},"restarts":0,"not_true":[]}
```

The same Pod starts. The kubelet retries the mount on its own, and nothing is
recreated. The lab did not record a revert, so to revert, delete the ConfigMap
and read the events again.

### ErrImagePull and ImagePullBackOff: the image step (step 11)

The kubelet asks the runtime to pull each image. A failed pull writes a
`Failed` event with the runtime's error text, and the status becomes
ErrImagePull. The kubelet then waits and tries again, and the status becomes
ImagePullBackOff. The wait grows with each attempt and stops at 300 seconds,
per the [images page][images].

The change is the image tag:

```yaml
      image: busybox:no-such-tag-p19-03
```

```bash
st f-pull
```

<!-- gate: output -->
```
{"phase":"Pending","node":"p19-03-startpath-worker","state":{"waiting":"ImagePullBackOff"},"last_exit":{"reason":null,"exitCode":null},"restarts":0,"not_true":["Ready","ContainersReady"]}
```

```bash
ev f-pull
```

<!-- gate: output -->
```
Normal | Scheduled | default-scheduler | Successfully assigned p19-03-start/f-pull to p19-03-startpath-worker
Normal | Pulling | kubelet | Pulling image "busybox:no-such-tag-p19-03"
Warning | Failed | kubelet | Failed to pull image "busybox:no-such-tag-p19-03": rpc error: code = NotFound desc = failed to pull and unpack image "docker.io/library/busybox:no-such-tag-p19-03": failed to resolve reference "docker.io/library/busybox:no-such-tag-p19-03": docker.io/library/busybox:no-such-tag-p19-03: not found
Warning | Failed | kubelet | Error: ErrImagePull
Normal | BackOff | kubelet | Back-off pulling image "busybox:no-such-tag-p19-03"
Warning | Failed | kubelet | Error: ImagePullBackOff
```

Both status words come from `Failed` events written by `kubelet`. The error
text is the runtime's. Pull the same image on the node to see that error
without the Pod:

```bash
docker exec $W crictl pull docker.io/library/busybox:no-such-tag-p19-03
```

<!-- gate: output -->
```
E1212 04:44:28.185500    1841 remote_image.go:250] "PullImage from image service failed" err="rpc error: code = NotFound desc = failed to pull and unpack image \"docker.io/library/busybox:no-such-tag-p19-03\": failed to resolve reference \"docker.io/library/busybox:no-such-tag-p19-03\": docker.io/library/busybox:no-such-tag-p19-03: not found" image="docker.io/library/busybox:no-such-tag-p19-03"
time="2026-12-12T04:44:28Z" level=fatal msg="pulling image: rpc error: code = NotFound desc = failed to pull and unpack image \"docker.io/library/busybox:no-such-tag-p19-03\": failed to resolve reference \"docker.io/library/busybox:no-such-tag-p19-03\": docker.io/library/busybox:no-such-tag-p19-03: not found"
```

The fix is a reference that exists, such as the digest of `busybox:1.36` from
the lab header. To revert, put the bad tag back. The [troubleshooting
playbook][p08-03] covers the API-side steps of this image failure as failure
A, and they are not repeated here. The node-side addition is the last
command: a pull failure can be reproduced on the node without the kubelet.

### CreateContainerConfigError: no container exists yet (steps 12 and 12b)

The kubelet builds the container config from the Pod spec before it asks the
runtime for a container. If the config names a key that a ConfigMap does not
have, the kubelet cannot build it, and no container is created. The change
reads the key `mode`. The ConfigMap `p19-03-cfg` has only the key `other`.

```yaml
      env:
        - name: APP_MODE
          valueFrom:
            configMapKeyRef:
              name: p19-03-cfg
              key: mode
```

```bash
st f-cfg
```

<!-- gate: output -->
```
{"phase":"Pending","node":"p19-03-startpath-worker","state":{"waiting":"CreateContainerConfigError"},"last_exit":{"reason":null,"exitCode":null},"restarts":0,"not_true":["Ready","ContainersReady"]}
```

```bash
ev f-cfg
```

<!-- gate: output -->
```
Normal | Scheduled | default-scheduler | Successfully assigned p19-03-start/f-cfg to p19-03-startpath-worker
Normal | Pulled | kubelet | Container image "busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662" already present on machine and can be accessed by the pod
Warning | Failed | kubelet | Error: couldn't find key mode in ConfigMap p19-03-start/p19-03-cfg
```

The `Failed` event is written by `kubelet` and names the key and the
ConfigMap. Ask the runtime for the container:

```bash
docker exec $W crictl ps -a --label io.kubernetes.pod.name=f-cfg
```

<!-- gate: output -->
```
CONTAINER           IMAGE               CREATED             STATE               NAME                ATTEMPT             POD ID              POD                 NAMESPACE
```

Only the header prints. The kubelet failed before it called `CreateContainer`,
so no container was ever created and there is nothing for the runtime to show.
Add the missing key, and the same Pod starts with no restart:

```bash
kubectl -n $NS patch configmap p19-03-cfg --type merge -p '{"data":{"mode":"fast"}}'
```

<!-- gate: output -->
```
configmap/p19-03-cfg patched
```

```bash
st f-cfg
```

<!-- gate: output -->
```
{"phase":"Running","node":"p19-03-startpath-worker","state":{"running":""},"last_exit":{"reason":null,"exitCode":null},"restarts":0,"not_true":[]}
```

To revert, remove the `mode` key or the `env` entry. The Pod returns to
CreateContainerConfigError.

### exec format error: the wrong architecture (step 13)

An image index holds one manifest per CPU architecture, and a digest of a
single manifest names one of them. `f-arch` pins the linux/arm64 manifest of
`busybox:1.36`. On the amd64 node the pull works, because a pull by manifest
digest makes no platform check, and the container is created. The kernel
refuses to run the binary when the process starts, so the failure appears
late. [00.02][p00-02] names this error in one sentence. This is the step that
induces it.

```yaml
      image: busybox@sha256:bd44eb136a95dcc8dc58995e43abc40a413f2e8e3d4a2aae6bccbe94686acb05 # busybox:1.36, linux/arm64
      command: ["/bin/sleep", "3600"]
```

The command is `/bin/sleep` with a full path, so the log line below names
`/bin/sleep`. The lab picks this digest on an amd64 host. On an arm64 host it
uses the amd64 digest instead, and the Pod fails the same way.

```bash
st f-arch
```

<!-- gate: output -->
```
{"phase":"Running","node":"p19-03-startpath-worker","state":{"terminated":"Error"},"last_exit":{"reason":"Error","exitCode":255},"restarts":3,"not_true":["Ready","ContainersReady"]}
```

```bash
ev f-arch
```

<!-- gate: output -->
```
Normal | Scheduled | default-scheduler | Successfully assigned p19-03-start/f-arch to p19-03-startpath-worker
Normal | Pulling | kubelet | Pulling image "busybox@sha256:bd44eb136a95dcc8dc58995e43abc40a413f2e8e3d4a2aae6bccbe94686acb05"
Normal | Pulled | kubelet | Successfully pulled image "busybox@sha256:bd44eb136a95dcc8dc58995e43abc40a413f2e8e3d4a2aae6bccbe94686acb05" in 17.645s (17.645s including waiting). Image size: 1897352 bytes.
Normal | Created | kubelet | Container created
# ...
Normal | Started | kubelet | Container started
Warning | BackOff | kubelet | Back-off restarting failed container app in pod f-arch_p19-03-start(451f7dbc-b0f6-490d-b4dc-324b9f364f3a)
```

The pull, create and start events all succeed. The `BackOff` event says the
container is restarting but not why. The reason is in the process output,
which only `kubectl logs` shows:

```bash
kubectl -n $NS logs f-arch
```

<!-- gate: output -->
```
exec /bin/sleep: exec format error
```

The runtime's view has the exit code and an empty message:

```bash
docker exec $W crictl ps -a --label io.kubernetes.pod.name=f-arch
```

<!-- gate: output -->
```
CONTAINER           IMAGE               CREATED             STATE               NAME                ATTEMPT             POD ID              POD                 NAMESPACE
b94b69db1f6a4       b7c873bd97bdc       11 seconds ago      Exited              app                 3                   72ee2616c7db3       f-arch              p19-03-start
```

```bash
docker exec $W crictl inspect "$(cid f-arch)" | jq -c '.status | {state, reason, exitCode, message}'
```

<!-- gate: output -->
```
{"state":"CONTAINER_EXITED","reason":"Error","exitCode":255,"message":""}
```

Do not expect the text `exec format error` in `crictl` or in the events: it is
only in `kubectl logs`, and the exit code is 255. So the first check is the
node's architecture against the image's. On a real cluster that is
`kubectl get node NAME -o jsonpath='{.status.nodeInfo.architecture}'` and
`docker buildx imagetools inspect IMAGE --format '{{json .Image}}'`. The lab
ran the node check in step 1b and the digest check in step 13c. A
single-platform manifest has no `platform` field, so the plain `inspect` output
does not name its architecture, and the config does. The fix is a multi-arch
image pinned by its index digest, which lets each node pick its own manifest.
Steps 13c and 13d show the check and the fix, in the subsection below. The
[containers and images chapter][p00-02] covers manifests and digests.

#### Reading a digest's architecture, and the fix (steps 13b to 13d)

Steps 13b to 13d come from the third script, `labs/19-03-teach.sh`. It runs
in its own cluster, `p19-03-teach`, on the same node image as the steps
above, so here `NS` is `p19-03-teach` and `W` is `p19-03-teach-worker`. On
this amd64 node, `$WRONG` is the arm64 manifest that `f-arch` pins above, and
`$BB_INDEX` is the index digest of `busybox:1.36`, which lists one manifest
for each platform. The same failure, induced on purpose again in step 13b,
logs the same line:

```bash
kubectl -n $NS logs f-arch
```

<!-- gate: output -->
```
exec /bin/sleep: exec format error
```

Reading the architecture comes first. A single-platform manifest does not name
its platform. It has no `platform` field, so `jq` prints `null` for it below.
The architecture is in the config blob, so the lab asked for the config:

```bash
docker buildx imagetools inspect --raw $WRONG | jq -c '{mediaType, platform, config: .config.mediaType}'
```

<!-- gate: output -->
```
{"mediaType":"application/vnd.oci.image.manifest.v1+json","platform":null,"config":"application/vnd.oci.image.config.v1+json"}
```

```bash
docker buildx imagetools inspect $WRONG --format '{{json .Image}}' | jq -c '{os, architecture}'
```

<!-- gate: output -->
```
{"os":"linux","architecture":"arm64"}
```

On the node, containerd reads the same config for an image it holds, so no
registry client is needed:

```bash
docker exec $W crictl inspecti $WRONG | jq -c '.info.imageSpec | {os, architecture}'
```

<!-- gate: output -->
```
{"os":"linux","architecture":"arm64"}
```

An index lists one digest for each platform. The filter keeps the amd64 and
arm64 entries:

```bash
docker buildx imagetools inspect --raw $BB_INDEX | jq -r '.mediaType, (.manifests[] | select(.platform.architecture == "amd64" or .platform.architecture == "arm64") | .platform.os + "/" + .platform.architecture + " " + .digest)'
```

<!-- gate: output -->
```
application/vnd.oci.image.index.v1+json
linux/amd64 sha256:b7f3d86d6e84fc17718c48bcde1450807faa2d56704205c697b4bd5df7b9e29f
linux/arm64 sha256:bd44eb136a95dcc8dc58995e43abc40a413f2e8e3d4a2aae6bccbe94686acb05
```

The node reports `amd64` (`kubectl get node`, step 1b of the same run), so the
arm64 binary cannot start on it.

A container's image is one of the few fields of an existing Pod that can
change ([Pods, pod update and replacement][pod-update]). Setting it to the
index digest lets the kubelet restart the container in the same Pod, on the
right manifest:

```bash
kubectl -n $NS set image pod/f-arch app=$BB_INDEX
```

<!-- gate: output -->
```
pod/f-arch image updated
```

```bash
kubectl -n $NS get pod f-arch
```

<!-- gate: output -->
```
NAME     READY   STATUS    RESTARTS     AGE
f-arch   1/1     Running   3 (3s ago)   19s
```

RESTARTS was 2 in step 13b and is 3 now. The binary runs on the node's own
architecture:

```bash
kubectl -n $NS exec f-arch -- uname -m
```

<!-- gate: output -->
```
x86_64
```

```bash
docker exec $W crictl inspecti $BB_INDEX | jq -c '.info.imageSpec | {os, architecture}'
```

<!-- gate: output -->
```
{"os":"linux","architecture":"amd64"}
```

The script's UID check printed the next line. The Pod was not replaced, so
the fix changed it in place:

<!-- gate: output -->
```
Pod UID: unchanged
```

Under a Deployment, change the image in the pod template instead. The
controller then creates new Pods, and each new Pod has its own UID
([Pods, pod update and replacement][pod-update]).

### A missing command and a process that exits (step 14)

These two Pods fail after the container exists, in different places. `f-cmd`
names a binary the image does not have, so the runtime fails to start it. The
kubelet reports RunContainerError. `f-crash` starts a shell that prints a
message and exits with 3, so the application fails and the kubelet restarts
it. The change to `f-cmd` is its command:

```yaml
      command: ["/no/such/binary"]
```

The change to `f-crash` prints a message to standard error and exits with 3:

```yaml
      command: ["sh", "-c", "echo fatal: no config at /etc/app.conf >&2; exit 3"]
```

```bash
st f-cmd
```

<!-- gate: output -->
```
{"phase":"Running","node":"p19-03-startpath-worker","state":{"waiting":"RunContainerError"},"last_exit":{"reason":"StartError","exitCode":128},"restarts":3,"not_true":["Ready","ContainersReady"]}
```

The status and the last exit come from the runtime. The runtime's message is
in the inspected container. `$(cid f-cmd)` is the lab's helper, which prints
the container ID from `crictl ps -a`:

```bash
docker exec $W crictl inspect "$(cid f-cmd)" | jq -c '.status | {state, reason, exitCode, message}'
```

<!-- gate: output -->
```
{"state":"CONTAINER_EXITED","reason":"StartError","exitCode":128,"message":"failed to create containerd task: failed to create shim task: OCI runtime create failed: runc create failed: unable to start container process: error during container init: exec: \"/no/such/binary\": stat /no/such/binary: no such file or directory"}
```

To fix the Pod, name a binary the image has. To revert, put the bad command
back. Now `f-crash`:

```bash
st f-crash
```

<!-- gate: output -->
```
{"phase":"Running","node":"p19-03-startpath-worker","state":{"terminated":"Error"},"last_exit":{"reason":"Error","exitCode":3},"restarts":3,"not_true":["Ready","ContainersReady"]}
```

```bash
docker exec $W crictl ps -a --label io.kubernetes.pod.name=f-crash
```

<!-- gate: output -->
```
CONTAINER           IMAGE               CREATED             STATE               NAME                ATTEMPT             POD ID              POD                 NAMESPACE
549e4d2910cdd       b116e15507444       28 seconds ago      Exited              app                 3                   f8abd99348f65       f-crash             p19-03-start
```

`ATTEMPT` climbs with each restart. The process's own output is in its log:

```bash
docker exec $W crictl logs "$(cid f-crash)"
```

<!-- gate: output -->
```
fatal: no config at /etc/app.conf
```

```bash
docker exec $W crictl inspect "$(cid f-crash)" | jq -c '.status | {state, reason, exitCode}'
```

<!-- gate: output -->
```
{"state":"CONTAINER_EXITED","reason":"Error","exitCode":3}
```

The kubelet waits before each restart. The wait starts at 10 seconds, doubles,
and stops at 300 seconds, per the [Pod lifecycle page][pod-lifecycle]. While
it waits, the Pod shows CrashLoopBackOff. Between restarts it shows Error. To
fix the Pod, give the process what it needs, here `/etc/app.conf`. The
[troubleshooting playbook][p08-03] covers this as failure B, and
[01.02][p01-02] covers signals, PID 1 and probes, which are not repeated here.

### FailedCreatePodSandBox from a broken CNI file (steps 15 and 15b)

Before a Pod gets its network, containerd builds a sandbox for it. The sandbox
needs a CNI configuration from `/etc/cni/net.d` and the plugin binaries in
`/opt/cni/bin`. [02.01][p02-01] has the CNI ADD diagram and reads the
configuration file. List both on the node:

```bash
docker exec $W ls /etc/cni/net.d /opt/cni/bin
```

<!-- gate: output -->
```
/etc/cni/net.d:
10-kindnet.conflist

/opt/cni/bin:
host-local
loopback
portmap
ptp
```

Add a second configuration. This is a deliberate action, and the step after
this one removes the file. Its name sorts before `10-kindnet.conflist`, and
its one plugin is not in `/opt/cni/bin`:

```bash
docker exec -i $W sh -c 'cat > /etc/cni/net.d/05-p19-03-broken.conflist' <<'JSON'
{"cniVersion": "1.0.0", "name": "p19-03-broken", "plugins": [{"type": "p19-03-missing"}]}
JSON
```

Apply the baseline Pod with the name `f-cni` and no other change:

```bash
kubectl apply -f f-cni.yaml
```

<!-- gate: output -->
```
pod/f-cni created
```

```bash
st f-cni
```

<!-- gate: output -->
```
{"phase":"Pending","node":"p19-03-startpath-worker","state":{"waiting":"ContainerCreating"},"last_exit":{"reason":null,"exitCode":null},"restarts":0,"not_true":["PodReadyToStartContainers","Ready","ContainersReady"]}
```

```bash
ev f-cni
```

<!-- gate: output -->
```
Normal | Scheduled | default-scheduler | Successfully assigned p19-03-start/f-cni to p19-03-startpath-worker
Warning | FailedCreatePodSandBox | kubelet | Failed to create pod sandbox: rpc error: code = Unknown desc = failed to setup network for sandbox "8eb9afb1ec5cc140a6380050f6658efe88324d25715a7adeda35e49aee91cf1d": plugin type="p19-03-missing" failed (add): failed to find plugin "p19-03-missing" in path [/opt/cni/bin]
Warning | FailedCreatePodSandBox | kubelet | Failed to create pod sandbox: rpc error: code = Unknown desc = failed to setup network for sandbox "50441fdbf957fbe64514947386bdd77294f0834fb0dd474bf0517c587524bb9d": plugin type="p19-03-missing" failed (add): failed to find plugin "p19-03-missing" in path [/opt/cni/bin]
# ...
Warning | FailedCreatePodSandBox | kubelet | Failed to create pod sandbox: rpc error: code = Unknown desc = failed to setup network for sandbox "442745ab9104e75309aa84c363efd1a007de6f3958fa85027cdf8a25ea524cb9": plugin type="p19-03-missing" failed (add): failed to find plugin "p19-03-missing" in path [/opt/cni/bin]
```

Each retry has a new sandbox ID, because the runtime builds a new sandbox each
time. The writer is `kubelet`, and the message names the plugin and the
directory it searched. `PodReadyToStartContainers` is not True, so the Pod
never got past box 4 of the diagram. The failed sandboxes do not stay
behind: `crictl pods` finds no sandbox for the Pod at all, so there is nothing
on the runtime side to read and the event text is the only record:

```bash
docker exec $W crictl pods --name '^f-cni$'
```

<!-- gate: output -->
```
POD ID              CREATED             STATE               NAME                NAMESPACE           ATTEMPT             RUNTIME
```

The runtime's own conditions do not show the fault either. `NetworkReady`
stays true, because a valid configuration file exists. That condition does not
catch a bad plugin inside a valid file:

```bash
docker exec $W crictl info | jq -r '.status.conditions[] | [.type, .status] | @tsv'
```

<!-- gate: output -->
```
RuntimeReady    true
NetworkReady    true
ContainerdHasNoDeprecationWarnings  true
```

The CNI specification does not say which file a runtime picks when several
exist. containerd decides, and its setting is `max_conf_num`, which the
[CRI configuration reference][cd-cri-config] documents with a default of 1:
only one config file is loaded from the directory. The step 21 output below
shows `"maxConfNum":1` for this node. The file that won here was the first in
name order, so the broken `05-` file shadowed `10-kindnet.conflist`. That is
why one stray file in `/etc/cni/net.d` breaks every new Pod on the node. The
file order is what this run showed, and the [CNI specification][cni-spec]
does not define it.

To fix it, remove the file. The kubelet retries, and the Pod starts:

```bash
docker exec $W rm /etc/cni/net.d/05-p19-03-broken.conflist
```

```bash
st f-cni
```

<!-- gate: output -->
```
{"phase":"Running","node":"p19-03-startpath-worker","state":{"running":""},"last_exit":{"reason":null,"exitCode":null},"restarts":0,"not_true":[]}
```

To revert, put the broken file back, and a new Pod returns to
ContainerCreating.

### A CNI plugin called by hand (step 16)

A plugin is a binary that the runtime runs with environment variables and a
JSON configuration on standard input. You can run one yourself in a network
namespace of its own, which touches no Pod. The kindnet configuration names
two plugins, `ptp` and `portmap`:

```bash
docker exec $W sh -c 'cat /etc/cni/net.d/*.conflist' | jq -c '{name, plugins: [.plugins[].type]}'
```

<!-- gate: output -->
```
{"name":"kindnet","plugins":["ptp","portmap"]}
```

The `loopback` plugin needs no host state, so the lab calls it. First ask for
its versions with `CNI_COMMAND=VERSION`:

```bash
docker exec $W ip netns add p19-03-demo
docker exec $W sh -c 'echo "{\"cniVersion\":\"1.0.0\"}" | CNI_COMMAND=VERSION /opt/cni/bin/loopback'
```

<!-- gate: output -->
```
{"cniVersion":"1.1.0","supportedVersions":["0.1.0","0.2.0","0.3.0","0.3.1","0.4.0","1.0.0","1.1.0"]}
```

The highest version listed is 1.1.0. Now `ADD`. The environment names the
command, the container ID, the namespace, the interface and the plugin path:

```bash
docker exec $W sh -c 'echo "{\"cniVersion\":\"1.0.0\",\"name\":\"lo\",\"type\":\"loopback\"}" | CNI_COMMAND=ADD CNI_CONTAINERID=p19-03-demo CNI_NETNS=/var/run/netns/p19-03-demo CNI_IFNAME=lo CNI_PATH=/opt/cni/bin /opt/cni/bin/loopback' | jq -c '{cniVersion, interfaces}'
```

<!-- gate: output -->
```
{"cniVersion":"1.0.0","interfaces":[{"mac":"00:00:00:00:00:00","name":"lo","sandbox":"/var/run/netns/p19-03-demo"}]}
```

Check the namespace, then delete it:

```bash
docker exec $W ip netns exec p19-03-demo ip -br link
docker exec $W ip netns del p19-03-demo
```

<!-- gate: output -->
```
lo               UNKNOWN        00:00:00:00:00:00 <LOOPBACK,UP,LOWER_UP> 
```

The `ptp` plugin that kindnet uses needs a real interface and routes, so the
lab does not call it. A plugin missing from `/opt/cni/bin` fails at once,
which is the sandbox event's message.

### The taxonomy: from status and event to step and next command

Status words change over time. Print the Pods once, at the end of step 14b.
`ok` is the healthy Pod from the earlier steps:

```bash
kubectl -n $NS get pods
```

<!-- gate: output -->
```
NAME      READY   STATUS              RESTARTS      AGE
f-arch    0/1     Error               5 (87s ago)   4m12s
f-cfg     1/1     Running             0             4m12s
f-cmd     0/1     RunContainerError   5 (19s ago)   4m12s
f-crash   0/1     Error               5 (99s ago)   4m12s
f-mount   1/1     Running             0             4m12s
f-pull    0/1     ImagePullBackOff    0             4m12s
f-sched   0/1     Pending             0             4m12s
ok        1/1     Running             0             5m18s
```

The STATUS column shows different words at different moments. `f-pull` showed
`ErrImagePull` at the first failure and `ImagePullBackOff` while it waited.
`f-crash` shows `Error` between restarts and `CrashLoopBackOff` while the
kubelet waits, and `f-cmd` can move between `RunContainerError` and
`CrashLoopBackOff` the same way. Take the word, then find the event or field
that names the step. The box numbers are those of the diagram at the top of the
chapter, and the lab step is in brackets.

| You see | Event or field | Box and owner | Next command |
|---|---|---|---|
| Pending, no node | `FailedScheduling` from `default-scheduler` | 1, kube-scheduler (step 9) | `kubectl -n $NS describe pod NAME`, then `kubectl get nodes` |
| `ContainerCreating` | `FailedMount` from `kubelet` | 2, kubelet volumes, no sandbox yet (steps 10, 14b) | `kubectl -n $NS describe pod NAME` |
| `ContainerCreating`, sandbox retried | `FailedCreatePodSandBox` | 3 and 4, containerd and the CNI plugin (steps 15, 15b) | `docker exec $W ls /etc/cni/net.d /opt/cni/bin` |
| `ErrImagePull`, then `ImagePullBackOff` | `Failed` from `kubelet`, with the runtime's text | 6, containerd (step 11) | `docker exec $W crictl pull IMAGE` |
| `CreateContainerConfigError` | `Failed`, "couldn't find key" | 7, kubelet config (step 12) | `docker exec $W crictl ps -a --label io.kubernetes.pod.name=NAME` (empty) |
| `Error`, exit 255 | only `kubectl logs`: "exec format error" | 8, runc and the kernel (step 13) | `kubectl -n $NS logs NAME` |
| `RunContainerError` | last state `StartError`, exit 128 | 8, runc (step 14) | `docker exec $W crictl inspect ID` |
| `Error`, then `CrashLoopBackOff` | `BackOff`, `ATTEMPT` climbs, exit 3 | 9, the process (step 14) | `docker exec $W crictl logs ID` |
| `OOMKilled`, phase `Failed` | last state `OOMKilled`, `restartPolicy: Never` | 9, the kernel (step 20) | the [kernel log](#the-kernel-log-after-an-oom-kill-step-20), below |

The writer of the event tells you which component to read: the scheduler, the
kubelet or the runtime. For the sandbox and CNI rows, read `crictl` and the
node's files, not the Pod spec. For the exit-code rows, the message is in a
different place for each: in the runtime for `StartError`, and in the app's
own output for exit 255 and exit 3.

### A static Pod and its mirror Pod

A static Pod is not created through the API. The kubelet on a node reads its
manifest from a directory on that node and runs it. The API server only gets
a read-only mirror of the Pod, so you can see it with kubectl, but you cannot
manage it there. The directory is set by `staticPodPath`. The default is
empty, which means the kubelet runs no static Pods until a path is set
([static Pods][static]).

The commands in this part use four shell variables. `$W` is the container
name of the kind worker node. `$NS` is the restricted namespace the lab uses
for its Pods, `p19-03-start`. `$M` is the mirror Pod name, and `$DBG` is the
privileged namespace `p19-03-debug`, used later. Check the path on the worker:

```bash
docker exec $W grep staticPodPath /var/lib/kubelet/config.yaml
```

<!-- gate: output -->
```
staticPodPath: /etc/kubernetes/manifests
```

The script makes `static-web.yaml` from the `ok` Pod of step 5 with `sed`: it
renames the Pod and its label, and it deletes the `serviceAccountName` line. A
static Pod cannot refer to a ServiceAccount, and it cannot refer to a
ConfigMap or a Secret either, because the kubelet does not read them from the
API ([static Pods][static]). The result is a complete Pod with the baseline
from [01.01](../01-core-workloads/01-pods.md#baseline):

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: static-web
  namespace: p19-03-start
  labels: {app: static-web}
spec:
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 65534
    runAsGroup: 65534
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: app
      image: busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662 # busybox:1.36
      command: ["sleep", "3600"]
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
      resources:
        requests:
          cpu: 10m
          memory: 8Mi
        limits:
          memory: 64Mi
      volumeMounts:
        - name: tmp
          mountPath: /tmp
  volumes:
    - name: tmp
      emptyDir: {}
```

Copy the file into the kubelet's directory on the worker. The kubelet picks
it up on its next scan, with no restart:

```bash
docker exec -i $W sh -c 'cat > /etc/kubernetes/manifests/static-web.yaml' < static-web.yaml
```

The Pod runs in the namespace named in the manifest. The mirror Pod appears
in the API after a moment. Its name is the manifest's Pod name, a hyphen and
the node name:

```bash
kubectl -n $NS get pod $M -o wide
```

<!-- gate: output -->
```
NAME                                 READY   STATUS    RESTARTS   AGE   IP            NODE                      NOMINATED NODE   READINESS GATES
static-web-p19-03-startpath-worker   1/1     Running   0          2s    10.244.1.10   p19-03-startpath-worker   <none>           <none>
```

Here `$M` is `static-web-p19-03-startpath-worker`. The mirror is not a copy
you created. It carries metadata that ties it to the node. Read the owner and
the annotations:

```bash
kubectl -n $NS get pod $M -o json | jq -c '{owner: [.metadata.ownerReferences[] | {kind, name}], annotations: (.metadata.annotations | with_entries(select(.key | startswith("kubernetes.io/config"))))}'
```

<!-- gate: output -->
```
{"owner":[{"kind":"Node","name":"p19-03-startpath-worker"}],"annotations":{"kubernetes.io/config.hash":"f3295c4e4e1039734ba7284676dc0d61","kubernetes.io/config.mirror":"f3295c4e4e1039734ba7284676dc0d61","kubernetes.io/config.seen":"2026-12-12T04:47:33.473351568Z","kubernetes.io/config.source":"file"}}
```

The owner is a Node, not a controller such as a ReplicaSet. The annotations
say where the Pod came from. `kubernetes.io/config.source` is `file`, which
marks a static Pod. `config.hash` is the hash of the manifest, and
`config.mirror` is set to show this object is a mirror. `config.seen` records
when the kubelet first saw the file.

The container itself is still on the node, so the runtime lists it. The
label filter below finds it by Pod name:

```bash
docker exec $W crictl ps --label io.kubernetes.pod.name=$M
```

<!-- gate: output -->
```
CONTAINER           IMAGE               CREATED                  STATE               NAME                ATTEMPT             POD ID              POD                                  NAMESPACE
05f66c00ca76b       b116e15507444       Less than a second ago   Running             app                 0                   f3a0016926e0f       static-web-p19-03-startpath-worker   p19-03-start
```

Deleting the mirror through the API does not stop the Pod. The kubelet
notices the mirror is gone and creates it again. The container keeps running.
The lab checks this by recording the mirror's UID and the container id before
the delete, and again after it. This is a deliberate action, shown to make
the point that the kubelet owns the Pod and the API object is a reflection:

```bash
kubectl -n $NS delete pod $M
```

<!-- gate: output -->
```
pod "static-web-p19-03-startpath-worker" deleted from p19-03-start namespace
```

```bash
kubectl -n $NS get pod $M
```

<!-- gate: output -->
```
NAME                                 READY   STATUS    RESTARTS   AGE
static-web-p19-03-startpath-worker   1/1     Running   0          12s
```

Here `UID1` and `UID2` hold the mirror's UID before and after the delete, and
`C1` and `C2` hold the container id. The two checks print:

```bash
[ "$UID1" != "$UID2" ] && echo "mirror Pod UID: changed" || echo "mirror Pod UID: same"
```

<!-- gate: output -->
```
mirror Pod UID: changed
```

```bash
[ "$C1" = "$C2" ] && echo "container id: unchanged" || echo "container id: changed"
```

<!-- gate: output -->
```
container id: unchanged
```

The mirror is a new object with a new UID, and the container it reports is
the one that was already running. Removing the manifest is the way to stop a
static Pod. The kubelet watches the directory for file events and also rescans
it every `fileCheckFrequency`, which defaults to 20s ([kubelet config
types][kubelet-types]; the watch is in [`file_linux.go`][kl-file]). A first
version of the script checked 15 seconds after the removal and still found the
Pod, so the script now polls every 3 seconds for up to 90 seconds. The lab did
not time the removal or isolate the cause. The likely contributor is
termination: the Pod's PID 1 is `sleep`, which ignores `SIGTERM` as PID 1, and
the default `terminationGracePeriodSeconds` of 30 seconds has to pass before
the kubelet kills it ([01.02][p01-02]). The commands below are the removal and
the final check:

```bash
docker exec $W rm /etc/kubernetes/manifests/static-web.yaml
kubectl -n $NS get pod $M
```

<!-- gate: output -->
```
Error from server (NotFound): pods "static-web-p19-03-startpath-worker" not found
```

The `NotFound` shows the mirror is gone. Removing the mirror through the API
alone would not have done this.

A note on admission. The API server never saw the static Pod's manifest. It
saw the mirror Pod, which the kubelet created afterwards in a `restricted`
namespace. In step 17 the manifest met `restricted`; the lab did not try a
manifest that violates it. That is all the lab observed, and the chapter
claims no more. For how the
control plane runs as static Pods, and for the drills that break it, see
[19.05](05-control-plane-failure-drills.md). The hardening of the node that
holds the manifest directory is in
[05.06](../05-security/06-control-plane-and-node-hardening.md).

### Node tools from a debug Pod (steps 18 and 19)

The node container has `nsenter`, `ip`, `ss` and `ctr`, but not `tcpdump`,
`strace`, `perf` or `bpftrace`. On a kind node you can use `docker exec`, which
is the kind way and needs nothing more. On a production node the way in is
`kubectl debug node/...`, which starts a Pod on the node with an image that
brings the tools. The lab does both. `dx` is the lab's helper for running its
arguments inside the debug Pod. The debug image is `nicolaka/netshoot` v0.17,
pinned by digest, and `$NETSHOOT` holds its reference.

#### kubectl debug node, refused and then admitted (step 18)

`kubectl debug node` creates a Pod on the node. The Pod shares the node's
host namespaces and mounts the node's root filesystem. That is a lot of
access, so the namespace decides whether the Pod is allowed.
[08.03][p08-03-nl] shows the same refusal from the API side. It is repeated
here because step 19 depends on it and because the registered namespace is
this chapter's control for the threat table. The first
attempt is in the restricted namespace, where it should be refused. This is
a deliberate action:

```bash
kubectl debug node/$W -n $NS --image=$NETSHOOT --profile=sysadmin -- sleep 60
```

<!-- gate: output -->
```
Creating debugging pod node-debugger-p19-03-startpath-worker-zlj5k with container debugger on node p19-03-startpath-worker.
Error from server (Forbidden): pods "node-debugger-p19-03-startpath-worker-zlj5k" is forbidden: violates PodSecurity "restricted:latest": host namespaces (hostNetwork=true, hostPID=true, hostIPC=true), privileged (container "debugger" must not set securityContext.privileged=true), allowPrivilegeEscalation != false (container "debugger" must set securityContext.allowPrivilegeEscalation=false), unrestricted capabilities (container "debugger" must set securityContext.capabilities.drop=["ALL"]), restricted volume types (volume "host-root" uses restricted volume type "hostPath"), runAsNonRoot != true (pod or container "debugger" must set securityContext.runAsNonRoot=true), seccompProfile (pod or container "debugger" must set securityContext.seccompProfile.type to "RuntimeDefault" or "Localhost")
```

Each item in the message is one Pod Security check the Pod fails. The first
is the host namespaces, then the privileged flag, the hostPath volume that
mounts the node's root, and the missing `runAsNonRoot` and `seccompProfile`.
The [Pod Security Standards][pss] page lists the checks for each level. The
refusal is the control working, and it is the point of the restricted
namespace.

The same profile is admitted in `p19-03-debug`. That namespace enforces
`privileged`, so the Pod passes. Its `warn` label is still `restricted`, so
the API prints the same list as a warning. This is the expected result for a
debug namespace, and it is the only place the lab allows the Pod:

```bash
kubectl debug node/$W -n $DBG --image=$NETSHOOT --profile=sysadmin -- sleep 3000
```

<!-- gate: output -->
```
Creating debugging pod node-debugger-p19-03-startpath-worker-r9jqr with container debugger on node p19-03-startpath-worker.
Warning: would violate PodSecurity "restricted:latest": host namespaces (hostNetwork=true, hostPID=true, hostIPC=true), privileged (container "debugger" must not set securityContext.privileged=true), allowPrivilegeEscalation != false (container "debugger" must set securityContext.allowPrivilegeEscalation=false), unrestricted capabilities (container "debugger" must set securityContext.capabilities.drop=["ALL"]), restricted volume types (volume "host-root" uses restricted volume type "hostPath"), runAsNonRoot != true (pod or container "debugger" must set securityContext.runAsNonRoot=true), seccompProfile (pod or container "debugger" must set securityContext.seccompProfile.type to "RuntimeDefault" or "Localhost")
```

`$D` is the debug Pod's name, `node-debugger-p19-03-startpath-worker-r9jqr`.
Read the fields that make it powerful:

```bash
kubectl -n $DBG get pod $D -o json | jq -c '.spec | {hostPID, hostNetwork, hostIPC, privileged: .containers[0].securityContext.privileged, hostPaths: [.volumes[].hostPath.path | select(. != null)]}'
```

<!-- gate: output -->
```
{"hostPID":true,"hostNetwork":true,"hostIPC":true,"privileged":true,"hostPaths":["/"]}
```

That is the whole list of what the sysadmin profile gives: the host PID, network
and IPC namespaces, a privileged container, and a `hostPath` volume of `/`.
Anything that runs in the debug Pod can see every process on the node and
every network namespace, and can read and change the node's files. Keep these
Pods short-lived, and keep them in a namespace that only the platform team
can reach.

`kubectl debug` has profiles that set these fields in different amounts. The
`legacy` profile is the default, and the kubectl docs say it is planned for
deprecation. The others are `general`, `baseline`, `restricted`, `netadmin`
and `sysadmin`, and a privileged Pod needs `sysadmin` ([debug a running
Pod][debug]). Pick the weakest profile that does the job. For the node-level
runbook, which uses its own `node-debug` namespace, see
[08.03][p08-03-nl]. This lab's registered namespace is `p19-03-debug`.

The debug Pod is not deleted when the command ends ([debug a running
Pod][debug]). The lab's cluster delete removes it. On a real node, delete it
yourself with `kubectl delete pod`. The tools that the node image lacks are in
the debug image:

```bash
dx sh -c 'for t in nsenter ss ip tcpdump strace; do command -v $t; done'
```

<!-- gate: output -->
```
/usr/bin/nsenter
/sbin/ss
/sbin/ip
/usr/bin/tcpdump
/usr/bin/strace
```

#### Sockets, packets and system calls from outside the container (step 19)

The lab runs a `web` Pod and a `client` Pod in the restricted namespace, under
the default-deny NetworkPolicy and the two allows of step 4. Both are the `ok`
Pod of step 5 with another command. The web Pod runs busybox `httpd` on port
8080, and the client fetches the page every second from the web Pod's IP
(`WEBIP`, read from the API):

```yaml
      # web, labelled app: web
      command: ["sh", "-c", "echo hello-from-web > /tmp/index.html; exec httpd -f -p 8080 -h /tmp"]
```

```yaml
      # client, labelled app: client
      command: ["sh", "-c", "while true; do wget -q -T 2 -O /dev/null http://WEBIP:8080/; sleep 1; done"]
```

Inside its own PID namespace the web container is PID 1, but the node sees it
under a PID of its own. Ask the runtime for that PID. The debug Pod runs
`crictl` through `chroot /host`, so it uses the node's own binary and runtime
socket:

```bash
echo "the web container is PID $WPID on the node"
```

<!-- gate: output -->
```
the web container is PID 3665 on the node
```

```bash
dx chroot /host crictl inspect "$(cid web)" | jq .info.pid
```

<!-- gate: output -->
```
3665
```

`cid` is the lab's helper that looks up the web container's id. The `.info.pid`
field of `crictl inspect` is the container's init PID on the node, and
`$WPID` holds that value.

The capture technique and the `NET_RAW` refusal under `restricted` are in
[02.07](../02-networking/07-service-data-path.md#step-9-a-capture-beside-a-restricted-pod),
which captures at three points. This step adds the node-side PID lookup with
`crictl` and the `strace` view.

With the PID, a process outside the container can enter its namespaces
([nsenter(1)][nsenter]: `-t` names the target process, `-n` the network
namespace, `-m` the mount namespace and `-p` the PID namespace). From the
workstation, `docker exec` into the node container runs `nsenter` there. This
is the kind way, and it needs no debug Pod, because the node image has
`nsenter` and `ip`. The `ip` command then shows the interfaces the container
sees, and the container's image needs neither tool:

```bash
docker exec $W nsenter -t "$WPID" -n ip -br addr
```

<!-- gate: output -->
```
lo               UNKNOWN        127.0.0.1/8 ::1/128 
eth0@if12        UP             10.244.1.11/24 fe80::83a:8aff:febb:a590/64 
```

The same command through the debug Pod gives the same answer:

```bash
dx nsenter -t "$WPID" -n ip -br addr
```

<!-- gate: output -->
```
lo               UNKNOWN        127.0.0.1/8 ::1/128 
eth0@if12        UP             10.244.1.11/24 fe80::83a:8aff:febb:a590/64 
```

The socket table, read from inside the container's network namespace, shows
what the web Pod listens on:

```bash
dx nsenter -t "$WPID" -n ss -tlnp
```

<!-- gate: output -->
```
State  Recv-Q Send-Q Local Address:Port Peer Address:PortProcess
LISTEN 0      9                  *:8080            *:*    users:(("httpd",pid=3665,fd=3))
```

The `-m` and `-p` flags enter the mount and PID namespaces too. The process
list then matches what the container sees, with `httpd` as PID 1:

```bash
dx nsenter -t "$WPID" -m -p ps
```

<!-- gate: output -->
```
PID   USER     TIME  COMMAND
    1 nobody    0:00 httpd -f -p 8080 -h /tmp
   15 root      0:00 ps
```

Next, the packets. The node image has no `tcpdump`, so this runs from the
debug Pod, in the web Pod's network namespace, on `eth0`. The client Pod
fetches the page every second, so traffic arrives on its own. `-l` makes the
output line-buffered, which the pipe to `grep` needs (the lab printed
"packets captured" first without it). `-c 8` stops after eight packets, and
`timeout` stops the capture if none come. The lab's filter keeps only the
lines that matter for this request:

```bash
dx nsenter -t "$WPID" -n timeout 20 tcpdump -l -nn -i eth0 -c 8 -A 'tcp port 8080' 2>&1 | grep -E 'listening|IP |GET|Host:|User-Agent|packets captured'
```

<!-- gate: output -->
```
listening on eth0, link-type EN10MB (Ethernet), snapshot length 262144 bytes
04:49:53.894678 IP 10.244.1.12.56424 > 10.244.1.11.8080: Flags [S], seq 3793250544, win 64240, options [mss 1460,sackOK,TS val 1938621721 ecr 0,nop,wscale 10], length 0
04:49:53.894695 IP 10.244.1.11.8080 > 10.244.1.12.56424: Flags [S.], seq 2997600423, ack 3793250545, win 65160, options [mss 1460,sackOK,TS val 178108599 ecr 1938621721,nop,wscale 10], length 0
04:49:53.894733 IP 10.244.1.12.56424 > 10.244.1.11.8080: Flags [.], ack 1, win 63, options [nop,nop,TS val 1938621721 ecr 178108599], length 0
04:49:53.894803 IP 10.244.1.12.56424 > 10.244.1.11.8080: Flags [P.], seq 1:80, ack 1, win 63, options [nop,nop,TS val 1938621721 ecr 178108599], length 79: HTTP: GET / HTTP/1.1
...GET / HTTP/1.1
Host: 10.244.1.11:8080
User-Agent: Wget
04:49:53.894815 IP 10.244.1.11.8080 > 10.244.1.12.56424: Flags [.], ack 80, win 64, options [nop,nop,TS val 178108599 ecr 1938621721], length 0
04:49:53.895221 IP 10.244.1.11.8080 > 10.244.1.12.56424: Flags [P.], seq 1:209, ack 80, win 64, options [nop,nop,TS val 178108600 ecr 1938621721], length 208: HTTP: HTTP/1.1 200 OK
04:49:53.895244 IP 10.244.1.12.56424 > 10.244.1.11.8080: Flags [.], ack 209, win 63, options [nop,nop,TS val 1938621722 ecr 178108600], length 0
04:49:53.895267 IP 10.244.1.11.8080 > 10.244.1.12.56424: Flags [P.], seq 209:224, ack 80, win 64, options [nop,nop,TS val 178108600 ecr 1938621722], length 15: HTTP
8 packets captured
```

The capture shows the three-way handshake (`[S]`, `[S.]`, `[.]`), the request
(`GET / HTTP/1.1`, with `Wget` as its User-Agent), and the reply
(`HTTP/1.1 200 OK`). Everything here is plain text. The `-A` flag prints the
payload, so a capture can hold cookies, tokens and passwords sent in the
clear. Treat a capture file like a Secret: keep it on the node or the debug
Pod only for as long as you need it, delete it, and do not paste it into a
ticket or a chat.

Last, the system calls. `strace` attaches to the running `httpd` process with
`-p`. `-f` follows the forked child that serves each request, `-e trace=`
filters to the calls that matter, and `-tt` adds microsecond timestamps
([strace(1)][strace]). The command is capped at six seconds, and the output is
cut to ten lines:

```bash
dx sh -c "timeout 6 strace -f -p $WPID -e trace=accept4,read,write -tt 2>&1 | head -n 10"
```

<!-- gate: output -->
```
strace: Process 3665 attached
strace: Process 3972 attached
[pid  3972] 04:49:54.898645 read(0, "GET / HTTP/1.1\r\nHost: 10.244.1.1"..., 1024) = 79
[pid  3972] 04:49:54.899145 read(4, "TZif2\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0"..., 4096) = 114
[pid  3972] 04:49:54.899266 read(4, "TZif2\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0"..., 4096) = 60
[pid  3972] 04:49:54.899394 write(1, "HTTP/1.1 200 OK\r\nDate: Sat, 12 D"..., 208) = 208
[pid  3972] 04:49:54.899932 +++ exited with 0 +++
strace: Process 3974 attached
[pid  3974] 04:49:55.902528 read(0, "GET / HTTP/1.1\r\nHost: 10.244.1.1"..., 1024) = 79
[pid  3974] 04:49:55.902893 read(4, "TZif2\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0"..., 4096) = 114
```

Each forked child reads the request from fd 0 and writes the reply to fd 1.
The `read(4, "TZif2...")` lines between them read a timezone data file, which
is consistent with the child formatting the `Date` header of the reply.
The filter asked for `accept4` too, and these ten lines hold none. The lab
did not look into why, so the trace shows the child that serves each request
and not the parent's accept. The program may use a different call, such as
`accept`, which the lab did not check. When a call you expect is missing,
widen the filter to `-e trace=network`, which covers the socket calls.

`strace` needs the `CAP_SYS_PTRACE` capability to attach to a process it did
not start when the kernel's Yama `ptrace_scope` is 1 or higher, which limits
tracing to a process's own descendants unless the tracer has that capability
([Yama][yama]). The lab did not read the host's value. The debug Pod is
privileged, so it has the capability, and a
workload Pod that follows the baseline does not. That is the same
root-equivalent access as before. A packet capture holds whatever crossed the
wire, so treat a capture as a Secret. The manual page [strace(1)][strace]
is the reference for each flag.

On a production node, `kubectl debug node` needs a working API server, so it
is the tool for the outages where the API still answers. [19.05][p19-05] says
what to do when it does not.

### The kernel log after an OOM kill (step 20)

The next check is what the kernel records when a container runs out of
memory. This is a deliberate action: a Pod runs `tail /dev/zero` under a 64Mi
memory limit, with `restartPolicy: Never`. The `tail` reads an endless stream
of zero bytes and keeps them in memory, so the memory cgroup runs out. The
manifest is complete and carries the baseline:

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: hog
  namespace: p19-03-start
  labels: {app: hog}
spec:
  serviceAccountName: p19-03-app
  restartPolicy: Never
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 65534
    runAsGroup: 65534
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: hog
      # busybox:1.36, pinned by its index digest
      image: busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662
      command: ["tail", "/dev/zero"]
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
      resources:
        requests:
          cpu: 10m
          memory: 8Mi
        limits:
          memory: 64Mi
      volumeMounts:
        - name: tmp
          mountPath: /tmp
  volumes:
    - name: tmp
      emptyDir: {}
```

For `hog`, `st` shows that the container was killed for memory, not that it
ran and exited:

```bash
st hog
```

<!-- gate: output -->
```
{"phase":"Failed","node":"p19-03-startpath-worker","state":{"terminated":"OOMKilled"},"last_exit":{"reason":null,"exitCode":null},"restarts":0,"not_true":["PodReadyToStartContainers","Ready","ContainersReady"]}
```

The phase is `Failed` and the terminated reason is `OOMKilled`. The Pod never
became ready. The restart count is 0, because `restartPolicy: Never` means
the kubelet does not restart it. For how the kubelet handles memory limits
and eviction on the node, see [19.01](01-kubelet-configuration-and-eviction.md).
For the cgroup side of the same limit, see
[19.02](02-cgroups-throttling-and-pressure.md).

The kernel's own account is in the ring buffer, and `dmesg` reads it from the
debug Pod. A kind node shares the host's kernel, so this is the host's ring
buffer and its timestamps differ from host to host. `$HUID` is the Pod UID of
`hog` with its dashes turned into underscores. The first command finds the Pod's
slice in the cgroup tree that the kubelet built for it
([19.02](02-cgroups-throttling-and-pressure.md) reads that tree):

```bash
dx sh -c "dmesg | grep -F '$HUID' | grep -o 'kubelet-kubepods-burstable-pod[0-9a-f_]*.slice' | head -n 1"
```

<!-- gate: output -->
```
kubelet-kubepods-burstable-podb06ae756_6f41_4b56_ac34_10cceffe9ee2.slice
```

The slice name holds the Pod UID with its dashes turned into underscores. The
second command reads the OOM record for that Pod:

```bash
dx sh -c "dmesg | grep -F '$HUID' | grep -E '\] oom-kill:' | sed -E 's/oom-kill:(constraint=[A-Z_]+).*(task=[^,]*,pid=[0-9]+,uid=[0-9]+).*/\1 \2/'"
```

<!-- gate: output -->
```
[4860717.916689] constraint=CONSTRAINT_MEMCG task=tail,pid=2784181,uid=65534
```

`CONSTRAINT_MEMCG` says the kernel chose this kill because the Pod's memory
cgroup hit its limit, not because the whole node ran short. The `task`, `pid`
and `uid` fields name the process that was killed, which runs as UID 65534,
the same user as the `runAsUser` in the manifest. The third command prints the
kill line itself:

```bash
dx sh -c "dmesg | grep -E 'Killed process [0-9]+ \(tail\)' | tail -n 1 | cut -c1-200"
```

<!-- gate: output -->
```
[4860717.916802] Memory cgroup out of memory: Killed process 2784181 (tail) total-vm:69212kB, anon-rss:64912kB, file-rss:2128kB, shmem-rss:0kB, UID:65534 pgtables:180kB oom_score_adj:999
```

The two kernel lines and the `OOMKilled` state from `st` describe the same
event from three sides: the kernel's cgroup decision, the process it killed,
and the phase the API reports. When a Pod shows `OOMKilled`, read the kernel
log on the node before you raise the limit. The limit may be right, and the
process may be the problem.

### Exhaustion inside the Pod boundary (steps 20b to 20g)

An OOM kill is the limit that a node can see. The three limits in this part
are enforced by the kernel inside the Pod's cgroup, its network namespace or
the process's own rlimit. The kernel refuses the call that goes over the
limit, and the process that made the call gets an error. The Pod keeps
running, and the kubelet usually sees nothing: step 20e shows the Pod as
`Running restarts=0` while its processes cannot fork.

A second script, `labs/19-03-exhaustion.sh`, runs these steps. It numbers them
20b to 20g and 25b, so they sit beside step 20 above. It makes its own kind
cluster, `p19-03-exhaustion`, and runs its Pods in the namespace
`p19-03-limits`, at `restricted`. In the commands below, `$NS` is that
namespace, `$W` is the worker's node container and `$DROPIN` is
`/etc/kubernetes/kubelet.conf.d`. Three helpers of the script read the node:
`cfg` runs `jq` on the worker kubelet's `configz` answer, `pidsof POD` prints
four files of the Pod's cgroup on the worker ([19.02](02-cgroups-throttling-and-pressure.md)
reads that tree), and `limits NODE` counts the Pod
cgroups on a node by their `pids.max`.

Every Pod in these steps comes from one function of the script. It carries the
baseline from [01.01](../01-core-workloads/01-pods.md#baseline), and the Pods
differ only in their name, image, program and sysctls. The scratch `emptyDir`
has a `sizeLimit` of 64Mi, as 01.01 asks. The `ports` Pod, in the last part of this section, shows what
differs.

Conntrack is not induced. The conntrack limit and hash table are
kernel-global, so every kind node and the host share them, while the count is
per network namespace. A flood would use memory the host also needs (the
[02.07 threats table][t-0207] describes what a full table looks like without
causing one). Step 20g only reads the two counters. The maximum differed
between two recordings of the script: 262144 in the recording below and
1048576 in [an earlier one][run-exh-1]. The maximum depends on the host, so
read it before you rely on it.

[19.01](01-kubelet-configuration-and-eviction.md) covers the node's
`pid.available` eviction signal, and its Cited, not run list says why
`PIDPressure` did not appear there: no threshold was set. The lab here made
the per-Pod limit, not `PIDPressure`.

#### Process IDs: the kubelet's Pod PID limit (steps 20d and 20e)

The kubelet can cap the number of processes in each Pod with `podPidsLimit`.
Its default is -1, which means no per-Pod cap. Step 20d reads the value, adds a
drop-in file with 64 and restarts the kubelet. It uses the same `--config-dir`
mechanism as step 24b below, and each drop-in file must carry its own
`apiVersion` and `kind` ([kubelet configuration file][kubelet-config-file]):

```bash
cfg -c '.kubeletconfig.podPidsLimit'
docker exec $W sh -c "mkdir -p $DROPIN; printf ' --config-dir=$DROPIN' >> /etc/default/kubelet"
printf 'apiVersion: kubelet.config.k8s.io/v1beta1\nkind: KubeletConfiguration\npodPidsLimit: 64\n' | docker exec -i $W sh -c "cat > $DROPIN/20-pids.conf"
restart_kubelet
cfg -c '.kubeletconfig.podPidsLimit'
```

<!-- gate: output -->
```
-1
# ...
64
```

The first value is before the drop-in, and the second is after the restart.
Step 20e then runs a fork loop in a Pod named `forker`. The script's
`fork.py` calls `os.fork()` until the kernel refuses. This is a deliberate
action, and the Pod's own limit contains it:

```python
import os, time
kids = []
try:
    while len(kids) < 1000:
        pid = os.fork()
        if pid == 0:
            os.execv("/bin/sleep", ["sleep", "300"])
        kids.append(pid)
except OSError as e:
    print(f"fork refused after {len(kids)} children: {e}", flush=True)
time.sleep(3600)
```

```bash
kubectl -n $NS logs forker
kubectl -n $NS get pod forker -o jsonpath='{.status.phase} restarts={.status.containerStatuses[0].restartCount}{"\n"}'
```

<!-- gate: output -->
```
fork refused after 62 children: [Errno 11] Resource temporarily unavailable
# ...
Running restarts=0
```

The error is `EAGAIN` from `fork(2)`, which prints as `Resource temporarily
unavailable`. The fork(2) page says the call returns it when the PID limit of
the cgroup's PID controller is reached, and also when `RLIMIT_NPROC`,
`kernel.threads-max` or `kernel.pid_max` is reached ([fork(2)][man-fork]). So
the message alone does not name the limit. The node shows the event in the
Pod's cgroup, and the `max` counter below tells the cgroup limit from the
other three:

```bash
pidsof forker
```

<!-- gate: output -->
```
pids.max: 64
pids.current: 64
pids.peak: 64
pids.events: max 1
```

On cgroup v2, `pids.max` is the limit, `pids.current` and `pids.peak` count
the processes, and the `max` counter in `pids.events` rises each time the
limit is hit ([cgroup v2][cgroup-v2]). The 64 is a count of tasks, not of
children: threads count as well as processes, because the controller counts
thread IDs ([cgroup v2][cgroup-v2]). A JVM or a Go service that starts many
threads can reach the limit without a fork loop. The lab did not list the
Pod's processes, so this is inferred: 62 children, the Python process and the
Pod's pause process make 64.

A shell in the Pod cannot start a pipeline either. An `exec` can still start
its process, and the `ps` line count of 65 shows that it did. The kernel does
not block a process from joining a cgroup, so `pids.current` can exceed
`pids.max` ([cgroup v2][cgroup-v2]). That is the probable reason, and the lab
did not test it. The `ls | wc -l` pipeline needs a fork and fails, and the
counter rises from 1 to 4. The counter counts attempts that hit the limit,
including the exec path, so one failed command can add more than one. Do not
read it as one event per command:

```bash
kubectl -n $NS exec forker -- ps | wc -l
kubectl -n $NS exec forker -- sh -c 'ls | wc -l'; echo "exit status $?"
pidsof forker | grep events
```

<!-- gate: output -->
```
65
# ...
sh: line 0: can't fork: Resource temporarily unavailable
command terminated with exit code 2
exit status 2
# ...
pids.events: max 4
```

The neighbour Pod on the same node runs the same pipeline and succeeds,
because its cgroup has its own count:

```bash
kubectl -n $NS exec neighbour -- sh -c 'ls | wc -l'; echo "exit status $?"
```

<!-- gate: output -->
```
19
exit status 0
```

The kubelet sets a Pod's `pids.max` only when `podPidsLimit` is above zero
([kubelet types, v1.37.2][kl-types-137] and [Pod container manager,
v1.37.2][kl-cm-137]). The listing below counts the Pod cgroups on each node
by their `pids.max`. The control plane kept the default, so all nine read
`max`. On the worker, two read 64 and two read `max`. The two with `max` are
the older Pods, made before the restart, and that is inferred, because the
listing does not name them. The limit reaches only Pods that the kubelet makes
after the setting:

```bash
limits $CP
limits $W
```

<!-- gate: output -->
```
      9 max
# ...
      2 64
      2 max
```

The Pod stayed `Running`. In the lab nothing restarted it. Whether a Pod
restarts depends on how the process reacts and on its probes
([pid-limiting][k8s-pid-limits]), so the log line and the `pids.events`
counter are the signals to watch. The lab's 64 is for the demo. A real limit
should sit above the peak thread count of the busiest legitimate Pod.

Cited, not run: cAdvisor documents `container_threads` and
`container_threads_max` as Prometheus metrics ([cAdvisor
metrics][cadvisor-prom]), which may serve for an alert on a Pod near its
limit. The lab did not scrape them, and the chapter does not claim that
`pids.events` is exported.

Cited, not run: a Pod can set its own limit with `spec.resources.limits.pids`.
That field is Alpha since v1.38 and disabled by default, behind the
`PerPodPIDLimit` gate on the API server and the kubelet, and it needs cgroup
v2. The effective limit is the lower of the node's `podPidsLimit` and the
Pod's value. With a node limit of -1 the Pod's value applies as it is
([pid-limiting][k8s-pid-limits]). Kubernetes v1.38.0 is out (`stable.txt` at
dl.k8s.io returned it on 2026-12-21), and a v1.38 node could run the field.
The guide's labs pin v1.37, and the lab cluster is v1.37, so it was not run.
The `pid.available` eviction signal does not enforce the limit, so a fast
growth of processes can still reach the node's limit.

#### Open files: nofile (step 20f)

Step 20f shows the open-file limit. This is a deliberate action. The script's
`nofile.py` lowers its soft limit to 32 with `setrlimit`, then opens
`/dev/null` until `open` fails. Two Pods run it, `nofile-glibc` on a glibc
image and `nofile-musl` on a musl image:

```bash
kubectl -n $NS logs nofile-glibc
kubectl -n $NS logs nofile-musl
```

<!-- gate: output -->
```
inherited: Max open files            2147483584           2147483584           files
after setrlimit: Max open files            32                   2147483584           files
opened 29 files, then errno 24 (EMFILE): Too many open files
# ...
opened 29 files, then errno 24 (EMFILE): No file descriptors available
```

The process stopped at 29 files. The other three of its 32 were already in
use, probably the standard streams, which is inferred. `EMFILE` is the
per-process limit, and `ENFILE` is the system-wide limit ([open(2)][man-open]).
The text of errno 24 depends on the C library: glibc prints `Too many open
files` and musl prints `No file descriptors available`. To find this error in
a log, search for the errno or for both strings.

`EMFILE` is not always `RLIMIT_NOFILE`. `inotify_init` also returns it
when the per-user `fs.inotify.max_user_instances` limit is hit
([inotify_init(2)][man-inotify-init], [inotify(7)][man-inotify]). Raising `nofile` does not fix that one. Read
`/proc/PID/limits` first, then `fs.inotify.max_user_instances`. The
[08.03 playbook](../08-day-2-operations/03-troubleshooting-playbook.md) shows a
kubelet that failed to restart with "too many open files" from that limit.

Both containers started with a limit of 2147483584, which is very high. It
comes from containerd's unit on the node. The kind node sets
`LimitNOFILE=infinity`, and containerd's own process shows the same number:

```bash
docker exec $W systemctl show containerd -p LimitNOFILE -p LimitNOFILESoft
docker exec $W sh -c 'grep "open files" /proc/$(pgrep -x containerd)/limits'
```

<!-- gate: output -->
```
LimitNOFILE=infinity
LimitNOFILESoft=infinity
# ...
Max open files            2147483584           2147483584           files
```

containerd 2.0 removed the explicit `LimitNOFILE` from its reference unit, and
containerd's limits pass to its containers. The notes say that with a systemd
older than 240, an explicit `LimitNOFILE` is needed, or else the limit falls
back to the kernel default of 4096 ([containerd 2.0 notes][cd-2-0]). The kind
node sets `infinity`, so the lab lowers the soft limit from inside the
container instead.

A Pod cannot set the limit on v1.37. The two searches below find no rlimit
field in the Pod-level security context or in the container-level one.
KEP-5758 proposes a per-container `ulimits` field as Alpha in v1.38, behind
the `ContainerUlimits` gate, and the lab did not run it ([KEP-5758][kep-5758]):

```bash
kubectl explain pod.spec.securityContext --recursive | grep -ic 'rlimit\|nofile\|ulimit'
kubectl explain pod.spec.containers.securityContext --recursive | grep -ic 'rlimit\|nofile\|ulimit'
```

<!-- gate: output -->
```
0
# ...
0
```

ENFILE was not induced. The system-wide file count is read only. Its first
number is the count of allocated file handles on the node:

```bash
docker exec $W cat /proc/sys/fs/file-nr
```

<!-- gate: output -->
```
2907    0   9223372036854775807
```

#### Ephemeral ports: a safe sysctl for one Pod (step 20g)

Step 20g sets a namespaced sysctl on one Pod. A Pod's `securityContext.sysctls`
list sets kernel parameters in the Pod's own namespaces. Most of them are not
safe to set, and the restricted level admits only a short list. This is a
deliberate action: a Pod with `vm.swappiness`, which is not on the list. It is
a Pod like `ports` below, with that sysctl and a sleep program, and the API
server refuses it at admission:

```bash
kubectl apply -f swappy.yaml
```

<!-- gate: output -->
```
Error from server (Forbidden): error when creating "swappy.yaml": pods "swappy" is forbidden: violates PodSecurity "restricted:latest": forbidden sysctls (vm.swappiness)
```

The second Pod sets `net.ipv4.ip_local_port_range`, which is on the safe list.
The Baseline level's allowed values include it, and restricted inherits them
([Pod Security Standards][pss]). The sysctl page marks the safe sysctls as
stable since v1.21 ([sysctl page][k8s-sysctl]). The `ports` Pod is the
[baseline](../01-core-workloads/01-pods.md#baseline) with a sysctl, an image and a program changed. Its
range holds 16 ports, 32768 to 32783, and the container's program fills them:

```yaml
spec:
  securityContext:
    sysctls: [{name: net.ipv4.ip_local_port_range, value: "32768 32783"}]
  containers:
    - name: app
      image: docker.io/library/python@sha256:b47659d21a60135f52f162f9a9234784dcef99bdbaf6cd57c8486bfd0eddb29d
      command: ["python", "-c"]
      args:
        - |
          import socket, threading
          srv = socket.socket()
          srv.bind(("127.0.0.1", 9000))
          srv.listen(128)
          held = []
          threading.Thread(target=lambda: [held.append(srv.accept()) for _ in iter(int, 1)], daemon=True).start()
          print("ephemeral range:", open("/proc/sys/net/ipv4/ip_local_port_range").read().split())
          clients = []
          try:
              while True:
                  clients.append(socket.create_connection(("127.0.0.1", 9000)))
          except OSError as e:
              print(f"connected {len(clients)} times to one address, then errno {e.errno}: {e.strerror}")
```

The script holds the whole Pod, with the rest of the baseline.

The Pod's program listens on loopback, then connects to that one address and
port until a connection fails:

```bash
kubectl -n $NS logs ports
```

<!-- gate: output -->
```
ephemeral range: ['32768', '32783']
connected 16 times to one address, then errno 99: Address not available
```

The range has 16 ports, so 16 connections to one destination address and port
use all of them. The 17th fails with `EADDRNOTAVAIL`, errno 99
([connect(2)][man-connect]). The sysctl is per network namespace, so a
neighbour Pod and the node keep the default range:

```bash
kubectl -n $NS exec neighbour -- cat /proc/sys/net/ipv4/ip_local_port_range
docker exec $W cat /proc/sys/net/ipv4/ip_local_port_range
```

<!-- gate: output -->
```
32768   60999
# ...
32768   60999
```

The default range is 32768 to 60999 ([ip-sysctl][ip-sysctl]), which has 28,232
ports. That count is arithmetic (60999 minus 32768, plus 1), not a measured
value. A client that makes that many connections to one destination address
and port runs out in the same way, unless it spreads its connections over
several destinations.

The conntrack counters are read in the same step, and only read:

```bash
docker exec $W sh -c 'cat /proc/sys/net/netfilter/nf_conntrack_count /proc/sys/net/netfilter/nf_conntrack_max'
```

<!-- gate: output -->
```
202
262144
```

The first is `nf_conntrack_count`, the number of flow entries now allocated,
and the second is `nf_conntrack_max` ([conntrack sysctls][ct-sysctl]).

A client that opens many short connections to one destination leaves each
closed connection in TIME_WAIT, and those sockets keep their ports. The check is to count them in the network namespace that has the
problem, with `ss -s` and `ss -Htan state time-wait | wc -l`. The lab ran
both on the worker node. The lab did not make the 15 sockets it found on
purpose, and the count is small, so the commands are only shown working:

```bash
docker exec $W sh -c 'ss -s | sed -n "1,2p"'
docker exec $W sh -c 'ss -Htan state time-wait | wc -l'
```

<!-- gate: output -->
```
Total: 102
TCP:   236 (estab 14, closed 216, orphaned 0, timewait 15)
# ...
15
```

Cited, not run: for a Pod's namespace, run the same `ss` from the node with
`nsenter -t PID -n`, as step 19 does. The lab did not read a Pod's TIME_WAIT
count, and it did not make a client that fills the range with TIME_WAIT
sockets.

### perf and bpftrace: where to go next

`perf` and `bpftrace` are the next tools to learn, and the lab does not run
them. Neither is in the node image, and the lab did not run either from the
debug image. `perf` (perf_events) is a Linux profiling tool for performance
counters, tracepoints, kprobes and uprobes ([perf wiki][perf]) and is the
tool for a CPU profile. `bpftrace` is "a general purpose tracing tool and
language for Linux" ([bpftrace][bpftrace]) and is the tool for eBPF
one-liners. What a debug Pod would need to run either tool was not tested.
[Chapter 20.05][c2005] runs both on a Linux host with `sudo`, names the
capabilities that cover them and says why that access belongs to the node's
operators. Read it before you give either tool to a Pod.

### The containerd configuration (step 21)

The kubelet does not pull images or start containers itself. It asks the
container runtime to do both through the Container Runtime Interface, and on
this node that runtime is containerd 2.3.4. Before you change the pull path,
read the configuration containerd is running with. `containerd config dump`
prints the configuration as containerd sees it after it has loaded its files:

```bash
docker exec $W containerd config dump 2>/dev/null | grep -nE "^version|config_path|SystemdCgroup|snapshotter =|sandbox =|default_runtime_name"
```

<!-- gate: output -->
```
1:version = 4
17:    snapshotter = 'overlayfs'
28:      sandbox = 'registry.k8s.io/pause:3.10'
31:      config_path = ''
61:      default_runtime_name = 'runc'
77:          snapshotter = ''
90:            SystemdCgroup = true
103:          snapshotter = ''
108:            SystemdCgroup = true
172:    plugin_config_path = '/etc/nri/conf.d'
264:    config_path = ''
```

The dump says `version = 4`. containerd reports the migrated form of its
configuration, which can differ from the file on disk, and it may print a
migration warning on stderr, which the command drops with `2>/dev/null`. The
lab did not record that warning. The registry settings sit in the
`config_path` lines.

Read the lines that matter for the pull path:

- Line 17, `snapshotter = 'overlayfs'`, is the snapshotter that unpacks image
  layers into the container's root filesystem.
- Line 28, `sandbox = 'registry.k8s.io/pause:3.10'`, is the pause image that
  holds each Pod's network namespace.
- Line 61, `default_runtime_name = 'runc'`, makes runc the runtime for Pods
  that do not name a RuntimeClass.
- Lines 90 and 108, `SystemdCgroup = true`, set the systemd cgroup driver.
- Lines 31 and 264, `config_path = ''`, are the registry host directory. It
  is empty, but containerd still reads a `hosts.toml` under
  `/etc/containerd/certs.d`. The [registry host reference][cd-registry] says
  that with no registry-specific options set, `config_path` defaults to
  `/etc/containerd/certs.d:/etc/docker/certs.d`. The mirror in step 22 is
  found under `/etc/containerd/certs.d` with the setting left empty, so the
  lab shows that default working. A dump that prints an empty `config_path`
  does not mean that no mirror is configured.

In containerd 2.x the CRI settings sit in two plugin sections. The runtime
settings are under `io.containerd.cri.v1.runtime`. The image settings, which
include the snapshotter, the sandbox image and the registry host directory,
are under `io.containerd.cri.v1.images`. The
[CRI configuration reference][cd-cri-config]
gives the full layout.

The CNI paths come from the runtime section. `crictl info` reports them as
the runtime sees them:

```bash
docker exec $W crictl info | jq -c '.config.cni'
```

<!-- gate: output -->
```
{"binDir":"","binDirs":["/opt/cni/bin"],"confDir":"/etc/cni/net.d","confTemplate":"","ipPref":"","maxConfNum":1,"setupSerially":false,"useInternalLoopback":false}
```

`binDirs` is where containerd looks for CNI plugin binaries, and `confDir`
is where it looks for network configuration files. `maxConfNum` of 1 is the
default that makes containerd load a single file from `confDir`, which is why
the `05-` file in step 15b hid the real one. When a Pod sandbox fails
on networking, these are the two paths to check first.

Last, look at the containerd directory on the node:

```bash
docker exec $W sh -c 'ls /etc/containerd; ls /etc/containerd/certs.d 2>&1 | head -n 5'
```

<!-- gate: output -->
```
config.toml
cri-base.json
ls: cannot access '/etc/containerd/certs.d': No such file or directory
```

The node starts with a `config.toml` and a `cri-base.json` and no registry
host directory. Nothing redirects image pulls until you create one. Step 22
does that, and it needs no edit of `config.toml`. The gVisor edit to this same
runtime file, followed by a containerd restart, is in
[05.05](../05-security/05-kernel-isolation.md) and is not repeated here.

### A pull-through mirror and hosts.toml (step 22)

A pull-through mirror is a registry that fetches an image from its upstream
the first time a node asks for it, keeps a copy, and serves later requests
from that copy. Here the mirror is `registry:2`, pinned by its index digest
`sha256:a3d8aaa63ed8681a604f1dea0aa03f100d5895b6a58ace528858a7b332415373`,
which reports registry version 2.8.3. `$REGISTRY` holds that digest-pinned
reference, and `$MIRROR` is the mirror's container name.

The container runs on the kind network so the node can reach it by name. It
is read-only with a tmpfs for its storage, drops every capability, refuses
new privileges and has a 256 MiB memory limit:

```bash
docker run -d --name $MIRROR --network kind --memory 256m --read-only --tmpfs /var/lib/registry --cap-drop ALL --security-opt no-new-privileges -e REGISTRY_PROXY_REMOTEURL=https://registry-1.docker.io $REGISTRY >/dev/null && echo "mirror started"
```

<!-- gate: output -->
```
mirror started
```

`REGISTRY_PROXY_REMOTEURL` sets `proxy.remoteurl` in the registry's
configuration. An environment variable overrides the matching config key, as
the [configuration reference][dist-config] describes. A registry that proxies
mirrors one upstream only, so this mirror fronts Docker Hub alone. The
[mirror recipe][dist-mirror] also describes a `ttl` for cached content, which
defaults to 168h.

Check that the registry answers:

```bash
docker exec $W curl -s http://$MIRROR:5000/v2/; echo
```

<!-- gate: output -->
```
{}
```

Now tell containerd to send Docker Hub pulls to the mirror. containerd reads
a `hosts.toml` file from a directory named after the registry, under the
registry host directory. The file names the upstream as `server` and lists
the hosts to try first:

```bash
docker exec -i $W sh -c 'mkdir -p /etc/containerd/certs.d/docker.io && cat > /etc/containerd/certs.d/docker.io/hosts.toml' <<TOML
server = "https://registry-1.docker.io"

[host."http://$MIRROR:5000"]
  capabilities = ["pull", "resolve"]
TOML
docker exec $W cat /etc/containerd/certs.d/docker.io/hosts.toml
```

<!-- gate: output -->
```
server = "https://registry-1.docker.io"

[host."http://p19-03-mirror:5000"]
  capabilities = ["pull", "resolve"]
```

`$MIRROR` expands to the container name, `p19-03-mirror`, which resolves on
the kind network. containerd tries the `[host]` table first and `server` last.
The `capabilities` line limits that host to `pull` and `resolve`. The
[hosts reference][cd-hosts] says that a change under the registry host
directory needs no containerd restart, and the lab does not restart
containerd here.

The lab host's own harness puts pull-through caches in front of Docker Hub
and other registries for every kind node it creates. Before it writes the
file above, the script moves any existing `docker.io` entry aside. None
existed in the recording, because step 21 shows no `certs.d` directory on the
node. Your node will not have the harness's caches either. The `hosts.toml`
above is what sends the pulls through this mirror on a node that has no cache
of its own.

Pull two images through `crictl`, each by digest. The lab's `cpull` helper
runs `crictl pull` on the node, with a timeout and up to three tries, because
Docker Hub is a network away:

```bash
cpull $PY
```

<!-- gate: output -->
```
Image is up to date for sha256:a474cc5c9c00fb7c2f01477ea411af348cab18ee8d54135f3f18010e39d9d777
```

```bash
cpull $RD
```

<!-- gate: output -->
```
Image is up to date for sha256:682e45a7a754a54144ad496977a74abcfaef8fa06bb66fd3d0c40081be686f85
```

`crictl pull` prints that line when a pull succeeds. The requests containerd
made are in the mirror's own log, which shows who asked and what they asked
for. The command prints the first 12 lines:

```bash
docker logs $MIRROR 2>&1 | grep 'response completed' | sed -E 's/.*method=([A-Z]+).*uri="([^"]*)".*useragent="([^"]*)".*status=([0-9]+).*/\1 \2 \3 \4/' | cut -c1-170 | head -n 12
```

<!-- gate: output -->
```
GET /v2/ curl/8.14.1 200
GET /v2/ curl/8.14.1 200
HEAD /v2/library/python/manifests/sha256:b47659d21a60135f52f162f9a9234784dcef99bdbaf6cd57c8486bfd0eddb29d?ns=docker.io containerd/v2.3.4 200
GET /v2/library/python/manifests/sha256:b47659d21a60135f52f162f9a9234784dcef99bdbaf6cd57c8486bfd0eddb29d?ns=docker.io containerd/v2.3.4 200
GET /v2/library/python/manifests/sha256:6bc28f6cfba85a85d34966da658f646347947ed5b8d39bfc66360dc7c4ea19fd?ns=docker.io containerd/v2.3.4 200
GET /v2/library/python/blobs/sha256:a474cc5c9c00fb7c2f01477ea411af348cab18ee8d54135f3f18010e39d9d777?ns=docker.io containerd/v2.3.4 200
GET /v2/library/python/blobs/sha256:6b44e06d39a7e915d18f595a8252f4d22cc424f8b761b6dbc0464c7d21c6616a?ns=docker.io containerd/v2.3.4 200
GET /v2/library/python/blobs/sha256:d912a9fc9da03294a087721a01fa91cd649a625d2f597061383890668fdb3a3f?ns=docker.io containerd/v2.3.4 200
GET /v2/library/python/blobs/sha256:916b0eb93fdee80c2fba4dbe91e5d1bec47c7d8424a3a15ad7f7526b3032a30b?ns=docker.io containerd/v2.3.4 200
GET /v2/library/python/blobs/sha256:1ee4583cbc0594db9762b2f8bd4cd6c4bb952ae33377675e1c4dba4ef11427e9?ns=docker.io containerd/v2.3.4 200
HEAD /v2/library/redis/manifests/sha256:5624857f9a20b7d187dcf8d14b2aa7a5e4bf853ffb8658ceb83b6dfa74d6ab22?ns=docker.io containerd/v2.3.4 200
GET /v2/library/redis/manifests/sha256:5624857f9a20b7d187dcf8d14b2aa7a5e4bf853ffb8658ceb83b6dfa74d6ab22?ns=docker.io containerd/v2.3.4 200
```

The first two lines are the `curl` checks. Every other line has the same
shape: a method, the path of an image by digest, the `?ns=docker.io` query
that names the registry containerd asked for, the user agent, and the status.
The user agent is `containerd/v2.3.4`. The log shows containerd and not the
kubelet: the kubelet asks CRI, and containerd contacts the mirror. Each line
ends in `200`.

Now check what the mirror stored:

```bash
docker exec $MIRROR sh -c 'ls /var/lib/registry/docker/registry/v2/repositories/library; du -sh /var/lib/registry | cut -f1'
```

<!-- gate: output -->
```
python
redis
47.2M
```

The mirror holds the two images pulled so far, 47.2M in all. Its storage is
a tmpfs, so the cache lives in the container's memory and counts against its
256 MiB limit.

Two things to keep in mind before you reuse this setup. The mirror speaks
plain HTTP, which is fine on a private lab network and not for a shared one.
Point `hosts.toml` at an HTTPS mirror, with `ca`, `client` or `header`
entries as [hosts.md][cd-hosts] describes. This lab did not run a mirror with
TLS, client certificates or credentials. The digest protects the content
either way: the reference names the bytes, and the [OCI distribution
spec][oci-dist] says a client should verify that a response body matches the
requested digest. That is reasoned from what a digest is and from the spec.
The lab did not serve a wrong blob for a pinned digest, so it did not see
containerd refuse one.

### The mirror stops (step 23)

A mirror is a dependency, and dependencies fail. This is a deliberate action:
the lab stops the mirror to see what containerd does next:

```bash
docker stop $MIRROR >/dev/null && echo "mirror stopped"
```

<!-- gate: output -->
```
mirror stopped
```

Pull an image that the mirror has never served, by digest:

```bash
cpull $NX
```

<!-- gate: output -->
```
Image is up to date for sha256:38a8a5c12291fd9ffd154e13ab2157b356fbf4df3a3b5aee61f1bc3da5c70420
```

The pull still succeeds. The journal shows why:

```bash
docker exec $W journalctl -u containerd --no-pager -o cat | grep 'trying next host' | tail -n 2 | cut -c1-260
```

<!-- gate: output -->
```
time="2026-12-12T04:51:32.064556970Z" level=info msg="trying next host" error="failed to do request: Head \"http://p19-03-mirror:5000/v2/nginxinc/nginx-unprivileged/manifests/sha256:b5047b9b76845eac124358373c6852377c52e4b05834a47647e955dd91cb8f1e?ns=docker.io\
```

containerd logged `trying next host` and named `p19-03-mirror:5000`, the
`[host]` table from `hosts.toml`, as the host that failed. The line is cut at
260 characters, so the rest of the error is not shown. containerd tries each
`[host]` table in the order the file lists them, then `server`
([hosts.md][cd-hosts]). With the mirror down, the request falls through to
the `server` line, registry-1.docker.io (the lab host has local caches in front
of Docker Hub, so one of those may have answered; the lab did not tell them
apart). The cost is that each pull waits for
the failed attempt first. The lab saw that in the journal only and took no
timing, so the chapter makes no claim about how long.

Start the mirror again:

```bash
docker start $MIRROR >/dev/null && echo "mirror started again"
```

<!-- gate: output -->
```
mirror started again
```

A mirror that is down does not stop pulls, while `server` names the real
registry or is left out, because containerd falls back to that registry. If
`server` names the mirror, there is no fallback, and the pull fails (steps 23b
to 23f). With a working fallback nothing fails loudly, so watch for
`trying next host` in containerd's journal, as you would watch the mirror's
own log.

#### A wrong server line in hosts.toml (steps 23b to 23f)

This fault is deliberate, and it runs in the `p19-03-teach` cluster of the
third script. The lab sets `server` and the `[host]` table to the dead
address `$DEAD`, which is `http://127.0.0.1:5999`. Nothing listens there on
the node. With `server` dead there is no fallback, so every pull through
this directory fails. `$HOSTS` is
`/etc/containerd/certs.d/registry.k8s.io`, and `$PAUSE` is
`registry.k8s.io/pause` at 3.9, pinned by digest. The image was not on the
node yet. A cached copy would hide the fault, because the kubelet may use the
copy it already has.

Note containerd's process ID and start time first, to compare after the fix:

```bash
docker exec $W systemctl show -p MainPID -p ActiveEnterTimestamp containerd
```

<!-- gate: output -->
```
MainPID=138
ActiveEnterTimestamp=Tue 2026-12-22 21:47:00 UTC
```

The lab wrote the file:

```bash
docker exec -i $W sh -c "mkdir -p $HOSTS && cat > $HOSTS/hosts.toml" <<TOML
server = "$DEAD"

[host."$DEAD"]
  capabilities = ["pull", "resolve"]
TOML
docker exec $W cat $HOSTS/hosts.toml
```

<!-- gate: output -->
```
server = "http://127.0.0.1:5999"

[host."http://127.0.0.1:5999"]
  capabilities = ["pull", "resolve"]
```

Then it started a Pod that pulls the image. The script's namespace enforces
`restricted`, has a default-deny NetworkPolicy and holds the ServiceAccount
`p19-03-app`. This is `mirror-pull.yaml`:

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: mirror-pull
  namespace: p19-03-teach
  labels: {app: mirror-pull}
spec:
  serviceAccountName: p19-03-app
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 65534
    runAsGroup: 65534
    seccompProfile: {type: RuntimeDefault}
  containers:
    - name: app
      image: registry.k8s.io/pause@sha256:7031c1b283388d2c2e09b57badb803c05ebed362dc88d84b480cc47f72a21097 # pause:3.9
      command: ["/pause"]
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities: {drop: ["ALL"]}
      resources: {requests: {cpu: 10m, memory: 8Mi}, limits: {memory: 64Mi}}
      volumeMounts:
        - {name: tmp, mountPath: /tmp}
  volumes:
    - {name: tmp, emptyDir: {}}
```

```bash
kubectl apply -f mirror-pull.yaml
```

<!-- gate: output -->
```
pod/mirror-pull created
```

```bash
kubectl -n $NS get pod mirror-pull
```

<!-- gate: output -->
```
NAME          READY   STATUS             RESTARTS   AGE
mirror-pull   0/1     ImagePullBackOff   0          17s
```

The Pod events show the same failure. The first event that starts with
`Failed to pull image` is split here, one cause per line:

```bash
kubectl -n $NS get events --field-selector involvedObject.name=mirror-pull -o json | jq -r '[.items[].message | select(startswith("Failed to pull image"))][0]' | sed 's/: failed /:\n  failed /g'
```

<!-- gate: output -->
```
Failed to pull image "registry.k8s.io/pause@sha256:7031c1b283388d2c2e09b57badb803c05ebed362dc88d84b480cc47f72a21097":
  failed to pull and unpack image "registry.k8s.io/pause@sha256:7031c1b283388d2c2e09b57badb803c05ebed362dc88d84b480cc47f72a21097":
  failed to resolve reference "registry.k8s.io/pause@sha256:7031c1b283388d2c2e09b57badb803c05ebed362dc88d84b480cc47f72a21097":
  failed to do request: Head "http://127.0.0.1:5999/v2/pause/manifests/sha256:7031c1b283388d2c2e09b57badb803c05ebed362dc88d84b480cc47f72a21097?ns=%5BREDACTED%5D": dial tcp 127.0.0.1:5999: connect: connection refused
```

The error ends in the address that was tried. The same pull on the node fails
the same way, and the containerd journal names the host it tried:

```bash
docker exec $W crictl pull $PAUSE 2>&1 | tail -n 1 | sed 's/: failed /:\n  failed /g'
```

<!-- gate: output -->
```
time="2026-12-22T21:48:09Z" level=fatal msg="pulling image:
  failed to pull and unpack image \"registry.k8s.io/pause@sha256:7031c1b283388d2c2e09b57badb803c05ebed362dc88d84b480cc47f72a21097\":
  failed to resolve reference \"registry.k8s.io/pause@sha256:7031c1b283388d2c2e09b57badb803c05ebed362dc88d84b480cc47f72a21097\":
  failed to do request: Head \"http://127.0.0.1:5999/v2/pause/manifests/sha256:7031c1b283388d2c2e09b57badb803c05ebed362dc88d84b480cc47f72a21097?ns=%5BREDACTED%5D\": dial tcp 127.0.0.1:5999: connect: connection refused"
```

```bash
docker exec $W journalctl -u containerd --no-pager -o cat | grep 'trying next host' | tail -n 1 | cut -c1-330
```

<!-- gate: output -->
```
time="2026-12-22T21:48:09.792808656Z" level=info msg="trying next host" error="failed to do request: Head \"http://127.0.0.1:5999/v2/pause/blobs/sha256:7031c1b283388d2c2e09b57badb803c05ebed362dc88d84b480cc47f72a21097?ns=registry.k8s.io\": dial tcp 127.0.0.1:5999: connect: connection refused" host="127.0.0.1:5999" method=HEAD url
```

The `?ns=%5BREDACTED%5D` at the end of the URL is containerd's redaction of a
query value in error text ([sanitize.go][cd-sanitize]). The journal shows the
value, `registry.k8s.io`, and it names the host that was tried,
`127.0.0.1:5999`.

`ctr` reads `hosts.toml` only when it is given `--hosts-dir`. This is the
trap. The lab ran `ctr` both ways, removed the test image, and ran
`crictl pull` again:

```bash
docker exec $W ctr -n p19-03-scratch images pull --hosts-dir /etc/containerd/certs.d $PAUSE 2>&1 | tail -n 1 | cut -c1-400
```

<!-- gate: output -->
```
ctr: failed to resolve image: failed to do request: Head "http://127.0.0.1:5999/v2/pause/manifests/sha256:7031c1b283388d2c2e09b57badb803c05ebed362dc88d84b480cc47f72a21097?ns=registry.k8s.io": dial tcp 127.0.0.1:5999: connect: connection refused
```

```bash
docker exec $W ctr -n p19-03-scratch images pull $PAUSE >/dev/null 2>&1 && echo "ctr without --hosts-dir: pulled"
```

<!-- gate: output -->
```
ctr without --hosts-dir: pulled
```

```bash
docker exec $W ctr -n p19-03-scratch images rm --sync $PAUSE
```

<!-- gate: output -->
```
registry.k8s.io/pause@sha256:7031c1b283388d2c2e09b57badb803c05ebed362dc88d84b480cc47f72a21097
```

```bash
docker exec $W crictl pull $PAUSE >/dev/null 2>&1 && echo "crictl pull: works" || echo "crictl pull: still fails"
```

<!-- gate: output -->
```
crictl pull: still fails
```

With `--hosts-dir`, `ctr` fails the way the kubelet does. Without it, `ctr`
skips `hosts.toml` and pulls from `registry.k8s.io` directly, so a plain `ctr`
pull can pass while the kubelet fails. `crictl pull` goes through the CRI, as
the kubelet does, so use it to reproduce the kubelet's pull.

The fix changes the `server` line and nothing else. The lab did not restart
containerd, because a change under the directory needs none
([hosts.md][cd-hosts]). The next pull worked, and the PID and start time are
the ones noted above:

```bash
docker exec $W sed -i 's|^server = .*|server = "https://registry.k8s.io"|' $HOSTS/hosts.toml
docker exec $W cat $HOSTS/hosts.toml
docker exec $W crictl pull $PAUSE
docker exec $W systemctl show -p MainPID -p ActiveEnterTimestamp containerd
```

<!-- gate: output -->
```
server = "https://registry.k8s.io"

[host."http://127.0.0.1:5999"]
  capabilities = ["pull", "resolve"]
Image is up to date for sha256:e6f1816883972d4be47bd48879a08919b96afcd344132622e4d444987919323c
MainPID=138
ActiveEnterTimestamp=Tue 2026-12-22 21:47:00 UTC

containerd PID: unchanged (138)
```

The `[host]` table still names the dead address. containerd tries it first,
fails, and moves on to `server`, so the journal still shows the failed attempt
before the pull succeeds. `$FIXED` is the node's time in epoch seconds, taken
just before the fix:

```bash
docker exec $W journalctl -u containerd --since "@$FIXED" --no-pager -o cat | grep -E 'trying next host|PullImage' | cut -c1-260
```

<!-- gate: output -->
```
time="2026-12-22T21:48:12.669875136Z" level=info msg="PullImage \"registry.k8s.io/pause@sha256:7031c1b283388d2c2e09b57badb803c05ebed362dc88d84b480cc47f72a21097\""
time="2026-12-22T21:48:12.670987549Z" level=info msg="trying next host" error="failed to do request: Head \"http://127.0.0.1:5999/v2/pause/manifests/sha256:7031c1b283388d2c2e09b57badb803c05ebed362dc88d84b480cc47f72a21097?ns=registry.k8s.io\": dial tcp 127.0.0.
time="2026-12-22T21:48:12.936287226Z" level=info msg="PullImage \"registry.k8s.io/pause@sha256:7031c1b283388d2c2e09b57badb803c05ebed362dc88d84b480cc47f72a21097\" returns image reference \"sha256:e6f1816883972d4be47bd48879a08919b96afcd344132622e4d444987919323c\
```

A clean file would drop the `[host]` table too. The lab kept it, so each pull
still tries the dead address first. Deleting the `server` line instead should
also work, because containerd then uses the image's own registry namespace
([hosts.md][cd-hosts]). The lab did not run that.

The Pod recovered without any change to it. The manual `crictl pull` had put
the image on the node, so the kubelet's next attempt found it:

```bash
kubectl -n $NS get pod mirror-pull
```

<!-- gate: output -->
```
NAME          READY   STATUS    RESTARTS   AGE
mirror-pull   1/1     Running   0          31s
```

```bash
ev mirror-pull | tail -n 3 | cut -c1-200
```

<!-- gate: output -->
```
Normal | Pulled | kubelet | Container image "registry.k8s.io/pause@sha256:7031c1b283388d2c2e09b57badb803c05ebed362dc88d84b480cc47f72a21097" already present on machine and can be accessed by the pod
Normal | Created | kubelet | Container created
Normal | Started | kubelet | Container started
```

Without that pull, the kubelet would retry on its own. Its back-off grows to
300 seconds at most ([images][images]), so the wait could be that long. The
lab did not time it, and the mirror was still dead throughout.

Step 23g removes the directory that the lab wrote. The script then deletes
its namespace and cluster:

```bash
docker exec $W rm -r $HOSTS
```

### Serial and parallel image pulls (steps 24 to 24c)

The kubelet has two settings for image pulls. `serializeImagePulls` makes it
pull one image at a time, and `maxParallelImagePulls` sets how many pulls may
run at once when serialization is off. Read the current values from the
kubelet's `configz` endpoint through the API server. `cfg` is the lab's helper
for it:

```bash
cfg -c '.kubeletconfig | {serializeImagePulls, maxParallelImagePulls}'
```

<!-- gate: output -->
```
{"serializeImagePulls":true,"maxParallelImagePulls":null}
```

The default is serial, and no limit is set. The lab's `pulls` helper removes
the three images from the node, deletes the old events, creates three Pods at
once, one for each image, and prints each Pod's `Pulled` event, so every pull
starts from nothing:

```bash
pulls
```

<!-- gate: output -->
```
pull-py | in 27.463s (27.463s including waiting).
pull-nx | in 38.645s (1m5.82s including waiting).
pull-rd | in 1m4.012s (2m9.541s including waiting).
```

The first number on each line is how long the pull took. The second, after
"including waiting", adds the time the pull spent queued behind the others.
The first Pod waits for nothing. Each later Pod waits behind the ones before
it, so the second number grows (1m5.82s, then 2m9.541s) although the pulls
themselves took 27.463s, 38.645s and 1m4.012s. These pulls go through the
mirror of step 22, because its `hosts.toml` is still in place, and the mirror
was restarted at the end of step 23, which empties its tmpfs cache.
Before the serial run the script pulls the redis and nginx images through the
mirror once, so in the serial run the python image is cold in the mirror and
the other two are warm. The parallel run that follows has all three warm,
because the serial run filled the mirror. The seconds in the two runs are not
comparable with each other, and the lab host's redis pull took 64 seconds even
though the mirror held the image, so the seconds also carry the host's own
network and disk. The wait is the figure to read. The kubelet never pulls images in parallel on
behalf of one Pod, so a Pod with several images is not helped by the setting
below ([images page][images]).

Now try to raise the limit while serialization is still on. This is a
deliberate action: the kubelet refuses to start. The setting goes in a
drop-in file in the kubelet's `--config-dir` directory, which
[19.01](01-kubelet-configuration-and-eviction.md) covers. The lab first points
the kubelet at the directory, `DROPIN=/etc/kubernetes/kubelet.conf.d`, by
appending the flag to the node's `/etc/default/kubelet`, then writes the
file and restarts the kubelet:

```bash
docker exec $W sh -c "mkdir -p $DROPIN; printf ' --config-dir=$DROPIN' >> /etc/default/kubelet"
printf 'apiVersion: kubelet.config.k8s.io/v1beta1\nkind: KubeletConfiguration\nmaxParallelImagePulls: 3\n' | docker exec -i $W sh -c "cat > $DROPIN/20-pulls.conf"
docker exec $W systemctl restart kubelet
```

After 12 seconds, ask the unit and its journal:

```bash
docker exec $W systemctl is-active kubelet
```

<!-- gate: output -->
```
activating
```

```bash
docker exec $W journalctl -u kubelet --no-pager -o cat | grep -i 'maxParallelImagePulls' | tail -n 1 | cut -c1-260
```

<!-- gate: output -->
```
E1212 04:55:25.264480    6161 run.go:72] "command failed" err="failed to validate kubelet configuration, error: invalid configuration: maxParallelImagePulls cannot be larger than 1 unless SerializeImagePulls (--serialize-image-pulls) is set to false, path: &Ty
```

The kubelet reads the drop-in, fails validation and does not start, so the
unit is `activating` and not `active`. The journal line is cut at 260
characters. The rule it names is the one the [images page][images] states: a
`maxParallelImagePulls` of 2 or more needs `serializeImagePulls` set to false,
or the kubelet fails to start. That page marks `maxParallelImagePulls` stable
since v1.35.

Fix the drop-in by turning serialization off and keeping the limit at 3. The
drop-in sets both values:

```bash
printf 'apiVersion: kubelet.config.k8s.io/v1beta1\nkind: KubeletConfiguration\nserializeImagePulls: false\nmaxParallelImagePulls: 3\n' | docker exec -i $W sh -c "cat > $DROPIN/20-pulls.conf"
```

Restart the kubelet with the lab's `restart_kubelet` helper, which waits for
`configz` to answer and for the node to report Ready:

```bash
restart_kubelet
```

<!-- gate: output -->
```
kubelet restarted: configz answers and the node reported Ready again after about 15s
```

Read the settings back, then time the same three pulls:

```bash
cfg -c '.kubeletconfig | {serializeImagePulls, maxParallelImagePulls}'
pulls
```

<!-- gate: output -->
```
{"serializeImagePulls":false,"maxParallelImagePulls":3}
```

<!-- gate: output -->
```
pull-py | in 17.744s (17.744s including waiting).
pull-rd | in 21.95s (21.95s including waiting).
pull-nx | in 25.786s (25.786s including waiting).
```

The three pulls run at once. Each line shows no wait: the second number equals
the first. The lines also come out in a different order, which follows when
each pull finished. The absolute times depend on the host. On a CI runner
the serial pulls showed 3.4, 5.0 and 6.9 seconds including waiting, and the
parallel pulls 2.5 to 2.7 seconds with none ([run 3][run3]). Compare the
wait column, not the seconds: the seconds of the serial and parallel runs are
not comparable, for the cache reason in the paragraph after the serial run.
The node was Ready again about 15 seconds after
the restart.

Parallel pulls remove the queue, not the cost. The [images page][images] says
to make sure the container runtime's image service can handle parallel pulls,
and that `maxParallelImagePulls` limits the bandwidth and disk I/O they use.

### Credentials: the kubelet credential provider and Harbor (reading)

Nothing in this lab pulls a private image, so this part is reading from the
sources and not a run. The mirror above can reach a private upstream when it
is given a username and password, as the [mirror recipe][dist-mirror]
describes. The kubelet has a different tool for private images that the node
itself pulls.

`imagePullSecrets` and the kubelet credential provider answer the same
question in two ways. A Pod's `imagePullSecrets` names a Secret in the Pod's
namespace, and the Pod carries its own credentials. The credential provider is
node configuration: it is stable since v1.26, it runs a plugin binary found in
the directory set by `--image-credential-provider-bin-dir`, and the plugin
returns credentials for images that match a pattern. Which plugins run, and
which images each one serves, comes from a `CredentialProviderConfig` file
named by `--image-credential-provider-config`. Each provider sets its `name`,
its `matchImages` patterns, its `defaultCacheDuration` and its `apiVersion`.
The [credential provider page][k8s-cred] gives the full format. The [images
page][images] says the technique is especially useful for static Pods that
need a private registry image, and the static Pod page says a static Pod
cannot refer to a Secret, so the Secret route is closed to it.

Providers can also receive a ServiceAccount token. That support is beta since
v1.34 and on by default. The provider config is part of the node's trust
boundary, because it decides which images the node can pull and with which
identity.

A related control sits in the same corner. With
`KubeletEnsureSecretPulledImages` (beta since v1.35 and enabled by default),
the kubelet verifies image pull credentials for an image that required them,
even when the image is already on the node. The kubelet field
`imagePullCredentialsVerificationPolicy` sets how far that goes, and its
default, `NeverVerifyPreloadedImages`, leaves images pulled outside the kubelet
unverified ([images page][images]). The lab did not run this feature.

Harbor offers a proxy cache project for the same job the mirror does here. A
proxy cache project connects to a registry endpoint, such as Docker Hub, GHCR
or Quay, and serves pulls from its cache. Nothing can be pushed to such a
project, and pulls use the form `<harbor_server>/<project>/<repo>:<tag>`. The
[Harbor proxy cache guide][harbor-cache] describes how to set one up. Harbor is
the product to look at when a team needs more than the single `registry:2`
container used here. The credential provider and Harbor are listed again under
"Cited, not run".

### Footprint and cleanup (step 25)

Step 25 measures what the lab costs to run. The script samples the memory of
the two node containers every 4 seconds and prints the peak, then asks Docker
for the three containers at the end:

```bash
docker stats --no-stream --format 'table {{.Name}}\t{{.MemUsage}}\t{{.CPUPerc}}' $CP $W $MIRROR
```

<!-- gate: output -->
```
NAME                             MEM USAGE / LIMIT     CPU %
p19-03-startpath-control-plane   710MiB / 7.134GiB     15.19%
p19-03-startpath-worker          276.3MiB / 7.134GiB   3.41%
p19-03-mirror                    91.66MiB / 256MiB     0.02%
```

The two node containers peaked at 1010.7 MiB together over the run, and the
mirror stayed well under its 256 MiB limit. The host's memory pressure file
also shows totals, but those cover every lab on the host, so the chapter
reports the container figures. The runner recordings ([run 2][run2] and
[run 3][run3]) peaked at 852 and 848 MiB.

The script has no teardown step of its own. Its `EXIT` trap removes the
`p19-03-mirror` container and deletes the kind cluster, which takes the debug
Pod, the static Pod's node files and the kubelet drop-in with it, and removes
the working directory. On a node you keep, undo the mirror yourself: remove
`/etc/containerd/certs.d/docker.io/hosts.toml`, because a stopped mirror
stays in the file and every later pull tries it first.

## How it works under the hood

The kubelet does not start a container on its own. It asks the container
runtime, through the Container Runtime Interface (CRI), to take each step in
turn, and containerd logs those calls to its journal. Step 6 printed the
journal for the `ok` Pod, and this section reads it back.

### The CRI calls, in order

| Call | What it does | What it returns |
|---|---|---|
| `RunPodSandbox` | Creates the sandbox: the Pod's shared environment, which holds its network namespace. containerd then calls the CNI plugin with that namespace. The CNI specification names the operation ADD ([CNI specification][cni-spec]) | the sandbox id |
| `PullImage` | Resolves and pulls the image, by digest here, through the registry hosts of `hosts.toml` | the image reference (an image id) |
| `CreateContainer` | Builds the container inside the sandbox from the config the kubelet sent. No process runs yet | the container id |
| `StartContainer` | runc starts the process | success, or the runtime's error (`StartError`) |

`crictl inspectp` reads the sandbox itself: its state, the Pod IP that CNI
assigned, its process id and the path of its network namespace. The calls come
in that order because each needs the one before it: the container is created
inside a sandbox, and the image must exist before a container can use it.

### Who owns which namespace

The sandbox owns the Pod's network namespace. Its process is PID 741 in the
recording. A container does not create a network namespace of its own. The OCI
spec of step 7 gives its `ipc`, `uts` and `network` namespaces a path under
`/proc/741/ns/`, which means the container joins the sandbox's. The `pid`,
`mount` and `cgroup` entries have no path, which asks the runtime to create a
new namespace ([OCI runtime spec][oci-spec]). That is why every container of
a Pod shares one IP address and one hostname, and why `nsenter -t PID -n`
from step 19 sees the Pod's network from any container's PID.

### Why CreateContainerConfigError comes before CreateContainer

The kubelet builds a container's configuration before it calls
`CreateContainer`. That configuration includes values read from ConfigMaps and
Secrets. If a key the Pod asks for is missing, the kubelet stops before the
runtime is called. No container exists, so `crictl ps -a` has nothing to list,
and the cause is in the event text and not in containerd. In step 12 the
`Pulled` event comes before the `Failed` event: the image step ran, and the
config failed after it.

### The sync loop and back-off

The kubelet runs a sync loop. On each pass it compares the Pod it should run
with what the runtime reports and takes the next step it can. A failed step
does not end the loop, and the waits grow with each failure. Two waits are easy
to confuse.

- **Restart back-off.** A container that keeps exiting waits 10s, 20s, 40s and
  so on, capped at 300 seconds. The count resets after 10 minutes of running
  without problems ([Pod lifecycle][pod-lifecycle]).
- **Image pull back-off.** After a failed pull, Kubernetes retries with an
  increasing delay up to a compiled-in limit of 300 seconds. The state shows
  as `ImagePullBackOff` ([images page][images]).

The kubelet also has two periods of its own. `syncFrequency` defaults to `1m`.
`fileCheckFrequency` defaults to `20s` and is the time between periodic
rescans of config files, which covers the static Pod directory. The kubelet
also watches that directory for file events ([kubelet configuration
types][kubelet-types]).

### Static Pod sources and the config.source annotation

A static Pod does not come from the API. The kubelet watches `staticPodPath`,
rescans it on its own schedule and runs the Pod each file describes. It
creates a Pod when a file appears and removes it when the file goes. It
ignores names that start with a dot and processes every other file, whatever
the extension ([static Pod task][static-pod]). `staticPodPath` is empty by
default, and `staticPodURL` makes the kubelet fetch a manifest from a URL on a
schedule instead of, or as well as, a directory ([kubelet configuration
types][kubelet-types]). The `kubernetes.io/config.source` annotation records
which source a Pod came from, and step 17 printed `file`.

For each static Pod the kubelet creates a mirror Pod on the API server, so
`kubectl get pods` can show it. A static Pod cannot refer to a ServiceAccount,
ConfigMap or Secret, and it does not support ephemeral containers ([static
Pods][static]). The mirror's owner reference is the Node, which is why
deleting the mirror through the API does nothing to the Pod: the kubelet owns
it, and the file defines it.

### Resolving the image: hosts.toml

containerd resolves a registry through a directory named after the host. A
`hosts.toml` file in it lists the hosts to try and the upstream to fall back to
([hosts.md][cd-hosts]):

- Hosts are tried in the order listed, and `server` is used last. If a host
  fails, containerd moves to the next entry. Step 23 showed the `trying next
  host` line for the mirror.
- If `server` names the mirror, nothing is left to fall back to, and steps 23b
  to 23f show the pull failing. That setup is deliberate where the upstream
  must not be consulted ([hosts.md][cd-hosts]), and then the mirror's
  availability is the pull path's availability. If `server` is left out,
  containerd uses the image's own registry namespace.
- `ctr` reads `hosts.toml` only with `--hosts-dir`. Without it, `ctr` skips
  the file (step 23d).
- A change under the directory takes effect without a restart of containerd.
- If no registry-specific options are set, `config_path` defaults to
  `/etc/containerd/certs.d:/etc/docker/certs.d` ([registry
  configuration][cd-registry]). The lab left `config_path` empty in the dump,
  and the directory was still honoured.

## Production notes

> **In production: a node shell is root-equivalent.** `kubectl debug node`
> starts a Pod with the host's IPC, network and PID namespaces and the node's
> root filesystem at `/host`. Anyone who can create that Pod can read every
> container's files on the node. Use it only in a namespace registered for it,
> as covered in [08.03][p08-03] and [00.08][p00-08], and never in `bookstore`
> or `default`. Step 18 showed the same command refused in a `restricted`
> namespace, which is the control working.

> **In production: debug needs the API server.** `kubectl debug` creates its
> Pod through the API, so it fails during the outages in [19.05][p19-05]. Keep
> a path that does not use the API server, such as SSH to the node or a
> bastion, with access that is audited.

> **In production: the node image may not be yours.** On a managed node pool
> the provider may own the node image and what it ships, so do not count on
> `crictl`, `nsenter` or `ss` being there. Tools come from the debug image.
> Check what your provider allows before you plan on a static Pod there too.

> **In production: pin and mirror the debug image by digest.** The lab's debug
> image is `nicolaka/netshoot` v0.17, pinned by index digest. A tag can move
> between two incidents. Mirror the digest into a registry you control, so the
> image exists when the internet does not, and keep one pinned debug image
> rather than a new choice during an incident.

> **In production: a mirror is not a trust boundary. The digest is.** A
> pull-through mirror passes on bytes from an upstream. A digest is a hash of
> the content, and the [OCI distribution spec][oci-dist] says a client should
> check fetched bytes against the digest it asked for (not run here with a
> wrong blob). A tag gives no such check, so a fallback could bring a different
> image under the same tag. Give the mirror TLS, a CA the node trusts through
> the `ca` field of `hosts.toml`, and credentials for private upstreams
> ([hosts.md][cd-hosts], [mirror recipe][dist-mirror]). The lab's mirror is
> plain HTTP on a private Docker network, which is for a lab only.

> **In production: mixed arm64 and amd64 pools need multi-arch images.** A
> digest of one platform manifest pins one architecture, and a Pod that lands
> on a node of the other architecture fails when runc starts the binary, as
> `f-arch` did (step 13). Pin the index digest, which lists every platform,
> and keep the per-platform digests for the check only.

> **In production: the mirror is in the path of every pull.** With
> `imagePullPolicy: Always`, the kubelet asks the runtime to pull the image
> each time it starts a container ([images page][images]), so a mirror and its
> fallback sit in that path on every start. Watch for `trying next host` in
> containerd's journal, because a dead mirror does not fail the pull while
> `server` names the upstream (steps 23b to 23f).

> **In production: image garbage collection and disk.** When the disk fills,
> image garbage collection decides what the kubelet removes. Size the disk for
> the debug and workload images you pull, and read [19.01][p19-01] before you
> set the thresholds.

> **In production: serial pulls and the runtime's capacity.**
> `serializeImagePulls` defaults to true, so the kubelet pulls one image at a
> time, and in the lab the third of three Pods reported `1m4.012s (2m9.541s
> including waiting)`. With serialization off and `maxParallelImagePulls` at 3
> the waiting disappeared. The [images page][images] says to make sure the
> runtime's image service can handle parallel pulls, so check the node's
> bandwidth and disk before you turn serialization off, and keep a limit. A
> `maxParallelImagePulls` of 2 or more with serialization on stops the kubelet
> from starting, as step 24b showed, so test the drop-in on one node first.

## Cited, not run

The lab did not run these topics. The chapter cites their upstream pages and
makes no claim about how they behave on the lab node.

- **perf.** A profiler for performance counters, tracepoints, kprobes and
  uprobes. Not in the node image, and not run from the debug image ([perf
  wiki][perf]).
- **bpftrace.** "a general purpose tracing tool and language for Linux". Not in
  the node image, and not run ([bpftrace][bpftrace]).
- **The kubelet credential provider, including ServiceAccount tokens.** The
  kubelet asks a plugin for registry credentials. It is stable since v1.26, and
  the plugin can receive a ServiceAccount token (beta since v1.34, on by
  default). Reading only ([credential provider page][k8s-cred], [images
  page][images]).
- **A Harbor proxy-cache project.** A project connected to an upstream
  registry, with push disabled, pulled as `<harbor>/<project>/<repo>:<tag>`.
  Reading only ([Harbor proxy cache guide][harbor-cache]).
- **`KubeletEnsureSecretPulledImages` and
  `imagePullCredentialsVerificationPolicy`.** Beta since v1.35, with the
  default `NeverVerifyPreloadedImages`. Not run ([images page][images],
  [kubelet configuration types][kubelet-types]).
- **A mirror serving a wrong blob for a pinned digest.** Reasoned from the
  [OCI distribution spec][oci-dist], which says a client should verify a
  response body against the requested digest. The lab did not serve a wrong
  blob, so it did not see containerd's behaviour.
- **`capabilities = ["pull"]` alone.** [hosts.md][cd-hosts] says it requires
  less trust and will not resolve a tag to a digest from that host. The lab
  used `["pull", "resolve"]` for its digest-only pulls and did not test
  `["pull"]`, so the chapter does not say whether the lab's pulls need
  `resolve`.
- **A mirror with TLS, client certificates or credentials.** The `ca`,
  `client`, `skip_verify` and `header` fields of `hosts.toml`. The lab mirror
  is plain HTTP on a private Docker network ([hosts.md][cd-hosts], [mirror
  recipe][dist-mirror]).
- **CRI-O as the runtime.** `crictl` works with it, and the kind node runs
  containerd only, so nothing here is verified on CRI-O ([crictl
  reference][crictl-ref]).
- **A `server` line left out.** Described in step 23e and in "Resolving the
  image", and not run. containerd then uses the image's own registry
  namespace ([hosts.md][cd-hosts]).
- **The kubelet's own retry after the `hosts.toml` fix.** The `mirror-pull`
  Pod recovered from the image that the manual `crictl pull` had stored. The
  300-second back-off limit is from the [images page][images] and was not
  timed.
- **The third script on arm64, macOS or a small machine.** It was recorded
  only on an amd64 runner.
- **Per-Pod PID limit.** `spec.resources.limits.pids`, stated under step 20e
  above. Not run.
- **KEP-5758, per-container ulimits.** Alpha since v1.38, behind the
  `ContainerUlimits` gate, as a field of the container's security context
  ([KEP-5758][kep-5758]). Not run.
- **A node whose containerd unit has no `LimitNOFILE`.** The lab's kind node
  sets `infinity`. The containerd 2.0 notes say what to set
  ([containerd 2.0 notes][cd-2-0]). Not run.
- **Unsafe sysctls with `--allowed-unsafe-sysctls`.** The kubelet path for an
  unsafe sysctl when admission is off. The lab saw only the admission refusal
  ([sysctl page][k8s-sysctl]).
- **Inducing conntrack exhaustion.** The lab only read `nf_conntrack_count`
  and `nf_conntrack_max`. The limit and hash table are kernel-global and
  shared by every kind node and the host, so a flood would use memory the host
  also needs ([conntrack sysctls][ct-sysctl]).
  [02.07](../02-networking/07-service-data-path.md#threats-and-controls) names
  the symptom.
- **TIME_WAIT reuse.** `tcp_tw_reuse` (default 2, loopback only) is in
  [ip-sysctl][ip-sysctl]. The lab did not make TIME_WAIT sockets, so it did
  not exercise the setting. It only read the node's TIME_WAIT count.

## Quick Reference

Secure forms only. Set the runtime endpoint of `crictl` in `/etc/crictl.yaml`
first, because the default endpoints are deprecated ([crictl
reference][crictl-ref]). For containerd on a node that has no `crictl`
configuration, the file is one line. `image-endpoint` is optional and falls
back to the runtime endpoint ([crictl reference][crictl-ref]):

```text
runtime-endpoint: unix:///run/containerd/containerd.sock
```

Placeholders in the commands below are in capitals.

The node's view of a Pod:

```sh
crictl pods --name '^POD$'
crictl ps -a --label io.kubernetes.pod.name=POD
crictl inspectp SANDBOX_ID | jq '{state: .status.state, pid: .info.pid}'
crictl inspect CONTAINER_ID | jq -c '.status | {state, reason, exitCode, message}'
crictl logs CONTAINER_ID
crictl pull IMAGE@sha256:DIGEST
crictl info | jq -r '.status.conditions[] | [.type, .status] | @tsv'
```

Images and hosts, from steps 13c, 13d and 23b to 23e:

```sh
docker buildx imagetools inspect IMAGE@sha256:DIGEST --format '{{json .Image}}'
docker buildx imagetools inspect --raw IMAGE@sha256:INDEX
crictl inspecti IMAGE | jq -c '.info.imageSpec | {os, architecture}'
kubectl -n NS set image pod/POD CONTAINER=IMAGE@sha256:INDEX
ctr -n SCRATCH_NS images pull --hosts-dir /etc/containerd/certs.d IMAGE@sha256:DIGEST
cat /etc/containerd/certs.d/REGISTRY/hosts.toml
```

What the container really got, and which namespaces it joined:

```sh
crictl inspect CONTAINER_ID | jq -c '.info.runtimeSpec | {user: .process.user, noNewPrivileges: .process.noNewPrivileges, capabilities: .process.capabilities, rootReadonly: .root.readonly, seccomp: (.linux.seccomp | {defaultAction, rules: (.syscalls | length)}), memoryLimit: .linux.resources.memory.limit}'
crictl inspect CONTAINER_ID | jq -c '.info.runtimeSpec.linux.namespaces[] | [.type, .path]'
crictl inspect CONTAINER_ID | jq .info.pid
```

A node debug Pod, in a registered namespace only, with the image pinned by
digest. The `restricted` level refuses it:

```sh
kubectl debug node/NODE -n REGISTERED_NS --profile=sysadmin --image=REPO@sha256:DIGEST -- sleep 3000
kubectl -n REGISTERED_NS exec DEBUG_POD -- nsenter -t PID -n ss -tlnp
kubectl -n REGISTERED_NS exec DEBUG_POD -- nsenter -t PID -n tcpdump -l -nn -i eth0 -c 8 'tcp port PORT'
kubectl -n REGISTERED_NS exec DEBUG_POD -- strace -f -p PID -e trace=network,read,write -tt
kubectl -n REGISTERED_NS delete pod DEBUG_POD
```

The lab's `tcpdump` also passed `-A`, which prints payloads. Leave `-A` out
unless you need the bytes, and treat any capture as a Secret.

The mirror's `hosts.toml`, as printed by `cat`, with TLS. The lab's own file
had a plain HTTP host and no `ca` line:

```text
server = "https://registry-1.docker.io"

[host."https://MIRROR_HOST:5000"]
  capabilities = ["pull", "resolve"]
  ca = "CA_FILE"
```

Reads on the node for one Pod's processes and files. `POD_CGROUP` is the
Pod's cgroup directory, found from the Pod's UID with its dashes turned into
underscores, as in step 20. `PID` is a process id:

```sh
cat POD_CGROUP/pids.max POD_CGROUP/pids.current POD_CGROUP/pids.events
grep 'open files' /proc/PID/limits
```

Reads for ephemeral ports. Run them in the network namespace of the failing
Pod, for example with `nsenter -t PID -n` on the node. The lab ran both on the
worker node only:

```sh
ss -s
ss -Htan state time-wait | wc -l
```

The kubelet drop-in for the Pod PID limit is the one of step 20d, and step 24b
explains the `--config-dir` mechanism. Each drop-in file needs its own
`apiVersion` and `kind` ([kubelet configuration
file][kubelet-config-file]).

A Pod's sysctl from the safe list only. The `restricted` level refused
`vm.swappiness` in step 20g:

```text
securityContext.sysctls: name net.ipv4.ip_local_port_range, value "LOW HIGH"
```

Checklist before you debug a node:

- [ ] The namespace is registered for node debugging, with a reason and an
      expiry.
- [ ] The debug image is pinned by digest, and that digest is mirrored.
- [ ] You can reach the node without the API server.
- [ ] You read `crictl ps -a` before you assume a container exists.
- [ ] You read the Pod events for the failing step, not only the status.
- [ ] Images for a mixed-architecture pool are pinned by index digest.
- [ ] In `hosts.toml`, `server` names the real registry (or is left out),
      unless pulls must use only the mirror.
- [ ] You delete the debug Pod when you are done, and any capture with it.
- [ ] You read `pids.events` and `/proc/PID/limits` before you raise a limit,
      and for "too many open files" you also check `fs.inotify.max_user_instances`.

## Test your understanding

1. **A Pod is `ContainerCreating` for minutes. Which two events tell a volume
   problem from a sandbox problem, and what is the next command for each?**
    <details><summary>Show answer</summary>

    `FailedMount` ("MountVolume.SetUp failed for volume ...") is the volume
    step. Run `kubectl describe pod`, find the ConfigMap or Secret it names and
    create it. The kubelet retries, and the Pod starts without being recreated
    (steps 10 and 14b). `FailedCreatePodSandBox` ("failed to setup network for
    sandbox ...") is the sandbox and CNI step. The Pod never gets a sandbox in
    `crictl pods`, so read the node: `ls /etc/cni/net.d /opt/cni/bin` for a bad
    file or a missing plugin (step 15).

    </details>

2. **`crictl ps -a` shows no container for a Pod in
   `CreateContainerConfigError`. Why?**
    <details><summary>Show answer</summary>

    The kubelet builds the container's config before it calls `CreateContainer`.
    A missing ConfigMap key stops it at that point, so the runtime was never
    asked and has nothing to list. The cause is in the event text ("couldn't
    find key mode in ConfigMap ..."), and adding the key lets the same Pod
    start (step 12).

    </details>

3. **A Pod's container exits with 255, and its log has one line, `exec ...:
   exec format error`. Which step failed, and what do you check?**
    <details><summary>Show answer</summary>

    runc and the kernel failed at the start of the process (box 8), after the
    pull and the create succeeded. The message is only in `kubectl logs`, and
    `crictl inspect` shows `Error`, exit 255 and an empty message. Check the
    node's architecture against the image's: the image was a single-platform
    manifest for the other CPU (step 13). Read the architecture with
    `crictl inspecti` on the node, or with `docker buildx imagetools inspect
    --format '{{json .Image}}'`, and set the image to the index digest (steps
    13c and 13d).

    </details>

4. **`kubectl delete pod` on a static Pod's mirror says "deleted", and the
   Pod is back. Why, and how do you remove it?**
    <details><summary>Show answer</summary>

    The kubelet owns the Pod and the manifest file defines it. The mirror is a
    reflection on the API server, owned by the Node, and the kubelet recreates
    it (new UID, same container id). Remove the file from `staticPodPath` on
    the node, and the kubelet removes the Pod and its mirror. It sees the file
    go through its directory watch or its periodic rescan (`fileCheckFrequency`,
    20 seconds by default), and the Pod then terminates, which takes up to its
    grace period. The lab polled until the Pod was gone and did not time it
    (step 17).

    </details>

5. **Why is `kubectl debug node --profile=sysadmin` refused in a `restricted`
   namespace, and what is the registered namespace for?**
    <details><summary>Show answer</summary>

    The sysadmin profile asks for host namespaces, a privileged container and a
    hostPath of `/`. The Pod Security admission of the API server refuses each
    of those at `restricted` and lists them in the error (step 18). The
    registered namespace is the one place where `privileged` is allowed, backed
    by an entry in the exceptions registry with a reason, a chapter and an
    expiry, and with `warn` and `audit` still at `restricted`. Everything that
    runs there is root-equivalent on the node, so keep it short-lived.

    </details>

6. **The mirror is down and the Pod's image is pinned by digest. What happens
   to the pull, and what protects the content?**
    <details><summary>Show answer</summary>

    containerd logs `trying next host` for the mirror and falls back to the
    `server` line when `server` names the upstream (registry-1.docker.io; on
    the lab host a local cache may have answered), so the pull succeeds (step
    23). If `server` names the mirror, there is no fallback, and the pull fails
    (steps 23b to 23f). The OCI distribution spec says a client should check
    fetched bytes against the requested digest, so a fallback should not be
    able to substitute different content, though the lab did not serve a
    wrong blob to test it. The digest protects integrity and not availability:
    if the upstream is also unreachable the pull fails, and a copy in a
    registry you control is the remedy.

    </details>

7. **A new `hosts.toml` is in place, and every Pod that has to pull a
   `registry.k8s.io` image goes `ImagePullBackOff`, naming your mirror.
   `ctr images pull` works on the node. Why? What do you change, and do you
   restart containerd?**
    <details><summary>Show answer</summary>

    `server` names the dead mirror, so no fallback is left (steps 23b and 23c).
    `ctr` ignored `hosts.toml` because it ran without `--hosts-dir`, so its
    success says nothing about the kubelet's path (step 23d). Change the
    `server` line to the real registry, and check it with `crictl pull`. No
    restart is needed, because containerd reads the directory again on the next
    pull (step 23e).

    </details>

8. **With the kubelet's defaults, why does the third Pod's pull report a much
   longer time "including waiting", and what is the config change and its
   failure mode?**
    <details><summary>Show answer</summary>

    `serializeImagePulls` is true, so one pull runs at a time and each later
    pull queues behind the earlier ones (`1m4.012s (2m9.541s including
    waiting)`). Set `serializeImagePulls: false` and, if you want a limit,
    `maxParallelImagePulls` (step 24c shows no waiting). A
    `maxParallelImagePulls` of 2 or more with serialization still on makes the
    kubelet fail validation and not start (step 24b).

    </details>

9. **A service's logs say `Resource temporarily unavailable` from `fork`, yet
   the Pod is Running and the node has PIDs to spare. Which limit, where is
   it set, and what shows it hit?**
    <details><summary>Show answer</summary>

    The Pod PID limit, set by the kubelet's `podPidsLimit`. The kubelet writes
    it to the Pod cgroup's `pids.max`. `EAGAIN` from `fork` has three other
    causes (`RLIMIT_NPROC`, `kernel.threads-max` and `kernel.pid_max`), and
    the cgroup's `pids.events` `max` counter tells this one from them: it
    rises each time the cgroup limit is hit (step 20e). Threads count against
    the limit as well as processes. The Pod stays Running, so the log line and
    that counter are the signals. The node's
    `pid.available` signal is a different, node-wide check, and it does not
    enforce the limit.

    </details>

10. **A log search for `Too many open files` finds the error in one Pod and
    misses it in another that hit the same limit. Why, and what should the
    search use?**
    <details><summary>Show answer</summary>

    Errno 24 (`EMFILE`) has no fixed text. glibc prints `Too many open files`
    and musl prints `No file descriptors available` (step 20f). Search for the
    errno or for both strings. `EMFILE` is the per-process limit, and the
    system-wide limit is `ENFILE`. `EMFILE` also comes from `inotify_init` when
    `fs.inotify.max_user_instances` is hit, and raising `nofile` does not fix
    that one: read `/proc/PID/limits` first, then the inotify limit.

    </details>

## Further reading

- [Pod lifecycle][pod-lifecycle]: conditions, container states and back-off.
- [Static Pods][static] and [the static Pod task][static-pod]: the directory,
  mirror Pods and their limits.
- [Images][images]: pull policy, `ImagePullBackOff`, pull serialization and
  credential verification.
- [Kubelet credential provider][k8s-cred]: registry credentials from a plugin.
- [Debugging a running Pod][debug]: `kubectl debug`, its profiles and the node
  form.
- [crictl][crictl-task] and [the crictl reference][crictl-ref]: the node CLI
  for CRI runtimes.
- [containerd hosts.md][cd-hosts], [registry configuration][cd-registry] and
  [CRI configuration][cd-cri-config].
- [The distribution mirror recipe][dist-mirror] and [its
  configuration][dist-config]: a pull-through mirror.
- [OCI runtime spec][oci-spec]: the process, namespace and mount fields.
- [CNI specification][cni-spec]: the operations and the environment a plugin
  receives.
- [Pod Security Standards][pss]: the levels that refuse the node debug Pod.
- [Harbor proxy cache][harbor-cache]: a proxy-cache project.
- [Process ID limiting][k8s-pid-limits] and [sysctls in a cluster][k8s-sysctl]:
  the Pod PID limit, and the safe and unsafe sysctl lists.
- [cgroup v2][cgroup-v2], [fork(2)][man-fork], [open(2)][man-open] and
  [connect(2)][man-connect]: the counters and errors the lab read.
- [ip-sysctl][ip-sysctl], [conntrack sysctls][ct-sysctl] and
  [containerd 2.0 notes][cd-2-0]: the port range, the conntrack counters and
  the containerd unit.
- [KEP-5758][kep-5758] and [the kubelet configuration
  file][kubelet-config-file]: the Alpha ulimits proposal and the drop-in
  directory.
- [docker buildx imagetools inspect][imagetools]: `--raw` for the manifest,
  and `--format` with `.Image` for the config.

[p00-02]: ../00-foundations/02-containers-and-images.md
[p00-05]: ../00-foundations/05-node-components.md
[p00-08]: ../00-foundations/08-security-foundations.md
[p01-01]: ../01-core-workloads/01-pods.md
[p01-02]: ../01-core-workloads/02-health-and-lifecycle.md
[p02-01]: ../02-networking/01-networking-model.md
[p08-03]: ../08-day-2-operations/03-troubleshooting-playbook.md
[p08-03-nl]: ../08-day-2-operations/03-troubleshooting-playbook.md#node-level-debugging
[p19-01]: 01-kubelet-configuration-and-eviction.md
[p19-05]: 05-control-plane-failure-drills.md
[script]: ../examples/security-lab/labs/19-03.sh
[transcript]: ../examples/security-lab/evidence/19-03.txt
[script2]: ../examples/security-lab/labs/19-03-exhaustion.sh
[script3]: ../examples/security-lab/labs/19-03-teach.sh
[run-exh]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/50848781149
[k8s-pid-limits]: https://kubernetes.io/docs/concepts/policy/pid-limiting/
[k8s-sysctl]: https://kubernetes.io/docs/tasks/administer-cluster/sysctl-cluster/
[cgroup-v2]: https://docs.kernel.org/admin-guide/cgroup-v2.html
[cadvisor-prom]: https://github.com/google/cadvisor/blob/master/docs/storage/prometheus.md
[t-0207]: ../02-networking/07-service-data-path.md#threats-and-controls
[run-exh-1]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/50837962920
[run-teach]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/51178138583
[man-fork]: https://man7.org/linux/man-pages/man2/fork.2.html
[man-open]: https://man7.org/linux/man-pages/man2/open.2.html
[man-inotify]: https://man7.org/linux/man-pages/man7/inotify.7.html
[man-inotify-init]: https://man7.org/linux/man-pages/man2/inotify_init.2.html
[man-connect]: https://man7.org/linux/man-pages/man2/connect.2.html
[ip-sysctl]: https://docs.kernel.org/networking/ip-sysctl.html
[ct-sysctl]: https://docs.kernel.org/networking/nf_conntrack-sysctl.html
[cd-2-0]: https://containerd.io/docs/2.3/containerd-2.0/
[kep-5758]: https://www.kubernetes.dev/resources/keps/5758/
[kubelet-config-file]: https://kubernetes.io/docs/tasks/administer-cluster/kubelet-config-file/
[kl-types-137]: https://raw.githubusercontent.com/kubernetes/kubernetes/v1.37.2/staging/src/k8s.io/kubelet/config/v1beta1/types.go
[kl-cm-137]: https://raw.githubusercontent.com/kubernetes/kubernetes/v1.37.2/pkg/kubelet/cm/pod_container_manager_linux.go
[cni-spec]: https://raw.githubusercontent.com/containernetworking/cni/main/SPEC.md
[images]: https://kubernetes.io/docs/concepts/containers/images/
[pod-update]: https://kubernetes.io/docs/concepts/workloads/pods/#pod-update-and-replacement
[cd-sanitize]: https://raw.githubusercontent.com/containerd/containerd/v2.3.4/internal/cri/util/sanitize.go
[imagetools]: https://docs.docker.com/reference/cli/docker/buildx/imagetools/inspect/
[oci-dist]: https://raw.githubusercontent.com/opencontainers/distribution-spec/main/spec.md
[static]: https://kubernetes.io/docs/concepts/workloads/pods/static-pods/
[kubelet-types]: https://raw.githubusercontent.com/kubernetes/kubernetes/master/staging/src/k8s.io/kubelet/config/v1beta1/types.go
[pss]: https://kubernetes.io/docs/concepts/security/pod-security-standards/
[debug]: https://kubernetes.io/docs/tasks/debug/debug-application/debug-running-pod/
[yama]: https://www.kernel.org/doc/html/latest/admin-guide/LSM/Yama.html
[nsenter]: https://man7.org/linux/man-pages/man1/nsenter.1.html
[strace]: https://man7.org/linux/man-pages/man1/strace.1.html
[c2005]: ../20-services-behind-the-platform/05-make-it-faster-and-prove-it.md
[perf]: https://perfwiki.github.io/main/
[bpftrace]: https://github.com/bpftrace/bpftrace
[cd-registry]: https://raw.githubusercontent.com/containerd/containerd/main/docs/cri/registry.md
[cd-cri-config]: https://raw.githubusercontent.com/containerd/containerd/main/docs/cri/config.md
[dist-config]: https://distribution.github.io/distribution/about/configuration/
[dist-mirror]: https://distribution.github.io/distribution/recipes/mirror/
[cd-hosts]: https://raw.githubusercontent.com/containerd/containerd/main/docs/hosts.md
[k8s-cred]: https://kubernetes.io/docs/tasks/administer-cluster/kubelet-credential-provider/
[harbor-cache]: https://goharbor.io/docs/main/administration/configure-proxy-cache/
[kl-syncpod]: https://github.com/kubernetes/kubernetes/blob/master/pkg/kubelet/kubelet.go
[run2]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/48929023957
[run3]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/48930375704
[kl-file]: https://github.com/kubernetes/kubernetes/blob/master/pkg/kubelet/config/file_linux.go
[ev-src]: https://raw.githubusercontent.com/kubernetes/kubernetes/master/pkg/kubelet/events/event.go
[oci-spec]: https://raw.githubusercontent.com/opencontainers/runtime-spec/main/config.md
[pod-lifecycle]: https://kubernetes.io/docs/concepts/workloads/pods/pod-lifecycle/
[static-pod]: https://kubernetes.io/docs/tasks/configure-pod-container/static-pod/
[crictl-task]: https://kubernetes.io/docs/tasks/debug/debug-cluster/crictl/
[crictl-ref]: https://raw.githubusercontent.com/kubernetes-sigs/cri-tools/master/docs/crictl.md
