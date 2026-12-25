# 06: CSI in practice: snapshots, clones, expansion and storage failures

> One lab, the whole CSI path: install the snapshot controller and a driver on
> kind, then provision, snapshot, restore, clone and expand a claim, break each
> step on purpose and read the failure from events and sidecar logs, and watch a
> local volume fill up and lose its node.

**Estimated time:** ~35 min read · ~15 min hands-on (the lab is scripted; it
took about 8 minutes)

**Prerequisites:** [Part 03 ch.04](04-persistent-storage.md): StorageClass,
PVC, PV, reclaim policy and the CSI diagram this chapter runs ·
[Part 03 ch.05](05-stateful-data-patterns.md): the snapshot manifests that
could not run on kind · [Part 05 ch.02](../05-security/02-pod-security.md):
`restricted` and why a node plugin cannot meet it ·
[Part 05 ch.09](../05-security/09-running-security-on-a-platform-team.md): the
exceptions registry

**You'll know after this:**

- name the sidecar that owns each verb (create, attach, resize, snapshot) and
  read its log when a claim is stuck
- say which object holds what: CSIDriver, CSINode, StorageClass,
  VolumeSnapshotClass, VolumeSnapshot, VolumeSnapshotContent, VolumeAttachment
- take a snapshot, restore it into a new claim, clone a claim, and say which
  data each one returns
- expand a claim online, read FileSystemResizePending, and recover from a
  resize the driver cannot do
- tell a Pending claim with no class, a class no node satisfies and a claim
  waiting for its first consumer apart from the events
- explain what holds a deleted claim (`kubernetes.io/pvc-protection`) and what
  the kubelet's volume metrics say before a volume fills
- say why a Pod on a local volume cannot move when its node is lost, and what
  recovery then costs

<!-- tags: storage, csi, snapshots, volumesnapshot, clones, volume-expansion, pvc-protection, local-pv, storage-triage, kind -->

## Why this exists

[Part 03 ch.04](04-persistent-storage.md) ran on kind with the local-path
provisioner that ships with kind. That is not a CSI driver. So chapter 04 had
no VolumeAttachment to look at and no snapshot machinery to run. The next
chapter, [03.05](05-stateful-data-patterns.md), applied VolumeSnapshot
manifests in its third section, and on kind they could not run. The snapshot
API was not installed, and nothing on a default kind cluster installs it.

This chapter installs the missing pieces and runs them. That means the three
snapshot CRDs, the snapshot controller, and a CSI driver with its sidecars.
Then it runs the whole path: provision, attach, snapshot, restore, clone,
expand, and the failures that come with each step. Every failure is broken on
purpose and read back from events and logs, so you learn what the failure
looks like before you meet it in a real cluster.

The same prerequisite applies to backups. The backup chapter,
[Part 08 ch.02][b08], states it for backup work: a backup that uses
snapshots needs a snapshot controller and a class.
[Part 08 ch.06](../08-day-2-operations/06-restore-drills-and-cluster-migration.md)
reuses this driver for a backup tool, so the pins in this chapter are the ones
it uses.

One part of this chapter breaks a rule the guide enforces everywhere else. A
CSI node plugin needs privilege and host paths to do its job, so the namespace
it runs in cannot be `restricted`. The lab shows that refusal, then relabels
one namespace and records the exception. [Part 05 ch.02][s02] explains why
the node plugin cannot meet `restricted`, and [Part 05 ch.09][s09] covers the
registry the exception goes into.

## Mental model

A CSI driver is not one program. Kubernetes splits its work across API objects,
a set of sidecar containers, and the kubelet on each node. Each sidecar owns
one verb, and it makes one kind of call into the driver:

- **csi-provisioner** calls `CreateVolume` when a claim needs a volume that
  does not exist yet.
- **csi-attacher** calls `ControllerPublishVolume` for a VolumeAttachment,
  which records that a volume is attached to a node. It does that only for a
  driver that offers the call. For any other driver it marks the
  VolumeAttachment attached and does nothing else (step 5).
- **csi-resizer** calls `ControllerExpandVolume` when a claim asks for more
  space.
- **csi-snapshotter** calls `CreateSnapshot` and `DeleteSnapshot` for a
  VolumeSnapshotContent.

The kubelet and the node plugin do the mounts. The kubelet calls the node
plugin, and the node plugin stages and publishes the volume into the Pod. No
sidecar mounts anything, so when a Pod cannot start, the mount path is the
kubelet's logs and the node plugin's logs, not the sidecars.

Snapshots have one more piece. The snapshot controller watches VolumeSnapshot
objects and turns each one into a VolumeSnapshotContent, which the
csi-snapshotter then sends to the driver. The Kubernetes docs say who installs
it: "The CRDs and snapshot controller installations are the responsibility of
the Kubernetes distribution" ([Volume Snapshots][vs]). On kind nothing does
that for you, so this chapter does it by hand, at pinned versions.

The objects that hold the CSI state are these:

- **CSIDriver** records the driver and its flags, such as whether the driver
  needs an attach step before a Pod can use the volume.
- **CSINode** records, for each node, which drivers are registered there and
  the topology keys they use.
- **StorageClass** names a provisioner and its parameters. A claim asks for a
  class by name.
- **VolumeSnapshotClass** names the snapshot driver and the deletion policy the
  content it creates inherits. One class per driver can be marked default.
- **VolumeSnapshot** is a namespaced request for a snapshot of one claim.
- **VolumeSnapshotContent** is the record of the snapshot itself, one to one
  with its VolumeSnapshot.
- **VolumeAttachment** is one record per volume and node, and it shows whether
  the volume is attached there.

The lab's driver is the `csi-hostpathplugin` StatefulSet. It is one Pod that
holds the driver and every sidecar, which is the single-node test shape. The
driver's own example deploy is written that way
([csi-hostpath-plugin.yaml][hp-yaml]), and the project's drivers table says it
is for single-node tests only ([drivers][drivers]). A production install splits
the work. [Part 03 ch.04](04-persistent-storage.md) draws that shape: a
controller Deployment with the provisioner, attacher, resizer and snapshotter,
and a node DaemonSet with the node plugin on every worker. The split also
keeps the cluster-scoped RBAC of the controller sidecars (PV create and
delete, VolumeAttachment patch, snapshot content) out of the Pod that holds
the privileged container. Read the upstream
[provisioner `rbac.yaml`][prov-rbac] before you enable its secrets rules,
which are commented out; a driver that uses secrets must turn them on. The
lab keeps the single-Pod shape because it runs on one worker and needs no
more.

## Threats and controls

Storage adds threats that the earlier chapters did not have. The table keeps
only the ones this chapter's lab shows. Each row names the control the lab
uses and where the topic goes deeper.

| Threat | Control this chapter teaches | Where it goes deeper |
|---|---|---|
| The node plugin needs privilege and a host path, so its namespace cannot be `restricted` | One namespace labelled `enforce=privileged`, with audit and warn kept at `restricted`. Only the one container that mounts under the kubelet's directories with Bidirectional propagation is privileged. The namespace has a registry entry with a reason and an expiry | [Part 05 ch.02](../05-security/02-pod-security.md), [Part 05 ch.09](../05-security/09-running-security-on-a-platform-team.md) |
| A snapshot or a clone is a copy of the data | Kubernetes RBAC decides who can make one: `create` on `volumesnapshots` and `create` on `persistentvolumeclaims`, since a claim whose `dataSource` names a snapshot or a claim gets a copy of that data. Grant both only to the people and jobs that should hold a copy. A `Retain` deletion policy keeps the storage-side copy after the Kubernetes object is gone, so the class is a data-retention choice. The RBAC part is cited, not run: the lab acts as a cluster admin | [RBAC reference][rbac-ref], [Volume Snapshots](https://kubernetes.io/docs/concepts/storage/volume-snapshots/), [Volume cloning][clone], [Part 08 ch.02](../08-day-2-operations/02-backup-and-dr.md) |
| A claim is deleted while a Pod still uses it | `kubernetes.io/pvc-protection` holds the claim in Terminating until the Pod is gone. The lab deletes a claim under a running Pod to show it (step 13) | [Storage Object in Use Protection](https://kubernetes.io/docs/concepts/storage/persistent-volumes/#storage-object-in-use-protection), [reclaim](04-persistent-storage.md#reclaim) |
| A restore changes the volume mode of the data it copies, so a user reads it in a way its owner did not intend | The snapshot controller's `--prevent-volume-mode-conversion` flag, which defaults to true. Cited, not run | [external-snapshotter v8.7.1 README][ext-readme] |
| A resize the driver cannot do looks as if it is still going | Read the claim's conditions and `allocatedResourceStatuses`. Ask for a size the driver accepts, and the resize completes | [Recovering from failure when expanding volumes](https://kubernetes.io/docs/concepts/storage/persistent-volumes/#recovering-from-failure-when-expanding-volumes) |
| A local volume ties the data and the Pod to one node | A Pod on a local volume runs only on the node that has the volume. Recovery means a new volume on another node and a restore from a backup (steps 17 and 18) | [Local volumes](https://kubernetes.io/docs/reference/storage/volume-types/#local). Node loss and the out-of-service taint are in [Part 19 ch.04][c19-04] |
| A volume fills up with no warning | Watch the kubelet's volume metrics, and the `KubePersistentVolumeFillingUp` alert that reads them (step 16) | [Metrics reference](https://kubernetes.io/docs/reference/instrumentation/metrics/), [kubernetes-mixin storage alerts](https://github.com/kubernetes-sigs/kubernetes-mixin/blob/a819073e9cfae0ca5ddfec0c0dfd8058d9efefb6/alerts/storage_alerts.libsonnet) |

## Diagrams

### The objects, the sidecars and the driver (Mermaid)

The diagram shows the lab's shape. The snapshot controller runs in its own
namespace. The driver Pod sits on the worker with six containers, and only the
`hostpath` container is privileged. The sidecars reach the driver over a socket
in a shared directory.

```mermaid
flowchart TB
  api["API server"]
  snapctl["snapshot-controller<br/>namespace p03-06-snapshot"]
  subgraph worker["worker node"]
    kubelet["kubelet"]
    subgraph pod["Pod csi-hostpathplugin-0<br/>namespace p03-06-csi"]
      hp["hostpath<br/>privileged, the only one"]
      reg["node-driver-registrar"]
      att["csi-attacher"]
      prov["csi-provisioner"]
      rsz["csi-resizer"]
      snp["csi-snapshotter"]
    end
    dirs[("node directories<br/>/var/lib/kubelet/pods, plugins")]
  end
  snapctl -->|"watches VolumeSnapshot, creates VolumeSnapshotContent"| api
  prov -->|"watches claims"| api
  att -->|"VolumeAttachment"| api
  rsz -->|"watches claims"| api
  snp -->|"watches VolumeSnapshotContent"| api
  reg -->|"registers the driver"| kubelet
  kubelet -->|"NodeStageVolume, NodePublishVolume"| hp
  prov & att & rsz & snp -->|"calls the driver over a socket"| hp
  hp -.->|"mounts with Bidirectional propagation"| dirs
```

The driver container mounts the kubelet's pod and plugin directories with
bidirectional propagation. That is what lets it publish a volume into a Pod's
directory. It is also why the container needs privilege, and why the registry
entry for the namespace exists at all.

### Snapshot, restore and clone: which data you get (ASCII)

The lab runs all three against one claim, `data`, in one namespace. Step 5
writes `before-snapshot` to the marker file, and step 6 takes `snap1`. Then
the claim is changed: the marker becomes `changed` and a new file,
`after-snapshot`, is written. The restore and the clone are read back after
that. The table is the result, with the lab's values in it.

```
+-------------+------------------+------------------+------------------+
|             | snapshot         | restore          | clone            |
+-------------+------------------+------------------+------------------+
| made from   | the claim `data` | the snapshot     | the claim `data` |
|             |                  | `snap1`          |                  |
+-------------+------------------+------------------+------------------+
| new objects | VolumeSnapshot,  | a claim with     | a claim with     |
|             | and its Volume-  | dataSource:      | dataSource:      |
|             | SnapshotContent  | VolumeSnapshot   | PVC `data`       |
+-------------+------------------+------------------+------------------+
| copies the  | at creation of   | as they were in  | at creation of   |
| data        | the snapshot     | the snapshot     | the new claim    |
+-------------+------------------+------------------+------------------+
| namespace   | the claim's      | the snapshot's   | the source's     |
|             | (p03-06-app)     | (p03-06-app)     | (p03-06-app)     |
+-------------+------------------+------------------+------------------+
| marker file | before-snapshot  | before-snapshot  | changed          |
+-------------+------------------+------------------+------------------+
| after-      | not in it        | absent           | present          |
| snapshot    |                  |                  |                  |
+-------------+------------------+------------------+------------------+
```

Read the table this way. A snapshot is a point in time that stays put while
the claim changes. A restore is a new claim whose first contents are that
point in time, so it has the marker from step 5 and not the later file. A
clone is a new claim whose first contents are the live data at the moment it
was made, so it has the later file too.

The deletion policy on the snapshot class decides what happens to the stored
copy when the VolumeSnapshot is deleted. With `Retain`, the storage-side copy
stays behind. The lab's class says `Delete`, and deleting the VolumeSnapshot
removed its content (step 14). The lab did not check whether the restored and
cloned claims survive deleting their source, so this chapter does not say.

## Hands-on: CSI on a lab cluster, then its failures

**Run it with its script.** The blocks below show what
[labs/03-06.sh](../examples/security-lab/labs/03-06.sh) runs, with
[labs/03-06-teach.sh](../examples/security-lab/labs/03-06-teach.sh) for the
two subsections the lab header names, so do not paste them as they stand.

This section builds a CSI driver on a kind cluster, adds the snapshot API and
its controller, and then runs the driver under the `restricted` level the rest
of the guide uses. The first refusal is the point. The driver needs privileges
that `restricted` does not allow, so its namespace gets an exception with a
reason and an expiry, not a quiet downgrade.

The commands below are the ones the lab script runs, copied from the recorded
transcript, except for two shell functions, `watch_pvc` and `free_ratio`,
whose bodies are printed once before their first use. The output blocks are
copied from the same transcript, line for line.

**Start here directly.** The script makes and deletes a cluster of its own, so
nothing from an earlier chapter is needed. To keep what it builds and have it
checked, let `make lab-start CH=03.06` make the cluster
([how it works](../examples/labs/README.md)) and run the script with
`LAB_KEEP=1`. From the repository root:

```bash
LAB_KEEP=1 bash full-guide/examples/security-lab/labs/03-06.sh
```

With `LAB_KEEP=1` the script takes the cluster of that name, deletes no
cluster, and leaves the state after step 18. It needs a cluster in which it has
not run yet. To run it again, use `make lab-start` again. The cluster that
`make lab-start` makes has the nodes and the Pod Security default of the
script's own, from this file. The script turns etcd's disk flush off, as the
lab header explains, and so does the file:

```yaml
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
name: p03-06-csi
nodes:
  - role: control-plane
    image: kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5
    extraMounts:
      - hostPath: <repo>/full-guide/examples/security-lab/kind/pod-security-admission.yaml
        containerPath: /etc/kubernetes/policies/pod-security-admission.yaml
        readOnly: true
    kubeadmConfigPatches:
      - |
        apiVersion: kubeadm.k8s.io/v1beta4
        kind: ClusterConfiguration
        apiServer:
          extraArgs:
            - name: admission-control-config-file
              value: /etc/kubernetes/policies/pod-security-admission.yaml
          extraVolumes:
            - name: pod-security-config
              hostPath: /etc/kubernetes/policies
              mountPath: /etc/kubernetes/policies
              readOnly: true
              pathType: DirectoryOrCreate
        etcd:
          local:
            extraArgs:
              # Lab cluster only: never on a cluster whose data you need.
              - name: unsafe-no-fsync
                value: "true"
  - role: worker
    image: kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5
```

### Lab header

- **Tier A, on kind.** The script
  [`labs/03-06.sh`](../examples/security-lab/labs/03-06.sh) builds its own
  cluster, `p03-06-csi`, with one control plane and one worker. Both nodes run
  the node image for Kubernetes v1.37.0, pinned by digest in the kind config.
  The tools are kind v0.33.0 and kubectl v1.37.2. The recorded transcript is
  [`evidence/03-06.txt`](../examples/security-lab/evidence/03-06.txt). Run it
  only on a machine you own. It creates its own cluster, `p03-06-csi`, in its
  own kubeconfig, and touches no other.
- **Run it.** From the repository root:
  `bash full-guide/examples/security-lab/labs/03-06.sh`.
- **Second script, one node.** The script
  [`labs/03-06-teach.sh`](../examples/security-lab/labs/03-06-teach.sh) was
  recorded later, on its own one-node cluster, `p03-06-teach`, with the same
  pins. It covers "A snapshot with no class" in step 6 and "A claim's class
  cannot be changed" in step 12. Its run is
  [Actions run 51178325144](https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/51178325144).
  The driver and a claim with data were ready after 61 seconds, the run took
  82 seconds, the node container held 691 MiB, the memory pressure averages
  read zero, and it ended with `checks failed: 0`. Its transcript is the
  second part of
  [`evidence/03-06.txt`](../examples/security-lab/evidence/03-06.txt),
  numbered steps 10a to 10d and 16a to 16c.
- **Where it ran.** The lab host was full, so all seven harness runs went to a
  GitHub-hosted runner with 4 vCPU and about 16 GiB of memory. The final one
  is [Actions run 48932167509][run]. It ended with `checks failed: 0` and
  `total run time: 477 seconds`, and the cluster was ready after 49 seconds.
  The transcript header says "Runner recording" and "a kind cluster of 0
  nodes". That wording is the harness's reading for a script that builds its
  own cluster. The lab made a cluster of two nodes, the one in
  `kubectl get nodes` below. To run the script yourself you need a checkout
  of this repository (it reads the cluster's Pod Security admission file from
  `examples/security-lab/kind/`), `curl`, `sha256sum` or `shasum`, network
  access to github.com, raw.githubusercontent.com, dl.k8s.io,
  registry.k8s.io and Docker Hub (docker.io, for the kindest/node and busybox
  images), and a local Docker engine.
- **etcd without fsync.** The script sets etcd to `unsafe-no-fsync`, which skips
  the disk flush that makes etcd durable. It keeps a slow disk from stalling a
  disposable cluster. Never use it on a cluster whose data you need.
- **A local engine only.** The script refuses a remote Docker engine, because it
  runs `docker exec`, `docker stop` and `docker rm` against the node
  containers, and a kind node is a container on the machine that runs kind.
- **Versions.** Every third-party image is pinned by digest, and the full
  digests are in the script. The table gives each release and the start and
  end of its digest.

  | Component | Release | Digest |
  |---|---|---|
  | external-snapshotter (CRDs, snapshot-controller, csi-snapshotter) | v8.7.1 | snapshot-controller `sha256:d3c38937...bb2290`; csi-snapshotter `sha256:b534b99e...f093d425` |
  | csi-driver-host-path | v1.19.0 | hostpathplugin `sha256:3af7d1b5...f175c` |
  | csi-provisioner | v6.4.1 | `sha256:9e76a2c5...06829` |
  | csi-attacher | v4.13.1 | `sha256:b398d0f5...e1559` |
  | csi-resizer | v2.3.1 | `sha256:d5b040c2...625cc` |
  | csi-node-driver-registrar | v2.18.0 | `sha256:b7fefd08...af0c0` |
  | busybox (the test Pods) | 1.36 | `sha256:73aaf090...b11662` |

  The driver's own example deploy for v1.19.0 names older patch releases of
  the sidecars (csi-attacher v4.13.0, csi-provisioner v6.4.0, csi-resizer
  v2.3.0, csi-snapshotter v8.7.0) and still names hostpathplugin v1.18.0. The
  lab uses the newest patch of each ([example deploy][hp-yaml]), except
  node-driver-registrar: it stays at v2.18.0, as in the example deploy.
  v2.18.1 exists and is not in the recording. The
  kubernetes-csi site still lists external-snapshotter v8.2.0 as the latest
  release, so the lab follows the [repository's releases][releases].
- **Checksums.** The script checks kind and kubectl against the SHA-256 file
  each project publishes. kubernetes-csi publishes no checksum for its
  manifests, so the script pins SHA-256 values for the three snapshot CRDs and
  the five RBAC files that it computed from each tag on 2026-12-12. Treat
  those pins as your own record, not as a checksum the upstream project
  vouches for.
- **Memory.** The two `docker stats` readings in the transcript cover the node
  containers, which include every Pod, and exclude Docker and the rest of the
  host. At the largest point, with the driver, three claims, a snapshot and a
  resize in play, the control plane held 590.5 MiB and the worker 257.8 MiB,
  about 0.83 GiB together. The averages in `/proc/pressure/memory` read zero.
  The runner had 15.6 GiB, so these numbers say what the cluster holds, not
  how it behaves on a 7 GiB host.
- **Cleanup.** The script deletes its cluster, and an exit trap starts a
  stopped worker first so that a run stopped in the middle of step 17 still
  deletes cleanly. Nothing else is touched.
- **What did not work the first time.** Across the seven runs:
  - The first resize check gave up after 25 seconds, but the node-side step
    took between 34 and 67 seconds across the six recordings that reached it
    (57 seconds for the 2Gi resize and 60 for the 3Gi one in the final run),
    so the script now waits until the capacity changes.
  - A `kubectl` jsonpath filter with `!= null` is not supported, so the script
    does not use one.
  - The first attacher log filter looked for the word "attach", which the line
    that names the attacher's handler does not contain, so the answer to step
    5's open question was missing. The final run filters for the handler.
  - The FailedScheduling event for the lost-node Pod had not been emitted when
    the script read it, so the script now waits for it.
  - The first node-gone check matched an event left from the earlier drill
    while the Pod was still Running, so it now waits for a Pending Pod and
    reads that Pod's own event.
  - The final footprint read failed after the node was removed, so the
    footprint is now taken before that step.
  - The driver's upstream example runs every container privileged. The script
    drops that to the one container that mounts volumes. The sidecars ran
    unprivileged, with no capability and a read-only root filesystem.
- **Numbering.** The steps below are the `###` headings of this chapter. The
  transcript numbers its own `## step` lines differently, so this table maps
  one to the other.

  | Chapter step | Transcript step |
  |---|---|
  | 1 cluster and snapshot API | 1, 2, 3 |
  | 2 snapshot controller | 4 |
  | 3 driver refused, then admitted | 5, 6 |
  | 4 read what CSI added | 7 |
  | 5 claim, Pod, attachment | 8, 9 |
  | 6 snapshot | 10; 10a to 10d |
  | 7 restore | 11 |
  | 8 restore too small | 12 |
  | 9 clone | 13 |
  | 10 expand online | 14 |
  | 11 a resize the driver cannot do | 15 and the first footprint block |
  | 12 Pending claims | 16; 16a to 16c |
  | 13 pvc-protection | 17 |
  | 14 deleting a snapshot | 18 |
  | 15 static local volume | 19 |
  | 16 the volume fills up | 20 |
  | 17 the node is lost | 21 |
  | 18 the node returns, then does not | 22, 23, 24 and the second footprint block |

Not every file the script writes is shown, and some commands below name
files that exist only after you run it. The snapshot and driver manifests
are shown whole where they are applied. The files under `up/` are the
upstream CRDs and RBAC files that the script downloads and checks against
its pins. `csi-roles.yaml` and `csi-bindings.yaml` are those RBAC files with
the namespace rewritten, plus one ServiceAccount and its bindings for the
driver, and the script builds them (its `roles_only` loop and the block
that writes `csi-bindings.yaml`). `kind.yaml` is written in step 2 of the
script, and the `pod-NAME.yaml` files by its `pod` function. So a command
such as `kubectl apply -f csi-roles.yaml` works only in the directory where
the script ran. To follow along by hand, run the script, or read how it
writes each file and write your own.

### 1. The cluster and the snapshot API

The script first checks every pinned file. The checks print as follows.

<!-- gate: output -->
```
kind v0.33.0: sha256 aee6151561422756... matches the pin and the published file
kubectl v1.37.2: sha256 c04487523e7aa7d1... matches the pin and the published file
external-snapshotter v8.7.1 VolumeSnapshotClass CRD: sha256 75e6565aac2c0f29... matches the pin
external-snapshotter v8.7.1 VolumeSnapshotContent CRD: sha256 895a3c1e73b60f06... matches the pin
external-snapshotter v8.7.1 VolumeSnapshot CRD: sha256 b032116e987fb1d7... matches the pin
snapshot-controller v8.7.1 RBAC: sha256 99c4ac480b6c9563... matches the pin
csi-snapshotter v8.7.1 RBAC: sha256 de67f66412f17fab... matches the pin
csi-provisioner v6.4.1 RBAC: sha256 0ee8427b746a1d3b... matches the pin
csi-attacher v4.13.1 RBAC: sha256 3a38b5198b049692... matches the pin
csi-resizer v2.3.1 RBAC: sha256 3615af0d007d51e0... matches the pin
```

Next, check the tool versions.

```bash
kind version; kubectl version --client | head -1
```

<!-- gate: output -->
```
kind v0.33.0 go1.26.7 linux/amd64
Client Version: v1.37.2
```

Create the cluster. The script waits up to 240 seconds for it.

```bash
kind create cluster --config kind.yaml --kubeconfig "$KUBECONFIG" --wait 240s 2>&1 | grep -E 'Creating cluster|Set kubectl context'
```

<!-- gate: output -->
```
Creating cluster "p03-06-csi" ...
Set kubectl context to "kind-p03-06-csi"
```

The script then checks that the nodes are ready and the context is right. The
cluster was ready after 49 seconds in this run.

```bash
kubectl get nodes
```

<!-- gate: output -->
```
NAME                       STATUS   ROLES           AGE   VERSION
p03-06-csi-control-plane   Ready    control-plane   26s   v1.37.0
p03-06-csi-worker          Ready    <none>          12s   v1.37.0
```

```bash
kubectl get storageclass
```

<!-- gate: output -->
```
NAME                 PROVISIONER             RECLAIMPOLICY   VOLUMEBINDINGMODE      ALLOWVOLUMEEXPANSION   AGE
standard (default)   rancher.io/local-path   Delete          WaitForFirstConsumer   false                  23s
```

The default class is kind's local-path provisioner, which is not a CSI
driver.

```bash
kubectl get csidrivers,csinodes
```

<!-- gate: output -->
```
NAME                                              DRIVERS   AGE
csinode.storage.k8s.io/p03-06-csi-control-plane   0         26s
csinode.storage.k8s.io/p03-06-csi-worker          0         12s
```

kind installs no CSI driver: the `csinodes` list zero drivers, and no
CSIDriver object exists yet.

Nothing on a fresh kind cluster serves the snapshot API. Kubernetes does not
ship the VolumeSnapshot types as core API. The
[volume snapshots page][vs]
says that the CRDs and the snapshot controller are the responsibility of the
distribution. kind is not a distribution that installs them, so the lab
installs them itself.

```bash
kubectl get crd | grep snapshot
```

<!-- gate: output -->
```
No resources found
```

The lab applies the three CRDs from external-snapshotter v8.7.1.

```bash
kubectl apply -f up/crd-class.yaml -f up/crd-content.yaml -f up/crd-snapshot.yaml
```

<!-- gate: output -->
```
customresourcedefinition.apiextensions.k8s.io/volumesnapshotclasses.snapshot.storage.k8s.io created
customresourcedefinition.apiextensions.k8s.io/volumesnapshotcontents.snapshot.storage.k8s.io created
customresourcedefinition.apiextensions.k8s.io/volumesnapshots.snapshot.storage.k8s.io created
```

```bash
kubectl get crd | grep snapshot | awk '{print $1}'
```

<!-- gate: output -->
```
volumesnapshotclasses.snapshot.storage.k8s.io
volumesnapshotcontents.snapshot.storage.k8s.io
volumesnapshots.snapshot.storage.k8s.io
```

The lab installs these three CRDs and not the three group snapshot CRDs. The
note on VolumeGroupSnapshot under "How it works under the hood" says what the
group CRDs add and why this lab leaves them out.

Check which API versions the CRD serves. The `v1` version must be served and
stored, and `v1beta1` must not be served.

```bash
kubectl get crd volumesnapshots.snapshot.storage.k8s.io -o jsonpath='{range .spec.versions[*]}{.name} served={.served} storage={.storage}{"\n"}{end}'
```

<!-- gate: output -->
```
v1 served=true storage=true
v1beta1 served=false storage=false
```

The v8.7.1 CRDs carry validation rules written in CEL ([the VolumeSnapshot
CRD][crd-vs] has one that makes `persistentVolumeClaimName` immutable), and
the lab installs no validation webhook. The [v8.7.1 README][ext-readme] says
to install the webhook before an upgrade from v1beta1 to v1. This lab installs
v1 from scratch and upgrades nothing.

### 2. The snapshot controller

The snapshot controller runs in its own namespace, `p03-06-snapshot`, under
`restricted`, so its Pod carries the baseline in full. [01.01][baseline]
explains each field, and this Pod adds none. Save the namespace as
`snapshot-ns.yaml`. Beside each Pod Security mode the labels name the version,
`latest`:

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: p03-06-snapshot
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/enforce-version: latest
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/audit-version: latest
    pod-security.kubernetes.io/warn: restricted
    pod-security.kubernetes.io/warn-version: latest
```

The controller needs the API, so it keeps its ServiceAccount token
(`automountServiceAccountToken: true`) and runs as `snapshot-controller`, an
account the RBAC file creates. The baseline allows `true` only with a
dedicated ServiceAccount. Save the Deployment as `snapshot-controller.yaml`:

```yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: snapshot-controller
  namespace: p03-06-snapshot
spec:
  replicas: 1
  selector:
    matchLabels:
      app.kubernetes.io/name: snapshot-controller
  template:
    metadata:
      labels:
        app.kubernetes.io/name: snapshot-controller
    spec:
      serviceAccountName: snapshot-controller
      automountServiceAccountToken: true # it calls the API, with its own ServiceAccount
      securityContext:
        runAsNonRoot: true
        runAsUser: 65532
        runAsGroup: 65532
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: snapshot-controller
          image: registry.k8s.io/sig-storage/snapshot-controller:v8.7.1@sha256:d3c3893704c86f0fe428a6429c705b7103a653bea151db0fc5ab0fdb25bb2290 # v8.7.1
          args: ["--v=5", "--leader-election=true", "--feature-gates=CSIVolumeGroupSnapshot=false"]
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          resources:
            requests: {cpu: 10m, memory: 32Mi}
            limits: {memory: 128Mi}
          volumeMounts:
            - name: tmp
              mountPath: /tmp
      volumes:
        - name: tmp
          emptyDir: {}
```

The RBAC is the upstream file with its namespace rewritten to this lab's
namespace.

```bash
kubectl apply -f snapshot-ns.yaml -f up/rbac-snapshot-controller-ns.yaml
```

<!-- gate: output -->
```
namespace/p03-06-snapshot created
serviceaccount/snapshot-controller created
clusterrole.rbac.authorization.k8s.io/snapshot-controller-runner created
clusterrolebinding.rbac.authorization.k8s.io/snapshot-controller-role created
role.rbac.authorization.k8s.io/snapshot-controller-leaderelection created
rolebinding.rbac.authorization.k8s.io/snapshot-controller-leaderelection created
```

```bash
kubectl apply -f snapshot-controller.yaml
```

<!-- gate: output -->
```
deployment.apps/snapshot-controller created
```

```bash
kubectl -n p03-06-snapshot rollout status deploy/snapshot-controller --timeout=240s
```

<!-- gate: output -->
```
Waiting for deployment "snapshot-controller" rollout to finish: 0 of 1 updated replicas are available...
deployment "snapshot-controller" successfully rolled out
```

The controller is started with `--feature-gates=CSIVolumeGroupSnapshot=false`.
The v8.7.1 README says the feature gate is on by default and that, without the
group CRDs, the controller logs a warning and runs without the feature. The
flag is how the README says to silence that warning. The log shows the flag
taking effect and the version the controller reports.

```bash
kubectl -n p03-06-snapshot logs deploy/snapshot-controller | head -4 | cut -c1-150
```

<!-- gate: output -->
```
I1212 04:43:27.178072       1 feature_gate.go:477] "Warning: setting GA feature gate. It will be removed in a future release." featureGate="CSIVolumeG
I1212 04:43:27.178225       1 feature_gate.go:477] "Updated" featureGates={"CSIVolumeGroupSnapshot":false}
I1212 04:43:27.178247       1 main.go:184] "Version" version="v8.7.1"
I1212 04:43:27.178413       1 envvar.go:195] "Feature gate default state" feature="ClientsAllowCARotation" enabled=true
```

The script then checks that the controller is available. The check printed
`check: the snapshot controller is available: ok`.

### 3. The driver: refused under restricted, admitted with one exception

The driver lives in `p03-06-csi`. The namespace starts at `restricted`, like
every other namespace in this lab. Save it as `csi-ns.yaml`:

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: p03-06-csi
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/enforce-version: latest
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/audit-version: latest
    pod-security.kubernetes.io/warn: restricted
    pod-security.kubernetes.io/warn-version: latest
```

Save the driver as `csi-driver.yaml`. It holds the CSIDriver object and one
StatefulSet whose single Pod runs the driver and the five sidecars, the shape
of the upstream example. This is the one manifest in the chapter that does not
carry the baseline in full. Each gap is a field the driver needs, and the next
list names it:

```yaml
apiVersion: storage.k8s.io/v1
kind: CSIDriver
metadata:
  name: hostpath.csi.k8s.io
spec:
  volumeLifecycleModes: [Persistent]
  podInfoOnMount: true
  fsGroupPolicy: File
---
apiVersion: apps/v1
kind: StatefulSet
metadata:
  name: csi-hostpathplugin
  namespace: p03-06-csi
spec:
  serviceName: csi-hostpathplugin
  replicas: 1
  selector:
    matchLabels:
      app.kubernetes.io/name: csi-hostpathplugin
  template:
    metadata:
      labels:
        app.kubernetes.io/name: csi-hostpathplugin
    spec:
      serviceAccountName: csi-hostpathplugin-sa
      automountServiceAccountToken: true # the sidecars call the API, with this account
      securityContext:
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: hostpath
          image: registry.k8s.io/sig-storage/hostpathplugin:v1.19.0@sha256:3af7d1b51d7af6e1858fcb0f08d87c89b4cc64cc709adfa9d75320da8f2f175c # v1.19.0
          args: ["--drivername=hostpath.csi.k8s.io", "--v=5", "--endpoint=$(CSI_ENDPOINT)", "--nodeid=$(KUBE_NODE_NAME)"]
          env:
            - {name: CSI_ENDPOINT, value: "unix:///csi/csi.sock"}
            - name: KUBE_NODE_NAME
              valueFrom: {fieldRef: {fieldPath: spec.nodeName}}
          securityContext:
            privileged: true # mounts volumes into the kubelet's Pod directories
          resources:
            requests: {cpu: 10m, memory: 32Mi}
            limits: {memory: 128Mi}
          volumeMounts:
            - {name: socket-dir, mountPath: /csi}
            - {name: mountpoint-dir, mountPath: /var/lib/kubelet/pods, mountPropagation: Bidirectional}
            - {name: plugins-dir, mountPath: /var/lib/kubelet/plugins, mountPropagation: Bidirectional}
            - {name: csi-data-dir, mountPath: /csi-data-dir}
            - {name: dev-dir, mountPath: /dev}
        - name: node-driver-registrar
          image: registry.k8s.io/sig-storage/csi-node-driver-registrar:v2.18.0@sha256:b7fefd08651f00ac4df1a196ed4c621c2451fbb899297fe9fad9e36c667af0c0
          args: ["--v=5", "--csi-address=/csi/csi.sock", "--kubelet-registration-path=/var/lib/kubelet/plugins/csi-hostpath/csi.sock"]
          securityContext:
            runAsUser: 0
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          resources:
            requests: {cpu: 10m, memory: 32Mi}
            limits: {memory: 128Mi}
          volumeMounts:
            - {name: socket-dir, mountPath: /csi}
            - {name: registration-dir, mountPath: /registration}
        - name: csi-attacher
          image: registry.k8s.io/sig-storage/csi-attacher:v4.13.1@sha256:b398d0f5a30202b5261412023b24057bc5a493d8b2b5dad25ebf5c89966e1559
          args: ["--v=5", "--csi-address=/csi/csi.sock"]
          securityContext:
            runAsUser: 0
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          resources:
            requests: {cpu: 10m, memory: 32Mi}
            limits: {memory: 128Mi}
          volumeMounts:
            - {name: socket-dir, mountPath: /csi}
        - name: csi-provisioner
          image: registry.k8s.io/sig-storage/csi-provisioner:v6.4.1@sha256:9e76a2c599ffd7a66f08feeb62ddec61e3545eaa442f8f8f6a495569c0b06829
          args: ["-v=5", "--csi-address=/csi/csi.sock", "--feature-gates=Topology=true"]
          securityContext:
            runAsUser: 0
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          resources:
            requests: {cpu: 10m, memory: 32Mi}
            limits: {memory: 128Mi}
          volumeMounts:
            - {name: socket-dir, mountPath: /csi}
        - name: csi-resizer
          image: registry.k8s.io/sig-storage/csi-resizer:v2.3.1@sha256:d5b040c2f6ffb25127169feeb845aaf1fa3279e510d71fbebe386b5becc625cc
          args: ["-v=5", "-csi-address=/csi/csi.sock"]
          securityContext:
            runAsUser: 0
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          resources:
            requests: {cpu: 10m, memory: 32Mi}
            limits: {memory: 128Mi}
          volumeMounts:
            - {name: socket-dir, mountPath: /csi}
        - name: csi-snapshotter
          image: registry.k8s.io/sig-storage/csi-snapshotter:v8.7.1@sha256:b534b99edb61a5f95e297da8e2a133d36e27ad098e2f643393986e86f093d425
          args: ["-v=5", "--csi-address=/csi/csi.sock"]
          securityContext:
            runAsUser: 0
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          resources:
            requests: {cpu: 10m, memory: 32Mi}
            limits: {memory: 128Mi}
          volumeMounts:
            - {name: socket-dir, mountPath: /csi}
      volumes:
        - name: socket-dir
          hostPath: {path: /var/lib/kubelet/plugins/csi-hostpath, type: DirectoryOrCreate}
        - name: mountpoint-dir
          hostPath: {path: /var/lib/kubelet/pods, type: DirectoryOrCreate}
        - name: registration-dir
          hostPath: {path: /var/lib/kubelet/plugins_registry, type: Directory}
        - name: plugins-dir
          hostPath: {path: /var/lib/kubelet/plugins, type: Directory}
        - name: csi-data-dir
          hostPath: {path: /var/lib/csi-hostpath-data, type: DirectoryOrCreate}
        - name: dev-dir
          hostPath: {path: /dev, type: Directory}
```

- **`privileged: true`, on `hostpath` only.** The driver container creates the
  mounts that appear inside other Pods, so it has to mount under the
  kubelet's directories. Kubernetes allows `Bidirectional` mount propagation
  only in a privileged container ([mount propagation][mountprop]).
- **`hostPath` volumes.** Six of them: the socket directory the sidecars share
  with the driver, the kubelet's `pods` and `plugins` directories, the
  `plugins_registry` directory the registrar writes to, the driver's data
  directory and `/dev`. The `pods` and `plugins` mounts use
  `mountPropagation: Bidirectional`, so a mount the driver makes there is
  visible on the host.
- **`runAsUser: 0` on the five sidecars.** They run as root only to reach the
  socket that the privileged driver container creates. Each one has
  `allowPrivilegeEscalation: false`, a read-only root filesystem and every
  capability dropped. No container sets `runAsNonRoot`.
- **`automountServiceAccountToken: true`.** The sidecars call the API server,
  so the Pod keeps a token for its dedicated ServiceAccount,
  `csi-hostpathplugin-sa`.
- **The CSIDriver object.** It sets `podInfoOnMount` and
  `fsGroupPolicy: File`. The script leaves out `attachRequired`, which
  defaults to true. Step 4 reads all three back.

The upstream example goes further and makes every sidecar privileged too,
with the comment that this is "necessary only for systems with SELinux"
([example deploy][hp-yaml]). This lab ran on an Ubuntu runner, not a SELinux
host, so that claim is untested here. The sidecars ran unprivileged on kind,
and a reader on an SELinux host might need what the example says. The script
also leaves out upstream's `livenessprobe` sidecar and the health probes.

The upstream RBAC files for the four sidecars are applied with the namespace
rewritten, and one ServiceAccount and its bindings serve the whole Pod. Now
apply everything to the `restricted` namespace. This is a deliberate refusal:
the StatefulSet is accepted and its Pod is not. The apply prints a Pod
Security warning, which the script cuts to 200 characters.

```bash
kubectl apply -f csi-ns.yaml -f csi-roles.yaml -f csi-bindings.yaml -f csi-driver.yaml 2>&1 | cut -c1-200
```

<!-- gate: output -->
```
namespace/p03-06-csi created
clusterrole.rbac.authorization.k8s.io/external-provisioner-runner created
role.rbac.authorization.k8s.io/external-provisioner-cfg created
clusterrole.rbac.authorization.k8s.io/external-attacher-runner created
role.rbac.authorization.k8s.io/external-attacher-cfg created
clusterrole.rbac.authorization.k8s.io/external-resizer-runner created
role.rbac.authorization.k8s.io/external-resizer-cfg created
clusterrole.rbac.authorization.k8s.io/external-snapshotter-runner created
role.rbac.authorization.k8s.io/external-snapshotter-leaderelection created
serviceaccount/csi-hostpathplugin-sa created
clusterrolebinding.rbac.authorization.k8s.io/csi-hostpathplugin-external-attacher-runner created
rolebinding.rbac.authorization.k8s.io/csi-hostpathplugin-external-attacher-cfg created
clusterrolebinding.rbac.authorization.k8s.io/csi-hostpathplugin-external-provisioner-runner created
rolebinding.rbac.authorization.k8s.io/csi-hostpathplugin-external-provisioner-cfg created
clusterrolebinding.rbac.authorization.k8s.io/csi-hostpathplugin-external-resizer-runner created
rolebinding.rbac.authorization.k8s.io/csi-hostpathplugin-external-resizer-cfg created
clusterrolebinding.rbac.authorization.k8s.io/csi-hostpathplugin-external-snapshotter-runner created
rolebinding.rbac.authorization.k8s.io/csi-hostpathplugin-external-snapshotter-leaderelection created
csidriver.storage.k8s.io/hostpath.csi.k8s.io created
Warning: would violate PodSecurity "restricted:latest": privileged (container "hostpath" must not set securityContext.privileged=true), allowPrivilegeEscalation != false (container "hostpath" must set
statefulset.apps/csi-hostpathplugin created
```

No Pod exists yet.

```bash
kubectl -n p03-06-csi get pods
```

<!-- gate: output -->
```
No resources found in p03-06-csi namespace.
```

The StatefulSet controller records why it could not create the Pod in its
events. The script prints the first FailedCreate message, with each violation
on its own line.

```bash
kubectl -n p03-06-csi get events --field-selector reason=FailedCreate -o jsonpath='{.items[0].message}' | sed 's/), /),\n/g; s/^/  /'; echo
```

<!-- gate: output -->
```
  Create Pod csi-hostpathplugin-0 in StatefulSet csi-hostpathplugin failed error: pods "csi-hostpathplugin-0" is forbidden: violates PodSecurity "restricted:latest": privileged (container "hostpath" must not set securityContext.privileged=true),
allowPrivilegeEscalation != false (container "hostpath" must set securityContext.allowPrivilegeEscalation=false),
unrestricted capabilities (container "hostpath" must set securityContext.capabilities.drop=["ALL"]),
restricted volume types (volumes "socket-dir", "mountpoint-dir", "registration-dir", "plugins-dir", "csi-data-dir", "dev-dir" use restricted volume type "hostPath"),
runAsNonRoot != true (pod or containers "hostpath", "node-driver-registrar", "csi-attacher", "csi-provisioner", "csi-resizer", "csi-snapshotter" must set securityContext.runAsNonRoot=true),
runAsUser=0 (containers "node-driver-registrar", "csi-attacher", "csi-provisioner", "csi-resizer", "csi-snapshotter" must not set runAsUser=0)
```

Read the list as a list of gaps. The `hostpath` container sets `privileged`,
allows privilege escalation and does not drop capabilities. Six volumes are
`hostPath` volumes, which `restricted` does not allow. The sidecars set
`runAsUser=0`, and no container sets `runAsNonRoot=true`. That is the
manifest above, field for field.

The driver needs most of this, and the lab does not pretend otherwise. The
refusal is the evidence that the namespace needs an exception. The lab
relabels the namespace so `enforce` allows `privileged`, and it keeps `audit`
and `warn` at `restricted`. The namespace then still reports each violation,
and only the enforcement changes.

```bash
kubectl label ns p03-06-csi pod-security.kubernetes.io/enforce=privileged --overwrite
```

<!-- gate: output -->
```
namespace/p03-06-csi labeled
```

The exception has a registry entry, `p03-06-csi`, in
`security/namespace-exceptions.yaml`, with an expiry of 2027-11-30. The entry
gives the reason, the upstream manifest that demands the privilege and this
chapter. Without an entry and an expiry, the exception would stay in the
cluster with no record of why. [Part 05 ch.09][s09] covers the registry and
the two gates that read it.

Once the label is set, the StatefulSet rolls out and its Pod starts.

```bash
kubectl -n p03-06-csi rollout status sts/csi-hostpathplugin --timeout=300s
```

<!-- gate: output -->
```
Waiting for 1 pods to be ready...
partitioned roll out complete: 1 new pods have been updated...
```

```bash
kubectl -n p03-06-csi get pods
```

<!-- gate: output -->
```
NAME                   READY   STATUS    RESTARTS   AGE
csi-hostpathplugin-0   6/6     Running   0          9s
```

The Pod has six containers. The list comes from the Pod spec.

```bash
kubectl -n p03-06-csi get pod csi-hostpathplugin-0 -o jsonpath='{range .spec.containers[*]}{.name}{"\n"}{end}'
```

<!-- gate: output -->
```
hostpath
node-driver-registrar
csi-attacher
csi-provisioner
csi-resizer
csi-snapshotter
```

The script checks that the driver Pod is ready and prints
`check: the driver Pod is Ready: ok`.

Only the `hostpath` container is privileged, and the five sidecars carry no
capability. That is what keeps the exception small: a privileged container
that the namespace holds alone, with the rest of the lab in namespaces that
stay `restricted`.

### 4. Read what CSI added

With the driver running, the cluster has new objects to read. The CSIDriver
object describes the driver to the cluster. Its fields come from the
[CSIDriver reference][csidriver-ref].

```bash
kubectl get csidriver hostpath.csi.k8s.io -o jsonpath='attachRequired={.spec.attachRequired} podInfoOnMount={.spec.podInfoOnMount} fsGroupPolicy={.spec.fsGroupPolicy} modes={.spec.volumeLifecycleModes}{"\n"}'
```

<!-- gate: output -->
```
attachRequired=true podInfoOnMount=true fsGroupPolicy=File modes=["Persistent"]
```

`attachRequired=true` means the driver expects an attach step before a volume
is used on a node. The csi-attacher sidecar answers it, and what it does
depends on the driver (step 5). The script did not set the field, because
true is the default. `podInfoOnMount` tells the
driver to receive the Pod's details when it mounts a volume.
`fsGroupPolicy=File` lets the kubelet apply `fsGroup` to files on the volume.
`modes` lists `Persistent` only, so this driver offers no ephemeral inline
volumes.

The CSINode object records which drivers are on which node. Its fields are
described in the [CSINode reference][csinode-ref].

```bash
kubectl get csinode -o custom-columns=NODE:.metadata.name,DRIVERS:.spec.drivers[*].name,TOPOLOGY:.spec.drivers[*].topologyKeys
```

<!-- gate: output -->
```
NODE                       DRIVERS               TOPOLOGY
p03-06-csi-control-plane   <none>                <none>
p03-06-csi-worker          hostpath.csi.k8s.io   [topology.hostpath.csi/node]
```

The worker now lists the driver with the topology key
`topology.hostpath.csi/node`. The control plane lists nothing, because the
driver is not registered there. A key in the CSINode means the kubelet
labels the node with it, and step 12 uses that label. The label shows up as
a column when you ask for it:

```bash
kubectl get nodes -L topology.hostpath.csi/node
```

<!-- gate: output -->
```
NAME                       STATUS   ROLES           AGE   VERSION   NODE
p03-06-csi-control-plane   Ready    control-plane   40s   v1.37.0
p03-06-csi-worker          Ready    <none>          26s   v1.37.0   p03-06-csi-worker
```

The worker carries the label, and its value is the node's own name. The
control plane carries none.

The node-driver-registrar sidecar registers the driver with the kubelet. Its
log shows the registration.

```bash
kubectl -n p03-06-csi logs csi-hostpathplugin-0 -c node-driver-registrar | grep -iE 'registered|Registration' | head -3 | cut -c1-180
```

<!-- gate: output -->
```
I1212 04:43:31.243130       1 node_register.go:56] "Starting Registration Server" socketPath="/registration/hostpath.csi.k8s.io-reg.sock"
I1212 04:43:31.243276       1 node_register.go:66] "Registration Server started" socketPath="/registration/hostpath.csi.k8s.io-reg.sock"
I1212 04:43:31.599548       1 main.go:102] "Received NotifyRegistrationStatus call" status="plugin_registered:true"
```

The last line is the one that matters. The kubelet has accepted the driver,
and the CSINode object on the worker shows it. The next steps use this driver
for snapshots, clones, expansion and the failures that follow from them.

### 5. A claim waits, then a Pod provisions and attaches it

This step sets up the classes, one claim and the Pod that writes to it.
Everything runs in namespace `p03-06-app`, which is `restricted`, so every
Pod carries the baseline from [01.01][baseline] in full. The script creates
that namespace the way it made the other two, with the same labels (all three
modes at `restricted`) and its own name, and makes it the default namespace of
the kubectl context. Neither action prints anything.

The StorageClass uses the `hostpath.csi.k8s.io` driver with
`volumeBindingMode: WaitForFirstConsumer` and `allowVolumeExpansion: true`.
The VolumeSnapshotClass uses the same driver with `deletionPolicy: Delete`,
so the storage behind a snapshot is removed when its VolumeSnapshot is
deleted. Save the two classes as `classes.yaml` and the claim as
`pvc-data.yaml`.

```yaml
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  name: csi-hostpath-sc
provisioner: hostpath.csi.k8s.io
reclaimPolicy: Delete
volumeBindingMode: WaitForFirstConsumer
allowVolumeExpansion: true
---
apiVersion: snapshot.storage.k8s.io/v1
kind: VolumeSnapshotClass
metadata:
  name: csi-hostpath-snapclass
driver: hostpath.csi.k8s.io
deletionPolicy: Delete
```

```yaml
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: data
  namespace: p03-06-app
spec:
  storageClassName: csi-hostpath-sc
  accessModes: ["ReadWriteOnce"]
  resources:
    requests:
      storage: 1Gi
```

```bash
kubectl apply -f classes.yaml -f pvc-data.yaml
```

<!-- gate: output -->
```text
storageclass.storage.k8s.io/csi-hostpath-sc created
volumesnapshotclass.snapshot.storage.k8s.io/csi-hostpath-snapclass created
persistentvolumeclaim/data created
```

The claim is `Pending` on purpose. With `WaitForFirstConsumer`, nothing is
provisioned until a Pod that uses the claim is scheduled. Check the claim
after five seconds, then read its events.

```bash
sleep 5; kubectl get pvc data
```

<!-- gate: output -->
```text
NAME   STATUS    VOLUME   CAPACITY   ACCESS MODES   STORAGECLASS      VOLUMEATTRIBUTESCLASS   AGE
data   Pending                                      csi-hostpath-sc   <unset>                 5s
```

```bash
kubectl describe pvc data | grep -A3 '^Events'
```

<!-- gate: output -->
```text
Events:
  Type    Reason                Age   From                         Message
  ----    ------                ----  ----                         -------
  Normal  WaitForFirstConsumer  5s    persistentvolume-controller  waiting for first consumer to be created before binding
```

The event is `Normal`, not `Warning`. The claim is waiting, not broken. The
Pod below is the consumer that starts provisioning. It is the baseline with
one claim volume at `/data` and an `emptyDir` at `/tmp`. Its command writes
the marker file that the rest of the chapter reads.

```bash
cat pod-writer.yaml
```

<!-- gate: output -->
```text
apiVersion: v1
kind: Pod
metadata:
  name: writer
  namespace: p03-06-app
spec:
  automountServiceAccountToken: false
  terminationGracePeriodSeconds: 1
  securityContext:
    runAsNonRoot: true
    runAsUser: 65532
    runAsGroup: 65532
    fsGroup: 65532
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: app
      image: busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662 # 1.36
      command: ["sh", "-c"]
      args:
        - |
          echo before-snapshot > /data/marker
          sleep 86400
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
      resources:
        requests: {cpu: 10m, memory: 16Mi}
        limits: {memory: 32Mi}
      volumeMounts:
        - {name: data, mountPath: /data}
        - {name: tmp, mountPath: /tmp}
  volumes:
    - name: data
      persistentVolumeClaim:
        claimName: data
    - name: tmp
      emptyDir: {}
```

Two fields need a word. `fsGroup` is the baseline field for a Pod that writes
to a volume, and the driver's `fsGroupPolicy: File` (step 4) lets the kubelet
apply it. `terminationGracePeriodSeconds: 1` only keeps the lab's deletions
quick.

Later steps need more Pods, and they are all this one with three values
changed: the Pod's name, the claim it mounts and the command that runs before
`sleep 86400`. The script writes each from one template, as `pod-NAME.yaml`.
The table lists the changes, so that each later step can name its Pod:

| Pod | Step | `claimName` | Command before `sleep 86400` |
|---|---|---|---|
| `restored` | 7 | `restored` | `echo restored-pod-read:; cat /data/marker; ls /data` |
| `restored-small` | 8 | `restored-small` | `true` |
| `cloned` | 9 | `cloned` | `echo cloned-pod-read:; cat /data/marker; ls /data` |
| `nowhere` | 12 | `nowhere` | `true` |
| `no-class` | 12 | `no-class` | `true` |
| `moved` | 12 | `data-moved` | `true` |
| `holder` | 13 | `held` | `echo held > /data/marker` |
| `filler` | 15 | `small` | `dd if=/dev/zero of=/data/fill bs=64k count=250 2>&1 \| tail -1` |

Apply the writer and wait for it to be ready.

```bash
kubectl apply -f pod-writer.yaml
```

<!-- gate: output -->
```text
pod/writer created
```

```bash
kubectl wait --for=condition=Ready pod/writer --timeout=180s
```

<!-- gate: output -->
```text
pod/writer condition met
```

Now the claim is bound. The provisioner created a PersistentVolume for it.

```bash
kubectl get pvc data
```

<!-- gate: output -->
```text
NAME   STATUS   VOLUME                                     CAPACITY   ACCESS MODES   STORAGECLASS      VOLUMEATTRIBUTESCLASS   AGE
data   Bound    pvc-d81d2d0b-a3bd-4a45-b193-1f8755c7280b   1Gi        RWO            csi-hostpath-sc   <unset>                 16s
```

```bash
kubectl get pv
```

<!-- gate: output -->
```text
NAME                                       CAPACITY   ACCESS MODES   RECLAIM POLICY   STATUS   CLAIM             STORAGECLASS      VOLUMEATTRIBUTESCLASS   REASON   AGE
pvc-d81d2d0b-a3bd-4a45-b193-1f8755c7280b   1Gi        RWO            Delete           Bound    p03-06-app/data   csi-hostpath-sc   <unset>                          11s
```

A VolumeAttachment is the object that records the attach step. Here there is
one, for the worker.

```bash
kubectl get volumeattachment
```

<!-- gate: output -->
```text
NAME                                                                   ATTACHER              PV                                         NODE                ATTACHED   AGE
csi-8a2bd315b8f226776a9bd5ff7934dd7e56f463a508ee0cdefd14374d809f5e19   hostpath.csi.k8s.io   pvc-d81d2d0b-a3bd-4a45-b193-1f8755c7280b   p03-06-csi-worker   true       10s
```

The VolumeAttachment reads `ATTACHED true` on `p03-06-csi-worker`, but
nothing was attached to that node. The hostpath driver starts with
`--enable-attach=false` by default, so it does not offer
`ControllerPublishVolume` ([main.go at v1.19.0][hp-main]). When a driver
lacks that capability, the csi-attacher falls back to a trivial handler,
which only marks each VolumeAttachment attached. It adds no finalizer, and
there is nothing to detach when the attachment goes away ([main.go][ea-main],
[trivial_handler.go][ea-trivial], both at v4.13.1). The attacher log below
shows which handler this run chose. So the `true` is a bookkeeping record.
The real attach and detach case, with a finalizer on the attachment, needs
the driver started with `--enable-attach` or a driver that attaches disks.
[Chapter 19.04][c19-04-va] runs it with attach on.

```bash
kubectl exec writer -- cat /data/marker
```

<!-- gate: output -->
```text
before-snapshot
```

The claim has a condition for Pod use. The PVC protection controller sets
`Unused` to `False` with reason `PodUsingPVC` while a Pod uses the claim.
This is beta in Kubernetes 1.37 and on by default. See [unused PVC
tracking][unused-pvc].

```bash
kubectl get pvc data -o jsonpath='{range .status.conditions[*]}{.type}={.status} {.reason}{"\n"}{end}'
```

<!-- gate: output -->
```text
Unused=False PodUsingPVC
```

The provisioner logs the `CreateVolume` call. The grep below printed no line
in the recorded run, so the chapter has no captured line for it. The PV
above is the result of that call.

```bash
kubectl -n p03-06-csi logs csi-hostpathplugin-0 -c csi-provisioner | grep -E 'GRPC call: /csi.v1.Controller/CreateVolume' | head -1 | cut -c1-170
```

The attacher says which handler it chose when it starts. An earlier recording
of this lab filtered the log for the word "attach", which does not match this
line, so the line was missing there. This one filters for the handler:

```bash
kubectl -n p03-06-csi logs csi-hostpathplugin-0 -c csi-attacher | grep -E 'using (trivial|real CSI) handler' | head -1 | cut -c1-170
```

<!-- gate: output -->
```text
I1212 04:43:32.880316       1 main.go:260] "CSI driver does not support ControllerPublishUnpublish, using trivial handler" driver="hostpath.csi.k8s.io"
```

The node plugin stages the volume and then publishes it into the Pod.

```bash
kubectl -n p03-06-csi logs csi-hostpathplugin-0 -c hostpath | grep -E 'GRPC call: /csi.v1.Node/(NodePublishVolume|NodeStageVolume)' | head -2 | cut -c1-170
```

<!-- gate: output -->
```text
I1212 04:43:52.637315       1 server.go:98] GRPC call: /csi.v1.Node/NodeStageVolume
I1212 04:43:52.641773       1 server.go:98] GRPC call: /csi.v1.Node/NodePublishVolume
```

The claim is `Bound`. The provisioner made the volume, and the kubelet staged
and published it on the worker. The Pod can write to `/data`.

### 6. A snapshot, then the data changes

A VolumeSnapshot names the claim as its source. The class sets the driver and
the deletion policy. The snapshot is taken from the live claim, which still
holds only the marker.

```bash
cat snap1.yaml
```

<!-- gate: output -->
```text
apiVersion: snapshot.storage.k8s.io/v1
kind: VolumeSnapshot
metadata:
  name: snap1
  namespace: p03-06-app
spec:
  volumeSnapshotClassName: csi-hostpath-snapclass
  source:
    persistentVolumeClaimName: data
```

```bash
kubectl apply -f snap1.yaml
```

<!-- gate: output -->
```text
volumesnapshot.snapshot.storage.k8s.io/snap1 created
```

```bash
kubectl wait volumesnapshot/snap1 --for=jsonpath='{.status.readyToUse}'=true --timeout=120s
```

<!-- gate: output -->
```text
volumesnapshot.snapshot.storage.k8s.io/snap1 condition met
```

```bash
kubectl get volumesnapshot snap1
```

<!-- gate: output -->
```text
NAME    READYTOUSE   SOURCEPVC   SOURCESNAPSHOTCONTENT   RESTORESIZE   SNAPSHOTCLASS            SNAPSHOTCONTENT                                    CREATIONTIME   AGE
snap1   true         data                                1Gi           csi-hostpath-snapclass   snapcontent-1489c70a-86bb-4744-8556-6d832b926e7d   1s             1s
```

The VolumeSnapshotContent is the cluster-scoped object that holds the
storage-side record. Read its driver, deletion policy, readiness and size
with custom columns.

```bash
kubectl get volumesnapshotcontent -o custom-columns=NAME:.metadata.name,DRIVER:.spec.driver,POLICY:.spec.deletionPolicy,READY:.status.readyToUse,SIZE:.status.restoreSize
```

<!-- gate: output -->
```text
NAME                                               DRIVER                POLICY   READY   SIZE
snapcontent-1489c70a-86bb-4744-8556-6d832b926e7d   hostpath.csi.k8s.io   Delete   true    1073741824
```

The `SIZE` column is in bytes. 1073741824 bytes is 1 GiB, the size of the
claim. The two controllers that made the content left their lines in their
logs. The snapshot controller creates the content, and the `csi-snapshotter`
sidecar calls `CreateSnapshot` on the driver.

```bash
kubectl -n p03-06-csi logs csi-hostpathplugin-0 -c csi-snapshotter | grep -E 'CreateSnapshot' | head -1 | cut -c1-170
```

<!-- gate: output -->
```text
I1212 04:43:54.794060       1 snapshot_controller.go:92] syncContent: Call CreateSnapshot for content snapcontent-1489c70a-86bb-4744-8556-6d832b926e7d
```

```bash
kubectl -n p03-06-snapshot logs deploy/snapshot-controller | grep -E 'createSnapshotContent: Creating' | head -1 | cut -c1-170
```

<!-- gate: output -->
```text
I1212 04:43:54.785269       1 snapshot_controller.go:723] createSnapshotContent: Creating content for snapshot p03-06-app/snap1 through the plugin ...
```

The snapshot is ready. Now the data changes. The writer overwrites the
marker and adds a second file. The snapshot does not see either change.

```bash
kubectl exec writer -- sh -c 'echo changed > /data/marker; echo new-file > /data/after-snapshot; ls /data; cat /data/marker'
```

<!-- gate: output -->
```text
after-snapshot
marker
changed
```

The claim now holds `changed` and `after-snapshot`. Whatever the restore
reads in the next step has to come from the snapshot, not from this claim.

#### A snapshot with no class

This subsection was recorded later, on a separate one-node cluster,
`p03-06-teach`, from
[`labs/03-06-teach.sh`](../examples/security-lab/labs/03-06-teach.sh),
with the same pins as the rest of the chapter. To repeat it by hand, use a
cluster of its own, set up as in steps 1 to 5. The extra snapshots would
otherwise show up in the output of later steps (step 14), and the commands
change the default snapshot class of the whole cluster.

A `VolumeSnapshot` does not have to name its class. The snapshot controller
then looks for the default `VolumeSnapshotClass` of the driver that serves
the claim. On the lab cluster the class `csi-hostpath-snapclass` is not
default, so the driver has none:

```bash
kubectl get volumesnapshotclass -o 'custom-columns=NAME:.metadata.name,DRIVER:.driver,DEFAULT:.metadata.annotations.snapshot\.storage\.kubernetes\.io/is-default-class'
```

<!-- gate: output -->
```text
NAME                     DRIVER                DEFAULT
csi-hostpath-snapclass   hostpath.csi.k8s.io   <none>
```

The snapshot has no `volumeSnapshotClassName`. Save it as `snap-noclass.yaml`:

```yaml
apiVersion: snapshot.storage.k8s.io/v1
kind: VolumeSnapshot
metadata:
  name: noclass
  namespace: p03-06-app
spec:
  source:
    persistentVolumeClaimName: data
```

```bash
kubectl apply -f snap-noclass.yaml
```

<!-- gate: output -->
```text
volumesnapshot.snapshot.storage.k8s.io/noclass created
```

```bash
kubectl get volumesnapshot noclass
```

<!-- gate: output -->
```text
NAME      READYTOUSE   SOURCEPVC   SOURCESNAPSHOTCONTENT   RESTORESIZE   SNAPSHOTCLASS   SNAPSHOTCONTENT   CREATIONTIME   AGE
noclass                data                                                                                               0s
```

`READYTOUSE` is empty, and no content object exists. The object keeps
waiting. Its status and its event say why:

```bash
kubectl get volumesnapshot noclass -o jsonpath='readyToUse={.status.readyToUse}{"\n"}error={.status.error.message}{"\n"}'
```

<!-- gate: output -->
```text
readyToUse=
error=Failed to set default snapshot class with error cannot find default snapshot class
```

```bash
kubectl get events --field-selector involvedObject.name=noclass -o custom-columns=TYPE:.type,REASON:.reason,FROM:.source.component,MESSAGE:.message
```

<!-- gate: output -->
```text
TYPE      REASON                          FROM                  MESSAGE
Warning   SetDefaultSnapshotClassFailed   snapshot-controller   Failed to set default snapshot class with error cannot find default snapshot class
```

```bash
kubectl get volumesnapshotcontent
```

<!-- gate: output -->
```text
No resources found
```

The controller keeps the object and retries it. The retry delay starts at 1
second, doubles, and stops growing at 5 minutes (the controller's
[`main.go`](https://github.com/kubernetes-csi/external-snapshotter/blob/v8.7.1/cmd/snapshot-controller/main.go)).
So the wait depends on where the retries have got to, and it has no fixed
length.

The first fix is a default class. Mark the class with the annotation
`snapshot.storage.kubernetes.io/is-default-class: "true"`:

```bash
kubectl annotate volumesnapshotclass csi-hostpath-snapclass snapshot.storage.kubernetes.io/is-default-class=true
```

<!-- gate: output -->
```text
volumesnapshotclass.snapshot.storage.k8s.io/csi-hostpath-snapclass annotated
```

```bash
kubectl wait volumesnapshot/noclass --for=jsonpath='{.status.readyToUse}'=true --timeout=420s
```

<!-- gate: output -->
```text
volumesnapshot.snapshot.storage.k8s.io/noclass condition met
```

The object became ready on a retry, and the controller wrote the default
class into `spec.volumeSnapshotClassName`:

```bash
kubectl get volumesnapshot noclass -o jsonpath='class={.spec.volumeSnapshotClassName} readyToUse={.status.readyToUse} error={.status.error.message}{"\n"}'
```

<!-- gate: output -->
```text
class=csi-hostpath-snapclass readyToUse=true error=
```

In the lab the snapshot was ready one second after the annotation. That is
one run, not a promise: the wait depends on the retry that finds the class.

The second way to get it wrong is a second default. The controller cannot
choose between two defaults for one driver, so the snapshot still fails. The
lab adds a second default class, `second-snapclass`, and saves it as
`second-class.yaml`:

```yaml
apiVersion: snapshot.storage.k8s.io/v1
kind: VolumeSnapshotClass
metadata:
  name: second-snapclass
  annotations:
    snapshot.storage.kubernetes.io/is-default-class: "true"
driver: hostpath.csi.k8s.io
deletionPolicy: Delete
```

The second snapshot, `twodefaults`, is the same manifest as `noclass` with
another name. Save it as `snap-two.yaml`:

```yaml
apiVersion: snapshot.storage.k8s.io/v1
kind: VolumeSnapshot
metadata:
  name: twodefaults
  namespace: p03-06-app
spec:
  source:
    persistentVolumeClaimName: data
```

```bash
kubectl apply -f second-class.yaml
```

<!-- gate: output -->
```text
volumesnapshotclass.snapshot.storage.k8s.io/second-snapclass created
```

```bash
kubectl apply -f snap-two.yaml
```

<!-- gate: output -->
```text
volumesnapshot.snapshot.storage.k8s.io/twodefaults created
```

```bash
kubectl get volumesnapshot twodefaults -o jsonpath='readyToUse={.status.readyToUse}{"\n"}error={.status.error.message}{"\n"}'
```

<!-- gate: output -->
```text
readyToUse=
error=Failed to set default snapshot class with error 2 default snapshot classes were found
```

Naming the class on the object fixes it. The controller then has no default
to choose. The lab patches the name in, waits, deletes the second class and
reads the result:

```bash
kubectl patch volumesnapshot twodefaults --type merge -p '{"spec":{"volumeSnapshotClassName":"csi-hostpath-snapclass"}}'
```

<!-- gate: output -->
```text
volumesnapshot.snapshot.storage.k8s.io/twodefaults patched
```

```bash
kubectl wait volumesnapshot/twodefaults --for=jsonpath='{.status.readyToUse}'=true --timeout=420s
```

<!-- gate: output -->
```text
volumesnapshot.snapshot.storage.k8s.io/twodefaults condition met
```

```bash
kubectl get volumesnapshot twodefaults
```

<!-- gate: output -->
```text
NAME          READYTOUSE   SOURCEPVC   SOURCESNAPSHOTCONTENT   RESTORESIZE   SNAPSHOTCLASS            SNAPSHOTCONTENT                                    CREATIONTIME   AGE
twodefaults   true         data                                1Gi           csi-hostpath-snapclass   snapcontent-56ad503d-4c8c-425e-a69c-6b804f87b02a   1s             2s
```

```bash
kubectl delete volumesnapshotclass second-snapclass
```

<!-- gate: output -->
```text
volumesnapshotclass.snapshot.storage.k8s.io "second-snapclass" deleted
```

Name the class in every `VolumeSnapshot`, and keep one default class for each
driver. The class also sets the deletion policy that the content inherits
([mental model](#mental-model)), so the choice of default is a choice about
retention. The [threats and controls](#threats-and-controls) table covers
the copy that a snapshot makes.

### 7. Restore: the data at snapshot time

A restore is a new claim whose `dataSource` is the VolumeSnapshot. The claim
below asks for 1Gi, the size the snapshot records as its `restoreSize`.

```bash
cat pvc-restored.yaml
```

<!-- gate: output -->
```text
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: restored
  namespace: p03-06-app
spec:
  storageClassName: csi-hostpath-sc
  accessModes: ["ReadWriteOnce"]
  resources:
    requests:
      storage: 1Gi
  dataSource:
    apiGroup: snapshot.storage.k8s.io
    kind: VolumeSnapshot
    name: snap1
```

The reader Pod is `restored` in the table of step 5: the writer manifest with
the claim changed to `restored`. Its command reads the files instead of
writing them. Each run prints a header, the marker and the list of files in
`/data`.

```bash
kubectl apply -f pvc-restored.yaml -f pod-restored.yaml
```

<!-- gate: output -->
```text
persistentvolumeclaim/restored created
pod/restored created
```

```bash
kubectl wait --for=condition=Ready pod/restored --timeout=180s
```

<!-- gate: output -->
```text
pod/restored condition met
```

```bash
kubectl logs restored
```

<!-- gate: output -->
```text
restored-pod-read:
before-snapshot
marker
```

The restored Pod reads `before-snapshot`, the marker as it was when the
snapshot was taken. The `changed` value and `after-snapshot` file are not
there. The restore is a copy of the snapshot, and the snapshot predates the
change.

```bash
kubectl get pvc data restored
```

<!-- gate: output -->
```text
NAME       STATUS   VOLUME                                     CAPACITY   ACCESS MODES   STORAGECLASS      VOLUMEATTRIBUTESCLASS   AGE
data       Bound    pvc-d81d2d0b-a3bd-4a45-b193-1f8755c7280b   1Gi        RWO            csi-hostpath-sc   <unset>                 25s
restored   Bound    pvc-20be86e7-0759-41f6-99a2-5065db1b7db4   1Gi        RWO            csi-hostpath-sc   <unset>                 8s
```

The restore has its own PersistentVolume. The `data` claim still holds the
live volume, under a different name, so the two volumes are separate. The
restore path is described in the [volume snapshot and restore
section][restore-doc] of the persistent volumes page.

### 8. A restore claim that is too small

This failure is deliberate. The claim below asks for 512Mi, half the size of
the snapshot. Save the claim as `pvc-small.yaml`. The Pod that goes with it is
`restored-small` in the table of step 5, and its command is `true`.

```yaml
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: restored-small
  namespace: p03-06-app
spec:
  storageClassName: csi-hostpath-sc
  accessModes: ["ReadWriteOnce"]
  resources:
    requests:
      storage: 512Mi
  dataSource:
    apiGroup: snapshot.storage.k8s.io
    kind: VolumeSnapshot
    name: snap1
```

```bash
kubectl apply -f pvc-small.yaml -f pod-restored-small.yaml
```

<!-- gate: output -->
```text
persistentvolumeclaim/restored-small created
pod/restored-small created
```

```bash
sleep 15
kubectl get pvc restored-small
```

<!-- gate: output -->
```text
NAME             STATUS    VOLUME   CAPACITY   ACCESS MODES   STORAGECLASS      VOLUMEATTRIBUTESCLASS   AGE
restored-small   Pending                                      csi-hostpath-sc   <unset>                 15s
```

The claim stays `Pending` with no volume. The events name the cause. The
last two events in the recorded run were the provisioner starting and then
failing.

```bash
kubectl get events --field-selector involvedObject.name=restored-small --sort-by=.lastTimestamp | tail -2 | cut -c1-260
```

<!-- gate: output -->
```text
0s          Normal    Provisioning           persistentvolumeclaim/restored-small   External provisioner is provisioning volume for claim "p03-06-app/restored-small"
0s          Warning   ProvisioningFailed     persistentvolumeclaim/restored-small   error getting handle for DataSource Type VolumeSnapshot by Name snap1: requested volume size 536870912 is less than the size 1073741824 for the source snapshot snap1
```

The provisioner's own log shows it emitting that event. The script cuts the
line at 120 characters, so the message itself is cut off.

```bash
kubectl -n p03-06-csi logs csi-hostpathplugin-0 -c csi-provisioner | grep -E 'less than' | tail -1 | cut -c1-120
```

<!-- gate: output -->
```text
I1212 04:44:18.789721       1 event.go:389] "Event occurred" object="p03-06-app/restored-small" fieldPath="" kind="Persi
```

The message has two numbers. 536870912 bytes is the 512Mi the claim asked
for. 1073741824 bytes is the snapshot's `restoreSize`. A restore cannot be
smaller than the snapshot it copies, so the provisioner refuses. The fix is
to ask for at least the snapshot's `restoreSize`. The restore in step 7 asked
for 1Gi and bound. Remove the failed claim and Pod.

```bash
kubectl delete -f pod-restored-small.yaml -f pvc-small.yaml --wait=false
```

<!-- gate: output -->
```text
pod "restored-small" deleted from p03-06-app namespace
persistentvolumeclaim "restored-small" deleted from p03-06-app namespace
```

### 9. Clone: the data now

A clone is a new claim whose `dataSource` is another PersistentVolumeClaim.
The source has to be in the same namespace, and the driver has to support
cloning. The hostpath driver advertises that capability. The clone below
copies the live `data` claim, not the snapshot.

```bash
cat pvc-cloned.yaml
```

<!-- gate: output -->
```text
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: cloned
  namespace: p03-06-app
spec:
  storageClassName: csi-hostpath-sc
  accessModes: ["ReadWriteOnce"]
  resources:
    requests:
      storage: 1Gi
  dataSource:
    kind: PersistentVolumeClaim
    name: data
```

The reader Pod is `cloned` in the table of step 5, with the header
`cloned-pod-read:`.

```bash
kubectl apply -f pvc-cloned.yaml -f pod-cloned.yaml
```

<!-- gate: output -->
```text
persistentvolumeclaim/cloned created
pod/cloned created
```

```bash
kubectl wait --for=condition=Ready pod/cloned --timeout=180s
```

<!-- gate: output -->
```text
pod/cloned condition met
```

```bash
kubectl logs cloned
```

<!-- gate: output -->
```text
cloned-pod-read:
changed
after-snapshot
marker
```

The clone reads `changed` and finds `after-snapshot`. Both changes made after
the snapshot are in the clone, because the clone copies the claim as it is
now. The restore in step 7 read the same path, `/data/marker`, from a claim
built from the snapshot, and got `before-snapshot`. The only change is the
`dataSource`: a VolumeSnapshot gives the data at snapshot time, and a
PersistentVolumeClaim gives the data now. The clone rules are on the
[PVC data source page][clone].

### 10. Expand online

A claim can grow while a Pod uses it. This step patches the `data` claim from
1Gi to 2Gi with the writer Pod still running.

Expansion has been stable since Kubernetes 1.24. Three rules matter here. The
StorageClass needs `allowVolumeExpansion: true`. The volume is resized, so a
new PersistentVolume is never created. A claim cannot shrink. The rules are on
the [persistent volumes page][expand].

The class from step 5, `csi-hostpath-sc`, allows expansion. Ask for the bigger
size:

```bash
kubectl patch pvc data --type merge -p '{"spec":{"resources":{"requests":{"storage":"2Gi"}}}}'
```

<!-- gate: output -->
```
persistentvolumeclaim/data patched
```

The lab polls the claim with `watch_pvc`, a function that only the script
defines. Paste it into your shell before you run the command below, or the
shell will answer "command not found". It prints the request, the capacity
and the condition types, each followed by a slash, with the time since the
patch, and prints a line only when something changes. It stops when the
capacity reaches the size you give or when the seconds run out.

```bash
watch_pvc() {
  local last="" cur t0=$SECONDS
  while [ $((SECONDS-t0)) -lt "$3" ]; do
    cur=$(kubectl get pvc "$1" -o jsonpath='request={.spec.resources.requests.storage} capacity={.status.capacity.storage} conditions={range .status.conditions[*]}{.type}/{end} resize={.status.allocatedResourceStatuses.storage}' 2>/dev/null)
    [ "$cur" != "$last" ] && { echo "t+$((SECONDS-t0))s $cur"; last=$cur; }
    case "$cur" in *"capacity=$2 "*) break ;; esac
    sleep 1
  done
}
```

These are the lines it printed:

```bash
watch_pvc data 2Gi 120
```

<!-- gate: output -->
```
t+0s request=2Gi capacity=1Gi conditions=Unused/Resizing/FileSystemResizePending/ resize=NodeResizePending
t+57s request=2Gi capacity=2Gi conditions=Unused/ resize=
```

Read the two lines in order. The conditions `Resizing` and
`FileSystemResizePending` appear first, with the resize field at
`NodeResizePending`. An earlier recording also caught the field at
`NodeResizeInProgress` just before the end, but this poll missed it. At 57
seconds the capacity reads `2Gi` and the conditions are clear. Across the six
recordings that reached this step, the capacity changed between 34 and 67
seconds after a patch (the 2Gi and 3Gi resizes counted together). This
chapter reports what the lab saw and does not explain the spread.

Now the claim itself:

```bash
kubectl get pvc data
```

<!-- gate: output -->
```
NAME   STATUS   VOLUME                                     CAPACITY   ACCESS MODES   STORAGECLASS      VOLUMEATTRIBUTESCLASS   AGE
data   Bound    pvc-d81d2d0b-a3bd-4a45-b193-1f8755c7280b   2Gi        RWO            csi-hostpath-sc   <unset>                 103s
```

The events name the two halves of the work. `Resizing` is the resizer starting
on the volume. `FileSystemResizeRequired` says that the node still has to grow
the file system, and `FileSystemResizeSuccessful`, with
`MountVolume.NodeExpandVolume` in its message, is that node-side step done.

```bash
kubectl get events --field-selector involvedObject.name=data --sort-by=.lastTimestamp | grep -E 'Resiz' | cut -c1-200
```

<!-- gate: output -->
```
58s         Normal   Resizing                     persistentvolumeclaim/data   External resizer is resizing volume pvc-d81d2d0b-a3bd-4a45-b193-1f8755c7280b
58s         Normal   FileSystemResizeRequired     persistentvolumeclaim/data   Require file system resize of volume on node
1s          Normal   FileSystemResizeSuccessful   persistentvolumeclaim/data   MountVolume.NodeExpandVolume succeeded for volume "pvc-d81d2d0b-a3bd-4a45-b193-1f8755c7280b" p03-06-csi-worker
```

The resizer's own log shows the controller side finishing:

```bash
kubectl -n p03-06-csi logs csi-hostpathplugin-0 -c csi-resizer | grep -E 'Resize' | head -2 | cut -c1-200
```

<!-- gate: output -->
```
I1212 04:44:24.147341       1 expand_and_recover.go:277] "Resize volume succeeded, start to update PV's capacity" PV="pvc-d81d2d0b-a3bd-4a45-b193-1f8755c7280b"
I1212 04:44:24.147389       1 controller.go:455] "Resize volume succeeded, start to update PV's capacity" PV="pvc-d81d2d0b-a3bd-4a45-b193-1f8755c7280b"
```

The hostpath driver does not limit space. Its resize changes the recorded
size only, so there is no `df` to show in this lab. Growth of a real file
system on a cloud disk is covered in [14.04][c14-04] and [10.05][c10-05].
Neither was run for this chapter.

### 11. A resize the driver cannot do

This step asks for more than the driver allows. It is a deliberate failure:
the patch is applied on purpose, and the events show why it cannot finish.

The hostpath driver has a maximum volume size. Its `--max-volume-size` flag
defaults to 1 TiB ([main.go at v1.19.0][hp-main]), and its controller returns
`OutOfRange` for a request above that ([controllerserver.go at
v1.19.0][hp-controller]).

```bash
kubectl patch pvc data --type merge -p '{"spec":{"resources":{"requests":{"storage":"2Ti"}}}}'
```

<!-- gate: output -->
```
persistentvolumeclaim/data patched
```

```bash
watch_pvc data 2Ti 20
```

<!-- gate: output -->
```
t+0s request=2Ti capacity=2Gi conditions=Unused/Resizing/ControllerResizeError/ resize=ControllerResizeInfeasible
```

The first line is the claim after the patch: the request is `2Ti` and the
capacity is still `2Gi`. The conditions now carry `ControllerResizeError`,
and the resize field reads `ControllerResizeInfeasible`. The event gives the
cause:

```bash
kubectl get events --field-selector involvedObject.name=data --sort-by=.lastTimestamp | grep -E 'VolumeResizeFailed' | tail -1 | cut -c1-300
```

<!-- gate: output -->
```
20s         Warning   VolumeResizeFailed           persistentvolumeclaim/data   resize volume "pvc-d81d2d0b-a3bd-4a45-b193-1f8755c7280b" by resizer "hostpath.csi.k8s.io" failed: rpc error: code = OutOfRange desc = Requested capacity 2199023255552 exceeds maximum allowed 1099511627776
```

The number in the message is the request in bytes. 2Ti is 2199023255552
bytes. The driver's limit is 1099511627776 bytes, which is 1 TiB. The
request is refused for being above that limit, not for any problem with the
claim.

Recovery is to ask for less, as long as the request stays above the current
capacity. Lowering a failed request works by default since Kubernetes 1.32
(`RecoverVolumeExpansionFailure`, beta then, stable since 1.34; see the
[feature gates page][feature-gates]). On a cluster older than 1.32, or with
the gate off, the API server rejects a request below the one already made,
and the manual `Retain` path below applies. A claim cannot shrink, so the size
has to land between the capacity (2Gi) and the limit. The lab asks for 3Gi:

```bash
kubectl patch pvc data --type merge -p '{"spec":{"resources":{"requests":{"storage":"3Gi"}}}}'
```

<!-- gate: output -->
```
persistentvolumeclaim/data patched
```

```bash
watch_pvc data 3Gi 120
```

<!-- gate: output -->
```
t+0s request=3Gi capacity=2Gi conditions=Unused/Resizing/FileSystemResizePending/ resize=NodeResizePending
t+60s request=3Gi capacity=3Gi conditions=Unused/ resize=
```

```bash
kubectl get pvc data
```

<!-- gate: output -->
```
NAME   STATUS   VOLUME                                     CAPACITY   ACCESS MODES   STORAGECLASS      VOLUMEATTRIBUTESCLASS   AGE
data   Bound    pvc-d81d2d0b-a3bd-4a45-b193-1f8755c7280b   3Gi        RWO            csi-hostpath-sc   <unset>                 3m4s
```

The Kubernetes page on expanding claims describes a manual path for a
volume that cannot recover: set the PersistentVolume's reclaim policy to
`Retain`, delete the claim, clear the `claimRef` on the volume and create a
new claim that names it with `volumeName`. This chapter cites that path and
does not run it ([Recovering from Failure when Expanding Volumes][recover]).

The footprint was taken with the driver, three claims, a snapshot and a
resize in play. The two node containers:

```bash
docker stats --no-stream --format 'table {{.Name}}\t{{.MemUsage}}\t{{.CPUPerc}}' p03-06-csi-control-plane p03-06-csi-worker
```

<!-- gate: output -->
```
NAME                       MEM USAGE / LIMIT     CPU %
p03-06-csi-control-plane   590.5MiB / 15.61GiB   8.85%
p03-06-csi-worker          257.8MiB / 15.61GiB   5.47%
```

Memory pressure is read from the kernel's pressure stall counters:

```bash
cat /proc/pressure/memory 2>/dev/null || echo 'no /proc/pressure/memory on this host'
```

<!-- gate: output -->
```
some avg10=0.00 avg60=0.00 avg300=0.00 total=145
full avg10=0.00 avg60=0.00 avg300=0.00 total=140
```

The control plane container held 590.5 MiB and the worker 257.8 MiB. The
memory pressure averages (avg300) read zero. These numbers come from a
runner with 15.61 GiB of memory. They show what the cluster held there.
They do not show how the same cluster behaves on a smaller host.

### 12. Pending claims: no class, wrong topology, no consumer

This step creates two claims, one class and one Pod. Both broken cases are
deliberate. Save the two claims and the class as `pending.yaml`. The Pod is
`nowhere` in the table of step 5, and its command is `true`.

```yaml
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: no-class
  namespace: p03-06-app
spec:
  storageClassName: does-not-exist
  accessModes: ["ReadWriteOnce"]
  resources:
    requests:
      storage: 1Gi
---
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  name: csi-hostpath-nowhere
provisioner: hostpath.csi.k8s.io
volumeBindingMode: WaitForFirstConsumer
allowedTopologies:
  - matchLabelExpressions:
      - key: topology.hostpath.csi/node
        values: ["no-such-node"]
---
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: nowhere
  namespace: p03-06-app
spec:
  storageClassName: csi-hostpath-nowhere
  accessModes: ["ReadWriteOnce"]
  resources:
    requests:
      storage: 1Gi
```

```bash
kubectl apply -f pending.yaml -f pod-nowhere.yaml
```

<!-- gate: output -->
```
persistentvolumeclaim/no-class created
storageclass.storage.k8s.io/csi-hostpath-nowhere created
persistentvolumeclaim/nowhere created
pod/nowhere created
```

The claim `no-class` names a class that was never created. The claim
`nowhere` names a class that exists, but its topology names a node that is
not in the cluster. The lab waits 15 seconds and reads the claims:

```bash
sleep 15
```

```bash
kubectl get pvc no-class nowhere
```

<!-- gate: output -->
```
NAME       STATUS    VOLUME   CAPACITY   ACCESS MODES   STORAGECLASS           VOLUMEATTRIBUTESCLASS   AGE
no-class   Pending                                      does-not-exist         <unset>                 15s
nowhere    Pending                                      csi-hostpath-nowhere   <unset>                 15s
```

Both claims are `Pending`. Neither has a volume. Each one needs its own
reading.

#### No class

The events on the claim show the cause:

```bash
kubectl describe pvc no-class | grep -A3 '^Events' | cut -c1-200
```

<!-- gate: output -->
```
Events:
  Type     Reason              Age               From                         Message
  ----     ------              ----              ----                         -------
  Warning  ProvisioningFailed  8s (x2 over 15s)  persistentvolume-controller  storageclass.storage.k8s.io "does-not-exist" not found
```

The event comes from `persistentvolume-controller`. It cannot find the
class by name, so nothing is provisioned. The fix is to create a class with
that name, or to delete the claim and create it again with one that exists:
the class of an existing claim cannot be changed.

#### A claim's class cannot be changed

This subsection was recorded later, on a separate one-node cluster,
`p03-06-teach`, from
[`labs/03-06-teach.sh`](../examples/security-lab/labs/03-06-teach.sh),
with the same pins as the rest of the chapter. It deletes the claim `data`,
which later steps of this chapter use, so to repeat it by hand use a cluster
of its own, set up as in steps 1 to 5. There, first create the claim
`no-class` with the class `does-not-exist`: it is the first document of
`pending.yaml` above. In this run the writer's marker file reads `keep-me`
(after step 5 yours reads `before-snapshot`), and `data` is still 1Gi.

The lab has two claims whose class it tries to change: the Pending claim
`no-class`, which names the class `does-not-exist`, and the Bound claim
`data`. The API server refuses both with the same first line:

```bash
kubectl patch pvc no-class --type merge -p '{"spec":{"storageClassName":"csi-hostpath-sc"}}' 2>&1 | head -8 | cut -c1-200
```

<!-- gate: output -->
```text
The PersistentVolumeClaim "no-class" is invalid: spec: Forbidden: spec is immutable after creation except resources.requests and volumeAttributesClassName for bound claims
# ...
```

```bash
kubectl patch pvc data --type merge -p '{"spec":{"storageClassName":"standard"}}' 2>&1 | head -1 | cut -c1-200
```

<!-- gate: output -->
```text
The PersistentVolumeClaim "data" is invalid: spec: Forbidden: spec is immutable after creation except resources.requests and volumeAttributesClassName for bound claims
```

An unset `storageClassName` is the exception: it can be set once, and a
default class that appears later fills it in
([retroactive default StorageClass assignment][retro]).
The lab did not run that case.

A Pending claim holds no data. Delete it, and create it again with a class
that exists. The lab saves the claim as `pvc-no-class.yaml`:

```yaml
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: no-class
  namespace: p03-06-app
spec:
  storageClassName: csi-hostpath-sc
  accessModes: ["ReadWriteOnce"]
  resources:
    requests:
      storage: 1Gi
```

The Pod that uses it is `no-class` in the table of step 5. Save it as
`pod-no-class.yaml`, then delete the claim, apply both files and wait:

```bash
kubectl delete pvc no-class
```

<!-- gate: output -->
```text
persistentvolumeclaim "no-class" deleted from p03-06-app namespace
```

```bash
kubectl apply -f pvc-no-class.yaml -f pod-no-class.yaml
```

<!-- gate: output -->
```text
persistentvolumeclaim/no-class created
pod/no-class created
```

```bash
kubectl wait --for=condition=Ready pod/no-class --timeout=180s
```

<!-- gate: output -->
```text
pod/no-class condition met
```

```bash
kubectl get pvc no-class
```

<!-- gate: output -->
```text
NAME       STATUS   VOLUME                                     CAPACITY   ACCESS MODES   STORAGECLASS      VOLUMEATTRIBUTESCLASS   AGE
no-class   Bound    pvc-0932733a-6dbe-4cb5-9078-5a5aa7ce11d7   1Gi        RWO            csi-hostpath-sc   <unset>                 4s
```

The claim is bound. The lab then removes the Pod and the claim:

```bash
kubectl delete pod no-class
```

<!-- gate: output -->
```text
pod "no-class" deleted from p03-06-app namespace
```

```bash
kubectl delete pvc no-class
```

<!-- gate: output -->
```text
persistentvolumeclaim "no-class" deleted from p03-06-app namespace
```

A Bound claim holds data, so the data moves first. Stop the writer, snapshot
the claim, and restore the snapshot into a new claim of the other class. Read
the data back, and only then delete the old claim. The new claim has a new
name, so the workload has to name it too. The lab saves the new class as
`moved-class.yaml`:

```yaml
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  name: csi-hostpath-retain
provisioner: hostpath.csi.k8s.io
reclaimPolicy: Retain
volumeBindingMode: WaitForFirstConsumer
allowVolumeExpansion: true
```

```bash
kubectl apply -f moved-class.yaml
```

<!-- gate: output -->
```text
storageclass.storage.k8s.io/csi-hostpath-retain created
```

```bash
kubectl delete pod writer
```

<!-- gate: output -->
```text
pod "writer" deleted from p03-06-app namespace
```

The snapshot names its class, `csi-hostpath-snapclass`. Save it as
`snap-move.yaml`:

```yaml
apiVersion: snapshot.storage.k8s.io/v1
kind: VolumeSnapshot
metadata:
  name: data-move
  namespace: p03-06-app
spec:
  volumeSnapshotClassName: csi-hostpath-snapclass
  source:
    persistentVolumeClaimName: data
```

```bash
kubectl apply -f snap-move.yaml
```

<!-- gate: output -->
```text
volumesnapshot.snapshot.storage.k8s.io/data-move created
```

```bash
kubectl wait volumesnapshot/data-move --for=jsonpath='{.status.readyToUse}'=true --timeout=420s
```

<!-- gate: output -->
```text
volumesnapshot.snapshot.storage.k8s.io/data-move condition met
```

The new claim names the other class and takes the snapshot as its source.
Save it as `pvc-moved.yaml`:

```yaml
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: data-moved
  namespace: p03-06-app
spec:
  storageClassName: csi-hostpath-retain
  accessModes: ["ReadWriteOnce"]
  resources:
    requests:
      storage: 1Gi
  dataSource:
    apiGroup: snapshot.storage.k8s.io
    kind: VolumeSnapshot
    name: data-move
```

A restore claim must be at least the snapshot's restore size (step 8), so
on a claim that you have expanded, ask for that size. The Pod is `moved` in
the table of step 5. Save it as `pod-moved.yaml`. It writes nothing, so the
marker it reads comes from the snapshot:

```bash
kubectl apply -f pvc-moved.yaml -f pod-moved.yaml
```

<!-- gate: output -->
```text
persistentvolumeclaim/data-moved created
pod/moved created
```

```bash
kubectl wait --for=condition=Ready pod/moved --timeout=180s
```

<!-- gate: output -->
```text
pod/moved condition met
```

```bash
kubectl exec moved -- cat /data/marker
```

<!-- gate: output -->
```text
keep-me
```

```bash
kubectl get pvc data data-moved
```

<!-- gate: output -->
```text
NAME         STATUS   VOLUME                                     CAPACITY   ACCESS MODES   STORAGECLASS          VOLUMEATTRIBUTESCLASS   AGE
data         Bound    pvc-56aadf4d-d91f-4d50-924b-c0381247457c   1Gi        RWO            csi-hostpath-sc       <unset>                 31s
data-moved   Bound    pvc-3d67a499-498a-4fd6-877a-4c5da1367f96   1Gi        RWO            csi-hostpath-retain   <unset>                 2s
```

The new claim holds the old claim's data. Only now is the old claim deleted:

```bash
kubectl delete pvc data
```

<!-- gate: output -->
```text
persistentvolumeclaim "data" deleted from p03-06-app namespace
```

```bash
kubectl get pvc
```

<!-- gate: output -->
```text
NAME         STATUS   VOLUME                                     CAPACITY   ACCESS MODES   STORAGECLASS          VOLUMEATTRIBUTESCLASS   AGE
data-moved   Bound    pvc-3d67a499-498a-4fd6-877a-4c5da1367f96   1Gi        RWO            csi-hostpath-retain   <unset>                 2s
```

The old class, `csi-hostpath-sc`, has `reclaimPolicy: Delete`, so deleting
`data` deletes its volume. The new class has `Retain`, so its volume outlives
the claim. Point the workload that mounted `data` at `data-moved` by changing
its `claimName`. For a Deployment that is an edit of the Pod template; a bare
Pod has to be deleted and created again. A StatefulSet takes its claim names
from `volumeClaimTemplates`, which cannot be changed, so it needs a claim
with the old name;
[08.06 step 10](../08-day-2-operations/06-restore-drills-and-cluster-migration.md#10-move-a-volume-to-another-class-by-rebinding-the-claim)
rebinds the volume and shows what the template then does.

The restore above stays with one driver: it moves the data into another
class of the same driver. The external-provisioner refuses to restore a
snapshot into a class of a different driver
([`controller.go`][prov-ctrl]). Such a move needs a copy of the files.
[08.06 step 11](../08-day-2-operations/06-restore-drills-and-cluster-migration.md#11-copy-a-volume-with-pv-migrate)
runs one with pv-migrate, between two classes of one driver; neither lab ran a
move across drivers. Inside one driver,
[08.06 step 10](../08-day-2-operations/06-restore-drills-and-cluster-migration.md#10-move-a-volume-to-another-class-by-rebinding-the-claim)
moves the same volume to another class with no copy.

#### Wrong topology

Here the claim is not the problem. The Pod never schedules, and its events
show the cause:

```bash
kubectl describe pod nowhere | grep -A3 '^Events' | cut -c1-330
```

<!-- gate: output -->
```
Events:
  Type     Reason            Age   From               Message
  ----     ------            ----  ----               -------
  Warning  FailedScheduling  15s   default-scheduler  0/2 nodes are available: 1 node(s) didn't find available persistent volumes to bind, 1 node(s) had untolerated taint(s). preemption: 0/2 nodes are available: 2 Preemption is not helpful for scheduling.
```

The message says that no node found a volume to bind, and that a node has
an untolerated taint. The taint is most likely the control plane's own,
because the lab removes it only in step 17. The message does not name the
topology. To see it, read the class's `allowedTopologies` and compare its
keys with the CSINode for each node. The class in this case:

```bash
kubectl get sc csi-hostpath-nowhere -o jsonpath='{.allowedTopologies}{"\n"}'
```

<!-- gate: output -->
```
[{"matchLabelExpressions":[{"key":"topology.hostpath.csi/node","values":["no-such-node"]}]}]
```

The key is `topology.hostpath.csi/node`. Step 4 showed that the worker's
CSINode lists that same key as a topology key, and that the control plane's
lists none. The class's value is `no-such-node`. The worker's value is its own
name and the control plane has none (step 4), so no node carries
`no-such-node`, and the scheduler has no place to put the volume. The fix
is to set the value to one a node carries, or to remove the restriction. The
rules are in the [storage classes page][binding-mode] under volume binding
mode and `allowedTopologies`.

#### No consumer

A claim with a valid class that no Pod uses yet also stays `Pending`. That is
the normal wait under `WaitForFirstConsumer`, which step 5 showed. It is not
an error, and the fix is to create the Pod.

The lab then removes the Pod, the claims and the class:

```bash
kubectl delete -f pod-nowhere.yaml -f pending.yaml --wait=false
```

<!-- gate: output -->
```
pod "nowhere" deleted from p03-06-app namespace
persistentvolumeclaim "no-class" deleted from p03-06-app namespace
storageclass.storage.k8s.io "csi-hostpath-nowhere" deleted
persistentvolumeclaim "nowhere" deleted from p03-06-app namespace
```

### 13. A claim held by pvc-protection

This step deletes a claim while a Pod uses it, a deliberate action that shows
what the protection does. Save the claim as `pvc-held.yaml`. The Pod is
`holder` in the table of step 5, and its command is
`echo held > /data/marker`.

```yaml
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: held
  namespace: p03-06-app
spec:
  storageClassName: csi-hostpath-sc
  accessModes: ["ReadWriteOnce"]
  resources:
    requests:
      storage: 1Gi
```

The lab creates the claim and the Pod that mounts it:

```bash
kubectl apply -f pvc-held.yaml -f pod-holder.yaml
```

<!-- gate: output -->
```
persistentvolumeclaim/held created
pod/holder created
```

The Pod has to be `Ready` before the delete, so the wait comes next:

```bash
kubectl wait --for=condition=Ready pod/holder --timeout=180s
```

<!-- gate: output -->
```
pod/holder condition met
```

Now the delete, with `--wait=false` so the command returns at once:

```bash
kubectl delete pvc held --wait=false
```

<!-- gate: output -->
```
persistentvolumeclaim "held" deleted from p03-06-app namespace
```

The claim does not go. It moves to `Terminating`:

```bash
kubectl get pvc held
```

<!-- gate: output -->
```
NAME   STATUS        VOLUME                                     CAPACITY   ACCESS MODES   STORAGECLASS      VOLUMEATTRIBUTESCLASS   AGE
held   Terminating   pvc-082e5482-f1c8-44be-bd57-de388bae5c94   1Gi        RWO            csi-hostpath-sc   <unset>                 8s
```

The finalizer and the Pod that uses the claim explain why:

```bash
kubectl describe pvc held | grep -E '^(Status|Finalizers|Used By)'
```

<!-- gate: output -->
```
Status:        Terminating (lasts 0s)
Finalizers:    [kubernetes.io/pvc-protection]
Used By:       holder
```

The finalizer `kubernetes.io/pvc-protection` holds the claim while a Pod
uses it. `Used By` names the Pod. That is the protection working: a claim
that a running Pod mounts is not removed out from under it. The upstream page
describes the same behaviour ([in-use protection][inuse-protect]).

The fix for a stuck `Terminating` claim is to end the Pod. Removing the
finalizer by hand would remove the guard the Pod depends on. The lab deletes
the Pod, and the claim goes with it:

```bash
kubectl delete pod holder --wait=true
```

<!-- gate: output -->
```
pod "holder" deleted from p03-06-app namespace
```

```bash
sleep 5; kubectl get pvc held
```

<!-- gate: output -->
```
Error from server (NotFound): persistentvolumeclaims "held" not found
```

### 14. Deleting a snapshot

This step deletes the VolumeSnapshot `snap1`, the snapshot that the restore
claim was built from earlier:

```bash
kubectl delete volumesnapshot snap1
```

<!-- gate: output -->
```
volumesnapshot.snapshot.storage.k8s.io "snap1" deleted from p03-06-app namespace
```

The class that made `snap1` sets `deletionPolicy: Delete`, as step 5 showed.
So the controller removes the VolumeSnapshotContent too, and the storage
copy goes with it. After a short wait the content is gone:

```bash
sleep 5; kubectl get volumesnapshotcontent
```

<!-- gate: output -->
```
No resources found
```

With `Retain` the content and the storage-side snapshot would stay behind
after the VolumeSnapshot is deleted. The [volume snapshots page][vs] explains
the two policies. Pick the policy before you need it: once the content is
deleted, the copy is gone too.

### Reading a stuck claim: a triage table

Each row starts from something you can see with `kubectl get pvc`,
`kubectl describe`, a Pod's events or a VolumeSnapshot. The second column
says which object to read first. The third column is what you see, and the
rows that came from this lab quote its output. The step number says where
the lab produced it.

| Symptom | Object to read | What you see | Cause | Fix |
|---|---|---|---|---|
| Pending, event WaitForFirstConsumer | PVC events | Reason `WaitForFirstConsumer`, type Normal (step 5) | No Pod uses the claim yet | Create the Pod. Not an error. |
| Pending, no class | PVC events | `ProvisioningFailed`: class `does-not-exist` not found (step 12) | The claim names a class that does not exist | Create the class, or delete the claim and create it again with one that exists (the field cannot be changed) |
| Pending, wrong topology | Pod events, then the class's `allowedTopologies` | `FailedScheduling`: "didn't find available persistent volumes to bind" (step 12) | The topology values match no node | Use a key and value a node carries, or remove the restriction |
| ProvisioningFailed, too small | PVC events | `requested volume size 536870912 is less than the size 1073741824 for the source snapshot snap1` (step 8) | A restore claim below the snapshot's size | Request at least the snapshot's restore size |
| Terminating claim | `kubectl describe pvc`: Status, Finalizers, Used By | `Terminating`, `[kubernetes.io/pvc-protection]`, `Used By: holder` (step 13) | A Pod still uses the claim | Delete the Pod. The claim goes after it. Do not remove the finalizer. |
| Resize infeasible | PVC conditions, `allocatedResourceStatuses`, events | `ControllerResizeInfeasible`; `VolumeResizeFailed` with `OutOfRange` (step 11) | The request is above the driver's maximum | Ask for a size above the current capacity and within the limit |
| FileSystemResizePending that never ends (not run: from the docs) | PVC conditions, and the Pods that mount the claim | `FileSystemResizePending` stays in the conditions | No Pod uses the volume, and the file system step waits for one ([docs][resize-inuse]) | Start a Pod that uses the claim |
| Pod stuck after its node is lost | Pod events, VolumeAttachment, node Ready state | The replacement Pod Pending on `didn't match PersistentVolume's node affinity`; the attachments still list the lost node. In this lab they are trivial-handler records, not a stuck attach (step 17) | A local volume is pinned to a node that is gone | Bring the node back, or move the data to a new volume on a live node (step 18) |
| Full volume | Pod write errors, kubelet volume metrics | `No space left on device`; `free_ratio=0.023` (step 16) | The claim has no free space | Free space or grow the claim |
| VolumeSnapshot never ready | `status.error` on the snapshot, then its events | `SetDefaultSnapshotClassFailed`: `cannot find default snapshot class`, or `2 default snapshot classes were found` (step 6) | No class is named, and the driver has no default or two | Name the class in the snapshot, or keep exactly one default class for the driver |

The table covers what this chapter's lab produced, plus one row from the
docs. Three more events come up with volumes: `FailedAttachVolume`,
`FailedMount` and `Multi-Attach`. The lab did not induce them, because the
hostpath driver does not advertise attach by default, so they are not in the
table. [00.05](../00-foundations/05-node-components.md) names the first two
among the node's start-up steps. A claim can also name a class that exists
but whose provisioner no driver serves. The lab did not induce that case. It
is under "Cited, not run".

The out-of-service taint, which releases the volumes of a node that is lost
for good, is covered in [19.04][c19-04].

### 15. A static local volume

A local volume is a directory or a mount on one node, and a Pod that uses it
has to run on that node. The Kubernetes reference says so in two sentences
that this step depends on:

> Local volumes can only be used as a statically created PersistentVolume.
> Dynamic provisioning is not supported.

and, for a node that fails:

> If a node becomes unhealthy, then the local volume becomes inaccessible to
> the Pod. The Pod using this volume is unable to run.

Source: [Local volumes][local]. The StorageClass page gives the same rule for
the class ([Local storage classes][local-class]).

So the setup has three parts that you write yourself. A StorageClass with the
`kubernetes.io/no-provisioner` provisioner, which means nothing creates the
volume for you. The `WaitForFirstConsumer` binding mode, which holds a claim
until a Pod asks for it. And a PersistentVolume that names its node with a
required `nodeAffinity` on `kubernetes.io/hostname`. The reclaim policy is
`Retain`, so the PersistentVolume and its data are kept when the claim goes.

The lab's worker node gets two directories and a 16 MiB tmpfs mount. The
script runs `docker exec` on the node container, and it refuses to run
against a remote Docker engine, because the node's directories and mounts
belong to the machine that runs the container.

```bash
docker exec p03-06-csi-worker sh -c 'mkdir -p /mnt/disks/vol1 /mnt/disks/small && mount -t tmpfs -o size=16m tmpfs /mnt/disks/small && df -h /mnt/disks/small | tail -1'
```

<!-- gate: output -->
```
tmpfs            16M     0   16M   0% /mnt/disks/small
```

Save this as `local.yaml`. It holds the StorageClass, two PersistentVolumes
pinned to the worker, and two claims in the `p03-06-app` namespace, which is
labelled `restricted`.

```yaml
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  name: local-storage
provisioner: kubernetes.io/no-provisioner
volumeBindingMode: WaitForFirstConsumer
---
apiVersion: v1
kind: PersistentVolume
metadata:
  name: local-vol1
spec:
  capacity:
    storage: 1Gi
  accessModes: ["ReadWriteOnce"]
  persistentVolumeReclaimPolicy: Retain
  storageClassName: local-storage
  local:
    path: /mnt/disks/vol1
  nodeAffinity:
    required:
      nodeSelectorTerms:
        - matchExpressions:
            - key: kubernetes.io/hostname
              operator: In
              values: ["p03-06-csi-worker"]
---
apiVersion: v1
kind: PersistentVolume
metadata:
  name: local-small
spec:
  capacity:
    storage: 16Mi
  accessModes: ["ReadWriteOnce"]
  persistentVolumeReclaimPolicy: Retain
  storageClassName: local-storage
  local:
    path: /mnt/disks/small
  nodeAffinity:
    required:
      nodeSelectorTerms:
        - matchExpressions:
            - key: kubernetes.io/hostname
              operator: In
              values: ["p03-06-csi-worker"]
---
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: localdata
  namespace: p03-06-app
spec:
  storageClassName: local-storage
  accessModes: ["ReadWriteOnce"]
  resources:
    requests:
      storage: 1Gi
---
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: small
  namespace: p03-06-app
spec:
  storageClassName: local-storage
  accessModes: ["ReadWriteOnce"]
  resources:
    requests:
      storage: 16Mi
```

The filler Pod is `filler` in the table of step 5, so it carries the baseline
and runs as UID 65532. Its command writes 16384000 bytes into the claim
`small`, then sleeps.

```bash
kubectl apply -f local.yaml -f pod-filler.yaml
```

<!-- gate: output -->
```
storageclass.storage.k8s.io/local-storage created
persistentvolume/local-vol1 created
persistentvolume/local-small created
persistentvolumeclaim/localdata created
persistentvolumeclaim/small created
pod/filler created
```

```bash
kubectl wait --for=condition=Ready pod/filler --timeout=120s
```

<!-- gate: output -->
```
pod/filler condition met
```

```bash
kubectl get pv local-vol1 local-small
```

<!-- gate: output -->
```
NAME          CAPACITY   ACCESS MODES   RECLAIM POLICY   STATUS      CLAIM              STORAGECLASS    VOLUMEATTRIBUTESCLASS   REASON   AGE
local-vol1    1Gi        RWO            Retain           Available                      local-storage   <unset>                          2s
local-small   16Mi       RWO            Retain           Bound       p03-06-app/small   local-storage   <unset>                          2s
```

The PersistentVolume `local-vol1` is `Available`. Nothing has claimed it, so
it waits. The filler Pod bound `local-small` because it uses the claim `small`.
Read the node affinity back from the object:

```bash
kubectl get pv local-vol1 -o jsonpath='{.spec.nodeAffinity.required.nodeSelectorTerms[0].matchExpressions[0]}{"\n"}'
```

<!-- gate: output -->
```
{"key":"kubernetes.io/hostname","operator":"In","values":["p03-06-csi-worker"]}
```

```bash
kubectl get pvc small localdata
```

<!-- gate: output -->
```
NAME        STATUS    VOLUME        CAPACITY   ACCESS MODES   STORAGECLASS    VOLUMEATTRIBUTESCLASS   AGE
small       Bound     local-small   16Mi       RWO            local-storage   <unset>                 2s
localdata   Pending                                           local-storage   <unset>                 2s
```

The claim `localdata` stays `Pending` with no volume. Under
`WaitForFirstConsumer` it binds only when a Pod that uses it is scheduled. The
Pod in step 17 is that Pod.

### 16. The volume fills up

The claim `small` sits on a 16 MiB tmpfs. The Pod finds out about a full
volume at its next write, so the first check is the Pod's own log.

```bash
kubectl logs filler
```

<!-- gate: output -->
```
16384000 bytes (15.6MB) copied, 0.008328 seconds, 1.8GB/s
```

The filler wrote 16384000 bytes, which BusyBox prints as 15.6MB, and left
about 384 KB free. Then a second write fails:

```bash
kubectl exec filler -- sh -c 'dd if=/dev/zero of=/data/more bs=64k count=20 2>&1 | grep -E "No space|bytes"; df -h /data | tail -1'
```

<!-- gate: output -->
```
dd: error writing '/data/more': No space left on device
393216 bytes (384.0KB) copied, 0.000307 seconds, 1.2GB/s
tmpfs                    16.0M     16.0M         0 100% /data
```

The Pod has a `No space left on device` error and a full filesystem. The
kubelet exposes the same state for the claim. Its `/metrics` endpoint carries
`kubelet_volume_stats_available_bytes` and
`kubelet_volume_stats_capacity_bytes`. The lab's `free_ratio` helper reads
them through the API server's node proxy
(`kubectl get --raw /api/v1/nodes/NODE/proxy/metrics`), picks the two series
for the claim `small` and divides them. Like `watch_pvc`, it is a function
that only the script defines. Paste it into your shell first, with `WK` set
to the worker's node name:

```bash
WK=p03-06-csi-worker
free_ratio() {
  kubectl get --raw "/api/v1/nodes/$WK/proxy/metrics" 2>/dev/null | awk '/^kubelet_volume_stats_(available|capacity)_bytes\{.*persistentvolumeclaim="small"/ { if ($1 ~ /available/) a=$2; else c=$2 } END { if (c > 0) printf "available_bytes=%d capacity_bytes=%d free_ratio=%.3f critical_below_0.03=%s\n", a, c, a/c, (a/c < 0.03) ? "true" : "false" }'
}
```

Then run it:

```bash
free_ratio
```

<!-- gate: output -->
```
available_bytes=393216 capacity_bytes=16777216 free_ratio=0.023 critical_below_0.03=true
```

393216 of 16777216 bytes is 0.023, below the 0.03 line of the critical alert.
The `kubelet_volume_stats_*` metrics are at stability level ALPHA in the
[metrics reference][metrics-ref], so a name or a label can change between
releases. Check the names in your own kubelet before you write a rule on them.

The alert comes from kubernetes-mixin. `KubePersistentVolumeFillingUp` is
critical when the free ratio stays below 0.03 for one minute. It is a warning
when the free ratio is below 0.15 and `predict_linear` over six hours says the
volume runs out within four days, for one hour. The rule text is in the
[storage alerts file][mixin-storage] at a fixed commit. The name carries the
`Kube` prefix: it is `KubePersistentVolumeFillingUp`, not
`PersistentVolumeFillingUp`. The rule set and how it reaches a cluster are in
[Part 06 ch.08](../06-production-readiness/08-platform-alerting-and-prometheus-at-scale.md),
and this chapter does not repeat them.

### 17. The node is lost

The next Deployment puts a Pod on the local volume. It sets two tolerations
with a `tolerationSeconds` of 20, so the replacement does not wait for the
default grace. The toleration decides how long a Pod stays on a node that
stops answering. The volume decides where the Pod can go. Save this as
`localdb.yaml`:

```yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: localdb
  namespace: p03-06-app
spec:
  replicas: 1
  selector:
    matchLabels: {app: localdb}
  template:
    metadata:
      labels: {app: localdb}
    spec:
      automountServiceAccountToken: false
      terminationGracePeriodSeconds: 1
      tolerations:
        - {key: node.kubernetes.io/unreachable, operator: Exists, effect: NoExecute, tolerationSeconds: 20}
        - {key: node.kubernetes.io/not-ready, operator: Exists, effect: NoExecute, tolerationSeconds: 20}
      securityContext:
        runAsNonRoot: true
        runAsUser: 65532
        runAsGroup: 65532
        fsGroup: 65532
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: app
          image: busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662 # 1.36
          command: ["sh", "-c"]
          args:
            - |
              [ -f /data/marker ] && echo "marker found: $(cat /data/marker)" || echo "no marker: this volume is new"; echo local-data > /data/marker
              sleep 86400
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          resources:
            requests: {cpu: 10m, memory: 16Mi}
            limits: {memory: 32Mi}
          volumeMounts:
            - {name: data, mountPath: /data}
            - {name: tmp, mountPath: /tmp}
      volumes:
        - name: data
          persistentVolumeClaim:
            claimName: localdata
        - name: tmp
          emptyDir: {}
```

```bash
kubectl apply -f localdb.yaml
```

<!-- gate: output -->
```
deployment.apps/localdb created
```

```bash
kubectl rollout status deploy/localdb --timeout=120s
```

<!-- gate: output -->
```
Waiting for deployment "localdb" rollout to finish: 0 of 1 updated replicas are available...
deployment "localdb" successfully rolled out
```

```bash
kubectl logs deploy/localdb
```

<!-- gate: output -->
```
no marker: this volume is new
```

That is the first run of the Pod. It writes the marker file into the volume,
so a later Pod that mounts the volume finds it.

The control plane starts with a `NoSchedule` taint. The lab removes it now, so
that the control plane is a candidate node for the replacement. After that,
the volume, not the taint, is what keeps a Pod off the control plane.

```bash
kubectl taint nodes p03-06-csi-control-plane node-role.kubernetes.io/control-plane:NoSchedule-
```

<!-- gate: output -->
```
node/p03-06-csi-control-plane untainted
```

The attacher keeps a VolumeAttachment for each volume, and each one names the
node it records the volume against:

```bash
kubectl get volumeattachment -o custom-columns=PV:.spec.source.persistentVolumeName,NODE:.spec.nodeName,ATTACHED:.status.attached
```

<!-- gate: output -->
```
PV                                         NODE                ATTACHED
pvc-6b624650-49f0-40c0-9778-d44cc6e391cb   p03-06-csi-worker   true
pvc-20be86e7-0759-41f6-99a2-5065db1b7db4   p03-06-csi-worker   true
pvc-d81d2d0b-a3bd-4a45-b193-1f8755c7280b   p03-06-csi-worker   true
```

Now the deliberate failure. Stopping the worker's container stops the node.

```bash
docker stop p03-06-csi-worker
```

<!-- gate: output -->
```
p03-06-csi-worker
```

```bash
kubectl get nodes
```

<!-- gate: output -->
```
NAME                       STATUS     ROLES           AGE     VERSION
p03-06-csi-control-plane   Ready      control-plane   6m25s   v1.37.0
p03-06-csi-worker          NotReady   <none>          6m11s   v1.37.0
```

The worker is `NotReady`. The Pod list shows the rest:

```bash
kubectl get pods -l app=localdb -o custom-columns=POD:.metadata.name,PHASE:.status.phase,NODE:.spec.nodeName,DELETING:.metadata.deletionTimestamp
```

<!-- gate: output -->
```
POD                        PHASE     NODE                DELETING
localdb-657cf7dbf9-bhmbx   Pending   <none>              <none>
localdb-657cf7dbf9-q9zdq   Running   p03-06-csi-worker   2026-12-12T04:49:22Z
```

The old Pod has a `deletionTimestamp`, so it is marked for deletion. It is
still `Running` on the worker, because the API server has no word from the
lost node that the container has stopped. The replacement is `Pending`, and
the scheduler's event says why:

```bash
kubectl get events --field-selector reason=FailedScheduling | grep localdb | cut -c1-330
```

<!-- gate: output -->
```
1s          Warning   FailedScheduling   pod/localdb-657cf7dbf9-bhmbx   0/2 nodes are available: 1 node(s) didn't match PersistentVolume's node affinity, 1 node(s) had untolerated taint(s). preemption: 0/2 nodes are available: 2 Preemption is not helpful for scheduling.
```

One node fails the volume's node affinity, because the volume names the worker
and not the control plane. The other fails on a taint. The event does not name
the node, but the lab removed the control plane's taint above, so by
elimination the taint is the lost worker's.

The volume attachments did not change. All three still list the lost worker
with `ATTACHED` true. Do not read this as a stuck attach. These are the
trivial-handler records from step 5: the driver here does not attach, the
attacher put no finalizer on them, and no detach is waiting on the lost
node. A stuck attach, with a finalizer held until `ControllerUnpublishVolume`
succeeds, needs the driver started with `--enable-attach` or a real
attaching driver. [Chapter 19.04][c19-04-va] runs it with attach on:

```bash
kubectl get volumeattachment -o custom-columns=PV:.spec.source.persistentVolumeName,NODE:.spec.nodeName,ATTACHED:.status.attached
```

<!-- gate: output -->
```
PV                                         NODE                ATTACHED
pvc-6b624650-49f0-40c0-9778-d44cc6e391cb   p03-06-csi-worker   true
pvc-20be86e7-0759-41f6-99a2-5065db1b7db4   p03-06-csi-worker   true
pvc-d81d2d0b-a3bd-4a45-b193-1f8755c7280b   p03-06-csi-worker   true
```

Getting the Pod off a lost node takes the out-of-service taint and a forced
detach. That is the non-graceful node shutdown path, stable since 1.28, in
[Node shutdown][node-shutdown]. This chapter does not run it.
[Chapter 19.04][c19-04] runs it.

### 18. The node returns, and then it does not

The lab starts the worker again. The data is still on the worker, so the Pod
that mounts it finds the marker.

```bash
docker start p03-06-csi-worker
```

<!-- gate: output -->
```
p03-06-csi-worker
```

```bash
kubectl get nodes
```

<!-- gate: output -->
```
NAME                       STATUS   ROLES           AGE     VERSION
p03-06-csi-control-plane   Ready    control-plane   6m30s   v1.37.0
p03-06-csi-worker          Ready    <none>          6m16s   v1.37.0
```

```bash
kubectl get pods -l app=localdb -o custom-columns=POD:.metadata.name,PHASE:.status.phase,NODE:.spec.nodeName,DELETING:.metadata.deletionTimestamp
```

<!-- gate: output -->
```
POD                        PHASE     NODE                DELETING
localdb-657cf7dbf9-bhmbx   Running   p03-06-csi-worker   <none>
```

```bash
kubectl logs deploy/localdb
```

<!-- gate: output -->
```
marker found: local-data
```

The Pod has the data it wrote before the failure. A local volume keeps its
data through a node that comes back, and only through that.

The cost of the two node containers comes from `docker stats`. The numbers
include every Pod in each cluster node, so they describe what the cluster
holds, not how it behaves on a small host. The limit column shows 15.61 GiB
for each container.

```bash
docker stats --no-stream --format 'table {{.Name}}\t{{.MemUsage}}\t{{.CPUPerc}}' p03-06-csi-control-plane p03-06-csi-worker
```

<!-- gate: output -->
```
NAME                       MEM USAGE / LIMIT     CPU %
p03-06-csi-control-plane   608.7MiB / 15.61GiB   11.69%
p03-06-csi-worker          191.8MiB / 15.61GiB   62.31%
```

The memory pressure file is read the same way:

```bash
cat /proc/pressure/memory 2>/dev/null || echo 'no /proc/pressure/memory on this host'
```

<!-- gate: output -->
```
some avg10=0.00 avg60=0.00 avg300=0.00 total=177
full avg10=0.00 avg60=0.00 avg300=0.00 total=149
```

Now the deliberate failure that matters. The worker's container is removed and
the node object is deleted from the cluster. The data went with that container.

```bash
docker rm -f p03-06-csi-worker
```

<!-- gate: output -->
```
p03-06-csi-worker
```

```bash
kubectl delete node p03-06-csi-worker
```

<!-- gate: output -->
```
node "p03-06-csi-worker" deleted
```

```bash
kubectl get pv local-vol1
```

<!-- gate: output -->
```
NAME         CAPACITY   ACCESS MODES   RECLAIM POLICY   STATUS   CLAIM                  STORAGECLASS    VOLUMEATTRIBUTESCLASS   REASON   AGE
local-vol1   1Gi        RWO            Retain           Bound    p03-06-app/localdata   local-storage   <unset>                          3m6s
```

```bash
kubectl get pods -l app=localdb
```

<!-- gate: output -->
```
NAME                       READY   STATUS    RESTARTS   AGE
localdb-657cf7dbf9-x84xw   0/1     Pending   0          1s
```

```bash
kubectl describe pod -l app=localdb | grep -A3 '^Events' | cut -c1-300
```

<!-- gate: output -->
```
Events:
  Type     Reason            Age              From               Message
  ----     ------            ----             ----               -------
  Warning  FailedScheduling  1s (x3 over 1s)  default-scheduler  0/1 nodes are available: 1 node(s) didn't match PersistentVolume's node affinity. preemption: 0/1 nodes are available: 1 Preemption is not helpful for scheduling.
```

The PersistentVolume stays `Bound` to `p03-06-app/localdata`. `Retain` kept it,
and the claim still holds it. The replacement Pod has no node that matches the
volume's affinity, because the node the affinity names is gone. The affinity
matches on the node's name label, so only a node of that name would match, and
a new one would not hold the old data.

The way out in this lab is a new volume on a node that exists. Here that is
the control plane. The Pod gets a new, empty volume, and the lab shows that
outcome on purpose. The old Deployment, claim and volume are removed first:

```bash
kubectl delete deploy localdb
```

<!-- gate: output -->
```
deployment.apps "localdb" deleted from p03-06-app namespace
```

```bash
kubectl delete pvc localdata
```

<!-- gate: output -->
```
persistentvolumeclaim "localdata" deleted from p03-06-app namespace
```

```bash
kubectl delete pv local-vol1
```

<!-- gate: output -->
```
persistentvolume "local-vol1" deleted
```

```bash
docker exec p03-06-csi-control-plane mkdir -p /mnt/disks/vol2
```

Save this as `local-new.yaml`. It holds a new PersistentVolume on the control
plane and a new claim with the same name as the old one.

```yaml
apiVersion: v1
kind: PersistentVolume
metadata:
  name: local-vol2
spec:
  capacity:
    storage: 1Gi
  accessModes: ["ReadWriteOnce"]
  persistentVolumeReclaimPolicy: Retain
  storageClassName: local-storage
  local:
    path: /mnt/disks/vol2
  nodeAffinity:
    required:
      nodeSelectorTerms:
        - matchExpressions:
            - key: kubernetes.io/hostname
              operator: In
              values: ["p03-06-csi-control-plane"]
---
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: localdata
  namespace: p03-06-app
spec:
  storageClassName: local-storage
  accessModes: ["ReadWriteOnce"]
  resources:
    requests:
      storage: 1Gi
```

The Deployment is applied again from the same `localdb.yaml` as step 17.

```bash
kubectl apply -f local-new.yaml -f localdb.yaml
```

<!-- gate: output -->
```
persistentvolume/local-vol2 created
persistentvolumeclaim/localdata created
deployment.apps/localdb created
```

```bash
kubectl rollout status deploy/localdb --timeout=120s
```

<!-- gate: output -->
```
Waiting for deployment "localdb" rollout to finish: 0 of 1 updated replicas are available...
deployment "localdb" successfully rolled out
```

```bash
kubectl logs deploy/localdb
```

<!-- gate: output -->
```
no marker: this volume is new
```

The Pod runs, but its volume is new. The lab's check reports the replacement
volume as new, and the run ends with `checks failed: 0` and
`total run time: 477 seconds`.

That is not recovery. The data on the lost disk is not in this cluster any
more. Getting it back means a restore from a backup onto a new volume. Chapter
[08.02](../08-day-2-operations/02-backup-and-dr.md) covers the backup side, and
chapter [08.06](../08-day-2-operations/06-restore-drills-and-cluster-migration.md) applies the restore to storage like
this.

### Clean up

**Check your work.** After a run with `LAB_KEEP=1`, `make lab-check CH=03.06`,
from the repository root, tells you which points of the lab are done and which
are not yet. It reads the state the script left, not each step's output. Delete
the cluster when you are done: `kind delete cluster --name p03-06-csi`.

Without `LAB_KEEP`, the script deletes the cluster when the run ends. Its exit trap starts a
stopped worker first, so a run that stopped in the middle of step 17 still
deletes cleanly. The command is:

```bash
kind delete cluster --name p03-06-csi 2>&1 | head -n 1
```

<!-- gate: output -->
```
Deleting cluster "p03-06-csi" ...
```

## Cited, not run

The lab did not run the items below. Each one is cited to its source, and
nothing here was checked on a cluster in this chapter.

- **VolumeGroupSnapshot.** One snapshot across several claims, selected by
  label. The lab installs only the three snapshot CRDs and turns the group
  gate off on the controller; the csi-snapshotter sidecar keeps the default
  and logs the warning. The API is GA in Kubernetes 1.36 under
  `groupsnapshot.storage.k8s.io/v1` ([1.36 post][vgs]), and the controller and
  sidecar run without it when its CRDs are absent ([README][ext-readme]).
- **A claim whose class exists but names a provisioner no driver serves.**
  The claim stays Pending, and it carries no `ProvisioningFailed` event. For
  a class whose provisioner has no in-tree plugin, the persistent volume
  controller records a Normal `ExternalProvisioning` event, "Waiting for a
  volume to be created either by the external provisioner ... or manually by
  the system administrator", and then waits for a provisioner that never
  comes ([pv_controller.go at v1.37.0][pvc-src]). Read the class's
  `provisioner` field against the CSIDriver names in `kubectl get csidriver`
  ([storage classes page][storage-classes]). Not induced.
- **Filling an unset `storageClassName`.** A claim created without the field
  can have it set once, and a default class that appears later fills it in
  ([retroactive assignment][retro],
  [`validateStorageClassUpgradeFromNil`][validation]). The lab's claims all
  name a class.
- **Moving data to a class of a different driver.** The lab moved data between
  two classes of one driver (step 12). The external-provisioner refuses a
  restore across drivers ([`controller.go`][prov-ctrl]), so the files have to
  be copied
  ([08.06](../08-day-2-operations/06-restore-drills-and-cluster-migration.md#11-copy-a-volume-with-pv-migrate),
  step 11).
- **A long retry wait on a stuck snapshot.** The retry delay grows to 5
  minutes by default (`--retry-interval-max`, [`main.go`][snapctl-main]). In
  the run the snapshot was ready 1 second after the annotation (step 6).
- **A resize that stalls.** A claim can sit in `FileSystemResizePending`
  because no Pod uses it, or keep retrying a controller resize the driver
  cannot finish. The lab ran the second case only in the form the driver
  refuses outright (step 11). The stalled forms are in the persistent
  volumes page ([expanding claims][expand], [recovering from
  failure][recover]) and in the triage table above. Not induced.
- **Who may create snapshots and clones.** The RBAC verbs in the second row of
  the threats table. Verbs on `volumesnapshots` and
  `persistentvolumeclaims` are plain RBAC ([RBAC reference][rbac-ref]), and
  the clone source must be in the same namespace ([volume cloning][clone]).
  The lab runs as a cluster admin and tested no denied request.
- **VolumeAttributesClass, a live change.** Changing a claim's attributes on a
  running volume is stable since 1.36 ([page][vac]). The hostpath driver
  supports it only with `--enable-controller-modify-volume`, which defaults to
  false ([main.go at v1.19.0][hp-main]).
- **The out-of-service taint and force-detach.** The path that moves a Pod off
  a node that is lost for good is stable since 1.28 ([non-graceful node
  shutdown][node-shutdown]). [Chapter 19.04][c19-04] owns the run. This lab
  only shows the attachments still listing the lost node (step 17), and
  those are trivial-handler records, not a stuck attach.
- **Multi-Attach, FailedAttachVolume and FailedMount on a real attach.** The
  hostpath driver advertises attach only with `--enable-attach`, which
  defaults to false ([main.go at v1.19.0][hp-main], [external-attacher
  docs][attacher]). Without it the attacher uses its trivial handler (step 5),
  so there is no attach to fail. This run showed none of the three events, and
  [chapter 19.04][c19-04-va] runs the driver with attach on. The access modes
  and their limits are on the [persistent volumes page][access-modes].
- **Real file system growth and online resize on a cloud disk.** The hostpath
  driver limits no space and nothing here uses AWS or GCP, so there is no
  `df` to show. The expansion rules are on the [persistent volumes
  page][expand]. Chapters [14.04][c14-04] and [10.05][c10-05] show the cloud
  side.
- **Replicated, network and cloud backends.** Longhorn and Rook-Ceph
  rebuilding after a node is lost, and NFS or cloud CSI drivers. Chapter
  [10.08][c10-08] holds the prose. The backend table below is reading, from
  the self-reported [drivers table][drivers].
- **The snapshot validation webhook and the group-snapshot conversion
  webhook.** The v8.7.1 CRDs carry CEL immutability rules, and the lab
  installs no webhook. The [README][ext-readme] says to install the
  validation webhook before an upgrade from v1beta1.
- **`--prevent-volume-mode-conversion`.** The snapshot controller flag that
  stops an unauthorised volume-mode change on restore, on by default
  ([README][ext-readme], [volume snapshots page][vs]).
- **Alpha and newest storage features.** Volume snapshot topology is alpha
  ([volume snapshots page][vs]). `MutablePVNodeAffinity` is alpha since 1.35
  ([persistent volumes page][pv]). `StorageCapacityScoring` is beta in 1.37 and
  the SELinux volume mount is GA in 1.37 ([1.37 release post][v137]).
- **Model-weight patterns on a cluster.** An image volume, a ReadOnlyMany
  claim and a node-local cache. Image volumes are stable since 1.36
  ([image volumes][imgvol]). Chapter [12.14][c12-14] owns
  the cold-start run.
- **Volume health monitoring.** New in csi-driver-host-path v1.19.0
  ([changelog][hp-changelog], [Kubernetes page][health]). The lab did not
  exercise it.

## How it works under the hood

A CSI volume passes through three kinds of process. The driver is a gRPC
server that the kubelet and the sidecars call. Sidecars run next to the
driver in the same Pod, and each one watches one kind of object and calls one
part of the driver's API. The control plane's own controllers create the API
objects that the sidecars act on. Snapshots use the same split, with a
snapshot controller and a sidecar.

The lab runs all of this on a kind cluster. The driver is the hostpath example
from the kubernetes-csi project. Its driver Pod has six containers: `hostpath`,
`node-driver-registrar`, `csi-attacher`, `csi-provisioner`, `csi-resizer` and
`csi-snapshotter`. Only `hostpath` is privileged. The snapshot controller is a
separate Deployment in its own namespace. The logs of each container show
which piece did which job.

### Which sidecar logs which RPC

| Container | Log line in the transcript | Step |
|---|---|---|
| `node-driver-registrar` | `plugin_registered:true` | 4 |
| `csi-provisioner` | `GRPC call: /csi.v1.Controller/CreateVolume` (the filter printed no line) | 5 |
| `csi-attacher` | `CSI driver does not support ControllerPublishUnpublish, using trivial handler` | 5 |
| `hostpath` (the driver) | `GRPC call: /csi.v1.Node/NodeStageVolume`, then `NodePublishVolume` | 5 |
| snapshot controller | `createSnapshotContent: Creating content for snapshot` | 6 |
| `csi-snapshotter` | `syncContent: Call CreateSnapshot` | 6 |
| `csi-resizer` | `Resize volume succeeded, start to update PV's capacity` | 10 |

For the provisioner row, the transcript keeps the filter command but no
matching line. The row says what to look for, not that it was seen. The
snapshot rows show the order: the controller's line is stamped 04:43:54.785
and the sidecar's 04:43:54.794, so the controller creates the content first
and the sidecar then calls the driver. When a Pod first uses a claim, the
kubelet asks the driver to stage and publish the volume, and the `hostpath`
container logs both RPCs. The attacher's start-up line names the trivial
handler, and that is why the attachment in step 5 read `true` with nothing
attached.

### The resize state machine

Expansion changes a claim's `spec.resources.requests.storage`. The claim keeps
its volume, which is resized in place. The persistent-volumes page says that
shrinking is not supported, that the class needs `allowVolumeExpansion: true`,
and that CSI and in-use expansion have been stable since 1.24 ([persistent
volumes][pv]).

The claim moves through three stages, visible in its status:

1. You raise the request. The external resizer asks the driver to grow the
   volume, and the claim gets a `Resizing` condition.
2. The volume is larger at the driver, but the file system on the node has not
   followed. The claim gets `FileSystemResizePending`. In the lab's first poll
   both conditions were listed together (step 10), so read them as a pair and
   not as a strict sequence.
3. The kubelet grows the file system. The conditions clear, and
   `status.capacity` shows the new size.

The field `status.allocatedResourceStatuses` names the stage. The lab recorded
`NodeResizePending` in step 10 (an earlier recording also caught
`NodeResizeInProgress`), and `ControllerResizeInfeasible` in step 11, when the
driver refused the request.

Node expansion needs a Pod that uses the claim ([resizing an in-use
claim][resize-inuse]). Step 10 is that case: the request goes up while the
writer Pod from step 5 runs. A claim that cannot be fixed by asking for less
has a manual path on the persistent-volumes page. It involves the Retain
policy, so read it before you touch a production claim ([recovering from a
failed expansion][recover]).

### Snapshot objects and what binds them

A `VolumeSnapshotClass` names the driver and the `deletionPolicy`. A
`VolumeSnapshot` is what a user creates to ask for a copy. The
`VolumeSnapshotContent` is the storage-side record. The snapshot controller
creates the content for each snapshot, and the csi-snapshotter sidecar watches
that content and calls the driver's `CreateSnapshot`. The volume-snapshots
page says that the CRDs and the snapshot controller are the distribution's job
([volume snapshots][vs]).

The binding is one-to-one. A snapshot can start in two ways. A dynamic
snapshot names the claim to copy with `persistentVolumeClaimName`, as step 6
does. A pre-provisioned snapshot names an existing content with
`volumeSnapshotContentName`. A `VolumeSnapshot` is not a Pod, so its manifest
has no workload settings.

`Delete` removes the storage-side snapshot when the content goes, and `Retain`
keeps both the snapshot and the content ([volume snapshots][vs]). The lab's
class says `Delete`, so deleting the `VolumeSnapshot` also removed the content
(step 14). Choose the policy on the class with the same care you give a
volume's reclaim policy.

A claim that is the source of a snapshot is protected. Its deletion waits
until the snapshot is `readyToUse` or has been aborted ([volume
snapshots][vs]).

The v8.7.1 CRDs of external-snapshotter carry CEL validation rules. One rule
makes `persistentVolumeClaimName` immutable ([the VolumeSnapshot CRD at
v8.7.1][crd-vs]). The lab installs no validation webhook. The project README
says to install one before you upgrade from `v1beta1`
([external-snapshotter v8.7.1][ext-readme]). A production cluster should
decide which of these it follows, and write it down.

A restore is a new claim whose `dataSource` names the `VolumeSnapshot`. A
clone is a new claim whose `dataSource` is a claim in the same namespace, with
a driver that has the clone capability ([persistent volumes][pv], [PVC
clone][clone]). In the lab, the restore holds the data as it was at the
snapshot, and the clone holds the data as it is now. Steps 7 and 9 show each.

### Backend choices

The kubernetes-csi drivers table lists, for each driver, its access modes and
some features. The table is self-reported. Its own note says the information
"has not been validated by Kubernetes SIG-Storage", so treat it as a list of
claims to test ([drivers table][drivers]).

The last two columns are the ones to read on a bad day: what happens to the
data when a node dies, and where the guide shows it.

| Backend | Access and features | If a node dies | Shown by |
|---|---|---|---|
| HostPath (this lab's driver) | "Only use for a single node tests" | The volume is a directory on the node | Not drilled; step 18 drills a static local PV |
| Local static PV | Not in the table; node affinity required | Data lost with the node | Step 18 |
| TopoLVM (LVM) | Read/Write Single Node; Expansion, Topology, Snapshot, Cloning, Storage Capacity Tracking | Local disk, as for a static local PV | Not run here |
| Longhorn | Read/Write Single Node; Raw Block | Replicated: see [10.08][c10-08] | Not run here |
| Ceph RBD | Single Pod; Raw Block, Snapshot, Expansion, Topology, Cloning | Replicated: see [10.08][c10-08] | Not run here |
| NFS | Multiple Pods; no other features listed | Not drilled here | Not run here |
| CephFS | Multiple Pods; Expansion, Snapshot, Cloning | Not drilled here | Not run here |
| AWS EBS | Single Pod; Raw Block, Snapshot, Expansion, Cloning | Cloud disk: [14.04][c14-04], [10.05][c10-05] | Not run here |
| Azure Disk | Single Pod; Raw Block, Snapshot, Expansion, Cloning, Topology | Cloud disk: [14.04][c14-04], [10.05][c10-05] | Not run here |

The local static PV row comes from this chapter's drill. Step 18 shows the
node gone for good, and the claim's data went with it. That drill used a
static local PV, not TopoLVM, so the TopoLVM row states what a local disk
implies and was not measured here. The local volumes page says that a local
volume becomes inaccessible when its node is unhealthy ([local
volumes][local]).

Longhorn and Ceph are replicated backends. Their notes, and the drills that
nobody ran here, are in [10.08][c10-08] under "Replicated storage: Longhorn
and Rook-Ceph". Online resize on a cloud disk is covered in [14.04][c14-04]
and [10.05][c10-05]. The NFS and CephFS rows have no drill in this chapter, so
check the server's own documentation before you depend on them.

### Model-weight storage

Model weights are large, read-only, and needed on many nodes. Three patterns
fit, and each answers differently what happens when a node dies.

An image volume mounts a container image or an OCI artifact into a Pod, read
only. It was first available in 1.31 and has been stable since 1.36, enabled by
default ([image volumes][imgvol]). The weights ship as an artifact, so the Pod
needs no claim for them.

A `ReadOnlyMany` claim lets many Pods on many nodes read one volume. Pick a
backend whose listed access mode fits, using the table above. Mount the claim
read only in each Pod as well, so that no Pod can write to the weights. Check
the backend's own drill before you rely on it for a model that must survive a
node loss.

A node-local cache on a local PV keeps one copy of the weights on each node, on
a static local volume. A lost node takes only its own cache, which can be
rebuilt from the source. The cache is not shared, so each node fills its own
copy. The cold-start numbers belong to chapter [12.14][c12-14].

### VolumeGroupSnapshot

A group snapshot asks for one snapshot of several claims at once. It fits an
application whose data spans several claims. The API went alpha in 1.27, beta
in 1.32, a second beta (`v1beta2`) in 1.34, and GA in 1.36 under the
`groupsnapshot.storage.k8s.io/v1` group ([the GA post][vgs]).

It needs its three CRDs, which this lab does not install. It needs a driver
that supports group snapshots. It selects claims by label, through
`source.selector.matchLabels`, so the claims to group must carry that label.
A restore then goes one volume at a time, from each member `VolumeSnapshot`.

This chapter does not run a group snapshot. The lab runs the controller with
`--feature-gates=CSIVolumeGroupSnapshot=false`. The external-snapshotter README
says that without the group CRDs the controller logs a warning and runs without
the feature, and that this flag silences the warning
([external-snapshotter v8.7.1][ext-readme]).

## Production notes

> **In production:** A snapshot on the same storage system is not a backup.
> The lab's snapshot lives in the same cluster and on the same driver as the
> claim it copies. Keep an off-system copy and a restore you have tested.
> Chapter [08.02][c08-02] covers backup and disaster recovery.

> **In production:** Cloud disks have their own expansion rules. The lab's
> resize changes only the recorded size of a hostpath volume. Read
> [14.04][c14-04] and [10.05][c10-05] before you resize a cloud disk.

> **In production:** Topology decides where a volume can live, and
> `WaitForFirstConsumer` decides when it is created. The class in step 5 uses
> it, so the claim stays Pending until a Pod uses it. Step 12 shows that a
> class whose `allowedTopologies` names no node leaves the Pod unschedulable.
> Test a class against your node labels before you roll it out.

> **In production:** Storage capacity scoring for dynamic provisioning is beta
> in 1.37, behind the `StorageCapacityScoring` gate (KEP-4049). Check the
> release notes before you depend on it ([Kubernetes 1.37][v137]).

> **In production:** `VolumeAttributesClass` is stable since 1.36. It changes a
> volume's attributes after the volume exists. Read the page before you plan a
> change to a live claim ([volume attributes classes][vac]).

> **In production:** SELinux mounts are GA in 1.37. A volume gets the
> `-o context=` mount option only when its `CSIDriver` sets
> `seLinuxMount: true`. Turn it on only for a driver that supports it
> ([Kubernetes 1.37][v137]).

> **In production:** Mutable PV node affinity is alpha since 1.35, behind the
> `MutablePVNodeAffinity` gate, which is off by default. Treat a local
> volume's node affinity as fixed ([persistent volumes][pv]). Snapshot
> topology (`VolumeSnapshotTopology`, KEP-5943) is alpha in the
> csi-snapshotter and external-provisioner sidecars, so do not rely on it yet
> ([volume snapshots][vs]).

> **In production:** The drivers table is self-reported, and Kubernetes
> SIG-Storage does not validate it. Test each driver you pick against the
> features you need, as this chapter's lab does for the hostpath driver
> ([drivers table][drivers]).

## Quick Reference

These are the secure forms the lab used. Every manifest is complete and
carries its `kind:`. The commands only read state. Names are the lab's;
swap in your own.

### Read the driver and its objects

```bash
kubectl get csidriver hostpath.csi.k8s.io -o jsonpath='attachRequired={.spec.attachRequired} podInfoOnMount={.spec.podInfoOnMount} fsGroupPolicy={.spec.fsGroupPolicy} modes={.spec.volumeLifecycleModes}{"\n"}'
kubectl get csinode -o custom-columns=NODE:.metadata.name,DRIVERS:.spec.drivers[*].name,TOPOLOGY:.spec.drivers[*].topologyKeys
kubectl get volumeattachment
kubectl get pv
kubectl get pvc data -o jsonpath='{range .status.conditions[*]}{.type}={.status} {.reason}{"\n"}{end}'
kubectl get volumesnapshot snap1
kubectl get volumesnapshotcontent -o custom-columns=NAME:.metadata.name,DRIVER:.spec.driver,POLICY:.spec.deletionPolicy,READY:.status.readyToUse,SIZE:.status.restoreSize
kubectl describe pvc no-class | grep -A3 '^Events' | cut -c1-200
```

### A claim restored from a snapshot

The `dataSource` names the snapshot. The request must not be smaller than the
snapshot's restore size, which is 1Gi for `snap1` in the lab.

```yaml
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: restore
  namespace: p03-06-app
spec:
  storageClassName: csi-hostpath-sc
  accessModes: ["ReadWriteOnce"]
  resources:
    requests:
      storage: 1Gi
  dataSource:
    apiGroup: snapshot.storage.k8s.io
    kind: VolumeSnapshot
    name: snap1
```

### A clone of a live claim

The `dataSource` names a claim in the same namespace. The driver must
advertise the clone capability.

```yaml
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: clone
  namespace: p03-06-app
spec:
  storageClassName: csi-hostpath-sc
  accessModes: ["ReadWriteOnce"]
  resources:
    requests:
      storage: 1Gi
  dataSource:
    kind: PersistentVolumeClaim
    name: data
```

### The snapshot

The lab's `snap1.yaml`. It names the class and the claim to read.

```yaml
apiVersion: snapshot.storage.k8s.io/v1
kind: VolumeSnapshot
metadata:
  name: snap1
  namespace: p03-06-app
spec:
  volumeSnapshotClassName: csi-hostpath-snapclass
  source:
    persistentVolumeClaimName: data
```

The class list shows the default class of each driver. The second command reads
the class, readiness and error of one snapshot. Replace `noclass` with the
snapshot's name.

```bash
kubectl get volumesnapshotclass -o 'custom-columns=NAME:.metadata.name,DRIVER:.driver,DEFAULT:.metadata.annotations.snapshot\.storage\.kubernetes\.io/is-default-class'
```

```bash
kubectl get volumesnapshot noclass -o jsonpath='class={.spec.volumeSnapshotClassName} readyToUse={.status.readyToUse} error={.status.error.message}{"\n"}'
```

### A local volume with no provisioner

Nothing creates volumes for this class. An administrator creates each
PersistentVolume by hand, pinned to the node that holds the disk. The
directory in `local.path` must already exist on that node.

```yaml
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  name: local-storage
provisioner: kubernetes.io/no-provisioner
volumeBindingMode: WaitForFirstConsumer
```

```yaml
apiVersion: v1
kind: PersistentVolume
metadata:
  name: local-vol1
spec:
  capacity:
    storage: 1Gi
  accessModes: ["ReadWriteOnce"]
  persistentVolumeReclaimPolicy: Retain
  storageClassName: local-storage
  local:
    path: /mnt/disks/vol1
  nodeAffinity:
    required:
      nodeSelectorTerms:
        - matchExpressions:
            - key: kubernetes.io/hostname
              operator: In
              values: ["p03-06-csi-worker"]
```

### Checklist

- [ ] Only the driver namespace is `privileged`. Its audit and warn labels
  stay `restricted`, and it has a registry entry with a reason and an expiry.
- [ ] Every workload Pod carries the baseline from
  [01.01](../01-core-workloads/01-pods.md#baseline).
- [ ] Each VolumeSnapshotClass has a `deletionPolicy` you chose on purpose.
- [ ] The StorageClass sets `allowVolumeExpansion: true` before you need it.
- [ ] A claim on a `WaitForFirstConsumer` class stays Pending until a Pod
  uses it. That is normal.
- [ ] A local PersistentVolume is pinned to one node. Decide how its data is
  restored before that node is lost.
- [ ] The `KubePersistentVolumeFillingUp` alert goes to someone who reads it.
- [ ] Every `VolumeSnapshot` names its class, or each driver has exactly one
  default `VolumeSnapshotClass`.
- [ ] Choose a claim's `storageClassName` before you create the claim.
  Changing it later means a new claim.

## Test your understanding

**1. Which container in the driver Pod runs privileged, why, and what keeps
the rest of the namespace safe?**

<details markdown="1">
<summary>Answer</summary>

The `hostpath` container. Its manifest sets `privileged: true`, and it
mounts the kubelet's pod and plugin directories with `Bidirectional` mount
propagation, which Kubernetes allows only in privileged containers ([mount
propagation][mountprop]). The driver creates the mounts that appear inside
other Pods, and the lab records no finer reason than that.

The five sidecars are not privileged in the lab. The upstream example sets
`privileged` on them for SELinux systems only. The lab runs them as root with
no capabilities, no privilege escalation and a read-only root filesystem.

The driver lives in `p03-06-csi`, enforced at `privileged` with audit and warn
at `restricted`, so each violation still appears in the audit log and the
warnings. The namespace has an entry in `security/namespace-exceptions.yaml`
with a reason and an expiry. The lab's claims and Pods run in `p03-06-app`,
which is `restricted`.

</details>

**2. What does a restore return, and what does a clone return? The marker
file reads `before-snapshot` at snapshot time and `changed` after.**

<details markdown="1">
<summary>Answer</summary>

A restore is a new claim whose `dataSource` is the snapshot. It holds the
data as it was at snapshot time: the marker reads `before-snapshot`, and the
file written after the snapshot is absent.

A clone is a new claim whose `dataSource` is the live claim. It holds the
data as it is now. In the lab the clone reads `changed` and has the later
file:

<!-- gate: output -->
```
cloned-pod-read:
changed
after-snapshot
marker
```

Each of the three claims has its own PersistentVolume: the attachments listed
in step 17 name three.

</details>

**3. Why is a claim Pending with the `WaitForFirstConsumer` event not an
error?**

<details markdown="1">
<summary>Answer</summary>

The class delays binding until a Pod is scheduled, so the volume is created
on the node the scheduler picks. The event says so:

```bash
kubectl describe pvc data | grep -A3 '^Events'
```

<!-- gate: output -->
```
Events:
  Type    Reason                Age   From                         Message
  ----    ------                ----  ----                         -------
  Normal  WaitForFirstConsumer  5s    persistentvolume-controller  waiting for first consumer to be created before binding
```

Once the Pod `writer` is scheduled, the claim becomes `Bound`. A Pending
claim with a different event, such as `ProvisioningFailed`, is a real error.

</details>

**4. A claim asks for `2Ti`. What do you see, and how do you recover?**

<details markdown="1">
<summary>Answer</summary>

The claim keeps its old capacity. Its `allocatedResourceStatuses` shows
`ControllerResizeInfeasible`, and the event `VolumeResizeFailed` reports
`OutOfRange`. The lab's message says the requested 2199023255552 bytes
exceed the maximum of 1099511627776 bytes, which is the driver's 1 TiB
default.

Recover by asking for less, but still more than the current capacity, since
a volume cannot shrink. In the lab the claim had 2Gi, and a request of `3Gi`
completed after about a minute (60 seconds in the final run). No new volume
was created.

</details>

**5. Why can the replacement Pod not move after the node is lost, and what
does recovery cost?**

<details markdown="1">
<summary>Answer</summary>

The PersistentVolume has a required node affinity for the worker, so only
that node can run a Pod that uses it. With the node gone, the replacement
stays Pending, because no node matches the volume's node affinity. The
Kubernetes local volume page says the same: if a node becomes unhealthy, the
local volume becomes inaccessible to the Pod.

Recovery means a new PersistentVolume on a node that exists. That volume is
empty. The data went with the lost disk, so it comes back only from a backup.
The old PersistentVolume stays Bound until you decide what to do with it. See
[08.02](../08-day-2-operations/02-backup-and-dr.md) for the backup path.

</details>

**6. What is the real alert name, its critical ratio, and the metric it
reads?**

<details markdown="1">
<summary>Answer</summary>

The alert is `KubePersistentVolumeFillingUp`, not `PersistentVolumeFillingUp`.
It is critical when available bytes over capacity bytes is below 0.03, for
one minute. It reads `kubelet_volume_stats_available_bytes` and
`kubelet_volume_stats_capacity_bytes`. In the lab, a 16 MiB volume with 15.6
MB written gave this result:

<!-- gate: output -->
```
available_bytes=393216 capacity_bytes=16777216 free_ratio=0.023 critical_below_0.03=true
```

Those kubelet metrics are at alpha stability in the metrics reference, so
check the names against your release.

</details>

**7. A VolumeSnapshot without a class never becomes ready. Where do you look,
and what are two fixes?**

<details markdown="1">
<summary>Answer</summary>

Read the snapshot's `status.error` and its events. The event
`SetDefaultSnapshotClassFailed` says either `cannot find default snapshot
class`, which means the driver has no default class, or `2 default snapshot
classes were found`. Fix the first by marking one class default, or by naming
a class in the snapshot. Fix the second by naming a class in the snapshot,
and by removing the extra default.

</details>

**8. How do you move a bound claim to another StorageClass?**

<details markdown="1">
<summary>Answer</summary>

You cannot change `storageClassName` on an existing claim. Stop the writer,
snapshot the claim, and create a new claim with the new class and a
`dataSource` that names the snapshot. Read the data back from the new claim,
point the workload at it, and only then delete the old claim. The new claim
has a new name.
[08.06 step 10](../08-day-2-operations/06-restore-drills-and-cluster-migration.md#10-move-a-volume-to-another-class-by-rebinding-the-claim)
rebinds the same volume instead.

</details>

## Further reading

- [Volume snapshot classes](https://kubernetes.io/docs/concepts/storage/volume-snapshot-classes/)
- [Retroactive default StorageClass assignment][retro]
- [Volume snapshots][vs]
- [Persistent volumes: restore, expansion, protection][pv]
- [Volume PVC datasource (clones)][clone]
- [Local volumes][local]
- [Storage classes][storage-classes]
- [Kubernetes component metrics][metrics-ref]
- [external-snapshotter v8.7.1][ext-release]
- [external-snapshotter v8.7.1 README][ext-readme]
- [csi-driver-host-path v1.19.0][hp-release]
- [CSIDriver object][csidriver-ref]
- [CSINode object][csinode-ref]
- [CSI drivers table (self-reported)][drivers]
- [kubernetes-mixin storage alerts][mixin-storage]
- [03.04 Persistent storage](04-persistent-storage.md)
- [03.05 Stateful data patterns](05-stateful-data-patterns.md)
- [05.02 Pod security](../05-security/02-pod-security.md)
- [05.09 Running security on a platform
  team](../05-security/09-running-security-on-a-platform-team.md)
- [08.02 Backup and DR](../08-day-2-operations/02-backup-and-dr.md)
- [08.03 Troubleshooting
  playbook](../08-day-2-operations/03-troubleshooting-playbook.md)
- [10.05 Cloud storage and
  data](../10-cloud-and-managed-kubernetes/05-cloud-storage-and-data.md)
- [10.08 Self-managed and bare
  metal](../10-cloud-and-managed-kubernetes/08-self-managed-and-bare-metal.md)
- [14.04 Storage classes and
  EBS](../14-eks-in-production-a-to-z/04-storage-classes-and-ebs.md)

[b08]: ../08-day-2-operations/02-backup-and-dr.md
[c08-02]: ../08-day-2-operations/02-backup-and-dr.md
[s02]: ../05-security/02-pod-security.md
[s09]: ../05-security/09-running-security-on-a-platform-team.md
[baseline]: ../01-core-workloads/01-pods.md#baseline
[c10-05]: ../10-cloud-and-managed-kubernetes/05-cloud-storage-and-data.md
[c10-08]: ../10-cloud-and-managed-kubernetes/08-self-managed-and-bare-metal.md#replicated-storage-longhorn-and-rook-ceph
[c14-04]: ../14-eks-in-production-a-to-z/04-storage-classes-and-ebs.md
[vs]: https://kubernetes.io/docs/concepts/storage/volume-snapshots/
[pv]: https://kubernetes.io/docs/concepts/storage/persistent-volumes/
[expand]: https://kubernetes.io/docs/concepts/storage/persistent-volumes/#expanding-persistent-volumes-claims
[recover]: https://kubernetes.io/docs/concepts/storage/persistent-volumes/#recovering-from-failure-when-expanding-volumes
[resize-inuse]: https://kubernetes.io/docs/concepts/storage/persistent-volumes/#resizing-an-in-use-persistentvolumeclaim
[inuse-protect]: https://kubernetes.io/docs/concepts/storage/persistent-volumes/#storage-object-in-use-protection
[unused-pvc]: https://kubernetes.io/docs/concepts/storage/persistent-volumes/#unused-pvc-tracking
[restore-doc]: https://kubernetes.io/docs/concepts/storage/persistent-volumes/#volume-snapshot-and-restore-volume-from-snapshot-support
[access-modes]: https://kubernetes.io/docs/concepts/storage/persistent-volumes/#access-modes
[clone]: https://kubernetes.io/docs/concepts/storage/volume-pvc-datasource/
[local]: https://kubernetes.io/docs/reference/storage/volume-types/#local
[local-class]: https://kubernetes.io/docs/concepts/storage/storage-classes/#local
[binding-mode]: https://kubernetes.io/docs/concepts/storage/storage-classes/#volume-binding-mode
[storage-classes]: https://kubernetes.io/docs/concepts/storage/storage-classes/
[mountprop]: https://kubernetes.io/docs/concepts/storage/volumes/#mount-propagation
[metrics-ref]: https://kubernetes.io/docs/reference/instrumentation/metrics/
[node-shutdown]: https://kubernetes.io/docs/concepts/cluster-administration/node-shutdown/#non-graceful-node-shutdown
[vac]: https://kubernetes.io/docs/concepts/storage/volume-attributes-classes/
[imgvol]: https://kubernetes.io/docs/tasks/configure-pod-container/image-volumes/
[health]: https://kubernetes.io/docs/concepts/storage/volume-health-monitoring/
[vgs]: https://kubernetes.io/blog/2026/05/08/kubernetes-v1-36-volume-group-snapshot-ga/
[v137]: https://kubernetes.io/blog/2026/08/26/Kubernetes-v1-37-release/
[drivers]: https://kubernetes-csi.github.io/docs/drivers.html
[csidriver-ref]: https://kubernetes-csi.github.io/docs/csi-driver-object.html
[csinode-ref]: https://kubernetes-csi.github.io/docs/csi-node-object.html
[attacher]: https://kubernetes-csi.github.io/docs/external-attacher.html
[ext-readme]: https://github.com/kubernetes-csi/external-snapshotter/blob/v8.7.1/README.md
[ext-release]: https://github.com/kubernetes-csi/external-snapshotter/releases/tag/v8.7.1
[releases]: https://github.com/kubernetes-csi/external-snapshotter/releases
[crd-vs]: https://github.com/kubernetes-csi/external-snapshotter/blob/v8.7.1/client/config/crd/snapshot.storage.k8s.io_volumesnapshots.yaml
[hp-yaml]: https://github.com/kubernetes-csi/csi-driver-host-path/blob/v1.19.0/deploy/kubernetes-1.35/hostpath/csi-hostpath-plugin.yaml
[hp-main]: https://github.com/kubernetes-csi/csi-driver-host-path/blob/v1.19.0/cmd/hostpathplugin/main.go
[hp-controller]: https://github.com/kubernetes-csi/csi-driver-host-path/blob/v1.19.0/pkg/hostpath/controllerserver.go
[hp-changelog]: https://github.com/kubernetes-csi/csi-driver-host-path/blob/v1.19.0/CHANGELOG/CHANGELOG-1.19.md
[hp-release]: https://github.com/kubernetes-csi/csi-driver-host-path/releases/tag/v1.19.0
[mixin-storage]: https://github.com/kubernetes-sigs/kubernetes-mixin/blob/a819073e9cfae0ca5ddfec0c0dfd8058d9efefb6/alerts/storage_alerts.libsonnet
[c19-04]: ../19-running-kubernetes-yourself/04-node-maintenance-and-failure.md
[c19-04-va]: ../19-running-kubernetes-yourself/04-node-maintenance-and-failure.md#the-volumeattachment-and-the-attacher-it-needs
[ea-main]: https://github.com/kubernetes-csi/external-attacher/blob/v4.13.1/cmd/csi-attacher/main.go
[ea-trivial]: https://github.com/kubernetes-csi/external-attacher/blob/v4.13.1/pkg/controller/trivial_handler.go
[rbac-ref]: https://kubernetes.io/docs/reference/access-authn-authz/rbac/
[feature-gates]: https://kubernetes.io/docs/reference/command-line-tools-reference/feature-gates/
[pvc-src]: https://github.com/kubernetes/kubernetes/blob/v1.37.0/pkg/controller/volume/persistentvolume/pv_controller.go
[prov-rbac]: https://github.com/kubernetes-csi/external-provisioner/blob/v6.4.1/deploy/kubernetes/rbac.yaml
[run]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/48932167509
[c12-14]: ../12-kubernetes-for-machine-learning/14-inference-autoscaling-and-cold-start.md
[retro]: https://kubernetes.io/docs/concepts/storage/persistent-volumes/#retroactive-default-storageclass-assignment
[validation]: https://github.com/kubernetes/kubernetes/blob/v1.37.0/pkg/apis/core/validation/validation.go
[prov-ctrl]: https://github.com/kubernetes-csi/external-provisioner/blob/v6.4.1/pkg/controller/controller.go
[snapctl-main]: https://github.com/kubernetes-csi/external-snapshotter/blob/v8.7.1/cmd/snapshot-controller/main.go
