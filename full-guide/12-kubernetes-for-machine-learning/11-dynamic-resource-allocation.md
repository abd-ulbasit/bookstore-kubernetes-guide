# 11: Dynamic Resource Allocation in depth and the device plugin API

> Two protocols put a device into a Pod. The device plugin API counts devices
> on each node. Dynamic Resource Allocation (DRA) lets the scheduler choose a
> device by its attributes. Both hand the work to a driver that runs on the
> node with more access than a workload has, and this chapter is about what
> that driver is trusted to do.

**Estimated time:** ~30 min read

**Prerequisites:** [Part 12 ch.02](02-gpus-and-accelerators.md): the GPU
stack, extended resources and the DRA claim it runs on kind · [Part 01
ch.03][r01-03]: requests and limits · [Part 05 ch.02][r05-02]: the baseline
and the `privileged` level

**You'll know after this:**

- say why a device plugin hands out whole integers, and what DRA changes
- follow Register, ListAndWatch and Allocate from the plugin's socket to the
  container that gets the device
- name the host paths and sockets a device driver needs, and the privilege
  each one carries
- write the controls for adminAccess, device taints, and a plugin that
  disappears from a node

<!-- tags: ml, gpu, dra, device-plugin, kubelet, security -->

## Why this exists

[Chapter 12.02](02-gpus-and-accelerators.md) installs a GPU stack, asks for a
GPU in a Pod, and runs a DRA claim on kind. It does not explain what the
node-side protocols do, or what they trust. Those details decide whether a
device driver is a small, well-bounded component or a root shell on every GPU
node.

Two dates come up when you read the DRA pages. DRA core went GA in v1.34
([Kubernetes v1.34 DRA updates][k134]), and the `DynamicResourceAllocation`
feature gate was locked on in 1.35 ([feature gates][gates]). So the
"stable since 1.35" in 12.02 and the GA date are both right: one dates the
gate, the other dates the API. The older device plugin framework has been
[GA since Kubernetes v1.26][dp], but its gRPC API is still `v1beta1`, and the
docs warn that the API is not stable.

For the install, the DRA walk-through and the lab, read 12.02, its section 6,
and [`labs/12-02-dra.sh`](../examples/security-lab/labs/12-02-dra.sh). This
chapter does not repeat them. It looks at the protocols underneath: what a
plugin registers, what the kubelet asks of it, and which sockets and paths it
can reach on the host.

The reason to read the protocol is the trust it sets up. The kubelet takes
what a plugin returns from `Allocate` and writes it into the container. A
plugin that returns a mount, an environment variable or a device node has
decided what the container gets. A plugin that runs privileged can also reach
the host paths it mounts. Both facts belong in the threat model for the
driver's namespace before the driver is installed, not after.

## Mental model

### Device plugins count

A device plugin advertises a resource in the vendor-domain form, such as
`nvidia.com/gpu`. The Pod asks for it as a limit, and the scheduler subtracts
one from the node's allocatable count. The scheduler never sees which device
the Pod got. Two limits hold for this model:

- extended resources are only supported as integer resources, and cannot be
  overcommitted
- a device cannot be shared between containers

Those two limits are why a GPU is a count, and why sharing needs a separate
mechanism such as time-slicing, which 12.02 covers.

### The three calls

The protocol has three steps between the plugin and the kubelet. Each one
crosses a socket, so each one is a place to check who is on the other end.

1. **Register.** The plugin starts its gRPC server first, then calls
   `Register` on the kubelet's `Registration` service. The request carries
   the plugin's socket name, the API version it was built against, and a
   `ResourceName`. The kubelet listens at
   `/var/lib/kubelet/device-plugins/kubelet.sock`. The docs say a plugin must
   start serving before it registers.
2. **ListAndWatch.** The kubelet calls `ListAndWatch` on the plugin. This is a
   stream. The plugin sends the device list and sends a new list whenever a
   device changes state or disappears.
3. **Allocate.** When a container asks for the resource, the kubelet calls
   `Allocate` with the device IDs it chose. The response can carry
   annotations, device nodes, environment variables, mounts and fully
   qualified CDI device names. Whatever is in it goes into the container.

One more call sits inside `Register`. While it handles the registration, the
kubelet calls `GetDevicePluginOptions` on the plugin, to learn whether the
plugin offers the optional `GetPreferredAllocation` and `PreStartContainer`
calls. The docs say the kubelet always makes this call before it makes either
of the two. The step 4 log shows it, and the fake plugin answers it and
stubs both optional calls.

The device plugin's socket lives under `/var/lib/kubelet/device-plugins/`.
That path is hardcoded, and it is not moved by the kubelet's `--root-dir`.
A new kubelet deletes every Unix socket under that directory when it starts.
So a plugin is expected to watch for its own socket to disappear and register
again.

### DRA moves the choice to the scheduler

DRA replaces the count with a claim. A driver publishes its devices in
ResourceSlices. A DeviceClass and a ResourceClaim select devices by their
attributes. The scheduler does the choosing: it allocates first-fit over the
pools and slices, in lexical order. The kubelet and the driver then coordinate
over gRPC to prepare the device on the node, before the container starts.

This moves the decision out of the node. It also adds an admission path that
a count does not have. A Pod created with `spec.nodeName` skips the scheduler.
If its claim is not allocated or reserved, the kubelet "will fail to run the
Pod and re-check periodically". The Pod is bound to the node, but it does not
run until its claim is allocated. The source comment in `predicate.go` calls
the kubelet's behaviour here a known caveat, and the
[How DRA works][hdw] page advises against the bypass, because the bound Pod
holds the node's CPU and memory while it is stuck. To pin a Pod to a node and
still go through the scheduler, use a `nodeSelector` on `kubernetes.io/hostname`.

Sharing has a ceiling. A ResourceClaim's `status.reservedFor` holds at most
256 entries, so at most 256 Pods can share one claim. The DRA API page covers
the field.

### What the node trusts

Both models give the kubelet a response from code the kubelet did not write.
With the device plugin, that is the `Allocate` response. With DRA, it is the
prepared device the driver reports. The kubelet's own checks cover whether a
device is registered and healthy, and whether a claim is allocated. The rest
of what the driver does is the driver's job, and the driver runs privileged.
That is why the rest of this chapter is about the driver's namespace, its
host access, and the controls on who can ask for its devices.

## Threats and controls

These are the threats specific to device plugins and DRA. A general threat
model for the cluster belongs in [Part 00 ch.08][r00-08].

| Threat | Control this chapter teaches | Where it goes deeper |
|---|---|---|
| The plugin or driver runs privileged, and its Pod mounts kubelet directories through `hostPath` | Label the driver's namespace at the lowest Pod Security level the driver works under. Keep every workload namespace at `restricted`. Turn off any optional feature that needs privilege, and lower the container's own privilege where the chart lets you (step 9 does). | [Part 05 ch.02](../05-security/02-pod-security.md). The example driver's chart runs a privileged plugin container by default: [values.yaml](https://github.com/kubernetes-sigs/dra-example-driver/blob/v0.5.0/deployments/helm/dra-example-driver/values.yaml) |
| A workload Pod mounts the pod-resources socket and reads every device assignment on the node | Mount the pod-resources directory, not the socket file, and only in one monitoring Pod in its own namespace. The API needs privileged access, so the Pod is not a restricted workload. | [Device plugin API, monitoring](https://kubernetes.io/docs/concepts/extend-kubernetes/compute-storage-net/device-plugins/) |
| A claim sets `adminAccess: true` and sees devices other claims are using | Only users allowed to create claims in a namespace labelled `resource.kubernetes.io/admin-access: "true"` can use the field. Keep that label off workload namespaces. The label was `resource.k8s.io/admin-access` before v1.34, so check any policy that matches the old name. | [DRA API](https://kubernetes.io/docs/concepts/resource-management/dynamic-resource-allocation/dra-api/) |
| The plugin disappears, and admission fails with `UnexpectedAdmissionError` | Run the plugin as a DaemonSet, and write it to register again after a kubelet restart (cited, not run). Alert when a node's allocatable count for the resource drops to zero. Do not use `nodeName` to get around the scheduler: a Pod named onto a node whose devices are all unhealthy fails at admission (step 8), and the kubelet source notes that a hand-bound Pod is not failed for a resource the node lacks entirely. | [kubelet device manager](https://github.com/kubernetes/kubernetes/blob/v1.37.0/pkg/kubelet/cm/devicemanager/manager.go), [admission errors](https://github.com/kubernetes/kubernetes/blob/v1.37.0/pkg/kubelet/cm/admission/errors.go) and [predicate](https://github.com/kubernetes/kubernetes/blob/v1.37.0/pkg/kubelet/lifecycle/predicate.go) |
| A Pod is force deleted while its driver is gone, so nothing confirms the claim was unprepared on the node | Restore the driver before you delete a Pod that holds a claim, then delete the Pod normally (reasoned from the delete in step 11 that had not finished, not run). Treat a Pod that will not finish deleting on a GPU node as a driver incident, not as a reason to force it. | [How DRA works](https://kubernetes.io/docs/concepts/resource-management/dynamic-resource-allocation/how-dra-works/) |
| A device must come out of service while Pods are running on it | Use a DeviceTaintRule. Start with effect `None` to see how many devices and Pods it would touch, then `NoSchedule`, then `NoExecute`. Tolerations sit on the claim's request. Admin access is not exempt from taints. | [Device taints](https://kubernetes.io/docs/concepts/resource-management/dynamic-resource-allocation/device-taints/) |

The taint row is the maintenance control. Under `NoExecute`, the taint can
evict Pods that are already running, so it is the row that changes work in
progress. Use it on purpose, and read its status before you move to the next
effect.

## Diagrams

### Register, ListAndWatch and Allocate

The plugin serves first, registers, and the kubelet reads its options while it
handles the registration. Then the kubelet streams the device list.
`Allocate` runs when a container asks for the resource.

```mermaid
sequenceDiagram
    autonumber
    participant P as Device plugin
    participant K as kubelet
    participant R as Container runtime
    Note over P: start the gRPC server on its own socket
    P->>K: Register(socket name, API version, ResourceName)
    K->>P: GetDevicePluginOptions (are the optional calls offered?)
    P-->>K: options
    K-->>P: registered
    K->>P: ListAndWatch (stream)
    P-->>K: device list (IDs and health)
    Note over P,K: a new list on any state change or disappearance
    K->>P: Allocate(device IDs for one container)
    P-->>K: env, mounts, device nodes, annotations, CDI names
    K->>R: create the container with that response
```

The `Allocate` response is the point to check. Everything in it is written
into the container by the kubelet.

### ResourceClaim, from allocation to release

A claim moves through these stages. Each one leaves a field on the claim that
a reviewer can read.

```text
ResourceClaim, from allocation to release

  1. created      spec.devices.requests only, no allocation yet
        |
        v
  2. allocated    the scheduler writes status.allocation for a node
        |         and the devices it picked from the pool
        v
  3. reserved     the Pod is recorded in status.reservedFor
        |         (at most 256 entries)
        v
  4. prepared     the kubelet and the driver prepare the device on
        |         the node over gRPC; then the container starts
        v
  5. released     the Pod ends and its entry leaves reservedFor. The
                  driver unprepares the device on the node.
```

Read stage 5 as the place where the node and the claim have to agree. In
step 11 a force delete releases the claim in the API while the driver is
gone, and nothing in the lab confirms what happened on the node. That is
the force-delete row in the table.


## Hands-on with the Bookstore

**Run it with its script.** The blocks below show what
[labs/12-11.sh](../examples/security-lab/labs/12-11.sh) runs, so do not paste
them as they stand. From the root of the repository:
`bash full-guide/examples/security-lab/labs/12-11.sh`.

This part runs the device plugin API against a real kubelet. You build a
fake plugin that advertises four devices of a made-up resource,
`example.com/gpu`, and then watch the kubelet hand them out. Then you break
things on purpose: ask for a fraction, ask for more than is free, mark a
device Unhealthy, and remove the plugin while Pods are waiting. Each break
is labelled as deliberate.

Everything runs in a cluster of its own and in two lab namespaces, one for
the plugin and one for the workloads.

### Lab header

- **Tier:** A.
- **Run it only against a machine you own.** The script makes its own kind
  cluster, `p12-11-dp`. It refuses to run if a cluster of that name exists or
  if the kubectl context does not start with `kind-`, it refuses a remote
  Docker engine, and it deletes the cluster on exit.
- **Local recording.** This transcript was recorded on the lab host, a 4-core
  laptop with 7 GiB of memory, by a local harness that mirrors the generic job
  of the runner workflow. The script refuses a remote Docker engine, because
  it builds an image and runs `docker exec` on the kind nodes. The cluster was
  ready after 119 seconds.
- **Tools:** kind v0.33.0, kubectl v1.37.2 and helm v3.22.1. Each one is
  checked against the SHA-256 its project publishes (step 1).
- **Node image:** kindest/node v1.37.0, pinned by digest,
  `sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5`,
  the one in [cluster-restricted-default.yaml][kindcfg].
- **Cluster:** its own kind cluster, `p12-11-dp`, with one control plane and
  one worker. Nothing else runs on it.
- **etcd:** the disposable cluster runs etcd with `unsafe-no-fsync`. etcd
  then skips fsync, so a crash can lose writes it had already acknowledged.
  That is acceptable for a throwaway lab cluster and wrong for any other
  cluster.
- **Privileged namespaces.** `p12-11-plugin` is labelled `privileged`. Its
  DaemonSet mounts the kubelet's device plugin directory from the host,
  which is a `hostPath` volume, and runs as UID 0. The `restricted` level
  refuses both, so this namespace allows them. The
  step 5 Job reads the kubelet's pod-resources socket and needs the same
  access. The DRA driver in the next part of this chapter runs in
  `p12-11-dra-driver`, which is also privileged, because its kubelet plugin
  mounts three `hostPath` directories and runs as root.
- **Memory:** at the end of the recorded run the control plane used
  699.6 MiB and the worker 207.9 MiB. Earlier recordings of this lab read
  between 565.7 and 789.8 MiB for the control plane and between 165.8 and
  285.7 MiB for the worker.
- **What did not work the first time.** The first recording of this lab
  hit three problems, and the script now handles each one. The recording
  before this one ran on a GitHub runner, because the cluster did not start
  on the lab host in time on two attempts while the host was busy with other
  labs. This recording ran on the host.
  - In step 9 the `helm install` printed nothing, because the `grep` that
    trims its output also hid its errors, and the driver Pod was still
    `ContainerCreating` at the first check. The cause of the slow Pod was
    not found, and it did not recur in the recorded run. The script now
    keeps error lines and waits for the DaemonSet rollout.
  - In step 14 the claim `share-b` stayed Pending, because a claim that
    names no compute takes the default of 100, the whole device. Each
    claim now asks for compute `20`, as the driver's demo does.
  - In step 14 the pod-resources Job was left over from Part A, so
    `kubectl apply` reported it unchanged and printed nothing. The script
    now deletes the Job first, and step 14 shows the command.

The steps use shell variables the script sets. `$C` is the kind cluster
name, `$W` the worker node, `$NSP` the plugin namespace and `$NSW` the Part A
workload namespace. Part B adds `$NSD`, the driver namespace, `$NS`, the
namespace for claims and Pods, and `$NSA`, the admin-access namespace. The
other variables are `$IMG`, the plugin image `p12-11/fakegpu:lab`, `$SRC`,
the [fake-device-plugin][fdp] directory that step 3 builds, `$D`, the
driver name `gpu.example.com`, `$OFF`, the patch step 11 uses to take the
driver off the node, and `$CHART` and `$CHART_DIGEST`, the chart and its pin.

**Manifests the chapter does not repeat.** The script,
[`labs/12-11.sh`][lab], holds every manifest. This chapter shows each one
that teaches something and says where it leaves the others out. Every
workload Pod comes from one template in the script, with the baseline from
[01.01][c01] in full and a UID of 65532. A Pod differs from `gpu-pod` below
only in its name, one extra limit or claim, and sometimes `nodeName`. The
kind config and the restricted namespaces (each with a ServiceAccount
that mounts no token and a default-deny NetworkPolicy) are in the script
only.

### Part A: the device plugin API from the inside

The kubelet does not know what a GPU is. A device plugin is a separate
program that tells the kubelet about a resource and hands out its devices
when a container asks for one. Steps 1 to 8 build one and watch the kubelet
use it.

The protocol has three moves. The plugin serves a gRPC service on a Unix
socket in `/var/lib/kubelet/device-plugins/`. It registers with the kubelet
through `kubelet.sock` in the same directory, sending its own socket name
and the resource name. The kubelet then calls `ListAndWatch` to learn which
devices exist and whether each is healthy, and `Allocate` when a container
gets one.

Three rules follow from the API, and the steps test each one. Extended
resources are integers only. A device cannot be shared between containers.
The socket path is hardcoded, so the kubelet's `--root-dir` does not move
it. The device plugin framework has been GA since Kubernetes v1.26, but the
gRPC API is still `v1beta1` (the log in step 4 shows it), and the docs warn
that it can change, so build and upgrade plugins against both versions. The
full description is on the [device plugin page][dp].

The fake plugin image is built as `$IMG` from the source in
[fake-device-plugin][fdp]. Chapter
[12.02][c12] covers DRA, the newer API. This part is
about the older one, which the kubelet still serves.

#### Step 1: the tools, pinned and checked against SHA-256

The lab pins each tool to a release and checks the binary against the
SHA-256 its project publishes. The check prints one line per tool. All three
matched the pin and the published file.

<!-- gate: output -->
```text
kind v0.33.0: sha256 aee6151561422756... matches the pin and the published file
kubectl v1.37.2: sha256 c04487523e7aa7d1... matches the pin and the published file
helm v3.22.1: sha256 896cf63684a42a72... matches the pin and the published file
```

Then the versions the lab reports:

```bash
kind version; kubectl version --client | head -1; helm version --short
```

<!-- gate: output -->
```text
kind v0.33.0 go1.26.7 linux/amd64
Client Version: v1.37.2
v3.22.1+gd6c1a0e
```

#### Step 2: a kind cluster of its own, one control plane and one worker

The cluster is `p12-11-dp`, and its kubectl context is `kind-p12-11-dp`. It
was ready after 119 seconds. Both nodes are Ready, and each one's Kubernetes
version is v1.37.0, the same as the node image.

```bash
kubectl get nodes
```

<!-- gate: output -->
```text
NAME                      STATUS   ROLES           AGE   VERSION
p12-11-dp-control-plane   Ready    control-plane   49s   v1.37.0
p12-11-dp-worker          Ready    <none>          37s   v1.37.0
```

The next command reads the API server's metrics, which report the state of
its own feature gates. It covers the DRA gates this chapter uses, plus the
pod-resources gates and `ResourceHealthStatus`, but only as the API server
sees them. The kubelet's own gates sit in its metrics, and the lab does not
read those. The `DRAWorkloadResourceClaims` gate is off, and every other gate
is on.

```bash
kubectl get --raw /metrics | grep -E '^kubernetes_feature_enabled\{name="(DynamicResourceAllocation|DRAAdminAccess|DRADeviceTaints|DRADeviceTaintRules|DRAExtendedResource|DRAPartitionableDevices|DRAConsumableCapacity|DRAResourceClaimDeviceStatus|DRAWorkloadResourceClaims|ResourceHealthStatus|KubeletPodResourcesGet|KubeletPodResourcesDynamicResources)"' | sed 's/kubernetes_feature_enabled//' | sort
```

<!-- gate: output -->
```text
{name="DRAAdminAccess",stage=""} 1
{name="DRAConsumableCapacity",stage="BETA"} 1
{name="DRADeviceTaintRules",stage=""} 1
{name="DRADeviceTaints",stage=""} 1
{name="DRAExtendedResource",stage=""} 1
{name="DRAPartitionableDevices",stage="BETA"} 1
{name="DRAResourceClaimDeviceStatus",stage=""} 1
{name="DRAWorkloadResourceClaims",stage="BETA"} 0
{name="DynamicResourceAllocation",stage=""} 1
{name="KubeletPodResourcesDynamicResources",stage=""} 1
{name="KubeletPodResourcesGet",stage=""} 1
{name="ResourceHealthStatus",stage="BETA"} 1
```

The stage label is empty for Stable gates and reads `BETA` for beta gates.
The gate list is on the [feature gates
page][gates].

#### Step 3: build the fake device plugin and load it into the nodes

The plugin is a small Go program. The image is built on the machine that runs
the script and saved to a tar file, and `kind load` copies it into the
cluster's nodes.
Because the image is already on the nodes, the DaemonSet in step 4 sets
`imagePullPolicy: Never` and never asks a registry for it.

```bash
docker build -q -t "$IMG" "$SRC" && docker save "$IMG" -o fakegpu.tar && kind load image-archive fakegpu.tar --name "$C"
```

<!-- gate: output -->
```text
sha256:6227998b03e42278052ed3fdc0fc4ec376b68107845350b1c18c5634b0a3267d
```

#### Step 4: the plugin registers example.com/gpu and the node reports it

The namespace comes first. It is created and labelled on its own, with the
name written out, so the namespace registry can find the label:

```bash
kubectl create namespace p12-11-plugin && kubectl label namespace p12-11-plugin \
  pod-security.kubernetes.io/enforce=privileged \
  pod-security.kubernetes.io/audit=restricted \
  pod-security.kubernetes.io/warn=restricted --overwrite
```

<!-- gate: output -->
```text
namespace/p12-11-plugin created
namespace/p12-11-plugin labeled
```

The manifest is one file with a ServiceAccount, a default-deny
NetworkPolicy and the DaemonSet. Read the DaemonSet with care. With the Job in
step 5, it is one of two manifests in this part that do not carry the full
baseline from [01.01][c01]. It sets `runAsUser: 0`, it has no
`runAsNonRoot`, and it mounts a `hostPath`. The plugin needs the host's
device plugin directory, and the namespace is labelled `privileged` for
those reasons. Everything else in the file follows the baseline: the
ServiceAccount does not automount its token, the container drops all
capabilities, the root filesystem is read-only, and the seccomp profile is
`RuntimeDefault`.

```yaml
apiVersion: v1
kind: ServiceAccount
metadata: {name: fake-gpu, namespace: p12-11-plugin}
automountServiceAccountToken: false
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny, namespace: p12-11-plugin}
spec:
  podSelector: {}
  policyTypes: [Ingress, Egress]
---
apiVersion: apps/v1
kind: DaemonSet
metadata: {name: fake-gpu, namespace: p12-11-plugin}
spec:
  selector:
    matchLabels: {app: fake-gpu}
  template:
    metadata:
      labels: {app: fake-gpu}
    spec:
      serviceAccountName: fake-gpu
      automountServiceAccountToken: false
      securityContext:
        runAsUser: 0
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: plugin
          image: p12-11/fakegpu:lab
          imagePullPolicy: Never
          args: [plugin, -resource=example.com/gpu, -count=4]
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          resources:
            requests: {cpu: 10m, memory: 16Mi}
            limits: {memory: 32Mi}
          volumeMounts:
            - {name: device-plugins, mountPath: /var/lib/kubelet/device-plugins}
      volumes:
        - name: device-plugins
          hostPath: {path: /var/lib/kubelet/device-plugins, type: Directory}
```

Apply it:

```bash
kubectl apply -f plugin.yaml
```

<!-- gate: output -->
```text
serviceaccount/fake-gpu created
networkpolicy.networking.k8s.io/default-deny created
Warning: would violate PodSecurity "restricted:latest": restricted volume types (volume "device-plugins" uses restricted volume type "hostPath"), runAsNonRoot != true (pod or container "plugin" must set securityContext.runAsNonRoot=true), runAsUser=0 (pod must not set runAsUser=0)
daemonset.apps/fake-gpu created
```

Then wait for the rollout and read the plugin's log:

```bash
kubectl -n "$NSP" rollout status ds/fake-gpu --timeout=120s
kubectl -n "$NSP" logs ds/fake-gpu
```

<!-- gate: output -->
```text
Waiting for daemon set spec update to be observed...
Waiting for daemon set "fake-gpu" rollout to finish: 0 of 1 updated pods are available...
daemon set "fake-gpu" successfully rolled out
2026/12/15 19:34:25 GetDevicePluginOptions called
2026/12/15 19:34:25 Register: kubelet accepted example.com/gpu (API v1beta1, endpoint fake-gpu.sock)
2026/12/15 19:34:25 ListAndWatch: stream opened
2026/12/15 19:34:25 ListAndWatch: sent gpu-0=Healthy,gpu-1=Healthy,gpu-2=Healthy,gpu-3=Healthy
```

The warning is the API server telling you what `restricted` would have
refused. The namespace enforces `privileged`, but its audit and warn labels
are `restricted`, so the three reasons it names are the reasons the
namespace needs its exception. The plugin's log shows the registration: the
kubelet accepted `example.com/gpu` and will call the plugin on
`fake-gpu.sock`.

Now check the socket directory on the worker:

```bash
docker exec "$W" ls -l /var/lib/kubelet/device-plugins
```

<!-- gate: output -->
```text
total 4
srwxr-xr-x 1 root root   0 Dec 15 19:34 fake-gpu.sock
srwxr-xr-x 1 root root   0 Dec 15 19:28 kubelet.sock
-rw------- 1 root root 130 Dec 15 19:34 kubelet_internal_checkpoint
```

The plugin's socket sits next to the kubelet's own. The
`kubelet_internal_checkpoint` file sits beside them in the same directory.

Last, the node's view of the resource:

```bash
kubectl get node "$W" -o json | jq -c '.status | {capacity: .capacity["example.com/gpu"], allocatable: .allocatable["example.com/gpu"]}'
```

<!-- gate: output -->
```text
{"capacity":"4","allocatable":"4"}
```

The node now has four `example.com/gpu`, and all four are allocatable.

#### Step 5: a Pod asks for two devices, and Allocate answers

The Pod asks for two devices through its limits. Integer resources have
requests equal to limits, so the limit is the whole request. The rest of the
manifest is the baseline: no token mounted, a non-root UID, `RuntimeDefault`
seccomp, a read-only root filesystem and all capabilities dropped. Writable
space comes from an `emptyDir` at `/tmp`.

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: gpu-pod
  namespace: p12-11-work
spec:
  serviceAccountName: lab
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
      command: ["sh", "-c", "env | grep -E '^(FAKE_GPU|GPU_|DRA_)' | sort; trap 'exit 0' TERM; sleep 3600 & wait"]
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
          example.com/gpu: 2
      volumeMounts:
        - name: tmp
          mountPath: /tmp
  volumes:
    - name: tmp
      emptyDir: {}
```

Apply it and wait until it is Ready:

```bash
kubectl apply -f pod.yaml
kubectl wait pod/gpu-pod -n "$NSW" --for=condition=Ready --timeout=120s
```

<!-- gate: output -->
```text
pod/gpu-pod created
pod/gpu-pod condition met
```

The Pod prints the devices it was given, then the plugin's own log shows
what `Allocate` received:

```bash
kubectl logs gpu-pod -n "$NSW"
kubectl -n "$NSP" logs ds/fake-gpu | grep Allocate
```

<!-- gate: output -->
```text
FAKE_GPU_VISIBLE_DEVICES=gpu-1,gpu-2
2026/12/15 19:34:28 Allocate: container asks for [gpu-1 gpu-2]
```

The kubelet passed the Pod two device IDs, and the plugin returned them in
the `FAKE_GPU_VISIBLE_DEVICES` environment variable. The device IDs are the
ones the plugin advertised in step 4. The Pod holds gpu-1 and gpu-2, and the
rest of the node's devices are free. The kubelet chooses which two, so a run
of your own can name others.

The node now reports two of four devices in use:

```bash
kubectl describe node "$W" | grep -E 'example.com/gpu'
```

<!-- gate: output -->
```text
  example.com/gpu:    4
  example.com/gpu:    4
  example.com/gpu    2          2
```

The first two lines are capacity and allocatable. The third is the Pod's
requests and limits, both 2, on the node's allocated resources table.

Next, the pod-resources API. The kubelet serves it on its own socket, and it
reports what the kubelet has handed out. A small Job reads it. It is the
second manifest in this part outside the baseline: it runs as root and mounts
the kubelet's pod-resources directory from the host. It mounts the directory,
not the socket file, so a kubelet restart does not strand the mount, and it
runs in the plugin's privileged namespace:

```yaml
apiVersion: batch/v1
kind: Job
metadata: {name: podres, namespace: p12-11-plugin}
spec:
  backoffLimit: 0
  template:
    spec:
      serviceAccountName: fake-gpu
      automountServiceAccountToken: false
      restartPolicy: Never
      nodeSelector: {kubernetes.io/hostname: p12-11-dp-worker}
      securityContext:
        runAsUser: 0
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: podres
          image: p12-11/fakegpu:lab
          imagePullPolicy: Never
          args: [podres]
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          resources:
            requests: {cpu: 10m, memory: 16Mi}
            limits: {memory: 64Mi}
          volumeMounts:
            - {name: pod-resources, mountPath: /var/lib/kubelet/pod-resources}
      volumes:
        - name: pod-resources
          hostPath: {path: /var/lib/kubelet/pod-resources, type: Directory}
```

Apply it and read what it logs:

```bash
kubectl apply -f podres.yaml && kubectl -n "$NSP" wait --for=condition=complete job/podres --timeout=90s
kubectl -n "$NSP" logs job/podres | jq -c '.list.podResources[] | select(.name == "gpu-pod") | {name, namespace, containers: [.containers[] | {name, devices}]}'
kubectl -n "$NSP" logs job/podres | jq -c '.allocatable.devices'
```

<!-- gate: output -->
```text
Warning: would violate PodSecurity "restricted:latest": restricted volume types (volume "pod-resources" uses restricted volume type "hostPath"), runAsNonRoot != true (pod or container "podres" must set securityContext.runAsNonRoot=true), runAsUser=0 (pod must not set runAsUser=0)
job.batch/podres created
job.batch/podres condition met
{"name":"gpu-pod","namespace":"p12-11-work","containers":[{"name":"app","devices":[{"resourceName":"example.com/gpu","deviceIds":["gpu-1"]},{"resourceName":"example.com/gpu","deviceIds":["gpu-2"]}]}]}
[{"resourceName":"example.com/gpu","deviceIds":["gpu-2"]},{"resourceName":"example.com/gpu","deviceIds":["gpu-3"]},{"resourceName":"example.com/gpu","deviceIds":["gpu-0"]},{"resourceName":"example.com/gpu","deviceIds":["gpu-1"]}]
```

The Job needs the host's pod-resources directory, so it runs in the same
privileged namespace as the plugin and gets the same warning. The List answer names gpu-1
and gpu-2 for `gpu-pod`, the same two `Allocate` gave it. The allocatable
answer names all four devices, which matches the node's count of 4. The
pod-resources API is covered on the [device plugin
page][dp]
under monitoring.

#### Step 6: a fraction is refused, and the scheduler counts integers

This step shows what the model cannot say. A device is an integer, so the
API server refuses a fraction before the scheduler sees it. The scheduler
then counts whole devices, and a Pod that asks for more than is free waits.

**Deliberate: half a device is refused by the API server.** The Pod asks for
`500m`. A server-side dry run shows the rejection without creating anything:

```bash
kubectl apply --dry-run=server -f half.yaml
```

<!-- gate: output -->
```text
The Pod "half" is invalid: 
* spec.containers[0].resources.limits[example.com/gpu]: Invalid value: "500m": must be an integer
* spec.containers[0].resources.requests[example.com/gpu]: Invalid value: "500m": must be an integer
```

Both fields fail the same integer check, so the message names both. The API
server refuses the object in validation, before any scheduler or kubelet
sees it. Half a device has no meaning for the plugin.

**Deliberate: three devices are asked for and two are free.** `gpu-pod`
holds two of the four devices, so two are free. This Pod asks for three:

```bash
kubectl apply -f big.yaml
kubectl wait pod/gpu-big -n "$NSW" --for=jsonpath='{.status.conditions[?(@.type=="PodScheduled")].reason}'=Unschedulable --timeout=60s
kubectl get events -n "$NSW" --field-selector involvedObject.name=gpu-big,reason=FailedScheduling -o jsonpath='{.items[0].message}{"\n"}'
```

<!-- gate: output -->
```text
pod/gpu-big created
pod/gpu-big condition met
0/2 nodes are available: 1 Insufficient example.com/gpu, 1 node(s) had untolerated taint(s). preemption: 0/2 nodes are available: 1 No preemption victims found for incoming pod, 1 Preemption is not helpful for scheduling.
```

The scheduler reports `Insufficient example.com/gpu` for the worker. The
other node is the control plane, which is tainted, so it is out of reach for
a Pod without a toleration. The Pod stays unscheduled until enough devices
are free.

#### Step 7: one device goes Unhealthy: allocatable falls, capacity does not

**Deliberate: mark `gpu-3` Unhealthy.** A plugin reports a device as Unhealthy
through `ListAndWatch`. The lab's fake plugin does this when a marker file
appears for a device. Create the marker for `gpu-3`, then read the node and
the plugin's log:

```bash
docker exec "$W" sh -c 'echo gpu-3 > /var/lib/kubelet/device-plugins/fake-gpu.unhealthy'
kubectl get node "$W" -o json | jq -c '.status | {capacity: .capacity["example.com/gpu"], allocatable: .allocatable["example.com/gpu"]}'
kubectl -n "$NSP" logs ds/fake-gpu | grep 'ListAndWatch: sent' | tail -n 2
kubectl get pod gpu-pod -n "$NSW" -o jsonpath='{.status.phase}{"\n"}'
```

<!-- gate: output -->
```text
{"capacity":"4","allocatable":"3"}
2026/12/15 19:34:25 ListAndWatch: sent gpu-0=Healthy,gpu-1=Healthy,gpu-2=Healthy,gpu-3=Healthy
2026/12/15 19:34:50 ListAndWatch: sent gpu-0=Healthy,gpu-1=Healthy,gpu-2=Healthy,gpu-3=Unhealthy
Running
```

Allocatable drops to 3 and capacity stays at 4. That is the kubelet's rule
for an Unhealthy device: it stops offering the device for new Pods, while
the capacity figure still counts it. The plugin's log records the new state
in its `ListAndWatch` stream, and the kubelet acted on it. `gpu-pod` holds
`gpu-1` and `gpu-2`, so it is untouched and stays Running. A Pod that
already holds a device keeps it.

Clear the marker when you are done:

```bash
docker exec "$W" rm /var/lib/kubelet/device-plugins/fake-gpu.unhealthy
```

#### Step 8: the plugin disappears

The last part removes the plugin while the cluster still has Pods that
depend on it. One piece of housekeeping comes first. `gpu-big` from step 6 is
still Pending, and it would take part in everything that follows. Delete it.
The script does the same, and a reader typing the steps by hand must too, or
the Pod listing at the end of this step will differ:

```bash
kubectl delete pod gpu-big -n "$NSW" --wait=false
```

<!-- gate: output -->
```text
pod "gpu-big" deleted from p12-11-work namespace
```

**Deliberate: delete the plugin's DaemonSet.** Delete it and read the node:

```bash
kubectl -n "$NSP" delete daemonset fake-gpu --wait=true
```

<!-- gate: output -->
```text
daemonset.apps "fake-gpu" deleted from p12-11-plugin namespace
```

Then read the node, the socket directory and the first Pod:

```bash
kubectl get node "$W" -o json | jq -c '.status | {capacity: .capacity["example.com/gpu"], allocatable: .allocatable["example.com/gpu"]}'
docker exec "$W" ls /var/lib/kubelet/device-plugins
kubectl get pod gpu-pod -n "$NSW" -o jsonpath='{.status.phase}{"\n"}'
```

<!-- gate: output -->
```text
{"capacity":"4","allocatable":"0"}
fake-gpu.sock
kubelet.sock
kubelet_internal_checkpoint
Running
```

Allocatable falls to 0, and capacity still reads 4. The socket file is still
in the directory after the plugin is gone, so a file on disk does not show
that a plugin is alive. The kubelet keeps a lost plugin's endpoint for five
minutes before it drops the resource. The kubelet source has the constant,
[devicemanager/types.go][types].
`gpu-pod` keeps running, because it already holds its devices.

**Deliberate: a Pod named onto the node, which skips the scheduler.** The
scheduler decides where a Pod goes, and a Pod that sets `nodeName` skips it.
This Pod is named onto the worker while no healthy device exists. Its
manifest is the `gpu-pod` template with `nodeName: p12-11-dp-worker` and a
limit of one device. The kubelet checks it on admission and refuses it:

```bash
kubectl apply -f orphan.yaml
kubectl wait pod/gpu-orphan -n "$NSW" --for=jsonpath='{.status.phase}'=Failed --timeout=60s
kubectl get pod gpu-orphan -n "$NSW" -o json | jq '.status | {phase, reason, message}'
```

<!-- gate: output -->
```text
pod/gpu-orphan created
pod/gpu-orphan condition met
{
  "phase": "Failed",
  "reason": "UnexpectedAdmissionError",
  "message": "Pod was rejected: Allocate failed due to no healthy devices present; cannot allocate unhealthy devices example.com/gpu, which is unexpected"
}
```

The phase is `Failed` with the reason `UnexpectedAdmissionError`. The
message names the cause: there are no healthy devices, and the kubelet will
not hand out an unhealthy one. The kubelet source has the same error. Its
comment says the error can appear after a node reboot, and in steady state
it means the scheduler was bypassed. The
[manager.go][mgr]
file has the strings. During admission the topology manager's scope calls
the device manager's `Allocate`, and
[errors.go][adm-errors]
wraps a failure as `Allocate failed due to <err>, which is unexpected` with
the reason `UnexpectedAdmissionError`. The kubelet adds the `Pod was
rejected: ` prefix.

**The same situation for a Pod the scheduler places.** A Pod with no
`nodeName` goes through the scheduler, which does not know about any healthy
device on the worker, so it waits instead of failing:

```bash
kubectl apply -f late.yaml
kubectl wait pod/gpu-late -n "$NSW" --for=jsonpath='{.status.conditions[?(@.type=="PodScheduled")].reason}'=Unschedulable --timeout=60s
kubectl get events -n "$NSW" --field-selector involvedObject.name=gpu-late,reason=FailedScheduling -o jsonpath='{.items[0].message}{"\n"}'
```

<!-- gate: output -->
```text
pod/gpu-late created
pod/gpu-late condition met
0/2 nodes are available: 1 Insufficient example.com/gpu, 1 node(s) had untolerated taint(s). preemption: 0/2 nodes are available: 2 Preemption is not helpful for scheduling.
```

The Pod is Unschedulable, so it waits. Now bring the plugin back and watch
the waiting Pod run:

```bash
kubectl apply -f plugin.yaml >/dev/null && kubectl -n "$NSP" rollout status ds/fake-gpu --timeout=120s
kubectl wait pod/gpu-late -n "$NSW" --for=condition=Ready --timeout=120s
kubectl get pods -n "$NSW" --no-headers | awk '{print $1, $2, $3}'
```

<!-- gate: output -->
```text
Warning: would violate PodSecurity "restricted:latest": restricted volume types (volume "device-plugins" uses restricted volume type "hostPath"), runAsNonRoot != true (pod or container "plugin" must set securityContext.runAsNonRoot=true), runAsUser=0 (pod must not set runAsUser=0)
Waiting for daemon set "fake-gpu" rollout to finish: 0 of 1 updated pods are available...
daemon set "fake-gpu" successfully rolled out
pod/gpu-late condition met
gpu-late 1/1 Running
gpu-orphan 0/1 UnexpectedAdmissionError
gpu-pod 1/1 Running
```

`gpu-late` runs once the plugin registers and the node has a healthy device
again. `gpu-orphan` is still in `UnexpectedAdmissionError` after the plugin
returns, and it stays in that state until it is deleted. `gpu-pod` never
stopped.

The warning appears again because the DaemonSet is applied in the same
privileged namespace, under the same restricted audit and warn labels as
before.

Part A is done. The script deletes its three Pods before Part B starts, and
you should too, so the three devices go back to the plugin:

```bash
kubectl delete pod gpu-pod gpu-late gpu-orphan -n "$NSW" --wait=false
```

<!-- gate: output -->
```text
pod "gpu-pod" deleted from p12-11-work namespace
pod "gpu-late" deleted from p12-11-work namespace
pod "gpu-orphan" deleted from p12-11-work namespace
```

### What this part showed

- A device plugin registers a resource and serves its devices over a socket
  the kubelet can reach. The kubelet turns that into capacity and
  allocatable.
- Devices are integers. The API server refuses `500m`, and the scheduler
  waits for a Pod that asks for more than is free.
- Unhealthy lowers allocatable and leaves capacity alone. A running Pod
  keeps its devices.
- With the plugin gone, allocatable is 0. A Pod the scheduler placed waits.
  A Pod placed by name is rejected on admission and stays rejected.

The next part of this chapter runs the same questions against DRA, where the
scheduler and the driver share the work.


### Part B: operating a DRA driver

[Chapter 12.02](02-gpus-and-accelerators.md) gave you the claim and the
device class. Part B runs the driver that answers them. You install it,
follow one claim from creation to release, then switch the driver off and
see what the cluster does while it is gone. The first walk-through of the
chart and its install is in 12.02. This part does not repeat it.

The steps below run on the same kind cluster as Part A. The worker node is
`p12-11-dp-worker`. `$NSD` is the namespace the driver runs in, `$NS` the
namespace for claims and Pods, and `$NSA` the admin-access namespace.

#### Step 9: the driver registers

The driver is installed from its Helm chart, referenced by OCI digest
rather than by a tag. The digest is `sha256:5f91e55b...`, the same chart
digest [12.02](02-gpus-and-accelerators.md) uses. The driver image is
pinned by digest too, `sha256:c1488eb5...`, the index digest checked on
2026-12-12. The install passes the image tag from `$DRIVER_IMAGE_TAG` and
sets `kubeletPlugin.numDevices=2`. The chart defaults to eight devices per
node, and the lab asks for two.

Two namespaces come first. The driver's kubelet plugin mounts three
`hostPath` directories from the node: the kubelet's plugin registry, its
plugins directory and `/var/run/cdi`, where the driver writes CDI specs, and
it runs as root. Baseline and `restricted` both forbid `hostPath` volumes, so
the namespace enforces `privileged` and still audits and warns at
`restricted`. Its entry in the exceptions registry gives the reason. As in
step 4, it is created and labelled with its name written out:

```bash
kubectl create namespace p12-11-dra-driver && kubectl label namespace p12-11-dra-driver \
  pod-security.kubernetes.io/enforce=privileged \
  pod-security.kubernetes.io/audit=restricted \
  pod-security.kubernetes.io/warn=restricted --overwrite
```

<!-- gate: output -->
```text
namespace/p12-11-dra-driver created
namespace/p12-11-dra-driver labeled
```

Unlike the other namespaces, `p12-11-dra-driver` has no default-deny
NetworkPolicy. The kubelet plugin talks to the API server, which it needs to
publish its ResourceSlices, so a deny would need an explicit egress allow.
The lab wrote none and did not test the driver under a deny. A cluster of
your own should have one, tested. The claims and the Pods that use them live
in a separate namespace at `restricted`:

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: p12-11-dra
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
---
apiVersion: v1
kind: ServiceAccount
metadata: {name: lab, namespace: p12-11-dra}
automountServiceAccountToken: false
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny, namespace: p12-11-dra}
spec:
  podSelector: {}
  policyTypes: [Ingress, Egress]
```

The script sets the pins like this, and the chart and the image are the
ones 12.02 uses:

```sh
CHART=oci://registry.k8s.io/dra-example-driver/charts/dra-example-driver
CHART_DIGEST=sha256:5f91e55ba97d985b12567c5cba90b15da8f23f507ac11f2ae20f75cd90d7f417 # chart 0.5.0
DRIVER_IMAGE_TAG='v0.5.0@sha256:c1488eb51e086bd6b885a667c7d059382844e54e5917a71bcf734c04edfbb62f'
```

The chart's defaults run the plugin container with `privileged: true`. The
chart exposes the container's `securityContext` as
`kubeletPlugin.containers.plugin.securityContext` and the Pod's as
`kubeletPlugin.podSecurityContext` ([values.yaml][values]), so the lab
lowers what it can. It sets `privileged` to false, sets
`allowPrivilegeEscalation` to false, drops every capability and gives the
Pod the `RuntimeDefault` seccomp profile. The driver started and registered
with these values, so the example driver does not need a privileged
container on this kind node. That is a result for this demo driver. A
vendor's driver may need the privilege, for example to manage a device
node, and the lab did not test one. The container still runs as root,
because it writes into root-owned host directories, so `runAsNonRoot` stays
unset.

```bash
helm install dra-example-driver "$CHART@$CHART_DIGEST" -n "$NSD" \
  --set image.tag="$DRIVER_IMAGE_TAG" --set kubeletPlugin.numDevices=2 \
  --set kubeletPlugin.containers.plugin.securityContext.privileged=false \
  --set kubeletPlugin.containers.plugin.securityContext.allowPrivilegeEscalation=false \
  --set 'kubeletPlugin.containers.plugin.securityContext.capabilities.drop={ALL}' \
  --set kubeletPlugin.podSecurityContext.seccompProfile.type=RuntimeDefault \
  --wait --timeout 300s 2>&1 | grep -E '^(NAME|STATUS|REVISION|Error)'
```

The `grep` at the end keeps the status lines and any line that starts
with `Error`. `--wait` returns once the release is ready, and the 300
second timeout is the lab's own limit. The script then waits quietly for
the DaemonSet's rollout before it reads anything, so the next command does
not catch the Pod while it is still starting.

<!-- gate: output -->

```text
NAME: dra-example-driver
NAMESPACE: p12-11-dra-driver
STATUS: deployed
REVISION: 1
```

Next, list the driver Pods with the node each one landed on. The lab
prints the name, the ready count, the status and the node.

```bash
kubectl get pods -n "$NSD" -o wide --no-headers | awk '{print $1, $2, $3, $7}'
```

<!-- gate: output -->

```text
dra-example-driver-kubeletplugin-sfblf 1/1 Running p12-11-dp-worker
```

There is one kubelet plugin Pod, on the worker, and it is ready. The
plugin does two jobs on the node. It serves its own gRPC socket, where the
kubelet calls it to prepare and unprepare devices for a claim. It also
registers that socket with the kubelet through a second socket, the
registration socket. The lab lists both directories on the worker node
with `ls`, where `$D` is the driver name `gpu.example.com`.

```bash
docker exec "$W" ls /var/lib/kubelet/plugins_registry /var/lib/kubelet/plugins/$D
```

<!-- gate: output -->

```text
/var/lib/kubelet/plugins/gpu.example.com:
dra-15d664b7-54b6-4079-8e72-7b5d6448c228.sock

/var/lib/kubelet/plugins_registry:
gpu.example.com-15d664b7-54b6-4079-8e72-7b5d6448c228-reg.sock
```

The kubelet reads the registration socket in `plugins_registry` and
finds the plugin's own socket in `plugins/gpu.example.com`. The
`ls` output shows both: the plugin socket under the driver's name and the
`-reg.sock` file the kubelet picks up. The two sockets share one generated
ID in their names, so you can match them when you debug a node.

The driver also publishes what it owns as ResourceSlice objects. The lab
prints one line per slice: the driver, the node, the pool, the pool
generation, the number of slices in the pool and the device names.

```bash
kubectl get resourceslices -o json | jq -c '.items[] | {driver: .spec.driver, node: .spec.nodeName, pool: .spec.pool.name, generation: .spec.pool.generation, slices: .spec.pool.resourceSliceCount, devices: [.spec.devices[].name]}'
```

<!-- gate: output -->

```text
{"driver":"gpu.example.com","node":"p12-11-dp-worker","pool":"p12-11-dp-worker","generation":1,"slices":1,"devices":["gpu-0","gpu-1"]}
```

Three things in that line matter for the rest of the chapter.

- The pool is named after the node, `p12-11-dp-worker`. Every device on
  the node sits in that one pool, which is what the claim's allocation
  refers to later.
- The generation is `1`. Step 11 shows the generation still at `1` while
  the driver is off, and again after it returns. The published slice did
  not change while the driver was away.
- Two devices, `gpu-0` and `gpu-1`, are published in one slice. The lab
  asked for two with `numDevices=2`, so the numbers here come from the
  install, not from a default.

The ResourceSlice is the scheduler's view of the node. The scheduler
allocates from slices, and the kubelet and the driver then coordinate by
gRPC to prepare the device for a Pod. The full order of those steps is in
the [How DRA works][hdw] page.

#### Step 10: a claim through a Pod's life

A claim is a request. It names a device class and asks for one device.
The claim below asks for one device from the `gpu.example.com` class. It
has no node in it and nothing about a Pod. The scheduler fills in the rest
when a Pod uses it.

```yaml
apiVersion: resource.k8s.io/v1
kind: ResourceClaim
metadata: {name: one-gpu, namespace: p12-11-dra}
spec:
  devices:
    requests:
      - name: gpu
        exactly:
          deviceClassName: gpu.example.com
```

A ResourceClaim has no containers, so the baseline from
[01.01][c01] applies to the Pod that uses it, not to the claim. The Pod is
`claim-pod`. It names the claim in its `resourceClaims` list, points its
container at that entry under `resources.claims`, and carries the baseline
in full. The other Pods in Part B differ from it only in their names and
in the claim or template they name.

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: claim-pod
  namespace: p12-11-dra
spec:
  serviceAccountName: lab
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
      command: ["sh", "-c", "env | grep -E '^(FAKE_GPU|GPU_|DRA_)' | sort; trap 'exit 0' TERM; sleep 3600 & wait"]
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
    - {name: gpu, resourceClaimName: one-gpu}
```

Create the claim, then read its status. The lab prints the status with
`jq`, so the empty status shows as `{}`.

```bash
kubectl apply -f claim.yaml
kubectl get resourceclaim one-gpu -n "$NS" -o json | jq -c '{status: .status}'
```

<!-- gate: output -->

```text
resourceclaim.resource.k8s.io/one-gpu created
{"status":{}}
```

Before any Pod uses the claim, its status is `{}`. Nothing is allocated and
nothing is reserved. The claim exists, and the scheduler has not yet chosen
a device for it.

Now apply the Pod that uses the claim and wait for it to become ready. The
lab then prints the claim's status, then the Pod's log.

```bash
kubectl apply -f claim-pod.yaml && kubectl wait pod/claim-pod -n "$NS" --for=condition=Ready --timeout=120s
kubectl get resourceclaim one-gpu -n "$NS" -o json | jq '.status'
kubectl logs claim-pod -n "$NS"
```

<!-- gate: output -->

```text
pod/claim-pod created
pod/claim-pod condition met
{
  "allocation": {
    "allocationTimestamp": "2026-12-15T19:36:35Z",
    "devices": {
      "results": [
        {
          "device": "gpu-0",
          "driver": "gpu.example.com",
          "pool": "p12-11-dp-worker",
          "request": "gpu"
        }
      ]
    },
    "nodeSelector": {
      "nodeSelectorTerms": [
        {
          "matchFields": [
            {
              "key": "metadata.name",
              "operator": "In",
              "values": [
                "p12-11-dp-worker"
              ]
            }
          ]
        }
      ]
    }
  },
  "reservedFor": [
    {
      "name": "claim-pod",
      "resource": "pods",
      "uid": "22239de8-5051-42e8-9b61-0024db9938c8"
    }
  ]
}
DRA_ADMIN_ACCESS=false
DRA_RESOURCE_DRIVER_NAME=gpu.example.com
GPU_DEVICE_0=gpu-0
GPU_DEVICE_0_SHARING_STRATEGY=TimeSlicing
GPU_DEVICE_0_TIMESLICE_INTERVAL=Default
GPU_DEVICE_GPU_0_RESOURCE_CLAIM=ed683ad5-2eff-4f15-9603-1cc12c8b7067
```

Once the Pod runs, the claim's status is no longer empty. Read the block
from the top.

- `allocation` records the decision. The scheduler chose `gpu-0` from the
  `p12-11-dp-worker` pool for the request named `gpu`.
- `nodeSelector` pins the claim to one node. Any Pod that uses this claim
  must run on `p12-11-dp-worker`.
- `reservedFor` lists the Pod that uses the claim, by name, resource and
  UID. The reservation is what keeps the allocation in place while the Pod
  lives. The [dra-api][api] page says `status.reservedFor` holds at most
  256 entries, so at most 256 Pods can share one claim.

The lines after the JSON come from the Pod's log. The driver set up the
device for the container, and the container printed the environment it
received. `GPU_DEVICE_0=gpu-0` names the device the container sees.
`GPU_DEVICE_0_SHARING_STRATEGY=TimeSlicing` shows the sharing mode the
driver chose for it.

Now delete the Pod, and check the claim again. The lab uses `--wait=true`,
so the command returns only after the Pod is gone, and it times the delete
with the shell's `time`, to have a number to compare with step 11. It then
reads the claim's allocation and reservation.

```bash
TIMEFORMAT='the delete took %Rs'; time kubectl delete pod claim-pod -n "$NS" --wait=true
kubectl get resourceclaim one-gpu -n "$NS" -o json | jq -c '{allocated: (.status.allocation != null), reservedFor: .status.reservedFor}'
```

<!-- gate: output -->

```text
pod "claim-pod" deleted from p12-11-dra namespace
the delete took 8.472s
{"allocated":false,"reservedFor":null}
```

The claim is released. It is not allocated and it has no reservation. The
claim object itself still exists, and only the allocation and the
reservation were cleared. With the driver running, the delete took 8.5
seconds. Keep that number for step 11.

The claim object is not needed again, so delete it. The script does this as
well, and a reader typing by hand must too, because step 11 starts from a
cluster with no claims:

```bash
kubectl delete resourceclaim one-gpu -n "$NS" --wait=true
```

<!-- gate: output -->

```text
resourceclaim.resource.k8s.io "one-gpu" deleted from p12-11-dra namespace
```

In short: the status is `{}` before a Pod uses the claim, it holds an
allocation and a reservation while the Pod runs, and both are cleared once
the Pod is deleted.

#### Step 11: when the driver goes away

This step checks what the cluster does when the driver is absent. It covers
four things: a plain delete of a running Pod had not finished 45 seconds
after it, a forced delete releases the claim at once, the driver's slices
stay in place, and the claim is clean once the driver comes back.

**Deliberate: switch the driver off.** First, create a claim and a Pod that
hold a device while the driver is still running. The Pod is `held-pod`. Wait
for it to become ready, then switch the driver off with a `kubectl patch`.
The patch adds a
`nodeSelector` to the DaemonSet, a label that no node carries, so the
DaemonSet schedules no kubelet plugin Pods.

```bash
kubectl apply -f held.yaml -f held-pod.yaml && kubectl wait pod/held-pod -n "$NS" --for=condition=Ready --timeout=120s
kubectl patch daemonset dra-example-driver-kubeletplugin -n "$NSD" -p "$OFF"
```

<!-- gate: output -->

```text
resourceclaim.resource.k8s.io/held-gpu created
pod/held-pod created
pod/held-pod condition met
Warning: would violate PodSecurity "restricted:latest": restricted volume types (volumes "plugins-registry", "plugins", "cdi" use restricted volume type "hostPath"), runAsNonRoot != true (pod or container "plugin" must set securityContext.runAsNonRoot=true)
daemonset.apps/dra-example-driver-kubeletplugin patched
```

The warning is the Pod Security admission check on the driver's Pod
template. With the settings from step 9, only two things are left for it to
name: the `hostPath` volumes for the kubelet's plugin and registry
directories, and the missing `runAsNonRoot`. That Pod does not meet the
`restricted` level that the baseline asks for. It is the third manifest in
this chapter outside the baseline, after the step 4 DaemonSet and the step 5
Job, and unlike them it comes from the chart, not from a file shown here.
The warning is not an error, and the patch went through.

The `$OFF` value is this patch body:
`{"spec":{"template":{"spec":{"nodeSelector":{"p12-11/driver":"off"}}}}}`.
The return step below removes the `nodeSelector` entry at `p12-11/driver`,
which is the entry that patch added.

With the patch in place, check the driver Pods and the slices. The lab
counts the Pods, then prints the slices again.

```bash
kubectl get pods -n "$NSD" --no-headers | wc -l
kubectl get resourceslices -o json | jq -c '.items | map({pool: .spec.pool.name, generation: .spec.pool.generation, devices: (.spec.devices | length)})'
```

<!-- gate: output -->

```text
No resources found in p12-11-dra-driver namespace.
0
[{"pool":"p12-11-dp-worker","generation":1,"devices":2}]
```

Zero driver Pods run, and the namespace has none. The ResourceSlice is still
there. Its pool is the same one from step 9, at generation `1`, with two
devices. Taking the driver away did not remove what it published. The
slice stays in place, and the claim held by `held-pod` still points to
`gpu-0` on the node.

**Deliberate: delete the running Pod while no driver can unprepare its
claim.** Delete it without `--force`. The command returns at once because
the delete is set to `--wait=false`. Then `kubectl wait --for=delete` waits
up to 45 seconds, which is longer than the Pod's default 30 second
termination grace period. The lab then reads the Pod's phase and whether it
has a deletion timestamp, and then the claim.

```bash
kubectl delete pod held-pod -n "$NS" --wait=false
kubectl wait --for=delete pod/held-pod -n "$NS" --timeout=45s
kubectl get pod held-pod -n "$NS" -o json | jq -c '{phase: .status.phase, deletionTimestamp: (.metadata.deletionTimestamp != null)}'
kubectl get resourceclaim held-gpu -n "$NS" -o json | jq -c '{allocated: (.status.allocation != null), reservedFor: [.status.reservedFor[]? | .name]}'
```

<!-- gate: output -->

```text
pod "held-pod" deleted from p12-11-dra namespace
error: timed out waiting for the condition on pods/held-pod
{"phase":"Running","deletionTimestamp":true}
{"allocated":true,"reservedFor":["held-pod"]}
```

The wait timed out. Forty-five seconds after the delete, past the 30 second
grace period, the Pod is still `Running` and has a deletion timestamp. The
API server has accepted the delete, but the Pod has not gone. The claim is
still allocated and still reserved for `held-pod`. In step 10 the same kind
of delete finished in 8.5 seconds with the driver running. The lab did not
read the kubelet's log at this point, so the
cause is inferred from the state: the Pod's teardown is probably waiting on
the node for a driver that is not there to unprepare the claim. The lab did
not rule out another cause.

**Deliberate: force the delete.** A forced delete ends that wait from the API
side. The lab uses `--force --grace-period=0`, then reads the claim again.
The warning that `kubectl` prints is part of the output, and it is the
important part of this step.

```bash
kubectl delete pod held-pod -n "$NS" --force --grace-period=0
kubectl get resourceclaim held-gpu -n "$NS" -o json | jq -c '{allocated: (.status.allocation != null), reservedFor: [.status.reservedFor[]? | .name]}'
```

<!-- gate: output -->

```text
Warning: Immediate deletion does not wait for confirmation that the running resource has been terminated. The resource may continue to run on the cluster indefinitely.
pod "held-pod" force deleted from p12-11-dra namespace
{"allocated":false,"reservedFor":[]}
```

The claim is released at once. Its allocation is gone, and `reservedFor` is
empty. From the API server's side, the device is free. `kubectl` says what
the force delete does not promise: it does not wait for confirmation that
the workload has stopped.

The lab does not show what happened on the node. It did not check whether
the container stopped, and it did not look for an unprepare call from the
kubelet to the driver. The driver was off, so any such call had nothing to
answer it. If you need to know that the device was released on the node,
check the kubelet and the containers on the worker, not the claim.

Now bring the driver back. Remove the `nodeSelector` entry that the patch
added. The path uses `~1` to escape the slash in the label key. Then wait
for the rollout to finish.

```bash
kubectl patch daemonset dra-example-driver-kubeletplugin -n "$NSD" --type=json -p '[{"op":"remove","path":"/spec/template/spec/nodeSelector/p12-11~1driver"}]'
kubectl -n "$NSD" rollout status ds/dra-example-driver-kubeletplugin --timeout=120s
```

<!-- gate: output -->

```text
Warning: would violate PodSecurity "restricted:latest": restricted volume types (volumes "plugins-registry", "plugins", "cdi" use restricted volume type "hostPath"), runAsNonRoot != true (pod or container "plugin" must set securityContext.runAsNonRoot=true)
daemonset.apps/dra-example-driver-kubeletplugin patched
Waiting for daemon set "dra-example-driver-kubeletplugin" rollout to finish: 0 of 1 updated pods are available...
daemon set "dra-example-driver-kubeletplugin" successfully rolled out
```

The rollout finished with one plugin Pod available on the worker. The
warning is the same admission check as before. Once the driver is back,
check the claim and the slices together.

```bash
kubectl get resourceclaim held-gpu -n "$NS" -o json | jq -c '{allocated: (.status.allocation != null), reservedFor: [.status.reservedFor[]? | .name]}'
kubectl get resourceslices -o json | jq -c '.items | map({pool: .spec.pool.name, generation: .spec.pool.generation, devices: (.spec.devices | length)})'
```

<!-- gate: output -->

```text
{"allocated":false,"reservedFor":[]}
[{"pool":"p12-11-dp-worker","generation":1,"devices":2}]
```

The claim is clean. It has no allocation and no reservation, so nothing is
held from the force-deleted Pod. The slice is the one from step 9, still at
generation `1` with two devices. The driver came back and found its state
unchanged. The claim has no more use, so the lab deletes it before the next
step, and a reader should too:

```bash
kubectl delete resourceclaim held-gpu -n "$NS" --wait=true
```

<!-- gate: output -->

```text
resourceclaim.resource.k8s.io "held-gpu" deleted from p12-11-dra namespace
```

What this step shows, in order:

- A claim keeps its allocation and reservation while a Pod with a deletion
  timestamp still exists on the node. With the driver gone, the plain delete
  had not finished after 45 seconds and did not release the claim. The
  cause is inferred.
- A force delete releases the claim at once from the API side. It does not
  prove anything about the node.
- A ResourceSlice survives a driver outage. The pool keeps its generation,
  and the devices stay published.

For the rules the scheduler and the kubelet follow when a Pod names a node
directly, see the [How DRA works][hdw] page. A Pod that sets
`spec.nodeName` skips the scheduler, so the claim must already be allocated
for the kubelet to run it.


#### Step 12: admin access

Admin access lets a request see a device that another claim already holds.
A monitoring Pod needs that. The request sets `adminAccess: true`. The docs
mark the field stable since v1.36 and enabled by default, in
[the DRA API reference][api].

The namespace must carry the label `resource.kubernetes.io/admin-access:
true`. Whoever can set that label can open admin access in the namespace, so
treat it as a privileged permission.

The lab starts a worker that holds `gpu-0`. It then tries an admin claim in a
namespace without the label, and last it runs a monitor in a namespace with
it. The monitor's namespace, `p12-11-admin`, is restricted like the others
and carries the label. Whoever can label a namespace this way decides who
may see every device on the node, so keep the label to the one namespace
that needs it:

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: p12-11-admin
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
    resource.kubernetes.io/admin-access: "true"
---
apiVersion: v1
kind: ServiceAccount
metadata: {name: lab, namespace: p12-11-admin}
automountServiceAccountToken: false
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny, namespace: p12-11-admin}
spec:
  podSelector: {}
  policyTypes: [Ingress, Egress]
```

The worker asks for one device through a claim template. Its Pod is the
`claim-pod` template with `resourceClaimTemplateName: one-gpu` in place of
the claim name. Start the worker and read its log:

```yaml
apiVersion: resource.k8s.io/v1
kind: ResourceClaimTemplate
metadata: {name: one-gpu, namespace: p12-11-dra}
spec:
  spec:
    devices:
      requests:
        - name: gpu
          exactly:
            deviceClassName: gpu.example.com
```

```bash
kubectl apply -f tmpl.yaml -f worker.yaml && kubectl wait pod/worker -n "$NS" --for=condition=Ready --timeout=120s
kubectl logs worker -n "$NS"
```

<!-- gate: output -->
```text
resourceclaimtemplate.resource.k8s.io/one-gpu created
pod/worker created
pod/worker condition met
DRA_ADMIN_ACCESS=false
DRA_RESOURCE_DRIVER_NAME=gpu.example.com
GPU_DEVICE_0=gpu-0
GPU_DEVICE_0_SHARING_STRATEGY=TimeSlicing
GPU_DEVICE_0_TIMESLICE_INTERVAL=Default
GPU_DEVICE_GPU_0_RESOURCE_CLAIM=23a65713-ca7b-4faa-ad2b-eb49e5b3642d
```

The worker's log shows one device, `gpu-0`, and `DRA_ADMIN_ACCESS=false`.

**Deliberate: adminAccess in a namespace without the label is refused.**
The next claim template, named `all-gpus` and created in `p12-11-dra`, is
refused because that namespace has no admin-access label. It has no Pod
spec, so the [baseline][baseline] applies to the Pods that use it rather
than to the template. This is the part of it that matters, the request
under `spec.spec.devices`:

```yaml
requests:
  - name: gpu
    exactly:
      deviceClassName: gpu.example.com
      allocationMode: All
      adminAccess: true
```

A server-side dry run asks the API server to check the object without saving
it:

```bash
kubectl apply --dry-run=server -f admin-bad.yaml
```

<!-- gate: output -->
```text
The ResourceClaimTemplate "all-gpus" is invalid: spec.devices.requests[0].adminAccess: Forbidden: admin access to devices requires the `resource.kubernetes.io/admin-access: true` label on the containing namespace
```

The fix is the label on the namespace, not on the claim. Next, the lab checks
the label on the admin namespace and runs the monitor. Its template is the
`all-gpus` template above, created in `p12-11-admin`, and its Pod is the
`claim-pod` template with `resourceClaimTemplateName: all-gpus`:

```bash
kubectl get namespace "$NSA" -o jsonpath='{.metadata.labels.resource\.kubernetes\.io/admin-access}{"\n"}'
kubectl apply -f admin-tmpl.yaml -f monitor.yaml && kubectl wait pod/monitor -n "$NSA" --for=condition=Ready --timeout=120s
kubectl logs monitor -n "$NSA"
kubectl get resourceclaim -n "$NSA" -o json | jq -c '.items[] | {adminAccess: [.status.allocation.devices.results[] | {device, adminAccess}]}'
```

<!-- gate: output -->
```text
true
```

<!-- gate: output -->
```text
resourceclaimtemplate.resource.k8s.io/all-gpus created
pod/monitor created
pod/monitor condition met
```

<!-- gate: output -->
```text
DRA_ADMIN_ACCESS=true
DRA_RESOURCE_DRIVER_NAME=gpu.example.com
GPU_DEVICE_0=gpu-0
GPU_DEVICE_0_SHARING_STRATEGY=TimeSlicing
GPU_DEVICE_0_TIMESLICE_INTERVAL=Default
GPU_DEVICE_1=gpu-1
GPU_DEVICE_1_SHARING_STRATEGY=TimeSlicing
GPU_DEVICE_1_TIMESLICE_INTERVAL=Default
GPU_DEVICE_GPU_0_RESOURCE_CLAIM=02bb921b-6718-47c0-a0e0-fe12f73b4dcf
GPU_DEVICE_GPU_1_RESOURCE_CLAIM=02bb921b-6718-47c0-a0e0-fe12f73b4dcf
```

<!-- gate: output -->
```text
{"adminAccess":[{"device":"gpu-0","adminAccess":true},{"device":"gpu-1","adminAccess":true}]}
```

The monitor sees `gpu-0`, which the worker holds, and `gpu-1`, which it does
not. Both results carry `adminAccess: true`. The worker is still Running
later in the same run, so the admin claim did not take its device. Admin
access is a monitoring tool. Give the Pod that holds it the same baseline
as any other workload.

Delete the monitor before step 13. The script does, so that the preview in
step 13 counts the worker's device and nothing else. The lab did not run
that preview with the monitor in place, and its admin claim names both
devices.

```bash
kubectl delete pod monitor -n "$NSA" --wait=true
```

<!-- gate: output -->
```text
pod "monitor" deleted from p12-11-admin namespace
```

#### Step 13: device taints and tolerations

A DeviceTaintRule marks devices, and the taint reaches the claims and Pods
that use them. The [device taints page][device-taints] gives three effects.
`None` only reports. `NoSchedule` blocks new Pods, and a matching toleration
lets a Pod through. `NoExecute` also evicts Pods that are running, and the
device taint eviction controller in kube-controller-manager does the
eviction. Tolerations go on the claim's request, and admin access is not
exempt.

The rule selects every device of `gpu.example.com`. It starts with effect
`None`. One precondition: the preview below counts one allocated device only
because `worker` is the sole Pod holding a claim, so the monitor from step 12
had to go first:

```yaml
apiVersion: resource.k8s.io/v1
kind: DeviceTaintRule
metadata:
  name: p12-11-maintenance
spec:
  deviceSelector:
    driver: gpu.example.com
  taint:
    key: example.com/maintenance
    value: "true"
    effect: None
```

```bash
kubectl apply -f taint.yaml
kubectl get devicetaintrule p12-11-maintenance -o jsonpath='{.status.conditions[0].message}{"\n"}'
```

<!-- gate: output -->
```text
devicetaintrule.resource.k8s.io/p12-11-maintenance created
```

<!-- gate: output -->
```text
2 published devices selected. 1 allocated device selected. 1 pod would be evicted in 1 namespace if the effect was NoExecute. This information will not be updated again. Recreate the DeviceTaintRule to trigger an update.
```

The message is a preview. It counts two published devices, one allocated
device, and one Pod that `NoExecute` would evict. It will not update, so you
recreate the rule to refresh it.

**Deliberate: the `NoSchedule` taint.** Next the effect becomes `NoSchedule`.
The lab applies a Pod named `blocked` and reads its scheduling result and
the phase of the worker:

```bash
kubectl patch devicetaintrule p12-11-maintenance --type=merge -p '{"spec":{"taint":{"effect":"NoSchedule"}}}'
kubectl apply -f blocked.yaml
kubectl wait pod/blocked -n "$NS" --for=jsonpath='{.status.conditions[?(@.type=="PodScheduled")].reason}'=Unschedulable --timeout=60s
kubectl get events -n "$NS" --field-selector involvedObject.name=blocked,reason=FailedScheduling -o jsonpath='{.items[0].message}{"\n"}'
kubectl get pod worker -n "$NS" -o jsonpath='{.status.phase}{"\n"}'
```

<!-- gate: output -->
```text
devicetaintrule.resource.k8s.io/p12-11-maintenance patched
pod/blocked created
pod/blocked condition met
0/2 nodes are available: 1 cannot allocate all claims, 1 node(s) had untolerated taint(s). preemption: 0/2 nodes are available: 2 Preemption is not helpful for scheduling.
Running
```

The worker keeps running, because `NoSchedule` acts only on new Pods. The
`blocked` Pod waits with a `FailedScheduling` event, which is the first place
to look when a Pod waits on a tainted device.

Now a claim that tolerates the taint. The template is complete. The toleration
matches the taint key and the `NoSchedule` effect:

```yaml
apiVersion: resource.k8s.io/v1
kind: ResourceClaimTemplate
metadata: {name: tolerant-gpu, namespace: p12-11-dra}
spec:
  spec:
    devices:
      requests:
        - name: gpu
          exactly:
            deviceClassName: gpu.example.com
            tolerations:
              - {key: example.com/maintenance, operator: Exists, effect: NoSchedule}
```

```bash
kubectl apply -f tolerant-tmpl.yaml -f tolerant.yaml && kubectl wait pod/tolerant -n "$NS" --for=condition=Ready --timeout=120s
kubectl get pods -n "$NS" --no-headers | awk '{print $1, $2, $3}'
```

<!-- gate: output -->
```text
resourceclaimtemplate.resource.k8s.io/tolerant-gpu created
pod/tolerant created
pod/tolerant condition met
blocked 0/1 Pending
tolerant 1/1 Running
worker 1/1 Running
```

The claim with the toleration passed the `NoSchedule` check, and the claim
without it did not.

**Deliberate: the `NoExecute` taint.** The last effect is `NoExecute`, which
implies `NoSchedule` and also evicts the Pods that are already running on
the devices. The toleration in `tolerant-gpu` names the effect `NoSchedule`,
so it does not cover `NoExecute`, and the lab expects `tolerant` to be
evicted along with `worker`. The patch comes first. Then the lab waits for
both Pods to be deleted, waits for the rule's `EvictionInProgress` condition
to become false, and prints that condition:

```bash
kubectl patch devicetaintrule p12-11-maintenance --type=merge -p '{"spec":{"taint":{"effect":"NoExecute"}}}'
kubectl wait pod/worker pod/tolerant -n "$NS" --for=delete --timeout=90s
kubectl wait --for=condition=EvictionInProgress=false devicetaintrule/p12-11-maintenance --timeout=90s
kubectl get devicetaintrule p12-11-maintenance -o json | jq -c '.status.conditions[] | select(.type == "EvictionInProgress") | {type, status, reason, message}'
```

<!-- gate: output -->
```text
devicetaintrule.resource.k8s.io/p12-11-maintenance patched
pod/worker condition met
pod/tolerant condition met
devicetaintrule.resource.k8s.io/p12-11-maintenance condition met
{"type":"EvictionInProgress","status":"False","reason":"Completed","message":"2 pods evicted since starting the controller."}
```

Both Pods were evicted: `kubectl wait` reported each one, the rule's status
counts two evictions, and the listing in the next command shows that no Pod
is left. The `tolerant` Pod was not protected, because its
toleration was limited to `NoSchedule`. A toleration that covers `NoExecute`
names that effect, and it can delay the eviction with `tolerationSeconds`.
This one was not run:

```yaml
tolerations:
  - {key: example.com/maintenance, operator: Exists, effect: NoExecute, tolerationSeconds: 300}
```

Read the `EvictionInProgress` condition, as the device taints page does, and
not the first message in the status. While the controller is evicting, the
message reads like `1 pod needs to be evicted in 1 namespace.`, and an
earlier recording of this lab read that wording after the Pod was already
gone. The in-progress wording lags, and the condition is the signal.

Before the rule goes, delete `blocked`. It is still Pending, and it could
claim a device the moment the taint is gone. The lab then deletes the rule
and lists the Pods:

```bash
kubectl delete pod blocked -n "$NS" --wait=false
kubectl delete devicetaintrule p12-11-maintenance
kubectl get pods -n "$NS" --no-headers | awk '{print $1, $2, $3}'
```

<!-- gate: output -->
```text
pod "blocked" deleted from p12-11-dra namespace
devicetaintrule.resource.k8s.io "p12-11-maintenance" deleted
No resources found in p12-11-dra namespace.
```

For maintenance, start with `None` and read the count. Use `NoSchedule` to
stop new work while running Pods finish. Use `NoExecute` only when the device
must empty now, because it deletes the Pods.

#### Step 14: partitionable devices and consumable capacity

Partitionable devices let a driver publish several devices that map to the
same parts of one physical device. The driver lists the shared parts as
counter sets, and each device says how many counters it uses. The
[DRA features page][dra-features] describes the model. The lab upgrades the
example driver twice in this step. Each `helm` command pins the chart by
digest, as [chapter 12.02][c12] does. Set `CHART` and `CHART_DIGEST` as
the script does.

```bash
helm upgrade dra-example-driver "$CHART@$CHART_DIGEST" -n "$NSD" --reuse-values --set kubeletPlugin.gpuPartitions=2 --wait --timeout 240s 2>&1 | grep -E '^(STATUS|REVISION|Error)'
kubectl get resourceslices -o json | jq -c '.items[] | {pool: .spec.pool.name, generation: .spec.pool.generation, counterSets: [.spec.sharedCounters[]?.name], devices: [.spec.devices[]?.name]}'
kubectl get resourceslices -o json | jq -c '[.items[].spec.devices[]? | select(.name == "gpu-0-partition-0")][0] | {name, consumesCounters}'
```

<!-- gate: output -->
```text
STATUS: deployed
REVISION: 2
```

<!-- gate: output -->
```text
{"pool":"p12-11-dp-worker","generation":2,"counterSets":["gpu-0-counters","gpu-1-counters"],"devices":[]}
{"pool":"p12-11-dp-worker","generation":2,"counterSets":[],"devices":["gpu-0-partition-0","gpu-0-partition-1","gpu-0-full","gpu-1-partition-0","gpu-1-partition-1","gpu-1-full"]}
{"name":"gpu-0-partition-0","consumesCounters":[{"counterSet":"gpu-0-counters","counters":{"compute":{"value":"50"},"memory":{"value":"40Gi"}}}]}
```

The pool is now generation 2, and it has two slices. With partitions, one
slice holds the shared counters and no devices, and the other holds the
devices that consume them. The counter sets are `gpu-0-counters` and
`gpu-1-counters`. The partition `gpu-0-partition-0` takes `50` of the compute
counter and `40Gi` of the memory counter in `gpu-0-counters`. The whole device,
`gpu-0-full`, sits in the same pool.

The lab allocates one partition and runs a Pod on it. Two claims select
device 0 by a CEL expression on its `index` attribute, one for a partition
and one for the whole device. Each Pod is the `claim-pod` template naming
its claim:

```yaml
apiVersion: resource.k8s.io/v1
kind: ResourceClaim
metadata: {name: part, namespace: p12-11-dra}
spec:
  devices:
    requests:
      - name: gpu
        exactly:
          deviceClassName: gpu.example.com
          selectors:
            - cel:
                expression: "device.attributes['gpu.example.com'].index == 0 && 'partition' in device.attributes['gpu.example.com']"
---
apiVersion: resource.k8s.io/v1
kind: ResourceClaim
metadata: {name: whole, namespace: p12-11-dra}
spec:
  devices:
    requests:
      - name: gpu
        exactly:
          deviceClassName: gpu.example.com
          selectors:
            - cel:
                expression: "device.attributes['gpu.example.com'].index == 0 && !('partition' in device.attributes['gpu.example.com'])"
```

```bash
kubectl apply -f partition.yaml -f part-pod.yaml && kubectl wait pod/part-pod -n "$NS" --for=condition=Ready --timeout=120s
kubectl get resourceclaim part -n "$NS" -o json | jq -c '[.status.allocation.devices.results[] | {device}]'
```

<!-- gate: output -->
```text
resourceclaim.resource.k8s.io/part created
resourceclaim.resource.k8s.io/whole created
pod/part-pod created
pod/part-pod condition met
[{"device":"gpu-0-partition-0"}]
```

**Deliberate: ask for the whole device.** A second claim asks for the whole
of device 0 while one of its partitions is held:

```bash
kubectl apply -f whole-pod.yaml
kubectl wait pod/whole-pod -n "$NS" --for=jsonpath='{.status.conditions[?(@.type=="PodScheduled")].reason}'=Unschedulable --timeout=60s
kubectl get events -n "$NS" --field-selector involvedObject.name=whole-pod,reason=FailedScheduling -o jsonpath='{.items[0].message}{"\n"}'
```

<!-- gate: output -->
```text
pod/whole-pod created
pod/whole-pod condition met
0/2 nodes are available: 1 cannot allocate all claims, 1 node(s) had untolerated taint(s). preemption: 0/2 nodes are available: 2 Preemption is not helpful for scheduling.
```

The whole device is refused while its partition is held. The partition has
taken part of the counters that the whole device needs. The lab then removes
the waiting Pod and checks the claims:

```bash
kubectl delete pod whole-pod -n "$NS" --wait=false
kubectl get resourceclaim -n "$NS" --no-headers | awk '{print $1, $2}'
```

<!-- gate: output -->
```text
pod "whole-pod" deleted from p12-11-dra namespace
part allocated,reserved
whole pending
```

The partition claim stays allocated and reserved. The `whole` claim stays
pending, and nothing in the output frees device 0.

#### Step 14, continued: pod-resources for a DRA Pod

The [device plugin page][dp] describes the pod-resources API. It is a gRPC
service on a socket in the kubelet's root directory, and it lists the devices
each Pod holds. For a DRA Pod, the list has a `dynamicResources` entry with
the claim name and the CDI device names. The socket needs privileged access.
The lab reads it from the step 5 Job in `p12-11-plugin`, which runs as root
with a `hostPath` volume, and the API server warns about both. The Job has
the same name as the one from step 5, so delete the old one first. Without
that, `kubectl apply` reports the old Job unchanged and the log is the old
one.

```bash
kubectl -n "$NSP" delete job podres --wait=true
```

<!-- gate: output -->
```text
job.batch "podres" deleted from p12-11-plugin namespace
```

Then apply the Job again and read what it logs:

```bash
kubectl apply -f podres.yaml && kubectl -n "$NSP" wait --for=condition=complete job/podres --timeout=90s
kubectl -n "$NSP" logs job/podres | jq -c '.list.podResources[] | select(.name == "part-pod") | {name, containers: [.containers[] | {name, dynamicResources}]}'
```

<!-- gate: output -->
```text
Warning: would violate PodSecurity "restricted:latest": restricted volume types (volume "pod-resources" uses restricted volume type "hostPath"), runAsNonRoot != true (pod or container "podres" must set securityContext.runAsNonRoot=true), runAsUser=0 (pod must not set runAsUser=0)
job.batch/podres created
job.batch/podres condition met
{"name":"part-pod","containers":[{"name":"app","dynamicResources":[{"claimName":"part","claimNamespace":"p12-11-dra","claimResources":[{"cdiDevices":[{"name":"k8s.gpu.example.com/gpu=common"},{"name":"k8s.gpu.example.com/gpu=4446b431-ffa2-44d1-abac-7d6a73b361b9-gpu-0-partition-0"}],"driverName":"gpu.example.com","poolName":"p12-11-dp-worker","deviceName":"gpu-0-partition-0"}]}]}]}
```

The warning does not stop the Job. It reports what the Job would violate
under the cluster's default `warn` level. The access stays in its own
namespace and its own Job, so the restricted namespaces stay restricted.

The entry ties `part-pod` to the claim `part` and the device
`gpu-0-partition-0`. It gives two CDI names, `common` and one for the
partition. A count of devices cannot show that link.

#### Step 14, continued: consumable capacity

Consumable capacity lets several claims share one device. The
[feature-gate page][gates] lists it as beta and on by default from v1.36. The
example driver needs `gpuAllowMultipleAllocations` set to true. The third
revision of the driver sets partitions back to 0 and turns this on. First
remove the partition Pod and the two claims, as the script does. They hold
and ask for partitions of device 0, which the next revision removes from the
pool, and the lab did not run the upgrade with them in place:

```bash
kubectl delete pod part-pod -n "$NS" --wait=true
kubectl delete resourceclaim part whole -n "$NS" --wait=true
```

<!-- gate: output -->
```text
pod "part-pod" deleted from p12-11-dra namespace
resourceclaim.resource.k8s.io "part" deleted from p12-11-dra namespace
resourceclaim.resource.k8s.io "whole" deleted from p12-11-dra namespace
```

Then the upgrade:

```bash
helm upgrade dra-example-driver "$CHART@$CHART_DIGEST" -n "$NSD" --reuse-values --set kubeletPlugin.gpuPartitions=0 --set gpuAllowMultipleAllocations=true --wait --timeout 240s 2>&1 | grep -E '^(STATUS|REVISION|Error)'
kubectl get resourceslices -o json | jq -c '[.items[].spec.devices[] | select(.name == "gpu-0")][0] | {name, allowMultipleAllocations, memory: .capacity.memory}'
```

<!-- gate: output -->
```text
STATUS: deployed
REVISION: 3
```

<!-- gate: output -->
```text
{"name":"gpu-0","allowMultipleAllocations":true,"memory":{"requestPolicy":{"default":"80Gi","validRange":{"max":"80Gi","min":"1Gi","step":"1Gi"}},"value":"80Gi"}}
```

The device now allows several allocations. Its memory has a request policy
with a default of `80Gi` and a valid range of 1Gi to 80Gi in 1Gi steps. Two
claims each ask for 16Gi of memory and compute `20`. The second claim,
`share-b`, is the first with the name changed. Each Pod is the `claim-pod`
template naming its claim:

```yaml
apiVersion: resource.k8s.io/v1
kind: ResourceClaim
metadata: {name: share-a, namespace: p12-11-dra}
spec:
  devices:
    requests:
      - name: gpu
        exactly:
          deviceClassName: gpu.example.com
          selectors:
            - cel:
                expression: "device.attributes['gpu.example.com'].index == 0"
          capacity:
            requests: {memory: 16Gi, compute: "20"}
```

```bash
kubectl apply -f shared.yaml -f shared-b.yaml -f share-a-pod.yaml -f share-b-pod.yaml
kubectl wait pod/share-a pod/share-b -n "$NS" --for=condition=Ready --timeout=120s
kubectl get resourceclaim -n "$NS" -o json | jq -c '.items[] | {claim: .metadata.name, results: [.status.allocation.devices.results[] | {device, consumedCapacity}]}'
```

<!-- gate: output -->
```text
resourceclaim.resource.k8s.io/share-a created
resourceclaim.resource.k8s.io/share-b created
pod/share-a created
pod/share-b created
pod/share-a condition met
pod/share-b condition met
```

<!-- gate: output -->
```text
{"claim":"share-a","results":[{"device":"gpu-0","consumedCapacity":{"compute":"20","memory":"16Gi"}}]}
{"claim":"share-b","results":[{"device":"gpu-0","consumedCapacity":{"compute":"20","memory":"16Gi"}}]}
```

Both claims allocated `gpu-0`, and together they take 32Gi of the 80Gi and
40 of the 100 compute units.

The first run of this lab left `share-b` Pending. A claim that names no
compute takes the default of 100, the whole device, so the second claim had
nothing left to share. The demo names compute `20` in each claim, which is
why both Pods ran. The [demo manifests][demo] are in the example driver's
repository.

#### Step 15: footprint and cleanup

Before cleanup, the lab reads the memory use of both kind nodes and the
kernel's memory pressure file on the machine that runs it. These are single
readings:

```bash
docker stats --no-stream --format '{{.Name}}: {{.MemUsage}}' "$C-control-plane" "$W"
head -n 1 /proc/pressure/memory 2>/dev/null || echo 'PSI memory: not available on this host'
```

<!-- gate: output -->
```text
p12-11-dp-control-plane: 699.6MiB / 7.134GiB
p12-11-dp-worker: 207.9MiB / 7.134GiB
some avg10=0.00 avg60=0.03 avg300=0.23 total=1495080705
```

The control plane uses 699.6 MiB and the worker 207.9 MiB, about 910 MiB
together. The `avg` fields show the share of time tasks stalled on memory
over 10, 60 and 300 seconds. They read 0.00, 0.03 and 0.23 here, so memory
stalls were rare on this host during the run. `total` is the
cumulative stall time since boot, in microseconds, so compare two readings
rather than trust one.

The lab script deletes its cluster in cleanup. The last check counts what is
left:

```bash
kind get clusters | grep -c "$C"; docker ps -a --format '{{.Names}}' | grep -c "$C"; true
```

<!-- gate: output -->
```text
0
0
```

Nothing remains: no kind cluster, and no container whose name contains the
cluster name.

### The 1.37 stage of each feature

The [v1.37 feature-gate page][gates] gives the release in which each stage
began. The table lists only the gates this section used.

| Feature gate | Alpha | Beta | Stable | Step |
|---|---|---|---|---|
| `DRAAdminAccess` | 1.32 | 1.34 | 1.36 | 12 |
| `DRADeviceTaints` | 1.33 | 1.36 | 1.37 | 13 |
| `DRADeviceTaintRules` | 1.35 | 1.36 | 1.37 | 13 |
| `DRAPartitionableDevices` | 1.33 | 1.36, on by default | no Stable row | 14 |
| `DRAConsumableCapacity` | 1.34 | 1.36, on by default | no Stable row | 14 |
| `KubeletPodResourcesGet`, `KubeletPodResourcesDynamicResources` | 1.27 | 1.34 | 1.36 | 14 |

Partitionable devices and consumable capacity are beta and on by default in
v1.37, which is how the lab ran them. Beta features can still change, so treat
them as moving.

As of 2026-12-23: Kubernetes 1.38 makes partitionable devices, consumable
capacity and device binding conditions Stable
([1.38 release post](https://kubernetes.io/blog/2026/12/16/kubernetes-v1-38-release/),
2026-12-16). The table above stays the 1.37 view, and the lab stays on 1.37
because no 1.38 kind node image exists yet.

The lab ran kindest/node v1.37.0 with kubectl v1.37.2. The devices come from
`dra-example-driver`, a demo driver, not a vendor's GPU driver.
[Chapter 12.02][c12] covers the NVIDIA driver's install flags.


## Cited, not run

This section covers what the lab could not check: where DRA sits in the
Kubernetes AI Conformance programme, the sharing project HAMi, and the
accelerator stacks that run beside the NVIDIA one. None of it was run. The
two lab hosts have none of the hardware named below, so each claim comes
from an upstream page. Read the page before you rely on the claim.

The fake device plugin and the example driver stand in for real hardware.
They show the API working. They say nothing about how a vendor's driver
behaves on its own devices.

### Why DRA is in the AI conformance programme

The Kubernetes AI Conformance programme is a SIG Architecture subproject.
It sets out what a platform should offer to run AI workloads, and it tests
platforms against that list. A requirement starts as a SHOULD. When the
programme decides it has matured, it graduates to a MUST. The
[SIG Architecture post][ai-conf] says the programme tests "accelerator
support through Dynamic Resource Allocation (DRA)".

Each release has its own checklist file in the
[k8s-ai-conformance repository][ai-repo], so the version you read matters.
The DRA items are these:

- **v1.34 and v1.35.** `dra_support` is a MUST. Its text reads "Support
  Dynamic Resource Allocation (DRA) APIs to enable more flexible and
  fine-grained resource requests beyond simple counts". The files are
  [v1.34][ai-134] and [v1.35][ai-135].
- **v1.36 and v1.37.** There is no `dra_support` item in either file. The
  files are [v1.36][ai-136] and [v1.37][ai-137].

The files do not say why the item left the list, and this chapter does not
guess. A platform checked against the v1.34 or v1.35 list had to support DRA
by name. A platform checked against the v1.36 or v1.37 list has no line with
that name to meet. Name the checklist version you claim against, and reread
that file when you upgrade Kubernetes or change the accelerator stack under
it.

The security item is still there. In v1.37, `secure_accelerator_access` is
a MUST, and its text says access is "mediated by the Kubernetes resource
management framework (device plugin or DRA)". That matches the rest of this
chapter: an accelerator reaches a Pod through the device plugin or through
DRA. The same file keeps several DRA-aware SHOULD items: `gpu_sharing`,
`virtualized_accelerator`, `driver_runtime_management` and
`high_performance_networking`. A SHOULD is not a MUST, so read each one in
the file before you plan around it.

A conformance file lists what a platform must offer. It is not a review of
your cluster. For the stage of a DRA feature in the Kubernetes you run, use
the [feature-gate reference][gates].

### HAMi

HAMi is the "Heterogeneous AI Computing Virtualization Middleware", formerly
called k8s-vGPU-scheduler. The [CNCF project page][hami-cncf] lists it as
Incubating. It shares GPUs and other accelerators between workloads and
isolates device memory and compute between them.

| Project | Status | Latest release | Source |
|---|---|---|---|
| HAMi | CNCF Incubating | v2.11.1 (2026-12-01) | [repository][hami], [CNCF][hami-cncf] |

HAMi was not run here, and this chapter makes no claim about how it works
with the device plugin API or with DRA. Sharing a device between Pods is a
capacity choice and a security choice. Memory and compute isolation is the
property to test before you trust a sharing setup, and the lab did not test
it. If you test it yourself, use a test cluster and check that one Pod cannot
read or slow another Pod's share.

### Accelerators other than NVIDIA

A vendor exposes accelerators in one of two ways, or in both. A device
plugin advertises an extended resource, such as `amd.com/gpu`, that a Pod
asks for by count, and the device plugin API allows only integers. A DRA
driver publishes devices under a DeviceClass, such as `gpu.amd.com`, that a
ResourceClaim selects. The table shows the names each vendor uses, the
latest release its source gives, and where each claim comes from.

| Vendor | Device plugin resource | DRA driver and class | Source |
|---|---|---|---|
| AMD | `amd.com/gpu`, release v1.31.0.12 | `gpu.amd.com`, release v1.0.1 | [device plugin][amd-docs], [ROCm/k8s-device-plugin][amd-dp], [ROCm/k8s-gpu-dra-driver][amd-dra] |
| Google TPU | `google.com/tpu` | `dra-driver-google-tpu`, release v0.2.0 | [GKE TPU docs][gke-tpu], [dra-driver-google-tpu][tpu-dra], [donation post][gcp-blog] |
| AWS Neuron | `aws.amazon.com/neuron`, `aws.amazon.com/neuroncore` | class `neuron.aws.com` | [EKS Neuron docs][neuron] |
| NVIDIA | Covered in [12.02](02-gpus-and-accelerators.md) | DRA driver, donated to the community: `dra-driver-nvidia-gpu` | [donation post][gcp-blog], [dra-driver-nvidia-gpu][nv-dra] |

Neither lab host has any of this hardware, and nothing in the table was run.
The release numbers are the ones the sources gave on 2026-12-12.

**AMD.** The ROCm device plugin exposes AMD GPUs as `amd.com/gpu`
resources. The separate ROCm DRA driver is a second path to the same kind
of hardware. It publishes devices under the class `gpu.amd.com`, needs
Kubernetes 1.32 or newer, and its examples use `resource.k8s.io/v1`. The
device plugin's latest release is v1.31.0.12, dated 2026-11-06. The DRA
driver's latest release is v1.0.1, dated 2026-07-22.

**Google TPU.** On GKE, a request for a TPU is `google.com/tpu`, and TPU
slice nodes carry a `google.com/tpu` taint by default. Google donated its
DRA driver for TPUs to the Kubernetes community at KubeCon Europe 2026 (the
donation post is dated 2026-03-25). The repository,
kubernetes-sigs/dra-driver-google-tpu, has v0.2.0 as its latest release,
dated 2026-08-20.

**AWS Neuron.** The device plugin advertises `aws.amazon.com/neuron` for
devices and `aws.amazon.com/neuroncore` for cores. The Neuron DRA driver
publishes ResourceSlices under the DeviceClass `neuron.aws.com`. AWS
recommends the DRA driver for new deployments on Kubernetes 1.34 or later,
on Karpenter, managed node groups and self-managed nodes, and it is not
supported on EKS Auto Mode. AWS says the two mechanisms cannot coexist on
the same node, and that running both leads to silent oversubscription. Pick
one mechanism per node and write it down.

**NVIDIA.** The donation post says NVIDIA's DRA driver was donated to the
Kubernetes community at KubeCon Europe 2026. Its repository is
kubernetes-sigs/dra-driver-nvidia-gpu.
[Chapter 12.02](02-gpus-and-accelerators.md) covers its install flags and its
support statement.

Before you adopt a vendor driver, check these in its repository and docs.
None of them was checked on a live node here.

- The Kubernetes version it needs. AMD's DRA driver needs 1.32 or newer, and
  AWS recommends its Neuron DRA driver for 1.34 or later.
- The DeviceClass names it publishes. A ResourceClaim selects devices by
  class, so a wrong name means a claim the scheduler cannot satisfy.
- Whether it is the only way the accelerator reaches Pods on that node. AWS
  states that rule for its own driver, and it is the one to copy.
- Whether it supports the sharing features of step 14, partitions and
  consumable capacity. Only the driver's own documentation can say.
- The release date of the version you plan to run. The table gives the
  latest release each source named on 2026-12-12, and those change.

### What was not run

Each item below has no step in the lab. Read the source before you rely on
it.

- **Alpha and default-off DRA features on 1.37.** DRAWorkloadResourceClaims
  is Beta but off by default. DRADerivedAttributes,
  DRADeviceCompatibilityGroups, DRAOptionalNodeOperations and
  DRAPartitionableDevicesType are Alpha in 1.37. DRAListTypeAttributes,
  DRANodeAllocatableResources and DRAResourcePoolStatus are Alpha in 1.36
  (resource pool status is described on the [observability page][dra-obs]).
  DRASchedulerFilterTimeout is Alpha in 1.34. Source: the
  [feature-gate reference][gates]. Do not turn any of them on in a cluster
  you care about without reading its entry first.
- **Device binding conditions.** DRADeviceBindingConditions is Beta since
  1.36 and on by default, and Stable in 1.38. The scheduler waits up to 600
  seconds by default for the conditions. The example driver ships a demo, and
  the lab does not run it. Source: [How DRA works][hdw].
- **The extended-resource-name path.** DRAExtendedResource is Stable in
  1.37. The first claim walk-through and this path are in 12.02, and this
  chapter does not repeat them.
- **A real GPU and the GPU Operator.**
  [Chapter 12.02](02-gpus-and-accelerators.md) cites them. Here, `Allocate`
  and the pod-resources API are shown with the fake plugin only.
- **Upgrading the driver while Pods hold claims.** The two `helm upgrade`
  commands in step 14 rolled the driver's DaemonSet, but no Pod held a claim
  at the time. So the lab never saw what the overlap of the old and the new
  plugin Pod, under the chart's `maxSurge` of 1, does to the ResourceSlices'
  generation or to a running Pod's claim. Source: the
  [`kubeletplugin.RollingUpdate`][rollingupdate] package documentation that
  the chart's values link to.
- **Kubelet restart.** A new kubelet deletes the plugin sockets at start and
  the plugin must register again. The lab never restarts the kubelet.
  Source: [Device plugins][dp], "Handling kubelet restarts".
- **A plugin gone for longer than five minutes.** The lab removes the plugin
  for seconds only, so it never sees the resource dropped after the endpoint
  grace period. Source: the kubelet v1.37.0 [device manager][mgr] and
  [types][types].
- **The other vendors, and HAMi.** See the sections above.

## How it works under the hood

Two mechanisms hand a device to a container, and both end in the kubelet.
The device plugin API is the older one. The kubelet counts the devices a
plugin reports for a resource name and hands out their IDs. DRA is the newer
one. The scheduler picks a device for a claim, and the kubelet and the driver
prepare that device on the node. The device plugin framework has been GA since
Kubernetes v1.26, though its gRPC API is still `v1beta1`. DRA core has been GA since v1.34, and its feature gate has
been locked on since v1.35. [12.02](02-gpus-and-accelerators.md) walks
through the setup, so this section looks at the parts that run underneath it.

### The kubelet device manager

A plugin serves gRPC on a socket under `/var/lib/kubelet/device-plugins/`.
That path is hardcoded and does not follow the kubelet's `--root-dir`. The
plugin must start serving before it registers. It then calls `Register` on
the kubelet's own socket, `kubelet.sock`, and sends the name of its socket,
the API version it was built against, and a resource name in the
vendor-domain form. The [device plugins page][dp] has the protocol.

Step 4 shows the handshake on a kind worker. The plugin's log records the
registration and the first list of devices, the directory listing shows the
plugin's socket beside the kubelet's, and the node reports four devices as
capacity and as allocatable. The listing also shows
`kubelet_internal_checkpoint`, a file the kubelet keeps in the same
directory. This chapter does not read it or describe its format.

The socket directory has one more rule. A new kubelet deletes every Unix
socket in it when it starts, so a plugin is expected to watch for its socket
to disappear and register again. The device plugins page calls this
"Handling kubelet restarts". The lab does not restart the kubelet, so that
behaviour is cited, not run.

#### When a plugin goes away

Step 8 deletes the plugin's DaemonSet. The node still lists the resource
with capacity 4, allocatable falls to 0, the socket file stays in the
directory, and the Pod already on the node stays `Running`. The device
plugins page says that when a device goes unhealthy, the kubelet decreases
allocatable and capacity does not change.

The v1.37.0 source goes further for a lost connection. When a plugin's
connection is lost, `markResourceUnhealthy` marks every device of that
resource unhealthy. The endpoint is kept for `endpointStopGracePeriod`, which
is five minutes, and only after that is the resource dropped. See
[manager.go][mgr] and [types.go][types]. The capture was taken seconds after
the delete, inside that grace period, so it shows the resource still listed.
The lab does not wait out the five minutes.

#### Admission, and the error a bypassed scheduler gets

The scheduler does not choose a node for a Pod whose `spec.nodeName` is
already set. The kubelet still checks the Pod when it admits it, and it calls
`Allocate` for each device request. In the v1.37.0 source, the device manager
returns `no healthy devices present; cannot allocate unhealthy devices %s`
when a registered resource has no healthy device. It returns `cannot
allocate unregistered device %s` before registration. The source comment says
these errors come up after a node reboot, when the kubelet starts a
container before the plugin registers again, and, at steady state, when the
scheduler is bypassed.

During admission the topology manager's scope calls the device manager's
`Allocate`. The admission package wraps the error as `Allocate failed due to
<err>, which is unexpected`, with the reason `UnexpectedAdmissionError`
([errors.go][adm-errors]), and the kubelet adds `Pod was rejected: ` in
front. The lab printed `Pod was rejected: Allocate failed due to no healthy
devices present; cannot allocate unhealthy devices example.com/gpu, which is
unexpected`. Match on the reason, because the text after it varies with the
cause.

The predicate in [predicate.go][predicate] is where the kubelet declines to
fail a Pod that was bound by hand to a node that lacks an extended resource
entirely, so that case is not an admission failure. The source comment calls
that a caveat: the kubelet will not fail admission while, strictly, it should.
Read it as a known gap, not as a guarantee. The Pod is bound, and it does not
run until the resource exists.

A Pod that goes through the scheduler does not fail at admission. In step 8
`gpu-late` asks for the resource while the node has none allocatable, and
the scheduler's event says `Insufficient example.com/gpu`. The two outcomes
differ on purpose. A Failed Pod stays failed, and in step 8 `gpu-orphan` was
still `UnexpectedAdmissionError` after the plugin returned. A Pending Pod
waits for the plugin, and `gpu-late` ran once it came back.

### DRA: the scheduler, the claim and the driver

The scheduler allocates a claim. It walks the pools and slices in lexical
order and takes the first fit, then writes the allocation into the claim's
status. After that the kubelet and the driver coordinate over gRPC to prepare
the device on the node. A Pod created with `spec.nodeName` set bypasses the
scheduler. If its claim is neither allocated nor reserved, the kubelet fails
to run the Pod and checks again from time to time. The
[how DRA works page][hdw] describes both paths.

Prepare has an opposite, unprepare, and the claim depends on it. In step 11
the driver's DaemonSet is patched so that no driver Pod runs on the node.
With no driver, nothing can unprepare the device, which is the likely reason
for what step 11 saw, though the lab did not read the kubelet's log. A
normal delete of `held-pod` had not finished 45 seconds later: the Pod was
`Running` with a deletion timestamp and the claim still listed it in
`reservedFor`. The ResourceSlice stayed at generation 1 the
whole time.

A Pod listed in `status.reservedFor` keeps the claim allocated. The field
holds at most 256 entries, so at most 256 Pods can share one claim. The
[DRA API page][api] has the field. `DRAWorkloadResourceClaims` (Beta, off by
default) lets a PodGroup be recorded instead of each Pod.

### Device plugin or DRA

The two mechanisms differ in ways that show up in the rest of this section.
The full comparison, with time-slicing and MIG, is in [12.02][c12].
This table names only the differences used here.

| Question | Device plugin | DRA |
|---|---|---|
| What the Pod asks for | An integer count of an extended resource | A claim for a device, with the attributes it needs |
| Who picks the device | The kubelet, from the IDs the plugin reported | The scheduler, first fit over the slices |
| Sharing | Devices cannot be shared between containers | Partitionable devices and consumable capacity, both Beta since 1.36 and on by default, Stable in 1.38 |
| Health and removal | Unhealthy devices lower allocatable | Device taints with effects None, NoSchedule and NoExecute, Stable in 1.37 |

## Production notes

> **In production:** Plugins and drivers run as DaemonSets in a namespace
> labelled for the privilege they need, and nothing else does. Step 4 labels
> `p12-11-plugin` with `enforce: privileged` and sets `audit` and `warn` to
> `restricted`. The admission warnings in steps 4 and 11 list every field the
> plugin breaks, which is the list to review before you label a namespace this
> way. Give the fake plugin's namespace a default-deny NetworkPolicy too, as
> step 4 does, so a privileged Pod has no route it does not need. The driver's
> namespace in step 9 has none: its kubelet plugin must reach the API server,
> so it needs an egress allow, and the lab did not test one. Lower the
> container's own privilege where the chart lets you, as step 9 does.
> Register the exception in the guide's namespace registry with a reason and
> an expiry.

> **In production:** Drain a node before you remove its driver. Step 11 shows
> why: with the driver gone, a Pod that holds a claim was still terminating 45
> seconds after the delete (the cause is inferred). Upgrade a driver so that a
> new plugin Pod starts before the old one stops. The example chart's
> DaemonSet uses a `RollingUpdate` with `maxSurge: 1` and `maxUnavailable: 0`
> by default, and it already sets `priorityClassName: system-node-critical`
> ([values.yaml][values]). Whether to give a plugin a PriorityClass that keeps
> it from being preempted is covered in
> [04.03](../04-scheduling/03-priority-and-preemption.md). The two upgrades in
> step 14 rolled the DaemonSet under those defaults, but with no workload
> holding a claim, so the lab did not show what the overlap does to a running
> Pod.

> **In production:** Check the claim before you force delete. The kubectl
> warning in step 11 says the force delete does not wait for confirmation that
> the running resource has stopped, and that it may keep running on the
> cluster indefinitely. Step 11 shows the claim released at once after the
> force delete (`"allocated":false`), while the Pod had been `Running` before
> it. Read `status.reservedFor`, the Pod's phase and the node first. Restore
> the driver if it is missing, and delete normally.

> **In production:** `adminAccess` is a privilege, not a convenience. The
> field is Stable since v1.36 and enabled by default. Only claims created in a
> namespace labelled `resource.kubernetes.io/admin-access: "true"` can use it,
> and only users allowed to create claims in that namespace can make them.
> Older examples use `resource.k8s.io/admin-access`. That label changed in
> v1.34, so use the current key. Admin access is not exempt from device taints,
> either.

> **In production:** Use device taints for maintenance. Start a DeviceTaintRule
> with effect `None`. The rule's status then reports how many published and
> allocated devices it selects, and how many Pods `NoExecute` would evict,
> without changing anything. `NoSchedule` stops new allocations. `NoExecute`
> evicts Pods, and the device taint eviction controller in
> kube-controller-manager does the deleting. Tolerations sit on the claim's
> request, not on the Pod, and admin access is not exempt from the taint. A
> toleration for `NoSchedule` does not cover `NoExecute`: step 13 evicted a Pod
> that had one. Wait on the rule's `EvictionInProgress` condition, not on the
> first status message.

> **In production:** Use the pod-resources API for accounting, and treat the
> consumer as privileged. The `List` call returns `dynamic_resources` for
> DRA-allocated devices, with the claim's name and namespace. The API is
> served on `pod-resources/kubelet.sock` under the kubelet root directory,
> which needs privileged access. Mount the directory, not the socket file, so
> a kubelet restart does not strand the mount. Run the reader in one
> namespace of its own, as step 5 does. The [device plugins page][dp] has the
> section.

## Quick Reference

| Item | Value |
|---|---|
| Plugin socket directory | `/var/lib/kubelet/device-plugins/` |
| Registration socket | `kubelet.sock` in that directory |
| Endpoint grace period | 5 minutes (`endpointStopGracePeriod`) |
| Error for a bypassed, unhealthy device | `UnexpectedAdmissionError` |
| Admin access namespace label | `resource.kubernetes.io/admin-access: "true"` |
| Device taint effects | `None`, `NoSchedule`, `NoExecute` |
| Entries allowed in `reservedFor` | 256 |

The commands use the lab's variables: `W` is the worker node, `NSP` the plugin
namespace, `NS` the claim namespace and `NSD` the driver namespace.

```bash
kubectl get node "$W" -o json | jq -c '.status | {capacity: .capacity["example.com/gpu"], allocatable: .allocatable["example.com/gpu"]}'
kubectl -n "$NSP" rollout status ds/fake-gpu --timeout=120s
kubectl get resourceclaim held-gpu -n "$NS" -o json | jq -c '{allocated: (.status.allocation != null), reservedFor: [.status.reservedFor[]? | .name]}'
kubectl get resourceslices -o json | jq -c '.items | map({pool: .spec.pool.name, generation: .spec.pool.generation, devices: (.spec.devices | length)})'
kubectl get devicetaintrule p12-11-maintenance -o jsonpath='{.status.conditions[0].message}{"\n"}'
```

A claim for one device, and a DeviceTaintRule that only reports. Change the
effect to `NoSchedule` and then `NoExecute` as step 13 does:

```yaml
apiVersion: resource.k8s.io/v1
kind: ResourceClaim
metadata: {name: one-gpu, namespace: p12-11-dra}
spec:
  devices:
    requests:
      - name: gpu
        exactly:
          deviceClassName: gpu.example.com
---
apiVersion: resource.k8s.io/v1
kind: DeviceTaintRule
metadata:
  name: p12-11-maintenance
spec:
  deviceSelector:
    driver: gpu.example.com
  taint:
    key: example.com/maintenance
    value: "true"
    effect: None
```

## Test your understanding

1. Step 4 reports capacity 4 and allocatable 4. Which call tells the kubelet
   about the four devices, and over which socket does it travel?

    <details><summary>Show answer</summary>

    The plugin calls `Register` on `kubelet.sock`. The plugin's log shows
    `Register: kubelet accepted example.com/gpu` with the endpoint
    `fake-gpu.sock`.

    </details>

2. After step 8 deletes the DaemonSet, why does the node still report capacity
   4?

    <details><summary>Show answer</summary>

    The kubelet keeps the endpoint for `endpointStopGracePeriod` after the
    connection is lost, and marks the devices unhealthy. Allocatable falls, and
    capacity stays until the resource is dropped.

    </details>

3. Why did `gpu-orphan` end as Failed with `UnexpectedAdmissionError`, while
   `gpu-late` stayed Pending?

    <details><summary>Show answer</summary>

    `gpu-orphan` has `nodeName` set, so the scheduler never saw it, and the
    kubelet's own `Allocate` refused it at admission. `gpu-late` went through
    the scheduler, which saw no allocatable device and kept the Pod Pending.

    </details>

4. In step 11 the claim still lists `held-pod` in `reservedFor` after the
   normal delete. What is the Pod doing, and why can the claim not be
   released?

    <details><summary>Show answer</summary>

    The Pod is terminating: it still has a deletion timestamp 45 seconds after
    the delete, past the 30 second grace period. The driver that must unprepare
    the device is not on the node, which is the probable reason the claim stays
    held. The lab inferred the cause from the state and did not read the
    kubelet's log.

    </details>

5. How many Pods can share one claim, and where is that limit written?

    <details><summary>Show answer</summary>

    At most 256. The limit is the size of `status.reservedFor`, and each Pod
    that uses the claim has an entry there.

    </details>

6. (Security) The step 11 force delete released the claim at once. What
   should you check before you force delete, and what does the kubectl warning
   say about the container?

    <details><summary>Show answer</summary>

    Check `reservedFor`, the Pod's phase and whether the driver can still
    unprepare. The warning says the force delete does not wait for confirmation
    that the resource stopped, so it may keep running.

    </details>

7. (Security) The plugin's namespace enforces `privileged`, yet step 4 also
   gives it a default-deny NetworkPolicy and `warn` and `audit` at
   `restricted`. Why keep all three?

    <details><summary>Show answer</summary>

    Privilege is granted to one namespace only. The `warn` and `audit` labels
    keep a record of every field that a restricted workload would have to
    change, and the default-deny policy limits what the privileged Pod can
    reach over the network. The driver's namespace in step 9 has no such
    policy, because its plugin must reach the API server and the lab did not
    test an egress allow.

    </details>

8. (Security) A claim sets `adminAccess: true`, and its namespace has no
   admin-access label. What happens, and who may use admin access in a
   namespace that has the label?

    <details><summary>Show answer</summary>

    The API server refuses the claim (step 12). In a labelled namespace, only
    users allowed to create claims there can use it, so keep the label to the
    monitoring namespace.

    </details>

9. In step 14 `share-b` stayed Pending in the first run and ran in the
   recorded one. What changed in the claim?

    <details><summary>Show answer</summary>

    The first run named no compute, so the claim took the default of 100, the
    whole device. The recorded run asks for compute `20` in each claim, so
    both fit on `gpu-0`.

    </details>

## Further reading

- [Device plugins][dp] covers registration, `ListAndWatch`, kubelet restarts
  and pod-resources.
- [How DRA works][hdw] covers the scheduler's allocation, prepare and binding
  conditions.
- [DRA API][api] covers `reservedFor`, the 256 entry limit and admin access.
- [Device taints][device-taints] covers the effects, `DeviceTaintRule` and
  eviction.
- [Feature gates][gates] is the table for each DRA gate's stage by release.
- [Kubernetes v1.37 DRA updates][blog] is the release post for the stages
  used here.
- Kubelet source at v1.37.0: [devicemanager/manager.go][mgr],
  [devicemanager/types.go][types], [admission/errors.go][adm-errors] and
  [lifecycle/predicate.go][predicate].

[04.04][c04-04] simulates GPU nodes with KWOK. This chapter is the other
half: what the kubelet does with a real device registration. The queueing of
GPU work on top is [12.16][c12-16].

[r01-03]: ../01-core-workloads/03-resources-and-qos.md
[r05-02]: ../05-security/02-pod-security.md
[k134]: https://kubernetes.io/blog/2025/09/01/kubernetes-v1-34-dra-updates/
[gates]: https://kubernetes.io/docs/reference/command-line-tools-reference/feature-gates/
[dp]: https://kubernetes.io/docs/concepts/extend-kubernetes/compute-storage-net/device-plugins/
[r00-08]: ../00-foundations/08-security-foundations.md
[kindcfg]: ../examples/security-lab/kind/cluster-restricted-default.yaml
[lab]: ../examples/security-lab/labs/12-11.sh
[c01]: ../01-core-workloads/01-pods.md
[fdp]: ../examples/security-lab/fake-device-plugin/
[c12]: 02-gpus-and-accelerators.md
[types]: https://github.com/kubernetes/kubernetes/blob/v1.37.0/pkg/kubelet/cm/devicemanager/types.go
[mgr]: https://github.com/kubernetes/kubernetes/blob/v1.37.0/pkg/kubelet/cm/devicemanager/manager.go
[predicate]: https://github.com/kubernetes/kubernetes/blob/v1.37.0/pkg/kubelet/lifecycle/predicate.go
[adm-errors]: https://github.com/kubernetes/kubernetes/blob/v1.37.0/pkg/kubelet/cm/admission/errors.go
[hdw]: https://kubernetes.io/docs/concepts/resource-management/dynamic-resource-allocation/how-dra-works/
[api]: https://kubernetes.io/docs/concepts/resource-management/dynamic-resource-allocation/dra-api/
[baseline]: ../01-core-workloads/01-pods.md#baseline
[device-taints]: https://kubernetes.io/docs/concepts/resource-management/dynamic-resource-allocation/device-taints/
[dra-features]: https://kubernetes.io/docs/concepts/resource-management/dynamic-resource-allocation/dra-features/
[demo]: https://github.com/kubernetes-sigs/dra-example-driver/tree/v0.5.0/demo/examples/gpu-allow-multiple-allocations
[ai-conf]: https://kubernetes.io/blog/2026/10/29/sig-arch-ai-conformance-2026/
[ai-repo]: https://github.com/cncf/k8s-ai-conformance
[ai-134]: https://github.com/cncf/k8s-ai-conformance/blob/main/docs/AIConformance-1.34.yaml
[ai-135]: https://github.com/cncf/k8s-ai-conformance/blob/main/docs/AIConformance-1.35.yaml
[ai-136]: https://github.com/cncf/k8s-ai-conformance/blob/main/docs/AIConformance-1.36.yaml
[ai-137]: https://github.com/cncf/k8s-ai-conformance/blob/main/docs/AIConformance-1.37.yaml
[hami-cncf]: https://www.cncf.io/projects/hami/
[hami]: https://github.com/Project-HAMi/HAMi
[amd-docs]: https://instinct.docs.amd.com/projects/k8s-device-plugin/en/latest/index.html
[amd-dp]: https://github.com/ROCm/k8s-device-plugin
[amd-dra]: https://github.com/ROCm/k8s-gpu-dra-driver
[gke-tpu]: https://cloud.google.com/kubernetes-engine/docs/concepts/tpus
[tpu-dra]: https://github.com/kubernetes-sigs/dra-driver-google-tpu
[gcp-blog]: https://cloud.google.com/blog/products/containers-kubernetes/kubernetes-device-management-with-dra-dynamic-resource-allocation
[neuron]: https://docs.aws.amazon.com/eks/latest/userguide/device-management-neuron.html
[nv-dra]: https://github.com/kubernetes-sigs/dra-driver-nvidia-gpu
[dra-obs]: https://kubernetes.io/docs/concepts/resource-management/dynamic-resource-allocation/dra-observability/
[values]: https://github.com/kubernetes-sigs/dra-example-driver/blob/v0.5.0/deployments/helm/dra-example-driver/values.yaml
[rollingupdate]: https://pkg.go.dev/k8s.io/dynamic-resource-allocation/kubeletplugin#RollingUpdate
[blog]: https://kubernetes.io/blog/2026/09/03/kubernetes-v1-37-dra-updates/
[c04-04]: ../04-scheduling/04-scheduler-configuration-and-scale-testing.md
[c12-16]: 16-sharing-a-gpu-fleet.md
