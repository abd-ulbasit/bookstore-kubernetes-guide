# 08: HA control plane and etcd

> [Part 00 ch.04](../00-foundations/04-control-plane-deep-dive.md) sketched the
> HA topology and the quorum table; [Part 08
> ch.02](../08-day-2-operations/02-backup-and-dr.md) did the snapshot basics
> (`etcdctl snapshot save`, `etcdutl snapshot restore`).
> This chapter goes to **operations depth**: stacked vs
> external etcd and **why ≥3 control-plane nodes behind an API LB**
> (apiserver stateless/active-active vs etcd the consensus core); **etcd Raft &
> quorum** (leader election, quorum = ⌊n/2⌋+1, the failure-tolerance table for
> 1/3/5/7, why even counts waste, split-brain prevention); **etcd maintenance**:
> `member list`/`endpoint status`/`endpoint health`, **defragmentation**
> (post-compaction fragmentation, the latency spike, one-member-at-a-time),
> **auto-compaction** (revision vs periodic), the **space quota +
> `NOSPACE`/`alarm disarm`** recovery, backend-DB-size monitoring; **etcd DR
> beyond a snapshot** (single failed member vs full-cluster restore, the
> `--data-dir`/`--initial-cluster` reconstruction, the "restore = a NEW logical
> cluster" gotcha, member replace); **node-loss recovery** (lose 1 of 3 → quorum
> holds; lose 2 of 3 → lost-quorum recovery); **component leader election**
> (`Lease`, `--leader-elect`). The labs read the control plane's TLS flags,
> show that port 2379 refuses a client with no certificate, and show that a
> snapshot holds Secret values. The quorum and member drills run on three etcd
> containers and a one-node kind cluster (steps 7a to 9d, a recorded run); the
> narrated three-control-plane variant is marked not run. The **Bookstore stays
> up because its data is in the Postgres StatefulSet, not etcd** (cluster state
> ≠ app data).

**Estimated time:** ~60 min read · ~120 min hands-on
**Prerequisites:** [Part 00 ch.04](../00-foundations/04-control-plane-deep-dive.md): HA topology + quorum table this chapter operationalises · [Part 08 ch.02](../08-day-2-operations/02-backup-and-dr.md): etcd snapshot save/restore basics this chapter deepens
**You'll know after this:** • justify ≥3 control-plane nodes behind an API LB from the Raft quorum math · • run defragmentation, set the space quota, and recover from `NOSPACE` alarms · • restore etcd from a snapshot and explain "restore = a new logical cluster" · • diagnose a lost-quorum scenario and execute member-replace recovery · • separate cluster state (etcd) from app data (Postgres) in a DR plan

**Lab tier:** A (kind, and Docker). Run the labs only against a cluster you
own. Sections 0 to 6 run on a kind cluster with one control-plane node, which
is what the first captured run used. Sections 7 to 9 run on three etcd
containers and a one-node kind cluster whose API server uses them as its etcd
(steps 7a to 9d, script
[`labs/11-08-quorum.sh`](../examples/security-lab/labs/11-08-quorum.sh)). That
second recording ran on a GitHub-hosted runner, not on the lab host, so its
footprint numbers are the runner's: the three containers used 12 to 22 MiB
each and the kind node 472 MiB. The script needs a Linux host with GNU
coreutils (the run used Ubuntu) and Docker, and kind, kubectl, jq, openssl and
python3 with PyYAML. On macOS the `date` timestamps and the
`/proc/pressure/memory` read in step 9c do not work. The script also refuses
to run as root. The run time was not recorded. The captured
runs are in
[`examples/security-lab/evidence/11-08.txt`](../examples/security-lab/evidence/11-08.txt).

<!-- tags: foundations, day-2, dr, observability, platform-engineering -->

## Why this exists

[Part 00 ch.04](../00-foundations/04-control-plane-deep-dive.md) ended on a
Production note: *"run 3 (or 5) control-plane nodes with etcd quorum sized odd…
a single control-plane node is acceptable only for learning (kind is exactly
that)."* [Part 08 ch.02](../08-day-2-operations/02-backup-and-dr.md) gave you
the snapshot and the stop-apiserver→restore→repoint sequence, and was explicit
it was **deepened here**: *"restoring a single failed member vs full-cluster
restore… the 'restore is a new logical cluster' gotcha, member replace"*. This
is that chapter, and it is the difference between *having* an HA control plane
and *operating* one without making it worse under pressure.

The control plane fails in production in a small number of specific, avoidable
ways, and every one is an etcd or quorum misunderstanding:

1. **Quorum lost by losing the wrong number of members.** A 3-member etcd
   tolerates **one** failure. Lose two (a bad two-node drain, an AZ outage with
   2 of 3 etcd in it, a botched rolling upgrade) and etcd stops
   accepting writes: no scheduling, no scaling, no deploys, until you recover
   quorum. A default read fails too, through the apiserver as well (step 9a).
   Only a stale `--consistency=s` read on a member answers reliably. A
   `resourceVersion=0` list from the apiserver's watch cache may answer, but it
   did not in the recorded run. Teams discover the failure-tolerance table
   *during* the outage.
2. **The disk filled and nobody knew the alarm semantics.** etcd's keyspace
   grows; after compaction the file does **not** shrink (it is only
   internally freed) until you **defrag**; the backend hits
   `--quota-backend-bytes`; etcd raises a **`NOSPACE` alarm** and goes
   **read-only cluster-wide**, and stays there even after you free space until
   you explicitly **`etcdctl alarm disarm`**. This is one of the most common
   real etcd outages and it is 100% operational.
3. **"Restore" was treated as "undo".** Restoring an etcd snapshot creates a
   **new logical cluster** with a new cluster ID; you cannot restore one member
   from a snapshot into a live cluster and expect it to rejoin; doing so
   corrupts the cluster. Single-member loss and full-cluster loss have
   **different** procedures, and conflating them turns a one-member blip into a
   total outage.
4. **Defrag run cluster-wide at once.** `etcdctl defrag` blocks the member it
   runs against (it rewrites the backend file). Defragging **all members
   simultaneously** stalls the whole etcd cluster; the maintenance becomes the
   incident. It must be **one member at a time**.
5. **Anyone who can reach etcd reads every Secret.** etcd sits below the
   API server, so RBAC and admission do not apply to it. A client that opens a
   TLS connection to port 2379 and presents a certificate the member trusts
   reads the whole keyspace, Secrets included. A snapshot of that keyspace
   holds the same values. Whether this happens depends on the TLS settings
   and on who can reach the port, which this chapter covers in sections 0, 3
   and 4.

This chapter makes the control plane operable: the quorum arithmetic you size
for, the maintenance you schedule (defrag/compaction/alarm), the DR procedures
you rehearse (single-member vs full-cluster), and the node-loss recovery you
practice, with the Bookstore proving the orthogonality the whole guide leans
on: **app data lives in the Postgres PVC, not etcd**, so cluster-state failures
and data failures are *different* failure domains with *different* recoveries
([Part 08 ch.02](../08-day-2-operations/02-backup-and-dr.md)'s three layers).
The reference is *Production Kubernetes* ch.1–2 and the official etcd/k8s HA
docs.

## Mental model

**The control plane is one stateless, replicate-freely front (apiserver +
leader-elected controller-manager/scheduler) sitting in front of one
consensus-bound back (etcd). You scale the front by adding replicas behind a
load balancer; you make the back survivable by an odd Raft quorum. Almost every
control-plane outage is a quorum or maintenance fact about the back.**

- **The apiserver is stateless; etcd is the cluster.** The apiserver holds no
  durable state ([Part 00 ch.04](../00-foundations/04-control-plane-deep-dive.md));
  it is the *only* etcd client, and N apiservers behind an LB/VIP are all
  active. So front-end HA is trivial: add apiservers. **etcd** is the hard part:
  it is a Raft cluster where every write must be durably acknowledged by a
  **majority** before it commits. Lose the majority and the cluster stops
  accepting writes. "Make the control plane HA" overwhelmingly means "size
  and operate etcd's quorum correctly".
- **Quorum = ⌊n/2⌋+1; failures tolerated = n − quorum.** A Raft cluster of `n`
  members commits a write only when a strict **majority** has persisted it
  (this guarantees a single linearizable history: no split-brain, because two
  disjoint majorities cannot exist). So 3 members → quorum 2 → tolerate **1**
  loss; 5 → quorum 3 → tolerate **2**; 7 → quorum 4 → tolerate **3**. An **even**
  count never improves tolerance (4 still tolerates only 1, like 3) while adding
  a member that can fail and slowing every write, hence **always odd, almost
  always 3, 5 for large/critical, rarely 7**. Beyond ~5–7, cross-member
  replication latency dominates and write throughput drops.
- **Stacked vs external is a failure-domain choice.** *Stacked* (kubeadm
  default): etcd runs on the same nodes as the apiservers: fewer machines, but
  a node loss removes an apiserver **and** an etcd member together (coupled
  domains). *External*: etcd is its own dedicated cluster, more machines and
  surface, but etcd and apiservers fail independently and etcd can be tuned in
  isolation. 3 stacked control-plane nodes is the right default for most
  clusters; external is for large/high-stakes ones.
- **etcd needs maintenance the apiserver does not.** etcd is an MVCC store: every
  write creates a new **revision**; old revisions accumulate until
  **compaction** discards history below a revision. Compaction frees space
  *logically* but the backend file stays the same size until **defragmentation**
  physically reclaims it. Unbounded growth hits the **space quota**
  (`--quota-backend-bytes`), which trips a **`NOSPACE` alarm** that makes etcd
  **read-only until disarmed**. So an operated etcd has: **auto-compaction on**,
  **periodic defrag (one member at a time)**, **quota set**, and **DB size
  alerted**: none of which the stateless apiserver requires.
- **Restore creates a NEW logical cluster: single-member ≠ full-cluster
  recovery.** A snapshot (`etcdctl snapshot save`) is a consistent copy of the
  keyspace; `snapshot restore` builds a **fresh** etcd data-dir with a **new
  cluster ID**. Therefore: to replace **one** failed member in a still-quorate
  cluster you do **member replace** (`member remove` the dead one, fresh
  data-dir, `member add` + `--initial-cluster-state existing`). You do **not**
  restore a snapshot into it. You restore a snapshot only for **total loss**
  (lost quorum / all members gone), and the result is a new cluster the
  apiservers must be repointed at. Conflating the two is the canonical way to
  turn a recoverable blip into a rebuild.
- **Controller-manager/scheduler HA is just a `Lease`.** They run on every
  control-plane node but only the **leader-elected** one acts (`--leader-elect`
  renews a `coordination.k8s.io/Lease`; on leader loss another acquires it
  within the lease duration). Running them redundantly is safe because
  normally one is active and because the API server rejects stale
  `resourceVersion` writes. The Lease alone does not guarantee a single actor
  (section 6). It is the same declarative
  model applied to the control plane's own coordination ([Part 00
  ch.04](../00-foundations/04-control-plane-deep-dive.md)).
- **etcd trusts certificates, not network position.** Port 2379 listens on
  the control-plane node's address as well as on loopback, so any host that
  can route to that address can open a connection. What stops it is the TLS
  handshake. With `--client-cert-auth=true`, etcd refuses a client that does
  not present a certificate signed by its trusted CA, and
  `--peer-client-cert-auth=true` applies the same rule to members on 2380. A
  firewall or security group decides who can route there. NetworkPolicy is not
  the gate, because Kubernetes leaves its effect on `hostNetwork` pods
  undefined ([Network Policies](https://kubernetes.io/docs/concepts/services-networking/network-policies/)).

The trap to keep in view: **HA is not "more replicas everywhere"; it is "an
odd, correctly-operated etcd quorum, an LB in front of stateless apiservers,
and rehearsed member-level recovery".** Adding a 4th etcd member, defragging all
members at once, restoring a snapshot to fix one dead member, or not knowing
`alarm disarm` are each a way an "HA" cluster takes a *longer* outage than a
single-node one would have. And throughout, remember the Bookstore: its
**Postgres data is in a PVC**, not etcd; an etcd disaster loses *cluster
state* (recoverable from snapshot + GitOps, [Part 08
ch.02](../08-day-2-operations/02-backup-and-dr.md)), never the *application
data*.

## Threats and controls

| Threat | Control in this chapter | Deeper |
|---|---|---|
| I7: clear etcd traffic. A host on the path reads Secrets off etcd traffic, or a client talks to etcd with no certificate. | Peer and client TLS, with client certificates required (`--client-cert-auth`, `--peer-client-cert-auth`). Port 2379 is reached only from control-plane nodes. | 05.04 (the same settings in context); [05.06](../05-security/06-control-plane-and-node-hardening.md) (control-plane flags under kube-bench) |
| A snapshot file gives every Secret value. | Treat each snapshot as a Secret: restricted permissions, and encrypted before it leaves the node (section 4). | 05.04 (encryption at rest); 08.02 (backup and restore) |

The Bookstore threat model holds the first row as I7 in
[`THREAT-MODEL.md`](../examples/bookstore/THREAT-MODEL.md).

## Diagrams

### Diagram A: HA topology: LB → 3 stateless apiservers, odd etcd Raft quorum, workers (Mermaid)

```mermaid
flowchart TB
    clients["kubectl / controllers / kubelets"]
    lb["API load balancer / VIP : :6443<br/>(active-active across apiservers)"]

    subgraph cp["3 control-plane nodes (stacked etcd — kubeadm default)"]
      direction TB
      subgraph cp1["control-plane 1"]
        a1["apiserver (stateless)"]
        cm1["ctrl-mgr (standby)"]
        sc1["scheduler (standby)"]
      end
      subgraph cp2["control-plane 2"]
        a2["apiserver (stateless)"]
        cm2["ctrl-mgr (LEADER)"]
        sc2["scheduler (LEADER)"]
      end
      subgraph cp3["control-plane 3"]
        a3["apiserver (stateless)"]
        cm3["ctrl-mgr (standby)"]
        sc3["scheduler (standby)"]
      end
      subgraph etcdc["etcd cluster (3 members, stacked on the CP nodes)"]
        e1[("etcd member 1")]
        e2[("etcd member 2 — Raft LEADER")]
        e3[("etcd member 3")]
      end
    end

    subgraph etcdq["etcd Raft quorum = floor(3/2)+1 = 2"]
      q["writes commit only when a MAJORITY (2 of 3)<br/>has durably persisted them: single<br/>linearizable history, no split-brain.<br/>Lose 1 -> quorum holds (read+write).<br/>Lose 2 -> quorum lost (no writes)."]
    end

    subgraph workers["worker nodes (Bookstore runs HERE)"]
      w1["kubelet + Bookstore Pods<br/>(catalog/orders/storefront)"]
      w2["kubelet + Postgres StatefulSet<br/>(APP DATA is in the PVC, NOT etcd)"]
    end

    clients --> lb
    lb --> a1 & a2 & a3
    a1 & a2 & a3 -->|"apiserver = the only KUBERNETES component that talks<br/>to etcd; in stacked mode each apiserver uses the etcd<br/>member on its own node (127.0.0.1:2379); the etcd CLUSTER<br/>forwards writes to the leader internally"| etcdc
    e1 --- e2 --- e3
    etcdc -.-> q
    cm2 -. "leader Lease<br/>(coordination.k8s.io)" .-> a2
    a1 & a2 & a3 -->|"watch / bind / reconcile"| w1
    w1 --- w2
```

### Diagram B: etcd member count → quorum / failure tolerance, and the maintenance loop (ASCII)

```
 etcd QUORUM & FAILURE TOLERANCE — always ODD, almost always 3 ──────────────

  members  quorum=floor(n/2)+1  failures tolerated   verdict
  -------   ------------------   ------------------   -----------------------
    1              1                    0             no HA (kind = this)
    3              2                    1             DEFAULT (most clusters)
    4              3                    1             WASTE: == 3 tolerance,
                                                       extra member can fail,
                                                       slower writes
    5              3                    2             large / high-stakes
    6              4                    2             WASTE: == 5 tolerance
    7              4                    3             rare; write latency cost
  -> even N never raises tolerance (majority unchanged) while ADDING a member
     that can fail and SLOWING every commit. Beyond ~5-7, cross-member
     replication latency dominates -> throughput falls. ODD, 3 default.

  WHY: a write commits only on a strict MAJORITY ack. Two disjoint majorities
  cannot exist -> at most one leader -> single linearizable history -> NO
  split-brain. A minority partition CANNOT elect a leader or accept writes.

 etcd MAINTENANCE LOOP (the apiserver needs none of this) ───────────────────

   every write -> new REVISION (MVCC)         keyspace grows unbounded
        |                                          |
        v                                          v
   AUTO-COMPACTION  ── discards history below ──>  space freed LOGICALLY
   (revision or periodic)                          (file size UNCHANGED)
        |                                          |
        v                                          v
   DEFRAG (one member   ── physically reclaims ──> file shrinks; brief
    at a time! blocks)      the freed pages          per-member latency spike
        |
        v   if growth outruns this:
   --quota-backend-bytes hit -> NOSPACE ALARM -> etcd READ-ONLY cluster-wide
        |
        v   recovery: free/compact/defrag THEN  etcdctl alarm disarm
                      (stays read-only until DISARMED, even after space freed)

 RECOVERY DECISION — single member vs total loss (DIFFERENT procedures)
   1 of 3 down, quorum HOLDS  -> MEMBER REPLACE (remove dead, fresh data-dir,
                                  member add, --initial-cluster-state existing)
                                  *** do NOT restore a snapshot here ***
   2 of 3 down, quorum LOST   -> SNAPSHOT RESTORE = a NEW logical cluster
                                  (new cluster ID; repoint apiservers at it)
```

## Hands-on with the Bookstore

**Assumed working directory: the guide repo root (`full-guide/`).** This
chapter adds the **new**
[`examples/bookstore/platform/`](../examples/bookstore/platform/) tree's HA
artefact
[`ha-kind-3cp.yaml`](../examples/bookstore/platform/ha-kind-3cp.yaml): a
**`kind` Cluster config** (a *kind* config object, **not** a Kubernetes API
object: it is validated as well-formed YAML, never `kubectl apply`-ed; the
real artefact is the `kind create cluster --config` command, the same honesty
pattern as the apiserver-level `cluster/` files and
`multicluster/00-two-cluster-topology.yaml`). It modifies **no** canonical
Bookstore manifest, Helm chart, Kustomize overlay, the operator, or any other
`examples/bookstore/**` file: purely additive (the Gateway-vs-Ingress / CNPG /
multicluster precedent).

We will, in order: (0) read the control plane's TLS flags, which changes
nothing in the cluster; (1) talk to etcd with its client certificates; (2) read
the backend size; (3) show that port 2379 refuses a client with no certificate;
(4) show that a snapshot holds Secret values, then delete it; (5) defragment,
and read the quota and alarm mechanics; (6) read the `kube-scheduler` `Lease`.
Sections 0 to 6 run on one control-plane node. Sections 7 to 9 run on three
etcd containers and a one-node kind cluster (steps 7a to 9d, under the heading
Sections 7 to 9, run on three containers). The narrated sections 7 to 9
further down are the heavier variant on three control-plane nodes, and they
are marked not run.

> **The honest HA story (read this first).** Sections 7 to 9 ran on three etcd
> containers and a one-node kind cluster, in a recorded run on a runner. That
> gives a real three-member etcd with a real quorum, real member loss and a
> real restore, and an API server whose etcd fails with it. What these runs
> still cannot show is a real **API load balancer / VIP**, true **machine or
> AZ** failure domains, and the three-control-plane kind cluster, which was not
> run and stays narrated. The restore on a kind node's own etcd static
> Pod does run on kind, because a kind node is built by kubeadm and has
> `/etc/kubernetes/manifests` and `/etc/kubernetes/pki/etcd`: it is
> [Part 19 ch.06][ch1906]. The captured runs in the evidence file
> cover sections 0 to 6 on the lab host and steps 7a to 9d on the runner.

### 0. Read the control plane's TLS flags

The static Pod's command line is etcd's whole configuration. Read it before
any client talks to etcd:

```sh
kubectl -n kube-system get pod -l component=etcd \
  -o jsonpath='{.items[0].spec.containers[0].command}' | tr ',' '\n'
```

The lab's control-plane node is named `sf-pilot-control-plane`, and the output
below is kept verbatim from it. Your node has your cluster's name and address.
Lines the output leaves out are marked `# ...`.

<!-- gate: output -->
```text
["etcd"
"--unsafe-no-fsync=true"
"--advertise-client-urls=https://172.18.0.2:2379"
"--cert-file=/etc/kubernetes/pki/etcd/server.crt"
"--client-cert-auth=true"
# ...
"--listen-client-urls=https://127.0.0.1:2379
https://172.18.0.2:2379"
# ...
"--peer-client-cert-auth=true"
# ...
"--trusted-ca-file=/etc/kubernetes/pki/etcd/ca.crt"
```

Each TLS field is explained where it first appears:

- `--client-cert-auth=true` makes etcd refuse a request that does not carry a
  valid client certificate. The etcd security guide puts it as "requests that
  don't supply a valid client certificate will fail"
  ([etcd security](https://etcd.io/docs/latest/op-guide/security/)).
- `--peer-client-cert-auth=true` applies the same check to the other members,
  which talk on port 2380.
- `--cert-file`, `--key-file` and `--trusted-ca-file` give etcd its server
  certificate, its key, and the CA that signs the client certificates it will
  accept. The `--peer-*` flags do the same for member-to-member traffic.
- `--listen-client-urls` names two addresses: loopback, and the node's own
  address. The second one is what makes port 2379 reachable from other hosts,
  and section 3 tests it.
- `--listen-metrics-urls=http://127.0.0.1:2381` serves metrics and health over
  plain HTTP, on loopback only, so no remote client reaches it.

The Pod also runs with host networking, so etcd listens on the node's address
and not on a Pod address:

```sh
kubectl -n kube-system get pod -l component=etcd \
  -o jsonpath='{.items[0].spec.hostNetwork}{"\n"}'
```

<!-- gate: output -->
```text
true
```

The one flag in the list that must not reach a production cluster is
`--unsafe-no-fsync=true`. kind sets it to make the lab faster. The etcd help
text gives the cost, and the same help text gives the quota default that
section 5 sizes against:

```sh
ETCD_POD=$(kubectl -n kube-system get pod -l component=etcd \
  -o jsonpath='{.items[0].metadata.name}')
kubectl -n kube-system exec "$ETCD_POD" -- etcd --help \
  | grep -A1 -E 'quota-backend-bytes|unsafe-no-fsync'
```

<!-- gate: output -->
```text
  --quota-backend-bytes '0'
    Sets the maximum size (in bytes) that the etcd backend database may consume. Exceeding this triggers an alarm and puts etcd in read-only mode. Set to 0 to use the default 2GiB limit.
--
  --unsafe-no-fsync 'false'
    Disables fsync, unsafe, will cause data loss.
```

The API server is etcd's only client, and its flags name the CA it trusts and
the client certificate it presents:

```sh
kubectl -n kube-system get pod -l component=kube-apiserver \
  -o jsonpath='{.items[0].spec.containers[0].command}' | tr ',' '\n' | grep etcd
```

<!-- gate: output -->
```text
"--etcd-cafile=/etc/kubernetes/pki/etcd/ca.crt"
"--etcd-certfile=/etc/kubernetes/pki/apiserver-etcd-client.crt"
"--etcd-keyfile=/etc/kubernetes/pki/apiserver-etcd-client.key"
"--etcd-servers=https://127.0.0.1:2379"
```

Encryption at rest is a separate flag, and the `grep etcd` above would drop it.
This count looks for the flag by name, so a zero is a real answer:

```sh
kubectl -n kube-system get pod -l component=kube-apiserver \
  -o jsonpath='{.items[0].spec.containers[0].command}' | tr ',' '\n' \
  | grep -c 'encryption-provider-config'
```

<!-- gate: output -->
```text
0
```

No `--encryption-provider-config` is set, so this cluster stores Secrets in
etcd without encryption at rest. Section 4 shows what a backup then holds, and
[05.04](../05-security/04-secrets-and-cluster-hardening.md) covers the fix.

### 1. Talk to etcd: member list, endpoint status, endpoint health

kind runs etcd as a static Pod in `kube-system`, with the control-plane
certificates mounted from `/etc/kubernetes/pki/etcd/`. The Pod's certificates
are the client credentials, so run `etcdctl` inside the Pod with them:

```sh
ETCD_POD=$(kubectl -n kube-system get pod -l component=etcd \
  -o jsonpath='{.items[0].metadata.name}')
etcd() { kubectl -n kube-system exec "$ETCD_POD" -- etcdctl \
  --endpoints=https://127.0.0.1:2379 \
  --cacert=/etc/kubernetes/pki/etcd/ca.crt \
  --cert=/etc/kubernetes/pki/etcd/server.crt \
  --key=/etc/kubernetes/pki/etcd/server.key "$@"; }

etcd member list -w table
etcd endpoint status -w table
etcd endpoint health -w table
```

<!-- gate: output -->
```text
┌─────────────────┬─────────┬────────────────────────┬─────────────────────────┬─────────────────────────┬────────────┐
│       ID        │ STATUS  │          NAME          │       PEER ADDRS        │      CLIENT ADDRS       │ IS LEARNER │
├─────────────────┼─────────┼────────────────────────┼─────────────────────────┼─────────────────────────┼────────────┤
│ e58c878e0e01014 │ started │ sf-pilot-control-plane │ https://172.18.0.2:2380 │ https://172.18.0.2:2379 │      false │
└─────────────────┴─────────┴────────────────────────┴─────────────────────────┴─────────────────────────┴────────────┘
```

<!-- gate: output -->
```text
┌────────────────────────┬─────────────────┬─────────┬─────────────────┬─────────┬────────┬───────────────────────┬────────┬───────────┬────────────┬───────────┬────────────┬────────────────────┬────────┬──────────────────────────┬───────────────────┐
│        ENDPOINT        │       ID        │ VERSION │ STORAGE VERSION │ DB SIZE │ IN USE │ PERCENTAGE NOT IN USE │ QUOTA  │ IS LEADER │ IS LEARNER │ RAFT TERM │ RAFT INDEX │ RAFT APPLIED INDEX │ ERRORS │ DOWNGRADE TARGET VERSION │ DOWNGRADE ENABLED │
├────────────────────────┼─────────────────┼─────────┼─────────────────┼─────────┼────────┼───────────────────────┼────────┼───────────┼────────────┼───────────┼────────────┼────────────────────┼────────┼──────────────────────────┼───────────────────┤
│ https://127.0.0.1:2379 │ e58c878e0e01014 │   3.7.0 │           3.7.0 │   49 MB │  12 MB │                   76% │ 2.1 GB │      true │      false │         3 │     151715 │             151715 │        │                          │             false │
└────────────────────────┴─────────────────┴─────────┴─────────────────┴─────────┴────────┴───────────────────────┴────────┴───────────┴────────────┴───────────┴────────────┴────────────────────┴────────┴──────────────────────────┴───────────────────┘
```

<!-- gate: output -->
```text
┌────────────────────────┬────────┬─────────────┬───────┐
│        ENDPOINT        │ HEALTH │    TOOK     │ ERROR │
├────────────────────────┼────────┼─────────────┼───────┤
│ https://127.0.0.1:2379 │   true │ 13.931169ms │       │
└────────────────────────┴────────┴─────────────┴───────┘
```

`member list` shows one member, `endpoint status` shows the leader and the
quota, and `endpoint health` is the heartbeat. The quota column reads 2.1 GB,
which is the 2 GiB default from section 0. Three-member clusters add rows; the
commands are the same.

### 2. Backend DB size: the number you alert on

The backend file only grows until you compact and defragment. Read its size,
its live data, and its quota:

```sh
etcd endpoint status -w json | python3 -m json.tool \
  | grep -E '"dbSize|"dbSizeInUse|"dbSizeQuota'
etcd alarm list
```

<!-- gate: output -->
```text
            "dbSize": 48664576,
            "dbSizeInUse": 12152832,
            "dbSizeQuota": 2147483648,
```

`dbSize` is the file on disk, and `dbSizeInUse` is the live data. In the first
read, 48.7 MB sat on disk with 12.2 MB live, so most of the file was free
space that defragmentation can return (section 5). `etcd alarm list` prints
nothing when no alarm is set. An alarm that is set is the first thing to check
during an outage.

### 3. Who can reach 2379, and what a client without a certificate gets

Port 2379 answers on the node's address, as section 0 showed. Any Pod on the
cluster network can route to that address, so the question is what the port
asks of its caller. This probe is a restricted Pod on the control-plane node,
where etcd runs. It calls the member's health endpoint with no client
certificate. Save the manifest as `etcd-probe.yaml`:

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: etcd-probe
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: etcd-probe
  namespace: etcd-probe
automountServiceAccountToken: false
---
apiVersion: v1
kind: Pod
metadata:
  name: etcd-probe
  namespace: etcd-probe
spec:
  automountServiceAccountToken: false
  serviceAccountName: etcd-probe
  restartPolicy: Never
  nodeSelector:
    node-role.kubernetes.io/control-plane: ""
  tolerations:
    - key: node-role.kubernetes.io/control-plane
      operator: Exists
      effect: NoSchedule
  securityContext:
    runAsNonRoot: true
    runAsUser: 100                  # curl_user, declared by the image
    runAsGroup: 101                 # curl_group
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: probe
      # curlimages/curl:8.23.0, index digest
      image: curlimages/curl@sha256:3fb7e13e5d179a845c97d78204f3f1064d1907037f26a3ebf91710571151fd93
      imagePullPolicy: IfNotPresent
      command: ["curl"]
      args:
        - --silent
        - --show-error
        - --insecure                # skips server verification on purpose
        - https://$(HOST_IP):2379/health
      env:
        - name: HOST_IP
          valueFrom:
            fieldRef:
              fieldPath: status.hostIP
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
          memory: 64Mi
      volumeMounts:
        - name: tmp
          mountPath: /tmp
  volumes:
    - name: tmp
      emptyDir: {}
```

The probe runs as `curl_user` (UID 100, GID 101), the user the image declares,
so the numeric IDs match the image, as the
[baseline](../01-core-workloads/01-pods.md#baseline-run-as) asks. The
`nodeSelector` and toleration place it on a control-plane node, so
`status.hostIP` is that node's address.

`--insecure` is deliberate. The probe does not hold the etcd CA, so without
the flag curl would stop at the server-certificate check and never reach the
client-certificate check. The failure below is the result this step is after.
Never use `--insecure` with a real client.

Apply it, wait for it to fail, and read the log:

```sh
kubectl apply -f etcd-probe.yaml
kubectl -n etcd-probe wait --for=jsonpath='{.status.phase}'=Failed \
  pod/etcd-probe --timeout=240s
kubectl -n etcd-probe logs pod/etcd-probe
```

<!-- gate: output -->
```text
curl: (55) OpenSSL SSL_read: OpenSSL/3.5.9: error:0A00045C:SSL routines::tlsv13 alert certificate required, errno 0
```

The server answered the handshake and refused it, because the probe presented
no certificate. The container exited with code 55. The same endpoint answers a
client that holds the control-plane certificates, as section 1 showed.

NetworkPolicy does not close this gap. The Kubernetes docs leave its effect on
`hostNetwork` pods undefined: the network plugin may or may not apply policy
to them ([Network Policies](https://kubernetes.io/docs/concepts/services-networking/network-policies/)).
etcd runs with host networking, so a policy written for it may or may not
apply. Limit port 2379 with the node firewall or the security group, to the
control-plane nodes. The kubeadm port table lists 2379 as the etcd client API
on control-plane nodes ([ports and protocols](https://kubernetes.io/docs/reference/networking/ports-and-protocols/)).
Keep the TLS check as the control that does not depend on the network, and rerun
this probe after any network change.

### 4. The backup holds your Secrets

A snapshot is a copy of the whole keyspace, and Secrets are objects in it. Test
that with a canary value. Store it in a Secret:

```sh
kubectl -n etcd-probe create secret generic etcd-canary \
  --from-literal=token=canary-7f3a9c2e
```

<!-- gate: output -->
```text
secret/etcd-canary created
```

Take a snapshot inside the etcd container. The lab's first attempt ran this
through `kubectl exec`, and the API server dropped the stream after twenty
seconds with `keepalive ping failed to receive ACK within timeout`, because the
lab was overloaded. The command below runs the same save through the node's
container runtime. It worked, and it is the form the captured output came from.
Replace `kind-control-plane` with your node's name in the copy step:

```sh
docker exec kind-control-plane sh -c 'crictl exec \
  $(crictl ps -q --name etcd | head -1) etcdctl \
  --endpoints=https://127.0.0.1:2379 \
  --cacert=/etc/kubernetes/pki/etcd/ca.crt \
  --cert=/etc/kubernetes/pki/etcd/server.crt \
  --key=/etc/kubernetes/pki/etcd/server.key \
  snapshot save /var/lib/etcd/etcd-canary.db'
docker cp kind-control-plane:/var/lib/etcd/etcd-canary.db ./etcd-canary.db
ls -l ./etcd-canary.db | awk '{print "snapshot bytes:", $5}'
grep -a -c 'canary-7f3a9c2e' ./etcd-canary.db
```

<!-- gate: output -->
```text
{"level":"info","ts":"2026-10-31T05:03:42.810201Z","caller":"snapshot/v3_snapshot.go:121","msg":"saved","path":"/var/lib/etcd/etcd-canary.db"}
Snapshot saved at /var/lib/etcd/etcd-canary.db
Server version 3.7.0
```

<!-- gate: output -->
```text
snapshot bytes: 48664608
```

<!-- gate: output -->
```text
1
```

The count is 1: the canary value sits in the snapshot in plain text. Section 0
showed that nothing encrypts Secrets in this cluster, so the backup is a
Secret store. Anyone who can read the file reads every Secret in it. Treat each
snapshot as a credential: restrict who reads it, store it encrypted outside the
node, and turn on encryption at rest
([05.04](../05-security/04-secrets-and-cluster-hardening.md)) so the file holds
ciphertext. The backup procedure is in
[Part 08 ch.02](../08-day-2-operations/02-backup-and-dr.md).

Only one subcommand in `etcdctl snapshot` writes a snapshot, and etcd 3.6 and
later restore one only with `etcdutl`. The lab's etcd 3.7.0 lists `save` alone:

<!-- gate: output -->
```text
Available Commands:
  save        Stores an etcd node backend snapshot to a given file
```

The etcd recovery guide says: "For v3.6 and later, users can only use etcdctl
to take the data to a snapshot, but use etcdutl to restore data"
([etcd recovery](https://etcd.io/docs/latest/op-guide/recovery/)).

The snapshot now sits in two places outside etcd: the node's etcd data
directory and your working directory. Delete both copies, then the canary
Secret with its namespace:

```sh
rm -f ./etcd-canary.db
docker exec kind-control-plane rm -f /var/lib/etcd/etcd-canary.db
kubectl delete namespace etcd-probe
```

Protecting the copy you keep is advice here, and the lab did not run it. Mode
`0600` keeps other local users off the file. It does nothing for a copy that
leaves the node, so the protection that matters is encryption at rest for the
Secrets the snapshot holds, plus a store that only the backup role can read.


### 5. Compaction, defragmentation, the space quota and the NOSPACE alarm

**Compaction** discards MVCC history below a revision. The Kubernetes
apiserver auto-compacts by default, every `--etcd-compaction-interval`
(`5m0s`), but compaction frees space *logically only*. **Defragmentation**
physically rewrites the backend file to reclaim it, and it **blocks the
member it runs on** (it holds the backend while rewriting), so it is done
**one member at a time**, off-peak, **and the current Raft leader LAST**:
defragging the leader stops it long enough to trigger a leader **re-election**
(a cluster-wide write blip), so you defrag every follower first and the leader
last (by which point its load has moved):

```sh
# Manual compaction to a revision (apiserver does this automatically; shown for
# the mechanism). Get the current revision, compact below it:
REV=$(etcd endpoint status -w json | python3 -c 'import sys,json;print(json.load(sys.stdin)[0]["Status"]["header"]["revision"])')
etcd compact "$REV"
#   compacted revision <REV>   (history below REV gone; dbSize UNCHANGED yet)

# Identify the current LEADER so we defrag it LAST (its stop-the-world window
# would otherwise force a leader re-election mid-maintenance):
etcd endpoint status --cluster -w table        # the row with IS LEADER = true
LEADER_EP=$(etcd endpoint status --cluster -w json \
  | python3 -c 'import sys,json; print(next(e["Endpoint"] for e in json.load(sys.stdin) if e["Status"]["leader"]==e["Status"]["header"]["member_id"]))')

# DEFRAG — ONE MEMBER AT A TIME, FOLLOWERS FIRST, LEADER LAST. Per-endpoint,
# never --cluster all-at-once (a production script defers $LEADER_EP exactly so):
# The etcd() helper from section 1 fixes --endpoints to this node's member, so
# the per-member calls use a helper that takes the endpoint as its first
# argument. Passing --endpoints to etcd() would add a second endpoint, not
# replace the first.
etcd_ep() { ep="$1"; shift; kubectl -n kube-system exec "$ETCD_POD" -- etcdctl \
  --endpoints="$ep" \
  --cacert=/etc/kubernetes/pki/etcd/ca.crt \
  --cert=/etc/kubernetes/pki/etcd/server.crt \
  --key=/etc/kubernetes/pki/etcd/server.key "$@"; }

EPS=$(etcd member list -w json | python3 -c 'import sys,json;print(" ".join(m["clientURLs"][0] for m in json.load(sys.stdin)["members"]))')
for EP in $EPS; do
  [ "$EP" = "$LEADER_EP" ] && continue        # skip the leader on this pass
  echo "defrag follower $EP (blocks THIS member only; brief latency spike)"
  etcd_ep "$EP" defrag
  sleep 5      # let it settle before the next member (never simultaneous)
done
echo "defrag LEADER $LEADER_EP LAST (its load has moved; minimal re-election risk)"
etcd_ep "$LEADER_EP" defrag
etcd endpoint status --cluster -w json | python3 -m json.tool | grep -E '"dbSize"|"dbSizeInUse"'
#   dbSize now ≈ dbSizeInUse -> the fragmentation was physically reclaimed.
```

Before the loop runs on a live cluster, check its helper with a read-only
call against the one member. The lab did not repeat the defragmentation,
which had timed out on this overloaded cluster:

```sh
etcd_ep "$LEADER_EP" endpoint status -w table
```

<!-- gate: output -->
```text
┌─────────────────────────┬─────────────────┬─────────┬─────────────────┬─────────┬────────┬───────────────────────┬────────┬───────────┬────────────┬───────────┬────────────┬────────────────────┬────────┬──────────────────────────┬───────────────────┐
│        ENDPOINT         │       ID        │ VERSION │ STORAGE VERSION │ DB SIZE │ IN USE │ PERCENTAGE NOT IN USE │ QUOTA  │ IS LEADER │ IS LEARNER │ RAFT TERM │ RAFT INDEX │ RAFT APPLIED INDEX │ ERRORS │ DOWNGRADE TARGET VERSION │ DOWNGRADE ENABLED │
├─────────────────────────┼─────────────────┼─────────┼─────────────────┼─────────┼────────┼───────────────────────┼────────┼───────────┼────────────┼───────────┼────────────┼────────────────────┼────────┼──────────────────────────┼───────────────────┤
│ https://172.18.0.2:2379 │ e58c878e0e01014 │   3.7.0 │           3.7.0 │   49 MB │  15 MB │                   70% │ 2.1 GB │      true │      false │         4 │     167150 │             167150 │        │                          │             false │
└─────────────────────────┴─────────────────┴─────────┴─────────────────┴─────────┴────────┴───────────────────────┴────────┴───────────┴────────────┴───────────┴────────────┴────────────────────┴────────┴──────────────────────────┴───────────────────┘
```

The helper sends each call to the endpoint named on its own command line, so
the loop reaches each member in turn and never the one the helper was built
with.

The lab did not run the manual compaction: the API server already compacts
every five minutes, and a second compaction adds nothing. The lab did read the
fragmentation before it tried a defrag:

<!-- gate: output -->
```text
            "dbSize": 48664576,
            "dbSizeInUse": 8335360,
            "dbSizeQuota": 2147483648,
```

The file is 48.7 MB and 8.3 MB of it is live, so defragmentation has about
40 MB to return. On this one-member cluster the loop above has no followers
and defragments only the leader. The lab's defrag did not finish. The client
gave up after five seconds, while the API server was overloaded:

<!-- gate: output -->
```text
Failed to defragment etcd member[https://127.0.0.1:2379]. took 5.006531169s. (context deadline exceeded)
```

A second attempt, through the node's runtime, found the etcd container had
restarted, so the lab has no defrag result to show. Run the loop on a quiet
cluster and expect `dbSizeInUse` to stay the same while `dbSize` falls.

> **The `NOSPACE` alarm: the classic etcd outage, and its recovery.** etcd is
> started with **`--quota-backend-bytes`**. Left at `0`, it uses etcd's built-in
> 2 GiB quota; the endpoint status in section 2 reports it as `dbSizeQuota`.
> Set it explicitly for your cluster. If the backend exceeds the quota, etcd
> raises a **`NOSPACE` alarm** and
> rejects **all writes cluster-wide** (reads still work), and **stays
> read-only even after you free space**, until you explicitly **disarm** it.
> The recovery, in order: `etcd alarm list` (see `NOSPACE`) → free space
> (compact to a recent revision → defrag every member, one at a time,
> followers first and the leader last) →
> **`etcd alarm disarm`** → verify writes resume (`etcd endpoint status`
> healthy, `etcd alarm list` empty). Skipping the **disarm** is why a
> "disk-full → cleared the disk" incident *stays* an outage. On kind you can
> see the knob and the (empty) alarm list; deliberately filling etcd to trip it
> is destructive and is **described, not run**, here: the exact precedent of
> [Part 08 ch.02](../08-day-2-operations/02-backup-and-dr.md)'s narrated
> destructive sequences. A single-member run of this recovery, with the
> output of each step, is in
> [19.05](../19-running-kubernetes-yourself/05-control-plane-failure-drills.md).

**Auto-compaction** is the prevention: etcd's `--auto-compaction-mode` is
`periodic` (e.g. retain `1h` of history) or `revision` (retain the last `N`
revisions); the Kubernetes apiserver additionally compacts on its own interval.
You set it once at etcd start; you still **defrag on a schedule** (compaction
without defrag never shrinks the file) and **alert on `dbSize`**.

### 6. Component leader election: the `Lease`

controller-manager and scheduler run on all 3 control-plane nodes but normally
one of each is active (the Lease holder), holding a `coordination.k8s.io/Lease`
it renews (`--leader-elect`, [Part 00
ch.04](../00-foundations/04-control-plane-deep-dive.md)). See the note below
the block for why this is "normally". Inspect it:

```sh
kubectl -n kube-system get lease kube-scheduler kube-controller-manager
#   NAME                      HOLDER                              AGE
#   kube-scheduler            bookstore-ha-control-plane2_<UUID>  ...
#   kube-controller-manager   bookstore-ha-control-plane_<UUID>   ...
kubectl -n kube-system get lease kube-scheduler -o jsonpath='{.spec.holderIdentity}{"\n"}'
kubectl -n kube-system get lease kube-scheduler \
  -o jsonpath='{.spec.renewTime} (renews every {.spec.leaseDurationSeconds}s){"\n"}'
# Normally only the HOLDER schedules. If that node dies, another scheduler
# acquires the Lease after leaseDurationSeconds and takes over, with no config
# beyond --leader-elect. Two active holders are unlikely, not impossible: see
# the note below the block for what keeps running 3 safe.
```

A Lease makes two active holders unlikely. It does not rule them out. A holder
that is paused for longer than `leaseDurationSeconds` (a garbage-collection
pause, a frozen node, a partition) only finds out it lost the Lease when it
next tries to renew, and it can act in that gap after another replica took
over. The client-go `leaderelection` package says so in its package comment:
"This implementation does not guarantee that only one client is acting as a
leader (a.k.a. fencing)." What makes redundant controllers safe is the API
server, not the Lease. For writes that carry a `resourceVersion` (a PUT, or a
conditional PATCH), an update with a stale `resourceVersion` is rejected with
`409 Conflict` ([API
concepts](https://kubernetes.io/docs/reference/using-api/api-concepts/)).
Unconditional patches and creates carry no such check, so they rely on
idempotent reconciliation: controllers that write level-triggered state
converge when two of them act briefly. Work outside the API server (cloud
calls, an external database) is not covered. It needs its own fencing token
or a conditional write.

The lab's single control-plane node holds both leases. The output is:

<!-- gate: output -->
```text
NAME                      HOLDER                                                        AGE
kube-scheduler            sf-pilot-control-plane_c31bbbd1-ae69-4a7f-9fd6-47d8c1e2256f   14h
kube-controller-manager   sf-pilot-control-plane_6a0f2bb1-06cd-4c17-8509-2d7857d9cee4   14h
```

The lease lasts 15 seconds unless its holder renews it, so a dead holder is
replaced within that window.

### Sections 7 to 9, run on three containers

Sections 0 to 6 ran on one control-plane kind node. Sections 7 to 9 need more
than one etcd member, so this part runs them on containers instead. Three
etcd members run as plain containers on one Docker network. A kind cluster
with one control-plane node then uses those three as its external etcd, so
the API server's side of each failure can be read. Everything in this part is
a captured run of the
[script](../examples/security-lab/labs/11-08-quorum.sh), steps 7a to 9d. The
narrated sections 7 to 9 after it stay as the heavier variant that needs
three control-plane nodes.

Why containers: a three-control-plane kind cluster runs three full node
containers, each with its own kubelet and static Pods. The etcd drills do not
need a kubelet or an API server per member, so each member here is one etcd
container.

The script creates three containers named `p11-08-etcd1` to `p11-08-etcd3` on
the Docker network `kind`, one kind cluster named `p11-08-ext`, and a
temporary directory. It removes all of them when it exits. It needs the
network only to pull the etcd image and the kind node image.

The Pod baseline of [01.01](../01-core-workloads/01-pods.md) has no Pod to
apply to here, so each etcd container gets the Docker form of the same
controls: a non-root user (the script uses the UID and GID of the person who
runs it, 1001:1001 in the recorded run, and exits if that is root), a
read-only root filesystem, all capabilities dropped, `no-new-privileges`, a
384 MiB memory limit and a limit of 512 processes. No seccomp option is
passed, so Docker's default profile applies. etcd runs with
`--unsafe-no-fsync`, which skips the fsync on each write. That is safe only for
a cluster you throw away, and this one is removed in step 9d.

Where it ran: the recorded run did not run on the lab host. The lab host was
full at each start, so the script ran on a GitHub-hosted runner with 4 vCPU
and about 16 GiB of memory (run 48882401940, attempt 1; the header of the
evidence file has the details). Every footprint number in step 9c is the
runner's. The narrated three-control-plane kind cluster was not created in
any run.

What you need: a Linux host, because the script uses GNU `date` for
millisecond timestamps and reads `/proc/pressure/memory` in step 9c (the
recorded run used Ubuntu 26.04). Docker must be on the same machine as your
shell, because the script bind-mounts its certificate and data directories.
Also kind, kubectl, jq, openssl and python3 with PyYAML. Run it only on a
machine you own, because it creates containers and a kind cluster. The
recorded run used kind v0.33.0 and kubectl v1.37.2. The node image is pinned
by digest, but other kind releases were not tried. From the `full-guide`
directory, run:

```sh
bash examples/security-lab/labs/11-08-quorum.sh
```

The script keeps its temporary directory under `$LAB_WORK` if you set it, and
under `$TMPDIR` otherwise (`/tmp` if that is unset). That directory is
bind-mounted into the etcd containers, so it must be on the filesystem of the
machine that runs the Docker engine.

The `etcdctl` helper: the script defines `etcdctl` as a shell function near
its top. The function runs `etcdctl` with `docker exec` inside one member
container, `p11-08-etcd1` at first and a surviving member after a fault. It
sets `ETCDCTL_ENDPOINTS` to all three members, unless the variable `EP` names
one endpoint, and it sets `ETCDCTL_CACERT`, `ETCDCTL_CERT` and `ETCDCTL_KEY`
to the CA and client certificate from step 7a. etcd writes JSON log lines to
stderr, and the function drops the info and warn lines, so the tables and
errors stay readable. Every `etcdctl` line below means this function.
`etcdutl` works on files, so the script runs it in a throwaway container of
the same image.

The commands in the steps are the script's own. Variables such as `$work`
(the temporary directory), `$NET`, `$IMG`, `$HARDEN`, `$IC` (the initial
cluster string) and `$TOKEN` are set at its top.

#### 7a. A CA and a certificate per member

The script makes a small CA with openssl, then a certificate for each member
name. The loop covers four names, and the run used three of them, so the
fourth certificate is a spare. Each certificate is valid for two days, which
is enough for one run.

```sh
cd "$work/pki"
openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out ca.key 2>/dev/null
openssl req -x509 -new -key ca.key -sha256 -days 2 -subj "/CN=p11-08-etcd-ca" -out ca.crt
for n in p11-08-etcd1 p11-08-etcd2 p11-08-etcd3 p11-08-etcd4; do
  openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out $n.key 2>/dev/null
  openssl req -new -key $n.key -subj "/CN=$n" -out $n.csr
  openssl x509 -req -in $n.csr -CA ca.crt -CAkey ca.key -CAcreateserial -days 2 -sha256 \
    -extfile <(printf 'subjectAltName=DNS:%s,DNS:localhost,IP:127.0.0.1\nextendedKeyUsage=serverAuth,clientAuth\n' $n) -out $n.crt 2>/dev/null
done
openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out client.key 2>/dev/null
openssl req -new -key client.key -subj "/CN=p11-08-client" -out client.csr
openssl x509 -req -in client.csr -CA ca.crt -CAkey ca.key -CAcreateserial -days 2 -sha256 \
  -extfile <(printf 'extendedKeyUsage=clientAuth\n') -out client.crt 2>/dev/null
ls *.crt
openssl x509 -in p11-08-etcd1.crt -noout -subject -ext subjectAltName,extendedKeyUsage
```

<!-- gate: output -->
```text
ca.crt
client.crt
p11-08-etcd1.crt
p11-08-etcd2.crt
p11-08-etcd3.crt
p11-08-etcd4.crt
subject=CN=p11-08-etcd1
X509v3 Subject Alternative Name: 
    DNS:p11-08-etcd1, DNS:localhost, IP Address:127.0.0.1
X509v3 Extended Key Usage: 
    TLS Web Server Authentication, TLS Web Client Authentication
```

Each member certificate carries its member name in the subject and in the
subjectAltName, so a peer or a client connecting to
`https://p11-08-etcd1:2379` can check the name. openssl prints the two usages
as TLS Web Server Authentication (serverAuth) and TLS Web Client
Authentication (clientAuth). A member answers clients as a server and
contacts its peers as a client, so both usages are on each certificate. What a
client without a certificate gets is in section 3, and is not repeated here.

#### 7b. Three members on one network

The image is `registry.k8s.io/etcd:3.7.0-0`. The script pins it by digest, and
the transcript shortens the digest. The first lines print the image, the
hardening flags and the initial cluster string that every member gets.

```sh
docker pull --quiet "$IMG" | sed -E 's#@sha256:[0-9a-f]{12}[0-9a-f]*#@sha256:...#'
echo "$HARDEN"
echo "$IC"
```

<!-- gate: output -->
```text
registry.k8s.io/etcd:3.7.0-0@sha256:...
--user 1001:1001 --read-only --cap-drop ALL --security-opt no-new-privileges --memory 384m --pids-limit 512
p11-08-etcd1=https://p11-08-etcd1:2380,p11-08-etcd2=https://p11-08-etcd2:2380,p11-08-etcd3=https://p11-08-etcd3:2380
```

The loop starts one container per member. Each has its own data directory, the
same token and the same `--initial-cluster` list. The TLS flags follow the
pattern of section 0 and are not explained again.

```sh
for n in 1 2 3; do
  mkdir -p "$work/data/p11-08-etcd$n"
  docker run -d --name p11-08-etcd$n --network "$NET" $HARDEN \
    -v "$work/pki:/pki:ro" -v "$work/data/p11-08-etcd$n:/data" "$IMG" \
    /usr/local/bin/etcd --name p11-08-etcd$n --data-dir /data/etcd \
    --listen-client-urls https://0.0.0.0:2379 --advertise-client-urls https://p11-08-etcd$n:2379 \
    --listen-peer-urls https://0.0.0.0:2380 --initial-advertise-peer-urls https://p11-08-etcd$n:2380 \
    --initial-cluster "$IC" --initial-cluster-state new --initial-cluster-token "$TOKEN" \
    --client-cert-auth --trusted-ca-file /pki/ca.crt --cert-file /pki/p11-08-etcd$n.crt --key-file /pki/p11-08-etcd$n.key \
    --peer-client-cert-auth --peer-trusted-ca-file /pki/ca.crt --peer-cert-file /pki/p11-08-etcd$n.crt --peer-key-file /pki/p11-08-etcd$n.key \
    --unsafe-no-fsync >/dev/null
done
```

`--initial-cluster-state new` says this is a new cluster. The token keeps this
cluster apart from any other with the same member names. `--unsafe-no-fsync` is
the flag described above.

```sh
docker ps --filter name=p11-08-etcd --format 'table {{.Names}}\t{{.Image}}\t{{.Status}}' | sed -E 's#@sha256:[0-9a-f]{12}[0-9a-f]*#@sha256:...#'
```

<!-- gate: output -->
```text
NAMES          IMAGE                          STATUS
p11-08-etcd3   registry.k8s.io/etcd:3.7.0-0   Up Less than a second
p11-08-etcd2   registry.k8s.io/etcd:3.7.0-0   Up Less than a second
p11-08-etcd1   registry.k8s.io/etcd:3.7.0-0   Up Less than a second
```

Now the three members are checked with the helper.

```sh
etcdctl member list -w table
etcdctl endpoint status -w table
etcdctl endpoint health -w table
```

<!-- gate: output -->
```text
┌──────────────────┬─────────┬──────────────┬───────────────────────────┬───────────────────────────┬────────────┐
│        ID        │ STATUS  │     NAME     │        PEER ADDRS         │       CLIENT ADDRS        │ IS LEARNER │
├──────────────────┼─────────┼──────────────┼───────────────────────────┼───────────────────────────┼────────────┤
│ 9352d74dd5ab583d │ started │ p11-08-etcd2 │ https://p11-08-etcd2:2380 │ https://p11-08-etcd2:2379 │      false │
│ cfc001ecfd39a8b6 │ started │ p11-08-etcd3 │ https://p11-08-etcd3:2380 │ https://p11-08-etcd3:2379 │      false │
│ d00bd95273ae2c96 │ started │ p11-08-etcd1 │ https://p11-08-etcd1:2380 │ https://p11-08-etcd1:2379 │      false │
└──────────────────┴─────────┴──────────────┴───────────────────────────┴───────────────────────────┴────────────┘
┌───────────────────────────┬──────────────────┬─────────┬─────────────────┬─────────┬────────┬───────────────────────┬────────┬───────────┬────────────┬───────────┬────────────┬────────────────────┬────────┬──────────────────────────┬───────────────────┐
│         ENDPOINT          │        ID        │ VERSION │ STORAGE VERSION │ DB SIZE │ IN USE │ PERCENTAGE NOT IN USE │ QUOTA  │ IS LEADER │ IS LEARNER │ RAFT TERM │ RAFT INDEX │ RAFT APPLIED INDEX │ ERRORS │ DOWNGRADE TARGET VERSION │ DOWNGRADE ENABLED │
├───────────────────────────┼──────────────────┼─────────┼─────────────────┼─────────┼────────┼───────────────────────┼────────┼───────────┼────────────┼───────────┼────────────┼────────────────────┼────────┼──────────────────────────┼───────────────────┤
│ https://p11-08-etcd1:2379 │ d00bd95273ae2c96 │   3.7.0 │           3.7.0 │   25 kB │  25 kB │                    0% │ 2.1 GB │      true │      false │         2 │          9 │                  9 │        │                          │             false │
│ https://p11-08-etcd2:2379 │ 9352d74dd5ab583d │   3.7.0 │           3.7.0 │   20 kB │  20 kB │                    0% │ 2.1 GB │     false │      false │         2 │          9 │                  9 │        │                          │             false │
│ https://p11-08-etcd3:2379 │ cfc001ecfd39a8b6 │   3.7.0 │           3.7.0 │   37 kB │  25 kB │                   34% │ 2.1 GB │     false │      false │         2 │          9 │                  9 │        │                          │             false │
└───────────────────────────┴──────────────────┴─────────┴─────────────────┴─────────┴────────┴───────────────────────┴────────┴───────────┴────────────┴───────────┴────────────┴────────────────────┴────────┴──────────────────────────┴───────────────────┘
┌───────────────────────────┬────────┬─────────────┬───────┐
│         ENDPOINT          │ HEALTH │    TOOK     │ ERROR │
├───────────────────────────┼────────┼─────────────┼───────┤
│ https://p11-08-etcd1:2379 │   true │  8.737499ms │       │
│ https://p11-08-etcd2:2379 │   true │  8.716252ms │       │
│ https://p11-08-etcd3:2379 │   true │ 11.018793ms │       │
└───────────────────────────┴────────┴─────────────┴───────┘
```

All three members are `started`, none is a learner, and the leader is
`p11-08-etcd1` at raft term 2. The three raft indexes are 9, so the members
agree. The three health rows are `true`.

Two keys are written next. The section 7d snapshot and the section 9b restore
check them later.

```sh
etcdctl put /demo/row survives-member-loss
etcdctl put /demo/before-snapshot yes
etcdctl get /demo/ --prefix
```

<!-- gate: output -->
```text
OK
OK
/demo/before-snapshot
yes
/demo/row
survives-member-loss
```

#### 7c. The API server on external etcd

The kind node is built by kubeadm, as usual. The one change is a kubeadm patch
that points the API server at the three containers as external etcd
([kubeadm HA with external etcd][kubeadm-ha]), in place of a local etcd.
kubeadm accepts `etcd.local` or `etcd.external`, not both, so the node has no
local etcd section, and that also means the node's own etcd flags (such as the
fsync one) are out of reach. kubeadm 1.37.0 defaults to etcd 3.7.0-0 ([kubeadm
constants][kubeadm-constants]), the tag these containers run. The script
writes the patch, adds it to the kind config of the lab's one-node cluster,
and prints it with `cat`. The output below is captured output of that `cat`,
not a manifest to apply.

```sh
cat "$work/etcd-external-patch.yaml"
```

<!-- gate: output -->
```text
apiVersion: kubeadm.k8s.io/v1beta4
kind: ClusterConfiguration
etcd:
  external:
    endpoints:
      - https://p11-08-etcd1:2379
      - https://p11-08-etcd2:2379
      - https://p11-08-etcd3:2379
    caFile: /etc/kubernetes/etcd-client/ca.crt
    certFile: /etc/kubernetes/etcd-client/client.crt
    keyFile: /etc/kubernetes/etcd-client/client.key
```

The three `/etc/kubernetes/etcd-client` paths are inside the kind node. The
script mounts a read-only directory there that holds the CA and the client
certificate and key from step 7a, and no member key. Then it creates the kind
cluster:

```sh
kind create cluster --name "$CLUSTER" --config "$work/kind.yaml" --kubeconfig "$work/kubeconfig" --wait 180s 2>&1 | grep -E '^ ✓|^Set kubectl' 
```

<!-- gate: output -->
```text
 ✓ Ensuring node image (kindest/node:v1.37.0) 🖼️
 ✓ Preparing nodes 📦 
 ✓ Writing configuration 📜
 ✓ Starting control-plane 🕹️
 ✓ Installing CNI 🔌
 ✓ Installing StorageClass 💾
 ✓ Waiting ≤ 3m0s for control-plane = Ready ⏳
Set kubectl context to "kind-p11-08-ext"
```

The check marks are kind's own progress lines. grep keeps only those and the
context line. Then the script checks the node, the etcd Pods and the flags the
API server runs with:

```sh
kubectl config current-context
kubectl get nodes
kubectl -n kube-system get pods -l component=etcd
kubectl -n kube-system get pod -l component=kube-apiserver -o yaml | grep -E 'etcd-(servers|cafile|certfile|keyfile)'
```

<!-- gate: output -->
```text
kind-p11-08-ext
NAME                       STATUS   ROLES           AGE   VERSION
p11-08-ext-control-plane   Ready    control-plane   22s   v1.37.0
No resources found in kube-system namespace.
      - --etcd-cafile=/etc/kubernetes/etcd-client/ca.crt
      - --etcd-certfile=/etc/kubernetes/etcd-client/client.crt
      - --etcd-keyfile=/etc/kubernetes/etcd-client/client.key
      - --etcd-servers=https://p11-08-etcd1:2379,https://p11-08-etcd2:2379,https://p11-08-etcd3:2379
```

The node is `Ready` at v1.37.0. `kube-system` has no etcd Pod, because etcd is
the three containers and not a static Pod on the node. The last four lines are
the API server's flags: `--etcd-servers` names the three members, and the other
three flags name the client files.

A namespace goes through the API server into etcd. The script labels it
`restricted` and reads its key directly from etcd:

```sh
kubectl create namespace p11-08-before-snapshot
kubectl label namespace p11-08-before-snapshot pod-security.kubernetes.io/enforce=restricted
etcdctl get /registry/namespaces/p11-08-before-snapshot --keys-only
etcdctl get /registry/ --prefix --keys-only | grep -c .
```

<!-- gate: output -->
```text
namespace/p11-08-before-snapshot created
namespace/p11-08-before-snapshot labeled
/registry/namespaces/p11-08-before-snapshot

353
```

The key is `/registry/namespaces/p11-08-before-snapshot`, and the blank line
after it is part of what `--keys-only` prints. The count of `/registry` keys
in this run was 353. Your count will differ.

#### 7d. A snapshot to restore later

The snapshot is taken from one member's endpoint, with `etcdctl`. It is
written to `/data` in that member's container, which is the member's
bind-mounted data directory. The script copies the file out of that directory
and reads its status with `etcdutl`, which works on files.

```sh
EP=https://p11-08-etcd1:2379 etcdctl snapshot save /data/backup.db
cp "$work/data/p11-08-etcd1/backup.db" "$work/backup.db"
MEMBER=p11-08-etcd1 etcdutl snapshot status /backup.db -w table
```

<!-- gate: output -->
```text
Snapshot saved at /data/backup.db
Server version 3.7.0
┌──────────┬──────────┬────────────┬────────────┬─────────┐
│   HASH   │ REVISION │ TOTAL KEYS │ TOTAL SIZE │ VERSION │
├──────────┼──────────┼────────────┼────────────┼─────────┤
│ 993dd89c │      467 │        356 │     983 kB │   3.7.0 │
└──────────┴──────────┴────────────┴────────────┴─────────┘
```

The status table gives the hash, the revision (467), the total keys (356) and
the size. These numbers belong to this run. Step 9b restores this file.

#### 8a. One follower stopped: nothing changes

The script stops one follower, `p11-08-etcd2`, and checks the health with a
three-second command timeout.

```sh
echo "leader: $LEADER, stopping the follower $FOLLOWER"
docker stop $FOLLOWER >/dev/null
etcdctl endpoint health -w table --command-timeout=3s
```

<!-- gate: output -->
```text
leader: p11-08-etcd1, stopping the follower p11-08-etcd2
┌───────────────────────────┬────────┬──────────────┬───────────────────────────┐
│         ENDPOINT          │ HEALTH │     TOOK     │           ERROR           │
├───────────────────────────┼────────┼──────────────┼───────────────────────────┤
│ https://p11-08-etcd1:2379 │   true │   8.763997ms │                           │
│ https://p11-08-etcd3:2379 │   true │  11.125723ms │                           │
│ https://p11-08-etcd2:2379 │  false │ 3.001265781s │ context deadline exceeded │
└───────────────────────────┴────────┴──────────────┴───────────────────────────┘
Error: unhealthy cluster
```

The stopped member fails its check after the timeout. The other two are
healthy, so the cluster has quorum. etcd's [failure model][etcd-failures] says
the same: after a minor follower failure the cluster keeps accepting
requests. Then a write and a read go through, and the
member list still shows the stopped member:

```sh
etcdctl put /demo/after-snapshot written-with-two-of-three
etcdctl get /demo/after-snapshot
etcdctl member list -w table
```

<!-- gate: output -->
```text
OK
/demo/after-snapshot
written-with-two-of-three
┌──────────────────┬─────────┬──────────────┬───────────────────────────┬───────────────────────────┬────────────┐
│        ID        │ STATUS  │     NAME     │        PEER ADDRS         │       CLIENT ADDRS        │ IS LEARNER │
├──────────────────┼─────────┼──────────────┼───────────────────────────┼───────────────────────────┼────────────┤
│ 9352d74dd5ab583d │ started │ p11-08-etcd2 │ https://p11-08-etcd2:2380 │ https://p11-08-etcd2:2379 │      false │
│ cfc001ecfd39a8b6 │ started │ p11-08-etcd3 │ https://p11-08-etcd3:2380 │ https://p11-08-etcd3:2379 │      false │
│ d00bd95273ae2c96 │ started │ p11-08-etcd1 │ https://p11-08-etcd1:2380 │ https://p11-08-etcd1:2379 │      false │
└──────────────────┴─────────┴──────────────┴───────────────────────────┴───────────────────────────┴────────────┘
```

The member list still shows `p11-08-etcd2` as `started`. etcd keeps a member in
the list until someone removes it. The API server's readiness check for etcd
also passes while the member is down. The script makes a second namespace
here, after the snapshot of step 7d, so that step 9b can show it gone:

```sh
kubectl create namespace p11-08-after-snapshot
kubectl label namespace p11-08-after-snapshot pod-security.kubernetes.io/enforce=restricted
kubectl get --raw '/readyz?verbose' | grep -E 'etcd|readyz check'
```

<!-- gate: output -->
```text
namespace/p11-08-after-snapshot created
namespace/p11-08-after-snapshot labeled
[+]etcd ok
[+]etcd-readiness ok
readyz check passed
```

Then the member starts again. After five seconds all three rows show the same
raft index, 552 (the raft applied index too), so the member has caught up:

```sh
docker start $FOLLOWER >/dev/null
sleep 5
etcdctl endpoint status -w table
```

<!-- gate: output -->
```text
┌───────────────────────────┬──────────────────┬─────────┬─────────────────┬─────────┬────────┬───────────────────────┬────────┬───────────┬────────────┬───────────┬────────────┬────────────────────┬────────┬──────────────────────────┬───────────────────┐
│         ENDPOINT          │        ID        │ VERSION │ STORAGE VERSION │ DB SIZE │ IN USE │ PERCENTAGE NOT IN USE │ QUOTA  │ IS LEADER │ IS LEARNER │ RAFT TERM │ RAFT INDEX │ RAFT APPLIED INDEX │ ERRORS │ DOWNGRADE TARGET VERSION │ DOWNGRADE ENABLED │
├───────────────────────────┼──────────────────┼─────────┼─────────────────┼─────────┼────────┼───────────────────────┼────────┼───────────┼────────────┼───────────┼────────────┼────────────────────┼────────┼──────────────────────────┼───────────────────┤
│ https://p11-08-etcd1:2379 │ d00bd95273ae2c96 │   3.7.0 │           3.7.0 │  1.1 MB │ 1.0 MB │                    3% │ 2.1 GB │      true │      false │         2 │        552 │                552 │        │                          │             false │
│ https://p11-08-etcd2:2379 │ 9352d74dd5ab583d │   3.7.0 │           3.7.0 │  1.1 MB │ 1.1 MB │                    2% │ 2.1 GB │     false │      false │         2 │        552 │                552 │        │                          │             false │
│ https://p11-08-etcd3:2379 │ cfc001ecfd39a8b6 │   3.7.0 │           3.7.0 │  1.1 MB │ 1.1 MB │                    2% │ 2.1 GB │     false │      false │         2 │        552 │                552 │        │                          │             false │
└───────────────────────────┴──────────────────┴─────────┴─────────────────┴─────────┴────────┴───────────────────────┴────────┴───────────┴────────────┴───────────┴────────────┴────────────────────┴────────┴──────────────────────────┴───────────────────┘
```

#### 8b. The leader killed: the timeline, then a planned move

The script finds the leader first. Then it kills that container with `docker
kill`, which sends SIGKILL by default ([docker kill][docker-kill]) and stops
the process at once, with no shutdown and no handover. The run used the etcd
defaults: an election timeout of 1000 ms and a heartbeat interval of 100 ms
(both from the [configuration page][etcd-config]). No flag in the run changes
them. A graceful `docker stop` of the leader is not part of this run.

```sh
etcdctl endpoint status -w json | jq -r '.[] | "\(.Endpoint) leader=\(.Status.leader == .Status.header.member_id) term=\(.Status.raftTerm)"'
```

<!-- gate: output -->
```text
https://p11-08-etcd1:2379 leader=true term=2
https://p11-08-etcd2:2379 leader=false term=2
https://p11-08-etcd3:2379 leader=false term=2
```

```sh
echo "$(ts) killing the leader $LEADER"
docker kill "$LEADER" >/dev/null
t0=$(date +%s%N)
for i in $(seq 1 60); do
  if out=$(etcdctl put "probe/$i" "$i" --command-timeout=1s 2>&1); then r=ok; else r="failed: $(echo "$out" | tail -1 | cut -c1-70)"; fi
  printf '%s +%5dms put probe/%s %s\n' "$(ts)" $(( ($(date +%s%N) - t0) / 1000000 )) "$i" "$r"
  [ "$r" = ok ] && break
  sleep 0.2
done
```

<!-- gate: output -->
```text
21:46:57.416 killing the leader p11-08-etcd1
21:46:58.698 + 1093ms put probe/1 failed: Error: context deadline exceeded
21:46:58.993 + 1388ms put probe/2 ok
```

The `+NNNN ms` clock starts when `docker kill` returns, which is about 0.19 s
after the `killing` line. The first attempt failed at +1093 ms, with a
one-second command timeout. The second put returned at +1388 ms. Counted from
the `killing` line, the first success came 1.58 s later (21:46:57.416 to
21:46:58.993). So about 1.6 s is an upper bound on the time from the kill to
the first successful write. That figure includes the one-second client timeout
and the 200 ms sleep, so it is not a measured election time.

The status now shows a new leader and term 3:

```sh
etcdctl endpoint status -w json | jq -r '.[] | "\(.Endpoint) leader=\(.Status.leader == .Status.header.member_id) term=\(.Status.raftTerm)"'
etcdctl endpoint health -w table --command-timeout=3s
```

<!-- gate: output -->
```text
Failed to get the status of endpoint https://p11-08-etcd1:2379 (context deadline exceeded)
https://p11-08-etcd2:2379 leader=true term=3
https://p11-08-etcd3:2379 leader=false term=3
┌───────────────────────────┬────────┬─────────────┬───────────────────────────┐
│         ENDPOINT          │ HEALTH │    TOOK     │           ERROR           │
├───────────────────────────┼────────┼─────────────┼───────────────────────────┤
│ https://p11-08-etcd3:2379 │   true │  9.748553ms │                           │
│ https://p11-08-etcd2:2379 │   true │  9.829549ms │                           │
│ https://p11-08-etcd1:2379 │  false │ 3.00042103s │ context deadline exceeded │
└───────────────────────────┴────────┴─────────────┴───────────────────────────┘
Error: unhealthy cluster
```

`p11-08-etcd1` is the one that was killed, and its check fails. The leader is
`p11-08-etcd2`, at term 3. When the killed container starts again, it rejoins
as a follower at the same term and index:

```sh
docker start "$LEADER" >/dev/null
sleep 6
etcdctl endpoint status -w json | jq -r '.[] | "\(.Endpoint) leader=\(.Status.leader == .Status.header.member_id) term=\(.Status.raftTerm) index=\(.Status.raftIndex)"'
```

<!-- gate: output -->
```text
https://p11-08-etcd1:2379 leader=false term=3 index=580
https://p11-08-etcd2:2379 leader=true term=3 index=580
https://p11-08-etcd3:2379 leader=false term=3 index=580
```

A leader can also be moved on purpose. `move-leader` is sent to the current
leader's endpoint, and it names the new leader's member ID:

```sh
echo "the leader is $NEWLEADER; moving leadership to $TARGET ($TARGET_ID)"
EP=https://$NEWLEADER:2379 etcdctl move-leader "$TARGET_ID"
sleep 2
etcdctl endpoint status -w json | jq -r '.[] | "\(.Endpoint) leader=\(.Status.leader == .Status.header.member_id) term=\(.Status.raftTerm)"'
```

<!-- gate: output -->
```text
the leader is p11-08-etcd2; moving leadership to p11-08-etcd1 (d00bd95273ae2c96)
Leadership transferred from 9352d74dd5ab583d to d00bd95273ae2c96
https://p11-08-etcd1:2379 leader=true term=4
https://p11-08-etcd2:2379 leader=false term=4
https://p11-08-etcd3:2379 leader=false term=4
```

The term goes from 3 to 4. A change of leader starts a new term. The kill had
moved the cluster from term 2 to term 3.

#### 8c. A member lost for good: remove, add as a learner, promote

This is the replacement path for a member whose disk is gone. The order is the
one the etcd v3.7 documentation gives: remove the member, add the replacement as
a learner, start it with the existing cluster state, then promote it. A learner
receives the log but does not vote, and it is promoted only after its log has
caught up with the leader ([learner design][etcd-learner]).

The script deletes `p11-08-etcd3`, its container and its data directory. The
member is still listed as started, and its health check fails.

```sh
echo "losing $LOST ($LOST_ID): container and data directory gone"
docker rm -f "$LOST" >/dev/null
rm -rf "$work/data/$LOST"
etcdctl member list -w table
etcdctl endpoint health -w table --command-timeout=3s
```

<!-- gate: output -->
```text
losing p11-08-etcd3 (cfc001ecfd39a8b6): container and data directory gone
┌──────────────────┬─────────┬──────────────┬───────────────────────────┬───────────────────────────┬────────────┐
│        ID        │ STATUS  │     NAME     │        PEER ADDRS         │       CLIENT ADDRS        │ IS LEARNER │
├──────────────────┼─────────┼──────────────┼───────────────────────────┼───────────────────────────┼────────────┤
│ 9352d74dd5ab583d │ started │ p11-08-etcd2 │ https://p11-08-etcd2:2380 │ https://p11-08-etcd2:2379 │      false │
│ cfc001ecfd39a8b6 │ started │ p11-08-etcd3 │ https://p11-08-etcd3:2380 │ https://p11-08-etcd3:2379 │      false │
│ d00bd95273ae2c96 │ started │ p11-08-etcd1 │ https://p11-08-etcd1:2380 │ https://p11-08-etcd1:2379 │      false │
└──────────────────┴─────────┴──────────────┴───────────────────────────┴───────────────────────────┴────────────┘
```

Remove comes first. The dead member keeps its place in the member list, and
the etcd docs describe replacement as remove, then add. The [configuration
page][etcd-config] also describes `--strict-reconfig-check`, which defaults to
true and rejects a change that would cause quorum loss.

```sh
etcdctl member remove "$LOST_ID"
etcdctl member list -w table
```

<!-- gate: output -->
```text
Member cfc001ecfd39a8b6 removed from cluster 746b1a19b95344c8
┌──────────────────┬─────────┬──────────────┬───────────────────────────┬───────────────────────────┬────────────┐
│        ID        │ STATUS  │     NAME     │        PEER ADDRS         │       CLIENT ADDRS        │ IS LEARNER │
├──────────────────┼─────────┼──────────────┼───────────────────────────┼───────────────────────────┼────────────┤
│ 9352d74dd5ab583d │ started │ p11-08-etcd2 │ https://p11-08-etcd2:2380 │ https://p11-08-etcd2:2379 │      false │
│ d00bd95273ae2c96 │ started │ p11-08-etcd1 │ https://p11-08-etcd1:2380 │ https://p11-08-etcd1:2379 │      false │
└──────────────────┴─────────┴──────────────┴───────────────────────────┴───────────────────────────┴────────────┘
```

Two voting members remain, so the cluster can lose none until the replacement
is promoted. That is why the replacement should be started without delay.

Next, the new member is added as a learner. The add prints its member ID and
four `ETCD_*` lines. The last of them, `ETCD_INITIAL_CLUSTER_STATE="existing"`,
is the one the start command needs. The new row has status `unstarted`, no name
yet, and `IS LEARNER` true.

```sh
etcdctl member add "$LOST" --learner --peer-urls="https://$LOST:2380"
etcdctl member list -w table
```

<!-- gate: output -->
```text
Member ea7b66dd6aa29205 added as learner to cluster 746b1a19b95344c8

ETCD_NAME="p11-08-etcd3"
ETCD_INITIAL_CLUSTER="p11-08-etcd2=https://p11-08-etcd2:2380,p11-08-etcd1=https://p11-08-etcd1:2380,p11-08-etcd3=https://p11-08-etcd3:2380"
ETCD_INITIAL_ADVERTISE_PEER_URLS="https://p11-08-etcd3:2380"
ETCD_INITIAL_CLUSTER_STATE="existing"
┌──────────────────┬───────────┬──────────────┬───────────────────────────┬───────────────────────────┬────────────┐
│        ID        │  STATUS   │     NAME     │        PEER ADDRS         │       CLIENT ADDRS        │ IS LEARNER │
├──────────────────┼───────────┼──────────────┼───────────────────────────┼───────────────────────────┼────────────┤
│ 9352d74dd5ab583d │   started │ p11-08-etcd2 │ https://p11-08-etcd2:2380 │ https://p11-08-etcd2:2379 │      false │
│ d00bd95273ae2c96 │   started │ p11-08-etcd1 │ https://p11-08-etcd1:2380 │ https://p11-08-etcd1:2379 │      false │
│ ea7b66dd6aa29205 │ unstarted │              │ https://p11-08-etcd3:2380 │                           │       true │
└──────────────────┴───────────┴──────────────┴───────────────────────────┴───────────────────────────┴────────────┘
```

The default limit is one learner (`--max-learners`), so a second add is refused.
The lab tries it on purpose:

```sh
# deliberate: a second learner is refused, the default limit is one (--max-learners)
etcdctl member add p11-08-spare --learner --peer-urls=https://p11-08-spare:2380
```

<!-- gate: output -->
```text
Error: etcdserver: too many learner members in cluster
```

A learner that has not started cannot be promoted yet, because its log has not
caught up. The lab tries that too:

```sh
# deliberate: a learner that was registered but never started cannot be promoted
etcdctl member promote "$NEW_ID"
```

<!-- gate: output -->
```text
Error: etcdserver: can only promote a learner member which is in sync with leader
```

The learner is started next, with the same flags as step 7b and the state
`existing`. It joins the running cluster instead of forming a new one:

```sh
mkdir -p "$work/data/$LOST"
docker run -d --name "$LOST" --network "$NET" $HARDEN \
  -v "$work/pki:/pki:ro" -v "$work/data/$LOST:/data" "$IMG" \
  /usr/local/bin/etcd --name "$LOST" --data-dir /data/etcd \
  --listen-client-urls https://0.0.0.0:2379 --advertise-client-urls "https://$LOST:2379" \
  --listen-peer-urls https://0.0.0.0:2380 --initial-advertise-peer-urls "https://$LOST:2380" \
  --initial-cluster "$IC" --initial-cluster-state existing --initial-cluster-token "$TOKEN" \
  --client-cert-auth --trusted-ca-file /pki/ca.crt --cert-file "/pki/$LOST.crt" --key-file "/pki/$LOST.key" \
  --peer-client-cert-auth --peer-trusted-ca-file /pki/ca.crt --peer-cert-file "/pki/$LOST.crt" --peer-key-file "/pki/$LOST.key" \
  --unsafe-no-fsync >/dev/null
```

The promote loop retries once a second until the learner is in sync:

```sh
for i in $(seq 1 30); do
  if out=$(etcdctl member promote "$NEW_ID" 2>&1); then echo "$(ts) try $i: $out"; break; fi
  echo "$(ts) try $i: $out" | cut -c1-110
  sleep 1
done
etcdctl member list -w table
```

<!-- gate: output -->
```text
21:47:20.543 try 1: Member ea7b66dd6aa29205 promoted in cluster 746b1a19b95344c8
┌──────────────────┬─────────┬──────────────┬───────────────────────────┬───────────────────────────┬────────────┐
│        ID        │ STATUS  │     NAME     │        PEER ADDRS         │       CLIENT ADDRS        │ IS LEARNER │
├──────────────────┼─────────┼──────────────┼───────────────────────────┼───────────────────────────┼────────────┤
│ 9352d74dd5ab583d │ started │ p11-08-etcd2 │ https://p11-08-etcd2:2380 │ https://p11-08-etcd2:2379 │      false │
│ d00bd95273ae2c96 │ started │ p11-08-etcd1 │ https://p11-08-etcd1:2380 │ https://p11-08-etcd1:2379 │      false │
│ ea7b66dd6aa29205 │ started │ p11-08-etcd3 │ https://p11-08-etcd3:2380 │ https://p11-08-etcd3:2379 │      false │
└──────────────────┴─────────┴──────────────┴───────────────────────────┴───────────────────────────┴────────────┘
```

This run promoted on the first try. The final list has the same name,
`p11-08-etcd3`, with a new member ID (`ea7b66dd6aa29205` in place of
`cfc001ecfd39a8b6`). The cluster treats the replacement as a new member. Both
error messages above are the ones the [runtime configuration
page][etcd-runtime] shows, and the page says to wait and retry a promote that
fails.

#### 9a. Two of three down: what fails, and what still answers

The script kills `p11-08-etcd1` and `p11-08-etcd2` with `docker kill`. One
member is left, `p11-08-etcd3`, below the quorum of two. The script points
`EP` at it for the rest of this step, so every `etcdctl` line here asks that
one member. Its status shows no leader:

```sh
docker kill $STOPPED >/dev/null
sleep 3
etcdctl endpoint status -w table
etcdctl endpoint health -w table --command-timeout=3s
```

<!-- gate: output -->
```text
┌───────────────────────────┬──────────────────┬─────────┬─────────────────┬─────────┬────────┬───────────────────────┬────────┬───────────┬────────────┬───────────┬────────────┬────────────────────┬───────────────────────┬──────────────────────────┬───────────────────┐
│         ENDPOINT          │        ID        │ VERSION │ STORAGE VERSION │ DB SIZE │ IN USE │ PERCENTAGE NOT IN USE │ QUOTA  │ IS LEADER │ IS LEARNER │ RAFT TERM │ RAFT INDEX │ RAFT APPLIED INDEX │        ERRORS         │ DOWNGRADE TARGET VERSION │ DOWNGRADE ENABLED │
├───────────────────────────┼──────────────────┼─────────┼─────────────────┼─────────┼────────┼───────────────────────┼────────┼───────────┼────────────┼───────────┼────────────┼────────────────────┼───────────────────────┼──────────────────────────┼───────────────────┤
│ https://p11-08-etcd3:2379 │ ea7b66dd6aa29205 │   3.7.0 │           3.7.0 │  1.1 MB │ 1.1 MB │                    5% │ 2.1 GB │     false │      false │         4 │        610 │                610 │ etcdserver: no leader │                          │             false │
└───────────────────────────┴──────────────────┴─────────┴─────────────────┴─────────┴────────┴───────────────────────┴────────┴───────────┴────────────┴───────────┴────────────┴────────────────────┴───────────────────────┴──────────────────────────┴───────────────────┘
┌───────────────────────────┬────────┬──────────────┬───────────────────────────┐
│         ENDPOINT          │ HEALTH │     TOOK     │           ERROR           │
├───────────────────────────┼────────┼──────────────┼───────────────────────────┤
│ https://p11-08-etcd3:2379 │  false │ 3.002730288s │ context deadline exceeded │
└───────────────────────────┴────────┴──────────────┴───────────────────────────┘
Error: unhealthy cluster
```

Under ERRORS, the remaining member reports `etcdserver: no leader`. Its health
check fails at the timeout. Next, the lab tries a write and a default read. A
write needs quorum, and so does a linearizable read (the default). Both fail:

```sh
# deliberate: a write needs a quorum
etcdctl put /demo/during-loss never-committed --command-timeout=5s
```

<!-- gate: output -->
```text
Error: context deadline exceeded
```

```sh
# deliberate: a default (linearizable) read needs a quorum too
etcdctl get /demo/row --command-timeout=5s
```

<!-- gate: output -->
```text
Error: context deadline exceeded
```

A serializable read (`--consistency=s`) still answers. It is served without
asking the quorum, so its data can be stale, by design ([API
guarantees][etcd-api]):

```sh
etcdctl get /demo/ --prefix --consistency=s --command-timeout=5s
```

<!-- gate: output -->
```text
/demo/after-snapshot
written-with-two-of-three
/demo/before-snapshot
yes
/demo/row
survives-member-loss
```

Now the API server, with the quorum lost. The create and the get time out. The
livez check for etcd fails, and the readyz check names the etcd checks that
failed:

```sh
# the API server while the quorum is lost
kubectl --request-timeout=75s create namespace p11-08-during-loss
kubectl --request-timeout=20s get namespace
kubectl get --raw '/livez/etcd'
kubectl get --raw '/readyz?verbose' 2>&1 | grep -o '\[[-+]\]etcd[a-z-]* [a-z ]*'
kubectl get --raw '/api/v1/namespaces?resourceVersion=0&limit=500' | jq -r '.items[].metadata.name' | grep p11-08
```

<!-- gate: output -->
```text
Error from server (Timeout): Timeout: request did not complete within requested timeout - context deadline exceeded
Error from server: etcdserver: request timed out
Error from server (InternalError): an error on the server ("internal server error: error getting data from etcd: context deadline exceeded") has prevented the request from succeeding
[-]etcd failed
[-]etcd-readiness failed
Error from server: etcdserver: request timed out
```

The last line is the output of the final command, a list with
`resourceVersion=0` and `limit=500`. In this run it printed no names, only
the timeout error. The [API concepts page][k8s-api-concepts] documents a case
that fits. When the watch cache is uninitialized, for example after a
runtime resync or disconnection, a list with `limit` above 0 and no selector
is delegated directly to etcd as a safe fallback, so it waits for a quorum.
Unpaginated or filtered lists get HTTP 429 instead. The recorded run is
consistent with that, but the run did not check the cache state, so this is
the likely cause and not a proven one. A run of an older version of the script
did print two namespace names for this command. That run is not in the
evidence file, so treat the outcome as depending on a cache state that nothing
here recorded.

The script starts the two stopped members again and waits eight seconds. The
write then works, so the quorum is back:

```sh
docker start $STOPPED >/dev/null
sleep 8
etcdctl endpoint health -w table --command-timeout=3s
EP= etcdctl put /demo/after-recovery written-after-quorum-returned
```

<!-- gate: output -->
```text
┌───────────────────────────┬────────┬───────────┬───────┐
│         ENDPOINT          │ HEALTH │   TOOK    │ ERROR │
├───────────────────────────┼────────┼───────────┼───────┤
│ https://p11-08-etcd3:2379 │   true │ 7.71588ms │       │
└───────────────────────────┴────────┴───────────┴───────┘
OK
```

The health table here lists only `p11-08-etcd3`, because `EP` still names
that one member. The write after it has `EP` empty, so it goes to all three
endpoints.

#### 9b. Every member lost: the same snapshot restored on all three

This is the total-loss path. A restore builds a new logical cluster: it writes
a new cluster ID, so the restored data is not the old cluster. Every member
restores the same snapshot. Two restore flags matter for Kubernetes, and the
[recovery page][etcd-recovery] recommends both. `--bump-revision 1000000` adds
a million revisions to the restored revision, so it moves well ahead of the
old cluster. `--mark-compacted` marks every revision up to and including
the bump as compacted, so watches and informer caches from before the restore
are invalidated and clients list again.

Before the members are removed, the script records the cluster ID, the revision
and the snapshot's own status:

```sh
EP=https://p11-08-etcd1:2379 etcdctl endpoint status -w fields | grep -E 'ClusterID|"Revision"'
etcdctl get /demo/ --prefix --keys-only
MEMBER=p11-08-etcd1 etcdutl snapshot status /backup.db -w json | jq -c '{revision, totalKey, hash}'
```

<!-- gate: output -->
```text
"ClusterID" : 8388827428693427400
"Revision" : 612
/demo/after-recovery

/demo/after-snapshot

/demo/before-snapshot

/demo/row

{"revision":467,"totalKey":356,"hash":2570967196}
```

The cluster ID is 8388827428693427400 and the revision is 612. The snapshot
itself is at revision 467 with 356 keys. The three data directories are removed.
The snapshot taken from `p11-08-etcd1` in step 7d is still in that member's
directory:

```sh
docker rm -f p11-08-etcd1 p11-08-etcd2 p11-08-etcd3 >/dev/null
rm -rf "$work/data"/p11-08-etcd*/etcd
ls "$work/data"/p11-08-etcd1
```

<!-- gate: output -->
```text
backup.db
```

Each member restores the same file, with its own name and peer URL, the same
initial cluster, and a new token, `p11-08-token-2`, which the script sets here.
A new token keeps the restored cluster apart from the old one.

```sh
for n in 1 2 3; do
  MEMBER=p11-08-etcd$n etcdutl snapshot restore /backup.db --name p11-08-etcd$n \
    --initial-cluster "$IC" --initial-cluster-token "$TOKEN" \
    --initial-advertise-peer-urls https://p11-08-etcd$n:2380 \
    --data-dir /data/etcd --bump-revision 1000000 --mark-compacted 2>&1 | grep -c 'restored snapshot' | sed "s/^/p11-08-etcd$n restored: /"
done
```

<!-- gate: output -->
```text
p11-08-etcd1 restored: 1
p11-08-etcd2 restored: 1
p11-08-etcd3 restored: 1
```

Then the three members start as `new`, the first-bootstrap state, on the
restored data:

```sh
for n in 1 2 3; do start_member p11-08-etcd$n new "$IC" "$TOKEN"; done
docker ps --filter name=p11-08-etcd --format '{{.Names}} {{.Status}}'
```

<!-- gate: output -->
```text
p11-08-etcd3 Up Less than a second
p11-08-etcd2 Up Less than a second
p11-08-etcd1 Up Less than a second
```

The member list has three new IDs. Keys written before the snapshot are present.
Keys written after it are not:

```sh
etcdctl member list -w table
etcdctl get /demo/ --prefix
etcdctl get /demo/after-snapshot
etcdctl get /demo/after-recovery
```

<!-- gate: output -->
```text
┌──────────────────┬─────────┬──────────────┬───────────────────────────┬───────────────────────────┬────────────┐
│        ID        │ STATUS  │     NAME     │        PEER ADDRS         │       CLIENT ADDRS        │ IS LEARNER │
├──────────────────┼─────────┼──────────────┼───────────────────────────┼───────────────────────────┼────────────┤
│ 3ce90005e4229f82 │ started │ p11-08-etcd3 │ https://p11-08-etcd3:2380 │ https://p11-08-etcd3:2379 │      false │
│ a9f0a558fd40b7c1 │ started │ p11-08-etcd2 │ https://p11-08-etcd2:2380 │ https://p11-08-etcd2:2379 │      false │
│ c623a48c66fe62f7 │ started │ p11-08-etcd1 │ https://p11-08-etcd1:2380 │ https://p11-08-etcd1:2379 │      false │
└──────────────────┴─────────┴──────────────┴───────────────────────────┴───────────────────────────┴────────────┘
/demo/before-snapshot
yes
/demo/row
survives-member-loss
```

The cluster ID is now 11131415297724528060, and the revision is 1000472. That
is the snapshot's 467, plus the 1,000,000 bump, plus five more revisions. The
transcript does not say what made those five. The command asks one member,
`p11-08-etcd1`, so the two `RaftTerm` lines (the response header's and the
status's) are both from it, and both say term 2:

```sh
echo "cluster ID before: $OLD_CLUSTER"
echo "cluster ID after:  $NEW_CLUSTER"
EP=https://p11-08-etcd1:2379 etcdctl endpoint status -w fields | grep -E '"Revision"|RaftTerm'
```

<!-- gate: output -->
```text
cluster ID before: 8388827428693427400
cluster ID after:  11131415297724528060
"Revision" : 1000472
"RaftTerm" : 2
"RaftTerm" : 2
```

The API server works on the restored data. The namespace made before the
snapshot is there. The one made after it is not:

```sh
kubectl --request-timeout=20s get namespace | grep p11-08
kubectl get --raw '/readyz' ; echo
```

<!-- gate: output -->
```text
p11-08-before-snapshot   Active   2m19s
ok
```

The restored data is a new cluster, and every write made after the snapshot is
gone. Here the API server needed no change, because the new members have the
same names and addresses as the old ones. The lab left the API server running
through the restore only because the cluster is disposable: the restore flags
made it list again, and there was one API server with unchanged addresses. On
a real cluster, stop every API server before the restore, as Case B in the
narrated section 9 and Part 08 ch.02 say. If a restored cluster has other
addresses, repoint the API servers at it. [Part 08
ch.02](../08-day-2-operations/02-backup-and-dr.md) covers the backup side.

#### 9c. Footprint

These numbers are the runner's. They are not from the lab host.

```sh
docker stats --no-stream --format 'table {{.Name}}\t{{.MemUsage}}\t{{.CPUPerc}}' $(docker ps --filter name=p11-08 -q)
cat /proc/pressure/memory
```

<!-- gate: output -->
```text
NAME                       MEM USAGE / LIMIT   CPU %
p11-08-etcd3               22.2MiB / 384MiB    2.56%
p11-08-etcd2               11.79MiB / 384MiB   1.22%
p11-08-etcd1               12.46MiB / 384MiB   1.81%
p11-08-ext-control-plane   472MiB / 15.61GiB   22.35%
some avg10=0.00 avg60=0.00 avg300=0.00 total=308
full avg10=0.00 avg60=0.00 avg300=0.00 total=4
```

Each etcd container used 12 to 22 MiB, against its 384 MiB limit. The kind node
used 472 MiB. The four containers together are about 0.5 GiB. The memory
pressure lines are cumulative totals, and every average in them is 0.00.

#### 9d. Clean up

Clean up removes the kind cluster and the three containers, then counts the
containers left (0):

```sh
kind delete cluster --name "$CLUSTER"
docker rm -f p11-08-etcd1 p11-08-etcd2 p11-08-etcd3
docker ps -a --filter name=p11-08 --format '{{.Names}}' | grep -c . || true
```

<!-- gate: output -->
```text
Deleting cluster "p11-08-ext" ...
Deleted nodes: ["p11-08-ext-control-plane"]
p11-08-etcd1
p11-08-etcd2
p11-08-etcd3
0
```

#### Cited, not run

These parts are cited from the documentation, or estimated, and were not run.
The recorded run is one machine with containers, and these need more than that
or something different.

- The same drills on a three-control-plane, one-worker kind cluster, which is
  what sections 7 and 8 narrate. It was not run in this batch, on the lab
  host or on a runner. About 4 GiB is an estimate made before the work, not
  a measurement. The reader path is the three containers above.
- Footprint on the small lab host: not measured. The host was full on every
  start, so all four runs went to a runner. The numbers in step 9c are the
  runner's, from a 16 GiB machine, and the memory pressure there was near zero.
- A snapshot restored into one member to rejoin a surviving cluster. The
  restore gives the data a new cluster ID, so the member does not match the
  survivors (the [recovery documentation][etcd-recovery] describes a restore
  as a new cluster). Step 9b shows only the cluster ID changing. The
  rejection itself was not run.
- A graceful stop of the leader with `docker stop`, and the leadership
  transfer that may come with it. Only `docker kill` (SIGKILL) and
  `move-leader` were recorded for the leader, in step 8b. A `docker stop` of a
  follower is step 8a.
- A load balancer or a virtual IP in front of the API servers. The run had one
  API server.
- Real failure domains: separate machines, disks or zones. Every container ran
  on one runner.
- Managed etcd on EKS, GKE or AKS. There you cannot run these steps, because
  the provider runs etcd.
- A restore onto a kind node's own static Pod, the kubeadm path for etcd:
  [Part 19 ch.06][ch1906].

[kubeadm-constants]: https://raw.githubusercontent.com/kubernetes/kubernetes/v1.37.0/cmd/kubeadm/app/constants/constants.go
[etcd-config]: https://etcd.io/docs/latest/op-guide/configuration/
[etcd-runtime]: https://etcd.io/docs/latest/op-guide/runtime-configuration/
[docker-kill]: https://docs.docker.com/reference/cli/docker/container/kill/
[etcd-recovery]: https://etcd.io/docs/latest/op-guide/recovery/
[k8s-api-concepts]: https://kubernetes.io/docs/reference/using-api/api-concepts/
[kubeadm-ha]: https://kubernetes.io/docs/setup/production-environment/tools/kubeadm/high-availability/
[etcd-learner]: https://etcd.io/docs/latest/learning/design-learner/
[etcd-failures]: https://etcd.io/docs/latest/op-guide/failures/
[etcd-api]: https://etcd.io/docs/latest/learning/api_guarantees/

### 7. Three control planes: prerequisites (heavy, not run)

**Not run:** this is the same drill on a three-control-plane kind cluster
(about 4 GiB, an estimate made before the work, not a measurement). Steps 7a
to 9d, above, run it on containers. What follows is the heavier variant,
given as commands, with the Bookstore on the workers so that the data point
in section 8 can be checked.

[`platform/ha-kind-3cp.yaml`](../examples/bookstore/platform/ha-kind-3cp.yaml)
declares 3 control-plane + 2 worker nodes. kind, given ≥2 control-plane nodes,
**stands up a real stacked-etcd cluster** (and an internal Envoy load balancer
as the API front; kind v0.32.0 replaced HAProxy with Envoy, per the
[kind release notes](https://github.com/kubernetes-sigs/kind/releases), and the
lab's v0.33.0 keeps it), a faithful, laptop-sized HA control plane:

```sh
# It is a KIND config, not a k8s object; validate it's well-formed YAML,
# never `kubectl apply` it (the real artefact is the create command):
python3 -c 'import yaml,sys; list(yaml.safe_load_all(open("examples/bookstore/platform/ha-kind-3cp.yaml"))); print("ha-kind-3cp.yaml: valid YAML (kind Cluster config)")'

kind delete cluster --name bookstore-ha 2>/dev/null || true
kind create cluster --name bookstore-ha --config examples/bookstore/platform/ha-kind-3cp.yaml
kubectl get nodes -o wide
#   3x role=control-plane + 2x worker. kind put a load-balancer container in
#   front of the 3 apiservers (active-active) and ran 3 stacked etcd members.
kubectl -n kube-system get pods -l component=etcd -o wide        # 3 etcd static Pods
kubectl -n kube-system get pods -l component=kube-apiserver       # 3 apiservers
```

The Bookstore (the four `bookstore/*:dev` images + the standard raw-manifests
chain from [Part 08 ch.02](../08-day-2-operations/02-backup-and-dr.md) step 0)
runs on the **workers**; bring it up so there is real cluster state in etcd
and a real app to keep available through the failures below:

```sh
cd examples/bookstore/app
for s in catalog orders payments-worker storefront; do docker build -t bookstore/$s:dev ./$s; done
cd ../../..
for s in catalog orders payments-worker storefront; do kind load docker-image bookstore/$s:dev --name bookstore-ha; done
# the standard prereq -> workload chain (Part 08 ch.02 step 0):
kubectl apply -f examples/bookstore/raw-manifests/00-namespace.yaml
kubectl apply -f examples/bookstore/raw-manifests/05-serviceaccounts-rbac.yaml
kubectl apply -f examples/bookstore/raw-manifests/15-catalog-config.yaml
kubectl apply -f examples/bookstore/raw-manifests/16-db-credentials.yaml
kubectl apply -f examples/bookstore/raw-manifests/35-priorityclasses.yaml
kubectl apply -f examples/bookstore/raw-manifests/12-redis.yaml
kubectl apply -f examples/bookstore/raw-manifests/13-rabbitmq.yaml
kubectl apply -f examples/bookstore/raw-manifests/20-postgres-statefulset.yaml
kubectl apply -f examples/bookstore/raw-manifests/40-services.yaml
kubectl apply -f examples/bookstore/raw-manifests/10-catalog-deploy.yaml
kubectl apply -f examples/bookstore/raw-manifests/11-storefront-deploy.yaml
kubectl apply -f examples/bookstore/raw-manifests/14-orders-deploy.yaml
kubectl apply -f examples/bookstore/raw-manifests/19-payments-worker-deploy.yaml
kubectl apply -f examples/bookstore/raw-manifests/21-db-migrate-job.yaml
kubectl wait --for=condition=complete job/db-migrate -n bookstore --timeout=120s
kubectl wait --for=condition=available deploy --all -n bookstore --timeout=180s
# seed a row; it proves later that an etcd/control-plane failure does NOT lose it:
kubectl exec -n bookstore postgres-0 -- psql -U bookstore -d bookstore -c \
  "CREATE TABLE IF NOT EXISTS ha_demo(note text); INSERT INTO ha_demo VALUES ('survives-cp-loss');"
```

### 8. Lose a control-plane node: quorum holds, the Bookstore stays up (not run)

**Not run:** this is the same drill on the three-control-plane kind cluster of
section 7. Steps 8a and 8b, above, run the member loss and the leader loss on
containers.

Stop one control-plane node (an etcd member and an apiserver go down together:
the stacked-topology coupling). With 3 members, quorum is 2: **losing 1 keeps
read and write**, as step 8a shows on containers. The Bookstore is unaffected,
and crucially **its data was never in etcd**. That is the point the containers
cannot show, because they run no workload:

```sh
docker stop bookstore-ha-control-plane3      # kill 1 of 3 control-plane nodes
# Writes still work (scheduling, scaling, deploys OK):
kubectl scale deploy/catalog -n bookstore --replicas=3
kubectl rollout status deploy/catalog -n bookstore --timeout=120s    # SUCCEEDS

# The Bookstore and its DATA are untouched (data is in the Postgres PVC,
# NOT etcd; an apiserver loss never touches a worker's running Pods):
kubectl exec -n bookstore postgres-0 -- psql -U bookstore -d bookstore -c 'SELECT * FROM ha_demo;'
#   survives-cp-loss     <- app data intact: cluster STATE != app DATA

docker start bookstore-ha-control-plane3     # the member rejoins and catches up
```

> **Lose 2 of 3: quorum lost.** Stopping a **second** control-plane node
> leaves 1 of 3 members, **below quorum (2)**. Step 9a ran this case on
> containers. A write fails, and so does a default (linearizable) read. Only
> a serializable read (`--consistency=s`) answers from the member, and it can
> be stale. Through the API server, `kubectl get namespace` fails with
> `etcdserver: request timed out`, a create times out, and the etcd checks in
> `/readyz` fail. **The already-running Bookstore Pods keep serving** (the
> kubelet runs them independently of the control plane; the data is still in
> the PVC), but you cannot *change* anything. Recovery is **not** "wait":
> with quorum permanently lost you either bring a stopped member back
> (restores quorum once a second member is up, the kind-feasible path: `docker
> start` the node, as step 9a did with its data still on disk) **or**, if
> members are truly gone, perform the **full-cluster snapshot restore** of
> section 9, which step 9b ran.

### 9. etcd DR: member replace vs full-cluster restore (run on containers)

Steps 8c and 9b, above, run both procedures on containers: the member replace
(8c) and the full restore from one snapshot (9b). What follows is the
operating picture and the commands in their kubeadm-node form. A kind node is
built by kubeadm, so it has `/etc/kubernetes/manifests` and
`/etc/kubernetes/pki/etcd` like any kubeadm node, and the same restore runs on
its static Pod: [Part 19 ch.06][ch1906].

[Part 08 ch.02](../08-day-2-operations/02-backup-and-dr.md) covered `snapshot
save` and the stop-apiserver→restore→repoint sequence for **total loss**. The
operational depth it deferred to here is **which procedure for which
failure**: they are *different*, and conflating them is the canonical
own-goal. On **managed EKS/GKE/AKS you cannot do *either***: etcd is the
provider's.

```sh
# CASE A — ONE member dead, quorum STILL HELD (e.g. lost 1 of 3).
#   DO NOT restore a snapshot. The cluster is fine; just replace the member
#   (step 8c ran this, with the new member added as a learner):
#   1. remove the dead member from the cluster:
etcdctl member remove <DEAD_MEMBER_ID>
#   2. on the replacement node: WIPE its old etcd data-dir (stale = corruption):
#      rm -rf /var/lib/etcd
#   3. add it back as a learner, then start etcd with --initial-cluster-state=existing:
etcdctl member add <NEW-NAME> --learner --peer-urls=https://<NEW_NODE_IP>:2380
#      (start etcd: --initial-cluster="<SURVIVING-MEMBERS>,<NEW-NAME>=https://<NEW_NODE_IP>:2380"
#       --initial-cluster-state=existing)   # JOIN an existing cluster, do NOT bootstrap a new one
#   4. promote the learner once it is in sync (retry if etcd says it is not):
etcdctl member promote <NEW_MEMBER_ID>
etcdctl member list -w table        # 3 'started' again; quorum restored. NO snapshot used.

# CASE B: quorum LOST / all members gone (total etcd loss; step 9b ran it).
#   ONLY here do you restore a snapshot — and it builds a NEW LOGICAL CLUSTER:
#   1. stop ALL apiservers + etcd (move static-Pod manifests out — Part 08 ch.02).
#   2. on EACH intended member, restore the SAME snapshot into a FRESH data-dir
#      with that member's identity baked in (etcdutl restores snapshots: from etcd 3.6 on,
#      etcdctl only takes them):
etcdutl snapshot restore /backups/etcd-<DATE>.db \
  --name <MEMBER-NAME> \
  --initial-cluster <M1>=https://<IP1>:2380,<M2>=https://<IP2>:2380,<M3>=https://<IP3>:2380 \
  --initial-cluster-token <NEW-UNIQUE-TOKEN> \
  --initial-advertise-peer-urls https://<THIS-IP>:2380 \
  --bump-revision 1000000 --mark-compacted \
  --data-dir /var/lib/etcd-restored
#   (--bump-revision and --mark-compacted: for Kubernetes, so that watches and
#   informer caches from before the restore are invalidated; step 9b)
#   3. point each etcd static-Pod manifest at /var/lib/etcd-restored, restore
#      the manifests -> the kubelet starts a NEW etcd cluster from the snapshot.
#   4. bring apiservers back; they now talk to the restored (NEW-cluster-ID) etcd.
```

> **The "restore is a NEW logical cluster" gotcha.** `snapshot restore` mints a
> new cluster ID and `--initial-cluster-token`. You therefore **cannot** restore
> a snapshot into a *single* member and have it rejoin a surviving cluster (the
> cluster IDs won't match; it is rejected, or worse). Single-member loss =
> **member replace** (Case A, no snapshot); snapshot restore = **whole-cluster,
> all-members-from-the-same-snapshot** (Case B). For the **Bookstore
> specifically**, the practical total-loss recovery is *not* the etcd restore
> at all; it is **GitOps**: a fresh cluster + Argo CD re-points at Git and
> rebuilds every object ([Part 07
> ch.04](../07-delivery/04-gitops-argocd.md)/[Part 08
> ch.02](../08-day-2-operations/02-backup-and-dr.md)), and only the **Postgres
> PVC** needs a data restore. Cluster state is regenerable; the data is the
> only irreplaceable layer, which is the whole point of the three-layer model.

Clean up:

```sh
kind delete cluster --name bookstore-ha
```

## How it works under the hood

- **Raft commits on a majority: that is the entire HA story of etcd.** etcd
  elects one **leader** per term; clients' writes are forwarded to the leader,
  which appends to its log and replicates to followers. The entry **commits**
  only once a **strict majority** (⌊n/2⌋+1) has persisted it to disk; only then
  is it applied to the state machine and acknowledged. Because two disjoint
  majorities cannot exist in the same cluster, at most one leader can make
  progress at a time → a **single linearizable history** → **no split-brain**. A
  minority partition cannot elect a leader (it can't reach a majority of votes)
  or accept writes; it stops serving them, by design, rather than diverge.
  This is why "lose a minority → fine; lose the majority → no writes" is not
  a policy choice but a mathematical consequence, and why the member count
  must be **odd** (an even N has the same majority threshold as N−1 while
  adding a failure point and a replication target).
- **The apiserver's statelessness is what makes the front trivially HA.** Every
  apiserver is an identical, stateless REST front over the *same* etcd ([Part 00
  ch.04](../00-foundations/04-control-plane-deep-dive.md)); an LB/VIP spreads
  clients across all of them and any can serve any request (linearizable reads
  go to etcd; cached reads from the apiserver's watch cache). So front-end HA =
  "add apiservers behind an LB" with no coordination. The *only* stateful,
  consensus-bound component is etcd, which is precisely why this chapter is
  90% about etcd and 10% about everything else.
- **MVCC is why etcd needs compaction *and* defrag, and the apiserver doesn't.**
  Every write creates a new key **revision**; reads can target old revisions
  (this is what `watch` and consistent lists are built on). History is bounded
  by **compaction** (drop everything below revision R), but compaction only
  marks pages free in the bbolt backend; the file does **not** shrink.
  **Defragmentation** rewrites the backend to actually return the space, and
  because it must hold the backend while rewriting, it **blocks that member**
  for its duration, hence one-member-at-a-time and off-peak. The Kubernetes
  apiserver auto-compacts (its `--etcd-compaction-interval`, default `5m0s`); etcd can *also*
  auto-compact (`--auto-compaction-mode/-retention`). Defrag is *not*
  automatic; it is the operator's scheduled job, and "compaction is on so
  we're fine" is the common mistake that ends in a slowly-growing,
  never-shrinking backend.
- **The space quota + alarm is a deliberate fail-safe, not a bug.**
  `--quota-backend-bytes` bounds the backend; exceeding it raises a **`NOSPACE`
  alarm** and etcd **rejects writes cluster-wide** (reads continue). This is
  *intentional*: a full etcd that kept accepting writes would corrupt or crash;
  read-only is the safe degradation. The alarm is **sticky**; it persists in
  the cluster's alarm state until **`etcdctl alarm disarm`**, even after you
  free space, so that an operator consciously confirms the cluster is healthy
  before writes resume. (Same shape for the `CORRUPT` alarm.) Understanding
  this is the difference between a 5-minute and a multi-hour etcd outage.
- **Stacked vs external is a coupling decision the recovery procedures
  inherit.** Stacked: one node = one apiserver + one etcd member, so a
  node-loss event is *simultaneously* an apiserver and an etcd-quorum event
  (lose 2 of 3 stacked nodes and you've lost 2 apiservers *and* etcd quorum at
  once). External etcd decouples them: apiserver nodes and etcd nodes fail
  independently, etcd is sized/tuned/secured in isolation, at the cost of more
  machines and a separate cluster to operate. The quorum math is identical
  either way; the topology only changes *which failures are correlated*, which
  is exactly what you reason about when sizing AZ spread.
- **Member replace ≠ snapshot restore: different invariants.** A still-quorate
  cluster has an authoritative current state; a replacement member must **catch
  up from the leader** (`member add` + a wiped data-dir + `--initial-cluster-
  state=existing`); a snapshot would inject *stale* state and a *foreign
  cluster ID*. A cluster that lost quorum has **no authoritative state to catch
  up from**; the snapshot *is* the new source of truth, so restore mints a
  **new cluster** (new ID/token) that every member is rebuilt from
  consistently. The apiserver doesn't care that the cluster ID changed (it
  reconnects), but the *etcd members* absolutely do, which is why you never
  mix the procedures.
- **Leader election makes redundant controllers safe and is itself a
  reconciled object.** `--leader-elect` makes controller-manager/scheduler
  contend for a `coordination.k8s.io/Lease`; the holder renews it within
  `leaseDurationSeconds`, and on holder death another acquires it after the
  lease expires. So N replicas → normally one active, and failover is automatic
  and bounded. The Lease does not fence a paused holder, so duplicated work is
  made harmless by `resourceVersion` conflicts at the API server, not by the
  Lease. It is the same level-triggered,
  declarative model as everything else ([Part 00
  ch.04](../00-foundations/04-control-plane-deep-dive.md)/[Part 11
  ch.02](02-operator-development.md)'s operator uses the *identical* mechanism):
  the control plane coordinating itself with the same primitives it offers
  workloads.

## Production notes

> **In production: 3 (or 5) control-plane nodes, odd etcd, apiservers behind an
> LB/VIP, spread across failure domains.** 3 stacked control-plane nodes
> (tolerate 1 loss) is the right default; 5 for large/critical; **never even**
> (no tolerance gain, slower writes, more to fail). Put each etcd member in a
> **different AZ/rack** so a single domain failure can't take the majority. A
> 3-member etcd with 2 members in one AZ tolerates **zero** AZ failures despite
> "having HA". Prefer **external etcd** for large/high-stakes clusters
> (independent failure domains, isolated tuning); stacked is fine for most.
> Keep control-plane ↔ kubelet version skew within support ([Part 08
> ch.01](../08-day-2-operations/01-cluster-lifecycle.md)).

> **In production: put etcd on fast, low-jitter SSD and treat its disk latency
> as the cluster's floor.** Every write blocks on a majority **fsync**; slow or
> jittery etcd disks are the classic cause of a sluggish/flapping control plane
> ([ch.09](09-performance-and-scalability.md) quantifies this: `etcd_disk_wal_fsync_duration_seconds` is the metric).
> Dedicated disks for etcd, no
> noisy neighbours, low-latency network between members; `--heartbeat-interval`
> /`--election-timeout` tuned to the inter-member RTT (defaults assume a tight
> LAN: too tight across regions causes spurious leader elections).

> **In production: schedule defrag (one member at a time, followers first then
> the leader), keep auto-compaction on, set the quota, and alert on backend
> size *before* the alarm.** Enable `--auto-compaction-mode`/`-retention`; run
> **defrag on a cron, sequentially across members, off-peak, the Raft leader
> last** (cluster-wide simultaneous defrag is a self-inflicted stall;
> defragging the leader mid-pass forces a needless re-election); set
> `--quota-backend-bytes` deliberately
> sized to your data and alert on `etcd_mvcc_db_total_size_in_bytes` approaching
> `etcd_server_quota_backend_bytes` and on `etcd_server_has_leader == 0` /
> `etcd_server_health_failures`, so you defrag/compact **before** `NOSPACE`,
> not after. **Rehearse the `alarm list → free space → alarm disarm`
> recovery**: the disarm step is the one teams forget under pressure.

> **In production: rehearse single-member replace and full-cluster restore as
> *distinct* runbooks.** A dead member in a quorate cluster is **member
> replace** (remove → wiped data-dir → `member add` → `--initial-cluster-state=existing`):
> **never** a snapshot restore. Total etcd loss is **restore
> the same snapshot into a fresh data-dir on every member** (a *new* logical
> cluster, repoint apiservers). Test restore on a schedule and validate the
> *cluster*, not just that etcd starts. Treat snapshots as Secrets and keep client and peer TLS on (sections 0
> and 4). Raw etcd access bypasses RBAC entirely ([Part 05
> ch.04](../05-security/04-secrets-and-cluster-hardening.md)). For
> declaratively-managed apps (the Bookstore), **GitOps makes the etcd restore
> optional**: rebuild cluster state from Git, restore only the PVC data ([Part
> 08 ch.02](../08-day-2-operations/02-backup-and-dr.md)).

> **In production (managed: EKS/GKE/AKS):** the provider runs etcd and the
> apiservers, sizes the quorum, handles HA across AZs, defrag/compaction,
> upgrades, and etcd backup/restore behind an SLA: **you cannot `etcdctl` it,
> snapshot it, or disarm its alarms**. What stays yours: assuming the provider's
> control-plane SLA is finite (design app availability so a brief control-plane
> blip doesn't take the *app* down: your already-running Pods keep serving),
> the **declarative state in Git**, and **PV data backup** ([Part 08
> ch.02](../08-day-2-operations/02-backup-and-dr.md)). Know exactly which layer
> the provider owns so you don't assume coverage you don't have.

## Quick Reference

```sh
# 3-control-plane kind cluster (real multi-member etcd quorum on a laptop)
kind create cluster --name bookstore-ha --config examples/bookstore/platform/ha-kind-3cp.yaml

# etcdctl into kind's etcd static Pod (the etcd image has no shell but ships
# etcdctl; the app pods don't, so they use `kubectl debug --profile=restricted`)
E0=$(kubectl -n kube-system get pod -l component=etcd -o jsonpath='{.items[0].metadata.name}')
ETCD="kubectl -n kube-system exec $E0 -- etcdctl \
  --cacert=/etc/kubernetes/pki/etcd/ca.crt --cert=/etc/kubernetes/pki/etcd/server.crt \
  --key=/etc/kubernetes/pki/etcd/server.key"
$ETCD --endpoints=https://127.0.0.1:2379 member list -w table                 # members; quorum = floor(n/2)+1
$ETCD --endpoints=https://127.0.0.1:2379 endpoint status --cluster -w table   # LEADER, DB SIZE, RAFT TERM/INDEX
$ETCD --endpoints=https://127.0.0.1:2379 endpoint health  --cluster -w table  # quorum heartbeat
$ETCD --endpoints=https://127.0.0.1:2379 alarm list                           # NOSPACE/CORRUPT: check FIRST
kubectl -n kube-system exec $E0 -- etcdctl --endpoints=<ONE-EP> \
  --cacert=/etc/kubernetes/pki/etcd/ca.crt --cert=/etc/kubernetes/pki/etcd/server.crt \
  --key=/etc/kubernetes/pki/etcd/server.key defrag   # ONE at a time, off-peak, LEADER LAST
$ETCD --endpoints=https://127.0.0.1:2379 alarm disarm                         # AFTER freeing space (sticky alarm!)

# A kubeadm-built node, kind included (managed = provider's, you can't):
ETCDCTL_API=3 etcdctl --endpoints=https://127.0.0.1:2379 \
  --cacert=/etc/kubernetes/pki/etcd/ca.crt --cert=/etc/kubernetes/pki/etcd/server.crt \
  --key=/etc/kubernetes/pki/etcd/server.key snapshot save snap.db
# single dead member, quorum held: member remove -> wipe data-dir -> member add
#   -> start etcd --initial-cluster-state=existing      (NO snapshot)
# total loss only: etcdutl snapshot restore --data-dir <FRESH>
#   --name <MEMBER> --initial-advertise-peer-urls https://<IP>:2380
#   --initial-cluster <ALL> --initial-cluster-token <NEW>
#   (a NEW logical cluster; repoint apiservers)
# for Kubernetes add --bump-revision 1000000 --mark-compacted to that restore

# The lines below leave out the endpoint and certificate flags used above.
# member replace through a learner (one learner at a time by default):
# add the learner, start it with --initial-cluster-state=existing, then promote
# it (retry until it is in sync with the leader)
etcdctl member add <NAME> --learner --peer-urls=https://<IP>:2380
etcdctl member promote <ID>
# move leadership on purpose: send it to the CURRENT leader's endpoint
etcdctl --endpoints=<LEADER-EP> move-leader <TARGET_ID>
# a read with no quorum (a member answers, the data can be stale)
etcdctl get <KEY> --consistency=s
# cluster ID and revision (a restore changes the ID)
etcdctl endpoint status -w fields | grep -E 'ClusterID|"Revision"'

# TLS on a control-plane node: the client and peer flags must be true
kubectl -n kube-system get pod -l component=etcd -o jsonpath='{.items[0].spec.containers[0].command}' | tr ',' '\n' | grep -E 'client-cert-auth'

# Component leader election (why running 3 ctrl-mgr/scheduler is safe)
kubectl -n kube-system get lease kube-scheduler kube-controller-manager
```

Minimal HA control-plane shape (the thing to provision):

```
   API LB / VIP : :6443
        |  (active-active; apiserver is STATELESS — add replicas freely)
        +-- apiserver x3        (any serves any request)
        +-- controller-manager x3   (1 leader via coordination.k8s.io/Lease)
        +-- scheduler         x3    (1 leader via coordination.k8s.io/Lease)
        +-- etcd: 3 (or 5) members, ODD, Raft         quorum = floor(n/2)+1
              stacked (kubeadm default)  OR  external (independent domains)
              spread across AZs/racks    quota set + auto-compact + sched defrag
```

Checklist:

- [ ] **TLS on** for client and peer (`--client-cert-auth=true`,
      `--peer-client-cert-auth=true`); port 2379 reached only from control-plane
      nodes (the section 3 probe proves it); no `--unsafe-no-fsync` outside the
      lab; snapshots handled as Secrets (section 4)
- [ ] **Odd** etcd (3 default / 5 large); **never even** (no tolerance gain);
      members spread across **failure domains** (no AZ holds the majority)
- [ ] Apiservers **active-active behind an LB/VIP**; ctrl-mgr & scheduler
      **`--leader-elect`** (redundant is safe: one active, and stale
      writes are rejected by `resourceVersion`)
- [ ] etcd on **fast low-jitter SSD**; `--heartbeat-interval`/`--election-
      timeout` matched to inter-member RTT
- [ ] **Auto-compaction on**, **defrag scheduled one-member-at-a-time off-peak,
      followers first then the Raft leader last** (leader defrag mid-pass =
      needless re-election), `--quota-backend-bytes` set, **`dbSize` alerted
      before `NOSPACE`**
- [ ] `NOSPACE` recovery rehearsed: `alarm list` → free/compact/defrag →
      **`alarm disarm`** (the sticky-alarm step teams forget)
- [ ] **Single-member replace** (member remove → wiped data-dir → `member add`
      → `--initial-cluster-state=existing`, **no snapshot**) vs **full-cluster
      restore** (same snapshot, fresh data-dir, **new logical cluster**): two
      distinct rehearsed runbooks
- [ ] Lose 1 of 3 → quorum holds; lose 2 of 3 → quorum-loss recovery understood;
      **app data (Postgres PVC) is independent of etcd**; GitOps recovers
      cluster state, PV backup recovers data ([Part 08
      ch.02](../08-day-2-operations/02-backup-and-dr.md))

## Test your understanding

> Try each before opening the answer drawer. The act of trying is the exercise; the answer is the check.

1. **Why is 3 etcd members better than 2, and why is 4 worse than 3?**
   <details><summary>Show answer</summary>

   Quorum = ⌊n/2⌋+1. With 3 members, quorum is 2; you can lose 1 and still write. With 2 members, quorum is 2; you can lose 0 and still write (any single failure stops writes; effectively "no HA"). With 4 members, quorum is 3; you can still only lose 1, the same as 3 members, but you've added a fourth member's failure surface and cross-DC latency. Even counts waste resources without improving tolerance. The useful counts are 3, 5, 7.

   </details>

2. **Your etcd cluster shows steady backend-DB growth and `etcd_disk_backend_commit_duration_seconds` p99 is climbing. What do you check and in what order?**
   <details><summary>Show answer</summary>

   (1) `etcdctl endpoint status`: is the DB size near the `--quota-backend-bytes` limit? If yes, you're about to get a `NOSPACE` alarm. (2) `etcdctl compact` and `etcdctl defrag`: post-compaction defrag releases space; do it one member at a time to avoid taking quorum offline. (3) `etcdctl alarm list`: if `NOSPACE` is set, after freeing space you must `etcdctl alarm disarm` (the sticky-alarm step everyone forgets). (4) Long-term: enable auto-compaction (`--auto-compaction-mode=periodic --auto-compaction-retention=8h`), raise the quota, and audit what's writing: runaway controllers writing to large Lease objects, large ConfigMaps, or huge audit events that aren't supposed to be in etcd.

   </details>

3. **The apiserver tail latency p99 is at 2s; etcd metrics are clean (sub-10ms fsync). What else could be the bottleneck?**
   <details><summary>Show answer</summary>

   apiserver tail latency without etcd contention usually points to: (a) admission webhooks (one slow webhook adds latency to every Create/Update: see [ch.01](01-admission-webhooks.md) and `apiserver_admission_webhook_admission_duration_seconds`); (b) APF queueing under load (see [ch.03](03-api-priority-and-fairness.md)); (c) the watch cache being undersized so cache-miss reads hit etcd directly; (d) audit logging to a slow sink (`apiserver_audit_event_total` vs egress latency); (e) authentication callouts to an external OIDC provider. Always check `apiserver_request_duration_seconds` broken down by `verb`, `resource`, and `subresource`: that tells you which layer is hot.

   </details>

4. **Hands-on: with the three-container lab (steps 8a and 9a), stop one
   member, then a second. What still answers, and what does not?**
   <details><summary>What you should see</summary>

   After stopping 1 of 3, quorum is preserved (2 of 3): writes and reads
   succeed, and the stopped member still shows as `started` in `member list`
   until someone removes it (step 8a). If you stopped the leader, writes fail
   until a new leader is elected, which took about 1.6 s at most in the
   recorded run (step 8b). After stopping 2 of 3, quorum is lost: `endpoint
   status` on the survivor shows `etcdserver: no leader`, `put` and the
   default `get` fail with `context deadline exceeded`, and only `get
   --consistency=s` answers, with data that may be stale. Through the API
   server, `kubectl create` and `kubectl get namespace` time out, and
   `/readyz` shows the etcd checks failing (step 9a). Recovery: start at least
   one stopped member. If its data directory is intact, the cluster regains
   quorum without a restore.

   </details>

5. **Distinguish "single member replace" from "full cluster restore": when does each apply?**
   <details><summary>Show answer</summary>

   **Single member replace**: one member's disk is corrupted/lost, but the cluster still has quorum (e.g. 2 of 3 healthy). Procedure: `etcdctl member remove` the bad one, wipe its data-dir, `etcdctl member add` it back with the same name, start with `--initial-cluster-state=existing`. The new member learns the keyspace from the leader via Raft. **No snapshot is used**; the cluster's live state is the source. **Full cluster restore**: you lost quorum (all members or majority gone). Procedure: use the most recent snapshot, `etcdutl snapshot restore` it to a fresh data-dir on each member (with that member's `--name` and `--initial-advertise-peer-urls https://<THIS-IP>:2380`, the full `--initial-cluster` and a new `--initial-cluster-token`; left out, the peer URL defaults to `http://localhost:2380`, which does not match that member's `--initial-cluster` entry, so the restore is rejected), then start every member on its restored data-dir as a new cluster (`--initial-cluster-state=new`, etcd's default; it is a flag of `etcd` itself, not of the restore). **This creates a NEW logical cluster** (new cluster ID), so all controllers/operators must reauthenticate, and any in-flight writes after the snapshot are lost. The two are entirely different runbooks; confusing them is a recovery incident on top of an outage.

   </details>

6. **A colleague says port 2379 is only on the control-plane subnet, so etcd needs no client certificates. What is wrong with that, and what do you check?**
   <details><summary>Show answer</summary>

   etcd listens on the node's own address (`--listen-client-urls`), and its Pod runs with host networking. A subnet limits which hosts route to the port, but a misrouted host, a second host on that subnet, or a compromised workload on the node still reaches it. The control that holds without the network is `--client-cert-auth=true`: the handshake fails for any client that lacks a certificate from the trusted CA (section 3 shows the refusal). NetworkPolicy does not fix it, because its effect on hostNetwork pods is undefined. Check the flags in section 0, rerun the probe in section 3 after each network change, and confirm that the firewall admits only control-plane nodes to 2379 and 2380.

   </details>

7. **A second `member add --learner` fails, and so does an early `member
   promote`. Why, and what do you do?**
   <details><summary>Show answer</summary>

   etcd allows one learner at a time by default (`--max-learners` is 1), so a
   second add is refused with `too many learner members in cluster`. A learner
   can be promoted only after its log has caught up with the leader's, so a
   promote sent before the learner has started fails with `can only promote a
   learner member which is in sync with leader`. Start the first learner with
   `--initial-cluster-state=existing`, retry `member promote` until it
   succeeds, and add the next learner after that. The [runtime configuration
   page][etcd-runtime] shows both messages and says to wait and retry a
   promote that fails. This run promoted on the first try; the wait depends on
   how much log the learner has to fetch (step 8c).

   </details>

8. **With two of three members down, which of `put`, `get`, `get
   --consistency=s` and `kubectl get namespace` work, and why?**
   <details><summary>Show answer</summary>

   Only `get --consistency=s` works. A write needs a majority, so `put`
   fails. The default `get` is linearizable and goes through Raft, so it
   needs the majority too and fails. A serializable read is answered from
   the member's own data without asking the quorum, so it works and may be
   stale. `kubectl get namespace` goes through the API server, which reads
   etcd with a quorum read, and it failed with `etcdserver: request timed
   out`. The list with `resourceVersion=0` timed out here too (step 9a),
   most likely because `limit=500` lets the API server delegate it to etcd
   once its watch cache is disconnected, so do not count on it. The API concepts
   page describes this under "Request rejection during cache
   initialization".

   </details>

9. **Why restore with `--bump-revision` and `--mark-compacted` for Kubernetes,
   and what does the cluster ID tell you?**
   <details><summary>Show answer</summary>

   `--bump-revision` moves the restored revision well past the old cluster's,
   and `--mark-compacted` marks every revision up to and including the bump as
   compacted, so watches and informer caches from before the restore are
   invalidated and clients list again instead of trusting stale state. The
   cluster ID tells you
   whether you are looking at the old cluster or a restored one: a restore
   writes a new ID, so a member restored from a snapshot is a new logical
   cluster and cannot rejoin the old one. In the run it changed from
   8388827428693427400 to 11131415297724528060 (step 9b).

   </details>

## Further reading

- **Rosso et al., _Production Kubernetes_, ch.1, "A Path to Production" & ch.2,
  "Deployment Models"**: control-plane architecture, HA topology (stacked vs
  external etcd, AZ spread), and etcd operability from a production standpoint:
  the operational backbone of this chapter.
- **Lukša, _Kubernetes in Action_ 2e, ch.3**: the control-plane components and
  etcd's role; pair with the book's HA / securing-the-control-plane material
  for the quorum and topology grounding this chapter deepens.
- Official: operating etcd for Kubernetes
  <https://kubernetes.io/docs/tasks/administer-cluster/configure-upgrade-etcd/>
  (backup/restore, the stop→restore→repoint sequence), the etcd operations
  guides: maintenance (compaction, defragmentation, space quota/alarms)
  <https://etcd.io/docs/latest/op-guide/maintenance/>, disaster recovery
  <https://etcd.io/docs/latest/op-guide/recovery/>, runtime reconfiguration
  (member add/remove)
  <https://etcd.io/docs/latest/op-guide/runtime-configuration/>, and the
  high-availability/HA topology options
  <https://kubernetes.io/docs/setup/production-environment/tools/kubeadm/ha-topology/>.
- etcd security guide, TLS and client certificate authentication:
  <https://etcd.io/docs/latest/op-guide/security/>
- etcd recovery guide, where `etcdctl` takes snapshots and `etcdutl` restores them:
  <https://etcd.io/docs/latest/op-guide/recovery/>
- Kubernetes ports and protocols, the etcd client API on control-plane nodes:
  <https://kubernetes.io/docs/reference/networking/ports-and-protocols/>
- etcd learner design, why a new member joins as a non-voting learner first:
  <https://etcd.io/docs/latest/learning/design-learner/>
- etcd failure modes, what a minority or majority failure does to requests:
  <https://etcd.io/docs/latest/op-guide/failures/>
- etcd API guarantees, linearizable and serializable reads:
  <https://etcd.io/docs/latest/learning/api_guarantees/>
- kubeadm HA with external etcd, the `etcd.external` configuration step 7c
  uses:
  <https://kubernetes.io/docs/setup/production-environment/tools/kubeadm/high-availability/>
- Kubernetes API concepts, resource versions and what each read semantic
  means:
  <https://kubernetes.io/docs/reference/using-api/api-concepts/>

[ch1906]: ../19-running-kubernetes-yourself/06-etcd-backup-restore-and-rebuild.md
