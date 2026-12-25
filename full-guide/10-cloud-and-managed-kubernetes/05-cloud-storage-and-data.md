# 05: Cloud storage and data

> What [Part 03 ch.04](../03-config-and-storage/04-persistent-storage.md)'s
> PV/PVC/StorageClass/CSI machinery becomes on a real cloud: the **cloud CSI
> drivers** (EBS / GCE PD / Azure Disk = **block, RWO**; EFS / Filestore /
> Azure Files = **file, RWX**), **installing the CSI driver** (managed add-on /
> pinned Helm), **StorageClass `parameters`** (type/IOPS/throughput/
> encryption), why **`volumeBindingMode: WaitForFirstConsumer`** is mandatory
> for **zonal** disks, **online expansion**, **VolumeSnapshot on cloud**, the
> **cross-AZ / regional reality** (a zonal disk *pins* a Pod's AZ: the
> consequence for the Bookstore Postgres StatefulSet), and how this ties to
> the [Part 08 ch.02](../08-day-2-operations/02-backup-and-dr.md) backup story,
> applied by running the Bookstore Postgres on a cloud StorageClass with a
> cloud snapshot, **without editing** the canonical
> [`20-postgres-statefulset.yaml`](../examples/bookstore/raw-manifests/20-postgres-statefulset.yaml).

**Estimated time:** ~65 min read · ~120 min hands-on

**Prerequisites:** [Part 03 ch.04](../03-config-and-storage/04-persistent-storage.md): PV/PVC/StorageClass/CSI baseline this chapter specialises to cloud · [Part 08 ch.02](../08-day-2-operations/02-backup-and-dr.md): backup story this chapter's snapshots plug into

**You'll know after this:**

- choose between EBS/GCE-PD/Azure-Disk vs EFS/Filestore/Azure-Files for RWO/RWX
  workloads
- configure StorageClass parameters (type, IOPS, throughput, encryption) per
  workload
- justify `volumeBindingMode: WaitForFirstConsumer` for zonal disks
- take a VolumeSnapshot of a cloud-backed PVC and restore from it
- plan the AZ-pinning consequences of zonal disks for a stateful workload
- encrypt a storage class with a customer-managed key and keep snapshots under
  the same key and owner
- size a connection pool against `max_connections`, rotate a database credential
  under running Pods, and verify a database's TLS certificate with `verify-full`

<!-- tags: cloud, storage, stateful, ebs-csi, eks, day-2 -->

## Why this exists

[Part 03 ch.04](../03-config-and-storage/04-persistent-storage.md) taught the
entire storage model (PVC↔PV binding, StorageClass dynamic provisioning, CSI
architecture, `WaitForFirstConsumer`, reclaim policy, expansion,
VolumeSnapshot), but ran it on kind's `rancher.io/local-path`, which it was
careful to flag is a **legacy node-local provisioner, not a CSI driver, not
HA, never for prod data**. It also warned, in a production note: *"block PVs
(EBS/PD/Azure Disk) are zonal and ReadWriteOnce; a zonal disk pins its Pod to
one AZ"*. This chapter is where that note becomes the operational reality for
the Bookstore Postgres.

The failure modes that make this its own cloud chapter:

1. **The zonal-disk AZ pin.** An EBS/PD/Azure-Disk volume lives in **one
   Availability Zone**. The PVC binds a PV in zone-a; from then on
   **`postgres-0` can only ever schedule in zone-a**. If zone-a fails, the Pod
   cannot reschedule elsewhere; the disk (and its data) is stuck in the dead
   zone. A multi-AZ control plane ([ch.01](01-managed-kubernetes-model.md))
   and AZ-spread nodes ([ch.02](02-provisioning-and-iac.md)) do **not** save a
   single-replica StatefulSet on a zonal disk. This is the single most
   important cloud-storage fact for the Bookstore.
2. **Wrong binding mode = stranded volume.** `Immediate` binding provisions
   the zonal disk *before* the scheduler picks a node, so the disk can land in
   a zone with no schedulable node: deadlock, or every future Pod force-pinned
   to that zone. [Part 03 ch.04](../03-config-and-storage/04-persistent-storage.md)
   introduced `WaitForFirstConsumer`; on cloud it is **not optional**.
3. **A snapshot of corruption is durable corruption.** [Part 08
   ch.02](../08-day-2-operations/02-backup-and-dr.md) already drew this line:
   a CSI VolumeSnapshot is crash-consistent and protects against *losing the
   disk*, not against a `DROP TABLE`. Cloud snapshots are real and easy, and
   exactly as insufficient alone as the Part 08 ch.02 chapter said.

This chapter maps Part 03 ch.04's machinery onto real cloud CSI drivers,
makes the zonal-disk consequence concrete for the Bookstore Postgres, and
hands the backup half back to [Part 08 ch.02](../08-day-2-operations/02-backup-and-dr.md).
The reference is *Production Kubernetes* (Container Storage).

> **Some steps ran on a cloud.** Cloud CSI drivers, disks and
> snapshots act on provider APIs, and kind's `local-path` has no zones, no
> snapshots and no CSI ([Part 03 ch.04](../03-config-and-storage/04-persistent-storage.md)
> said so). Each cloud behaviour here is cited to its provider's
> documentation, checked 2026-10-31 (or the later date beside a citation),
> and is **cited, not run**, unless its step is marked **Run on GKE
> 1.37.1-gke.1552000 (2026-11-04)**. The Kubernetes parts ran on a kind
> cluster: the StatefulSet and StorageClass dry-runs, and the snapshot RBAC
> check. That captured output came from a lab cluster with a different name,
> in a lab namespace where this chapter prints `bookstore`. The transcript
> records both substitutions. A marked GKE run that touched a namespace used
> a lab namespace in place of `bookstore`, as that step says.
>
> **Lab steps 6a to 6p ran on a stand-in database.** They are labels in the
> script and the transcript, and they match Hands-on sections 7 to 11. They do
> not continue this chapter's numbered steps, so the text says "lab step" when
> it means one of them. The client-side work ran on a GitHub-hosted runner, on
> a one-node kind cluster that the script made and deleted. The database was
> PostgreSQL 16.16 under CloudNativePG 1.31.0, standing in for a managed
> server, so no provider behaviour ran here. Each provider claim is cited from
> a page checked 2026-12-21 and is **cited, not run**. Lab step 6o used a
> stand-in container, not the Cloud SQL Auth Proxy. The run used about 1 GiB of
> node memory. The transcript holds the fourth recording. The first was of an
> earlier version of the script: it had no step that killed the primary, no
> sidecar step and only some of the pooled-path TLS checks, and its
> `sslmode=prefer` row with the wrong CA came back empty, because the query
> joined a NULL column. The query now keeps the row, and the transcript shows
> that the connection fell back to plaintext. The script is
> [`10-05-db.sh`][lab-script], and the [transcript][lab-transcript] holds its
> recording after the earlier steps.

## Mental model

**Cloud storage is Part 03 ch.04's exact model with the provisioner swapped
for a real cloud CSI driver, and one new, dominating constraint: a block disk
is *zonal*, so the PVC's binding mode and the Pod's topology decide whether the
data survives an AZ failure.**

- **Two storage shapes, the [Part 03 ch.04](../03-config-and-storage/04-persistent-storage.md)
  access-mode matrix made cloud-concrete.** **Block** (EBS / GCE PD / Azure
  Disk) is **`ReadWriteOnce`** and **zonal**; one node mounts it r/w, it
  lives in one AZ. This is what databases use (Bookstore Postgres). **File**
  (EFS / Filestore / Azure Files) is **`ReadWriteMany`**. Many nodes and Pods
  mount it, and it is a network filesystem (slower, different consistency; for
  shared assets, not a Postgres data dir). Its failure domain depends on the
  tier: Filestore's Basic and Zonal tiers are zonal, and its Regional and
  Enterprise tiers are regional ([Filestore service tiers][fs-tiers],
  checked 2026-11-04).
- **The StorageClass names a cloud CSI driver + cloud `parameters`.** Same
  object as [Part 03 ch.04](../03-config-and-storage/04-persistent-storage.md);
  `provisioner` is now `ebs.csi.aws.com` / `pd.csi.storage.gke.io` /
  `disk.csi.azure.com`, and `parameters` are cloud knobs: disk **type**
  (gp3/io2, pd-ssd, Premium_LRS), **IOPS/throughput**,
  **`encrypted: "true"`**. `volumeBindingMode`, `reclaimPolicy`,
  `allowVolumeExpansion` mean exactly what Part 03 ch.04 taught.
- **`WaitForFirstConsumer` is mandatory for block, not advice.** Because the
  disk is zonal, the volume **must be created in the zone the Pod scheduled
  into**, so binding/provisioning must wait until a Pod using the PVC is
  scheduled. `Immediate` strands the disk in a possibly-wrong zone. Read the
  binding mode of the class your provider installs with
  `kubectl get storageclass` before you rely on it.
- **A zonal disk *pins* its Pod's AZ: forever, for that PVC.** Once
  `data-postgres-0` binds a PV in zone-a, the StatefulSet can only ever place
  `postgres-0` in zone-a (the scheduler must put the Pod where its disk is).
  AZ-a failure → `postgres-0` is `Pending` until the AZ returns **or** you
  restore the data to a new disk in another AZ ([Part 08
  ch.02](../08-day-2-operations/02-backup-and-dr.md)). HA for the data tier
  therefore needs **replication** (a multi-replica DB / an operator / a
  managed DB), not just a snapshot.
- **VolumeSnapshot is real on cloud, and still not a backup by itself.**
  Cloud CSI drivers support `VolumeSnapshot`/`VolumeSnapshotClass` (the [Part
  03 ch.04](../03-config-and-storage/04-persistent-storage.md) /
  [`18-postgres-snapshot.yaml`](../examples/bookstore/raw-manifests/18-postgres-snapshot.yaml)
  CRDs). A snapshot is crash-consistent, protects against disk loss, and is
  the input to PVC restore/clone, but it faithfully preserves a `DROP TABLE`
  too. Layer logical/PITR backups on top ([Part 08
  ch.02](../08-day-2-operations/02-backup-and-dr.md)).

The trap to hold onto: **the Bookstore Postgres StatefulSet does not change:
only the StorageClass it (implicitly) uses does, and the AZ-pin is a property
of the *disk*, not the manifest.** Confusing "I have a cloud snapshot" with "my
DB is highly available across AZs" is the cloud-storage incident.

## Threats and controls

| Threat | Control taught here | Deeper |
|---|---|---|
| Volume data readable under a provider default key that the workload owner does not choose | Encrypted StorageClass with a customer-managed key: `kmsKeyId` (EBS), `disk-encryption-kms-key` (GKE), `diskEncryptionSetID` (AKS) | Key choice and KMS policy: [05.04](../05-security/04-secrets-and-cluster-hardening.md). Who may use the key: [10.03](03-cloud-identity.md) |
| A snapshot copied or shared outside the owner, carrying the whole data set | The snapshot keeps the volume's key, is shared with named accounts only, and is never public (AWS refuses public sharing of encrypted snapshots) | Account sharing: [10.03](03-cloud-identity.md). Snapshot runbook: [08.02](../08-day-2-operations/02-backup-and-dr.md) |
| A `VolumeSnapshotContent` that names a storage snapshot the namespace does not own | Pre-provisioned `VolumeSnapshotContent` is an administrator's object; the snapshot Role in step 6 grants no access to it | Cluster RBAC: [05.01](../05-security/01-authn-authz-rbac.md) |
| An RWX file share mounted by Pods that should not reach it | Pick the tier on purpose, and scope the share with the provider's own controls (How it works): mount-target security groups and access points, export rules, or network rules and a private endpoint | Pod NetworkPolicy does not govern node-side mounts ([02.06](../02-networking/06-network-policies.md)). Private endpoints: [10.04](04-cloud-networking-and-load-balancing.md) |
| A static key for the bucket that backups or exports write to | Federated identity: the Pod's ServiceAccount assumes a role, and no key sits in a Secret | [10.03](03-cloud-identity.md). The backup bucket: [08.02](../08-day-2-operations/02-backup-and-dr.md) |

Reviewing who used the key or the snapshot afterwards is audit logging
([05.08](../05-security/08-audit-detection-and-incident-response.md), not
written yet) and the provider's own logs
(CloudTrail, below).

## Diagrams

### Diagram A: PVC → cloud CSI → cloud volume (+ snapshot, + AZ pin) (Mermaid)

The [Part 03 ch.04](../03-config-and-storage/04-persistent-storage.md)
provisioning flow with a real cloud driver, and the AZ pin that constrains
the Pod forever.

```mermaid
flowchart TB
    pvc["PVC data-postgres-0<br/>(from 20-'s volumeClaimTemplate;<br/>RWO, status: Pending)"]
    sc["StorageClass (cloud)<br/>provisioner ebs.csi.aws.com<br/>params: type=gp3, encrypted=true<br/>volumeBindingMode: WaitForFirstConsumer"]
    sched["scheduler places postgres-0<br/>on a node in zone-a<br/>(topology now known)"]
    csi["cloud CSI controller<br/>CreateVolume in ZONE-A"]
    pv["PV bound — an EBS/PD/AzDisk<br/>volume IN ZONE-A only<br/>status: Bound"]
    pod["postgres-0 mounts it<br/>(attach + node mount)"]
    snap[("VolumeSnapshot<br/>crash-consistent point copy<br/>-> restore = a NEW PVC")]
    azfail{"zone-a fails?"}
    pinned["postgres-0 STUCK Pending:<br/>the zonal disk is in the dead AZ;<br/>cannot reschedule elsewhere"]
    restore["recover = RESTORE the data to a<br/>NEW disk in another AZ<br/>(Velero/snapshot — Part 08 ch.02)"]

    pvc --> sc --> sched --> csi --> pv --> pod
    pod -. "VolumeSnapshot (Part 08 ch.02)" .-> snap
    pod --> azfail
    azfail -- "yes (single-replica StatefulSet)" --> pinned --> restore
    note["A zonal disk PINS the Pod's AZ. Multi-AZ control plane + AZ-spread<br/>nodes do NOT save a single-replica DB on a zonal disk — HA needs<br/>replication (operator / managed DB), snapshots bound RPO only."]
    pinned -.-> note
```

### Diagram B: block vs file / RWX / zonal vs regional matrix (ASCII)

```
 CLOUD STORAGE SHAPES — pick by access mode AND failure domain ─────────────

  shape   AWS        GCP          Azure        access  domain   Bookstore use
  ─────────────────────────────────────────────────────────────────────────
  BLOCK   EBS        GCE PD       Azure Disk   RWO     ZONAL    postgres data
   (disk)  (gp3/io2)  (pd-ssd)     (Premium)    (1 node  (pins   (20-'s PVC) —
           ebs.csi.   pd.csi.      disk.csi.    r/w)     Pod AZ)  THE default
           aws.com    storage.     azure.com
                      gke.io
  FILE    EFS        Filestore    Azure Files  RWX     BY TIER  shared assets
   (NFS)   efs.csi.   filestore.   file.csi.    (many    (see     (book-cover
           aws.com    csi.storage  azure.com    nodes    pin)     uploads) —
                      .gke.io                    r/w)             NOT a DB dir
  ─────────────────────────────────────────────────────────────────────────
  RULE (from Part 03 ch.04, cloud-concrete):
   • RWX on a BLOCK disk -> PVC stays Pending (block is RWO-only). Need FILE.
   • FILE is zonal or regional BY TIER (Filestore Basic and Zonal are
     zonal; Regional and Enterprise are regional). Check the tier before
     assuming there is no AZ pin.
   • BLOCK is ZONAL -> volumeBindingMode: WaitForFirstConsumer is MANDATORY
     (else the disk strands in the wrong zone / deadlocks).
   • A zonal disk PINS its Pod's AZ -> single-replica DB is NOT AZ-HA.
     AZ-HA for data = replication (operator/managed DB) + snapshots for RPO.
   • reclaimPolicy: Retain for the DB disk (a deleted PVC must NOT destroy it).
   • allowVolumeExpansion: true + the CSI driver does ONLINE resize -> grow,
     never migrate (most cloud block CSI: online; Part 03 ch.04).
```

## Hands-on with the Bookstore

**Assumed working directory: the guide repo root (`full-guide/`).** This
chapter **does not edit**
[`20-postgres-statefulset.yaml`](../examples/bookstore/raw-manifests/20-postgres-statefulset.yaml)
or [`17-storageclass.yaml`](../examples/bookstore/raw-manifests/17-storageclass.yaml)
or [`18-postgres-snapshot.yaml`](../examples/bookstore/raw-manifests/18-postgres-snapshot.yaml).
It adds a cloud StorageClass, shown as an **illustrative overlay** and
dry-run on kind (StorageClass is built-in, so the dry-run needs no cloud), and
a snapshot RBAC set that **runs on any cluster**. The dry-run proving the
StatefulSet is unchanged runs on kind too.

### 1. Install the cloud CSI driver (managed add-on / pinned Helm)

A cloud CSI driver is the on-cluster component that talks the cloud disk API.
Install it as a **managed add-on** (preferred, provider-lifecycled) or
**pinned Helm** (the guide's rule: never
`releases/latest/download/<PINNED-FILE>.yaml`):

```sh
# AWS — EBS CSI as a managed EKS add-on (preferred). It needs IRSA (ch.03) so
# the driver can call EC2 EBS APIs with NO static key:
# Set CLUSTER_NAME to the name of your cluster first.
eksctl create iamserviceaccount --cluster $CLUSTER_NAME \
  --namespace kube-system --name ebs-csi-controller-sa \
  --attach-policy-arn arn:aws:iam::aws:policy/service-role/AmazonEBSCSIDriverPolicy \
  --role-only --role-name eks-ebs-csi
eksctl create addon --cluster $CLUSTER_NAME --name aws-ebs-csi-driver \
  --service-account-role-arn arn:aws:iam::123456789012:role/eks-ebs-csi
# (pinned-Helm alternative: helm install aws-ebs-csi-driver
#  aws-ebs-csi-driver/aws-ebs-csi-driver -n kube-system --version <PIN>)

# GKE and AKS manage their own CSI drivers. Check which ones your cluster runs;
#   the provider's CSI docs list the add-on names and their defaults.
kubectl get csidrivers          # ebs.csi.aws.com / pd.csi.storage.gke.io / disk.csi.azure.com
```

**Run on GKE 1.37.1-gke.1552000 (2026-11-04)**: `kubectl get csidrivers`
listed `pd.csi.storage.gke.io`, `filestore.csi.storage.gke.io` and
`podcertificate.gke.io`. A read-only `gcloud` describe showed
`gcePersistentDiskCsiDriverConfig` enabled.

The EBS add-on installs into `kube-system`, the namespace the cluster's own
components use. This guide sets no Pod Security label on `kube-system`, so the
driver is admitted there at whatever level the cluster gives that namespace.
The node plugin needs `privileged`, because it formats and mounts block devices
on the host. The chart default for that container is `privileged: true`
(`node.containerSecurityContext` in the aws-ebs-csi-driver chart 2.67.2, read
with `helm show values` on 2026-10-31). The managed add-on keeps its own
defaults, and the pinned-Helm alternative keeps the chart's. This chapter sets
no security values on either. No registry exception is recorded for this
namespace, because the registry lists only namespaces this guide labels above
`restricted`. Labelling `kube-system` `restricted` would stop the node plugin,
so keep it unlabelled.

### 2. A cloud StorageClass for Postgres (the [Part 03 ch.04](../03-config-and-storage/04-persistent-storage.md) object, cloud `parameters`)

A `StorageClass` is **built-in Kubernetes** (no CRD; it dry-runs cleanly
everywhere, unlike the CSI driver behind it). This is the cloud analogue of
the Bookstore's opt-in
[`17-storageclass.yaml`](../examples/bookstore/raw-manifests/17-storageclass.yaml),
shown as an *illustrative overlay*: the canonical file is **not edited**:

```yaml
# illustrative cloud StorageClass for the Bookstore Postgres (AWS shown;
# GKE and AKS differ in provisioner+parameters; GKE is shown below. NOT
# applied to the canonical tree: a prod overlay/Helm value sets
# storageClassName on the StatefulSet.
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  name: bookstore-cloud
  labels: { app.kubernetes.io/part-of: bookstore }
provisioner: ebs.csi.aws.com               # the CLOUD CSI driver (was rancher.io/local-path)
parameters:
  type: gp3                                # disk type (io2 for high-IOPS DBs)
  iops: "3000"                             # provisioned IOPS (cloud knob)
  throughput: "125"                        # MiB/s (cloud knob)
  encrypted: "true"                        # encrypt the volume at rest
  kmsKeyId: "arn:aws:kms:us-east-1:123456789012:key/your-key-id"  # customer-managed key
volumeBindingMode: WaitForFirstConsumer    # MANDATORY for zonal disks (Part 03 ch.04)
reclaimPolicy: Retain                      # a deleted PVC must NOT destroy DB data
allowVolumeExpansion: true                 # grow, don't migrate (check the driver's online resize)
```

Two fields carry the security decision. `encrypted: "true"` turns on encryption
at rest for every volume the class creates. `kmsKeyId` names the
customer-managed key that does the encrypting. Without it, AWS uses the
Region's default key for the volume ([EBS CSI driver parameters](https://github.com/kubernetes-sigs/aws-ebs-csi-driver/blob/master/docs/parameters.md),
checked 2026-10-31), so the workload has no key of its own. Replace the
placeholder with your key's ARN. The IAM role that the driver assumes needs
permission to use the key. Grant it on the role from step 1, and let
[ch.03](03-cloud-identity.md) cover the role's trust.

The other clouds take their key in the class as well. On GKE, the Persistent
Disk CSI driver reads `disk-encryption-kms-key` on a `pd.csi.storage.gke.io`
class, set to the key's full resource name
(`projects/.../locations/.../keyRings/.../cryptoKeys/...`)
([GKE customer-managed encryption keys](https://docs.cloud.google.com/kubernetes-engine/docs/how-to/using-cmek),
checked 2026-11-04). The Compute Engine service agent needs
`roles/cloudkms.cryptoKeyEncrypterDecrypter` on the key. The key ring location
must match the cluster location (a zonal cluster can use a key in its
region), and `global` is not supported. On AKS, the Azure Disk CSI driver reads
`diskEncryptionSetID` on a `disk.csi.azure.com` class. AKS documents that the
disk encryption set on the class applies only to new PVCs, so existing
volumes need a detach and a separate Azure Disks update first
([AKS customer-managed keys](https://learn.microsoft.com/en-us/azure/aks/azure-disk-customer-managed-keys),
checked 2026-10-31).

The GKE class keeps the binding mode, reclaim policy and expansion settings,
and swaps in the Persistent Disk driver and its parameters. Its name matches
the AWS class, so the one-line change below applies to it too. GKE does not
use the AWS parameter names `encrypted`, `kmsKeyId`, `iops` and `throughput`
in a StorageClass, so the class leaves them out. For Hyperdisk, Google lists
`iops` and `throughput` under a VolumeAttributesClass instead
([GKE Persistent Disk CSI driver][gke-pd-csi], checked 2026-11-04):

```yaml
# illustrative GKE variant (Persistent Disk CSI driver). NOT applied to the
# canonical tree. P, L, R and K are placeholders for the project, the key
# location, the key ring and the key.
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  name: bookstore-cloud
  labels: { app.kubernetes.io/part-of: bookstore }
provisioner: pd.csi.storage.gke.io         # the GKE CSI driver
parameters:
  type: pd-balanced                        # or pd-ssd
  disk-encryption-kms-key: "projects/P/locations/L/keyRings/R/cryptoKeys/K"
volumeBindingMode: WaitForFirstConsumer    # MANDATORY for zonal disks
reclaimPolicy: Retain                      # keep the disk on PVC delete
allowVolumeExpansion: true                 # grow, don't migrate
```

The Bookstore Postgres uses it with **one line**: the StatefulSet's
`volumeClaimTemplates` gains `storageClassName: bookstore-cloud` (today it
omits it and binds the default class; [Part 03
ch.04](../03-config-and-storage/04-persistent-storage.md)). That one line is a
**prod overlay/Helm value**, *not* an edit to
[`20-postgres-statefulset.yaml`](../examples/bookstore/raw-manifests/20-postgres-statefulset.yaml):

```yaml
# illustrative overlay patch — the ONLY change to run Postgres on cloud disk:
# spec.volumeClaimTemplates[0].spec.storageClassName: bookstore-cloud
# Everything else in 20- (the restricted securityContext, the headless Service,
# probes, the PVC size) is BYTE-IDENTICAL on cloud. The app does not change.
```

**Run on GKE 1.37.1-gke.1552000 (2026-11-04)**: a PVC with no
`storageClassName` took `standard-rwo` and stayed Pending with no Pod, which
is what `WaitForFirstConsumer` does. The `standard` class is Immediate and
was not the default. `kubectl get sc` showed no default marker, so check
your own cluster the same way: create a test PVC with no `storageClassName`
and see which class it takes. Google's Persistent Disk CSI page gives
different defaults for Autopilot and Standard clusters
([GKE Persistent Disk CSI driver][gke-pd-csi], checked 2026-11-04).

### 3. The zonal-disk reality for the Bookstore Postgres (the consequence)

This is the chapter's core operational point, made concrete:

```sh
# On the cloud cluster, after postgres-0 binds its PV:
kubectl get pv -o custom-columns=\
'NAME:.metadata.name,ZONE:.spec.nodeAffinity.required.nodeSelectorTerms[*].matchExpressions[*].values,CLAIM:.spec.claimRef.name'
#   the PV carries nodeAffinity PINNING it to ONE zone (e.g. us-east-1a).
kubectl get pod postgres-0 -n bookstore -o jsonpath='{.spec.nodeName}{"\n"}'
# <THAT-NODE> is the node name that the line above prints.
kubectl get node <THAT-NODE> -L topology.kubernetes.io/zone   # = the PV's zone
# CONSEQUENCE: postgres-0 can ONLY ever schedule in that zone. Simulate AZ
# loss: cordon every node in that zone, then delete postgres-0. Cordon only
# marks a node unschedulable and leaves its running Pods in place, so the
# delete is what moves the Pod. The replacement goes Pending: the zonal disk is
# in the (now unreachable) AZ, and it CANNOT reschedule elsewhere.
# Recovery is NOT "reschedule" — it is RESTORE the data to a new disk in
# another AZ (Velero/snapshot — Part 08 ch.02). A single-replica StatefulSet
# on a zonal disk is durable, NOT AZ-highly-available.
```

**Run on GKE 1.37.1-gke.1552000 (2026-11-04)**: the PV zone query ran as
written and listed `asia-south1-a` for `data-postgres-0`. With the namespace
changed, the Pod's node carries the same zone label.

The drill needs nodes in at least two zones, so use a multi-zone node pool.
On a cluster whose nodes all sit in one zone, as the GKE lab cluster's did,
every node is in the PV's zone. Cordoning them all then cordons the whole
cluster, and the drill cannot show the pin.

The Bookstore's existing `topologySpreadConstraints`/`podAntiAffinity` on the
*stateless* tiers ([Part 04 ch.02](../04-scheduling/02-affinity-taints-topology.md))
spread them across AZs and they reschedule freely. The **data tier cannot**,
which is exactly why [Part 03 ch.05](../03-config-and-storage/05-stateful-data-patterns.md)
and [Part 08 ch.02](../08-day-2-operations/02-backup-and-dr.md) push toward an
**operator (CloudNativePG) or a managed DB** for production data: those
replicate across AZs so a zone loss is a failover, not a restore.

### 4. A cloud VolumeSnapshot of the Postgres disk (ties to [Part 08 ch.02](../08-day-2-operations/02-backup-and-dr.md))

[`18-postgres-snapshot.yaml`](../examples/bookstore/raw-manifests/18-postgres-snapshot.yaml)
already exists ([Part 03 ch.04](../03-config-and-storage/04-persistent-storage.md))
with a placeholder `driver:` and the documented CRD-intrinsic note. On a
cloud cluster you set its `VolumeSnapshotClass` `driver:` to the cloud CSI
driver and install the snapshot CRDs/controller, **without editing the
canonical file** (it already documents this exact substitution):

```sh
# Snapshot CRDs + controller via the documented path (pinned, not latest/):
#   the external-snapshotter (Part 03 ch.04 / 18-'s header names it)
# Then 18-'s VolumeSnapshotClass driver -> ebs.csi.aws.com (overlay/value),
# or pd.csi.storage.gke.io on GKE; the name must match kubectl get csidriver.
# A server dry-run accepted the placeholder driver (checked 2026-11-04), so it
# does not check the name. Then snapshot data-postgres-0:
kubectl apply -f examples/bookstore/raw-manifests/18-postgres-snapshot.yaml   # on a snapshot-capable cloud cluster
kubectl get volumesnapshot postgres-snap-0 -n bookstore \
  -o jsonpath='{.status.readyToUse}{"\n"}'    # true once the cloud snapshot completes
# RESTORE = a NEW PVC with dataSource: that snapshot, then point a fresh
# postgres at it (the Part 03 ch.05 / Part 08 ch.02 drill). On cloud the
# restored disk can be created in ANOTHER AZ — which is how a snapshot
# participates in AZ recovery (the restore in step 3).
```

**Run on GKE 1.37.1-gke.1552000 (2026-11-04)**: the three snapshot CRDs were
already present, labelled as managed add-on resources, and the
snapshot-controller component annotation read version 1.37.5. The install
above was not needed there. On any cluster, first check that the CRDs exist
with `kubectl get crd volumesnapshots.snapshot.storage.k8s.io`.

> **Lineage / honest scope.** The Postgres StatefulSet
> ([`20-postgres-statefulset.yaml`](../examples/bookstore/raw-manifests/20-postgres-statefulset.yaml),
> [Part 01 ch.05](../01-core-workloads/05-statefulsets.md)) is **unchanged**;
> only its `storageClassName` (a one-line overlay) differs on cloud. The
> StorageClass is built-in and dry-runs cleanly anywhere;
> [`18-postgres-snapshot.yaml`](../examples/bookstore/raw-manifests/18-postgres-snapshot.yaml)
> is CRD-backed and carries the documented `no matches for kind "VolumeSnapshot"` intrinsic note
> ([Part 03 ch.04](../03-config-and-storage/04-persistent-storage.md))
> until the snapshot CRDs are installed; schema-correct, verified by reading
> + the API reference. **Backup orchestration (Velero + the consistency hook)
> and the full DR runbook are [Part 08 ch.02](../08-day-2-operations/02-backup-and-dr.md)**;
> the "run a DB on Kubernetes vs managed?" decision is [Part 03
> ch.05](../03-config-and-storage/05-stateful-data-patterns.md). This chapter
> is the cloud-CSI layer underneath both.

### 5. Prove the StatefulSet is unchanged (RUNNABLE on kind now)

```sh
# From the repo root (full-guide/). Save the StorageClass from step 2 as
# cloud-storageclass.yaml first. A server-side dry-run sends each object through
# the API server's validation and admission. A client dry-run does not.
# The namespace must exist first, with the restricted labels from 00-namespace.yaml.
kubectl apply --dry-run=server \
  -f examples/bookstore/raw-manifests/20-postgres-statefulset.yaml \
  -f cloud-storageclass.yaml
kubectl apply --dry-run=server -f examples/bookstore/raw-manifests/18-postgres-snapshot.yaml
```

The first command prints one line per object and creates nothing. The
StorageClass is built-in, so it dry-runs anywhere. Its provisioner string
matters only on a cloud cluster where the driver is installed, and the
dry-run does not check parameters. This is the captured output of that run:

<!-- gate: output -->
```text
service/postgres created (server dry run)
statefulset.apps/postgres created (server dry run)
storageclass.storage.k8s.io/bookstore-cloud created (server dry run)
```

**Run on GKE 1.37.1-gke.1552000 (2026-11-04)**: with only the namespace
changed, the first command printed the same three lines. The server dry-run
accepts the AWS-shaped StorageClass, so it does not test GKE parameters.

The second command fails on a cluster without the snapshot CRDs, as the header
of `18-` says. On such a cluster it prints one `no matches for kind` error per
object, which is the expected result and not a defect in the file. The kind lab
cluster has no snapshot CRDs. The GKE cluster has them, and the second command
ran as written there. The dry-run reports the VolumeSnapshotClass as created,
then fails with a NotFound error, because namespace `bookstore` does not exist
yet.

### 6. Limit who can snapshot, and who can bind a snapshot

A snapshot carries the same data as the volume, so the identities that create
snapshots need the same care as the identities that read the data. Two
Kubernetes rules set the boundary. A `VolumeSnapshotContent` is cluster-scoped,
like a PersistentVolume, and a cluster administrator creates the ones that
name an existing storage snapshot by its `snapshotHandle`
([Kubernetes volume snapshots](https://kubernetes.io/docs/concepts/storage/volume-snapshots/),
checked 2026-10-31). Creating one points a cluster object at a storage snapshot
it did not take, so that grant is cluster-wide. The namespace Role below
grants `create`, `get` and `list` on `volumesnapshots`, and nothing on
`volumesnapshotcontents`. Save the three objects as `snapshot-rbac.yaml`:

```yaml
apiVersion: v1
kind: ServiceAccount
metadata:
  name: snapshot-operator
  namespace: bookstore
  labels:
    app.kubernetes.io/part-of: bookstore
automountServiceAccountToken: true   # the snapshot job calls the API; this SA is dedicated to it
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: snapshot-operator
  namespace: bookstore
rules:
  # Create and read this namespace's snapshots. No delete (removing one is a
  # runbook step) and no access to VolumeSnapshotContent, which is cluster-scoped.
  - apiGroups: ["snapshot.storage.k8s.io"]
    resources: ["volumesnapshots"]
    verbs: ["create", "get", "list"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: snapshot-operator
  namespace: bookstore
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: Role
  name: snapshot-operator
subjects:
  - kind: ServiceAccount
    name: snapshot-operator
    namespace: bookstore
```

The namespace must exist first, so create `bookstore` from
`00-namespace.yaml`, as step 5 says. Then apply it and list what RBAC grants
the identity. `auth can-i --list` prints every rule the identity holds in
the namespace, cluster-wide rules included. `grep` keeps the snapshot rows:

```sh
kubectl apply -f snapshot-rbac.yaml
kubectl auth can-i --list -n bookstore \
  --as=system:serviceaccount:bookstore:snapshot-operator | grep snapshot
```

<!-- gate: output -->
```text
volumesnapshots.snapshot.storage.k8s.io         []                                     []               [create get list]
```

**Run on GKE 1.37.1-gke.1552000 (2026-11-04)**: with the namespace changed,
the apply and the `grep` ran, and the snapshot row matched the one above. No
`volumesnapshotcontents` row appeared.

The row is the job: the identity may create, get and list snapshots in its own
namespace. What is missing is the control. No row names
`volumesnapshotcontents`, so the identity cannot create the cluster-scoped
object that names a storage snapshot by handle. Use `--list` for this check,
not `kubectl auth can-i create <resource>`. On a cluster without the snapshot
CRDs, `can-i` warns that the server has no such resource type, and it can
answer `no` even where the Role grants the verb. The rule list does not depend
on the CRD.

Choose the snapshot's `deletionPolicy` on purpose too. `Delete` removes the
storage snapshot when its `VolumeSnapshot` is deleted, so no copy of the data
outlives the object. `Retain` keeps the storage snapshot after the object is
gone. That keeps a recovery point, and it also keeps a full copy of the data
that only the key policy and the provider's logs govern
([Kubernetes volume snapshots](https://kubernetes.io/docs/concepts/storage/volume-snapshots/),
checked 2026-10-31). The canonical `18-` uses `Delete`. Keep that unless a
retention rule says otherwise, and write the decision into the runbook
([08.02](../08-day-2-operations/02-backup-and-dr.md)).

Restoring is a different grant: `create` on `persistentvolumeclaims` with a
`dataSource` that names a snapshot. Give it to the same owner, and keep it out
of the snapshot identity.

### 7. What the client is handed: tokens, a proxy, a CA

**Run it with its script.** The blocks of sections 7 to 11 (lab steps 6a to
6p) show what [labs/10-05-db.sh](../examples/security-lab/labs/10-05-db.sh)
runs, so do not paste them as they stand. From the root of the repository:
`bash full-guide/examples/security-lab/labs/10-05-db.sh`. It needs Linux on
x86_64 with Docker, and it makes and deletes its own kind cluster.

Managed databases offer short-lived credentials, a proxy that holds the
credential, or both, next to ordinary passwords. The table gives, for four
services, what the Pod sends and how long
it stays valid. Where a provider page is silent on a lifetime, the table says
so. Every provider number in this section is cited, not run. The pool,
rotation, failover and TLS numbers in sections 8 to 11 were measured on the
stand-in database. The bracketed numbers link to the pages that Further
reading lists by name. Each page was checked 2026-12-21.

| Provider | Credential | Lifetime | Application must |
|---|---|---|---|
| RDS PostgreSQL | IAM token as password | 15 minutes | Mint per connection |
| Cloud SQL | Auth Proxy (IAM auth with `--auto-iam-authn`) | Not stated | Sidecar in the Pod |
| Azure PostgreSQL | Entra token as password | 5 to 60 min | Fetch before connect |
| RDS Proxy | Proxy holds the credential | Not stated | Connect to proxy |

An RDS IAM token is used only to authenticate. It "doesn't affect the session
after it is established", so an open connection outlives its token. The token
is about 1 KB, so the driver must not truncate it \[[1]\]. Cloud SQL has two IAM
forms. Automatic IAM uses the proxy with `--auto-iam-authn`. Manual IAM uses
an OAuth 2.0 token from `gcloud sql generate-login-token` as the password.
The IAM logins page gives no token lifetime, so none is stated here \[[2]\]. An
Entra token for Azure goes in as the password, is valid for 5 to 60 minutes,
and should be fetched just before the connection and not stored \[[19]\]. RDS
Proxy pools connections and can require IAM authentication from its clients.
Towards the database it uses IAM or credentials from Secrets Manager \[[7]\].

The Cloud SQL Auth Proxy runs as a native sidecar, an entry under
`initContainers` with `restartPolicy: Always`. The hop from the application
to the proxy is not encrypted, so the proxy belongs in the same Pod, and it
does not pool connections \[[13]\]. On Cloud Service Mesh or Istio the GKE page
puts the proxy under `containers` instead, and removes
`restartPolicy: Always`, because Cloud Service Mesh does not support
sidecars in `initContainers` \[[3]\]. The fragment below follows the shape of
the GKE page \[[3]\]. It is illustrative and was not applied. The instance name and
the digest are placeholders. The GKE page sets only `runAsNonRoot`. The rest
of the fields are this guide's baseline, and they were not tried with the
proxy. The identity the proxy uses is a Workload Identity setup, covered in
[ch.03](03-cloud-identity.md), and this fragment does not show it.

```yaml
# Illustrative, not applied. The instance name and the digest are placeholders.
spec:
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 65532                 # the nonroot UID the GKE page names
    runAsGroup: 65532
    seccompProfile:
      type: RuntimeDefault
  initContainers:
    - name: cloud-sql-proxy
      # Pin by digest. Tag in a comment: v2.28.3, the latest release on
      # 2026-12-21. The GKE page's example uses 2.14.1, which is older.
      image: gcr.io/cloud-sql-connectors/cloud-sql-proxy@sha256:<digest>
      restartPolicy: Always          # a native sidecar
      args:
        - "--auto-iam-authn"
        - "--structured-logs"
        - "--port=5432"
        - "--private-ip"             # VPC-native cluster, private IP
        - "--health-check"           # serves /startup, /liveness, /readiness
        - "--http-address=0.0.0.0"   # default is localhost: kubelet cannot reach it
        - "--http-port=9090"         # the default, written out
        - "PROJECT:REGION:INSTANCE"
      startupProbe:                  # the app container starts after this passes
        httpGet: {path: /startup, port: 9090}
        periodSeconds: 1
        failureThreshold: 60
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
      resources:                     # sizes per 01.03: set your own
        requests: {cpu: 50m, memory: 64Mi}
        limits: {memory: 128Mi}
  containers:
    - name: app
      image: <app image, pinned by digest>   # connects to localhost:5432
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
      resources:
        requests: {cpu: 100m, memory: 128Mi}
        limits: {memory: 256Mi}
      volumeMounts:
        - name: tmp
          mountPath: /tmp
  volumes:
    - name: tmp
      emptyDir: {}
```

The three health flags come from the proxy's `cmd/root.go` at v2.28.3 and from
Google's health-check example at the same tag ([root.go][proxy-root],
[example][proxy-example]).
`--health-check` makes the proxy serve `/startup`, `/liveness` and
`/readiness`. `--http-address` defaults to `localhost` and `--http-port` to
`9090`. A kubelet `httpGet` probe cannot reach a listener that is bound to
`localhost`, so the address must be `0.0.0.0` for the probe to work. The
example says "We strongly recommend adding a startup probe to the proxy
sidecar". Two more flags are worth reading from the same file for the release
you pin: `--exit-zero-on-sigterm` makes the proxy exit with 0 instead of 143
on SIGTERM, and `--max-sigterm-delay` sets how long it waits for connections to
close after SIGTERM. The fragment does not set them. The memory and CPU
values above are placeholders, not measurements. See
[Part 01 ch.03](../01-core-workloads/03-resources-and-qos.md) for how to size
them.

[01.01 step 3][ch-01-01-s3] builds a native sidecar, which is stable since
Kubernetes 1.33 and on in 1.37. The sidecar page adds two points that matter
here \[[4]\]. A sidecar does not block Job completion. And the kubelet starts the
next container once the sidecar has started, which means its process is
running (or its `startupProbe` has passed), not that it is listening. The
app can dial `localhost:5432` before the proxy listens, which is the usual
first failure with this pattern. Give the sidecar a `startupProbe` on
`/startup`, as the fragment above does, or have the app retry its first
connection. Lab step 6o ran a Job with a stand-in
container in the sidecar's place, in a `restricted` namespace. Its last three
lines were:

<!-- gate: output -->
```text
phase=Succeeded
sidecar started 2026-12-21T16:08:08Z
app started 2026-12-21T16:08:08Z exitCode=0
```

The Pod reached `Succeeded`, so the sidecar did not hold the Job open, and the
sidecar form was admitted at `restricted` on Kubernetes 1.37.0. Both
containers started within the same second. That is too close to show the
start order. The kubelet rule in \[[4]\] sets the order. The stand-in run does not
test it.

### 8. The connection budget as arithmetic, and a pooler in front

The lab's database has one instance, with `max_connections` set to 30 in its
`postgresql.parameters`. Lab step 6a checked the kind binary and the operator
manifest against pinned SHA-256 sums before use, and the script stops if
either differs. Lab step 6d read the limits back with the lab's `sql` helper,
which runs a query on the database Pod:

```bash
sql "select name || ' = ' || setting from pg_settings where name in ('max_connections', 'superuser_reserved_connections', 'reserved_connections') order by 1"
```

<!-- gate: output -->
```text
max_connections = 30
reserved_connections = 0
superuser_reserved_connections = 3
```

Lab step 6e then ran 4 Pods with 8 connections each, so 4 x 8 = 32 were
wanted. Thirty slots less 3 reserved for superusers leave 27 for a role
without SUPERUSER. The lab printed that sum before it applied the Deployment:

<!-- gate: output -->
```text
wanted: 4 Pods x 8 connections = 32; open to a role without SUPERUSER: 30 - 3 reserved = 27
```

The Pods logged this, and the database counted the sessions:

<!-- gate: output -->
```text
app-59c6d86789-4f7hj: 6 of 8 connections open
      2 psql: error: connection to server at "db-rw" (<ip>), port 5432 failed: FATAL:  remaining connection slots are reserved for roles with the SUPERUSER attribute
app-59c6d86789-kthmv: 8 of 8 connections open
app-59c6d86789-p2fmh: 6 of 8 connections open
      2 psql: error: connection to server at "db-rw" (<ip>), port 5432 failed: FATAL:  remaining connection slots are reserved for roles with the SUPERUSER attribute
app-59c6d86789-rk89q: 7 of 8 connections open
      1 psql: error: connection to server at "db-rw" (<ip>), port 5432 failed: FATAL:  remaining connection slots are reserved for roles with the SUPERUSER attribute
$ sql "select usename, count(*) from pg_stat_activity where backend_type = 'client backend' group by 1 order by 1"
app|27
postgres|1
```

Five connections were refused, and the 27 that got in were the slots open to
`app`. The `postgres` row is the `sql` helper's own session: a superuser still
connected while the database was full. That is what the reserved slots are
for. An admin session can reach a database that has run out of slots for
everyone else.

The budget is a sum to write down before the Deployment exists. Count what
the database must hold at once: replicas at the HPA's `maxReplicas` times
pool size, plus the surge
during a rolling update, plus admin and migration sessions. The sum must stay
under `max_connections` minus the reserved slots. The lab used `Recreate`, so
the surge term is arithmetic only here. `max_connections` can only be set at
server start, so raising it needs a restart \[[5]\]. A restart is not a quick fix.

Lab step 6f put a PgBouncer Pooler in front of the same database. It is the
Pooler that [08.07 Step 14][step-14] builds, and that step has the manifest.
Three things differ here: the namespace, `instances: 1` (08.07 runs two) and
`default_pool_size: "10"` (08.07 uses "5"). The lab pointed the app at the
Pooler with:

```bash
kubectl -n "$NS" set env deploy/app PGHOST=db-pooler-rw
```

<!-- gate: output -->
```text
app-56688b5df9-29ntp: 8 of 8 connections open
app-56688b5df9-666bs: 8 of 8 connections open
app-56688b5df9-knxct: 8 of 8 connections open
app-56688b5df9-qsq4j: 8 of 8 connections open
$ sql "select usename, count(*) from pg_stat_activity where backend_type = 'client backend' group by 1 order by 1"
app|3
cnpg_pooler_pgbouncer|3
postgres|1
```

The same 32 client connections now held 3 server connections for `app`. The
`cnpg_pooler_pgbouncer` rows are the pooler's own connections to the database,
and they count against `max_connections` too. With a pooler the sum becomes the
pool size times the user and database pairs times the pooler instances, plus
the pooler's own connections (3 in this lab), plus admin sessions. The
PgBouncer setting that caps the server side of one database is
`max_db_connections`. Its default is 0, which means unlimited \[[6]\]. The pool
size alone is not a cap on the total.

The pooler has limits of its own. Transaction mode does not keep session
state from one transaction to the next, as [08.07 Step 14][step-14] explains
\[[6]\]. The lab's pool values are its own choice. PgBouncer's defaults are
`default_pool_size` 20, `max_client_conn` 100 and `query_wait_timeout` 120
seconds \[[6]\]. A CloudNativePG Pooler defaults to a pool size of 10 \[[14]\]. RDS
Proxy is the managed form of the same idea. Its limits
include one target instance per proxy, and a statement over 16 KB pins the
session \[[7]\].

### 9. Rotating the password, and what the application must do

Lab step 6g is the one place this chapter changes a credential under running
clients. Three clients read the same Secret, each in a different way.
`reader-env` read the password once, at start, into an environment variable.
`reader-file` reread the mounted file before each connection. `reader-held`
opened one connection before the change and kept it. The change was one patch:

```bash
kubectl -n "$NS" patch secret db-app-credentials --type merge -p "{\"stringData\":{\"password\":\"$NEWPW\"}}"
```

<!-- gate: output -->
```text
secret/db-app-credentials patched
# ...
the first failed login of the client that read the Secret once came 6 seconds after the Secret changed
the client that rereads the mounted file logged ok again 62 seconds after the Secret changed
$ view reader-env "$R0"
reader-env: 35 attempts since the mark, 34 failed; first failure 2 s and last failure 70 s after the mark; last attempt: FAIL
# ...
$ view reader-file "$R0"
reader-file: 35 attempts since the mark, 28 failed; first failure 3 s and last failure 58 s after the mark; last attempt: ok
# ...
$ view reader-held "$R0"
reader-held: 37 attempts since the mark, 0 failed; last attempt: ok
# ...
$ view reader-env "$R1"
reader-env: 6 attempts since the mark, 0 failed; last attempt: ok
```

The script took the mark just before the patch. It polls every 5 seconds, so
its 6 and 62 seconds are poll times, a few seconds after the first failure
(2 s) and the last failure (58 s) that the `view` lines count from the log.
The 62 seconds is one recording. Over four recordings the file reader came
back after 82, 56, 81 and 62 seconds, so read it as a range of about 1 to 1.5
minutes. The bound comes from Kubernetes. A Secret volume updates "using an
eventually-consistent approach", and the delay can be as long as the kubelet
sync period plus the cache propagation delay \[[8]\]. The Secrets chapter
([03.02][ch-03-02]) covers the mount forms, and a `subPath` mount never
receives the update, so it is the wrong mount for a rotated credential.

The env reader failed 34 of 35 attempts and passed again only after a restart.
The rollout-on-change remedy is in [15.05][ch-15-05].
The file reader failed for about a minute or more, then passed with no
restart, because the file still held the old password until the volume
updated. The
held connection never failed. A password is checked when a connection opens,
so an open connection keeps working. The IAM token page says the same of its
tokens \[[1]\].

What the application must do follows from that:

- Reread the credential on an authentication failure, and retry once
  ([11.05][ch-11-05] gives the same design for a Vault-issued password). If the
  file still holds the old value, back off and try again, because the kubelet
  delay is outside the application. AWS Secrets Manager says the same of its
  single-user rotation: there is a short window between the database change
  and the secret update, and a retry strategy covers it \[[9]\].
- Consider two database users that alternate. AWS Secrets Manager calls this
  the alternating users strategy and describes it as appropriate for
  applications that require high availability: both credentials stay valid
  after a rotation \[[9]\]. This chapter did not run it.
- Where the provider allows it, mint a token for each new connection instead
  of storing a password. Section 7 has the lifetimes.

In a real cluster the Secret comes from External Secrets. Its
`refreshInterval` sets how often the operator syncs it from the source. See
[15.05][ch-15-05] for that setup. The lab patched the Secret by hand, so a
patch stood in for what the operator writes, and the operator's sync timing
was not run here \[[10]\]. For CloudNativePG, a changed password in a Secret with
the label `cnpg.io/reload: "true"` is applied at once. Without the label, the
change waits for a later reconciliation \[[11]\]. The lab's Secret carried the
label, so the database side of the change was prompt. The lab did not run the
case without the label.

### 10. The database goes away: what a client sees

One instance is not a failover. Lab step 6h deleted the only database Pod with
a zero grace period, so there was no replica to promote: the clients saw an
outage until the database Pod came back. The three readers saw this:

```bash
kubectl -n "$NS" delete pod "$(primary)" --force --grace-period=0
```

<!-- gate: output -->
```text
$ view reader-env "$R2"
reader-env: 9 attempts since the mark, 1 failed; first failure 5 s and last failure 5 s after the mark; last attempt: ok
  1 x psql: error: connection to server at "db-rw" (<ip>), port 5432 failed: timeout expired
$ view reader-file "$R2"
reader-file: 10 attempts since the mark, 1 failed; first failure 7 s and last failure 7 s after the mark; last attempt: ok
  1 x psql: error: connection to server at "db-rw" (<ip>), port 5432 failed: timeout expired
$ view reader-held "$R2"
reader-held: 2 attempts since the mark, 1 failed; first failure 1 s and last failure 1 s after the mark; last attempt: FAIL
  1 x psql exited
```

The two loop clients each failed once with `timeout expired`, the 5 second
connect timeout the lab set, and then recovered on their own. The held
connection ended with `psql exited` and did not come back. A client that holds
one connection has no retry of its own unless the code writes one.

Measured switchover and failover, with two instances, are in [08.07 Step
12][step-12] and [Step 13][step-13]. Size the client's retry budget to outlast
the failover. The retry and timeout limits in [02.08][ch-02-08] cover how
retries add up across layers. The client rules:

- Reconnect after a reset, and retry with backoff and jitter. The budget must
  be longer than the failover. RDS Multi-AZ DB instance failover typically
  takes 60 to 120 seconds, and its DNS change means existing connections must be
  re-established \[[12]\].
- A JVM can cache DNS. Set `networkaddress.cache.ttl` to 60 seconds or less
  \[[12]\].
- PgBouncer caches name lookups for `dns_max_ttl` (default 15 s) and ignores
  the record's TTL \[[6]\]. A pooler in front of a managed endpoint follows a
  failover at that pace, not at the record's.
- Through the Cloud SQL Auth Proxy, a failover loses all existing connections,
  so the reconnect rule applies there too \[[13]\].
- A dead connection can hang instead of resetting. Set TCP keepalive or a
  socket timeout, and give the pool a maximum connection lifetime so it
  resolves DNS again after a failover. PgBouncer's `server_lifetime` defaults
  to 3600 seconds \[[6]\]. The keepalive and lifetime advice is this guide's, not
  something the lab ran.

### 11. TLS: `verify-full`, the CA bundle and what rotates

Lab step 6i read the CA. Its Secret holds two keys, `ca.crt` and `ca.key`, so a
client needs the certificate only \[[22]\]. The key stays with the operator. The lab
copied `ca.crt` into a ConfigMap and mounted that in its TLS client. The
server certificate names the Services:

```bash
kubectl -n "$NS" get secret db-ca -o jsonpath='{.data}' | jq -r 'keys | join(" ")'
```

<!-- gate: output -->
```text
ca.crt ca.key
# ...
$ kubectl -n "$NS" get secret db-server -o jsonpath='{.data.tls\.crt}' | base64 -d | openssl x509 -noout -ext subjectAltName | tr -d ' ' | tr ',' '\n' | head -n 6
X509v3SubjectAlternativeName:
DNS:db-rw
DNS:db-rw.p10-05-db
DNS:db-rw.p10-05-db.svc
DNS:db-rw.p10-05-db.svc.cluster.local
DNS:db-r
```

Lab steps 6j to 6m ran the same query with different CA files and settings. Two
results are deliberate failures, and the text says which. `prefer` with a
wrong CA file connected without SSL. The measured result is `ssl=false`. The
libpq documentation says `prefer` tries SSL first and, if that fails, a
non-SSL connection \[[21]\], and the server here accepts plaintext. On RDS for
PostgreSQL 15 and later, `rds.force_ssl` defaults to 1, so the server there
refuses a plaintext connection \[[18]\]. That does not make `prefer` safe. It
falls back on any SSL failure, and a man in the middle can cause one, while
`rds.force_ssl` is enforced by the server and not by the attacker in the
path.

<!-- gate: output -->
```text
$ kubectl -n "$NS" exec tls-client -- psql "host=db-rw sslmode=prefer" -tAc "$Q"
ssl=true TLSv1.3
$ kubectl -n "$NS" exec tls-client -- psql "host=db-rw sslmode=prefer sslrootcert=/ca/wrong/ca.crt" -tAc "$Q"
ssl=false
$ kubectl -n "$NS" exec tls-client -- psql "host=db-rw sslmode=require sslrootcert=/ca/wrong/ca.crt" -tAc "$Q"
psql: error: connection to server at "db-rw" (<ip>), port 5432 failed: SSL error: certificate verify failed
command terminated with exit code 2
```

`require` with a root file checked the certificate the way `verify-ca` does,
so it failed with the wrong CA \[[21]\]. `verify-full` with the wrong CA also
failed (deliberate). With the right CA it passed:

<!-- gate: output -->
```text
$ kubectl -n "$NS" exec tls-client -- psql "host=db-rw sslmode=verify-full sslrootcert=/ca/wrong/ca.crt" -tAc "$Q"
psql: error: connection to server at "db-rw" (<ip>), port 5432 failed: SSL error: certificate verify failed
command terminated with exit code 2
# ...
$ kubectl -n "$NS" exec tls-client -- psql "host=db-rw sslmode=verify-full sslrootcert=/ca/right/ca.crt" -tAc "$Q"
ssl=true TLSv1.3
```

With the right CA and a name that is not in the certificate, `verify-ca`
passes and `verify-full` fails (deliberate). The name check is the only
difference, and libpq documents it that way [20]:

<!-- gate: output -->
```text
$ kubectl -n "$NS" exec tls-client -- psql "host=db.example.invalid hostaddr=$RWIP sslmode=verify-ca sslrootcert=/ca/right/ca.crt" -tAc "$Q"
ssl=true TLSv1.3
$ kubectl -n "$NS" exec tls-client -- psql "host=db.example.invalid hostaddr=$RWIP sslmode=verify-full sslrootcert=/ca/right/ca.crt" -tAc "$Q"
psql: error: connection to server at "<ip>", port 5432 failed: server certificate for "db-rw" (and 11 other names) does not match host name "db.example.invalid"
command terminated with exit code 2
```

Lab step 6n measured the pooled path. The Pooler presents the cluster's
certificate, so the certificate still names `db-rw`:

<!-- gate: output -->
```text
$ kubectl -n "$NS" exec tls-client -- psql "host=db-pooler-rw sslmode=require" -tAc "$Q"
ssl=true TLSv1.3
$ kubectl -n "$NS" exec tls-client -- psql "host=db-pooler-rw sslmode=verify-ca sslrootcert=/ca/right/ca.crt" -tAc "$Q"
ssl=true TLSv1.3
$ kubectl -n "$NS" exec tls-client -- psql "host=db-pooler-rw sslmode=verify-full sslrootcert=/ca/right/ca.crt" -tAc "$Q"
psql: error: connection to server at "db-pooler-rw" (<ip>), port 5432 failed: server certificate for "db-rw" (and 11 other names) does not match host name "db-pooler-rw"
command terminated with exit code 2
$ kubectl -n "$NS" exec tls-client -- psql "host=db-rw hostaddr=$PLIP sslmode=verify-full sslrootcert=/ca/right/ca.crt" -tAc "$Q"
ssl=true TLSv1.3
```

So `verify-full` to the Pooler's name fails (deliberate). `verify-ca` passes,
and so does `verify-full` to `db-rw` when the address is the Pooler's. The
CloudNativePG documentation says the Pooler reuses the cluster's certificates
by default \[[14]\]. That is what this lab's Pooler did. This chapter does not
claim it for other poolers.

Provider CA bundles differ, and each rotates on its own schedule. All three
are cited:

- RDS: the global bundle holds the three RDS roots (`rds-ca-rsa2048-g1`,
  `rds-ca-rsa4096-g1` and `rds-ca-ecc384-g1`). Trust the roots only, not the
  intermediates \[[15]\]. RDS rotates the server certificate itself (valid 1 year,
  or 3 years on engines that cannot rotate without restart), so a trust store
  that holds only the roots survives it \[[15]\]. For `verify-full`, the host name
  must be the endpoint in the certificate: RDS Proxy cannot be used with
  custom DNS when SSL host name validation is on \[[7]\], and an IAM token must be
  generated for the instance endpoint, not a custom Route 53 name \[[1]\]. The RDS
  bundle is the trust anchor for the instance endpoint. RDS Proxy presents ACM
  certificates, so the RDS bundle is not the root for a proxy endpoint \[[15]\].
- Azure Database for PostgreSQL: the root CAs are DigiCert Global Root G2 and
  Microsoft RSA Root CA 2017. Intermediates and server certificates rotate
  without notice, so do not pin them. The Azure page writes
  `sslmode=verify-all`, which is not a libpq value. libpq's is `verify-full`,
  and this chapter uses that \[[16]\]. The page also notes that with private
  endpoints or virtual network integration the DNS name may not match the
  certificate. It then accepts `verify-ca` (root CA checked, name not) in
  place of `verify-full` \[[16]\].
- Cloud SQL: with a per-instance CA, the CA check alone verifies identity.
  With a shared CA the host name must be checked too. Rotation creates the new
  CA in the "Upcoming" slot, updates every client, then completes the
  rotation \[[17]\].

**Cited, not run.** Each item below rests on the page named, checked
2026-12-21, and nothing in the lab shows it:

- The Cloud SQL Auth Proxy connecting to a real instance, and
  `--auto-iam-authn` ([GKE page][3], [IAM logins][2]).
- The proxy's `--health-check`, `--http-address` and `--http-port` flags and
  the `/startup` probe in the fragment, read from `cmd/root.go` and the
  health-check example at v2.28.3 ([root.go][proxy-root], [example][proxy-example],
  [proxy README][proxy-readme]). The lab's sidecar was a stand-in container, so
  no probe ran against a real proxy.
- RDS IAM token generation and its 15-minute lifetime ([RDS IAM][1]).
- RDS Proxy ([RDS Proxy][7]), and its ACM certificates, which the RDS bundle
  does not cover ([RDS SSL/TLS][15]).
- The Azure Entra token login, valid for 5 to 60 minutes ([Entra][19]), and
  the `verify-ca` exception for private endpoints ([Azure TLS][16]).
- Provider CA rotation, a provider CA bundle holding two CAs at once, and
  Azure's intermediate-CA rotation ([RDS][15], [Cloud SQL][17], [Azure][16]).
- Managed-service failover timing: an RDS Multi-AZ DB instance at 60 to 120
  seconds, the DNS
  change and the JVM DNS cache ([RDS Multi-AZ][12]). A real switchover and
  failover with measured client numbers is [08.07 Step 12][step-12] and
  [Step 13][step-13].
- External Secrets Operator refresh timing: a patched Secret stood in for what
  the operator writes ([ExternalSecret API][10], and [15.05][ch-15-05]).
- Alternating-users rotation in AWS Secrets Manager ([rotation
  strategies][9]).
- Native sidecar start order: the stand-in container started in the same
  second as the app ([sidecar containers][4]).

## How it works under the hood

- **A cloud CSI driver is the [Part 03 ch.04](../03-config-and-storage/04-persistent-storage.md)
  CSI architecture with a real backend.** Same components: a **controller**
  Deployment (external-provisioner `CreateVolume` → a real EBS/PD/Azure disk;
  external-attacher `ControllerPublishVolume` → attaches it to the node's VM;
  external-snapshotter `CreateSnapshot`; external-resizer
  `ControllerExpandVolume`) and a per-node **DaemonSet** node plugin
  (`NodeStageVolume`/`NodePublishVolume`: formats + mounts the attached disk).
  The difference from kind's `local-path`: it implements the **full CSI RPC
  set** (attach, snapshot, resize, topology) against the cloud disk API: the
  capabilities [Part 03 ch.04](../03-config-and-storage/04-persistent-storage.md)
  said `local-path` lacks. The driver authenticates to the cloud API via
  **IRSA** on EKS ([ch.03](03-cloud-identity.md)), with no static key. For
  GKE and AKS, see the provider's driver documentation for how it
  authenticates.
- **Zonal disks and `WaitForFirstConsumer`: the mechanism.** EBS/PD/Azure
  Disk are created **in a single AZ**. With **`Immediate`** binding the PV is
  provisioned the moment the PVC exists, before the scheduler knows which
  node/zone the Pod will use, so it can land in a zone with no schedulable
  node (deadlock) or force every future Pod into that zone. **`WaitForFirstConsumer`**
  delays `CreateVolume` until the Pod is **scheduled**, so the CSI driver
  creates the disk **in the Pod's zone**, and the PV gets **`nodeAffinity`
  pinning it to that zone**. From then on the scheduler must place that Pod
  where its disk is: the **AZ pin**. This is precisely the [Part 03
  ch.04](../03-config-and-storage/04-persistent-storage.md) `volumeBindingMode`
  internal, with the cloud consequence: get it wrong and the Bookstore
  Postgres either won't schedule or is locked to a bad zone.
- **Why a single-replica StatefulSet on a zonal disk is not AZ-HA.** The
  StatefulSet's `volumeClaimTemplates` makes **one PVC per ordinal** bound to
  **one zonal PV** ([Part 03 ch.04](../03-config-and-storage/04-persistent-storage.md)).
  `postgres-0`'s data is on one disk in one AZ. If that AZ fails, the disk is
  unreachable and `postgres-0` is `Pending` until the AZ recovers; the
  control plane being multi-AZ ([ch.01](01-managed-kubernetes-model.md)) and
  nodes being AZ-spread ([ch.02](02-provisioning-and-iac.md)) change nothing,
  because the *data* is single-zone. AZ-HA for data requires the data to exist
  in more than one AZ: a **replicated** topology (a multi-replica DB with
  per-replica zonal disks across AZs, an **operator** like CloudNativePG that
  manages replication + failover: [Part 03
  ch.05](../03-config-and-storage/05-stateful-data-patterns.md) / [Part 08
  ch.05](../08-day-2-operations/05-operators-and-crds.md), or a **managed DB**
  whose AZ-replication is the provider's job, and [Hands-on sections 7 to
  11][sec-7] cover the client side). Snapshots bound *RPO* (how much
  you lose), not *availability*: the [Part 08
  ch.02](../08-day-2-operations/02-backup-and-dr.md) RPO/RTO distinction,
  storage-side.
- **StorageClass `parameters` are the cloud disk's QoS + security knobs.**
  `type` (gp3/io2 vs pd-ssd vs Premium_LRS: IOPS/latency profile and price),
  explicit `iops`/`throughput` (provisioned performance, billed), and
  **`encrypted: "true"`** (encryption at rest on the volume itself; pair with
  encrypted Secrets, [Part 03 ch.02](../03-config-and-storage/02-secrets.md) /
  [Part 05 ch.04](../05-security/04-secrets-and-cluster-hardening.md)). These
  are the vendor-specific `parameters` slot [Part 03
  ch.04](../03-config-and-storage/04-persistent-storage.md) described; now
  with real cloud values. The `StorageClass` object is **built-in Kubernetes**
  (no CRD), so it dry-runs cleanly everywhere; only the CSI *driver* it names
  must exist for actual provisioning.
- **Online expansion on cloud.** Most cloud block CSI drivers advertise the
  **ONLINE node-expansion** capability ([Part 03
  ch.04](../03-config-and-storage/04-persistent-storage.md)): with
  `allowVolumeExpansion: true`, editing the PVC's
  `spec.resources.requests.storage` upward grows the cloud disk **and** the
  filesystem **with Postgres running**, when the driver resizes online.
  **Run on GKE 1.37.1-gke.1552000 (2026-11-04)**: the Quick Reference patch,
  with a lab namespace and 2Gi in place of 20Gi, grew a 1Gi PVC to 2Gi with
  its Pod Running and no restarts, and `df /data` showed 1.9G. This is why
  the Part 03 ch.04 rule "size for expansion, not migration" is practical on
  cloud: a full Bookstore Postgres volume is a one-line PVC patch, not an
  outage-laden data migration.
- **VolumeSnapshot on cloud is real, crash-consistent, and bounded.** The
  cloud CSI driver implements `CreateSnapshot` against the provider's
  point-in-time disk-snapshot service; `VolumeSnapshot`/`VolumeSnapshotClass`
  (the [Part 03 ch.04](../03-config-and-storage/04-persistent-storage.md) /
  [`18-postgres-snapshot.yaml`](../examples/bookstore/raw-manifests/18-postgres-snapshot.yaml)
  CRDs from the external-snapshotter) drive it. A restore provisions a **new
  PVC `dataSource: <SNAPSHOT>`**; and on cloud that new disk **can be in
  another AZ**, which is *how a snapshot participates in AZ recovery* (step 3).
  But it is **crash-consistent, not PITR**: it preserves a committed `DROP
  TABLE` ([Part 08 ch.02](../08-day-2-operations/02-backup-and-dr.md)). The
  Bookstore therefore layers Velero + a Postgres consistency hook on top
  ([Part 08 ch.02](../08-day-2-operations/02-backup-and-dr.md)) and, for
  seconds-RPO, an operator/managed DB with WAL/PITR ([Part 03
  ch.05](../03-config-and-storage/05-stateful-data-patterns.md)).
- **File storage (RWX) is a network filesystem, not a DB disk.**
  EFS/Filestore/Azure Files implement `ReadWriteMany` over NFS, multi-node,
  a zonal pin only on a zonal tier ([Part 03
  ch.04](../03-config-and-storage/04-persistent-storage.md) access-mode
  matrix, cloud-concrete). Correct for *shared assets* (e.g. user-uploaded
  book covers many `storefront`/`catalog` Pods read); **wrong** for a
  Postgres data directory (NFS semantics + latency are unsuitable for a
  RDBMS). The Bookstore Postgres stays on **block RWO**; RWX is the tool only
  if a shared-file need appears.

  Who may mount a share is set by the provider, not by Pod NetworkPolicy. The
  kubelet and the CSI node plugin make the mount on the node, so a Pod policy
  never sees it. Scope the share with the provider's controls. On EFS, the
  security groups on each mount target filter the NFS clients, and access
  points fix the user and the root directory a mount gets ([EFS access
  points][efs-ap]). On Filestore, the default client list is every internal
  IP address in the VPC network you selected, so any of them can mount the
  share. Restrict it with IP-based access rules
  ([Filestore access control][fs-access], checked 2026-11-04). On Azure
  Files, virtual
  network rules and IP rules decide which clients reach the public endpoint,
  and a private endpoint with public network access disabled keeps the share
  private ([Azure Files networking][az-files-net]). These controls are cited
  here, not run.

- **Encryption with a customer-managed key is a dependency, not a switch.**
  The class names the key (see the StorageClass above), and the provider holds
  the key under its key policy. Azure documents that disk I/O starts to fail
  about an hour after a key is disabled, deleted or expired, and that VMs using
  such disks shut down. It also requires the key store to sit in the same
  region as the disks ([Azure server-side encryption of managed disks](https://learn.microsoft.com/en-us/azure/virtual-machines/disk-encryption),
  checked 2026-10-31). Treat key deletion as an outage in the runbook, and
  restrict who may schedule or perform it.
- **Object storage goes through workload identity, not keys.** Backups and
  exports that land in a bucket (S3, GCS, Azure Blob) reach it through the
  Pod's federated identity ([10.03](03-cloud-identity.md)). No access key
  sits in a Secret for a compromised Pod to read. The backup tool's bucket
  wiring belongs to [08.02](../08-day-2-operations/02-backup-and-dr.md).
- **Snapshots inherit the volume's controls.** A snapshot of an encrypted
  volume is encrypted, by default with the same key, and so is any volume
  restored from it. Encryption cannot be removed from a snapshot or a restore
  ([AWS EBS encryption](https://docs.aws.amazon.com/ebs/latest/userguide/ebs-encryption.html),
  checked 2026-10-31). Sharing follows the same rules. AWS refuses public
  sharing of an encrypted snapshot, and sharing it with another account means
  sharing the customer-managed key too ([AWS snapshot sharing](https://docs.aws.amazon.com/ebs/latest/userguide/ebs-modifying-snapshot-permissions.html),
  checked 2026-10-31). GCP lets a snapshot use a different customer-managed key
  from its source disk, so check the key on each snapshot ([GCP customer-managed
  encryption keys](https://docs.cloud.google.com/compute/docs/disks/customer-managed-encryption),
  checked 2026-10-31). Azure requires a disk and its incremental snapshots to
  share one disk encryption set ([Azure server-side encryption](https://learn.microsoft.com/en-us/azure/virtual-machines/disk-encryption),
  checked 2026-10-31). CloudTrail logs `SharedSnapshotCopyInitiated` and
  `SharedSnapshotVolumeCreated` for snapshots you have shared, which is the
  detection half ([AWS snapshot sharing](https://docs.aws.amazon.com/ebs/latest/userguide/ebs-modifying-snapshot-permissions.html)).
- **Who may snapshot, and who may bind a snapshot.** Creating a `VolumeSnapshot`
  takes a storage snapshot of the PVC. A cluster administrator creates the
  `VolumeSnapshotContent` that names an existing storage snapshot by its
  `snapshotHandle` ([Kubernetes volume snapshots](https://kubernetes.io/docs/concepts/storage/volume-snapshots/),
  checked 2026-10-31). Keep the two grants apart. The snapshot identity in
  step 6 can create snapshots in its namespace and nothing cluster-scoped.

## Production notes

> **In production: a zonal block disk pins the Pod's AZ; design the data tier
> for that.** A single-replica Bookstore Postgres on EBS/PD/Azure Disk is
> **durable but not AZ-highly-available**: AZ loss = `Pending` until the AZ
> returns or you restore elsewhere ([Part 08
> ch.02](../08-day-2-operations/02-backup-and-dr.md)). For real HA use a
> **replicated topology** (an operator like CloudNativePG, or a **managed DB**,
> RDS/Cloud SQL/Azure Database, whose multi-AZ replication is the
> provider's job: [Part 03 ch.05](../03-config-and-storage/05-stateful-data-patterns.md)).
> The client side of a managed endpoint, the pool budget, rotation and TLS, is
> in [Hands-on sections 7 to 11][sec-7].
> A multi-AZ control plane ([ch.01](01-managed-kubernetes-model.md)) does
> nothing for single-zone data.

> **In production: `volumeBindingMode: WaitForFirstConsumer` is mandatory for
> cloud block storage.** `Immediate` strands the zonal disk in a possibly
> wrong/empty zone and force-pins all future Pods there. Use
> `WaitForFirstConsumer` (the GKE lab cluster's default class does; see step
> 2) so the disk is created in the scheduled Pod's zone: the [Part 03
> ch.04](../03-config-and-storage/04-persistent-storage.md) rule, now a hard
> cloud requirement, and pair it with AZ-aware scheduling ([Part 04
> ch.02](../04-scheduling/02-affinity-taints-topology.md)).

> **In production: `reclaimPolicy: Retain` + encryption for the DB disk.** A
> deleted PVC (a fat-fingered `kubectl delete`, a GitOps prune) with
> `Delete` **destroys the cloud disk** ([Part 03
> ch.04](../03-config-and-storage/04-persistent-storage.md)). Use `Retain`
> for the Bookstore Postgres volume, set `encrypted: "true"` in the
> StorageClass `parameters`, and make disk deletion a runbooked operation
> ([Part 08 ch.02](../08-day-2-operations/02-backup-and-dr.md)). A reclaim
> policy is not a backup: snapshots/`pg_dump` are still required.

> **In production: size for online expansion, not migration; monitor PV
> usage.** Set `allowVolumeExpansion: true` and confirm the cloud CSI driver
> resizes **online** (the GKE run in *How it works* did). Growing the
> Bookstore Postgres volume is then a one-line PVC patch with no downtime.
> Alert on PV capacity **before** full (the kubelet metrics and the ratio are
> in [Part 03 ch.06](../03-config-and-storage/06-csi-snapshots-and-storage-failures.md),
> step 16; the rule set is in
> [Part 06 ch.08](../06-production-readiness/08-platform-alerting-and-prometheus-at-scale.md)); a full
> DB volume is an outage, and a migration between volumes is far worse than a
> resize ([Part 03 ch.04](../03-config-and-storage/04-persistent-storage.md)).

> **In production: snapshots bound RPO; layer logical/PITR backups for
> corruption.** Cloud `VolumeSnapshot` is crash-consistent and protects
> against disk loss, but a committed `DROP TABLE` is in the snapshot too
> ([Part 08 ch.02](../08-day-2-operations/02-backup-and-dr.md)). Layer
> Velero + a Postgres `CHECKPOINT`/`pg_dump` consistency hook and, for
> seconds-RPO, WAL/PITR via an operator or managed DB ([Part 03
> ch.05](../03-config-and-storage/05-stateful-data-patterns.md)). Drill the
> restore, into another AZ, on a schedule ([Part 08
> ch.02](../08-day-2-operations/02-backup-and-dr.md)).

> **In production: RWX needs file storage; never put a DB on NFS.** If a
> shared-file need appears (uploaded assets), use EFS, Filestore or Azure
> Files, and pick the tier for its failure domain (Diagram B shows the zonal
> and regional tiers). Keep the Bookstore Postgres on **block RWO**:
> NFS consistency/latency is unsuitable for a RDBMS data directory ([Part 03
> ch.04](../03-config-and-storage/04-persistent-storage.md) access-mode
> matrix).

> **In production: prefer a managed database where you can; it moves the
> hardest storage problem off the cluster.** RDS/Cloud SQL/Azure Database give
> multi-AZ replication, automated backups + PITR, and the zonal-disk problem
> becomes the provider's ([Part 03 ch.05](../03-config-and-storage/05-stateful-data-patterns.md)
> / [Part 08 ch.02](../08-day-2-operations/02-backup-and-dr.md)). The Bookstore
> Postgres-on-a-StatefulSet is the *teaching* path; the production stance is
> often a Deployment talking to a managed endpoint, with the DB's DR mostly
> the provider's job. A managed endpoint changes how the Pod connects, not
> whether it must plan for limits, rotation, failover and TLS ([Hands-on
> sections 7 to 11][sec-7]).

## Quick Reference

```sh
# Install the cloud CSI driver (managed add-on preferred; pinned Helm else)
eksctl create addon --cluster $CLUSTER_NAME --name aws-ebs-csi-driver \
  --service-account-role-arn arn:aws:iam::123456789012:role/eks-ebs-csi   # IRSA, no key (ch.03)
kubectl get csidrivers ; kubectl get storageclass                   # driver + classes

# Inspect the zonal pin (the cloud-storage fact that matters)
kubectl get pv -o custom-columns=NAME:.metadata.name,\
ZONE:'.spec.nodeAffinity.required.nodeSelectorTerms[*].matchExpressions[*].values'
kubectl get pod postgres-0 -n bookstore -o jsonpath='{.spec.nodeName}{"\n"}'

# Grow a PVC online (class must allowVolumeExpansion; cloud block = online)
kubectl patch pvc data-postgres-0 -n bookstore \
  -p '{"spec":{"resources":{"requests":{"storage":"20Gi"}}}}'

# Prove the StatefulSet is UNCHANGED on cloud (RUNNABLE on kind):
kubectl apply --dry-run=server -f examples/bookstore/raw-manifests/20-postgres-statefulset.yaml
# Snapshot identity: snapshot rows only, no VolumeSnapshotContent row
kubectl auth can-i --list -n bookstore \
  --as=system:serviceaccount:bookstore:snapshot-operator | grep snapshot
```

```sh
# Connection limits, and the sessions each role holds. The lab's sql helper
# runs psql in the database Pod. Elsewhere, use kubectl exec for the query.
sql "select name || ' = ' || setting from pg_settings where name in ('max_connections', 'superuser_reserved_connections', 'reserved_connections') order by 1"
sql "select usename, count(*) from pg_stat_activity where backend_type = 'client backend' group by 1 order by 1"
# The CA certificate for clients: ca.crt only, never ca.key
kubectl -n <namespace> get secret db-ca -o jsonpath='{.data.ca\.crt}' | base64 -d > ca.crt
# verify-full checks the chain and the host name against the certificate
psql "host=db-rw sslmode=verify-full sslrootcert=ca.crt"
```

Minimal cloud StorageClass + the one-line StatefulSet change:

```yaml
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata: { name: bookstore-cloud }
provisioner: ebs.csi.aws.com               # pd.csi.storage.gke.io / disk.csi.azure.com
parameters: { type: gp3, encrypted: "true", kmsKeyId: "arn:aws:kms:us-east-1:123456789012:key/your-key-id" }   # + iops/throughput as needed
volumeBindingMode: WaitForFirstConsumer    # MANDATORY for zonal block disks
reclaimPolicy: Retain                      # data-of-record must survive PVC delete
allowVolumeExpansion: true                 # grow online, never migrate
---
# the ONLY change to 20-postgres-statefulset.yaml (as an overlay/Helm value):
#   spec.volumeClaimTemplates[0].spec.storageClassName: bookstore-cloud
```

Checklist:

- [ ] Cloud CSI driver installed (**managed add-on** / pinned Helm) using
      **IRSA** on EKS ([ch.03](03-cloud-identity.md)), with no static key
- [ ] StorageClass: `WaitForFirstConsumer` (zonal, **mandatory**), `Retain`
      for the DB disk, `encrypted: "true"` with a customer-managed key,
      `allowVolumeExpansion: true`
- [ ] The **zonal-disk AZ pin is designed for**: single-replica Postgres is
      durable, **not AZ-HA** → operator/managed DB for real HA ([Part 03 ch.05](../03-config-and-storage/05-stateful-data-patterns.md))
- [ ] Online expansion confirmed on the driver; PV capacity alerted before
      full ([Part 03 ch.06](../03-config-and-storage/06-csi-snapshots-and-storage-failures.md),
      step 16; rule set in
      [Part 06 ch.08](../06-production-readiness/08-platform-alerting-and-prometheus-at-scale.md))
- [ ] Cloud `VolumeSnapshot` works; restore drilled **into another AZ**;
      Velero + consistency hook + PITR layered ([Part 08 ch.02](../08-day-2-operations/02-backup-and-dr.md))
- [ ] Snapshots use the volume's key, are shared to named accounts only (with
      the key), `VolumeSnapshotContent` stays admin-only, and `deletionPolicy`
      is chosen on purpose (step 6)
- [ ] Object storage is reached through workload identity ([ch.03](03-cloud-identity.md)),
      with no key in a Secret
- [ ] RWX (if needed) on **file** storage (EFS/Filestore/Files), tier chosen on
      purpose; the DB stays
      on **block RWO**: never a DB on NFS
- [ ] `20-postgres-statefulset.yaml` **unchanged** (only `storageClassName` via
      overlay), verified by the kind dry-run
- [ ] Pool budget written down: replicas x pool size, plus the rolling-update
      surge and admin sessions, under `max_connections` minus reserved slots
- [ ] A client that reads a credential rereads it on an authentication failure,
      and retries once, backing off while the Secret volume catches up
- [ ] `verify-full` with a CA file and a host name in the connection string,
      or `verify-ca` where the provider documents that the name cannot match;
      never `prefer` for a database that holds data

## Test your understanding

> Try each before opening the answer drawer. The act of trying is the exercise; the answer is the check.

1. **Why is `volumeBindingMode: WaitForFirstConsumer` mandatory for zonal disks like EBS gp3?**
    <details><summary>Show answer</summary>

    A zonal disk lives in exactly one AZ. With the default `Immediate` binding, the provisioner creates the disk before the scheduler picks a node, so the disk lands in a random AZ, and if the Pod's scheduling constraints (anti-affinity, taints) force it to a *different* AZ, the Pod is unschedulable forever. `WaitForFirstConsumer` defers provisioning until the scheduler has chosen a node, then provisions the disk in that node's AZ. Same outcome, Pod + disk in the same AZ, but reached deterministically.

    </details>

2. **Your Postgres StatefulSet Pod-0 was running on a node in `us-east-1a`. The node died and the Pod is now Pending with a "node affinity / volume affinity" error. What happened and what are your options?**
    <details><summary>Show answer</summary>

    The Pod's PVC is bound to an EBS volume in `us-east-1a`. The Pod can only be scheduled to a node in `us-east-1a`, and right now there is no such node (the autoscaler hasn't replaced it yet, or the AZ has zero healthy nodes). Options: (a) wait: Cluster Autoscaler/Karpenter spins up a new node in `us-east-1a` and the Pod reschedules; (b) if the AZ is actually down, you must restore from a snapshot into a different AZ: the original disk is unreachable; (c) longer-term, use a regional persistent disk on GKE, or run an operator (CloudNativePG) that handles failover by promoting a replica in a healthy AZ.

    </details>

3. **Your gp3 StorageClass sets `iops: "16000"`, but the workload stalls at about 3,000 IOPS. What do you check?**
    <details><summary>Show answer</summary>

    A gp3 volume includes a baseline of 3,000 IOPS and 125 MiB/s in the price,
    and provisioned IOPS above that baseline is billed
    ([AWS gp3 volumes](https://docs.aws.amazon.com/ebs/latest/userguide/general-purpose.html),
    checked 2026-10-31). A throttle at 3,000 suggests the provisioned value never
    reached the volume. Check the volume's provisioned IOPS in the EC2 console or
    with `describe-volumes`. Then check whether the workload is limited by
    throughput (MiB/s, set by the `throughput` parameter) rather than IOPS.

    </details>

4. **Hands-on: take a `VolumeSnapshot` of a Bookstore Postgres PVC, then provision a new PVC from that snapshot in a *different* AZ. Read the data back. What restriction did you have to plan around?**
    <details><summary>What you should see</summary>

    EBS snapshots are region-scoped (AWS: "constrained to the Region in which they were created"), so you can restore them into any AZ in the same Region. A copy takes them to another Region. That is the property that makes AZ-failure recovery work: you take a snapshot in `us-east-1a`, the AZ fails, you restore into `us-east-1b`, the new PVC's underlying volume is in `us-east-1b`, and the Pod schedules there. The pattern is the foundation for the [Part 08 ch.02](../08-day-2-operations/02-backup-and-dr.md) DR drill.

    </details>

5. **A teammate wants to share the Postgres snapshot with a staging account so that staging can restore it. The volume uses a customer-managed key. They share the snapshot with the staging account ID and nothing else. What happens, and what should they do?**
    <details><summary>Show answer</summary>

    The share is allowed, because an encrypted snapshot can be shared privately with named accounts. Staging still cannot restore from it, because AWS requires the customer-managed key to be shared with that account as well. That is a second, separate grant, so check the key policy and keep it limited to the staging account. Make sure the snapshot is never public: AWS refuses public sharing of encrypted snapshots, and a share gives the account all of the data ([AWS snapshot sharing](https://docs.aws.amazon.com/ebs/latest/userguide/ebs-modifying-snapshot-permissions.html), checked 2026-10-31).

    </details>

6. **Twelve replicas each open a pool of 10 connections to a database with
   `max_connections = 100` and the default 3 superuser slots. Does the budget
   fit? What changes with a pooler, and with a 25 percent rolling-update
   surge?**
    <details><summary>Show answer</summary>

    In steady state, 12 x 10 = 120 connections are wanted, and 100 - 3 = 97 are
    open to a non-superuser role. It does not fit. A 25 percent `maxSurge` adds
    3 Pods, so the rollout peaks at 15 x 10 = 150. A pooler
    decouples the server side from the client count: with
    `default_pool_size: "10"` the database sees at most 10 connections for each
    user and database pair, per pooler instance, however many clients connect.
    The server-side total is that 10 times the user and database pairs times
    the pooler instances, plus the pooler's own connections. That total is not
    capped unless `max_db_connections` is set, and its default 0 means
    unlimited \[[6]\]. In the lab, 32 client connections held 3 server connections
    for `app`, plus 3 of the pooler's own.

    </details>

7. **The client that read its password into an environment variable failed 34
   of 35 attempts after a change. The client that rereads the mounted file
   failed for about a minute or more. Why does the first never recover, and
   why does the second fail at all?**
    <details><summary>Show answer</summary>

    An environment variable is set when the process starts, so the process keeps
    the old value until it restarts. The lab's env reader passed again only
    after a restart. The file reader reads the file each time, so it can pick up
    the new password. A Secret volume updates only after the kubelet's sync
    delay, so until then the file still holds the old password and logins fail.
    The client's fix is to reread on an authentication failure and back off
    while the file catches up.

    </details>

8. **A connection string says `sslmode=prefer`, and the provider's CA bundle is
   on disk. What does the client verify, and which setting gives protection
   against a man in the middle?**
    <details><summary>Show answer</summary>

    Nothing that stops a man in the middle. `prefer` tries SSL first and falls
    back to plaintext when the SSL attempt fails. The lab's `prefer` run with a
    wrong CA file connected with `ssl=false`. For protection, use
    `sslmode=verify-full` with `sslrootcert` set to the root CA file. That checks
    the chain, and it checks that the host name matches the certificate.

    </details>

## Further reading

- **Rosso et al., _Production Kubernetes_, ch.4: Container Storage** (CSI in
  production, provisioning at scale, cloud disk operational concerns, and the
  storage side of the backup posture).
- **Lukša, _Kubernetes in Action_ 2e, ch.8: Persisting data in
  PersistentVolumes** (PV/PVC, StorageClasses, dynamic provisioning, access
  modes: the model the cloud CSI driver implements).
- Official: Amazon EBS CSI driver
  <https://docs.aws.amazon.com/eks/latest/userguide/ebs-csi.html>, GKE
  [persistent volumes / PD CSI][gke-pv],
  Azure Disk/Files CSI
  <https://learn.microsoft.com/en-us/azure/aks/csi-storage-drivers>, and the
  Kubernetes VolumeSnapshot docs
  <https://kubernetes.io/docs/concepts/storage/volume-snapshots/>.
- Cited in this chapter, checked 2026-10-31 except the GKE encryption-key and
  Filestore tier pages (2026-11-04): EBS CSI driver parameters
  <https://github.com/kubernetes-sigs/aws-ebs-csi-driver/blob/master/docs/parameters.md>;
  AWS EBS encryption
  <https://docs.aws.amazon.com/ebs/latest/userguide/ebs-encryption.html>; AWS
  EBS snapshot sharing
  <https://docs.aws.amazon.com/ebs/latest/userguide/ebs-modifying-snapshot-permissions.html>;
  AWS gp3 volumes
  <https://docs.aws.amazon.com/ebs/latest/userguide/general-purpose.html>; GKE
  customer-managed encryption keys
  <https://docs.cloud.google.com/kubernetes-engine/docs/how-to/using-cmek>; GCP
  customer-managed encryption keys for disks
  <https://docs.cloud.google.com/compute/docs/disks/customer-managed-encryption>;
  AKS customer-managed keys
  <https://learn.microsoft.com/en-us/azure/aks/azure-disk-customer-managed-keys>;
  Azure server-side encryption of managed disks
  <https://learn.microsoft.com/en-us/azure/virtual-machines/disk-encryption>;
  Filestore service tiers
  <https://docs.cloud.google.com/filestore/docs/service-tiers>.
- Lab 10.05 sources for sections 7 to 11, each checked 2026-12-21. The
  bracketed numbers in those sections link to these pages:
  - [RDS IAM database authentication][1]
  - [RDS Proxy][7]
  - [RDS SSL/TLS][15]
  - [RDS PostgreSQL SSL][18]
  - [RDS Multi-AZ failover][12]
  - [Cloud SQL on GKE][3]
  - [Cloud SQL Auth Proxy][13] and its [README][proxy-readme]
  - [Cloud SQL IAM logins][2]
  - [Cloud SQL server CA][17]
  - [Entra authentication for Azure Database for PostgreSQL][19]
  - [Azure Database for PostgreSQL TLS][16]
  - [libpq SSL support][20]
  - [libpq connection parameters][21]
  - [PostgreSQL connection settings][5]
  - [PgBouncer configuration][6]
  - [CloudNativePG connection pooling][14]
  - [CloudNativePG certificates][22]
  - [CloudNativePG declarative role management][11]
  - [Kubernetes sidecar containers][4]
  - [Kubernetes Secrets][8]
  - [External Secrets ExternalSecret API][10]
  - [Secrets Manager rotation strategies][9]

[efs-ap]: https://docs.aws.amazon.com/efs/latest/ug/efs-access-points.html
[fs-access]: https://docs.cloud.google.com/filestore/docs/access-control
[az-files-net]: https://learn.microsoft.com/en-us/azure/storage/files/storage-files-networking-overview
[fs-tiers]: https://docs.cloud.google.com/filestore/docs/service-tiers
[gke-pv]: https://docs.cloud.google.com/kubernetes-engine/docs/concepts/persistent-volumes
[gke-pd-csi]: https://docs.cloud.google.com/kubernetes-engine/docs/how-to/persistent-volumes/gce-pd-csi-driver
[lab-transcript]: ../examples/security-lab/evidence/10-05.txt
[lab-script]: ../examples/security-lab/labs/10-05-db.sh
[sec-7]: #7-what-the-client-is-handed-tokens-a-proxy-a-ca
[step-12]: ../08-day-2-operations/07-database-recovery-with-cloudnativepg.md#step-12-a-writer-through-the-read-write-service-then-a-switchover
[step-13]: ../08-day-2-operations/07-database-recovery-with-cloudnativepg.md#step-13-a-failover-with-the-primary-pod-deleted
[ch-03-02]: ../03-config-and-storage/02-secrets.md
[ch-01-01-s3]: ../01-core-workloads/01-pods.md#3-add-a-logging-sidecar-the-modern-way-native-sidecar
[step-14]: ../08-day-2-operations/07-database-recovery-with-cloudnativepg.md#step-14-a-pooler-in-front-of-the-read-write-service
[ch-11-05]: ../11-advanced-production-patterns/05-secrets-at-scale.md
[ch-15-05]: ../15-day-to-day-production-ops/05-production-secrets-vault-eso.md
[ch-02-08]: ../02-networking/08-grpc-streaming-and-gateway-resilience.md
[proxy-readme]: https://github.com/GoogleCloudPlatform/cloud-sql-proxy/blob/main/README.md
[proxy-root]: https://github.com/GoogleCloudPlatform/cloud-sql-proxy/blob/v2.28.3/cmd/root.go
[proxy-example]: https://github.com/GoogleCloudPlatform/cloud-sql-proxy/blob/v2.28.3/examples/k8s-health-check/proxy_with_http_health_check.yaml
[1]: https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/UsingWithRDS.IAMDBAuth.html
[2]: https://docs.cloud.google.com/sql/docs/postgres/iam-logins
[3]: https://docs.cloud.google.com/sql/docs/postgres/connect-kubernetes-engine
[4]: https://kubernetes.io/docs/concepts/workloads/pods/sidecar-containers/
[5]: https://www.postgresql.org/docs/18/runtime-config-connection.html
[6]: https://www.pgbouncer.org/config.html
[7]: https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/rds-proxy.html
[8]: https://kubernetes.io/docs/concepts/configuration/secret/
[9]: https://docs.aws.amazon.com/secretsmanager/latest/userguide/rotation-strategy.html
[10]: https://external-secrets.io/latest/api/externalsecret/
[11]: https://cloudnative-pg.io/docs/1.31/declarative_role_management/
[12]: https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/Concepts.MultiAZ.Failover.html
[13]: https://docs.cloud.google.com/sql/docs/postgres/sql-proxy
[14]: https://cloudnative-pg.io/docs/1.31/connection_pooling/
[15]: https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/UsingWithRDS.SSL.html
[16]: https://learn.microsoft.com/en-us/azure/postgresql/flexible-server/concepts-networking-ssl-tls
[17]: https://docs.cloud.google.com/sql/docs/postgres/configure-ssl-instance
[18]: https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/PostgreSQL.Concepts.General.SSL.html
[19]: https://learn.microsoft.com/en-us/azure/postgresql/flexible-server/security-entra-configure
[20]: https://www.postgresql.org/docs/18/libpq-ssl.html
[21]: https://www.postgresql.org/docs/18/libpq-connect.html
[22]: https://cloudnative-pg.io/docs/1.31/certificates/
