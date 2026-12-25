# Inference routing under load and multi-host serving

> A plain Service spreads connections without looking at what each model
> server is holding. This chapter covers the picker that chooses by
> queue and cache, what happens to traffic when the picker fails, and how a
> model that needs several Pods is run as one unit.

**Estimated time:** ~60 min read · ~10 min hands-on (the lab is scripted; the
script took 10 minutes on a runner)

**Prerequisites:**

- [12.06](06-model-serving-and-inference.md): the inference pool and the
  picker install, whose section 7 this chapter builds on
- [02.05](../02-networking/05-gateway-api.md): Gateway API routes
- [01.01](../01-core-workloads/01-pods.md#baseline): the baseline fields
- [05.02](../05-security/02-pod-security.md): Pod Security and the
  `restricted` level

**You'll know after this:**

- say why a plain Service is the wrong balancer for an LLM server, and what
  the picker scores instead
- set an InferenceObjective priority and say which requests are refused first
  under saturation, and what the lab's setup does not do with a positive
  priority
- read per-replica prefix-cache counters and say what the prefix scorer
  changed, and what the lab cannot show about a real engine
- say what `FailOpen` and `FailClose` do to traffic when the picker is down,
  and check the gateway's own configuration after you change the mode
- read what happens to traffic when a picker replica or a model server is
  deleted under load
- describe a multi-host replica as one group, and name what restarts together

<!-- tags: inference, llm-serving, gateway-api, load-balancing, priority, leaderworkerset, multi-host, security -->

## Why this exists

A Kubernetes Service balances connections. In iptables and nftables mode,
kube-proxy picks a backend at random, and only IPVS mode offers round robin
([12.06][ref-1206-why] has the detail). That is fine when every request costs
about the same and every backend can take the next one. An LLM server breaks
both assumptions. A request holds a slot and memory on the server for as long
as it generates tokens. The server also keeps a cache of prompt prefixes, so
a request whose prompt starts the same way as an earlier one is cheaper on
the server that already holds that prefix. A plain Service knows none of
this. It sends the next connection to a backend whether that Pod's queue is
empty or full, and whether it holds the prefix or not.

[12.06][ref-1206] installs the picker and shows its three results in
section 7: the requests spread across replicas, the queue is avoided, and
LoRA adapters find the replica that already has them. Its section on
[why a Service balances LLM replicas badly][ref-1206-why] explains the Service
behaviour in prose, without numbers. The numbers in 12.06 are on the picker
side, in its subsection "The picker spreads requests": the spread across
replicas, and the queued replica that received none of ten requests. This
chapter's plain-Service numbers are the cache counters in step 10. This
chapter does not repeat 12.06's results. It
covers the parts that a platform team has to decide before traffic arrives.
Those are who is refused when the pool is full, what a picker outage does to
the traffic, and how a model that does not fit in one host is run.

[12.26](26-an-llm-gateway-in-go.md) writes a small gateway in Go by hand, to
show what the program in front of the model servers has to get right.

Each of these is also a security question. Priority decides which tenant is
refused first, so it is a policy with a victim. A fail mode
decides whether a broken component is a slow path or an outage. A group
decides what a single failure takes down with it. The controls are plain
Kubernetes fields and the baseline from
[01.01](../01-core-workloads/01-pods.md#baseline), and nothing here needs a
GPU or a privileged Pod.

Retries make overload worse. A client that retries a refused request adds
load to a pool that has just refused it, and that can turn a short spike into
a retry storm.
[02.08](../02-networking/08-grpc-streaming-and-gateway-resilience.md)
covers the retry storm and the stream timers that bound a long answer, and it
links back to this chapter. Read it before you set client retry limits.

The engine's own metrics, which show its saturation, are covered in chapter
[12.13](13-operating-an-inference-engine.md). They do not include the
picker's. Read the picker's own counters, `llm_d_epp_request_total` and
`llm_d_epp_request_error_total`, which the lab reads in its saturation step.
Check them before you change a threshold.

Start from a known baseline. [01.01](../01-core-workloads/01-pods.md#baseline)
explains the fields every workload here carries, and
[05.02](../05-security/02-pod-security.md) covers the `restricted` level that
enforces them. A picker, a model server and a group member all run under the
baseline, and this chapter does not loosen any field.

## Mental model

Three ideas carry the rest of the chapter.

**The picker is a scheduler for each request.** The gateway is an Istio
Gateway, which is Envoy underneath. Before it forwards a request, it calls the
endpoint picker (EPP) over Envoy's ext-proc filter. The picker scores the
model server replicas with its plugins. The chart's default profile is
queue-scorer 2, kv-cache-utilization-scorer 2 and prefix-cache-scorer 3. The
picker names the winning replica in the `x-gateway-destination-endpoint`
header, and the gateway sends the request there. The decision is made once
per request, beside the gateway. The InferencePool is the object that names
the picker and the backends. It takes the place of a Service in the HTTPRoute.

**Priority decides who is refused, and with one more switch, who waits.**
Each request names an objective in the `x-llm-d-inference-objective` header.
The InferenceObjective with that name carries a `priority`, an int32. 0 is the
value used when no objective applies. A request is sheddable when its
priority is below zero. In the lab's configuration, priority has one effect:
when the pool is saturated, a sheddable request is dropped with 429 Too Many
Requests and the response header `x-llm-d-request-dropped-reason:
rejected-saturated`. A priority of 10 and a priority of 0 behave the same
there. Neither is refused, and neither is moved ahead of anything.

Ordering by priority belongs to the picker's flow-control layer, which is off
by default at v1.1.0 and which the lab never turns on. It is enabled with
`featureGates: ["flowControl"]` ([architecture notes][arch]). Part A1 and the
"Cited, not run" section say what it adds.

Saturation is judged from queue depth and KV-cache use. The default detector
uses a queue depth threshold of 5 and a KV-cache threshold of 0.8, and a
stale endpoint counts as fully saturated unless you change that.

The priority is read from a request header that the client sets. That is
the first thing to check when you design a tenant model. Any client that can
send the header can ask for a higher priority, unless the gateway in front
of the picker checks it. This chapter does not test that check, so it does
not claim one.

**A multi-host replica is a group.** A model that is too large for one host
runs as one LeaderWorkerSet replica: a leader Pod and worker Pods that the
controller starts and tracks together. The group is the unit of three things.
Scaling adds or removes whole groups, never a single Pod. Restart follows the
group: under the default restart policy, one failed member recreates the whole
group. Rollout counts groups, so an update moves one group at a time. A group
counts as Ready only when its leader and all of its workers are Ready.

Two limits are worth stating early. The picker chooses only among the
replicas in its pool, and it cannot make a model server faster or change
what the server does with a request once the request arrives. It also does
not decide how many replicas run. Capacity is set elsewhere, so a picker
that scores well still cannot serve a pool that has no room.

Hold on to the group idea when you read the threats. Most of the new risk in
multi-host serving comes from a group that looks healthy while one of its
members is not.

## Threats and controls

The threats here belong to inference routing. The table lists the ones the
lab shows, with the control for each and the place that goes deeper.

| Threat | Control | Where it goes deeper |
|---|---|---|
| A low-priority tenant starves interactive traffic | Set `priority` on each InferenceObjective. A negative priority is sheddable, so those requests are refused with 429 when the pool saturates. The lab shows only this refusal: it does not turn on flow control, so no priority reorders a queue | The mental model above, and lab step 7 (batch and interactive requests under saturation) |
| The picker is a single point of failure | `failureMode` set to `FailOpen` or `FailClose` on purpose, two picker replicas with leader election, and a PodDisruptionBudget | Lab steps 11 to 13 (picker scaled to zero, two replicas, all-active) |
| A pool whose `failureMode` says one thing while the gateway does another | Read `failure_mode_allow` in the gateway's own configuration after every change, not the InferencePool alone | Lab step 11, and the check in Part A3 |
| A client chooses its objective by header | None in this lab. The picker reads the header from the request and this lab does not authenticate it. The control at the gateway is untested here, so this chapter claims no mechanism | Treat the header as client input. The gateway that carries it is covered in [02.05](../02-networking/05-gateway-api.md) |
| The picker's metrics path is readable by more than it needs | A ServiceAccount whose only permission is `get` on `/metrics` (step 6). The lab creates it and scrapes with its token. It does not run a refused call, so it shows the grant and not a denial | Chapter [12.13](13-operating-an-inference-engine.md) |
| The chart's default picker asks for 8 CPU and 8 GiB of memory | Set requests from measurement, with a memory limit, as [01.03](../01-core-workloads/03-resources-and-qos.md) teaches. The lab sets 100m and 256Mi, with a 512Mi limit. Do not take the chart default as a size | [01.03](../01-core-workloads/03-resources-and-qos.md) |
| The picker writes where a read-only root forbids it | The lab runs the picker at `restricted` with a read-only root. The chart cannot add an emptyDir, so the picker has no `/tmp`, and it ran | [05.02](../05-security/02-pod-security.md) |
| A group member fails and the group runs one Pod short with no alert | `restartPolicy: RecreateGroupOnPodRestart`. One failed Pod recreates the whole group, so the group does not run one member short | Lab step 21 (one member killed, and the whole group is recreated) |
| The `lws-system` and `p12-15-istio` namespaces have no NetworkPolicy | None in those namespaces. The lab script's header says the API server calls the LWS controller's webhook from an address a NetworkPolicy cannot select by label, and the lab did not test that claim. The [NetworkPolicy docs][netpol] list the selectors a rule can use (pods, namespaces and IP blocks). The `p12-15-istio` namespace holds only the mesh control plane, and the lab adds no policy there | [02.06](../02-networking/06-network-policies.md) for the policies the other namespaces get |

Before you rely on any row, check three things in your own cluster:

- the `failureMode` on the InferencePool, because the chart and the API
  default differ, and the same value in the gateway's own configuration
- the `priority` on every InferenceObjective, and which objective the
  client's header names
- the restart policy and the requests on every LeaderWorkerSet, because a
  group is only as safe as its settings

Nothing in this lab needs a GPU or a privileged Pod. The model servers are
simulators from `llm-d-inference-sim`, and the rest of the stack runs under
the baseline. The table is short on purpose. A threat that is not about
routing or groups is handled in the chapter that owns it.

## Diagrams

### Where a request waits, and who decides (Mermaid)

The request enters at the gateway. The gateway does not pick the replica
itself. It asks the picker, and the picker answers with a header. The diagram
also shows the one failure path that the fail mode controls.

```mermaid
flowchart LR
  client["Client"] -->|"request with objective header"| gw["Istio Gateway (Envoy)"]
  gw -->|"ext_proc: request headers"| epp["Picker (EPP)<br/>queue-scorer 2<br/>kv-cache-utilization-scorer 2<br/>prefix-cache-scorer 3"]
  epp -->|"x-gateway-destination-endpoint"| gw
  gw -->|"forward to chosen replica"| rep["Model server replica"]
  gw -. "picker unreachable, FailOpen" .-> any["Any model server replica<br/>scoring skipped"]
  gw -. "picker unreachable, FailClose" .-> err["Error answer to the client"]
```

Read the dotted edges as the two outcomes of one failure. Under `FailOpen`,
the gateway routes to a replica without the picker's scoring. Under
`FailClose`, the request gets an error answer and no replica is chosen. The
chart sets `FailOpen` by default. The llm-d-router operations guide documents
a 10 to 30 s window after the leader dies in which no picker serves, and the
default lease duration is 15 s. In that window, `FailOpen` routes without
scoring, and `FailClose` answers with an error.

Sources for the diagram:

- [Gateway API Inference Extension][gie] (the EPP returns the endpoint in
  `x-gateway-destination-endpoint`, at v1.6.2)
- [llm-d-router operations guide][ops] (leader lease, the failure window, and
  the gateway's behaviour under `FailOpen`, at v1.1.0)
- [InferencePool API definition][ipt] (`failureMode` values `FailOpen` and
  `FailClose`, and the API default of `FailClose`)

The chart's default differs from the API default. The API default is
`FailClose`, and the llm-d-router-gateway chart sets `FailOpen`. Set the value
on purpose, and check it on the InferencePool before you rely on it.

### A model larger than one node: a group of Pods (ASCII)

A LeaderWorkerSet replica has three Pods here: a leader and two workers. The
controller starts them as one group, and it sets three environment variables
on each container: `LWS_LEADER_ADDRESS`, `LWS_GROUP_SIZE` and
`LWS_WORKER_INDEX`. A headless Service gives the group a name the Pods can use
to reach one another. The leader is index 0.

```text
  replica 0: one group, one node         replica 1: one group, one node
  +--------------------------------+     +--------------------------------+
  | node A                         |     | node B                         |
  |  StatefulSet for group 0       |     |  StatefulSet for group 1       |
  |   stub-0        leader   idx 0 |     |   stub-1        leader   idx 0 |
  |   stub-0-1      worker   idx 1 |     |   stub-1-1      worker   idx 1 |
  |   stub-0-2      worker   idx 2 |     |   stub-1-2      worker   idx 2 |
  +--------------------------------+     +--------------------------------+

  headless Service: one DNS name per group member, for the group's own traffic
  LWS_LEADER_ADDRESS  every Pod: the address of the leader in its group
  LWS_GROUP_SIZE      every Pod: 3, the leader plus two workers
  LWS_WORKER_INDEX    0 on the leader, 1 and 2 on the workers
```

The unit of scaling is the group. Adding a replica adds three Pods on a new
node, and removing one removes all three. The restart and rollout rules work
the same way, as the threat table shows. The scheduler places each group on
its own node, because the placement policy maps one replica to one topology
domain. In the lab that domain is a node, so each group of stubs sits on one
node. That checks the placement rule and is not a multi-host layout. A model
that spans nodes needs a domain that holds several nodes, such as a rack or
an accelerator slice, and this chapter does not test that layout.

The LeaderWorkerSet API and its failure handling are documented upstream.
Sources:

- [Failure handling][lws-failure] (restart policy and the group as the unit
  of restart, at v1.1.0)
- [Rollout strategy][lws-rollout] (`maxUnavailable` and `maxSurge` count
  whole groups)
- [Topology placement][lws-topology] (the one-to-one mapping between a
  replica and a topology domain)
- [LeaderWorkerSet v1.1.0 release][lws-release]

The lab's steps 19 to 22 show the group in operation: placement, scaling,
loss of one member and a rolling update by group. Read them as a record of
what the controller did, and check the group's Ready count before and after
each step.

## Hands-on with the Bookstore

**Run it with its script.** The blocks below show what
[labs/12-15.sh](../examples/security-lab/labs/12-15.sh) runs, so do not paste
them as they stand. From the root of the repository:
`bash full-guide/examples/security-lab/labs/12-15.sh`.

This lab runs the inference route on a kind cluster, then a multi-host group
on a second one. The model servers are replicas of `llm-d-inference-sim`, a
simulator that answers the chat completions API the way a model server does,
under the model name `bookstore-sim`. You send requests through a Gateway,
the InferencePool sends them on, and an endpoint picker chooses the replica.
Then you load the pool until it starts to shed traffic, send repeated prompts
three ways, take the picker away, and roll the model servers. A second
cluster runs LeaderWorkerSet with CPU stubs.

### Lab header

- **Tier A, run on a GitHub Actions runner.** The runner had 4 vCPU and about
  16 GiB of memory. This is the seventh run of the lab, and the one every
  output below comes from: [workflow run 49010893843][ref2]. The script
  ran for 10 minutes. The leak check on the transcript found nothing.
- **Script and transcript.** [`labs/12-15.sh`][ref1] runs every step below.
  Its recorded output is [`evidence/12-15.txt`][ref-evidence].
- **Versions.** kind v0.33.0 with the Kubernetes v1.37.0 node image
  `kindest/node:v1.37.0`, pinned by the digest
  `sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5`,
  kubectl v1.37.2, Helm v3.22.1, Istio 1.32.1, Gateway API v1.7.0, the
  Gateway API Inference Extension v1.6.2 CRDs, llm-d-router v1.1.0 (the
  endpoint picker and its chart), llm-d-inference-sim v1.1.0,
  LeaderWorkerSet v1.1.0 and the curl 8.16.0 image. Every download is
  checked against a SHA-256 and every image is pinned by digest.
- **Two clusters, one after the other.** Cluster A, `p12-15-route`, has one
  node and carries Part A. Cluster B, `p12-15-multihost`, has one control
  plane and two workers and carries Part B. The script deletes A before it
  makes B, and deletes both at the end. Cluster A uses the namespaces
  `p12-15-istio`, `p12-15-igw`, `p12-15-pool` and `p12-15-client`. Cluster B
  uses `lws-system` and `p12-15-lws`. Every namespace is labelled
  `restricted`, the level the baseline in [01.01][ref3] asks for.
- **Run it only against a machine you own.** The script makes its own
  kubeconfig file, so it never touches yours, and a kind node is a container
  on the machine that runs it. It refuses to run when `DOCKER_HOST` is set or
  the Docker context points at a remote engine. The two clusters run etcd with
  `unsafe-no-fsync`, which is only for a disposable cluster: never set it on
  one whose data you need.
- **Size.** The script is heavy, so it ran on a runner. No laptop run was made, so
  this chapter gives no laptop figure. Steps 16 and 23 record the footprint:
  cluster A's node used 1.157 GiB, and cluster B's three node containers used
  761.9, 190.5 and 146.2 MiB, about 1.1 GiB. Those numbers
  come from `docker stats` on a 16 GiB runner and leave out the Docker engine
  and the host, so check your own headroom before you run it. The lab holds
  about 1.2 GiB of node memory per cluster, and it was never run anywhere
  else. The lab also port-forwards to fixed localhost ports (18080, 18101 to
  18103, 19090 and 15000) and does not check that they are free. If another
  process listens on one of them, the lab's requests, and the 10-minute
  metrics token sent to 19090, go to that process. Check the ports first.
- **Where the files come from.** The script writes every file it applies.
  The chapter shows the manifests in full, one by one: the model servers and
  their policies in step 4, the objectives in step 5, the Gateway and route
  in step 6, the plain Service and client in step 10, and the group in step
  19. Three things are not reproduced: the two kind cluster files, which
  the script's `make_cluster` function builds from the repository's
  restricted-by-default cluster settings plus the etcd setting above, the
  full values file for the picker chart (the parts that matter are shown
  where they first appear), and the helper functions.
- **Helpers in the commands.** The transcript prints a few commands by the
  name of a helper that the script defines: `epp_install` (a `helm upgrade
  --install` of the picker chart from generated values), `ask` (one request
  through the gateway), `failure-mode` (shown in Part A3), `epp-pods`,
  `epp_leader`, `evict`, `failover`, `traffic_start` and `traffic_stop`,
  `epp-metrics`, `snap` and `delta` (the cache counters, shown in Part A2),
  `footprint`, `lws-pods` and `lws-uids`. A reader who runs the script has
  them. The variables `$NS_POOL`, `$NS_IGW` and `$NS_LWS` hold the namespace
  names `p12-15-pool`, `p12-15-igw` and `p12-15-lws`. The `lws-pods` and
  `lws-uids` bodies are shown in Part B.
- **Honest limits.** The model servers are simulators and the group members
  are `sleep` containers. Nothing here shows GPU memory, NCCL or a real
  engine's cache or latency. The simulator runs with `--mode echo`, which
  returns the text sent in the request ([its configuration page][sim-config]),
  so a short prompt gets a short answer. One recording is one sample, and
  the chapter says where the recordings disagree.

**What did not work the first time.** The lab took seven recordings to get
to the script below. Each fix is in the script now.

- The stub Pods in Part B run `sleep` as process 1, which ignores the TERM
  signal the kubelet sends. A deleted member lingered for the default grace
  period of 30 seconds, so the step that recreates a group read unchanged
  UIDs, and the rolling update stalled. The stub now sets
  `terminationGracePeriodSeconds: 2`. The [Pod termination][ref4] page
  describes the sequence.
- A pod-delete command passed the word `pod` and a name that was already in
  `pod/NAME` form, and failed. The rolling-update watch loop stopped before
  the second group was done. It now ends when `updatedReplicas` and
  `readyReplicas` both read 2.
- A `FailClose` patched onto the pool was not honoured by the gateway in the
  recordings that tried it. Part A3 shows what each recording did.
- The leader-failover step gave no errors in four recordings and 42 and 45
  HTTP 500s in the last two. Those are the two recordings that restarted
  istiod under `FailClose`, and the lab never re-read the gateway's mode
  afterwards. Part A4 gives the counts and the likely confound.

### The install, reused from 12.06

The tools, the kind cluster, and the Gateway API and Istio install follow
[12.06](06-model-serving-and-inference.md). This section shows what this lab
changes or adds.

Step 1 checks each binary against its pinned SHA-256 and against the project's
published checksum file. The lab prints one line per tool.

<!-- gate: output -->
```text
kind v0.33.0: sha256 aee6151561422756... matches the pin and the published file
kubectl v1.37.2: sha256 c04487523e7aa7d1... matches the pin and the published file
helm v3.22.1: sha256 896cf63684a42a72... matches the pin and the published file
```

The version check runs after that.

```bash
kind version; kubectl version --client | head -1; helm version --short
```

<!-- gate: output -->
```text
kind v0.33.0 go1.26.7 linux/amd64
Client Version: v1.37.2
v3.22.1+gd6c1a0e
```

Step 2 creates cluster A, `p12-15-route`, and reads back its node.

```bash
kind create cluster --config p12-15-route.yaml --kubeconfig "$KUBECONFIG" --wait 240s 2>&1 | grep -E 'Creating cluster|Set kubectl context'
```

<!-- gate: output -->
```text
Creating cluster "p12-15-route" ...
Set kubectl context to "kind-p12-15-route"
```

```bash
kubectl get nodes -o custom-columns=NAME:.metadata.name,VERSION:.status.nodeInfo.kubeletVersion,RUNTIME:.status.nodeInfo.containerRuntimeVersion
```

<!-- gate: output -->
```text
NAME                         VERSION   RUNTIME
p12-15-route-control-plane   v1.37.0   containerd://2.3.4
```

Step 3 downloads the CRD bundles and the two Istio charts at pinned releases.
It checks every file against its SHA-256 before anything is applied. If one
check fails, the script prints `checksum mismatch, nothing was applied` and
stops.

```bash
curl -fsSL --retry 5 --retry-all-errors -o gateway-api-v1.7.0-standard-install.yaml https://github.com/kubernetes-sigs/gateway-api/releases/download/v1.7.0/standard-install.yaml
curl -fsSL --retry 5 --retry-all-errors -o gie-v1.6.2-v1-manifests.yaml https://github.com/kubernetes-sigs/gateway-api-inference-extension/releases/download/v1.6.2/v1-manifests.yaml
curl -fsSL --retry 5 --retry-all-errors -o llm-d-router-v1.1.0-manifests.yaml https://github.com/llm-d/llm-d-router/releases/download/v1.1.0/manifests.yaml
curl -fsSL --retry 5 --retry-all-errors -o base-1.32.1.tgz https://blob.istio.io/istio-release/charts/base-1.32.1.tgz
curl -fsSL --retry 5 --retry-all-errors -o istiod-1.32.1.tgz https://blob.istio.io/istio-release/charts/istiod-1.32.1.tgz
sha256sum -c - <<'SUMS' || { echo 'checksum mismatch, nothing was applied' >&2; exit 1; }
4e2602c4cbe1afbc394d86f4ac6522e1a5263b01133bba1e40a6d1a549e753a1  gateway-api-v1.7.0-standard-install.yaml
f410dfca474608c02903087b47f1ac081706dfb6dfe7f83d00a7cc7e00c4ad0d  gie-v1.6.2-v1-manifests.yaml
e0959091420547a6cce7b883eff3480346ae58599c8f04eda48c1273c97e766e  llm-d-router-v1.1.0-manifests.yaml
0e0086f92ce212d2ec0268eaefbc79ffab0b794efe2b52fb649f4ec915814ff7  base-1.32.1.tgz
2ce2c49f69991fb6aa613fb3d1fafe573ef73ee48793d2cba1878c97c3c28ee9  istiod-1.32.1.tgz
SUMS
```

<!-- gate: output -->
```text
gateway-api-v1.7.0-standard-install.yaml: OK
gie-v1.6.2-v1-manifests.yaml: OK
llm-d-router-v1.1.0-manifests.yaml: OK
base-1.32.1.tgz: OK
istiod-1.32.1.tgz: OK
```

Each file is applied with server-side apply. The number after each apply is
the number of lines kubectl printed.

```bash
kubectl apply --server-side -f gateway-api-v1.7.0-standard-install.yaml | wc -l
```

<!-- gate: output -->
```text
12
```

```bash
kubectl apply --server-side -f gie-v1.6.2-v1-manifests.yaml | wc -l
```

<!-- gate: output -->
```text
1
```

```bash
kubectl apply --server-side -f llm-d-router-v1.1.0-manifests.yaml | wc -l
```

<!-- gate: output -->
```text
2
```

The CRD check reads the served and stored versions of the two InferencePool
and InferenceObjective definitions. The InferencePool CRD serves `v1` and
stores `v1`. The InferenceObjective CRD serves `v1` and `v1alpha2`, and stores
`v1alpha2`.

```bash
kubectl get crd inferencepools.inference.networking.k8s.io inferenceobjectives.llm-d.ai -o jsonpath='{range .items[*]}{.metadata.name}{": "}{range .spec.versions[*]}{.name}{" served="}{.served}{" storage="}{.storage}{"; "}{end}{"\n"}{end}'
```

<!-- gate: output -->
```text
inferencepools.inference.networking.k8s.io: v1 served=true storage=true; 
inferenceobjectives.llm-d.ai: v1 served=true storage=false; v1alpha2 served=true storage=true; 
```

Next the lab creates the Istio namespace at `restricted`, and installs the two
charts. The script prints the namespace level it applied.

<!-- gate: output -->
```text
namespace p12-15-istio: restricted
```

```bash
helm install istio-base base-1.32.1.tgz -n p12-15-istio --set defaultRevision=default --set global.istioNamespace=p12-15-istio -o json | jq -r '"\(.name) \(.info.status) \(.chart.metadata.name)-\(.chart.metadata.version)"'
```

<!-- gate: output -->
```text
istio-base deployed base-1.32.1
```

```bash
helm install istiod istiod-1.32.1.tgz -n p12-15-istio --wait --timeout 5m \
  --set global.istioNamespace=p12-15-istio \
  --set global.proxy.image=docker.io/istio/proxyv2@sha256:1fff279f1949f8739496a194dd7ea73745303f6d20d0abff5d7fdb7ce5411384 \
  --set image=docker.io/istio/pilot@sha256:7ab71cdb23ece0dfb2af6a517e370f1d78499c28325248131e72dbd009cc636f \
  --set autoscaleEnabled=false \
  --set seccompProfile.type=RuntimeDefault \
  --set resources.requests.cpu=100m --set resources.requests.memory=256Mi \
  --set global.proxy.resources.requests.cpu=50m --set global.proxy.resources.requests.memory=64Mi \
  --set global.proxy.resources.limits.memory=256Mi \
  --set gateways.seccompProfile.type=RuntimeDefault \
  --set meshConfig.rootNamespace=p12-15-istio \
  --set meshConfig.accessLogFile=/dev/stdout \
  --set env.ENABLE_GATEWAY_API_INFERENCE_EXTENSION=true \
  --set env.SUPPORT_GATEWAY_API_INFERENCE_EXTENSION=true -o json | jq -r '"\(.name) \(.info.status) \(.chart.metadata.name)-\(.chart.metadata.version)"'
```

<!-- gate: output -->
```text
istiod deployed istiod-1.32.1
```

The two `ENABLE_` and `SUPPORT_` environment variables switch on the inference
extension in istiod. The image digests are the ones the registry returned for
the 1.32.1 tags, not the tags themselves. The lab waits for the GatewayClass
to be accepted before it goes on.

```bash
kubectl wait --for=condition=Accepted gatewayclass/istio --timeout=120s
```

<!-- gate: output -->
```text
gatewayclass.gateway.networking.k8s.io/istio condition met
```

Step 4 starts three simulated model servers. It first labels the three
remaining namespaces at `restricted`, before anything runs in them.

<!-- gate: output -->
```text
namespace p12-15-igw: restricted
namespace p12-15-pool: restricted
namespace p12-15-client: restricted
```

The model servers are one Deployment of three replicas, with a ServiceAccount
that mounts no token. The Pod carries the baseline that [01.01][ref3] explains
field by field: a numeric non-root user, the `RuntimeDefault` seccomp profile,
no privilege escalation, a read-only root filesystem with an `emptyDir` at
`/tmp`, all capabilities dropped, and requests with a memory limit. The
simulator's arguments set the shape of the test. `--max-num-seqs 2` lets a
replica run two requests at once and queue the rest. `--time-to-first-token`
and `--inter-token-latency` make an answer take 100 ms plus 50 ms for each
token after the first. `--enable-kvcache` with `--kv-cache-size 60` turns on a
simulated prefix cache of 60 blocks. `--mode echo` makes the answer repeat
the request.

```yaml
apiVersion: v1
kind: ServiceAccount
metadata:
  name: vllm-sim
  namespace: p12-15-pool
automountServiceAccountToken: false
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: vllm-sim
  namespace: p12-15-pool
  labels:
    app: vllm-sim
spec:
  replicas: 3
  selector:
    matchLabels:
      app: vllm-sim
  template:
    metadata:
      labels:
        app: vllm-sim
    spec:
      serviceAccountName: vllm-sim
      automountServiceAccountToken: false
      securityContext: {runAsNonRoot: true, runAsUser: 65532, runAsGroup: 65532, seccompProfile: {type: RuntimeDefault}}
      containers:
        - name: sim
          # ghcr.io/llm-d/llm-d-inference-sim:v1.1.0
          image: ghcr.io/llm-d/llm-d-inference-sim@sha256:d7d53cae99338eee030d79dd511ad1874916e0700d14b9860c39c7dfe7c7f617
          args:
            - --model
            - bookstore-sim
            - --mode
            - echo
            - --port
            - "8000"
            - --max-num-seqs
            - "2"
            - --time-to-first-token
            - 100ms
            - --inter-token-latency
            - 50ms
            - --enable-kvcache
            - --kv-cache-size
            - "60"
          env:
            - name: POD_IP   # the simulator puts it in its KV-event topic
              valueFrom:
                fieldRef:
                  fieldPath: status.podIP
          ports:
            - name: http
              containerPort: 8000
          readinessProbe:
            httpGet:
              path: /health
              port: http
            periodSeconds: 2
          securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
          resources:
            requests: {cpu: 20m, memory: 32Mi}
            limits: {memory: 128Mi}
          volumeMounts: [{name: tmp, mountPath: /tmp}]
      volumes: [{name: tmp, emptyDir: {}}]
```

```bash
kubectl apply -f vllm-sim.yaml
```

<!-- gate: output -->
```text
serviceaccount/vllm-sim created
deployment.apps/vllm-sim created
```

The policies are default-deny for ingress in the pool and gateway namespaces,
with an allow for each path the route needs. The gateway and the picker may
reach the model servers on 8000, because the picker also scrapes their
metrics there. Only the gateway may reach the picker, on its ext_proc port
9002. The lab applies these policies and does not send a request that they
should refuse, so it shows that the gateway path works and not that the
others are blocked. Step 10 adds the client path.

```yaml
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny-ingress
  namespace: p12-15-pool
spec:
  podSelector: {}
  policyTypes: ["Ingress"]
---
# The gateway and the EPP reach the model servers on 8000. The EPP also
# scrapes their metrics there.
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-gateway-and-epp-to-model-servers
  namespace: p12-15-pool
spec:
  podSelector:
    matchLabels:
      app: vllm-sim
  policyTypes: ["Ingress"]
  ingress:
    - from:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: p12-15-igw
        - podSelector:
            matchLabels:
              llm-d-router-gateway: vllm-sim-epp
      ports:
        - port: 8000
          protocol: TCP
---
# Only the gateway calls the EPP, on its ext-proc port.
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-gateway-to-epp
  namespace: p12-15-pool
spec:
  podSelector:
    matchLabels:
      llm-d-router-gateway: vllm-sim-epp
  policyTypes: ["Ingress"]
  ingress:
    - from:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: p12-15-igw
      ports:
        - port: 9002
          protocol: TCP
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny-ingress
  namespace: p12-15-igw
spec:
  podSelector: {}
  policyTypes: ["Ingress"]
```

The output names `default-deny-ingress` twice: once in `p12-15-pool` and once
in `p12-15-igw`, because the file holds one policy for each namespace.

```bash
kubectl apply -f pool-network-policy.yaml
```

<!-- gate: output -->
```text
networkpolicy.networking.k8s.io/default-deny-ingress created
networkpolicy.networking.k8s.io/allow-gateway-and-epp-to-model-servers created
networkpolicy.networking.k8s.io/allow-gateway-to-epp created
networkpolicy.networking.k8s.io/default-deny-ingress created
```

The rollout has to finish before the lab sends traffic.

```bash
kubectl rollout status deployment/vllm-sim -n p12-15-pool --timeout=240s
```

<!-- gate: output -->
```text
Waiting for deployment "vllm-sim" rollout to finish: 0 of 3 updated replicas are available...
Waiting for deployment "vllm-sim" rollout to finish: 1 of 3 updated replicas are available...
Waiting for deployment "vllm-sim" rollout to finish: 2 of 3 updated replicas are available...
deployment "vllm-sim" successfully rolled out
```

Step 5 pulls the endpoint picker chart by digest. The lab compares the digest
it printed with the pin, and stops if they differ.

```bash
helm pull oci://ghcr.io/llm-d/charts/llm-d-router-gateway --version v1.1.0 2>&1 | tee helm-pull.txt
```

<!-- gate: output -->
```text
Pulled: ghcr.io/llm-d/charts/llm-d-router-gateway:v1.1.0
Digest: sha256:d9d95c9c41c8cc507dfd5f35d6cf969ea64f210f0e494503081de67f3a8e8ec6
```

```bash
grep -q 'Digest: sha256:d9d95c9c41c8cc507dfd5f35d6cf969ea64f210f0e494503081de67f3a8e8ec6' helm-pull.txt || { echo 'chart digest mismatch, nothing was installed' >&2; exit 1; }
echo "chart digest matches the pin"
```

<!-- gate: output -->
```text
chart digest matches the pin
```

The picker is installed with the chart's default scorers. The lab's helper
function writes the same profile out, with the queue and KV-cache scorers at 2
and the prefix-cache scorer at 3. It also replaces three chart defaults. The
chart asks for 8 CPU and 8 GiB of memory for the picker, with a 16 GiB limit
([the chart values][values], line 153), which would not fit a laptop, so the
lab asks for 100m and 256Mi and a 512Mi limit. It sets the pod and container
security context to the baseline, with a read-only root filesystem, and it
raises the picker's log verbosity to `v: 4`, and Part A2 reads the scorers'
decisions from that log. The chart cannot add an `emptyDir`, so the picker
has no `/tmp`, and it ran without one.

```yaml
router:
  epp:
    resources:
      requests:
        cpu: 100m
        memory: 256Mi
      limits:
        memory: 512Mi
    podSecurityContext:
      runAsNonRoot: true
      runAsUser: 65532
      runAsGroup: 65532
      seccompProfile:
        type: RuntimeDefault
    securityContext:
      allowPrivilegeEscalation: false
      readOnlyRootFilesystem: true
      capabilities:
        drop: ["ALL"]
    flags:
      v: 4
```

The rest of the values file sets the plugin list and the fields the later
parts change. This is a fragment of the file, not a manifest, and the
fragments are not the whole file. The script also writes three keys that this
chapter does not repeat, as in 12.06's `epp-values.yaml`. They are the image
pin `router.epp.image.tag:
v1.1.0@sha256:66cac0fba6de24a582e3cc8b1bd5d4b803da8dbfcb78aec08fb1192faff60940`,
`provider.name: istio` (the chart adds its DestinationRule only with that
value) and `router.modelServers.matchLabels` (`app: vllm-sim`, which is what
makes the pool select the model servers). Without them the picker is unpinned
and the pool selects nothing. The first fragment below sits under
`router.epp`. The plugin list
holds the three scorers and the two plugins that read the replicas' metrics.
The `insecureSkipVerify` parameter does nothing here, because the scheme is
`http`. It is a TLS-skip flag kept to match 12.06: if you switch the scheme to
`https`, give the picker the CA and remove this flag. The picker's failure mode is `router.inferencePool.failureMode`. The
chart default is `FailOpen`, and Part A3 changes it. The picker's replica
count, `haMode`, rollout strategy and PodDisruptionBudget are `router.epp`
fields, and Part A4 sets them.

```yaml
router:
  inferencePool:
    failureMode: FailOpen
  epp:
    replicas: 1
    pluginsConfigFile: lab-plugins.yaml
    pluginsCustomConfig:
      lab-plugins.yaml: |
        apiVersion: llm-d.ai/v1
        kind: EndpointPickerConfig
        plugins:
        - type: queue-scorer
        - type: kv-cache-utilization-scorer
        - type: prefix-cache-scorer
        - type: metrics-data-source
          parameters: {scheme: "http", path: "/metrics", insecureSkipVerify: true}
        - type: core-metrics-extractor
        schedulingProfiles:
        - name: default
          plugins:
          - pluginRef: queue-scorer
            weight: 2
          - pluginRef: kv-cache-utilization-scorer
            weight: 2
          - pluginRef: prefix-cache-scorer
            weight: 3
```

The lab sets no `featureGates`, so the picker's flow-control layer is off.
Part A1 explains what that means for priority.

```bash
epp_install 3 1 ""   # helm upgrade --install vllm-sim ... with the three scorers at 2, 2 and 3
```

<!-- gate: output -->
```text
vllm-sim deployed llm-d-router-gateway-v1.1.0 revision 1
```

The two objectives are the whole priority policy. `interactive` has priority
10 and `batch` has priority -1, both for the pool `vllm-sim`. Part A1 shows
what the sign of the number does. The group is `llm-d.ai`, the one the
llm-d-router manifest defines, and not the Gateway API Inference Extension's
own group.

```yaml
apiVersion: llm-d.ai/v1
kind: InferenceObjective
metadata:
  name: interactive
  namespace: p12-15-pool
spec:
  priority: 10
  poolRefs:
    - name: vllm-sim
---
apiVersion: llm-d.ai/v1
kind: InferenceObjective
metadata:
  name: batch
  namespace: p12-15-pool
spec:
  priority: -1
  poolRefs:
    - name: vllm-sim
```

```bash
kubectl apply -f inference-objectives.yaml
```

<!-- gate: output -->
```text
inferenceobjective.llm-d.ai/interactive created
inferenceobjective.llm-d.ai/batch created
```

```bash
kubectl get pods -n p12-15-pool -l llm-d-router-gateway=vllm-sim-epp
```

<!-- gate: output -->
```text
NAME                            READY   STATUS    RESTARTS   AGE
vllm-sim-epp-68ff79c4f7-j2twt   1/1     Running   0          8s
```

```bash
kubectl get inferenceobjective -n p12-15-pool
```

<!-- gate: output -->
```text
NAME          INFERENCE POOLS   PRIORITY   AGE
batch         vllm-sim          -1         0s
interactive   vllm-sim          10         0s
```

Next, the lab reads the `endpointPickerRef` of the pool.

```bash
kubectl get inferencepool vllm-sim -n p12-15-pool -o jsonpath='{.spec.endpointPickerRef}{"\n"}'
```

<!-- gate: output -->
```text
{"failureMode":"FailOpen","group":"","kind":"Service","name":"vllm-sim-epp","port":{"number":9002}}
```

The chart writes `failureMode: FailOpen`. The Inference Extension API defaults
the field to `FailClose`, so the chart overrides the default. Under FailOpen,
a request still reaches a model server when the picker fails. Under FailClose,
the request is dropped. The field is defined in the [InferencePool
types][ipt] at v1.6.2.

```bash
kubectl get deployment vllm-sim-epp -n p12-15-pool -o jsonpath='{.spec.template.spec.containers[0].ports}{"\n"}'
```

<!-- gate: output -->
```text
[{"containerPort":9002,"name":"grpc","protocol":"TCP"},{"containerPort":9003,"name":"grpc-health","protocol":"TCP"},{"containerPort":9090,"name":"metrics","protocol":"TCP"}]
```

Step 6 creates the Gateway and the route, and waits for the Gateway's
Deployment to roll out. The Gateway listens on port 80 and accepts routes
only from the pool's namespace. The route sends every path under `/v1` to the
InferencePool, named where a Service would go, and allows a request 120
seconds.

```yaml
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata:
  name: gateway
  namespace: p12-15-igw
spec:
  gatewayClassName: istio
  infrastructure:
    annotations:
      networking.istio.io/service-type: ClusterIP
  listeners:
    - name: http
      port: 80
      protocol: HTTP
      allowedRoutes:
        namespaces:
          from: Selector
          selector:
            matchLabels:
              kubernetes.io/metadata.name: p12-15-pool
        kinds:
          - group: gateway.networking.k8s.io
            kind: HTTPRoute
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: inference
  namespace: p12-15-pool
spec:
  parentRefs:
    - group: gateway.networking.k8s.io
      kind: Gateway
      name: gateway
      namespace: p12-15-igw
      sectionName: http
  rules:
    - matches:
        - path:
            type: PathPrefix
            value: /v1
      backendRefs:
        - group: inference.networking.k8s.io
          kind: InferencePool
          name: vllm-sim
      timeouts:
        request: 120s
```

```bash
kubectl apply -f gateway.yaml
```

<!-- gate: output -->
```text
gateway.gateway.networking.k8s.io/gateway created
httproute.gateway.networking.k8s.io/inference created
```

```bash
kubectl wait --for=create deployment/gateway-istio -n p12-15-igw --timeout=120s
```

<!-- gate: output -->
```text
deployment.apps/gateway-istio condition met
```

```bash
kubectl rollout status deployment/gateway-istio -n p12-15-igw --timeout=240s
```

<!-- gate: output -->
```text
Waiting for deployment "gateway-istio" rollout to finish: 0 of 1 updated replicas are available...
deployment "gateway-istio" successfully rolled out
```

The Gateway reports its conditions. They read Accepted=True and
Programmed=False with the reason AddressNotAssigned. The lab did not read the
type of the generated `gateway-istio` Service, so it does not show why no
address was assigned. The manifest asks for a `ClusterIP` Service, and Istio
marks the annotation that does this as deprecated on a Gateway, so whether it
took effect is unknown. The lab reaches the
Gateway on port 18080 and each model server on 18101 to 18103 through
port-forwards on localhost instead. A port-forward does not pass through a
NetworkPolicy, so the lab can read each replica's own counters.

```bash
kubectl get gateway gateway -n p12-15-igw -o jsonpath='{range .status.conditions[*]}{.type}={.status} {.reason}{"\n"}{end}'
```

<!-- gate: output -->
```text
Accepted=True Accepted
Programmed=False AddressNotAssigned
ResolvedRefs=True ResolvedRefs
```

```bash
kubectl get inferencepool vllm-sim -n p12-15-pool -o jsonpath='{range .status.parents[0].conditions[*]}{.type}={.status} {.reason}{"\n"}{end}'
```

<!-- gate: output -->
```text
Accepted=True Accepted
ResolvedRefs=True ResolvedRefs
```

The lab then creates a ServiceAccount for the picker's metrics, and a
ClusterRole and binding that allow it one verb, `get`, on the `/metrics` path.
The ServiceAccount is named `epp-metrics-reader`. The lab mints a short token
for it with `kubectl create token` for each scrape and never prints it.

```bash
kubectl create serviceaccount epp-metrics-reader -n p12-15-pool
kubectl create clusterrole p12-15-epp-metrics-reader --verb=get --non-resource-url=/metrics
kubectl create clusterrolebinding p12-15-epp-metrics-reader --clusterrole=p12-15-epp-metrics-reader --serviceaccount=p12-15-pool:epp-metrics-reader
```

<!-- gate: output -->
```text
serviceaccount/epp-metrics-reader created
# ...
clusterrole.rbac.authorization.k8s.io/p12-15-epp-metrics-reader created
# ...
clusterrolebinding.rbac.authorization.k8s.io/p12-15-epp-metrics-reader created
```

The lab does not run `kubectl auth can-i` or a refused call against this
account, so the chapter shows the grant and does not show a denial.

Before the load test, the lab checks that the route answers for both
objectives.

```bash
curl -s localhost:18080/v1/models | jq -c '{object, models: [.data[].id]}'
```

<!-- gate: output -->
```text
{"object":"list","models":["bookstore-sim"]}
```

```bash
for h in interactive batch; do curl -s -o /dev/null -w "$h %{http_code}\n" localhost:18080/v1/chat/completions -H 'Content-Type: application/json' -H "x-llm-d-inference-objective: $h" -d '{"model":"bookstore-sim","max_tokens":5,"messages":[{"role":"user","content":"Recommend a book."}]}'; done
```

<!-- gate: output -->
```text
interactive 200
batch 200
```

### Part A1: a saturated pool sheds batch traffic

Part A1 fills the pool on purpose. Each simulator replica runs two requests at
a time (`--max-num-seqs 2`), takes 100 ms for its first token, and 50 ms for
each token after that. These settings are in the simulator Deployment from
step 4.

Step 7 sends 36 long requests, 12 to each replica through its port-forward,
so they bypass the picker. Each replica runs two of its twelve and queues the
other ten. The echo mode makes a long prompt a long answer, and
`max_tokens` of 100 lets it run for seconds. The script first builds the long
prompt in a variable.

```bash
LONG=$(printf 'hold %.0s' $(seq 1 100))
```

```bash
for port in 18101 18102 18103; do for n in 1 2 3 4 5 6 7 8 9 10 11 12; do curl -s -o /dev/null -m 120 localhost:$port/v1/chat/completions -H 'Content-Type: application/json' -d "{\"model\":\"bookstore-sim\",\"max_tokens\":100,\"messages\":[{\"role\":\"user\",\"content\":\"$LONG\"}]}" & done; done
sleep 4
echo "waiting per replica: $(for p in 18101 18102 18103; do curl -s localhost:$p/metrics | grep '^vllm:num_requests_waiting' | awk '{printf "%s ", $NF}'; done)"
```

<!-- gate: output -->
```text
waiting per replica: 10 10 10 
```

Ten requests waiting on each replica is the state the test needs. The picker
decides whether to shed from the pool's saturation. The default saturation
detector takes the average, over the endpoints, of `max(queue depth / 5,
KV-cache usage / 0.8)`, and reports the pool saturated when that average
reaches 1.0. With ten requests waiting, the queue term is 10 / 5 = 2.0 on
every replica, so the average is above the threshold. The detector's code is
in the [utilization saturation detector][ref7] at v1.1.0, and its
[defaults][ref7b] are a queue depth threshold of 5 and a KV-cache threshold
of 0.8.

The priority rule decides what a saturated pool does with each request. A
priority below zero is sheddable, and zero is the default. The
[InferenceObjective types][ref8] define the field. The client picks its
objective with the `x-llm-d-inference-objective` header.

The lab does not set `featureGates: ["flowControl"]`, and the layer is off by
default at v1.1.0 ([architecture notes][arch], lines 354 to 357). With it off,
the picker admits a request through the
[legacy admission controller][admission], which does one thing. It refuses a
sheddable request when the pool's saturation is 1.0 or more, and it lets
every other request through. So in this lab a priority of 10 and a priority
of 0 behave the same, and nothing is queued or reordered in the picker. The
test below shows the refusal, and it cannot show any ordering.

Batch traffic goes first. Ten batch requests, priority -1, all get refused:

```bash
echo "batch, 10 requests:"
for i in $(seq 1 10); do curl -s -o /dev/null -w '%{http_code} ' localhost:18080/v1/chat/completions -H 'Content-Type: application/json' -H 'x-llm-d-inference-objective: batch' -d '{"model":"bookstore-sim","max_tokens":5,"messages":[{"role":"user","content":"Recommend a book."}]}'; done; echo
```

<!-- gate: output -->
```text
batch, 10 requests:
```

<!-- gate: output -->
```text
429 429 429 429 429 429 429 429 429 429 
```

One refused request, with its headers and body, shows the reason the picker
gives:

```bash
curl -si localhost:18080/v1/chat/completions -H 'Content-Type: application/json' -H 'x-llm-d-inference-objective: batch' -d '{"model":"bookstore-sim","max_tokens":5,"messages":[{"role":"user","content":"Recommend a book."}]}' | head -n 12
```

<!-- gate: output -->
```text
HTTP/1.1 429 Too Many Requests
content-type: application/json
x-llm-d-request-dropped-reason: rejected-saturated
content-length: 104
date: Sat, 12 Dec 2026 18:37:34 GMT
server: istio-envoy
```

The status is 429, and the `x-llm-d-request-dropped-reason` header says
`rejected-saturated`. The body, which the transcript prints without a final
newline, is `{"error":{"message":"system saturated, sheddable request
dropped","type":"rate_limit_error","code":429}}`. A client that sees this
can retry later, or drop the work, without loading a pool that is already
full. A client that retries at once adds load to a pool that has just refused
it, which is the retry storm [02.08][ref-0208] describes.

Interactive traffic, priority 10, takes a different path. Ten interactive
requests run at once, and the script records each status code and time:

```bash
for i in $(seq 1 10); do curl -s -o /dev/null -m 100 -w '%{http_code} %{time_total}\n' localhost:18080/v1/chat/completions -H 'Content-Type: application/json' -H 'x-llm-d-inference-objective: interactive' -d '{"model":"bookstore-sim","max_tokens":5,"messages":[{"role":"user","content":"Recommend a book."}]}' & done > interactive.codes
wait
echo "interactive, 10 requests, status codes and the slowest answer:"
```

<!-- gate: output -->
```text
interactive, 10 requests, status codes and the slowest answer:
```

```bash
awk '{c[$1]++; if ($2 > m) m = $2} END {for (k in c) print c[k], "x", k; print "slowest", m "s"}' interactive.codes
```

<!-- gate: output -->
```text
10 x 200
slowest 27.623357s
```

All ten interactive requests get 200. The slowest one took 27.6 seconds. They
were not refused, because a request with priority 10 is not sheddable. They
waited, and with flow control off the wait was not in the picker. There is no
picker queue in this configuration. The utilization detector is also added to
the profile as a filter, and it keeps every endpoint when it would remove all
of them ([architecture notes][arch], lines 361 to 366). The pool was
saturated, so every replica was over the threshold and none was removed. The
picker named a replica, and the request waited in that replica's own queue.
That is the SLO point of this part. A 200 that waited 27.6 seconds is a
success on the status code, and can still miss a latency target. An SLO for
interactive traffic has to count the time spent waiting, or the 200s will
hide the wait. In this setup priority 10 means only "not sheddable". It does
not move a request ahead of any other, and it does not make a full pool fast.

The picker's counters show the same split. The step prints the request and
error series, by priority:

```bash
epp-metrics "llm_d_epp_request_(total|error_total)"   # the picker, by priority
```

<!-- gate: output -->
```text
llm_d_epp_request_error_total{error_code="ResourceExhausted",priority="-1"} 11
llm_d_epp_request_total{priority="-1"} 1
llm_d_epp_request_total{priority="10"} 11
```

The error series for priority -1 reads 11 with the code `ResourceExhausted`.
That is the 10 batch requests of the loop plus the one `curl -si` call. The
request series for priority 10 reads 11. That is the 10 interactive requests
of this step plus the interactive smoke test in step 6. The request series for
priority -1 reads 1, and the only batch request sent before this step was the
smoke test in step 6, which the pool served. So the total counts the batch
request that was served and not the 11 that were refused, while the error
series counts the refused ones. The transcript does not say why the refused
requests are missing from the total, so this section does not say either.
Read the error series for the shed count, and do not divide it by the total.

Last, the lab sends three batch requests after the saturation step. They
return 200.

```bash
for i in 1 2 3; do curl -s -o /dev/null -w '%{http_code} ' localhost:18080/v1/chat/completions -H 'Content-Type: application/json' -H 'x-llm-d-inference-objective: batch' -d '{"model":"bookstore-sim","max_tokens":5,"messages":[{"role":"user","content":"Recommend a book."}]}'; done; echo
```

<!-- gate: output -->
```text
200 200 200 
```

In this test, batch requests are refused while the pool is saturated and
return 200 afterwards. Interactive requests are not refused. They wait in the
replicas' queues, and the wait is what you have to measure. The lab shows
shedding and does not show ordering.

The priority is read from the `x-llm-d-inference-objective` header, and the
client sets it. The `batch` client here sent its own header, and nothing in the
lab stops a client from sending `interactive` instead. The lab does not test a
gateway that strips or sets the header, so this chapter claims no control
there. The production notes come back to it.

### Part A2: the same prompts with the scorer, without it, and by Service

Part A1 showed the picker refusing work. This part asks a narrower
question. When prompts repeat, does the picker send each prompt to the replica
that already holds it? The lab sends the same traffic three ways and counts
the cache hits on each replica.

The traffic comes from `send-prompts.sh`, which the lab script writes to its
working directory. It has three system prompts. Each one is 40 rules. The
counters in Part A2 measure its size: a request is about 650 tokens (652 from
the counters, 7824 queries for 12 requests), and a repeat of a prompt is
served 640 tokens from the cache (7040 hits over 11 repeat sends). The
simulator's cache block is 16 tokens, so that is 40 blocks a prompt. The
script sends each prompt 12 times, and each time the question changes. A
replica's cache holds 60 blocks. That is room for one of these prompts, not
two, because two would need about 80 blocks. So
a replica can keep one prompt at a time, and where the picker sends each
prompt decides whether it hits. That is why the effect is easy to see here. The script's own comment, shown in
the output below, says 580 tokens and 36 blocks. That was an estimate made
when the script was written, and the counters are the evidence.

```bash
cat send-prompts.sh
```

<!-- gate: output -->
```text
# TAG names a set of three system prompts, URL the endpoint. Each prompt (40
# rules, about 580 tokens, 36 cache blocks) is sent 12 times with a different
# question. A replica's cache (60 blocks) holds one prompt, not two.
n=1
while [ $n -le 12 ]; do
  for p in 1 2 3; do
    sys=""; i=1
    while [ $i -le 40 ]; do sys="$sys rule $TAG-$p-$i: answer in one line and cite the catalog."; i=$((i+1)); done
    curl -s -o /dev/null -w '%{http_code} ' "$URL/v1/chat/completions" -H 'Content-Type: application/json' \
      -d "{\"model\":\"bookstore-sim\",\"max_tokens\":4,\"messages\":[{\"role\":\"system\",\"content\":\"$sys\"},{\"role\":\"user\",\"content\":\"question $n\"}]}"
  done
  n=$((n+1))
done
echo
```

The counters are `vllm:prefix_cache_hits_total` and
`vllm:prefix_cache_queries_total`. Both count tokens, not requests. The
simulator documents them in its [metrics page][sim-metrics]. The lab defines
two helpers on top of `rep_metric`, which reads one counter from each replica
through its port-forward. `snap` saves each replica's two counters to a file.
`delta` reads that file, reads the counters again, and prints the difference
per replica. Each step below therefore shows only its own traffic.

```bash
rep_metric() { local p; for p in 18101 18102 18103; do printf '%s ' "$(curl -s localhost:$p/metrics | awk -v m="$1" '$1 == m || index($1, m "{") == 1 {s += $NF} END {print s + 0}')"; done; echo; }
snap() { { rep_metric 'vllm:prefix_cache_hits_total'; rep_metric 'vllm:prefix_cache_queries_total'; } > "$DIR/snap.txt"; }
delta() { { rep_metric 'vllm:prefix_cache_hits_total'; rep_metric 'vllm:prefix_cache_queries_total'; cat "$DIR/snap.txt"; } | awk 'NR==1{for(i=1;i<=3;i++)h[i]=$i} NR==2{for(i=1;i<=3;i++)q[i]=$i} NR==3{for(i=1;i<=3;i++)h[i]-=$i} NR==4{for(i=1;i<=3;i++){q[i]-=$i; printf "replica-%d  hits %d  queries %d\n", i, h[i], q[i]; H+=h[i]; Q+=q[i]}; printf "total      hits %d  queries %d  (%.0f%%)\n", H, Q, (Q ? 100*H/Q : 0)}'; }
```

The commands below are the lab's, copied from the transcript, and run after
the pool of Part A1 has drained.

**Step 8: through the pool, with the prefix scorer.** The profile has the
queue, KV-cache and prefix scorers, with weights 2, 2 and 3. The weights are
explained in the next subsection.

```bash
snap   # the three replicas prefix-cache counters, before
```

```bash
TAG=a URL=localhost:18080 sh send-prompts.sh
```

<!-- gate: output -->
```
200 200 200 200 200 200 200 200 200 200 200 200 200 200 200 200 200 200 200 200 200 200 200 200 200 200 200 200 200 200 200 200 200 200 200 200 
```

```bash
delta  # hits and queries per replica since the snapshot
```

<!-- gate: output -->
```
replica-1  hits 7040  queries 7824
replica-2  hits 7040  queries 7824
replica-3  hits 7040  queries 7824
total      hits 21120  queries 23472  (90%)
```

The lab then read the picker's log. The filter keeps the `Calculated score`
lines, one per scorer per replica, and `tail` keeps the last nine.

```bash
kubectl logs deployment/vllm-sim-epp -n p12-15-pool | jq -r 'select(.body == "Calculated score") | [.plugin, (.endpoint.name | sub("-rank-0$"; "")), .score] | @tsv' | tail -n 9
```

<!-- gate: output -->
```
queue-scorer/queue-scorer   vllm-sim-7c5b557ffb-4h6cx   1
queue-scorer/queue-scorer   vllm-sim-7c5b557ffb-4mtnk   1
queue-scorer/queue-scorer   vllm-sim-7c5b557ffb-26jzx   1
kv-cache-utilization-scorer/kv-cache-utilization-scorer vllm-sim-7c5b557ffb-26jzx   1
kv-cache-utilization-scorer/kv-cache-utilization-scorer vllm-sim-7c5b557ffb-4h6cx   0.33333333333333337
kv-cache-utilization-scorer/kv-cache-utilization-scorer vllm-sim-7c5b557ffb-4mtnk   1
prefix-cache-scorer/prefix-cache-scorer vllm-sim-7c5b557ffb-4h6cx   0
prefix-cache-scorer/prefix-cache-scorer vllm-sim-7c5b557ffb-4mtnk   0.8888888888888888
prefix-cache-scorer/prefix-cache-scorer vllm-sim-7c5b557ffb-26jzx   0
```

**Step 9: the same prompts, with the prefix scorer left out.** The profile
keeps queue-scorer and kv-cache-utilization-scorer. The lab's helper takes the
prefix weight as its first argument, and an empty string leaves the scorer
out of the values file.

```bash
epp_install "" 1 ""   # the profile keeps queue-scorer and kv-cache-utilization-scorer only
```

<!-- gate: output -->
```
vllm-sim deployed llm-d-router-gateway-v1.1.0 revision 2
```

```bash
snap
```

```bash
TAG=b URL=localhost:18080 sh send-prompts.sh
```

<!-- gate: output -->
```
200 200 200 200 200 200 200 200 200 200 200 200 200 200 200 200 200 200 200 200 200 200 200 200 200 200 200 200 200 200 200 200 200 200 200 200 
```

```bash
delta
```

<!-- gate: output -->
```
replica-1  hits 2880  queries 9780
replica-2  hits 1920  queries 3912
replica-3  hits 3520  queries 9780
total      hits 8320  queries 23472  (35%)
```

**Step 10: the same prompts through a plain Service.** The lab bypasses the
pool. A plain Service selects the same model servers, and a client Pod in its
own namespace sends the prompts to it. The client has its own ServiceAccount,
and two NetworkPolicies allow only the path it needs. The lab created the
ServiceAccount first, which printed `serviceaccount client created`. The
manifest below is the lab's `direct-service.yaml`, shown whole because the
reader applies it. The Pod carries the baseline, and it has no `emptyDir`
because it writes nowhere.

```yaml
apiVersion: v1
kind: Service
metadata:
  name: vllm-sim-direct
  namespace: p12-15-pool
spec:
  selector:
    app: vllm-sim
  ports:
    - port: 8000
---
# The client's namespace may reach the model servers on 8000, and nothing else.
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-client-to-model-servers
  namespace: p12-15-pool
spec:
  podSelector:
    matchLabels:
      app: vllm-sim
  policyTypes: ["Ingress"]
  ingress:
    - from:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: p12-15-client
      ports:
        - port: 8000
---
# The client has no ingress, and egress to the model servers and DNS only.
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: client-egress
  namespace: p12-15-client
spec:
  podSelector: {}
  policyTypes: ["Ingress", "Egress"]
  egress:
    - to:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: p12-15-pool
      ports:
        - port: 8000
    - to:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: kube-system
      ports:
        - port: 53
          protocol: UDP
        - port: 53
          protocol: TCP
---
apiVersion: v1
kind: Pod
metadata:
  name: client
  namespace: p12-15-client
spec:
  serviceAccountName: client
  automountServiceAccountToken: false
  securityContext: {runAsNonRoot: true, runAsUser: 100, runAsGroup: 101, seccompProfile: {type: RuntimeDefault}}
  containers:
    - name: curl
      # docker.io/curlimages/curl:8.16.0
      image: docker.io/curlimages/curl@sha256:463eaf6072688fe96ac64fa623fe73e1dbe25d8ad6c34404a669ad3ce1f104b6
      command: ["sleep", "3600"]
      securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
      resources:
        requests: {cpu: 10m, memory: 16Mi}
        limits: {memory: 64Mi}
```

```bash
kubectl apply -f direct-service.yaml
```

<!-- gate: output -->
```
service/vllm-sim-direct created
networkpolicy.networking.k8s.io/allow-client-to-model-servers created
networkpolicy.networking.k8s.io/client-egress created
pod/client created
```

```bash
kubectl wait --for=condition=Ready pod/client -n p12-15-client --timeout=120s
```

<!-- gate: output -->
```
pod/client condition met
```

```bash
snap
```

```bash
kubectl exec -i -n p12-15-client client -- env TAG=c URL=http://vllm-sim-direct.p12-15-pool:8000 sh -s < send-prompts.sh
```

<!-- gate: output -->
```
200 200 200 200 200 200 200 200 200 200 200 200 200 200 200 200 200 200 200 200 200 200 200 200 200 200 200 200 200 200 200 200 200 200 200 200 
```

```bash
delta
```

<!-- gate: output -->
```
replica-1  hits 4480  queries 7172
replica-2  hits 2240  queries 6520
replica-3  hits 3520  queries 9780
total      hits 10240  queries 23472  (44%)
```

#### The scorer weights and what the picker logged

The chart's default profile has three scorers: queue-scorer with weight 2,
kv-cache-utilization-scorer with weight 2, and prefix-cache-scorer with weight
3. The lab writes the same profile out, so the weights are in a file you can
read. The part of the values file that sets them, from the lab's `epp_values`
function, is below. The prefix entry is written only when the prefix weight is
not empty, which is how step 9 left it out. The plugin list is elided here.

```yaml
    pluginsConfigFile: lab-plugins.yaml
    pluginsCustomConfig:
      lab-plugins.yaml: |
        # ... the plugin list: queue-scorer, kv-cache-utilization-scorer,
        # prefix-cache-scorer, metrics-data-source, core-metrics-extractor
        schedulingProfiles:
        - name: default
          plugins:
          - pluginRef: queue-scorer
            weight: 2
          - pluginRef: kv-cache-utilization-scorer
            weight: 2
          - pluginRef: prefix-cache-scorer
            weight: 3
```

To change a weight, edit the `weight:` value under the `default` profile in
`pluginsCustomConfig`, then upgrade the chart with the edited file. The lab's
own route is the helper above, which rewrites the values file from its
arguments before the upgrade. Step 9 is the only run in this section that
changes the profile.

The prefix scorer gives each replica the share of the prompt's blocks that it
matches: matched blocks divided by total blocks. The `matchLengthWeight`
setting is 0 by default, so the length of the match does not add to the
score. When a replica has no prefix attribute, the scorer gives it 0. That is
the 0 on two replicas in the log above.

The blocks come from a data producer. The lab's profile does not name one, so
the approximate prefix producer is the one described here. It hashes the
tokenized prompt into blocks of 64 tokens by default, and it keeps a per-pod
LRU index with a default capacity of 31250 entries. Its
[README][approx-readme] gives both defaults. The project also has a precise
producer, which the lab did not run. The scorer's own
[README][scorer-readme] has the score rule.

The log shows one request's view. The prefix scorer gave 0.889 to
`vllm-sim-7c5b557ffb-4mtnk` and 0 to the other two replicas. The queue scorer
gave all three 1. The KV-cache scorer gave `26jzx` 1, `4h6cx` 0.333 and
`4mtnk` 1. The lab's filter prints only these scorer lines, so the replica
the request finally reached is not in this output.

#### Reading the three results

Step 8 gives 90 percent: 21120 hits of 23472 queries. Each replica received
7824 queries and hit 7040 of them, so the three replicas were loaded alike and
hit alike. The prefix scorer is the difference between this step and step 9.
Its score pointed the picker at the replica that held each prompt. The same
split, 21120 of 23472, came out in all six recordings of the lab (runs 2 to
7). The script changed between them in the failure-mode step, and not in this
one.
Each replica received 7824 queries, which is 12 requests of 652 tokens, as
if each replica took the 12 sends of one prompt.

Step 9 gives about a third, and the share varies from run to run. The final
recording shows 35 percent, 8320 hits of 23472 queries. Across the six
recordings of the lab the share ran from 14 percent to 57 percent (29, 44,
14, 22, 57 and 35). Report it as "about a third, and it moves
between runs." The queries per replica were uneven here too: 9780, 3912 and
9780. With no prefix signal in the profile, nothing steers a prompt to the
replica that holds it.

Step 10 gives 44 percent in the final recording, 10240 hits of 23472 queries.
The other five recordings gave 37, 37, 23, 45 and 41 percent. The queries per
replica were uneven as well: 7172, 6520 and 9780.

Steps 9 and 10 both scatter prompts. Neither has any affinity, so each prompt
lands on a replica by chance. The 14 to 57 percent spread in step 9 is that
chance at work. It is not a ranking of the two paths, so do not read step 10
as better or worse than step 9 from one recording. The plain Service is also
not a measure of any one balancing rule: the lab never checked which rule the
Service's proxy used to pick an endpoint. [12.06][ref-1206-why] says iptables
and nftables modes choose at random and only IPVS offers round robin.

Four limits apply to all three results.

- The simulator's cache is simulated. The counters prove the routing decision:
  which replica each prompt reached, and whether its prefix was in the index.
  They do not show GPU memory, real eviction or time to first token.
- llm-d's own claim is "3x higher output throughput and 2x faster TTFT with
  prefix-cache-aware routing vs round-robin". It is the project's number, on
  Llama 3.1 70B with 4x AMD MI300X hardware. It is cited here only, and the
  lab did not measure it. See the [llm-d README][llm-d].
- The weights are the chart's defaults, and a different workload may need
  different ones. [12.06](06-model-serving-and-inference.md) covers the picker
  install that these weights come from.
- The lab's prompts repeat exactly and fit one replica's cache. Traffic whose
  prompts share less, or that needs more cache than a replica holds, will
  gain less, and this lab does not measure it.

### Part A3: the picker scaled to zero, FailOpen and FailClose (deliberate)

The picker is the part that scores each model server Pod before the gateway
sends a request to it. When the picker is gone, the gateway has to decide what
to do with a request it cannot score. The InferencePool field
`endpointPickerRef.failureMode` makes that decision, and it takes two values.
`FailOpen` forwards the request to an endpoint without the picker's scoring.
`FailClose` refuses the request. The Gateway API Inference Extension sets
`FailClose` as the API default. The llm-d-router-gateway chart sets `FailOpen`
([the InferencePool types][ipt], [the chart values][values]).

The two values have different costs, and the choice is a service level
decision, not a default to accept. Under `FailOpen` traffic keeps flowing, but
unscored: no request is shed by priority, and no request goes to the replica
that already holds its prefix. Under `FailClose` a picker outage becomes a full
outage for every route on the pool. The project's operations notes give a 10 to
30 s window after the leader dies in which no picker serves, and they say that
in Gateway mode under `FailOpen` "the Gateway bypasses an unreachable EPP ...
and routes requests directly to healthy model-server backends"
([the operations notes][ops]).

Step 11 stops the picker, sends six requests under `FailOpen`, patches the
pool to `FailClose`, restarts istiod, the control plane that programs the
gateway, and sends six more. Run the commands in order. Two helpers matter
here. `ask` sends one request through the gateway and prints the status and
the time. `failure_mode`, which the transcript prints as `failure-mode`,
reads two things: the failure-mode label that Istio puts on the pool's shadow
Service, and the `failure_mode_allow` setting in the gateway's own Envoy
configuration, taken from its admin port. The second is the one that decides
what a request gets, and it is the check to copy into your own runbook.

```bash
ask() { curl -s -o /dev/null -m 15 -w '%{http_code} in %{time_total}s\n' localhost:18080/v1/chat/completions -H 'Content-Type: application/json' -d '{"model":"bookstore-sim","max_tokens":5,"messages":[{"role":"user","content":"Recommend a book."}]}'; }
failure_mode() {
  kubectl get svc -n "$NS_POOL" -l istio.io/inferencepool-name -o jsonpath='{.items[0].metadata.labels.istio\.io/inferencepool-extension-failure-mode}{"\n"}'
  kubectl port-forward -n "$NS_IGW" deployment/gateway-istio 15000:15000 >/dev/null 2>&1 & local pf=$!
  sleep 2; curl -s localhost:15000/config_dump | jq -c '[.. | objects | select(has("overrides")) | .overrides | {failure_mode_allow, grpc: (.grpc_service.envoy_grpc.cluster_name // "?")}] | unique'
  curl -s localhost:15000/stats | grep 'ext_proc' | grep -v ': 0$' | sed -E 's/^[^ ]*ext_proc\./ext_proc./' | sort -u | head -n 8; kill "$pf" 2>/dev/null
}
```

```bash
epp_install 3 1 ""   # the three scorers again
```

<!-- gate: output -->
```text
vllm-sim deployed llm-d-router-gateway-v1.1.0 revision 3
```

```bash
kubectl get inferencepool vllm-sim -n p12-15-pool -o jsonpath='{.spec.endpointPickerRef}{"\n"}'
```

<!-- gate: output -->
```
{"failureMode":"FailOpen","group":"","kind":"Service","name":"vllm-sim-epp","port":{"number":9002}}
```

```bash
kubectl scale deployment/vllm-sim-epp -n p12-15-pool --replicas=0
```

<!-- gate: output -->
```
deployment.apps/vllm-sim-epp scaled
```

```bash
kubectl wait --for=delete pod -l llm-d-router-gateway=vllm-sim-epp -n p12-15-pool --timeout=120s
```

<!-- gate: output -->
```
pod/vllm-sim-epp-68ff79c4f7-lkkww condition met
```

```bash
sleep 5
echo "failureMode FailOpen, the picker down, 6 requests:"
```

<!-- gate: output -->
```
failureMode FailOpen, the picker down, 6 requests:
```

```bash
for i in $(seq 1 6); do ask; done
```

<!-- gate: output -->
```
200 in 0.255338s
200 in 0.255274s
200 in 0.255630s
200 in 0.254877s
200 in 0.254228s
200 in 0.254737s
```

```bash
failure-mode   # the label on the pool service, and failure_mode_allow in the gateway
```

<!-- gate: output -->
```
FailOpen
[{"failure_mode_allow":true,"grpc":"outbound|9002||vllm-sim-epp.p12-15-pool.svc.cluster.local"}]
```

With the picker at zero replicas, all six requests returned 200 in about
0.255 s. That is the model server's own latency in this lab, so the gateway
did not wait on the picker. The gateway's ext_proc override had
`failure_mode_allow` set to true, which is what `FailOpen` should produce.

Now patch the pool to `FailClose` and send the same six requests while the
picker is still at zero.

```bash
kubectl patch inferencepool vllm-sim -n p12-15-pool --type merge -p '{"spec":{"endpointPickerRef":{"failureMode":"FailClose"}}}'
sleep 10
echo "failureMode FailClose, the picker down, 6 requests:"
```

<!-- gate: output -->
```text
inferencepool.inference.networking.k8s.io/vllm-sim patched
```

<!-- gate: output -->
```text
failureMode FailClose, the picker down, 6 requests:
```

```bash
for i in $(seq 1 6); do ask; done
```

<!-- gate: output -->
```
200 in 0.255342s
200 in 0.254903s
200 in 0.254364s
200 in 0.254854s
200 in 0.254793s
200 in 0.254602s
```

```bash
failure-mode
```

<!-- gate: output -->
```
FailClose
[{"failure_mode_allow":true,"grpc":"outbound|9002||vllm-sim-epp.p12-15-pool.svc.cluster.local"}]
```

This is the result to read closely. The pool's label on its shadow Service
reads `FailClose`, and the InferencePool says so too. The gateway did not
follow it. Its ext_proc override still had `failure_mode_allow` set to true,
and the six requests returned 200. The same mismatch appeared in every
recording from the second to the seventh. A pool that looks correct can
still run with `FailOpen` behaviour at the gateway.

Now restart istiod, wait, and send six requests again.

```bash
kubectl rollout restart deployment/istiod -n p12-15-istio
kubectl rollout status deployment/istiod -n p12-15-istio --timeout=240s
sleep 15
failure-mode   # after istiod restarted
```

<!-- gate: output -->
```text
deployment.apps/istiod restarted
```

<!-- gate: output -->
```text
Waiting for deployment "istiod" rollout to finish: 1 old replicas are pending termination...
Waiting for deployment "istiod" rollout to finish: 1 old replicas are pending termination...
deployment "istiod" successfully rolled out
```

<!-- gate: output -->
```text
FailClose
[{"failure_mode_allow":false,"grpc":"outbound|9002||vllm-sim-epp.p12-15-pool.svc.cluster.local"}]
```

```bash
echo "failureMode FailClose, the picker down, istiod restarted, 6 requests:"
```

<!-- gate: output -->
```
failureMode FailClose, the picker down, istiod restarted, 6 requests:
```

```bash
for i in $(seq 1 6); do ask; done
```

<!-- gate: output -->
```
500 in 0.008548s
500 in 0.004572s
500 in 0.002615s
500 in 0.002506s
500 in 0.003069s
500 in 0.002596s
```

After the restart the final recording showed `failure_mode_allow` false, and
all six requests failed with 500 in 2 to 9 ms. The label and the gateway now
agree, and the outage is the one `FailClose` promises. Istio's source maps
`FailClose` to `failure_mode_allow` false
([route_collections.go, line 187][istio-route]), so the gateway's first
answer was the one that did not match the source.

Here is what the recordings did, and the chapter does not know why:

- Recordings 2 to 5: the pool read `FailClose`, the gateway still read
  `failure_mode_allow` true, and the six requests returned 200. Recording 4
  also annotated the HTTPRoute and the gateway did not change. Recording 3
  tried the same annotation in the wrong namespace, and it failed.
- Recording 6: the same istiod restart as above. After 15 s the gateway
  still read true, and the six requests returned 200.
- Recording 7, the one above: the same restart, and the gateway read false.

The restart is therefore not a dependable switch, and the lab has not found
the cause. Do not rely on a timer after a restart. Read the value again until
it matches what you set.

The rule for your own cluster follows from this. After you change
`failureMode`, check the gateway's own ext_proc configuration, the
`failure_mode_allow` value that `failure_mode` prints, and do not check the
InferencePool alone. The InferencePool was correct in every recording, and the
gateway was still running the old setting. Send a test request while the picker
is down, and confirm that the response matches the mode you chose. Do that on
a test route, not on traffic you serve.

Put the picker back and return the pool to its default before the next step.

```bash
kubectl scale deployment/vllm-sim-epp -n p12-15-pool --replicas=1
kubectl rollout status deployment/vllm-sim-epp -n p12-15-pool --timeout=120s
sleep 5
echo "FailClose, the picker back:"
```

<!-- gate: output -->
```text
deployment.apps/vllm-sim-epp scaled
```

<!-- gate: output -->
```text
Waiting for deployment "vllm-sim-epp" rollout to finish: 0 of 1 updated replicas are available...
deployment "vllm-sim-epp" successfully rolled out
```

<!-- gate: output -->
```text
FailClose, the picker back:
```

```bash
for i in 1 2 3; do ask; done
```

<!-- gate: output -->
```
200 in 0.267171s
200 in 0.257285s
200 in 0.259161s
```

```bash
epp_install 3 1 "" FailOpen   # back to the default, the picker back
```

<!-- gate: output -->
```
vllm-sim deployed llm-d-router-gateway-v1.1.0 revision 4
```

Choose `FailClose` on purpose when you would rather refuse a request than
send it unscored. It needs an alert on the picker's health, because a picker
outage becomes a request outage. Choose `FailOpen` when unscored traffic is
acceptable for the length of an outage. If you install with the chart you
get `FailOpen`, and if you write the InferencePool yourself you get
`FailClose`. Either way, test the mode you chose and re-check the gateway
after every change.

### Part A4: two pickers and a PodDisruptionBudget

One picker is a single point of failure. Two pickers, with the chart's
default leader election, add a standby, and a PodDisruptionBudget stops a
voluntary eviction from taking both out at once. Those two controls are not
the same thing. The PodDisruptionBudget governs evictions, such as a node drain.
It does not govern a Pod that is deleted or that crashes.

With `router.epp.replicas` above 1, the chart turns on leader election by
default ([the chart README][chart-readme]). One replica serves and the others
are warm standbys. Leader coordination uses a `coordination.k8s.io` Lease,
and the default lease duration is 15 s ([the operations guide][ops]).

Step 12 installs two pickers with a PodDisruptionBudget. The third argument,
empty here, is `haMode`, and the chart default applies. The values that the
helper writes for this step are below, as a fragment of the values file and
not a manifest. The PodDisruptionBudget the chapter relies on is the
`podDisruptionBudget` field here, and `kubectl get pdb` below shows it.

```yaml
router:
  inferencePool:
    failureMode: FailOpen
  epp:
    replicas: 2
    haMode: ""
    deploymentStrategy: {type: RollingUpdate, rollingUpdate: {maxUnavailable: 1, maxSurge: 0}}
    podDisruptionBudget: {enabled: true, minAvailable: 1}
```

Four more helpers make the step readable: `epp_leader` prints the Pod that
holds the Lease, `evict` posts an Eviction for a Pod and prints the API's
answer, `failover` deletes the leader at once and times the standby taking
the Lease, and `traffic_start` and `traffic_stop` run three background
clients through the gateway and count the status codes they got. Each client
sends a request, waits 0.2 s and sends the next.

```bash
epp_leader() { kubectl get lease -n "$NS_POOL" -o jsonpath='{.items[0].spec.holderIdentity}' | cut -d_ -f1; }
evict() { jq -n --arg n "$1" --arg ns "$NS_POOL" '{apiVersion:"policy/v1",kind:"Eviction",metadata:{name:$n,namespace:$ns}}' | kubectl create --raw "/api/v1/namespaces/$NS_POOL/pods/$1/eviction" -f - 2>&1 | head -n 3; echo; }
failover() { # delete the leader at once and time the standby taking the Lease
  local old t0=$SECONDS; old=$(epp_leader)
  kubectl delete pod "$old" -n "$NS_POOL" --wait=false --grace-period=0 --force >/dev/null 2>&1
  until [ -n "$(epp_leader)" ] && [ "$(epp_leader)" != "$old" ]; do sleep 1; [ $((SECONDS - t0)) -gt 90 ] && break; done
  echo "the leader was deleted; another pod held the Lease after $((SECONDS - t0)) seconds"
}
traffic_start() { # traffic_start FILE [MAX_TOKENS]
  rm -f "${DIR:?}/$1"; touch "$DIR/traffic.on"; TP=""
  for _ in 1 2 3; do
    ( while [ -e "$DIR/traffic.on" ]; do curl -s -o /dev/null -m 30 -w '%{http_code} %{time_total}\n' localhost:18080/v1/chat/completions -H 'Content-Type: application/json' -d "{\"model\":\"bookstore-sim\",\"max_tokens\":${2:-20},\"messages\":[{\"role\":\"user\",\"content\":\"Recommend a book.\"}]}" >> "$DIR/$1"; sleep 0.2; done ) &
    TP="$TP $!"; PIDS="$PIDS $!"
  done
}
traffic_stop() { rm -f "${DIR:?}/traffic.on"; wait $TP 2>/dev/null; awk '{c[$1]++; n++; if ($2 > m) m = $2} END {printf "%d requests, slowest %ss\n", n, m; for (k in c) print c[k], "x", k}' "$DIR/$1"; }
```

```bash
epp_install 3 2 ""   # replicas 2, minAvailable 1, haMode left to the chart
```

<!-- gate: output -->
```text
vllm-sim deployed llm-d-router-gateway-v1.1.0 revision 5
```

```bash
epp-pods
```

<!-- gate: output -->
```
vllm-sim-epp-6b84f84f59-68wp4  ready=true
vllm-sim-epp-6b84f84f59-hqrvq  ready=false
```

```bash
kubectl get pdb -n p12-15-pool
```

<!-- gate: output -->
```
NAME           MIN AVAILABLE   MAX UNAVAILABLE   ALLOWED DISRUPTIONS   AGE
vllm-sim-epp   1               N/A               0                     8s
```

```bash
kubectl get lease -n p12-15-pool
```

<!-- gate: output -->
```
NAME                                HOLDER                                                               AGE
epp-p12-15-pool-vllm-sim.llm-d.ai   vllm-sim-epp-6b84f84f59-68wp4_d89fb0f6-1670-4965-8188-3b66d7af8cd0   8s
```

Only one replica is Ready. The standby is not Ready in this mode, so the
PodDisruptionBudget counts one healthy Pod against `minAvailable 1`, and
ALLOWED DISRUPTIONS is 0. An eviction of the leader is refused. The Eviction
API answers a refused eviction with 429 Too Many Requests
([the Eviction API][eviction]), and kubectl prints it as `TooManyRequests`.

```bash
evict "$(epp_leader)"   # deliberate: evict the leader while the standby is not Ready
```

<!-- gate: output -->
```
Error from server (TooManyRequests): Cannot evict pod as it would violate the pod's disruption budget.
```

The budget stops an eviction. It does not stop a delete. Step 12 deletes the
leader at once, under traffic, with the standby still not Ready. The helper
`traffic_start` sends requests in the background, and `traffic_stop` reports
the counts.

```bash
traffic_start leader-kill.codes 20
failover   # deliberate: the leader deleted at once, under traffic
```

<!-- gate: output -->
```
the leader was deleted; another pod held the Lease after 4 seconds
```

```bash
traffic_stop leader-kill.codes
```

<!-- gate: output -->
```
123 requests, slowest 0.507011s
78 x 200
45 x 500
```

The standby took the Lease 4 s after the delete. Across the recordings the
handover took 2 to 5 s. In the final recording 45 of 123 requests failed with
500. Recordings 2 to 5 had no errors at all, and recording 6 had 42.

Read that split against Part A3 before you draw a conclusion from it. The
500s appear only in recordings 6 and 7, the two that restarted istiod while
the pool said `FailClose`. Recordings 2 to 5 never restarted istiod, the
gateway stayed at `failure_mode_allow` true, and they had zero errors. After
step 11 the script returns the pool to `FailOpen` with `epp_install` and
never reads `failure_mode_allow` again. The lab did not read it between
step 11 and this step. Part A3 found that the gateway does not follow pool
changes reliably. So the most likely reading is that the gateway was still
running `failure_mode_allow` false when the leader died with the standby not
Ready. Then these 500s are the `FailClose` of step 11, left over, and not the
cost of leader election. That is a reading and not a result. In recording 6
the value was still true 15 s after the restart, and the lab did not read it
again, so it may have changed afterwards.

The operations notes say that in Gateway mode with `FailOpen` the gateway
bypasses an unreachable picker during a leader change and routes without
scoring ([the operations notes][ops]). Recordings 2 to 5 agree: no errors.
The same page says that a request whose ext_proc stream fails after the body
was sent fails with 500, but it writes that for the standalone Envoy mode,
and the lab ran the Gateway mode, so that note is a second possible cause
that the lab did not test. The lab therefore does not show what leader
election costs in requests. The lab's helper timed only when the Lease
changed hands, 2 to 5 s. It did not time when the standby turned Ready or began
serving, so the lab does not show how long no picker scored traffic. Plan for
the project's documented window of 10 to 30 s ([the operations notes][ops]).
To measure the cost, read `failure-mode` after the
pool is back at `FailOpen` and again before the leader is deleted, and use
that run.

Step 13 repeats the test with `haMode` set to `all-active`, where every replica
serves.

```bash
epp_install 3 2 all-active
```

<!-- gate: output -->
```
vllm-sim deployed llm-d-router-gateway-v1.1.0 revision 6
```

```bash
epp-pods
```

<!-- gate: output -->
```
vllm-sim-epp-dd496494b-2dsgb  ready=true
vllm-sim-epp-dd496494b-v9fwz  ready=true
```

```bash
kubectl get pdb -n p12-15-pool
```

<!-- gate: output -->
```
NAME           MIN AVAILABLE   MAX UNAVAILABLE   ALLOWED DISRUPTIONS   AGE
vllm-sim-epp   1               N/A               1                     39s
```

With both replicas Ready, the budget allows one disruption. The eviction of
one Ready Pod succeeds:

```bash
evict "$(epp_pods | head -n 1 | cut -d" " -f1)"   # one of two Ready pods
```

<!-- gate: output -->
```
{"kind":"Status","apiVersion":"v1","metadata":{},"status":"Success","code":201}
```

The Status object carries `code` 201. The Eviction API page documents a
successful eviction as 200 OK ([the Eviction API][eviction]). The recording
shows 201, and this section quotes the recording. Check the code your own
cluster returns and do not script against either number alone.

Now delete one of the two pickers at once, under traffic. The transcript
prints the command with `...` in place of the Pod name, which the script
takes from `epp-pods`.

```bash
traffic_start all-active.codes 20
kubectl delete pod "$(epp_pods | head -n 1 | cut -d' ' -f1)" -n p12-15-pool --wait=false --grace-period=0 --force   # deliberate: one of two pickers deleted at once, under traffic
```

<!-- gate: output -->
```
pod "vllm-sim-epp-dd496494b-r6mt4" force deleted from p12-15-pool namespace
```

```bash
traffic_stop all-active.codes
```

<!-- gate: output -->
```
168 requests, slowest 0.293649s
168 x 200
```

All 168 requests returned 200. With every replica serving, losing one picker
leaves the other to score the traffic. This is one recording, and the
leader-elected run above shows how far one recording can mislead. All-active
only suits stateless scorers. State that replicas must share, such as a cache
index they all read, needs an external store, and the llm-d-router chart
documents Redis for that ([chart README][chart-readme]). This lab did not run
one.

### Part A5: model servers rolled and deleted under traffic

Part A4 covered the picker. The model servers are the second set of Pods
behind the pool, and the pool must keep routing while they change. Step 14
rolls them under traffic, with the default surge and unavailable values and no
`preStop` hook. The traffic helper takes an optional second argument for the
maximum token count, 60 here. The requests were expected to take about 3
seconds each, but the slowest answer was 0.53 s: the simulator runs in echo
mode, so a short prompt gets a short answer, whatever the cap. The
transcript's own comment on this step says "about 3 seconds per request", and
that comment is wrong. The block below leaves it out.

```bash
traffic_start restart.codes 60
sleep 4
kubectl rollout restart deployment/vllm-sim -n p12-15-pool
kubectl rollout status deployment/vllm-sim -n p12-15-pool --timeout=240s | tail -n 1
sleep 4
traffic_stop restart.codes   # default surge and unavailable, no preStop hook
```

<!-- gate: output -->
```text
deployment.apps/vllm-sim restarted
```

<!-- gate: output -->
```text
deployment "vllm-sim" successfully rolled out
```

<!-- gate: output -->
```text
83 requests, slowest 0.528076s
83 x 200
```

Every one of the 83 requests returned 200. Step 15 deletes one model server
at once, with `--grace-period=0 --force`, while requests run. This is a
deliberate failure.

```bash
traffic_start delete.codes 60
sleep 6
kubectl delete -n p12-15-pool "$(kubectl get pods -n p12-15-pool -l app=vllm-sim -o name | head -n 1)" --grace-period=0 --force 2>&1 | tail -n 1
sleep 20
kubectl rollout status deployment/vllm-sim -n p12-15-pool --timeout=120s | tail -n 1
sleep 4
traffic_stop delete.codes
```

<!-- gate: output -->
```text
pod "vllm-sim-776f96d6b8-mczhz" force deleted from p12-15-pool namespace
```

<!-- gate: output -->
```text
deployment "vllm-sim" successfully rolled out
```

<!-- gate: output -->
```text
194 requests, slowest 0.517034s
194 x 200
```

All 194 requests returned 200. The rollout check reported success, and the
pool kept routing to the Pods that remained. Last, check the pool's own
status.

```bash
kubectl get inferencepool vllm-sim -n p12-15-pool -o jsonpath='{range .status.parents[0].conditions[*]}{.type}={.status} {.reason}{"\n"}{end}'
```

<!-- gate: output -->
```
Accepted=True Accepted
ResolvedRefs=True ResolvedRefs
```

The pool stayed Accepted and its references stayed resolved through both
changes. A status that stays green is not proof of a clean request path, which
is why the counts above matter more than the conditions.

The limit of this test is plain. Three clients each sent a request that the
simulator answered in about a quarter of a second, then waited 0.2 s. Zero
errors in that setup does not prove that a real vLLM server with 30 s
generations survives the same rollout or the same deletion. A long
generation holds a stream open for its whole length, and a rollout or a
delete can cut it. For stream drains and the `preStop` hook, which give a
server time to finish what it has started, read [02.08][ref-0208]. This
section does not repeat that material.

#### A token stream through the pool

[02.08][ref-0208] covers server-sent events through the gateway. A token stream
from a model server has the same shape: one request, a long run of chunks, and
a connection that must stay open until the last token. The lab did not run one.
Every request in steps 11 to 15 was non-streamed.

For streams the gateway's ext_proc body mode matters. Istio sets it to
`FULL_DUPLEX_STREAMED` on the routes it builds
([Istio's route builder][istio-route-build]), which lets the external
processor see the body chunk by chunk while it arrives. This is cited from
Istio's source. The lab did not run it.

The failure that matters most for streams is the one Part A4 showed for
unary requests: a request that fails while the picker changes. Test that
case first in your own cluster, with a streamed request and a picker you
delete during the stream, before you rely on token streams behind a picker.

### Clean up cluster A

Step 16 records what cluster A held before it is deleted. The node's
`docker stats` line and the memory pressure files are the first measures.

```bash
footprint   # docker stats of the node, and the host memory pressure
```

<!-- gate: output -->
```
NAME                         MEM USAGE / LIMIT     CPU %
p12-15-route-control-plane   1.157GiB / 15.61GiB   29.93%
some avg10=0.00 avg60=0.00 avg300=0.00 total=40
full avg10=0.00 avg60=0.00 avg300=0.00 total=32
```

The node used 1.157 GiB of its 15.61 GiB and ran at 29.93% CPU when it was
measured. The memory pressure averages read 0.00 over 10, 60 and 300 s. The
`total` is the stall time since boot in microseconds, 40 here, and it covers
the whole runner and not one container. The same line in the six recordings
of the lab (runs 2 to 7) read from 5 to 1230, so the runner was never short of
memory in any of them. A laptop with less headroom may be. Next, count the
Pods and read the node's allocated resources.

```bash
kubectl get pods -A --no-headers | wc -l
kubectl describe node | grep -A7 'Allocated resources'
```

<!-- gate: output -->
```
17
```

<!-- gate: output -->
```
Allocated resources:
  (Total limits may be over 100 percent, i.e., overcommitted.)
  Resource           Requests     Limits
  --------           --------     ------
  cpu                1370m (34%)  2 (50%)
  memory             1234Mi (7%)  2068Mi (12%)
  ephemeral-storage  0 (0%)       0 (0%)
  hugepages-1Gi      0 (0%)       0 (0%)
```

Cluster A ran 17 Pods across all namespaces. Its requests were 1370m of CPU
(34%) and 1234Mi of memory (7%), and its limits were 2 CPUs (50%) and 2068Mi of
memory (12%). Requests are what the scheduler reserves, so they are the number
to plan around. Limits are the ceiling a container may reach. The line about
overcommitment in the output is a general note from `kubectl describe`: no
limit total here is over 100 percent.

Step 17 deletes the cluster. The cluster is one kind cluster on the lab host,
so one command removes its node and its Pods.

```bash
kind delete cluster --name p12-15-route
```

<!-- gate: output -->
```
Deleting cluster "p12-15-route" ...
Deleted nodes: ["p12-15-route-control-plane"]
```

Cluster B begins at step 18 of the lab, in Part B.

### Part B: a model replica that is a group of Pods

Part A ran one Pod per model server. A model that does not fit on one node
is split across several Pods, and those Pods have to start, serve and be
replaced as one unit. This part runs that shape on cluster B, which has one
control plane and two workers, with the LeaderWorkerSet controller (LWS).

A model too large for one GPU is split. Inside a node it is split with tensor
parallelism, and across nodes with pipeline parallelism. The [vLLM
guide][vllm-par] sizes the two for multi-node serving with Ray: the tensor
parallel size is the number of GPUs per node, and the pipeline parallel size
is the number of nodes. Its worked case is 16 GPUs on 2 nodes of 8, which
gives a tensor size of 8 and a pipeline size of 2.

The group is the unit a router should count. The leader and its workers
start together, serve together and are replaced together. A Service or the
endpoint picker should see one replica per group, not one per Pod. Step 19
below has six Pods and two replicas, and the lab counts them that way.

A group lives and dies together. When one member fails or restarts, LWS
deletes and recreates the whole group. Step 21 shows this on purpose.

Every workload in this part carries the baseline from [01.01][ref3]: no
ServiceAccount token, a non-root UID, a read-only root filesystem, dropped
capabilities and the RuntimeDefault seccomp profile. The namespaces are
labelled `restricted`, and a default-deny NetworkPolicy covers the group's
namespace. `lws-system` has no NetworkPolicy, for the reason the threat table
gives, and the lab did not test that reason.

The model servers are stubs. Each Pod runs the curl image, pinned by digest,
with `sleep` as its process. A stub stands in for a shard, so that placement,
restarts and rollouts can be shown. It proves nothing about NCCL, GPUs or the
interconnect, and nothing in this part measures them. In the lab, the
placement domain is one node, so each group sits on one node and the check is
of the placement rule. A real multi-host group needs a domain with several
nodes.

#### Install the controller

The cluster comes first. The lab's `make_cluster` function builds the same
restricted-by-default kind configuration as cluster A, with two workers. The
kind command is in the transcript, and its output is the two lines below.

```bash
kind create cluster --config p12-15-multihost.yaml --kubeconfig "$KUBECONFIG" --wait 240s 2>&1 | grep -E 'Creating cluster|Set kubectl context'
```

<!-- gate: output -->
```text
Creating cluster "p12-15-multihost" ...
Set kubectl context to "kind-p12-15-multihost"
```

Check the nodes and their taints. Right after creation both workers carry
the `node.kubernetes.io/not-ready` taint, as the listing shows.

```bash
kubectl get nodes -o custom-columns=NAME:.metadata.name,ROLES:.metadata.labels.node-role\\.kubernetes\\.io/control-plane,TAINTS:.spec.taints[*].key
```

<!-- gate: output -->
```text
NAME                             ROLES    TAINTS
p12-15-multihost-control-plane            node-role.kubernetes.io/control-plane
p12-15-multihost-worker          <none>   node.kubernetes.io/not-ready
p12-15-multihost-worker2         <none>   node.kubernetes.io/not-ready
```

Create the two namespaces with the lab's `label_restricted` helper. It sets
the enforce, audit and warn Pod Security labels to `restricted` and prints one
line per namespace.

```bash
label_restricted() { kubectl create namespace "$1" >/dev/null && kubectl label namespace "$1" pod-security.kubernetes.io/enforce=restricted pod-security.kubernetes.io/audit=restricted pod-security.kubernetes.io/warn=restricted >/dev/null && echo "namespace $1: restricted"; }
label_restricted lws-system; label_restricted p12-15-lws
```

<!-- gate: output -->
```text
namespace lws-system: restricted
namespace p12-15-lws: restricted
```

The chart is downloaded first and checked before anything is installed. The
checksum is the digest GitHub publishes for the release asset of v1.1.0, read
from the release API ([release v1.1.0][lws-release], [API record][lws-api]).
The asset digest is
`sha256:27a93c618abc3ef97d025156e2a55d6553bb37551bce1704a27157052c488887`.
If the check fails, the script stops and installs nothing.

```bash
curl -fsSL --retry 5 --retry-all-errors -o lws-chart-v1.1.0.tgz https://github.com/kubernetes-sigs/lws/releases/download/v1.1.0/lws-chart-v1.1.0.tgz
echo '27a93c618abc3ef97d025156e2a55d6553bb37551bce1704a27157052c488887  lws-chart-v1.1.0.tgz' | sha256sum -c - || { echo 'checksum mismatch, nothing was installed' >&2; exit 1; }
```

<!-- gate: output -->
```text
lws-chart-v1.1.0.tgz: OK
```

Install the chart with one controller replica and the PodDisruptionBudget
off (`pdb.enabled=false`), because a lab cluster has a single controller and
the budget would only block its own drain. The manager image is pinned by
digest, through the chart's `image.manager.digest` value. The chart's default
repository is `registry.k8s.io/lws/lws` ([chart values][lws-values]).

```bash
helm install lws lws-chart-v1.1.0.tgz -n lws-system --wait --timeout 5m \
  --set replicaCount=1 --set pdb.enabled=false \
  --set image.manager.digest=sha256:b16852b549d4aecb2fdb51489def4f2e7fdd8228c75d637f854bdb172bb767ee \
  --set resources.requests.cpu=100m --set resources.requests.memory=128Mi -o json | jq -r '"\(.name) \(.info.status) \(.chart.metadata.name)-\(.chart.metadata.version)"'
```

<!-- gate: output -->
```text
lws deployed lws-v1.1.0
```

Check that the controller is running.

```bash
kubectl get pods -n lws-system
```

<!-- gate: output -->
```text
NAME                                      READY   STATUS    RESTARTS   AGE
lws-controller-manager-7b57f95656-7ptrz   1/1     Running   0          18s
```

Check the CRD. The `LeaderWorkerSet` CRD serves `v1`, and `v1` is the stored
version. The manifest below uses `apiVersion: leaderworkerset.x-k8s.io/v1`.

```bash
kubectl get crd leaderworkersets.leaderworkerset.x-k8s.io -o jsonpath='{range .spec.versions[*]}{.name}{" served="}{.served}{" storage="}{.storage}{"\n"}{end}'
```

<!-- gate: output -->
```text
v1 served=true storage=true
```

#### Scaling by group and exclusive placement

Step 19 applies a stub with three Pods per group and two groups. The
manifest is complete. The ServiceAccount does not mount a token, and the
NetworkPolicy denies all ingress and egress in the namespace, because the
stubs talk to no one. The readiness probe is a command that always succeeds,
after 12 seconds, so a group counts as ready a little after its Pods start.
`terminationGracePeriodSeconds: 2` is the fix that Part A's header explains.

```yaml
apiVersion: v1
kind: ServiceAccount
metadata:
  name: stub
  namespace: p12-15-lws
automountServiceAccountToken: false
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny-all
  namespace: p12-15-lws
spec:
  podSelector: {}
  policyTypes: ["Ingress", "Egress"]
---
apiVersion: leaderworkerset.x-k8s.io/v1
kind: LeaderWorkerSet
metadata:
  name: stub
  namespace: p12-15-lws
spec:
  replicas: 2
  placementPolicy:
    type: ExclusiveTopology
    topology: kubernetes.io/hostname
  rolloutStrategy:
    type: RollingUpdate
    rollingUpdateConfiguration:
      maxUnavailable: 1
      maxSurge: 0
  leaderWorkerTemplate:
    size: 3
    restartPolicy: RecreateGroupOnPodRestart
    workerTemplate:
      metadata:
        labels:
          app: stub
      spec:
        serviceAccountName: stub
        terminationGracePeriodSeconds: 2
        automountServiceAccountToken: false
        securityContext: {runAsNonRoot: true, runAsUser: 100, runAsGroup: 101, seccompProfile: {type: RuntimeDefault}}
        containers:
          - name: stub
            # docker.io/curlimages/curl:8.16.0, a stand-in for a model-server shard
            image: docker.io/curlimages/curl@sha256:463eaf6072688fe96ac64fa623fe73e1dbe25d8ad6c34404a669ad3ce1f104b6
            command: ["sleep", "3600"]
            env: [{name: MODEL_REV, value: v1}]
            readinessProbe: {exec: {command: ["true"]}, initialDelaySeconds: 12, periodSeconds: 3}
            securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
            resources:
              requests: {cpu: 10m, memory: 8Mi}
              limits: {memory: 16Mi}
            volumeMounts: [{name: tmp, mountPath: /tmp}]
        volumes: [{name: tmp, emptyDir: {}}]
```

Read the group fields this way. `leaderWorkerTemplate.size` is the number of
Pods in each group, leader included ([API types][lws-types]). The lab sets no
`leaderTemplate`, and the API says the leader then uses the worker template.
`placementPolicy` set to `ExclusiveTopology` on `kubernetes.io/hostname`
gives each replica its own node: a one-to-one mapping between a replica and a
topology domain ([topology placement][lws-topology]). The `rolloutStrategy`
and `restartPolicy` fields are explained in steps 21 and 22.

Apply the manifest, then watch the six Pods come up.

```bash
kubectl apply -f lws-stub.yaml
```

<!-- gate: output -->
```text
serviceaccount/stub created
networkpolicy.networking.k8s.io/default-deny-all created
leaderworkerset.leaderworkerset.x-k8s.io/stub created
```

The transcript prints its Pod listing with a helper, `lws-pods`. The lab
script defines it as `lws_pods`, and `lws_uids` for the UID listing used in
step 21. Define both under the names the transcript prints, before step 19.
The bodies are the script's, with the namespace written out.

```bash
lws-pods() { kubectl get pods -n p12-15-lws -l leaderworkerset.sigs.k8s.io/name="${1:-stub}" --sort-by=.metadata.name -o custom-columns='NAME:.metadata.name,GROUP:.metadata.labels.leaderworkerset\.sigs\.k8s\.io/group-index,WORKER:.metadata.labels.leaderworkerset\.sigs\.k8s\.io/worker-index,NODE:.spec.nodeName,READY:.status.containerStatuses[0].ready'; }
lws-uids() { kubectl get pods -n p12-15-lws -l leaderworkerset.sigs.k8s.io/name=stub --sort-by=.metadata.name -o custom-columns='NAME:.metadata.name,UID:.metadata.uid,AGE:.metadata.creationTimestamp' | sed -E 's/(UID +)|([0-9a-f]{8})-[0-9a-f-]{27}/\1\2/'; }
```

```bash
lws-pods   # six Pods, three per group, each group on its own node
```

<!-- gate: output -->
```text
NAME       GROUP   WORKER   NODE                       READY
stub-0     0       0        p12-15-multihost-worker2   true
stub-0-1   0       1        p12-15-multihost-worker2   true
stub-0-2   0       2        p12-15-multihost-worker2   true
stub-1     1       0        p12-15-multihost-worker    true
stub-1-1   1       1        p12-15-multihost-worker    true
stub-1-2   1       2        p12-15-multihost-worker    true
```

The leaderworkerset object reports both groups ready.

```bash
kubectl get leaderworkerset stub -n p12-15-lws
```

<!-- gate: output -->
```text
NAME   READY   DESIRED   UP-TO-DATE   AGE
stub   2       2         2            19s
```

```bash
kubectl get statefulset,svc -n p12-15-lws
```

<!-- gate: output -->
```text
NAME                      READY   AGE
statefulset.apps/stub     2/2     19s
statefulset.apps/stub-0   2/2     19s
statefulset.apps/stub-1   2/2     18s
```

<!-- gate: output -->
```text
NAME           TYPE        CLUSTER-IP   EXTERNAL-IP   PORT(S)   AGE
service/stub   ClusterIP   None         <none>        <none>    19s
```

The controller made one StatefulSet for each group, `stub-0` and `stub-1`,
and one for the leaders, `stub`. The Service is headless, so it has no
cluster IP. Each member gets its place in the group from the environment the
controller injects.

```bash
kubectl get pod stub-0-1 -n p12-15-lws -o jsonpath='{range .spec.containers[0].env[*]}{.name}={.value}{"\n"}{end}'
```

<!-- gate: output -->
```text
LWS_LEADER_ADDRESS=stub-0.stub.p12-15-lws
LWS_GROUP_SIZE=3
LWS_WORKER_INDEX=1
MODEL_REV=v1
```

`LWS_LEADER_ADDRESS` names the leader under the headless Service. `MODEL_REV`
is not injected by the controller. It is the lab's variable, set in the
manifest's worker template.

```bash
kubectl get pod stub-0 -n p12-15-lws -o jsonpath='{.metadata.labels}{"\n"}' | jq -c 'with_entries(select(.key | startswith("leaderworkerset")))'
```

<!-- gate: output -->
```text
{"leaderworkerset.sigs.k8s.io/group-index":"0","leaderworkerset.sigs.k8s.io/group-key":"1031666798fed65ea25af8fa33ca4176f3cf7346","leaderworkerset.sigs.k8s.io/name":"stub","leaderworkerset.sigs.k8s.io/template-revision-hash":"78767d54db","leaderworkerset.sigs.k8s.io/worker-index":"0"}
```

The labels tie each Pod to its place. `group-index` says which replica
it belongs to, `worker-index` says whether it is the leader (0) or a worker,
and `group-key` and `template-revision-hash` identify the group and the
template it was made from. Step 22 uses the revision hash to tell old groups
from new ones.

Now the step that deliberately runs out of room. Scale the stub to three
groups. The cluster has two workers, so the third group has no node to
itself.

```bash
kubectl scale leaderworkerset stub -n p12-15-lws --replicas=3
sleep 15
kubectl get pods -n p12-15-lws -l leaderworkerset.sigs.k8s.io/name=stub --sort-by=.metadata.name
kubectl get events -n p12-15-lws --field-selector reason=FailedScheduling -o jsonpath='{.items[0].involvedObject.name}: {.items[0].message}{"\n"}'
```

<!-- gate: output -->
```text
leaderworkerset.leaderworkerset.x-k8s.io/stub scaled
```

<!-- gate: output -->
```text
NAME       READY   STATUS    RESTARTS   AGE
stub-0     1/1     Running   0          34s
stub-0-1   1/1     Running   0          33s
stub-0-2   1/1     Running   0          33s
stub-1     1/1     Running   0          34s
stub-1-1   1/1     Running   0          33s
stub-1-2   1/1     Running   0          33s
stub-2     0/1     Pending   0          15s
```

<!-- gate: output -->
```text
stub-2: 0/3 nodes are available: 1 node(s) had untolerated taint(s), 2 node(s) didn't match pod anti-affinity rules. preemption: 0/3 nodes are available: 1 Preemption is not helpful for scheduling, 2 No preemption victims found for incoming pod.
```

The leader of group 2, `stub-2`, is Pending. The scheduler message gives two
reasons: one node has a taint the Pod does not tolerate, which is the control
plane's, and two nodes did not match the pod anti-affinity rules, because each
holds a group already. The listing shows `stub-2` alone, with no `stub-2-1` or
`stub-2-2`. The LWS event for the replica is `GroupUnschedulable`. Step 21
prints it again in its event listing: `1 replica(s) cannot be scheduled, with
2 groups ready of total 3 groups`.

Scale back to two groups and check the count.

```bash
kubectl scale leaderworkerset stub -n p12-15-lws --replicas=2
sleep 10
kubectl get leaderworkerset stub -n p12-15-lws
```

<!-- gate: output -->
```text
leaderworkerset.leaderworkerset.x-k8s.io/stub scaled
```

<!-- gate: output -->
```text
NAME   READY   DESIRED   UP-TO-DATE   AGE
stub   2       2         2            44s
```

```bash
kubectl get pods -n p12-15-lws -l leaderworkerset.sigs.k8s.io/name=stub --no-headers | wc -l
```

<!-- gate: output -->
```text
6
```

Capacity is counted in whole domains. Each replica needs a node to itself, so
two workers give two replicas, and a third replica needs a third node. On a
GPU fleet this changes the arithmetic: free GPUs spread over many nodes
do not add up to a group, and the number to watch is whole free domains.

#### One member killed, the group recreated (deliberate)

This step deletes one Pod on purpose. The restart policy decides what the
controller does next. The manifest sets `RecreateGroupOnPodRestart`, which is
also the default. The LWS failure-handling page describes it: when any Pod in
a group fails or restarts, the entire replica group, leader and all workers,
is deleted and recreated ([failure handling][lws-failure]).

Record the UIDs before the delete. The helper prints the first eight
characters of each UID.

```bash
lws-uids   # before: the first eight characters of each Pod UID
```

<!-- gate: output -->
```text
NAME       UID                                    AGE
stub-0     401b021c   2026-12-12T18:44:23Z
stub-0-1   d57c0342   2026-12-12T18:44:24Z
stub-0-2   aca748ea   2026-12-12T18:44:24Z
stub-1     dcae4f1d   2026-12-12T18:44:23Z
stub-1-1   38c63ddf   2026-12-12T18:44:24Z
stub-1-2   3525d9bd   2026-12-12T18:44:24Z
```

Delete one worker of group 0, then read the events the controller wrote.

```bash
kubectl delete pod stub-0-2 -n p12-15-lws --wait=false
sleep 3
kubectl get events -n p12-15-lws -o json | jq -r '.items[] | select((.reportingComponent // .source.component // "") | test("kubelet|scheduler|statefulset-controller") | not) | "\(.reason)  \(.involvedObject.name)  \(.message)"' | sort -u | head -n 8
```

<!-- gate: output -->
```text
pod "stub-0-2" deleted from p12-15-lws namespace
```

<!-- gate: output -->
```text
AllGroupsReady  stub  All replicas are ready, with 2 groups ready of total 2 groups
CreatingRevision  stub  Creating revision with key 78767d54db for a newly created LeaderWorkerSet
GroupReplacementAdmitted  stub  Leader pod stub-0 admitted for scheduling
GroupReplacementAdmitted  stub  Leader pod stub-1 admitted for scheduling
GroupReplacementAdmitted  stub  Leader pod stub-2 admitted for scheduling
GroupUnschedulable  stub  1 replica(s) cannot be scheduled, with 2 groups ready of total 3 groups
GroupsProgressing  stub  Created leader statefulset stub
GroupsProgressing  stub  Created worker statefulset for leader pod stub-0
```

The listing holds the events of the whole object, and it is cut at eight
lines, so it mostly shows the history from the earlier steps: the first
revision, the three leaders admitted for scheduling, and the
`GroupUnschedulable` line from step 20, when the third group had no node. It
does not show the recreation of group 0. The UIDs below are the evidence for
that.

Read the UIDs again.

```bash
lws-uids   # after: group 0 has new UIDs, group 1 has the old ones
```

<!-- gate: output -->
```text
NAME       UID                                    AGE
stub-0     ea11150f   2026-12-12T18:45:10Z
stub-0-1   fc9185c3   2026-12-12T18:45:10Z
stub-0-2   e045774a   2026-12-12T18:45:10Z
stub-1     dcae4f1d   2026-12-12T18:44:23Z
stub-1-1   38c63ddf   2026-12-12T18:44:24Z
stub-1-2   3525d9bd   2026-12-12T18:44:24Z
```

All three group-0 Pods have new UIDs. You deleted one Pod, and the controller
recreated its group. The three group-1 Pods keep the UIDs they had before.

One member's loss costs the whole group its load time, because the group comes
back as a unit. Chapter [12.14][c12-14] covers the cold
start, and this section does not repeat it. Group 1 kept the Pods it had, so
the replica it forms was never part of the loss. The lab sent no traffic to
the stubs, so it does not show what a client of group 0 saw.

#### A rolling update by group

The rollout strategy is set in the manifest. `maxUnavailable` and `maxSurge`
count whole groups, not Pods, and a group counts as ready only when its
leader and all of its workers are ready ([rollout strategy][lws-rollout]).

```bash
kubectl get leaderworkerset stub -n p12-15-lws -o jsonpath='{.spec.rolloutStrategy}{"\n"}'
kubectl get pods -n p12-15-lws -l leaderworkerset.sigs.k8s.io/name=stub,leaderworkerset.sigs.k8s.io/worker-index=0 -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.metadata.labels.leaderworkerset\.sigs\.k8s\.io/template-revision-hash}{"\n"}{end}'
```

<!-- gate: output -->
```text
{"rollingUpdateConfiguration":{"maxSurge":0,"maxUnavailable":1,"partition":0},"type":"RollingUpdate"}
```

<!-- gate: output -->
```text
stub-0 78767d54db
stub-1 78767d54db
```

Change `MODEL_REV` from `v1` to `v2` in the worker template. The patch
changes the template, so the controller makes a new revision. The lab changes
only the worker template, and both leaders still take the new revision hash,
because the leader uses the worker template when no `leaderTemplate` is set.

```bash
kubectl patch leaderworkerset stub -n p12-15-lws --type json -p '[{"op":"replace","path":"/spec/leaderWorkerTemplate/workerTemplate/spec/containers/0/env/0/value","value":"v2"}]'
```

<!-- gate: output -->
```text
leaderworkerset.leaderworkerset.x-k8s.io/stub patched
```

The loop prints the revision and readiness of each group's leader, once every
three seconds, until the update is complete.

```bash
for i in $(seq 1 40); do
  printf '%s  ' "$(date +%T)"
  kubectl get pods -n p12-15-lws -l leaderworkerset.sigs.k8s.io/name=stub,leaderworkerset.sigs.k8s.io/worker-index=0 --sort-by=.metadata.name -o jsonpath='{range .items[*]}{.metadata.name}={.metadata.labels.leaderworkerset\.sigs\.k8s\.io/template-revision-hash}/{.status.containerStatuses[0].ready}{"  "}{end}'
  echo "  pods: $(kubectl get pods -n p12-15-lws -l leaderworkerset.sigs.k8s.io/name=stub --no-headers | wc -l)"
  [ "$(kubectl get leaderworkerset stub -n p12-15-lws -o jsonpath='{.status.updatedReplicas}/{.status.readyReplicas}')" = "2/2" ] && break
  sleep 3
done
```

<!-- gate: output -->
```text
18:45:26  stub-0=78767d54db/true  stub-1=78767d54db/true    pods: 6
18:45:29  stub-0=78767d54db/true  stub-1=748788bbdf/    pods: 6
18:45:32  stub-0=78767d54db/true  stub-1=748788bbdf/false    pods: 6
18:45:35  stub-0=78767d54db/true  stub-1=748788bbdf/false    pods: 6
18:45:38  stub-0=78767d54db/true  stub-1=748788bbdf/false    pods: 6
18:45:41  stub-0=78767d54db/true  stub-1=748788bbdf/false    pods: 6
18:45:45  stub-0=78767d54db/true  stub-1=748788bbdf/true    pods: 6
18:45:48  stub-0=748788bbdf/  stub-1=748788bbdf/true    pods: 6
18:45:51  stub-0=748788bbdf/false  stub-1=748788bbdf/true    pods: 6
18:45:54  stub-0=748788bbdf/false  stub-1=748788bbdf/true    pods: 6
18:45:57  stub-0=748788bbdf/false  stub-1=748788bbdf/true    pods: 6
18:46:00  stub-0=748788bbdf/false  stub-1=748788bbdf/true    pods: 6
18:46:04  stub-0=748788bbdf/true  stub-1=748788bbdf/true    pods: 6
```

The controller updated group 1 first and group 0 second, which matches the
rollout page: the update starts at the highest ordinal. The leader of group 1
carries the new revision hash from 18:45:29, with no readiness yet, is not
ready from 18:45:32 to 18:45:41, and is ready again at 18:45:45. Group 0
keeps the old revision until then, and it is replaced from 18:45:48 to
18:46:04. The watch shows one group not ready at a time, which is what
`maxUnavailable: 1` allows. The Pod count is six on every line, because
`maxSurge: 0` adds no extra group during the update. The hashes are the ones
the leaders carried before and after: `78767d54db` and `748788bbdf`. The
lab sent no traffic during this update, so it shows the controller's order
and not what a client saw.

```bash
kubectl get leaderworkerset stub -n p12-15-lws
```

<!-- gate: output -->
```text
NAME   READY   DESIRED   UP-TO-DATE   AGE
stub   2       2         2            101s
```

```bash
kubectl get pod stub-0-1 stub-1-1 -n p12-15-lws -o jsonpath='{range .items[*]}{.metadata.name}{" MODEL_REV="}{.spec.containers[0].env[?(@.name=="MODEL_REV")].value}{"\n"}{end}'
```

<!-- gate: output -->
```text
stub-0-1 MODEL_REV=v2
stub-1-1 MODEL_REV=v2
```

```bash
lws-pods   # after the update: still one group per node
```

<!-- gate: output -->
```text
NAME       GROUP   WORKER   NODE                       READY
stub-0     0       0        p12-15-multihost-worker2   true
stub-0-1   0       1        p12-15-multihost-worker2   true
stub-0-2   0       2        p12-15-multihost-worker2   true
stub-1     1       0        p12-15-multihost-worker    true
stub-1-1   1       1        p12-15-multihost-worker    true
stub-1-2   1       2        p12-15-multihost-worker    true
```

The object ends with `UP-TO-DATE` at 2, and the workers of both groups run
`MODEL_REV=v2`. The placement did not change. Each group is still on its own
node, and the six Pods have the same six names.

Step 23 measures what cluster B held, then deletes it. The lab's `footprint`
helper runs `docker stats` on the node containers and then prints the memory
pressure counters. On this run it printed the following.

```bash
footprint
```

<!-- gate: output -->
```text
NAME                             MEM USAGE / LIMIT     CPU %
p12-15-multihost-control-plane   761.9MiB / 15.61GiB   6.98%
p12-15-multihost-worker          190.5MiB / 15.61GiB   15.28%
p12-15-multihost-worker2         146.2MiB / 15.61GiB   1.71%
some avg10=0.00 avg60=0.00 avg300=0.00 total=86
full avg10=0.00 avg60=0.00 avg300=0.00 total=78
```

The three node containers used 761.9, 190.5 and 146.2 MiB, about 1.1 GiB, on
a 16 GiB runner. The memory pressure `total` for "some" read 86 here, and
between 86 and 3033 in the six recordings of the lab. These numbers describe
the stub cluster and say nothing about a model server. The lab ran for 10
minutes in total.

Delete the cluster.

```bash
kind delete cluster --name p12-15-multihost
```

<!-- gate: output -->
```text
Deleting cluster "p12-15-multihost" ...
Deleted nodes: ["p12-15-multihost-worker" "p12-15-multihost-worker2" "p12-15-multihost-control-plane"]
```

### Reading: tensor, pipeline and expert parallelism, and disaggregation

Nothing in this part is run for the reading below. It sets the next questions
for a real deployment with GPUs.

Tensor and pipeline parallelism are the two splits described above. The vLLM
page says a model that fits one node with several GPUs uses tensor
parallelism, and that pipeline parallelism splits by layers and allows uneven
splits. A model too large for one node combines the two ([vLLM][vllm-par]).
[12.17](17-serving-a-model-on-several-gpus.md) puts numbers on both splits: the
weights and cache each GPU holds, and what each split sends per decode step.

Mixture-of-experts (MoE) models split differently. The same vLLM page says
that for MoE models vLLM combines data-parallel attention with expert or
tensor parallel MoE layers. The stub does not model that split, so a group
that serves an MoE model has to be sized for it separately.

Prefill/decode disaggregation runs the prompt phase and the token phase on
separate sets of replicas. The [LWS README][lws-readme] names a second API in
the same repository, DisaggregatedSet, built on LWS for disaggregated prefill
and decode deployments. This chapter names it and does not use it.
[12.19](19-planning-an-llm-serving-fleet.md#disaggregation) sizes the KV
transfer between the two sets and says when the split does not pay.

llm-d packages the serving stack around these ideas. Its [project page][llm-d]
lists prefill/decode disaggregation and wide expert parallelism over fast
interconnects as features. The page also reports up to 70% higher tokens per
second with disaggregation on GPT-OSS with NVIDIA B200. That is the project's
number. Nothing in this chapter reproduces it.

No GPU number in this chapter is measured. The only measurements come from the
stub cluster above, and they are about placement, restarts and rollouts.

## Cited, not run

These items are taken from upstream sources, or were not tested. None of them
ran in the lab.

- **Real GPUs and a real tensor- or pipeline-parallel model server.** The lab
  uses CPU stubs, so nothing proves NCCL, GPU memory or interconnect
  behaviour. Expert parallelism and data-parallel attention for MoE models
  are in the same position. Source: the [vLLM parallelism page][vllm-par]
  (tensor parallel inside a node, pipeline across nodes) and the
  [LWS docs][lws-docs].
- **Prefill/decode disaggregation with KV-cache transfer (llm-d) and the
  DisaggregatedSet API.** The project's "up to 70% higher tokens/sec" is the
  project's number, not reproduced. Source: the [llm-d README][llm-d] and the
  [LWS README][lws-readme] (the DisaggregatedSet paragraph).
- **The precise prefix-cache producer, and all-active pickers with
  cross-replica state in Redis.** Only the approximate producer, and
  leader-elected or all-active pickers with stateless scorers, ran. Source:
  the [chart README][chart-readme] (lines 150 to 217) and the
  [approximate prefix producer README][approx-readme].
- **Streamed (SSE) responses through the pool.** The lab sent only
  non-streamed requests. Istio's source sets the ext_proc request and
  response bodies to `FULL_DUPLEX_STREAMED`. Source: [Istio 1.32.1
  `route.go`][istio-route-build] (`buildExtProcPerRoute`). Timers and stream
  drains are in [02.08][ref-0208].
- **A real vLLM rollout under long generations, and the prefix-cache effect on
  a real engine.** The simulator's cache is simulated, so the lab proves the
  routing decision and not time to first token or GPU eviction. llm-d's "3x
  output throughput and 2x faster TTFT vs round-robin on 4x MI300X" is cited
  only, from the [llm-d README][llm-d].
- **The picker's flow-control layer, and priority as an ordering.** The lab
  never sets `featureGates: ["flowControl"]`, so nothing was queued or
  reordered in the picker. With the layer on, requests that cannot dispatch
  under saturation wait in a picker-side queue ordered by priority. The
  queue is bounded by `defaultRequestTTL` (60 s by default at v1.1.0) and by
  the per-band `maxRequests` (5000) and `maxBytes` limits. A queued request
  can still be refused: an expired TTL returns 429 with
  `x-llm-d-request-dropped-reason: rejected-ttl-expired`, so a non-sheddable
  request is not "never shed" there either. Sources: the
  [architecture notes][arch] (lines 354 to 357), the [operations
  guide][ops] (lines 23 to 32) and the [release notes][release-notes] (the
  entries for `defaultRequestTTL` and for the 429 on TTL expiry).
- **Setting or checking the InferenceObjective header at the gateway, so
  that a tenant cannot claim priority 10.** The lab sets the header from the
  client and tests no gateway control. The header is read from the request:
  [`consts.go`, lines 50 to 52][objective-consts].
- **Why Istio 1.32.1 did not apply a patched `FailClose` until an istiod
  restart.** The lab observed it in recordings 2 to 7, but the restart in
  recording 6 did not change it, and the cause is unknown. The Istio source
  says `FailClose` gives `failure_mode_allow` false:
  [`route_collections.go`, line 187][istio-route].
- **The LWS rules this part relies on.** Group recreation, rollouts by group
  and exclusive placement are checked only on the stub cluster. The upstream
  pages are [failure handling][lws-failure], [rollout strategy][lws-rollout]
  and [topology placement][lws-topology].

## How it works under the hood

The hands-on above shows what happened. This section names the mechanism
behind each result and the source that states it, so that you can check it
against the versions you run.

### The ext_proc request flow

The route's backend is an InferencePool, used where a Service would go. The
pool names its picker in `endpointPickerRef`. For each request the gateway
calls the picker over Envoy's external processing (ext_proc) protocol. The
picker answers with the header `x-gateway-destination-endpoint`, and the
gateway sends the request to that endpoint. Istio 1.32.1 builds the filter's
per-route override in `buildExtProcPerRoute`, and it asks for the request and
response bodies in `FULL_DUPLEX_STREAMED` mode ([`route.go`][istio-route-build],
lines 778 and 783).

The lab's picker runs three scorers with weights 2, 2 and 3: queue depth,
KV-cache utilization and prefix-cache affinity. The prefix scorer gives each
replica the share of the prompt's blocks that it matches, and 0 when the
attribute is missing ([scorer README][scorer-readme]). The approximate prefix
producer hashes the tokenized prompt into blocks of 64 tokens by default and
keeps an index per Pod, which it fills from what the picker itself routed
([producer README][approx-readme]). It does not read the server's real cache.
A "precise" producer exists, and it did not run.

### Where the answer lands in Istio

Istio turns the pool into two things in the gateway. The first is a shadow
Service for the pool, labelled with the pool's failure mode under
`istio.io/inferencepool-extension-failure-mode`. The second is a per-route
ExtProcPerRoute override that carries `failure_mode_allow` and the picker's
cluster. Istio sets `failure_mode_allow` true only for `FailOpen`
([`route_collections.go`][istio-route], line 187). The `failure_mode` helper
of Part A3 reads both, and the label and the override were not always the
same, as Part A3 shows. Treat the override, which is what Envoy runs, as the
fact.

### Priority, saturation and shedding

The utilization saturation detector uses a queue depth threshold of 5, a
KV-cache threshold of 0.8, a metrics staleness threshold of 200 ms and a
headroom of 0. For each endpoint it takes the larger of queue depth divided by
5 and KV-cache usage divided by 0.8. The pool's saturation is the average over
the endpoints ([`config.go`][sat-config] and [`detector.go`][ref7]). The
interface's own comment says that at 1.0 or more dispatch stops and requests
are buffered ([`plugins.go`][sat-iface]), which is the behavior of the
flow-control layer. A stale endpoint counts as fully
saturated by default, and the detector's source comment says a fleet-wide
metrics failure halts dispatch entirely rather than admitting blind. A picker
that cannot scrape its replicas therefore looks like a saturated pool. If
you see 429s with an idle pool, look at the picker's scrape first.

A request is sheddable when its priority is below zero
([`sheddable.go`][sheddable]), and 0 is the value when no objective applies
([the objective types][ref8]). Step 7 shows the sheddable side. Without
`featureGates: ["flowControl"]`, which the lab does not set, the
[legacy admission controller][admission] refuses a sheddable request at
saturation 1.0 or more and passes the rest, so a priority above 0 changes
nothing. The interface comment about buffering at 1.0 describes the
flow-control layer, which was off. The 27.6 s wait of the interactive requests
was therefore spent in the model servers' own queues: the pool was saturated,
and the utilization filter keeps all endpoints when every one is over its
threshold.

### Failure mode and leader election

`endpointPickerRef.failureMode` has two values, and the API default is
`FailClose` ([types][ipt], lines 168 to 189). The llm-d-router-gateway chart
sets `FailOpen` ([values][values], line 317). With more than one picker
replica the chart turns on leader election: one replica serves and the others
are warm standbys, held by a `coordination.k8s.io` Lease. `haMode: all-active`
turns it off. The project documents a default lease duration of 15 seconds
and a window of 10 to 30 seconds after the leader dies in which no picker
serves ([operations guide][ops]). In Part A4 the Lease changed hands in 2 to 5
seconds, and the lab did not measure when the standby began serving. A
standby that is not Ready cannot take traffic or count for a
PodDisruptionBudget, which is why the budget allowed no disruption.

### Groups with LeaderWorkerSet

LWS builds one StatefulSet for the leaders, named for the LeaderWorkerSet, and
one worker StatefulSet per group. Each Pod carries the labels
`leaderworkerset.sigs.k8s.io/name`, `group-index`, `worker-index`,
`group-key` and `template-revision-hash`, and each container gets
`LWS_LEADER_ADDRESS`, `LWS_GROUP_SIZE` and `LWS_WORKER_INDEX`. During a
rolling update the leader StatefulSet's partition moves down from the highest
ordinal, which is why group 1 updated first, and a group counts as ready only
when its leader and all its workers are Ready ([rollout strategy][lws-rollout]).
The restart policy `RecreateGroupOnPodRestart` is the default, and it deletes
the whole group when any member fails or restarts ([failure
handling][lws-failure]). `RecreateGroupAfterStart` and `None` are the other
choices. The lab tested only the default.

## Production notes

> **In production:** pick `FailOpen` or `FailClose` from the route's SLO, not
> from the chart's default. Set the pool to match, then check the gateway's
> own configuration, because the lab saw the gateway keep the old value in
> every recording until an istiod restart, and after one in recording 6.
> Alert on the picker's health either way: under `FailClose` its loss is an
> outage, and under `FailOpen` it is a silent loss of scoring.

> **In production:** run two picker replicas and set `haMode` on purpose. Keep
> a PodDisruptionBudget that can be satisfied. With leader election, a
> `minAvailable: 1` budget and a standby that is not Ready allow no voluntary
> disruption at all (step 12), so a node drain stalls on the picker. In the lab the
> Lease changed hands in 2 to 5 s, but the lab did not measure when the standby
> began serving. Plan for the project's documented 10 to 30 s window in which
> no picker serves, and measure it in your own cluster, for example by polling
> the standby's readiness after you delete the leader. The lab's 42 and 45 failed requests came
> only from recordings with a stale `FailClose` in play, so they do not
> show the cost of leader election.

> **In production:** do not take the chart's picker size. The chart asks for 8
> CPU and 8 GiB of memory. Size from measurement, and keep the memory limit.

> **In production:** the objective header must be set or checked at the
> gateway, and not trusted from clients. The lab did not test this. Anything
> that can send `x-llm-d-inference-objective` can ask for priority 10 and
> escape shedding, and nothing in the lab stops it. Treat an untrusted
> tenant's priority as a policy you have to build, and test it with the 429
> you saw in step 7.

> **In production:** drain each model server for longer than the longest
> generation it may run, or a response is cut off partway. The lab's rollout
> lost nothing, but its answers took 0.5 s. See [02.08][ref-0208].

> **In production:** real multi-host hardware needs topology labels on the
> nodes, a domain that holds the nodes of one group, and gang-aware scheduling
> for LWS groups. The lab used none of them. See the LWS docs on
> [topology placement][lws-topology] and the scheduling chapters of this guide
> for the gang part.

> **In production:** count capacity in groups, not Pods. LWS counts its
> rollout limits in whole groups, and a third group on a two-domain cluster
> stays Pending. Managed offerings that front the same pool API are described
> in the [Gateway API Inference Extension docs][gie]. This chapter names no
> provider and tested none.

## Quick Reference

Read the pool's picker reference and failure mode, then the gateway's own
value, which is the one that counts. The `failure_mode` helper is in Part A3:

```bash
kubectl get inferencepool vllm-sim -n p12-15-pool -o jsonpath='{.spec.endpointPickerRef}{"\n"}'
failure_mode
```

List the objectives and their priorities:

```bash
kubectl get inferenceobjective -n p12-15-pool
```

Check the picker's disruption budget and its Lease holder, and read the
picker's own shedding counters:

```bash
kubectl get pdb -n p12-15-pool
kubectl get lease -n p12-15-pool
epp_metrics 'llm_d_epp_request_(total|error_total)'
```

Read a LeaderWorkerSet and its Pods by the name label, scale it by group and
read the scheduler's reason for a Pending group:

```bash
kubectl get leaderworkerset stub -n p12-15-lws
kubectl get pods -n p12-15-lws -l leaderworkerset.sigs.k8s.io/name=stub --sort-by=.metadata.name
kubectl scale leaderworkerset stub -n p12-15-lws --replicas=3
kubectl get events -n p12-15-lws --field-selector reason=FailedScheduling -o jsonpath='{.items[0].involvedObject.name}: {.items[0].message}{"\n"}'
```

An eviction goes through the Eviction API, which answers 429 when a
PodDisruptionBudget refuses it. The lab's `evict` helper in Part A4 posts one.

The fields to set, as fragments (these are not complete manifests):

```yaml
# InferenceObjective: priority below zero is sheddable
spec:
  priority: -1
  poolRefs:
    - name: vllm-sim
---
# LeaderWorkerSet: the group fields
spec:
  replicas: 2
  placementPolicy: {type: ExclusiveTopology, topology: kubernetes.io/hostname}
  rolloutStrategy:
    type: RollingUpdate
    rollingUpdateConfiguration: {maxUnavailable: 1, maxSurge: 0}
  leaderWorkerTemplate:
    size: 3
    restartPolicy: RecreateGroupOnPodRestart
```

Checklist:

- [ ] The pool's `failureMode` matches the route's SLO, and the gateway's own
  `failure_mode_allow` shows the same value after a change.
- [ ] Two picker replicas, `haMode` set on purpose, and a PodDisruptionBudget
  that the standby's readiness can satisfy.
- [ ] The picker's requests are sized from measurement and not from the chart.
- [ ] The gateway sets or strips `x-llm-d-inference-objective`, and the
  control is tested.
- [ ] Capacity is counted in LWS groups, not Pods.
- [ ] Drain periods are longer than the longest generation.
- [ ] Topology labels and gang-aware scheduling are planned for real nodes.

## Test your understanding

> Try each before opening the answer drawer. The act of trying is the exercise;
> the answer is the check.

1. **Why is `FailOpen` versus `FailClose` an SLO decision, and what did the lab
   show about checking it?**
    <details><summary>Show answer</summary>

    `FailOpen` keeps requests flowing when the picker is gone, but places them
    without scoring: no shedding by priority and no prefix affinity.
    `FailClose` keeps every request on the picker's decision, so a picker
    outage becomes request errors (500 in 2 to 9 ms in step 11). Which one a
    route needs depends on what an error costs against an unscored request.
    The lab also showed that the InferencePool said `FailClose` while the
    gateway still allowed failure and answered 200, so the check is the
    gateway's own `failure_mode_allow`, not the pool.

    </details>

2. **A client gets a 429 with `x-llm-d-request-dropped-reason:
   rejected-saturated`. What does the response tell it?**
    <details><summary>Show answer</summary>

    The picker shed the request because the pool was saturated and the request
    was sheddable, that is, its priority was below zero. The 429 is a load and
    priority decision, not a fault in the model, and the header gives the
    reason in a form a client can log. A client that retries at once adds load
    to a pool that has just refused it, so it should back off or drop the
    work.

    </details>

3. **The plain-Service run reported 44 percent prefix hits. Why is that not
   a measure of a balancing rule?**
    <details><summary>Show answer</summary>

    It is one run, and the other five recordings of the same step gave 37, 37,
    23, 45 and 41 percent. The prompts scatter by chance, the per-replica query
    counts were uneven, and the lab never checked which rule the Service used.
    A plain Service balances connections, at random in iptables and nftables
    mode ([12.06][ref-1206-why]). The number describes that path in that run.
    It does not isolate one balancing rule, and it is not a clean comparison
    with the picker's 90 percent, which was the same in every recording.

    </details>

4. **One member of a three-Pod group dies. What happens to the group?**
    <details><summary>Show answer</summary>

    Under the default `RecreateGroupOnPodRestart`, the LWS controller recreates
    the whole group. In step 21 the three Pods of group 0 got new UIDs after
    one worker was deleted, and group 1 kept its Pods. One Pod's failure takes
    its replica out of service for the group's whole load time.

    </details>

5. **A third group of three Pods stays Pending on a three-node cluster. Why?**
    <details><summary>Show answer</summary>

    The scheduler's event says one node has a taint the Pod does not tolerate,
    which is the control plane, and the other two do not match the
    anti-affinity rule, because exclusive placement gives each group a node of
    its own and both workers hold one. Capacity is counted in whole domains,
    so the fix is another node, not a retry.

    </details>

6. **Security. Who may set the objective header, and what does a tenant that
   claims priority 10 on everything get?**
    <details><summary>Show answer</summary>

    Anything that can reach the gateway with the header can claim priority 10,
    and nothing in the lab stops it. The picker reads the header from the
    request ([`consts.go`][objective-consts]), and the lab sets it from the
    client. Such a tenant escapes shedding: its requests are not refused at
    saturation, while honest batch clients get 429. Ordering by priority
    exists only with `featureGates: ["flowControl"]`, which the lab did not
    enable, so the lab did not show that the tenant is also served first. The
    control belongs at the gateway: strip the header from untrusted sources,
    or set it from the caller's verified identity. This chapter did not test
    that control.

    </details>

## Further reading

- **Rosso et al., _Production Kubernetes_, ch.12: "Multitenancy"**: sharing
  scarce capacity between tenants, the setting for priority and shedding.
- **Ibryam & Huß, _Kubernetes Patterns_ 2e, *Stateful Service* (ch.12)**: a
  group of Pods with a stable identity, the pattern LWS builds its groups on.
- [Gateway API Inference Extension][gie], for the InferencePool, the endpoint
  picker and the implementers guide.
- [llm-d-router operations guide][ops], for leader election, the lease window
  and the Gateway failure mode.
- [LeaderWorkerSet documentation][lws-docs], for groups, failure handling,
  rollout and placement.
- [vLLM parallelism and scaling][vllm-par], for tensor and pipeline
  parallelism across GPUs and nodes.
- [12.06](06-model-serving-and-inference.md) for the picker install this
  chapter builds on, [02.08][ref-0208] for drains and streams that outlast a
  Pod, and [02.05](../02-networking/05-gateway-api.md) for the Gateway and
  HTTPRoute objects.
- Lab files: [the lab script][ref1] and [the recorded evidence][ref-evidence].

[netpol]: https://kubernetes.io/docs/concepts/services-networking/network-policies/
[ref-1206]: 06-model-serving-and-inference.md#7-route-to-a-pool-of-model-servers-with-the-gateway-api-inference-extension
[ref-1206-why]: 06-model-serving-and-inference.md#why-a-service-balances-llm-replicas-badly
[ref1]: ../examples/security-lab/labs/12-15.sh
[ref-evidence]: ../examples/security-lab/evidence/12-15.txt
[ref2]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/49010893843
[ref3]: ../01-core-workloads/01-pods.md#baseline
[ref4]: https://kubernetes.io/docs/concepts/workloads/pods/pod-termination/
[ref-0208]: ../02-networking/08-grpc-streaming-and-gateway-resilience.md
[ref7]: https://github.com/llm-d/llm-d-router/blob/v1.1.0/pkg/epp/framework/plugins/flowcontrol/saturationdetector/utilization/detector.go
[ref7b]: https://github.com/llm-d/llm-d-router/blob/v1.1.0/pkg/epp/framework/plugins/flowcontrol/saturationdetector/utilization/config.go
[sat-config]: https://github.com/llm-d/llm-d-router/blob/v1.1.0/pkg/epp/framework/plugins/flowcontrol/saturationdetector/utilization/config.go
[ref8]: https://github.com/llm-d/llm-d-router/blob/v1.1.0/apix/v1/inferenceobjective_types.go
[sat-iface]: https://github.com/llm-d/llm-d-router/blob/v1.1.0/pkg/epp/framework/interface/flowcontrol/plugins.go
[sheddable]: https://github.com/llm-d/llm-d-router/blob/v1.1.0/pkg/epp/util/request/sheddable.go
[objective-consts]: https://github.com/llm-d/llm-d-router/blob/v1.1.0/pkg/epp/metadata/consts.go
[sim-metrics]: https://github.com/llm-d/llm-d-inference-sim/blob/v1.1.0/docs/metrics.md
[sim-config]: https://github.com/llm-d/llm-d-inference-sim/blob/v1.1.0/docs/configuration.md
[approx-readme]: https://github.com/llm-d/llm-d-router/blob/v1.1.0/pkg/epp/framework/plugins/requesthandling/dataproducer/approximateprefix/README.md
[scorer-readme]: https://github.com/llm-d/llm-d-router/blob/v1.1.0/pkg/epp/framework/plugins/scheduling/scorer/prefix/README.md
[llm-d]: https://github.com/llm-d/llm-d
[gie]: https://gateway-api-inference-extension.sigs.k8s.io/
[ipt]: https://github.com/kubernetes-sigs/gateway-api-inference-extension/blob/v1.6.2/api/v1/inferencepool_types.go
[values]: https://github.com/llm-d/llm-d-router/blob/v1.1.0/config/charts/routerlib/values.yaml
[ops]: https://github.com/llm-d/llm-d-router/blob/v1.1.0/docs/operations.md
[arch]: https://github.com/llm-d/llm-d-router/blob/v1.1.0/docs/architecture.md
[release-notes]: https://github.com/llm-d/llm-d-router/blob/v1.1.0/RELEASE-NOTES.md
[admission]: https://github.com/llm-d/llm-d-router/blob/v1.1.0/pkg/epp/requestcontrol/admission.go
[chart-readme]: https://github.com/llm-d/llm-d-router/blob/v1.1.0/config/charts/README.md
[istio-route]: https://github.com/istio/istio/blob/1.32.1/pilot/pkg/config/kube/gateway/route_collections.go
[istio-route-build]: https://github.com/istio/istio/blob/1.32.1/pilot/pkg/networking/core/route/route.go
[eviction]: https://kubernetes.io/docs/concepts/scheduling-eviction/api-eviction/
[vllm-par]: https://docs.vllm.ai/en/latest/serving/parallelism_scaling/
[lws-docs]: https://lws.sigs.k8s.io/docs/
[lws-failure]: https://lws.sigs.k8s.io/docs/concepts/leaderworkerset/failure-handling/
[lws-rollout]: https://lws.sigs.k8s.io/docs/concepts/leaderworkerset/rollout-strategy/
[lws-topology]: https://lws.sigs.k8s.io/docs/concepts/leaderworkerset/topology-placement/
[lws-release]: https://github.com/kubernetes-sigs/lws/releases/tag/v1.1.0
[lws-api]: https://api.github.com/repos/kubernetes-sigs/lws/releases/tags/v1.1.0
[lws-values]: https://github.com/kubernetes-sigs/lws/blob/v1.1.0/charts/lws/values.yaml
[lws-types]: https://github.com/kubernetes-sigs/lws/blob/v1.1.0/api/leaderworkerset/v1/leaderworkerset_types.go
[lws-readme]: https://github.com/kubernetes-sigs/lws/blob/v1.1.0/README.md
[c12-14]: 14-inference-autoscaling-and-cold-start.md
