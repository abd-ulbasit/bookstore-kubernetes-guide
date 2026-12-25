# A node repair controller

> A node reports a fatal fault. Something has to decide whether to take it out
> of service, whether the fleet can spare it, and when it may come back. This
> chapter builds that decision as a controller and breaks each of its rules on
> purpose.

**Estimated time:** ~40 min read, ~20 min hands-on (the lab is scripted)

**Tier:** A (kind). The lab creates its own cluster and removes it. Run it only
on machines you own.

**Prerequisites:**

- [Chapter 12.12][c1212]: GPU health signals and node-problem-detector
- [Chapter 12.20][c1220]: the acceptance Job for a GPU node
- [Chapter 11.14][c1114] (testing a controller) and
  [chapter 11.17](17-controllers-for-external-systems.md) (calls to a system
  outside the cluster, and idempotency keys)
- [Chapter 06.05][c0605] (disruption budgets) and
  [chapter 19.04][c1904] (draining a node)
- [Chapter 05.07][c0507]: ValidatingAdmissionPolicy
- a local Docker engine, `curl`, `jq`, `patch` and a C compiler

**You'll know after this:**

- decide from a node condition when a node leaves service, and why not at once
- limit how many nodes are out, counting the ones you did not take out
- stop when so many nodes turn bad that the detector is the likelier fault
- end a drain that cannot finish, without forcing it
- return a node only after it passes a test, and leave other people's cordons
- narrow `patch nodes` to one taint and one annotation

<!-- tags: node-health, remediation, controller-runtime, cordon, drain, eviction, admission-policy, circuit-breaker, gpu, kwok, reliability -->

## Why this exists

[Chapter 12.12][c1212] ends with a node that says it is broken: the
node-problem-detector sets a condition on the Node, `GPUFatalXid`, when the
kernel log shows a fault it treats as permanent. A condition does nothing by
itself. Pods keep running, and the scheduler keeps placing new ones. The
remediation step in that lab is a script that someone calls, and so is the
acceptance step of [chapter 12.20][c1220]. Neither watches, keeps state or
knows how many other nodes are already out.

The mechanics of taking a node out are short: taint it, evict its Pods, repair
it, test it, give it back. The hard part is the decision around them, and each
mistake in it costs capacity:

- A signal that flickers for a few seconds drains a healthy node.
- A detector with a bug marks half the fleet, and the automation obeys it.
- Two controllers, or a controller and a person, each take "only one" node.
- A drain that a disruption budget blocks sits for ever, or gets forced.
- A node comes back untested and fails the next job placed on it.
- The automation removes a cordon that a person set for a reason of their own.

This chapter owns that decision: when to take a node out, how many at once, and
when it may return. It does not diagnose hardware. The repair is an interface
with a fake service behind it, no GPU is involved anywhere, and the lab's
"detector" is the script writing the condition.

## Mental model

One object per incident. When the condition has been `True` for a **hold time**,
the controller creates a cluster-scoped `NodeRepair` for the node. Everything
it knows is in that object and on the Node, so a restarted controller reads
both and carries on.

| Phase | Means | Leaves it when |
|---|---|---|
| Suspected | The signal held; the node is untouched | It is admitted |
| Cordoned | Our taint is on; Pods are being evicted | No Pod is left |
| Drained | The repair is being asked for | The service says done |
| Repaired | The acceptance Job is running | The Job passes |
| Tested | The Job passed | The condition is not True |
| Returned | The taint is off | Never: it is the history |
| NeedsPerson | Stopped, with a reason | A person deletes it |

"Cordoned" in this chapter means **tainted by us**. The controller puts its own
`NoSchedule` taint and annotation on the node and never writes
`spec.unschedulable`. That field is one boolean with no owner: whoever writes
`false` removes whoever wrote `true`. A taint has a key, so two parties can
hold the same node and release it separately. `NoSchedule` keeps new Pods away
and evicts nothing ([taints and tolerations][ktaint]); the drain does the
evicting.

Six rules turn a condition into a safe action.

1. **Hold.** Act on a condition that has stayed `True`, not on its first
   appearance.
2. **Limit.** At most N, or P percent, of a pool may be out at once. Count the
   nodes that **are** out, whoever took them out, from the API server.
3. **Breaker.** If a large share of a pool turns bad inside a window, do
   nothing and page: a common cause, the detector first, is likelier than that
   many hardware faults at once.
4. **Deadline, never force.** Evict through the eviction API. When the deadline
   passes, stop and hand over.
5. **Test before return.** A failed test goes to a person, not round the loop.
6. **Touch only your own marks.** A person's cordon is still there afterwards.

One rule about the program holds the others up: it may be killed after any
write. The next one must request the repair once, keep the limit and return no
node untested.

## Threats and controls

| Threat | Control this chapter teaches | Deeper |
|---|---|---|
| A stolen token edits any Node field | An admission policy | [05.07][c0507] |
| A forged condition starts a drain | Limit (breaker for honest bursts) | [12.12][c1212] |
| The automation empties the fleet | Limit, breaker, hold | [06.05][c0605] |
| Automation undoes a person's cordon | Own taint key only | [19.04][c1904] |
| A faulty node returns to service | Acceptance Job first | [12.20][c1220] |

Who can write a node condition can cause a drain. A kubelet may modify only its
own Node when the API server runs the [NodeRestriction][knr] admission plugin,
and it may not update or remove taints there, so one stolen kubelet credential
can report a fault on one node. A detector is different. The built-in
`system:node-problem-detector` ClusterRole grants `patch` on `nodes/status`
with no restriction to one node ([bootstrap policy][knpd]), and NodeRestriction
applies to kubelets, not to that ServiceAccount. A stolen detector token can
mark every node. It also writes the transition time, so it can date the condition
further back than the window: the hold passes at once and the breaker counts
nothing. The limit is then the only bound, and it sets a rate, not a total.

## Diagrams

The path of one incident, with the ways it stops.

```text
  node condition GPUFatalXid = True
              |  held for the hold time
              v
         Suspected ----- breaker open ------------------+
              |   ^                                     |
              |   +--- wait: limit, or a person's cordon|
              v  taint + annotation                     |
          Cordoned ------ drain deadline ---------------+
              |  no Pod left                            |
              v                                         v
           Drained ------ repair failed or late ---> NeedsPerson
              |  repair service says done               ^
              v                                         |
          Repaired ------ test failed or late ----------+
              |  acceptance Job passed                  |
              v                                         |
            Tested ------ condition stays True ---------+
              |  taint off
              v
          Returned
```

Who reads and writes what.

```mermaid
flowchart LR
  D[detector] -->|status condition| N[(Node)]
  C[node-repair] -->|read| N
  C -->|own taint, annotation| P{{admission policy}}
  P --> N
  C --> R[(NodeRepair)]
  C -->|eviction| W[Pods]
  C -->|PUT /repairs/UID| S[repair service]
  C -->|create| J[acceptance Job]
```

## Hands-on: one controller, and each rule broken once

**Run it with its script.** The blocks below show what
[labs/11-19.sh](../examples/security-lab/labs/11-19.sh) runs, so do not paste
them as they stand.

The controller is a Go module in [`examples/node-repair/`][src]. The lab is one
script, [`11-19.sh`][script]. From the repository root:

```bash
bash full-guide/examples/security-lab/labs/11-19.sh
```

It downloads Go, kind, kubectl, promtool and the KWOK manifests at pinned
releases and checks each against a pinned SHA-256 (envtest against the SHA-512
in its index), for linux-amd64 or darwin-arm64. It builds three images, creates
the kind cluster `p11-19-repair` with its own kubeconfig file, and removes the
cluster and images when it exits. It refuses a remote Docker engine. The darwin
path was not recorded: it needs a Docker engine that shares the temporary
directory, which Colima by default does not. The lab
cluster runs etcd with `unsafe-no-fsync`; never set that where the data
matters.

Command blocks are what the script runs. `tally`, `stats`, `taints` and `tidy`
are shell functions defined in it; `taints` prints the lines that start with
`{"node":`. The condition is written with `kubectl patch node NODE
--subresource=status`, in the function `signal`. `src` is the script's copy of
the module. Output blocks come
from the [recorded transcript][transcript] of one [run][run] on a
GitHub-hosted runner. A line `# ...` marks lines left out. Steps that break
something are marked deliberate.

### Lab header

- **Kubernetes 1.37.0** on kind v0.33.0, one control plane and three workers,
  with kubectl v1.37.2.
- **Go 1.26.12**, controller-runtime v0.25.3, `k8s.io` modules v0.37.2.
- **KWOK v0.8.0** for twenty fake nodes, **promtool 3.16.0**, envtest 1.37.0.
- Runner: Ubuntu 26.04.1, 4 vCPU, about 16 GiB of memory, Docker 29.4.2.

The transcript's generated header says "0 nodes" and leaves the Kubernetes
version empty, because it was written before the script made its cluster. Step
7 shows the four nodes.

**What did not work the first time.** In earlier partial runs, the twenty fake
nodes were once not `Ready` within 120 s, and the script's `stats` function
once failed because the fake service had no repairs to list. Neither happens in
the recorded run.

## Part A: the code and its tests, with no cluster

### Step 1: tools

<!-- gate: output -->
```text
kind: sha256 aee6151561422756... matches the pin
kubectl: sha256 c04487523e7aa7d1... matches the pin
prometheus-3.16.0.linux-amd64.tar.gz: sha256 68727009472a2c02... matches the pin
go.tgz: sha256 625e6b3f71708766... matches the pin
go1.26.12 unpacked
```

### Step 2: the controller and its tests

The API type is small. `spec` names the node and its pool; `status` holds the
phase, a reason, a message and the time the phase began. The CRD is its
schema, with a CEL rule that makes `spec` immutable:

```yaml
apiVersion: apiextensions.k8s.io/v1
kind: CustomResourceDefinition
metadata:
  name: noderepairs.repair.bookstore.example
spec:
  group: repair.bookstore.example
  scope: Cluster
  names: {kind: NodeRepair, listKind: NodeRepairList, plural: noderepairs, singular: noderepair, shortNames: [nr]}
  versions:
    - name: v1alpha1
      served: true
      storage: true
      subresources: {status: {}}
      additionalPrinterColumns:
        - {name: Node, type: string, jsonPath: .spec.nodeName}
        - {name: Phase, type: string, jsonPath: .status.phase}
        - {name: Reason, type: string, jsonPath: .status.reason}
        - {name: Age, type: date, jsonPath: .metadata.creationTimestamp}
      schema:
        openAPIV3Schema:
          type: object
          required: [spec]
          properties:
            spec:
              type: object
              required: [nodeName, pool]
              x-kubernetes-validations:
                - {rule: "self == oldSelf", message: "spec is immutable"}
              properties:
                nodeName: {type: string, minLength: 1, maxLength: 253}
                pool: {type: string, minLength: 1, maxLength: 63}
            status:
              type: object
              properties:
                phase: {type: string, enum: [Suspected, Cordoned, Drained, Repaired, Tested, Returned, NeedsPerson]}
                reason: {type: string}
                message: {type: string}
                phaseSince: {type: string, format: date-time}
```

`Reconcile` is called with a node's name. A node has at most one repair that is
not `Returned`, so a repair in `NeedsPerson` blocks a new one until a person
deletes it.

```go
// Reconcile is called with a node's name. A node has at most one repair that is
// not Returned; NeedsPerson therefore blocks a new one until a person deletes it.
func (r *Reconciler) Reconcile(ctx context.Context, req ctrl.Request) (ctrl.Result, error) {
	var node corev1.Node
	if err := r.Live.Get(ctx, client.ObjectKey{Name: req.Name}, &node); err != nil {
		return ctrl.Result{}, client.IgnoreNotFound(err)
	}
	pool := node.Labels[PoolLabel]
	if pool == "" {
		return ctrl.Result{}, nil
	}
	var all v1.NodeRepairList
	if err := r.Live.List(ctx, &all); err != nil {
		return ctrl.Result{}, err
	}
	for i := range all.Items {
		rep := &all.Items[i]
		if rep.Spec.NodeName == node.Name && rep.Status.Phase != v1.Returned {
			return r.step(ctx, &node, rep)
		}
	}
	return r.detect(ctx, &node, pool)
}
```

`detect` measures the hold from the condition's `lastTransitionTime`. A signal
that flaps keeps resetting it, and a restart of the controller does not. The
object's name is made from the node and that time, so a second create of the
same incident fails.

```go
// detect opens a repair once the condition has been True for the hold time. The
// hold is measured from lastTransitionTime, which a flapping signal keeps
// resetting, and which survives a restart of this controller.
func (r *Reconciler) detect(ctx context.Context, node *corev1.Node, pool string) (ctrl.Result, error) {
	c := condition(node, r.Cfg.Condition)
	if c == nil || c.Status != corev1.ConditionTrue || c.LastTransitionTime.IsZero() {
		return ctrl.Result{}, nil
	}
	if left := r.Cfg.Hold - r.Now().Sub(c.LastTransitionTime.Time); left > 0 {
		return ctrl.Result{RequeueAfter: left}, nil
	}
	// The name is made from the incident, so a second create of it fails.
	rep := &v1.NodeRepair{
		ObjectMeta: metav1.ObjectMeta{Name: fmt.Sprintf("%s-%d", node.Name, c.LastTransitionTime.Unix())},
		Spec:       v1.Spec{NodeName: node.Name, Pool: pool},
	}
	if err := r.Create(ctx, rep); err != nil && !apierrors.IsAlreadyExists(err) {
		return ctrl.Result{}, err
	}
	return ctrl.Result{RequeueAfter: r.Cfg.Poll}, nil
}
```

`takeOut` is the one decision that costs capacity. It patches the node first
and writes the phase second. If the process dies between the two, the taint
says the node was already admitted.

```go
// takeOut is the one decision that costs capacity. The node is patched first and
// the phase written second: if we die between the two, the taint itself says
// this node was already admitted.
func (r *Reconciler) takeOut(ctx context.Context, node *corev1.Node, rep *v1.NodeRepair) (ctrl.Result, error) {
	if tainted(node) {
		return r.move(ctx, rep, v1.Cordoned, "", "")
	}
	// spec.unschedulable is one boolean with no owner. This controller never
	// writes it, and leaves a node that someone else cordoned alone.
	if node.Spec.Unschedulable {
		return r.wait(ctx, rep, "Cordoned", "someone else cordoned the node")
	}
	var nodes corev1.NodeList
	if err := r.Live.List(ctx, &nodes, client.MatchingLabels{PoolLabel: rep.Spec.Pool}); err != nil {
		return ctrl.Result{}, err
	}
	if bad, open := r.breaker(nodes.Items); open {
		return r.move(ctx, rep, v1.NeedsPerson, "BreakerOpen",
			fmt.Sprintf("%d of %d nodes turned bad within %s; check the detector", bad, len(nodes.Items), r.Cfg.Window))
	}
	max, err := r.maxOut(len(nodes.Items))
	if err != nil {
		return ctrl.Result{}, err
	}
	others, err := r.othersOut(ctx, rep, nodes.Items)
	if err != nil {
		return ctrl.Result{}, err
	}
	if others+1 > max {
		return r.wait(ctx, rep, "Limit", fmt.Sprintf("%d other nodes of pool %s are out; the limit is %d", others, rep.Spec.Pool, max))
	}
	if err := r.patchNode(ctx, node, func(n *corev1.Node) {
		n.Spec.Taints = append(n.Spec.Taints, corev1.Taint{Key: TaintKey, Value: "true", Effect: corev1.TaintEffectNoSchedule})
		if n.Annotations == nil {
			n.Annotations = map[string]string{}
		}
		n.Annotations[Annotation] = rep.Name
	}); err != nil {
		return ctrl.Result{}, err
	}
	return r.move(ctx, rep, v1.Cordoned, "", "")
}
```

The limit and the breaker are two small functions. A percentage rounds
**down**: 25% of 3 nodes is none. A safety limit should not round itself up. A
node counts as out if it is cordoned, carries our taint or is not `Ready`.

```go
package repair

import (
	corev1 "k8s.io/api/core/v1"
	"k8s.io/apimachinery/pkg/util/intstr"
)

// maxOut turns "2" or "25%" into a number of nodes. A percentage is rounded
// down, so 25% of 3 nodes is none: a safety limit should not round itself up.
func (r *Reconciler) maxOut(poolSize int) (int, error) {
	return intstr.GetScaledValueFromIntOrPercent(&r.Cfg.MaxOut, poolSize, false)
}

// out reports whether a node is out of service, whoever took it out: cordoned
// by a person, held by us, or not Ready.
func out(n *corev1.Node) bool {
	if n.Spec.Unschedulable || tainted(n) {
		return true
	}
	c := condition(n, corev1.NodeReady)
	return c == nil || c.Status != corev1.ConditionTrue
}

// breaker reports how many nodes of the pool turned bad inside the window. When
// that is a large share, the detector is a likelier fault than the hardware, and
// draining would spread its mistake. One node alone never trips it.
func (r *Reconciler) breaker(pool []corev1.Node) (bad int, open bool) {
	for i := range pool {
		c := condition(&pool[i], r.Cfg.Condition)
		if c != nil && c.Status == corev1.ConditionTrue && r.Now().Sub(c.LastTransitionTime.Time) <= r.Cfg.Window {
			bad++
		}
	}
	return bad, r.Cfg.BreakerPercent > 0 && bad > 1 && bad*100 > r.Cfg.BreakerPercent*len(pool)
}
```

The count reads the pool's Nodes, listed from the API server:

```go
// othersOut counts the pool's other nodes that ARE out, from the Nodes
// themselves, read from the API server.
func (r *Reconciler) othersOut(_ context.Context, rep *v1.NodeRepair, pool []corev1.Node) (int, error) {
	n := 0
	for i := range pool {
		if pool[i].Name != rep.Spec.NodeName && out(&pool[i]) {
			n++
		}
	}
	return n, nil
}
```

`patchNode` sends a merge patch that carries the `resourceVersion`.
`spec.taints` is an [atomic list][kapi], so a patch replaces all of it. Without
the version check, it could drop a taint that someone added a moment earlier.

```go
// patchNode sends a merge patch that carries the resourceVersion. spec.taints is
// an atomic list, so a patch replaces all of it: without the version check it
// could drop a taint that someone added a moment ago.
func (r *Reconciler) patchNode(ctx context.Context, node *corev1.Node, edit func(*corev1.Node)) error {
	before := node.DeepCopy()
	edit(node)
	return r.Patch(ctx, node, client.MergeFromWithOptions(before, client.MergeFromWithOptimisticLock{}),
		client.FieldOwner("node-repair"))
}
```

The drain asks for an eviction of each Pod that should leave, through the
[eviction API][kevict]. A 429 means a PodDisruptionBudget refuses for now, and
the next pass asks again. Nothing is ever deleted. DaemonSet and mirror Pods
stay, as with `kubectl drain --ignore-daemonsets`. Finished Pods stay too,
because nothing in them runs; `kubectl drain` would remove those. A Pod with no
controller would be gone for good, so it is not evicted either; it holds the
drain open until a person deals with it. `kubectl drain` likewise refuses such
Pods without [`--force`][kdrain]. One guard of `kubectl drain` is missing here:
it refuses a Pod with an `emptyDir` volume unless you pass
`--delete-emptydir-data`. This controller evicts such a Pod, and what was in the
volume is gone.

```go
// drain asks for evictions until the node is empty or the deadline passes. It
// never deletes a Pod: an eviction that a PodDisruptionBudget refuses stays
// refused, and after the deadline the decision belongs to a person.
func (r *Reconciler) drain(ctx context.Context, node *corev1.Node, rep *v1.NodeRepair) (ctrl.Result, error) {
	var pods corev1.PodList
	if err := r.Live.List(ctx, &pods, client.MatchingFields{"spec.nodeName": node.Name}); err != nil {
		return ctrl.Result{}, err
	}
	var left []corev1.Pod
	for _, p := range pods.Items {
		if !stays(&p) {
			left = append(left, p)
		}
	}
	if len(left) == 0 {
		return r.move(ctx, rep, v1.Drained, "", "")
	}
	if r.late(rep, r.Cfg.DrainTimeout) {
		var names []string
		for _, p := range left {
			names = append(names, p.Namespace+"/"+p.Name)
		}
		sort.Strings(names)
		return r.move(ctx, rep, v1.NeedsPerson, "DrainTimeout", "still on the node: "+strings.Join(names, ", "))
	}
	// One Pod's error must not keep the Pods after it from being asked.
	var errs []error
	for i := range left {
		p := &left[i]
		// A Pod with no controller would be gone for good, so it is not ours to
		// evict. It holds the drain open until a person deals with it.
		if p.DeletionTimestamp != nil || metav1.GetControllerOf(p) == nil {
			continue
		}
		err := r.SubResource("eviction").Create(ctx, p, &policyv1.Eviction{})
		// 429 is the budget saying not now; the next pass asks again.
		if err != nil && !apierrors.IsTooManyRequests(err) && !apierrors.IsNotFound(err) {
			errs = append(errs, err)
		}
	}
	return ctrl.Result{RequeueAfter: r.Cfg.Poll}, errors.Join(errs...)
}
```

The repair is one method behind an interface. It must be idempotent in its key,
and the key is the `NodeRepair`'s UID. Asking again, after a restart or on
every poll, reads the same repair and starts no second one.

```go
// Service is whatever repairs a node: a vendor's API, a reboot operator, a
// ticket queue. Repair must be idempotent in key: it starts the repair on the
// first call with a key and reports on that one repair afterwards.
type Service interface {
	Repair(ctx context.Context, key, node string) (State, error)
}
```

```go
// requestRepair asks with the NodeRepair's UID as the key. Asking again, after a
// restart or on every poll, reads the same repair and starts no second one.
func (r *Reconciler) requestRepair(ctx context.Context, node *corev1.Node, rep *v1.NodeRepair) (ctrl.Result, error) {
	if r.late(rep, r.Cfg.RepairTimeout) {
		return r.move(ctx, rep, v1.NeedsPerson, "RepairTimeout", "the repair did not finish")
	}
	state, err := r.Service.Repair(ctx, string(rep.UID), node.Name)
	switch {
	case err != nil:
		return ctrl.Result{}, err
	case state == Done:
		return r.move(ctx, rep, v1.Repaired, "", "")
	case state == Failed:
		return r.move(ctx, rep, v1.NeedsPerson, "RepairFailed", "the repair service gave up")
	}
	return ctrl.Result{RequeueAfter: r.Cfg.Poll}, nil
}
```

Then the acceptance Job, run on that node and once. The template is a
ConfigMap; the controller sets the node selector, the tolerations and the
owner.

```go
// test runs the acceptance Job on the node, once. A failure is not retried: a
// node that fails its test goes to a person, not round the loop.
func (r *Reconciler) test(ctx context.Context, node *corev1.Node, rep *v1.NodeRepair) (ctrl.Result, error) {
	name := fmt.Sprintf("accept-%.13s", rep.UID)
	var job batchv1.Job
	err := r.Live.Get(ctx, client.ObjectKey{Namespace: r.Cfg.Namespace, Name: name}, &job)
	if apierrors.IsNotFound(err) {
		if r.late(rep, r.Cfg.TestTimeout) {
			return r.move(ctx, rep, v1.NeedsPerson, "TestTimeout", "no acceptance Job could be made")
		}
		return ctrl.Result{RequeueAfter: r.Cfg.Poll}, r.createJob(ctx, node, rep, name)
	}
	if err != nil {
		return ctrl.Result{}, err
	}
	for _, c := range job.Status.Conditions {
		if c.Status != corev1.ConditionTrue {
			continue
		}
		switch c.Type {
		case batchv1.JobComplete:
			return r.move(ctx, rep, v1.Tested, "", "")
		case batchv1.JobFailed:
			return r.move(ctx, rep, v1.NeedsPerson, "TestFailed", "Job "+name+" failed")
		}
	}
	if r.late(rep, r.Cfg.TestTimeout) {
		return r.move(ctx, rep, v1.NeedsPerson, "TestTimeout", "Job "+name+" did not finish")
	}
	return ctrl.Result{RequeueAfter: r.Cfg.Poll}, nil
}
```

`giveBack` is reached only from `Tested`. It waits while the condition is still
`True`, removes only the taint with our key, and hands over with
`SignalStillBad` if the two keep disagreeing. If someone removes our taint in
an earlier phase, `step` stops the repair with `TaintRemoved`.

```go
// giveBack is reached only after the acceptance Job passed.
func (r *Reconciler) giveBack(ctx context.Context, node *corev1.Node, rep *v1.NodeRepair) (ctrl.Result, error) {
	if tainted(node) {
		if c := condition(node, r.Cfg.Condition); c != nil && c.Status == corev1.ConditionTrue {
			if r.late(rep, r.Cfg.TestTimeout) {
				return r.move(ctx, rep, v1.NeedsPerson, "SignalStillBad", "the test passed but the condition stayed True")
			}
			return r.wait(ctx, rep, "Signal", "the test passed; the condition is still True")
		}
		if err := r.patchNode(ctx, node, func(n *corev1.Node) {
			var keep []corev1.Taint
			for _, t := range n.Spec.Taints {
				if t.Key != TaintKey {
					keep = append(keep, t)
				}
			}
			n.Spec.Taints = keep
			delete(n.Annotations, Annotation)
		}); err != nil {
			return ctrl.Result{}, err
		}
	}
	return r.move(ctx, rep, v1.Returned, "", "")
}
```

Now the tests. They run with the race detector:

```bash
(cd src && find . -name '*.go' ! -name '*_test.go' | xargs wc -l | tail -n 1; find . -name '*_test.go' | xargs wc -l | tail -n 1)
```

<!-- gate: output -->
```text
  900 total
  996 total
```

```bash
(cd src && go vet ./... && CGO_ENABLED=1 go test -race -count=1 -v ./internal/... 2>&1 | grep -E '^(--- |    --- FAIL|ok|FAIL)|takes [0-9]+ writes|where the walks' | tidy)
```

<!-- gate: output -->
```text
--- PASS: TestAKeyStartsOneRepair (Ns)
ok      bookstore.example/node-repair/internal/fakerepair
--- PASS: TestHoldTime (Ns)
--- PASS: TestDecisions (Ns)
--- PASS: TestDrainNeverForces (Ns)
--- PASS: TestFailedTestGoesToAPerson (Ns)
--- PASS: TestPersonsCordonSurvives (Ns)
--- PASS: TestStaleCache (Ns)
--- PASS: TestSomeoneElsesTaintSurvives (Ns)
--- PASS: TestStops (Ns)
--- PASS: TestOneNodeNeverTripsTheBreaker (Ns)
--- PASS: TestBarePodHoldsTheDrain (Ns)
--- PASS: TestPodsThatStay (Ns)
--- PASS: TestOneFailedEvictionDoesNotStopTheRest (Ns)
--- PASS: TestASecondIncidentIsTestedAgain (Ns)
--- PASS: TestPatchDoesNotDropANewTaint (Ns)
--- PASS: TestWindowMustOutlastTheHold (Ns)
--- SKIP: TestAgainstAnAPIServer (Ns)
    invariants_test.go:82: the incident takes 11 writes
--- PASS: TestKilledAfterEveryWrite (Ns)
    invariants_test.go:142: where the walks stopped, NodeRepairs by phase/reason: map[/:39 Cordoned/:5 Drained/:2 NeedsPerson/BreakerOpen:167 NeedsPerson/DrainTimeout:12 NeedsPerson/TestFailed:15 Repaired/:16 Returned/:89 Suspected/Cordoned:231 Suspected/Limit:130 Tested/:4 Tested/Signal:26 repairs started:166]
--- PASS: TestRandomWalk (Ns)
ok      bookstore.example/node-repair/internal/repair
```

`TestAgainstAnAPIServer` is skipped here and runs in step 4. Two tests carry
the rule about being killed. `TestKilledAfterEveryWrite` runs one incident to
the end once for each of its 11 writes: it kills the controller right after
that write, starts a new one with nothing in memory, and requires one repair
request and a returned node. `TestRandomWalk` runs 150 seeded walks of 250
events each: signals on and off, cordons by a person, jobs passing and failing,
time passing, kills. After every write it checks that no node was tainted past
the limit, none was released without a passed test, and no incident got two
repairs. The long line counts the `NodeRepair` objects by phase and reason when
the 150 walks stopped; `/` is one just created, with no phase yet. It shows
that the walks reach the states that matter. The other tests each hold one
decision: a deadline, a Pod that stays, a taint added between the read and the
patch. These tests use controller-runtime's fake client, which has no cache of
its own and no real admission.

### Step 3 (deliberate): count the limit from our own objects

**Predict:** a person has cordoned one node, the limit is 1 and another node
turns bad. What does a controller that counts only its own repairs do?

The obvious way to count "how many are out" is to count your own repairs. The
build tag `owncount` swaps in that version:

```go
func (r *Reconciler) othersOut(ctx context.Context, rep *v1.NodeRepair, _ []corev1.Node) (int, error) {
	var all v1.NodeRepairList
	if err := r.List(ctx, &all); err != nil {
		return 0, err
	}
	n := 0
	for _, o := range all.Items {
		switch o.Status.Phase {
		case "", v1.Suspected, v1.Returned:
		default:
			if o.Spec.Pool == rep.Spec.Pool && o.Name != rep.Name {
				n++
			}
		}
	}
	return n, nil
}
```

It has two faults. It cannot see a node that a person cordoned. And it reads
the manager's cache, which can be behind a write the controller made a moment
ago.

```bash
(cd src && go test -tags owncount -count=1 -run 'TestDecisions|TestStaleCache|TestRandomWalk' ./internal/repair/ 2>&1 | grep -vE '^=== ' | tidy)
```

<!-- gate: output -->
```text
--- FAIL: TestDecisions (Ns)
    --- FAIL: TestDecisions/a_person's_cordon_counts (Ns)
        invariants_test.go:59: write 2: took n0 out, making 2 out, limit 1
        controller_test.go:77: n0: Repaired/, want Suspected/Limit
--- FAIL: TestStaleCache (Ns)
    invariants_test.go:59: write 5: took n1 out, making 2 out, limit 1
    controller_test.go:160: n1: Repaired/, want Suspected/Limit
--- FAIL: TestRandomWalk (Ns)
    invariants_test.go:59: write 7: took n4 out, making 3 out, limit 2
    invariants_test.go:135: seed 0
FAIL
FAIL    bookstore.example/node-repair/internal/repair   0.281s
FAIL
```

Three tests fail, and each names the invariant: a node was taken out that made
more out than the limit. `TestStaleCache` gives the controller a cache that
never shows it a `NodeRepair`, so it shows the second fault every time.

### Step 4: a real API server

[envtest][ket] runs a real `kube-apiserver` and etcd with no kubelet, as in
[11.14][c1114]. The CRD schema, the status subresource, the Pod field selector
and the Job are the real ones. The nodes hold no Pods, so nothing is evicted
here; eviction meets a real API server in Part B. The script checks the
download against a pinned hash first.

```bash
go install sigs.k8s.io/controller-runtime/tools/setup-envtest@$SETUP_ENVTEST_V 2>&1 | grep -v '^go: downloading'; setup-envtest version
```

<!-- gate: output -->
```text
setup-envtest version: v0.25.3
```

```bash
(cd src && go test -count=1 -v -run TestAgainstAnAPIServer ./internal/repair/ 2>&1 | grep -E '^(--- |ok|FAIL)|envtest_test' | tidy)
```

<!-- gate: output -->
```text
--- PASS: TestAgainstAnAPIServer (Ns)
ok      bookstore.example/node-repair/internal/repair
```

### Step 5: metrics and three alerts

The controller exports gauges computed at scrape time from the cache:
`noderepair_repairs` by pool, phase and reason, the pool's size, the nodes out,
the limit, and whether the breaker would refuse. A stale value here only delays
an alert. The endpoint listens on loopback inside the Pod, so reading it takes
the right to port-forward. The alert rules:

```yaml
groups:
  - name: node-repair
    rules:
      - alert: NodeRepairNeedsPerson
        expr: sum by (pool, reason) (noderepair_repairs{phase="NeedsPerson"}) > 0
        for: 5m
        labels: {severity: ticket}
        annotations: {summary: "{{ $value }} repairs in pool {{ $labels.pool }} are stopped: {{ $labels.reason }}"}
      - alert: NodeRepairBreakerOpen
        expr: max by (pool) (noderepair_breaker_open) == 1
        labels: {severity: page}
        annotations: {summary: "many nodes of pool {{ $labels.pool }} turned bad together; check the detector first"}
      - alert: NodeRepairPoolOverLimit
        expr: max by (pool) (noderepair_pool_nodes_out) > max by (pool) (noderepair_pool_nodes_out_limit)
        for: 15m
        labels: {severity: page}
        annotations: {summary: "pool {{ $labels.pool }} has more nodes out than the repair limit"}
```

A stopped repair is a ticket. An open breaker is a page. A pool that stays over
its limit for 15 minutes is a page too: the controller never takes it there,
so a person, a failing kubelet or a wrong count did. `promtool` checks the
rules and runs them against [synthetic series][alerttest],
including the times at which each must still be silent.

```bash
(cd src/deploy && promtool check rules alerts.rules.yml && promtool test rules alerts.test.yaml)
```

<!-- gate: output -->
```text
Checking alerts.rules.yml
  SUCCESS: 3 rules found

Processing test file: alerts.test.yaml
  SUCCESS
```

The lab does not run Prometheus against the controller. The alerts are tested
on made-up series only.

### Step 6: the rebuild checks

The exercise at the end of the chapter has its own acceptance tests. They fail
on the module as shipped, and pass with a sealed answer applied to a copy.

```bash
(cd src && bash rebuild/check.sh . 2>&1 | grep -vE '^=== ' | tidy; echo "exit=${PIPESTATUS[0]}")
```

<!-- gate: output -->
```text
--- FAIL: TestCancelWhileWaiting (Ns)
    cancel_test.go:39: n1: Suspected/Limit
--- FAIL: TestCancelLeavesAPersonsCordon (Ns)
    cancel_test.go:59: n0: Suspected/Cordoned
FAIL
FAIL    bookstore.example/node-repair/internal/repair   0.262s
FAIL
exit=1
```

```bash
(cd rebuilt && patch -p1 < ../cancel.patch && bash rebuild/check.sh . 2>&1 | tidy)
```

<!-- gate: output -->
```text
patching file internal/repair/controller.go
Hunk #1 succeeded at 106 (offset 10 lines).
ok      bookstore.example/node-repair/internal/repair
ok      bookstore.example/node-repair/internal/fakerepair
ok      bookstore.example/node-repair/internal/repair
rebuild: PASS
```

## Part B: a kind cluster with three workers

### Step 7: images and cluster

The images are static binaries `FROM scratch` that run as UID 65532, from one
[Dockerfile](../examples/node-repair/Dockerfile) with a builder pinned by
digest. The script writes this cluster config, shown with its variables filled
in and `./policies` standing for its work directory, which holds a copy of the
repository's `pod-security-admission.yaml`. That file makes `restricted` the
cluster-wide Pod Security default.

```yaml
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
name: p11-19-repair
nodes:
  - role: control-plane
    image: kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5
    extraMounts:
      - hostPath: ./policies/pod-security-admission.yaml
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
  - {role: worker, image: "kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5"}
  - {role: worker, image: "kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5"}
  - {role: worker, image: "kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5"}
```

The script labels the three workers `repair.bookstore.example/pool=gpu`. Only
labelled nodes are watched.

```bash
kubectl config current-context; kubectl get nodes -L repair.bookstore.example/pool
```

<!-- gate: output -->
```text
kind-p11-19-repair
NAME                          STATUS   ROLES           AGE   VERSION   POOL
p11-19-repair-control-plane   Ready    control-plane   33s   v1.37.0   
p11-19-repair-worker          Ready    <none>          18s   v1.37.0   gpu
p11-19-repair-worker2         Ready    <none>          18s   v1.37.0   gpu
p11-19-repair-worker3         Ready    <none>          18s   v1.37.0   gpu
```

### Step 8: install, with the least rights that work

The controller, the fake repair service and the Job template. The script
replaces `192.0.2.1`, a documentation address, with the address of the API
server endpoint, so that the egress rule admits that one address.

```yaml
# The controller, the stand-in repair service and the acceptance Job's template.
# 192.0.2.1, a documentation address, stands for the address of the cluster's
# API server endpoint. Replace it before you apply this file.
apiVersion: v1
kind: Namespace
metadata:
  name: p11-19-system
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/enforce-version: latest
---
apiVersion: v1
kind: ServiceAccount
metadata: {name: node-repair, namespace: p11-19-system}
automountServiceAccountToken: false
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata: {name: p11-19-node-repair}
rules:
  - {apiGroups: [""], resources: [nodes], verbs: [get, list, watch, patch]}
  - {apiGroups: [""], resources: [pods], verbs: [list]}
  - {apiGroups: [""], resources: [pods/eviction], verbs: [create]}
  - {apiGroups: [repair.bookstore.example], resources: [noderepairs], verbs: [get, list, watch, create]}
  - {apiGroups: [repair.bookstore.example], resources: [noderepairs/status], verbs: [update]}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata: {name: p11-19-node-repair}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: p11-19-node-repair}
subjects: [{kind: ServiceAccount, name: node-repair, namespace: p11-19-system}]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata: {name: node-repair, namespace: p11-19-system}
rules:
  - {apiGroups: [batch], resources: [jobs], verbs: [get, create]}
  - {apiGroups: [""], resources: [configmaps], resourceNames: [acceptance], verbs: [get]}
  - {apiGroups: [coordination.k8s.io], resources: [leases], verbs: [get, create, update]}
  - {apiGroups: [""], resources: [events], verbs: [create, patch]}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata: {name: node-repair, namespace: p11-19-system}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: Role, name: node-repair}
subjects: [{kind: ServiceAccount, name: node-repair, namespace: p11-19-system}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny, namespace: p11-19-system}
spec:
  podSelector: {}
  policyTypes: [Ingress, Egress]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: controller-egress, namespace: p11-19-system}
spec:
  podSelector: {matchLabels: {app: node-repair}}
  policyTypes: [Egress]
  egress:
    - to: [{ipBlock: {cidr: 192.0.2.1/32}}]
      ports: [{protocol: TCP, port: 6443}]
    - to:
        - namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: kube-system}}
          podSelector: {matchLabels: {k8s-app: kube-dns}}
      ports: [{protocol: UDP, port: 53}, {protocol: TCP, port: 53}]
    - to: [{podSelector: {matchLabels: {app: fakerepair}}}]
      ports: [{protocol: TCP, port: 8080}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: fakerepair-from-controller, namespace: p11-19-system}
spec:
  podSelector: {matchLabels: {app: fakerepair}}
  policyTypes: [Ingress]
  ingress:
    - from: [{podSelector: {matchLabels: {app: node-repair}}}]
      ports: [{protocol: TCP, port: 8080}]
---
apiVersion: v1
kind: Service
metadata: {name: fakerepair, namespace: p11-19-system}
spec:
  selector: {app: fakerepair}
  ports: [{port: 8080, targetPort: 8080}]
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: fakerepair, namespace: p11-19-system}
spec:
  replicas: 1
  selector: {matchLabels: {app: fakerepair}}
  template:
    metadata: {labels: {app: fakerepair}}
    spec:
      automountServiceAccountToken: false
      nodeSelector: {node-role.kubernetes.io/control-plane: ""}
      tolerations: [{key: node-role.kubernetes.io/control-plane, operator: Exists}]
      securityContext: {runAsNonRoot: true, runAsUser: 65532, runAsGroup: 65532, seccompProfile: {type: RuntimeDefault}}
      containers:
        - name: fakerepair
          image: p11-19/fakerepair:v1
          args: [--delay=20s]
          securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
          resources: {requests: {cpu: 10m, memory: 16Mi}, limits: {memory: 64Mi}}
          readinessProbe: {httpGet: {path: /healthz, port: 8080}, periodSeconds: 2}
---
# One replica, and Recreate: two controllers at once would both pass the limit.
apiVersion: apps/v1
kind: Deployment
metadata: {name: node-repair, namespace: p11-19-system}
spec:
  replicas: 1
  strategy: {type: Recreate}
  selector: {matchLabels: {app: node-repair}}
  template:
    metadata: {labels: {app: node-repair}}
    spec:
      serviceAccountName: node-repair
      automountServiceAccountToken: true
      nodeSelector: {node-role.kubernetes.io/control-plane: ""}
      tolerations: [{key: node-role.kubernetes.io/control-plane, operator: Exists}]
      securityContext: {runAsNonRoot: true, runAsUser: 65532, runAsGroup: 65532, seccompProfile: {type: RuntimeDefault}}
      containers:
        - name: node-repair
          image: p11-19/node-repair:v1
          args: []
          securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
          resources: {requests: {cpu: 50m, memory: 64Mi}, limits: {memory: 256Mi}}
          readinessProbe: {httpGet: {path: /readyz, port: 8081}, periodSeconds: 2}
---
# A stand-in for the gate of chapter 12.20: it "tests" the node by checking that
# the node is not on a list. A real Job runs the device check and the all-reduce.
apiVersion: v1
kind: ConfigMap
metadata: {name: acceptance, namespace: p11-19-system}
data:
  job.yaml: |
    apiVersion: batch/v1
    kind: Job
    spec:
      backoffLimit: 0
      activeDeadlineSeconds: 120
      template:
        spec:
          restartPolicy: Never
          automountServiceAccountToken: false
          securityContext: {runAsNonRoot: true, runAsUser: 65534, runAsGroup: 65534, seccompProfile: {type: RuntimeDefault}}
          containers:
            - name: accept
              # busybox 1.36, pinned by digest
              image: busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662
              command: ["sh", "-c", 'case " $FAIL_NODES " in *" $NODE "*) echo "gate: FAIL on $NODE"; exit 1;; esac; echo "gate: PASS on $NODE"']
              env:
                - {name: NODE, valueFrom: {fieldRef: {fieldPath: spec.nodeName}}}
                - {name: FAIL_NODES, value: ""}
              securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
              resources: {requests: {cpu: 10m, memory: 16Mi}, limits: {memory: 32Mi}}
```

The Deployment runs one replica with `Recreate`, and the program runs one
reconcile worker under leader election. The limit is a read followed by a
write, and two of them at once would both pass it. The lab starts the
controller with `--window=5m --drain-timeout=60s --test-timeout=90s --poll=3s`
and sets the hold and the limit for each step.

The workload to protect is three Pods, one on each worker, with a budget that
allows one to be away. The script writes it; `$APPS` is filled in here as
`p11-19-apps` and the image as its digest:

```yaml
apiVersion: v1
kind: Namespace
metadata: {name: p11-19-apps, labels: {pod-security.kubernetes.io/enforce: restricted, pod-security.kubernetes.io/enforce-version: latest}}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny, namespace: p11-19-apps}
spec: {podSelector: {}, policyTypes: [Ingress, Egress]}
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: train, namespace: p11-19-apps}
spec:
  replicas: 3
  selector: {matchLabels: {app: train}}
  template:
    metadata: {labels: {app: train}}
    spec:
      automountServiceAccountToken: false
      terminationGracePeriodSeconds: 2
      nodeSelector: {repair.bookstore.example/pool: gpu}
      affinity:
        podAntiAffinity:
          requiredDuringSchedulingIgnoredDuringExecution:
            - {topologyKey: kubernetes.io/hostname, labelSelector: {matchLabels: {app: train}}}
      securityContext: {runAsNonRoot: true, runAsUser: 65534, runAsGroup: 65534, seccompProfile: {type: RuntimeDefault}}
      containers:
        - name: train
          image: busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662 # busybox 1.36
          command: ["sleep", "infinity"]
          securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
          resources: {requests: {cpu: 10m, memory: 16Mi}, limits: {memory: 32Mi}}
---
apiVersion: policy/v1
kind: PodDisruptionBudget
metadata: {name: train, namespace: p11-19-apps}
spec: {minAvailable: 2, selector: {matchLabels: {app: train}}}
```

```bash
kubectl apply -f src/deploy/crd.yaml && kubectl wait --for=condition=Established crd/noderepairs.repair.bookstore.example --timeout=60s
kubectl apply -f controller.yaml
```

<!-- gate: output -->
```text
customresourcedefinition.apiextensions.k8s.io/noderepairs.repair.bookstore.example created
customresourcedefinition.apiextensions.k8s.io/noderepairs.repair.bookstore.example condition met
namespace/p11-19-system created
serviceaccount/node-repair created
clusterrole.rbac.authorization.k8s.io/p11-19-node-repair created
clusterrolebinding.rbac.authorization.k8s.io/p11-19-node-repair created
role.rbac.authorization.k8s.io/node-repair created
rolebinding.rbac.authorization.k8s.io/node-repair created
networkpolicy.networking.k8s.io/default-deny created
networkpolicy.networking.k8s.io/controller-egress created
networkpolicy.networking.k8s.io/fakerepair-from-controller created
service/fakerepair created
deployment.apps/fakerepair created
deployment.apps/node-repair created
configmap/acceptance created
```

```bash
kubectl -n p11-19-apps get pods -o custom-columns=POD:.metadata.name,NODE:.spec.nodeName,PHASE:.status.phase
A=system:serviceaccount:p11-19-system:node-repair
printf 'patch nodes: ';  kubectl auth can-i patch nodes --as=$A 2>/dev/null
printf 'delete nodes: '; kubectl auth can-i delete nodes --as=$A 2>/dev/null
printf 'delete pods: ';  kubectl auth can-i delete pods -n p11-19-apps --as=$A 2>/dev/null
printf 'evict pods: ';   kubectl auth can-i create pods --subresource=eviction -n p11-19-apps --as=$A 2>/dev/null
printf 'read secrets: '; kubectl auth can-i get secrets -n p11-19-system --as=$A 2>/dev/null
```

<!-- gate: output -->
```text
POD                     NODE                    PHASE
train-b9dc9778b-4hl8l   p11-19-repair-worker3   Running
train-b9dc9778b-j8mff   p11-19-repair-worker2   Running
train-b9dc9778b-zrgn2   p11-19-repair-worker    Running
patch nodes: yes
delete nodes: no
delete pods: no
evict pods: yes
read secrets: no
```

The identity may patch nodes and create evictions. It cannot delete a node,
delete a Pod or read a Secret. Its `create` on Jobs is limited to its own
namespace, and so is its one ConfigMap, by name.

Note what is left. `pods/eviction` is cluster-wide, so a stolen token can evict
any Pod, as far as disruption budgets allow. And whoever can create a Job in
`p11-19-system` can choose its ServiceAccount there, so keep nothing else in
that namespace.

### Step 9 (deliberate): RBAC cannot name a field

`patch nodes` covers labels, taints, `unschedulable` and everything else on
every Node. A [ValidatingAdmissionPolicy][kvap], stable since Kubernetes 1.30,
narrows it for this one identity. It has no effect without the binding.

```yaml
# RBAC can grant "patch nodes" but cannot say which fields. This policy does,
# for one identity: it may add or remove its own NoSchedule taint and its own
# annotation, and nothing else on a Node.
apiVersion: admissionregistration.k8s.io/v1
kind: ValidatingAdmissionPolicy
metadata:
  name: p11-19-node-repair
spec:
  failurePolicy: Fail
  matchConstraints:
    resourceRules:
      - {apiGroups: [""], apiVersions: ["v1"], operations: ["UPDATE"], resources: ["nodes"]}
  matchConditions:
    - name: only-the-repair-controller
      expression: request.userInfo.username == "system:serviceaccount:p11-19-system:node-repair"
  variables:
    - {name: key, expression: '"repair.bookstore.example/repairing"'}
    - {name: taints, expression: "object.spec.?taints.orValue([])"}
    - {name: oldTaints, expression: "oldObject.spec.?taints.orValue([])"}
    - {name: ann, expression: "object.metadata.?annotations.orValue({})"}
    - {name: oldAnn, expression: "oldObject.metadata.?annotations.orValue({})"}
  validations:
    - message: "may not change spec.unschedulable"
      expression: "object.spec.?unschedulable.orValue(false) == oldObject.spec.?unschedulable.orValue(false)"
    - message: "may only add or remove its own taint"
      expression: "variables.taints.filter(t, t.key != variables.key) == variables.oldTaints.filter(t, t.key != variables.key)"
    - message: "its taint may only be NoSchedule"
      expression: "variables.taints.all(t, t.key != variables.key || t.effect == 'NoSchedule')"
    - message: "may only change its own annotation"
      expression: >-
        variables.ann.all(k, k == 'repair.bookstore.example/repair' || (k in variables.oldAnn && variables.oldAnn[k] == variables.ann[k])) &&
        variables.oldAnn.all(k, k == 'repair.bookstore.example/repair' || k in variables.ann)
    - message: "may not change labels, owners, finalizers or the rest of spec"
      expression: >-
        object.metadata.?labels.orValue({}) == oldObject.metadata.?labels.orValue({}) &&
        object.metadata.?ownerReferences.orValue([]) == oldObject.metadata.?ownerReferences.orValue([]) &&
        object.metadata.?finalizers.orValue([]) == oldObject.metadata.?finalizers.orValue([]) &&
        object.spec.?podCIDR.orValue("") == oldObject.spec.?podCIDR.orValue("") &&
        object.spec.?providerID.orValue("") == oldObject.spec.?providerID.orValue("")
---
apiVersion: admissionregistration.k8s.io/v1
kind: ValidatingAdmissionPolicyBinding
metadata:
  name: p11-19-node-repair
spec:
  policyName: p11-19-node-repair
  validationActions: [Deny]
```

Three requests as the controller, each refused, and one it needs. All four are
server-side dry runs, so nothing changes:

```bash
A=system:serviceaccount:p11-19-system:node-repair; N=p11-19-repair-worker
kubectl --as=$A patch node $N --dry-run=server --type=merge -p '{"spec":{"unschedulable":true}}'
kubectl --as=$A label node $N node-role.example.com/anything=yes --dry-run=server
kubectl --as=$A taint node $N repair.bookstore.example/repairing=true:NoExecute --dry-run=server
kubectl --as=$A taint node $N repair.bookstore.example/repairing=true:NoSchedule --dry-run=server
```

<!-- gate: output -->
```text
The nodes "p11-19-repair-worker" is invalid: : ValidatingAdmissionPolicy 'p11-19-node-repair' with binding 'p11-19-node-repair' denied request: may not change spec.unschedulable
The nodes "p11-19-repair-worker" is invalid: : ValidatingAdmissionPolicy 'p11-19-node-repair' with binding 'p11-19-node-repair' denied request: may not change labels, owners, finalizers or the rest of spec
The nodes "p11-19-repair-worker" is invalid: : ValidatingAdmissionPolicy 'p11-19-node-repair' with binding 'p11-19-node-repair' denied request: its taint may only be NoSchedule
node/p11-19-repair-worker tainted
```

The policy bounds **which fields**, not **how many nodes**. A stolen token
could still put this `NoSchedule` taint on every node. It could not move
running Pods by tainting, cordon, relabel, or add `NoExecute`. It could
also remove this taint from a node that has not passed its test. The policy is
also stricter than the usual "may cordon" rule, because the controller never
needs `spec.unschedulable`.

### Step 10 (deliberate): no hold time

**Predict:** the condition is `True` for 8 seconds, once, and there is no hold.
How far does the repair get after the condition has cleared?

With `--hold=0s`, the condition is `True` for 8 seconds, once. A watch records
every phase:

<!-- gate: output -->
```text
p11-19-repair-worker   Cordoned   <none>
p11-19-repair-worker   Drained    <none>
p11-19-repair-worker   Repaired   <none>
p11-19-repair-worker   Tested     <none>
p11-19-repair-worker   Returned   <none>
```

```bash
kubectl -n p11-19-apps get events --field-selector reason=Killing --no-headers -o custom-columns=REASON:.reason,POD:.involvedObject.name
```

<!-- gate: output -->
```text
Killing   train-b9dc9778b-zrgn2
```

Eight seconds of signal cost a full cycle: a drain, a killed training Pod, a
repair and a test, for a fault that lasted a few seconds.

### Step 10b: a 20 second hold

**Predict:** with a 20 second hold, how many `NodeRepair` objects do four
flaps of 8 seconds leave behind?

Now `--hold=20s`, and the condition flaps four times, 8 seconds `True` and 4
`False`:

```bash
kubectl get noderepairs
```

<!-- gate: output -->
```text
No resources found

{"node":"p11-19-repair-worker","unschedulable":false,"taints":[]}
```

No object and no taint. Each flap reset `lastTransitionTime`. The price of a
hold is delay: a node with a real fault keeps its Pods for that long. The hold
also does nothing for a signal that flaps slower than it, which is what the
limit is for.

### Step 11: one incident, with the controller killed in the middle

The condition turns `True` and stays. After the drain:

```bash
kubectl get node p11-19-repair-worker -o jsonpath='{.spec.taints}{"\n"}{.metadata.annotations.repair\.bookstore\.example/repair}{"\n"}'
kubectl -n p11-19-apps get pods -o custom-columns=POD:.metadata.name,NODE:.spec.nodeName,PHASE:.status.phase
```

<!-- gate: output -->
```text
[{"effect":"NoSchedule","key":"repair.bookstore.example/repairing","value":"true"}]
p11-19-repair-worker-1798092010
POD                     NODE                    PHASE
train-b9dc9778b-4hl8l   p11-19-repair-worker3   Running
train-b9dc9778b-8jmq4   <none>                  Pending
train-b9dc9778b-j8mff   p11-19-repair-worker2   Running
```

The taint and the annotation are on the node. The evicted Pod is `Pending`:
the workload insists on one Pod per node, and there is no other node for it.
Now delete the controller with no grace period, and clear the signal, as a
successful repair would:

```bash
kubectl -n p11-19-system delete pod -l app=node-repair --grace-period=0 --force 2>&1 | grep -v '^Warning'
```

<!-- gate: output -->
```text
pod "node-repair-5f56d94c6d-44h2z" force deleted from p11-19-system namespace
```

<!-- gate: output -->
```text
every phase the NodeRepair went through, from a watch that outlived the killed controller:
p11-19-repair-worker   Cordoned   <none>
p11-19-repair-worker   Drained    <none>
p11-19-repair-worker   Repaired   <none>
p11-19-repair-worker   Tested     <none>
p11-19-repair-worker   Returned   <none>
```

```bash
kubectl -n p11-19-system logs job/$(kubectl -n p11-19-system get jobs -o jsonpath='{.items[0].metadata.name}')
stats
```

<!-- gate: output -->
```text
gate: PASS on p11-19-repair-worker
{"repairs":1,"calls":[{"node":"p11-19-repair-worker","calls":9}]}

{"node":"p11-19-repair-worker","unschedulable":false,"taints":[]}
```

A new Pod read the object and the Node and finished the job. The fake service
was called 9 times and holds **one** repair, because every call used the same
key. The node passed its test and its taint is gone. This kills the controller
in one phase, once. The claim for every write rests on the tests of step 2.

### Step 12 (deliberate): a drain that cannot finish

**Predict:** no eviction is allowed and the deadline passes. What happens to
the Pod, the taint and the repair service?

`minAvailable: 3` with three Pods allows no eviction. The drain timeout is
60 s.

```bash
kubectl -n p11-19-apps patch pdb train --type=merge -p '{"spec":{"minAvailable":3}}'
```

<!-- gate: output -->
```text
poddisruptionbudget.policy/train patched
```

```bash
kubectl get noderepairs -o custom-columns=PHASE:.status.phase,REASON:.status.reason,MESSAGE:.status.message
kubectl -n p11-19-apps get pods --field-selector=spec.nodeName=p11-19-repair-worker
```

<!-- gate: output -->
```text
PHASE         REASON         MESSAGE
NeedsPerson   DrainTimeout   still on the node: p11-19-apps/train-b9dc9778b-8jmq4
NAME                    READY   STATUS    RESTARTS   AGE
train-b9dc9778b-8jmq4   1/1     Running   0          106s
```

```bash
stats
```

<!-- gate: output -->
```text
{"repairs":0,"calls":[]}

{"node":"p11-19-repair-worker","unschedulable":false,"taints":["repair.bookstore.example/repairing"]}
```

The message names the Pod that is still there. It was never deleted, no repair
was asked for, and the node keeps the taint, so nothing new lands on it. The
budget did its job ([06.05][c0605]), and the decision to override it belongs to
a person.

### Step 12b: a person unblocks it

The person fixes the budget and deletes the `NodeRepair`:

```bash
kubectl -n p11-19-apps patch pdb train --type=merge -p '{"spec":{"minAvailable":2}}'
kubectl delete noderepairs --all
```

<!-- gate: output -->
```text
poddisruptionbudget.policy/train patched
noderepair.repair.bookstore.example "p11-19-repair-worker-1798092066" deleted
```

<!-- gate: output -->
```text
p11-19-repair-worker   NeedsPerson   DrainTimeout
p11-19-repair-worker   Cordoned      <none>
p11-19-repair-worker   Drained       <none>
p11-19-repair-worker   Repaired      <none>
p11-19-repair-worker   Tested        <none>
p11-19-repair-worker   Returned      <none>
```

<!-- gate: output -->
```text
{"node":"p11-19-repair-worker","unschedulable":false,"taints":[]}
```

The condition was still `True`, so the controller made a new repair, found its
own taint on the node and went straight to `Cordoned`: the node had already
been counted against the limit. If the condition had cleared first, no new
repair would be made and **the taint would stay**. Deleting a stopped repair
therefore means also checking the node, and removing the taint by hand if it is
fit.

### Step 13 (deliberate): the test fails

**Predict:** the condition has cleared, but the test fails. Is the node
returned, and how many Jobs run?

The lab's Job is a stand-in that fails for nodes named in `FAIL_NODES`. The
real gate runs a device check and an all-reduce ([12.20][c1220]).

```bash
kubectl -n p11-19-system get configmap acceptance -o jsonpath='{.data.job\.yaml}' | grep 'name: FAIL_NODES'
```

<!-- gate: output -->
```text
            - {name: FAIL_NODES, value: "p11-19-repair-worker2"}
```

<!-- gate: output -->
```text
p11-19-repair-worker2   Cordoned   <none>
p11-19-repair-worker2   Drained    <none>
p11-19-repair-worker2   Repaired   <none>
p11-19-repair-worker2   NeedsPerson   TestFailed
```

```bash
kubectl -n p11-19-system logs job/$(kubectl -n p11-19-system get jobs -o jsonpath='{.items[0].metadata.name}')
kubectl -n p11-19-system get jobs --no-headers | wc -l
```

<!-- gate: output -->
```text
gate: FAIL on p11-19-repair-worker2
1

{"node":"p11-19-repair-worker2","unschedulable":false,"taints":["repair.bookstore.example/repairing"]}
```

One Job, one failure, and the repair stops with the node held, although the
condition had cleared. A condition that reads `False` says the detector sees
nothing; only the test says the node can do its work.

### Step 14: a person got there first

**Predict:** a person cordons a node before the fault and again during the
repair. Is the node schedulable at the end?

Someone cordons worker3, then the detector marks it:

```bash
kubectl cordon p11-19-repair-worker3
```

<!-- gate: output -->
```text
node/p11-19-repair-worker3 cordoned
```

```bash
kubectl get noderepairs -o custom-columns=PHASE:.status.phase,REASON:.status.reason,MESSAGE:.status.message
```

<!-- gate: output -->
```text
PHASE       REASON     MESSAGE
Suspected   Cordoned   someone else cordoned the node

{"node":"p11-19-repair-worker3","unschedulable":true,"taints":["node.kubernetes.io/unschedulable"]}
```

The repair waits in `Suspected`. The only taint is the one Kubernetes adds for
a cordoned node. The person then uncordons, the repair proceeds, and during it
the person cordons again:

```bash
kubectl uncordon p11-19-repair-worker3
```

<!-- gate: output -->
```text
node/p11-19-repair-worker3 uncordoned
```

```bash
kubectl cordon p11-19-repair-worker3
```

<!-- gate: output -->
```text
node/p11-19-repair-worker3 cordoned
```

```bash
kubectl get noderepairs -o custom-columns=PHASE:.status.phase,REASON:.status.reason
```

<!-- gate: output -->
```text
PHASE      REASON
Returned   <none>
```

<!-- gate: output -->
```text
p11-19-repair-worker3   Suspected   Cordoned
p11-19-repair-worker3   Cordoned    <none>
p11-19-repair-worker3   Drained     <none>
p11-19-repair-worker3   Repaired    <none>
p11-19-repair-worker3   Tested      <none>
p11-19-repair-worker3   Returned    <none>
```

<!-- gate: output -->
```text
{"node":"p11-19-repair-worker3","unschedulable":true,"taints":["node.kubernetes.io/unschedulable"]}
```

The repair returned the node and left `unschedulable: true` in place. It could
not have done otherwise: it never writes that field, and the policy would
refuse if it tried.

## Part C: twenty fake nodes

The KWOK installation in Part C is script-only: the pinned release files, the
kustomization that moves them into a `restricted` namespace with the
controller's security context and image digest, and the loop that writes the
twenty Node objects are in [the script][script].

Three workers cannot show a percentage. [KWOK][kwok] adds Node objects with no
kubelet, as in [12.25][c1225]: nothing runs on them, so there is nothing to
drain, and they are good only for counting. The twenty are a second pool,
`kwok`, and the fake repair now takes an hour, so a node taken out stays out.
Each is like this one, from the script's loop:

```yaml
apiVersion: v1
kind: Node
metadata:
  name: kwok-01
  annotations: {node.alpha.kubernetes.io/ttl: "0", kwok.x-k8s.io/node: fake}
  labels: {type: kwok, repair.bookstore.example/pool: kwok, kubernetes.io/hostname: kwok-01, kubernetes.io/os: linux, kubernetes.io/arch: amd64}
spec:
  taints: [{key: kwok.x-k8s.io/node, value: fake, effect: NoSchedule}]
```

### Step 15: install

<!-- gate: output -->
```text
kwok.yaml: sha256 a4c16e6431e382dc... matches the pin
stage-fast.yaml: sha256 2f28d95564ec4305... matches the pin
```

```bash
kubectl get nodes -l type=kwok --no-headers | awk '{print $2}' | sort | uniq -c
```

<!-- gate: output -->
```text
     20 Ready
```

### Step 16: the limit

**Predict:** the limit is 2, one node is cordoned by a person and five turn
bad. How many does the controller take?

`--max-out=10%` of 20 nodes is 2. A person cordons one node, then five others
turn bad:

```bash
kubectl cordon kwok-20
```

<!-- gate: output -->
```text
node/kwok-20 cordoned
```

```bash
tally
```

<!-- gate: output -->
```text
nodes out: 2 of 20 (held by the controller: 1, cordoned by a person: 1)
  1 Drained/
  4 Suspected/Limit
```

```bash
kubectl get noderepairs -o json | jq -r '.items[] | select(.status.reason=="Limit") | .status.message' | head -n 1
```

<!-- gate: output -->
```text
2 other nodes of pool kwok are out; the limit is 2
```

The controller took one node. With the person's, two are out, and four wait.
They are not lost: each is asked again every poll, and proceeds when room
appears.

### Step 17 (deliberate): the same events, counted wrongly

**Predict:** the limit is 2, one node is cordoned by a person and five turn
bad. How many will be out when the controller counts only its own repairs?

The `owncount` image:

```bash
tally
```

<!-- gate: output -->
```text
nodes out: 3 of 20 (held by the controller: 2, cordoned by a person: 1)
  2 Drained/
  3 Suspected/Limit
```

Three out against a limit of two, because the person's node was not in the
controller's own list.

### Step 17b: the lagging cache alone

**Predict:** with no person's cordon, does the count from the cache go past the
limit in one run?

With no person involved, only the cache could mislead it:

```bash
tally
```

<!-- gate: output -->
```text
nodes out: 2 of 20 (held by the controller: 2, cordoned by a person: 0)
  2 Drained/
  3 Suspected/Limit
```

**This run did not overshoot.** The count came out right without the person's
node. That is what makes the fault dangerous: it can pass a test on a
cluster. `TestStaleCache` in step 3 is where it fails every time.

### Step 18: the breaker

**Predict:** twelve of twenty turn bad together and the breaker is at 30%.
How many nodes are tainted?

Twelve of twenty nodes turn bad with the same transition time. The breaker is
30%:

```bash
tally
kubectl get noderepairs -o json | jq -r '.items[0].status.message'
```

<!-- gate: output -->
```text
nodes out: 0 of 20 (held by the controller: 0, cordoned by a person: 0)
  12 NeedsPerson/BreakerOpen
12 of 20 nodes turned bad within 5m0s; check the detector
```

```bash
curl -fsS http://127.0.0.1:18080/metrics | grep '^noderepair_.*"kwok"'
```

<!-- gate: output -->
```text
noderepair_breaker_open{pool="kwok"} 1
noderepair_pool_nodes{pool="kwok"} 20
noderepair_pool_nodes_out{pool="kwok"} 0
noderepair_pool_nodes_out_limit{pool="kwok"} 2
noderepair_repairs{phase="NeedsPerson",pool="kwok",reason="BreakerOpen"} 12
```

Nothing was tainted. All twelve repairs stopped with a message that says where
to look first. It trips when more than one node, and more than the set share of
the pool, turned bad inside `--window`.

Know its three limits. It is evaluated when a node is about to be taken out, so
if faults trickle in, the first ones pass, up to the limit, before the share is
reached. And it is not latched: once the transition times are older than the
window, a **newly** marked node is judged without them. The stopped repairs do
stay stopped until a person deletes them. It trusts
`lastTransitionTime`, which the writer of the condition chooses. A backdated
condition is never counted.

### Step 18b (deliberate): the breaker off

**Predict:** with the breaker off, how many of the twelve are tainted after 25
seconds?

The same twelve with `--breaker-percent=0`:

```bash
tally
```

<!-- gate: output -->
```text
nodes out: 2 of 20 (held by the controller: 2, cordoned by a person: 0)
  2 Drained/
  10 Suspected/Limit
```

The limit still holds at two, and ten wait their turn. That is the difference
between the two rules. The limit sets how fast a wrong detector can hurt you:
it would work through all twelve, two at a time, as each repair finished. The
breaker says not to start.

### Step 19: footprint

```bash
docker stats --no-stream --format 'table {{.Name}}\t{{.MemUsage}}\t{{.CPUPerc}}' $(kind get nodes --name p11-19-repair)
docker exec p11-19-repair-control-plane sh -c 'crictl stats -o json' | jq -r '.stats[] | select(.attributes.labels["io.kubernetes.pod.namespace"] | startswith("p11-19")) | "\(.attributes.labels["io.kubernetes.pod.name"] | sub("-[a-z0-9]+-[a-z0-9]+$"; "")): \((.memory.workingSetBytes.value|tonumber)/1048576|floor) MiB"'
for n in $(kind get nodes --name p11-19-repair | sort); do echo "$n peak: $(( $(docker exec $n cat /sys/fs/cgroup/memory.peak) / 1048576 )) MiB"; done
cat /proc/pressure/memory
```

<!-- gate: output -->
```text
NAME                          MEM USAGE / LIMIT     CPU %
p11-19-repair-worker2         161.7MiB / 15.61GiB   2.82%
p11-19-repair-control-plane   721.5MiB / 15.61GiB   16.38%
p11-19-repair-worker          121.3MiB / 15.61GiB   1.20%
p11-19-repair-worker3         120.1MiB / 15.61GiB   0.87%
fakerepair: 2 MiB
node-repair: 13 MiB
p11-19-repair-control-plane peak: 1452 MiB
p11-19-repair-worker peak: 429 MiB
p11-19-repair-worker2 peak: 572 MiB
p11-19-repair-worker3 peak: 423 MiB
some avg10=0.00 avg60=0.00 avg300=0.00 total=4654
full avg10=0.00 avg60=0.00 avg300=0.00 total=4373
```

The controller's working set was 13 MiB and the fake service's 2 MiB, on a
cluster of this size. The pressure lines show almost no time stalled on memory.

## Cited, not run

These solve the same problem. None of them ran in this lab; each row is from
the project's own documentation or source.

| Project | Its bound on remediation |
|---|---|
| [NVSentinel][nvs] | A breaker on cordons in a time window |
| [Cluster API MachineHealthCheck][capi] | A cap on unhealthy Machines |
| [medik8s Node Health Check][nhc] | `minHealthy` or `maxUnhealthy`, a number or a percentage |

**NVSentinel** says: "Fault quarantine ships a breaker that trips once the
nodes cordoned in a 5 minute window reach 50% of the nodes count.", and "A
tripped breaker pauses all event processing, including uncordoning a recovered
node." ([README][nvs]). Its [fault-quarantine configuration][nvsc] also has a
standing cap, `maxCordonedNodes` or `maxCordonedPercentage`, which counts only
NVSentinel's own cordons. Compare that with step 16, where a person's cordon
took one of our two places. Its breaker counts its own cordons and trips at a
share of cordoned nodes; ours counts nodes that reported a fault, before any is
touched.

**Cluster API**'s `MachineHealthCheck` (v1beta2) takes
`spec.remediation.triggerIf.unhealthyLessThanOrEqualTo`, or
`unhealthyInRange`, and remediates only while the count of unhealthy Machines
is within it ([types][capi]). **Node Health Check** allows remediation only if
at least `minHealthy` of the selected nodes are healthy or, set the other way,
no more than `maxUnhealthy` are unhealthy ([types][nhc]).

Also not run here:

- a real GPU, detector or repair, and the real gate of [12.20][c1220]
- Prometheus scraping the controller
- two replicas, or a change of leader under load
- killing the controller in every phase on a live cluster

Before you write your own, look at these. Write one when your rule for "safe to
take out" or "safe to return" is one they cannot express.

## How it works under the hood

**Reads for decisions skip the cache.** controller-runtime serves `Get` and
`List` from informers, which trail the API server. The cache wakes the
controller and feeds the metrics. Every decision uses the manager's API reader.
Pods, Jobs and ConfigMaps are never cached at all, which keeps the memory small
and means the role needs no `watch` on them. The cost is API requests on every
reconcile: each one, including those started by a node's status updates, gets
the Node and lists every `NodeRepair`, and each admission also lists the pool.
That suits a small fleet. A large one would need an event filter on the watch
and a cheaper way to find a node's repair.

**One at a time is part of the limit.** `MaxConcurrentReconciles: 1` and leader
election mean one goroutine reads the count and writes the taint. The optimistic
lock on the patch protects one Node against a concurrent edit; it does not
protect the count across Nodes. A leader that stalls, loses its Lease and then
resumes could write on an old count: a Lease does not fence
([11.16][c1116]).

**State is recomputed, not remembered.** The phase and `phaseSince` are in
status, so every deadline survives a restart and a restart gives a stuck repair
no extra time. Where a crash can fall between two writes, the second is derived
from the first: the taint means "admitted", the Job's name comes from the
repair's UID, so creating it again finds it, and the repair key is the UID.

**An absent signal reads as clear.** The node is returned when the condition is
not `True`. A missing or `Unknown` condition counts too, so a detector that
stops reporting does not hold a node. The acceptance Job is what stands between
that and a faulty node.

## Production notes

> **In production:** Set the hold longer than the longest blip your detector
> has produced, and the breaker's window well above the hold. A node is
> admitted only once the hold has passed, so the breaker looks back over the
> window minus the hold; with the two equal, a burst is never seen. The program
> refuses a window less than a minute longer than the hold.

> **In production:** Choose the limit from what the workload can lose, not from
> the node count. A rounded-down percentage of a small pool is zero, and then
> nothing is ever repaired.

> **In production:** The count covers one pool. Nodes that share a failure
> domain across pools, a rack or a power feed, need a limit of their own.

> **In production:** `Returned` objects are never deleted. They are the history,
> and the metrics count them. Remove old ones on a schedule.

> **In production:** Put TLS and authentication on the repair service. The lab's
> client speaks plain HTTP, and only a NetworkPolicy restricts who can reach
> the fake.

> **In production:** Decide who owns `NeedsPerson`. It blocks new repairs for
> its node, and a held node is lost capacity until someone acts.

> **In production:** If the Node object is deleted or loses its pool label
> during a repair, the `NodeRepair` stays in its phase: `Reconcile` stops before
> it checks any deadline, and no alert fires. Delete the `NodeRepair` when you
> replace a node.

> **In production:** The metrics listen on loopback, so Prometheus cannot scrape
> them as shipped and none of these alerts can fire. Serve them on the Pod's
> address with `SecureServing: true` and
> `FilterProvider: filters.WithAuthenticationAndAuthorization`, give the
> controller the right to create TokenReviews and SubjectAccessReviews, add a
> NetworkPolicy that admits Prometheus, and give Prometheus's ServiceAccount
> `get` on the non-resource URL `/metrics`.

> **In production:** [DaemonSet Pods tolerate a cordon][kds] automatically, but
> not this taint. Give the device plugin, the detector and your other node
> agents a toleration for `repair.bookstore.example/repairing`, or a Pod that
> has to be recreated during the repair stays `Pending` and the acceptance Job
> never gets its GPU.

A repair that is waiting for the limit, or for a person's cordon to lift, is
**not** cancelled if the signal clears: once admitted later, it drains a node
that has recovered. That is the gap "Rebuild it" asks you to close.

## Quick Reference

```bash
# what is being repaired, and why it is stopped
kubectl get noderepairs
kubectl get noderepairs -o custom-columns=NODE:.spec.nodeName,PHASE:.status.phase,REASON:.status.reason,MESSAGE:.status.message

# which nodes the controller holds, and which a person cordoned
kubectl get nodes -o json | jq -r '.items[] | [.metadata.name, (.spec.unschedulable // false), ([(.spec.taints // [])[].key] | join(","))] | @tsv'

# release a node by hand, after you have checked it
kubectl delete noderepair <name>
kubectl taint node <node> repair.bookstore.example/repairing-
kubectl annotate node <node> repair.bookstore.example/repair-
```

While the condition is still `True`, a deleted repair is made again. Fix the
node or the signal first.

| Reason | Read it as |
|---|---|
| `Limit` | Waiting for room in the pool |
| `Cordoned` | Someone else cordoned the node |
| `Signal` | Test passed, condition still True |
| `BreakerOpen` | Check the detector before the hardware |
| `DrainTimeout` | A Pod would not leave; the message names it |
| `RepairFailed`, `RepairTimeout` | The repair service did not deliver |
| `TestFailed`, `TestTimeout` | The node is not proven fit |
| `TaintRemoved` | Someone released the node by hand |
| `SignalStillBad` | Test and detector disagree |

Checklist:

- [ ] A hold time, measured from the condition's own timestamp.
- [ ] A limit counted from the Nodes, read from the API server.
- [ ] A breaker, with a page behind it.
- [ ] Eviction only, with a deadline.
- [ ] A test between repair and return, run once.
- [ ] Own taint key; no write to `spec.unschedulable`.
- [ ] RBAC for the verbs, an admission policy for the fields.
- [ ] One writer at a time, and every write safe to lose the process after.

## Test your understanding

1. Why does the controller use a taint and not `kubectl cordon`?

    <details><summary>Show answer</summary>

    A cordon is one boolean. Whoever releases it also releases everyone else's.
    A taint with its own key can be removed without touching theirs.

    </details>

2. The limit is 10% of a pool of 8. What happens to a node with a fault?

    <details><summary>Show answer</summary>

    Nothing: 10% of 8 rounds down to 0, so the repair waits with reason `Limit`.

    </details>

3. The controller dies after patching the node and before writing
   `Cordoned`. What does the next one do, and how does it know?

    <details><summary>Show answer</summary>

    It finds its own taint and moves to `Cordoned` without checking the limit
    again. The node was already admitted.

    </details>

4. Twelve of twenty nodes report a fault within a minute. Which rule acts, and
   what would the limit alone have done?

    <details><summary>Show answer</summary>

    The breaker: no node is touched. The limit alone would have taken two at a
    time until all twelve had been through.

    </details>

5. RBAC already limits the controller to `patch` on nodes. What does the
   admission policy add, and what can a stolen token still do?

    <details><summary>Show answer</summary>

    It allows only its own `NoSchedule` taint and annotation to change. A token
    can still taint every node that way, and evict Pods their budgets release.

    </details>

6. An attacker holds one kubelet's credential. Another holds the
   node-problem-detector's token. What can each make this controller do?

    <details><summary>Show answer</summary>

    With NodeRestriction, the kubelet can mark only its own node. The detector
    token can mark every node. The limit still holds. The breaker stops an honest
    burst, but a token holder can backdate the condition and get past both the
    hold and the breaker.

    </details>

7. A drain has been blocked for an hour by a budget. Why not delete the Pod?

    <details><summary>Show answer</summary>

    The budget says how many copies the workload needs. Deleting goes round it,
    and the controller cannot know that it is safe to.

    </details>

## Further reading

- [API-initiated eviction][kevict] and [safely draining a node][kdraindoc].
- [Admission controllers: NodeRestriction][knr].
- [Validating Admission Policy][kvap].
- [NVSentinel][nvs]: detection, quarantine and remediation for GPU fleets.

## Rebuild it

As shipped, a repair that is still waiting goes ahead even after its signal has
cleared. **Cancel** it instead. Change the controller so that a repair whose
condition has turned `False` before the drain starts ends as `Returned` with
reason `Cancelled`. A missing or `Unknown` condition does not cancel: it says
nothing about the node. Acceptance checks:

- a repair waiting for the limit is cancelled, and a later signal on the same
  node opens a new one
- a repair waiting on a person's cordon is cancelled, and the cordon stays
- a drain that has started is not cancelled
- a controller killed after tainting a node, before writing the phase, does not
  cancel: it would leave the taint behind

The tests are in [`cancel_test.go`][cancel]. From
`full-guide/examples/node-repair`:

```bash
bash rebuild/check.sh .
```

Two of the checks fail as shipped, as step 6 shows; the other two guard against
a fix that goes too far. A passing run ends with `rebuild: PASS`. The answer is
base64 encoded under `rebuild/answer/`, so that you do not read it by accident.

[c0507]: ../05-security/07-admission-control-and-policy-as-code.md
[c0605]: ../06-production-readiness/05-reliability-and-disruptions.md
[c1114]: 14-controller-engineering-and-testing.md
[c1116]: 16-partitions-pauses-and-fencing.md
[c1212]: ../12-kubernetes-for-machine-learning/12-gpu-fleet-operations.md
[c1220]: ../12-kubernetes-for-machine-learning/20-bringing-a-gpu-node-into-service.md
[c1225]: ../12-kubernetes-for-machine-learning/25-placing-and-feeding-large-training-jobs.md
[c1904]: ../19-running-kubernetes-yourself/04-node-maintenance-and-failure.md
[src]: ../examples/node-repair/cmd/node-repair/main.go
[alerttest]: ../examples/node-repair/deploy/alerts.test.yaml
[cancel]: ../examples/node-repair/internal/repair/cancel_test.go
[script]: ../examples/security-lab/labs/11-19.sh
[transcript]: ../examples/security-lab/evidence/11-19.txt
[run]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/51520957113
[ktaint]: https://kubernetes.io/docs/concepts/scheduling-eviction/taint-and-toleration/
[kds]: https://kubernetes.io/docs/concepts/workloads/controllers/daemonset/#taints-and-tolerations
[kevict]: https://kubernetes.io/docs/concepts/scheduling-eviction/api-eviction/
[kdraindoc]: https://kubernetes.io/docs/tasks/administer-cluster/safely-drain-node/
[kdrain]: https://kubernetes.io/docs/reference/kubectl/generated/kubectl_drain/
[knr]: https://kubernetes.io/docs/reference/access-authn-authz/admission-controllers/#noderestriction
[knpd]: https://github.com/kubernetes/kubernetes/blob/release-1.37/plugin/pkg/auth/authorizer/rbac/bootstrappolicy/policy.go
[kvap]: https://kubernetes.io/docs/reference/access-authn-authz/validating-admission-policy/
[kapi]: https://github.com/kubernetes/api/blob/release-1.37/core/v1/types.go
[ket]: https://book.kubebuilder.io/reference/envtest.html
[kwok]: https://kwok.sigs.k8s.io/
[nvs]: https://github.com/NVIDIA/NVSentinel/blob/main/README.md
[nvsc]: https://docs.nvidia.com/nvsentinel/configuration/fault-quarantine.md
[capi]: https://github.com/kubernetes-sigs/cluster-api/blob/main/api/core/v1beta2/machinehealthcheck_types.go
[nhc]: https://github.com/medik8s/node-healthcheck-operator/blob/main/api/v1alpha1/nodehealthcheck_types.go
