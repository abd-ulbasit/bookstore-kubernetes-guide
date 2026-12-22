# Part 19: Running Kubernetes yourself

Read this Part after [Part 08][part08]. The number only says it was added
last, and the site's navigation sorts it after Part 18. Nothing in Parts 09 to
18 depends on it.

Parts 00 to 18 work at the API. You ask the API server for objects, and the
cluster does the rest. [Chapter 08.03][ch0803] stops at the same line: it
finds the node that is NotReady and tells you what to do about it, but it does
not open the node. This Part does. It is the layer under the API, and every
chapter needs a shell on a node: the kubelet and its configuration, cgroups,
containerd, static Pods, etcd and kubeadm.

You need this layer if you run clusters yourself, on bare metal or on virtual
machines. You also need it on a managed service when a node misbehaves and the
provider's console shows only that it does. The managed control plane is
someone else's job. The kubelet, the runtime and the kernel on your nodes are
yours either way.

## How it relates to other Parts

Part 19 owns the hands-on work on a node and on a control plane. It does not
repeat what other Parts own, and it links to them instead.

- [Chapter 10.08][ch1008] owns the choices for bare metal and the
  distributions. Part 19 shows what those choices leave you to run.
- [Chapter 11.08][ch1108] owns the high-availability topology and etcd quorum.
  Part 19 runs the faults and the restores that it describes.
- [Chapter 08.03][ch0803] owns the NotReady runbook and the API-level triage.
  Part 19 picks up where `kubectl` stops answering.

Each of those chapters links forward to the chapter here that does the node
work.

## The rules for this Part

Every chapter follows the rule of Part 18: **no chapter is written before its
lab has run, and every command in it is pasted from a terminal that executed
it.** The security rules of the rest of the guide apply unchanged. Four of
them need a word here, because node work pulls against them.

**Each lab makes its own cluster.** The lab for chapter 19.NN creates a kind
cluster whose name starts with `p19-NN-` (19.01 uses `p19-01-kubelet`, 19.02
uses `p19-02-cgroups`) from a config that keeps the Pod Security admission config of
[`cluster-restricted-default.yaml`][kind-config], and deletes it at the end.
Nothing in this Part touches a cluster you already have. The labs are sized
for a small host, so run one at a time. The heavier ones say how much memory
they want.

**Node work goes through `docker exec`.** A kind node is a container, so the
labs reach the node with `docker exec`. Each chapter then names what you would
do on a real node: `kubectl debug node/...` with a debug profile, or SSH
through a bastion. A debug Pod that needs the host namespaces runs in a lab
namespace labelled `privileged`, which has an entry in
`security/namespace-exceptions.yaml` with its reason and its owner. It never
runs in `bookstore` or `default`.

**Node and control-plane files are output, not manifests.** A static Pod
manifest, a kubelet configuration and a kube-proxy configuration appear as
captured output under `<!-- gate: output -->`, or as the command that changed
them. They are never a YAML fence for you to apply. The security gates would
read a kube-apiserver static Pod as a workload and fail it, and applying it to
the API would not do what the page shows anyway.

**What kind cannot show is listed.** A kind node shares the host's kernel, so
a real kernel, a reboot, a disk and NUMA are out of reach. Each chapter ends
with a "Cited, not run" list that names what it left out and, where one
exists, the step that would let you run it on hardware you own.

## Chapter plan

Each line gives the number, the title and what the chapter is for. The
chapters are numbered in reading order. A chapter that has not landed is
named in plain text with a marker, and the marker turns into a link in the
pull request that adds the chapter.

- **[19.01 Kubelet configuration, eviction and node resource managers][ch1901]**
  (`01-kubelet-configuration-and-eviction.md`). The KubeletConfiguration and
  its drop-in directory, Capacity against Allocatable, eviction signals and
  victim order, and exclusive CPUs for a Guaranteed Pod.
- **[19.02 cgroups v2, CPU throttling and pressure stall
  information](02-cgroups-throttling-and-pressure.md).** The cgroup path from
  a Pod to its files, CFS throttling under a CPU limit with the latency
  measured, pressure stall information, and the Go runtime under a CPU limit
  and a memory limit (`GOMAXPROCS` and `GOMEMLIMIT`).
- **[19.03 The Pod start path, the container runtime and node
  debugging](03-pod-start-path-and-node-debugging.md).** Every step a Pod
  takes to start, each failure induced and read from the status, the event and
  `crictl`, the tools for a node you can reach, and exhaustion inside the Pod
  boundary: the process limit, open files and ephemeral ports.
- **[19.04 Node maintenance, failure and replacement][ch1904]**
  (`04-node-maintenance-and-failure.md`). The eviction API called directly, a
  stateful Pod stuck on a dead node, an automatic reboot with a lock, and a
  node replaced with a fresh identity.
- **[19.05 Control-plane failure drills][ch1905]**
  (`05-control-plane-failure-drills.md`). Triage when `kubectl` does not
  answer, then four faults injected, diagnosed and reverted: a broken API
  server manifest, a missing scheduler and controller manager, an expired
  client certificate, and a full etcd.
- **[19.06 etcd and control-plane state: keyspace, backup, restore and
  rebuild](06-etcd-backup-restore-and-rebuild.md).** What etcd holds and how
  a Secret is stored, a snapshot restored, an encrypted backup kept outside
  the cluster, a timed rebuild, and the disk under etcd read with fio's
  `fdatasync` test.
- **[19.07 Upgrades you run: kubeadm, certificates, skew and removed
  APIs](07-upgrades-certificates-and-version-skew.md).** The version skew
  policy as an upgrade order, certificate renewal, a one-minor kubeadm
  upgrade, and finding removed APIs before they break you.
- **[19.08 Clusters as objects: Cluster API and ClusterClass][ch1908]**
  (`08-cluster-api-and-clusterclass.md`). A workload cluster created from a
  ClusterClass, a Kubernetes version bump by one edit, a stopped worker
  replaced, and the cluster autoscaler, all through objects.

## Prerequisites

The first three chapters teach the node from the kubelet up, so read
[00.04][ch0004] and [00.05][ch0005] first if the control plane and the node
components are new to you. A working kind cluster from [chapter 00.07][ch0007]
shows the tools in use, and Docker runs the labs. Every lab needs a Linux or
macOS host that can run kind, and the smaller labs fit in about 2 GiB of free
memory. Chapters name the tools and versions they ran, taken from the terminal
that ran them, so this page names none.

Run these labs only on clusters you own. Several of them break a control plane
on purpose, and every one of them does it to a throwaway kind cluster.

[part08]: ../08-day-2-operations/01-cluster-lifecycle.md
[ch1904]: 04-node-maintenance-and-failure.md
[ch1908]: 08-cluster-api-and-clusterclass.md
[ch1905]: 05-control-plane-failure-drills.md
[ch0803]: ../08-day-2-operations/03-troubleshooting-playbook.md
[ch1008]: ../10-cloud-and-managed-kubernetes/08-self-managed-and-bare-metal.md
[ch1108]: ../11-advanced-production-patterns/08-ha-control-plane-and-etcd.md
[ch0004]: ../00-foundations/04-control-plane-deep-dive.md
[ch0005]: ../00-foundations/05-node-components.md
[ch0007]: ../00-foundations/07-local-cluster-setup.md
[kind-config]: ../examples/security-lab/kind/cluster-restricted-default.yaml
[ch1901]: 01-kubelet-configuration-and-eviction.md
