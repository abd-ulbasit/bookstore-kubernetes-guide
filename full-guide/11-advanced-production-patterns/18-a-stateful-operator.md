# A stateful operator: membership, quorum and upgrades

> An operator for a three-member etcd that changes the membership one member
> at a time behind a health gate: scale 3 to 5 to 3 through learners, a member
> whose volume is gone replaced, a rolling upgrade with the leader last, a
> snapshot Job, and a refusal that says why. The lab kills the operator in the
> middle of a scale-up and a new one finishes the job from what it observes.

**Estimated time:** ~45 min read · ~30 min hands-on (the lab is scripted and
took about eight minutes on a runner)

**Tier:** A (kind on your own machine, and envtest with no cluster). The
lab uses no cloud account. Run it only on a machine you own.

**Prerequisites:**

- [Part 11 ch.02](./02-operator-development.md): the operator layout and the
  reconcile loop
- [Part 11 ch.14](./14-controller-engineering-and-testing.md): envtest, the API
  reader and the cache
- [Part 11 ch.08](./08-ha-control-plane-and-etcd.md): quorum, learners and the
  member commands by hand
- [Part 01 ch.01](../01-core-workloads/01-pods.md#baseline): the baseline
  fields

**You'll know after this:**

- say what a quorum-based store needs from an operator that a stateless one
  does not (identity, order, a gate before each step)
- add a member as a learner, wait for it to catch up and promote it, and
  remove a member before its Pod goes
- write the check that refuses a scale-down which would leave fewer healthy
  members than a quorum needs, and read its message in the status
- replace a member whose volume is gone without giving its data directory to
  a new ID
- upgrade a cluster one member at a time with the leader last, and refuse a
  two-minor jump
- show that an operator killed mid-operation resumes from etcd, the API server
  and its status, not from memory
- size a PodDisruptionBudget by quorum and say what it does not stop
- compare this operator with CloudNativePG and with the etcd operators that
  came before

<!-- tags: operators, etcd, quorum, raft, controller-runtime,
     poddisruptionbudget, upgrades, backup -->

## Why this exists

A stateless operator can recreate anything it manages. If a Pod is lost, the
operator makes another one, and nothing about the new Pod depends on the old
one. A quorum store cannot work that way. Each member has an identity, a data
directory and a vote, and each step changes who counts. Remove the wrong
member, or add one while others are down, and a wrong order can cost the
cluster its quorum.

The etcd FAQ states the rule plainly: adding a member to a cluster that cannot
lose another member is dangerous ([etcd FAQ](https://etcd.io/docs/v3.6/faq/)).
An operator has to check that before every change, not once at the start.

[Part 11 ch.08](./08-ha-control-plane-and-etcd.md) ran these steps by hand on
three containers. [Part 08 ch.07][cnpg-ch]
runs CloudNativePG, an operator someone else wrote. This chapter writes one.
The operator is small enough to read in one sitting, and the lab tests each
safety rule against a real API server and real etcd members.

The operator builds on the layout from
[Part 11 ch.02](./02-operator-development.md). Controllers for systems whose
state lives outside the cluster are a different problem, covered in Part 11
[ch.17](./17-controllers-for-external-systems.md).

## Mental model

The operator runs one loop on every pass: observe, decide, act, write status.

- **Observe.** Read the etcd member list and each member's status. Read Pods
  and PVCs without the cache, so that a stale list cannot drive a destructive
  step. Read the operator's own status. The cache trade-off is covered in
  [Part 11 ch.14](./14-controller-engineering-and-testing.md).
- **Decide.** `Plan` is a pure function in
  [`plan.go`](../examples/etcd-operator/internal/etcdop/plan.go). It takes what
  was observed and returns one action. It has no side effects, so the tests
  can call it directly.
- **Act.** Take one step. A pass that changes membership does nothing else.
- **Write status.** Persist only what cannot be derived from the cluster: the
  bootstrap flag, the next member number, the leader and the time of the last
  change. Membership comes from etcd, and Pods and volumes come from the API
  server.

The order of `Plan`'s checks is the safety argument. The first check that
applies decides the pass:

1. Bootstrap, once. A cluster that is not bootstrapped gets its first members
   from a static initial cluster. Later passes never do this again.
2. Wait while a Pod is terminating. Nothing else runs until the Pod is gone.
3. No member list means no membership change. The pass only puts Pods back on
   volumes that survived, and changes nothing else.
4. Leftovers of non-members are deleted. A Pod or volume that belongs to no
   member is removed.
5. A member with no Pod is a restart, a resume or a lost volume. The operator
   works out which one from what it observes, not from memory.
6. A learner that has caught up is promoted to a voting member.
7. A scale-down is judged by quorum. It is refused if fewer healthy members
   would remain than a quorum of the new size needs.
8. An unhealthy member stops every other change. The pass does not move on
   while a member is failing.
9. A scale-up adds one learner. The next pass promotes it.
10. The upgrade runs last, one member at a time, with the leader last and one
    minor version per step.

Because each check sits above the ones after it, a rule cannot be skipped by
a later step. Step 2 of the lab shows the code, and step 4 shows what happens
when check 7 is wrong.

## Threats and controls

The baseline fields from
[Part 01 ch.01](../01-core-workloads/01-pods.md#baseline) apply to every Pod
the operator creates. The threats below belong to this subject only. Each one
names the control and the lab step that proves it.

| Threat | Control | Proved by |
|---|---|---|
| Unsafe scale-down breaks quorum | `Plan` refuses it and sets `Blocked` with `ScaleDownUnsafe` | Step 10. Step 4 (the `-tags bug` build) fails the refusal test |
| A removed member's name or data directory is reused | Member numbers only go up. Each member gets a new volume | Step 11 |
| A stale cache drives a destructive step | Pods and PVCs are read through an uncached reader | Reasoning only, in [Why an uncached read](#why-an-uncached-read-and-why-the-numbers-only-grow). No step provokes a stale cache |
| The operator dies in the middle of a step | Every decision is derived from observation | Step 15 |
| A two-minor jump, or a downgrade | Version check refuses it with `UpgradeUnsupported` | Step 13 |
| A Pod in another namespace reaches the members | `default-deny-ingress` and a policy that admits the namespace only | Cited, not run: Step 7 lists the policies and no request from another namespace is made |
| A client without a certificate | Mutual TLS. A Pod with only the CA is refused | Step 8b. A peer without a certificate is cited, not run |
| The operator reads every Secret | Role with no `secrets` rule, checked with `auth can-i` | Step 7 |
| A disruption breaks quorum | PDB sized by quorum: `minAvailable` 2, then 3. It counts a Ready learner as available, so it holds in steady state only | Step 12, steady state only |
| An unpinned image | The CRD pattern requires `@sha256:` | Step 7 applies the CRD. Steps 8 and 13 pin digests. The lab never applies a tag alone |

A PDB stops voluntary evictions, such as `kubectl drain`. It does not stop a
node failing, and it does not stop a direct `kubectl delete pod`. Step 12
shows the budget at work and what it still allows.

## Diagrams

### Diagram A: one pass of the operator

Each pass takes one path through `Plan`, performs at most one step and then
records what it did. The requeue brings the next pass.

```mermaid
flowchart TD
    observe["observe<br/>member list and status<br/>Pods and PVCs, uncached"]
    plan{"Plan<br/>pure function, first match wins"}
    observe --> plan
    plan --> bootstrap["bootstrap"]
    plan --> createpod["create-pod"]
    plan --> addlearner["add-learner"]
    plan --> promote["promote"]
    plan --> removemember["remove-member"]
    plan --> deletepod["delete-pod"]
    plan --> deletepvc["delete-pvc"]
    plan --> movelead["move-leader"]
    plan --> updateimage["update-image"]
    plan --> wait["wait"]
    plan --> blocked["blocked"]
    plan --> idle["idle"]
    bootstrap & createpod & addlearner --> writestatus["write status"]
    promote & removemember & deletepod --> writestatus
    deletepvc & movelead & updateimage --> writestatus
    wait & blocked & idle --> writestatus
    writestatus --> requeue["requeue"]
```

### Diagram B: the member list while the cluster grows from 3 to 5

This is step 9 of the lab: the replicas go from 3 to 5, one member at a time.
The member names and the order of changes are the ones in the transcript, in
[evidence lines 226 to 255](../examples/security-lab/evidence/11-18.txt).

```text
  etcd-0  etcd-1  etcd-2                       3 voting   PDB minAvailable 2
     |
     +--> etcd-3 (learner)     add-learner, create-pod
     |
     +--> etcd-3               promote        4 voting   PDB minAvailable 3
     |
     +--> etcd-4 (learner)     add-learner, create-pod
     |
     +--> etcd-4               promote
     |
  etcd-0  etcd-1  etcd-2  etcd-3  etcd-4       5 voting   PDB minAvailable 3
```

A learner does not vote and does not count toward quorum, so the voting count
rises only when a learner is promoted. Quorum is more than half of the voting
members: 2 of 3 at the start, and 3 of 5 at the end. Five members tolerate two
failures. The budget moves from 2 to 3 when the fourth member votes, because
the quorum of four is three, and it stays 3 at five.

## Hands-on with the Bookstore

**Run it with its script.** The blocks below show what
[labs/11-18.sh](../examples/security-lab/labs/11-18.sh) runs, so do not paste
them as they stand.

This part runs the etcd operator in two stages. Part A starts the operator
against a real Kubernetes API server, with no cluster and no etcd. It checks
the decisions the operator makes: which member to add, when a scale-down is
refused, and in what order a rolling upgrade touches the members. Part B
(the steps after the Part A tests) starts real etcd members in a one-node kind
cluster and drives the same operator through a scale-up, a failed member, a
replacement and an upgrade.

The script writes `kind.yaml` and builds the operator image itself. The file
is `cluster-restricted-default.yaml` from the guide's security lab, plus
`unsafe-no-fsync` on the node's own etcd. The manifests are in
[`labs/11-18.sh`](../examples/security-lab/labs/11-18.sh), and the chapter
shows the ones that matter in full.

Step numbers are the lab script's, not this chapter's. The output under each
step carries the same number as the transcript heading, so you can match a
quoted line to the transcript.

### Lab header

- **Tier:** A. Part A needs no cluster. Part B makes its own one-node kind
  cluster, `p11-18-etcd`. No cloud account is used, so there is no cost to
  report.
- **Where it ran:** a GitHub-hosted runner, Ubuntu 26.04 with four vCPUs,
  about 15 GiB of memory and Docker 29.4.2. The run is
  [attempt 1 of the workflow run][ref1]. The transcript's header says
  "Runner recording" and "a kind cluster of 0 nodes". The generic job runs
  with the cluster set to `none`, so the header names no node, and the lab
  script then makes its own cluster.
- **Cluster versions:** kind v0.33.0, Kubernetes v1.37.0 on the node (pinned
  by the kind node image digest) and kubectl v1.37.2.
- **etcd images,** both from `registry.k8s.io`, both pinned by digest:
  - `registry.k8s.io/etcd:3.6.18-0`, digest
    `sha256:476376559da943bafe3b507f7066837a7d8e056bac011e81ccea36b1629055e3`.
  - `registry.k8s.io/etcd:3.7.0-0`, digest
    `sha256:6ecefbe2510c4a30573a62a4d6dd175acf881ca67003fcd91849a16df7a724d5`.
    This is the pin that [chapter 11.08](08-ha-control-plane-and-etcd.md)
    uses, and the default that kubeadm 1.37 selects, as its
    [constants file][ref2] shows. The kind node therefore runs etcd 3.7.0.
- **Libraries:** controller-runtime v0.25.3, the etcd client
  `go.etcd.io/etcd/client/v3` v3.7.0, Go 1.26.12 and envtest binaries for
  Kubernetes 1.37.0.
- **How to run it:** the lab was recorded on Linux amd64. The script has
  darwin-arm64 pins, but step 16 reads `/proc/pressure/memory` and needs
  Linux. From a clone of the repository, with Docker, kubectl, curl, jq and
  openssl installed, run
  `bash full-guide/examples/security-lab/labs/11-18.sh`. The script refuses a
  remote Docker engine (`DOCKER_HOST` set, or a Docker context that points
  elsewhere), a kind cluster named `p11-18-etcd` that already exists, and an
  image already tagged `etcd-operator:lab`.
- **Checks that stop the script:** each download of Go and kind is compared
  with a SHA-256, and the envtest index with a SHA-512. A mismatch ends the
  script.
- **Cleanup:** the script deletes its cluster and the image
  `etcd-operator:lab`. The namespace `p11-18-etcd` carries the `restricted`
  Pod Security label.
- **Files:** the code is in
  [`examples/etcd-operator`](../examples/etcd-operator/). The lab's files are
  [`labs/11-18.sh`](../examples/security-lab/labs/11-18.sh) and
  [`evidence/11-18.txt`](../examples/security-lab/evidence/11-18.txt), the
  full transcript that the steps below quote.
- **Footprint:** measured at five members in step 16: the whole one-node
  cluster used 806.4 MiB.
- **Not run in this chapter:** the list at [Cited, not run](#cited-not-run).
- **Etcd and fsync:** the kind cluster's own etcd runs with
  `unsafe-no-fsync`. That setting is for the disposable control plane of a
  kind node, where a lost write costs nothing. The etcd members that the
  operator creates run with fsync on, as they would in a real cluster.

#### What did not work the first time

The lab was not written in one pass. The harness runs before the recording,
and one local container check, found the six problems below. Each fix is in
the code the steps below use.

1. **Members started but never formed a cluster.** etcd refuses a peer whose
   certificate names do not match the address it connects from. The log said
   `tls: "<ip>" does not match any of DNSNames`. The lab keeps one certificate
   for all members and sets `--peer-skip-client-san-verification`, the flag
   that skips the SAN check on peer connections ([config.go at v3.7.0][cfg];
   the flag is in v3.6.18 too). Production issues one certificate per member
   and leaves the check on.
2. **Member add and remove failed for a few seconds after the members
   started.** The error was `etcdserver: unhealthy cluster`. etcd's strict
   reconfiguration check is on by default, and it refuses a change that would
   leave fewer started members than a quorum of the new cluster. The operator
   retries. The code sets the `StepFailed` reason while it retries
   ([reconciler.go][reconciler]), but the recorded run did not show it.
3. **The log showed `add-learner` a dozen times.** The line was written before
   the step ran. It is now written after the step succeeds.
4. **A new member took a removed member's name.** This was seen in an earlier
   harness run, not in the recorded run. A status write was lost to a stale
   cache, so the operator reused the number `etcd-4`. A first fix reserved the
   number before each attempt, and that spent one number per failed attempt
   (`etcd-20`). The fix now is a high-water mark: the status
   records the highest member number seen (`nextMember`), and it is written
   before any step.
5. **`etcdctl --cert ""` is refused.** etcdctl reads the certificate from the
   environment, so an empty flag is an error. Step 8b therefore became a Pod
   that mounts only the CA, and runs `etcdctl` without a client certificate.
6. **Later steps named members that a scale-down may have removed.** The
   script now picks the member names from the live member list, not from
   the names it expects.

### Step 1: pinned tools

The first step installs nothing that is not pinned. The lab script fetches Go
and kind at fixed releases, and it compares each download with a SHA-256 from
the pin list. It also checks the envtest index against its SHA-512 pin. If a
checksum does not match, the script stops. After the tools are in place,
`go mod verify` checks the module cache against `go.sum`.

The checks produce this output:

<!-- gate: output -->
```
go.tgz: sha256 625e6b3f71708766... matches the pin
go1.26.12 unpacked
kind v0.33.0 is on the machine
```

The version commands and the module check are these, run from the operator's
directory. The transcript runs them inside the lab's copy of the tree, which it
calls `src`:

```bash
go version; kind version; kubectl version --client | head -1
(cd src && go mod verify 2>&1 | grep -v '^go: downloading')
```

<!-- gate: output -->
```
go version go1.26.12 linux/amd64
kind v0.33.0 go1.26.7 linux/amd64
Client Version: v1.37.2
```

<!-- gate: output -->
```
all modules verified
```

### Step 2: envtest and the operator's shape

Part A needs a real API server but no cluster. envtest starts the
`kube-apiserver` and `etcd` binaries that Kubernetes ships for testing, and
stops them when the test ends. The lab fetches its binaries with
`setup-envtest`, pinned at v0.25.3, and asks for Kubernetes 1.37.0. To do the
same, run these from `full-guide/examples/etcd-operator` (the lab's script runs
them from its private copy of the tree, which it calls `src`, and takes the
version pin from a shell variable). Make sure `$(go env GOPATH)/bin` is on your
`PATH`:

```bash
go install sigs.k8s.io/controller-runtime/tools/setup-envtest@v0.25.3
setup-envtest version
export KUBEBUILDER_ASSETS=$(setup-envtest use 1.37.0 -p path)
"$KUBEBUILDER_ASSETS/kube-apiserver" --version
```

Without `KUBEBUILDER_ASSETS` the envtest tests skip, and only the pure planner
tests run. The transcript's own commands differ in two ways: the pin is a
variable, and the script sets `KUBEBUILDER_ASSETS` itself, after it has
checked the download against its SHA-512 pin. The output below is the
transcript's.

<!-- gate: output -->
```
setup-envtest version: v0.25.3

envtest-releases.yaml: the index lists SHA-512 1d1c453633b72c16... for envtest-v1.37.0-linux-amd64.tar.gz, the same as the pin
```

<!-- gate: output -->
```
Kubernetes v1.37.0
```

The operator's shape follows from what etcd needs. Four excerpts show it.
They are excerpts from the files, not whole files. The full files are in
[`internal/etcdop`](../examples/etcd-operator/internal/etcdop/).

**The custom resource.** The `EtcdCluster` spec holds the replica count, the
image and the version. The Go comment says the count is odd, and a CEL rule in
the CRD enforces it. CEL validation rules are stable since Kubernetes 1.29, as
the [feature gate page][ref3] records. The image must be pinned by digest, and
the pattern refuses a tag alone. The whole CRD is in
[`deploy/crd.yaml`](../examples/etcd-operator/deploy/crd.yaml). These are the
two parts of it that this chapter relies on.

```go
// Replicas is the number of voting members. The CRD admits odd numbers only.
Replicas int32 `json:"replicas"`
// Image is the full etcd image reference, pinned by digest.
Image string `json:"image"`
```

```yaml
                  maximum: 7
                  x-kubernetes-validations:
                    - rule: "self % 2 == 1"
                      message: "replicas must be odd: an even size adds a member and no fault tolerance"
                image:
                  type: string
                  pattern: '^[a-z0-9./_-]+(:[A-Za-z0-9._-]+)?@sha256:[0-9a-f]{64}$'
```

The status records what the operator knows, so a restart can continue. The
fields that matter most are `bootstrapped`, which turns true once the first
members exist, and `nextMember`, which only grows. The `leader`, `lastChange`,
`members` and `conditions` fields hold the rest. The conditions are
`Available`, `Progressing` and `Blocked`.

**The plan.** The planner takes the desired state and what it observed, and
returns one action. The order matters. The planner finishes a member before
it starts the next one, and it returns `Wait` when a member is terminating or
when etcd gives no member list. Two refusals guard the membership changes:

```go
// removalRefusal returns why removing m would break quorum, or "".
func removalRefusal(o Observed, m Member) string {
	voting := votingMembers(o.Members)
	after := len(voting)
	if !m.Learner {
		after--
	}
	healthy := healthyAfterRemoval(o, voting, m)
	if healthy < Quorum(after) {
		return fmt.Sprintf("removing %s would leave %d healthy of %d members; quorum for %d is %d",
			m.Name, healthy, after, after, Quorum(after))
	}
	return ""
}
```

`removalRefusal` is the check that a scale-down goes through. It counts the
members that would stay healthy, and compares that count with the quorum of
the cluster after the removal. `Quorum` is `n/2 + 1`. The planner calls it
before a scale-down removes a member, and it returns `Blocked` with the reason
`ScaleDownUnsafe` when the check fails.

`upgradeRefusal` applies etcd's rule for upgrades. It finds the lowest minor
version that any member runs, and it refuses a requested version that is more
than one minor above it. The planner returns `Blocked` with
`UpgradeUnsupported` in that case. The rule is in the
[v3.7 upgrade guide][ref4]:
etcd supports one minor version at a time.

**The Pod.** Each member is a bare Pod with its own name and its own volume,
not a member of a StatefulSet. A StatefulSet's rolling update goes from the
largest ordinal to the smallest ([StatefulSet docs][sts]). That order has
nothing to do with which member leads, so it cannot promise that the leader
goes last, and the operator must move leadership before it upgrades the
leader. The operator also has to name
each member and its volume, which a StatefulSet does not let it choose. The
builder sets the baseline on the Pod and its container:

```go
func buildPod(c *EtcdCluster, n Naming, member, state string, names []string) *corev1.Pod {
	...
		Spec: corev1.PodSpec{
			ServiceAccountName:           memberSA,
			AutomountServiceAccountToken: ptr.To(false),
			Hostname:                     member,
			Subdomain:                    c.Name,
			SecurityContext:              baselinePodSC(),
			Containers: []corev1.Container{{
				Name:  "etcd",
				Image: c.Spec.Image,
				Args: []string{
					"etcd", "--name=" + member, "--data-dir=/var/lib/etcd/data",
					"--listen-client-urls=https://0.0.0.0:2379", "--advertise-client-urls=" + n.Client(member),
					"--listen-peer-urls=https://0.0.0.0:2380", "--initial-advertise-peer-urls=" + n.Peer(member),
					"--listen-metrics-urls=http://0.0.0.0:2381",
					"--initial-cluster=" + initialCluster(n, names), "--initial-cluster-state=" + state,
					"--initial-cluster-token=" + c.Namespace + "-" + c.Name,
					"--quota-backend-bytes=134217728",
					...
				},
				// A learner is not ready to serve reads, and still has to be a Ready
				// Pod while it catches up, so the learner check is excluded.
				ReadinessProbe: &corev1.Probe{ProbeHandler: corev1.ProbeHandler{HTTPGet: &corev1.HTTPGetAction{Path: "/readyz?exclude=non_learner", Port: intstr.FromInt32(2381)}}, PeriodSeconds: 5},
				LivenessProbe:  &corev1.Probe{ProbeHandler: corev1.ProbeHandler{HTTPGet: &corev1.HTTPGetAction{Path: "/livez", Port: intstr.FromInt32(2381)}}, PeriodSeconds: 10, FailureThreshold: 6},
				...
			}},
```

`--quota-backend-bytes=134217728` caps the member's database at 128 MiB. The
readiness probe excludes the `non_learner` check, so a learner that is still
catching up stays Ready. The liveness probe uses `/livez` only. The metrics
listener on port 2381 serves both probes, as the
[monitoring guide][ref5] describes.

The same choice has a second effect. The `etcd-client` Service selects Ready
Pods, so a Ready learner is behind it, and so are the clients that use the
Service: applications, the backup Job and the step 8b Pod. A learner rejects
every RPC except serializable reads, status and Snapshot, with
`ErrGRPCNotSupportedForLearner` ([interceptor.go at v3.6.18][icp], lines 52-53
and 223-224, and `isRPCSupportedForLearner` in `util.go`). During a scale-up
or a replacement, a share of the connections through the Service can get "rpc
not supported for learner". Clients should retry, or the Service should select
voting members only. A backup Job can also land on a learner, and a snapshot
taken there may lag the leader. The lab tests neither.

The Service that lets the members find each other is headless and publishes
addresses before the Pods are Ready. A member has to reach its peers while it
is still starting, so the Service sets `publishNotReadyAddresses`:

```go
Spec: corev1.ServiceSpec{
	ClusterIP: corev1.ClusterIPNone, Selector: clusterLabels(c),
	// Peers must find each other before any of them is Ready.
	PublishNotReadyAddresses: true,
	Ports:                    []corev1.ServicePort{{Name: "client", Port: 2379}, {Name: "peer", Port: 2380}},
},
```

The Pod's `hostname` and `subdomain` fields give each member a stable DNS
name under that Service, as the
[DNS for Services and Pods][ref6]
page describes.

The operator is a controller-runtime program with the kubebuilder layout
(`cmd/` and `internal/`). It does not run the kubebuilder generator. The
scaffold is covered in [chapter 11.02](02-operator-development.md), and the
newest kubebuilder release is v4.16.0 ([releases][kb-rel]).

### Step 3: the tests against a real API server

Step 3 runs `go vet` and then the test package. The tests start envtest's
API server, and the fake etcd sits behind the `Etcd` interface. Part A
therefore uses an in-memory etcd and a real API server. The API server
enforces the CRD and the Pod rules. The PVC protection finalizer, which
Kubernetes uses to hold a volume until its Pod is gone, is simulated by the
test. Real etcd members come in Part B.

The lines that begin `etcdop_test` are the calls the controller made, in the
order it made them. The `refused` line is the planner's reason for not
acting.

Run these from `full-guide/examples/etcd-operator`, with `KUBEBUILDER_ASSETS`
exported as in step 2. The transcript runs them as `(cd src && ...)`, so
drop that prefix. The filter keeps the test results and the controller's own
lines. It also hides the `KUBEBUILDER_ASSETS is not set` line, so check the
variable first, or you will see the planner tests alone.

```bash
go vet ./... 2>&1 | grep -v '^go: downloading'; echo "vet: done"
go test ./internal/etcdop/ -v -count=1 2>&1 | grep -E '^(--- |    etcdop_test|FAIL|ok)' | sed -E 's/\(([0-9.]+)s\)/(Ns)/; s/^(FAIL\s+\S+)\s+[0-9.]+s$/\1/; s/etcdop_test.go:[0-9]+: //; s/^ok.*/ok (package)/' | cut -c1-220
```

<!-- gate: output -->
```
vet: done
```

<!-- gate: output -->
```
--- PASS: TestPlanScaleDownRefusalWhenQuorumWouldBreak (Ns)
--- PASS: TestPlanScaleDownAllowedWhenAllHealthy (Ns)
--- PASS: TestPlanUpgradeStepsOfOneMinor (Ns)
    3 to 5: add-learner etcd-3, promote etcd-3, add-learner etcd-4, promote etcd-4
    refused: ScaleDownUnsafe: removing etcd-4 would leave 2 healthy of 4 members; quorum for 4 is 3
    5 to 3: remove etcd-4, delete-pod etcd-4, remove etcd-3, delete-pod etcd-3
    3 to 5 again: add-learner etcd-5, promote etcd-5, add-learner etcd-6, promote etcd-6
--- PASS: TestBootstrapScaleUpAndSafeScaleDown (Ns)
    replace etcd-1: remove etcd-1, add-learner etcd-3, promote etcd-3
--- PASS: TestReplaceMemberWhoseVolumeIsGone (Ns)
    upgrade order (first leader etcd-0): update-image etcd-1, update-image etcd-2, move-leader to etcd-1, update-image etcd-0
--- PASS: TestRollingUpgradeLeaderLast (Ns)
    operator replaced after: add-learner etcd-3
    operator replaced after: add-learner etcd-3, promote etcd-3, add-learner etcd-4, promote etcd-4, remove etcd-4
--- PASS: TestNewOperatorFinishesWhatTheOldOneStarted (Ns)
ok (package)
```

Read the scale-up and scale-down lines first. Going from three to five
members adds one learner, promotes it, and only then adds the next one. Going
from five to three removes a member and deletes its Pod, one at a time. The
refusal sits in the middle: with four members, removing `etcd-4` would leave
two healthy members, and the quorum for four is three. The planner names the
numbers, so the refusal can be read without the source.

The replace line shows the rule for a lost volume. `etcd-1` is removed from
the cluster, and a new member `etcd-3` takes its place with a new data
directory. The operator never gives an old data directory to a new member
ID. A removed member that starts with its old data, and reaches the cluster,
exits with `this member has been permanently removed from the cluster`, as the
[runtime configuration guide][ref7]
describes.

The upgrade lines show the order for a rolling upgrade. The first leader is
`etcd-0`. The operator upgrades the followers, moves leadership to an
upgraded member, and upgrades the old leader last. The last test replaces the
operator twice, once after an add and once after a removal, and checks that
the new one finishes each.

### Step 4 (deliberate): a planted bug

This step is the negative control. It builds the planner with a bug, to show
that the test catches it. The file that holds the bug has a build tag, so the
normal build does not include it:

```go
//go:build bug

package etcdop

// PLANTED BUG for the lab's negative control: it counts every member that
// stays as healthy, answering or not, so a scale-down that breaks quorum is
// let through.
func healthyAfterRemoval(o Observed, voting []Member, m Member) int {
	return len(voting) - 1
}
```

With the tag on, `healthyAfterRemoval` counts every member that stays as
healthy, whether it answers or not. The refusal in `removalRefusal` then
passes, and a scale-down that breaks quorum goes through. The test for the
refusal runs with the tag, and it fails. That failure is the point of the
step.

Run it from the same directory (the transcript prefixes `cd src &&`):

```bash
go test -tags bug ./internal/etcdop/ -run 'TestPlanScaleDownRefusal' -v -count=1 2>&1 | grep -E '^(--- |    etcdop_test|FAIL|ok)' | sed -E 's/\(([0-9.]+)s\)/(Ns)/; s/^(FAIL\s+\S+)\s+[0-9.]+s$/\1/; s/etcdop_test.go:[0-9]+: //; s/^ok.*/ok (package)/' | cut -c1-230
```

<!-- gate: output -->
```
    want a refusal, got {Kind:remove-member Member:etcd-4 ID:5 To:0 Reason: Message:scaling down: removing etcd-4 from the cluster before its pod}
--- FAIL: TestPlanScaleDownRefusalWhenQuorumWouldBreak (Ns)
FAIL
FAIL    bookstore.example/etcd-operator/internal/etcdop
FAIL
```

The failing line is the test's own message. It expected a refusal and got a
`remove-member` action for `etcd-4`, which is the unsafe removal. Step 3 ran
the same test without the tag, and it passed. A test that fails on the bug and
passes without it is the evidence that the refusal is doing its job.

### Step 5: a one-node kind cluster

The step numbers in this section are the script's, so they skip the steps
that sit elsewhere in the lab script. The lab runs on one kind node. The
script prints the context it uses before it applies anything.

```bash
kind create cluster --config kind.yaml
```

<!-- gate: output -->
```
Creating cluster "p11-18-etcd" ...
Set kubectl context to "kind-p11-18-etcd"
kubectl context: kind-p11-18-etcd
  node/p11-18-etcd-control-plane condition met
```

The context is `kind-p11-18-etcd`. Every `kubectl` line below goes to this
cluster and to no other.

### Step 6: the operator image

The operator image is built `FROM scratch` and runs as user 65532. A scratch
image holds only what the build copies into it, so it has no shell and no
package manager. The script then reports the size of the image:

```bash
docker images etcd-operator --format '{{.Repository}}:{{.Tag}} {{.Size}}'
```

<!-- gate: output -->
```
etcd-operator:lab 61.6MB
```

The script loads the image into the kind node. The Deployment in step 7 sets
`runAsUser: 65532` in its own manifest, so the Pod's user is fixed by the
manifest and not left to the image.

### Step 7: the CRD, the operator, its Role and the certificates

The script applies the CRD and then one file that holds everything else the
operator needs. Its paths are under `src/deploy/`. In the example, the same
files sit under `examples/etcd-operator/deploy/`. The operator's layout is
explained in [11.02](02-operator-development.md).

```bash
kubectl apply -f src/deploy/crd.yaml
kubectl apply -f src/deploy/operator.yaml
```

<!-- gate: output -->
```
customresourcedefinition.apiextensions.k8s.io/etcdclusters.etcd.lab.bookstore.example created
namespace/p11-18-etcd created
serviceaccount/etcd-member created
serviceaccount/etcd-operator created
role.rbac.authorization.k8s.io/etcd-operator created
rolebinding.rbac.authorization.k8s.io/etcd-operator created
networkpolicy.networking.k8s.io/default-deny-ingress created
networkpolicy.networking.k8s.io/allow-etcd-from-namespace created
deployment.apps/etcd-operator created
```

This is `deploy/operator.yaml` in full. It is the file the script applies.

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: p11-18-etcd
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
---
# The etcd members run under this account. It has no Role: etcd never calls
# the Kubernetes API, and the Pods do not mount a token either.
apiVersion: v1
kind: ServiceAccount
metadata:
  name: etcd-member
  namespace: p11-18-etcd
automountServiceAccountToken: false
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: etcd-operator
  namespace: p11-18-etcd
automountServiceAccountToken: false
---
# One namespace, one Role. Nothing here reads a Secret: the operator's client
# certificate is mounted as a volume, and the members mount theirs.
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: etcd-operator
  namespace: p11-18-etcd
rules:
  - apiGroups: ["etcd.lab.bookstore.example"]
    resources: ["etcdclusters"]
    verbs: ["get", "list", "watch"]
  - apiGroups: ["etcd.lab.bookstore.example"]
    resources: ["etcdclusters/status"]
    verbs: ["get", "update", "patch"]
  - apiGroups: [""]
    resources: ["pods"]
    verbs: ["get", "list", "watch", "create", "delete", "patch"]
  - apiGroups: [""]
    resources: ["persistentvolumeclaims"]
    verbs: ["get", "list", "watch", "create", "delete"]
  - apiGroups: [""]
    resources: ["services"]
    verbs: ["get", "list", "watch", "create"]
  - apiGroups: ["policy"]
    resources: ["poddisruptionbudgets"]
    verbs: ["get", "list", "watch", "create", "update"]
  - apiGroups: ["batch"]
    resources: ["cronjobs"]
    verbs: ["get", "list", "watch", "create", "update"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: etcd-operator
  namespace: p11-18-etcd
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: Role
  name: etcd-operator
subjects:
  - kind: ServiceAccount
    name: etcd-operator
    namespace: p11-18-etcd
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny-ingress
  namespace: p11-18-etcd
spec:
  podSelector: {}
  policyTypes: ["Ingress"]
---
# Members talk to each other (2380) and the operator, the backup Job and the
# members' own etcdctl talk to them (2379). Nothing outside the namespace does.
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-etcd-from-namespace
  namespace: p11-18-etcd
spec:
  podSelector:
    matchLabels:
      app.kubernetes.io/name: etcd
  policyTypes: ["Ingress"]
  ingress:
    - from:
        - podSelector: {}
      ports:
        - {protocol: TCP, port: 2379}
        - {protocol: TCP, port: 2380}
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: etcd-operator
  namespace: p11-18-etcd
spec:
  replicas: 1
  selector:
    matchLabels: {app: etcd-operator}
  template:
    metadata:
      labels: {app: etcd-operator}
    spec:
      serviceAccountName: etcd-operator
      automountServiceAccountToken: true
      securityContext:
        runAsNonRoot: true
        runAsUser: 65532
        runAsGroup: 65532
        fsGroup: 65532
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: manager
          image: etcd-operator:lab
          imagePullPolicy: IfNotPresent
          args: ["--namespace=p11-18-etcd", "--pki-dir=/etc/etcd-operator/pki", "--settle=8s"]
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          resources:
            requests: {cpu: 20m, memory: 48Mi}
            limits: {memory: 128Mi}
          volumeMounts:
            - {name: pki, mountPath: /etc/etcd-operator/pki, readOnly: true}
            - {name: tmp, mountPath: /tmp}
      volumes:
        - name: pki
          secret:
            secretName: etcd-tls
        - name: tmp
          emptyDir: {}
```

The Namespace enforces `restricted` on its Pods. A Pod that breaks the
baseline from [01.01](../01-core-workloads/01-pods.md#baseline) is refused by
the API, so the rest of the file can rely on that.

The script reads the labels and the policies of the namespace:

```bash
kubectl get ns p11-18-etcd -o jsonpath='{.metadata.labels}{"\n"}'
kubectl -n p11-18-etcd get networkpolicy
```

<!-- gate: output -->
```
{"kubernetes.io/metadata.name":"p11-18-etcd","pod-security.kubernetes.io/audit":"restricted","pod-security.kubernetes.io/enforce":"restricted","pod-security.kubernetes.io/warn":"restricted"}
NAME                        POD-SELECTOR                  AGE
allow-etcd-from-namespace   app.kubernetes.io/name=etcd   1s
default-deny-ingress        <none>                        1s
```

The member ServiceAccount sets `automountServiceAccountToken: false` and has
no Role. etcd never calls the Kubernetes API, so a member Pod has no token.
The operator does call the API, so its token is mounted. Its Role is limited
to this namespace and has no verb on `secrets`. The certificate reaches the
operator and the members as a read-only volume, not through the API.

The Role grants `create` on `services`. The members' names under
`*.etcd.p11-18-etcd.svc` come from a headless Service, so the operator needs
to create one. The operator sets controller owner references with
`blockOwnerDeletion` on the Pods, volume claims and Services it creates. A
cluster that enforces owner-reference permission (the
`OwnerReferencesPermissionEnforcement` admission plugin, found on OpenShift
and some hardened distributions) also needs `update` on
`etcdclusters/finalizers` in this Role. kind does not enable the plugin, so
the lab's Role does not have that rule.

The first NetworkPolicy closes ingress to the namespace. The second opens
2379 (client traffic) and 2380 (peer traffic) to Pods in the same namespace
only. The lab did not test that: no Pod in another namespace tried to reach
the members, so the refusal is not recorded here. It rests on the Kubernetes
[NetworkPolicy documentation][r-netpol] and on
[02.06](../02-networking/06-network-policies.md), and it needs a network
plugin that enforces policies.

The lab uses one CA and one certificate for the whole cluster. The openssl
commands and the Secret that holds the pair are these:

```bash
openssl ecparam -name prime256v1 -genkey -noout -out ca.key && openssl req -x509 -new -key ca.key -sha256 -days 2 -subj "/CN=p11-18-etcd-ca" -out ca.crt
openssl ecparam -name prime256v1 -genkey -noout -out tls.key
openssl req -new -key tls.key -subj "/CN=p11-18-etcd" -out tls.csr
printf 'subjectAltName=DNS:*.etcd.p11-18-etcd.svc,DNS:etcd-client.p11-18-etcd.svc,DNS:localhost,IP:127.0.0.1\nextendedKeyUsage=serverAuth,clientAuth\n' > ext.cnf
openssl x509 -req -in tls.csr -CA ca.crt -CAkey ca.key -CAcreateserial -days 2 -sha256 -extfile ext.cnf -out tls.crt 2>&1 | sed 's/^Certificate request self-signature ok/csr ok/'
openssl x509 -in tls.crt -noout -ext subjectAltName,extendedKeyUsage 2>&1
kubectl -n p11-18-etcd create secret generic etcd-tls --from-file=ca.crt --from-file=tls.crt --from-file=tls.key
```

<!-- gate: output -->
```
csr ok
subject=CN=p11-18-etcd
X509v3 Subject Alternative Name: 
    DNS:*.etcd.p11-18-etcd.svc, DNS:etcd-client.p11-18-etcd.svc, DNS:localhost, IP Address:127.0.0.1
X509v3 Extended Key Usage: 
    TLS Web Server Authentication, TLS Web Client Authentication
secret/etcd-tls created
```

The certificate is valid for two days, which covers one run of the lab. Its
subject alternative names are `*.etcd.p11-18-etcd.svc`, which matches every
member's name, `etcd-client.p11-18-etcd.svc`, `localhost` and `127.0.0.1`.
It allows server and client use, because a member presents it to its peers
and to its clients.

One certificate keeps the lab to one Secret and one step. The cost is that
every member shares one key, so a leaked key speaks for all of them. The
comment above the member's flags, at line 134 of
[`build.go`](../examples/etcd-operator/internal/etcdop/build.go), says that
the peer SAN check is skipped for this reason. Production issues one
certificate per member, for example with cert-manager.

Trivy 0.76.1 reports KSV-0056 (HIGH) on the Role's `create` on `services`.
That is not one of the gate's five core checks (KSV-0012, KSV-0014,
KSV-0001, KSV-0003 and KSV-0030), which pass on this file, and the finding is
accepted in the exceptions registry with its reason. The operator creates two
Services, the headless one and `etcd-client`. Dropping the verb would mean
creating both Services by hand before the operator starts.

The script waits for the Deployment, then asks what the operator's account
may do:

```bash
kubectl -n p11-18-etcd rollout status deploy/etcd-operator --timeout=180s
kubectl auth can-i get secrets -n p11-18-etcd --as=system:serviceaccount:p11-18-etcd:etcd-operator
kubectl auth can-i delete pods -n p11-18-etcd --as=system:serviceaccount:p11-18-etcd:etcd-operator
kubectl auth can-i create pods -n kube-system --as=system:serviceaccount:p11-18-etcd:etcd-operator
```

<!-- gate: output -->
```
Waiting for deployment "etcd-operator" rollout to finish: 0 of 1 updated replicas are available...
deployment "etcd-operator" successfully rolled out
no
yes
no
```

The account reads no secret, can delete Pods in its namespace, and cannot
create Pods in `kube-system`.

### Step 8: three members from a static initial cluster

The cluster is an `EtcdCluster`, a resource the operator defines. Its `image`
is pinned by digest, with the tag in front for a reader. The digest is the
index digest of the `3.6.18-0` tag on `registry.k8s.io/etcd`. The tag list is
at <https://registry.k8s.io/v2/etcd/tags/list>.

`replicas` is the number of voting members. `version` names the etcd release
the cluster runs, and step 13 changes it. `storageSize` gives each member its
own volume, and the PVCs appear below as `data-etcd-0` to `data-etcd-2`.
`tlsSecret` is the Secret from step 7. `backup.schedule` is a cron expression,
and step 14 shows the Job it creates.

```bash
kubectl -n p11-18-etcd apply -f - <<'YAML'
apiVersion: etcd.lab.bookstore.example/v1alpha1
kind: EtcdCluster
metadata:
  name: etcd
  namespace: p11-18-etcd
spec:
  replicas: 3
  image: registry.k8s.io/etcd:3.6.18-0@sha256:476376559da943bafe3b507f7066837a7d8e056bac011e81ccea36b1629055e3
  version: 3.6.18
  storageSize: 256Mi
  tlsSecret: etcd-tls
  backup:
    schedule: "17 3 * * *"
YAML
```

<!-- gate: output -->
```
etcdcluster.etcd.lab.bookstore.example/etcd created
three voting members answer: reached after about 7 second(s)
```

The three voting members answer about seven seconds after the apply. Next the
script checks the resource and the Pods:

```bash
kubectl -n p11-18-etcd get etcdcluster etcd
kubectl -n p11-18-etcd get pods -o wide --no-headers | awk '{print $1, $2, $3}'
```

<!-- gate: output -->
```
NAME   REPLICAS   AVAILABLE   BLOCKED   STEP
etcd   3          True        False     
etcd-0 0/1 Running
etcd-1 1/1 Running
etcd-2 0/1 Running
etcd-operator-6dff55f6c7-fcdcq 1/1 Running
```

`AVAILABLE` is True because a quorum answers. `BLOCKED` is False, so no step
is refused.

The lab defines `ec`, which runs `etcdctl` in the lowest-numbered running
member Pod as `kubectl exec POD -c etcd -- etcdctl ARGS`. The member table and
the endpoint status below come from it. There are three voting members, all
started. The endpoint status shows one leader, `etcd-2`, and one version,
3.6.18, on every member.

<!-- gate: output -->
```
        ID        | STATUS  |  NAME  | IS LEARNER 
 48dcdb731372cf98 | started | etcd-0 |      false 
 ccfc58498d112183 | started | etcd-2 |      false 
 fefa276c9e961a89 | started | etcd-1 |      false 
etcd-0  3.6.18  follower    voting
etcd-1  3.6.18  follower    voting
etcd-2  3.6.18  leader  voting
```

Each member starts with the full list of its three peers and with
`--initial-cluster-state=new`:

```bash
kubectl -n p11-18-etcd get pod etcd-0 -o jsonpath='{.spec.containers[0].args}' | jq -r '.[] | select(startswith("--initial-cluster") or startswith("--name"))'
```

<!-- gate: output -->
```
--name=etcd-0
--initial-cluster=etcd-0=https://etcd-0.etcd.p11-18-etcd.svc:2380,etcd-1=https://etcd-1.etcd.p11-18-etcd.svc:2380,etcd-2=https://etcd-2.etcd.p11-18-etcd.svc:2380
--initial-cluster-state=new
--initial-cluster-token=p11-18-etcd-etcd
```

The list is fixed when the cluster is created, so no member finds another at
boot. That is what makes the bootstrap static.

`new` is only for these first members. A member that the operator adds later,
as a learner for a scale-up or as a replacement, and a member whose Pod is
recreated, starts with `--initial-cluster-state=existing`, and its
`--initial-cluster` names every current member plus itself. Starting a late
member with `new` would make it form a second cluster of its own. etcd's
[runtime reconfiguration guide][r-etcd-rt] states the rule, and the comment on
`buildPod` in [build.go](../examples/etcd-operator/internal/etcdop/build.go)
repeats it (`reconciler.go` passes `"new"` only in the bootstrap pass). The lab
does not print a later member's arguments, so the `existing` case is the code
and the guide, not a recorded output.

```bash
kubectl -n p11-18-etcd get etcdcluster etcd -o json | jq -c '.status | {bootstrapped, nextMember, leader: (.leader | length > 0), members: [.members[] | [.name, .healthy, (.leader // false), .version]]}'
```

<!-- gate: output -->
```
{"bootstrapped":true,"nextMember":3,"leader":true,"members":[["etcd-0",true,false,"3.6.18"],["etcd-1",true,false,"3.6.18"],["etcd-2",true,true,"3.6.18"]]}
```

`bootstrapped` is true, and `nextMember` is 3. The next member the operator
adds is `etcd-3`, as step 9 shows. Last, the script writes a key and reads it
back:

```bash
ec put /bookstore/orders/1 paid && ec get /bookstore/orders/1
```

<!-- gate: output -->
```
OK
/bookstore/orders/1
paid
```

### Step 8b (deliberate): a Pod with the CA but no client certificate

This failure is deliberate. The Pod mounts only `ca.crt` from the Secret. It
can check the members' certificate, but it has no client certificate or key,
so the members refuse it. Everything else in the Pod follows the baseline in
[01.01](../01-core-workloads/01-pods.md#baseline): a dedicated ServiceAccount
with no token, a non-root user and group, the `RuntimeDefault` seccomp
profile, no privilege escalation, a read-only root filesystem, all
capabilities dropped and a memory limit. Its one volume is read-only, and its
`items` list keeps the key and the certificate out of the Pod. The Pod leaves
out the `/tmp` emptyDir that the baseline lists: it runs one `etcdctl`
command against the network, and it ran with a read-only root filesystem as
shown here.

```bash
kubectl -n p11-18-etcd apply -f - <<'YAML'
apiVersion: v1
kind: Pod
metadata:
  name: etcd-noclient
  namespace: p11-18-etcd
spec:
  serviceAccountName: etcd-member
  automountServiceAccountToken: false
  restartPolicy: Never
  securityContext:
    runAsNonRoot: true
    runAsUser: 65532
    runAsGroup: 65532
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: etcdctl
      image: registry.k8s.io/etcd:3.6.18-0@sha256:476376559da943bafe3b507f7066837a7d8e056bac011e81ccea36b1629055e3
      command: ["etcdctl", "--endpoints=https://etcd-client.p11-18-etcd.svc:2379", "--cacert=/pki/ca.crt", "--command-timeout=8s", "member", "list"]
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
      resources:
        requests: {cpu: 10m, memory: 32Mi}
        limits: {memory: 64Mi}
      volumeMounts:
        - {name: pki, mountPath: /pki, readOnly: true}
  volumes:
    - name: pki
      secret:
        secretName: etcd-tls
        items:
          - {key: ca.crt, path: ca.crt}
YAML
```

<!-- gate: output -->
```
pod/etcd-noclient created
the Pod has failed: reached after about 10 second(s)
```

The script reads the Pod's log and then deletes the Pod:

```bash
kubectl -n p11-18-etcd logs etcd-noclient | grep -v '^{' | head -2
kubectl -n p11-18-etcd logs etcd-noclient | jq -rR 'fromjson? | .error // empty' | sed -E 's/.*(remote error: tls: [a-z ]+).*/\1/' | sort -u | head -2
kubectl -n p11-18-etcd delete pod etcd-noclient --wait=false
```

<!-- gate: output -->
```
Error: context deadline exceeded
remote error: tls: certificate required
pod "etcd-noclient" deleted from p11-18-etcd namespace
```

The first line is etcdctl's error after its 8 second command timeout. The
second is the alert the member sent back, which the client's log keeps. The
third line confirms the delete.

### Step 9: scale 3 to 5, one learner at a time

The scale-up adds `etcd-3`, then `etcd-4`, one at a time. Each new member
starts as a learner, its Pod starts, and it is promoted only after it has
caught up. Three facts govern this:

- A learner does not vote and does not count toward quorum. It rejects client
  requests except serializable reads and the member status API. See the
  [learner design](https://etcd.io/docs/v3.6/learning/design-learner/).
- Promotion is refused until the learner is in sync. etcd answers
  `etcdserver: can only promote a learner member which is in sync with leader`.
  The server compares the learner's match index with the leader's and uses a
  threshold of 0.9. See
  [server.go][server-go].
- A second learner is refused while the first is still there:
  `etcdserver: too many learner members in cluster`. The 11.08 lab transcript
  shows the same error at line 621. The by-hand commands for these steps are
  in [11.08](08-ha-control-plane-and-etcd.md).

```bash
kubectl -n p11-18-etcd patch etcdcluster etcd --type=merge -p '{"spec":{"replicas":5}}'
```

<!-- gate: output -->
```
etcdcluster.etcd.lab.bookstore.example/etcd patched
member list: etcd-0 etcd-1 etcd-2 etcd-3(learner)
member list: etcd-0 etcd-1 etcd-2 etcd-3 etcd-4(learner)
member list: etcd-0 etcd-1 etcd-2 etcd-3 etcd-4
five voting members answer: reached after about 0 second(s)
the five Pods are Ready: reached after about 0 second(s)
```

The script prints the member names after each step. The operator's log for
the scale-up is:

<!-- gate: output -->
```
add-learner etcd-3
create-pod etcd-3
promote etcd-3
add-learner etcd-4
create-pod etcd-4
promote etcd-4
```

The member table has five voting members:

<!-- gate: output -->
```
        ID        | STATUS  |  NAME  | IS LEARNER 
 48dcdb731372cf98 | started | etcd-0 |      false 
 c2413ff4c056ee3f | started | etcd-3 |      false 
 ccfc58498d112183 | started | etcd-2 |      false 
 d9377875fa229ef1 | started | etcd-4 |      false 
 fefa276c9e961a89 | started | etcd-1 |      false 
```

The PodDisruptionBudget has moved to `minAvailable` 3. With five members, two
may be disrupted at once.

```bash
kubectl -n p11-18-etcd get pdb etcd
```

<!-- gate: output -->
```
NAME   MIN AVAILABLE   MAX UNAVAILABLE   ALLOWED DISRUPTIONS   AGE
etcd   3               N/A               2                     33s
```

The key written in step 8 is still there, so the data survives the scale-up.

```bash
ec get /bookstore/orders/1
```

<!-- gate: output -->
```
/bookstore/orders/1
paid
```

### Step 9b (deliberate): an even replica count

This refusal is deliberate. The API server refuses the patch before the
operator sees it:

```bash
kubectl -n p11-18-etcd patch etcdcluster etcd --type=merge -p '{"spec":{"replicas":4}}'
```

<!-- gate: output -->
```
The EtcdCluster "etcd" is invalid: spec.replicas: Invalid value: 4: replicas must be odd: an even size adds a member and no fault tolerance
```

Quorum is more than half the members. Four members need three to agree, so
they survive one failure, which three members already do. The fourth member
adds a machine that can fail and no tolerance. The
[etcd FAQ](https://etcd.io/docs/v3.6/faq/) gives the rule for quorum and for
odd sizes.

### Step 10 (deliberate): two members break and the scale-down is refused

The script breaks two members by giving their Pods an image that does not
exist. Their Pods still exist and so do their volumes, so this is not a lost
volume. The two members are in the member list and do not answer. Three of
five members still answer. The scale-down to three
asks the operator to remove `etcd-4`.

```bash
kubectl -n p11-18-etcd set image pod/etcd-1 etcd=registry.invalid/etcd:none
kubectl -n p11-18-etcd set image pod/etcd-2 etcd=registry.invalid/etcd:none
```

<!-- gate: output -->
```
pod/etcd-1 image updated
pod/etcd-2 image updated
three of five members answer: reached after about 4 second(s)
```

```bash
kubectl -n p11-18-etcd patch etcdcluster etcd --type=merge -p '{"spec":{"replicas":3}}'
```

<!-- gate: output -->
```
etcdcluster.etcd.lab.bookstore.example/etcd patched
the operator refuses: reached after about 4 second(s)
```

The script then reads the resource, its conditions, the Pods and the member
count:

```bash
kubectl -n p11-18-etcd get etcdcluster etcd
kubectl -n p11-18-etcd get etcdcluster etcd -o json | jq -r '.status.conditions[] | select(.type == "Blocked" or .type == "Available") | "\(.type)=\(.status) reason=\(.reason): \(.message)"'
kubectl -n p11-18-etcd get pods --no-headers | awk '{print $1, $2, $3}'
ec member list -w json | jq -r '.members | length | "members in etcd: \(.)"'
```

<!-- gate: output -->
```
NAME   REPLICAS   AVAILABLE   BLOCKED   STEP
etcd   3          True        True      blocked: removing etcd-4 would leave 2 healthy of 4 members; quorum for 4 is 3
Available=True reason=QuorumHealthy: 3 of 5 voting members healthy; quorum is 3
Blocked=True reason=ScaleDownUnsafe: removing etcd-4 would leave 2 healthy of 4 members; quorum for 4 is 3
etcd-0 1/1 Running
etcd-1 0/1 CrashLoopBackOff
etcd-2 0/1 ImagePullBackOff
etcd-3 1/1 Running
etcd-4 1/1 Running
etcd-operator-6dff55f6c7-fcdcq 1/1 Running
members in etcd: 5
```

`Available` stays True, since three of five voting members are healthy and
quorum is three. `Blocked` gives the reason for the refusal. The Pods show the
two broken members: `etcd-2` is in ImagePullBackOff, and `etcd-1` is in
CrashLoopBackOff.

The operator removes the highest-numbered member that is not the leader. Here
that is `etcd-4`. Removing it would leave four members with two healthy, and
the quorum for four is three. So the operator refuses and takes no step. The
lab's `oplog_new` helper printed no line during the refusal.

A smarter operator could remove an unhealthy member first. Removing `etcd-2`
would leave four members with three healthy, and then the scale-down could
go ahead. This operator does not do that. Choosing which member is broken is
a judgement made during an outage, and a wrong guess removes a member that
could have come back. A fixed rule is easy to check, and the cost of refusing
is a delayed scale-down.

### Step 10b: the Pods are repaired and the scale-down goes through

The two Pods are repaired by hand, with their image set back to the pinned
digest. Once three members answer and nothing is in progress, the same
scale-down request goes through. The operator removes `etcd-4`, then `etcd-3`.
For each one it removes the member, deletes the Pod and deletes the PVC.

```bash
kubectl -n p11-18-etcd set image pod/etcd-1 etcd=registry.k8s.io/etcd:3.6.18-0@sha256:476376559da943bafe3b507f7066837a7d8e056bac011e81ccea36b1629055e3
kubectl -n p11-18-etcd set image pod/etcd-2 etcd=registry.k8s.io/etcd:3.6.18-0@sha256:476376559da943bafe3b507f7066837a7d8e056bac011e81ccea36b1629055e3
```

<!-- gate: output -->
```
pod/etcd-1 image updated
pod/etcd-2 image updated
three voting members answer, nothing in progress: reached after about 7 second(s)
```

```bash
kubectl -n p11-18-etcd get pods,pvc --no-headers | awk '{print $1, $2}'
kubectl -n p11-18-etcd get etcdcluster etcd -o json | jq -r '.status.conditions[] | select(.type == "Blocked") | "\(.type)=\(.status) reason=\(.reason)"'
kubectl -n p11-18-etcd get pdb etcd
```

<!-- gate: output -->
```
remove-member etcd-4
delete-pod etcd-4
delete-pvc etcd-4
remove-member etcd-3
delete-pod etcd-3
delete-pvc etcd-3
etcd-0 etcd-1 etcd-2
pod/etcd-0 1/1
pod/etcd-1 1/1
pod/etcd-2 1/1
pod/etcd-operator-6dff55f6c7-fcdcq 1/1
persistentvolumeclaim/data-etcd-0 Bound
persistentvolumeclaim/data-etcd-1 Bound
persistentvolumeclaim/data-etcd-2 Bound
persistentvolumeclaim/etcd-backup Pending
Blocked=False reason=NothingBlocked
NAME   MIN AVAILABLE   MAX UNAVAILABLE   ALLOWED DISRUPTIONS   AGE
etcd   2               N/A               1                     60s
```

Removing the PVC is part of the repair, not a tidy-up. etcd does not reuse the
data of a removed member. If a removed member starts with its old data and
connects, it exits with `this member has been permanently removed from the
cluster. Exiting.` See the [runtime configuration guide][runtime-config]. That
guide also describes `--strict-reconfig-check`, which is on by default. It
refuses a membership change that would leave fewer started members than a
quorum of the reconfigured cluster. The operator's own check comes first, as
step 10 showed, and etcd's check is a backstop behind it. Item 2 of [What did
not work the first time](#what-did-not-work-the-first-time) is that backstop
firing, as `etcdserver: unhealthy cluster`.

The PodDisruptionBudget is back to `minAvailable: 2`, which lets one member
be disrupted at a time. The PVC `etcd-backup` stays Pending because no Pod
mounts it yet.

### Step 11 (deliberate): a member whose volume is gone is replaced

Step 10b left three voting members. This step takes one of them away for good.
The lab picks a follower, `etcd-2`. Which members are left after step 10b
depends on who leads, so the lab reads the list first. `mt` and `oplog_new`
are helpers in [the lab script][r-lab]. `mt` prints the member list as a
table, and `oplog_new` prints the operator's log lines since the last call.

```bash
mt
```

<!-- gate: output -->
```
        ID        | STATUS  |  NAME  | IS LEARNER 
 48dcdb731372cf98 | started | etcd-0 |      false 
 ccfc58498d112183 | started | etcd-2 |      false 
 fefa276c9e961a89 | started | etcd-1 |      false 
```

The script deletes the claim that holds `etcd-2`'s data, then the Pod. Both
deletes return at once, because of `--wait=false`.

```bash
kubectl -n p11-18-etcd delete pvc data-etcd-2 --wait=false
kubectl -n p11-18-etcd delete pod etcd-2 --wait=false
```

<!-- gate: output -->
```
persistentvolumeclaim "data-etcd-2" deleted from p11-18-etcd namespace
pod "etcd-2" deleted from p11-18-etcd namespace
```

<!-- gate: output -->
```
member list: etcd-0 etcd-1 etcd-2
member list: etcd-0 etcd-1 etcd-5(learner)
member list: etcd-0 etcd-1 etcd-5
the old member is gone and three voting members answer: reached after about 0 second(s)
```

The operator replaces the member and does not repair it. Its log shows four
steps, in this order:

```bash
oplog_new
```

<!-- gate: output -->
```
remove-member etcd-2
add-learner etcd-5
create-pod etcd-5
promote etcd-5
```

This is the order that etcd's [runtime reconfiguration guide][r-etcd-rt]
gives for a failed member: remove it, then add a new member in its place. The
new member joins as a learner, which does not vote, and it is promoted only
once it is in sync. The guide also says to change one member at a time and to
check that each one starts before the next is added.

The member list shows the change. `etcd-2` had ID `ccfc58498d112183`. Its
replacement, `etcd-5`, has a new ID:

```bash
mt
```

<!-- gate: output -->
```
        ID        | STATUS  |  NAME  | IS LEARNER 
 48dcdb731372cf98 | started | etcd-0 |      false 
 605ddc1389ecf343 | started | etcd-5 |      false 
 fefa276c9e961a89 | started | etcd-1 |      false 
```

The claim `data-etcd-5` is new. The claim `data-etcd-2` never comes back, and
the other two data claims are still bound:

```bash
kubectl -n p11-18-etcd get pods,pvc --no-headers | awk '{print $1, $2}'
ec get /bookstore/orders/1
```

<!-- gate: output -->
```
pod/etcd-0 1/1
pod/etcd-1 1/1
pod/etcd-5 1/1
pod/etcd-operator-6dff55f6c7-fcdcq 1/1
persistentvolumeclaim/data-etcd-0 Bound
persistentvolumeclaim/data-etcd-1 Bound
persistentvolumeclaim/data-etcd-5 Bound
persistentvolumeclaim/etcd-backup Pending
```

<!-- gate: output -->
```
/bookstore/orders/1
paid
```

The key is still there, so the data is intact. The last line confirms the
membership change:

<!-- gate: output -->
```
the old member ID is not in the member list any more
```

The number `5` comes from the operator's bookkeeping, not from the member
count. The cluster's status keeps `nextMember`, which only grows. The operator
writes the highest member number it has seen into that field before it takes
any step. The source comment says: "The highest member number seen is written
down before any step, so a number that a removal frees is never handed to a
new member." So `etcd-2` is never reused. The old data directory cannot join
the cluster again either. The etcd guide says a removed member whose data
directory is started and connected exits with "this member has been
permanently removed from the cluster".

### Step 12 (deliberate): the PodDisruptionBudget, a drain and a direct delete

The PodDisruptionBudget for this three-member etcd sets `minAvailable: 2`, the
quorum size for three members. The [PDB task page][r-pdb] suggests the quorum
size for a multi-instance etcd. The PDB basics are in
[chapter 06.05](../06-production-readiness/05-reliability-and-disruptions.md).

```bash
kubectl -n p11-18-etcd get pdb etcd -o jsonpath='{"minAvailable="}{.spec.minAvailable}{" unhealthyPodEvictionPolicy="}{.spec.unhealthyPodEvictionPolicy}{" disruptionsAllowed="}{.status.disruptionsAllowed}{"\n"}'
```

<!-- gate: output -->
```
minAvailable=2 unhealthyPodEvictionPolicy=IfHealthyBudget disruptionsAllowed=1
```

`disruptionsAllowed=1` means one member may be taken away at a time, because
three are healthy and two must stay. `unhealthyPodEvictionPolicy` covers a Pod
that runs but is not healthy. `IfHealthyBudget` is the default. Under it, such
a Pod can be evicted only if the application is not disrupted. The field has
been stable since Kubernetes 1.31. The [PDB task page][r-unh] describes the
other value, `AlwaysAllow`.

This step proves the budget in steady state only. `minAvailable` is the
quorum of the voting members, but the selector matches every etcd Pod,
including a learner's Pod, and the readiness probe leaves out the
`non_learner` check, so a learner is Ready. During a scale-up with three
voting members and one Ready learner, `minAvailable` is 2 and four Pods are
healthy, so the budget allows two evictions. Evicting two voters leaves one
voter and the learner, and quorum is lost. Until the learner is promoted, the
budget is not a quorum guarantee. An operator that scales while a drain runs
should pause one of them. The lab does not do that, and it does not test it.

Next, a drain. A drain cordons a node and evicts its Pods through the Eviction
API, which checks the budget. The lab limits the drain to the etcd Pods with
`--pod-selector`. This step is deliberate, to show the budget working:

```bash
# deliberate: kubectl drain evicts through the Eviction API; the first eviction is allowed, the others are refused until the member is back
kubectl drain p11-18-etcd-control-plane --pod-selector=app.kubernetes.io/name=etcd --ignore-daemonsets --delete-emptydir-data --timeout=40s 2>&1 | grep -E '^(node/.* cordoned|evicting pod |pod/.* evicted|error when evicting pods.*violate)' | sed -E 's/^error when evicting pods\/"([a-z0-9-]+)".*(Cannot evict pod as it would violate the pod.s disruption budget\.).*/refused: \1: \2/' | sort -u
```

<!-- gate: output -->
```
evicting pod p11-18-etcd/etcd-0
evicting pod p11-18-etcd/etcd-1
evicting pod p11-18-etcd/etcd-5
node/p11-18-etcd-control-plane cordoned
pod/etcd-5 evicted
refused: etcd-0: Cannot evict pod as it would violate the pod's disruption budget.
refused: etcd-1: Cannot evict pod as it would violate the pod's disruption budget.
```

One eviction fit the budget, because three members were healthy. A second
would leave one member, below the floor of two, so it was refused. The
`sort -u` at the end is why the lines come out in name order.

The evicted Pod has nowhere to go. The lab cluster has one node, and it is
cordoned, so `etcd-5` waits as Pending:

```bash
kubectl -n p11-18-etcd get pods --no-headers | awk '{print $1, $2, $3}'
```

<!-- gate: output -->
```
etcd-0 1/1 Running
etcd-1 1/1 Running
etcd-5 0/1 Pending
etcd-operator-6dff55f6c7-fcdcq 1/1 Running
```

The lab uncordons the node, and the cluster is whole again:

```bash
kubectl uncordon p11-18-etcd-control-plane
```

<!-- gate: output -->
```
node/p11-18-etcd-control-plane uncordoned
```

<!-- gate: output -->
```
three voting members answer, nothing in progress: reached after about 1 second(s)
```

The budget does not cover a direct delete. `kubectl delete pod` does not use
the Eviction API, so no budget check runs. The [disruptions page][r-dis] says
that "deleting deployments or pods bypasses Pod Disruption Budgets".
Involuntary disruptions, such as a node failure, cannot be prevented by a
budget either, though they do count against it. This part is deliberate too.
It deletes two members with no check:

```bash
# what a PodDisruptionBudget does not stop: deleting Pods directly does not ask it
kubectl -n p11-18-etcd delete pod etcd-0 etcd-1  --wait=false
```

<!-- gate: output -->
```
pod "etcd-0" deleted from p11-18-etcd namespace
pod "etcd-1" deleted from p11-18-etcd namespace
```

<!-- gate: output -->
```
quorum reported lost: reached after about 2 second(s)
three voting members answer again, from the same volumes: reached after about 20 second(s)
```

The lab's wait for `Available=False` on the EtcdCluster saw the loss of quorum
within about 2 seconds. The operator added no member. It started both Pods
again on their existing volumes, and no new claim appeared:

```bash
kubectl -n p11-18-etcd get pods,pvc --no-headers | awk '{print $1, $2}'
ec get /bookstore/orders/1
```

<!-- gate: output -->
```
pod/etcd-0 0/1
pod/etcd-1 1/1
pod/etcd-5 1/1
pod/etcd-operator-6dff55f6c7-fcdcq 1/1
persistentvolumeclaim/data-etcd-0 Bound
persistentvolumeclaim/data-etcd-1 Bound
persistentvolumeclaim/data-etcd-5 Bound
persistentvolumeclaim/etcd-backup Pending
```

<!-- gate: output -->
```
/bookstore/orders/1
paid
```

The listing shows `etcd-0` at `0/1`, even though the three members answered
within the wait. The value is still `paid`. The budget guarded the drain, not
the deletes. For planned maintenance, drain the node and let the budget
decide. A direct delete gives no such check.

### Step 13: a rolling upgrade from 3.6.18 to 3.7.0, after a deliberate refusal

The lab first asks for an upgrade the operator must refuse. The leader before
the upgrade is `etcd-5`:

<!-- gate: output -->
```
the leader before the upgrade: etcd-5
```

The request sets the image to the 3.7.0 digest and the version to 3.8.0. The
operator checks the version against the running 3.6 cluster:

```bash
kubectl -n p11-18-etcd patch etcdcluster etcd --type=merge -p '{"spec":{"image":"registry.k8s.io/etcd:3.7.0-0@sha256:6ecefbe2510c4a30573a62a4d6dd175acf881ca67003fcd91849a16df7a724d5","version":"3.8.0"}}'
```

<!-- gate: output -->
```
etcdcluster.etcd.lab.bookstore.example/etcd patched
```

<!-- gate: output -->
```
the operator refuses: reached after about 0 second(s)
```

The refusal is written to the EtcdCluster status as a `Blocked` condition:

```bash
kubectl -n p11-18-etcd get etcdcluster etcd -o json | jq -r '.status.conditions[] | select(.type == "Blocked") | "\(.type)=\(.status) reason=\(.reason): \(.message)"'
```

<!-- gate: output -->
```
Blocked=True reason=UpgradeUnsupported: the cluster runs etcd 3.6 and spec.version is 3.8.0; etcd supports upgrading one minor version at a time, and no downgrade here
```

The Pods are untouched, and each still runs 3.6.18:

```bash
kubectl -n p11-18-etcd get pods -o json | jq -r '.items[] | "\(.metadata.name) \(.spec.containers[0].image | sub("@.*"; ""))"'
```

<!-- gate: output -->
```
etcd-0 registry.k8s.io/etcd:3.6.18-0
etcd-1 registry.k8s.io/etcd:3.6.18-0
etcd-5 registry.k8s.io/etcd:3.6.18-0
etcd-operator-6dff55f6c7-fcdcq etcd-operator:lab
```

The refusal enforces etcd's rule that an upgrade moves one minor version at
a time. The lab keeps it as a deliberate check. The check compares
`spec.version` with what the members report. It cannot tell whether the image
really is that version, so keep the two in step. Next, the version is
corrected to the one the image runs. The image digest is already 3.7.0, so
only the version changes:

```bash
# deliberate refusal over; the version is corrected to the one the image runs
kubectl -n p11-18-etcd patch etcdcluster etcd --type=merge -p '{"spec":{"version":"3.7.0"}}'
```

<!-- gate: output -->
```
etcdcluster.etcd.lab.bookstore.example/etcd patched
```

<!-- gate: output -->
```
every member on 3.7.0, nothing in progress: reached after about 36 second(s)
```

Now the operator does the rolling upgrade. The log gives the order:

```bash
oplog_new
```

<!-- gate: output -->
```
update-image etcd-0
update-image etcd-1
move-leader etcd-0
update-image etcd-5
```

The two followers go first. Leadership then moves to `etcd-0`, which is
already on 3.7.0, and the old leader, `etcd-5`, goes last.

Why the leader goes last is reasoning, not something this lab measured.
Restarting the leader forces an election, and writes wait until a new leader
exists. Moving leadership first makes that a deliberate transfer to a member
that already runs the new version, and the old leader then restarts as a
follower. Restarting the leader early could also hand leadership to a member
that has not been upgraded yet. The lab did not time a write across a
restart, so it shows the order and not the saving.

The health rows the lab prints come from `endpoint status` for the whole
cluster, and they show every member on 3.7.0:

<!-- gate: output -->
```
etcd-0  3.7.0   leader  voting
etcd-1  3.7.0   follower    voting
etcd-5  3.7.0   follower    voting
```

Each Pod restarts once. The operator patches the image of each Pod in place
instead of replacing the Pod. A [Pod update][r-pods] may change only a few
fields, and the container image is one of them. The restart count shows one
restart per member:

```bash
kubectl -n p11-18-etcd get pods -o json | jq -r '.items[] | "\(.metadata.name) \(.spec.containers[0].image | sub("@.*"; "")) restarts=\(.status.containerStatuses[0].restartCount)"'
ec get /bookstore/orders/1
```

<!-- gate: output -->
```
etcd-0 registry.k8s.io/etcd:3.7.0-0 restarts=1
etcd-1 registry.k8s.io/etcd:3.7.0-0 restarts=1
etcd-5 registry.k8s.io/etcd:3.7.0-0 restarts=1
etcd-operator-6dff55f6c7-fcdcq etcd-operator:lab restarts=0
```

<!-- gate: output -->
```
/bookstore/orders/1
paid
```

From the corrected version to every member on 3.7.0 took 36 seconds in this
run. That includes the waits between members, which are gated in two ways.

The first gate is the settle time. After each member is upgraded, the operator
waits until the cluster has had no change for the settle time. A change here
is one the operator made or a leader change. The lab's operator runs with
`--settle=8s`, set in its Deployment. The flag's default in the source is ten
seconds.

The second gate is the leader check. The operator writes the leader it sees to
`status.leader`. When that ID changes, it records the time in
`status.lastChange`. The next step waits until `lastChange` is older than the
settle time, and the plan's wait message is "waiting for the cluster to
settle before the next member". So the `move-leader` step holds the next
restart until the new leader has been stable for the settle time. When an
upgrade seems to stop, read `status.leader` and `status.lastChange` first.

The [3.7 upgrade guide][r-up37] sets the rules this order relies on:

- All 3.6 members must be on 3.6.11 or later first. The lab's members were on
  3.6.18.
- The upgrade moves one minor version at a time.
- The cluster is only considered upgraded once all its members are on 3.7.
- While one member is on 3.6, a binary rollback works. After the last member
  moves, only the snapshot or the downgrade guide remain. Take a snapshot
  first.
- The 23 deprecated `--experimental-*` flags are removed. The operator uses
  none of them.

Read the guide before you upgrade a cluster of your own. The lab shows the
operator's order and its gates, and the guide tells you what to check at
each step.

### Step 14: a snapshot Job from the CronJob the operator owns

The operator also owns a CronJob, `etcd-backup`, in the lab namespace. It
runs every day at 03:17 (`17 3 * * *`). Its Pod template has an init
container that runs `etcdctl snapshot save /backup/snapshot.db` against the
members through the `etcd-client` Service. A second container, `verify`, runs
`etcdutl snapshot status` on the file. The template carries the baseline and
mounts a backup PersistentVolumeClaim, `etcd-backup`, that keeps the file.

You do not have to wait for the schedule. Create a Job from the CronJob and
wait for it to finish:

```bash
kubectl -n p11-18-etcd get cronjob etcd-backup
kubectl -n p11-18-etcd create job etcd-backup-manual --from=cronjob/etcd-backup
kubectl -n p11-18-etcd wait --for=condition=complete job/etcd-backup-manual --timeout=180s
```

<!-- gate: output -->
```
NAME          SCHEDULE     TIMEZONE   SUSPEND   ACTIVE   LAST SCHEDULE   AGE
etcd-backup   17 3 * * *   <none>     False     0        <none>          2m58s
job.batch/etcd-backup-manual created
job.batch/etcd-backup-manual condition met
```

Read the `verify` container's log, then check that the claim is still
Bound:

```bash
kubectl -n p11-18-etcd logs job/etcd-backup-manual -c verify
kubectl -n p11-18-etcd get pvc etcd-backup --no-headers | awk '{print $1, $2}'
```

<!-- gate: output -->
```
┌──────────┬──────────┬────────────┬────────────┬─────────┐
│   HASH   │ REVISION │ TOTAL KEYS │ TOTAL SIZE │ VERSION │
├──────────┼──────────┼────────────┼────────────┼─────────┤
│ 607b2b36 │        2 │          1 │      29 kB │   3.7.0 │
└──────────┴──────────┴────────────┴────────────┴─────────┘
etcd-backup Bound
```

The table is the `etcdutl` report for the file. It holds revision 2, one key,
and reports version 3.7.0. In this lab the snapshot is taken after the
upgrade, so it is a 3.7.0 snapshot and not a rollback point. The operator does
not take or require a snapshot before step 13. Take one yourself first, as the
upgrade guide says.

`etcdctl snapshot save` writes to `<path>.part` and renames the file only
when the save succeeds. A failed run leaves the last good file in place
([v3_snapshot.go at v3.6.18][snap-go]). The 3.7 upgrade guide tells you to
take a snapshot before you upgrade ([upgrade guide][upg37]).

The Job writes one file. Every run overwrites `/backup/snapshot.db`, and
nothing keeps older copies. There is no retention. If the volume is lost,
the snapshot goes with it, and there is no earlier one to fall back on. A
real backup needs copies kept off the cluster, with an age you can name.

The restore is not run in this lab. In four lines, the shape is:

1. Stop every member of the cluster.
2. Run `etcdutl snapshot restore` once per member, each on its own new data
   directory, with that member's `--name` and an `--initial-cluster` that
   names all the members.
3. Start a new cluster from that directory, with new member IDs.
4. Repoint the clients at the new cluster.

The steps, and why the member IDs change, are in
[19.06][ch1906].
The section [Cited, not run](#cited-not-run) below lists what it covers.

### Step 15 (deliberate): the operator is killed mid-scale

Ask for five members. The operator adds one member at a time, and each new
member joins first as a learner. A learner is in the member list but does
not vote yet ([learner design][learner]).

```bash
kubectl -n p11-18-etcd patch etcdcluster etcd --type=merge -p '{"spec":{"replicas":5}}'
```

<!-- gate: output -->
```
etcdcluster.etcd.lab.bookstore.example/etcd patched
```

The script then polls until a learner shows up in the member list. Here it
showed up almost at once:

<!-- gate: output -->
```
a learner is in the member list: reached after about 0 second(s)
```

Now the kill. The lab's `mem` helper prints the member list and then the
Pods. At this point the list was `etcd-0 etcd-1 etcd-5 etcd-6(learner)`, and
no Pod existed for `etcd-6`. The operator was killed with a force delete:

```bash
kubectl -n p11-18-etcd delete pod -l app=etcd-operator --grace-period=0 --force 2>&1 | grep -v Warning
```

<!-- gate: output -->
```
etcd-0 etcd-1 etcd-5 etcd-6(learner)
etcd-0 1/1 Running
etcd-1 1/1 Running
etcd-5 1/1 Running
etcd-backup-manual-cf96g 0/1 Completed
etcd-operator-6dff55f6c7-fcdcq 1/1 Running
pod "etcd-operator-6dff55f6c7-fcdcq" force deleted from p11-18-etcd namespace
```

The operator Deployment brought up a new Pod in about one second. The cluster
had five voting members again after about 13 seconds:

<!-- gate: output -->
```
a new operator Pod is running: reached after about 1 second(s)
five voting members answer, nothing in progress: reached after about 13 second(s)
```

The lab compares the two operators' logs. The first operator added `etcd-6`
as a learner and was then killed. The new one picked up from the cluster's
state. It created the Pod for `etcd-6`, promoted it, added `etcd-7`, created
its Pod and promoted it. The tail of the log, from the point of the kill,
reads:

<!-- gate: output -->
```
add-learner etcd-6
--- the operator Pod was replaced here ---
create-pod etcd-6
promote etcd-6
add-learner etcd-7
create-pod etcd-7
promote etcd-7
```

Each member was added once. No member was added twice, and no member was left
as a learner. Data written before the kill is still there:

```bash
kubectl -n p11-18-etcd get etcdcluster etcd
ec get /bookstore/orders/1
```

<!-- gate: output -->
```
etcd-0 etcd-1 etcd-5 etcd-6 etcd-7
NAME   REPLICAS   AVAILABLE   BLOCKED   STEP
etcd   5          True        False     
/bookstore/orders/1
paid
```

This exercised the path where a learner exists and its Pod does not. The
new operator found the learner in the member list, created the missing Pod,
and resumed the scale-up. The same test covers a second
path: a member that has been removed from the list while its Pod is still
there, which the new operator deletes. No test covers a member list that
cannot be read, so that branch of the planner is not exercised here.

Be clear about what this run did not prove. There was one operator replica.
Nothing held a lease, so while the Pod was gone nothing drove the scale-up.
Running two operators safely needs leader election, which
[11.14](14-controller-engineering-and-testing.md) covers. The lab does not
have it.

### Step 16: the footprint

The footprint is measured on the kind node and in the containers, at five
members. The commands are:

```bash
docker stats --no-stream --format 'node container: {{.MemUsage}} (memory), {{.CPUPerc}} (cpu)' p11-18-etcd-control-plane
docker exec p11-18-etcd-control-plane crictl stats --label io.kubernetes.pod.namespace=p11-18-etcd | awk 'NR == 1 {print "NAME MEM"} $2 == "etcd" || $2 == "manager" {print $2, $4}'
cat /proc/pressure/memory
```

<!-- gate: output -->
```
node container: 806.4MiB / 15.33GiB (memory), 16.96% (cpu)
NAME MEM
etcd 19.17MB
etcd 19.25MB
etcd 17.3MB
etcd 18.3MB
etcd 13.9MB
manager 17.03MB
some avg10=0.00 avg60=0.00 avg300=0.00 total=70
full avg10=0.00 avg60=0.00 avg300=0.00 total=14
```

The whole node container used 806.4MiB of 15.33GiB. Each of the five etcd
containers used between 13.9MB and 19.25MB, and the operator's manager
container used 17.03MB. The runner host's memory pressure averaged zero
over the last ten seconds. These are one run's numbers on one machine, not a
sizing guide.

### Step 17: clean up

The teardown removes the cluster and the operator image:

<!-- gate: output -->
```
Deleting cluster "p11-18-etcd" ...
Deleted nodes: ["p11-18-etcd-control-plane"]
removed the image etcd-operator:lab
done
```

## Cited, not run

Each item below is in the chapter's text or its comparison. None of them ran
in this lab.

- **Restoring from the snapshot.** The lab takes a snapshot with `etcdctl`
  and reads it back with `etcdutl snapshot status`. It does not restore it.
  The restore is in
  [19.06][ch1906].
  The command is `etcdutl snapshot restore`, defined in
  [snapshot_command.go at v3.6.18][snap-cmd]. The [3.7 upgrade guide][upg37]
  says to restore the pre-upgrade snapshot once every member runs 3.7.

- **One certificate per member, with the peer SAN check on.** Step 7 makes one
  certificate pair for the lab, and the members start with
  `--peer-skip-client-san-verification`. The refusal that made this necessary
  is item 1 of [What did not work the first
  time](#what-did-not-work-the-first-time). In production, issue a certificate
  for each member, for example with cert-manager
  ([12-pki-and-workload-identity](12-pki-and-workload-identity.md)), and keep
  the check on. etcd's flag help at v3.7.0 says the flag skips verification of
  the SAN field in the client certificate for peer connections ([config.go at
  v3.7.0][cfg], line 711).

- **A snapshot gate before an upgrade.** The operator does not take or require
  a snapshot before it changes the first member, and no step shows one. The
  [3.7 upgrade guide][upg37] says to take one first. The lab's snapshot (step
  14) is taken after the upgrade.

- **Downgrading from 3.7 to 3.6.** The [3.7 upgrade guide][upg37] says a
  binary rollback is possible only while at least one member still runs 3.6.
  After that, the way back is the snapshot or the downgrade guide that the
  [upgrades index][upgidx] links. The lab does not downgrade.

- **A learner behind the client Service.** A Ready learner is listed by
  `etcd-client`, and etcd rejects writes and linearizable reads on a learner
  ([interceptor.go at v3.6.18][icp]). No step sends a request through the
  Service during a scale-up, and no step takes a snapshot from a learner.

- **NetworkPolicy refusal from another namespace.** Step 7 lists the policies.
  No request from another namespace is made to show that it is refused.

- **Stale-cache behaviour.** The operator reads Pods and PVCs through an
  uncached reader, by reasoning ([Why an uncached
  read](#why-an-uncached-read-and-why-the-numbers-only-grow)). No step
  provokes a stale cache.

- **Peer mutual TLS.** Step 8b shows a client without a certificate refused.
  No step starts a peer without a certificate to show that
  `--peer-client-cert-auth` refuses it.

- **A kubebuilder-generated scaffold.** The operator uses the kubebuilder
  layout and does not run the generator. The scaffold is in
  [11.02](02-operator-development.md).

- **Spreading members over nodes and zones.** The lab runs one kind node.
  The Kubernetes [disruptions page][disruptions] advises spreading a
  replicated application across racks or zones for higher availability, and
  this chapter does not run it.

- **More than one operator replica.** The lab has one replica. Two operators
  need leader election, which [11.14](14-controller-engineering-and-testing.md)
  covers.

- **The comparison, read and not run.** The CloudNativePG v1.31.0
  [rolling update guide][cnpg-roll] upgrades replicas one Pod at a time, with
  the primary last. The old [coreos/etcd-operator][coreos-op] was archived on
  2020-03-28. The official [etcd-io/etcd-operator][etcdio-op] is not
  archived, and its newest release, v0.3.0 (2026-11-05), is marked
  pre-release. The chapter that runs CloudNativePG is
  [08.07](../08-day-2-operations/07-database-recovery-with-cloudnativepg.md).

## How it works under the hood

The operator is a controller. For each EtcdCluster it runs one reconcile
pass: read the spec, observe the cluster, decide the next step, act on that
one step, and write what it learned back to status. A pass runs again on the
next event or requeue.

What the loop must remember between passes lives in status, not in the
process. A restarted operator therefore resumes from the same place. Step 15
of the lab shows it: the operator is killed while a learner is being added,
and a new one finishes the scale-up.

The code is in the [reconciler][reconciler]. Its functions `observe`,
`execute` and `fillStatus` follow the three phases below, and `nextMember`
is the bookkeeping behind the member names. Read the file next to this
section. The section does not repeat its code.

### Observe, decide, act

**Observe.** Each pass reads two kinds of state, and it treats them
differently.

What is persisted is kept in the status of the EtcdCluster:
`status.bootstrapped`, `nextMember`, `leader` and `lastChange`. The pass
reads them at the start and writes them back at the end. Because they are in
status, a crash between passes loses no decision that was already written.

What is derived is computed on every pass and never copied into status. The
membership comes from etcd itself, read from the voting members. The Pods and
PVCs come from the API server. Nothing in status is trusted over what those
two sources report.

A member that has been added but not yet started shows no name in the member
list. Its peer URL is what identifies it, and the operator matches on that.
The etcd health endpoints add a second view. `/readyz` runs the checks
`data_corruption`, `serializable_read`, `linearizable_read` and `non_learner`.
`/livez` runs `serializable_read` only. Both are served on the addresses given
by `--listen-metrics-urls`, as the [monitoring guide][monitor] describes.

**Bootstrapped never goes back to false.** `status.bootstrapped` is set once,
when the cluster first forms. If it could return to false, an empty cluster
would look like a first boot. The rule is that a cluster which has lost all
its data is restored from a snapshot. It is never recreated empty.

**Decide.** The pass compares the observed state with the spec and picks one
step. The order of the checks is the list in
[Mental model](#mental-model). A settle gate holds the next change until the
previous one has settled, and step 13 shows its two parts. Scale-up works
the same way: each new member is added as a learner, promoted once it is in
sync, and only then does the next member start. etcd allows one learner at a
time, so the operator adds members one by one and does not batch them (step 9).

etcd enforces part of this too. Its `--strict-reconfig-check` flag, on by
default, is a backstop behind the operator's own quorum check (step 10b).

Quorum is a majority, (n/2)+1 of the voting members. The CRD allows at most 7
replicas, and the [etcd FAQ][faq] advises no more than seven members as a
rule. Adding a member to a cluster that cannot tolerate another failure is
risky, so the pass checks that before it adds one.

**Act.** The act phase runs the one chosen step. Two outcomes need care.

A status write can conflict when the cached copy of the EtcdCluster is stale.
That is not a failure. The key is requeued, and the pass runs again on fresh
data. An operator that treated this as an error would page people for a race
that resolves itself.

A real failure sets the Progressing condition with reason `StepFailed`, and
the error text is carried with it. A reader who sees a stuck cluster can read
the reason and the text in one place. Alert on the conditions as well, as the
production notes say.

The PVCs are owned by the EtcdCluster. Deleting the cluster removes the data
with it, which is the lab's behaviour and not a safe default for production.
The production notes cover retention.

### Why an uncached read, and why the numbers only grow

The controller-runtime cache is a local copy of API objects, and it can lag
behind the API server. A pass that has just created a volume may not see it in
a cached list yet. From a stale list, the missing PVC would mean "volume
gone". The member would look lost, and the operator would replace it. A
healthy member could be removed that way, and the cluster would lose a vote
it still needed.

So the observe phase reads Pods and PVCs straight from the API server. A
decision to remove a member never rests on a list that may be stale. For how
the cache works and what read-your-writes means, see
[11.14](14-controller-engineering-and-testing.md). The lab never provoked a
stale cache, so this is the reasoning behind the code and not a recorded
result.

The numbers only grow for a related reason. Each member has a name with a
number, and a data directory. The operator never gives either to a new
member. A removed member whose data directory is started and connected to the
cluster exits with the text "this member has been permanently removed from the
cluster. Exiting." Step 11 shows the replacement under a new name and a new
volume.

### CloudNativePG and the etcd operators

[08.07](../08-day-2-operations/07-database-recovery-with-cloudnativepg.md)
runs CloudNativePG and walks its recovery and upgrades. The table sets its
rolling-update rules, as documented at v1.31.0, beside this operator's. It
names the rules only and does not repeat 08.07's steps. In both, the
role holder, the primary or the leader, is restarted last. Both use a
disruption budget, but CloudNativePG's protects the primary and this one
protects quorum.

| Concern | CloudNativePG 1.31.0 | This lab's operator |
|---|---|---|
| Order | Replicas one at a time from the highest serial; "The primary is always the last node to be upgraded" | Followers first, then the leader last, after its leadership is moved away |
| Role handover | `primaryUpdateMethod`: restart (default) or switchover | `move-leader` to a member already on the new version, then the old leader is patched |
| Supervision | `primaryUpdateStrategy`: unsupervised (default) or supervised | None. Each step settles before the next starts |
| Pod change | Pods recreated "with the same PVCs and a new image" | Image patched in place on the same Pod |
| Disruption budget | `enablePDB` defaults to true and protects the primary | `minAvailable` set to the quorum of voting members |
| Election safety | A Kubernetes `Lease` that an instance must hold before it promotes to primary | etcd's members elect their own leader. The operator holds no Lease and asks etcd to move leadership |

The CloudNativePG rules come from its [rolling update guide][cnpg-rolling],
its [API reference][cnpg-api] for `enablePDB`, and its
[failover guide][cnpg-failover] for the Lease. The budget here is sized the
way the Kubernetes task page suggests for a multi-instance etcd, and step 12
shows it holding a drain.

Two projects use the name etcd-operator, and they are not the same project.

[coreos/etcd-operator][coreos-op] was archived by its owner on 2020-03-28. Its
README says it "exists here for historical reference". Read it as history.

[etcd-io/etcd-operator][etcdio-op] describes itself as "The official
Kubernetes operator for etcd". It is not archived. It has three pre-releases,
the newest v0.3.0 dated 2026-11-05, and it was pushed to within the week
before 2026-12-21. The operator in this chapter is the example in the guide's
examples folder. It is neither of those projects.

A controller for a system whose state lives outside the cluster is a
different problem. It is the subject of Part 11
[ch.17](./17-controllers-for-external-systems.md). The state in this chapter lives inside the
cluster, in the members' own data directories.

## Production notes

> **In production:** Issue one certificate per member from cert-manager, and
> keep the peer check on. Step 8b shows what a Pod without a client
> certificate gets from the members.

> **In production:** Set a retention policy on the PVCs before you rely on
> them. In the lab they are owned by the EtcdCluster and go with it. Take a
> snapshot and check it with `etcdutl` before any delete.

> **In production:** Back up to an object store, and keep more than one
> snapshot. The lab's snapshot job overwrites a single file. A save writes to
> a `.part` file and renames it on success, so a failed save leaves the
> previous file in place. Keep the older files on a schedule you set.

> **In production:** Run more than one operator replica only with leader
> election, and scrape the operator's metrics, as
> [11.14](14-controller-engineering-and-testing.md) describes. The members'
> `/readyz` runs a `non_learner` check that fails for a learner. The lab's
> readiness probe excludes it, so an alert on a Pod that is not Ready should
> not page for a learner that is still catching up. The client Service then
> lists a Ready learner, and a learner rejects writes and linearizable reads
> (etcd's `interceptor.go`). Have clients retry, or select voting members
> only. A backup Job can land on a learner. The lab tests neither.

> **In production:** Spread the members across zones, and size the PDB to
> match the spread. With five members and `minAvailable: 3`, the budget allows
> two voluntary evictions, the same count the cluster can lose. Recheck the
> budget after every scale change. While a scale-up has a Ready learner, the
> budget counts it as available and is not a quorum guarantee, so do not
> drain and scale at the same time.

> **In production:** Remember that a PDB does not stop a direct delete. Keep
> deletes of etcd Pods behind a process that checks quorum first.

> **In production:** Compact and defragment on a schedule, and keep the
> backend under the size quota that
> [11.08](08-ha-control-plane-and-etcd.md) sets up in step 5.

> **In production:** Alert on the Blocked and Available conditions, and page
> on a condition that stays set. The Progressing reason `StepFailed` carries
> the error text, so the alert can point at the step that failed.

> **In production:** Move one minor at a time, using the upgrade guide for
> your pair. This chapter runs 3.6 to 3.7, which needs every 3.6 member on
> 3.6.11 or later before you start. Take a snapshot and check it with
> `etcdutl snapshot status` before the first member changes. The operator does
> not do this for you: it neither takes a snapshot before an upgrade nor
> refuses to upgrade without one, and the lab takes its snapshot after step 13.
> As of 2026-12-21, the newest
> 3.6 release is 3.6.18. Target the newest 3.7 patch, which is 3.7.5 on that
> date. The lab upgrades from 3.6.18 to 3.7.0 in step 13 because 3.7.0 matches
> the kubeadm default.

## Quick Reference

Secure forms only. The lab runs in the `p11-18-etcd` namespace, and the
cluster is one object, `etcd`. You change that object and nothing else.

### The cluster object

Three members, the image pinned by digest with its tag in front of it, and the
TLS material in one Secret named by `tlsSecret`. The custom resource has no
Pod fields. The operator builds every Pod on the baseline in
[01.01](../01-core-workloads/01-pods.md#baseline).

```bash
kubectl -n p11-18-etcd apply -f - <<'YAML'
apiVersion: etcd.lab.bookstore.example/v1alpha1
kind: EtcdCluster
metadata:
  name: etcd
  namespace: p11-18-etcd
spec:
  replicas: 3
  image: registry.k8s.io/etcd:3.6.18-0@sha256:476376559da943bafe3b507f7066837a7d8e056bac011e81ccea36b1629055e3
  version: 3.6.18
  storageSize: 256Mi
  tlsSecret: etcd-tls
  backup:
    schedule: "17 3 * * *"
YAML
```

<!-- gate: output -->
```
etcdcluster.etcd.lab.bookstore.example/etcd created
```

Read the resource back with `kubectl -n p11-18-etcd get etcdcluster etcd`.
The `Blocked` condition is the one to read first. A blocked cluster has
refused a change and says why in its message. The same filter with
`select(.type == "Available")` reads the `Available` condition. The output
below is from step 13, when the operator refused a two-minor upgrade.

```bash
kubectl -n p11-18-etcd get etcdcluster etcd -o json | jq -r '.status.conditions[] | select(.type == "Blocked") | "\(.type)=\(.status) reason=\(.reason): \(.message)"'
```

<!-- gate: output -->
```
Blocked=True reason=UpgradeUnsupported: the cluster runs etcd 3.6 and spec.version is 3.8.0; etcd supports upgrading one minor version at a time, and no downgrade here
```

### Membership

Look at membership from inside the cluster with `etcdctl member list -w
table` and `etcdctl endpoint status -w table`, the forms
[11.08](08-ha-control-plane-and-etcd.md) uses. Read the endpoint status for
every member before a change, not only the one you talk to.

Change membership with the operator, not by hand. Underneath, the operator
uses etcd's own steps, which 11.08 spells out in full:
`member add --learner` adds a non-voting member, `member promote` makes it
voting once it has caught up, and `member remove` takes a member out. A
learner does not count toward quorum until it is promoted
([learner design](https://etcd.io/docs/v3.6/learning/design-learner/)).

### Scale

Scaling is a patch to `replicas`. Odd counts only: the CRD refuses an even
count, so the request never reaches the members.

```bash
kubectl -n p11-18-etcd patch etcdcluster etcd --type=merge -p '{"spec":{"replicas":5}}'
```

<!-- gate: output -->

```
etcdcluster.etcd.lab.bookstore.example/etcd patched
```

Scale by one member at a time. Each new member starts as a learner and is
promoted before the next one is added.

### Upgrade

An upgrade changes the image and the `version` field together, and both
should name the same release. The operator refuses a jump of two minors in
one request, and etcd supports upgrading one minor at a time
([3.6 to 3.7 upgrade](https://etcd.io/docs/v3.7/upgrades/upgrade_3_7/)).
When the lab's first request asked for 3.8.0 the operator blocked it, and
the lab corrected the `version` to 3.7.0. A first upgrade of your own sets
both fields in one patch. The lab sent the two fields in two patches (step
13), so this exact patch was not run, and its output line is the same kind of
reply, borrowed from another patch in the transcript:

```bash
kubectl -n p11-18-etcd patch etcdcluster etcd --type=merge -p '{"spec":{"image":"registry.k8s.io/etcd:3.7.0-0@sha256:6ecefbe2510c4a30573a62a4d6dd175acf881ca67003fcd91849a16df7a724d5","version":"3.7.0"}}'
```

<!-- gate: output -->

```
etcdcluster.etcd.lab.bookstore.example/etcd patched
```

### Disruption budget

The PodDisruptionBudget limits voluntary eviction. A drain goes through the
Eviction API and is held when it would drop below the budget.

```bash
kubectl -n p11-18-etcd get pdb etcd
```

### Snapshot

The operator owns a CronJob, `etcd-backup`. Create a Job from it to take a
snapshot now, without waiting for the schedule.

```bash
kubectl -n p11-18-etcd create job etcd-backup-manual --from=cronjob/etcd-backup
kubectl -n p11-18-etcd wait --for=condition=complete job/etcd-backup-manual --timeout=180s
kubectl -n p11-18-etcd logs job/etcd-backup-manual -c verify
```

<!-- gate: output -->

```
┌──────────┬──────────┬────────────┬────────────┬─────────┐
│   HASH   │ REVISION │ TOTAL KEYS │ TOTAL SIZE │ VERSION │
├──────────┼──────────┼────────────┼────────────┼─────────┤
│ 607b2b36 │        2 │          1 │      29 kB │   3.7.0 │
└──────────┴──────────┴────────────┴────────────┴─────────┘
```

The `verify` container reads the file with `etcdutl snapshot status`. Run
the same command by hand on any snapshot file
([etcdutl source][snap-cmd]).

### Least privilege check

Check what the operator's ServiceAccount may do with `kubectl auth can-i`.
Run each check with `--as` set to the ServiceAccount, and compare the answer
to the RBAC you wrote.

```bash
kubectl auth can-i get secrets -n p11-18-etcd --as=system:serviceaccount:p11-18-etcd:etcd-operator
kubectl auth can-i delete pods -n p11-18-etcd --as=system:serviceaccount:p11-18-etcd:etcd-operator
kubectl auth can-i create pods -n kube-system --as=system:serviceaccount:p11-18-etcd:etcd-operator
```

<!-- gate: output -->

```
no
yes
no
```

The three answers read as: no reads of Secrets in its own namespace, yes
deletes of Pods in its own namespace, and no creates of Pods in
`kube-system`.

### Tests

The operator's planner has unit tests that run against a real API server
(envtest), with no cluster. Run this from
`full-guide/examples/etcd-operator`. Install setup-envtest, export the path of
the API server binary it fetched, check it, then run the package. Without
`KUBEBUILDER_ASSETS` the envtest tests skip:

```bash
go install sigs.k8s.io/controller-runtime/tools/setup-envtest@v0.25.3
setup-envtest version
export KUBEBUILDER_ASSETS=$(setup-envtest use 1.37.0 -p path)
"$KUBEBUILDER_ASSETS/kube-apiserver" --version
```

<!-- gate: output -->

```
setup-envtest version: v0.25.3
# ...
Kubernetes v1.37.0
```

```bash
go test ./internal/etcdop/ -v -count=1
```

### Checklist for one safe step

Do one change per step, in this order:

1. Observe. Read the `Blocked` and `Available` conditions, the member list
   and the endpoint status of every member.
2. Do the quorum arithmetic on paper first. Quorum is (n/2)+1 of the voting
   members. Write down the count before and the count after the change.
3. Make one change: one replica, one member, or one minor version.
4. Gate on health. Wait until every member answers and the cluster reports
   ready, then check `/readyz?verbose` on each member
   ([monitoring](https://etcd.io/docs/v3.6/op-guide/monitoring/)).
5. Record what you changed, the counts and the result, before the next step.

## Test your understanding

> Try each before opening the answer. The act of trying is the exercise; the
> answer is the check.

1. **Why does the planner read Pods and PVCs without the cache before it
   removes a member?**
    <details><summary>Show answer</summary>

    The informer cache can lag the API server. A removal decided on a stale
    view can pick a member that has already gone, or miss one that has just
    failed. A live read asks the API server what is true now, and the cost
    of one extra read is small next to removing the wrong member. The rule
    is that the cache is fine for reconcile, and a decision that removes
    data or a member gets a live check.

    </details>

2. **Five members, two not answering, and a request for three replicas.
   What happens, which numbers decide it, and what changes when the two
   answer?**
    <details><summary>Show answer</summary>

    The operator refuses and takes no step. Step 10 is this case. Five
    members run, and `etcd-1` and `etcd-2` do not answer. The operator would
    remove `etcd-4`, the highest-numbered member that is not the leader. That
    leaves four members with two healthy, and quorum for four is three. The
    status says `Blocked=True` with reason `ScaleDownUnsafe`, and `Available`
    stays True, because three of five answer and quorum is three. When the
    two members answer again, removing `etcd-4` leaves four healthy members
    of four, and the same request goes through (step 10b).
    `TestPlanScaleDownRefusalWhenQuorumWouldBreak` checks the refusal without
    a cluster.

    </details>

3. **The operator dies after `member add` and before its Pod exists. What
   does the next pass see, what does it do, and what would break if the
   step lived only in memory?**
    <details><summary>Show answer</summary>

    etcd's member list shows the new member with a peer URL and no name,
    because it has not started. The next pass finds that member by its peer
    URL, creates the Pod for it, waits until it is in sync, and promotes it.
    The step is recorded in the cluster, not in the process, so a new
    operator carries on from the same place. Step 15 is this case. If the
    step lived in memory, the restarted operator would not know that a learner
    exists. It would try to add another member while the learner sat in the
    list, and etcd allows one learner at a time ("too many learner members
    in cluster"). The learner would never get a Pod and never be promoted.

    </details>

4. **Why does a replacement get a new name and a new volume, and what does
   etcd do with a removed member's old data directory?**
    <details><summary>Show answer</summary>

    A removed member is gone from the cluster's membership, so its old data
    directory cannot rejoin it. The replacement gets a new name and a new
    volume, a new PersistentVolumeClaim, so no old data is handed over. The
    old data directory is not reused under the new identity. If it is
    started and connected to the cluster,
    etcd exits with "this member has been permanently removed from the
    cluster. Exiting." (see the
    etcd runtime configuration guide in Further reading).

    </details>

5. **A PodDisruptionBudget with `minAvailable: 2` covers three members.
   Which of these does it stop: a drain, `kubectl delete pod` on two
   members, a node failure, or the operator's own image patch? What
   protects against the rest?**
    <details><summary>Show answer</summary>

    A drain is stopped. Its evictions go through the Eviction API, which
    the budget gates, so a drain that would leave one member is held.
    `kubectl delete pod` on two members is not stopped: deleting Pods
    bypasses the budget (step 12). A node failure is involuntary, so a budget
    cannot prevent it, though it counts against the budget. The operator's
    own image patch is an update to the Pod and not an eviction, so no budget
    check runs for it either. What protects against the rest is the
    operator's own quorum arithmetic, health gate and settle time, applied
    before each step, and a cluster with enough members to lose one. After
    the two direct deletes in step 12, the operator put both Pods back on
    their volumes.

    </details>

6. **SECURITY: the lab starts members with
   `--peer-skip-client-san-verification` and one shared certificate. What is
   given up, what showed that a Pod holding only the CA is still refused, and
   what changes in production?**
    <details><summary>Show answer</summary>

    The flag skips the check that a peer's certificate names the peer it claims
    to be. With one shared certificate, every member has the same identity, so
    one stolen key passes as any member. The lab showed that a Pod in the
    namespace holding the CA, but no client certificate, is refused by the
    members (step 8b), so the CA alone is not a credential. In production each
    member gets its own certificate with the names it answers to, the skip flag
    is off, and the certificates are short-lived and rotated. The Pod that runs
    next to the cluster is held to the baseline in
    [01.01](../01-core-workloads/01-pods.md#baseline).

    </details>

7. **SECURITY: which Kubernetes permissions does the operator have, which
   does it lack on purpose, and how do you check each?**
    <details><summary>Show answer</summary>

    It can delete Pods in its own namespace, because it replaces members. It
    cannot read Secrets in that namespace, and it cannot create Pods in
    `kube-system`. Check each with `kubectl auth can-i` and `--as` set to the
    ServiceAccount, as in step 7 and in the Quick Reference's least privilege
    check. A `no` is the answer you want for a permission the operator does not
    need. If a new feature needs a permission, add it to the Role with a
    reason, and run the check again to see that nothing else changed.

    </details>

8. **Why one minor at a time and the leader last? What does the snapshot
   taken before the upgrade buy once every member runs 3.7?**
    <details><summary>Show answer</summary>

    etcd supports upgrading one minor version at a time, so a jump from 3.6
    to 3.8 is refused (step 13). The leader goes last. In the lab the
    operator moved leadership once, to a member that already ran 3.7.0, and
    the old leader restarted only after that. The reason is reasoning, not
    something the lab measured. Restarting the leader forces an election, and
    writes wait for a new leader. Moving leadership first makes it a deliberate
    transfer to an upgraded member, and the old leader restarts as a follower.
    Upgrading the leader early can also land leadership on a member that has
    not been upgraded yet.
    Once every member runs 3.7, a binary rollback to 3.6 is no longer
    possible. After that, only the snapshot or the 3.7 to 3.6 downgrade
    guide gets the data back. Take the snapshot before the first member
    changes, and check it with `etcdutl snapshot status`.

    </details>

## Further reading

- **Kleppmann, _Designing Data-Intensive Applications_ (1st edition), ch.9,
  "Consistency and Consensus"**: linearizability and consensus, the
  background for why a quorum decides what is committed.
- **Hausenblas and Schimanski, _Programming Kubernetes_, the controller
  chapters**: how a controller reads through caches, reconciles and
  reports status. Pair it with the cache note in question 1.
- **etcd, [runtime reconfiguration][r-etcd-rt]**: member add, promote and
  remove, and the strict reconfiguration check.
- **etcd, [learner design][learner]**: why a learner does not count toward
  quorum until it is promoted.
- **etcd, [upgrade 3.6 to 3.7][upg37]**: one minor at a time, the snapshot
  and the rollback limits.
- **etcd, [FAQ][faq]**: quorum, and why odd member counts are the ones to
  run.
- **etcd, [monitoring and health endpoints][monitor]**: the `/readyz` and
  `/livez` checks used in the health gate.
- **Kubernetes, [disruptions][disruptions]**: voluntary and involuntary
  disruption, and what a budget does not cover.
- **Kubernetes, [configuring a PodDisruptionBudget][r-pdb]**: sizing the
  budget to the quorum of an etcd cluster.
- **Kubernetes, [safely drain a node][drain]**: how a drain uses the
  Eviction API.
- **[Kubebuilder releases][kb-rel]**: v4.16.0 is the newest at the time of
  writing.
- **[controller-runtime releases][cr-rel]**: v0.25.3 is the version the
  operator is written against.
- **CloudNativePG, [rolling updates (v1.31.0)][cnpg-roll]**: the same
  one-at-a-time rule for a database, with the primary last. Compare it with
  [08.07](../08-day-2-operations/07-database-recovery-with-cloudnativepg.md).
- **etcd operators, two repositories**: the official
  [etcd-io/etcd-operator][etcdio-op], which is pre-release and not archived,
  and [coreos/etcd-operator][coreos-op], which its owner archived on Mar 28,
  2020 and which exists for historical reference.

[cnpg-ch]: ../08-day-2-operations/07-database-recovery-with-cloudnativepg.md
[ref1]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/50852568448
[ref2]: https://raw.githubusercontent.com/kubernetes/kubernetes/v1.37.0/cmd/kubeadm/app/constants/constants.go
[ref3]: https://raw.githubusercontent.com/kubernetes/website/main/content/en/docs/reference/command-line-tools-reference/feature-gates/CustomResourceValidationExpressions.md
[ref4]: https://etcd.io/docs/v3.7/upgrades/upgrade_3_7/
[ref5]: https://etcd.io/docs/v3.6/op-guide/monitoring/
[ref6]: https://kubernetes.io/docs/concepts/services-networking/dns-pod-service/#pod-hostname-and-subdomain-field
[ref7]: https://etcd.io/docs/v3.6/op-guide/runtime-configuration/
[server-go]: https://raw.githubusercontent.com/etcd-io/etcd/v3.6.18/server/etcdserver/server.go
[runtime-config]: https://etcd.io/docs/v3.6/op-guide/runtime-configuration/
[r-lab]: ../examples/security-lab/labs/11-18.sh
[r-etcd-rt]: https://etcd.io/docs/v3.6/op-guide/runtime-configuration/
[r-pdb]: https://kubernetes.io/docs/tasks/run-application/configure-pdb/
[r-netpol]: https://kubernetes.io/docs/concepts/services-networking/network-policies/
[r-up37]: https://etcd.io/docs/v3.7/upgrades/upgrade_3_7/
[r-dis]: https://kubernetes.io/docs/concepts/workloads/pods/disruptions/
[r-unh]: https://kubernetes.io/docs/tasks/run-application/configure-pdb/#unhealthy-pod-eviction-policy
[r-pods]: https://kubernetes.io/docs/concepts/workloads/pods/
[reconciler]: ../examples/etcd-operator/internal/etcdop/reconciler.go
[cnpg-rolling]: https://raw.githubusercontent.com/cloudnative-pg/cloudnative-pg/v1.31.0/docs/src/rolling_update.md
[cnpg-api]: https://raw.githubusercontent.com/cloudnative-pg/cloudnative-pg/v1.31.0/docs/src/cloudnative-pg.v1.md
[cnpg-failover]: https://raw.githubusercontent.com/cloudnative-pg/cloudnative-pg/v1.31.0/docs/src/failover.md
[disruptions]: https://kubernetes.io/docs/concepts/workloads/pods/disruptions/
[coreos-op]: https://github.com/coreos/etcd-operator
[etcdio-op]: https://github.com/etcd-io/etcd-operator
[faq]: https://etcd.io/docs/v3.6/faq/
[monitor]: https://etcd.io/docs/v3.6/op-guide/monitoring/
[kb-rel]: https://github.com/kubernetes-sigs/kubebuilder/releases
[cr-rel]: https://github.com/kubernetes-sigs/controller-runtime/releases
[drain]: https://kubernetes.io/docs/tasks/administer-cluster/safely-drain-node/
[snap-go]: https://raw.githubusercontent.com/etcd-io/etcd/v3.6.18/client/v3/snapshot/v3_snapshot.go
[snap-cmd]: https://raw.githubusercontent.com/etcd-io/etcd/v3.6.18/etcdutl/etcdutl/snapshot_command.go
[upg37]: https://etcd.io/docs/v3.7/upgrades/upgrade_3_7/
[icp]: https://raw.githubusercontent.com/etcd-io/etcd/v3.6.18/server/etcdserver/api/v3rpc/interceptor.go
[upgidx]: https://etcd.io/docs/v3.7/upgrades/
[learner]: https://etcd.io/docs/v3.6/learning/design-learner/
[cfg]: https://raw.githubusercontent.com/etcd-io/etcd/v3.7.0/server/embed/config.go
[cnpg-roll]: https://raw.githubusercontent.com/cloudnative-pg/cloudnative-pg/v1.31.0/docs/src/rolling_update.md
[ch1906]: ../19-running-kubernetes-yourself/06-etcd-backup-restore-and-rebuild.md
[sts]: https://kubernetes.io/docs/concepts/workloads/controllers/statefulset/#rolling-updates
