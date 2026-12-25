# 05: Reliability and disruptions

> Voluntary vs involuntary disruptions, the **PodDisruptionBudget**
> (`policy/v1`, minAvailable/maxUnavailable, `disruptionsAllowed`, the
> eviction API vs deletion, `unhealthyPodEvictionPolicy`), multi-replica +
> anti-affinity/spread for HA (cross-ref Part 04), graceful shutdown +
> readiness gating (cross-ref Part 01), PodReadinessGates, and **SLI/SLO/error
> budgets**, applied by adding PDBs for storefront/catalog/orders and proving
> a node drain respects them. Then measured through an ingress: failed
> requests during a rolling update and a drain, endpoint propagation timing,
> and which layer returns each 404, 502, 503 and 504, and a budget sized by
> quorum for a three-member etcd.

**Estimated time:** ~15 min read · ~100 min hands-on

**Prerequisites:** [Part 04 ch.02](../04-scheduling/02-affinity-taints-topology.md): anti-affinity / topology spread for HA · [Part 01 ch.02](../01-core-workloads/02-health-and-lifecycle.md): readiness gating and graceful shutdown · [Part 06 ch.01](01-observability-metrics.md): SLI/SLO measurement is what disruption budgets protect · [Part 02 ch.04](../02-networking/04-ingress.md): ingress controllers · [Part 02 ch.05](../02-networking/05-gateway-api.md): Gateway API routes

**You'll know after this:**

- distinguish voluntary from involuntary disruptions and what PDBs actually
  cover
- write `policy/v1` PodDisruptionBudgets with the right minAvailable /
  maxUnavailable
- explain how the eviction API differs from deletion and how
  `unhealthyPodEvictionPolicy` works
- define SLIs, SLOs and error budgets and tie them to alerting
- prove a `kubectl drain` of a Bookstore node respects the catalog PDB
- measure a rolling update and a drain by failed requests through an ingress
- read 404, 502, 503 and 504 by the layer that answered, and read route
  conditions
- roll out a workload that needs an accelerator when there is no spare unit
- size a budget for a quorum system by quorum, not replica count, and say what
  it refuses

<!-- tags: observability, slo, day-2, core-objects, ingress, rollout -->

## Why this exists

The Bookstore is observed ([ch.01–03](01-observability-metrics.md)) and
autoscaled ([ch.04](04-autoscaling.md)). But availability is not just "enough
replicas exist"; it is "enough replicas **stay Ready through the things that
take Pods away**". And Pods are taken away constantly in a healthy cluster:
every node OS patch, Kubernetes upgrade, autoscaler scale-down, and
`kubectl drain` evicts Pods **on purpose**. Without a guard, a routine
"upgrade the nodes one by one" drains every Pod on a node. If several catalog
replicas share that node, catalog loses them together during a **planned,
routine** operation. That is a self-inflicted outage.

A **PodDisruptionBudget (PDB)** is the contract that says "you may take my
Pods, but never more than *this many* at once". It converts "all replicas
vanish during a node upgrade" into "rolling, one at a time, capacity
preserved". This chapter is the reliability half of *Production Kubernetes*'s
[Application Considerations](#further-reading), and the single-instance/HA
reasoning of the [Singleton Service](#further-reading) pattern.

## Mental model

Two kinds of disruption. The distinction drives everything:

- **Involuntary**, not initiated by anyone: node hardware/kernel crash, OOM
  kill, network partition, the node simply disappears. A PDB does **not**
  protect against these (nobody asked permission). Your defence is
  **replicas + spread/anti-affinity** (Part 04 ch.02, already on catalog/
  storefront) so an involuntary loss removes *some* capacity, not all, plus
  good probes so traffic stops hitting the dead Pods.
- **Voluntary**: deliberately initiated: `kubectl drain` for a node upgrade,
  cluster-autoscaler/Karpenter scale-down ([ch.04](04-autoscaling.md)), and any
  eviction request. Evictions go through the **eviction API**, and **that** is
  what a PDB governs. A direct `kubectl delete pod` is voluntary too, but it
  skips the eviction API, so no PDB checks it.

A PDB declares a floor (`minAvailable: N` or `minAvailable: 75%`) or a ceiling
(`maxUnavailable`) on **healthy Pods of a selector**. The **eviction API**
(used by `kubectl drain`) checks it: evicting a Pod is allowed only if the
workload would *stay at or above the floor*; otherwise the eviction is
**refused** and the drain **blocks and retries** until the controller has
rescheduled a replacement elsewhere and it is Ready. That backpressure is the
PDB working: it paces voluntary disruption to the rate the workload can
absorb without losing capacity.

Critically: a PDB does **not** move or recreate Pods. It only **gates
evictions**. The Deployment controller still does the rescheduling; the PDB
just refuses to let the drain get ahead of it.

Reliability is the **stack**, not one feature:

| Layer | Mechanism | Where |
|---|---|---|
| Don't lose all replicas at once (involuntary) | replicas + topology spread + anti-affinity | Part 04 ch.02 |
| Don't lose too many at once (voluntary) | **PodDisruptionBudget** | this chapter |
| Don't drop in-flight requests when a Pod goes | readiness gating + SIGTERM + preStop + grace | [Part 01 ch.02](../01-core-workloads/02-health-and-lifecycle.md) |
| Know if you're meeting the bar | SLI / SLO / error budget | this chapter + [ch.01](01-observability-metrics.md) |

Availability is one of the three properties security protects, next to
confidentiality and integrity. A node patch is security work: it replaces a
kubelet or kernel that has a known fault. A PDB is an availability control,
and on a node patch it can slow the same work it should protect. A drain that
never finishes leaves the old node in service. Treat a stuck drain during a
patch as a security finding, not only as a scheduling delay.

## Threats and controls

A PDB sits where availability and patching meet. The rows below are the
threats this chapter owns. The rest link to the chapters that own them.

| Threat | Control taught here | Goes deeper |
|---|---|---|
| A node stays on an unpatched kubelet or kernel because its drain waits on a budget | Size `minAvailable` to what one node can lose, set `unhealthyPodEvictionPolicy: AlwaysAllow`, and watch `disruptionsAllowed` ([notice a refused patch](#3-notice-a-refused-patch), [a drain paced by the budget](#4-drain-a-node-and-watch-the-budget-pace-it)) | [08.01](../08-day-2-operations/01-cluster-lifecycle.md) |
| Someone lowers or deletes a budget to push a stuck drain through, unseen | Only named roles may change a PodDisruptionBudget. [Step 3](#3-notice-a-refused-patch) shows the workload's ServiceAccount cannot. Audit records a budget change when the audit policy covers it ([audit docs][audit]) | [05.01](../05-security/01-authn-authz-rbac.md), [05.08](../05-security/08-audit-detection-and-incident-response.md) |
| A compromised Pod keeps running because its budget refuses the eviction | A direct delete is not budget-checked, by design ([disruptions][disruptions]). [Step 3](#3-notice-a-refused-patch) deletes a Pod with its budget at zero. Use a direct delete on purpose and record it | [05.08](../05-security/08-audit-detection-and-incident-response.md) |
| One node failure removes every replica | Replicas and spread across nodes. A PDB cannot stop an involuntary loss | [04.02](../04-scheduling/02-affinity-taints-topology.md) |
| A drain takes a quorum system below its majority | Size `maxUnavailable` as replicas minus quorum, and read `disruptionsAllowed` before the window ([step 12](#12-a-budget-sized-by-quorum-on-three-etcd-members)) | [01.05](../01-core-workloads/05-statefulsets.md) |

The probes that decide when a Pod counts as Ready are owned by
[01.02](../01-core-workloads/02-health-and-lifecycle.md). This chapter
relies on them and does not repeat them.

## Diagrams

### `kubectl drain` blocked by a PDB (Mermaid, sequence)

```mermaid
sequenceDiagram
    autonumber
    participant Op as operator
    participant API as kube-apiserver (eviction API)
    participant PDB as catalog PDB (minAvailable 2)
    participant RS as catalog ReplicaSet
    Op->>API: kubectl drain node-A (cordon + evict its Pods)
    API->>PDB: evict catalog-1? (3 Ready, floor 2)
    PDB-->>API: allowed (would leave 2 ≥ 2)
    API-->>Op: catalog-1 evicted
    API->>PDB: evict catalog-2? (2 Ready, floor 2)
    PDB-->>API: DENIED (would leave 1 < 2)
    API-->>Op: 429 Too Many Requests, drain retries
    RS->>RS: schedule replacement for catalog-1 on node-B
    Note over RS: replacement becomes Ready (3 again)
    API->>PDB: evict catalog-2? (3 Ready, floor 2)
    PDB-->>API: allowed -> drain proceeds, one at a time
```

### SLO / error budget (ASCII)

```
 SLI  = a measured ratio of good events     e.g. 1 - (5xx / total)   [ch.01 PromQL]
 SLO  = the target for that SLI             e.g. 99.9% over 30 days
 Error budget = 100% - SLO                  e.g. 0.1% = ~43m unavailable / 30d

 ┌──── 30-day error budget (0.1%) ────────────────────────────────┐
 │ spent ████████░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░  remaining   │
 └────────────────────────────────────────────────────────────────┘
   budget left  -> you MAY take voluntary risk (drain, rollout, chaos)
   budget spent -> FREEZE risky changes, stabilise, raise reliability
   PDB minAvailable is sized so routine voluntary disruption fits the budget.
```

## Hands-on with the Bookstore

**Assumed working directory: the guide repo root (`full-guide/`).**

We will: (1) add PDBs for storefront/catalog/orders; (2) read the budget
before any eviction; (3) watch the budget refuse an eviction, and see that a
direct delete goes through; (4) drain a node on a **multi-node** kind cluster
(so a drain has somewhere to reschedule) and watch the budget pace it;
(5) measure a rolling update and a drain by failed requests through an
ingress, read 404, 502, 503 and 504, and roll out a scarce accelerator
(steps 6 to 11); (6) size a budget by the quorum of an etcd set and see what
it refuses (step 12).

The output blocks of steps 0 to 5 come from one scripted run on a shared kind
cluster of three nodes, a control-plane and two workers, whose node names
differ from yours. The script is `examples/security-lab/labs/06-05.sh` and its
transcript is `examples/security-lab/evidence/06-05.txt`. The run's namespace
was
`p06-finish-pdb` where this chapter says `bookstore`. A line that would print
it is elided with `# ...`, except in the drain output, where it is shown as it
came. The front-tier Pods were stand-ins, described in step 2. Step 0 builds
three workers, so a spread that gives one Pod per node on your cluster gave two
and one on the lab's. Step 12 has a cluster of its own.

The measured part, steps 6 to 11, comes from a second script,
`examples/security-lab/labs/06-05-zero-downtime.sh`. Its recording is steps
`5a` to `5x` in the same transcript. It is tier A: a kind cluster of its own,
`p06-05-zd`, with one control plane and two workers. From
`full-guide/` (the working directory this chapter assumes), run
`bash examples/security-lab/labs/06-05-zero-downtime.sh`.
The script refuses to run if a cluster of that name exists, and it refuses a
remote Docker engine (`DOCKER_HOST` set, or a Docker context that is not a
local socket). Run it only against a machine you own.
It needs Docker, `curl`, `jq` and about 1.3 GiB of memory for the node
containers (measured: 900, 204 and 203 MiB), and it ran for 21 minutes. It
downloads kind, kubectl and helm at pinned releases and checks each against a
published SHA-256. The recording is a runner recording: it ran on a GitHub
Actions runner, not on the lab host, and the transcript header gives the run
URL. It uses no cloud account. Its numbers are one recording, and the header
also says the middle rows of section 7 moved between earlier runs. Run the
script to get your own.

Step 12 is recorded by a third script,
`examples/security-lab/labs/06-05-quorum.sh`, in steps 5y to 5ag of the same
transcript. The chapter's numbering goes on from 11 to 12, and the
transcript's letters are named only in the text. From `full-guide/`, run
`bash examples/security-lab/labs/06-05-quorum.sh`. It is tier A, with a kind
cluster of its own, `p06-05-q`, one control plane and two workers. The cluster
is separate because the lab cordons and stops workers. The script refuses to
run if a cluster of that name exists, and it refuses a remote Docker engine. It
needs Docker, `curl` and `jq`, and it downloads kind and kubectl at pinned
releases, each checked against a published SHA-256. Its work directory is
under `$HOME/.cache`, because Colima shares only `$HOME` with its VM and a
kind mount from anywhere else arrives empty. Set `LAB_TMPDIR` to use another
directory under `$HOME`. Its three etcd members run the etcd 3.7.0 image,
pinned by digest, and it uses no cloud account. The node containers used
584, 117 and 207 MiB (about 0.9 GiB together, measured) and the run took 3
minutes. The recording is a runner recording, not one from the lab host, and
the transcript header gives the run URL. The header also names the worker that
held two members, `p06-05-q-worker2`. The scheduler decides that, so run the
script to see your own spread.

**Start here directly.** From the repository root, `make lab-start CH=06.05`
brings a local kind cluster of four nodes to step 1, with step 0 done
([how it works](../examples/labs/README.md)). It covers steps 1 to 4.

### 0. Prerequisites: a multi-node cluster (self-bootstrapping)

A single-node kind cluster cannot demonstrate a drain (no other node to
reschedule onto, and draining the only node evicts everything). Reuse the
**Part 04 ch.02** multi-node pattern. Save as `kind-multinode.yaml` (infra,
not a Bookstore manifest):

```yaml
# kind-multinode.yaml: 1 control-plane + 3 workers (same pattern as Part 04
# ch.02; the dedicated DB node/taint is omitted here; not needed for PDBs).
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
nodes:
  - role: control-plane
  - role: worker
  - role: worker
  - role: worker
```

```sh
kind delete cluster --name bookstore 2>/dev/null || true
kind create cluster --name bookstore --config kind-multinode.yaml
kubectl get nodes        # 1 control-plane + 3 workers

# Rebuild + load images, then the cumulative chain (ch.01 step 0 in full):
cd examples/bookstore/app
for s in catalog orders payments-worker storefront; do docker build -t bookstore/$s:dev ./$s; done
cd ../../..
for s in catalog orders payments-worker storefront; do kind load docker-image bookstore/$s:dev --name bookstore; done
```

```sh
kubectl apply -f examples/bookstore/raw-manifests/00-namespace.yaml
kubectl apply -f examples/bookstore/raw-manifests/05-serviceaccounts-rbac.yaml
kubectl apply -f examples/bookstore/raw-manifests/15-catalog-config.yaml
kubectl apply -f examples/bookstore/raw-manifests/16-db-credentials.yaml
kubectl apply -f examples/bookstore/raw-manifests/35-priorityclasses.yaml
kubectl apply -f examples/bookstore/raw-manifests/12-redis.yaml   # catalog is Ready only with its cache
kubectl apply -f examples/bookstore/raw-manifests/20-postgres-statefulset.yaml
kubectl rollout status statefulset/postgres -n bookstore
kubectl apply -f examples/bookstore/raw-manifests/10-catalog-deploy.yaml
kubectl apply -f examples/bookstore/raw-manifests/11-storefront-deploy.yaml
kubectl apply -f examples/bookstore/raw-manifests/14-orders-deploy.yaml
kubectl apply -f examples/bookstore/raw-manifests/40-services.yaml
kubectl apply -f examples/bookstore/raw-manifests/21-db-migrate-job.yaml   # schema
# catalog/orders carry DB_DSN; gate on the schema Job before asserting
# readiness (their /readyz pings Postgres but not table existence).
kubectl wait --for=condition=complete job/db-migrate -n bookstore --timeout=120s
kubectl rollout status deployment/catalog -n bookstore
```

(catalog's `topologySpreadConstraints` are `DoNotSchedule`, on this 3-worker
cluster the 3 replicas spread one-per-node, which is exactly what makes the
PDB demo meaningful: draining one node evicts exactly one catalog Pod.)

### 1. Add PodDisruptionBudgets

New file
[`examples/bookstore/raw-manifests/84-pdb.yaml`](../examples/bookstore/raw-manifests/84-pdb.yaml). The objects are **built-in** `policy/v1` (no CRD; dry-runs cleanly). One PDB per
front-line workload, `minAvailable` sized to the **real replica counts**:

```yaml
apiVersion: policy/v1
kind: PodDisruptionBudget
metadata: { name: catalog, namespace: bookstore }
spec:
  minAvailable: 2                    # of 3 catalog replicas (10-): ≤1 down at a time
  selector: { matchLabels: { app: catalog } }   # EXACT 10- pod-template label
  unhealthyPodEvictionPolicy: AlwaysAllow
---
apiVersion: policy/v1
kind: PodDisruptionBudget
metadata: { name: storefront, namespace: bookstore }
spec:
  minAvailable: 1                    # of 2 storefront replicas (11-): keep UI up
  selector: { matchLabels: { app: storefront } }
  unhealthyPodEvictionPolicy: AlwaysAllow
---
apiVersion: policy/v1
kind: PodDisruptionBudget
metadata: { name: orders, namespace: bookstore }
spec:
  minAvailable: 1                    # of 2 orders replicas (14-): ≤1 down
  selector: { matchLabels: { app: orders } }
  unhealthyPodEvictionPolicy: AlwaysAllow
```

> **Sizing & selector decisions (in the manifest header).** `minAvailable`
> matches each Deployment's replica count: catalog 3→2 (tolerate one node
> down), storefront 2→1, orders 2→1. The selectors are the **exact** pod
> labels of each Deployment's template (`app: catalog|storefront|orders`), a
> PDB whose selector matches no Pods is silently useless; one matching
> *multiple* workloads is a classic mistake. **payments-worker gets no PDB on
> purpose**: it is KEDA-scaled and may legitimately be at **0** replicas
> ([ch.04](04-autoscaling.md)), so a `minAvailable` PDB would be meaningless
> and could even wedge a drain, autoscaled/scale-to-zero consumers are the
> documented exception. `unhealthyPodEvictionPolicy: AlwaysAllow` (stable since
> 1.31) lets the
> eviction API remove **not-Ready** Pods even below the budget floor, without
> it, a set already below its floor *plus* a crashed Pod can **deadlock** a
> drain forever (the broken Pod can't be evicted, so the node never drains).

```sh
kubectl apply -f examples/bookstore/raw-manifests/84-pdb.yaml
```

<!-- gate: output -->
```text
poddisruptionbudget.policy/catalog created
poddisruptionbudget.policy/storefront created
poddisruptionbudget.policy/orders created
```

```sh
kubectl get pdb -n bookstore
```

<!-- gate: output -->
```text
NAME         MIN AVAILABLE   MAX UNAVAILABLE   ALLOWED DISRUPTIONS   AGE
catalog      2               N/A               1                     1s
orders       1               N/A               1                     0s
storefront   1               N/A               1                     1s
```

`ALLOWED DISRUPTIONS` is `.status.disruptionsAllowed`, the **live headroom**:
with 3 Ready catalog Pods and floor 2, exactly **1** may be evicted right now.
storefront and orders have 2 Ready Pods and a floor of 1, so each allows 1 as
well. A budget allows the Ready Pods above its floor, and a workload with no
Ready Pods has none above it.

### 2. Read the budget before an eviction

The eviction API checks the budget, so read it before any drain. The describe
output shows the numbers the check uses:

```sh
kubectl describe pdb catalog -n bookstore | sed -n '1,20p'
```

<!-- gate: output -->
```text
Name:           catalog
# ...
Min available:  2
Selector:       app=catalog
Status:
    Allowed disruptions:  1
    Current:              3
    Desired:              2
    Total:                3
Events:                   <none>
```

`Current` counts the Ready Pods that match the selector, and `Desired` is the
floor. `Allowed disruptions` is their difference, never below zero. The lab's
three front tiers were stand-ins: busybox sleepers with the chapter's labels,
the chapter's ServiceAccounts and the restricted settings, ready ten seconds
after they start. The Bookstore catalog needs its database to report Ready.
The budgets were the chapter's own `84-pdb.yaml`.

> **Eviction vs `kubectl delete pod`.** A PDB only constrains the **eviction
> API** (what `drain` uses). `kubectl delete pod` is a *direct delete* and is
> **not** PDB-checked, it will remove the Pod regardless. So a PDB protects
> you from *orderly* operations (drain/upgrade/scale-down), not from someone
> force-deleting Pods. Node upgrades on managed clusters use the eviction API,
> so the PDB does its job there. [Step 3](#3-notice-a-refused-patch) runs both
> paths on the lab cluster.

### 3. Notice a refused patch

This is the stuck-drain case from the threats table. A budget set to the full
replica count, which a careless reviewer might write, lets no eviction through.
Set `minAvailable` to 3, the catalog replica count, and read the budget:

```sh
kubectl patch pdb catalog -n bookstore --type merge -p '{"spec":{"minAvailable":3}}'
```

<!-- gate: output -->
```text
poddisruptionbudget.policy/catalog patched
```

```sh
kubectl get pdb catalog -n bookstore
```

<!-- gate: output -->
```text
NAME      MIN AVAILABLE   MAX UNAVAILABLE   ALLOWED DISRUPTIONS   AGE
catalog   3               N/A               0                     2s
```

Now ask the eviction API for one catalog Pod. This is the request `kubectl
drain` makes for each Pod on a node:

```sh
POD=$(kubectl get pods -n bookstore -l app=catalog -o jsonpath='{.items[0].metadata.name}')
printf '{"apiVersion":"policy/v1","kind":"Eviction","metadata":{"name":"%s","namespace":"bookstore"}}' "$POD" > eviction.json
kubectl create --raw /api/v1/namespaces/bookstore/pods/$POD/eviction -f eviction.json
```

<!-- gate: output -->
```text
Error from server (TooManyRequests): Cannot evict pod as it would violate the pod's disruption budget.
```

The refusal is a `429`, and the drain retries it. The describe output shows why:

```sh
kubectl describe pdb catalog -n bookstore | sed -n '1,20p'
```

<!-- gate: output -->
```text
Name:           catalog
# ...
Min available:  3
Selector:       app=catalog
Status:
    Allowed disruptions:  0
    Current:              3
    Desired:              3
    Total:                3
Events:                   <none>
```

A direct delete is not budget-checked. Delete the same Pod, and the Deployment
replaces it:

```sh
kubectl delete pod "$POD" -n bookstore
kubectl wait --for=jsonpath='{.status.readyReplicas}'=3 deployment/catalog -n bookstore --timeout=120s
kubectl get pods -n bookstore -l app=catalog --no-headers | awk '{print $1, $2, $3}'
```

<!-- gate: output -->
```text
deployment.apps/catalog condition met
catalog-59cfcf98bc-kmg64 1/1 Running
catalog-59cfcf98bc-ld59l 1/1 Running
catalog-59cfcf98bc-x7l4c 1/1 Running
```

The delete went through with the budget at zero, so the budget does not guard
direct deletes. Only the eviction path does. Deletes you make on purpose need a
record, which is the audit trail in the threats table.

The workload's own ServiceAccount cannot change the budget or request an
eviction, so a compromised Pod cannot lower the floor to get past it:

```sh
kubectl auth can-i update poddisruptionbudgets.policy -n bookstore --as=system:serviceaccount:bookstore:catalog-sa
kubectl auth can-i create pods/eviction -n bookstore --as=system:serviceaccount:bookstore:catalog-sa
```

<!-- gate: output -->
```text
no
```

<!-- gate: output -->
```text
no
```

Restore the budget to the chapter's value, and the allowance returns:

```sh
kubectl patch pdb catalog -n bookstore --type merge -p '{"spec":{"minAvailable":2}}'
kubectl get pdb catalog -n bookstore
```

<!-- gate: output -->
```text
poddisruptionbudget.policy/catalog patched
```

<!-- gate: output -->
```text
NAME      MIN AVAILABLE   MAX UNAVAILABLE   ALLOWED DISRUPTIONS   AGE
catalog   2               N/A               1                     35s
```

### 4. Drain a node and watch the budget pace it

This is the drain that step 3's eviction request stood in for. Choose the
worker that runs the most catalog Pods and does **not** run postgres. postgres
is a single replica whose Pod can only run on the node that holds its volume,
and no PDB covers it. Draining that node takes the database down until the
node comes back. List where the Pods run, then choose:

```sh
kubectl get pods -n bookstore -o wide --sort-by=.spec.nodeName | awk '{print $1, $2, $3, $7}'
```

The fourth column is the node. On the lab cluster the first worker held two
catalog Pods, one storefront and one orders, and the second held one of each:

<!-- gate: output -->
```text
NAME READY STATUS NODE
catalog-59cfcf98bc-kmg64 1/1 Running lab-worker
catalog-59cfcf98bc-ld59l 1/1 Running lab-worker
orders-775657dddc-8jzqw 1/1 Running lab-worker
storefront-67f7fbd969-cqcnt 1/1 Running lab-worker
catalog-59cfcf98bc-x7l4c 1/1 Running lab-worker2
orders-775657dddc-9ftct 1/1 Running lab-worker2
storefront-67f7fbd969-mmw6x 1/1 Running lab-worker2
```

The commands pick a worker that runs a catalog Pod and not `postgres-0`:

```sh
PG=$(kubectl get pod postgres-0 -n bookstore -o jsonpath='{.spec.nodeName}')
NODE=$(kubectl get pods -n bookstore -l app=catalog -o jsonpath='{range .items[*]}{.spec.nodeName}{"\n"}{end}' \
  | grep -v -x "$PG" | sort | uniq -c | sort -rn | awk 'NR==1 {print $2}')
echo "draining $NODE"
```

<!-- gate: output -->
```text
draining lab-worker
```

Watch the budget in a second shell with `kubectl get pdb catalog -n bookstore
-w`, and run the drain:

```sh
kubectl drain "$NODE" --ignore-daemonsets --delete-emptydir-data --timeout=240s
```

`--ignore-daemonsets` leaves the DaemonSet Pods alone, because they are per
node. `--delete-emptydir-data` acknowledges that the Pods use `emptyDir`
scratch, which the drain discards. That is safe here only because the workers
hold stateless tiers: a StatefulSet's PersistentVolume is bound to its claim
and survives the drain untouched, and the flag must not be copied onto a
stateful drain in the belief that it is safe there. `--timeout` stops the
command from retrying forever, which a stuck budget would otherwise allow.

The drain cordons the node, then asks the eviction API for every Pod on it at
once. The lab's output, with the repeated retries trimmed:

<!-- gate: output -->
```text
node/lab-worker cordoned
Warning: ignoring DaemonSet-managed Pods: kube-system/kindnet-rm62x, kube-system/kube-proxy-pfxbz
evicting pod p06-finish-pdb/storefront-67f7fbd969-cqcnt
evicting pod p06-finish-pdb/catalog-59cfcf98bc-kmg64
evicting pod p06-finish-pdb/catalog-59cfcf98bc-ld59l
evicting pod p06-finish-pdb/orders-775657dddc-8jzqw
error when evicting pods/"catalog-59cfcf98bc-ld59l" -n "p06-finish-pdb" (will retry after 5s): Cannot evict pod as it would violate the pod's disruption budget.
evicting pod p06-finish-pdb/catalog-59cfcf98bc-ld59l
error when evicting pods/"catalog-59cfcf98bc-ld59l" -n "p06-finish-pdb" (will retry after 5s): Cannot evict pod as it would violate the pod's disruption budget.
# ...
pod/catalog-59cfcf98bc-kmg64 evicted
pod/orders-775657dddc-8jzqw evicted
pod/storefront-67f7fbd969-cqcnt evicted
# ...
evicting pod p06-finish-pdb/catalog-59cfcf98bc-ld59l
pod/catalog-59cfcf98bc-ld59l evicted
node/lab-worker drained
```

The first catalog eviction fitted the budget, and the second did not. The
second is the `429` from step 3, and the drain does not give up on it: it
retries every five seconds, here seven times, until the replacement for the
first Pod was Ready on the other worker and the budget allowed one more.
The other two tiers each had a spare Pod, so their evictions went straight
through. The lab polled the budget every two seconds while the drain ran. The
distinct readings, in order, with the budget's name, its floor and its allowed
disruptions, show the budget used up, restored and used up again:

<!-- gate: output -->
```text
catalog 2 1
catalog 2 0
catalog 2 1
catalog 2 0
```

That is the budget pacing the drain. It converted the node's two catalog Pods
into two evictions a replacement apart, so catalog never fell below two Ready
Pods. A drain does not wait for the replacements it triggers, though. Once
the second eviction was admitted the drain was finished, and its replacement
was still starting. The Pods then sat on the second worker, with one catalog
Pod not yet Ready:

```sh
kubectl get pods -n bookstore -o wide --sort-by=.spec.nodeName | awk '{print $1, $2, $3, $7}'
```

<!-- gate: output -->
```text
NAME READY STATUS NODE
catalog-59cfcf98bc-565kd 0/1 Running lab-worker2
catalog-59cfcf98bc-hjmdc 1/1 Running lab-worker2
catalog-59cfcf98bc-x7l4c 1/1 Running lab-worker2
orders-775657dddc-9ftct 1/1 Running lab-worker2
orders-775657dddc-hqblr 1/1 Running lab-worker2
storefront-67f7fbd969-mmw6x 1/1 Running lab-worker2
storefront-67f7fbd969-rkvlz 1/1 Running lab-worker2
```

Once that Pod is Ready the budgets read what they did before the drain. Read
them, and uncordon the node:

```sh
kubectl get pdb -n bookstore
kubectl uncordon "$NODE"
```

<!-- gate: output -->
```text
NAME         MIN AVAILABLE   MAX UNAVAILABLE   ALLOWED DISRUPTIONS   AGE
catalog      2               N/A               1                     2m6s
orders       1               N/A               1                     2m5s
storefront   1               N/A               1                     2m6s
```

<!-- gate: output -->
```text
node/lab-worker uncordoned
```

Two things can keep a drain waiting, and the lab saw the first. A budget at zero
holds an eviction until a replacement is Ready, as above. And a replacement
needs a node that the spread rules allow. catalog's `DoNotSchedule` hostname
spread takes `nodeTaintsPolicy: Ignore` for taints by default, so a node that
taints exclude still counts as a spread domain ([Part 04
ch.02](../04-scheduling/02-affinity-taints-topology.md)). On the lab cluster the
stand-ins had no spread constraint, so the replacements went to the other
worker at once. On a cluster where catalog does carry the constraint, a
replacement can stay Pending while the drained node is cordoned, and the drain
waits with it. Watch `kubectl get pods -o wide` during your drain.

**Check your work.** From the repository root, `make lab-check CH=06.05` tells
you which points of this lab are done and which are not yet.
It covers steps 1 to 4. The later steps are scripts with clusters of their own.
For the drain it reads only that a node was cordoned and then uncordoned, not
that Pods were evicted.

### 5. Connection draining recap (why the PDB alone isn't enough)

A PDB keeps *enough Pods Ready*; it does not stop the *evicted* Pod from
dropping its in-flight requests. That is the Part 01 ch.02 contract, still in
force on every Bookstore workload. When a Pod is deleted, the control plane
starts marking it not ready in the Service endpoints at once, in parallel with the
kubelet running the native `preStop.sleep: 5`. The sleep holds SIGTERM back
until the proxies have stopped sending. Then the Go process does a graceful
`srv.Shutdown(...)` within `terminationGracePeriodSeconds: 30`, and that is
what lets in-flight requests finish. [Section 8](#8-endpoint-propagation-timed)
times the order. PDB + graceful shutdown together = a node upgrade with **no
capacity loss**, and in-flight requests get to finish first. See
[Part 01 ch.02](../01-core-workloads/02-health-and-lifecycle.md).

> **PodReadinessGates** extend "Ready" beyond the container probes: a Pod is
> Ready only when its probes pass **and** every custom condition in
> `spec.readinessGates` is `True` (a controller, e.g. a cloud load-balancer, sets it once the Pod is registered in the external LB). This closes the
> race where Kubernetes considers a Pod Ready but the external LB has not yet
> added it; relevant on managed clusters with LB-backed Services/Ingress.

### 6. A rolling update measured through the ingress

**Run it with its script.** The blocks in steps 6 to 11 show what
[labs/06-05-zero-downtime.sh](../examples/security-lab/labs/06-05-zero-downtime.sh)
runs, so do not paste them as they stand.

Steps 0 to 5 measured budgets and drains, not requests. The next six steps
put traffic through an ingress and count the failed requests while a
Deployment rolls and while a node drains. The count is the result. They come
from the second script, and its transcript steps are named `5a` to `5x`, so a
step called 5e below is the transcript's label, not a section of this chapter.
The numbers are one recording from a runner. Read them as a size, not as
constants.

The lab builds a kind cluster of its own, `p06-05-zd`, with one control plane
and two workers on Kubernetes v1.37.0. The edge is Traefik chart 42.2.0
(Traefik v3.7.16), which serves Ingress and Gateway API. Both namespaces carry
the `restricted` Pod Security label, every workload we wrote carries the
baseline of [Part 01 ch.01](../01-core-workloads/01-pods.md) (Traefik, from the
chart, carries all of it except that it mounts its ServiceAccount token, which
it needs to watch what it routes), and a default-deny ingress
NetworkPolicy has explicit allows (step 5c). Traefik's API is switched on
without authentication so that the watcher can read its backend list, and only
the app namespace can reach it. That is for a lab cluster and nothing else.
Step 5a checks each tool, the chart and the Gateway API CRDs against a
published SHA-256 before the cluster is built. Two of its five lines:

<!-- gate: output -->
```text
kind v0.33.0: sha256 aee6151561422756... matches the pin and the published value
kubectl v1.37.2: sha256 c04487523e7aa7d1... matches the pin and the published value
```

Traefik runs in its own namespace, and its GatewayClass is accepted:

```bash
kubectl -n "$EDGE" get pods
kubectl get ingressclass,gatewayclass
```
<!-- gate: output -->
```text
NAME                       READY   STATUS    RESTARTS   AGE
traefik-5d94f79576-sn2tl   1/1     Running   0          15s
# ...
NAME                                             CONTROLLER                      ACCEPTED   AGE
gatewayclass.gateway.networking.k8s.io/traefik   traefik.io/gateway-controller   True       13s
```

The app is four Pods behind a Service and an Ingress. It is a small Python
program that starts listening 4 s after its container starts, as a service
that loads something does, and that drains on SIGTERM. `edge` and `workers`
are shell functions of the lab script, not commands you have. `workers`
lists the worker node names. `edge` sends one request through the ingress and
prints the status, the body and the time:

```bash
edge "$HOST" /
```
<!-- gate: output -->
```text
200 web-7f7778c9-hbqc6 (0.0 s)
```

The load is a fortio Pod that sends 100 requests per second through the
ingress, plus one stream per second that lasts 6 s. A watcher Pod prints, on
one clock, when a deleted Pod leaves the EndpointSlice and when Traefik stops
choosing it. The load Pods, the watcher and Traefik run on the control-plane
node, so a drain of a worker never evicts them. The lab's app namespace is
`p06-05-app`, and the output below shows it as it came.

The footprint is measured, not estimated. After the rolls, `docker stats` read
900.4, 203.7 and 202.8 MiB for the three node containers, which is about
1.3 GiB, and the host's memory pressure stayed at zero:

```bash
docker stats --no-stream --format 'table {{.Name}}\t{{.MemUsage}}\t{{.CPUPerc}}' "$CP" "$W1" "$W2"
cat /proc/pressure/memory 2>/dev/null || echo 'no /proc/pressure/memory on this host'
```
<!-- gate: output -->
```text
NAME                      MEM USAGE / LIMIT     CPU %
p06-05-zd-control-plane   900.4MiB / 15.61GiB   17.29%
p06-05-zd-worker          203.7MiB / 15.61GiB   3.52%
p06-05-zd-worker2         202.8MiB / 15.61GiB   1.94%
# ...
some avg10=0.00 avg60=0.00 avg300=0.00 total=188
full avg10=0.00 avg60=0.00 avg300=0.00 total=133
```

fortio prints `Code <status> : <count>`. Three codes need a reading that the
number does not give:

- `Code 204` is a stream cut before its end. The lab runs fortio with its
  standard client, which turns an OK response whose body cannot be read to the
  end into 204 ([fortio source][fortio-src]).
- `Code -1` is a socket error, not an HTTP status.
- `Code 502` is Traefik's answer when the upstream refused the connection or
  closed it before answering ([Traefik source][traefik-proxy-src]).

This measures an ingress controller that watches EndpointSlices, here Traefik.
kube-proxy's ClusterIP path ([Part 02 ch.02](../02-networking/02-services.md)),
IPVS, a cloud load balancer's deregistration delay and PodReadinessGates were
not measured. [Cited, not run](#cited-not-run) lists them.

### 7. The negative control, then four fixes, one at a time

Each row adds one change to the row above it. The first row is the negative
control: no readiness probe, no preStop hook and a 2 s grace period. Each row
is two rolling restarts (`kubectl rollout restart`, then a wait for the
rollout and 8 s) under 105 s of load: about 10,500 fast requests and 100
streams.

| Step | Change added | Fast requests failed | Streams cut or failed | Fewest ready |
|---|---|---|---|---|
| 5e | none (negative control) | 862 of 10,496 (8.2 %, all 502) | 14 of 102 (8 cut, 6 x 502) | 3 |
| 5f | readiness probe | 24 (13 socket errors, 11 x 502) | 6 of 96 | 3 |
| 5g | grace period 30 s | 8 (socket errors) | 4 of 102 | 3 |
| 5h | preStop sleep 5 s | 0 | 0 of 102 | 3 |
| 5i | `maxUnavailable: 0` | 0 | 0 of 102 | 4 |

**5e, the negative control.** The Deployment has `grace=2`, no readiness probe
and no preStop. The app listens only 4 s after it starts, and without a probe
the new Pod is Ready from the start. Traefik can send it requests that it
refuses, and a refused connection is a 502. That is the likely cause of most
of the 862, but the transcript does not split them by cause. The last line is
the slowest time Traefik took to stop choosing a deleted Pod, 1585 ms:

<!-- gate: output -->
```text
100 requests per second for 105 s over two rolling restarts, each answered at once (fast):
Code 200 : 9634 (91.8 %)
Code 502 : 862 (8.2 %)
All done 10496 calls (plus 8 warmup)

one request per second, each a 6 s stream (long; Code 204 is a stream cut before its end):
Code 200 : 88 (86.3 %)
Code 204 : 8 (7.8 %)
Code 502 : 6 (5.9 %)
All done 102 calls (plus 6 warmup)

fewest ready endpoints during the rolls: 3
slowest Traefik fence: 1585 ms; Pods left the EndpointSlice after 1725 to 2226 ms
```

**5f, fix 1: a readiness probe.** The probe is an `httpGet` on `/healthz`,
port 8080, every second. The failed fast requests fell from 862 to 24:

<!-- gate: output -->
```text
Code  -1 : 13 (0.1 %)
Code 200 : 10472 (99.8 %)
Code 502 : 11 (0.1 %)
# ...
Code  -1 : 4 (4.2 %)
Code 200 : 90 (93.8 %)
Code 502 : 2 (2.1 %)
```

**5g, fix 2: a 30 s grace period.** The grace period decides how long an open
stream may keep running after SIGTERM. The streams are what it is for: 6
failed in 5f and 4 in 5g, and the count is not zero. The 24 and the 8 fast
failures are both small, and the middle rows moved between runs (see the end
of this section), so do not read 24 to 8 as an effect of the grace period.
The residual failures in 5g are requests sent to a Pod that has already closed
its listener (the propagation race); the preStop sleep in 5h removes them. The
cut-stream effect of the grace period shows in 5v and 5w (section 11), where 2
s cuts both 20 s generations and 30 s does not.

<!-- gate: output -->
```text
Code  -1 : 8 (0.1 %)
Code 200 : 10488 (99.9 %)
# ...
Code  -1 : 2 (2.0 %)
Code 200 : 98 (96.1 %)
Code 502 : 2 (2.0 %)
```

**5h, fix 3: a preStop sleep of 5 s.** The API server refuses a sleep that is
longer than the grace period, so the grace period has to be raised first. This
step is a deliberate failure. With the 2 s grace period of the earlier rows,
the Deployment with the sleep is refused. `refused.yaml` is the script's
Deployment template with those two numbers:

```bash
kubectl apply -f refused.yaml
```
<!-- gate: output -->
```text
The Deployment "web" is invalid: spec.template.spec.containers[0].lifecycle.preStop.sleep: Invalid value: 5: must be non-negative and less than terminationGracePeriodSeconds (2)
```

The check is in `validateSleepAction` ([Kubernetes source][k8s-validation]).
With the grace period at 30 s, `lifecycle: {preStop: {sleep: {seconds: 5}}}`
is accepted. The roll then shows no failed request and no cut stream:

<!-- gate: output -->
```text
Code 200 : 10496 (100.0 %)
# ...
Code 200 : 102 (100.0 %)
# ...
fewest ready endpoints during the rolls: 3
slowest Traefik fence: 2151 ms; Pods left the EndpointSlice after 5198 to 8397 ms
```

The sleep has to be longer than the slowest reaction of the proxy during a
roll, and here that reaction took up to 2151 ms. A zero sleep cannot cover it,
and 5 s does. Traefik's `providersThrottleDuration`, the minimum time between
two provider events before a new configuration is applied, defaults to 2 s
([Traefik options][traefik-options]). That is the likely cause of a lag of
about 2 s. The transcript shows the lag, not its cause.

**5i, fix 4: `maxUnavailable: 0`.** The failures were already zero, so this
change does not lower them. It raises the floor. The fewest ready endpoints
went from 3 to 4, because the old Pod is kept until its replacement is Ready.
That is the capacity argument, and it needs room for the surge Pod, which
section 11 shows is not free:

<!-- gate: output -->
```text
fewest ready endpoints during the rolls: 4
slowest Traefik fence: 2105 ms; Pods left the EndpointSlice after 5393 to 8387 ms
```

The Deployment the rows end with, reduced to the lines these steps changed.
The rest is the baseline of
[Part 01 ch.01](../01-core-workloads/01-pods.md):

```yaml
spec:
  replicas: 4
  strategy:
    rollingUpdate: {maxSurge: 1, maxUnavailable: 0}
  template:
    spec:
      terminationGracePeriodSeconds: 30
      containers:
        - name: app
          readinessProbe:
            httpGet: {path: /healthz, port: 8080}
            periodSeconds: 1
          lifecycle:
            preStop: {sleep: {seconds: 5}}
```

> **In production:** the grace period is at least the preStop sleep plus the
> longest request the app must finish. The sleep is at least
> the slowest reaction of your own proxy during a roll, which you measure the
> way section 8 does. The sizing rule is in
> [Part 01 ch.02](../01-core-workloads/02-health-and-lifecycle.md).

How much the rows agree between runs is limited. The transcript header says
that in three earlier runs of earlier versions of the script the rows with
some of the fixes moved a lot from run to run (from 0 to 2.4 percent of the
fast requests failed), that the rows with every fix stayed at zero, and that
the first roll with no fix failed 4.1 to 9.0 percent of the fast requests
every time. Only those two statements hold across runs: partial fixes failed up to 2.4
percent of the fast requests, and all the fixes together failed none.

### 8. Endpoint propagation, timed

Step 5j deletes three Pods, one after another, and logs when each deletion
reaches the EndpointSlice and Traefik. The endpoint is marked not ready at
once (`ready=false`, `terminating=true`), but it stays in the EndpointSlice
until the Pod is gone, so the removal times below are bounded by the sleep and
the shutdown, not by propagation. The numbers to size the sleep against are
the `ready=false` and fence times. When a Pod gets its deletion timestamp, the
kubelet runs the preStop hook and, at the same time, the control plane marks
the Pod's endpoint not ready. Only after the hook does the Pod get SIGTERM
([Pod termination][k8s-termination]). The times are measured from the moment
the watcher sees the deletion timestamp. The loop, and the conditions of
the EndpointSlice one second after the first delete:

```bash
for i in 1 2 3; do
  p=$(kubectl -n "$NS" get pod -l app=web -o jsonpath='{.items[?(@.status.phase=="Running")].metadata.name}' | cut -d' ' -f1)
  kubectl -n "$NS" delete pod "$p" --wait=false
  sleep 1
  [ "$i" = 1 ] && kubectl -n "$NS" get endpointslice -l kubernetes.io/service-name=web -o jsonpath='{range .items[0].endpoints[*]}{.targetRef.name} ready={.conditions.ready} serving={.conditions.serving} terminating={.conditions.terminating}{"\n"}{end}'
  sleep 13
done
```
<!-- gate: output -->
```text
pod "web-6889485d8-cnksw" deleted from p06-05-app namespace
web-6889485d8-mdm4c ready=true serving=true terminating=false
web-6889485d8-cnksw ready=false serving=true terminating=true
web-6889485d8-sqhpw ready=true serving=true terminating=false
web-6889485d8-qz2bs ready=true serving=true terminating=false
web-6889485d8-2cwjh ready=false serving=false terminating=false
```

The deleted Pod, `cnksw`, is `ready=false serving=true terminating=true`. It
is no longer ready, it still serves, and it is terminating. The Pod `2cwjh` is
a replacement that is not ready yet: `ready=false serving=false
terminating=false`. The watcher's lines for the first Pod:

```bash
kubectl -n "$NS" logs poller --since-time="$since"
```
<!-- gate: output -->
```text
03:45:02.952 web-6889485d8-cnksw deletion requested
03:45:02.960 web-6889485d8-cnksw EndpointSlice: ready=false after 8 ms
03:45:02.960 ready endpoints: 3
03:45:03.063 web-6889485d8-cnksw Traefik: fenced, no new requests after 111 ms
03:45:08.521 ready endpoints: 4
03:45:08.669 web-6889485d8-cnksw EndpointSlice: endpoint removed after 5717 ms
03:45:10.597 web-6889485d8-cnksw Traefik: dropped from the backend list after 7645 ms
```

For that Pod the EndpointSlice marks it `ready=false` after 8 ms, long before
any SIGTERM. Traefik stops choosing it after 111 ms. The endpoint leaves the
EndpointSlice after 5717 ms, which fits the 5 s sleep plus a short shutdown,
and Traefik drops it from its list after 7645 ms. The other two deletions
follow the same order. Across the three, `ready=false` came after 1 to 12 ms,
the fence after 93 to 145 ms, and the drop after 7.4 to 7.6 s.

Traefik does not drop a terminating endpoint at once. Its Ingress provider
skips an endpoint whose `serving` condition is false, and it keeps a
terminating endpoint in the list marked as fenced
([Traefik source][traefik-ingress-src]). The load balancer skips a fenced
server for new requests while other servers exist
([Traefik source][traefik-wrr-src]). The backend list in the watcher's lines
is read from Traefik's API, `/api/http/services`, with the `fenced` flag.

These are idle numbers. During a roll the slowest fence was 1585 ms in 5e and
2151 ms in 5h, so the sleep must be sized for the roll, not for this table.
The number to put in your sleep is the slowest reaction of your own data path,
measured the same way during a roll. This lab measured Traefik only. The rule
programming of kube-proxy and the target registration of a cloud load balancer
were not measured, so do not copy these numbers onto them. The same point
without the numbers is in
[Part 01 ch.02](../01-core-workloads/02-health-and-lifecycle.md).

### 9. A node drain under the same traffic, and the drain recipe

A PodDisruptionBudget (PDB) paces evictions. It does not limit a rolling
update: Deployments and StatefulSets are not limited by PDBs during rolling
upgrades, although the Pods a roll deletes count against the budget
([disruptions][disruptions]). For a stateless tier of four, a budget that
allows one Pod at a time is:

```yaml
apiVersion: policy/v1
kind: PodDisruptionBudget
metadata:
  name: web
  namespace: p06-05-app
spec:
  maxUnavailable: 1
  unhealthyPodEvictionPolicy: AlwaysAllow
  selector:
    matchLabels:
      app: web
```

`maxUnavailable: 1` keeps meaning one Pod when `replicas` changes. The
`AlwaysAllow` policy and a budget that blocks every drain are covered in
[step 1](#1-add-poddisruptionbudgets) and
[step 3](#3-notice-a-refused-patch).

The recipe, shown with the output of step 5k:

1. Read the budget with `kubectl -n "$NS" get pdb web`, and check that
   `ALLOWED DISRUPTIONS` is not 0.
2. Cordon the node: `kubectl cordon "$NODE"`.
3. Drain it with a timeout: `kubectl drain "$NODE" --ignore-daemonsets
   --delete-emptydir-data --timeout=150s`. The flags are explained in
   [step 4](#4-drain-a-node-and-watch-the-budget-pace-it).
4. Watch the refusals and the retries, which step 4 also shows.
5. When the maintenance is done, run `kubectl uncordon "$NODE"`. Drain one
   node at a time.

Step 1 on the lab's budget, then the drain of steps 2 to 4:

```bash
kubectl -n "$NS" get pdb web
```
<!-- gate: output -->
```text
NAME   MIN AVAILABLE   MAX UNAVAILABLE   ALLOWED DISRUPTIONS   AGE
web    N/A             1                 1                     3s
```

```bash
kubectl drain "$NODE" --ignore-daemonsets --delete-emptydir-data --timeout=150s
```
<!-- gate: output -->
```text
node/p06-05-zd-worker2 already cordoned
# ...
evicting pod p06-05-app/web-6889485d8-qz2bs
evicting pod p06-05-app/web-6889485d8-mdm4c
# ...
pod/web-6889485d8-qz2bs evicted
# ...
pod/web-6889485d8-mdm4c evicted
node/p06-05-zd-worker2 drained
```

The first eviction fitted the budget. The second was refused twice, with the
429 retries of step 4 elided here, and went through after the first Pod's
replacement was Ready. The budget paced the drain to one Pod at a time.

Do not reach for `--disable-eviction` to get past a refusal. The flag makes
`kubectl drain` delete the Pods instead of evicting them, and its help text
says it bypasses the PodDisruptionBudget checks
([kubectl source][kubectl-drain-src]). It removes the one check that keeps the
tier serving while the node empties.

Under the traffic of section 6, with all four fixes, 9,000 of 9,000 fast
requests and 90 of 90 streams succeeded, and the fewest ready endpoints was 3:

<!-- gate: output -->
```text
Code 200 : 9000 (100.0 %)
# ...
Code 200 : 90 (100.0 %)
# ...
fewest ready endpoints during the drain: 3
```

Step 5l is a deliberate failure: the same drain of the other worker with the
Deployment back on the negative-control configuration (no probe, no sleep, a
2 s grace period). The budget paced it the same way, with one refusal, and the
budget does not protect a request that is in flight:

<!-- gate: output -->
```text
Code 200 : 8862 (98.5 %)
Code 502 : 138 (1.5 %)
# ...
Code 200 : 87 (96.7 %)
Code 204 : 3 (3.3 %)
# ...
fewest ready endpoints during the drain: 3
```

The negative control lost 138 of 9,000 fast requests to 502 and cut 3 of 90
streams, where the drain with every fix lost none. The same recipe serves
node maintenance such as a kernel patch. The budget keeps enough Pods Ready,
and section 7's fixes keep each request.

### 10. 404, 502, 503 and 504: which layer answered

The four codes come from different layers, and the access log records which
one answered. Read it before the route or the Service. Each row is one fault
from steps 5m to 5s, and the last column is what to read first:

| Fault | Status | Access log: OriginStatus / router | Read first |
|---|---|---|---|
| Host header that no router matches | 404 `404 page not found` | 0 / none | the Ingress HOSTS column |
| Service selector typo, no ready endpoint | 503 `no available server` | 0 / a router | EndpointSlice `endpoints=null`, or endpoints all `ready=false` (readiness failing: `kubectl get pods`, then describe the Pod); `describe ingress` shows `empty:80 ()` |
| backend resets the connection (`/reset`) | 502 `Bad Gateway` | 502 / a router | the app, not the route |
| Service points at a port nothing listens on | 502 `Bad Gateway` | 502 / a router | EndpointSlice `port=8081`, container port 8080 |
| backend slower than the proxy's header timeout | 504 `Gateway Timeout` after 2.0 s | 504 / a router | the proxy's timeout (2 s here) |
| HTTPRoute with a missing Service | 500, empty body | 0 / a router | `ResolvedRefs=False (BackendNotFound)` |
| HTTPRoute whose hostname no listener matches | 404 `404 page not found` | 0 / none | `Accepted=False (NoMatchingListenerHostname)` |
| healthy HTTPRoute | 200 | not logged | `Accepted=True`, `ResolvedRefs=True` |

`OriginStatus` is the status the backend returned, or the status Traefik
computed when it could not reach the backend or got no proper answer. A value
of 0 means the request was never proxied: no router matched, or Traefik
answered itself ([Traefik access logs][traefik-logs]). So 0 with no router is
routing, a 404. 0 with a router is either nothing to send to (503) or a route
that is itself an error (500). A nonzero value means Traefik talked to a
backend, or tried to: 502 and 504. A 404 or 503 with a nonzero `OriginStatus`
came from the backend, so read the app's log.

Each fault is one request through `edge`. The status line of the first five:

```bash
edge nothing.example.test /

edge empty.example.test /

edge "$HOST" /reset

edge badport.example.test /

edge "$HOST" '/slow?s=5'
```
<!-- gate: output -->
```text
404 404 page not found (0.0 s)
# ...
503 no available server (0.0 s)
# ...
502 Bad Gateway (0.0 s)
# ...
502 Bad Gateway (0.0 s)
# ...
504 Gateway Timeout (2.0 s)
```

This 503 depends on `allowEmptyServices=true`, which the chart sets
(`traefik/values.yaml` lines 321 and 344 in chart 42.2.0, rendered as
`--providers.kubernetesingress.allowEmptyServices=true`) and Traefik itself
does not (default `false`, [docs][traefik-ingress-prov]). Without it a Service
with no endpoints has no router and answers 404, so a 404 also means check the
EndpointSlice.

The 503 case has a Service whose selector reads `app=wbe`, so no Pod matches.
The Ingress shows the backend `empty:80 ()` and no events, and the
EndpointSlice shows `endpoints=null` (step 5n). The 504 is the lab's choice:
Traefik runs with a 2 s response header timeout
(`serverstransport.forwardingtimeouts.responseheadertimeout`), and the app
answers after 5 s. The default is 0, which means no timeout
([Traefik options][traefik-options]).

The access log for those requests is one JSON line each. The lab turns the
access log on with a filter for status codes 400 to 599, so the 200 from the
healthy route has no line:

```bash
kubectl -n "$EDGE" logs deploy/traefik --since-time="$TRI" | jq -cR 'fromjson? | select(.DownstreamStatus != null) | {RequestHost, RequestPath, DownstreamStatus, OriginStatus, Router: (.RouterName // "none")}'
```
<!-- gate: output -->
```text
{"RequestHost":"nothing.example.test","RequestPath":"/","DownstreamStatus":404,"OriginStatus":0,"Router":"none"}
{"RequestHost":"empty.example.test","RequestPath":"/","DownstreamStatus":503,"OriginStatus":0,"Router":"p06-05-app-empty-empty-example-test@kubernetes"}
{"RequestHost":"zd.example.test","RequestPath":"/reset","DownstreamStatus":502,"OriginStatus":502,"Router":"p06-05-app-web-zd-example-test@kubernetes"}
{"RequestHost":"badport.example.test","RequestPath":"/","DownstreamStatus":502,"OriginStatus":502,"Router":"p06-05-app-badport-badport-example-test@kubernetes"}
{"RequestHost":"zd.example.test","RequestPath":"/slow?s=5","DownstreamStatus":504,"OriginStatus":504,"Router":"p06-05-app-web-zd-example-test@kubernetes"}
{"RequestHost":"missing.example.test","RequestPath":"/","DownstreamStatus":500,"OriginStatus":0,"Router":"httproute-p06-05-app-missing-backend-gw-p06-05-app-zd-ep-web-0-13cfe262fc13a4263c6b@kubernetesgateway"}
{"RequestHost":"app.other.test","RequestPath":"/","DownstreamStatus":404,"OriginStatus":0,"Router":"none"}
```

A 502 that the app sends itself is logged the same way as one Traefik
computed, so the access log alone cannot tell them apart. In step 5o the
backend resets the connection, which Traefik reports as 502. When the route
and the Service look right, read the app's own log next.

The last two rows come from Gateway API. The Gateway is accepted and
programmed, and each route carries its own conditions:

```bash
kubectl -n "$NS" get gateway zd -o jsonpath='{range .status.conditions[*]}{.type}={.status} ({.reason}){"\n"}{end}'
kubectl -n "$NS" get httproute -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{range .status.parents[*].conditions[*]}  {.type}={.status} ({.reason}){"\n"}{end}{end}'
```
<!-- gate: output -->
```text
Accepted=True (Accepted)
Programmed=True (Programmed)
# ...
missing-backend
  Accepted=True (Accepted)
  ResolvedRefs=False (BackendNotFound)
ok
  Accepted=True (Accepted)
  ResolvedRefs=True (ResolvedRefs)
wrong-host
  Accepted=False (NoMatchingListenerHostname)
  ResolvedRefs=True (ResolvedRefs)
```

The Gateway API spec says a request that matches no rule attached to its
parent gets a 404, and a request that would go to an invalid `backendRef` gets
a 500 ([HTTPRoute spec][gwapi-src]). The run shows the same. The route
`wrong-host` has the hostname `app.other.test`, no listener hostname matches
it, and the request got a 404. The route `missing-backend` names a Service
that does not exist, and its request got an empty 500. A cross-namespace
reference with no ReferenceGrant gives `RefNotPermitted`, which
[Part 02 ch.05](../02-networking/05-gateway-api.md) covers and this lab did
not run.

The status codes are Traefik's. An EOF, or any other network error
that is not a timeout (a refused connection, a reset), gives 502, a network
timeout gives 504, no server to pick gives
503, and any other error gives 500 ([Traefik source][traefik-proxy-src],
[Traefik source][traefik-wrr-src]). Another controller can choose differently,
and nothing is claimed for one here.

One setup detail came from an earlier run, and the committed run has the fixed
values. The Traefik Gateway provider reads the controller's own Service
through a watch of its own, and its whole configuration build returns early
when it cannot read it ([Traefik source][traefik-gw-src]). The controller's
namespace therefore has to be in the provider's watch list. Without it, the
GatewayClass stayed `Unknown`, no Gateway or route got a status, and every
host served by a Gateway API route answered 404 (the Ingress hosts kept
working). The values file of this lab lists both namespaces for
`kubernetesGateway`.

### 11. Rolling out when there is no spare accelerator

The lab uses a stand-in: a fake extended resource, `example.com/gpu`, written
into each worker's node status. There is no device and no device plugin, so
this shows the scheduling arithmetic and says nothing about the quality of
real GPU scheduling. An extended resource is a whole number. A Pod asks for it
under `resources.limits`, and it cannot be overcommitted, so request and limit
are equal ([extended resources][k8s-extended-use]). To advertise it, patch the
node's `status`. The `~1` in the path is an escaped `/`, and `allocatable`
follows from `capacity` a moment later ([node task][k8s-extended]). Step 5t
gives each worker one unit:

```bash
for n in $(workers); do kubectl patch node "$n" --subresource=status --type=json -p '[{"op":"add","path":"/status/capacity/example.com~1gpu","value":"1"}]'; done
kubectl get nodes -o custom-columns='NAME:.metadata.name,GPU:.status.allocatable.example\.com/gpu'
```
<!-- gate: output -->
```text
node/p06-05-zd-worker patched
node/p06-05-zd-worker2 patched
# ...
NAME                      GPU
p06-05-zd-control-plane   <none>
p06-05-zd-worker          1
p06-05-zd-worker2         1
```

The `infer` Deployment has two Pods, each asking for one unit, so the two
workers are full. Step 5u is a deliberate failure. With `maxSurge: 1` and
`maxUnavailable: 0` the roll needs a surge Pod, and the surge Pod needs a
third unit that does not exist:

```bash
kubectl -n "$NS" get deploy infer -o jsonpath='maxSurge={.spec.strategy.rollingUpdate.maxSurge} maxUnavailable={.spec.strategy.rollingUpdate.maxUnavailable} gpu={.spec.template.spec.containers[0].resources.limits.example\.com/gpu}{"\n"}'
kubectl -n "$NS" rollout restart deploy/infer
sleep 20
kubectl -n "$NS" get pod -l app=infer -o custom-columns='NAME:.metadata.name,PHASE:.status.phase,NODE:.spec.nodeName'
kubectl -n "$NS" get events --field-selector reason=FailedScheduling -o jsonpath='{.items[-1:].message}{"\n"}'
kubectl -n "$NS" rollout status deploy/infer --timeout=20s
```
<!-- gate: output -->
```text
maxSurge=1 maxUnavailable=0 gpu=1
# ...
deployment.apps/infer restarted
# ...
NAME                     PHASE     NODE
infer-5cc98d6b76-fmxzg   Running   p06-05-zd-worker2
infer-5cc98d6b76-k554d   Running   p06-05-zd-worker
infer-69cbc44cff-l7bhf   Pending   <none>
# ...
0/3 nodes are available: 1 node(s) had untolerated taint(s), 2 Insufficient example.com/gpu. preemption: 0/3 nodes are available: 1 Preemption is not helpful for scheduling, 2 No preemption victims found for incoming pod.
# ...
Waiting for deployment "infer" rollout to finish: 1 out of 2 new replicas have been updated...
error: timed out waiting for the condition
```

The surge Pod stays `Pending`. The control plane is tainted, and the two
workers have no unit left, so the event reads `2 Insufficient
example.com/gpu`. `rollout status` times out, and both old Pods keep running,
so the service is up and the rollout is stuck. The arithmetic of `maxSurge`
and `maxUnavailable` is in
[Part 01 ch.04](../01-core-workloads/04-replicasets-and-deployments.md).

Step 5v uses `maxSurge: 0` and `maxUnavailable: 1`. The old Pod goes first,
its unit goes to the new Pod, and the roll is serial. The Deployment has a 30 s
grace period and a 5 s sleep, and `infer.yaml` is the script's Deployment
template with those numbers. Two 20 s generations were started before the
roll, each a request that lasts 20 s:

```bash
kubectl -n "$NS" get deploy infer -o jsonpath='grace={.spec.template.spec.terminationGracePeriodSeconds} preStop={.spec.template.spec.containers[0].lifecycle.preStop.sleep.seconds}{"\n"}'
kubectl apply -f infer.yaml
kubectl -n "$NS" rollout status deploy/infer --timeout=180s | tail -n 1
```
<!-- gate: output -->
```text
grace=30 preStop=5
# ...
deployment.apps/infer configured
# ...
deployment "infer" successfully rolled out
# ...
the roll took 34 seconds
# ...
two 20 s generations, started before the roll:
Code 200 : 2 (100.0 %)
All done 2 calls (plus 0 warmup)
# ...
what the old Pods logged (container runtime timestamps):
[k554d] 2026-12-12T03:51:23.303Z stream start
[fmxzg] 2026-12-12T03:51:23.304Z stream start
[k554d] 2026-12-12T03:51:32.054Z SIGTERM: 1 connection(s) open, 1 busy
[k554d] 2026-12-12T03:51:43.308Z stream done
[fmxzg] 2026-12-12T03:51:43.309Z stream done
[k554d] 2026-12-12T03:51:43.692Z drained, exiting
[fmxzg] 2026-12-12T03:51:54.307Z SIGTERM: 1 connection(s) open, 0 busy
[fmxzg] 2026-12-12T03:51:54.908Z drained, exiting
```

Both generations finished with 200. Read the log for what protected each one.
Pod `k554d` got SIGTERM while its generation was still running, and the
stream finished 11 s later, inside the grace period, before the Pod exited.
The Pod `fmxzg` got SIGTERM at 03:51:54, after its generation had finished at
03:51:43, so nothing was in flight when it stopped. The roll is serial, so the
second Pod waited for the first.

Step 5w repeats the roll with a 2 s grace period and no preStop sleep. It is a
deliberate failure:

```bash
kubectl -n "$NS" get deploy infer -o jsonpath='grace={.spec.template.spec.terminationGracePeriodSeconds} preStop={.spec.template.spec.containers[0].lifecycle.preStop.sleep.seconds}{"\n"}'
kubectl -n "$NS" rollout restart deploy/infer
kubectl -n "$NS" rollout status deploy/infer --timeout=180s | tail -n 1
```
<!-- gate: output -->
```text
grace=2 preStop=
# ...
deployment.apps/infer restarted
# ...
deployment "infer" successfully rolled out
# ...
the roll took 15 seconds
# ...
two 20 s generations, started before the roll:
Code 204 : 2 (100.0 %)
All done 2 calls (plus 0 warmup)
# ...
what the old Pods logged (container runtime timestamps):
[qrbbr] 2026-12-12T03:52:26.051Z stream start
[z7t87] 2026-12-12T03:52:26.052Z stream start
[qrbbr] 2026-12-12T03:52:29.836Z SIGTERM: 1 connection(s) open, 1 busy
[z7t87] 2026-12-12T03:52:37.414Z SIGTERM: 1 connection(s) open, 1 busy
```

Both Pods got SIGTERM with a busy connection, and neither logged "stream done"
or "drained", so both generations were cut: `Code 204 : 2`. The roll took 15
s instead of 34 s. Two settings changed together, the grace period and the
sleep, so the 19 s is not all the grace period. The trade is the one the
numbers show. A short grace period makes a fast roll and cuts what is in
flight. A long one protects it, and the roll then lasts as long as the longest
generation.

Sizing for scarcity, tied to these numbers:

- With N units and N replicas, a roll with no spare unit is serial, and
  capacity is N - 1 while it runs. `maxSurge: 0` accepts that. A spare unit is
  the other way out, and it costs an accelerator that idles.
- The grace period has to cover the longest generation. The 20 s generations
  of step 5v fit in 30 s. A generation of 60 s would not.
- A drain of a node that holds a unit evicts its Pod, and the replacement
  stays Pending because every other unit is in use. Capacity is N - 1 until
  the node is uncordoned, and a PDB with `maxUnavailable: 1` then allows no
  further eviction. This was not run here, see
  [Cited, not run](#cited-not-run).
- `maxUnavailable: 0` needs a spare unit. Without one, the surge Pod of
  step 5u waits forever.

### 12. A budget sized by quorum, on three etcd members

**Run it with its script.** The blocks in this step show what
[labs/06-05-quorum.sh](../examples/security-lab/labs/06-05-quorum.sh) runs,
so do not paste them as they stand.

A budget follows what the application needs to keep working. For etcd that
is the quorum, `(n/2)+1` with integer division, so three members tolerate the
loss of 1 and five tolerate 2 ([etcd FAQ][etcd-faq]; the failure-tolerance
table is in
[11.08](../11-advanced-production-patterns/08-ha-control-plane-and-etcd.md)).
So `maxUnavailable` is the replicas minus the quorum: 1 for three members, 2
for five. Upstream offers
`maxUnavailable: 1`, which follows a set as it scales, or `minAvailable` at
the quorum size, which "allows more disruptions at once" ([PDB
task][k8s-pdb-task]). A Deployment habit of `minAvailable: 1` is wrong for a
quorum: with one of three members etcd cannot take writes, and that budget
lets a drain leave it there. An [etcd operator](../11-advanced-production-patterns/18-a-stateful-operator.md) keeps
the number right when members are added or removed.

The set is a three-member etcd 3.7.0 StatefulSet on the two workers of a kind
cluster of its own. From `full-guide/`, the script
`examples/security-lab/labs/06-05-quorum.sh` writes these files and runs the
steps below. The namespace carries the `restricted` Pod Security labels
([Part 05 ch.02](../05-security/02-pod-security.md)), and a default-deny
ingress policy leaves one allow, from the members to each other:

```yaml
# ns.yaml
apiVersion: v1
kind: Namespace
metadata:
  name: p06-05-q
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/enforce-version: latest
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/audit-version: latest
    pod-security.kubernetes.io/warn: restricted
    pod-security.kubernetes.io/warn-version: latest
```

```yaml
# netpol.yaml
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny-ingress, namespace: p06-05-q}
spec: {podSelector: {}, policyTypes: [Ingress]}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-members, namespace: p06-05-q}
spec:
  podSelector: {matchLabels: {app: etcd}}
  policyTypes: [Ingress]
  ingress:
    - from: [{podSelector: {matchLabels: {app: etcd}}}]
      ports: [{port: 2379}, {port: 2380}]
```

The StatefulSet carries the baseline of
[Part 01 ch.01](../01-core-workloads/01-pods.md). Four settings are specific
to a quorum system. `publishNotReadyAddresses` lets the members find each
other before any of them is Ready. `podManagementPolicy: Parallel` starts all
three together ([01.05](../01-core-workloads/05-statefulsets.md) teaches it), because a member is not Ready until a quorum exists, and the
default `OrderedReady` starts the next member only after the last is Ready
([StatefulSet][k8s-statefulset]). The spread constraint is a preference
(`ScheduleAnyway`), so the scheduler decides how many members share a node.
And the data directory is a claim on the default StorageClass, which is
node-local here and binds on first use, so each claim stays with the node its
member first ran on ([PV node affinity][k8s-pv-affinity]).

```yaml
# etcd.yaml
apiVersion: v1
kind: ServiceAccount
metadata: {name: etcd, namespace: p06-05-q}
automountServiceAccountToken: false
---
apiVersion: v1
kind: Service
metadata: {name: etcd, namespace: p06-05-q}
spec:
  clusterIP: None
  publishNotReadyAddresses: true   # members find each other before any is Ready
  selector: {app: etcd}
  ports: [{name: client, port: 2379}, {name: peer, port: 2380}]
---
apiVersion: apps/v1
kind: StatefulSet
metadata: {name: etcd, namespace: p06-05-q}
spec:
  replicas: 3
  serviceName: etcd
  podManagementPolicy: Parallel    # a member is not Ready until a quorum exists
  selector: {matchLabels: {app: etcd}}
  template:
    metadata: {labels: {app: etcd}}
    spec:
      serviceAccountName: etcd
      automountServiceAccountToken: false
      terminationGracePeriodSeconds: 10
      securityContext:
        runAsNonRoot: true
        runAsUser: 65532
        runAsGroup: 65532
        fsGroup: 65532
        seccompProfile: {type: RuntimeDefault}
      topologySpreadConstraints:
        - {maxSkew: 1, topologyKey: kubernetes.io/hostname, whenUnsatisfiable: ScheduleAnyway, nodeTaintsPolicy: Honor, labelSelector: {matchLabels: {app: etcd}}}
      containers:
        - name: etcd
          image: registry.k8s.io/etcd@sha256:6ecefbe2510c4a30573a62a4d6dd175acf881ca67003fcd91849a16df7a724d5 # 3.7.0-0
          command: [etcd]
          args:
            - --name=$(POD_NAME)
            - --data-dir=/var/lib/etcd/data
            - --listen-client-urls=http://0.0.0.0:2379
            - --advertise-client-urls=http://$(POD_NAME).etcd.p06-05-q.svc.cluster.local:2379
            - --listen-peer-urls=http://0.0.0.0:2380
            - --initial-advertise-peer-urls=http://$(POD_NAME).etcd.p06-05-q.svc.cluster.local:2380
            - --initial-cluster-token=p06-05-q
            - --initial-cluster=etcd-0=http://etcd-0.etcd.p06-05-q.svc.cluster.local:2380,etcd-1=http://etcd-1.etcd.p06-05-q.svc.cluster.local:2380,etcd-2=http://etcd-2.etcd.p06-05-q.svc.cluster.local:2380
            - --initial-cluster-state=new
          env:
            - {name: POD_NAME, valueFrom: {fieldRef: {fieldPath: metadata.name}}}
            - {name: ETCDCTL_ENDPOINTS, value: "http://127.0.0.1:2379"}
            - {name: ETCDCTL_COMMAND_TIMEOUT, value: 5s}
          ports: [{name: client, containerPort: 2379}, {name: peer, containerPort: 2380}]
          readinessProbe: {httpGet: {path: /health, port: 2379}, periodSeconds: 2, timeoutSeconds: 2, failureThreshold: 2}
          resources: {requests: {cpu: 50m, memory: 64Mi}, limits: {memory: 256Mi}}
          securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: [ALL]}}
          volumeMounts: [{name: data, mountPath: /var/lib/etcd}, {name: tmp, mountPath: /tmp}]
      volumes: [{name: tmp, emptyDir: {}}]
  volumeClaimTemplates:
    - metadata: {name: data}
      spec: {accessModes: [ReadWriteOnce], resources: {requests: {storage: 1Gi}}}
```

The budget, and what the API server computes from it:

```bash
cat pdb.yaml
```
<!-- gate: output -->
```text
apiVersion: policy/v1
kind: PodDisruptionBudget
metadata: {name: etcd, namespace: p06-05-q}
spec:
  maxUnavailable: 1
  unhealthyPodEvictionPolicy: AlwaysAllow
  selector: {matchLabels: {app: etcd}}
```

```bash
kubectl -n p06-05-q get pdb etcd -o json | jq -c '.status | {expectedPods, currentHealthy, desiredHealthy, disruptionsAllowed}'
```
<!-- gate: output -->
```text
{"expectedPods":3,"currentHealthy":3,"desiredHealthy":2,"disruptionsAllowed":1}
```

Three healthy, two needed, one allowed. Step 5aa reads where the members
landed:

```bash
kubectl -n p06-05-q get pods -l app=etcd --sort-by=.metadata.name -o 'custom-columns=NAME:.metadata.name,READY:.status.conditions[?(@.type=="Ready")].status,PHASE:.status.phase,NODE:.spec.nodeName'
```
<!-- gate: output -->
```text
NAME     READY   PHASE     NODE
etcd-0   True    Running   p06-05-q-worker
etcd-1   True    Running   p06-05-q-worker2
etcd-2   True    Running   p06-05-q-worker2
```

Here `p06-05-q-worker2` holds two members and `p06-05-q-worker` holds one.
The scheduler decides that, and an earlier run had it the other way round, so
run the script to see your own spread. An evicted member does not move. Its
claim is bound to its node, so it stays Pending until that node takes it
back, and that keeps one member down.

The first drain takes the worker with one member, and the budget allows it:

```bash
kubectl drain p06-05-q-worker --pod-selector=app=etcd --delete-emptydir-data --timeout=60s
```
<!-- gate: output -->
```text
node/p06-05-q-worker cordoned
evicting pod p06-05-q/etcd-0
pod/etcd-0 evicted
node/p06-05-q-worker drained
```

The status then reads `currentHealthy 2, desiredHealthy 2,
disruptionsAllowed 0`, and a write still answers `OK`. The second drain is a
deliberate action. `p06-05-q-worker2` holds two members, and one of the three
is already down:

```bash
kubectl drain p06-05-q-worker2 --pod-selector=app=etcd --delete-emptydir-data --timeout=20s; echo "exit status: $?"
```
<!-- gate: output -->
```text
node/p06-05-q-worker2 cordoned
evicting pod p06-05-q/etcd-2
evicting pod p06-05-q/etcd-1
error when evicting pods/"etcd-2" -n "p06-05-q" (will retry after 5s): Cannot evict pod as it would violate the pod's disruption budget.
# ...
error when evicting pods/"etcd-1" -n "p06-05-q": global timeout reached: 20s
error when evicting pods/"etcd-2" -n "p06-05-q": global timeout reached: 20s
exit status: 1
```

Each refusal is a 429 from the eviction API
([API-initiated eviction][k8s-api-eviction]). `kubectl drain` retries every
5 seconds, a default set in [its drain command][kubectl-drain-delay], until
`--timeout` ends it. A timeout of 0 means infinite, so it would retry for ever
([drain package][kubectl-drain-pkg]). The drains use `--pod-selector=app=etcd`,
so only the members move and the DNS and storage Pods of the node stay where
they are. A full drain is not run here. Losing a second member would leave
one of three, below the quorum of two, so the budget refuses it. A refused
drain leaves its node cordoned, which is why the script uncordons both
workers before it goes on.

Step 5ad copies a Deployment's budget on purpose. It is the same budget with
`minAvailable: 1` in place of `maxUnavailable: 1`, and the default policy:

```bash
cat pdb-min1.yaml
```
<!-- gate: output -->
```text
apiVersion: policy/v1
kind: PodDisruptionBudget
metadata: {name: etcd, namespace: p06-05-q}
spec:
  minAvailable: 1
  unhealthyPodEvictionPolicy: IfHealthyBudget
  selector: {matchLabels: {app: etcd}}
```

The status reads `desiredHealthy 1, disruptionsAllowed 2`, so the same two
drains evict two members. The drain of `p06-05-q-worker` takes its one member.
The drain of `p06-05-q-worker2` evicts one of its two and then stops: the
last member (`etcd-1` in this recording; the script reads the name from the
Pod that is left, and which one survives depends on the order of the
evictions) is no longer Ready by then, and the default policy refuses its
eviction too:

```bash
kubectl drain p06-05-q-worker2 --pod-selector=app=etcd --delete-emptydir-data --timeout=20s; echo "exit status: $?"
```
<!-- gate: output -->
```text
node/p06-05-q-worker2 cordoned
evicting pod p06-05-q/etcd-2
evicting pod p06-05-q/etcd-1
error when evicting pods/"etcd-1" -n "p06-05-q" (will retry after 5s): Cannot evict pod as it would violate the pod's disruption budget.
pod/etcd-2 evicted
# ...
error when evicting pods/"etcd-1" -n "p06-05-q": global timeout reached: 20s
exit status: 1
```

```bash
kubectl -n p06-05-q get pods -l app=etcd --sort-by=.metadata.name -o 'custom-columns=NAME:.metadata.name,READY:.status.conditions[?(@.type=="Ready")].status,PHASE:.status.phase,NODE:.spec.nodeName'
```
<!-- gate: output -->
```text
NAME     READY    PHASE     NODE
etcd-0   <none>   Pending   <none>
etcd-1   False    Running   p06-05-q-worker2
etcd-2   <none>   Pending   <none>
```

The status reads `currentHealthy 0`, and the write fails. Nothing here is a
bug. The API server did what the numbers said, and the number was wrong.

```bash
kubectl -n p06-05-q exec etcd-1 -- etcdctl put orders/4 lost 2>&1 | grep -v '^{"level"'; echo "exit status: ${PIPESTATUS[0]}"
```
<!-- gate: output -->
```text
Error: context deadline exceeded
command terminated with exit code 1
exit status: 1
```

Step 5ae sets `AlwaysAllow` on that budget, and the same drain goes through:

```bash
kubectl -n p06-05-q patch pdb etcd --type merge -p '{"spec":{"unhealthyPodEvictionPolicy":"AlwaysAllow"}}'
kubectl drain p06-05-q-worker2 --pod-selector=app=etcd --delete-emptydir-data --timeout=60s; echo "exit status: $?"
```
<!-- gate: output -->
```text
poddisruptionbudget.policy/etcd patched
# ...
node/p06-05-q-worker2 already cordoned
evicting pod p06-05-q/etcd-1
pod/etcd-1 evicted
node/p06-05-q-worker2 drained
exit status: 0
```

The default evicts a Running Pod that is not Ready only while
`currentHealthy` is at least `desiredHealthy` and `desiredHealthy` is above 0
([upstream][k8s-pdb-unhealthy]; the second condition is in the
[v1.37.0 eviction code][k8s-eviction-code], and upstream's prose omits it).
It refuses only when the set is below that floor, which is when a broken Pod
blocks a drain. `AlwaysAllow` never frees a Ready member: step 5ac ran with
it and still refused the second drain. The policy is stable since 1.31
([step 1](#1-add-poddisruptionbudgets)).

`AlwaysAllow` has a cost. A member that is Running but not Ready for a
passing reason, such as a slow disk or a probe timeout, is still a voter, and
a drain may evict it whatever the budget says. The probe must therefore mean
"this member contributes to the quorum", as `/health` does here, where the
Ready condition follows the quorum and the case is rare.

Recovery sets `maxUnavailable: 1` back and uncordons both workers. The claims
are bound to their nodes, so the members return with their data. `orders/1`
to `orders/3` read back. The write that failed, `orders/4`, never landed.

Step 5af is the other half. `docker stop` is not an eviction, and no drain
asked for it. The budget reads the loss afterwards, with
`currentHealthy 2, disruptionsAllowed 0`, a write still answers `OK` because
two of three members remain, and no eviction event exists:

```bash
docker stop p06-05-q-worker
kubectl -n p06-05-q get pdb etcd -o json | jq -c '.status | {expectedPods, currentHealthy, desiredHealthy, disruptionsAllowed}'
kubectl -n p06-05-q get events --field-selector reason=Evicted
```
<!-- gate: output -->
```text
p06-05-q-worker
# ...
{"expectedPods":3,"currentHealthy":2,"desiredHealthy":2,"disruptionsAllowed":0}
# ...
No resources found in p06-05-q namespace.
```

Upstream says involuntary disruptions "cannot be prevented by PDBs; however
they do count against the budget" ([disruptions][disruptions]). The budget
protects a quorum from a drain, not from a node loss. Spread across nodes and
a replica count that covers one loss do that
([Part 04 ch.02](../04-scheduling/02-affinity-taints-topology.md)). Starting
the node again with `docker start p06-05-q-worker` brought all three members
back to Ready, and every write that had been acknowledged read back.

This lab does not give that protection. The spread is `ScheduleAnyway`, so one
worker holds two of the three members. The node stopped here held one member,
and two survived. Stopping `p06-05-q-worker2`, which held two, would have left
one of three and stopped the writes, whatever the budget said. That case was
not run. A deployment needs a hard spread (`DoNotSchedule` on the hostname
label, or required anti-affinity) so that no failure domain holds more members
than the set can lose, which is replicas minus quorum: one member per domain,
so three domains, for three members. Five members could sit 2, 2 and 1 over
three domains. The lab uses `ScheduleAnyway` only because it has two workers.

Limits. The members use plain HTTP and no authentication, which is a lab
setting. Readiness is `/health` on 2379, with no liveness probe on purpose: a
probe tied to the quorum would restart every member during a quorum loss and
make the recovery harder. That is advice, not a measurement. etcd documents
`/readyz` as its readiness endpoint and `/livez` as its liveness endpoint
([etcd monitoring][etcd-monitoring]). `/livez` is a process check that does
not wait for a quorum, so a liveness probe on it would not restart members
during a quorum loss; this lab leaves liveness out all the same. The
lab used `/health`, and step 5ad shows what it did without a quorum: Ready
`False` on the member that was left. The budget also protects only the
recovery window. Here the member stays down after the first drain because its
claim is bound to a cordoned node. With network-attached volumes the evicted
member reschedules at once, and the budget recovers when it is Ready again.
Membership changes and backups belong to an [etcd operator](../11-advanced-production-patterns/18-a-stateful-operator.md) and to
[19.06](../19-running-kubernetes-yourself/06-etcd-backup-restore-and-rebuild.md).

### Cited, not run

The lab did not run the items below. Each one names the source the chapter
relies on instead.

- **A drain of a node that holds a scarce unit.** Steps 5t to 5w have no PDB
  and no drain, so the drain bullet of section 11 is reasoning from the
  scheduling arithmetic. The [safely drain a node][k8s-drain] page describes
  the eviction and the budget.
- **Real GPU scheduling, device plugins and a real accelerator.** The resource
  is a stand-in patched into node status. See the [extended resource
  task][k8s-extended] and the [GPU scheduling page][k8s-gpus].
- **An inference server's own drain behaviour on SIGTERM**, such as vLLM's.
  The lab used a small Python app. See the [vLLM docs][vllm-docs] and the [Pod
  lifecycle page][k8s-pod-lifecycle].
- **A cloud load balancer's deregistration delay and target draining.** No
  cloud account was used. See the [Service traffic policies][k8s-traffic] and
  [Part 10 ch.04][c10-04],
  which pairs direct-to-Pod targets with PDBs for graceful draining.
- **kube-proxy propagation (iptables and IPVS) and PodReadinessGates with a
  real load balancer.** Only Traefik's EndpointSlice watch was measured. See
  the [EndpointSlice page][k8s-endpointslices] and the [readiness gate
  section][k8s-readiness-gate].
- **Placeholder (pause) Pods with a PriorityClass to keep a spare unit, and
  PDB sizing for scarce resources beyond the two-node case.** See [Pod
  priority and preemption][k8s-priority] and [configuring a
  PDB][k8s-pdb-task].
- **A Gateway API `RefNotPermitted`**, a cross-namespace reference with no
  ReferenceGrant. [Part 02 ch.05](../02-networking/05-gateway-api.md) covers
  it. See the [ReferenceGrant page][gwapi-refgrant].
- **The status-code choices of other controllers.** Only Traefik v3.7.16 ran,
  and nothing is claimed for another controller. An Envoy-based gateway
  reports response flags such as `UH`, `UF` and `NR` in its access log, and
  its status for a refused connection can differ from Traefik's 502: Envoy
  documents `UF` (upstream connection failure) with a 503 response code
  ([Envoy response flags][envoy-flags]). ingress-nginx is retired (see
  [02.04](../02-networking/04-ingress.md)), so it is not a choice to learn
  from here.
- **The Gateway API 503 for a `backendRef` to a Service with no ready
  endpoints.** The spec says implementations SHOULD return it
  ([HTTPRoute spec][gwapi-src]). The lab ran the same fault through an
  Ingress only (step 5n).
- **A NetworkPolicy that blocks the port.** A silent drop, which shows up as a
  499 or as a hang, was seen while debugging an earlier run. It is not in the
  committed transcript, so nothing here quotes it. See the
  [NetworkPolicy page][k8s-netpol].
- **A five-member etcd set and percentage budgets.** Step 12 runs three
  members and whole-number budgets only. The sizes and tolerances for five
  members (quorum 3, tolerance 2) are arithmetic from the [etcd FAQ][etcd-faq].
  Percentage budgets are described on the [PDB task][k8s-pdb-task] page.
- **A StatefulSet rolling update against a budget.** Upstream says a workload's
  rolling update is not limited by a PDB, and that the Pods it takes down
  count against the budget ([disruptions][disruptions]). Step 12 did not run
  one.
- **The EvictionRequest API.** It is alpha from Kubernetes 1.38 behind the
  EvictionRequestAPI feature gate, so it is not in the 1.37 cluster of this
  lab ([feature gate page][k8s-evictionrequest]).
- **A full node drain.** The drains of step 12 use `--pod-selector=app=etcd`
  on purpose, so only the members move. A full drain would also move DNS,
  storage and other Pods. See [safely drain a node][k8s-drain].
- **etcd membership changes, learner promotion and backups.** Step 12 never
  changes the membership. See
  [19.06](../19-running-kubernetes-yourself/06-etcd-backup-restore-and-rebuild.md)
  and an [etcd operator](../11-advanced-production-patterns/18-a-stateful-operator.md).

## How it works under the hood

- **The eviction API is a guarded delete.** `POST .../pods/<P>/eviction`
  (what `kubectl drain` calls per Pod) runs the **disruption controller's**
  admission check: for every PDB whose selector matches the Pod, is
  `currentHealthy - 1 ≥ desiredHealthy`? If any says no, the API returns
  **429** and the Pod is *not* deleted; `drain` backs off and retries. A
  plain `DELETE` of the Pod skips this entirely, that asymmetry is by
  design (break-glass must always work).
- **`disruptionsAllowed` is computed continuously.** The controller tracks
  `currentHealthy` (Ready Pods matching the selector) and `desiredHealthy`
  (from `minAvailable`, or `replicas − maxUnavailable`); `status.disruptionsAllowed
  = max(0, currentHealthy − desiredHealthy)`. It decrements as evictions are
  admitted and recovers as replacements go Ready, which is precisely why a
  drain *paces itself* to the reschedule rate instead of evicting in a burst.
- **`minAvailable` vs `maxUnavailable`.** `minAvailable` is an absolute/%
  floor of healthy Pods; `maxUnavailable` is the inverse ceiling. Percentages
  are computed against the workload's `.spec.replicas` and **rounded up** for
  `minAvailable` (conservative, it favours availability). The Bookstore uses
  `minAvailable` so the floor is explicit and obvious from the manifest.
- **The unhealthy-Pod deadlock.** The default policy (`IfHealthyBudget`)
  evicts a Running Pod that is not Ready only while `currentHealthy` is at
  least `desiredHealthy` (and `desiredHealthy` is above 0). Once the set is below that floor, a crashing Pod
  on a node you must drain cannot be evicted, and the drain **hangs
  indefinitely**. `unhealthyPodEvictionPolicy: AlwaysAllow` (GA since 1.31)
  permits evicting not-Ready Pods regardless of the budget, breaking the
  deadlock; it is the recommended setting for almost all PDBs (and is on
  every Bookstore PDB). [Step 12][s12] shows it with an etcd that has lost
  its quorum.
- **PDBs don't reschedule; controllers do.** The PDB is purely an
  *admission gate on eviction*. Recreating the Pod is the Deployment/
  ReplicaSet's job; the scheduler places it
  ([Part 04 ch.01](../04-scheduling/01-scheduler-and-nodes.md)). A PDB on a
  bare Pod with no controller is a trap: nothing ever recreates it, so once
  it's at the floor the node can never be drained.
- **Deletion starts endpoint removal and the hook at the same time.** The
  kubelet runs the `preStop` hook while the control plane marks the Pod
  `ready=false` and later drops it from the EndpointSlices. SIGTERM comes
  after the hook. Each proxy reacts to the EndpointSlice change on its own
  schedule, so the sleep has to outlast the slowest one
  ([section 8](#8-endpoint-propagation-timed)).
- **SLOs drive the disruption budget.** An SLI is a PromQL ratio of good
  events ([ch.01](01-observability-metrics.md)); the SLO is its target; the
  **error budget** = `1 − SLO` is how much unavailability you may *spend*.
  Voluntary disruption (drains, rollouts, chaos) spends budget; you size
  `minAvailable` and schedule node upgrades so routine churn fits within it,
  and **freeze** risky change when the budget is exhausted. This is how
  reliability becomes a *decision rule*, not a vibe.

## Production notes

> **In production:** a budget that stays at zero allowed disruptions past the
> patch window is a security finding, not a scheduling delay. Alert on
> `kube_poddisruptionbudget_status_pod_disruptions_allowed == 0` with a `for:`
> longer than your drain timeout, and page the owner of the workload. Do not
> delete the budget to finish the patch. Lowering a budget is a policy change,
> so it gets the same review as any other, and it is recorded when audit is on.

> **In production:** put a PDB on **every** multi-replica workload, sized so a
> **one-node** voluntary disruption is always allowed (so rolling node
> upgrades never stall) but a mass eviction is refused. `minAvailable: replicas-1` (or a % that rounds to that) is a sane default for stateless
> tiers; stateful/quorum systems need budgets tied to their quorum math
> ([Part 01 ch.05](../01-core-workloads/05-statefulsets.md));
> [step 12](#12-a-budget-sized-by-quorum-on-three-etcd-members) runs it on
> etcd.

> **In production:** a PDB **without** enough replicas, spread, *and*
> `unhealthyPodEvictionPolicy: AlwaysAllow` causes the very outage it was
> meant to prevent, a stuck node drain during an upgrade window. Test it:
> `kubectl drain` a node in staging and confirm it completes and capacity
> holds. An untested PDB is a latent incident.

> **In production:** managed node upgrades **use the eviction API**, so PDBs
> directly shape them. A too-strict PDB (e.g. `minAvailable` = `replicas`,
> leaving `disruptionsAllowed: 0`) stalls the drain, and what follows depends
> on the platform. On **EKS**, a managed node group whose Pods do not leave
> the node within 15 minutes fails with `PodEvictionFailure`, and the force
> flag then deletes them ([EKS node updates][eks-update]). On **GKE**, surge
> upgrades respect PDBs for up to one hour, then forcibly evict the Pods still
> on the node ([GKE upgrade strategies][gke-upgrade]). A plain `kubectl drain`
> with no `--timeout` keeps retrying. A missing PDB lets the upgrade remove all
> replicas at once. There is a correct middle, and you must set it.

> **In production:** combine PDB with **PodReadinessGates** behind cloud
> LBs/Ingress so "Ready" means "actually receiving traffic from the external
> LB", and with graceful shutdown ([Part 01 ch.02](../01-core-workloads/02-health-and-lifecycle.md))
> so evicted Pods drain connections. PDB preserves *count*; readiness +
> SIGTERM/preStop preserve *individual requests*. You need both for
> zero-impact node operations.

> **In production:** drive disruption decisions with the **error budget**.
> Burning the budget fast → freeze rollouts/chaos, stabilise; budget healthy
> → you have room for aggressive delivery and chaos testing of the disruption
> path ([Part 07 ch.05](../07-delivery/05-progressive-delivery.md)). The PDB
> is the *mechanism*; the SLO/error budget is the *policy* that sets it.

## Quick Reference

```sh
kubectl get pdb -n <NS>                              # MIN AVAILABLE / ALLOWED DISRUPTIONS
kubectl get pdb -A                                   # zero headroom anywhere before a patch
kubectl describe pdb <P> -n <NS>                     # status.disruptionsAllowed + events
kubectl drain <NODE> --ignore-daemonsets --delete-emptydir-data   # respects PDBs
kubectl uncordon <NODE>                              # undo the cordon
kubectl get pod -n <NS> -o wide                      # watch reschedule across nodes
kubectl get pod <P> -o jsonpath='{.status.conditions}'   # readiness gates included
kubectl rollout restart deploy/<D> -n <NS>           # rolling restart, as in section 7
kubectl drain <NODE> --ignore-daemonsets --delete-emptydir-data --timeout=150s   # an end to the retries
kubectl drain <NODE> --pod-selector=app=<APP> --delete-emptydir-data --timeout=60s   # only one budget's Pods, and an end to the retries
kubectl patch pdb <P> -n <NS> --type merge -p '{"spec":{"unhealthyPodEvictionPolicy":"AlwaysAllow"}}'
kubectl get pdb <P> -n <NS> -o json | jq -c '.status | {expectedPods, currentHealthy, desiredHealthy, disruptionsAllowed}'
kubectl get endpointslice -n <NS> -l kubernetes.io/service-name=<S> -o jsonpath='{range .items[0].endpoints[*]}{.targetRef.name} ready={.conditions.ready} serving={.conditions.serving} terminating={.conditions.terminating}{"\n"}{end}'
kubectl patch node <N> --subresource=status --type=json -p '[{"op":"add","path":"/status/capacity/example.com~1gpu","value":"1"}]'   # a lab's fake accelerator
kubectl -n <EDGE> logs deploy/traefik --since-time=<T> | jq -cR 'fromjson? | select(.DownstreamStatus != null) | {RequestHost, DownstreamStatus, OriginStatus, Router: (.RouterName // "none")}'
```

Minimal PDB, filled in for catalog. Swap in your workload's name, namespace and
pod labels, and keep the selector equal to the pod-template labels:

```yaml
apiVersion: policy/v1
kind: PodDisruptionBudget
metadata: { name: catalog, namespace: bookstore }
spec:
  minAvailable: 2                       # or maxUnavailable: 1 / a percentage
  selector: { matchLabels: { app: catalog } }   # EXACT pod-template labels
  unhealthyPodEvictionPolicy: AlwaysAllow           # avoid the drain deadlock
```

Checklist:

- [ ] Every multi-replica workload has a PDB; selector matches its **real** pod labels
- [ ] `minAvailable` allows a one-node drain but refuses a mass eviction
- [ ] `unhealthyPodEvictionPolicy: AlwaysAllow` set (no drain deadlock)
- [ ] A quorum system's `maxUnavailable` is replicas minus quorum, not one
  less than the replicas
- [ ] Replicas + spread/anti-affinity cover **involuntary** loss (Part 04 ch.02)
- [ ] Graceful shutdown + readiness gating cover dropped connections (Part 01 ch.02)
- [ ] No PDB on bare Pods / scale-to-zero workloads (drain trap)
- [ ] An SLO + error budget sizes the budget and gates risky change
- [ ] Grace period >= preStop sleep + the longest request the app must finish
  (the API server refuses a sleep longer than the grace period)
- [ ] A readiness probe on anything that starts slowly
- [ ] The preStop sleep is longer than the slowest reaction of your proxy,
  measured during a roll
- [ ] A rollout of a scarce resource either has a spare unit for the surge
  Pod, or uses `maxSurge: 0` with `maxUnavailable: 1` and a grace period that
  covers the longest generation

## Test your understanding

> Try each before opening the answer drawer. The act of trying is the exercise; the answer is the check.

1. **A node hard-crashes and takes 3 of catalog's 4 replicas with it. The PDB says `minAvailable: 3`. Does the PDB block this loss? Explain.**
    <details><summary>Show answer</summary>

    No. A PDB only governs **voluntary** disruptions through the eviction API (drain, autoscaler scale-down, an eviction request). A node crash is **involuntary**: nobody asked permission, Pods simply vanished. The defence against involuntary loss is `replicas + topology spread + anti-affinity` (Part 04 ch.02) so a single node never holds all replicas. PDBs are necessary but not sufficient, they protect routine ops, not crashes. See §Mental model.

    </details>

2. **You set `minAvailable: 100%` on catalog (replicas=3) thinking "always keep all 3 healthy". The next node upgrade hangs forever. Why?**
    <details><summary>Show answer</summary>

    `minAvailable: 100%` means "no eviction may reduce ready Pods below 3". To drain a node holding a catalog Pod, the eviction must succeed, but evicting reduces ready count to 2, which violates the PDB → the eviction is refused → drain blocks. You've made the workload **un-drainable**, which means no node upgrade, no autoscale-down, no chaos test. The right value is `minAvailable: N-1` (or a percentage that allows one Pod to roll), letting the Deployment controller replace evicted Pods before the next eviction.

    </details>

3. **`unhealthyPodEvictionPolicy: AlwaysAllow`: why is it almost always the right setting, and what's the failure mode of the default?**
    <details><summary>Show answer</summary>

    The default (`IfHealthyBudget`) refuses to evict an unready Pod while fewer than `minAvailable` are Ready, if 2 of 3 catalog replicas are CrashLoopBackOff and `minAvailable: 2`, the PDB has 0 disruptions allowed (1 ready ≤ 2 floor), so even a `kubectl drain` to evict a broken Pod is refused. This is the "drain deadlock": broken Pods cannot be drained for replacement because they're broken. `AlwaysAllow` says "evict unhealthy Pods freely; only count healthy ones against the budget", which is the operationally correct policy in almost every case.

    </details>

4. **Hands-on extension: prove the PDB. Set `minAvailable: 3` on catalog (replicas=3), then ask the eviction API for one catalog Pod. What status comes back, and what does `kubectl get pdb` show? Then set `minAvailable: 2` and read the same field.**
    <details><summary>What you should see</summary>

    At `minAvailable: 3` the eviction returns `TooManyRequests` with `Cannot evict pod as it would violate the pod's disruption budget`, and `ALLOWED DISRUPTIONS` is 0. At `minAvailable: 2` with three Ready Pods it is 1, so one eviction fits. Step 3 shows the first state. A drain follows the same rule Pod by Pod, and it pauses whenever the budget reads 0.

    </details>

5. **What's the difference between an SLI, an SLO, and an error budget, and how do they relate to PDB sizing?**
    <details><summary>Show answer</summary>

    **SLI** = the measurement (e.g. `1 - rate(5xx)/rate(total)` = success rate). **SLO** = the target on the SLI (e.g. 99.9% success over 30 days). **Error budget** = `1 - SLO` translated into allowed downtime/errors (99.9% over 30d = ~43 min/month). PDBs *size* the disruption: a workload with a tight SLO needs a conservative PDB (`maxUnavailable: 1`, multi-replica + spread); a stateless service with a loose SLO can absorb broader voluntary disruption. The error budget burns rate is the *policy*; the PDB is the *mechanism*. See §In production.

    </details>

6. **A kernel patch is due on a node that runs a catalog Pod. The drain stops on catalog's budget, and a colleague proposes deleting the PDB so the patch can finish. What do you check first, what do you do instead, and what do you record?**
    <details><summary>Show answer</summary>

    Check whether the budget is at zero because replicas are not Ready (a crash loop, a failed rollout) or because the replica count sits at the floor. `kubectl describe pdb catalog` shows `Current`, `Desired` and `Allowed disruptions`. Fix the cause: restore a Ready replica, or scale up so one eviction fits, and let the drain finish. Deleting the budget removes the guard for every later voluntary disruption, and it is a policy change that needs review. If the patch is urgent enough to bypass the budget, delete individual Pods directly, and record the reason and the time, because that bypass is the break-glass path and it leaves no budget check behind.

    </details>

7. **A request returns 503. The access log shows `OriginStatus` 0 and a router name. Which layer answered, and what do you read next?**
    <details><summary>Show answer</summary>

    Traefik answered itself. A router matched, so routing is not the problem, and `OriginStatus` 0 means the request never reached a backend. Step 5n shows the case: `503 no available server` and the router `p06-05-app-empty-empty-example-test@kubernetes`. Read the Service's EndpointSlice (`endpoints=null` there, or endpoints all `ready=false` when readiness is failing) and compare the Service selector with the Pod labels (`selector={"app":"wbe"}` matches no Pod). This 503 depends on `allowEmptyServices=true`, which the chart sets and Traefik itself does not (default `false`); without it a Service with no endpoints has no router and answers 404, so a 404 also means check the EndpointSlice. A 404 with `OriginStatus` 0 and no router is a routing fault instead, and a 502 or 504 with a nonzero `OriginStatus` means the proxy tried a backend.

    </details>

8. **Two Pods hold the only two accelerators, and the rollout shows a `Pending` surge Pod. Name two fixes and what each costs.**
    <details><summary>Show answer</summary>

    Step 5u shows the surge Pod `Pending` with `2 Insufficient example.com/gpu`, because `maxSurge: 1` needs a third unit. Fix one is `maxSurge: 0` with `maxUnavailable: 1`, so the old Pod frees its unit first. The cost is one Pod fewer while the roll runs, and a grace period that covers the longest generation: step 5v rolled in 34 s with a 30 s grace period and a 5 s sleep, and step 5w with a 2 s grace period and no sleep rolled in 15 s and cut both generations. Fix two is a spare unit, which costs an idle accelerator all the time.

    </details>

9. **A five-member etcd has `minAvailable: 1`. How many members may two parallel drains take, what does the cluster do then, and what should the budget be?**
    <details><summary>Show answer</summary>

    This is arithmetic from the etcd FAQ, not a run: five members have a
    quorum of three and tolerate two losses. `minAvailable: 1` allows four
    evictions, so two drains could take four members. After the third, two
    members are left, below quorum, and the set stops accepting writes. Step
    5ad shows the same stop for three members, with `context deadline
    exceeded` on a write. The budget should be `maxUnavailable: 2` (or
    `minAvailable: 3`), which is the replicas minus the quorum. A budget does
    not stop a node from failing, so spread the members across nodes as well.

    </details>

## Further reading

- **Rosso et al., _Production Kubernetes_, ch.14, Application
  Considerations** (designing apps to survive disruption: PDBs, graceful
  termination, readiness, SLOs in a production platform).
- **Ibryam & Huß, _Kubernetes Patterns_ 2e, *Singleton Service* (ch.10)**
  for the single-instance vs HA reasoning behind disruption budgets and
  availability targets.
- Official:
  <https://kubernetes.io/docs/concepts/workloads/pods/disruptions/> and
  <https://kubernetes.io/docs/tasks/run-application/configure-pdb/> and the
  drain/eviction reference
  <https://kubernetes.io/docs/tasks/administer-cluster/safely-drain-node/>.
- Kubernetes, Pod termination (endpoint removal, preStop, SIGTERM):
  [Pod termination][k8s-termination]
- Kubernetes, rolling updates: [Deployment][k8s-deployment]
- Kubernetes, extended resources on a node:
  [advertise extended resources][k8s-extended]
- Traefik, access logs: [access logs][traefik-logs]
- Traefik, Kubernetes Ingress provider options (`allowEmptyServices`): [provider reference][traefik-ingress-prov]
- Envoy, response flags (`UH`, `UF`, `NR`): [substitution formatter][envoy-flags]
- Traefik, the Kubernetes Gateway provider: [Gateway provider][traefik-gw]
- Gateway API, the HTTPRoute spec: [HTTPRoute spec][gwapi-spec]
- fortio, flags and output: [fortio README][fortio-readme]
- etcd, the FAQ on member counts and quorum: [etcd FAQ][etcd-faq]
- etcd, what a loss of the majority does to writes:
  [etcd failures][etcd-failures]
- Kubernetes, the unhealthy Pod eviction policy: [PDB task][k8s-pdb-unhealthy]
- Kubernetes, the eviction API and its 429 answer:
  [API-initiated eviction][k8s-api-eviction]

[disruptions]: https://kubernetes.io/docs/concepts/workloads/pods/disruptions/
[audit]: https://kubernetes.io/docs/tasks/debug/debug-cluster/audit/
[eks-update]: https://docs.aws.amazon.com/eks/latest/userguide/managed-node-update-behavior.html
[gke-upgrade]: https://docs.cloud.google.com/kubernetes-engine/docs/concepts/node-pool-upgrade-strategies
[k8s-termination]: https://kubernetes.io/docs/concepts/workloads/pods/pod-termination/#pod-termination-flow
[k8s-deployment]: https://kubernetes.io/docs/concepts/workloads/controllers/deployment/
[k8s-drain]: https://kubernetes.io/docs/tasks/administer-cluster/safely-drain-node/
[k8s-extended]: https://kubernetes.io/docs/tasks/administer-cluster/extended-resource-node/
[k8s-extended-use]: https://kubernetes.io/docs/concepts/configuration/manage-resources-containers/#consuming-extended-resources
[k8s-gpus]: https://kubernetes.io/docs/tasks/manage-gpus/scheduling-gpus/
[k8s-pod-lifecycle]: https://kubernetes.io/docs/concepts/workloads/pods/pod-lifecycle/#pod-termination
[k8s-traffic]: https://kubernetes.io/docs/concepts/services-networking/service/#traffic-policies
[k8s-endpointslices]: https://kubernetes.io/docs/concepts/services-networking/endpoint-slices/
[k8s-readiness-gate]: https://kubernetes.io/docs/concepts/workloads/pods/pod-lifecycle/#pod-readiness-gate
[k8s-priority]: https://kubernetes.io/docs/concepts/scheduling-eviction/pod-priority-preemption/
[k8s-pdb-task]: https://kubernetes.io/docs/tasks/run-application/configure-pdb/
[k8s-netpol]: https://kubernetes.io/docs/concepts/services-networking/network-policies/
[k8s-validation]: https://github.com/kubernetes/kubernetes/blob/v1.37.0/pkg/apis/core/validation/validation.go#L3478-L3488
[vllm-docs]: https://docs.vllm.ai/en/latest/
[gwapi-refgrant]: https://gateway-api.sigs.k8s.io/reference/api-types/referencegrant/
[gwapi-spec]: https://gateway-api.sigs.k8s.io/reference/api-spec/1.6/spec/
[gwapi-src]: https://github.com/kubernetes-sigs/gateway-api/blob/v1.6.3/apis/v1/httproute_types.go#L208-L290
[traefik-logs]: https://doc.traefik.io/traefik/observe/logs-and-access-logs/
[traefik-ingress-prov]: https://doc.traefik.io/traefik/reference/install-configuration/providers/kubernetes/kubernetes-ingress/
[envoy-flags]: https://www.envoyproxy.io/docs/envoy/latest/configuration/advanced/substitution_formatter
[traefik-gw]: https://doc.traefik.io/traefik/reference/install-configuration/providers/kubernetes/kubernetes-gateway/
[traefik-options]: https://doc.traefik.io/traefik/reference/install-configuration/configuration-options/
[traefik-proxy-src]: https://github.com/traefik/traefik/blob/v3.7.16/pkg/proxy/httputil/proxy.go#L230-L248
[traefik-wrr-src]: https://github.com/traefik/traefik/blob/v3.7.16/pkg/server/service/loadbalancer/wrr/wrr.go
[traefik-ingress-src]: https://github.com/traefik/traefik/blob/v3.7.16/pkg/provider/kubernetes/ingress/kubernetes.go#L724-L740
[traefik-gw-src]: https://github.com/traefik/traefik/blob/v3.7.16/pkg/provider/kubernetes/gateway/kubernetes.go#L361-L364
[kubectl-drain-src]: https://github.com/kubernetes/kubectl/blob/v0.37.2/pkg/cmd/drain/drain.go#L227-L233
[fortio-src]: https://github.com/fortio/fortio/blob/v1.77.0/fhttp/http_client.go#L553-L566
[fortio-readme]: https://github.com/fortio/fortio/blob/v1.77.0/README.md
[c10-04]: ../10-cloud-and-managed-kubernetes/04-cloud-networking-and-load-balancing.md
[etcd-faq]: https://etcd.io/docs/v3.7/faq/
[etcd-failures]: https://etcd.io/docs/v3.7/op-guide/failures/
[etcd-monitoring]: https://etcd.io/docs/v3.7/op-guide/monitoring/
[k8s-eviction-code]: https://github.com/kubernetes/kubernetes/blob/v1.37.0/pkg/registry/core/pod/storage/eviction.go#L248
[k8s-pdb-unhealthy]: https://kubernetes.io/docs/tasks/run-application/configure-pdb/#unhealthy-pod-eviction-policy
[k8s-api-eviction]: https://kubernetes.io/docs/concepts/scheduling-eviction/api-eviction/
[k8s-pv-affinity]: https://kubernetes.io/docs/concepts/storage/persistent-volumes/#node-affinity
[k8s-statefulset]: https://kubernetes.io/docs/concepts/workloads/controllers/statefulset/
[k8s-evictionrequest]: https://github.com/kubernetes/website/blob/main/content/en/docs/reference/command-line-tools-reference/feature-gates/EvictionRequestAPI.md
[kubectl-drain-delay]: https://github.com/kubernetes/kubectl/blob/v0.37.2/pkg/cmd/drain/drain.go#L155
[kubectl-drain-pkg]: https://github.com/kubernetes/kubectl/blob/v0.37.2/pkg/drain/drain.go#L288-L291
[s12]: #12-a-budget-sized-by-quorum-on-three-etcd-members
