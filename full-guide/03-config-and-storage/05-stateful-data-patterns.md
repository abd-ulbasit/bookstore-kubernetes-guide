# 05: Stateful data patterns

> The harder questions persistent storage forces: VolumeSnapshot
> backup/restore & clones; **should you run a database on Kubernetes at all?**
> (managed RDS/Cloud SQL vs. an operator vs. a DIY StatefulSet: failure
> domains, backups, failover, PITR); the **operator pattern** as the real
> answer for stateful; data gravity & migration; quorum/replicas: applied with
> the Bookstore's snapshot manifests, a restore Pod, a credential rotation
> drill, and an explicit production recommendation. Section 7 runs a Valkey
> primary with Sentinel and measures the writes a failover loses.

**Estimated time:** ~25 min read · ~80 min hands-on

**Prerequisites:** [Part 03 ch.04](04-persistent-storage.md): the PV/PVC mechanics being applied · [Part 01 ch.05](../01-core-workloads/05-statefulsets.md): the StatefulSet running the data tier · [Part 03 ch.02](02-secrets.md): the `db-credentials` Secret

**You'll know after this:**

- take and restore a VolumeSnapshot for a Bookstore Postgres clone
- restrict who can create snapshots and clones, and see why PVC RBAC alone is
  not enough
- rotate a database password after a restore and confirm the old one is refused
- compare managed DB (RDS/Cloud SQL), an operator, and a DIY StatefulSet on
  failure domains, backup, failover, PITR
- articulate the operator pattern as the real answer for stateful
- reason about data gravity and migration cost
- make and justify a production stateful-on-Kubernetes recommendation
- run a Valkey primary with Sentinel and measure the seconds with no writable
  primary, the writes lost in a partition, and the cost of
  `min-replicas-to-write`

<!-- tags: storage, stateful, operators, cnpg, backups, snapshot-restore, rbac, credentials, valkey, sentinel, failover -->

## Why this exists

[ch.04](04-persistent-storage.md) made Postgres's data **durable across Pod
restarts**. Durable is necessary but nowhere near sufficient for a database in
production. A bound PV survives a reschedule; it does **not** give you: a
**backup** (a deleted/corrupted table is gone on every replica and every
snapshot-of-the-corruption), **failover** (one Postgres Pod is still a single
point of failure regardless of the StatefulSet,
[Part 01 ch.05](../01-core-workloads/05-statefulsets.md)), **point-in-time
recovery**, safe **version upgrades**, or **replication topology**. A
StatefulSet gives identity + storage + ordering: the *plumbing*, not the
*operational behavior of a database*.

A copy adds a second problem. A snapshot or a clone is another copy of the
data, and another copy is another way to read it. A restore also brings back
whatever the database held on the day the copy was taken, including the
password hashes it checked logins against that day.

This chapter is the honest conclusion of Part 03: persistent storage lets you
run stateful workloads, and the **right question is whether you should**, and
if so **how**. The answers are a small decision space (**managed database**,
**operator**, or **DIY StatefulSet**), plus the **operator pattern** as the
mechanism that encodes database operations as software. This is the
[Stateful Service](#further-reading) pattern taken to its production
conclusion; the operator mechanism itself is
[Part 08 ch.05](../08-day-2-operations/05-operators-and-crds.md).

## Mental model

Running stateful data on Kubernetes is **a build-vs-buy decision about
operational burden**, not a YAML problem:

- **Storage durability ≠ data safety.** A PV/snapshot faithfully preserves
  whatever you have, *including corruption and a `DROP TABLE`*. **Backups are
  a separate, logical concern** (snapshots are crash-consistent point copies;
  `pg_dump`/WAL archiving are logical/PITR) and **untested backups don't
  exist**.
- **A copy inherits the data's sensitivity.** A snapshot, a clone or a dump
  holds the rows, the credential hashes and anything else the database stored.
  It needs the same access rules as the original, and those rules live on
  different objects: `volumesnapshots`, PVC creation, and Pod creation, which
  can mount the volume directly.
- **A StatefulSet is plumbing, not a DBA.** Identity/storage/ordering: yes;
  failover, replication, PITR, safe upgrades: **no**. That logic has to come
  from *somewhere*: a human runbook (fragile), an **operator** (software that
  encodes it), or a **managed service** (someone else's operator + SLA).
- **The decision space is three options:** **Managed** (RDS/Cloud SQL/Azure
  Database: least operational burden, a cloud bill, less control);
  **Operator** in-cluster (CloudNativePG, Zalando, Crunchy, Strimzi for Kafka:
  the operator runs the DBA logic; you own the cluster); **DIY StatefulSet**
  (you are the DBA: almost never the right answer for primary data).
- **Data gravity is real.** State is the hardest thing to move; the storage
  decision constrains your cluster, cloud, and DR for years. Decide it
  deliberately, early.

So: the Bookstore's teaching Postgres StatefulSet is correct *for learning the
primitives* and explicitly **not** what you'd run in production for real
customer data, and this chapter says exactly what you would.

## Threats and controls

Every copy of the data is a second door, and a restore reopens old credentials.
The table lists the threats specific to this topic. Rows 1 and 4 are run in
steps 2 and 5 of the hands-on section that follows, and rows 7 and 8 in
section 7 (7d and 7e, and 7c). Rows 2, 3, 5 and 6 are design
rules with citations; the hands-on does not run them.

| Threat | Control taught here | Goes deeper |
|---|---|---|
| A snapshot is a read path around the PVC: whoever can create a `VolumeSnapshot` holds a copy they can mount | A Role for the snapshot job only, with `get`, `list` and `create` on `volumesnapshots` (run in step 2) | [05.01](../05-security/01-authn-authz-rbac.md) |
| A clone is a read path too: a PVC whose `dataSource` is another PVC copies the claim, and the snapshot rule does not stop it | Grant `create` on PVCs to the restore runbook, not to workloads (cited, not run) | [05.01](../05-security/01-authn-authz-rbac.md) |
| Creating Pods in a namespace reaches the PersistentVolumes that Pods mount, so no snapshot rule closes that door | Keep Pod creation and `pods/exec` to the workloads that need them (cited, not run) | [01.01 baseline](../01-core-workloads/01-pods.md#baseline-service-account); [05.01](../05-security/01-authn-authz-rbac.md); [RBAC good practices](https://kubernetes.io/docs/concepts/security/rbac-good-practices/) |
| A restore brings back the password the database held when the copy was taken, and the old one still logs in | Rotate the role password inside the restored database, then check the old password is refused (step 5, as a stand-in: the snapshot case itself was not run) | [03.02](02-secrets.md) for the Secret; rotation through an external store: [11.05](../11-advanced-production-patterns/05-secrets-at-scale.md) and [15.05](../15-day-to-day-production-ops/05-production-secrets-vault-eso.md) |
| A snapshot or dump holds credential hashes and any secret the app kept in the data | Treat every copy as secret-bearing: restricted access, volume encryption where the StorageClass sets it, copies kept off the cluster | [08.02](../08-day-2-operations/02-backup-and-dr.md) for backups; volume encryption is a StorageClass property, [03.04](04-persistent-storage.md); etcd encryption, [05.04](../05-security/04-secrets-and-cluster-hardening.md) |
| One Postgres Pod is a single point of data loss | A managed database, or an operator that runs failover, backup and PITR | [08.05](../08-day-2-operations/05-operators-and-crds.md) |
| A primary fails over while a client keeps writing to the old one, and the writes it took alone are lost (run in 7d) | Limit the loss to a window with `min-replicas-to-write` (7e; the window is bounded, not removed, see 7f), treat refused writes as a signal, and retry on error | [section 7](#7-valkey-with-sentinel-failover-loss-and-bounded-loss) |
| A Service selects one Pod by ordinal, so after a failover it keeps routing to a replica (run in 7c) | Clients ask Sentinel for the primary and check `ROLE`; a Service follows labels, not roles | [7c](#7c-a-service-that-points-at-ordinal-0); [02.02](../02-networking/02-services.md) |

## Diagrams

### Decision: managed DB vs. operator vs. DIY StatefulSet (Mermaid)

```mermaid
flowchart TD
    start([Need to run stateful data<br/>e.g. Postgres for Bookstore])
    q1{On a cloud with a<br/>managed offering that fits<br/>RDS / Cloud SQL / Azure DB?}
    q2{Hard requirement to run<br/>IN-cluster?  data-residency,<br/>cost, no managed option,<br/>edge / air-gapped}
    q3{A mature operator exists<br/>for this engine?<br/>CloudNativePG, Zalando,<br/>Crunchy, Strimzi…}
    managed["MANAGED SERVICE [RECOMMENDED] default for primary data<br/>backups/failover/PITR/upgrades = provider's SLA<br/>(reach it via ExternalName; app is just a Deployment)"]
    operator["OPERATOR in-cluster [OK]<br/>operator encodes failover/backup/PITR/upgrade<br/>(CloudNativePG etc.) — you own the cluster"]
    diy["DIY StatefulSet [WARN] AVOID for primary data<br/>you are the DBA: manual failover/backup/PITR<br/>(teaching/dev/ephemeral only — Bookstore today)"]

    start --> q1
    q1 -- yes --> managed
    q1 -- no --> q2
    q2 -- "no (managed is fine)" --> managed
    q2 -- yes --> q3
    q3 -- yes --> operator
    q3 -- "no" --> diy
    note["Bookstore guide = DIY StatefulSet to TEACH the primitives.<br/>Production recommendation: managed, or CloudNativePG operator."]
    diy -.-> note
```

### Snapshot, restore and rotation timeline (ASCII)

```
 t0  steady state            postgres-0  ──mounts──►  PVC data-postgres-0  ─► PV
 ───────────────────────────────────────────────────────────────────────────────
 t1  take snapshot           VolumeSnapshot postgres-snap-0  ◄─ source: PVC
                             (CSI CreateSnapshot; status.readyToUse=true)
 t2  disaster                bad migration / DROP TABLE / volume corruption
 t3  provision from snap     new PVC  data-postgres-restore
                                 spec.dataSource: VolumeSnapshot postgres-snap-0
 t4  bring DB up on restore  point a fresh postgres at data-postgres-restore,
                             verify rows, then cut traffic over
 t5  rotate after restore    ALTER ROLE inside the restored DB; the old
                             password is refused; apps roll to the new one
 ───────────────────────────────────────────────────────────────────────────────
  Snapshot = crash-consistent POINT copy (not PITR; not logical). It restores
  state AS OF t1, including anything wrong that already existed at t1, and the
  credentials that existed at t1. Logical/PITR (pg_dump + WAL archiving / an
  operator) covers the t1→t2 gap.
```

## Hands-on with the Bookstore

**Assumed working directory: the guide repo root (`full-guide/`).** Requires
the Postgres StatefulSet ([ch.04](04-persistent-storage.md), Secret-backed
[ch.02](02-secrets.md)) so PVC `data-postgres-0` exists.

**Tier A (kind).** The recorded run is in
[`examples/security-lab/evidence/03-05.txt`](../examples/security-lab/evidence/03-05.txt),
made by [`examples/security-lab/labs/03-05.sh`](../examples/security-lab/labs/03-05.sh).
The commands below use the `bookstore` namespace. The recorded run used the
scratch namespace `p03-05-stateful` with the same files, so that name appears in
some of the messages shown. Run this only against a cluster you own.

Section 7 is a second recording, made by
[`examples/security-lab/labs/03-05-valkey.sh`](../examples/security-lab/labs/03-05-valkey.sh)
and kept as steps 10a to 10h of the same evidence file. It ran on a
GitHub-hosted runner with a one-node kind cluster, and step 10g measures its
footprint: about 0.7 GiB for the node with the six Valkey and Sentinel Pods.

**Start here directly.** From the repository root, `make lab-start CH=03.05`
brings a local kind cluster to step 1
([how it works](../examples/labs/README.md)). Section 7 does not need it: its
script makes and removes its own namespace in the same cluster.

### 1. Start the data tier under restricted

The Postgres StatefulSet from ch.04 holds the data. Its manifest already
carries the baseline, so check that it does instead of trusting it:

```sh
kubectl apply -f examples/bookstore/raw-manifests/20-postgres-statefulset.yaml
kubectl rollout status statefulset/postgres -n bookstore
```

<!-- gate: output -->
```text
Waiting for statefulset spec update to be observed...
Waiting for 1 pods to be ready...
Waiting for 1 pods to be ready...
partitioned roll out complete: 1 new pods have been updated...
```

```sh
kubectl get pod postgres-0 -n bookstore
```

<!-- gate: output -->
```text
NAME         READY   STATUS    RESTARTS   AGE
postgres-0   1/1     Running   0          80s
```

```sh
kubectl get pod postgres-0 -n bookstore -o jsonpath='{.spec.serviceAccountName}{" automount="}{.spec.automountServiceAccountToken}'; echo
```

<!-- gate: output -->
```text
postgres-sa automount=false
```

```sh
kubectl get pod postgres-0 -n bookstore -o jsonpath='{.spec.securityContext}'; echo
```

<!-- gate: output -->
```text
{"fsGroup":999,"fsGroupChangePolicy":"OnRootMismatch","runAsGroup":999,"runAsNonRoot":true,"runAsUser":999,"seccompProfile":{"type":"RuntimeDefault"}}
```

```sh
kubectl get pod postgres-0 -n bookstore -o jsonpath='{.spec.containers[0].securityContext}'; echo
```

<!-- gate: output -->
```text
{"allowPrivilegeEscalation":false,"capabilities":{"drop":["ALL"]},"readOnlyRootFilesystem":true}
```

The pod-level fields are the baseline's. The official image runs as the
`postgres` user, UID and GID 999, so the Pod says so and does not start as
root. `fsGroup: 999` and `fsGroupChangePolicy: OnRootMismatch` are the fields
the Bookstore's StatefulSet sets for its volume. What `fsGroup` does on this
kind volume is measured in [03.04](04-persistent-storage.md#fsgroup). The
[run-as baseline](../01-core-workloads/01-pods.md#baseline-run-as) and the
[`fsGroup` baseline](../01-core-workloads/01-pods.md#baseline-fsgroup) explain
the fields.

Now the root filesystem. Postgres writes only where the manifest mounts an
`emptyDir` or the data PVC:

```sh
kubectl exec -n bookstore postgres-0 -- sh -c 'touch /usr/local/bin/x; echo "exit=$?"; touch /tmp/x && echo "tmp: writable"'
```

<!-- gate: output -->
```text
touch: cannot touch '/usr/local/bin/x': Read-only file system
exit=1
tmp: writable
```

The first write is refused, which is the control working. The second succeeds
because `/tmp` is an `emptyDir`, as the baseline requires for every writable
path.

The password reaches the container as an environment variable. The manifest
takes `POSTGRES_USER`, `POSTGRES_PASSWORD` and `POSTGRES_DB` from the
`db-credentials` Secret one key at a time, and this command lists only the
variable names:

```sh
kubectl exec -n bookstore postgres-0 -- sh -c 'env | cut -d= -f1 | grep -E "^(POSTGRES_|PGDATA)" | sort'
```

<!-- gate: output -->
```text
PGDATA
POSTGRES_DB
POSTGRES_PASSWORD
POSTGRES_USER
```

The official image also reads the password from a file: `POSTGRES_PASSWORD_FILE`
is listed in its documentation as supported for `POSTGRES_PASSWORD`,
`POSTGRES_USER`, `POSTGRES_DB` and `POSTGRES_INITDB_ARGS` ([docker-library
postgres](https://github.com/docker-library/docs/blob/master/postgres/README.md)).
A file keeps the value out of the environment, which `kubectl exec` and the
Pod spec both show. This manifest still uses environment variables, because the
Bookstore example tree is shared and this chapter reuses it unchanged. It lists
the three keys one by one, not with `envFrom`, because the same Secret also
holds the broker login and the database has no use for it. Step 4 uses the
file form. The Go services cannot take the file form at all: they read
`DB_DSN` from the environment, and [03.02](02-secrets.md) covers that gap.

Confirm that the database answers, through the local socket:

```sh
kubectl exec -n bookstore postgres-0 -- sh -c 'psql -U bookstore -d bookstore -tAc "select 1"'
```

<!-- gate: output -->
```text
1
```

### 2. Narrow the snapshot path with RBAC

A snapshot is created by a `VolumeSnapshot` object, and creating one is an API
call like any other, so RBAC decides who can make one. Give the job that takes
snapshots its own ServiceAccount and a Role with three verbs and nothing more.
There is no `update`, `patch` or `delete`: retention is a separate decision,
and it should not sit with the job that writes the copies.

```yaml
apiVersion: v1
kind: ServiceAccount
metadata:
  name: snapshot-job
  namespace: bookstore
automountServiceAccountToken: false   # the Pod that runs the job turns it on
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: snapshotter
  namespace: bookstore
rules:
  - apiGroups: ["snapshot.storage.k8s.io"]
    resources: ["volumesnapshots"]
    verbs: ["get", "list", "create"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: snapshot-job
  namespace: bookstore
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: Role
  name: snapshotter
subjects:
  - kind: ServiceAccount
    name: snapshot-job
    namespace: bookstore
```

Save the three objects as `snapshot-job-rbac.yaml` and apply them. The
`Forbidden` and `NotFound` answers below depend on this apply:

```sh
kubectl apply -f snapshot-job-rbac.yaml
```

<!-- gate: output -->
```text
serviceaccount/snapshot-job created
role.rbac.authorization.k8s.io/snapshotter created
rolebinding.rbac.authorization.k8s.io/snapshot-job created
```

`resourceNames` cannot narrow the `create` verb. The Kubernetes RBAC reference
states that "for create, this limitation is because the name of the new object
may not be known at authorization time"
([RBAC reference](https://kubernetes.io/docs/reference/access-authn-authz/rbac/#referring-to-resources)).
The guard is the subject list: only `snapshot-job` holds the rule, and nothing
else in the namespace is bound to it.

The workload identities in this namespace must be refused. This request runs as
the Postgres ServiceAccount, which has no binding for snapshots. `kubectl get
--raw` sends the request straight to the API server, so the answer comes from
RBAC:

```sh
kubectl get --raw /apis/snapshot.storage.k8s.io/v1/namespaces/bookstore/volumesnapshots \
  --as=system:serviceaccount:bookstore:postgres-sa
```

<!-- gate: output -->
```text
Error from server (Forbidden): volumesnapshots.snapshot.storage.k8s.io is forbidden: User "system:serviceaccount:p03-05-stateful:postgres-sa" cannot list resource "volumesnapshots" in API group "snapshot.storage.k8s.io" in the namespace "p03-05-stateful"
```

The same request as the job's identity gets past RBAC and stops at
`NotFound`, because this cluster does not serve the snapshot API yet:

```sh
kubectl get --raw /apis/snapshot.storage.k8s.io/v1/namespaces/bookstore/volumesnapshots \
  --as=system:serviceaccount:bookstore:snapshot-job
```

<!-- gate: output -->
```text
Error from server (NotFound): the server could not find the requested resource
```

The two answers differ for a reason. `Forbidden` is RBAC refusing the request.
`NotFound` is RBAC allowing it and the API server having no such resource.

### 3. The snapshot and the restore claim: refused on a stock kind cluster

A `VolumeSnapshot` needs more than RBAC. The upstream volume snapshot
documentation says that "`VolumeSnapshot` support is only available for CSI
drivers", and that the CRDs and the snapshot controller "are the responsibility
of the Kubernetes distribution"
([volume snapshots](https://kubernetes.io/docs/concepts/storage/volume-snapshots/)).
kind's default `local-path` provisioner is not a CSI snapshot driver, and this
cluster has no snapshot CRDs. So the snapshot itself cannot be created here.
A kind cluster can run snapshots once it has the CRDs, the snapshot controller
and a CSI driver that supports them.
[03.06](06-csi-snapshots-and-storage-failures.md) installs the three and runs
snapshot, restore and clone with the `csi-driver-host-path` driver. The
manifests below are still worth reading, and
applying them shows the refusal that a stock kind cluster gives:

```sh
kubectl apply -f - < examples/bookstore/raw-manifests/18-postgres-snapshot.yaml
```

<!-- gate: output -->
```text
resource mapping not found for name: "bookstore-csi-snapclass" namespace: "" from "STDIN": no matches for kind "VolumeSnapshotClass" in version "snapshot.storage.k8s.io/v1"
ensure CRDs are installed first
resource mapping not found for name: "postgres-snap-0" namespace: "p03-05-stateful" from "STDIN": no matches for kind "VolumeSnapshot" in version "snapshot.storage.k8s.io/v1"
ensure CRDs are installed first
```

The restore is a new PVC whose `dataSource` names the snapshot. On a cluster
with a snapshot-capable CSI driver, this claim is the runbook's first step.
Apply it here as well, and watch what the cluster does with it:

```sh
kubectl apply -f - <<'EOF'
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: data-postgres-restore
  namespace: bookstore
spec:
  accessModes: ["ReadWriteOnce"]
  resources:
    requests:
      storage: 1Gi                 # at least the snapshot's size
  dataSource:
    name: postgres-snap-0
    kind: VolumeSnapshot
    apiGroup: snapshot.storage.k8s.io
EOF
kubectl get pvc data-postgres-restore -n bookstore
```

<!-- gate: output -->
```text
persistentvolumeclaim/data-postgres-restore created
```

<!-- gate: output -->
```text
NAME                    STATUS    VOLUME   CAPACITY   ACCESS MODES   STORAGECLASS   VOLUMEATTRIBUTESCLASS   AGE
data-postgres-restore   Pending                                      standard       <unset>                 1s
```

On this cluster the API server accepted the claim, although the snapshot kind
it names is not served. The claim then sat in `Pending`, and the apply reported
no error. `Pending` does not show that the snapshot was refused. kind's
`standard` class uses `WaitForFirstConsumer` ([03.04](04-persistent-storage.md)
shows the class), so a claim stays `Pending` until a Pod that uses it is
scheduled. Step 4 shows the same `Pending` state on a claim without
`dataSource`, and then gives that claim a Pod.

Not run here, and cited instead:

- **Snapshot readiness and the restored data.** `status.readyToUse` and the
  rows read back after a restore need a snapshot-capable driver. The upstream
  page is the reference for the fields, and
  [03.06](06-csi-snapshots-and-storage-failures.md) runs a snapshot to
  `readyToUse` on kind.
- **Clones.** A PVC whose `dataSource` is a PVC copies the claim, and the
  source must be in the same namespace
  ([PVC data sources](https://kubernetes.io/docs/concepts/storage/volume-pvc-datasource/)).
  It needs a CSI driver with cloning support, which kind's provisioner does not
  have. [03.06](06-csi-snapshots-and-storage-failures.md) runs a clone with a
  driver that does.
- **Volume encryption.** Whether a volume is encrypted is a property of the
  StorageClass and the disk behind it. [03.04](04-persistent-storage.md)
  covers the StorageClass. kind does not encrypt its local volumes, so there is
  nothing to show here.

### 4. Restore into a Pod under restricted

The restored volume needs a database process. This Pod is the restore's
database, and it carries the baseline. It is a bare Pod, not a StatefulSet Pod,
and it differs from the `20-` Pod in these ways:

- the password comes from a file (`POSTGRES_PASSWORD_FILE`), not `envFrom`;
- the Secret is mounted as a volume, from a scratch Secret (below);
- it sets no `fsGroupChangePolicy`, so the field from step 1 is absent;
- it has no startup or liveness probe, and no CPU limit (`20-` sets 500m);
- it has no `priorityClassName`, toleration or node affinity.

On a cluster with a snapshot-capable driver, the claim from step 3 is this
Pod's volume. On kind, the Pod uses the same claim without `dataSource`.
Replace the claim from step 3 with it:

```sh
kubectl delete pvc data-postgres-restore -n bookstore
kubectl apply -f - <<'EOF'
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: data-postgres-restore
  namespace: bookstore
spec:
  accessModes: ["ReadWriteOnce"]
  resources:
    requests:
      storage: 1Gi
EOF
```

<!-- gate: output -->
```text
persistentvolumeclaim "data-postgres-restore" deleted from p03-05-stateful namespace
```

<!-- gate: output -->
```text
persistentvolumeclaim/data-postgres-restore created
```

The claim stays `Pending` until a Pod uses it, and its events name the reason:

```sh
kubectl get pvc data-postgres-restore -n bookstore
kubectl describe pvc data-postgres-restore -n bookstore | sed -n '/^Events:/,$p'
```

<!-- gate: output -->
```text
NAME                    STATUS    VOLUME   CAPACITY   ACCESS MODES   STORAGECLASS   VOLUMEATTRIBUTESCLASS   AGE
data-postgres-restore   Pending                                      standard       <unset>                 1s
```

<!-- gate: output -->
```text
Events:
  Type    Reason                Age   From                         Message
  ----    ------                ----  ----                         -------
  Normal  WaitForFirstConsumer  1s    persistentvolume-controller  waiting for first consumer to be created before binding
```

The Pod reads its password from a scratch copy of the Secret. That keeps the
rotation in step 5 away from the `db-credentials` Secret, which `postgres-0`
and the apps read. Apply the same manifest with only its name changed. The
values it carries are the DEMO-ONLY literals from `16-db-credentials.yaml`,
the broker login included. That is acceptable on this throwaway cluster and
nowhere else:

```sh
sed -e 's/name: db-credentials$/name: db-credentials-restore/' \
  examples/bookstore/raw-manifests/16-db-credentials.yaml | kubectl apply -f -
```

<!-- gate: output -->
```text
secret/db-credentials-restore created
```

Save the Pod below as `postgres-restore.yaml`. Its volume is the claim above.

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: postgres-restore
  namespace: bookstore
  labels:
    app: postgres-restore
    app.kubernetes.io/part-of: bookstore
spec:
  serviceAccountName: postgres-sa
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 999
    runAsGroup: 999
    fsGroup: 999
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: postgres
      image: postgres@sha256:1beaa3084eee2676f20a9cd9928f0bf2c5bf674f8e49f81017912183d377c61c  # postgres:16
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
      env:
        - name: POSTGRES_USER
          value: bookstore
        - name: POSTGRES_DB
          value: bookstore
        - name: POSTGRES_PASSWORD_FILE
          value: /run/secrets/db/password
        - name: PGDATA
          value: /var/lib/postgresql/data/pgdata
      readinessProbe:
        exec:
          command: ["pg_isready", "-h", "/var/run/postgresql", "-U", "bookstore", "-d", "bookstore"]
        periodSeconds: 5
      resources:
        requests:
          cpu: 100m
          memory: 256Mi
        limits:
          memory: 512Mi
      volumeMounts:
        - name: data
          mountPath: /var/lib/postgresql/data
        - name: run
          mountPath: /var/run/postgresql
        - name: tmp
          mountPath: /tmp
        - name: db-password
          mountPath: /run/secrets/db
          readOnly: true
  volumes:
    - name: data
      persistentVolumeClaim:
        claimName: data-postgres-restore
    - name: run
      emptyDir:
        sizeLimit: 8Mi
    - name: tmp
      emptyDir:
        sizeLimit: 32Mi
    - name: db-password
      secret:
        secretName: db-credentials-restore
        defaultMode: 0440
        items:
          - key: POSTGRES_PASSWORD
            path: password
```

```sh
kubectl apply -f postgres-restore.yaml
```

```sh
kubectl wait --for=condition=Ready pod/postgres-restore -n bookstore --timeout=900s
```

<!-- gate: output -->
```text
pod/postgres-restore condition met
```

```sh
kubectl get pod postgres-restore -n bookstore
```

<!-- gate: output -->
```text
NAME               READY   STATUS    RESTARTS   AGE
postgres-restore   1/1     Running   0          118s
```

The claim is bound now, because the Pod that uses it has been scheduled:

```sh
kubectl get pvc data-postgres-restore -n bookstore
```

<!-- gate: output -->
```text
NAME                    STATUS   VOLUME                                     CAPACITY   ACCESS MODES   STORAGECLASS   VOLUMEATTRIBUTESCLASS   AGE
data-postgres-restore   Bound    pvc-e0e46b1c-5c54-4db7-8c13-88ddaaef39ce   1Gi        RWO            standard       <unset>                 2m
```

The readiness probe asks Postgres over the socket. `Ready` therefore means the
socket answered. It does not mean TCP is open, and step 5 shows the difference.
Now check the identity and the mount:

```sh
kubectl exec -n bookstore postgres-restore -- sh -c 'id; ls -l /run/secrets/db/; touch /run/secrets/db/x; echo "exit=$?"'
```

<!-- gate: output -->
```text
uid=999(postgres) gid=999(postgres) groups=999(postgres),101(ssl-cert)
total 0
lrwxrwxrwx 1 root postgres 15 Oct 31 00:56 password -> ..data/password
touch: cannot touch '/run/secrets/db/x': Read-only file system
exit=1
```

The process runs as UID 999, and the Secret mount refuses writes because it is
`readOnly`. The `ls` line shows the usual layout of a Secret volume: `password`
is a symlink into the volume's `..data` directory. The read itself is proven in
step 5, where the same UID 999 process opens the file.

`POSTGRES_PASSWORD_FILE` points at the mounted file, so the value never enters
the container's environment. The Secret volume lists one key, so the Pod sees
only the password and not the user name beside it. The `defaultMode: 0440` and
`fsGroup: 999` settings work as they do for any Secret volume, which
[03.03](03-volumes.md) covers. Kubernetes stores a Secret volume in a `tmpfs`,
"so that the confidential data is not written to durable storage"
([Secrets](https://kubernetes.io/docs/concepts/configuration/secret/)).

`PGDATA` must match the path the data directory lives at. On a snapshot-capable
driver the restored volume holds the source's `pgdata/` directory, and a
different `PGDATA` would start an empty cluster beside it. On kind the volume is
empty, so the Pod creates `pgdata/` at this path itself.

### 5. Rotate the password after a restore

This step is a stand-in for the restore case. A real restore brings back the
database as its snapshot held it, password included. This cluster cannot
produce that case, because the snapshot CRDs are not installed, so the volume
here is a fresh, empty PVC. The restore Pod ran `initdb` on its first start,
with the value its scratch Secret held then. The official image reads
`POSTGRES_PASSWORD` only at that point. The steps below change the Secret
afterwards and show the same rule: the database keeps the value it was created
with. The snapshot case itself was not run.

The upstream notes say the Docker-specific variables "will only have an effect
if you start the container with a data directory that is empty". A restored
volume is not empty, so the same rule should apply there
([docker-library postgres](https://github.com/docker-library/docs/blob/master/postgres/README.md)).

The Pod reads its password from `db-credentials-restore`. The shared
`db-credentials` Secret, which `postgres-0` and the apps read, is not changed
by any step in this section.

Three details make the checks honest. First, the stock `pg_hba.conf` trusts the
local socket and the loopback addresses, and asks for a password only for every
other address. The recorded run shows the file:

```sh
kubectl exec -n bookstore postgres-restore -- sh -c 'grep -v "^#" /var/lib/postgresql/data/pgdata/pg_hba.conf | grep .'
```

<!-- gate: output -->
```text
local   all             all                                     trust
host    all             all             127.0.0.1/32            trust
host    all             all             ::1/128                 trust
local   replication     all                                     trust
host    replication     all             127.0.0.1/32            trust
host    replication     all             ::1/128                 trust
host all all all scram-sha-256
```

Second, a check over `127.0.0.1` proves nothing about the password, so the
checks below connect to the Pod's own address. The commands run inside the Pod,
where `hostname -i` gives that address. The recorded output shows `<pod-ip>` in
its place.

Third, `Ready` is a socket check, so TCP needs its own check. In the recorded
run, the first TCP attempt right after the Pod reported Ready was refused:

```sh
kubectl exec -n bookstore postgres-restore -- sh -c 'PGPASSWORD="$(cat /run/secrets/db/password)" psql -h "$(hostname -i)" -U bookstore -d bookstore -tAc "select 1"'
```

<!-- gate: output -->
```text
psql: error: connection to server at "<pod-ip>", port 5432 failed: Connection refused
# ...
command terminated with exit code 2
```

The run did not trace the Pod's phase at that moment. The lab script waits for
TCP with `pg_isready` before it relies on the password checks. If the check
below is refused, wait a few seconds and run it again.

```sh
kubectl exec -n bookstore postgres-restore -- sh -c 'pg_isready -h "$(hostname -i)" -p 5432'
```

<!-- gate: output -->
```text
<pod-ip>:5432 - accepting connections
```

Before the rotation, the file holds the value the database was created with,
and the database accepts it:

```sh
kubectl exec -n bookstore postgres-restore -- sh -c 'PGPASSWORD="$(cat /run/secrets/db/password)" psql -h "$(hostname -i)" -U bookstore -d bookstore -tAc "select 1"'
```

<!-- gate: output -->
```text
1
```

The rotation has four moves: keep the current value, write a new one to the
scratch Secret, wait for the file in the Pod to carry it, then change the
password inside the database and check both directions. The current value goes
into a shell variable and reaches `psql` on standard input, so it never appears
in a command line:

```sh
OLD_PW=$(kubectl get secret db-credentials-restore -n bookstore -o jsonpath='{.data.POSTGRES_PASSWORD}' | base64 -d)
```

Write the new value to the scratch Secret. The patch file holds the value, so
it is removed straight after the patch:

```sh
NEW=$(python3 -c 'import secrets; print(secrets.token_urlsafe(24))')
printf '{"stringData":{"POSTGRES_PASSWORD":"%s"}}' "$NEW" > new-password.json
kubectl patch secret db-credentials-restore -n bookstore --type merge --patch-file new-password.json
rm new-password.json
```

<!-- gate: output -->
```text
secret/db-credentials-restore patched
```

The kubelet syncs Secret volumes on its own schedule, so this can take a minute
or more. The loop below prints nothing. It stops when the file in the Pod holds
the new value, or after five minutes:

```sh
deadline=$((SECONDS + 300))
until [ "$(kubectl exec -n bookstore postgres-restore -- cat /run/secrets/db/password)" = "$NEW" ]; do
  if [ "$SECONDS" -ge "$deadline" ]; then break; fi
  sleep 10
done
```

Now check both directions. The Secret's new value must be refused, because the
database still holds the value it was created with. The old value must still be
accepted:

```sh
kubectl exec -n bookstore postgres-restore -- sh -c 'PGPASSWORD="$(cat /run/secrets/db/password)" psql -h "$(hostname -i)" -U bookstore -d bookstore -tAc "select 1"'
```

<!-- gate: output -->
```text
psql: error: connection to server at "<pod-ip>", port 5432 failed: FATAL:  password authentication failed for user "bookstore"
command terminated with exit code 2
```

```sh
printf '%s' "$OLD_PW" | kubectl exec -i -n bookstore postgres-restore -- sh -c 'PGPASSWORD="$(cat)" psql -h "$(hostname -i)" -U bookstore -d bookstore -tAc "select 1"'
```

<!-- gate: output -->
```text
1
```

That is the stand-in: the database still answers to the value it was created
with, and the Secret holds something else. Now change the password inside the
database. The socket asks for no password here, because the local rule is
`trust`:

```sh
kubectl exec -i -n bookstore postgres-restore -- sh -c 'psql -h /var/run/postgresql -U bookstore -d bookstore -v ON_ERROR_STOP=1' <<'SQL'
\set pw `cat /run/secrets/db/password`
ALTER ROLE bookstore PASSWORD :'pw';
SQL
```

<!-- gate: output -->
```text
ALTER ROLE
```

Check both directions again. The new value must work, and the old one must be
refused:

```sh
kubectl exec -n bookstore postgres-restore -- sh -c 'PGPASSWORD="$(cat /run/secrets/db/password)" psql -h "$(hostname -i)" -U bookstore -d bookstore -tAc "select 1"'
```

<!-- gate: output -->
```text
1
```

```sh
printf '%s' "$OLD_PW" | kubectl exec -i -n bookstore postgres-restore -- sh -c 'PGPASSWORD="$(cat)" psql -h "$(hostname -i)" -U bookstore -d bookstore -tAc "select 1"'
```

<!-- gate: output -->
```text
psql: error: connection to server at "<pod-ip>", port 5432 failed: FATAL:  password authentication failed for user "bookstore"
command terminated with exit code 2
```

A server that logs statements may record the `ALTER ROLE` text, and with it the
value. In an interactive session, psql's `\password` prompts for the value and
sends only its hash.

Why the socket needs no password: PostgreSQL's `initdb` uses `trust` for local
users unless told otherwise
([initdb](https://www.postgresql.org/docs/current/app-initdb.html)). So anyone
who can `exec` into this Pod can change the database's passwords, which makes
`pods/exec` on the database Pod database admin. Check the default on your own
cluster before relying on it.

This lab stops at the database. The shared `db-credentials` Secret and the
Deployments that build `DB_DSN` from it are not touched. In a real cutover, the
Secret the apps read is rotated, those Deployments are rolled, and only then
does traffic move to the restored database. The Go services read `DB_DSN` from
the environment, and the environment is fixed when a Pod starts, so a rotation
alone does not reach them.

### 6. Clean up

**Check your work.** From the repository root, `make lab-check CH=03.05` tells
you which points of steps 1 to 4 are done and which are not yet. Run it before
the commands below. It cannot read a password, so the rotation of step 5 is
checked by the two logins of that step, not by `lab-check`.

```sh
kubectl delete pod postgres-restore -n bookstore --now
kubectl delete pvc data-postgres-restore -n bookstore
kubectl delete secret db-credentials-restore -n bookstore
kubectl delete -f snapshot-job-rbac.yaml
```

Keep `postgres-0`, its PVC and the `db-credentials` Secret, which the rest of
the guide uses.

### 7. Valkey with Sentinel: failover, loss and bounded loss

**Run it with its script.** The blocks in this section show what
[labs/03-05-valkey.sh](../examples/security-lab/labs/03-05-valkey.sh) runs,
so do not paste them as they stand.

Sections 1 to 6 ran one Postgres Pod. This section runs a different data
tier: a Valkey primary, two replicas and three Sentinels. It does not need
the Postgres StatefulSet. It is tier A, in its own namespace,
`p03-05-valkey`, and every image is pinned by digest with the tag in a
comment, as [01.01](../01-core-workloads/01-pods.md) sets out. The recording
is steps 10a to 10h of the same evidence file: 7a to 7f are steps 10a to
10f there, the footprint is 10g and the tear down is 10h. The script
[`labs/03-05-valkey.sh`](../examples/security-lab/labs/03-05-valkey.sh) made
it after the Postgres steps, and each output block below is copied from it.

This part is script-only for its manifests. They are long, and the script
writes them: `policies.yaml` (the NetworkPolicies), `nodes.yaml` (a
ServiceAccount, the Services and the two StatefulSets) and `writer.yaml` (the
writer Pod), plus the `files/` directory the ConfigMaps are built from. Every
Pod in them carries the baseline from 01.01: `runAsNonRoot` with the image's
own numeric user (999 and group 1000 for Valkey, 10001 for the writer), the
`RuntimeDefault` seccomp profile, no privilege escalation, a read-only root
filesystem with an `emptyDir` for `/tmp`, all capabilities dropped, no
ServiceAccount token, and requests and a memory limit. A reader cannot apply
them from this page. This page shows the two configuration files, the lines of
the start script and the writer that decide what the numbers mean, and the
output of every command. The rest of the start scripts and the writer are in
the lab script. To repeat the lab, run the script against a kind cluster you
own:

```sh
bash examples/security-lab/labs/03-05-valkey.sh
```

The script refuses to run against a context that is not a kind cluster or
against a remote Docker engine. It cordons the node for 20 seconds in 7b and
uncordons it again. The only thing it downloads is the valkey-py wheel, which
it checks against a pinned SHA-256 first.

#### Lead-in and files

Postgres is not the example here. It holds the Bookstore's primary data, and
this chapter's rule for primary data is a managed service or an operator
([08.07](../08-day-2-operations/07-database-recovery-with-cloudnativepg.md)
covers the operator route for Postgres). Valkey fits a cache or a queue of
small state, where the loss of a few recent writes can be a cost the team
accepts. Sentinel does one job: it fails over one primary. The lab shows where
that job stops. It does not make a StatefulSet a database, and the rule in
[Production notes](#production-notes) stands: primary data goes managed or to
an operator.

The Valkey settings live in `valkey.conf`:

```conf
port 6379
protected-mode no
dir /data
save ""
appendonly no
maxmemory 64mb
# DEBUG SLEEP, from a local connection only, stands in for a replica that stops answering in step 10f.
enable-debug-command local
```

The comment's step 10f is section 7f, as the mapping at the start of this
section says. The data is in memory only: no snapshot file, no append-only
file, and an `emptyDir` for `/data`. A Pod that dies takes its data with it,
which is why every node must get it back from another node. `protected-mode`
is switched off from its default of `yes`. The controls on that door are the
password, which the start script appends to a copy of the file as
`requirepass` and `masterauth`, and the NetworkPolicies. The password is
random. The script puts it in the Secret `valkey-auth`, and the Pods read it
from there.

The start scripts choose each Pod's role when it starts. The rule the lab
depends on is the one in the script's own comment: a Pod that comes back
follows whoever Sentinel names. `valkey-start.sh` asks each Sentinel in turn
for the primary. With no answer, ordinal 0 is the primary and the others
follow it. A node whose answer is another node starts as that node's replica.
In 7b, `valkey-0` came back as a replica, the role that rule gives it, and
not as the primary it had been. The decision is these lines of
`valkey-start.sh`, which the script writes and the Pods run on every start:

```sh
cp /lab/valkey.conf /data/valkey.conf
# ... the password lines are appended to the copy here ...
m=
for s in 0 1 2; do
  m=$(valkey-cli -h sentinel-$s.sentinel.$dom -p 26379 --raw SENTINEL GET-PRIMARY-ADDR-BY-NAME mymaster 2>/dev/null | head -n 1) || m=
  [ -n "$m" ] && break
done
[ -z "$m" ] && [ "$ord" != 0 ] && m=valkey-0.valkey.$dom
if [ -n "$m" ] && [ "$m" != "$me" ]; then echo "replicaof $m 6379" >> /data/valkey.conf; fi
exec valkey-server /data/valkey.conf
```

The first line matters beyond the role. The script copies `valkey.conf` from the
ConfigMap again on every start, so a setting made on a running Pod with
`CONFIG SET` is not in the file and is gone after a restart. 7e comes back to
this.

`sentinel-start.sh` writes this file for each Sentinel, with the Pod's
ordinal and the password filled in:

```conf
port 26379
dir /sentinel
sentinel resolve-hostnames yes
sentinel announce-hostnames yes
sentinel announce-ip sentinel-<ordinal>.sentinel.p03-05-valkey.svc.cluster.local
sentinel monitor mymaster valkey-0.valkey.p03-05-valkey.svc.cluster.local 6379 2
sentinel auth-pass mymaster <password>
sentinel down-after-milliseconds mymaster 3000
sentinel failover-timeout mymaster 15000
sentinel parallel-syncs mymaster 1
```

Hostname support is optional and off by default, so the lab turns it on with
`resolve-hostnames` and `announce-hostnames`, and every component must then
use names the same way ([Sentinel: IP addresses and DNS
names](https://valkey.io/topics/sentinel/)). That is why the transcript names
every Pod by its DNS name and no address prints. The trailing `2` on `sentinel
monitor` is the quorum, discussed under [How it
works](#how-it-works-under-the-hood). `down-after-milliseconds 3000` is the
silence a Sentinel allows before it marks the primary down, and
`failover-timeout 15000` is the failover timeout, which Sentinel also uses as
the base of the delay before it retries a failover against the same primary,
twice this value ([Sentinel](https://valkey.io/topics/sentinel/), and
`sentinel.conf` 9.2.2). The lab never reaches it. Sentinel rewrites this file
when it promotes a replica and refuses to start if it cannot write it, so
`/sentinel` is an `emptyDir`. The Sentinel page asks for at least three
instances for a robust deployment, so the lab runs three
([Sentinel](https://valkey.io/topics/sentinel/)).

Traffic is shaped by NetworkPolicies, as
[02.06](../02-networking/06-network-policies.md) explains. There is a
default-deny for both directions, one allow for DNS, and two ideas that matter
here. The label `mesh=true` is the cluster-internal allow: a Pod with the
label may talk to other Pods with it on ports 6379 and 26379, and the
default-deny blocks the rest, apart from DNS and the writer's rules. Removing
it is how 7d and 7e cut a Pod off, and putting it back ends the cut. The
writer has its own pair of rules, `allow-writer-in` and `allow-writer-out`, so
it can reach whichever Pod holds the primary whatever the label says. The lab
also makes a Service `valkey-primary` that selects the Pod `valkey-0` by name.
That is a habit, not a fact, and 7c tests it.

The writer is a small Python program, `files/client.py`, on valkey-py 6.2.0,
the `valkey` package on PyPI. It appends 1, 2, 3 and so on to a list, keeps
every number the primary acknowledged, and at the end reads the list back
from whichever node is then the primary. An acknowledged number that is
missing is a lost write. Its connections go through `Sentinel.master_for`,
which asks Sentinel for the primary's address before each new connection
([valkey-py
connections](https://valkey-py.readthedocs.io/en/latest/connections.html)).
It prints the name of the node that acknowledged on every 20th write, so a
change of node shows within 20 writes. The counting is these lines of
`files/client.py`: a number joins `acked` only when `rpush` returned, and the
final read decides what was lost:

```python
while now() < secs:
    seq += 1
    try:
        m.rpush(key, seq); acked.append(seq)
        # ... the longest-wait bookkeeping and the every-20th-write print ...
    except Exception as e:
        k = type(e).__name__; w = str(e).split(" ")[0]
        if w.isupper(): k += " " + w
        errs[k] = errs.get(k, 0) + 1
    time.sleep(0.01)
time.sleep(6)
for _ in range(20):
    try: stored = set(int(x) for x in m.lrange(key, 0, -1)); break
    except Exception: time.sleep(1)
lost = [x for x in acked if x not in stored]
```

Every `refused or failed` count below is `errs`, keyed by the exception's
class and, when the message starts with an upper-case word such as `NOREPLICAS`,
by that word. The six-second pause before the read gives replication time to
settle, and the read goes through `master_for`, so it asks Sentinel for the
primary at that moment. Before the lab uses the wheel, it checks the file
against its SHA-256:

```sh
echo "94a12c87cd070e356b2c89e2946fa582d9f65ec2e003ab1867e987220e2beae8  files/valkey-6.2.0-py3-none-any.whl" | sha256sum -c -
```

<!-- gate: output -->
```text
files/valkey-6.2.0-py3-none-any.whl: OK
```

#### 7a. Topology

The namespace gets the `restricted` labels in all three modes, as in step 1
above, and the script loads the files into ConfigMaps and applies the
manifests. `$PW` is the random password:

```sh
kubectl create namespace p03-05-valkey
kubectl label namespace p03-05-valkey pod-security.kubernetes.io/enforce=restricted pod-security.kubernetes.io/audit=restricted pod-security.kubernetes.io/warn=restricted
kubectl config set-context --current --namespace=p03-05-valkey
kubectl create secret generic valkey-auth --from-literal=password="$PW"
kubectl create configmap lab-files --from-file=files/valkey.conf --from-file=files/valkey-start.sh --from-file=files/sentinel-start.sh --from-file=files/client.py
kubectl create configmap valkey-py --from-file=files/valkey-6.2.0-py3-none-any.whl
kubectl apply -f policies.yaml -f nodes.yaml
kubectl rollout status statefulset/valkey --timeout=240s
kubectl rollout status statefulset/sentinel --timeout=240s
kubectl get pods
```

<!-- gate: output -->
```text
NAME         READY   STATUS    RESTARTS   AGE
sentinel-0   1/1     Running   0          9s
sentinel-1   1/1     Running   0          9s
sentinel-2   1/1     Running   0          9s
valkey-0     1/1     Running   0          9s
valkey-1     1/1     Running   0          9s
valkey-2     1/1     Running   0          9s
```

The Sentinels name `valkey-0` as the primary, and both replicas are online:

```sh
kubectl exec sentinel-0 -- valkey-cli -p 26379 SENTINEL GET-PRIMARY-ADDR-BY-NAME mymaster
kubectl exec valkey-0 -- valkey-cli INFO replication | grep -E '^(role|connected_slaves|slave[0-9])'
```

<!-- gate: output -->
```text
valkey-0.valkey.p03-05-valkey.svc.cluster.local
6379
```

<!-- gate: output -->
```text
role:master
connected_slaves:2
slave0:ip=valkey-1.valkey.p03-05-valkey.svc.cluster.local,port=6379,state=online,offset=1330,lag=0,type=replica
slave1:ip=valkey-2.valkey.p03-05-valkey.svc.cluster.local,port=6379,state=online,offset=665,lag=0,type=replica
```

The command is `GET-PRIMARY-ADDR-BY-NAME`, the name Valkey has used since
8.0. The older `GET-MASTER-ADDR-BY-NAME` is deprecated but still accepted
([Sentinel](https://valkey.io/topics/sentinel/)). Quorum is checked next, and
so is the setting that limits writes by replicas:

```sh
kubectl exec sentinel-0 -- valkey-cli -p 26379 SENTINEL CKQUORUM mymaster
kubectl exec valkey-0 -- valkey-cli CONFIG GET min-replicas-to-write
```

<!-- gate: output -->
```text
OK 3 usable Sentinels. Quorum and failover authorization can be reached
```

<!-- gate: output -->
```text
min-replicas-to-write
0
```

The default `min-replicas-to-write` of 0 means the primary accepts a write
whatever its replicas are doing. The shipped `valkey.conf` says the feature is
disabled by default, with only commented examples
([valkey.conf
9.2.2](https://raw.githubusercontent.com/valkey-io/valkey/9.2.2/valkey.conf)).
Every later part of this section changes that number or the network, one at a
time.

#### 7b. Force-delete the primary

The writer writes in a loop and logs each acknowledgement with the Pod that
gave it. The script starts it with `kubectl apply -f writer.yaml`, lets it
write for 8 seconds, and then force-deletes the primary, so the Sentinels must
fail over while the writer keeps going. The node is cordoned around the
delete.

This step is a forced delete, not a crash. `--force --grace-period=0` removes
the Pod from the API at once, but the kubelet still sends the container
`SIGTERM`: [01.02](../01-core-workloads/02-health-and-lifecycle.md) records
that a force delete is not a hard kill, and
[11.14](../11-advanced-production-patterns/14-controller-engineering-and-testing.md)
met the same thing when it tried to simulate a crash. Valkey 9.2.2 turns
`SIGTERM` into a graceful shutdown (the signal handler in `src/server.c` logs
"Received SIGTERM scheduling shutdown..."), and `shutdown-timeout` defaults to
10 seconds. With that setting, a primary that has replicas waits up to that
long for them to catch up with its replication offset before it exits
([valkey.conf
9.2.2](https://raw.githubusercontent.com/valkey-io/valkey/9.2.2/valkey.conf)).
So zero lost writes is the expected result here, and the step measures the
failover time and the client's errors, not what a crash loses. The lab did not
capture the old primary's own shutdown log, which goes with the force-deleted
Pod, so the `SIGTERM` step comes from those sources and not from this run.

```sh
date -u '+%H:%M:%S UTC, the forced delete'
kubectl cordon bookstore-control-plane
kubectl delete pod valkey-0 --force --grace-period=0
# the script waits 20 seconds here
kubectl uncordon bookstore-control-plane
```

<!-- gate: output -->
```text
22:23:24 UTC, the forced delete
# ...
node/bookstore-control-plane cordoned
# ...
Warning: Immediate deletion does not wait for confirmation that the running resource has been terminated. The resource may continue to run on the cluster indefinitely.
pod "valkey-0" force deleted from p03-05-valkey namespace
```

The warning is Kubernetes' own. A forced delete does not wait for the kubelet
to confirm that the Pod has stopped, so it can break the at-most-one guarantee
a StatefulSet gives
([force deleting StatefulSet
Pods](https://kubernetes.io/docs/tasks/run-application/force-delete-stateful-set-pod/)).
A lab can take that risk. A cluster with data should not.

The cordon keeps the replacement `valkey-0` from starting on the one node
while the Sentinels decide. Until they switch, Sentinel still names `valkey-0`
as the primary, so a fresh `valkey-0` with an empty dataset would start as the
primary under the start-script rule. The replication page says a replica
discards its own dataset when it does a full resync from a primary
([Replication](https://valkey.io/topics/replication/)), so empty `valkey-0`
could empty its replicas. That is a hazard the lab avoids, not one it tested,
and this section does not claim it is safe.

The writer's log:

```sh
kubectl logs writer-kill
```

<!-- gate: output -->
```text
writer started 22:23:15 UTC
t=  0.0s acknowledged by valkey-0
t=  9.7s first TimeoutError
t=  9.7s first ConnectionError
t= 13.2s first MasterNotFoundError
t= 14.5s acknowledged by valkey-2
acknowledged 3838, refused or failed 400
    301 x ConnectionError
     98 x MasterNotFoundError
      1 x TimeoutError
longest wait between two acknowledgements: 5.1s, from t=9.2s
acknowledged writes lost: 0
```

The Sentinels' view of the same minute, and the roles afterwards:

```sh
kubectl logs sentinel-0 | grep -E '\+(sdown master|odown|switch-master)' | tail -n 3
for p in valkey-0 valkey-1 valkey-2; do echo "$p: $(kubectl exec $p -- valkey-cli --raw ROLE | head -n 1)"; done
```

<!-- gate: output -->
```text
1:X 21 Dec 2026 22:23:28.446 # +sdown master mymaster valkey-0.valkey.p03-05-valkey.svc.cluster.local 6379
1:X 21 Dec 2026 22:23:28.546 # +odown master mymaster valkey-0.valkey.p03-05-valkey.svc.cluster.local 6379 #quorum 2/2
1:X 21 Dec 2026 22:23:30.777 # +switch-master mymaster valkey-0.valkey.p03-05-valkey.svc.cluster.local 6379 valkey-2.valkey.p03-05-valkey.svc.cluster.local 6379
```

<!-- gate: output -->
```text
valkey-0: slave
valkey-1: slave
valkey-2: master
```

Sentinel marked the old primary down at 22:23:28.446, under 5 s after the
forced delete at 22:23:24 UTC (the `date` line shows whole seconds). The
writer's longest wait for an acknowledgement was 5.1 s. Of that, 3 s is the
`down-after-milliseconds` window. The transcript does not split the rest
between the vote, the promotion and the client's reconnect. Three earlier
runs of this step waited 5.2 s, 5.1 s and 5.0 s.

The writer lost no acknowledged write in any of the four runs of this step.
That is what a graceful stop is expected to give, and it says nothing about a
crash. Because of `shutdown-timeout`, the old primary was expected to wait for
its replicas, so they were expected to hold what it had acknowledged. The lab
exercised that default and did not isolate it: it never set `shutdown-timeout
0` for a comparison. A crash that gives the primary no `SIGTERM` is listed
under Cited, not run. Section 7d shows the case that does lose writes.

#### 7c. A Service that points at ordinal 0

The Service `valkey-primary` follows labels and Pod names. It does not know
which Pod is the Valkey primary. After the failover the primary is
`valkey-2`, and the Service still selects `valkey-0`, now a replica:

```sh
kubectl get endpointslice -l kubernetes.io/service-name=valkey-primary -o jsonpath='{.items[*].endpoints[*].targetRef.name}{"\n"}'
# deliberate: the write through the Service reaches a replica and is refused
kubectl exec valkey-1 -- valkey-cli -h valkey-primary SET stale 1
```

<!-- gate: output -->
```text
valkey-0
```

<!-- gate: output -->
```text
READONLY You can't write against a read only replica.
```

The refusal is the correct outcome. The failure is the routing: the Service
keeps sending writes to a Pod that cannot take them, so a client that connects
through it gets errors and never reaches the new primary. The lab's
Sentinel-aware writer, started after the failover, does reach it:

```sh
kubectl logs writer-ask
```

<!-- gate: output -->
```text
writer started 22:24:11 UTC
t=  0.0s acknowledged by valkey-2
acknowledged 287, refused or failed 0
longest wait between two acknowledgements: 0.0s, from t=0.0s
acknowledged writes lost: 0
```

All 287 writes were acknowledged by `valkey-2`, the new primary, with none
refused. The full protocol is on the
[Sentinel clients page](https://valkey.io/topics/sentinel-clients/). A client
asks the Sentinels in turn for the primary's address, calls `ROLE` on the
answer to confirm it is a primary, and resolves again on every reconnect. When
Sentinel reconfigures an instance, it sends `CLIENT KILL TYPE normal`, so
clients reconnect and resolve again. A Service name does none of these steps.

The lab's writer implements only part of that protocol. In valkey-py 6.2.0
(`valkey/sentinel.py` in the pinned wheel), `discover_master` sends the
deprecated `SENTINEL MASTERS` and skips a primary that Sentinel flags as not a
master, subjectively down or objectively down. A connection that gets a
`READONLY` reply is dropped and the address is asked for again. The client
never calls `ROLE`. The `ROLE` check is the clients page's rule, not what this
client does, so do not read the writer's result as proof that valkey-py
verifies roles. Another client may follow more or fewer of these steps, and
the chapter ran none but valkey-py: check the one you use against the page.
That also bears on 7d, where the writer most likely stayed on the old primary
because it needed no new connection, so it had nothing to ask again.

#### 7d. The partition that loses writes

The default is `min-replicas-to-write 0`, as 7a showed. In this step the
current primary, `valkey-2`, is cut off from its replicas and from the
Sentinels, while the writer can still reach it. The Sentinel page describes
this case: a client on the old primary's side of a partition can keep writing
to it, and that data is lost when the partition heals
([Sentinel, example 2](https://valkey.io/topics/sentinel/)).

The writer `open` starts first and writes for 50 seconds. After 8 seconds the
script removes the label, the first cut:

```sh
kubectl label pod valkey-2 mesh-
kubectl exec valkey-2 -- valkey-cli INFO replication | grep -E '^(connected_slaves|slave[0-9])'
```

<!-- gate: output -->
```text
pod/valkey-2 unlabeled
```

<!-- gate: output -->
```text
connected_slaves:2
slave0:ip=valkey-1.valkey.p03-05-valkey.svc.cluster.local,port=6379,state=online,offset=208741,lag=0,type=replica
slave1:ip=valkey-0.valkey.p03-05-valkey.svc.cluster.local,port=6379,state=online,offset=206501,lag=1,type=replica
```

The `INFO` call came 3 seconds after the label came off. The label did not
close the open connections: both replicas are still `state=online`, with
`lag=0` and `lag=1`. The Kubernetes page says whether a policy change closes
an existing connection is implementation defined
([NetworkPolicies](https://kubernetes.io/docs/concepts/services-networking/network-policies/)),
so the lab does not rely on the label. It closes the links by hand:

```sh
kubectl exec valkey-2 -- valkey-cli CLIENT KILL TYPE replica
kubectl exec valkey-2 -- valkey-cli CLIENT KILL TYPE pubsub
kubectl exec valkey-2 -- valkey-cli CLIENT KILL TYPE normal SKIPME yes
```

Each command prints the number of clients it closed (2, 3 and 4 in this run).
Then the lab checks that another node no longer reaches the old primary:

```sh
# deliberate: from another node the cut-off primary no longer answers
kubectl exec valkey-0 -- timeout 3 valkey-cli -h valkey-2.valkey.p03-05-valkey.svc.cluster.local ping; echo "exit status $?"
```

<!-- gate: output -->
```text
command terminated with exit code 143
exit status 143
```

Exit 143 is the expected result: the `timeout` ended the ping after 3 seconds,
so the old primary did not answer. The script waits about 12 more seconds,
restores the label and reads the outcome:

```sh
kubectl label pod valkey-2 mesh=true
kubectl logs open
kubectl logs sentinel-0 | grep -E '\+(sdown master|odown|switch-master)' | tail -n 3
```

<!-- gate: output -->
```text
pod/valkey-2 labeled
```

<!-- gate: output -->
```text
writer started 22:24:26 UTC
t=  0.0s acknowledged by valkey-2
t= 40.0s first ConnectionError
t= 40.1s acknowledged by valkey-1
acknowledged 4811, refused or failed 1
      1 x ConnectionError
longest wait between two acknowledgements: 0.0s, from t=40.0s
acknowledged writes lost: 2685 (numbers 1172 to 3856)
```

<!-- gate: output -->
```text
1:X 21 Dec 2026 22:24:42.926 # +sdown master mymaster valkey-2.valkey.p03-05-valkey.svc.cluster.local 6379
1:X 21 Dec 2026 22:24:43.027 # +odown master mymaster valkey-2.valkey.p03-05-valkey.svc.cluster.local 6379 #quorum 2/2
1:X 21 Dec 2026 22:24:45.198 # +switch-master mymaster valkey-2.valkey.p03-05-valkey.svc.cluster.local 6379 valkey-1.valkey.p03-05-valkey.svc.cluster.local 6379
```

Sentinel promoted `valkey-1` at 22:24:45.198, about 19 s into the writer's
run. The writer was still acknowledged by `valkey-2`, the old primary, and its
log shows `valkey-1` only at t=40.1 s. In that run 4811 writes were
acknowledged and 2685 were lost: the numbers 1172 to 3856 never reached the
new primary. The first three runs of this step lost 2946, 2691 and 2683, so
across four runs the loss was 2683 to 2946.

The log does not say why the writer moved at t=40.0 s. The likely reason is
that its open connection to `valkey-2` stayed in use until the label came
back and Sentinel could reconfigure the old primary as a replica, which makes
it close client connections, so the writer resolved again. The one
`ConnectionError`, logged at that same second, fits that. It is still an
inference from the Sentinel clients page, not something the transcript shows.

The client saw one error in the whole run, and every acknowledgement before
t=40.0 s came from the old primary. That is the danger. A client that receives
success has no signal that the write was lost. The bound
on this loss is the next part. The wider failure cases, pauses and fencing,
belong with
[11.16](../11-advanced-production-patterns/16-partitions-pauses-and-fencing.md).

#### 7e. Bounding the loss

The lab tries `min-replicas-to-write 1` with `min-replicas-max-lag 2`, set at
runtime on all three Pods, and then repeats the partition of 7d with a new
writer, `bounded`, against the new primary, `valkey-1`. `CONFIG SET` changes
the running server only. `valkey-start.sh` copies `valkey.conf` again on every
start, so a Pod that restarts returns to `min-replicas-to-write 0`, and if it
is later promoted it takes writes with no replica check. The lab restarted no
Pod after the `CONFIG SET`, so that follows from the script and not from a
run:

```sh
for p in valkey-0 valkey-1 valkey-2; do kubectl exec $p -- valkey-cli CONFIG SET min-replicas-to-write 1 min-replicas-max-lag 2; done
kubectl exec valkey-0 -- valkey-cli CONFIG GET min-replicas-*
```

<!-- gate: output -->
```text
OK
OK
OK
```

<!-- gate: output -->
```text
min-replicas-max-lag
2
min-replicas-to-write
1
```

With these two numbers, the primary accepts a write only while at least one
replica is online with a lag of no more than 2 seconds: `valkey.conf` 9.2.2
says the lag "must be <= the specified value", and the replication page says
the primary otherwise refuses writes
([Replication](https://valkey.io/topics/replication/)). The partition is the
same: the label off, the links closed by hand, the label back. The writer's
log:

```sh
kubectl logs bounded
```

<!-- gate: output -->
```text
writer started 22:25:27 UTC
t=  0.0s acknowledged by valkey-1
t= 12.2s first ResponseError NOREPLICAS
t= 40.1s first ConnectionError
t= 40.1s acknowledged by valkey-2
acknowledged 2130, refused or failed 2686
      1 x ConnectionError
   2685 x ResponseError NOREPLICAS
longest wait between two acknowledgements: 27.9s, from t=12.2s
acknowledged writes lost: 0
```

Nothing was lost in this run. The first refusal came at t=12.2 s, when the
replica and Sentinel links had been closed. With no replica left, the primary
refused at once, so the refusal followed the closed links, not the max-lag
window. This step therefore shows the cost of the setting and not the bound on
lag, which 7f measures, and it does not remove the loss: see the end of 7f.
The primary refused 2685 writes over a wait of 27.9 s, and the writer got an
error for each one, so a retry or a message to the user was possible. One more
write failed with a `ConnectionError` at t=40.1 s, when the writer moved. The
four runs of this step failed or refused 2679, 2694, 2898 and 2686 writes,
waited 27.8 s, 27.8 s, 30.0 s and 27.9 s, and lost none.

The cost is availability. The primary refused writes for the whole partition.
The writer reached the new primary, `valkey-2`, at t=40.1 s, about 21 s after
Sentinel's `+switch-master` at 22:25:46.417 (about t=19 s). As in 7d, the
likely reason is that the writer's open connection stayed on the old primary
until the label came back. A client that treated `NOREPLICAS` as a reason to
ask Sentinel again might have moved sooner. The lab's writer does not do that,
and the lab did not test it.

#### 7f. A replica that goes quiet

A replica can fail without a partition: its process stops answering while its
link stays open. The lab simulates that with `DEBUG SLEEP` on both replicas.
The shipped configuration has `# enable-debug-command no`. The lab sets
`enable-debug-command local`, which allows `DEBUG` only from loopback
([valkey.conf
9.2.2](https://raw.githubusercontent.com/valkey-io/valkey/9.2.2/valkey.conf)).
The `kubectl exec` runs `valkey-cli` inside the Pod, so it arrives on
loopback. The writer `lag` starts first and runs 20 seconds, and `valkey-2` is
the primary:

```sh
kubectl apply -f writer.yaml
date -u '+%H:%M:%S UTC, both replicas sleep for 8 seconds'
kubectl exec valkey-0 -- valkey-cli DEBUG SLEEP 8 &
kubectl exec valkey-1 -- valkey-cli DEBUG SLEEP 8 &
wait
```

<!-- gate: output -->
```text
22:26:33 UTC, both replicas sleep for 8 seconds
# ...
OK
OK
```

```sh
kubectl logs lag
```

<!-- gate: output -->
```text
writer started 22:26:28 UTC
t=  0.0s acknowledged by valkey-2
t=  7.9s first ResponseError NOREPLICAS
acknowledged 1336, refused or failed 580
    580 x ResponseError NOREPLICAS
longest wait between two acknowledgements: 6.1s, from t=7.9s
acknowledged writes lost: 0
```

The sleep began at 22:26:33 UTC, about 5 s into the writer's run. The first
refusal came at t=7.9 s, about 3 s after the replicas stopped answering. That
fits the rule. Replicas ping about once a second, and the primary measures lag
from the last ping, so a replica that has not pinged within
`min-replicas-max-lag` (2 s here) stops counting
([valkey.conf
9.2.2](https://raw.githubusercontent.com/valkey-io/valkey/9.2.2/valkey.conf)).
The bound is about 2 s plus one ping period. The run measured one case, so
read the 3 s as consistent with the rule, not as a guarantee.

In the run, 580 writes were refused, the longest wait was 6.1 s, and none of
the acknowledged writes was lost. Writes were accepted again once both
replicas answered. The bound is on lag, not on partitions: it refuses writes
when the replicas are silent, even when no link is cut.

The setting limits the loss to a window. It does not remove it. The shipped
`valkey.conf` says the option "does not GUARANTEE that N replicas will accept
the write, but will limit the window of exposure for lost writes" to the given
number of seconds ([valkey.conf
9.2.2](https://raw.githubusercontent.com/valkey-io/valkey/9.2.2/valkey.conf)).
With the lab's settings, a write acknowledged in the last
`min-replicas-max-lag` seconds before the replicas stop answering (2 s here,
plus up to one ping period, and the run saw about 3 s) can still be lost,
because until that time passes the primary still counts the replicas as fresh.
The zero in 7e does not test this window: the links were closed, the replicas
dropped out at once, and no write was acknowledged while they were silent but
still counted. 7f had no failover, so its zero does not test the window
either. For a per-write guarantee, `WAIT` or `WAITAOF` on the writes that
matter is the alternative, listed under Cited, not run below.

#### Footprint and tear down

The six Valkey and Sentinel Pods used 32 MiB together, and the kind node
container used 697.4 MiB of the 15.61 GiB it could see. The memory pressure
averages were all 0.00, and the total stall was 1368 microseconds for some tasks
and 6 for all, so memory did not slow the lab:

```sh
echo "the six Valkey and Sentinel Pods hold $(cat mem.txt) MiB (memory.current, summed)"
docker stats --no-stream --format '{{.Name}} {{.MemUsage}} {{.MemPerc}}' bookstore-control-plane | sed "s/^bookstore-//"
docker exec bookstore-control-plane cat /proc/pressure/memory
```

<!-- gate: output -->
```text
the six Valkey and Sentinel Pods hold 32 MiB (memory.current, summed)
```

<!-- gate: output -->
```text
control-plane 697.4MiB / 15.61GiB 4.36%
```

<!-- gate: output -->
```text
some avg10=0.00 avg60=0.00 avg300=0.00 total=1368
full avg10=0.00 avg60=0.00 avg300=0.00 total=6
```

The node with the six Pods used about 0.7 GiB. Tear down removes the
namespace, restores the default namespace and checks the nodes for cordons:

```sh
kubectl delete namespace p03-05-valkey --wait=true
kubectl config set-context --current --namespace=default
kubectl get nodes -o jsonpath='{.items[*].spec.unschedulable}{"\n"}'
```

<!-- gate: output -->
```text
namespace "p03-05-valkey" deleted
```

<!-- gate: output -->
```text
Context "kind-bookstore" modified.
```

The last command printed an empty line, so no node was left cordoned.

#### Cited, not run

The lab did not run these. Each entry names the page that backs it.

- **A silent packet-drop partition** (at the iptables or `tc` level). The
  NetworkPolicy on kind left open connections alone, so 7d and 7e close the
  replica and Sentinel links by hand, and 7f measures the lag rule
  separately. See the Sentinel page, example 2, "Consistency under partitions"
  ([Sentinel](https://valkey.io/topics/sentinel/)), and the statement that the
  effect on existing connections is implementation defined
  ([NetworkPolicies](https://kubernetes.io/docs/concepts/services-networking/network-policies/)).
- **Valkey Cluster mode and operators for Valkey**: see the paragraph under
  [How it works](#how-it-works-under-the-hood).
- **A crash that gives the primary no SIGTERM**, such as SIGKILL or the loss of
  a node. 7b's forced delete is not that case: the kubelet still sends
  SIGTERM, and Valkey waits for its replicas (see 7b). 7d is the nearest
  case here that lost writes, and it is a partition, not a crash.
- **Persistence** (AOF or RDB on a PVC), and a primary Pod that restarts empty
  before Sentinel notices. The lab cordons the node to avoid the second. See
  [Replication](https://valkey.io/topics/replication/): a replica discards its
  dataset on a full resync.
- **TLS, Sentinel authentication and ACLs**
  ([Sentinel](https://valkey.io/topics/sentinel/)). The lab password-protects
  the Valkey nodes only.
- **`WAIT` and `WAITAOF` on each write**, which give acknowledged copies
  without strong consistency, and are the per-write alternative to the lag
  window of `min-replicas-to-write`
  ([Replication](https://valkey.io/topics/replication/)).

## How it works under the hood

- **Snapshots are crash-consistent point copies, not backups or PITR.** A
  `VolumeSnapshot` triggers the CSI driver's `CreateSnapshot`: a block-level
  point-in-time copy of the **PVC as it is at that instant** (like pulling the
  power and copying the disk: the filesystem/DB recovers via its journal/WAL on
  restore). It faithfully preserves **whatever was there, including a
  half-finished bad migration, a `DROP TABLE` that already ran, and the
  credential hashes**. It is **not** a logical export (`pg_dump`) and **not**
  point-in-time recovery. Real DB backup strategy = periodic logical/base
  backups **plus** continuous WAL/redo archiving for PITR. That is precisely
  the operational logic an **operator** or **managed service** provides and a
  bare StatefulSet does not.
- **Restore = provision a new PVC `dataSource` the snapshot.** You don't
  "restore in place"; you create a **new PVC** with
  `spec.dataSource: {kind: VolumeSnapshot, ...}` (or clone directly from
  another PVC with `dataSource: {kind: PersistentVolumeClaim}` if the driver
  supports cloning), then bring a database up on it and cut over. This is why
  the **restore drill must be rehearsed**: an unrehearsed restore path is a
  latent outage; "we have snapshots" is not "we can recover".
- **Why a StatefulSet alone is not a database.** It guarantees stable
  identity/DNS, per-ordinal sticky PVCs, and ordered lifecycle
  ([Part 01 ch.05](../01-core-workloads/05-statefulsets.md)). It has **no**
  concept of primary/replica, replication lag, automated failover/promotion,
  quorum, backup scheduling, PITR, or version-aware rolling upgrades. Encoding
  *that* by hand (init containers, sidecars, scripts, runbooks) is exactly the
  fragile, error-prone work the **Operator pattern** exists to replace.
- **The operator pattern (the real answer for stateful).** An **operator** is a
  **custom controller + CRDs** that encodes a specific system's operational
  knowledge. `kind: Cluster` (CloudNativePG) declares "3-node HA Postgres,
  continuous backup to object storage, PITR window 7d"; the operator's
  reconcile loop runs the failover, base backups, WAL archiving, replica
  bootstrap, and minor-version rolling upgrade: the human DBA runbook as
  software, reconciled continuously. This is the
  [Stateful Service](#further-reading) pattern's production form; full
  mechanism (CRD + controller-runtime + reconciliation) is
  [Part 08 ch.05](../08-day-2-operations/05-operators-and-crds.md).
- **Sentinel quorum detects failure; a failover needs a majority.** The
  quorum is the number of Sentinels that must agree a primary is down: the
  trailing `2` on `sentinel monitor` in section 7, and the `#quorum 2/2` in
  the 7b and 7d logs. The Sentinel page says the quorum only detects failure,
  and a failover also needs the vote of a majority of the Sentinels
  ([Sentinel](https://valkey.io/topics/sentinel/)). With three Sentinels a
  majority is two, so one Sentinel down still leaves a failover possible. Three
  is the minimum the same page gives for a robust deployment. The lab puts
  all three on one node, so it shows the vote and not the placement: spread
  them across nodes or zones, as the failure-domains bullet below says
  ([Part 04 ch.02](../04-scheduling/02-affinity-taints-topology.md)).
- **Replication is asynchronous, so acknowledged writes can be lost.** The
  primary acknowledges a write once it has it, and the replicas receive it
  afterwards. The replication page says replication is asynchronous by
  default, and that `WAIT` and `WAITAOF` give acknowledged copies without
  strong consistency ([Replication](https://valkey.io/topics/replication/)).
  The Sentinel page says the Sentinel and Valkey system does not guarantee
  that acknowledged writes are retained during failures
  ([Sentinel](https://valkey.io/topics/sentinel/)). Section 7d is that case,
  and `min-replicas-to-write` is the setting that trades it for refused
  writes (7e).
- **Valkey Cluster and operators: cited, not run.** Valkey Cluster shards the
  keyspace over at least three primaries in 16384 hash slots. Its tutorial says
  Valkey Cluster can lose writes that were acknowledged
  ([Cluster tutorial](https://valkey.io/topics/cluster-tutorial/)), so more
  primaries do not remove the loss. Operators for Valkey on Kubernetes exist,
  for example chideat/valkey-operator, which covers Sentinel and Cluster, and
  SAP/valkey-operator. Both are third-party projects that this chapter did not
  evaluate or run, so treat them as leads, not endorsements.
- **Failure domains & quorum.** HA stateful systems need **replicas across
  failure domains** (nodes, and **zones** on cloud) and, for consensus systems
  (etcd, ZooKeeper, Patroni-managed Postgres), an **odd-sized quorum** (3/5) so
  a minority partition can't split-brain. Zonal block PVs
  ([ch.04](04-persistent-storage.md)) pin each replica's data to one AZ, so
  topology spread/anti-affinity
  ([Part 04 ch.02](../04-scheduling/02-affinity-taints-topology.md)) is part of
  the data-safety design, not an afterthought. One Pod + one PVC (the teaching
  setup) has **no** failure domain tolerance by construction.
- **Data gravity & migration.** Stateless tiers move freely; **state does
  not**. The volume's backend ties you to a cloud/cluster; moving terabytes
  between StorageClasses/regions/providers is a planned migration (snapshot +
  restore, logical dump/load, or replication cutover), not a reschedule. The
  storage/engine decision has multi-year lock-in, which is the strongest
  argument for choosing **managed or operator-managed** deliberately up front
  rather than discovering the burden in an incident.

## Production notes

> **In production:** **prefer a managed database for primary data.** RDS /
> Cloud SQL / Azure Database make backups, HA failover, PITR, and patching the
> provider's responsibility. The app stays a stateless Deployment pointed at it
> (an `ExternalName` Service gives it a stable in-cluster name,
> [Part 02 ch.02](../02-networking/02-services.md)). This is the lowest-risk
> default for stateful: choose in-cluster only with a concrete reason.

> **In production:** **if in-cluster, use a mature operator, never a bare
> StatefulSet.** CloudNativePG/Zalando/Crunchy (Postgres), Strimzi (Kafka),
> etc. encode failover, replication, backup/PITR, and safe upgrades. A raw
> StatefulSet for a production database is an outage waiting for a node failure
> ([Part 08 ch.05](../08-day-2-operations/05-operators-and-crds.md)).

> **In production:** **spread stateful replicas across failure domains** and
> size quorum correctly (odd numbers for consensus). Zonal PVs pin data to an
> AZ; without cross-zone topology spread a single AZ outage is data
> unavailability. This is design-time, not a tuning knob
> ([Part 04 ch.02](../04-scheduling/02-affinity-taints-topology.md)).

> **In production:** **respect data gravity.** Decide engine + managed-vs-
> operator + storage backend **before** you have terabytes; migrating state
> across providers/classes is a project with downtime risk, not a redeploy.
> The capstone ([Part 09](../09-end-to-end-bookstore/01-bookstore-end-to-end.md)) treats
> the managed-vs-operated Postgres choice as an explicit DR decision.

> **In production:** **store copies off the cluster and rehearse the restore.**
> A backup or snapshot holds the credentials too, so it needs the access rules
> of the database it came from ([Part 08 ch.02](../08-day-2-operations/02-backup-and-dr.md)).
> After every restore, rotate the database password and confirm the old one is
> refused.

> **In production:** **set `min-replicas-to-write` knowing what it trades.**
> With `min-replicas-to-write 1` and `min-replicas-max-lag 2`, the primary
> refuses writes when no replica has answered recently. The loss is limited
> to that window, not removed: a write acknowledged in the last 2 s before the
> replicas fall silent can still be lost (7f). In 7e that meant 2685 refused
> writes and 0 lost, but 7e closed the links and so did not test the window.
> By the rule's definition, the same setting also refuses writes while a lone
> replica restarts, so a set with one replica refuses writes during each
> restart of it (not run here). Put both lines in `valkey.conf` on every node:
> `CONFIG SET` is for a drill, a restarted Pod comes back with the file's
> value, and a replica promoted later needs the setting before it becomes the
> primary. Choose the number from what the application can refuse, test the
> refusal path, and use `WAIT` or `WAITAOF` for writes that must not be lost.

> **In production:** **spread the Sentinels and the Valkey Pods across
> nodes or zones.** All six Pods of this lab share one kind node, so it says
> nothing about node or zone loss. If one node holds two Sentinels and the
> primary, losing it takes the quorum and the primary together. Use the
> placement rules in
> [Part 04 ch.02](../04-scheduling/02-affinity-taints-topology.md) rather than
> relying on the scheduler.

> **In production:** **size client timeouts together with
> `down-after-milliseconds`, and test the client by failing the primary over.** In
> 7b the writer's longest wait was 5.1 s, and 3 s of that was the detection
> window. A client timeout shorter than the failover turns it into errors. A
> much longer one holds callers while the dead primary is still in use. Run the
> 7b failover against your own client before the first incident, and check the
> timeouts in that same run.

## Quick Reference

```sh
# snapshot lifecycle (needs snapshot CRDs + a snapshot-capable CSI driver):
kubectl get volumesnapshotclass
kubectl get volumesnapshot -n bookstore
kubectl get volumesnapshot postgres-snap-0 -n bookstore -o jsonpath='{.status.readyToUse}{"\n"}'
# restore = NEW PVC from the snapshot (dataSource below); clone = NEW PVC from a PVC
# Pending is normal under WaitForFirstConsumer until a Pod mounts the claim.
# The restore check is the Pod mounting the claim and the rows reading back.
kubectl get pvc data-postgres-restore -n bookstore
kubectl describe pvc data-postgres-restore -n bookstore | sed -n '/^Events:/,$p'
# who can read the database pod's data? check the pod-create and exec rights too
kubectl auth can-i create pods -n bookstore --as=system:serviceaccount:bookstore:postgres-sa
```

```sh
# Valkey with Sentinel (section 7; Pods from the lab)
kubectl exec sentinel-0 -- valkey-cli -p 26379 SENTINEL GET-PRIMARY-ADDR-BY-NAME mymaster
kubectl exec sentinel-0 -- valkey-cli -p 26379 SENTINEL CKQUORUM mymaster
kubectl exec valkey-0 -- valkey-cli INFO replication | grep -E '^(role|connected_slaves|slave[0-9])'
kubectl exec valkey-0 -- valkey-cli CONFIG GET min-replicas-*
# runtime only: a restarted Pod returns to the value in valkey.conf (0 here)
for p in valkey-0 valkey-1 valkey-2; do kubectl exec $p -- valkey-cli CONFIG SET min-replicas-to-write 1 min-replicas-max-lag 2; done
kubectl logs sentinel-0 | grep -E '\+(sdown master|odown|switch-master)' | tail -n 3
```

Restore-from-snapshot PVC skeleton and the decision rule:

```yaml
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: data-postgres-restore
  namespace: bookstore
spec:
  accessModes: ["ReadWriteOnce"]
  resources:
    requests:
      storage: 1Gi                     # must be >= the source snapshot or PVC size
  dataSource:                          # restore (snapshot) OR clone (PVC)
    name: postgres-snap-0
    kind: VolumeSnapshot
    apiGroup: snapshot.storage.k8s.io
# DECISION: managed DB  ▸ default for primary data
#           operator    ▸ if must run in-cluster (CloudNativePG/Zalando/…)
#           DIY SS      ▸ teaching/dev/ephemeral ONLY (Bookstore today)
```

Checklist:

- [ ] Decision made deliberately: **managed** ▸ **operator** ▸ DIY (last resort)
- [ ] Backups are **logical + PITR**, off-cluster, and **restore-tested**
- [ ] Snapshot understood as crash-consistent point copy, **not** PITR/backup
- [ ] Snapshot rights held by one job identity; PVC create held by the restore runbook identity, not by workloads
- [ ] After every restore: role password rotated inside the database, old one refused
- [ ] Restore/clone path rehearsed and runbooked ([Part 08 ch.02](../08-day-2-operations/02-backup-and-dr.md))
- [ ] Stateful replicas spread across failure domains; quorum sized (odd)
- [ ] Production DB = managed or operator, **not** a bare StatefulSet
- [ ] Data-gravity / engine / backend lock-in accepted with eyes open
- [ ] Sentinel-aware clients ask Sentinel, check `ROLE`, and resolve again
  on every reconnect (valkey-py 6.2.0 does not call `ROLE`: check yours)
- [ ] `min-replicas-to-write` chosen on purpose: refused writes against
  lost writes, measured in a partition
- [ ] Client timeout sized against `down-after-milliseconds`, and tested by
  failing the primary over

## Test your understanding

> Try each before opening the answer drawer. The act of trying is the exercise; the answer is the check.

1. **Why is a VolumeSnapshot *not* equivalent to a backup, and what specific failure mode does this distinction protect against?**
    <details><summary>Show answer</summary>

    A snapshot is a crash-consistent point copy: it faithfully preserves whatever was there at snapshot time, **including corruption and a `DROP TABLE` that already ran**. If a bad migration ran at t1 and you snapshot at t2, the snapshot has the bad state. Backups require *logical* exports (`pg_dump`) and *PITR* (continuous WAL archiving) to recover to a moment *before* the corruption. Snapshots speed up DR; they don't replace logical backups (see §How it works under the hood and §Snapshot/restore drill timeline).

    </details>

2. **Your team runs a Postgres StatefulSet in production. It survived a Pod delete and a node crash, so they conclude it's HA. What three production-DB capabilities does a bare StatefulSet not provide?**
    <details><summary>Show answer</summary>

    (1) **Automated failover**: promoting a replica when the primary dies. (2) **Replication topology and PITR**: streaming replicas, WAL archiving, recovery to any point in time. (3) **Safe rolling minor-version upgrades** that don't require manual coordination. A StatefulSet provides identity + storage + ordering: the plumbing. The DBA logic must come from an operator (CloudNativePG/Zalando/Crunchy) or a managed service. One Pod surviving a restart is not HA (see §Why a StatefulSet alone is not a database).

    </details>

3. **A teammate argues for in-cluster Postgres via the operator pattern instead of RDS. What's their strongest argument, and what's the strongest counter?**
    <details><summary>Show answer</summary>

    **For**: data residency, cost, no managed offering in the target region, edge/air-gapped deployments, deeper integration with cluster identity/network. **Against**: the operator is software too: you own its upgrades, etcd backups, cluster lifecycle, and operator bugs become *your* outages. The provider's SLA is real expertise at scale. Decision criteria: managed by default; operator only if you have concrete reasons + capacity to operate it (see §Mental model and §Decision diagram).

    </details>

4. **Explain "data gravity" in one sentence, then describe a concrete decision that becomes effectively irreversible once you accumulate state.**
    <details><summary>Show answer</summary>

    Data gravity = the cost of moving state grows with its size, making "swap providers later" practically a multi-quarter migration project rather than a redeploy. Concrete irreversible decision: the storage backend / cloud you put a multi-TB Postgres on. Migrating across StorageClasses or providers requires snapshot+restore or logical dump/load with planned downtime, not a `kubectl apply`. Choose deliberately up front (see §How it works under the hood, "Data gravity & migration").

    </details>

5. **Hands-on extension: with the Bookstore Postgres running on kind's `local-path` provisioner, apply `18-postgres-snapshot.yaml`, then apply the restore claim. What happens and what does the failure teach about CSI capabilities?**
    <details><summary>What you should see</summary>

    The snapshot apply fails with "no matches for kind VolumeSnapshotClass" because the snapshot CRDs are not installed. The restore claim is accepted and stays `Pending`, and the apply reports no error. The same claim without `dataSource` also stays `Pending` until a Pod uses it, because kind's `standard` class waits for a consumer. So `Pending` does not show that the snapshot was refused. This teaches that snapshot, clone and expand are *CSI driver features*, not Kubernetes features, and that a restore is checked by a Pod that mounts the claim and by rows that read back (see §3 and §4 of the hands-on).

    </details>

6. **Security: a developer's ServiceAccount can `get` PVCs and `create` Pods in the `bookstore` namespace, but it has no rule for `volumesnapshots`. The team says the data is safe because the snapshot path is closed. What is the gap, and what closes it?**
    <details><summary>Show answer</summary>

    The gap is the Pod. Permission to create Pods in a namespace implicitly grants access to the PersistentVolumes that can be mounted in them, so a Pod with the right volume mount reads `data-postgres-0` directly, with no snapshot involved ([RBAC good practices](https://kubernetes.io/docs/concepts/security/rbac-good-practices/)). The snapshot rule was one door of several. The control is to keep Pod creation to the workloads that need it, to deny `pods/exec` on the database Pod, and to hold PVC creation for the restore runbook, so that the database's data is reachable through one identity you can audit (see §Threats and controls and [05.01](../05-security/01-authn-authz-rbac.md)).

    </details>

7. **Security: after a restore, the Secret holds the new password and the database still accepts the old one. A colleague says the Secret rotation worked because the Secret changed. What does the database do, and why does the Secret change not reach it?**
    <details><summary>Show answer</summary>

    The official image reads `POSTGRES_PASSWORD` only when it initialises an empty data directory. Once the data directory exists, a Secret change is never applied, so the database keeps the password it was initialised with ([docker-library postgres](https://github.com/docker-library/docs/blob/master/postgres/README.md)). The Secret change reached the file, but not the database. A restored snapshot works the same way and keeps the password the snapshot carried. The hands-on shows the rule on a fresh volume, because this cluster has no snapshot CRDs and cannot restore a snapshot. The fix is `ALTER ROLE` inside the database, then a check that the old password is refused, then a rollout of the apps that read the Secret (see §5 of the hands-on).

    </details>

8. **Why does a Sentinel-aware client not stop acknowledged writes from
   being lost in a partition?**
    <details><summary>Show answer</summary>

    Sentinel answers "where is the primary?" only when a client asks. A client
    that can still reach the old primary keeps writing to it, and the old
    primary keeps acknowledging, because from its side nothing has changed.
    When the partition heals, the writes the old primary took alone are lost.
    In 7d the writer got 4811 acknowledgements, and 2685 of those writes
    were lost, with one error in the whole run. The lookup is correct; the loss comes from the
    primary's own acknowledgement rule, which is why the control that limits it
    is `min-replicas-to-write`, not a client change. It limits the loss to a
    window and does not remove it ([Sentinel, example
    2](https://valkey.io/topics/sentinel/); see §7d and §7f of the hands-on).

    </details>

9. **What does `min-replicas-to-write 1` cost, and what did the lab measure
   of it?**
    <details><summary>Show answer</summary>

    Availability. The primary refuses writes when no replica has answered
    within `min-replicas-max-lag`
    ([Replication](https://valkey.io/topics/replication/)). In 7e the
    writer was refused 2685 writes over a 27.9 s wait, with 0 lost, but the
    refusal began when the links were closed, so that step shows the cost and
    not the lag bound. In 7f, two replicas that went quiet with their
    links open produced 580 refused writes, starting about 3 s after they
    stopped. By the rule, a set with one replica would also refuse writes while
    that replica restarts; the lab did not run that (see §7e and §7f of the
    hands-on).

    </details>

## Further reading

- **Ibryam & Huß, _Kubernetes Patterns_ 2e, ch.12, _Stateful Service_**: the
  full set of stateful requirements and why operators, not bare StatefulSets,
  meet them in production.
- **Rosso et al., _Production Kubernetes_, ch.4: "Container Storage"** (data
  protection, snapshots) and **ch.16: "Platform Abstractions"** (offering
  databases as a platform capability / operators): the production framing of
  "should this run on Kubernetes, and how".
- Official:
  <https://kubernetes.io/docs/concepts/storage/volume-snapshots/>,
  <https://kubernetes.io/docs/concepts/storage/volume-pvc-datasource/>,
  <https://kubernetes.io/docs/reference/access-authn-authz/rbac/> (the
  `resourceName` limit on `create`) and
  <https://kubernetes.io/docs/concepts/extend-kubernetes/operator/> (the
  operator pattern: the production answer for stateful workloads).
- The snapshot machinery itself: <https://github.com/kubernetes-csi/external-snapshotter>.
- The Postgres image's variables and `_FILE` form:
  <https://github.com/docker-library/docs/blob/master/postgres/README.md>.
- **Valkey Sentinel**, <https://valkey.io/topics/sentinel/>: quorum, failover,
  DNS names, and the partition example used in 7d.
- **Valkey replication**, <https://valkey.io/topics/replication/>:
  asynchronous replication, `WAIT`, and `min-replicas-to-write`.
- **Valkey Sentinel clients**, <https://valkey.io/topics/sentinel-clients/>:
  the lookup protocol in 7c.
- **Valkey Cluster tutorial**, <https://valkey.io/topics/cluster-tutorial/>:
  sharding, and the loss it still allows.
- Valkey is pinned by digest in another lab too:
  [18.04](../18-devsecops-practice/04-vulnerability-management-at-scale.md).
