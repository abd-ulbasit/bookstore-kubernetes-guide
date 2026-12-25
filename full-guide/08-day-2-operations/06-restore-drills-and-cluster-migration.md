# Restore drills: Velero, data movement and cluster migration

> A backup you have never restored is a guess about your cluster. This
> chapter runs the whole loop: back up a namespace and its volumes, move the
> bytes to a bucket, rebuild on a second cluster, and read back a marker row
> that was written before the backup.

**Estimated time:** about 40 min read, about 25 min hands-on (8 min on a
runner)

**Tier:** A, kind on your machine. The lab makes two kind clusters of its
own and deletes them. Run it only against clusters you own.

**Prerequisites:**

- [08.02](02-backup-and-dr.md), backup and disaster recovery
- [03.04](../03-config-and-storage/04-persistent-storage.md), persistent storage
- [03.06](../03-config-and-storage/06-csi-snapshots-and-storage-failures.md), CSI snapshots and storage failures
- [05.02](../05-security/02-pod-security.md), the baseline's fields
- [19.06][ch-19-06], etcd backup, restore and rebuild

**You'll know after this:**

- say why a volume snapshot is not a backup until its bytes reach a bucket
- write an RPO for each layer of state, and a restore target before the drill
- trace the data path of a backup that moves its data, step by step
- rebuild a namespace on a second cluster from a read-only backup location
- name the threats on the restore path and a control for each

<!-- tags: backup, restore, velero, csi, data-movement, cluster-migration, rbac, network-policy, disaster-recovery -->

## Why this exists

Chapter [08.02](02-backup-and-dr.md) set out the backup and disaster recovery
plan. It ran no object store, no snapshot driver, no backup and no restore.
That leaves the plan untested. A backup nobody restored is a hypothesis, and
a hypothesis is not a recovery plan.

This chapter runs the loop on a lab cluster. It installs Velero, sets up a
snapshot driver and an S3-compatible bucket, and backs up a namespace with its
data. It then rebuilds that namespace on a second cluster and checks the
result. The check is a marker row. The chapter writes the row into the data
before the backup, and reads it back after each restore. If the row is
missing or stale, the restore failed, whatever the tool printed.

The drill also times each restore. A time you write down before the run is a
target. A time you write down afterward is only a report.

## Mental model

Three ideas do most of the work in this chapter.

**A snapshot is not a backup.** A VolumeSnapshot is a point-in-time copy
held by the storage system that holds the volume. The deletion policy
decides what happens to that copy when the VolumeSnapshot object goes away.
With `deletionPolicy: Delete`, removing the VolumeSnapshot also deletes the
storage snapshot behind its VolumeSnapshotContent. With `Retain`, both are
kept. The Kubernetes documentation covers both policies in
[Volume Snapshots][k8s-snapshots]. The VolumeSnapshot API reached general
availability in Kubernetes 1.20, as [the release post][k8s-ga] describes.
Either way the copy sits on the storage that holds the volume, so losing
that storage loses both.

**Data movement copies the bytes out.** A backup created with
`--snapshot-move-data` takes a snapshot first. A data mover then reads the
snapshot and writes its contents into the bucket through Kopia. Once the data
is in the bucket, the backup no longer depends on the storage system that
held the snapshot. The mover runs as root, which makes it a threat in its own
right. The threats section covers it.

**The bucket is the source of truth.** Velero treats object storage as the
record of which backups exist. A second cluster that points at the same
bucket sees the same backups. Backups are not strictly atomic, as
[How Velero works][hvw] explains,
so do not read one backup as a single instant of the whole cluster. Keep
state that must be exact in the layer that owns it, as the next table shows.

### Layers of state

One tool does not cover everything a cluster holds. Split the state by layer,
and give each layer its own backup interval and its own drill.

| Layer | Covered by | RPO | RTO |
|---|---|---|---|
| Cluster objects and volumes | Velero, this chapter | The interval between Velero backups of this layer | Timed by this chapter's lab |
| Database state | [08.07](07-database-recovery-with-cloudnativepg.md) | The interval between database backups | Not timed in this chapter |
| Control plane and PKI | [19.06](../19-running-kubernetes-yourself/06-etcd-backup-restore-and-rebuild.md) | The interval between etcd backups | Not timed in this chapter |
| Declarative state in Git | [08.02](02-backup-and-dr.md), step 5 | The interval between pushes to the remote | Not timed in this chapter |

The recovery point objective (RPO) is how much data you can lose. For each
layer it is the interval between that layer's backups. This guide does not
pick a number for you, because your data decides it. The recovery time
objective (RTO) is how long a restore takes to bring the service back. This
chapter times it in the lab, for the layer it covers.

Write the target down before the drill runs. The lab states two targets
before it starts: a namespace restore within 300 s, and a rebuild of the
cluster within 1,200 s. Your own targets follow the same pattern. Set them
first, then run the drill, then compare the measured time to the target.

## Threats and controls

These threats come from the restore path itself, not from one workload. Each
row is a way a restore can leave the cluster less safe than it was before the
backup, or a way a backup can quietly stop being true.

| Threat | Control | Where it goes deeper |
|---|---|---|
| The bucket holds Secrets and data, and one key opens every repository | Give Velero its own bucket and a scoped key, and limit who can reach the bucket. Velero uses one static common encryption key for every repository it creates, so anyone who can read the bucket can decrypt the data ([limitations][vcsi]). | [08.02](02-backup-and-dr.md), Backup security |
| The data mover runs as root | Label the Velero namespace `enforce: baseline`, and `audit` and `warn` at `restricted`. The movers need root, so `restricted` cannot enforce there, but the audit and warn labels still record every pod that falls short of it. Keep `nodeAgent.disableHostPath` set. Record the namespace in the exceptions registry with a reason and an expiry within 12 months. | Step 4, and [05.02](../05-security/02-pod-security.md) |
| An unproven backup | Write a marker row before the backup, and read it after each restore. A missing or stale row fails the drill. | Steps 5, 7 and 8 |
| A second cluster changes the backups | Point the second cluster's backup location at the bucket with `--access-mode=ReadOnly`. Read-only mode disables backup creation and deletion ([How Velero works][hvw]), and the [migration page][mig] recommends it. `ReadOnly` is enforced by Velero only, and it does not stop a restore from writing its log and results under `restores/` in the same bucket, so a key that can only read the bucket is not a drop-in: test one in your own drill and expect restore errors. The lab reuses the writable key. | Step 8, and Production notes |
| A restore overwrites live data | The default restore skips objects that exist. `--existing-resource-policy update` patches existing objects to match the backup. It does not rewrite PV data. Data in an existing bound PVC is overwritten only with `--existing-volume-data-policy` set to `full` or `incremental`, which needs the consuming Pods stopped. Set neither on a cluster whose live state you want to keep. [Restore reference][vres], [in-place restore][vinplace] | Step 9 |
| A RoleBinding restored without its ClusterRole binds nothing, then binds whatever that name means later | Keep ClusterRoles in Git and apply them before the restore. Afterwards, check that each RoleBinding's `roleRef` resolves to the role you meant. A RoleBinding names a ClusterRole by name ([RBAC][rbac]), and a namespace backup leaves cluster-scoped objects out. | Step 9 |
| The Velero pods can reach any address on the network | A default-deny NetworkPolicy in the Velero namespace, with explicit allows for DNS, the API server and the bucket. | Step 4, and [02.06](../02-networking/06-network-policies.md) |

Steps 4 to 9 run each control, with two parts cited and not run. The first
row is cited: the lab does not read the bucket with a second key. The storage
key in the fourth row is not run either: the lab reuses the writable key on
both clusters and never tests a read-only one.

## Diagrams

The three diagrams show what to back up, the data path of one backup that
moves its data, and the path of a rebuild on a second cluster.

### Diagram A: what to back up, by layer

```mermaid
flowchart LR
    S["Source cluster"] --> L1["Cluster objects and volumes: Velero"]
    S --> L2["Database state: its own chapter"]
    S --> L3["Control plane and PKI: etcd backups"]
    S --> L4["Declarative state: Git"]
```

Each arrow leads to a layer with its own backup. No single tool covers all
four, so the drill for one layer does not prove the others.

### Diagram B: the data path of a snapshotMoveData backup

```mermaid
sequenceDiagram
    autonumber
    participant User
    participant Velero as Velero server
    participant Snap as csi-snapshotter
    participant NA as node agent
    participant Mov as data mover pod
    participant Bkt as bucket via Kopia
    User->>Velero: create Backup with snapshot move data
    Velero->>Snap: create VolumeSnapshot
    Snap-->>Velero: snapshot ready
    Velero->>NA: DataUpload
    NA->>Mov: start mover pod
    NA->>Mov: PVC made from the snapshot, in the Velero namespace
    Mov->>Bkt: Kopia writes the data
    Mov-->>NA: upload finished
    Velero->>Snap: delete snapshot objects
```

Read the diagram from top to bottom:

1. You create a backup with the snapshot-and-move flag, `--snapshot-move-data`.
2. Velero's CSI plugin creates a VolumeSnapshot of each volume, and the
   driver's `csi-snapshotter` sidecar takes the snapshot.
3. Velero creates a DataUpload. The node agent on the node that holds the
   volume sees it and starts a data mover pod.
4. The node agent makes a PVC from the snapshot. The PVC lives in the Velero
   namespace, not in the namespace you backed up.
5. The mover reads the snapshot and writes the data into the bucket through
   Kopia.
6. When the upload finishes, the snapshot objects are deleted. The lab run
   ends with none left in the cluster.

The mover pods, PVCs and PVs are intermediate objects that Velero deletes
after the run, as the [CSI data movement page][vcsi] says. Two details matter
for the threats. The mover pods run as root, so the Velero namespace needs the
labels from the threats table. And the bucket
holds the only copy that outlives the cluster, so its key and its access
control are part of the backup.

### Diagram C: a rebuild on a second cluster

```mermaid
flowchart TD
    A["Source namespace deleted"] --> B["New cluster created"]
    B --> C["Storage layer: CSI driver, snapshot CRDs, classes"]
    C --> D["Velero installed with a ReadOnly location on the same bucket"]
    D --> E["Backups sync from the bucket"]
    E --> F["Restore with StorageClass mapping"]
    F --> G["DataDownload fills the PVC"]
    G --> H["Marker row read back and checked"]
```

The rebuild runs in the order the diagram shows, and each step has a reason:

- The source namespace is deleted first, so the restore has something to
  prove. A restore into a namespace that still exists tests the skip policy,
  not the rebuild.
- The new cluster needs the same storage layer, meaning a CSI driver, the
  snapshot CRDs and the storage classes the backup refers to. The version
  rule matters here. Restore into a cluster at the same Kubernetes version as
  the source or a newer one, never an older one, as
  [Migration case][mig] states.
- Velero is installed with its backup location set to `ReadOnly`, and it
  points at the same bucket. Velero then syncs the backups from the bucket.
  The default sync period is one minute, and `--backup-sync-period` changes
  it. The lab sets 30 seconds.
- The restore maps the old StorageClass names to the new ones. Velero reads a
  ConfigMap in its own namespace. The ConfigMap carries the label
  `velero.io/plugin-config` and the label
  `velero.io/change-storage-class: RestoreItemAction`, and its data maps each
  old class to its new name. In the lab run, the mapping also rewrote the
  StatefulSet's
  `volumeClaimTemplates`, not only the PVCs. Check both after the restore.
- The restore runs in Velero's resource order: CRDs and namespaces first,
  then StorageClasses, snapshot types, DataUploads, PVs and PVCs, and
  Services last. The [restore reference][vres] gives the full order.
- The DataDownload copies the bytes from the bucket back into the new PVC.
  Velero 1.19.0 has a known issue here: a Pod that mixes `Immediate` and
  `WaitForFirstConsumer` PVCs can stall during a data-movement restore. The
  workaround is `restorePVC.ignoreDelayBinding: true`, as the
  [v1.19.0 release notes][velero-119] describe. The notes give a condition:
  the workaround is for clusters that are not multi-zone with storage
  topologies. Otherwise, avoid mounting both kinds of PVC on one Pod. The
  lab's Pod has one claim, so it did not meet the issue.
- Last, read the marker row. The row you wrote before the backup must come
  back with the same value. That match is the only proof the loop worked.

[ch-19-06]: ../19-running-kubernetes-yourself/06-etcd-backup-restore-and-rebuild.md
[k8s-snapshots]: https://kubernetes.io/docs/concepts/storage/volume-snapshots/
[k8s-ga]: https://kubernetes.io/blog/2020/12/10/kubernetes-1.20-volume-snapshot-moves-to-ga/
[velero-119]: https://github.com/velero-io/velero/releases/tag/v1.19.0
[vcsi]: https://velero.io/docs/v1.19/csi-snapshot-data-movement/
[hvw]: https://velero.io/docs/v1.19/how-velero-works/
[mig]: https://velero.io/docs/v1.19/migration-case/
[vres]: https://velero.io/docs/v1.19/restore-reference/
[vrc]: https://github.com/vmware-tanzu/velero/blob/v1.19.0/pkg/controller/restore_controller.go
[vos]: https://github.com/vmware-tanzu/velero/blob/v1.19.0/pkg/persistence/object_store.go
[rbac]: https://kubernetes.io/docs/reference/access-authn-authz/rbac/

## Hands-on: a restore drill on two kind clusters

**Run it with its script.** The blocks below show what
[labs/08-06.sh](../examples/security-lab/labs/08-06.sh) runs, so do not paste
them as they stand.

This lab runs the restore drill with real tools. It builds two kind
clusters, a source and a destination, one after the other, and one object
store outside both that each of them can reach. The source cluster takes a
backup with the data mover. The namespace is then deleted and restored in
place. Last, the source cluster is deleted, and the destination cluster
rebuilds the namespace from the bucket alone.

The output blocks below are copied from the lab's recorded transcript. A
line `# ...` marks lines left out. The commands use the script's own shell
variables: `$NS` is `p08-06-app`, `$VNS` is `p08-06-velero`, `$CSI_NS` and
`$SNAP_NS` are the two storage namespaces, `$VELERO_CHART` is `12.2.5`, and
`$GARAGE` is the store's container name. The lab script builds its manifests in
here-documents, so each manifest the reader applies is shown whole where it
is first used. Chapter step numbers differ a little from the transcript's
own `## step` headings, because the transcript splits some steps in two.

### Lab header

- **Tier:** A. Run it only against clusters you own. The script makes and
  deletes its own two kind clusters, and it never uses another kubectl
  context.
- **Requires:** Linux x86_64 with a local Docker engine. The script downloads
  linux-amd64 binaries, uses GNU `sha256sum` and `/proc/pressure/memory`, and
  reaches the object store by its address on the kind network, which a host
  outside Docker's network cannot do (Docker Desktop on macOS, for one). On
  macOS or arm64, run it through the lab-generic workflow:
  `gh workflow run lab-on-runner.yml -f script=08-06 -f
  chapter=08-day-2-operations/06-restore-drills-and-cluster-migration.md -f
  cluster=none`. The script refuses to start on any other platform.
- **Versions:**
  - Velero v1.19.0. The image `velero/velero:v1.19.0` is pinned by digest,
    `sha256:da94e0de154f837db0ada37ea0c168428943dab2c872efc10481189925de395f`
  - velero-plugin-for-aws v1.15.0, digest
    `sha256:cb8fdbefc54e2d99b124f6611bc8cad31a1e546689dfb2a32c9307339c492750`
  - Helm chart 12.2.5 from `vmware-tanzu/velero`, pulled and checked against
    the digest in the chart repository's index. Its appVersion is 1.18.2,
    so the lab overrides the image to v1.19.0 and applies the 1.19 CRDs from
    the CLI with `--skip-crds`.
  - csi-driver-host-path v1.19.0
  - external-snapshotter and snapshot-controller v8.7.1
  - Garage v2.6.0
  - pv-migrate v3.9.0
  - Postgres 16, by digest
  - kind v0.33.0, with the Kubernetes v1.37.0 node image
  - kubectl v1.37.2 and Helm v3.22.1
- **Runner:** the transcript was recorded by running the script from a
  GitHub Actions workflow, not on the lab host. The run is
  [run 48943561192][run] (attempt 1). It took about 9 min and exited 0, and
  the leak check found nothing. The transcript header says "a kind cluster
  of 0 nodes", because the script makes its two clusters itself.
- **Footprint:** the lab samples the memory of the two node containers and
  the store every 10 seconds. The peaks are 1,157 MiB for the source node
  container, 937 MiB for the destination node container and 94 MiB for
  Garage. The memory pressure readings were 0.00 at both readings. The
  lab's pre-run estimate was 1.8 GiB, and the measurement is lower.
- **Evidence:** the transcript is
  [evidence/08-06.txt](../examples/security-lab/evidence/08-06.txt), and the
  script that produced it is
  [labs/08-06.sh](../examples/security-lab/labs/08-06.sh).
- **Safety:** the script refuses to start if either cluster name or the
  Garage container already exists, or if Docker points at a remote engine.
  It uses a private kubeconfig file that holds only its own two clusters,
  so it cannot reach a cluster you already use, and it checks the kubectl
  context after it creates each cluster. On exit it
  removes both clusters, the Garage container, the temporary directory and
  the memory sampler.
- **What did not work before the recorded run:**
  - Velero's server failed to initialise its repository with a read-only
    root filesystem: `mkdir /home/cnb/udmrepo: read-only file system`. Two
    `emptyDir` mounts, one for `udmrepo` and one for `.cache`, fixed it.
  - `velero restore describe` could not fetch its results, because the
    pre-signed URL used the in-cluster store address. Setting `publicUrl` on
    the backup location to an address the CLI can reach fixed it.
  - A second pv-migrate run failed, because the failed first run had
    already created the destination directory as UID 10000. The script now
    uses a separate destination claim for the failing attempt.
  - kind's own `standard` class was also marked default, which made a claim
    with no class name ambiguous. The script removes that annotation.
  - The script's nested here-documents did not survive its command reader
    and became files instead of manifest text.
  - On the slower lab host, image pulls for the seven CSI sidecars took
    minutes. That run is not the recording, so this chapter quotes no
    figures from it.
- **Notes on the setup:** Velero's data mover pods run as root, so the
  Velero namespace is `baseline`, with audit and warn kept at `restricted`.
  The CSI driver namespace is `privileged`. Both are in the guide's exceptions
  registry, `security/namespace-exceptions.yaml`. The lab's etcd runs with
  `unsafe-no-fsync`, which is for throwaway clusters only.

[run]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/48943561192

### 1. Pinned tools and manifests

Every download in this lab is pinned by version and checked against a
SHA-256 value, so a changed file stops the run before it is used. The script
writes `fetch.sh` and runs it. It fetches the Velero and pv-migrate archives
and checks each against the release's own checksum file: Velero's
`CHECKSUM` and pv-migrate's `checksums.txt`. It pulls the Velero Helm chart
with `helm pull` and checks the archive against the `digest` the chart
repository's `index.yaml` lists for 12.2.5, and the install later reads that
local archive, not the repository. It fetches the manifests it
applies later in the same step. Each one is checked against a SHA-256 taken
when the pin was set. The values are in the script, so a reviewer can read
them next to the URLs.

The checks only help if a failure stops the run. `fetch.sh` runs under
`set -e`, so a mismatch ends that child process, but the lab script itself
runs without `set -e` and would carry on. `fetch.sh` therefore ends by
creating a marker file, `fetched.ok`. After it runs, the script exits with
code 2 unless the marker exists and both `velero` and `pv-migrate` were
extracted into the script's own `bin` directory:

```bash
[ -f "$DL/fetched.ok" ] || { echo 'refusing to continue: a pinned download failed its checksum' >&2; exit 2; }
[ -x "$BIN/velero" ] && [ -x "$BIN/pv-migrate" ] || { echo 'refusing to continue: a pinned tool is missing' >&2; exit 2; }
```

Without the second line, a failed Velero check would leave `PATH` to find
whatever `velero` the host already has. The recording shows only the passing
path. A separate run with a deliberately wrong pv-migrate checksum, on the lab
host, ended with exit code 2 and the first message, before the script made any
cluster. That run is not in the transcript.

```bash
bash fetch.sh
```

<!-- gate: output -->
```text
velero v1.19.0: the pin matches the release's CHECKSUM
velero.tgz: OK
velero-12.2.5.tgz: OK
pv-migrate v3.9.0: the pin matches the release's checksums.txt
pvm.tgz: OK
crd-classes.yaml: OK
crd-contents.yaml: OK
crd-snapshots.yaml: OK
snap/rbac.yaml: OK
snap/setup.yaml: OK
csi/provisioner-rbac.yaml: OK
csi/attacher-rbac.yaml: OK
csi/resizer-rbac.yaml: OK
csi/snapshotter-rbac.yaml: OK
csi/driverinfo.yaml: OK
csi/plugin.yaml: OK
```

Each `OK` line is one file that matched its SHA-256. The `pin matches` lines
show the release's checksum file agreeing with the version in the script.

The csi-driver-host-path repository has a trap here. Its
`deploy/kubernetes-latest` directory is a symlink to `kubernetes-1.36`, and
that is itself a symlink to `kubernetes-1.35`. A raw file URL under
`kubernetes-latest` returns 404. The lab fetches the manifests from
`deploy/kubernetes-1.35/hostpath` at the `v1.19.0` tag instead. The
[deploy directory][hpd] shows the links.

Check the two CLIs next:

```bash
velero version --client-only
```

<!-- gate: output -->
```text
Client:
    Version: v1.19.0
    Git commit: 037f46918b63b9d4141e4051a22380802c2d615a
```

```bash
pv-migrate --version
```

<!-- gate: output -->
```text
pv-migrate version 3.9.0 (commit: 96a10b5ce5ccc1177413a5b219fb72679341f289) (build date: 2026-12-09T00:44:41Z)
```

The Velero client prints its version and commit, and pv-migrate prints its
version, commit and build date. Compare the versions with the pins in the
header before you go on.

### 2. A cluster and an object store outside it

The source cluster is a one-node kind cluster. Check the kind version first.

```bash
kind version
```

<!-- gate: output -->
```text
kind v0.33.0 go1.26.7 linux/amd64
```

`new_cluster` is a helper defined in the lab script. It writes a one-node
kind config, creates the cluster, waits for the node and switches the
kubectl context to it.

```bash
new_cluster p08-06-src
```

<!-- gate: output -->
```text
Creating cluster "p08-06-src" ...
Set kubectl context to "kind-p08-06-src"

kubectl context: kind-p08-06-src
```

The last line is the context check. Read it before you run any other
`kubectl` command, because every later step acts on whatever the current
context is. The cluster mounts the same PodSecurity admission file that
[the restricted-default config][crd] uses, as
[00.07](../00-foundations/07-local-cluster-setup.md) explains, so
a namespace with no label is judged at `restricted`. It differs from that
config in setting etcd's `unsafe-no-fsync` flag, in longer kubeadm
timeouts, and in an absolute mount path and a per-cluster name that the script
writes. The `unsafe-no-fsync` flag skips fsync on writes, so a
crash can lose data. It is acceptable only on a throwaway lab cluster like
this one. Never copy it to a cluster that holds data you need.

The object store is Garage, and it runs as a container on the kind network,
so both clusters reach it by name. The step pulls the image by digest first.

```bash
docker pull -q "$GARAGE_IMAGE"
```

<!-- gate: output -->
```text
docker.io/dxflrs/garage:v2.6.0@sha256:4b5a318fc9fe2fbec5d3af590eeafe05d83492e6411266fa0b9e215c20264013
```

Then it starts the container:

```bash
docker run -d --name "$GARAGE" --network kind --user 65532:65532 --read-only \
  --tmpfs /tmp:rw,size=512m,uid=65532,gid=65532 --cap-drop ALL --security-opt no-new-privileges \
  --memory 256m --pids-limit 128 -v "$PWD/garage.toml:/etc/garage.toml:ro" \
  -e GARAGE_DEFAULT_ACCESS_KEY -e GARAGE_DEFAULT_SECRET_KEY -e GARAGE_DEFAULT_BUCKET \
  "$GARAGE_IMAGE" /garage server --single-node --default-bucket >/dev/null && echo started
```

<!-- gate: output -->
```text
started
```

The container runs as UID and GID 65532, with a read-only root filesystem, all
capabilities dropped, `no-new-privileges` set and a 256 MiB memory limit. The
writable `/tmp` is a `tmpfs`, so the data is gone when the container is.
These are the same settings as the Garage recipe in [19.06][ch-19-06],
step 10, so read the reasons there rather than here.

The script first writes `garage.toml` and the credentials. The keys are random
values from `openssl rand`, passed to Garage as environment variables and to
Velero through a Secret, so none of them is in this chapter. The config is:

```toml
metadata_dir = "/tmp/meta"
data_dir = "/tmp/data"
db_engine = "sqlite"
replication_factor = 1
rpc_bind_addr = "0.0.0.0:3901"
rpc_public_addr = "127.0.0.1:3901"
rpc_secret = "<64 random hex characters>"
[s3_api]
s3_region = "garage"
api_bind_addr = "0.0.0.0:3900"
```

The store is Garage. The MinIO community repository was archived on
2026-04-25, as [08.02](02-backup-and-dr.md) notes.

The `-v` mount above is a host path. Docker resolves it on the machine that
runs the engine, which is why the script refuses a remote engine.

### 3. A snapshot-capable CSI driver

The data mover needs a CSI driver that supports volume snapshots. This step
installs the snapshot CRDs, the snapshot controller and csi-driver-host-path,
the upstream hostPath sample driver. [03.06](../03-config-and-storage/06-csi-snapshots-and-storage-failures.md)
covers what each of the sidecars does.

Every namespace is labelled before anything runs in it, at the lowest level
its workload passes. The lab's `ns` helper applies a Namespace with the
enforce level it is given, and keeps audit and warn at `restricted`. It
applies a manifest of this shape, here with the snapshot controller's
namespace at `restricted`:

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: p08-06-snapshots
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
```

The snapshot controller can meet `restricted`, so its namespace is
`p08-06-snapshots` at `restricted`. The driver cannot, so its namespace is
`p08-06-csi` at `privileged`. That is the registered exception, and the
Namespace the helper applies for it is:

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: p08-06-csi
  labels:
    pod-security.kubernetes.io/enforce: privileged
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
```

The upstream manifests install into `default` and `kube-system`, and they
name images by tag. The lab moves them into its own namespaces with two
kustomizations. The first is for the driver. It pins each of the seven images
by index digest. The digests are the ones the registry reports for each tag:

```yaml
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
namespace: p08-06-csi
resources: [driverinfo.yaml, plugin.yaml, provisioner-rbac.yaml, attacher-rbac.yaml, resizer-rbac.yaml, snapshotter-rbac.yaml]
images:
  - {name: registry.k8s.io/sig-storage/hostpathplugin, digest: "sha256:3af7d1b51d7af6e1858fcb0f08d87c89b4cc64cc709adfa9d75320da8f2f175c"}
  - {name: registry.k8s.io/sig-storage/csi-node-driver-registrar, digest: "sha256:b7fefd08651f00ac4df1a196ed4c621c2451fbb899297fe9fad9e36c667af0c0"}
  - {name: registry.k8s.io/sig-storage/livenessprobe, digest: "sha256:19f2cf2f40e1987c7943945deca5f65cd4e4bf5cc0657fc78a5df131861578e8"}
  - {name: registry.k8s.io/sig-storage/csi-attacher, digest: "sha256:d1a26170efed45491074ca4545c81844eee2b9043fb885ac01fb4aed6f8b72d2"}
  - {name: registry.k8s.io/sig-storage/csi-provisioner, digest: "sha256:6ebe60fd8ed67a7f8a90d34402e9e706b274e53612d6fa5fbb8285728db622e2"}
  - {name: registry.k8s.io/sig-storage/csi-resizer, digest: "sha256:48fb3deb93cd848e3c8998b6368f4322c93bb5ce4a90d1307b6dda0dbefb9a0e"}
  - {name: registry.k8s.io/sig-storage/csi-snapshotter, digest: "sha256:b03d3334f8035fa42660b166f6eb819a659a14774da020eb1b6c52cd422eaadb"}
```

The second is for the snapshot controller, which the lab runs under
`restricted`. The upstream manifest has none of the baseline's fields, so the
patch adds them: a non-root user, the default seccomp profile, no privilege
escalation, a read-only root filesystem, no capabilities and a memory limit.
It sets `automountServiceAccountToken: true` because this controller calls
the API server and needs its token:

```yaml
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
namespace: p08-06-snapshots
resources: [rbac.yaml, setup.yaml]
replicas: [{name: snapshot-controller, count: 1}]
images:
  - {name: registry.k8s.io/sig-storage/snapshot-controller, digest: "sha256:d3c3893704c86f0fe428a6429c705b7103a653bea151db0fc5ab0fdb25bb2290"}
patches:
  - target: {kind: Deployment, name: snapshot-controller}
    patch: |-
      - {op: add, path: /spec/template/spec/automountServiceAccountToken, value: true}
      - op: add
        path: /spec/template/spec/securityContext
        value: {runAsNonRoot: true, runAsUser: 65532, runAsGroup: 65532, seccompProfile: {type: RuntimeDefault}}
      - op: add
        path: /spec/template/spec/containers/0/securityContext
        value: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
      - op: add
        path: /spec/template/spec/containers/0/resources
        value: {requests: {cpu: 10m, memory: 32Mi}, limits: {memory: 128Mi}}
```

The `storage` helper then runs. It removes the default annotation from
kind's `standard` class, labels the two namespaces, applies the three snapshot
CRDs, applies both kustomizations, creates the StorageClass and the
VolumeSnapshotClass (shown below), waits for the controller and the driver,
and applies an egress-only NetworkPolicy to both namespaces. It takes the
class name as its argument:

```bash
storage p08-06-standard
```

<!-- gate: output -->
```text
Warning: spec.template.spec.containers[1].ports[0]: duplicate port name "healthz" with spec.template.spec.containers[0].ports[0], services and probes that select ports by name will use spec.template.spec.containers[0].ports[0]
Warning: would violate PodSecurity "restricted:latest": privileged (containers "hostpath", "node-driver-registrar", "csi-attacher", "csi-provisioner", "csi-resizer", "csi-snapshotter" must not set securityContext.privileged=true), allowPrivilegeEscalation != false (containers "hostpath", "node-driver-registrar", "liveness-probe", "csi-attacher", "csi-provisioner", "csi-resizer", "csi-snapshotter" must set securityContext.allowPrivilegeEscalation=false), unrestricted capabilities (containers "hostpath", "node-driver-registrar", "liveness-probe", "csi-attacher", "csi-provisioner", "csi-resizer", "csi-snapshotter" must set securityContext.capabilities.drop=["ALL"]), restricted volume types (volumes "socket-dir", "mountpoint-dir", "registration-dir", "plugins-dir", "csi-data-dir", "dev-dir" use restricted volume type "hostPath"), runAsNonRoot != true (pod or containers "hostpath", "node-driver-registrar", "liveness-probe", "csi-attacher", "csi-provisioner", "csi-resizer", "csi-snapshotter" must set securityContext.runAsNonRoot=true), seccompProfile (pod or containers "hostpath", "node-driver-registrar", "liveness-probe", "csi-attacher", "csi-provisioner", "csi-resizer", "csi-snapshotter" must set securityContext.seccompProfile.type to "RuntimeDefault" or "Localhost")
```

The second warning comes from the namespace's `warn: restricted` label. The
driver pods are admitted, because enforce is `privileged`, and the warning
lists what `restricted` would have refused. The bullets below explain why the
driver's namespace is not `restricted`. The first warning is a separate
problem in the upstream plugin manifest: two containers name the same port,
`healthz`. Probes that select a port by name will use the first one.

Now check the driver and the classes:

```bash
kubectl get csidriver
```

<!-- gate: output -->
```text
NAME                  ATTACHREQUIRED   PODINFOONMOUNT   STORAGECAPACITY   TOKENREQUESTS   REQUIRESREPUBLISH   MODES                  AGE
hostpath.csi.k8s.io   true             true             false             <unset>         false               Persistent,Ephemeral   37s
```

```bash
kubectl get sc,volumesnapshotclass
```

<!-- gate: output -->
```text
NAME                                                    PROVISIONER             RECLAIMPOLICY   VOLUMEBINDINGMODE      ALLOWVOLUMEEXPANSION   AGE
storageclass.storage.k8s.io/p08-06-standard (default)   hostpath.csi.k8s.io     Delete          Immediate              true                   36s
storageclass.storage.k8s.io/standard                    rancher.io/local-path   Delete          WaitForFirstConsumer   false                  57s

NAME                                                           DRIVER                DELETIONPOLICY   AGE
volumesnapshotclass.snapshot.storage.k8s.io/p08-06-snapclass   hostpath.csi.k8s.io   Delete           34s
```

The snapshot controller and the driver pods are the last two checks. The
snapshot controller runs in its own namespace, and the driver plugin runs in
the CSI namespace.

```bash
kubectl -n "$SNAP_NS" get pods
```

<!-- gate: output -->
```text
NAME                                   READY   STATUS    RESTARTS   AGE
snapshot-controller-7ccbb54bf5-6tq5j   1/1     Running   0          37s
```

```bash
kubectl -n "$CSI_NS" get pods
```

<!-- gate: output -->
```text
NAME                   READY   STATUS    RESTARTS   AGE
csi-hostpathplugin-0   7/7     Running   0          37s
```

The plugin pod has seven containers, and all seven are ready. Those are the
driver and its sidecars: csi-node-driver-registrar v2.18.0, livenessprobe
v2.20.0, csi-attacher v4.13.0, csi-provisioner v6.4.0, csi-resizer v2.3.0 and
csi-snapshotter v8.7.0, all from the driver's [v1.19.0 manifest][hpm].
The plugin manifest names `hostpathplugin:v1.18.0`. The lab runs the v1.19.0
image instead, the tag that matches the release.

Three things in this step are decisions you should check, not defaults:

- **The snapshot namespace is restricted.** The snapshot controller runs there
  with one replica. The upstream setup manifest for external-snapshotter
  v8.7.1 names `snapshot-controller:v8.6.0` and two replicas. The lab
  overrides the image with the v8.7.1 digest and runs one replica. See the
  [v8.7.1 release][es871].
- **The CSI namespace is privileged.** The hostpath plugin runs privileged and
  mounts hostPath volumes, which `restricted` refuses, as the warning above
  shows. This namespace is the exception. Its entry in the guide's
  registry gives the reason, the privileged plugin and its hostPath mounts,
  and an expiry. Step 4 shows the entries.
- **The snapshot CRDs come from the release.** The CRDs in the fetch output
  (`crd-classes.yaml`, `crd-contents.yaml` and `crd-snapshots.yaml`) are
  installed before the controller. The snapshot controller and its validating
  webhook belong to the distribution, and the csi-snapshotter sidecar belongs
  to the driver.

The default StorageClass is `p08-06-standard`. The `kubectl get sc` output
shows its name, provisioner, reclaim policy, binding mode and default flag.
Its manifest is:

```yaml
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  name: p08-06-standard
  annotations:
    storageclass.kubernetes.io/is-default-class: "true"
provisioner: hostpath.csi.k8s.io
reclaimPolicy: Delete
volumeBindingMode: Immediate
allowVolumeExpansion: true
```

The `Immediate` binding mode is the difference from kind's `standard` class,
which waits for a consumer. A claim on `p08-06-standard` binds as soon as it
exists. The `Delete` reclaim policy removes the volume when its claim goes.

The VolumeSnapshotClass is the piece Velero needs. The [Velero CSI
page](https://velero.io/docs/v1.19/csi/) expects one VolumeSnapshotClass per
driver with the label `velero.io/csi-volumesnapshot-class: "true"`. The [data
movement page][vcsi] says to use `deletionPolicy: Delete` for the built-in
data movers. The class here is `p08-06-snapclass`:

```yaml
apiVersion: snapshot.storage.k8s.io/v1
kind: VolumeSnapshotClass
metadata:
  name: p08-06-snapclass
  labels:
    velero.io/csi-volumesnapshot-class: "true"
driver: hostpath.csi.k8s.io
deletionPolicy: Delete
```

Both namespaces get an egress-only policy, built by the `egress` helper
that step 4 shows: default deny for egress, then DNS and the API server's
address on port 6443. The policies leave ingress open on purpose, because
the kubelet's probes must reach the pods. The lab probes only the Velero
namespace's policy, in step 4, so these two are applied here but not shown
denying anything.

[03.06](../03-config-and-storage/06-csi-snapshots-and-storage-failures.md) covers the snapshot model and
the CSI driver in depth, and this section does not repeat it.

[hpd]: https://github.com/kubernetes-csi/csi-driver-host-path/tree/v1.19.0/deploy
[hpm]: https://raw.githubusercontent.com/kubernetes-csi/csi-driver-host-path/v1.19.0/deploy/kubernetes-1.35/hostpath/csi-hostpath-plugin.yaml
[es871]: https://github.com/kubernetes-csi/external-snapshotter/releases/tag/v8.7.1
[crd]: ../examples/security-lab/kind/cluster-restricted-default.yaml
[vinplace]: https://velero.io/docs/v1.19/volume-data-inplace-restore/
[delsts]: https://kubernetes.io/docs/tasks/run-application/delete-stateful-set/

### 4. Velero and its node agent

Velero runs as two workloads in its own namespace. The server owns the
backups. The node agent is a DaemonSet that moves volume data from the nodes
to the bucket. [08.02](02-backup-and-dr.md) covers the default install, with
CSI snapshots and no node agent, and the file-system-backup variant, whose
node agent reads host paths and so needs a privileged namespace. This install
is a third shape. It takes CSI snapshots and moves their data with the data
mover, so it runs a node agent, and that node agent mounts no host path. The
server runs as a non-root user.

The lab writes one values file and passes it to the chart. The chart is
`vmware-tanzu/velero` 12.2.5, the newest chart in the index on 2026-12-12.
Its appVersion is still 1.18.2, so the lab overrides the image to v1.19.0 and
applies the 1.19 CRDs from the CLI with `--skip-crds`. The values file is
shown whole. Only the store's public address is a placeholder, because this
guide is public. The script writes the file with `accessMode: ReadWrite` on
the source cluster and `ReadOnly` on the destination cluster, and the file
below is the `ReadWrite` one.

```yaml
image: {repository: velero/velero, tag: v1.19.0, digest: sha256:da94e0de154f837db0ada37ea0c168428943dab2c872efc10481189925de395f}
initContainers:
  - name: velero-plugin-for-aws
    image: velero/velero-plugin-for-aws:v1.15.0@sha256:cb8fdbefc54e2d99b124f6611bc8cad31a1e546689dfb2a32c9307339c492750
    imagePullPolicy: IfNotPresent
    securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
    volumeMounts: [{mountPath: /target, name: plugins}]
podSecurityContext: {runAsNonRoot: true, runAsUser: 1002, runAsGroup: 1000, seccompProfile: {type: RuntimeDefault}}
containerSecurityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
resources: {requests: {cpu: 100m, memory: 128Mi}, limits: {memory: 512Mi}}
# The server's root filesystem is read-only; Kopia writes its repository config and cache under the home directory.
extraVolumes: [{name: udmrepo, emptyDir: {sizeLimit: 64Mi}}, {name: kopia-cache, emptyDir: {sizeLimit: 256Mi}}]
extraVolumeMounts: [{name: udmrepo, mountPath: /home/cnb/udmrepo}, {name: kopia-cache, mountPath: /home/cnb/.cache}]
upgradeCRDs: false
cleanUpCRDs: false
snapshotsEnabled: false
deployNodeAgent: true
credentials: {existingSecret: velero-cloud-credentials}
configuration:
  features: EnableCSI
  backupSyncPeriod: 30s
  backupStorageLocation:
    - name: default
      provider: aws
      bucket: velero
      accessMode: ReadWrite
      config: {region: garage, s3Url: "http://p08-06-garage:3900", publicUrl: "http://<store-address>:3900", s3ForcePathStyle: "true"}
nodeAgent:
  disableHostPath: true
  podSecurityContext: {runAsUser: 0, seccompProfile: {type: RuntimeDefault}}
  containerSecurityContext: {allowPrivilegeEscalation: false, capabilities: {drop: ["ALL"]}}
  resources: {requests: {cpu: 100m, memory: 128Mi}, limits: {memory: 1Gi}}
```

What the parts do:

- **`image`** pins the server by tag and by the index digest of
  `velero/velero:v1.19.0`. The plugin image is pinned the same way, with the
  tag kept in the reference.
- **`initContainers`** copies the AWS plugin into the server's plugin
  directory. The copy runs with a read-only root and no capabilities.
- **`podSecurityContext` and `containerSecurityContext`** run the server as
  UID 1002, drop every capability and forbid privilege escalation.
- **`extraVolumes`** gives the server two emptyDirs. Its root filesystem is
  read-only, and Kopia writes its repository config and cache under the home
  directory. The first install failed on that write with
  `mkdir /home/cnb/udmrepo: read-only file system`. The
  [CSI data movement page][csi] names the same limit.
- **`upgradeCRDs: false` and `--skip-crds`** leave the CRDs to the CLI. The
  [1.19 upgrade page][upg] gives the way to apply them: run
  `velero install --crds-only --dry-run -o yaml` and pipe the output into
  `kubectl apply -f -`. The lab adds `--server-side` to that apply. It did
  not test the difference, so treat the flag as the lab's own choice.
- **`snapshotsEnabled: false`** turns off Velero's own volume snapshots. The
  CSI plugin takes the snapshots (`EnableCSI`), and the data mover copies
  their contents to the bucket.
- **`deployNodeAgent: true` with `nodeAgent.disableHostPath: true`** runs the
  node agent with no host path. The [CSI data movement page][csi] says the
  built-in data mover does not need the host path for pod volumes in the node
  agent pods, and that `--node-agent-disable-host-path` removes it when
  file-system backup is not used. Without a host path, the node agent does not
  need `privileged`.
- **`backupStorageLocation`** points at the lab's S3-compatible store. The
  bucket is `velero`. `s3Url` is the address the pods use, the store's
  container name on the kind network. `publicUrl` is the address the CLI uses
  for the pre-signed links in `describe` and `logs`, and `velero restore
  describe` failed without it. `s3ForcePathStyle` sets path-style addressing.
  `accessMode` is `ReadWrite` here and `ReadOnly` on the second cluster.
- **`backupSyncPeriod: 30s`** shortens the sync from its one-minute default,
  so the second cluster sees the backup sooner. It is a lab setting.
- **`credentials`** reads the store keys from a Secret. The lab creates the
  Secret from a file, so the keys never appear in the values file.

Before the install, the script labels the namespace, creates that Secret,
and applies the CRDs. The chart is already on disk, pulled and checked in
step 1, so there is no chart repository to add:

```bash
kubectl -n "$VNS" create secret generic velero-cloud-credentials --from-file=cloud=creds
velero install --crds-only --dry-run -o yaml | kubectl apply --server-side -f -
```

The lab installs with the Velero namespace labelled `restricted` first, on
purpose. Then it relaxes the namespace. The next two subsections show each
step. The first label is the strictest one:

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: p08-06-velero
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
```

#### Deliberate: the node agent under restricted

This step is a deliberate failure. The namespace is labelled `restricted` for
enforce, audit and warn. The Helm install runs, and the server comes up. The
node agent does not start:

```bash
helm install velero "$DL/velero-$VELERO_CHART.tgz" -n "$VNS" --skip-crds -f velero-values.yaml 2>&1 | grep -E '^(NAME|STATUS):'
kubectl -n "$VNS" rollout status deploy/velero --timeout=240s
```

<!-- gate: output -->
```text
NAME: velero
STATUS: deployed
```

<!-- gate: output -->
```text
Waiting for deployment "velero" rollout to finish: 0 of 1 updated replicas are available...
deployment "velero" successfully rolled out
```

```bash
kubectl -n "$VNS" get ds node-agent
```

<!-- gate: output -->
```text
NAME         DESIRED   CURRENT   READY   UP-TO-DATE   AVAILABLE   NODE SELECTOR   AGE
node-agent   1         0         0       0            0           <none>          35s
```

The DaemonSet wants one pod (`DESIRED 1`), and none exists (`CURRENT 0`).
The events give the reason:

```bash
kubectl -n "$VNS" get events --field-selector reason=FailedCreate -o jsonpath='{.items[0].message}' | cut -c1-330; echo
```

<!-- gate: output -->
```text
Error creating: pods "node-agent-879k8" is forbidden: violates PodSecurity "restricted:latest": runAsNonRoot != true (pod or container "node-agent" must set securityContext.runAsNonRoot=true), runAsUser=0 (pod must not set runAsUser=0)
```

The node agent asks for `runAsUser: 0`, and it does not set
`runAsNonRoot: true`. The restricted level forbids both, so the admission
controller refuses the pod. Nothing in the cluster is broken. The rule did
its job. The open question is whether the exception is justified.

#### Baseline for the data mover

The upstream notes say the data mover pods must run as root. Velero does not
allow a read-only root filesystem on them, and they run at BestEffort QoS,
per the [CSI data movement page][csi]. The restricted level cannot admit
them. The lab sets enforce to `baseline` and keeps audit and warn at
`restricted`. Audit and warn still report what restricted would reject:

The relaxed label is the namespace manifest below, which `ns "$VNS" baseline`
applies:

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: p08-06-velero
  labels:
    pod-security.kubernetes.io/enforce: baseline
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
```

```bash
ns "$VNS" baseline
kubectl -n "$VNS" rollout status ds/node-agent --timeout=240s
```

<!-- gate: output -->
```text
Waiting for daemon set "node-agent" rollout to finish: 0 out of 1 new pods have been updated...
Waiting for daemon set "node-agent" rollout to finish: 0 of 1 updated pods are available...
daemon set "node-agent" successfully rolled out
```

```bash
kubectl get ns "$VNS" -L pod-security.kubernetes.io/enforce,pod-security.kubernetes.io/audit,pod-security.kubernetes.io/warn
```

<!-- gate: output -->
```text
NAME            STATUS   AGE   ENFORCE    AUDIT        WARN
p08-06-velero   Active   42s   baseline   restricted   restricted
```

Baseline is enough for this install, for three reasons. It allows root, and
the data mover needs root. The lab sets `disableHostPath`, so no pod mounts
a host path, and baseline forbids those. The node agent is not privileged,
and baseline forbids that too. The data mover pods ran and uploaded the
volume under this label, as step 6 below shows. Baseline is the strictest
level this component passes. Restricted stays on for audit and warn, so a
reviewer still sees every pod that restricted would reject.

The lab then limits the namespace's traffic. The `egress` helper applies a
default-deny policy for the listed directions. It then allows DNS, and the
two single hosts it is given, the API server and the store:

```bash
# egress NS TYPES [CIDR:PORT ...]: default deny for TYPES (Ingress,Egress or Egress), then DNS
# and the listed addresses out. Addresses are single hosts.
egress() {
  local n=$1 types=$2; shift 2
  {
    printf 'apiVersion: networking.k8s.io/v1\nkind: NetworkPolicy\nmetadata: {name: default-deny, namespace: %s}\nspec:\n  podSelector: {}\n  policyTypes: [%s]\n---\n' "$n" "$types"
    printf 'apiVersion: networking.k8s.io/v1\nkind: NetworkPolicy\nmetadata: {name: allow-egress, namespace: %s}\nspec:\n  podSelector: {}\n  policyTypes: [Egress]\n  egress:\n' "$n"
    printf '    - to:\n        - namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: kube-system}}\n          podSelector: {matchLabels: {k8s-app: kube-dns}}\n      ports: [{port: 53, protocol: UDP}, {port: 53, protocol: TCP}]\n'
    for a in "$@"; do printf '    - to: [{ipBlock: {cidr: %s/32}}]\n      ports: [{port: %s, protocol: TCP}]\n' "${a%%:*}" "${a##*:}"; done
  } | kubectl apply -f - >/dev/null
}
```

The two addresses come from the cluster and from Docker. `VAPI` is the API
server's address, read from the `kubernetes` Service's EndpointSlice, and
`GIP` is the store container's address on the kind network:

```bash
VAPI=$(kubectl get endpointslice -l kubernetes.io/service-name=kubernetes -o jsonpath='{.items[0].endpoints[0].addresses[0]}')
GIP=$(docker inspect -f '{{(index .NetworkSettings.Networks "kind").IPAddress}}' "$GARAGE")
```

The lab calls it with the namespace, the directions and the two addresses:

```bash
egress "$VNS" Ingress,Egress "$VAPI:6443" "$GIP:3900"
```

The helper takes single hosts only, as its comment says. The two addresses
are the API server's and the store's, so apart from DNS nothing else is
allowed out. The default-deny policy also covers ingress, and the Velero
pods need none.

The call applies these two policies. The two `ipBlock` addresses are
placeholders for the API server's and the store's:

```yaml
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny, namespace: p08-06-velero}
spec:
  podSelector: {}
  policyTypes: [Ingress,Egress]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-egress, namespace: p08-06-velero}
spec:
  podSelector: {}
  policyTypes: [Egress]
  egress:
    - to:
        - namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: kube-system}}
          podSelector: {matchLabels: {k8s-app: kube-dns}}
      ports: [{port: 53, protocol: UDP}, {port: 53, protocol: TCP}]
    - to: [{ipBlock: {cidr: 192.0.2.10/32}}]
      ports: [{port: 6443, protocol: TCP}]
    - to: [{ipBlock: {cidr: 192.0.2.20/32}}]
      ports: [{port: 3900, protocol: TCP}]
```

Once the policy is in place, the lab waits for the store to accept the
location, so the backup can start:

```bash
wait_for 'velero backup-location get | grep -q Available' 24
velero backup-location get
```

<!-- gate: output -->
```text
NAME      PROVIDER   BUCKET/PREFIX   PHASE       LAST VALIDATED                  ACCESS MODE   DEFAULT
default   aws        velero          Available   2026-12-12 06:50:40 +0000 UTC   ReadWrite     true
```

The registry records each exception with its reason, its upstream and an
expiry. The entry for this namespace is:

```yaml
  - namespace: p08-06-velero
    level: baseline
    reason: >-
      Velero's CSI snapshot data mover runs as root. Upstream says the data mover
      pods need to run as root because the built-in mover restores volume data and
      metadata, and it does not allow a read-only root filesystem on them. The
      restricted level forbids root, and baseline allows it. The lab runs the node
      agent without host paths (nodeAgent.disableHostPath), so baseline is enough
      and the file-system-backup exception in the velero namespace is not needed.
      The namespace keeps audit and warn at restricted and the Velero server runs
      as a non-root user with every capability dropped.
    upstream: https://velero.io/docs/v1.19/csi-snapshot-data-movement/
    chapter: 08-day-2-operations/06-restore-drills-and-cluster-migration.md
    expires: 2027-06-30
```

The CSI namespace has its own entry, `p08-06-csi` at `privileged`, for the
plugin's privileged containers and hostPath mounts. Both expire on
2027-06-30. After that date the registry gate fails until someone renews the
entry with a fresh reason.

The contrast is the file-system-backup variant in
[08.02](02-backup-and-dr.md). That variant reads pod volumes through a
hostPath and runs the node agent as root. The Pod Security Standards forbid
hostPath at baseline, so its namespace needs `privileged`, which is a wider
exception. The CSI data mover here needs only baseline, because its node
agent has no hostPath.

The lab then checks who runs where:

```bash
kubectl -n "$VNS" get ds node-agent -o jsonpath='{.spec.template.spec.volumes[*].name}'; echo
kubectl -n "$VNS" get pods -o custom-columns=NAME:.metadata.name,UID:.spec.securityContext.runAsUser,NONROOT:.spec.securityContext.runAsNonRoot
velero version
```

<!-- gate: output -->
```text
cloud-credentials scratch
```

<!-- gate: output -->
```text
NAME                     UID    NONROOT
node-agent-g2rhl         0      <none>
velero-df956775b-br9m7   1002   true
```

<!-- gate: output -->
```text
Client:
    Version: v1.19.0
    Git commit: 037f46918b63b9d4141e4051a22380802c2d615a
Server:
    Version: v1.19.0
```

The node agent runs as UID 0. The server runs as UID 1002 with
`runAsNonRoot: true`. The server and the node agent both report v1.19.0.

The lab then checks what the default-deny policy blocks. It lists the two
policies, then starts a short-lived Pod in the Velero namespace. The Pod opens
a TCP connection to two ports on each of two destinations. On the store, port
3900 is on the allow list and port 3901, the store's internal RPC port, is
not. On the CoreDNS Pod, port 53 is on the allow list and port 9153, its
metrics port, is not. The `probe` helper applies this Pod, with the
destination and ports filled in. The address below is a placeholder:

```yaml
apiVersion: v1
kind: Pod
metadata: {name: to-store, namespace: p08-06-velero}
spec:
  restartPolicy: Never
  automountServiceAccountToken: false
  securityContext: {runAsNonRoot: true, runAsUser: 999, seccompProfile: {type: RuntimeDefault}}
  containers:
    - name: probe
      image: postgres@sha256:1beaa3084eee2676f20a9cd9928f0bf2c5bf674f8e49f81017912183d377c61c  # postgres:16 as pinned by the Bookstore
      securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
      command: [bash, -c]
      args:
        - |
          sleep 30
          for p in "$@"; do
            timeout 5 bash -c "exec 3<>/dev/tcp/192.0.2.20/$p" 2>/dev/null
            case $? in 0) echo "port $p: connected" ;; 124) echo "port $p: timed out" ;; *) echo "port $p: refused" ;; esac
          done
        - probe
        - "3900"
        - "3901"
```

A dropped packet makes the connection time out, and a closed port refuses it,
so the two outcomes differ. The lab also opens port 3901 from the node
container, which no policy covers, to show that the port is open:

```bash
kubectl -n "$VNS" get networkpolicy -o custom-columns=NAME:.metadata.name,TYPES:.spec.policyTypes
DNSIP=$(kubectl -n kube-system get pod -l k8s-app=kube-dns -o jsonpath='{.items[0].status.podIP}')
probe to-store "$GIP" 3900 3901
probe to-coredns "$DNSIP" 53 9153
docker exec "$NODE" bash -c "timeout 5 bash -c 'exec 3<>/dev/tcp/$GIP/3901' && echo 'port 3901 from the node: connected'"
```

<!-- gate: output -->
```text
NAME           TYPES
allow-egress   [Egress]
default-deny   [Ingress Egress]
```

<!-- gate: output -->
```text
port 3900: connected
port 3901: timed out
```

<!-- gate: output -->
```text
port 53: connected
port 9153: timed out
```

<!-- gate: output -->
```text
port 3901 from the node: connected
```

The allowed ports connect and the others time out, so the policy blocks an
address that is not on the allow list. The node check shows that port 3901 is
open on the store, so the timeout is the policy and not a closed port.

The Pod waits 30 seconds before it connects, and the wait is not decoration.
The first two recordings of this lab ran the probe with no wait, and every
connection went through, including the ones the policy should have dropped.
A minimal test on a plain kind cluster did the same: a Pod that connected at
once reached the denied port, and one that waited 20 seconds first timed out.
The lab did not find the cause. It fits the fail-open behaviour that
[02.06](../02-networking/06-network-policies.md) describes for kindnet, where
a packet the policy engine cannot evaluate yet is accepted. So treat the first
seconds of a new Pod as unfiltered on this cluster, and probe after a wait.

### 5. The workload and its marker row

The workload is a Postgres 16 StatefulSet in the namespace `p08-06-app`. The
lab labels that namespace `restricted` before it applies anything:

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: p08-06-app
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
```

It then creates the `db` Secret that the pod reads its settings from. The
password is a random value that the lab does not print:

```bash
kubectl -n "$NS" create secret generic db --from-literal=POSTGRES_PASSWORD="$POSTGRES_PASSWORD" --from-literal=POSTGRES_USER=app --from-literal=POSTGRES_DB=app
```

The file below is the rest of the namespace's contents. For the baseline
this workload meets, see [05.02](../05-security/02-pod-security.md). The
pod's ServiceAccount has no API token. A default-deny NetworkPolicy covers
the namespace, and the lab never connects to the database over the network,
because it uses `kubectl exec`. The reader role is a ClusterRole, and a
RoleBinding in the namespace binds it to the ServiceAccount. Step 9 of the
drill uses that binding. The PVC template uses the StorageClass
`p08-06-standard`.

```yaml
apiVersion: v1
kind: ServiceAccount
metadata: {name: postgres, namespace: p08-06-app}
automountServiceAccountToken: false
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny, namespace: p08-06-app}
spec:
  podSelector: {}
  policyTypes: [Ingress, Egress]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata: {name: p08-06-reader}
rules:
  - apiGroups: [""]
    resources: [configmaps]
    verbs: [get, list]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata: {name: reader, namespace: p08-06-app}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: p08-06-reader}
subjects: [{kind: ServiceAccount, name: postgres, namespace: p08-06-app}]
---
apiVersion: v1
kind: Service
metadata: {name: postgres, namespace: p08-06-app}
spec:
  selector: {app: postgres}
  ports: [{port: 5432}]
---
apiVersion: apps/v1
kind: StatefulSet
metadata: {name: postgres, namespace: p08-06-app}
spec:
  serviceName: postgres
  replicas: 1
  selector: {matchLabels: {app: postgres}}
  template:
    metadata: {labels: {app: postgres}}
    spec:
      serviceAccountName: postgres
      automountServiceAccountToken: false
      terminationGracePeriodSeconds: 30
      securityContext:
        runAsNonRoot: true
        runAsUser: 999
        runAsGroup: 999
        fsGroup: 999
        fsGroupChangePolicy: OnRootMismatch
        seccompProfile: {type: RuntimeDefault}
      containers:
        - name: postgres
          image: postgres@sha256:1beaa3084eee2676f20a9cd9928f0bf2c5bf674f8e49f81017912183d377c61c  # postgres:16 as pinned by the Bookstore
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: ["ALL"]}
          envFrom: [{secretRef: {name: db}}]
          env: [{name: PGDATA, value: /var/lib/postgresql/data/pgdata}]
          readinessProbe:
            exec: {command: ["pg_isready", "-U", "app", "-d", "app"]}
            periodSeconds: 5
          resources:
            requests: {cpu: 100m, memory: 128Mi}
            limits: {memory: 384Mi}
          volumeMounts:
            - {name: data, mountPath: /var/lib/postgresql/data}
            - {name: run, mountPath: /var/run/postgresql}
            - {name: tmp, mountPath: /tmp}
      volumes:
        - {name: run, emptyDir: {sizeLimit: 8Mi}}
        - {name: tmp, emptyDir: {sizeLimit: 32Mi}}
  volumeClaimTemplates:
    - metadata: {name: data}
      spec:
        accessModes: [ReadWriteOnce]
        storageClassName: p08-06-standard
        resources: {requests: {storage: 1Gi}}
```

The pod runs as UID 999 with a read-only root filesystem. Postgres keeps its
data on the PVC. Its socket directory and its temporary files go to two
emptyDirs, each with a size limit.

```bash
kubectl apply -f app.yaml
kubectl -n "$NS" rollout status sts/postgres --timeout=300s
kubectl -n "$NS" get pvc,svc -o custom-columns=NAME:.metadata.name,CLASS:.spec.storageClassName,STATUS:.status.phase,CLUSTER-IP:.spec.clusterIP
```

<!-- gate: output -->
```text
serviceaccount/postgres created
networkpolicy.networking.k8s.io/default-deny created
clusterrole.rbac.authorization.k8s.io/p08-06-reader created
rolebinding.rbac.authorization.k8s.io/reader created
service/postgres created
statefulset.apps/postgres created
```

<!-- gate: output -->
```text
Waiting for 1 pods to be ready...
partitioned roll out complete: 1 new pods have been updated...
```

<!-- gate: output -->
```text
NAME              CLASS             STATUS   CLUSTER-IP
data-postgres-0   p08-06-standard   Bound    <none>
postgres          <none>            <none>   <ip>
```

The `<ip>` is the transcript's own placeholder for the Service's cluster
address. Next the lab writes the marker. It inserts 200,000 random rows, adds
one row with a random token, and forces a checkpoint:

```bash
kubectl -n "$NS" exec postgres-0 -- psql -U app -d app -c "create table marker(id serial primary key, token text, at timestamptz default now())" -c "insert into marker(token) select md5(random()::text) from generate_series(1,200000)" -c "insert into marker(token) values ('$MARK')" -c "checkpoint"
```

<!-- gate: output -->
```text
CREATE TABLE
INSERT 0 200000
INSERT 0 1
CHECKPOINT
```

The lab reads the token back, then counts the rows:

```bash
marker
kubectl -n "$NS" exec postgres-0 -- psql -U app -d app -tAc "select count(*) from marker"
```

<!-- gate: output -->
```text
marker-28417a417476
```

<!-- gate: output -->
```text
200001
```

The 200,000 random rows give the backup real data to move. The token row is
the one the restore drill looks for. The count is 200,001, which is those
rows plus the token row. `marker` is the lab's helper that prints the
newest token, with `psql` run inside the pod.

A volume snapshot is crash-consistent. It captures the disk as it stands,
the way a power cut would leave it. It does not quiesce Postgres first, and
this lab runs no hook.
[03.05](../03-config-and-storage/05-stateful-data-patterns.md) covers
snapshot restore and crash-consistent snapshots for a Postgres clone. The
hook steps in step 3 of
[08.02](02-backup-and-dr.md) show how to run a command before the snapshot.
Database-native recovery is covered in
[08.07](07-database-recovery-with-cloudnativepg.md).

### 6. Back up with snapshotMoveData

The backup takes a CSI snapshot of the volume. The data mover then uploads
the volume's data to the bucket:

```bash
velero backup create b1 --include-namespaces "$NS" --snapshot-move-data --wait 2>&1 | tail -n 3
```

<!-- gate: output -->
```text
Waiting for backup to complete. You may safely press ctrl-c to stop waiting - your backup will continue in the background.
..........................
Backup completed with status: Completed. You may check for more information using the commands `velero backup describe b1` and `velero backup logs b1`.
```

```bash
velero backup get
```

<!-- gate: output -->
```text
NAME   STATUS      ERRORS   WARNINGS   CREATED                         EXPIRES   STORAGE LOCATION   QUEUE POSITION   SELECTOR
b1     Completed   0        0          2026-12-12 06:52:43 +0000 UTC   29d       default                             <none>
```

Three flags matter here:

- `--snapshot-move-data` hands the snapshot's data to a data mover, which
  uploads it to the store.
- `--data-mover` picks the mover. The default is `velero`, which is the
  built-in mover. The output below calls it `velero-fs`.
- `--backup-type` is `Incremental` by default. The other value is `Full`.

The describe output shows the volume, the mover and the result:

```bash
velero backup describe b1 --details | sed -n '/^Backup Volumes:/,/^HooksAttempted:/p' | cut -c1-160 | head -n 22
```

<!-- gate: output -->
```text
Backup Volumes:
  Velero-Native Snapshots: <none included>

  CSI Snapshots:
    p08-06-app/data-postgres-0:
      Data Movement:
        Operation ID: du-118ec6e5-cd96-4c45-8a13-a6046b8a569a.b82d1c43-6da4-45dded893
        Data Mover: velero-fs
        Backup Type: Incremental
        Uploader Type: kopia
        Moved data Size (bytes): 101215073
        Incremental data Size (bytes): 101215073
        Result: succeeded

  Pod Volume Backups: <none included>

HooksAttempted:  0
```

The uploader is Kopia, and the mover moved 101,215,073 bytes with the result
`succeeded`. The `Velero-Native Snapshots` line says none was taken, so the
CSI snapshot is the only one. The DataUpload records the data mover's work:

```bash
kubectl -n "$VNS" get dataupload -o custom-columns=NAME:.metadata.name,PHASE:.status.phase,TOTAL:.status.progress.totalBytes,DONE:.status.progress.bytesDone,NODE:.status.node,START:.status.startTimestamp,END:.status.completionTimestamp
```

<!-- gate: output -->
```text
NAME       PHASE       TOTAL       DONE        NODE                       START                  END
b1-hllw2   Completed   101215073   101215073   p08-06-src-control-plane   2026-12-12T06:52:57Z   2026-12-12T06:53:03Z
```

The upload ran from 06:52:57 to 06:53:03 UTC, a window of 6 seconds. It ran
on the source cluster's node, which is the only node in this one-node kind
cluster. Next the lab checks that no snapshot is left behind:

```bash
kubectl get volumesnapshot,volumesnapshotcontent -A --no-headers | wc -l
```

<!-- gate: output -->
```text
No resources found
0
```

No snapshot remains in the source cluster. The moved copy of the data is in
the bucket. Next, the bucket's size:

```bash
docker exec "$GARAGE" /garage bucket info "$BUCKET" 2>/dev/null | grep -E '^(Size|Objects)'
```

<!-- gate: output -->
```text
Size:            84.4 MB (80.5 MiB)
Objects:         24
```

<!-- gate: output -->
```text
backup took 28 seconds
```

The bucket holds 84.4 MB in 24 objects. The moved data was 101,215,073
bytes, from a 1Gi claim. The whole backup took 28 seconds, and the script
prints that time itself, from its own clock. These are the numbers from one
run, on one node, for one volume. They are not a benchmark.

Two upstream limits matter for a real setup. Velero uses one static
encryption key for every repository it creates, so anyone who can read the
bucket can decrypt the data. The bucket and its keys are part of the backup's
security. Also, deleting a backup does not shrink the storage until a
repository maintenance job runs successfully. Both are in the
[CSI data movement page][csi].

The footprint, after the backup:

```bash
docker stats --no-stream --format '{{.Name}} {{.MemUsage}}' "$NODE" "$GARAGE"
```

<!-- gate: output -->
```text
p08-06-src-control-plane 1.046GiB / 15.33GiB
p08-06-garage 93.36MiB / 256MiB
```

```bash
cat /proc/pressure/memory
```

<!-- gate: output -->
```text
some avg10=0.00 avg60=0.00 avg300=0.00 total=15
full avg10=0.00 avg60=0.00 avg300=0.00 total=15
```

The source node used 1.046 GiB of 15.33 GiB, and the store used 93.36 MiB of
256 MiB. Memory pressure stayed at zero over the 10, 60 and 300 second
averages. Check these numbers on your own hardware.

Velero 1.19 changes a few things that affect this setup:

- The Restic path for file-system backup is removed.
- The default prepare queue length for data movers is 5.
- New Kopia repositories use HMAC-SHA256-128 for their hash.
- `spec.config.credentialsFile` in a BackupStorageLocation is ignored. Use
  `spec.credential` instead.

The [v1.19.0 release notes][rel] list these changes. The
[compatibility matrix][matrix] says 1.19 was tested on Kubernetes 1.36.5 and
1.37.1. The lab's node image is v1.37.0, a patch level the matrix does not
name.

[csi]: https://velero.io/docs/v1.19/csi-snapshot-data-movement/
[upg]: https://velero.io/docs/v1.19/upgrade-to-1.19/
[fsb]: https://velero.io/docs/v1.19/file-system-backup/
[rel]: https://github.com/velero-io/velero/releases/tag/v1.19.0
[matrix]: https://github.com/velero-io/velero#velero-compatibility-matrix

### 7. Delete the namespace and restore it

A drill only tests the restore if the namespace is gone first. The target for
this restore is 300 seconds, written into the script before the run. The
clock starts after the delete, so the delete is not timed. Delete the
namespace, check that no volume is left, then restore from the bucket.

```bash
kubectl delete ns "$NS" --wait=true --timeout=300s
```

<!-- gate: output -->
```text
namespace "p08-06-app" deleted
```

Zero PersistentVolumes means the restore must create the volume again.

```bash
kubectl get pv --no-headers | wc -l
```

<!-- gate: output -->
```text
No resources found
0
```

Restore from the backup `b1`. `--wait` holds the command until the restore
finishes.

```bash
velero restore create r1 --from-backup b1 --wait 2>&1 | tail -n 2
```

<!-- gate: output -->
```text
# ...
Restore completed with status: Completed. You may check for more information using the commands `velero restore describe r1` and `velero restore logs r1`.
```

The volume's data comes back through the data mover. Each transfer is a
DataDownload object in the Velero namespace.

```bash
kubectl -n "$VNS" get datadownload -o custom-columns=NAME:.metadata.name,PHASE:.status.phase,TOTAL:.status.progress.totalBytes,DONE:.status.progress.bytesDone
```

<!-- gate: output -->
```text
NAME       PHASE       TOTAL       DONE
r1-srlvc   Completed   101215073   101215073
```

The StatefulSet rolls out, then the drill reads the marker row back:

```bash
kubectl -n "$NS" rollout status sts/postgres --timeout=300s
wait_for 'kubectl -n "$NS" exec postgres-0 -- pg_isready -U app -d app' 24
echo "expected: $MARK"
marker
```

<!-- gate: output -->
```text
Waiting for 1 pods to be ready...
partitioned roll out complete: 1 new pods have been updated...
```

<!-- gate: output -->
```text
expected: marker-28417a417476
```

<!-- gate: output -->
```text
marker-28417a417476
```

<!-- gate: output -->
```text
restore RTO: 32 seconds against a target of 300: within
```

The last line is the script's own: it starts a clock before `restore create`,
stops it after the marker read, and prints the elapsed time next to the
target. The restore took 32 seconds against 300. The clock does not cover
detection, the decision to restore, or anything before the create. A real
incident adds those minutes.

The restore is non-destructive by default. An object that already exists is
skipped, unless you pass `--existing-resource-policy update`. See the
[restore reference][vres].

### 8. Rebuild on a second cluster

This step deletes the source cluster and rebuilds from the bucket alone, on a
new cluster with a different StorageClass name. The target is 1,200 seconds.
The script starts the rebuild clock before it creates the new cluster, and
every `rebuild clock` line below is the elapsed time since then.

```bash
kind delete cluster --name "$SRC" 2>&1 | head -n 1
new_cluster p08-06-dst
```

<!-- gate: output -->
```text
Deleting cluster "p08-06-src" ...
```

<!-- gate: output -->
```text
Creating cluster "p08-06-dst" ...
Set kubectl context to "kind-p08-06-dst"
```

<!-- gate: output -->
```text
kubectl context: kind-p08-06-dst
rebuild clock: the cluster is ready after 27 seconds
```

The storage layer comes next. It is the same `storage` helper as in step 3,
with the new class name `p08-06-fast`. The driver's manifests set privileged
containers and hostPath volumes, so `restricted` prints the same PodSecurity
warnings for them, which the recording shows as it did in step 3. The
driver's namespace takes the lowest level the driver runs under, which is
`privileged`. `velero_install ReadOnly` then does what step 4 described:
the namespace, the Secret, the CRDs and a values file with
`accessMode: ReadOnly`.

```bash
storage p08-06-fast
velero_install ReadOnly
echo "rebuild clock: the storage layer is ready after $((SECONDS - T1)) seconds"
```

<!-- gate: output -->
```text
rebuild clock: the storage layer is ready after 65 seconds
```

The install is the same command as on the source cluster. The lab then
relaxes the namespace to `baseline`, because the data mover pods run as root
and `restricted` refuses that, as the
[CSI data movement page][vcsi] says. It applies the same egress policy and
waits for both workloads.

```bash
helm install velero "$DL/velero-$VELERO_CHART.tgz" -n "$VNS" --skip-crds -f velero-values.yaml 2>&1 | grep -E '^(NAME|STATUS):'
ns "$VNS" baseline
kubectl -n "$VNS" rollout status deploy/velero --timeout=240s
kubectl -n "$VNS" rollout status ds/node-agent --timeout=240s
egress "$VNS" Ingress,Egress "$VAPI:6443" "$GIP:3900"
```

<!-- gate: output -->
```text
NAME: velero
STATUS: deployed
```

<!-- gate: output -->
```text
Waiting for deployment "velero" rollout to finish: 0 of 1 updated replicas are available...
deployment "velero" successfully rolled out
```

<!-- gate: output -->
```text
daemon set "node-agent" successfully rolled out
```

Velero syncs the backup from the bucket before the restore can see it:

```bash
wait_for 'velero backup get b1' 36
echo "rebuild clock: Velero has synced the backup after $((SECONDS - T1)) seconds"
velero backup-location get
velero backup get
kubectl get sc
```

<!-- gate: output -->
```text
rebuild clock: Velero has synced the backup after 137 seconds
```

<!-- gate: output -->
```text
NAME      PROVIDER   BUCKET/PREFIX   PHASE       LAST VALIDATED                  ACCESS MODE   DEFAULT
default   aws        velero          Available   2026-12-12 06:55:14 +0000 UTC   ReadOnly      true
```

<!-- gate: output -->
```text
NAME   STATUS      ERRORS   WARNINGS   CREATED                         EXPIRES   STORAGE LOCATION   QUEUE POSITION   SELECTOR
b1     Completed   0        0          2026-12-12 06:52:43 +0000 UTC   29d       default                             <none>
```

<!-- gate: output -->
```text
NAME                    PROVISIONER             RECLAIMPOLICY   VOLUMEBINDINGMODE      ALLOWVOLUMEEXPANSION   AGE
p08-06-fast (default)   hostpath.csi.k8s.io     Delete          Immediate              true                   108s
standard                rancher.io/local-path   Delete          WaitForFirstConsumer   false                  2m8s
```

`ReadOnly` disables backup creation and deletion from the second cluster, so
Velero there will not add or remove backups in the record it reads. The
object store stays the source of truth, as [How Velero works][hvw] explains.
It does not make the bucket read-only. Every restore writes into the same
bucket, under `restores/<name>/`. In Velero v1.19.0's restore controller and
object store ([restore_controller.go][vrc], [object_store.go][vos]), a
restore calls `PutRestoreLog`, `PutRestoreResults`,
`PutRestoredResourceList`, `PutRestoreItemOperations` and
`PutRestoreVolumeInfo`. The controller adds a failed log upload to the
restore's errors, and a restore with errors ends `PartiallyFailed`. This was
read from the source and not run.

`ReadOnly` is a Velero setting, not a storage permission. The lab hands the
second cluster the same read-write key as the first, in the same
`velero-cloud-credentials` Secret. A compromised second cluster, or its
root data-mover pods, could still write to the bucket and delete from it.
A key that can only read the bucket looks like the fix, but the restore
writes above mean such a key would make every restore on the second cluster
report errors, and its stored results and warnings would be lost. Two
options work. Allow writes only under the `restores/` prefix, with an S3 or
IAM prefix condition on a store that supports one (Garage does not have
prefix policies), or issue a read-only key and test it in your own drill,
expecting restore errors. The lab did neither: it did not test a read-only
key, and it did not test a prefix-scoped key.

Sync runs every minute by default (`--backup-sync-period`), and the lab sets
30 seconds. Some of the 72 seconds after the storage layer is the wait for the
first sync, at most 30 seconds at the lab's period. The rest covers the Velero
install and the rollouts, and the transcript does not split the time.

Moving to a new cluster has limits, per the [migration page][mig]. Velero
does not restore into a cluster with a lower Kubernetes version than the
backup came from. If an upgrade breaks the compatibility of the API groups,
the custom resources have to be updated first. Where the clusters cannot share
snapshots, the page points to the data mover or file-system backup, which is
why this lab moves the bytes through the bucket.

On the slower lab host, the pulls of the seven CSI sidecar images took
minutes and stretched the rebuild. The committed recording is from a runner,
so the 175 seconds below is a fast host's number. Expect more on a small
one, and time your own drill.

#### The StorageClass mapping

The backup names the claim's class `p08-06-standard`. The rebuilt cluster has
no class by that name, as the `kubectl get sc` output above shows, so a
ConfigMap in the Velero namespace maps it to `p08-06-fast`. The two labels
mark it as plugin configuration for the RestoreItemAction that changes
storage classes, as the [restore reference][vres] describes.

A ConfigMap has no Pod spec, so the baseline's securityContext fields do not
apply to it. It holds no secret.

```yaml
apiVersion: v1
kind: ConfigMap
metadata:
  name: change-storage-class
  namespace: p08-06-velero
  labels:
    velero.io/plugin-config: ""
    velero.io/change-storage-class: RestoreItemAction
data:
  p08-06-standard: p08-06-fast
```

Save it as `sc-map.yaml`, apply it, and restore again as `r2`:

```bash
kubectl apply -f sc-map.yaml
velero restore create r2 --from-backup b1 --wait 2>&1 | tail -n 2
kubectl -n "$VNS" get datadownload -o custom-columns=NAME:.metadata.name,PHASE:.status.phase,TOTAL:.status.progress.totalBytes,DONE:.status.progress.bytesDone
kubectl -n "$NS" rollout status sts/postgres --timeout=300s
wait_for 'kubectl -n "$NS" exec postgres-0 -- pg_isready -U app -d app' 24
echo "expected: $MARK"
marker
```

<!-- gate: output -->
```text
configmap/change-storage-class created
```

<!-- gate: output -->
```text
# ...
Restore completed with status: Completed. You may check for more information using the commands `velero restore describe r2` and `velero restore logs r2`.
```

<!-- gate: output -->
```text
NAME       PHASE       TOTAL       DONE
r2-6sfn6   Completed   101215073   101215073
```

<!-- gate: output -->
```text
Waiting for 1 pods to be ready...
partitioned roll out complete: 1 new pods have been updated...
```

<!-- gate: output -->
```text
expected: marker-28417a417476
```

<!-- gate: output -->
```text
marker-28417a417476
```

<!-- gate: output -->
```text
rebuild RTO: 175 seconds against a target of 1200: within
```

The rebuild RTO runs from the cluster build to the marker read.

The rebuild RTO is 175 seconds against the 1,200-second target, and the
script prints `within`. The 1.19.0 known issue with mixed binding modes,
described under Diagram C, did not apply: this Pod has one claim.

### 9. What did not travel

The claims, the StatefulSet and the Service came back. Some changed, and some
did not come back.

```bash
kubectl -n "$NS" get pvc -o custom-columns=NAME:.metadata.name,CLASS:.spec.storageClassName,STATUS:.status.phase
kubectl -n "$NS" get sts postgres -o jsonpath='the StatefulSet template names class {.spec.volumeClaimTemplates[0].spec.storageClassName}{"\n"}'
```

<!-- gate: output -->
```text
NAME              CLASS         STATUS
data-postgres-0   p08-06-fast   Bound
```

<!-- gate: output -->
```text
the StatefulSet template names class p08-06-fast
```

The mapping rewrote the StatefulSet's `volumeClaimTemplates` class as well as
the claim. Any workload with a claim template needs the mapping to cover it.

The Service got a new address, so clients that stored the old IP will not
reach it. Point clients at the Service name. The script read `OLD_IP` from
the Service's `clusterIP` on the source cluster, before the backup:

```bash
NEW_IP=$(kubectl -n "$NS" get svc postgres -o jsonpath='{.spec.clusterIP}')
[ "$NEW_IP" = "$OLD_IP" ] && echo "the Service kept its address" || echo "the Service has a new address"
```

<!-- gate: output -->
```text
the Service has a new address
```

Velero drops NodePorts that Kubernetes assigned automatically and keeps the
ones you set. `--preserve-nodeports` keeps the automatic ones as well. See the
[restore reference](https://velero.io/docs/v1.19/restore-reference/). The lab
used no NodePort, so it shows no result.

The RoleBinding came back and names a ClusterRole. The ClusterRole did not:

```bash
kubectl -n "$NS" get rolebinding reader -o jsonpath='{.roleRef.kind} {.roleRef.name}{"\n"}'
kubectl get clusterrole p08-06-reader 2>&1
```

<!-- gate: output -->
```text
ClusterRole p08-06-reader
```

<!-- gate: output -->
```text
Error from server (NotFound): clusterroles.rbac.authorization.k8s.io "p08-06-reader" not found
```

A namespace backup leaves cluster-scoped resources out by default, per the
[resource filtering page](https://velero.io/docs/v1.19/resource-filtering/).
The binding grants nothing now. The risk is later: a ClusterRole created with
the same name is picked up by the binding without a warning. Keep
cluster-scoped objects in Git and apply them before the restore.

```bash
velero restore get r2
velero restore describe r2 | sed -n '/^Warnings:/,/^Errors:/p' | cut -c1-220
```

<!-- gate: output -->
```text
NAME   BACKUP   STATUS      STARTED                         COMPLETED                       ERRORS   WARNINGS   CREATED                         SELECTOR
r2     b1       Completed   2026-12-12 06:56:17 +0000 UTC   2026-12-12 06:56:53 +0000 UTC   0        1          2026-12-12 06:56:17 +0000 UTC   <none>
```

<!-- gate: output -->
```text
Warnings:
  Velero:     <none>
  Cluster:    <none>
  Namespaces:
    p08-06-app:  could not restore, ConfigMap:kube-root-ca.crt already exists. Warning: the in-cluster version is different than the backed-up version
```

The warning is `kube-root-ca.crt`. Each namespace gets this ConfigMap from its
cluster. The restore skipped the backed-up copy and kept the new cluster's,
which is the right result.

The same `describe` output lists the kinds this restore leaves out by
default:

<!-- gate: output -->
```text
Resources:
  Included:        *
  Excluded:        nodes, events, events.events.k8s.io, backups.velero.io, restores.velero.io, resticrepositories.velero.io, csinodes.storage.k8s.io, volumeattachments.storage.k8s.io, backuprepositories.velero.io
  Cluster-scoped:  auto
```

Those kinds belong to the cluster or to Velero itself, so none should be
expected back.

Node-bound volumes are not covered by this run. The
[file-system backup page][fsb] says hostPath volumes are not supported and
local persistent volumes are. The lab's volumes are CSI volumes, and it ran
neither case. See "Cited, not run".

### 10. Move a volume to another class by rebinding the claim

A PersistentVolume records the StorageClass it was provisioned from. You can
change that record and hand the same volume to a new claim. Nothing is
copied. The bytes stay where they are, and only the class label and the claim
move. That only works inside one driver and one backend, because the volume
never leaves the storage system it lives on. If the new class uses another
driver or another backend, skip to step 11.

The reclaim policy decides what happens to a volume when its claim is
deleted. With `Retain`, the volume is kept and moves to the `Released` phase.
A released volume is not given to another claim until its `claimRef` is
cleared. A claim can pre-bind to a specific volume with `volumeName`. The
Kubernetes page on [persistent volumes][pv-docs] documents both, and
[03.04, reclaim][r0304] covers the policy itself. 03.04 shows `Retain`, the
`Released` phase and clearing `claimRef`. This step adds only the class change
and the rebind.

The steps below stop the database, set the policy to `Retain`, delete the
claim, and then rebind the volume to a claim of the new class. The script
reads the volume's name from the claim first, as `PV`:

```bash
PV=$(kubectl -n "$NS" get pvc data-postgres-0 -o jsonpath='{.spec.volumeName}')
```

Create the new class first. It uses the same driver as the other two, and it
sets `Retain`, so a volume provisioned from it is kept when its claim goes:

```yaml
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata: {name: p08-06-archive}
provisioner: hostpath.csi.k8s.io
reclaimPolicy: Retain
volumeBindingMode: Immediate
```

```bash
kubectl apply -f archive.yaml
```

<!-- gate: output -->
```text
storageclass.storage.k8s.io/p08-06-archive created
```

Stop the StatefulSet. A database that is still running would write to the
volume while it is copied or moved, and Kubernetes does not check that for
you. `wait_for` is the polling helper the lab uses. It repeats the test until
it passes.

```bash
kubectl -n "$NS" scale sts/postgres --replicas=0
wait_for '[ "$(kubectl -n "$NS" get pods --no-headers | wc -l)" = 0 ]' 24
```

<!-- gate: output -->
```text
statefulset.apps/postgres scaled
```

Set the volume's reclaim policy to `Retain` before the claim goes. Without
this step, deleting the claim would delete the volume.

```bash
kubectl patch pv "$PV" -p '{"spec":{"persistentVolumeReclaimPolicy":"Retain"}}'
```

<!-- gate: output -->
```text
persistentvolume/pvc-b5351e37-2277-41b3-b3f2-3ccf229eedab patched
```

Delete the claim. The volume stays, and the transcript shows what it looks like
afterwards.

```bash
kubectl -n "$NS" delete pvc data-postgres-0 --wait=true --timeout=120s
```

<!-- gate: output -->
```text
persistentvolumeclaim "data-postgres-0" deleted from p08-06-app namespace
```

```bash
kubectl get pv "$PV" -o custom-columns=NAME:.metadata.name,STATUS:.status.phase,RECLAIM:.spec.persistentVolumeReclaimPolicy,CLASS:.spec.storageClassName
```

<!-- gate: output -->
```text
NAME                                       STATUS     RECLAIM   CLASS
pvc-b5351e37-2277-41b3-b3f2-3ccf229eedab   Released   Retain    p08-06-fast
```

The volume is `Released` and `Retain`. It still holds the data and still
names the old class. Now change the class and clear the `claimRef`, the record
that tied the volume to the deleted claim. With no `claimRef`, the volume is
`Available`.

```bash
kubectl patch pv "$PV" --type merge -p '{"spec":{"storageClassName":"p08-06-archive","claimRef":null}}'
```

<!-- gate: output -->
```text
persistentvolume/pvc-b5351e37-2277-41b3-b3f2-3ccf229eedab patched
```

Create the claim in the new class. It names the volume with `volumeName`, so
it binds to this volume and to no other. The script writes it with the
volume's name filled in, and the name below is the one from the recording:

```yaml
apiVersion: v1
kind: PersistentVolumeClaim
metadata: {name: data-postgres-0, namespace: p08-06-app}
spec:
  accessModes: [ReadWriteOnce]
  storageClassName: p08-06-archive
  volumeName: pvc-b5351e37-2277-41b3-b3f2-3ccf229eedab
  resources: {requests: {storage: 1Gi}}
```

```bash
kubectl apply -f pvc-archive.yaml
wait_for 'kubectl -n "$NS" get pvc data-postgres-0 -o jsonpath={.status.phase} | grep -q Bound' 24
```

<!-- gate: output -->
```text
persistentvolumeclaim/data-postgres-0 created
```

Start the StatefulSet again and wait for the pod to answer.

```bash
kubectl -n "$NS" scale sts/postgres --replicas=1
kubectl -n "$NS" rollout status sts/postgres --timeout=300s
wait_for 'kubectl -n "$NS" exec postgres-0 -- pg_isready -U app -d app' 24
```

<!-- gate: output -->
```text
statefulset.apps/postgres scaled
```

<!-- gate: output -->
```text
Waiting for 1 pods to be ready...
partitioned roll out complete: 1 new pods have been updated...
```

Check the claim. It is bound to the same volume, in the new class.

```bash
kubectl -n "$NS" get pvc data-postgres-0 -o custom-columns=NAME:.metadata.name,CLASS:.spec.storageClassName,VOLUME:.spec.volumeName
```

<!-- gate: output -->
```text
NAME              CLASS            VOLUME
data-postgres-0   p08-06-archive   pvc-b5351e37-2277-41b3-b3f2-3ccf229eedab
```

Then check the StatefulSet template.

```bash
kubectl -n "$NS" get sts postgres -o jsonpath='the StatefulSet template names class {.spec.volumeClaimTemplates[0].spec.storageClassName}{"\n"}'
```

<!-- gate: output -->
```text
the StatefulSet template names class p08-06-fast
```

This is the gotcha. The running pod uses the claim in the new class, but the
StatefulSet template still names the old class. If the claim is ever created
again from the template, it comes up in `p08-06-fast`. The two have to be made
to agree. The lab asked the API server to change the template, as a
server-side dry run so that nothing changed, and the request was refused:

```bash
kubectl -n "$NS" patch sts postgres --dry-run=server --type=json -p '[{"op":"replace","path":"/spec/volumeClaimTemplates/0/spec/storageClassName","value":"p08-06-archive"}]' 2>&1 | sed -E 's/Invalid value: \[.*\]:/Invalid value: [the claim template]:/'
```

<!-- gate: output -->
```text
The StatefulSet "postgres" is invalid: spec.volumeClaimTemplates: Invalid value: [the claim template]: field is immutable
```

The `sed` only shortens the claim template that the message prints. The
template is immutable on Kubernetes 1.37.0. The usual route is to delete the
StatefulSet with `--cascade=orphan`, which leaves its pods and claims alone
([the StatefulSet deletion page][delsts]), and then apply it again with the new
class. The lab did not run that route, so check it on your own cluster before
you rely on it.

Read the marker row to confirm the data came through the rebind.

```bash
echo "expected: $MARK"
marker
```

<!-- gate: output -->
```text
expected: marker-28417a417476
```

<!-- gate: output -->
```text
marker-28417a417476
```

### 11. Copy a volume with pv-migrate

Rebinding does not copy. When the target is another driver, another backend,
another size or another cluster, copy the data into a new claim with
[pv-migrate][pvm-repo]. The release used here is v3.9.0, published 2026-12-09.
The Linux x86_64 archive has the SHA-256
`c46b28288abcfba8b7754a80d0b738e210b18eadb52734175eee7e19d360426c`, from the
release's `checksums.txt`. Check it before you install the binary.

pv-migrate has five strategies: `mount`, `clusterip`, `loadbalancer`,
`nodeport` and `local`. The default order is `mount`, then `clusterip`, then
`loadbalancer`. `nodeport` and `local` are opt-in. The `mount` strategy runs
the copy in one pod that mounts both claims, as the `mounts=` field in the
recording below shows. This chapter uses it because both claims are in one
namespace. The other strategies are cited, not run: see the end of the
chapter.

pv-migrate does not quiesce a database. Its security model says application
consistency is out of scope, so the StatefulSet is scaled to zero before the
copy starts. See the [security model][pvsec] for the full list.

The rsync mover image is pinned by digest through the chart values. The
values set `rsync.image.tag` to `v3.9.0@sha256:` followed by the index digest
of `utkuozdemir/pv-migrate-rsync`, which is
`4fd8f5c7d31c255af3d62068481ced465292fa12784ff46939dd286bbda93b94`, read from
the Docker Hub registry API.

The first attempt fails on purpose, and it needs its own target claim. A
failed run can leave files in the destination, and the next run would then
meet them. So the script makes two empty claims in the lab's `p08-06-fast`
class, one for each attempt, with the same manifest and the name changed:

```yaml
apiVersion: v1
kind: PersistentVolumeClaim
metadata: {name: data-fail, namespace: p08-06-app}
spec:
  accessModes: [ReadWriteOnce]
  storageClassName: p08-06-fast
  resources: {requests: {storage: 1Gi}}
---
apiVersion: v1
kind: PersistentVolumeClaim
metadata: {name: data-copy, namespace: p08-06-app}
spec:
  accessModes: [ReadWriteOnce]
  storageClassName: p08-06-fast
  resources: {requests: {storage: 1Gi}}
```

The values file for the failing attempt pins the image and lowers the
retries from the chart's defaults of 10 attempts, 5 seconds apart, to 2
attempts, 2 seconds apart, so the failure ends quickly:

```yaml
rsync: {image: {tag: "v3.9.0@sha256:4fd8f5c7d31c255af3d62068481ced465292fa12784ff46939dd286bbda93b94"}, maxRetries: 2, retryPeriodSeconds: 2}
```

Scale to zero again, then create the two target claims.

```bash
kubectl -n "$NS" scale sts/postgres --replicas=0
wait_for '[ "$(kubectl -n "$NS" get pods --no-headers | wc -l)" = 0 ]' 24
kubectl apply -f pvc-data-fail.yaml -f pvc-data-copy.yaml
```

<!-- gate: output -->
```text
statefulset.apps/postgres scaled
```

<!-- gate: output -->
```text
persistentvolumeclaim/data-fail created
persistentvolumeclaim/data-copy created
```

#### Deliberate: a mover that cannot read the files

This step fails on purpose. The default mover runs as root, so it can read
any file on the source. With `--non-root` the mover runs as UID 10000 instead,
and the copy cannot read files that belong to another user. The
[CLI reference][pvcli] says the migration "will fail if the source PVC
contains files not readable by the non-root user".

The source data is owned by UID 999, the user the database runs as, and
Postgres keeps its data directory readable by that user only. The mover in
this run is UID 10000, so the first attempt fails.

```bash
pv-migrate --source data-postgres-0 --dest data-fail --source-namespace "$NS" --dest-namespace "$NS" --strategies mount --non-root -f mover-fast.yaml --no-cleanup-on-failure --helm-timeout 3m --show-progress-bar=false 2>&1 | tail -n 2 | cut -c1-300
```

<!-- gate: output -->
```text
06:57:19 ERR ❌ Migration failed error="mount: pod p08-06-app/pv-migrate-accurate-lemming-mount-rsync-zfxdz failed: rsync exited with code 23 (partial transfer due to error)"
```

The log names the cause. rsync cannot open the source directory. The lines
that mention retry attempts are filtered out.

```bash
POD=$(kubectl -n "$NS" get pods -o name | grep rsync | head -n 1)
kubectl -n "$NS" logs "$POD" | grep -v attempt | head -n 6 | cut -c1-200
```

<!-- gate: output -->
```text
+ rsync -av '--info=progress2,misc0,flist0' --no-inc-recursive -e 'ssh -o StrictHostKeyChecking=yes -o UserKnownHostsFile=/tmp/known_hosts -o GlobalKnownHostsFile=/dev/null -o HostKeyAlias=pv-migrate-
rsync: [sender] opendir "/source/pgdata" failed: Permission denied (13)
pgdata/
# ...

sent 59 bytes  received 15 bytes  148.00 bytes/sec
```

The security context of the failed mover pod is also useful. It shows the
non-root user, a `RuntimeDefault` seccomp profile, no privilege escalation and
all capabilities dropped. The failure is not a loose setting. It is the user.
The pod does not set `readOnlyRootFilesystem`, so the chart's non-root mover
has a writable root filesystem, and the lab did not try a read-only one.

```bash
kubectl -n "$NS" get "$POD" -o jsonpath='{.spec.securityContext}{"\n"}{.spec.containers[0].securityContext}{"\n"}'
```

<!-- gate: output -->
```text
{"fsGroup":10000}
{"allowPrivilegeEscalation":false,"capabilities":{"drop":["ALL"]},"runAsGroup":10000,"runAsNonRoot":true,"runAsUser":10000,"seccompProfile":{"type":"RuntimeDefault"}}
```

Remove the failed release before the next run.

```bash
pv-migrate cleanup --all --force 2>&1 | tail -n 1
```

<!-- gate: output -->
```text
06:57:20 INF    🧹 Removed release release=pv-migrate-accurate-lemming-mount namespace=p08-06-app
```

The fix is to run the mover as the owner of the files, not as root and not as
UID 10000. The values file below sets `rsync.podSecurityContext` and
`rsync.securityContext` to UID and GID 999. It keeps `runAsNonRoot`, the
`RuntimeDefault` seccomp profile and `allowPrivilegeEscalation: false`, and it
drops all capabilities. The mover still runs under the namespace's
`restricted` level. The command still passes `--non-root`, which is what
starts the mover without root, and the values override its UID.

This fix has a cost. The CLI reference says `--non-root` skips ownership and
directory-timestamp preservation (`--no-o --no-g --omit-dir-times`). Every
file in the copy is owned by the mover's UID. That suits a volume with one
owner, as this Postgres volume has. A volume with several owners, or one that
needs its original ownership, needs another route: run the default root mover
in a namespace that allows it, or fix ownership after the copy. The lab did
not test either.

```yaml
rsync:
  image: {tag: "v3.9.0@sha256:4fd8f5c7d31c255af3d62068481ced465292fa12784ff46939dd286bbda93b94"}
  podSecurityContext: {runAsNonRoot: true, runAsUser: 999, runAsGroup: 999, fsGroup: 999, seccompProfile: {type: RuntimeDefault}}
  securityContext: {runAsUser: 999, runAsGroup: 999, allowPrivilegeEscalation: false, capabilities: {drop: ["ALL"]}}
```

```bash
pv-migrate --source data-postgres-0 --dest data-copy --source-namespace "$NS" --dest-namespace "$NS" --strategies mount --non-root -f mover-values.yaml --no-cleanup-on-failure --helm-timeout 3m --show-progress-bar=false 2>&1 | tail -n 6 | cut -c1-300
```

<!-- gate: output -->
```text
06:57:20 INF       🚚 Created rsync job job=pv-migrate-exciting-weasel-mount-rsync namespace=p08-06-app image=docker.io/utkuozdemir/pv-migrate-rsync:v3.9.0 mounts=data-postgres-0:/source:ro,data-copy:/dest
06:57:20 INF    ⏳ Waiting for the job pod to start job=pv-migrate-exciting-weasel-mount-rsync
06:57:23 INF    🏃 Job pod is running pod=pv-migrate-exciting-weasel-mount-rsync-5fstx node=p08-06-dst-control-plane
06:57:24 INF    📂 Copied data transferred=96.5MiB
06:57:24 INF    🧹 Removed release release=pv-migrate-exciting-weasel-mount namespace=p08-06-app
06:57:24 INF ✅ Migration succeeded strategy=mount duration=5s
```

The copy finished in 5 seconds and moved 96.5MiB. The next command looks for
a leftover rsync pod and prints its log if it finds one. It prints nothing,
because pv-migrate already removed the release. The second command removes
any release that is left:

```bash
POD=$(kubectl -n "$NS" get pods -o name | grep rsync | head -n 1); [ -n "$POD" ] && kubectl -n "$NS" logs "$POD" | grep -v attempt | head -n 6 | cut -c1-200
pv-migrate cleanup --all --force 2>&1 | tail -n 1
```

<!-- gate: output -->
```text
06:57:25 INF 🧹 No pv-migrate releases found
```

A Postgres pod that mounts the new claim reads the marker. It is the same
check as step 10, on a different volume. The pod carries the baseline. It
runs under the namespace's `postgres` ServiceAccount, with no token mounted.

```yaml
apiVersion: v1
kind: Pod
metadata: {name: postgres-copy, namespace: p08-06-app, labels: {app: postgres-copy}}
spec:
  serviceAccountName: postgres
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 999
    runAsGroup: 999
    fsGroup: 999
    seccompProfile: {type: RuntimeDefault}
  containers:
    - name: postgres
      image: postgres@sha256:1beaa3084eee2676f20a9cd9928f0bf2c5bf674f8e49f81017912183d377c61c  # postgres:16 as pinned by the Bookstore
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities: {drop: ["ALL"]}
      envFrom: [{secretRef: {name: db}}]
      env: [{name: PGDATA, value: /var/lib/postgresql/data/pgdata}]
      resources:
        requests: {cpu: 100m, memory: 128Mi}
        limits: {memory: 384Mi}
      volumeMounts:
        - {name: data, mountPath: /var/lib/postgresql/data}
        - {name: run, mountPath: /var/run/postgresql}
        - {name: tmp, mountPath: /tmp}
  volumes:
    - name: data
      persistentVolumeClaim: {claimName: data-copy}
    - {name: run, emptyDir: {sizeLimit: 8Mi}}
    - {name: tmp, emptyDir: {sizeLimit: 32Mi}}
```

```bash
kubectl apply -f copy-pod.yaml
```

<!-- gate: output -->
```text
pod/postgres-copy created
```

```bash
kubectl -n "$NS" wait --for=condition=Ready pod/postgres-copy --timeout=240s
wait_for 'kubectl -n "$NS" exec postgres-copy -- pg_isready -U app -d app' 24
```

<!-- gate: output -->
```text
pod/postgres-copy condition met
```

```bash
echo "expected: $MARK"
marker postgres-copy
```

<!-- gate: output -->
```text
expected: marker-28417a417476
```

<!-- gate: output -->
```text
marker-28417a417476
```

The claims now show three volumes. `data-postgres-0` is the rebound original,
in the archive class. `data-copy` is the pv-migrate copy. `data-fail` is left
over from the deliberate failure. The script removes it with the rest of the
lab, when the clusters are deleted.

```bash
kubectl -n "$NS" get pvc -o custom-columns=NAME:.metadata.name,CLASS:.spec.storageClassName,STATUS:.status.phase
```

<!-- gate: output -->
```text
NAME              CLASS            STATUS
data-copy         p08-06-fast      Bound
data-fail         p08-06-fast      Bound
data-postgres-0   p08-06-archive   Bound
```

Choose between the two methods with one rule. If the source and target share
a driver, and the workload can stop, rebind the claim. If the backend, the
size or the cluster differs, copy with pv-migrate inside the cluster, or use
Velero to move the data to another cluster. The [backup and disaster
recovery chapter][r0802] covers Velero.

### 12. Footprint and cleanup

The second cluster and the object store were measured after the copy. The
footprint command reads the container memory use for both.

```bash
docker stats --no-stream --format '{{.Name}} {{.MemUsage}}' "$NODE" "$GARAGE"
```

<!-- gate: output -->
```text
p08-06-dst-control-plane 940.4MiB / 15.33GiB
p08-06-garage 93.23MiB / 256MiB
```

Memory pressure stayed at zero over the averaging windows. The `some` and
`full` lines show the averages, and the totals are cumulative counters.

```bash
cat /proc/pressure/memory
```

<!-- gate: output -->
```text
some avg10=0.00 avg60=0.00 avg300=0.00 total=18
full avg10=0.00 avg60=0.00 avg300=0.00 total=18
```

The peaks come from the memory log, `mem.log`, which a background loop in
the script fills by sampling `docker stats` every 10 seconds. This `awk`
program keeps the highest value per container, and converts GiB and KiB to
MiB.

```bash
awk '{n=$2+0; if ($2 ~ /GiB/) n*=1024; else if ($2 ~ /KiB|kB/) n/=1024; if (n>m[$1]) m[$1]=n} END {for (k in m) printf "peak %s %.0f MiB\n", k, m[k]}' mem.log | sort
```

<!-- gate: output -->
```text
peak p08-06-dst-control-plane 937 MiB
peak p08-06-garage 94 MiB
peak p08-06-src-control-plane 1157 MiB
```

Cleanup runs on exit, in a `trap`. It removes both clusters, the object store,
the sampler and the temporary directory, so the lab leaves nothing running.
If the process is killed before the trap runs, check with `kind get clusters`
and `docker ps -a` that nothing named `p08-06-` is left.

[pv-docs]: https://kubernetes.io/docs/concepts/storage/persistent-volumes/
[r0304]: ../03-config-and-storage/04-persistent-storage.md#reclaim
[pvm-repo]: https://github.com/utkuozdemir/pv-migrate/releases/tag/v3.9.0
[pvsec]: https://github.com/utkuozdemir/pv-migrate/blob/v3.9.0/docs/security-model.md
[kreclaim]: https://kubernetes.io/docs/tasks/administer-cluster/change-pv-reclaim-policy/
[r0802]: ../08-day-2-operations/02-backup-and-dr.md

## A restore runbook with a timed RTO

A restore that nobody has timed is a guess. Write the target down before the
drill starts. The lab sets two targets in the script before it runs: 300
seconds to restore one deleted namespace, and 1,200 seconds to rebuild
the namespace on a new cluster from the bucket alone. The script prints the
elapsed time, the target and `within` or `over`, so the result comes from the
clock and not from how the drill felt.

The numbers come from one run on a GitHub runner. Your cluster will differ.
Keep the order of the steps and the way you time them, and record your own
numbers.

| Drill | Target | Measured | Result |
|---|---|---|---|
| Restore the deleted namespace in place, read the marker (the delete is not timed) | 300 s | 32 s | within |
| Rebuild on a new cluster, read the marker | 1,200 s | 175 s | within |

The rebuild drill, in the order the script runs it:

1. Declare the drill, write the target next to the start time and start the
   clock. The script starts it just before it creates the new cluster.
2. Create the new cluster. The lab's was ready after 27 seconds.
3. Build the storage layer: the snapshot CRDs, the snapshot controller, a
   snapshot-capable CSI driver and a StorageClass. It was ready after 65
   seconds.
4. Install Velero with its backup location set to `ReadOnly`, then wait for it
   to sync the backup from the bucket. The sync finished after 137 seconds.
5. Apply the StorageClass mapping ConfigMap before the restore, because the
   restore reads it.
6. Create the restore from the backup, with `--wait`.
7. Check that the DataDownload is `Completed`, with its bytes done equal to
   its total. Do not call the restore done on the restore's own status alone.
8. Read the marker row from the database and compare it with the value written
   before the backup. Stop the clock here. The lab's check finished after 175
   seconds, and the script printed `within`.

The commands for steps 2 to 8 are in step 8 above, and the outputs are
there too. The in-place drill is step 7.

What the clock includes and what it leaves out matters as much as the
number. The lab's number starts when the drill is declared and stops when the
marker row is read back. It does not include:

- detection and the decision to restore
- DNS and traffic cutover to the restored workload
- cluster-scoped objects, which come back through Git (see step 9)
- Secrets outside the restored namespace
- a slower host, where image pulls stretch the rebuild

Write those down as separate timings if your drill needs them. Do not fold
them into the RTO without saying so.

A drill is repeated on a schedule, and it is not a one-off test. When a step
fails or the marker does not match, the failure is a finding. Record it, fix
it, and run the drill again before you change the target. The rebuild in the
lab produced findings of this kind, and they are not hidden in the numbers:

- The mapping rewrote the StatefulSet's `volumeClaimTemplates` class as well
  as the claim's, so the restored template names `p08-06-fast`.
- The Service came back with a new cluster IP. Clients that used the old
  address would not reach it.
- The RoleBinding `reader` came back, and the ClusterRole `p08-06-reader` it
  names did not. A namespace backup does not carry cluster-scoped objects, so
  the binding pointed at nothing.
- The restore finished `Completed` with one warning, because the new
  namespace already had its own `kube-root-ca.crt` ConfigMap. Velero kept the
  new cluster's copy.

## How it works under the hood

A backup is a `Backup` custom resource. When it runs with
`--snapshot-move-data`, the Velero CSI plugin asks the CSI driver for a
`VolumeSnapshot` of each PVC in scope. Velero then creates a `DataUpload` for
each snapshot. The built-in data mover runs a controller for that resource on
each node, in the node-agent DaemonSet, and the one on the node that holds the
volume picks it up, as the [CSI data movement page][vcsi] says. It starts a
mover pod that mounts a PVC made from the snapshot. The mover runs Kopia and
uploads the data to the bucket. When the upload finishes, Velero deletes the
snapshot and the intermediate pod, PVC and PV. The lab shows each stage: the
`DataUpload` and its bytes in step 6, the `Data Mover: velero-fs` and
`Uploader Type: kopia` lines in the `describe` output, and no snapshot left
behind.

A restore runs the same path in reverse. Velero recreates the objects in its
resource order, and for each volume it creates a `DataDownload` that the node
agent fulfils from the bucket. In the lab, the DataDownload showed
`Completed` with all 101,215,073 bytes done once the restore returned. The
upstream [restore reference][vres] describes the order and the policies.

Velero reads the backups in the bucket through a backup storage location, and
the second cluster's location is `ReadOnly`. Velero syncs the bucket into
cluster objects on a period, one minute by default and 30 seconds in this
lab. A `ReadOnly` location lets the target cluster see and restore backups,
but not create or delete them. Object storage is the source of truth for the
sync, as [How Velero works][hvw] explains.

Two limits matter for the design, both from the
[CSI data movement page][vcsi]:

- Velero uses a static common key for every repository it creates. Anyone who
  can read the bucket can decrypt the data. The `velero-repo-credentials`
  password must not change after the first backup. Treat bucket access as data
  access.
- Deleting a backup does not shrink the storage. The bytes go away only when
  a repository maintenance job runs successfully. The lab deleted no backup,
  so it did not run this.

## Production notes

> **In production:** put the bucket in another account and another region
> from the cluster. Scope the storage key to that one bucket. A key that can
> reach other buckets turns a cluster compromise into a wider data loss.

> **In production:** issue the target cluster its own storage key, one that
> cannot write or delete backups. The `ReadOnly` access mode is enforced by
> Velero alone, so it does not stop a compromised target cluster or its mover
> pods from writing with a writable key. A restore still writes its log and
> results under `restores/` in the bucket, so a read-only key makes restores
> report errors: scope writes to that prefix if your store can, or test the
> key in your drill. The lab reused the writable key on both clusters.

> **In production:** set the backup schedule and its TTL in a schedule
> object, not by hand. The lab backup ran with no TTL flag and its
> `EXPIRES` column read `29d`. Choose the TTL that your recovery point
> objective needs. [08.02](02-backup-and-dr.md) covers the `Schedule`
> resource.

> **In production:** run the drill on a schedule, against the bucket and the
> target cluster you would really use. A drill that only runs once proves
> that once it worked.

> **In production:** keep the node agent running on every node that can hold a
> volume you back up. The built-in data mover's controller runs in the
> node-agent DaemonSet on each node, as the [CSI data movement page][vcsi]
> says, and the lab ran it that way on its one node.

> **In production:** pin Velero and its plugins by digest, and read the
> compatibility matrix before each upgrade. The 1.19 index digest for
> `velero/velero:v1.19.0` is:
>
> ```text
> sha256:da94e0de154f837db0ada37ea0c168428943dab2c872efc10481189925de395f
> ```
>
> The AWS plugin v1.15.0 digest is
> `sha256:cb8fdbefc54e2d99b124f6611bc8cad31a1e546689dfb2a32c9307339c492750`.
> The [compatibility matrix][matrix] lists the Kubernetes versions Velero 1.19
> is expected to work on.

> **In production:** encrypt the bucket at rest with the provider's
> server-side encryption. The repository key is common, so the bucket
> encryption is an outer layer, not a substitute for the bucket policy.

> **In production:** give the Velero namespace the `baseline` Pod Security
> level with `audit` and `warn` still at `restricted`. The data mover pods
> run as root and Velero cannot set a read-only root filesystem on them. That
> is a registered exception: record its reason and an expiry in the exceptions
> registry. The lab did the same in its data mover step. See
> [05.02](../05-security/02-pod-security.md) for the levels.

> **In production:** use `Retain` for the StorageClass and PV classes that
> hold data you cannot rebuild. With `Delete`, removing a PVC also removes the
> volume. With `Retain`, the PV stays, and you rebind it on purpose (see the
> Quick Reference).

> **In production:** cluster-scoped objects and CRDs come back through Git,
> not through the backup. The lab's ClusterRole did not come back, which is
> the reason. Keep the ClusterRoles, CRDs and StorageClasses in the
> repository that builds the cluster.

## Cited, not run

The drill did not run these. Each claim here is cited and not shown.

- **Restoring a node-bound volume onto a node with another name.** The lab's
  volumes are CSI volumes. The
  [file-system backup page](https://velero.io/docs/v1.19/file-system-backup/)
  says hostPath volumes are not supported and local volumes are.
- **In-place restore into an existing claim.** Velero 1.19 adds
  `--existing-volume-data-policy full|incremental`, the one flag that
  overwrites data in an existing bound PVC (the [restore reference][vres]
  says `--existing-resource-policy` alone does not). The [in-place restore
  page][vinplace] says to stop the pods that use the volume first. The lab's
  in-place restore in step 7 recreated the namespace and its claim from
  nothing.
- **The block data mover (`velero-block`) and CSI changed block tracking.**
  The [CSI data movement page][vcsi] says they need block storage and a driver
  with SnapshotMetadataService. The lab's driver is the hostPath sample, and
  the lab set up neither.
- **Migration across providers or regions, with provider snapshots, and the
  backup lifecycle.** The lab used no cloud account and took one backup, so it
  ran no schedule, no TTL expiry and no repository maintenance after a
  backup was deleted. The [migration page][mig] covers provider moves, and
  the Limitations section of the [data movement page][vcsi] covers
  maintenance.
- **pv-migrate strategies other than `mount`, and its bucket backup and
  restore commands.** The lab ran `mount` only. The [CLI reference][pvcli]
  lists `clusterip`, `loadbalancer`, `nodeport` and `local`.
- **The file-system-backup node agent with host paths, in a `privileged`
  namespace.** [08.02](02-backup-and-dr.md) renders it and does not run it,
  and this lab did not run it either. The
  [file-system backup page](https://velero.io/docs/v1.19/file-system-backup/)
  describes the privilege it needs.

## Quick Reference

The Velero values key that keeps the node agent off host paths, and the
pv-migrate chart keys for a mover that runs as the owner of the files. Both
are fragments, so they have no `kind:`:

```yaml
nodeAgent:
  disableHostPath: true
```

```yaml
rsync:
  podSecurityContext:
    runAsNonRoot: true
    runAsUser: <the UID that owns the source files>
    runAsGroup: <its GID>
    fsGroup: <its GID>
    seccompProfile:
      type: RuntimeDefault
  securityContext:
    runAsUser: <the UID that owns the source files>
    runAsGroup: <its GID>
    allowPrivilegeEscalation: false
    capabilities:
      drop: ["ALL"]
```

Take the `runAsUser` value from the files, not from a default. `--non-root`
gives up ownership and timestamp preservation, so this fix suits a volume
with a single owner. For mixed ownership, run the default root mover in a
namespace that allows it, or fix ownership after the copy. The lab did not
test that. The lab's deliberate failure ran the mover with `--non-root`,
which starts it as UID 10000, while the files belonged to UID 999. The fix
was to run the mover as the owner under the same `restricted` settings. The
[pv-migrate CLI reference][pvcli] says `--non-root` fails when the source
holds files the non-root user cannot read.

Back up with the data mover, and wait for it to finish:

```bash
velero backup create b1 --include-namespaces "$NS" --snapshot-move-data --wait
```

Restore from that backup, and wait:

```bash
velero restore create r2 --from-backup b1 --wait
```

Check the upload and download objects in the Velero namespace, and read the
marker before you call the restore done:

```bash
kubectl -n "$VNS" get datauploads,datadownloads
```

The mapping ConfigMap, applied in the Velero namespace before the restore.
Replace the two class names:

```yaml
apiVersion: v1
kind: ConfigMap
metadata:
  name: change-storage-class
  namespace: p08-06-velero
  labels:
    velero.io/plugin-config: ""
    velero.io/change-storage-class: RestoreItemAction
data:
  old-class-name: new-class-name
```

The retain-and-rebind sequence, for a volume you want to keep across a claim
delete:

1. Set the volume's reclaim policy to `Retain` before you delete its claim.
   The [change reclaim policy task][kreclaim] shows the change.
2. Delete the claim. The volume moves to `Released`, and no other claim can
   bind it.
3. Clear `claimRef` on the volume, and set the new class. It becomes
   `Available`.
4. Create the new claim with `volumeName` set to the volume's name, so it
   binds to that volume only. The [persistent volumes concept][pv-docs]
   describes both fields.

Checklist before you call a restore drill done:

- Label every namespace first. Give the Velero namespace and the workload
  namespace their Pod Security labels before anything runs in them.
- Write a marker row before the backup, and read it back after the restore.
  A restore with no marker check proves nothing about the data.
- Set the backup location on the target cluster to `ReadOnly`, so Velero
  will not create or delete backups, and give the target a key that cannot
  write or delete backups, tested in your drill (restores write their logs
  under `restores/`).
- Time the drill with a clock that starts at the declaration and stops at
  the marker check.
- State the target before the drill, and print `within` or `over` from the
  script.
- After the restore, list the RoleBindings whose `roleRef` does not resolve.
  The lab checked one binding by hand in step 9 and ran no listing command.

## Test your understanding

Answer each question before you open its answer. The answers point back to
the steps of this chapter that hold the evidence. Step numbers are the
chapter's own.

**1. Why does `p08-06-velero` run at `baseline` and not `restricted`?**

<details markdown="1">
<summary>Show answer</summary>

The data mover has to run as root. Velero's documentation says the data
mover pods need to run as root and that `readOnlyRootFilesystem` is not
allowed on them [vcsi]. Under `restricted` the node agent is refused: its
`FailedCreate` event in step 4 names `runAsNonRoot` and `runAsUser=0`. So the
namespace enforces `baseline`, while `audit` and `warn` stay at `restricted`.
Those labels record and warn about every Pod that would fail `restricted`, so
the gap stays visible.

What keeps it from `privileged`: `baseline` still refuses privileged
containers, host namespaces and `hostPath` volumes. The node agent mounts
only the `cloud-credentials` and `scratch` volumes (step 4). The namespace
is still an exception to `restricted`, so it needs a registry entry with a
reason and an expiry. See [05.09][c509] for how a platform team runs the
registry.

</details>

**2. Velero encrypts the backup. Why can anyone who reads the bucket
still read the data?**

<details markdown="1">
<summary>Show answer</summary>

Velero uses a static common encryption key for every repository it creates.
Anyone who can read the bucket can decrypt the data [vcsi]. The key is
shared and fixed, so Velero's encryption is no barrier to a bucket reader.

The control has to sit around the bucket. Limit read access to the Velero
identity and to the people who run restores. Give each bucket its own key,
so one leaked key does not open every backup. Bucket-side encryption protects
stored media, but it does not stop a reader with bucket permissions, because
the provider decrypts the object for that reader. Do not change the
`velero-repo-credentials` password after the first backup, as [vcsi] says.

</details>

**3. The drill reports `restore RTO: 32 seconds against a target of
300`. Name three things that figure leaves out.**

<details markdown="1">
<summary>Show answer</summary>

Step 7 times one thing: the restore of one namespace, in a cluster that
stayed up, from a backup already in the bucket. It leaves out:

1. The rebuild of the cluster. Step 8 times a rebuild from nothing, with a
   new cluster, the Velero install and the StorageClass mapping. That took
   175 seconds against a target of 1,200.
2. Detection and decision time. The clock starts when the restore runs, not
   when the loss happened or was noticed.
3. The size of the data. The drill moved one volume of 101,215,073 bytes. A
   larger volume, or many of them, takes longer.

The figure also says nothing about data loss. It measures recovery time. How
much was written after the backup is the recovery point, a separate number.

</details>

**4. After the rebuild the RoleBinding `reader` exists and its ClusterRole
`p08-06-reader` is NotFound. What does the binding grant now, and what is
the risk later?**

<details markdown="1">
<summary>Show answer</summary>

Nothing. The binding restores with the namespace, but the ClusterRole is
cluster-scoped and is not part of a namespace backup. The RBAC documentation
says a RoleBinding can reference a ClusterRole by name [rbac]. A reference
that resolves to nothing gives the authorizer no rules, so the subjects get
no permissions from it.

The risk comes later. The binding names the role only by its string. If
someone creates a ClusterRole called `p08-06-reader` in the rebuilt cluster,
from any source, the binding starts granting whatever that role allows to
its subjects. The binding does not change, so nothing on it shows the new
grant. After each rebuild, list the bindings whose `roleRef` does not
resolve, and review any ClusterRole before it takes a name an old binding
uses.

</details>

**5. Why is the second cluster's backup location `ReadOnly`?**

<details markdown="1">
<summary>Show answer</summary>

The second cluster only restores. Step 8 shows its location with the access
mode `ReadOnly`. The source cluster's location is `ReadWrite` (step 4). A
read-only location disables backup creation and deletion [hvw]. So the
second cluster cannot write to, or delete from, the bucket it shares with the
source. The migration page recommends the same setting,
`--access-mode=ReadOnly` [mig].

</details>

**6. When do you rebind a claim by hand, and when do you use pv-migrate?
What does each leave behind?**

<details markdown="1">
<summary>Show answer</summary>

Rebind when the data can stay on the same volume and only the claim or class
changes. Step 10 does this with `Retain`, a deleted claim, a cleared
`claimRef`, and a new claim that names the volume. It leaves behind a
StatefulSet template that still names the old class. In step 10 the template
named `p08-06-fast` while the claim had moved to `p08-06-archive`, so a new
replica gets a claim from the old class until someone fixes the template.

Use pv-migrate when the data has to land on a different volume, or when you
want a copy you can check before the old volume goes. Scale the workload to
zero first, because pv-migrate does not quiesce a database [pvsec]. It leaves
a second copy: after step 11, `data-postgres-0` and `data-copy` were both
`Bound`. The cleanup removed the mover releases, not the claims. Until someone
deletes the old claim, the data exists twice, and so does the exposure: both
volumes hold the same database files.

</details>

**7. pv-migrate with `--non-root` failed with `Permission denied (13)`. Why,
and what is the least change that fixes it without root?**

<details markdown="1">
<summary>Show answer</summary>

The source files belong to UID 999. With `--non-root`, pv-migrate starts the
mover as UID 10000. Step 11 shows the failed pod with `runAsUser` and
`fsGroup` at 10000. The rsync log has `opendir "/source/pgdata" failed:
Permission denied (13)`, and the migration exited with code 23. The pv-migrate
documentation says `--non-root` fails when the source holds files the non-root
user cannot read [pvcli].

The least change keeps every restricted field the failing pod already had,
which step 11 also shows: `runAsNonRoot`, dropped capabilities, no privilege
escalation and the `RuntimeDefault` seccomp profile. Only the UID changes.
Run the mover as UID 999, the owner of the files. The fix in step 11 does this
under `restricted`, and the copy finishes in 5 seconds with 96.5MiB
transferred.
The chart values `rsync.podSecurityContext` and `rsync.securityContext`
are where that setting goes [pvvalues]. The fix has a cost: `--non-root`
skips ownership and timestamp preservation [pvcli], so it suits a volume
with one owner.

</details>

## Further reading

- Rosso et al., _Production Kubernetes_, ch.4 (Container Storage) and ch.2
  (Deployment Models). Chapter [02](02-backup-and-dr.md) cites both for the
  backup and restore posture of PersistentVolumes and for cluster recovery.
- Lukša, _Kubernetes in Action_ 2e, ch.8 (PersistentVolumes), on why
  volume data is a separate backup from etcd. Also cited in
  [02](02-backup-and-dr.md).
- Velero v1.19 documentation: the data movement page [vcsi], the migration
  page [mig] and the restore reference [vres].
- pv-migrate v3.9.0 documentation: the security model [pvsec] and the CLI
  reference [pvcli].
- The csi-driver-host-path v1.19.0 deploy tree [hostpath]. Its plugin runs
  privileged and mounts host paths, so its namespace needs the `privileged`
  level.
- Kubernetes documentation: Persistent Volumes [kpv] and Volume Snapshots
  [kvs].

[c509]: ../05-security/09-running-security-on-a-platform-team.md
[pvcli]: https://github.com/utkuozdemir/pv-migrate/blob/v3.9.0/docs/cli-reference.md
[pvvalues]: https://github.com/utkuozdemir/pv-migrate/blob/v3.9.0/internal/helm/pv-migrate/values.yaml
[hostpath]: https://github.com/kubernetes-csi/csi-driver-host-path/tree/v1.19.0/deploy
[kpv]: https://kubernetes.io/docs/concepts/storage/persistent-volumes/
[kvs]: https://kubernetes.io/docs/concepts/storage/volume-snapshots/

