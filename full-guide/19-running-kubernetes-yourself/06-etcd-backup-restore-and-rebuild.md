# etcd and control-plane state: keyspace, backup, restore and rebuild

> What etcd holds and how a Secret sits in it, a snapshot restored on a
> one-node cluster, an age-encrypted backup kept outside the cluster, and a
> cluster rebuilt from that backup and a small recovery kit, with the time it
> took. Every step is run, on clusters you can break.

**Estimated time:** ~40 min read · ~20 min hands-on (the lab is scripted, and
the recorded runner job took about 11 minutes)

**Prerequisites:** [05.04, Secrets and cluster hardening][ch0504] (encryption
at rest) · [08.02, backup and disaster recovery][ch0802] · [11.08, HA control
plane and etcd][ch1108] (etcd as a quorum of members) · [00.04, the control
plane][ch0004] · [19.05][ch1905] for the failure drills this
chapter's backups are for

**You'll know after this:**

- group the `/registry` keyspace by resource, and tie the counts to the
  apiserver's `apiserver_resource_objects` metric
- read an object's `mod_revision`, and say why a compacted revision cannot be
  read again
- show a Secret's bytes in etcd with and without encryption at rest
- take a snapshot, restore it into a new data directory, and say what the
  restore loses and how the scheduler, controller manager and kubelet react
- list the recovery kit, and say which of its files cannot be regenerated
- schedule an age-encrypted backup that leaves the cluster, test a restore from
  it, and rebuild a cluster from the kit and the bucket with a measured RTO
- say what a wrong encryption key and a different node name each do to a
  rebuild
- run the fdatasync test from the article that etcd's hardware guide links, on
  a disk and on tmpfs, and read the p99 against 10 ms

<!-- tags: etcd, backup, restore, control-plane, secrets, kubeadm, age -->

## Why this exists

Every workload you run has its desired state stored in the cluster, and the
cluster keeps that state in etcd. Part 08 teaches you to back up what runs on
the cluster: the workloads, their configuration and their data. Part 11 runs
etcd as a quorum of members, so one lost member is survivable and a lost
quorum is not. Neither part asks you to restore the store that the API server
reads from, or to rebuild the control plane from the keys that signed it.

That gap matters. A backup is only proven once someone has restored it. A
snapshot that was never restored may turn out unreadable, or restorable only
with a key nobody kept. A rebuild that was never run may need an identity that
was never copied out. This chapter closes that gap on a cluster you can break
and build again. The control-plane failure drills in [19.05][ch1905]
are where you would need what it builds.

Managed clusters give you none of this. The provider runs etcd, holds the keys
and does the restore, so there is no snapshot for you to take and no CA for
you to copy. [08.02][ch0802] explains what a managed provider covers and what
stays with you.

The Kubernetes docs state the reason for the snapshot's care in one sentence:
"In order to keep the sensitive Kubernetes data safe, encrypt the snapshot
files" ([Backing up an etcd cluster][k8s-etcd]). The rest of this chapter
follows from it. A snapshot is a copy of the cluster's Secrets as well as its
objects, so it is only safe to keep if you control who can read it and who can
write to where it is kept.

The chapter answers four questions. What exactly is in the store. Which keys
are needed to make a restored cluster trust itself. What a restore can change
without anyone noticing. And what a rebuild needs that a snapshot does not
give you.

## Mental model

The cluster splits three ways, and each part needs a different plan. Mixing
them up is how a restore that appears to work ends up wrong. Two more ideas,
the revision clock and the restore order, explain what can go wrong when you
put them back together.

**State is the snapshot.** Each object the API server serves is stored in etcd
under a key. Each key carries three numbers: a `create_revision`, a
`mod_revision` and a `version`. A deleted key's `version` resets to 0, and
compaction drops superseded values before the compaction revision ([etcd data
model][etcd-model]). A snapshot is a copy of that keyspace at one revision.

The snapshot is also where the Secrets are. Every Secret the cluster holds is
in the keyspace, so the snapshot file holds them too. Encryption at rest
changes what a stored value looks like. An encrypted Secret starts with a
prefix of the form `k8s:enc:<provider>:v1:<key name>:` ([Encrypt
data][encrypt-data]). That protects the value inside etcd. It does not protect
a file once it has been copied out, which is why the snapshot needs its own
encryption, covered in the threats below.

The keyspace also names the node. In the lab, the kind node is named after the
cluster with `-control-plane` added, and the old cluster's state records that
name. A rebuild that brings the control plane up under a different node name
does not match the state it was given, so the name is part of what a restore
has to reproduce.

A snapshot also carries an integrity check. Taking one from a live
member with `etcdctl snapshot save` adds an integrity hash, and `etcdutl
snapshot restore` checks that hash. A copy of the member's `member/snap/db`
file carries no hash, so it restores only with `--skip-hash-check`. From etcd
v3.6 on, restore is done with `etcdutl`, not `etcdctl` ([etcd
recovery][etcd-recovery]). The Kubernetes page says the same: using `etcdctl`
for restoring was deprecated since etcd v3.5.x and was slated for removal in
v3.6 ([Restoring an etcd cluster][k8s-restore]).

**Identity is the kit.** The cluster's identity is not in etcd. It sits in
certificate authorities and a service account key pair. This chapter calls that
set, with a few more files, the kit. kubeadm needs three CAs, each with a
certificate and a key: `ca`, `etcd/ca` and `front-proxy-ca`. It also needs the
service account pair, `sa.key` and `sa.pub` ([kubeadm certificates][k8s-certs]).

The kit can be copied in before a cluster starts. If a certificate and key
pair already exist and are compliant, kubeadm uses them and skips generating
that one, and the same holds for kubeconfig files ([kubeadm implementation
details][k8s-impl]). The HA guide copies the same CA and `sa` files to each
additional control-plane node ([HA control plane][k8s-ha]). The kit is
therefore what makes several control-plane nodes one cluster.

Two more files belong in the kit although kubeadm does not ask for them. The
first is the encryption configuration with its key. The snapshot holds
Secrets as ciphertext, and without that key those values cannot be read (step
13 shows the failure). Older plaintext revisions can still be in the file (step
5b and step 10c). The second is `admin.conf`, so you can talk to the rebuilt
cluster at once. Step 9 lists the whole kit. The age private key and the
bucket credential are restore-time secrets too, but they are not part of the
kit: they are held apart from it (see "On the kit row").

The kit is also the most sensitive material in this chapter. Whoever holds
the CA keys can mint certificates the cluster will accept. So the kit is kept
offline, and kept apart from the backup bucket and from the age private key
that opens the snapshot. Someone who gets the bucket should find encrypted
snapshots and nothing that lets them sign identities.

**The rest regenerates.** Anything that is neither state nor the kit can be
generated again. In the rebuild the lab runs, only the CA and `sa` files are
reused, and the leaf certificates are regenerated. The split is what matters:
the CA and `sa` files must be kept safe, and the leaf certificates do not have
to be kept at all.

**Revisions are the clock.** Every write to the keyspace moves the revision
forward. The API server exposes a value called `resourceVersion`. The docs say
it is a string that identifies the server's internal version of an object,
that clients must pass it back unmodified, and that clients treat it as opaque
([API concepts][api-concepts]). In this build, `resourceVersion` equals the
key's `mod_revision`, as step 4 of the lab shows. The docs do not promise
that, so the equality is an implementation detail. Code that reads
`resourceVersion` as a clock is relying on something the docs leave open.

The clock is what makes a restore risky. Watchers and informer caches hold
revisions they have already seen. A restore from an older snapshot can leave
the store's revision below those numbers. etcd's answer for Kubernetes is
`--bump-revision N`, which adds N to the snapshot's revision, together with
`--mark-compacted`, which terminates all watches and invalidates informer
caches ([etcd recovery][etcd-recovery], "Restoring with revision bump"). The
docs' example N is 1'000'000'000, which they describe as enough for a week-old
snapshot at under 1500 writes per second.

**The restore order.** The Kubernetes procedure has a fixed order. Stop all API
server instances. Restore all etcd instances. Restart the API servers. Then
restart kube-scheduler, kube-controller-manager and kubelet, so that none of
them keeps working from stale data. The critical components lose their leader
lock during the restore and restart with it ([Restoring an etcd
cluster][k8s-restore]).

## Threats and controls

The threats below are specific to etcd state and the kit. They do not repeat
material that other chapters own. Compaction, defragmentation and the NOSPACE
alarm are covered in [11.08][ch1108]. The control that encrypts Secrets in the
cluster is covered in [05.04][ch0504], and this chapter uses it without
re-deriving it. The drill that fills etcd and recovers it is in [19.05][ch1905].

| Threat | Control | Where it goes deeper |
|---|---|---|
| The snapshot file holds every Secret | Encrypt each snapshot with age before it leaves the node, and keep Secrets encrypted at rest in etcd | [05.04][ch0504]; [age][age] |
| The kit holds the CA private keys | Keep the kit offline, apart from the backup bucket and the age private key | [kubeadm certificates][k8s-certs] |
| A backup credential on the node can overwrite or delete backups | Give the node a key that can only add objects, and use object lock or versioning where the store has them. Pruning then belongs to the store's own expiry or to a separate credential, not to the node's script. The lab does not run this (see "Cited, not run") | [08.02, backup security][ch0802-sec] |
| A backup Pod needs hostPath and root to reach the client certificates | Run the backup from a systemd timer on the node, so no Pod needs hostPath, root or a namespace exception | [Pod Security Standards][pss]; [systemd.timer][systemd-timer] |
| A restore sends the revision backwards, and watchers act on old numbers | Restore with `--bump-revision N` and `--mark-compacted`, so watches end and informer caches are invalidated | [etcd recovery][etcd-recovery] |
| A restore without the key leaves the Secrets unreadable | Keep the key that encrypts Secrets outside the snapshot and the bucket, and test the restore with it. The lab shows the failure in step 13 | [05.04][ch0504] |

**On the backup Pod row.** Pod Security Baseline forbids hostPath volumes, and
Restricted inherits that rule. The guide's kind config exempts `kube-system`,
so a CronJob that mounts the etcd client certificates by hostPath would have
to run there, as root, with a hostPath volume. A systemd timer on the node
needs none of that. With `OnCalendar=` and `Persistent=true`, a missed run
after downtime still runs ([systemd.timer][systemd-timer]).

**On the restore row.** The bump is the step a reader is most likely to leave
out, because a restore without it can still bring the API server up. Put
`--bump-revision` and `--mark-compacted` in the restore command itself, so
nobody has to remember them during an incident. The lab restores with both
flags in every restore into a running cluster and never runs one into a
cluster without them (see "Cited, not run"). The one restore that skips them
is the scratch restore in step 10c, which only proves that the file restores
and is never started.

**On the kit row.** Encrypting the snapshot and keeping the kit offline are
separate acts. A reader who encrypts the snapshot but leaves the CA key in the
same bucket has protected the wrong thing. The age private key and the kit
need separate homes, so that one compromised location does not give an
attacker both the snapshot and the means to sign identities. The age private
key and the bucket credential are restore-time secrets held apart from the
kit, not files in it. The lab puts them in one directory beside the kit
(step 9) as a shortcut, because everything runs on one machine.

**On the Secrets row.** The snapshot holds every Secret, so the snapshot is as
sensitive as the most sensitive Secret in the cluster. Its encryption, its
storage and its access list follow from that.

## Diagrams

Diagram A shows where the cluster's state lives. Clients reach it through
the apiserver. The apiserver stores each object under a key in `/registry`
in etcd. The recovery kit sits outside the cluster and holds the files a
rebuild needs before it can start.

```mermaid
flowchart LR
  subgraph node[Control-plane node]
    api[kube-apiserver] --> etcd[(etcd)]
    etcd --> reg["/registry keys<br/>one key per object"]
  end
  clients[kubectl and controllers] --> api
  kit[Recovery kit<br/>CA and sa files] -. needed at rebuild .-> api
```

Diagram B shows the backup path. A systemd timer on the node takes a
snapshot, encrypts it with age, and uploads it to an object store outside
the cluster. Retention and the restore test are the last two stops. The
restore test decrypts with the private key, which never touches the node.

```mermaid
flowchart LR
  timer[systemd timer] --> snap[etcdctl snapshot save]
  snap --> enc[age: encrypt to the public key]
  enc --> store[(object store<br/>on the kind network)]
  store --> test[restore test<br/>decrypt with the private key]
  test --> restore[etcdutl snapshot restore]
```

## Hands-on: etcd, a restore and a rebuild on one-node kind clusters

**Run it with its script.** The blocks below show what
[labs/19-06.sh](../examples/security-lab/labs/19-06.sh) runs, so do not paste
them as they stand.

The lab is one script. It makes three one-node kind clusters of its own, one
at a time, runs a step on each, and deletes everything when it ends. The
steps read the keyspace, make a snapshot, restore it, schedule an encrypted
backup to an object store, rebuild the cluster from that backup and the kit,
and then break the rebuild twice on purpose. The output blocks below are
copied from its recorded transcript, and the headings give the transcript's
step numbers (for example, "step 4b").

The commands call variables and helper functions that the script defines, so
read them as the script's steps and not as lines to paste into a shell. These
are the helpers that matter. `NODE` is the node container's name
(`p19-06-etcd-control-plane`, and `p19-06-other-control-plane` in step 14),
`KIT` is a directory on the host that holds the recovery kit (step 9), and
`BIN` holds the pinned tools (step 1). The script defines two more helpers,
`compare_counts` and `apply_config`, which step 6 and step 5 introduce where
they first run.

```bash
# ectl: etcdctl in the node, with the node's own etcd client certificate
ectl() {
  docker exec "$NODE" etcdctl --endpoints=https://127.0.0.1:2379 \
    --cacert=/etc/kubernetes/pki/etcd/ca.crt \
    --cert=/etc/kubernetes/pki/etcd/server.crt \
    --key=/etc/kubernetes/pki/etcd/server.key "$@"
}
# s3: rclone in the node, against the object store (step 10)
s3() { docker exec --env-file "$KIT/backup.env" "$NODE" rclone "$@"; }
# wait_for 'command' N: run the command every 5 seconds, up to N times
wait_for() { local i; for i in $(seq 1 "$2"); do eval "$1" >/dev/null 2>&1 && return 0; sleep 5; done; return 1; }
```

### Lab header

- **Tier:** A. Three one-node kind clusters, made and deleted by the script,
  one at a time: `p19-06-etcd` (the source), `p19-06-etcd` again (the rebuild)
  and `p19-06-other` (a rebuild under another node name, on purpose). The
  script refuses to start if `p19-06-etcd`, `p19-06-other`, the object store
  container or the placeholder container already exists, and it refuses before
  it creates or deletes anything. Run it only against a machine where you
  own the Docker engine, and never point it at a cluster you care about. It
  also refuses to start when `DOCKER_HOST` is set or the Docker context
  points at a remote engine, because it mounts and copies host paths.
- **Run it:** from the repository root, `bash
  full-guide/examples/security-lab/labs/19-06.sh`. The script defines
  `api_ready` (`kubectl get --raw /readyz`), `fp` (the SHA-256 fingerprint of
  a certificate in the node), `ENC_MOUNT` (the encryption directory of the
  kit) and `LATEST` (the newest object in the bucket). The chapter uses them
  as the script does.
- **Versions:**
  - kind v0.33.0, kubectl v1.37.2
  - Kubernetes v1.37.0, with the node image `kindest/node:v1.37.0` at digest
    `sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5`
  - etcd 3.7.0. The kubeadm default for Kubernetes v1.37.0 is the image tag
    `3.7.0-0` ([kubeadm constants for v1.37.0][kubeadm-constants])
  - etcdctl and etcdutl v3.7.0, age v1.4.0, rclone v1.76.1
  - Garage v2.6.0, image digest
    `sha256:4b5a318fc9fe2fbec5d3af590eeafe05d83492e6411266fa0b9e215c20264013`
  - busybox, by digest
    `sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662`
    (the `busybox:1.36` pin that [05.04][ch0504] uses)
- **Downloads:** each archive is checked against its SHA-256 before the lab
  uses it. The digests are the ones the releases publish:

| Download | SHA-256 |
|---|---|
| etcd v3.7.0, linux-amd64 tarball | `b05cb07f5686dab8f9cdab89986b44f0dd24aaf5c627176aff325e21fa56f9f0` |
| age v1.4.0, linux-amd64 tarball | `63d2f666efd5456eff86c956449ecb322f2b6eb6c5a5af4714ebb318650867cd` |
| rclone v1.76.1, linux-amd64 zip | `76e009a1d5d9325eeec3f9e0f6140c48f7b06a8cc66cec4d8ce8f1024ffa6c31` |

- **Sources:** the [etcd v3.7.0 release][rel-etcd], the [age v1.4.0
  release][rel-age] and the [rclone v1.76.1 release][rel-rclone]. The lab
  pins etcd v3.7.0, not the newer v3.7.4, so that the client matches the
  server in the static Pod. Patch releases of one minor version are
  supported together ([Restoring a snapshot][k8s-etcd]).
- **Namespace:** `p19-06-app`, labelled `restricted` for enforce, audit and
  warn, with a default-deny NetworkPolicy. The only Pod is `web`, and it
  carries the baseline from [01.01][baseline].
- **Script:** [labs/19-06.sh][script] (679 lines). The disk check, steps 6b to
  6f, is its own script, [labs/19-06-fio.sh][script-fio] (301 lines).
- **Evidence:** [evidence/19-06.txt][transcript] (708 lines) is the captured
  transcript. Lines 539 to 708 are the later disk-check recording, steps 6b
  to 6f.
- **Needs, if you run it yourself:** a Linux host with Docker, kind, kubectl,
  `jq`, `curl`, `unzip` and `openssl`. The lab was recorded on Linux only. It
  has not been run on macOS. Only one cluster runs at a time, so the peak is
  one node plus the store, which the recording measured at under 1 GiB (steps
  10d and 12). For the disk check you also need a local Docker engine (the
  script refuses a remote `DOCKER_HOST`), kind, kubectl, `jq`, and network
  access for the `apk` package that builds the fio image. It runs one kind
  cluster. The disk check was
  also recorded on Linux only, and has not been run on macOS.
- **Touches:** three kind clusters, one Garage container (`p19-06-garage`),
  one busybox container (`p19-06-hold`), the namespace `p19-06-app`, and
  temporary directories on the host. The script deletes all of them on exit.
  Nothing reaches a cloud. The disk check adds the cluster `p19-06-fio`, the
  namespace `p19-06-fio` (labelled `restricted`) and the local image
  `p19-06-fio:3.43-r0`. Its script deletes the cluster and the image on exit.
- **Disk check:** tier A, run from the repository root with `bash
  full-guide/examples/security-lab/labs/19-06-fio.sh`. kind v0.33.0,
  Kubernetes v1.37.0 by digest, `alpine:3.25.1` by digest, and fio 3.43-r0
  pinned by package version. The script downloads no archive of its own, so
  there is no checksum to check. The base image and the `apk` package come
  from their registries, and `apk` checks the package's signature. If Alpine
  drops the pinned package, the build fails and the script stops.

The lab runs etcd with `unsafe-no-fsync`, because the clusters are disposable.
The flag skips etcd's fsync, so etcd's own fsync histogram does not measure
the disk here (step 6c). That flag trades durability for speed. Never copy it
to a cluster you care about.

The `p19-06-app` namespace has a default-deny NetworkPolicy and no allow
rules, because the `web` Pod only sleeps and nothing talks to it.

**Where it was recorded.** The committed transcript is a runner recording:
the run was on a GitHub Actions runner. Eight of the nine recorded runs were
on a runner. The runner was Ubuntu 26.04.1 with kernel 7.0.0-1020-azure, 4
vCPU and about 16 GiB of memory. The run is [GitHub Actions run
48910509693][run]. Run 4 was on a 4-core, 7 GiB machine, and its node used
940 MiB with the source cluster and 670 MiB after the rebuild, and its rebuild
took 189 s. Those figures come from that earlier run of the same
script. They are not in the committed transcript, so treat them as a note and
not as evidence. The first 14 lines of the transcript are its header, copied
here:

<!-- gate: output -->
```text
# Runner recording for 19-running-kubernetes-yourself/06-etcd-backup-restore-and-rebuild.md.
# It ran on a GitHub Actions runner, not on the lab host. Run URL:
# https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/48910509693 (attempt 1)
# Commit: bbfe847df09eedb96c5454accf58734c97568485
# Tier A: a kind cluster of 0 nodes, Kubernetes  (kind v0.33.0,
# node image pinned by digest in examples/security-lab/kind), kubectl
# v1.37.2, Helm v3.22.1. Node runtime: .
# Host: Ubuntu 26.04.1 LTS, kernel 7.0.0-1020-azure, 4 vCPU, about 16 GiB of
# memory, Docker 29.4.2. Recorded by running
# examples/security-lab/labs/19-06.sh from the workflow lab-on-runner.yml.
# Paths of the runner's checkout and temporary directory are written as
# <repo> and <tmp>. Terminal colour codes are removed, and tabs become spaces
# (tab stops every 4 columns, as the evidence gate reads a chapter's code
# blocks). Nothing else is edited.
```

One thing in that header needs a word. It says "a kind cluster of 0 nodes"
and leaves the Kubernetes version and the node runtime blank, because the
harness wrote that line for a script that makes its own clusters (the generic
runner job's `cluster` input was `none`). The script made the three one-node
clusters above, and the Lab header gives their versions.

The disk check (steps 6b to 6f) was recorded later in the same file, at lines
539 to 708, in [run 50893845902][run-fio]. It was one run, on one runner.

#### What did not work the first time

The lab took nine runs of the harness, and all nine were used. Runs 1, 3,
4, 6, 7, 8 and 9 ran to the end. Run 2 hit the 60-minute job limit. Run 5
stopped at step 10 (item 5 below). Run 3 passed and led to the last fixes. Run
7 was the first recording. A review then changed the script, and run 8 was the
second. A second review added the remote-engine guard, and run 9 is the
recording. These problems came up on the way, and each one changed the
script.

1. `etcdctl get --count-only` needs `-w fields` to print a count, and the
   script's first form failed without it.
2. The first script counted objects with `apiserver_storage_objects`. The
   1.37.0 apiserver does not publish that metric, and the script waited 150 s
   for a series that never came. It now compares the etcd counts with
   `apiserver_resource_objects` (step 6).
3. The credentials file was not yet written when the object store step ran
   (run 1).
4. A line continuation in the script's `run()` helper broke in run 2, so the
   Garage container never started. rclone's default retries then looped for
   about 50 minutes, until the 60-minute job limit. The script now sets
   `RCLONE_RETRIES=2`, `RCLONE_LOW_LEVEL_RETRIES=2`, `RCLONE_CONTIMEOUT=5s`
   and `RCLONE_TIMEOUT=30s`, so a store that does not answer fails in
   seconds.
5. Run 5 failed on the credentials file. rclone refused it with `invalid env
   file ... variable 'run <<'CMD'' contains whitespaces`, and the script
   stopped with "the object store did not start". The heredoc that writes the
   file was fixed.
6. The first way out of the wrong-node-name case (step 14b) deleted the old
   Node and cleared the control-plane taint. In run 4 that left the cluster
   with no Node at all (`No resources found`) and the Pod with no node. The
   kubelet had to be restarted so that it registers the node again. Step 14b
   now restarts it.

### 1. Pinned tools

The lab script writes `fetch.sh` itself (the heredoc in
[labs/19-06.sh][script], step 1) and runs it first, so there is no file to
download. It fetches etcd, age and rclone from their release pages and checks
each archive against the SHA-256 in the table above. For etcd and rclone it also checks that the pin matches the release's
own `SHA256SUMS` file. age publishes no checksum file, only a digest for each
asset on its release page, so its archive gets the first check only.

```bash
# fetch.sh is written by the lab script; BIN and the pins are the script's variables
bash fetch.sh
```

<!-- gate: output -->
```text
$ bash fetch.sh
etcd v3.7.0: the pin matches the release's SHA256SUMS
etcd.tgz: OK
age.tgz: OK
rclone v1.76.1: the pin matches the release's SHA256SUMS
rclone.zip: OK
```

The version check runs each binary from the `$BIN` directory.

```bash
"$BIN/etcdctl" version | head -1; "$BIN/etcdutl" version | head -1; "$BIN/age" --version; "$BIN/rclone" version | head -1
```

<!-- gate: output -->
```text
$ "$BIN/etcdctl" version | head -1; "$BIN/etcdutl" version | head -1; "$BIN/age" --version; "$BIN/rclone" version | head -1
etcdctl version: 3.7.0
etcdutl version: 3.7.0
v1.4.0
rclone v1.76.1
```

etcdctl and etcdutl are both 3.7.0. Restores are done with `etcdutl` from
etcd 3.6 on, not with `etcdctl`:
[etcd recovery guide](https://etcd.io/docs/v3.7/op-guide/recovery/).

### 2. A one-node cluster with an encryption config

The script makes a kind cluster with one control-plane node whose apiserver
loads an encryption config, the way [05.04][ch0504] step 1 does. The config
starts with an `identity` provider only, so the reload flag is on and nothing
is encrypted yet. Step 5 adds the key. Two fragments of the kind config matter
here. Neither has a `kind:` line, so they read as fragments. The first mounts
the Pod Security configuration and the directory that holds the encryption
config into the node container:

```yaml
# Fragment: the node entry of the kind config. Both mounts are read-only.
nodes:
  - role: control-plane
    extraMounts:
      - hostPath: <repo>/full-guide/examples/security-lab/kind/pod-security-admission.yaml
        containerPath: /etc/kubernetes/policies/pod-security-admission.yaml
        readOnly: true
      - hostPath: <the lab's temporary encryption directory>
        containerPath: /etc/kubernetes/enc
        readOnly: true
```

The second is the body of the `ClusterConfiguration` patch. It adds etcd's
`unsafe-no-fsync` (lab only), the admission config, the encryption flags and
the volumes that let the static Pod read both directories:

```yaml
# Fragment: the ClusterConfiguration patch in the kind config.
etcd:
  local:
    extraArgs:
      - name: unsafe-no-fsync   # lab only, never copy it
        value: "true"
apiServer:
  extraArgs:
    - name: admission-control-config-file
      value: /etc/kubernetes/policies/pod-security-admission.yaml
    - name: encryption-provider-config
      value: /etc/kubernetes/enc/encryption-config.yaml
    - name: encryption-provider-config-automatic-reload
      value: "true"
  extraVolumes:
    - name: pod-security-config
      hostPath: /etc/kubernetes/policies
      mountPath: /etc/kubernetes/policies
      readOnly: true
      pathType: DirectoryOrCreate
    - name: encryption
      hostPath: /etc/kubernetes/enc
      mountPath: /etc/kubernetes/enc
      readOnly: true
      pathType: DirectoryOrCreate
```

A third patch, not shown, raises kubeadm's wait timeouts. The kind version and
the cluster creation come first.

```bash
kind version
kind create cluster --name p19-06-etcd --config kind.yaml --kubeconfig "$KUBECONFIG" --wait 600s 2>&1 | grep -E 'Creating cluster|Set kubectl context'
```

<!-- gate: output -->
```text
$ kind version
kind v0.33.0 go1.26.7 linux/amd64
$ kind create cluster --name p19-06-etcd --config kind.yaml --kubeconfig "$KUBECONFIG" --wait 600s 2>&1 | grep -E 'Creating cluster|Set kubectl context'
Creating cluster "p19-06-etcd" ...
Set kubectl context to "kind-p19-06-etcd"
```

The kind node image has no `etcdctl`, `etcdutl` or `rclone`, so the script
copies the pinned binaries from `$BIN` into the node (it copies `age` later,
in step 10b):

```bash
for t in etcdctl etcdutl rclone; do docker cp "$BIN/$t" "$NODE:/usr/local/bin/$t"; done
```

Check the node, the etcd image the kubelet runs, and the etcd version the
server reports.

```bash
kubectl get nodes -o custom-columns=NAME:.metadata.name,KUBELET:.status.nodeInfo.kubeletVersion
kubectl -n kube-system get pod -l component=etcd -o jsonpath='{.items[0].spec.containers[0].image}{"\n"}'
ectl endpoint status -w json | jq -r '"etcd server " + .[0].Status.version'
ectl endpoint health
```

<!-- gate: output -->
```text
$ kubectl get nodes -o custom-columns=NAME:.metadata.name,KUBELET:.status.nodeInfo.kubeletVersion
NAME                        KUBELET
p19-06-etcd-control-plane   v1.37.0
$ kubectl -n kube-system get pod -l component=etcd -o jsonpath='{.items[0].spec.containers[0].image}{"\n"}'
registry.k8s.io/etcd:3.7.0-0
$ ectl endpoint status -w json | jq -r '"etcd server " + .[0].Status.version'
etcd server 3.7.0
$ ectl endpoint health
https://<ip>:2379 is healthy: successfully committed proposal: took = 11.775319ms
```

The node is named after the cluster with `-control-plane` added. The etcd
pod runs `registry.k8s.io/etcd:3.7.0-0`, the tag kubeadm defaults to for
Kubernetes v1.37.0.

### 3. The workload and the keyspace

The manifest below is the lab's workload, with the script's `$NS` and `$BB`
variables expanded. It carries the baseline from [01.01][baseline] in full: a
`restricted` namespace, a ServiceAccount of its own with automounting off, a
default-deny NetworkPolicy, and a busybox image pinned by digest. The `web`
Deployment runs `sleep` so that it stays up, and its grace period is 2
seconds because `sleep` has nothing to clean up. The ConfigMap `settings` is
the object step 4 changes.

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: p19-06-app
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: web
  namespace: p19-06-app
automountServiceAccountToken: false
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny
  namespace: p19-06-app
spec:
  podSelector: {}
  policyTypes:
    - Ingress
    - Egress
---
apiVersion: v1
kind: ConfigMap
metadata:
  name: settings
  namespace: p19-06-app
data:
  tier: bronze
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: web
  namespace: p19-06-app
spec:
  replicas: 1
  selector:
    matchLabels:
      app: web
  template:
    metadata:
      labels:
        app: web
    spec:
      serviceAccountName: web
      automountServiceAccountToken: false
      terminationGracePeriodSeconds: 2
      securityContext:
        runAsNonRoot: true
        runAsUser: 65534
        runAsGroup: 65534
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: app
          # busybox:1.36, pinned by digest
          image: busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662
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
              memory: 32Mi
          volumeMounts:
            - name: tmp
              mountPath: /tmp
      volumes:
        - name: tmp
          emptyDir: {}
```

The ServiceAccount does not automount its token, so the Pod has no API
credential. The NetworkPolicy allows no traffic in either direction. Apply
the manifest, create the Secret the lab reads later, and wait for the
rollout.

```bash
kubectl apply -f app.yaml
for i in $(seq 1 60); do kubectl get serviceaccount web -n p19-06-app >/dev/null 2>&1 && break; sleep 1; done
kubectl create secret generic db-credentials -n p19-06-app --from-literal=password=lab-marker-19-06
kubectl -n p19-06-app rollout status deploy/web --timeout=240s
```

<!-- gate: output -->
```text
$ kubectl apply -f app.yaml
namespace/p19-06-app created
serviceaccount/web created
networkpolicy.networking.k8s.io/default-deny created
configmap/settings created
deployment.apps/web created
$ for i in $(seq 1 60); do kubectl get serviceaccount web -n p19-06-app >/dev/null 2>&1 && break; sleep 1; done
$ kubectl create secret generic db-credentials -n p19-06-app --from-literal=password=lab-marker-19-06
secret/db-credentials created
$ kubectl -n p19-06-app rollout status deploy/web --timeout=240s
Waiting for deployment "web" rollout to finish: 0 of 1 updated replicas are available...
deployment "web" successfully rolled out
```

Now count the keys under `/registry`. Each object is one key, so the count
is the number of objects the cluster holds, system objects included. The
second command groups the keys by resource type and prints the largest
twelve groups.

```bash
ectl get /registry --prefix --keys-only | grep -v '^$' | wc -l
ectl get /registry --prefix --keys-only | grep -v '^$' | sed 's#^/registry/##' | awk -F/ '{k=($1 ~ /\./)?$1"/"$2:$1; n[k]++} END {for (k in n) print n[k], k}' | sort -rn | head -n 12
ectl get /registry/configmaps/p19-06-app --prefix --keys-only | grep -v '^$'
ectl get /registry --prefix --keys-only | grep -c "$NODE"
```

<!-- gate: output -->
```text
$ ectl get /registry --prefix --keys-only | grep -v '^$' | wc -l
377
$ ectl get /registry --prefix --keys-only | grep -v '^$' | sed 's#^/registry/##' | awk -F/ '{k=($1 ~ /\./)?$1"/"$2:$1; n[k]++} END {for (k in n) print n[k], k}' | sort -rn | head -n 12
77 clusterroles
64 clusterrolebindings
53 events
51 serviceaccounts
22 apiregistration.k8s.io/apiservices
15 configmaps
12 roles
12 rolebindings
11 flowschemas
10 pods
8 prioritylevelconfigurations
6 namespaces
$ ectl get /registry/configmaps/p19-06-app --prefix --keys-only | grep -v '^$'
/registry/configmaps/p19-06-app/kube-root-ca.crt
/registry/configmaps/p19-06-app/settings
$ ectl get /registry --prefix --keys-only | grep -c "p19-06-etcd-control-plane"
19
```

The keyspace holds 377 keys. The key is `/registry/<resource>/...`, and for a
group other than the core group the group comes first, as in
`apiregistration.k8s.io/apiservices` above. Most of the keys are cluster
objects that nobody created by hand: 77 ClusterRoles, 64 ClusterRoleBindings,
53 events and 51 ServiceAccounts. The workload's own part is small. Its
ConfigMaps are the two keys under `p19-06-app`.

The last count matters for the rebuild. Nineteen keys carry the node name
`p19-06-etcd-control-plane`. The state names its node, so a rebuild that
gives the node a new name leaves those keys pointing at a node that is
gone. That is why the rebuild in step 11 keeps the name, and step 14 tests
the same rebuild under a different name to show what breaks. In short,
the node name must match, and the node address need not.

### 4. Revisions and a compaction

Every key has three counters that move with writes: `create_revision`,
`mod_revision` and `version`. The apiserver's `resourceVersion` is a string
that clients pass back unmodified. In this lab it equals the key's
`mod_revision`. That is an implementation detail, not a contract, and the
[API concepts page][api-concepts] treats it as opaque.

Read the ConfigMap, then patch it, then read it again.

```bash
KEY=/registry/configmaps/p19-06-app/settings
ectl get $KEY -w json | jq -c '{header_revision: .header.revision, create_revision: .kvs[0].create_revision, mod_revision: .kvs[0].mod_revision, version: .kvs[0].version}'
kubectl get cm settings -n p19-06-app -o jsonpath='resourceVersion={.metadata.resourceVersion}{"\n"}'
kubectl patch cm settings -n p19-06-app --type merge -p '{"data":{"tier":"silver"}}'
ectl get $KEY -w json | jq -c '{header_revision: .header.revision, create_revision: .kvs[0].create_revision, mod_revision: .kvs[0].mod_revision, version: .kvs[0].version}'
kubectl get cm settings -n p19-06-app -o jsonpath='resourceVersion={.metadata.resourceVersion}{"\n"}'
```

<!-- gate: output -->
```text
$ KEY=/registry/configmaps/p19-06-app/settings
$ ectl get $KEY -w json | jq -c '{header_revision: .header.revision, create_revision: .kvs[0].create_revision, mod_revision: .kvs[0].mod_revision, version: .kvs[0].version}'
{"header_revision":530,"create_revision":479,"mod_revision":479,"version":1}
$ kubectl get cm settings -n p19-06-app -o jsonpath='resourceVersion={.metadata.resourceVersion}{"\n"}'
resourceVersion=479
$ kubectl patch cm settings -n p19-06-app --type merge -p '{"data":{"tier":"silver"}}'
configmap/settings patched
$ ectl get $KEY -w json | jq -c '{header_revision: .header.revision, create_revision: .kvs[0].create_revision, mod_revision: .kvs[0].mod_revision, version: .kvs[0].version}'
{"header_revision":531,"create_revision":479,"mod_revision":531,"version":2}
$ kubectl get cm settings -n p19-06-app -o jsonpath='resourceVersion={.metadata.resourceVersion}{"\n"}'
resourceVersion=531
```

Before the patch, `create_revision`, `mod_revision` and the
`resourceVersion` all read 479. The `version` is 1, because the key has
been written once. The patch moves the cluster's revision from 530 to 531
and sets `mod_revision` and `resourceVersion` to 531. `create_revision` does
not move, and `version` goes to 2. The `version` counts writes to this one
key, not revisions of the whole store.

### 4b. Deliberate failure: read a revision after compaction removed it

This step breaks on purpose. Before it, the script patched the ConfigMap once
more (`tier: gold`, not printed), which moved the cluster to revision 532.
The lab reads revision 531 while it still exists, then compacts the store at
revision 532, then reads 531 again. The two numbers are the script's
`$OLD_REV` and `$CUR_REV`, so they differ from run to run. The second read is
the failure the lab is for.

```bash
ectl get /registry/configmaps/p19-06-app/settings --rev=531 -w json | jq -c '{mod_revision: .kvs[0].mod_revision, version: .kvs[0].version}'
ectl compact 532
ectl get /registry/configmaps/p19-06-app/settings --rev=531 2>&1 | grep '^Error'
ectl get /registry/configmaps/p19-06-app/settings -w json | jq -c '{mod_revision: .kvs[0].mod_revision, version: .kvs[0].version}'
```

<!-- gate: output -->
```text
$ ectl get /registry/configmaps/p19-06-app/settings --rev=531 -w json | jq -c '{mod_revision: .kvs[0].mod_revision, version: .kvs[0].version}'
{"mod_revision":531,"version":2}
$ ectl compact 532
compacted revision 532
$ ectl get /registry/configmaps/p19-06-app/settings --rev=531 2>&1 | grep '^Error'
Error: etcdserver: mvcc: required revision has been compacted
$ ectl get /registry/configmaps/p19-06-app/settings -w json | jq -c '{mod_revision: .kvs[0].mod_revision, version: .kvs[0].version}'
{"mod_revision":532,"version":3}
```

Once a revision is compacted, etcd no longer serves reads at that revision.
The current value still reads normally. Its `mod_revision` is now 532 and its
`version` is 3, because of the unprinted `gold` patch. The error text is the
one etcd documents for this case ([etcd maintenance guide][etcd-maint]).

The kube-apiserver does not wait for an operator to compact. By default it
requests compaction every five minutes, and the flag
`--etcd-compaction-interval` sets that period. Setting it to zero turns the
apiserver's compaction requests off ([kube-apiserver reference][apiserver-ref]).
Compaction, defragmentation and the NOSPACE alarm have their own drills in
[11.08][ch1108], and [19.05][ch1905] fills etcd and recovers
it, so this chapter does not repeat them. What matters here is that a restore
can move the revision backwards, which step 8 handles with a revision bump
([etcd recovery guide][etcd-recovery]).

### 5. A Secret read raw from etcd

A Secret is stored in etcd under `/registry/secrets`. The cluster so far has
the encryption flag on and an `identity`-only config, so nothing is encrypted:
the value is in the store as the apiserver wrote it. The first read below
takes the raw value, checks its first four bytes, and searches it for the
marker that the lab put in the Secret.

```bash
ectl get /registry/secrets/p19-06-app/db-credentials --print-value-only > before.raw
head -c 4 before.raw | od -An -c
grep -a -o 'lab-marker-19-06' before.raw
```

<!-- gate: output -->
```text
$ ectl get /registry/secrets/p19-06-app/db-credentials --print-value-only > before.raw
$ head -c 4 before.raw | od -An -c
   k   8   s  \0
$ grep -a -o 'lab-marker-19-06' before.raw
lab-marker-19-06
```

The first four bytes are `k8s` followed by a NUL byte, and the marker is
readable. Anyone who can read the etcd data directory or a snapshot can read
this Secret.

Next the lab adds a `secretbox` key to the encryption config and creates a
second Secret. `apply_config` is the script's helper. It writes the file and
waits until the apiserver's encryption-config metrics change, and the line
it prints is its own output.

```bash
apply_config with-key
kubectl create secret generic api-token -n p19-06-app --from-literal=token=lab-marker-19-06
ectl get /registry/secrets/p19-06-app/api-token --print-value-only > after.raw
grep -a -o 'k8s:enc:[a-z]*:v1:[a-z0-9]*:' after.raw
grep -a -c 'lab-marker-19-06' after.raw
ectl get /registry/secrets/p19-06-app/db-credentials --print-value-only | grep -a -c 'lab-marker-19-06'
```

<!-- gate: output -->
```text
$ apply_config with-key
apiserver reloaded the encryption config
$ kubectl create secret generic api-token -n p19-06-app --from-literal=token=lab-marker-19-06
secret/api-token created
$ ectl get /registry/secrets/p19-06-app/api-token --print-value-only > after.raw
$ grep -a -o 'k8s:enc:[a-z]*:v1:[a-z0-9]*:' after.raw
k8s:enc:secretbox:v1:key1:
$ grep -a -c 'lab-marker-19-06' after.raw
0
$ ectl get /registry/secrets/p19-06-app/db-credentials --print-value-only | grep -a -c 'lab-marker-19-06'
1
```

The new Secret is stored with the prefix `k8s:enc:secretbox:v1:key1:`, and
the marker count is 0. The old Secret, `db-credentials`, was written before
the config existed, and it still holds the marker in plain text. Encryption
applies to a value when it is written, so the old value stays as it was
until something rewrites it. The reload needs no restart: with automatic
reload on, the apiserver polls the file every minute, and the
[encrypt-data task][encrypt-data] describes the provider prefix.

Step 5b rewrites every Secret so that its current value is ciphertext. The
control itself, and the choice of key provider, belong to [05.04][ch0504].

```bash
kubectl get secrets --all-namespaces -o json | kubectl replace -f - | grep -c replaced
ectl get /registry/secrets/p19-06-app/db-credentials --print-value-only | grep -a -o 'k8s:enc:[a-z]*:v1:[a-z0-9]*:'
kubectl get secret db-credentials -n p19-06-app -o jsonpath='{.data.password}' | base64 -d; echo
```

<!-- gate: output -->
```text
$ kubectl get secrets --all-namespaces -o json | kubectl replace -f - | grep -c replaced
3
$ ectl get /registry/secrets/p19-06-app/db-credentials --print-value-only | grep -a -o 'k8s:enc:[a-z]*:v1:[a-z0-9]*:'
k8s:enc:secretbox:v1:key1:
$ kubectl get secret db-credentials -n p19-06-app -o jsonpath='{.data.password}' | base64 -d; echo
lab-marker-19-06
```

Three Secrets were rewritten, and the current value of the old one is now
ciphertext in etcd. The API still returns the plain value, because the
apiserver decrypts on read. The rewrite adds a new, encrypted revision. It
does not remove the older plaintext revision, which stays in etcd's history
until a compaction drops it (the apiserver requests one every 5 minutes by
default) and, in the data file, until a defragmentation reclaims the space.
So a snapshot taken right after this step can still hold the plaintext marker.
Step 10c counts the marker in a snapshot taken later and still finds it, so
the rewrite alone does not make a snapshot safe to hand around. The key matters
either way (step 13).

### 6. The storage metrics against etcd

The apiserver exposes counts and sizes of what it stores. Compare them with
the keys etcd holds for the same resource types. The script's
`compare_counts` helper prints the etcd key count next to the apiserver's
`apiserver_resource_objects` count for each type. The apiserver polls etcd for
these counts every `--etcd-count-metric-poll-period`, which defaults to one
minute ([kube-apiserver reference][apiserver-ref]), so the metric lags the
store. The script waits until the three counts agree before it prints them.

```bash
compare_counts
kubectl get --raw /metrics | grep -c '^apiserver_storage_objects'
kubectl get --raw /metrics | grep '^apiserver_storage_size_bytes' | sed 's/storage_cluster_id="[^"]*"/storage_cluster_id="<id>"/'
kubectl get --raw /metrics | grep '^apiserver_resource_size_estimate_bytes' | sort -t' ' -k2 -g -r | head -n 3
ectl endpoint status -w json | jq -c '.[0].Status | {version, dbSize, dbSizeInUse, revision: .header.revision}'
```

<!-- gate: output -->
```text
$ compare_counts
configmaps: etcd keys 15, apiserver_resource_objects 15
secrets: etcd keys 3, apiserver_resource_objects 3
serviceaccounts: etcd keys 51, apiserver_resource_objects 51
$ kubectl get --raw /metrics | grep -c '^apiserver_storage_objects'
0
$ kubectl get --raw /metrics | grep '^apiserver_storage_size_bytes' | sed 's/storage_cluster_id="[^"]*"/storage_cluster_id="<id>"/'
apiserver_storage_size_bytes{storage_cluster_id="<id>"} 1.462272e+06
$ kubectl get --raw /metrics | grep '^apiserver_resource_size_estimate_bytes' | sort -t' ' -k2 -g -r | head -n 3
apiserver_resource_size_estimate_bytes{group="rbac.authorization.k8s.io",resource="clusterroles"} 64834
apiserver_resource_size_estimate_bytes{group="",resource="configmaps"} 23625
apiserver_resource_size_estimate_bytes{group="apps",resource="deployments"} 12528
$ ectl endpoint status -w json | jq -c '.[0].Status | {version, dbSize, dbSizeInUse, revision: .header.revision}'
{"version":"3.7.0","dbSize":1462272,"dbSizeInUse":696320,"revision":626}
```

The three types agree: 15 ConfigMaps, 3 Secrets and 51 ServiceAccounts, in
etcd and in `apiserver_resource_objects`, an ALPHA metric with `group` and
`resource` labels. Use it for counts. The older `apiserver_storage_objects` is
marked STABLE, but the metrics reference lists it as deprecated since 1.34.0
("consider using apiserver_resource_objects"). A deprecated stable metric
becomes hidden after at least three releases or nine months, and hidden
metrics are no longer published ([metrics reference][metrics-ref], [system
metrics][system-metrics]). On the 1.37.0 apiserver in this lab the metric is
not published, so the grep count is 0. A dashboard or an alert that still
reads it shows nothing, with no error.

The size metrics are `apiserver_storage_size_bytes` (STABLE) and
`apiserver_resource_size_estimate_bytes` (ALPHA). The first reads 1.462272e+06,
the same figure as the etcd `dbSize` of 1462272 bytes. It is the size of the
database file on disk. The second estimates the size of what each resource
stores, and the three largest in this cluster are ClusterRoles at 64834 bytes,
ConfigMaps at 23625 bytes and Deployments at 12528 bytes.

etcd reports two sizes. `dbSize` is the file, 1462272 bytes. `dbSizeInUse`
is 696320 bytes. The file is larger than the data in use, so the difference
is space that the file holds but the data does not use. Defragmentation
returns it, and [11.08][ch1108] runs that.

### 6b. The disk under etcd, and why the lab reads it with fio

etcd's [hardware guide][etcd-hw] calls fast disks "the most critical factor"
for a stable cluster. It gives a floor of 50 sequential IOPS and a
recommendation of 500, but no fio command and no latency percentile. It links
one example article instead ([fio article][fio-article]). The test in this
section is that article's. Its `--size=22m` and `--bs=2300` are the article's
values for its own setup, not etcd's, and the article says to pick values for
yours. The bar of 10 ms comes from etcd's FAQ, which says the p99 of
`wal_fsync_duration_seconds` should be under 10 ms, and the p99 of
`backend_commit_duration_seconds` under 25 ms ([etcd FAQ][etcd-faq]). The fio
run is the article's way to estimate the first figure on a disk before etcd
uses it. etcd syncs its WAL with `fdatasync`, so the test sets
`--fdatasync=1`.

The article also says how it chose the two values, and the lab did not test
either claim. The number of `fdatasync` calls is `--size` divided by `--bs`,
and 22 MiB over 2300 bytes is the 10029 calls in step 6d. The article took
about 10,000 calls as enough for a p99 to mean something: with fewer, a few
slow calls swing it. If you change one value, change the other to keep
size over bs near 10^4. It took 2300 from the size of the WAL writes it saw
with `strace` on its own etcd (2200 to 2400 bytes), and it says to look at
yours.

The disk check is its own script, [labs/19-06-fio.sh][script-fio], and its
own one-node kind cluster, `p19-06-fio`, with kind v0.33.0 and Kubernetes
v1.37.0. Step 6b builds an image from `alpine:3.25.1`, pinned by digest, with
fio 3.43-r0 pinned by package version, and loads it into the node. The image
runs as user 65534.

<!-- gate: output -->
```text
# alpine:3.25.1, pinned by digest; the fio package is pinned by version.
FROM alpine@sha256:deacde40308b959536d03736c06b3d40e090189155a25fe244ec5c606cf9dc2e
RUN apk add --no-cache fio=3.43-r0
USER 65534:65534
fio-3.43
```

<!-- gate: output -->
```text
$ kind load docker-image "$IMAGE" --name "$CLUSTER" >/dev/null 2>&1
docker exec "$NODE" crictl images 2>/dev/null | awk 'NR==1 || /p19-06-fio/ {print $1, $2}'
IMAGE TAG
docker.io/library/p19-06-fio 3.43-r0
```

The script then makes the namespace `p19-06-fio`, labelled `restricted` for
enforce, audit and warn, with a ServiceAccount `fio` and a default-deny
NetworkPolicy. The Pods in it carry the baseline from [01.01][baseline].

### 6c. Where etcd sits, and what etcd measures here

The lab cannot read etcd's own histograms. The clusters run etcd with
`--unsafe-no-fsync=true`, and with that flag etcd's WAL sync returns before it
calls `fdatasync` or times anything. The flag also turns off the sync of the
backend database ([etcd source][etcd-nosync]), so
`etcd_disk_backend_commit_duration_seconds` does not measure the disk here
either. The disk check therefore uses fio, not the metrics. The counters show
the effect on the WAL histogram: 2 observations in
`etcd_disk_wal_fsync_duration_seconds` against 123 commits in the other. The
lab did not trace where the 2 came from. In etcd v3.7.0, the lab's version,
`wal.go` also observes the WAL histogram after the directory fsync that runs
when it creates a WAL and when it cuts a new segment, and those two calls are
not behind the flag ([etcd source][etcd-wal]). They are probably the 2, but
the lab did not confirm it.

etcd's data and the kubelet's directory also share one filesystem, so a
default `emptyDir` lands on the same device as etcd's data ([Kubernetes
volumes][k8s-volumes]):

<!-- gate: output -->
```text
$ docker exec "$NODE" df -T /var/lib/etcd /var/lib/kubelet | awk '{print $1, $2, $7}'
Filesystem Type Mounted
/dev/root ext4 /var
/dev/root ext4 /var
```

<!-- gate: output -->
```text
$ docker exec "$NODE" grep -n 'unsafe-no-fsync' /etc/kubernetes/manifests/etcd.yaml
docker exec "$NODE" curl -s http://127.0.0.1:2381/metrics | grep -E '^etcd_disk_(wal_fsync|backend_commit)_duration_seconds_count'
34:    - --unsafe-no-fsync=true
etcd_disk_backend_commit_duration_seconds_count 123
etcd_disk_wal_fsync_duration_seconds_count 2
```

Every disk number in steps 6d and 6e is one GitHub-hosted runner's disk, from
one run. The recording's header says the numbers say nothing about another
machine. The recording does not name the disk type, so this chapter does not
call it an SSD, although GitHub's [runner specs][gh-runner] list SSD storage
for the standard runner.

### 6d. The etcd test on a disk-backed emptyDir

The Pod `fio-disk` has its own ServiceAccount and no token, runs as 65534
with a read-only root filesystem and all capabilities dropped, and mounts two
`emptyDir` volumes: `/tmp`, for fio's report, and `/data`, the volume under
test. This is the volume part of the manifest:

<!-- gate: output -->
```text
  volumes:
    - name: tmp
      emptyDir: {}
    - name: data
      emptyDir: {}   # the volume under test
```

The mount table shows what `/data` is:

<!-- gate: output -->
```text
$ kubectl -n "$NS" exec fio-disk -- grep ' /data ' /proc/self/mounts | awk '{print $1, $2, $3}'
/dev/root /data ext4
```

Run the article's test with `--fdatasync=1`, three times:

```bash
fio --rw=write --ioengine=sync --fdatasync=1 --directory=/data --size=22m --bs=2300 --name=run1
```

Run 1 reads, under `sync percentiles` in its report, a p99 of 515 us
(`99.00th`):

<!-- gate: output -->
```text
  fsync/fdatasync/sync_file_range/syncfs:
    sync (usec): min=60, max=5142, avg=196.24, stdev=163.71
    sync percentiles (usec):
     |  1.00th=[   65],  5.00th=[   69], 10.00th=[   71], 20.00th=[   74],
     | 30.00th=[   78], 40.00th=[   94], 50.00th=[  243], 60.00th=[  251],
     | 70.00th=[  260], 80.00th=[  273], 90.00th=[  297], 95.00th=[  338],
     | 99.00th=[  515], 99.50th=[  668], 99.90th=[ 2343], 99.95th=[ 2638],
     | 99.99th=[ 4948]
```

The script's `summary` helper reads each report. The three runs:

<!-- gate: output -->
```text
run1: 10029 fdatasync calls, p50 243 us, p99 515 us, p99.9 2343 us, max 5142 us
run2: 10029 fdatasync calls, p50 202 us, p99 383 us, p99.9 2180 us, max 3284 us
run3: 10029 fdatasync calls, p50 202 us, p99 408 us, p99.9 2442 us, max 4241 us
```

Three runs on one runner are a sample, not a rating. The p99 sat between 383
and 515 us, about 19 to 26 times under etcd's 10 ms, and the largest single
call in any run took 5.1 ms. This runner's disk passes with room to spare.
Had a few calls gone over 10 ms, a handful out of 10029 would not move the
p99, which is why the test reads the p99 and not the max. The average of run
1 is 196 us per `fdatasync`, so one writer that waits for each sync does
about 5100 of them a second. That is an estimate from the average, not an
fio IOPS figure, and the hardware guide's 500 is the recommendation it can be
compared with. A real etcd also shares its disk with its other writes, while
the test runs alone, so run the test on the disk etcd will use. The chapter
has no run of a disk that fails the test, because the lab does not fake a
slow one.

### 6e. The same test on a memory-backed emptyDir

The second Pod, `fio-mem`, differs from the first in its name and one line.
This is the `diff` of the two manifests:

<!-- gate: output -->
```text
4c4
<   name: fio-disk
---
>   name: fio-mem
35c35
<       emptyDir: {}   # the volume under test
---
>       emptyDir: {medium: Memory, sizeLimit: 64Mi}
```

The mount table now shows `tmpfs /data tmpfs`:

<!-- gate: output -->
```text
$ kubectl -n "$NS" exec fio-mem -- grep ' /data ' /proc/self/mounts | awk '{print $1, $2, $3}'
tmpfs /data tmpfs
```

On tmpfs the same test does no disk work, so its p99 of 1 to 2 us is a
ceiling for the test, not a disk. Files in a memory-backed volume count
against the memory limit of the container that wrote them
([emptyDir][k8s-emptydir]). The lab set `sizeLimit: 64Mi`, and each run
empties `/data` before it starts: three 22 MiB files would be 66 MiB, more
than the volume holds, and a run that hits the limit stops early with fewer
than 10029 syncs. The script also stops if fio exits with an error. All three
runs made 10029 calls:

<!-- gate: output -->
```text
run1: 10029 fdatasync calls, p50 1 us, p99 2 us, p99.9 4 us, max 18 us
run2: 10029 fdatasync calls, p50 1 us, p99 1 us, p99.9 2 us, max 17 us
run3: 10029 fdatasync calls, p50 1 us, p99 2 us, p99.9 4 us, max 28 us
# ...
check: the slowest tmpfs p99 (2 us) is below the fastest disk p99 (383 us): yes
```

The check line is the lab's own. The slowest tmpfs run is faster than the
fastest disk run, so the test does tell the two media apart.

### 6f. Deliberate failure: a test with no fdatasync

Without `--fdatasync=1`, fio never syncs ([fio HOWTO][fio-howto]), so the run
reports a write rate and no sync latency. The lab's deliberate run:

<!-- gate: output -->
```text
# Deliberate. Buffered writes with no sync: the test looks fast and says nothing about etcd.
$ fio --rw=write --ioengine=sync --directory=/data --size=22m --bs=2300 --name=nosync
nosync: no fdatasync samples; write IOPS 294971
nosync: no p99: the test did not sync
```

The 294971 IOPS measured buffered writes in the page cache, not the disk,
because the test does not set `direct` either. A reader who takes that number
as the disk's speed has tested memory. Read the p99 of the sync percentiles
from a run with the flag.

### 7. A snapshot

Take the snapshot from the live member with `etcdctl snapshot save`. That
command writes an integrity hash into the file, and `etcdutl snapshot restore`
checks the hash before it restores anything. A plain copy of `member/snap/db`
has no hash. It restores only with `--skip-hash-check`, and you should reach
for that flag only when you know why the hash is missing ([etcd
recovery][etcd-recovery]). The file lands in `/var/backups/etcd` on the node.

```bash
docker exec "$NODE" mkdir -p /var/backups/etcd
ectl snapshot save /var/backups/etcd/snap-1.db 2>&1 | tail -n 2
```

<!-- gate: output -->
```text
Snapshot saved at /var/backups/etcd/snap-1.db
Server version 3.7.0
```

Read the file back with `etcdutl snapshot status`. It prints the hash, the
revision the snapshot holds and the number of keys. Write these down with the
file. They are how you tell later whether a restore brought back the state you
meant to keep.

```bash
docker exec "$NODE" etcdutl snapshot status /var/backups/etcd/snap-1.db -w table
```

<!-- gate: output -->
```text
┌──────────┬──────────┬────────────┬────────────┬─────────┐
│   HASH   │ REVISION │ TOTAL KEYS │ TOTAL SIZE │ VERSION │
├──────────┼──────────┼────────────┼────────────┼─────────┤
│ 5b063112 │      626 │        378 │     1.5 MB │   3.7.0 │
└──────────┴──────────┴────────────┴────────────┴─────────┘
```

In this run the snapshot is at revision 626, holds 378 keys and has the hash
5b063112. Your numbers will differ. The shape does not: one hash, one
revision, one key count, and the etcd version that wrote the file. The
revision is the same 626 that step 6 read from the live member.

### 8. Change state, then restore

Now change the cluster after the snapshot. Create a ConfigMap and scale the
`web` Deployment from one replica to three. The restore should remove both.

```bash
kubectl create configmap after-snapshot -n p19-06-app --from-literal=made=after-the-snapshot
```

<!-- gate: output -->
```text
configmap/after-snapshot created
```

```bash
kubectl scale deploy/web -n p19-06-app --replicas=3
```

<!-- gate: output -->
```text
deployment.apps/web scaled
```

```bash
kubectl -n p19-06-app rollout status deploy/web --timeout=240s
```

<!-- gate: output -->
```text
Waiting for deployment "web" rollout to finish: 1 of 3 updated replicas are available...
Waiting for deployment "web" rollout to finish: 2 of 3 updated replicas are available...
deployment "web" successfully rolled out
```

```bash
kubectl get cm,deploy -n p19-06-app
```

<!-- gate: output -->
```text
NAME                         DATA   AGE
configmap/after-snapshot     1      0s
configmap/kube-root-ca.crt   1      67s
configmap/settings           1      67s

NAME                  READY   UP-TO-DATE   AVAILABLE   AGE
deployment.apps/web   3/3     3            3           67s
```

Count the Pod sandboxes the runtime holds for the app namespace, and read the
restart count of the scheduler and the controller manager. Both are the
baseline for the reaction in 8b.

```bash
docker exec "$NODE" crictl pods --namespace p19-06-app -q | wc -l
```

<!-- gate: output -->
```text
3
```

```bash
kubectl -n kube-system get pods -l 'component in (kube-controller-manager,kube-scheduler)' -o custom-columns=NAME:.metadata.name,RESTARTS:.status.containerStatuses[0].restartCount
```

<!-- gate: output -->
```text
NAME                                                RESTARTS
kube-controller-manager-p19-06-etcd-control-plane   0
kube-scheduler-p19-06-etcd-control-plane            0
```

Now stop the control-plane pieces that touch etcd. On a kubeadm node these
are static Pods, and the kubelet runs a static Pod only while its manifest
sits in `/etc/kubernetes/manifests`. Move the manifests of `kube-apiserver`
and `etcd` into a directory the kubelet does not read, and leave the other
manifests where they are. Stopping the API server first matters: the
Kubernetes procedure says to stop every API server before the restore, so that
nothing writes to the store while it is replaced.

```bash
docker exec "$NODE" mkdir -p /etc/kubernetes/manifests-off
docker exec "$NODE" sh -c 'mv /etc/kubernetes/manifests/kube-apiserver.yaml /etc/kubernetes/manifests/etcd.yaml /etc/kubernetes/manifests-off/'
```

Wait until the runtime shows no `etcd` or `kube-apiserver` container.
`wait_for` runs the check every 5 seconds, up to the number of times you give
it, and this run allows 24.

```bash
wait_for '[ "$(docker exec "$NODE" crictl ps -q --name "^(etcd|kube-apiserver)$" | wc -l)" = 0 ]' 24
docker exec "$NODE" crictl ps -q --name '^(etcd|kube-apiserver)$' | wc -l
```

<!-- gate: output -->
```text
0
```

The restored member has to carry the same name and peer URL as the member
that starts from the restored data. Read both from the manifest you just
moved, not from memory, and restore into a new directory,
`/var/lib/etcd-restored`. Leave the old directory alone. `$SNAP` is the step 7
file, `/var/backups/etcd/snap-1.db`. Two flags matter here:

- `--bump-revision 1000000000` adds that number to the snapshot's revision.
  A restore can send the revision backwards, and etcd recommends this flag
  for Kubernetes for that reason. The etcd recovery page uses 1000000000 as
  its example, enough for a snapshot a week old at under 1500 writes per
  second.
- `--mark-compacted` terminates all watches and invalidates the informer
  caches, so clients stop trusting what they held before the restore.

```bash
NAME=$(docker exec "$NODE" sed -n 's/^ *- --name=//p' /etc/kubernetes/manifests-off/etcd.yaml)
PEER=$(docker exec "$NODE" sed -n 's/^ *- --initial-advertise-peer-urls=//p' /etc/kubernetes/manifests-off/etcd.yaml)
docker exec "$NODE" etcdutl snapshot restore "$SNAP" --name "$NAME" --initial-cluster "$NAME=$PEER" --initial-advertise-peer-urls "$PEER" --data-dir /var/lib/etcd-restored --bump-revision 1000000000 --mark-compacted >/dev/null 2>&1 && echo "snapshot restored into /var/lib/etcd-restored" || echo "restore failed"
```

<!-- gate: output -->
```text
snapshot restored into /var/lib/etcd-restored
```

```bash
docker exec "$NODE" ls /var/lib/etcd-restored/member
```

<!-- gate: output -->
```text
snap
wal
```

Point the etcd manifest at the new directory. Change the `etcd-data` hostPath
and nothing else. The grep below shows the field that changed, with the line
above and below it. The manifest is a node file, so the chapter shows it only
as captured output.

```bash
docker exec "$NODE" sed -i 's#^\( *path: \)/var/lib/etcd$#\1/var/lib/etcd-restored#' /etc/kubernetes/manifests-off/etcd.yaml
docker exec "$NODE" grep -B2 -A1 'name: etcd-data' /etc/kubernetes/manifests-off/etcd.yaml
```

<!-- gate: output -->
```text
    volumeMounts:
    - mountPath: /var/lib/etcd
      name: etcd-data
    - mountPath: /etc/kubernetes/pki/etcd
--
      path: /var/lib/etcd-restored
      type: DirectoryOrCreate
    name: etcd-data
status: {}
```

The `volumeMounts` line still says `/var/lib/etcd`. That is the path inside the
container, and it stays. Only the host side moved to the restored directory.

Move both manifests back. Then wait for the API server's readiness endpoint
and remove the empty directory.

```bash
docker exec "$NODE" sh -c 'mv /etc/kubernetes/manifests-off/*.yaml /etc/kubernetes/manifests/'
wait_for api_ready 60 && echo "apiserver ready again"
docker exec "$NODE" rmdir /etc/kubernetes/manifests-off
```

<!-- gate: output -->
```text
apiserver ready again
```

Check the result. The state from step 8 is gone, and the state from step 7 is
back. The revision is above the bump.

```bash
kubectl get cm,deploy -n p19-06-app
```

<!-- gate: output -->
```text
NAME                         DATA   AGE
configmap/kube-root-ca.crt   1      104s
configmap/settings           1      104s

NAME                  READY   UP-TO-DATE   AVAILABLE   AGE
deployment.apps/web   1/1     1            1           104s
```

```bash
kubectl get cm after-snapshot -n p19-06-app
```

<!-- gate: output -->
```text
Error from server (NotFound): configmaps "after-snapshot" not found
```

```bash
ectl endpoint status -w json | jq '.[0].Status.header.revision > 1000000000'
```

<!-- gate: output -->
```text
true
```

The ConfigMap made after the snapshot is gone. The Deployment is back at one
replica. The revision is above 1000000000.

The Kubernetes page on restoring etcd gives the order this follows: stop all
API server instances, restore the etcd members, restart the API servers, and
restart kube-scheduler, kube-controller-manager and the kubelet, so that none
of them keeps working from data the restore replaced ([restoring an etcd
cluster][k8s-etcd]). The lab runs that order on one control-plane node. It
restarts none of the last three by hand. Step 8b shows what each did on its
own.

> **Where the restore runs.** A kind node is built by kubeadm, so it has the
> same static Pod manifests in `/etc/kubernetes/manifests` and the same etcd
> certificates in `/etc/kubernetes/pki/etcd` as a kubeadm node. The restore
> above is therefore a run, not a narration, and it runs on kind. The
> chapters that point here for the run are [08.02][ch0802] and [11.08][ch1108].
> `etcdctl` and `etcdutl` are not on the kind node image's PATH ([08.02][ch0802]
> checked this), so the lab copies the pinned binaries into the node with `docker cp` in
> step 2. On a managed service (EKS, GKE, AKS) none of this is available, because
> etcd is the provider's.

### 8b. How the controllers and the kubelet react

Nobody restarted the scheduler or the controller manager by hand. During a
restore, critical components lose their leader lock and restart, as the
[Kubernetes restore page][k8s-etcd] describes. The restart count moves from 0
to 1. The kubelet's work shows in the runtime, so the script waits until the
count of Pod sandboxes settles before it reads anything.

```bash
kubectl -n kube-system get pods -l 'component in (kube-controller-manager,kube-scheduler)' -o custom-columns=NAME:.metadata.name,RESTARTS:.status.containerStatuses[0].restartCount
```

<!-- gate: output -->
```text
NAME                                                RESTARTS
kube-controller-manager-p19-06-etcd-control-plane   1
kube-scheduler-p19-06-etcd-control-plane            1
```

The runtime holds one Pod sandbox for the app namespace now, down from three
before the restore. The two extra Pods came from the scale in step 8. Their
objects are not in the restored keyspace, and the kubelet removed them as
orphans. The `web` Pod that remains is the one the restored keyspace still
holds, and it kept running.

```bash
docker exec "$NODE" crictl pods --namespace p19-06-app -q | wc -l
```

<!-- gate: output -->
```text
1
```

```bash
kubectl -n p19-06-app get pods
```

<!-- gate: output -->
```text
NAME                   READY   STATUS    RESTARTS   AGE
web-86d7c49465-k7sl9   1/1     Running   0          2m39s
```

### 8c. Tell kubeadm where the data now lives

The manifest points at the restored directory, but the `kubeadm-config`
ConfigMap still says the old one. Check it.

```bash
kubectl -n kube-system get cm kubeadm-config -o jsonpath='{.data.ClusterConfiguration}' | grep dataDir
```

<!-- gate: output -->
```text
    dataDir: /var/lib/etcd
```

That matters for the next upgrade. If the ConfigMap still names the old
directory, the next `kubeadm upgrade` writes a manifest for that directory.
The Kubernetes restore page names this field too ([restoring an etcd
cluster][k8s-etcd]). Change it now, so the trap is gone before anyone
upgrades.

```bash
kubectl -n kube-system get cm kubeadm-config -o yaml | sed 's#dataDir: /var/lib/etcd$#dataDir: /var/lib/etcd-restored#' | kubectl replace -f -
```

<!-- gate: output -->
```text
configmap/kubeadm-config replaced
```

```bash
kubectl -n kube-system get cm kubeadm-config -o jsonpath='{.data.ClusterConfiguration}' | grep dataDir
```

<!-- gate: output -->
```text
    dataDir: /var/lib/etcd-restored
```

```bash
kubectl create configmap before-backup -n p19-06-app --from-literal=made=after-the-restore
```

<!-- gate: output -->
```text
configmap/before-backup created
```

The `before-backup` ConfigMap is a write into the restored keyspace. It shows
the cluster accepts new state after the restore.

The upgrade path itself is covered in [19.07][ch1907].

**What a restore cannot undo.** A restore returns the keyspace to the moment
of the snapshot. It does not return the world around that keyspace. The lab
has no cloud, so it did not run this part, but it follows from what etcd
holds. Cloud objects made after the snapshot, such as load balancers, disks
and DNS records, still exist, and the restored keyspace no longer records
them. A Secret that was rotated after the snapshot comes back in its old
form, so the value in use now may no longer match the one in the restored
data. Application data in volumes and in databases is outside etcd entirely.
Back that up with Velero, which [08.02][ch0802] covers.

### 9. The recovery kit

The snapshot is not enough to rebuild a cluster. A rebuild also needs the
trust material that the snapshot does not hold, the encryption key, and the
settings that describe the cluster. This step gathers those into one
directory on the host, `$KIT`. That single directory is a lab shortcut. The
kit proper is the CA and service account files, the encryption configuration,
`admin.conf` and the kubeadm settings. `age.key` and `backup.env` are
restore-time secrets that you hold apart from the kit, and the lab only puts
them in the same directory because everything runs on one machine. Both are
already there when the step starts, because the script made them first.
`age.key` is a key pair made with `age-keygen`, and the private half stays
on the host and never goes to the node. `backup.env` holds the age public
key, the bucket name, the retention (3), and a random access key and secret
for the object store that step 10 starts. Both are made for the lab, and none
of it is a real credential.

Copy the certificate authorities and the service account pair from the
control-plane node. Copy the admin kubeconfig, the encryption config, the
kubeadm settings and the kind config beside them.

```bash
for f in ca.crt ca.key sa.key sa.pub front-proxy-ca.crt front-proxy-ca.key etcd/ca.crt etcd/ca.key; do docker cp "$NODE:/etc/kubernetes/pki/$f" "$KIT/pki/$f"; done
docker cp "$NODE:/etc/kubernetes/admin.conf" "$KIT/admin.conf"
cp "$ENC_DIR/encryption-config.yaml" "$KIT/enc/encryption-config.yaml"
kubectl -n kube-system get cm kubeadm-config -o jsonpath='{.data.ClusterConfiguration}' > "$KIT/kubeadm-ClusterConfiguration.yaml"
cp kind.yaml "$KIT/kind-config.yaml"
```

Then remove group and other access, and list what the kit holds with its modes.

```bash
chmod -R go-rwx "$KIT"
(cd "$KIT" && find . -type f | sort | xargs stat -c '%a %n')
```

<!-- gate: output -->
```text
600 ./admin.conf
600 ./age.key
600 ./backup.env
600 ./enc/encryption-config.yaml
600 ./kind-config.yaml
600 ./kubeadm-ClusterConfiguration.yaml
600 ./pki/ca.crt
600 ./pki/ca.key
600 ./pki/etcd/ca.crt
600 ./pki/etcd/ca.key
600 ./pki/front-proxy-ca.crt
600 ./pki/front-proxy-ca.key
600 ./pki/sa.key
600 ./pki/sa.pub
```

The listing holds the two files the script made, `age.key` and `backup.env`,
beside the copies. Everything is mode 600. On a real host `age.key` and
`backup.env` would not be in this listing.

Not every file is equally hard to replace. The table says what happens if you
lose one. "No" means no copy of it can be made from the others, so losing it
loses either the cluster's identity, its Secrets or its backups.

| File | Can it be regenerated? | Who may hold it |
|---|---|---|
| `pki/ca.crt`, `pki/ca.key` | No. A new cluster CA is a new root of trust, and every certificate and kubeconfig made under the old one stops being trusted. | Cluster operators only. `ca.key` signs any certificate the cluster trusts. |
| `pki/sa.key`, `pki/sa.pub` | No. A new pair does not verify tokens signed with the old key. | Cluster operators only. |
| `pki/front-proxy-ca.crt`, `pki/front-proxy-ca.key` | kubeadm would make a new one, but the lab did not try a rebuild without it. The HA guide copies it to new control-plane nodes. | Cluster operators only. |
| `pki/etcd/ca.crt`, `pki/etcd/ca.key` | As for the front-proxy CA: not tried. The HA guide copies it too. | The people who run etcd. |
| `enc/encryption-config.yaml` | No. It holds the key that encrypts Secrets in the snapshot, and a new key cannot read old ciphertext (step 13). | Whoever restores Secrets. Never the backup bucket. |
| `age.key` | No. It is the key that opens the encrypted snapshots. Lose it and the backups cannot be read. | The person who restores. Not the cluster, and not the bucket. |
| `backup.env` | Yes. Issue a new key in the store and revoke the old one. | The operator of the backup job. Mode 600 only. |
| `admin.conf` | Yes. kubeadm writes a new one. The kit's copy still works after a rebuild, because the CA is the same (step 11). It also embeds the API server address: it worked here because the node name did not change, and on a real host you edit `server:` if the address or DNS name changed. It is a cluster-admin credential. | Cluster admins, on an encrypted disk. |
| `kubeadm-ClusterConfiguration.yaml` | It can be written again, but a copy is what tells you how the cluster was built. It holds settings, not keys. | Anyone on the platform team. |
| `kind-config.yaml` | Yes. The script writes it. It drives the lab's rebuild. | Anyone who builds the lab cluster. |

The lab's rebuild is driven by `kind-config.yaml`, which carries the
kubeadm settings. The ClusterConfiguration file is kept in the kit for a
kubeadm host, and the lab does not feed it to kubeadm.

The rebuild does not need the leaf certificates or the kubeconfigs for the
components. kubeadm uses a certificate and key pair that already exists and
skips generating it, and it generates the ones that are missing. With the CA
and service account files in place, `kubeadm init` regenerates the rest: the
apiserver certificate, the apiserver-kubelet-client certificate, the
front-proxy-client certificate, the etcd server, peer and healthcheck
certificates, and the kubelet, controller manager and scheduler kubeconfigs
([kubeadm implementation details][kubeadm-impl]). The kubeadm certificate guide
describes the same CA reuse ([kubeadm certificate management][kubeadm-certs]).
The lab checked one of them: step 11 shows the rebuilt apiserver certificate
is not the old one.

The pki directory on the node has more files than the kit. The extra ones are
what kubeadm generated, and the kit holds only the files that must survive.

```bash
docker exec "$NODE" ls /etc/kubernetes/pki /etc/kubernetes/pki/etcd
docker exec "$NODE" ls /etc/kubernetes
```

<!-- gate: output -->
```text
/etc/kubernetes/pki:
apiserver-etcd-client.crt
apiserver-etcd-client.key
apiserver-kubelet-client.crt
apiserver-kubelet-client.key
apiserver.crt
apiserver.key
ca.crt
ca.key
etcd
front-proxy-ca.crt
front-proxy-ca.key
front-proxy-client.crt
front-proxy-client.key
sa.key
sa.pub

/etc/kubernetes/pki/etcd:
ca.crt
ca.key
healthcheck-client.crt
healthcheck-client.key
peer.crt
peer.key
server.crt
server.key
```

<!-- gate: output -->
```text
admin.conf
controller-manager.conf
enc
kubelet.conf
manifests
pki
policies
scheduler.conf
super-admin.conf
```

Keep the kit apart from the snapshots. A snapshot holds every Secret in the
cluster, and the kit holds the keys that open it. Store the two in different
places, so that one copy stolen does not give the other.

### 10. An object store outside the cluster

A backup has to live somewhere the cluster it backs up cannot quietly
rewrite. The store here is a separate container on the kind network. The
node writes to it with the key in `backup.env`, and nothing else in the lab
does.

The first choice is how the backup runs. The obvious shape is a CronJob, and
it fails this chapter's baseline. A CronJob that takes the snapshot has to
read the etcd client certificates from the control-plane node. That means a
`hostPath` volume and a root process to read the files. The Baseline Pod
Security level forbids `hostPath` volumes, and `restricted` inherits that
rule ([Pod Security Standards][pss]). So the Job could only be admitted in an
exempt namespace, which here is `kube-system`: this cluster's admission config
exempts it ([the kind config][psa]). The Job would then pass admission with no
registry entry and no review, and the exemption would hide the problem.

A systemd timer on the node needs none of that. The unit is a process on the
node that already holds the certificates. It needs no Pod, no `hostPath` and
no exception, and it runs as root on a node where root can already read those
files. The timer is the choice in this section. The CronJob variant is cited
under "Cited, not run".

The store is Garage v2.6.0, the newest stable release on 2026-12-12
([Garage releases][garage-rel]). MinIO is not used. Its community repository
was archived on 2026-04-25, and [08.02][ch0802] says the guide does not install
it. The image is pinned by digest, with the tag in a comment:

```bash
# dxflrs/garage:v2.6.0
docker pull -q dxflrs/garage:v2.6.0@sha256:4b5a318fc9fe2fbec5d3af590eeafe05d83492e6411266fa0b9e215c20264013
docker pull -q busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662
```

<!-- gate: output -->
```text
docker.io/dxflrs/garage:v2.6.0@sha256:4b5a318fc9fe2fbec5d3af590eeafe05d83492e6411266fa0b9e215c20264013
# ...
docker.io/library/busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662
```

The busybox image is for the placeholder container in step 11. The lab starts
Garage with `--single-node` and `--default-bucket`. Both exist from v2.3.0,
and the bucket and its key come from the `GARAGE_DEFAULT_*` environment
variables ([quick start][qs]). The script sets them from `backup.env`. Read
the flags against the baseline in [01.01][baseline]. A container outside
Kubernetes gets the same limits in Docker's terms:

- `--user 65532:65532` is the non-root UID and GID, as `runAsUser` and
  `runAsGroup` are in a Pod.
- `--read-only` is `readOnlyRootFilesystem: true`.
- `--tmpfs /tmp` is the writable path that an `emptyDir` gives a Pod.
- `--cap-drop ALL` is `capabilities.drop: ["ALL"]`.
- `--security-opt no-new-privileges` is `allowPrivilegeEscalation: false`.
- `--memory 256m` and `--pids-limit 128` bound what the container can use.

The container joins the kind network and publishes no port to the host. The
node reaches it by name on that network. The config file, `garage.toml`, is
mounted read-only and its keys are described in the [quick start][qs]. Garage
keeps its metadata and data under `/tmp`, which is the tmpfs, so the store is
gone when the container stops. That is right for a lab and wrong for a backup
you rely on.

```toml
metadata_dir = "/tmp/meta"
data_dir = "/tmp/data"
db_engine = "sqlite"
replication_factor = 1
rpc_bind_addr = "0.0.0.0:3901"
rpc_public_addr = "127.0.0.1:3901"
rpc_secret = "<64 hex characters, random for each run>"
[s3_api]
s3_region = "garage"
api_bind_addr = "0.0.0.0:3900"
```

Start the store:

```bash
docker run -d --name p19-06-garage --network kind --user 65532:65532 --read-only \
  --tmpfs /tmp:rw,size=256m,uid=65532,gid=65532 --cap-drop ALL --security-opt no-new-privileges \
  --memory 256m --pids-limit 128 -v "$PWD/garage.toml:/etc/garage.toml:ro" \
  -e GARAGE_DEFAULT_ACCESS_KEY -e GARAGE_DEFAULT_SECRET_KEY -e GARAGE_DEFAULT_BUCKET \
  dxflrs/garage:v2.6.0@sha256:4b5a318fc9fe2fbec5d3af590eeafe05d83492e6411266fa0b9e215c20264013 \
  /garage server --single-node --default-bucket >/dev/null && echo started
```

<!-- gate: output -->
```text
started
```

`s3` is the helper from the start of this section. It runs rclone in the node
against the `garage:` remote, which `backup.env` configures. Garage documents
rclone as a supported client, with `provider = Other`, a region, an endpoint
and path-style addressing ([Garage CLI guide][cli]).

```bash
wait_for 's3 lsf garage:etcd-backups/' 24 && echo "the node reaches the store by name"
s3 lsf garage:etcd-backups/ | wc -l
```

<!-- gate: output -->
```text
the node reaches the store by name
# ...
0
```

The bucket is empty before the first run. The next step starts the backup.

### 10b. A timer on the node

Three files run on the control-plane node: a script, a service unit and a
timer. The script takes the snapshot, checks it, encrypts it, uploads it and
prunes the store. Each step is one line of it:

1. `etcdctl snapshot save` writes a snapshot from the live member into
   `/var/backups/etcd`, with the node's own etcd client certificate.
2. `etcdutl snapshot status` reads that file as the integrity check. A
   snapshot taken with `snapshot save` carries a hash, and restore checks it
   ([etcd recovery][etcd-recovery]).
3. `age -r "$AGE_RECIPIENT"` encrypts the snapshot. The node holds only the
   public key. The private key never reaches the node, so the node can write
   backups it cannot read back ([age README][age]).
4. `rclone copyto` uploads the encrypted object to the bucket.
5. The plain snapshot and the encrypted copy on the node are deleted, so no
   copy of the data stays there. The `trap` line deletes both on any exit, so
   a failed `age` or `rclone` call does not leave one behind. The plain
   snapshot from step 7 is a separate file and stays on the node.
6. The script keeps the newest `$KEEP` objects (3) in the bucket and deletes
   older ones. A failing `rclone lsf` is not fatal here, because the pipe has
   no `pipefail` in `sh`: the upload has already succeeded, and the store
   keeps more than `$KEEP` objects until a later run prunes them.

The lab's script prunes with the same key that uploads. That is a lab
shortcut. With an add-only key, as the threat table recommends, pruning moves
to the store's own expiry or to a separate credential.

```bash
#!/bin/sh
# Take a snapshot, check it, encrypt it to the public key, upload it, keep the newest $KEEP.
set -eu
NAME=etcd-$(date -u +%Y%m%dT%H%M%SZ).db
SNAP=/var/backups/etcd/$NAME
trap 'rm -f "$SNAP" "$SNAP.age"' EXIT
etcdctl --endpoints=https://127.0.0.1:2379 --cacert=/etc/kubernetes/pki/etcd/ca.crt \
  --cert=/etc/kubernetes/pki/etcd/server.crt --key=/etc/kubernetes/pki/etcd/server.key snapshot save "$SNAP" >/dev/null
etcdutl snapshot status "$SNAP" >/dev/null
age -r "$AGE_RECIPIENT" -o "$SNAP.age" "$SNAP"
rm -f "$SNAP"
rclone copyto "$SNAP.age" "garage:$BUCKET/etcd/$NAME.age"
rm -f "$SNAP.age"
rclone lsf "garage:$BUCKET/etcd/" | sort | head -n -"$KEEP" | while read -r old; do rclone deletefile "garage:$BUCKET/etcd/$old"; done
echo "etcd-backup: uploaded $NAME.age"
```

The script, the units, the environment file and the `age` binary reach the node
with `docker cp`. The environment file is then made root-only and the script
executable:

```bash
docker cp "$BIN/age" "$NODE:/usr/local/bin/age"
docker exec "$NODE" mkdir -p /etc/etcd-backup
docker cp "$KIT/backup.env" "$NODE:/etc/etcd-backup/env"
docker cp etcd-backup.sh "$NODE:/usr/local/sbin/etcd-backup.sh"
docker cp etcd-backup.service "$NODE:/etc/systemd/system/etcd-backup.service"
docker cp etcd-backup.timer "$NODE:/etc/systemd/system/etcd-backup.timer"
docker exec "$NODE" sh -c 'chmod 0600 /etc/etcd-backup/env && chmod 0755 /usr/local/sbin/etcd-backup.sh && chown root:root /etc/etcd-backup/env'
```

The unit reads `AGE_RECIPIENT`, `BUCKET`, `KEEP` and the rclone settings from
an environment file, `/etc/etcd-backup/env`, which is a copy of `backup.env`.
The unit runs as root, the default for a system unit, and limits what root may
do. `NoNewPrivileges=true` stops the service and its children from gaining
privileges, for example through a setuid binary. `PrivateTmp=true` gives it a
`/tmp` of its own. `ProtectSystem=strict` makes the whole file system
read-only for the service, and `ReadWritePaths` names the one directory it may
write to.

```ini
[Unit]
Description=Encrypted etcd snapshot to the object store
[Service]
Type=oneshot
EnvironmentFile=/etc/etcd-backup/env
ExecStart=/usr/local/sbin/etcd-backup.sh
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=strict
ReadWritePaths=/var/backups/etcd
```

The lab fires the timer 15 seconds after the service goes inactive, so four
runs fit in one wait. `OnUnitInactiveSec=` counts from when the service last
became inactive ([systemd.timer][systemd-timer]).

```ini
[Unit]
Description=Run the etcd backup
[Timer]
OnActiveSec=5s
OnUnitInactiveSec=15s
AccuracySec=1s
[Install]
WantedBy=timers.target
```

Production uses a calendar schedule instead. With `Persistent=true`, a run
that was missed while the machine was down happens at the next start. The
production timer was not run:

```ini
# Fragment: the [Timer] section for production. Not run in the lab.
[Timer]
OnCalendar=hourly
Persistent=true
```

The environment file is mode 600 and owned by root, and the check below proves
the mode and owner. Start the timer, wait until the journal shows four
uploads, stop the timer, and read the journal.

```bash
docker exec "$NODE" systemctl daemon-reload
docker exec "$NODE" systemctl enable --now etcd-backup.timer 2>&1 | tail -n 1
```

<!-- gate: output -->
```text
Created symlink '/etc/systemd/system/timers.target.wants/etcd-backup.timer' → '/etc/systemd/system/etcd-backup.timer'.
```

```bash
wait_for '[ "$(docker exec "$NODE" journalctl -u etcd-backup.service --no-pager | grep -c "etcd-backup: uploaded")" -ge 4 ]' 60
docker exec "$NODE" systemctl disable --now etcd-backup.timer 2>&1 | tail -n 1
docker exec "$NODE" journalctl -u etcd-backup.service --no-pager -o cat | grep -E 'uploaded|Failed|error' | sed 's/uploaded etcd-[0-9TZ]*/uploaded etcd-<time>/'
docker exec "$NODE" stat -c '%a %U %n' /etc/etcd-backup/env
```

<!-- gate: output -->
```text
Removed '/etc/systemd/system/timers.target.wants/etcd-backup.timer'.
# ...
etcd-backup: uploaded etcd-<time>.db.age
etcd-backup: uploaded etcd-<time>.db.age
etcd-backup: uploaded etcd-<time>.db.age
etcd-backup: uploaded etcd-<time>.db.age
# ...
600 root /etc/etcd-backup/env
```

Four runs uploaded, and the journal has no `Failed` or `error` line. The
store should hold three objects, because the script keeps the newest three.
The next check counts them and reads the first bytes of the newest one.

```bash
s3 lsf garage:etcd-backups/etcd/ | sed 's/etcd-[0-9]*T[0-9]*Z/etcd-<time>/' | sort | uniq -c
s3 lsf garage:etcd-backups/etcd/ | wc -l
s3 cat garage:etcd-backups/etcd/$(s3 lsf garage:etcd-backups/etcd/ | sort | tail -n 1) | head -n 1
```

<!-- gate: output -->
```text
      3 etcd-<time>.db.age
# ...
3
# ...
age-encryption.org/v1
```

Four uploads and three objects are both right. The store keeps the newest
three, so the fourth upload is the one that pushed the oldest object out. The
first line of the newest object is the age header, so the object is
encrypted.

### 10c. The restore test

A backup that has never been restored is a guess. The restore test runs on the
host, which holds the private key, and the node never sees that key. The
script fetches the newest object, decrypts it, and checks it with `etcdutl`.
`$LATEST` is the name of the newest object in the bucket.

```bash
s3 cat "garage:etcd-backups/etcd/$LATEST" | "$BIN/age" -d -i "$KIT/age.key" > restore-test.db
"$BIN/etcdutl" snapshot status restore-test.db -w table
```

<!-- gate: output -->
```text
┌──────────┬────────────┬────────────┬────────────┬─────────┐
│   HASH   │  REVISION  │ TOTAL KEYS │ TOTAL SIZE │ VERSION │
├──────────┼────────────┼────────────┼────────────┼─────────┤
│ 886a7b16 │ 1000000831 │        402 │     1.5 MB │   3.7.0 │
└──────────┴────────────┴────────────┴────────────┴─────────┘
```

The revision is 1000000831, above a billion. The source cluster was restored
in step 8 with `--bump-revision 1000000000`, and the timer's snapshots came
after that. The number is a fact of this lab's history, not a target.

The snapshot restores into a scratch directory on the host, which shows that
the file restores and is not only readable.

```bash
"$BIN/etcdutl" snapshot restore restore-test.db --data-dir "$work/restore-test" >/dev/null 2>&1 && echo "restored into a scratch directory"
```

<!-- gate: output -->
```text
restored into a scratch directory
```

Two counts show what the file holds. `grep -c` counts matching lines, not
occurrences. One line of the decrypted snapshot still holds the marker string
`lab-marker-19-06`, and three lines hold the encryption prefix
`k8s:enc:secretbox:v1:key1`. The cluster held three Secrets, and step 5b had
rewritten all of them, so the one plaintext line is a leftover of the old
`db-credentials` value, from before encryption was switched on. The file
cannot tell you whether it sits in a revision that compaction has not dropped
yet or in free space that a defragmentation has not reclaimed. Both survive a
rewrite. An earlier recording of the same script counted 0 here, so the count
depends on timing and on how the file was laid out, and 0 is not something to
count on.

```bash
grep -a -c 'lab-marker-19-06' restore-test.db
grep -a -c 'k8s:enc:secretbox:v1:key1' restore-test.db
```

<!-- gate: output -->
```text
1
# ...
3
```

Both counts come from the file itself, not from the cluster. The snapshot in
the bucket holds the current Secret values as ciphertext and can also hold
older plaintext ones, so the age encryption is not optional on top of
encryption at rest. Without the age private key the file cannot be read at
all. With it, the current Secrets still need the encryption key, and the old
plaintext needs nothing more. Defragmenting the member after the rewrite and
after a compaction would shrink that leftover. The lab did not run that, so
treat it as the thing to test, not as a result. [11.08][ch1108] runs a
defragmentation.

Production adds things this lab does not run: a key that can only add
objects, object lock or versioning on the bucket, and a restore test from a
machine other than the control plane. See "Cited, not run" for the sources and
for what Garage supports. Alert on the age of the newest object, so a stalled
timer shows up before a restore needs the object.

Managed clusters do not run this section. The provider owns the control
plane's state, and its backup is the one to check. The managed-cluster model
in [10.01][managed] covers that.

### 10d. Footprint

Before the rebuild, the lab records what the source node and the store use.
`docker stats` reports the whole node container, with the kubelet, the
runtime and the control plane, and the store container beside it.

```bash
docker stats --no-stream --format '{{.Name}} {{.MemUsage}}' "$NODE" p19-06-garage
cat /proc/pressure/memory
```

<!-- gate: output -->
```text
p19-06-etcd-control-plane 548.1MiB / 15.61GiB
p19-06-garage 16.23MiB / 256MiB
# ...
some avg10=0.00 avg60=0.00 avg300=0.00 total=90
full avg10=0.00 avg60=0.00 avg300=0.00 total=86
```

The node container uses 548.1 MiB, and the container has no limit of its own,
so `docker stats` shows the host's 15.61 GiB. The store uses 16.23 MiB of its
256 MiB limit. The pressure file is the host's, read on the runner. Every
`avg` value is 0.00, so the runner saw no memory stall in the last 5 minutes.
An earlier run on a 4-core, 7 GiB machine used 940 MiB for the node (see the Lab header).

### 11. The timed rebuild

The target is 600 s, stated before the run, for this lab-sized cluster. The
clock starts at the decision to rebuild and stops when the workload is
running in the new cluster and verified. The kit and the bucket are the only
inputs. The old cluster is deleted first, so nothing from it is left to read.

The laps are running totals, each the time elapsed since the decision. The
last lap is the one the result is taken from.

Start by deleting the old cluster. The script then starts a placeholder
container, a `busybox` pinned by digest, on the kind network. It is there so
that the new node is unlikely to get the old node's address, and the check
below shows that it did not.

```bash
kind delete cluster --name p19-06-etcd 2>&1 | head -n 1
```

<!-- gate: output -->
```text
Deleting cluster "p19-06-etcd" ...
```

```bash
docker run -d --name p19-06-hold --network kind --user 65534:65534 --read-only --cap-drop ALL --security-opt no-new-privileges --memory 16m busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662 sleep 900 >/dev/null && echo "placeholder container started"
```

<!-- gate: output -->
```text
placeholder container started

lap old cluster deleted                   1s
```

Next, create the new, empty cluster from the rebuild kind config, which also
mounts the kit's CA and service account files (see "How the rebuild reuses the
old cluster" below). The command waits for the control plane, and the script
prints the context.

```bash
kind create cluster --name p19-06-etcd --config kind.yaml --kubeconfig "$KUBECONFIG" --wait 600s 2>&1 | grep -E 'Creating cluster|Set kubectl context'
```

<!-- gate: output -->
```text
Creating cluster "p19-06-etcd" ...
Set kubectl context to "kind-p19-06-etcd"

kubectl context: kind-p19-06-etcd

lap new empty cluster is up              30s
```

The new cluster must not have the workload yet. Then the script compares the
new cluster with the old one. `fp` is the script's helper that prints a
certificate's SHA-256 fingerprint. `CA_FP`, `APISERVER_FP` and `OLD_IP` hold
the values the script recorded from the old cluster in step 9, and `NEW_IP` is
the new node's address.

```bash
kubectl get ns p19-06-app 2>&1 | tail -n 1
```

<!-- gate: output -->
```text
Error from server (NotFound): namespaces "p19-06-app" not found
```

```bash
echo "same CA as the kit: $([ "$(fp /etc/kubernetes/pki/ca.crt)" = "$CA_FP" ] && echo yes || echo no)"
```

<!-- gate: output -->
```text
same CA as the kit: yes
```

```bash
echo "same apiserver certificate as before: $([ "$(fp /etc/kubernetes/pki/apiserver.crt)" = "$APISERVER_FP" ] && echo yes || echo no)"
```

<!-- gate: output -->
```text
same apiserver certificate as before: no
```

```bash
echo "same node address as before: $([ "$OLD_IP" = "$NEW_IP" ] && echo yes || echo no)"
```

<!-- gate: output -->
```text
same node address as before: no

lap new cluster checked                  31s
```

The CA matches the kit. The apiserver certificate does not, because kubeadm
generated a new one. The node address does not match either, and the rebuild
still works. The section after the steps explains why that is acceptable.

The snapshot comes from the bucket and is decrypted with the age key from the
kit, on the host. The decrypted file is copied into the new control-plane
container.

```bash
s3 cat "garage:etcd-backups/etcd/$LATEST" | "$BIN/age" -d -i "$KIT/age.key" > rebuild.db
docker exec "$NODE" mkdir -p /var/backups/etcd
docker cp rebuild.db "$NODE:/var/backups/etcd/rebuild.db"
```

<!-- gate: output -->
```text
lap snapshot fetched and decrypted       31s
```

The restore is the one from step 8. The new cluster's control plane runs from
static Pod manifests in `/etc/kubernetes/manifests`, and moving the apiserver
and etcd manifests out of that directory stops both. The script then waits
until the runtime reports no etcd or apiserver containers.

```bash
docker exec "$NODE" mkdir -p /etc/kubernetes/manifests-off
docker exec "$NODE" sh -c 'mv /etc/kubernetes/manifests/kube-apiserver.yaml /etc/kubernetes/manifests/etcd.yaml /etc/kubernetes/manifests-off/'
wait_for '[ "$(docker exec "$NODE" crictl ps -q --name "^(etcd|kube-apiserver)$" | wc -l)" = 0 ]' 24
docker exec "$NODE" crictl ps -q --name '^(etcd|kube-apiserver)$' | wc -l
```

<!-- gate: output -->
```text
0
```

The restore reads the member name and peer URL from the new cluster's etcd
manifest, as in step 8, and `$SNAP` is now `/var/backups/etcd/rebuild.db`, the
file copied in above.

```bash
NAME=$(docker exec "$NODE" sed -n 's/^ *- --name=//p' /etc/kubernetes/manifests-off/etcd.yaml)
PEER=$(docker exec "$NODE" sed -n 's/^ *- --initial-advertise-peer-urls=//p' /etc/kubernetes/manifests-off/etcd.yaml)
docker exec "$NODE" etcdutl snapshot restore "$SNAP" --name "$NAME" --initial-cluster "$NAME=$PEER" --initial-advertise-peer-urls "$PEER" --data-dir /var/lib/etcd-restored --bump-revision 1000000000 --mark-compacted >/dev/null 2>&1 && echo "snapshot restored into /var/lib/etcd-restored" || echo "restore failed"
```

<!-- gate: output -->
```text
snapshot restored into /var/lib/etcd-restored
```

```bash
docker exec "$NODE" ls /var/lib/etcd-restored/member
```

<!-- gate: output -->
```text
snap
wal
```

The flags are the ones from step 8. Point the manifest at the restored
directory. The `sed` edit changes only the `hostPath` of `etcd-data`, and the
`grep` shows the result.

```bash
docker exec "$NODE" sed -i 's#^\( *path: \)/var/lib/etcd$#\1/var/lib/etcd-restored#' /etc/kubernetes/manifests-off/etcd.yaml
docker exec "$NODE" grep -B2 -A1 'name: etcd-data' /etc/kubernetes/manifests-off/etcd.yaml
```

<!-- gate: output -->
```text
    volumeMounts:
    - mountPath: /var/lib/etcd
      name: etcd-data
    - mountPath: /etc/kubernetes/pki/etcd
--
      path: /var/lib/etcd-restored
      type: DirectoryOrCreate
    name: etcd-data
status: {}
```

The manifests go back in place, and the script waits for the apiserver. It
then waits for the `web` container to run in the new runtime and for the
Deployment to roll out. The two laps are running totals.

```bash
docker exec "$NODE" sh -c 'mv /etc/kubernetes/manifests-off/*.yaml /etc/kubernetes/manifests/'
wait_for api_ready 60 && echo "apiserver ready again"
docker exec "$NODE" rmdir /etc/kubernetes/manifests-off
```

<!-- gate: output -->
```text
apiserver ready again
```

<!-- gate: output -->
```text
lap etcd restored, apiserver ready       67s
lap workload running in the new runtime   77s
```

Now the checks. The node should be Ready with the old age, because its Node
object came back with the restored keyspace. The workload should be there with
the data it had before the backup, and the restored Secret should decrypt with
the kit's key.

```bash
kubectl get nodes
```

<!-- gate: output -->
```text
NAME                        STATUS   ROLES           AGE     VERSION
p19-06-etcd-control-plane   Ready    control-plane   5m23s   v1.37.0
```

```bash
kubectl get cm,deploy,pods -n p19-06-app
```

<!-- gate: output -->
```text
NAME                         DATA   AGE
configmap/before-backup      1      2m20s
configmap/kube-root-ca.crt   1      5m
configmap/settings           1      5m

NAME                  READY   UP-TO-DATE   AVAILABLE   AGE
deployment.apps/web   1/1     1            1           5m

NAME                       READY   STATUS    RESTARTS   AGE
pod/web-86d7c49465-k7sl9   1/1     Running   1          5m
```

```bash
kubectl get secret db-credentials -n p19-06-app -o jsonpath='{.data.password}' | base64 -d; echo
```

<!-- gate: output -->
```text
lab-marker-19-06
```

```bash
docker cp "$KIT/admin.conf" "$NODE:/root/kit-admin.conf"
docker exec "$NODE" kubectl --kubeconfig /root/kit-admin.conf get nodes
```

<!-- gate: output -->
```text
NAME                        STATUS   ROLES           AGE     VERSION
p19-06-etcd-control-plane   Ready    control-plane   5m24s   v1.37.0

lap verified                             78s
RTO measured: 78s against a target of 600s: met
```

Each check answers a different question:

- The node is Ready with an age of 5m24s (5m23s in the first listing). That age is older than the rebuild,
  so the Node object is the one from the snapshot.
- The `before-backup` ConfigMap exists only because it was in the snapshot.
- The Deployment is 1/1, and the Pod is Running.
- The Pod shows RESTARTS 1. The Pod object is the restored one, and the new
  runtime started its container again. The lab did not look into the count
  further.
- The Secret decrypts to the marker written before the backup. The key in the
  kit is the one the new apiserver uses.
- The `admin.conf` from the kit works inside the node.

The laps are running totals, so the steps take the differences between them.
Creating the empty cluster took 29 s (1 s to 30 s). Restoring etcd and waiting
for the apiserver took 37 s (30 s to 67 s). The workload ran 10 s after that,
and the checks took 1 s. The result is 78 s against the 600 s target. The
earlier run on the 4-core, 7 GiB machine took 189 s for the same steps. That
run is not in the committed transcript, so treat it as a note, not as
evidence.

The number leaves out more than it shows. It does not include finding and
opening the kit; in this run the kit was already a local directory. It does
not include DNS, load balancers or real disks. It uses a small keyspace. A
larger keyspace makes the restore and the apiserver start longer. This run
does not measure by how much.

### How the rebuild reuses the old cluster

The rebuild's kind config adds eight read-only mounts to the node, one for
each file of the three CAs (a certificate and a key each) and the service
account pair, `sa.key` and `sa.pub`. It also mounts the kit's `enc` directory
where step 2 mounted the encryption config, so the new apiserver starts with
the kit's key. kubeadm keeps the files it finds in `/etc/kubernetes/pki` and
generates everything else. Those eight files and the encryption config are the
only part of the old cluster the new one reuses.

```yaml
# Fragment: the extra extraMounts entries of the rebuild config, for each of
# ca.crt, ca.key, sa.key, sa.pub, front-proxy-ca.crt, front-proxy-ca.key,
# etcd/ca.crt and etcd/ca.key. The first one is shown.
extraMounts:
  - hostPath: <the kit>/pki/ca.crt
    containerPath: /etc/kubernetes/pki/ca.crt
    readOnly: true
```

That split decides what has to match. The CA must match, because clients and
the kit's `admin.conf` depend on it, and step 11 shows it does (`yes`). The
rest may differ: the apiserver certificate is new (`no`) and so is the node
address (`no`).

The address does not need to match. The placeholder container was started so
that the new node would not get the old address, and the cluster worked
anyway. The CA is the value that has to hold.

The node name is a different case. The restored keyspace names the node in 16
keys. A rebuilt node that registers under another name leaves the restored
Node object and the restored Pod binding pointing at a node that is not
running. Steps 14 and 14b show that case.

### 12. Footprint of the rebuilt cluster

This check reads memory for the rebuilt control plane and the object store,
then reads the kernel's memory pressure file.

```bash
docker stats --no-stream --format '{{.Name}} {{.MemUsage}}' "$NODE" p19-06-garage
```

<!-- gate: output -->
```text
p19-06-etcd-control-plane 488.1MiB / 15.61GiB
p19-06-garage 15.69MiB / 256MiB
```

```bash
cat /proc/pressure/memory
```

<!-- gate: output -->
```text
some avg10=0.00 avg60=0.00 avg300=0.00 total=92
full avg10=0.00 avg60=0.00 avg300=0.00 total=88
```

The control plane used 488.1 MiB of the 15.61 GiB that `docker stats` reports
as the limit. The store used 15.69 MiB of its 256 MiB. The pressure averages
are zero over the 10, 60 and 300 second windows. The totals are cumulative
counters, so read them as history, not as a rate.

### 13. Deliberate failure: a different encryption key

This step is a deliberate failure. It is not part of the rebuild. The
encryption config is swapped for one with a different key, and the apiserver
is asked for a Secret that was written under the original key. It shows what
a lost key looks like from the cluster side.

```bash
KEYFILE=wrongkey apply_config with-key
```

<!-- gate: output -->
```text
apiserver reloaded the encryption config
```

```bash
kubectl get secret db-credentials -n p19-06-app 2>&1 | cut -c1-400
```

<!-- gate: output -->
```text
Error from server (InternalError): Internal error occurred: StorageError: corrupt object, Code: 7, Key: /secrets/p19-06-app/db-credentials, ResourceVersion: 0, AdditionalErrorMsg: data from the storage is not transformable revision=0: output array was not large enough for encryption
```

The apiserver cannot transform the stored value with the key it now has, so
the Secret is unreadable. The `cut` only limits the terminal width. The line
is printed whole in the transcript.

Restoring the good config brings the Secret back. The good config carries the
key from the kit.

```bash
cp good-config.yaml "$ENC_MOUNT/encryption-config.yaml"
wait_for 'kubectl get secret db-credentials -n p19-06-app' 36 && echo "readable again with the kit's key"
```

<!-- gate: output -->
```text
readable again with the kit's key
```

The consequence: the encryption key is part of the recovery kit, or the
Secrets in the snapshot are gone. A backup of encrypted Secrets is not enough
on its own. Encryption at rest, and the key handling it needs, is covered in
[05.04](../05-security/04-secrets-and-cluster-hardening.md).

### 14. Deliberate failure: another node name

This step is also deliberate. It rebuilds the same snapshot into a cluster
whose control-plane container has another name. The old cluster is deleted,
and the new one is created as `p19-06-other`.

```bash
kind delete cluster --name p19-06-etcd 2>&1 | head -n 1
```

<!-- gate: output -->
```text
Deleting cluster "p19-06-etcd" ...
```

```bash
kind create cluster --name p19-06-other --config kind.yaml --kubeconfig "$KUBECONFIG" --wait 600s 2>&1 | grep -E 'Creating cluster|Set kubectl context'
```

<!-- gate: output -->
```text
Creating cluster "p19-06-other" ...
Set kubectl context to "kind-p19-06-other"

kubectl context: kind-p19-06-other
```

The restore is the same as in step 11: stop the control plane, restore the
snapshot, point the manifest at the restored directory, and start the control
plane again. Only the node's name changes, and `NODE` is now
`p19-06-other-control-plane`. The rebuild config is the same, so the CA and
service account files are the kit's.

```bash
docker exec "$NODE" mkdir -p /etc/kubernetes/manifests-off
docker exec "$NODE" sh -c 'mv /etc/kubernetes/manifests/kube-apiserver.yaml /etc/kubernetes/manifests/etcd.yaml /etc/kubernetes/manifests-off/'
wait_for '[ "$(docker exec "$NODE" crictl ps -q --name "^(etcd|kube-apiserver)$" | wc -l)" = 0 ]' 24
docker exec "$NODE" crictl ps -q --name '^(etcd|kube-apiserver)$' | wc -l
```

<!-- gate: output -->
```text
0
```

```bash
NAME=$(docker exec "$NODE" sed -n 's/^ *- --name=//p' /etc/kubernetes/manifests-off/etcd.yaml)
PEER=$(docker exec "$NODE" sed -n 's/^ *- --initial-advertise-peer-urls=//p' /etc/kubernetes/manifests-off/etcd.yaml)
docker exec "$NODE" etcdutl snapshot restore "$SNAP" --name "$NAME" --initial-cluster "$NAME=$PEER" --initial-advertise-peer-urls "$PEER" --data-dir /var/lib/etcd-restored --bump-revision 1000000000 --mark-compacted >/dev/null 2>&1 && echo "snapshot restored into /var/lib/etcd-restored" || echo "restore failed"
```

<!-- gate: output -->
```text
snapshot restored into /var/lib/etcd-restored
```

```bash
docker exec "$NODE" ls /var/lib/etcd-restored/member
```

<!-- gate: output -->
```text
snap
wal
```

```bash
docker exec "$NODE" sed -i 's#^\( *path: \)/var/lib/etcd$#\1/var/lib/etcd-restored#' /etc/kubernetes/manifests-off/etcd.yaml
docker exec "$NODE" grep -B2 -A1 'name: etcd-data' /etc/kubernetes/manifests-off/etcd.yaml
```

<!-- gate: output -->
```text
    volumeMounts:
    - mountPath: /var/lib/etcd
      name: etcd-data
    - mountPath: /etc/kubernetes/pki/etcd
--
      path: /var/lib/etcd-restored
      type: DirectoryOrCreate
    name: etcd-data
status: {}
```

```bash
docker exec "$NODE" sh -c 'mv /etc/kubernetes/manifests-off/*.yaml /etc/kubernetes/manifests/'
wait_for api_ready 60 && echo "apiserver ready again"
docker exec "$NODE" rmdir /etc/kubernetes/manifests-off
```

<!-- gate: output -->
```text
apiserver ready again
```

The apiserver is up again. The keyspace still names the old node, and the Pod
is still bound to it.

```bash
kubectl get nodes
```

<!-- gate: output -->
```text
NAME                        STATUS     ROLES           AGE     VERSION
p19-06-etcd-control-plane   NotReady   control-plane   9m32s   v1.37.0
```

```bash
kubectl -n p19-06-app get pods -o custom-columns=NAME:.metadata.name,NODE:.spec.nodeName
```

<!-- gate: output -->
```text
NAME                   NODE
web-86d7c49465-k7sl9   p19-06-etcd-control-plane
```

```bash
docker exec "$NODE" crictl ps -q --name '^app$' | wc -l
```

<!-- gate: output -->
```text
0
```

```bash
docker exec "$NODE" journalctl -u kubelet --no-pager -o cat | grep -m 1 -E 'other-control-plane.{1,4} not found' | cut -c1-200
```

<!-- gate: output -->
```text
E1212 01:14:04.083710     242 kubelet.go:3596] "Unable to register mirror pod because node is not registered yet" err="node \"p19-06-other-control-plane\" not found" node="p19-06-other-control-plane"
```

The old Node is NotReady. The controller manager marks a node unhealthy once
it has been unresponsive for `--node-monitor-grace-period`, which defaults to
50s. The Pod is still bound to `p19-06-etcd-control-plane`, and no `app`
container runs in the new runtime, so the count is 0.

The log line shows the kubelet looking for its own Node object by the name it
has, and not finding it: it cannot register the mirror Pod of a static Pod
because the Node is not registered. The first matching line differs from run
to run, since the kubelet logs several messages about the same lookup, but the
cause is the same. The reason is the order of events. The kubelet
registered its Node in the new, empty cluster when it started. The restore
then replaced the whole keyspace with the snapshot, which holds a Node of
another name and none of this one. A running kubelet does not create its Node
again, so it kept reporting the lookup error until it was restarted.

### 14b. The way out

The way out is manual. Delete the stale Node object. Then restart the kubelet,
so that it registers the node under the name it already has. This is the
upstream advice to restart the kubelet after a restore, made concrete: the
restore removed the Node the kubelet had created, and the restart makes it
create the Node again. The workload then runs on the node.

```bash
kubectl delete node p19-06-etcd-control-plane
```

<!-- gate: output -->
```text
node "p19-06-etcd-control-plane" deleted
```

```bash
docker exec "$NODE" systemctl restart kubelet
wait_for 'kubectl get node p19-06-other-control-plane' 36
wait_for '[ "$(docker exec "$NODE" crictl ps -q --name "^app$" | wc -l)" = 1 ]' 48
docker exec "$NODE" crictl ps -q --name '^app$' | wc -l
```

<!-- gate: output -->
```text
1
```

```bash
kubectl -n p19-06-app get pods -o custom-columns=NAME:.metadata.name,NODE:.spec.nodeName
```

<!-- gate: output -->
```text
NAME                   NODE
web-86d7c49465-nv5mm   p19-06-other-control-plane
```

```bash
kubectl get nodes
```

<!-- gate: output -->
```text
NAME                         STATUS   ROLES    AGE   VERSION
p19-06-other-control-plane   Ready    <none>   50s   v1.37.0
```

The workload runs again on the new node. Two things changed, and both matter.

- The node registered with ROLES `<none>`. The `control-plane` label is not
  there. Any selector or tool that expects that label now sees a different
  node. Setting it again means a manual edit to a rebuilt node.
- The Pod name changed, from `web-86d7c49465-k7sl9` to
  `web-86d7c49465-nv5mm`. The old Pod was not reattached. The Deployment
  created a new one on the new node.

This path works, but it is manual, and it changes labels. The safer choice is
to keep the node name. Rebuild under the name the keyspace already holds, as
step 11 does. Then the Node object, the Pod bindings and the labels come back
from the snapshot with no edits, and no kubelet restart is needed, because the
restored keyspace already holds a Node of the name the kubelet looks for.

## How it works under the hood

etcd stores the cluster as one flat keyspace of byte keys. The apiserver writes
each object under a key made from its resource, namespace and name:
`/registry/<resource>/<namespace>/<name>`, and for a group other than the core
group the group comes first. The `awk` pipeline in step 3 groups keys on that
layout: it splits each key on `/` and keeps the group only when the first
field holds a dot, which is why `apiregistration.k8s.io/apiservices` shows its
group and `clusterroles` does not. By default the apiserver stores objects as
protobuf (`--storage-media-type`, [kube-apiserver reference][apiserver-ref]),
and when encryption at rest is on, a value starts with the `k8s:enc:` prefix
that step 5 showed.

etcd keeps history. Each write makes a new revision, and each key carries a
`create_revision`, a `mod_revision` and a `version`. Older values stay readable
until a compaction drops the ones below the compaction revision ([data
model][etcd-model]). The apiserver passes the `mod_revision` to clients as
`resourceVersion`, and clients must treat it as an opaque string. The lab shows
the two as equal, which is an implementation detail ([API
concepts][api-concepts]).

The apiserver does not count objects on each request. It polls etcd every
`--etcd-count-metric-poll-period`, which defaults to one minute, so the object
metrics lag the store by up to that period. That is why step 6 waits for the
counts to agree. On 1.37 the old `apiserver_storage_objects` metric is hidden,
and `apiserver_resource_objects` replaces it.

Since etcd v3.6, restore is `etcdutl snapshot restore`. The split follows the
work. `etcdutl` reads files on a node, such as a snapshot or a data directory.
`etcdctl` talks to a live member over the network. `etcdutl snapshot status`
reads the saved file and shows its hash and revision before a restore touches
it. A copy of `member/snap/db` has no hash and restores only with
`--skip-hash-check` ([etcd recovery][etcd-recovery]).

A restore builds a new logical cluster. The recovery page says it overwrites
the member ID and the cluster ID, so a restored member cannot join an existing
cluster by mistake. That is why the lab passes the member's name and peer URL
from the static Pod manifest, and why a multi-member restore is a different
procedure, which belongs to [11.08][ch1108].

A restore can send the revision backwards. For Kubernetes, the recovery page
recommends `--bump-revision` with `--mark-compacted`. The bump adds N to the
snapshot's revision. The docs' example, 1'000'000'000, covers a week-old
snapshot at under 1500 writes per second, because each write raises the
revision by one. `--mark-compacted` ends all watches and invalidates informer
caches, so clients list again instead of trusting what they held. Step 8
printed `true` for a revision above 1'000'000'000, and step 10c showed a later
snapshot at revision 1000000831.

kubeadm keeps the etcd data directory in the `kubeadm-config` ConfigMap. Step
8c changed `dataDir` there. A later `kubeadm upgrade` reads that value, so if
you leave it alone the next upgrade writes an etcd manifest for the old
directory ([restoring an etcd cluster][k8s-etcd]).

kubeadm reuses a certificate and key pair that already exists and is
compliant, and generates the missing ones ([kubeadm implementation
details][kubeadm-impl], [kubeadm certificates][kubeadm-certs]). The CA and
service account files from the kit go in before the rebuild, and the leaf
certificates are generated. Step 11 showed both halves.

The Node object lives in the keyspace. A rebuild under the same node name finds
its Node already there, and the kubelet updates it. A rebuild under a new name
is different. In step 14 the new kubelet logged that its node was not found,
the restored Node stayed `NotReady`, and the Pod bound to the old name did not
run. The cause is the order of events: the kubelet created its Node in the
empty cluster before the restore, and the restore replaced the keyspace with
one that does not hold it. A kubelet does not create its Node again while it
runs, so it has to be restarted. That is the upstream advice to restart the
kubelet after a restore. In the same-name rebuild the restored keyspace
already holds the Node, so no restart is needed.

The encryption key is the one piece of the kit that the snapshot cannot give
back. The current Secret values in the snapshot are ciphertext under it, and step
13 showed the `StorageError` that a different key produces.

## Production notes

> **In production: keep the snapshot off the node.** A snapshot on the control
> plane's own disk is lost with that disk. Copy it to an object store that is
> off the node, off site and in an account the control plane cannot change.
> The lab's store is a Garage container on the same Docker network, which
> shows the path and nothing about durability.

> **In production: split the keys.** The lab keeps the age private key, the
> bucket credential, the CA keys and the encryption config in one directory on
> the host. That is a shortcut. Keep the age private key, the bucket
> credential and the CA keys apart, with different owners, so that someone who
> holds the bucket cannot decrypt what is in it ([age][age]).

> **In production: set retention on the store as well.** The timer uploaded
> four snapshots and the bucket held three, because the script prunes. Set
> expiry on the store too, so old objects go even when the script is broken.

> **In production: test the restore, and alarm on the age of the newest
> object.** A backup nobody restores is a hope. Run the rebuild on a schedule
> into a throwaway cluster, from a machine that is not the control plane. The
> run measured 78 seconds against a 600-second target, and a timer alone gives
> you no such number. Alert on a missing object, not on a successful run.

> **In production: take the frequency from the RPO.** The gap between
> snapshots is the most data you can lose. Set `OnCalendar=` from that number.
> With `Persistent=true`, a run missed during downtime happens at the next
> start ([systemd.timer][systemd-timer]). Remember that the apiserver compacts
> every five minutes by default, and a snapshot only holds what is current.

> **In production: snapshot before every upgrade.** Take a fresh snapshot and
> check its status before you start. The upgrade procedure is in
> [19.07][ch1907].

> **In production: know your etcd layout.** Stacked etcd runs on the
> control-plane nodes, as in the lab. External etcd runs on its own hosts. The
> restore steps change with the layout, and so does the number of members to
> restore ([11.08][ch1108]).

> **In production: test the disk etcd will use.** Run the fdatasync test on
> the data disk of the real etcd member, with the Pod's volume on the same
> device as `/var/lib/etcd` (check with `df`). Run it before the member
> serves traffic, or in a maintenance window: the test makes 10029 `fdatasync`
> calls that compete with etcd's own WAL and database writes and add latency
> to the control plane. On a live member the test's p99 includes etcd's own
> load, so watch `wal_fsync_duration_seconds` while it runs. A test this short
> cannot show the burst credits of a cloud volume running out, so on a
> burst-credit or network disk run it for longer (a larger `--size`, with
> `--bs` unchanged), at the time of day etcd will run. [11.09][ch1109] reads
> the histogram and says to alert on its p99. The thresholds are 10 ms for the
> p99 of `wal_fsync_duration_seconds` and 25 ms for
> `backend_commit_duration_seconds` ([etcd FAQ][etcd-faq]). Cited, not run in
> the lab, the first alert expression is
> `histogram_quantile(0.99, sum by (le, instance)
> (rate(etcd_disk_wal_fsync_duration_seconds_bucket[5m]))) > 0.01`. The second
> is the same with `etcd_disk_backend_commit_duration_seconds_bucket` and
> `> 0.025`. Never copy `unsafe-no-fsync` to a cluster you care about.

> **In production: managed clusters give you no etcd.** The provider runs the
> control plane and does not expose the member, so you cannot snapshot it
> yourself. Use the provider's backup features and check what they cover
> ([10.01][managed]).

> **In production: GitOps shrinks what a snapshot must hold.** With the desired
> state in git, the snapshot holds less: runtime objects, generated state and
> Secrets that git does not keep ([08.02][ch0802]).

## Cited, not run

The lab did not run the items below. Each has the page that backs the claim.

- **A scheduled backup as a CronJob in `kube-system`**, with a `hostPath` and
  the etcd client certificates. Not run: it needs `hostPath`, root and the
  control-plane node, and Baseline forbids `hostPath`. The timer on the node
  is what ran. [Pod Security Standards][pss]
- **A restore without `--bump-revision`**, to show stale informer caches. Not
  run. Every restore into a running cluster used both flags. The scratch
  restore in step 10c did not, and it was never started. [etcd
  recovery][etcd-recovery], "Restoring with revision bump"
- **A snapshot restored across different etcd minor versions.** Not run. Only
  3.7.0 went into 3.7.0. The Kubernetes page says a restore from the same
  major.minor version is supported and that a different patch version is also
  supported. [Operating etcd clusters][k8s-etcd], "Restoring a snapshot"
- **Multi-member etcd work**: quorum loss, learners and member replacement.
  The 11.08 extension runs these on three etcd containers. [11.08][ch1108],
  steps 7a to 9d. [etcd runtime reconfiguration][etcd-runtime]
- **A key that can only add objects, object lock or versioning on the store,
  and a restore test from a separate machine.** Not run: Garage was one local
  container. Garage's S3 compatibility page lists object lock and bucket
  versioning as missing (read 2026-12-12), so this lab's store could not show
  them. [Garage S3 compatibility][garage-compat]
- **`OnCalendar=hourly` with `Persistent=true`.** The lab timer used
  `OnUnitInactiveSec=15s` to fit the run time. [systemd.timer][systemd-timer]
- **Restore on real hardware**, after a real disk loss or power loss, and
  **managed control planes** (EKS, GKE, AKS), where etcd is the provider's.
  [08.02][ch0802] states this.
- **Restarting components after a restore.** The Kubernetes page recommends
  restarting kube-scheduler, kube-controller-manager and the kubelet so they do
  not rely on stale data. The lab restarted the scheduler and controller
  manager by hand: never, because they restarted themselves (step 8b). It
  restarted the kubelet only in step 14b, where the restore had removed the
  Node the kubelet created. [Operating etcd clusters][k8s-etcd]
- **Moving the manifests back inside the kubelet's file check interval**, and
  **defragmenting before a snapshot to drop old plaintext revisions.** Neither
  was run. The first rests on `fileCheckFrequency` in the [kubelet
  configuration reference][kubelet-config], the second on the member
  maintenance steps in [11.08][ch1108].
- **The 50 s node grace period.** `--node-monitor-grace-period` defaults to
  50 s. Step 14 shows the `NotReady` Node, and the lab did not time the period.
  [kube-controller-manager reference][kcm-ref]
- **The encryption config poll.** The apiserver polls the file every minute
  with automatic reload. The `apply_config` helper waited for the reload and
  did not time it. [Encrypt data][encrypt-data]
- **A newer etcd patch.** The newest 3.7 release on 2026-12-12 is v3.7.4, and
  the lab runs v3.7.0 to match the `3.7.0-0` image kubeadm starts. [etcd
  releases][rel-etcd-all]
- **What a restore cannot undo in a cloud**: load balancers, disks and DNS
  records made after the snapshot. The lab has no cloud, so this follows from
  what etcd holds and was not run.
- **The disk check's parameters.** etcd's hardware guide names fio but gives
  no parameters. The 22 MiB size and the 2300-byte block are the linked
  article's, and the article says to pick values for your own setup. [etcd
  hardware guide][etcd-hw], [fio article][fio-article]
- **A disk that fails etcd's 10 ms test.** Not run: the lab does not fake a
  slow disk, so the chapter shows a pass and a no-sync run, and no failure.
- **Red Hat's OpenShift etcd guidance.** Not read (HTTP 403), so no figure
  from it is quoted.
- **The runner's disk type.** The recording shows only `/dev/root ext4`. It
  does not say SSD or HDD, so the chapter does not. GitHub's docs list SSD
  storage for the standard runner. [GitHub-hosted runners][gh-runner]
- **The disk check on macOS.** Not run. The recording is from a Linux runner.

## Quick Reference

Secure forms only. The lab's `ectl` is `etcdctl` with the three certificate
flags below, run on the control-plane node.

**Snapshot, check, and group the keys:**

```bash
etcdctl --endpoints=https://127.0.0.1:2379 \
  --cacert=/etc/kubernetes/pki/etcd/ca.crt \
  --cert=/etc/kubernetes/pki/etcd/server.crt \
  --key=/etc/kubernetes/pki/etcd/server.key \
  snapshot save /var/backups/etcd/snap.db
etcdutl snapshot status /var/backups/etcd/snap.db -w table
```

```bash
ectl get /registry --prefix --keys-only | grep -v '^$' | sed 's#^/registry/##' | awk -F/ '{k=($1 ~ /\./)?$1"/"$2:$1; n[k]++} END {for (k in n) print n[k], k}' | sort -rn | head -n 12
```

**Restore on a stopped control-plane node.** Move the apiserver and etcd static
Pod manifests aside, wait until both containers have stopped, restore into a
new directory with the bump flags, repoint the `etcd-data` hostPath, and move
the manifests back. The wait matters because the
kubelet looks at the manifest directory every `fileCheckFrequency` (20 s by
default, per the [kubelet configuration reference][kubelet-config]). If the
manifests come back within that interval, the kubelet may never see them
missing, so the old apiserver and etcd keep running and nothing is
restarted. This lab did not run that case. `$SNAP` is the snapshot file on the node.

```bash
mkdir -p /etc/kubernetes/manifests-off
mv /etc/kubernetes/manifests/kube-apiserver.yaml /etc/kubernetes/manifests/etcd.yaml /etc/kubernetes/manifests-off/
while [ "$(crictl ps -q --name '^(etcd|kube-apiserver)$' | wc -l)" != 0 ]; do sleep 5; done
NAME=$(sed -n 's/^ *- --name=//p' /etc/kubernetes/manifests-off/etcd.yaml)
PEER=$(sed -n 's/^ *- --initial-advertise-peer-urls=//p' /etc/kubernetes/manifests-off/etcd.yaml)
etcdutl snapshot restore "$SNAP" --name "$NAME" --initial-cluster "$NAME=$PEER" --initial-advertise-peer-urls "$PEER" --data-dir /var/lib/etcd-restored --bump-revision 1000000000 --mark-compacted
sed -i 's#^\( *path: \)/var/lib/etcd$#\1/var/lib/etcd-restored#' /etc/kubernetes/manifests-off/etcd.yaml
mv /etc/kubernetes/manifests-off/*.yaml /etc/kubernetes/manifests/
```

Then point kubeadm at the new directory, so that the next `kubeadm upgrade`
does not write a manifest for the old one:

```bash
kubectl -n kube-system get cm kubeadm-config -o yaml | sed 's#dataDir: /var/lib/etcd$#dataDir: /var/lib/etcd-restored#' | kubectl replace -f -
```

**Metric names on 1.37.**

- `apiserver_resource_objects`: ALPHA, labels `group` and `resource`.
- `apiserver_resource_size_estimate_bytes`: ALPHA, estimated size of stored
  objects.
- `apiserver_storage_size_bytes`: STABLE, size of the database file.
- `apiserver_storage_objects`: STABLE, deprecated since 1.34.0, and not
  published by the 1.37.0 apiserver.

**The disk check.** Run fio inside a Pod whose volume sits on the disk that
etcd uses, with `--fdatasync=1`:

```bash
fio --rw=write --ioengine=sync --fdatasync=1 --directory=/data --size=22m --bs=2300 --name=run1
```

Read the `99.00th` entry under `sync percentiles (usec)`. It should be under
10000 usec, which is etcd's 10 ms. The article that etcd's hardware guide
links says fio 3.5 or newer reports these percentiles. Without
`--fdatasync=1` the run measures the page cache and reports no p99.

**The backup unit.** The script, the service and the timer are in step 10b.
Production keeps the service as shown, with a timer that has
`OnCalendar=<from the RPO>` and `Persistent=true`. The environment file is mode
600 and owned by root.

**The kit.** Keep it offline, and apart from the bucket:

- the eight CA and service account files: `ca.crt`, `ca.key`, `sa.key`,
  `sa.pub`, `front-proxy-ca.crt`, `front-proxy-ca.key`, `etcd/ca.crt` and
  `etcd/ca.key`
- the encryption config with its key
- `admin.conf` and the kubeadm `ClusterConfiguration`

**Restore-time secrets, held apart from the kit.** The age private key and the
bucket credential. Keep each in a different place from the kit and from the
bucket, so one stolen location does not give an attacker both the snapshots
and the CA keys. The lab put them in one directory beside the kit only as a
shortcut.

**Rebuild checklist.** State the target first (the lab used 600 seconds), then
time the run from the decision to a verified workload:

1. Create the new cluster with the kit's CA and service account files and the
   encryption config mounted, under the same node name.
2. Fetch the newest snapshot, decrypt it with the age key, and copy it to the
   node.
3. Restore with the bump flags into a new directory, and repoint the volume.
4. Update `dataDir` in the `kubeadm-config` ConfigMap.
5. Check the node, the workload and one Secret, and try `admin.conf`.

## Test your understanding

1. Which metric counts objects on 1.37, and why does the old one print
   nothing?

    <details><summary>Show answer</summary>

    `apiserver_resource_objects`. The old `apiserver_storage_objects` is
    deprecated since 1.34.0, and the 1.37.0 apiserver does not publish it, so
    the grep in step 6 printed 0. The size metrics are
    `apiserver_storage_size_bytes` and `apiserver_resource_size_estimate_bytes`.

    </details>

2. Why does a restore use `--bump-revision` together with `--mark-compacted`?

    <details><summary>Show answer</summary>

    A restore can send the revision backwards, and watchers and informer caches
    hold revisions they already saw. The bump moves the restored revision past
    them. `--mark-compacted` ends all watches and invalidates informer caches,
    so clients list again and do not trust old state.

    </details>

3. A snapshot is an hour old and you restore it. What is lost, and what
   happens to Pods started since?

    <details><summary>Show answer</summary>

    Every write after the snapshot is lost, as the `after-snapshot` ConfigMap
    was in step 8. The Pods started since have no object in the restored
    keyspace, and the kubelet removed them from the runtime (3 sandboxes
    became 1 in step 8b). Cloud objects made since are not undone, and a rotated
    Secret comes back in its old form.

    </details>

4. Security: an attacker reads the bucket. What do they get, and what changes
   if they also hold the age private key, or the encryption key?

    <details><summary>Show answer</summary>

    Only `.db.age` files, which need the age private key. With the age key they
    get the keyspace, but its current Secret values are ciphertext under the
    encryption key, so they need that key too (step 10c showed the prefix in the
    decrypted file). Step 10c also found a plaintext marker left over from
    before encryption, so the age key alone can already reveal some values. The bucket credential on the node can also write, so a leaked one
    lets an attacker delete or replace backups.

    </details>

5. Security: why does the backup run from a timer on the node and not from a
   CronJob in `kube-system`?

    <details><summary>Show answer</summary>

    The job needs the etcd client certificates, which sit on the node. A
    CronJob would need a `hostPath` volume and root, and Baseline forbids
    `hostPath`. The lab's admission config exempts `kube-system`, so the CronJob
    would be admitted there with no review. The timer needs no Pod and no
    exception.

    </details>

6. Why must the rebuilt node's name match the name in the snapshot?

    <details><summary>Show answer</summary>

    16 keys carry the node name, including the Node object and the Pod binding.
    Under another name, the old Node went `NotReady`, the Pod stayed bound to
    it, and the new kubelet never registered its own Node until it was
    restarted (step 14). The way out is manual: delete the old Node, restart the
    kubelet, and accept that the node loses its `control-plane` role label. The
    node address does not need to match.

    </details>

7. What is in the kit, and which items cannot be made again?

    <details><summary>Show answer</summary>

    The eight CA and service account files, the encryption config with its
    key, `admin.conf` and the kubeadm configuration. The age private key and
    the bucket credential are restore-time secrets that you hold apart from the
    kit. The cluster CA key, the service account key, the encryption key and
    the age key cannot be made again from anything else. The bucket credential
    can be issued again.

    </details>

8. What is the `kubeadm-config` `dataDir` trap?

    <details><summary>Show answer</summary>

    If you restore into a new directory and leave `dataDir` in the
    `kubeadm-config` ConfigMap at the old path, the next `kubeadm upgrade`
    writes an etcd manifest for the old directory. Step 8c sets it to the
    restored directory.

    </details>

9. A `fio` run without `--fdatasync=1` reports 294971 write IOPS on the lab's
   disk. What does that number tell you about etcd, and what do you change?

    <details><summary>Show answer</summary>

    Nothing about etcd. Without the flag fio never syncs, so the number
    measures buffered writes in the page cache (step 6f). Add `--fdatasync=1`
    and read the p99 of the sync percentiles against 10 ms.

    </details>

10. Why can the lab not read etcd's own `wal_fsync_duration_seconds`
    histogram to judge the disk?

    <details><summary>Show answer</summary>

    The clusters run with `--unsafe-no-fsync=true`, so etcd's sync of the WAL
    returns before it times anything, and the flag also turns off the sync of
    the backend database, so the commit histogram does not measure the disk
    either (step 6c). The lab reads the disk with fio instead.

    </details>

## Further reading

- Rosso et al., _Production Kubernetes_, ch.2: Deployment Models. The guide's
  [reading list](../appendix/D-further-reading.md) pairs it with 08.02 and
  11.08 for etcd topology and operations.
- Kubernetes: [Operating etcd clusters][k8s-etcd], for the backup and restore
  procedure, the encryption of snapshot files and the restore into a new
  directory.
- etcd: [Recovery][etcd-recovery], for the hash check and the bump and
  compaction flags. etcd: [Data model][etcd-model], for revisions.
- Kubernetes: [Metrics reference][metrics-ref], for the storage metrics and
  their stability levels.
- Kubernetes: [Encrypting data at rest][encrypt-data], for the encryption
  config.
- Kubernetes: [kubeadm implementation details][kubeadm-impl], for reused
  certificates.
- systemd: [systemd.timer][systemd-timer], for `OnCalendar=` and
  `Persistent=true`.
- age: [README][age], for key generation, encryption and decryption.
- etcd: [Hardware recommendations][etcd-hw], for the disk floor and the fio
  pointer, and the [FAQ][etcd-faq], for the p99 thresholds.
- fio: [HOWTO][fio-howto], for the `fdatasync` option and why a run without
  it never syncs.
- Kubernetes: [Volumes, emptyDir][k8s-emptydir], for the medium and the
  memory-backed volume.

[ch0004]: ../00-foundations/04-control-plane-deep-dive.md
[ch0504]: ../05-security/04-secrets-and-cluster-hardening.md
[ch0802]: ../08-day-2-operations/02-backup-and-dr.md
[ch0802-sec]: ../08-day-2-operations/02-backup-and-dr.md#backup-security
[ch1108]: ../11-advanced-production-patterns/08-ha-control-plane-and-etcd.md
[ch1109]: ../11-advanced-production-patterns/09-performance-and-scalability.md
[ch1905]: 05-control-plane-failure-drills.md
[ch1907]: 07-upgrades-certificates-and-version-skew.md
[kubelet-config]: https://kubernetes.io/docs/reference/config-api/kubelet-config.v1beta1/
[managed]: ../10-cloud-and-managed-kubernetes/01-managed-kubernetes-model.md
[baseline]: ../01-core-workloads/01-pods.md#baseline
[script]: ../examples/security-lab/labs/19-06.sh
[transcript]: ../examples/security-lab/evidence/19-06.txt
[psa]: ../examples/security-lab/kind/pod-security-admission.yaml
[run]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/48910509693
[k8s-etcd]: https://kubernetes.io/docs/tasks/administer-cluster/configure-upgrade-etcd/
[k8s-restore]: https://kubernetes.io/docs/tasks/administer-cluster/configure-upgrade-etcd/
[etcd-model]: https://etcd.io/docs/v3.7/learning/data_model/
[etcd-recovery]: https://etcd.io/docs/v3.7/op-guide/recovery/
[etcd-wal]: https://github.com/etcd-io/etcd/blob/v3.7.0/server/storage/wal/wal.go
[etcd-nosync]: https://github.com/etcd-io/etcd/blob/v3.7.0/server/storage/backend/backend.go
[etcd-hw]: https://etcd.io/docs/v3.7/op-guide/hardware/
[etcd-faq]: https://etcd.io/docs/v3.7/faq/
[fio-article]: https://web.archive.org/web/20240726111518/https://prog.world/is-storage-speed-suitable-for-etcd-ask-fio/
[fio-howto]: https://github.com/axboe/fio/blob/master/HOWTO.rst
[k8s-emptydir]: https://kubernetes.io/docs/reference/storage/volume-types/#emptydir
[k8s-volumes]: https://kubernetes.io/docs/concepts/storage/volumes/
[gh-runner]: https://docs.github.com/en/actions/reference/runners/github-hosted-runners
[run-fio]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/50893845902
[script-fio]: ../examples/security-lab/labs/19-06-fio.sh
[etcd-maint]: https://etcd.io/docs/v3.7/op-guide/maintenance/
[etcd-runtime]: https://etcd.io/docs/v3.7/op-guide/runtime-configuration/
[encrypt-data]: https://kubernetes.io/docs/tasks/administer-cluster/encrypt-data/
[k8s-certs]: https://kubernetes.io/docs/setup/best-practices/certificates/
[k8s-impl]: https://kubernetes.io/docs/reference/setup-tools/kubeadm/implementation-details/
[kubeadm-impl]: https://kubernetes.io/docs/reference/setup-tools/kubeadm/implementation-details/
[kubeadm-certs]: https://kubernetes.io/docs/tasks/administer-cluster/kubeadm/kubeadm-certs/
[k8s-ha]: https://kubernetes.io/docs/setup/production-environment/tools/kubeadm/high-availability/
[api-concepts]: https://kubernetes.io/docs/reference/using-api/api-concepts/#resource-versions
[apiserver-ref]: https://kubernetes.io/docs/reference/command-line-tools-reference/kube-apiserver/
[kcm-ref]: https://kubernetes.io/docs/reference/command-line-tools-reference/kube-controller-manager/
[metrics-ref]: https://kubernetes.io/docs/reference/instrumentation/metrics/
[system-metrics]: https://kubernetes.io/docs/concepts/cluster-administration/system-metrics/
[pss]: https://kubernetes.io/docs/concepts/security/pod-security-standards/
[systemd-timer]: https://www.freedesktop.org/software/systemd/man/latest/systemd.timer.html
[age]: https://github.com/FiloSottile/age/blob/v1.4.0/README.md
[garage-rel]: https://git.deuxfleurs.fr/Deuxfleurs/garage/releases
[qs]: https://git.deuxfleurs.fr/Deuxfleurs/garage/raw/tag/v2.6.0/doc/book/quick-start/_index.md
[cli]: https://git.deuxfleurs.fr/Deuxfleurs/garage/raw/tag/v2.6.0/doc/book/connect/cli.md
[garage-compat]: https://garagehq.deuxfleurs.fr/documentation/reference-manual/s3-compatibility/
[kubeadm-constants]: https://raw.githubusercontent.com/kubernetes/kubernetes/v1.37.0/cmd/kubeadm/app/constants/constants.go
[rel-etcd]: https://github.com/etcd-io/etcd/releases/tag/v3.7.0
[rel-etcd-all]: https://github.com/etcd-io/etcd/releases
[rel-age]: https://github.com/FiloSottile/age/releases/tag/v1.4.0
[rel-rclone]: https://github.com/rclone/rclone/releases/tag/v1.76.1
