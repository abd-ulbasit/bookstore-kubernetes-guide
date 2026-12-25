# 06: The declarative API model

> The principle the entire system runs on: objects with `spec` (desired) and
> `status` (observed), reconciled forever; how `apply` merges intent; and
> labels/selectors as the glue: applied by writing the first Bookstore
> manifest.

**Estimated time:** ~15 min read · ~45 min hands-on

**Prerequisites:** [Part 00 ch.03](03-architecture-overview.md): the components that reconcile · [Part 00 ch.04](04-control-plane-deep-dive.md): how reconciliation actually runs

**You'll know after this:**

- distinguish `spec` (desired) from `status` (observed)
- explain what `kubectl apply` does and how server-side apply merges fields
- use labels and selectors as the universal glue between objects
- write a minimal valid Kubernetes manifest by hand
- predict what a controller will do when you change a `spec`
- say why `--dry-run=server` catches what `--dry-run=client` misses
- read a `managedFields` entry
- resolve a field conflict three ways
- say which lists merge by key

<!-- tags: foundations, declarative, spec-status, apply, labels-selectors -->

**Lab:** tier A, a kind cluster you own. The server-side apply steps run
[`00-06-ssa.sh`](../examples/security-lab/labs/00-06-ssa.sh) and the
recording is in
[`evidence/00-06.txt`](../examples/security-lab/evidence/00-06.txt). See
[Server-side apply, run](#server-side-apply-run).

## Why this exists

You now know the components ([ch.03](03-architecture-overview.md)) and their
internals ([ch.04](04-control-plane-deep-dive.md),
[ch.05](05-node-components.md)). This chapter is the **conceptual keystone**:
*every* later chapter is "here is another object, its `spec`, and the controller
that reconciles it". If the declarative model is solid, the other 40+ chapters
are variations on a theme. If it's fuzzy, you'll keep asking the wrong question
("what command makes it do X?") instead of the right one ("what desired state
do I declare, and what reconciles it?"). It's also the foundation of GitOps
([Part 07](../07-delivery/04-gitops-argocd.md)): if the cluster is "whatever's
in Git, continuously enforced", you must first understand *why* declaring state
even works.

## Mental model

You don't *operate* Kubernetes; you **describe what should be true and let it
keep it true.** Each thing in the cluster is an **object** with two halves:

- **`spec`**: *desired* state, written by you (or a controller). "What I want."
- **`status`**: *observed* state, written by the controller/kubelet that owns
  it. "What is actually true."

A controller's entire job is a loop: read `spec`, observe reality, compute the
difference, act to shrink it, write `status`, repeat, **forever**. You changed
a number in a file; the system continuously bends reality to match. That's it.
Pods, Deployments, Services, Secrets, your own CRDs: all the same shape.

## Threats and controls

Declaring state moves the risk to whoever can write the spec. Four threats
follow from that:

| Threat | Control taught here | Goes deeper |
|---|---|---|
| A spec nobody reviewed reaches the cluster as easily as one somebody did. | Keep manifests in Git and apply the reviewed file. Admission checks the rules it is given, not whether a change is a good idea. | [05.01](../05-security/01-authn-authz-rbac.md) |
| A live edit drifts from the declared state, and the next apply of the file puts the file's values back without a warning. | Apply from files, and run [`kubectl diff`](https://kubernetes.io/docs/reference/kubectl/generated/kubectl_diff/) before each apply. It compares the live object with the result of the apply. Never `kubectl edit` an object that Git owns. | [07.04](../07-delivery/04-gitops-argocd.md) |
| A client-side dry run checks the file on your machine and does not run admission, so it can pass a spec the cluster refuses. | Run `--dry-run=server` in the namespace that enforces Pod Security. The hands-on shows both outcomes. | [05.02](../05-security/02-pod-security.md) |
| A forced apply (`--force-conflicts`) takes a field from the team that owns it, and the value changes with no review by that team. | Resolve a conflict on purpose. Force only for an applier that owns the field by design, such as a controller. Check with a server dry run first. The lab shows the force, and the dry run. | [Server-side apply, run](#server-side-apply-run) |

## The reconciliation principle (level-triggered)

```mermaid
flowchart LR
    spec["spec<br/>(desired state,<br/>you declare)"]
    obs["OBSERVE<br/>read current<br/>actual state"]
    diff["DIFF<br/>desired − actual<br/>= the gap"]
    act["ACT<br/>create / update /<br/>delete to converge"]
    status["status<br/>(observed state,<br/>controller writes)"]

    spec --> diff
    obs --> diff
    diff -->|gap ≠ 0| act
    act --> obs
    diff -->|gap = 0| status
    status -. periodic resync re-runs the loop anyway .-> obs
```

The defining property: Kubernetes controllers are **level-triggered**, not
edge-triggered.

- **Edge-triggered** = react to an *event* ("a Pod was deleted") and then
  forget. Miss the event (controller was down, network blip) → state is wrong
  forever.
- **Level-triggered** = repeatedly look at the *current level* ("I want 3, I
  see 2") and correct the gap, regardless of *how* it arose. Missed events
  don't matter; the next observation re-derives the truth. Periodic **resyncs**
  re-run the loop on the cached objects even when nothing changed. A resync
  sends no request: a dropped or expired watch is repaired by a relist ([ch.04,
  list and watch on the wire](04-control-plane-deep-dive.md#list-and-watch-on-the-wire)).

This single choice is *why* Kubernetes self-heals: "heal" is not a special path;
a crashed Pod simply makes `observed < desired`, and the next loop iteration
closes the gap exactly as it would for any other cause. It's also why declaring
state is safe: you assert the destination, not the route, so the system
recovers correctly from *any* deviation, not just the ones someone anticipated.
("Imperative vs. declarative" from [ch.01](01-why-kubernetes.md) is this,
mechanized.)

## Anatomy of an object: GVK, metadata, spec, status

Every Kubernetes object has the same top-level skeleton:

```
Object
├── apiVersion: <GROUP>/<VERSION>     ── e.g. apps/v1, v1 (core group = "")
├── kind:       <Kind>                ── e.g. Pod, Deployment, Service
│       (apiVersion + kind  ==  GVK: Group / Version / Kind — identifies the type)
├── metadata
│   ├── name            ── unique within (namespace, kind)
│   ├── namespace        ── tenancy/scope boundary (namespaced kinds only)
│   ├── labels           ── identifying key/values → SELECTED by other objects
│   ├── annotations      ── non-identifying metadata (tools, docs, config)
│   ├── uid              ── server-assigned unique id (survives name reuse)
│   ├── resourceVersion  ── changes on every write → optimistic concurrency
│   └── ownerReferences  ── parent object (drives cascading delete / GC)
├── spec                ── DESIRED state — you write this
└── status              ── OBSERVED state — the controller/kubelet writes this
```

- **GVK (Group/Version/Kind)** = `apiVersion` + `kind`. It names the *type* and
  routes the request to the controller and storage that own it. `Group`
  versions the API surface (`apps/v1`, `networking.k8s.io/v1`); the empty group
  is "core" (`apiVersion: v1` → Pod, Service, ConfigMap). The instance is then
  identified by `(group, kind, namespace, name)`.
- **`metadata`** carries identity and the cross-object glue. `labels` are how
  objects *find* each other (next section); `annotations` are free-form
  non-selecting data; `ownerReferences` make deletion cascade (delete a
  ReplicaSet → its Pods are garbage-collected).
- **`spec` vs `status`** is the universal divide and the contract of the whole
  system: humans/controllers write `spec`; the owning controller writes
  `status`. You will almost never write `status`.

`kubectl explain <KIND>[.spec.<FIELD>]` prints this schema for *any* kind,
straight from the API server; it is the authoritative, version-correct
reference and you should reach for it constantly.

## resourceVersion & optimistic concurrency

Many controllers (and you) may try to update the same object concurrently.
Kubernetes uses **optimistic concurrency**, not locks:

- Every object's `metadata.resourceVersion` reflects etcd's revision at its
  last write.
- An update must carry the `resourceVersion` it read. The API server commits
  it **only if** that version is still current (compare-and-swap). If someone
  else wrote in between, your write is rejected with a **`Conflict` (409)** and
  you must re-read and retry.

Effect: concurrent writers can't silently clobber each other; the loser simply
re-observes and re-reconciles (which, being level-triggered, is harmless and
expected). This is the low-level mechanism that makes many independent
controllers operating on shared state *correct*. You'll see it surface as the
occasional "the object has been modified; please apply your changes to the
latest version"; that's optimistic concurrency working, not a bug.

## `kubectl apply`: 3-way merge & server-side apply

There are three ways to change objects; the difference matters for production:

- **Imperative command** (`kubectl create`, `kubectl scale`, `kubectl edit`):
  a one-off action. Fine for learning/debugging; no record of *intent*, so it
  drifts. Used deliberately in [ch.07](07-local-cluster-setup.md) to *learn*.
- **`kubectl apply` (declarative)**: you keep the desired state in files and
  re-apply them. `apply` doesn't blindly overwrite: it computes a merge so it
  only changes the fields *you* manage, leaving fields owned by controllers
  (e.g. a Deployment's replica count managed by an HPA) untouched.
- **Server-Side Apply (SSA)**, the modern mechanism: each field has a
  recorded **manager** (`metadata.managedFields`). The API server merges based
  on field ownership and reports a **conflict** if two managers fight over the
  same field. This is what makes "Git is the source of truth, but a controller
  also edits this object" safe once the controller owns the field it edits (see
  [who owns spec.replicas](#who-owns-specreplicas)), and it's foundational to
  GitOps tooling.

Classic client-side `apply` does a **3-way merge** between (1) your new
manifest, (2) the live object, and (3) the *last-applied configuration* it
stored as an annotation, so it can tell "the user removed this field" (delete
it) from "a controller added this field" (keep it). Mental picture:

```
   last-applied (what you declared before)
            \
             >── 3-way merge ──► patch that adds/updates your fields,
            /                    removes fields you dropped,
   live object (cluster now)      and leaves controller-owned fields alone
            \
   your new manifest (what you declare now)
```

> **In production:** keep all manifests in Git and `apply` them (ideally via a
> GitOps controller, [Part 07](../07-delivery/04-gitops-argocd.md)). Avoid
> mixing ad-hoc imperative edits with `apply` on the same objects: that's how
> "works on the cluster but not in Git" drift starts. Prefer SSA semantics so
> field ownership is explicit.

[Server-side apply, run](#server-side-apply-run) reads `managedFields`,
resolves a conflict three ways, shows which lists merge by key, and follows
an HPA's ownership of `spec.replicas`.

## Server-side apply, run

The section above says that Server-Side Apply records an owner for every
field. This section runs it: it reads the record, makes two managers fight
over a field, and leaves an HPA with the replica count. The steps are in the
lab script and recording named in the header below, and every output block is
copied from the recording.

### Lab header

- **Tier:** A. Run it only against a kind cluster you own. The script stops
  unless the `kubectl` context starts with `kind-`.
- **What ran:** the script
  [`labs/00-06-ssa.sh`](../examples/security-lab/labs/00-06-ssa.sh), on a
  kind cluster of one node on Kubernetes v1.37.0 (kind v0.33.0, containerd
  2.3.4), with kubectl v1.37.2 and jq 1.8.1. The one image is busybox 1.37,
  pinned by digest. The HPA step needs no metrics-server.
- **Recording:**
  [`evidence/00-06.txt`](../examples/security-lab/evidence/00-06.txt), under
  "Steps 1 to 8". The lines above it record the hands-on further down, and
  they are an earlier recording. This section calls the new ones "step 1" to
  "step 8".
- **Where it ran:** on a GitHub Actions runner with 4 vCPU and about 16 GiB of
  memory ([the recorded run][run]), not on a small machine. The kind node used
  about 576 MiB of memory at step 8. The recording says nothing about the
  footprint of a smaller host, or about the etcd and image-cache settings that
  a small lab host would use (see "Cited, not run").
- **What did not work the first time:** the script ran four times before this
  recording. The first two runs failed to show what it set out to show. A YAML
  list held an unquoted `y`, a dry run used a value equal to the live one so it
  found no conflict, and the HPA step did not show who owned `spec.replicas`.
  The third run exited 0. A review then removed an unused helper from the
  script, renumbered a comment and made the file executable, and the script ran
  a fourth time. The admission gate then rejected two partial manifests that
  the chapter showed as files to apply. The script now prints
  `team-b-empty.yaml` with `cat`, the chapter shows both files as the recording
  printed them, and the script ran a fifth time. The recording is that fifth
  run, and it exited 0.
- **Size:** the script is 427 lines. Most of the length is the manifests it
  writes.
- **Files:** save them in an empty scratch directory. The script edits
  `web.yaml` between steps. The recording shows the commands and not the
  edits, so the text below says when to change the file. The manifests are
  also in the script.
- **Cleanup:** the script deletes the namespace `p00-06-ssa` and the CRD
  `widgets.lab.p00-06.example` at the end. Step 8 shows both gone.

Run the steps in order. Each one uses the objects the earlier steps left.

### Read managedFields

Every object carries `metadata.managedFields`. It records which manager wrote
which fields, and with which operation. `kubectl get` leaves it out. Ask for
it with `-o json` or `-o yaml`, and add `--show-managed-fields`.

Start with a Deployment made by plain client-side apply. The namespace is
labelled `restricted`, so the manifest carries the baseline from
[Part 01 ch.01](../01-core-workloads/01-pods.md#baseline): no privilege
escalation, a non-root user, a seccomp profile, every capability dropped, a
read-only root filesystem, and an `emptyDir` for `/tmp`.

```sh
kubectl create namespace p00-06-ssa
kubectl label namespace p00-06-ssa pod-security.kubernetes.io/enforce=restricted
kubectl create serviceaccount web-sa -n p00-06-ssa
```

<!-- gate: output -->
```text
namespace/p00-06-ssa created
```

<!-- gate: output -->
```text
namespace/p00-06-ssa labeled
```

<!-- gate: output -->
```text
serviceaccount/web-sa created
```

Save this as `web.yaml`. It is the file the recording applies:

```yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: web
  namespace: p00-06-ssa
  labels:
    app: web
spec:
  replicas: 1
  minReadySeconds: 5
  selector:
    matchLabels:
      app: web
  template:
    metadata:
      labels:
        app: web
    spec:
      serviceAccountName: web-sa
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65534
        runAsGroup: 65534
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: web
          image: busybox@sha256:a7dbc319b1438115a207e11930dc4bb3e643dcb3ec0bdd694bb36cd8fad289ec  # busybox:1.37
          command: ["sleep", "3600"]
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
              memory: 32Mi
          volumeMounts:
            - name: tmp
              mountPath: /tmp
      volumes:
        - name: tmp
          emptyDir: {}
```

```sh
kubectl apply -f web.yaml
kubectl rollout status deploy/web -n p00-06-ssa --timeout=120s
```

<!-- gate: output -->
```text
deployment.apps/web created
```

<!-- gate: output -->
```text
Waiting for deployment "web" rollout to finish: 0 of 1 updated replicas are available...
Waiting for deployment "web" rollout to finish: 0 of 1 updated replicas are available...
deployment "web" successfully rolled out
```

Two shell functions keep the output short for the rest of the section.
`owners` lists each manager with its operation. `owns` lists the fields that
match a pattern, with the manager that owns each one.

```sh
owners() { kubectl get "$1" -n p00-06-ssa -o json --show-managed-fields | jq -r '.metadata.managedFields[] | "\(.manager) \(.operation)\(if .subresource then " (" + .subresource + ")" else "" end)"' | sort; }
owns() { kubectl get "$1" -n p00-06-ssa -o json --show-managed-fields | jq -r --arg re "$2" '.metadata.managedFields[] | "\(.manager) \(.operation)\(if .subresource then " (" + .subresource + ")" else "" end)" as $who | (.fieldsV1 | [paths(. == {}) | select(last != ".") | map(sub("^f:"; "")) | join(".")] | .[] | select(test($re))) | "\($who) | \(.)"' | sort; }
```

Now read one entry, without its `fieldsV1` part. The object has two entries,
and this is the first.

```sh
kubectl get deploy web -n p00-06-ssa -o json --show-managed-fields | jq '.metadata.managedFields | length, (.[0] | del(.fieldsV1))'
```

<!-- gate: output -->
```text
2
{
  "apiVersion": "apps/v1",
  "fieldsType": "FieldsV1",
  "manager": "kubectl-client-side-apply",
  "operation": "Update",
  "time": "2026-12-12T07:36:25Z"
}
```

This is the entry that `kubectl apply` wrote. Its `operation` is `Update`,
because a client-side apply is a plain write. An entry's `operation` is
`Apply` only when the last change came from a server-side apply patch. The
`fieldsV1` part is the set of fields that manager owns. These are its keys
under `spec`, and the keys of its container list:

```sh
kubectl get deploy web -n p00-06-ssa -o json --show-managed-fields | jq -c '.metadata.managedFields[0].fieldsV1["f:spec"] | keys, (.["f:template"]["f:spec"]["f:containers"] | keys)'
```

<!-- gate: output -->
```text
["f:minReadySeconds","f:progressDeadlineSeconds","f:replicas","f:revisionHistoryLimit","f:selector","f:strategy","f:template"]
["k:{\"name\":\"web\"}"]
```

The keys use two prefixes. `f:` names a field, so `f:spec` is `spec`. `k:`
names one entry of a keyed list, so `k:{"name":"web"}` is the container whose
`name` is `web`. You will see `v:` as well, for one value in a list of plain
values, in the list types subsection.

```sh
owns deploy/web 'replicas|minReadySeconds|image$'
kubectl get deploy web -n p00-06-ssa -o json | jq -r '.metadata.annotations | keys[]'
```

<!-- gate: output -->
```text
kube-controller-manager Update (status) | status.replicas
kubectl-client-side-apply Update | spec.minReadySeconds
kubectl-client-side-apply Update | spec.replicas
kubectl-client-side-apply Update | spec.template.spec.containers.k:{"name":"web"}.image
```

<!-- gate: output -->
```text
deployment.kubernetes.io/revision
kubectl.kubernetes.io/last-applied-configuration
```

The `status` entry belongs to kube-controller-manager, and the rest belongs
to the client-side apply. The `last-applied-configuration` annotation is the
one that client-side apply writes. The next subsection shows what becomes of
it.

### From client-side apply to server-side apply

Switching an object to server-side apply moves its ownership without a
conflict. Apply the same file again, this time with `--server-side`.

```sh
kubectl apply --server-side -f web.yaml
owners deploy/web
owns deploy/web 'replicas|minReadySeconds'
kubectl get deploy web -n p00-06-ssa -o json | jq -r '.metadata.annotations | keys[]'
```

<!-- gate: output -->
```text
deployment.apps/web serverside-applied
```

<!-- gate: output -->
```text
kube-controller-manager Update (status)
kubectl Apply
kubectl-last-applied Apply
```

<!-- gate: output -->
```text
kube-controller-manager Update (status) | status.replicas
kubectl Apply | spec.minReadySeconds
kubectl Apply | spec.replicas
```

<!-- gate: output -->
```text
deployment.kubernetes.io/revision
kubectl.kubernetes.io/last-applied-configuration
```

The `kubectl-client-side-apply` entry is gone, and its fields now belong to
`kubectl` with the operation `Apply`. The annotation is still there. kubectl
keeps it under a second manager, `kubectl-last-applied`, so that the first
server-side apply does not drop it. A comment in the kubectl source says the
annotation is kept "for a few releases", so that a downgrade still works. See
[`apply.go` at v1.37.0][apply-go].

The docs warn about one case. A field that you later change with
`kubectl scale` is not owned by the client-side manager, so a server-side
apply of that field does conflict. The
[upgrade notes][upgrade] describe it, and step 6 below runs a conflict of
that kind.

There is a practical reason teams move for, beyond ownership. Client-side
apply stores the whole object in the `last-applied-configuration` annotation,
and the API server rejects an object whose annotations total more than 262144
bytes (`TotalAnnotationSizeLimitB` in [`objectmeta.go`][objectmeta-go]). A
large CRD can hit that limit on `kubectl apply`. Server-Side Apply does not use
the annotation, so it avoids the limit; the [Argo CD sync options][argo-size]
say the same. The lab does not run it, and the chapter lists it under "Cited,
not run".

### Two managers, one field

A second team can claim a field that `kubectl` owns. Team B's file names
`minReadySeconds: 30`, and `kubectl` owns that field with the value 5. This
file is a partial manifest on purpose: it names only the field that team B
manages. The Deployment already carries the baseline from `web.yaml`. Save
it as `team-b.yaml`:

<!-- gate: output -->
```text
apiVersion: apps/v1
kind: Deployment
metadata:
  name: web
  namespace: p00-06-ssa
spec:
  minReadySeconds: 30
```

**Deliberate conflict.** Team B applies it under its own field manager:

```sh
kubectl apply --server-side --field-manager=team-b -f team-b.yaml
kubectl get deploy web -n p00-06-ssa -o jsonpath='minReadySeconds={.spec.minReadySeconds}{"\n"}'
```

<!-- gate: output -->
```text
error: Apply failed with 1 conflict: conflict with "kubectl": .spec.minReadySeconds
Please review the fields above--they currently have other managers. Here
are the ways you can resolve this warning:
* If you intend to manage all of these fields, please re-run the apply
  command with the `--force-conflicts` flag.
* If you do not intend to manage all of the fields, please edit your
  manifest to remove references to the fields that should keep their
  current managers.
* You may co-own fields by updating your manifest to match the existing
  value; in this case, you'll become the manager if the other manager(s)
  stop managing the field (remove it from their configuration).
See https://kubernetes.io/docs/reference/using-api/server-side-apply/#conflicts
```

<!-- gate: output -->
```text
minReadySeconds=5
```

The apply failed, and it stored nothing: the value is still 5. The error
lists three ways out. Every conflict prints the same advice, so the later
blocks cut it with `# ...`. Take the ways out in this order, because each one
changes what the next one sees.

**Way 1: force.** `--force-conflicts` says that you mean to take the field.
The value changes, and the field leaves the other manager's entry. Before the
force, `owns` showed `kubectl Apply | spec.minReadySeconds`, in the previous
subsection.

```sh
kubectl apply --server-side --field-manager=team-b --force-conflicts -f team-b.yaml
kubectl get deploy web -n p00-06-ssa -o jsonpath='minReadySeconds={.spec.minReadySeconds}{"\n"}'
owns deploy/web 'minReadySeconds'
```

<!-- gate: output -->
```text
deployment.apps/web serverside-applied
```

<!-- gate: output -->
```text
minReadySeconds=30
```

<!-- gate: output -->
```text
team-b Apply | spec.minReadySeconds
```

Force on purpose. A controller forces conflicts on the objects it owns, and
the docs recommend it for that case. For a field that another team owns, a
force changes the value and takes the field from them with no review.

**Deliberate conflict.** `kubectl` applies `web.yaml` again. The file still
says 5, and the conflict is now with team-b:

```sh
kubectl apply --server-side -f web.yaml
```

<!-- gate: output -->
```text
error: Apply failed with 1 conflict: conflict with "team-b": .spec.minReadySeconds
# ...
```

**Way 2: match the live value.** Edit `web.yaml` and change `minReadySeconds`
from 5 to 30, the value that is live now. The apply then succeeds, and both
managers own the field. The recording shows the apply and not the edit.

```sh
kubectl apply --server-side -f web.yaml
owns deploy/web 'minReadySeconds'
```

<!-- gate: output -->
```text
deployment.apps/web serverside-applied
```

<!-- gate: output -->
```text
kubectl Apply | spec.minReadySeconds
team-b Apply | spec.minReadySeconds
```

**Way 3: give the field up.** Team B applies a file that no longer names the
field. The docs say that a field dropped from an applied config is deleted,
or reset to its default, only if no other manager owns it. `kubectl` still
owns this one, so the value stays at 30 and only team B's entry goes. Save
this manifest as `team-b-empty.yaml`, shown as the recording printed it. It
names the object and nothing else:

<!-- gate: output -->
```text
apiVersion: apps/v1
kind: Deployment
metadata:
  name: web
  namespace: p00-06-ssa
```

```sh
kubectl apply --server-side --field-manager=team-b -f team-b-empty.yaml
kubectl get deploy web -n p00-06-ssa -o jsonpath='minReadySeconds={.spec.minReadySeconds}{"\n"}'
owns deploy/web 'minReadySeconds'
```

<!-- gate: output -->
```text
deployment.apps/web serverside-applied
```

<!-- gate: output -->
```text
minReadySeconds=30
```

<!-- gate: output -->
```text
kubectl Apply | spec.minReadySeconds
```

Resolve a conflict on purpose. Force only for an applier that owns the field
by design. If another team owns it, talk to them and use way 2 or way 3.

### List types and merge keys

Whether two managers can share a list depends on the list's type. The marker
`x-kubernetes-list-type` is `atomic`, `set` or `map`. An atomic list is
replaced as a whole and has one owner. A set or a map lets managers own
entries separately, and a map needs `x-kubernetes-list-map-keys` to say which
fields identify an entry. The API server publishes the type of every built-in
list in its OpenAPI document. This query reads the `Container` schema:

```sh
kubectl get --raw /openapi/v3/apis/apps/v1 | jq -r '.components.schemas["io.k8s.api.core.v1.Container"].properties | to_entries[] | select(.key | IN("env","ports","args","command","volumeMounts")) | "\(.key): \(.value["x-kubernetes-list-type"]) \(.value["x-kubernetes-list-map-keys"] // [] | join(","))"'
```

<!-- gate: output -->
```text
args: atomic 
command: atomic 
env: map name
ports: map containerPort,protocol
volumeMounts: map mountPath
```

`env`, `ports` and `volumeMounts` are maps, so two managers can own different
entries of one list. `command` and `args` are atomic: one manager owns the
whole list.

Team B adds one environment variable. Save this partial manifest as
`team-b-env.yaml`, shown as the recording printed it. It names only the entry
it adds, and the live Deployment already carries the baseline:

<!-- gate: output -->
```text
apiVersion: apps/v1
kind: Deployment
metadata:
  name: web
  namespace: p00-06-ssa
spec:
  template:
    spec:
      containers:
        - name: web
          env:
            - name: LOG_LEVEL
              value: debug
```

The change is in the Pod template, so it starts a rollout. The command waits
for it:

```sh
kubectl apply --server-side --field-manager=team-b -f team-b-env.yaml
kubectl rollout status deploy/web -n p00-06-ssa --timeout=120s
owns deploy/web 'containers[.]k:[{]"name":"web"[}][.](env|name|image)'
kubectl get deploy web -n p00-06-ssa -o jsonpath='{.spec.template.spec.containers[0].image}{"\n"}{.spec.template.spec.containers[0].env}{"\n"}'
```

<!-- gate: output -->
```text
deployment.apps/web serverside-applied
```

<!-- gate: output -->
```text
Waiting for deployment "web" rollout to finish: 1 old replicas are pending termination...
Waiting for deployment "web" rollout to finish: 1 old replicas are pending termination...
Waiting for deployment "web" rollout to finish: 1 old replicas are pending termination...
Waiting for deployment "web" rollout to finish: 1 old replicas are pending termination...
deployment "web" successfully rolled out
```

<!-- gate: output -->
```text
kubectl Apply | spec.template.spec.containers.k:{"name":"web"}.image
kubectl Apply | spec.template.spec.containers.k:{"name":"web"}.name
team-b Apply | spec.template.spec.containers.k:{"name":"web"}.env.k:{"name":"LOG_LEVEL"}.name
team-b Apply | spec.template.spec.containers.k:{"name":"web"}.env.k:{"name":"LOG_LEVEL"}.value
team-b Apply | spec.template.spec.containers.k:{"name":"web"}.name
```

<!-- gate: output -->
```text
busybox@sha256:a7dbc319b1438115a207e11930dc4bb3e643dcb3ec0bdd694bb36cd8fad289ec
[{"name":"LOG_LEVEL","value":"debug"}]
```

Team B owns the `LOG_LEVEL` entry, keyed by its `name`. `kubectl` keeps the
container's image. Both managers list the container's `name`, because each
file had to name the container to reach it, and that is a shared field with
the same value. Neither apply conflicted.

Custom resources follow the same rules through their CRD. The next steps use
a `Widget` CRD that declares one list of each type. Save it as
`widgets-crd.yaml`:

```yaml
apiVersion: apiextensions.k8s.io/v1
kind: CustomResourceDefinition
metadata:
  name: widgets.lab.p00-06.example
spec:
  group: lab.p00-06.example
  scope: Namespaced
  names: {plural: widgets, singular: widget, kind: Widget}
  versions:
    - name: v1
      served: true
      storage: true
      schema:
        openAPIV3Schema:
          type: object
          properties:
            spec:
              type: object
              properties:
                atomicList:
                  type: array
                  x-kubernetes-list-type: atomic
                  items: {type: string}
                setList:
                  type: array
                  x-kubernetes-list-type: set
                  items: {type: string}
                mapList:
                  type: array
                  x-kubernetes-list-type: map
                  x-kubernetes-list-map-keys: [name]
                  items:
                    type: object
                    required: [name]
                    properties:
                      name: {type: string}
                      size: {type: integer}
```

Team A and team B each get a Widget file. Save these as `widget-a.yaml` and
`widget-b.yaml`:

```yaml
apiVersion: lab.p00-06.example/v1
kind: Widget
metadata: {name: w, namespace: p00-06-ssa}
spec:
  atomicList: [a1, a2]
  setList: [s1]
  mapList: [{name: n1, size: 1}]
```

```yaml
apiVersion: lab.p00-06.example/v1
kind: Widget
metadata: {name: w, namespace: p00-06-ssa}
spec:
  atomicList: [b1]
  setList: [s2]
  mapList: [{name: n2, size: 2}]
```

Team A applies first:

```sh
kubectl apply -f widgets-crd.yaml
kubectl wait --for=condition=Established crd/widgets.lab.p00-06.example --timeout=60s
kubectl apply --server-side --field-manager=team-a -f widget-a.yaml
kubectl get widget w -n p00-06-ssa -o json | jq -c .spec
```

<!-- gate: output -->
```text
customresourcedefinition.apiextensions.k8s.io/widgets.lab.p00-06.example created
```

<!-- gate: output -->
```text
customresourcedefinition.apiextensions.k8s.io/widgets.lab.p00-06.example condition met
```

<!-- gate: output -->
```text
widget.lab.p00-06.example/w serverside-applied
```

<!-- gate: output -->
```text
{"atomicList":["a1","a2"],"mapList":[{"name":"n1","size":1}],"setList":["s1"]}
```

**Deliberate conflict.** Team B sends its own atomic list. One manager owns
an atomic list, so the apply conflicts:

```sh
kubectl apply --server-side --field-manager=team-b -f widget-b.yaml
kubectl get widget w -n p00-06-ssa -o json | jq -c .spec
```

<!-- gate: output -->
```text
error: Apply failed with 1 conflict: conflict with "team-a": .spec.atomicList
# ...
```

<!-- gate: output -->
```text
{"atomicList":["a1","a2"],"mapList":[{"name":"n1","size":1}],"setList":["s1"]}
```

The failed apply stored nothing, not even the set and map entries that would
not have conflicted. Forced, team B's apply replaces the atomic list as a
whole, and it merges the set and the map entry by entry:

```sh
kubectl apply --server-side --field-manager=team-b --force-conflicts -f widget-b.yaml
kubectl get widget w -n p00-06-ssa -o json | jq -c .spec
owns widget.lab.p00-06.example/w 'List'
```

<!-- gate: output -->
```text
widget.lab.p00-06.example/w serverside-applied
```

<!-- gate: output -->
```text
{"atomicList":["b1"],"mapList":[{"name":"n1","size":1},{"name":"n2","size":2}],"setList":["s1","s2"]}
```

<!-- gate: output -->
```text
team-a Apply | spec.mapList.k:{"name":"n1"}.name
team-a Apply | spec.mapList.k:{"name":"n1"}.size
team-a Apply | spec.setList.v:"s1"
team-b Apply | spec.atomicList
team-b Apply | spec.mapList.k:{"name":"n2"}.name
team-b Apply | spec.mapList.k:{"name":"n2"}.size
team-b Apply | spec.setList.v:"s2"
```

Map lists merge by key (`env`, `ports`, `volumeMounts`, and a map in a CRD),
and set lists merge by value (`v:"s1"`). Atomic lists are replaced as a whole
and owned by one manager: `command`, `args`, and an atomic list in a CRD. This
CRD declares all three types. The docs say that a CRD with no list-type
markers merges every list as atomic. The recording did not run that case
(see "Cited, not run").

### Who owns spec.replicas

The HPA writes `spec.replicas`, so this field is the hard case. The steps
follow the recording in order, from a `kubectl scale` to the point where the
file drops the line and the HPA keeps the field.

```sh
kubectl scale deploy web -n p00-06-ssa --replicas=3
owners deploy/web
owns deploy/web 'replicas'
```

<!-- gate: output -->
```text
deployment.apps/web scaled
```

<!-- gate: output -->
```text
kube-controller-manager Update (status)
kubectl Apply
kubectl Update (scale)
kubectl-last-applied Apply
team-b Apply
```

<!-- gate: output -->
```text
kube-controller-manager Update (status) | status.replicas
kubectl Update (scale) | spec.replicas
```

`kubectl scale` writes through the scale subresource. The write is recorded
as `kubectl Update (scale)`, with a different operation and subresource from
the earlier `kubectl Apply`. An Update does not fail on a conflict. It takes
the field, and `kubectl Apply` no longer lists `spec.replicas`.

Change `replicas: 1` to `replicas: 2` in `web.yaml`. `minReadySeconds` stays
30 from way 2.

**Deliberate conflict.** The file says 2, and `kubectl scale` set 3:

```sh
kubectl apply --server-side -f web.yaml
```

<!-- gate: output -->
```text
error: Apply failed with 1 conflict: conflict with "kubectl" with subresource "scale" using apps/v1: .spec.replicas
# ...
```

Force the apply to take the field back at the file's value of 2:

```sh
kubectl apply --server-side --force-conflicts -f web.yaml
kubectl get deploy web -n p00-06-ssa -o jsonpath='replicas={.spec.replicas}{"\n"}'
owns deploy/web 'replicas'
```

<!-- gate: output -->
```text
deployment.apps/web serverside-applied
```

<!-- gate: output -->
```text
replicas=2
```

<!-- gate: output -->
```text
kube-controller-manager Update (status) | status.replicas
kubectl Apply | spec.replicas
```

Now the hazard. Delete the `replicas` line from `web.yaml`, and apply. No HPA
has written the field, and `kubectl` is its only owner. When the last owner
drops a field, the field goes back to its default, which is 1.

```sh
kubectl apply --server-side -f web.yaml
kubectl get deploy web -n p00-06-ssa -o jsonpath='replicas={.spec.replicas}{"\n"}'
owns deploy/web 'replicas'
```

<!-- gate: output -->
```text
deployment.apps/web serverside-applied
```

<!-- gate: output -->
```text
replicas=1
```

<!-- gate: output -->
```text
kube-controller-manager Update (status) | status.replicas
```

The Deployment dropped from 2 replicas to 1, and nothing owns `spec.replicas`.
The docs describe this hazard where they explain how to hand a field to an
HPA.

Next, create an HPA with `minReplicas: 2`. Save this as `hpa.yaml`:

```yaml
apiVersion: autoscaling/v2
kind: HorizontalPodAutoscaler
metadata:
  name: web
  namespace: p00-06-ssa
spec:
  scaleTargetRef: {apiVersion: apps/v1, kind: Deployment, name: web}
  minReplicas: 2
  maxReplicas: 3
  metrics:
    - type: Resource
      resource: {name: cpu, target: {type: Utilization, averageUtilization: 80}}
```

The HPA needs no metrics-server for this step. When the current count is
below `minReplicas`, the controller sets the count to the minimum before it
reads a metric (see [`horizontal.go` at v1.37.0][hpa-go]). The script waits
until the value reads 2.

```sh
kubectl apply -f hpa.yaml
kubectl get deploy web -n p00-06-ssa -o jsonpath='replicas={.spec.replicas}{"\n"}'
owns deploy/web 'replicas'
```

<!-- gate: output -->
```text
horizontalpodautoscaler.autoscaling/web created
```

<!-- gate: output -->
```text
replicas=2
```

<!-- gate: output -->
```text
kube-controller-manager Update (status) | status.replicas
```

The HPA wrote 2, and `owns` has no row for `spec.replicas`. On v1.37.0 the
write went through with no manager recorded. The recording shows it, and so
did a scratch run in which the HPA wrote 2 and then 3 and `kubectl scale`
wrote, each time on an unowned field. The upstream docs do not describe this case, but the
source explains it, read at v1.37.0 and not tested:

- The Deployment's scale update builds the old Scale object with
  `oldScale.ManagedFields = scaleManagedFields`, the result of
  `ToSubresource()` ([`storage.go` lines 427-442][storage-go]). That list
  keeps only the parent's entries that own `spec.replicas` ([`scalehandler.go`][scale-go]).
  With no owner, the list is empty.
- The field manager chain built for every resource includes a manager that
  skips non-applied objects. Its `Update` returns without recording anything
  when the managed list is empty and the live object already has a UID
  ([`skipnonapplied.go` lines 53-70][skip-go]). The Scale object carries the
  Deployment's UID, so a scale write with an empty list is not recorded.
- The docs carry a related warning: Server-Side Apply [does not correctly
  track ownership on sub-resources that don't receive the resource object
  type][clearing], and the changed fields may not be tracked.

The practical rule: until some manager owns `spec.replicas`, a scale write (an
HPA, `kubectl scale` or a GitOps tool) is not recorded, so a later apply of
the file wins silently. Once a manager owns the field, the write is recorded
and conflicts appear, as the next steps show.

Put `replicas: 1` back in `web.yaml`, below `spec:`, and apply it. Nobody owns
the field, so there is no conflict. The recording does not show the value
between this apply and the HPA's next write, because the script waits for 2.

```sh
kubectl apply --server-side -f web.yaml
kubectl get deploy web -n p00-06-ssa -o jsonpath='replicas={.spec.replicas}{"\n"}'
owns deploy/web 'replicas'
```

<!-- gate: output -->
```text
deployment.apps/web serverside-applied
```

<!-- gate: output -->
```text
replicas=2
```

<!-- gate: output -->
```text
kube-controller-manager Update (scale) | spec.replicas
kube-controller-manager Update (status) | status.replicas
```

The apply succeeded, the HPA wrote 2 again, and this time it is recorded as
`kube-controller-manager Update (scale)`. The field had an owner, `kubectl`,
and the HPA's Update took it. So an HPA is a recorded owner of
`spec.replicas` only once the field has an owner, as observed on v1.37.0.

**Deliberate conflict.** Git still says `replicas: 1`, the HPA wrote 2, and
the HPA owns the field. Apply the file without changing it:

```sh
kubectl apply --server-side -f web.yaml
```

<!-- gate: output -->
```text
error: Apply failed with 1 conflict: conflict with "kube-controller-manager" with subresource "scale" using apps/v1: .spec.replicas
# ...
```

The way out is to delete the `replicas` line from `web.yaml` again. The HPA
keeps the field and its value:

```sh
kubectl apply --server-side -f web.yaml
kubectl get deploy web -n p00-06-ssa -o jsonpath='replicas={.spec.replicas}{"\n"}'
owns deploy/web 'replicas'
```

<!-- gate: output -->
```text
deployment.apps/web serverside-applied
```

<!-- gate: output -->
```text
replicas=2
```

<!-- gate: output -->
```text
kube-controller-manager Update (scale) | spec.replicas
kube-controller-manager Update (status) | status.replicas
```

The order that worked here is the reverse of the safe one. The docs describe
a handover that this recording did not run: a manager named `handover-to-hpa`
applies only `replicas` first, and a conflict with the HPA controller then
means it is safe to drop the line from the main manifest. Read
[Transferring ownership][transfer] before you give a replica count to an HPA.

### Dry runs and diffs

A server dry run goes through admission, validation and the merge, and it
stores nothing. It reports the conflicts that a real apply would report. See
the [API concepts page][dry-run].

The file now has no `replicas` line and `minReadySeconds: 30`, which matches
the live object, so the first dry run passes. For the second, make a file for
a third manager, team-c, that asks for 60:

```sh
sed 's/minReadySeconds: 30/minReadySeconds: 60/' team-b.yaml > team-c.yaml
```

**Deliberate conflict.** The first dry run matches the live object. The
second is the conflict. Neither stores anything:

```sh
kubectl apply --server-side --dry-run=server -f web.yaml
kubectl apply --server-side --dry-run=server --field-manager=team-c -f team-c.yaml
kubectl get deploy web -n p00-06-ssa -o jsonpath='minReadySeconds={.spec.minReadySeconds}{"\n"}'
```

<!-- gate: output -->
```text
deployment.apps/web serverside-applied (server dry run)
```

<!-- gate: output -->
```text
error: Apply failed with 1 conflict: conflict with "kubectl": .spec.minReadySeconds
# ...
```

<!-- gate: output -->
```text
minReadySeconds=30
```

The dry run from team-c reports the conflict, and the live value is
unchanged.

`kubectl diff` shows what an apply would change. Its exit status is 0 for no
differences, 1 for differences and more than 1 for an error. With
`--server-side` it asks the server to run the merge. Change `minReadySeconds`
in `web.yaml` to 45 and run it. Then change it back to 30 and run the last
command:

```sh
kubectl diff --server-side -f web.yaml > diff.out; echo "exit status: $?"
grep -E '^[+-] +minReadySeconds' diff.out
kubectl get deploy web -n p00-06-ssa -o jsonpath='minReadySeconds={.spec.minReadySeconds}{"\n"}'
kubectl diff --server-side -f web.yaml; echo "exit status: $?"
```

<!-- gate: output -->
```text
exit status: 1
```

<!-- gate: output -->
```text
-  minReadySeconds: 30
+  minReadySeconds: 45
```

<!-- gate: output -->
```text
minReadySeconds=30
```

<!-- gate: output -->
```text
exit status: 0
```

The diff stored nothing: the live value stays 30. Run `kubectl diff
--server-side` in CI before a sync. The
[`kubectl diff` reference][kubectl-diff] says exit status 1 means there are
differences and more than 1 means kubectl or diff failed, so a failed
server-side merge is not exit status 1. The lab did not run a diff against a
conflicting file.

### Controllers apply too

A controller can write the objects it owns with Server-Side Apply, not with a
read, a change and an update. Give the controller one stable field manager
name, so its entries stay the same across releases. The
[controller section][controller] of the docs says the applied object must
carry every field the controller cares about, and that no prior read or
`resourceVersion` is needed. It also strongly recommends that a controller
force conflicts on the objects it owns. The operator in
[11.02](../11-advanced-production-patterns/02-operator-development.md)
builds its objects with `CreateOrUpdate` instead. The `client.Apply` call and
the apply configuration types are taught in
[11.14](../11-advanced-production-patterns/14-controller-engineering-and-testing.md).

### Cited, not run

The lab did not run the items below. Each one names the source that the
chapter relies on.

- **Controller-side apply.** `client.Apply`, `client.FieldOwner`,
  `client.ForceOwnership` and the generated ApplyConfigurations are cited from
  the [controller section][controller].
  [11.14](../11-advanced-production-patterns/14-controller-engineering-and-testing.md)
  owns them.
- **The `handover-to-hpa` procedure.** It is not run as the docs write it. The
  lab ran both ends: dropping `replicas` before an HPA owns it resets it to 1,
  and a conflict follows once the HPA owns it. See [Transferring
  ownership][transfer].
- **Argo CD with `ServerSideApply=true`**, `ignoreDifferences` and
  `RespectIgnoreDifferences`. The lab has no Argo CD.
  [14.10](../14-eks-in-production-a-to-z/10-gitops-bootstrap-fresh-cluster.md)
  and [07.04](../07-delivery/04-gitops-argocd.md) own it.
- **`kubectl apply --subresource`.** Only the flag's text is cited, from the
  [`kubectl apply` reference][kubectl-apply]. The flag works only with
  `--server-side`. No status apply was run.
- **A CRD with no list-type markers.** The docs say every list is merged as
  atomic. The lab's CRD declares `atomic`, `set` and `map` explicitly. See
  [Custom resources and Server-Side Apply][crd-ssa].
- **Why a scale write on an unowned `spec.replicas` records no manager.** The
  behaviour was observed in step 6 and in one scratch run (the HPA at 2 and
  at 3, then `kubectl scale`), on v1.37.0 only. The cause given in step 6 is
  read from the v1.37.0 source ([`storage.go`][storage-go], [`skipnonapplied.go`][skip-go]) and is not
  tested: no test or debug run was added to confirm that code path.
- **Client-side apply on a very large object.** The 262144-byte annotation
  limit is read from [`objectmeta.go`][objectmeta-go], and the claim that
  Server-Side Apply avoids it from the [Argo CD sync options][argo-size]. No
  object of that size was applied in the lab.
- **A small host.** The five runs went to a runner. The etcd no-fsync setting
  and the registry caches that a small lab host uses, and the footprint of
  such a host, are not in the recording.

[run]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/48947700386
[apply-go]: https://github.com/kubernetes/kubernetes/blob/v1.37.0/staging/src/k8s.io/kubectl/pkg/cmd/apply/apply.go
[upgrade]: https://kubernetes.io/docs/reference/using-api/server-side-apply/#upgrading-from-client-side-apply-to-server-side-apply
[hpa-go]: https://github.com/kubernetes/kubernetes/blob/v1.37.0/pkg/controller/podautoscaler/horizontal.go
[scale-go]: https://github.com/kubernetes/kubernetes/blob/v1.37.0/staging/src/k8s.io/apimachinery/pkg/util/managedfields/scalehandler.go
[storage-go]: https://github.com/kubernetes/kubernetes/blob/v1.37.0/pkg/registry/apps/deployment/storage/storage.go#L427-L442
[skip-go]: https://github.com/kubernetes/kubernetes/blob/v1.37.0/staging/src/k8s.io/apimachinery/pkg/util/managedfields/internal/skipnonapplied.go#L53-L70
[clearing]: https://kubernetes.io/docs/reference/using-api/server-side-apply/#clearing-managedfields
[objectmeta-go]: https://github.com/kubernetes/kubernetes/blob/v1.37.0/staging/src/k8s.io/apimachinery/pkg/api/validation/objectmeta.go
[argo-size]: https://argo-cd.readthedocs.io/en/stable/user-guide/sync-options/#server-side-apply
[transfer]: https://kubernetes.io/docs/reference/using-api/server-side-apply/#transferring-ownership
[dry-run]: https://kubernetes.io/docs/reference/using-api/api-concepts/#dry-run
[controller]: https://kubernetes.io/docs/reference/using-api/server-side-apply/#using-server-side-apply-in-a-controller
[kubectl-apply]: https://kubernetes.io/docs/reference/kubectl/generated/kubectl_apply/
[kubectl-diff]: https://kubernetes.io/docs/reference/kubectl/generated/kubectl_diff/
[crd-ssa]: https://kubernetes.io/docs/reference/using-api/server-side-apply/#custom-resources-and-server-side-apply

## etcd as the source of truth

Tie it together with [ch.04](04-control-plane-deep-dive.md): the `spec` you
declare and the `status` controllers observe **both live in etcd**, written
**only** through the API server. "Declaring desired state" concretely means
*persisting an object in etcd via the API server*; "reconciliation" means
*controllers watching etcd (through the API server) and acting until status
matches spec*. The cluster has exactly one authoritative copy of intent, which
is why backing up etcd is backing up the cluster, and why a single API server
pipeline can enforce all policy. The declarative model isn't a convention bolted
on; it's a direct consequence of "one consistent store + watchers".

## Labels, selectors, and annotations: the glue

Kubernetes objects are deliberately **loosely coupled**: they refer to each
other by **label selectors**, not by name or pointer. This is how the system is
composed.

- **Labels**: identifying key/value pairs in `metadata.labels`
  (`app=catalog`, `tier=backend`, `version=1.4`). Meant for selection and
  grouping.
- **Selectors**: queries over labels. A Service routes to "Pods where
  `app=catalog`"; a ReplicaSet owns "Pods where `app=catalog`"; an HPA scales
  "the Deployment with these labels". The selected objects don't know they were
  selected; coupling is by *matching*, late-bound and dynamic. (Add a Pod with
  `app=catalog` and a matching Service immediately starts sending it traffic.)
- **Annotations**: also key/value in `metadata.annotations`, but
  **non-identifying**: free-form metadata for tools and humans (build SHA,
  change-cause, ingress/controller config, checksums). You **cannot** select on
  annotations. Rule of thumb: *if something selects on it, it's a label;
  otherwise it's an annotation.*

This selector-based wiring is why you can swap, scale, and roll workloads
without re-pointing references: the references resolve by label match every
time. Almost every "why isn't my Service hitting my Pods?" bug is a
label/selector mismatch.

## Hands-on with the Bookstore: the first real manifest

Here is the **first Bookstore manifest**: `catalog` as a single bare **Pod**.
Read it as a declaration. (A bare Pod is not how you'd run it in
production: it isn't self-healed by a controller; that's the whole point of
Deployments in [Part 01](../01-core-workloads/04-replicasets-and-deployments.md).
Here it's the smallest object that shows the declarative model, and something
to run in [ch.07](07-local-cluster-setup.md).)

It lives at
[`examples/bookstore/raw-manifests/01-catalog-pod.yaml`](../examples/bookstore/raw-manifests/01-catalog-pod.yaml):

```yaml
apiVersion: v1                 # core API group, version v1
kind: Pod                      # GVK = (core, v1, Pod)
metadata:
  name: catalog                # unique within (namespace, kind)
  labels:                      # identifying: what selectors will match later
    app: catalog               # the canonical label other objects will select on
    component: backend
spec:                          # DESIRED state (you write this; status is observed)
  serviceAccountName: catalog-sa          # its own identity, never `default`
  automountServiceAccountToken: false     # the app never calls the API: no token
  securityContext:             # Pod level: applies to every container
    runAsNonRoot: true
    runAsUser: 65532           # the UID the image declares (distroless nonroot)
    runAsGroup: 65532
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: catalog            # container name (unique within the Pod)
      image: bookstore/catalog:dev   # the image built in ch.02
      imagePullPolicy: IfNotPresent  # use the locally loaded image (ch.07 kind load)
      ports:
        - name: http
          containerPort: 8080  # the port the Go app listens on
      env:
        - name: PORT           # the app reads PORT (defaults to 8080)
          value: "8080"
      securityContext:         # container level
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
      resources:               # sized per Part 01 ch.03
        requests:
          cpu: 50m
          memory: 64Mi
        limits:
          memory: 128Mi
      volumeMounts:
        - name: tmp
          mountPath: /tmp      # writable paths come from emptyDir
  volumes:
    - name: tmp
      emptyDir:
        sizeLimit: 64Mi    # every emptyDir is capped (Part 03 ch.03)
```

Every field, and *why it is exactly this*:

- **`apiVersion: v1` / `kind: Pod`**: the GVK. `Pod` is in the core group, so
  `apiVersion` is just `v1` (no group prefix). Together they tell the API
  server which schema to validate against and which controller/kubelet path
  owns it.
- **`metadata.name: catalog`**: the object's identity within its namespace.
  Re-`apply`ing this same file updates *this* object (it's matched by
  name+kind), it does not create a second one: the essence of declarative.
- **`metadata.labels`**: `app: catalog` is the label the future Service,
  ReplicaSet, NetworkPolicy, and HPA will **select** on. Setting it correctly
  now is what lets later chapters wire things to this Pod *without editing
  this Pod*. `component: backend` is an extra grouping dimension.
- **`spec`**: desired state, authored by you. There is no `status:` block:
  status is observed and written by the kubelet ([ch.05](05-node-components.md)):
  Pod phase, container states, the `Ready` condition. Trying to set it
  yourself is meaningless.
- **`spec.containers[0].name: catalog`**: names the container (used in logs,
  `kubectl exec -c`, probes). Unique within the Pod.
- **`image: bookstore/catalog:dev`**: the exact image built in
  [ch.02](02-containers-and-images.md). (`:dev` is a mutable tag, which is fine
  for an image you build yourself. A third-party image is pinned by digest, as
  [ch.02](02-containers-and-images.md) covers.)
- **`imagePullPolicy: IfNotPresent`**, *critical for the local workflow*:
  pull only if the image isn't already on the node. In
  [ch.07](07-local-cluster-setup.md) you `kind load` the image onto the node,
  so the kubelet must **not** try to fetch `bookstore/catalog:dev` from a
  registry (it doesn't exist in one). With a `:latest` tag the default would be
  `Always` and the Pod would fail `ImagePullBackOff`; this is the single most
  common first-Pod mistake, pre-empted here.
- **`ports.containerPort: 8080`**, informational: documents that the container
  listens on 8080 (the app's default `PORT`). It does not "open" anything by
  itself, but it's good practice and named (`http`) so a Service/probe can
  reference it by name later.
- **`env.PORT="8080"`**: the `catalog` source reads `PORT`
  (defaulting to 8080). Set explicitly so the desired state is unambiguous and
  self-documenting, exactly the [Predictable
  Demands](../01-core-workloads/03-resources-and-qos.md) idea: declare what the
  workload needs rather than rely on implicit defaults.

The rest of the file is the security baseline: the ServiceAccount, the Pod and
container `securityContext`, the `resources`, and a capped `emptyDir` for
`/tmp`. This chapter does not explain each field. [Part 01
ch.01](../01-core-workloads/01-pods.md#baseline) explains each one against the
threat it answers, and the first Pod you write is the time to read it. By
family, in one sentence each:

- **Identity:** `serviceAccountName` gives the Pod its own ServiceAccount, and
  `automountServiceAccountToken: false` keeps an API token out of the container.
- **Pod `securityContext`:** the process runs as the non-root UID and GID the
  image declares, under the runtime's default seccomp profile.
- **Container `securityContext`:** privilege escalation is off, the root
  filesystem is read-only, and every Linux capability is dropped.
- **Resources and `/tmp`:** the container requests CPU and memory, caps its
  memory, and gets one writable path, an `emptyDir` mounted at `/tmp` and
  capped by a `sizeLimit`.

This Pod is bare **on purpose**: no replicas (a bare Pod has no controller
restoring it, covered in [Part
01](../01-core-workloads/04-replicasets-and-deployments.md)) and no probes yet
([Part 01 ch.02](../01-core-workloads/02-health-and-lifecycle.md)).
Each later chapter *adds* a field to a Bookstore manifest and explains it; this
is the seed. You apply it to a real cluster in
[ch.07](07-local-cluster-setup.md).

These steps check the manifest against a cluster you own, before
[ch.07](07-local-cluster-setup.md) applies it. A kind cluster is enough. The
steps need one: `kubectl` reads the cluster's API discovery and schema before
it checks a file, even for a dry run, and without a reachable cluster it stops
with an error. [ch.07](07-local-cluster-setup.md) builds one. Until then, read
the captured output.

The steps use a namespace called `model-demo`, labelled so that Pod Security
admission enforces `restricted`. The Pod names the ServiceAccount, so create
that too. Run from the repo root (`full-guide/`):

```sh
kubectl create namespace model-demo
kubectl label namespace model-demo pod-security.kubernetes.io/enforce=restricted
kubectl create serviceaccount catalog-sa -n model-demo
```

The client-side dry run checks the file on your machine and stores nothing:

```sh
kubectl apply --dry-run=client -f examples/bookstore/raw-manifests/01-catalog-pod.yaml
```

<!-- gate: output -->
```text
pod/catalog created (dry run)
```

The server-side dry run is the one that applies policy. The API server runs
the pipeline from [ch.04](04-control-plane-deep-dive.md): authentication,
authorization, admission and validation. It stores nothing, and Pod Security
admission applies `restricted` to the namespace:

```sh
kubectl apply --dry-run=server -n model-demo -f examples/bookstore/raw-manifests/01-catalog-pod.yaml
```

<!-- gate: output -->
```text
pod/catalog created (server dry run)
```

**Deliberate typo.** This copy misspells `automountServiceAccountToken`. The
client-side check accepts it:

```sh
sed 's/automountServiceAccountToken/automountServiceAcount/' \
  examples/bookstore/raw-manifests/01-catalog-pod.yaml |
  kubectl apply --dry-run=client -f -
```

<!-- gate: output -->
```text
pod/catalog created (dry run)
```

The server-side check rejects it. The API server decodes the Pod strictly, and
an unknown field is an error:

```sh
sed 's/automountServiceAccountToken/automountServiceAcount/' \
  examples/bookstore/raw-manifests/01-catalog-pod.yaml |
  kubectl apply --dry-run=server -n model-demo -f -
```

<!-- gate: output -->
```text
Error from server (BadRequest): error when creating "STDIN": Pod in version "v1" cannot be handled as a Pod: strict decoding error: unknown field "spec.automountServiceAcount"
```

**Deliberate privilege.** `--privileged` is the one insecure setting in this
chapter, shown only to see a denial. The client-side check accepts the Pod:

```sh
kubectl run unsafe --image=bookstore/catalog:dev --privileged --dry-run=client
```

<!-- gate: output -->
```text
pod/unsafe created (dry run)
```

The server-side check denies it in the `model-demo` namespace. The `tr`
command splits the one-line error at its commas, so each reason sits on its
own line:

```sh
kubectl run unsafe --image=bookstore/catalog:dev --privileged --dry-run=server -n model-demo 2>&1 | tr ',' '\n'
```

<!-- gate: output -->
```text
Error from server (Forbidden): pods "unsafe" is forbidden: violates PodSecurity "restricted:latest": privileged (container "unsafe" must not set securityContext.privileged=true)
 allowPrivilegeEscalation != false (container "unsafe" must set securityContext.allowPrivilegeEscalation=false)
 unrestricted capabilities (container "unsafe" must set securityContext.capabilities.drop=["ALL"])
 runAsNonRoot != true (pod or container "unsafe" must set securityContext.runAsNonRoot=true)
 seccompProfile (pod or container "unsafe" must set securityContext.seccompProfile.type to "RuntimeDefault" or "Localhost")
```

Each reason names a control the baseline sets: no privilege, no escalation,
every capability dropped, a non-root user, and a seccomp profile.
[Part 01 ch.01](../01-core-workloads/01-pods.md#baseline) explains them.

Remove the namespace when you are done. That also removes the ServiceAccount
and any Pod in it:

```sh
kubectl delete namespace model-demo
```

## How it works under the hood

- **`spec`/`status` split is enforced, not just convention.** Many resources
  have a separate `/status` subresource with its own RBAC; controllers update
  status without being able to mutate spec, and vice-versa. The divide is real
  at the API level.
- **Watches + level-triggering = robustness.** Controllers watch from a
  `resourceVersion` and reconcile on each change *and* on a periodic resync
  (a replay of the local cache, not a request). A controller can crash for an
  hour; on restart it lists current state and
  converges: nothing was "lost", because correctness derives from *current
  level*, not from a stream of events.
- **`managedFields` makes co-ownership safe.** Server-Side Apply records which
  manager owns each field. That's how an HPA can own `spec.replicas` while you
  own the rest of the Deployment via Git, with conflicts surfaced instead of
  silently lost: the technical basis of GitOps coexisting with controllers.
  On v1.37.0 the recording shows the HPA's first write to a field nobody
  owned left no manager. Dropping the field from the file before the HPA has
  written it resets it to 1 (see
  [Who owns spec.replicas](#who-owns-specreplicas)).
- **Selectors are evaluated continuously.** "Service → Pods with `app=catalog`"
  isn't resolved once; the EndpointSlice controller
  ([ch.04](04-control-plane-deep-dive.md)) re-evaluates the selector as Pods
  come and go. Loose coupling is *dynamic*, which is what makes scaling and
  rollouts transparent to callers.

## Production notes

> **In production:** manifests are **code**: in Git, reviewed, CI-validated
> (`--dry-run=server`, `kubeconform`, policy checks), and applied by a GitOps
> controller so the cluster *is* the repo, continuously reconciled
> ([Part 07](../07-delivery/04-gitops-argocd.md)). This is just the
> declarative model extended one level: Git is the declared state, Argo
> CD/Flux is the controller.

> **In production:** adopt **consistent labels** (the `app.kubernetes.io/*`
> recommended set: `name`, `instance`, `version`, `component`, `part-of`,
> `managed-by`). Selectors, dashboards, cost allocation, NetworkPolicies, and
> rollouts all hang off labels; inconsistent labels make the cluster
> unobservable and unsegmentable.

> **In production:** never hand-edit live objects that a controller or GitOps
> owns (`kubectl edit` on a managed Deployment). It creates drift and SSA
> conflicts and will be reverted; change the *source*, not the *instance*.

> **In production:** a **bare Pod is an anti-pattern** for real workloads: it
> is not rescheduled if its node dies and not replaced if it crashes
> permanently. Always front workloads with a controller (Deployment/StatefulSet/
> DaemonSet/Job). This chapter's bare Pod exists solely to teach the object
> model; it graduates to a Deployment in
> [Part 01](../01-core-workloads/04-replicasets-and-deployments.md).

## Quick Reference

```sh
kubectl explain <KIND>                     # schema of a kind (authoritative)
kubectl explain <KIND>.spec.<FIELD> --recursive   # drill into spec fields
kubectl apply --dry-run=client -f f.yaml   # check locally, store nothing (needs a cluster)
kubectl apply --dry-run=server -n <NS> -f f.yaml   # apiserver admission, incl. Pod Security
kubectl label namespace <NS> pod-security.kubernetes.io/enforce=restricted
kubectl apply -f f.yaml                     # declarative create/update (3-way merge)
kubectl apply --server-side -f f.yaml      # Server-Side Apply (field ownership)
kubectl get <KIND> <NAME> -o yaml          # see spec AND controller-written status
kubectl get pods -l app=catalog            # select by label (the glue in action)
kubectl get pods --show-labels             # inspect labels
kubectl diff -f f.yaml                       # what apply *would* change
kubectl apply --server-side --field-manager=NAME -f f.yaml  # name the owner
kubectl apply --server-side --force-conflicts -f f.yaml     # take fields, on purpose
kubectl get <KIND> <NAME> -o yaml --show-managed-fields     # who owns each field
kubectl apply --server-side --dry-run=server -f f.yaml      # conflicts, stores nothing
kubectl diff --server-side -f f.yaml                        # exit 1 = differences
```

The object skeleton is the tree in the Anatomy section above. You write `spec`,
and the controller writes `status`.

Declarative-model checklist:

- [ ] You write `spec` only; never set `status`
- [ ] Objects identified by GVK + name; re-applying updates, doesn't duplicate
- [ ] Consistent, intentional labels; cross-object wiring is by selector
- [ ] `imagePullPolicy` correct for how the image reaches the node
- [ ] Manifests in Git, validated in CI, applied declaratively (GitOps in prod)
- [ ] Dry runs that matter go to the server, in a Pod Security namespace
- [ ] Real workloads run under a controller: bare Pods only for learning
- [ ] Every applier has its own `--field-manager`
- [ ] A field an HPA owns is not in the file

## Test your understanding

> Try each before opening the answer drawer. The act of trying is the exercise; the answer is the check.

1. **Explain why writing `status:` in your manifest is meaningless. Where does status come from, and how does the API enforce the split?**
    <details><summary>Show answer</summary>

    `status` is written by the owning controller/kubelet to record observed reality, not declared by you. Most resources expose status as a separate `/status` subresource with distinct RBAC, so a controller may update status without mutating spec and vice-versa; the divide is enforced at the API level, not by convention (see §How it works under the hood, spec/status enforcement).

    </details>

2. **A teammate's Service has `selector: { app: catalog }` but no traffic reaches Pods labeled `app: Catalog` (note capitalization). Why does this silently fail, and what's the general lesson about late-bound coupling?**
    <details><summary>Show answer</summary>

    Labels are case-sensitive strings and selectors match by exact equality: `Catalog` ≠ `catalog`, so the selector finds zero Pods and the EndpointSlice is empty. There's no error because objects are loosely coupled by selector; the Service doesn't know the Pods exist. Almost every "Service hits no Pods" bug is a label/selector mismatch (see §Labels, selectors, and annotations: the glue).

    </details>

3. **An HPA owns `spec.replicas` of a Deployment while you keep the rest of the manifest in Git and re-apply it. Why doesn't your `apply` overwrite the HPA's replica count, and what would change if you switched to Server-Side Apply?**
    <details><summary>Show answer</summary>

    Classic `apply` does a 3-way merge with the last-applied annotation, so it only changes fields *you* manage; the replica field set by the HPA is left alone because it isn't in your last-applied. Server-Side Apply makes this explicit via `managedFields`. The HPA's writes show up as the recorded manager of `spec.replicas`, and if your manifest then tried to set it you'd get a Conflict instead of silent overwrite. On v1.37.0 the recording showed the HPA's first write to a field nobody owned left no manager, and once the field had an owner the HPA's write was recorded as `kube-controller-manager Update (scale)`. So don't drop `replicas` from your file before the HPA has written it (it resets to 1), or use the docs' handover (see §`kubectl apply`: 3-way merge & server-side apply and §Server-side apply, run, who owns spec.replicas).

    </details>

4. **You apply a manifest, then someone runs `kubectl edit` and changes a field. You re-apply your unchanged manifest. What happens to their edit, and why?**
    <details><summary>Show answer</summary>

    If their edit changed a field that's in your last-applied (managed by you), `apply`'s 3-way merge will revert it back to your manifest's value; the edit looks like drift from your declared state. If they added a field not in your last-applied (and not removed by you), `apply` leaves it alone. This is why ad-hoc `kubectl edit` on GitOps-managed objects causes drift bugs (see §Production notes, "never hand-edit live objects").

    </details>

5. **A teammate says, "I dry-run-validated the Pod, so it's safe to apply." The dry run was `--dry-run=client`, and the namespace enforces `restricted`. What did their check prove, what did it miss, and which command catches a privileged container?**
    <details><summary>Show answer</summary>

    The client-side check parsed the file and accepted it. It did not run admission, so it said nothing about Pod Security. The API server applies the `restricted` profile during admission, and `--dry-run=server -n <namespace>` runs that step. The hands-on section shows the same split: a `--privileged` Pod passes the client dry run and is denied by the server dry run in a restricted namespace (see §Hands-on with the Bookstore).

    </details>

6. **Team B applies `minReadySeconds` with `--server-side` and gets a conflict
   with `kubectl`. What did the failed apply store, and what are the three
   ways out? Team B picks `--force-conflicts`: who owns the field
   afterwards?**
    <details><summary>Show answer</summary>

    The failed apply stored nothing, and the live value did not change. The
    three ways out are to force (`--force-conflicts`), to drop the field from
    team B's file, and to change team B's value to match the live one, which
    makes both managers owners. A force changes the value and removes the field
    from `kubectl`'s entry, so team B owns it alone, and the next apply of
    `kubectl`'s file conflicts with team-b. Force only for an applier that owns
    the field by design; for a field another team owns, talk to them first (see
    §Server-side apply, run, two managers, one field).

    </details>

7. **A CRD declares a list with `x-kubernetes-list-type: atomic`. Team A
   applies one list to it, and then team B applies a different list to the
   same field. What happens, and what changes if the list is `map` with a
   key?**
    <details><summary>Show answer</summary>

    One manager owns an atomic list, so team B's apply fails with a conflict
    and stores nothing. Forced, team B replaces the whole list, and team A's
    entries go with it. With `map` and a key, each manager owns the entries it
    wrote and the two lists merge, as the Widget CRD in the lab shows. The docs
    say a CRD with no list-type markers merges every list as atomic. The lab
    did not run that case (see §Server-side apply, run, list types and merge
    keys).

    </details>

8. **You delete `replicas` from a Deployment's file before an HPA owns the
   field, then apply. What value does the Deployment get, and what does the
   docs' handover do about it?**
    <details><summary>Show answer</summary>

    The field resets to its default, 1, because no manager owns it any more. In
    the recording it went from 2 to 1. The docs' handover is a
    `handover-to-hpa` manager that applies only `replicas` first. A conflict
    with the HPA controller then means it is safe to drop the line from the
    main file. The lab did not run that procedure; it ran both ends, the reset
    and the conflict (see §Server-side apply, run, who owns spec.replicas).

    </details>

## Further reading

- **Lukša, _Kubernetes in Action_ 2e, ch.4: "Introducing Kubernetes API
  objects"**: GVK, metadata/spec/status, the declarative model, labels and
  selectors, and how `apply` works.
- **Ibryam & Huß, _Kubernetes Patterns_ 2e**: *Declarative Deployment*
  (ch.3) and *Predictable Demands* (ch.2): why declaring desired state and
  explicit requirements is the cloud-native way (the principle behind this
  chapter's manifest).
- Official: <https://kubernetes.io/docs/concepts/overview/working-with-objects/>
  (objects, spec/status, labels & selectors) and
  <https://kubernetes.io/docs/reference/using-api/server-side-apply/>
  (Server-Side Apply / field management).
- **kubectl diff** reference:
  <https://kubernetes.io/docs/reference/kubectl/generated/kubectl_diff/>
  (exit statuses and `--server-side`).
- **kubectl apply** reference:
  <https://kubernetes.io/docs/reference/kubectl/generated/kubectl_apply/>
  (`--server-side`, `--force-conflicts`, `--subresource`).
- Server-Side Apply, **Transferring ownership**:
  <https://kubernetes.io/docs/reference/using-api/server-side-apply/#transferring-ownership>
  (the `handover-to-hpa` procedure).
- kubectl v1.37.0 `apply.go`, for the `kubectl-last-applied` manager:
  <https://github.com/kubernetes/kubernetes/blob/v1.37.0/staging/src/k8s.io/kubectl/pkg/cmd/apply/apply.go>
