# A model release controller

> A new model file passes two gates before it serves: it must answer about as
> well as the file that serves now, and it must answer in time under real
> traffic. This chapter builds the controller that runs both gates and moves or
> takes back the traffic, then breaks the gate, the model and the controller.

**Estimated time:** ~50 min read, ~50 min hands-on (the lab is scripted; the
recorded run's script took about 49 minutes on the runner)

**Tier:** A (kind). Run it only against clusters you own.

**Prerequisites:**

- [12.18][c1218]: a gated release done by hand, with weights on an HTTPRoute
- [12.13][c1213]: the signals of an inference engine
- [12.09][c1209]: model files, digests and signatures
- [11.14][c1114]: testing a controller without a cluster
- [11.19][c1119]: a controller that is killed in every phase
- a local Docker engine, `curl`, `jq`, `tar`, `gcc`, `base64`, `patch` and
  `python3`
- Go 1.26 (for [Rebuild it](#rebuild-it))

**You'll know after this:**

- say why a score on its own cannot gate a release, and compare two models
  question by question on one set
- choose separate rules for "is it worse" and "is it the same model"
- name damage that a gate of this size does not see
- write a controller that stays correct when it is killed after any write
- shift traffic in steps with server-side apply, and stop when a person takes
  the route over
- limit what an untrusted model file, and a ModelRelease, can reach

<!-- tags: llm, inference, rollout, canary, controller, gateway-api,
model-evaluation, server-side-apply, llama-cpp, security -->

## Why this exists

[12.18][c1218] released a model by hand: change a weight, read the engine's
metrics, widen or set the weight back to 0. Its golden prompts ran against a
simulator, and it said that a real gate needs a scorer that the lab did not
have. A model that answers every request with status 200 and nonsense passes a
gate made of errors and latency.

This chapter joins two gates in one controller, for one small real model. A
**quality gate** scores the candidate file on a fixed set of questions before
it gets any traffic. A **traffic gate** reads the gateway's counters while the
weight goes from 10 to 50 to 100 percent. Either one can stop the release.

It builds on work that other chapters own and does not repeat it: the scored
step in a training pipeline ([12.07][c1207]), the KServe canary
([13.08][c1308]), the latency and error signals of an engine
([12.13][c1213]), provenance and signatures ([12.09][c1209]), controller
tests ([11.14][c1114]), ids for calls to outside systems ([11.17][c1117]), a
controller killed in every phase ([11.19][c1119]) and postmortems
([15.10][c1510]).

The LLM gateway of [12.26][c1226] would stand in front of the route here, and
handle clients, keys and token budgets. The controller would still move only
the route's weights; the lab does not run that gateway.

[12.28](28-a-retrieval-service-with-an-evaluation-gate.md) uses the same
question-by-question comparison to gate an application that retrieves
documents before a model answers.

## Mental model

A release asks three questions, in this order.

1. **Is this the file the release names?** A digest answers it, before any
   program parses the file.
2. **Is it worse than what serves now?** The same questions, put to both
   models, answer it before the candidate gets a request.
3. **Does it fail or slow down under traffic?** The gateway's counters answer
   it at each step of the weight.

A release is one object, a `ModelRelease`. Its spec names the file by SHA-256,
the engine image by digest, the question set by digest, the margins and the
traffic steps. It cannot be changed afterwards. The controller keeps what it
knows in the API: the object's status, two Jobs, a ConfigMap of results and
the route. It does one small write, reads the world again and does the next.
Every write is safe to repeat, so the controller can be killed between any two.

Two copies of the engine exist as Deployments, `llm-blue` and `llm-green`,
both with no replicas at first. One serves. The controller points the free one
at the candidate file and starts it.

## Threats and controls

| Threat | Control this chapter teaches | Deeper |
|---|---|---|
| A crafted model file attacks the program that parses it | Parse it in a Pod with no token, no network and a read-only volume | [12.09][c1209] |
| The file under a release's name is another file | Its SHA-256 is checked before the engine reads it | [12.09][c1209] |
| A worse model answers 200 and on time | A quality gate against the serving model on a fixed set | [12.18][c1218] |
| Creating a ModelRelease moves all traffic and picks the engine image | Grant `create` to few; create and approve are **not** separated here | [05.01][c0501] |
| A stolen controller token | A Role that names one route and two Deployments | [05.01][c0501] |
| The questions leak into training, or to the model under test | A private set that only the scorer can read; this lab's set is public | this chapter |

The first row is not theory. llama.cpp has had memory-safety faults in
reading GGUF files: an integer overflow in the parser that gave
out-of-bounds reads and writes ([CVE-2025-53630][cve1]), a buffer overflow
while loading a vocabulary ([CVE-2025-49847][cve2]) and a heap overflow in
tensor parsing ([CVE-2026-33298][cve3]). All three are fixed in later builds.
The next fault is not known yet, so until a file is evaluated, treat it as
input from someone you do not trust.

The fourth row is the largest. Whoever can create a `ModelRelease` chooses the
`image` field, so they choose code that will run with traffic. The NetworkPolicy
and the `restricted` level limit what that code can reach, and do not limit what
it can answer. The image also does the evaluation's computing, so a hostile
engine can report any probability it likes and pass. Grant `create` on
`modelreleases` as you would grant the right to deploy, and add an admission
rule for the images allowed (not built here).

The same person writes the margins and the traffic limits. Values wide enough
would switch both gates off, so the CRD bounds them: a margin of at most 100
thousandths, agreement of at least 900, at most 10 percent slow or failed and
at least 20 requests a step. Those bounds are loose. Tighten them for your
service, in the schema or in an admission policy.

## Diagrams

The phases. Every arrow is one status write.

```mermaid
stateDiagram-v2
    [*] --> Pending: route busy
    [*] --> Verifying
    Pending --> Verifying: route free
    Verifying --> Evaluating: digests match
    Verifying --> Rejected: DigestMismatch, VerifyFailed
    Evaluating --> Shifting: scores pass
    Evaluating --> Rejected: Worse*, NotTheSameModel, EvaluationFailed, OtherQuestionSet
    Shifting --> Released: last step passed
    Shifting --> RolledBack: TooSlow, TooManyErrors, NotReady
    Shifting --> Rejected: NeverReady
    Evaluating --> NeedsPerson: UnknownServer
    Shifting --> NeedsPerson: TooFewRequests, RouteTaken
    Shifting --> NeedsPerson: UnknownServer, BaselineGone, NoPassedEvaluation
```

What moves where:

```mermaid
flowchart LR
    CR["ModelRelease"] --> C["controller"]
    C --> V["Job: verify digests"]
    C --> E["Job: evaluate, 4 shards, 2 at a time"]
    E --> R["immutable ConfigMap: results"]
    R --> C
    C --> H["HTTPRoute weights"]
    H --> G["Envoy"]
    G --> B["llm-blue"]
    G --> Gr["llm-green"]
    G -- "counters per backend" --> C
```

## Hands-on: a release controller and its gate

**Run it with its script.** The blocks below show what
[labs/12-27.sh](../examples/security-lab/labs/12-27.sh) runs, so do not paste
them as they stand.

The program is the Go module in [`examples/model-release/`][src]. The lab is
one script, [`12-27.sh`][script]. Make a kind cluster as in [00.07][c0007] and
run the script against it:

```bash
cd full-guide
kind create cluster --name bookstore \
  --config examples/security-lab/kind/cluster-restricted-default.yaml
bash examples/security-lab/labs/12-27.sh
```

It creates the namespaces `p12-27-system`, `p12-27-eval`, `p12-27-serve` and
`envoy-gateway-system`, all labelled `restricted`, two PersistentVolumes, a
CRD, a GatewayClass and files under `/models` on the node. It also makes
`p12-27-open` for one control probe, and the Envoy Gateway chart installs CRDs.
It removes all of these when it exits. It refuses to run if the context is not
a kind cluster, or if one of its namespaces or a Gateway API or Envoy Gateway
CRD already exists. `LAB_ONLY="10 12"` runs only those steps and what
they need. Steps are numbered 1 to 10 and 12 to 18; there is no step 11.

The command blocks are what the script runs. Names such as `tidy`, `scorer`,
`evalsize`, `load_summary`, `weights` and `owners` are programs built by the
script or shell functions in it, so read them there. The output blocks come from the
[recorded transcript][transcript] of one [run][run]. A line `# ...` marks lines
left out.

### Lab header

- A GitHub-hosted runner with 4 vCPU and about 16 GiB of memory, one-node kind
  cluster, Kubernetes v1.37.0 (kind v0.33.0).
- **llama.cpp v1.2.0** server, **SmolLM2-135M-Instruct** converted to f16
  GGUF (Apache 2.0, [model card][smol]).
- **Envoy Gateway v1.10.1** with its default proxy, Envoy v1.40.2.
- **Gateway API**: on the cluster, the v1.6.1 experimental-channel CRDs that
  the Envoy Gateway v1.10.1 chart installs; in the envtest of step 4, v1.7.0
  standard.
- **Go 1.26.12**, Prometheus 3.16.0 (`promtool`).

The job took 51 minutes including creating the cluster. At its end:

<!-- gate: output -->
```text
bookstore-control-plane 1.376GiB / 15.61GiB
3773976576
some avg10=0.00 avg60=0.00 avg300=0.00 total=359670
full avg10=0.00 avg60=0.00 avg300=0.00 total=321470
```

The first line is the kind node container as `docker stats` reports it, and the
second its cgroup peak in bytes (about 3.5 GiB, page cache included). The
other two are the kernel's memory pressure lines: the recent averages are zero,
and the totals since boot are about 0.3 s of stall. An evaluation engine used
136 to 141 MB (step 10). The containers of step 8, outside the cluster, were not
measured. Downloads are about 560 MB of weights and several gigabytes of
images; allow 15 GB of free disk. That figure is an allowance, not a
measurement.

**What did not work the first time.** These happened in rehearsal runs.

- The model converter failed with "No username set" until `USER` was set.
- A YAML anchor used across two documents left the green Deployment unmade,
  and the first release stuck.
- Evaluation engines that requested 1.5 CPU each left shards `Pending` with
  "Insufficient cpu".
- A network probe made with busybox `nc` failed in the open namespace too, so
  it proved nothing. The control run caught it.
- Handing the route back with a forced apply of the same values only shared
  ownership, and the next release stopped again.
- With load running during an evaluation, the serving copy (which then had a
  CPU request of 100m) answered with 504s and slowly ([rehearsal][reh504]).
  The controller now reserves 500m, and the load starts when shifting starts.
- A copy slowed to 0.1 CPU was rolled back for errors (504), not for slowness.

The controller also rolls back when the candidate has no ready Pod. It asks for
a person when the release it compares with is deleted, or when that release's
slot is not ready and running it. A first copy that is not ready by the deadline
is `Rejected`. These guards were added by reasoning and in review, not from a
failed cluster run. Unit tests cover them and the cluster lab never triggers
them.

### Part A: the program, with no cluster

Without tests the module is 1,854 lines of Go, and its tests are 1,085 more
(step 2). Read it in this order: [`api/v1alpha1/types.go`][ftypes],
[`internal/release/controller.go`][fctl], [`judge.go`][fjudge],
[`jobname.go`][fjob], then [`internal/gate/compare.go`][fcmp] and
[`engine.go`][feng].

The state machine knows the world only through one interface, so a test can run
it against a map and stop it after any single write:

```go
type Cluster interface {
	Releases(ctx context.Context) ([]v1.ModelRelease, error)
	SaveStatus(ctx context.Context, r *v1.ModelRelease) error

	// Job creates the verify or evaluate Job of a release if it is missing and
	// says how it is doing. An empty name asks the API server to generate one.
	Job(ctx context.Context, r *v1.ModelRelease, kind, name string) (string, JobState, string, error)
	Shards(ctx context.Context, job string) ([]string, error)
	DeleteJob(ctx context.Context, job string) error
	// Record keeps a release's results. They are written once and never changed.
	// They belong to the object, not to its name.
	Record(ctx context.Context, r *v1.ModelRelease, results string) error
	Recorded(ctx context.Context, r *v1.ModelRelease) (string, bool, error)

	// A slot is one of two fixed Deployments, blue and green.
	Deploy(ctx context.Context, slot string, r *v1.ModelRelease) error
	Ready(ctx context.Context, slot string) (bool, error)
	Stop(ctx context.Context, slot string) error
	// Weights gives slot this percent of the route and the other slot the rest.
	Weights(ctx context.Context, route, slot string, percent int) error
	Counters(ctx context.Context, route, slot string, limitMs int) (v1.Counters, error)
}
```

The traffic verdict asks for enough requests before it says anything:

```go
// judge asks for enough requests before it says anything about them.
func judge(seen v1.Counters, t v1.Traffic) verdict {
	switch {
	case seen.Total < max(t.MinRequests, 1):
		return tooFew
	case seen.Errors*100 > t.MaxErrorPercent*seen.Total:
		return errored
	case seen.Slow*100 > t.MaxSlowPercent*seen.Total:
		return slow
	}
	return healthy
}
```

Jobs are named from the release and its UID, so a restarted controller finds
the Job it made, and a release deleted and made again under the same name
finds nothing of the old one:

```go
// ensureJob names the Job after the release and its UID. A controller that was
// killed after creating it finds the same Job again, so there is one evaluation
// per release however often it restarts.
func (c *Controller) ensureJob(ctx context.Context, r *v1.ModelRelease, kind string) (JobState, string, error) {
	name, state, message, err := c.Cluster.Job(ctx, r, kind, r.Name+"-"+kind+"-"+key(r))
	r.Status.Job = name
	return state, message, err
}
```

The spec is immutable by a CEL rule in the CRD
([validation rules][cel]). Only `paused` may change:

```yaml
# What was evaluated is what is released. Only paused may change.
x-kubernetes-validations:
  - rule: >-
      self.route == oldSelf.route && self.model == oldSelf.model && self.image == oldSelf.image &&
      self.questions == oldSelf.questions && self.sameModel == oldSelf.sameModel &&
      self.cpu == oldSelf.cpu && self.margins == oldSelf.margins && self.traffic == oldSelf.traffic
    message: "spec is immutable, except paused: make a new ModelRelease"
```

#### Step 1: tools

The script downloads each tool at a pinned release and checks its SHA-256
before it runs it:

<!-- gate: output -->
```text
kind: sha256 aee6151561422756... matches the pin
kubectl: sha256 c04487523e7aa7d1... matches the pin
helm.tgz: sha256 896cf63684a42a72... matches the pin
prometheus-3.16.0.linux-amd64.tar.gz: sha256 68727009472a2c02... matches the pin
go.tgz: sha256 625e6b3f71708766... matches the pin
go1.26.12 unpacked
```

#### Step 2: the tests, under the race detector

```bash
(cd src && go vet ./... && CGO_ENABLED=1 go test -race -count=1 -v ./internal/... 2>&1 | grep -E '^(--- |ok|FAIL)|takes [0-9]+ writes|kill points|where the walks' | tidy)
```

<!-- gate: output -->
```text
--- PASS: TestCompareRules (Ns)
--- PASS: TestMergeKeepsQuestionOrderAndRefusesAGap (Ns)
--- PASS: TestContains (Ns)
--- PASS: TestCheckFile (Ns)
--- PASS: TestShardsAddUpToTheWholeSet (Ns)
ok      bookstore.example/model-release/internal/gate
--- PASS: TestDecisions (Ns)
    controller_test.go:79: a good release takes 20 writes
    controller_test.go:79: a worse model takes 6 writes
    controller_test.go:79: a slow copy takes 15 writes
    controller_test.go:79: a failing copy takes 15 writes
    controller_test.go:79: a copy that goes away at 50 percent takes 18 writes
    controller_test.go:79: nobody calls takes 15 writes
    controller_test.go:79: a person holds the route takes 8 writes
    controller_test.go:82: 97 kill points in all
--- PASS: TestKilledAfterEveryWrite (Ns)
    controller_test.go:138: where the walks ended: NeedsPerson  298
    controller_test.go:138: where the walks ended: Rejected     920
    controller_test.go:138: where the walks ended: Released     177
    controller_test.go:138: where the walks ended: RolledBack   205
--- PASS: TestRandomWalk (Ns)
--- PASS: TestTurnsBadAfterAKill (Ns)
--- PASS: TestAPersonTakesTheRouteAfterTheLastStep (Ns)
--- PASS: TestAProxyRestartStartsTheStepAgain (Ns)
--- PASS: TestLostResultsAreEvaluatedAgain (Ns)
--- PASS: TestAServerNoReleaseNames (Ns)
--- PASS: TestTheBaselineIsDeletedAfterARollback (Ns)
--- PASS: TestTheServingReleaseIsDeleted (Ns)
--- PASS: TestAFirstReleaseThatNeverStarts (Ns)
--- PASS: TestShiftingWithoutAScore (Ns)
--- PASS: TestVerifyEnds (Ns)
--- PASS: TestANameUsedAgainInheritsNothing (Ns)
--- PASS: TestJudge (Ns)
--- PASS: TestParse (Ns)
--- SKIP: TestAgainstAnAPIServer (Ns)
ok      bookstore.example/model-release/internal/release
```

`TestKilledAfterEveryWrite` runs seven scenarios. For each, it stops the
controller after write 1, then after write 2 and so on, 97 kill points in all,
and compares the end state with an uninterrupted run. `TestTurnsBadAfterAKill`
also makes the candidate fail after the restart, and asks that the traffic
still goes to a copy that runs. `TestRandomWalk` then drives 400 seeded walks
of four releases each to their ends (the four counts above add up to the 1,600
releases). The tests hold five invariants:

- no traffic before a passed evaluation of this digest;
- weights never go up after a failed check;
- one evaluation per release;
- a rollback that was decided is finished;
- at most one release shifts at a time per route.

The last comes from the `Pending` phase and from running one controller with
one worker: a release waits while another one for the same route is working.

#### Step 3: two broken builds

**Predict first.** Build the controller with a generated Job name, and with a
health check that divides errors by requests. Which tests fail?

```bash
(cd src && go test -tags genname -count=1 -run 'TestKilledAfterEveryWrite' ./internal/release/ 2>&1 | grep -vE '^=== ' | head -n 6 | tidy)
```

<!-- gate: output -->
```text
--- FAIL: TestKilledAfterEveryWrite (Ns)
    --- FAIL: TestKilledAfterEveryWrite/a_good_release (Ns)
        controller_test.go:76: killed after write 5 of 22:
            got  v1=Released/FirstRelease v2=Released weights blue=0 green=100
            want v1=Released/FirstRelease v2=Released weights blue=0 green=100
            v2 was evaluated 2 times
```

This is a deliberate fault. The end state looks right, and `v2` was evaluated
twice: the controller was killed after it created the Job and before it wrote
the generated name to the status, so the next controller knew of no Job.

```bash
(cd src && go test -tags zerodiv -count=1 -run 'TestDecisions|TestJudge' ./internal/release/ 2>&1 | grep -vE '^=== ' | tidy)
```

<!-- gate: output -->
```text
--- FAIL: TestDecisions (Ns)
    --- FAIL: TestDecisions/nobody_calls (Ns)
        controller_test.go:52: got  v1=Released/FirstRelease v2=Released weights blue=0 green=100
            want v1=Released/FirstRelease v2=NeedsPerson/TooFewRequests weights blue=100 green=0
--- FAIL: TestJudge (Ns)
    controller_test.go:333: judge({Total:0 Errors:0 Slow:0}) = Healthy, want TooFewRequests
    controller_test.go:333: judge({Total:19 Errors:0 Slow:0}) = Healthy, want TooFewRequests
FAIL
FAIL    bookstore.example/model-release/internal/release    0.021s
FAIL
```

With no requests, 0 errors out of 0 is `NaN` in the broken build, `NaN` is not
greater than the limit, and the release is promoted with nobody calling. The
correct build demands `minRequests` first. 19 requests is one short of the
spec's 20.

#### Step 4: a real API server

This module's fake is a set of maps: it evaluates no CEL and tracks no field
ownership. The fake client of controller-runtime does track ownership, but
still runs no CEL and no CRD schema. envtest runs a real `kube-apiserver`
([11.14][c1114]).

```bash
(cd src && go test -count=1 -v -run TestAgainstAnAPIServer ./internal/release/ 2>&1 | grep -E '^(--- |ok|FAIL)|envtest_test' | tidy)
```

<!-- gate: output -->
```text
    envtest_test.go:59: a margin of 1000 is refused
    envtest_test.go:67: changing the model is refused
    envtest_test.go:88: the controller changed its own weights twice
    envtest_test.go:98: after a person's patch: the route was changed by someone else: Apply failed with 1 conflict: conflict with "kubectl-patch" using gateway.networking.k8s.io/v1: .spec.rules
    envtest_test.go:102: managedFields: model-release by Apply
    envtest_test.go:102: managedFields: kubectl-patch by Update
    envtest_test.go:111: after a forced apply of the same values: still a conflict
    envtest_test.go:116: after a forced apply of a different value: the controller writes again
--- PASS: TestAgainstAnAPIServer (Ns)
ok      bookstore.example/model-release/internal/release
```

`kubectl-patch` is the manager name the test's simulated person writes under.
The line from `envtest_test.go:111` is the important one: a forced apply of
the **same** value does not move ownership, it shares it, so the controller
still conflicts ([server-side apply][ssa]). Part C shows this on a cluster.

#### Step 5: three alerts

The controller exports `modelrelease_info`, the start time of each phase and
the candidate's weight. Three rules page or ticket a person: a release that
stopped for a person in the last day, one rolled back in the last day, and one
stuck in a working phase for 30 minutes
([`alerts.rules.yml`][alerts]). `promtool` tests them with made-up
series; they were never fired by a live Prometheus
([unit testing rules][promtest]).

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

Step 6 runs the checks of [Rebuild it](#rebuild-it), at the end.

### Part B: what a score can and cannot see

The gate asks two kinds of question. **Multiple choice:** 300 questions from
ARC-Easy, where the server is made to generate each option and reports how
likely each one was. **Short answers:** 300 questions from SQuAD 1.1, one per
paragraph, scored by whether the answer contains a right answer. The sets are
[allenai/ai2_arc][arc] at revision `210d026faf99` and
[rajpurkar/squad][squad] at `7b6d24c440a3`, both CC BY-SA 4.0. The lab
downloads them by revision and checksum and nothing of them is committed. The
load in Part C asks one question of its own, "Why does ice float on water?".

llama-server does not return the probability of text it is given. So the
scorer forces the option's token ids with a grammar and reads the probability
each token had before the grammar was applied
([server README][srvreadme]). It also runs the server with `--cache-ram 0`.
The default prompt cache is up to 8192 MiB, and in a separate experiment on
the same kind of runner, server memory reached 3.5 GiB while scoring this model
([run][proberun]).

#### Step 7: the files

<!-- gate: output -->
```text
16 weight and tokenizer files match their pinned SHA-256
arc-easy-test.parquet: sha256 4160597d618ae851... matches the pin
squad-validation.parquet: sha256 8c6646d36bd5a950... matches the pin

600 multiple choice, 300 short answer
the gate's set: 300 multiple choice, 300 short answers, sha256 c9a06a823986a678...
flip-exp: 1 of 272 tensors changed
zero-rows: 1 of 272 tensors changed
instruct    270885824 bytes  sha256 9dcbcfb776034649dffed3827834a7ad02ab17bc4aff9cefdf43136d7b7e9d5e
base        270885376 bytes  sha256 5de662506c54cb7f75cbbf8b7788f2d3f290409b21bd9975447afedd9ec92418
flip-exp    270885824 bytes  sha256 6bf0bbab565158452080de57488b00c9f5e2a69d8284e270276e03471fe1ee45
zero-rows   270885824 bytes  sha256 890d2cd0555260d6c287f6ba77289b2ee0d9f42881a0ba4c54d4136e4643c5ef
q8          144815776 bytes  sha256 11c96269e7e63e6e85f610e6bc7fbc77bc3c729fc637252193f129a2a6f6b1ab
```

The base model is the same network before instruction tuning. `q8` is an
8-bit copy made by llama.cpp, `flip-exp` has one high exponent bit of one value
flipped, and `zero-rows` has 1 percent of the embedding rows set to zero.

#### Step 8: the raw prompt and the chat template

**Predict first.** The instruct model was tuned for chat; the base model was
not. Which scores higher on the bare text `Question: ... Answer:`? And what
happens to the raw score if the instruct model is served with the wrong chat
template?

```bash
for m in instruct base wrongtemplate; do for p in raw chat; do printf '%-14s %-5s ' $m $p; scorer show out/$m-$p.json; done; done
```

<!-- gate: output -->
```text
instruct       raw   right 171 of 300 (0.570), probability of the right choice 0.534
instruct       chat  right 161 of 300 (0.537), probability of the right choice 0.501
base           raw   right 205 of 300 (0.683), probability of the right choice 0.620
base           chat  right 139 of 300 (0.463), probability of the right choice 0.416
wrongtemplate  raw   right 171 of 300 (0.570), probability of the right choice 0.534
wrongtemplate  chat  right 129 of 300 (0.430), probability of the right choice 0.417
```

The raw score rates the base model 205 of 300 against 171 for the instruct
model. A team that released the base model by mistake would see a better
number. Through the chat template the order is right, 161 against 139.

The wrong template (a `[INST]` style that this model never saw) gives **the
same raw score** as the correct one, 171, because the raw prompt never touches
the template. Through the template it falls to 129. A gate that scores the bare
prompt is blind to every fault in the template. Score through the template.

#### How far one score moves

**Predict first.** The instruct model gets 0.537 on 300 questions. What might
it get on a different draw of 50?

```bash
scorer spread out/instruct-chat.json 50,100,300
```

<!-- gate: output -->
```text
  50 questions drawn: accuracy 0.400 to 0.680 (95 percent of 2000 draws)
 100 questions drawn: accuracy 0.440 to 0.630 (95 percent of 2000 draws)
 300 questions drawn: accuracy 0.483 to 0.590 (95 percent of 2000 draws)
```

Draws of 50 questions from the same answers range from 0.400 to 0.680. An
absolute threshold ("block below 0.50") therefore judges the questions more
than the model. The gate compares the candidate with the serving release
**question by question on the same set**, so the luck both models share cancels.
What is left is the questions they answer differently, and there the set still
decides.

The rules, in [`compare.go`][fcmp]:

```go
// Counts are compared as integers, so a drop of exactly the margin passes.
why := ""
switch {
case (bt.Right-ct.Right)*1000 > m.Accuracy*bt.N:
	why = "WorseAccuracy"
case bt.GoldProb-ct.GoldProb > float64(m.GoldProbability)/1000:
	why = "WorseProbability"
case (bt.Holds-ct.Holds)*1000 > m.Contains*bt.Answers:
	why = "WorseAnswers"
case sameModel && same*1000 < m.Agreement*bt.N:
	why = "NotTheSameModel"
}
```

The first three ask "is it worse": the drop in accuracy, in the mean
probability of the right choice, and in the share of short answers that contain
a right one. The fourth asks "is it the same model", and applies only when the
release sets `sameModel: true`. A retrained model is supposed to choose
differently, so agreement would block every real improvement. Margins are in
thousandths: the lab's 30, 20 and 30 allow a drop of 0.03, 0.02 and 0.03, and
`agreement: 950` asks for the same choice on 95 percent of the multiple choice
questions.

### Part C: releases on kind

#### Step 9: the cluster and its manifests

First the files you are about to apply. The CRD:

```yaml
apiVersion: apiextensions.k8s.io/v1
kind: CustomResourceDefinition
metadata:
  name: modelreleases.release.bookstore.example
spec:
  group: release.bookstore.example
  scope: Namespaced
  names: {kind: ModelRelease, listKind: ModelReleaseList, plural: modelreleases, singular: modelrelease, shortNames: [mr]}
  versions:
    - name: v1alpha1
      served: true
      storage: true
      subresources: {status: {}}
      additionalPrinterColumns:
        - {name: Phase, type: string, jsonPath: .status.phase}
        - {name: Reason, type: string, jsonPath: .status.reason}
        - {name: Weight, type: integer, jsonPath: .status.weight}
        - {name: Age, type: date, jsonPath: .metadata.creationTimestamp}
      schema:
        openAPIV3Schema:
          type: object
          required: [spec]
          properties:
            metadata:
              type: object
              properties:
                # Job names are built from it.
                name: {type: string, maxLength: 40}
            spec:
              type: object
              required: [route, model, image, questions, sameModel, cpu, margins, traffic]
              # What was evaluated is what is released. Only paused may change.
              x-kubernetes-validations:
                - rule: >-
                    self.route == oldSelf.route && self.model == oldSelf.model && self.image == oldSelf.image &&
                    self.questions == oldSelf.questions && self.sameModel == oldSelf.sameModel &&
                    self.cpu == oldSelf.cpu && self.margins == oldSelf.margins && self.traffic == oldSelf.traffic
                  message: "spec is immutable, except paused: make a new ModelRelease"
              properties:
                route: {type: string, minLength: 1, maxLength: 253}
                model: {type: string, pattern: "^[0-9a-f]{64}$"}
                image: {type: string, maxLength: 512, pattern: "@sha256:[0-9a-f]{64}$"}
                questions: {type: string, pattern: "^[0-9a-f]{64}$"}
                sameModel: {type: boolean}
                cpu: {type: string, pattern: "^[0-9]+m?$"}
                paused: {type: boolean}
                # The creator writes these, so they are bounded: no release
                # can switch a gate off.
                margins:
                  type: object
                  required: [accuracy, goldProbability, contains, agreement]
                  properties:
                    accuracy: {type: integer, minimum: 0, maximum: 100}
                    goldProbability: {type: integer, minimum: 0, maximum: 100}
                    contains: {type: integer, minimum: 0, maximum: 100}
                    agreement: {type: integer, minimum: 900, maximum: 1000}
                traffic:
                  type: object
                  required: [steps, holdSeconds, deadlineSeconds, minRequests, latencyLimitMs, maxSlowPercent, maxErrorPercent]
                  properties:
                    steps:
                      type: array
                      minItems: 1
                      maxItems: 10
                      items: {type: integer, minimum: 1, maximum: 100}
                      x-kubernetes-validations:
                        - {rule: "self[size(self) - 1] == 100", message: "the last step is 100"}
                    holdSeconds: {type: integer, minimum: 1, maximum: 86400}
                    deadlineSeconds: {type: integer, minimum: 1, maximum: 86400}
                    minRequests: {type: integer, minimum: 20}
                    # A bucket edge of the gateway's histogram, so that slow
                    # requests are counted and never estimated.
                    latencyLimitMs: {type: integer, enum: [500, 1000, 2500, 5000, 10000]}
                    maxSlowPercent: {type: integer, minimum: 0, maximum: 10}
                    maxErrorPercent: {type: integer, minimum: 0, maximum: 10}
            status:
              type: object
              x-kubernetes-preserve-unknown-fields: true
```

Three namespaces, all `restricted`; the model volume, bound read-only into two
of them; and the network rules:

```yaml
# Namespaces, the model volume and the network rules of the three namespaces.
# The model files and the question set are on the node at /models, each named
# by its SHA-256, and every Pod that reads them mounts them read-only.
apiVersion: v1
kind: Namespace
metadata: {name: p12-27-system, labels: {pod-security.kubernetes.io/enforce: restricted, pod-security.kubernetes.io/audit: restricted, pod-security.kubernetes.io/warn: restricted}}
---
apiVersion: v1
kind: Namespace
metadata: {name: p12-27-eval, labels: {pod-security.kubernetes.io/enforce: restricted, pod-security.kubernetes.io/audit: restricted, pod-security.kubernetes.io/warn: restricted}}
---
apiVersion: v1
kind: Namespace
metadata: {name: p12-27-serve, labels: {pod-security.kubernetes.io/enforce: restricted, pod-security.kubernetes.io/audit: restricted, pod-security.kubernetes.io/warn: restricted}}
---
# A hostPath volume is not allowed in a restricted Pod. A claim is, and an
# administrator decides what stands behind it.
apiVersion: v1
kind: PersistentVolume
metadata: {name: p12-27-models-eval}
spec:
  capacity: {storage: 2Gi}
  accessModes: [ReadOnlyMany]
  storageClassName: ""
  claimRef: {namespace: p12-27-eval, name: models}
  hostPath: {path: /models, type: Directory}
---
apiVersion: v1
kind: PersistentVolume
metadata: {name: p12-27-models-serve}
spec:
  capacity: {storage: 2Gi}
  accessModes: [ReadOnlyMany]
  storageClassName: ""
  claimRef: {namespace: p12-27-serve, name: models}
  hostPath: {path: /models, type: Directory}
---
apiVersion: v1
kind: PersistentVolumeClaim
metadata: {name: models, namespace: p12-27-eval}
spec: {accessModes: [ReadOnlyMany], storageClassName: "", resources: {requests: {storage: 2Gi}}}
---
apiVersion: v1
kind: PersistentVolumeClaim
metadata: {name: models, namespace: p12-27-serve}
spec: {accessModes: [ReadOnlyMany], storageClassName: "", resources: {requests: {storage: 2Gi}}}
---
# Evaluation Pods parse a file nobody has vouched for: no traffic in or out.
# Inside one Pod the scorer still reaches its engine on 127.0.0.1.
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: nothing, namespace: p12-27-eval}
spec: {podSelector: {}, policyTypes: [Ingress, Egress]}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny, namespace: p12-27-serve}
spec: {podSelector: {}, policyTypes: [Ingress, Egress]}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: gateway-to-models, namespace: p12-27-serve}
spec:
  podSelector: {}
  policyTypes: [Ingress]
  ingress:
    - from: [{namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: envoy-gateway-system}}}]
      ports: [{port: 8080, protocol: TCP}]
```

A `hostPath` volume is not allowed under `restricted` and a claim is
([Pod Security Standards][pss]), so the administrator decides what stands
behind the claim. The evaluation namespace's policy has no rules at all: no
traffic in or out. A Pod's own containers still reach each other on
`127.0.0.1`, which is how the scorer talks to its engine.

The two slots. Each starts at 0 replicas, with arguments the controller
replaces:

```yaml
# The two slots. Each starts with no replicas; the controller points one at a
# file and starts it. The argument lists here are placeholders it replaces.
apiVersion: apps/v1
kind: Deployment
metadata: {name: llm-blue, namespace: p12-27-serve}
spec:
  replicas: 0
  strategy: {type: Recreate}
  selector: {matchLabels: {app: llm-blue}}
  template:
    metadata: {labels: {app: llm-blue}}
    spec:
      automountServiceAccountToken: false
      enableServiceLinks: false
      terminationGracePeriodSeconds: 10
      securityContext: {runAsNonRoot: true, runAsUser: 65532, runAsGroup: 65532, seccompProfile: {type: RuntimeDefault}}
      initContainers:
        # The digest is checked before the engine reads the file.
        - name: verify
          image: p12-27/model-release:v1
          command: [/scorer]
          args: [verify]
          securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
          resources: {requests: {cpu: 100m, memory: 32Mi}, limits: {memory: 128Mi}}
          volumeMounts: [{name: models, mountPath: /models, readOnly: true}]
      containers:
        - name: llama
          # ghcr.io/ggml-org/llama.cpp:server-v1.2.0
          image: ghcr.io/ggml-org/llama.cpp@sha256:e3f7294ef852457f7eaebcd34bf021e26a5d3433d5f8f01183787debd3e109ca
          ports: [{containerPort: 8080}]
          readinessProbe: {httpGet: {path: /health, port: 8080}, periodSeconds: 2, timeoutSeconds: 5, failureThreshold: 5}
          securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
          resources: {requests: {cpu: 100m, memory: 256Mi}, limits: {cpu: "1", memory: 1Gi}}
          volumeMounts: [{name: models, mountPath: /models, readOnly: true}]
      volumes: [{name: models, persistentVolumeClaim: {claimName: models, readOnly: true}}]
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: llm-green, namespace: p12-27-serve}
spec:
  replicas: 0
  strategy: {type: Recreate}
  selector: {matchLabels: {app: llm-green}}
  template:
    metadata: {labels: {app: llm-green}}
    spec:
      automountServiceAccountToken: false
      enableServiceLinks: false
      terminationGracePeriodSeconds: 10
      securityContext: {runAsNonRoot: true, runAsUser: 65532, runAsGroup: 65532, seccompProfile: {type: RuntimeDefault}}
      initContainers:
        # The digest is checked before the engine reads the file.
        - name: verify
          image: p12-27/model-release:v1
          command: [/scorer]
          args: [verify]
          securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
          resources: {requests: {cpu: 100m, memory: 32Mi}, limits: {memory: 128Mi}}
          volumeMounts: [{name: models, mountPath: /models, readOnly: true}]
      containers:
        - name: llama
          # ghcr.io/ggml-org/llama.cpp:server-v1.2.0
          image: ghcr.io/ggml-org/llama.cpp@sha256:e3f7294ef852457f7eaebcd34bf021e26a5d3433d5f8f01183787debd3e109ca
          ports: [{containerPort: 8080}]
          readinessProbe: {httpGet: {path: /health, port: 8080}, periodSeconds: 2, timeoutSeconds: 5, failureThreshold: 5}
          securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
          resources: {requests: {cpu: 100m, memory: 256Mi}, limits: {cpu: "1", memory: 1Gi}}
          volumeMounts: [{name: models, mountPath: /models, readOnly: true}]
      volumes: [{name: models, persistentVolumeClaim: {claimName: models, readOnly: true}}]
---
apiVersion: v1
kind: Service
metadata: {name: llm-blue, namespace: p12-27-serve}
spec: {selector: {app: llm-blue}, ports: [{port: 8080}]}
---
apiVersion: v1
kind: Service
metadata: {name: llm-green, namespace: p12-27-serve}
spec: {selector: {app: llm-green}, ports: [{port: 8080}]}
```

The gateway, one proxy, and a Service for its metrics on port 19001
([proxy metrics][egmetrics]):

```yaml
# One Envoy Gateway proxy in front of the two slots. The HTTPRoute is created
# separately, under the controller's field manager.
apiVersion: gateway.envoyproxy.io/v1alpha1
kind: EnvoyProxy
metadata: {name: p12-27-proxy, namespace: envoy-gateway-system}
spec:
  provider:
    type: Kubernetes
    kubernetes:
      envoyDeployment:
        replicas: 1
        container:
          # docker.io/envoyproxy/envoy:distroless-v1.40.2, the default of Envoy Gateway v1.10.1
          image: docker.io/envoyproxy/envoy:distroless-v1.40.2@sha256:09ca6f2140a61ad8df11779a4a30d52b48433d444466328494f9188c9c35eded
          resources: {requests: {cpu: 50m, memory: 128Mi}, limits: {memory: 512Mi}}
      envoyService: {type: ClusterIP}
---
apiVersion: gateway.networking.k8s.io/v1
kind: GatewayClass
metadata: {name: p12-27}
spec:
  controllerName: gateway.envoyproxy.io/gatewayclass-controller
  parametersRef: {group: gateway.envoyproxy.io, kind: EnvoyProxy, name: p12-27-proxy, namespace: envoy-gateway-system}
---
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata: {name: llm, namespace: p12-27-serve}
spec:
  gatewayClassName: p12-27
  listeners: [{name: http, port: 80, protocol: HTTP}]
---
# The proxy's counters, which are where the controller reads errors and latency.
apiVersion: v1
kind: Service
metadata: {name: proxy-stats, namespace: envoy-gateway-system}
spec:
  selector: {gateway.envoyproxy.io/owning-gateway-name: llm}
  ports: [{port: 19001}]
```

Envoy Gateway v1.10.1 leaves the proxy's root filesystem writable, because
Envoy writes a log file and a socket there
([`resource.go`][egproxy]); the rest of the Pod met `restricted`.

The controller's account, rights, Deployment and network rules. Replace
`192.0.2.1`, a documentation address, with your API server endpoint before you
apply it (the script does this with `sed`):

```yaml
# The controller and the least it can work with: one named route, two named
# Deployments, Jobs and results in one namespace. It reads no Secret, creates
# no Deployment and cannot create a route.
# 192.0.2.1, a documentation address, stands for the address of the cluster's
# API server endpoint. Replace it before you apply this file.
apiVersion: v1
kind: ServiceAccount
metadata: {name: model-release, namespace: p12-27-system}
automountServiceAccountToken: false
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata: {name: model-release, namespace: p12-27-serve}
rules:
  - apiGroups: [release.bookstore.example]
    resources: [modelreleases]
    verbs: [get, list, watch]
  - apiGroups: [release.bookstore.example]
    resources: [modelreleases/status]
    verbs: [update]
  - apiGroups: [gateway.networking.k8s.io]
    resources: [httproutes]
    resourceNames: [llm]
    verbs: [get, patch]
  - apiGroups: [apps]
    resources: [deployments]
    resourceNames: [llm-blue, llm-green]
    verbs: [get, patch]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata: {name: model-release, namespace: p12-27-eval}
rules:
  - apiGroups: [batch]
    resources: [jobs]
    verbs: [get, create, delete]
  - apiGroups: [""]
    resources: [pods]
    verbs: [list]
  - apiGroups: [""]
    resources: [configmaps]
    verbs: [get, create]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata: {name: model-release, namespace: p12-27-serve}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: Role, name: model-release}
subjects: [{kind: ServiceAccount, name: model-release, namespace: p12-27-system}]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata: {name: model-release, namespace: p12-27-eval}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: Role, name: model-release}
subjects: [{kind: ServiceAccount, name: model-release, namespace: p12-27-system}]
---
# One replica, and Recreate: two controllers could both find the route free.
# Recreate covers rollouts only; there is no leader election here.
apiVersion: apps/v1
kind: Deployment
metadata: {name: model-release, namespace: p12-27-system}
spec:
  replicas: 1
  strategy: {type: Recreate}
  selector: {matchLabels: {app: model-release}}
  template:
    metadata: {labels: {app: model-release}}
    spec:
      serviceAccountName: model-release
      automountServiceAccountToken: true
      enableServiceLinks: false
      securityContext: {runAsNonRoot: true, runAsUser: 65532, runAsGroup: 65532, seccompProfile: {type: RuntimeDefault}}
      containers:
        - name: controller
          image: p12-27/model-release:v1
          ports: [{name: metrics, containerPort: 8080}]
          securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
          resources: {requests: {cpu: 20m, memory: 32Mi}, limits: {memory: 128Mi}}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny, namespace: p12-27-system}
spec: {podSelector: {}, policyTypes: [Ingress, Egress]}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: controller-egress, namespace: p12-27-system}
spec:
  podSelector: {matchLabels: {app: model-release}}
  policyTypes: [Egress]
  egress:
    - to: [{ipBlock: {cidr: 192.0.2.1/32}}]
      ports: [{port: 6443, protocol: TCP}]
    - to: [{namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: envoy-gateway-system}}}]
      ports: [{port: 19001, protocol: TCP}]
    - to: [{namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: kube-system}}}]
      ports: [{port: 53, protocol: UDP}, {port: 53, protocol: TCP}]
```

`resourceNames` limits `patch` to one HTTPRoute and two Deployments. The
controller has no `create` on either, and no access to Secrets. Of the Pods this
chapter's manifests and Jobs create, only the controller's mounts a token. Envoy
Gateway's own control plane has its own.

That Role is narrow and not harmless. A stolen controller token can patch the
image of either Deployment, and can create any `restricted` Job in the
evaluation namespace.

```bash
kubectl apply -f src/deploy/crd.yaml && kubectl wait --for=condition=Established crd/modelreleases.release.bookstore.example --timeout=60s
kubectl apply -f src/deploy/base.yaml -f src/deploy/serving.yaml -f src/deploy/gateway.yaml -f controller.yaml
```

<!-- gate: output -->
```text
customresourcedefinition.apiextensions.k8s.io/modelreleases.release.bookstore.example created
customresourcedefinition.apiextensions.k8s.io/modelreleases.release.bookstore.example condition met
# ...
serviceaccount/model-release created
role.rbac.authorization.k8s.io/model-release created
role.rbac.authorization.k8s.io/model-release created
rolebinding.rbac.authorization.k8s.io/model-release created
rolebinding.rbac.authorization.k8s.io/model-release created
deployment.apps/model-release created
networkpolicy.networking.k8s.io/default-deny created
networkpolicy.networking.k8s.io/controller-egress created
```

The HTTPRoute is not in those files. `model-release --print-route llm` prints
it as JSON, and the script applies that under the controller's field manager.
It is this object, written here as YAML:

```yaml
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata: {name: llm, namespace: p12-27-serve}
spec:
  parentRefs: [{group: gateway.networking.k8s.io, kind: Gateway, name: llm}]
  rules:
    - matches: [{path: {type: PathPrefix, value: /}}]
      backendRefs:
        - group: ""
          kind: Service
          name: llm-blue
          port: 8080
          weight: 100
          filters: [{type: ResponseHeaderModifier, responseHeaderModifier: {set: [{name: x-model-slot, value: blue}]}}]
        - group: ""
          kind: Service
          name: llm-green
          port: 8080
          weight: 0
          filters: [{type: ResponseHeaderModifier, responseHeaderModifier: {set: [{name: x-model-slot, value: green}]}}]
```

```bash
kubectl apply -n p12-27-serve --server-side --field-manager=model-release -f route.json
kubectl -n p12-27-system rollout status deploy/model-release --timeout=240s
kubectl -n p12-27-serve wait --for=condition=Programmed gateway/llm --timeout=300s
A=system:serviceaccount:p12-27-system:model-release
printf 'patch httproute llm: ';   kubectl auth can-i patch httproutes/llm -n p12-27-serve --as=$A 2>/dev/null
printf 'patch any httproute: ';   kubectl auth can-i patch httproutes -n p12-27-serve --as=$A 2>/dev/null
printf 'create deployments: ';    kubectl auth can-i create deployments -n p12-27-serve --as=$A 2>/dev/null
printf 'read secrets: ';          kubectl auth can-i get secrets -n p12-27-serve --as=$A 2>/dev/null
```

<!-- gate: output -->
```text
httproute.gateway.networking.k8s.io/llm serverside-applied
# ...
patch httproute llm: yes
patch any httproute: no
create deployments: no
read secrets: no
```

The route has two backendRefs with a header filter each. In Envoy Gateway, a
backendRef with filters gets its own Envoy cluster ([`xds.go`][egxds]), so the
proxy counts each slot on its own. The header `x-model-slot` also tells a
client which slot answered. The `rules` list of an HTTPRoute is atomic
([types][httproute]): whoever writes one weight owns every rule. With more than
one proxy replica the controller would have to add up their counters; the lab
runs one. There is no InferencePool here: see [12.15][c1215].

#### Step 10: the first release, and a killed shard

The first release on a route has nothing to compare with. It is still verified
and evaluated, its results become the baseline, and it takes all traffic at
once. Anything passes here, so choose the first one with care.

<!-- gate: output -->
```text
apiVersion: release.bookstore.example/v1alpha1
kind: ModelRelease
metadata: {name: v1, namespace: p12-27-serve}
spec:
  route: llm
  model: 9dcbcfb776034649dffed3827834a7ad02ab17bc4aff9cefdf43136d7b7e9d5e
  image: ghcr.io/ggml-org/llama.cpp@sha256:e3f7294ef852457f7eaebcd34bf021e26a5d3433d5f8f01183787debd3e109ca
  questions: c9a06a823986a67836708e137d02aac21996676ca4947002736ed6aeeeedb0d7
  sameModel: false
  cpu: "2"
  margins: {accuracy: 30, goldProbability: 20, contains: 30, agreement: 950}
  traffic:
    steps: [10, 50, 100]
    holdSeconds: 30
    deadlineSeconds: 240
    minRequests: 20
    latencyLimitMs: 2500
    maxSlowPercent: 5
    maxErrorPercent: 2
```

20 requests a step is a lab number. With it one error fails the step, and a
copy that fails 5 percent of its requests still shows no error in about a third
of steps (0.95^20 = 0.36). To check a 2 percent limit, ask for several hundred
requests a step.

`latencyLimitMs` must be one of the gateway histogram's bucket edges (the CRD
allows 500, 1000, 2500, 5000 and 10000), so that slow requests are counted and
never estimated. While two shards run, the script deletes one Pod, a
deliberate failure:

```bash
kubectl -n p12-27-eval delete pod $(kubectl -n p12-27-eval get pods --field-selector=status.phase=Running -o name | grep evaluate | head -n 1 | cut -d/ -f2) --wait=false
```

<!-- gate: output -->
```text
pod "v1-evaluate-755b1980-0-z2pjj" deleted from p12-27-eval namespace
```

The evaluation is an [Indexed Job][indexed] of 4 shards, 2 at a time. Each shard
has a `verify` init container, the engine as a [native sidecar][sidecar], and
the scorer. A shard reports through its termination message, which holds 4096
bytes per container and 12 KiB per Pod ([termination messages][termmsg]). No
token and no network are needed for that. A shard of this set is a few hundred
bytes; a much larger set needs more shards or other storage.

```bash
kubectl -n p12-27-eval get pods -o json | jq -r '[.items[] | select(.status.phase=="Running")][0] | "token mounted: \(.spec.automountServiceAccountToken), model volume read-only: \(.spec.volumes[0].persistentVolumeClaim.readOnly), containers: \([.spec.initContainers[].name, .spec.containers[].name] | join(" "))"'
```

<!-- gate: output -->
```text
token mounted: false, model volume read-only: true, containers: verify engine score
```

The same small probe Pod runs in the evaluation namespace and in
`p12-27-open`, a `restricted` namespace that the script makes with no
NetworkPolicy. The second run is the control that proves the probe can succeed.
The script writes the Pod to `probe.yaml`:

```yaml
apiVersion: v1
kind: Pod
metadata: {name: probe}
spec:
  restartPolicy: Never
  automountServiceAccountToken: false
  securityContext: {runAsNonRoot: true, runAsUser: 65534, runAsGroup: 65534, seccompProfile: {type: RuntimeDefault}}
  containers:
    - name: probe
      image: busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662 # busybox 1.36
      command: [sh, -c, "sleep 5; wget -S --spider -T 8 http://1.1.1.1 2>&1 | grep -q 'HTTP/' && echo the internet answers || echo no route out"]
      securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
      resources: {requests: {cpu: 10m, memory: 16Mi}, limits: {memory: 32Mi}}
```

```bash
for ns in p12-27-eval p12-27-open; do kubectl -n $ns apply -f probe.yaml >/dev/null; done
for ns in p12-27-eval p12-27-open; do kubectl -n $ns wait --for=jsonpath='{.status.phase}'=Succeeded pod/probe --timeout=120s >/dev/null; printf '%-13s ' $ns; kubectl -n $ns logs probe; kubectl -n $ns delete pod probe >/dev/null; done
```

<!-- gate: output -->
```text
p12-27-eval   no route out
p12-27-open   the internet answers
```

Memory inside the node while two shards ran:

<!-- gate: output -->
```text
score        7.492MB
score        8.008MB
controller   13.11MB
engine       135.7MB
envoy        17.44MB
engine       140.6MB
```

The controller merges the shards and writes them once into an immutable
ConfigMap (the limit is 1 MiB, [ConfigMaps][cm]). Each multiple choice question
takes five characters and each short answer one.

<!-- gate: output -->
```text
t+  0s  Evaluating weight=0 
t+156s  Shifting weight=0 
t+160s  Released weight=0 FirstRelease
status: nothing served before it
# ...
JOB                    SUCCEEDED   FAILED
v1-evaluate-755b1980   4           1
v1-verify-755b1980     1           <none>
immutable: true, 1818 characters of results
{"accuracyDrop":0,"agreement":1000,"baseline":"","containsDrop":0,"goldProbabilityDrop":0,"model":"9dcbcfb776034649dffed3827834a7ad02ab17bc4aff9cefdf43136d7b7e9d5e","pass":true}
NAME        READY   UP-TO-DATE   AVAILABLE   AGE
llm-blue    1/1     1            1           4m23s
llm-green   0/0     0            0           4m23s
llm-blue 100, llm-green 0
```

The Job shows `SUCCEEDED 4` and `FAILED 1`: the deleted shard was run again.
Only a succeeded Pod's message is read, so no question counted twice. The blue
slot serves all traffic and green has no Pod.

#### Step 12: good answers, bad speed

This release claims the same model file, so it passes the quality gate by
construction, and limits the engine to 0.15 CPU.

**Predict first.** Which gate stops it, and after how many requests have met
the slow copy?

<!-- gate: output -->
```text
t+  0s  Verifying weight=0 
t+  4s  Evaluating weight=0 
t+214s  Shifting weight=0 
status: against "v1", drop in thousandths: accuracy 0, probability 0, answers 0; same choice 1000
two clients start calling:
t+  0s  Shifting weight=0 
t+  7s  Shifting weight=10 
t+122s  RolledBack weight=0 TooSlow
status: at 10 percent: 20 requests, 0 errors, 19 slower than 2500 ms
```

```bash
kubectl -n p12-27-serve get mr v2-slow -o json | jq -c .status.scores
kubectl -n p12-27-serve get mr v2-slow -o json | jq -c .status.seen
load_summary
weights
```

<!-- gate: output -->
```text
{"accuracyDrop":0,"agreement":1000,"baseline":"v1","containsDrop":0,"goldProbabilityDrop":0,"model":"9dcbcfb776034649dffed3827834a7ad02ab17bc4aff9cefdf43136d7b7e9d5e","pass":true}
{"errors":0,"slow":19,"total":20}
blue     195 requests, 0 not 200, 0 slower than 2.5 s, mean 0.33 s
green     20 requests, 0 not 200, 20 slower than 2.5 s, mean 6.60 s
llm-blue 100, llm-green 0
```

The quality gate saw the same file and reported no drop and every choice the
same. It cannot see speed: the evaluation engine does not run under the serving
copy's CPU limit, and the gate reads answers, not times. At 10 percent the
gateway had counted 20 requests, 19 of them slower than 2.5 s, and the
controller set the weight to 0. The clients saw
20 requests on green, all slower than 2.5 s, against 195 on blue with none
slow. That is the cost of finding a slow copy this way: about twenty requests
met it.

This is why there are two gates. Each passes what the other one stops.

#### Steps 13 and 14: the wrong file, and one flipped bit

**Predict first.** The file under a release's digest is replaced with another.
At which phase does it stop?

The script puts the bit-flipped file at the path the 8-bit copy's digest names,
a deliberate tampering:

<!-- gate: output -->
```text
t+  0s  Verifying weight=0 
t+  6s  Rejected weight=0 DigestMismatch
status: verify: sha256 mismatch: /models/11c96269e7e63e6e85f610e6bc7fbc77bc3c729fc637252193f129a2a6f6b1ab.gguf: sha256 is 6bf0bbab565158452080de57488b00c9f5e2a69d8284e270276e03471fe1ee45, the release names 11c96269e7e63e6e85f610e6bc7fbc77bc3c729fc637252193f129a2a6f6b1ab
```

`Verifying` hashed the file before any engine parsed it. The serving Pod has the
same check as an init container, so a file changed after evaluation also fails
there.

Now the same damaged file under its own, honest digest. A digest proves that
the file is the one named, not that it is any good.

**Predict first.** One bit of 270 million bytes is wrong. How much does the
score move?

<!-- gate: output -->
```text
t+  0s  Verifying weight=0 
t+  4s  Evaluating weight=0 
t+223s  Rejected weight=0 WorseAccuracy
status: against "v1", drop in thousandths: accuracy 270, probability 241, answers 487; same choice 363
```

```bash
kubectl -n p12-27-serve get mr v4-bitflip -o json | jq -c .status.scores
evalsize v1; evalsize v4-bitflip; scorer compare out/v1.json out/v4-bitflip.json
```

<!-- gate: output -->
```text
{"accuracyDrop":270,"agreement":363,"baseline":"v1","containsDrop":487,"goldProbabilityDrop":241,"model":"6bf0bbab565158452080de57488b00c9f5e2a69d8284e270276e03471fe1ee45","pass":false}
release   right 161 of 300, probability of the right choice 0.501, answers that hold a right answer 146 of 300
candidate right 80 of 300, probability of the right choice 0.260, answers that hold a right answer 0 of 300
drop in thousandths: accuracy 270, probability 241, answers 487; same choice 363: BLOCK WorseAccuracy
```

One flipped bit in one value was enough. Accuracy fell from 161 to 80 of
300, and no short answer out of 300 held a right answer. The file loaded, the
server started and it would have answered 200. No traffic reached it.

#### Step 15: the 8-bit copy, and nobody calling

An 8-bit copy is about half the size (step 7) and is the honest hard case: it
is not damaged, and it is not identical. It is released as `sameModel: true`
with a 90 second deadline and no load.

**Predict first.** Does it pass "the same model"? And what does the controller
do at 10 percent if nobody sends a request?

<!-- gate: output -->
```text
t+  1s  Verifying weight=0 
t+  5s  Evaluating weight=0 
t+225s  Shifting weight=0 
t+229s  Shifting weight=10 
t+320s  NeedsPerson weight=0 TooFewRequests
status: at 10 percent: 0 requests, 0 errors, 0 slower than 2500 ms
```

```bash
evalsize v1; evalsize v5-8bit; scorer compare -same-model out/v1.json out/v5-8bit.json
kubectl -n p12-27-serve get mr v5-8bit -o json | jq -c .status.seen
weights
```

<!-- gate: output -->
```text
release   right 161 of 300, probability of the right choice 0.501, answers that hold a right answer 146 of 300
candidate right 162 of 300, probability of the right choice 0.498, answers that hold a right answer 144 of 300
drop in thousandths: accuracy -3, probability 4, answers 7; same choice 956: pass
{"errors":0,"slow":0,"total":0}
llm-blue 100, llm-green 0
```

It passes: one question more, 2 short answers fewer, and the same choice on
287 of 300 (956 thousandths, at least 950 needed). The margin is not large. In
a rehearsal on another runner the same kind of copy also scored agreement 956,
with drops of 7, 7 and 17 thousandths ([run][reh956]). In a separate experiment the
16-bit file gave identical choices on every runner tried, so expect a quantised
copy to answer a little differently on another CPU, and judge it against
results from the same kind of machine. The cause was not tested.

Then nobody called. Zero requests is not a healthy service, so after the
deadline the controller set the weight back to 0 and asked for a person.
[Step 3](#step-3-two-broken-builds) showed what the other choice does.

#### Step 16: a miss, and a person at the route

This is the gate's miss, shown on purpose.

**Predict first.** 1 percent of the embedding rows are zero. Does the gate block
it?

<!-- gate: output -->
```text
t+  0s  Verifying weight=0 
t+  4s  Evaluating weight=0 
t+214s  Shifting weight=0 
status: against "v1", drop in thousandths: accuracy 10, probability 14, answers 27; same choice 953
```

It passed. The drops are 10, 14 and 27 thousandths against margins of 30, 20
and 30, and it was released as a new model, not as a copy. With
`sameModel: true` it would also have passed, by 3 thousandths (953 against
950). Each row of that table belongs to one token, so some tokens lost their
vectors. The likely reason for the small drop is that these science and reading
questions seldom use them; that was not tested.

A result this near a margin is not a verdict. In a separate experiment on the
same kind of runner, redrawing the questions (300 multiple choice and 150 short
answers) made the same rules block this copy in about half of the draws, and
the 8-bit copy in about a quarter ([one of the scoring runs][probe2]). Use more
questions, above all for a retrained model, which differs from the old one on
many of them.

A separate experiment on the same kind of runner tried 22 damaged copies of
this model ([one of the scoring runs][probe2]). The recommended rules blocked
16, or 18 with agreement. Among the misses were one flipped sign bit, one
attention head's share of one matrix set to zero, and these zeroed rows. The
experiment did not test truncated files, low-rank adapters, GPU faults or
damage that only shows in long answers.

The margins are a **policy choice**: how much worse you accept. They cannot be
derived from repeat noise, because on the same file that noise was about zero
in the experiment. The noise that matters is the spread over which questions
were drawn. What the gate does is catch large damage cheaply.

While this release is at 10 percent with load running, a person takes the
candidate out by hand:

<!-- gate: output -->
```text
t+  2s  Shifting weight=10 
status: against "v1", drop in thousandths: accuracy 10, probability 14, answers 27; same choice 953
a person takes the candidate out by hand:
```

```bash
kubectl -n p12-27-serve patch httproute llm --type=json -p '[{"op":"replace","path":"/spec/rules/0/backendRefs/0/weight","value":100},{"op":"replace","path":"/spec/rules/0/backendRefs/1/weight","value":0}]'
```

<!-- gate: output -->
```text
httproute.gateway.networking.k8s.io/llm patched
# ...
t+  0s  Shifting weight=10 
t+  2s  NeedsPerson weight=10 RouteTaken
status: the route was changed by someone else: Apply failed with 1 conflict: conflict with "kubectl-patch" using gateway.networking.k8s.io/v1: .spec.rules
```

The controller applies the route **without force**, so the API server refuses
and names who holds the field. The controller stops at `NeedsPerson` and does
not put the weight back. It does not fight a person. Its status still reads
weight 10, the weight it wanted, while the route says 0:

```bash
evalsize v1; evalsize v6-zerorows; scorer compare out/v1.json out/v6-zerorows.json
weights
kubectl -n p12-27-serve get httproute llm -o json --show-managed-fields | jq -r '.metadata.managedFields[] | "\(.manager) \(.operation) \(.subresource // "spec"): \(.fieldsV1 | (."f:spec" // {}) | keys | join(" "))"'
```

<!-- gate: output -->
```text
release   right 161 of 300, probability of the right choice 0.501, answers that hold a right answer 146 of 300
candidate right 158 of 300, probability of the right choice 0.487, answers that hold a right answer 138 of 300
drop in thousandths: accuracy 10, probability 14, answers 27; same choice 953: pass
llm-blue 100, llm-green 0
model-release Apply spec: f:parentRefs
envoy-gateway Update status: 
kubectl-patch Update spec: f:rules
```

The write path:

```go
// Weights applies without force. If a person has changed the rules since, the
// API server refuses with a conflict that names them.
func (k *Kube) Weights(ctx context.Context, route, slot string, percent int) error {
	want := k.route(route, slot, percent)
	live := want.DeepCopy()
	if err := k.Client.Get(ctx, client.ObjectKeyFromObject(want), live); err != nil {
		return err
	}
	if equality.Semantic.DeepEqual(live.Object["spec"], want.Object["spec"]) {
		return nil
	}
	err := k.Client.Apply(ctx, client.ApplyConfigurationFromUnstructured(want), client.FieldOwner(Manager))
	if apierrors.IsConflict(err) {
		return fmt.Errorf("%w: %v", ErrTaken, err)
	}
	return err
}
```

To hand the route back, the obvious try is to apply what is there, with force:

```bash
kubectl apply -n p12-27-serve --server-side --force-conflicts --field-manager=model-release -f route.json
owners
```

<!-- gate: output -->
```text
httproute.gateway.networking.k8s.io/llm serverside-applied
owners of spec.rules: model-release and kubectl-patch
```

Both managers now own the rules, and the controller's next change would still
conflict. A forced apply moves ownership only when the value differs. Writing
`weight: 1` for blue while green stays at 0 splits traffic the same way:

```bash
jq '.spec.rules[0].backendRefs[0].weight = 1' route.json | kubectl apply -n p12-27-serve --server-side --force-conflicts --field-manager=model-release -f -
owners; weights
kubectl -n p12-27-serve scale deploy llm-green --replicas=0
```

<!-- gate: output -->
```text
httproute.gateway.networking.k8s.io/llm serverside-applied
owners of spec.rules: model-release
llm-blue 1, llm-green 0
deployment.apps/llm-green scaled
```

Check which slot serves before you use this: `route.json` from
`model-release --print-route` gives everything to blue. A hand-back does not
revive the stopped release, which is finished. Make a new one. The script also
scales the idle green Deployment to 0.

#### One release end to end

The candidate is the good file again, released as the same model, with load
running. While it shifts, the script kills the controller, and later starves
the running candidate of CPU.

<!-- gate: output -->
```text
t+  0s  Verifying weight=0 
t+  5s  Evaluating weight=0 
t+215s  Shifting weight=0 
status: against "v1", drop in thousandths: accuracy 0, probability 0, answers 0; same choice 1000
t+  0s  Shifting weight=0 
t+  2s  Shifting weight=10 
status: against "v1", drop in thousandths: accuracy 0, probability 0, answers 0; same choice 1000
(deliberate) t+217s from the apply: delete the controller's Pod
```

```bash
kubectl -n p12-27-system logs deploy/model-release | grep '"release":"v7"' > v7-first.log; tail -n 1 v7-first.log | jq -r '"last line: \(.msg) \(.phase // "") \(.result // "")"'
kubectl -n p12-27-system delete pod -l app=model-release
```

<!-- gate: output -->
```text
last line: phase Shifting 
pod "model-release-57d7b89cc8-25wzw" deleted from p12-27-system namespace
# ...
t+  0s  Shifting weight=10 
t+ 99s  Shifting weight=50 
status: at 10 percent: 20 requests, 0 errors, 0 slower than 2500 ms
(deliberate) t+317s: someone resizes the running candidate, llm-green, down to 0.15 of a CPU
```

A new controller Pod carried on at 10 percent from the status: the counters at
the start of the step are stored there, so nothing was counted again. Then, at
50 percent, someone resizes the running Pod in place
([in-place resize][resize]):

```bash
kubectl -n p12-27-serve patch $(kubectl -n p12-27-serve get pod -l app=llm-$(get v7 .status.slot) -o name) --subresource resize -p '{"spec":{"containers":[{"name":"llama","resources":{"requests":{"cpu":"150m"},"limits":{"cpu":"150m"}}}]}}'
```

<!-- gate: output -->
```text
pod/llm-green-6bd97cdf64-kt6rz patched
# ...
t+  0s  Shifting weight=50 
t+ 65s  RolledBack weight=0 TooManyErrors
status: at 50 percent: 20 requests, 1 errors, 16 slower than 2500 ms
t+382s: rolled back
```

```bash
{ cat v7-first.log; kubectl -n p12-27-system logs deploy/model-release | grep '"release":"v7"'; } | jq -r 'select(.msg=="phase" or (.msg|startswith("step"))) | "\(.time[11:19]) \(.msg) \(.phase // "") \(.why // .reason // "") \(.result // "")"'
kubectl -n p12-27-serve get mr v7 -o json | jq -c '{seen: .status.seen, weight: (.status.weight // 0)}'
load_summary
weights
```

<!-- gate: output -->
```text
19:38:02 phase Verifying  
19:38:06 phase Evaluating  
19:41:35 phase Shifting  
19:43:18 step passed   at 10 percent: 20 requests, 0 errors, 0 slower than 2500 ms
19:44:22 step failed  TooManyErrors at 50 percent: 20 requests, 1 errors, 16 slower than 2500 ms
19:44:22 phase RolledBack TooManyErrors 
{"seen":{"errors":1,"slow":16,"total":20},"weight":0}
blue     434 requests, 0 not 200, 0 slower than 2.5 s, mean 0.31 s
green     41 requests, 2 not 200, 17 slower than 2.5 s, mean 2.86 s
status 503: 2
llm-blue 100, llm-green 0
```

The controller does not know about the resize. It saw what clients would see:
at 50 percent, 1 error in 20 requests and 16 slower than 2.5 s. Errors are
judged before latency, so the reason is `TooManyErrors`, although the step was
also too slow. It set the weight to 0 and blue kept the traffic. Blue answered
434 requests with none slow; green answered 41, of which 2 were 503. At least
one of those came before the decision, because the controller counted it. The
controller also stops the candidate's Pod right after it writes the weight 0,
without waiting for the gateway to apply it, which could explain an error after
the decision. That was not tested.

#### Postmortem

One page, in the shape of [15.10][c1510], from the numbers above (times are
from the controller's log).

**Summary.** Release `v7` was rolled back at 50 percent because the starved
candidate became slow and returned an error. The serving release was unaffected.

**Impact.** 41 requests went to the candidate in the whole release. 17 took
longer than 2.5 s and 2 returned 503. The 434 requests to the serving copy had
no error and none slow.

**Timeline.**

| Time | Event |
|---|---|
| 19:38:02 | Release applied, `Verifying` |
| 19:38:06 | `Evaluating` |
| 19:41:35 | `Shifting` |
| t+217s | Controller Pod deleted (deliberate); the new one carried on |
| 19:43:18 | 10 percent passed: 20 requests, 0 errors, 0 slow |
| t+317s | Candidate resized to 0.15 CPU (deliberate) |
| 19:44:22 | 50 percent failed `TooManyErrors`; rolled back |

`t+` times count from the apply.

**Cause.** The candidate's CPU was cut while it served.

**What went well.** The restart of the controller lost nothing. The step check
caught the starved copy within the same step, and no person was needed.

**What went badly.** Two requests to the candidate returned 503; the load log
has no times. A resize of a serving Pod was possible at all.

**Actions.**

1. After writing weight 0, wait until the gateway has applied it before
   stopping the candidate. Whether the gap caused an error here was not tested.
2. Restrict who may patch `pods/resize` in the serving namespace.

#### What is left, and cleanup

```bash
kubectl -n p12-27-serve get mr
kubectl -n p12-27-eval get job -o custom-columns=JOB:.metadata.name,SUCCEEDED:.status.succeeded,FAILED:.status.failed
```

<!-- gate: output -->
```text
NAME          PHASE         REASON           WEIGHT   AGE
v1            Released      FirstRelease              29m
v2-slow       RolledBack    TooSlow                   25m
v3-swapped    Rejected      DigestMismatch            19m
v4-bitflip    Rejected      WorseAccuracy             19m
v5-8bit       NeedsPerson   TooFewRequests            16m
v6-zerorows   NeedsPerson   RouteTaken       10       10m
v7            RolledBack    TooManyErrors             6m40s
JOB                             SUCCEEDED   FAILED
v1-evaluate-755b1980            4           1
v1-verify-755b1980              1           <none>
v2-slow-evaluate-43f6855c       4           <none>
v2-slow-verify-43f6855c         1           <none>
v3-swapped-verify-27142612      <none>      1
v4-bitflip-evaluate-240003f7    4           <none>
v4-bitflip-verify-240003f7      1           <none>
v5-8bit-evaluate-d5e0c2a8       4           <none>
v5-8bit-verify-d5e0c2a8         1           <none>
v6-zerorows-evaluate-58eff932   4           <none>
v6-zerorows-verify-58eff932     1           <none>
v7-evaluate-e5f28909            4           <none>
v7-verify-e5f28909              1           <none>
```

Seven releases, and no release has two evaluation Jobs. `v3-swapped` never got
one: its verify Job failed, as it should. The only failed Pod among the
evaluations is the shard of `v1` that the script deleted. The controller's
metrics, which the alerts read:

```bash
curl -fsS http://127.0.0.1:18090/metrics | grep -E '^modelrelease_info'
```

<!-- gate: output -->
```text
modelrelease_info{phase="NeedsPerson",reason="RouteTaken",release="v6-zerorows"} 1
modelrelease_info{phase="NeedsPerson",reason="TooFewRequests",release="v5-8bit"} 1
modelrelease_info{phase="Rejected",reason="DigestMismatch",release="v3-swapped"} 1
modelrelease_info{phase="Rejected",reason="WorseAccuracy",release="v4-bitflip"} 1
modelrelease_info{phase="Released",reason="FirstRelease",release="v1"} 1
modelrelease_info{phase="RolledBack",reason="TooManyErrors",release="v7"} 1
modelrelease_info{phase="RolledBack",reason="TooSlow",release="v2-slow"} 1
```

The script's exit removes the namespaces, the volumes, the CRDs (its own and
the chart's), the GatewayClass, the image it built and its work directory. The
pulled images stay on your Docker host, about 5 GB of them llama.cpp. Delete
the cluster with `kind delete cluster --name bookstore`, and the llama.cpp
images with:

```bash
docker image rm \
  ghcr.io/ggml-org/llama.cpp@sha256:e3f7294ef852457f7eaebcd34bf021e26a5d3433d5f8f01183787debd3e109ca \
  ghcr.io/ggml-org/llama.cpp@sha256:e3db2e54fd94373e50a1a2b225a6b910a34006e5f670b37ab509bc90944ce1a7
```

## Cited, not run

- **Alerts against a live Prometheus.** They were tested with `promtool` only
  ([unit testing rules][promtest]).
- **Separating who creates a ModelRelease from who approves it.** Not built. A
  [ValidatingAdmissionPolicy][vap], or a second resource with its own RBAC,
  could do it.
- **InferencePool and the Gateway API Inference Extension.** Not used; see
  [12.15][c1215] and the [project][giex].
- **The 12.26 gateway in front of the route.** Not run.
- **A GPU, the 360M model, more kinds of question, more than one proxy
  replica, more than one node.** None was run.
- **A candidate that loses its ready Pod while shifting** (`NotReady`). Unit
  tests only.
- **The darwin-arm64 tool pins in the script.** The recording is linux-amd64.
- **Deleting a release and creating it again under the same name**, on a
  cluster. Unit tests only.
- **A verify Pod that is evicted or killed** and tried again. The policy is
  accepted by a real API server (step 4) and the two endings are unit tested.

## How it works under the hood

**Names make writes repeatable.** The verify and evaluate Jobs are named
`<release>-<kind>-<first 8 of the object's UID>`. Creating one that exists is
not an error. Results go into `<release>-results-<first 8 of the UID>`, created
once and immutable. If a
succeeded Pod vanished before its results were read, the controller deletes the
Job and runs it again, and does not judge part of a set.

**Decide, then act.** A rollback is first saved as `status.rollback`, and only
then are the weight and the Deployment changed. The pass of the last step is
saved as `status.promote`, and only then is the old copy stopped. A controller
killed in between finds the decision and finishes it. Without the second one it
would judge the step again, and could roll back to a copy it had already
stopped.

**A wrong digest is told apart.** The scorer exits with code 3 for a file with
another digest, and a [Pod failure policy][podfail] fails the verify Job at
once: `DigestMismatch`. Any other failed verify Pod, evicted or killed for
memory, is tried twice more, and then the reason is `VerifyFailed`.

**Counters are differences.** Envoy's totals only grow. The controller stores
the totals at the start of a step and judges `now - start`. If the total went
down, the proxy restarted, and the step begins again. Errors are 5xx
responses. Slow is the number of timed requests minus those in the histogram
bucket at the limit, so a request that failed before reaching a backend is not
counted as slow.

**Readiness is checked too.** A copy with no ready Pod may get no requests
counted at all, and nothing counted looks quiet.

**One at a time.** A release waits in `Pending` with reason `RouteBusy` while
another for the same route works, and the oldest goes first. With one worker,
two releases cannot find the route free at once. `Recreate` covers rollouts
only. When the controller's Pod is deleted, as in step 17, its replacement can
start while the old one is still ending ([Deployments][recreate]). Leader
election would close that gap, and this lab does not have it.

**A first release has a deadline too.** A first copy that is not ready within
`deadlineSeconds` is stopped and `Rejected` with `NeverReady`, so it does not
hold the route for ever.

**Which release serves** is not stored anywhere else: it is the `Released`
object with the latest `releasedAt`. Before it compares with that release, and
before it starts a candidate, the controller checks that its slot is ready and
that the Pod template there names it. If not, the release stops at `NeedsPerson`
with `UnknownServer`. If the compared release is deleted during a shift, the
reason is `BaselineGone`. In both cases no weight is written.

## Production notes

- **Old results pile up.** The results ConfigMap has no owner and is never
  deleted. A reused name cannot pick it up, but you have to remove it.
- **One question set per route.** This controller compares only results from
  one set. A release with another set is `Rejected` with `OtherQuestionSet`, so
  changing the set needs a step it does not have: scoring the serving file on
  the new set.
- **Alerts read finished objects.** The first two alerts report releases that
  ended in the last day. The third counts from the start of a phase, so raise
  its 30 minutes above the time your slowest healthy release spends shifting.
- **Keep the set private and rotate it.** ARC and SQuAD are public, so a model
  may have seen them in training, which makes its score say less. In this lab
  the set also lies beside the model files, so the engine under test and the
  serving Pods can read it. Mount a private set into the scorer only, and keep
  some questions that are used in no tuning run.
- **Use a larger set and more kinds of question.** 300 multiple choice plus 300
  short answers on science and reading say nothing about code, tools, long
  answers or your domain.
- **Keep a reference per kind of runner** for quantised copies.
- **A released candidate is final.** The old Deployment is stopped at once, so
  going back means a new release of the old file, which is evaluated again.
- **Keep the baseline.** If the serving release's object is deleted, the next
  release stops at `NeedsPerson` with `UnknownServer`, whether or not older
  `Released` objects remain. If it is deleted while a candidate is shifting, the
  candidate stops at `NeedsPerson` with `BaselineGone` and the weights stay where
  they are, even after a rollback was decided, so set them yourself.
- **Let Prometheus in.** `default-deny` blocks ingress to the controller's port
  8080. Add an ingress rule from your Prometheus namespace to that port, or the
  alerts see no series. The lab reads the metrics through a port-forward.
- **The engine is trusted to report honestly.** Pin the allowed images by
  admission policy.
- **GPUs.** Nothing here ran on one. Two copies need two GPUs or slices, and
  [12.16](16-sharing-a-gpu-fleet.md) covers sharing.

## Quick Reference

```bash
kubectl -n p12-27-serve get mr
kubectl -n p12-27-serve get mr v2-slow -o json | jq -c .status.scores
kubectl -n p12-27-serve get mr v2-slow -o jsonpath='{.status.message}'
# who owns the route's rules
kubectl -n p12-27-serve get httproute llm -o json --show-managed-fields \
  | jq -r '[.metadata.managedFields[] | select(.subresource == null and .fieldsV1."f:spec"."f:rules") | .manager] | join(" and ")'
# compare two recorded result files by hand
scorer compare release.json candidate.json
scorer compare -same-model release.json candidate.json
scorer spread release.json 50,100,300
```

To give a route back to the controller, apply its printed route under
`--field-manager=model-release` with `--force-conflicts`, with one weight that
differs from the live value and the same traffic split, after checking which
slot serves ([step 16](#step-16-a-miss-and-a-person-at-the-route)).

## Test your understanding

**1. A candidate scores 0.52 and the release it replaces scored 0.55 last
month. Do you block it?**

<details markdown="1"><summary>Answer</summary>

Not from those two numbers. A score moves with the questions picked. Run both on
the same set and compare them question by question against the margins.

</details>

**2. Why does the evaluation Pod have no ServiceAccount token and no network?**

<details markdown="1"><summary>Answer</summary>

It parses a file nobody has vouched for, with a C++ parser that has had
memory-safety faults. If the file takes over the process, it finds no
credential and no route out. Results leave through the termination message,
which needs neither.

</details>

**3. What do you give someone when you grant `create` on `modelreleases`?**

<details markdown="1"><summary>Answer</summary>

The right to move all traffic of a route, to choose the engine image that
serves it and computes its own evaluation, and to set the margins and traffic
limits within the CRD's bounds. Treat it as the right to deploy, limit images
by admission and keep the bounds tight.

</details>

**4. A person sets the candidate's weight to 0 during a release. Why does the
controller not put it back?**

<details markdown="1"><summary>Answer</summary>

It applies without force, so the API server reports a conflict with the person's
field manager. The controller reads that as "somebody else decides now" and
stops at `NeedsPerson`.

</details>

**5. The gate passed a damaged copy. What would you change first?**

<details markdown="1"><summary>Answer</summary>

Add questions of the kind your users ask, then look at how far the candidate is
from the margins. Tighter margins alone also block honest quantised copies, and
no score of this size sees one flipped sign bit.

</details>

## Further reading

- [llama.cpp server README][srvreadme]
- [Server-side apply][ssa]
- [HTTP traffic splitting][split] in Gateway API
- [Indexed Jobs][indexed] and [sidecar containers][sidecar]

## Rebuild it

The CRD has `spec.paused`, the one field that may change, and the controller
ignores it. Make it work. Requirements:

- a paused release holds its weights where they are, across restarts;
- nothing that happens during a pause is held against the next step, and a
  pause longer than the deadline is not silence;
- a release paused before its first step takes no traffic, the first release of
  a route too, and its deadline starts again when it is resumed;
- a rollback that was already decided still finishes.

The checks are [`rebuild/check.sh`][check], run from the repository root:

```bash
bash full-guide/examples/model-release/rebuild/check.sh
```

In the recorded run, four of the pause tests failed with the code as shipped:

```bash
(cd src && bash rebuild/check.sh . 2>&1 | grep -vE '^=== ' | cut -c1-150 | tidy; echo "exit=${PIPESTATUS[0]}")
```

<!-- gate: output -->
```text
--- FAIL: TestPauseHoldsTheWeights (Ns)
    zz_pause_test.go:31: paused, yet: v1=Released/FirstRelease v2=Released weights blue=0 green=100
--- FAIL: TestPauseIsNotJudged (Ns)
    zz_pause_test.go:51: judged on what happened during the pause: v1=Released/FirstRelease v2=RolledBack/TooManyErrors weights blue=100 green=0 at 10
--- FAIL: TestPauseBeforeTheFirstStep (Ns)
    zz_pause_test.go:66: a paused release took traffic: v1=Released/FirstRelease v2=Released weights blue=0 green=100
--- FAIL: TestPauseHoldsTheFirstRelease (Ns)
    zz_pause_test.go:83: a paused first release took traffic: v1=Released/FirstRelease weights blue=100 green=0
FAIL
FAIL    bookstore.example/model-release/internal/release    0.024s
FAIL
exit=1
```

An answer is sealed as base64 under `rebuild/answer/`, so that you do not read
it by accident. Decode it with `base64 -d` and apply it with `patch -p1` from
the module directory. The script did this on a copy:

```bash
(cd rebuilt && patch -p1 < ../pause.patch && bash rebuild/check.sh . 2>&1 | tidy)
```

<!-- gate: output -->
```text
patching file internal/release/controller.go
ok      bookstore.example/model-release/internal/release
ok      bookstore.example/model-release/internal/gate
ok      bookstore.example/model-release/internal/release
rebuild: PASS
```

[c0007]: ../00-foundations/07-local-cluster-setup.md
[c0501]: ../05-security/01-authn-authz-rbac.md
[c1114]: ../11-advanced-production-patterns/14-controller-engineering-and-testing.md
[c1117]: ../11-advanced-production-patterns/17-controllers-for-external-systems.md
[c1119]: ../11-advanced-production-patterns/19-a-node-repair-controller.md
[c1207]: 07-ml-pipelines-and-workflows.md
[c1209]: 09-securing-llm-serving-and-model-supply-chain.md
[c1213]: 13-operating-an-inference-engine.md
[c1215]: 15-inference-routing-and-multi-host-serving.md
[c1218]: 18-releasing-and-metering-an-llm-service.md
[c1226]: 26-an-llm-gateway-in-go.md
[c1308]: ../13-grand-capstone-bookstore-platform/08-real-ml-loop-training-registry-serving-drift.md
[c1510]: ../15-day-to-day-production-ops/10-incident-response-and-on-call.md
[src]: ../examples/model-release/
[ftypes]: ../examples/model-release/api/v1alpha1/types.go
[fctl]: ../examples/model-release/internal/release/controller.go
[fjudge]: ../examples/model-release/internal/release/judge.go
[fjob]: ../examples/model-release/internal/release/jobname.go
[fcmp]: ../examples/model-release/internal/gate/compare.go
[feng]: ../examples/model-release/internal/gate/engine.go
[alerts]: ../examples/model-release/deploy/alerts.rules.yml
[check]: ../examples/model-release/rebuild/check.sh
[script]: ../examples/security-lab/labs/12-27.sh
[transcript]: ../examples/security-lab/evidence/12-27.txt
[run]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/51647906725
[reh956]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/51603342571
[reh504]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/51608056979
[proberun]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/51556924342
[probe2]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/51556960019
[smol]: https://huggingface.co/HuggingFaceTB/SmolLM2-135M-Instruct
[arc]: https://huggingface.co/datasets/allenai/ai2_arc
[squad]: https://huggingface.co/datasets/rajpurkar/squad
[srvreadme]: https://github.com/ggml-org/llama.cpp/blob/v1.2.0/tools/server/README.md
[cve1]: https://github.com/ggml-org/llama.cpp/security/advisories/GHSA-vgg9-87g3-85w8
[cve2]: https://github.com/ggml-org/llama.cpp/security/advisories/GHSA-8wwf-w4qm-gpqr
[cve3]: https://github.com/ggml-org/llama.cpp/security/advisories/GHSA-96jg-mvhq-q7q7
[cel]: https://kubernetes.io/docs/tasks/extend-kubernetes/custom-resources/custom-resource-definitions/#validation-rules
[ssa]: https://kubernetes.io/docs/reference/using-api/server-side-apply/
[promtest]: https://prometheus.io/docs/prometheus/latest/configuration/unit_testing_rules/
[pss]: https://kubernetes.io/docs/concepts/security/pod-security-standards/
[egmetrics]: https://gateway.envoyproxy.io/docs/tasks/observability/proxy-metric/
[egxds]: https://github.com/envoyproxy/gateway/blob/v1.10.1/internal/ir/xds.go
[egproxy]: https://github.com/envoyproxy/gateway/blob/v1.10.1/internal/infrastructure/kubernetes/proxy/resource.go
[httproute]: https://github.com/kubernetes-sigs/gateway-api/blob/v1.7.0/apis/v1/httproute_types.go
[indexed]: https://kubernetes.io/docs/concepts/workloads/controllers/job/#completion-mode
[sidecar]: https://kubernetes.io/docs/concepts/workloads/pods/sidecar-containers/
[termmsg]: https://kubernetes.io/docs/tasks/debug/debug-application/determine-reason-pod-failure/
[cm]: https://kubernetes.io/docs/concepts/configuration/configmap/
[podfail]: https://kubernetes.io/docs/concepts/workloads/controllers/job/#pod-failure-policy
[recreate]: https://kubernetes.io/docs/concepts/workloads/controllers/deployment/#recreate-deployment
[resize]: https://github.com/kubernetes/website/blob/main/content/en/docs/reference/command-line-tools-reference/feature-gates/InPlacePodVerticalScaling.md
[vap]: https://kubernetes.io/docs/reference/access-authn-authz/validating-admission-policy/
[giex]: https://gateway-api-inference-extension.sigs.k8s.io/
[split]: https://gateway-api.sigs.k8s.io/guides/traffic-splitting/
