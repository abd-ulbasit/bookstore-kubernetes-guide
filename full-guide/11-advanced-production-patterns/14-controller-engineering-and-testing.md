# Controller engineering: correctness, testing and client tooling

> A reconcile that is correct on its first run is not yet a controller that
> stays correct. This chapter covers what comes after: a cache that lags the
> API server, two replicas that both think they lead, a test tool nobody
> verified, and an upgrade that has to work on objects that already exist.

**Estimated time:** about 45 min read · about 40 min hands-on. The scripted
run took about 10 minutes on the runner.

**Prerequisites:** [Part 11
ch.02](../11-advanced-production-patterns/02-operator-development.md): the
operator pattern · [Part 08
ch.05](../08-day-2-operations/05-operators-and-crds.md): CRDs and the
controllers that act on them · [Part 00
ch.06](../00-foundations/06-declarative-api-model.md): desired and observed
state · [Part 05 ch.01](../05-security/01-authn-authz-rbac.md):
least-privilege RBAC · the previous chapter, [Part 11
ch.13](13-crd-validation-versions-and-storage-migration.md)

**You'll know after this:**

- write an idempotent reconcile that converges whether it runs once or many
  times
- set `observedGeneration` and retry a 409 Conflict on the latest version of
  the object
- explain why a cached read can be stale, and what the 1.36 change does about
  it
- hand a leader lease over to a second replica and measure the handover
- test a controller with envtest, kubeconform and Chainsaw, and say what each
  one proves
- upgrade a controller while objects written by the old version still exist
- write a client-go tool and a Python tool that use server-side apply and a
  watch
- stop a controller from using its own permissions on behalf of whoever writes
  its objects (a confused deputy), and test that it refuses

<!-- tags: controllers, controller-runtime, envtest, chainsaw, kubeconform, client-go, leader-election, informers, testing, server-side-apply -->

## Why this exists

[Part 11 ch.02](../11-advanced-production-patterns/02-operator-development.md)
and [Part 08 ch.05](../08-day-2-operations/05-operators-and-crds.md) teach the
reconcile loop: a controller watches objects, compares desired state with
observed state, and writes the difference. Those chapters own the loop. This
chapter covers what the loop does after months on a cluster that other people
change, and what it takes to test and ship the code around it.

Three things break a controller in production, and they often leave no error
in the logs. Its cache is behind the API server, so it acts on an older view.
Two replicas both act as leader, or none does, so work is doubled or stops.
Its tests pass against a fake that never fails the way a real cluster does. A
unit test of the reconcile function alone catches none of the three.

Cache lag is not a theory. One lab test creates an object and reads it back
from the cache 300 times, straight after the write. In the recorded run, 10 of
the 300 reads missed the object with read-your-writes off, and none missed
with it on. The count changes with the host and the run: it was 7 to 29 across
ten runner runs (7, 14, 29, 16, 19, 19, 26, 20, 18 and 10 in the recorded
one), and 56 in one development run of an earlier revision on an Apple Silicon
Mac that is not committed.

## Mental model

A controller works with two copies of the cluster state. It reads from a local
copy and writes to the API server. The API server sends the write back through
a watch, and only then does the local copy show it. The gap between a write
and its arrival in the copy causes most of the problems in this chapter.

The Kubernetes blog post on the controller-runtime cache states the core idea
in one sentence:

> `r.Get()` and `r.List()` inside a reconciler typically do not read from the
> API server.

The same post goes on: they read from a local in-memory cache, which the
manager warms up with **list** and then keeps current through **watch**
([source][cache-post]).

So a reconcile reads from the cache, decides, and writes to the API server.
The write does not change the cache until the watch event for it arrives.
Diagram A below draws that path, with the leader lease beside it.

Kubernetes 1.36 gave this gap a name, staleness: a controller acting on an
outdated view in its local cache. The post lists three forms of it: a wrong
action, no action when one is due, and an action that comes too late
([source][blog136]). Two remedies exist, and this chapter measures both. The
built-in controllers got a skip rule in 1.36, and controller-runtime has an
experimental read-your-writes option for your own controllers.

Leader election is the second half of the model. A Lease decides which replica
runs Reconcile. How fast a standby takes over depends on whether the leader
gives the Lease up when it exits. In the lab, with a 15 s lease, the handover
took under 1 s when the leader released it and 15 s when it did not.

## Threats and controls

The threats below belong to controller code. Each row names the control this
chapter covers and where the topic goes deeper.

| Threat | Control this chapter teaches | Where it goes deeper |
|---|---|---|
| A stale cache drives a wrong or late action | Read-your-writes on the cache, the 1.36 skip rule, and a check of `observedGeneration` | [1.36 staleness post](https://kubernetes.io/blog/2026/04/28/kubernetes-v1-36-staleness-mitigation-for-controllers/) |
| Two leaders, or none | One Lease per controller, release on cancel, and a measured handover | [Leases](https://kubernetes.io/docs/concepts/architecture/leases/) |
| A controller reads every Secret in the cluster | A Role in place of a ClusterRole, a cache limited with `DefaultNamespaces`, a dedicated ServiceAccount, and `auth can-i` to check it (step 13); an API reader for Secrets keeps them out of its memory | [Part 05 ch.01](../05-security/01-authn-authz-rbac.md) |
| A Shelf author reads a Secret through the controller (a confused deputy) | The controller reads only Secrets that opt in with the label `lab.bookstore.example/shelf-input: "true"`, and refuses any other with `Ready=False`, reason `SecretNotAllowed`, and no data written (step 12b) | [The controller as a confused deputy](#the-controller-as-a-confused-deputy), [Part 05 ch.01](../05-security/01-authn-authz-rbac.md) |
| A Shelf takes over, or gets deleted along with, a ConfigMap it did not make | Read first, then write only an object that does not exist or that the Shelf controls (`metav1.IsControlledBy`), create the receipt under a generated name, and report `ConfigMapConflict` (step 12c) | [The controller as a confused deputy](#the-controller-as-a-confused-deputy), [Part 00 ch.06](../00-foundations/06-declarative-api-model.md#two-managers-one-field) |
| An open metrics port | TLS, then TokenReview and SubjectAccessReview, and a ClusterRole that grants `get` on `/metrics` | [Part 05 ch.01](../05-security/01-authn-authz-rbac.md) |
| A hot loop or a retry storm | A predicate on the watch, the backoff and rate limiter, client QPS, and API priority and fairness | [Part 11 ch.03](../11-advanced-production-patterns/03-api-priority-and-fairness.md), [Part 11 ch.09](../11-advanced-production-patterns/09-performance-and-scalability.md) |
| An unverified test tool runs in CI | SHA-256 and SHA-512 checks on each download, `pip --require-hashes`, and a `FROM scratch` image | [Part 05 ch.03](../05-security/03-supply-chain.md), [Part 07 ch.03](../07-delivery/03-cicd-pipeline.md) |
| A finalizer blocks deletion | A finalizer removed only after its cleanup, and a defined path out when the cleanup cannot finish | [Part 08 ch.05](../08-day-2-operations/05-operators-and-crds.md) |

## Diagrams

### Diagram A: one reconcile, the cache, the writes and the Lease (Mermaid)

Read it as one loop. An object change reaches the informer, which fills the
cache and queues a key. The reconciler reads the cache, waits at the
read-your-writes gate if its own write is not yet in the cache, and applies
its change with server-side apply. The watch event for that write closes the
loop.

```mermaid
flowchart LR
    API["API server"] -->|"list and watch"| INF["Informer"]
    INF -->|"store update"| CACHE[("Local cache")]
    INF -->|"event passes predicate"| Q["Work queue"]
    Q -->|"key"| R["Reconcile"]
    R -->|"Get and List"| CACHE
    CACHE -.->|"read-your-writes gate: wait for own write"| R
    R -->|"server-side apply"| API
    API -->|"watch event for the write"| INF
    LEASE["Lease: coordination.k8s.io/v1"] -.->|"only the holder runs reconcile"| R
    R -.->|"renews while leading"| LEASE
```

The loop closes at the watch. The write reaches the cache only when its event
arrives. That delay is why the gate exists, and why a reconcile that trusts a
cached read without the gate can act on the state from before its own write.

## Correctness: the reconcile contract

A controller is correct when it converges. However the events arrive, and
however often Reconcile runs, the cluster ends in the state the spec describes,
and a run with nothing to change changes nothing. The rules below are the ones
the Shelf controller follows. Each has a test or a recorded run behind it.

This section shows excerpts. The full files are
[reconciler.go][l1],
[render.go][l12],
[types.go][l2],
[requeue.go][l3],
[requeue_bug.go][l4]
and [crd.yaml][l5].

### Level-triggered and idempotent

Reconcile is level-triggered. It does not ask what changed. Each run reads the
whole desired state from the Shelf and writes what differs, so a missed or
repeated event costs a delay or one extra pass, not a different result.

The ConfigMap goes out as one server-side apply of the whole object, once the
controller has checked that the ConfigMap is its to write. This excerpt is
the apply half of `writeConfigMap`; the next sections cover the checks:

```go
	// Server-side apply: the controller sends the whole object it owns, under
	// one field manager, and forces ownership of those fields.
	cm := corev1ac.ConfigMap(name, s.Namespace).
		WithResourceVersion(existing.ResourceVersion).
		WithLabels(labels).
		WithOwnerReferences(metav1ac.OwnerReference().
			WithAPIVersion(owner.APIVersion).WithKind(owner.Kind).
			WithName(owner.Name).WithUID(owner.UID).
			WithController(true).WithBlockOwnerDeletion(true)).
		WithData(data)
	return false, r.Apply(ctx, cm, client.FieldOwner(fieldOwner), client.ForceOwnership)
```

The controller sends every field it cares about, and the API server does the
diff. It reads the ConfigMap first, but not to diff: the read answers who
owns the object (see
[the confused-deputy section](#the-controller-as-a-confused-deputy)).

The status write follows the same rule. `setReady` compares the status it would
write with the one it read, and makes no write when they are equal. The
comparison is `equality.Semantic.DeepEqual` from apimachinery, which compares
API types such as `resource.Quantity` and `metav1.Time` correctly.

`TestLevelTriggeredAndIdempotent` checks this. It edits the ConfigMap by hand,
then checks that the controller restores the data and that neither
resourceVersion moves over the next two seconds. The test fails if either one
moves. Step 3 of the lab runs it against a real API server, and its log line
prints both pairs of numbers, which are equal: `drift repaired; ConfigMap
resourceVersion 238 -> 238, Shelf 236 -> 236 over 2s`. A controller that wrote
on every pass would move one of the two resourceVersions.

### Owner references and finalizers

The ConfigMap's owner reference sets `WithController(true)` and
`WithBlockOwnerDeletion(true)`. The first marks the Shelf as the managing owner,
and an object has at most one controller reference. The second lets the garbage
collector hold the Shelf while the ConfigMap exists, when the Shelf is deleted
in the foreground. The
[garbage collection][l6]
page covers the modes.

Owner references remove the ConfigMap, so the controller has no code for that.
The finalizer `lab.bookstore.example/receipt` covers work no owner reference can
do, such as deleting something outside the cluster. The controller adds it on
the first pass. When the Shelf is deleted, `finalize` runs while the object is
held, writes a receipt ConfigMap, and removes the finalizer:

```go
func (r *Reconciler) finalize(ctx context.Context, s *Shelf) error {
	if !controllerutil.ContainsFinalizer(s, finalizer) {
		return nil
	}
	var done corev1.ConfigMapList
	if err := r.APIReader.List(ctx, &done, client.InNamespace(s.Namespace),
		client.MatchingLabels{receiptLabel: string(s.UID)}); err != nil {
		return err
	}
	if len(done.Items) == 0 {
		receipt := &corev1.ConfigMap{
			ObjectMeta: metav1.ObjectMeta{Namespace: s.Namespace, GenerateName: s.Name + "-receipt-",
				Labels: map[string]string{receiptLabel: string(s.UID)}},
			Data: map[string]string{"deleted": s.Name, "uid": string(s.UID)},
		}
		// A terminating namespace refuses the create, and a Shelf that
		// waited for it would never be deleted.
		if err := r.Create(ctx, receipt, client.FieldOwner(fieldOwner)); err != nil && !namespaceTerminating(err) {
			return err
		}
	}
	base := s.DeepCopy()
	controllerutil.RemoveFinalizer(s, finalizer)
	return r.Patch(ctx, s, client.MergeFrom(base))
}
```

The receipt has a generated name and a label that holds the Shelf's UID. An
earlier version wrote `<shelf>-receipt` with `ForceOwnership`, which let a
Shelf overwrite a ConfigMap of that name, and which would have kept failing,
and so kept the Shelf in `Terminating`, if the write had ever been refused. A
generated name cannot collide with a name a person picks, so a name taken by
someone else cannot block the finalizer. The label makes the step safe to
repeat: if a pass wrote the receipt and then failed before it removed the
finalizer, the next pass finds the receipt by its label and writes no second
one. The list goes to the API server and not to the cache, because a cache
that is behind would not show the receipt and the controller would write
another.

`TestFinalizerRunsBeforeDelete` checks both halves. The finalizer is on the
Shelf while it is alive, and one receipt for its UID exists after the Shelf is
gone. Step 3 prints a line for each.

One refusal still has to be handled. When the Shelf's namespace is being
deleted, the API server refuses every create in it. A `finalize` that returned
that error would be retried for ever, and the Shelf and its namespace would
never finish deleting. So `finalize` asks `namespaceTerminating`, which is
`apierrors.IsForbidden` together with `apierrors.HasStatusCause` for
`corev1.NamespaceTerminatingCause`. On that error it writes no receipt and
removes the finalizer, because the namespace's deletion would remove the
receipt anyway. `TestFinalizerClearsInATerminatingNamespace` deletes the
namespace, then the Shelf, and expects the Shelf to go. envtest has no
namespace controller, so the namespace stays `Terminating`.

The label is free text, so the receipt has a gap. Anyone who can create
ConfigMaps in the namespace and can `get` the Shelf, and so read its UID, can
make a ConfigMap labelled `lab.bookstore.example/receipt-for=<uid>` before the
Shelf is deleted. `finalize` then counts the receipt as written and writes
none. The lab accepts this because its receipt is only a marker. A receipt
that stands for real work needs a record that only the controller can write,
such as a field in the Shelf's status, and not a label that any ConfigMap
author can copy.

envtest starts an API server and etcd and nothing else. As
[11.02](02-operator-development.md) also notes, it has no garbage
collector, so nothing removes the ConfigMap when the Shelf goes. The test
checks the owner reference that the garbage collector would follow, not the
removal. On a real cluster the garbage collector does the removal.

A finalizer holds the object in `Terminating` for as long as the controller that
removes it is gone. Removing it by hand is the way out, and it is a manual,
audited act. Record who did it, why, and what the receipt would have said. Do
not script it as routine.

### Status: observedGeneration and conditions

`metadata.generation` goes up when the spec changes. The controller writes the
generation it acted on into `status.observedGeneration`, which it sets from the
live object. A reader can then tell whether the status describes the current
spec. The CRD prints both numbers, as `Gen` and `Observed`.

`status.conditions` is a list keyed by `type`. The CRD marks it as a map list,
so each type appears once, and a write that sets `Ready` replaces only that
entry. This fragment of `deploy/crd.yaml` is cut from the schema:

```yaml
# excerpt of deploy/crd.yaml, the status conditions
conditions:
  type: array
  x-kubernetes-list-type: map
  x-kubernetes-list-map-keys: ["type"]
  items:
    type: object
    required: ["type", "status", "reason", "lastTransitionTime"]
    properties:
      type: {type: string}
      status: {type: string}
      reason: {type: string}
      message: {type: string}
      observedGeneration: {type: integer, format: int64}
      lastTransitionTime: {type: string, format: date-time}
```

The rules for naming fields and conditions are API design, which chapter
[11.13](13-crd-validation-versions-and-storage-migration.md) covers.

### Conflicts: read the latest version, retry on 409

An update or a replace carries the resourceVersion its writer read. The API
server refuses it when that version is no longer the latest, with a 409
Conflict. Step 15 of the lab makes one on purpose. It saves a Shelf, changes
it with a patch, then replaces it with the saved copy. The server answers
`Operation cannot be fulfilled on shelves.lab.bookstore.example "conflict": the
object has been modified; please apply your changes to the latest version and
try again`. The refusal is the control working, and the step is labelled
deliberate in the lab.

The controller hits the same refusal on its status writes. `setReady` reads the
live object through `APIReader`, not the cache, and keeps the read, compare and
write inside `retry.RetryOnConflict`.

A cached re-read can return the same old version for a short time, so a retry
may conflict again until the watch delivers the newer one. `setReady` reads
through `APIReader` to avoid that, and pays one API call per attempt. With
read-your-writes on, a cached re-read is enough for conflicts that this
controller's own writes cause, and re-getting from the cache inside
`RetryOnConflict` is a common pattern. The live read is a choice that costs an
API call, not a requirement. The lab's
`TestStaleReadAfterWrite` shows the lag: with read-your-writes off, a read
right after a write can miss the object. The counts differ by host and by run,
so the test logs them and asserts no number. If the retries run out, the error
goes back to the workqueue, which runs Reconcile again.

### What Reconcile returns

The return value tells the workqueue what to do with the item next.

| Return | What the workqueue does next | In the lab |
|---|---|---|
| A non-nil error | Requeues with exponential backoff. The Result is ignored. | A failed read, Patch or Apply |
| `ctrl.Result{RequeueAfter: d}` | Requeues the item after `d`. | `secretMissing()`, with `d` of 5 seconds |
| `ctrl.Result{}` | Does not requeue. Waits for the next event a watch delivers. | A successful pass, and a Shelf already gone |
| `ctrl.Result{Requeue: true}` | Deprecated (since at least v0.21, still so in v0.25.3). Use `RequeueAfter`. | Not used |
| `reconcile.TerminalError(err)` | Stops requeuing. Counted in `controller_runtime_terminal_reconcile_errors_total`. | Not used |

An error is right when a later attempt can succeed. client-go's default
controller rate limiter is the larger of two limits. Per item, the delay grows
exponentially from 5 ms to 1000 s. Across all items, a bucket allows 10 per
second with a burst of 100. The limiter is in
[default_rate_limiters.go][l7]
at client-go v0.37.2. controller-runtime v0.25.3 applies both only with the
priority queue off. With the priority queue, which is on by default, a
controller gets the per-item limiter alone. Use `RequeueAfter` when the attempt did not fail and the
controller is waiting for something. Use `reconcile.TerminalError` when no retry
can help. The return types are in
[reconcile.go][l8]
at controller-runtime v0.25.3.

The planted bug is in the path where a Shelf names a Secret that does not exist
yet. Two files define `secretMissing`, and a build tag picks one:

```go
// secretMissing is what Reconcile returns when the Secret a Shelf names does
// not exist yet. Nothing watches Secrets, so the controller asks to be called
// again on its own.
func secretMissing() ctrl.Result { return ctrl.Result{RequeueAfter: 5 * time.Second} }
```

```go
// PLANTED BUG for the lab (build tag "bug"): the Shelf is marked not ready and
// Reconcile returns with no requeue. Nothing watches Secrets, so when the
// Secret appears nobody calls Reconcile again.
func secretMissing() ctrl.Result { return ctrl.Result{} }
```

The shipped version asks for another pass in five seconds. The buggy version
returns an empty Result, so Reconcile returns with nothing scheduled. The status
says `SecretMissing`, and that is the last thing the controller does for the
Shelf. No watch handler maps a Secret event to a Shelf, so when the Secret
arrives no event queues the Shelf, and nothing calls Reconcile again. Step 12 of the lab swaps in the
buggy build, and its secret-later test is meant to fail. Step 3 shows the same
test passing on the shipped build.

There are two fixes. The shipped one is `RequeueAfter`, which polls every five
seconds while the Secret is missing. The other is a watch on Secrets with
`handler.EnqueueRequestsFromMapFunc`, which maps each Secret to the Shelves that
name it. Back the map with a field index on `spec.isbnSecret`, registered on the
manager's cache, so the lookup does not list every Shelf. The watch wakes the
controller when the Secret appears. The lab does not run this fix. It is cited.

One more thing about Secrets. The controller reads a Secret with `r.Get`, which
goes through the manager's cached client. The first `Get` or `List` of a type
creates an informer for it, as the [cache post][cache-post] says, so the
controller does hold a namespace-wide Secret informer in `p11-14-apps`. That is
why its Role grants `list` and `watch` on Secrets, not only `get`. The informer
only feeds the cache. No handler turns its events into queue items, which is
why a new Secret queues no Shelf. It also means every Secret in the namespace
sits in the controller's memory, which matters when the namespace holds more
Secrets than the controller needs. To avoid that, read Secrets with
`mgr.GetAPIReader()`, or set
`client.Options{Cache: &client.CacheOptions{DisableFor: []client.Object{&corev1.Secret{}}}}`
on the manager, and accept one API call per read. A Secret in that cache is
still read only if it carries the opt-in label, as
[the confused-deputy section](#the-controller-as-a-confused-deputy) explains.

### Writing with server-side apply

The apply call in the first excerpt has three parts. `corev1ac.ConfigMap` builds
an apply configuration from `k8s.io/client-go/applyconfigurations`. `r.Apply`
sends it. `client.FieldOwner` names the field manager, `shelf-controller` here.
`client.ForceOwnership` takes the fields the controller sets even when another
manager set them first, so use it only on fields the controller owns. The
signature is in
[interfaces.go][l9]
at controller-runtime v0.25.3.

The Kubernetes docs give the controller rule. Send every field the controller
cares about, with no prior read and no resourceVersion, and force conflicts on
the fields the controller owns. The rule is in
[Using server-side apply in a controller][l10].
[Chapter 00.06][l11] quotes this rule.
This section does not repeat its lab. 00.06 handed the controller side over
to this chapter.

The rule says no prior read is needed to send the fields. It does not say
whose object you are writing to, and `ForceOwnership` settles every conflict in
the controller's favour. The next section is about that gap.

### The controller as a confused deputy

A confused deputy is a program that holds more authority than the person who
asks it for something, and uses its own authority for them. The Shelf
controller is one. Its Role reads Secrets and writes ConfigMaps in
`p11-14-apps`, and a person who may create Shelves has neither right. An
automated review found two flaws in the first version of this example. Both
were real, and the code, the tests and the lab now close them.

**The Secret.** `spec.isbnSecret` named any Secret in the namespace, and the
controller copied its `isbn` key into the Shelf's ConfigMap. Someone who could
create Shelves and read ConfigMaps, but not read Secrets, could name a Secret
and read that key from the ConfigMap. The controller's RBAC applied, and the
Secret's own did not.

**The ConfigMap.** The controller applied `<shelf>-shelf` with
`ForceOwnership` and no check. A Shelf named after an existing ConfigMap took
over the fields it set and added a controller owner reference to itself.
Deleting the Shelf then made the garbage collector delete a ConfigMap that
somebody else made. The receipt, `<shelf>-receipt`, was written the same way.

The fix for the Secret is an opt-in. The controller reads a Secret only if it
carries the label `lab.bookstore.example/shelf-input` with the value `true`,
and it checks the label before it looks at the data:

```go
	if sec.Labels[InputLabel] != "true" {
		return "", inputsRefused, nil
	}
	return string(sec.Data["isbn"]), inputsOK, nil
```

Any other Secret gives `Ready=False`, the reason `SecretNotAllowed`, a message
that names the Secret and the label, and no write. The Shelf is checked again
after `RetryAfter` (30 s by default), so it recovers when the Secret's owner
adds the label. The reasons `SecretMissing` and `SecretNotAllowed` tell a
Shelf's author whether a Secret of that name exists. A name is not a value,
and the lab accepts that; a stricter controller would give one reason for
both. A refusal writes nothing, and it does not remove a ConfigMap that an
earlier pass made.

Copying Secret data into a ConfigMap is acceptable here only because the lab
value is a public ISBN. Anyone who may read ConfigMaps can read the copy, so
do not copy a credential this way.

The fix for the ConfigMap is to read before writing. `writeConfigMap` reads the
object from the API server, not the cache, because a cache that is behind
shows "not found" for a ConfigMap that is already there. An object that does
not exist is created. One with a controller owner reference to this Shelf
(`metav1.IsControlledBy`) is applied with `ForceOwnership`, as before. Any
other is left alone, and the Shelf reports `Ready=False` with the reason
`ConfigMapConflict` and a message that names the ConfigMap.

Between the read and the write, someone else could act. For a ConfigMap that
does not exist, `Create` is refused with AlreadyExists if the name was taken
since the read, and the next pass reports the conflict. For one the Shelf
controls, the apply carries the `resourceVersion` that was read. If the object
changed, or was deleted and replaced by another of the same name, the API
server answers 409 and the controller reads again. The server-side apply page
says only that a `resourceVersion` does not have to be specified, and does not
say what the server does when one is given.
`TestApplyWithAStaleResourceVersionIsRefused` shows what this API server does
with one, and `TestWriteConfigMapRefusesAConfigMapReplacedAfterTheRead` checks
that `writeConfigMap` sends it. The receipt follows the rule in the finalizer
section: a generated name and a UID label, so no other ConfigMap can block it
or be touched by it.

A Role cannot do this work. Its rules match API group, resource, verb and name,
and not labels. `resourceNames` limits `get` to the names it lists, and it
limits `list` and `watch` only when the client sends a matching
`metadata.name` field selector, as the [RBAC reference][rbac-ref] says. The
controller's cache lists every Secret in the namespace, so a `resourceNames`
rule would refuse it, and the author of a Shelf chooses the name, not the Role.

Two stronger designs are cited, not run. A Shelf could reference only Secrets
that the controller itself creates, so it never reads anyone else's. Or a
[ValidatingAdmissionPolicy][vap] could refuse a Shelf whose author may not
`get` the named Secret: its CEL expressions have an `authorizer` variable for
the user who makes the request. That check runs when the Shelf is admitted, and
not again when permissions change.

The lab shows both refusals on a kind cluster, where the garbage collector
runs. Step 12b names an unlabelled Secret. Step 12c names a Shelf after a
ConfigMap that someone else made, and makes a second one with the receipt's
old name, deletes the Shelf, and checks that both are still there. The envtest
tests in step 3 cover the same cases without a cluster. For the background, see
[Part 05 ch.01](../05-security/01-authn-authz-rbac.md) on what a Role can grant
and limit, and [Part 00
ch.06](../00-foundations/06-declarative-api-model.md#two-managers-one-field) on
field managers and forced conflicts.

### Not waking yourself up

A controller that watches what it also writes can loop on its own updates. Two
settings in `SetupWithManager` keep this one quiet, and a third sets its
concurrency.

- `builder.WithPredicates(predicate.GenerationChangedPredicate{})` on `For`. A
  status write does not change `metadata.generation`, so the controller's own
  status update does not queue another Reconcile. A spec change does.
- `Owns(&corev1.ConfigMap{})`. An edit to the ConfigMap, by hand or by another
  tool, queues the owning Shelf. That is how drift wakes the controller.
- `MaxConcurrentReconciles`, set from `r.Workers` and never below 1. The lab
  runs one worker, so one Shelf is reconciled at a time. The metric
  `controller_runtime_max_concurrent_reconciles` reports the value.

More workers means more parallel writes to the same API server. Raise the
number when `workqueue_depth` stays high under load, and check it again after
the change.

## Stale caches, leader election and running at scale

A controller reads from a local cache and writes to the API server. Most of
the time the two agree. This section covers the times they do not, the
Kubernetes 1.36 change that guards against one kind of stale read, and the
knobs and metrics that show a controller running well at scale. Every claim
below comes from the Shelf controller's lab run, or from the source named
next to it.

### Why a controller acts on old data

A controller's informer is a list followed by a watch. Each change reaches the
cache after the API server has committed it, so the cache always trails the
server by some amount. A reconcile that creates an object and then reads it
back from the cache can miss the object it just wrote.

Step 3 of the lab measures this. The unit tests run against a real API server,
and one test creates an object and then reads it 300 times, three ways: from
the cache with read-your-writes off, from the cache with it on, and straight
from the API server. In the recorded run the cache with the option off missed
the object in 10 of the 300 reads. With the option on it missed 0 times, and a
direct read never missed. The option only covers writes made by the same
client, so it does not hide changes that another client makes. The first draft
of the test wrote with one client and read with another, and it still missed
reads with the option on.

The count changes from run to run. Across ten runner runs it was 7, 14, 29,
16, 19, 19, 26, 20, 18 and 10, and the last one is the recorded run. A
development run of an earlier revision on a Mac gave 56. That run is not
committed, so the recorded run is the one the chapter quotes.

### What 1.36 changed

The Kubernetes blog post of 2026-04-28, "Kubernetes v1.36: Staleness
Mitigation and Observability for Controllers" by Michael Aspinwall (Google),
describes the problem and the fix:
[the post][blog136]. Staleness means a controller acts on an outdated view of
the world. The post gives three examples: it acts on the wrong state, it does
not act when it should, or it acts too late.

The 1.36 change has four parts:

- client-go gained the `AtomicFIFO` feature gate. A batch such as the initial
  list is applied to the queue atomically. It also added
  `LastStoreSyncResourceVersion()` to the Store interface, which returns the
  latest resource version the cache has seen.
- kube-controller-manager uses that value in four controllers: DaemonSet,
  StatefulSet, ReplicaSet and Job. All four act on Pods. The mitigation is on
  by default. Each controller has its own gate, named
  `StaleControllerConsistency<Type>`, for example
  `StaleControllerConsistencyDaemonSet`, which you can set to `false`.
- The rule is simple. If the cache's latest resource version is lower than
  the resource version the controller itself wrote for the object, the
  controller does not act on that object. It skips the sync and retries
  later.
- client-go ships a `ConsistencyStore` with `WroteAt`, `EnsureReady` and
  `Clear` for people who write their own informers. The ReplicaSet controller
  is the worked example in the post.

The [feature gates page][gates] shows the stages. `AtomicFIFO` and
`UnlockWhileProcessingFIFO` were Beta and on in 1.36. The four per-controller
gates were Beta and on from 1.36. `StaleControllerConsistencyHPA` was Beta
and on from 1.37. So the mitigation landed in 1.36 for four controllers, and
1.37 added the HPA controller.

The [KEP 5647][kep] page is the design record. It lists an umbrella gate,
`StaleControllerConsistency`, targeted at Beta in v1.37, and a gate named
`MonitorInformerStaleness`. The feature gates page does not list
`MonitorInformerStaleness`, so this chapter does not teach it. Use the gates
page as the reference for what a cluster runs.

Step 13b of the lab reads the mitigation from kube-controller-manager on the
1.37.0 node. It scrapes the secure metrics port from inside the node
container, with the token of the `metrics-reader` ServiceAccount that step 9
authorised for `/metrics`. In the recorded output every gate reads `BETA` and
`1`: `AtomicFIFO`, `UnlockWhileProcessingFIFO` and the five
`StaleControllerConsistency` gates for DaemonSet, HPA, Job, ReplicaSet and
StatefulSet. The ReplicaSet controller had skipped 4 syncs and no other
controller printed a skip counter. Which controllers show a counter, and how
many skips, changes from run to run.

Two metric names differ from the post. Step 13b says which.

### Read-your-writes in controller-runtime

The blog says SIG API Machinery is working with controller-runtime to give
every controller read-your-own-writes. The version this chapter uses,
[controller-runtime v0.25.3][crt-client], already has the option. It is set
with `client.CacheOptions.EnableReadYourWritesConsistency`. The source calls
it "an experimental feature" and it defaults to `false`. When it is on, a read
from the cache waits until the cache has seen every write that started before
the read. A list waits for pending writes to that kind.

Three limits matter when you turn it on:

- A single read can opt out with `client.DisableReadYourWritesConsistency`.
- It does not work for a resource that has more than one namespace configured.
- The time spent waiting shows up in the histogram
  `controller_runtime_client_consistency_wait_duration_seconds`. The lab
  controller turns the option on (its `--read-your-writes` flag defaults to
  true), and step 13 shows 26 successful waits on `get` in that histogram.

A waiting read costs latency, so the option suits reads right after a write
of the same object. It does not suit every read in a reconciler. Measure the
histogram before you enable it on a busy controller.

### Leader election with Leases

Leader election in controller-runtime uses a Lease from the
`coordination.k8s.io/v1` API group. The
[Lease concept page][leases] describes the object. The defaults in the
[manager source][crt-mgr] are a 15 s lease duration, a 10 s renew deadline and
a 2 s retry period. Control-plane components use the same mechanism. See
[the control plane deep dive](../00-foundations/04-control-plane-deep-dive.md)
and [HA control plane and etcd](08-ha-control-plane-and-etcd.md).

Step 14 runs two replicas of the Shelf controller and one Lease. The Lease
reports `leaseDurationSeconds=15`. The step then deletes the leader Pod twice,
once with each setting of `--release-on-cancel`:

| `--release-on-cancel` | Time until the standby led | Why |
|---|---|---|
| `true` | under 1 s (one run) | The leader gave the Lease up as it shut down |
| `false` (the controller-runtime default) | 15 s | The Lease had to run out |

The run saw under 1 s once. The code allows up to 4.4 s here, one standby
poll. See [lease timing](#lease-timing-three-numbers-and-what-each-trades).

The Pod was deleted with a normal delete, so the leader got SIGTERM and exited
cleanly. This was not a SIGKILL. The 15 s is the cost of a clean exit that does
not release the Lease. A process that dies without releasing it waits the same
way, because only expiry frees the Lease. The lab did not run that case, so the
chapter does not measure it. A first attempt used `--grace-period=0 --force`
and still measured 1 s, because the kubelet sends SIGTERM first. That is a
forced delete, not a crash.

Set `--release-on-cancel` deliberately. Leave it off and a rolling update
waits for the old leader's Lease to run out. Turn it on and the handover is
quick, as long as the process exits right after the manager stops. Shorter
lease numbers make a faster handover and cost more renewals, which are API
writes. The renew deadline has to stay below the lease duration.

The metric `leader_election_master_status` shows which replica holds the
Lease. Step 13 recorded it at `1` for the replica that was scraped.

### Lease timing: three numbers and what each trades

The Shelf controller sets the three numbers with the flags
`--lease-duration`, `--renew-deadline` and `--retry-period`
([main.go][shelf-main]). Step 14 ran the defaults, 15 s, 10 s and 2 s, and
never varied any of them. Everything below comes from the client-go v0.37.2
and controller-runtime v0.25.3 source and from the Kubernetes docs, as of
2026-12-21. None of it is measured.

| Number | A larger value | A smaller value |
|---|---|---|
| `LeaseDuration` | Slower takeover, more slack | Faster takeover, less slack |
| `RenewDeadline` | Leader retries for longer | Leader gives up sooner |
| `RetryPeriod` | Fewer writes, slower takeover | More writes, faster takeover |

- **Lease duration** is how long a standby waits after the last change it
  saw before it may take over ([client-go][cgo-le]). The holder stores the
  value in the Lease in whole seconds. A standby therefore waits the full
  duration when the leader leaves without releasing, as step 14 shows for a
  clean exit with release off. A real crash is not run here.
- **Renew deadline** is how long the leader keeps retrying a renewal before
  it gives up. When it gives up, controller-runtime reports "leader election
  lost" and the process exits ([internal.go][crt-mgr]). So a slow API shows
  as Pod restarts and a rising `leaseTransitions`, not as a leader that
  stays on quietly. The renew loop is sliding, so each attempt window opens
  one `RetryPeriod` after the last success. Measured from that success,
  the leader gives up after `RetryPeriod` plus `RenewDeadline`, 12 s at the
  defaults. A standby may act no earlier than `LeaseDuration`, 15 s, after
  it saw that renew. With release on cancel off, the margin is
  `LeaseDuration` minus `RetryPeriod` minus `RenewDeadline`, 3 s at the
  defaults, minus the time the renew request took, and it grows with the
  standby's polling. With `--release-on-cancel=true`, which is the lab's
  default, the 3 s margin does not apply. The leader first tries to release
  the Lease for up to one `RenewDeadline` while its controllers still run.
  The worst-case exit is `RetryPeriod` plus two `RenewDeadline`s, 22 s at
  the defaults. That is 7 s after a standby may act, and a release that
  succeeds lets the standby act at its next poll. The client-go
  `ReleaseOnCancel` comment warns about this. All of this is arithmetic from
  the code, not run. The [kube-controller-manager reference][kcm-ref] words
  this flag differently. This chapter follows the client-go comment and the
  code.
- **Retry period** sets how often the leader renews. Each renewal is one
  Lease update, so the leader writes at most 43,200 Lease updates a day at
  2 s, by arithmetic. The loop is sliding, so the real period is the retry
  period plus the request time. A standby polls on a jittered period,
  between 2.0 and 4.4 s at the defaults ([client-go][cgo-le]). Inside the
  renew deadline the leader gets about 5 tries at the defaults (10 s over
  2 s).

client-go refuses a configuration unless the lease duration is above the
renew deadline and the renew deadline is above 1.2 times the retry period
([client-go][cgo-le]). Its package comment says the ratio of lease duration
to renew deadline approximates how much clock-rate difference a pair of
replicas tolerates. Its example, 60 s and 30 s, tolerates nodes that run
twice as fast.

Step 14 is one run. The Lease reported `leaseDurationSeconds=15`. The
transcript prints `... after 0 s` with release on cancel and `... after 15 s`
without it. Each is one sample, printed in whole seconds, so the 0 s means
under half a second. A release writes an empty holder with a duration of 1 s,
so the standby takes over at its next poll. The interval between a standby's
polls is 2.0 to 4.4 s at the defaults, so a release is picked up between 0
and 4.4 s later. One 0 s reading is therefore possible, but it is not a
bound. The run does not measure the poll. The 15 s on expiry is the lease
duration plus the standby's polling, again one sample.

A standby judges expiry by the duration the holder wrote into the Lease, so a
new lease duration reaches the standbys only once a replica that runs it
holds the Lease. client-go advises raising the retry period and the lease
duration until the rate of leader transitions is stable and acceptably low.
While you do that, watch `.spec.leaseTransitions` and the
`leader_election_master_status` metric from step 13. The CloudNativePG
primary in
[08.07](../08-day-2-operations/07-database-recovery-with-cloudnativepg.md)
has the same three defaults, plus a released-lease duration of 1 s.

A Lease is not a fence. A holder that pauses past its lease can still write
when it wakes up. Section 6 of
[11.08](08-ha-control-plane-and-etcd.md#6-component-leader-election-the-lease)
explains the 409 guard on the write, so it is not repeated here. The pause
drill, a fencing token and the history checker are in
[11.16](16-partitions-pauses-and-fencing.md).
The fencing-token idea is in
[Martin Kleppmann's 2016 article][kleppmann]. No setting of the three numbers
changes any of this.

Other mechanisms change who leads or how a component exits, not these
numbers: coordinated leader election (Beta since 1.33, off by default) and
the alpha gates `ControllerManagerReleaseLeaderElectionLockOnExit` (1.36)
and `LeaderElectionRecovery` (1.38, newer than this guide's 1.37 cluster).
All of these are cited, not run. The control-plane drills in
[19.05](../19-running-kubernetes-yourself/05-control-plane-failure-drills.md)
show the same Lease timing on the scheduler and the controller manager.

### Informer memory, client limits and watch-list

An informer caches every object it watches, so the cheapest informer is the
one with the smallest scope. Set `cache.Options` `DefaultNamespaces` to the
namespaces the controller serves, and give its ServiceAccount a Role in those
namespaces only. The controller then lists and watches only those namespaces.
In the recorded run the controller used 50 MiB resident (step 13). The
[API priority and fairness chapter](03-api-priority-and-fairness.md) covers
how the API server limits what a client may send.

Client-side limits are a separate setting, and the defaults differ:

- controller-runtime's `GetConfig` returns a `rest.Config` with client-side
  rate limiting disabled, QPS -1. The source comment says this is because
  controllers can rely on API priority and fairness. Set QPS to zero or more
  to turn the limit back on, and see the
  [config source][crt-config].
- client-go's own default, when a `rest.Config` leaves QPS and burst at zero,
  is QPS 5 and burst 10, per the [client-go config source][cgo-config].
- client-go retries a request up to 10 times by default when the server
  answers 429 or sends `Retry-After`, per the
  [client-go request source][cgo-req].

A controller that sends a lot of writes and reads needs both halves: a
server-side budget from priority and fairness, and a client that backs off
when it hits it. The [performance chapter](09-performance-and-scalability.md)
covers how to size these limits against load.

The informer can also avoid a full list in memory. The [streaming list
semantics][streaming] describe the change. A watch with
`sendInitialEvents=true`, `allowWatchBookmarks=true` and
`resourceVersionMatch=NotOlderThan` sends the existing objects as ADDED
events, then a BOOKMARK that carries the resource version the initial state
was synced to. The server side is WatchList, Beta from 1.34 to 1.37 and
Stable in 1.38. The client side is WatchListClient, Beta from 1.35 to 1.37
and Stable in 1.38. On the 1.37 target both are Beta and on by default.

Step 16 shows the events a client sees. The `shelfctl watch` tool, a client-go
program, watched the Shelf while the step applied and deleted it. The
existing object came first as ADDED, then a BOOKMARK carrying
`k8s.io/initial-events-end=true` marked the end of the initial state, and the
live changes followed.

### The metrics to watch

The [kubebuilder metrics reference][kb-metrics] lists the names that
controller-runtime exports. The lab scrapes the Shelf controller's secure
metrics endpoint through a port-forward in step 13. The endpoint is TLS and
checks a bearer token. A request with no token gets 401 (a deliberate step),
and a request with the `metrics-reader` token gets the data. The `-k` flag
appears because the port-forward is on loopback and the certificate is
self-signed. Do not use `-k` against a real endpoint. A cluster scrape would
use a ServiceMonitor that sends the ServiceAccount token and trusts the
serving CA.

The families that matter for a controller, with the names the transcript
shows:

- `controller_runtime_reconcile_total{result=...}` counts reconciles by
  result, and `controller_runtime_reconcile_errors_total` counts failures.
  `controller_runtime_reconcile_time_seconds` is the duration histogram.
- `controller_runtime_active_workers` and
  `controller_runtime_max_concurrent_reconciles` show how many workers are
  busy and how many exist.
- `workqueue_depth`, `workqueue_adds_total`, `workqueue_retries_total`,
  `workqueue_longest_running_processor_seconds` and
  `workqueue_unfinished_work_seconds` describe the queue.
- `leader_election_master_status` is 1 on the replica that leads.
- `rest_client_requests_total` counts the controller's own API calls.

Read `workqueue_depth` by its `priority` label. In controller-runtime v0.25.3
the work queue is a priority queue, and the lab shows priorities -100 and 0. In
the recorded run the Shelf controller had 14 successful reconciles, 3
`requeue_after` (the Secret that did not exist yet, the Secret that had not
opted in, and the ConfigMap conflict), no errors and 3 retries, which are
those same requeues (step 13 says why). It had 50 MiB resident, and its log
held no error lines.

Two shapes help you tell a problem from normal load. The lab did not produce
either failure on purpose, so treat these as the shapes to look for, not as
measured thresholds:

- A stuck reconcile. `workqueue_longest_running_processor_seconds` and
  `workqueue_unfinished_work_seconds` keep rising.
  `controller_runtime_active_workers` sits at
  `controller_runtime_max_concurrent_reconciles`, and
  `controller_runtime_reconcile_total` stops moving. Some workers are blocked
  and the queue behind them grows.
- A hot loop. `controller_runtime_reconcile_total` and `workqueue_adds_total`
  climb fast with no change to any spec, with `result="requeue_after"` or
  `result="error"` growing, while each reconcile finishes quickly. The
  controller is busy and does nothing useful. `workqueue_retries_total`
  climbing with errors points at the same loop.

Write the alert rules for these shapes as described in
[platform alerting and Prometheus at scale][ch-06-08], and set their
thresholds from your own baseline.

## Testing a controller: four layers

A controller is tested at four layers, and each layer sees a different kind
of mistake. The layers are listed from the cheapest to the most realistic:

- **envtest** starts a real kube-apiserver and etcd inside a test process.
  It checks reconcile logic against an API server.
- **kubeconform** checks manifests and custom resources against JSON
  schemas. It needs no cluster.
- **Chainsaw** applies objects to a real cluster and asserts on what the
  running controller wrote back.
- **The upgrade test** installs the old controller, creates objects with it,
  swaps in the new image and checks that nothing was recreated.

The sections below take each layer in turn, then a table of what each one
sees. How these checks run in a pipeline is covered in
[07.03](../07-delivery/03-cicd-pipeline.md).

### envtest: a real API server, no kubelet

[Part 11 ch.02](02-operator-development.md) teaches the basics of envtest,
including `setup-envtest` and what it lacks. This section keeps what is new
here: the tests that prove the controller's properties, the stale-read test
and the darwin-arm64 index check.

envtest runs a real kube-apiserver and etcd, and nothing else. A test can
create, update, patch and delete objects, and the API server applies its
validation and its defaults. It cannot show what a kubelet or the garbage
collector would do: no Pod is scheduled, no container starts, and no owner
is cleaned up after its parent is deleted. Anything that depends on those
belongs to the Chainsaw layer below.

Install the tool at its tag, as the lab does:
`go install sigs.k8s.io/controller-runtime/tools/setup-envtest@v0.25.3`. The
tag is `tools/setup-envtest/v0.25.3`, and its go.mod says `go 1.26.0`.
setup-envtest downloads the binaries from the [envtest index][envtest-index]
and checks each tarball against the SHA-512 in that index.

The index lists the release [envtest-v1.37.0][envtest-rel] (2026-08-27), which
has darwin-arm64, darwin-amd64, linux-amd64, linux-arm64 and more. The lab
pins the SHA-512 of the linux-amd64 tarball to `1d1c4536...` and the
darwin-arm64 tarball to `fb38cfac...`. The full values are in the release's
`.sha512` assets.

Step 2 of the lab runs `setup-envtest list --os darwin --arch arm64`, and the
list starts with v1.37.0. So a Mac can run envtest against Kubernetes 1.37. The
script then reads the index's SHA-512 for the tarball of the host it runs
on, which was a Linux amd64 runner in the recording, and compares that string
with the pin. setup-envtest then downloads the tarball and checks it against
the index. The script does not hash the tarball itself.

On a Mac, set `KUBEBUILDER_ASSETS` with
`export KUBEBUILDER_ASSETS=$(setup-envtest use 1.37.0 -p path)` before
running the tests. The committed recording is the linux-amd64 run. An
earlier revision of the script also ran the unit tests once on an Apple
Silicon Mac as a development run that is not committed, so the chapter has no
Mac transcript. Its cache-miss count differs from the recording, and the last
test below shows why.

Step 3 runs the unit tests against the API server that envtest starts. The
package has thirteen tests. Each one proves a different property of the
controller:

- `TestReconcileOwnsAConfigMap` creates a Shelf and checks that the ConfigMap
  it owns carries the title, the ISBN and the controller version, and that
  `observedGeneration` equals `generation`.
- `TestSecretArrivesLater` checks that the Shelf reports `Ready=False` with
  reason `SecretMissing` while its Secret is absent, and `Ready=True` once the
  test creates the Secret. This is the test that catches the planted bug.
- `TestLevelTriggeredAndIdempotent` changes the ConfigMap by hand, checks that
  the controller repairs it, and then checks that neither object's
  resourceVersion moves over two seconds. A converged controller does not
  write.
- `TestFinalizerRunsBeforeDelete` checks that the finalizer is present while
  the Shelf lives, and that after the delete the Shelf is gone and the receipt
  the finalizer wrote is there.
- `TestUnlabelledSecretIsRefused` names a Secret without the opt-in label. The
  Shelf must report `Ready=False` with the reason `SecretNotAllowed`, no
  ConfigMap in the namespace may hold the Secret's value, and adding the label
  must make the Shelf ready.
- `TestForeignConfigMapIsNotTakenOver` makes a ConfigMap named
  `dune-shelf` first. The Shelf must report `ConfigMapConflict`, the
  ConfigMap must keep its resourceVersion and data and have no owner
  reference, and deleting the Shelf must complete and leave it in place.
  `TestConflictClearsWhenTheOtherConfigMapGoes` checks that the Shelf then
  becomes ready on its own.
- `TestReceiptNameCollisionDoesNotBlockDeletion` makes an immutable
  ConfigMap named `dune-receipt`. The Shelf's deletion must complete, that
  ConfigMap must be untouched, and one generated receipt must carry the
  Shelf's UID. `TestFinalizeIsIdempotent` starts with a receipt that an
  earlier pass wrote, and checks that no second one is made.
  `TestFinalizerClearsInATerminatingNamespace` deletes the namespace and then
  the Shelf. The Shelf must go, with no receipt, because the API server
  refuses the create.
- `TestWriteConfigMapRefusesAConfigMapReplacedAfterTheRead` calls
  `writeConfigMap` with an API reader that, right after its read, deletes the
  Shelf's ConfigMap and makes another with the same name. The write must fail
  with 409 and leave the new ConfigMap as it was made. A second case makes the
  name taken after a read that found nothing, and the create must fail with
  AlreadyExists. Without the `resourceVersion` line in `writeConfigMap`, the
  first case fails.
- `TestApplyWithAStaleResourceVersionIsRefused` shows the API server's side:
  it deletes a ConfigMap and makes another with the same name, then applies
  with the old resourceVersion. The server must answer 409 and leave the new
  one alone. It does not call `writeConfigMap`.
- `TestStaleReadAfterWrite` counts reads made straight after a write that
  returned NotFound. In the recorded run, 10 of 300 reads missed with
  `EnableReadYourWritesConsistency` off, and none missed with it on or with a
  direct read. The option is experimental and off by default in
  [controller-runtime v0.25.3][cr-client].
  The miss counts change by host and by run.

### Catching the planted bug in a unit test

The lab carries a bug behind the build tag `bug`. With the tag, the controller
never notices a Secret that arrives after the Shelf. A test that fails on it
is the point of the test, so step 4 is deliberate. It runs only
`TestSecretArrivesLater` with `-tags bug`. The test waits 20 s for
`Ready=True` and fails with the Shelf still at `Ready=False` and the reason
`SecretMissing`. Without the tag, the same test passes in step 3. The test
creates the Secret after the Shelf, which is the order that exposes the bug.

### kubeconform and kubectl-validate: the manifest gate

[kubeconform v0.8.0](https://github.com/yannh/kubeconform) (2026-06-04)
checks manifests against JSON schemas without a cluster. The lab checks
against Kubernetes 1.37.2. The `default` schema location reads the schemas in
[yannh/kubernetes-json-schema](https://github.com/yannh/kubernetes-json-schema),
which has the v1.37.2 set. A second `-schema-location` that ends in `.json` is
a template, and the README lists its variables. The lab uses one for the
custom resource, with a schema generated from the CRD by `cmd/crd2schema`.
That generator closes the objects with `additionalProperties: false`, so
`-strict` rejects a field nobody defined.

Step 5 runs it twice. The first run checks the controller's manifest and a
valid Shelf: 15 resources in two files, and all 15 are valid. The second run
is deliberate. It gives kubeconform two bad files and it exits 1. A Deployment
with `replicas: "two"` fails with `got string, want null or integer`. A Shelf
fails three ways: it has no `title`, its `isbnSecret` does not match the name
pattern, and it carries an additional property, the misspelt `titel`. The
misspelt field is rejected only because the generated schema is closed.

[kubectl-validate](https://github.com/kubernetes-sigs/kubectl-validate/releases)
is the other option in this space. Its latest release is v0.0.4 (2024-05-29).
The lab cites it and does not run it.

### Chainsaw: tests against a cluster

[Chainsaw v0.2.15](https://kyverno.github.io/chainsaw/latest/) (2026-05-06)
runs a test as a list of steps against a real cluster. The lab's tests use
the `apply`, `assert`, `patch` and `script` operations. An assert file is an
assertion tree. A key in parentheses is a JMESPath expression, so
`(conditions[?type == 'Ready'])` selects the Ready condition from a list. An
expression that compares `status` with `metadata`, such as
`(status.observedGeneration == metadata.generation): true`, sits at the top
of the file, beside `status:`. The first draft of the reconcile assert put it
inside `status:`, where it is evaluated against `status` and cannot see
`metadata`, and the assert failed. That first run was not committed.

Two flags matter for longer runs. `--assert-timeout` defaults to 30 s, and
`--exec-timeout` defaults to 5 s, so the upgrade test sets its own 120 s
timeout on the script step. `--skip-delete` keeps what a failed test created,
so the objects can be read afterwards. `spec.namespace` runs a test in a
namespace that already exists. The flags are in the
[chainsaw test reference][cs-test].

The lab runs three tests, in steps 10 to 12:

- `reconcile` creates a Secret and a Shelf and asserts that the Shelf is Ready
  and owns the ConfigMap. It then patches the ConfigMap by hand and asserts
  that the controller put the data back.
- `secret-later` creates a Shelf before its Secret and asserts that the Shelf
  says `SecretMissing`. It then creates the Secret and asserts that the Shelf
  becomes Ready with no other change. This is the test that catches the
  planted bug.
- `upgrade`, described below.

With the v2 controller, `reconcile` and `secret-later` pass (step 11). Step 12
is deliberate. It swaps in the `v2-bug` image, which has the planted bug, and
runs `secret-later` again with `--assert-timeout 20s --skip-delete`. After the
20 s timeout the assert fails with
`status.(conditions[?type == 'Ready'])[0].status: Invalid value: "False":
Expected value: "True"`: the Ready condition is still `"False"` after the
timeout. `kubectl get shelf emma` then shows `SecretMissing`, and nothing will
change it. Back on v2, the same test passes.

### The upgrade test

The upgrade test is a Chainsaw test with two images. The old controller, built
with `-tags v1`, ignores the Secret. In step 1 the test creates a Secret and a
Shelf, and it asserts that the old controller wrote the ConfigMap with
`controller: v1`. In step 2 it runs a script that replaces the image with v2,
waits for the rollout, waits for the ConfigMap's `controller` key to read `v2`,
and compares the ConfigMap's UID and the Shelf's `observedGeneration` before
and after. Step 10 of the lab runs it, and both pairs of values are equal: the
UID is the same before and after, so the swap did not recreate the ConfigMap,
and `observedGeneration` is still 1 because the Shelf's spec did not change.

The v2 controller adopted the objects the old one made. It did not recreate
them. The test does not cover a CRD version change, which is the subject of
chapter [11.13](13-crd-validation-versions-and-storage-migration.md), and it does not cover a downgrade.

### Which layer sees what

| Layer | Sees | Does not see |
|---|---|---|
| envtest | Reconcile logic against a real API server: validation, defaults, finalizers, owner references, read-your-writes lag, and whether a converged controller writes again | Pods, the kubelet, the garbage collector and the network |
| kubeconform | Field names and types in manifests and CRD schemas, offline, before anything is applied | What the controller does with a valid object |
| Chainsaw | A running controller in a cluster: the status and the objects it writes, and failures such as a Secret that never arrives | Upgrades and downgrades, unless a test performs them |
| Upgrade test | An object made by the old controller, kept through an image swap without a recreate | A CRD version change (chapter [11.13](13-crd-validation-versions-and-storage-migration.md)) and a downgrade |
| None of them | Behaviour under sustained load, and a downgrade to an older image | Anything outside the cases the tests write down |

## Client tooling

A controller reconciles objects. A client tool reads and writes them once, or
watches them for a while. Platform work often needs the second kind, and a
small program is cheaper than a controller when nothing has to stay converged.

### A client-go program

The lab's `cmd/shelfctl` is a client-go program built on client-go v0.37.2. It
uses the same libraries as the controller, with a few differences that matter
for a tool:

- **Configuration.** `cmd/shelfctl` loads its configuration through
  clientcmd's default loading rules: `$KUBECONFIG`, then `~/.kube/config`, and
  with no kubeconfig at all the loader falls back to the in-cluster
  configuration. A comment in the code names `rest.InClusterConfig` for a
  tool that runs in a Pod; the program does not call it.
- **Rate limits.** The tool sets `cfg.QPS` to 20 and `cfg.Burst` to 40. When
  a `rest.Config` leaves them at zero, client-go uses 5 and 10 (see the
  [client-go config source][cgo-config]).
- **Clients.** A dynamic client reads and writes the Shelf CRD. A typed
  clientset lists ConfigMaps.
- **Watch.** The watch is a streaming list: `SendInitialEvents`,
  `ResourceVersionMatch` set to `NotOlderThan`, and `AllowWatchBookmarks`.
  The server sends ADDED for each existing object, then one BOOKMARK
  annotated `k8s.io/initial-events-end=true`, and then the live changes. The
  [streaming list section][streaming] of the API concepts page describes it.
- **Apply.** The tool sends a server-side apply with `types.ApplyPatchType`,
  `FieldManager` set to `shelfctl` and `Force` set to true. Each write
  declares the fields the tool owns, and the server records them under that
  manager.

A tool still has to handle two responses. A write that conflicts with another
manager, or carries a stale resourceVersion, returns 409 Conflict (step 15
shows one). A request that is rate limited returns 429, and client-go retries
it up to 10 times by default.

Step 16 applies a Shelf with `shelfctl apply`, watches with `shelfctl watch`,
applies again, lists, and reads the managed fields. The tool's apply appears
as its own manager, `shelfctl Apply`, beside the controller's `Update`
entries. That separation is what lets the tool and the controller share one
object without fighting over it.

### The same task in Python

The same tool exists in Python, built on the
[kubernetes Python client 37.0.3][py-client] (2026-11-18). Its requirements
file is generated with `uv pip compile --generate-hashes`. It has 1,143 hash
lines for 27 packages, because each package lists a hash for every wheel and
source file it ships. Step 6 installs it with `pip install --require-hashes`,
so pip refuses any download whose hash is not in the file.

The Python tool loads a kubeconfig with `config.load_kube_config`. Inside a Pod
you would swap that call for `config.load_incluster_config`; the tool does not
do it. It reads the CRD through
`CustomObjectsApi`, and it watches with `watch.Watch().stream`. Its apply is
`patch_namespaced_custom_object` with `field_manager="shelfctl-py"`,
`force=True` and `_content_type="application/apply-patch+yaml"`, which sends
the same server-side apply as the Go tool. Step 17 runs it. Both tools then
show as managers of the same Shelf, and the Python watch prints the same ADDED
event for the existing object.

### When a script is enough

A script is enough when a human runs it once, or when a job runs to completion
and a retry from outside is acceptable. A controller is needed when an object
must keep matching a spec after the script has exited. The reconcile tests
above show what that means in practice: the drift repair and the Secret that
arrives later are both events a script never sees.

The 409 and 429 handling in the tool applies to a script as well. A script
that writes must expect a conflict, and it must back off on a 429 response.

kubectl plugins extend `kubectl` with a new subcommand. They are documented in
[Extend kubectl with plugins][kubectl-plugins], and [krew][krew] is a plugin
manager for them. This
section cites both and does not build a plugin.

## Hands-on: a controller, tested two ways

The example is a small controller for a `Shelf` custom resource. A Shelf
names a book by ISBN and title, and the controller writes a ConfigMap for
it, reads a Secret it may not find yet, and reports `Ready` on the Shelf's
status. The code lives in `examples/controller-engineering/`, and it is the
example's own Go module. It is not a Kubebuilder scaffold: there is no code
generation, and the deep copy goes through JSON. The scaffold is in
[11.02](02-operator-development.md).

The lab has two parts. Part A needs no cluster. It runs the unit tests
against a real API server and etcd that `setup-envtest` starts on the
machine, and it checks the manifests offline. Part B runs the controller in
a kind cluster. Part A comes first, and Part B follows it.

**Run it with its script.** The blocks below show what
[labs/11-14.sh](../examples/security-lab/labs/11-14.sh) runs, so do not paste
them as they stand.

The lab is `examples/security-lab/labs/11-14.sh`. Its recorded output is in
`examples/security-lab/evidence/11-14.txt`. Each step below quotes that
recording. Lines the script trimmed are marked `# ...`.

### Lab header

- **Tier:** A (kind). The job ran with cluster `none`, so the transcript
  header reads "a kind cluster of 0 nodes". The script made its own cluster,
  `p11-14-ctl`, for Part B.
- **Versions:** Go 1.26.12, controller-runtime v0.25.3, k8s.io v0.37.2,
  kind v0.33.0 with the node image `kindest/node:v1.37.0` pinned by digest,
  kubectl v1.37.2, Chainsaw v0.2.15, kubeconform v0.8.0, setup-envtest
  v0.25.3 with envtest 1.37.0, and Python 3.14.4 with `kubernetes` 37.0.3.
- **Where it ran:** a GitHub-hosted runner, Ubuntu 26.04.1, 4 vCPU, about
  15 GiB of memory, Docker 29.4.2. The run is
  [the Actions run][run-url].
  The transcript header says "Runner recording". The recorded run is
  attempt 1.
- **How to run it:** from a clone of the repository, on a machine you own,
  with Docker, kubectl, curl and python3 (with the `venv` module) installed,
  run
  `bash full-guide/examples/security-lab/labs/11-14.sh`. The script refuses a
  remote Docker engine, and it refuses to run if a kind cluster named
  `p11-14-ctl` already exists or if a local image is already tagged
  `shelf-controller:v1`, `:v2` or `:v2-bug`, because it removes those on exit.
  It writes its own kubeconfig in the temporary directory, so your `~/.kube/config`
  is not touched. It works in a temporary directory, copies the
  example there as `src`, and defines two helpers that the commands below use:
  `cs` runs `chainsaw test` with `--no-color`, strips the backspace characters
  from Chainsaw's log and drops lines of noise, and `KC` holds the kubeconform
  flags that step 5 spells out. The output blocks show what they print.
- **Checks that stop the script:** each download is checked against its
  SHA-256 before it is used, and a mismatch ends the script. The checks the
  transcript only displays, `go mod verify`, the `setup-envtest` binaries and
  the hash-pinned Python install, each have a second, silent check after them
  that ends the script with a one-line reason.
- **Cleanup:** the script deletes its cluster when it exits, and it removes
  the three `shelf-controller` images it built from your Docker image store
  (about 71 MB each). The namespaces `p11-14-ctl` and `p11-14-apps` carry
  the `restricted` Pod Security label.
- **Files:** `labs/11-14.sh`, `evidence/11-14.txt` and
  `examples/controller-engineering/`, linked above.
- **Not run in this chapter:** the lease timing subsection is read from
  source and documentation as of 2026-12-21. It added no step and no new
  recording, and `labs/11-14.sh` is unchanged. The only run behind it is
  step 14 (`evidence/11-14.txt`, lines 466 to 477). Renew deadline and retry
  period were never varied in any run, and the standby timing is not
  measured.
- **What did not work the first time:** the list after step 18.

### Part A: no cluster

Part A runs from the example directory. The commands below use `src/` for
that directory, as the recording does.

#### Step 1: tools, each at a pinned release

The script downloads Go, Chainsaw and kubeconform at pinned releases. It
checks each tarball against its SHA-256 before it unpacks it. kind v0.33.0
was already on the machine. Then it prints the tool versions and checks the
module's checksums.

```bash
go version; kind version; chainsaw version; kubeconform -v; kubectl version --client | head -1
(cd src && go mod verify)
```

<!-- gate: output -->
```
go.tgz: sha256 625e6b3f71708766... matches the pin
go1.26.12 unpacked
chainsaw.tgz: sha256 295d226c89f126c0... matches the pin
kubeconform.tgz: sha256 9bc2bffbf71f2611... matches the pin
kind v0.33.0 is on the machine

$ go version; kind version; chainsaw version; kubeconform -v; kubectl version --client | head -1
go version go1.26.12 linux/amd64
kind v0.33.0 go1.26.7 linux/amd64
Version: 0.2.15
Time: 2026-05-06T19:33:39Z
Git commit ID: e166f7755b0d6098476c5c6677082203c877bfef
v0.8.0
Client Version: v1.37.2

$ (cd src && go mod verify)
all modules verified
```

The version lines are what the reader's tools report on the runner. Chainsaw
prints its release time and commit as well as its version.

#### Step 2: setup-envtest

`setup-envtest` is a small Go tool. It downloads the Kubernetes binaries that
envtest runs. The script installs it at a pinned tag. The command below reads
the version from `SETUP_ENVTEST_V`, so set it first:

```bash
export SETUP_ENVTEST_V=v0.25.3
go install sigs.k8s.io/controller-runtime/tools/setup-envtest@$SETUP_ENVTEST_V 2>&1 | grep -v '^go: downloading'; setup-envtest version
setup-envtest list --os darwin --arch arm64 --bin-dir envtest | head -3
```

<!-- gate: output -->
```
$ go install sigs.k8s.io/controller-runtime/tools/setup-envtest@$SETUP_ENVTEST_V 2>&1 | grep -v '^go: downloading'; setup-envtest version
setup-envtest version: v0.25.3

$ setup-envtest list --os darwin --arch arm64 --bin-dir envtest | head -3
(available)  v1.37.0  darwin/arm64
(available)  v1.36.2  darwin/arm64
(available)  v1.36.0  darwin/arm64
```

The list asks for darwin-arm64, which is what a Mac needs, and it shows
envtest 1.37.0 is there. The script then reads the index entry for the host it
runs on, a Linux amd64 runner in this recording, and compares the SHA-512 it
lists for `envtest-v1.37.0-linux-amd64.tar.gz` with the pin. It starts
`1d1c4536...` ([controller-tools envtest-v1.37.0][envtest-rel]). That compares
the index with the pin. When setup-envtest then downloads the tarball, it
checks the tarball against the index, and it fetches the index again to do so.

<!-- gate: output -->
```
envtest-releases.yaml: the index lists SHA-512 1d1c453633b72c16... for envtest-v1.37.0-linux-amd64.tar.gz, the same as the pin

$ ls "$KUBEBUILDER_ASSETS" && "$KUBEBUILDER_ASSETS/kube-apiserver" --version
etcd
kube-apiserver
kubectl
Kubernetes v1.37.0
```

The three binaries are the control plane that envtest starts for the tests:
an API server, its etcd and kubectl.

#### Step 3: the unit tests

The unit tests start the API server, create objects through the real client
and check what the controller wrote. The `sed` at the end only shortens the
log: it turns the timings into `(Ns)` and shortens the final `ok` line. It
leaves every number the tests log as it is.

```bash
(cd src && go test ./internal/shelf/ -v -count=1 2>&1 | grep -E '^(=== RUN|--- |    shelf_test|PASS|FAIL|ok)' | sed -E 's/\(([0-9.]+)s\)/(Ns)/; s/^ok.*/ok (package)/')
```

<!-- gate: output -->
```
=== RUN   TestReconcileOwnsAConfigMap
    shelf_test.go:184: ConfigMap data map[controller:v2 isbn:9780000000002 title:Dune], owner Shelf/dune, observedGeneration 1 == generation 1
--- PASS: TestReconcileOwnsAConfigMap (Ns)
=== RUN   TestSecretArrivesLater
    shelf_test.go:198: before the Secret: Ready=False reason=SecretMissing
    shelf_test.go:202: after the Secret: Ready=True
--- PASS: TestSecretArrivesLater (Ns)
=== RUN   TestLevelTriggeredAndIdempotent
    shelf_test.go:239: drift repaired; ConfigMap resourceVersion 241 -> 241, Shelf 238 -> 238 over 2s
--- PASS: TestLevelTriggeredAndIdempotent (Ns)
=== RUN   TestFinalizerRunsBeforeDelete
    shelf_test.go:255: finalizers while alive: [lab.bookstore.example/receipt]
    shelf_test.go:270: Shelf is gone and the receipt dune-receipt-9ntll says map[deleted:dune uid:20eec56c-4799-4994-a08b-c9972d79e91b]
--- PASS: TestFinalizerRunsBeforeDelete (Ns)
=== RUN   TestUnlabelledSecretIsRefused
    shelf_test.go:283: Ready=False reason=SecretNotAllowed: Secret "isbn" does not carry the label lab.bookstore.example/shelf-input="true", so the controller does not read it
    shelf_test.go:302: 0 ConfigMaps in the namespace, none with the ISBN
    shelf_test.go:312: after the label: Ready=True
--- PASS: TestUnlabelledSecretIsRefused (Ns)
=== RUN   TestForeignConfigMapIsNotTakenOver
    shelf_test.go:324: Ready=False reason=ConfigMapConflict: ConfigMap "dune-shelf" already exists and this Shelf does not control it, so the controller leaves it alone
    shelf_test.go:337: the Shelf is gone and the foreign ConfigMap is as it was made
--- PASS: TestForeignConfigMapIsNotTakenOver (Ns)
=== RUN   TestConflictClearsWhenTheOtherConfigMapGoes
--- PASS: TestConflictClearsWhenTheOtherConfigMapGoes (Ns)
=== RUN   TestReceiptNameCollisionDoesNotBlockDeletion
    shelf_test.go:380: the Shelf is gone; receipt dune-receipt-zwp6t written; ConfigMap dune-receipt untouched
--- PASS: TestReceiptNameCollisionDoesNotBlockDeletion (Ns)
=== RUN   TestFinalizeIsIdempotent
--- PASS: TestFinalizeIsIdempotent (Ns)
=== RUN   TestFinalizerClearsInATerminatingNamespace
    shelf_test.go:424: the namespace was terminating: the Shelf is gone and no receipt was written
--- PASS: TestFinalizerClearsInATerminatingNamespace (Ns)
=== RUN   TestWriteConfigMapRefusesAConfigMapReplacedAfterTheRead
    shelf_test.go:468: the ConfigMap was replaced after the read: Operation cannot be fulfilled on configmaps "dune-shelf": the object has been modified; please apply your changes to the latest version and try again
    shelf_test.go:478: the name was taken after the read: configmaps "dune-new-shelf" already exists
--- PASS: TestWriteConfigMapRefusesAConfigMapReplacedAfterTheRead (Ns)
=== RUN   TestApplyWithAStaleResourceVersionIsRefused
    shelf_test.go:500: apply with the old resourceVersion: Operation cannot be fulfilled on configmaps "dune-shelf": the object has been modified; please apply your changes to the latest version and try again
--- PASS: TestApplyWithAStaleResourceVersionIsRefused (Ns)
=== RUN   TestStaleReadAfterWrite
    shelf_test.go:524: cache, read-your-writes off : 10 of 300 reads right after a write saw NotFound
    shelf_test.go:524: cache, read-your-writes on  : 0 of 300 reads right after a write saw NotFound
    shelf_test.go:524: direct read                 : 0 of 300 reads right after a write saw NotFound
--- PASS: TestStaleReadAfterWrite (Ns)
PASS
ok (package)
```

The tests are described in the envtest section above. In the recorded run the
last one saw 10 of 300 reads miss with the option off. The stale-cache section
explains why that count changes from host to host.

#### Step 4 (deliberate): the planted bug

This step fails on purpose. The build tag `bug` swaps in a controller that
never notices a Secret that arrives later. Only the secret-arrives-later test
is run. It has to fail, and it does.

```bash
(cd src && go test -tags bug ./internal/shelf/ -run 'TestSecretArrivesLater' -v -count=1 2>&1 | grep -E '^(=== RUN|--- |    shelf_test|FAIL|ok)' | cut -c1-210)
```

<!-- gate: output -->
```
=== RUN   TestSecretArrivesLater
    shelf_test.go:198: before the Secret: Ready=False reason=SecretMissing
    shelf_test.go:201: Shelf t-lxzns/dune is not Ready=True after 20s: {ObservedGeneration:1 ConfigMapName: Conditions:[{Type:Ready Status:False ObservedGeneration:1 LastTransitionTime:2026-12-19 07:59:15 +0000
--- FAIL: TestSecretArrivesLater (22.28s)
FAIL
FAIL    bookstore.example/controller-engineering/internal/shelf 26.022s
FAIL
```

The first `Ready=False` is correct, because the Secret is missing. The
failure is the bug: the Shelf is still not `Ready=True` after 20 seconds,
even though the test has created the Secret. The same test passes on the
fixed controller in step 3.

#### Step 5: kubeconform

kubeconform checks manifests against the Kubernetes schemas without a
cluster. The script first makes four inputs. It builds the Shelf schema from
the CRD, writes a valid Shelf, and derives two broken files with `sed`. These
commands run from the directory that holds `src/`:

```bash
mkdir schemas
(cd src && go run ./cmd/crd2schema deploy/crd.yaml) > schemas/shelf_v1alpha1.json
cat > shelf-ok.yaml <<'YAML'
apiVersion: lab.bookstore.example/v1alpha1
kind: Shelf
metadata:
  name: dune
  namespace: p11-14-apps
spec:
  title: Dune
  isbnSecret: isbn
YAML
sed -e 's/isbnSecret: isbn/isbnSecret: Not_A_Name/' -e 's/title: Dune/titel: Dune/' shelf-ok.yaml > shelf-bad.yaml
sed 's/replicas: 1/replicas: "two"/' src/deploy/controller.yaml > controller-bad.yaml
```

The first form checks the controller's Deployment and a valid Shelf. It
should pass all 15 resources.

```bash
kubeconform -strict -summary -kubernetes-version 1.37.2 -schema-location default -schema-location 'schemas/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json' src/deploy/controller.yaml shelf-ok.yaml
```

<!-- gate: output -->
```
$ kubeconform -strict -summary -kubernetes-version 1.37.2 -schema-location default -schema-location 'schemas/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json' src/deploy/controller.yaml shelf-ok.yaml
Summary: 15 resources found in 2 files - Valid: 15, Invalid: 0, Errors: 0, Skipped: 0
```

The second form is deliberate. It checks two broken files: a Deployment with
`replicas: "two"` (a string where an integer belongs), and a Shelf whose
`isbnSecret` is not a valid name. That Shelf also has a misspelt field,
`titel`, and no `title`. Both files must fail, and the command exits 1.

```bash
kubeconform -strict -summary -kubernetes-version 1.37.2 -schema-location default -schema-location 'schemas/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json' controller-bad.yaml shelf-bad.yaml 2>&1 | sed -E "s#file://[^']*/schemas/#schemas/#"; echo "exit=${PIPESTATUS[0]}"
```

<!-- gate: output -->
```
$ kubeconform -strict -summary -kubernetes-version 1.37.2 -schema-location default -schema-location 'schemas/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json' controller-bad.yaml shelf-bad.yaml 2>&1 | sed -E "s#file://[^']*/schemas/#schemas/#"; echo "exit=${PIPESTATUS[0]}"
shelf-bad.yaml - Shelf dune is invalid: problem validating schema. Check JSON formatting: jsonschema validation failed with 'schemas/shelf_v1alpha1.json#' - at '/spec': missing property 'title' - at '/spec/isbnSecret': 'Not_A_Name' does not match pattern '^[a-z0-9]([-a-z0-9]*[a-z0-9])?$' - at '/spec': additional properties 'titel' not allowed
controller-bad.yaml - Deployment shelf-controller is invalid: problem validating schema. Check JSON formatting: jsonschema validation failed with 'https://raw.githubusercontent.com/yannh/kubernetes-json-schema/master/v1.37.2-standalone-strict/deployment-apps-v1.json#' - at '/spec/replicas': got string, want null or integer
Summary: 15 resources found in 2 files - Valid: 13, Invalid: 2, Errors: 0, Skipped: 0
exit=1
```

Both failures in that block are deliberate. The Shelf schema is built from
the CRD. kubeconform needs that because a custom resource has no schema in the
upstream set. The second `-schema-location` template finds it, and
`cmd/crd2schema` writes it with `additionalProperties: false`. That is what
makes `-strict` reject the misspelt field. The Deployment is checked against
the upstream Kubernetes 1.37.2 schema, whose URL appears in the message.

#### Step 6: the Python client from hashes

The Python client is installed from a hash-pinned requirements file. With
`--require-hashes`, pip installs only files whose hashes match the file. The
file was made with `uv pip compile --generate-hashes`.

```bash
python3 --version && python3 -m venv venv && ./venv/bin/pip install --quiet --disable-pip-version-check --require-hashes -r src/python/requirements.txt && ./venv/bin/pip list 2>/dev/null | grep -i '^kubernetes '
```

<!-- gate: output -->
```
$ python3 --version && python3 -m venv venv && ./venv/bin/pip install --quiet --disable-pip-version-check --require-hashes -r src/python/requirements.txt && ./venv/bin/pip list 2>/dev/null | grep -i '^kubernetes '
Python 3.14.4
kubernetes         37.0.3
```

The client itself is used in Part B, in step 17.

### Part B: a kind cluster of the lab's own

Part B runs the controller on a cluster of its own. The lab creates one kind
node, named `p11-14-ctl`, and deletes it when the script exits. The commands
below are copied from the lab script, and the output lines are copied from the
lab transcript,
[evidence/11-14.txt](../examples/security-lab/evidence/11-14.txt), steps 7 to
18. The transcript prints a stand-in for a few commands, so the chapter shows
the real command where the script has one, and the commands that the script
runs inside shell functions are written out in full. Where a block is an excerpt, the gap is marked `# ...` and the full output
is in that file. Steps that fail on purpose are marked deliberate in their
headings.

#### Step 7: create the cluster

The cluster is built from the restricted-default configuration in
[cluster-restricted-default.yaml][cluster-cfg].
The same file is described in
[00.07](../00-foundations/07-local-cluster-setup.md). It makes `restricted`
the default Pod Security level for every namespace that nobody labelled, apart
from the namespaces the cluster exempts.

The lab also turns off etcd's fsync, with `unsafe-no-fsync`. etcd then does
not flush each write to disk before it answers. That is faster, and it is
unsafe: a crash can lose writes the API server already acknowledged. Only a
disposable lab cluster may run this. Do not use it for a cluster that keeps
data.

The script writes this `kind.yaml` first. It is the restricted-default
configuration with one addition, `unsafe-no-fsync` on etcd. The script
writes the absolute path of the admission file as `hostPath`.

```yaml
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
name: p11-14-ctl
nodes:
  - role: control-plane
    image: kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5
    extraMounts:
      - hostPath: examples/security-lab/kind/pod-security-admission.yaml
        containerPath: /etc/kubernetes/policies/pod-security-admission.yaml
        readOnly: true
    kubeadmConfigPatches:
      - |
        apiVersion: kubeadm.k8s.io/v1beta4
        kind: ClusterConfiguration
        etcd:
          local:
            extraArgs:
              - name: unsafe-no-fsync
                value: "true"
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
```

```bash
kind create cluster --config kind.yaml
```

<!-- gate: output -->
```text
Creating cluster "p11-14-ctl" ...
Set kubectl context to "kind-p11-14-ctl"
kubectl context: kind-p11-14-ctl
  node/p11-14-ctl-control-plane condition met
```

The context name starts with `kind-`. The script passes `--kubeconfig` with a
private file, so your own kubeconfig keeps its current context, and it stops
if the context it sees does not start with `kind-`. If you run the commands by
hand, a bare `kind create cluster` changes your current context. Check it with
`kubectl config current-context`, which must print `kind-p11-14-ctl`, before
you run anything else, so that no command reaches a cluster you did not create.

#### Step 8: build and load three images

The controller is built as three images, each `FROM scratch` with one static
binary. The tags are `v1` for the old controller, `v2` for the new one, and
`v2-bug` for the new one with a planted bug. Step 12 uses the bug. The lab
loads all three into the kind node with `kind load`, so the cluster does not
need a registry for them.

The Dockerfile is a multi-stage build. Its first stage is the pinned
`golang:1.26.12-alpine` builder, which downloads the modules and compiles the
binary with `CGO_ENABLED=0`; its last stage is `FROM scratch` and copies in that
one file. A build argument `TAGS` passes Go build tags to the compile: `v1`
builds with `-tags v1`, `v2-bug` with `-tags bug`, and `v2` has no tag. The
build runs inside Docker, so the host needs no Go toolchain for this step. Here
it is for `v2`, run from the copy of the example in `src`:

```bash
docker build -q -t shelf-controller:v2 src
kind load docker-image shelf-controller:v2 --name p11-14-ctl
```

For the other two tags the script adds `--build-arg TAGS=v1` or
`--build-arg TAGS=bug` to the `docker build`.

The step ends by listing the images:

```bash
docker images shelf-controller --format '{{.Repository}}:{{.Tag}} {{.Size}}' | sort
```

<!-- gate: output -->
```text
shelf-controller:v1 71.4MB
shelf-controller:v2 71.4MB
shelf-controller:v2-bug 71.4MB
```

#### Step 9: install the CRD and the old controller

The install starts with `v1` on purpose. The upgrade test in step 10 needs
objects that an older controller made. The CRD goes in first. Then the
controller is applied with its image tag rewritten to `v1` by `sed`.

```bash
kubectl apply -f src/deploy/crd.yaml
sed 's|shelf-controller:v2|shelf-controller:v1|' src/deploy/controller.yaml | kubectl apply -f -
kubectl -n p11-14-ctl rollout status deploy/shelf-controller --timeout=120s
```

<!-- gate: output -->
```text
customresourcedefinition.apiextensions.k8s.io/shelves.lab.bookstore.example created
namespace/p11-14-ctl created
namespace/p11-14-apps created
serviceaccount/shelf-controller created
role.rbac.authorization.k8s.io/shelf-controller-lease created
rolebinding.rbac.authorization.k8s.io/shelf-controller-lease created
role.rbac.authorization.k8s.io/shelf-controller created
rolebinding.rbac.authorization.k8s.io/shelf-controller created
clusterrole.rbac.authorization.k8s.io/p11-14-shelf-controller-metrics-auth created
clusterrolebinding.rbac.authorization.k8s.io/p11-14-shelf-controller-metrics-auth created
serviceaccount/metrics-reader created
clusterrole.rbac.authorization.k8s.io/p11-14-metrics-reader created
clusterrolebinding.rbac.authorization.k8s.io/p11-14-metrics-reader created
networkpolicy.networking.k8s.io/default-deny-ingress created
deployment.apps/shelf-controller created
Waiting for deployment "shelf-controller" rollout to finish: 0 of 1 updated replicas are available...
deployment "shelf-controller" successfully rolled out
```

The manifest that the second command applies is `src/deploy/controller.yaml`.
It holds 14 resources, and they are shown here in full. The first command
applies the CRD, which comes first.

The CRD defines the `Shelf` kind. Its status is a subresource, so a status
write never changes `metadata.generation`. The printer columns give the
`Ready`, `Gen` and `Observed` columns that step 12 prints.

```yaml
apiVersion: apiextensions.k8s.io/v1
kind: CustomResourceDefinition
metadata:
  name: shelves.lab.bookstore.example
spec:
  group: lab.bookstore.example
  scope: Namespaced
  names:
    kind: Shelf
    listKind: ShelfList
    plural: shelves
    singular: shelf
  versions:
    - name: v1alpha1
      served: true
      storage: true
      subresources:
        status: {}
      additionalPrinterColumns:
        - name: Ready
          type: string
          jsonPath: .status.conditions[?(@.type=="Ready")].status
        - name: Gen
          type: integer
          jsonPath: .metadata.generation
        - name: Observed
          type: integer
          jsonPath: .status.observedGeneration
      schema:
        openAPIV3Schema:
          type: object
          required: ["spec"]
          properties:
            spec:
              type: object
              required: ["title", "isbnSecret"]
              properties:
                title:
                  type: string
                  minLength: 1
                  maxLength: 80
                isbnSecret:
                  type: string
                  maxLength: 63
                  pattern: '^[a-z0-9]([-a-z0-9]*[a-z0-9])?$'
            status:
              type: object
              properties:
                observedGeneration:
                  type: integer
                  format: int64
                configMapName:
                  type: string
                conditions:
                  type: array
                  x-kubernetes-list-type: map
                  x-kubernetes-list-map-keys: ["type"]
                  items:
                    type: object
                    required: ["type", "status", "reason", "lastTransitionTime"]
                    properties:
                      type: {type: string}
                      status: {type: string}
                      reason: {type: string}
                      message: {type: string}
                      observedGeneration: {type: integer, format: int64}
                      lastTransitionTime: {type: string, format: date-time}
```

The controller's file starts with the two Namespaces and the ServiceAccount.
`p11-14-ctl` holds the controller. `p11-14-apps` holds the Shelves, ConfigMaps
and Secrets it reconciles. Both carry the `restricted` Pod Security labels, as
[05.02][ch-05-02] describes. The controller calls the API, so its token is
mounted on purpose: `automountServiceAccountToken` is `true`, which is allowed
because the ServiceAccount is its own and not `default`.

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: p11-14-ctl
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
---
apiVersion: v1
kind: Namespace
metadata:
  name: p11-14-apps
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: shelf-controller
  namespace: p11-14-ctl
automountServiceAccountToken: true # a dedicated ServiceAccount that calls the API
```

Two Roles and their bindings follow. The first is in `p11-14-ctl`, and it
covers only the Lease that leader election uses. The second is in
`p11-14-apps`, and it covers the objects the controller reads and writes: the
Shelves and their status, ConfigMaps, and read access to Secrets. The work
lives in one namespace, so the rules are Roles and not ClusterRoles.

```yaml
# The Lease lives in the controller's own namespace.
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: shelf-controller-lease
  namespace: p11-14-ctl
rules:
  - apiGroups: ["coordination.k8s.io"]
    resources: ["leases"]
    verbs: ["get", "list", "watch", "create", "update", "patch"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: shelf-controller-lease
  namespace: p11-14-ctl
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: Role, name: shelf-controller-lease}
subjects:
  - {kind: ServiceAccount, name: shelf-controller, namespace: p11-14-ctl}
---
# The work lives in one namespace, so the rules are a Role, not a ClusterRole.
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: shelf-controller
  namespace: p11-14-apps
rules:
  - apiGroups: ["lab.bookstore.example"]
    resources: ["shelves"]
    verbs: ["get", "list", "watch", "update", "patch"]
  - apiGroups: ["lab.bookstore.example"]
    resources: ["shelves/status"]
    verbs: ["get", "update", "patch"]
  - apiGroups: [""]
    resources: ["configmaps"]
    verbs: ["get", "list", "watch", "create", "update", "patch"]
  - apiGroups: [""]
    resources: ["secrets"]
    verbs: ["get", "list", "watch"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: shelf-controller
  namespace: p11-14-apps
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: Role, name: shelf-controller}
subjects:
  - {kind: ServiceAccount, name: shelf-controller, namespace: p11-14-ctl}
```

The ConfigMap's owner reference sets `blockOwnerDeletion: true`. On a cluster
that enables the `OwnerReferencesPermissionEnforcement` admission plugin
(OpenShift and some hardened distributions do), setting it also needs `update`
on `shelves/finalizers`, and this Role does not grant that. The kind cluster of
the lab does not enable the plugin, so the lab passes without it. Kubebuilder's
RBAC markers include the rule.

The secure metrics endpoint needs two ClusterRoles. One lets the controller
create TokenReviews and SubjectAccessReviews, which the endpoint uses to check
the bearer token on each scrape. The other, for the `metrics-reader`
ServiceAccount, grants `get` on the non-resource URL `/metrics` and nothing
else. That ServiceAccount does not mount a token, because the lab asks for one
with `kubectl create token` when it scrapes.

```yaml
# The secure metrics endpoint asks the API server who is calling.
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: p11-14-shelf-controller-metrics-auth
rules:
  - apiGroups: ["authentication.k8s.io"]
    resources: ["tokenreviews"]
    verbs: ["create"]
  - apiGroups: ["authorization.k8s.io"]
    resources: ["subjectaccessreviews"]
    verbs: ["create"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: p11-14-shelf-controller-metrics-auth
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: p11-14-shelf-controller-metrics-auth}
subjects:
  - {kind: ServiceAccount, name: shelf-controller, namespace: p11-14-ctl}
---
# Who may read /metrics: this ServiceAccount, and nobody else.
apiVersion: v1
kind: ServiceAccount
metadata:
  name: metrics-reader
  namespace: p11-14-ctl
automountServiceAccountToken: false
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: p11-14-metrics-reader
rules:
  - nonResourceURLs: ["/metrics"]
    verbs: ["get"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: p11-14-metrics-reader
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: p11-14-metrics-reader}
subjects:
  - {kind: ServiceAccount, name: metrics-reader, namespace: p11-14-ctl}
```

The NetworkPolicy is a default-deny for ingress in the controller's
namespace. It is ingress-only: it does not restrict what the controller may
call out to. Egress to the API server depends on the CNI, and policy design in
both directions, with explicit allows, is the subject of [02.06][ch-02-06].

```yaml
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny-ingress
  namespace: p11-14-ctl
spec:
  podSelector: {}
  policyTypes: ["Ingress"]
```

The Deployment carries the baseline from [01.01][ch-01-01]: `runAsNonRoot:
true` with UID 65532, the `RuntimeDefault` seccomp profile,
`readOnlyRootFilesystem: true`, `allowPrivilegeEscalation: false`, all
capabilities dropped, an `emptyDir` mounted at `/tmp`, requests and a 128Mi
memory limit. The image is `FROM scratch` and was built by the lab in step 8,
so it carries the tag the build produced.

```yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: shelf-controller
  namespace: p11-14-ctl
spec:
  replicas: 1
  selector:
    matchLabels: {app: shelf-controller}
  template:
    metadata:
      labels: {app: shelf-controller}
    spec:
      serviceAccountName: shelf-controller
      automountServiceAccountToken: true
      securityContext:
        runAsNonRoot: true
        runAsUser: 65532
        runAsGroup: 65532
        seccompProfile: {type: RuntimeDefault}
      containers:
        - name: manager
          image: shelf-controller:v2 # built by the lab; the guide's own image tag
          imagePullPolicy: IfNotPresent
          args:
            - --watch-namespace=p11-14-apps
            - --leader-elect=true
          ports:
            - {name: metrics, containerPort: 8443}
            - {name: probes, containerPort: 8081}
          livenessProbe:
            httpGet: {path: /healthz, port: probes}
          readinessProbe:
            httpGet: {path: /readyz, port: probes}
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: ["ALL"]}
          resources:
            requests: {cpu: 20m, memory: 32Mi}
            limits: {memory: 128Mi}
          volumeMounts:
            - {name: tmp, mountPath: /tmp}
      volumes:
        - name: tmp
          emptyDir: {}
```

The rest of Part B relies on each of these pieces.

#### Step 10: the upgrade test

This is the first test that matters for an upgrade. The v1 controller creates
a Shelf and its ConfigMap. Then the Deployment's image changes to v2, and the
test checks that v2 takes over the same objects. Nothing is recreated. A
controller upgrade that recreates objects churns every workload that watches
them.

The lab calls Chainsaw through `cs`:

```bash
cs --test-dir src/tests/chainsaw/upgrade
```

<!-- gate: output -->
```text
Running tests...
=== RUN   chainsaw
=== RUN   chainsaw/upgrade
    | upgrade | step #1   | CREATE                  | OK                  | v1/Secret @ p11-14-apps/old-isbn
    | upgrade | step #1   | APPLY                   | DONE                | v1/Secret @ p11-14-apps/old-isbn
    | upgrade | step #1   | CREATE                  | OK                  | lab.bookstore.example/v1alpha1/Shelf @ p11-14-apps/old
    | upgrade | step #1   | APPLY                   | DONE                | lab.bookstore.example/v1alpha1/Shelf @ p11-14-apps/old
    | upgrade | step #1   | ASSERT                  | DONE                | v1/ConfigMap @ p11-14-apps/old-shelf
# ...
        deployment.apps/shelf-controller image updated
        (rollout progress)
        deployment "shelf-controller" successfully rolled out
        configmap/old-shelf condition met
        ConfigMap uid before/after: 097614d7-8d93-44b2-93eb-c3ee2b68fa63 097614d7-8d93-44b2-93eb-c3ee2b68fa63
        observedGeneration before/after: 1 1
# ...
--- PASS: chainsaw (Ns)
    --- PASS: chainsaw/upgrade (Ns)
PASS
```

The script in the second step records the ConfigMap's UID and the Shelf's
`observedGeneration` before the image changes. It compares them after the
rollout. The two comparison lines in the output are the proof. Both values are
unchanged, so the test passes.

#### Step 11: tests that pass

With v2 running, the `reconcile` and `secret-later` tests run. The Chainsaw
section above says what each one asserts. The `secret-later` test is a test
file and assertion files. The test lists the steps, and `shelf-ready.yaml` is
the tree that its second step waits for:

```yaml
apiVersion: chainsaw.kyverno.io/v1alpha1
kind: Test
metadata:
  name: secret-later
spec:
  namespace: p11-14-apps
  steps:
    - description: the Shelf arrives before its Secret and says why it waits
      try:
        - apply:
            file: shelf.yaml
        - assert:
            file: shelf-waiting.yaml
    - description: the Secret arrives; the Shelf must become Ready with no other change
      try:
        - apply:
            file: isbn-secret.yaml
        - assert:
            file: shelf-ready.yaml
```

```yaml
# shelf-ready.yaml: an assertion tree, a fragment of a Shelf. The key in
# parentheses is a JMESPath expression.
apiVersion: lab.bookstore.example/v1alpha1
kind: Shelf
metadata:
  name: emma
status:
  (conditions[?type == 'Ready']):
    - status: "True"
```

```bash
cs --test-dir src/tests/chainsaw/reconcile --test-dir src/tests/chainsaw/secret-later --parallel 1
```

<!-- gate: output -->
```text
Running tests...
=== RUN   chainsaw
=== RUN   chainsaw/reconcile
=== RUN   chainsaw/secret-later
# ...
--- PASS: chainsaw (Ns)
    --- PASS: chainsaw/reconcile (Ns)
    --- PASS: chainsaw/secret-later (Ns)
PASS
Tests Summary...
Done.
```

#### Step 12 (deliberate): the planted bug caught, then the fix

This step fails on purpose. The `v2-bug` image has a planted bug: the
controller does not notice a Secret that arrives after its Shelf. Build the
bug image into the Deployment and run the `secret-later` test again. The test
must fail. The flag `--skip-delete` keeps the objects that the failed test
created, so you can look at them.

```bash
kubectl -n p11-14-ctl set image deploy/shelf-controller manager=shelf-controller:v2-bug && kubectl -n p11-14-ctl rollout status deploy/shelf-controller --timeout=120s | tail -1
cs --test-dir src/tests/chainsaw/secret-later --assert-timeout 20s --skip-delete
```

<!-- gate: output -->
```text
deployment.apps/shelf-controller image updated
deployment "shelf-controller" successfully rolled out
```

<!-- gate: output -->
```text
Running tests...
=== RUN   chainsaw
=== RUN   chainsaw/secret-later
# ...
    | secret-later | step #2   | ASSERT                  | ERROR               | lab.bookstore.example/v1alpha1/Shelf @ p11-14-apps/emma
        === ERROR
        -----------------------------------------------------
        lab.bookstore.example/v1alpha1/Shelf/p11-14-apps/emma
        -----------------------------------------------------
        * status.(conditions[?type == 'Ready'])[0].status: Invalid value: "False": Expected value: "True"
        --- expected
        +++ actual
        @@ -3,7 +3,5 @@
         metadata:
           name: emma
           namespace: p11-14-apps
        -status:
        -  (conditions[?type == 'Ready']):
        -  - status: "True"
        +status: {}
    | secret-later | @chainsaw | CLEANUP                 | SKIP                |
=== NAME  chainsaw
    | chainsaw | @chainsaw | CLEANUP                 | SKIP                |
--- FAIL: chainsaw (Ns)
    --- FAIL: chainsaw/secret-later (Ns)
FAIL
Tests Summary...
Done with failures.
Error: some tests failed
```

The second step's ASSERT ends in ERROR. The Ready condition is `"False"` where
the test expects `"True"`. The run exits with an error, and the test is marked
FAIL. That is the result the step is for.

The Shelf shows what the controller last saw:

```bash
kubectl -n p11-14-apps get shelf emma
kubectl -n p11-14-apps get shelf emma -o jsonpath='{.status.conditions[0].reason}{": "}{.status.conditions[0].message}{"\n"}'
kubectl -n p11-14-apps delete shelf emma --wait=true && kubectl -n p11-14-apps delete secret emma-isbn
```

<!-- gate: output -->
```text
NAME   READY   GEN   OBSERVED
emma   False   1     1
SecretMissing: Secret "emma-isbn" does not exist yet
shelf.lab.bookstore.example "emma" deleted from p11-14-apps namespace
secret "emma-isbn" deleted from p11-14-apps namespace
```

The Shelf is not ready. The message says the Secret does not exist yet, but
the test created it in its second step. The controller looked before the
Secret arrived and never looked again, so the status is stale and nothing will
change it. The last command removes the Shelf and the Secret by hand.

Now put back the good image and run the same test:

```bash
kubectl -n p11-14-ctl set image deploy/shelf-controller manager=shelf-controller:v2 && kubectl -n p11-14-ctl rollout status deploy/shelf-controller --timeout=120s | tail -1
cs --test-dir src/tests/chainsaw/secret-later
```

<!-- gate: output -->
```text
deployment.apps/shelf-controller image updated
deployment "shelf-controller" successfully rolled out
```

<!-- gate: output -->
```text
Running tests...
=== RUN   chainsaw
=== RUN   chainsaw/secret-later
# ...
    | secret-later | step #2   | DELETE                  | OK                  | v1/Secret @ p11-14-apps/emma-isbn
    | secret-later | step #1   | DELETE                  | OK                  | lab.bookstore.example/v1alpha1/Shelf @ p11-14-apps/emma
--- PASS: chainsaw (Ns)
    --- PASS: chainsaw/secret-later (Ns)
PASS
Tests Summary...
Done.
```

With v2 back in place, the Secret that arrives later is noticed, and the test
passes. The test is the same as the one that failed; only the image changed.

#### Step 12b (deliberate): a Secret that has not opted in

The controller is back on v2. Its Role can read every Secret in
`p11-14-apps`, and a Shelf can name any of them. This step makes a Secret
without the opt-in label and a Shelf that names it. The Shelf must not get
the value:

```bash
kubectl -n p11-14-apps apply -f - <<'YAML' >/dev/null
apiVersion: v1
kind: Secret
metadata:
  name: private-isbn
stringData:
  isbn: "9780000000099"
---
apiVersion: lab.bookstore.example/v1alpha1
kind: Shelf
metadata:
  name: peek
spec: {title: Peek, isbnSecret: private-isbn}
YAML
kubectl -n p11-14-apps wait shelf/peek --for=jsonpath='{.status.conditions[0].reason}'=SecretNotAllowed --timeout=60s
kubectl -n p11-14-apps get shelf peek -o jsonpath='{.status.conditions[0].status}{" "}{.status.conditions[0].reason}{": "}{.status.conditions[0].message}{"\n"}'
kubectl -n p11-14-apps get configmap peek-shelf
echo "ConfigMaps in the namespace that hold the Secret's ISBN: $(kubectl -n p11-14-apps get configmap -o json | grep -c 9780000000099)"
```

<!-- gate: output -->
```text
shelf.lab.bookstore.example/peek condition met
False SecretNotAllowed: Secret "private-isbn" does not carry the label lab.bookstore.example/shelf-input="true", so the controller does not read it
Error from server (NotFound): configmaps "peek-shelf" not found
ConfigMaps in the namespace that hold the Secret's ISBN: 0
```

The Shelf is `Ready=False` with the reason `SecretNotAllowed`. The ConfigMap
`peek-shelf` was never made, and no ConfigMap in the namespace holds the
Secret's value. The error line is the expected answer: `NotFound` is the
success here.

The Secret's owner then opts it in, and the same Shelf recovers on its own at
its next scheduled pass. The commands also delete the Shelf and the Secret:

```bash
kubectl -n p11-14-apps label secret private-isbn lab.bookstore.example/shelf-input=true
kubectl -n p11-14-apps wait shelf/peek --for=jsonpath='{.status.conditions[0].reason}'=Reconciled --timeout=90s
kubectl -n p11-14-apps get configmap peek-shelf -o jsonpath='{.data.isbn}{"\n"}'
kubectl -n p11-14-apps delete shelf peek --wait=true && kubectl -n p11-14-apps delete secret private-isbn
```

<!-- gate: output -->
```text
secret/private-isbn labeled
shelf.lab.bookstore.example/peek condition met
9780000000099
shelf.lab.bookstore.example "peek" deleted from p11-14-apps namespace
secret "private-isbn" deleted from p11-14-apps namespace
```

#### Step 12c (deliberate): a ConfigMap the Shelf does not control

Two ConfigMaps that belong to "another team" are made first: one named after
the Shelf's ConfigMap, `clash-shelf`, and one with the old receipt name,
`clash-receipt`. Then comes a Shelf named `clash`, with a Secret that has
opted in. Before the fix, this Shelf took over `clash-shelf`:

```bash
kubectl -n p11-14-apps create configmap clash-shelf --from-literal=owner="another team" >/dev/null
kubectl -n p11-14-apps create configmap clash-receipt --from-literal=owner="another team" >/dev/null
kubectl -n p11-14-apps apply -f - <<'YAML' >/dev/null
apiVersion: v1
kind: Secret
metadata:
  name: clash-isbn
  labels: {lab.bookstore.example/shelf-input: "true"}
stringData:
  isbn: "9780000000101"
---
apiVersion: lab.bookstore.example/v1alpha1
kind: Shelf
metadata:
  name: clash
spec: {title: Clash, isbnSecret: clash-isbn}
YAML
kubectl -n p11-14-apps wait shelf/clash --for=jsonpath='{.status.conditions[0].reason}'=ConfigMapConflict --timeout=60s
kubectl -n p11-14-apps get shelf clash -o jsonpath='{.status.conditions[0].status}{" "}{.status.conditions[0].reason}{": "}{.status.conditions[0].message}{"\n"}'
kubectl -n p11-14-apps get configmap clash-shelf -o jsonpath='{.data}{" ownerReferences="}{.metadata.ownerReferences}{"\n"}'
```

<!-- gate: output -->
```text
shelf.lab.bookstore.example/clash condition met
False ConfigMapConflict: ConfigMap "clash-shelf" already exists and this Shelf does not control it, so the controller leaves it alone
{"owner":"another team"} ownerReferences=
```

The Shelf reports `ConfigMapConflict` and names the ConfigMap. The ConfigMap
still holds only the other team's data, and it has no owner reference. The
owner reference is what the garbage collector follows, so without one a
deletion of the Shelf cannot remove the ConfigMap. The next step shows it on
a cluster where the garbage collector runs.

Now delete the Shelf. Its finalizer writes a receipt, and the old receipt
name is taken, so the receipt gets a generated name. After 15 seconds, long
enough for the garbage collector to act, the commands list the ConfigMaps.
The generated suffix is random, and the `sed` replaces it with `xxxxx` so the
transcript is stable:

```bash
kubectl -n p11-14-apps delete shelf clash --wait=true --timeout=60s
sleep 15
kubectl -n p11-14-apps get configmap clash-shelf clash-receipt -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.data}{"\n"}{end}'
kubectl -n p11-14-apps get configmap -o name | grep clash | sed -E 's/receipt-[a-z0-9]{5}$/receipt-xxxxx/'
```

<!-- gate: output -->
```text
shelf.lab.bookstore.example "clash" deleted from p11-14-apps namespace
clash-shelf {"owner":"another team"}
clash-receipt {"owner":"another team"}
configmap/clash-receipt
configmap/clash-receipt-xxxxx
configmap/clash-shelf
```

The deletion completed, so the finalizer did not wait on the name collision.
Both ConfigMaps of the other team are still there with their own data, and
there is a third, the generated receipt. The script then deletes what it made
in this step.

#### Step 13: the metrics endpoint

The controller serves its metrics over TLS and checks every request. A request
without a token gets a 401. The lab reaches the endpoint through
`kubectl port-forward` to local port 18443. Here `$pod` is the Pod that holds
the Lease, which the Lease names in `holderIdentity` (a Pod name, then `_` and
a UID, which the `sed` cuts off). The port-forward runs in the background:

```bash
pod=$(kubectl -n p11-14-ctl get lease shelf-controller.lab.bookstore.example -o jsonpath='{.spec.holderIdentity}' | sed 's/_.*//')
kubectl -n p11-14-ctl port-forward "pod/$pod" 18443:8443 &
```

The first request carries no token, so this half of the step is deliberate.
The `-k` flag is there only because the certificate is self-signed on
loopback. Do not copy it to a real endpoint.

```bash
curl -sk -o /dev/null -w "%{http_code}\n" https://127.0.0.1:18443/metrics
```

<!-- gate: output -->
```text
401
```

A token is not enough on its own. The controller's own ServiceAccount,
`shelf-controller`, has a valid token and no grant on `/metrics`. The lab sends
that token, and the secure filter refuses it. This half is deliberate too:

```bash
curl -sk -o /dev/null -w "%{http_code}\n" -H "Authorization: Bearer $(kubectl -n p11-14-ctl create token shelf-controller --duration=10m)" https://127.0.0.1:18443/metrics
```

<!-- gate: output -->
```text
403
```

Next the lab asks for a token for the `metrics-reader` ServiceAccount, and it
keeps the answer in `$TOKEN`. The token lives ten minutes. The same endpoint
now returns data, which the lab saves to `metrics.txt`. It then greps for the
families that matter to a controller and sorts the names:

```bash
TOKEN=$(kubectl -n p11-14-ctl create token metrics-reader --duration=10m)
curl -sk -H "Authorization: Bearer $TOKEN" https://127.0.0.1:18443/metrics > metrics.txt
grep -oE '^(controller_runtime|workqueue|rest_client|leader_election)[a-z_]*' metrics.txt | sort -u
```

<!-- gate: output -->
```text
controller_runtime_active_workers
controller_runtime_client_consistency_wait_duration_seconds_bucket
controller_runtime_client_consistency_wait_duration_seconds_count
controller_runtime_client_consistency_wait_duration_seconds_sum
controller_runtime_conversion_webhook_panics_total
controller_runtime_max_concurrent_reconciles
controller_runtime_reconcile_errors_total
controller_runtime_reconcile_panics_total
controller_runtime_reconcile_time_seconds_bucket
controller_runtime_reconcile_time_seconds_count
controller_runtime_reconcile_time_seconds_sum
controller_runtime_reconcile_timeouts_total
controller_runtime_reconcile_total
controller_runtime_terminal_reconcile_errors_total
controller_runtime_webhook_panics_total
leader_election_master_status
rest_client_requests_total
workqueue_adds_total
workqueue_depth
workqueue_longest_running_processor_seconds
workqueue_queue_duration_seconds_bucket
workqueue_queue_duration_seconds_count
workqueue_queue_duration_seconds_sum
workqueue_retries_total
workqueue_unfinished_work_seconds
workqueue_work_duration_seconds_bucket
workqueue_work_duration_seconds_count
workqueue_work_duration_seconds_sum
```

The names tell you what to watch. `controller_runtime_reconcile_total` counts
each reconcile by its result. `controller_runtime_reconcile_errors_total`
counts the failures.
`controller_runtime_client_consistency_wait_duration_seconds` is the histogram
for the read-your-writes waits. It is present in controller-runtime v0.25.2
and later (v0.25.3 here), per the [controller-runtime source][cr-consistency].
`workqueue_depth` carries a `priority` label. `leader_election_master_status`
is 1 on the replica that leads.

A second `grep` of the same file keeps the shelf controller's counters and
gauges, which gives the values from the recorded run:

```bash
grep -E '^(controller_runtime_reconcile_total|controller_runtime_reconcile_errors_total|controller_runtime_max_concurrent_reconciles|controller_runtime_active_workers|workqueue_depth|workqueue_adds_total|workqueue_retries_total|leader_election_master_status|controller_runtime_client_consistency_wait_duration_seconds_count)[{ ]' metrics.txt | sort
```

<!-- gate: output -->
```text
controller_runtime_active_workers{controller="shelf"} 0
controller_runtime_client_consistency_wait_duration_seconds_count{operation="get",result="success"} 26
controller_runtime_max_concurrent_reconciles{controller="shelf"} 1
controller_runtime_reconcile_errors_total{controller="shelf"} 0
controller_runtime_reconcile_total{controller="shelf",result="error"} 0
controller_runtime_reconcile_total{controller="shelf",result="requeue"} 0
controller_runtime_reconcile_total{controller="shelf",result="requeue_after"} 3
controller_runtime_reconcile_total{controller="shelf",result="success"} 14
leader_election_master_status{name="shelf-controller.lab.bookstore.example"} 1
workqueue_adds_total{controller="shelf",name="shelf"} 17
workqueue_depth{controller="shelf",name="shelf",priority="-100"} 0
workqueue_depth{controller="shelf",name="shelf",priority="0"} 0
workqueue_retries_total{controller="shelf",name="shelf"} 3
```

The counters start when the Pod does. Step 12 ends by setting the v2 image
again, and that Pod served the rest of the run, so the counters cover step 12
from that point, steps 12b and 12c, and step 13. The run shows three
reconciles that asked to be requeued after a delay (`requeue_after` 3): one
for the Secret that did not exist yet (step 12), one for the Secret that had
not opted in (step 12b) and one for the ConfigMap conflict (step 12c). It also
shows 14 successful reconciles (`success` 14) and no errors (`error` 0 and
`reconcile_errors_total` 0). The three retries in `workqueue_retries_total`
are those same `requeue_after` results. In controller-runtime v0.25.3 the
priority queue counts every add that carries a delay as a retry, and
`RequeueAfter` adds the item with a delay.

The last two commands read the controller's resident memory from the same
file and count the error lines in its log:

```bash
awk '/^process_resident_memory_bytes /{printf "resident memory: %.0f MiB\n", $2/1048576}' metrics.txt
kubectl -n p11-14-ctl logs "$pod" | grep -c '"level":"error"' | sed 's/^/error log lines: /'
```

<!-- gate: output -->
```text
resident memory: 50 MiB
error log lines: 0
```

The controller's resident memory was 50 MiB, and its error log had no lines.

The last check of the step asks the API server what the controller's Role
lets it do with Secrets. `kubectl auth can-i` impersonates the ServiceAccount
(`--as`), so the answer comes from the API server's authorizer, not from
reading the Role by eye:

```bash
kubectl auth can-i list secrets -n p11-14-apps --as=system:serviceaccount:p11-14-ctl:shelf-controller
kubectl auth can-i list secrets -n kube-system --as=system:serviceaccount:p11-14-ctl:shelf-controller
```

<!-- gate: output -->
```text
yes
# ...
no
```

The Role grants `list` on Secrets in `p11-14-apps` and nowhere else, so the
controller cannot read Secrets in `kube-system`. This is the control the
threats table names for "a controller reads every Secret in the cluster". The
Role and the cache's `DefaultNamespaces` have to name the same namespaces:
the first is what the API server enforces, the second is what the controller
asks for.

#### Step 13b: the 1.36 mitigation in kube-controller-manager

The stale-cache section above explains the 1.36 mitigation. This step reads it
from the control plane of the lab's own node.

The lab scrapes the secure port of kube-controller-manager from inside the
node container. It uses the same `metrics-reader` token, which the ClusterRole
from step 9 authorises for `/metrics`. The output lists the gates, the skip
counters, and the cache's resource versions:

```bash
docker exec p11-14-ctl-control-plane curl -sk -H "Authorization: Bearer $TOKEN" https://127.0.0.1:10257/metrics > kcm.txt
grep -E '^kubernetes_feature_enabled\{name="(AtomicFIFO|UnlockWhileProcessingFIFO|StaleControllerConsistency[A-Za-z]*)"' kcm.txt | sort
grep -E '^[a-z_]*stale_sync_skips_total|^informer_store_resource_version.*resource="(pods|replicasets|daemonsets|jobs|statefulsets)"' kcm.txt | sort | cut -c1-200
```

<!-- gate: output -->
```text
kubernetes_feature_enabled{name="AtomicFIFO",stage="BETA"} 1
kubernetes_feature_enabled{name="StaleControllerConsistencyDaemonSet",stage="BETA"} 1
kubernetes_feature_enabled{name="StaleControllerConsistencyHPA",stage="BETA"} 1
kubernetes_feature_enabled{name="StaleControllerConsistencyJob",stage="BETA"} 1
kubernetes_feature_enabled{name="StaleControllerConsistencyReplicaSet",stage="BETA"} 1
kubernetes_feature_enabled{name="StaleControllerConsistencyStatefulSet",stage="BETA"} 1
kubernetes_feature_enabled{name="UnlockWhileProcessingFIFO",stage="BETA"} 1
informer_store_resource_version{group="",name="kube-controller-manager",resource="pods",version="v1"} 1222
informer_store_resource_version{group="apps",name="kube-controller-manager",resource="daemonsets",version="v1"} 1198
informer_store_resource_version{group="apps",name="kube-controller-manager",resource="replicasets",version="v1"} 1256
informer_store_resource_version{group="apps",name="kube-controller-manager",resource="statefulsets",version="v1"} 1211
informer_store_resource_version{group="batch",name="kube-controller-manager",resource="jobs",version="v1"} 1226
replicaset_controller_stale_sync_skips_total{group="apps",resource="replicasets"} 3
```

The `-k` flag is there again because the call is on loopback inside the node
container. Do not copy it to a real endpoint.

Two names differ from the post. The post calls the cache gauge
`store_resource_version`, and the lab shows `informer_store_resource_version`.
The skip counters are named per controller, such as
`replicaset_controller_stale_sync_skips_total`. Use the names your version
emits, and check them with the scrape above before you build a dashboard on
them.

#### Step 14: leader handover

The controller runs as two replicas. One holds the Lease and leads. The other
waits. The Lease duration is 15 seconds. The lab times two handovers, and both
delete the leader Pod. The controller's `--release-on-cancel` flag defaults to
true, so the first handover uses it. For the second, the script patches the
Deployment to add `--release-on-cancel=false`, which is also the
controller-runtime default:

```bash
kubectl -n p11-14-ctl patch deploy/shelf-controller --type=json -p '[{"op":"add","path":"/spec/template/spec/containers/0/args/-","value":"--release-on-cancel=false"}]'
kubectl -n p11-14-ctl rollout status deploy/shelf-controller --timeout=120s
```

The handover is measured with a small function in the script. It reads the
leader from the Lease, deletes that Pod, and polls the Lease until the holder
is another Pod:

```bash
holder() { kubectl -n p11-14-ctl get lease shelf-controller.lab.bookstore.example -o jsonpath='{.spec.holderIdentity}' | sed 's/_.*//'; }
old=$(holder); t0=$(date +%s.%N)
kubectl -n p11-14-ctl delete pod "$old" --wait=false
until [ "$(holder)" != "$old" ] && [ -n "$(holder)" ]; do sleep 0.25; done
echo "new leader $(holder) after $(awk -v a="$t0" -v b="$(date +%s.%N)" 'BEGIN{printf "%.0f", b-a}') s"
```

First the lab scales to two replicas and reads the Lease duration:

```bash
kubectl -n p11-14-ctl scale deploy/shelf-controller --replicas=2 && kubectl -n p11-14-ctl rollout status deploy/shelf-controller --timeout=120s | tail -1
kubectl -n p11-14-ctl get lease shelf-controller.lab.bookstore.example -o jsonpath='leaseDurationSeconds={.spec.leaseDurationSeconds}{"\n"}'
```

<!-- gate: output -->
```text
deployment.apps/shelf-controller scaled
deployment "shelf-controller" successfully rolled out
leaseDurationSeconds=15
```

The first handover runs with `--release-on-cancel=true`. On SIGTERM the leader
gives the Lease up itself, so the other replica takes over at once:

<!-- gate: output -->
```text
leader shelf-controller-664d7bb58d-d9qb4 deleted; new leader shelf-controller-664d7bb58d-ql2x2 after 0 s
```

The second runs with `--release-on-cancel=false`, which is the
controller-runtime default. The leader does not give the Lease up, so the
other replica has to wait for the Lease to run out:

<!-- gate: output -->
```text
leader shelf-controller-6bcc58b66-qbldm deleted; new leader shelf-controller-6bcc58b66-2ld5l after 15 s
```

That is under 1 second against 15 seconds. The script counts whole
seconds, so it printed 0 s. The 15 seconds is the Lease expiring. The
lab only tests a clean delete, which sends SIGTERM. It does not test a real
crash, so do not read these numbers as the time a crash would take.

#### Step 15 (deliberate): a stale write refused

This step fails on purpose. Two writers hold the same copy of a Shelf. The
first writer's patch succeeds and moves the object to a new `resourceVersion`.
The second writer then replaces the object from its older copy. The API server
refuses that write.

```bash
kubectl -n p11-14-apps apply -f - <<'YAML' >/dev/null
apiVersion: lab.bookstore.example/v1alpha1
kind: Shelf
metadata:
  name: conflict
spec: {title: Ulysses, isbnSecret: none}
YAML
kubectl -n p11-14-apps get shelf conflict -o json > old.json
kubectl -n p11-14-apps patch shelf conflict --type=merge -p '{"spec":{"title":"Ulysses (2nd ed.)"}}'
kubectl replace -f old.json
```

<!-- gate: output -->
```text
shelf.lab.bookstore.example/conflict patched
Error from server (Conflict): error when replacing "old.json": Operation cannot be fulfilled on shelves.lab.bookstore.example "conflict": the object has been modified; please apply your changes to the latest version and try again
```

The server answers `Conflict` and asks the writer to apply its change to the
latest version. `kubectl replace` sends back the whole object with the version
it read, and the server compares that version with the stored one. The tool in
step 16 avoids this by using server-side apply, which needs no prior read.

#### Step 16: the client-go tool

`shelfctl` is the lab's small client-go tool. It applies a Shelf with
server-side apply, lists the Shelves in a namespace, and watches them.
Server-side apply sends only the fields the tool sets, with no prior read and
no `resourceVersion`. The [server-side apply docs][l10] are quoted in
[00.06][l11].

First build the tool. `shelfctl` is a Go program in the example's module, and
the script builds it into its `bin` directory, which is on the `PATH`:

```bash
(cd src && go build -o ../bin/shelfctl ./cmd/shelfctl)
```

Then clear the conflict object and create a Secret for the ISBN. Then apply
the tool's Shelf, which takes the Secret's name as its last argument:

```bash
kubectl -n p11-14-apps delete shelf conflict --wait=true >/dev/null
kubectl -n p11-14-apps apply -f - <<'YAML' >/dev/null
apiVersion: v1
kind: Secret
metadata:
  name: tool-isbn
  labels: {lab.bookstore.example/shelf-input: "true"}
stringData:
  isbn: "9780000000033"
YAML
shelfctl apply p11-14-apps tool "Go Programming" tool-isbn
```

<!-- gate: output -->
```text
applied shelf/tool generation=1 resourceVersion=1517
```

Next, start a watch. The tool uses a streaming list. The initial state comes
down the watch itself, and a BOOKMARK marks where that state ends. The server
WatchList gate is on through 1.37. The script starts the watch in the
background for 25 seconds, applies a changed title, deletes the Shelf, and
prints what the watch saw:

```bash
shelfctl watch p11-14-apps 25 > watch.out 2>&1 &
sleep 3
shelfctl apply p11-14-apps tool "Go Programming, 2nd ed." tool-isbn >/dev/null
sleep 4
kubectl -n p11-14-apps delete shelf tool --wait=true >/dev/null 2>&1
wait
sed -E 's/rv=[0-9]+/rv=N/' watch.out
```

<!-- gate: output -->
```text
ADDED     tool       rv=N ready=True
BOOKMARK  initial-events-end=true rv=N
MODIFIED  tool       rv=N ready=True
MODIFIED  tool       rv=N ready=True
MODIFIED  tool       rv=N ready=True
DELETED   tool       rv=N ready=True
```

Then apply again, wait for the controller, and list. The field managers show
who wrote what:

```bash
shelfctl apply p11-14-apps tool "Go Programming" tool-isbn
sleep 3
shelfctl list p11-14-apps
kubectl -n p11-14-apps get shelf tool -o jsonpath='{range .metadata.managedFields[*]}{.manager}{" "}{.operation}{"\n"}{end}'
```

<!-- gate: output -->
```text
applied shelf/tool generation=1 resourceVersion=1577
shelf tool       generation=1 ready=True
configmap tool-shelf      data=map[controller:v2 isbn:9780000000033 title:Go Programming]
shelfctl Apply
shelf-controller Update
shelf-controller Update
```

`shelfctl Apply` owns the fields the tool sets. The two `shelf-controller
Update` entries are the controller's own writes.

#### Step 17: the same in Python

The same apply, list and watch in Python use the `kubernetes` client 37.0.3,
installed from hash-pinned requirements. The apply is a
`patch_namespaced_custom_object` call with
`_content_type="application/apply-patch+yaml"` and `force=True`. That makes
the Python tool a server-side apply writer, under its own field manager.

```bash
./venv/bin/python src/python/shelfctl.py apply p11-14-apps tool "Python Programming" tool-isbn
sleep 3
./venv/bin/python src/python/shelfctl.py list p11-14-apps
kubectl -n p11-14-apps get shelf tool -o jsonpath='{range .metadata.managedFields[*]}{.manager}{" "}{.operation}{"\n"}{end}'
```

<!-- gate: output -->
```text
applied shelf/tool generation=2 resourceVersion=1589
shelf tool       generation=2 ready=True
configmap tool-shelf      data={'controller': 'v2', 'isbn': '9780000000033', 'title': 'Python Programming'}
shelfctl Apply
shelfctl-py Apply
shelf-controller Update
shelf-controller Update
```

A five-second watch from the Python tool shows the same ADDED event as the Go
tool:

```bash
./venv/bin/python src/python/shelfctl.py watch p11-14-apps 5
```

<!-- gate: output -->
```text
ADDED     tool       rv=N ready=True
```

The Python tool appears as `shelfctl-py`, listed next to `shelfctl`.

#### Step 18: footprint

The last check is what the cluster costs to run. The cluster is one kind node.
Docker reports the node container's memory at the end of the run, and the
node's cgroup records its peak. Memory pressure is read from the kernel's
pressure file.

```bash
docker stats --no-stream --format '{{.Name}} {{.MemUsage}}' p11-14-ctl-control-plane
docker exec p11-14-ctl-control-plane sh -c 'echo "node cgroup memory.peak: $(( $(cat /sys/fs/cgroup/memory.peak) / 1048576 )) MiB"' 2>/dev/null || echo "node cgroup memory.peak: not available on this host"
cat /proc/pressure/memory 2>/dev/null || echo "(no /proc/pressure/memory on this host)"
```

<!-- gate: output -->
```text
p11-14-ctl-control-plane 627.8MiB / 15.33GiB
node cgroup memory.peak: 1457 MiB
some avg10=0.00 avg60=0.00 avg300=0.00 total=94
full avg10=0.00 avg60=0.00 avg300=0.00 total=90
```

The node container used 628 MiB at the end. Its cgroup peak was 1457 MiB,
which includes the image loads. Memory pressure stayed near zero: the `total`
stall time was 94 microseconds for `some` and 90 for `full`. These are one
recorded run, so treat them as the scale of the cost, not a budget. The
controller itself used 50 MiB, as step 13 shows. Step 19 of the lab deletes
the cluster when the script exits.

#### What did not work the first time

The recorded run is the tenth of the lab's runner runs. These are the
failures that sent the lab back to the script, and each one is fixed:

- The harness leak check read `setup-envtest@v0.25.3` as an email address. The
  script now prints the command with `$SETUP_ENVTEST_V` in place of the
  version.
- The header of the transcript named the wrong chapter path.
- A Chainsaw assertion sat in the wrong place. A check such as
  `(status.observedGeneration == metadata.generation): true` inside `status:`
  is evaluated against `status`, which cannot see `metadata`. It belongs at
  the root of the assert file.
- The kubeconform schema came out empty. `kubectl create --dry-run=client`
  still asks the API server. `cmd/crd2schema` replaced it.
- `--grace-period=0 --force` did not simulate a crash. The kubelet still sent
  SIGTERM, and the handover took 1 s.
- The Python client call was wrong. The generated `call_api` rejected
  `query_params`, and the lab uses `patch_namespaced_custom_object` with
  `field_manager` and `force` instead.
- Chainsaw's log carries backspace characters. `cs()` in the script strips
  them.
- The read-your-writes test first wrote with a different client from the one
  it read with, and it still missed reads with the option on.
- In the fourth run, the step 13 commands were not in the transcript (the
  script printed a placeholder), and the step 2 line claimed the script
  checked the tarball. The script now prints the real
  commands, and the line says it compares the index entry with the pin. The
  fifth run was the recording until the second review.
- The second review found that the idempotence test compared only the Shelf's
  resourceVersion and that the transcript's `sed` hid the ConfigMap's. The test
  now fails on either, the `sed` is gone and the real numbers print. The
  review also asked for two security checks that the lab only claimed: a
  valid token without the `/metrics` grant, and `kubectl auth can-i` for
  Secrets in two namespaces. The script now runs both, and refuses to start if
  an image tagged `shelf-controller:v1`, `:v2` or `:v2-bug` already exists.
- The pull request's CI then failed three checks that the lab could not show.
  The Dockerfile copied a binary built on the host, so the CI image job, which
  builds every Dockerfile from its own directory, found no binary to copy. The
  Dockerfile is now a multi-stage build and step 8 builds inside Docker. The
  module scan and Trivy found advisories in indirect dependencies (`grpc`,
  `x/net`, `x/text` and the OpenTelemetry modules), so `go.mod` moves them to
  the fixed releases and `govulncheck` reports none for the module. The lab was
  run again with both changes.
  The seventh run was the recording until the security review.
- An automated security review found the two confused-deputy flaws that the
  section on [the confused deputy](#the-controller-as-a-confused-deputy)
  describes: a Shelf could copy the `isbn` key of any Secret in its namespace,
  and a Shelf could take over a ConfigMap named after it. The fix is in the
  controller, in six new tests and in steps 12b and 12c, and the lab's
  Secrets now carry the opt-in label. The eighth run recorded it. The receipt
  carried a `managed-by` label that put every receipt into `shelfctl list`, so
  the label was dropped and the lab ran again. The ninth run was the
  recording until the review of that fix.
- That review found three more things. The chapter's `finalize` listing still
  had the `managed-by` label that the code had dropped. A Shelf deleted
  while its namespace was terminating never finished deleting, because the
  receipt create was refused for ever. And no test failed when the
  `resourceVersion` line was removed from `writeConfigMap`, because the
  existing test called the API server directly. `finalize` now treats a
  terminating namespace as nothing to write, and two new tests cover that and
  `writeConfigMap` itself. The chapter says that a ConfigMap carrying the
  receipt label can stop the receipt, and that the lab accepts it. The tenth
  run is the recording.
- The lab now stops where a silent check does not hold. `go mod verify`, the
  checked `kube-apiserver` from `setup-envtest` and the hash-pinned Python
  install each print their result in the transcript, and each has a second,
  silent check after it that ends the script with a one-line reason.

The envtest part, the API server and etcd from step 2, was not measured for
memory. Only the Part B footprint above has numbers.

## Cited, not run

Nothing in this list was run in the lab. Each line says where the claim comes
from.

- **kubectl-validate.** Cited in one line only. The latest release is v0.0.4
  (2024-05-29). Source: the [kubectl-validate releases][kv-releases].
- **Watches with `EnqueueRequestsFromMapFunc` and a field index, and
  `MaxConcurrentReconciles` above 1 with a custom `RateLimiter`.** The lab
  runs one worker and fixes the planted bug with `RequeueAfter`. Source: the
  [Kubebuilder book][kb-book] and controller-runtime's
  [`pkg/controller/controller.go`][cr-controller] at v0.25.3.
- **Stronger designs for the Secret flaw.** A Shelf that references only
  Secrets the controller itself creates, and a ValidatingAdmissionPolicy that
  refuses a Shelf whose author may not `get` the named Secret, using the
  `authorizer` variable in its CEL expressions. Neither was built or run.
  Source: the [ValidatingAdmissionPolicy page][vap]. A Role `resourceNames`
  rule with `get` and an uncached read was not run either. Source: the
  [RBAC reference][rbac-ref].
- **The client-go `ConsistencyStore` API** (`WroteAt`, `EnsureReady`,
  `Clear`), for informer authors. The lab shows the mitigation only through
  kube-controller-manager's gates and metrics, and through controller-runtime's
  read-your-writes option. Source: the [1.36 post][post-136].
- **The `MonitorInformerStaleness` gate.** It appears only on the [KEP 5647
  page][kep] and not on the feature gates page, so the chapter does not teach
  it.
- **A real crash or a node loss during leader handover.** The lab used a clean
  exit that does not release the Lease, with `--release-on-cancel=false`. A
  `--grace-period=0 --force` delete still sent SIGTERM and gave 1 s, so it was
  dropped. Source for the Lease semantics: the [Lease concept page][leases] and
  controller-runtime's [`pkg/manager/manager.go`][mgr] at v0.25.3.
- **Other lease, renew and retry values, the ratio rule, and coordinated
  leader election.** The lab used the defaults, so none of these was run,
  and the lease timing subsection is read from source. The ratio rule is in
  client-go's [leaderelection.go][cgo-le]. The defaults are in
  controller-runtime's [internal.go][crt-mgr]. The alpha gates
  `ControllerManagerReleaseLeaderElectionLockOnExit` (1.36) and
  `LeaderElectionRecovery` (1.38) are in the [kube-controller-manager
  reference][kcm-ref], on the [feature gates page][gates] and on the
  [Lease concept page][leases]. The 1.38 gate is newer than the 1.37 cluster
  the lab ran, so it is cited only. Coordinated leader election is on the
  [Kubernetes docs page][coord-le].
- **A Kubebuilder Ginkgo e2e suite and controller-runtime fake-client unit
  tests.** Source: the [Kubebuilder book][kb-book] and the
  [fake client package][cr-fake].
- **The envtest part on an Apple Silicon Mac, in a committed transcript.**
  Only the linux-amd64 runner recording is committed. The recording lists
  darwin-arm64 envtest 1.37.0. An earlier revision of the script fetched
  envtest 1.37.0 for darwin-arm64 and ran the unit tests on a Mac in one
  development run that is not committed. That revision had different step
  numbers, and its Chainsaw `reconcile` test failed on the Mac, so the chapter
  makes no Mac claim for Chainsaw. The script holds the darwin-arm64 pins for
  Go, kind, Chainsaw, kubeconform and envtest, and the current revision has
  not been run on a Mac.
  Source: the [envtest-v1.37.0 release][envtest-rel].
- **Packaging a kubectl plugin and shipping it through krew, and draining
  through the eviction API from client-go.** Not built and not run. Source: the
  [kubectl plugin docs][kubectl-plugins] and [krew][krew].
- **An egress NetworkPolicy for the controller.** Only a default-deny ingress
  policy is applied. Egress to the API server depends on the CNI, and
  [02.06][ch-02-06] owns policy design.
- **Memory of the envtest part** (kube-apiserver and etcd). It was not
  measured. Only the kind part of the lab has a measured footprint.

## How it works under the hood

A reconciler does not call the API server to read an object. `Get` and
`List` read a local cache, and writes still go to the API server. The
reflector, the informer, the indexer and the work queue that keep that cache
current are toured in [08.05](../08-day-2-operations/05-operators-and-crds.md);
read that first. The cache post [cache-post] describes the same path from the
controller side. This section adds only what is new in this chapter's
versions:

- **Streaming list.** A watch with `sendInitialEvents=true` can replace the
  separate list. The server sends ADDED events for the existing objects, then
  a BOOKMARK. The bookmark carries the synced `resourceVersion`
  [streaming]. The API doc says the feature is stable in 1.38. The server
  `WatchList` gate is Beta from 1.34 to 1.37. The lab's step 16 shows the
  same pattern from client-go: an ADDED for the existing object, then a
  BOOKMARK annotated `k8s.io/initial-events-end=true`. The reflector that
  consumes it is in client-go (`tools/cache/reflector.go` at v0.37.2)
  [reflector].
- **DeltaFIFO.** The `AtomicFIFO` gate, Beta and on in 1.36, applies a batch
  such as the initial list to the queue as one atomic step. The
  `UnlockWhileProcessingFIFO` gate is Beta and on in 1.36 as well [post-136].
- **Work queue limiter.** client-go's default controller rate limiter takes
  the larger of a per-item exponential backoff from 5 ms up to 1000 s and an
  overall bucket of 10 per second with a burst of 100 [rate-limit].
  controller-runtime v0.25.3 applies it only with the priority queue off. With
  the priority queue, on by default, a controller gets the per-item limiter
  alone.
- **Priority queue.** controller-runtime v0.25.3 uses a priority queue for
  the controller. The `workqueue_depth` metric carries a `priority` label.
  The lab saw `-100` and `0` on it (step 13). `Result.Priority` is the field
  that sets the priority [reconcile].

Resync is the periodic replay of every object the informer holds. The replay
comes from the local cache and does not call the API server [cache-post].
A resync is a chance for a controller to act again. It does not refresh the
data.

The 1.36 skip rule and the experimental read-your-writes option are two
answers to the same problem, and the stale-cache section above shows both
with the lab's numbers: 3 skips counted by the ReplicaSet controller (step
13b), and 10 of 300 reads missing without the option against 0 with it (step
3).

## Production notes

> **In production:** scope the cache and the RBAC to the namespaces the
> controller serves. The cache holds every object of a type it watches, and
> cache size drives memory [cache-post]. A ClusterRole that lets the
> controller list and watch everywhere reads far more than it needs. A Role
> per namespace, and a cache with the same namespaces, keeps both small.

> **In production:** run two replicas and a PodDisruptionBudget. The
> step 14 run used two replicas and one Lease, so only one replica acts at a
> time. The budget keeps one replica up during a node drain. Pod disruption
> budgets are covered in [06.05][ch-06-05].

> **In production:** `LeaderElectionReleaseOnCancel` is safe only when the
> binary exits straight after the manager stops. The manager gives up the
> Lease as it stops. If the process keeps running after that, a second
> replica can take over while this one still reconciles. The option is
> documented in `pkg/manager/manager.go` at v0.25.3 [mgr].

> **In production:** check the lease numbers against your API latency. The
> v0.25.3 defaults are a 15 s lease, a 10 s renew deadline and a 2 s retry
> period [lease-defaults]. A leader that cannot renew within the deadline
> loses the lease. If API calls are slow, the process exits at the renew
> deadline, so a slow API shows as Pod restarts and a rising
> `leaseTransitions`. See
> [lease timing](#lease-timing-three-numbers-and-what-each-trades).
> Measure the latency first, then set the numbers.

> **In production:** upgrade in this order: the CRD first, then the
> controller. Keep a rollback path and test it. The step 10 test starts v1,
> lets it build objects, and then replaces v1 with v2 without recreating
> them. The order of a CRD version change, and which of its steps can be undone, are
> in [11.13](13-crd-validation-versions-and-storage-migration.md).

> **In production:** run envtest, kubeconform and Chainsaw in CI. The
> pipeline steps are in [07.03][ch-07-03]. Run them on each pull request, not
> only before a release.

> **In production:** a controller is a deputy for everyone who can write its
> objects. Do not let a field of a custom resource pick a Secret or a name to
> write to without a check that the author is allowed it. The Shelf controller
> reads only Secrets that opted in, and it writes only ConfigMaps it made or
> already controls. Treat any field that names another object as untrusted
> input.

> **In production:** keep the checksum pins current. This chapter pins
> setup-envtest, Go, kind, Chainsaw and kubeconform by SHA-256. A new release
> needs a new pin and a new checksum, both taken from the release's own
> files, not copied from a mirror.

> **In production:** alert on the metrics. At least watch
> `controller_runtime_reconcile_errors_total`, `workqueue_depth` and the
> `stale_sync_skips_total` counter. The alert rules are covered in
> [06.08][ch-06-08].

> **In production:** read-your-writes is experimental in v0.25.3. Do not
> depend on it for correctness until it is stable. It also does not work
> when a resource has more than one namespace configured [cr-client].

The metrics endpoint is a security surface of its own. An unauthenticated
request to the secure metrics port returns 401, a valid token without the
grant returns 403, and a token with `get` on the non-resource URL `/metrics`
returns the data. The lab reads the controller's
own metrics the same way (step 13). Keep the endpoint on secure serving with
the authentication and authorization filter, and grant only that URL.

## Quick Reference

Lab commands, copied from the transcript. They pin the envtest binaries and
run the unit tests:

```bash
go install sigs.k8s.io/controller-runtime/tools/setup-envtest@$SETUP_ENVTEST_V 2>&1 | grep -v '^go: downloading'; setup-envtest version
setup-envtest list --os darwin --arch arm64 --bin-dir envtest | head -3
(cd src && go test ./internal/shelf/ -v -count=1 2>&1 | grep -E '^(=== RUN|--- |    shelf_test|PASS|FAIL|ok)' | sed -E 's/\(([0-9.]+)s\)/(Ns)/; s/^ok.*/ok (package)/')
```

Check the manifests offline against the 1.37.2 schemas, with a schema for
the custom resource from the CRD. It needs `schemas/shelf_v1alpha1.json` and
`shelf-ok.yaml` from step 5:

```bash
kubeconform -strict -summary -kubernetes-version 1.37.2 -schema-location default -schema-location 'schemas/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json' src/deploy/controller.yaml shelf-ok.yaml
```

Read the lease duration the controller asked for:

```bash
kubectl -n p11-14-ctl get lease shelf-controller.lab.bookstore.example -o jsonpath='leaseDurationSeconds={.spec.leaseDurationSeconds}{"\n"}'
```

Run the Chainsaw tests for a directory. The flag is `--test-dir`, and the
command is `chainsaw test` in the chainsaw docs [chainsaw]. The lab wrapper
is named `cs` in the transcript.

The secure forms, one per topic:

- **Metrics.** `SecureServing: true` and
  `FilterProvider: filters.WithAuthenticationAndAuthorization` in
  `metricsserver.Options`.
- **Scrape token.** A ServiceAccount token whose ClusterRole grants `get` on
  the non-resource URL `/metrics`, and nothing else.
- **Cache.** Namespaces set to the ones the controller serves.
- **Leader handover.** `LeaderElectionReleaseOnCancel` on, and only when the
  binary exits after the manager stops.
- **Retry later.** `ctrl.Result{RequeueAfter: d}`, not the deprecated
  `Requeue`.
- **Secrets a Shelf names.** Read only a Secret that carries the opt-in label
  `lab.bookstore.example/shelf-input: "true"`; refuse the rest with
  `SecretNotAllowed`.
- **Objects a Shelf writes.** Read first. Create what is absent, apply with
  `ForceOwnership` and the `resourceVersion` only what `IsControlledBy` the
  Shelf, and report `ConfigMapConflict` for the rest. Give the receipt a
  generated name and a UID label.
- **Permanent failure.** `reconcile.TerminalError`, so the controller stops
  requeuing.
- **Stale write.** Retry a 409 on the latest version: from the API server
  when freshness matters, from the cache when read-your-writes covers it.
- **Schema check.** `kubeconform -strict` with the CRD-derived schema.

A minimal reconcile skeleton, with no sync logic:

```go
func (r *ShelfReconciler) Reconcile(ctx context.Context, req ctrl.Request) (ctrl.Result, error) {
	var obj Shelf // your API type
	if err := r.Get(ctx, req.NamespacedName, &obj); err != nil {
		return ctrl.Result{}, client.IgnoreNotFound(err)
	}

	// Compare the observed state with the desired state, write only what
	// changed, and record the result in status. For a dependency that may
	// arrive later, return ctrl.Result{RequeueAfter: d}, nil.

	return ctrl.Result{}, nil
}
```

The checklist before you merge a controller:

- The cache and RBAC cover only the namespaces the controller serves.
- `/metrics` needs a token, and the only grant is `get` on `/metrics`.
- Every transient wait is a `RequeueAfter`, or a watch that wakes the
  controller. Nothing waits in a loop.
- A 409 retry reads the latest version before it writes, from the API server
  when freshness matters.
- Leader election uses two replicas, one Lease, and a PodDisruptionBudget.
- Lease numbers: lease duration above renew deadline, and renew deadline
  above 1.2 times the retry period. Watch `leaseTransitions` before you
  change them.
- envtest, kubeconform and Chainsaw run in CI on every change.
- Checksum pins match the release files they were taken from.

## Test your understanding

1. Why does `/metrics` need a token, and what grants it?

    <details><summary>Show answer</summary>

    The secure filter
    checks the bearer token with TokenReview and checks the request with
    SubjectAccessReview. A ClusterRole grants `get` on the non-resource URL
    `/metrics` to the scraper's ServiceAccount. A request with no token gets
    401, and a valid token that lacks the grant gets 403 (step 13).

    </details>

2. Why a Role and a scoped cache?

    <details><summary>Show answer</summary>

    The controller needs list and watch only
    in the namespaces it serves. A cache that covers every namespace holds
    every object of the type in memory, and cache size drives memory. Both the
    RBAC and the cache should cover the same set of namespaces.

    </details>

3. What does the `-k` curl prove, and what does it not?

    <details><summary>Show answer</summary>

    `-k` skips
    certificate verification. The lab uses it because the certificate is
    self-signed on loopback, as the command's comment says. The 401 proves
    that the port speaks TLS and asks for a token. It does not prove that the
    server is the controller, because the client never checked. The bearer
    token was sent to a server nobody verified. Trust the CA before you send
    a token.

    </details>

4. What must a 409 retry read, and from where?

    <details><summary>Show answer</summary>

    A 409 means the write carried
    an old `resourceVersion`, so the retry must read the latest version. The
    cache is where the old version came from, and it can return that same
    version for a short time, so a cached retry may conflict again. A read
    from the API server returns the current version at the price of one call
    per attempt. With read-your-writes on, a cached re-read is enough for
    conflicts that the controller's own writes cause.

    </details>

5. Why is `RequeueAfter` the fix, and what is the other fix?

    <details><summary>Show answer</summary>

    A Secret that
    arrives later causes no event for the controller unless something watches
    Secrets. `RequeueAfter` asks for another pass after a delay, so the
    controller checks again without a watch. The other fix is a watch on
    Secrets that maps each Secret to its Shelf, with
    `EnqueueRequestsFromMapFunc` and a field index. That path is cited, not
    run.

    </details>

6. What does the 1.36 rule do when the cache is behind?

    <details><summary>Show answer</summary>

    The controller does
    not sync the object. It skips and tries again later. The skip is counted
    in `<controller>_stale_sync_skips_total`.

    </details>

7. Why did the release run take under 1 s, and the run without release 15 s?

    <details><summary>Show answer</summary>

    With `--release-on-cancel=true`, the leader gives up the Lease on SIGTERM,
    so the standby takes over at its next attempt. Without it, the Lease must
    run out. The lease is 15 s, and the standby waits for it to expire before
    it takes over (step 14).

    </details>

8. What can an upgrade test not see?

    <details><summary>Show answer</summary>

    The step 10 test starts v1, builds the
    objects, and then replaces v1 with v2. It does not see a fault that only
    shows when v2 creates objects from scratch, or a timing fault under load.
    The test covers one path through the upgrade and nothing else.

    </details>

9. What makes kubeconform reject a misspelt custom-resource field?

    <details><summary>Show answer</summary>

    Two
    things. The schema must be derived from the CRD, and it must be closed.
    `crd2schema` closes the nested objects with `additionalProperties: false`,
    and `-strict` then rejects a field the schema does not name. The template
    `schemas/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json` finds the schema
    for each kind (step 5).

    </details>

10. A person who may create Shelves and read ConfigMaps, but not Secrets,
    names someone else's Secret in a Shelf. What stops the copy, and what does
    not?

    <details><summary>Show answer</summary>

    The controller reads only Secrets that carry the opt-in label, so any
    other gets `SecretNotAllowed` and nothing is written (step 12b). A Role
    cannot do it: it does not match labels, and `resourceNames` limits `list`
    and `watch` only for a client that sends a `metadata.name` field selector.
    The copy into a ConfigMap is safe here only because the value is a public
    ISBN.

    </details>

11. A Shelf is named after an existing ConfigMap. Why is the apply with
    `ForceOwnership` the danger, and what does the controller do now?

    <details><summary>Show answer</summary>

    Force
    settles every conflict in the controller's favour, so the Shelf takes the
    fields and adds an owner reference, and deleting the Shelf then deletes
    the ConfigMap. The controller reads the object first and writes only one
    that does not exist or that it controls, and otherwise reports
    `ConfigMapConflict` (step 12c).

    </details>

12. Why must the renew deadline stay below the lease duration, and what
    stands in the gap?

    <details><summary>Show answer</summary>

    The leader gives up when renewals keep failing for the
    renew deadline, and the process exits ([internal.go][crt-mgr]). A standby
    may take over only after the lease duration has passed since it last saw
    a change. client-go rejects a configuration where the lease duration is
    not above the renew deadline. The leader gives up `RetryPeriod` plus
    `RenewDeadline` after its last renew, 12 s at the defaults, and a
    standby waits 15 s from the renew it saw, so with release off the margin
    is about 3 s, minus the time the renew request took. With release on
    cancel, the lab's default, the 3 s does not apply. The release can take
    up to one renew deadline while the controllers still run, so the
    worst-case exit is `RetryPeriod` plus two renew deadlines, 22 s at the
    defaults, 7 s after a standby may act. A release that succeeds lets the
    standby act at its next poll. This answer is from the code, not from a
    run.

    </details>

13. Why can a handover with release on cancel still take about a retry
    period?

    <details><summary>Show answer</summary>

    A release writes an empty holder and a duration of 1 s, so a
    standby takes the Lease at its next poll, not at once. The interval
    between polls is 2.0 to 4.4 s at the defaults, so the wait is between 0
    and 4.4 s. This answer is from the code, not from a run. The 0 s in step
    14 is one sample, not a bound.

    </details>

## Further reading

- The Kubebuilder book, [kb-book].
- controller-runtime, [cr-repo]. Its v0.25.3 tag is the version this chapter
  reads.
- The Kubernetes blog, 2026-04-28: the 1.36 staleness post, [post-136].
- The Kubernetes blog, 2026-07-29: the controller-runtime cache post,
  [cache-post].
- The Chainsaw docs, [chainsaw].
- The kubeconform README, [kubeconform].
- The setup-envtest README, [setup-envtest].
- client-go, [client-go], and the Python client, [py-client].
- KEP 5647, [kep].
- The client-go `leaderelection` package at v0.37.2, [cgo-le].
- The Lease API reference, [lease-api].
- The kube-controller-manager reference, [kcm-ref] (the v1.38 page as of
  2026-12-21; the flag wording is the same in v1.37), and its
  [v1.37 copy][kcm-ref-137].
- Martin Kleppmann, "How to do distributed locking" (2016), [kleppmann].

[l1]: ../examples/controller-engineering/internal/shelf/reconciler.go
[l2]: ../examples/controller-engineering/internal/shelf/types.go
[l3]: ../examples/controller-engineering/internal/shelf/requeue.go
[l4]: ../examples/controller-engineering/internal/shelf/requeue_bug.go
[l5]: ../examples/controller-engineering/deploy/crd.yaml
[l6]: https://kubernetes.io/docs/concepts/architecture/garbage-collection/
[l7]: https://github.com/kubernetes/client-go/blob/v0.37.2/util/workqueue/default_rate_limiters.go
[l8]: https://github.com/kubernetes-sigs/controller-runtime/blob/v0.25.3/pkg/reconcile/reconcile.go
[l9]: https://github.com/kubernetes-sigs/controller-runtime/blob/v0.25.3/pkg/client/interfaces.go
[l10]: https://kubernetes.io/docs/reference/using-api/server-side-apply/#using-server-side-apply-in-a-controller
[l11]: ../00-foundations/06-declarative-api-model.md
[l12]: ../examples/controller-engineering/internal/shelf/render.go
[rbac-ref]: https://kubernetes.io/docs/reference/access-authn-authz/rbac/
[vap]: https://kubernetes.io/docs/reference/access-authn-authz/validating-admission-policy/
[blog136]: https://kubernetes.io/blog/2026/04/28/kubernetes-v1-36-staleness-mitigation-for-controllers/
[gates]: https://kubernetes.io/docs/reference/command-line-tools-reference/feature-gates/
[kep]: https://www.kubernetes.dev/resources/keps/5647/
[crt-client]: https://github.com/kubernetes-sigs/controller-runtime/blob/v0.25.3/pkg/client/client.go
[leases]: https://kubernetes.io/docs/concepts/architecture/leases/
[crt-mgr]: https://github.com/kubernetes-sigs/controller-runtime/blob/v0.25.3/pkg/manager/internal.go
[crt-config]: https://github.com/kubernetes-sigs/controller-runtime/blob/v0.25.3/pkg/client/config/config.go
[cgo-config]: https://github.com/kubernetes/client-go/blob/v0.37.2/rest/config.go
[cgo-req]: https://github.com/kubernetes/client-go/blob/v0.37.2/rest/request.go
[streaming]: https://kubernetes.io/docs/reference/using-api/api-concepts/#streaming-lists
[kb-metrics]: https://book.kubebuilder.io/reference/metrics-reference.html
[cluster-cfg]: ../examples/security-lab/kind/cluster-restricted-default.yaml
[kb-book]: https://book.kubebuilder.io/
[cr-controller]: https://github.com/kubernetes-sigs/controller-runtime/blob/v0.25.3/pkg/controller/controller.go
[post-136]: https://kubernetes.io/blog/2026/04/28/kubernetes-v1-36-staleness-mitigation-for-controllers/
[cache-post]: https://kubernetes.io/blog/2026/07/29/controller-runtime-cache-explained/
[reflector]: https://github.com/kubernetes/client-go/blob/v0.37.2/tools/cache/reflector.go
[rate-limit]: https://github.com/kubernetes/client-go/blob/v0.37.2/util/workqueue/default_rate_limiters.go
[reconcile]: https://github.com/kubernetes-sigs/controller-runtime/blob/v0.25.3/pkg/reconcile/reconcile.go
[cr-client]: https://github.com/kubernetes-sigs/controller-runtime/blob/v0.25.3/pkg/client/client.go
[mgr]: https://github.com/kubernetes-sigs/controller-runtime/blob/v0.25.3/pkg/manager/manager.go
[lease-defaults]: https://github.com/kubernetes-sigs/controller-runtime/blob/v0.25.3/pkg/manager/internal.go
[chainsaw]: https://kyverno.github.io/chainsaw/latest/
[kubeconform]: https://github.com/yannh/kubeconform/blob/v0.8.0/Readme.md
[setup-envtest]: https://github.com/kubernetes-sigs/controller-runtime/blob/v0.25.3/tools/setup-envtest/README.md
[client-go]: https://github.com/kubernetes/client-go
[py-client]: https://github.com/kubernetes-client/python
[cr-repo]: https://github.com/kubernetes-sigs/controller-runtime
[ch-06-05]: ../06-production-readiness/05-reliability-and-disruptions.md
[ch-06-08]: ../06-production-readiness/08-platform-alerting-and-prometheus-at-scale.md
[ch-07-03]: ../07-delivery/03-cicd-pipeline.md
[ch-05-02]: ../05-security/02-pod-security.md
[ch-02-06]: ../02-networking/06-network-policies.md
[ch-01-01]: ../01-core-workloads/01-pods.md
[kv-releases]: https://github.com/kubernetes-sigs/kubectl-validate/releases
[cr-fake]: https://pkg.go.dev/sigs.k8s.io/controller-runtime/pkg/client/fake
[envtest-rel]: https://github.com/kubernetes-sigs/controller-tools/releases/tag/envtest-v1.37.0
[kubectl-plugins]: https://kubernetes.io/docs/tasks/extend-kubectl/kubectl-plugins/
[krew]: https://krew.sigs.k8s.io/
[envtest-index]: https://raw.githubusercontent.com/kubernetes-sigs/controller-tools/master/envtest-releases.yaml
[cs-test]: https://kyverno.github.io/chainsaw/latest/reference/commands/chainsaw_test/
[run-url]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/50462471654
[cr-consistency]: https://github.com/kubernetes-sigs/controller-runtime/blob/v0.25.3/pkg/client/consistency.go
[cgo-le]: https://github.com/kubernetes/client-go/blob/v0.37.2/tools/leaderelection/leaderelection.go
[lease-api]: https://kubernetes.io/docs/reference/kubernetes-api/cluster-resources/lease-v1/
[kcm-ref]: https://kubernetes.io/docs/reference/command-line-tools-reference/kube-controller-manager/
[kcm-ref-137]: https://v1-37.docs.kubernetes.io/docs/reference/command-line-tools-reference/kube-controller-manager/
[kleppmann]: https://martin.kleppmann.com/2016/02/08/how-to-do-distributed-locking.html
[coord-le]: https://kubernetes.io/docs/concepts/cluster-administration/coordinated-leader-election/
[shelf-main]: ../examples/controller-engineering/cmd/shelf-controller/main.go
