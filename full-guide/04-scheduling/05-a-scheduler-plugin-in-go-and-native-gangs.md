# 05: A scheduler plugin in Go, and native gangs

> A scheduler plugin is Go code compiled into a scheduler. This chapter writes
> a small one that keeps whole GPU nodes free, measures it against what
> configuration alone does, makes the mistake that leaves a Pod Pending for
> five minutes, and then turns on the built-in gang scheduling.

**Estimated time:** ~35 min read, ~30 min hands-on (the lab is scripted; the
recorded run took 1511 s)

**Prerequisites:**

- [Part 04 ch.01](01-scheduler-and-nodes.md): the scheduling cycle
- [Part 04 ch.04](04-scheduler-configuration-and-scale-testing.md): profiles,
  extension points, packing strategies, QueueingHint and KWOK fake nodes
- [Part 05 ch.01](../05-security/01-authn-authz-rbac.md): RBAC
- [Part 05 ch.07][p-0507]: admission policy
- enough Go to read an interface and a table test

**You'll know after this:**

- decide whether a placement need calls for a plugin or only configuration
- write Filter, PreScore, Score and NormalizeScore, and test them
- run a second scheduler with its own ServiceAccount, role and lease
- keep a Pod that a plugin rejected from waiting five minutes
- say what two schedulers on one pool of nodes can get wrong
- enable native gang scheduling and read why a gang is Pending

<!-- tags: scheduler, scheduler-plugin, go, gang-scheduling, podgroup, kwok, security -->

## Why this exists

Take a fleet of GPU nodes and a stream of Pods that ask for one or two GPUs.
If each lands wherever it happens to, every node ends up with one or two GPUs
free. A Pod that needs a whole node then waits, although the free GPUs add up
to more than it asks for. The scheduler does not move running Pods to tidy
up, so it has to choose well when each Pod arrives.

[Chapter 04.04](04-scheduler-configuration-and-scale-testing.md) shows how to
choose by configuration: a profile with `NodeResourcesFit` set to pack. When
configuration cannot express the rule, you write a plugin. That is a larger
commitment than it looks, so this chapter first measures how much the plugin
adds over configuration, and on two of its three workloads the answer is
nothing.

The second half is about a different shortage. A **gang** is a group of Pods
that is useful only if all of them run, such as the workers of one training
job. A scheduler that places one Pod at a time can give two gangs half each,
and neither finishes. Kubernetes has a built-in answer, off by default.

## Mental model

A scheduler plugin is a Go type that implements one or more interfaces of the
**scheduling framework**. Each interface is an **extension point**, a place in
one scheduling attempt where the framework calls you
([framework][framework]). This chapter's plugin uses these:

| Extension point | Question it answers |
|---|---|
| Filter | May this Pod run on this node at all? |
| PreScore | What can be worked out once before scoring? |
| Score | How good is this node, compared with the others? |
| NormalizeScore | Turn the raw numbers into 0 to 100 |
| EnqueueExtensions | Which cluster events can change a "no"? |

Three consequences follow.

- **A plugin is linked in.** There is no plugin file to load into a running
  scheduler. You build a new scheduler binary, then run it beside the default
  one or in its place. A Pod picks one with `spec.schedulerName`.
- **A rejected Pod sleeps.** The scheduler parks it and waits for an event
  that might change the answer. If your plugin states the events wrongly, the
  answer changes and the Pod does not notice.
- **One Pod at a time.** Each attempt decides one Pod. A rule about a group of
  Pods needs something else, which is what gang scheduling adds.

## Threats and controls

| Threat | Control this chapter teaches | Deeper |
|---|---|---|
| A second scheduler holds `pods/binding` cluster-wide | A role with only what its profile needs | [05.01](../05-security/01-authn-authz-rbac.md) |
| Anyone who creates a Pod may name any scheduler | A ValidatingAdmissionPolicy limits `gpu-*` to one namespace | [05.07][p-0507] |
| Plugin code runs inside the scheduler process | Review it, pin every module, ship a separate binary | [05.03](../05-security/03-supply-chain.md) |
| A Pod skips the plugin's Filter by using another scheduler or `nodeName` | Do not treat a Filter as enforcement; `NoExecute` taint, and admission that refuses `nodeName` | [04.01](01-scheduler-and-nodes.md#5-nodename-skips-the-schedulers-taint-check) |
| A node labels itself as burnt in | Use a label prefix that kubelets may not set | [05.06](../05-security/06-control-plane-and-node-hardening.md) |
| Two schedulers fill the same node | One scheduler with profiles, or separate node pools | this chapter, step 7 |

The fourth and fifth rows matter most for this plugin. Its burn-in rule runs
only for Pods that name `gpu-scheduler`. A Pod that names the default
scheduler, or sets `spec.nodeName`, never meets it (the lab itself uses
`nodeName` to place a resident Pod). Treat the Filter as placement logic. To
keep work off an untested node, taint it `NoExecute` until the test passes: a
`NoSchedule` taint does not stop a Pod that sets `nodeName`
([chapter 04.01](01-scheduler-and-nodes.md#5-nodename-skips-the-schedulers-taint-check)).
Also refuse `nodeName` in tenant namespaces by admission
([04.01 step 6](01-scheduler-and-nodes.md#6-refuse-nodename-in-a-sensitive-namespace)).

The lab's label is `gpu.bookstore.example/burn-in`. The NodeRestriction
admission plugin reserves the `node-restriction.kubernetes.io/` prefix so that
a kubelet cannot set such labels on its own Node
([admission controllers][noderestriction]). It does not restrict a prefix like
the lab's. In production, put a label that grants anything under the reserved
prefix, and grant `patch` on nodes to very few identities.

The program has to import `k8s.io/kubernetes` (the module section below says
what else that costs), and the import makes `govulncheck` report on parts the
program does not contain. The Go database lists [GO-2025-3547][go3547] and
[GO-2025-3521][go3521] with no fixed version (the first from 1.3.0, the second
from the first release) and names no package or symbol, so any import counts as
a call. Judge such a finding by the component that the advisory or the
Kubernetes announcement names, by whether
`go list -deps ./cmd/gpu-scheduler` lists its packages, and by the versions the
reviewed advisory covers. The [first advisory][ghsa3547] names
`cmd/kube-apiserver`. The [second][ghsa3521] names only the module, and the
[announcement][cve1767] puts the flaw in the kubelet's `gitRepo` volume. The
program holds neither component. Both reviewed advisories stop at 1.32.3, but
the Kubernetes announcements give no upper version
([CVE-2024-7598][cve7598], [CVE-2025-1767][cve1767]), so do not read that range
as a fix. The repository accepts the two for this module alone, in
`.trivyignore.yaml`, and any other finding that the code calls still fails the
build. The entries expire on 2027-06-30, when they have to be judged again.

## Diagram

```text
 Pod, schedulerName: gpu-scheduler
        |
        v
  [ scheduling queue ] <--- Node added / Node labels changed
        |                        (QueueingHint: Queue or QueueSkip)
        v
  Filter    burn-in label?  --no--> Pending, parked
        |yes
        v
  PreScore  Pod asks for GPUs? --no--> this plugin stays out
        |
  Score + NormalizeScore    node in use and tightest fit wins
        |
        v
  Bind (pods/binding)  ---> Node
```

## The plugin

### When not to write one

Try configuration first. `NodeResourcesFit` with `MostAllocated` packs Pods
onto the busiest nodes, and `RequestedToCapacityRatio` does the same along a
curve you give it ([resource bin packing][binpacking]). The lab below ran the
same Pods through both and through the plugin:

| Workload | Default | MostAllocated | Ratio | Plugin |
|---|---|---|---|---|
| Six 8-GPU nodes: whole 8-GPU Pods that ran, of 3 | 0 | 1 | 1 | 1 |
| Mixed sizes from empty: 4-GPU (of 4) / 8-GPU (of 3) | 1 / 0 | 1 / 3 | 1 / 3 | 1 / 3 |
| Mixed sizes, one 1-GPU resident: 4-GPU / 8-GPU | 4 / 0 | 2 / 2 | 2 / 2 | 4 / 2 |

On a uniform fleet, and on a mixed fleet that starts empty, the three packing
configurations gave the same counts. If that is your fleet, write no code. The
plugin differs only where node sizes are mixed and something is already
running.

### The module, and what importing k8s.io/kubernetes costs

The code is in [examples/scheduler-plugin][module].
A scheduler with a plugin is `kube-scheduler`'s own command with your factory
registered:

```go
func main() {
	var options []app.Option
	for name, factory := range gpuwhole.Registry() {
		options = append(options, app.WithPlugin(name, factory))
	}
	os.Exit(cli.Run(app.NewSchedulerCommand(options...)))
}
```

That import of `k8s.io/kubernetes/cmd/kube-scheduler/app` has a price. The
Kubernetes README says that using the `k8s.io/kubernetes` module or its
packages as libraries is not supported ([README][k8s-readme]). In practice:

- Its `go.mod` points every staging module (`k8s.io/api`,
  `k8s.io/apimachinery` and the rest) at a directory inside its own tree. Those
  paths do not exist for you, so your `go.mod` needs a `replace` line for each
  one ([go.mod][k8s-gomod]).
- All of them move together. This module pins `k8s.io/kubernetes` v1.37.4 and
  the staging modules v0.37.4, and runs against a 1.37.0 cluster.
- Every minor release can change the interfaces. The 1.38 changelog lists, for
  out-of-tree plugins: a new `Type()` on `PreemptionVictim` and a replaced
  method on `PreemptionCandidate` (#142955), a `PodGroupCycleState` argument
  on `PodGroupSchedulingFunc` (#143796), a `klog.Logger` on
  `NominatedPodsForNode` (#142118), and `PlacementFeasible` exposed as an
  extension point (#141314) ([CHANGELOG 1.38][cl138]). None of them is in
  Filter, PreScore or Score. One behaviour change does reach a plugin like
  this one: with in-place resize preemption, on by default in 1.38, custom
  plugins are skipped when the scheduler evaluates a deferred resize unless
  they implement `RelevancePlugin` ([CHANGELOG 1.38][cl138]). This module
  was not compiled against 1.38, so treat that as a reading of the changelog,
  not a test result.

Part of the surface is published properly. `k8s.io/kube-scheduler` carries
`framework/` (the plugin interfaces), `config/` (the
`KubeSchedulerConfiguration` types) and `extender/`
([kube-scheduler][ks-repo]). The plugin code imports the interfaces from there.
The command, the plugin registry type (`pkg/scheduler/framework/runtime`, in
`variants.go`) and the test helpers come from `k8s.io/kubernetes`. Before you
start, also look at [kubernetes-sigs/scheduler-plugins][sig-plugins], which
holds maintained out-of-tree plugins, coscheduling among them.

Step 1 of the lab measures the build.

### Filter, score and normalize

The plugin has no fields. Everything it decides comes from the Pod and the
node, so the scheduler's parallel Filter and Score calls are safe.

```go
// The assertions make the compiler check each extension point. Without them a
// wrong signature would silently drop the plugin from that point.
var (
	_ fwk.FilterPlugin      = &Plugin{}
	_ fwk.PreScorePlugin    = &Plugin{}
	_ fwk.ScorePlugin       = &Plugin{}
	_ fwk.ScoreExtensions   = &Plugin{}
	_ fwk.EnqueueExtensions = &Plugin{}
)
```

Without those assertions, a method with a wrong signature compiles, and the
plugin does not implement the interface you meant.

Filter and, later, the queueing hint both ask one function, so they cannot
disagree:

```go
// admit says why the node may not run the Pod, or "" when it may. Filter and
// the queueing hint both call it, so they cannot disagree.
func admit(pod *v1.Pod, node *v1.Node) string {
	if gpus(pod) == 0 {
		return ""
	}
	if node.Labels[BurnInLabel] != BurnInPassed {
		return "node has not passed GPU burn-in"
	}
	return ""
}

// Filter rejects nodes that admit refuses.
func (*Plugin) Filter(_ context.Context, _ fwk.CycleState, pod *v1.Pod, nodeInfo fwk.NodeInfo) *fwk.Status {
	if reason := admit(pod, nodeInfo.Node()); reason != "" {
		// Unresolvable: evicting Pods from this node would not help, so
		// preemption must not try.
		return fwk.NewStatus(fwk.UnschedulableAndUnresolvable, reason)
	}
	return nil
}
```

The status code matters. `UnschedulableAndUnresolvable` tells the framework
that evicting Pods from this node would not help, so preemption
([chapter 04.03](03-priority-and-preemption.md)) does not try.

`PreScore` runs once per Pod. A Pod that asks for no GPU gets `Skip`, so the
plugin has no say in where it goes. Otherwise it saves what every `Score` call
needs in the **CycleState**, a store that lives for one scheduling attempt:

```go
// PreScore skips Pods without GPUs, so the plugin has no say in where they go.
func (*Plugin) PreScore(_ context.Context, state fwk.CycleState, pod *v1.Pod, nodes []fwk.NodeInfo) *fwk.Status {
	want := gpus(pod)
	if want == 0 {
		return fwk.NewStatus(fwk.Skip)
	}
	s := &scoreState{want: want}
	for _, n := range nodes {
		s.largest = max(s.largest, n.GetAllocatable().GetScalarResources()[GPU])
	}
	state.Write(stateKey, s)
	return nil
}
```

The rule itself is a few lines. The cost of a node is the number of GPUs left
free on it after the Pod is placed. A node with nothing on it pays a penalty
larger than any node in use can reach, so it is used last:

```go
// cost ranks a node, lower is better: the GPUs left free after placing the Pod,
// plus a penalty for breaking into an untouched node.
func cost(want, allocatable, requested, largest int64) int64 {
	c := allocatable - requested - want
	if requested == 0 {
		c += largest + 1
	}
	return c
}
```

A plugin's scores must end between 0 and 100 (`fwk.MaxScore`) before its
weight is applied, or the scheduler fails the Pod's attempt. Lower cost is
better and higher score is better, so `NormalizeScore` turns the range over:

```go
// NormalizeScore maps the lowest cost to 100 and the highest to 0. A plugin's
// scores must end up between 0 and 100 before its weight is applied, or the
// scheduler fails the Pod's attempt.
func (*Plugin) NormalizeScore(_ context.Context, _ fwk.CycleState, _ *v1.Pod, scores fwk.NodeScoreList) *fwk.Status {
	if len(scores) == 0 {
		return nil
	}
	lo, hi := scores[0].Score, scores[0].Score
	for _, s := range scores {
		lo, hi = min(lo, s.Score), max(hi, s.Score)
	}
	for i := range scores {
		if hi == lo {
			scores[i].Score = fwk.MaxScore
			continue
		}
		scores[i].Score = fwk.MaxScore * (hi - scores[i].Score) / (hi - lo)
	}
	return nil
}
```

### Testing it

There are two layers of unit test. Table tests call `Filter`, or
`PreScore`, `Score` and `NormalizeScore`, directly, and take the queueing hint
from `EventsToRegister`. One test builds
a real framework with the helpers in
`k8s.io/kubernetes/pkg/scheduler/testing/framework`, so PreScore, Score,
NormalizeScore and the weight run as the scheduler runs them:

```go
// The plugin inside the real framework: PreScore, Score, NormalizeScore and the
// weight, run the way the scheduler runs them.
func TestInFramework(t *testing.T) {
	_, ctx := ktesting.NewTestContext(t)
	metrics.Register() // the framework records metrics; the scheduler registers them at start
	f, err := tf.NewFramework(ctx, []tf.RegisterPluginFunc{
		tf.RegisterQueueSortPlugin(queuesort.Name, queuesort.New),
		tf.RegisterBindPlugin(defaultbinder.Name, defaultbinder.New),
		tf.RegisterPluginAsExtensions(Name, New, "PreScore"),
		tf.RegisterScorePlugin(Name, New, 3),
	}, "gpu-scheduler", frameworkruntime.WithSnapshotSharedLister(nil))
	if err != nil {
		t.Fatal(err)
	}
	pod, state := gpuPod("new", "2"), framework.NewCycleState()
	nodes := []fwk.NodeInfo{inUse("in-use", "8", "4"), inUse("empty", "8", "")}
	if status := f.RunPreScorePlugins(ctx, state, pod, nodes); !status.IsSuccess() {
		t.Fatal(status)
	}
	got, status := f.RunScorePlugins(ctx, state, pod, nodes)
	if !status.IsSuccess() {
		t.Fatal(status)
	}
	total := map[string]int64{}
	for _, n := range got {
		total[n.Name] = n.TotalScore
	}
	if total["in-use"] != 300 || total["empty"] != 0 {
		t.Errorf("want in-use=300 (100 x weight 3) and empty=0, got %v", total)
	}
}
```

`metrics.Register()` is needed because the framework records metrics and only
the scheduler's start-up registers them.

The most useful test states the case configuration gets wrong. An 8-GPU node
with 1 GPU in use and an empty 4-GPU node are offered to a 2-GPU Pod:

```go
// NodeResourcesFit with MostAllocated ranks by the fraction in use, and would
// take the empty 4-GPU node (2/4) over the 8-GPU node that is in use (3/8).
func TestScoreKeepsSmallNodeWhole(t *testing.T) {
	got := scores(t, gpuPod("new", "2"), inUse("big-in-use", "8", "1"), inUse("small-empty", "4", ""))
	if got["big-in-use"] != 100 || got["small-empty"] != 0 {
		t.Errorf("want the node in use to win, got %v", got)
	}
}
```

The module has no integration test. The lab below is the integration check.

## Hands-on

**Run it with its script.** The blocks below show what
[labs/04-05.sh](../examples/security-lab/labs/04-05.sh) runs, so do not paste
them as they stand.

### Lab header

**Tier A** (kind). Run it only against clusters you own. The recorded run was
on a GitHub-hosted runner, not on a laptop: Ubuntu 26.04.1, 4 vCPU, about
16 GiB, Docker 29.4.2 ([run][run]). Versions: Kubernetes 1.37.0, kind v0.33.0,
kubectl v1.37.2, KWOK v0.8.0, staticcheck v0.8.2 and Go 1.26.12. As of
2026-12-24, Kubernetes 1.38.0 is out, but kind has published no 1.38 node image
([kind v0.33.0][kind-rel]), so the lab stays on 1.37.0.

```sh
bash full-guide/examples/security-lab/labs/04-05.sh
```

The script is not marked executable, so run it with `bash`. It refuses a
remote Docker engine, creates its own kind clusters, and removes them and its
image when it exits. `LAB_ONLY="pack requeue"` runs only the named steps with
their set-up. The names are `build`, `policy`, `pack`, `requeue`, `race`,
`gang_before`, `footprint_a` and `gang_native`.

The lab did not measure its total memory need. The Go build container is held
to 3 GiB and reached that limit (page cache included); in a rehearsal without
the limit it reached 4957 MiB, page cache included. `docker build` is not
limited. In the recorded run, `go build` took 133 s and `docker build` 151 s.
The node containers used about 830 MiB (the first cluster) and 625 MiB (the
second), and the host's memory pressure averages read 0.00. The clusters run
etcd with `unsafe-no-fsync`, which is for disposable clusters only.

**No NetworkPolicy.** The baseline asks for a default deny and explicit
allows. This lab applies none: the fake Pods run no process, the KWOK
controller and the second scheduler reach only the API server, and both
clusters are thrown away. On a cluster you keep, add a default deny to
`p04-05-sched`, `p04-05-kwok` and `p04-05-gpu`, with egress to the API server
for the first two ([chapter 02.06](../02-networking/06-network-policies.md)).

What did not work the first time, in rehearsal runs that are not in the
transcript:

- the Go image digest had the wrong length
- staticcheck flagged `fwk.MaxNodeScore` as deprecated
- the first role missed the `DeviceTaintRule` watch, and nothing scheduled
- a profile with a plugin that has no `EnqueueExtensions` needed five more
- with the feature gate alone, the second cluster's node never became Ready
- a 1-GPU fake node sized exactly to its Pod had no room next to the DaemonSet
  Pods

The lab's clusters are built from this kind config. `<repo>` stands for the
checkout; the script writes the real path. The second cluster is the same
config with `featureGates: {GenericWorkload: true}` added under `apiVersion`.

```yaml
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
nodes:
  - role: control-plane
    image: kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5
    extraMounts:
      - {hostPath: <repo>/full-guide/examples/security-lab/kind/pod-security-admission.yaml, containerPath: /etc/kubernetes/policies/pod-security-admission.yaml, readOnly: true}
    kubeadmConfigPatches:
      - |
        apiVersion: kubeadm.k8s.io/v1beta4
        kind: ClusterConfiguration
        apiServer:
          extraArgs:
            - name: admission-control-config-file
              value: /etc/kubernetes/policies/pod-security-admission.yaml
          extraVolumes:
            - {name: pod-security-config, hostPath: /etc/kubernetes/policies, mountPath: /etc/kubernetes/policies, readOnly: true, pathType: DirectoryOrCreate}
        etcd:
          local:
            extraArgs:
              - {name: unsafe-no-fsync, value: "true"}
```

KWOK is installed as in
[chapter 04.04](04-scheduler-configuration-and-scale-testing.md), in the
`restricted` namespace `p04-05-kwok`. Its files and overlay are in the lab
script. The KWOK installation, the namespace `p04-05-other` and the repeated
nodes and Pods are script-only.

### 1. Build, test and measure

Every Go command runs in a pinned container that is held to 3 GiB, with the
module mounted read-only. From the repository root:

```bash
MOD="$PWD/full-guide/examples/scheduler-plugin"
STATICCHECK_V=v0.8.2
GOLANG_IMG=golang:1.26.12-bookworm@sha256:d82c8c8dab5c865232fec0667bc1d1e7796800739ec1cac0c9ba88dd744adeb0
IMG=bookstore/gpu-scheduler:lab
work=$(mktemp -d)
bad() { echo "check: $1: FAILED"; }
# gorun CMD: run CMD in the pinned Go container, the module mounted read-only,
# held to 3 GiB so that a pass here means it fits a small machine.
gorun() { docker run --rm --memory=3g --memory-swap=3g -v "$MOD:/src:ro" -v p04-05-gomod:/go/pkg/mod -v p04-05-gocache:/root/.cache/go-build -w /src -e GOTOOLCHAIN=local "$GOLANG_IMG" bash -ec "$1"; }
```

The script keeps its generated manifests in a temporary directory, `$work`.
To follow the steps by hand, save each manifest shown below into `$work` under
the file name that the commands use. `job.yaml` and the helper `member` come
from the script's `pod()`, which reads its `NS` and `PAUSE` variables.

```bash
gorun 'start=$SECONDS; CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o /tmp/gpu-scheduler ./cmd/gpu-scheduler; echo "go build: $((SECONDS-start)) s on $(nproc) CPUs"; echo "peak memory of the build container (limit 3072 MiB), page cache included: $(($(cat /sys/fs/cgroup/memory.peak)/1048576)) MiB"; ls -l /tmp/gpu-scheduler | awk "{print \"binary: \" int(\$5/1048576) \" MiB\"}"; echo "go.mod modules in the binary: $(go version -m /tmp/gpu-scheduler | grep -cE "^[[:space:]]+dep[[:space:]]")"'
```

<!-- gate: output -->
```text
go build: 133 s on 4 CPUs
peak memory of the build container (limit 3072 MiB), page cache included: 3072 MiB
binary: 77 MiB
go.mod modules in the binary: 114
```

One small plugin brings 114 modules and a 77 MiB binary, because it is a whole
scheduler. Then format, vet, the race detector and staticcheck:

```bash
gorun 'test -z "$(gofmt -l .)" && echo "gofmt: clean"; go vet ./... && echo "go vet: clean"' || bad "gofmt and vet"
gorun 'go test -race -count=1 -v ./internal/... 2>&1 | grep -E "^(=== RUN|--- |PASS|FAIL|ok)" | grep -v "=== RUN"' || bad "tests with -race"
gorun "go run honnef.co/go/tools/cmd/staticcheck@$STATICCHECK_V ./... && echo 'staticcheck: clean'" || bad "staticcheck"
```

<!-- gate: output -->
```text
gofmt: clean
go vet: clean
# ...
--- PASS: TestInFramework (0.00s)
--- PASS: TestScorePrefersNodesInUseThenTightestFit (0.00s)
--- PASS: TestScoreKeepsSmallNodeWhole (0.00s)
--- PASS: TestScoreTies (0.00s)
--- PASS: TestPreScoreSkipsPodsWithoutGPUs (0.00s)
--- PASS: TestFilter (0.00s)
--- PASS: TestQueueingHint (0.00s)
--- PASS: TestVariants (0.00s)
PASS
ok      bookstore.example/scheduler-plugin/internal/gpuwhole    1.185s
# ...
staticcheck: clean
```

The module also ships acceptance checks for a rule that is not written yet
(see [Rebuild it](#rebuild-it)). Those checks failing here is deliberate.

The image is a static binary in an image built `FROM scratch`, running as a
non-root user. The script builds it with `-q` and times the build, so the first
output line below is the script's, not Docker's:

```bash
docker build -t bookstore/gpu-scheduler:lab "$MOD"
docker image ls "$IMG" --format '{{.Repository}}:{{.Tag}} {{.Size}}'; docker image inspect "$IMG" --format 'runs as {{.Config.User}}, entrypoint {{.Config.Entrypoint}}'
```

<!-- gate: output -->
```text
docker build: 151 s
# ...
bookstore/gpu-scheduler:lab 104MB
runs as 65532:65532, entrypoint [/app]
```

### 2. A second scheduler, with its own role and lease

The second scheduler gets its own namespace, ServiceAccount, ClusterRole,
Deployment and leader-election **lease** (the object replicas use to agree on
who is active). The workload namespace comes first:

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: p04-05-gpu
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/enforce-version: latest
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/audit-version: latest
    pod-security.kubernetes.io/warn: restricted
    pod-security.kubernetes.io/warn-version: latest
```

Then the scheduler itself, which is
[`deploy/scheduler.yaml`](../examples/scheduler-plugin/deploy/scheduler.yaml):

```yaml
# The second scheduler: its own namespace, ServiceAccount, role and lease.
# The configuration is the ConfigMap in config.yaml.
apiVersion: v1
kind: Namespace
metadata:
  name: p04-05-sched
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/enforce-version: latest
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/audit-version: latest
    pod-security.kubernetes.io/warn: restricted
    pod-security.kubernetes.io/warn-version: latest
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: gpu-scheduler
  namespace: p04-05-sched
automountServiceAccountToken: false
---
# Far less than system:kube-scheduler, because config.yaml enables few plugins:
# no volumes and no preemption. Enabling one of those needs more rules.
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: p04-05-gpu-scheduler
rules:
  # A scheduler must see every Pod on a node to know what is free.
  - apiGroups: [""]
    resources: [pods]
    verbs: [get, list, watch]
  - apiGroups: [""]
    resources: [nodes, namespaces]
    verbs: [get, list, watch]
  # The scheduler watches these whichever plugins are enabled, and it does not
  # schedule a single Pod until each watch has succeeded.
  - apiGroups: [resource.k8s.io]
    resources: [resourceclaims, resourceslices, deviceclasses, devicetaintrules]
    verbs: [get, list, watch]
  - apiGroups: [storage.k8s.io]
    resources: [csinodes]
    verbs: [get, list, watch]
  # The bind: this is the power to place a Pod on any node.
  - apiGroups: [""]
    resources: [pods/binding]
    verbs: [create]
  - apiGroups: [""]
    resources: [pods/status]
    verbs: [patch, update]
  - apiGroups: ["", events.k8s.io]
    resources: [events]
    verbs: [create, patch, update]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: p04-05-gpu-scheduler
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: p04-05-gpu-scheduler}
subjects:
  - {kind: ServiceAccount, name: gpu-scheduler, namespace: p04-05-sched}
---
# Its own lease, in its own namespace: it never touches kube-scheduler's.
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: gpu-scheduler-lease
  namespace: p04-05-sched
rules:
  - apiGroups: [coordination.k8s.io]
    resources: [leases]
    verbs: [create]
  - apiGroups: [coordination.k8s.io]
    resources: [leases]
    resourceNames: [gpu-scheduler]
    verbs: [get, update]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: gpu-scheduler-lease
  namespace: p04-05-sched
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: Role, name: gpu-scheduler-lease}
subjects:
  - {kind: ServiceAccount, name: gpu-scheduler, namespace: p04-05-sched}
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: gpu-scheduler
  namespace: p04-05-sched
spec:
  replicas: 1
  selector: {matchLabels: {app: gpu-scheduler}}
  template:
    metadata: {labels: {app: gpu-scheduler}}
    spec:
      serviceAccountName: gpu-scheduler
      automountServiceAccountToken: true # it calls the API with its own account
      securityContext:
        runAsNonRoot: true
        runAsUser: 65532
        runAsGroup: 65532
        seccompProfile: {type: RuntimeDefault}
      containers:
        - name: scheduler
          image: bookstore/gpu-scheduler:lab
          args:
            - --config=/etc/gpu-scheduler/config.yaml
            # Do not read kube-system's authentication ConfigMap: only the
            # health paths are served to callers, and they need no identity.
            - --authentication-skip-lookup=true
            - --cert-dir=
            - --v=2
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: [ALL]}
          resources:
            requests: {cpu: 100m, memory: 128Mi}
            limits: {memory: 512Mi}
          # /readyz, not /healthz: it fails until every watch has synced, so a
          # rollout that needs rules the role lacks stops at the first new Pod
          # and the old one keeps scheduling.
          readinessProbe:
            httpGet: {path: /readyz, port: 10259, scheme: HTTPS}
          volumeMounts:
            - {name: config, mountPath: /etc/gpu-scheduler, readOnly: true}
            - {name: tmp, mountPath: /tmp}
      volumes:
        - name: config
          configMap: {name: gpu-scheduler}
        - name: tmp
          emptyDir: {}
```

Three choices in it are not obvious.

- **`/readyz` for readiness.** It includes informer sync
  ([server.go][server-src]). A new Pod that may not list something it watches
  stays unready, so a bad rollout stops and the old Pod keeps scheduling.
- **`--authentication-skip-lookup` and `--cert-dir=`.** The first avoids
  reading a ConfigMap in `kube-system`, which would need another role there.
  The second states kube-scheduler's default, an empty directory: the serving
  certificate is made in memory, so nothing is written to the read-only root
  filesystem.
- **The token is mounted** on this Pod only, because it calls the API, and it
  has its own ServiceAccount. The
  [baseline](../01-core-workloads/01-pods.md) turns it off everywhere else.

The configuration is
[`deploy/config.yaml`](../examples/scheduler-plugin/deploy/config.yaml). It
disables everything and names the plugins these Pods need, which is why the
role can be small: no volume plugins, no inter-Pod affinity or spread, no
preemption.

```yaml
apiVersion: v1
kind: ConfigMap
metadata:
  name: gpu-scheduler
  namespace: p04-05-sched
data:
  config.yaml: |
    apiVersion: kubescheduler.config.k8s.io/v1
    kind: KubeSchedulerConfiguration
    leaderElection:
      leaderElect: true
      resourceNamespace: p04-05-sched
      resourceName: gpu-scheduler
    profiles:
      - schedulerName: gpu-scheduler
        plugins:
          # Start from nothing, then name what these Pods need. This profile
          # ignores volumes, inter-Pod affinity and spread constraints.
          multiPoint:
            disabled: [{name: "*"}]
            enabled:
              - {name: PrioritySort}
              - {name: SchedulingGates}
              - {name: NodeName}
              - {name: NodeUnschedulable}
              - {name: TaintToleration}
              - {name: NodeAffinity}
              - {name: NodeResourcesFit}
              - {name: DefaultBinder}
              - {name: GPUWholeNode}
          # One score only, so nothing else outvotes the plugin.
          score:
            disabled: [{name: "*"}]
            enabled: [{name: GPUWholeNode, weight: 1}]
```

The third file is the admission policy that step 4 uses:

```yaml
# spec.schedulerName is a free field: anyone who may create a Pod may choose a
# scheduler, and RBAC cannot restrict a field. This policy keeps the gpu-*
# schedulers to one namespace.
apiVersion: admissionregistration.k8s.io/v1
kind: ValidatingAdmissionPolicy
metadata:
  name: p04-05-gpu-scheduler-namespace
spec:
  failurePolicy: Fail
  matchConstraints:
    resourceRules:
      - apiGroups: [""]
        apiVersions: [v1]
        operations: [CREATE]
        resources: [pods]
  validations:
    - expression: "!object.spec.schedulerName.startsWith('gpu-') || request.namespace == 'p04-05-gpu'"
      message: "the gpu-* schedulers serve namespace p04-05-gpu only"
---
apiVersion: admissionregistration.k8s.io/v1
kind: ValidatingAdmissionPolicyBinding
metadata:
  name: p04-05-gpu-scheduler-namespace
spec:
  policyName: p04-05-gpu-scheduler-namespace
  validationActions: [Deny]
```

The script first loads the image into the node:
`kind load docker-image bookstore/gpu-scheduler:lab --name p04-05-sched`.

```bash
kubectl apply -f "$MOD/deploy/scheduler.yaml"
kubectl apply -f "$MOD/deploy/config.yaml"
kubectl apply -f "$MOD/deploy/policy.yaml"
```

<!-- gate: output -->
```text
namespace/p04-05-sched created
serviceaccount/gpu-scheduler created
clusterrole.rbac.authorization.k8s.io/p04-05-gpu-scheduler created
clusterrolebinding.rbac.authorization.k8s.io/p04-05-gpu-scheduler created
role.rbac.authorization.k8s.io/gpu-scheduler-lease created
rolebinding.rbac.authorization.k8s.io/gpu-scheduler-lease created
deployment.apps/gpu-scheduler created
configmap/gpu-scheduler created
validatingadmissionpolicy.admissionregistration.k8s.io/p04-05-gpu-scheduler-namespace created
validatingadmissionpolicybinding.admissionregistration.k8s.io/p04-05-gpu-scheduler-namespace created

```

The lab also adds one argument, `--vmodule=schedule_one=10`, so that step 5
can read scores from the log:

```bash
kubectl -n p04-05-sched patch deploy gpu-scheduler --type=json -p '[{"op":"add","path":"/spec/template/spec/containers/0/args/-","value":"--vmodule=schedule_one=10"}]'
```

It then makes a fake node and one Pod. The
script generates both, and here they are in full:

```yaml
apiVersion: v1
kind: Node
metadata:
  name: probe-1
  annotations: {node.alpha.kubernetes.io/ttl: "0", kwok.x-k8s.io/node: fake}
  labels: {type: kwok, group: "probe", size: "1", kubernetes.io/hostname: probe-1, kubernetes.io/os: linux, kubernetes.io/arch: amd64, gpu.bookstore.example/burn-in: passed}
spec:
  taints: [{key: kwok.x-k8s.io/node, value: fake, effect: NoSchedule}]
status:
  capacity: {cpu: "5", memory: 36Gi, pods: "110", nvidia.com/gpu: "1"}
  allocatable: {cpu: "5", memory: 36Gi, pods: "110", nvidia.com/gpu: "1"}
  nodeInfo: {architecture: amd64, operatingSystem: linux, kubeletVersion: fake-v1.37.0}
```

```yaml
apiVersion: v1
kind: Pod
metadata: {name: probe-1, namespace: p04-05-gpu, labels: {app: "probe"}}
spec:
  schedulerName: gpu-scheduler
  automountServiceAccountToken: false
  securityContext: {runAsNonRoot: true, runAsUser: 65532, runAsGroup: 65532, seccompProfile: {type: RuntimeDefault}}
  nodeSelector: {group: probe}
  tolerations: [{key: kwok.x-k8s.io/node, operator: Exists, effect: NoSchedule}]
  containers:
    - name: app
      image: registry.k8s.io/pause@sha256:ee6521f290b2168b6e0935a181d4cff9be1ac3f505666ef0e3c98fae8199917a # 3.10
      securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: [ALL]}}
      resources: {requests: {cpu: "4", memory: 32Gi}, limits: {memory: 32Gi, nvidia.com/gpu: 1}}
      volumeMounts: [{name: tmp, mountPath: /tmp}]
  volumes: [{name: tmp, emptyDir: {}}]
```

Every lab Pod has this shape. They differ in name, `schedulerName`, GPU count
(with 4 CPU and 32 GiB per GPU), `nodeSelector` and in two cases one extra
line. The fake nodes differ in name, size and labels. The script's `pod()` and
`node()` functions write them all. A fake node has no kubelet, so "Running"
here means the scheduler bound the Pod, nothing more.

The helper `slog` prints the second scheduler's log:

```bash
slog() { kubectl -n p04-05-sched logs deploy/gpu-scheduler --tail=-1 2>&1; }
```

```bash
kubectl -n p04-05-gpu get pod probe-1 -o custom-columns=POD:.metadata.name,SCHEDULER:.spec.schedulerName,NODE:.spec.nodeName
slog | grep -c 'is forbidden'
kubectl -n p04-05-sched get lease gpu-scheduler -o jsonpath='{.metadata.namespace}/{.metadata.name} held by {.spec.holderIdentity}{"\n"}' | cut -c1-90
kubectl -n kube-system get lease kube-scheduler -o jsonpath='{.metadata.namespace}/{.metadata.name} held by {.spec.holderIdentity}{"\n"}' | cut -c1-90
```

<!-- gate: output -->
```text
POD       SCHEDULER       NODE
probe-1   gpu-scheduler   probe-1
0
p04-05-sched/gpu-scheduler held by gpu-scheduler-955d9546d-scjf6_7ad27654-a313-4a10-8fee-c
kube-system/kube-scheduler held by p04-05-sched-control-plane_79bd1f48-9403-4b60-9f24-3d96
```

The Pod was bound, nothing was refused, and each scheduler holds its own
lease.

### 3. A role that was too small (deliberate)

The requeue experiment in step 6 needs extra profiles. Apply them as one
ConfigMap: `gpu-mostallocated` and `gpu-ratio` for comparison, and three
profiles that run the same Filter with a different, wrong registration. Each
comparison profile enables one score plugin only, so nothing else outvotes it.

```yaml
apiVersion: v1
kind: ConfigMap
metadata:
  name: gpu-scheduler
  namespace: p04-05-sched
data:
  config.yaml: |
    apiVersion: kubescheduler.config.k8s.io/v1
    kind: KubeSchedulerConfiguration
    leaderElection:
      leaderElect: true
      resourceNamespace: p04-05-sched
      resourceName: gpu-scheduler
    profiles:
      - schedulerName: gpu-scheduler
        plugins:
          # Start from nothing, then name what these Pods need. This profile
          # ignores volumes, inter-Pod affinity and spread constraints.
          multiPoint:
            disabled: [{name: "*"}]
            enabled:
              - {name: PrioritySort}
              - {name: SchedulingGates}
              - {name: NodeName}
              - {name: NodeUnschedulable}
              - {name: TaintToleration}
              - {name: NodeAffinity}
              - {name: NodeResourcesFit}
              - {name: DefaultBinder}
              - {name: GPUWholeNode}
          # One score only, so nothing else outvotes the plugin.
          score:
            disabled: [{name: "*"}]
            enabled: [{name: GPUWholeNode, weight: 1}]
      - schedulerName: gpu-mostallocated
        plugins:
          multiPoint:
            disabled: [{name: "*"}]
            enabled: [{name: PrioritySort}, {name: SchedulingGates}, {name: NodeName}, {name: NodeUnschedulable}, {name: TaintToleration}, {name: NodeAffinity}, {name: NodeResourcesFit}, {name: DefaultBinder}, {name: GPUWholeNode}]
          score:
            disabled: [{name: "*"}]
            enabled: [{name: NodeResourcesFit, weight: 1}]
        pluginConfig: [{name: NodeResourcesFit, args: {scoringStrategy: {type: MostAllocated, resources: [{name: nvidia.com/gpu, weight: 1}]}}}]
      - schedulerName: gpu-ratio
        plugins:
          multiPoint:
            disabled: [{name: "*"}]
            enabled: [{name: PrioritySort}, {name: SchedulingGates}, {name: NodeName}, {name: NodeUnschedulable}, {name: TaintToleration}, {name: NodeAffinity}, {name: NodeResourcesFit}, {name: DefaultBinder}, {name: GPUWholeNode}]
          score:
            disabled: [{name: "*"}]
            enabled: [{name: NodeResourcesFit, weight: 1}]
        pluginConfig: [{name: NodeResourcesFit, args: {scoringStrategy: {type: RequestedToCapacityRatio, resources: [{name: nvidia.com/gpu, weight: 1}], requestedToCapacityRatio: {shape: [{utilization: 0, score: 0}, {utilization: 50, score: 2}, {utilization: 100, score: 10}]}}}}]
      - schedulerName: gpu-noevents
        plugins:
          multiPoint:
            disabled: [{name: "*"}]
            enabled: [{name: PrioritySort}, {name: SchedulingGates}, {name: NodeName}, {name: NodeUnschedulable}, {name: TaintToleration}, {name: NodeAffinity}, {name: NodeResourcesFit}, {name: DefaultBinder}, {name: GPUWholeNodeNoEvents}]
          score:
            disabled: [{name: "*"}]
            enabled: []
      - schedulerName: gpu-skips
        plugins:
          multiPoint:
            disabled: [{name: "*"}]
            enabled: [{name: PrioritySort}, {name: SchedulingGates}, {name: NodeName}, {name: NodeUnschedulable}, {name: TaintToleration}, {name: NodeAffinity}, {name: NodeResourcesFit}, {name: DefaultBinder}, {name: GPUWholeNodeSkips}]
          score:
            disabled: [{name: "*"}]
            enabled: []
      - schedulerName: gpu-nointerface
        plugins:
          multiPoint:
            disabled: [{name: "*"}]
            enabled: [{name: PrioritySort}, {name: SchedulingGates}, {name: NodeName}, {name: NodeUnschedulable}, {name: TaintToleration}, {name: NodeAffinity}, {name: NodeResourcesFit}, {name: DefaultBinder}, {name: GPUWholeNodeNoInterface}]
          score:
            disabled: [{name: "*"}]
            enabled: []
```

The scheduler reads its configuration at start, so restart it:

```bash
kubectl apply -f "$work/lab-config.yaml"
kubectl -n p04-05-sched rollout restart deploy/gpu-scheduler
kubectl -n p04-05-sched rollout status deploy/gpu-scheduler --timeout=60s
```

<!-- gate: output -->
```text
configmap/gpu-scheduler configured
deployment.apps/gpu-scheduler restarted
Waiting for deployment "gpu-scheduler" rollout to finish: 1 old replicas are pending termination...
error: timed out waiting for the condition
```

The rollout is stuck. `forbidden` counts the watches the API server refused in
one Pod's log:

```bash
# the watches the API server refused, counted per type
forbidden() { kubectl -n p04-05-sched logs "${1:-deploy/gpu-scheduler}" --tail=-1 | grep 'is forbidden' | grep -o 'failed to list \*[^:]*' | sort | uniq -c; }
new=$(kubectl -n p04-05-sched get pods --sort-by=.metadata.creationTimestamp -o name | tail -1)
```

```bash
kubectl -n p04-05-sched get pods
forbidden "$new"
```

<!-- gate: output -->
```text
NAME                            READY   STATUS    RESTARTS   AGE
gpu-scheduler-955d9546d-scjf6   1/1     Running   0          65s
gpu-scheduler-f4b45f59b-8gb2m   0/1     Running   0          60s
      6 failed to list *v1.CSIDriver
      6 failed to list *v1.CSIStorageCapacity
      6 failed to list *v1.PersistentVolume
      6 failed to list *v1.PersistentVolumeClaim
      6 failed to list *v1.StorageClass
```

The new Pod is unready and the old one still serves. A new Pod proves it:

```bash
kubectl -n p04-05-gpu get pod probe-2 -o custom-columns=POD:.metadata.name,NODE:.spec.nodeName
```

<!-- gate: output -->
```text
POD       NODE
probe-2   probe-1
```

Five resource types appeared that no enabled plugin reads. The cause is the
profile whose plugin does not implement `EnqueueExtensions`. The framework
cannot know which events such a plugin cares about, so it registers nearly all
of them ([framework.go][fw-src]), and the scheduler then watches those resource
types too.
That attribution comes from the source. The lab added all the extra profiles
at once, so the run does not isolate it.

To go on, the lab grants the watches. This role exists for the experiment. In
production, implement the interface and do not grant it.

```yaml
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata: {name: p04-05-lab-watch-all}
rules:
  - {apiGroups: [""], resources: [persistentvolumes, persistentvolumeclaims], verbs: [get, list, watch]}
  - {apiGroups: [storage.k8s.io], resources: [storageclasses, csidrivers, csistoragecapacities], verbs: [get, list, watch]}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata: {name: p04-05-lab-watch-all}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: p04-05-lab-watch-all}
subjects:
  - {kind: ServiceAccount, name: gpu-scheduler, namespace: p04-05-sched}
```

```bash
kubectl apply -f "$work/watch-all.yaml"
```

<!-- gate: output -->
```text
clusterrole.rbac.authorization.k8s.io/p04-05-lab-watch-all created
clusterrolebinding.rbac.authorization.k8s.io/p04-05-lab-watch-all created
```

No restart is needed: the refused watches retry. Then:

```bash
kubectl -n p04-05-gpu get pod probe-3 -o custom-columns=POD:.metadata.name,NODE:.spec.nodeName
slog | grep -c 'is forbidden'
```

<!-- gate: output -->
```text
POD       NODE
probe-3   probe-1
30
```

The 30 is the earlier refusals still in the log: six each for the five
types.

#### Compare the role with kube-scheduler's

```bash
rules() { kubectl get clusterrole "$@" -o json | python3 -I -c '
import json,sys
d=json.load(sys.stdin); roles=d.get("items",[d])
pairs={(g,r,v) for c in roles for x in c["rules"] for g in x.get("apiGroups",[""]) for r in x.get("resources",[]) for v in x["verbs"]}
print(len(pairs),"(group, resource, verb) permissions")'; }
cani() { local who=$1 v; shift; for v in "$@"; do printf '%-34s %s\n' "$v" "$(kubectl auth can-i $v --as="$who" -A 2>/dev/null)"; done; }
```

```bash
printf 'system:kube-scheduler and system:volume-scheduler: '; rules system:kube-scheduler system:volume-scheduler
printf 'p04-05-gpu-scheduler: '; rules p04-05-gpu-scheduler
```

<!-- gate: output -->
```text
system:kube-scheduler and system:volume-scheduler: 102 (group, resource, verb) permissions
p04-05-gpu-scheduler: 33 (group, resource, verb) permissions
```

```bash
cani system:serviceaccount:p04-05-sched:gpu-scheduler "create pods --subresource=binding" "delete pods" "create pods" "get secrets"
cani system:kube-scheduler "create pods --subresource=binding" "delete pods"
```

<!-- gate: output -->
```text
create pods --subresource=binding  yes
delete pods                        no
create pods                        no
get secrets                        no
# ...
create pods --subresource=binding  yes
delete pods                        yes
```

33 is still more than the profile suggests. The scheduler starts its Dynamic
Resource Allocation informers and a CSINode lister whatever plugins are
enabled ([scheduler.go][sched-go]), and schedules nothing until they sync.

The Kubernetes task for running a second scheduler binds its ServiceAccount to
`system:kube-scheduler` and `system:volume-scheduler`, and adds a RoleBinding
in `kube-system` for the authentication ConfigMap
([multiple schedulers][multi]). That is 102 permissions, `delete pods` among
them for preemption. A scheduler that does not preempt does not need it.

Neither role limits the one dangerous verb. `create` on `pods/binding`
cluster-wide means this identity can bind any unscheduled Pod to any node.
Protect its ServiceAccount like a controller's: nobody else runs in that
namespace, and nobody else may create Pods in it.

### 4. Who may name it

`spec.schedulerName` is a field of the Pod. RBAC grants verbs on resources and
cannot restrict the value of a field ([RBAC][rbac]), so anyone who may create
a Pod may ask for the GPU scheduler. The policy above denies a `gpu-*` name
outside `p04-05-gpu` ([ValidatingAdmissionPolicy][vap]). The lab writes the
probe Pod's shape as `job.yaml` (named `job-0`, one GPU, `group: none`) and a
copy in namespace `p04-05-other`, which is labelled like `p04-05-gpu`:

```bash
sed "s/namespace: p04-05-gpu/namespace: p04-05-other/" "$work/job.yaml" >"$work/job-other.yaml"
```

The first apply below is a deliberate denial:

```bash
kubectl apply -f "$work/job-other.yaml"
```

<!-- gate: output -->
```text
The pods "job-0" is invalid: : ValidatingAdmissionPolicy 'p04-05-gpu-scheduler-namespace' with binding 'p04-05-gpu-scheduler-namespace' denied request: the gpu-* schedulers serve namespace p04-05-gpu only
# ...
check: p04-05-other has no Pod: ok
```

```bash
kubectl apply --dry-run=server -f "$work/job.yaml"
```

<!-- gate: output -->
```text
pod/job-0 created (server dry run)
```

The policy checks CREATE only. That is enough for this field, because a Pod
update may change only a few fields and `schedulerName` is not one of them
([Pod update][podupdate]). The policy limits who uses the scheduler. It does
not make a Pod use it, and it says nothing about `nodeName`.

### 5. The same Pods through four schedulers

Four profiles get the same Pods: `default-scheduler`, `gpu-mostallocated`,
`gpu-ratio` and `gpu-scheduler`. Each GPU in a request comes with 4 CPU and
32 GiB. The default profile does not score GPUs at all. Every fake node in
these steps has passed burn-in.

Each result line shows GPUs used over GPUs on each node, then how many
whole-node Pods could still be placed.

**A uniform fleet:** six 8-GPU nodes, twenty 2-GPU Pods, then three Pods of
8 GPUs.

<!-- gate: output -->
```text
default-scheduler: uni-1=8/8 uni-2=8/8 uni-3=6/8 uni-4=6/8 uni-5=6/8 uni-6=6/8 
default-scheduler: whole 8-GPU Pods that then ran: 0 of 3
gpu-mostallocated: uni-1=8/8 uni-2=8/8 uni-3=8/8 uni-4=8/8 uni-5=8/8 uni-6=0/8 
gpu-mostallocated: whole 8-GPU Pods that then ran: 1 of 3
gpu-ratio: uni-1=8/8 uni-2=8/8 uni-3=8/8 uni-4=8/8 uni-5=8/8 uni-6=0/8 
gpu-ratio: whole 8-GPU Pods that then ran: 1 of 3
gpu-scheduler: uni-1=8/8 uni-2=8/8 uni-3=8/8 uni-4=8/8 uni-5=0/8 uni-6=8/8 
gpu-scheduler: whole 8-GPU Pods that then ran: 1 of 3
check: uniform fleet: the plugin leaves a whole node: ok
```

The default profile spreads and leaves no node whole. Each of the three
packing profiles leaves one node empty, so they tie at one.

**Mixed sizes from empty:** three 8-GPU and four 4-GPU nodes, six 2-GPU Pods,
then four Pods of 4 GPUs and three of 8. The two kinds are requested one after
the other, each with a selector for its node size.

<!-- gate: output -->
```text
default-scheduler: mix4-1=2/4 mix4-2=2/4 mix4-3=0/4 mix4-4=2/4 mix8-1=2/8 mix8-2=2/8 mix8-3=2/8 
default-scheduler: then ran: 1 of 4 whole 4-GPU Pods, 0 of 3 whole 8-GPU Pods
gpu-mostallocated: mix4-1=4/4 mix4-2=4/4 mix4-3=4/4 mix4-4=0/4 mix8-1=0/8 mix8-2=0/8 mix8-3=0/8 
gpu-mostallocated: then ran: 1 of 4 whole 4-GPU Pods, 3 of 3 whole 8-GPU Pods
gpu-ratio: mix4-1=4/4 mix4-2=4/4 mix4-3=0/4 mix4-4=4/4 mix8-1=0/8 mix8-2=0/8 mix8-3=0/8 
gpu-ratio: then ran: 1 of 4 whole 4-GPU Pods, 3 of 3 whole 8-GPU Pods
gpu-scheduler: mix4-1=4/4 mix4-2=0/4 mix4-3=4/4 mix4-4=4/4 mix8-1=0/8 mix8-2=0/8 mix8-3=0/8 
gpu-scheduler: then ran: 1 of 4 whole 4-GPU Pods, 3 of 3 whole 8-GPU Pods
```

Again the three packing profiles give identical counts. They fill small nodes
first, which keeps every 8-GPU node free.

**One resident:** the same mixed fleet, but a 1-GPU Pod already runs on
`mix8-1` (bound with `nodeName`). Then three 2-GPU Pods, then the whole-node
requests. Three trials each:

<!-- gate: output -->
```text
default-scheduler: mix4-1=0/4 mix4-2=0/4 mix4-3=0/4 mix4-4=0/4 mix8-1=3/8 mix8-2=2/8 mix8-3=2/8 
default-scheduler trial 1: then ran: 4 of 4 whole 4-GPU Pods, 0 of 3 whole 8-GPU Pods
default-scheduler trial 2: then ran: 4 of 4 whole 4-GPU Pods, 0 of 3 whole 8-GPU Pods
default-scheduler trial 3: then ran: 4 of 4 whole 4-GPU Pods, 0 of 3 whole 8-GPU Pods
gpu-mostallocated: mix4-1=4/4 mix4-2=0/4 mix4-3=2/4 mix4-4=0/4 mix8-1=1/8 mix8-2=0/8 mix8-3=0/8 
gpu-mostallocated trial 1: then ran: 2 of 4 whole 4-GPU Pods, 2 of 3 whole 8-GPU Pods
check: MostAllocated breaks two small nodes: ok
gpu-mostallocated trial 2: then ran: 2 of 4 whole 4-GPU Pods, 2 of 3 whole 8-GPU Pods
check: MostAllocated breaks two small nodes: ok
gpu-mostallocated trial 3: then ran: 2 of 4 whole 4-GPU Pods, 2 of 3 whole 8-GPU Pods
check: MostAllocated breaks two small nodes: ok
gpu-ratio: mix4-1=4/4 mix4-2=0/4 mix4-3=2/4 mix4-4=0/4 mix8-1=1/8 mix8-2=0/8 mix8-3=0/8 
gpu-ratio trial 1: then ran: 2 of 4 whole 4-GPU Pods, 2 of 3 whole 8-GPU Pods
gpu-ratio trial 2: then ran: 2 of 4 whole 4-GPU Pods, 2 of 3 whole 8-GPU Pods
gpu-ratio trial 3: then ran: 2 of 4 whole 4-GPU Pods, 2 of 3 whole 8-GPU Pods
gpu-scheduler: mix4-1=0/4 mix4-2=0/4 mix4-3=0/4 mix4-4=0/4 mix8-1=7/8 mix8-2=0/8 mix8-3=0/8 
gpu-scheduler trial 1: then ran: 4 of 4 whole 4-GPU Pods, 2 of 3 whole 8-GPU Pods
check: with a resident Pod, the plugin keeps all four small nodes whole: ok
gpu-scheduler trial 2: then ran: 4 of 4 whole 4-GPU Pods, 2 of 3 whole 8-GPU Pods
check: with a resident Pod, the plugin keeps all four small nodes whole: ok
gpu-scheduler trial 3: then ran: 4 of 4 whole 4-GPU Pods, 2 of 3 whole 8-GPU Pods
check: with a resident Pod, the plugin keeps all four small nodes whole: ok
```

This is where they part. The plugin sends all three Pods to `mix8-1`, the node
already in use, and all four 4-GPU nodes stay whole. `MostAllocated` and the
ratio curve break two of them.

Read the result for what it is. The default profile also kept all four small
nodes whole, because spreading happened to use only 8-GPU nodes. If you only
ever ask for whole 4-GPU nodes, plain spreading does as well as the plugin
here. The plugin is the only one that kept both kinds of request at their
best: four of the small and two of the large. Two workloads gave identical
counts for the packing profiles, one differs, and that is all the lab claims.

The scores for the first 2-GPU Pod of the last experiment show why:

```bash
slog | grep -E 'Calculated node.s final score.*score-(most|whole)' | sed -E 's/^.*score for pod" pod="p04-05-gpu\///; s/"//g' | sort
```

<!-- gate: output -->
```text
score-most node=mix4-1 score=50
score-most node=mix4-2 score=50
score-most node=mix4-3 score=50
score-most node=mix4-4 score=50
score-most node=mix8-1 score=37
score-most node=mix8-2 score=25
score-most node=mix8-3 score=25
score-whole node=mix4-1 score=40
score-whole node=mix4-2 score=40
score-whole node=mix4-3 score=40
score-whole node=mix4-4 score=40
score-whole node=mix8-1 score=100
score-whole node=mix8-2 score=0
score-whole node=mix8-3 score=0
```

`MostAllocated` scores the fraction in use after placement, per resource
([most_allocated.go][most-src]). An empty 4-GPU node would be half full (50)
and the 8-GPU node in use would be 3 of 8 (37), so the empty node wins. The
plugin ranks `mix8-1` at 100, the empty small nodes at 40 and the empty large
ones at 0. The ratio profile also ranks by utilization, only through a curve.
From reading its source, a curve over one resource cannot tell an untouched
node from a used one at the same fraction.

### 6. A Pod that waits for a label (deliberate)

Now the mistake every plugin author can make. Four Pods each select one fake
8-GPU node that has not passed burn-in, and each names a profile that
registers the same Filter differently.

| Scheduler | Registration |
|---|---|
| `gpu-scheduler` | Node add and label change, with a correct hint |
| `gpu-nointerface` | does not implement `EnqueueExtensions` |
| `gpu-noevents` | implements it and returns no events |
| `gpu-skips` | right events, hint skips any node that already existed |

Before reading on, predict how long each Pod takes to be scheduled after the
label is added.

This is the correct registration, from
[`requeue.go`](../examples/scheduler-plugin/internal/gpuwhole/requeue.go):

```go
// EventsToRegister names the cluster events that can change what Filter said.
// A Pod this plugin rejected waits until one of them arrives and the hint says
// Queue (or until the scheduler's five-minute flush).
//
// Filter reads node labels, so a new node and a changed label both matter. Pods
// leaving a node do not: Filter never looks at them.
func (p *Plugin) EventsToRegister(context.Context) ([]fwk.ClusterEventWithHint, error) {
	return []fwk.ClusterEventWithHint{{
		Event:          fwk.ClusterEvent{Resource: fwk.Node, ActionType: fwk.Add | fwk.UpdateNodeLabel},
		QueueingHintFn: p.afterNodeChange,
	}}, nil
}
```

```go
// afterNodeChange says Queue only when the change turns a "no" into a "yes"
// for this Pod. oldObj is nil when the node was added.
func (*Plugin) afterNodeChange(logger klog.Logger, pod *v1.Pod, oldObj, newObj any) (fwk.QueueingHint, error) {
	node, ok := newObj.(*v1.Node)
	if !ok {
		// Returning Queue with the error errs towards one wasted attempt
		// rather than a Pod that nothing wakes.
		return fwk.Queue, errNotNode
	}
	if admit(pod, node) != "" {
		return fwk.QueueSkip, nil
	}
	if old, ok := oldObj.(*v1.Node); ok && old != nil && admit(pod, old) == "" {
		return fwk.QueueSkip, nil // it was already acceptable: not news
	}
	logger.V(4).Info("node became acceptable", "pod", klog.KObj(pod), "node", klog.KObj(node))
	return fwk.Queue, nil
}
```

The hint says `Queue` only when the change turns a "no" into a "yes" for this
Pod. It returns `Queue` on an unexpected object, because one wasted attempt is
cheaper than a Pod that nothing wakes. These are the two broken ones, from
[`variants.go`](../examples/scheduler-plugin/internal/gpuwhole/variants.go):

```go
type noEvents struct{ *Plugin }

func (noEvents) Name() string { return NameNoEvents }

func (noEvents) EventsToRegister(context.Context) ([]fwk.ClusterEventWithHint, error) {
	return nil, nil
}

type skips struct{ *Plugin }

func (skips) Name() string { return NameSkips }

func (s skips) EventsToRegister(ctx context.Context) ([]fwk.ClusterEventWithHint, error) {
	events, err := s.Plugin.EventsToRegister(ctx)
	for i := range events {
		events[i].QueueingHintFn = onlyNewNodes
	}
	return events, err
}

// onlyNewNodes is a plausible mistake: it assumes capacity only ever arrives as
// a new node, and so skips the label update that the Pod is waiting for.
func onlyNewNodes(_ klog.Logger, _ *v1.Pod, oldObj, _ any) (fwk.QueueingHint, error) {
	if oldObj != nil {
		return fwk.QueueSkip, nil
	}
	return fwk.Queue, nil
}
```

The lab creates the four nodes and Pods, waits for each Pod to be refused,
waits 20 s more so that backoff is over, and labels all four nodes at once.

```bash
kubectl -n p04-05-gpu get pods -o custom-columns=POD:.metadata.name,SCHEDULER:.spec.schedulerName,PHASE:.status.phase
kubectl -n p04-05-gpu get pod r-scheduler -o jsonpath='{.status.conditions[?(@.type=="PodScheduled")].message}{"\n"}' | cut -c1-200
```

<!-- gate: output -->
```text
POD             SCHEDULER         PHASE
r-noevents      gpu-noevents      Pending
r-nointerface   gpu-nointerface   Pending
r-scheduler     gpu-scheduler     Pending
r-skips         gpu-skips         Pending
0/5 nodes are available: 1 node has not passed GPU burn-in, 4 node(s) didn't match Pod's node affinity/selector.
```

```bash
kubectl label node rq-scheduler rq-noevents rq-skips rq-nointerface gpu.bookstore.example/burn-in=passed
```

<!-- gate: output -->
```text
node/rq-scheduler labeled
node/rq-noevents labeled
node/rq-skips labeled
node/rq-nointerface labeled
# ...
r-scheduler: scheduled 0 s after the label
r-nointerface: scheduled 0 s after the label
r-noevents: scheduled 294 s after the label
r-skips: scheduled 294 s after the label
```

Two woke at once and two took 294 s. That delay is not a retry that the plugin
asked for. The scheduler moves any Pod that has sat unschedulable for more
than 5 minutes back to a queue, as a safety net
(`DefaultPodMaxInUnschedulablePodsDuration`, [scheduling queue][queue-src]).
The clock starts at the Pod's last attempt, not at the label, and the queue is
swept every 30 s. These Pods had been parked for over 20 s when the label
arrived, so 294 s is this run's figure. After a fix, the wait can be anything
up to about five and a half minutes.

The result is narrower than the usual warning. Leaving the interface out did
**not** strand the Pod: the framework then wakes it on every event. You pay in
watches and RBAC (step 3) and in wasted attempts. What strands a Pod is
implementing the interface **wrongly**: no events, or a hint that says
`QueueSkip` for the change the Pod is waiting for. A plugin that returns no
events tells the scheduler that no cluster event can move the Pod
([scheduler.go][sched-go]).

So test the hint like the Filter: a table of old and new objects, with the
expected answer for each. The table must take the hint from what
`EventsToRegister` returns, so the event list is tested too.
[Chapter 04.04][p-hints] covers how hints are used by the queue.

### 7. Two schedulers, one pool

The default scheduler and `gpu-scheduler` now fill the same two 8-GPU nodes at
the same moment, 16 one-GPU Pods each: 32 Pods for 16 GPUs.

<!-- gate: output -->
```text
trial 1: race-1=8/8 race-2=8/8  default-scheduler placed 8 of 16, gpu-scheduler placed 8 of 16
trial 2: race-1=8/8 race-2=8/8  default-scheduler placed 8 of 16, gpu-scheduler placed 8 of 16
trial 3: race-1=8/8 race-2=9/8  default-scheduler placed 8 of 16, gpu-scheduler placed 9 of 16
```

In trial 3 the two placed 17 Pods on 16 GPUs: `race-2` holds 9 of 8. Each
scheduler keeps its own view of what is used and learns of the other's binding
only from a watch event, after the fact. The API server does not check node
capacity on a binding.

Three trials are not a frequency. Other recordings of this step, not kept
in the repository, showed one over-commit in three trials or none. Take from it
that the race can happen, not how often. KWOK has no kubelet, so the extra Pod
stayed bound. On a real node the kubelet rejects a Pod that no longer fits,
with a reason such as `OutOfcpu` or `OutOf<resource>`
([predicate.go][kubelet-pred]).

Avoid the race by design:

- give each scheduler its own nodes, with a taint that only its Pods tolerate
  and a selector that keeps them there, or
- run one scheduler with several profiles, which share one cache and one queue
  (the three `gpu-*` profiles in step 5 are one process; `default-scheduler`
  is another).

The count of refused watches in the log is still the 30 from step 3, so there
has been none since the lab role was bound:

```bash
slog | grep -ci forbidden
```

<!-- gate: output -->
```text
30
```

## Rebuild it

Add one rule to the plugin, without reading the answer.

A node labelled `gpu.bookstore.example/reserved-for=<namespace>` accepts GPU
Pods of that namespace only. A Pod it turned away must wake when the
reservation is removed or handed to the Pod's namespace, and must not wake for
a change that does not help it. Edit
[`plugin.go`](../examples/scheduler-plugin/internal/gpuwhole/plugin.go).

The checks are in `rebuild/check.sh`. As shipped they fail three cases:

```bash
gorun 'bash rebuild/check.sh 2>&1 | grep -E "^\s+reservation|^(--- FAIL|FAIL|ok|rebuild)"; echo "exit=${PIPESTATUS[0]}"'
```

<!-- gate: output -->
```text
--- FAIL: TestReservationFilter (0.00s)
    reservation_rebuild_test.go:40: reserved for another namespace: got , want success=false
--- FAIL: TestReservationHint (0.00s)
    reservation_rebuild_test.go:59: reservation removed: got QueueSkip, <nil>; want Queue
    reservation_rebuild_test.go:59: handed to the Pod's namespace: got QueueSkip, <nil>; want Queue
FAIL
FAIL    bookstore.example/scheduler-plugin/internal/gpuwhole    0.029s
FAIL
exit=1
```

The answer is sealed in `rebuild/answer/reservation.patch.b64`, base64 so that
you do not read it by accident. The lab applies it to a copy and the checks
pass:

```bash
gorun 'cp -r /src /tmp/copy; cd /tmp/copy; base64 -d rebuild/answer/reservation.patch.b64 | git apply; bash rebuild/check.sh; echo "exit=$?"'
```

<!-- gate: output -->
```text
ok      bookstore.example/scheduler-plugin/internal/gpuwhole    0.028s
ok      bookstore.example/scheduler-plugin/internal/gpuwhole    0.029s
rebuild: PASS
exit=0
```

When you have written yours, notice that the hint needs no logic of its own.
It calls the same `admit` function as the Filter.

## Hands-on: gang scheduling

### 8. Two gangs, half each

Two gangs of six one-GPU Pods share two 4-GPU nodes, eight GPUs in all. One
gang fits, two do not. The Pods are created alternately, `a-1`, `b-1`, `a-2`
and so on, all for the default scheduler. The failure is deliberate.

```bash
k() { kubectl -n p04-05-gpu "$@"; }
placed() { k get pods -l app="$1" -o jsonpath='{range .items[*]}{.spec.nodeName}{"\n"}{end}' | grep -c .; }
gang_count() { echo "gang $1: $(placed "$1") of $(k get pods -l app="$1" -o name | grep -c .) Pods on a node"; }
```

```bash
gang_count a; gang_count b
```

<!-- gate: output -->
```text
gang a: 4 of 6 Pods on a node
gang b: 4 of 6 Pods on a node
```

Each gang holds four GPUs and waits for two more. Nothing errors, and the GPUs
are paid for while both jobs stand still.

The same cluster has neither the API nor the field. These are the two objects
the lab tries. The `PodGroup` is `pg.yaml`:

```yaml
apiVersion: scheduling.k8s.io/v1beta1
kind: PodGroup
metadata: {name: gang-a, namespace: p04-05-gpu}
spec:
  schedulingPolicy: {gang: {minCount: 6}}
```

and `sg.yaml` is a Pod that names it:

```yaml
apiVersion: v1
kind: Pod
metadata: {name: s-1, namespace: p04-05-gpu, labels: {app: "s"}}
spec:
  schedulerName: default-scheduler
  schedulingGroup: {podGroupName: gang-a}
  automountServiceAccountToken: false
  securityContext: {runAsNonRoot: true, runAsUser: 65532, runAsGroup: 65532, seccompProfile: {type: RuntimeDefault}}
  nodeSelector: {group: gang}
  tolerations: [{key: kwok.x-k8s.io/node, operator: Exists, effect: NoSchedule}]
  containers:
    - name: app
      image: registry.k8s.io/pause@sha256:ee6521f290b2168b6e0935a181d4cff9be1ac3f505666ef0e3c98fae8199917a # 3.10
      securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: [ALL]}}
      resources: {requests: {cpu: "4", memory: 32Gi}, limits: {memory: 32Gi, nvidia.com/gpu: 1}}
      volumeMounts: [{name: tmp, mountPath: /tmp}]
  volumes: [{name: tmp, emptyDir: {}}]
```

```bash
kubectl api-resources --api-group=scheduling.k8s.io -o name
kubectl apply -f "$work/pg.yaml"
grep schedulingGroup "$work/sg.yaml"
kubectl apply -f "$work/sg.yaml"
kubectl -n p04-05-gpu get pod s-1 -o jsonpath='schedulingGroup on the server: "{.spec.schedulingGroup}"{"\n"}'
```

<!-- gate: output -->
```text
priorityclasses.scheduling.k8s.io
error: resource mapping not found for name: "gang-a" namespace: "p04-05-gpu" from "/tmp/tmp.39R1DKCCcB/pg.yaml": no matches for kind "PodGroup" in version "scheduling.k8s.io/v1beta1"
ensure CRDs are installed first
  schedulingGroup: {podGroupName: gang-a}
pod/s-1 created
schedulingGroup on the server: ""
```

The `PodGroup` fails loudly. The Pod does not: it was accepted and
`spec.schedulingGroup` was silently dropped. A manifest that relies on a gang
runs as ungrouped Pods on such a cluster, and the apply does not tell you.
Read an object back after applying it.

### 9. The gate is not enough

Built-in gang scheduling on 1.37 needs two switches: the `GenericWorkload`
feature gate and the `scheduling.k8s.io/v1beta1` API group
([1.37 gang scheduling][gang137]). Set the gate on `kube-apiserver`,
`kube-controller-manager` and `kube-scheduler`, and the API group on
`kube-apiserver` ([1.38 post][was-blog] lists the components; kind's
`featureGates` sets all of them). The second cluster starts with the gate
only, and the lab waits 90 s before looking:

```bash
kubectl version 2>/dev/null | grep Server
kubectl api-resources --api-group=scheduling.k8s.io -o name
kubectl get nodes
kubectl -n kube-system get pods -o custom-columns=POD:.metadata.name,PHASE:.status.phase,NODE:.spec.nodeName
kubectl -n kube-system logs kube-scheduler-p04-05-gang-control-plane | grep -ci 'podgroup'
kubectl -n kube-system logs kube-scheduler-p04-05-gang-control-plane | grep -i 'podgroup' | tail -3 | cut -c1-220
```

<!-- gate: output -->
```text
Server Version: v1.37.0
priorityclasses.scheduling.k8s.io
NAME                        STATUS     ROLES           AGE   VERSION
p04-05-gang-control-plane   NotReady   control-plane   94s   v1.37.0
POD                                                 PHASE     NODE
coredns-559f6c778d-m5dd5                            Pending   <none>
coredns-559f6c778d-tdl4r                            Pending   <none>
etcd-p04-05-gang-control-plane                      Running   p04-05-gang-control-plane
kindnet-2lfc7                                       Pending   <none>
kube-apiserver-p04-05-gang-control-plane            Running   p04-05-gang-control-plane
kube-controller-manager-p04-05-gang-control-plane   Running   p04-05-gang-control-plane
kube-proxy-hrk8h                                    Pending   <none>
kube-scheduler-p04-05-gang-control-plane            Running   p04-05-gang-control-plane
7
E1224 14:38:19.550769       1 reflector.go:227] "Failed to watch" err="failed to list *v1beta1.PodGroup: the server could not find the requested resource" logger="UnhandledError" reflector="k8s.io/client-go/informers/fac
E1224 14:38:36.341673       1 reflector.go:227] "Failed to watch" err="failed to list *v1beta1.PodGroup: the server could not find the requested resource" logger="UnhandledError" reflector="k8s.io/client-go/informers/fac
E1224 14:39:21.977023       1 reflector.go:227] "Failed to watch" err="failed to list *v1beta1.PodGroup: the server could not find the requested resource" logger="UnhandledError" reflector="k8s.io/client-go/informers/fac
```

The node is `NotReady` and `kube-proxy`, `kindnet` and `coredns` are Pending.
With the gate on, the default plugin set includes `GangScheduling`
([default_plugins.go][defplugins]), which watches PodGroups. The API does not
serve them, the watch never succeeds, and the scheduler schedules nothing.
**The whole cluster stops scheduling**, not only gang Pods. In production,
enable both switches together, and try it on a disposable cluster first.

Add the second switch. Editing the API server's static Pod manifest is a lab
shortcut; on a real cluster this goes into the control plane's configuration.

```bash
docker exec p04-05-gang-control-plane sh -c "sed -i -e '/--runtime-config=/d' -e 's|^\( *\)- kube-apiserver\$|&\n\1- --runtime-config=scheduling.k8s.io/v1beta1=true|' /etc/kubernetes/manifests/kube-apiserver.yaml && grep -E 'runtime-config|feature-gates' /etc/kubernetes/manifests/kube-apiserver.yaml"
```

<!-- gate: output -->
```text
    - --runtime-config=scheduling.k8s.io/v1beta1=true
    - --feature-gates=GenericWorkload=true
```

```bash
kubectl api-resources --api-group=scheduling.k8s.io -o wide | cut -c1-110
```

<!-- gate: output -->
```text
NAME              SHORTNAMES   APIVERSION                  NAMESPACED   KIND            VERBS                 
podgroups                      scheduling.k8s.io/v1beta1   true         PodGroup        create,delete,deleteco
priorityclasses   pc           scheduling.k8s.io/v1        false        PriorityClass   create,delete,deleteco
workloads                      scheduling.k8s.io/v1beta1   true         Workload        create,delete,deleteco
# ...
the node became Ready 24 s after podgroups were served
```

```bash
kubectl get nodes
```

<!-- gate: output -->
```text
NAME                        STATUS   ROLES           AGE     VERSION
p04-05-gang-control-plane   Ready    control-plane   2m45s   v1.37.0
```

The version is `v1beta1`, read from the running server. Read it from yours
too, since a beta group's versions change.

### 10. The same two gangs as PodGroups

Two objects describe a gang. A **Workload** holds templates of pod groups, at
most 8 of them ([Workload API][workload]). A **PodGroup** is one running group
that the Pods point to, with a `minCount`: the fewest Pods that may be placed
together. This is `workload.yaml`:

```yaml
apiVersion: scheduling.k8s.io/v1beta1
kind: Workload
metadata: {name: training, namespace: p04-05-gpu}
spec:
  podGroupTemplates:
    - name: workers
      schedulingPolicy: {gang: {minCount: 6}}
```

and `podgroups.yaml`:

```yaml
apiVersion: scheduling.k8s.io/v1beta1
kind: PodGroup
metadata: {name: gang-a, namespace: p04-05-gpu}
spec:
  workloadRef: {workloadName: training, templateName: workers}
  schedulingPolicy: {gang: {minCount: 6}}
---
apiVersion: scheduling.k8s.io/v1beta1
kind: PodGroup
metadata: {name: gang-b, namespace: p04-05-gpu}
spec:
  workloadRef: {workloadName: training, templateName: workers}
  schedulingPolicy: {gang: {minCount: 6}}
```

Each member Pod names its group with `spec.schedulingGroup`:

```yaml
apiVersion: v1
kind: Pod
metadata: {name: a-1, namespace: p04-05-gpu, labels: {app: "a"}}
spec:
  schedulerName: default-scheduler
  schedulingGroup: {podGroupName: gang-a}
  automountServiceAccountToken: false
  securityContext: {runAsNonRoot: true, runAsUser: 65532, runAsGroup: 65532, seccompProfile: {type: RuntimeDefault}}
  nodeSelector: {group: gang}
  tolerations: [{key: kwok.x-k8s.io/node, operator: Exists, effect: NoSchedule}]
  containers:
    - name: app
      image: registry.k8s.io/pause@sha256:ee6521f290b2168b6e0935a181d4cff9be1ac3f505666ef0e3c98fae8199917a # 3.10
      securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: [ALL]}}
      resources: {requests: {cpu: "4", memory: 32Gi}, limits: {memory: 32Gi, nvidia.com/gpu: 1}}
      volumeMounts: [{name: tmp, mountPath: /tmp}]
  volumes: [{name: tmp, emptyDir: {}}]
```

The helper `member` writes that Pod for any name, and `pg_status` prints a
group's conditions:

```bash
member() { pod "$1" default-scheduler 1 'group: gang' "schedulingGroup: {podGroupName: gang-${1%-*}}"; }
pg_status() { k get podgroup "gang-$1" -o jsonpath='{range .status.conditions[*]}{.type}={.status} reason={.reason}: {.message}{"\n"}{end}' | cut -c1-220; }
```

```bash
kubectl apply -f "$work/workload.yaml" -f "$work/podgroups.yaml"
```

<!-- gate: output -->
```text
workload.scheduling.k8s.io/training created
podgroup.scheduling.k8s.io/gang-a created
podgroup.scheduling.k8s.io/gang-b created
```

The twelve Pods follow, alternating as before, and the lab waits 20 s. Then
read a member back:

```bash
kubectl -n p04-05-gpu get pod a-1 -o jsonpath='schedulingGroup on the server: {.spec.schedulingGroup}{"\n"}'
```

<!-- gate: output -->
```text
schedulingGroup on the server: {"podGroupName":"gang-a"}
```

The server kept the field this time.

```bash
gang_count a; gang_count b
pg_status a
pg_status b
kubectl -n p04-05-gpu get pod b-1 -o jsonpath='{.status.conditions[?(@.type=="PodScheduled")].reason}: {.status.conditions[?(@.type=="PodScheduled")].message}{"\n"}' | cut -c1-220
```

<!-- gate: output -->
```text
gang a: 6 of 6 Pods on a node
gang b: 0 of 6 Pods on a node
PodGroupInitiallyScheduled=True reason=Scheduled: 
PodGroupInitiallyScheduled=False reason=Unschedulable: minCount (6) cannot be satisfied: 2 scheduled, 3 remaining, pod group preemption: No preemption victims found for incoming preemptor
Unschedulable: pod group is unschedulable, minCount (6) cannot be satisfied: 2 scheduled, 3 remaining, pod group preemption: No preemption victims found for incoming preemptor
```

Gang `a` has 6 of 6 and gang `b` 0 of 6. `b` holds no GPU while it waits, and
both the PodGroup and its Pods say why. Delete gang `a`, as if its job had
finished:

```bash
kubectl -n p04-05-gpu delete pod -l app=a
```

<!-- gate: output -->
```text
gang b complete 16 s after gang a was deleted
```

```bash
gang_count b
pg_status b
```

<!-- gate: output -->
```text
gang b: 6 of 6 Pods on a node
PodGroupInitiallyScheduled=True reason=Scheduled: 
```

The last case is a gang whose Pods do not all exist. Gang `c` has `minCount` 4
(the same PodGroup as above with that name and count) and only three Pods, on
an empty cluster with room for all of them:

```bash
gang_count c
kubectl -n p04-05-gpu get pods -l app=c
kubectl -n p04-05-gpu get pod c-1 -o jsonpath='{.status.conditions}{"\n"}' | cut -c1-220
```

<!-- gate: output -->
```text
gang c: 0 of 3 Pods on a node
NAME   READY   STATUS    RESTARTS   AGE
c-1    0/1     Pending   0          10s
c-2    0/1     Pending   0          10s
c-3    0/1     Pending   0          10s

```

The conditions are empty. The scheduler holds these Pods before they enter the
queue, until the PodGroup and at least `minCount` Pods exist
([gang scheduling][gang]). So there is no `FailedScheduling` reason to read.
When a gang Pod is Pending and silent, count the members first. With the
fourth Pod:

```bash
gang_count c
```

<!-- gate: output -->
```text
gang c: 4 of 4 Pods on a node
```

## How it works under the hood

**One attempt, then binding.** The scheduler takes one Pod from its queue,
filters nodes, scores those that pass, picks the highest weighted sum and
binds with a `pods/binding` request. It assumes the Pod placed in its own
cache before the bind finishes. That cache is per process, which is why two
processes can both believe the last GPU is free.

**Parked Pods.** A Pod that no node accepts records which plugins refused it.
Only events registered by those plugins can move it, and each plugin's hint
decides for each event. Retries back off from 1 s to 10 s, and anything
parked longer than 5 minutes is moved regardless ([scheduling
queue][queue-src]). The design is in [KEP-4247][kep4247].

**Gangs.** `GangScheduling` uses `PreEnqueue` to hold a group until it is
complete, then the group is scheduled as a unit: all of at least `minCount`
are bound, or none. The guarantee is about initial placement. The number
running can later fall below `minCount` when Pods are deleted or evicted
([gang scheduling][gang]). The design is in [KEP-4671][kep4671].

**State in 1.38.** Gang scheduling, the Workload and PodGroup APIs have been
beta since 1.37. The gates and the API group are still off by default, and
general availability is now targeted at 1.39. In 1.38 topology-aware
scheduling and `CompositePodGroup` became beta as well
([1.38 post][was-blog]). Also in 1.38, `GangScheduling` no longer implements
`Permit`: a configuration that lists it under `plugins.permit.enabled` makes
`kube-scheduler` fail to start ([gang scheduling][gang]). None of this was run
on 1.38.

**What gangs do not do.** A gang is all-or-nothing placement. It has no quota,
no queue order between teams and no fair sharing. Those are Kueue's job
([chapter 12.03][p-1203],
[chapter 12.16][p-1216]).
Placing a gang inside one rack or block is
[chapter 12.25][p-1225],
and Volcano is compared in 12.03.

## Production notes

- **Prefer configuration.** A plugin is a scheduler you now build, patch and
  upgrade for every minor release. Measure your own fleet's shape before you
  start.
- **Upgrade in step.** Move the module's Kubernetes version with the cluster,
  and read the scheduler changes in the changelog for each minor.
- **Keep the role tied to the profile.** Enabling a volume or preemption
  plugin needs more rules. Let readiness on `/readyz` catch a missing one
  before the old replica goes away.
- **Run two replicas with leader election** so that a node drain does not stop
  scheduling for the Pods that name your scheduler. The lab ran one.
- **Alert on Pending Pods per scheduler.** If your scheduler is down, its Pods
  wait, and the default scheduler does not take them over.
- **Review plugin code as control-plane code.** A panic or a slow Filter
  affects every Pod that names the scheduler.
- **Packing on a large pool.** Above 100 nodes, the scheduler may stop at a
  sample of the feasible nodes, so the best-packed node may not be in it. Set
  `percentageOfNodesToScore: 100` on the profile and measure the cost
  ([11.09][p-1109]). The lab's fleets were too small to show it.
- **For gangs**, turn on the gate (on all three of `kube-apiserver`,
  `kube-controller-manager` and `kube-scheduler`) and the API group together,
  check that the field survives on a read-back, and keep quota in Kueue.

## Cited, not run

- Anything on Kubernetes 1.38: no kind node image for it was published
  ([kind v0.33.0][kind-rel]).
- Compiling the module against `k8s.io/kubernetes` 1.38: the interface changes
  are quoted from the [changelog][cl138].
- A kubelet rejecting an over-committed Pod, since KWOK has no kubelet
  ([predicate.go][kubelet-pred]).
- An integration test with a test API server: not written. The lab is the
  integration check, with one framework-level unit test.
- Job integration with PodGroups, `CompositePodGroup`, topology-aware
  scheduling and workload-aware preemption ([1.38 post][was-blog]).
- Quota, queues and fairness for gangs: not a scheduler feature shown here
  (chapters 12.03 and 12.16).
- The whole script on arm64 or on a Mac: it was recorded on linux/amd64 only.
- A NetworkPolicy for the second scheduler: none is applied in the lab.

## Quick Reference

```bash
# which scheduler a Pod names, and where it landed
kubectl -n NS get pod POD -o custom-columns=S:.spec.schedulerName,NODE:.spec.nodeName
# why it is Pending (empty for a gang that is not complete)
kubectl -n NS get pod POD -o jsonpath='{.status.conditions}'
# what the second scheduler's identity may do
kubectl auth can-i --list --as=system:serviceaccount:p04-05-sched:gpu-scheduler
# does this server serve PodGroups, and did the Pod keep its group
kubectl api-resources --api-group=scheduling.k8s.io
kubectl -n NS get pod POD -o jsonpath='{.spec.schedulingGroup}'
kubectl -n NS get podgroup NAME -o jsonpath='{.status.conditions}'
```

Plugin checklist:

- assert every interface with `var _ fwk.X = &Plugin{}`
- Filter and the queueing hint share one function
- `UnschedulableAndUnresolvable` when eviction cannot help
- scores within 0 to 100 after `NormalizeScore`
- `EnqueueExtensions` implemented, with a table test for the hint
- own ServiceAccount, narrow role, own lease, readiness on `/readyz`
- admission policy on `schedulerName`
- node labels that grant placement under `node-restriction.kubernetes.io/`

## Test your understanding

> Try each before opening the answer. The attempt is the exercise.

1. **A team asks for a plugin to pack GPU Pods. All their nodes have 8 GPUs.
   What do you suggest first?**
    <details><summary>Show answer</summary>

    A profile with `NodeResourcesFit` set to `MostAllocated` on
    `nvidia.com/gpu`. On the uniform fleet in step 5 it kept as many whole
    nodes as the plugin did, and there is no binary to maintain.

    </details>

2. **A Pod your plugin rejected stays Pending after the node is fixed, then
   runs by itself some minutes later, with no other change. What is wrong?**
    <details><summary>Show answer</summary>

    The registration. Either `EventsToRegister` returns no matching event, or
    the hint answers `QueueSkip` for that change, and only the periodic flush
    rescued the Pod. Write a table test that looks the hint up in
    `EventsToRegister` and gives it the old and new node.

    </details>

3. **The burn-in Filter is in place. Can a developer still run a GPU Pod on a
   node that failed burn-in, and how do you stop it?**
    <details><summary>Show answer</summary>

    Yes. The Filter runs only in `gpu-scheduler`. The Pod can name the default
    scheduler or set `spec.nodeName`. Taint it `NoExecute` until it passes,
    deny `nodeName` by admission, keep who
    may tolerate that taint under admission control, and set the pass label
    under `node-restriction.kubernetes.io/` with `patch nodes` granted to very
    few identities.

    </details>

4. **Why does the second scheduler's ServiceAccount need care even though its
   role is a third the size of the default's?**
    <details><summary>Show answer</summary>

    It can create `pods/binding` across the cluster, so it can place any
    pending Pod on any node, including a node meant for sensitive work. It
    also reads every Pod. Nothing else should run as it or in its namespace.

    </details>

5. **You add the `GenericWorkload` gate to a cluster and new Pods stop
   scheduling. What did you miss?**
    <details><summary>Show answer</summary>

    The API group. The scheduler now watches PodGroups, the server does not
    serve them, and the watch never syncs. Add
    `--runtime-config=scheduling.k8s.io/v1beta1=true` to the API server.

    </details>

6. **A gang of four shows three Pods Pending with no condition. Is the
   scheduler broken?**
    <details><summary>Show answer</summary>

    No. The group is held before the queue until the PodGroup and `minCount`
    Pods exist. Look for the missing Pod, often refused by quota or admission.

    </details>

## Further reading

- [Scheduling framework][framework]: every extension point, and QueueingHint.
- [Resource bin packing][binpacking]: the two packing strategies.
- [Configure multiple schedulers][multi]: the upstream task.
- [Gang scheduling][gang] and the [Workload API][workload].
- [Workload-aware scheduling in 1.38][was-blog].
- [kubernetes-sigs/scheduler-plugins][sig-plugins].
- Related chapters:
  [04.04](04-scheduler-configuration-and-scale-testing.md),
  [04.03](03-priority-and-preemption.md),
  [12.03][p-1203].

[p-0507]: ../05-security/07-admission-control-and-policy-as-code.md
[go3547]: https://pkg.go.dev/vuln/GO-2025-3547
[go3521]: https://pkg.go.dev/vuln/GO-2025-3521
[ghsa3547]: https://github.com/advisories/GHSA-r56h-j38w-hrqq
[ghsa3521]: https://github.com/advisories/GHSA-3wgm-2gw2-vh5m
[cve7598]: https://github.com/kubernetes/kubernetes/issues/126587
[cve1767]: https://github.com/kubernetes/kubernetes/issues/130786
[module]: ../examples/scheduler-plugin/cmd/gpu-scheduler/main.go
[p-1109]: ../11-advanced-production-patterns/09-performance-and-scalability.md
[p-1203]: ../12-kubernetes-for-machine-learning/03-batch-and-gang-scheduling.md
[p-1216]: ../12-kubernetes-for-machine-learning/16-sharing-a-gpu-fleet.md
[p-1225]: ../12-kubernetes-for-machine-learning/25-placing-and-feeding-large-training-jobs.md
[p-hints]: 04-scheduler-configuration-and-scale-testing.md#queues-and-queueinghint
[run]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/51602603318
[framework]: https://kubernetes.io/docs/concepts/scheduling-eviction/scheduling-framework/
[binpacking]: https://kubernetes.io/docs/concepts/scheduling-eviction/resource-bin-packing/
[noderestriction]: https://kubernetes.io/docs/reference/access-authn-authz/admission-controllers/#noderestriction
[k8s-readme]: https://github.com/kubernetes/kubernetes/blob/v1.37.0/README.md
[k8s-gomod]: https://github.com/kubernetes/kubernetes/blob/v1.37.4/go.mod
[cl138]: https://github.com/kubernetes/kubernetes/blob/master/CHANGELOG/CHANGELOG-1.38.md
[ks-repo]: https://github.com/kubernetes/kube-scheduler
[sig-plugins]: https://github.com/kubernetes-sigs/scheduler-plugins
[kind-rel]: https://github.com/kubernetes-sigs/kind/releases/tag/v0.33.0
[server-src]: https://github.com/kubernetes/kubernetes/blob/v1.37.4/cmd/kube-scheduler/app/server.go
[fw-src]: https://github.com/kubernetes/kubernetes/blob/v1.37.0/pkg/scheduler/framework/runtime/framework.go
[sched-go]: https://github.com/kubernetes/kubernetes/blob/v1.37.0/pkg/scheduler/scheduler.go
[queue-src]: https://github.com/kubernetes/kubernetes/blob/v1.37.0/pkg/scheduler/backend/queue/scheduling_queue.go
[most-src]: https://github.com/kubernetes/kubernetes/blob/v1.37.0/pkg/scheduler/framework/plugins/noderesources/most_allocated.go
[kubelet-pred]: https://github.com/kubernetes/kubernetes/blob/v1.37.0/pkg/kubelet/lifecycle/predicate.go
[multi]: https://kubernetes.io/docs/tasks/extend-kubernetes/configure-multiple-schedulers/
[rbac]: https://kubernetes.io/docs/reference/access-authn-authz/rbac/
[vap]: https://kubernetes.io/docs/reference/access-authn-authz/validating-admission-policy/
[podupdate]: https://kubernetes.io/docs/concepts/workloads/pods/#pod-update-and-replacement
[gang137]: https://v1-37.docs.kubernetes.io/docs/concepts/scheduling-eviction/gang-scheduling/
[gang]: https://kubernetes.io/docs/concepts/scheduling-eviction/gang-scheduling/
[workload]: https://kubernetes.io/docs/concepts/workloads/workload-api/
[defplugins]: https://github.com/kubernetes/kubernetes/blob/v1.37.0/pkg/scheduler/apis/config/v1/default_plugins.go
[was-blog]: https://kubernetes.io/blog/2026/12/17/kubernetes-v1-38-workload-aware-scheduling/
[kep4247]: https://github.com/kubernetes/enhancements/tree/master/keps/sig-scheduling/4247-queueinghint
[kep4671]: https://github.com/kubernetes/enhancements/tree/master/keps/sig-scheduling/4671-gang-scheduling
