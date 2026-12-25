# 05: Operators and CRDs

> Extending the API: **CustomResourceDefinitions** (OpenAPI v3 schema/
> validation, versions/conversion, the status subresource; the apiserver
> serves them like built-ins); the **controller pattern** (the reconcile loop:
> observe → diff → act, level-triggered, idempotent; the [Part 00
> declarative model](../00-foundations/06-declarative-api-model.md) made
> programmable); what an **Operator** *is* (CRD + controller encoding
> operational knowledge: provisioning, failover, backup, upgrade); the
> **Operator Capability Levels**, **OLM/OperatorHub**, the **build-vs-buy**
> decision (the Bookstore Postgres is the case study), and a conceptually
> accurate tour of a controller's internals (informers / work-queue /
> SharedIndexInformer). Then the **Bookstore re-platform**: the DIY Postgres
> StatefulSet → a **CloudNativePG `Cluster`** (an *additive alternative*, not a
> deletion: analogous to Gateway-vs-Ingress) with the **`DB_DSN` rewire** to
> the operator-created `-rw` Service shown reversibly. The operator's RBAC and
> the CRD schema are the input validation you read before you install either.

**Estimated time:** ~45 min read · ~120 min hands-on

**Lab tier:** A (kind). Run the hands-on only against a cluster you own.

**Prerequisites:** [Part 00 ch.06](../00-foundations/06-declarative-api-model.md): the declarative model an operator extends · [Part 01 ch.05](../01-core-workloads/05-statefulsets.md): the DIY Postgres StatefulSet a CNPG Cluster replaces · [Part 03 ch.05](../03-config-and-storage/05-stateful-data-patterns.md): operator-managed stateful patterns

**You'll know after this:**

- write a CRD with OpenAPI v3 schema, versions and the status subresource
- explain the controller reconcile loop (observe → diff → act; level-triggered,
  idempotent)
- read the build-vs-buy framework via the Operator Capability Levels
- read an operator's ClusterRole before you install it
- re-platform Postgres from a StatefulSet to a CNPG `Cluster` reversibly
- rewire the Bookstore `DB_DSN` to the operator-managed `-rw` Service
- read a stuck namespace's conditions and clear it in the right order

<!-- tags: core-objects, platform-engineering, stateful, day-2, cnpg -->

## Why this exists

The guide has now used a dozen CRD-backed APIs: `VolumeSnapshot`
([Part 03 ch.05](../03-config-and-storage/05-stateful-data-patterns.md)),
`HTTPRoute` ([Part 02 ch.05](../02-networking/05-gateway-api.md)), Kyverno
`ClusterPolicy`, Prometheus `ServiceMonitor`, KEDA `ScaledObject`, Argo CD
`Application` ([Part 07 ch.04](../07-delivery/04-gitops-argocd.md)), Velero
`Backup` ([ch.02](02-backup-and-dr.md)): each carrying the same intrinsic
"`no matches for kind` until the operator is installed" note. Every one is the
**same pattern**: someone taught the Kubernetes API a new noun (a CRD) and ran
a controller that makes that noun *mean something*. This chapter is that
pattern, named and understood: and it answers the question
[Part 03 ch.05](../03-config-and-storage/05-stateful-data-patterns.md)
explicitly deferred: *the Bookstore's teaching Postgres StatefulSet is wrong
for production: what is the operator that replaces it, and how does the
swap actually work?*

Two reasons this is the part's penultimate chapter, not a footnote:

1. **Operators are how Kubernetes is actually extended in production.** The
   declarative model ([Part 00
   ch.06](../00-foundations/06-declarative-api-model.md)) isn't only for
   built-in objects: it's a *framework*: CRD + controller lets you manage
   *anything* (a Postgres cluster, a Kafka, a certificate, a cloud bucket) with
   the same `kubectl apply` + reconcile semantics. Not understanding this
   leaves every CRD in the guide as magic.
2. **"Should you run a database on Kubernetes?" has had a deferred answer since
   Part 03.** [Part 01 ch.05](../01-core-workloads/05-statefulsets.md) and
   [Part 03 ch.05](../03-config-and-storage/05-stateful-data-patterns.md) both
   ended on: the DIY StatefulSet is correct for *learning* and a SPOF with no
   failover/PITR/managed upgrades for *production*: use a **managed DB** or a
   **mature operator (CloudNativePG)**. This chapter is where that operator
   becomes concrete, presented (like Gateway-vs-Ingress) as an **additive
   alternative**, not a rewrite of the canonical app.

The reference is *Kubernetes Patterns* ch.27 (Controller) + ch.28 (Operator),
with *Production Kubernetes* for the operational framing.

## Mental model

**CRD = a new noun the apiserver serves; controller = a loop that makes the
noun true; Operator = a controller that encodes an expert's operational
playbook for a stateful thing.**

- **A CRD adds a first-class API type.** Register a `CustomResourceDefinition`
  and the apiserver serves `kubectl get cluster`, validates it against your
  **OpenAPI v3 schema**, version-converts it, stores it in etcd, and runs RBAC
  on it: **exactly like a built-in**. The only difference from `Deployment` is
  that *you* shipped the type. (This is *why* every CRD object in the guide
  prints `no matches for kind` until its CRD is installed: the noun literally
  doesn't exist yet.)
- **A controller is a reconcile loop.** It **watches** objects of some kind,
  compares **desired** (`.spec`) to **observed** (the real world), and
  **acts** to close the gap, then writes **observed back** (`.status`). It is
  **level-triggered** (it reconciles to the *current* desired state, not a
  *stream of edits*: it self-corrects after a missed event) and **idempotent**
  (reconciling an already-correct object is a no-op). This *is* the [Part 00
  declarative model](../00-foundations/06-declarative-api-model.md): built-in
  controllers (Deployment→ReplicaSet→Pods) work this exact way; an operator is
  the same machinery for *your* CRD.
- **An Operator = CRD + controller that encodes operational knowledge.** A bare
  StatefulSet gives identity+storage and **stops there**: *you* are the DBA
  (backups, failover, PITR, version upgrades are manual runbooks). An
  **operator** *is* that DBA as software: its controller watches a
  `postgresql.cnpg.io/v1 Cluster` and continuously *does* the DBA job: 
  provision replicas, stream replication, **fail over** the primary on loss,
  archive WAL for **PITR**, perform **rolling minor upgrades**.
- **Operator Capability Levels** grade how much of that playbook is encoded:
  L1 Basic Install → L2 Seamless Upgrades → L3 Full Lifecycle (backup/
  failover) → L4 Deep Insights (metrics/alerts) → L5 Autopilot (auto-tuning/
  remediation). "Use a mature operator" means **high level**, not "any
  operator".
- **Build vs buy is the real decision.** A Helm chart/StatefulSet suffices when
  the operational logic is trivial (stateless app, or a DB you'll let a
  *managed service* run). You need (or buy) an **operator** when the
  operational logic is hard and stateful: *exactly* the Bookstore Postgres:
  failover + PITR + upgrades are too much to encode in a StatefulSet, so you
  **buy** CloudNativePG rather than **build** that controller yourself.

The trap to keep in view: **an operator is not free magic: it is software you
now run and must trust.** It has a controller Pod, RBAC (often broad: it
manages Pods/PVCs/Secrets), CRD versioning, and its own upgrade story. "Buy a
mature operator" is right *because writing the failover controller yourself is
harder and riskier*: not because operators have no cost.

## Threats and controls

An operator adds four threats a StatefulSet does not have: the operator's own
privilege, the custom resource as untrusted input, the image the operator
runs for you, and a delete that a finalizer or an unavailable aggregated API
holds open.

| Threat | Control in this chapter | Deeper |
|---|---|---|
| The operator's ServiceAccount reads every Secret in the cluster | Read the rendered ClusterRole before you install (step 1). The default install grants Secret access in every namespace. The namespaced option removes that rule, and the lab does not use it. | [05.01](../05-security/01-authn-authz-rbac.md), [11.02](../11-advanced-production-patterns/02-operator-development.md) |
| A Cluster author makes the operator create a privileged Pod | The CRD schema accepts `privileged: true`, so schema validation cannot stop it. Pod Security `restricted` on the namespace refuses that Pod at admission, as [08.04](04-multi-tenancy-and-namespaces.md) shows. | [05.02](../05-security/02-pod-security.md) |
| Write access to a custom resource is superuser by another route | Restrict `clusters`, `databaseroles` and `poolers` with ordinary RBAC, and treat the Cluster annotations the same way (step 5). The operator's webhook is advisory: a Cluster writer can disable it. | [05.01](../05-security/01-authn-authz-rbac.md) |
| A custom resource names an image the platform never reviewed | Advice, not a control in this chapter. The digest pins protect only the files you apply, and a Cluster can still name any image with `imageName`. An admission rule that rejects `imageName` and requires `imageCatalogRef` is the control. This chapter does not ship it (step 5). | [05.03](../05-security/03-supply-chain.md) |
| Malformed or out-of-range input reaches the controller | The OpenAPI schema and its enums reject bad values at the API server, before the controller sees them (steps 2 and 6). | [11.01](../11-advanced-production-patterns/01-admission-webhooks.md) |
| A namespace delete stalls on a finalizer or an unavailable APIService, and a forced `finalize` can leave objects in storage | Read the namespace conditions and work down the ladder in step 11 before you touch a finalizer. `finalize` is the last rung: it removes the namespace object and leaves in storage whatever the namespace controller had not yet removed, here a ConfigMap held by a finalizer, which comes back with the next namespace of that name (step 11, transcript 12l). Step 12 covers the APIService case. | [13.02](../13-grand-capstone-bookstore-platform/02-tenancy-and-crossplane-onboarding.md), [11.02](../11-advanced-production-patterns/02-operator-development.md) |

## Diagrams

### Diagram A: CRD + controller reconcile loop / operator capability levels (Mermaid)

```mermaid
flowchart TB
    subgraph api["kube-apiserver (serves the CRD like a built-in)"]
      crd["CustomResourceDefinition<br/>postgresql.cnpg.io/v1 'Cluster'<br/>OpenAPI v3 schema + status subresource"]
      cr[("Cluster/bookstore-db<br/>.spec = desired (3 instances, failover)<br/>.status = observed (operator writes)")]
      crd --> cr
    end

    subgraph op["CloudNativePG operator (cnpg-system ns): the RECONCILE LOOP"]
      inf["informer / watch<br/>(SharedIndexInformer + cache)"]
      wq["work-queue<br/>(rate-limited, dedup'd keys)"]
      rec["Reconcile():<br/>observe → diff spec vs world → act → write .status<br/>(level-triggered, idempotent)"]
      inf --> wq --> rec
      rec -->|"observe + write status"| cr
      cr -->|"watch event → enqueue key"| inf
    end

    subgraph world["bookstore namespace (PSA restricted)"]
      pods["3 Postgres pods<br/>(securityContext OPERATOR-managed,<br/>restricted-compatible)"]
      svc["Services CNPG creates:<br/>bookstore-db-rw (primary, R/W)<br/>bookstore-db-ro (replicas, RO)<br/>bookstore-db-r  (any, R)"]
      pvc[("per-instance PVCs")]
    end

    rec -->|"act: create/heal"| world
    levels["Operator Capability Levels<br/>L1 Install -> L2 Upgrades -> L3 Lifecycle (failover/backup)<br/>-> L4 Insights (metrics) -> L5 Autopilot<br/>('use a MATURE operator' = high level)"]
    op -.-> levels
    %% icon: levels none
```

### Diagram B: StatefulSet vs Operator decision (ASCII)

```
 RUN POSTGRES ON KUBERNETES: StatefulSet vs Operator vs Managed ───────────

  Q1: Is it customer/production data?
        NO  (a lab, ephemeral, learning the primitives)
             → DIY StatefulSet is FINE  ◄── the Bookstore's canonical
               (20-postgres-statefulset.yaml: identity/PVC/ordering/snapshot;
                ONE replica, NO failover/PITR/managed upgrade: and that's OK
                for teaching)
        YES → Q2
  Q2: Can you use a MANAGED database (RDS / Cloud SQL / Azure DB)?
        YES → MANAGED  (provider's operator + SLA: backups, HA, PITR, patching;
                         app becomes a Deployment + ExternalName Service.
                         LEAST operational burden: prefer this.)
        NO  (must run in-cluster: data residency, cost, air-gapped) → Q3
  Q3: In-cluster → use a MATURE OPERATOR, not a bigger StatefulSet
        → CloudNativePG `Cluster`  ◄── cnpg-cluster.yaml (THIS chapter)
          encodes as software: streaming replication, AUTOMATED failover,
          rolling minor upgrades, metrics (see the capability levels above).
          WAL archive and PITR are operator features, but this file sets no
          backup method, so it has neither. DO NOT hand-build this controller.

  StatefulSet  ─────────────────────────────────────────────▶  Operator
   you ARE the DBA (manual runbooks)        the operator IS the DBA (software)
   identity + storage, then STOPS           + failover + upgrades
   1 replica = SPOF                         primary + replicas + auto-failover
   crash-consistent snapshot only           + WAL archive and PITR, once a
                                              backup method is configured

  ON DISK: cnpg-cluster.yaml is ADDITIVE. 20-postgres-statefulset.yaml is
  KEPT unchanged (alternative, like 51-gateway vs 50-ingress). Mutually
  exclusive at RUNTIME; never a deletion of the canonical app.
```

## Hands-on with the Bookstore

**Assumed working directory: the guide repo root (`full-guide/`).** This chapter
adds [`examples/bookstore/operators/cnpg-cluster.yaml`](../examples/bookstore/operators/cnpg-cluster.yaml).
It does **not** modify `20-postgres-statefulset.yaml` or any canonical
manifest. CloudNativePG is presented as an *additive alternative* data tier
(the Gateway-vs-Ingress precedent), and the `DB_DSN` rewire is shown
reversibly, never by editing `10-`, `14-` or `16-`.

> **Captured output.** Blocks marked *captured* come from a lab run. Its
> transcript is in the guide's evidence folder. That run used a cluster with a
> different name, and its namespaces carried a run prefix, so captured lines
> show prefixed names. The commands here use the names the chapter prints.
> Captured are the renders, the dry runs and the step 2 error. The install
> itself, and steps 5 to 9, are reader steps with no captured output: check
> their results on your own cluster. Steps 10 to 12 are captured too. The
> transcript labels them 12a to 12n, not the older step 12 cleanup. They come
> from a recording, appended to the same transcript, of the lab script
> [`08-05-deletion.sh`](../examples/security-lab/labs/08-05-deletion.sh). It
> ran on a GitHub Actions runner, on a one-node kind cluster, through the
> guide's generic lab workflow. The script makes no workload and needs no
> operator install.

> **The honest local story.** CloudNativePG's production value is failover plus
> WAL-archived point-in-time recovery (PITR) to an object store. This Hands-on
> runs a real three-instance Cluster and a real failover. It leaves the backup
> stanza out: a kind cluster has no bucket, and a WAL archive that cannot write
> keeps WAL on the data volume until it fills. This chapter does not teach WAL
> archiving or PITR. The production notes name the upstream docs for both, and
> [chapter 08.07](07-database-recovery-with-cloudnativepg.md) runs them.

**Start here directly.** From the repository root, `make lab-start CH=08.05`
brings a local kind cluster to step 1, with step 0 done
([how it works](../examples/labs/README.md)). It covers steps 1 to 8.

### 0. Prerequisites: fresh cluster, images and the Bookstore namespace

```sh
kind delete cluster --name bookstore 2>/dev/null || true
kind create cluster --name bookstore
cd examples/bookstore/app
for s in catalog orders payments-worker storefront; do docker build -t bookstore/$s:dev ./$s; done
cd ../../..
for s in catalog orders payments-worker storefront; do kind load docker-image bookstore/$s:dev --name bookstore; done

```

```sh
# We need the bookstore ns + config/secret + the app's stateless tier; the
# CANONICAL postgres StatefulSet (20-) is intentionally NOT applied here: 
# this chapter stands up the OPERATOR-managed Postgres as the alternative.
kubectl apply -f examples/bookstore/raw-manifests/00-namespace.yaml
kubectl apply -f examples/bookstore/raw-manifests/05-serviceaccounts-rbac.yaml
kubectl apply -f examples/bookstore/raw-manifests/15-catalog-config.yaml
kubectl apply -f examples/bookstore/raw-manifests/16-db-credentials.yaml
kubectl apply -f examples/bookstore/raw-manifests/35-priorityclasses.yaml
```

> **Self-bootstrapping note.** After any `kind delete && kind create`, re-`kind
> load` the four images, re-run the chain above, and re-install the operator
> (step 4). A fresh cluster has neither the images nor CNPG.

### 1. Read the ClusterRole before you install the operator

An operator's RBAC is what it can do in your cluster, and the chart renders it
before anything runs. Read it first. The commands below render the ClusterRole
with the chart defaults this guide uses, and they install nothing.

Label the operator's namespace before the install. Save this as
`cnpg-namespace.yaml`, then apply it. The restricted labels mean the operator's
own pods meet the same admission rules as the Bookstore.

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: cnpg-system
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
```

```sh
kubectl apply -f cnpg-namespace.yaml
helm repo add cnpg https://cloudnative-pg.github.io/charts
helm repo update cnpg
helm template cnpg cnpg/cloudnative-pg --version 0.29.1 \
  --namespace cnpg-system --show-only templates/rbac.yaml > rbac.yaml
awk '/^kind: ClusterRole$/{on=1} /^---$/{on=0} on' rbac.yaml \
  | grep -B3 -A9 '^  - secrets$'
```

<!-- gate: output -->
```
  - ""
  resources:
  - configmaps
  - secrets
  - services
  verbs:
  - create
  - delete
  - get
  - list
  - patch
  - update
  - watch
```

The rule grants seven verbs on Secrets. The ClusterRoleBinding in the same
render gives it to the operator's ServiceAccount, so it applies in every
namespace, not only the one the operator runs in. The same ClusterRole also
lets the operator create, delete and get Pods, execute into them through the
`pods/exec` subresource, and create and patch Roles and RoleBindings:

```sh
awk '/^kind: ClusterRole$/{on=1} /^---$/{on=0} on' rbac.yaml \
  | grep -B3 -A4 '^  - pods/exec$'
awk '/^kind: ClusterRole$/{on=1} /^---$/{on=0} on' rbac.yaml \
  | grep -B3 -A6 '^  - rolebindings$'
```

<!-- gate: output -->
```
  resources:
  - persistentvolumeclaims
  - pods
  - pods/exec
  verbs:
  - create
  - delete
  - get
- apiGroups:
  - rbac.authorization.k8s.io
  resources:
  - rolebindings
  - roles
  verbs:
  - create
  - get
  - list
  - patch
```

The RBAC escalation check stops the operator from binding a role that carries
more rights than it holds, so it cannot hand itself `cluster-admin`. Its
reach is the list above: Secrets everywhere, Pods and `pods/exec` everywhere.
The [Kubernetes RBAC reference](https://kubernetes.io/docs/reference/access-authn-authz/rbac/#restrictions-on-role-creation-or-update)
sets out that rule.

One option narrows this: the chart's `config.clusterWide=false`. Its
ClusterRole has no Secret rule, and the chart renders one namespaced Role
in the operator's own namespace instead:

```sh
helm template cnpg cnpg/cloudnative-pg --version 0.29.1 \
  --namespace cnpg-system --set config.clusterWide=false \
  --show-only templates/rbac.yaml > rbac-namespaced.yaml
awk '/^kind: ClusterRole$/{on=1} /^---$/{on=0} on' rbac-namespaced.yaml \
  | grep -c '^  - secrets$'
grep -c '^kind: Role$' rbac-namespaced.yaml
helm template cnpg cnpg/cloudnative-pg --version 0.29.1 \
  --namespace cnpg-system --set config.clusterWide=false \
  --show-only templates/deployment.yaml | grep -A1 'name: WATCH_NAMESPACE'
```

<!-- gate: output -->
```
0
1
        - name: WATCH_NAMESPACE
          value: "p08-05-cnpg-system"
```

The first count is the Secret rules left in the ClusterRole, and it is 0. The
second is the namespaced Roles, and it is 1. The third command shows the
Deployment's `WATCH_NAMESPACE`: the namespaced option sets it to the operator's
own namespace. The namespaced Role lives in `cnpg-system`. Managing `bookstore`
that way needs a Role and RoleBinding in `bookstore`, and a `WATCH_NAMESPACE`
that names `bookstore`. This chapter does not verify that change, so the lab
keeps the cluster-wide default. The production notes say when to pay that cost.

The hands-on therefore runs two weaker forms than production, and this is the
place that says so. The first is the cluster-wide RBAC above. The second is the
`sslmode=require` DSN in step 7, which encrypts but does not verify the server.
Neither is a production setting, and each is named again where it appears.

The chart's pod template bounds what the operator Pod runs as. It does not
narrow the RBAC above, and it does not set resources (step 4 does). The
container runs non-root, with a read-only root filesystem, RuntimeDefault
seccomp, no privilege escalation and all capabilities dropped: the
`containerSecurityContext` and `podSecurityContext` values. The Deployment does
not set `automountServiceAccountToken`, so the token is mounted. The operator
needs it to reach the API, and its ServiceAccount is dedicated to it. That is
the case the [baseline](../01-core-workloads/01-pods.md#baseline) allows.

### 2. Check the CRDs with the server before you install them

The CRD schema is the operator's input validation. It decides which `Cluster`
objects the API server will store. Read what it accepts before you apply one.
The two fields that matter here are `privileged`, under the container security
context, and the `primaryUpdateStrategy` enum.

```sh
helm template cnpg cnpg/cloudnative-pg --version 0.29.1 \
  --namespace cnpg-system --show-only templates/crds/crds.yaml > crds.yaml
grep -m1 -A4 'privileged:' crds.yaml
grep -m1 -A10 'primaryUpdateStrategy:' crds.yaml | tail -n 4
```

<!-- gate: output -->
```
                  privileged:
                    description: |-
                      Run container in privileged mode.
                      Processes in privileged containers are essentially equivalent to root on the host.
                      Defaults to false.
                - unsupervised
                - supervised
                type: string
              priorityClassName:
```

`privileged` is a boolean, and the schema accepts `true`. Schema validation
checks types, enums and required fields. It does not judge whether a container
should be privileged, so the schema cannot stop a Cluster from asking for one.
Admission can, and step 3 shows it. The enum accepts only `unsupervised` and
`supervised`, and the API server enforces that on every write.

Until the CRDs exist, the API server does not know the kind at all. A
client-side dry run shows that before any install. The `<` form reads the file
from standard input, so the error names STDIN:

```sh
kubectl apply --dry-run=client -f - < examples/bookstore/operators/cnpg-cluster.yaml
```

<!-- gate: output -->
```
error: resource mapping not found for name: "bookstore-db" namespace: "p08-05-bookstore" from "STDIN": no matches for kind "Cluster" in version "postgresql.cnpg.io/v1"
ensure CRDs are installed first
```

The same `no matches for kind` result appears for every CRD-backed file in the
guide, such as [`velero-backup.yaml`](../examples/bookstore/operators/velero-backup.yaml).
It means the type is missing, not that the file is wrong. Now dry-run the
chart's CRDs against the server. Both commands store nothing:

```sh
kubectl apply --dry-run=server -f crds.yaml
kubectl apply --dry-run=server --server-side -f crds.yaml
```

<!-- gate: output -->
```
customresourcedefinition.apiextensions.k8s.io/backups.postgresql.cnpg.io created (server dry run)
customresourcedefinition.apiextensions.k8s.io/clusterimagecatalogs.postgresql.cnpg.io created (server dry run)
customresourcedefinition.apiextensions.k8s.io/databaseroles.postgresql.cnpg.io created (server dry run)
customresourcedefinition.apiextensions.k8s.io/databases.postgresql.cnpg.io created (server dry run)
customresourcedefinition.apiextensions.k8s.io/failoverquorums.postgresql.cnpg.io created (server dry run)
customresourcedefinition.apiextensions.k8s.io/imagecatalogs.postgresql.cnpg.io created (server dry run)
customresourcedefinition.apiextensions.k8s.io/publications.postgresql.cnpg.io created (server dry run)
customresourcedefinition.apiextensions.k8s.io/scheduledbackups.postgresql.cnpg.io created (server dry run)
customresourcedefinition.apiextensions.k8s.io/subscriptions.postgresql.cnpg.io created (server dry run)
Error from server (Invalid): error when creating "crds.yaml": CustomResourceDefinition.apiextensions.k8s.io "clusters.postgresql.cnpg.io" is invalid: metadata.annotations: Too long: may not be more than 262144 bytes
Error from server (Invalid): error when creating "crds.yaml": CustomResourceDefinition.apiextensions.k8s.io "poolers.postgresql.cnpg.io" is invalid: metadata.annotations: Too long: may not be more than 262144 bytes
```

The second command, server-side apply, prints the following:

<!-- gate: output -->
```
customresourcedefinition.apiextensions.k8s.io/backups.postgresql.cnpg.io serverside-applied (server dry run)
customresourcedefinition.apiextensions.k8s.io/clusterimagecatalogs.postgresql.cnpg.io serverside-applied (server dry run)
customresourcedefinition.apiextensions.k8s.io/clusters.postgresql.cnpg.io serverside-applied (server dry run)
customresourcedefinition.apiextensions.k8s.io/databaseroles.postgresql.cnpg.io serverside-applied (server dry run)
customresourcedefinition.apiextensions.k8s.io/databases.postgresql.cnpg.io serverside-applied (server dry run)
customresourcedefinition.apiextensions.k8s.io/failoverquorums.postgresql.cnpg.io serverside-applied (server dry run)
customresourcedefinition.apiextensions.k8s.io/imagecatalogs.postgresql.cnpg.io serverside-applied (server dry run)
customresourcedefinition.apiextensions.k8s.io/poolers.postgresql.cnpg.io serverside-applied (server dry run)
customresourcedefinition.apiextensions.k8s.io/publications.postgresql.cnpg.io serverside-applied (server dry run)
customresourcedefinition.apiextensions.k8s.io/scheduledbackups.postgresql.cnpg.io serverside-applied (server dry run)
customresourcedefinition.apiextensions.k8s.io/subscriptions.postgresql.cnpg.io serverside-applied (server dry run)
```

Client-side apply refuses two of the eleven CRDs. kubectl stores the applied
object in a last-applied annotation, and the `clusters` and `poolers`
definitions are too large for that annotation's 256 KiB limit. Server-side
apply writes no such annotation and accepts all eleven, so use `--server-side`
for these CRDs.

### 3. Write the migration Pod that the restricted namespace admits

The migration Pod in step 7 runs the Bookstore's schema SQL against the new
database. The namespace from the prerequisites carries `restricted`, so the Pod
carries the [baseline](../01-core-workloads/01-pods.md#baseline) in full. Save
this as `migrate.yaml`, then dry-run it. The dry run stores nothing:

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: db-migrate-cnpg
  namespace: bookstore
  labels:
    app: db-migrate
spec:
  restartPolicy: Never
  serviceAccountName: migrate-sa
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 26                  # the instance UID, read in step 5
    runAsGroup: 26                 # the instance GID, read in step 5
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: migrate
      image: ghcr.io/cloudnative-pg/postgresql:16.10-minimal-trixie@sha256:294fd7631f8d66fa54bf6ffa2948af685a20fb695fe748a6bafa71c42f1233b7
      command: ["/bin/sh", "-c"]
      args:
        - |
          until pg_isready -q; do sleep 2; done
          psql -v ON_ERROR_STOP=1 -c "CREATE TABLE IF NOT EXISTS books (id SERIAL PRIMARY KEY, title TEXT, author TEXT, price NUMERIC); CREATE TABLE IF NOT EXISTS orders (id SERIAL PRIMARY KEY, book_id INT, qty INT, created_at TIMESTAMPTZ);"
          echo migration complete
      env:
        - name: PGHOST
          value: bookstore-db-rw.bookstore.svc.cluster.local
        - name: PGDATABASE
          value: bookstore
        - name: PGUSER
          valueFrom: {secretKeyRef: {name: cnpg-app-credentials, key: username}}
        - name: PGPASSWORD
          valueFrom: {secretKeyRef: {name: cnpg-app-credentials, key: password}}
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
      resources:
        requests: {cpu: 50m, memory: 64Mi}
        limits: {memory: 128Mi}
      volumeMounts:
        - name: tmp
          mountPath: /tmp
  volumes:
    - name: tmp
      emptyDir: {}
```

```sh
kubectl apply --dry-run=server -f migrate.yaml
```

<!-- gate: output -->
```
pod/db-migrate-cnpg created (server dry run)
```

The Pod names `migrate-sa`, the ServiceAccount from step 0 that mounts no token
and has no API rights. Its `app: db-migrate` label lets the network policy in
step 5 reach the instances. [Chapter 08.04](04-multi-tenancy-and-namespaces.md)
runs the same admission check on a privileged Pod and prints the refusal, which
lists every rule the Pod breaks. This chapter does not repeat that refusal. The
same check runs on the Pods CloudNativePG creates, so an instance that a
Cluster asks to run privileged never starts in this namespace.

The UID and GID in the Pod are the values the operator gives the instances.
Step 5 reads them from a running instance, so check them there before you apply
this Pod to a cluster you run.

The [CloudNativePG security page](https://github.com/cloudnative-pg/cloudnative-pg/blob/main/docs/src/security.md)
says the instance pods run with a read-only root filesystem, as non-root, with
RuntimeDefault seccomp when the Cluster leaves it unset, and with privilege
escalation off and all capabilities dropped by default. The same page says the
admission chain, not the operator, enforces Pod Security profiles. The
restricted namespace is that chain, so it is the backstop when a Cluster asks
for more.

### 4. Install the operator with its version and digest pinned

Chart 0.29.1 is the newest in the `cnpg` repository (`helm search repo
cnpg/cloudnative-pg --versions`, checked 2026-10-31), and it ships operator
1.30.1, the newest release. Upstream's supported-releases page lists
Kubernetes 1.34 to 1.36 as supported for the 1.30 line and 1.37 as "tested,
but not supported". The guide's lab cluster is on 1.37, so the operator's
compatibility with it is not established here, and the chapter's own install
was not run (see the captured-output note). Read upstream's page again before
you pin a cluster to this operator.

Dry-run the chart's objects into the restricted namespace first. Nothing is
stored. A Pod Security violation in the operator's pod template would appear
here as a warning, because the namespace sets `warn` to restricted. The same
dry run sets the operator's requests and memory limit, which the baseline asks
for:

```sh
OP_TAG='1.30.1@sha256:923c267ec29636db3bee20f993d0ec4973fa22998e1adad37da79e4d32b5bc07'
OP_RES='--set resources.requests.cpu=100m --set resources.requests.memory=100Mi --set resources.limits.memory=200Mi'
helm template cnpg cnpg/cloudnative-pg --version 0.29.1 \
  --namespace cnpg-system --set image.tag="$OP_TAG" $OP_RES \
  --show-only templates/deployment.yaml > operator-deploy.yaml
grep -m1 'image:' operator-deploy.yaml
awk '/^        resources:/{on=1} /^        securityContext:/{on=0} on' operator-deploy.yaml
helm template cnpg cnpg/cloudnative-pg --version 0.29.1 \
  --namespace cnpg-system --set image.tag="$OP_TAG" $OP_RES \
  --show-only templates/rbac.yaml --show-only templates/config.yaml \
  --show-only templates/deployment.yaml --show-only templates/service.yaml \
  > operator.yaml
kubectl apply --dry-run=server -n cnpg-system -f operator.yaml
```

<!-- gate: output -->
```
        image: "ghcr.io/cloudnative-pg/cloudnative-pg:1.30.1@sha256:923c267ec29636db3bee20f993d0ec4973fa22998e1adad37da79e4d32b5bc07"
        resources:
          limits:
            memory: 200Mi
          requests:
            cpu: 100m
            memory: 100Mi
serviceaccount/cnpg-cloudnative-pg created (server dry run)
clusterrole.rbac.authorization.k8s.io/cnpg-cloudnative-pg created (server dry run)
clusterrole.rbac.authorization.k8s.io/cnpg-cloudnative-pg-view created (server dry run)
clusterrole.rbac.authorization.k8s.io/cnpg-cloudnative-pg-edit created (server dry run)
clusterrolebinding.rbac.authorization.k8s.io/cnpg-cloudnative-pg created (server dry run)
configmap/cnpg-controller-manager-config created (server dry run)
deployment.apps/cnpg-cloudnative-pg created (server dry run)
service/cnpg-webhook-service created (server dry run)
```

No warning appears, so the operator's pod template meets the restricted rules.
The image line carries the version and the digest together. The chart joins
`image.tag` to the repository with a colon, which gives the reference above.
The resources block sets 100m CPU and 100Mi memory requested, with a 200Mi
memory limit. Those are the chart's commented example values. They suit a small
operator, not a production controller, so measure yours before you rely on them.
Now install the chart with the same pins and the same resources:

```sh
helm install cnpg cnpg/cloudnative-pg --version 0.29.1 \
  --namespace cnpg-system \
  --set image.tag="$OP_TAG" $OP_RES \
  --wait --timeout 5m
kubectl -n cnpg-system rollout status deploy/cnpg-cloudnative-pg
```

Upgrading the operator is a change of its own. Bump the chart version and the
digest in one reviewed change, and read the new ClusterRole render from step 1
before you apply it. Watch the operator's own pod as well as the database. If
the operator is down, existing instances keep running, but nothing fails over.

### 5. Apply the Cluster and read its status

Create the basic-auth Secret first, with a password generated now. The Cluster
reads it at bootstrap, and the manifest carries no password. Apply the network
policy first, so the instances start under it:

```sh
PGPASS=$(openssl rand -hex 16)
kubectl create secret generic cnpg-app-credentials -n bookstore \
  --type=kubernetes.io/basic-auth \
  --from-literal=username=bookstore --from-literal=password="$PGPASS"
kubectl apply -f examples/bookstore/operators/cnpg-networkpolicy.yaml
kubectl apply -f examples/bookstore/operators/cnpg-cluster.yaml
kubectl wait cluster/bookstore-db -n bookstore \
  --for=jsonpath='{.status.readyInstances}'=3 --timeout=420s
kubectl get cluster bookstore-db -n bookstore
kubectl get svc -n bookstore -l cnpg.io/cluster=bookstore-db
```

The file pins the Postgres image by digest and sets `enableSuperuserAccess` to
`false`, so the operator creates no superuser Secret. `monitoring` sets
`enablePodMonitor: false`, because that field is deprecated upstream. Scrape the
instances with a PodMonitor you write ([Part 06](../06-production-readiness/01-observability-metrics.md)).
`inheritedMetadata` gives the label `app: postgres` to the objects the operator
creates for the Cluster. The API reference says those are all resources related
to the Cluster. The Cluster's own labels do not reach the instance Pods, so
without this block the network policy selects nothing.

The network policy lets the operator reach each instance on 8000 and 5432, lets
the instances replicate to each other on 5432, and lets the catalog, orders and
migration Pods reach the instances on 5432. The operator's webhook port, 9443,
admits the API server. The policy adds no namespace-wide default-deny, and the
stateless tier has no policy in this chapter. It does not allow metrics
scrapes, so add a rule from the monitoring namespace before you scrape the
instance port 9187 or the operator port 8080. Enforcement needs a network
plugin that enforces NetworkPolicy.

Creating a `Cluster` is a privileged act, and it is not the only one. Write
access to `databaseroles.postgresql.cnpg.io` is equivalent to superuser on the
clusters in its namespace, because a DatabaseRole can set `superuser: true`
and join any role. Write access to `poolers.postgresql.cnpg.io` lets its
`authQuery` run arbitrary SQL. A Cluster writer controls its Pods, and the
annotations `cnpg.io/podPatch`, `cnpg.io/validation` and
`cnpg.io/reconciliationLoop` fall under the same RBAC. Setting
`cnpg.io/validation` to `disabled` bypasses the operator's own webhook, so
that webhook is advisory, not a boundary. The `postInitSQL` hooks and inline
managed roles on a Cluster also reach superuser. Grant write access to these
three resources only to the people who run the database, with ordinary RBAC,
as [Part 05 ch.01](../05-security/01-authn-authz-rbac.md) describes. The
[CloudNativePG security
page](https://github.com/cloudnative-pg/cloudnative-pg/blob/v1.30.1/docs/src/security.md)
sets out each of these under RBAC on Custom Resources. On a shared cluster,
the platform team owns the image rule: name images through a
`ClusterImageCatalog` (`spec.imageCatalogRef`), and reject a free `imageName`
with an admission rule. This chapter ships no such rule.

The Services `bookstore-db-rw`, `-ro` and `-r` are CloudNativePG's names for the
primary, the replicas and any instance. The rewire in step 7 uses `-rw`. Check
the instance Pods on your cluster as well:

```sh
PRIMARY=$(kubectl get cluster bookstore-db -n bookstore -o jsonpath='{.status.currentPrimary}')
kubectl get pod "$PRIMARY" -n bookstore -o jsonpath='{.spec.securityContext.runAsUser}{" "}{.spec.securityContext.runAsGroup}{"\n"}'
```

The two numbers are the pod-level UID and GID the operator gives every instance.
Both default to 26, and the Postgres image declares user 26. Step 3's migration
Pod must run as the same identity, so compare the values before you apply it.
They come from a running instance, which is why this check sits here and not in
step 3.

### 6. Test the schema on the live Cluster

The API server checks every write against the schema from step 2. Try a value
outside the enum with a server dry run, which stores nothing:

```sh
kubectl patch cluster bookstore-db -n bookstore --type merge --dry-run=server \
  -p '{"spec":{"primaryUpdateStrategy":"yolo"}}'
```

The server should refuse `yolo`, because the CRD's enum allows only
`unsupervised` and `supervised`. The check comes from the schema, so every
client gets the same answer. Kubernetes describes how CRD schemas validate in
[Extend the Kubernetes API with CustomResourceDefinitions](https://kubernetes.io/docs/tasks/extend-kubernetes/custom-resources/custom-resource-definitions/).
The `privileged` field passes the same validation as any boolean. That is why
step 3 exists.

### 7. Migrate the database, then rewire catalog and orders

The CloudNativePG database starts empty. `initdb` created the database and its
owner, not the Bookstore tables. The canonical migrate Job
(`21-db-migrate-job.yaml`) points at the DIY Service, which this chapter does
not create. Run the same idempotent SQL as the restricted Pod from step 3,
against the `-rw` Service:

```sh
kubectl apply -f migrate.yaml
kubectl wait pod/db-migrate-cnpg -n bookstore \
  --for=jsonpath='{.status.phase}'=Succeeded --timeout=300s
kubectl logs pod/db-migrate-cnpg -n bookstore
kubectl delete pod db-migrate-cnpg -n bookstore
```

Next, deploy catalog and orders. They still carry the canonical `DB_DSN`, which
names the DIY host, so they are not Ready yet. Redis stays because the catalog
config sets `REDIS_ADDR`. RabbitMQ is left out. The orders manifest reads
`AMQP_URL` from the `db-credentials` Secret, so orders logs a failed publish for
each order it takes. The publish is best-effort, so the order itself is not
affected.

```sh
kubectl apply -f examples/bookstore/raw-manifests/12-redis.yaml
kubectl apply -f examples/bookstore/raw-manifests/40-services.yaml
kubectl apply -f examples/bookstore/raw-manifests/10-catalog-deploy.yaml
kubectl apply -f examples/bookstore/raw-manifests/14-orders-deploy.yaml
```

The rewire moves only the host, and it keeps the password out of the
Deployment spec. The DSN goes into a Secret, and `kubectl set env --from
--keys` makes the Deployment read that key from the Secret:

```sh
PGPASS=$(kubectl get secret cnpg-app-credentials -n bookstore \
  -o jsonpath='{.data.password}' | base64 -d)
kubectl create secret generic bookstore-db-dsn -n bookstore \
  --from-literal=DB_DSN="host=bookstore-db-rw.bookstore.svc.cluster.local port=5432 user=bookstore password=$PGPASS dbname=bookstore sslmode=require"
kubectl set env deploy/catalog deploy/orders -n bookstore \
  --from=secret/bookstore-db-dsn --keys=DB_DSN
kubectl set env deploy/catalog -n bookstore --list | grep '^DB_DSN'
kubectl rollout status deploy/catalog -n bookstore
kubectl rollout status deploy/orders -n bookstore
kubectl logs deploy/catalog -n bookstore | grep 'postgres configured'
```

`sslmode=require` encrypts the connection but does not check the server's
certificate. The lab keeps it, for the reason step 1 gives. Production should
use `verify-full` with the CA certificate the operator generates, mounted into
catalog and orders: a Secret and trust change, not a flag flip.

### 8. Fail the primary over

A bare StatefulSet cannot do this, which is the point of the operator. Delete
the primary and watch the operator promote a replica and move the `-rw`
Service:

```sh
PRIMARY=$(kubectl get cluster bookstore-db -n bookstore -o jsonpath='{.status.currentPrimary}')
kubectl delete pod "$PRIMARY" -n bookstore
for i in $(seq 90); do
  NEW=$(kubectl get cluster bookstore-db -n bookstore -o jsonpath='{.status.currentPrimary}')
  [ "$NEW" != "$PRIMARY" ] && break
  sleep 2
done
kubectl wait cluster/bookstore-db -n bookstore \
  --for=jsonpath='{.status.readyInstances}'=3 --timeout=300s
kubectl get cluster bookstore-db -n bookstore
```

The loop waits up to three minutes for `currentPrimary` to name another Pod,
and the wait for three ready instances. The listing shows the new primary. Catalog and orders reach the new primary
through the same name, `bookstore-db-rw`, because their DSN names the Service
and not a pod. That is the rewire's purpose.

**Check your work.** From the repository root, `make lab-check CH=08.05` tells
you which points of this lab are done and which are not yet. It covers steps 4
to 8: the operator, the Cluster, the rewire and the failover. Run it before
step 9, which takes the rewire back.

### 9. Revert the rewire, then clean up

Revert by restoring the previous pod template, which carries the canonical
`DB_DSN` value. Do not unset the variable instead. With `DB_DSN` unset, the
catalog silently serves its built-in sample books.

```sh
kubectl rollout undo deploy/catalog -n bookstore
kubectl rollout undo deploy/orders -n bookstore
```

The canonical host has no Service in this chapter, so these pods stop being
Ready until the canonical database returns. That is the expected state without
the DIY StatefulSet.

On a kind cluster you own, `kind delete cluster --name bookstore` is the quick
reset. On a cluster you share, delete what this chapter created:

```sh
kubectl delete cluster bookstore-db -n bookstore --wait=true
kubectl delete namespace bookstore --wait=true
helm uninstall cnpg -n cnpg-system
kubectl get crd -o name | grep 'cnpg.io' | while read -r c; do kubectl delete "$c"; done
kubectl delete namespace cnpg-system --wait=true
```

The CRD line removes any CloudNativePG CRD that the uninstall left behind.
Deleting a CRD deletes every object of its kind, so run it only after the
Cluster is gone, as above.

### 10. Delete an owner three ways

**Run it with its script.** The blocks of steps 10 to 12 show what
[labs/08-05-deletion.sh](../examples/security-lab/labs/08-05-deletion.sh) runs,
so do not paste them as they stand.

Transcript steps 12a to 12d. Steps 10 to 12 need a cluster you own, `kubectl`
and `jq`. They install no operator, run no workload and pull no image, so a
fresh kind cluster is enough, including the one from step 0.

The output below depends on version 1.37: the `Endpoints` deprecation warning,
the `-v=8` request body and the FQDN warning are all 1.37 output. The lab
script refuses to run unless the `kubectl` client and the API server are both
1.37. It pins no tool by digest and downloads nothing. The workflow installs
`kubectl` at v1.37.2, and `jq` comes from the runner image and is not pinned.
Its first command prints the versions:

```bash
kubectl version
```

<!-- gate: output -->
```
Client Version: v1.37.2
Kustomize Version: v5.8.1
Server Version: v1.37.0
```

A child names its owner in `metadata.ownerReferences`. The mode of the owner's
delete decides what happens to the children. `kubectl delete --cascade` takes
one of three values:

- `background`, the default. The API server deletes the owner at once, and the
  garbage collector deletes the children behind it.
- `foreground`. The owner stays, with a `deletionTimestamp` and the
  `foregroundDeletion` finalizer, until the children that block it are gone.
- `orphan`. The owner goes and the children stay. They lose their owner
  reference and are not deleted.

Only a child whose owner reference sets `blockOwnerDeletion: true` holds a
foreground delete. A child with the field false does not hold the owner. The
field defaults to false. On a cluster that enables the
`OwnerReferencesPermissionEnforcement` admission plugin, setting it also needs
delete permission on the owner, or the API server returns 422. The plugin is
off by default, because it is not in the default-on list in
[plugins.go][plugins-src] at v1.37.0. The lab ran as the cluster admin on a
kind cluster that does not enable it, so it never exercised that check.
[Chapter 11.02][ch1102] says the same, and the [admission controllers
reference][adm-doc] describes the plugin. Cross-namespace owners are refused
by design: an owner outside the child's namespace is treated as absent, and
the garbage collection page names the event `OwnerRefInvalidNamespace` for it.
This lab does not run that case.

Each owner reference names the owner's `uid`, so the lab reads the uid and
writes it into the children. The children also carry the finalizer
`example.com/lab-hold`. No controller removes it, so a child stays in the list
while it is deleting, and you can watch the collector's work. The lab removes
a hold only where a step says so, and after each mode with the `release`
helper that this step shows.
[01.04](../01-core-workloads/04-replicasets-and-deployments.md) describes the
Deployment cascade and [01.05](../01-core-workloads/05-statefulsets.md) has a
StatefulSet `--cascade=orphan` exercise. Neither runs foreground or
background. The steps below use ConfigMaps to keep the output short.

The lab reads state that controllers set a moment after a command returns.
Before such a read it polls until the state is there: until the children carry
a `deletionTimestamp`, until the namespace shows its conditions, and until the
children are gone. The polls are not printed, because they are not commands
you need to run. Run by hand, a read can come back empty, or a namespace can
show no conditions yet: repeat the read after a few seconds.

The lab creates five namespaces for steps 10 to 12, each labelled `restricted`
as step 1 labels `cnpg-system`:

```bash
for n in gc stuck victim agg force; do
  kubectl create namespace p08-05-$n
  kubectl label namespace p08-05-$n pod-security.kubernetes.io/enforce=restricted pod-security.kubernetes.io/audit=restricted pod-security.kubernetes.io/warn=restricted
done
```

<!-- gate: output -->
```
namespace/p08-05-gc created
namespace/p08-05-gc labeled
namespace/p08-05-stuck created
namespace/p08-05-stuck labeled
namespace/p08-05-victim created
namespace/p08-05-victim labeled
namespace/p08-05-agg created
namespace/p08-05-agg labeled
namespace/p08-05-force created
namespace/p08-05-force labeled
```

The `mk` helper makes a parent ConfigMap in `gc`, named by its argument, and
two children. The child `blocker` sets `blockOwnerDeletion: true`, and
`bystander` sets it to false. The second helper, `release`, removes the
finalizer from both children of a parent with a merge patch, so that they can
go. It skips a child that is already gone. Both functions are defined at the
top of the lab script, and `declare -f` prints them. The output below leaves
out the heredoc that applies each child, which `# ...` marks:

```bash
declare -f mk release
```

<!-- gate: output -->
```
mk () 
{ 
    kubectl -n p08-05-gc create configmap "$1" > /dev/null || return;
    local uid;
    uid=$(kubectl -n p08-05-gc get configmap "$1" -o jsonpath='{.metadata.uid}');
    for pair in blocker:true bystander:false;
    do
# ...
    done
}
release () 
{ 
    for c in blocker bystander;
    do
        kubectl -n p08-05-gc patch configmap "$1-$c" --type=merge -p '{"metadata":{"finalizers":null}}' 2> /dev/null;
    done
}
```

Each child that the heredoc applies is a ConfigMap with these fields, shown
for the parent `bg`. Copy `mk` from the script to run the steps below:

```yaml
metadata:
  name: bg-blocker             # bg-bystander for the other child
  labels: {lab: p08-05}
  finalizers: ["example.com/lab-hold"]
  ownerReferences:
  - {apiVersion: v1, kind: ConfigMap, name: bg, uid: <uid of bg>, blockOwnerDeletion: true}
```

`show` prints the table that follows. It lists the ConfigMaps the lab
labelled, with the deletion time, the owner's name, the `blockOwnerDeletion`
value and the finalizers:

```bash
show() {
  kubectl -n p08-05-gc get configmap -l lab=p08-05 --sort-by=.metadata.name -o custom-columns='NAME:.metadata.name,DELETING:.metadata.deletionTimestamp,OWNER:.metadata.ownerReferences[0].name,BLOCKS:.metadata.ownerReferences[0].blockOwnerDeletion,FINALIZERS:.metadata.finalizers'
}
mk bg
show
```

<!-- gate: output -->
```
NAME           DELETING   OWNER   BLOCKS   FINALIZERS
bg-blocker     <none>     bg      true     [example.com/lab-hold]
bg-bystander   <none>     bg      false    [example.com/lab-hold]
```

Background is the default. Delete the owner and read the children:

```bash
kubectl -n p08-05-gc delete configmap bg --wait=false
```

<!-- gate: output -->
```
configmap "bg" deleted from p08-05-gc namespace
```

```bash
show
```

<!-- gate: output -->
```
NAME           DELETING               OWNER   BLOCKS   FINALIZERS
bg-blocker     2026-12-12T07:28:16Z   bg      true     [example.com/lab-hold]
bg-bystander   2026-12-12T07:28:16Z   bg      false    [example.com/lab-hold]
```

The owner is gone, and both children carry a `deletionTimestamp`. The OWNER
column still shows `bg`, though no object of that name is left. The finalizer
holds them, so remove it with `release`:

```bash
release bg
```

<!-- gate: output -->
```
configmap/bg-blocker patched
configmap/bg-bystander patched
```

The children go within a second or two. The lab waits until
`kubectl -n p08-05-gc get configmap -l lab=p08-05` lists nothing before the
next mode, so that the tables below show one parent at a time.

Foreground keeps the owner. `--cascade=foreground` sends
`propagationPolicy: Foreground` in the request body, and `-v=8` prints that
body. The raw API takes the same field in DeleteOptions. The lab greps the
body out of the verbose output:

```bash
mk fg
kubectl -n p08-05-gc delete configmap fg --cascade=foreground --wait=false -v=8 2>&1 | grep -A1 '"Request Body"' | tail -n 1 | sed 's/^[[:space:]]*//'
```

<!-- gate: output -->
```
{"propagationPolicy":"Foreground"}
```

The owner now has a `deletionTimestamp` and the `foregroundDeletion` finalizer.
Both children are deleting too:

```bash
kubectl -n p08-05-gc get configmap fg -o jsonpath='{.metadata.deletionTimestamp}{"\n"}{.metadata.finalizers}{"\n"}'
show
```

<!-- gate: output -->
```
2026-12-12T07:28:17Z
["foregroundDeletion"]
NAME           DELETING               OWNER   BLOCKS   FINALIZERS
fg-blocker     2026-12-12T07:28:17Z   fg      true     [example.com/lab-hold]
fg-bystander   2026-12-12T07:28:17Z   fg      false    [example.com/lab-hold]
```

Release only the child that blocks. The owner goes, and the bystander stays:

```bash
kubectl -n p08-05-gc patch configmap fg-blocker --type=merge -p '{"metadata":{"finalizers":null}}'
```

<!-- gate: output -->
```
configmap/fg-blocker patched
```

```bash
show
```

<!-- gate: output -->
```
NAME           DELETING               OWNER   BLOCKS   FINALIZERS
fg-bystander   2026-12-12T07:28:17Z   fg      false    [example.com/lab-hold]
```

The bystander never held the owner, and it is still deleting. Release it. The
blocker is already gone, so `release` skips it:

```bash
release fg
```

<!-- gate: output -->
```
configmap/fg-bystander patched
```

Orphan removes the owner and keeps the children. The lab runs it on a third
pair:

```bash
mk orph
kubectl -n p08-05-gc delete configmap orph --cascade=orphan --wait=true
show
```

<!-- gate: output -->
```
configmap "orph" deleted from p08-05-gc namespace
NAME             DELETING   OWNER    BLOCKS   FINALIZERS
orph-blocker     <none>     <none>   <none>   [example.com/lab-hold]
orph-bystander   <none>     <none>   <none>   [example.com/lab-hold]
```

Both children remain, with no owner and no `deletionTimestamp`. The finalizer
is still on them, so nothing removed them. The modes differ in order and in
what they leave: background and foreground remove the children, foreground
keeps the owner until the blocking children are gone, and orphan keeps the
children. Release the orphans too:

```bash
release orph
```

<!-- gate: output -->
```
configmap/orph-blocker patched
configmap/orph-bystander patched
```

Do not skip the three `release` calls. A child that keeps its finalizer stays
in `p08-05-gc`, the next `show` lists it, and the delete of that namespace at
the end of step 12 waits for it until the 180 second timeout.

### 11. A finalizer whose controller is gone

Transcript steps 12e to 12g and 12l.

When a delete reaches an object with finalizers, the API server sets its
`deletionTimestamp` and returns 202 Accepted. The object stays Terminating
until `metadata.finalizers` is empty. The controller that owns each finalizer
sees the timestamp, does its work, and removes its own key. Then the object
goes.

A namespace works the same way. Its content is deleted first, and the
namespace goes when nothing with a finalizer is left. The lab holds a namespace
open with a ConfigMap whose finalizer has no controller in the cluster. The
delete has a timeout on purpose, so the namespace stays Terminating for the
rest of the step. This is a deliberate action:

```bash
kubectl -n p08-05-stuck create configmap plain
kubectl -n p08-05-stuck create configmap held
kubectl -n p08-05-stuck patch configmap held --type=merge -p '{"metadata":{"finalizers":["example.com/lab-cleanup"]}}'
```

<!-- gate: output -->
```
configmap/plain created
configmap/held created
configmap/held patched
```

```bash
kubectl delete namespace p08-05-stuck --timeout=15s
```

<!-- gate: output -->
```
namespace "p08-05-stuck" deleted
error: timed out waiting for the condition on namespaces/p08-05-stuck
```

The timeout is the expected result. The namespace is still there, and its
conditions say why. Read them with `jq`:

```bash
kubectl get namespace p08-05-stuck -o json | jq -r '.status.phase, (.status.conditions[] | "\(.type) \(.status) \(.reason): \(.message)")'
```

<!-- gate: output -->
```
Terminating
NamespaceDeletionDiscoveryFailure False ResourcesDiscovered: All resources successfully discovered
NamespaceDeletionGroupVersionParsingFailure False ParsedGroupVersions: All legacy kube types successfully parsed
NamespaceDeletionContentFailure False ContentDeleted: All content successfully deleted, may be waiting on finalization
NamespaceContentRemaining True SomeResourcesRemain: Some resources are remaining: configmaps. has 1 resource instances
NamespaceFinalizersRemaining True SomeFinalizersRemain: Some content in the namespace has finalizers remaining: example.com/lab-cleanup in 1 resource instances
```

The namespace reports five condition types. A healthy one has status False, as
the first three lines show. The source at v1.37.0 sets these failure reasons:
`DiscoveryFailed`, `GroupVersionParsingFailed`, `ContentDeletionFailed`,
`SomeResourcesRemain` and `SomeFinalizersRemain`. They are set in
[status_condition_utils.go](https://github.com/kubernetes/kubernetes/blob/v1.37.0/pkg/controller/namespace/deletion/status_condition_utils.go),
and the types are in
[types.go](https://github.com/kubernetes/kubernetes/blob/v1.37.0/staging/src/k8s.io/api/core/v1/types.go).
Two of them name a cause: `NamespaceContentRemaining` lists the types left, and
`NamespaceFinalizersRemaining` names the finalizer and the count. In this run
both are True.

`NamespaceDeletionContentFailure` is False here, and it is the one to know when
it turns True. Its reason is `ContentDeletionFailed`, and its message reads
`Failed to delete all resource types, N remaining`, followed by the errors.
The namespace controller sets it when its delete of a resource type returns an
error. It ignores NotFound and MethodNotSupported, so what sets it is a delete
that the API server rejects, for example a validating admission webhook that
denies `DELETE`. The error in the message names the cause, and the cure is
there: fix the webhook or the failure it reports. A finalizer is not the cause
and clearing one does not help. The source is
[namespaced_resources_deleter.go][ns-src]. The lab did not run this case.

Work down this ladder in order. Each rung is one command, and you stop at the
first rung that names the cause.

**Rung 1: read the conditions.** The command above does it. The True
condition and its reason tell you which kind of cause to look for.

**Rung 2: list what remains.** The loop lists each namespaced type that holds
objects in the namespace:

```bash
kubectl api-resources --verbs=list --namespaced -o name | xargs -n1 kubectl get --show-kind --ignore-not-found -o name -n p08-05-stuck
```

<!-- gate: output -->
```
configmap/held
Warning: v1 Endpoints is deprecated in v1.33+; use discovery.k8s.io/v1 EndpointSlice
```

The `Endpoints` warning is real output on v1.37. The loop lists the deprecated
core Endpoints type, so the warning says nothing about this namespace.

**Rung 3: read the finalizer on each object the list names, and find the
controller that owns that key.**

```bash
kubectl -n p08-05-stuck get configmap held -o jsonpath='{.metadata.finalizers}{"\n"}'
```

<!-- gate: output -->
```
["example.com/lab-cleanup"]
```

In this lab nothing owns `example.com/lab-cleanup`. In a real cluster, a key
with no running controller is the case this ladder is for. To find the owner
of a key, read its domain: `example.com/lab-cleanup` belongs to whoever
controls `example.com`. Then run `kubectl get crd` and look for CRDs in that
domain, and read the install manifests or the chart of the operator that
registers them. A custom resource whose operator was uninstalled first is the
usual case: its key now has no controller. A CRD that you delete while objects
of its kind hold finalizers stays Terminating until they are gone, because the
CRD's own finalizer deletes its instances ([crd_finalizer.go][crd-src]).
Reinstall the operator at the version that wrote the key, or clear the key on
that one object once its cleanup no longer matters (rung 4). The lab did not
run a custom resource whose operator was removed. The operator side of a
finalizer, and what happens when its controller is scaled to zero, are run in
[11.02](../11-advanced-production-patterns/02-operator-development.md).

**Rung 4: fix the cause.** Bring the controller back. If the controller is
gone for good and its job no longer matters, remove the finalizer from that
one object. The upstream finalizer page warns against removing finalizers by
hand to unstick a delete. It says to do so only when the finalizer's purpose
is understood and is met another way. The lab does this on one ConfigMap:

```bash
kubectl -n p08-05-stuck patch configmap held --type=merge -p '{"metadata":{"finalizers":null}}'
kubectl wait --for=delete namespace/p08-05-stuck --timeout=120s
```

<!-- gate: output -->
```
configmap/held patched
namespace/p08-05-stuck condition met
```

The namespace was gone two seconds after the patch in the recorded run. While
finalizers remain, the namespace controller requeues after about 8 seconds
(half of its 15 second estimate, plus one), so do not promise a time. The
source is [namespace_controller.go][nsctl-src] at v1.37.0.

**Rung 5, the last resort: the `finalize` subresource.** It removes the
namespace object without running any cleanup. It leaves in storage whatever the
namespace controller had not yet removed. Use it only when you have accepted
that, and it does not replace rungs 3 and 4. The lab shows what it leaves, on
a namespace set up the same way:

```bash
kubectl -n p08-05-force create configmap held
kubectl -n p08-05-force patch configmap held --type=merge -p '{"metadata":{"finalizers":["example.com/lab-cleanup"]}}'
kubectl delete namespace p08-05-force --wait=false
```

<!-- gate: output -->
```
configmap/held created
configmap/held patched
namespace "p08-05-force" deleted
```

The call below is the deliberate last resort. It empties `spec.finalizers` on
the namespace and sends the object to the `finalize` endpoint. It prints the
phase the call returns:

```bash
kubectl get namespace p08-05-force -o json | jq '.spec.finalizers = []' | kubectl replace --raw /api/v1/namespaces/p08-05-force/finalize -f - | jq -r '.status.phase'
```

<!-- gate: output -->
```
Terminating
```

The reply still says Terminating, but the namespace object is gone. Check
that, create a namespace of the same name, label it as the others, and read
the ConfigMap:

```bash
kubectl get namespace p08-05-force
kubectl create namespace p08-05-force
kubectl label namespace p08-05-force pod-security.kubernetes.io/enforce=restricted pod-security.kubernetes.io/audit=restricted pod-security.kubernetes.io/warn=restricted
kubectl -n p08-05-force get configmap held -o jsonpath='{.metadata.name}{" "}{.metadata.finalizers}{"\n"}'
```

<!-- gate: output -->
```
Error from server (NotFound): namespaces "p08-05-force" not found
namespace/p08-05-force created
namespace/p08-05-force labeled
held ["example.com/lab-cleanup"]
```

This is the security point of the ladder. The ConfigMap was still in storage
with its finalizer after the namespace object was removed. The new namespace
shows it with the same finalizer, and nothing will run the cleanup it was
waiting for. The namespace controller deletes content first, so an object that
it had already removed stays gone. What survives is what it had not removed:
an object held by a finalizer, as here, or an object of a type whose delete
never ran, such as one in a group that failed discovery. A tenant that is
offboarded by a forced `finalize` can leave such objects behind, and the next
owner of the name inherits them. The lab ran this with one ConfigMap, so list
what a namespace holds, Secrets included, before you force it. A Secret that a
finalizer holds survives in the same way. Tenant offboarding, with the order
that avoids orphaned resources, is in
[13.02][ch1302].

The lab clears the finalizer on the returned ConfigMap and deletes the
namespace again:

```bash
kubectl -n p08-05-force patch configmap held --type=merge -p '{"metadata":{"finalizers":null}}'
kubectl delete namespace p08-05-force --wait=true --timeout=180s
```

<!-- gate: output -->
```
configmap/held patched
namespace "p08-05-force" deleted
```

### 12. An unavailable APIService holds namespace deletion

Transcript steps 12h to 12k, 12m and 12n.

For a group that an APIService registers, the aggregation layer runs in the
kube-apiserver process and proxies `/apis/<group>/<version>` to the Service
that the APIService names. Discovery requests to that server must come back
within five seconds. The `Available` condition reports the state, and its
reason says what is wrong. In the availability controller, the reasons for
`Available: False` are `ServiceNotFound`, `FailedDiscoveryCheck` and, for a
ClusterIP Service only, `ServicePortError`, `EndpointsNotFound` and
`MissingEndpoints`. `Passed`
is the True reason, and `ServiceAccessError` and `EndpointsAccessError` set
Unknown when the controller cannot read the Service or its endpoints. The lab
runs only `ServiceNotFound` and `FailedDiscoveryCheck`. The source is in
[remote_available_controller.go](https://github.com/kubernetes/kubernetes/blob/v1.37.0/staging/src/k8s.io/kube-aggregator/pkg/controllers/status/remote/remote_available_controller.go).

The lab registers a group on a Service that is not there:

```bash
kubectl apply -f - <<EOF
apiVersion: apiregistration.k8s.io/v1
kind: APIService
metadata:
  name: v1alpha1.ghost.example.com
spec:
  group: ghost.example.com
  version: v1alpha1
  groupPriorityMinimum: 1000
  versionPriority: 15
  insecureSkipTLSVerify: true # lab only: a real one carries caBundle
  service: {namespace: p08-05-agg, name: ghost-api, port: 443}
EOF
```

<!-- gate: output -->
```
apiservice.apiregistration.k8s.io/v1alpha1.ghost.example.com created
```

The `insecureSkipTLSVerify` line turns off the check of the serving
certificate, so it is for the lab only. A real APIService carries a
`caBundle`, as the manifest comment says. Do not use the flag anywhere else.

Read the registration from four places:

```bash
kubectl get apiservice v1alpha1.ghost.example.com
kubectl get apiservice v1alpha1.ghost.example.com -o json | jq -r '.status.conditions[] | "\(.type) \(.status) \(.reason): \(.message)"'
kubectl get --raw /apis/ghost.example.com/v1alpha1
kubectl api-resources --api-group=ghost.example.com
```

<!-- gate: output -->
```
NAME                         SERVICE                AVAILABLE                 AGE
v1alpha1.ghost.example.com   p08-05-agg/ghost-api   False (ServiceNotFound)   0s
Available False ServiceNotFound: service/ghost-api in "p08-05-agg" is not present
Error from server (ServiceUnavailable): the server is currently unable to handle the request
NAME   SHORTNAMES   APIVERSION   NAMESPACED   KIND
```

The reason is `ServiceNotFound`. The raw path returns ServiceUnavailable. The
`api-resources` call prints its header and nothing else, and no error. An
empty answer from discovery does not show that a group is healthy.

Now the Service exists and has an address, but nothing answers there. The
lab adds a Service and a hand-written EndpointSlice. Its address is a name
that never resolves, which the manifest comment says. The FQDN address type is
deprecated, and the lab accepts the warning:

```bash
kubectl -n p08-05-agg apply -f - <<EOF
apiVersion: v1
kind: Service
metadata: {name: ghost-api}
spec:
  ports: [{port: 443, targetPort: 443}]
---
apiVersion: discovery.k8s.io/v1
kind: EndpointSlice
metadata:
  name: ghost-api-manual
  labels: {kubernetes.io/service-name: ghost-api}
addressType: FQDN
ports: [{port: 443}]
endpoints:
- addresses: ["ghost.invalid"] # .invalid never resolves, and kube-proxy routes no FQDN endpoint
  conditions: {ready: true}
EOF
```

<!-- gate: output -->
```
service/ghost-api created
Warning: spec.addressType: FQDN endpoints are deprecated
endpointslice.discovery.k8s.io/ghost-api-manual created
```

The reason changes to `FailedDiscoveryCheck`. The message tail is not the same
from run to run. In the recorded runs it ends in connection refused or in a
cancelled request. The reason is the same in both. The command masks the
Service's address as `<ip>`:

```bash
kubectl get apiservice v1alpha1.ghost.example.com -o json | jq -r '.status.conditions[] | "\(.type) \(.status) \(.reason): \(.message | gsub("[0-9]+\\.[0-9]+\\.[0-9]+\\.[0-9]+"; "<ip>"))"' | cut -c1-230
```

<!-- gate: output -->
```
Available False FailedDiscoveryCheck: failing or missing response from https://<ip>:443/apis/ghost.example.com/v1alpha1: Get "https://<ip>:443/apis/ghost.example.com/v1alpha1": dial tcp <ip>:443: connect: connection refused
```

Now the namespace. The lab creates one ConfigMap and deletes the namespace
without waiting. The ConfigMap has no finalizer, so content deletion removes
it. The namespace still does not finish, because discovery of the
`ghost.example.com` group fails. This is a deliberate action:

```bash
kubectl -n p08-05-victim create configmap plain
kubectl delete namespace p08-05-victim --wait=false
```

<!-- gate: output -->
```
configmap/plain created
namespace "p08-05-victim" deleted
```

```bash
kubectl get namespace p08-05-victim -o json | jq -r '.status.phase, (.status.conditions[] | select(.status == "True") | "\(.type) \(.reason): \(.message)")' | cut -c1-230
```

<!-- gate: output -->
```
Terminating
NamespaceDeletionDiscoveryFailure DiscoveryFailed: Discovery failed for some groups, 1 failing: unable to retrieve the complete list of server APIs: ghost.example.com/v1alpha1: stale GroupVersion discovery: ghost.example.com/v1alp
```

Only one condition is True: `NamespaceDeletionDiscoveryFailure`, with reason
`DiscoveryFailed`. The `cut` shortens the message at 230 characters. Rung 2 of
the ladder from step 11 comes back empty. The ConfigMap has already gone, so
the namespace is held by a discovery failure and not by its content:

```bash
kubectl api-resources --verbs=list --namespaced -o name 2>/dev/null | xargs -n1 kubectl get --show-kind --ignore-not-found -o name -n p08-05-victim
```

<!-- gate: output -->
```
Warning: v1 Endpoints is deprecated in v1.33+; use discovery.k8s.io/v1 EndpointSlice
```

The controller manager's garbage collector logs the failure, and on a partial
failure it keeps its informers for the groups that failed. The `sed` strips the
log prefix:

```bash
kubectl -n kube-system logs -l component=kube-controller-manager --tail=-1 | grep -m1 'failed to discover some groups' | sed -E 's/^[IWE][0-9]{4} [0-9:.]+ +[0-9]+ //'
```

<!-- gate: output -->
```
garbagecollector.go:803] "failed to discover some groups" groups="map[\"ghost.example.com/v1alpha1\":\"stale GroupVersion discovery: ghost.example.com/v1alpha1\"]"
```

An unavailable APIService does not stop the garbage collector, which is a
different outcome from the namespace stall. In `GetDeletableResources` the
collector logs the failed group and keeps the groups that answered. In `Sync`
it keeps the informers it already had for the failed groups and carries on
with the rest ([garbagecollector.go][gc-src], v1.37.0). What it cannot do is
start a monitor for a resource it has not seen in the failed group. The
namespace controller treats the same failure the other way: it returns the
discovery error and does not finalize the namespace until discovery succeeds.
The lab checks the collector while the APIService is still unavailable and the
namespace is still Terminating. It creates an owner and a child in `gc`,
deletes the owner in the background, waits for the child to go, and prints the
APIService again:

```bash
kubectl -n p08-05-gc create configmap gcprobe
uid=$(kubectl -n p08-05-gc get configmap gcprobe -o jsonpath='{.metadata.uid}')
kubectl -n p08-05-gc apply -f - <<EOF
apiVersion: v1
kind: ConfigMap
metadata:
  name: gcprobe-child
  ownerReferences:
  - {apiVersion: v1, kind: ConfigMap, name: gcprobe, uid: $uid}
EOF
kubectl -n p08-05-gc delete configmap gcprobe
kubectl -n p08-05-gc wait --for=delete configmap/gcprobe-child --timeout=60s
kubectl -n p08-05-gc get configmap gcprobe-child
kubectl get apiservice v1alpha1.ghost.example.com
```

<!-- gate: output -->
```
configmap/gcprobe created
configmap/gcprobe-child created
configmap "gcprobe" deleted from p08-05-gc namespace
Error from server (NotFound): configmaps "gcprobe-child" not found
NAME                         SERVICE                AVAILABLE                      AGE
v1alpha1.ghost.example.com   p08-05-agg/ghost-api   False (FailedDiscoveryCheck)   11s
```

The `wait` prints nothing, because the child was already gone when it ran, and
the `get` confirms it. The child is gone and the APIService is still
`FailedDiscoveryCheck`. A dependent in a group that answered, here a
ConfigMap, is deleted while the namespace delete stalls. The lab did not run
an owner or a dependent whose type is in the failed group. That case is listed
under Cited, not run.

Fix the registration, not the namespace. Delete the APIService if nothing
should serve the group. If the group should be served, repair its Service
until the probe passes. The lab deletes it:

```bash
kubectl delete apiservice v1alpha1.ghost.example.com
kubectl wait --for=delete namespace/p08-05-victim --timeout=180s
```

<!-- gate: output -->
```
apiservice.apiregistration.k8s.io "v1alpha1.ghost.example.com" deleted
namespace/p08-05-victim condition met
```

The transcript records the namespace gone 1 second after the APIService was
deleted. A discovery failure is an ordinary error, so the controller requeues
it with rate-limited backoff, and it retries as soon as discovery works. Do
not promise a time ([namespace_controller.go][nsctl-src] at v1.37.0). A
metrics-server APIService moving from `MissingEndpoints` to `Available` is
covered in [06.04][ch0604].

The footprint of the recorded run was small. The lab runs no workload and
pulls no image, so it reads and changes API objects only. The command's
`ctx` is the lab's variable for the kubectl context name, so
`${ctx#kind-}-control-plane` is the kind node container:

```bash
docker stats --no-stream --format '{{.Name}} {{.MemUsage}} cpu {{.CPUPerc}}' "${ctx#kind-}-control-plane"
cat /proc/pressure/memory 2>/dev/null || echo 'no /proc/pressure/memory on this host'
```

<!-- gate: output -->
```
bookstore-control-plane 557.9MiB / 15.61GiB cpu 7.25%
```

<!-- gate: output -->
```
some avg10=0.00 avg60=0.00 avg300=0.00 total=10
full avg10=0.00 avg60=0.00 avg300=0.00 total=7
```

The node container used 557.9MiB of 15.61GiB on a 16 GiB runner, and the
memory pressure totals were 10 and 7. The last step deletes the two namespaces
that remain and counts what is left behind, which is the lab's namespaces and
its APIService. `p08-05-gc` goes at once because step 10 released every hold.
If you skipped a `release`, this command waits on that child's finalizer until
the timeout, and the leftover count is not 0:

```bash
kubectl delete namespace p08-05-gc p08-05-agg --wait=true --timeout=180s
kubectl get namespace -o name | grep p08-05- ; kubectl get apiservice -o name | grep ghost
echo "leftovers: $(( $(kubectl get namespace -o name | grep -c p08-05-) + $(kubectl get apiservice -o name | grep -c ghost) ))"
```

<!-- gate: output -->
```
namespace "p08-05-gc" deleted
namespace "p08-05-agg" deleted
leftovers: 0
```

### Cited, not run

The lab did not run the items below. Each one names the source the chapter
relies on instead.

- **Cross-namespace owner references and the `OwnerRefInvalidNamespace`
  event.** Cited from the owners and dependents section of the [garbage
  collection page][gc-doc], which states the event for v1.20 and later.
- **The raw `DELETE` with `propagationPolicy` through `kubectl proxy` and
  `curl`.** The lab ran `kubectl -v=8`, which shows the same body,
  `{"propagationPolicy":"Foreground"}`. The documented raw call is on the
  [cascading deletion task page][cascade-doc].
- **Deployment, ReplicaSet and Pod orphan runs.** 01.04 describes the
  Deployment case and 01.05 exercises the StatefulSet orphan case.
  The task page above describes them.
- **An extension API server behind an APIService, and CRD versus aggregated
  API.** The lab built none, so every APIService here points at a Service
  with nothing behind it. See the [API aggregation page][agg-doc].
- **The APIService reasons `EndpointsNotFound`, `MissingEndpoints`,
  `ServicePortError` and the Unknown reasons.** Only `ServiceNotFound` and
  `FailedDiscoveryCheck` were recorded. The others come from
  [remote_available_controller.go][agg-src] at v1.37.0.
- **Who may call the `namespaces/finalize` subresource.** The lab used the
  kind cluster's own admin credentials, and this chapter makes no claim about
  which roles can call it. The [RBAC reference][rbac-doc] is where to check.
- **Metric names.** `aggregator_unavailable_apiservice` and
  `aggregator_unavailable_apiservice_total` (both ALPHA) come from
  [metrics.go][agg-metrics-src] at v1.37.0. `kube_namespace_status_phase` and
  `kube_namespace_status_condition` come from the kube-state-metrics
  [namespace metrics][ksm-doc] page. The lab scraped none of them, so their
  labels and stability levels are the sources' word.
- **The `OwnerReferencesPermissionEnforcement` admission plugin and the 422 on
  `blockOwnerDeletion`.** The lab ran as admin on a cluster that does not
  enable the plugin. The default-on list is in [plugins.go][plugins-src], and
  the [admission controllers reference][adm-doc] describes the check.
- **Whether the garbage collector deletes a dependent that lives in the failed
  group.** The lab deleted a ConfigMap dependent while the APIService was
  unavailable. A dependent whose own type is in the failed group needs a
  monitor the collector may never have started, and no run here covers it. See
  `Sync` in [garbagecollector.go][gc-src].
- **`NamespaceDeletionContentFailure` set to True.** The lab never made a
  delete fail. A validating webhook that denies `DELETE` is the example, and
  the controller's handling is in [namespaced_resources_deleter.go][ns-src].
- **A custom resource stuck after its operator or CRD was uninstalled.** The
  lab's finalizer had no controller from the start, and no CRD was involved.
  The CRD side is in [crd_finalizer.go][crd-src].

[gc-doc]: https://kubernetes.io/docs/concepts/architecture/garbage-collection/
[cascade-doc]: https://kubernetes.io/docs/tasks/administer-cluster/use-cascading-deletion/
[agg-doc]: https://kubernetes.io/docs/concepts/extend-kubernetes/api-extension/apiserver-aggregation/
[agg-src]: https://github.com/kubernetes/kubernetes/blob/v1.37.0/staging/src/k8s.io/kube-aggregator/pkg/controllers/status/remote/remote_available_controller.go
[rbac-doc]: https://kubernetes.io/docs/reference/access-authn-authz/rbac/
[adm-doc]: https://kubernetes.io/docs/reference/access-authn-authz/admission-controllers/
[plugins-src]: https://github.com/kubernetes/kubernetes/blob/v1.37.0/pkg/kubeapiserver/options/plugins.go
[gc-src]: https://github.com/kubernetes/kubernetes/blob/v1.37.0/pkg/controller/garbagecollector/garbagecollector.go
[ns-src]: https://github.com/kubernetes/kubernetes/blob/v1.37.0/pkg/controller/namespace/deletion/namespaced_resources_deleter.go
[crd-src]: https://github.com/kubernetes/kubernetes/blob/v1.37.0/staging/src/k8s.io/apiextensions-apiserver/pkg/controller/finalizer/crd_finalizer.go
[agg-metrics-src]: https://github.com/kubernetes/kubernetes/blob/v1.37.0/staging/src/k8s.io/kube-aggregator/pkg/controllers/status/metrics/metrics.go
[ksm-doc]: https://github.com/kubernetes/kube-state-metrics/blob/v2.21.0/docs/metrics/cluster/namespace-metrics.md
[nsctl-src]: https://github.com/kubernetes/kubernetes/blob/v1.37.0/pkg/controller/namespace/namespace_controller.go
[ch1102]: ../11-advanced-production-patterns/02-operator-development.md
[ch1302]: ../13-grand-capstone-bookstore-platform/02-tenancy-and-crossplane-onboarding.md
[ch0604]: ../06-production-readiness/04-autoscaling.md

## How it works under the hood

- **A CRD is a real API type, served by the apiserver.** Applying a
  `CustomResourceDefinition` makes the apiserver dynamically serve a new
  REST path; requests are **validated against the CRD's OpenAPI v3 schema**
  (the same structural-schema machinery that validates built-ins), persisted in
  **etcd** like any object, **version-converted** on read (a `v1beta1`→`v1`
  conversion webhook, mirroring the built-in API lifecycle of
  [ch.01](01-cluster-lifecycle.md)), and subject to **RBAC** and **admission**.
  A `status` **subresource** splits writes so a controller updating `.status`
  doesn't fight a user editing `.spec`. The CR is inert data until a controller
  acts on it: which is precisely *why* every CRD object in this guide
  dry-runs as `no matches for kind` until its operator is installed: without
  the CRD the *type does not exist*; with the CRD but no controller the object
  exists but *nothing makes it true*.
- **A controller is `for { reconcile() }`.** It establishes a **watch** on its
  kind, maintained by an **informer**: a `SharedIndexInformer` does one watch,
  keeps a local **cache (store/indexer)**, and on every add/update/delete
  enqueues the object's **key** (`namespace/name`) onto a **rate-limited,
  de-duplicating work-queue**. Workers pop a key and call **`Reconcile(key)`**,
  which reads *current* desired+observed state and drives the world toward
  desired: then writes `.status`. It is **level-triggered** (it always
  reconciles to the *latest* desired state from the cache, so a missed/duplicate
  event is harmless: contrast edge-triggered, which would lose a missed edit)
  and **idempotent** (an already-correct object reconciles to a no-op). This is
  the **identical machinery** as the built-in Deployment→ReplicaSet→Pod
  controllers: the operator pattern is "this loop, for *your* CRD" and is the
  [Part 00 declarative model](../00-foundations/06-declarative-api-model.md)
  made programmable.
- **An operator encodes a human runbook as that loop.** CloudNativePG's
  `Reconcile` for a `Cluster` *is* a DBA: ensure N instances exist, configure
  streaming replication, **on primary loss promote the healthiest replica and
  repoint the `-rw` Service**, archive WAL continuously for **PITR**, and
  perform **rolling minor upgrades** (drain a replica, upgrade, rejoin,
  finally switch the primary per `primaryUpdateStrategy`). A StatefulSet's
  controller reconciles *only* "N pods with stable identity + PVCs" and
  **stops**: every DBA action above is *your* manual runbook. The operator is
  that runbook, level-triggered and always-on. It also sets the instance pods'
  `securityContext` itself, which is operational correctness encoded, not
  hand-maintained. The admission chain still judges the result.
- **Capability Levels are a maturity claim, not a label.** L1 install only →
  L2 seamless upgrades → L3 full lifecycle (backup/restore/failover) → L4 deep
  insights (metrics/alerts) → L5 autopilot (auto-tune/auto-remediate). Check
  an operator's own documentation for the levels it claims, then test the ones
  you depend on. This chapter tests failover, not PITR. "Use a *mature*
  operator" ([Part 03
  ch.05](../03-config-and-storage/05-stateful-data-patterns.md)) means pick a
  high level, because a low-level operator hands the hard parts (failover)
  back to you while still adding a controller to operate.
- **OLM & OperatorHub.** Hand-installing operators (CRDs + RBAC + the
  controller Deployment, here via Helm) is fine at small scale. **Operator
  Lifecycle Manager** manages *operators themselves*: discovery
  (**OperatorHub**), versioned channels, dependency resolution, and **operator
  upgrades**: the "operator for your operators". Relevant at fleet scale; the
  Helm install is the right depth for one cluster.
- **Why CNPG is *additive*, not a replacement (the on-disk discipline).**
  `cnpg-cluster.yaml` is a **new file**; `20-postgres-statefulset.yaml` is
  **kept unchanged**: the *exact* relationship `51-gateway.yaml` has to
  `50-ingress.yaml` ([Part 02 ch.05](../02-networking/05-gateway-api.md)): two
  ways to provide the same capability, the modern one shipped alongside the
  teaching one, neither deleting the other. They are mutually exclusive *at
  runtime* (don't run both as the Bookstore's Postgres) but purely additive *on
  disk*. The credentials are an **additive** basic-auth Secret created at run
  time (CNPG's `initdb.secret` expects a `kubernetes.io/basic-auth` Secret), so
  the canonical `db-credentials` is not mutated. The `DB_DSN` rewire
  (`postgres` → `bookstore-db-rw`) is an **operational/overlay** change shown
  reversibly, so the canonical app on disk is byte-for-byte unchanged.

- **A delete is several controllers' work, not one call.** The API server sets
  `deletionTimestamp`, returns 202 Accepted while finalizers remain, and adds
  the `foregroundDeletion` finalizer for a foreground delete or the orphan
  finalizer for an orphan. The garbage collector deletes the dependents, and
  it removes the owner once the blocking dependents are gone. A namespace
  delete is the namespace controller's loop. It discovers the API groups,
  deletes the content it can list, and finalizes the namespace only when
  discovery succeeds and nothing with a finalizer is left. The aggregation
  layer sets the `Available` condition on each APIService from a check of its
  Service. Each controller owns one part, so a stalled delete points at one of
  them (steps 10 to 12).

## Production notes

> **In production: prefer managed > mature operator > DIY StatefulSet for
> stateful data.** The Bookstore's `20-postgres-statefulset.yaml` is correct
> for *learning the primitives* and a SPOF with no failover/PITR/managed
> upgrades for *production* ([Part 01
> ch.05](../01-core-workloads/05-statefulsets.md), [Part 03
> ch.05](../03-config-and-storage/05-stateful-data-patterns.md)). Reach for a
> **managed DB** (RDS/Cloud SQL/Azure DB: the provider's operator + SLA) when
> you can; if you must run in-cluster, a **mature, high-capability operator**
> (CloudNativePG/Zalando/Crunchy; Strimzi for Kafka): never a *bigger*
> StatefulSet. The decision (Diagram B) constrains your cluster and DR for
> years; make it deliberately.

> **In production: the DB_DSN rewire is a GitOps change, and it's a real
> migration, not a flag flip.** Repointing `DB_DSN` from `postgres` to
> `bookstore-db-rw` is a **Kustomize overlay/Helm-value change reviewed and
> rolled out via Argo CD** ([Part 07
> ch.04](../07-delivery/04-gitops-argocd.md)), *not* a hand `kubectl set env`
> (that is drift GitOps self-heals away). And moving the *data* from the old
> StatefulSet to the CNPG cluster is a genuine **data migration** (logical
> dump/restore or `pg_basebackup`/replication cutover, with a backup and a
> tested rollback: [ch.02](02-backup-and-dr.md)), planned with an RPO/RTO and
> a maintenance window: not just changing a hostname.

> **In production: the operator's RBAC is a standing decision.** The
> cluster-wide default is the right trade for a shared platform that wants one
> operator for every namespace, and the wrong one for a cluster where teams
> should not share a controller's Secret read. Choose it on purpose: render the
> namespaced option, add the Role and RoleBinding each managed namespace needs,
> set `WATCH_NAMESPACE` to those namespaces, and record which option you picked
> and why, in the same review as the chart version.

> **In production: backup and PITR are a separate decision.** WAL archiving and
> point-in-time recovery need a backup method and an object store with its own
> credentials. The upstream docs recommend the Barman Cloud Plugin. The native
> `barmanObjectStore` integration is deprecated from 1.26. Read the
> [backup documentation](https://github.com/cloudnative-pg/cloudnative-pg/blob/v1.30.1/docs/src/backup.md)
> and the recovery steps, and restore-test them before you rely on PITR.
> [Chapter 08.07](07-database-recovery-with-cloudnativepg.md) runs the backup,
> the WAL archive and the PITR steps.

> **In production: removing a finalizer is a decision about cleanup.** A
> finalizer is a promise that a controller cleans something up before the
> object goes. Before you clear one, find the controller that owns it, read
> what that cleanup did, and check that the same work happened some other way.
> The upstream finalizer page advises against clearing finalizers by hand to
> unstick a delete, except when their purpose is understood and met another
> way. Alert on a namespace that stays Terminating and on an APIService that
> is unavailable, so a stalled delete shows up before anyone reaches for
> `finalize`. The kube-apiserver at v1.37.0 exposes
> `aggregator_unavailable_apiservice`, a gauge labelled `name`, and
> `aggregator_unavailable_apiservice_total`, a counter labelled `name` and
> `reason`. Both are ALPHA, so their names can change without notice
> ([metrics.go][agg-metrics-src]). kube-state-metrics has
> `kube_namespace_status_phase` with `phase="Terminating"` and
> `kube_namespace_status_condition`, labelled `namespace`, `condition` and
> `status`. Its documentation at v2.21.0 marks the first STABLE and the second
> EXPERIMENTAL, and lists three condition values: discovery, content and
> group-version parsing failures, not the remaining-finalizers condition
> ([namespace metrics][ksm-doc]). The lab scraped none of these. Never set
> `insecureSkipTLSVerify` outside a lab, because a real APIService carries a
> `caBundle`.

> **In production: build a CRD/operator only when buying genuinely doesn't
> fit.** The pattern (CRD + controller-runtime reconcile loop) is also how
> *you* encode *your* org's operational knowledge (a "TenantEnvironment" CRD,
> a certificate workflow). But **build-vs-buy strongly favours buy**: a mature
> operator is years of encoded failure-handling. Build when no operator covers
> your domain: and then treat your controller as production software (leader
> election for HA, bounded reconcile, tested idempotency, RBAC
> least-privilege, the same rigor as any service).

## Quick Reference

```sh
# CRDs the cluster serves (each = a new API noun a controller makes true)
kubectl get crd
kubectl explain cluster.spec --api-version=postgresql.cnpg.io/v1   # CRD schema

# Read the RBAC an operator asks for, before you install it
helm template cnpg cnpg/cloudnative-pg --version 0.29.1 \
  --namespace cnpg-system --show-only templates/rbac.yaml > rbac.yaml

# Install an operator: pinned chart and image digest, restricted namespace
kubectl apply -f cnpg-namespace.yaml
helm repo add cnpg https://cloudnative-pg.github.io/charts && helm repo update cnpg
OP_TAG='1.30.1@sha256:923c267ec29636db3bee20f993d0ec4973fa22998e1adad37da79e4d32b5bc07'
OP_RES='--set resources.requests.cpu=100m --set resources.requests.memory=100Mi --set resources.limits.memory=200Mi'
helm install cnpg cnpg/cloudnative-pg --version 0.29.1 \
  --namespace cnpg-system --set image.tag="$OP_TAG" $OP_RES --wait

# Check CRD validation on the server (stores nothing)
kubectl apply --dry-run=server --server-side -f crds.yaml

# The Bookstore re-platform (ADDITIVE: 20-postgres-statefulset.yaml unchanged)
kubectl apply -f examples/bookstore/operators/cnpg-networkpolicy.yaml
kubectl apply -f examples/bookstore/operators/cnpg-cluster.yaml
kubectl get cluster bookstore-db -n bookstore
kubectl get svc -n bookstore -l cnpg.io/cluster=bookstore-db

# DB_DSN rewire to the operator primary (reversible; no canonical edit)
kubectl set env deploy/catalog deploy/orders -n bookstore \
  --from=secret/bookstore-db-dsn --keys=DB_DSN
kubectl rollout undo deploy/catalog -n bookstore     # REVERT
kubectl rollout undo deploy/orders -n bookstore

# Delete an owner, and choose what happens to its children
kubectl delete configmap NAME --cascade=foreground   # or --cascade=orphan
# Stuck namespace, rung 1: each True condition with its reason
kubectl get namespace NAME -o json | jq -r '.status.phase, (.status.conditions[] | select(.status == "True") | "\(.type) \(.reason): \(.message)")'
# Rung 2: what remains in the namespace
kubectl api-resources --verbs=list --namespaced -o name | xargs -n1 kubectl get --show-kind --ignore-not-found -o name -n NAME
# An APIService that is not Available can stall a namespace delete
kubectl get apiservice
# Rung 4: clear one finalizer on one object, only after rungs 1 to 3 (step 11)
kubectl -n NAMESPACE patch configmap NAME --type=merge -p '{"metadata":{"finalizers":null}}'
```

Checklist:

- [ ] Understand CRD (= a new apiserver-served type, OpenAPI-validated, in
      etcd) + controller (= level-triggered, idempotent reconcile loop) =
      Operator (= that loop encoding an operational runbook)
- [ ] **Build vs buy:** stateless/managed → StatefulSet/managed-DB; hard
      stateful in-cluster → a **mature (high-capability) operator**, not a
      bigger StatefulSet
- [ ] Read the operator's ClusterRole before install: Secret, Pod, exec and
      binding rights, and whether the namespaced option fits
- [ ] The CRD schema is input validation: check its enums and its boolean
      security fields, and remember that admission, not the schema, judges
      intent
- [ ] The operator and the Postgres image are pinned by version and digest;
      Pods run in a `restricted` namespace
- [ ] The operator runs in its **own namespace**, chart **pinned**, operator
      upgrade ≠ DB upgrade, both tested
- [ ] CNPG is **additive** (`cnpg-cluster.yaml` new;
      `20-postgres-statefulset.yaml` unchanged on disk); the password is
      generated at run time, not committed
- [ ] `DB_DSN` rewire (`postgres` → `bookstore-db-rw`) is a **GitOps overlay
      change** in production, shown **reversibly** here; data move is a planned
      **migration** (backup + tested rollback: [ch.02](02-backup-and-dr.md))
- [ ] A stuck namespace: read its conditions, list what remains, find the
      finalizer's controller, fix the cause, and clear a finalizer on one
      object only after that. `finalize` leaves the objects in storage

## Test your understanding

> Try each before opening the answer drawer. The act of trying is the exercise; the answer is the check.

1. **In one sentence each, define CRD, Controller, and Operator, and explain how they compose.**
    <details><summary>Show answer</summary>

    **CRD** = a `CustomResourceDefinition` registered with the apiserver: teaches the API a new noun (e.g., `kind: Cluster`) with OpenAPI v3 validation, served like a built-in. **Controller** = a reconcile loop (observe → diff → act, level-triggered + idempotent) watching some object kind and making the world match `.spec`. **Operator** = a CRD + controller pair encoding an expert's operational knowledge for a stateful thing (Postgres failover, certificate renewal, backup orchestration). Operator = CRD + Controller + Domain Expertise. See §Mental model.

    </details>

2. **Why does the chapter say a controller is "level-triggered, not edge-triggered", and why does that matter?**
    <details><summary>Show answer</summary>

    Level-triggered = the controller reconciles to the **current** state of `.spec`, regardless of how many edits happened or in what order; if it misses an event it self-corrects on the next poll. Edge-triggered = it reacts to *each delta* in sequence; one missed event leaves it desynced forever. Kubernetes is level-triggered because controllers crash, get rate-limited, or lag: and the cluster must still converge. This is why `kubectl apply` is idempotent and why "reconcile every 30s" is correct (boring is good): the controller catches up on its own. The whole declarative model rests on this property.

    </details>

3. **A team wants to "just write our own Postgres controller" because they have specific HA needs. What's the build-vs-buy framework, and what do you tell them?**
    <details><summary>Show answer</summary>

    The Operator Capability Levels (1=install, 2=upgrade, 3=lifecycle, 4=insights, 5=autopilot) give you a target. **Buy** (CloudNativePG, Zalando Postgres Operator, Stackgres) when a mature L4-L5 operator covers your domain: you get years of failure-handling for free. **Build** only when no operator covers your *unique* requirements (a domain-specific CRD like "TenantEnvironment", an internal-only workflow). And then treat your controller as production software (leader election for HA, bounded reconcile, tested idempotency, RBAC). The reality is that 99% of Postgres needs are met by CNPG; build is almost always wrong for general-purpose stateful systems.

    </details>

4. **Hands-on extension: see the additive swap. With the Bookstore deployed, apply `cnpg-cluster.yaml` (CNPG installed). Now run `kubectl get pods -n bookstore -l cnpg.io/cluster=bookstore-db` and `kubectl get svc -n bookstore -l cnpg.io/cluster=bookstore-db`. What does the operator create that you didn't write?**
    <details><summary>What you should see</summary>

    3 pods (`bookstore-db-1`, `-2`, `-3`): one primary, two replicas with streaming replication. Three Services: `bookstore-db-rw` (writes go to primary), `bookstore-db-ro` (reads load-balanced across replicas), `bookstore-db-r` (any healthy instance). The operator handled: HA topology, replica seeding, failover logic, role tracking, Service selectors. You wrote about 25 lines of YAML; CNPG handled hundreds of lines of operational logic that a hand-rolled StatefulSet would have to encode. That's the value proposition of buying an operator over building a StatefulSet.

    </details>

5. **A teammate sees `apiVersion: postgresql.cnpg.io/v1` in a YAML file and asks "is this a real Kubernetes type?" What's the precise answer, and why does it print `no matches for kind` until CNPG is installed?**
    <details><summary>Show answer</summary>

    It's a **real Kubernetes type** in every sense: the apiserver serves it, RBAC applies to it, kubectl handles it, etcd stores it: **once the CNPG CRD is registered**. CRDs add API types **dynamically**; before the CNPG operator is installed, that `Cluster` kind literally doesn't exist in the apiserver, so `kubectl apply` returns `no matches for kind: "Cluster"`. After the CRD is registered (via the operator's Helm install), it's indistinguishable from a built-in type. This is why every CRD-backed object in the guide carries an explicit "needs the operator installed" note: the cluster's API surface is *programmable*.

    </details>

6. **A Cluster manifest sets `spec.securityContext.privileged: true`, and the CRD schema accepts it. What refuses the Pod the operator would then create, and where does that check run?**
    <details><summary>Show answer</summary>

    The namespace's Pod Security admission (the `restricted` level), at the API server, when the operator submits the Pod. The CRD schema only checks that `privileged` is a boolean, so it cannot judge intent. [Chapter 08.04](04-multi-tenancy-and-namespaces.md) runs that check on a Pod with that setting and prints the refusal, which lists every rule the Pod breaks.

    </details>

7. **A namespace is Terminating, and `kubectl get all` prints nothing. What do
   you read first, and which two causes do the conditions separate?**
    <details><summary>Show answer</summary>

    Read the namespace's `status.conditions` first, with the filter in step 11.
    `kubectl get all` lists a fixed set of types, so an empty answer proves
    little. Step 11 lists every namespaced type instead. The conditions separate
    two causes. `NamespaceFinalizersRemaining` names a finalizer on an object
    that still exists: find that object and its controller. A True
    `NamespaceDeletionDiscoveryFailure` names an API group that cannot be
    discovered: look at the APIService behind it, as in step 12. In the
    transcript's 12j the leftover list is empty and only the discovery
    condition is True, so the list alone would send you the wrong way.

    </details>

8. **Why is `finalize` not a fix, and what does the next owner of the name
   see?**
    <details><summary>Show answer</summary>

    `finalize` clears `spec.finalizers` on the namespace and removes the
    namespace object. It runs none of the cleanup that the finalizers stood for,
    and it leaves in storage whatever the namespace controller had not yet
    removed. In the transcript's 12l that was the ConfigMap, which kept its
    `example.com/lab-cleanup` finalizer. A namespace
    with the same name, created later, showed the ConfigMap again with that
    finalizer. The next owner of the name sees objects it did not create, and
    they stay until something clears their finalizer. Use the ladder in step 11
    instead.

    </details>

## Further reading

- Ibryam & Huß, _Kubernetes Patterns_ 2e: *Controller* (ch.27) and
  *Operator* (ch.28): the primary reference for the reconcile loop
  (level-triggered, idempotent) and for CRD + controller = operational
  knowledge as software: the conceptual backbone of this chapter.
- Rosso et al., _Production Kubernetes_, ch.11: Building Platform Services
  (operators as the building blocks of an internal platform; the build-vs-buy
  and operate-the-operator framing around the pattern mechanics).
- Official: CustomResourceDefinitions
  <https://kubernetes.io/docs/concepts/extend-kubernetes/api-extension/custom-resources/>
  and the operator pattern
  <https://kubernetes.io/docs/concepts/extend-kubernetes/operator/>, plus the
  CloudNativePG documentation <https://cloudnative-pg.io/documentation/> (the
  operator that re-platforms the Bookstore Postgres).
- CloudNativePG security model (the operator's own page on what it sets, and
  what admission must enforce):
  <https://github.com/cloudnative-pg/cloudnative-pg/blob/main/docs/src/security.md>.
- Kubernetes RBAC restrictions on role creation (the escalation rule in step
  1): <https://kubernetes.io/docs/reference/access-authn-authz/rbac/#restrictions-on-role-creation-or-update>.
- Kubernetes garbage collection, with the cascade modes:
  <https://kubernetes.io/docs/concepts/architecture/garbage-collection/>.
- Finalizers, and the warning on clearing them by hand:
  <https://kubernetes.io/docs/concepts/overview/working-with-objects/finalizers/>.
- Use cascading deletion, with the kubectl and raw API forms:
  <https://kubernetes.io/docs/tasks/administer-cluster/use-cascading-deletion/>.
- API aggregation, for APIService and the proxied path:
  <https://kubernetes.io/docs/concepts/extend-kubernetes/api-extension/apiserver-aggregation/>.
- The kube-aggregator availability controller at v1.37.0, the source of the
  Available reasons:
  <https://github.com/kubernetes/kubernetes/blob/v1.37.0/staging/src/k8s.io/kube-aggregator/pkg/controllers/status/remote/remote_available_controller.go>.
