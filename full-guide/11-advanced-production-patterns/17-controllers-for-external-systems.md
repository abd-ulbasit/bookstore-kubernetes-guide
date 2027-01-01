# Controllers for external systems

> A controller whose real state lives outside the cluster, behind an API that
> is slow, eventually consistent, rate limited and costs money. The ID goes to
> status first, a create carries an idempotency key, an existing bucket is
> adopted by tag, a finalizer holds the delete until the cloud confirms it,
> and a resync finds drift. A fake API with those faults, the controller's
> events and the API's own log are the evidence.

**Estimated time:** ~40 min read · ~25 min hands-on (the lab is scripted; the
recorded run took about 7 minutes)

**Prerequisites:** [11.02](02-operator-development.md): the Bookstore
operator and the scaffold · [11.13][c13]:
spec, status and conditions · [11.14][c14]:
reconcile correctness, envtest, read-your-writes ·
[08.05][d08]: finalizers and
deletion · [05.02][s02]: the baseline's fields.
[11.15][c15] is the sibling that owns
composition with Crossplane. It is not a prerequisite.

**You'll know after this:**

- write the external ID to status before anything else can fail
- make a create safe to repeat with an idempotency key, and say why a lookup
  by tag cannot do it alone
- tell a read that lags from a delete
- choose Delete or Orphan, and Recreate or Report, and say what each costs
- read a 429 storm in the API's log, and say what the work queue's backoff
  buys and what it costs
- say where ACK, Config Connector, Azure Service Operator and Crossplane keep
  the external ID, and how each handles deletion, adoption and drift

<!-- tags: controllers, operators, finalizers, idempotency, rate-limiting, backoff, drift, adoption, external-resources, controller-runtime, envtest, ack, crossplane, config-connector, azure-service-operator -->

## Why this exists

[11.02][c02] builds an operator. [11.13][c13] designs its CRD, and [11.14][c14]
shows how to prove that its reconcile loop converges. Those chapters assume
the state the loop manages lives in the cluster. A Deployment's status is
written to etcd, and the controller reads it back and gets the same answer.

This chapter takes the other case. The controller manages a cloud bucket, a
database or a DNS record. The truth sits in a system the API server cannot
see, and that system does not always answer the way etcd does. Four problems
follow from that.

**Create returns before the work is done.** A cloud call can return while the
resource is still being made. A controller that reads the return as success
marks the object Ready too early. A controller that reads it as failure
retries and risks a second resource.

**A read right after a write can say NotFound.** AWS documents this for EC2.
A command issued right after a create can fail with a NotFound error, and the
page says plainly: "This does not mean the instance does not exist" ([EC2
eventual consistency][ec2-eventual]). A controller that reads NotFound and
creates again makes a duplicate. A controller that reads NotFound during a
delete and drops its finalizer leaks the bucket that was made.

**A retry can make a second bucket.** The first create may succeed while the
response is lost. The retry then creates again. EC2 answers this with a
`ClientToken`, a "unique, case-sensitive string of up to 64 ASCII
characters" ([EC2 idempotency][ec2-idem]). A retry with the same token and the
same parameters succeeds without doing more work. The same token with
different parameters fails with `IdempotentParameterMismatch`.

**The API throttles.** A 429 response means the client "has sent too many
requests in a given amount of time". The response "MAY include a Retry-After
header" ([RFC 6585, section 4][rfc6585]). The header is optional, so the
controller cannot count on it. If every controller retries on the same
schedule, they hit the limit together again and again. The fix is a delay
that differs per item, with jitter.

The lab runs all four against a fake cloud API. Step 3 gives that API an
asynchronous create, a lagging read, a replayed key, a 429, a 500 and an
outage. Step 4 runs the controller's tests against a real API server, with the
fake cloud API in the same process. The rest of the chapter shows each
failure and the control that answers it.

This chapter owns a controller whose state is outside the cluster. The
operator itself is in [11.02][c02]. The CRD is in [11.13][c13]. Reconcile
correctness and testing are in [11.14][c14]. Composing resources with Crossplane
is the sibling topic in [11.15][c15], and it is read on its own. Here the
question is narrower: what the controller must do when the thing it manages
cannot be trusted to answer at once. A process that runs its steps once and
ends, such as an order, is in
[20.08](../20-services-behind-the-platform/08-a-process-that-takes-days.md).

Two later chapters pick up what this one leaves out. Chapter [11.16](16-partitions-pauses-and-fencing.md)
covers fencing, which two controllers that act at
once need, and chapter [11.18](18-a-stateful-operator.md) writes an operator
for a quorum-based store.

Security sits in the same place. A controller for an external system holds a
credential for the cloud and the power to create and delete there. Its own
ServiceAccount in the cluster has the power to change the objects it watches.
Each of those is a path an attacker can use, so the controls below cover the
cloud side and the cluster side together.

## Mental model

A CloudBucket in the cluster holds intent and a pointer. The bucket in the
cloud is the thing itself. The controller is a loop that reads both, and every
pass makes at most one call that changes the cloud, then writes what it
learned to status.

| In the cluster | In the cloud |
|---|---|
| `spec`: the retention wanted, and the policies for delete and for a bucket that vanishes | The bucket: its retention, and its owner tag |
| `status.externalID`: the pointer to the bucket | The operation the create started, and the key it was made under |
| `status`: the operation, when the cloud accepted the create, whether a read has seen the bucket | What a read returns, which may lag what was written |

Three rules follow.

**Status is the controller's memory.** It records what the controller believes
it has done, and it is in etcd, so it survives a restart. It is only as good
as the last write. A crash between a cloud call and the status write loses
the record of that call, and the controller has to be written to expect that.

**The cloud is the truth.** When status and the cloud disagree, the cloud
wins. Status is never proof that a bucket exists, and a bucket is never proof
that status is right. A NotFound is checked against the lag before it is
believed.

**A tag is the only link that survives losing the memory.** If status is gone,
because the write was lost or the object was recreated, the controller has no
ID to look up. It can still search the cloud for a bucket that carries the
owner tag, written when the bucket was made. A bucket without that tag is not
the controller's, unless someone deliberately adopts it.

Put together: a controller that trusts only status duplicates after a crash,
one that trusts a single read deletes a bucket that is only late, and one that
searches by name takes a bucket it does not own.

## Threats and controls

Each row is a way a controller for an external system goes wrong. The control
column names what this chapter teaches. The lab step or unit test that shows
it working is in parentheses, and the last column says where the topic goes
deeper or what the claim rests on.

| Threat | Control | Where it goes deeper |
|---|---|---|
| A retried create makes a second bucket and a second bill | The key is the CloudBucket's UID plus an incarnation, so a retry after a crash is a replay. The ID is written to status in the same pass as the create (steps 11 and 12) | [EC2 idempotency][ec2-idem] |
| A read that lags the write is taken for a delete | An `observed` flag in status and a propagation window: until a read has seen the bucket, a 404 is lag (step 9, step 4 tests) | [EC2 eventual consistency][ec2-eventual] |
| A delete that gets 404 inside the lag leaks the bucket | The finalizer stays until the controller has seen the bucket, and the next pass asks again (`TestDeleteDuringTheReadLag`, step 4) | [EC2 eventual consistency][ec2-eventual] |
| A 429 storm hammers a shared account | A per-item exponential backoff with jitter in the work queue's rate limiter (step 13) | [RFC 6585][rfc6585], [11.14][c14] |
| The CR is deleted while the API is down | The finalizer keeps the object in Terminating, with a `DeleteFailed` condition, until the cloud confirms the bucket is gone (step 16) | [Kubernetes finalizers][k8s-fin], [08.05][d08] |
| Delete or Orphan chosen by accident | `deletionPolicy` on every object; Orphan keeps the owner tag, so a later object can adopt the bucket (step 17) | Production notes below |
| The API credential leaks | The token is a mounted Secret volume, read from the file on every call, not an environment variable. A call without it gets 401 (step 8) | [11.12][c12] for workload identity instead of a stored token |
| The controller's RBAC is wider than its job | No `get secrets` and no `delete cloudbuckets`: the finalizer comes off with a patch (step 8b) | [05.01][s01] |
| Adoption takes over what is not the controller's | Adoption is off by default. The owner tag is `<namespace>/<name>`, and two matches are refused (step 10, step 4 tests) | Who may write tags in the cloud is outside the cluster: cited only |
| Recreate silently makes an empty bucket | The default is `Report`; `Recreate` is a choice per object (step 14) | Step 14 below |
| The lab's control panel is open to the network | It listens on the Pod's loopback and is reached by `kubectl port-forward` (step 7) | The fake cloud API, below |

The first three rows come from one fact: the controller cannot ask the cloud
"is this mine?" or "is this gone?" with one read. Status tells it what it
meant to do, the cloud tells it what happened, and the tag is the link that
survives when the first two disagree.

Two controls sit outside the cluster. Who may write the owner tag decides who
can claim a bucket, and no manifest here limits that: restrict tag writes to
the controller's cloud identity with the cloud's own policy tools. The same
goes for the token. Scope it to what this controller owns, because anyone who
holds it can create and delete there from anywhere it works.

The cluster side has the same shape. A user who can edit a CloudBucket can
change `deletionPolicy`, so the RBAC that guards the CRD is part of the
control.

## Diagrams

Two diagrams carry this section. Diagram A shows the window between the
cloud's answer and the status write, which is where a crash does its damage.
Diagram B follows one CloudBucket from apply to deletion.

### Diagram A: a create that survives a crash (Mermaid)

The controller asks the cloud for a bucket, and then writes the ID the cloud
returned into the CloudBucket's status. A crash can land between the two. The
diagram shows that window, and what a restart does with the same
idempotency key.

```mermaid
sequenceDiagram
    participant R as Controller
    participant C as Fake cloud API
    participant S as API server (status)
    R->>C: POST /v1/buckets with Idempotency-Key uid-0
    C-->>R: 202 with operation and resourceId
    Note over R: crash here, before the status write
    R--xS: status write never happens
    Note over R: restart: status has no external ID
    R->>C: POST /v1/buckets with the same Idempotency-Key
    C-->>R: 202, the same operation and resource (a replay)
    R->>S: external ID written to status
    R->>C: GET the operation, then GET the bucket
    C-->>R: 404 twice while the read lags, then 200
```

Without the key, the second POST asks for a second bucket, and the cloud keeps
both. The key turns the retry into a replay. [Step
11](#step-11-deliberate-killed-after-the-create-no-key) shows the duplicate and
[step 12][st12] shows the replay.

### Diagram B: the life of one CloudBucket (ASCII)

```
   apply
     |
     v
  +----------------------------+
  | Pending                    |   no external ID yet
  +----------------------------+
     |  POST accepted (202): the ID goes to status
     v
  +----------------------------+
  | Creating                   |<--+  404 inside the window, 429, 500,
  | ID set, operation open     |   |  503: requeue; the work queue backs off
  +----------------------------+---+
     |  operation done, and a read returns the bucket
     v
  +----------------------------+
  | Ready                      |<--+  the resync reads it again and
  | Ready=True, Synced=True    |   |  corrects drift
  +----------------------------+---+
     |            |
     |            |  a 404 after a read has seen the bucket
     |            v
     |         +----------------------------+
     |         | Missing                    |  Report: stays here, says so
     |         | ExternalResourceMissing    |  Recreate: new incarnation,
     |         +----------------------------+  back to Pending
     |  delete: deletionTimestamp is set
     v
  +----------------------------+
  | Deleting                   |   the finalizer holds
  +----------------------------+
     |  Delete: DELETE asked, a read says NotFound
     |  Orphan: nothing asked
     |  then the finalizer is removed
     v
   (gone)
```

Each state is a point where the controller can stop, crash and restart. The
state is read back from status and from the cloud on the next pass, so a
restart picks up from the last write that landed.

## The fake cloud API

The lab never talks to a cloud account. It runs a small HTTP server of its own
in the cluster, `internal/fakecloud` in the example module. It is a fixture
written for this chapter, not a model of any provider, and its faults are
deterministic: IDs count up (`bkt-1`, `op-1`). The 500s come from a seeded
generator, but which requests get them depends on timing, so the storm counts
differ from run to run (step 13 gives the range of three recorded runs). This
section describes all of it, so nothing here assumes another chapter.

The data API takes a Bearer token on every request. A request without the
token, or with a wrong one, gets 401. The endpoints:

| Request | What the caller gets |
|---|---|
| `POST /v1/buckets` | 202 with `{operation, resourceId}`. The bucket exists but is not readable yet |
| `GET /v1/operations/{id}` | `done` turns true once `opDelay` has passed |
| `GET /v1/buckets/{id}` | 404 until `readLag` has passed, then the bucket with its state: `creating`, then `available` |
| `GET /v1/buckets?tag=k=v` | The visible buckets with that tag. It is a read, so it lags too |
| `PATCH /v1/buckets/{id}` | Sets `retentionDays` |
| `DELETE /v1/buckets/{id}` | 202 with an operation. A bucket that is not visible yet, or is gone, gets 404 |

Five faults shape the answers:

| Fault | How it behaves |
|---|---|
| Asynchronous create | The create answers 202 at once. The operation is done after `opDelay`, and the bucket is `available` from the same moment |
| Read lag | A new bucket is invisible to reads until `readLag` after its creation. The lag is fixed when the bucket is created, so changing the setting later does not hide buckets that already exist |
| Idempotency key | The same `Idempotency-Key` with the same body replays the first answer and makes nothing. The same key with another body gets 422. The fake never forgets a key |
| Rate limit | A token bucket of `burst` requests refilled at `ratePerSec`. A request over it gets 429 with `Retry-After: 1` |
| Errors and outage | A seeded share (`error500Pct`) of accepted requests gets 500. With `down` set, every request gets 503 |

The checks run in the order a real front door runs them: the token first, then
the outage, then the rate, then the odd 500. A 429 therefore never reaches the
bucket logic, and a request refused with 401 does not use up a rate token.

The control panel is a second listener on `127.0.0.1:8081` inside the Pod. It
has no authentication, because only the Pod's own loopback can reach it. The
lab reaches it through `kubectl port-forward`, so it is not open on any
network interface of the cluster. Its endpoints:

| Endpoint | Use |
|---|---|
| `GET /admin/faults`, `POST /admin/faults?readLag=20s&...` | Read or set `opDelay`, `readLag`, `ratePerSec`, `burst`, `error500Pct`, `down`; `reset=1` clears them first |
| `GET /admin/stats`, `POST /admin/stats/reset` | Counters: requests, creates, replays, deletes, and the 401, 429, 500 and 503 answers |
| `GET /admin/buckets`, `POST /admin/buckets?name=...&tag=k=v` | List every bucket, visible or not, or make one as if someone else had |
| `DELETE /admin/buckets/{id}`, `PATCH /admin/buckets/{id}?retentionDays=1` | Remove a bucket, or change it, behind the controller's back |

The fake API has its own tests. [Step 3](#step-3-the-fake-apis-tests) of the
lab runs them, and the lines below are an excerpt of that output, copied from
the recording:

<!-- gate: output -->
```
=== RUN   TestCreateIsAsynchronousAndReadsLag
    server_test.go:43: POST /v1/buckets -> 202, operation op-1, resource bkt-1
    server_test.go:46: at 0ms: operation done=false, GET bucket -> 404
    server_test.go:50: at 350ms: operation done=true, GET bucket -> 404 (the operation is done, the read still lags)
    server_test.go:53: at 550ms: GET bucket -> 200, state available
--- PASS: TestCreateIsAsynchronousAndReadsLag (Ns)
=== RUN   TestIdempotencyKeyReplays
    server_test.go:69: key k1 twice: bkt-1 then bkt-1; k1 with another body -> 422
    server_test.go:70: no key twice: bkt-2 then bkt-3; buckets held: 3
--- PASS: TestIdempotencyKeyReplays (Ns)
```

Read the first test closely. At 350 ms the operation is done and the bucket is
still a 404, so a controller that trusted the operation alone would look for a
bucket that is not there yet. The second test shows the key: the same key
twice gives `bkt-1` both times, and two creates without a key leave three
buckets in all.

## What the controller does, in order

The controller is hand-written on controller-runtime v0.25.3, in
`internal/bucket/reconciler.go`. It is not a kubebuilder scaffold. Its types
copy themselves through JSON, as the example in
[11.14][c14] does, so the lab needs no
code generator and stays small. [11.02](02-operator-development.md) shows the
scaffold and `make manifests generate` for a controller you would ship.

A CloudBucket stands for one bucket in the fake cloud. Its spec has four
fields (`deploy/crd.yaml` holds the schema):

| Field | Values | Effect |
|---|---|---|
| `retentionDays` | integer, 1 to 365 | The retention the cloud bucket must have |
| `deletionPolicy` | `Delete` or `Orphan`, default `Delete` | Whether deleting the object also deletes the cloud bucket |
| `onExternalDelete` | `Report` or `Recreate`, default `Report` | What happens when the bucket disappears outside the cluster |
| `adoptExisting` | boolean, default `false` | Whether the controller looks for a bucket with its owner tag before it creates one |

Every pass of the loop follows one rule: it makes at most one call that
changes the cloud, then writes what it learned to status. Each subsection
below is one consequence of that rule, and ends with the step that proves it.

### The external ID goes to status first

The cloud's answer to the create is the only record of the new bucket's ID.
If the controller loses it, the bucket is still there and still billed, and
nothing in the cluster points at it. So the pass sets the ID on the object
the moment the call returns, and `Reconcile` patches the status as soon as
`sync` returns:

```go
acc, err := r.Cloud.CreateBucket(ctx, key, cb.Name, cb.Spec.RetentionDays, map[string]string{OwnerTag: owner(cb)})
if err != nil {
	return r.cloudErr(cb, "creating the bucket", err)
}
// Nothing may sit between the create and the status write except a crash.
if r.AfterCreate != nil {
	if err := r.AfterCreate(); err != nil {
		return ctrl.Result{}, err
	}
}
now := metav1.Now()
cb.Status.ExternalID, cb.Status.OperationID, cb.Status.AcceptedAt = acc.ResourceID, acc.Operation, &now
```

No second request sits between the two. The hook `AfterCreate` is nil in
production. The tests and the lab use it to stop the process in that window,
which is the window Diagram A shows: [step 4](#step-4-the-controllers-tests)
returns an error from it, and [step 11][st11]
exits the process with `os.Exit(137)`.

Status holds the ID (`externalID`), the open operation (`operationID`), when
the cloud accepted the create (`acceptedAt`), whether a read has ever seen the
bucket (`observed`), the `incarnation` and the `retentionDays` last applied.
[Step 9][st9] shows the ID in status at
`t+0s`, five seconds before the object is Ready. The API log there shows why
the wait is needed: two reads answered 404 after the create was accepted.

### An idempotency key, and an incarnation

Writing the ID first narrows the crash window, and it cannot close it: a
process that dies right after the call has not written anything. The
`Idempotency-Key` closes it. The controller sends one with every create:

```go
// The same CloudBucket and incarnation always make the same key, so a
// repeat after a crash is a replay, not a second bucket.
key = fmt.Sprintf("%s-%d", cb.UID, cb.Status.Incarnation)
```

The key is the CloudBucket's UID and its incarnation, which starts at 0. It is
not stored anywhere: the same object always makes the same key, so the restart
makes it again, and the API answers with the operation it already started.
[Step 12][st12] shows the replay in the API's
own log. The key is part of the request's identity, so the same key with
another body gets 422 (step 3) and cannot quietly point at the wrong bucket.

The incarnation counts the buckets the controller has made for one object. A
`Recreate` bumps it. Without that, the new create would send the old key and
the API would hand back the bucket that no longer exists. The unit test
`TestExternalDeleteByPolicy` shows the new key at work: it sends three
creates in all, two first creates and the recreate, and the recreate made a
new bucket, `bkt-3`, where a replay of the old key would have made none.

A real API remembers a key for a limited time. This guide has no figure for
that time. The [IETF draft][idem-draft] leaves it to each API to publish its
own expiry. Do not count on a key to cover a retry that comes long after the
first.

### A 404 that is not a delete

A read of a bucket can answer 404 for two reasons: the read lags the create,
or someone deleted the bucket. EC2 documents the first case plainly:
"This does not mean the instance does not exist" ([EC2 eventual
consistency][ec2-eventual]). The controller tells the two apart with a flag
and a window:

```go
case cloud.IsNotFound(err):
	if !st.Observed && st.AcceptedAt != nil && time.Since(st.AcceptedAt.Time) < r.Propagation {
		// Never seen yet, so this is the read lagging the write, not a delete.
		r.set(cb, CondReady, metav1.ConditionFalse, "Creating", "bucket %s is not readable yet (reads lag writes)", st.ExternalID)
		return ctrl.Result{RequeueAfter: r.Poll}, nil
	}
	return r.missing(cb)
```

While no read has ever returned the bucket (`observed` is false), and the cloud
accepted the create less than `Propagation` ago, a 404 is lag. The condition
says "not readable yet", not "missing". After a read has returned the bucket,
or after the window, a 404 means the bucket is gone. The window is the
controller's flag `--propagation`, 90 seconds by default. It has to be longer
than the longest lag the API shows. A bucket that stays unreadable for longer
is reported as missing, and this guide has no figure for how long a real API
takes.

What `missing` does is the `onExternalDelete` policy. `Report` sets
`Ready=False` with the reason `ExternalResourceMissing`, emits a Warning event
and leaves the bucket alone. `Recreate` clears the ID, bumps the incarnation
and creates again. [Step 14][st14]
runs both.

Errors other than 404 are not a verdict on the bucket. They go to the work
queue, as the section on 429 and 500 explains.

### Adoption by tag

Every bucket the controller creates carries the tag
`lab.bookstore.example/owner` with the value `<namespace>/<name>` of its
CloudBucket. With `adoptExisting: true` the controller looks that tag up
before it creates anything, and three things can happen:

```go
switch {
case len(found) > 1:
	// Synced=False and Ready=False, reason AmbiguousAdoption: the controller will not guess
case len(found) == 1:
	st.ExternalID, st.Observed = found[0].ID, true
	// event Adopted, then the normal path takes over
}
// no match: fall through to the create, with the key
```

One match is adopted and nothing is created. No match creates as usual. Two
matches are refused with the reason `AmbiguousAdoption`, because a guess could
attach the object to the wrong bucket. The tag carries the namespace, so a
CloudBucket in another namespace of the same cluster writes a different tag and
does not match. It does not carry the cluster: dev, staging and prod clusters
that write into one cloud account can each hold `shop/books`, and with
`adoptExisting` one cluster can adopt another's bucket or see
`AmbiguousAdoption`. For an account shared by more than one cluster, put a
cluster identifier in the tag value, from a `--cluster-id` flag or the UID of
the `kube-system` namespace. This lab's controller does not do that. A
unit test with a bucket tagged for another owner shows it is ignored. No
cluster step runs a tenant claiming another tenant's bucket.

The lookup is a read, so it lags like any read, and it can miss a bucket that
was made a moment ago. That is why it never replaces the key. [Step
11](#step-11-deliberate-killed-after-the-create-no-key) shows the miss in the
API's log.

### Finalizers and the deletion policy

The finalizer mechanics are in [11.14][c14-fin]
and [08.05][d08]. The cloud adds
two requirements.

The controller puts its finalizer on before it makes the create. A finalizer
added after the create would leave a bucket with nothing to clean it up if the
process died in between.

On delete, the policy decides. `Orphan` removes the finalizer at once and
leaves the bucket, with its owner tag. `Delete` asks the cloud to delete the
bucket and then waits until a read says NotFound:

```go
err := r.Cloud.DeleteBucket(ctx, id)
if cloud.IsNotFound(err) && !st.Observed && st.AcceptedAt != nil && time.Since(st.AcceptedAt.Time) < r.Propagation {
	// Not readable yet is not the same as gone: ask again.
	return ctrl.Result{RequeueAfter: r.Poll}, nil
}
if err != nil && !cloud.IsNotFound(err) {
	// Synced=False(DeleteFailed), an event, and an error for the work queue: the finalizer stays
}
```

Two things follow. A delete that arrives while the bucket is still unreadable
gets 404, and that 404 is not proof that the bucket is gone. The controller
keeps the finalizer and asks again (`TestDeleteDuringTheReadLag`, step 4). The
first version of this test looped until the lag ended, as the notes after
step 18 say. And a failed call, such as a 503 during an outage, keeps the
finalizer with a `DeleteFailed` condition. [Step 16][st16] shows that. The
delete waits for the cloud because the Kubernetes object is the
only record of the bucket the cluster has.

A 404 ends the wait here because the lab's lag is fixed when a bucket is
created. EC2 documents that a NotFound after `TerminateInstances` "does not
mean that the instance is or will be terminated", and says to confirm with
Describe under exponential backoff ([EC2 eventual
consistency][ec2-eventual]). Read your provider's page before you let one
NotFound end a delete.

### Drift on a resync

A settled bucket is checked again on a timer. The pass returns
`RequeueAfter: r.Resync`, so the controller reads the bucket every `--resync`
(10 seconds in the lab, 15 by default). If the cloud's value differs from the
spec, the controller sets it back and records which case it was:

```go
if st.ObservedGeneration == cb.Generation {
	r.event(cb, corev1.EventTypeWarning, "DriftCorrected", "retentionDays was %d in the cloud, set back to %d", b.RetentionDays, cb.Spec.RetentionDays)
} else {
	r.event(cb, corev1.EventTypeNormal, "Updated", "retentionDays %d -> %d", b.RetentionDays, cb.Spec.RetentionDays)
}
```

If the generation is unchanged since the last pass, nobody edited the spec,
so the change came from outside: `DriftCorrected`, a Warning. If the
generation moved, the spec was edited: `Updated`. [Step
15](#step-15-drift-on-a-resync) changes a bucket behind the controller's back.
Whether a controller should correct drift at all, or only report it, is a
decision for each field. The production notes come back to it.

### 429, 500 and the work queue's rate limiter

A failed cloud call returns an error from `Reconcile`, and the work queue
decides how long the item waits. controller-runtime takes the limiter in
`controller.Options.RateLimiter`, a `workqueue.TypedRateLimiter`. The field's
comment says the default is the maximum of a per-item and an overall limiter,
but the code at v0.25.3 does not do that. client-go's
`DefaultTypedControllerRateLimiter` is the maximum of a per-item exponential
limiter (5 ms up to 1000 s) and an overall token bucket (10 queries a second,
burst 100) ([client-go v0.37.2][drl]). controller-runtime uses it only when
the priority queue is switched off. The priority queue is on by default, and
with it and no `Options.RateLimiter` the controller gets the per-item limiter
alone, with no overall bucket ([`controller.go` at v0.25.3][crl]). Chapter
[11.14][c14] quotes client-go's `DefaultTypedControllerRateLimiter`, which
controller-runtime v0.25.3 applies only with the priority queue off.

This controller sets a per-item exponential limiter of its own, with a base of
500 ms and a cap of 30 s, and spreads each wait between half and the whole of
its value:

```go
func (j *jittered) When(item reconcile.Request) time.Duration {
	d := j.inner.When(item)
	// ...
	return time.Duration(float64(d) * (0.5 + 0.5*j.rng.Float64()))
}
```

The spread keeps CloudBuckets that failed together from retrying together.
A 429 and a 5xx both return an error, so the queue applies this backoff. With
`--backoff=false`, the lab's deliberate setting, a 429 returns `RequeueAfter`
of 100 ms and no error, which is what hammering looks like. [Step
13](#step-13-a-429-storm) runs both.

The fake API sends `Retry-After: 1` on a 429. This controller does not use it:
the header only appears in the error text. A controller that honours it must
accept both forms the header can take, a number of seconds or an HTTP date
([RFC 9110, section 10.2.3][rfc9110]). The queue's backoff alone sets the
delay here, and the header is optional in any case ([RFC 6585, section
4][rfc6585]).

### Conditions and observedGeneration

The object reports two conditions, `Ready` and `Synced`, and every pass stamps
each one it sets with the generation it read, in `observedGeneration`. `Ready`
says whether the bucket is usable: `Creating`, `Available`, `Recreating`,
`Deleting`, `ExternalResourceMissing` or `AmbiguousAdoption`. `Synced` says
whether the last conversation with the cloud went well: `Accepted`, `Adopted`,
`InSync`, `RateLimited`, `CloudError`, `DeleteFailed`, `ExternalResourceMissing`
or `AmbiguousAdoption`. `status.observedGeneration` moves to the object's
generation only when a pass ends with the bucket Ready and matching the spec.

How a condition is typed, why `observedGeneration` exists and why a controller
reads its own writes are in [11.13][c13-sc]
and [11.14][c14-cond].
Events go through the events.k8s.io recorder, `GetEventRecorder`. The older
`GetEventRecorderFor` is deprecated in v0.25.3 and "will be removed in a
future release" ([recorder.go][rec]).

## How the real projects do it

Four projects let a Kubernetes object manage a resource that lives in a cloud.
Each one has to answer the same questions. What happens to the cloud resource
when the object is deleted? How often does the controller compare the cloud
with the spec? How is a resource that already exists taken over? Where is the
cloud's own ID recorded? The table gives each project's answer as its
documentation states it on 2026-12-21.

The table is read from the documentation and is not run. Nothing in this
chapter installs ACK, Config Connector, Azure Service Operator or Crossplane.
Each cell is a statement from the pages listed after the table.

| Project | Delete | Drift | Adopt an existing resource | Cloud ID |
|---|---|---|---|---|
| ACK | `services.k8s.aws/deletion-policy`: `delete` (default) or `retain` | Every 10 hours by default. `reconcile.defaultResyncPeriod` sets it | `services.k8s.aws/adoption-policy`: `adopt` or `adopt-or-create`, behind the ResourceAdoption gate | `status.ackResourceMetadata.arn` |
| Config Connector | Deleted by default. The annotation `cnrm.cloud.google.com/deletion-policy: abandon` keeps it | Periodic, after a jittered interval. The annotation `cnrm.cloud.google.com/reconcile-interval-in-seconds` overrides it | An optional, immutable `spec.resourceID` acquires an existing resource | `spec.resourceID`; some resources also expose `status.externalRef`, per resource (see each resource's reference page) |
| Azure Service Operator | `serviceoperator.azure.com/reconcile-policy`: `manage` (default), `skip` or `detach-on-delete` | `AZURE_SYNC_PERIOD` (`azureSyncPeriod` in Helm), 1h by default | Adopts by default a resource with the same name in the same resource group, and updates it to match the spec | The annotation `serviceoperator.azure.com/resource-id`, the ARM resource ID |
| Crossplane | `deletionPolicy` on legacy managed resources: `Delete` (default) or `Orphan` | The managed reconciler polls every 1 minute by default. Providers may set their own | `managementPolicies` (beta, default `*`). `Observe` only observes | The annotation `crossplane.io/external-name` |

Sources, checked 2026-12-21:

- ACK: [deletion policy][ack-del], [drift recovery][ack-drift],
  [adopted resource][ack-adopted], the [features][ack-features] source file
  for the adoption policy, and the [code generator config][ack-arn] for the
  ARN.
- Config Connector: [deleting resources][cc-del], [resource IDs][cc-id] and
  [reconciliation][cc-rec].
- Azure Service Operator: [annotations][aso-ann], [adoption][aso-adopt] and the
  [FAQ][aso-faq] for the sync period.
- Crossplane: [managed resources][xp-mr] (the v2.5 docs), the
  [v1.20 managed resources page][xp-v120] for `deletionPolicy`, and the
  [managed reconciler][xp-rt] for the poll interval.

Three notes on the table. The ACK adoption docs call `AdoptedResource` no
longer the recommended approach, so the table names the annotation instead.
The annotation sits behind the ResourceAdoption gate. The Config Connector
`StorageBucket` reference page has no `status.externalRef`, and the field is
per resource, so the cell names the gap as "per resource".
The `deletionPolicy` row comes from the v1.20 page, because the v2.5 page does
not describe the field.

Set beside the CloudBucket of this chapter, the projects differ in one
choice. This controller keeps the bucket's ID in status, which it writes
itself, and uses a tag as a second link. ACK keeps the ARN in status, ASO and
Crossplane keep the ID in an annotation, and Config Connector takes an
optional, immutable `spec.resourceID`. The deletion policy is an annotation
in ACK, Config Connector and ASO, and a spec field in Crossplane
(`deletionPolicy`, `managementPolicies`) and here. All five put it on the
object, so the answer to "what happens to the cloud resource?" travels with
the object.

Crossplane composition is taught in [11.15][c15]. This chapter does not
repeat it.

## Hands-on with the Bookstore

The code is in `examples/external-controller/`, its own Go module. It holds
the fake cloud API (`internal/fakecloud`), the API client
(`internal/cloud`), the CloudBucket controller (`internal/bucket`), two
programs under `cmd/`, the manifests under `deploy/` and one Dockerfile. The
controller is hand-written on controller-runtime, not scaffolded: see the
start of "What the controller does, in order", and
[11.02](02-operator-development.md) for the scaffold.

The lab has two parts. Part A needs no cluster. It runs the fake API's own
tests, then the controller's tests against a real API server and etcd that
`setup-envtest` starts on the machine. Part B builds two images and runs the
controller and the fake API in a kind cluster of the lab's own, where every
fault of this chapter is run in turn. Part A comes first.

**Run it with its script.** The blocks below show what
[labs/11-17.sh](../examples/security-lab/labs/11-17.sh) runs, so do not paste
them as they stand.

The lab is `examples/security-lab/labs/11-17.sh`. Its recorded output is in
`examples/security-lab/evidence/11-17.txt`. Each step below quotes that
recording. Lines the script trimmed are marked `# ...`.

### Lab header

- **Tier:** A (kind). The job ran with cluster `none`, so the transcript
  header reads "a kind cluster of 0 nodes". Part A uses no cluster. For Part B
  the script made its own one-node cluster, `p11-17-ctl`, with the Pod
  Security admission file of the guide's restricted kind config. Its etcd runs
  with `unsafe-no-fsync`: the cluster is disposable, so never set that on one
  whose data you need.
- **Versions:** Go 1.26.12, controller-runtime v0.25.3, k8s.io v0.37.2, kind
  v0.33.0 with the node image `kindest/node:v1.37.0` pinned by digest
  (`sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5`),
  kubectl v1.37.2, setup-envtest v0.25.3 with envtest 1.37.0. The builder is
  `golang:1.26.12-alpine`, pinned by digest in the Dockerfile as in 11.14. The
  two final images are built `FROM scratch` and run as 65532.
- **Where it ran:** a GitHub-hosted runner, Ubuntu 26.04.1, 4 vCPU, about
  15 GiB of memory, Docker 29.4.2. The run is [the Actions run][run], attempt 1,
  the fourth run, after the Role change described below. The transcript header
  says "Runner recording".
- **How to run it:** from a clone of the repository, on a machine you own,
  with Docker, kubectl and curl installed, run
  `bash full-guide/examples/security-lab/labs/11-17.sh`. It never reaches a
  cloud account. It carries pins for linux-amd64 and darwin-arm64, the two
  hosts whose Go, kind and envtest downloads it can check. Only the
  linux-amd64 path ran end to end (see "Cited, not run"). The script refuses
  to run against a remote Docker engine, against a kind cluster already named
  `p11-17-ctl`, or if the images `fakecloud:v1` or `bucket-controller:v1`
  already exist, because it removes them on exit. It writes its own kubeconfig
  in a temporary directory, so your `~/.kube/config` is not touched, and
  copies the example there as `src`.
- **Helpers:** the commands below use shell functions the script defines.
  `gt PACKAGE` runs `go test` in `src` and shortens the log: timings become
  `(Ns)` and generated namespace names become `t-xxxxx`. `admin METHOD PATH`
  calls the fake API's control panel through a port-forward. `cbs` lists
  CloudBuckets with the columns that matter, and `evs NAME` lists the events of
  one. `await NAME SECONDS` prints each change of external ID, operation and
  Ready until Ready is True. `ctl_args FLAG...` replaces the controller's
  arguments and waits for the roll-out. `apilog PATTERN` filters the fake
  API's own log and shortens the UID in a key to `<uid>`. `storm` and `spread`
  are the two helpers of step 13. Each output block shows what a helper prints.
  The commands also use these shell variables, which the script sets:
  `CLOUD=p11-17-cloud`, `CTL=p11-17-ctl` and `APPS=p11-17-apps` are the three
  namespaces; `ARGS="--watch-namespace=p11-17-apps --resync=10s"` is the two
  flags the controller's Deployment starts with, so
  `ctl_args $ARGS --backoff=false` means those two flags plus one more; `node=p11-17-ctl-control-plane` is the
  kind node's container. `memlog` is the file of the script's 5-second sampler
  of the node's memory.
- **Checks that stop the script:** each download is checked against its
  SHA-256 (Go and kind). The envtest index's SHA-512 for the host's tarball
  is compared with a pin that matches the one in the 11.14 lab. `go mod verify`
  and the envtest binaries, which the transcript only displays, each have a
  silent second check that ends the script with a one-line reason, and so does
  the control panel's port-forward.
- **Cleanup:** the script stops its port-forwards and its memory sampler,
  deletes its cluster, and removes the two images it built from your Docker
  image store.
- **Files:** `labs/11-17.sh`, `evidence/11-17.txt` and
  `examples/external-controller/`.
- **Footprint:** the node container used 636.4 MiB of 15.33 GiB at the end of
  the recording, and its peak was 634 MiB over 37 samples taken 5 seconds
  apart. The pressure stall information for memory read 0.00 on every
  average. The two images are 44.7 MB and 8.99 MB. The job took about 7
  minutes. Step 18 shows the commands.
- **What did not work the first time:** the list after step 18.

### Part A: no cluster

Part A runs the tests of two packages in the module under `src`. The fake cloud
API is in `internal/fakecloud`, and the controller is in `internal/bucket`. The
envtest binaries stand in for the API server, so Part A starts no cluster. The
commands use `src/` for the lab's copy of the module, as the recording does,
and `gt` is the helper from the lab header that runs `go test` and shortens
its log.

#### Step 1: tools, each at a pinned release

The script checks each download against its pinned SHA-256 before it unpacks
it. The recording opens with the Go archive and the kind binary.

<!-- gate: output -->
```
go.tgz: sha256 625e6b3f71708766... matches the pin
go1.26.12 unpacked
kind v0.33.0 is on the machine
```

The Go archive matches the linux-amd64 pin. The darwin-arm64 archive, the one a
Mac uses, has a pin that starts with `8b4ad658`. Then the script prints the
versions on the path:

```bash
go version; kind version; kubectl version --client | head -1
```

<!-- gate: output -->
```
go version go1.26.12 linux/amd64
kind v0.33.0 go1.26.7 linux/amd64
Client Version: v1.37.2
```

Next, the modules. `go mod verify` checks the downloaded modules against their
recorded hashes:

```bash
(cd src && go mod verify)
```

<!-- gate: output -->
```
all modules verified
```

#### Step 2: setup-envtest

setup-envtest fetches the envtest binaries for one Kubernetes version. It runs
as a Go tool at a pinned version. Set `SETUP_ENVTEST_V` to `v0.25.3` and run:

```bash
go install sigs.k8s.io/controller-runtime/tools/setup-envtest@$SETUP_ENVTEST_V 2>&1 | grep -v '^go: downloading'; setup-envtest version
```

<!-- gate: output -->
```
setup-envtest version: v0.25.3
```

The list command asks for darwin-arm64, which is what a Mac gets. The fetch in
the lab uses the host's own platform.

```bash
setup-envtest list --os darwin --arch arm64 --bin-dir envtest | head -3
```

<!-- gate: output -->
```
(available)  v1.38.0  darwin/arm64
(available)  v1.37.0  darwin/arm64
(available)  v1.36.2  darwin/arm64
```

The list shows Kubernetes 1.38.0 as well. The guide stays on 1.37, so this
chapter uses envtest 1.37.0, as step 2 of
[11.14][c14] does. The envtest index
lists the SHA-512 `1d1c453633b72c16...` for the archive
`envtest-v1.37.0-linux-amd64.tar.gz`. That is the same value as the pin in
the lab. The index is in the [envtest releases file][envtest-index].

Last, the binaries. `KUBEBUILDER_ASSETS` names the directory that holds them.
The version line confirms that the API server is 1.37.0:

```bash
ls "$KUBEBUILDER_ASSETS" && "$KUBEBUILDER_ASSETS/kube-apiserver" --version
```

<!-- gate: output -->
```
etcd
kube-apiserver
kubectl
Kubernetes v1.37.0
```

#### Step 3: the fake API's tests

The fake cloud API is a small HTTP server with the behaviour a real one has. Its
five tests check each behaviour the controller must handle:

- A create is asynchronous. `POST /v1/buckets` answers 202 with an operation.
  The operation can finish before the read sees the bucket, so the read lags
  behind it.
- An idempotency key replays. The same key returns the same bucket, and the
  same key with another body gets 422. Without a key, each POST makes a new
  bucket.
- A rate limit. A burst of 3 is allowed. Requests beyond it get 429 with
  `Retry-After` set to `1`, and the limit clears after a wait.
- Injected errors and an outage. At the 30% rate, 53 of 200 requests answered
  500. An outage answers 503, and a request with no token answers 401.
- A new lag does not hide what exists. A bucket made before the read lag was
  raised stays visible, and one made after it is not.

```bash
gt ./internal/fakecloud/
```

<!-- gate: output -->
```
=== RUN   TestCreateIsAsynchronousAndReadsLag
    server_test.go:43: POST /v1/buckets -> 202, operation op-1, resource bkt-1
    server_test.go:46: at 0ms: operation done=false, GET bucket -> 404
    server_test.go:50: at 350ms: operation done=true, GET bucket -> 404 (the operation is done, the read still lags)
    server_test.go:53: at 550ms: GET bucket -> 200, state available
--- PASS: TestCreateIsAsynchronousAndReadsLag (Ns)
=== RUN   TestIdempotencyKeyReplays
    server_test.go:69: key k1 twice: bkt-1 then bkt-1; k1 with another body -> 422
    server_test.go:70: no key twice: bkt-2 then bkt-3; buckets held: 3
--- PASS: TestIdempotencyKeyReplays (Ns)
=== RUN   TestRateLimit
    server_test.go:92: 6 requests at once, burst 3: [200 200 200 429 429 429], Retry-After "1"; after 300ms: 200
--- PASS: TestRateLimit (Ns)
=== RUN   TestInjectedErrorsAndOutage
    server_test.go:108: 200 requests at 30%: 53 answered 500
    server_test.go:113: outage: 503; no token: 401
--- PASS: TestInjectedErrorsAndOutage (Ns)
=== RUN   TestNewLagDoesNotHideExistingBuckets
    server_test.go:131: read lag raised to a minute after the first create: first bucket 200, second bucket 404
--- PASS: TestNewLagDoesNotHideExistingBuckets (Ns)
PASS
ok (package)
```

#### Step 4: the controller's tests

The controller tests run the reconciler against envtest's API server. The fake
cloud API runs in the same process. There are eleven tests, and the crash test
has two subtests. They fall into groups.

- Create. The first test shows an asynchronous create reaching Ready. After one
  pass the status holds the cloud ID and `Ready=False(Creating)`. After 17 more
  passes it is `Ready=True(Available)`, and the object sent one create.
- Crash between the create and the status write. The test stops the first pass
  in the AfterCreate hook. That is the same window the lab later kills with
  `os.Exit(137)`: the cloud has accepted the create, and the status does not
  yet hold the ID. The cloud's read lag is longer than the test, so a list by
  tag cannot see the first bucket. Without an idempotency key, the restarted
  controller creates again. The result is `creates=2 replays=0`, two buckets
  in the cloud, and a status that names the second one. With the key, the
  restart replays the first create. The result is `creates=1 replays=1`, one
  bucket, and a status that agrees with the cloud.
- Adoption. With one bucket carrying the owner tag, the object adopts it by
  tag, sends no create, and the events show `Adopted` and `Ready`. With two
  buckets carrying the tag, the object goes to `Synced=False(AmbiguousAdoption)`
  with no ID, and it sends no create either. The controller does not guess.
- Deletion policy. The object with the delete policy is removed with its bucket.
  The object with the orphan policy is removed, and its bucket stays in the
  cloud with its owner tag.
- Delete while the API is down. The object is deleted, but the finalizer holds
  it. Five of five passes fail with `DeleteFailed`. Once the API answers, the
  bucket goes and the object follows after four passes.
- Delete during the read lag. The DELETE gets 404 while reads still lag. The
  controller keeps the finalizer, and the object is gone after the lag ends.
- Rate limits. With backoff on, a 429 on the poll returns an error to the work
  queue, and the status shows `Synced=False(RateLimited)`. With backoff off,
  the same 429 returns `RequeueAfter` of 10ms and no error.
- Backoff per item. The waits of an item that fails six times grow by doubling
  from a 100 ms base to a 1 s cap, each spread between half and the whole. A
  second item's first wait is independent of the first. `Forget` clears the
  failure count of the item it names.
- Deleted outside the cluster. Both buckets are removed behind the controller's
  back. Under `Recreate`, the controller makes a new bucket and the incarnation
  goes to 1. Under `Report`, the object stays
  `Ready=False(ExternalResourceMissing)` and the controller leaves it alone.
  The count of creates in all is 3: the
  recreate made `bkt-3`, a new bucket and not a replay of the old key.
- Drift and spec edit. Someone sets `retentionDays` to 1 in the cloud. The next
  resync sets it back to 30. A spec edit to 60 is applied, and
  `observedGeneration` moves to 2.

```bash
gt ./internal/bucket/
```

<!-- gate: output -->
```
=== RUN   TestCreateReachesReadyThroughTheOperation
    reconciler_test.go:178: after one pass: externalID=bkt-1 operationID=op-1 Ready=False(Creating), finalizers [lab.bookstore.example/external-bucket]
    reconciler_test.go:190: Ready after 17 more passes: Ready=True(Available) Synced=True(InSync), observedGeneration 1 == generation 1
    reconciler_test.go:191: the read lagged the create and the controller waited (did not recreate): true; creates sent: 1; events: Created x1, Ready x1
--- PASS: TestCreateReachesReadyThroughTheOperation (Ns)
=== RUN   TestCrashBetweenCreateAndStatusWrite
=== RUN   TestCrashBetweenCreateAndStatusWrite/no_key
    reconciler_test.go:214: no key: pass 1 ended after the create was accepted: the process was killed here; status externalID=""; 1 in the cloud [bkt-1]
    reconciler_test.go:217: no key: after the restart: creates=2 replays=0, status externalID=bkt-2; 2 in the cloud [bkt-1 bkt-2]
=== RUN   TestCrashBetweenCreateAndStatusWrite/with_key
    reconciler_test.go:214: with key: pass 1 ended after the create was accepted: the process was killed here; status externalID=""; 1 in the cloud [bkt-1]
    reconciler_test.go:217: with key: after the restart: creates=1 replays=1, status externalID=bkt-1; 1 in the cloud [bkt-1]
--- PASS: TestCrashBetweenCreateAndStatusWrite (Ns)
    --- PASS: TestCrashBetweenCreateAndStatusWrite/no_key (Ns)
    --- PASS: TestCrashBetweenCreateAndStatusWrite/with_key (Ns)
=== RUN   TestAdoptByTag
    reconciler_test.go:235: adopted bkt-1 (the bucket tagged lab.bookstore.example/owner=t-xxxxx/legacy); creates sent: 0; 2 in the cloud [bkt-1 bkt-2]; events: Adopted x1, Ready x1
--- PASS: TestAdoptByTag (Ns)
=== RUN   TestTwoBucketsWithTheTagAreNotGuessed
    reconciler_test.go:249: two buckets carry the tag: Synced=False(AmbiguousAdoption) Ready=False(AmbiguousAdoption), externalID="", creates sent: 0
--- PASS: TestTwoBucketsWithTheTagAreNotGuessed (Ns)
=== RUN   TestDeletionPolicy
    reconciler_test.go:261: both Ready; 2 in the cloud [bkt-1 bkt-2]
    reconciler_test.go:265: del deleted: the CloudBucket is gone after 4 passes; 1 in the cloud [bkt-2]
    reconciler_test.go:265: orph deleted: the CloudBucket is gone after 1 passes; 1 in the cloud [bkt-2]
    reconciler_test.go:268: what is left in the cloud: bkt-2, tags map[lab.bookstore.example/owner:t-xxxxx/orph]; events: Created x2, Ready x2, Deleted x1, Orphaned x1
--- PASS: TestDeletionPolicy (Ns)
=== RUN   TestDeleteWaitsForTheAPI
    reconciler_test.go:287: API down, CloudBucket deleted: 5 of 5 passes failed, deletionTimestamp set: true, finalizers [lab.bookstore.example/external-bucket], Synced=False(DeleteFailed) Ready=False(Deleting)
    reconciler_test.go:293: API back: the CloudBucket is gone after 4 passes; 0 in the cloud []; events: Created x1, Ready x1, DeleteFailed x5, Deleted x1
--- PASS: TestDeleteWaitsForTheAPI (Ns)
=== RUN   TestDeleteDuringTheReadLag
    reconciler_test.go:306: deleted while unreadable: the DELETE got 404, the finalizer stays ([lab.bookstore.example/external-bucket]), Ready=False(Deleting)
    reconciler_test.go:308: gone after the lag; 0 in the cloud []
--- PASS: TestDeleteDuringTheReadLag (Ns)
=== RUN   TestRateLimitedCreateBacksOff
    reconciler_test.go:320: pass 1: <nil>; pass 2 (poll): returned an error for the work queue: polling operation op-1: cloud API answered 429 (Retry-After 1s): {"error":"rate exceeded"}
    reconciler_test.go:321: Synced=False(RateLimited): polling operation op-1: cloud API answered 429 (Retry-After 1s): {"error":"rate exceeded"}
    reconciler_test.go:324: with Backoff off the same 429 returns RequeueAfter 10ms and no error (<nil>)
--- PASS: TestRateLimitedCreateBacksOff (Ns)
=== RUN   TestBackoffGrowsPerItemAndForgets
    reconciler_test.go:344: item a failing 6 times waits [67ms 184ms 339ms 586ms 826ms 995ms] (base 100ms, doubling, cap 1s, spread between half and the whole)
    reconciler_test.go:346: item b's first wait is independent: 69ms; after Forget item a has 0 failures on record, b has 1
--- PASS: TestBackoffGrowsPerItemAndForgets (Ns)
=== RUN   TestExternalDeleteByPolicy
    reconciler_test.go:361: both buckets removed behind the controller's back (bkt-1, bkt-2); 0 in the cloud []
    reconciler_test.go:367: Recreate: bkt-1 -> bkt-3, incarnation 1, Ready=True(Available)
    reconciler_test.go:368: Report: still bkt-2, Ready=False(ExternalResourceMissing) Synced=False(ExternalResourceMissing), left alone; creates sent in all: 3 (3 means the recreate made a new bucket, not a replay of the old key)
    reconciler_test.go:369: events: Created x3, Ready x3, ExternalResourceMissing x2
--- PASS: TestExternalDeleteByPolicy (Ns)
=== RUN   TestDriftIsCorrectedOnResync
    reconciler_test.go:381: someone set retentionDays to 1 on bkt-1; spec says 30
    reconciler_test.go:383: after the next resync pass: retentionDays 30 again
    reconciler_test.go:389: a spec edit to 60 is applied too; observedGeneration 2 == generation 2; events: Created x1, Ready x1, DriftCorrected x1, Updated x1
--- PASS: TestDriftIsCorrectedOnResync (Ns)
PASS
ok (package)
```


### Part B: a kind cluster of the lab's own

Part B runs the controller against the fake cloud API in a one-node kind
cluster that the lab creates for this chapter. [Chapter
00.07](../00-foundations/07-local-cluster-setup.md) builds the
restricted-by-default kind cluster. This lab writes a one-node config of its
own, with the same PodSecurity admission file mounted into the API server.

The manifests for this part live in `examples/external-controller/deploy/`:
`crd.yaml`, `cloud.yaml` and `controller.yaml`. The lab script that applies
them and runs the steps is `examples/security-lab/labs/11-17.sh`. Step 7 shows
every manifest the lab applies from them: the three Namespaces, the
controller's ServiceAccount, Role, RoleBinding and Deployment, the fake API's
ServiceAccount, Deployment, Service and NetworkPolicy pair, the two other
default-deny policies and the CRD. Each CloudBucket the later steps apply is
shown where it is applied. The commands below run from the example
directory. The lab itself runs them from its copy of it, as `src/deploy/...`.

The output under each command is from the recording,
`examples/security-lab/evidence/11-17.txt`. Where a command uses a helper such
as `admin`, `await`, `cbs`, `evs` or `apilog`, the lab script defines it.

#### Step 5: the cluster and the context

The lab writes `kind.yaml` and then creates the cluster. The file is the
heredoc that starts at `cat > kind.yaml` in `labs/11-17.sh`, about 30 lines.
It names the node image by digest, mounts the Pod Security admission
configuration of `examples/security-lab/kind/`, and carries the kubeadm patches
that turn on that admission configuration and set etcd's `unsafe-no-fsync`
(a speed-up for a throwaway lab cluster that must never reach a real one).
Once the file is in place, the reader runs the same command:

```bash
kind create cluster --config kind.yaml
```

<!-- gate: output -->
```text
Creating cluster "p11-17-ctl" ...
Set kubectl context to "kind-p11-17-ctl"
kubectl context: kind-p11-17-ctl
  node/p11-17-ctl-control-plane condition met
```

The lab checks the context and waits for the node before it goes on.

#### Step 6: two images from one Dockerfile

Both images come from `examples/external-controller/Dockerfile`. The recording
does not show the build, so the lab script runs it and then loads both images
into the cluster. The lab lists the two images and their sizes:

```bash
docker images --format '{{.Repository}}:{{.Tag}} {{.Size}}' | grep -E '^(fakecloud|bucket-controller):v1' | sort
```

<!-- gate: output -->
```text
bucket-controller:v1 44.7MB
fakecloud:v1 8.99MB
```

The Pods set `imagePullPolicy: IfNotPresent`, so the nodes use the loaded
copies and do not pull them.

#### Step 7: install

Three namespaces hold the parts. `p11-17-cloud` holds the fake API,
`p11-17-ctl` holds the controller, and `p11-17-apps` holds the CloudBuckets.
Each one carries the Pod Security labels `enforce`, `audit` and `warn`, all
set to `restricted`. Each one also gets a `default-deny-ingress`
NetworkPolicy, so no traffic reaches a Pod until a policy allows it.
Kubernetes documents that a Pod selected by a policy that lists Ingress allows
only the traffic some policy permits ([network policies][k8s-netpol]). The
lab does not send blocked traffic to show the policies refuse it, and the
cluster's CNI has to enforce NetworkPolicy for them to have any effect. Both
points are cited and not run (see "Cited, not run").

The Namespaces are the same except for the name:

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: p11-17-cloud
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
---
apiVersion: v1
kind: Namespace
metadata:
  name: p11-17-ctl
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
---
apiVersion: v1
kind: Namespace
metadata:
  name: p11-17-apps
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
```

The baseline turns the ServiceAccount token off and allows it only for a
dedicated ServiceAccount. The controller calls the Kubernetes API to watch and
patch CloudBuckets, so it has its own ServiceAccount and mounts the token.
The fake API never calls the Kubernetes API, so its ServiceAccount turns the
token off.

```yaml
apiVersion: v1
kind: ServiceAccount
metadata:
  name: bucket-controller
  namespace: p11-17-ctl
# A dedicated ServiceAccount that calls the API.
automountServiceAccountToken: true
```

The Role lives in `p11-17-apps`, the one namespace the controller watches. It
grants nothing in the other two namespaces.

```yaml
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: bucket-controller
  namespace: p11-17-apps
rules:
  - apiGroups: ["lab.bookstore.example"]
    resources: ["cloudbuckets"]
    # patch is for the finalizer and status; the controller never calls update.
    verbs: ["get", "list", "watch", "patch"]
  - apiGroups: ["lab.bookstore.example"]
    resources: ["cloudbuckets/status"]
    verbs: ["get", "patch"]
  - apiGroups: ["events.k8s.io"]
    resources: ["events"]
    verbs: ["create", "patch"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: bucket-controller
  namespace: p11-17-apps
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: Role
  name: bucket-controller
subjects:
  - {kind: ServiceAccount, name: bucket-controller, namespace: p11-17-ctl}
```

The Deployment carries the baseline, with reasons for the fields that need
one:

```yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: bucket-controller
  namespace: p11-17-ctl
spec:
  replicas: 1
  selector:
    matchLabels: {app: bucket-controller}
  template:
    metadata:
      labels: {app: bucket-controller}
    spec:
      serviceAccountName: bucket-controller
      automountServiceAccountToken: true
      securityContext:
        runAsNonRoot: true
        runAsUser: 65532
        runAsGroup: 65532
        # The token Secret volume must be readable by the Pod's group.
        fsGroup: 65532
        seccompProfile: {type: RuntimeDefault}
      containers:
        - name: manager
          # Built by the lab. The guide's own image tag.
          image: bucket-controller:v1
          imagePullPolicy: IfNotPresent
          args:
            - --watch-namespace=p11-17-apps
            - --resync=10s
          ports:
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
            - {name: token, mountPath: /var/run/cloud, readOnly: true}
            - {name: tmp, mountPath: /tmp}
      volumes:
        - name: token
          secret: {secretName: cloud-token}
        - name: tmp
          emptyDir: {}
```

Each field answers one threat from the baseline, explained in
[01.01][p01-base] and
[05.02][s02]:

- `runAsNonRoot: true` with UID and GID 65532 refuses to start the Pod as
  root.
- `fsGroup: 65532` is there because the token Secret volume must be readable
  by the Pod's group. It is the only volume that needs it.
- `seccompProfile: RuntimeDefault` applies the runtime's default syscall
  filter.
- `allowPrivilegeEscalation: false`, `readOnlyRootFilesystem: true` and
  `capabilities.drop: ["ALL"]` remove the ways a process gains rights or
  writes to its image.
- The `/tmp` `emptyDir` is the only writable path. The token is mounted
  read-only at `/var/run/cloud`.
- The requests tell the scheduler what the Pod needs, and the memory limit
  caps its memory use.

The fake API's NetworkPolicy pair is in `cloud.yaml`. Nothing reaches the fake
API except the controller's Pods, and only on port 8080.

```yaml
# Nothing reaches the API except the controller's Pods, and only on 8080.
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny-ingress
  namespace: p11-17-cloud
spec:
  podSelector: {}
  policyTypes: ["Ingress"]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-controller
  namespace: p11-17-cloud
spec:
  podSelector:
    matchLabels: {app: fakecloud}
  policyTypes: ["Ingress"]
  ingress:
    - from:
        - namespaceSelector:
            matchLabels: {kubernetes.io/metadata.name: p11-17-ctl}
          podSelector:
            matchLabels: {app: bucket-controller}
      ports:
        - {port: 8080, protocol: TCP}
```

The fake API's Pod carries the same baseline fields as the controller's, with
its ServiceAccount token turned off. Its ServiceAccount, Deployment and
Service:

```yaml
apiVersion: v1
kind: ServiceAccount
metadata:
  name: fakecloud
  namespace: p11-17-cloud
automountServiceAccountToken: false # it never calls the Kubernetes API
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: fakecloud
  namespace: p11-17-cloud
spec:
  replicas: 1
  selector:
    matchLabels: {app: fakecloud}
  template:
    metadata:
      labels: {app: fakecloud}
    spec:
      serviceAccountName: fakecloud
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65532
        runAsGroup: 65532
        fsGroup: 65532 # the token Secret volume must be readable by the Pod's group
        seccompProfile: {type: RuntimeDefault}
      containers:
        - name: fakecloud
          image: fakecloud:v1 # built by the lab; the guide's own image tag
          imagePullPolicy: IfNotPresent
          args: ["--op-delay=3s", "--read-lag=5s"]
          ports:
            - {name: api, containerPort: 8080}
          readinessProbe:
            tcpSocket: {port: api}
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: ["ALL"]}
          resources:
            requests: {cpu: 20m, memory: 32Mi}
            limits: {memory: 64Mi}
          volumeMounts:
            - {name: token, mountPath: /var/run/cloud, readOnly: true}
            - {name: tmp, mountPath: /tmp}
      volumes:
        - name: token
          secret: {secretName: cloud-token}
        - name: tmp
          emptyDir: {}
---
apiVersion: v1
kind: Service
metadata:
  name: fakecloud
  namespace: p11-17-cloud
spec:
  selector: {app: fakecloud}
  ports:
    - {name: api, port: 8080, targetPort: api}
```

The other two namespaces get the same default-deny policy as the fake API's:

```yaml
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny-ingress
  namespace: p11-17-ctl
spec:
  podSelector: {}
  policyTypes: ["Ingress"]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny-ingress
  namespace: p11-17-apps
spec:
  podSelector: {}
  policyTypes: ["Ingress"]
```

The CRD, with the schema of the four spec fields and the status the controller
writes:

```yaml
apiVersion: apiextensions.k8s.io/v1
kind: CustomResourceDefinition
metadata:
  name: cloudbuckets.lab.bookstore.example
spec:
  group: lab.bookstore.example
  scope: Namespaced
  names:
    kind: CloudBucket
    listKind: CloudBucketList
    plural: cloudbuckets
    singular: cloudbucket
    shortNames: ["cb"]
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
        - name: Reason
          type: string
          jsonPath: .status.conditions[?(@.type=="Ready")].reason
        - name: External ID
          type: string
          jsonPath: .status.externalID
        - name: Retention
          type: integer
          jsonPath: .spec.retentionDays
      schema:
        openAPIV3Schema:
          type: object
          required: ["spec"]
          properties:
            spec:
              type: object
              required: ["retentionDays"]
              properties:
                retentionDays:
                  type: integer
                  minimum: 1
                  maximum: 365
                deletionPolicy:
                  type: string
                  enum: ["Delete", "Orphan"]
                  default: Delete
                onExternalDelete:
                  type: string
                  enum: ["Report", "Recreate"]
                  default: Report
                adoptExisting:
                  type: boolean
                  default: false
            status:
              type: object
              properties:
                externalID: {type: string}
                operationID: {type: string}
                incarnation: {type: integer}
                observed: {type: boolean}
                acceptedAt: {type: string, format: date-time}
                retentionDays: {type: integer}
                observedGeneration: {type: integer, format: int64}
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

The lab applies the three files, then creates the token Secret in the two
namespaces that need it. The value comes from `$TOKEN`, a random 32-character
hex string that the lab generates. The lab never prints it.

```bash
kubectl apply -f deploy/crd.yaml -f deploy/cloud.yaml -f deploy/controller.yaml
```

<!-- gate: output -->
```text
customresourcedefinition.apiextensions.k8s.io/cloudbuckets.lab.bookstore.example created
namespace/p11-17-cloud created
serviceaccount/fakecloud created
deployment.apps/fakecloud created
service/fakecloud created
networkpolicy.networking.k8s.io/default-deny-ingress created
networkpolicy.networking.k8s.io/allow-controller created
namespace/p11-17-ctl created
namespace/p11-17-apps created
serviceaccount/bucket-controller created
role.rbac.authorization.k8s.io/bucket-controller created
rolebinding.rbac.authorization.k8s.io/bucket-controller created
networkpolicy.networking.k8s.io/default-deny-ingress created
networkpolicy.networking.k8s.io/default-deny-ingress created
deployment.apps/bucket-controller created
```

```bash
for ns in $CLOUD $CTL; do kubectl -n $ns create secret generic cloud-token --from-literal=token="$TOKEN"; done
```

<!-- gate: output -->
```text
secret/cloud-token created
secret/cloud-token created
```

```bash
kubectl -n $CLOUD rollout status deploy/fakecloud --timeout=180s && kubectl -n $CTL rollout status deploy/bucket-controller --timeout=180s
```

<!-- gate: output -->
```text
Waiting for deployment "fakecloud" rollout to finish: 0 of 1 updated replicas are available...
deployment "fakecloud" successfully rolled out
Waiting for deployment "bucket-controller" rollout to finish: 0 of 1 updated replicas are available...
deployment "bucket-controller" successfully rolled out
```

```bash
kubectl -n $CLOUD get deploy,svc,networkpolicy -o name
```

<!-- gate: output -->
```text
deployment.apps/fakecloud
service/fakecloud
networkpolicy.networking.k8s.io/allow-controller
networkpolicy.networking.k8s.io/default-deny-ingress
```

The `admin` helper calls the fake API's control panel through a port-forward.
Its first answer shows the faults the lab starts with. `readLag=5s` is the
read lag that step 9 measures.

```bash
admin GET /admin/faults
```

<!-- gate: output -->
```text
opDelay=3s readLag=5s ratePerSec=0 burst=0 error500Pct=0 down=false
```

#### Step 8 (deliberate): no token, a wrong token

This step is deliberate. It shows the API refusing a call. The lab sends three
requests to the fake API through the local port in `PF_API`: one with no
token, one with a wrong token and one with the right token.

```bash
curl -s -o /dev/null -w 'no token:    %{http_code}\n' http://127.0.0.1:$PF_API/v1/buckets
curl -s -o /dev/null -w 'wrong token: %{http_code}\n' -H 'Authorization: Bearer not-the-token' http://127.0.0.1:$PF_API/v1/buckets
curl -s -o /dev/null -w 'right token: %{http_code}\n' -H "Authorization: Bearer $TOKEN" http://127.0.0.1:$PF_API/v1/buckets
```

<!-- gate: output -->
```text
no token:    401
wrong token: 401
right token: 200
```

The API refuses the call with no token and the call with a wrong token, and it
accepts the right one. The controller and the fake API mount the same Secret
value, so both read the same token.

#### Step 8b: what the controller may do

`kubectl auth can-i` asks the API what the controller's ServiceAccount may do
in `p11-17-apps`, the namespace it watches.

```bash
for v in "get secrets" "delete cloudbuckets" "patch cloudbuckets" "patch cloudbuckets/status" "create events.events.k8s.io"; do
  printf '%-28s %s\n' "$v" "$(kubectl auth can-i $v -n $APPS --as=system:serviceaccount:$CTL:bucket-controller)"
done
```

<!-- gate: output -->
```text
get secrets                  no
delete cloudbuckets          no
patch cloudbuckets           yes
patch cloudbuckets/status    yes
create events.events.k8s.io  yes
```

The Role has no Secret rule, and the controller has no other binding. So the
controller cannot read the token Secret through the API. It reads the token
from its mounted volume. Delete is refused: a user deletes a CloudBucket, and
the controller removes its finalizer after it has cleaned up. The patch verbs
cover the finalizer and the status.

#### Step 9: a CloudBucket reaches Ready

A CloudBucket is a custom object, not a Pod, so the Pod fields of the baseline
do not apply to it. The controller's Pod carries them. This CloudBucket asks
for 30 days of retention.

```bash
kubectl -n $APPS apply -f - <<'YAML'
apiVersion: lab.bookstore.example/v1alpha1
kind: CloudBucket
metadata:
  name: books
spec:
  retentionDays: 30
YAML
```

<!-- gate: output -->
```text
cloudbucket.lab.bookstore.example/books created
```

The lab waits for Ready, prints each change of the external ID, the operation
and Ready, and then reads the status and the events.

```bash
await books 60
```

<!-- gate: output -->
```text
t+0s  bkt-1 op=op-1 Ready=False/Creating
t+3s  bkt-1 op= Ready=False/Creating
t+5s  bkt-1 op= Ready=True/Available
```

```bash
cbs books
evs books
```

<!-- gate: output -->
```text
NAME    READY   REASON      EXTERNAL   INCARNATION
books   True    Available   bkt-1      <none>
TYPE     REASON    MESSAGE
Normal   Created   asked the cloud for a bucket: bkt-1, operation op-1
Normal   Ready     bucket bkt-1 is available
```

At `t+0s` the status holds the external ID and the operation, `bkt-1` and
`op-1`. The operation is done at `t+3s`, but Ready stays False. The API log
shows the create answered with 202, then two 404 reads of the bucket, then a
200 at the five-second mark. The controller reports Ready only after that read
returns the bucket. The events record the create and the Ready transition.

```bash
apilog 'POST|buckets/bkt-1' | head -12
```

<!-- gate: output -->
```text
18:08:32.580 method=POST path=/v1/buckets status=202 note="created op-1 bkt-1 key=\"<uid>-0\""
18:08:35.594 method=GET path=/v1/buckets/bkt-1 status=404 note="not found"
18:08:36.600 method=GET path=/v1/buckets/bkt-1 status=404 note="not found"
18:08:37.601 method=GET path=/v1/buckets/bkt-1 status=200 note=""
```

The key in the POST is the controller's own. `apilog` replaces its UUID with
`<uid>`.

#### Step 10: adopt a bucket by its tag

A bucket can exist before its CloudBucket does. The lab creates one through
the control panel, tagged with the owner the controller would write. The
CloudBucket then sets `adoptExisting: true`, so the controller looks up the
tag before it creates anything.

```bash
admin POST '/admin/stats/reset'
admin POST '/admin/buckets?name=legacy&retentionDays=45&tag=lab.bookstore.example/owner=p11-17-apps/legacy'
```

<!-- gate: output -->
```text
stats reset
bkt-2
```

```bash
kubectl -n $APPS apply -f - <<'YAML'
apiVersion: lab.bookstore.example/v1alpha1
kind: CloudBucket
metadata:
  name: legacy
spec:
  retentionDays: 45
  adoptExisting: true
YAML
```

<!-- gate: output -->
```text
cloudbucket.lab.bookstore.example/legacy created
```

```bash
await legacy 40
cbs legacy
evs legacy
```

<!-- gate: output -->
```text
t+0s  bkt-2 op= Ready=/
t+1s  bkt-2 op= Ready=True/Available
```

<!-- gate: output -->
```text
NAME     READY   REASON      EXTERNAL   INCARNATION
legacy   True    Available   bkt-2      <none>
TYPE     REASON    MESSAGE
Normal   Adopted   adopted existing bucket bkt-2 by its tag
Normal   Ready     bucket bkt-2 is available
```

```bash
admin GET /admin/stats
```

<!-- gate: output -->
```text
requests=2 creates=0 replays=0 deletes=0 401=0 429=0 500=0 503=0
```

The controller found the bucket by its tag and adopted it. The stats show two
requests and no create, and the event says `Adopted`.

#### Step 11 (deliberate): killed after the create, no key

This step is deliberate. The lab turns the idempotency key off with
`--idempotency=false`, and it arms a crash hook with
`--crash-once-after-create`. The hook exits the controller once, after the
create and before the status write. `ctl_args` replaces the controller's
arguments with the two from `controller.yaml` and these two flags.

```bash
ctl_args $ARGS --idempotency=false --crash-once-after-create=/tmp/crashed
```

<!-- gate: output -->
```text
deployment "bucket-controller" successfully rolled out
```

```bash
admin POST '/admin/faults?readLag=20s'
admin POST '/admin/stats/reset'
```

<!-- gate: output -->
```text
opDelay=3s readLag=20s ratePerSec=0 burst=0 error500Pct=0 down=false
stats reset
```

The read lag is now 20 seconds. The `dup` CloudBucket is applied by the lab's
`crash_case` helper, which applies this manifest and then waits for the
restart and for an external ID.

```yaml
apiVersion: lab.bookstore.example/v1alpha1
kind: CloudBucket
metadata:
  name: dup
spec:
  retentionDays: 30
  adoptExisting: true
```

```bash
crash_case dup
```

<!-- gate: output -->
```text
cloudbucket.lab.bookstore.example/dup created
```

The controller exited at the hook, and the Deployment restarted it. The
previous container's log has the hook's line, and `RESTARTS` shows 1:

```bash
kubectl -n $CTL logs deploy/bucket-controller --previous | grep 'crash hook'
kubectl -n $CTL get pod -l app=bucket-controller -o custom-columns='POD:.metadata.name,RESTARTS:.status.containerStatuses[0].restartCount'
```

<!-- gate: output -->
```text
crash hook: the create was accepted and the status is not written; exiting
POD                                 RESTARTS
bucket-controller-7db7ff669-dz85w   1
```

```bash
cbs dup
admin GET /admin/buckets | grep 'name=dup'
```

<!-- gate: output -->
```text
NAME   READY   REASON     EXTERNAL   INCARNATION
dup    False   Creating   bkt-4      <none>
bkt-3 name=dup retentionDays=30 tags=lab.bookstore.example/owner=p11-17-apps/dup
bkt-4 name=dup retentionDays=30 tags=lab.bookstore.example/owner=p11-17-apps/dup
```

The API's own log shows how that happened:

```bash
apilog 'created|matched' | tail -4
```

<!-- gate: output -->
```text
18:08:40.340 method=GET path=/v1/buckets status=200 note="tag=\"lab.bookstore.example/owner=p11-17-apps/dup\" matched 0"
18:08:40.341 method=POST path=/v1/buckets status=202 note="created op-2 bkt-3 key=\"\""
18:08:41.524 method=GET path=/v1/buckets status=200 note="tag=\"lab.bookstore.example/owner=p11-17-apps/dup\" matched 0"
18:08:41.525 method=POST path=/v1/buckets status=202 note="created op-3 bkt-4 key=\"\""
```

Two buckets now carry the same tag. The first controller looked up the tag,
found nothing, and created `bkt-3`. It died before it wrote the status. The
restarted controller looked up the same tag, got `matched 0` again, and
created `bkt-4`. Its status names `bkt-4`. Both POSTs carry `key=""`, because
the key is off, so the API had no way to know the second create was a retry of
the first.

The lookup missed `bkt-3` for a reason the log shows. A tag lookup is a list,
and a list is a read. The fake API's `readLag=20s` hides a new bucket from
reads for 20 seconds after its create. The restarted controller looked up the
tag about one second after `bkt-3` was created, so the list could not see it.
Step 9 ran with a five-second lag: its reads by name got 404 twice, then 200
about five seconds after the create.

The cost shows what the leak looks like from the cluster. The lab sets a
two-second lag, deletes the CloudBucket and then reads the buckets through the
control panel.

```bash
admin POST '/admin/faults?readLag=2s'
kubectl -n $APPS delete cb dup --wait=true --timeout=120s
```

<!-- gate: output -->
```text
opDelay=3s readLag=2s ratePerSec=0 burst=0 error500Pct=0 down=false
cloudbucket.lab.bookstore.example "dup" deleted from p11-17-apps namespace
```

```bash
admin GET /admin/buckets | grep 'name=dup'
```

<!-- gate: output -->
```text
bkt-3 name=dup retentionDays=30 tags=lab.bookstore.example/owner=p11-17-apps/dup
```

```bash
for id in $(admin GET /admin/buckets | awk '/name=dup/{print $1}'); do admin DELETE /admin/buckets/$id; done
```

<!-- gate: output -->
```text
removed=true
```

Deleting the CloudBucket removed `bkt-4`, the bucket its status named. `bkt-3`
stayed, with the owner tag, and no CloudBucket's status names it. Only a
removal through the control panel takes it out, and the last command does
that. The delete follows the status, so a duplicate made after a lost status
write stays in the cloud until someone removes it by hand. Step 12 runs the
same kill with the idempotency key on, and its second create is a replay.

#### Step 12: the same kill, with the key

Step 11 showed what a repeated create costs. This step runs the same kill with
the idempotency key on. The controller starts with `--idempotency=true`, and
it sends one key per CloudBucket on every attempt. The API log shows the key
as `<uid>-0`.

```bash
ctl_args $ARGS --idempotency=true --crash-once-after-create=/tmp/crashed
```

<!-- gate: output -->
```
deployment "bucket-controller" successfully rolled out
```

The crash hook exits the controller after the cloud accepts the create and
before the status is written. Set a 20 second read lag, reset the counters,
and create the CloudBucket `once`:

```bash
admin POST '/admin/faults?readLag=20s'
admin POST '/admin/stats/reset'
```

<!-- gate: output -->
```text
opDelay=3s readLag=20s ratePerSec=0 burst=0 error500Pct=0 down=false
stats reset
```

```bash
crash_case once
```

<!-- gate: output -->
```text
cloudbucket.lab.bookstore.example/once created
```

The controller exited at the hook once, and the Deployment restarted it:

```bash
kubectl -n $CTL logs deploy/bucket-controller --previous | grep 'crash hook'
kubectl -n $CTL get pod -l app=bucket-controller -o custom-columns='POD:.metadata.name,RESTARTS:.status.containerStatuses[0].restartCount'
```

<!-- gate: output -->
```text
crash hook: the create was accepted and the status is not written; exiting
POD                                  RESTARTS
bucket-controller-79b548c9cd-pqg57   1
```

```bash
cbs once
admin GET /admin/buckets | grep 'name=once'
admin GET /admin/stats
```

<!-- gate: output -->
```text
NAME   READY   REASON     EXTERNAL   INCARNATION
once   False   Creating   bkt-5      <none>
bkt-5 name=once retentionDays=30 tags=lab.bookstore.example/owner=p11-17-apps/once
requests=7 creates=1 replays=1 deletes=0 401=0 429=0 500=0 503=0
```

After the restart, the controller sent the same create again. The counters
show one create and one replay, and one bucket, `bkt-5`, carries the tag. The
API log shows the replay:

```bash
apilog 'created|replay|matched' | tail -4
```

<!-- gate: output -->
```text
18:09:06.387 method=POST path=/v1/buckets status=202 note="created op-7 bkt-5 key=\"<uid>-0\""
# ...
18:09:07.575 method=POST path=/v1/buckets status=202 note="replay of key <uid>-0: op-7 bkt-5"
```

The API did not make a second bucket. It returned the operation it already
had, `op-7`, and the bucket that operation made. The tag lookups before each
create, `matched 0`, are the reads that lagged, as in step 11.

Set the read lag back to 2 seconds, then wait for the status:

```bash
admin POST '/admin/faults?readLag=2s'
await once 60
```

<!-- gate: output -->
```text
opDelay=3s readLag=2s ratePerSec=0 burst=0 error500Pct=0 down=false
t+0s  bkt-5 op=op-7 Ready=False/Creating
t+1s  bkt-5 op= Ready=False/Creating
t+18s  bkt-5 op= Ready=True/Available
```

The status reached Ready at t+18s, which fits the 20 second lag set when the
bucket was created. Delete the CloudBucket and check that nothing is left:

```bash
kubectl -n $APPS delete cb once --wait=true --timeout=120s
admin GET /admin/buckets | grep -c 'name=once'
```

<!-- gate: output -->
```text
cloudbucket.lab.bookstore.example "once" deleted from p11-17-apps namespace
0
```

| Run | Buckets created for one CloudBucket | Buckets left after the delete |
|---|---|---|
| Step 11, no key | 2 | 1 |
| Step 12, with the key | 1 | 0 |

The key has limits.

- A real API remembers a key for a limited time. This guide has no figure
  for that time, so do not count on a key to cover a retry that comes much
  later. The [Idempotency-Key draft][idem-draft] leaves the period to each
  API to publish.
- A key must not be reused for a different request. The lab answers the same
  key with another body with a 422 (step 3), which is what the draft asks a
  server to do.
- The key must come from the object, not from a random value on each attempt.
  A new key on every retry makes every retry a new create.

#### Step 13: a 429 storm

The API now allows 4 requests a second with a burst of 4, and 10% of its
accepted calls answer 500. The `storm` helper creates twelve CloudBuckets at
once, labelled `batch=storm`, and waits until all twelve are Ready. This run
uses the controller with its backoff on. The first block sets the faults and
resets the counters:

```bash
ctl_args $ARGS
admin POST '/admin/faults?reset=1&opDelay=3s&readLag=2s&ratePerSec=4&burst=4&error500Pct=10'
admin POST '/admin/stats/reset'
```

<!-- gate: output -->
```text
deployment "bucket-controller" successfully rolled out
opDelay=3s readLag=2s ratePerSec=4 burst=4 error500Pct=10 down=false
stats reset
```

```bash
storm
admin GET /admin/stats
```

<!-- gate: output -->
```text
all 12 Ready after 16 seconds
requests=115 creates=12 replays=0 deletes=0 401=0 429=51 500=4 503=0
```

The `spread` helper finds the bucket or operation URL the API refused most,
and prints the seconds between its first refusals:

```bash
spread
```

<!-- gate: output -->
```text
refused most: /v1/operations/op-14
  18:09:32.457  +0.00s
  18:09:32.832  +0.38s
  18:09:33.532  +0.70s
  18:09:35.120  +1.59s
```

Each refusal of that URL came 0.38, 0.70 and 1.59 seconds after the one
before it. The gaps grow, which is what a per-item exponential backoff with
jitter does. The numbers vary from run to run, and the recording is the source
of these. The controller's events count what it saw:

```bash
kubectl -n $APPS get events -o custom-columns='REASON:.reason' --no-headers | sort | uniq -c | sort -rn | head -5
```

<!-- gate: output -->
```text
     33 RateLimited
     15 Ready
     15 Created
      4 CloudError
      2 Deleted
```

`RateLimited` is the reason for a 429 and `CloudError` for the other failed
calls, here the injected 500s. The namespace also holds the events of the
earlier steps, so the `Created` and `Ready` counts are not only the storm's.
Turn the faults off and delete the storm buckets:

```bash
admin POST '/admin/faults?ratePerSec=0&error500Pct=0'
unstorm
```

<!-- gate: output -->
```text
opDelay=3s readLag=2s ratePerSec=0 burst=4 error500Pct=0 down=false
cloudbucket.lab.bookstore.example "storm-12" deleted from p11-17-apps namespace
```

The fake API sends `Retry-After: 1` with each of those 429s, and this controller
does not read it. The delays above come from the work queue alone.

#### Step 13 (deliberate): the same storm with the backoff off

This run sets `--backoff=false`, so a 429 is retried after 100 milliseconds,
with no error and so no backoff. Everything else is the same.

```bash
ctl_args $ARGS --backoff=false
admin POST '/admin/faults?opDelay=3s&readLag=2s&ratePerSec=4&burst=4&error500Pct=10'
admin POST '/admin/stats/reset'
```

<!-- gate: output -->
```text
deployment "bucket-controller" successfully rolled out
opDelay=3s readLag=2s ratePerSec=4 burst=4 error500Pct=10 down=false
stats reset
```

```bash
storm
admin GET /admin/stats
```

<!-- gate: output -->
```text
all 12 Ready after 14 seconds
requests=1001 creates=12 replays=0 deletes=0 401=0 429=945 500=7 503=0
```

```bash
spread
```

<!-- gate: output -->
```text
refused most: /v1/operations/op-65
  18:09:54.479  +0.00s
  18:09:54.584  +0.11s
  18:09:54.684  +0.10s
# ...
  18:09:55.087  +0.10s
  18:09:55.188  +0.10s
```

The same URL was refused again every 0.10 s. The loop asks again as soon as
its short wait ends, whether or not the API has room. Turn the faults off,
delete the storm buckets and put the backoff back:

```bash
admin POST '/admin/faults?ratePerSec=0&error500Pct=0'
unstorm
ctl_args $ARGS
```

<!-- gate: output -->
```text
opDelay=3s readLag=2s ratePerSec=0 burst=4 error500Pct=0 down=false
cloudbucket.lab.bookstore.example "storm-12" deleted from p11-17-apps namespace
deployment "bucket-controller" successfully rolled out
```

| Run | Ready after | Requests | 429s | 500s |
|---|---|---|---|---|
| Backoff on | 16 s | 115 | 51 | 4 |
| Backoff off (retry after 100 ms) | 14 s | 1001 | 945 | 7 |

The rows are the recording shown here, the fourth run on the runner. With the
backoff on, the four runs were Ready after 16, 16, 21 and 29 seconds, with 115,
115, 142 and 147 requests, 51 to 68 429s and 3 to 6 500s. With it off they took
13 to 14 seconds and 875 to 1077 requests. The comparison holds across all
four: the backoff run is not faster and sends between a sixth and a ninth of
the requests.

Be clear about the trade. The run with the backoff finished no sooner, 16 seconds
against 14, and it sent about an eighth of the requests, 115 against 1001. In
this lab the faster run looks better because nothing else calls the API. A
real account's rate limit is shared with every other client. The loop spends
that shared limit on refusals, and the other clients pay for it.

#### Step 14: a bucket deleted outside the cluster

A bucket can disappear without the cluster knowing, for example when someone
deletes it in the cloud console. This step creates two CloudBuckets with
different policies for that case, then deletes both buckets through the lab
API, outside the cluster. The two objects are custom resources, not Pods, so
the Pod baseline from [01.01][p01] does not apply
to their fields.

```bash
kubectl -n $APPS apply -f - <<'YAML'
apiVersion: lab.bookstore.example/v1alpha1
kind: CloudBucket
metadata:
  name: gone-recreate
spec: {retentionDays: 30, onExternalDelete: Recreate}
---
apiVersion: lab.bookstore.example/v1alpha1
kind: CloudBucket
metadata:
  name: gone-report
spec: {retentionDays: 30, onExternalDelete: Report}
YAML
```

<!-- gate: output -->
```
cloudbucket.lab.bookstore.example/gone-recreate created
cloudbucket.lab.bookstore.example/gone-report created
```

```bash
cbs gone-recreate gone-report
```

<!-- gate: output -->
```
NAME            READY   REASON      EXTERNAL   INCARNATION
gone-recreate   True    Available   bkt-30     <none>
gone-report     True    Available   bkt-31     <none>
```

Reset the counters, then remove both buckets outside the cluster. `$REC` and
`$REP` hold the two external IDs the lab read from the objects' status,
`bkt-30` and `bkt-31`.

```bash
admin POST '/admin/stats/reset'
admin DELETE /admin/buckets/$REC; admin DELETE /admin/buckets/$REP
```

<!-- gate: output -->
```text
stats reset
removed=true
removed=true
```

The controller finds the missing buckets at its next resync. The lab waits for
the recreate, then reads both objects and the API's counters:

```bash
await gone-recreate 60
cbs gone-recreate gone-report
admin GET /admin/stats
```

<!-- gate: output -->
```text
t+0s   op= Ready=False/Recreating
t+1s  bkt-32 op=op-109 Ready=False/Creating
t+4s  bkt-32 op= Ready=True/Available
NAME            READY   REASON                    EXTERNAL   INCARNATION
gone-recreate   True    Available                 bkt-32     1
gone-report     False   ExternalResourceMissing   bkt-31     <none>
requests=9 creates=1 replays=0 deletes=0 401=0 429=0 500=0 503=0
```

The events show what each policy did:

```bash
evs gone-recreate
```

<!-- gate: output -->
```
TYPE      REASON                    MESSAGE
Normal    Created                   asked the cloud for a bucket: bkt-30, operation op-107
Normal    Ready                     bucket bkt-30 is available
Warning   ExternalResourceMissing   bucket bkt-30 is gone from the cloud; policy Recreate
Normal    Created                   asked the cloud for a bucket: bkt-32, operation op-109
Normal    Ready                     bucket bkt-32 is available
```

```bash
evs gone-report
```

<!-- gate: output -->
```
TYPE      REASON                    MESSAGE
Normal    Created                   asked the cloud for a bucket: bkt-31, operation op-108
Normal    Ready                     bucket bkt-31 is available
Warning   ExternalResourceMissing   bucket bkt-31 is gone from the cloud; policy Report
```

With `Recreate`, the controller asked the cloud for a new bucket, `bkt-32`,
and the status went back to Ready. The stats show one create, and the
INCARNATION column moved from `<none>` to `1`.

With `Report`, the status went to Ready=False with the reason
`ExternalResourceMissing`. The status still names `bkt-31`, and the
controller made no create. The bucket stays missing until a person acts.

Pick the policy by what the bucket held:

- `Recreate` fits a bucket that is only a cache, or one where nothing must
  survive. The new bucket is empty, and its Ready status says nothing about
  the data that is gone.
- `Report` fits a bucket where data lived. The controller stops, shows the
  reason in the status and the events, and leaves the decision to a person.

For how the status and conditions are meant to read, see
[11.14, status and conditions][c14-cond].

#### Step 15: drift on a resync

Drift is a change made in the cloud, not in the cluster. Here someone sets
`retentionDays` to 1 on the bucket for `books`. The controller finds the change
at its next resync. The lab sets the resync to 10 seconds.

```bash
admin PATCH "/admin/buckets/$BOOKS?retentionDays=1"
admin GET /admin/buckets | grep "^$BOOKS "
```

<!-- gate: output -->
```text
changed=true
bkt-1 name=books retentionDays=1 tags=lab.bookstore.example/owner=p11-17-apps/books
```

`$BOOKS` is `bkt-1`, the external ID of `books`. After the resync, the cloud
value is back to 30, and the controller wrote one warning:

```bash
admin GET /admin/buckets | grep "^$BOOKS "
evs books | grep -E 'TYPE|Drift'
```

<!-- gate: output -->
```text
bkt-1 name=books retentionDays=30 tags=lab.bookstore.example/owner=p11-17-apps/books
TYPE      REASON           MESSAGE
Warning   DriftCorrected   retentionDays was 1 in the cloud, set back to 30
```

The lab resync is 10 seconds. The real projects wait longer, as the table
above gives it:

- ACK resyncs once every 10 hours by default ([drift recovery][ack-drift]).
- Azure Service Operator resyncs every 1 hour by default, set by
  `AZURE_SYNC_PERIOD` ([FAQ][aso-faq]).
- Crossplane's managed reconciler polls every 1 minute by default, and
  providers may set their own ([reconciler source][xp-rt]).

A change made in the cloud can therefore stay for hours before a controller
with a 10 hour resync puts it back. Test the drift path with a short resync,
and know the real interval of the controller you run.

#### Step 16 (deliberate): deleted while the API is down

This step turns the cloud API off on purpose. The lab has an admin switch
that makes the API answer 503 to every call. With the API down, delete the
CloudBucket and watch what the controller does.

The controller holds the object. Its finalizer,
`lab.bookstore.example/external-bucket`, tells Kubernetes that the controller
must clean up the bucket first. Kubernetes sets `deletionTimestamp` at once
and keeps the object until the finalizer list is empty. Once a deletion is
requested, a finalizer can be removed but not added
([Kubernetes: finalizers][k8s-fin]).

Turn the fault on and delete the bucket without waiting:

```bash
admin POST '/admin/faults?down=true'
kubectl -n $APPS delete cb books --wait=false
```

<!-- gate: output -->
```
opDelay=3s readLag=2s ratePerSec=0 burst=4 error500Pct=0 down=true
cloudbucket.lab.bookstore.example "books" deleted from p11-17-apps namespace
```

The namespace is `p11-17-apps`, the one the lab created for this run. The
`opDelay=` line is the lab's report of its fault settings.

Check the object. It has a deletion timestamp, the finalizer is still there,
and the Synced condition says why:

```bash
echo "deletionTimestamp: $(kubectl -n $APPS get cb books -o jsonpath='{.metadata.deletionTimestamp}' | sed -E 's/.+/set/')"
kubectl -n $APPS get cb books -o jsonpath='finalizers: {.metadata.finalizers}{"\nSynced: "}{.status.conditions[?(@.type=="Synced")].reason}{": "}{.status.conditions[?(@.type=="Synced")].message}{"\n"}'
```

<!-- gate: output -->
```
deletionTimestamp: set
finalizers: ["lab.bookstore.example/external-bucket"]
Synced: DeleteFailed: cloud API answered 503: {"error":"unavailable"}
```

The events show the same failure. Each retry records one:

```bash
evs books | grep -E 'TYPE|DeleteFailed' | head -3
```

<!-- gate: output -->
```
TYPE      REASON           MESSAGE
Warning   DeleteFailed     deleting bucket bkt-1: cloud API answered 503: {"error":"unavailable"}
Warning   DeleteFailed     deleting bucket bkt-1: cloud API answered 503: {"error":"unavailable"}
```

The bucket is `bkt-1` in the cloud. The object is not gone, and nothing
in the cloud has changed yet. That is the point of the finalizer: the
Kubernetes object cannot disappear while its bucket is still there.

Bring the API back up and wait for the object to go:

```bash
admin POST '/admin/faults?down=false'
kubectl -n $APPS wait --for=delete cb/books --timeout=120s
```

<!-- gate: output -->
```
opDelay=3s readLag=2s ratePerSec=0 burst=4 error500Pct=0 down=false
cloudbucket.lab.bookstore.example/books condition met
```

Now read the API log and the events together. The log shows what the
controller sent to the cloud:

```bash
admin GET /admin/buckets | grep -c "^$BOOKS "
apilog 'DELETE' | tail -3
evs books | grep -E 'TYPE|Deleted'
```

<!-- gate: output -->
```
0
18:10:44.446 method=DELETE path=/v1/buckets/bkt-1 status=202 note="deleting bkt-1, op-111"
18:10:45.448 method=DELETE path=/v1/buckets/bkt-1 status=202 note="deleting bkt-1, op-112"
18:10:46.450 method=DELETE path=/v1/buckets/bkt-1 status=404 note="not found"
TYPE      REASON           MESSAGE
Normal    Deleted          bucket bkt-1 is gone from the cloud
```

`tail -3` shows the last three DELETE calls. Two answered 202 (`op-111` and
`op-112`), and each started a new operation, because the bucket was still
being deleted. The third answered 404, because the bucket was gone. The
controller treats that as done, and the finalizer comes off. Earlier DELETE
calls, the first 202 and the 503s during the outage, fall outside `tail -3`.
The fake counts one delete per bucket in its `deletes` counter, however often
it is asked, and each repeat still returns a new operation ID, so the
controller can ask again until the bucket is gone. That is the fake's
behaviour, and this controller relies on it: it sends the DELETE again on every
poll until a read returns 404. Many real APIs answer a repeat DELETE for a
bucket that is already deleting with a 409 or a 400, or bill or rate-limit it.
A controller for a real API should record "delete requested" in status and
then only read until NotFound. The lab does not do that.

If the API stays down, or the credential never works again, the object stays
in Terminating. [08.05][d08]
covers how to find and clear a stuck finalizer. Clearing this one by hand lets
the object go while the bucket stays in the cloud, so the bucket leaks. The lab
does not do that. Check why the finalizer is held before you touch it.

#### Step 17: Orphan, then adoption

Step 16 deleted the bucket. This step shows the other policy, where the
bucket outlives the object. The manifest below sets `deletionPolicy: Orphan`.
It is a complete CloudBucket. A CloudBucket is a custom resource, not a Pod,
so the Pod fields of the chapter baseline do not apply to it.

```bash
kubectl -n $APPS apply -f - <<'YAML'
apiVersion: lab.bookstore.example/v1alpha1
kind: CloudBucket
metadata:
  name: keep
spec:
  retentionDays: 30
  deletionPolicy: Orphan
YAML
```

<!-- gate: output -->
```
cloudbucket.lab.bookstore.example/keep created
```

Wait for the bucket to become ready, record its external ID, then delete
the object:

```bash
await keep 60
KEEP=$(kubectl -n $APPS get cb keep -o jsonpath='{.status.externalID}')
kubectl -n $APPS delete cb keep --wait=true --timeout=120s
```

<!-- gate: output -->
```
t+0s  bkt-33 op=op-113 Ready=False/Creating
t+3s  bkt-33 op= Ready=True/Available
cloudbucket.lab.bookstore.example "keep" deleted from p11-17-apps namespace
```

The object is gone, and the bucket is still in the cloud. Check the cloud
and the events:

```bash
admin GET /admin/buckets | grep "^$KEEP "
evs keep
```

<!-- gate: output -->
```
bkt-33 name=keep retentionDays=30 tags=lab.bookstore.example/owner=p11-17-apps/keep
TYPE     REASON     MESSAGE
Normal   Created    asked the cloud for a bucket: bkt-33, operation op-113
Normal   Ready      bucket bkt-33 is available
Normal   Orphaned   policy Orphan: bucket bkt-33 stays in the cloud, with its owner tag
```

The bucket carries an owner tag, `lab.bookstore.example/owner=p11-17-apps/keep`,
which names the object that made it. The `Orphaned` event says the
controller let it go on purpose.

Now create a new CloudBucket with the same name and `adoptExisting: true`.
The manifest is complete. It does not set `deletionPolicy`:

```bash
kubectl -n $APPS apply -f - <<'YAML'
apiVersion: lab.bookstore.example/v1alpha1
kind: CloudBucket
metadata:
  name: keep
spec:
  retentionDays: 30
  adoptExisting: true
YAML
```

<!-- gate: output -->
```
cloudbucket.lab.bookstore.example/keep created
```

Wait for it to be ready, then compare the external ID with the one you saved:

```bash
await keep 40
cbs keep
echo "the same bucket again: $([ "$(kubectl -n $APPS get cb keep -o jsonpath='{.status.externalID}')" = "$KEEP" ] && echo yes || echo no)"
```

<!-- gate: output -->
```
t+0s  bkt-33 op= Ready=/
t+1s  bkt-33 op= Ready=True/Available
NAME   READY   REASON      EXTERNAL   INCARNATION
keep   True    Available   bkt-33     <none>
the same bucket again: yes
```

The new object adopted `bkt-33`, the same bucket the first object left behind.
Adoption rests on trust in the owner tag. The controller takes the one bucket
whose tag names this object, `p11-17-apps/keep`, and nothing else checks it.
The unit test in step 4 shows a bucket tagged for another owner is ignored,
but no cluster step runs a bucket with a wrong or forged tag. Turn
`adoptExisting` on only for an object whose bucket you have checked, and
decide who may write the tag before you rely on it.

#### Step 18: the footprint, and the clean up

Three commands read the footprint. The first reads the node container. The
second reads the kernel's memory pressure file, or prints a message when the
host does not have one:

```bash
docker stats --no-stream --format 'node container: {{.MemUsage}} of memory, {{.CPUPerc}} CPU' $node
```

<!-- gate: output -->
```
node container: 636.4MiB / 15.33GiB of memory, 9.99% CPU
```

```bash
if [ -r /proc/pressure/memory ]; then cat /proc/pressure/memory; else echo "no /proc/pressure/memory on this host"; fi
```

<!-- gate: output -->
```
some avg10=0.00 avg60=0.00 avg300=0.00 total=10
full avg10=0.00 avg60=0.00 avg300=0.00 total=10
```

The node container used 636.4 MiB of the 15.33 GiB that `docker stats`
reports, and `$node` is the node's container, `p11-17-ctl-control-plane`. The
pressure stall information was read at the end of the run, and both lines show
0.00 on every average, so the node was not stalling on memory then.

The `memlog` file holds one sample every 5 s, as the echo line says. The peak
is the largest value in it, converted to MiB:

```bash
echo "peak node memory in $(wc -l < memlog | tr -d ' ') samples, 5 s apart: $(awk '{v=$1; if (v ~ /GiB/) {sub(/GiB/,"",v); v*=1024} else sub(/MiB/,"",v); if (v+0>m) m=v+0} END{printf "%.0f MiB", m}' memlog)"
```

<!-- gate: output -->
```
peak node memory in 37 samples, 5 s apart: 634 MiB
```

Clean up every CloudBucket in the namespace, then check that the cloud is
empty:

```bash
kubectl -n $APPS delete cb --all --wait=true --timeout=180s | tail -1
admin GET /admin/buckets | tail -1
```

<!-- gate: output -->
```
cloudbucket.lab.bookstore.example "legacy" deleted from p11-17-apps namespace
0 buckets
```

After the delete, the cloud reports zero buckets. The namespace itself is
not removed by this step.

### What did not work the first time

Each of these changed the lab or its tests. The first was found while the
tests were written, before any recording. The next three are the first two
runs on the runner and a try on a laptop. The last follows the third run.

1. The first version of the test of a delete during the read lag looped until
   the lag ended, because the controller kept asking to delete a bucket it had
   never read. `finalize` now treats a delete the cloud accepted as proof that
   the bucket was readable, and it asks again after a 404 until it has seen the
   bucket.
2. Run 1 ([50843606330][run1]) worked end to end, but the fake API took its
   read lag from the current setting. Raising the lag to 20 seconds for the
   crash steps hid the buckets that already existed, and `books` was reported
   missing twice. The lag and the ready time are now fixed when a bucket is
   created, and `TestNewLagDoesNotHideExistingBuckets` pins that.
3. Run 2 ([50845456543][run2]): the `spread` helper of step 13 picked the
   shared create URL, so it showed twelve first attempts a few milliseconds
   apart, not one object retrying. It now picks the bucket or operation URL
   the API refused most. Several commands in one block had also printed their
   output together, so the steps were split into blocks of one to three
   commands.
4. A run on a laptop with a small shared Docker VM stopped at the script's own
   check ("the control panel did not answer through the port-forward"). The
   recorded runs are all on the runner.
5. Run 3 ([50846935701][run3]) was clean, and the second review then found that
   the Role granted `update` on `cloudbuckets` and `cloudbuckets/status`, which
   the code never calls, because the finalizer and the status go through
   `Patch`. The Role lost both `update` verbs, and run 4 shows the controller
   still reaches Ready.

### Cited, not run

The lab runs a fake API. Everything below is a claim read from its source,
not a result the lab measured.

- **Real cloud APIs.** ACK, Config Connector, Azure Service Operator and the
  Crossplane providers are in the table, from their documentation:
  [ACK deletion policy][ack-del], [ACK drift recovery][ack-drift],
  [ACK adopted resource][ack-adopted], [Config Connector deleting
  resources][cc-del], [resource IDs][cc-id], [reconciliation][cc-rec],
  [ASO annotations][aso-ann], [ASO adoption][aso-adopt], [ASO FAQ][aso-faq],
  [Crossplane managed resources][xp-mr] and the [v1.20 page][xp-v120].
- **Scaffolding with kubebuilder and controller-gen.** The example is
  hand-written, like 11.14's. [Kubebuilder v4.16.0][kb-v416] (2026-09-10)
  scaffolds controller-runtime v0.25.0 for Kubernetes 1.37, and
  [11.02](02-operator-development.md) shows the scaffold.
- **Two controller replicas with leader election while side effects are in
  flight.** Leader election is off in the lab, with one replica. The
  mechanism is in [11.14][c14-leader],
  and fencing is the subject of [11.16](16-partitions-pauses-and-fencing.md).
- **A CloudBucket deleted before its external ID is written.** With the
  finalizer on, the create accepted, the process killed and the object
  deleted, the bucket is stranded. Only the owner tag can find it, and the lab
  runs no sweeper. A NotFound is not proof of absence either ([EC2 eventual
  consistency][ec2-eventual]).
- **That default-deny blocks traffic, and that only the controller reaches the
  fake API.** The lab sends no blocked traffic, so the policies are applied
  and not tested. Their behaviour, and the need for a network plugin that
  enforces them, is in the [Kubernetes network policy
  documentation][k8s-netpol].
- **The darwin-arm64 path, and the kind download branch.** The script
  carries pins for Go, kind and envtest on darwin-arm64, with a `shasum`
  fallback. The pins were checked against the upstream checksums, but no run on
  a Mac completed, and `setup-envtest list --os darwin --arch arm64` is the
  only part of that path that ran. The runner has kind preinstalled, so the
  branch that downloads kind and checks its SHA-256 ran on no recorded run.
- **Honouring `Retry-After`.** The fake API sends it and the controller uses
  the work queue's backoff only ([RFC 6585, section 4][rfc6585] and
  [RFC 9110, section 10.2.3][rfc9110]).
- **How long a real API remembers an idempotency key.** No retention figure
  is sourced here, and the `Idempotency-Key` header is still an Internet-Draft,
  `draft-ietf-httpapi-idempotency-key-header-09` ([the draft][idem-draft]).
  The [EC2 idempotency page][ec2-idem] gives the token's format and no
  retention.
- **A tenant claiming another tenant's bucket by tag in a real provider.**
  Only a unit test shows that a bucket tagged for another owner is ignored.
  The real behaviour is in the [ACK][ack-adopted] and [ASO][aso-adopt]
  adoption pages.

## How it works under the hood

### The work queue and `Forget`

Every pass starts from a key, the namespace and name of one CloudBucket, taken
from a work queue. What `Reconcile` returns decides the key's next move, as
the controller-runtime source shows ([controller.go][cr-loop]):

- A non-nil error adds the key again through the rate limiter, so it waits
  `When(key)`, and each further failure of the same key waits longer.
- `RequeueAfter` is not an error. The queue calls `Forget`, which resets the
  key's failure count, and adds the key again after the delay. A bucket that is
  still Creating returns `RequeueAfter: r.Poll`, so polling never builds up
  backoff.
- A result with neither also calls `Forget`, and the key waits for the next
  event.

### The rate limiter

The limiter this controller passes is the per-item exponential limiter with a
spread. In full:

```go
func (r *Reconciler) RateLimiter() workqueue.TypedRateLimiter[reconcile.Request] {
	return &jittered{inner: workqueue.NewTypedItemExponentialFailureRateLimiter[reconcile.Request](r.BackoffBase, r.BackoffMax)}
}

type jittered struct {
	inner workqueue.TypedRateLimiter[reconcile.Request]
	mu    sync.Mutex
	rng   *rand.Rand
}

func (j *jittered) When(item reconcile.Request) time.Duration {
	d := j.inner.When(item)
	j.mu.Lock()
	defer j.mu.Unlock()
	if j.rng == nil {
		j.rng = rand.New(rand.NewPCG(7, 11))
	}
	return time.Duration(float64(d) * (0.5 + 0.5*j.rng.Float64()))
}
func (j *jittered) Forget(item reconcile.Request)          { j.inner.Forget(item) }
func (j *jittered) NumRequeues(item reconcile.Request) int { return j.inner.NumRequeues(item) }
```

The spread of half to the whole is this chapter's choice, not a library value.
The generator has a fixed seed, so the lab's waits repeat from run to run. A
controller you ship wants a random seed. `TestBackoffGrowsPerItemAndForgets`
shows the shape with a 100 ms base and a 1 s cap: an item that fails six
times waits 67, 184, 339, 586, 826 and 995 ms, a second item's first wait is
independent of the first, and `Forget` clears the count.

Passing a `RateLimiter` in the options replaces the default one. The stock
controller already has only a per-item limiter, because the overall token bucket
(10 queries a second, burst 100) lives in client-go's
`DefaultTypedControllerRateLimiter` and controller-runtime reaches it only with
the priority queue off ([client-go][drl], [controller-runtime][crl]). Even
that bucket paces only the requeues that follow an error, one per `When` call,
inside one controller's work queue. A `RequeueAfter` result bypasses it, and
it is per process, so it is no budget for an account. This controller has no
account-wide limit of its own, only the per-item one. The production notes say
what to add.

### Status and finalizer writes do not wake the loop

The controller watches CloudBuckets with
`builder.WithPredicates(predicate.GenerationChangedPredicate{})`. A status
patch and a finalizer patch do not change `metadata.generation`, so they
queue no pass. Without the predicate, every status write would wake the
controller that wrote it. A delete does change the generation: when the API
server marks an object with finalizers as deleting, it increments the
generation ([store.go][k8s-store]), so the predicate lets the delete through.
Step 16 shows a delete reaching the controller.

That leaves drift detection to a timer. A Ready bucket returns
`RequeueAfter: r.Resync`, and the next pass reads the cloud again. The resync
is a timer the controller sets, not an informer resync.

### Read-your-writes

The controller reads CloudBuckets from the informer cache, and `main.go` turns
on `EnableReadYourWritesConsistency` for the client, so a read after the
controller's own write sees that write. [11.14][c14-rw]
explains the option and what it costs. Without it, a pass right after the
status patch could read the object without its ID and send another create. The
key would turn that create into a replay, which is one more reason the key is
not optional.

The fake cloud's read lag is a different thing. It is the cloud's cache, and
the controller's observed flag and window answer it.

### Status is one merge patch per pass

A pass changes the object in memory and writes the status once, when `sync`
returns. The write is a merge patch against a copy taken at the start of the
pass, and it is skipped when nothing changed:

```go
func (r *Reconciler) save(ctx context.Context, cb, base *CloudBucket) error {
	if equality.Semantic.DeepEqual(base.Status, cb.Status) {
		return nil
	}
	return r.Status().Patch(ctx, cb, client.MergeFrom(base))
}
```

The finalizer is the one earlier write: it is its own patch, made before the
create. `finalize` saves status itself on the paths that return early, because
it ends by removing the finalizer rather than by returning to `Reconcile`.

### The lab's API server

envtest starts a real API server and etcd, and no kubelet. No Pod runs, so the
unit tests exercise the reconciler against a real API server, with the fake
cloud in the same process. The [11.14 section on envtest][c14-envtest]
says what that does and does not show. The kill in the tests is a function
that returns an error between the create and the status write. The lab's kill
is `os.Exit(137)` in the same place.

### HTTP answers the controller must read

- **202 Accepted.** The cloud took the create and runs it as an operation. The
  controller keeps the operation ID and polls it. Step 9 shows it.
- **404 Not Found.** A read that found nothing. During a read lag it means
  "not yet", so one 404 is not a delete.
- **422.** The idempotency-key draft says a key reused with another payload
  SHOULD get a 422 ([the draft][idem-draft]). The fake does, in step 3.
- **429 Too Many Requests.** [RFC 6585, section 4][rfc6585] defines the code.
  The response MAY include `Retry-After`.
- **503 Service Unavailable.** With a 503, `Retry-After` says how long the
  service is expected to be unavailable ([RFC 9110, section
  10.2.3][rfc9110]).

`Retry-After` is an HTTP date or a number of seconds (same section), so a
controller that reads it has to accept both. The fake API's counters track 401,
429, 500 and 503 separately, so a storm shows each class.

## Production notes

> **In production:** the rate limit belongs to the account, not to a
> controller. This controller has only a per-item limiter, so three
> controllers on one account spend its quota three times over. Put the
> account's budget in a client-side limiter around the cloud client, such as
> `golang.org/x/time/rate` with `Limiter.Wait` before each request, and share
> it between every caller of that account: one process, or a gateway when
> several processes use the account. A token bucket joined to the per-item
> limiter with `NewTypedMaxOfRateLimiter` in `Options.RateLimiter` is not that
> budget. It only spaces the retries after an error, for one controller in one
> process, and client-go's own comment on the bucket says "This is only for
> retry speed". A `RequeueAfter` result, which covers every poll, resync and
> create here, goes through `Forget` and `AddAfter` and never touches it, so
> normal traffic would still reach the cloud unthrottled.

> **In production:** the resync interval is a cost and a decision. A short one
> finds drift sooner and spends API calls on every bucket, all the time. The
> real projects differ widely: ACK resyncs every 10 hours by default, Azure
> Service Operator every hour, the Crossplane managed reconciler polls every
> minute, and Config Connector documents its default per resource (the table
> above has the sources). Decide first whether the controller corrects drift
> or only reports it, then choose the interval and write the reason down.

> **In production:** the defaults differ between projects, so set the policy
> on each object where data lives. ACK and Config Connector delete the cloud
> resource by default, and `services.k8s.aws/deletion-policy: retain` or
> `cnrm.cloud.google.com/deletion-policy: abandon` keeps it. ASO manages by
> default, and `serviceoperator.azure.com/reconcile-policy: detach-on-delete`
> leaves the Azure resource when Kubernetes deletes. Crossplane's
> `deletionPolicy` on legacy managed resources defaults to `Delete` (the v1.20
> page; the v2.5 page does not describe the field). Never let a default decide for a
> bucket that holds data.

> **In production:** cloud-side deletion protection and versioning are the
> last line. A controller bug, a stale delete or a wrong policy should not
> destroy data for good. Turn on the provider's own protection where it has
> one, so that a deleted object can still be recovered when every control
> above has failed.

> **In production:** the owner tag is the adoption key, so whoever can write it
> can claim a bucket. Restrict tag writes to the controller's identity with
> the cloud's own policy tools, and check that with those tools, not by
> reading the controller's code. A `<namespace>/<name>` value is unique only
> inside one cluster, so when several clusters share an account, add a cluster
> identifier to the value.

> **In production:** a stored token outlives the Pod and can leak through
> backups and logs. Prefer workload identity where the cloud offers it, as
> [11.12][c12] discusses.

> **In production:** this controller exposes no metrics and runs one replica
> without leader election, so the lab shows only what is new. Turn on metrics
> and alert on reconcile errors and on objects stuck in Creating before you run
> it unattended. [11.14][c14-metrics]
> lists what to watch, and
> [leader election][c14-leader]
> is what two replicas need.

> **In production:** a finalizer needs a credential that still works. If the
> token is revoked for good, the object stays in Terminating, as step 16 shows
> for an outage that ends. [08.05][d08]
> has the ladder for a finalizer whose controller cannot finish. Clearing it
> by hand lets the object go while the bucket stays in the cloud.

> **In production:** a key identifies one request. This controller's key is
> the UID and the incarnation, which does not change when the spec does. By
> reading the code, not by a run: a spec edit between a crash and the restart
> sends the old key with a new body, the fake API answers 422, and the object
> reports `CloudError` on every retry until the spec matches the first request
> again. Decide what such an edit should mean before you ship.

> **In production:** do not make `Recreate` the default. It makes an empty
> bucket, and `Ready=True` says nothing about the data that went missing.

## Quick Reference

Apply a CloudBucket, with the manifest of step 9, and read its state. `cb` is
the CRD's short name:

```bash
kubectl -n $APPS apply -f - <<'YAML'
apiVersion: lab.bookstore.example/v1alpha1
kind: CloudBucket
metadata:
  name: books
spec:
  retentionDays: 30
YAML
kubectl -n $APPS get cb books
kubectl -n $APPS get cb books -o jsonpath='{.status.externalID}'
```

A bucket the controller creates and owns. It is deleted with the object,
reported (not recreated) if it vanishes outside the cluster, and no existing
bucket is adopted. Every field is set on purpose:

```yaml
apiVersion: lab.bookstore.example/v1alpha1
kind: CloudBucket
metadata:
  name: archive
  namespace: p11-17-apps
spec:
  retentionDays: 30
  deletionPolicy: Delete
  onExternalDelete: Report
  adoptExisting: false
```

A CloudBucket is a custom resource, so it carries no Pod fields. The
baseline of [01.01][p01-base] applies to the
controller's Deployment, which step 7 shows in full.

See one object's events, wait for a delete to finish, and check what the
controller's ServiceAccount may do:

```bash
kubectl -n $APPS get events --field-selector involvedObject.name=books
kubectl -n $APPS wait --for=delete cb/books --timeout=120s
kubectl auth can-i delete cloudbuckets -n $APPS \
  --as=system:serviceaccount:$CTL:bucket-controller
```

Checklist before a CloudBucket controller runs against a real account:

- [ ] The external ID is written in the same pass as the create.
- [ ] Every create carries an idempotency key that is the same on a retry.
- [ ] The finalizer goes on before the create.
- [ ] `deletionPolicy` is set on every object, not left to the default.
- [ ] `onExternalDelete` is `Report` unless a recreate is wanted and reviewed.
- [ ] `adoptExisting` is `false` unless an owner has approved the adoption.
- [ ] Only the controller's identity can write the owner tag in the cloud.
- [ ] Its ServiceAccount has no `get secrets` and no `delete` on its own kind.
- [ ] Calls go through one client-side limiter per account; failures back off
      per item with jitter.
- [ ] The resync interval is chosen, and drift is corrected or reported on
      purpose.
- [ ] Cloud-side deletion protection and versioning are on.

## Test your understanding

**1. The controller is killed after the create and before the status write.
Why does the tag lookup on the restart not prevent a duplicate, and what does?**

<details markdown="1"><summary>Show answer</summary>

The lookup is a read, and reads lag. In step 11 the read lag was 20 seconds,
so a list by tag about a second after the create could not see the bucket. The
restarted controller got `matched 0` and created again, with no key:

<!-- gate: output -->
```
18:08:40.340 method=GET path=/v1/buckets status=200 note="tag=\"lab.bookstore.example/owner=p11-17-apps/dup\" matched 0"
18:08:40.341 method=POST path=/v1/buckets status=202 note="created op-2 bkt-3 key=\"\""
18:08:41.524 method=GET path=/v1/buckets status=200 note="tag=\"lab.bookstore.example/owner=p11-17-apps/dup\" matched 0"
18:08:41.525 method=POST path=/v1/buckets status=202 note="created op-3 bkt-4 key=\"\""
```

With the key (step 12), the second create names the same key, and the API
answers it as a replay of the first operation:

<!-- gate: output -->
```
18:09:06.387 method=POST path=/v1/buckets status=202 note="created op-7 bkt-5 key=\"<uid>-0\""
# ...
18:09:07.575 method=POST path=/v1/buckets status=202 note="replay of key <uid>-0: op-7 bkt-5"
```

The key stops the duplicate. The lookup cannot, because it ran before the
first create was visible.

</details>

**2. What changes on a recreate, and why does the key include an
incarnation?**

<details markdown="1"><summary>Show answer</summary>

With `onExternalDelete: Recreate`, the controller clears the ID and bumps the
incarnation, so the next create sends a different key. Without that, the key
would be the old one, and the API would replay the operation that made the
bucket that is gone. In step 14 the recreated object shows incarnation 1 and a
new bucket, and the object that reports leaves the old ID in place:

<!-- gate: output -->
```
NAME            READY   REASON                    EXTERNAL   INCARNATION
gone-recreate   True    Available                 bkt-32     1
gone-report     False   ExternalResourceMissing   bkt-31     <none>
```

`TestExternalDeleteByPolicy` pins it: three creates in all, and the recreate
made a new bucket, not a replay.

</details>

**3. A read returns 404 for a bucket the controller created two seconds ago.
Is it a delete, and which fields decide?**

<details markdown="1"><summary>Show answer</summary>

Probably lag, and the controller decides with two fields in status: `observed`
and `acceptedAt`. While no read has returned the bucket and the create was
accepted less than the propagation window ago (90 seconds by default), the 404
is a lag, and the object stays `Ready=False` with the reason `Creating`. In
step 9 the bucket's reads answered 404 twice, then 200:

<!-- gate: output -->
```
18:08:35.594 method=GET path=/v1/buckets/bkt-1 status=404 note="not found"
18:08:36.600 method=GET path=/v1/buckets/bkt-1 status=404 note="not found"
18:08:37.601 method=GET path=/v1/buckets/bkt-1 status=200 note=""
```

After a read has returned the bucket, a 404 is a delete, and
`onExternalDelete` decides what happens. A bucket that stays unreadable past
the window is reported as missing too, so the window has to be longer than the
API's worst lag.

</details>

**4. The backoff run finished no sooner than the naive loop. Why would you still
choose it?**

<details markdown="1"><summary>Show answer</summary>

Step 13 ran twelve buckets against an API that allowed 4 requests a second.
With the backoff on, all twelve were Ready after 16 seconds:

<!-- gate: output -->
```
all 12 Ready after 16 seconds
requests=115 creates=12 replays=0 deletes=0 401=0 429=51 500=4 503=0
```

With the backoff off, a 429 was retried after 100 milliseconds. All twelve were
Ready after 14 seconds, and the API saw 1001 requests, 945 of them refused:

<!-- gate: output -->
```
all 12 Ready after 14 seconds
requests=1001 creates=12 replays=0 deletes=0 401=0 429=945 500=7 503=0
```

In this recording, the fourth run, the backoff run took 2
seconds longer and sent 886 fewer requests. In the
lab nothing else calls the API, so the fast run looks better. A real account's
limit is shared with every other client, and a loop that spends it on refusals
takes it from them.

</details>

**5. Security: who can make the controller adopt a bucket, and what stops a
tenant from claiming another tenant's bucket?**

<details markdown="1"><summary>Show answer</summary>

`adoptExisting: true` in the spec asks for adoption (step 10), and it is off
by default. Anyone who can create or edit a CloudBucket in a namespace can set
it, so RBAC on that namespace decides who may ask ([05.01][s01]).
The match is on the owner tag, whose value is `<namespace>/<name>`, so within
one cluster a CloudBucket in another namespace writes a different tag and
cannot match this bucket. Across clusters that share an account the value can
repeat, so add a cluster identifier to it. Two matches are refused. `TestAdoptByTag` leaves a bucket tagged for
another owner alone.

The tag is only as strong as the control over who can write it in the cloud.
That control is outside the cluster, and no step here runs it. Restrict tag
writes to the controller's identity, and see the adoption pages of ACK and ASO
for how real projects behave.

</details>

**6. Security: the controller cannot `get secrets` or `delete cloudbuckets`.
How does it still read its API token and finish a deletion?**

<details markdown="1"><summary>Show answer</summary>

The token is a Secret mounted as a read-only volume, so the kubelet delivers
it and the controller reads the file on every call. It never asks the API
server for the Secret. A delete is the user's: it sets the deletion timestamp
and the object stays until the finalizer is gone, and the controller removes
its own finalizer with a patch. Step 8b asks the API what the controller's
ServiceAccount may do:

<!-- gate: output -->
```
get secrets                  no
delete cloudbuckets          no
patch cloudbuckets           yes
```

</details>

**7. You orphan a bucket, then adopt it from a new CloudBucket. What makes the
adoption work, and what is trusted?**

<details markdown="1"><summary>Show answer</summary>

Step 17 deletes a CloudBucket with `deletionPolicy: Orphan`. The cloud bucket
stays, with its owner tag:

<!-- gate: output -->
```
bkt-33 name=keep retentionDays=30 tags=lab.bookstore.example/owner=p11-17-apps/keep
```

A new CloudBucket with the same name and `adoptExisting: true` finds the bucket
by that tag and takes it over:

<!-- gate: output -->
```
t+1s  bkt-33 op= Ready=True/Available
NAME   READY   REASON      EXTERNAL   INCARNATION
keep   True    Available   bkt-33     <none>
the same bucket again: yes
```

The tag is what survives the delete, and the tag is what is trusted. The
controller takes any one bucket that carries it. So the review that approves
`adoptExisting` also approves what may carry the tag, and a bucket left behind
by Orphan stays claimable by that name until someone removes it.

</details>

## Further reading

- Kubernetes, [finalizers][k8s-fin].
- Kubernetes community, [API conventions][api-conv], for conditions and
  `observedGeneration`.
- The Kubebuilder book, [book.kubebuilder.io][kb-book], as cited in 11.14.
- controller-runtime, [releases][cr-rel]. The v0.25.3 tag is the version this
  chapter reads.
- Kubebuilder, [v4.16.0][kb-v416].
- client-go, [workqueue rate limiters][drl], and controller-runtime's
  [default limiter choice][crl].
- ACK: [deletion policy][ack-del] and [drift recovery][ack-drift].
- Config Connector: [managing and deleting resources][cc-del].
- Azure Service Operator: [annotations][aso-ann] and [adoption][aso-adopt].
- Crossplane: [managed resources][xp-mr].
- [RFC 6585][rfc6585], additional HTTP status codes.
- [RFC 9110][rfc9110], HTTP semantics, section 10.2.3 for `Retry-After`.
- The [Idempotency-Key header draft][idem-draft]. It is an Internet-Draft, not
  an RFC.
- AWS, [EC2 API idempotency][ec2-idem] and [eventual
  consistency][ec2-eventual].

[c02]: 02-operator-development.md
[c12]: 12-pki-and-workload-identity.md
[c13]: 13-crd-validation-versions-and-storage-migration.md
[c14]: 14-controller-engineering-and-testing.md
[c15]: 15-platform-api-compositions-and-kro.md
[d08]: ../08-day-2-operations/05-operators-and-crds.md
[s01]: ../05-security/01-authn-authz-rbac.md
[k8s-fin]: https://kubernetes.io/docs/concepts/overview/working-with-objects/finalizers/
[k8s-netpol]: https://kubernetes.io/docs/concepts/services-networking/network-policies/
[api-conv]: https://github.com/kubernetes/community/blob/master/contributors/devel/sig-architecture/api-conventions.md
[k8s-store]: https://github.com/kubernetes/kubernetes/blob/v1.37.2/staging/src/k8s.io/apiserver/pkg/registry/generic/registry/store.go
[ec2-eventual]: https://docs.aws.amazon.com/ec2/latest/devguide/eventual-consistency.html
[ec2-idem]: https://docs.aws.amazon.com/ec2/latest/devguide/ec2-api-idempotency.html
[rfc6585]: https://www.rfc-editor.org/rfc/rfc6585.html
[rfc9110]: https://www.rfc-editor.org/rfc/rfc9110.html
[idem-draft]: https://datatracker.ietf.org/doc/draft-ietf-httpapi-idempotency-key-header/
[rec]: https://github.com/kubernetes-sigs/controller-runtime/blob/v0.25.3/pkg/recorder/recorder.go
[cr-loop]: https://github.com/kubernetes-sigs/controller-runtime/blob/v0.25.3/pkg/internal/controller/controller.go
[cr-rel]: https://github.com/kubernetes-sigs/controller-runtime/releases
[drl]: https://github.com/kubernetes/client-go/blob/v0.37.2/util/workqueue/default_rate_limiters.go
[crl]: https://github.com/kubernetes-sigs/controller-runtime/blob/v0.25.3/pkg/controller/controller.go#L271-L277
[kb-v416]: https://github.com/kubernetes-sigs/kubebuilder/releases/tag/v4.16.0
[kb-book]: https://book.kubebuilder.io/
[envtest-index]: https://raw.githubusercontent.com/kubernetes-sigs/controller-tools/master/envtest-releases.yaml
[run]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/50863958965
[run3]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/50846935701
[run1]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/50843606330
[run2]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/50845456543
[ack-del]: https://aws-controllers-k8s.github.io/community/docs/user-docs/deletion-policy/
[ack-drift]: https://aws-controllers-k8s.github.io/community/docs/user-docs/drift-recovery/
[ack-adopted]: https://aws-controllers-k8s.github.io/community/docs/user-docs/adopted-resource/
[ack-features]: https://github.com/aws-controllers-k8s/community/blob/main/docs/content/docs/user-docs/features.md
[ack-arn]: https://aws-controllers-k8s.github.io/community/docs/contributor-docs/code-generator-config/
[cc-del]: https://docs.cloud.google.com/config-connector/docs/how-to/managing-deleting-resources
[cc-id]: https://docs.cloud.google.com/config-connector/docs/how-to/managing-resources-with-resource-ids
[cc-rec]: https://docs.cloud.google.com/config-connector/docs/concepts/reconciliation
[aso-ann]: https://azure.github.io/azure-service-operator/guide/annotations
[aso-adopt]: https://azure.github.io/azure-service-operator/guide/adoption
[aso-faq]: https://azure.github.io/azure-service-operator/guide/frequently-asked-questions
[xp-mr]: https://docs.crossplane.io/latest/managed-resources/managed-resources/
[xp-v120]: https://docs.crossplane.io/v1.20/concepts/managed-resources/
[xp-rt]: https://github.com/crossplane/crossplane-runtime/blob/main/pkg/reconciler/managed/reconciler.go
[s02]: ../05-security/02-pod-security.md
[c14-fin]: 14-controller-engineering-and-testing.md#owner-references-and-finalizers
[c13-sc]: 13-crd-validation-versions-and-storage-migration.md#spec-status-and-conditions
[c14-cond]: 14-controller-engineering-and-testing.md#status-observedgeneration-and-conditions
[p01-base]: ../01-core-workloads/01-pods.md#baseline
[p01]: ../01-core-workloads/01-pods.md
[c14-leader]: 14-controller-engineering-and-testing.md#leader-election-with-leases
[c14-rw]: 14-controller-engineering-and-testing.md#read-your-writes-in-controller-runtime
[c14-envtest]: 14-controller-engineering-and-testing.md#envtest-a-real-api-server-no-kubelet
[c14-metrics]: 14-controller-engineering-and-testing.md#the-metrics-to-watch
[st12]: #step-12-the-same-kill-with-the-key
[st11]: #step-11-deliberate-killed-after-the-create-no-key
[st9]: #step-9-a-cloudbucket-reaches-ready
[st14]: #step-14-a-bucket-deleted-outside-the-cluster
[st16]: #step-16-deliberate-deleted-while-the-api-is-down
