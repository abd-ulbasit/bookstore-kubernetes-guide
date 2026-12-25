# 02: GPUs and accelerators

> The **device-plugin** model (kubelet ↔ device-plugin gRPC, the
> `nvidia.com/gpu` extended resource, why GPUs are countable,
> non-overcommittable resources unlike CPU/memory); the **NVIDIA GPU
> Operator** (driver, container toolkit, device plugin, DCGM exporter, node
> feature discovery: what each component does) installed via **pinned Helm**
> into its own namespace; requesting a GPU in a Pod (`limits:
> nvidia.com/gpu: 1`, why `limits == requests` for devices); GPU node pools
> + the `nvidia.com/gpu:NoSchedule` taint + tolerations + nodeAffinity so
> only GPU work lands on costly GPU nodes; **sharing** a GPU: time-slicing
> vs MPS vs **MIG** (tradeoffs, when which); GPU **observability** (DCGM →
> Prometheus, ties [Part 06
> ch.01](../06-production-readiness/01-observability-metrics.md)) and
> utilisation as the cost lever ([Part 06
> ch.06](../06-production-readiness/06-capacity-and-cost.md)); the
> PSA-`restricted` GPU-pod footgun (CUDA images default to root); **Dynamic
> Resource Allocation** (DRA), the newer way to ask for a device, with its
> objects (`ResourceSlice`, `DeviceClass`, `ResourceClaim`) run on kind with
> the Kubernetes example driver's fake GPUs; all applied with the **honest
> GPU reality** (a real GPU node is required; exact commands and
> representative labelled output, never faked) plus a CPU-only fallback
> note; the privileged namespaces the GPU stack and the DRA example driver
> need (registered exceptions); and a restricted-compliant GPU training Pod
> in [`examples/bookstore/ml/gpu/`](../examples/bookstore/ml/gpu/).

**Estimated time:** ~50 min read · ~110 min hands-on

**Prerequisites:** [Part 01 ch.03](../01-core-workloads/03-resources-and-qos.md): CPU/memory resources GPUs structurally differ from · [Part 04 ch.02](../04-scheduling/02-affinity-taints-topology.md): taints/tolerations that gate GPU node pools · [Part 06 ch.01](../06-production-readiness/01-observability-metrics.md): Prometheus pipeline DCGM exporter feeds

**You'll know after this:**

- explain the device-plugin model and why GPUs are non-overcommittable
- install the NVIDIA GPU Operator and verify driver + DCGM + device plugin
- request a GPU in a Pod and gate scheduling via taints + nodeAffinity
- compare time-slicing vs MPS vs MIG for GPU sharing
- avoid the PSA-restricted CUDA-image root-user footgun
- say which GPU components need host access, and why they get the exception
- run DRA on kind with fake GPUs and read the claim, the slice and the device a
  container sees
- say where DRA replaces the device plugin, time-slicing and MIG, and where it
  does not yet

<!-- tags: ml, gpu, mig, scheduling, observability, cost, dra -->

## Why this exists

[Part 01 ch.03](../01-core-workloads/03-resources-and-qos.md) taught CPU and
memory as the two resources a Pod requests. The whole guide bin-packed on them:
the scheduler places Pods by `requests`, the kubelet throttles CPU, limits may
exceed allocatable because CPU is *compressible*. **A GPU breaks every one of
those assumptions.** A physical GPU is not time-sliced by the kernel the way
CPU is; you cannot give a Pod "0.3 of a GPU" by default; you cannot overcommit
it; and a node either *has* the NVIDIA driver + runtime wired up or the GPU is
invisible to Kubernetes entirely. On top of that, GPU nodes are the most
expensive thing in the cluster and are frequently supply-constrained, so
*which* Pods are even allowed onto them, and how busy they are kept, is a
first-order cost decision, not a tuning detail.

[ch.01](01-why-ml-on-kubernetes.md) named this as one of the two genuinely-new
things ML brings to Kubernetes. This chapter is the mechanism: how the kubelet
learns a node has GPUs (the **device-plugin** API), how the **NVIDIA GPU
Operator** installs the entire driver/runtime/plugin/exporter stack for you,
how a Pod *requests* a GPU and why `limits == requests`, how to keep general
workloads *off* costly GPU nodes (the [Part 04 ch.02](../04-scheduling/02-affinity-taints-topology.md)
taint/toleration/affinity recipe, now load-bearing), the three ways to *share*
one GPU (time-slicing / MPS / MIG), and how to *see* GPU utilisation (DCGM →
Prometheus, the [Part 06 ch.01](../06-production-readiness/01-observability-metrics.md)
pipeline). And it is **honest**: real GPU steps need a real GPU node: the
Bookstore recommendations model is deliberately tiny and CPU-only (chapters
[03](03-batch-and-gang-scheduling.md) and [04](04-distributed-training.md)),
so GPU here is the *"now scale it up"* path with exact commands and
representative, clearly-labelled output, never invented `nvidia-smi` numbers.

## Mental model

**A GPU is an *extended resource* a per-node agent advertises: countable,
indivisible by default, request==limit, and gated onto a tainted node pool.**

- **Device plugin = "this node has N of resource X".** The kubelet does not
  know about GPUs natively. A **device plugin** (a DaemonSet Pod on each GPU
  node) registers over a local gRPC socket and tells the kubelet "I have 4
  `nvidia.com/gpu`". The kubelet adds that to the node's `allocatable`. The
  scheduler then treats `nvidia.com/gpu` like any **extended resource**: a Pod
  that requests it only fits a node with enough *uncommitted* count. This is
  the same extended-resource machinery the guide mentioned for scheduling
  ([Part 04 ch.01](../04-scheduling/01-scheduler-and-nodes.md)): GPUs are its
  most important real use.
- **You don't request a GPU; you *limit* one.** For devices you set
  `resources.limits["nvidia.com/gpu"]: 1`. Kubernetes auto-copies it to
  `requests` and **requires `limits == requests` for extended resources**;
  there is no fractional or burstable GPU at the core API level. A whole device
  is assigned to the container for its lifetime. (Sharing one GPU across Pods
  is possible but *opt-in* via time-slicing / MPS / MIG (below), never the
  default.)
- **GPU nodes are a fenced, expensive pool.** A GPU node should run *only* GPU
  work, or you waste money parking a stateless web Pod on a $$$ accelerator
  host. The recipe is exactly [Part 04 ch.02](../04-scheduling/02-affinity-taints-topology.md):
  **taint** the GPU pool (`nvidia.com/gpu=present:NoSchedule`, applied when the
  node pool is created), give GPU Pods a matching **toleration**, and
  add **nodeAffinity** so they are *attracted* to GPU nodes (a toleration only
  removes the fence; affinity pulls them in). General Bookstore Pods carry no
  toleration, so they cannot drift onto GPU nodes. This fence is a cost
  control. It is not a security boundary: a Pod author who writes the same
  toleration and affinity gets onto the GPU nodes, and nothing in this chapter
  stops an author from writing them.
- **The GPU Operator installs the whole stack so you don't.** Driver + NVIDIA
  container toolkit + device plugin + DCGM metrics exporter + node feature
  discovery is a lot of node plumbing. The **NVIDIA GPU Operator** is a single
  operator (one `ClusterPolicy` CR) that deploys and lifecycles all of it via a
  pinned Helm chart in its own namespace: the [Operator](#further-reading)
  pattern applied to "make GPUs work". That namespace is one of two privileged
  namespaces in Part 12 (the DRA example driver's is the other), because the
  stack needs host access (below).
- **DRA is the other way to ask for a device.** The device plugin says "this
  node has 4 of `nvidia.com/gpu`". DRA says "this device, with these
  attributes", and the claim records the device the scheduler picked. [Step
  6](#6-dynamic-resource-allocation-without-a-gpu-run-on-kind) shows the path
  on kind with the example driver, and [DRA against the device
  plugin](#dra-against-the-device-plugin-time-slicing-and-mig-cited-not-run)
  compares the two. The device plugin stays the default in this chapter.

The trap to keep in view: PSA `restricted` does **not** exempt GPU pods, and
most CUDA/framework images default to **root**. The refusal, and the four
fields it asks for, are shown once in
[Part 12 ch.01 step 3](01-why-ml-on-kubernetes.md#3-a-refused-pod-the-control-working).
A GPU Pod needs the same four fields, set the same way
([Part 05 ch.02](../05-security/02-pod-security.md)). The hands-on checks what
is specific to the CUDA image and then runs the compliant shape.

A second trap sits under the GPU Pods. The stack that makes the GPU visible
(driver, container toolkit, device plugin, DCGM exporter, GPU feature discovery
and node feature discovery) needs host access, and it cannot run `restricted`.
It gets its own namespace, the registered exception, and no workload shares it.

## Threats and controls

Each row is specific to GPUs. The fourth row is a cost fence. It is not a
security boundary, and the note below the table says what would be needed to
make it one.

| Threat | Control taught here | Goes deeper |
|---|---|---|
| The GPU stack's node agents run with host access. A compromised driver, toolkit or device plugin is a compromised node | Their own namespace, `gpu-operator`, labelled `privileged` and registered as an exception in Part 12, with a reason, an upstream citation and an expiry. Step 1 shows which components need what | [05.02](../05-security/02-pod-security.md) for the levels; the registry in `security/namespace-exceptions.yaml` |
| A GPU workload runs as root, because CUDA images declare no user | Every GPU workload is `restricted`: a non-root UID, dropped capabilities and a seccomp profile. Step 3 reads the CUDA image's declared user | [01.01](../01-core-workloads/01-pods.md#baseline); the refusal in [Part 12 ch.01](01-why-ml-on-kubernetes.md#3-a-refused-pod-the-control-working) |
| Two tenants share one GPU and see each other's memory or faults | Exclusive GPUs by default. Time-slicing only where tenants trust each other, and MIG for hardware isolation. Step 5 cites both | [08.04](../08-day-2-operations/04-multi-tenancy-and-namespaces.md) |
| An ordinary Pod takes a costly GPU node by accident | A taint on the GPU pool, and a toleration and a required nodeAffinity on GPU Pods only. This is a cost fence, so it does not stop a tenant who writes the same toleration on purpose | [04.02](../04-scheduling/02-affinity-taints-topology.md) |
| A DRA driver's kubelet plugin writes CDI specs and mounts kubelet directories on the node | Its own namespace, labelled `privileged` and registered. Workloads that claim a device stay `restricted` (step 6b) | [05.02](../05-security/02-pod-security.md) |

The first row is the exception. The fifth row adds a second one, for the lab's
DRA example driver, so Part 12 now has two privileged namespaces: the GPU
Operator's and the lab-only `p12-02-dra-driver`. A GPU workload never joins
either. A GPU workload that asks for privilege is refused like any other Pod.

**Not in this chapter: keeping tenants off the GPU pool.** A toleration is a
scheduling filter, and any Pod author can add one. Stopping a tenant from
adding the GPU toleration, or the affinity that pulls its Pods onto GPU nodes,
needs an admission control. A `ValidatingAdmissionPolicy` that limits which
namespaces may set those fields, or the `PodTolerationRestriction` admission
plugin with a namespace-level toleration allow-list, would do it. This chapter
installs neither, so the taint keeps honest workloads off the pool and does
not protect it.

## Diagrams

### kubelet ↔ device plugin → GPU allocation → Pod (Mermaid)

```mermaid
flowchart TB
    op["NVIDIA GPU Operator<br/>(pinned Helm, own ns)<br/>ClusterPolicy CR"]
    drv["installs on GPU nodes:<br/>driver + container toolkit<br/>+ NFD + GFD + DCGM exporter"]
    dp["nvidia device plugin<br/>(DaemonSet, GPU nodes)"]
    kbl["kubelet on GPU node"]
    alloc["node.status.allocatable:<br/>nvidia.com/gpu: 4"]
    sched["kube-scheduler"]
    pod["Pod: limits nvidia.com/gpu: 1<br/>+ toleration + nodeAffinity<br/>+ restricted securityContext"]
    bind["bound to a GPU node;<br/>plugin Allocate() injects the<br/>device + CUDA env into the container"]

    op --> drv --> dp
    dp -->|"Register (plugin -> kubelet)"| kbl
    kbl -->|"ListAndWatch (kubelet calls;<br/>plugin streams device IDs back)"| dp
    kbl -->|"Allocate (kubelet calls<br/>on Pod admission)"| dp
    kbl --> alloc
    alloc --> sched
    pod --> sched
    sched -->|"fits: enough free nvidia.com/gpu<br/>+ tolerates GPU taint"| bind
```

### Full GPU vs MIG vs time-slicing vs MPS (ASCII)

```
 ONE PHYSICAL GPU, FOUR WAYS TO HAND IT OUT
 ─────────────────────────────────────────────────────────────────────────────
 Mode          What a "GPU" means      Isolation         Best for
 ------------  ----------------------  ----------------  --------------------------
 Exclusive     1 Pod = 1 whole GPU     no sharing        training; the safe default
  (default)      limits: nvidia.com/      by design
                 gpu: 1

 MIG           HW-partitioned into     STRONG (HW        many smaller, isolated
  (supported)    instances, e.g.         partitions:       jobs/inference on big
                 nvidia.com/             mem + compute     GPUs; predictable QoS
                 mig-1g.10gb: 1          fenced)

 Time-slicing  N Pods share 1 GPU by   NONE (round-      dev/notebooks, bursty
                 the driver round-       robin time; no    low-duty inference;
                 robining; advertised    mem isolation,    NOT for guaranteed
                 as N "nvidia.com/gpu"   noisy neighbour)  perf or untrusted tenants

 MPS           N Pods share via CUDA   separate GPU      concurrent small kernels
  (Multi-       Multi-Process Service   address spaces;  from cooperating
   Process)      (concurrent contexts)   limited fault     workloads; better
                                         containment       throughput than slicing

 RULE OF THUMB:  training → exclusive (or MIG slice).  Inference/dev that can't
   fill a GPU → MIG if the HW supports it (real isolation); else time-slicing
   (cheap, no isolation) or MPS (better throughput, limited fault containment).
   Tenants who do not trust each other get exclusive GPUs or MIG. Sharing is
   always OPT-IN config on the device plugin / GPU Operator — never automatic.
```

## Hands-on with the Bookstore

**Assumed working directory: the guide repo root (`full-guide/`).** Requires
the PSA-`restricted` `bookstore-ml` namespace from
[ch.01](01-why-ml-on-kubernetes.md)
(`kubectl get ns bookstore-ml`). This chapter adds **one new file**,
[`examples/bookstore/ml/gpu/recommender-train-gpu.yaml`](../examples/bookstore/ml/gpu/recommender-train-gpu.yaml),
and changes nothing in the existing Bookstore.

> **The honest GPU reality (read first).** kind runs in containers on your
> machine and has **no GPU**. The GPU Operator install, `nvidia-smi`, and
> the GPU Pod in step 2 require a **real GPU node pool** (a cloud GPU node
> group, or a bare-metal box with an NVIDIA GPU + driver). Steps 1, 2 and 5
> are **cited, not run**: their outputs are **representative, labelled
> illustrative** text, not captures. Steps 3, 4 and 6 ran on a kind cluster,
> and their output is captured below. Step 6 ran on kind with fake GPUs from
> the Kubernetes project's example driver, which publishes devices that no
> container can use. It was recorded later, on a fresh cluster, and its
> transcript is appended to the lab's evidence file under its own header.
> The lab cluster's node has a different name from the examples below, and
> the captured lines keep the name the lab printed.
> **The recommendations model itself needs no GPU**: it is tiny and
> CPU-only. Chapter 03 gang-schedules a two-worker CPU training run, and
> chapter 04 trains it on CPU. GPU here is purely the *"scale training up"*
> path, marked as such everywhere.

> **Step 6 is Tier A (kind).** Run it only against a cluster you own. It does
> not use `bookstore-ml`: it creates two namespaces of its own. The comparison
> under "How it works under the hood" and the list after step 6h are cited, not
> run. The script is
> [`labs/12-02-dra.sh`](../examples/security-lab/labs/12-02-dra.sh). Its
> output, steps 6a to 6h, is appended to
> [`evidence/12-02.txt`](../examples/security-lab/evidence/12-02.txt) under a
> header of its own, after the recording of
> [`labs/12-02.sh`](../examples/security-lab/labs/12-02.sh) that covers steps 3
> and 4. Steps 6a to 6h were recorded later, by running the script locally
> with a harness that mirrors the `lab-on-runner.yml` workflow, not on a
> GitHub Actions runner. The versions were kind v0.33.0, Kubernetes v1.37.0,
> kubectl v1.37.2 and Helm v3.22.1, and the harness set etcd's
> `--unsafe-no-fsync` because the host disk was slow, which you do not need
> on a normal disk. The 6a to 6h script needs `kubectl`, `helm` and `jq` on
> your PATH, and a `docker` CLI that can reach the kind node container for the
> CDI check in step 6a (without it, that check is skipped and says so). It pins
> the chart and the images by digest, and it does not pin the three tools: step
> 6a prints their versions. It refuses to run unless the kubectl context starts
> with `kind-`, the server is 1.37 or later, neither of its namespaces exists,
> and neither of the two `DeviceClass` names it uses exists, and it deletes
> everything it made at the end. When one of its waits times out, it prints a
> line that says so.
> What did not work the first time: in the first run, `helm install` hit its
> 240 second timeout while the driver's Pod was still in `ContainerCreating`,
> and the script printed no events, so the cause was not captured. The later
> runs pulled the same image in about five seconds. Two script mistakes were
> fixed, a `jq` expression that read the wrong object and a doubled heredoc,
> and a fourth run was dropped because the registry gate could not read a shell
> variable in the label command. A fifth run was replaced after a review, once
> the script printed the Helm and `jq` versions and skipped the CDI check when
> no `docker` CLI reaches the node. A sixth run was replaced after a second
> review, once the script also used up every device, gave the Pods their own
> ServiceAccount and a default-deny `NetworkPolicy`, and added the early
> refusals. The recording is the seventh run. The script ends with an
> unconditional `exit 0`, so the transcript's content is the evidence, not the
> script's exit status.
>
> Steps 6i to 6k come from
> [`labs/12-02-teach.sh`](../examples/security-lab/labs/12-02-teach.sh), run on
> a GitHub-hosted runner, not on the lab host
> ([run 51179131002](https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/51179131002),
> attempt 1). Its output is appended to the same evidence file, and it exited
> 0. etcd kept its fsync. The cluster had one node, with kind v0.33.0,
> Kubernetes v1.37.0, kubectl v1.37.2, Helm v3.22.1 and `jq` 1.8.1. At the
> footprint check in step 6l, the node used 568.6MiB of 15.61GiB.

### 1. Install the GPU Operator in its own namespace (not run here)

On a cluster with GPU nodes, create the operator's namespace and label it
before the install. The operator's Pods need the `privileged` level, so the
namespace must allow it when the cluster enforces Pod Security admission. The
[GPU Operator docs](https://docs.nvidia.com/datacenter/cloud-native/gpu-operator/latest/getting-started.html)
give the same label. Then install from the operator's **pinned** Helm chart,
never from a `releases/latest/download/<FILE>.yaml` URL, the same rule as every
operator install in this guide:

```sh
# Label first. privileged is the lowest level the stack runs under (the table
# below shows why). audit and warn stay at restricted, so every privileged Pod
# still shows up as a restricted violation in the logs.
kubectl create namespace gpu-operator
kubectl label namespace gpu-operator \
  pod-security.kubernetes.io/enforce=privileged \
  pod-security.kubernetes.io/audit=restricted \
  pod-security.kubernetes.io/warn=restricted --overwrite

# Pin the chart you have tested and bump it deliberately. v26.7.2 was the
# newest chart when this chapter was checked (helm search repo nvidia/gpu-operator).
GPU_OPERATOR_VERSION="v26.7.2"

helm repo add nvidia https://helm.ngc.nvidia.com/nvidia && helm repo update
helm install gpu-operator nvidia/gpu-operator -n gpu-operator \
  --version "$GPU_OPERATOR_VERSION" --wait
# Nodes that already carry the NVIDIA driver: add --set driver.enabled=false.
```

What each component does, and the host access it asks for. The access column
comes from the operator's v26.7.2 sources and the chart render. The lab checked
both, and its counts are below:

| Component | Role | Host access in the v26.7.2 sources |
|---|---|---|
| **NVIDIA driver** (DaemonSet) | the kernel driver on each GPU node, or a check of a pre-installed host driver | privileged containers, `hostPID`, mounts of the host root `/` and `/sys` |
| **NVIDIA container toolkit** | wires the container runtime so containers can see the GPU | privileged containers, `hostPID`, mounts of the host root `/` and `/dev/char` |
| **device plugin** (DaemonSet) | advertises `nvidia.com/gpu` to the kubelet over the device-plugin gRPC API | privileged containers, mounts of the host root `/` and the kubelet's device-plugin directory |
| **DCGM exporter** | exports GPU metrics (utilisation, memory, power) for Prometheus | privileged containers, a mount of the kubelet's pod-resources directory |
| **GPU Feature Discovery** (DaemonSet) | emits `nvidia.com/gpu.*` labels such as `product`, `count` and `memory` | privileged containers, a mount of `/sys` |
| **Node Feature Discovery** (worker) | labels each node with hardware features, such as the NVIDIA PCI vendor ID | not privileged, but seven `hostPath` mounts, among them `/boot`, `/sys` and `/usr/lib` |

The chart renders one DaemonSet, NFD's worker. The GPU components are created
at runtime from the `ClusterPolicy`, so their privileges come from the
operator's sources. Each count below is the number of matching lines in a
file, not a count of containers, so read the counts as a sign of host access:

<!-- gate: output -->
```
privileged: true in the render: 0
hostPath volumes in the render: 7
```

<!-- gate: output -->
```
state-driver/0500_daemonset.yaml             privileged=6 hostPID=1 hostPath=14
state-container-toolkit/0500_daemonset.yaml  privileged=2 hostPID=1 hostPath=8
state-device-plugin/0500_daemonset.yaml      privileged=3 hostPID=0 hostPath=7
state-dcgm-exporter/0800_daemonset.yaml      privileged=2 hostPID=0 hostPath=2
gpu-feature-discovery/0500_daemonset.yaml    privileged=3 hostPID=0 hostPath=3
```

The seven `hostPath` mounts in the render all belong to the NFD worker. Baseline
forbids privileged containers, host namespaces and `hostPath` volumes, so the
stack cannot run at `baseline` either. The
[Pod Security Standards](https://kubernetes.io/docs/concepts/security/pod-security-standards/#baseline)
list those restrictions. `privileged` is the lowest level that admits all of
it, and the namespace holds the stack and nothing else. Its registry entry in
`security/namespace-exceptions.yaml` names this chapter and expires within
twelve months.

Two things shrink the surface. `driver.enabled=false` leaves out the driver
DaemonSet on nodes that already carry the driver, as the
[operator docs](https://docs.nvidia.com/datacenter/cloud-native/gpu-operator/latest/getting-started.html)
describe. And the chart version is a security control: a driver bump runs with
host access on every GPU node, so upgrade it like a node-OS change and test it
on a canary pool first. A silent bump can break every training job on the
cluster.

The operator reconciles a single **`ClusterPolicy`** CR. On a GPU cluster it
brings up the stack, and the commands below show what to watch:

```sh
kubectl get pods -n gpu-operator
kubectl get nodes -o custom-columns=\
'NODE:.metadata.name,GPU:.status.allocatable.nvidia\.com/gpu'
```

Illustrative output from a GPU node, not captured here. The names are the
DaemonSets' own names in the operator sources:

```
nvidia-driver-daemonset-xxxxx                      Running
nvidia-container-toolkit-daemonset-xxxxx           Running
nvidia-device-plugin-daemonset-xxxxx               Running
nvidia-dcgm-exporter-xxxxx                         Running
gpu-feature-discovery-xxxxx                        Running
gpu-operator-node-feature-discovery-worker-xxxxx   Running
gpu-operator-xxxxxxxxxx-xxxxx                      Running

NODE         GPU
gpu-node-1   1        <- the device plugin advertised the GPU
cpu-node-1   <none>   <- no GPU here
```

### 2. `nvidia-smi` from a GPU Pod (GPU node, not run here)

The check that a GPU is usable from a Pod. The manifest is complete and
restricted-compliant. Its base image declares no user (the image config in the registry says so),
so the UID is ours to pick: 65532, the same number the Job uses. Save the two
documents as `gpu-smoketest.yaml`:

```yaml
apiVersion: v1
kind: ServiceAccount
metadata:
  name: gpu-smoketest
  namespace: bookstore-ml
automountServiceAccountToken: false
---
apiVersion: v1
kind: Pod
metadata:
  name: gpu-smoketest
  namespace: bookstore-ml
spec:
  serviceAccountName: gpu-smoketest
  automountServiceAccountToken: false
  restartPolicy: Never
  tolerations:                      # PERMISSION past the GPU pool taint
    - { key: nvidia.com/gpu, operator: Exists, effect: NoSchedule }
  affinity:                         # ATTRACTION: GPU nodes only
    nodeAffinity:
      requiredDuringSchedulingIgnoredDuringExecution:
        nodeSelectorTerms:
          - matchExpressions:
              - { key: nvidia.com/gpu.present, operator: In, values: ["true"] }
  securityContext:
    runAsNonRoot: true
    runAsUser: 65532
    runAsGroup: 65532
    seccompProfile: { type: RuntimeDefault }
  containers:
    - name: gpu-smoketest
      # nvidia/cuda:12.4.1-base-ubuntu22.04, pinned by its index digest.
      image: nvidia/cuda@sha256:0f6bfcbf267e65123bcc2287e2153dedfc0f24772fb5ce84afe16ac4b2fada95
      command: ["nvidia-smi"]
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities: { drop: ["ALL"] }
      resources:
        requests: { cpu: 100m, memory: 128Mi }
        limits: { cpu: 500m, memory: 256Mi, nvidia.com/gpu: 1 }
      volumeMounts:
        - { name: tmp, mountPath: /tmp }
  volumes:
    - name: tmp
      emptyDir: {}
```

```sh
kubectl apply -f gpu-smoketest.yaml
kubectl logs -n bookstore-ml gpu-smoketest
kubectl delete -n bookstore-ml pod gpu-smoketest
```

Illustrative `nvidia-smi` output **from a real GPU node**, not captured here
(the model, driver and numbers depend on your hardware):

```
+-----------------------------------------------------------------------------+
| NVIDIA-SMI 550.xx       Driver Version: 550.xx     CUDA Version: 12.4        |
|-------------------------------+----------------------+----------------------+
| GPU  Name        Persistence-M| Bus-Id        Disp.A | Volatile Uncorr. ECC |
| Fan  Temp  Perf  Pwr:Usage/Cap|         Memory-Usage | GPU-Util  Compute M. |
|===============================+======================+======================|
|   0  <GPU model>          On  | 00000000:00:1E.0 Off |                  Off |
| N/A   34C    P0    25W / 300W |      0MiB / <NN>MiB  |      0%      Default |
+-------------------------------+----------------------+----------------------+
```

`0%` and `0MiB` mean idle: the command ran, and no workload did. The point is
that the container **sees the GPU** under a `restricted` securityContext. If it
fails with a permission error, do not relax the namespace. The exception is for
the GPU stack, and a GPU workload never joins it. Change the workload's UID or
its image and keep the namespace restricted. If you see `nvidia-smi: command
not found` or no GPU, the device plugin or toolkit is not ready. Re-check
step 1, because that is the usual failure.

### 3. The restricted profile refuses the root default (run on kind)

The refusal itself is shown once, in
[Part 12 ch.01 step 3](01-why-ml-on-kubernetes.md#3-a-refused-pod-the-control-working).
A GPU Pod built from a root-default CUDA image gets the same four refusals, so
this step does not repeat that output. What is specific to GPUs is the image.
The CUDA base image used in this chapter declares no user, so a Pod that leaves
the user unset runs as root. Read the declared user from the registry, pinned
by digest:

```sh
docker buildx imagetools inspect nvidia/cuda@sha256:0f6bfcbf267e65123bcc2287e2153dedfc0f24772fb5ce84afe16ac4b2fada95 \
  --format '{{json .Image}}' \
  | python3 -c 'import json,sys; d=json.load(sys.stdin)["linux/amd64"]; print(d.get("config",{}).get("User") or "<no USER declared>")'
```

<!-- gate: output -->
```
<no USER declared>
```

Admission refuses a Pod built from this image before a node runs it, so the
image is never pulled. The fix is the securityContext in step 2, not a looser
namespace. The UID the Pod sets must also be able to read the CUDA libraries and
the training code, because the image's files were written for root. Step 4 runs
the compliant shape.

### 4. The restricted GPU Job, admitted and then Pending (run on kind)

The committed manifest
[`examples/bookstore/ml/gpu/recommender-train-gpu.yaml`](../examples/bookstore/ml/gpu/recommender-train-gpu.yaml)
is the *"now train the recommender on a GPU"* shape. It holds two documents: a
ServiceAccount of its own, and a built-in `Job`, so it dry-runs without a CRD.
The Pod carries the baseline, the GPU toleration and a required nodeAffinity.
Validate it on the client, then ask the API server to admit it into the
restricted namespace. A dry run does not schedule, so none of this needs a GPU:

```sh
# from the repo root (full-guide/)
kubectl apply --dry-run=client -f examples/bookstore/ml/gpu/recommender-train-gpu.yaml

# PSA proof: the server runs admission, Pod Security included, in bookstore-ml
kubectl apply --dry-run=server -n bookstore-ml \
  -f examples/bookstore/ml/gpu/recommender-train-gpu.yaml
```

Captured output. The client dry run:

<!-- gate: output -->
```
serviceaccount/recommender-train-gpu created (dry run)
job.batch/recommender-train-gpu created (dry run)
```

The server dry run, with no PodSecurity warning:

<!-- gate: output -->
```
serviceaccount/recommender-train-gpu created (server dry run)
job.batch/recommender-train-gpu created (server dry run)
```

Applying the Job for real is safe on this cluster, and it shows the scheduler's
reason. The Pod stays `Pending`, because nothing on the cluster is a GPU node.
On a GPU cluster the same command schedules the Pod.

```sh
kubectl apply -f examples/bookstore/ml/gpu/recommender-train-gpu.yaml
kubectl get pods -n bookstore-ml -l job-name=recommender-train-gpu
kubectl get events -n bookstore-ml --field-selector reason=FailedScheduling
```

The Pod and the events, as captured:

<!-- gate: output -->
```
NAME                          READY   STATUS    RESTARTS   AGE
recommender-train-gpu-9gcr9   0/1     Pending   0          0s
```

<!-- gate: output -->
```
REASON             MESSAGE
FailedScheduling   0/1 nodes are available: 1 node(s) didn't match Pod's node affinity/selector. preemption: 0/1 nodes are available: 1 Preemption is not helpful for scheduling.
```

The message names the affinity, not the GPU count. This node does not carry
`nvidia.com/gpu.present=true`, which the GPU Operator sets on GPU nodes, so the
required nodeAffinity removes it before the GPU count matters. On a GPU node
with that label, the affinity passes and the GPU count decides. The Pod never
starts, so no training image is pulled. The recommender does not need this path
to work end to end: [chapter 03](03-batch-and-gang-scheduling.md) and
[chapter 04](04-distributed-training.md) run it CPU-only. Remove the Job
when you are done:

```sh
kubectl delete -f examples/bookstore/ml/gpu/recommender-train-gpu.yaml
```

### 5. Sharing a GPU and seeing utilisation (cited, not run here)

You rarely give every small job a whole GPU. **Sharing is opt-in config** on
the device plugin / GPU Operator:

- **Time-slicing**: a device-plugin config tells the plugin to advertise one
  physical GPU as N `nvidia.com/gpu` "replicas"; the driver round-robins. The
  replicas have **no memory or fault isolation** between them. The
  [GPU Operator's sharing page](https://docs.nvidia.com/datacenter/cloud-native/gpu-operator/latest/gpu-sharing.html)
  says so, and it is fine for dev notebooks and bursty, non-critical work. It is
  *never* the choice for guaranteed performance or for tenants who do not trust
  each other: a neighbour's crash or memory use reaches you.
- **MPS**: CUDA Multi-Process Service gives each client its own GPU address
  space and runs the clients' kernels concurrently. NVIDIA documents only
  **limited fault containment** for it
  ([MPS memory protection and error containment](https://docs.nvidia.com/deploy/mps/when-to-use-mps.html)).
  It suits cooperating workloads from one trust domain, and throughput is its
  point, not isolation.
- **MIG**: on supported GPUs, hardware-partitions the card into instances
  advertised as, for example, `nvidia.com/mig-1g.10gb`. Each instance has
  dedicated compute and memory. The GPU Operator's sharing page states that MIG
  gives **memory and fault isolation at the hardware layer**, and the
  [MIG user guide](https://docs.nvidia.com/datacenter/tesla/mig-user-guide/)
  describes the instances as isolated. This is the right answer for many
  isolated jobs or inference on one large GPU.

Exclusive GPUs stay the default. Sharing is a deliberate choice, and the
threat table's second-tenant row is the reason.

Utilisation is the **cost lever** (idle GPUs burn money: [ch.01](01-why-ml-on-kubernetes.md)
and [Part 06 ch.06](../06-production-readiness/06-capacity-and-cost.md)). The
GPU Operator's **DCGM exporter** publishes Prometheus metrics; scrape them with
the exact [Part 06 ch.01](../06-production-readiness/01-observability-metrics.md)
pipeline (a `ServiceMonitor`/scrape config), then alert/dashboard on idle.
[12.24][c1224] writes the idle-GPU rule and tests it:

```sh
# Metric names from the exporter's default counters file (etc/default-counters.csv
# in NVIDIA/dcgm-exporter, dcgm-exporter 4.9.0 and later; before 4.9.0 they were
# DCGM_FI_DEV_GPU_UTIL, DCGM_FI_DEV_FB_USED and DCGM_FI_DEV_POWER_USAGE). The
# values come from a GPU node:
#   DCGM_FI_DEV_GPU_UTIL_RATIO    GPU utilisation, 0 to 1  (the headline cost signal)
#   DCGM_FI_DEV_FB_USED_BYTES     framebuffer (VRAM) bytes used
#   DCGM_FI_DEV_BOARD_POWER_WATTS watts
# Wire them into Prometheus exactly like Part 06 ch.01 (ServiceMonitor / scrape
# config) and alert on GPUs allocated-but-idle = paying for nothing.
kubectl get svc -n gpu-operator -l app=nvidia-dcgm-exporter
```

### 6. Dynamic Resource Allocation without a GPU (run on kind)

Steps 1, 2 and 5 cannot run on kind, because kind has no GPU. Dynamic Resource
Allocation (DRA) is the part of the GPU story that kind can show truthfully. A
driver publishes devices as `ResourceSlice` objects, and a Pod asks for one
through a `ResourceClaim` that names a `DeviceClass`. The Kubernetes project's
example driver, `dra-example-driver`, publishes fake GPUs. Its README says
that no "actual" GPUs are made available to any containers. Instead, a set of
environment variables are set in each container ([driver
README](https://github.com/kubernetes-sigs/dra-example-driver/blob/v0.5.0/README.md)).

So this step shows the API and the scheduling path. It shows nothing about
hardware. It does not test a vendor driver, MIG, or any real isolation between
Pods that share a device. The cluster is a fresh kind cluster built from
[`cluster-restricted-default.yaml`](../examples/security-lab/kind/cluster-restricted-default.yaml),
as [Part 00 ch.07](../00-foundations/07-local-cluster-setup.md) builds it, with
Kubernetes 1.37.0 and no custom kind config. The node's containerd
already reports CDI on (6a), and the driver needs CDI to hand devices to
containers.

The Kubernetes pages for the objects in this step are [Dynamic Resource
Allocation](https://kubernetes.io/docs/concepts/scheduling-eviction/dynamic-resource-allocation/),
[DRA API
objects](https://kubernetes.io/docs/concepts/resource-management/dynamic-resource-allocation/dra-api/)
and [Allocate devices to workloads with
DRA](https://kubernetes.io/docs/tasks/configure-pod-container/assign-resources/allocate-devices-dra/).

#### 6a. The API version, the runtime and the pins

The commands below use shell variables, and the transcript shows the commands
with the variables unexpanded. Set them once, in the same shell. The three
pins are `CHART_DIGEST`, `DRIVER_IMAGE_TAG` (the tag with the image's index
digest) and `BUSYBOX`. The lab's node is named `lab-12-02-dra-control-plane`,
and the captured lines keep that name.

```sh
NS=p12-02-dra
NS_DRIVER=p12-02-dra-driver
CHART=oci://registry.k8s.io/dra-example-driver/charts/dra-example-driver
CHART_DIGEST=sha256:5f91e55ba97d985b12567c5cba90b15da8f23f507ac11f2ae20f75cd90d7f417
DRIVER=gpu.example.com
DRIVER_IMAGE_TAG='v0.5.0@sha256:c1488eb51e086bd6b885a667c7d059382844e54e5917a71bcf734c04edfbb62f'
BUSYBOX=busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662
CLASS=p12-02-large-gpu
node=lab-12-02-dra-control-plane   # your kind node's container name (docker ps)
```

Check the versions and the API group, the node runtime, and the pins:

```sh
kubectl version | grep -E 'Client Version|Server Version'
helm version --short
jq --version
kubectl get --raw /apis/resource.k8s.io | jq -r '"preferred: " + .preferredVersion.groupVersion, "served: " + ([.versions[].version] | join(" "))'
kubectl api-resources --api-group=resource.k8s.io --no-headers | awk '{print $1, $(NF-2), $NF}'
docker exec "$node" crictl info | jq -c '{enableCDI: .config.enableCDI, cdiSpecDirs: .config.cdiSpecDirs}'
docker exec "$node" containerd --version
echo "chart:  $CHART@$CHART_DIGEST"
echo "driver: registry.k8s.io/dra-example-driver/dra-example-driver:$DRIVER_IMAGE_TAG"
echo "test:   $BUSYBOX"
```

<!-- gate: output -->
```
Client Version: v1.37.2
Server Version: v1.37.0
v3.22.1+gd6c1a0e
jq-1.8.1
```

<!-- gate: output -->
```
preferred: resource.k8s.io/v1
served: v1
```

<!-- gate: output -->
```
deviceclasses resource.k8s.io/v1 DeviceClass
devicetaintrules resource.k8s.io/v1 DeviceTaintRule
resourceclaims resource.k8s.io/v1 ResourceClaim
resourceclaimtemplates resource.k8s.io/v1 ResourceClaimTemplate
resourceslices resource.k8s.io/v1 ResourceSlice
```

<!-- gate: output -->
```
{"enableCDI":true,"cdiSpecDirs":["/etc/cdi","/var/run/cdi"]}
```

<!-- gate: output -->
```
containerd github.com/containerd/containerd/v2 v2.3.4 db8809540e1a7a9da5d518876894933ff55692ab
```

<!-- gate: output -->
```
chart:  oci://registry.k8s.io/dra-example-driver/charts/dra-example-driver@sha256:5f91e55ba97d985b12567c5cba90b15da8f23f507ac11f2ae20f75cd90d7f417
driver: registry.k8s.io/dra-example-driver/dra-example-driver:v0.5.0@sha256:c1488eb51e086bd6b885a667c7d059382844e54e5917a71bcf734c04edfbb62f
test:   busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662
```

The server serves `resource.k8s.io/v1` and no other version of the group, and
it prefers v1. Four of the five kinds are objects this chapter uses.
`DeviceTaintRule` is the fifth, and this chapter does not use it. The DRA API
page says that "All of these API kinds are included in the `resource.k8s.io/v1`
API group", so v1 is the generally available API, and this cluster serves
nothing else. Manifests written for `v1beta1` or `v1beta2`, which older posts
and older drivers still show, are not served here (the `served:` line above
lists `v1` alone). They need `apiVersion: resource.k8s.io/v1`, and each request
needs checking against the shape used below, where the class name and the
selectors sit under `exactly`.

The version numbers look inconsistent until you separate the API from the
feature gate. The v1 API arrived with Kubernetes 1.34, when the project's
release post, ["Kubernetes v1.34: DRA has graduated to
GA"](https://kubernetes.io/blog/2025/09/01/kubernetes-v1-34-dra-updates/),
announced that many of the group's APIs had graduated to GA. The task page asks
for a server at 1.34 or later. The DRA page says the
`DynamicResourceAllocation` feature was first available in 1.30 and has been
stable since 1.35, when its feature gate was locked on. The lab runs 1.37.0,
past both dates.

The node runs containerd 2.3.4 with `enableCDI` set to true and the default
CDI spec directories. Containerd's configuration reference lists `/etc/cdi`
and `/var/run/cdi` as the directories it scans ([containerd CRI
config](https://github.com/containerd/containerd/blob/main/docs/cri/config.md)).
Its release notes say the `enable_cdi` option is deprecated in v2.2 and
removed in v2.4, and that CDI support is then always enabled ([containerd
RELEASES.md](https://github.com/containerd/containerd/blob/main/RELEASES.md)).

The three pins are the chart, the driver image and the test image. The chart
is pinned by OCI digest, and the driver image by the digest of its index. The
test image is pinned by digest as well, as the baseline asks for third-party
images. A tag can move, and a digest cannot.

#### 6b. The driver needs privileged, the workloads do not

The workload namespace is labelled `restricted` for all three modes. The
driver namespace is labelled `privileged` for enforce, because the driver's
kubelet plugin needs host access. Its audit and warn modes stay at
`restricted`, so every privileged Pod still shows up as a restricted violation,
as a warning to the client and as an annotation in the audit log.

```sh
kubectl create namespace "$NS" && kubectl label namespace "$NS" \
  pod-security.kubernetes.io/enforce=restricted \
  pod-security.kubernetes.io/audit=restricted \
  pod-security.kubernetes.io/warn=restricted --overwrite

kubectl create namespace p12-02-dra-driver && kubectl label namespace p12-02-dra-driver \
  pod-security.kubernetes.io/enforce=privileged \
  pod-security.kubernetes.io/audit=restricted \
  pod-security.kubernetes.io/warn=restricted --overwrite
```

<!-- gate: output -->
```
namespace/p12-02-dra created
namespace/p12-02-dra labeled
```

<!-- gate: output -->
```
namespace/p12-02-dra-driver created
namespace/p12-02-dra-driver labeled
```

Before the install, the lab asked the API server to dry-run the driver's
DaemonSet in the restricted namespace. The server accepts the object and
reports what restricted would refuse:

```sh
helm template dra-example-driver "$CHART@$CHART_DIGEST" -n "$NS" \
  --set image.tag="$DRIVER_IMAGE_TAG" --show-only templates/kubeletplugin.yaml |
  kubectl apply --dry-run=server -n "$NS" -f -
```

<!-- gate: output -->
```
Pulled: registry.k8s.io/dra-example-driver/charts/dra-example-driver@sha256:5f91e55ba97d985b12567c5cba90b15da8f23f507ac11f2ae20f75cd90d7f417
Digest: sha256:5f91e55ba97d985b12567c5cba90b15da8f23f507ac11f2ae20f75cd90d7f417
# ...
daemonset.apps/dra-example-driver-kubeletplugin created (server dry run)
```

The `Warning` line between them lists six reasons. Two of them are the ones
that matter here: `privileged (container "plugin" must not set
securityContext.privileged=true)`, and `restricted volume types (volumes
"plugins-registry", "plugins", "cdi" use restricted volume type "hostPath")`.
The line also asks for `allowPrivilegeEscalation`, dropped capabilities,
`runAsNonRoot` and a `RuntimeDefault` seccomp profile, which the Warning says
the plugin does not set.

The install goes into the driver namespace, with the chart pinned by digest
and the image tag set. The `deviceClass.extendedResourceName` value is used in
step 6g.

```sh
helm install dra-example-driver "$CHART@$CHART_DIGEST" -n "$NS_DRIVER" \
  --set image.tag="$DRIVER_IMAGE_TAG" \
  --set deviceClass.extendedResourceName=example.com/gpu \
  --wait --timeout 240s 2>&1 | grep -E '^(Digest|NAME|NAMESPACE|STATUS|REVISION)'
helm list -n "$NS_DRIVER" -o json | jq -r '.[] | "release \(.name) chart \(.chart) app \(.app_version) status \(.status)"'
kubectl get daemonset,pods -n "$NS_DRIVER" -o wide --no-headers | awk '{print $1, $2, $3, $4}'
kubectl get pods -n "$NS_DRIVER" -o jsonpath='{range .items[*].status.containerStatuses[*]}{.image}{"\n"}{.imageID}{"\n"}{end}'
kubectl get daemonset dra-example-driver-kubeletplugin -n "$NS_DRIVER" -o json |
  jq -r '.spec.template.spec | "privileged: \(.containers[0].securityContext.privileged)", "hostPath volumes: \([.volumes[].hostPath.path] | join(" "))"'
```

<!-- gate: output -->
```
Digest: sha256:5f91e55ba97d985b12567c5cba90b15da8f23f507ac11f2ae20f75cd90d7f417
NAME: dra-example-driver
NAMESPACE: p12-02-dra-driver
STATUS: deployed
REVISION: 1
```

<!-- gate: output -->
```
release dra-example-driver chart dra-example-driver-0.5.0 app v0.5.0 status deployed
```

<!-- gate: output -->
```
daemonset.apps/dra-example-driver-kubeletplugin 1 1 1
pod/dra-example-driver-kubeletplugin-snbmf 1/1 Running 0
```

<!-- gate: output -->
```
sha256:0281ac865b2499c970b813a22aa3eb173610e31c3a17603d47ed17ab1d3ed9bf
registry.k8s.io/dra-example-driver/dra-example-driver@sha256:c1488eb51e086bd6b885a667c7d059382844e54e5917a71bcf734c04edfbb62f
```

<!-- gate: output -->
```
privileged: true
hostPath volumes: /var/lib/kubelet/plugins_registry /var/lib/kubelet/plugins /var/run/cdi
```

The first line of the image check is the image's config ID, and the second is
the digest the kubelet pulled. It equals the index digest pinned in 6a. The
kubelet plugin is privileged, and it mounts three host paths: the
kubelet's plugin registry directory, the kubelet's plugins directory, and
`/var/run/cdi`, where the runtime finds the CDI specs that describe a device.
The workloads need none of that. A workload asks for a device with a claim
reference, and the driver's CDI spec gives the container the device and its
environment at start. No workload needs a host path or privilege.

The chart exposes the plugin container's security context as
`kubeletPlugin.containers.plugin.securityContext`, and its default in this
release is `privileged: true`. The lab did not test the plugin with
`privileged: false`, so it cannot say whether the container needs the flag or
only inherits the chart's default. The namespace needs the `privileged` label
either way, because the baseline level also forbids the `hostPath` volumes.

The namespace is a registered exception in
`security/namespace-exceptions.yaml`, the same file that holds the GPU
Operator's exception. The entry gives the reason above, cites the chart's
values, and expires within twelve months. Its audit and warn modes stay at
`restricted`. The workload namespace, `p12-02-dra`, is
`restricted` in all three modes, and no workload runs in the driver namespace.

#### 6c. The ResourceSlices the driver publishes

The driver publishes its devices as `ResourceSlice` objects. The commands
below read them, and the driver's own `DeviceClass`.

```sh
kubectl get resourceslices
kubectl get resourceslices -o json | jq -r '.items[] | "driver \(.spec.driver) node \(.spec.nodeName) pool \(.spec.pool.name) devices \(.spec.devices | length)"'
kubectl get resourceslices -o json | jq '.items[0].spec.devices[0]'
kubectl get resourceslices -o json | jq -r '.items[].spec.devices[] | [.name, .attributes.model.string, .attributes.driverVersion.version, .capacity.memory.value] | @tsv'
kubectl get deviceclass
kubectl get deviceclass "$DRIVER" -o jsonpath='{.spec.selectors[0].cel.expression}{"\n"}{.spec.extendedResourceName}{"\n"}'
```

<!-- gate: output -->
```
NAME                                                      NODE                          DRIVER            POOL                          AGE
00000-gpu.example.com-lab-12-02-dra-control-plane-h8dxt   lab-12-02-dra-control-plane   gpu.example.com   lab-12-02-dra-control-plane   1s
```

<!-- gate: output -->
```
driver gpu.example.com node lab-12-02-dra-control-plane pool lab-12-02-dra-control-plane devices 8
```

<!-- gate: output -->
```
{
  "allowMultipleAllocations": false,
  "attributes": {
    "driverVersion": {
      "version": "1.0.0"
    },
    "index": {
      "int": 0
    },
    "model": {
      "string": "LATEST-GPU-MODEL"
    },
    "uuid": {
      "string": "gpu-8e7c29cc-5664-05c1-94e5-992ac12379fe"
    }
  },
  "capacity": {
    "compute": {
      "value": "100"
    },
    "memory": {
      "value": "80Gi"
    }
  },
  "name": "gpu-0"
}
```

<!-- gate: output -->
```
gpu-0   LATEST-GPU-MODEL    1.0.0   80Gi
gpu-1   LATEST-GPU-MODEL    1.0.0   80Gi
gpu-2   LATEST-GPU-MODEL    1.0.0   80Gi
gpu-3   LATEST-GPU-MODEL    1.0.0   80Gi
gpu-4   LATEST-GPU-MODEL    1.0.0   80Gi
gpu-5   LATEST-GPU-MODEL    1.0.0   80Gi
gpu-6   LATEST-GPU-MODEL    1.0.0   80Gi
gpu-7   LATEST-GPU-MODEL    1.0.0   80Gi
```

<!-- gate: output -->
```
NAME              AGE
gpu.example.com   8s
```

<!-- gate: output -->
```
device.driver == 'gpu.example.com'
example.com/gpu
```

One node gives one slice, and the pool is named after the node. The slice
lists the eight devices `gpu-0` to `gpu-7`. Each device has typed attributes,
here a string `model`, an integer `index`, a `version` for `driverVersion` and
a `uuid`, and a capacity of `memory` 80Gi and `compute` 100. The device plugin
reports one integer for the same hardware. A slice reports what each device
is, and a claim can select on that.

The driver's `DeviceClass` is named `gpu.example.com`. Its selector matches
the driver, and its `extendedResourceName` is `example.com/gpu`, which the
chart sets from the value given in step 6b. Step 6g uses that name.

#### 6d. A DeviceClass with a CEL selector, a claim template and one device

A `DeviceClass` holds CEL selectors that the API server compiles when the
object is applied. The class below matches the driver, the model, and a memory
of at least 64Gi. Save it as `class.yaml`:

```yaml
apiVersion: resource.k8s.io/v1
kind: DeviceClass
metadata:
  name: p12-02-large-gpu
spec:
  selectors:
    - cel:
        expression: |-
          device.driver == 'gpu.example.com' &&
          device.attributes['gpu.example.com'].model == 'LATEST-GPU-MODEL' &&
          device.capacity['gpu.example.com'].memory.compareTo(quantity('64Gi')) >= 0
```

First a deliberate mistake. The lab made a copy with the first clause spelled
`device.drivr` and asked the server for a dry run. The server refused it at
apply time, before any Pod existed:

```sh
sed "s/device.driver ==/device.drivr ==/" class.yaml > class-bad.yaml
kubectl apply --dry-run=server -f class-bad.yaml
```

<!-- gate: output -->
```
# ...
 | device.drivr == 'gpu.example.com' &&
 | ......^
```

The refusal's first line, which the block above leaves out, ends with
`compilation failed: ERROR: <input>:1:7: undefined field 'drivr'`. That is
the line that names the mistake, and the two lines above show where it is. A
typo in a selector never reaches the scheduler.

The workload namespace gets two objects before any Pod does: a
ServiceAccount of its own, `dra-lab`, with no token mounted, and a default-deny
`NetworkPolicy`. The Pods use no network, so the policy costs them nothing.
The driver's namespace has no `NetworkPolicy`. The kubelet plugin talks to the
API server, it would need explicit allow rules, and the lab did not test it
under a deny. Save the two as `workload-ns.yaml`:

```yaml
apiVersion: v1
kind: ServiceAccount
metadata:
  name: dra-lab
  namespace: p12-02-dra
automountServiceAccountToken: false
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny
  namespace: p12-02-dra
spec:
  podSelector: {}
  policyTypes:
    - Ingress
    - Egress
```

The claim template asks for one device of the class. Save it as
`template.yaml`. The `spec.spec` nesting is deliberate: the outer `spec` is the
template's, and the inner one is the `ResourceClaim` it creates for each Pod:

```yaml
apiVersion: resource.k8s.io/v1
kind: ResourceClaimTemplate
metadata:
  name: one-gpu
  namespace: p12-02-dra
spec:
  spec:
    devices:
      requests:
        - name: gpu
          exactly:
            deviceClassName: p12-02-large-gpu
```

The Pod carries the baseline in full. Two fields are new. `spec.resourceClaims`
declares a claim for the Pod and says where it comes from, here the template.
`resources.claims` in the container lists which of the Pod's claims that
container gets. The Pod sets its own UID, 65532, as step 2 does, and runs as
the `dra-lab` ServiceAccount, not as `default`. Save the Pod as `pod.yaml`:

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: gpu-pod
  namespace: p12-02-dra
spec:
  serviceAccountName: dra-lab
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 65532
    runAsGroup: 65532
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: app
      image: busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662 # busybox 1.36
      command: ["sh", "-c", "env | grep -E '^(GPU_|DRA_|KUBERNETES_NODE)' | sort; trap 'exit 0' TERM; sleep 3600 & wait"]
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
        claims:
          - name: gpu
      volumeMounts:
        - name: tmp
          mountPath: /tmp
  volumes:
    - name: tmp
      emptyDir: {}
  resourceClaims:
    - name: gpu
      resourceClaimTemplateName: one-gpu
```

Apply the three objects, then wait for the Pod and read the claim:

```sh
kubectl apply -f class.yaml
kubectl apply -f workload-ns.yaml
kubectl apply -f template.yaml
kubectl apply -f pod.yaml
kubectl wait pod/gpu-pod -n "$NS" --for=condition=Ready --timeout=120s
kubectl get pod gpu-pod -n "$NS"
kubectl get resourceclaim -n "$NS"
kubectl get resourceclaim -n "$NS" -o json | jq '.items[0] | {name: .metadata.name, ownedBy: (.metadata.ownerReferences[0] | .kind + "/" + .name), reservedFor: [.status.reservedFor[] | .resource + "/" + .name], allocated: [.status.allocation.devices.results[] | {request, driver, pool, device}]}'
kubectl get pod gpu-pod -n "$NS" -o jsonpath='{.status.resourceClaimStatuses}{"\n"}'
kubectl logs gpu-pod -n "$NS" -c app
```

<!-- gate: output -->
```
deviceclass.resource.k8s.io/p12-02-large-gpu created
```

<!-- gate: output -->
```
serviceaccount/dra-lab created
networkpolicy.networking.k8s.io/default-deny created
```

<!-- gate: output -->
```
resourceclaimtemplate.resource.k8s.io/one-gpu created
```

<!-- gate: output -->
```
pod/gpu-pod created
```

<!-- gate: output -->
```
pod/gpu-pod condition met
NAME      READY   STATUS    RESTARTS   AGE
gpu-pod   1/1     Running   0          2s
```

<!-- gate: output -->
```
NAME                STATE                AGE
gpu-pod-gpu-ft9th   allocated,reserved   2s
```

<!-- gate: output -->
```
{
  "name": "gpu-pod-gpu-ft9th",
  "ownedBy": "Pod/gpu-pod",
  "reservedFor": [
    "pods/gpu-pod"
  ],
  "allocated": [
    {
      "request": "gpu",
      "driver": "gpu.example.com",
      "pool": "lab-12-02-dra-control-plane",
      "device": "gpu-0"
    }
  ]
}
```

<!-- gate: output -->
```
[{"name":"gpu","resourceClaimName":"gpu-pod-gpu-ft9th"}]
```

<!-- gate: output -->
```
DRA_ADMIN_ACCESS=false
DRA_RESOURCE_DRIVER_NAME=gpu.example.com
GPU_DEVICE_0=gpu-0
GPU_DEVICE_0_SHARING_STRATEGY=TimeSlicing
GPU_DEVICE_0_TIMESLICE_INTERVAL=Default
GPU_DEVICE_GPU_0_RESOURCE_CLAIM=fce53320-1df4-43c8-af0f-54f4befc63d3
KUBERNETES_NODE_NAME=lab-12-02-dra-control-plane
```

The claim has `allocated,reserved` as its state. It is owned by `Pod/gpu-pod`,
so the garbage collector removes it with the Pod. Its `reservedFor` list names
`pods/gpu-pod`, and its allocation names the device `gpu-0` from the slice in
step 6c. The Pod's `resourceClaimStatuses` maps the claim name `gpu` to the
generated claim.

Three parties act on the claim. The scheduler allocates the device, and the
failed scheduling event in step 6f comes from the same scheduler. The driver's
kubelet plugin prepares the device on the node and writes the CDI spec. The
runtime applies that spec when it starts the container, and the container sees
the environment above. A real driver would also hand over device nodes and
driver libraries. The example driver has none, so the environment variables
are its stand-in.

#### 6e. Two containers share one claim

A second Pod, `shared-pod`, has two containers, `first` and `second`. Both
list the same claim, `gpu`, in `resources.claims`, and the Pod declares that
claim once in `spec.resourceClaims`. It differs from `gpu-pod` in two places:
the second container, and the second `resources.claims` entry that names the
same claim. Save it as `shared.yaml`:

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: shared-pod
  namespace: p12-02-dra
spec:
  serviceAccountName: dra-lab
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 65532
    runAsGroup: 65532
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: first
      image: busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662 # busybox 1.36
      command: ["sh", "-c", "env | grep -E '^(GPU_|DRA_|KUBERNETES_NODE)' | sort; trap 'exit 0' TERM; sleep 3600 & wait"]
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
        claims:
          - name: gpu
      volumeMounts:
        - name: tmp
          mountPath: /tmp
    - name: second
      image: busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662 # busybox 1.36
      command: ["sh", "-c", "env | grep -E '^(GPU_|DRA_|KUBERNETES_NODE)' | sort; trap 'exit 0' TERM; sleep 3600 & wait"]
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
        claims:
          - name: gpu
      volumeMounts:
        - name: tmp
          mountPath: /tmp
  volumes:
    - name: tmp
      emptyDir: {}
  resourceClaims:
    - name: gpu
      resourceClaimTemplateName: one-gpu
```

The commands below apply it and compare what the two containers see:

```sh
kubectl apply -f shared.yaml
kubectl wait pod/shared-pod -n "$NS" --for=condition=Ready --timeout=120s
kubectl get resourceclaim -n "$NS" -o json | jq -r '.items[] | "\(.metadata.name)  pod \(.metadata.ownerReferences[0].name)  device \(.status.allocation.devices.results[0].device)  consumers \(.status.reservedFor | length)"'
for c in first second; do echo "-- container $c"; kubectl logs shared-pod -n "$NS" -c "$c"; done
diff <(kubectl logs shared-pod -n "$NS" -c first) <(kubectl logs shared-pod -n "$NS" -c second) && echo "both containers see the same device"
```

<!-- gate: output -->
```
pod/shared-pod created
pod/shared-pod condition met
```

<!-- gate: output -->
```
gpu-pod-gpu-ft9th  pod gpu-pod  device gpu-0  consumers 1
shared-pod-gpu-mmq6z  pod shared-pod  device gpu-1  consumers 1
```

<!-- gate: output -->
```
-- container first
DRA_ADMIN_ACCESS=false
DRA_RESOURCE_DRIVER_NAME=gpu.example.com
GPU_DEVICE_1=gpu-1
GPU_DEVICE_1_SHARING_STRATEGY=TimeSlicing
GPU_DEVICE_1_TIMESLICE_INTERVAL=Default
GPU_DEVICE_GPU_1_RESOURCE_CLAIM=f68ad488-6d14-492d-a131-f24eccff9859
KUBERNETES_NODE_NAME=lab-12-02-dra-control-plane
-- container second
DRA_ADMIN_ACCESS=false
DRA_RESOURCE_DRIVER_NAME=gpu.example.com
GPU_DEVICE_1=gpu-1
GPU_DEVICE_1_SHARING_STRATEGY=TimeSlicing
GPU_DEVICE_1_TIMESLICE_INTERVAL=Default
GPU_DEVICE_GPU_1_RESOURCE_CLAIM=f68ad488-6d14-492d-a131-f24eccff9859
KUBERNETES_NODE_NAME=lab-12-02-dra-control-plane
```

<!-- gate: output -->
```
both containers see the same device
```

The table lists one claim for each Pod, and each came from the same template,
so the two Pods got different devices, `gpu-0` and `gpu-1`. Both containers of
`shared-pod` got `GPU_DEVICE_1=gpu-1` and the same claim ID, so they share one
claim and one device. The claim lists one consumer, the Pod, which is the
reservation count. Sharing inside one Pod works because both containers name
the claim. The DRA page says the same resource can be shared "with multiple
containers or Pods by referencing the corresponding resource claim". Sharing
across Pods is cited from that page and was not run here. The device-plugin
docs say the opposite for their resources: "Devices cannot be shared between
containers" ([device
plugins](https://kubernetes.io/docs/concepts/extend-kubernetes/compute-storage-net/device-plugins/)).

#### 6f. A claim that cannot be allocated stays pending

A claim can stay unallocated for two different reasons, and the scheduler
words both the same way. This step runs both. In the first, no device matches
the claim's selectors. The next template asks for a device with at least 100Gi
of memory, on top of the class's own clauses. The slices in step 6c show 80Gi
on every device, so no device can match. Save the template as
`impossible.yaml`:

```yaml
apiVersion: resource.k8s.io/v1
kind: ResourceClaimTemplate
metadata:
  name: huge-gpu
  namespace: p12-02-dra
spec:
  spec:
    devices:
      requests:
        - name: gpu
          exactly:
            deviceClassName: p12-02-large-gpu
            selectors:
              - cel:
                  expression: device.capacity['gpu.example.com'].memory.compareTo(quantity('100Gi')) >= 0
```

The Pod that asks for it, `huge-pod`, is the Pod of step 6d with another name
and another template. It differs from `gpu-pod` only in `metadata.name` and in
`resourceClaimTemplateName`. Save it as `huge.yaml`:

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: huge-pod
  namespace: p12-02-dra
spec:
  serviceAccountName: dra-lab
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 65532
    runAsGroup: 65532
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: app
      image: busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662 # busybox 1.36
      command: ["sh", "-c", "env | grep -E '^(GPU_|DRA_|KUBERNETES_NODE)' | sort; trap 'exit 0' TERM; sleep 3600 & wait"]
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
        claims:
          - name: gpu
      volumeMounts:
        - name: tmp
          mountPath: /tmp
  volumes:
    - name: tmp
      emptyDir: {}
  resourceClaims:
    - name: gpu
      resourceClaimTemplateName: huge-gpu
```

Apply both, and read what the scheduler says. The event can take a few
seconds to appear, so the lab waited for it before it printed it:

```sh
kubectl apply -f impossible.yaml -f huge.yaml
kubectl wait pod/huge-pod -n "$NS" --for=condition=PodScheduled=False --timeout=120s
kubectl get pod huge-pod -n "$NS"
kubectl get resourceclaim -n "$NS"
kubectl get events -n "$NS" --field-selector involvedObject.name=huge-pod,reason=FailedScheduling -o custom-columns='REASON:.reason,MESSAGE:.message'
kubectl get resourceclaim -n "$NS" -o json | jq -r '.items[] | select(.metadata.ownerReferences[0].name == "huge-pod") | "claim \(.metadata.name): allocation \(.status.allocation // "none")"'
kubectl delete pod huge-pod -n "$NS" --wait=true
kubectl get resourceclaim -n "$NS" --no-headers | awk '{print $1, $2}'
```

<!-- gate: output -->
```
resourceclaimtemplate.resource.k8s.io/huge-gpu created
pod/huge-pod created
```

<!-- gate: output -->
```
pod/huge-pod condition met
NAME       READY   STATUS    RESTARTS   AGE
huge-pod   0/1     Pending   0          1s
```

<!-- gate: output -->
```
NAME                   STATE                AGE
gpu-pod-gpu-ft9th      allocated,reserved   5s
huge-pod-gpu-25l9w     pending              1s
shared-pod-gpu-mmq6z   allocated,reserved   3s
```

<!-- gate: output -->
```
REASON             MESSAGE
FailedScheduling   0/1 nodes are available: 1 cannot allocate all claims. preemption: 0/1 nodes are available: 1 Preemption is not helpful for scheduling.
```

<!-- gate: output -->
```
claim huge-pod-gpu-25l9w: allocation none
```

<!-- gate: output -->
```
pod "huge-pod" deleted from p12-02-dra namespace
```

<!-- gate: output -->
```
gpu-pod-gpu-ft9th allocated,reserved
shared-pod-gpu-mmq6z allocated,reserved
```

The Pod is `Pending` with `0/1`. The event names no selector. It says `1
cannot allocate all claims`, and the claim has `pending` as its state with no
allocation. That message is not specific to a selector mismatch. The scheduler's
DRA plugin in v1.37.0 returns it whenever its allocator returns fewer
results than there are claims to allocate
([`dynamicresources.go`](https://github.com/kubernetes/kubernetes/blob/v1.37.0/pkg/scheduler/framework/plugins/dynamicresources/dynamicresources.go)).
That happens when no device matches, and it also happens when matching devices
exist and other claims hold all of them. The second case is the one to expect
on a busy cluster, and the next part of this step shows it. Deleting `huge-pod`
released its claim and removed it, as the last block above shows.

##### Every device matches, and none is free

The lab now uses up the node's devices. Two claims hold `gpu-0` and `gpu-1`.
Two small helpers read the state. `held` lists the device each claim in the
namespace holds, and `free` lists the devices in the slices that no claim in any
namespace holds. The transcript prints the two function names, as it does for
the variables of 6a, so define them first:

```sh
held() { kubectl get resourceclaim -n "$NS" -o json | jq -r '.items[] | .metadata.name as $c | .status.allocation.devices.results[]? | "\(.device) held by \($c)"' | sort; }
free() { comm -23 <(kubectl get resourceslices -o json | jq -r '.items[].spec.devices[].name' | sort) <(kubectl get resourceclaim -A -o json | jq -r '.items[].status.allocation.devices.results[]?.device' | sort); }
held
echo "free:" $(free)
```

<!-- gate: output -->
```
gpu-0 held by gpu-pod-gpu-ft9th
gpu-1 held by shared-pod-gpu-mmq6z
free: gpu-2 gpu-3 gpu-4 gpu-5 gpu-6 gpu-7
```

Six devices are free. A template that asks for all six, with the class's own
selector and no other clause, takes them. Save it as `exhaust.yaml`. The Pod
that uses it, `hog-pod`, is `gpu-pod` again with the claim named `gpus` and
the template `rest-of-the-gpus`, and the lab saved it as `hog.yaml`. It has the
same fields as `huge.yaml`, so this chapter does not print it a third time:

```yaml
apiVersion: resource.k8s.io/v1
kind: ResourceClaimTemplate
metadata:
  name: rest-of-the-gpus
  namespace: p12-02-dra
spec:
  spec:
    devices:
      requests:
        - name: gpus
          exactly:
            deviceClassName: p12-02-large-gpu
            count: 6
```

```sh
kubectl apply -f exhaust.yaml -f hog.yaml
kubectl wait pod/hog-pod -n "$NS" --for=condition=Ready --timeout=120s
held
echo "free:" $(free)
```

<!-- gate: output -->
```
resourceclaimtemplate.resource.k8s.io/rest-of-the-gpus created
pod/hog-pod created
pod/hog-pod condition met
```

<!-- gate: output -->
```
gpu-0 held by gpu-pod-gpu-ft9th
gpu-1 held by shared-pod-gpu-mmq6z
gpu-2 held by hog-pod-gpus-8d54x
gpu-3 held by hog-pod-gpus-8d54x
gpu-4 held by hog-pod-gpus-8d54x
gpu-5 held by hog-pod-gpus-8d54x
gpu-6 held by hog-pod-gpus-8d54x
gpu-7 held by hog-pod-gpus-8d54x
free:
```

All eight devices are held, and `hog-pod` got six of them through the same
class that the first Pod used, so the class's selector matches them. Now ask
for one more device with the template of step 6d. The lab saved this Pod as
`late.yaml`. It is `gpu-pod` with another name, and it uses `one-gpu`:

```sh
kubectl apply -f late.yaml
kubectl wait pod/late-pod -n "$NS" --for=condition=PodScheduled=False --timeout=120s
kubectl get pod late-pod -n "$NS"
kubectl get events -n "$NS" --field-selector involvedObject.name=late-pod,reason=FailedScheduling -o custom-columns='REASON:.reason,MESSAGE:.message'
kubectl get resourceclaim -n "$NS" -o json | jq -r '.items[] | select(.metadata.ownerReferences[0].name == "late-pod") | "claim \(.metadata.name): allocation \(.status.allocation // "none")"'
```

<!-- gate: output -->
```
pod/late-pod created
pod/late-pod condition met
NAME       READY   STATUS    RESTARTS   AGE
late-pod   0/1     Pending   0          1s
```

<!-- gate: output -->
```
REASON             MESSAGE
FailedScheduling   0/1 nodes are available: 1 cannot allocate all claims. preemption: 0/1 nodes are available: 1 Preemption is not helpful for scheduling.
claim late-pod-gpu-jsftn: allocation none
```

The event is the same as the one for `huge-pod`, word for word, and the claim
is `pending` with no allocation again. Nothing in the event tells the two
causes apart. The difference shows only when you read the claim against the
slices and against the other claims. Here the selectors are the class's own,
the slices list eight devices, and the `held` output above accounts for all of
them. The fix is to free a device. Delete `hog-pod` and the scheduler allocates
the waiting claim:

```sh
kubectl delete pod hog-pod -n "$NS" --wait=true
kubectl wait pod/late-pod -n "$NS" --for=condition=Ready --timeout=120s
kubectl get resourceclaim -n "$NS" -o json | jq -r '.items[] | select(.metadata.ownerReferences[0].name == "late-pod") | "claim \(.metadata.name): device \(.status.allocation.devices.results[0].device)"'
kubectl delete pod late-pod -n "$NS" --wait=true
kubectl get resourceclaim -n "$NS" --no-headers | awk '{print $1, $2}'
```

<!-- gate: output -->
```
pod "hog-pod" deleted from p12-02-dra namespace
pod/late-pod condition met
claim late-pod-gpu-jsftn: device gpu-2
```

<!-- gate: output -->
```
pod "late-pod" deleted from p12-02-dra namespace
gpu-pod-gpu-ft9th allocated,reserved
shared-pod-gpu-mmq6z allocated,reserved
```

The waiting Pod took `gpu-2`, one of the six devices that `hog-pod` released.
That is the test that separates the two causes: a claim that never matched
stays `pending` after devices are freed, and a claim that only lacked a free
device gets one.

To find the cause of a `pending` claim, read these in order:

1. The Pod's event. It says that a claim could not be allocated, and it does
   not say why.
2. The claim's state. `pending` with an empty allocation means that no free
   device matched. It does not say whether a device matched and was taken, or
   whether none matched at all.
3. The devices other claims hold, against the slices. List each claim's
   `.status.allocation.devices.results` with `kubectl get resourceclaim -A -o
   json | jq`, as `held` and `free` do above. If every device in the slices is
   held, the claim is waiting for a free device, and the fix is to release one
   or to add capacity.
4. The claim's selectors, read against the slices. `kubectl get resourceslices
   -o json` gives each device's capacity and attributes, and the first claim of
   this step wanted 100Gi where every device has 80Gi. If a free device exists
   and nothing matches, the selector is the cause. The fix is below, in
   "Correct the template and recreate the Pod".
5. The driver's Pod and the `DeviceClass` selector. If the driver Pod is not
   running, it cannot publish slices. A class selector that is too strict
   matches nothing.

The DRA page also says the scheduler does not preempt DRA users. A
higher-priority Pod that needs a device "will remain in a pending state until
the device becomes available". The lab's preemption message agrees:
`Preemption is not helpful for scheduling`. The high-priority case was not run
here, and the quote is the page's.

##### Correct the template and recreate the Pod

This fixes the first cause, a selector that matches nothing. It was recorded
separately, as steps 6i to 6k, on a fresh cluster on a GitHub runner. That node
is named `bookstore-control-plane`, and these captured lines keep that name.
That cluster had no `gpu-pod` or `shared-pod`, so its claim lists show one
claim. If you continue in place, your state differs. Step 6f deleted
`huge-pod`, so apply the same two files again:

```bash
kubectl apply -f impossible.yaml -f huge.yaml
kubectl wait pod/huge-pod -n "$NS" --for=condition=PodScheduled=False --timeout=120s
kubectl get pod huge-pod -n "$NS"
```

<!-- gate: output -->
```
resourceclaimtemplate.resource.k8s.io/huge-gpu created
pod/huge-pod created
pod/huge-pod condition met
NAME       READY   STATUS    RESTARTS   AGE
huge-pod   0/1     Pending   0          1s
```

In place, the template already exists, so expect `unchanged` for it and not
`created`. Your claim lists also show the claims of `gpu-pod` and
`shared-pod`. Those two have no selector of their own, so the command below
prints `null` for them. They hold `gpu-0` and `gpu-1`, so your new Pod gets a
free device with another name than the recording's `gpu-0`.

A claim is made from the template when the Pod is created, and it is not
updated after that
([`ResourceClaimTemplate`](https://kubernetes.io/docs/reference/kubernetes-api/resource/resource-claim-template-v1/)).
The fix is therefore a corrected template and a new Pod. Read the claim first,
to see what it asks for and what the slices offer:

```bash
kubectl get resourceclaim -n "$NS" -o json | jq -r '.items[] | "claim \(.metadata.name) asks: \(.spec.devices.requests[0].exactly.selectors[0].cel.expression)"'
kubectl get resourceslices -o json | jq -r '.items[].spec.devices[].capacity.memory.value' | sort | uniq -c
```

<!-- gate: output -->
```
claim huge-pod-gpu-mxf7b asks: device.capacity['gpu.example.com'].memory.compareTo(quantity('100Gi')) >= 0
      8 80Gi
```

The claim asks for 100Gi, and eight devices have 80Gi each. The corrected
template is `impossible.yaml` with `quantity('80Gi')`. Save it as `fixed.yaml`:

```yaml
apiVersion: resource.k8s.io/v1
kind: ResourceClaimTemplate
metadata:
  name: huge-gpu
  namespace: p12-02-dra
spec:
  spec:
    devices:
      requests:
        - name: gpu
          exactly:
            deviceClassName: p12-02-large-gpu
            selectors:
              - cel:
                  expression: device.capacity['gpu.example.com'].memory.compareTo(quantity('80Gi')) >= 0
```

The next two commands are meant to fail. The lab tried to edit the template
and then the Pod in place, and the API refused both. The template first:

```bash
kubectl apply -f fixed.yaml
```

<!-- gate: output -->
```
The ResourceClaimTemplate "huge-gpu" is invalid: spec: Invalid value: {"Spec":{"Devices":{"Requests":[{"Name":"gpu","Exactly":{"DeviceClassName":"p12-02-large-gpu","Selectors":[{"CEL":{"Expression":"device.capacity['gpu.example.com'].memory.compareTo(quantity('80Gi')) \u003e= 0"}}],"AllocationMode":"ExactCount","Count":1,"AdminAccess":null,"Tolerations":null,"Capacity":null,"DerivedAttributes":null},"FirstAvailable":null}],"Constraints":null,"Config":null}}}: field is immutable
```

Then the Pod, by patching the claim name in place:

```bash
kubectl patch pod huge-pod -n "$NS" --type=json -p='[{"op":"replace","path":"/spec/resourceClaims/0/resourceClaimTemplateName","value":"one-gpu"}]'
```

<!-- gate: output -->
```
The Pod "huge-pod" is invalid: spec: Forbidden: pod updates may not change fields other than `spec.containers[*].image`,`spec.initContainers[*].image`,`spec.activeDeadlineSeconds`,`spec.tolerations` (only additions to existing tolerations),`spec.terminationGracePeriodSeconds` (allow it to be set to 1 if it was previously negative)
```

The second message goes on with a diff of the Pod spec, which is not shown
here. A template's spec is immutable, and a Pod update may not change its
`resourceClaims`. The refusal lists what an ordinary update may change, such
as container images and added tolerations, and `resourceClaims` is not among
them. So delete the template and apply the corrected one, then recreate the
Pod. The lab did the first part and then checked the Pod and its claim. The
Pod was still `Pending` at 16s, and the claim still asked for 100Gi:

```bash
kubectl delete resourceclaimtemplate huge-gpu -n "$NS"
kubectl apply -f fixed.yaml
kubectl get pod huge-pod -n "$NS"
kubectl get resourceclaim -n "$NS" -o json | jq -r '.items[] | "claim \(.metadata.name) asks: \(.spec.devices.requests[0].exactly.selectors[0].cel.expression)"'
```

<!-- gate: output -->
```
resourceclaimtemplate.resource.k8s.io "huge-gpu" deleted from p12-02-dra namespace
resourceclaimtemplate.resource.k8s.io/huge-gpu created
```

<!-- gate: output -->
```
NAME       READY   STATUS    RESTARTS   AGE
huge-pod   0/1     Pending   0          16s
claim huge-pod-gpu-mxf7b asks: device.capacity['gpu.example.com'].memory.compareTo(quantity('100Gi')) >= 0
```

Now recreate the Pod. Deleting it also deletes its claim, because a claim made
from a template is bound to its Pod and removed when the Pod terminates
([DRA API
objects](https://kubernetes.io/docs/concepts/resource-management/dynamic-resource-allocation/dra-api/)).
The new Pod gets a new claim from the corrected template:

```bash
kubectl delete pod huge-pod -n "$NS" --wait=true
kubectl apply -f huge.yaml
kubectl wait pod/huge-pod -n "$NS" --for=condition=Ready --timeout=120s
kubectl get pod huge-pod -n "$NS"
kubectl get resourceclaim -n "$NS"
kubectl get resourceclaim -n "$NS" -o json | jq '.items[] | {name: .metadata.name, ownedBy: (.metadata.ownerReferences[0] | .kind + "/" + .name), reservedFor: [.status.reservedFor[] | .resource + "/" + .name], allocated: [.status.allocation.devices.results[] | {request, driver, pool, device}]}'
kubectl logs huge-pod -n "$NS"
```

<!-- gate: output -->
```
pod "huge-pod" deleted from p12-02-dra namespace
pod/huge-pod created
pod/huge-pod condition met
NAME       READY   STATUS    RESTARTS   AGE
huge-pod   1/1     Running   0          3s
```

<!-- gate: output -->
```
NAME                 STATE                AGE
huge-pod-gpu-d795q   allocated,reserved   3s
```

<!-- gate: output -->
```
{
  "name": "huge-pod-gpu-d795q",
  "ownedBy": "Pod/huge-pod",
  "reservedFor": [
    "pods/huge-pod"
  ],
  "allocated": [
    {
      "request": "gpu",
      "driver": "gpu.example.com",
      "pool": "bookstore-control-plane",
      "device": "gpu-0"
    }
  ]
}
```

<!-- gate: output -->
```
DRA_ADMIN_ACCESS=false
DRA_RESOURCE_DRIVER_NAME=gpu.example.com
GPU_DEVICE_0=gpu-0
GPU_DEVICE_0_SHARING_STRATEGY=TimeSlicing
GPU_DEVICE_0_TIMESLICE_INTERVAL=Default
GPU_DEVICE_GPU_0_RESOURCE_CLAIM=4846a379-a87b-4e0f-afb7-5421297ab914
KUBERNETES_NODE_NAME=bookstore-control-plane
```

A ResourceClaim that you write by hand is immutable in the same way. The
v1.37.0 validation rejects a change to its spec, so delete the claim and
create it again. That was cited, not run.

Delete the Pod before step 6g, so that `huge-pod` does not hold a device in
that step. The recording went straight to the teardown instead:

```bash
kubectl delete pod huge-pod -n "$NS" --wait=true
```

#### 6g. The same device through an extended resource name

The node does not advertise the device through an extended resource name. Its
allocatable keys show only the core resources:

```sh
kubectl get nodes -o json | jq -c '.items[0].status.allocatable | keys'
```

<!-- gate: output -->
```
["cpu","ephemeral-storage","hugepages-1Gi","hugepages-2Mi","memory","pods"]
```

The Pod below asks for `example.com/gpu: "1"` in its limits. It names no claim
and no template, and it is the only object it needs. Save it as
`extended.yaml`:

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: extended-pod
  namespace: p12-02-dra
spec:
  serviceAccountName: dra-lab
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 65532
    runAsGroup: 65532
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: app
      image: busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662 # busybox 1.36
      command: ["sh", "-c", "env | grep -E '^(GPU_|DRA_)' | sort; trap 'exit 0' TERM; sleep 3600 & wait"]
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
          example.com/gpu: "1"
      volumeMounts:
        - name: tmp
          mountPath: /tmp
  volumes:
    - name: tmp
      emptyDir: {}
```

```sh
kubectl apply -f extended.yaml
kubectl wait pod/extended-pod -n "$NS" --for=condition=Ready --timeout=120s
kubectl get resourceclaim -n "$NS" -o json | jq -r '.items[] | select(.metadata.ownerReferences[0].name == "extended-pod") | "claim for extended-pod: class \(.spec.devices.requests[0].exactly.deviceClassName) count \(.spec.devices.requests[0].exactly.count) device \(.status.allocation.devices.results[0].device)"'
kubectl get pod extended-pod -n "$NS" -o json | jq -c '.status.extendedResourceClaimStatus'
kubectl logs extended-pod -n "$NS"
```

<!-- gate: output -->
```
pod/extended-pod created
pod/extended-pod condition met
```

<!-- gate: output -->
```
claim for extended-pod: class gpu.example.com count 1 device gpu-2
```

<!-- gate: output -->
```
{"requestMappings":[{"containerName":"app","requestName":"container-0-request-1","resourceName":"example.com/gpu"}],"resourceClaimName":"extended-pod-extended-resources-4rgcg"}
```

<!-- gate: output -->
```
DRA_ADMIN_ACCESS=false
DRA_RESOURCE_DRIVER_NAME=gpu.example.com
GPU_DEVICE_2=gpu-2
GPU_DEVICE_2_SHARING_STRATEGY=TimeSlicing
GPU_DEVICE_2_TIMESLICE_INTERVAL=Default
GPU_DEVICE_GPU_2_RESOURCE_CLAIM=e238929a-6817-4355-91f9-0823df5fd16e
```

The Pod declared no claim, and a claim exists anyway. The DRA API page says
only that the scheduler "will then select the devices matching the class for
the extended resource requests", and it does not say which component creates
the claim. The lab shows the result. The Pod's `extendedResourceClaimStatus`
names a generated claim and maps the container's request to `example.com/gpu`.
The claim asks for one device of class `gpu.example.com`, and the device it got
is `gpu-2`. The container gets the same driver variables as the claim-based
Pod in 6d.

The link is the `extendedResourceName` on the `DeviceClass`, which step 6b set
on the chart. The Pod keeps a plain limit. The same mechanism could serve an
existing `nvidia.com/gpu: 1` limit if a `DeviceClass` named that resource, but
the lab tested only `example.com/gpu`, so that part is cited, not run. The
DRAExtendedResource feature is stable in 1.37 and on by default, and it needs
the gate on the API server, the scheduler, the controller manager and the
kubelet ([DRA API
objects](https://kubernetes.io/docs/concepts/resource-management/dynamic-resource-allocation/dra-api/)).
The lab does not test a cluster that runs the gate off. The same page also
describes the prefix `deviceclass.resource.kubernetes.io/` with a class name,
which asks for devices without a claim. That was cited, not run here.

#### 6h. Tear down what the lab created

```sh
kubectl delete namespace "$NS" --wait=true
helm uninstall dra-example-driver -n "$NS_DRIVER" --wait
kubectl delete namespace "$NS_DRIVER" --wait=true
kubectl delete deviceclass "$CLASS"
kubectl get resourceslices,deviceclass,resourceclaims -A
```

<!-- gate: output -->
```
namespace "p12-02-dra" deleted
```

<!-- gate: output -->
```
release "dra-example-driver" uninstalled
namespace "p12-02-dra-driver" deleted
deviceclass.resource.k8s.io "p12-02-large-gpu" deleted
```

<!-- gate: output -->
```
No resources found
```

The last command shows that no `ResourceSlice`, `DeviceClass` or
`ResourceClaim` is left on the cluster. The slices went with the driver, and
the claims with their Pods.

### Cited, not run (step 6 and the DRA comparison)

The lab did not run the items below. Each one names the source the chapter
relies on instead.

- **Sharing one claim between Pods.** The DRA page says that the same
  resource can be shared "with multiple containers or Pods by referencing the
  corresponding resource claim". Step 6e shares a claim between two
  containers of one Pod only. See the [DRA
  concepts](https://kubernetes.io/docs/concepts/scheduling-eviction/dynamic-resource-allocation/)
  page.
- **The `deviceclass.resource.kubernetes.io/` prefix**, which asks for devices
  of a class without a claim, and a cluster with the DRAExtendedResource gate
  switched off. See [DRA API
  objects](https://kubernetes.io/docs/concepts/resource-management/dynamic-resource-allocation/dra-api/).
- **An `nvidia.com/gpu` limit served by DRA.** The lab tested
  `example.com/gpu` with the example driver, and no NVIDIA driver ran.
- **A vendor driver, MIG, time-slicing as a setting, and real isolation.**
  The example driver only writes environment variables. The comparison below
  reads the [NVIDIA DRA driver
  docs](https://dra-driver-nvidia-gpu.sigs.k8s.io/docs/) and the [NVIDIA
  device plugin
  README](https://github.com/NVIDIA/k8s-device-plugin/blob/main/README.md).
- **RBAC around `DeviceClass` and `ResourceClaim`, and whether the GPU pool's
  taint and affinity fence stops a Pod that asks through a claim.** The lab
  created none of these controls.
- **Pod Security audit output for the driver namespace.** The labels are set
  and shown, and the lab captured no audit log.
- **Correcting a hand-made `ResourceClaim`.** Its spec is immutable in the
  v1.37.0
  [validation source](https://github.com/kubernetes/kubernetes/blob/v1.37.0/pkg/apis/resource/validation/validation.go).
- **A corrected template under a new name,** with a new Pod that points at it.
  The lab replaced the template under the same name.
  See the [`ResourceClaimTemplate`
  reference](https://kubernetes.io/docs/reference/kubernetes-api/resource/resource-claim-template-v1/).

## How it works under the hood

- **The device-plugin gRPC contract.** A device plugin is a Pod (DaemonSet) on
  each node that mounts the kubelet's device-plugin socket directory and
  implements the **DevicePlugin** gRPC service. It calls `Register` to claim a
  resource name (`nvidia.com/gpu`), then `ListAndWatch` streams the set of
  healthy device IDs to the kubelet; the kubelet sums them into
  `node.status.allocatable["nvidia.com/gpu"]`. When the scheduler binds a Pod
  that requested the resource, the kubelet calls the plugin's **`Allocate`**
  with the chosen device IDs; the plugin returns the env vars, device-node
  mounts, and any extra mounts to inject so the container can use that specific
  GPU. The kubelet enforces the count; the *scheduler* only does fit math on
  the advertised integer. This is why a node with no plugin (or a broken
  driver) shows `nvidia.com/gpu: <none>` and GPU Pods stay `Pending`: exactly
  the failure mode shown honestly in the hands-on.
- **Why `limits == requests` and no overcommit.** Extended resources have no
  notion of compressibility or burst. For an extended resource the API server
  accepts two forms: a limit alone, which Kubernetes copies into the request,
  or a request and a limit with equal values. A request with no limit is
  refused, so the GPU count is always explicit. A whole device is bound to
  the container; there is no kernel-level fair-share like CFS for CPU. So a
  Pod's GPU "QoS" is effectively always Guaranteed for that resource, and
  *Predictable Demands* ([Part 01 ch.03](../01-core-workloads/03-resources-and-qos.md))
  is not advice here, it is the only mode. **Sharing** (slicing/MPS/MIG) does
  not change this at the core API; it changes *what one advertised unit means*
  (a slice, an MPS context, a MIG instance) at the device-plugin layer.
- **What the GPU Operator actually reconciles.** It owns one cluster-scoped
  **`ClusterPolicy`** CR that describes the desired stack. Its controllers label
  each node that **NFD** marks as an NVIDIA PCI device with
  `nvidia.com/gpu.present=true`, which the operator's
  [state manager](https://github.com/NVIDIA/gpu-operator/blob/v26.7.2/controllers/state_manager.go)
  reads from NFD's `pci-10de` labels. On those nodes it deploys the driver (or
  checks a host driver), the NVIDIA container toolkit, the device plugin, the
  DCGM exporter, and **GFD**. GFD adds the `nvidia.com/gpu.product`, `count` and
  `memory` labels that describe the hardware. The `nodeAffinity` in this chapter
  matches the operator's `gpu.present` label, not a GFD label. The
  `ClusterPolicy` is a custom resource, so the chart installs its CRD before the
  policy exists.
- **Taint/affinity is the cost fence, mechanically.** The fence is a
  `NoSchedule` taint on the GPU pool, which you apply when you create the pool.
  From [Part 04 ch.02](../04-scheduling/02-affinity-taints-topology.md): the taint
  makes the scheduler's `TaintToleration` plugin **Filter out** GPU nodes for
  any Pod lacking the matching toleration, so the stateless Bookstore web Pods
  *cannot* land there. A GPU Pod adds the toleration (removes the fence) **and**
  a required nodeAffinity for the GPU label. The required term is also a filter:
  a node without the label is removed, so the Pod can only land on a GPU node. A
  *preferred* term would score GPU nodes up instead, which is attraction without
  a fence. The required form plus the toleration is the recipe from that
  chapter, now protecting real money.
- **Utilisation, mechanically, is just Part 06 ch.01.** DCGM exporter is a
  normal Prometheus target; `DCGM_FI_DEV_GPU_UTIL_RATIO` (a 0 to 1 ratio from
  dcgm-exporter 4.9.0, `DCGM_FI_DEV_GPU_UTIL` in percent before it) and friends
  flow through the *same* metrics pipeline you built in
  [Part 06 ch.01](../06-production-readiness/01-observability-metrics.md). The
  only ML-specific insight is *what to alert on*: a GPU that is **allocated but
  near-0% utilised** is the cost smell: it is the GPU equivalent of an
  over-provisioned request, and the lever for the
  [Part 06 ch.06](../06-production-readiness/06-capacity-and-cost.md) /
  [Part 10 ch.06](../10-cloud-and-managed-kubernetes/06-node-autoscaling-cost-multicloud.md)
  cost story. Scheduling efficiency (gang/quota) in ch.03 is the *other* half of
  keeping that number high.

### DRA against the device plugin, time-slicing and MIG (cited, not run)

The device plugin and DRA both let a Pod use a device on a node. They differ
in what the node reports to the scheduler, and in where the sharing choice
lives.

With a device plugin, the plugin registers over a local gRPC socket and
advertises a resource name, such as `nvidia.com/gpu`. The kubelet counts the
healthy devices and puts the count in `node.status.allocatable`. When the Pod
is bound, the kubelet calls the plugin's `Allocate`, which returns the
environment and mounts for the device the kubelet picked. The device plugin
documentation says, in two separate points, that "Extended resources are only
supported as integer resources and cannot be overcommitted" and that "Devices
cannot be shared between containers" ([device
plugins](https://kubernetes.io/docs/concepts/extend-kubernetes/compute-storage-net/device-plugins/)).
The scheduler sees a count, not a device.

With DRA, the driver publishes one or more `ResourceSlice` objects per pool,
each listing devices with typed attributes and capacity. A Pod asks through a
`ResourceClaim`, which names a `DeviceClass` and can carry CEL selectors over
those attributes. The scheduler allocates a device and records it in the
claim, as step 6d shows with `gpu-0`. The driver then prepares that device on
the node. Both paths end in the kubelet and the container runtime, but the
scheduler's view is different.

| | Device plugin | DRA |
|---|---|---|
| What the node advertises | A count of a named resource | A slice with each device, its attributes and its capacity |
| How a Pod asks | `limits: nvidia.com/gpu: N` | A claim or claim template that names a DeviceClass |
| Selection | By count only | CEL expressions over attributes and capacity |
| Sharing between containers | Not allowed for devices | Containers that name the same claim share the device |
| Where sharing is set | On the node, for example in time-slicing replicas | On the claim, through the driver's configuration |
| Topology and multi-device constraints | Not expressible, per the NVIDIA DRA docs | Left to the driver and the claim, not tested here |
| What the scheduler knows | An integer | The device's identity, recorded in the claim |
| Status | Stable since 1.26 | DRA stable since 1.35; DRAExtendedResource stable since 1.37 |

Sources for the table: the device plugin page and the DRA pages above, the
[NVIDIA DRA driver docs](https://dra-driver-nvidia-gpu.sigs.k8s.io/docs/) for
the topology statement, and the [DRA concepts
page](https://kubernetes.io/docs/concepts/scheduling-eviction/dynamic-resource-allocation/)
for the sharing rule. The device-plugin stable date is from the device-plugin
page.

**Time-slicing.** In the device plugin, time-slicing is a node-wide config.
The NVIDIA plugin's `sharing.timeSlicing.resources` setting takes a
`replicas` count. In the README's examples, with `replicas: 10`, "the plugin
simply creates 10 references to each GPU and indiscriminately hands them out to
anyone that asks for them", and "nothing special is done to isolate workloads".
The README states the isolation fact more sharply: the workloads share the
GPU's memory and "the same fault-domain", so "if one workload crashes, they all
do" ([NVIDIA k8s-device-plugin
README](https://github.com/NVIDIA/k8s-device-plugin/blob/main/README.md)). The
GPU Operator's sharing page adds that, unlike MIG, there is no memory or fault
isolation between the replicas ([GPU
sharing](https://docs.nvidia.com/datacenter/cloud-native/gpu-operator/latest/gpu-sharing.html)).
The README does not mention DRA. With DRA, the sharing moves onto the claim.
The NVIDIA DRA driver takes sharing settings from an opaque configuration
block on the claim, and its time-slicing needs the `TimeSlicingSettings`
feature gate ([GPU
allocation](https://dra-driver-nvidia-gpu.sigs.k8s.io/docs/concepts/gpu-allocation/)).
The example driver's `GPU_DEVICE_0_SHARING_STRATEGY=TimeSlicing` line in step
6d shows where such a setting would reach a container. It shows nothing more,
because the example driver only prints the value.

**MIG.** The device plugin has three MIG strategies: `none`, `single` and
`mixed`. With `mixed`, the plugin adds resources of the form
`nvidia.com/mig-<slice_count>g.<memory_size>gb` ([NVIDIA k8s-device-plugin
README](https://github.com/NVIDIA/k8s-device-plugin/blob/main/README.md)). The
NVIDIA DRA driver allocates MIG slices as well. Static MIG needs no feature
gate. Dynamic MIG, where the driver creates the slices on demand, needs the
`DynamicMIG` gate and builds on partitionable devices (KEP-4815) ([GPU
allocation](https://dra-driver-nvidia-gpu.sigs.k8s.io/docs/concepts/gpu-allocation/)).
The isolation comes from MIG itself, in hardware. DRA changes how a Pod asks
for a slice, and it does not change the isolation.

**A migration path.** The DRA API page says that "the same extended resource
can be provided by device plugin on some nodes, and DRA on other nodes in the
same cluster". A platform team can therefore move one node pool at a time to a
DRA driver that sets `extendedResourceName` on its class, and leave the
`nvidia.com/gpu` limits in the Pods as they are. The lab ran one node and one
driver, so it did not test a mixed cluster, and the page's sentence is the
only evidence ([DRA API
objects](https://kubernetes.io/docs/concepts/resource-management/dynamic-resource-allocation/dra-api/)).

**Where DRA does not replace the plugin yet.** The NVIDIA DRA driver's install
page says that GPU allocation is on only when `gpuResourcesEnabledOverride` is
set to true at install time, and the value is false by default. It also tells
users with the GPU Operator to follow the operator's install guide instead
([install](https://dra-driver-nvidia-gpu.sigs.k8s.io/docs/install/)). The
driver's README, on the main branch and at v0.5.1, the most recent release
read for this section (dated 2026-10-12), says that "some GPU allocation
features can be tried out, they are not yet officially supported" and that the
GPU kubelet plugin is disabled by default in the Helm chart
([README](https://github.com/kubernetes-sigs/dra-driver-nvidia-gpu/blob/v0.5.1/README.md)).
The README marks ComputeDomains, the multi-node NVLink part, as officially
supported. The docs site documents the GPU features and the install flag, and
its install page does not say "supported" or "experimental". So the two
sources say different things today, and the README is the stricter one. The
GPU Operator in step 1 still installs the device plugin. Do not move a
production pool until the README drops that sentence, and read the driver's
current docs and release notes first.

**Security.** A DRA driver's kubelet plugin needs the same kind of host access
as a device plugin. The example driver's plugin is privileged and mounts three
host paths (step 6b), so its namespace follows the same rule: registered,
labelled `privileged` for enforce, and holding nothing else. DRA adds objects
that need their own RBAC. Who may create a `DeviceClass` or a `ResourceClaim`
decides who can ask for a costly device, and that belongs to the RBAC work in
[Part 05 ch.01](../05-security/01-authn-authz-rbac.md). The lab did not test
that RBAC. It also did not test whether the taint and nodeAffinity fence in
this chapter stops a Pod that asks for a claim instead of a `nvidia.com/gpu`
limit. Check both before a DRA pool goes to production.

## Production notes

> **In production:** put GPU nodes in a **dedicated, tainted node pool** and
> add the matching toleration + nodeAffinity to *only* GPU workloads, the
> [Part 04 ch.02](../04-scheduling/02-affinity-taints-topology.md) recipe. Let
> the cluster autoscaler scale the pool on its own, down to **zero** when it is
> idle. A stray web Pod on a GPU host is pure waste, and an untainted GPU pool
> guarantees that waste.

> **In production: utilisation is the GPU cost metric.** Scrape DCGM into
> Prometheus ([Part 06 ch.01](../06-production-readiness/01-observability-metrics.md))
> and alert on **allocated-but-idle** GPUs ([12.24][c1224] has the rule).
> Choose sharing deliberately: MIG for isolated multi-tenant or inference work
> on big GPUs, time-slicing only for dev and bursty non-critical work (no
> memory or fault isolation), MPS for cooperating concurrent small kernels.
> "We bought GPUs running at 15%" is the dominant ML cost failure. Fix it with
> sharing and scheduling ([ch.03](03-batch-and-gang-scheduling.md)), not with
> more GPUs.

> **In production (managed clusters):** GPU node pools on managed Kubernetes
> use the same API, so the rules above carry over: a pinned operator, a tainted
> pool, restricted workload Pods, and DCGM scraped into Prometheus. Node-pool
> settings differ by provider, and this guide does not run them on a cloud, so
> read the provider's GPU node pool documentation for those. The Kubernetes
> surface (`nvidia.com/gpu`, taints, the operator) is the same as the local
> model ([Part 10](../10-cloud-and-managed-kubernetes/01-managed-kubernetes-model.md)).

## Quick Reference

```sh
# Install the GPU Operator: label its namespace privileged, then pinned Helm (GPU cluster)
kubectl create namespace gpu-operator
kubectl label namespace gpu-operator \
  pod-security.kubernetes.io/enforce=privileged \
  pod-security.kubernetes.io/audit=restricted \
  pod-security.kubernetes.io/warn=restricted --overwrite
GPU_OPERATOR_VERSION="v26.7.2"   # pin a tested release; bump deliberately
helm repo add nvidia https://helm.ngc.nvidia.com/nvidia && helm repo update
helm install gpu-operator nvidia/gpu-operator -n gpu-operator \
  --version "$GPU_OPERATOR_VERSION" --wait

# See GPUs the cluster knows about / inspect a GPU node
kubectl get nodes -o custom-columns=\
'NODE:.metadata.name,GPU:.status.allocatable.nvidia\.com/gpu'
kubectl describe node <GPU-NODE> | sed -n '/Allocatable/,/System Info/p'
kubectl get pods -n gpu-operator                       # the stack
kubectl get svc  -n gpu-operator -l app=nvidia-dcgm-exporter   # metrics target

# Validate the restricted GPU Job (no GPU needed to validate)
kubectl apply --dry-run=client  -f examples/bookstore/ml/gpu/recommender-train-gpu.yaml
kubectl apply --dry-run=server  -n bookstore-ml \
  -f examples/bookstore/ml/gpu/recommender-train-gpu.yaml      # PSA proof
```

Minimal `restricted`-compliant GPU Pod skeleton:

```yaml
spec:
  automountServiceAccountToken: false           # a ServiceAccount of its own
  serviceAccountName: <own-sa>                  # never default
  tolerations:                                  # PERMISSION past the GPU taint
    - { key: nvidia.com/gpu, operator: Exists, effect: NoSchedule }
  affinity:                                     # REQUIRED: GPU nodes only
    nodeAffinity:
      requiredDuringSchedulingIgnoredDuringExecution:
        nodeSelectorTerms:
          - matchExpressions:
              - { key: nvidia.com/gpu.present, operator: In, values: ["true"] }
  securityContext:                              # NOT exempt from restricted
    runAsNonRoot: true
    runAsUser: 65532                            # the image's UID, or one you chose
    seccompProfile: { type: RuntimeDefault }
  containers:
    - name: train
      image: <CUDA-OR-FRAMEWORK-IMAGE@sha256:...>   # pinned by digest
      resources:
        limits: { nvidia.com/gpu: 1, memory: 1Gi }  # devices: limit == request
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities: { drop: ["ALL"] }
      volumeMounts:
        - { name: tmp, mountPath: /tmp }
  volumes:
    - name: tmp
      emptyDir: {}
```

```sh
# DRA on kind, with fake GPUs (step 6). Variables are set in step 6a.
# The driver namespace is the one privileged namespace of the lab. Its
# registered exception is in security/namespace-exceptions.yaml. Workloads
# stay restricted.
kubectl create namespace p12-02-dra-driver && kubectl label namespace p12-02-dra-driver \
  pod-security.kubernetes.io/enforce=privileged \
  pod-security.kubernetes.io/audit=restricted \
  pod-security.kubernetes.io/warn=restricted --overwrite
helm install dra-example-driver "$CHART@$CHART_DIGEST" -n "$NS_DRIVER" \
  --set image.tag="$DRIVER_IMAGE_TAG" \
  --set deviceClass.extendedResourceName=example.com/gpu \
  --wait --timeout 240s 2>&1 | grep -E '^(Digest|NAME|NAMESPACE|STATUS|REVISION)'

# Read the slices, the classes and the claims
kubectl get resourceslices,deviceclass,resourceclaims -A
kubectl get resourceslices
kubectl get deviceclass
kubectl get resourceclaim -n "$NS" -o json | jq '.items[0] | {name: .metadata.name, ownedBy: (.metadata.ownerReferences[0] | .kind + "/" + .name), reservedFor: [.status.reservedFor[] | .resource + "/" + .name], allocated: [.status.allocation.devices.results[] | {request, driver, pool, device}]}'

# A Pending DRA Pod: the three commands, in order, then the two causes
kubectl get pod huge-pod -n "$NS"
kubectl get events -n "$NS" --field-selector involvedObject.name=huge-pod,reason=FailedScheduling -o custom-columns='REASON:.reason,MESSAGE:.message'
kubectl get resourceclaim -n "$NS" -o json | jq -r '.items[] | select(.metadata.ownerReferences[0].name == "huge-pod") | "claim \(.metadata.name): allocation \(.status.allocation // "none")"'
# Cause 1: nothing matches (selectors against the slices). Cause 2: nothing is free.
kubectl get resourceslices -o json | jq -r '.items[].spec.devices[] | [.name, .capacity.memory.value] | @tsv'
kubectl get resourceclaim -A -o json | jq -r '.items[] | .metadata.name as $c | .status.allocation.devices.results[]? | "\(.device) held by \($c)"' | sort
# Corrected template: read the claim, replace the template, recreate the Pod
kubectl get resourceclaim -n "$NS" -o json | jq -r '.items[] | "claim \(.metadata.name) asks: \(.spec.devices.requests[0].exactly.selectors[0].cel.expression)"'
kubectl delete resourceclaimtemplate huge-gpu -n "$NS" && kubectl apply -f fixed.yaml
kubectl delete pod huge-pod -n "$NS" --wait=true && kubectl apply -f huge.yaml
```

Checklist:

- [ ] The GPU stack is installed via **pinned Helm** into its own `gpu-operator`
      namespace, labelled `privileged` and registered as a Part 12 exception
- [ ] GPU nodes **tainted**; only GPU pods carry the toleration + nodeAffinity
- [ ] GPU requested as `limits: nvidia.com/gpu: N` (limit == request; no overcommit)
- [ ] GPU workloads are **restricted**-compliant with a pinned image; the root
      default is refused, not waived
- [ ] Sharing chosen deliberately: exclusive or MIG for tenants that do not
      trust each other; time-slicing only for trusted dev work
- [ ] A DRA driver's namespace is `privileged` and registered, and the Pods
      that claim a device stay `restricted`; a Pending claim is read against
      the slices' attributes and capacity and against the devices other
      claims already hold. A corrected template needs a recreated Pod
- [ ] DCGM → Prometheus; alert on allocated-but-idle GPUs (the cost lever; the
      rule is in [12.24][c1224])
- [ ] GPU-needing steps honestly marked; a CPU path exists (the recommender)

## Test your understanding

> Try each before opening the answer drawer. The act of trying is the exercise; the answer is the check.

1. **Why is `nvidia.com/gpu` declared under `limits` *and* `requests` with the same value, never just `requests`?**
    <details><summary>Show answer</summary>

    Extended resources (devices) can't be overcommitted: a Pod either has the GPU or doesn't. The kubelet's device-plugin manager exposes a finite count of GPUs per node; the scheduler treats them like an integer count, not fungible compute time. For `nvidia.com/gpu` the API server accepts a limit alone, which Kubernetes copies into the request, or a request and a limit with the same value, and it refuses a request with no limit. Setting `requests: 1, limits: 0` is invalid because a request cannot exceed its limit, and the device is exclusively bound for the Pod's lifetime, so there is no limit to enforce over time, only "the Pod owns this device or doesn't."

    </details>

2. **Your GPU node has 8 GPUs but only 4 Pods schedule on it, leaving 4 GPUs idle. DCGM shows 0% utilization on those 4. What's the diagnosis order?**
    <details><summary>Show answer</summary>

    (1) `kubectl describe node`: does the node advertise 8 `nvidia.com/gpu`? If less, the device plugin DaemonSet may be unhealthy on that node: check its logs. (2) Are 4 Pods *actually* requesting GPUs? If the workload requests `nvidia.com/gpu: 2` per Pod, 4 Pods consume 8 GPUs: fully utilized at the device level even though usage is 0%. (3) Pending Pods that *want* GPUs but didn't schedule: `kubectl get pods --field-selector=status.phase=Pending` then `describe` to see if taints/tolerations/affinity blocked them. (4) Is MIG enabled? Then the device count is 7×1g.5gb or similar, not 8 GPUs: the resource name is `nvidia.com/mig-1g.5gb`, not `nvidia.com/gpu`.

    </details>

3. **You enable time-slicing for the dev environment so multiple notebooks share one GPU. A user complains "my training run takes 4x as long." What's happening?**
    <details><summary>Show answer</summary>

    Time-slicing is exactly what it says: it multiplexes CUDA contexts onto one GPU via the NVIDIA driver, round-robining at the kernel level. If 4 workloads share, each gets ~25% of the GPU's compute time. A training run that takes 1 hour on a dedicated GPU takes ~4 hours sharing 4-way. Time-slicing trades throughput for cost. For dev/notebooks where utilization is bursty, that's a win. Sharing also removes isolation: the replicas have no memory or fault isolation, so one notebook that exhausts GPU memory or faults can take down the training run beside it. For production training, you want MIG (hardware isolation, partitioned GPU memory + compute slices) or dedicated GPUs. The user's complaint is the expected behavior, so surface it in dashboards so people understand.

    </details>

4. **A teammate runs a CUDA training Pod in `bookstore-ml` with `runAsNonRoot: true` and `runAsUser: 1000`. The Pod fails with a permission error once the training code touches the GPU. The namespace is `restricted`. What do you check first, and what do you refuse to change?**
    <details><summary>Show answer</summary>

    Start with the error. It names the file or device the process could not open. The base image declares no user, so its files were written for root, and UID 1000 may not be allowed to read what the training code needs. Fix the workload, not the namespace. Either build the image so that the files the process reads are readable by UID 1000, and set `USER 1000` in the Dockerfile, or choose a UID that the image's files already allow. Then confirm the choice on a GPU node, since the lab cluster has none. Refuse two changes: moving the workload to a `baseline` or `privileged` namespace, and adding privileges to its securityContext. The privileged namespaces in Part 12 are the GPU stack's and the lab's DRA driver namespace, and a GPU workload never joins either.

    </details>

5. **On a cluster with no GPU, a Pod requests `nvidia.com/gpu: 1` and a required nodeAffinity on `nvidia.com/gpu.present=true`. What does the scheduler report, and what changes once a GPU node exists?**
    <details><summary>What you should see</summary>

    The event reports `0/1 nodes are available: 1 node(s) didn't match Pod's node affinity/selector`, as step 4 captured. The scheduler never reaches the GPU count, because the node lacks the `nvidia.com/gpu.present=true` label. Once the GPU Operator labels a GPU node, the affinity passes, and the scheduler checks the request against that node's allocatable `nvidia.com/gpu`. If the count is zero, the message becomes an `Insufficient nvidia.com/gpu` message. The GPU is still an inert, countable resource: the device plugin advertises it, the scheduler fits the count, and the kubelet binds a device when the Pod starts.

    </details>

6. **A Pod that asks for a DRA device stays `Pending`, and its event says `1
   cannot allocate all claims`. What do you check, and in what order?**
    <details><summary>Show answer</summary>

    Start with the event, but do not expect it to name the cause. It says that
    a claim could not be allocated, and the scheduler words every such failure
    the same way. Step 6f shows two causes with the identical event. Next read
    the claim. `pending` with an empty allocation means that no free device
    matched, which covers both. Then list the devices that other claims hold,
    with `kubectl get resourceclaim -A -o json | jq` over
    `.status.allocation.devices.results`, and compare them with the slices. If
    every device is held, the claim waits for a free one, as `late-pod` did
    until `hog-pod` was deleted. If a free device exists, read the claim's
    selectors against the slices, with `kubectl get resourceslices -o json`,
    which lists each device's attributes and capacity. Step 6f's first claim
    wanted 100Gi, and every device had 80Gi. After that, check the
    `DeviceClass` selector, and then the driver Pod's health. Do not expect the
    scheduler to preempt a DRA user to make room, because the DRA page says
    such a Pod "will remain in a pending state until the device becomes
    available".

    </details>

7. **Why does the driver's namespace run `privileged` while the namespace of
   the Pods that use the device stays `restricted`?**
    <details><summary>Show answer</summary>

    The kubelet plugin needs host access. It runs privileged and mounts
    three host paths, as step 6b shows. A workload needs only a claim
    reference, and the driver's CDI spec gives it the device and its
    environment when the container starts. The workload needs no host path
    and no privilege, so it keeps the baseline. The exception is for the
    driver's namespace, and it would be a mistake to put a workload in that
    namespace, because the exception would cover the workload too. The
    workload's namespace stays `restricted` in all three modes.

    </details>

8. **Teams already write `limits: nvidia.com/gpu: 1`. How can DRA serve those
   Pods without an edit, and what changes on the node?**
    <details><summary>Show answer</summary>

    The `DeviceClass` sets `extendedResourceName`. In step 6b that is
    `example.com/gpu`, from the chart's `deviceClass.extendedResourceName`
    value. The scheduler then selects devices of that class for the request,
    and a claim that the Pod did not declare appears in the Pod's
    `extendedResourceClaimStatus`, as step 6g shows. The DRA API page says the
    same resource name can be served by the device plugin on some nodes and by
    DRA on others, so a pool can move without any edit to the Pods. On the node, the allocatable list does not carry the device: step
    6g's keys have no `example.com/gpu`. The device reaches the container
    through the claim and the driver, not through the device plugin. The
    DRAExtendedResource feature is stable in 1.37 and on by default, and it
    needs the gate on the control plane and the kubelet, so check the
    cluster's version before you rely on it.

    </details>

9. **You replaced the template with a correct one and the Pod is still
   `Pending`. Why, and what do you do?**
    <details><summary>Show answer</summary>

    The claim was made once, when the Pod was created, from the template that
    existed then. A ResourceClaimTemplate's spec is immutable, and the claim
    made from it is not updated when the template changes. The Pod's
    `resourceClaims` cannot change either. So the Pod still has the old claim,
    which still asks for 100Gi, and no device has that much. Read the claim's
    expression to confirm it. Then delete the template and apply the corrected
    one, and delete the Pod and create it again. The new Pod gets a new claim,
    made from the corrected template, and a device that matches it.

    </details>

## Further reading

- **Ibryam & Huß, _Kubernetes Patterns_ 2e: *Operator* (ch.28)** and
  ***Predictable Demands* (ch.2)**: operators that manage node-level
  infrastructure (the GPU Operator), and why declaring exact resource demands
  is mandatory for a non-overcommittable device.
- **Rosso et al., _Production Kubernetes_, ch.9: "Observability"** and
  **ch.13: "Autoscaling"**: wiring device/GPU metrics into the monitoring
  pipeline and scaling expensive capacity by real utilisation.
- Official: NVIDIA GPU Operator docs
  <https://docs.nvidia.com/datacenter/cloud-native/gpu-operator/latest/index.html>,
  Kubernetes device-plugin API
  <https://kubernetes.io/docs/concepts/extend-kubernetes/compute-storage-net/device-plugins/>,
  scheduling GPUs
  <https://kubernetes.io/docs/tasks/manage-gpus/scheduling-gpus/>, Kubernetes
  DRA concepts
  <https://kubernetes.io/docs/concepts/scheduling-eviction/dynamic-resource-allocation/>,
  DRA API objects
  <https://kubernetes.io/docs/concepts/resource-management/dynamic-resource-allocation/dra-api/>,
  Allocate devices to workloads with DRA
  <https://kubernetes.io/docs/tasks/configure-pod-container/assign-resources/allocate-devices-dra/>,
  the NVIDIA DRA driver docs
  <https://dra-driver-nvidia-gpu.sigs.k8s.io/docs/>, and the NVIDIA
  k8s-device-plugin README
  <https://github.com/NVIDIA/k8s-device-plugin/blob/main/README.md>.
- Sources for the claims in this chapter: the GPU Operator's getting-started
  page, which gives the Pod Security label
  <https://docs.nvidia.com/datacenter/cloud-native/gpu-operator/latest/getting-started.html>;
  its GPU sharing page <https://docs.nvidia.com/datacenter/cloud-native/gpu-operator/latest/gpu-sharing.html>;
  the MIG user guide <https://docs.nvidia.com/datacenter/tesla/mig-user-guide/>;
  the MPS memory protection page <https://docs.nvidia.com/deploy/mps/when-to-use-mps.html>;
  the operator's v26.7.2 assets <https://github.com/NVIDIA/gpu-operator/tree/v26.7.2/assets>;
  and the Pod Security Standards
  <https://kubernetes.io/docs/concepts/security/pod-security-standards/>.
- Sources for step 6 and the DRA section: the `dra-example-driver` v0.5.0
  release
  <https://github.com/kubernetes-sigs/dra-example-driver/releases/tag/v0.5.0>,
  its README
  <https://github.com/kubernetes-sigs/dra-example-driver/blob/v0.5.0/README.md>,
  containerd's CRI configuration reference
  <https://github.com/containerd/containerd/blob/main/docs/cri/config.md>,
  and containerd's release notes on CDI
  <https://github.com/containerd/containerd/blob/main/RELEASES.md>, the
  `ResourceClaimTemplate` reference
  <https://kubernetes.io/docs/reference/kubernetes-api/resource/resource-claim-template-v1/>,
  and the v1.37.0 validation source for
  [resource objects](https://github.com/kubernetes/kubernetes/blob/v1.37.0/pkg/apis/resource/validation/validation.go)
  and
  [Pod updates](https://github.com/kubernetes/kubernetes/blob/v1.37.0/pkg/apis/core/validation/validation.go).

[c1224]: 24-observing-training-and-gpu-efficiency.md#allocated-but-idle
