# 08: Self-managed and bare metal

> The three things a cloud does for a cluster that a rack does not: an
> address for a Service of type LoadBalancer, replicated storage, and a node
> OS that someone patches and replaces. The lab gives a kind cluster a MetalLB
> address and runs Talos Linux as Docker containers. The chapter cites
> Longhorn, Rook-Ceph, Cilium, kube-vip, Flatcar and Cluster API, which the
> lab does not run.

**Estimated time:** ~40 min read · ~20 min hands-on (the lab is scripted; its
script step took about 3.5 minutes on a runner)

**Lab:** tier A, a kind cluster plus Docker on a Linux host. Run it only
against clusters you own.

**Prerequisites:**
- [10.01](01-managed-kubernetes-model.md): Diagram B, the managed versus
  self-managed matrix this chapter extends
- [02.02](../02-networking/02-services.md): Service types, where `LoadBalancer`
  stays `<pending>` with no cloud
- [05.02](../05-security/02-pod-security.md): the baseline's fields and the
  `restricted` level
- [05.09](../05-security/09-running-security-on-a-platform-team.md): the
  exceptions registry that holds the one privileged namespace
- [08.01](../08-day-2-operations/01-cluster-lifecycle.md): the kubeadm upgrade
  this chapter's node rotation compares with
- [03.04](../03-config-and-storage/04-persistent-storage.md): PV, PVC, CSI

**You'll know after this:**

- name what a cloud supplies that a bare-metal cluster must supply, and which
  of the five stays yours on a managed cluster
- give a Service of type LoadBalancer an address with MetalLB in layer 2, and
  read which node announces it
- say why the MetalLB speaker's namespace needs `privileged` while its audit
  and warn labels stay `restricted`
- operate a node that has no SSH and no shell through an mTLS API, and set its
  Pod Security default to `restricted`
- describe the node-image rotation workflow on Talos and on Flatcar, and say
  what the lab did not run

<!-- tags: bare-metal, self-managed, metallb, load-balancer, talos, immutable-os, cluster-api, kube-vip, longhorn, rook, platform -->

## Why this exists

On a managed cluster, a cloud does five jobs for you. Kubernetes does not do
them itself. The cloud's controllers and services do them, and you never see
the work:

- an address for every Service of type `LoadBalancer`
- replicated block storage for every PersistentVolumeClaim
- the node image, and its patching
- cluster and node creation and replacement
- a stable endpoint for the control plane, so clients keep one address while
  the machines behind it change

The split is not total, even on a managed cluster. The matrix in
[10.01](01-managed-kubernetes-model.md), Diagram B, lists node pools and
their upgrades as yours there, while the provider runs the control plane and
etcd. On a rack, nothing does any of these jobs unless you do. Each one still
needs an owner, a place to run, and a person who gets paged when it breaks.
This chapter takes each job and shows how to run it yourself.

The first job is the one a Service asks for. Kubernetes documents the cloud
case this way: with a cloud provider, `type: LoadBalancer` provisions a load
balancer asynchronously, and the details are published in
`.status.loadBalancer` ([Kubernetes Service docs][svc-lb]).
The Service types themselves are in [02.02](../02-networking/02-services.md),
so this chapter does not repeat them. On a rack, nothing answers that request
until you install something that does.

The cloud versions of the networking and storage jobs are in
[10.04](04-cloud-networking-and-load-balancing.md) and
[10.05](05-cloud-storage-and-data.md). How clusters are created from code,
including Cluster API, is in [10.02](02-provisioning-and-iac.md). This chapter
does not re-teach any of them.

This chapter owns the operations on bare metal: running the address, the
storage, the node OS and the cluster lifecycle yourself. Part 05 owns the
mechanisms behind them: Pod Security, supply chain and the exceptions registry.
Where a lab step depends on one of those mechanisms, the chapter links to the
Part 05 chapter that teaches it and does not teach it again. The baseline
itself is in [05.02](../05-security/02-pod-security.md).

Once the cluster is yours, so are the nodes and the control plane under it.
[Part 19](../19-running-kubernetes-yourself/README.md) works on them: the
kubelet and its eviction settings, node maintenance and replacement, control
plane failures, and etcd backup, restore and rebuild.

## Mental model

Each cloud job has a self-managed replacement that you now install, patch and
watch. Each replacement is a piece of software that can fail, an attack surface
someone must keep closed, and an on-call duty. The chapter sorts the work into
four lanes:

- **Address.** A Service of type `LoadBalancer` needs an IP from a pool you
  configure, and a way to announce that IP on the network so that traffic
  reaches a node. The lab uses MetalLB in layer 2 mode for this.
- **Storage.** Volume data replicated across nodes, through a CSI driver you
  install and operate. The chapter cites Longhorn and Rook for this lane and
  does not run either.
- **Node OS.** The image every node boots, how it is patched, and how one node
  is replaced at a time without losing etcd quorum. The lab runs Talos Linux
  in Docker for this lane.
- **Cluster lifecycle.** Creating the cluster, upgrading it, and keeping a
  stable endpoint for the API server. The control-plane endpoint belongs to
  this lane even though it is a separate job from the other four.

The node OS lane takes most of the chapter. Talos is a node OS built for this
job. It is "managed by a single, declarative gRPC API" and has an immutable
file system and minimal packages ([Talos
overview](https://docs.siderolabs.com/talos/v1.14/overview/what-is-talos)).
There is no shell and no SSH to fall back on. The lab checks that claim, and
the threats table below names the control it teaches.

Every lane leaves a record a reviewer can read. For the address lane that is
the pool and the Service events. For storage it is the replica count and the
failure drill, written down with its source. For the node OS it is the image
version and the machine config. For the lifecycle it is the upgrade order and
the quorum check. A change to any lane is a change to its record, and the
record is what the next review reads first.

## Threats and controls

Each row is a way a self-managed cluster stops being secure or stops working
when it is needed. The last column says whether the lab shows the control or
whether the chapter cites it. A cited control was not run here, so the reader
should check the upstream page before relying on it.

| Threat | Control this chapter teaches | Shown or cited |
|---|---|---|
| An address pool runs out, so a Service stays `<pending>` | Size the pool for its tier, and read the event that says no address is left | Shown: lab step 12 |
| The MetalLB speaker needs host networking and `NET_RAW` | Enforce `privileged` on that namespace only, with audit and warn at `restricted`, and a registry entry | Shown: lab steps 4 and 5. [05.09](../05-security/09-running-security-on-a-platform-team.md), [MetalLB installation](https://metallb.universe.tf/installation/) |
| A node with a shell and SSH is a way in, and a source of drift | A node with no shell and no SSH, read and changed only through an mTLS API | Shown: lab steps 20 and 22 |
| A node's default Pod Security level is weaker than `restricted` | Patch only the default field to `restricted` in the machine config | Shown: lab steps 15 to 24. [Talos Pod Security](https://docs.siderolabs.com/kubernetes-guides/security/pod-security) |
| A downloaded binary or chart is not the one the project published | Check the file against its published SHA-256 before it runs | Shown: lab steps 3 and 14 |
| An OS image upgrade fails to boot, or would lose etcd quorum | Keep the previous image (A/B) and roll back on a failed boot; Talos refuses an upgrade that would lose quorum | Cited: [Talos upgrades](https://docs.siderolabs.com/talos/v1.14/configure-your-talos-cluster/lifecycle-management/upgrading-talos) |
| A replicated volume loses replicas, or Ceph takes a disk it should not | Meet the Longhorn and Rook requirements before install, and test Rook in a virtual machine | Cited: [Longhorn 1.13 install](https://longhorn.io/docs/1.13.0/deploy/install/), [Rook quickstart](https://rook.io/docs/rook/latest-release/Getting-Started/quickstart/) |

The lab installs a default-deny NetworkPolicy for the app, plus one allow rule.
It shows only the allowed path, in step 9, where the host reaches the app
through its address. It does not show a denied connection. Read the
default-deny as the configuration the lab installs, not as a control the lab
has proved blocks anything.

The speaker row is the one that needs care. The speaker runs with host
networking and adds `NET_RAW`, so its namespace cannot meet `restricted` for
enforce. The lab labels the namespace first, enforces `privileged` there, and
keeps audit and warn at `restricted`. The install still prints the
restricted violations, and the controller meets `restricted`. The namespace
has a registry entry with a reason and an expiry, and a reviewer reads that
entry again when the expiry comes round.

The node row has a similar shape. A Talos node with no patch enforces
`baseline` by default and audits and warns at `restricted`. The lab moves the
enforce level to `restricted` with a patch to the default, and it shows that a
privileged Pod is refused afterwards. The patch is what changes the level, so
the patch is the control to review, not the Pod.

[svc-lb]: https://kubernetes.io/docs/concepts/services-networking/service/#loadbalancer

## Diagrams

The two diagrams show what changes when no cloud sits under the cluster.
Diagram A names the jobs a cloud did for you. Diagram B compares who does
each job under three setups.

### Diagram A: the five jobs a cloud did (Mermaid)

```mermaid
flowchart LR
    subgraph cloud["A cloud did these five jobs"]
        j1["Address for a LoadBalancer Service"]
        j2["Control-plane endpoint"]
        j3["Replicated volumes"]
        j4["Node OS patches and image rotation"]
        j5["Cluster and node creation and replacement"]
    end
    subgraph own["On bare metal you choose and run each one"]
        o1["MetalLB, kube-vip or Cilium L2"]
        o2["VIP or load balancer in front of 3+ control planes"]
        o3["Longhorn or Rook"]
        o4["Talos upgrades or Flatcar with FLUO"]
        o5["kubeadm, Talos or Cluster API"]
    end
    j1 --> o1
    j2 --> o2
    j3 --> o3
    j4 --> o4
    j5 --> o5
```

Each arrow is a job that a managed cloud did without asking you. On bare
metal, each one becomes a component you pick, install and keep current. The
rest of this chapter covers the components. Diagram B shows how the work is
split in each setup.

### Diagram B: managed vs self-managed, extended (ASCII)

These six rows extend the comparison in
[10.01](01-managed-kubernetes-model.md). The rows that chapter already
covers are not repeated here, so read it alongside this table. The columns
are managed, self-managed on a cloud, and self-managed on bare metal. Each
cell starts with who owns the job, either the provider or you.

```text
+---------------+-------------------+---------------------+--------------------+
| Concern       | Managed           | Self-managed        | Self-managed       |
|               | EKS, GKE, AKS     | on a cloud          | on bare metal      |
+---------------+-------------------+---------------------+--------------------+
| LoadBalancer  | provider: builds  | you: run the cloud  | you: MetalLB,      |
| address       | a cloud LB        | controller manager  | kube-vip or        |
|               |                   |                     | Cilium L2          |
+---------------+-------------------+---------------------+--------------------+
| Replicated    | provider: block   | you: a CSI driver   | you: Longhorn,     |
| storage       | volumes           | for provider disks  | Rook or your own   |
+---------------+-------------------+---------------------+--------------------+
| Node OS and   | provider: ships   | you: pick the OS    | you: patch; Talos  |
| patching      | images, you roll  | and patch it        | upgrades by API    |
|               | the pool          |                     |                    |
+---------------+-------------------+---------------------+--------------------+
| Node image    | you: roll node    | you: roll nodes to  | you: Talos upgrade |
| rotation      | pools             | a new image         | or Flatcar with    |
|               |                   |                     | FLUO               |
+---------------+-------------------+---------------------+--------------------+
| Control-plane | provider: runs it | you: an LB in front | you: kube-vip VIP  |
| endpoint      |                   | of 3+ control       | or an LB, with 3+  |
|               |                   | planes              | control planes     |
+---------------+-------------------+---------------------+--------------------+
| Cluster and   | you: one API call | you: kubeadm,       | you: kubeadm,      |
| node creation | or console        | Talos or Cluster    | Talos or Cluster   |
|               |                   | API                 | API on your hosts  |
+---------------+-------------------+---------------------+--------------------+
```

Three rows need a note. The control-plane endpoint row follows kubeadm's
high-availability guidance: a load balancer in front of the kube-apiserver
is required, and the cluster needs three or more control plane machines
([kubeadm HA][link-1]).

The node image row names Talos and Flatcar because they are the two OS paths
this chapter follows. Talos treats an OS upgrade as an API call
([upgrading Talos][link-2]).
Flatcar keeps two usr partitions and boots the new one after an update. Its
flatcar-linux-update-operator (FLUO) drains a node before it reboots
([FLUO][link-3]).

The cluster and node creation row leaves out Cluster API's Docker provider. The
project says it "is not designed for production use and is intended for
development environments only"
([quick start][link-4]).

## LoadBalancer without a cloud

On a cloud, a Service of type `LoadBalancer` gets an address because the
cloud provider builds a load balancer for it. The provider publishes the
details in `.status.loadBalancer`, and the cloud controller manager
configures the load balancer to forward to the node port
([Kubernetes Services][link-5]).
[02.02](../02-networking/02-services.md) covers the Service types, and
[10.04](04-cloud-networking-and-load-balancing.md) covers the cloud side.
This section covers only what fills the gap on bare metal.

On bare metal nothing fills it by default. The Service exists, but no
external address is ever assigned to it. Something in the cluster has to
answer for the address, and something has to decide which node answers.
The options below each do both jobs in a different way.

### The options

**MetalLB** is the default in this chapter because the lab runs it. The
chapter uses chart 0.16.2. That matches the MetalLB 0.16.2 release, which
was published 2026-11-04
([release][link-6]). By
default the chart deploys FRR-K8s mode
([installation][link-7]).

MetalLB needs a namespace before it is installed. Its install page says:
"The speaker pod requires elevated permission in order to perform its
network functionalities." The chart's speaker runs with `hostNetwork: true`
and adds `NET_RAW`. The controller runs as UID 65534 with `runAsNonRoot`
([chart archive][link-8]).
A namespace that enforces Pod Security cannot hold that speaker at
`restricted`.

The MetalLB install page labels the namespace privileged for enforce, audit
and warn. This guide follows its own rule instead: label each namespace at
the lowest level the component works under. Only `enforce` is privileged
here. `audit` and `warn` stay at `restricted`, so the speaker's gaps still
show up in the audit and warning output
([installation][link-7]).

The chart can also install default-deny and per-component NetworkPolicies
through `networkpolicies.enabled` and `networkpolicies.defaultDeny`. Its
`apiPort` defaults to 6443
([chart archive][link-8]).
Turn these on where your CNI enforces NetworkPolicy, and check the rules
against the speaker's traffic before you rely on them.

**Cilium L2 announcements** are the second option. The Cilium 1.20.5 docs
mark this feature as beta. It needs kube-proxy replacement, and
`l2announcements.enabled=true` in the Cilium configuration. A
`CiliumL2AnnouncementPolicy` (`cilium.io/v2alpha1`) selects the Services and
interfaces to announce
([Cilium docs][link-9]).

Each selected Service gets a lease named
`cilium-l2announce-<namespace>-<service>`.
At the defaults, the lease duration is 15s, the renew deadline is 5s and the
retry period is 2s. Failover takes between 10 and 20 seconds. One node
answers all ARP requests for an address, so there is no balancing before
traffic enters the cluster. The mode is incompatible with
`externalTrafficPolicy: Local`
([Cilium docs][link-9]).

Choose Cilium L2 only when the cluster already runs Cilium with kube-proxy
replacement and the beta status is acceptable to you.

**kube-vip** covers two jobs. Its control-plane VIP works in ARP or BGP mode,
and it also announces addresses for Services of type `LoadBalancer`, though a
separate controller such as the kube-vip cloud provider must allocate them
([docs][link-10]). The latest release is v1.3.2, published
2026-11-20.

In ARP mode, leader election picks the node that holds the VIP. Other hosts
can keep the old address mapping until their ARP entry expires, which is
typically within 30 seconds. Failover therefore looks slower to clients than
the leader change itself
([architecture][link-11]). For Services,
a controller records the address in the `kube-vip.io/loadbalancerIPs`
annotation
([architecture][link-11]).

**kind and Cloud Provider KIND.** kind's own load-balancer page no longer
describes MetalLB. It now describes Cloud Provider KIND, a standalone binary
that runs on the host and connects to the kind cluster
([kind docs][link-12]). This chapter
uses MetalLB anyway. The lab runs it inside the cluster, so the reader meets
the same parts a bare metal cluster needs: a chart, a namespace with Pod
Security labels, a speaker with host networking, and an address pool. Cloud
Provider KIND keeps those parts on the host, out of the cluster. Use it if
you only need a kind cluster to answer `LoadBalancer` Services.

**`spec.loadBalancerClass`** selects a non-default implementation. A default
implementation ignores a Service that sets it. Set the field only when the
implementation you run is configured to watch that class. The field can be
set only on a Service of type `LoadBalancer`, and it cannot be changed once
it is set. To move a Service to another class, recreate it
([Kubernetes Services][link-5]).

### Layer 2 and what it costs

MetalLB in layer 2 mode elects one node to announce each address. Only that
node answers ARP for the address. The other nodes serve as failover. A
preferred-node selector can steer the election. A node that does not match
the selector scores 0 and serves only as failover
([advanced L2 configuration][link-13]).

The MetalLB troubleshooting page explains how to see the result. The events
on the Service show which speaker announces the address. An `arping` against
the address returns the MAC address of the elected node
([troubleshooting][link-14]). The
`ServiceL2Status` resource reports the node, Service, namespace and
interfaces for each layer 2 Service
([API reference][link-15]).

Layer 2 is simple to run, and it has these costs.

- **One node carries each address.** All traffic for an address enters the
  cluster through the elected node. Nothing spreads that load across nodes
  before the traffic arrives. Cilium L2 has the same limit.
- **Failover is an ARP change.** Other hosts keep the old MAC address until
  their neighbour entries age out, so clients may see a pause. The MetalLB
  docs give no figure for this. The length depends on the ARP caching in
  your hosts and routers, so measure it on your network.
- **IPVS needs strict ARP.** With kube-proxy in IPVS mode, strict ARP must be
  on. This has been a requirement since Kubernetes v1.14.2
  ([installation][link-7]).
- **The speaker is privileged.** It runs with host networking and `NET_RAW`,
  so its namespace needs the privileged level under `enforce`. Keep that
  namespace small, and keep other workloads out of it.

Test the failover before you depend on it. Delete the speaker pod on the
elected node, wait for the speaker DaemonSet to roll out again, then check
that the address answers from a host on the same segment. The address may
be announced by a different node while the speaker is gone.

The lab uses layer 2. This chapter does not cover BGP peering, which needs
routers that peer with the nodes.

[link-1]: https://kubernetes.io/docs/setup/production-environment/tools/kubeadm/high-availability/
[link-2]: https://docs.siderolabs.com/talos/v1.14/configure-your-talos-cluster/lifecycle-management/upgrading-talos
[link-3]: https://github.com/flatcar/flatcar-linux-update-operator
[link-4]: https://cluster-api.sigs.k8s.io/user/quick-start
[link-5]: https://kubernetes.io/docs/concepts/services-networking/service/#loadbalancer
[link-6]: https://github.com/metallb/metallb/releases/tag/v0.16.2
[link-7]: https://metallb.universe.tf/installation/
[link-8]: https://github.com/metallb/metallb/releases/download/metallb-chart-0.16.2/metallb-0.16.2.tgz
[link-9]: https://docs.cilium.io/en/stable/network/l2-announcements/
[link-10]: https://kube-vip.io/docs/
[link-11]: https://kube-vip.io/docs/about/architecture/
[link-12]: https://kind.sigs.k8s.io/docs/user/loadbalancer/
[link-13]: https://metallb.universe.tf/configuration/_advanced_l2_configuration/
[link-14]: https://metallb.universe.tf/troubleshooting/
[link-15]: https://metallb.universe.tf/apis/

## Hands-on: an address without a cloud, and a node OS with no shell

A `Service` of type `LoadBalancer` asks for an external address. On a cloud
provider, a controller answers with a cloud load balancer. A kind cluster has
no such controller, so the Service waits with `<pending>` in its external
address column. This section fills that gap with MetalLB, which hands out
addresses from a pool you define and announces one of them on the local
network.

The lab has two parts. Part 1, below, runs MetalLB in layer 2 mode on kind.
Part 2 runs Talos Linux, a node OS with no shell and no SSH, as Docker
containers, and reads it through its API. Part 1 is the address side of a
cluster. Part 2 is the node side.

### Lab header

- **Tier A, partly run.** Part 1 ran on the kind cluster of a GitHub Actions
  runner: Kubernetes v1.37.0 on one node, kind v0.33.0, kubectl v1.37.2 and
  Helm v3.22.1. Part 2 ran Talos Linux as Docker containers on the same runner
  (Docker 29.4.2). You need a Linux host with Docker. The script exits on any
  other host, because the MetalLB address is reached from the host across the
  kind Docker bridge.
- **Versions.** MetalLB chart 0.16.2, with the controller and the speaker
  pinned by digest. The chart archive is checked against the SHA-256 digest
  that the chart repository index publishes for 0.16.2. Talos v1.14.8, with
  `talosctl` checked against the release's `sha256sum.txt`, and the Talos image
  pinned by digest. The Talos cluster runs Kubernetes v1.37.1, the default for
  that `talosctl`. The test app is agnhost 2.53, pinned by digest.
- **Script and transcript.**
  [`labs/10-08.sh`](../examples/security-lab/labs/10-08.sh) runs every step
  below. Its recorded output is
  [`evidence/10-08.txt`](../examples/security-lab/evidence/10-08.txt). Every
  output block below is copied from that transcript, line for line, and is
  checked against it.
- **Run.**
  [GitHub Actions run
  48683971653](https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/48683971653),
  the sixth run of the lab. Its script step took about 3.5 minutes and
  finished with exit code 0 after 27 steps.
- **Clusters.** Run it only against clusters you own. The script refuses any
  kubectl context that does not start with `kind-`. Part 2 writes its
  kubeconfig, talosconfig and state under one working directory and passes
  them by flag or variable, so it never changes your kubectl context.
- **A kind node is a container.** It shares the host's kernel. The one
  privileged namespace in the lab is `p10-08-metallb`, and it has a registry
  entry.
- **Cloud.** Nothing reaches a cloud. The addresses come from the Docker
  network that kind creates on your host, and the only network use besides
  that is pulling images and downloading the pinned releases.
- **Cleanup.** The lab removes the `p10-08-app` and `p10-08-metallb`
  namespaces, one Helm release with its CRDs and webhook, and the Talos
  containers and network. Use the lab's cleanup (step 27, and step 26 for
  Talos) rather than deleting pieces by hand.
- **Not shown.** The default-deny NetworkPolicy shows only the allowed path.
  The one-node cluster shows the speaker recovering, not failover to another
  node.

#### What did not work the first time

The lab was run six times. The first five runs failed, and the sixth is the
run above. Their notes are kept here because they show how a Pod Security
patch can break a cluster.

- **Run 1**
  ([48672723898](https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/48672723898)).
  The MetalLB part ran. The Talos cluster never became ready with the Pod
  Security patch in its older form, `cluster.apiServer.admissionControl`. The
  first `curl` through the address returned an empty response, so the script
  now retries until the first request succeeds (step 9).
- **Run 2**
  ([48676412218](https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/48676412218)).
  The node log said the machine config failed validation: `admission control
  plugin config is already set in v1alpha1 config`. A cluster with no patch
  came up in about 30 seconds. An upgrade with
  `ghcr.io/siderolabs/installer:v1.14.8` failed because that image does not
  exist. From v1.14 the installers come from the Image Factory.
- **Run 3**
  ([48678833108](https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/48678833108)).
  A patch that validated still left the API server unreachable.
- **Run 4**
  ([48680493647](https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/48680493647)).
  The kube-apiserver, controller manager and scheduler containers had exited.
  On a cluster with no patch, the default was `enforce` baseline, with `audit`
  and `warn` at `restricted`.
- **Run 5**
  ([48682028615](https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/48682028615)).
  The API server log read `PodSecurity invalid: exemptions.namespaces[1]:
  Duplicate value: "kube-system"`. The patch's namespace list was appended to
  the default's. A patch that sets only `defaults.enforce` works.

The lesson from runs 4 and 5: a Pod Security setting is a cluster-wide
default, and a patch to it can replace or extend that default in ways that
are easy to get wrong. Read the defaults on your cluster before you change
them, and check the result.

### Part 1: MetalLB in layer 2 on kind

MetalLB has two halves. The controller picks an address for each Service from
a pool. The speaker runs on each node and announces that address on the local
network. This part uses layer 2 mode, where one node answers ARP requests for
each address and so receives its traffic. The costs of that are in
[Layer 2 and what it costs](#layer-2-and-what-it-costs).

The speaker needs elevated privileges. The MetalLB docs say: "The speaker pod
requires elevated permission in order to perform its network functionalities."
They tell a cluster that enforces Pod Security admission to label the MetalLB
namespace `privileged`. This part does that for one namespace only. Everything
else stays at `restricted`. See the
[installation page](https://metallb.universe.tf/installation/).

Steps 1 and 2 build the app. Steps 3 to 6 install MetalLB, and step 4 is a
deliberate action: it sends the speaker to a restricted namespace to see what
`restricted` objects to. Steps 7 to 11 give the Service an address and check
which node answers for it. Step 12 is deliberate: it asks for an address the
pool cannot give. Step 13 is a drill that deletes the speaker.

#### Step 1: the cluster, and the tools

Check that the kind node is up and that Helm is on the path.

```bash
kubectl get nodes
helm version --short
```

<!-- gate: output -->
```
NAME                      STATUS   ROLES           AGE   VERSION
bookstore-control-plane   Ready    control-plane   35s   v1.37.0
```

<!-- gate: output -->
```
v3.22.1+gd6c1a0e
```

#### Step 2: an app and a Service of type LoadBalancer

The app is a two-replica Deployment of agnhost, a small test server. Its
`/hostname` path returns the name of the pod that answered, so you can see
traffic move between pods. Save this as `ns.yaml`. It labels the namespace
before any pod exists in it, so `restricted` applies from the first pod.

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: p10-08-app
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/enforce-version: v1.37
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/audit-version: v1.37
    pod-security.kubernetes.io/warn: restricted
    pod-security.kubernetes.io/warn-version: v1.37
```

Save the next manifest as `app.yaml`. It carries the baseline on the pod: no
default token, a dedicated ServiceAccount, the restricted security context
with UID and GID 65534, a read-only root file system with `/tmp` as an
`emptyDir`, and all capabilities dropped. It sets requests and a memory limit
(the sizing is in [01.03](../01-core-workloads/03-resources-and-qos.md)). The
image is pinned by digest, with its tag in the comment. The NetworkPolicy
pair is a default deny for ingress and egress, plus one allow for HTTP from
the kind network. The `cidr` is the `/16` that kind created on the lab's
runner. On your machine, read yours with `docker network inspect kind` and
put it there. The pool in step 7 comes from the top of the same range.

```yaml
apiVersion: v1
kind: ServiceAccount
metadata:
  name: web
  namespace: p10-08-app
automountServiceAccountToken: false
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: web
  namespace: p10-08-app
  labels:
    app.kubernetes.io/name: web
spec:
  replicas: 2
  selector:
    matchLabels:
      app.kubernetes.io/name: web
  template:
    metadata:
      labels:
        app.kubernetes.io/name: web
    spec:
      serviceAccountName: web
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65534
        runAsGroup: 65534
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: app
          # registry.k8s.io/e2e-test-images/agnhost:2.53
          image: registry.k8s.io/e2e-test-images/agnhost@sha256:99c6b4bb4a1e1df3f0b3752168c89358794d02258ebebc26bf21c29399011a85
          args: ["netexec", "--http-port=8080"]
          ports:
            - containerPort: 8080
              name: http
          readinessProbe:
            httpGet:
              path: /hostname
              port: http
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          resources:
            requests:
              cpu: 50m
              memory: 32Mi
            limits:
              memory: 64Mi
          volumeMounts:
            - name: tmp
              mountPath: /tmp
      volumes:
        - name: tmp
          emptyDir: {}
---
apiVersion: v1
kind: Service
metadata:
  name: web
  namespace: p10-08-app
spec:
  type: LoadBalancer
  selector:
    app.kubernetes.io/name: web
  ports:
    - name: http
      port: 80
      targetPort: http
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny
  namespace: p10-08-app
spec:
  podSelector: {}
  policyTypes: ["Ingress", "Egress"]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-http-from-the-kind-network
  namespace: p10-08-app
spec:
  podSelector:
    matchLabels:
      app.kubernetes.io/name: web
  policyTypes: ["Ingress"]
  ingress:
    - from:
        - ipBlock:
            cidr: 172.18.0.0/16
      ports:
        - protocol: TCP
          port: 8080
```

```bash
kubectl apply -f ns.yaml -f app.yaml
kubectl -n p10-08-app rollout status deployment/web --timeout=180s
kubectl -n p10-08-app get svc
```

<!-- gate: output -->
```
namespace/p10-08-app created
serviceaccount/web created
deployment.apps/web created
service/web created
networkpolicy.networking.k8s.io/default-deny created
networkpolicy.networking.k8s.io/allow-http-from-the-kind-network created
```

<!-- gate: output -->
```
Waiting for deployment "web" rollout to finish: 0 of 2 updated replicas are available...
Waiting for deployment "web" rollout to finish: 1 of 2 updated replicas are available...
deployment "web" successfully rolled out
```

<!-- gate: output -->
```
NAME   TYPE           CLUSTER-IP   EXTERNAL-IP   PORT(S)        AGE
web    LoadBalancer   10.96.54.7   <pending>     80:31538/TCP   12s
```

The Service is `LoadBalancer`, and its external address is `<pending>`. The
Kubernetes Service docs say that on cloud providers that support it, the
external address is provisioned asynchronously and published in
`.status.loadBalancer`. See
[type
LoadBalancer](https://kubernetes.io/docs/concepts/services-networking/service/#loadbalancer).
Nothing on this kind cluster does that yet.

#### Step 3: download the MetalLB chart and check its SHA-256

Check the chart before you install it. The chart repository index lists a
digest for each version. Compare that digest with the one the script pins,
and then with the archive you downloaded.

```bash
METALLB_CHART_VERSION=0.16.2
METALLB_CHART_SHA=96667a810bdf9b9d1e6d320af16a4e66c63ba56301bc21005e645cd7a1c298a4
curl -fsSLo metallb-0.16.2.tgz https://github.com/metallb/metallb/releases/download/metallb-chart-0.16.2/metallb-0.16.2.tgz && curl -fsSLo index.yaml https://metallb.github.io/metallb/index.yaml
awk -v v="$METALLB_CHART_VERSION" '/^    digest: /{d=$2} $0 == "    version: " v {print "published digest for " v ": " d; exit}' index.yaml
echo "pinned in this script:   $METALLB_CHART_SHA"
echo "$METALLB_CHART_SHA  metallb-$METALLB_CHART_VERSION.tgz" | sha256sum -c -
```

The two variables are the pins from the lab script: the chart version and its
SHA-256. The index is at
[metallb.github.io/metallb/index.yaml](https://metallb.github.io/metallb/index.yaml).

<!-- gate: output -->
```
published digest for 0.16.2: 96667a810bdf9b9d1e6d320af16a4e66c63ba56301bc21005e645cd7a1c298a4
```

<!-- gate: output -->
```
pinned in this script:   96667a810bdf9b9d1e6d320af16a4e66c63ba56301bc21005e645cd7a1c298a4
metallb-0.16.2.tgz: OK
```

The index, the pin and the archive all agree. If the archive's hash differs
from the pin, stop. The lab does not install a chart that fails this check.

#### Step 4: deliberate: the speaker draws Pod Security warnings

This step is deliberate. It renders the speaker's DaemonSet and sends it to
the app namespace, which is `restricted`, as a server-side dry run. Nothing is
created. The point is to see what `restricted` objects to: host networking,
the `NET_RAW` capability, and a probe on a host address.

First save the chart values as `metallb-values.yaml`. This is a Helm values
file, not a Kubernetes manifest. Each field answers a hardening question where
it first appears:

- `crds.enabled` installs the MetalLB custom resources with the release, so
  step 27 can remove them with it.
- `frrk8s.enabled` and `speaker.frr.enabled` are off. This lab uses layer 2
  only, so it leaves out the FRR parts that the chart deploys by default.
- `networkpolicies` installs the chart's default-deny policy and a policy for
  the controller. `apiPort` keeps its default of 6443.
- The controller gets the restricted fields: UID and GID 65534, `runAsNonRoot`,
  `fsGroup` and the `RuntimeDefault` seccomp profile. The speaker gets the
  seccomp profile only. Its host networking and `NET_RAW` come from the chart
  and are what step 5's label has to allow.
- Both images are pinned by digest, with the tag in a comment, and both
  components set requests and a memory limit.

```yaml
crds:
  enabled: true
frrk8s:
  enabled: false
networkpolicies:
  enabled: true
  defaultDeny: true
controller:
  image:
    # quay.io/metallb/controller:v0.16.2
    tag: v0.16.2@sha256:34a6f107f29c4fc6e9d084a7f3bdb781aae7b5ee2b534195a2775ab68c09c503
  securityContext:
    runAsNonRoot: true
    runAsUser: 65534
    runAsGroup: 65534
    fsGroup: 65534
    seccompProfile:
      type: RuntimeDefault
  resources:
    requests:
      cpu: 25m
      memory: 64Mi
    limits:
      memory: 128Mi
speaker:
  image:
    # quay.io/metallb/speaker:v0.16.2
    tag: v0.16.2@sha256:01666518b091a6651d68891c802db84b2219495d7e0e41c2e61c46f9976be231
  frr:
    enabled: false
  securityContext:
    seccompProfile:
      type: RuntimeDefault
  resources:
    requests:
      cpu: 25m
      memory: 64Mi
    limits:
      memory: 128Mi
```

Then render the speaker and send it to the app namespace.

```bash
helm template metallb metallb-0.16.2.tgz -n p10-08-app -f metallb-values.yaml --show-only templates/speaker.yaml | kubectl apply --dry-run=server -f -
```

<!-- gate: output -->
```
Warning: would violate PodSecurity "restricted:v1.37": host namespaces (hostNetwork=true), probe or lifecycle host (container "speaker" uses probe or lifecycle host "127.0.0.1"), unrestricted capabilities (container "speaker" must not include "NET_RAW" in securityContext.capabilities.add), runAsNonRoot != true (pod or container "speaker" must set securityContext.runAsNonRoot=true)
daemonset.apps/metallb-speaker created (server dry run)
```

The warning is an honest description of the speaker. The dry run still
succeeds. You will see the same warning again in step 5, from the real install.

#### Step 5: label the namespace first, then install

Create the MetalLB namespace and label it before the install. The labels are
the part that matters. `enforce` is `privileged`, because the speaker needs
it. `audit` and `warn` stay at `restricted`, so the cluster still records and
reports what the speaker lacks. A privileged namespace with no audit or warn
setting would hide that from review.

```bash
kubectl create namespace p10-08-metallb
kubectl label namespace p10-08-metallb pod-security.kubernetes.io/enforce=privileged pod-security.kubernetes.io/enforce-version=v1.37 pod-security.kubernetes.io/audit=restricted pod-security.kubernetes.io/audit-version=v1.37 pod-security.kubernetes.io/warn=restricted pod-security.kubernetes.io/warn-version=v1.37
helm install metallb metallb-0.16.2.tgz -n p10-08-metallb -f metallb-values.yaml --wait --timeout 5m 2>&1 | grep -v -E '^(NAME|LAST DEPLOYED|NAMESPACE|STATUS|REVISION|TEST SUITE|NOTES)' | head -20
```

<!-- gate: output -->
```
namespace/p10-08-metallb created
namespace/p10-08-metallb labeled
```

<!-- gate: output -->
```
I1211 00:44:20.139671   15828 warnings.go:107] "Warning: would violate PodSecurity \"restricted:v1.37\": host namespaces (hostNetwork=true), probe or lifecycle host (container \"speaker\" uses probe or lifecycle host \"127.0.0.1\"), unrestricted capabilities (container \"speaker\" must not include \"NET_RAW\" in securityContext.capabilities.add), runAsNonRoot != true (pod or container \"speaker\" must set securityContext.runAsNonRoot=true)"
MetalLB is now running in the cluster.

Now you can configure it via its CRs. Please refer to the metallb official docs
on how to use the CRs.
```

The `warnings.go` line is the step 4 warning, now from the real install. It
is a warning, not a denial, because `enforce` is `privileged`.

#### Step 6: what runs, and the default-deny policies the chart installed

```bash
kubectl -n p10-08-metallb get deployment,daemonset,networkpolicy
```

<!-- gate: output -->
```
NAME                                 READY   UP-TO-DATE   AVAILABLE   AGE
deployment.apps/metallb-controller   1/1     1            1           18s

NAME                             DESIRED   CURRENT   READY   UP-TO-DATE   AVAILABLE   NODE SELECTOR            AGE
daemonset.apps/metallb-speaker   1         1         1       1            1           kubernetes.io/os=linux   18s

NAME                                           POD-SELECTOR                                                                                               AGE
networkpolicy.networking.k8s.io/controller     app.kubernetes.io/component=controller,app.kubernetes.io/instance=metallb,app.kubernetes.io/name=metallb   18s
networkpolicy.networking.k8s.io/default-deny   <none>                                                                                                     18s
```

The controller runs as a Deployment, and the speaker runs as a DaemonSet with
one pod on the single node. The chart installed a `default-deny` policy for
its namespace and a `controller` policy that opens what the controller needs.
There is no policy for the speaker. The chart's template says why: "speaker
pods do not need network policy because they are hostnetworked". Read that
as the chart authors' statement, which this lab did not test. The
switches are `networkpolicies.enabled`, `networkpolicies.defaultDeny` and
`apiPort` in the chart's
[archive](https://github.com/metallb/metallb/releases/download/metallb-chart-0.16.2/metallb-0.16.2.tgz).

#### Step 7: one address from the kind network, announced in layer 2

The pool is one address, taken from the top of the kind network's
`172.18.0.0/16`. The L2Advertisement
tells MetalLB to announce addresses from that pool in layer 2 mode. Save this
as `pool.yaml`. Both objects live in the MetalLB namespace.

```yaml
apiVersion: metallb.io/v1beta1
kind: IPAddressPool
metadata:
  name: p10-08-pool
  namespace: p10-08-metallb
spec:
  addresses:
    - 172.18.255.200/32
  autoAssign: true
---
apiVersion: metallb.io/v1beta1
kind: L2Advertisement
metadata:
  name: p10-08-l2
  namespace: p10-08-metallb
spec:
  ipAddressPools:
    - p10-08-pool
```

```bash
for i in 1 2 3 4 5 6 7 8 9 10; do kubectl apply -f pool.yaml && break; sleep 3; done
```

<!-- gate: output -->
```
ipaddresspool.metallb.io/p10-08-pool created
l2advertisement.metallb.io/p10-08-l2 created
```

A pool of one address makes the outcome predictable, so step 12 can exhaust
it on purpose. A real pool holds a range that the network team sets aside for
load balancers. The loop retries the apply a few times in case MetalLB is not
ready yet.

#### Step 8: the Service that waited now has an address

```bash
kubectl -n p10-08-app get svc web
```

<!-- gate: output -->
```
NAME   TYPE           CLUSTER-IP   EXTERNAL-IP      PORT(S)        AGE
web    LoadBalancer   10.96.54.7   172.18.255.200   80:31538/TCP   31s
```

The Service is the same object as in step 2. MetalLB took the one free address
and wrote it into the status. The cluster IP and the node port did not change.

#### Step 9: reach the app from the host through that address

```bash
lb=$(kubectl -n p10-08-app get svc web -o jsonpath='{.status.loadBalancer.ingress[0].ip}')
for i in $(seq 1 30); do curl -sf --max-time 3 "http://$lb/hostname" >/dev/null && break; sleep 2; done
for i in 1 2 3 4 5 6; do curl -sf --max-time 5 "http://$lb/hostname"; echo; done | sort | uniq -c
```

<!-- gate: output -->
```
      3 web-7fb9494cb8-26gff
      3 web-7fb9494cb8-85lxr
```

The host reaches both replicas through one address. Layer 2 mode does not
balance traffic before it enters the cluster. The traffic reaches one node,
and Kubernetes then spreads it across the pods.

#### Step 10: which node announces the address

MetalLB records the node it chose in a `ServiceL2Status` object. The API
reference calls it the object that "reveals the actual traffic status of
loadbalancer services in layer2 mode". See the
[MetalLB API docs](https://metallb.universe.tf/apis/).

```bash
kubectl -n p10-08-metallb get servicel2statuses.metallb.io -o custom-columns=SERVICE:.status.serviceName,NAMESPACE:.status.serviceNamespace,NODE:.status.node
```

<!-- gate: output -->
```
SERVICE   NAMESPACE    NODE
web       p10-08-app   bookstore-control-plane
```

#### Step 11: the host learned the address as the MAC address of that node

The host's neighbour table records the MAC address it learned for the
address. Compare that with the MAC address of the kind node container. They
should match, because that container is the one answering.

```bash
lb=$(kubectl -n p10-08-app get svc web -o jsonpath='{.status.loadBalancer.ingress[0].ip}')
node=$(kubectl get nodes -o jsonpath='{.items[0].metadata.name}')
echo "host's neighbour entry: $(ip neigh show "$lb" | awk '{print $1, $2, $3, $4, $5}')"
echo "node container's MAC:   $(docker inspect -f '{{(index .NetworkSettings.Networks "kind").MacAddress}}' "$node")"
```

<!-- gate: output -->
```
host's neighbour entry: 172.18.255.200 dev br-b9dec4eef5ef lladdr aa:03:9c:71:a8:6e
node container's MAC:   aa:03:9c:71:a8:6e
```

The two MAC addresses match, so traffic for the address goes to that node
container. The MetalLB troubleshooting page describes the same check with
`arping`, which returns the MAC address of the elected node. See
[MetalLB troubleshooting](https://metallb.universe.tf/troubleshooting/).

#### Step 12: deliberate: a second Service, and an empty pool

This step is deliberate. The second Service asks for an address from the same
pool, which holds one address that the first Service already has. Save this
as `second.yaml`. It has no pod spec, so the baseline's pod fields do not
apply to it.

```yaml
apiVersion: v1
kind: Service
metadata:
  name: web-second
  namespace: p10-08-app
spec:
  type: LoadBalancer
  selector:
    app.kubernetes.io/name: web
  ports:
    - name: http
      port: 80
      targetPort: http
```

```bash
kubectl apply -f second.yaml
kubectl -n p10-08-app get svc web-second
kubectl -n p10-08-app describe svc web-second | sed -n '/^Events:/,$p'
```

<!-- gate: output -->
```
service/web-second created
```

<!-- gate: output -->
```
NAME         TYPE           CLUSTER-IP      EXTERNAL-IP   PORT(S)        AGE
web-second   LoadBalancer   10.96.150.179   <pending>     80:32535/TCP   8s
```

<!-- gate: output -->
```
Events:
  Type     Reason            Age   From                Message
  ----     ------            ----  ----                -------
  Warning  AllocationFailed  8s    metallb-controller  Failed to allocate IP for "p10-08-app/web-second": no available IPs
```

The `AllocationFailed` warning is the signal to watch for. A Service that stays
`<pending>` with this event has run out of addresses. Waiting does not fix it.
The pool needs more addresses, or the Service needs to go.

#### Step 13: drill: delete the speaker, then confirm the address answers again

This drill deletes the speaker pod, waits for the DaemonSet to recreate it,
and then checks that the address answers again.

```bash
kubectl -n p10-08-metallb delete pod -l app.kubernetes.io/component=speaker --wait=true
kubectl -n p10-08-metallb rollout status daemonset/metallb-speaker --timeout=120s
lb=$(kubectl -n p10-08-app get svc web -o jsonpath='{.status.loadBalancer.ingress[0].ip}')
for i in $(seq 1 30); do curl -s --max-time 3 "http://$lb/hostname" >/dev/null && { echo "answered on probe $i"; break; }; sleep 2; done
```

<!-- gate: output -->
```
pod "metallb-speaker-phjr7" deleted from p10-08-metallb namespace
```

<!-- gate: output -->
```
Waiting for daemon set "metallb-speaker" rollout to finish: 0 of 1 updated pods are available...
daemon set "metallb-speaker" successfully rolled out
```

<!-- gate: output -->
```
answered on probe 1
```

Be clear about what this shows. The cluster has one node, so no other node
can take over. The drill proves speaker recovery: the DaemonSet replaced the
pod, and the address answered on the first probe. It does not prove failover.
Failover needs a second node that can take the address when the first one
stops. Run that test on a cluster with more than one node.

#### Registry entry for the MetalLB namespace

The `p10-08-metallb` namespace enforces `privileged`, so it is an exception.
Every exception has one entry in `security/namespace-exceptions.yaml` at the
root of the repository, with its reason, its chapter and an expiry within 12
months. The reason here is the speaker's need for host networking and
`NET_RAW`. This is the entry without its `reason` field, which is a paragraph
in the file:

```yaml
- namespace: p10-08-metallb
  level: privileged
  upstream: https://metallb.universe.tf/installation/
  chapter: 10-cloud-and-managed-kubernetes/08-self-managed-and-bare-metal.md
  expires: 2027-10-31
```

How exceptions are reviewed and expire is covered in
[chapter 05.09](../05-security/09-running-security-on-a-platform-team.md).

### Part 2: Talos Linux as Docker containers

Part 1 ran on kind, where each node is a container around a normal Linux
image. Talos Linux is a different kind of OS. It is "managed by a single,
declarative gRPC API", with an immutable file system and minimal packages
[talos-overview]. Part 2 runs Talos as containers with
`talosctl cluster create docker`, which needs Docker 18.03 or greater
[talos-docker]. Because there is no shell to log in to, steps 19 and 20 read
the node through the Talos API.

#### Step 14: download talosctl and check it against the release checksums

Download the talosctl binary for v1.14.8 and check it against the
`sha256sum.txt` published with that release [talos-release], [talos-sha],
before you run it. Run Part 2 from the directory that holds `ns.yaml` and
`app.yaml` from Part 1, so `work` points at it. Set these first.
`arch` is `amd64` here. On an Arm Linux host it is `arm64`, and that binary
has its own line in `sha256sum.txt`.

```bash
work=$PWD
mkdir -p bin
arch=amd64
TALOS_IMAGE='ghcr.io/siderolabs/talos:v1.14.8@sha256:3d5d3cc018e576651eeaa7e8175bce485baa96d522d17676510d3ec17b8d87b5'
AGNHOST='registry.k8s.io/e2e-test-images/agnhost@sha256:99c6b4bb4a1e1df3f0b3752168c89358794d02258ebebc26bf21c29399011a85'
curl -fsSLo bin/talosctl https://github.com/siderolabs/talos/releases/download/v1.14.8/talosctl-linux-$arch && curl -fsSLo sha256sum.txt https://github.com/siderolabs/talos/releases/download/v1.14.8/sha256sum.txt
```

`TALOS_IMAGE` is `ghcr.io/siderolabs/talos:v1.14.8` with its index digest
appended, as listed on the package page [talos-pkgs]. `AGNHOST` is the same
agnhost image that Part 1 pinned. The check below passes only if the hash in
`sha256sum.txt` matches the file. The binary and the checksum file come from
the same release, so the lab script also compares the hash with a value it
pins. For `talosctl-linux-amd64` that value is
`cb13f4841d9c41763bf5e95a8a069bfac5d5e914bb99d4d0f3d53ce3b63a7ece`, and for
`talosctl-linux-arm64` it is
`8ccbb38dce92262f72f1f520b19c64c1f74cae9f21e3419f86aaf170cb0083b0`. Both
come from the release's `sha256sum.txt` [talos-sha].

```bash
grep " talosctl-linux-$arch\$" sha256sum.txt | sed "s/talosctl-linux-$arch/bin\/talosctl/" | sha256sum -c -
```

<!-- gate: output -->
```
bin/talosctl: OK
```

Make the binary executable, put it first on the path, and point it at a
talosconfig inside `work`. Then confirm the client version. Your own Talos
config stays as it is.

```bash
chmod +x bin/talosctl
export PATH="$work/bin:$PATH"
export TALOSCONFIG="$work/talosconfig"
talosctl version --client --short
```

<!-- gate: output -->
```
Client:
Talos v1.14.8
```

#### Step 15: deliberate: the older form of the Pod Security patch fails

Talos takes its Pod Security default from the machine config, so the default
is set by a config patch that you check before any node exists. This step is
deliberate. It validates the older form of the patch, which sets
`cluster.apiServer.admissionControl` as the Talos docs example does
[talos-pss]. The validator refuses it on v1.14. This is a Talos machine
config patch, not a Kubernetes manifest. Save it as `pss-legacy.yaml`.

```yaml
cluster:
  apiServer:
    admissionControl:
      - name: PodSecurity
        configuration:
          apiVersion: pod-security.admission.config.k8s.io/v1
          kind: PodSecurityConfiguration
          defaults:
            enforce: restricted
            enforce-version: latest
            audit: restricted
            audit-version: latest
            warn: restricted
            warn-version: latest
          exemptions:
            usernames: []
            runtimeClasses: []
            namespaces: [kube-system]
```

```bash
talosctl gen config p10-08 https://127.0.0.1:6443 --config-patch-control-plane @pss-legacy.yaml --output-dir gen-legacy --force >/dev/null && talosctl validate --config gen-legacy/controlplane.yaml --mode container
```

<!-- gate: output -->
```
generating PKI and tokens
Created gen-legacy/controlplane.yaml
Created gen-legacy/worker.yaml
Created gen-legacy/talosconfig
4 errors occurred:
    * admission control plugin config is already set in v1alpha1 config
    * admission control plugin config is already set in v1alpha1 config
    * admission control plugin config is already set in v1alpha1 config
    * kube-apiserver config is already set in v1alpha1 config (.cluster.apiServer)
```

#### Step 16: a patch to the KubeAdmissionControlConfig document validates

On v1.14 the Pod Security default is a `KubeAdmissionControlConfig` document
in the machine config. It already exempts `kube-system`. The patch below
edits that document and sets only the default enforce level. It is also a
Talos document and not a Kubernetes manifest. It starts with the header
`apiVersion: v1alpha1`, `kind: KubeAdmissionControlConfig` and
`name: PodSecurity`, and then holds the fields below. The command writes the
whole file as `pss.yaml`:

```bash
printf '%s\n' 'apiVersion: v1alpha1' 'kind: KubeAdmissionControlConfig' 'name: PodSecurity' 'configuration:' '  defaults:' '    enforce: restricted' '    enforce-version: latest' > pss.yaml
```

The part that sets the level reads:

```yaml
configuration:
  defaults:
    enforce: restricted
    enforce-version: latest
```

```bash
talosctl gen config p10-08 https://127.0.0.1:6443 --config-patch-control-plane @pss.yaml --output-dir gen-doc --force >/dev/null && talosctl validate --config gen-doc/controlplane.yaml --mode container
```

<!-- gate: output -->
```
generating PKI and tokens
Created gen-doc/controlplane.yaml
Created gen-doc/worker.yaml
Created gen-doc/talosconfig
gen-doc/controlplane.yaml is valid for container mode
```

> **Note: the list-append trap.** A patch that lists `kube-system` a second
> time does not replace the default exemption list. In run 5 the patch's list
> was appended to the default's, so `kube-system` appeared twice. The API
> server log read `exemptions.namespaces[1]: Duplicate value: "kube-system"`,
> and the API server did not start [run-5]. That patch had validated. Set only
> `defaults.enforce`, as in this step, and leave the exemption list alone.

#### Step 17: create the cluster with that patch

This creates the cluster with the patch on the control plane. The kubeconfig
and the talosconfig are written under `work`, so your own `~/.kube/config` and
Talos config stay as they are. Pinning the image by digest means it cannot
change under the same tag.

The command makes one control plane and one worker. The docker provisioner
has no flag for the number of control plane nodes. `--workers 1` names the one
worker. The network is 10.5.0.0/24.

```bash
KUBECONFIG="$work/talos.kubeconfig" timeout 400 talosctl cluster create docker --name p10-08-talos --state "$work/talos-state" --talosconfig-destination "$work/talosconfig" --image "$TALOS_IMAGE" --workers 1 --config-patch-controlplanes @pss.yaml 2>&1 | tail -n 12
```

<!-- gate: output -->
```
NAME                  p10-08-talos
NETWORK NAME          p10-08-talos
NETWORK CIDR          10.5.0.0/24
NETWORK GATEWAY       10.5.0.1
NETWORK MTU           1500
KUBERNETES ENDPOINT   https://127.0.0.1:43473

NODES:

NAME                           TYPE           IP         CPU    RAM      DISK
/p10-08-talos-controlplane-1   controlplane   10.5.0.2   2.00   2.1 GB   -
/p10-08-talos-worker-1         worker         10.5.0.3   2.00   2.1 GB   -
```

#### Step 18: the nodes, as Kubernetes sees them

Both are Ready. Each reports Talos (v1.14.8) as its OS image and Kubernetes
v1.37.1 as its version. That is the default Kubernetes version for this
`talosctl`, so it differs from the kind node's v1.37.0 in Part 1.

```bash
kubectl --kubeconfig "$work/talos.kubeconfig" get nodes -o wide
```

<!-- gate: output -->
```
NAME                          STATUS   ROLES           AGE   VERSION   INTERNAL-IP   EXTERNAL-IP   OS-IMAGE          KERNEL-VERSION           CONTAINER-RUNTIME
p10-08-talos-controlplane-1   Ready    control-plane   34s   v1.37.1   10.5.0.2      <none>        Talos (v1.14.8)   7.0.0-1018-aws (amd64)   containerd://2.3.8
p10-08-talos-worker-1         Ready    <none>          34s   v1.37.1   10.5.0.3      <none>        Talos (v1.14.8)   7.0.0-1018-aws (amd64)   containerd://2.3.8
```

#### Step 19: the node, as the Talos API sees it

The cluster view lists the same two nodes. The version and the service list
come from the control plane node's API.

```bash
talosctl cluster show --name p10-08-talos --state "$work/talos-state"
```

<!-- gate: output -->
```
PROVISIONER           docker
NAME                  p10-08-talos
NETWORK NAME          p10-08-talos
NETWORK CIDR          10.5.0.0/24
NETWORK GATEWAY       10.5.0.1
NETWORK MTU           1500
KUBERNETES ENDPOINT   https://127.0.0.1:43473

NODES:

NAME                          TYPE           IP         CPU    RAM      DISK
p10-08-talos-controlplane-1   controlplane   10.5.0.2   2.00   2.1 GB   -
p10-08-talos-worker-1         worker         10.5.0.3   2.00   2.1 GB   -
```

```bash
talosctl -n 10.5.0.2 -e 10.5.0.2 version
```

<!-- gate: output -->
```
Client:
    Tag:         v1.14.8
    SHA:         e3d06c54
    Built:       
    Go version:  go1.26.12
    OS/Arch:     linux/amd64
Server:
    NODE:        10.5.0.2
    Tag:         v1.14.8
    SHA:         e3d06c54
    Built:       
    Go version:  go1.26.12
    OS/Arch:     linux/amd64
    Enabled:     RBAC
```

```bash
talosctl -n 10.5.0.2 -e 10.5.0.2 service
```

<!-- gate: output -->
```
NODE       SERVICE      STATE     HEALTH   LAST CHANGE   LAST EVENT
10.5.0.2   apid         Running   OK       1m46s ago     Health check successful
10.5.0.2   containerd   Running   OK       1m47s ago     Health check successful
10.5.0.2   cri          Running   OK       1m46s ago     Health check successful
10.5.0.2   etcd         Running   OK       1m40s ago     Health check successful
10.5.0.2   kubelet      Running   OK       1m40s ago     Health check successful
10.5.0.2   machined     Running   OK       1m47s ago     Health check successful
10.5.0.2   trustd       Running   OK       1m46s ago     Health check successful
```

The services are apid, containerd, cri, etcd, kubelet, machined and trustd.
All are Running and healthy.

#### Step 20: the OS has no shell and no SSH

The OS is read through the API. There is no shell and no SSH to read it any
other way.

```bash
talosctl -n 10.5.0.2 -e 10.5.0.2 read /etc/os-release
```

<!-- gate: output -->
```
NAME="Talos"
ID=talos
VERSION_ID=v1.14.8
PRETTY_NAME="Talos (v1.14.8)"
HOME_URL="https://www.talos.dev/"
BUG_REPORT_URL="https://github.com/siderolabs/talos/issues"
VENDOR_NAME="Sidero Labs"
VENDOR_URL="https://www.siderolabs.com/"
```

```bash
talosctl -n 10.5.0.2 -e 10.5.0.2 list / | tr '\n' ' '; echo
```

<!-- gate: output -->
```
. .dockerenv .extra bin boot dev etc lib lib64 mnt opt proc root run sbin sys system tmp usr var 
```

Count the shells and SSH programs in `/usr/bin`. The count is 0.

```bash
talosctl -n 10.5.0.2 -e 10.5.0.2 list /usr/bin | grep -c -E '^(sh|bash|ash|ssh|sshd)$'
```

<!-- gate: output -->
```
0
```

```bash
talosctl -n 10.5.0.2 -e 10.5.0.2 read /etc/ssh/sshd_config
```

<!-- gate: output -->
```
error reading: rpc error: code = NotFound desc = stat /etc/ssh/sshd_config: no such file or directory
```

The root filesystem is mounted read-only. On a container node, that root is
the container's root, not a machine's disk. This check shows the container's
root only, not what an installed Talos node would show.

```bash
talosctl -n 10.5.0.2 -e 10.5.0.2 read /proc/mounts | grep -E '^overlay / ' | cut -c1-40
```

<!-- gate: output -->
```
overlay / overlay ro,relatime,lowerdir=/
```

#### Step 21: the Pod Security default came from the machine config

This reads the default back from the admission control config. Talos generated
it from the machine config, and the patch from step 16 set the enforce level to
`restricted`. The audit and warn levels were already `restricted`. The grep
shows the `namespaces:` key of the exemption list and not its entries.

```bash
talosctl -n 10.5.0.2 -e 10.5.0.2 get admissioncontrolconfigs.kubernetes.talos.dev admission-control -o yaml | grep -E 'enforce|audit|warn|namespaces' | head -12
```

<!-- gate: output -->
```
                audit: restricted
                audit-version: latest
                enforce: restricted
                enforce-version: latest
                warn: restricted
                warn-version: latest
                namespaces:
```

### Part 3: refusals, and an upgrade that does not run

The last three checks on the Talos cluster are refusals. The API refuses a
caller with no certificate, Kubernetes refuses a privileged Pod, and Talos
refuses an OS upgrade on a container node.

#### Step 22: deliberate: a caller with no client certificate

The Talos API on port 50000 needs a client certificate. A caller that presents
none is refused during the TLS handshake, before it reaches the API.

```bash
curl -sS -k --max-time 10 https://10.5.0.2:50000/ ; echo "curl exit code: $?"
```

<!-- gate: output -->
```
curl: (55) OpenSSL SSL_read: OpenSSL/3.5.5: error:0A00045C:SSL routines::tlsv13 alert certificate required, errno 0
curl exit code: 55
```

#### Step 23: the app from Part 1 is admitted under the restricted default

The namespace is created on the Talos cluster, and the app's objects pass a
server-side dry run under the `restricted` default.

```bash
kubectl --kubeconfig "$work/talos.kubeconfig" apply -f ns.yaml
kubectl --kubeconfig "$work/talos.kubeconfig" apply --dry-run=server -f app.yaml
```

<!-- gate: output -->
```
namespace/p10-08-app created
serviceaccount/web created (server dry run)
deployment.apps/web created (server dry run)
service/web created (server dry run)
networkpolicy.networking.k8s.io/default-deny created (server dry run)
networkpolicy.networking.k8s.io/allow-http-from-the-kind-network created (server dry run)
```

#### Step 24: deliberate: a privileged Pod is refused

This asks for a privileged Pod in a fresh namespace. The cluster enforces
`restricted:latest` there, and the API server refuses the Pod with one error
that lists each check it fails. `AGNHOST` is the agnhost test image, pinned by
digest [agnhost].

A cluster with no Pod Security patch enforces `baseline` by default, with
`restricted` for audit and warn. The Talos docs describe that default
[talos-pss], and run 4 showed it [run-4]. Baseline forbids privileged
containers too, so an unpatched cluster refuses this Pod as well. What the
patch in step 16 changes is the rest of the list: checks such as
`allowPrivilegeEscalation`, `runAsNonRoot` and the seccomp profile, which
baseline does not enforce, are now enforced and no longer only audited and
warned. The levels themselves are covered in
[Part 05 ch.02](../05-security/02-pod-security.md).

```bash
kubectl --kubeconfig "$work/talos.kubeconfig" create namespace p10-08-probe
kubectl --kubeconfig "$work/talos.kubeconfig" -n p10-08-probe run privileged --image="$AGNHOST" --privileged --dry-run=server
```

<!-- gate: output -->
```
namespace/p10-08-probe created
Error from server (Forbidden): pods "privileged" is forbidden: violates PodSecurity "restricted:latest": privileged (container "privileged" must not set securityContext.privileged=true), allowPrivilegeEscalation != false (container "privileged" must set securityContext.allowPrivilegeEscalation=false), unrestricted capabilities (container "privileged" must set securityContext.capabilities.drop=["ALL"]), runAsNonRoot != true (pod or container "privileged" must set securityContext.runAsNonRoot=true), seccompProfile (pod or container "privileged" must set securityContext.seccompProfile.type to "RuntimeDefault" or "Localhost")
```

#### Step 25: deliberate: an OS upgrade on a container node

This step fails on purpose. On Talos, an OS upgrade is an API call
[talos-upgrade]. This node is a container, and Talos refuses the upgrade in
container mode, as its Docker platform page lists `upgrade` and `reset` as
unavailable there [talos-docker]. The command names the worker (`-n`) and the
control plane as the endpoint (`-e`). It first pulls the installer from
factory.talos.dev, which is the default installer for talosctl v1.14.8, and
then stops.

```bash
talosctl -n 10.5.0.3 -e 10.5.0.2 upgrade 2>&1 | head -5
```

<!-- gate: output -->
```
10.5.0.3: pulled image factory.talos.dev/metal-installer/376567988ad370138ad8b2698212367b8edcb69b5fd68c80be1f2ec7d603b4ba@sha256:7d226f055d7d7ef57d3334960fa770a0e88f385442c3c3bae2bca86b258c4b5d
error during upgrade: error from node 10.5.0.3: rpc error: code = FailedPrecondition desc = method is not supported in container mode
```

That is why this chapter cites the upgrade docs for rotating nodes and does
not run a rotation here.

### Clean up

#### Step 26: destroy the Talos cluster

The container check afterwards finds no Talos containers left.

```bash
talosctl cluster destroy --name p10-08-talos --state "$work/talos-state" 2>&1 | tail -n 8
```

<!-- gate: output -->
```
destroying node p10-08-talos-controlplane-1
destroying node p10-08-talos-worker-1
destroying network p10-08-talos
```

```bash
docker ps -a --filter name=p10-08-talos --format '{{.Names}}' | wc -l
```

<!-- gate: output -->
```
0
```

#### Step 27: clean up the kind cluster

This removes the app and MetalLB from the kind cluster from Part 1. It does
not delete the kind cluster itself. The last check finds no MetalLB CRDs
left.

```bash
kubectl delete ns p10-08-app --wait=false
```

<!-- gate: output -->
```
namespace "p10-08-app" deleted
```

```bash
helm uninstall metallb -n p10-08-metallb
```

<!-- gate: output -->
```
release "metallb" uninstalled
```

```bash
kubectl delete ns p10-08-metallb --wait=false
```

<!-- gate: output -->
```
namespace "p10-08-metallb" deleted
```

```bash
kubectl get crd -o name | grep -c metallb.io
```

<!-- gate: output -->
```
0
```

[talos-overview]: https://docs.siderolabs.com/talos/v1.14/overview/what-is-talos
[talos-docker]: https://docs.siderolabs.com/talos/v1.14/platform-specific-installations/local-platforms/docker
[talos-release]: https://github.com/siderolabs/talos/releases/tag/v1.14.8
[talos-sha]: https://github.com/siderolabs/talos/releases/download/v1.14.8/sha256sum.txt
[talos-pkgs]: https://github.com/siderolabs/talos/pkgs/container/talos
[talos-pss]: https://docs.siderolabs.com/kubernetes-guides/security/pod-security
[talos-upgrade]: https://docs.siderolabs.com/talos/v1.14/configure-your-talos-cluster/lifecycle-management/upgrading-talos
[flatcar-rollback]: https://www.flatcar.org/docs/latest/diagnostics/manual-rollbacks/
[flatcar-update]: https://www.flatcar.org/docs/latest/updates-releases/releases/update-strategies/
[fluo]: https://github.com/flatcar/flatcar-linux-update-operator
[agnhost]: https://github.com/kubernetes/kubernetes/tree/master/test/images/agnhost
[run-4]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/48680493647
[run-5]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/48682028615

## Cited, not run

The lab ran MetalLB on a kind cluster and Talos as containers. Everything
below is cited and was not run. Each bullet gives its source and the reason.

- **Longhorn v1.13.0 and its failure drills.** Source: the
  [Longhorn 1.13 install page](https://longhorn.io/docs/1.13.0/deploy/install/).
  It needs Kubernetes v1.34 or later, open-iscsi with `iscsid` running on the
  nodes that host V1 volumes, an NFSv4 client for ReadWriteMany, and ext4 or
  XFS. Not run: the lab's kind and Talos container nodes were not prepared for
  it, and no storage system was installed.
- **Rook v1.21.4 and Ceph failure drills.** Source: the
  [Rook
  quickstart](https://rook.io/docs/rook/latest-release/Getting-Started/quickstart/).
  Ceph needs raw devices, raw partitions, LVM logical volumes or block-mode
  PVs, and the quickstart says to always use a virtual machine when testing
  Rook. Not run: the lab ran in containers on a runner.
- **Cilium L2 announcements.** Source: the
  [Cilium L2 announcements
  page](https://docs.cilium.io/en/stable/network/l2-announcements/).
  The feature is beta in the 1.20.5 docs, and one node announces an address,
  with failover of 10 to 20 seconds at the default lease timings. Not run: the
  lab has one node, no router, and did not install Cilium. Cilium BGP is not covered.
- **kube-vip, v1.3.2.** Sources: the
  [kube-vip docs](https://kube-vip.io/docs/) and its
  [architecture page](https://kube-vip.io/docs/about/architecture/). The
  control-plane VIP uses ARP leader election, with an ARP expiry of about 30
  seconds, and a controller (typically the kube-vip cloud provider) allocates the addresses for Services of type `LoadBalancer`. Not run: no
  virtual IP or Service address was set up with it.
- **MetalLB BGP mode and multi-node layer 2 failover.** Source: the
  [advanced L2 configuration
  page](https://metallb.universe.tf/configuration/_advanced_l2_configuration/).
  Not run: the lab cluster has one node and no router to peer with.
- **Talos upgrade and rollback on a node.** Source: the
  [Talos upgrade
  guide](https://docs.siderolabs.com/talos/v1.14/configure-your-talos-cluster/lifecycle-management/upgrading-talos).
  Not run: the lab's container node refused the upgrade with `method is not
  supported in container mode` (step 25), so there was no installed node to
  upgrade or roll back.
- **Flatcar update-engine, rollback, locksmithd and FLUO.** Sources: the
  [manual rollback
  guide](https://www.flatcar.org/docs/latest/diagnostics/manual-rollbacks/)
  and the
  [update strategies
  page](https://www.flatcar.org/docs/latest/updates-releases/releases/update-strategies/).
  Not run: no Flatcar node was built and FLUO was not installed.
- **Cluster API with the Docker provider, and the Talos providers.** Sources:
  the [Cluster API quick
  start](https://cluster-api.sigs.k8s.io/user/quick-start)
  and the [Sidero
  announcement](https://siderolabs.com/blog/talos-linux-capi-community-maintenance/).
  The Docker provider is for development only and the quick start mounts the
  host Docker socket into the management cluster. The Talos bootstrap and
  control-plane providers are moving to community maintenance. Not run: the
  lab did not build a management cluster.
- **kubeadm high availability.** Source: the
  [kubeadm HA
  guide](https://kubernetes.io/docs/setup/production-environment/tools/kubeadm/high-availability/).
  It requires an API-server load balancer and three or more control-plane
  machines. Not run: the lab built no kubeadm cluster.

## How it works under the hood

A bare metal cluster has no cloud to fall back on. Four jobs fall to you
and to the tools you pick: where the data lives and survives a node loss,
how the operating system on each node is kept current, how machines are
created and replaced, and how the API stays reachable when one machine
fails. The subsections take them in that order.

Each one has a security side. Storage systems hold your data, so their
nodes and disks need the same care as the workloads on them. An OS
rotation changes the code that runs under every container on the node.
A management cluster that creates and deletes machines can reach every
cluster it manages. A virtual IP that moves between machines is a path that an
attacker on the same network can also try to claim. Treat each tool as a
piece of the control plane, not as a convenience.

### Replicated storage: Longhorn and Rook-Ceph

On bare metal there is no cloud disk to hand a PersistentVolume. A storage
system has to turn the disks in your nodes into volumes, and keep those
volumes available when a node dies. Longhorn and Rook-Ceph both do this by
keeping more than one copy of the data on different nodes. Longhorn calls its
copies replicas. Rook runs Ceph, which keeps data in pools. The rest of this
part is about what those copies need from the node underneath. The
interface your workloads see is the one from
[03.04](../03-config-and-storage/04-persistent-storage.md). The cloud
counterpart is in [10.05](05-cloud-storage-and-data.md).

**Why three copies.** This is reasoning, not a measurement. With two copies,
a node failure leaves one, and the next failure loses the data. With three, a
failure leaves two, and the system can rebuild the third on another node.
Copies on the same node protect nothing when that node fails, so replicas
need different nodes, and three replicas need at least three nodes.

**What the host must provide.** Check these before install, not after the
first volume fails. Longhorn v1.13.0, published 2026-09-29, needs:

- Kubernetes v1.34 or later.
- open-iscsi, with the `iscsid` service running on each node that hosts V1
  volumes.
- An NFSv4 client on each node, if you want ReadWriteMany volumes.
- ext4 or XFS as the filesystem.

Rook v1.21.4, published 2026-12-09, supports Kubernetes v1.32 through v1.37.
Ceph needs its storage as raw devices, raw partitions, LVM logical volumes, or
block-mode PVs with no filesystem. The Rook quickstart says: "Always use a
virtual machine when testing Rook." Take that seriously. A Rook cluster that
owns disks on a shared machine can destroy data you meant to keep.

**The failure drills, from the projects' own pages.** A drill is a planned
test that the copies do their job. This chapter did not run one, so no output
appears. Each project documents the failure it expects, and a drill follows
that page on a test cluster you can lose.

- Longhorn's
  [node failure handling
  page](https://longhorn.io/docs/1.13.0/high-availability/node-failure/)
  describes what happens when a node goes down. It gives about one minute
  until the node shows `NotReady` and about five minutes until its pods move
  to `Unknown` or `NodeLost`. A Deployment with a ReadWriteOnce volume can get
  stuck in `ContainerCreating` while the old pod holds the volume. A setting,
  "Pod Deletion Policy When Node is Down", can force-delete terminating pods.
  To run the drill, stop a node and watch those states against that page.
- Rook's
  [Ceph OSD management
  page](https://rook.io/docs/rook/latest-release/Storage-Configuration/Advanced/ceph-osd-mgmt/)
  covers removing an OSD "due to a failed disk or other re-configuration" and
  replacing a failed disk. To run the drill, fail a disk in a virtual machine
  and follow that page to remove or replace the OSD.

Neither page gives a rebuild time for your hardware, and this chapter states
none. Measure it on your own cluster before you rely on it.

### The node-image rotation workflow

Changing the OS on a bare metal node is a rotation, and every node follows the
same five steps:

1. Pick or build the new image.
2. Drain the node, so its Pods move to the other nodes.
3. Upgrade that one node.
4. Wait for the node to report Ready again.
5. Move to the next node.

Do one node at a time. A rotation that touches every node at once turns an OS
bug into an outage. Stop at step 4 if a node does not come back Ready, and find
out why before you touch the next node.

Step 1 is where the security decision lives. The image decides what runs
under every container on the node: the kernel, the init system, the packages,
and which extensions are present. Build the image from a known definition,
keep the definition in version control, and record the image reference you
rolled out. Do not let the rotation pull whatever image has the newest tag.

Step 2 moves your workloads before the node goes down. A drain is only as safe
as the workloads' own rules. Give each workload a disruption budget and enough
replicas that losing one node still leaves the service running. The baseline
in [01.01](../01-core-workloads/01-pods.md) applies to every Pod that a drain
moves, so a Pod that cannot run on another node is a finding to fix before the
rotation, not during it. [08.01](../08-day-2-operations/01-cluster-lifecycle.md)
shows a drain that a PodDisruptionBudget refuses.

Step 3 is the upgrade itself. The two systems below do it in different ways.

Step 4 is the gate. Wait for the node to report Ready, then check that the
workloads that were drained have come back and are healthy. Only then move to
the next node. A rotation with no gate is a series of blind changes.

Step 5 repeats the cycle. Keep a record of which image each node runs. When a
rotation stops halfway, that record tells you which nodes are on the new image
and which are still on the old one.

#### Talos

On Talos the OS upgrade is an API call, not a package update. You send the
installer image to one node. Talos keeps the previous image in an A/B scheme.
If the new image fails to boot, the node rolls back to it, and
`talosctl rollback` rolls back by hand. Talos refuses an upgrade that would
lose etcd quorum, which matters most on control plane nodes. Upgrade them one
at a time and wait for each to return. Talos tests upgrades between adjacent
minor releases, so move up one minor release at a time. All of this is from
the [Talos upgrade guide][talos-upgrade].

For v1.14, the installer comes from the Image Factory. The installer reference
has this form:

`factory.talos.dev/metal-installer/<schematic-id>:<version>`

The schematic ID is the identifier the Image Factory gives your build, with
the extensions and settings you chose. In run 2 of this lab, an upgrade that
named `ghcr.io/siderolabs/installer:v1.14.8` failed because that image does
not exist.

The lab tried an upgrade on a container node. That is step 25, and it is
deliberate, because the upgrade is refused:

```bash
talosctl -n 10.5.0.3 -e 10.5.0.2 upgrade 2>&1 | head -5
```

<!-- gate: output -->
```
10.5.0.3: pulled image factory.talos.dev/metal-installer/376567988ad370138ad8b2698212367b8edcb69b5fd68c80be1f2ec7d603b4ba@sha256:7d226f055d7d7ef57d3334960fa770a0e88f385442c3c3bae2bca86b258c4b5d
error during upgrade: error from node 10.5.0.3: rpc error: code = FailedPrecondition desc = method is not supported in container mode
```

Read the refusal as a limit of the lab. A container node has no installed OS
for the upgrade to replace, and Talos says the method is not supported in that
mode. The steps above apply to installed nodes on real hardware or in a
virtual machine. The rotation was not exercised here.

Talos also sets a Pod Security default for the cluster, and a rotation does
not touch it. It applies `baseline` to every namespace except kube-system, and
audits and warns at `restricted`
([Talos Pod Security][talos-pss]). Part 2 of the lab changed that
default with a machine config patch, and the patch form that works on v1.14 is
in step 16.

#### Flatcar

Flatcar uses the same shape with a different mechanism. It keeps two usr
partitions. An update writes the new image to the partition that is not
running, and the next boot uses it. If the update engine never marks the new
partition as good, GRUB returns the node to the old one. The
[Flatcar rollback guide][flatcar-rollback] covers manual rollback after the
upgrade reboot.

Flatcar handles the reboot after an update with locksmithd by default. The
Flatcar Linux Update Operator, FLUO, drains a node before it reboots and
coordinates reboots across the cluster ([update strategies][flatcar-update],
[FLUO][fluo]). That is the drain-and-wait part of this workflow, done for
you.

Flatcar's A/B partitions and Talos's A/B image solve the same problem: the
previous OS stays available for a rollback. The difference in the sources is
who drives the reboot. On Talos you run the rotation yourself through the API.
On Flatcar, FLUO coordinates it.

#### Compare with kubeadm and node pools

The kubeadm path in
[08.01](../08-day-2-operations/01-cluster-lifecycle.md) drains a node,
upgrades the kubelet and kube-proxy, and uncordons it. It changes the
Kubernetes components, and the operating system underneath is still your job
to patch. Talos and Flatcar replace that OS image as a unit, with a way back.

Node pools on a managed cluster are yours to roll, as the matrix in
[10.01](01-managed-kubernetes-model.md) says. The provider publishes the image
and a cloud API creates the replacement machine.
[10.06](06-node-autoscaling-cost-multicloud.md)
shows pinning a reviewed AMI alias and rolling it on purpose. On bare metal no
cloud API creates a replacement machine for you, so each step above is a
command you or a controller runs.

### Cluster API on bare metal

Cluster API, usually shortened to CAPI, describes machines as Kubernetes
objects. The object model is covered in
[10.02](02-provisioning-and-iac.md) and is not repeated here. What
changes on bare metal is who supplies the machines, and that is the part
to think through before you build anything.

The objects you will meet are these, in short:

- A management cluster runs the Cluster API controllers. It holds the
  objects that describe every other cluster, so it is the most sensitive
  cluster in the fleet. Protect it accordingly.
- A Cluster describes the cluster as a whole.
- A MachineDeployment describes a set of worker machines and how many
  there should be.
- A KubeadmControlPlane describes the control plane machines.

The Cluster API quick start builds a management cluster on kind with the
Docker provider, CAPD. The upstream page says that provider "is not
designed for production use and is intended for development environments
only." Use it to learn the objects. Do not use it to run a bare metal
fleet. The quick start is at
https://cluster-api.sigs.k8s.io/user/quick-start, and the current
Cluster API release is v1.15.0, published 2026-12-08, at
https://github.com/kubernetes-sigs/cluster-api/releases/tag/v1.15.0.

The Talos providers are the part that needs a status check first. The
bootstrap provider, CABPT, and the control plane provider, CACPPT, are
the two Talos pieces that sit under Cluster API. Their maintainers
announced on 2026-08-19 that both are moving to community maintenance.
Sidero, the company behind Talos, recommends Omni for managing Talos
clusters, and the code stays open source. The announcement is at
https://siderolabs.com/blog/talos-linux-capi-community-maintenance/.

Before you start a new fleet on these providers, read the announcement and
decide whether you accept a community-maintained dependency. Write the
decision into the fleet's notes.

The [Talos bootstrap provider
repository](https://github.com/siderolabs/cluster-api-bootstrap-provider-talos)
describes the install. A Talos fleet uses CABPT with CACPPT, so control plane
machines are described by TalosControlPlane and workers by a
MachineDeployment that refers to a TalosConfigTemplate. It is installed with
`clusterctl init --bootstrap talos --control-plane talos --infrastructure
<provider>`.

The kubeadm route uses the KubeadmControlPlane object named above
([Cluster API book](https://cluster-api.sigs.k8s.io/)). The Talos
route uses TalosControlPlane. They are different control plane providers, so
pick one per cluster.

#### Highly available control planes with kubeadm

A kubeadm HA cluster needs two things that a single control plane node
does not. First, an API-server load balancer in front of the control
plane machines, so that clients keep one stable address when a member
goes away. Second, three or more control plane machines. The upstream
HA page, at
https://kubernetes.io/docs/setup/production-environment/tools/kubeadm/high-availability/,
lists two etcd topologies: stacked etcd, where etcd runs on the control
plane machines, and external etcd, where it runs on its own machines. Pick
one before you build.

Three control plane machines are the minimum for the quorum that etcd
needs. Losing one leaves two, which is still a majority of three. A
two-machine control plane cannot lose a member and keep a majority, so
it gains you nothing over one machine for failure tolerance.

The load balancer is not optional. Without it, a client pointed at one
control plane machine stops working when that machine goes down, even though
the others are healthy.

#### What kube-vip does

kube-vip, currently v1.3.2 published 2026-11-20, provides a highly
available virtual IP for the control plane. It works in ARP mode or BGP
mode. It can also advertise addresses for Services of type LoadBalancer, but
it does not pick them. A controller, typically the kube-vip cloud provider,
which is a separate component, has to allocate the address. So it is a second
option beside MetalLB for that job only if you also install that controller.
The project documentation is at https://kube-vip.io/docs/.

That virtual IP is the piece that can stand in for the API-server load
balancer the kubeadm HA page asks for. A kube-vip address floats between
control plane machines, so clients keep one address while the machine
behind it changes.

In ARP mode, one host holds the virtual IP at a time. The hosts elect a
leader with leader election, and the leader answers for the address. When
the leader fails, the next leader takes the virtual IP. The other hosts
keep the old ARP mapping until it expires, which typically takes within
30 seconds. Expect a short gap at each failover, and test it before you
depend on it.

For Services, a controller (typically the kube-vip cloud provider, a
separate component) picks the address and writes it to the
`kube-vip.io/loadbalancerIPs` annotation on the Service. The kube-vip Pods
watch that annotation and announce the address. That annotation is where
you look to see which address a LoadBalancer Service got. The architecture
notes are at https://kube-vip.io/docs/about/architecture/.

**Security note for the virtual IP.** ARP has no authentication in the
protocol itself ([RFC 826](https://www.rfc-editor.org/rfc/rfc826)), so a host
on the same segment can answer for an address that is not its own. The same
holds for MetalLB's layer 2 addresses. This chapter did not test an attack on
it, so read this as reasoning, not as a result. Keep the segment that carries
the control plane and load balancer addresses small and controlled, and do not
share it with machines you do not trust. Put it in the threat model for the
cluster.

## Production notes

> **In production:** the MetalLB namespace is the one place this chapter
> asks for privilege. Keep it to what the speaker needs.

The speaker runs with `hostNetwork: true` and adds `NET_RAW`. The controller
runs as a non-root UID. Both facts come from `helm template` on the verified
chart archive, which is the file in the lab's
[chart 0.16.2
release](https://github.com/metallb/metallb/releases/download/metallb-chart-0.16.2/metallb-0.16.2.tgz).
The MetalLB docs tell a cluster that enforces Pod Security admission to label
the namespace `privileged` for enforce, audit and warn
([installation](https://metallb.universe.tf/installation/)). The lab does
less than that. It sets `privileged` on `enforce` only, and keeps `audit` and
`warn` at `restricted`. The namespace then still reports every Pod against
`restricted`, so drift is visible. Review the namespace's entry in
`security/namespace-exceptions.yaml` before 2027-10-31. The authoring
rules allow an expiry no more than 12 months out, so review the date the entry
carries, not only the reason.

> **In production:** pin the chart and both images by digest, and check the
> chart archive before you install it.

The chart index publishes a digest for chart 0.16.2. The lab downloaded the
archive, hashed it, and the hash matched the index
([index.yaml](https://metallb.github.io/metallb/index.yaml)). Do the same
check in your pipeline, and keep the pinned digest in version control.

The controller and speaker images for v0.16.2 each have an index digest on
Quay. Record both digests from the registry, and write them into the manifests
you apply, with the tag in a comment. The tag alone can move.

> **In production:** size each pool for its tier, and keep its addresses out
> of any DHCP range.

Advice, not a docs fact: MetalLB does not set a pool size, and the lab used a
pool of one address to make step 12 predictable. A real pool holds a range
that the network team sets aside for load balancers. Keep that range outside
every DHCP scope, so a client cannot be leased an address that a Service is
already announcing. One pool per tier keeps each tier's space small and easy
to audit.

> **In production:** with kube-proxy in IPVS mode, turn strict ARP on before
> MetalLB announces anything.

The MetalLB installation page says strict ARP must be on with kube-proxy in
IPVS mode, since Kubernetes v1.14.2
([installation](https://metallb.universe.tf/installation/)). Check it on the
nodes before the speaker starts.

> **In production:** when L2 cannot cross a router, use BGP.

In L2 mode one speaker is elected to announce each address, and the other
nodes serve only as failover
([advanced L2
configuration](https://metallb.universe.tf/configuration/_advanced_l2_configuration/)).
All traffic for that address enters through the one elected node. ARP does
not cross a router, so an L2 address is reachable only on the segment where
its announcing node sits. If clients sit behind a router, use BGP. kube-vip
also offers a BGP mode next to its ARP mode
([kube-vip docs](https://kube-vip.io/docs/)).

> **In production:** set a fixed cadence for node OS upgrades, and upgrade one
> node at a time.

On Talos an OS upgrade is an API call, and the lab shows the API answering
for a node with no shell. Talos refuses an upgrade that would lose etcd
quorum, and Talos tests upgrades between adjacent minor releases
([upgrading
Talos](https://docs.siderolabs.com/talos/v1.14/configure-your-talos-cluster/lifecycle-management/upgrading-talos)).
Keep a rollback path. Talos keeps the previous image in an A/B scheme, and a
failed boot rolls back. The cadence itself is your choice. This chapter gives
no number, so write the one you pick into the runbook.

> **In production:** name one owner for etcd, and one owner for the end-of-life
> date of each component, before the first install.

Self-managed means the team runs the control plane, so the team owns etcd and
every version on it. For the managed-versus-self-managed split, see
[10.01](01-managed-kubernetes-model.md).

> **In production:** back up etcd on a schedule, and restore a backup on
> purpose at least once.

A backup nobody has restored is a guess. The backup and restore procedure
is in [08.02](../08-day-2-operations/02-backup-and-dr.md). Test it on a
cluster that is not the one you serve traffic from.

> **In production:** check the maintenance status of the Talos Cluster API
> providers before you build on them.

Sidero announced on 2026-08-19 that the Talos bootstrap provider (CABPT) and
control-plane provider (CACPPT) are moving to community maintenance. Sidero
recommends Omni for new work. The code stays open source
([announcement](https://siderolabs.com/blog/talos-linux-capi-community-maintenance/)).
Read that post and decide which provider owns your cluster lifecycle.

> **In production:** do not run storage drills on a shared host.

Run storage failure drills on a dedicated virtual machine or a separate
cluster. The Rook quickstart says "Always use a virtual machine when testing
Rook" ([Rook
quickstart](https://rook.io/docs/rook/latest-release/Getting-Started/quickstart/)).
Advice: a drill on a shared host can affect the other workloads on it.

## Quick Reference

### Speaker namespace: label, then install

Label the namespace before the chart creates anything in it. The lab names are
shown, so replace them with your own. Only `enforce` is `privileged`.

```bash
kubectl create namespace p10-08-metallb
kubectl label namespace p10-08-metallb pod-security.kubernetes.io/enforce=privileged pod-security.kubernetes.io/enforce-version=v1.37 pod-security.kubernetes.io/audit=restricted pod-security.kubernetes.io/audit-version=v1.37 pod-security.kubernetes.io/warn=restricted pod-security.kubernetes.io/warn-version=v1.37
helm install metallb metallb-0.16.2.tgz -n p10-08-metallb -f metallb-values.yaml --wait --timeout 5m 2>&1 | grep -v -E '^(NAME|LAST DEPLOYED|NAMESPACE|STATUS|REVISION|TEST SUITE|NOTES)' | head -20
```

### Pool and advertisement

Both objects live in the MetalLB namespace and carry `kind`, so they apply
as they are. They are not workloads, so the Pod baseline does not add fields
to them. Replace the address with a range your network team set aside,
outside any DHCP scope.

```yaml
apiVersion: metallb.io/v1beta1
kind: IPAddressPool
metadata:
  name: p10-08-pool
  namespace: p10-08-metallb
spec:
  addresses:
    - 172.18.255.200/32
  autoAssign: true
---
apiVersion: metallb.io/v1beta1
kind: L2Advertisement
metadata:
  name: p10-08-l2
  namespace: p10-08-metallb
spec:
  ipAddressPools:
    - p10-08-pool
```

```bash
for i in 1 2 3 4 5 6 7 8 9 10; do kubectl apply -f pool.yaml && break; sleep 3; done
```

### Which node announces the address

```bash
kubectl -n p10-08-metallb get servicel2statuses.metallb.io -o custom-columns=SERVICE:.status.serviceName,NAMESPACE:.status.serviceNamespace,NODE:.status.node
```

### Talos: read the node through the API

The addresses 10.5.0.2 are the lab's control plane node. On your cluster, use
the node's own IP for both `-n` and `-e`. The API refuses a caller with no
client certificate, so run these from a host that holds a talosconfig.

```bash
talosctl -n 10.5.0.2 -e 10.5.0.2 version
talosctl -n 10.5.0.2 -e 10.5.0.2 service
talosctl -n 10.5.0.2 -e 10.5.0.2 read /etc/os-release
talosctl -n 10.5.0.2 -e 10.5.0.2 list / | tr '\n' ' '; echo
talosctl -n 10.5.0.2 -e 10.5.0.2 get admissioncontrolconfigs.kubernetes.talos.dev admission-control -o yaml | grep -E 'enforce|audit|warn|namespaces' | head -12
```

Check a machine config before it reaches a node:

```bash
talosctl gen config p10-08 https://127.0.0.1:6443 --config-patch-control-plane @pss.yaml --output-dir gen-doc --force >/dev/null && talosctl validate --config gen-doc/controlplane.yaml --mode container
```

<!-- gate: output -->
```
# ...
gen-doc/controlplane.yaml is valid for container mode
```

The upgrade and rollback forms below are not shown as lab commands. The lab's
upgrade attempt (step 25) ran with no flags, and the lab did not run a
rollback. Upgrade a node with
`talosctl upgrade --nodes <ip> --image <installer-image>`, where the installer
image comes from the Image Factory for Talos v1.14. Roll back by hand with
`talosctl rollback`. Both are described in the
[upgrading
Talos](https://docs.siderolabs.com/talos/v1.14/configure-your-talos-cluster/lifecycle-management/upgrading-talos)
guide. On a container node the lab's upgrade was refused, so test upgrades
on machines, not on Docker.

### The Talos patch document

Patch only `defaults.enforce`. The default already exempts `kube-system`, and
a second exemptions list appended to it made the API server fail on duplicate
values in the lab. The older form, under `cluster.apiServer.admissionControl`,
fails validation on Talos 1.14. This writes the file that step 16 used, and
you pass it with `--config-patch-controlplanes @pss.yaml` when you create the
cluster:

```bash
printf '%s\n' 'apiVersion: v1alpha1' 'kind: KubeAdmissionControlConfig' 'name: PodSecurity' 'configuration:' '  defaults:' '    enforce: restricted' '    enforce-version: latest' > pss.yaml
```

### Checklist

- [ ] The MetalLB namespace is labelled before the chart installs.
- [ ] Only `enforce` is `privileged`, and the registry entry is reviewed
      before 2027-10-31.
- [ ] The chart archive is hashed against the index, and images are pinned
      by digest.
- [ ] The pool is sized per tier (advice) and kept outside DHCP ranges.
- [ ] Strict ARP is on for IPVS mode.
- [ ] Each segment is L2 or BGP, decided by whether a router sits in the path.
- [ ] A node OS upgrade cadence is written down, and etcd quorum is kept.
- [ ] One owner for etcd, and one for each component's end of life.
- [ ] etcd backups run on a schedule, and a restore has been tested.
- [ ] The Talos Cluster API provider status is checked.
- [ ] Storage drills run on a dedicated VM or cluster, not a shared host.

## Test your understanding

Each question has an answer in a drawer. Try the question before you open
it. Questions 2, 4 and 5 cover security.

**1. A Service of type `LoadBalancer` sits at `<pending>` on kind. What does
MetalLB add, and why does a second Service stay pending in this lab?**

<details><summary>Show answer</summary>

MetalLB adds a controller that assigns addresses from a pool, and a speaker
that announces each assigned address on the network. On kind nothing
implements `type: LoadBalancer`, so the first Service has no address until a
pool exists.

```bash
kubectl -n p10-08-app get svc
```

<!-- gate: output -->
```
NAME   TYPE           CLUSTER-IP   EXTERNAL-IP   PORT(S)        AGE
web    LoadBalancer   10.96.54.7   <pending>     80:31538/TCP   12s
```

Once the pool holds one address, the first Service takes it. In step 8 it
shows 172.18.255.200. The second Service asks for an address, the pool is
empty, and the controller records an `AllocationFailed` event with the message
"no available IPs". The Service stays pending.

```bash
kubectl -n p10-08-app get svc web-second
```

<!-- gate: output -->
```
NAME         TYPE           CLUSTER-IP      EXTERNAL-IP   PORT(S)        AGE
web-second   LoadBalancer   10.96.150.179   <pending>     80:32535/TCP   8s
```

Read [MetalLB's installation page](https://metallb.universe.tf/installation/)
for the chart, and the
[Service
page](https://kubernetes.io/docs/concepts/services-networking/service/#loadbalancer)
for what `type: LoadBalancer` expects from a provider.

</details>

**2. Why does `p10-08-metallb` carry `enforce` at `privileged` while `audit`
and `warn` are `restricted`, and what does the controller need? (security)**

<details><summary>Show answer</summary>

The speaker is the part that needs elevated permission. In the dry run in
step 4 the speaker's pod spec failed `restricted` four ways: host networking
(`hostNetwork=true`), a probe on a host address (`127.0.0.1`), the `NET_RAW`
capability, and no `runAsNonRoot`. The
[Pod Security
Standards](https://kubernetes.io/docs/concepts/security/pod-security-standards/)
forbid host namespaces at `baseline`, so the speaker needs `privileged`.
MetalLB's [installation page](https://metallb.universe.tf/installation/) says
the same about the speaker and asks for the namespace to be labelled
privileged.

The label is set on the namespace before the install (step 5): `enforce` at
`privileged`, and `audit` and `warn` at `restricted`. The install still
printed the `restricted` warnings for the speaker, so the gap stays visible in
the output. The controller does not need the exception. The chart renders
it as UID 65534 with `runAsNonRoot`, so it meets `restricted` on its own.

Lowering `enforce` is an exception. It needs a registry entry with its reason,
its chapter and an expiry within 12 months. The speaker cannot be turned off
here, because it is the component that announces the address. If a privilege
is needed only for an optional feature, turn that feature off instead. The
registry habit is in
[05.09](../05-security/09-running-security-on-a-platform-team.md).

</details>

**3. In layer 2 mode, how many nodes announce an address? What did step 11
prove, and what can the one-node lab not show?**

<details><summary>Show answer</summary>

One node announces each address. MetalLB's
[L2 configuration
notes](https://metallb.universe.tf/configuration/_advanced_l2_configuration/)
elect one node, and the other nodes serve as failover. Step 10 asks the
`ServiceL2Status` objects which node holds the address.

```bash
kubectl -n p10-08-metallb get servicel2statuses.metallb.io -o custom-columns=SERVICE:.status.serviceName,NAMESPACE:.status.serviceNamespace,NODE:.status.node
```

<!-- gate: output -->
```
SERVICE   NAMESPACE    NODE
web       p10-08-app   bookstore-control-plane
```

Step 11 checked the answer from the host. The host's neighbour entry for
172.18.255.200 held a MAC address, and that address matched the MAC of the
node container. So the host sent traffic for the address to the elected node.

<!-- gate: output -->
```
# ...
node container's MAC:   aa:03:9c:71:a8:6e
```

The lab cannot show failover. It has one node, so when that node stops
announcing there is no second node to take over. Failover between nodes needs
two or more nodes, and the MetalLB troubleshooting notes describe how to read
the announcing speaker for each Service. The lab also does not measure how
long failover takes. The timing numbers in the
[Cilium L2
documentation](https://docs.cilium.io/en/stable/network/l2-announcements/)
belong to Cilium, not MetalLB, and they should not be read across.

</details>

**4. A Talos node has no SSH and no shell. How do you run it, and what stops
a caller with no client certificate? (security)**

<details><summary>Show answer</summary>

Talos is managed through a gRPC API, and `talosctl` is the client for it. It
names the node with `-n` and the endpoint with `-e`, and it authenticates with
the client certificate in the `talosconfig` file that `talosctl gen config`
writes. Step 20 reads files and lists directories through the API.

```bash
talosctl -n 10.5.0.2 -e 10.5.0.2 read /etc/os-release
```

<!-- gate: output -->
```
NAME="Talos"
ID=talos
VERSION_ID=v1.14.8
# ...
```

The same step found no shell to reach. It counted zero of `sh`, `bash`, `ash`,
`ssh` and `sshd` in `/usr/bin`, and `/etc/ssh/sshd_config` does not exist. The
root filesystem is mounted read-only.

Step 22 is deliberate. A plain `curl` to the Talos API port, with no
certificate, is refused during the TLS handshake with the message
`tlsv13 alert certificate required`.

```bash
curl -sS -k --max-time 10 https://10.5.0.2:50000/ ; echo "curl exit code: $?"
```

<!-- gate: output -->
```
# ...
curl exit code: 55
```

The [Talos
overview](https://docs.siderolabs.com/talos/v1.14/overview/what-is-talos)
describes Talos as managed by a single, declarative gRPC API.

</details>

**5. Why did the first Pod Security patch fail validation, and why did a
later patch that validated still break the cluster? (security)**

<details><summary>Show answer</summary>

On Talos 1.14 the Pod Security default lives in a `KubeAdmissionControlConfig`
document. Step 21 reads it back as the `admissioncontrolconfigs` resource. The
older patch wrote `cluster.apiServer.admissionControl` instead, and
`talosctl validate` rejected it (step 15) with the message "admission control
plugin config is already set in v1alpha1 config". The
[Talos pod-security
guide](https://docs.siderolabs.com/kubernetes-guides/security/pod-security)
still shows the older form in its example, so check a patch against
`talosctl validate` for your version.

The patch in step 16 edits that document instead, so it validated. A later
patch also edited that document and validated, but it repeated the exemptions
list (`kube-system`). Talos appended that list to the default list, which
already exempts `kube-system`. A lab run logged the API server's refusal:
`PodSecurity invalid: exemptions.namespaces[1]: Duplicate value:
"kube-system"`. The API server did not start. That patch is not the one in
step 16. The step 16 patch sets only `defaults.enforce`, and the cluster came
up.

The fix is to set only the field that changes, `defaults.enforce`. Validation
checks the shape of the file. It does not check that the API server will start
with it, so run the cluster and confirm the API answers after any change to
this patch.

</details>

**6. Why is node rotation cited and not run, and what does the A/B scheme
promise?**

<details><summary>Show answer</summary>

Step 25 is deliberate. It ran `talosctl upgrade` against a node in the lab's
container mode, and Talos refused with the message "method is not supported in
container mode". The
[Talos docs for the Docker
platform](https://docs.siderolabs.com/talos/v1.14/platform-specific-installations/local-platforms/docker)
list `upgrade` and `reset` as unavailable in container mode. The lab can show
the refusal, but it cannot show a rotation, so the rotation is cited.

```bash
talosctl -n 10.5.0.3 -e 10.5.0.2 upgrade 2>&1 | head -5
```

The A/B scheme keeps the image the node was running before the upgrade. If the
new image fails to boot, Talos rolls back to the previous one, and
`talosctl rollback` does the same by hand. Talos also refuses an upgrade that
would lose etcd quorum. Upgrades are tested between adjacent minor releases.
The promise is a way back to the old image. It is not a check on your
workloads, so keep the [upgrade
notes](https://docs.siderolabs.com/talos/v1.14/configure-your-talos-cluster/lifecycle-management/upgrading-talos)
open when you plan a rotation.

</details>

**7. Of the five jobs a cloud did for you, which stay yours on EKS, GKE or AKS,
and which become yours on a rack?**

<details><summary>Show answer</summary>

The five jobs are an address for a `LoadBalancer` Service, replicated block
storage, the node image and its patching, cluster and node creation and replacement, and a
stable control-plane endpoint. The matrix in
[10.01](01-managed-kubernetes-model.md) puts the control plane and etcd with
the provider on EKS, GKE or AKS, and node pools and their upgrades with you.
In Diagram B of this chapter the provider owns the load balancer address, the
block volumes and the endpoint, and you still roll the node pools and ask for
the cluster.

On a rack all five become yours. The lab ran the first with MetalLB and the
node OS with Talos. Each of the others has a tool in the Further reading
below, and the rack owns the choice and the operation of each one.

</details>

## Further reading

- **Rosso et al., _Production Kubernetes_, ch.2, Deployment Models.** Managed
  versus self-managed clusters, and who operates the control plane.
- [MetalLB documentation](https://metallb.universe.tf/), including the
  [installation page](https://metallb.universe.tf/installation/) and the
  [troubleshooting notes](https://metallb.universe.tf/troubleshooting/).
- [Cilium L2
  announcements](https://docs.cilium.io/en/stable/network/l2-announcements/).
- [kube-vip documentation](https://kube-vip.io/docs/).
- [Talos Linux v1.14 documentation](https://docs.siderolabs.com/talos/v1.14/)
  and the [Talos pod-security
  guide](https://docs.siderolabs.com/kubernetes-guides/security/pod-security).
- [Flatcar update
  strategies](https://www.flatcar.org/docs/latest/updates-releases/releases/update-strategies/).
- [Cluster API book](https://cluster-api.sigs.k8s.io/).
- [Longhorn 1.13 documentation](https://longhorn.io/docs/1.13.0/), including
  [node failure
  handling](https://longhorn.io/docs/1.13.0/high-availability/node-failure/),
  and the [Rook documentation](https://rook.io/docs/rook/latest-release/),
  including [Ceph OSD
  management](https://rook.io/docs/rook/latest-release/Storage-Configuration/Advanced/ceph-osd-mgmt/).
- [Creating a highly available cluster with
  kubeadm](https://kubernetes.io/docs/setup/production-environment/tools/kubeadm/high-availability/).
