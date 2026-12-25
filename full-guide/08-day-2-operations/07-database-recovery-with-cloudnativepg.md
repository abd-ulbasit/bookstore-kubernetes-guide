# 07: Database recovery with CloudNativePG

> A backup you have never restored is a hope, not a recovery plan. This
> chapter builds the way back: a base backup, a WAL archive, a restore to a
> new Cluster at a chosen moment, and the alerts that show the archive is
> still working.

**Estimated time:** about 40 min read, about 30 min hands-on (the lab is
scripted and took 19 minutes on the lab host)

**Lab tier:** A (kind). The lab makes a kind cluster of its own and deletes
it. Run it only against a cluster you own.

**Prerequisites:**

- [08.05](05-operators-and-crds.md), operators and CRDs
- [08.06](06-restore-drills-and-cluster-migration.md), restore drills
- [03.06][c0306], CSI snapshots and storage failures
- [02.06](../02-networking/06-network-policies.md), network policies
- [05.02](../05-security/02-pod-security.md), the baseline's fields

**You'll know after this:**

- install CloudNativePG and the Barman Cloud plugin from pinned downloads,
  and check the install before you trust it
- name the parts of a CloudNativePG Cluster that recovery depends on
- say what sets the recovery point, and what sets RPO and RTO
- restore a Cluster to a point in time, into a new Cluster and never in place
- tell a switchover from a failover, and say what a failover can lose
- say what synchronous replication costs and what it saves, from a measured
  run
- say which threat each control here stops, and which one it does not
- name the archive metrics a backup needs before you trust it

<!-- tags: postgresql, cloudnative-pg, backup, pitr, networkpolicy -->

## Why this exists

[08.05](05-operators-and-crds.md) re-platformed the bookstore database onto
a CloudNativePG Cluster and rewired `DB_DSN` to point at it. It left out the
write-ahead log (WAL) and point-in-time recovery, and it did not capture the
operator install. That is the part that matters when data has gone wrong. This
chapter installs and verifies the operator itself, then covers the recovery
side:

- the install, verified: cert-manager first, then CloudNativePG and the
  Barman Cloud plugin, each pinned and checked
- a base backup and a WAL archive, which together give a recovery point
- a point-in-time restore into a new Cluster
- switchover and failover, and what each one can lose
- a connection pooler in front of the read-write Service
- alert rules on the archive and on the age of the last base backup
- a major version upgrade, and why it changes the recovery path

The lab builds its own two-instance Cluster in a namespace of its own, with
an `orders` table. It does not touch the `bookstore` namespace. A later
recording, in steps 13b to 13k, uses three instances to measure synchronous
replication.

Other chapters cover the neighbouring pieces. Backup strategy and disaster
recovery are in [08.02](02-backup-and-dr.md). Volume snapshots are in
[03.06][c0306]. Restoring a cluster's objects and volumes, and moving them to
another cluster, is in [08.06](06-restore-drills-and-cluster-migration.md).
Split-brain across regions is in [13.03][c1303].

The versions matter here, so pin them when you read along. CloudNativePG
1.31.0 was released on 2026-12-10. It supports Kubernetes 1.35 to 1.37 and
PostgreSQL 15 to 19 ([release notes][rel-notes]). Backups in this chapter use
the Barman Cloud plugin, v0.16.0. The plugin needs CloudNativePG 1.30 or
newer, it needs cert-manager, and it must run in the same namespace as the
operator ([plugin][plugin]). The operator's own built-in Barman Cloud support
is removed from 1.32.0, and 1.31 is the last minor release that has it
([backup docs][native]). Learn the plugin path now.

## Mental model

Six parts make up the recovery path. The rest of the chapter uses these names
without defining them again.

- **Cluster.** The `Cluster` resource is the database you want. The operator
  turns it into Pods, Services and PersistentVolumeClaims, and keeps them that
  way.
- **Instance Pods.** Each instance is a Pod with a `postgres` container and its
  own data volume. One instance is the primary and the others are replicas. The
  plugin's sidecar runs as an init container of the instance Pod, so the Pod
  lists only `postgres` among its regular containers.
- **The `-rw` Service.** A Service named for the Cluster, with the `-rw`
  suffix, points at the current primary. Clients that write use it. After a
  switchover or a failover it points at the new primary.
- **The primary Lease.** The operator records the primary in a `Lease`. The
  defaults are a 15 second lease duration and a 2 second retry period
  ([failover docs][failover]). A primary that releases its lease cleanly frees
  it sooner. A primary that just disappears keeps the lease until it expires.
- **Timeline.** Each promotion starts a new timeline, a numbered branch of the
  WAL history. A restore also ends on a new timeline. The number lets
  PostgreSQL tell the old history from the new one.
- **WAL archive and base backup.** A base backup is a full copy of the data
  directory taken at one moment. The WAL archive is the stream of log files
  shipped to the object store as they fill. Together they are the recovery
  point: restore the base backup, then replay WAL up to a time you choose.

Two numbers describe a recovery. Learn them before you set a target.

- **RPO** is how much data you can lose. For a restore from the archive, RPO
  is the archive lag: how far behind the newest commit the newest archived WAL
  is. For a failover, writes that the replicas had not received are lost too.
- **RTO** is how long you are down. For a failover it is detection, plus
  promotion, plus clients reconnecting. A restore adds the time to fetch the
  base backup and replay WAL.

A failover starts when the primary has unexpected errors for longer than
`.spec.failoverDelay`, which defaults to 0 seconds ([failover docs][failover]).
In the lab's recordings, a replacement primary was named between 5.5 and 26.3
seconds after the old one was deleted. The lease is the likely reason it is
not instant. The lab did not test that cause.

## Threats and controls

Each row is a way recovery fails, the control this chapter teaches, and where
the topic goes deeper.

| Threat | Control taught here | Deeper |
|---|---|---|
| A bad `DELETE` | Restore to a new Cluster | [08.06][c0806] |
| A store key in git or a manifest | A Secret, not a manifest field | [05.04][c0504] |
| A silent archive failure | Alerts, tested with promtool | [08.02][c0802] |
| Other namespaces on 5432 | Default-deny policy, then allows | [02.06][c0206] |
| Two primaries take writes | Failover delay, sync replica (cited, not run) | [13.03][c1303] |
| A pinned name changes | Digests, SHA-256 for downloads | [05.03][c0503] |
| A bad Cluster spec | The webhook refuses it | [05.07][c0507] |

The alert rules also feed chapter [06.08][c0608].

The first row is the one most people meet first. A `DELETE` without a `WHERE`
clause, run against the primary, is copied to the replicas as it happens. A
replica is not a backup of a mistake. The recovery point is the only way back,
and it is a point before the mistake.

The object store credentials belong in a Secret, so the key stays out of the
manifests and out of git. A Secret is not a lock. The operator's ClusterRole
can read Secrets in every namespace, as [08.05](05-operators-and-crds.md)
shows, and so can anyone who is allowed to `get secrets` in the database
namespace. The lab does not show an RBAC rule that narrows that. The
`restricted` Pod Security level does not protect a leaked key either: it
limits what a Pod may do, not who can read a Secret. A leaked key gives an
attacker the whole archive. Scope the key to the one bucket the archive uses,
and rotate it when it may have leaked.

Split-brain needs a closer look. The Lease alone cannot prevent it. The
failover docs say so for the case where the old primary loses the API server
but keeps running ([failover docs][failover]). Coroot tested CloudNativePG
1.30.0 with the defaults in July 2026. The old primary kept accepting writes
for 177 seconds after the new one was promoted. With `smartShutdownTimeout: 0`
and `failoverDelay: 30`, that overlap was gone, but about 34 seconds of
acknowledged writes never reached the replicas ([Coroot][coroot]). Without
synchronous replication, the docs accept some data loss during failover.
Coroot's numbers are for 1.30.0. CloudNativePG 1.31.0 changed the primary
isolation check to use the primary Lease, so on 1.31 the time an isolated
primary takes to stop depends on `.spec.primaryLease` and on
`.spec.probes.liveness.isolationCheck`, which is on by default and should stay
on, per the [1.31.0 release notes][v131] and the [failover page][failover]. Do
not read the 177 seconds or the 34 seconds as a prediction for 1.31. The
cross-region version of this problem is in [13.03][c1303].

### The shutdown default

CloudNativePG 1.31.0 changed the default of `.spec.smartShutdownTimeout` from
180 to 0 seconds. A new Cluster skips the smart shutdown phase and asks for a
fast shutdown after a CHECKPOINT. An existing Cluster keeps the value it
stores ([release notes][v131]). Read `.spec.smartShutdownTimeout` on your own
Cluster before you rely on either number. Step 7 reads it on the lab's new
Cluster and gets 0.

The operator's admission webhook is the other guard on the Cluster spec. Step
6b sends it an invalid Cluster, and it refuses it. It also warns when a
multi-instance Cluster has no synchronous replication configured ([release
notes][v131]).

## Diagrams

### Components

The operator and the plugin run in the operator namespace. cert-manager issues
the plugin's certificates. Each instance Pod runs the plugin's sidecar next to
PostgreSQL. Garage is the object store. It runs outside the cluster, on the
kind network, so the archive does not live on the cluster's own disks.

```mermaid
flowchart LR
    subgraph ops["cnpg-system: operator namespace"]
      op["CloudNativePG operator 1.31.0"]
      plug["barman-cloud plugin v0.16.0"]
    end
    subgraph cm["cert-manager namespace"]
      cmgr["cert-manager"]
    end
    subgraph dbns["database namespace (restricted)"]
      rw["-rw Service"]
      lease["primary Lease"]
      subgraph pod["instance Pod"]
        side["barman-cloud sidecar<br/>(init container)"]
        pg["postgres"]
      end
    end
    garage[("Garage object store<br/>kind network, outside the cluster")]

    op -->|"manages Cluster"| pod
    op -->|"holds primary"| lease
    plug -->|"sidecar image"| side
    cmgr -->|"certificates"| plug
    rw -->|"routes writes"| pg
    pg -->|"WAL and base backups"| garage
    side -->|"reads and writes archive"| garage
```

### Recovery timeline

Read the chart from left to right. A restore never rewinds the old Cluster.
It builds a new Cluster from the base backup, and it replays WAL only up to
the target. The target sits just before the bad statement. The new Cluster
needs its own archive path, because a restore does not turn archiving on for
the restored Cluster ([recovery docs][recovery]).

```mermaid
flowchart LR
    b["Base backup<br/>by the plugin"] --> w["WAL segments<br/>as they fill"]
    w --> d["Bad DELETE<br/>on the primary"]
    w --> t["Recovery target<br/>a moment before the DELETE"]
    b --> n["New Cluster<br/>replays WAL to the target"]
    t --> n
    n --> nt["Starts a new timeline<br/>and takes writes"]
```

The chart shows the rule the rest of the chapter follows. The old Cluster
keeps running the whole time. The recovered data comes out of the archive into
a second Cluster, and you decide which of the two to keep.

## Hands-on with the Bookstore

**Run it with its script.** The blocks below show what
[labs/08-07.sh](../examples/security-lab/labs/08-07.sh) runs, so do not paste
them as they stand. Two other scripts run steps 13b to 13k and 16c to 16i, and
those steps name them.

This section builds a two-instance CloudNativePG database on a kind cluster,
backs it up, restores it, breaks it in two ways and upgrades it. The lab script
is [`labs/08-07.sh`][link-01]. It makes its own kind cluster and runs every
step in order. You can run it yourself, or read the captured output below and
check each claim against the [lab transcript][link-02].

The recording numbers its steps 1 to 18, and this section uses the same
numbers, so step 13 here is `## step 13` in the transcript. Every output block
is copied from the transcript, line for line. A line that reads `# ...` stands
for lines left out. The commands that the script runs through its own shell
helpers (`sql`, `probe`, `app_view`, `client`) are shown as the script calls
them. The helpers are defined at the top of the script.

Steps 13b to 13k were recorded later, by `labs/08-07-sync.sh`, on a runner,
with three instances. They measure synchronous replication, which the other
steps leave out.

### Lab header

- **Tier.** A (kind). Run it only against a cluster you own. The script makes
  its own cluster, `p08-07-lab`, with a private kubeconfig, and it refuses to
  go on if the kubectl context is not that cluster.
- **What ran.** kind v0.33.0 on Kubernetes 1.37.0, kubectl v1.37.2,
  cert-manager v1.21.3, CloudNativePG 1.31.0 with kubectl-cnpg 1.31.0, Barman
  Cloud plugin v0.16.0, Garage v2.6.0 as the object store, PostgreSQL 16.16
  and then 18.7 (the `minimal-trixie` images), PgBouncer 1.26.1, cmctl v2.6.2
  and promtool 3.16.0.
- **Script.** `labs/08-07.sh`, 865 lines. That is over this guide's usual
  size because the install, the HA steps and the alerts are one lab. It needs
  Linux x86_64, a local Docker engine, and `kind`, `kubectl`, `jq`,
  `openssl`, `curl`, `sha256sum` and `tar` on `PATH`. It checks for the tools
  first and exits with status 2 when one is missing. It also exits with status
  2 when `DOCKER_HOST` or the Docker context points at a remote engine,
  because a bind mount or a published port would resolve on the other machine.
  Steps 16c to 16i are in `labs/08-07-teach.sh`, on a cluster of their own.
- **Cost.** The run took 882 s on the lab host, a 4-core laptop with 7 GiB of
  memory. The node container peaked at 1914 MiB.
- **Namespaces.** The script creates `cert-manager`, `cnpg-system`,
  `p08-07-db` and `p08-07-other`. Each carries the `restricted` Pod Security
  label before anything runs in it.
- **Recording.** The transcript header says "Local recording" and "No cluster
  was created for this run". Both are true of steps 1 to 18. The lab host ran
  the script with a local harness, not on a GitHub Actions runner, and the
  harness made no cluster because the script makes its own. Steps 13b to 13k
  and 16c to 16i have their own headers in the transcript, and the next two
  bullets describe them.
- **Cleanup.** The script's exit trap deletes the kind cluster, the object
  store container and the scratch directory, so a rerun starts from nothing.
- **Later recording.** Steps 13b to 13k ran from
  [`labs/08-07-sync.sh`][link-12], 478 lines, on a GitHub Actions runner. The
  runner's kind cluster came from the same restricted-default config, with
  kind v0.33.0 and a Kubernetes 1.37.0 node, kubectl v1.37.2, CloudNativePG
  1.31.0 and PostgreSQL 16.16. kubectl, kind and Helm come pinned from the
  workflow, and step 13b prints the versions of kubectl, jq and curl. The
  script makes no cluster of its own and runs only against a kubectl context
  that starts with `kind-`. Before it makes anything, it refuses to go on if
  `cnpg-system` or `p08-07-sync` already exists, or if the CloudNativePG
  CRDs are installed, and it then pins that context in a private kubeconfig.
  It creates `cnpg-system` and `p08-07-sync`, both labelled `restricted`. The
  Cluster was healthy 55.5 seconds after the apply, and the node container
  peaked at 983 MiB. The exit code is 0, but the script runs with `set +e`,
  so that says nothing about its steps. The transcript header has the run URL
  and the runner details.
- **A third recording.** Steps 16c to 16i ran from
  [`labs/08-07-teach.sh`][link-13], 401 lines, on a GitHub Actions runner, in
  [run 51180249580][run-teach], with kind v0.33.0 on Kubernetes 1.37.0 and
  etcd's fsync off. The script exited 0 and took 218 seconds. Its node
  container used 1.004GiB and the object store 22.16MiB when the script
  checked. The script makes its own cluster, `p08-07-teach`, creates
  `cert-manager`, `cnpg-system` and `p08-07-teach`, all labelled
  `restricted`, and deletes the cluster and the store on exit.

What did not work the first time:

- The Garage object store needs `s3_region = "us-east-1"`. With
  `s3_region = "garage"`, the WAL archive check failed with "Bad request when
  accessing bucket 'backups'", while the base backup passed. The Barman Cloud
  tools sign for `us-east-1` unless told otherwise. See
  [Garage's configuration reference][link-03].
- The release manifests contain their own `Namespace` objects, and applying
  them resets the Pod Security labels. The lab drops those objects with a
  kustomize patch, so the labels stay in place.
- `kubectl cnpg psql` needs a terminal and prints "Unable to use a TTY" in a
  script. The lab runs psql through `kubectl exec` instead.
- The first Cluster took 471.0 s to become healthy in the first recording,
  175.4 s in a later one and 87.5 s in the committed recording. The lab did
  not isolate the cause. Image pulls are the likely part of the spread.
- On a shared runner the anonymous GitHub API answered one digest lookup with
  HTTP 403. The lab treats that cross-check as optional and keeps the pinned
  SHA-256 as the check.
- A first Pooler step started its clients before the Deployment existed. The
  script now waits for it.
- The pooled client session did not survive a paused rolling restart, which
  upstream does not document, or a paused switchover, which it does. Steps 15
  and 15c show it, and "Cited, not run" says what that means for this chapter.
- In the later recording, the fences ran longer than the 8 s and 20 s their
  labels asked for, because each pass of the script's loop runs two queries.
  The stuck-insert times are the figures to read.
- An earlier recording of the sync script printed `tr: write error: Broken
  pipe` at the first fence. `head -n 1` closed the pipe in the
  replica-selection pipeline while `tr` was still writing. It did not change
  the result, and the script now selects the replicas with `awk`.
- That earlier recording also timed the asynchronous commit latency on db-1
  and `required` on db-2, with a failover between them, so the 0.31 ms
  difference it showed mixed the setting with the move. The script now
  times both on db-2, three runs each. A shell function named `cut`, added to
  cut replication, hid the `cut` command in a first rerun, so it has a
  different name now.
- The runner's etcd ran with fsync on, because the kind config does not set
  `unsafe-no-fsync`. The host of steps 1 to 18 disables fsync.
- Four more runs of later revisions of the sync script did not finish. In each
  of them the standbys were not streaming at some point after step 13c. The
  cause was not found, so a rerun can stop early. The transcript header has
  the details. Those revisions are not committed, and none of their numbers
  is used here.
- The first base backup failed at a 192Mi sidecar limit in two of the three
  runs of the step 16c script that tried it. In [run 51177588012][run-192a]
  the sidecar restarted once. In [run 51178731481][run-192b] the backup failed
  with `rpc error: code = Unavailable desc = error reading from server: EOF`.
  No OOMKilled reason was captured. [Run 51176620307][run-192c] passed at
  192Mi. The recorded run uses 384Mi (step 16i).

### Step 1: pinned tools and a kind cluster

The script starts by downloading the tools and manifests into a scratch
directory. Each file is checked against a pinned SHA-256. The checked files
are the kubectl-cnpg
archive for [1.31.0][link-04],
the [cmctl v2.6.2 archive][link-05],
the [promtool 3.16.0 archive][link-06],
and the three release manifests the lab applies. The kubectl client is
v1.37.2, and its version prints at the end of this step.

The variables `DL` and `work` are set by the script. So is the `op/`
directory in step 5, which holds the digest-pinned `cnpg.yaml` and its
kustomization. Outside the script, put the downloaded manifest in `op/` and
run the `sed` line of step 5 on it.

```bash
(cd "$DL" && bash "$work/fetch.sh") 2>&1 | grep -v '^$'
```

<!-- gate: output -->
```
kubectl-cnpg.tgz: the pin is in the release's checksum file
kubectl-cnpg.tgz: sha256 b2da505c3d06dc0bf6149fa69bc20aca96ec4ad2c6a8c53bbc7c0ba110ce3fe3 verified
cmctl.tgz: the pin is in the release's checksum file
cmctl.tgz: sha256 8f7f92e28cfc506cd90a97976cb443f2e0f54136cbd4e7bbcf890b6b5ee53511 verified
prom.tgz: the pin is in the release's checksum file
prom.tgz: sha256 68727009472a2c02e1ff7f062fd5b3e637285bffc8fc2d340c76fb449d6e0f34 verified
cert-manager.yaml: sha256 c04a51295adda2b1a775146751f973e787190778c7f35180861d9678876e5c74 verified
cert-manager.yaml: the pin is the digest GitHub records for the cert-manager/cert-manager v1.21.3 asset
cnpg.yaml: sha256 8c21ba315125dc9b32f7c7e91dd25afd417b13865d5d4b1fd924b3387a404520 verified
cnpg-1.31.0.yaml: the pin is the digest GitHub records for the cloudnative-pg/cloudnative-pg v1.31.0 asset
barman.yaml: sha256 aee614683892dd4b44ff9f7afaca55254f1c28de17abbaa0552bf2e1228f7155 verified
manifest.yaml: the pin is the digest GitHub records for the cloudnative-pg/plugin-barman-cloud v0.16.0 asset
```

The "pin is in the release's checksum file" lines show that the pinned
SHA-256 is the one the project publishes. The three manifests have no
checksum file, so their pins are the digests GitHub records for each release
asset. Those digest lines are a second check. The anonymous GitHub API allows
few calls an hour, so a refused lookup prints "cross-check skipped" and the
SHA-256 pin is the check that always runs. The plugin's release has only
`manifest.yaml`, with no checksum file, so for it the GitHub digest is the
only cross-check ([plugin release][prel]).

Next, the script prints the version of each tool it will use.

```bash
kubectl version --client | head -1
kind version
cmctl version --client 2>&1 | head -1 | cut -c1-60
kubectl cnpg version 2>&1 | head -1
promtool --version | head -1 | cut -d' ' -f1-3
```

<!-- gate: output -->
```
Client Version: v1.37.2
# ...
kind v0.33.0 go1.26.7 linux/amd64
# ...
Client Version: util.Version{GitVersion:"v2.6.2", GitCommit:
# ...
Build: {Version:1.31.0 Commit:54fbfc4b2 Date:2026-12-10}
# ...
promtool, version 3.16.0
```

### Step 2: a one-node kind cluster

The script writes its own kind config. It follows
[`cluster-restricted-default.yaml`][link-07]: the node image is the
Kubernetes 1.37.0 image pinned by digest, and the API server loads the same
PodSecurity configuration, which makes `restricted` the default level for
`enforce`, `audit` and `warn`. The default CNI enforces NetworkPolicy. The
namespaces that the lab creates still carry their own labels.

Two things in the script's config are for a slow lab host and are not for
you. It lengthens the kubeadm timeouts, and it sets etcd's `unsafe-no-fsync`,
which makes etcd skip fsync. That is acceptable on a cluster the script
deletes minutes later, and it is wrong for any cluster you care about. Do not
copy the flag.

<!-- gate: output -->
```
Creating cluster "p08-07-lab" ...
Set kubectl context to "kind-p08-07-lab"
kubectl context: kind-p08-07-lab
```

### Step 3: an object store outside the cluster

Backups need somewhere to go, and the lab puts it outside the cluster. The
object store is Garage v2.6.0, run as a container on the kind network. Its
image is pinned by digest. The lab uses Garage because MinIO's community
repository is archived; see [chapter 08.02][link-08] for the
backup side.

The container runs with the restrictions the baseline asks for. It runs as
UID and GID 65532, with a read-only root filesystem and a size-limited `/tmp`
in memory. It drops all capabilities, sets `no-new-privileges`, and has memory
and PID limits. Its config is below. The script generates the access key, the
secret key and `rpc_secret` with `openssl rand`, and passes the two keys in
as environment variables. None of them is printed.

```toml
metadata_dir = "/tmp/meta"
data_dir = "/tmp/data"
db_engine = "sqlite"
replication_factor = 1
rpc_bind_addr = "0.0.0.0:3901"
rpc_public_addr = "127.0.0.1:3901"
rpc_secret = "<64 hex characters from openssl rand>"
[s3_api]
s3_region = "us-east-1"
api_bind_addr = "0.0.0.0:3900"
```

```bash
docker run -d --name "$GARAGE" --network kind --user 65532:65532 --read-only \
  --tmpfs /tmp:rw,size=512m,uid=65532,gid=65532 --cap-drop ALL --security-opt no-new-privileges \
  --memory 256m --pids-limit 128 -v "$PWD/garage.toml:/etc/garage.toml:ro" \
  -e GARAGE_DEFAULT_ACCESS_KEY -e GARAGE_DEFAULT_SECRET_KEY -e GARAGE_DEFAULT_BUCKET \
  "$GARAGE_IMAGE" /garage server --single-node --default-bucket >/dev/null && echo started
```

The `-v` path is read on the machine that runs the Docker engine. That is why
the script refuses a remote engine, as the lab header says. The config sets
`s3_region = "us-east-1"`, for the reason in the header above.

<!-- gate: output -->
```
started
```

The Cluster in step 7 points at this container as `http://p08-07-garage:3900`.
The keys are read from a Secret, so they never appear in the manifests.

### Step 4: cert-manager first, because the plugin needs it

Three components go in, in this order. cert-manager comes first, because the
Barman Cloud plugin uses it to issue its certificates. The operator comes
next. The plugin goes in last, into the operator's namespace.

Each install gets its namespace first, labelled `restricted` for `enforce`,
`audit` and `warn`, before anything runs in it. The lab applies the two
namespaces the projects use for themselves:

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: cert-manager
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
---
apiVersion: v1
kind: Namespace
metadata:
  name: cnpg-system
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
```

The release manifests contain their own `Namespace` objects, which would reset
these labels, so each kustomization below drops them with a delete patch. The
cert-manager manifest also sets no `resources`, so the kustomization adds a
request and a memory limit to its Deployments, and it pins the three images by
index digest. The digests are the ones the registry reported on 2026-12-12.
The kustomization sits next to the downloaded `cert-manager.yaml`.

```yaml
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
resources: [cert-manager.yaml]
images:
  - {name: quay.io/jetstack/cert-manager-controller, digest: sha256:9f4f96a33c7774cef24466fcd85031997531a03a8d117f151126baa8d1290dcc}
  - {name: quay.io/jetstack/cert-manager-cainjector, digest: sha256:083d0e906f8eb44e255fe4ff817ae54e49f9ed82e22f1011bb4e9e4f4b8a641f}
  - {name: quay.io/jetstack/cert-manager-webhook, digest: sha256:055ac8e9de6a0ba6763794838fe38944acc650f68ebe1b01dd8be079e580f458}
patches:
  - target: {kind: Namespace, name: cert-manager}
    patch: |-
      $patch: delete
      apiVersion: v1
      kind: Namespace
      metadata: {name: cert-manager}
  - target: {kind: Deployment}
    patch: |-
      - op: add
        path: /spec/template/spec/containers/0/resources
        value: {requests: {cpu: 10m, memory: 64Mi}, limits: {memory: 256Mi}}
```

The cert-manager manifest's three Deployments run non-root, with read-only
root filesystems and a `RuntimeDefault` seccomp profile (see [the release
manifest][cmman]). The script applies each component with `kubectl kustomize`
and `kubectl apply --server-side`.

```bash
kubectl kustomize cm | kubectl apply --server-side -f - | grep -E 'deployment'
kubectl -n cert-manager rollout status deploy/cert-manager deploy/cert-manager-cainjector deploy/cert-manager-webhook --timeout=300s 2>&1 | tail -n 3
kubectl get ns cert-manager cnpg-system -L pod-security.kubernetes.io/enforce
kubectl -n cert-manager get pods -o custom-columns=NAME:.metadata.name,READY:.status.containerStatuses[0].ready,IMAGE:.spec.containers[0].image | sed -E 's/(sha256:[0-9a-f]{12})[0-9a-f]+/\1.../'
cmctl check api --wait 2m
```

<!-- gate: output -->
```
deployment.apps/cert-manager serverside-applied
deployment.apps/cert-manager-cainjector serverside-applied
deployment.apps/cert-manager-webhook serverside-applied
```

<!-- gate: output -->
```
deployment "cert-manager-cainjector" successfully rolled out
Waiting for deployment "cert-manager-webhook" rollout to finish: 0 of 1 updated replicas are available...
deployment "cert-manager-webhook" successfully rolled out
```

<!-- gate: output -->
```
NAME           STATUS   AGE   ENFORCE
cert-manager   Active   12s   restricted
cnpg-system    Active   12s   restricted
```

<!-- gate: output -->
```
NAME                                      READY   IMAGE
cert-manager-79979bcf95-rtwc4             true    quay.io/jetstack/cert-manager-controller@sha256:9f4f96a33c77...
cert-manager-cainjector-9f4f596cb-k8m6c   true    quay.io/jetstack/cert-manager-cainjector@sha256:083d0e906f8e...
cert-manager-webhook-745dffb7cd-fz4k2     true    quay.io/jetstack/cert-manager-webhook@sha256:055ac8e9de6a...
```

`cmctl check api` confirms that the cert-manager API answers before anything
depends on it.

<!-- gate: output -->
```
The cert-manager API is ready
```

### Step 5: the operator, from the pinned release manifest

Next comes the operator, pinned to CloudNativePG 1.31.0 by digest. The
release manifest's operator Deployment runs non-root (UID 10001), with a
read-only root filesystem, all capabilities dropped and a `RuntimeDefault`
seccomp profile, and it sets requests and a memory limit ([release
manifest][cnpgman]). The manifest names the image by tag and sets
`imagePullPolicy: Always`, so the first command below appends the index digest
to the tag with `sed`. The kustomization drops the manifest's `Namespace`
object so that the `restricted` labels from step 4 stay.

```yaml
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
resources: [cnpg.yaml]
patches:
  - target: {kind: Namespace, name: cnpg-system}
    patch: |-
      $patch: delete
      apiVersion: v1
      kind: Namespace
      metadata: {name: cnpg-system}
```

```bash
sed "s|ghcr.io/cloudnative-pg/cloudnative-pg:1.31.0|ghcr.io/cloudnative-pg/cloudnative-pg:1.31.0@sha256:6ed63fb1eabc68487e1abdc5ca70973ccb8caced885f887a8953f0260ca9293e|" cnpg.yaml >op/cnpg.yaml
kubectl kustomize op | kubectl apply --server-side -f - | grep -E 'deployment|webhook'
kubectl -n cnpg-system rollout status deploy/cnpg-controller-manager --timeout=300s
kubectl -n cnpg-system get pod -l app.kubernetes.io/name=cloudnative-pg -o jsonpath='{.items[0].spec.containers[0].image}{"\n"}' | sed -E 's/(sha256:[0-9a-f]{12})[0-9a-f]+/\1.../'
kubectl get validatingwebhookconfiguration,mutatingwebhookconfiguration -o name | grep cnpg
kubectl get crd -o name | grep -c 'cnpg.io'
```

<!-- gate: output -->
```
service/cnpg-webhook-service serverside-applied
deployment.apps/cnpg-controller-manager serverside-applied
mutatingwebhookconfiguration.admissionregistration.k8s.io/cnpg-mutating-webhook-configuration serverside-applied
validatingwebhookconfiguration.admissionregistration.k8s.io/cnpg-validating-webhook-configuration serverside-applied
```

<!-- gate: output -->
```
Waiting for deployment "cnpg-controller-manager" rollout to finish: 0 of 1 updated replicas are available...
deployment "cnpg-controller-manager" successfully rolled out
```

<!-- gate: output -->
```
ghcr.io/cloudnative-pg/cloudnative-pg:1.31.0@sha256:6ed63fb1eabc...
```

<!-- gate: output -->
```
validatingwebhookconfiguration.admissionregistration.k8s.io/cnpg-validating-webhook-configuration
mutatingwebhookconfiguration.admissionregistration.k8s.io/cnpg-mutating-webhook-configuration
```

<!-- gate: output -->
```
11
```

The count of 11 is the number of CRDs whose name contains `cnpg.io`. Both
webhooks are listed, so the API server will call the operator before it
stores a Cluster.

### Step 6: the Barman Cloud plugin, after cert-manager

The plugin comes last. Its installation page says it must be installed in
the operator's namespace, `cnpg-system`, and that it needs CloudNativePG 1.30
or newer. It also needs cert-manager, which is why it waits. See the
[installation guide][link-09]. The plugin Deployment runs as UID 10001,
non-root, with a read-only root filesystem and all capabilities dropped, and
it sets `resources: {}` ([plugin manifest][pman]). The kustomization adds
requests and a memory limit, pins the plugin image by index digest, and
replaces the first environment variable, `SIDECAR_IMAGE`, with the sidecar
image pinned by digest.

```yaml
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
resources: [manifest.yaml]
images:
  - {name: ghcr.io/cloudnative-pg/plugin-barman-cloud, digest: sha256:6404a416718bd7aad943c67a25a7bb20d0558b43edfeab0bf167f013ca435882}
patches:
  - target: {kind: Deployment, name: barman-cloud}
    patch: |-
      - op: add
        path: /spec/template/spec/containers/0/resources
        value: {requests: {cpu: 10m, memory: 32Mi}, limits: {memory: 128Mi}}
      - op: replace
        path: /spec/template/spec/containers/0/env/0
        value: {name: SIDECAR_IMAGE, value: "ghcr.io/cloudnative-pg/plugin-barman-cloud-sidecar:v0.16.0@sha256:c669259e20ed1e11fad821f735c396c19d929985aa05b9544b13ecc8b5a386d0"}
```

```bash
kubectl kustomize bc | kubectl apply --server-side -f - | grep -E 'deployment|objectstores'
kubectl -n cnpg-system rollout status deploy/barman-cloud --timeout=300s
kubectl -n cnpg-system get certificate
kubectl -n cnpg-system get pods -o custom-columns=NAME:.metadata.name,READY:.status.containerStatuses[0].ready,RESTARTS:.status.containerStatuses[0].restartCount
```

<!-- gate: output -->
```
customresourcedefinition.apiextensions.k8s.io/objectstores.barmancloud.cnpg.io serverside-applied
deployment.apps/barman-cloud serverside-applied
```

<!-- gate: output -->
```
Waiting for deployment "barman-cloud" rollout to finish: 0 of 1 updated replicas are available...
deployment "barman-cloud" successfully rolled out
```

<!-- gate: output -->
```
NAME                  READY   SECRET                    AGE
barman-cloud-client   True    barman-cloud-client-tls   16s
barman-cloud-server   True    barman-cloud-server-tls   16s
```

<!-- gate: output -->
```
NAME                                       READY   RESTARTS
barman-cloud-58f6bfb77b-gf7lc              true    0
cnpg-controller-manager-656877456f-zxhbg   true    0
```

Two Certificates are `Ready`, one for the client and one for the server. The
plugin Deployment is `barman-cloud`. Its one Pod and the operator's
`cnpg-controller-manager` Pod both report ready with 0 restarts.

The upstream manifest starts the plugin with `--log-level=debug`. Change it in
the Deployment's args if you do not want debug logs in production.

The sidecar image is pinned in the plugin Deployment. In the upstream
manifest the Deployment takes `SIDECAR_IMAGE` from a Secret, and the manifest
sets it to the v0.16.0 sidecar. The plugin's [images page][link-10] documents
that variable, for example for an air-gapped install. A Cluster can also name a
sidecar with the `sidecarImage` plugin parameter, which the [parameters
page][link-11] calls "meant for debugging and testing". The Cluster in step 7
does not set it. The plugin's [README][plugin] is the starting point for the
rest of its docs. The CloudNativePG 1.31 documentation is at
<https://cloudnative-pg.io/docs/1.31/>.

### Step 6b: a deliberate refusal from the webhook

Before the lab creates a database, it checks that the operator's webhook
answers. The manifest below is invalid on purpose. It asks for two bootstrap
methods, and its recovery source names an external cluster that is not
defined. The dry run sends it to the API server and the webhook without
storing it. The script writes it into the `default` namespace. Nothing is
created there, because it is a server-side dry run.

```yaml
apiVersion: postgresql.cnpg.io/v1
kind: Cluster
metadata: {name: bad, namespace: default}
spec:
  instances: 1
  storage: {size: 1Gi}
  bootstrap: {initdb: {database: app, owner: app}, recovery: {source: nowhere}}
```

```bash
kubectl apply --dry-run=server -f bad.yaml 2>&1 | cut -c1-200
```

<!-- gate: output -->
```
The Cluster "bad" is invalid: 
* spec.bootstrap: Forbidden: Only one bootstrap method can be specified at a time
* spec.bootstrap.recovery.source: Invalid value: "nowhere": External cluster nowhere not found
* spec.bootstrap.recovery.source: Invalid value: "nowhere": External cluster nowhere cannot be used for recovery: missing connection parameters, Barman, or CNPG-i configuration
```

### Step 7: the database namespace, credentials and the Cluster

The database lives in `p08-07-db`, labelled `restricted` like the install
namespaces. The lab also makes `p08-07-other`, an empty namespace that the
policy check below uses as the outsider. This is the `Namespace` the script's
`ns` helper applies, shown for `p08-07-db`:

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: p08-07-db
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
```

The client Pods in steps 7b, 12 and 14 do not run as the namespace's
`default` ServiceAccount. The script makes a ServiceAccount named
`lab-client` in each of the two namespaces. It carries no RBAC rule, and it
mounts no token. The Pods name it with `serviceAccountName`.

```yaml
apiVersion: v1
kind: ServiceAccount
metadata: {name: lab-client, namespace: p08-07-db}
automountServiceAccountToken: false
---
apiVersion: v1
kind: ServiceAccount
metadata: {name: lab-client, namespace: p08-07-other}
automountServiceAccountToken: false
```

Two Secrets are read from the namespace. The Cluster bootstraps the `app`
owner from `db-app-credentials`. The object store reads `garage-credentials`
under the keys `ACCESS_KEY_ID` and `ACCESS_SECRET_KEY`. The script makes them
with `kubectl create secret`, from values it generated in step 3 and a random
password. Neither the transcript nor this chapter prints a value.

```bash
kubectl -n "$NS" create secret generic garage-credentials \
  --from-literal=ACCESS_KEY_ID="$GKEY" --from-literal=ACCESS_SECRET_KEY="$GSECRET"
kubectl -n "$NS" create secret generic db-app-credentials \
  --type=kubernetes.io/basic-auth --from-literal=username=app \
  --from-literal=password="$(openssl rand -hex 16)"
```

The network policy comes next. The lab denies all traffic into and out of the
namespace, then adds two allow policies. Here is the whole file, `netpol.yaml`.
Its two `ipBlock` addresses are examples on the kind network: `172.18.0.2` for
the API server and `172.18.0.3` for the object store. The script writes the
real ones. It reads the API server's address from the `kubernetes`
EndpointSlice and the object store's address with `docker inspect`, and your
cluster's addresses will differ.

```yaml
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny, namespace: p08-07-db}
spec: {podSelector: {}, policyTypes: [Ingress, Egress]}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-database-traffic, namespace: p08-07-db}
spec:
  podSelector: {}
  policyTypes: [Ingress, Egress]
  ingress:
    - from: [{namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: cnpg-system}}}]
      ports: [{port: 8000, protocol: TCP}, {port: 5432, protocol: TCP}]
    - from: [{podSelector: {}}]
  egress:
    - to: [{namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: kube-system}}, podSelector: {matchLabels: {k8s-app: kube-dns}}}]
      ports: [{port: 53, protocol: UDP}, {port: 53, protocol: TCP}]
    - to: [{ipBlock: {cidr: "172.18.0.2/32"}}]
      ports: [{port: 6443, protocol: TCP}]
    - to: [{podSelector: {}}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-object-store, namespace: p08-07-db}
spec:
  podSelector: {}
  policyTypes: [Egress]
  egress:
    - to: [{ipBlock: {cidr: "172.18.0.3/32"}}]
      ports: [{port: 3900, protocol: TCP}]
```

The allow policies admit these flows and nothing else:

- ingress from the operator in `cnpg-system` to ports 8000 and 5432 of the
  database Pods, and ingress from other Pods in the same namespace
- egress to cluster DNS, to the API server on port 6443, to other Pods in the
  same namespace, and to Garage on port 3900

Everything else stays denied. Apply the file.

```bash
kubectl apply -f netpol.yaml
```

<!-- gate: output -->
```
networkpolicy.networking.k8s.io/default-deny created
networkpolicy.networking.k8s.io/allow-database-traffic created
networkpolicy.networking.k8s.io/allow-object-store created
```

The object store comes first, because the Cluster refers to it. It is a
manifest of its own, in the `barmancloud.cnpg.io/v1` API. Its endpoint is the
Garage container from step 3. The Secret references point at the keys made
above. `retentionPolicy: "7d"` sets a seven-day retention window. The
[plugin usage docs][plugin-usage] describe it.
`instanceSidecarConfiguration.resources` sets the sidecar's requests and
memory limit, so the sidecar fits the baseline's `resources` rule too.

In the runner runs of [`labs/08-07-teach.sh`][link-13], with one instance, the
first base backup failed at 192Mi in two of the three runs that tried it, and
the cause was not captured. At 384Mi the sidecar's cgroup peaked at 216920064
bytes (207 MiB, page cache included) and the kernel killed nothing (step 16i).
The YAML below is what steps 1 to 18 recorded; for your own cluster, start at
384Mi and measure.

```yaml
apiVersion: barmancloud.cnpg.io/v1
kind: ObjectStore
metadata: {name: store, namespace: p08-07-db}
spec:
  retentionPolicy: "7d"
  configuration:
    destinationPath: s3://backups/
    endpointURL: http://p08-07-garage:3900
    s3Credentials:
      accessKeyId: {name: garage-credentials, key: ACCESS_KEY_ID}
      secretAccessKey: {name: garage-credentials, key: ACCESS_SECRET_KEY}
    wal: {compression: gzip}
  instanceSidecarConfiguration:
    resources: {requests: {cpu: 20m, memory: 64Mi}, limits: {memory: 192Mi}}
```

The Cluster itself follows. It has two instances, PostgreSQL 16.16 from a
minimal image pinned by digest, and superuser access turned off.
`shared_buffers` is 64MB and `max_connections` is 50 so that two instances
fit on a small host. `resources` sets requests and a memory limit. The
`plugins` stanza points the WAL archiver at the object store. The manifest
spells out the Pod security fields that the operator would otherwise choose
for the instance Pods. `podSecurityContext` is the Pod's `securityContext`,
and `securityContext` is the one every container gets. Both run as UID 26,
the `postgres` user the image declares, with `RuntimeDefault` seccomp, no
privilege escalation, a read-only root filesystem and all capabilities
dropped. `fsGroup: 26` lets that user write the data volume. The top-level
`seccompProfile` sets the same profile for every Pod and container.

```yaml
apiVersion: postgresql.cnpg.io/v1
kind: Cluster
metadata: {name: db, namespace: p08-07-db}
spec:
  instances: 2
  imageName: ghcr.io/cloudnative-pg/postgresql:16.16-minimal-trixie@sha256:7476a580f4d3ba287256d572cef52061d1579d9c2c77f77865f96b0fae080364
  enableSuperuserAccess: false
  seccompProfile: {type: RuntimeDefault}
  podSecurityContext: {runAsNonRoot: true, runAsUser: 26, runAsGroup: 26, fsGroup: 26, seccompProfile: {type: RuntimeDefault}}
  securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, runAsNonRoot: true, capabilities: {drop: ["ALL"]}, seccompProfile: {type: RuntimeDefault}}
  bootstrap:
    initdb: {database: app, owner: app, secret: {name: db-app-credentials}}
  storage: {size: 1Gi}
  postgresql:
    parameters: {shared_buffers: 64MB, max_connections: "50"}
  resources:
    requests: {cpu: 100m, memory: 256Mi}
    limits: {memory: 512Mi}
  plugins:
    - name: barman-cloud.cloudnative-pg.io
      isWALArchiver: true
      parameters: {barmanObjectName: store}
```

Apply the object store, then the Cluster.

```bash
kubectl apply -f objectstore.yaml
kubectl apply -f cluster.yaml
```

<!-- gate: output -->
```
objectstore.barmancloud.cnpg.io/store created
```

<!-- gate: output -->
```
Warning: This cluster has no synchronous replication configured. A primary failure can cause data loss for transactions not yet replicated. Consider configuring .spec.postgresql.synchronous to protect against data loss.
cluster.postgresql.cnpg.io/db created
```

The warning is expected. Without synchronous replication, a primary failure
can lose transactions that were not yet replicated, and the webhook says so
at admission time. The lab accepts that trade-off for now.

The Cluster was healthy 87.5 seconds after the apply in this recording. An
earlier recording took 175.4 s and the first took 471.0 s for the same
Cluster. The time varies with image pulls and with the load on the host.

```bash
kubectl -n "$NS" get cluster db
kubectl -n "$NS" get pods -o custom-columns=NAME:.metadata.name,READY:.status.containerStatuses[*].ready,CONTAINERS:.spec.containers[*].name
```

<!-- gate: output -->
```
NAME   AGE   INSTANCES   READY   STATUS                     PRIMARY
db     87s   2           2       Cluster in healthy state   db-1
```

<!-- gate: output -->
```
NAME   READY   CONTAINERS
db-1   true    postgres
db-2   true    postgres
```

Each instance Pod has one container, `postgres`. The `NS` variable holds the
database namespace, `p08-07-db`. Where is the plugin sidecar? The next two
checks read the security fields back from the Pod, and the second one also
lists the Pod's init containers.

```bash
kubectl -n "$NS" get pod db-1 -o jsonpath='automount={.spec.automountServiceAccountToken} nonroot={.spec.securityContext.runAsNonRoot} readonly={.spec.containers[0].securityContext.readOnlyRootFilesystem} escalate={.spec.containers[0].securityContext.allowPrivilegeEscalation}{"\n"}'
```

<!-- gate: output -->
```
automount=false nonroot=true readonly=true escalate=false
```

```bash
kubectl -n "$NS" get pod db-1 -o jsonpath='seccomp={.spec.securityContext.seccompProfile.type} drop={.spec.containers[0].securityContext.capabilities.drop[0]} initContainers={.spec.initContainers[*].name}{"\n"}'
```

<!-- gate: output -->
```
seccomp=RuntimeDefault drop=ALL initContainers=bootstrap-controller plugin-barman-cloud bootstrap-instance
```

The init container list answers the question: the plugin sidecar,
`plugin-barman-cloud`, is an init container of the instance Pod, next to the
operator's own `bootstrap-controller` and `bootstrap-instance`. That is why
`postgres` is the only regular container.

From the left in the first line: the ServiceAccount token is not mounted, the
Pod runs as non-root, its root filesystem is read-only, and privilege
escalation is off. The second line adds the `RuntimeDefault` seccomp profile
and the dropped capabilities. The Cluster manifest asks for these fields, and
the readback shows that the Pod has them. The checks do not read every
container. The namespace's `restricted` level checks them all at admission. It
admitted every Pod of the Cluster, init containers included, and it would have
refused one that missed a field. Since CloudNativePG 1.31.0, the operator sets
`automountServiceAccountToken: false` on instance Pods. See the [1.31.0
release notes][v131].

The Cluster reports its shutdown setting and its timeline next.

```bash
kubectl -n "$NS" get cluster db -o jsonpath='smartShutdownTimeout={.spec.smartShutdownTimeout} timeline={.status.timelineID}{"\n"}'
```

<!-- gate: output -->
```
smartShutdownTimeout=0 timeline=1
```

The default for `smartShutdownTimeout` changed in 1.31.0, as the Threats
section says. This Cluster is new, so it has 0. The timeline is 1, because
nothing has been promoted yet. The [release notes][v131] list the change
under important changes.

The last check is the status summary from the `kubectl cnpg` plugin. The
`sed` and `grep` filters keep only the lines that matter here.

```bash
kubectl cnpg status db -n "$NS" | sed -n '/^Cluster Summary/,/^Continuous Backup/p' | grep -E '^(Primary instance|Status|Instances|Ready instances|Current Write LSN|Continuous)' | cut -c1-100
```

<!-- gate: output -->
```
Primary instance:        db-1
Status:                  Cluster in healthy state 
Instances:               2
Ready instances:         2
Current Write LSN:       0/404BD28 (Timeline: 1 - WAL File: 000000010000000000000004)
Continuous Backup status (Barman Cloud Plugin)
```

The last line starts the backup block. The plugin reports backup state
there, where a Cluster without the plugin would report it in its own status
fields.

### Step 7b: the policy at work

This step is a deliberate action. A default-deny policy that nobody tests is
a claim, not a control. The script's `probe` helper starts a short-lived Pod
in the namespace it is given and opens a TCP connection to port 5432 of the
`db-rw` Service in the database namespace. The probe Pod carries the
baseline: non-root with UID 26, `RuntimeDefault` seccomp, no token mount, no
privilege escalation, a read-only root filesystem, all capabilities dropped,
and requests with a memory limit. It runs as the `lab-client` ServiceAccount.
It runs once from `p08-07-other` and once from `p08-07-db`. The `probe`
helper in the script holds its manifest, shown here for `probe-other`. The
script writes it and nothing else in the chapter applies it.

```yaml
apiVersion: v1
kind: Pod
metadata: {name: probe-other, namespace: p08-07-other}
spec:
  restartPolicy: Never
  serviceAccountName: lab-client
  automountServiceAccountToken: false
  securityContext: {runAsNonRoot: true, runAsUser: 26, runAsGroup: 26, seccompProfile: {type: RuntimeDefault}}
  containers:
    - name: probe
      image: ghcr.io/cloudnative-pg/postgresql:16.16-minimal-trixie@sha256:7476a580f4d3ba287256d572cef52061d1579d9c2c77f77865f96b0fae080364
      securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
      resources: {requests: {cpu: 10m, memory: 16Mi}, limits: {memory: 64Mi}}
      command: ["bash", "-c", 'timeout 5 bash -c "exec 3<>/dev/tcp/db-rw.p08-07-db.svc/5432" 2>/dev/null; case $? in 0) echo "5432: connected" ;; 124) echo "5432: timed out" ;; *) echo "5432: refused" ;; esac']
```

```bash
probe "$OTHER" probe-other
probe "$NS" probe-same
```

<!-- gate: output -->
```
5432: timed out
```

<!-- gate: output -->
```
5432: connected
```

The Pod in the other namespace times out, because the default-deny policy
drops its packets. The Pod in the same namespace connects, because the allow
rules admit it. The check would fail the step if the policy were missing.

### Step 8: data and a base backup through the plugin

The commands use the `sql` helper, which runs a query with `psql` inside
the primary Pod as the `postgres` superuser, in the `app` database. `NS`
holds the namespace `p08-07-db`. The queries that change data first run
`SET ROLE app`, so the tables belong to the `app` role.

Create two tables as the `app` role, then add 2000 orders. One in four is
shipped and the rest are pending.

```bash
sql "SET ROLE app; CREATE TABLE orders (id serial PRIMARY KEY, item text NOT NULL, status text NOT NULL, created_at timestamptz DEFAULT now()); CREATE TABLE ticks (id bigserial PRIMARY KEY, src text, ts timestamptz DEFAULT clock_timestamp());"
sql "SET ROLE app; INSERT INTO orders (item, status) SELECT 'book-' || g, CASE WHEN g % 4 = 0 THEN 'shipped' ELSE 'pending' END FROM generate_series(1, 2000) g;"
sql "SELECT status, count(*) FROM orders GROUP BY status ORDER BY status"
```

<!-- gate: output -->
```
pending|1500
shipped|500
```

A base backup is a copy of the data files at one moment. This `Backup`
asks the Barman Cloud plugin to take it. `method: plugin` hands the work to
the plugin, which writes to the object store named in the Cluster's plugin
parameters.

```yaml
apiVersion: postgresql.cnpg.io/v1
kind: Backup
metadata: {name: base-1, namespace: p08-07-db}
spec:
  cluster: {name: db}
  method: plugin
  pluginConfiguration: {name: barman-cloud.cloudnative-pg.io}
```

```bash
kubectl apply -f backup.yaml
```

<!-- gate: output -->
```
backup.postgresql.cnpg.io/base-1 created
```

The base backup completed 15.4 seconds after it was requested.

```bash
kubectl -n "$NS" get backup base-1
```

<!-- gate: output -->
```
NAME     AGE   CLUSTER   METHOD   PHASE       ERROR
base-1   15s   db        plugin   completed
```

A completed backup does not prove that WAL is leaving the cluster. Read the
`ContinuousArchiving` condition on the Cluster for that.

```bash
kubectl -n "$NS" get cluster db -o jsonpath='{range .status.conditions[?(@.type=="ContinuousArchiving")]}{.type}={.status} {.reason}{"\n"}{end}'
```

<!-- gate: output -->
```
ContinuousArchiving=True ContinuousArchivingSuccess
```

Force a WAL switch, then read PostgreSQL's own archiver counters.

```bash
sql "SELECT pg_switch_wal() IS NOT NULL AS switched"
```

<!-- gate: output -->
```
t
```

```bash
sql "SELECT archived_count > 0 AS wal_archived, failed_count FROM pg_stat_archiver"
```

<!-- gate: output -->
```
t|0
```

`archived_count` is above zero, and `failed_count` is 0.

The Garage bucket should hold the base backup and the WAL segments.

```bash
docker exec "$GARAGE" /garage bucket info "$BUCKET" 2>/dev/null | grep -E '^(Size|Objects)'
```

<!-- gate: output -->
```
Size:            36.4 MB (34.7 MiB)
Objects:         7
```

An empty bucket after a completed backup means the plugin is writing
somewhere else. Check the Cluster's plugin parameters first.

### Step 9: a ScheduledBackup

A `ScheduledBackup` takes base backups on a cron schedule and creates the
`Backup` resources for you.

```yaml
apiVersion: postgresql.cnpg.io/v1
kind: ScheduledBackup
metadata: {name: nightly, namespace: p08-07-db}
spec:
  schedule: "0 0 2 * * *"   # six fields, seconds first
  immediate: true
  method: plugin
  backupOwnerReference: self
  cluster: {name: db}
  pluginConfiguration: {name: barman-cloud.cloudnative-pg.io}
```

The schedule has six fields because the first one is the seconds. This one
runs at 02:00:00 every day. `immediate: true` also takes a backup as soon as
the object is created, so you do not wait for 02:00 to see the first one.

```bash
kubectl apply -f scheduled.yaml
kubectl -n "$NS" get scheduledbackup nightly -o custom-columns=NAME:.metadata.name,LAST:.status.lastScheduleTime,NEXT:.status.nextScheduleTime
```

<!-- gate: output -->
```
scheduledbackup.postgresql.cnpg.io/nightly created
```

<!-- gate: output -->
```
NAME      LAST                   NEXT
nightly   2026-12-12T10:35:33Z   2026-12-13T02:00:00Z
```

The next run is `2026-12-13T02:00:00Z`. Now list the backups.

```bash
kubectl -n "$NS" get backup -o custom-columns=NAME:.metadata.name,METHOD:.spec.method,PHASE:.status.phase
kubectl cnpg status db -n "$NS" | sed -n '/^Continuous Backup/,/^$/p'
```

<!-- gate: output -->
```
NAME                     METHOD   PHASE
base-1                   plugin   completed
nightly-20261212103533   plugin   completed
```

<!-- gate: output -->
```
Continuous Backup status (Barman Cloud Plugin)
ObjectStore / Server name:      store/db
First Point of Recoverability:  2026-12-12 15:35:22 PKT
Last Successful Backup:         2026-12-12 15:35:37 PKT
Last Failed Backup:             -
Working WAL archiving:          OK
WALs waiting to be archived:    0
Last Archived WAL:              000000010000000000000004   @   2026-12-12T10:35:33.579875Z
Last Failed WAL:                -
```

The `Cluster` object has two status fields with similar names. With the
plugin they stay empty:

```bash
kubectl -n "$NS" get cluster db -o jsonpath='firstRecoverabilityPoint={.status.firstRecoverabilityPoint} lastSuccessfulBackup={.status.lastSuccessfulBackup}{"\n"}'
```

<!-- gate: output -->
```
firstRecoverabilityPoint= lastSuccessfulBackup=
```

Read the backup state from the plugin block above, not from those fields.

`First Point of Recoverability` is the oldest time you can restore to. If
`Last Failed Backup` or `Last Failed WAL` shows a value, check it first. The
times print in `PKT`, the lab host's time zone, five hours ahead of UTC. The
`@` times on the last two lines are UTC.

The ObjectStore `store` sets `retentionPolicy: "7d"` in the recording.
Retention decides how far back you can recover, so choose the window before
you need it. The
[plugin's usage docs][plugin-usage]
cover the ObjectStore fields.

### Step 10: a bad DELETE and the point in time just before it

This step is a deliberate action. It runs a bad `DELETE` so you can restore
to the moment before it.

Count the orders, then record a target time before the mistake. Use a
timestamp with an explicit time zone. Recovery reads a timestamp with no zone
as UTC ([recovery docs][recovery]).

```bash
sql "SELECT count(*) AS orders_before FROM orders"
```

<!-- gate: output -->
```
2000
```

The script waits 3 seconds, reads the database clock as the target, and waits
3 more seconds, so the target sits between the count and the `DELETE`.

```bash
TARGET=$(sql "SELECT to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD\"T\"HH24:MI:SS.US\"+00:00\"')")
echo "recovery target: $TARGET"
```

<!-- gate: output -->
```
recovery target: 2026-12-12T10:35:48.315429+00:00
```

Now the mistake. It matches the 1500 pending orders.

```bash
sql "SET ROLE app; DELETE FROM orders WHERE status = 'pending'"
sql "SELECT count(*) AS orders_after FROM orders"
```

<!-- gate: output -->
```
500
```

Close the WAL segment that holds the `DELETE`, so it is archived.

```bash
sql "SELECT pg_switch_wal() IS NOT NULL AS switched"
```

<!-- gate: output -->
```
t
```

The script then waits until `last_archived_wal` changes, and prints:

<!-- gate: output -->
```
the WAL holding the DELETE is archived: yes
```

A restore can only replay WAL that reached the archive. PostgreSQL stops
recovery at the first transaction that commits after the target time, so the
archive must hold at least one commit after the target. Here that commit is
the `DELETE`. If the archive ended before the target, recovery would fail
instead of stopping early ([recovery docs][recovery]). That is why the script
switches the WAL and waits for the segment to be archived before it restores.

### Step 11: a point-in-time restore into a new Cluster

Restore into a new Cluster, `db-pitr`. The live cluster `db` stays as it is.

The WAL archive matters more than the base backup for the recovery point. A
base backup is one copy of the data files, taken at one moment, and it can
only restore to that moment. Every later change is in the write-ahead log,
which PostgreSQL writes before it changes a data file. A restore copies the
base backup into place and replays WAL on top of it. The newest point you
can restore to is set by the last WAL that reached the archive, not by the
last base backup. The target here is after the last successful backup, so
only the archived WAL can reach it.

The `externalClusters` entry names the same ObjectStore, `store`, and the
`serverName` the live cluster archives under, `db`. `recoveryTarget.targetTime`
stops recovery at the target.

```yaml
apiVersion: postgresql.cnpg.io/v1
kind: Cluster
metadata: {name: db-pitr, namespace: p08-07-db}
spec:
  instances: 1
  imageName: ghcr.io/cloudnative-pg/postgresql:16.16-minimal-trixie@sha256:7476a580f4d3ba287256d572cef52061d1579d9c2c77f77865f96b0fae080364
  enableSuperuserAccess: false
  seccompProfile: {type: RuntimeDefault}
  podSecurityContext: {runAsNonRoot: true, runAsUser: 26, runAsGroup: 26, fsGroup: 26, seccompProfile: {type: RuntimeDefault}}
  securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, runAsNonRoot: true, capabilities: {drop: ["ALL"]}, seccompProfile: {type: RuntimeDefault}}
  storage: {size: 1Gi}
  postgresql:
    parameters: {shared_buffers: 64MB, max_connections: "50"}
  resources:
    requests: {cpu: 100m, memory: 256Mi}
    limits: {memory: 512Mi}
  bootstrap:
    recovery:
      source: origin
      recoveryTarget: {targetTime: "2026-12-12T10:35:48.315429+00:00"}
  externalClusters:
    - name: origin
      plugin:
        name: barman-cloud.cloudnative-pg.io
        parameters: {barmanObjectName: store, serverName: db}
```

```bash
kubectl apply -f restore.yaml
```

<!-- gate: output -->
```
cluster.postgresql.cnpg.io/db-pitr created
```

`db-pitr` was healthy 66.5 seconds after the apply. Compare its data with
the live cluster.

```bash
sql "SELECT status, count(*) FROM orders GROUP BY status ORDER BY status" db-pitr
sql "SELECT count(*) AS orders_in_db_pitr FROM orders" db-pitr
```

<!-- gate: output -->
```
pending|1500
shipped|500
```

<!-- gate: output -->
```
2000
```

```bash
sql "SELECT count(*) AS orders_in_db FROM orders"
sql "SELECT timeline_id FROM pg_control_checkpoint()" db-pitr
```

<!-- gate: output -->
```
500
```

<!-- gate: output -->
```
2
```

`db-pitr` has all 2000 orders, 1500 pending and 500 shipped. The live
cluster has the 500 that survived the `DELETE`. `db-pitr` is on timeline 2,
so it has its own history and does not overwrite the live cluster's.

Recover into a new Cluster and compare. Do not rewind the live Cluster in
place. That discards the writes made after the mistake and leaves no copy to
check against. The lab stops at the comparison and then deletes `db-pitr`.
Moving the application to the restored Cluster, or copying the lost rows
back, is a decision for your incident, and it is not run here.

Two gaps in this manifest:

- It does not archive its own WAL. Before `db-pitr` takes writes, give it a
  `plugins` stanza with a unique `serverName`. The
  [recovery docs][recovery] cover it.
- A safety check refuses to archive into a non-empty archive. A fresh
  `serverName` keeps `db-pitr` away from the live cluster's WAL.

A Cluster you can write to is equivalent to PostgreSQL superuser access, so
limit who may create a restore Cluster that points at a backup store. The
[1.31.0 release notes][v131]
say the same about the editor roles. This Cluster sets
`enableSuperuserAccess: false`.

Restoring a whole cluster, with its volumes and objects, is covered in
[08.06](06-restore-drills-and-cluster-migration.md).

For the other recovery options, read the
[CloudNativePG recovery docs][recovery].
The ObjectStore fields, including the retention policy, are in the
[Barman Cloud plugin usage docs][plugin-usage].

### Step 12: a writer through the read-write Service, then a switchover

Steps 12 and 13 move the primary in the two ways the Cluster can change
it. A switchover is planned: the operator makes a healthy replica the
primary, and the old primary steps down. A failover is not planned: the
primary is lost, and the operator promotes a replica on its own. Both
run with a writer in the background, so the numbers show what a client
sees, not only what the operator reports.

The writer is `w-direct`. It inserts a row into the `ticks` table about
every 0.2 seconds through the `db-rw` Service, which routes to the current
primary. It logs a line for every attempt, with the time, `ok` or `fail`, and
the new row's id for an acknowledged insert. The lab can then count the
attempts that failed and check the acknowledged rows against the table
afterwards. This is `writer.sh`, which the script puts in a ConfigMap:

```bash
while :; do
  t=$(date +%s.%N)
  if out=$(psql -qtA -c "insert into ticks (src) values ('$SRC') returning id" 2>&1); then echo "$t ok $out"; else echo "$t fail $(printf %s "$out" | head -n 1 | cut -c1-200)"; fi
  sleep 0.2
done
```

The script runs it in a client Pod. The Pod carries the baseline. It runs as
the `lab-client` ServiceAccount from step 7, not as `default`. It does not
mount a token, it runs as UID 26, and it
reads the `app` password from the `db-app-credentials` Secret. The script's
`client` function writes this manifest, here for `w-direct`. The same
function makes the other three clients in step 14, with a different `name`,
`PGHOST`, script and `SRC`.

```yaml
apiVersion: v1
kind: Pod
metadata: {name: w-direct, namespace: p08-07-db}
spec:
  restartPolicy: Never
  serviceAccountName: lab-client
  automountServiceAccountToken: false
  securityContext: {runAsNonRoot: true, runAsUser: 26, runAsGroup: 26, seccompProfile: {type: RuntimeDefault}}
  containers:
    - name: app
      image: ghcr.io/cloudnative-pg/postgresql:16.16-minimal-trixie@sha256:7476a580f4d3ba287256d572cef52061d1579d9c2c77f77865f96b0fae080364
      command: ["bash", "/scripts/writer.sh"]
      env:
        - {name: HOME, value: /tmp}
        - {name: PGHOST, value: db-rw}
        - {name: PGUSER, value: app}
        - {name: PGDATABASE, value: app}
        - {name: PGCONNECT_TIMEOUT, value: "10"}
        - {name: SRC, value: direct}
        - {name: PGPASSWORD, valueFrom: {secretKeyRef: {name: db-app-credentials, key: password}}}
      securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
      resources: {requests: {cpu: 20m, memory: 32Mi}, limits: {memory: 128Mi}}
      volumeMounts: [{name: tmp, mountPath: /tmp}, {name: scripts, mountPath: /scripts}]
  volumes: [{name: tmp, emptyDir: {}}, {name: scripts, configMap: {name: client-scripts}}]
```

In this step the primary is db-1 and the replica is db-2. The variable
`$NS` is the lab namespace, p08-07-db, and `$NEW` is db-2. The lab asks
the operator to promote db-2:

```bash
kubectl cnpg promote db "$NEW" -n "$NS" | tail -n 1
```

<!-- gate: output -->
```
# ...
Node db-2 in cluster db will be promoted
```

The new primary was named 10.7 seconds after the request. The Cluster
was healthy again 21.1 seconds after it. A switchover waits until the
new primary holds the data the old primary last published on the
primary Lease, so the promotion is not a blind jump. The release notes
describe that wait and the `PromotionHeldBack` event that reports it
[1.31.0 release notes][v131].

The lab's `primary` and `cl` helpers read the current primary and one
field of the Cluster. Together they show that the new primary took over
and that the timeline moved from 1 to 2:

```bash
echo "primary $(primary), timeline $(cl '{.status.timelineID}')"
```

<!-- gate: output -->
```
primary db-2, timeline 2
```

The lab's `app_view` helper reads a writer's log and prints the attempts and
the failures in a window of time, from the request to now, with each failure
message counted. The writer made 39 attempts. One of them failed, at 0.8
seconds into the window:

```bash
app_view w-direct "$W0" "$(now)"
```

<!-- gate: output -->
```
w-direct: 39 attempts, 1 failed; first failure 0.8 s and last failure 0.8 s into the window
  1 x psql: error: connection to server at "db-rw" (<ip>), port 5432 failed: timeout expired
```

The transcript shows the Service address as `<ip>`. One failed attempt
in 39 is one run's sample. It is not a measure of downtime, and the next
recording may show more or fewer.

Look at the Cluster status to confirm the roles:

```bash
kubectl cnpg status db -n "$NS" | sed -n '/^Instances status/,/^$/p' | cut -c1-100
```

<!-- gate: output -->
```
Instances status
Name  Current LSN  Replication role  Status  QoS        Manager Version  Node
----  -----------  ----------------  ------  ---        ---------------  ----
db-2  0/7013A10    Primary           OK      Burstable  1.31.0           p08-07-lab-control-plane
db-1  0/7013A10    Standby (async)   OK      Burstable  1.31.0           p08-07-lab-control-plane
```

db-2 is the primary. The old primary, db-1, is now a standby. Its
replication role reads `Standby (async)`, which means the cluster in
this chapter replicates asynchronously. The primary does not wait for
the standby before it acknowledges a write. Step 13 depends on that
detail, and so does the data check there. A later recording shows what the
detail can cost: [steps 13b to 13k][sync] cut the standbys off and lost
44 acknowledged inserts.

### Step 13: a failover, with the primary Pod deleted

This step starts with db-2 as the primary, and it deletes that Pod with a
one second grace period. The Pod stops almost at once, and the operator
is not asked to switch roles first. The variable `$OLD` is db-2 here. This
step is a deliberate action on the lab cluster.

```bash
kubectl -n "$NS" delete pod "$OLD" --grace-period=1 --wait=false
```

<!-- gate: output -->
```
pod "db-2" deleted from p08-07-db namespace
```

The new primary, db-1, was named 24.9 seconds after the delete. The
Cluster had two healthy instances 40.6 seconds after the delete. The
timeline is now 3:

```bash
echo "primary $(primary), timeline $(cl '{.status.timelineID}')"
```

<!-- gate: output -->
```
primary db-1, timeline 3
```

The writer made 62 attempts and saw 4 of them fail. Two failures were
connect timeouts and two were `the database system is shutting down`, between
0.8 and 11.6 seconds into the window.

```bash
app_view w-direct "$W0" "$(now)"
```

<!-- gate: output -->
```
w-direct: 62 attempts, 4 failed; first failure 0.8 s and last failure 11.6 s into the window
  2 x psql: error: connection to server at "db-rw" (<ip>), port 5432 failed: timeout expired
  2 x psql: error: connection to server at "db-rw" (<ip>), port 5432 failed: FATAL:  the database system i
```

Next, the lab checks that no acknowledged write was lost. It takes the
inserts the writer logged as `ok`, then the rows that are in the table.
`sql` is one of the lab's shell helpers, and it runs the query it is
given.

```bash
kubectl -n "$NS" logs w-direct | awk '$2=="ok"{print $3}' | LC_ALL=C sort >acked.txt
sql "SELECT id FROM ticks WHERE src = 'direct'" | LC_ALL=C sort >present.txt
echo "acknowledged inserts: $(wc -l <acked.txt), missing afterwards: $(LC_ALL=C comm -23 acked.txt present.txt | wc -l)"
```

<!-- gate: output -->
```
acknowledged inserts: 115, missing afterwards: 0
```

All 115 acknowledged inserts were still in the table afterwards.

The operator records the change as two events. Read them with:

```bash
kubectl -n "$NS" get events --field-selector involvedObject.name=db --sort-by=.lastTimestamp -o custom-columns=REASON:.reason,MESSAGE:.message | tail -n 2 | cut -c1-110
```

<!-- gate: output -->
```
FailingOver                   Current primary isn't healthy, initiating a failover from db-2
FailoverTarget                Failing over from db-2 to db-1
```

`FailingOver` says the primary is unhealthy and that a failover from
db-2 has started. `FailoverTarget` names db-1 as the instance the
failover moves to.

**Failover timing varies.** The lab made six recordings of this step. The
replacement primary was named 5.5, 22.6, 23.0, 25.7, 26.3 and 24.9 seconds
after the primary Pod was deleted. Only the last of those is in
`examples/security-lab/evidence/08-07.txt`, and the output above comes from
that run. The other five are not in the transcript, so treat them as the
lab's notes, not as evidence you can check.

The spread probably comes from the primary Lease. The failover page lists
the defaults: `leaseDurationSeconds` is 15, and `releasedLeaseDurationSeconds`
is 1. When the deleted primary does not release its Lease, a replica can
promote only once the Lease has been unchanged for the lease duration, and
that wait differs from run to run. This cause comes from the [failover
page][failover]. The lab did not test it, and the recordings did not check
which path each run took.

**A Lease alone cannot prevent split-brain.** The Threats section has the
Lease, the isolation check and Coroot's test of 1.30.0 in one place. This lab
deletes a Pod. The old primary is gone, not cut off. There is no network
partition, and the partition is the condition under which split-brain can
happen. So this run does not prove or disprove split-brain, and it is not the
case [13.03][c1303] covers.

The zero in "missing afterwards" is also a single run's result. The cluster
replicates asynchronously, and the failover page says that without
synchronous replication "some data loss is expected and accepted during
failover". This run had no loss. It does not show that loss cannot happen.
[Steps 13b to 13k][sync] have the measured case: with the standbys cut
off, asynchronous replication lost 44 of 116 acknowledged inserts.

`failoverDelay` is the other lever. It defaults to 0 seconds. A value above 0
makes the operator wait that long, with the primary unhealthy, before it
starts a failover. The cost is a longer outage. The Threats section gives
Coroot's result for a delay of 30 seconds, and [13.03][c1303] has the full
test.

### Steps 13b to 13k: synchronous against asynchronous replication, measured

Step 13 showed a failover with no loss, and it said that one run cannot
show that loss is impossible. This block measures the setting that decides
it, which is synchronous replication. The numbers come from a later
recording of [`labs/08-07-sync.sh`][link-12]. That script ran on a GitHub
Actions runner, on a one-node kind cluster, with a three-instance Cluster,
and the standbys share the primary's node. Steps 1 to 18 stay asynchronous,
two-instance runs, and their numbers do not mix with these. The
[transcript][link-02] has the later recording after step 18, under its own
header, as steps 13b to 13k.

The Cluster starts asynchronous, with no `synchronous` stanza. The script
patches the stanza to `required`, then to `preferred`, and takes the same
measurements under each setting. It fences standbys, which keeps their Pods
and stops PostgreSQL in them ([fencing page][fencing]). It cuts replication
with a NetworkPolicy, and by ending the WAL sender backends. The `lat`,
`standbys_gone` and `failover_cut` commands below are the script's own shell
helpers. The full Cluster manifest is the `cat cluster.yaml` at the top of
step 13c in the transcript, and the writer Pod and the policies are in the
script, so this block shows commands and output only. The transcript does not
print the two `kubectl annotate` commands inside the fence helpers, and the
script holds them.

**What it costs when nothing is wrong.** With the Cluster asynchronous,
`pg_stat_replication` lists both standbys as `async`. The `lat` helper times
three runs of 400 single-row inserts, each its own transaction, with `psql`
inside the primary, after a discarded warm-up of 100.

```bash
sql "SELECT application_name, state, sync_state FROM pg_stat_replication ORDER BY 1"
lat async
```

<!-- gate: output -->
```
db-2|streaming|async
db-3|streaming|async
# ...
on db-1:
  run 1, 400 inserts: median 0.30 ms, p95 0.58 ms, max 1.82 ms
  run 2, 400 inserts: median 0.32 ms, p95 0.56 ms, max 1.72 ms
  run 3, 400 inserts: median 0.32 ms, p95 0.61 ms, max 1.48 ms
```

The failover of step 13e comes next in the script, so db-1 is no longer the
primary when `required` is set. The script therefore times `async` again on
the new primary, db-2, and then patches the Cluster to `required` with
`method: any` and `number: 1` and times that on db-2 too. The operator wrote
all three Pod names into `synchronous_standby_names`, and both standbys now
show `quorum` in `sync_state`.

```bash
lat async-after
kubectl -n "$NS" patch cluster db --type merge -p '{"spec":{"postgresql":{"synchronous":{"method":"any","number":1,"dataDurability":"required"}}}}'
sql "show synchronous_standby_names"
sql "SELECT application_name, state, sync_state FROM pg_stat_replication ORDER BY 1"
lat required
```

<!-- gate: output -->
```
on db-2:
  run 1, 400 inserts: median 0.30 ms, p95 0.60 ms, max 1.50 ms
  run 2, 400 inserts: median 0.28 ms, p95 0.59 ms, max 2.52 ms
  run 3, 400 inserts: median 0.29 ms, p95 0.72 ms, max 2.40 ms
# ...
cluster.postgresql.cnpg.io/db patched
# ...
ANY 1 ("db-1","db-2","db-3")
# ...
db-1|streaming|quorum
db-3|streaming|quorum
# ...
on db-2:
  run 1, 400 inserts: median 0.51 ms, p95 0.72 ms, max 2.65 ms
  run 2, 400 inserts: median 0.53 ms, p95 0.80 ms, max 2.08 ms
  run 3, 400 inserts: median 0.52 ms, p95 0.66 ms, max 1.94 ms
```

On the same primary, the median commit went from 0.28 to 0.30 ms
asynchronous to 0.51 to 0.53 ms with `required`, about 0.23 ms more. The two
asynchronous figures, one on each side of the failover, differ by at most
0.04 ms, so the failover did not move the baseline. The p95 ranges overlap
(0.59 to 0.72 ms against 0.66 to 0.80 ms), and 400 inserts are too few to
read a p99 from, so only the median is a result here. The figures are for
`synchronous_commit = on`, the default, which the transcript shows. A client
can lower it per session or transaction and so opt out of the guarantee.
Each commit now waits
for one standby to confirm the WAL, as the
[PostgreSQL documentation][pg-warm-standby] describes. The standbys sit on the
primary's node, so the figures hold no network hop between zones. Read them as a
floor, not as the cost in your cluster.

**The standbys gone, the primary alive.** The `standbys_gone` helper fences
standbys for a number of one-second passes while a writer inserts one row
every 0.2 s. Each pass runs two queries, so a fence lasts longer than its
number of passes. Read the stuck-insert times, not the labels.

With the Cluster still asynchronous (step 13d), fencing both standbys
changed nothing. 64 of 64 inserts were acknowledged, the longest took under
0.05 s, and `synchronous_standby_names` stayed empty. With `required`
and one standby fenced (step 13g), the result was the same: 63 of 63
acknowledged, the longest 0.1 s, and the list unchanged, so the other
standby could still confirm each commit. With both fenced, the writer
stalled. The script does not time the fence itself, so read the 10.9 s below
against the 1.4 s line in the output, not as a timed fence:

```bash
standbys_gone required 8 2
```

<!-- gate: output -->
```
fenced: db-1 db-3
synchronous_standby_names before: 'ANY 1 ("db-1","db-2","db-3")'; after 8 s: 'ANY 1 ("db-1","db-2","db-3")'; changed after: never s
most backends waiting on SyncRep at once: 1
both standbys were streaming again 1.4 s after the fence was lifted
g-required-2: 18 attempts finished, 18 acknowledged, 0 failed; longest single insert 10.9 s; longest gap between acknowledgements 11.1 s
```

One backend waited in the `SyncRep` wait event, which PostgreSQL describes
as waiting for confirmation from a remote server ([monitoring statistics
page][pg-monitoring]). Its insert took 10.9 s and then succeeded, which is
about as long as no standby was streaming. The list never changed, so under
`required` the primary kept waiting for standbys that were not there. This
is the cost the replication page names: with `required`, writes pause when
the required number of standbys is unavailable. The page advises it "in
clusters with at least three instances, to tolerate the loss of one of them"
([replication page][cnpg-repl]).

`preferred` is the other setting. The replication page says writes then
continue with fewer standbys than requested, and warns that this "may result
in data loss if all standbys become unavailable". The lab patched the
Cluster to it and fenced both standbys for 20 passes:

```bash
kubectl -n "$NS" patch cluster db --type merge -p '{"spec":{"postgresql":{"synchronous":{"dataDurability":"preferred"}}}}'
standbys_gone preferred 20 2
```

<!-- gate: output -->
```
cluster.postgresql.cnpg.io/db patched
# ...
fenced: db-2 db-3
synchronous_standby_names before: 'ANY 1 ("db-2","db-3")'; after 20 s: ''; changed after: 21.7 s
most backends waiting on SyncRep at once: 1
both standbys were streaming again 1.4 s after the fence was lifted
g-preferred-2: 31 attempts finished, 31 acknowledged, 0 failed; longest single insert 23.2 s; longest gap between acknowledgements 23.4 s
```

The list did not empty at once. It went empty 21.7 s after the fence began.
The replication page says only healthy replicas are listed, and a fenced Pod
is not Ready. The default readiness probe fails three times, 10 s apart,
before the Pod counts as unready ([instance manager page][im]). That fits
21.7 s, but the run did not isolate the cause. The insert that was waiting
when the fence began took 23.2 s, close to the length of the fence. The
script does not time the fence itself, so this recording cannot say whether
that insert finished before or after the standbys came back, and it does
not show a write completing while they were gone. The writer sends one
insert at a time, so one stuck insert hides everything behind it, and the
lab did not test a fresh insert after the list emptied.

**The primary deleted while the standbys are cut off.** The `failover_cut`
helper starts a writer, cuts replication, waits 8 s, and deletes the primary
Pod with a one second grace period. It then counts the inserts the client
was told succeeded and looks for them on the new primary. This step is a
deliberate fault on the lab cluster. First with the Cluster asynchronous
(step 13e):

```bash
failover_cut async
```

<!-- gate: output -->
```
backends waiting on SyncRep: 0
primary db-1 is at 0/50DEFB0, timeline 1
db-2 has received WAL up to 0/50DCE90, 8680 bytes behind the primary
db-3 has received WAL up to 0/50DCE90, 8880 bytes behind the primary
a new primary (db-2) was named 6.5 s after the delete; timeline 2
the Cluster was healthy with three instances 16.9 s after the delete
from the cut to the new primary's name:
c-async: 48 attempts finished, 45 acknowledged, 3 failed; longest single insert 0.1 s; longest gap between acknowledgements 0.3 s
  first failure: psql: error: connection to server at "db-rw" (<ip>), port 5432 failed: FATAL:  the database system is shutting
acknowledged inserts: 116; rows the new primary holds: 73; acknowledged but missing: 44; present but never acknowledged: 1
```

Both standbys were behind the primary, by 8680 and 8880 bytes, and the
writer went on with no wait. Of 116 acknowledged inserts, 44 were not on the
new primary. This is the loss that the [failover page][failover] says to
expect without synchronous replication.

Step 13h ran the same fault with `required`:

```bash
failover_cut required
```

<!-- gate: output -->
```
backends waiting on SyncRep: 1
primary db-2 is at 0/5195C98, timeline 2
db-1 has received WAL up to 0/5195BD0, 200 bytes behind the primary
db-3 has received WAL up to 0/5195BD0, 200 bytes behind the primary
a new primary (db-1) was named 2.3 s after the delete; timeline 3
the Cluster was healthy with three instances 12.6 s after the delete
from the cut to the new primary's name:
c-required: 4 attempts finished, 1 acknowledged, 3 failed; longest single insert 0.1 s; longest gap between acknowledgements 0.3 s
  first failure: WARNING:  canceling the wait for synchronous replication and terminating connection due to administrator comma
acknowledged inserts: 53; rows the new primary holds: 54; acknowledged but missing: 0; present but never acknowledged: 1
```

One backend was waiting on `SyncRep` when the primary went away, and none of
the 53 acknowledged inserts was missing on the new primary. The writer
finished 4 attempts in the window, against 48 with asynchronous replication.
That fits one insert waiting for a confirmation that never came. The
transcript cuts the warning at 110 characters. The first failure was the
cancelled wait, and the client got no acknowledgement for that insert.

The new primary holds 54 rows for 53 acknowledged inserts. The asynchronous
run had one such row too. A row can be present without an acknowledgement,
because an error tells the client only that the acknowledgement did not
arrive. The [warm-standby page][pg-warm-standby] says the guarantee is only
that the application gets no acknowledgement before a standby has received
the WAL. It does not say that a commit without an acknowledgement is absent.
The lab did not check how the extra row reached the new primary. Make writes
safe to repeat, for example with a key, so that a client can retry without
adding a second row.

**Zero missing is not RPO zero on every failover.** The result above holds
for this fault. The cut blocked the writer, so almost nothing could be
acknowledged while the standbys were away, and the operator promoted a
standby that was only 200 bytes behind. With `ANY 1` on three instances, a
commit is acknowledged once one standby has it. If the primary and that one standby
are both lost, the surviving replica may not hold the commit, and the
operator may still promote it. `required` stops acknowledgements. It does not
make the operator choose the most advanced replica. The [failover
page][failover] says that "Synchronous replication reduces the risk, but
the promotion does not check it". Its answer is
`spec.postgresql.synchronous.failoverQuorum: true`, which makes the operator
fail over only when it can confirm that the synchronously committed data is
on the instance it would promote, and which applies to failovers, not
switchovers. The page presents the field as the native form of an
experimental feature. This lab did not run it.

**What this recording does not show.**

- Latency across zones. The standbys share the node. [13.03][c1303] covers
  the cross-region replica.
- `failoverQuorum`, described above, and `method: first`. Both are cited,
  not run.
- A `preferred` run with the primary deleted. Step 13i fenced the standbys
  and left the primary up.
- More than one recording of the failover and fence steps. Other revisions of
  the script did not finish on four runs, and the cause is not known. The
  transcript header has the details.
- A network partition between nodes. The cut was a NetworkPolicy and a
  terminated WAL sender, checked by an empty `pg_stat_replication`, not by a
  packet capture.

The [Cited, not run](#cited-not-run) section lists the rest.

**Footprint.** The footprint stayed small. The node container used 967.5 MiB
at the end of step 13j and peaked at 983 MiB over the run. The three Pods
used 137, 143 and 89 MiB, read from each Pod's cgroup `memory.current`.

```bash
docker stats --no-stream --format '{{.Name}} {{.MemUsage}}' "$NODE"
kubectl -n "$NS" get pods -l cnpg.io/cluster=db -o name | while read -r p; do echo "$p $(kubectl -n "$NS" exec "${p#pod/}" -c postgres -- cat /sys/fs/cgroup/memory.current 2>/dev/null | awk '{printf "%.0f MiB", $1/1048576}')"; done
```

<!-- gate: output -->
```
bookstore-control-plane 967.5MiB / 15.61GiB
# ...
pod/db-1 137 MiB
pod/db-2 143 MiB
pod/db-3 89 MiB
```

### Step 14: a Pooler in front of the read-write Service

Every client that opens its own connection to PostgreSQL costs the database
a backend process. A pooler keeps a small set of server connections and
lets many clients share them. Here the pooler is PgBouncer, run by the
operator as a `Pooler` resource. The image is PgBouncer 1.26.1, the default
the operator 1.31.0 ships with
([versions.go][versions]). The manifest below names the image by tag and by
index digest, as the baseline asks.

This is `pooler.yaml`, exactly as the lab applied it. The `template` takes a
Pod spec. It sets the Pod's `securityContext` with UID 998 and GID 996, the
`pgbouncer` user the image declares, and `RuntimeDefault` seccomp. It sets the
`pgbouncer` container's `securityContext` with no privilege escalation, a
read-only root filesystem and all capabilities dropped, and its resources.

```yaml
apiVersion: postgresql.cnpg.io/v1
kind: Pooler
metadata: {name: db-pooler-rw, namespace: p08-07-db}
spec:
  cluster: {name: db}
  instances: 2
  type: rw
  pgbouncer:
    image: ghcr.io/cloudnative-pg/pgbouncer:1.26.1@sha256:9f648625e11f67f5171f1edd31648c7d02a1a4a5e1b8adf7d4a9db30dce8c22b
    poolMode: transaction
    parameters: {max_client_conn: "200", default_pool_size: "5", query_wait_timeout: "300"}
  template:
    spec:
      securityContext: {runAsNonRoot: true, runAsUser: 998, runAsGroup: 996, seccompProfile: {type: RuntimeDefault}}
      containers:
        - name: pgbouncer
          securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, runAsNonRoot: true, capabilities: {drop: ["ALL"]}}
          resources: {requests: {cpu: 20m, memory: 32Mi}, limits: {memory: 96Mi}}
```

The `type: rw` field makes the pooler connect to the primary. The operator
makes a Service named for the Pooler, `db-pooler-rw`, and the pooled clients
connect to it. The pooler runs two instances, so the Service has two PgBouncer
Pods behind it.

The `poolMode` is `transaction`. In transaction mode a client holds a server
connection only for the length of one transaction. Session mode is the
PgBouncer default, and there a client keeps its server connection for as
long as it stays connected
([pool_mode in the PgBouncer config](https://www.pgbouncer.org/config.html)).
Transaction mode lets a small number of server connections serve many
clients. The cost is that a client cannot count on session state between
transactions. Session `SET` values, temporary tables and session-level
advisory locks do not carry from one transaction to the next, so the client
must not rely on them.

The lab sets `query_wait_timeout` to 300 seconds. The PgBouncer default is
120 seconds. That is how long a query may wait for a free server connection
before PgBouncer gives up on it
([config](https://www.pgbouncer.org/config.html)).

Apply the manifest, then wait for the Deployment before you start any client.
The pooler becomes a Deployment, and its Pods must be ready before the
Service can answer.

```bash
kubectl apply -f pooler.yaml
```

<!-- gate: output -->
```
pooler.postgresql.cnpg.io/db-pooler-rw created
```

```bash
kubectl -n "$NS" rollout status deploy/db-pooler-rw --timeout=240s
```

<!-- gate: output -->
```
Waiting for deployment "db-pooler-rw" rollout to finish: 0 of 2 updated replicas are available...
Waiting for deployment "db-pooler-rw" rollout to finish: 1 of 2 updated replicas are available...
deployment "db-pooler-rw" successfully rolled out
```

The lab waits for the Deployment before it starts the clients. An earlier
run started the clients before the pooler was ready. That race is why the
lab waits first.

Check that the pooler and its Services exist.

```bash
kubectl -n "$NS" get pooler,svc -o name
```

<!-- gate: output -->
```
pooler.postgresql.cnpg.io/db-pooler-rw
service/db-pooler-rw
service/db-r
service/db-ro
service/db-rw
```

Then check the security fields on one of the pooler Pods.

```bash
kubectl -n "$NS" get pod -l cnpg.io/poolerName=db-pooler-rw -o jsonpath='{.items[0].spec.securityContext.runAsNonRoot} {.items[0].spec.containers[0].securityContext.readOnlyRootFilesystem} {.items[0].spec.automountServiceAccountToken} {.items[0].spec.securityContext.seccompProfile.type} {.items[0].spec.containers[0].securityContext.capabilities.drop[0]}{"\n"}'
```

<!-- gate: output -->
```
true true  RuntimeDefault ALL
```

The Pod runs as non-root, its root filesystem is read-only, its seccomp
profile is `RuntimeDefault` and it drops all capabilities. The third
value is empty, which means the Pod has no `automountServiceAccountToken`
setting, so the default applies and the ServiceAccount token is mounted. That
is on purpose. The operator gives each Pooler a ServiceAccount of its own, and
a Role that allows `get` and `watch` on that one Pooler and on the Secrets it
uses, and `get`, `patch`, `update` and `watch` on its status ([Pooler RBAC in
the operator source][poolrbac]). The pooler's controller reads them through
the API, so setting `automountServiceAccountToken: false` on the pooler
template would take that away. The instance Pods differ: since 1.31.0 they set
`automountServiceAccountToken: false`, and the containers that need the API
get a projected token ([release notes][v131]).

The lab then starts three more clients with the same `client` function: a
second writer, `w-pool`, that runs `writer.sh` against `db-pooler-rw`, and two
long sessions, `s-direct` to `db-rw` and `s-pooled` to `db-pooler-rw`. A
session is one `psql` connection that prints its backend PID and then inserts
a row every half second until the connection ends. This is `session.sh`:

```bash
psql -qtA <<SQL
select 'session ' || pg_backend_pid();
insert into ticks (src) values ('$SRC') returning id \watch 0.5
SQL
echo "psql exited with status $? at $(date +%s)"
```

Before the pause in the next step, the two sessions were running. Their first
log lines show that each had started. The PIDs belong to the server backend the
session got.

```bash
kubectl -n "$NS" logs s-direct | head -n 1
```

<!-- gate: output -->
```
session 732
```

```bash
kubectl -n "$NS" logs s-pooled | head -n 1
```

<!-- gate: output -->
```
session 735
```

### Step 15: pause and resume around a rolling restart (not the documented use)

The pooler can be paused. Setting `spec.pgbouncer.paused` to `true` makes
the operator run PgBouncer `PAUSE`, and setting it to `false` runs `RESUME`
([connection pooling][cnpg-pooling]).
PgBouncer documents what `PAUSE` does. In transaction mode the open
transaction must complete. In session mode the client must disconnect. New
client connections to a paused database wait until `RESUME`
([usage](https://www.pgbouncer.org/usage.html)).

Upstream documents the pause for one job, a switchover. The [connection
pooling page][cnpg-pooling] ("Pausing connections", an Important box) says
that a future version will integrate the switchover with the pooler and use
`PAUSE` and `RESUME` to reduce the downtime clients see, and continues:

> Currently, you can achieve the same results by setting the `paused`
> attribute to `true`, issuing the switchover command through the `cnpg`
> plugin, and then restoring the `paused` attribute to `false`.

Step 15c runs that sequence. This step does something upstream does not
document: it pauses the pooler around `kubectl cnpg restart`, which rolls
every instance, and asks whether a pause keeps client sessions alive through
it. The recording answers that only for this one run, and upstream does not
claim it.

Two writers ran through the whole step, one through the read-write Service
and one through the pooler. Each summary below counts the attempts and
failures a writer made in one window, from the start of the step.

The lab patches the pooler to paused. It waits 8 seconds, then restarts the
cluster, which rolls its instances, waits until the Cluster is healthy again,
and then resumes the pooler.

```bash
kubectl -n "$NS" patch pooler db-pooler-rw --type merge -p '{"spec":{"pgbouncer":{"paused":true}}}'
```

<!-- gate: output -->
```
pooler.postgresql.cnpg.io/db-pooler-rw patched
```

```bash
kubectl cnpg restart db -n "$NS" | tail -n 1 | cut -c1-60
```

<!-- gate: output -->
```
# ...
db restarted
```

The restart printed an informational log line before `db restarted`. The
line is long and it does not change the result, so it is left out here.

```bash
kubectl -n "$NS" patch pooler db-pooler-rw --type merge -p '{"spec":{"pgbouncer":{"paused":false}}}'
```

<!-- gate: output -->
```
pooler.postgresql.cnpg.io/db-pooler-rw patched
```

The lab's own total for the pause was 40.8 seconds, from the patch that
paused the pooler to the patch that resumed it.

After the resume, the lab waited 8 seconds and read the end of both sessions.

```bash
echo "the direct session:"; kubectl -n "$NS" logs s-direct | tail -n 2 | cut -c1-100
```

<!-- gate: output -->
```
the direct session:
connection to server was lost
psql exited with status 2 at 1797071951
```

```bash
echo "the pooled session:"; kubectl -n "$NS" logs s-pooled | tail -n 2 | cut -c1-100
```

<!-- gate: output -->
```
the pooled session:
connection to server was lost
psql exited with status 2 at 1797071970
```

Both sessions ended with `connection to server was lost`. An earlier
recording ended the pooled session with `SSL connection has been closed
unexpectedly` first. That recording is not in the transcript. The lab did not
see a clean end for either session.

The writer summaries for this window are next. The direct writer made 108
attempts and 9 of them failed.

```bash
app_view w-direct "$W0" "$(now)"
```

<!-- gate: output -->
```
w-direct: 108 attempts, 9 failed; first failure 23.5 s and last failure 25.8 s into the window
  1 x psql: error: connection to server at "db-rw" (<ip>), port 5432 failed: Connection refused
  1 x psql: error: connection to server at "db-rw" (<ip>), port 5432 failed: timeout expired
  7 x psql: error: connection to server at "db-rw" (<ip>), port 5432 failed: FATAL:  the database system i
```

The pooled writer made 28 attempts and 16 of them failed. Twelve of the
failures came from PgBouncer, with the message `server login has been
failing, cached error: password authentication failed for user "app"`.

```bash
app_view w-pool "$W0" "$(now)"
```

<!-- gate: output -->
```
w-pool: 28 attempts, 16 failed; first failure 0.3 s and last failure 48.8 s into the window
  4 x psql: error: connection to server at "db-pooler-rw" (<ip>), port 5432 failed: timeout expired
  12 x FATAL:  server login has been failing, cached error: password authentication failed for user "app" (
```

The window runs from the pause. The pause lasted 40.8 seconds, and the last
failed attempt came 48.8 seconds into the window, about 8 seconds after the
resume. The recording does not say when the login failures began.

The PgBouncer login failures were not explained by this recording. Step 15b
checks the stored password verifier on both database instances after the next
switchover, and the two match. The cause was not established.

So this chapter does not claim that `paused: true` holds client sessions
through a restart, and upstream does not either. The recording does not show
that it does: the pooled session ended with `connection to server was lost`,
like the direct one. The documented `PAUSE` behaviour above covers open
transactions and new client connections, not a restart of the server behind
them. This step tested a case upstream does not document, so it says nothing
about the documented switchover sequence. Step 15c runs that one.

The fallback is what the reader should take from this step. Clients must
retry. A client that gets a lost connection or a failed login should close
the connection, wait, and open a new one. Transaction mode with no session
state keeps a retry simple, because a retried transaction does not depend on
what the failed connection had set up. An application that depends on session
state needs changes before it can retry safely.

### Step 15b: a switchover through the pooler

This switchover ran with the pooler unpaused. In the first recording of this
switchover, PgBouncer could not log in to the new primary. The steps below
show the committed recording and the checks the lab added.

The lab promotes `db-2` as the new primary. The `NEW` variable holds the name
of the standby to promote. After it, the script waits until the Cluster is
healthy again, then waits 20 seconds before it reads the clients.

```bash
kubectl cnpg promote db "$NEW" -n "$NS" | tail -n 1 | cut -c1-60
```

<!-- gate: output -->
```
# ...
Node db-2 in cluster db will be promoted
```

The pooled session was already closed after step 15, and its log still ends
the same way:

```bash
echo "the pooled session:"; kubectl -n "$NS" logs s-pooled | tail -n 2 | cut -c1-100
```

<!-- gate: output -->
```
the pooled session:
connection to server was lost
psql exited with status 2 at 1797071970
```

The writer summaries follow. The direct writer made 121 attempts and 1 failed.
The pooled writer made 116 attempts and 3 failed. Its failed attempts span 11
seconds, from 0.6 to 11.2 seconds into the window, and the path recovered with
no action from the lab.

```bash
app_view w-direct "$W0" "$(now)"
```

<!-- gate: output -->
```
w-direct: 121 attempts, 1 failed; first failure 0.4 s and last failure 0.4 s into the window
  1 x psql: error: connection to server at "db-rw" (<ip>), port 5432 failed: timeout expired
```

```bash
app_view w-pool "$W0" "$(now)"
```

<!-- gate: output -->
```
w-pool: 116 attempts, 3 failed; first failure 0.6 s and last failure 11.2 s into the window
  1 x psql: error: connection to server at "db-pooler-rw" (<ip>), port 5432 failed: timeout expired
  2 x FATAL:  server login has been failing, cached error: password authentication failed for user "app" (
```

The lab then read the PgBouncer and PostgreSQL logs with its `pooler_log`
helper, which keeps the last three login or authentication lines of the pooler
and the last two "authentication failed" messages of the database. The pooler
lines are only client login attempts, and the database excerpt is empty, so
the log lines that would show why PgBouncer's server login failed were not
captured.

<!-- gate: output -->
```
pooler log:
LOG C-0x5b81ec2ede28: app/app@<ip>:37450 login attempt: db=app user=app tls=TLSv1.3/TLS_AES_256_GCM_SHA384 replication=no
LOG C-0x5b81ec2ede28: app/app@<ip>:37462 login attempt: db=app user=app tls=TLSv1.3/TLS_AES_256_GCM_SHA384 replication=no
LOG C-0x5b81ec2ede28: app/app@<ip>:51982 login attempt: db=app user=app tls=TLSv1.3/TLS_AES_256_GCM_SHA384 replication=no
database log:
```

Then it compared the stored password verifier on both instances. The verifier
is the `rolpassword` value in `pg_authid`. The lab took an md5 of that value on
each instance. The two instances gave the same value.

```bash
for p in db-1 db-2; do echo "$p $(kubectl -n "$NS" exec "$p" -c postgres -- psql -d postgres -tAc "select md5(rolpassword) from pg_authid where rolname = 'app'" 2>&1)"; done
```

<!-- gate: output -->
```
db-1 e2706d0420f3515ee78025adfd5a0aa0
db-2 e2706d0420f3515ee78025adfd5a0aa0
```

The two values match, so the stored verifier for `app` is the same on both
instances. That rules out a different stored verifier on the new primary. It
does not establish the cause of the failed logins.

The lab then restarted the pooler Deployment and waited for it.

```bash
kubectl -n "$NS" rollout restart deploy/db-pooler-rw
```

<!-- gate: output -->
```
deployment.apps/db-pooler-rw restarted
```

```bash
kubectl -n "$NS" rollout status deploy/db-pooler-rw --timeout=240s | tail -n 1
```

<!-- gate: output -->
```
deployment "db-pooler-rw" successfully rolled out
```

The pooled writer's window after the restart shows 1 failure in 21 attempts,
a refused connection 4.5 seconds into the window, while the Deployment's Pods
were being replaced.

```bash
app_view w-pool "$W1" "$(now)"
```

<!-- gate: output -->
```
w-pool: 21 attempts, 1 failed; first failure 4.5 s and last failure 4.5 s into the window
  1 x psql: error: connection to server at "db-pooler-rw" (<ip>), port 5432 failed: Connection refused
```

The restart is in the recording, and this chapter does not claim that it
fixed anything. The pooled path had already recovered by the time of the
restart, as the 11-second window above shows. Do not read the restart as a
fix. The cause of the failed logins is not established. Clients must retry,
and the pool runs in transaction mode, so the application keeps no session
state between transactions.

The last query of the step reports, per writer, how many rows it wrote in
the last six minutes and its longest gap between two rows. A gap is time the
client could not write.

```bash
sql "SELECT src, count(*) AS rows, round(max(extract(epoch FROM ts - prev))::numeric, 1) AS longest_gap_s FROM (SELECT src, ts, lag(ts) OVER (PARTITION BY src ORDER BY ts) AS prev FROM ticks WHERE ts > now() - interval '6 minutes') s GROUP BY src ORDER BY src"
```

<!-- gate: output -->
```
direct|462|24.6
pooled|167|43.3
sess-direct|57|1.2
sess-pooled|11|0.5
```

The six minutes cover different events for each client. `w-direct` ran
through the step 12 switchover, the step 13 failover, the pause and this
switchover. `w-pool` started in step 14. So 43.3 seconds for the pooled writer
and 24.6 seconds for the direct one are not a comparison of the two paths. The
two sessions ended early, so their gaps say little. What the numbers do show is
that both paths had gaps of tens of seconds in this run, which is why clients
need retries.

### Step 15c: the documented use of a pause, around a switchover

This is the sequence upstream documents: pause the Pooler, switch over with the
plugin, resume the Pooler. The lab ran it once. The primary is `db-2` after
step 15b, so the lab promotes `db-1`, which `$NEW` holds. The earlier pooled
session had closed in step 15, so the lab first opens a new one, `s-pooled2`,
through the pooler. It prints its backend process ID:

```bash
kubectl -n "$NS" logs s-pooled2 | head -n 1
```

<!-- gate: output -->
```
session 853
```

The lab pauses the pooler and waits 8 seconds. Then it promotes `db-1`, waits
until the Cluster is healthy again, and resumes the pooler.

```bash
kubectl -n "$NS" patch pooler db-pooler-rw --type merge -p '{"spec":{"pgbouncer":{"paused":true}}}'
```

<!-- gate: output -->
```
pooler.postgresql.cnpg.io/db-pooler-rw patched
```

```bash
kubectl cnpg promote db "$NEW" -n "$NS" | tail -n 1 | cut -c1-60
```

<!-- gate: output -->
```
# ...
Node db-1 in cluster db will be promoted
```

```bash
kubectl -n "$NS" patch pooler db-pooler-rw --type merge -p '{"spec":{"pgbouncer":{"paused":false}}}'
```

<!-- gate: output -->
```
pooler.postgresql.cnpg.io/db-pooler-rw patched
```

The pause lasted 24.3 seconds in the lab's own total. That includes the 8
second wait and the time until the Cluster was healthy again. The lab waited
15 seconds after the resume and read the new session and both writers. The
window starts at the patch that paused the pooler.

```bash
echo "the pooled session:"; kubectl -n "$NS" logs s-pooled2 | tail -n 2 | cut -c1-100
```

<!-- gate: output -->
```
the pooled session:
connection to server was lost
psql exited with status 2 at 1797072065
```

The pooled session did not survive. Its exit time, 15:41:05 on the lab host,
is the same second as the operator's log line for the promote request
(`2026-12-12T15:41:05` in the transcript). So in this run the session ended
when the switchover began, after eight seconds of pause.

```bash
app_view w-pool "$W0" "$(now)"
```

<!-- gate: output -->
```
w-pool: 54 attempts, 2 failed; first failure 0.3 s and last failure 4.6 s into the window
  1 x psql: error: connection to server at "db-pooler-rw" (<ip>), port 5432 failed: timeout expired
  1 x psql: error: connection to server at "db-pooler-rw" (<ip>), port 5432 failed: FATAL:  server shuttin
```

```bash
app_view w-direct "$W0" "$(now)"
```

<!-- gate: output -->
```
w-direct: 85 attempts, 1 failed; first failure 9.1 s and last failure 9.1 s into the window
  1 x psql: error: connection to server at "db-rw" (<ip>), port 5432 failed: timeout expired
```

What the recording shows. The pooled writer failed twice, at 0.3 and 4.6
seconds. The direct writer's one failure came at 9.1 seconds, about when the
promote ran after the 8 second wait. So the pooled failures came before the
switchover began, while the pause was taking effect. The lab did not look
into them. No pooled attempt failed after 4.6 seconds, and the pooled writer
made 54 attempts against the direct writer's 85 over the same window. In step 15b,
with no pause, the two made 116 and 121. The gap fits attempts that waited
inside the paused pooler, but the transcript holds no per-attempt timing, so
that is an inference and not a measurement.

This does not prove that a pause cuts downtime, and it does not show that it
does not. It is one run. It shows two things for this lab. A long-lived
session through the pooler still closed at the switchover. A writer that
opens a new connection per attempt saw no failure after the first 5 seconds
of the pause.
Compare it with step 15b, where the unpaused pooled writer lost 3 attempts
over 11 seconds. Measure both against your own clients before you rely on
either.

### Step 16: backup alerts, proved with promtool

A backup that fails quietly shows up during a restore. This step makes the
backup state visible to Prometheus and checks the alert rules with promtool.

The primary's metrics endpoint, on port 9187, carries two sets of metrics.
`cnpg_pg_stat_archiver_*` comes from PostgreSQL's `pg_stat_archiver` view.
`barman_cloud_cloudnative_pg_io_*` comes from the Barman Cloud plugin. The
plugin's timestamps are UNIX timestamps, as its [observability
page][obs] describes.

```bash
metrics | grep -E '^(cnpg_pg_stat_archiver_(seconds_since_last_archival|last_archived_time|last_failed_time|archived_count|failed_count)|barman_cloud_cloudnative_pg_io_(last_available_backup_timestamp|last_failed_backup_timestamp|first_recoverability_point)|cnpg_pg_replication_in_recovery)[{ ]' | cut -c1-120
```

<!-- gate: output -->
```
barman_cloud_cloudnative_pg_io_first_recoverability_point 1.797071722e+09
barman_cloud_cloudnative_pg_io_last_available_backup_timestamp 1.797071737e+09
barman_cloud_cloudnative_pg_io_last_failed_backup_timestamp 0
cnpg_pg_replication_in_recovery 0
cnpg_pg_stat_archiver_archived_count 12
cnpg_pg_stat_archiver_failed_count 2
cnpg_pg_stat_archiver_last_archived_time 1.797072077420109e+09
cnpg_pg_stat_archiver_last_failed_time 1.797072074627234e+09
cnpg_pg_stat_archiver_seconds_since_last_archival 20.326617
```

With the plugin, `.status.firstRecoverabilityPoint` and
`.status.lastSuccessfulBackup` on the `Cluster` stay empty, as the readback in
step 9 shows. `kubectl cnpg status` prints a plugin block instead:

```bash
kubectl cnpg status db -n "$NS" | sed -n '/^Continuous Backup/,/^$/p'
```

<!-- gate: output -->
```
Continuous Backup status (Barman Cloud Plugin)
ObjectStore / Server name:      store/db
First Point of Recoverability:  2026-12-12 15:35:22 PKT
Last Successful Backup:         2026-12-12 15:35:37 PKT
Last Failed Backup:             -
Working WAL archiving:          OK
WALs waiting to be archived:    0
Last Archived WAL:              00000004000000000000000B.partial   @   2026-12-12T10:41:17.420109Z
Last Failed WAL:                00000005.history                   @   2026-12-12T10:41:14.627234Z
```

The `Last Failed WAL` line is not the deliberate failure of step 16b. Its time
is nine seconds after the switchover in step 15c, and the file is a timeline
history file. The recording does not say why that upload failed, and archiving
reports `OK` afterwards. That is the case an alert has to handle: a failure
that is real and then clears.

Build the alerts on these metrics and this block, not on the empty `Cluster`
fields. The lab's four rules are in `backup.rules.yaml`. The first is
upstream's own archiving alert from its [sample rules][sample], renamed. It
fires when the last failure is newer than the last archive and the instance is
not in recovery. The other three cover the brief of this chapter: the age of
the last archived WAL, the age of the last base backup, and a failed base
backup. The thresholds, 1800 seconds and 90000 seconds (25 hours), are the
lab's choice. Set yours from the recovery objective.

```yaml
groups:
  - name: cnpg-backup
    rules:
      # Upstream's own archiving alert (docs/src/samples/monitoring/prometheusrule.yaml).
      - alert: CNPGWALArchiveFailing
        expr: (cnpg_pg_stat_archiver_last_failed_time - cnpg_pg_stat_archiver_last_archived_time) > 1 and on (namespace, pod) cnpg_pg_replication_in_recovery == 0
        for: 1m
        labels: {severity: page}
      - alert: CNPGWALArchiveStale
        expr: cnpg_pg_stat_archiver_seconds_since_last_archival > 1800 and on (namespace, pod) cnpg_pg_replication_in_recovery == 0
        for: 5m
        labels: {severity: ticket}
      - alert: CNPGBaseBackupTooOld
        expr: time() - max by (namespace, pod) (barman_cloud_cloudnative_pg_io_last_available_backup_timestamp) > 90000
        for: 5m
        labels: {severity: ticket}
      - alert: CNPGBaseBackupFailed
        expr: max by (namespace, pod) (barman_cloud_cloudnative_pg_io_last_failed_backup_timestamp) > max by (namespace, pod) (barman_cloud_cloudnative_pg_io_last_available_backup_timestamp)
        for: 1m
        labels: {severity: page}
```

The unit test, `backup.test.yaml`, feeds promtool a series and asserts when
each alert fires:

```yaml
rule_files: [backup.rules.yaml]
evaluation_interval: 1m
tests:
  - name: archiving fails from minute 10; the archive age passes 1800 seconds at minute 30; no base backup has failed
    interval: 1m
    input_series:
      - {series: 'cnpg_pg_replication_in_recovery{namespace="db",pod="db-1"}', values: '0x200'}
      - {series: 'cnpg_pg_stat_archiver_last_archived_time{namespace="db",pod="db-1"}', values: '1000000000x200'}
      - {series: 'cnpg_pg_stat_archiver_last_failed_time{namespace="db",pod="db-1"}', values: '-1x9 1000000600x190'}
      - {series: 'cnpg_pg_stat_archiver_seconds_since_last_archival{namespace="db",pod="db-1"}', values: '0+60x200'}
      - {series: 'barman_cloud_cloudnative_pg_io_last_available_backup_timestamp{namespace="db",pod="db-1"}', values: '1000000000x200'}
      - {series: 'barman_cloud_cloudnative_pg_io_last_failed_backup_timestamp{namespace="db",pod="db-1"}', values: '0x200'}
    alert_rule_test:
      - {eval_time: 5m, alertname: CNPGWALArchiveFailing, exp_alerts: []}
      - {eval_time: 12m, alertname: CNPGWALArchiveFailing, exp_alerts: [{exp_labels: {severity: page, namespace: db, pod: db-1}}]}
      - {eval_time: 25m, alertname: CNPGWALArchiveStale, exp_alerts: []}
      - {eval_time: 40m, alertname: CNPGWALArchiveStale, exp_alerts: [{exp_labels: {severity: ticket, namespace: db, pod: db-1}}]}
      - {eval_time: 10m, alertname: CNPGBaseBackupFailed, exp_alerts: []}
  - name: last good base backup is 26 hours old; a failure is newer than the last good backup
    interval: 1m
    input_series:
      - {series: 'barman_cloud_cloudnative_pg_io_last_available_backup_timestamp{namespace="db",pod="db-1"}', values: '0x1700'}
      - {series: 'barman_cloud_cloudnative_pg_io_last_failed_backup_timestamp{namespace="db",pod="db-1"}', values: '0x100 90000x1600'}
    alert_rule_test:
      - {eval_time: 20h, alertname: CNPGBaseBackupTooOld, exp_alerts: []}
      - {eval_time: 26h, alertname: CNPGBaseBackupTooOld, exp_alerts: [{exp_labels: {severity: ticket, namespace: db, pod: db-1}}]}
      - {eval_time: 1h, alertname: CNPGBaseBackupFailed, exp_alerts: []}
      - {eval_time: 3h, alertname: CNPGBaseBackupFailed, exp_alerts: [{exp_labels: {severity: page, namespace: db, pod: db-1}}]}
```

Be exact about what the test covers. It checks that `CNPGWALArchiveFailing`
stays quiet at minute 5 and fires at minute 12, that `CNPGWALArchiveStale`
stays quiet at minute 25 and fires at minute 40, and that
`CNPGBaseBackupFailed` stays quiet when no backup has failed. The second test
covers the other two rules. With a last good backup at time 0,
`CNPGBaseBackupTooOld` stays quiet at 20 hours and fires at 26 hours, past
its 25-hour (90000 second) limit. With a failure timestamp that is newer than
the last good backup from minute 101 on, `CNPGBaseBackupFailed` stays quiet at
1 hour and fires at 3 hours. All four rules now have a firing case in the
test. Check both files with promtool 3.16.0:

```bash
promtool check rules backup.rules.yaml
```

<!-- gate: output -->
```
Checking backup.rules.yaml
  SUCCESS: 4 rules found
```

```bash
promtool test rules backup.test.yaml
```

<!-- gate: output -->
```
Processing test file: backup.test.yaml
  SUCCESS
```

The first check proves the file parses and holds four rules. The second proves
the rules give the expected results on the test series. Neither shows an alert
firing on a real cluster: no Prometheus scraped the lab. Step 16b moves the
metrics on purpose.

### Step 16b: archiving broken on purpose

This step is deliberate, and it runs on the lab cluster only. It takes the
object store off the kind network, forces an archive attempt, reads the failure
counters, then reconnects the object store at the same address.

```bash
docker network disconnect kind "$GARAGE" && echo "the object store is off the network"
```

<!-- gate: output -->
```
the object store is off the network
```

`pg_switch_wal()` closes the current WAL segment, so the archiver has a file to
send now:

```bash
sql "SELECT pg_switch_wal() IS NOT NULL AS switched"
```

<!-- gate: output -->
```
t
```

`$FAILED0` is the `failed_count` read before the break. The first column says
the count went up. The second says the last failure is newer than the last
archive:

```bash
sql "SELECT failed_count > $FAILED0 AS archive_failed, last_failed_time > last_archived_time AS failed_after_last_archive FROM pg_stat_archiver"
```

<!-- gate: output -->
```
t|t
```

```bash
metrics | grep -E '^cnpg_pg_stat_archiver_(failed_count|last_failed_time|last_archived_time)[{ ]'
```

<!-- gate: output -->
```
cnpg_pg_stat_archiver_failed_count 3
cnpg_pg_stat_archiver_last_archived_time 1.797072077420109e+09
cnpg_pg_stat_archiver_last_failed_time 1.797072107967222e+09
```

Reconnect the object store with the address it had before, `$GIP`:

```bash
docker network connect --ip "$GIP" kind "$GARAGE" && echo "the object store is back"
```

<!-- gate: output -->
```
the object store is back
```

Check that archiving resumed. The last successful archive is newer than the
last failure:

```bash
sql "SELECT last_archived_time > last_failed_time AS archiving_again FROM pg_stat_archiver"
```

<!-- gate: output -->
```
t
```

`failed_count` only goes up, so a rule that counts failures never clears by
itself. A rule that compares the last failure with the last archive, as the
upstream sample does, clears once archiving works again. Choose the comparison
on purpose when you write the rule.

### Steps 16c to 16i: a wrong key in the backup Secret

This fault is deliberate, and it runs on a lab cluster only. Steps 16c to 16i
are in [`labs/08-07-teach.sh`][link-13]. The script makes its own kind
cluster, `p08-07-teach`, with the pins of the lab header. This part shows
commands and output, and the script holds its manifests. They follow steps 1
to 7, with one instance, the namespace `p08-07-teach` (`$NS`) and a 384Mi
sidecar memory limit. The Cluster is `db`, and its one Pod is `db-1`. The
object store container, `$GARAGE`, is `p08-07-teach-garage` and the node,
`$NODE`, is `p08-07-teach-control-plane`.

Step 16c is the healthy start. The base backup `base-1` is `completed`, the
`ContinuousArchiving` condition is `True`, and the Secret has no labels. Both
Pods have zero restarts.

Step 16d sets the access key to a value the store does not accept. The script
waits 15 s, longer than the sidecar's 10 s Secret cache, then creates a
table and switches WAL so that a segment is ready to archive. `sql` is the
lab's `psql` helper.

```bash
kubectl -n "$NS" patch secret garage-credentials -p '{"stringData":{"ACCESS_SECRET_KEY":"wrong-on-purpose"}}'
sql "CREATE TABLE after_change (id int)"
sql "SELECT pg_switch_wal() IS NOT NULL AS switched"
```

```bash
kubectl -n "$NS" get cluster db -o jsonpath='{range .status.conditions[?(@.type=="ContinuousArchiving")]}{.type}={.status} {.reason}{"\n"}{.message}{"\n"}{end}'
```

<!-- gate: output -->
```
ContinuousArchiving=False ContinuousArchivingFailing
rpc error: code = Unknown desc = unexpected failure invoking barman-cloud-wal-archive: exit status 4
```

The message gives an exit status and no cause. The Pod does not change. It is
still `2/2 Running`:

```bash
kubectl -n "$NS" get pods
```

<!-- gate: output -->
```
NAME   READY   STATUS    RESTARTS   AGE
db-1   2/2     Running   0          55s
```

Step 16e reads the reason from the plugin sidecar. The `sidecar_log` helper
runs `kubectl logs db-1 -c plugin-barman-cloud` from a given time, keeps the
error lines and prints their fields with `|` between them. `$SINCE` is the
time just before the patch.

```bash
sidecar_log "$SINCE" | tail -n 4 | cut -c1-400
```

<!-- gate: output -->
```
error | - | Error while handling GRPC request | unexpected failure invoking barman-cloud-wal-archive: exit status 4
info | barman-cloud-wal-archive | 2026-12-22 21:59:44,865 [104] ERROR: Barman cloud WAL archiver exception: An error occurred (AccessDenied) when calling the PutObject operation: Forbidden: Invalid signature | 
error | - | Error invoking barman-cloud-wal-archive | exit status 4
error | - | Error while handling GRPC request | unexpected failure invoking barman-cloud-wal-archive: exit status 4
```

The object store's log has the same refusal, one line of which is:

```bash
docker logs --since "$SINCE" "$GARAGE" 2>&1 | grep -iE '403|forbidden|signature' | tail -n 3 | sed 's/\x1b\[[0-9;]*m//g' | cut -c1-300
```

<!-- gate: output -->
```
2026-12-22T21:59:43.495864Z  INFO garage_api_common::generic_server: error 403 Forbidden, Forbidden: Invalid signature in response to <ip>:38262 (key GK<key-id>) PUT /backups/db/wals/0000000100000000/000000010000000000000005.gz
# ...
```

A real store may word a refusal differently. This lab changed only the secret
key, not the key ID, the bucket or its permissions, so the refusal is a
signature mismatch and nothing else.

Step 16f asks for a base backup while the key is still wrong. The lab's
`backup_yaml` helper prints this manifest, with the name you pass it:

```yaml
apiVersion: postgresql.cnpg.io/v1
kind: Backup
metadata: {name: wrong-key, namespace: p08-07-teach}
spec:
  cluster: {name: db}
  method: plugin
  pluginConfiguration: {name: barman-cloud.cloudnative-pg.io}
```

`$SINCE_B` is the time just before the apply.

```bash
backup_yaml wrong-key | kubectl apply -f -
kubectl -n "$NS" get backup wrong-key -o jsonpath='phase={.status.phase}{"\n"}error={.status.error}{"\n"}' | cut -c1-400
```

<!-- gate: output -->
```
phase=failed
error=rpc error: code = Unknown desc = exit status 1
```

```bash
sidecar_log "$SINCE_B" | grep -i 'barman-cloud-backup' | grep -E 'ERROR|AccessDenied|403' | tail -n 3 | cut -c1-400
```

<!-- gate: output -->
```
info | barman-cloud-backup | 2026-12-22 21:59:52,385 [108] ERROR: Backup failed uploading data (An error occurred (AccessDenied) when calling the PutObject operation: Forbidden: Invalid signature) | 
info | barman-cloud-backup | 2026-12-22 21:59:52,390 [108] ERROR: Backup failed uploading backup.info file (An error occurred (AccessDenied) when calling the PutObject operation: Forbidden: Invalid signature) | 
```

The Backup says `exit status 1` and nothing more. The sidecar log names the
uploads that failed. Read the sidecar, not the Backup status, for the reason.

Step 16g puts the right key back. Use the value you stored when you created
the Secret. The lab keeps it in `$GSECRET`.

```bash
kubectl -n "$NS" patch secret garage-credentials -p "{\"stringData\":{\"ACCESS_SECRET_KEY\":\"$GSECRET\"}}"
```

The script then reports `archiving had resumed by itself 56.6 seconds after
the Secret was corrected`. The condition is back to `True`:

```bash
kubectl -n "$NS" get cluster db -o jsonpath='{range .status.conditions[?(@.type=="ContinuousArchiving")]}{.type}={.status} {.reason}{"\n"}{end}'
```

<!-- gate: output -->
```
ContinuousArchiving=True ContinuousArchivingSuccess
```

No restart, reload or forced WAL switch was needed. The sidecar caches Secrets
for 10 s and then reads the new value ([client.go][pl-cache]). PostgreSQL's
archiver tries a failed segment 3 times, then waits for its next wake-up, at
most 60 s later ([pgarch.c][pgarch]). The lab did not record which attempt
succeeded, or how the 56.6 s divides between these waits.

Fix a failing archive quickly. PostgreSQL keeps each segment in `pg_wal` until
it is archived. If that file system fills, PostgreSQL does a PANIC shutdown and
stays down until space is freed ([continuous archiving][pg-archiving]). This
lab did not fill the volume.

Step 16h takes a new base backup with the right key and checks the Pods.
`pods` is the script's helper that prints the UID and restart counts of `db-1`
and the plugin Pod.

```bash
backup_yaml fixed-1 | kubectl apply -f -
kubectl -n "$NS" get backup -o custom-columns=NAME:.metadata.name,PHASE:.status.phase
```

<!-- gate: output -->
```
NAME        PHASE
base-1      completed
fixed-1     completed
wrong-key   failed
```

```bash
pods
```

<!-- gate: output -->
```
db-1 uid=8442bd8c-f77d-4edc-84be-8fa13d278aed restarts=0 sidecar_restarts=0
plugin uid=4dfa152b-df18-4e97-b0f7-50017e153278 restarts=0
```

The `wrong-key` Backup is still `failed`, and the lab did not retry it. The
script compares the two `pods` lines with those it saved in step 16c, and
prints:

<!-- gate: output -->
```
Pod UIDs and restart counts are unchanged
```

Step 16i reads the sidecar's memory from its container's cgroup on the kind
node.

```bash
CID=$(kubectl -n "$NS" get pod db-1 -o jsonpath='{.status.initContainerStatuses[?(@.name=="plugin-barman-cloud")].containerID}' | sed 's|.*//||')
docker exec "$NODE" sh -c 'cd "$(find /sys/fs/cgroup -type d -name "*$1*" | head -n 1)" && echo "sidecar memory.peak $(cat memory.peak) memory.max $(cat memory.max)" && grep oom_kill memory.events' sh "$CID"
```

<!-- gate: output -->
```
sidecar memory.peak 216920064 memory.max 402653184
oom_kill 0
```

The peak is 216920064 bytes, about 207 MiB, and it includes page cache. The
limit is 384 MiB. `oom_kill 0` says the kernel killed nothing.

Not tested here: a new key pair, and `kubectl cnpg reload`. The plugin's
object store page says the `cnpg.io/reload` label, and the reload command,
reload a Secret for the instances. A TODO in that source asks whether this
also applies to the plugin ([object stores][pl-objstore]). This lab added no
label and ran no reload.

### Step 17: an offline major upgrade from PostgreSQL 16 to 18

This is how the pinned release, CloudNativePG 1.31.0, does a major upgrade
on 2026-12-12. The upgrade happens in place, and it is offline. Setting
`imageName` to an image with a higher major version makes the operator shut
down every Pod,
record the old version in the status, and run a Job named
`<primary>-major-upgrade` that runs `pg_upgrade --link`. Replicas are rebuilt
from the upgraded primary. The whole Cluster is unavailable until it finishes.
The procedure is in the [CloudNativePG 1.31 major upgrade page][upgrade].

Three rules from that page apply here. Both images must share an OS
distribution, so both are `minimal-trixie` builds. A full backup is strongly
recommended first. With the Barman Cloud plugin, change `serverName` together
with `imageName`. The lab does not take a new base backup just before the
upgrade. It relies on `base-1` and the `nightly` backup from steps 8 and 9,
which the same run took a short while earlier. On a database you keep, take
the backup first.

```bash
sql "SELECT version()" | cut -c1-30
```

<!-- gate: output -->
```
PostgreSQL 16.16 (Debian 16.16
```

```bash
sql "SELECT count(*) AS orders FROM orders"
```

<!-- gate: output -->
```
500
```

One patch sets `imageName` to the PostgreSQL 18.7 image in `$PG18` and moves
the plugin to a new archive, `serverName: db-pg18`. The script sets `PG18` to
this image:

```text
ghcr.io/cloudnative-pg/postgresql:18.7-minimal-trixie@sha256:549fb90bb0f5ec531b2e26fb3181f94f616e57d3e9661437522f0532860672c9
```

```bash
kubectl -n "$NS" patch cluster db --type merge -p "{\"spec\":{\"imageName\":\"$PG18\",\"plugins\":[{\"name\":\"barman-cloud.cloudnative-pg.io\",\"isWALArchiver\":true,\"parameters\":{\"barmanObjectName\":\"store\",\"serverName\":\"db-pg18\"}}]}}" | cut -c1-60
```

<!-- gate: output -->
```
Warning: This cluster has no synchronous replication configured. A primary failure can cause data loss for transactions not yet replicated. Consider configuring .spec.postgresql.synchronous to protect against data loss.
cluster.postgresql.cnpg.io/db patched
```

The warning comes from the admission webhook. It is accurate for this lab,
which has no synchronous replication. The upgrade Job started 6.7 seconds after
the patch. Its Pod was still `Pending` in this check:

```bash
kubectl -n "$NS" get pods -o custom-columns=NAME:.metadata.name,PHASE:.status.phase | grep -E 'NAME|db-[12]'
```

<!-- gate: output -->
```
NAME                            PHASE
db-1-major-upgrade-ntck9        Pending
```

The Cluster was healthy on PostgreSQL 18 114.5 seconds after the patch. Check
the version, the data and the timeline:

```bash
sql "SELECT version()" | cut -c1-30
```

<!-- gate: output -->
```
PostgreSQL 18.7 (Debian 18.7-1
```

```bash
sql "SELECT count(*) AS orders FROM orders"
```

<!-- gate: output -->
```
500
```

```bash
sql "SELECT timeline_id FROM pg_control_checkpoint()"
```

<!-- gate: output -->
```
1
```

`pg_upgrade` creates a new system ID and resets the timeline to 1. The Cluster
status records the new major version of the data on disk:

```bash
kubectl -n "$NS" get cluster db -o jsonpath='major={.status.pgDataImageInfo.majorVersion} timeline={.status.timelineID}{"\n"}'
```

<!-- gate: output -->
```
major=18 timeline=1
```

The upstream page asks you to run `ANALYZE` after an upgrade:

```bash
sql "ANALYZE" && echo analyzed
```

<!-- gate: output -->
```
analyzed
```

If an upgrade fails, set `imageName` back to the previous major version. The
upstream page says the operator then deletes the failed Job and restarts on the
original version.

### Step 17b: a new base backup under the new archive path

Point-in-time recovery does not cross a major-version boundary. The upstream
page says so directly: "Point-in-time recovery (PITR) is not supported across
major PostgreSQL version boundaries". Take a new base backup under `db-pg18`.
The command renames the Backup manifest `base-1` to `base-pg18`:

```bash
sed 's/name: base-1/name: base-pg18/' backup.yaml | kubectl apply -f -
```

<!-- gate: output -->
```
backup.postgresql.cnpg.io/base-pg18 created
```

```bash
kubectl -n "$NS" get backup base-pg18
```

<!-- gate: output -->
```
NAME        AGE   CLUSTER   METHOD   PHASE       ERROR
base-pg18   5s    db        plugin   completed
```

```bash
kubectl cnpg status db -n "$NS" | sed -n '/^Continuous Backup/,/^$/p'
```

<!-- gate: output -->
```
Continuous Backup status (Barman Cloud Plugin)
ObjectStore / Server name:      store/db-pg18
First Point of Recoverability:  2026-12-12 15:43:59 PKT
Last Successful Backup:         2026-12-12 15:43:59 PKT
Last Failed Backup:             -
Working WAL archiving:          OK
WALs waiting to be archived:    0
Last Archived WAL:              000000010000000000000012.00000028.backup   @   2026-12-12T10:43:22.468392Z
Last Failed WAL:                000000010000000000000010                   @   2026-12-12T10:42:54.595289Z
```

The first point of recoverability now comes from the new base backup. The old
archive, `serverName: db`, stays in the object store. It still serves restores
to a time before the upgrade, but the restore Cluster needs a PostgreSQL 16
image, because the base backups there are version 16 data. The `db-pg18`
archive serves restores to times after the upgrade and needs the 18 image. Use
the `db-pg18` archive for restores to times after that backup. The `Last
Failed WAL` line is again not explained by the recording: its time, 09:58:06,
falls in the minutes of the upgrade, and archiving reports `OK`.

### Step 18: footprint

These numbers come from one recorded run on a 4-core, 7 GiB laptop. The node
is the kind control-plane container.

```bash
docker stats --no-stream --format '{{.Name}} {{.MemUsage}}' "$NODE" "$GARAGE"
```

<!-- gate: output -->
```
p08-07-lab-control-plane 1.754GiB / 7.134GiB
p08-07-garage 34.21MiB / 256MiB
```

```bash
cat /proc/pressure/memory
```

<!-- gate: output -->
```
some avg10=0.00 avg60=0.00 avg300=0.00 total=1403550644
full avg10=0.00 avg60=0.00 avg300=0.00 total=961426436
```

The node container peaked at 1914 MiB over the run, which took 882 seconds.
The `some` pressure average over 300 seconds was 0.00 on the 7 GiB host.

```bash
kubectl get pods -A --no-headers | grep -vE 'kube-system|local-path' | awk '{print $1}' | sort | uniq -c
```

<!-- gate: output -->
```
      3 cert-manager
      2 cnpg-system
      5 p08-07-db
      1 p08-07-other
```

Outside `kube-system`, the lab ran 3 Pods in cert-manager, 2 in cnpg-system,
5 in the database namespace and 1 in `p08-07-other`.

## Cited, not run

The lab did not run the following. Each item names what is missing and where
the evidence is.

- **What a pooler pause buys, and a pause around a restart.** Upstream
  documents the pause for a switchover: set `paused` to `true`, run the
  switchover with the `cnpg` plugin, then set `paused` back to `false`
  ([connection pooling][cnpg-pooling], "Pausing connections"). Step 15c ran
  that sequence once. The pooled session still closed with `connection to
  server was lost`, in the second the switchover started, and the pooled
  writer failed 2 of 54 attempts, both in the first 4.6 seconds. Step 15b ran
  an unpaused switchover once: 3 of 116 attempts failed over 11 seconds.
  One run of each does not show that a pause cuts the downtime clients see,
  or that it does not. Step 15 paused the Pooler around
  `kubectl cnpg restart`, which upstream does not document. The pooled
  session closed there too, and PgBouncer's server logins failed with
  `password authentication failed for user "app"` for a stretch, while direct
  logins worked and both instances held the same SCRAM verifier hash. The
  PgBouncer log lines that would show the cause were not captured, and the
  root cause is not established. Connections held through a rolling restart
  were not shown, and upstream does not claim them. Read [the Pooler
  documentation][cnpg-pooling] for `paused`, and the PgBouncer [`PAUSE` and
  `RESUME` reference][pgbusage].
- **A split-brain reproduction.** The lab deletes a Pod and does not
  partition the network, so it is not the case [13.03][c1303] covers. That
  chapter carries Coroot's 2026-07-29 test of 1.30.0 on its defaults. The
  1.31 default change for `smartShutdownTimeout` is in the [1.31 release
  notes][rel-notes], and the Lease and failover behaviour is in the
  [failover page][failover]. The lab shows only a Pod-delete failover, with
  115 acknowledged inserts and none missing.
- **A cluster-level restore.** Restoring the cluster's objects and volumes,
  and moving a namespace or a whole cluster, is
  [08.06](06-restore-drills-and-cluster-migration.md).
- **An online or logical major upgrade, and point-in-time recovery across
  the major-version boundary.** Only the offline in-place `pg_upgrade --link`
  ran. The [upgrade page][upgrade] describes the logical dump and restore and
  the native logical replication paths, and says point-in-time recovery is
  not supported across a major version. The lab took a new base backup under
  a new `serverName` instead.
- **A live Prometheus.** The rules pass `promtool check` and a unit test that
  covers all four rules. No Prometheus scraped the lab, no
  alert fired on real data, and Alertmanager routing was not tried. The
  metrics were read from the instance's port 9187 with a shell helper. The
  alerts feed chapter [06.08][c0608].
- **Synchronous replication, in part.** Steps 1 to 18 were asynchronous, as
  the webhook warning at step 7 says. Steps 13b to 13k measured `any 1` with
  `dataDurability` set to `required` and then `preferred`, in one run on one
  node. Still cited, not run: `failoverQuorum`, `method: first`,
  `standbyNamesPre` and `standbyNamesPost`, failure-domain keys, cross-zone
  latency, a `preferred` Cluster whose primary fails, and a network partition
  between nodes. See the [replication page][cnpg-repl] and the
  [failover page][failover].
- **Other wrong-Secret cases.** Steps 16c to 16i tried only a wrong secret
  access key, on one instance. A wrong access key ID and a key without
  permission were not tried, so their error wording is not recorded. A
  rotation to a new key pair was not tried: the lab put the original key back.
  Neither `kubectl cnpg reload` nor the `cnpg.io/reload` label was needed or
  tried, and the plugin's [object stores page][pl-objstore] carries an open
  TODO on whether they apply to the plugin. No backup was requested within the
  10 s cache window after the fix. A two-instance Cluster with this fault was
  not run.
- **Why the 192Mi backups failed.** No OOMKilled reason was captured.

## How it works under the hood

This section covers the parts that run once you apply a `Cluster`. You need
them to read a status line, to tell a failover from a restore, and to know
which Pod holds which secret. The mechanics are upstream's. Each claim links
the page it comes from.

**The instance manager is PID 1.** Each Pod starts the [instance
manager][im] as the parent process (PID 1) for the main container. It manages
the whole lifecycle of the PostgreSQL process and serves the startup,
liveness and readiness probes. The liveness probe fails when the primary lease
loop has stopped trying to renew or take over the Lease. The probe's
termination grace period defaults to a third of the Lease duration, which is 5
seconds with the defaults, so a stuck instance manager stops before a replica
is promoted ([1.31.0 release notes][v131]).

**The plugin runs next to PostgreSQL.** The operator does not archive WAL or
take base backups by itself. The Barman Cloud plugin does. Its Deployment,
`barman-cloud`, runs in `cnpg-system` and takes the sidecar image from the
`SIDECAR_IMAGE` variable. The operator and the plugin talk over
[CNPG-I][cnpgi], the interface between the operator and its plugins. The
plugin's [concepts page][plconcepts] says that backup and WAL archiving run in
sidecar containers in the instance Pod. In the lab, the instance Pod ran the
sidecar as an init container: step 7 reads `.spec.initContainers` and finds
`plugin-barman-cloud`, and `.spec.containers` lists only `postgres`.

**Why cert-manager is needed.** The plugin manifest creates two cert-manager
`Certificate` objects and an `Issuer` in `cnpg-system`. One certificate has
the `client auth` usage and the other `server auth`, and the plugin's Service
carries annotations that name the two Secrets
(`cnpg.io/pluginClientSecret` and `cnpg.io/pluginServerSecret`). Those
certificates secure the connection between the operator and the plugin. The
[installation page][link-09] makes cert-manager a hard requirement and says
to confirm it with `cmctl check api` before you install the plugin. It does
not explain why, so the reason here is read from the manifest.

**WAL archiving goes through the plugin.** A Cluster names the plugin in its
`plugins` stanza. With `isWALArchiver: true`, WAL is archived to the object
store that `barmanObjectName` points at, and the same plugin takes the base
backups ([plugin usage][plugin-usage]).

**A base backup is a Backup object.** You create a `Backup` with
`method: plugin`, and the operator asks the plugin for a base backup. The
manifest is in the Quick Reference below. In the lab, a base backup finished
15.4 seconds after the request.

**A restore starts a new timeline.** A recovery Cluster has no PostgreSQL
data of its own. It bootstraps from an entry in `externalClusters`, and the
recovered cluster branches onto a new timeline. `targetTLI` defaults to
`latest`. A point-in-time drill in the lab ended on timeline 2, with the rows
that the bad `DELETE` had removed back in place. The restored cluster does not
archive WAL until you add a `plugins` stanza with its own unique `serverName`.
The archive safety check refuses a non-empty archive, so a restore cannot
overwrite the backups it came from ([recovery][recovery]).

**The primary Lease and failover.** The primary holds a Lease. The defaults
are `leaseDurationSeconds` 15, `renewDeadlineSeconds` 10,
`retryPeriodSeconds` 2 and `releasedLeaseDurationSeconds` 1
([failover][failover]). A failover starts when the primary has unexpected
errors for longer than `failoverDelay`. These steps follow:

1. The primary Pod is told to shut down, so that the WAL receivers on the
   replicas stop. It gets a fast shutdown with `switchoverDelay` as the
   timeout, and an immediate shutdown if that fails.
2. Once all WAL receivers have stopped, a leader election names the new
   primary. When the old primary cannot release the Lease, a replica can
   promote once the Lease has been unchanged for `leaseDurationSeconds`.
3. The `-rw` Service is updated to point to the promoted primary
   ([architecture][arch]). The old primary comes back as a replica.

The Lease alone cannot prevent split-brain. A primary that loses the API
server while it keeps running can accept writes for a while. The Threats
section and the [production notes](#production-notes) cover the settings that
narrow that window. In the lab, the replacement for a deleted primary was
named after 5.5, 22.6, 23.0, 25.7, 26.3 and 24.9 seconds across six recordings.

**A switchover waits for the data.** `kubectl cnpg promote` performs a
switchover. The new primary must have all the data the old primary published
on the Lease, recorded in the `cnpg.io/position` annotation. Until then the
event `PromotionHeldBack` is recorded ([1.31.0 release notes][v131]). In
the lab, the new primary was named 10.7 seconds after the request, and the
Cluster was healthy again 21.1 seconds after it.

**The Pooler is a Deployment of PgBouncer.** A `Pooler` names its `cluster`
and a `type` of `rw`, `ro` or `r`. The operator runs PgBouncer pods as a
Deployment and reloads configuration changes without disrupting the service.
Built-in authentication uses `auth_query`. PgBouncer connects as the role
`cnpg_pooler_pgbouncer` to the `postgres` database, and it looks up each
user's password hash through the function `public.user_search`. PgBouncer
therefore keeps no password list of its own. Metrics come from port 9127,
with the prefix `cnpg_pgbouncer_` ([connection pooling][cnpg-pooling]). The
pooler's controller also reads Kubernetes objects, through its own
ServiceAccount and a Role limited to that Pooler and its Secrets
([source][poolrbac]).

**A major upgrade is a Job.** Changing `imageName` to a higher major version
starts an offline, in-place upgrade. The operator shuts down every Pod,
records the old version in `.status.pgDataImageInfo`, and runs a Job named
`<primary>-major-upgrade`. The Job runs `pg_upgrade --link`. Each replica's
PVC is destroyed and re-cloned from the upgraded primary. The whole cluster
is unavailable while this runs ([major upgrades][upgrade]). In the lab, a 16.16
to 18.7 upgrade started its Job 6.7 seconds after the patch, was healthy on
18.7 after 114.5 seconds, and kept all 500 orders.

**What an instance Pod does not get.** In 1.31.0, instance Pods set
`automountServiceAccountToken: false`, and the containers that need the API get
a projected token ([release notes][v131]). The lab also checked that the
instance Pod runs as non-root, with a read-only root filesystem and no
privilege escalation. Check these fields first when you audit the database
namespace.

## Production notes

**Synchronous replication is off by default.** A multi-instance Cluster
without synchronous replication gets a warning from the admission webhook,
and the warning explains the trade-off ([1.31.0 release notes][v131]).
Without it, the [failover page][failover] says some data loss is expected and
accepted during a failover. Decide that per database, and write the decision
down. Do not discover it during an incident.

The fragment below is from the [replication page][cnpg-repl] for 1.31.0. The
lab ran it in step 13f, on three instances, and it turns on quorum-based
synchronous replication with one confirming standby:

```yaml
# Fragment: add under the Cluster's spec.
  postgresql:
    synchronous:
      method: any
      number: 1
      dataDurability: required
```

The trade-off is in `dataDurability`. With `required`, which is the default,
a commit blocks when no standby can confirm it, so writes stop if the standby
is gone. `preferred` favours availability: writes continue even when fewer
standbys than requested are available, so the zero-data-loss guarantee lapses
then. Choose between them with the data's value and your outage budget in
front of you.

[Steps 13b to 13k][sync] measured both. Under `required` the writer stalls
when no standby is left, `preferred` was not shown to avoid that stall, and
`failoverQuorum`, the setting aimed at promoting a replica that lacks a
commit, was not run. Test the setting against your own writers.

**Run three instances.** One primary and two replicas leave a standby in
place while one replica is rebuilt. The lab ran two instances to keep the
footprint small. That is fine for a drill, not for a database you have
promised to keep. The later recording ran three instances. With one standby
fenced, writes did not stall. With both fenced, they did.

**Keep object store credentials in a Secret.** The ObjectStore references the
access key and the secret key by Secret name and key, so the values stay out
of the manifest and out of git. Give that key access to the one bucket the
database uses. Set
`instanceSidecarConfiguration.retentionPolicyIntervalSeconds` on the
ObjectStore, and choose the retention window from the recovery window you
promise, not the other way round.

**Test restores regularly.** A backup you have not restored is a hope. Run a
restore drill on a schedule, into a separate namespace, and compare row counts
against the source. The drill steps for a whole
cluster are in [08.06](06-restore-drills-and-cluster-migration.md).

**Alert on archive failure and on backup age.** Upstream's sample rule fires
when the last failed archive is newer than the last archived WAL and the
instance is not in recovery. Its expression uses
`cnpg_pg_stat_archiver_last_failed_time` and
`cnpg_pg_stat_archiver_last_archived_time`, with `for: 1m`
([sample rule][sample]).
For backup age, compare the current time with
`barman_cloud_cloudnative_pg_io_last_available_backup_timestamp`, a UNIX
timestamp. Alert when the gap is larger than the interval your recovery
objective allows. Step 16 shows four such rules. In the lab, archiving was
broken on purpose, `failed_count` rose, `last_failed_time` passed
`last_archived_time`, and archiving resumed once the object store was
reachable again.

**Pin the operator and the plugin by digest, and check the downloads.** A tag
can move. A digest cannot. Step 1 checks each download against a published
SHA-256 or a digest GitHub records for the asset. These are the digests the
lab recorded on 2026-12-12:

- Operator image `ghcr.io/cloudnative-pg/cloudnative-pg:1.31.0`, index digest:

  `sha256:6ed63fb1eabc68487e1abdc5ca70973ccb8caced885f887a8953f0260ca9293e`

- Operator release manifest `cnpg-1.31.0.yaml`, GitHub asset digest:

  `sha256:8c21ba315125dc9b32f7c7e91dd25afd417b13865d5d4b1fd924b3387a404520`

- Plugin image `plugin-barman-cloud:v0.16.0`, index digest:

  `sha256:6404a416718bd7aad943c67a25a7bb20d0558b43edfeab0bf167f013ca435882`

- Plugin sidecar `plugin-barman-cloud-sidecar:v0.16.0`, digest:

  `sha256:c669259e20ed1e11fad821f735c396c19d929985aa05b9544b13ecc8b5a386d0`

- Plugin manifest `manifest.yaml`, GitHub asset digest:

  `sha256:aee614683892dd4b44ff9f7afaca55254f1c28de17abbaa0552bf2e1228f7155`

The plugin's release has no checksum file, so the GitHub asset digest is the
only cross-check for `manifest.yaml`. The sidecar image is set by the
`SIDECAR_IMAGE` variable, so pin it too. The plugin's docs describe the
per-Cluster `sidecarImage` parameter as meant for debugging and testing.

**Upgrade the plugin with the operator.** Plugin 0.16.0 requires CloudNativePG
1.30 or newer ([plugin release][prel]; the requirement is in the
[installation page][link-09]). Move the two together and read both release
notes first. An operator update triggers a rolling update of every instance,
so schedule it like any other rolling update.

**Split-brain is a timing problem.** The Threats section has the settings
that matter, `smartShutdownTimeout` (0 by default since 1.31.0, and unchanged on
an existing Cluster), `failoverDelay` (0 by default), the `primaryLease`
timings and the liveness probe's isolation check (on by default; keep it on),
and Coroot's result for 1.30.0, which predates the 1.31 isolation change.
[13.03][c1303] covers the cross-region case. Read the [Coroot write-up][coroot]
before you choose a delay.

**Clients need retries.** The Pooler does not hide a failover or a switchover.
In the lab, a direct writer saw 4 failed attempts out of 62 during a forced
primary failure, 2 of them "the database system is shutting down", and 1 out
of 39 during a switchover, a connect timeout. A paused rolling restart cost
the direct writer 9 failed attempts out of 108, 7 of them "the database system
is shutting down". Through the pooler, an unpaused switchover cost a writer 3
failed attempts out of 116, the last at 11.2 seconds. After the paused rolling
restart the pooled session closed with "connection to server was lost", and
PgBouncer's server logins failed with a password error for a stretch whose
cause is not established. A direct `psql` login with the same password worked.
Upstream documents pausing the Pooler around a switchover. Step 15c ran that
once, and the pooled session still closed. Give every client a retry with
backoff, and test it against a switchover and a failover, with and without a
pause.

**Watch the backup metrics.** The plugin exports
`barman_cloud_cloudnative_pg_io_last_failed_backup_timestamp`,
`barman_cloud_cloudnative_pg_io_last_available_backup_timestamp` and
`barman_cloud_cloudnative_pg_io_first_recoverability_point`. In the lab, the
Cluster's `.status.firstRecoverabilityPoint` and `.lastSuccessfulBackup`
stayed empty with the plugin (step 9 reads both), and `kubectl cnpg status`
printed a Continuous Backup block instead. Read the backup state from that
output or from the metrics. The monitoring details are on [the monitoring
page][mon], and they feed chapter [06.08][c0608].

## Quick Reference

These are the commands this chapter ran, plus three it only cites: `psql`,
`backup` and `destroy`. `CLUSTER` and `INSTANCE` stand for your names. While a
switchover is in progress, promoting the current primary needs `--force`, and
that cancels the switchover ([plugin docs][kplugin]).

```bash
# Show status, including the backup block
kubectl cnpg status CLUSTER
# Cited, not run: open psql in the cluster (the lab used kubectl exec)
kubectl cnpg psql CLUSTER
# Switch the primary to a ready replica
kubectl cnpg promote CLUSTER INSTANCE
# Rolling restart of every instance
kubectl cnpg restart CLUSTER
# Cited, not run: base backup through the plugin
kubectl cnpg backup CLUSTER \
  --method=plugin \
  --plugin-name=barman-cloud.cloudnative-pg.io
# Cited, not run. Careful: this removes the instance and its PVCs
# (--keep-pvc keeps them). Use it to rebuild a diverged or broken instance.
kubectl cnpg destroy CLUSTER INSTANCE
# Wait for the plugin Deployment
kubectl -n cnpg-system rollout status deploy/barman-cloud
# Check that the cert-manager API is ready
cmctl check api
# Why archiving or a backup fails: read the plugin sidecar
kubectl -n NS logs PRIMARY -c plugin-barman-cloud
```

The synchronous replication commands of steps 13b to 13k follow. `NS`,
`CLUSTER` and `PRIMARY` stand for your names. The lab's `sql` helper runs
`psql` through `kubectl exec` in the primary. The two `annotate` commands are
what its fence helpers run, and the transcript does not print them.
`preferred` keeps the Cluster writing with fewer standbys than requested, and
it can lose data, so read step 13i before you choose it.

```bash
# Require one synchronous standby (step 13f)
kubectl -n NS patch cluster CLUSTER --type merge -p '{"spec":{"postgresql":{"synchronous":{"method":"any","number":1,"dataDurability":"required"}}}}'
# Prefer availability over the zero-loss guarantee (step 13i)
kubectl -n NS patch cluster CLUSTER --type merge -p '{"spec":{"postgresql":{"synchronous":{"dataDurability":"preferred"}}}}'
# Which standbys stream, and how they sync
kubectl -n NS exec PRIMARY -c postgres -- psql -d app -tAc "SELECT application_name, state, sync_state FROM pg_stat_replication ORDER BY 1"
# Fence a standby, then lift the fence (the lab's fence helpers)
kubectl -n NS annotate cluster CLUSTER 'cnpg.io/fencedInstances=["db-2"]' --overwrite
kubectl -n NS annotate cluster CLUSTER cnpg.io/fencedInstances-
```

A base backup, as a complete manifest. Apply it in the Cluster's namespace:

```yaml
apiVersion: postgresql.cnpg.io/v1
kind: Backup
metadata:
  name: backup-example
spec:
  cluster:
    name: cluster-example
  method: plugin
  pluginConfiguration:
    name: barman-cloud.cloudnative-pg.io
```

The object store is a separate object. This is a fragment, not a file to
apply. Replace the placeholders with your own values.

```yaml
# Fragment: the object store the plugin writes to.
spec:
  configuration:
    destinationPath: s3://<bucket>/<prefix>
    endpointURL: <object-store-endpoint>
    s3Credentials:
      accessKeyId:
        name: <secret-name>
        key: <access-key-key>
      secretAccessKey:
        name: <secret-name>
        key: <secret-key-key>
```

The Cluster's `plugins` stanza turns on WAL archiving and base backups:

```yaml
# Fragment: add under the Cluster's spec.
  plugins:
  - name: barman-cloud.cloudnative-pg.io
    isWALArchiver: true
    parameters:
      barmanObjectName: <object-store-name>
```

A recovery Cluster reads from the object store as an external cluster. Its
`serverName` names the archive to read. The restored cluster gets its own
`plugins` stanza with a different `serverName`:

```yaml
# Fragment: the recovery part of a new Cluster's spec.
spec:
  bootstrap:
    recovery:
      source: origin
      recoveryTarget:
        targetTime: "<RFC 3339 timestamp with a timezone>"
  externalClusters:
  - name: origin
    plugin:
      name: barman-cloud.cloudnative-pg.io
      parameters:
        barmanObjectName: <object-store-name>
        serverName: <source-server-name>
```

## Test your understanding

1. **Why does the plugin need cert-manager?**

    <details><summary>Show answer</summary>

    The plugin manifest creates two certificates, one for client authentication and
    one for server authentication, and the Service names their Secrets in
    annotations. They secure the connection between the operator and the plugin.
    cert-manager issues them, so the plugin cannot run without it, and the
    installation page says to check the API with `cmctl check api` first.

    </details>

2. **A Cluster has three instances and no synchronous replication. The
   primary fails. What can you lose?**

    <details><summary>Show answer</summary>

    Writes that the old primary acknowledged but had not yet sent to a replica
    can be lost. In step 13e, with the standbys cut off, 44 of 116 acknowledged
    inserts were missing on the new primary. The failover page says some data
    loss is expected and accepted without synchronous replication. Synchronous
    replication changes that trade-off, and it has its own cost in commit
    latency and in paused writes, which [steps 13b to 13k][sync] measure.

    </details>

3. **Why does a restored cluster need its own `serverName`?**

    <details><summary>Show answer</summary>

    Recovery does not turn on WAL archiving for the restored cluster. A unique
    `serverName` keeps the new archive separate from the one you restored from,
    and the operator refuses to write into a non-empty archive. Reusing the name
    risks overwriting the backups the restore came from.

    </details>

4. **Why pin the sidecar image by digest too?**

    <details><summary>Show answer</summary>

    The sidecar image comes from the `SIDECAR_IMAGE` variable, not from the
    operator's image. A tag on the sidecar can move without any change to your
    manifests. A digest fixes the bytes that run beside PostgreSQL.

    </details>

5. **A client gets errors for a few seconds during a switchover through the
   Pooler. Is the Pooler at fault?**

    <details><summary>Show answer</summary>

    Not by itself. A switchover interrupts the server connections behind the
    Pooler, so queries in flight fail. In the lab, the pooled writer lost 3
    attempts out of 116 and was back after 11.2 seconds. A client without a retry
    shows that error to the user. Add a retry with backoff, and test it against a
    switchover and a failover. Upstream documents pausing the Pooler, running
    `kubectl cnpg promote`, then resuming, as the way to cut the downtime clients
    see in a switchover. The lab ran that sequence once, in step 15c: the pooled
    session still closed, so one run does not show a pause holding sessions. The
    lab ran no documented restart case. Test a pause against your own clients
    before you rely on it.

    </details>

6. **Why take a full backup before a major upgrade?**

    <details><summary>Show answer</summary>

    The upgrade is offline and in place, and point-in-time recovery does not work
    across a major version boundary. The upgrade docs recommend a full backup
    before you start. That backup is your way back if the upgrade goes wrong.
    After the upgrade, take a new base backup under a new `serverName`, as step
    17b does.

    </details>

7. **The default-deny policy is in place and the operator is in
   `cnpg-system`. Which flows must the allow policies admit, and how did the lab
   show the policy works?**

    <details><summary>Show answer</summary>

    Ingress from `cnpg-system` on ports 8000 and 5432, the Pods of the same
    namespace, DNS, the API server on 6443 and the object store on 3900. The lab
    ran a probe Pod from another namespace and it timed out on 5432, while a probe
    from the database namespace connected. A policy that no one has tested is only
    a claim.

    </details>

8. **Where do the object store credentials live, and what does that keep
   them safe from?**

    <details><summary>Show answer</summary>

    In a Secret in the database namespace. The ObjectStore names the Secret and
    its keys, so the values never appear in a manifest or in git. The Secret does
    not stop everyone who can read it: the operator's ClusterRole and anyone with
    `get secrets` in the namespace can still read the key. The `restricted` Pod
    Security level does not change that. A leaked key gives the whole archive,
    which holds every row ever written, so scope it to one bucket and rotate it
    when it may have leaked.

    </details>

9. **Why does the restore target carry an explicit time zone?**

    <details><summary>Show answer</summary>

    Recovery reads a timestamp with no zone as UTC. A target meant in local time
    would stop at the wrong moment, and PostgreSQL stops at the first transaction
    after the target. An RFC 3339 timestamp with an offset leaves no doubt.

    </details>

10. **A three-instance Cluster uses `any 1` with `required`. One standby is
    down, then both. What happens to writes?**

    <details><summary>Show answer</summary>

    With one standby down, the other can still confirm each commit, so writes go
    on. In step 13g, 63 of 63 inserts were acknowledged. With both down, a
    commit waits, because no standby can confirm it, and in the recording one
    insert waited until the standbys streamed again. `preferred` should
    keep writing with fewer standbys, but in step 13i the insert in flight still
    waited until about the end of the fence, so the lab did not show a write
    going through. An insert that errored for the client can still be on the new
    primary, as the extra row in step 13h shows, so give each write a key and let
    the client retry safely.

    </details>

11. **Archiving fails after you change the backup Secret, and the condition
    says `exit status 4`. Where is the reason, and what must you restart?**

    <details><summary>Show answer</summary>

    The reason is in the plugin sidecar's log, which `kubectl -n NS logs PRIMARY
    -c plugin-barman-cloud` prints. In the lab it read `Forbidden: Invalid
    signature`. Correct the Secret. Nothing needs a restart: the sidecar caches
    Secrets for 10 s, and PostgreSQL's archiver retries and then waits. Archiving
    came back 56.6 s after the fix in the lab. The failed Backup stayed `failed`,
    so take a new backup. While the key is wrong nothing reaches the archive, so
    the recovery point stops moving and `pg_wal` grows. A full `pg_wal` volume stops
    PostgreSQL.

    </details>

## Further reading

- [Backup][native], the plugin and ScheduledBackup options.
- [Recovery][recovery], bootstrap from an external cluster and PITR targets.
- [Failover][failover], the Lease defaults and the split-brain caveats.
- [Connection pooling][cnpg-pooling], the Pooler and `auth_query`.
- [Replication][cnpg-repl], the `synchronous` stanza and `dataDurability`.
- [Fencing][fencing], the `cnpg.io/fencedInstances` annotation that steps 13b
  to 13k use.
- [PostgreSQL warm standby][pg-warm-standby], synchronous commit and the
  commits that wait for a standby.
- [Major upgrades][upgrade], the `pg_upgrade --link` Job and rollback.
- [Monitoring][mon], the default queries and metrics.
- [Barman Cloud plugin][plugin], the README and the v0.16.0 release notes.
- [Coroot on CloudNativePG split-brain][coroot], the test cited in 13.03.
- [08.05 Operators and CRDs](05-operators-and-crds.md), the operator dry
  runs and the RBAC you need to read.
- [08.06 Restore drills](06-restore-drills-and-cluster-migration.md), the
  whole-cluster restore.
- [PgBouncer usage][pgbusage], `PAUSE`, `RESUME` and the admin console.
- [13.03 Multi-region active-active][c1303], split-brain and the cross-region
  replica.
- [Rollback by PostgreSQL point-in-time recovery][rbpitr], the bookstore
  platform's runbook for the same restore.
- [Database replication lag][rblag], the bookstore platform's runbook for a
  replica that falls behind.
- [06.01 Observability metrics][c0601], the metrics pipeline.
- [06.07 SLOs and error budgets][c0607], objectives for backup age and
  recovery time.
- [06.08 Platform alerting and Prometheus at scale][c0608], the alert path and its cost.
- [Plugin troubleshooting][pl-trouble], the sidecar log and what a 403 means.
- [PostgreSQL archiver][pgarch], `pgarch.c` at REL_16_16: the retries and the
  wake-up interval.
- [Plugin Secret cache][pl-cache], `client.go` at v0.16.0: the 10 s TTL.

[rel-notes]: https://cloudnative-pg.io/docs/1.31/release_notes/v1.31/
[plugin]: https://github.com/cloudnative-pg/plugin-barman-cloud
[native]: https://cloudnative-pg.io/docs/1.31/backup/
[failover]: https://cloudnative-pg.io/docs/1.31/failover/
[recovery]: https://cloudnative-pg.io/docs/1.31/recovery/
[v131]: https://github.com/cloudnative-pg/cloudnative-pg/releases/tag/v1.31.0
[coroot]: https://coroot.com/blog/reproducing-split-brain-on-cloudnativepg/
[c1303]: ../13-grand-capstone-bookstore-platform/03-multi-region-active-active.md
[c0306]: ../03-config-and-storage/06-csi-snapshots-and-storage-failures.md
[link-01]: ../examples/security-lab/labs/08-07.sh
[link-02]: ../examples/security-lab/evidence/08-07.txt
[link-03]: https://garagehq.deuxfleurs.fr/documentation/reference-manual/configuration/
[link-04]: https://github.com/cloudnative-pg/cloudnative-pg/releases/download/v1.31.0/cnpg-1.31.0-checksums.txt
[link-05]: https://github.com/cert-manager/cmctl/releases/tag/v2.6.2
[link-06]: https://github.com/prometheus/prometheus/releases/download/v3.16.0/sha256sums.txt
[link-07]: ../examples/security-lab/kind/cluster-restricted-default.yaml
[link-08]: 02-backup-and-dr.md
[link-09]: https://cloudnative-pg.io/plugin-barman-cloud/docs/installation/
[link-10]: https://raw.githubusercontent.com/cloudnative-pg/plugin-barman-cloud/v0.16.0/web/docs/images.md
[link-11]: https://raw.githubusercontent.com/cloudnative-pg/plugin-barman-cloud/v0.16.0/web/docs/parameters.md
[link-12]: ../examples/security-lab/labs/08-07-sync.sh
[sync]: #steps-13b-to-13k-synchronous-against-asynchronous-replication-measured
[plugin-usage]: https://cloudnative-pg.io/plugin-barman-cloud/docs/usage/
[rbpitr]: ../examples/bookstore-platform/rollback/data-rollback-postgres-pitr.md
[rblag]: ../examples/bookstore-platform/runbooks/runbook-database-replication-lag.md
[kplugin]: https://cloudnative-pg.io/docs/1.31/kubectl-plugin/
[cnpg-pooling]: https://cloudnative-pg.io/docs/1.31/connection_pooling/
[cnpg-repl]: https://cloudnative-pg.io/docs/1.31/replication/
[fencing]: https://cloudnative-pg.io/docs/1.31/fencing/
[pg-archiving]: https://www.postgresql.org/docs/16/continuous-archiving.html
[pg-warm-standby]: https://www.postgresql.org/docs/16/warm-standby.html
[pg-monitoring]: https://www.postgresql.org/docs/16/monitoring-stats.html
[pgbusage]: https://www.pgbouncer.org/usage.html
[obs]: https://cloudnative-pg.io/plugin-barman-cloud/docs/observability/
[sample]: https://raw.githubusercontent.com/cloudnative-pg/cloudnative-pg/v1.31.0/docs/src/samples/monitoring/prometheusrule.yaml
[upgrade]: https://cloudnative-pg.io/docs/1.31/postgres_upgrades/
[im]: https://cloudnative-pg.io/docs/1.31/instance_manager/
[cnpgi]: https://github.com/cloudnative-pg/cnpg-i
[arch]: https://cloudnative-pg.io/docs/1.31/architecture/
[prel]: https://github.com/cloudnative-pg/plugin-barman-cloud/releases/tag/v0.16.0
[mon]: https://cloudnative-pg.io/docs/1.31/monitoring/
[c0601]: ../06-production-readiness/01-observability-metrics.md
[c0607]: ../06-production-readiness/07-slos-and-error-budgets.md
[c0608]: ../06-production-readiness/08-platform-alerting-and-prometheus-at-scale.md
[cmman]: https://github.com/cert-manager/cert-manager/releases/download/v1.21.3/cert-manager.yaml
[cnpgman]: https://github.com/cloudnative-pg/cloudnative-pg/releases/download/v1.31.0/cnpg-1.31.0.yaml
[pman]: https://github.com/cloudnative-pg/plugin-barman-cloud/releases/download/v0.16.0/manifest.yaml
[plconcepts]: https://cloudnative-pg.io/plugin-barman-cloud/docs/concepts/
[poolrbac]: https://github.com/cloudnative-pg/cloudnative-pg/blob/v1.31.0/pkg/specs/pgbouncer/rbac.go
[versions]: https://raw.githubusercontent.com/cloudnative-pg/cloudnative-pg/v1.31.0/pkg/versions/versions.go
[c0806]: 06-restore-drills-and-cluster-migration.md
[c0504]: ../05-security/04-secrets-and-cluster-hardening.md
[c0802]: 02-backup-and-dr.md
[c0206]: ../02-networking/06-network-policies.md
[c0503]: ../05-security/03-supply-chain.md
[c0507]: ../05-security/07-admission-control-and-policy-as-code.md
[pl-trouble]: https://github.com/cloudnative-pg/plugin-barman-cloud/blob/v0.16.0/web/docs/troubleshooting.md
[pl-objstore]: https://github.com/cloudnative-pg/plugin-barman-cloud/blob/v0.16.0/web/docs/object_stores.md
[pl-cache]: https://github.com/cloudnative-pg/plugin-barman-cloud/blob/v0.16.0/internal/cnpgi/instance/internal/client/client.go
[pgarch]: https://github.com/postgres/postgres/blob/REL_16_16/src/backend/postmaster/pgarch.c
[link-13]: ../examples/security-lab/labs/08-07-teach.sh
[run-teach]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/51180249580
[run-192a]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/51177588012
[run-192b]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/51178731481
[run-192c]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/51176620307
