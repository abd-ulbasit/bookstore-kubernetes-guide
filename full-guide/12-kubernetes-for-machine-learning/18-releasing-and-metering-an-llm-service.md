# Releasing and metering an LLM service: gated rollouts, adapters and token budgets

> A new model version reaches users in steps, and each step is decided by the
> engine's own numbers. Every request is metered in tokens, against a tenant
> the client cannot choose. Both loops run at the gateway, and the lab runs
> them against a simulator that is configured to fail in known ways.

**Estimated time:** ~45 min read · ~25 min hands-on (the lab is scripted; the
recorded run took about 18 minutes)

**Prerequisites:** [Part 12 ch.13](13-operating-an-inference-engine.md): the
engine's metrics and the one name that changed ·
[Part 12 ch.15](15-inference-routing-and-multi-host-serving.md): the picker,
the InferencePool and the HTTPRoute that sends to it ·
[Part 12 ch.09](09-securing-llm-serving-and-model-supply-chain.md): the gateway
in front of a model, and digests ·
[Part 02 ch.08](../02-networking/08-grpc-streaming-and-gateway-resilience.md):
streams, and what a gateway does when a backend goes away ·
[Part 07 ch.05](../07-delivery/05-progressive-delivery.md): progressive
delivery and rollback

**You'll know after this:**

- say why a Pod that is Ready is not a release gate, and name the signals that
  catch a slower or worse model
- run a weighted split between two InferencePools with a gate that reads the
  engine's own metrics and rolls back by setting a weight to 0
- say what a mirrored request tests and what it cannot
- load an adapter only when its SHA-256 matches a pinned list, and say what
  that check is not
- explain why a request count does not meter an LLM, and write a
  tokens-per-minute rule keyed to a tenant taken from a checked token
- say what a client that leaves and a Pod that is deleted do to a long stream,
  and when a streamed response is charged

<!-- tags: llm, inference, rollout, canary, lora, token-rate-limit,
envoy-ai-gateway, agent-router, multi-tenant, security -->

## Why this exists

A CPU simulator, [llm-d-inference-sim][sim] v1.1.0, plays every model version
and every provider in this chapter. "Slower" is a configured first-token time,
and "worse" is a canned or random answer. Nothing here measures model quality
or the behaviour of a real engine. Every latency and every answer printed
below shows that the method works. None of them is a claim about a real model.

A model version that is Ready is not a release. A Pod that passes its
readiness probe is serving, and that says nothing about whether its answers
are as good, or as fast, as the last version's. Counting requests has the
same weakness on the metering side. One request costs 10 tokens or 10,000, so
a limit on requests cannot protect a budget.

[12.09](09-securing-llm-serving-and-model-supply-chain.md) puts a gateway in
front of a model with a key per tenant, a request rate limit and a body cap,
and notes that production puts an AI gateway in front. It cites spend budgets
and builds neither. This chapter builds the two loops that follow: a release
gate fed by the engine's metrics, and a token budget that a gateway enforces
on every request.

The serving side of the same stack continues in
[12.17](17-serving-a-model-on-several-gpus.md) (a model on several GPUs),
[12.19](19-planning-an-llm-serving-fleet.md) (planning a fleet) and
[12.20](20-bringing-a-gpu-node-into-service.md) (bringing a GPU node into
service).

## Mental model

Two loops run side by side. Each one needs an identity that the client cannot
choose.

**The release loop.** A new version gets a small share of traffic, 10 percent
to start. The gate reads the engine's metrics for that version: time to first
token (TTFT) at the 95th percentile, the share of 5xx answers, and whether
each series the gate needs is present. A passing gate widens the share, first
to 50 percent and then to 100. A failing gate sets the new version's weight
back to 0, and the old version keeps all the traffic. A Pod being Ready
decides nothing.

A golden-prompt check runs beside the gate. It compares the answers of a fixed
set of prompts with recorded ones. A simulator passes it because it was built
to. A real model passes it only if the team chose prompts and expected outputs
that matter to its users. The method is the same either way, and only that
choice gives it meaning.

[12.06](06-model-serving-and-inference.md) shows the same idea as a KServe
canary, and it stays illustrative there. The canary in this chapter is a
weighted route between two InferencePools.

A gate is only as good as the series it reads. When an engine renames a
metric, a query on the old name returns no data and no error, and a gate that
treats "no data" as a pass promotes a version it has not measured. The gate
here refuses to pass when a series it reads is missing from the new version.
The rename that does this is the one in
[12.13](13-operating-an-inference-engine.md#names-that-changed):
`gpu_cache_usage_perc` became `kv_cache_usage_perc`.

A mirror copies traffic to a new version and drops the answers. It loads the
new version with real requests and the client never sees it. It does not give
the gate what it needs. In the lab the picker of the mirrored pool logged no
scoring lines for the copies. Read a mirror as a load test of the pool, and
check separately whether copies go through the picker.

**The metering loop.** Before a request is forwarded, the gateway reads the
tokens the tenant has already been charged in the current window. If the
tenant is over its limit, the gateway answers 429 and the engine never sees
the request. Otherwise the request runs, and after the response the gateway
charges the prompt and completion tokens from the usage the engine reports.

The check sees only usage that is already charged, so the request that crosses
the limit is admitted and the requests after it are refused. In the lab a
tenant's first large request was served and its next three got 429 (step 17).
A gateway cannot know the size of a response before the engine produces it.

**The identity.** Both loops act on a tenant. If the client names its own
tenant in a header, it can name another tenant's, and the budget then charges
the wrong account. So the tenant comes from a claim in a token that the
gateway checks, and the gateway writes that claim into the header over
whatever the client sent.

The lab shows both halves. A request with a tenant header and no token is
refused. A valid token for one tenant, sent with a header that names another,
is charged to the token's tenant, and the other tenant's budget is unchanged
(step 19).

## Threats and controls

The rows below are the ways a release or a meter quietly stops being true.
Each names the lab step that shows it. The last column links to the chapter
that goes deeper.

| Threat | Control | Step | Deeper |
|---|---|---|---|
| A slower or worse model is Ready | Gate on TTFT p95 and 5xx | 6, 7, 9 | [07.05][d705] |
| An engine renames a metric | Refuse when a series is missing | 10 | [12.13][c13] |
| An adapter file is swapped | Pin by SHA-256 where the engine reads the file, refuse a mismatch (the lab checked a different copy) | 11 | [12.09][c09] |
| A client header drains a tenant | Take the tenant from a token claim | 19 | [12.09][c09] |
| One tenant exhausts everyone | Meter tokens per tenant | 17 | [13.07][d1307] |
| A large `max_tokens` spends it | Set a per-tenant `max_tokens`, and `max_completion_tokens` too (not run) | 18 | [12.09][c09] |
| The rate limit service or Redis is down or slow | Decide `failClosed`, alert on both (not run) | 15 | [Envoy Gateway][eg-types] |
| A provider or pool outage | Priority fallback to a second pool | 20 | [AI Gateway][fallback] |
| A stream is charged at its end | Size the limit for the largest stream | 21 | [02.08][d208] |
| A Pod is killed mid-generation | Grace period over the longest stream | 12 | [02.08][d208] |

Four rows need a note.

The budget in the lab is the gateway's rate limit, reading token usage. The
quota policy, which scopes a budget to a backend and a model, needs a
dedicated rate limit service that the Helm chart does not deploy, and by
default its checks fail open when that service is absent. The lab does not use
it, and the chapter lists it under "Cited, not run". The control the lab does
use, Envoy Gateway's global rate limit, also fails open by default. Its
`rateLimit.failClosed` is false unless it is set, and the proxy waits 20 ms for
the rate limit service ([`envoygateway_types.go` at v1.10.1][eg-types]). The
lab's Redis runs with `--save ""` and `--appendonly no`, so a Redis restart
resets every tenant's budget. The lab never stopped Redis or the rate limit
Pod, so none of this was run.

The `max_tokens` row has a gap. The lab capped only `max_tokens`, and the
chat schema also carries `max_completion_tokens`, which the engine reads first.
Step 18 says what that means and that it was not run.

The stream row is a limit of the metering loop. The budget learns the size of
a stream only when the stream ends, and an admitted stream is not cut when it
pushes the count over the limit. Set the limit with the largest expected
stream in mind.

The Pod row belongs to the release loop too. A Pod removed while it serves a
stream drops the stream unless its grace period is long enough: the kubelet
sends TERM, then SIGKILL when the grace period ends, and the default
`terminationGracePeriodSeconds` is 30 seconds ([Pod termination][r14]).

The table is not a threat model for an LLM service. Prompt injection, model
extraction and the content of answers belong to other chapters. Three lab
choices also have a gap that is stated, not hidden: the adapter list has no
signer, the adapter digest is checked on a different copy of the file than the
one the server would load (step 11), and the gateway namespaces have no
NetworkPolicy (Part B says which traffic paths the lab left without allow
rules).

## Diagrams

The release loop. A gate result either widens the share or rolls it back.

```mermaid
flowchart LR
  W[Weight the new version, 10 percent] --> M[Measure TTFT p95, 5xx, series]
  M --> D{Every check passes?}
  D -- yes --> X[Widen: 50, then 100 percent]
  D -- no --> R[Roll back: new weight 0]
  X --> W
```

The metering path. The tenant comes from a checked token. The charge comes
after the response, and for a stream, after the stream ends.

```mermaid
flowchart LR
  C[Client sends a token] --> G[Gateway checks the token]
  G --> T[Copy the tenant claim into a header]
  T --> A{Tokens charged so far under the limit?}
  A -- no --> Q[Answer 429, no call to the engine]
  A -- yes --> F[Forward to the pool]
  F --> U[Engine returns usage]
  U --> B[Charge prompt and completion tokens]
```

## Hands-on: releasing and metering a simulated LLM service

**Run it with its script.** The blocks below show what
[labs/12-18.sh](../examples/security-lab/labs/12-18.sh) runs, so do not paste
them as they stand. From the root of the repository:
`bash full-guide/examples/security-lab/labs/12-18.sh`.

The lab releases a model in steps. It puts two versions of a simulated model
behind one gateway route, sends 10 percent of the traffic to the new version
and lets a gate decide whether that version moves on. The new version is slow
on purpose, so the gate fails it and the release rolls back. Part B, on a
second cluster, meters tokens per tenant.

The model is [llm-d-inference-sim][sim]. The lab sets its latency and its
failures, so the numbers show how the gate behaves and say nothing about the
speed or quality of a real model.

**Where the manifests are.** The manifests the script applies are long.
[`labs/12-18.sh`][script] holds them, and the steps below show commands and
captured output, not the manifests, as the load lab in
[06.06](../06-production-readiness/06-capacity-and-cost.md) does. The Quick
Reference shows the ones you would edit: the weighted and mirrored route, the
token-limit policy and a model Deployment. Every Pod built from the script's
own manifests (the model servers, the simulators and Redis) carries the
baseline from [01.01](../01-core-workloads/01-pods.md): a non-root user, a
`RuntimeDefault` seccomp profile, no privilege escalation, a read-only root
filesystem, all capabilities dropped, no service account token, and a memory
limit. Pods that charts and controllers create run under the chart's own
security context, in a namespace labelled `restricted`, so admission refused
anything weaker than the restricted profile. The picker keeps a service
account token because it calls the API.

### Lab header

- **Tier A, run on the lab host.** Run it only against a machine you own. The
  transcript header reads "Local recording": the harness is the local one on
  the lab host, a 4-core laptop with about 7 GiB of memory. This is the
  seventh and last run of the lab, and every output below comes from it. The
  transcript header names the lab host's commit, `d49093f6`, which a later
  rebase rewrote. The script file is byte for byte the same.
  The header also says "No cluster was created for this run". That line is
  the harness's own cluster setting for the run, and it is not about the
  script: the script makes both kind clusters itself, as the next item says.
- **Tools.** kind, kubectl, Helm, Docker with a local engine, curl, jq, tar,
  openssl and xxd. The script refuses to start if Docker is remote or if curl,
  jq, tar, openssl or xxd is missing.
- **Two clusters, one after the other.** Cluster A, `p12-18-release`, has one
  node and carries Part A. Cluster B, `p12-18-meter`, has one node and carries
  Part B. The script deletes A before it creates B, so the two never run at the
  same time.
- **Versions.** kind v0.33.0 with the node image `kindest/node:v1.37.0`,
  pinned by digest (`sha256:a1ed56cf...`); kubectl v1.37.2; Helm v3.22.1;
  Gateway API v1.7.0; Gateway API Inference Extension (GIE) v1.6.2;
  llm-d-router v1.1.0; Istio 1.32.1; llm-d-inference-sim v1.1.0
  (`sha256:d7d53cae...`) and v1.0.2 (`sha256:4b148788...`); Envoy Gateway
  v1.10.1; Envoy AI Gateway v1.3.0; Redis 8.2.4-alpine. The pins for kind,
  kubectl, Helm, Istio, GIE and llm-d-router are the ones [12.15][c15]
  uses. The rest come from the [Gateway API v1.7.0 release][gwapi], the
  [simulator releases][sim], the [Envoy Gateway v1.10.1 release][eg], the
  [Envoy AI Gateway v1.3.0 release][eai] and the [Redis tag the AI Gateway
  example uses][redis].
- **A new name.** Envoy AI Gateway is now called Agent Router
  ([v1.2.0 release notes](https://github.com/envoyproxy/ai-gateway/releases/tag/v1.2.0),
  checked 2026-12-23). The `aigateway.envoyproxy.io` API group, the CRDs, the
  Helm charts, the images and the `aigw` CLI keep their names, so this lab
  stands as written. The v1.3.0 release it uses is published as Agent Router
  v1.3.0. This chapter keeps the old name, which its manifests and recordings
  match.
- **Namespaces.** `p12-18-istio`, `p12-18-igw` and `p12-18-pool` in cluster A;
  `p12-18-meter`, `envoy-gateway-system`, `envoy-ai-gateway-system` and
  `redis-system` in cluster B. Each is labelled `restricted` before anything
  is installed in it.
- **Script and recording.** [`labs/12-18.sh`][script] runs every step. It is
  1,024 lines, over the 300 to 700 lines the lab set out to write, and this
  chapter is about 2,900 lines, over the 1,200 to 1,800 it set out to write.
  Its recorded output is [`evidence/12-18.txt`][evidence].
- **Guards.** The script refuses to start when the Docker CLI points at a
  remote engine (it checks `DOCKER_HOST` and the Docker context). The kind
  config runs etcd with `unsafe-no-fsync`, which
  trades crash safety for speed. That is for these disposable lab clusters
  only. Do not copy it to a cluster that holds anything you need.
- **Exit status.** The script runs with `set +e`, so its exit status says only
  that it reached its end. Read the `GATE` lines for results.
- **Footprint.** From `docker stats` on the node container at the end of each
  part: cluster A 1.212 GiB, cluster B 2.021 GiB. The Pods requested 928 Mi in
  A and 1,088 Mi in B. Pressure stall averages were 0.00 to 0.01. Each is one
  reading at the end of a part, not a sampled peak. The 2.021 GiB is above the
  1.5 GiB that was estimated for cluster B before the run.
- **Time.** About 18 minutes, from the times of the harness's files.

**What did not work the first time.** The lab ran seven times. Earlier runs
went wrong in four ways, and the recording below has none of them.

- The gate read a v2 Pod that was not serving yet. It got "connection
  refused" and reported a p95 of 0 ms. The script now waits for the Pods
  before it reads them.
- The p95 reader printed 0 ms when its first bucket file was empty. Its awk
  program told the two files apart with `NR == FNR`, which stays true into the
  second file when the first is empty. The committed runner recording showed
  "stable v1 TTFT p95: 0 ms" because of it. The script now tells them apart
  by `FILENAME`, and this recording reads 99 ms.
- A `BackendTrafficPolicy` on the gateway was overridden by one on the route,
  and no 429 ever came back. One policy on the route holds both the limit and
  the retry, and Part B uses that form.
- One run lost its network when the DNS lookup of `ghcr.io` failed during a
  chart pull, and one stopped at the script's kubectl context check. Neither
  is a defect of the method.

### Part A: releasing

Part A runs on cluster A. It installs the mesh and the two model versions,
then it runs the gate against a canary that is configured to be slow.

#### Install and two versions behind one route (steps 1 to 4)

Steps 1 to 3 are the install of [12.15][c15] with its pins, so they are not
repeated here: a one-node kind cluster, every download checked against a
SHA-256 before anything is applied (the Gateway API v1.7.0 CRDs, the GIE and
llm-d-router manifests, the Istio base and istiod charts), and istiod
installed with the Inference Extension switched on. The commands and their
output for this run are in [`evidence/12-18.txt`][evidence]. Only what
differs is listed below.

- The cluster is `p12-18-release`, and the namespaces are `p12-18-istio`,
  `p12-18-igw` and `p12-18-pool`, each labelled `restricted` first.
- Each version has its own picker and its own InferencePool. Version v1 runs
  llm-d-inference-sim v1.0.2 in two Pods. Version v2 runs v1.1.0, and it has
  an InferencePool and a picker but no Pods until step 6.
- The gateway is not given an address on kind. kind has no load balancer, so
  the gateway reports `Programmed=False` with the reason `AddressNotAssigned`.
  The lab reaches the gateway with a port-forward from `localhost:18080` to
  the Istio gateway Service in cluster A, which the script starts.
- The route sends traffic by weight to the two pools. Its first rule starts at
  100 percent for v1.

The commands below are the ones the script runs, with the output it printed.
They are the script's transcript, not a tutorial to paste. They rely on helper
functions, request files and two port-forwards (`localhost:18080` to the Istio
gateway in cluster A, `localhost:18081` to the Envoy proxy in cluster B) that
the script sets up. Run the script to follow along.

Now the two model versions. Version v1 is the stable version. Its Deployment
and ServiceAccount go in first. Then the NetworkPolicies default-deny ingress
and allow the gateway and the pickers through.

```bash
kubectl apply -f model-v1.yaml
```

<!-- gate: output -->

```text
serviceaccount/model-v1 created
deployment.apps/model-v1 created
```

```bash
kubectl apply -f pool-network-policy.yaml
```

<!-- gate: output -->

```text
networkpolicy.networking.k8s.io/default-deny-ingress created
networkpolicy.networking.k8s.io/allow-gateway-and-pickers-to-models created
networkpolicy.networking.k8s.io/allow-gateway-to-pickers created
networkpolicy.networking.k8s.io/default-deny-ingress created
```

```bash
kubectl rollout status deployment/model-v1 -n p12-18-pool --timeout=300s
```

<!-- gate: output -->

```text
Waiting for deployment "model-v1" rollout to finish: 0 of 2 updated replicas are available...
Waiting for deployment "model-v1" rollout to finish: 1 of 2 updated replicas are available...
deployment "model-v1" successfully rolled out
```

The picker chart is pulled by digest and checked against its pin before
anything is installed, as in [12.15][c15]. The script's `epp_install`
function installs one picker and one InferencePool per version. The v2 pool
is installed now, with no Pods behind it yet.

```bash
epp_install v1   # helm upgrade --install pool-v1 ...: one picker and one InferencePool for version v1
```

<!-- gate: output -->

```text
pool-v1 deployed llm-d-router-gateway-v1.1.0
```

```bash
epp_install v2   # the same for version v2, which has no Pods yet
```

<!-- gate: output -->

```text
pool-v2 deployed llm-d-router-gateway-v1.1.0
```

Apply the gateway and the route, then wait for the gateway's Deployment.

```bash
kubectl apply -f gateway.yaml
```

<!-- gate: output -->

```text
gateway.gateway.networking.k8s.io/gateway created
```

```bash
kubectl apply -f route.yaml
```

<!-- gate: output -->

```text
httproute.gateway.networking.k8s.io/inference created
```

```bash
kubectl wait --for=create deployment/gateway-istio -n p12-18-igw --timeout=120s
```

<!-- gate: output -->

```text
deployment.apps/gateway-istio condition met
```

```bash
kubectl rollout status deployment/gateway-istio -n p12-18-igw --timeout=240s
```

<!-- gate: output -->

```text
Waiting for deployment "gateway-istio" rollout to finish: 0 of 1 updated replicas are available...
deployment "gateway-istio" successfully rolled out
```

The gateway shows `Programmed=False`. That is expected on kind, as described
above. The pools and the route are the checks that matter here.

```bash
kubectl get gateway gateway -n p12-18-igw -o jsonpath='{range .status.conditions[*]}{.type}={.status} {.reason}{"\n"}{end}'
```

<!-- gate: output -->

```text
Accepted=True Accepted
Programmed=False AddressNotAssigned
ResolvedRefs=True ResolvedRefs
```

```bash
kubectl get inferencepool -n p12-18-pool -o jsonpath='{range .items[*]}{.metadata.name}{": "}{range .status.parents[0].conditions[*]}{.type}={.status} {end}{"\n"}{end}'
```

<!-- gate: output -->

```text
pool-v1: Accepted=True ResolvedRefs=True 
pool-v2: Accepted=True ResolvedRefs=True 
```

```bash
kubectl get httproute inference -n p12-18-pool -o jsonpath='{range .spec.rules[0].backendRefs[*]}{.kind}/{.name} weight={.weight}{"\n"}{end}'
```

<!-- gate: output -->

```text
InferencePool/pool-v1 weight=100
InferencePool/pool-v2 weight=0
```

At this point all traffic goes to v1. The weight of v2 is 0.

#### Why Argo Rollouts is not in this lab

[12.27](27-a-model-release-controller.md) does this job with a controller of
its own, on one real small model, with a quality gate before any traffic.

Argo Rollouts, with its Gateway API traffic-router plugin, is one way to run a
canary on Gateway API. [07.05][d705] covers how Rollouts and AnalysisTemplates
work. This lab does not use them. Nothing was installed and nothing was tried:
the reason below comes from reading the sources, not from a run.

The plugin is not the obstacle. At v0.18.0 its weight-setting function finds
the HTTPRoute rules that hold both the canary and the stable backendRef, then
matches each backendRef by its name with a `switch` on `Name`, and never
looks at the kind ([`httproute.go`][rollouts-plugin-src], lines 36 to 48). A
backendRef of kind InferencePool that has the same name as the Rollout's
Service would get a weight written to it.

The obstacle is how Rollouts itself works. A Rollout manages one pod
template. To move traffic it points the stable Service and the canary
Service at different ReplicaSets of that Rollout, by changing the
`rollouts-pod-template-hash` label in each Service's selector
([`rollout/service.go`][rollouts-svc] at Argo Rollouts v1.11.0). In this lab
v1 and v2 are two separate Deployments with two InferencePools, and each pool
has a fixed selector of its own. A pool's selector cannot follow a hash that
Rollouts moves between ReplicaSets, so the Rollouts model and the two-pool
model do not line up. The lab did not try a later release of either project,
and this text does not say that a workaround cannot exist.

Istio 1.32.1 does accept several weighted InferencePool backendRefs in one
rule. Its route code says that a rule "may weight traffic across several pools,
and each pool's share has to be scored by that pool's own picker", with the
[route code][istio-route] at lines 703 to 736. So the lab writes the weights
itself. The `weights` function in the script runs `kubectl patch` on the
HTTPRoute, and the `release` function calls it. The chapter says so because a
reader who expects Rollouts will otherwise look for a controller that is not
there.

The weights stay in the route, so a person or a pipeline can read them. The
gate below decides them.

#### The gate, and a canary that fails (steps 5 to 7)

The gate is the `gate` function in the script. For one version and a number
of requests, it does four things:

1. Reads the TTFT histogram of the version's Pods, the
   `vllm:time_to_first_token_seconds` buckets, before the requests.
2. Drives the requests at the current weights, then reads the buckets again.
   The p95 is taken from the difference, by linear interpolation between the
   bucket edges.
3. Counts 5xx responses from `istio_requests_total`, grouped by
   `destination_workload`, over the same window.
4. Checks that four series are present on the version's Pod:
   `vllm:time_to_first_token_seconds_bucket`, `vllm:num_requests_waiting`,
   `vllm:kv_cache_usage_perc` and `vllm:request_success_total`.

The limits are a p95 of 500 ms or less, at least 15 measured samples, and 5xx
responses at 2 percent or less. These are the lab's choice, not a standard.
[12.13][c1213] explains the SLIs these limits stand for.

The `release` function sends 10 percent of traffic to v2 and runs the gate
against it. If the gate passes, it goes on to 50 percent. If it fails, it
rolls the weights back to 100 and 0. First, the baseline. The script reads
the stable version alone, then sends a hundred requests. The helper functions
are in the script, and the command below prints their definitions. The block
shows only the first lines of that output, because the awk programs in
`buckets` and `p95` are long.

```bash
declare -f buckets p95 gate weights release | grep -v '^\s*$' | head -n 70
```

<!-- gate: output -->

```text
buckets () 
{ 
    local p;
    for p in $(mpods "$1");
    do
        scrape "$p" metrics;
# ...
```

```bash
buckets v1 > base0.txt
echo "stable v1, 100 requests: $(drive 100)"
```

<!-- gate: output -->

```text
stable v1, 100 requests: 100 x 200  mean 0.19 s, slowest 0.21 s
```

```bash
buckets v1 > base1.txt
echo "stable v1 TTFT p95: $(p95 base0.txt base1.txt | awk '{printf "%.0f ms", $1 * 1000}')"
```

<!-- gate: output -->

```text
stable v1 TTFT p95: 99 ms
```

```bash
buckets v1 | head -n 12
```

<!-- gate: output -->

```text
0.001 0
0.005 0
0.01 0
0.02 0
0.04 0
0.06 0
0.08 0
0.1 100
0.25 100
0.5 100
0.75 100
1 100
```

The stable version's p95 is 99 ms, well under the 500 ms limit. The buckets
show why: all 100 requests landed in the bucket above 0.08 s and up to 0.1 s.
The p95 is interpolated inside that bucket, which is why it reads just under
the bucket's edge.

Now the canary. Version v2 is deployed with a first-token delay of 1500 ms
and a random answer mode. It is configured slow on purpose.

```bash
kubectl apply -f model-v2.yaml
```

<!-- gate: output -->

```text
serviceaccount/model-v2 created
deployment.apps/model-v2 created
```

```bash
kubectl rollout status deployment/model-v2 -n p12-18-pool --timeout=300s
```

<!-- gate: output -->

```text
Waiting for deployment "model-v2" rollout to finish: 0 of 1 updated replicas are available...
deployment "model-v2" successfully rolled out
```

The Deployments show what each version was started with. Read the `mode` and
`first-token` columns: v2 is the random mode with 1500 ms before the first
token.

```bash
kubectl get deployment -n p12-18-pool -l app=model -o json | jq -r '.items[] | "\(.metadata.name) ready=\(.status.readyReplicas) mode=\(.spec.template.spec.containers[0].args[3]) first-token=\(.spec.template.spec.containers[0].args[9])"'
```

<!-- gate: output -->

```text
model-v1 ready=2 mode=echo first-token=100ms
model-v2 ready=1 mode=random first-token=1500ms
```

```bash
kubectl get inferencepool -n p12-18-pool -o jsonpath='{range .items[*]}{.metadata.name}{": "}{range .status.parents[0].conditions[*]}{.type}={.status} {end}{"\n"}{end}'
```

<!-- gate: output -->

```text
pool-v1: Accepted=True ResolvedRefs=True 
pool-v2: Accepted=True ResolvedRefs=True 
```

v2 is Ready. That only means its Pod passes its readiness probe. Readiness
says nothing about latency, and the gate is the check that does. Send 10
percent of the traffic to v2 and see what a client gets.

```bash
weights 90 10 >/dev/null
echo "10 percent canary, 60 requests: $(drive 60)"
```

<!-- gate: output -->

```text
10 percent canary, 60 requests: 60 x 200  mean 0.40 s, slowest 1.61 s
```

The mean is up from 0.19 s to 0.40 s, and the slowest request took 1.61 s.
Every request still got a 200, so a status-code check alone would pass it.

Now the release itself. The `release` function runs the gate at 10 percent.

```bash
before=$(vm v2 vllm:request_success_total)
release v2
```

<!-- gate: output -->

```text
weights: stable 90, v2 10
driving 300 requests at the current weights: 300 x 200  mean 0.32 s, slowest 1.60 s
v2: 29 requests measured, TTFT p95 2425 ms (limit 500), 5xx 0 of 29 (limit 2%)
GATE FAIL: v2
rolling back
httproute.gateway.networking.k8s.io/inference patched
```

The 300 requests at 10 percent gave the gate 29 samples on v2. That is above
the 15 the gate needs. The p95 of 2425 ms is over the 500 ms limit. There
were no 5xx responses, so the failure is latency alone. A check on error rate
alone would have promoted this version.

Read the 2425 ms as a sign, not as a measurement. The slowest whole request in
the same run took 1.60 s, and a first token cannot arrive later than the
whole answer, so the true p95 cannot be above about 1.6 s. The 2425 ms comes
from interpolating inside the 1 to 2.5 s bucket, which is 1.5 s wide (see
"How p95 comes from buckets" under the hood). The real p95 is near v2's
configured first token of 1,500 ms, about three times the limit. The gate
decision is the same either way.

The gate failed, so the release rolled back. The `release` function stops at
the first failing gate, so the 50 percent step never ran. Check the weights
and the request counts after the rollback.

```bash
during=$(vm v2 vllm:request_success_total)
kubectl get httproute inference -n p12-18-pool -o jsonpath='{range .spec.rules[0].backendRefs[*]}{.name} weight={.weight}{"\n"}{end}'
```

<!-- gate: output -->

```text
pool-v1 weight=100
pool-v2 weight=0
```

```bash
echo "after the rollback, 60 requests: $(drive 60)"
```

<!-- gate: output -->

```text
after the rollback, 60 requests: 60 x 200  mean 0.20 s, slowest 0.22 s
```

```bash
echo "v2 served $((during - before)) requests while the gate ran and $(( $(vm v2 vllm:request_success_total) - during )) after the rollback"
```

<!-- gate: output -->

```text
v2 served 29 requests while the gate ran and 0 after the rollback
```

The result matches what the gate saw. v2 took the 29 measured requests during
the gate, and none after the rollback. The mean latency is back to 0.20 s.

What this part shows:

- A canary that is Ready can still be too slow to ship. Readiness and release
  are separate checks.
- The gate reads latency from the server's own histogram, and it reads errors
  from the mesh's metrics.
- A failed gate puts the weights back, and the stable version serves again.

#### Mirrored traffic (step 8)

A mirror sends a copy of each request to a second backend. The client gets
its answer from the first backend only. Gateway API's request mirroring guide
says the mirror's answers are dropped: "responses from this backend MUST be
ignored by the Gateway"
([HTTP request mirroring][r1]).

The mirror is a `RequestMirror` filter on an HTTPRoute rule. It takes a
`percent` from 0 to 100, or a `fraction` (a numerator over a denominator,
which defaults to 100). Set one of the two. With neither, the whole load is
mirrored. Both fields are in the v1.7.0 CRD that the lab installs
([v1.7.0 release][r2]).

Istio 1.32.1 accepts a mirror whose target is an InferencePool. Its converter
builds the mirror's destination with the same function it uses for route
backends, so the pool resolves. The code is at lines 1341 to 1362 of
[conversion.go at tag 1.32.1][r3].

The script's `mirror-route.yaml` keeps pool-v1 as the only backend and adds a
`requestMirror` to pool-v2 with no `percent`, so every request is copied. The
Quick Reference shows the route. Apply it, then check that the controller
accepted it:

```bash
kubectl apply -f mirror-route.yaml
kubectl get httproute inference -n p12-18-pool -o jsonpath='{range .status.parents[0].conditions[*]}{.type}={.status} {.reason}{"\n"}{end}'
```

<!-- gate: output -->

```text
httproute.gateway.networking.k8s.io/inference configured
```

<!-- gate: output -->

```text
Accepted=True Accepted
ResolvedRefs=True ResolvedRefs
```

Next, send 40 requests through the gateway and count what each backend saw.
The script reads the request counter on v2 before and after, and counts the
"Calculated score" lines in the log of pool-v2's picker before and after. At
this point v2 is still the slow, random version from step 6. The helper
functions `buckets`, `vm`, `drive`, `wait_for` and `p95` are in the script.

```bash
buckets v2 > m0.txt; before=$(vm v2 vllm:request_success_total)
scored() { kubectl logs deployment/pool-v2-epp -n p12-18-pool | grep -c 'Calculated score'; }
scored0=$(scored)
echo "client view, 40 requests: $(drive 40)"
wait_for 120 idle v2
echo "v2 received $(( $(vm v2 vllm:request_success_total) - before )) mirrored requests"
buckets v2 > m1.txt
echo "TTFT p95 measured on v2 from the mirrored traffic: $(p95 m0.txt m1.txt | awk '{printf "%.0f ms", $1 * 1000}')"
echo "scoring lines the mirrored requests added to pool-v2's picker log: $(( $(scored) - scored0 ))"
```

<!-- gate: output -->

```text
client view, 40 requests: 40 x 200  mean 0.20 s, slowest 0.23 s
# ...
v2 received 40 mirrored requests
# ...
TTFT p95 measured on v2 from the mirrored traffic: 18333 ms
# ...
scoring lines the mirrored requests added to pool-v2's picker log: 0
```

The client saw 40 answers, all 200, and never saw a v2 answer. v2 counted 40
more requests, so every request was copied.

The copies were slow. The p95 of v2's first-token time on the copies was
18333 ms. At the 10 percent canary split, the same p95 was 2425 ms. The
configured first token is 1,500 ms, so most of the 18 seconds was spent
somewhere else. A queue is the likely cause: v2 had one replica, started with
`--max-num-seqs 4`, and took all 40 copies. The script did not read
`vllm:num_requests_waiting`, so the queue is not shown. Treat it as a guess.

The picker of pool-v2 logged no scoring lines for the mirrored requests. This
is an observation. This section does not say why.

The cost of a mirror is load. The shadow takes every request that is copied,
so it has to be sized for the whole stream, not for the share a split would
send it. The copies are never returned to a client, so they cannot show what a
user would see. Use a mirror to check that a new backend copes with real
requests. Do not use it to judge what users would get.

Move the route back to the split before you go on:

```bash
kubectl apply -f route-back-to-split.yaml
```

<!-- gate: output -->

```text
httproute.gateway.networking.k8s.io/inference configured
```

#### A golden-prompt gate (step 9)

A golden-prompt gate asks a fixed set of prompts, records the answers from the
version you trust, and then checks a new version against the same answers.
This one uses four prompts. The first run records v1's answers. Each later
run reports a mismatch with the recorded answer and the new one.

```bash
printf '%s\n' 'Recommend a book about trains.' 'Summarise the return policy in one line.' 'Which title is cheaper, A or B?' 'Reply with the word ready.' > prompts.txt
golden_record v1
cat golden.tsv
golden_check v1
echo "deliberate: v2 is still the slow, random canary"
golden_check v2
```

<!-- gate: output -->

```text
Recommend a book about trains.  Recommend a book about trains.
Summarise the return policy in one line.    Summarise the return policy in one line.
Which title is cheaper, A or B? Which title is cheaper, A or B?
Reply with the word ready.  Reply with the word ready.
# ...
golden prompts on v1: 4 of 4 match
# ...
deliberate: v2 is still the slow, random canary
# ...
MISMATCH Recommend a book about trains.
  want: Recommend a book about trains.
  got:  Testing, testing 1,2,3. I am your AI assistant, how can I help you today? I am fine, how are you today? Today it is partially cloudy and raining. The temperature here is twenty-five degrees centigrade. I am fine, how 
MISMATCH Summarise the return policy in one line.
  want: Summarise the return policy in one line.
  got:  Give a man a fish and you feed him for a day; teach a man to fish and you feed him for a lifetime Testing@, #testing 1$ ,2%,3^, [4&*5], 6~, 7-_ + (8 : 9) / \ 
MISMATCH Which title is cheaper, A or B?
  want: Which title is cheaper, A or B?
  got:  The rest is silence. I am your AI assistant, how can I help you today? The rest is silence. Today it is partially cloudy and raining. I am your AI assistant, how can I help you today? Testing@, #testing 1$ ,2%,3^, 
MISMATCH Reply with the word ready.
  want: Reply with the word ready.
  got:  The rest is silence. To be or not to be that is the question. I am fine, how are you today? I am fine, how are you today? Today is a nice sunny day. I am your AI assistant, how can I 
# ...
golden prompts on v2: 0 of 4 match
```

v1 matched all four, and the slow, random v2 matched none. The simulator in
echo mode answers with the prompt itself, and in random mode with canned
sentences, so the stored expectation here is the prompt. This shows the
method: record, replay, compare. It does not show that either model is good,
and a passing golden check here is not a quality result.

A real golden gate needs a scorer that tolerates different wording, a stored
expectation chosen by people who know the product, and a way for a person to
review a disagreement. The lab has none of the three.

#### A new engine image through the gate (step 10)

A new engine image is a release too, and an engine can rename a metric that a
gate reads. Here the engine is the simulator: v1 runs v1.0.2 and v2 runs
v1.1.0, with the digests `sha256:4b148788d156...` and `sha256:d7d53cae9933...`
read from the registry for the two tags on the
[llm-d-inference-sim releases page][r4]. Step 6 deployed v2 slow and random.
Step 10 redeploys it with v1's own configuration, echo mode and a 100 ms first
token, so the two versions now differ in the engine image, and it runs the
same gate.

```bash
kubectl apply -f model-v2-new-engine.yaml
kubectl rollout status deployment/model-v2 -n p12-18-pool --timeout=300s
kubectl get pods -n p12-18-pool -l app=model -L version -o json | jq -r '.items[] | "\(.metadata.labels.version) \(.spec.containers[0].image | sub("^.*@sha256:"; "sha256:") | .[0:19])"'
golden_check v2
series_ok v2 $SERIES && echo "every series the SLIs read is present on v2"
```

<!-- gate: output -->

```text
serviceaccount/model-v2 unchanged
deployment.apps/model-v2 configured
# ...
Waiting for deployment "model-v2" rollout to finish: 1 old replicas are pending termination...
Waiting for deployment "model-v2" rollout to finish: 1 old replicas are pending termination...
deployment "model-v2" successfully rolled out
# ...
v1 sha256:4b148788d156
v1 sha256:4b148788d156
v2 sha256:d7d53cae9933
v2 sha256:d7d53cae9933
# ...
golden prompts on v2: 4 of 4 match
# ...
every series the SLIs read is present on v2
```

The golden gate passes on v2 now, because v2 echoes like v1 again, and every
series the SLIs read is present. The Pods show the two images: v1 on the old
digest and v2 on the new one.

Next, a deliberate fault. A dashboard may still query the old name of the
engine's cache gauge, `vllm:gpu_cache_usage_perc`. The v1.1.0 engine exports
the new name, `vllm:kv_cache_usage_perc`. Here is what the gate does with the
old name:

```bash
echo "deliberate: the old name of the cache gauge, which a dashboard may still query:"
series_ok v2 vllm:gpu_cache_usage_perc || echo "a query on this name returns no data and no error; the gate refuses to pass"
```

<!-- gate: output -->

```text
deliberate: the old name of the cache gauge, which a dashboard may still query:
# ...
series missing on v2: vllm:gpu_cache_usage_perc
a query on this name returns no data and no error; the gate refuses to pass
```

A query on a missing name returns no data and no error, so nothing tells you
the series is gone, and the gate has to check each name it reads.
[12.13][r5] covers the rename itself and a CI gate for it. That gate catches
only the names it was told about, and so does the check above.

A rename is one thing an engine upgrade can break. It can also change
defaults (the scheduler, the context length, sampling, the cache sizing),
which no check of metric names sees, so compare the effective configuration or
the startup flags of the old and the new engine. The lab did not do this, and
it states no specific default change.

Now a deliberate fault in the new engine. The simulator answers 30 percent of
requests with a 503. Set the failure rate with the simulator's admin endpoint,
send the canary 10 percent of the traffic, and run the gate:

```bash
echo "deliberate: 30 percent of v2's answers are server errors"
echo '{"failure-injection-rate":30,"failure-types":["server_error"]}' > fi.json
post "$(mpods v2)" admin/config fi.json >/dev/null
weights 90 10 >/dev/null
gate v2 300
```

<!-- gate: output -->

```text
deliberate: 30 percent of v2's answers are server errors
# ...
driving 300 requests at the current weights: 287 x 200  13 x 503  mean 0.18 s, slowest 0.21 s
v2: 23 requests measured, TTFT p95 242 ms (limit 500), 5xx 13 of 36 (limit 2%)
GATE FAIL: v2
```

The gate refused: 13 of 36 answers were 503, over the 2 percent limit. The 36
counts every answer the mesh saw for v2, and the 23 measured requests are
those that produced a first token, so the two add up. Turn the fault off and
put the weights back before you go on:

```bash
echo '{"failure-injection-rate":0}' > fi.json
post "$(mpods v2)" admin/config fi.json >/dev/null
weights 100 0 >/dev/null
```

With the fault off, the release goes through the same gate at 10 percent and
at 50 percent, then to 100 percent:

```bash
release v2
kubectl get httproute inference -n p12-18-pool -o jsonpath='{range .spec.rules[0].backendRefs[*]}{.name} weight={.weight}{"\n"}{end}'
```

<!-- gate: output -->

```text
weights: stable 90, v2 10
driving 300 requests at the current weights: 300 x 200  mean 0.19 s, slowest 0.24 s
v2: 32 requests measured, TTFT p95 242 ms (limit 500), 5xx 0 of 32 (limit 2%)
GATE PASS: v2
weights: stable 50, v2 50
driving 120 requests at the current weights: 120 x 200  mean 0.19 s, slowest 0.22 s
v2: 52 requests measured, TTFT p95 242 ms (limit 500), 5xx 0 of 52 (limit 2%)
GATE PASS: v2
httproute.gateway.networking.k8s.io/inference patched
promoted: v2 takes 100 percent
# ...
pool-v1 weight=0
pool-v2 weight=100
```

The clean release passed at 10 and at 50 percent, with a p95 of 242 ms both
times, and the route now sends everything to v2. v1 read 99 ms on the same
configuration. Both numbers are interpolated inside buckets of different width
(see "How it works under the hood"), and the lab does not claim that v1.1.0 is
slower. The last step scales v2 up and v1 to zero:

```bash
kubectl scale deployment/model-v2 -n p12-18-pool --replicas=2
kubectl scale deployment/model-v1 -n p12-18-pool --replicas=0
kubectl rollout status deployment/model-v2 -n p12-18-pool --timeout=300s
```

<!-- gate: output -->

```text
deployment.apps/model-v2 scaled
# ...
deployment.apps/model-v1 scaled
# ...
Waiting for deployment "model-v2" rollout to finish: 1 of 2 updated replicas are available...
deployment "model-v2" successfully rolled out
```

The same gate passed the clean release and refused both faults. It refused
the old name the way it refused the 503s. It checks only the names on its
list, so keep the list next to the gate and review it whenever the engine
changes.

#### LoRA adapters (step 11)

A LoRA adapter is a small set of weights that changes how a base model
answers. The adapter is loaded on top of the base model, so one replica can
hold several of them. The simulator exposes two calls for this, as described
in its
[API notes at v1.1.0][r6]:
`/v1/load_lora_adapter` and `/v1/unload_lora_adapter`. A request with no
`lora_name` or `lora_path` is refused with a 400, and unloading an adapter
that is not loaded gives a 404.

The simulator has two limits, set at start. `--max-loras` is the most LoRAs
in a single batch, and defaults to 1. `--max-cpu-loras` is the most stored in
CPU memory, and must be at least `--max-loras`
([configuration at v1.1.0][r7]).
An earlier run, which is not in the recording, loaded three adapters at
runtime with `--max-loras 1` and `--max-cpu-loras 2`, and the simulator
accepted all three. This section makes no claim about a capacity limit or
about eviction.

The vLLM LoRA documentation covers the same two endpoints and names the
environment variable `VLLM_ALLOW_RUNTIME_LORA_UPDATING` for runtime updates
([vLLM LoRA docs][r8]). This lab
runs the simulator, not vLLM, and does not test that variable.

One metric matters for the picker. `vllm:lora_requests_info` is exposed only
when LoRA modules are set at start, and it appears only after the first LoRA
request. An earlier run, also not in the recording, showed the gauge absent
when no adapter was set at start, even after a request for a runtime-loaded
one. So the script starts each replica with one placeholder adapter,
`base-warm`, and the model list of each replica shows `bookstore-sim` and
`base-warm` before any load.

The picker's lora-affinity scorer, as [12.06][r9] describes it, gives a
replica 1.0 when the adapter is active there. It gives 0.8 when the adapter is
not active and the replica has room or has not reported its limit, 0.6 for a
waiting request, and 0 otherwise.

The script first pins the adapter files by digest. Each file is one line of
text here, a stand-in for real weights.

```bash
mkdir -p adapters
printf 'adapter weights: book-tone, revision 1\n' > adapters/book-tone.bin
printf 'adapter weights: sql-helper, revision 1\n' > adapters/sql-helper.bin
sha256sum adapters/*.bin | tee adapters.lock
declare -f load_adapter
```

<!-- gate: output -->

```text
e1a8d3c9d0fa45f580c2dbc0bfb16097d53b0714264be73fa58973f6a05288a1  adapters/book-tone.bin
79e93790f8ba7d5b687ae5b7125444bf07a05d4e630c6b24a011f574931747f1  adapters/sql-helper.bin
# ...
load_adapter () 
{ 
    ( cd "$DIR" && grep " adapters/$2.bin\$" adapters.lock | sha256sum -c - ) || { 
        echo "refusing to load $2: the file does not match its pinned digest";
        return 1
    };
    jq -n --arg n "$2" --arg p "/adapters/$2.bin" '{lora_name: $n, lora_path: $p}' > "$DIR/lora.json";
    post "$1" v1/load_lora_adapter "$DIR/lora.json" && echo "loaded $2 on $1"
}
```

`load_adapter` checks the file against `adapters.lock` before it posts the
load. If the digest differs, it refuses and posts nothing. Load `book-tone`
on one v2 replica, then look at where the requests go:

```bash
A=$(mpods v2 | cut -d' ' -f1); B=$(mpods v2 | cut -d' ' -f2)
load_adapter "$A" book-tone
adapter_counts
```

<!-- gate: output -->

```text
adapters/book-tone.bin: OK
loaded book-tone on model-v2-64d6cbb668-8wvwl
# ...
model-v2-64d6cbb668-8wvwl requests=0 adapters=bookstore-sim,book-tone,base-warm
model-v2-64d6cbb668-zss7t requests=111 adapters=bookstore-sim,base-warm
```

Now a long request for `book-tone` goes straight to the loaded replica
through the API server, so the adapter shows in the metric while it runs. Six
short requests for `book-tone` then go through the gateway:

```bash
A=$(mpods v2 | cut -d' ' -f1); B=$(mpods v2 | cut -d' ' -f2)
jq -n --arg p "$(rep 250 word)" '{model: "book-tone", max_tokens: 300, messages: [{role: "user", content: $p}]}' > lora-long.json
post "$A" v1/chat/completions lora-long.json >/dev/null &
sleep 2
for p in $A $B; do echo "$p running adapters: $(scrape "$p" metrics | grep '^vllm:lora_requests_info' | grep -o 'running_lora_adapters="[^"]*"' | tr '\n' ' ')"; done
for i in 1 2 3 4 5 6; do curl -s -o /dev/null -w '%{http_code} ' localhost:18080/v1/chat/completions -H 'Content-Type: application/json' -d '{"model":"book-tone","max_tokens":5,"messages":[{"role":"user","content":"Write a blurb."}]}'; done; echo
wait
adapter_counts
```

<!-- gate: output -->

```text
model-v2-64d6cbb668-8wvwl running adapters: running_lora_adapters="book-tone" 
model-v2-64d6cbb668-zss7t running adapters: 
# ...
200 200 200 200 200 200 
# ...
model-v2-64d6cbb668-8wvwl requests=7 adapters=bookstore-sim,book-tone,base-warm
model-v2-64d6cbb668-zss7t requests=111 adapters=bookstore-sim,base-warm
```

The replica that holds `book-tone` now counts 7 requests: the long one that
was sent to it directly and the six that came through the gateway. The other
replica still counts 111, the number it had before the load, so the picker
sent none of the six there. All six returned 200. In this run all six went to
the replica that holds `book-tone`. The lab's picker adds the affinity score
(weight 3) to the queue score and the KV-cache score (weight 2 each), so
affinity favours that replica but does not pin requests to it. The lab did not
print the picker's scores, so it shows where the requests went and not why.

Next, send a request straight to the other replica, the one without the
adapter. It does not get through:

```bash
B=$(mpods v2 | cut -d' ' -f2)
echo "deliberate: the adapter is not on $B, so a request that reaches it is refused"
jq -n '{model: "book-tone", max_tokens: 5, messages: [{role: "user", content: "Write a blurb."}]}' > lora-b.json
post "$B" v1/chat/completions lora-b.json 2>&1 | head -n 3
```

<!-- gate: output -->

```text
deliberate: the adapter is not on model-v2-64d6cbb668-zss7t, so a request that reaches it is refused
# ...
Error from server (NotFound): the server could not find the requested resource
```

The simulator answers 404 for a model it has not loaded, and the API server
proxy relays that status as NotFound. A request that reaches a replica
without the adapter fails, and routing favours the replica that holds the
adapter without guaranteeing it, so the adapter has to be loaded on every
replica that may be picked.

The lock file is the check on the file itself. Change `sql-helper` after its
digest was pinned, then try to load it:

```bash
A=$(mpods v2 | cut -d' ' -f1)
echo "deliberate: sql-helper's file changes after its digest was pinned"
printf 'one extra byte\n' >> adapters/sql-helper.bin
load_adapter "$A" sql-helper
```

<!-- gate: output -->

```text
deliberate: sql-helper's file changes after its digest was pinned
# ...
adapters/sql-helper.bin: FAILED
sha256sum: WARNING: 1 computed checksum did NOT match
refusing to load sql-helper: the file does not match its pinned digest
```

The changed file is not loaded. The file checked is the one on the machine
that runs the script. The path sent to the server, `/adapters/<name>.bin`, is a
different one, and the simulator reads neither. In production the digest has to
be checked where the engine reads the file (an init container, or the volume
the adapter is mounted from, read-only to the server), and the adapter loaded
by that digest, or the file can change between the check and the load. This
check is also weaker than a signature:
nothing signs the list, so whoever writes `adapters.lock` decides what it
says, and a digest shows that a file did not change, not who made it.
[12.09][r10] covers provenance, with signed models.

Unload `book-tone` and check the counts:

```bash
jq -n '{lora_name: "book-tone"}' > unload.json
post "$A" v1/unload_lora_adapter unload.json && echo "unloaded book-tone from $A"
adapter_counts
```

<!-- gate: output -->

```text
unloaded book-tone from model-v2-64d6cbb668-8wvwl
# ...
model-v2-64d6cbb668-8wvwl requests=7 adapters=bookstore-sim,base-warm
model-v2-64d6cbb668-zss7t requests=111 adapters=bookstore-sim,base-warm
```

Adapters load and unload at runtime on a running Pod, with no rollout. A
change of base model is different: an adapter sits on top of the base weights,
so a new base model is a new rollout with its own gate, as in the sections
above.

#### A client that leaves, and a Pod deleted under a generation (step 12)

Two things end a stream early: the client goes away, or the Pod that serves
it is deleted while it generates. The first is cheap. The second is the one
that cuts an answer. [02.08][r11] covers streams through a gateway, and
[Part A5 of 12.15][r12] covers rolling and deleting model servers under
traffic. This section adds only what is specific to an LLM.

The simulator aborts a streamed request when a write to the client fails. Its
metrics page says a streamed request is aborted "at the first failed write to
the client", and that an aborted request "stops at once" and releases its KV
cache blocks ([metrics at v1.1.0][r13]). The same page says a non-streamed
request runs to completion even if its client disconnects, so only streamed
requests are shown to stop here. A real engine must be checked for both.
[12.26](26-an-llm-gateway-in-go.md) shows the gateway's side of this in Go.
The helpers `running` and `drain` and the request files `stream-short.json`
and `stream.json` are defined in the script, outside the blocks below.
Two streams start here, and one client leaves at 1.5 s:

```bash
echo "running requests on v2 before: $(running)"
curl -sN -m 1.5 localhost:18080/v1/chat/completions -H 'Content-Type: application/json' -d @stream-short.json -o /dev/null &
curl -sN -m 30 localhost:18080/v1/chat/completions -H 'Content-Type: application/json' -d @stream-short.json -o /dev/null &
sleep 1
echo "both clients connected (0.8 s after the start): $(running)"
sleep 2.2
echo "one client left at 1.5 s, measured at 3.2 s: $(running)"
wait
echo "the other client finished: $(running)"
```

<!-- gate: output -->

```text
running requests on v2 before: 0
# ...
both clients connected (0.8 s after the start): 2
# ...
one client left at 1.5 s, measured at 3.2 s: 1
# ...
the other client finished: 0
```

The count went from 2 to 1 when the client left, and to 0 when the other
stream ended. The abandoned streamed request did not keep running. The first
label says 0.8 s, but the script sleeps 1 s before that reading, so read it as
about 1 s; the figure is not supported.

Now the harder case. The next command deletes the Pod that is serving a
long stream. The grace period is the time the kubelet waits after SIGTERM
before it sends SIGKILL. The first run gives the Pod 2 seconds, which is
shorter than the generation:

```bash
echo "deliberate: a grace period shorter than the generation"
drain 2
echo "a grace period longer than the generation"
drain 20
```

<!-- gate: output -->

```text
deliberate: a grace period shorter than the generation
# ...
deleting the Pod that serves the stream, with a 2 s grace period
client: curl exit 18, 210 chunks, [DONE] seen: 0
# ...
a grace period longer than the generation
# ...
deleting the Pod that serves the stream, with a 20 s grace period
client: curl exit 0, 452 chunks, [DONE] seen: 1
```

With 2 seconds, the stream was cut. It had 210 chunks and never reached
`[DONE]`. With 20 seconds, the same 450-token request finished: 452 chunks,
then `[DONE]`. The default grace period in Kubernetes is 30 seconds
([Pod termination][r14]).
The stream finished within the 20 seconds, so the default of 30 would cover a
stream of this size. A longer answer needs a longer grace period, and the
lab did not test one.

The lab's own Deployments set `terminationGracePeriodSeconds: 10`, and the
Quick Reference copies that value. `kubectl delete --grace-period=N` overrides
the Pod's value for that one delete, which is how the 2 and 20 second runs
were made. A rollout, a node drain or an ordinary `kubectl delete` uses the 10
seconds in the spec. A 10 second grace period was not tested. This stream
takes about 9 seconds (450 tokens at 20 ms each), so 10 seconds leaves little
room, and a longer answer would be cut. Set the value in your own Deployment
against your longest generation. The rule to take is that the grace period
has to cover the longest generation you expect, plus any `preStop` wait.

The simulator finishes in-flight streams on SIGTERM, which is why 20 seconds
was enough. Real vLLM was not tested under SIGTERM, so do not assume its
behaviour from this run. Check it before you set a grace period for a real
engine.

#### What cluster A held, and cleanup (step 13)

Before the cluster goes, record what it held. The count and the memory
requests come from the Pods, and the footprint comes from the node container.

```bash
kubectl get pods -A --no-headers | wc -l
kubectl get pods -A -o json | jq -r '[.items[] | select(.metadata.namespace | test("^p12-18")) | .spec.containers[].resources.requests.memory // "0Mi" | sub("Mi$"; "") | tonumber] | add | "memory requested by the lab Pods: \(.) Mi"'
footprint "$CA-control-plane"
kind get clusters | grep -c p12-18-release   # cluster A is gone
```

<!-- gate: output -->

```text
16
# ...
memory requested by the lab Pods: 928 Mi
# ...
NAME                           MEM USAGE / LIMIT     CPU %
p12-18-release-control-plane   1.212GiB / 7.134GiB   58.80%
some avg10=0.00 avg60=0.00 avg300=0.00 total=1578498093
full avg10=0.00 avg60=0.00 avg300=0.00 total=1112068757
# ...
0
```

Cluster A held 16 Pods across all namespaces, and the lab Pods requested 928
Mi of memory. The node container used 1.212 GiB, against the 7.134 GiB that
Docker reports as the limit. That is one reading taken at the end, not a
peak, and the two pressure lines, also one reading, show almost no stall. The
count of 0 shows the cluster is gone, and Part B builds its own.

This part did not show a real client's view of a failed rollout, the cause of
the 18 s mirror latency, real vLLM shutdown, or any capacity limit on LoRA
adapters. Each needs its own check, and none is claimed.

### Part B: metering

Part A held a rollout to a gate. Part B meters the service in tokens, per
tenant, and caps what one reply can spend. A request count does not meter an
LLM, because a limit on requests treats a short prompt and a long one alike:
the requests below cost 15 and 51 tokens. [13.07][ref1] owns request-count
limits, and this part does not repeat them.

The counts are the simulator's. It counts tokens its own way, not with a real
tokenizer, so the numbers show how the meter works and not what a model
costs. As in Part A, the manifests are in [`labs/12-18.sh`][script], and the
Quick Reference shows the token-limit policy.

#### Cluster B, Envoy Gateway and Envoy AI Gateway (steps 14 and 15)

Cluster A is deleted before this part starts, and the two never run together.
The Envoy Gateway chart installs its own Gateway API CRDs (v1.6.1, experimental
channel, as [02.08][ref2] observed for v1.10.1), and the lab does not mix them
with the v1.7.0 CRDs that Part A used. That is why Part B has its own
cluster.

You may ask why Part A uses Istio and Part B uses Envoy Gateway, when one
gateway could serve both. Envoy AI Gateway v1.3.0 documents InferencePool as a
backend, both through its own `AIGatewayRoute` ([guide][eai-inf-route]) and
through a plain `HTTPRoute` ([guide][eai-inf-http]). The lab did not try
either, so it does not say whether they work with the pins above. Part A
reuses the Istio install that [12.15][c15] already pinned, and Part B adds the
gateway that has the token metering. That is the reason the chapter has two
gateways and two clusters.

```bash
kubectl get nodes -o custom-columns=NAME:.metadata.name,VERSION:.status.nodeInfo.kubeletVersion
```

<!-- gate: output -->

```text
NAME                         VERSION
p12-18-meter-control-plane   v1.37.0
```

The versions are these:

- Envoy AI Gateway v1.3.0 was published on 2026-11-18 and Envoy Gateway
  v1.10.1 on 2026-12-10 ([AI Gateway v1.3.0][ref3],
  [Envoy Gateway v1.10.1][ref4]). Envoy Gateway v1.10.1 is the version
  [02.08][ref2] pins.
- The go.mod of AI Gateway v1.3.0 requires Envoy Gateway v1.10.0, one patch
  below the version this lab runs ([go.mod][ref5]).
- The v1.3.0 compatibility table has rows for `main` and v1.2.x and no 1.3.x
  row, so this pair is not a listed combination. The project's release notes
  say it expects no compatibility issue while Envoy Gateway is up to date. The
  lab is the only evidence here that the pair runs: every step in this part
  ran ([compatibility][ref6]).

The three charts are pulled by tag and checked against a pinned digest before
install. The lab's `pull_pinned` helper pulls each one and compares what it
received with the pin:

```bash
pull_pinned oci://docker.io/envoyproxy/gateway-helm v1.10.1 sha256:5f9c690878489c3560d841a73a9d1228ed6616bbb4e40844aee9a853e0fdee9a || exit 1
pull_pinned oci://docker.io/envoyproxy/ai-gateway-crds-helm v1.3.0 sha256:03a81d91fc93a2b47b03779f71b7e2b2180dccfdf6561d2fbccafc598125aa80 || exit 1
pull_pinned oci://docker.io/envoyproxy/ai-gateway-helm v1.3.0 sha256:a78d01521215b0a3fe9fe2ab3eaa35991e6b571fe00969765a0abce3ca3b9dde || exit 1
```

The lab labels each namespace `restricted`. The check prints:

<!-- gate: output -->

```text
namespace envoy-gateway-system: restricted
namespace envoy-ai-gateway-system: restricted
namespace redis-system: restricted
namespace p12-18-meter: restricted
```

Usage-based limits need Redis. Envoy Gateway has to be installed with its rate
limit backend set to Redis, at `config.envoyGateway.rateLimit.backend.redis.url`
([usage-based rate limiting][ref7]).
Redis runs in its own namespace, `redis-system`, behind a default-deny ingress
policy with one allow, `allow-ratelimit-to-redis`.

```bash
kubectl apply -f redis.yaml
```

<!-- gate: output -->

```text
serviceaccount/redis created
deployment.apps/redis created
service/redis created
networkpolicy.networking.k8s.io/default-deny-ingress created
networkpolicy.networking.k8s.io/allow-ratelimit-to-redis created
```

The charts are installed with their values files, `eg-values.yaml` and
`aigw-values.yaml`. The AI Gateway CRDs go in their own release first.

```bash
helm upgrade --install eg gateway-helm-v1.10.1.tgz -n envoy-gateway-system -f eg-values.yaml --wait --timeout 5m -o json | jq -r '"\(.name) \(.info.status) \(.chart.metadata.name)-\(.chart.metadata.version)"'
```

<!-- gate: output -->

```text
eg deployed gateway-helm-v1.10.1
```

```bash
helm upgrade --install aieg-crd ai-gateway-crds-helm-v1.3.0.tgz -n envoy-ai-gateway-system -o json | jq -r '"\(.name) \(.info.status) \(.chart.metadata.name)-\(.chart.metadata.version)"'
```

<!-- gate: output -->

```text
aieg-crd deployed ai-gateway-crds-helm-v1.3.0
```

```bash
helm upgrade --install aieg ai-gateway-helm-v1.3.0.tgz -n envoy-ai-gateway-system -f aigw-values.yaml --wait --timeout 5m -o json | jq -r '"\(.name) \(.info.status) \(.chart.metadata.name)-\(.chart.metadata.version)"'
```

<!-- gate: output -->

```text
aieg deployed ai-gateway-helm-v1.3.0
```

```bash
kubectl get pods -A --no-headers | grep -E 'envoy|redis' | awk '{print $1, $2, $3, $4}'
```

<!-- gate: output -->

```text
envoy-ai-gateway-system ai-gateway-controller-5cfdcb6f55-6zwp6 1/1 Running
envoy-gateway-system envoy-gateway-7c988d546c-gkchr 1/1 Running
envoy-gateway-system envoy-ratelimit-57f674bf45-r77ft 1/1 Running
redis-system redis-597685964-h5kcv 1/1 Running
```

The two Envoy namespaces have no NetworkPolicy in this lab, unlike
`p12-18-meter` and `redis-system`. Several paths cross them. The AI Gateway
controller's admission webhook adds the `ai-gateway-extproc` container to each
proxy Pod when the Pod is created, so the API server calls into the
controller. The proxies read their configuration from Envoy Gateway over xDS.
Envoy Gateway calls the AI Gateway controller as an extension server. The
proxies also call the rate limit service. A default-deny ingress policy in
those namespaces would have to admit every one of these paths, and the lab
wrote no allow rules for the webhook, xDS, extension-server or rate-limit
traffic. This is a gap, and the namespaces are `restricted`.

#### Tokens, not requests (steps 16 and 17)

Step 16 builds the route. Two simulators stand in for a primary pool and a
fallback pool, and no real provider is involved. Their namespace denies
ingress by default, and one policy lets the proxy reach them.

```bash
kubectl apply -f simulators.yaml
kubectl apply -f meter-network-policy.yaml
```

```bash
kubectl apply -f ai-gateway.yaml
```

<!-- gate: output -->

```text
envoyproxy.gateway.envoyproxy.io/p12-18-proxy created
gatewayclass.gateway.networking.k8s.io/p12-18-aigw created
gateway.gateway.networking.k8s.io/gw created
backend.gateway.envoyproxy.io/primary created
backend.gateway.envoyproxy.io/fallback created
aiservicebackend.aigateway.envoyproxy.io/primary created
aiservicebackend.aigateway.envoyproxy.io/fallback created
aigatewayroute.aigateway.envoyproxy.io/chat created
backendtrafficpolicy.gateway.envoyproxy.io/chat-policy created
```

`AIGatewayRoute` and `AIServiceBackend` are served as `v1beta1` in v1.3.0, and
`v1alpha1` is deprecated, so the lab uses `v1beta1` ([compatibility][ref6]).
The route `chat` sends to two `AIServiceBackend`s, `primary` and `fallback`.

The limit is a `BackendTrafficPolicy` named `chat-policy` that targets the
route. It holds both the rate limit and the retry, because a policy on the
Gateway is overridden by one on a route under it (in an earlier run
the status said "Overridden", and no 429 came back until one policy held
both). The rate limit
is keyed on the `x-tenant-id` header. The route's `llmRequestCosts` lists the
counts to record from the response: `InputToken`, `OutputToken`, `TotalToken`
or a CEL expression, and the policy charges the total. Its request cost is the
number 0, so only token usage counts ([usage-based rate limiting][ref7]).

```bash
kubectl wait --for=condition=Programmed gateway/gw -n p12-18-meter --timeout=180s
```

<!-- gate: output -->

```text
gateway.gateway.networking.k8s.io/gw condition met
```

```bash
kubectl get aigatewayroute,aiservicebackend -n p12-18-meter
```

<!-- gate: output -->

```text
NAME                                          STATUS
aigatewayroute.aigateway.envoyproxy.io/chat   Accepted

NAME                                                STATUS
aiservicebackend.aigateway.envoyproxy.io/fallback   Accepted
aiservicebackend.aigateway.envoyproxy.io/primary    Accepted
```

```bash
kubectl get backendtrafficpolicy chat-policy -n p12-18-meter -o jsonpath='{range .status.ancestors[0].conditions[*]}{.type}={.status} {.reason}{"\n"}{end}'
```

<!-- gate: output -->

```text
Accepted=True Accepted
```

The script defines three helpers for the requests that follow. `chat` sends
one chat completion with an `x-tenant-id` header and a `max_tokens` value, and
writes the response headers and body to files. `usage` prints the usage object
of the last body, and `remaining` prints the remaining-budget header. The
script prints their definitions in step 16. They send to `localhost:18081`, a
port-forward from the script to the Envoy proxy Service in cluster B.

One request from the tenant `alpha` costs 15 tokens. The check reads the usage
already charged, and the response's own usage is charged after the response
completes.

```bash
echo "alpha asks once: $(chat alpha)"; usage; remaining
```

<!-- gate: output -->

```text
alpha asks once: 200
{"prompt_tokens":10,"completion_tokens":5,"total_tokens":15}
```

The first alpha response carried no `x-ratelimit-remaining` header in this
recording, so `remaining` printed nothing. Other runs printed
`x-ratelimit-remaining: 200` there, and the cause was not isolated.

The tenant `reader` sends 12 small requests, and the tenant `writer` sends 4
large ones. The long prompt is the sentence repeated 20 times.

```bash
LONGP=$(rep 20 'alpha beta gamma delta epsilon')
echo "reader, 12 small requests: $(for i in $(seq 12); do chat reader; echo -n ' '; done)"; usage; remaining
```

<!-- gate: output -->

```text
reader, 12 small requests: 200 200 200 200 200 200 200 200 200 200 200 200 
{"prompt_tokens":10,"completion_tokens":5,"total_tokens":15}
x-ratelimit-remaining: 35
```

The check reads usage already charged, so the remaining header on a response
is the budget before that request's own charge. The 12th reader response shows
35 = 200 - 11 x 15, and the next one shows 20.

```bash
echo "writer, 4 large requests: $(for i in 1 2 3 4; do chat writer 150 "$LONGP"; echo -n ' '; done)"
```

<!-- gate: output -->

```text
writer, 4 large requests: 200 429 429 429 
```

A further large request from `writer` is refused. Its headers show the limit,
the remaining budget and the reset.

```bash
chat writer 150 "$LONGP"; echo
```

<!-- gate: output -->

```text
429
```

```bash
head -n 1 hdr.txt | tr -d '\r'; grep -i -E '^(x-ratelimit|content-length)' hdr.txt | tr -d '\r'; head -c 200 body.txt; echo
```

<!-- gate: output -->

```text
HTTP/1.1 429 Too Many Requests
x-ratelimit-limit: 200, 200;w=60
x-ratelimit-remaining: 0
x-ratelimit-reset: 26
content-length: 0
```

The limit header reads `200, 200;w=60`: a limit of 200 over a 60-second window,
the one-minute unit the policy sets. The writer's first large request was
admitted, because the usage before it was under the limit. The next three were
refused, because the usage before each was over it. The budget is per tenant,
so the reader is still served while the writer is refused.

```bash
echo "while writer is refused, reader is served: $(chat reader)"; remaining
```

<!-- gate: output -->

```text
while writer is refused, reader is served: 200
x-ratelimit-remaining: 20
```

#### A `max_tokens` cap (step 18)

The tenant here is still the client's own header. Step 19 shows why that is
not enough, and it re-runs the cap with a checked token.

A token budget limits what a tenant can spend in total. It does not limit what
one reply can spend, since one reply can use the whole remaining budget. A cap
on `max_tokens` limits a single reply. In this lab the cap is a `bodyMutation`
set. A set writes a top-level JSON field into the request body before the
request goes on to the backend. It takes at most 16 entries, and nested paths
are not supported
([header and body mutations][ref8]).

A set writes a value. It does not clamp one. A client that asks for less than
the cap is still given the cap, as the third request below shows. All three
send the same 23-word prompt.

```bash
P='one two three four five six seven eight nine ten eleven twelve thirteen fourteen fifteen sixteen seventeen eighteen nineteen twenty twentyone twentytwo twentythree'
echo "tenant pro asks for up to 200 tokens: $(chat pro 200 "$P")"; usage
```

<!-- gate: output -->

```text
tenant pro asks for up to 200 tokens: 200
{"prompt_tokens":28,"completion_tokens":23,"total_tokens":51}
```

The tenant `free` asks for up to 200 tokens. The cap is 20, so the reply stops
at 20 completion tokens, and `finish_reason` is `length`.

```bash
echo "tenant free asks for up to 200 tokens: $(chat free 200 "$P")"; usage; jq -c '.choices[0].finish_reason' body.txt
```

<!-- gate: output -->

```text
tenant free asks for up to 200 tokens: 200
{"prompt_tokens":28,"completion_tokens":20,"total_tokens":48}
"length"
```

Then `free` asks for 5 tokens. The set overwrites the client's value, so the
reply still runs to 20.

```bash
echo "tenant free asks for 5 tokens: $(chat free 5 "$P")"; usage
```

<!-- gate: output -->

```text
tenant free asks for 5 tokens: 200
{"prompt_tokens":28,"completion_tokens":20,"total_tokens":48}
```

The tenant `pro` is not capped in this lab. Its reply used 23 completion
tokens.

The lab capped `max_tokens` only, and that is not the whole control. The
OpenAI chat schema also carries `max_completion_tokens`, and an engine reads
it first. The simulator's `GetMaxCompletionTokens()` returns
`MaxCompletionTokens` when it is set and falls back to `MaxTokens` only
otherwise ([`request.go` at v1.1.0][sim-request], used in
`pkg/endpoint/request.go` line 247). vLLM's chat request does the same: its
`build_tok_params` takes `max_completion_tokens` first
([`protocol.py` on main][vllm-protocol]). So a free-tier client that sends
`max_completion_tokens: 5000` goes past the 20-token cap. The lab never sent
that field. A cap has to set both fields, or remove `max_completion_tokens`
with `bodyMutation` `remove`, which the same documentation page lists
([header and body mutations][ref8]), and this was not run. The engine's own
context limit, `--max-model-len` in [12.09][c09], is the backstop that holds
whatever the gateway does.

#### Tenant identity (step 19, deliberate)

The lab's rate limit is keyed by tenant, and the tenant is read from the
`x-tenant-id` header. Until the gateway checks a token, that header is
whatever the client says. This step is deliberate: the attacker's request
is the point. The helpers used here (`chat`, `rep`, `mkjwt`, `remaining`,
`usage` and `served`) are defined in the lab's shell script.

The victim starts with 200 tokens left, as the `x-ratelimit-remaining`
header shows. An attacker who names the victim in the header and sends one
large request uses up the victim's budget. The victim's next request is
refused.

```bash
LONGP=$(rep 20 'alpha beta gamma delta epsilon')
echo "victim, before: $(chat victim)"; remaining
```

<!-- gate: output -->

```text
victim, before: 200
x-ratelimit-remaining: 200
```

```bash
echo "attacker names victim in the header and sends one large request: $(chat victim 150 "$LONGP")"
```

<!-- gate: output -->

```text
attacker names victim in the header and sends one large request: 200
```

```bash
echo "victim, after: $(chat victim)"
```

<!-- gate: output -->

```text
victim, after: 429
```

The fix is to take the tenant from a token that the gateway checks. The
lab adds an Envoy Gateway `SecurityPolicy` with a `jwt` provider. Its
`localJWKS` key set is read from a ConfigMap. `claimToHeaders` writes the
tenant claim into `x-tenant-id`, and `recomputeRoute` makes the gateway
match the route again after that header is written, so the route sees the
claim and not the header the client sent. The lab applies the policy from
`tenant-jwt.yaml` and waits for the gateway to accept it.

```bash
kubectl apply -f tenant-jwt.yaml
```

<!-- gate: output -->

```text
securitypolicy.gateway.envoyproxy.io/tenant-jwt created
```

```bash
kubectl get securitypolicy tenant-jwt -n p12-18-meter -o jsonpath='{range .status.ancestors[0].conditions[*]}{.type}={.status} {.reason}{"\n"}{end}'
```

<!-- gate: output -->

```text
Accepted=True Accepted
```

Now the same requests again. The first two have no token that names a
tenant the gateway trusts.

```bash
echo "no token: $(chat victim)"
```

<!-- gate: output -->

```text
no token: 401
```

```bash
echo "the header alone: $(chat free)"
```

<!-- gate: output -->

```text
the header alone: 401
```

A request with a token for `mallory` and a header that names `bystander` is
no longer charged to `bystander`. The evidence is the next request:
`bystander`, with its own token, is served with its whole budget of 200 left.
The lab did not send a second request with mallory's token, so it does not
show mallory's own budget running out. The 205 tokens of this request were
counted against whichever tenant the claim names, and the evidence only shows
that it was not `bystander`.

```bash
LONGP=$(rep 20 'alpha beta gamma delta epsilon')
echo "a token for mallory, with a header naming bystander, one large request: $(CHAT_AUTH=$(mkjwt mallory) chat bystander 150 "$LONGP")"; usage
```

<!-- gate: output -->

```text
a token for mallory, with a header naming bystander, one large request: 200
{"prompt_tokens":105,"completion_tokens":100,"total_tokens":205}
```

```bash
echo "bystander's own token afterwards: $(CHAT_AUTH=$(mkjwt bystander) chat bystander 50)"; remaining
```

<!-- gate: output -->

```text
bystander's own token afterwards: 200
x-ratelimit-remaining: 200
```

The last request in this part has a token for `free`. It asks for 200
tokens and gets 20 completion tokens back, because the `max_tokens` cap from
the earlier step applies to that tenant.

```bash
P='one two three four five six seven eight nine ten eleven twelve thirteen fourteen fifteen sixteen seventeen eighteen nineteen twenty twentyone twentytwo twentythree'
echo "a token for free, asking for 200 tokens: $(CHAT_AUTH=$(mkjwt free) chat anything 200 "$P")"; usage
```

<!-- gate: output -->

```text
a token for free, asking for 200 tokens: 200
{"prompt_tokens":28,"completion_tokens":20,"total_tokens":48}
```

Read the result this way. The header on its own is no longer enough: it
returns 401. The gateway checks the token's signature against the key set,
then takes the tenant from the token's claim and overwrites the header. The
header cannot choose the tenant. The lab's key is minted by the lab's
script, so the issuer is the lab itself. In a real deployment the `jwt`
provider points at the issuer's JWKS URL instead. The tenant claim is only
as good as that issuer: if the issuer signs a token for the wrong tenant,
the gateway charges the wrong tenant. [12.09][c09] puts authentication in
front of a model endpoint, and its provenance checks are for model files,
which is a separate matter.

The sources are Envoy Gateway's [JWT authentication][jwt] guide and the
[usage-based rate limiting][ratelimit] page.

#### Fallback to a second pool (step 20)

A route can list more than one backend. The lab's route puts the primary
pool at priority 0 and a second pool at priority 1. The gateway moves from
one priority to the next as a retry, and the retry is set in a
`BackendTrafficPolicy`. The second pool is a second simulator. It stands
in for a second model provider.

The step makes the primary fail on purpose. The simulator's admin endpoint
sets `failure-injection-rate` to 100 and `failure-types` to `server_error`,
so every request to the primary fails. The `served` helper counts how many
requests each pool has answered.

```bash
served
```

<!-- gate: output -->

```text
primary served 24 requests
fallback served 0 requests
```

```bash
echo '{"failure-injection-rate":100,"failure-types":["server_error"]}' > fi.json
bpost primary admin/config fi.json >/dev/null
echo "primary failing, 6 requests: $(for i in $(seq 6); do CHAT_AUTH=$(mkjwt fb$i) chat x 20; echo -n ' '; done)"
```

<!-- gate: output -->

```text
primary failing, 6 requests: 200 200 200 200 200 200 
```

```bash
served
```

<!-- gate: output -->

```text
primary served 24 requests
fallback served 6 requests
```

All six requests returned 200. The primary's count stayed at 24, and the
fallback's count went from 0 to 6, so the fallback answered every one.

Setting the rate back to 0 brings the primary back.

```bash
echo '{"failure-injection-rate":0}' > fi.json
bpost primary admin/config fi.json >/dev/null
echo "primary healthy again, 4 requests: $(for i in $(seq 4); do CHAT_AUTH=$(mkjwt ok$i) chat x 20; echo -n ' '; done)"
```

<!-- gate: output -->

```text
primary healthy again, 4 requests: 200 200 200 200 
```

```bash
served
```

<!-- gate: output -->

```text
primary served 28 requests
fallback served 6 requests
```

Once the primary is healthy again it serves the new requests, and the
fallback count does not move. The fallback is a safety net for a failing
pool, not a second place to send traffic.

The gateway's own fallback rules are in the [provider fallback][fallback]
page.

#### A stream is charged when it ends (step 21)

A streamed response has no token count until it ends. The gateway cannot
charge a stream before it knows the usage, so it charges the stream when
the stream finishes. The gateway rewrites a streamed request so that it
asks for `stream_options.include_usage`. The simulator then sends a final
usage chunk, and the gateway reads the count from it. The gateway source
for this rewrite is at
[internal/endpointspec/endpointspec.go][rewrite].

The usage rule has a consequence for limits. An admitted stream is not
cut off when it pushes the tenant over the limit. The check uses usage
that is already charged, so the stream runs to its end, and later requests
from that tenant get 429. The lab does not run that over-limit case. The
usage-based rate limit documentation states it.

The step reads the budget before the stream, sends one streamed request,
and reads the budget again after one more small request.

```bash
CHAT_AUTH=$(mkjwt streamer) chat x 20 >/dev/null; echo "before the stream: $(remaining)"
```

<!-- gate: output -->

```text
before the stream: x-ratelimit-remaining: 200
```

```bash
curl -sN localhost:18081/v1/chat/completions -H 'Content-Type: application/json' -H "Authorization: Bearer $(mkjwt streamer)" -d '{"model":"bookstore-sim","stream":true,"max_tokens":40,"messages":[{"role":"user","content":"one two three four five six seven eight nine ten"}]}' | grep -o '"usage":{[^}]*}' | tail -n 1
```

<!-- gate: output -->

```text
"usage":{"prompt_tokens":15,"completion_tokens":10,"total_tokens":25,"prompt_tokens_details":{"cached_tokens":0}
```

```bash
CHAT_AUTH=$(mkjwt streamer) chat x 20 >/dev/null; echo "after the stream and one more small request: $(remaining)"
```

<!-- gate: output -->

```text
after the stream and one more small request: x-ratelimit-remaining: 160
```

The stream's usage chunk reported 25 total tokens: 15 prompt and 10
completion. The `remaining` header on a response is the budget before that
request's own charge. The first reading, 200, comes from a small request whose
own tokens were not yet counted. The second reading, 160, comes from the next
small request, after the first small request and the stream were charged:
200 - 15 - 25 = 160. The 25 is the usage the stream reported. The 15 is what
is left by subtraction, and it matches the small request of step 16. The lab
did not print the first small request's own usage.

A stream is held open for as long as the client reads it, and how long
that can be is a timeout question. Chapter
[02.08](../02-networking/08-grpc-streaming-and-gateway-resilience.md) covers
timeouts for streams through a gateway.

#### What cluster B held, and cleanup (step 22)

Cluster B held the tenant and fallback steps, on one node. At the end of
the part the lab read what the cluster held and then deleted both
clusters. Cluster A was already gone, because the two never run together.

```bash
kubectl get pods -A --no-headers | wc -l
```

<!-- gate: output -->

```text
16
```

```bash
kubectl get pods -A -o json | jq -r '[.items[] | select(.metadata.namespace | test("^(p12-18|redis|envoy)")) | .spec.containers[].resources.requests.memory // "0Mi" | sub("Mi$"; "") | tonumber] | add | "memory requested by the Pods of the lab and its controllers: \(.) Mi"'
```

<!-- gate: output -->

```text
memory requested by the Pods of the lab and its controllers: 1088 Mi
```

The Pods in the `p12-18`, `redis` and `envoy` namespaces requested 1,088 Mi
of memory between them. The node container is the next number. It was
2.021 GiB at the end of the part, above the 1.5 GiB estimated before the run.
That is one reading taken at the end of the part, not a sampled peak, and the
sum of the two clusters never applies because they never ran together.

```bash
footprint "$CB-control-plane"
```

<!-- gate: output -->

```text
NAME                         MEM USAGE / LIMIT     CPU %
p12-18-meter-control-plane   2.021GiB / 7.134GiB   19.22%
some avg10=0.00 avg60=0.01 avg300=0.00 total=1578979355
full avg10=0.00 avg60=0.00 avg300=0.00 total=1112465946
```

Then the cleanup. The check counts the clusters left with the lab's name.
A count of 0 means both are gone.

```bash
kind get clusters | grep -c p12-18   # both clusters are gone
```

<!-- gate: output -->

```text
0
```

A fleet that runs this stack needs more than one node, and the numbers above
are for one node and no GPU. [12.19](19-planning-an-llm-serving-fleet.md)
plans a fleet, [12.17](17-serving-a-model-on-several-gpus.md) serves a model
on several GPUs and [12.20](20-bringing-a-gpu-node-into-service.md) brings a
GPU node into service.

## Cited, not run

The lab runs the steps above and no more. Each item below is named in the
chapter and was not run. It says what the item is, why it was left out and
where to read about it, so treat each as a pointer to a source and not as a
tested result.

- **Argo Rollouts v1.11.0 with the Gateway API traffic-router plugin.** Argo
  Rollouts v1.11.0 ([release][argo-rollouts]) was published on 2026-12-09, and
  the plugin v0.18.0 ([plugin][rollouts-plugin]) on 2026-11-18. Together they
  move weights between a stable and a canary Service and can run the gate as
  an analysis. The source was read and nothing was installed or tried. The
  plugin matches HTTPRoute backendRefs by name only and never checks the
  kind ([`httproute.go`][rollouts-plugin-src], lines 36 to 48, at v0.18.0).
  Rollouts retargets the stable and canary Services at ReplicaSets of one
  Rollout, by changing the `rollouts-pod-template-hash` label in their
  selectors ([`rollout/service.go`][rollouts-svc], v1.11.0), and an
  InferencePool has a fixed selector of its own that cannot follow it.
  Whether a later version handles this was not tried.
- **Envoy AI Gateway in front of an InferencePool.** The v1.3.0 tree
  documents InferencePool backends on an `AIGatewayRoute`
  ([guide][eai-inf-route]) and on an `HTTPRoute` ([guide][eai-inf-http]), so
  one gateway could serve both parts. The lab did not install or try either
  form. Part A reuses the Istio install from [12.15][c15], and Part B meters
  tokens in front of simulator backends.
- **QuotaPolicy.** A token budget scoped to a backend and a model in Envoy AI
  Gateway ([quota policy][quota-policy]). It needs Redis and a dedicated rate
  limit service on the controller's xDS server, which the Helm chart does not
  deploy, and by default its checks fail open when that service is absent
  (`controller.quotaRateLimitFailureModeDeny` is false). The lab meters with
  the usage-based rate limit instead.
- **LiteLLM budgets and Kong AI Rate Limiting Advanced.** Both meter tokens,
  and neither was run. LiteLLM meters tokens per key, user and team
  ([types][litellm-types], [chart][litellm-chart]). Kong's plugin is part of
  its Enterprise offering only, and the `kong-ai-gateway` chart needs a Konnect
  control plane ([plugin][kong-plugin], [chart][kong-chart]). The comparison
  table below is read from those sources and from the Envoy AI Gateway
  documents the lab used.
- **Real vLLM behaviour.** How a vLLM server aborts a request when a client
  disconnects, how it answers SIGTERM while a stream is open, and how it evicts
  LoRA adapters under `max-loras`, along with the
  `VLLM_ALLOW_RUNTIME_LORA_UPDATING` setting for runtime updates. The simulator
  stands in, and its own documents say what it does ([metrics][sim-metrics]).
  vLLM's [LoRA documentation][vllm-lora] describes the load and unload
  endpoints and that variable. No real vLLM server was called.
- **A golden-prompt scorer and any measure of model quality.** Step 9 runs the
  method over canned simulator output. A scorer grades the answers of a real
  model, and this lab has none.
  [12.27](27-a-model-release-controller.md) builds and runs one.
- **Signed adapters and provenance.** The lab pins adapter files by SHA-256
  and nothing more. Signing, signers and what they prove are
  [12.09][c09]'s subject.
- **`max_completion_tokens` bypass of the cap.** The lab capped `max_tokens`
  only. The simulator and vLLM read `max_completion_tokens` first (step 18),
  and no request in the lab sent it.
- **The rate limit service or Redis down, slow or restarted.** Envoy Gateway's
  `rateLimit.failClosed` is false by default and the timeout is 20 ms
  ([`envoygateway_types.go` at v1.10.1][eg-types]), so the metered path would
  fail open, and the lab's Redis keeps no data across a restart. The lab
  never stopped either.
- **A non-streamed request whose client disconnects.** The simulator's
  documents say it runs to completion ([metrics][sim-metrics]). The lab
  showed streams only.
- **Engine default changes, and inter-token latency as a gate input.** An
  upgrade can change defaults that no metric-name check sees, and the gate
  does not read inter-token latency. [12.13][c13]'s SLIs name it.
- **A real provider for fallback.** The fallback pool is a second simulator.
  Envoy AI Gateway expresses fallback as a priority on each backendRef and a
  retry policy ([provider fallback][fallback]), and the lab used that form
  with no real provider behind it.
- **The cause of the 18,333 ms p95 on mirrored traffic.** A queue behind
  `--max-num-seqs 4` is the likely cause. The script did not read
  `vllm:num_requests_waiting`, so the chapter does not show it.

### LiteLLM, Kong AI Gateway and Envoy AI Gateway

| | Meters | Limits live in | Packaging |
|---|---|---|---|
| LiteLLM | tokens, requests, budget | key, user, team | Helm chart; bring your own PostgreSQL |
| Kong AI Gateway | tokens or cost | plugin, per window | Enterprise plugin; `kong-ai-gateway` chart is Konnect-only |
| Envoy AI Gateway | input, output, total | route policy, Redis | Helm, Redis |

Read from the sources linked above on 2026-12-16 (LiteLLM main at commit
`69f3fa76`, `kong-ai-gateway` chart 0.4.1).

LiteLLM sets `max_budget` with a `budget_duration` such as `1d`, and
`tpm_limit` and `rpm_limit`, per key, user, team or budget id. Its Helm chart
ships no database, so you point its writer at your own PostgreSQL. Kong's AI
Rate Limiting Advanced plugin counts `total_tokens`, `prompt_tokens`,
`completion_tokens` or `cost` per `window_size`, with counters kept locally,
in the cluster or in Redis. Envoy AI Gateway's `llmRequestCosts` take
`InputToken`, `CachedInputToken`, `OutputToken`, `TotalToken` or a CEL
expression, and its limits are Envoy Gateway rate limit rules backed by
Redis.

The version pair needs one more note. Envoy AI Gateway v1.3.0 on Envoy Gateway
v1.10.1 is not a combination the project's compatibility table lists, and the
lab run is the only evidence given here that it works.

## How it works under the hood

This part explains the mechanisms behind the lab's numbers and names the
object that does the work at each point.

**A weighted route across two pools.** An HTTPRoute rule can list several
backendRefs, each with a weight. The lab's rule lists two InferencePools,
`pool-v1` and `pool-v2`, and the weights set the split. The gateway chooses a
pool by weight and does not choose a replica. Each pool has its own endpoint
picker, which chooses a replica inside the pool. Istio 1.32.1 turns a rule
with several pool backends into one weighted route and puts an ext_proc
override on each weighted cluster. Its source says "each pool's share has to
be scored by that pool's own picker" ([route conversion][istio-route]). So the
weight picks the pool, and the pool's picker picks the replica.

**What the gate reads.** The `gate` function takes two snapshots of the TTFT
histogram of a version's Pods, one before it sends requests and one after, and
works on the difference, so earlier traffic does not count. It reads the 5xx
share from the mesh's `istio_requests_total`, which carries
`destination_workload` and `response_code`, so a version's errors are counted
at the gateway and not by the version itself. The number of measured requests
is the growth of the histogram's `+Inf` bucket, which counts every request
that produced a first token. That is why step 10's faulty run shows 23
measured requests against 36 answers. With 29 measured requests the p95 rests
on a small sample, and the 15-request minimum only keeps it from resting on
fewer.

**How a mirror is handled.** A `RequestMirror` filter sends a copy of each
request to another backend. The Gateway API guide says "responses from this
backend MUST be ignored by the Gateway" ([mirroring guide][r1]). The copy is
set with `percent`, or with `fraction` (a numerator over a denominator that
defaults to 100), and only one of them may be set. With neither, every request
is copied ([v1.7.0 CRDs][r2]). Istio 1.32.1 builds the mirror's destination
with the same function it uses for route backends, so a mirror to an
InferencePool resolves like a route to one ([conversion][r3]).

Step 8 showed the route accepted, 40 copies counted on v2 and 0 scoring lines
added to the log of pool-v2's picker. The lab states that as an observation
and gives no reason for it.

**How p95 comes from buckets.** The histogram `vllm:time_to_first_token_seconds`
is cumulative: each bucket counts the requests at or below its upper bound
`le`, and the `+Inf` bucket counts them all. No percentile is stored. The
function takes the rank of the 95th percentile in the difference of two
snapshots, finds the bucket that holds it, and interpolates linearly between
that bucket's two bounds. When the rank falls in `+Inf` it returns the last
finite bound.

So every p95 in this chapter is an estimate inside one bucket. The simulator's
bounds, in seconds, run 0.001, 0.005, 0.01, 0.02, 0.04, 0.06, 0.08, 0.1, 0.25,
0.5, 0.75, 1, 2.5, 5, 7.5, 10, 20, 40, 80 and on ([source at
v1.1.0][sim-buckets]). The 99 ms of the stable version lies in the bucket
above 0.08 s, and 95 of its 100 requests put the estimate at 0.08 + 0.02 x
0.95. The 242 ms lies in the 0.1 to 0.25 s bucket, the 2,425 ms in the 1 to
2.5 s bucket, which is 1.5 s wide, and the 18,333 ms in the 10 to 20 s bucket.
Two numbers in neighbouring buckets can differ by a lot for a small difference
in speed, and a wide bucket hides a real spread. An estimate can also land
above anything that was observed: step 7 prints 2425 ms, while the slowest
whole request in that run took 1.60 s, because interpolation assumes the
requests spread evenly across the 1.5 s width and these did not. The lab's 500
ms limit is the top edge of the 0.25 to 0.5 s bucket, so any estimate inside
that bucket passes, and it is a coarse line. That is also why the lab does not
say v1.1.0 is slower than v1.0.2, although the new engine read 242 ms and the
old one 99 ms on the same configuration.

**The AI Gateway external processor.** Envoy AI Gateway keeps its logic in a
separate process. Its controller injects an `ai-gateway-extproc` container
into each Envoy proxy Pod through an admission webhook. The lab's proxy Pod
had the containers `envoy`, `shutdown-manager` and `ai-gateway-extproc`, each
pinned by digest, in a restricted namespace. The processor sees each request
and response as they pass through Envoy. For a streamed request it rewrites
the body so that `stream_options.include_usage` is true, and the usage object
is then present when the stream ends ([rewrite][rewrite]).

**Metadata keys, the Global Rate Limit API and Redis.** A route's
`llmRequestCosts` names the counts to record. The processor reads the usage
object of an OpenAI-schema response and writes each named count into a
metadata key, here `llm_total_token` in the `io.envoy.ai_gateway` namespace.
The policy's rule reads that key as the response cost. Envoy Gateway's Global
Rate Limit API keeps the counters in Redis, which is set at install time with
`config.envoyGateway.rateLimit.backend.redis.url`. The request cost is the
number 0, so only token counts add to the budget, and the rule is keyed by a
client selector such as the `x-tenant-id` header and the model header
`x-ai-eg-model` ([usage-based rate limiting][ratelimit],
[global rate limit][grl]).

**Check before, charge after.** Before a request goes upstream, the gateway
checks the counter and answers 429 only when the usage already charged is over
the limit. When the response ends it charges the usage the response reports.
So the request that crosses the limit is served, and the next one is refused.
In step 17 the writer's first large request was served and the three after it
were refused, while the reader, a different key, kept being served. The
`w=60` in `x-ratelimit-limit: 200, 200;w=60` is the rule's 60-second window.

**Why the usage field is the meter.** A request count says nothing about load,
because one request can be a short question or a long generation. A count
taken from the prompt before the call misses the output tokens, which exist
only after the call. The `usage` object is what the server reports for the
tokens it processed, so the meter follows what the model did and not what the
client asked for. On a stream the usage arrives at the end, so the cost is
known only then. The remaining header on a response is the budget before that
request's own charge. In step 21 the first small request's response read 200,
before its own tokens were counted. The stream's usage chunk said 25 tokens,
and the response to the second small request read 160, so 160 = 200 - 15 (the
first small request, the same cost as the one in step 16, by subtraction) - 25
(the stream). An admitted stream is not cut when it passes the limit, and only
the next request is refused.

One caveat covers every number here. The simulator counts prompt tokens its
own way and not with a real tokenizer, so the counts show how the meter works
and not what a real model would bill.

## Production notes

> **In production:** Gate on more than TTFT. The lab's gate reads four
> things before it passes a version: the TTFT p95, the 5xx share, a count of
> measured requests (at least 15) and the presence of four series. Add
> inter-token latency, the queue (`vllm:num_requests_waiting`) and an error
> rate per status code, and add a quality score from an eval set. The
> golden-prompt check in the lab shows the method and nothing about quality.
> Read [12.13][c1213] for the SLIs these stand for.

> **In production:** Set the canary share and its duration against GPU cost.
> Every percent of traffic on the canary runs on GPUs you pay for, and a long
> canary holds a second pool up for as long as it runs. The lab uses 10
> percent for 300 requests and then 50 percent for 120. Those are lab numbers,
> not a rule. [12.19](19-planning-an-llm-serving-fleet.md) plans a fleet, and
> its sizing is where the cost of a second pool belongs.

> **In production:** Mirroring doubles the load on the shadow pool, and it
> copies prompts. Every copy is a second inference, and it carries the prompt
> to a version you have not approved. Decide where those prompts may go and
> how long they are kept. [12.09][c09] keeps request logging off and checks
> that a prompt stays out of the logs, and a shadow pool needs the same
> decision.

> **In production:** Adapters and GPU memory are untested here. The lab loads
> adapters into a simulator. It shows routing and the digest pin, not how much
> GPU memory an adapter takes or what a full adapter cache does to a batch.
> Measure both on your own hardware before adapters are part of a release.

> **In production:** Pin engine images by digest, and read the release notes
> for metric renames. A renamed metric makes a gate read nothing, and the lab
> shows the gate refusing on a name the engine no longer exports. An earlier
> check outside the recording, which ran both simulator images, found that
> v1.1.0 added three series names to those v1.0.2 exports and renamed none.
> Read the notes for each release anyway.

> **In production:** Set the grace period against the longest generation and
> against node drain. The kubelet counts the grace period from before the
> `preStop` hook and sends SIGKILL when it ends, so a stream still running then
> is cut. The lab shows both sides: 2 seconds cut the stream and 20 seconds let
> it finish. [12.20](20-bringing-a-gpu-node-into-service.md) covers bringing a
> node into service.

> **In production:** Tokens per minute is not a spend budget. The gateway
> counts tokens, and a token costs a different amount on each model and each
> provider. A limit of 200 tokens a minute caps usage and says nothing about
> the bill. Keep a spend budget as a separate control that multiplies tokens by
> the price of the model that served them.

> **In production:** A gateway outage is a service outage. The lab runs one
> gateway Pod, so losing it stops every tenant at once. Run more than one
> replica and add a PodDisruptionBudget so a node drain cannot take them all.
> [Part A4 of 12.15][c15-a4] shows that pattern for the picker.

> **In production:** Quota checks fail open by default. The AI Gateway's quota
> policy needs a separate rate limit service, and while it is absent every
> request passes. The chart's `controller.quotaRateLimitFailureModeDeny` is
> `false` by default. Check that the service runs, and alert when it stops,
> before you count on a quota.

> **In production:** The usage-based limit fails open too, and its budgets live
> in Redis memory. When the rate limit service or Redis is down or slow
> (`rateLimit.failClosed` defaults to false, and the timeout to 20 ms; see
> [`envoygateway_types.go` at v1.10.1][eg-types]), requests pass uncounted. The
> lab's Redis keeps nothing across a restart, so every tenant's budget resets.
> Decide `failClosed` (it returns 500) against availability, and alert on the
> rate limit Pod and on Redis. This was not run.

> **In production:** Take the tenant from an issuer, never from a header the
> client sends. Put the tenant in a signed token and let the gateway copy the
> claim into the header the limit reads, as the lab's `SecurityPolicy` does. A
> request with no token then gets 401. The claim is only as good as the issuer
> that signs it.

## Quick Reference

Commands. The commands below are plain `kubectl` and need no helpers.

```bash
kubectl get inferencepool -n p12-18-pool
kubectl get httproute inference -n p12-18-pool \
  -o jsonpath='{range .spec.rules[0].backendRefs[*]}{.name} weight={.weight}{"\n"}{end}'
kubectl patch httproute inference -n p12-18-pool --type=json -p \
  '[{"op":"replace","path":"/spec/rules/0/backendRefs/0/weight","value":100},{"op":"replace","path":"/spec/rules/0/backendRefs/1/weight","value":0}]'
kubectl get --raw "/api/v1/namespaces/p12-18-pool/pods/POD:8000/proxy/metrics"
```

The last command reads a Pod's metrics through the API server, as the script
does ([API server proxy URLs][proxy]). Setting both weights back, as the
patch does, is the whole rollback.

The route of step 4, a weighted split between two InferencePools:

```yaml
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: inference
  namespace: p12-18-pool
spec:
  parentRefs:
    - group: gateway.networking.k8s.io
      kind: Gateway
      name: gateway
      namespace: p12-18-igw
      sectionName: http
  rules:
    - matches:
        - path:
            type: PathPrefix
            value: /v1
      backendRefs:
        - group: inference.networking.k8s.io
          kind: InferencePool
          name: pool-v1
          weight: 100
        - group: inference.networking.k8s.io
          kind: InferencePool
          name: pool-v2
          weight: 0
      timeouts:
        request: 120s
```

The route of step 8. It keeps pool-v1 as the only backend and mirrors every
request to pool-v2, whose answers the gateway ignores:

```yaml
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: inference
  namespace: p12-18-pool
spec:
  parentRefs:
    - group: gateway.networking.k8s.io
      kind: Gateway
      name: gateway
      namespace: p12-18-igw
      sectionName: http
  rules:
    - matches:
        - path:
            type: PathPrefix
            value: /v1
      filters:
        - type: RequestMirror
          requestMirror:
            backendRef:
              group: inference.networking.k8s.io
              kind: InferencePool
              name: pool-v2
      backendRefs:
        - group: inference.networking.k8s.io
          kind: InferencePool
          name: pool-v1
      timeouts:
        request: 120s
```

The token limit of step 16. One policy on the route holds the limit and the
retry. It keys on `x-tenant-id`, which the `SecurityPolicy` shown after it
fills from a checked token (step 19), and the cost of a response is its total
token count:

```yaml
apiVersion: gateway.envoyproxy.io/v1alpha1
kind: BackendTrafficPolicy
metadata:
  name: chat-policy
  namespace: p12-18-meter
spec:
  targetRefs:
    - group: gateway.networking.k8s.io
      kind: HTTPRoute
      name: chat
  rateLimit:
    type: Global
    global:
      rules:
        - clientSelectors:
            - headers:
                - name: x-tenant-id
                  type: Distinct
          limit:
            requests: 200
            unit: Minute
          cost:
            request:
              from: Number
              number: 0
            response:
              from: Metadata
              metadata:
                namespace: io.envoy.ai_gateway
                key: llm_total_token
  retry:
    numAttemptsPerPriority: 1
    numRetries: 3
    perRetry:
      backOff:
        baseInterval: 100ms
        maxInterval: 1s
      timeout: 10s
    retryOn:
      httpStatusCodes: [500, 503]
      triggers: [connect-failure, retriable-status-codes]
```

The `SecurityPolicy` that protects that limit. Without it, `x-tenant-id` is
whatever the client sends, and the policy above can be spent by anyone who
names someone else. The lab's key set is a ConfigMap it minted itself. In a
real deployment, point the provider at the issuer's JWKS URL:

```yaml
apiVersion: gateway.envoyproxy.io/v1alpha1
kind: SecurityPolicy
metadata:
  name: tenant-jwt
  namespace: p12-18-meter
spec:
  targetRefs:
    - group: gateway.networking.k8s.io
      kind: HTTPRoute
      name: chat
  jwt:
    providers:
      - name: lab
        issuer: https://tenants.lab.invalid
        recomputeRoute: true
        claimToHeaders:
          - claim: tenant
            header: x-tenant-id
        localJWKS:
          type: ValueRef
          valueRef:
            group: ""
            kind: ConfigMap
            name: tenant-jwks
```

A model version at the baseline: the Deployment of v2 as the script renders it
for the new engine, in a namespace labelled `restricted`. The image is pinned
by digest, with its tag in a comment. Its `terminationGracePeriodSeconds` is
10, a value the lab did not test: the drain runs of step 12 used 2 and 20
seconds through `kubectl delete --grace-period`, which overrides it. Set it
against your longest generation:

```yaml
apiVersion: v1
kind: ServiceAccount
metadata:
  name: model-v2
  namespace: p12-18-pool
automountServiceAccountToken: false
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: model-v2
  namespace: p12-18-pool
  labels:
    app: model
    version: v2
spec:
  replicas: 1
  selector:
    matchLabels:
      app: model
      version: v2
  template:
    metadata:
      labels:
        app: model
        version: v2
    spec:
      serviceAccountName: model-v2
      automountServiceAccountToken: false
      terminationGracePeriodSeconds: 10
      securityContext:
        runAsNonRoot: true
        runAsUser: 65532
        runAsGroup: 65532
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: sim
          # llm-d-inference-sim v1.1.0
          image: ghcr.io/llm-d/llm-d-inference-sim@sha256:d7d53cae99338eee030d79dd511ad1874916e0700d14b9860c39c7dfe7c7f617
          args:
            - --model
            - bookstore-sim
            - --mode
            - echo
            - --port
            - "8000"
            - --max-num-seqs
            - "4"
            - --time-to-first-token
            - 100ms
            - --inter-token-latency
            - 20ms
            - --max-loras
            - "1"
            - --max-cpu-loras
            - "2"
            - --lora-modules
            - '{"name":"base-warm","path":"/adapters/base-warm","base_model_name":"bookstore-sim"}'
          ports:
            - name: http
              containerPort: 8000
          readinessProbe:
            httpGet:
              path: /health
              port: http
            periodSeconds: 2
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          resources:
            requests:
              cpu: 20m
              memory: 32Mi
            limits:
              memory: 128Mi
          volumeMounts:
            - name: tmp
              mountPath: /tmp
      volumes:
        - name: tmp
          emptyDir: {}
```

Checklist for a release of a metered LLM service:

- [ ] Your gate checks TTFT p95, inter-token latency, queue depth, 5xx rate and
      a quality score, and it fails on too few samples.
- [ ] The canary share and duration are set against the cost of the canary
      pool.
- [ ] Mirrored traffic has a decision on data handling and on the extra load
      it puts on the shadow pool.
- [ ] Engine images and adapter files are pinned by digest, and the release
      notes are read for metric renames.
- [ ] The grace period covers the longest generation and the node drain.
- [ ] The gateway runs more than one replica with a PodDisruptionBudget.
- [ ] Quota checks have their service running, and an alert fires when it
      stops.
- [ ] The tenant comes from a verified token claim, and the client cannot set
      the header that the meter reads.
- [ ] The spend budget is a separate control from the token limit.

## Test your understanding

1. Security. The meter keys on `x-tenant-id`. Why can the client not be
   trusted to set that header, and what does the gateway use instead?

    <details><summary>Answer</summary>

    The client writes the header, so any client can name any tenant. In the
    lab one client named the victim's tenant in the header, and the victim's
    next request got 429 (step 19). The fix is to take the tenant from a
    verified token: the `SecurityPolicy` checks the token and writes its claim
    into the header over whatever the client sent. A request with no token gets
    401, and a token for one tenant with a header naming another is charged to
    the token's tenant.

    </details>

2. Security. The adapter files are pinned by a list of SHA-256 digests. Why is
   that list not provenance?

    <details><summary>Answer</summary>

    A digest list says which bytes were pinned. It does not say who made them
    or that the maker was trusted. The list has no signer, so whoever writes it
    can pin a tampered file as easily as a good one. A signature from a known
    key ties the bytes to a signer, which is what
    [12.09](09-securing-llm-serving-and-model-supply-chain.md) builds with
    signed model directories.

    </details>

3. Two lines from the recording:

    ```text
    stable v1 TTFT p95: 99 ms
    v2: 29 requests measured, TTFT p95 2425 ms (limit 500), 5xx 0 of 29 (limit 2%)
    ```

    Which line is a baseline and which is a gate result? What did the gate do,
    and what decided it?

    <details><summary>Answer</summary>

    The first line is the stable version's baseline and decides nothing. The
    second is the gate's reading of the canary: its p95 of 2425 ms is over the
    500 ms limit, so the gate failed it and the release rolled back to weights
    of 100 and 0. The 2425 ms is an interpolation inside a 1.5 s wide bucket.
    The slowest whole request in that run took 1.60 s, so the real p95 is
    lower, near the configured 1.5 s, and still about three times the limit.
    The gate compares a version with a fixed limit and not with the other
    version. The 5xx share was 0, so the failure came from latency alone, and a
    gate that checked errors only would have passed v2.

    </details>

4. Step 8 reports 18333 ms for v2's first-token p95 on mirrored traffic, and
   step 7 reports 2425 ms at a 10 percent split. Is v2 about 7.6 times worse
   under mirroring?

    <details><summary>Answer</summary>

    No. The two numbers do not measure the same load. The mirror copied every
    request to one replica with `--max-num-seqs 4`, and the split sent it 29
    measured requests. The configured first token is 1,500 ms, so most of the
    18 seconds was spent somewhere else, and a queue is the likely cause. The
    lab did not read `vllm:num_requests_waiting`, so the cause is not shown. A
    slowdown factor needs the same load on both runs. Both are also estimates
    inside wide histogram buckets.

    </details>

5. Grace-period arithmetic. A Pod sets `terminationGracePeriodSeconds` to 20
   and runs a `preStop` sleep of 5 seconds. How long does the container have
   after SIGTERM, and what happens to a stream that needs 16 seconds after
   SIGTERM?

    <details><summary>Answer</summary>

    The grace period counts from before the `preStop` hook. The sleep uses 5 of
    the 20 seconds, so SIGTERM arrives at 5 seconds and SIGKILL at 20, which
    leaves 15 seconds. A stream that needs 16 seconds is cut one second short.
    The lab's own numbers show a cut at a shorter grace: 2 seconds ended the
    stream at 210 chunks, and 20 seconds let all 452 chunks and `[DONE]`
    through.

    </details>

6. Step 18 sets `max_tokens` to 20 for one tenant. That tenant asked for 5
   tokens and the usage line reads `"completion_tokens":20`. What does that
   tell you about the cap, and what would a clamp have returned?

    <details><summary>Answer</summary>

    The cap sets the value. It does not take the lower of the client's number
    and its own. A clamp would have returned at most 5 completion tokens. A set
    is simple to reason about, but it can give a client more output than it
    asked for, so check `finish_reason` and the usage on responses. The cap
    also covers `max_tokens` only. An engine reads `max_completion_tokens`
    first, so a client that sends it passes the cap unless the policy sets or
    removes that field too.

    </details>

7. Security. A QuotaPolicy is in place, but its rate limit service was never
   installed. What does a request from an over-quota tenant receive, and why
   is that a gap?

    <details><summary>Answer</summary>

    The request is allowed through. By default the quota check fails open when
    the rate limit service is absent, so the policy looks installed and limits
    nothing. A limit that fails open needs an alert on its service, so that a
    missing service shows up before a tenant uses the quota.

    </details>

## Further reading

- [Gateway API: HTTP request mirroring][r1]. The guide for `RequestMirror`,
  including the rule that the mirror's responses are ignored.
- [Envoy AI Gateway: usage-based rate limiting][ratelimit]. The v1.3.0 page
  for token costs and the Redis backend.
- [llm-d-inference-sim: configuration][r7]. The simulator's flags, including
  the LoRA limits this chapter does not test.
- [Kubernetes: Pod termination][r14]. The grace period, the `preStop` hook and
  the SIGKILL at the end.
- Alec Warner and Štěpán Davidovič, "Canarying Releases", chapter 16 of
  Betsy Beyer et al., eds., *The Site Reliability Workbook*, O'Reilly, 2018
  ([online][sre-canary]).

[argo-rollouts]: https://github.com/argoproj/argo-rollouts/releases/tag/v1.11.0
[c09]: 09-securing-llm-serving-and-model-supply-chain.md
[c1213]: 13-operating-an-inference-engine.md#inference-slis
[c13]: 13-operating-an-inference-engine.md
[c15]: 15-inference-routing-and-multi-host-serving.md#hands-on-with-the-bookstore
[c15-a4]: 15-inference-routing-and-multi-host-serving.md#part-a4-two-pickers-and-a-poddisruptionbudget
[d1307]: ../13-grand-capstone-bookstore-platform/07-edge-gateway-waf-rate-limiting.md
[d208]: ../02-networking/08-grpc-streaming-and-gateway-resilience.md
[d705]: ../07-delivery/05-progressive-delivery.md
[eai]: https://github.com/envoyproxy/ai-gateway/releases/tag/v1.3.0
[eai-inf-route]: https://github.com/envoyproxy/ai-gateway/blob/v1.3.0/site/docs/capabilities/inference/aigatewayroute-inferencepool.md
[eai-inf-http]: https://github.com/envoyproxy/ai-gateway/blob/v1.3.0/site/docs/capabilities/inference/httproute-inferencepool.md
[eg]: https://github.com/envoyproxy/gateway/releases/tag/v1.10.1
[evidence]: ../examples/security-lab/evidence/12-18.txt
[fallback]: https://github.com/envoyproxy/ai-gateway/blob/v1.3.0/site/docs/capabilities/traffic/provider-fallback.md
[grl]: https://gateway.envoyproxy.io/docs/tasks/traffic/global-rate-limit/
[gwapi]: https://github.com/kubernetes-sigs/gateway-api/releases/tag/v1.7.0
[istio-route]: https://github.com/istio/istio/blob/1.32.1/pilot/pkg/networking/core/route/route.go
[jwt]: https://gateway.envoyproxy.io/docs/tasks/security/jwt-authentication/
[kong-chart]: https://github.com/Kong/charts/tree/main/charts/kong-ai-gateway
[kong-plugin]: https://developer.konghq.com/plugins/ai-rate-limiting-advanced/
[litellm-chart]: https://github.com/BerriAI/litellm/tree/main/litellm/deploy/helm/litellm
[litellm-types]: https://github.com/BerriAI/litellm/blob/main/litellm/proxy/_types.py
[proxy]: https://kubernetes.io/docs/tasks/access-application-cluster/access-cluster-services/#manually-constructing-apiserver-proxy-urls
[quota-policy]: https://github.com/envoyproxy/ai-gateway/blob/v1.3.0/site/docs/capabilities/traffic/quota-policy.md
[r1]: https://gateway-api.sigs.k8s.io/guides/http-request-mirroring/
[r10]: 09-securing-llm-serving-and-model-supply-chain.md
[r11]: ../02-networking/08-grpc-streaming-and-gateway-resilience.md
[r12]: 15-inference-routing-and-multi-host-serving.md#part-a5-model-servers-rolled-and-deleted-under-traffic
[r13]: https://github.com/llm-d/llm-d-inference-sim/blob/v1.1.0/docs/metrics.md
[r14]: https://kubernetes.io/docs/concepts/workloads/pods/pod-termination/
[r2]: https://github.com/kubernetes-sigs/gateway-api/releases/tag/v1.7.0
[r3]: https://github.com/istio/istio/blob/1.32.1/pilot/pkg/config/kube/gateway/conversion.go
[r4]: https://github.com/llm-d/llm-d-inference-sim/releases
[r5]: 13-operating-an-inference-engine.md#names-that-changed
[r6]: https://github.com/llm-d/llm-d-inference-sim/blob/v1.1.0/docs/api.md
[r7]: https://github.com/llm-d/llm-d-inference-sim/blob/v1.1.0/docs/configuration.md
[r8]: https://docs.vllm.ai/en/latest/features/lora/
[r9]: 06-model-serving-and-inference.md#a-lora-adapter-keeps-its-requests-on-one-replica
[ratelimit]: https://github.com/envoyproxy/ai-gateway/blob/v1.3.0/site/docs/capabilities/traffic/usage-based-ratelimiting.md
[redis]: https://github.com/envoyproxy/ai-gateway/blob/v1.3.0/examples/token_ratelimit/redis.yaml
[ref1]: ../13-grand-capstone-bookstore-platform/07-edge-gateway-waf-rate-limiting.md
[ref2]: ../02-networking/08-grpc-streaming-and-gateway-resilience.md
[ref3]: https://github.com/envoyproxy/ai-gateway/releases/tag/v1.3.0
[ref4]: https://github.com/envoyproxy/gateway/releases/tag/v1.10.1
[ref5]: https://github.com/envoyproxy/ai-gateway/blob/v1.3.0/go.mod
[ref6]: https://github.com/envoyproxy/ai-gateway/blob/v1.3.0/site/docs/compatibility.md
[ref7]: https://github.com/envoyproxy/ai-gateway/blob/v1.3.0/site/docs/capabilities/traffic/usage-based-ratelimiting.md
[ref8]: https://github.com/envoyproxy/ai-gateway/blob/v1.3.0/site/docs/capabilities/traffic/header-body-mutations.md
[sim-request]: https://github.com/llm-d/llm-d-inference-sim/blob/v1.1.0/pkg/api/request.go
[vllm-protocol]: https://github.com/vllm-project/vllm/blob/main/vllm/entrypoints/openai/chat_completion/protocol.py
[eg-types]: https://github.com/envoyproxy/gateway/blob/v1.10.1/api/v1alpha1/envoygateway_types.go
[rewrite]: https://github.com/envoyproxy/ai-gateway/blob/v1.3.0/internal/endpointspec/endpointspec.go
[rollouts-plugin]: https://github.com/argoproj-labs/rollouts-plugin-trafficrouter-gatewayapi
[rollouts-plugin-src]: https://github.com/argoproj-labs/rollouts-plugin-trafficrouter-gatewayapi/blob/v0.18.0/pkg/plugin/httproute.go
[rollouts-svc]: https://github.com/argoproj/argo-rollouts/blob/v1.11.0/rollout/service.go
[script]: ../examples/security-lab/labs/12-18.sh
[sim]: https://github.com/llm-d/llm-d-inference-sim/releases
[sim-buckets]: https://github.com/llm-d/llm-d-inference-sim/blob/v1.1.0/pkg/common/utils.go
[sim-metrics]: https://github.com/llm-d/llm-d-inference-sim/blob/v1.1.0/docs/metrics.md
[sre-canary]: https://sre.google/workbook/canarying-releases/
[vllm-lora]: https://docs.vllm.ai/en/latest/features/lora/
